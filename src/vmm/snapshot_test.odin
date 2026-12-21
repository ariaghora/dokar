package vmm

import "core:testing"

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
	restore_virtio_mmio_snapshot(&restored, &snap)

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
	cfg_payload := build_run_cfg_payload(cfg, false, 24, 80)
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
