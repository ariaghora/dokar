package virtio

import "core:encoding/endian"
import "core:sync"

// VirtIO 1.2 feature bits (transport & ring)
VIRTIO_RING_F_INDIRECT_DESC :: u64(1) << 28
VIRTIO_RING_F_EVENT_IDX     :: u64(1) << 29
VIRTIO_F_VERSION_1          :: u64(1) << 32

// Split virtqueue descriptor flags
VRING_DESC_F_NEXT     :: u16(1 << 0)
VRING_DESC_F_WRITE    :: u16(1 << 1)
VRING_DESC_F_INDIRECT :: u16(1 << 2)

// Split virtqueue available ring flags
VRING_AVAIL_F_NO_INTERRUPT :: u16(1 << 0)

DESC_SIZE       :: u64(16)
USED_ELEM_SIZE  :: u64(8)
MAX_CHAIN_DESCS :: 128

// Contiguous view of mapped guest RAM for overflow-safe GPA translation.
Guest_Mem :: struct {
	ptr:      [^]u8,
	gpa_base: u64,
	size:     u64,
}

// Overflow-safe GPA addition (rejects u64 wrap-around).
gpa_add :: proc(base: u64, off: u64) -> (u64, bool) {
	if off > max(u64) - base {
		return 0, false
	}
	return base + off, true
}

// Translates a guest physical range [gpa, gpa + length) into a host byte slice.
// Strictly rejects any address outside mapped guest RAM or u64 overflow.
gpa_to_slice :: proc(gmem: Guest_Mem, gpa: u64, length: u64) -> ([]u8, bool) {
	if gmem.ptr == nil || gpa < gmem.gpa_base {
		return nil, false
	}
	off := gpa - gmem.gpa_base
	if length > gmem.size || off > gmem.size - length {
		return nil, false
	}
	return gmem.ptr[off : off + length], true
}

// Pre-allocated flat SoA scratch buffer holding one popped descriptor chain.
// Lives inline inside Queue -> zero heap allocations in the kick hot path.
Desc_Chain :: struct {
	head_idx: u16,
	count:    u16,
	addrs:    [MAX_CHAIN_DESCS]u64,
	lens:     [MAX_CHAIN_DESCS]u32,
	flags:    [MAX_CHAIN_DESCS]u16,
}

Queue :: struct {
	max_size:       u16,
	size:           u16,
	ready:          bool,
	desc_gpa:       u64,
	avail_gpa:      u64,
	used_gpa:       u64,
	last_avail_idx: u16,
	last_used_idx:  u16,
	chain:          Desc_Chain,
}

queue_reset :: proc(q: ^Queue, max_size: u16) {
	q^ = Queue{max_size = max_size}
}

@(private)
read_u16_le :: proc(gmem: Guest_Mem, gpa: u64) -> (u16, bool) {
	s, ok := gpa_to_slice(gmem, gpa, 2)
	if !ok {
		return 0, false
	}
	v, _ := endian.get_u16(s, .Little)
	return v, true
}

@(private)
write_u16_le :: proc(gmem: Guest_Mem, gpa: u64, val: u16) -> bool {
	s, ok := gpa_to_slice(gmem, gpa, 2)
	if !ok {
		return false
	}
	endian.put_u16(s, .Little, val)
	return true
}

@(private)
read_desc :: proc(gmem: Guest_Mem, table_gpa: u64, idx: u16) -> (addr: u64, length: u32, flags: u16, next: u16, ok: bool) {
	desc_gpa, gok := gpa_add(table_gpa, u64(idx) * DESC_SIZE)
	if !gok {
		return 0, 0, 0, 0, false
	}
	s, sok := gpa_to_slice(gmem, desc_gpa, DESC_SIZE)
	if !sok {
		return 0, 0, 0, 0, false
	}
	addr, _ = endian.get_u64(s[0:8], .Little)
	length, _ = endian.get_u32(s[8:12], .Little)
	flags, _ = endian.get_u16(s[12:14], .Little)
	next, _ = endian.get_u16(s[14:16], .Little)
	return addr, length, flags, next, true
}

// Pops the next available descriptor chain into q.chain without heap allocation.
// Returns (has_item=false, valid=true) when the available ring is empty.
// Returns (has_item=true, valid=false) if the guest supplied malformed or out-of-bounds GPAs.
queue_pop :: proc(q: ^Queue, gmem: Guest_Mem, event_idx: bool) -> (has_item: bool, valid: bool) {
	if !q.ready || q.size == 0 {
		return false, true
	}

	avail_idx_gpa, aok := gpa_add(q.avail_gpa, 2)
	if !aok {
		return false, false
	}
	avail_idx, ok := read_u16_le(gmem, avail_idx_gpa)
	if !ok {
		return false, false
	}
	sync.atomic_thread_fence(.Acquire)

	if avail_idx == q.last_avail_idx {
		return false, true
	}

	ring_slot := u64(q.last_avail_idx & (q.size - 1))
	ring_gpa, rok := gpa_add(q.avail_gpa, 4 + ring_slot * 2)
	if !rok {
		q.last_avail_idx += 1
		return true, false
	}
	head_idx, hok := read_u16_le(gmem, ring_gpa)
	if !hok || head_idx >= q.size {
		q.last_avail_idx += 1
		return true, false
	}

	q.last_avail_idx += 1

	// Publish avail_event so the guest driver knows when to kick again.
	if event_idx {
		if avail_event_gpa, eok := gpa_add(q.used_gpa, 4 + u64(q.size) * USED_ELEM_SIZE); eok {
			_ = write_u16_le(gmem, avail_event_gpa, q.last_avail_idx)
		}
		sync.atomic_thread_fence(.Release)
	}

	q.chain.head_idx = head_idx
	q.chain.count = 0

	cur := head_idx
	table_gpa := q.desc_gpa
	table_limit := q.size
	in_indirect := false

	for steps := 0; steps <= MAX_CHAIN_DESCS; steps += 1 {
		if cur >= table_limit {
			return true, false
		}
		addr, length, flags, next, dok := read_desc(gmem, table_gpa, cur)
		if !dok {
			return true, false
		}

		if (flags & VRING_DESC_F_INDIRECT) != 0 {
			if in_indirect || (flags & VRING_DESC_F_NEXT) != 0 || length < u32(DESC_SIZE) || (length % u32(DESC_SIZE)) != 0 {
				return true, false
			}
			if _, tok := gpa_to_slice(gmem, addr, u64(length)); !tok {
				return true, false
			}
			num_indirect := length / u32(DESC_SIZE)
			if num_indirect > MAX_CHAIN_DESCS {
				return true, false
			}
			table_gpa = addr
			table_limit = u16(num_indirect)
			cur = 0
			in_indirect = true
			continue
		}

		if _, bok := gpa_to_slice(gmem, addr, u64(length)); !bok {
			return true, false
		}

		idx := q.chain.count
		if int(idx) >= MAX_CHAIN_DESCS {
			return true, false
		}
		q.chain.addrs[idx] = addr
		q.chain.lens[idx] = length
		q.chain.flags[idx] = flags
		q.chain.count = idx + 1

		if (flags & VRING_DESC_F_NEXT) == 0 {
			return true, true
		}
		cur = next
	}

	return true, false
}

// Publishes a completed descriptor chain head and written byte count to the used ring.
queue_push_used :: proc(q: ^Queue, gmem: Guest_Mem, head_idx: u16, written_len: u32) -> bool {
	if !q.ready || q.size == 0 {
		return false
	}
	slot := u64(q.last_used_idx & (q.size - 1))
	elem_gpa, gok := gpa_add(q.used_gpa, 4 + slot * USED_ELEM_SIZE)
	if !gok {
		return false
	}
	s, ok := gpa_to_slice(gmem, elem_gpa, USED_ELEM_SIZE)
	if !ok {
		return false
	}
	endian.put_u32(s[0:4], .Little, u32(head_idx))
	endian.put_u32(s[4:8], .Little, written_len)

	sync.atomic_thread_fence(.Release)
	q.last_used_idx += 1
	used_idx_gpa, uok := gpa_add(q.used_gpa, 2)
	if !uok {
		return false
	}
	return write_u16_le(gmem, used_idx_gpa, q.last_used_idx)
}

// VirtIO 1.2 §2.7.7.2: vring_need_event(event_idx, new_idx, old_idx)
vring_need_event :: proc(event_idx, new_idx, old_idx: u16) -> bool {
	return u16(new_idx - event_idx - 1) < u16(new_idx - old_idx)
}

// Determines whether a used-buffer interrupt should be injected after advancing
// the used ring from old_used_idx to q.last_used_idx.
queue_needs_irq :: proc(q: ^Queue, gmem: Guest_Mem, old_used_idx: u16, event_idx: bool) -> bool {
	if q.last_used_idx == old_used_idx {
		return false
	}
	sync.atomic_thread_fence(.Seq_Cst)

	if event_idx {
		used_event_gpa, gok := gpa_add(q.avail_gpa, 4 + u64(q.size) * 2)
		if !gok {
			return true
		}
		used_event, ok := read_u16_le(gmem, used_event_gpa)
		if !ok {
			return true
		}
		return vring_need_event(used_event, q.last_used_idx, old_used_idx)
	}

	avail_flags, ok := read_u16_le(gmem, q.avail_gpa)
	if !ok {
		return true
	}
	return (avail_flags & VRING_AVAIL_F_NO_INTERRUPT) == 0
}
