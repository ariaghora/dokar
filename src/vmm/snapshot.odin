package vmm

import "core:c"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "../device"
import "../hv"
import "../loader"
import "../net"
import "../snapshot"
import "../virtio"

// =============================================================================
// Device State Capture & Restore (PL011, VirtIO-MMIO + Split Virtqueues)
// =============================================================================

capture_pl011_snapshot :: proc(u: ^device.PL011, present: bool) -> (out: snapshot.PL011_Snapshot) {
	if !present || u == nil {
		return {}
	}
	out.present = 1
	out.irq_level = 1 if u.irq_level else 0
	out.rsr = u.rsr
	out.ilpr = u.ilpr
	out.ibrd = u.ibrd
	out.fbrd = u.fbrd
	out.lcr_h = u.lcr_h
	out.cr = u.cr
	out.ifls = u.ifls
	out.imsc = u.imsc
	out.ris = u.ris
	out.dmacr = u.dmacr

	n := min(u.rx_count, snapshot.PL011_SNAP_RX_CAP)
	out.rx_len = u16(n)
	for i in 0 ..< n {
		idx := (u.rx_head + i) & (device.PL011_RX_FIFO_CAP - 1)
		out.rx_buf[i] = u.rx_fifo[idx]
	}
	return out
}

restore_pl011_snapshot :: proc(u: ^device.PL011, s: ^snapshot.PL011_Snapshot) {
	if u == nil || s == nil || s.present == 0 {
		return
	}
	u.rsr = s.rsr
	u.ilpr = s.ilpr
	u.ibrd = s.ibrd
	u.fbrd = s.fbrd
	u.lcr_h = s.lcr_h
	u.cr = s.cr
	u.ifls = s.ifls
	u.imsc = s.imsc
	u.ris = s.ris
	u.dmacr = s.dmacr
	u.irq_level = s.irq_level != 0

	u.rx_head = 0
	n := min(int(s.rx_len), snapshot.PL011_SNAP_RX_CAP)
	if n > 0 {
		copy(u.rx_fifo[:n], s.rx_buf[:n])
	}
	u.rx_tail = n
	u.rx_count = n
}

capture_virtio_mmio_snapshot :: proc(
	t: ^virtio.MMIO_Transport,
	present: bool,
	read_only: bool,
) -> (out: snapshot.Virtio_MMIO_Snapshot) {
	if !present || t == nil {
		return {}
	}
	out.present = 1
	out.irq_level = 1 if t.irq_level else 0
	out.read_only = 1 if read_only else 0
	out.device_id = t.device_id
	out.device_features = t.device_features
	out.driver_features = t.driver_features
	out.device_features_sel = t.device_features_sel
	out.driver_features_sel = t.driver_features_sel
	out.queue_sel = t.queue_sel
	out.num_queues = min(t.num_queues, snapshot.MAX_SNAP_VIRTIO_QUEUES)
	out.status = t.status
	out.interrupt_status = t.interrupt_status
	out.config_generation = t.config_generation

	for i in u32(0) ..< out.num_queues {
		q := &t.queues[i]
		out.queues[i] = snapshot.Virtio_Queue_Snapshot{
			max_size       = q.max_size,
			size           = q.size,
			ready          = 1 if q.ready else 0,
			desc_gpa       = q.desc_gpa,
			avail_gpa      = q.avail_gpa,
			used_gpa       = q.used_gpa,
			last_avail_idx = q.last_avail_idx,
			last_used_idx  = q.last_used_idx,
		}
	}
	return out
}

restore_virtio_mmio_snapshot :: proc(t: ^virtio.MMIO_Transport, s: ^snapshot.Virtio_MMIO_Snapshot) -> bool {
	if t == nil || s == nil || s.present == 0 {
		return false
	}
	if s.device_id != t.device_id {
		return false
	}
	if s.num_queues > t.num_queues || s.num_queues > snapshot.MAX_SNAP_VIRTIO_QUEUES {
		return false
	}

	qcnt := min(t.num_queues, min(s.num_queues, snapshot.MAX_SNAP_VIRTIO_QUEUES))
	for i in u32(0) ..< qcnt {
		sq := &s.queues[i]
		q := &t.queues[i]
		if sq.ready != 0 {
			if sq.size == 0 || sq.size > q.max_size || (sq.size & (sq.size - 1)) != 0 {
				return false
			}
		} else if sq.size != 0 {
			if sq.size > q.max_size || (sq.size & (sq.size - 1)) != 0 {
				return false
			}
		}
	}

	t.driver_features = s.driver_features & t.device_features
	t.device_features_sel = s.device_features_sel
	t.driver_features_sel = s.driver_features_sel
	t.queue_sel = s.queue_sel
	sync.atomic_store(&t.status, s.status)
	t.interrupt_status = s.interrupt_status
	t.config_generation = s.config_generation
	t.irq_level = s.irq_level != 0

	for i in u32(0) ..< qcnt {
		sq := &s.queues[i]
		q := &t.queues[i]
		q.size = sq.size
		q.ready = sq.ready != 0
		q.desc_gpa = sq.desc_gpa
		q.avail_gpa = sq.avail_gpa
		q.used_gpa = sq.used_gpa
		q.last_avail_idx = sq.last_avail_idx
		q.last_used_idx = sq.last_used_idx
	}
	return true
}

// =============================================================================
// Live Snapshot Capture (vCPU 0 thread — pauses SMP & freezes device pumps)
// =============================================================================

@(private)
vmm_capture_live_snapshot :: proc(
	rt: ^VM_Runtime,
	snapshots_dir: string,
	snapshot_name: string,
	info: ^snapshot.Snapshot_Info,
) -> (nonzero_pages: u64, disk_bytes: u64, err_msg: string, ok: bool) {
	if rt.mount_count > 0 {
		return 0, 0, "cannot snapshot VM with active virtio-fs bind/volume mounts (host FUSE file descriptors cannot be migrated across processes)", false
	}
	if !snapshot.is_valid_snapshot_key(snapshot_name) {
		return 0, 0, "invalid snapshot name", false
	}

	meta := new(snapshot.Snapshot_Meta)
	defer {
		snapshot.snapshot_meta_destroy(meta)
		free(meta)
	}
	meta.header.vcpu_count = rt.smp.vcpu_count

	// 1. Pause all secondary vCPUs and capture their architectural state on their owning threads.
	if perr := smp_pause_and_capture_secondaries(rt, meta); perr != .None {
		smp_resume_secondaries(rt)
		return 0, 0, fmt.tprintf("failed to capture secondary vCPU state: %v", perr), false
	}
	defer smp_resume_secondaries(rt)

	// 2. Lock background device pumps so no host thread mutates UARTs, net_dev, or guest RAM.
	if rt.uart_mu != nil { sync.mutex_lock(rt.uart_mu) }
	defer if rt.uart_mu != nil { sync.mutex_unlock(rt.uart_mu) }

	if rt.has_net && rt.net_mu != nil { sync.mutex_lock(rt.net_mu) }
	defer if rt.has_net && rt.net_mu != nil { sync.mutex_unlock(rt.net_mu) }

	if rt.has_balloon && rt.balloon_mu != nil { sync.mutex_lock(rt.balloon_mu) }
	defer if rt.has_balloon && rt.balloon_mu != nil { sync.mutex_unlock(rt.balloon_mu) }

	// 3. Capture vCPU 0 state (on primary thread).
	if verr := snapshot.capture_vcpu_state(rt.smp.vcpus[0].vcpu, &meta.vcpus[0], 0, true); verr != .None {
		return 0, 0, fmt.tprintf("failed to capture primary vCPU state: %v", verr), false
	}

	// 4. Capture in-kernel GICv3 distributor + redistributor state.
	gic_blob, gerr := snapshot.capture_gic_state()
	if gerr != .None {
		return 0, 0, fmt.tprintf("failed to capture GICv3 state: %v", gerr), false
	}
	meta.gic_state = gic_blob

	// 5. Capture device metadata & registers.
	flags: u64 = 0
	if rt.run_mode { flags |= snapshot.SNAP_FLAG_RUN_MODE }
	if rt.snap_idle_mode { flags |= snapshot.SNAP_FLAG_IMAGE_IDLE }
	if rt.has_blk { flags |= snapshot.SNAP_FLAG_HAS_BLK }
	if rt.blk_read_only { flags |= snapshot.SNAP_FLAG_BLK_RO }
	if rt.blk_use_overlay { flags |= snapshot.SNAP_FLAG_BLK_OVERLAY }
	if rt.has_net { flags |= snapshot.SNAP_FLAG_HAS_NET }
	if rt.has_uart2 { flags |= snapshot.SNAP_FLAG_HAS_EXEC }
	if rt.has_balloon { flags |= snapshot.SNAP_FLAG_HAS_BALLOON }

	dm := &meta.device_meta
	dm.ram_base = RAM_BASE
	dm.dtb_gpa = rt.dtb_gpa
	dm.gic_dist_base = rt.gic_dist_base
	dm.gic_rdist_base = rt.gic_rdist_base
	dm.guest_ctrl_base = GUEST_CTRL_BASE
	dm.uart0_base = UART0_BASE
	dm.uart1_base = UART1_BASE if rt.run_mode else 0
	dm.uart2_base = UART2_BASE if rt.has_uart2 else 0
	dm.virtio_blk_base = VIRTIO_MMIO_BASE if rt.has_blk else 0
	dm.virtio_net_base = VIRTIO_NET_MMIO_BASE if rt.has_net else 0
	dm.virtio_balloon_base = VIRTIO_BALLOON_MMIO_BASE if rt.has_balloon else 0
	dm.host_cnt_capture = snapshot.host_timer_counter()
	dm.flags = flags

	if rt.guest_ctrl != nil {
		dm.guest_ctrl_exit = rt.guest_ctrl.exit_code
		dm.guest_ctrl_has = 1 if rt.guest_ctrl.has_exit_code else 0
	}
	if rt.uarts != nil {
		dm.uarts[0] = capture_pl011_snapshot(&rt.uarts[0], true)
		dm.uarts[1] = capture_pl011_snapshot(&rt.uarts[1], rt.run_mode)
		dm.uarts[2] = capture_pl011_snapshot(&rt.uarts[2], rt.has_uart2)
	}
	rootfs_src := ""
	if rt.has_blk && rt.blk_dev != nil {
		dm.blk_image_size = rt.blk_dev.image_size
		dm.virtio_blk = capture_virtio_mmio_snapshot(&rt.blk_dev.transport, true, rt.blk_dev.read_only)
		if !rt.blk_dev.read_only && rt.blk_dev.fd >= 0 {
			_ = posix.fsync(rt.blk_dev.fd)
		}
		rootfs_src = rt.rootfs_path
	}
	if rt.has_net && rt.net_dev != nil {
		dm.net_mac = rt.net_dev.mac
		dm.net_mtu = rt.net_dev.mtu
		dm.virtio_net = capture_virtio_mmio_snapshot(&rt.net_dev.transport, true, false)
	}
	if rt.has_balloon && rt.balloon_dev != nil {
		dm.balloon_target_pages = rt.balloon_dev.target_pages
		dm.balloon_actual_pages = rt.balloon_dev.actual_pages
		dm.balloon_stats_head_idx = rt.balloon_dev.stats_head_idx
		dm.balloon_has_stats_buf = 1 if rt.balloon_dev.has_stats_buf else 0
		dm.virtio_balloon = capture_virtio_mmio_snapshot(&rt.balloon_dev.transport, true, false)
	}

	if info != nil {
		if info.created_unix == 0 {
			info.created_unix = time.to_unix_seconds(time.now())
		}
		info.has_net = rt.has_net
		info.read_only = rt.blk_read_only
		info.use_overlay = rt.blk_use_overlay
		info.image_idle = rt.snap_idle_mode
	}

	// 6. NEON zero-page scan -> sparse mem.raw + meta.snap + CoW rootfs.img + info.json atomically.
	serr := snapshot.save_snapshot_bundle(snapshots_dir, snapshot_name, meta, rt.ram_slice, rootfs_src, info)
	if serr != .None {
		return 0, 0, fmt.tprintf("failed to save snapshot bundle '%s': %v", snapshot_name, serr), false
	}

	disk := snapshot.snapshot_disk_usage_bytes(snapshots_dir, snapshot_name)
	return meta.header.nonzero_pages, disk, "", true
}

// Called from Exec_Bridge thread when a CLI process requests a live snapshot of this running container.
// Resolves the host VMM's trusted snapshots root directory so IPC clients cannot redirect
// snapshot writes to arbitrary host paths.
@(private)
vmm_resolve_trusted_snapshots_dir :: proc(rt: ^VM_Runtime, allocator := context.allocator) -> (dir: string, owned: bool) {
	if rt != nil && len(rt.snap_dir) > 0 {
		return strings.trim_right(rt.snap_dir, "/"), false
	}
	if dh, ok := os.lookup_env("DOKAR_HOME", allocator); ok {
		defer delete(dh, allocator)
		if len(dh) > 0 {
			return fmt.aprintf("%s/snapshots", strings.trim_right(dh, "/"), allocator = allocator), true
		}
	}
	if xdg, ok := os.lookup_env("XDG_DATA_HOME", allocator); ok {
		defer delete(xdg, allocator)
		if len(xdg) > 0 {
			return fmt.aprintf("%s/dokar/snapshots", strings.trim_right(xdg, "/"), allocator = allocator), true
		}
	}
	if home, ok := os.lookup_env("HOME", allocator); ok {
		defer delete(home, allocator)
		if len(home) > 0 {
			return fmt.aprintf("%s/.local/share/dokar/snapshots", strings.trim_right(home, "/"), allocator = allocator), true
		}
	}
	return "", false
}

@(private)
vmm_handle_snapshot_ipc :: proc(ctx: rawptr, req_payload: []u8, resp_payload: ^[dynamic]u8) {
	rt := (^VM_Runtime)(ctx)
	if rt == nil {
		_ = exec_encode_snapshot_res_payload(resp_payload, Snapshot_IPC_Result{
			ok      = false,
			err_msg = "snapshot runtime unavailable",
		})
		return
	}

	req, rok := exec_decode_snapshot_req_payload(req_payload)
	if !rok {
		_ = exec_encode_snapshot_res_payload(resp_payload, Snapshot_IPC_Result{
			ok      = false,
			err_msg = "malformed snapshot IPC request",
		})
		return
	}
	defer destroy_snapshot_ipc_request(&req)

	if !snapshot.is_valid_snapshot_key(req.snapshot_name) {
		_ = exec_encode_snapshot_res_payload(resp_payload, Snapshot_IPC_Result{
			ok      = false,
			err_msg = "invalid snapshot name",
		})
		return
	}

	trusted_dir, trusted_owned := vmm_resolve_trusted_snapshots_dir(rt)
	defer if trusted_owned { delete(trusted_dir) }
	if len(trusted_dir) == 0 {
		_ = exec_encode_snapshot_res_payload(resp_payload, Snapshot_IPC_Result{
			ok      = false,
			err_msg = "trusted snapshots directory unavailable",
		})
		return
	}
	if len(req.snapshots_dir) > 0 && strings.trim_right(req.snapshots_dir, "/") != trusted_dir {
		_ = exec_encode_snapshot_res_payload(resp_payload, Snapshot_IPC_Result{
			ok      = false,
			err_msg = "snapshot directory outside trusted snapshots root",
		})
		return
	}

	sync.mutex_lock(&rt.live_snap_mu)
	rt.live_snap_req = req
	rt.live_snap_res = {}
	rt.live_snap_done = false
	sync.atomic_store(&rt.live_snap_pending, true)
	sync.atomic_store(rt.wake_requested, true)
	v0 := rt.smp.vcpus[0].vcpu
	_ = hv.hv_vcpus_exit(&v0, 1)

	for !rt.live_snap_done && !sync.atomic_load(&rt.smp.shutdown) {
		sync.cond_wait(&rt.live_snap_cond, &rt.live_snap_mu)
	}
	done := rt.live_snap_done
	res := rt.live_snap_res
	rt.live_snap_res = {}
	rt.live_snap_req = {}
	sync.mutex_unlock(&rt.live_snap_mu)

	defer destroy_snapshot_ipc_result(&res)
	if !done {
		_ = exec_encode_snapshot_res_payload(resp_payload, Snapshot_IPC_Result{
			ok      = false,
			err_msg = "container exited before snapshot completed",
		})
		return
	}
	_ = exec_encode_snapshot_res_payload(resp_payload, res)
}

// Executed on vCPU 0 thread when live_snap_pending is raised by Exec_Bridge.
@(private)
vmm_service_live_snapshot_request :: proc(rt: ^VM_Runtime) {
	sync.mutex_lock(&rt.live_snap_mu)
	req := rt.live_snap_req
	sync.mutex_unlock(&rt.live_snap_mu)

	trusted_dir, trusted_owned := vmm_resolve_trusted_snapshots_dir(rt)
	defer if trusted_owned { delete(trusted_dir) }

	nz: u64 = 0
	disk: u64 = 0
	emsg := ""
	ok := false
	if len(trusted_dir) == 0 {
		emsg = "trusted snapshots directory unavailable"
	} else if len(req.snapshots_dir) > 0 && strings.trim_right(req.snapshots_dir, "/") != trusted_dir {
		emsg = "snapshot directory outside trusted snapshots root"
	} else {
		info := snapshot.Snapshot_Info{
			name         = req.snapshot_name,
			source       = req.source,
			source_kind  = "container",
			image        = req.image,
			created_unix = time.to_unix_seconds(time.now()),
		}
		nz, disk, emsg, ok = vmm_capture_live_snapshot(rt, trusted_dir, req.snapshot_name, &info)
	}

	sync.mutex_lock(&rt.live_snap_mu)
	rt.live_snap_res = Snapshot_IPC_Result{
		ok            = ok,
		nonzero_pages = nz,
		disk_bytes    = disk,
		err_msg       = strings.clone(emsg) if len(emsg) > 0 else "",
	}
	rt.live_snap_done = true
	sync.cond_broadcast(&rt.live_snap_cond)
	sync.mutex_unlock(&rt.live_snap_mu)
}

// Client helper: sends a live Snapshot_Create IPC request to a running container's Exec_Bridge socket.
snapshot_ipc_send_create :: proc(
	sock_path: string,
	req: Snapshot_IPC_Request,
	allocator := context.allocator,
) -> (res: Snapshot_IPC_Result, ok: bool) {
	if len(sock_path) == 0 {
		return Snapshot_IPC_Result{err_msg = strings.clone("container has no control socket", allocator)}, false
	}

	addr: posix.sockaddr_un
	if len(sock_path) >= len(addr.sun_path) {
		return Snapshot_IPC_Result{err_msg = strings.clone("control socket path too long", allocator)}, false
	}

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return Snapshot_IPC_Result{err_msg = strings.clone("failed to create Unix socket", allocator)}, false
	}
	defer posix.close(fd)

	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(sock_path) {
		addr.sun_path[i] = c.char(sock_path[i])
	}
	addr.sun_path[len(sock_path)] = 0

	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		return Snapshot_IPC_Result{err_msg = strings.clone("failed to connect to running container control socket", allocator)}, false
	}

	pl := make([dynamic]u8, 0, 256, allocator)
	defer delete(pl)
	if !exec_encode_snapshot_req_payload(&pl, req) {
		return Snapshot_IPC_Result{err_msg = strings.clone("failed to encode snapshot request", allocator)}, false
	}

	frame_buf := make([dynamic]u8, 0, len(pl) + EXEC_HEADER_SIZE, allocator)
	defer delete(frame_buf)
	if !exec_encode_frame(&frame_buf, .Snapshot_Create, pl[:], 0, 1) {
		return Snapshot_IPC_Result{err_msg = strings.clone("failed to encode snapshot frame", allocator)}, false
	}

	write_all_fd(fd, frame_buf[:])

	parser: Exec_Frame_Parser
	exec_parser_init(&parser, allocator)
	defer exec_parser_destroy(&parser)

	rbuf: [4096]u8
	for {
		n := posix.read(fd, &rbuf[0], len(rbuf))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return Snapshot_IPC_Result{err_msg = strings.clone("error reading snapshot response", allocator)}, false
		}
		if n == 0 {
			return Snapshot_IPC_Result{err_msg = strings.clone("container closed control socket before snapshot completed", allocator)}, false
		}
		pos := 0
		for pos < int(n) {
			cons, frame, st := exec_parser_feed(&parser, rbuf[pos:int(n)])
			if cons <= 0 {
				break
			}
			pos += cons
			if st == .Protocol_Error {
				return Snapshot_IPC_Result{err_msg = strings.clone("protocol error in snapshot response", allocator)}, false
			}
			if st == .Frame_Ready && frame.msg_type == .Snapshot_Result {
				decoded, dok := exec_decode_snapshot_res_payload(frame.payload, allocator)
				if !dok {
					return Snapshot_IPC_Result{err_msg = strings.clone("invalid snapshot response payload", allocator)}, false
				}
				return decoded, decoded.ok
			}
		}
	}
}

// =============================================================================
// Direct In-VMM UART2 Command Runner (for warm-started snapshot command exec)
// =============================================================================

DIRECT_EXEC_TX_RING_CAP :: 256 * 1024
DIRECT_EXEC_RX_RING_CAP :: 128 * 1024

Direct_Exec_Runner :: struct {
	rt:             ^VM_Runtime,
	uart1:          ^device.PL011,
	uart2:          ^device.PL011,
	uart_mu:        ^sync.Mutex,
	vcpu:           hv.VCPU,
	wake_requested: ^bool,
	wake_pipe:      [2]posix.FD,
	sig_pipe:       [2]posix.FD,

	tx_mu:          sync.Mutex,
	tx_ring:        []u8,
	tx_head:        int,
	tx_count:       int,

	rx_buf:         []u8,
	rx_head:        int,
	rx_count:       int,

	session_id:     u32,
	use_tty:        bool,
	stdin_open:     bool,
	disable_stdin:  bool,
	sync_on_exit:   bool,
	tee_fd:         posix.FD,
	has_tee_fd:     bool,
	ts_writer:      ^Log_Timestamp_Writer,

	exit_code:      int,
	has_exit_code:  bool,
	stop:           bool,
	started:        bool,
	th:             ^thread.Thread,
}

@(private)
direct_exec_uart_on_tx :: proc(ctx: rawptr, ch: u8) {
	r := (^Direct_Exec_Runner)(ctx)
	if r == nil || !r.started {
		return
	}
	sync.mutex_lock(&r.tx_mu)
	was_empty := r.tx_count == 0
	cap_len := len(r.tx_ring)
	if cap_len > 0 && r.tx_count < cap_len {
		tail := (r.tx_head + r.tx_count) & (cap_len - 1)
		r.tx_ring[tail] = ch
		r.tx_count += 1
	}
	need_wake := was_empty || (r.tx_count == cap_len / 2)
	sync.mutex_unlock(&r.tx_mu)
	if need_wake && r.wake_pipe[1] >= 0 {
		w: u8 = 'T'
		_ = posix.write(r.wake_pipe[1], &w, 1)
	}
}

@(private)
direct_exec_pump_proc :: proc(t: ^thread.Thread) {
	r := (^Direct_Exec_Runner)(t.data)

	local_tx := make([]u8, DIRECT_EXEC_TX_RING_CAP)
	defer delete(local_tx)

	parser := new(Exec_Fixed_Parser)
	defer free(parser)

	drain_buf: [64]u8
	stdin_buf: [4096]u8
	stdin_eof := !r.stdin_open || r.disable_stdin
	sig_closed := r.sig_pipe[0] < 0

	for !sync.atomic_load(&r.stop) {
		// 1. Drain guest TX bytes from UART2.
		n_tx := 0
		sync.mutex_lock(&r.tx_mu)
		if r.tx_count > 0 && len(r.tx_ring) > 0 {
			cap_len := len(r.tx_ring)
			first := min(r.tx_count, cap_len - r.tx_head)
			copy(local_tx[0:first], r.tx_ring[r.tx_head : r.tx_head + first])
			if first < r.tx_count {
				rem := r.tx_count - first
				copy(local_tx[first : first + rem], r.tx_ring[0:rem])
			}
			n_tx = r.tx_count
			r.tx_head = 0
			r.tx_count = 0
		}
		sync.mutex_unlock(&r.tx_mu)

		if n_tx > 0 {
			pos := 0
			for pos < n_tx {
				cons, frame, st := exec_fixed_parser_feed(parser, local_tx[pos:n_tx])
				if cons <= 0 {
					break
				}
				pos += cons
				if st == .Protocol_Error {
					exec_fixed_parser_reset(parser)
					continue
				}
				if st == .Frame_Ready && (frame.session_id == 0 || frame.session_id == r.session_id) {
					#partial switch frame.msg_type {
					case .Stdout:
						if len(frame.payload) > 0 {
							write_all_fd(posix.STDOUT_FILENO, frame.payload)
							if r.has_tee_fd && r.tee_fd >= 0 {
								write_all_fd(r.tee_fd, frame.payload)
							}
							if r.ts_writer != nil {
								log_ts_writer_write(r.ts_writer, frame.payload)
							}
						}
					case .Stderr:
						if len(frame.payload) > 0 {
							write_all_fd(posix.STDERR_FILENO, frame.payload)
							if r.has_tee_fd && r.tee_fd >= 0 {
								write_all_fd(r.tee_fd, frame.payload)
							}
							if r.ts_writer != nil {
								log_ts_writer_write(r.ts_writer, frame.payload)
							}
						}
					case .Error:
						if len(frame.payload) > 0 {
							write_all_fd(posix.STDERR_FILENO, frame.payload)
							nl := [1]u8{'\n'}
							write_all_fd(posix.STDERR_FILENO, nl[:])
						}
					case .Exit:
						if code, ok := exec_decode_exit(frame.payload); ok {
							r.exit_code = int(code & 0xFF)
							r.has_exit_code = true
						}
						if r.sync_on_exit && r.uart1 != nil {
							sync.mutex_lock(r.uart_mu)
							_ = device.pl011_push_rx(r.uart1, 'Q')
							sync.mutex_unlock(r.uart_mu)
							sync.atomic_store(r.wake_requested, true)
							v := r.vcpu
							_ = hv.hv_vcpus_exit(&v, 1)
						} else {
							smp_request_shutdown(r.rt, max(u32), .System_Off, "")
						}
						return
					case .None, .Start, .Stdin, .Stdin_EOF, .Winch, .Signal, .Set_Time, .Docker_Open, .Docker_Data, .Docker_EOF, .Docker_Close, .Pids_Req, .Pids_Resp, .Snapshot_Create, .Snapshot_Result:
					}
				}
			}
		}

		// 2. Push any pending host->guest bytes into UART2 RX FIFO.
		rx_backpressure := false
		if r.rx_count > 0 {
			total_pushed := 0
			sync.mutex_lock(r.uart_mu)
			for r.rx_count > 0 {
				space := device.pl011_rx_space(r.uart2)
				if space <= 0 {
					break
				}
				contig := min(r.rx_count, len(r.rx_buf) - r.rx_head)
				take := min(contig, space)
				pushed := device.pl011_push_rx_slice(r.uart2, r.rx_buf[r.rx_head : r.rx_head + take])
				if pushed <= 0 {
					break
				}
				r.rx_head = (r.rx_head + pushed) & (len(r.rx_buf) - 1)
				r.rx_count -= pushed
				total_pushed += pushed
				if r.rx_count == 0 {
					r.rx_head = 0
				}
			}
			sync.mutex_unlock(r.uart_mu)
			if total_pushed > 0 {
				sync.atomic_store(r.wake_requested, true)
				v := r.vcpu
				_ = hv.hv_vcpus_exit(&v, 1)
			}
			if r.rx_count > 0 {
				rx_backpressure = true
			}
		}

		if sync.atomic_load(&r.stop) {
			break
		}

		// 3. Poll wake_pipe, sig_pipe, and stdin.
		pfds: [3]posix.pollfd
		nfds := 0
		wake_idx := nfds
		pfds[nfds] = posix.pollfd{fd = r.wake_pipe[0], events = {.IN}}
		nfds += 1

		sig_idx := -1
		if !sig_closed && r.sig_pipe[0] >= 0 {
			sig_idx = nfds
			pfds[nfds] = posix.pollfd{fd = r.sig_pipe[0], events = {.IN}}
			nfds += 1
		}

		stdin_idx := -1
		if !stdin_eof && (len(r.rx_buf) - r.rx_count) >= (EXEC_HEADER_SIZE + len(stdin_buf) + 64) {
			stdin_idx = nfds
			pfds[nfds] = posix.pollfd{fd = posix.STDIN_FILENO, events = {.IN}}
			nfds += 1
		}

		timeout_ms: c.int = 2 if rx_backpressure else -1
		pr := posix.poll(&pfds[0], posix.nfds_t(nfds), timeout_ms)
		if pr < 0 {
			continue
		}

		wrev := pfds[wake_idx].revents
		if .IN in wrev {
			for posix.read(r.wake_pipe[0], &drain_buf[0], len(drain_buf)) > 0 {}
		} else if (.HUP in wrev) || (.ERR in wrev) || (.NVAL in wrev) {
			break
		}

		if sig_idx >= 0 {
			sig_rev := pfds[sig_idx].revents
			if .IN in sig_rev {
				sb: [16]u8
				sn := posix.read(r.sig_pipe[0], &sb[0], len(sb))
				if sn > 0 {
					sig_pl: [4]u8
					endian.put_u32(sig_pl[:], .Little, u32(posix.Signal.SIGTERM))
					_ = exec_ring_push_frame(r.rx_buf, &r.rx_head, &r.rx_count, .Signal, sig_pl[:], r.session_id)
				} else if sn == 0 {
					sig_closed = true
				}
			} else if (.HUP in sig_rev) || (.ERR in sig_rev) || (.NVAL in sig_rev) {
				sig_closed = true
			}
		}

		if stdin_idx >= 0 {
			srev := pfds[stdin_idx].revents
			if (.IN in srev) || (.HUP in srev) || (.ERR in srev) || (.NVAL in srev) {
				n := posix.read(posix.STDIN_FILENO, &stdin_buf[0], len(stdin_buf))
				if n > 0 {
					_ = exec_ring_push_frame(r.rx_buf, &r.rx_head, &r.rx_count, .Stdin, stdin_buf[:n], r.session_id)
				} else if n == 0 {
					_ = exec_ring_push_frame(r.rx_buf, &r.rx_head, &r.rx_count, .Stdin_EOF, nil, r.session_id)
					stdin_eof = true
				} else {
					err := posix.errno()
					if (.NVAL in srev) || (err != .EINTR && err != .EAGAIN && err != .EWOULDBLOCK) {
						_ = exec_ring_push_frame(r.rx_buf, &r.rx_head, &r.rx_count, .Stdin_EOF, nil, r.session_id)
						stdin_eof = true
					}
				}
			}
		}
	}
}

@(private)
push_set_time_to_uart2 :: proc(
	uart2: ^device.PL011,
	uart_mu: ^sync.Mutex,
	wall_sec: i64 = -1,
	wall_nsec: i64 = 0,
) -> bool {
	if uart2 == nil {
		return false
	}
	sec, nsec := wall_sec, wall_nsec
	if sec < 0 {
		sec, nsec = host_wall_clock_utc()
	}
	if nsec < 0 || nsec >= 1_000_000_000 {
		nsec = 0
	}
	if sec <= 0 {
		return false
	}
	frame: [EXEC_SET_TIME_FRAME_SIZE]u8
	exec_encode_set_time_frame_fixed(&frame, sec, nsec, 0)

	if uart_mu != nil {
		sync.mutex_lock(uart_mu)
	}
	defer if uart_mu != nil {
		sync.mutex_unlock(uart_mu)
	}
	if device.pl011_rx_space(uart2) < len(frame) {
		return false
	}
	return device.pl011_push_rx_slice(uart2, frame[:]) == len(frame)
}

@(private)
direct_exec_runner_start :: proc(
	r: ^Direct_Exec_Runner,
	rt: ^VM_Runtime,
	uart1: ^device.PL011,
	uart2: ^device.PL011,
	uart_mu: ^sync.Mutex,
	vcpu: hv.VCPU,
	wake_requested: ^bool,
	req: Exec_Start_Request,
	disable_stdin: bool,
	sync_on_exit: bool,
	has_tee_fd: bool,
	tee_fd: posix.FD,
	ts_writer: ^Log_Timestamp_Writer = nil,
) -> bool {
	r^ = Direct_Exec_Runner{
		rt             = rt,
		uart1          = uart1,
		uart2          = uart2,
		uart_mu        = uart_mu,
		vcpu           = vcpu,
		wake_requested = wake_requested,
		wake_pipe      = {-1, -1},
		sig_pipe       = {-1, -1},
		session_id     = 1,
		ts_writer      = ts_writer,
		use_tty        = req.use_tty,
		stdin_open     = req.stdin_open,
		disable_stdin  = disable_stdin,
		sync_on_exit   = sync_on_exit,
		has_tee_fd     = has_tee_fd,
		tee_fd         = tee_fd,
	}

	if posix.pipe(&r.wake_pipe) != .OK {
		return false
	}
	set_fd_nonblock(r.wake_pipe[0])
	set_fd_nonblock(r.wake_pipe[1])

	if posix.pipe(&r.sig_pipe) == .OK {
		sync.atomic_store(&g_graceful_sig_fd, r.sig_pipe[1])
		sync.atomic_store(&g_graceful_sig_armed, true)
		sync.atomic_store(&g_graceful_sigint_armed, !req.use_tty)
		sync.atomic_store(&g_vm_sig_active, true)
		sync_signal_handlers()
	}

	r.tx_ring = make([]u8, DIRECT_EXEC_TX_RING_CAP)
	r.rx_buf = make([]u8, DIRECT_EXEC_RX_RING_CAP)

	// Encode EXEC_MSG_START payload and create pump thread BEFORE sampling host UTC so the
	// pre-loaded EXEC_MSG_SET_TIME frame has near-zero staleness when the vCPU resumes.
	start_pl := make([dynamic]u8, 0, 512)
	defer delete(start_pl)
	if !exec_encode_start_payload(&start_pl, req) {
		direct_exec_runner_stop(r)
		return false
	}

	r.th = thread.create(direct_exec_pump_proc)
	if r.th == nil {
		direct_exec_runner_stop(r)
		return false
	}
	r.th.data = r

	// Queue EXEC_MSG_SET_TIME immediately before EXEC_MSG_START right before pre-loading UART2.
	if sec, nsec := host_wall_clock_utc(); sec > 0 {
		time_pl: [EXEC_SET_TIME_PAYLOAD_SIZE]u8
		endian.put_u64(time_pl[0:8], .Little, u64(sec))
		endian.put_u64(time_pl[8:16], .Little, u64(nsec))
		_ = exec_ring_push_frame(r.rx_buf, &r.rx_head, &r.rx_count, .Set_Time, time_pl[:], 0)
	}
	if !exec_ring_push_frame(r.rx_buf, &r.rx_head, &r.rx_count, .Start, start_pl[:], r.session_id) {
		thread.destroy(r.th)
		r.th = nil
		direct_exec_runner_stop(r)
		return false
	}

	sync.mutex_lock(r.uart_mu)
	for r.rx_count > 0 {
		space := device.pl011_rx_space(r.uart2)
		if space <= 0 {
			break
		}
		contig := min(r.rx_count, len(r.rx_buf) - r.rx_head)
		take := min(contig, space)
		pushed := device.pl011_push_rx_slice(r.uart2, r.rx_buf[r.rx_head : r.rx_head + take])
		if pushed <= 0 {
			break
		}
		r.rx_head = (r.rx_head + pushed) & (len(r.rx_buf) - 1)
		r.rx_count -= pushed
		if r.rx_count == 0 {
			r.rx_head = 0
		}
	}
	sync.mutex_unlock(r.uart_mu)

	r.started = true
	thread.start(r.th)
	return true
}

@(private)
direct_exec_runner_stop :: proc(r: ^Direct_Exec_Runner) {
	sync.atomic_store(&g_graceful_sig_armed, false)
	sync.atomic_store(&g_graceful_sigint_armed, false)
	sync.atomic_store(&g_vm_sig_active, false)
	sync.atomic_store(&g_graceful_sig_fd, -1)
	sync_signal_handlers()

	if r.started {
		sync.atomic_store(&r.stop, true)
		if r.wake_pipe[1] >= 0 {
			b: u8 = 'S'
			_ = posix.write(r.wake_pipe[1], &b, 1)
		}
		if r.th != nil {
			thread.join(r.th)
			thread.destroy(r.th)
			r.th = nil
		}
		r.started = false
	}
	if r.sig_pipe[0] >= 0 do posix.close(r.sig_pipe[0])
	if r.sig_pipe[1] >= 0 do posix.close(r.sig_pipe[1])
	r.sig_pipe = {-1, -1}
	if r.wake_pipe[0] >= 0 do posix.close(r.wake_pipe[0])
	if r.wake_pipe[1] >= 0 do posix.close(r.wake_pipe[1])
	r.wake_pipe = {-1, -1}
	if r.tx_ring != nil {
		delete(r.tx_ring)
		r.tx_ring = nil
	}
	if r.rx_buf != nil {
		delete(r.rx_buf)
		r.rx_buf = nil
	}
}

// =============================================================================
// Fast Warm Restore from Saved Snapshot (MAP_PRIVATE CoW RAM + APFS CoW Rootfs)
// =============================================================================

Restore_Config :: struct {
	snapshots_dir:       string,
	snapshot_name:       string,
	rootfs_path:         string, // Fresh ephemeral APFS clonefile CoW copy of snapshot's rootfs.img
	read_only:           bool,
	port_forwards:       []Port_Forward,
	net_config:          net.Stack_Config,
	extra_hosts:         []Extra_Host,
	console_log_path:    string,
	console_ts_log_path: string,
	no_tty:              bool,
	verbose_boot:        bool,
	disable_stdin:       bool,
	exec_sock_path:      string,
	stats_path:          string,
	on_ports_bound:      Ports_Bound_Fn,
	on_ports_bound_data: rawptr,

	// When run_exec_cmd is true, immediately execute command via UART2 in the restored guest.
	run_exec_cmd:        bool,
	sync_on_exit:        bool, // Flush guest ext2/ext4 via 'Q' before exit (non---rm containers)
	command:             []string,
	envs:                []string,
	workdir:             string,
	user_spec:           string,
	uid:                 u32,
	has_uid:             bool,
	gid:                 u32,
	has_gid:             bool,
}

restore_from_snapshot :: proc(cfg: Restore_Config) -> (res: Boot_Result) {
	t_total_start := time.tick_now()

	// =========================================================================
	// Phase 1: Load & Verify meta.snap + MAP_PRIVATE CoW mmap of sparse mem.raw
	// =========================================================================
	t_load_start := time.tick_now()

	meta := new(snapshot.Snapshot_Meta)
	defer {
		snapshot.snapshot_meta_destroy(meta)
		free(meta)
	}
	mapped_mem: snapshot.Mapped_Memory
	lerr := snapshot.load_snapshot(cfg.snapshots_dir, cfg.snapshot_name, meta, &mapped_mem)
	if lerr != .None {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("failed to load snapshot '%s': %v", cfg.snapshot_name, lerr)
		return
	}
	defer snapshot.unmap_snapshot_memory(&mapped_mem)

	vcpu_count := meta.header.vcpu_count
	ram_size := meta.header.ram_size
	dm := &meta.device_meta
	if vcpu_count == 0 || vcpu_count > MAX_VCPUS {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("snapshot '%s' has unsupported vCPU count %d", cfg.snapshot_name, vcpu_count)
		return
	}
	if meta.vcpus[0].online == 0 {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("snapshot '%s' has offline primary vCPU 0", cfg.snapshot_name)
		return
	}
	for i in u32(0) ..< vcpu_count {
		if meta.vcpus[i].vcpu_idx != i {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("snapshot '%s' has mismatched vCPU index at slot %d", cfg.snapshot_name, i)
			return
		}
	}
	min_ram := u64(32 * 1024 * 1024)
	max_ram := MAX_GUEST_MEM_MIB * 1024 * 1024
	if ram_size < min_ram || ram_size > max_ram || (ram_size % PAGE_SIZE) != 0 || ram_size != mapped_mem.size || ram_size > max(u64) - RAM_BASE {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("snapshot '%s' has invalid RAM size %d", cfg.snapshot_name, ram_size)
		return
	}
	if dm.ram_base != RAM_BASE {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("snapshot '%s' has incompatible RAM base 0x%x", cfg.snapshot_name, dm.ram_base)
		return
	}
	if dm.dtb_gpa != 0 && (dm.dtb_gpa < RAM_BASE || dm.dtb_gpa >= RAM_BASE + ram_size) {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("snapshot '%s' has out-of-bounds DTB GPA 0x%x", cfg.snapshot_name, dm.dtb_gpa)
		return
	}

	res.timings.restore_load_mmap = time.tick_since(t_load_start)

	// =========================================================================
	// Phase 2: Create VM, Map CoW RAM, Create GICv3, Create All vCPUs
	// =========================================================================
	t_hv_start := time.tick_now()

	vm_cfg := hv.hv_vm_config_create()
	defer if vm_cfg != nil { hv.os_release(rawptr(vm_cfg)) }

	if r := hv.hv_vm_create(vm_cfg); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_vm_create failed: %s (0x%x) — is binary codesigned with com.apple.security.hypervisor?", hv.return_string(r), u32(r))
		return
	}
	defer hv.hv_vm_destroy()

	if r := hv.hv_vm_map(mapped_mem.ptr, hv.IPA(RAM_BASE), c.size_t(ram_size), hv.MEMORY_RWX); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_vm_map (CoW snapshot RAM) failed: %s", hv.return_string(r))
		return
	}
	defer hv.hv_vm_unmap(hv.IPA(RAM_BASE), c.size_t(ram_size))

	dist_size, dist_align, rdist_reg_size, rdist_size, rdist_align: c.size_t
	spi_base, spi_count: u32
	if r := hv.hv_gic_get_distributor_size(&dist_size); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_get_distributor_size failed: %s", hv.return_string(r))
		return
	}
	_ = hv.hv_gic_get_distributor_base_alignment(&dist_align)
	_ = hv.hv_gic_get_redistributor_region_size(&rdist_reg_size)
	_ = hv.hv_gic_get_redistributor_size(&rdist_size)
	_ = hv.hv_gic_get_redistributor_base_alignment(&rdist_align)
	_ = hv.hv_gic_get_spi_interrupt_range(&spi_base, &spi_count)

	gic_dist_base := dm.gic_dist_base if dm.gic_dist_base != 0 else loader.align_up(GIC_DIST_BASE, u64(max(dist_align, 1)))
	gic_rdist_base := dm.gic_rdist_base if dm.gic_rdist_base != 0 else loader.align_up(GIC_RDIST_BASE, u64(max(rdist_align, 1)))

	dist_a := u64(max(dist_align, 1))
	rdist_a := u64(max(rdist_align, 1))
	dist_sz := u64(dist_size)
	rdist_sz := u64(rdist_reg_size)
	gic_valid := (gic_dist_base % dist_a == 0) &&
		(gic_rdist_base % rdist_a == 0) &&
		(dist_sz <= RAM_BASE) && (gic_dist_base <= RAM_BASE - dist_sz) &&
		(rdist_sz <= RAM_BASE) && (gic_rdist_base <= RAM_BASE - rdist_sz)
	if gic_valid {
		dist_end := gic_dist_base + dist_sz
		rdist_end := gic_rdist_base + rdist_sz
		if gic_dist_base < rdist_end && gic_rdist_base < dist_end {
			gic_valid = false
		}
	}
	if !gic_valid {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("snapshot '%s' has invalid GIC base addresses (dist=0x%x rdist=0x%x)", cfg.snapshot_name, gic_dist_base, gic_rdist_base)
		return
	}

	gic_cfg := hv.hv_gic_config_create()
	if gic_cfg == nil {
		res.stop_reason = .Error
		res.err_msg = "hv_gic_config_create returned nil"
		return
	}
	defer hv.os_release(rawptr(gic_cfg))

	if r := hv.hv_gic_config_set_distributor_base(gic_cfg, hv.IPA(gic_dist_base)); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_config_set_distributor_base failed: %s", hv.return_string(r))
		return
	}
	if r := hv.hv_gic_config_set_redistributor_base(gic_cfg, hv.IPA(gic_rdist_base)); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_config_set_redistributor_base failed: %s", hv.return_string(r))
		return
	}
	if r := hv.hv_gic_create(gic_cfg); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_create failed: %s", hv.return_string(r))
		return
	}

	vcpu_cfg := hv.hv_vcpu_config_create()
	defer if vcpu_cfg != nil { hv.os_release(rawptr(vcpu_cfg)) }

	vcpu: hv.VCPU
	exit_info: ^hv.VCPU_Exit
	if r := hv.hv_vcpu_create(&vcpu, &exit_info, vcpu_cfg); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_vcpu_create failed: %s", hv.return_string(r))
		return
	}
	defer hv.hv_vcpu_destroy(vcpu)

	mpidr0, mpidr0_aff, rdist0, mr0 := smp_configure_mpidr(vcpu, 0)
	if mr0 != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("vCPU 0 MPIDR_EL1/GIC setup failed: %s", hv.return_string(mr0))
		return
	}

	// Compute continuous zero-jump virtual timer offset delta.
	vtimer_delta: u64 = 0
	now_cnt := snapshot.host_timer_counter()
	if dm.host_cnt_capture > 0 && now_cnt >= dm.host_cnt_capture {
		vtimer_delta = now_cnt - dm.host_cnt_capture
	}

	rt := new(VM_Runtime)
	defer free(rt)
	smp_init(&rt.smp, vcpu_count)
	rt.multi_vcpu = vcpu_count > 1
	rt.run_mode = (dm.flags & snapshot.SNAP_FLAG_RUN_MODE) != 0
	rt.smp.vtimer_offset = meta.vcpus[0].vtimer_offset + vtimer_delta

	rt.smp.vcpus[0].vcpu = vcpu
	rt.smp.vcpus[0].exit_info = exit_info
	rt.smp.vcpus[0].has_handle = true
	rt.smp.vcpus[0].init_ok = true
	rt.smp.vcpus[0].mpidr_el1 = mpidr0
	rt.smp.vcpus[0].mpidr_aff = mpidr0_aff
	rt.smp.vcpus[0].rdist_base = rdist0
	rt.smp.vcpus[0].rt = rt

	defer smp_shutdown_and_join(rt)
	if vcpu_count > 1 && !smp_spawn_secondaries_for_restore(rt, meta, vtimer_delta) {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("%s", string(rt.smp.err_buf[:rt.smp.err_len])) if rt.smp.err_len > 0 else "failed to initialize secondary vCPUs for restore"
		return
	}

	// Restore GICv3 state after all vCPUs exist and before any vCPU runs.
	if gerr := snapshot.restore_gic_state(meta.gic_state); gerr != .None {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_set_state failed: %v", gerr)
		return
	}

	res.timings.restore_hv_gic = time.tick_since(t_hv_start)

	// =========================================================================
	// Phase 3: Restore vCPU Architectural State & Re-Attach Virtual Devices
	// =========================================================================
	t_dev_start := time.tick_now()

	if verr := snapshot.restore_vcpu_state(vcpu, &meta.vcpus[0], vtimer_delta); verr != .None {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("vCPU 0 restore_vcpu_state failed: %v", verr)
		return
	}
	if vcpu_count > 1 && !smp_restore_secondaries_regs(rt) {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("%s", string(rt.smp.err_buf[:rt.smp.err_len])) if rt.smp.err_len > 0 else "failed to restore secondary vCPU state"
		return
	}

	uart_intid := spi_base + UART0_SPI_IRQ
	uart1_intid := spi_base + UART1_SPI_IRQ
	uart2_intid := spi_base + UART2_SPI_IRQ
	blk_intid := spi_base + VIRTIO_SPI_BASE
	net_intid := spi_base + VIRTIO_NET_SPI_IRQ
	balloon_intid := spi_base + VIRTIO_BALLOON_SPI_IRQ

	has_blk := (dm.flags & snapshot.SNAP_FLAG_HAS_BLK) != 0
	has_net := (dm.flags & snapshot.SNAP_FLAG_HAS_NET) != 0
	has_balloon := (dm.flags & snapshot.SNAP_FLAG_HAS_BALLOON) != 0
	has_uart2 := (dm.flags & snapshot.SNAP_FLAG_HAS_EXEC) != 0 || dm.uarts[2].present != 0
	snap_blk_ro := (dm.flags & snapshot.SNAP_FLAG_BLK_RO) != 0 || (dm.flags & snapshot.SNAP_FLAG_BLK_OVERLAY) != 0
	blk_ro := cfg.read_only || snap_blk_ro

	if cfg.run_exec_cmd && !has_uart2 {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("snapshot '%s' does not have UART2 exec channel enabled", cfg.snapshot_name)
		return
	}

	blk_dev: virtio.Blk_Device
	blk_irq_ctx := UART_IRQ_Ctx{intid = blk_intid}
	if has_blk {
		if len(cfg.rootfs_path) == 0 {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("snapshot '%s' requires a rootfs block image", cfg.snapshot_name)
			return
		}
		if !virtio.blk_open(&blk_dev, cfg.rootfs_path, blk_ro, uart_on_irq, &blk_irq_ctx) {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("failed to open restored rootfs '%s'", cfg.rootfs_path)
			return
		}
		if dm.blk_image_size > 0 && blk_dev.image_size != dm.blk_image_size {
			virtio.blk_destroy(&blk_dev)
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("restored rootfs size (%d) does not match snapshot (%d)", blk_dev.image_size, dm.blk_image_size)
			return
		}
		if !restore_virtio_mmio_snapshot(&blk_dev.transport, &dm.virtio_blk) {
			virtio.blk_destroy(&blk_dev)
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("snapshot '%s' has invalid virtio-blk MMIO state", cfg.snapshot_name)
			return
		}
	}
	defer if has_blk { virtio.blk_destroy(&blk_dev) }

	net_stack: ^net.Stack = nil
	net_dev: virtio.Net_Device
	net_irq_ctx := UART_IRQ_Ctx{intid = net_intid}
	defer if net_stack != nil {
		net.stack_destroy(net_stack)
		free(net_stack)
	}
	if has_net {
		net_stack = new(net.Stack)
		net.stack_init(net_stack, cfg.net_config)
		for eh in cfg.extra_hosts {
			if len(eh.hostname) > 0 {
				_ = net.stack_add_extra_host(net_stack, eh.hostname, eh.ip)
			}
		}
		for pf, i in cfg.port_forwards {
			bind_ip := port_forward_bind_ip(pf)
			actual_port, pf_ok := net.stack_add_port_forward(net_stack, pf.host_port, pf.guest_port, bind_ip, pf.proto)
			if !pf_ok {
				proto_s := "udp" if pf.proto == .UDP else "tcp"
				res.stop_reason = .Error
				res.err_msg = fmt.tprintf(
					"failed to bind host %d.%d.%d.%d:%d/%s -> guest %d (address in use or permission denied)",
					bind_ip[0], bind_ip[1], bind_ip[2], bind_ip[3], pf.host_port, proto_s, pf.guest_port,
				)
				return
			}
			cfg.port_forwards[i].bind_ip = bind_ip
			cfg.port_forwards[i].has_bind_ip = true
			cfg.port_forwards[i].host_port = actual_port
		}
		mac := dm.net_mac if dm.net_mac != {} else net.DEFAULT_GUEST_MAC
		mtu := dm.net_mtu if dm.net_mtu >= 68 else virtio.NET_DEFAULT_MTU
		virtio.net_init(&net_dev, net_stack, mac, mtu, uart_on_irq, &net_irq_ctx)
		if !restore_virtio_mmio_snapshot(&net_dev.transport, &dm.virtio_net) {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("snapshot '%s' has invalid virtio-net MMIO state", cfg.snapshot_name)
			return
		}
	}

	balloon_dev: virtio.Balloon_Device
	balloon_irq_ctx := UART_IRQ_Ctx{intid = balloon_intid}
	balloon_reclaim_ctx := Balloon_HV_Reclaim_Ctx{ram_ptr = mapped_mem.ptr, ram_base = RAM_BASE, ram_size = ram_size}
	if has_balloon {
		virtio.balloon_init(&balloon_dev, ram_size, uart_on_irq, &balloon_irq_ctx)
		balloon_dev.reclaim_fn = vmm_balloon_hv_reclaim
		balloon_dev.reclaim_ctx = &balloon_reclaim_ctx
		if !restore_virtio_mmio_snapshot(&balloon_dev.transport, &dm.virtio_balloon) {
			virtio.balloon_destroy(&balloon_dev)
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("snapshot '%s' has invalid virtio-balloon MMIO state", cfg.snapshot_name)
			return
		}
		max_bpages := u32(min(ram_size >> virtio.BALLOON_GUEST_PAGE_SHIFT, u64(max(u32))))
		clamped_target := min(dm.balloon_target_pages, max_bpages)
		clamped_actual := min(dm.balloon_actual_pages, max_bpages)
		virtio.balloon_restore_state(
			&balloon_dev,
			clamped_target,
			clamped_actual,
			dm.balloon_has_stats_buf != 0,
			dm.balloon_stats_head_idx,
		)
	}
	defer if has_balloon { virtio.balloon_destroy(&balloon_dev) }

	mmio_bus: device.MMIO_Bus
	setup_mmio_bus(&mmio_bus, rt.run_mode, has_blk, has_net, 0, has_uart2, has_balloon)

	tee_fd := posix.FD(-1)
	has_tee_fd := false
	if len(cfg.console_log_path) > 0 {
		if slash := strings.last_index_byte(cfg.console_log_path, '/'); slash > 0 {
			_ = ensure_dir_all(cfg.console_log_path[:slash])
		}
		cpath := strings.clone_to_cstring(cfg.console_log_path)
		fd := posix.open(cpath, {.WRONLY, .CREAT, .APPEND, .CLOEXEC}, {.IRUSR, .IWUSR})
		delete(cpath)
		if fd >= 0 {
			tee_fd = fd
			has_tee_fd = true
		}
	}
	defer if has_tee_fd && tee_fd >= 0 {
		posix.close(tee_fd)
	}

	ts_writer: Log_Timestamp_Writer
	eff_ts_path := cfg.console_ts_log_path
	owns_ts_path := false
	if len(eff_ts_path) == 0 && len(cfg.console_log_path) > 0 {
		eff_ts_path = fmt.aprintf("%s.ts", cfg.console_log_path)
		owns_ts_path = true
	}
	if len(eff_ts_path) > 0 {
		if slash := strings.last_index_byte(eff_ts_path, '/'); slash > 0 {
			_ = ensure_dir_all(eff_ts_path[:slash])
		}
		_ = log_ts_writer_open(&ts_writer, eff_ts_path)
	}
	if owns_ts_path do delete(eff_ts_path)
	defer log_ts_writer_close(&ts_writer)

	use_tty := !cfg.no_tty && !cfg.disable_stdin && is_stdin_tty()
	term_rows, term_cols := 24, 80
	if use_tty {
		term_rows, term_cols = get_terminal_size()
	}

	serial_tracker := Serial_Tracker{
		quiet           = cfg.run_exec_cmd, // In exec-command mode, app I/O streams over UART2
		flush_immediate = rt.run_mode,
		has_tee_fd      = has_tee_fd && !cfg.run_exec_cmd,
		tee_fd          = tee_fd,
		ts_writer       = (&ts_writer if ts_writer.active else nil) if !cfg.run_exec_cmd else nil,
	}
	guest_ready := true
	ctrl_tracker := Ctrl_Tracker{
		verbose_boot = cfg.verbose_boot,
		guest_ready  = &guest_ready,
	}

	uart_irq_ctxs := [3]UART_IRQ_Ctx{
		{intid = uart_intid},
		{intid = uart1_intid},
		{intid = uart2_intid},
	}
	uarts: [3]device.PL011
	exec_bridge: Exec_Bridge
	direct_exec: Direct_Exec_Runner

	ctrl_tracker.uart = &uarts[1]
	device.pl011_init(&uarts[0], serial_on_tx, &serial_tracker, uart_on_irq, &uart_irq_ctxs[0])
	device.pl011_init(&uarts[1], ctrl_on_tx, &ctrl_tracker, uart_on_irq, &uart_irq_ctxs[1])
	if cfg.run_exec_cmd {
		device.pl011_init(&uarts[2], direct_exec_uart_on_tx, &direct_exec, uart_on_irq, &uart_irq_ctxs[2])
	} else {
		device.pl011_init(&uarts[2], exec_uart_on_tx, &exec_bridge, uart_on_irq, &uart_irq_ctxs[2])
	}
	restore_pl011_snapshot(&uarts[0], &dm.uarts[0])
	restore_pl011_snapshot(&uarts[1], &dm.uarts[1])
	restore_pl011_snapshot(&uarts[2], &dm.uarts[2])

	guest_ctrl: device.Guest_Control
	device.guest_ctrl_init(&guest_ctrl)
	guest_ctrl.exit_code = dm.guest_ctrl_exit
	guest_ctrl.has_exit_code = dm.guest_ctrl_has != 0

	// Synchronize any asserted device IRQ lines with restored GICv3 state.
	if uarts[0].irq_level { _ = hv.hv_gic_set_spi(uart_intid, true) }
	if rt.run_mode && uarts[1].irq_level { _ = hv.hv_gic_set_spi(uart1_intid, true) }
	if has_uart2 && uarts[2].irq_level { _ = hv.hv_gic_set_spi(uart2_intid, true) }
	if has_blk && blk_dev.transport.irq_level { _ = hv.hv_gic_set_spi(blk_intid, true) }
	if has_net && net_dev.transport.irq_level { _ = hv.hv_gic_set_spi(net_intid, true) }
	if has_balloon && balloon_dev.transport.irq_level { _ = hv.hv_gic_set_spi(balloon_intid, true) }

	guest_mem := virtio.Guest_Mem{
		ptr      = ([^]u8)(mapped_mem.ptr),
		gpa_base = RAM_BASE,
		size     = ram_size,
	}

	uart_mu: sync.Mutex
	net_mu: sync.Mutex
	balloon_mu: sync.Mutex
	wake_requested := false

	fs_devs: [MAX_BIND_MOUNTS]^virtio.FS_Device
	rt.mmio_bus = &mmio_bus
	rt.guest_mem = guest_mem
	rt.uarts = &uarts
	rt.uart_mu = &uart_mu
	rt.serial_tracker = &serial_tracker
	rt.ctrl_tracker = &ctrl_tracker
	rt.guest_ctrl = &guest_ctrl
	rt.has_blk = has_blk
	rt.blk_dev = &blk_dev
	rt.has_net = has_net
	rt.net_dev = &net_dev
	rt.net_mu = &net_mu
	rt.has_balloon = has_balloon
	rt.balloon_dev = &balloon_dev
	rt.balloon_mu = &balloon_mu
	rt.balloon_reclaim_ctx = &balloon_reclaim_ctx if has_balloon else nil
	rt.mount_count = 0
	rt.fs_devs = &fs_devs
	rt.wake_requested = &wake_requested
	rt.ram_slice = snapshot.mapped_memory_slice(&mapped_mem)
	rt.rootfs_path = cfg.rootfs_path
	rt.blk_read_only = blk_ro
	rt.blk_use_overlay = (dm.flags & snapshot.SNAP_FLAG_BLK_OVERLAY) != 0
	rt.gic_dist_base = gic_dist_base
	rt.gic_rdist_base = gic_rdist_base
	rt.dtb_gpa = dm.dtb_gpa
	rt.has_uart2 = has_uart2
	rt.snap_dir = cfg.snapshots_dir

	term_guard: Term_Guard
	if use_tty {
		_ = term_enter_raw(&term_guard)
	}
	defer term_restore(&term_guard)

	net_pump: Net_Pump
	if has_net {
		_ = net_pump_start(&net_pump, &net_dev, guest_mem, &net_mu, vcpu, &wake_requested)
		rt.net_pump = &net_pump
	}
	defer net_pump_stop(&net_pump)

	balloon_pump: Balloon_Pump
	if has_balloon {
		_ = balloon_pump_start(&balloon_pump, &balloon_dev, guest_mem, &balloon_mu, vcpu, &wake_requested)
	}
	defer balloon_pump_stop(&balloon_pump)

	stats_pub: Stats_Publisher
	if len(cfg.stats_path) > 0 {
		_ = stats_publisher_start(&stats_pub, cfg.stats_path, has_blk, &blk_dev, 0, nil, has_net, &net_dev)
	}
	defer stats_publisher_stop(&stats_pub)

	stdin_pump: Stdin_Pump
	if cfg.run_exec_cmd {
		if cfg.on_ports_bound != nil {
			cfg.on_ports_bound(cfg.on_ports_bound_data, cfg.port_forwards)
		}
		exec_req := Exec_Start_Request{
			use_tty    = use_tty,
			stdin_open = !cfg.disable_stdin,
			has_uid    = cfg.has_uid,
			has_gid    = cfg.has_gid,
			rows       = u16(term_rows),
			cols       = u16(term_cols),
			uid        = cfg.uid,
			gid        = cfg.gid,
			user_spec  = cfg.user_spec,
			workdir    = cfg.workdir,
			argv       = cfg.command,
			envs       = cfg.envs,
		}
		if !direct_exec_runner_start(
			&direct_exec,
			rt,
			&uarts[1],
			&uarts[2],
			&uart_mu,
			vcpu,
			&wake_requested,
			exec_req,
			cfg.disable_stdin,
			cfg.sync_on_exit,
			has_tee_fd,
			tee_fd,
			&ts_writer if ts_writer.active else nil,
		) {
			res.stop_reason = .Error
			res.err_msg = "failed to start snapshot command runner"
			return
		}
	} else {
		if rt.run_mode && !cfg.disable_stdin {
			_ = stdin_pump_start(&stdin_pump, &uarts[0], &uarts[1], &uart_mu, vcpu, &wake_requested, &guest_ready, use_tty)
		}
		if has_uart2 && len(cfg.exec_sock_path) > 0 {
			if exec_bridge_start(&exec_bridge, cfg.exec_sock_path, &uarts[2], &uart_mu, vcpu, &wake_requested, &guest_ready) {
				exec_bridge.on_snapshot_req = vmm_handle_snapshot_ipc
				exec_bridge.snapshot_ctx = rt
			}
		}
		if cfg.on_ports_bound != nil {
			cfg.on_ports_bound(cfg.on_ports_bound_data, cfg.port_forwards)
		}
	}
	defer direct_exec_runner_stop(&direct_exec)
	defer stdin_pump_stop(&stdin_pump)
	defer exec_bridge_stop(&exec_bridge)

	res.timings.restore_vcpu_dev = time.tick_since(t_dev_start)
	res.timings.vm_setup = time.tick_since(t_total_start)

	// =========================================================================
	// Phase 4: Resume vCPU Execution Directly (Zero Kernel Boot, Zero /init)
	// =========================================================================
	t_vcpu_start := time.tick_now()
	serial_tracker.vcpu_start = t_vcpu_start

	if !cfg.run_exec_cmd && has_uart2 {
		// Sample host UTC right before resuming the vCPU so restored live containers
		// align CLOCK_REALTIME within < 1 ms without any pre-resume setup staleness.
		_ = push_set_time_to_uart2(&uarts[2], &uart_mu)
	}

	if vcpu_count > 1 {
		smp_release_restored_secondaries(rt)
	}

	primary_stop := run_vcpu_loop(rt, &rt.smp.vcpus[0])
	smp_shutdown_and_join(rt)

	res.stop_reason = rt.smp.stop_reason if rt.smp.stop_reason != .None else primary_stop
	if rt.smp.err_len > 0 {
		res.err_msg = fmt.tprintf("%s", string(rt.smp.err_buf[:rt.smp.err_len]))
	}
	res.stats = smp_aggregate_stats(&rt.smp)

	sync.mutex_lock(&uart_mu)
	serial_flush(&serial_tracker)
	ctrl_flush(&ctrl_tracker)
	sync.mutex_unlock(&uart_mu)

	if has_blk {
		res.blk_stats = blk_dev.stats
	}
	if has_net {
		sync.mutex_lock(&net_mu)
		res.net_stats = net_dev.stats
		sync.mutex_unlock(&net_mu)
	}
	if has_balloon {
		sync.mutex_lock(&balloon_mu)
		res.balloon_stats = balloon_dev.stats
		sync.mutex_unlock(&balloon_mu)
	}

	if cfg.run_exec_cmd && direct_exec.has_exit_code {
		res.exit_code = direct_exec.exit_code
		res.has_exit_code = true
	} else if ctrl_tracker.has_exit_code {
		res.exit_code = ctrl_tracker.exit_code
		res.has_exit_code = true
	} else if guest_ctrl.has_exit_code {
		res.exit_code = int(guest_ctrl.exit_code)
		res.has_exit_code = true
	}

	t_exit := time.tick_now()
	res.stats.serial_bytes = serial_tracker.total_bytes
	res.timings.vcpu_to_exit = time.tick_diff(t_vcpu_start, t_exit)
	res.timings.total_wall = time.tick_diff(t_total_start, t_exit)
	return
}
