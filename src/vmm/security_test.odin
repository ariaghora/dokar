package vmm

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../device"
import "../snapshot"
import "../virtio"

// Regression tests for VMM, Snapshot IPC, Permissions, /dokar.cfg, and Signal safety
// security audit remediations (H-4 serial marker, M-1, M-2, M-3, L-2, L-3/F-02, L-6).

@(test)
test_security_m1_restore_virtio_mmio_snapshot_validation :: proc(t: ^testing.T) {
	tr: virtio.MMIO_Transport
	qsizes := [2]u16{128, 128}
	virtio.mmio_init(&tr, virtio.VIRTIO_ID_NET, virtio.VIRTIO_F_VERSION_1, qsizes[:])

	// 1. Mismatched device_id rejected.
	snap := snapshot.Virtio_MMIO_Snapshot{
		present    = 1,
		device_id  = virtio.VIRTIO_ID_BLOCK,
		num_queues = 1,
		queues     = {{size = 64, ready = 1}, {}, {}, {}},
	}
	testing.expect(t, !restore_virtio_mmio_snapshot(&tr, &snap), "mismatched device_id must fail")

	// 2. Ready queue with size == 0 rejected.
	snap.device_id = virtio.VIRTIO_ID_NET
	snap.queues[0] = snapshot.Virtio_Queue_Snapshot{size = 0, ready = 1}
	testing.expect(t, !restore_virtio_mmio_snapshot(&tr, &snap), "ready queue size==0 must fail")

	// 3. Non-power-of-2 queue size rejected.
	snap.queues[0] = snapshot.Virtio_Queue_Snapshot{size = 48, ready = 1}
	testing.expect(t, !restore_virtio_mmio_snapshot(&tr, &snap), "non-pow2 queue size must fail")

	// 4. Queue size > max_size rejected.
	snap.queues[0] = snapshot.Virtio_Queue_Snapshot{size = 256, ready = 1}
	testing.expect(t, !restore_virtio_mmio_snapshot(&tr, &snap), "queue size > max_size must fail")

	// 5. num_queues > transport.num_queues rejected.
	snap.num_queues = 3
	snap.queues[0] = snapshot.Virtio_Queue_Snapshot{size = 64, ready = 1}
	testing.expect(t, !restore_virtio_mmio_snapshot(&tr, &snap), "num_queues > transport.num_queues must fail")

	// 6. Valid queue config succeeds (including unused unready queue 1 with size == 0).
	snap.num_queues = 2
	snap.queues[0] = snapshot.Virtio_Queue_Snapshot{size = 64, ready = 1}
	snap.queues[1] = snapshot.Virtio_Queue_Snapshot{size = 0, ready = 0}
	testing.expect(t, restore_virtio_mmio_snapshot(&tr, &snap), "valid snapshot must succeed")
	testing.expect_value(t, tr.queues[0].size, u16(64))
	testing.expect_value(t, tr.queues[0].ready, true)
	testing.expect_value(t, tr.queues[1].ready, false)
}

@(test)
test_security_m2_snapshot_ipc_rejects_untrusted_dir :: proc(t: ^testing.T) {
	rt := new(VM_Runtime)
	defer free(rt)
	rt.snap_dir = "/trusted/dokar/snapshots"

	req := Snapshot_IPC_Request{
		snapshots_dir = "/tmp/attacker_dir",
		snapshot_name = "valid-snap",
		source        = "c1",
		image         = "alpine",
	}
	req_pl := make([dynamic]u8)
	defer delete(req_pl)
	testing.expect(t, exec_encode_snapshot_req_payload(&req_pl, req), "encode req")

	resp_pl := make([dynamic]u8)
	defer delete(resp_pl)
	vmm_handle_snapshot_ipc(rt, req_pl[:], &resp_pl)

	res, rok := exec_decode_snapshot_res_payload(resp_pl[:])
	defer destroy_snapshot_ipc_result(&res)
	testing.expect(t, rok, "decode snapshot ipc error response")
	testing.expect(t, !res.ok, "untrusted snapshots_dir must be rejected")
	testing.expect(t, strings.contains(res.err_msg, "trusted"), "error message should cite trusted snapshots root")

	// Also reject traversal snapshot name even with trusted dir.
	bad_name_req := Snapshot_IPC_Request{
		snapshots_dir = "/trusted/dokar/snapshots",
		snapshot_name = "../escape",
		source        = "c1",
		image         = "alpine",
	}
	clear(&req_pl)
	clear(&resp_pl)
	testing.expect(t, exec_encode_snapshot_req_payload(&req_pl, bad_name_req), "encode bad name req")
	vmm_handle_snapshot_ipc(rt, req_pl[:], &resp_pl)
	res2, rok2 := exec_decode_snapshot_res_payload(resp_pl[:])
	defer destroy_snapshot_ipc_result(&res2)
	testing.expect(t, rok2 && !res2.ok, "invalid snapshot name must be rejected")
}

@(test)
test_security_h4_snap_ready_ignored_on_app_stdout_only_accepted_on_ctrl :: proc(t: ^testing.T) {
	// 1. Application stdout (UART0 serial_on_tx) printing DOKAR_SNAP_READY must NOT trigger snapshot.
	st := Serial_Tracker{quiet = true}
	for ch in transmute([]u8)string("DOKAR_SNAP_READY\n") {
		serial_on_tx(&st, ch)
	}
	testing.expect(t, !st.has_init_marker, "no spurious init marker")

	// 2. Control channel (UART1 ctrl_on_tx) receiving DOKAR_SNAP_READY MUST set snap_ready_flag.
	snap_ready := false
	uart1: device.PL011
	ct := Ctrl_Tracker{
		uart            = &uart1,
		snap_ready_flag = &snap_ready,
	}
	device.pl011_init(&uart1, ctrl_on_tx, &ct)
	for ch in transmute([]u8)string("\nDOKAR_SNAP_READY\n") {
		device.pl011_write(&uart1, device.PL011_DR, u64(ch))
	}
	testing.expect(t, sync.atomic_load(&snap_ready), "ctrl UART1 must accept DOKAR_SNAP_READY")
}

@(test)
test_security_l3_and_f02_run_cfg_payload_rejects_nul_and_overflow :: proc(t: ^testing.T) {
	// Embedded NUL in env, command, workdir, hostname, user_spec, mount, extra_host, tmpfs must fail closed.
	bad_envs := [?]string{"OK=1", "EVIL=a\x00ARG=/bin/sh"}
	p1, ok1 := build_run_cfg_payload(Boot_Config{envs = bad_envs[:], command = {"/bin/true"}}, false, 24, 80)
	testing.expect(t, !ok1 && p1 == nil, "embedded NUL in env must fail")

	bad_cmd := [?]string{"/bin/echo", "hi\x00RO=0"}
	p2, ok2 := build_run_cfg_payload(Boot_Config{command = bad_cmd[:]}, false, 24, 80)
	testing.expect(t, !ok2 && p2 == nil, "embedded NUL in command must fail")

	p3, ok3 := build_run_cfg_payload(Boot_Config{workdir = "/tmp\x00/etc", command = {"/bin/true"}}, false, 24, 80)
	testing.expect(t, !ok3 && p3 == nil, "embedded NUL in workdir must fail")

	p4, ok4 := build_run_cfg_payload(Boot_Config{hostname = "box\x00evil", command = {"/bin/true"}}, false, 24, 80)
	testing.expect(t, !ok4 && p4 == nil, "embedded NUL in hostname must fail")

	p5, ok5 := build_run_cfg_payload(Boot_Config{user_spec = "1000\x00:0", command = {"/bin/true"}}, false, 24, 80)
	testing.expect(t, !ok5 && p5 == nil, "embedded NUL in user_spec must fail")

	// Oversized payload (> 64 KiB - 1) must fail closed with zero leaks.
	big_val := strings.repeat("A", 4096)
	defer delete(big_val)
	big_envs := make([]string, 20)
	defer delete(big_envs)
	for i in 0 ..< len(big_envs) {
		big_envs[i] = big_val
	}
	p6, ok6 := build_run_cfg_payload(Boot_Config{envs = big_envs, command = {"/bin/true"}}, false, 24, 80)
	testing.expect(t, !ok6 && p6 == nil, "payload > 64 KiB must fail closed")
}

@(test)
test_security_l2_and_m3_mem_cap_and_private_file_permissions :: proc(t: ^testing.T) {
	// L-2: mem_mib > MAX_GUEST_MEM_MIB rejected immediately before HV calls.
	res := boot(Boot_Config{mem_mib = MAX_GUEST_MEM_MIB + 1})
	testing.expect_value(t, res.stop_reason, Stop_Reason.Error)

	// M-3: Stats file, timestamp log file, and run dir use 0600 / 0700.
	base := fmt.aprintf("/tmp/dokar_sec_m3_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(base)
	defer _ = os.remove_all(base)

	stats_path := fmt.aprintf("%s/stats/c1.stats", base)
	defer delete(stats_path)
	testing.expect(t, stats_snapshot_write_file(stats_path, Stats_Snapshot{pid = 1}), "write stats")

	ts_path := fmt.aprintf("%s/logs/console.log.ts", base)
	defer delete(ts_path)
	testing.expect(t, ensure_dir_all(fmt.tprintf("%s/logs", base)), "ensure logs dir")
	tsw: Log_Timestamp_Writer
	testing.expect(t, log_ts_writer_open(&tsw, ts_path), "open ts log")
	log_ts_writer_close(&tsw)

	check_mode :: proc(t: ^testing.T, path: string, want: u32) {
		cpath := strings.clone_to_cstring(path)
		defer delete(cpath)
		st: posix.stat_t
		testing.expect(t, posix.stat(cpath, &st) == .OK, "stat")
		testing.expect_value(t, u32(transmute(u16)st.st_mode) & 0o777, want)
	}
	stats_dir := fmt.aprintf("%s/stats", base); defer delete(stats_dir)
	logs_dir := fmt.aprintf("%s/logs", base); defer delete(logs_dir)
	check_mode(t, stats_dir, 0o700)
	check_mode(t, logs_dir, 0o700)
	check_mode(t, stats_path, 0o600)
	check_mode(t, ts_path, 0o600)
}
