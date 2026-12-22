package virtio

import "core:c"
import "core:encoding/endian"
import "core:sys/posix"
import "core:testing"

@(private)
Reclaim_Call :: struct {
	offset: u64,
	length: u64,
}

@(private)
Reclaim_Recorder :: struct {
	base_ptr: uintptr,
	calls:    [dynamic]Reclaim_Call,
}

@(private)
record_reclaim :: proc(ctx: rawptr, ptr: rawptr, length: u64) -> bool {
	rec := (^Reclaim_Recorder)(ctx)
	off := u64(uintptr(ptr) - rec.base_ptr)
	append(&rec.calls, Reclaim_Call{offset = off, length = length})
	return true
}

@(private)
setup_balloon_queue :: proc(
	b: ^Balloon_Device,
	gmem: Guest_Mem,
	q_idx: u32,
	qsize: u16,
	desc_off, avail_off, used_off: u64,
) {
	tr := &b.transport
	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, u64(q_idx), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (gmem.gpa_base + desc_off) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (gmem.gpa_base + desc_off) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (gmem.gpa_base + avail_off) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (gmem.gpa_base + avail_off) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (gmem.gpa_base + used_off) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (gmem.gpa_base + used_off) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)
}

@(private)
negotiate_balloon_features :: proc(t: ^testing.T, b: ^Balloon_Device, features: u64) {
	tr := &b.transport
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER), 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 0, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, features & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 1, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, (features >> 32) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK), 4)
	testing.expect(t, (mmio_read(tr, MMIO_STATUS, 4) & u64(STATUS_FEATURES_OK)) != 0, "FEATURES_OK must stick")
}

@(test)
test_balloon_feature_and_queue_index_negotiation :: proc(t: ^testing.T) {
	// Verify exact VirtIO 1.0 §5.5.2 / Linux init_vqs queue index assignment across all feature combos.
	inf, def, st, rep := balloon_queue_indices(VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_STATS_VQ | VIRTIO_BALLOON_F_DEFLATE_ON_OOM | VIRTIO_BALLOON_F_REPORTING)
	testing.expect_value(t, inf, 0)
	testing.expect_value(t, def, 1)
	testing.expect_value(t, st, 2)
	testing.expect_value(t, rep, 3)

	// Without F_STATS_VQ, reporting_vq shifts to index 2!
	inf, def, st, rep = balloon_queue_indices(VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_REPORTING)
	testing.expect_value(t, inf, 0)
	testing.expect_value(t, def, 1)
	testing.expect_value(t, st, -1)
	testing.expect_value(t, rep, 2)

	// With F_STATS_VQ only, reporting_vq is absent.
	inf, def, st, rep = balloon_queue_indices(VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_STATS_VQ)
	testing.expect_value(t, inf, 0)
	testing.expect_value(t, def, 1)
	testing.expect_value(t, st, 2)
	testing.expect_value(t, rep, -1)

	// Base features only.
	inf, def, st, rep = balloon_queue_indices(VIRTIO_F_VERSION_1)
	testing.expect_value(t, inf, 0)
	testing.expect_value(t, def, 1)
	testing.expect_value(t, st, -1)
	testing.expect_value(t, rep, -1)

	// Verify device advertises required features and enforces RO num_pages / RW actual.
	irq_log: Test_IRQ_Log
	defer delete(irq_log.levels)

	b: Balloon_Device
	balloon_init(&b, 256 * 1024 * 1024, test_on_irq, &irq_log)
	defer balloon_destroy(&b)

	testing.expect_value(t, mmio_read(&b.transport, MMIO_DEVICE_ID, 4), u64(VIRTIO_ID_BALLOON))
	_, _ = mmio_write(&b.transport, MMIO_DEVICE_FEATURES_SEL, 0, 4)
	dev_lo := mmio_read(&b.transport, MMIO_DEVICE_FEATURES, 4)
	testing.expect(t, (dev_lo & VIRTIO_BALLOON_F_STATS_VQ) != 0, "F_STATS_VQ must be advertised")
	testing.expect(t, (dev_lo & VIRTIO_BALLOON_F_DEFLATE_ON_OOM) != 0, "F_DEFLATE_ON_OOM must be advertised")
	testing.expect(t, (dev_lo & VIRTIO_BALLOON_F_REPORTING) != 0, "F_REPORTING must be advertised")
	testing.expect(t, (dev_lo & VIRTIO_BALLOON_F_FREE_PAGE_HINT) == 0, "F_FREE_PAGE_HINT must not be advertised")

	negotiate_balloon_features(t, &b, VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_STATS_VQ | VIRTIO_BALLOON_F_DEFLATE_ON_OOM | VIRTIO_BALLOON_F_REPORTING)
	_, _ = mmio_write(&b.transport, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4)

	// Host sets target num_pages -> increments config_generation and raises IRQ_CONFIG_CHANGE.
	testing.expect(t, balloon_set_target_pages(&b, 1024), "set target_pages")
	testing.expect_value(t, mmio_read(&b.transport, MMIO_CONFIG_SPACE + BALLOON_CFG_NUM_PAGES, 4), u64(1024))
	testing.expect_value(t, mmio_read(&b.transport, MMIO_CONFIG_GENERATION, 4), u64(1))
	testing.expect(t, (mmio_read(&b.transport, MMIO_INTERRUPT_STATUS, 4) & u64(IRQ_CONFIG_CHANGE)) != 0, "config change IRQ asserted")

	// Guest attempt to overwrite num_pages must be ignored, while writes to actual succeed.
	gmem: Guest_Mem
	balloon_mmio_write(&b, MMIO_CONFIG_SPACE + BALLOON_CFG_NUM_PAGES, 9999, 4, gmem)
	testing.expect_value(t, mmio_read(&b.transport, MMIO_CONFIG_SPACE + BALLOON_CFG_NUM_PAGES, 4), u64(1024))
	balloon_mmio_write(&b, MMIO_CONFIG_SPACE + BALLOON_CFG_ACTUAL, 512, 4, gmem)
	testing.expect_value(t, mmio_read(&b.transport, MMIO_CONFIG_SPACE + BALLOON_CFG_ACTUAL, 4), u64(512))
	testing.expect_value(t, b.actual_pages, u32(512))

	// Device reset clears target/actual and IRQ state.
	balloon_mmio_write(&b, MMIO_STATUS, 0, 4, gmem)
	testing.expect_value(t, b.target_pages, u32(0))
	testing.expect_value(t, b.actual_pages, u32(0))
	testing.expect_value(t, mmio_read(&b.transport, MMIO_CONFIG_SPACE + BALLOON_CFG_NUM_PAGES, 4), u64(0))
	testing.expect_value(t, mmio_read(&b.transport, MMIO_INTERRUPT_STATUS, 4), u64(0))
}

@(test)
test_balloon_nibble_bitmap_16k_alignment_batching_and_deflate :: proc(t: ^testing.T) {
	RAM_SIZE :: 2 * 1024 * 1024 // 2 MiB = 512 guest 4 KiB pages = 128 host 16 KiB pages
	GPA_BASE :: u64(0x4000_0000)
	BASE_PFN :: u32(GPA_BASE >> 12)

	ram := make([]u8, RAM_SIZE)
	defer delete(ram)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = RAM_SIZE}

	rec := Reclaim_Recorder{base_ptr = uintptr(raw_data(ram))}
	defer delete(rec.calls)

	b: Balloon_Device
	balloon_init(&b, RAM_SIZE)
	defer balloon_destroy(&b)
	b.reclaim_fn = record_reclaim
	b.reclaim_ctx = &rec

	negotiate_balloon_features(t, &b, VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_DEFLATE_ON_OOM)
	QSIZE :: u16(16)
	setup_balloon_queue(&b, gmem, 0, QSIZE, 0x1000, 0x2000, 0x3000) // inflateq
	setup_balloon_queue(&b, gmem, 1, QSIZE, 0x4000, 0x5000, 0x6000) // deflateq
	_, _ = mmio_write(&b.transport, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4)

	// 1. Inflate 3 of 4 sub-pages of host page 10 (guest pages 40, 41, 42) -> MUST NOT reclaim!
	PFN_BUF :: 0x10000
	pfns1 := [3]u32{BASE_PFN + 40, BASE_PFN + 41, BASE_PFN + 42}
	for p, i in pfns1 {
		endian.put_u32(ram[PFN_BUF + i * 4 : PFN_BUF + (i + 1) * 4], .Little, p)
	}
	put_desc(ram, 0x1000, 0, GPA_BASE + PFN_BUF, u32(len(pfns1) * 4), 0, 0)
	put_avail(ram, 0x2000, QSIZE, 0, 0, 1)
	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 0, 4, gmem)

	testing.expect_value(t, len(rec.calls), 0)
	testing.expect_value(t, b.stats.current_inflated_guest_pages, u64(3))
	testing.expect_value(t, b.stats.current_reclaimed_host_pages, u64(0))

	// 2. Duplicate PFN 40 must not change counts or trigger reclaim.
	endian.put_u32(ram[PFN_BUF : PFN_BUF + 4], .Little, BASE_PFN + 40)
	put_desc(ram, 0x1000, 1, GPA_BASE + PFN_BUF, 4, 0, 0)
	put_avail(ram, 0x2000, QSIZE, 1, 1, 2)
	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 0, 4, gmem)
	testing.expect_value(t, len(rec.calls), 0)
	testing.expect_value(t, b.stats.current_inflated_guest_pages, u64(3))

	// 3. Complete 4th sub-page of host page 10 (43) AND all 4 sub-pages of host page 11 (44..47)
	//    AND host page 12 (48..51) in shuffled order, PLUS out-of-bounds PFNs!
	//    Host pages 10, 11, 12 must coalesce into a SINGLE 48 KiB madvise call at offset 10*16384.
	pfns3 := [?]u32{
		BASE_PFN + 51, BASE_PFN + 48, BASE_PFN + 49, BASE_PFN + 50, // host page 12
		BASE_PFN + 43,                                              // completes host page 10
		0,                                                          // OOB below RAM_BASE
		BASE_PFN + 512,                                             // OOB at end of RAM
		0xFFFF_FFFF,                                                // max u32 OOB
		BASE_PFN + 46, BASE_PFN + 44, BASE_PFN + 47, BASE_PFN + 45, // host page 11
	}
	for p, i in pfns3 {
		endian.put_u32(ram[PFN_BUF + i * 4 : PFN_BUF + (i + 1) * 4], .Little, p)
	}
	put_desc(ram, 0x1000, 2, GPA_BASE + PFN_BUF, u32(len(pfns3) * 4), 0, 0)
	put_avail(ram, 0x2000, QSIZE, 2, 2, 3)
	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 0, 4, gmem)

	testing.expect_value(t, len(rec.calls), 1)
	if len(rec.calls) == 1 {
		testing.expect_value(t, rec.calls[0].offset, u64(10 * BALLOON_HOST_PAGE_SIZE))
		testing.expect_value(t, rec.calls[0].length, u64(3 * BALLOON_HOST_PAGE_SIZE))
	}
	testing.expect_value(t, b.stats.invalid_pfns, u64(3))
	testing.expect_value(t, b.stats.current_inflated_guest_pages, u64(12))
	testing.expect_value(t, b.stats.current_reclaimed_host_pages, u64(3))
	testing.expect_value(t, b.stats.inflate_bytes_reclaimed, u64(3 * BALLOON_HOST_PAGE_SIZE))

	// 4. Deflate one 4 KiB sub-page of host page 11 (PFN 45) -> clears bit cleanly,
	//    drops reclaimed_host_pages from 3 to 2, and re-inflating PFN 45 reclaims host page 11 again.
	endian.put_u32(ram[PFN_BUF : PFN_BUF + 4], .Little, BASE_PFN + 45)
	put_desc(ram, 0x4000, 0, GPA_BASE + PFN_BUF, 4, 0, 0)
	put_avail(ram, 0x5000, QSIZE, 0, 0, 1)
	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 1, 4, gmem)

	testing.expect_value(t, b.stats.current_inflated_guest_pages, u64(11))
	testing.expect_value(t, b.stats.current_reclaimed_host_pages, u64(2))

	put_desc(ram, 0x1000, 3, GPA_BASE + PFN_BUF, 4, 0, 0)
	put_avail(ram, 0x2000, QSIZE, 3, 3, 4)
	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 0, 4, gmem)

	testing.expect_value(t, len(rec.calls), 2)
	if len(rec.calls) == 2 {
		testing.expect_value(t, rec.calls[1].offset, u64(11 * BALLOON_HOST_PAGE_SIZE))
		testing.expect_value(t, rec.calls[1].length, u64(BALLOON_HOST_PAGE_SIZE))
	}
	testing.expect_value(t, b.stats.current_reclaimed_host_pages, u64(3))
}

@(test)
test_balloon_reporting_vq_inward_16k_alignment_and_real_madvise :: proc(t: ^testing.T) {
	RAM_SIZE :: 2 * 1024 * 1024
	GPA_BASE :: u64(0x4000_0000)

	ram := make([]u8, RAM_SIZE)
	defer delete(ram)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = RAM_SIZE}

	rec := Reclaim_Recorder{base_ptr = uintptr(raw_data(ram))}
	defer delete(rec.calls)

	b: Balloon_Device
	balloon_init(&b, RAM_SIZE)
	defer balloon_destroy(&b)
	b.reclaim_fn = record_reclaim
	b.reclaim_ctx = &rec

	// Negotiate F_REPORTING WITHOUT F_STATS_VQ -> reporting_vq MUST be queue index 2!
	negotiate_balloon_features(t, &b, VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_REPORTING)
	QSIZE :: u16(16)
	setup_balloon_queue(&b, gmem, 2, QSIZE, 0x1000, 0x2000, 0x3000)
	_, _ = mmio_write(&b.transport, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4)

	// Chain with 3 scatter-gather descriptors:
	//   desc 0: offset 4 KiB, len 40 KiB -> [4K, 44K) -> inward 16K aligned is [16K, 32K) (16 KiB only!)
	//   desc 1: offset 64 KiB + 4 KiB, len 12 KiB -> [68K, 80K) -> inward aligned is [80K, 80K) (empty -> 0 calls!)
	//   desc 2: offset 128 KiB, len 64 KiB -> [128K, 192K) -> full 64 KiB reclaimed!
	put_desc(ram, 0x1000, 0, GPA_BASE + 0x10000 + 4096, 40960, VRING_DESC_F_WRITE | VRING_DESC_F_NEXT, 1)
	put_desc(ram, 0x1000, 1, GPA_BASE + 0x20000 + 4096, 12288, VRING_DESC_F_WRITE | VRING_DESC_F_NEXT, 2)
	put_desc(ram, 0x1000, 2, GPA_BASE + 0x40000, 65536, VRING_DESC_F_WRITE, 0)
	put_avail(ram, 0x2000, QSIZE, 0, 0, 1)

	// Second chain: out-of-bounds GPA must be rejected safely and still pushed to used ring.
	put_desc(ram, 0x1000, 3, GPA_BASE + RAM_SIZE - 4096, 32768, VRING_DESC_F_WRITE, 0)
	put_avail(ram, 0x2000, QSIZE, 1, 3, 2)

	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 2, 4, gmem)

	testing.expect_value(t, len(rec.calls), 2)
	if len(rec.calls) == 2 {
		testing.expect_value(t, rec.calls[0].offset, u64(0x10000 + 16384))
		testing.expect_value(t, rec.calls[0].length, u64(16384))
		testing.expect_value(t, rec.calls[1].offset, u64(0x40000))
		testing.expect_value(t, rec.calls[1].length, u64(65536))
	}
	testing.expect_value(t, b.stats.reporting_bytes_reclaimed, u64(16384 + 65536))
	testing.expect_value(t, b.stats.invalid_pfns, u64(1))

	used_idx, id0, _ := get_used(ram, 0x3000, QSIZE, 0)
	_, id1, _ := get_used(ram, 0x3000, QSIZE, 1)
	testing.expect_value(t, used_idx, u16(2))
	testing.expect_value(t, id0, u32(0))
	testing.expect_value(t, id1, u32(3))

	// Real OS madvise smoke test on an actual page-aligned mmap region.
	MAP_SIZE :: 256 * 1024
	mptr := posix.mmap(nil, c.size_t(MAP_SIZE), {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS}, -1, 0)
	testing.expect(t, mptr != nil && mptr != posix.MAP_FAILED, "mmap anonymous region for real madvise")
	if mptr != nil && mptr != posix.MAP_FAILED {
		defer _ = posix.munmap(mptr, c.size_t(MAP_SIZE))
		mslice := ([^]u8)(mptr)[:MAP_SIZE]
		for i in 0 ..< MAP_SIZE {
			mslice[i] = 0x5A
		}
		mgmem := Guest_Mem{ptr = ([^]u8)(mptr), gpa_base = GPA_BASE, size = MAP_SIZE}
		b2: Balloon_Device
		balloon_init(&b2, MAP_SIZE)
		defer balloon_destroy(&b2)
		balloon_reclaim_range(&b2, mgmem, 64 * 1024, 64 * 1024, true)
		testing.expect_value(t, b2.stats.madvise_calls, u64(1))
		testing.expect_value(t, b2.stats.madvise_errors, u64(0))
		testing.expect_value(t, b2.stats.reporting_bytes_reclaimed, u64(64 * 1024))
		// Untouched neighboring pages outside reclaimed range remain completely intact.
		testing.expect_value(t, mslice[0], u8(0x5A))
		testing.expect_value(t, mslice[64 * 1024 - 1], u8(0x5A))
		testing.expect_value(t, mslice[128 * 1024], u8(0x5A))
	}
}

@(test)
test_balloon_statsq_handshake_parsing_and_adaptive_controller :: proc(t: ^testing.T) {
	MIB :: u64(1024 * 1024)
	RAM_SIZE :: 2048 * MIB
	GPA_BASE :: u64(0x4000_0000)

	// Small backing buffer for virtqueue rings (balloon tracks 2 GiB logical RAM size).
	ring_ram := make([]u8, 64 * 1024)
	defer delete(ring_ram)
	gmem := Guest_Mem{ptr = raw_data(ring_ram), gpa_base = GPA_BASE, size = u64(len(ring_ram))}

	irq_log: Test_IRQ_Log
	defer delete(irq_log.levels)

	b: Balloon_Device
	balloon_init(&b, RAM_SIZE, test_on_irq, &irq_log)
	defer balloon_destroy(&b)

	negotiate_balloon_features(t, &b, VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_STATS_VQ | VIRTIO_BALLOON_F_DEFLATE_ON_OOM | VIRTIO_BALLOON_F_REPORTING)
	QSIZE :: u16(16)
	setup_balloon_queue(&b, gmem, 2, QSIZE, 0x1000, 0x2000, 0x3000) // statsq = 2

	put_stat :: proc(dst: []u8, idx: int, tag: u16, val: u64) {
		off := idx * VIRTIO_BALLOON_STAT_SIZE
		endian.put_u16(dst[off : off + 2], .Little, tag)
		endian.put_u64(dst[off + 2 : off + 10], .Little, val)
	}

	// 0. Linux virtio_balloon.c init_vqs() posts and kicks an uninitialized priming
	//    buffer to stats_vq BEFORE setting STATUS_DRIVER_OK. Verify that setting
	//    STATUS_DRIVER_OK drains & holds it without parsing its payload (VirtIO 1.2 §5.5.6.3).
	STATS_OFF :: 0x4000
	put_stat(ring_ram[STATS_OFF:], 0, VIRTIO_BALLOON_S_MEMTOT, 123 * MIB)
	put_desc(ring_ram, 0x1000, 0, GPA_BASE + STATS_OFF, VIRTIO_BALLOON_STAT_SIZE, 0, 0)
	put_avail(ring_ram, 0x2000, QSIZE, 0, 0, 1)
	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 2, 4, gmem)
	testing.expect_value(t, b.has_stats_buf, false)

	balloon_mmio_write(&b, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4, gmem)
	testing.expect_value(t, b.has_stats_buf, true)
	testing.expect_value(t, b.stats_primed, true)
	testing.expect_value(t, b.guest_stats.samples, u64(0))
	testing.expect_value(t, b.guest_stats.mem_total, u64(0))

	// Host requests first real stats sample -> returns priming buffer to used ring.
	testing.expect(t, balloon_request_stats(&b, gmem), "balloon_request_stats must return priming buffer")
	used_idx0, prime_id, _ := get_used(ring_ram, 0x3000, QSIZE, 0)
	testing.expect_value(t, used_idx0, u16(1))
	testing.expect_value(t, prime_id, u32(0))
	testing.expect_value(t, b.has_stats_buf, false)

	// 1. Idle guest replies with real stats and small disk_caches (12 MiB < 32 MiB threshold):
	//    - statsq buffer MUST be held (used_idx stays 1 -> zero spin!).
	//    - target_pages MUST stay 0 (no needless churn on fresh idle VM!).
	put_stat(ring_ram[STATS_OFF:], 0, VIRTIO_BALLOON_S_MEMTOT, 2000 * MIB)
	put_stat(ring_ram[STATS_OFF:], 1, VIRTIO_BALLOON_S_MEMFREE, 1940 * MIB)
	put_stat(ring_ram[STATS_OFF:], 2, VIRTIO_BALLOON_S_AVAIL, 1952 * MIB)
	put_stat(ring_ram[STATS_OFF:], 3, VIRTIO_BALLOON_S_CACHES, 12 * MIB)
	put_stat(ring_ram[STATS_OFF:], 4, VIRTIO_BALLOON_S_MAJFLT, 5)
	put_stat(ring_ram[STATS_OFF:], 5, 999, 12345) // unknown tag safely ignored

	// Split across 2 descriptors mid-entry (15 bytes + 47 bytes including 2 trailing partial bytes) to test SG carry.
	put_desc(ring_ram, 0x1000, 1, GPA_BASE + STATS_OFF, 15, VRING_DESC_F_NEXT, 2)
	put_desc(ring_ram, 0x1000, 2, GPA_BASE + STATS_OFF + 15, 47, 0, 0)
	put_avail(ring_ram, 0x2000, QSIZE, 1, 1, 2)

	balloon_mmio_write(&b, MMIO_QUEUE_NOTIFY, 2, 4, gmem)

	used_idx, _, _ := get_used(ring_ram, 0x3000, QSIZE, 1)
	testing.expect_value(t, used_idx, u16(1))
	testing.expect_value(t, b.has_stats_buf, true)
	testing.expect(t, balloon_can_request_stats(&b), "stats buffer ready to return on next timer tick")
	testing.expect_value(t, b.guest_stats.mem_total, 2000 * MIB)
	testing.expect_value(t, b.guest_stats.disk_caches, 12 * MIB)
	testing.expect_value(t, b.guest_stats.majflt, u64(5))
	testing.expect_value(t, b.target_pages, u32(0))

	// Host requests next stats sample -> pushes held buffer to used ring & raises IRQ_USED_BUFFER.
	testing.expect(t, balloon_request_stats(&b, gmem), "balloon_request_stats must return held buffer")
	used_idx2, id1, _ := get_used(ring_ram, 0x3000, QSIZE, 1)
	testing.expect_value(t, used_idx2, u16(2))
	testing.expect_value(t, id1, u32(1))
	testing.expect_value(t, b.has_stats_buf, false)
	testing.expect(t, !balloon_request_stats(&b, gmem), "second request before guest replies must be a no-op")

	// 2. Guest accumulates 400 MiB of stale page cache -> controller inflates smoothly (fast gear over free RAM).
	b.guest_stats = Balloon_Guest_Stats{
		mem_total    = 2000 * MIB,
		mem_free     = 1500 * MIB,
		mem_avail    = 1900 * MIB,
		disk_caches  = 400 * MIB,
		majflt       = 5,
		present_mask = (1 << VIRTIO_BALLOON_S_MEMTOT) | (1 << VIRTIO_BALLOON_S_MEMFREE) | (1 << VIRTIO_BALLOON_S_AVAIL) | (1 << VIRTIO_BALLOON_S_CACHES) | (1 << VIRTIO_BALLOON_S_MAJFLT),
	}
	balloon_controller_step(&b)
	testing.expect_value(t, b.target_pages, u32((256 * MIB) / BALLOON_GUEST_PAGE_SIZE))
	testing.expect_value(t, b.stats.controller_inflates, u64(1))

	// If guest hasn't inflated actual_pages yet, controller must NOT run away ahead of actual_pages.
	prev_target := b.target_pages
	balloon_controller_step(&b)
	testing.expect_value(t, b.target_pages, prev_target)

	// Once guest catches up (actual = 1500 MiB) with F_DEFLATE_ON_OOM, Linux keeps mem_total = 2000 MiB.
	// Real working set is only (2000 - 1500) - 450 = 50 MiB (not 1550 MiB!), so desired_avail stays 64 MiB
	// and controller continues squeezing stale page cache in gentle 32 MiB steps.
	b.actual_pages = u32((1500 * MIB) / BALLOON_GUEST_PAGE_SIZE)
	b.target_pages = b.actual_pages
	b.guest_stats.mem_free = 50 * MIB
	b.guest_stats.mem_avail = 450 * MIB
	b.guest_stats.disk_caches = 400 * MIB
	balloon_controller_step(&b)
	testing.expect_value(t, b.target_pages, b.actual_pages + u32((32 * MIB) / BALLOON_GUEST_PAGE_SIZE))

	// 3. Working set grows (mem_total=2000 MiB, actual=1300 MiB -> effective_total=700 MiB;
	//    avail=100 MiB -> used=600 MiB -> desired_avail = 25% = 150 MiB), AVAIL drops below floor -> immediate deflate!
	b.actual_pages = u32((1300 * MIB) / BALLOON_GUEST_PAGE_SIZE)
	b.target_pages = b.actual_pages
	before_deflate := b.target_pages
	b.guest_stats.mem_total = 2000 * MIB
	b.guest_stats.mem_avail = 100 * MIB
	b.guest_stats.mem_free = 40 * MIB
	balloon_controller_step(&b)
	testing.expect_value(t, b.target_pages, before_deflate - u32((50 * MIB) / BALLOON_GUEST_PAGE_SIZE))
	testing.expect_value(t, b.stats.controller_deflates, u64(1))

	// 4. MAJFLT spike triggers immediate backoff AND cooldown preventing re-inflation.
	b.actual_pages = b.target_pages
	before_majflt := b.target_pages
	b.guest_stats.mem_total = 2000 * MIB
	b.guest_stats.mem_avail = 400 * MIB
	b.guest_stats.mem_free = 100 * MIB
	b.guest_stats.disk_caches = 300 * MIB
	b.guest_stats.majflt = 12 // rose from 5 -> 12
	balloon_controller_step(&b)
	testing.expect(t, b.target_pages < before_majflt, "MAJFLT rise must deflate balloon")
	testing.expect_value(t, b.stats.controller_majflt_backoffs, u64(1))
	testing.expect(t, b.majflt_cooldown > 0, "MAJFLT rise must arm cooldown")

	// During cooldown, even with high AVAIL and high disk_caches, controller must NOT inflate.
	b.actual_pages = b.target_pages
	held_target := b.target_pages
	balloon_controller_step(&b)
	testing.expect_value(t, b.target_pages, held_target)
}
