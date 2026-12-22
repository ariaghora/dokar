package virtio

import "core:encoding/endian"
import "core:sync"
import "../net"

VIRTIO_NET_F_MTU    :: u64(1) << 3
VIRTIO_NET_F_MAC    :: u64(1) << 5
VIRTIO_NET_F_STATUS :: u64(1) << 16

VIRTIO_NET_S_LINK_UP :: u16(1)

VIRTIO_NET_HDR_SIZE :: 12
NET_QUEUE_RX        :: 0
NET_QUEUE_TX        :: 1
NET_QUEUE_SIZE      :: u16(512)
NET_DEFAULT_MTU     :: u16(1500)
NET_MAX_FRAME_SIZE  :: 2048

Net_Stats :: struct {
	tx_kicks:   u64,
	rx_kicks:   u64,
	tx_packets: u64,
	tx_bytes:   u64,
	tx_errors:  u64,
	rx_packets: u64,
	rx_bytes:   u64,
	rx_errors:  u64,
	irqs:       u64,
}

Net_Device :: struct {
	transport:  MMIO_Transport,
	stack:      ^net.Stack,
	mac:        [6]u8,
	mtu:        u16,
	tx_scratch: [NET_MAX_FRAME_SIZE]u8,
	stats:      Net_Stats,
}

net_init :: proc(
	d: ^Net_Device,
	stack: ^net.Stack,
	mac: [6]u8 = net.DEFAULT_GUEST_MAC,
	mtu: u16 = NET_DEFAULT_MTU,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
) {
	d^ = Net_Device{
		stack = stack,
		mac   = mac,
		mtu   = mtu if mtu >= 68 else NET_DEFAULT_MTU,
	}

	features := VIRTIO_F_VERSION_1 |
		VIRTIO_RING_F_INDIRECT_DESC |
		VIRTIO_RING_F_EVENT_IDX |
		VIRTIO_NET_F_MAC |
		VIRTIO_NET_F_STATUS |
		VIRTIO_NET_F_MTU

	q_sizes := [2]u16{NET_QUEUE_SIZE, NET_QUEUE_SIZE}
	mmio_init(&d.transport, VIRTIO_ID_NET, features, q_sizes[:], on_irq, irq_ctx)

	// VirtIO 1.2 §5.1.4 net device configuration layout (>= 0x100):
	//   [0..6]   mac[6]
	//   [6..8]   status (u16le) = VIRTIO_NET_S_LINK_UP
	//   [8..10]  max_virtqueue_pairs (u16le) = 1
	//   [10..12] mtu (u16le) = 1500
	mac_v := mac
	copy(d.transport.config[0:6], mac_v[:])
	endian.put_u16(d.transport.config[6:8], .Little, VIRTIO_NET_S_LINK_UP)
	endian.put_u16(d.transport.config[8:10], .Little, 1)
	endian.put_u16(d.transport.config[10:12], .Little, d.mtu)
	d.transport.config_len = 12

	if stack != nil {
		stack.guest_mac = mac
	}
}

// Drains the entire TX available ring (queue 1) in one batch, stripping the
// 12-byte virtio_net_hdr_v1 prefix and forwarding each raw Ethernet frame to
// the user-space network stack. Coalesces at most one SPI interrupt. Zero allocs.
net_process_tx :: proc(d: ^Net_Device, gmem: Guest_Mem) -> int {
	q := &d.transport.queues[NET_QUEUE_TX]
	if !q.ready {
		return 0
	}
	d.stats.tx_kicks += 1
	event_idx := mmio_has_feature(&d.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx
	processed := 0

	for {
		has_item, valid := queue_pop(q, gmem, event_idx)
		if !has_item {
			break
		}
		if !valid || q.chain.count == 0 {
			d.stats.tx_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}

		total_len := 0
		bad := false
		for i in u16(0) ..< q.chain.count {
			if (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0 {
				continue
			}
			seg_len := int(q.chain.lens[i])
			if seg_len == 0 {
				continue
			}
			if total_len + seg_len > NET_MAX_FRAME_SIZE {
				bad = true
				break
			}
			seg, ok := gpa_to_slice(gmem, q.chain.addrs[i], u64(seg_len))
			if !ok {
				bad = true
				break
			}
			copy(d.tx_scratch[total_len : total_len + seg_len], seg)
			total_len += seg_len
		}

		if bad || total_len < VIRTIO_NET_HDR_SIZE + net.ETH_HDR_LEN {
			d.stats.tx_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}

		frame := d.tx_scratch[VIRTIO_NET_HDR_SIZE:total_len]
		if d.stack != nil {
			net.stack_push_tx_frame(d.stack, frame)
		}
		d.stats.tx_packets += 1
		sync.atomic_add_explicit(&d.stats.tx_bytes, u64(len(frame)), .Relaxed)
		processed += 1

		_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
	}

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		d.stats.irqs += 1
		mmio_raise_irq(&d.transport, IRQ_USED_BUFFER)
	}
	return processed
}

// Writes a single Ethernet frame (prepended with zeroed 12-byte virtio_net_hdr_v1
// with num_buffers = 1) into the already-popped RX descriptor chain q.chain.
@(private)
net_write_rx_chain :: proc(q: ^Queue, gmem: Guest_Mem, frame: []u8) -> (written: u32, ok: bool) {
	hdr: [VIRTIO_NET_HDR_SIZE]u8
	endian.put_u16(hdr[10:12], .Little, 1) // num_buffers = 1

	total_needed := VIRTIO_NET_HDR_SIZE + len(frame)

	// First pass: verify total device-writable capacity across chain
	cap_total := 0
	for i in u16(0) ..< q.chain.count {
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0 {
			cap_total += int(q.chain.lens[i])
		}
	}
	if cap_total < total_needed {
		return 0, false
	}

	// Second pass: scatter-copy [hdr (12B), frame (N bytes)] into guest RAM
	hdr_pos := 0
	frm_pos := 0
	for i in u16(0) ..< q.chain.count {
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) == 0 {
			continue
		}
		seg_len := int(q.chain.lens[i])
		if seg_len == 0 {
			continue
		}
		dst, sok := gpa_to_slice(gmem, q.chain.addrs[i], u64(seg_len))
		if !sok {
			return 0, false
		}
		off := 0
		if hdr_pos < VIRTIO_NET_HDR_SIZE {
			n := min(VIRTIO_NET_HDR_SIZE - hdr_pos, seg_len - off)
			copy(dst[off : off + n], hdr[hdr_pos : hdr_pos + n])
			hdr_pos += n
			off += n
		}
		if off < seg_len && frm_pos < len(frame) {
			n := min(len(frame) - frm_pos, seg_len - off)
			copy(dst[off : off + n], frame[frm_pos : frm_pos + n])
			frm_pos += n
			off += n
		}
		if hdr_pos >= VIRTIO_NET_HDR_SIZE && frm_pos >= len(frame) {
			break
		}
	}
	return u32(total_needed), true
}

// Injects a single raw Ethernet frame directly into the next available guest RX
// descriptor chain (queue 0), prepending the 12-byte virtio_net_hdr_v1.
net_inject_rx_frame :: proc(d: ^Net_Device, gmem: Guest_Mem, frame: []u8) -> bool {
	q := &d.transport.queues[NET_QUEUE_RX]
	if !q.ready {
		return false
	}
	event_idx := mmio_has_feature(&d.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx

	has_item, valid := queue_pop(q, gmem, event_idx)
	if !has_item {
		return false
	}
	if !valid || q.chain.count == 0 {
		d.stats.rx_errors += 1
		_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
		return false
	}
	written, ok := net_write_rx_chain(q, gmem, frame)
	if !ok {
		d.stats.rx_errors += 1
		_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
		return false
	}

	_ = queue_push_used(q, gmem, q.chain.head_idx, written)
	d.stats.rx_packets += 1
	sync.atomic_add_explicit(&d.stats.rx_bytes, u64(len(frame)), .Relaxed)

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		d.stats.irqs += 1
		mmio_raise_irq(&d.transport, IRQ_USED_BUFFER)
	}
	return true
}

// Drains all queued RX frames from d.stack into guest RX descriptor chains
// (queue 0) in one batch and raises at most one coalesced SPI interrupt.
net_flush_rx :: proc(d: ^Net_Device, gmem: Guest_Mem) -> int {
	if d.stack == nil {
		return 0
	}
	q := &d.transport.queues[NET_QUEUE_RX]
	if !q.ready {
		return 0
	}
	event_idx := mmio_has_feature(&d.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx
	delivered := 0

	for {
		frame, has_frame := net.stack_peek_rx_frame(d.stack)
		if !has_frame {
			break
		}
		has_item, valid := queue_pop(q, gmem, event_idx)
		if !has_item {
			// Guest has no posted RX buffers right now; keep frame queued.
			break
		}
		if !valid || q.chain.count == 0 {
			d.stats.rx_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}
		written, ok := net_write_rx_chain(q, gmem, frame)
		if !ok {
			d.stats.rx_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}
		net.stack_consume_rx_frame(d.stack)
		_ = queue_push_used(q, gmem, q.chain.head_idx, written)
		d.stats.rx_packets += 1
		sync.atomic_add_explicit(&d.stats.rx_bytes, u64(len(frame)), .Relaxed)
		delivered += 1
	}

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		d.stats.irqs += 1
		mmio_raise_irq(&d.transport, IRQ_USED_BUFFER)
	}
	return delivered
}

// Dispatches a guest QueueNotify kick for either RX (queue 0) or TX (queue 1).
net_handle_kick :: proc(d: ^Net_Device, queue_idx: int, gmem: Guest_Mem) {
	switch queue_idx {
	case NET_QUEUE_RX:
		d.stats.rx_kicks += 1
		_ = net_flush_rx(d, gmem)
	case NET_QUEUE_TX:
		_ = net_process_tx(d, gmem)
		_ = net_flush_rx(d, gmem)
	}
}

// Polls the underlying host network stack and flushes ready inbound frames into
// guest RAM via queue 0.
net_poll :: proc(d: ^Net_Device, gmem: Guest_Mem, timeout_ms: i32) -> int {
	if d.stack == nil {
		return 0
	}
	_ = net.stack_poll(d.stack, timeout_ms)
	return net_flush_rx(d, gmem)
}
