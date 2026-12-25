package virtio

import "core:c"
import "core:encoding/endian"
import "core:mem"
import "core:sys/posix"

when ODIN_OS == .Darwin {
	foreign import libsystem_balloon "system:System.framework"

	@(default_calling_convention = "c")
	foreign libsystem_balloon {
		madvise :: proc(addr: rawptr, len: c.size_t, advice: c.int) -> c.int ---
	}

	@(private)
	DARWIN_MADV_DONTNEED :: c.int(4)
	@(private)
	DARWIN_MADV_FREE :: c.int(5)
}

// VirtIO 1.2 §5.5.3 Traditional Memory Balloon feature bits
VIRTIO_BALLOON_F_MUST_TELL_HOST :: u64(1) << 0
VIRTIO_BALLOON_F_STATS_VQ       :: u64(1) << 1
VIRTIO_BALLOON_F_DEFLATE_ON_OOM :: u64(1) << 2
VIRTIO_BALLOON_F_FREE_PAGE_HINT :: u64(1) << 3
VIRTIO_BALLOON_F_PAGE_POISON    :: u64(1) << 4
VIRTIO_BALLOON_F_REPORTING      :: u64(1) << 5

// VirtIO 1.2 §5.5.6.3 Memory Statistics tags (packed 10-byte {tag: u16le, val: u64le})
VIRTIO_BALLOON_S_SWAP_IN      :: u16(0)
VIRTIO_BALLOON_S_SWAP_OUT     :: u16(1)
VIRTIO_BALLOON_S_MAJFLT       :: u16(2)
VIRTIO_BALLOON_S_MINFLT       :: u16(3)
VIRTIO_BALLOON_S_MEMFREE      :: u16(4)
VIRTIO_BALLOON_S_MEMTOT       :: u16(5)
VIRTIO_BALLOON_S_AVAIL        :: u16(6)
VIRTIO_BALLOON_S_CACHES       :: u16(7)
VIRTIO_BALLOON_S_HTLB_PGALLOC :: u16(8)
VIRTIO_BALLOON_S_HTLB_PGFAIL  :: u16(9)
VIRTIO_BALLOON_S_NR           :: u16(10)

VIRTIO_BALLOON_STAT_SIZE :: 10

// VirtIO balloon config space offsets (all fields u32le, in units of 4 KiB pages)
BALLOON_CFG_NUM_PAGES :: u64(0x00)
BALLOON_CFG_ACTUAL    :: u64(0x04)
BALLOON_CFG_SIZE      :: u32(8)

// Guest (4 KiB Linux ARM64) vs Host (16 KiB Apple Silicon) page granules
BALLOON_GUEST_PAGE_SHIFT :: u64(12)
BALLOON_GUEST_PAGE_SIZE  :: u64(4096)
BALLOON_HOST_PAGE_SHIFT  :: u64(14)
BALLOON_HOST_PAGE_SIZE   :: u64(16384)
BALLOON_GUESTS_PER_HOST  :: u64(4)

BALLOON_QUEUE_SIZE         :: u16(256)
BALLOON_FLUSH_BATCH_CAP    :: 256
BALLOON_POLL_ACTIVE_MS     :: 5000
BALLOON_POLL_IDLE_MS       :: 10000

Balloon_Reclaim_Fn :: #type proc(ctx: rawptr, ptr: rawptr, length: u64) -> bool

Balloon_Guest_Stats :: struct {
	swap_in:      u64,
	swap_out:     u64,
	majflt:       u64,
	minflt:       u64,
	mem_free:     u64,
	mem_total:    u64,
	mem_avail:    u64,
	disk_caches:  u64,
	htlb_pgalloc: u64,
	htlb_pgfail:  u64,
	present_mask: u32,
	samples:      u64,
}

Balloon_Policy :: struct {
	min_headroom_bytes:            u64, // Absolute guest AVAIL floor (default 64 MiB)
	working_set_headroom_pct:      u32, // Headroom % of non-available working set (default 25%)
	hysteresis_bytes:              u64, // Deadband above desired_avail before inflating (default 16 MiB)
	cache_reclaim_threshold_bytes: u64, // Min disk_caches before balloon squeezes cache (default 32 MiB)
	max_inflate_step_bytes:        u64, // Max inflation per tick when squeezing page cache (default 32 MiB)
	max_free_inflate_step_bytes:   u64, // Max inflation per tick while consuming untouched free pages (default 256 MiB)
	max_deflate_step_bytes:        u64, // Max backoff deflation per tick (default 64 MiB)
	min_guest_ram_bytes:           u64, // Absolute un-ballooned guest RAM floor (default 96 MiB)
	majflt_cooldown_ticks:         u32, // Ticks to pause inflation after a MAJFLT increase (default 3)
}

Balloon_Stats :: struct {
	inflate_kicks:                u64,
	deflate_kicks:                u64,
	stats_kicks:                  u64,
	reporting_kicks:              u64,
	stats_requests:               u64,
	config_irqs:                  u64,
	used_irqs:                    u64,
	inflate_pfns:                 u64,
	deflate_pfns:                 u64,
	invalid_pfns:                 u64,
	madvise_calls:                u64,
	madvise_errors:               u64,
	inflate_bytes_reclaimed:      u64,
	reporting_bytes_reclaimed:    u64,
	total_bytes_reclaimed:        u64,
	current_inflated_guest_pages: u64,
	current_reclaimed_host_pages: u64,
	target_pages:                 u32,
	actual_pages:                 u32,
	controller_inflates:          u64,
	controller_deflates:          u64,
	controller_majflt_backoffs:   u64,
}

// Flat zero-hot-path-allocation VirtIO-MMIO Traditional Memory Balloon device.
// Tracks 4 KiB guest PFNs in a dense u64 bitmap (1 bit per 4 KiB guest page;
// 4 aligned bits = 1 nibble per 16 KiB Apple Silicon host page) so madvise()
// is only issued for completely aligned 16 KiB host pages.
Balloon_Device :: struct {
	transport:       MMIO_Transport,
	ram_size:        u64,
	num_guest_pages: u64,
	num_host_pages:  u64,

	// Pre-allocated flat bitmap: 1 bit per 4 KiB guest page (64 KiB for 2048 MiB RAM).
	// Every 16 KiB host page h owns the 4-bit nibble at word (h >> 4), shift ((h & 15) * 4).
	inflated_bitmap: []u64,
	bitmap_alloc:    mem.Allocator,

	// Inline scratch array for sorting & coalescing newly completed 16 KiB host pages.
	ready_hpages:    [BALLOON_FLUSH_BATCH_CAP]u64,

	// Config space mirror (units of 4 KiB guest pages).
	target_pages:    u32,
	actual_pages:    u32,

	// Held statsq descriptor (VirtIO 1.2 §5.5.6.3 request/response handshake).
	has_stats_buf:   bool,
	stats_head_idx:  u16,
	stats_primed:    bool,

	// Adaptive page-cache reclaim controller state.
	guest_stats:     Balloon_Guest_Stats,
	prev_majflt:     u64,
	has_prev_majflt: bool,
	majflt_cooldown: u32,
	stable_ticks:    u32,
	policy:          Balloon_Policy,

	// Optional injectable reclaim hook (defaults to madvise MADV_DONTNEED).
	reclaim_fn:      Balloon_Reclaim_Fn,
	reclaim_ctx:     rawptr,

	stats:           Balloon_Stats,
}

balloon_default_policy :: proc() -> Balloon_Policy {
	return Balloon_Policy{
		min_headroom_bytes            = 64 * 1024 * 1024,
		working_set_headroom_pct      = 25,
		hysteresis_bytes              = 16 * 1024 * 1024,
		cache_reclaim_threshold_bytes = 32 * 1024 * 1024,
		max_inflate_step_bytes        = 32 * 1024 * 1024,
		max_free_inflate_step_bytes   = 256 * 1024 * 1024,
		max_deflate_step_bytes        = 64 * 1024 * 1024,
		min_guest_ram_bytes           = 96 * 1024 * 1024,
		majflt_cooldown_ticks         = 3,
	}
}

// VirtIO 1.0+ §5.5.2 & Linux drivers/virtio/virtio_balloon.c (init_vqs) queue index mapping:
//   0: inflateq
//   1: deflateq
//   2: statsq (only if VIRTIO_BALLOON_F_STATS_VQ negotiated)
//   next: free_page_vq (only if VIRTIO_BALLOON_F_FREE_PAGE_HINT negotiated; not offered)
//   next: reporting_vq (only if VIRTIO_BALLOON_F_REPORTING negotiated)
// Absent queues return -1.
balloon_queue_indices :: proc(driver_features: u64) -> (inflate_idx, deflate_idx, stats_idx, reporting_idx: int) {
	inflate_idx = 0
	deflate_idx = 1
	stats_idx = -1
	reporting_idx = -1

	next := 2
	if (driver_features & VIRTIO_BALLOON_F_STATS_VQ) != 0 {
		stats_idx = next
		next += 1
	}
	if (driver_features & VIRTIO_BALLOON_F_FREE_PAGE_HINT) != 0 {
		next += 1
	}
	if (driver_features & VIRTIO_BALLOON_F_REPORTING) != 0 {
		reporting_idx = next
		next += 1
	}
	return
}

balloon_init :: proc(
	b: ^Balloon_Device,
	ram_size: u64,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
	allocator := context.allocator,
) {
	num_guest_pages := ram_size / BALLOON_GUEST_PAGE_SIZE
	num_host_pages := ram_size / BALLOON_HOST_PAGE_SIZE
	words := int((num_guest_pages + 63) / 64)

	b^ = Balloon_Device{
		ram_size        = ram_size,
		num_guest_pages = num_guest_pages,
		num_host_pages  = num_host_pages,
		bitmap_alloc    = allocator,
		policy          = balloon_default_policy(),
	}
	if words > 0 {
		b.inflated_bitmap = make([]u64, words, allocator)
	}

	features := VIRTIO_F_VERSION_1 |
		VIRTIO_RING_F_INDIRECT_DESC |
		VIRTIO_RING_F_EVENT_IDX |
		VIRTIO_BALLOON_F_STATS_VQ |
		VIRTIO_BALLOON_F_DEFLATE_ON_OOM |
		VIRTIO_BALLOON_F_REPORTING

	q_sizes := [4]u16{BALLOON_QUEUE_SIZE, BALLOON_QUEUE_SIZE, BALLOON_QUEUE_SIZE, BALLOON_QUEUE_SIZE}
	mmio_init(&b.transport, VIRTIO_ID_BALLOON, features, q_sizes[:], on_irq, irq_ctx)

	endian.put_u32(b.transport.config[0:4], .Little, 0)
	endian.put_u32(b.transport.config[4:8], .Little, 0)
	b.transport.config_len = BALLOON_CFG_SIZE
}

balloon_destroy :: proc(b: ^Balloon_Device) {
	if b == nil {
		return
	}
	if b.inflated_bitmap != nil {
		delete(b.inflated_bitmap, b.bitmap_alloc)
		b.inflated_bitmap = nil
	}
}

@(private)
balloon_reset_runtime :: proc(b: ^Balloon_Device) {
	if b.inflated_bitmap != nil {
		mem.zero_slice(b.inflated_bitmap)
	}
	b.target_pages = 0
	b.actual_pages = 0
	b.has_stats_buf = false
	b.stats_head_idx = 0
	b.stats_primed = false
	b.guest_stats = {}
	b.prev_majflt = 0
	b.has_prev_majflt = false
	b.majflt_cooldown = 0
	b.stable_ticks = 0
	b.stats.current_inflated_guest_pages = 0
	b.stats.current_reclaimed_host_pages = 0
	b.stats.target_pages = 0
	b.stats.actual_pages = 0
	endian.put_u32(b.transport.config[0:4], .Little, 0)
	endian.put_u32(b.transport.config[4:8], .Little, 0)
}

@(private)
balloon_max_target_pages :: proc(b: ^Balloon_Device) -> u32 {
	if b.ram_size == 0 {
		return 0
	}
	eff_min_guest_ram := min(b.policy.min_guest_ram_bytes, b.ram_size / 2)
	max_bytes := b.ram_size - eff_min_guest_ram if b.ram_size > eff_min_guest_ram else 0
	// Align down to 16 KiB host page boundary (4 guest pages).
	max_bytes &= ~(BALLOON_HOST_PAGE_SIZE - 1)
	pages := max_bytes >> BALLOON_GUEST_PAGE_SHIFT
	if pages > u64(max(u32)) {
		return max(u32)
	}
	return u32(pages)
}

// Updates config.num_pages (units of 4 KiB pages) and raises IRQ_CONFIG_CHANGE
// if the target changed. Returns true if target changed.
balloon_set_target_pages :: proc(b: ^Balloon_Device, num_pages: u32) -> bool {
	clamped := min(num_pages, balloon_max_target_pages(b))
	if clamped == b.target_pages {
		return false
	}
	b.target_pages = clamped
	b.stats.target_pages = clamped
	endian.put_u32(b.transport.config[0:4], .Little, clamped)
	b.transport.config_generation += 1
	if (b.transport.status & STATUS_DRIVER_OK) != 0 {
		b.stats.config_irqs += 1
		mmio_raise_irq(&b.transport, IRQ_CONFIG_CHANGE)
	}
	return true
}

// Synchronizes balloon config bytes and mirror fields (used on snapshot restore).
balloon_restore_state :: proc(
	b: ^Balloon_Device,
	target_pages: u32,
	actual_pages: u32,
	has_stats_buf: bool,
	stats_head_idx: u16,
) {
	if b.inflated_bitmap != nil {
		mem.zero_slice(b.inflated_bitmap)
	}
	b.target_pages = target_pages
	b.actual_pages = actual_pages
	b.has_stats_buf = has_stats_buf
	b.stats_head_idx = stats_head_idx
	b.stats_primed = has_stats_buf || target_pages > 0 || actual_pages > 0
	b.stats.target_pages = target_pages
	b.stats.actual_pages = actual_pages
	endian.put_u32(b.transport.config[0:4], .Little, target_pages)
	endian.put_u32(b.transport.config[4:8], .Little, actual_pages)
}

// Advises the host OS that an aligned 16 KiB host page range can be reclaimed.
// On macOS XNU, MADV_DONTNEED deactivates pages and MADV_FREE clears dirty bits
// without leaving sticky VM_BEHAVIOR_REUSABLE state. When running under Apple's
// Hypervisor.framework, the VMM wraps this with hv_vm_protect(0) / MEMORY_RWX so
// Stage-2 EPT references are also dropped immediately.
balloon_madvise_reclaim :: proc(ptr: rawptr, length: u64) -> bool {
	if ptr == nil || length == 0 {
		return true
	}
	when ODIN_OS == .Darwin {
		rc := madvise(ptr, c.size_t(length), DARWIN_MADV_DONTNEED)
		_ = madvise(ptr, c.size_t(length), DARWIN_MADV_FREE)
		return rc == 0
	} else {
		return posix.posix_madvise(ptr, c.size_t(length), .DONTNEED) == .NONE
	}
}

@(private)
balloon_reclaim_range :: proc(b: ^Balloon_Device, gmem: Guest_Mem, offset: u64, length: u64, is_reporting: bool) {
	if length == 0 || gmem.ptr == nil {
		return
	}
	if (offset & (BALLOON_HOST_PAGE_SIZE - 1)) != 0 || (length & (BALLOON_HOST_PAGE_SIZE - 1)) != 0 {
		return
	}
	if length > gmem.size || offset > gmem.size - length {
		return
	}

	target_ptr := rawptr(uintptr(gmem.ptr) + uintptr(offset))
	b.stats.madvise_calls += 1
	ok: bool
	if b.reclaim_fn != nil {
		ok = b.reclaim_fn(b.reclaim_ctx, target_ptr, length)
	} else {
		ok = balloon_madvise_reclaim(target_ptr, length)
	}
	if !ok {
		b.stats.madvise_errors += 1
		return
	}
	if is_reporting {
		b.stats.reporting_bytes_reclaimed += length
	} else {
		b.stats.inflate_bytes_reclaimed += length
	}
	b.stats.total_bytes_reclaimed += length
}

// In-place Shell sort for small fixed-size host page index batches (zero allocs).
@(private)
sort_u64_inplace :: proc(items: []u64) {
	n := len(items)
	gap := n / 2
	for gap > 0 {
		for i := gap; i < n; i += 1 {
			v := items[i]
			j := i
			for j >= gap && items[j - gap] > v {
				items[j] = items[j - gap]
				j -= gap
			}
			items[j] = v
		}
		gap /= 2
	}
}

@(private)
balloon_flush_ready_hpages :: proc(b: ^Balloon_Device, gmem: Guest_Mem, count: int) {
	if count <= 0 {
		return
	}
	items := b.ready_hpages[:count]
	if count > 1 {
		sort_u64_inplace(items)
	}

	run_start := items[0]
	run_end := run_start + 1
	for i := 1; i < count; i += 1 {
		h := items[i]
		if h < run_end {
			// Duplicate (defensive)
			continue
		}
		if h == run_end {
			run_end += 1
		} else {
			off := run_start << BALLOON_HOST_PAGE_SHIFT
			length := (run_end - run_start) << BALLOON_HOST_PAGE_SHIFT
			balloon_reclaim_range(b, gmem, off, length, false)
			run_start = h
			run_end = h + 1
		}
	}
	off := run_start << BALLOON_HOST_PAGE_SHIFT
	length := (run_end - run_start) << BALLOON_HOST_PAGE_SHIFT
	balloon_reclaim_range(b, gmem, off, length, false)
}

@(private)
balloon_inflate_pfn :: proc(b: ^Balloon_Device, gmem: Guest_Mem, pfn: u32, ready_cnt: ^int) {
	gpa := u64(pfn) << BALLOON_GUEST_PAGE_SHIFT
	if gpa < gmem.gpa_base {
		b.stats.invalid_pfns += 1
		return
	}
	off := gpa - gmem.gpa_base
	if off >= gmem.size || gmem.size - off < BALLOON_GUEST_PAGE_SIZE {
		b.stats.invalid_pfns += 1
		return
	}
	gpage := off >> BALLOON_GUEST_PAGE_SHIFT
	if gpage >= b.num_guest_pages {
		b.stats.invalid_pfns += 1
		return
	}

	b.stats.inflate_pfns += 1
	word_idx := gpage >> 6
	bit_mask := u64(1) << (gpage & 63)
	if (b.inflated_bitmap[word_idx] & bit_mask) != 0 {
		return
	}

	hpage := gpage >> 2
	nibble_shift := (hpage & 15) * 4
	nibble_mask := u64(0xF) << nibble_shift

	was_full := (b.inflated_bitmap[word_idx] & nibble_mask) == nibble_mask
	b.inflated_bitmap[word_idx] |= bit_mask
	b.stats.current_inflated_guest_pages += 1

	if !was_full && (b.inflated_bitmap[word_idx] & nibble_mask) == nibble_mask {
		b.stats.current_reclaimed_host_pages += 1
		if ready_cnt^ >= BALLOON_FLUSH_BATCH_CAP {
			balloon_flush_ready_hpages(b, gmem, ready_cnt^)
			ready_cnt^ = 0
		}
		b.ready_hpages[ready_cnt^] = hpage
		ready_cnt^ += 1
	}
}

@(private)
balloon_deflate_pfn :: proc(b: ^Balloon_Device, gmem: Guest_Mem, pfn: u32) {
	gpa := u64(pfn) << BALLOON_GUEST_PAGE_SHIFT
	if gpa < gmem.gpa_base {
		b.stats.invalid_pfns += 1
		return
	}
	off := gpa - gmem.gpa_base
	if off >= gmem.size || gmem.size - off < BALLOON_GUEST_PAGE_SIZE {
		b.stats.invalid_pfns += 1
		return
	}
	gpage := off >> BALLOON_GUEST_PAGE_SHIFT
	if gpage >= b.num_guest_pages {
		b.stats.invalid_pfns += 1
		return
	}

	b.stats.deflate_pfns += 1
	word_idx := gpage >> 6
	bit_mask := u64(1) << (gpage & 63)
	if (b.inflated_bitmap[word_idx] & bit_mask) == 0 {
		return
	}

	hpage := gpage >> 2
	nibble_shift := (hpage & 15) * 4
	nibble_mask := u64(0xF) << nibble_shift

	was_full := (b.inflated_bitmap[word_idx] & nibble_mask) == nibble_mask
	b.inflated_bitmap[word_idx] &= ~bit_mask
	if b.stats.current_inflated_guest_pages > 0 {
		b.stats.current_inflated_guest_pages -= 1
	}
	if was_full && b.stats.current_reclaimed_host_pages > 0 {
		b.stats.current_reclaimed_host_pages -= 1
	}
}

@(private)
balloon_process_pfn_queue :: proc(b: ^Balloon_Device, queue_idx: int, is_inflate: bool, gmem: Guest_Mem) {
	if queue_idx < 0 || u32(queue_idx) >= b.transport.num_queues {
		return
	}
	q := &b.transport.queues[queue_idx]
	if !q.ready || q.size == 0 {
		return
	}
	if is_inflate {
		b.stats.inflate_kicks += 1
	} else {
		b.stats.deflate_kicks += 1
	}

	event_idx := mmio_has_feature(&b.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx
	ready_cnt := 0
	max_chains := int(q.size)

	for drained := 0; drained < max_chains; drained += 1 {
		has_item, valid := queue_pop(q, gmem, event_idx)
		if !has_item {
			break
		}
		if valid {
			carry: [4]u8
			carry_len := 0
			for i in u16(0) ..< q.chain.count {
				if (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0 {
					continue
				}
				seg_len := u64(q.chain.lens[i])
				if seg_len == 0 {
					continue
				}
				seg, ok := gpa_to_slice(gmem, q.chain.addrs[i], seg_len)
				if !ok {
					continue
				}
				pos := 0
				if carry_len > 0 {
					need := 4 - carry_len
					take := min(need, len(seg))
					copy(carry[carry_len : carry_len + take], seg[:take])
					carry_len += take
					pos += take
					if carry_len == 4 {
						pfn, _ := endian.get_u32(carry[:], .Little)
						if is_inflate {
							balloon_inflate_pfn(b, gmem, pfn, &ready_cnt)
						} else {
							balloon_deflate_pfn(b, gmem, pfn)
						}
						carry_len = 0
					}
				}
				for pos + 4 <= len(seg) {
					pfn, _ := endian.get_u32(seg[pos : pos + 4], .Little)
					if is_inflate {
						balloon_inflate_pfn(b, gmem, pfn, &ready_cnt)
					} else {
						balloon_deflate_pfn(b, gmem, pfn)
					}
					pos += 4
				}
				if pos < len(seg) {
					rem := len(seg) - pos
					copy(carry[:rem], seg[pos:])
					carry_len = rem
				}
			}
		}
		_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
	}

	if is_inflate && ready_cnt > 0 {
		balloon_flush_ready_hpages(b, gmem, ready_cnt)
	}

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		b.stats.used_irqs += 1
		mmio_raise_irq(&b.transport, IRQ_USED_BUFFER)
	}
}

@(private)
balloon_apply_stat_entry :: proc(gs: ^Balloon_Guest_Stats, tag: u16, val: u64) {
	switch tag {
	case VIRTIO_BALLOON_S_SWAP_IN:      gs.swap_in = val
	case VIRTIO_BALLOON_S_SWAP_OUT:     gs.swap_out = val
	case VIRTIO_BALLOON_S_MAJFLT:       gs.majflt = val
	case VIRTIO_BALLOON_S_MINFLT:       gs.minflt = val
	case VIRTIO_BALLOON_S_MEMFREE:      gs.mem_free = val
	case VIRTIO_BALLOON_S_MEMTOT:       gs.mem_total = val
	case VIRTIO_BALLOON_S_AVAIL:        gs.mem_avail = val
	case VIRTIO_BALLOON_S_CACHES:       gs.disk_caches = val
	case VIRTIO_BALLOON_S_HTLB_PGALLOC: gs.htlb_pgalloc = val
	case VIRTIO_BALLOON_S_HTLB_PGFAIL:  gs.htlb_pgfail = val
	case:
		return
	}
	gs.present_mask |= u32(1) << tag
}

// Adaptive page-cache reclaim controller (invoked on each statsq sample).
// Preserves generous guest headroom (max(64 MiB, 25% of non-available working set)),
// steps smoothly, immediately backs off on low AVAIL or rising MAJFLT, and stays
// completely quiet on idle containers with small page cache.
balloon_controller_step :: proc(b: ^Balloon_Device) {
	gs := &b.guest_stats
	p := &b.policy

	has_tot := (gs.present_mask & (u32(1) << VIRTIO_BALLOON_S_MEMTOT)) != 0
	has_avail := (gs.present_mask & (u32(1) << VIRTIO_BALLOON_S_AVAIL)) != 0
	has_free := (gs.present_mask & (u32(1) << VIRTIO_BALLOON_S_MEMFREE)) != 0
	has_caches := (gs.present_mask & (u32(1) << VIRTIO_BALLOON_S_CACHES)) != 0
	has_majflt := (gs.present_mask & (u32(1) << VIRTIO_BALLOON_S_MAJFLT)) != 0

	if !has_tot || gs.mem_total == 0 || (!has_avail && !has_free) {
		return
	}

	avail := gs.mem_avail if has_avail else gs.mem_free
	mem_free := gs.mem_free if has_free else avail
	// With F_DEFLATE_ON_OOM negotiated, Linux keeps MemTotal unchanged as balloon
	// pages are allocated; exclude ballooned pages so they aren't counted as guest working set.
	effective_total := gs.mem_total
	if mmio_has_feature(&b.transport, VIRTIO_BALLOON_F_DEFLATE_ON_OOM) {
		balloon_bytes := u64(b.actual_pages) << BALLOON_GUEST_PAGE_SHIFT
		effective_total = gs.mem_total - balloon_bytes if gs.mem_total > balloon_bytes else 0
	}
	used_bytes := effective_total - avail if effective_total > avail else 0

	eff_min_guest_ram := min(p.min_guest_ram_bytes, b.ram_size / 2)
	eff_min_headroom := min(p.min_headroom_bytes, eff_min_guest_ram)
	max_target_pages := balloon_max_target_pages(b)

	pct := u64(p.working_set_headroom_pct)
	ws_headroom := (used_bytes / 100) * pct + ((used_bytes % 100) * pct) / 100
	desired_avail := max(eff_min_headroom, ws_headroom)

	majflt_rose := false
	if has_majflt {
		if b.has_prev_majflt && gs.majflt > b.prev_majflt {
			majflt_rose = true
		}
		b.prev_majflt = gs.majflt
		b.has_prev_majflt = true
	}

	// 1. Immediate backoff / deflate on low AVAIL or rising MAJFLT while inflated.
	if avail < desired_avail || (majflt_rose && b.target_pages > 0) {
		b.stable_ticks = 0
		if majflt_rose {
			b.majflt_cooldown = p.majflt_cooldown_ticks
			b.stats.controller_majflt_backoffs += 1
		}
		if b.target_pages > 0 {
			deficit := (desired_avail - avail) if avail < desired_avail else p.max_deflate_step_bytes
			step_bytes := deficit
			if majflt_rose && step_bytes < p.max_deflate_step_bytes {
				step_bytes = p.max_deflate_step_bytes
			}
			// Cap per-tick deflation unless critically below half the floor.
			if avail >= eff_min_headroom / 2 && step_bytes > p.max_deflate_step_bytes {
				step_bytes = p.max_deflate_step_bytes
			}
			step_bytes = (step_bytes + BALLOON_HOST_PAGE_SIZE - 1) & ~(BALLOON_HOST_PAGE_SIZE - 1)
			step_pages := u32(min(step_bytes >> BALLOON_GUEST_PAGE_SHIFT, u64(max(u32))))
			base_pages := min(b.target_pages, b.actual_pages) if b.actual_pages < b.target_pages else b.target_pages
			new_target := base_pages - step_pages if base_pages > step_pages else 0
			if balloon_set_target_pages(b, new_target) {
				b.stats.controller_deflates += 1
			}
		}
		return
	}

	// 2. Cooldown after recent major page faults: hold steady without inflating.
	if b.majflt_cooldown > 0 {
		b.majflt_cooldown -= 1
		b.stable_ticks = 0
		return
	}

	// 3. Gentle adaptive inflation to reclaim stale page cache above headroom + hysteresis.
	// Note: freed heap is already reclaimed immediately by F_REPORTING; when the guest
	// reports disk_caches, only squeeze when disk_caches exceeds cache_reclaim_threshold_bytes.
	cache_eligible := !has_caches || gs.disk_caches >= p.cache_reclaim_threshold_bytes
	if cache_eligible && avail > desired_avail + p.hysteresis_bytes && b.target_pages < max_target_pages {
		excess := avail - desired_avail
		step_bytes: u64
		if mem_free > desired_avail + p.hysteresis_bytes {
			// Fast gear while traversing untouched free pages (zero eviction cost).
			free_excess := mem_free - desired_avail
			step_bytes = min(min(excess, free_excess), p.max_free_inflate_step_bytes)
		} else {
			// Gentle gear while actively squeezing stale Linux page cache.
			step_bytes = min(excess, p.max_inflate_step_bytes)
		}
		step_bytes &= ~(BALLOON_HOST_PAGE_SIZE - 1)
		if step_bytes >= BALLOON_HOST_PAGE_SIZE {
			step_pages := u32(min(step_bytes >> BALLOON_GUEST_PAGE_SHIFT, u64(max(u32))))
			// Never run far ahead of what the guest has actually inflated.
			base_pages := min(b.target_pages, b.actual_pages)
			cand := u64(base_pages) + u64(step_pages)
			new_target := u32(min(cand, u64(max_target_pages)))
			if new_target > b.target_pages {
				b.stable_ticks = 0
				if balloon_set_target_pages(b, new_target) {
					b.stats.controller_inflates += 1
				}
				return
			}
		}
	}

	// 4. Steady state: allow stats pump to relax to longer idle interval.
	if b.stable_ticks < max(u32) {
		b.stable_ticks += 1
	}
}

@(private)
balloon_process_stats :: proc(b: ^Balloon_Device, queue_idx: int, gmem: Guest_Mem, count_empty_kick := true) {
	if queue_idx < 0 || u32(queue_idx) >= b.transport.num_queues {
		return
	}
	q := &b.transport.queues[queue_idx]
	if !q.ready || q.size == 0 {
		return
	}
	if count_empty_kick {
		b.stats.stats_kicks += 1
	}
	event_idx := mmio_has_feature(&b.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx
	popped_any := false
	max_chains := int(q.size)

	for drained := 0; drained < max_chains; drained += 1 {
		has_item, valid := queue_pop(q, gmem, event_idx)
		if !has_item {
			break
		}
		if !count_empty_kick && !popped_any {
			b.stats.stats_kicks += 1
		}
		popped_any = true
		if !valid {
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}

		// Parse packed 10-byte {tag: u16le, val: u64le} entries across the descriptor chain.
		fresh: Balloon_Guest_Stats
		fresh.samples = b.guest_stats.samples + 1
		carry: [VIRTIO_BALLOON_STAT_SIZE]u8
		carry_len := 0
		for i in u16(0) ..< q.chain.count {
			if (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0 {
				continue
			}
			seg_len := u64(q.chain.lens[i])
			if seg_len == 0 {
				continue
			}
			seg, ok := gpa_to_slice(gmem, q.chain.addrs[i], seg_len)
			if !ok {
				continue
			}
			pos := 0
			if carry_len > 0 {
				need := VIRTIO_BALLOON_STAT_SIZE - carry_len
				take := min(need, len(seg))
				copy(carry[carry_len : carry_len + take], seg[:take])
				carry_len += take
				pos += take
				if carry_len == VIRTIO_BALLOON_STAT_SIZE {
					tag, _ := endian.get_u16(carry[0:2], .Little)
					val, _ := endian.get_u64(carry[2:10], .Little)
					balloon_apply_stat_entry(&fresh, tag, val)
					carry_len = 0
				}
			}
			for pos + VIRTIO_BALLOON_STAT_SIZE <= len(seg) {
				tag, _ := endian.get_u16(seg[pos : pos + 2], .Little)
				val, _ := endian.get_u64(seg[pos + 2 : pos + 10], .Little)
				balloon_apply_stat_entry(&fresh, tag, val)
				pos += VIRTIO_BALLOON_STAT_SIZE
			}
			if pos < len(seg) {
				rem := len(seg) - pos
				copy(carry[:rem], seg[pos:])
				carry_len = rem
			}
		}

		// Per VirtIO 1.2 §5.5.6.3: hold the latest buffer instead of immediately returning
		// it to the used ring; returning it later via balloon_request_stats() asks the
		// guest for the next stats snapshot.
		if b.has_stats_buf {
			_ = queue_push_used(q, gmem, b.stats_head_idx, 0)
		}
		b.has_stats_buf = true
		b.stats_head_idx = q.chain.head_idx

		// VirtIO 1.2 §5.5.6.3: the very first buffer sent by the driver only primes
		// the stats queue and MUST NOT be parsed as memory statistics.
		if !b.stats_primed {
			b.stats_primed = true
			continue
		}

		if fresh.present_mask != 0 {
			b.guest_stats = fresh
			balloon_controller_step(b)
		}
	}

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		b.stats.used_irqs += 1
		mmio_raise_irq(&b.transport, IRQ_USED_BUFFER)
	}
}

@(private)
balloon_process_reporting :: proc(b: ^Balloon_Device, queue_idx: int, gmem: Guest_Mem) {
	if queue_idx < 0 || u32(queue_idx) >= b.transport.num_queues {
		return
	}
	q := &b.transport.queues[queue_idx]
	if !q.ready || q.size == 0 {
		return
	}
	b.stats.reporting_kicks += 1
	event_idx := mmio_has_feature(&b.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx
	max_chains := int(q.size)

	for drained := 0; drained < max_chains; drained += 1 {
		has_item, valid := queue_pop(q, gmem, event_idx)
		if !has_item {
			break
		}
		if valid {
			for i in u16(0) ..< q.chain.count {
				addr := q.chain.addrs[i]
				length := u64(q.chain.lens[i])
				if length == 0 || addr < gmem.gpa_base {
					if length > 0 {
						b.stats.invalid_pfns += 1
					}
					continue
				}
				off := addr - gmem.gpa_base
				if length > gmem.size || off > gmem.size - length {
					b.stats.invalid_pfns += 1
					continue
				}
				end_off := off + length
				// Align INWARD to 16 KiB Apple Silicon host pages so partial
				// leading/trailing 4 KiB guest pages are never corrupted.
				aligned_start := (off + BALLOON_HOST_PAGE_SIZE - 1) & ~(BALLOON_HOST_PAGE_SIZE - 1)
				aligned_end := end_off & ~(BALLOON_HOST_PAGE_SIZE - 1)
				if aligned_end > aligned_start && aligned_end <= gmem.size {
					balloon_reclaim_range(b, gmem, aligned_start, aligned_end - aligned_start, true)
				}
			}
		} else {
			b.stats.invalid_pfns += 1
		}
		_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
	}

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		b.stats.used_irqs += 1
		mmio_raise_irq(&b.transport, IRQ_USED_BUFFER)
	}
}

// Dispatches a virtqueue kick using the negotiated VirtIO 1.0+ queue indices.
balloon_handle_kick :: proc(b: ^Balloon_Device, queue_idx: int, gmem: Guest_Mem) {
	inflate_idx, deflate_idx, stats_idx, reporting_idx := balloon_queue_indices(b.transport.driver_features)
	switch queue_idx {
	case inflate_idx:
		balloon_process_pfn_queue(b, queue_idx, true, gmem)
	case deflate_idx:
		balloon_process_pfn_queue(b, queue_idx, false, gmem)
	case stats_idx:
		if stats_idx >= 0 {
			balloon_process_stats(b, queue_idx, gmem)
		}
	case reporting_idx:
		if reporting_idx >= 0 {
			balloon_process_reporting(b, queue_idx, gmem)
		}
	}
}

// Handles an MMIO write to the balloon device:
//  - Enforces read-only config.num_pages [0..4) while allowing guest writes to config.actual [4..8)
//  - Resets balloon runtime state on MMIO_STATUS == 0
//  - Dispatches QueueNotify kicks via negotiated queue indices
balloon_mmio_write :: proc(b: ^Balloon_Device, offset: u64, value: u64, access_bytes: u64, gmem: Guest_Mem) {
	if offset >= MMIO_CONFIG_SPACE {
		cfg_off := offset - MMIO_CONFIG_SPACE
		// Only config.actual [4..8) is guest-writable; ignore writes to num_pages [0..4).
		if cfg_off < BALLOON_CFG_ACTUAL || cfg_off >= u64(BALLOON_CFG_SIZE) {
			return
		}
		n := min(access_bytes, u64(BALLOON_CFG_SIZE) - cfg_off)
		switch n {
		case 1:
			b.transport.config[cfg_off] = u8(value)
		case 2:
			endian.put_u16(b.transport.config[cfg_off : cfg_off + 2], .Little, u16(value))
		case 4:
			endian.put_u32(b.transport.config[cfg_off : cfg_off + 4], .Little, u32(value))
		case:
			for i in u64(0) ..< n {
				b.transport.config[cfg_off + i] = u8(value >> (i * 8))
			}
		}
		actual, _ := endian.get_u32(b.transport.config[4:8], .Little)
		b.actual_pages = actual
		b.stats.actual_pages = actual
		return
	}

	if offset == MMIO_STATUS && u32(value) == 0 {
		mmio_reset(&b.transport)
		balloon_reset_runtime(b)
		return
	}

	prev_status := b.transport.status
	if q_idx, kicked := mmio_write(&b.transport, offset, value, access_bytes); kicked {
		balloon_handle_kick(b, q_idx, gmem)
	} else if offset == MMIO_STATUS &&
		(prev_status & STATUS_DRIVER_OK) == 0 &&
		(b.transport.status & STATUS_DRIVER_OK) != 0 {
		// Linux drivers/virtio/virtio_balloon.c (init_vqs) posts and kicks the initial
		// stats_vq priming buffer BEFORE calling virtio_device_ready() (STATUS_DRIVER_OK).
		// Drain any pending priming descriptor once DRIVER_OK is set.
		_, _, stats_idx, _ := balloon_queue_indices(b.transport.driver_features)
		if stats_idx >= 0 {
			balloon_process_stats(b, stats_idx, gmem, false)
		}
	}
}

// Returns true when the guest driver is live and has parked a statsq buffer ready
// for the host to return in order to request a fresh memory stats sample.
balloon_can_request_stats :: proc(b: ^Balloon_Device) -> bool {
	if b == nil || !b.has_stats_buf {
		return false
	}
	if (b.transport.status & STATUS_DRIVER_OK) == 0 {
		return false
	}
	_, _, stats_idx, _ := balloon_queue_indices(b.transport.driver_features)
	return stats_idx >= 0 && u32(stats_idx) < b.transport.num_queues && b.transport.queues[stats_idx].ready
}

// Returns the held statsq buffer to the used ring and raises IRQ_USED_BUFFER,
// prompting the guest Linux driver to send updated memory statistics.
balloon_request_stats :: proc(b: ^Balloon_Device, gmem: Guest_Mem) -> bool {
	if !balloon_can_request_stats(b) {
		return false
	}
	_, _, stats_idx, _ := balloon_queue_indices(b.transport.driver_features)
	q := &b.transport.queues[stats_idx]
	event_idx := mmio_has_feature(&b.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx

	if !queue_push_used(q, gmem, b.stats_head_idx, 0) {
		return false
	}
	b.has_stats_buf = false
	b.stats.stats_requests += 1

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		b.stats.used_irqs += 1
		mmio_raise_irq(&b.transport, IRQ_USED_BUFFER)
	}
	return true
}

// Returns the recommended stats polling interval (5 s when active/adjusting,
// 10 s once steady-state idle to keep idle host CPU near 0%).
balloon_next_poll_interval_ms :: proc(b: ^Balloon_Device) -> int {
	if b == nil {
		return BALLOON_POLL_IDLE_MS
	}
	if b.stable_ticks >= 2 && b.target_pages == b.actual_pages {
		return BALLOON_POLL_IDLE_MS
	}
	return BALLOON_POLL_ACTIVE_MS
}
