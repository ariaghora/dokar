package vmm

import "core:testing"
import "core:sync"
import "core:time"

import "../device"
import "../snapshot"
import "../virtio"

@(test)
test_pl011_snapshot_capture_and_restore_preserves_regs_and_rx_fifo :: proc(t: ^testing.T) {
	u: device.PL011
	device.pl011_init(&u)
	u.rsr = 0x5
	u.ilpr = 0x12
	u.ibrd = 0x24
	u.fbrd = 0x7
	u.lcr_h = 0x70
	u.cr = 0x301
	u.ifls = 0x12
	u.imsc = device.PL011_INT_RX | device.PL011_INT_RT
	u.dmacr = 0x3

	// Advance rx_head/rx_tail across wrap-around boundary to test circular copy.
	u.rx_head = device.PL011_RX_FIFO_CAP - 2
	u.rx_tail = u.rx_head
	u.rx_count = 0
	payload := "hello-snap"
	pushed := device.pl011_push_rx_slice(&u, transmute([]u8)payload)
	testing.expect_value(t, pushed, len(payload))
	testing.expect(t, u.irq_level, "irq_level should be asserted with RX data and IMSC set")

	snap := capture_pl011_snapshot(&u, true)
	testing.expect_value(t, snap.present, u8(1))
	testing.expect_value(t, snap.irq_level, u8(1))
	testing.expect_value(t, int(snap.rx_len), len(payload))

	restored: device.PL011
	device.pl011_init(&restored)
	restore_pl011_snapshot(&restored, &snap)

	testing.expect_value(t, restored.rsr, u.rsr)
	testing.expect_value(t, restored.ilpr, u.ilpr)
	testing.expect_value(t, restored.ibrd, u.ibrd)
	testing.expect_value(t, restored.fbrd, u.fbrd)
	testing.expect_value(t, restored.lcr_h, u.lcr_h)
	testing.expect_value(t, restored.cr, u.cr)
	testing.expect_value(t, restored.ifls, u.ifls)
	testing.expect_value(t, restored.imsc, u.imsc)
	testing.expect_value(t, restored.ris, u.ris)
	testing.expect_value(t, restored.dmacr, u.dmacr)
	testing.expect_value(t, restored.irq_level, true)
	testing.expect_value(t, restored.rx_count, len(payload))

	got: [16]u8
	for i in 0 ..< len(payload) {
		got[i] = u8(device.pl011_read(&restored, device.PL011_DR))
	}
	testing.expect_value(t, string(got[:len(payload)]), payload)
	testing.expect_value(t, restored.rx_count, 0)
}

@(test)
test_virtio_mmio_snapshot_capture_and_restore_preserves_queues :: proc(t: ^testing.T) {
	tr: virtio.MMIO_Transport
	qsizes := [2]u16{256, 256}
	features := virtio.VIRTIO_F_VERSION_1 | virtio.VIRTIO_RING_F_EVENT_IDX | virtio.VIRTIO_RING_F_INDIRECT_DESC
	virtio.mmio_init(&tr, virtio.VIRTIO_ID_NET, features, qsizes[:])

	tr.driver_features = virtio.VIRTIO_F_VERSION_1 | virtio.VIRTIO_RING_F_EVENT_IDX
	tr.device_features_sel = 1
	tr.driver_features_sel = 0
	tr.queue_sel = 1
	tr.status = virtio.STATUS_ACKNOWLEDGE | virtio.STATUS_DRIVER | virtio.STATUS_FEATURES_OK | virtio.STATUS_DRIVER_OK
	tr.interrupt_status = virtio.IRQ_USED_BUFFER
	tr.config_generation = 3
	tr.irq_level = true

	tr.queues[0].size = 256
	tr.queues[0].ready = true
	tr.queues[0].desc_gpa = 0x4100_0000
	tr.queues[0].avail_gpa = 0x4100_1000
	tr.queues[0].used_gpa = 0x4100_2000
	tr.queues[0].last_avail_idx = 33
	tr.queues[0].last_used_idx = 12

	tr.queues[1].size = 128
	tr.queues[1].ready = true
	tr.queues[1].desc_gpa = 0x4110_0000
	tr.queues[1].avail_gpa = 0x4110_1000
	tr.queues[1].used_gpa = 0x4110_2000
	tr.queues[1].last_avail_idx = 77
	tr.queues[1].last_used_idx = 77

	snap := capture_virtio_mmio_snapshot(&tr, true, false)
	testing.expect_value(t, snap.present, u8(1))
	testing.expect_value(t, snap.irq_level, u8(1))
	testing.expect_value(t, snap.num_queues, u32(2))

	restored: virtio.MMIO_Transport
	virtio.mmio_init(&restored, virtio.VIRTIO_ID_NET, features, qsizes[:])
	testing.expect(t, restore_virtio_mmio_snapshot(&restored, &snap), "restore_virtio_mmio_snapshot succeeds")

	testing.expect_value(t, restored.driver_features, tr.driver_features)
	testing.expect_value(t, restored.status, tr.status)
	testing.expect_value(t, restored.interrupt_status, tr.interrupt_status)
	testing.expect_value(t, restored.config_generation, tr.config_generation)
	testing.expect_value(t, restored.irq_level, true)
	testing.expect_value(t, restored.queues[0].ready, true)
	testing.expect_value(t, restored.queues[0].desc_gpa, u64(0x4100_0000))
	testing.expect_value(t, restored.queues[0].last_avail_idx, u16(33))
	testing.expect_value(t, restored.queues[0].last_used_idx, u16(12))
	testing.expect_value(t, restored.queues[1].size, u16(128))
	testing.expect_value(t, restored.queues[1].last_avail_idx, u16(77))
	testing.expect_value(t, restored.queues[1].last_used_idx, u16(77))
}

@(test)
test_snapshot_ipc_proto_roundtrip_and_cfg_snap_idle :: proc(t: ^testing.T) {
	req := Snapshot_IPC_Request{
		snapshots_dir = "/tmp/dokar/snapshots",
		snapshot_name = "warm-alpine",
		source        = "web-1",
		image         = "alpine:3.21",
	}
	pl := make([dynamic]u8)
	defer delete(pl)
	testing.expect(t, exec_encode_snapshot_req_payload(&pl, req), "encode snapshot IPC req")

	frame_bytes := make([dynamic]u8)
	defer delete(frame_bytes)
	testing.expect(t, exec_encode_frame(&frame_bytes, .Snapshot_Create, pl[:], 0, 7), "encode frame")

	fp: Exec_Fixed_Parser
	cons, frame, st := exec_fixed_parser_feed(&fp, frame_bytes[:])
	testing.expect_value(t, cons, len(frame_bytes))
	testing.expect_value(t, st, Exec_Parse_Result.Frame_Ready)
	testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Snapshot_Create)
	testing.expect_value(t, frame.session_id, u32(7))

	dec_req, ok := exec_decode_snapshot_req_payload(frame.payload)
	defer destroy_snapshot_ipc_request(&dec_req)
	testing.expect(t, ok, "decode snapshot IPC req")
	testing.expect_value(t, dec_req.snapshots_dir, req.snapshots_dir)
	testing.expect_value(t, dec_req.snapshot_name, req.snapshot_name)
	testing.expect_value(t, dec_req.source, req.source)
	testing.expect_value(t, dec_req.image, req.image)

	res := Snapshot_IPC_Result{
		ok            = true,
		nonzero_pages = 1234,
		disk_bytes    = 20 * 1024 * 1024,
		err_msg       = "",
	}
	rpl := make([dynamic]u8)
	defer delete(rpl)
	testing.expect(t, exec_encode_snapshot_res_payload(&rpl, res), "encode snapshot IPC res")

	rframe := make([dynamic]u8)
	defer delete(rframe)
	testing.expect(t, exec_encode_frame(&rframe, .Snapshot_Result, rpl[:], 0, 7), "encode result frame")

	p: Exec_Frame_Parser
	exec_parser_init(&p)
	defer exec_parser_destroy(&p)
	rcons, rf, rst := exec_parser_feed(&p, rframe[:])
	testing.expect_value(t, rcons, len(rframe))
	testing.expect_value(t, rst, Exec_Parse_Result.Frame_Ready)
	testing.expect_value(t, rf.msg_type, Exec_Msg_Type.Snapshot_Result)

	dec_res, rok := exec_decode_snapshot_res_payload(rf.payload)
	defer destroy_snapshot_ipc_result(&dec_res)
	testing.expect(t, rok, "decode snapshot IPC res")
	testing.expect_value(t, dec_res.ok, true)
	testing.expect_value(t, dec_res.nonzero_pages, u64(1234))
	testing.expect_value(t, dec_res.disk_bytes, u64(20 * 1024 * 1024))

	cfg := Boot_Config{
		enable_net         = true,
		snapshot_idle_mode = true,
	}
	cfg_payload, cfg_ok := build_run_cfg_payload(cfg, false, 24, 80)
	testing.expect(t, cfg_ok, "build_run_cfg_payload succeeds")
	defer delete(cfg_payload)
	recs := split_nul_records(cfg_payload)
	defer delete(recs)
	found_snap_idle := false
	for rec in recs {
		if rec == "SNAP_IDLE=1" {
			found_snap_idle = true
		}
	}
	testing.expect(t, found_snap_idle, "build_run_cfg_payload must emit SNAP_IDLE=1 when snapshot_idle_mode is true")
	_ = snapshot.SNAPSHOT_VERSION
}

@(test)
test_snapshot_restore_uart2_set_time_preload_and_fifo_guard :: proc(t: ^testing.T) {
	u: device.PL011
	device.pl011_init(&u)
	u.imsc = device.PL011_INT_RX | device.PL011_INT_RT
	mu: sync.Mutex

	// 1. Default wall-clock preload writes a complete 28-byte Set_Time frame and raises RX IRQ.
	before_sec := time.to_unix_seconds(time.now())
	testing.expect(t, push_set_time_to_uart2(&u, &mu), "push_set_time_to_uart2 succeeds on empty FIFO")
	after_sec := time.to_unix_seconds(time.now())
	testing.expect_value(t, u.rx_count, EXEC_SET_TIME_FRAME_SIZE)
	testing.expect(t, u.irq_level, "UART2 RX IRQ asserted after Set_Time preload")

	raw: [EXEC_SET_TIME_FRAME_SIZE]u8
	for i in 0 ..< EXEC_SET_TIME_FRAME_SIZE {
		raw[i] = u8(device.pl011_read(&u, device.PL011_DR))
	}
	testing.expect_value(t, u.rx_count, 0)

	p := new(Exec_Fixed_Parser)
	defer free(p)
	cons, f, st := exec_fixed_parser_feed(p, raw[:])
	testing.expect_value(t, cons, EXEC_SET_TIME_FRAME_SIZE)
	testing.expect_value(t, st, Exec_Parse_Result.Frame_Ready)
	testing.expect_value(t, f.msg_type, Exec_Msg_Type.Set_Time)
	sec, nsec, ok := exec_decode_set_time(f.payload)
	testing.expect(t, ok, "decoded Set_Time payload from UART2 DR")
	testing.expect(t, sec >= before_sec && sec <= after_sec, "UART2 Set_Time sec matches host UTC")
	testing.expect(t, nsec >= 0 && nsec < 1_000_000_000, "UART2 Set_Time nsec in valid range")

	// 2. FIFO-full guard: when fewer than 28 bytes of space remain, push must fail atomically with 0 bytes written.
	fill := make([]u8, device.PL011_RX_FIFO_CAP - (EXEC_SET_TIME_FRAME_SIZE - 1))
	defer delete(fill)
	_ = device.pl011_push_rx_slice(&u, fill)
	before_count := u.rx_count
	testing.expect(t, !push_set_time_to_uart2(&u, &mu, 1_766_367_844, 42), "push_set_time_to_uart2 fails when FIFO lacks full frame space")
	testing.expect_value(t, u.rx_count, before_count)
}

@(test)
test_virtio_balloon_snapshot_capture_and_restore_preserves_4_queues_and_stats_buf :: proc(t: ^testing.T) {
	b: virtio.Balloon_Device
	virtio.balloon_init(&b, 128 * 1024 * 1024)
	defer virtio.balloon_destroy(&b)

	tr := &b.transport
	tr.driver_features = virtio.VIRTIO_F_VERSION_1 | virtio.VIRTIO_BALLOON_F_STATS_VQ | virtio.VIRTIO_BALLOON_F_DEFLATE_ON_OOM | virtio.VIRTIO_BALLOON_F_REPORTING
	tr.status = virtio.STATUS_ACKNOWLEDGE | virtio.STATUS_DRIVER | virtio.STATUS_FEATURES_OK | virtio.STATUS_DRIVER_OK
	tr.config_generation = 4
	tr.interrupt_status = virtio.IRQ_CONFIG_CHANGE
	tr.irq_level = true

	for i in u32(0) ..< 4 {
		tr.queues[i].size = 256
		tr.queues[i].ready = true
		tr.queues[i].desc_gpa = 0x4300_0000 + u64(i) * 0x10000
		tr.queues[i].avail_gpa = 0x4300_1000 + u64(i) * 0x10000
		tr.queues[i].used_gpa = 0x4300_2000 + u64(i) * 0x10000
		tr.queues[i].last_avail_idx = u16(10 + i)
		tr.queues[i].last_used_idx = u16(8 + i)
	}
	_ = virtio.balloon_set_target_pages(&b, 4096)
	b.actual_pages = 2048
	b.has_stats_buf = true
	b.stats_head_idx = 5

	snap := capture_virtio_mmio_snapshot(&b.transport, true, false)
	testing.expect_value(t, snap.present, u8(1))
	testing.expect_value(t, snap.device_id, virtio.VIRTIO_ID_BALLOON)
	testing.expect_value(t, snap.num_queues, u32(4))

	restored: virtio.Balloon_Device
	virtio.balloon_init(&restored, 128 * 1024 * 1024)
	defer virtio.balloon_destroy(&restored)
	testing.expect(t, restore_virtio_mmio_snapshot(&restored.transport, &snap), "restore balloon mmio snapshot")
	virtio.balloon_restore_state(&restored, b.target_pages, b.actual_pages, b.has_stats_buf, b.stats_head_idx)

	testing.expect_value(t, restored.transport.driver_features, b.transport.driver_features)
	testing.expect_value(t, restored.transport.status, b.transport.status)
	testing.expect_value(t, restored.transport.irq_level, true)
	testing.expect_value(t, restored.target_pages, u32(4096))
	testing.expect_value(t, restored.actual_pages, u32(2048))
	testing.expect_value(t, restored.has_stats_buf, true)
	testing.expect_value(t, restored.stats_head_idx, u16(5))
	testing.expect_value(t, virtio.mmio_read(&restored.transport, virtio.MMIO_CONFIG_SPACE + virtio.BALLOON_CFG_NUM_PAGES, 4), u64(4096))
	testing.expect_value(t, virtio.mmio_read(&restored.transport, virtio.MMIO_CONFIG_SPACE + virtio.BALLOON_CFG_ACTUAL, 4), u64(2048))
	testing.expect_value(t, restored.transport.queues[3].desc_gpa, u64(0x4303_0000))
	testing.expect_value(t, restored.transport.queues[3].last_avail_idx, u16(13))
}
