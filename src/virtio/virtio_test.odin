package virtio

import "core:encoding/endian"
import "core:os"
import "core:testing"

@(private)
Test_IRQ_Log :: struct {
	levels: [dynamic]bool,
}

@(private)
test_on_irq :: proc(ctx: rawptr, level: bool) {
	l := (^Test_IRQ_Log)(ctx)
	append(&l.levels, level)
}

@(private)
put_desc :: proc(ram: []u8, table_off: int, idx: u16, addr: u64, length: u32, flags: u16, next: u16) {
	off := table_off + int(idx) * int(DESC_SIZE)
	endian.put_u64(ram[off : off + 8], .Little, addr)
	endian.put_u32(ram[off + 8 : off + 12], .Little, length)
	endian.put_u16(ram[off + 12 : off + 14], .Little, flags)
	endian.put_u16(ram[off + 14 : off + 16], .Little, next)
}

@(private)
put_avail :: proc(ram: []u8, avail_off: int, qsize: u16, slot: u16, head: u16, new_idx: u16) {
	ring_off := avail_off + 4 + int(slot & (qsize - 1)) * 2
	endian.put_u16(ram[ring_off : ring_off + 2], .Little, head)
	endian.put_u16(ram[avail_off + 2 : avail_off + 4], .Little, new_idx)
}

@(private)
get_used :: proc(ram: []u8, used_off: int, qsize: u16, slot: u16) -> (used_idx: u16, id: u32, length: u32) {
	used_idx, _ = endian.get_u16(ram[used_off + 2 : used_off + 4], .Little)
	elem_off := used_off + 4 + int(slot & (qsize - 1)) * int(USED_ELEM_SIZE)
	id, _ = endian.get_u32(ram[elem_off : elem_off + 4], .Little)
	length, _ = endian.get_u32(ram[elem_off + 4 : elem_off + 8], .Little)
	return
}

@(private)
setup_blk_transport :: proc(t: ^testing.T, b: ^Blk_Device, gpa_base: u64, desc_off, avail_off, used_off: u64, qsize: u16, features: u64) {
	tr := &b.transport
	testing.expect_value(t, mmio_read(tr, MMIO_MAGIC_VALUE, 4), u64(VIRTIO_MMIO_MAGIC))
	testing.expect_value(t, mmio_read(tr, MMIO_VERSION, 4), u64(2))
	testing.expect_value(t, mmio_read(tr, MMIO_DEVICE_ID, 4), u64(VIRTIO_ID_BLOCK))

	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER), 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 0, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, features & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 1, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, (features >> 32) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK), 4)
	testing.expect(t, (mmio_read(tr, MMIO_STATUS, 4) & u64(STATUS_FEATURES_OK)) != 0, "FEATURES_OK must stick when VERSION_1 accepted")

	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, 0, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (gpa_base + desc_off) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (gpa_base + desc_off) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (gpa_base + avail_off) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (gpa_base + avail_off) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (gpa_base + used_off) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (gpa_base + used_off) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4)
}

@(test)
test_virtqueue_rejects_out_of_bounds_gpa_and_handles_indirect_chain :: proc(t: ^testing.T) {
	ram := make([]u8, 64 * 1024)
	defer delete(ram)

	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	_, ok_low := gpa_to_slice(gmem, GPA_BASE - 1, 1)
	testing.expect(t, !ok_low, "below ram base must fail")
	_, ok_high := gpa_to_slice(gmem, GPA_BASE + u64(len(ram)) - 4, 8)
	testing.expect(t, !ok_high, "straddling end of ram must fail")
	_, ok_ovf := gpa_to_slice(gmem, GPA_BASE + 16, max(u64))
	testing.expect(t, !ok_ovf, "u64 length overflow must fail")

	q: Queue
	queue_reset(&q, 16)
	q.size = 16
	q.ready = true
	q.desc_gpa = GPA_BASE + 0x1000
	q.avail_gpa = GPA_BASE + 0x2000
	q.used_gpa = GPA_BASE + 0x3000

	put_desc(ram, 0x1000, 0, GPA_BASE + 0x20000, 512, 0, 0)
	put_avail(ram, 0x2000, 16, 0, 0, 1)
	has_item, valid := queue_pop(&q, gmem, false)
	testing.expect(t, has_item, "should pop item")
	testing.expect(t, !valid, "out-of-bounds buffer GPA must fail validation")

	IND_OFF :: 0x4000
	put_desc(ram, IND_OFF, 0, GPA_BASE + 0x5000, 16, VRING_DESC_F_NEXT, 1)
	put_desc(ram, IND_OFF, 1, GPA_BASE + 0x5100, 512, VRING_DESC_F_WRITE, 0)
	put_desc(ram, 0x1000, 1, GPA_BASE + IND_OFF, 2 * u32(DESC_SIZE), VRING_DESC_F_INDIRECT, 0)
	put_avail(ram, 0x2000, 16, 1, 1, 2)

	has_item, valid = queue_pop(&q, gmem, true)
	testing.expect(t, has_item && valid, "valid indirect chain must pop cleanly")
	testing.expect_value(t, q.chain.head_idx, u16(1))
	testing.expect_value(t, q.chain.count, u16(2))
	testing.expect_value(t, q.chain.addrs[0], GPA_BASE + 0x5000)
	testing.expect_value(t, q.chain.lens[0], u32(16))
	testing.expect_value(t, q.chain.addrs[1], GPA_BASE + 0x5100)
	testing.expect_value(t, q.chain.lens[1], u32(512))
	testing.expect_value(t, q.chain.flags[1], VRING_DESC_F_WRITE)

	avail_event, _ := endian.get_u16(ram[0x3000 + 4 + 16 * 8 : 0x3000 + 6 + 16 * 8], .Little)
	testing.expect_value(t, avail_event, u16(2))
}

@(test)
test_virtio_mmio_reset_and_feature_rejection :: proc(t: ^testing.T) {
	irq_log: Test_IRQ_Log
	defer delete(irq_log.levels)

	tr: MMIO_Transport
	q_sizes := [1]u16{64}
	mmio_init(&tr, VIRTIO_ID_BLOCK, VIRTIO_BLK_F_FLUSH, q_sizes[:], test_on_irq, &irq_log)

	_, _ = mmio_write(&tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK), 4)
	testing.expect_value(t, mmio_read(&tr, MMIO_STATUS, 4), u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER))

	mmio_raise_irq(&tr, IRQ_USED_BUFFER)
	testing.expect_value(t, mmio_read(&tr, MMIO_INTERRUPT_STATUS, 4), u64(IRQ_USED_BUFFER))
	testing.expect_value(t, len(irq_log.levels), 1)
	testing.expect_value(t, irq_log.levels[0], true)

	_, _ = mmio_write(&tr, MMIO_STATUS, 0, 4)
	testing.expect_value(t, mmio_read(&tr, MMIO_STATUS, 4), u64(0))
	testing.expect_value(t, mmio_read(&tr, MMIO_INTERRUPT_STATUS, 4), u64(0))
	testing.expect_value(t, len(irq_log.levels), 2)
	testing.expect_value(t, irq_log.levels[1], false)
}

@(test)
test_virtio_blk_scatter_gather_write_read_flush_and_ro_reject :: proc(t: ^testing.T) {
	tmp_path := "/tmp/dokar_test_virtio_blk.img"
	defer os.remove(tmp_path)

	init_img := make([]u8, 16 * int(BLK_SECTOR_SIZE))
	defer delete(init_img)
	for i in 0 ..< len(init_img) {
		init_img[i] = 0xAA
	}
	testing.expect(t, os.write_entire_file(tmp_path, init_img) == nil, "write temp block image")

	ram := make([]u8, 64 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	irq_log: Test_IRQ_Log
	defer delete(irq_log.levels)

	b: Blk_Device
	testing.expect(t, blk_open(&b, tmp_path, false, test_on_irq, &irq_log), "blk_open rw")
	defer blk_destroy(&b)

	cap_lo := mmio_read(&b.transport, MMIO_CONFIG_SPACE + 0, 4)
	cap_hi := mmio_read(&b.transport, MMIO_CONFIG_SPACE + 4, 4)
	testing.expect_value(t, (cap_hi << 32) | cap_lo, u64(16))

	DESC_OFF  :: 0x1000
	AVAIL_OFF :: 0x2000
	USED_OFF  :: 0x3000
	QSIZE     :: u16(16)
	setup_blk_transport(t, &b, GPA_BASE, DESC_OFF, AVAIL_OFF, USED_OFF, QSIZE, VIRTIO_F_VERSION_1 | VIRTIO_BLK_F_FLUSH)

	HDR0_OFF  :: 0x4000
	BUF0A_OFF :: 0x4100
	BUF0B_OFF :: 0x4300
	ST0_OFF   :: 0x4500
	endian.put_u32(ram[HDR0_OFF : HDR0_OFF + 4], .Little, VIRTIO_BLK_T_OUT)
	endian.put_u64(ram[HDR0_OFF + 8 : HDR0_OFF + 16], .Little, 2)
	for i in 0 ..< 512 {
		ram[BUF0A_OFF + i] = u8(0x10 + (i & 0x1F))
		ram[BUF0B_OFF + i] = u8(0x50 + (i & 0x1F))
	}
	ram[ST0_OFF] = 0xFF
	put_desc(ram, DESC_OFF, 0, GPA_BASE + HDR0_OFF, 16, VRING_DESC_F_NEXT, 1)
	put_desc(ram, DESC_OFF, 1, GPA_BASE + BUF0A_OFF, 512, VRING_DESC_F_NEXT, 2)
	put_desc(ram, DESC_OFF, 2, GPA_BASE + BUF0B_OFF, 512, VRING_DESC_F_NEXT, 3)
	put_desc(ram, DESC_OFF, 3, GPA_BASE + ST0_OFF, 1, VRING_DESC_F_WRITE, 0)

	HDR1_OFF :: 0x4600
	ST1_OFF  :: 0x4620
	endian.put_u32(ram[HDR1_OFF : HDR1_OFF + 4], .Little, VIRTIO_BLK_T_FLUSH)
	ram[ST1_OFF] = 0xFF
	put_desc(ram, DESC_OFF, 4, GPA_BASE + HDR1_OFF, 16, VRING_DESC_F_NEXT, 5)
	put_desc(ram, DESC_OFF, 5, GPA_BASE + ST1_OFF, 1, VRING_DESC_F_WRITE, 0)

	put_avail(ram, AVAIL_OFF, QSIZE, 0, 0, 1)
	put_avail(ram, AVAIL_OFF, QSIZE, 1, 4, 2)

	q_idx, kicked := mmio_write(&b.transport, MMIO_QUEUE_NOTIFY, 0, 4)
	testing.expect(t, kicked && q_idx == 0, "QueueNotify must kick queue 0")
	blk_process_queue(&b, gmem)

	testing.expect_value(t, ram[ST0_OFF], VIRTIO_BLK_S_OK)
	testing.expect_value(t, ram[ST1_OFF], VIRTIO_BLK_S_OK)
	testing.expect_value(t, len(irq_log.levels), 1)
	testing.expect_value(t, irq_log.levels[0], true)

	_, _ = mmio_write(&b.transport, MMIO_INTERRUPT_ACK, u64(IRQ_USED_BUFFER), 4)
	testing.expect_value(t, len(irq_log.levels), 2)
	testing.expect_value(t, irq_log.levels[1], false)

	HDR2_OFF :: 0x5000
	RD_OFF   :: 0x5100
	ST2_OFF  :: 0x5600
	endian.put_u32(ram[HDR2_OFF : HDR2_OFF + 4], .Little, VIRTIO_BLK_T_IN)
	endian.put_u64(ram[HDR2_OFF + 8 : HDR2_OFF + 16], .Little, 2)
	ram[ST2_OFF] = 0xFF
	put_desc(ram, DESC_OFF, 6, GPA_BASE + HDR2_OFF, 16, VRING_DESC_F_NEXT, 7)
	put_desc(ram, DESC_OFF, 7, GPA_BASE + RD_OFF, 1024, VRING_DESC_F_NEXT | VRING_DESC_F_WRITE, 8)
	put_desc(ram, DESC_OFF, 8, GPA_BASE + ST2_OFF, 1, VRING_DESC_F_WRITE, 0)
	put_avail(ram, AVAIL_OFF, QSIZE, 2, 6, 3)
	blk_process_queue(&b, gmem)

	testing.expect_value(t, ram[ST2_OFF], VIRTIO_BLK_S_OK)
	used_idx, used_id, used_len := get_used(ram, USED_OFF, QSIZE, 2)
	testing.expect_value(t, used_idx, u16(3))
	testing.expect_value(t, used_id, u32(6))
	testing.expect_value(t, used_len, u32(1025))
	for i in 0 ..< 512 {
		testing.expect_value(t, ram[RD_OFF + i], u8(0x10 + (i & 0x1F)))
		testing.expect_value(t, ram[RD_OFF + 512 + i], u8(0x50 + (i & 0x1F)))
	}

	b_ro: Blk_Device
	testing.expect(t, blk_open(&b_ro, tmp_path, true), "blk_open ro")
	defer blk_destroy(&b_ro)
	testing.expect(t, (b_ro.transport.device_features & VIRTIO_BLK_F_RO) != 0, "RO feature exposed")
	setup_blk_transport(t, &b_ro, GPA_BASE, DESC_OFF, AVAIL_OFF, USED_OFF, QSIZE, VIRTIO_F_VERSION_1 | VIRTIO_BLK_F_RO)

	ram[ST0_OFF] = 0xFF
	endian.put_u16(ram[AVAIL_OFF + 2 : AVAIL_OFF + 4], .Little, 0)
	put_avail(ram, AVAIL_OFF, QSIZE, 0, 0, 1)
	blk_process_queue(&b_ro, gmem)
	testing.expect_value(t, ram[ST0_OFF], VIRTIO_BLK_S_IOERR)

	endian.put_u32(ram[HDR2_OFF : HDR2_OFF + 4], .Little, VIRTIO_BLK_T_IN)
	endian.put_u64(ram[HDR2_OFF + 8 : HDR2_OFF + 16], .Little, 100)
	ram[ST2_OFF] = 0xFF
	put_avail(ram, AVAIL_OFF, QSIZE, 1, 6, 2)
	blk_process_queue(&b_ro, gmem)
	testing.expect_value(t, ram[ST2_OFF], VIRTIO_BLK_S_IOERR)
}

@(test)
test_virtqueue_event_idx_suppresses_unrequested_irqs :: proc(t: ^testing.T) {
	ram := make([]u8, 32 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	q: Queue
	queue_reset(&q, 16)
	q.size = 16
	q.ready = true
	q.avail_gpa = GPA_BASE + 0x1000
	q.used_gpa = GPA_BASE + 0x2000

	used_event_off := 0x1000 + 4 + 16 * 2
	endian.put_u16(ram[used_event_off : used_event_off + 2], .Little, 2)

	old := q.last_used_idx
	_ = queue_push_used(&q, gmem, 0, 1)
	testing.expect(t, !queue_needs_irq(&q, gmem, old, true), "used_idx=1 must suppress IRQ when used_event=2")

	old = q.last_used_idx
	_ = queue_push_used(&q, gmem, 1, 1)
	testing.expect(t, !queue_needs_irq(&q, gmem, old, true), "used_idx=2 must suppress IRQ when used_event=2")

	old = q.last_used_idx
	_ = queue_push_used(&q, gmem, 2, 1)
	testing.expect(t, queue_needs_irq(&q, gmem, old, true), "used_idx=3 must fire IRQ when used_event=2")
}

@(test)
test_virtqueue_accepts_max_length_indirect_descriptor_chain :: proc(t: ^testing.T) {
	// Regression test: Linux ext4 readahead submits 128-descriptor indirect chains
	// (1 header + 126 data segs + 1 status = MAX_CHAIN_DESCS).
	ram := make([]u8, 64 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	q: Queue
	queue_reset(&q, 16)
	q.size = 16
	q.ready = true
	q.desc_gpa = GPA_BASE + 0x1000
	q.avail_gpa = GPA_BASE + 0x2000
	q.used_gpa = GPA_BASE + 0x3000

	IND_OFF :: 0x4000
	for i in 0 ..< MAX_CHAIN_DESCS {
		flags := VRING_DESC_F_NEXT if i + 1 < MAX_CHAIN_DESCS else VRING_DESC_F_WRITE
		next := u16(i + 1) if i + 1 < MAX_CHAIN_DESCS else u16(0)
		put_desc(ram, IND_OFF, u16(i), GPA_BASE + 0x8000 + u64(i) * 16, 16, flags, next)
	}
	put_desc(ram, 0x1000, 0, GPA_BASE + IND_OFF, u32(MAX_CHAIN_DESCS) * u32(DESC_SIZE), VRING_DESC_F_INDIRECT, 0)
	put_avail(ram, 0x2000, 16, 0, 0, 1)

	has_item, valid := queue_pop(&q, gmem, true)
	testing.expect(t, has_item && valid, "128-descriptor indirect chain must succeed")
	testing.expect_value(t, q.chain.count, u16(MAX_CHAIN_DESCS))
	testing.expect_value(t, q.chain.addrs[MAX_CHAIN_DESCS - 1], GPA_BASE + 0x8000 + u64(MAX_CHAIN_DESCS - 1) * 16)
}
