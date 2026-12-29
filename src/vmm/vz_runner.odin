package vmm

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "../cpio"
import "../loader"
import "../net"
import "../virtio"
import "../vz"

// Thin Apple Virtualization.framework + Rosetta 2 VMM runner for linux/amd64 containers.
// Keeps native linux/arm64 100% untouched on dokar's pure-Odin Hypervisor.framework VMM while
// reusing dokar's stripped kernel, patched /dokar.cfg initramfs, pure-Odin src/net/ stack,
// exec.sock / docker.sock bridge, APFS clonefile/OverlayFS disks, and VirtIO-FS bind mounts.

@(private)
g_vz_tmp_seq: u64

@(private)
VZ_NET_MAX_BATCH :: 64

@(private)
VZ_DRAIN_AFTER_STOP_MS :: 25

@(private)
VZ_EXIT_GRACE_MS :: 3000

@(private)
VZ_SIGTERM_GRACE_MS :: 5000

@(private)
set_fd_cloexec :: proc(fd: posix.FD) {
	if fd >= 0 {
		_ = posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	}
}

@(private)
close_fd_safe :: proc(fd: ^posix.FD) {
	if fd != nil && fd^ >= 0 {
		posix.close(fd^)
		fd^ = -1
	}
}

@(private)
vz_temp_dir :: proc() -> string {
	tmp := os.get_env("TMPDIR", context.temp_allocator)
	if len(tmp) == 0 {
		return "/tmp"
	}
	trimmed := strings.trim_right(tmp, "/")
	if len(trimmed) == 0 {
		return "/tmp"
	}
	return trimmed
}

// Creates a private mode-0600 temporary file using O_CREAT|O_EXCL|O_CLOEXEC.
@(private)
vz_create_private_temp_file :: proc(
	prefix: string,
	suffix: string,
	allocator := context.allocator,
) -> (path: string, fd: posix.FD, ok: bool) {
	dir := vz_temp_dir()
	pid := posix.getpid()
	for _ in 0 ..< 8 {
		seq := sync.atomic_add(&g_vz_tmp_seq, 1) + 1
		r1 := arc4random()
		r2 := arc4random()
		cand := fmt.aprintf("%s/%s-%d-%d-%08x%08x%s", dir, prefix, pid, seq, r1, r2, suffix, allocator = allocator)
		ccand := strings.clone_to_cstring(cand, context.temp_allocator)
		f := posix.open(ccand, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		delete(ccand, context.temp_allocator)
		if f >= 0 {
			return cand, f, true
		}
		err := posix.errno()
		delete(cand, allocator)
		if err != .EEXIST {
			break
		}
	}
	return "", -1, false
}

// Rewrites dokar's Hypervisor.framework kernel cmdline for Virtualization.framework's
// VirtIO console ports (hvc0 = app I/O, hvc1 = control channel, hvc2 = exec/docker.sock)
// and strips PL011 earlycon directives that do not exist under VZ.
vz_build_cmdline :: proc(cfg: Boot_Config, allocator := context.allocator) -> string {
	raw := strings.trim_space(cfg.cmdline)
	if len(raw) == 0 {
		if cfg.run_mode {
			if cfg.verbose_boot {
				return strings.clone("console=hvc1 rdinit=/init panic=-1 random.trust_bootloader=on", allocator)
			}
			return strings.clone("console=hvc1 rdinit=/init panic=-1 quiet loglevel=0 random.trust_bootloader=on", allocator)
		}
		return strings.clone("console=hvc0 rdinit=/init panic=-1 random.trust_bootloader=on", allocator)
	}

	b := strings.builder_make(allocator)
	has_console := false
	first := true
	for tok in strings.fields_iterator(&raw) {
		if strings.has_prefix(tok, "earlycon=pl011") {
			continue
		}
		out_tok := tok
		if tok == "console=ttyAMA0" || strings.has_prefix(tok, "console=ttyAMA0,") {
			out_tok = "console=hvc0"
			has_console = true
		} else if tok == "console=ttyAMA1" || strings.has_prefix(tok, "console=ttyAMA1,") {
			out_tok = "console=hvc1"
			has_console = true
		} else if tok == "console=ttyAMA2" || strings.has_prefix(tok, "console=ttyAMA2,") {
			out_tok = "console=hvc2"
			has_console = true
		} else if strings.has_prefix(tok, "console=") {
			has_console = true
		}
		if !first {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, out_tok)
		first = false
	}
	if !has_console {
		default_con := "console=hvc1" if cfg.run_mode else "console=hvc0"
		existing := strings.to_string(b)
		if len(existing) == 0 {
			strings.write_string(&b, default_con)
		} else {
			res := fmt.aprintf("%s %s", default_con, existing, allocator = allocator)
			strings.builder_destroy(&b)
			return res
		}
	}
	return strings.to_string(b)
}

// Writes the patched initramfs (base initrd + 4-byte padded /dokar.cfg CPIO trailer with
// CONSOLE=hvc and ROSETTA_TAG=dokar-rosetta) to a mode-0600 temp file for VZLinuxBootLoader.
@(private)
vz_prepare_patched_initrd :: proc(
	cfg: Boot_Config,
	is_tty: bool,
	rows, cols: int,
	allocator := context.allocator,
) -> (path: string, owned_temp: bool, orig_size: int, ok: bool, err_msg: string) {
	if len(cfg.initrd_path) == 0 {
		return "", false, 0, true, ""
	}
	initrd_bytes, i_err := os.read_entire_file(cfg.initrd_path, context.allocator)
	if i_err != nil {
		return "", false, 0, false, fmt.tprintf("failed to read initrd '%s': %v", cfg.initrd_path, i_err)
	}
	defer delete(initrd_bytes)

	if !cfg.run_mode {
		return strings.clone(cfg.initrd_path, allocator), false, len(initrd_bytes), true, ""
	}

	cfg_payload, cfg_ok := build_run_cfg_payload(cfg, is_tty, rows, cols, context.allocator)
	if !cfg_ok {
		return "", false, 0, false, "invalid run config payload (embedded NUL byte or exceeds 64 KiB limit)"
	}
	defer delete(cfg_payload)

	cfg_cpio := cpio.pack_single_file("dokar.cfg", cfg_payload, 0o600, context.allocator)
	defer delete(cfg_cpio)

	tmp_path, fd, f_ok := vz_create_private_temp_file("dokar-vz-initrd", ".cpio", allocator)
	if !f_ok {
		return "", false, 0, false, "failed to create private temporary initramfs file"
	}

	write_exact :: proc(fd: posix.FD, data: []u8) -> bool {
		off := 0
		for off < len(data) {
			rem := len(data) - off
			n := posix.write(fd, &data[off], c.size_t(rem))
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return false
			}
			if n == 0 {
				return false
			}
			off += int(n)
		}
		return true
	}

	pad_len := (4 - (len(initrd_bytes) & 3)) & 3
	zeros: [4]u8
	w_ok := write_exact(fd, initrd_bytes) &&
		(pad_len == 0 || write_exact(fd, zeros[:pad_len])) &&
		write_exact(fd, cfg_cpio)
	posix.close(fd)
	if !w_ok {
		_ = os.remove(tmp_path)
		delete(tmp_path, allocator)
		return "", false, 0, false, "failed to write patched initramfs file"
	}
	return tmp_path, true, len(initrd_bytes), true, ""
}

// Prepares the kernel file URL for VZLinuxBootLoader. Uncompressed ARM64 Image files are
// passed directly (zero copy); gzip/zboot images are decompressed into a mode-0600 temp file.
@(private)
vz_prepare_kernel_file :: proc(
	kernel_path: string,
	allocator := context.allocator,
) -> (path: string, owned_temp: bool, kernel_size: int, ok: bool, err_msg: string) {
	if len(kernel_path) == 0 {
		return "", false, 0, false, "kernel path is required"
	}
	raw_kernel, k_err := os.read_entire_file(kernel_path, context.allocator)
	if k_err != nil {
		return "", false, 0, false, fmt.tprintf("failed to read kernel '%s': %v", kernel_path, k_err)
	}
	defer delete(raw_kernel)

	kernel_img, _, kernel_owned, img_err := loader.prepare_kernel_image(raw_kernel, context.allocator)
	if img_err != .None {
		return "", false, 0, false, fmt.tprintf("invalid ARM64 kernel image '%s': %v", kernel_path, img_err)
	}
	defer if kernel_owned { delete(kernel_img) }

	if !kernel_owned {
		return strings.clone(kernel_path, allocator), false, len(kernel_img), true, ""
	}

	tmp_path, fd, f_ok := vz_create_private_temp_file("dokar-vz-kernel", ".img", allocator)
	if !f_ok {
		return "", false, 0, false, "failed to create temporary decompressed kernel file"
	}
	off := 0
	w_ok := true
	for off < len(kernel_img) {
		rem := len(kernel_img) - off
		n := posix.write(fd, &kernel_img[off], c.size_t(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			w_ok = false
			break
		}
		if n == 0 {
			w_ok = false
			break
		}
		off += int(n)
	}
	posix.close(fd)
	if !w_ok {
		_ = os.remove(tmp_path)
		delete(tmp_path, allocator)
		return "", false, 0, false, "failed to write decompressed kernel file"
	}
	return tmp_path, true, len(kernel_img), true, ""
}

// =============================================================================
// Single-File Bind Mount Staging (VZSingleDirectoryShare Compatibility)
// =============================================================================
// macOS Virtualization.framework's VZSharedDirectory accepts only directories, whereas
// dokar's guest /init expects single-file mounts (MOUNT=tag:mode,file:/guest) to expose
// the file at <share_root>/file. We stage a private mode-0700 directory containing a
// hardlink named `file` (zero copy, live shared inode on APFS) with automatic copy/sync-back
// fallback when host_path resides on a different filesystem (EXDEV).

VZ_Staged_File_Mount :: struct {
	stage_dir:  string,
	stage_file: string,
	host_file:  string,
	read_only:  bool,
	copied:     bool,
	active:     bool,
}

@(private)
vz_copy_file_bytes :: proc(src_path, dst_path: string, mode: posix.mode_t) -> bool {
	csrc := strings.clone_to_cstring(src_path, context.temp_allocator)
	cdst := strings.clone_to_cstring(dst_path, context.temp_allocator)
	defer {
		delete(csrc, context.temp_allocator)
		delete(cdst, context.temp_allocator)
	}
	sfd := posix.open(csrc, {.CLOEXEC})
	if sfd < 0 {
		return false
	}
	defer posix.close(sfd)

	dfd := posix.open(cdst, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, mode)
	if dfd < 0 {
		return false
	}
	defer posix.close(dfd)

	buf: [16384]u8
	for {
		n := posix.read(sfd, &buf[0], len(buf))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			break
		}
		off := 0
		for off < int(n) {
			w := posix.write(dfd, &buf[off], c.size_t(int(n) - off))
			if w < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return false
			}
			if w == 0 {
				return false
			}
			off += int(w)
		}
	}
	return true
}

@(private)
vz_stage_file_mount :: proc(
	host_file: string,
	read_only: bool,
	idx: int,
	force_copy := false,
	allocator := context.allocator,
) -> (staged: VZ_Staged_File_Mount, ok: bool) {
	chost := strings.clone_to_cstring(host_file, context.temp_allocator)
	defer delete(chost, context.temp_allocator)

	st: posix.stat_t
	if posix.stat(chost, &st) != .OK || posix.S_ISDIR(st.st_mode) {
		return {}, false
	}

	dir_base := vz_temp_dir()
	pid := posix.getpid()
	stage_dir: string
	created := false
	for _ in 0 ..< 8 {
		seq := sync.atomic_add(&g_vz_tmp_seq, 1) + 1
		r1 := arc4random()
		cand := fmt.aprintf("%s/dokar-vz-fm-%d-%d-%08x-%d", dir_base, pid, seq, r1, idx, allocator = allocator)
		ccand := strings.clone_to_cstring(cand, context.temp_allocator)
		rc := posix.mkdir(ccand, {.IRUSR, .IWUSR, .IXUSR})
		delete(ccand, context.temp_allocator)
		if rc == .OK {
			stage_dir = cand
			created = true
			break
		}
		err := posix.errno()
		delete(cand, allocator)
		if err != .EEXIST {
			break
		}
	}
	if !created {
		return {}, false
	}

	stage_file := fmt.aprintf("%s/file", stage_dir, allocator = allocator)
	cstage_file := strings.clone_to_cstring(stage_file, context.temp_allocator)
	defer delete(cstage_file, context.temp_allocator)

	copied := false
	linked := false
	if !force_copy {
		linked = posix.link(chost, cstage_file) == .OK
	}
	if !linked {
		file_mode := posix.mode_t(st.st_mode & {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
		if file_mode == {} {
			file_mode = {.IRUSR, .IWUSR}
		}
		if !vz_copy_file_bytes(host_file, stage_file, file_mode) {
			cdir := strings.clone_to_cstring(stage_dir, context.temp_allocator)
			_ = posix.unlinkat(posix.AT_FDCWD, cdir, {.REMOVEDIR})
			delete(cdir, context.temp_allocator)
			delete(stage_file, allocator)
			delete(stage_dir, allocator)
			return {}, false
		}
		copied = true
	}

	return VZ_Staged_File_Mount{
		stage_dir  = stage_dir,
		stage_file = stage_file,
		host_file  = strings.clone(host_file, allocator),
		read_only  = read_only,
		copied     = copied,
		active     = true,
	}, true
}

@(private)
vz_cleanup_file_mount :: proc(m: ^VZ_Staged_File_Mount, allocator := context.allocator) {
	if m == nil || !m.active {
		return
	}
	if m.copied && !m.read_only && len(m.stage_file) > 0 && len(m.host_file) > 0 {
		_ = vz_copy_file_bytes(m.stage_file, m.host_file, {.IRUSR, .IWUSR})
	}
	if len(m.stage_file) > 0 {
		_ = os.remove(m.stage_file)
		delete(m.stage_file, allocator)
		m.stage_file = ""
	}
	if len(m.stage_dir) > 0 {
		cdir := strings.clone_to_cstring(m.stage_dir, context.temp_allocator)
		_ = posix.unlinkat(posix.AT_FDCWD, cdir, {.REMOVEDIR})
		delete(cdir, context.temp_allocator)
		delete(m.stage_dir, allocator)
		m.stage_dir = ""
	}
	if len(m.host_file) > 0 {
		delete(m.host_file, allocator)
		m.host_file = ""
	}
	m.active = false
}

// =============================================================================
// Socketpair -> Pure-Odin src/net/ Stack Networking Pump
// =============================================================================

// Configures connected AF_UNIX SOCK_DGRAM send/receive buffers per Apple's
// VZFileHandleNetworkDeviceAttachment specification (SO_RCVBUF >= 4 * SO_SNDBUF).
vz_configure_dgram_sockbuf :: proc(fd: posix.FD) -> bool {
	if fd < 0 {
		return false
	}
	// Targets under macOS kern.ipc.maxsockbuf (8 MiB): 1 MiB send / 4 MiB recv first.
	candidates := [?][2]c.int{
		{1 * 1024 * 1024, 4 * 1024 * 1024},
		{512 * 1024, 2 * 1024 * 1024},
		{256 * 1024, 1 * 1024 * 1024},
		{64 * 1024, 256 * 1024},
	}
	for pair in candidates {
		snd := pair[0]
		rcv := pair[1]
		if posix.setsockopt(fd, posix.SOL_SOCKET, .RCVBUF, &rcv, size_of(rcv)) == .OK &&
			posix.setsockopt(fd, posix.SOL_SOCKET, .SNDBUF, &snd, size_of(snd)) == .OK {
			return true
		}
	}
	return false
}

// Executes one zero-allocation pump iteration between the VZ datagram socketpair
// and dokar's pure-Odin net.Stack. Exported for unit testing.
vz_net_bridge_step :: proc(
	stack: ^net.Stack,
	sock_fd: posix.FD,
	stats: ^virtio.Net_Stats = nil,
) -> (guest_tx_frames: int, guest_rx_frames: int, sock_would_block: bool) {
	if stack == nil || sock_fd < 0 {
		return 0, 0, false
	}

	frame_buf: [net.FRAME_BUF_SIZE]u8

	// 1. Drain guest TX raw Ethernet frames from VZ socketpair into net.Stack.
	net.stack_begin_tx_batch(stack)
	for _ in 0 ..< VZ_NET_MAX_BATCH {
		n := posix.recv(sock_fd, &frame_buf[0], len(frame_buf), {})
		if n > 0 {
			net.stack_push_tx_frame(stack, frame_buf[:int(n)])
			guest_tx_frames += 1
			if stats != nil {
				stats.tx_packets += 1
				stats.tx_bytes += u64(n)
			}
			continue
		}
		if n < 0 {
			err := posix.errno()
			if err == .EINTR {
				continue
			}
		}
		break
	}
	net.stack_end_tx_batch(stack)

	// 2. Poll host sockets (TCP/UDP/ICMP/DNS/port-forwards/peer-switch) non-blockingly.
	_ = net.stack_poll(stack, 0)

	// 3. Flush host->guest Ethernet frames from net.Stack back into VZ socketpair.
	for {
		frame, ok := net.stack_peek_rx_frame(stack)
		if !ok {
			break
		}
		if len(frame) == 0 {
			net.stack_consume_rx_frame(stack)
			continue
		}
		sent := posix.send(sock_fd, raw_data(frame), c.size_t(len(frame)), {})
		if sent > 0 {
			net.stack_consume_rx_frame(stack)
			guest_rx_frames += 1
			if stats != nil {
				stats.rx_packets += 1
				stats.rx_bytes += u64(len(frame))
			}
			continue
		}
		if sent < 0 {
			err := posix.errno()
			if err == .EINTR {
				continue
			}
			if err == .EAGAIN || err == .EWOULDBLOCK || err == .ENOBUFS {
				sock_would_block = true
				break
			}
		}
		// Unrecoverable socket error: drop frame to avoid infinite loop.
		net.stack_consume_rx_frame(stack)
		break
	}

	return guest_tx_frames, guest_rx_frames, sock_would_block
}

VZ_Net_Pump :: struct {
	stack:     ^net.Stack,
	sock_fd:   posix.FD,
	wake_pipe: [2]posix.FD,
	stop:      bool,
	started:   bool,
	stats:     virtio.Net_Stats,
	stats_mu:  sync.Mutex,
	th:        ^thread.Thread,
}

@(private)
vz_net_pump_proc :: proc(t: ^thread.Thread) {
	p := (^VZ_Net_Pump)(t.data)
	pfds: [net.MAX_POLL_FDS + 2]posix.pollfd
	drain: [64]u8

	for !sync.atomic_load(&p.stop) {
		local_stats: virtio.Net_Stats
		_, _, would_block := vz_net_bridge_step(p.stack, p.sock_fd, &local_stats)
		if local_stats.tx_packets > 0 || local_stats.rx_packets > 0 {
			sync.mutex_lock(&p.stats_mu)
			p.stats.tx_packets += local_stats.tx_packets
			p.stats.tx_bytes += local_stats.tx_bytes
			p.stats.rx_packets += local_stats.rx_packets
			p.stats.rx_bytes += local_stats.rx_bytes
			sync.mutex_unlock(&p.stats_mu)
		}

		if sync.atomic_load(&p.stop) {
			break
		}

		pfds[0] = posix.pollfd{fd = p.wake_pipe[0], events = {.IN}}
		sock_evs: posix.Poll_Event = {.IN}
		if would_block {
			sock_evs += {.OUT}
		}
		pfds[1] = posix.pollfd{fd = p.sock_fd, events = sock_evs}
		n := net.stack_collect_poll_fds(p.stack, pfds[2:])
		timeout_ms := c.int(net.stack_next_poll_timeout_ms(p.stack))

		pr := posix.poll(&pfds[0], posix.nfds_t(2 + n), timeout_ms)
		if pr < 0 {
			continue
		}

		wrev := pfds[0].revents
		if .IN in wrev {
			for posix.read(p.wake_pipe[0], &drain[0], len(drain)) > 0 {}
		} else if (.HUP in wrev) || (.ERR in wrev) || (.NVAL in wrev) {
			break
		}

		srev := pfds[1].revents
		if (.HUP in srev) || (.ERR in srev) || (.NVAL in srev) {
			if !(.IN in srev) {
				break
			}
		}
	}
}

@(private)
vz_net_pump_start :: proc(p: ^VZ_Net_Pump, stack: ^net.Stack, sock_fd: posix.FD) -> bool {
	p^ = VZ_Net_Pump{
		stack     = stack,
		sock_fd   = sock_fd,
		wake_pipe = {-1, -1},
	}
	if stack == nil || sock_fd < 0 {
		return false
	}
	if posix.pipe(&p.wake_pipe) != .OK {
		return false
	}
	set_fd_cloexec(p.wake_pipe[0])
	set_fd_cloexec(p.wake_pipe[1])
	set_fd_nonblock(p.wake_pipe[0])
	set_fd_nonblock(p.wake_pipe[1])

	p.th = thread.create(vz_net_pump_proc)
	if p.th == nil {
		close_fd_safe(&p.wake_pipe[0])
		close_fd_safe(&p.wake_pipe[1])
		return false
	}
	p.th.data = p
	p.started = true
	thread.start(p.th)
	return true
}

@(private)
vz_net_pump_stop :: proc(p: ^VZ_Net_Pump) {
	if !p.started {
		return
	}
	sync.atomic_store(&p.stop, true)
	b: u8 = 'S'
	_ = posix.write(p.wake_pipe[1], &b, 1)
	thread.join(p.th)
	thread.destroy(p.th)
	close_fd_safe(&p.wake_pipe[0])
	close_fd_safe(&p.wake_pipe[1])
	p.started = false
}

// =============================================================================
// VZ Control Channel (hvc1) & Stdin Pump (hvc0)
// =============================================================================

@(private)
VZ_Ctrl_Tracker :: struct {
	verbose_boot:  bool,
	exit_code:     int,
	has_exit_code: bool,
	guest_ready:   ^bool,
	ctrl_tx_fd:    posix.FD,
	ctrl_tx_mu:    ^sync.Mutex,
	clock_fn:      proc() -> (sec: i64, nsec: i64),
	line_buf:      [256]u8,
	line_len:      int,
	tx_buf:        [256]u8,
	tx_len:        int,
}

@(private)
vz_ctrl_flush :: proc(ct: ^VZ_Ctrl_Tracker) {
	if ct.tx_len > 0 {
		if ct.verbose_boot {
			os.write(os.stderr, ct.tx_buf[:ct.tx_len])
		}
		ct.tx_len = 0
	}
}

@(private)
vz_write_nonblock_all :: proc(fd: posix.FD, data: []u8, max_wait_ms := 200) {
	if fd < 0 || len(data) == 0 {
		return
	}
	off := 0
	start := time.tick_now()
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, &data[off], c.size_t(rem))
		if n > 0 {
			off += int(n)
			continue
		}
		if n < 0 {
			err := posix.errno()
			if err == .EINTR {
				continue
			}
			if err == .EAGAIN || err == .EWOULDBLOCK {
				elapsed_ms := int(time.duration_milliseconds(time.tick_since(start)))
				if elapsed_ms >= max_wait_ms {
					break
				}
				pfd := posix.pollfd{fd = fd, events = {.OUT}}
				_ = posix.poll(&pfd, 1, 10)
				continue
			}
		}
		break
	}
}

@(private)
vz_ctrl_send_bytes :: proc(fd: posix.FD, mu: ^sync.Mutex, data: []u8) {
	if fd < 0 || len(data) == 0 {
		return
	}
	if mu != nil {
		sync.mutex_lock(mu)
	}
	vz_write_nonblock_all(fd, data)
	if mu != nil {
		sync.mutex_unlock(mu)
	}
}

@(private)
vz_ctrl_on_tx :: proc(ct: ^VZ_Ctrl_Tracker, ch: u8) {
	if ch == '\n' || ch == '\r' {
		line := string(ct.line_buf[:ct.line_len])
		if line == "DOKAR_TIME_REQ" {
			clock_fn := ct.clock_fn if ct.clock_fn != nil else host_wall_clock_utc
			sec, nsec := clock_fn()
			if sec > 0 && nsec >= 0 && nsec < 1_000_000_000 {
				reply_buf: [64]u8
				reply := format_ctrl_time_reply(reply_buf[:], sec, nsec)
				if len(reply) > 0 {
					vz_ctrl_send_bytes(ct.ctrl_tx_fd, ct.ctrl_tx_mu, reply)
				}
			}
			ct.line_len = 0
			return
		}
		if line == "DOKAR_READY" {
			if ct.guest_ready != nil {
				sync.atomic_store(ct.guest_ready, true)
			}
			ct.line_len = 0
			return
		}
		if strings.has_prefix(line, "DOKAR_EXIT:") {
			if code, ok := strconv.parse_int(line[len("DOKAR_EXIT:"):]); ok {
				ct.exit_code = code & 0xFF
				ct.has_exit_code = true
			}
			ct.line_len = 0
			return
		}
		ct.line_len = 0
	} else if ct.line_len < len(ct.line_buf) {
		ct.line_buf[ct.line_len] = ch
		ct.line_len += 1
	}

	if ct.verbose_boot {
		ct.tx_buf[ct.tx_len] = ch
		ct.tx_len += 1
		if ch == '\n' || ct.tx_len >= len(ct.tx_buf) {
			vz_ctrl_flush(ct)
		}
	}
}

@(private)
VZ_Stdin_Pump :: struct {
	hvc0_tx_fd:  posix.FD,
	hvc1_tx_fd:  posix.FD,
	hvc1_tx_mu:  ^sync.Mutex,
	guest_ready: ^bool,
	stdin_fd:    posix.FD,
	stop_pipe:   [2]posix.FD,
	is_tty:      bool,
	th:          ^thread.Thread,
	started:     bool,
}

@(private)
vz_stdin_pump_proc :: proc(t: ^thread.Thread) {
	p := (^VZ_Stdin_Pump)(t.data)
	buf: [512]u8

	for !sync.atomic_load(p.guest_ready) {
		sp := posix.pollfd{fd = p.stop_pipe[0], events = {.IN}}
		if posix.poll(&sp, 1, 2) > 0 {
			return
		}
	}

	stdin_eof := p.stdin_fd < 0
	for {
		pfds: [2]posix.pollfd
		nfds := 0
		pfds[nfds] = posix.pollfd{fd = p.stop_pipe[0], events = {.IN}}
		nfds += 1

		stdin_idx := -1
		if !stdin_eof {
			stdin_idx = nfds
			pfds[nfds] = posix.pollfd{fd = p.stdin_fd, events = {.IN}}
			nfds += 1
		}

		r := posix.poll(&pfds[0], posix.nfds_t(nfds), -1)
		if r < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		stop_rev := pfds[0].revents
		if (.IN in stop_rev) || (.HUP in stop_rev) || (.ERR in stop_rev) || (.NVAL in stop_rev) {
			break
		}
		if stdin_idx >= 0 {
			srev := pfds[stdin_idx].revents
			if (.IN in srev) || (.HUP in srev) || (.ERR in srev) || (.NVAL in srev) {
				n := posix.read(p.stdin_fd, &buf[0], len(buf))
				if n > 0 {
					vz_write_nonblock_all(p.hvc0_tx_fd, buf[:int(n)], 500)
				} else if n == 0 {
					if !p.is_tty && p.hvc1_tx_fd >= 0 {
						eof_byte := [1]u8{'E'}
						vz_ctrl_send_bytes(p.hvc1_tx_fd, p.hvc1_tx_mu, eof_byte[:])
					}
					stdin_eof = true
				} else {
					err := posix.errno()
					if !(.NVAL in srev) && (err == .EINTR || err == .EAGAIN || err == .EWOULDBLOCK) {
						continue
					}
					if !p.is_tty && p.hvc1_tx_fd >= 0 {
						eof_byte := [1]u8{'E'}
						vz_ctrl_send_bytes(p.hvc1_tx_fd, p.hvc1_tx_mu, eof_byte[:])
					}
					stdin_eof = true
				}
			}
		}
	}
}

@(private)
vz_stdin_pump_start :: proc(
	p: ^VZ_Stdin_Pump,
	hvc0_tx_fd: posix.FD,
	hvc1_tx_fd: posix.FD,
	hvc1_tx_mu: ^sync.Mutex,
	guest_ready: ^bool,
	is_tty: bool,
	stdin_fd: posix.FD = posix.STDIN_FILENO,
) -> bool {
	p^ = VZ_Stdin_Pump{
		hvc0_tx_fd  = hvc0_tx_fd,
		hvc1_tx_fd  = hvc1_tx_fd,
		hvc1_tx_mu  = hvc1_tx_mu,
		guest_ready = guest_ready,
		stdin_fd    = stdin_fd,
		stop_pipe   = {-1, -1},
		is_tty      = is_tty,
	}
	if posix.pipe(&p.stop_pipe) != .OK {
		return false
	}
	set_fd_cloexec(p.stop_pipe[0])
	set_fd_cloexec(p.stop_pipe[1])

	p.th = thread.create(vz_stdin_pump_proc)
	if p.th == nil {
		close_fd_safe(&p.stop_pipe[0])
		close_fd_safe(&p.stop_pipe[1])
		return false
	}
	p.th.data = p
	p.started = true
	thread.start(p.th)
	return true
}

@(private)
vz_stdin_pump_stop :: proc(p: ^VZ_Stdin_Pump) {
	if !p.started {
		return
	}
	b: u8 = 'S'
	_ = posix.write(p.stop_pipe[1], &b, 1)
	thread.join(p.th)
	thread.destroy(p.th)
	close_fd_safe(&p.stop_pipe[0])
	close_fd_safe(&p.stop_pipe[1])
	p.started = false
}

// =============================================================================
// Virtualization.framework + Rosetta 2 Boot & Run Entry Point
// =============================================================================

vz_boot_and_run :: proc(cfg: Boot_Config) -> (res: Boot_Result) {
	t_total_start := time.tick_now()
	t_setup_start := time.tick_now()

	// 1. Verify Apple Rosetta 2 & Virtualization.framework availability.
	avail := vz.rosetta_availability()
	if avail != .Installed {
		res.stop_reason = .Error
		res.err_msg = vz.rosetta_error_message(avail)
		return
	}
	if !vz.is_supported() {
		res.stop_reason = .Error
		res.err_msg = "macOS Virtualization.framework is not supported on this host"
		return
	}

	lim := vz.limits()
	mem_mib := cfg.mem_mib
	if mem_mib < 32 || mem_mib > MAX_GUEST_MEM_MIB {
		res.stop_reason = .Error
		res.err_msg = "guest memory must be between 32 MiB and 262144 MiB"
		return
	}
	mem_bytes := mem_mib * 1024 * 1024
	if lim.min_memory_bytes > 0 && mem_bytes < lim.min_memory_bytes {
		mem_bytes = lim.min_memory_bytes
	}
	if lim.max_memory_bytes > 0 && mem_bytes > lim.max_memory_bytes {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("requested %d MiB exceeds Virtualization.framework maximum (%d MiB)", mem_mib, lim.max_memory_bytes / (1024 * 1024))
		return
	}

	vcpu_count := cfg.vcpu_count
	if vcpu_count == 0 {
		vcpu_count = 1
	}
	if vcpu_count > MAX_VCPUS {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("requested %d vCPUs exceeds maximum (%d)", vcpu_count, MAX_VCPUS)
		return
	}
	if lim.max_cpus > 0 && vcpu_count > lim.max_cpus {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("requested %d vCPUs exceeds host Virtualization.framework limit (%d)", vcpu_count, lim.max_cpus)
		return
	}
	if lim.min_cpus > 0 && vcpu_count < lim.min_cpus {
		vcpu_count = lim.min_cpus
	}

	mount_count := 0
	has_docker_sock_mount := false
	for m in cfg.mounts {
		switch m.kind {
		case .Docker_Sock:
			has_docker_sock_mount = true
		case .Bind, .Volume:
			mount_count += 1
		}
	}
	if mount_count > MAX_BIND_MOUNTS {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("too many bind mounts (%d, maximum is %d)", mount_count, MAX_BIND_MOUNTS)
		return
	}
	if mount_count > 0 {
		raise_nofile_rlimit()
	}

	use_tty := cfg.run_mode && !cfg.no_tty && is_stdin_tty()
	term_rows, term_cols := 24, 80
	if use_tty {
		term_rows, term_cols = get_terminal_size()
	}

	// 2. Prepare kernel, patched initramfs (0600 temp file), and VZ cmdline.
	t_load_start := time.tick_now()
	kernel_file, kernel_is_temp, kernel_size, k_ok, k_err := vz_prepare_kernel_file(cfg.kernel_path)
	if !k_ok {
		res.stop_reason = .Error
		res.err_msg = k_err
		return
	}
	defer {
		if kernel_is_temp && len(kernel_file) > 0 {
			_ = os.remove(kernel_file)
		}
		delete(kernel_file)
	}
	res.kernel_size = kernel_size

	initrd_file, initrd_is_temp, initrd_size, i_ok, i_err := vz_prepare_patched_initrd(cfg, use_tty, term_rows, term_cols)
	if !i_ok {
		res.stop_reason = .Error
		res.err_msg = i_err
		return
	}
	defer {
		if initrd_is_temp && len(initrd_file) > 0 {
			_ = os.remove(initrd_file)
		}
		delete(initrd_file)
	}
	res.initrd_size = initrd_size

	cmdline_str := vz_build_cmdline(cfg)
	defer delete(cmdline_str)
	res.timings.image_load = time.tick_since(t_load_start)

	// 3. Configure VirtIO block devices in exact Hypervisor.framework order:
	//    /dev/vda (rootfs), /dev/vdb.. (extra_lower_paths), upper_rootfs_path.
	disks: [1 + MAX_EXTRA_BLK_DISKS]vz.Disk_Config
	disk_cstrs: [1 + MAX_EXTRA_BLK_DISKS]cstring
	disk_count := 0
	defer {
		for di in 0 ..< disk_count {
			delete(disk_cstrs[di])
		}
	}

	has_blk := len(cfg.rootfs_path) > 0
	has_blk1 := has_blk && len(cfg.upper_rootfs_path) > 0
	if has_blk {
		blk_ro := cfg.read_only || cfg.use_overlay || has_blk1
		disk_cstrs[disk_count] = strings.clone_to_cstring(cfg.rootfs_path)
		disks[disk_count] = vz.Disk_Config{
			path      = disk_cstrs[disk_count],
			read_only = blk_ro,
			no_fsync  = false,
		}
		disk_count += 1
	}
	if has_blk1 {
		n_lowers := min(len(cfg.extra_lower_paths), MAX_OVERLAY_LOWER_DISKS)
		for k in 0 ..< n_lowers {
			disk_cstrs[disk_count] = strings.clone_to_cstring(cfg.extra_lower_paths[k])
			disks[disk_count] = vz.Disk_Config{
				path      = disk_cstrs[disk_count],
				read_only = true,
				no_fsync  = false,
			}
			disk_count += 1
		}
		disk_cstrs[disk_count] = strings.clone_to_cstring(cfg.upper_rootfs_path)
		disks[disk_count] = vz.Disk_Config{
			path      = disk_cstrs[disk_count],
			read_only = false,
			no_fsync  = true,
		}
		disk_count += 1
	}

	// 4. Create 3 serial console pipe pairs (hvc0 app, hvc1 control, hvc2 exec/docker.sock).
	//    Host ends are non-blocking; VZ ends stay blocking (owned & closed by Odin after vm_destroy).
	h2g_pipes := [3][2]posix.FD{{-1, -1}, {-1, -1}, {-1, -1}}
	g2h_pipes := [3][2]posix.FD{{-1, -1}, {-1, -1}, {-1, -1}}
	defer {
		for ci in 0 ..< 3 {
			close_fd_safe(&h2g_pipes[ci][0])
			close_fd_safe(&h2g_pipes[ci][1])
			close_fd_safe(&g2h_pipes[ci][0])
			close_fd_safe(&g2h_pipes[ci][1])
		}
	}
	serial_count := 3 if cfg.run_mode else 1
	serial_cfgs: [3]vz.Serial_Config
	for ci in 0 ..< serial_count {
		if posix.pipe(&h2g_pipes[ci]) != .OK || posix.pipe(&g2h_pipes[ci]) != .OK {
			res.stop_reason = .Error
			res.err_msg = "failed to create serial console pipes for Virtualization.framework"
			return
		}
		set_fd_cloexec(h2g_pipes[ci][0])
		set_fd_cloexec(h2g_pipes[ci][1])
		set_fd_cloexec(g2h_pipes[ci][0])
		set_fd_cloexec(g2h_pipes[ci][1])
		// Host write end (h2g[1]) and host read end (g2h[0]) are non-blocking.
		set_fd_nonblock(h2g_pipes[ci][1])
		set_fd_nonblock(g2h_pipes[ci][0])
		serial_cfgs[ci] = vz.Serial_Config{
			read_fd  = c.int(h2g_pipes[ci][0]),
			write_fd = c.int(g2h_pipes[ci][1]),
		}
	}

	// 5. Stage VirtIO-FS user bind/volume mounts (directories directly; files via private hardlink dir).
	shares: [MAX_BIND_MOUNTS]vz.Share_Config
	share_tag_cstrs: [MAX_BIND_MOUNTS]cstring
	share_dir_cstrs: [MAX_BIND_MOUNTS]cstring
	staged_files: [MAX_BIND_MOUNTS]VZ_Staged_File_Mount
	share_count := 0
	defer {
		for si in 0 ..< share_count {
			delete(share_tag_cstrs[si])
			delete(share_dir_cstrs[si])
		}
		for si in 0 ..< MAX_BIND_MOUNTS {
			vz_cleanup_file_mount(&staged_files[si])
		}
	}
	for m in cfg.mounts {
		switch m.kind {
		case .Docker_Sock:
			continue
		case .Bind, .Volume:
		}
		if share_count >= MAX_BIND_MOUNTS {
			break
		}
		i := share_count
		tag_buf: [16]u8
		tag := virtio_fs_tag(tag_buf[:], i)
		host_dir := m.host_path
		if m.is_file {
			staged, s_ok := vz_stage_file_mount(m.host_path, m.read_only, i)
			if !s_ok {
				res.stop_reason = .Error
				res.err_msg = fmt.tprintf("failed to stage single-file bind mount '%s' -> '%s'", m.host_path, m.guest_path)
				return
			}
			staged_files[i] = staged
			host_dir = staged.stage_dir
		}
		share_tag_cstrs[i] = strings.clone_to_cstring(tag)
		share_dir_cstrs[i] = strings.clone_to_cstring(host_dir)
		shares[i] = vz.Share_Config{
			tag       = share_tag_cstrs[i],
			host_dir  = share_dir_cstrs[i],
			read_only = m.read_only,
		}
		share_count += 1
	}

	// 6. Networking: connected AF_UNIX SOCK_DGRAM socketpair bridged to dokar's pure-Odin net.Stack.
	has_net := cfg.enable_net
	net_stack: ^net.Stack = nil
	net_fds := [2]posix.FD{-1, -1}
	defer {
		close_fd_safe(&net_fds[0])
		close_fd_safe(&net_fds[1])
		if net_stack != nil {
			net.stack_destroy(net_stack)
			free(net_stack)
		}
	}
	net_mac: [6]u8
	if has_net {
		if posix.socketpair(.UNIX, .DGRAM, posix.Protocol(0), &net_fds) != .OK {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("socketpair(AF_UNIX, SOCK_DGRAM) failed (errno=%d)", posix.errno())
			return
		}
		set_fd_cloexec(net_fds[0])
		set_fd_cloexec(net_fds[1])
		_ = vz_configure_dgram_sockbuf(net_fds[0])
		_ = vz_configure_dgram_sockbuf(net_fds[1])
		set_fd_nonblock(net_fds[1])

		net_stack = new(net.Stack)
		net.stack_init(net_stack, cfg.net_config)
		if cfg.net_config.switch_cfg.enabled && !net_stack.peer_switch.enabled {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("failed to initialize container peer switch in '%s'", cfg.net_config.switch_cfg.peers_dir)
			return
		}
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
		net_mac = net_stack.guest_mac
	}

	// 7. Create VM stop event pipe and instantiate VZVirtualMachine.
	vm_stop_pipe := [2]posix.FD{-1, -1}
	if posix.pipe(&vm_stop_pipe) != .OK {
		res.stop_reason = .Error
		res.err_msg = "failed to create VZ stop notification pipe"
		return
	}
	defer {
		close_fd_safe(&vm_stop_pipe[0])
		close_fd_safe(&vm_stop_pipe[1])
	}
	set_fd_cloexec(vm_stop_pipe[0])
	set_fd_cloexec(vm_stop_pipe[1])
	set_fd_nonblock(vm_stop_pipe[0])
	set_fd_nonblock(vm_stop_pipe[1])

	ckernel := strings.clone_to_cstring(kernel_file)
	defer delete(ckernel)
	cinitrd := strings.clone_to_cstring(initrd_file) if len(initrd_file) > 0 else nil
	defer if cinitrd != nil { delete(cinitrd) }
	ccmdline := strings.clone_to_cstring(cmdline_str)
	defer delete(ccmdline)

	vz_cfg := vz.VM_Config{
		kernel_path          = ckernel,
		initrd_path          = cinitrd,
		cmdline              = ccmdline,
		memory_bytes         = mem_bytes,
		vcpu_count           = vcpu_count,
		disks                = &disks[0] if disk_count > 0 else nil,
		disk_count           = c.size_t(disk_count),
		serials              = &serial_cfgs[0],
		serial_count         = c.size_t(serial_count),
		net_fd               = c.int(net_fds[0]) if has_net else -1,
		net_mac              = net_mac,
		net_mtu              = u32(virtio.NET_DEFAULT_MTU),
		shares               = &shares[0] if share_count > 0 else nil,
		share_count          = c.size_t(share_count),
		enable_rosetta       = true,
		rosetta_tag          = vz.ROSETTA_TAG,
		rosetta_cache_socket = vz.ROSETTA_CACHE_SOCKET,
		enable_balloon       = !cfg.disable_balloon,
		enable_entropy       = true,
		stop_event_fd        = c.int(vm_stop_pipe[1]),
	}

	err_buf: [512]u8
	vm, create_err := vz.vm_create(&vz_cfg, err_buf[:])
	if vm == nil {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("Virtualization.framework VM setup failed: %s — is binary codesigned with com.apple.security.virtualization?", create_err)
		return
	}
	vm_destroyed := false
	defer if !vm_destroyed {
		stop_err_buf: [256]u8
		_, _ = vz.vm_stop(vm, 5000, stop_err_buf[:])
		vz.vm_destroy(vm)
	}

	res.timings.vm_setup = time.tick_since(t_setup_start)

	// 8. Setup console logs, raw TTY, graceful signal pipe, and host I/O pumps.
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

	t_vcpu_start := time.tick_now()
	serial_tracker := Serial_Tracker{
		vcpu_start      = t_vcpu_start,
		marker          = cfg.init_marker,
		quiet           = cfg.quiet_serial,
		flush_immediate = cfg.run_mode,
		write_fn        = cfg.serial_write_fn,
		write_data      = cfg.serial_write_data,
		has_tee_fd      = has_tee_fd,
		tee_fd          = tee_fd,
		ts_writer       = &ts_writer if ts_writer.active else nil,
	}

	guest_ready := false
	hvc1_tx_mu: sync.Mutex
	ctrl_tracker := VZ_Ctrl_Tracker{
		verbose_boot = cfg.verbose_boot,
		guest_ready  = &guest_ready,
		ctrl_tx_fd   = h2g_pipes[1][1] if serial_count >= 2 else -1,
		ctrl_tx_mu   = &hvc1_tx_mu,
	}

	term_guard: Term_Guard
	if use_tty {
		_ = term_enter_raw(&term_guard)
	}
	defer term_restore(&term_guard)

	sig_pipe := [2]posix.FD{-1, -1}
	sig_armed := false
	if cfg.run_mode && posix.pipe(&sig_pipe) == .OK {
		set_fd_cloexec(sig_pipe[0])
		set_fd_cloexec(sig_pipe[1])
		set_fd_nonblock(sig_pipe[0])
		set_fd_nonblock(sig_pipe[1])
		sync.atomic_store(&g_graceful_sig_fd, sig_pipe[1])
		sync.atomic_store(&g_graceful_sig_armed, true)
		sync.atomic_store(&g_graceful_sigint_armed, !use_tty)
		sync.atomic_store(&g_vm_sig_active, true)
		sync_signal_handlers()
		sig_armed = true
	}
	defer {
		if sig_armed {
			sync.atomic_store(&g_graceful_sig_armed, false)
			sync.atomic_store(&g_graceful_sigint_armed, false)
			sync.atomic_store(&g_vm_sig_active, false)
			sync.atomic_store(&g_graceful_sig_fd, -1)
			sync_signal_handlers()
		}
		close_fd_safe(&sig_pipe[0])
		close_fd_safe(&sig_pipe[1])
	}

	vz_net_pump: VZ_Net_Pump
	if has_net {
		_ = vz_net_pump_start(&vz_net_pump, net_stack, net_fds[1])
	}
	defer vz_net_pump_stop(&vz_net_pump)

	has_exec := cfg.run_mode && len(cfg.exec_sock_path) > 0
	has_docker_sock := cfg.run_mode && (has_docker_sock_mount || cfg.docker_sock_handler.on_frame != nil)
	exec_bridge: Exec_Bridge
	if (has_exec || has_docker_sock) && serial_count >= 3 {
		_ = exec_bridge_start_pipes(
			&exec_bridge,
			cfg.exec_sock_path,
			g2h_pipes[2][0],
			h2g_pipes[2][1],
			&guest_ready,
			true,
			cfg.docker_sock_handler,
		)
	}
	defer exec_bridge_stop(&exec_bridge)

	vz_stdin: VZ_Stdin_Pump
	if cfg.run_mode && !cfg.disable_stdin {
		_ = vz_stdin_pump_start(&vz_stdin, h2g_pipes[0][1], h2g_pipes[1][1], &hvc1_tx_mu, &guest_ready, use_tty)
	}
	defer vz_stdin_pump_stop(&vz_stdin)

	if cfg.on_ports_bound != nil {
		cfg.on_ports_bound(cfg.on_ports_bound_data, cfg.port_forwards)
	}

	// 9. Start the VZVirtualMachine!
	t_vcpu_start = time.tick_now()
	serial_tracker.vcpu_start = t_vcpu_start

	if ok_start, start_err := vz.vm_start(vm, err_buf[:]); !ok_start {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("Virtualization.framework start failed: %s", start_err)
		return
	}

	// 10. Main host event loop: pump hvc0 (app stdout), hvc1 (ctrl), signals, and VM stop events.
	vm_stopped := false
	hvc0_eof := false
	hvc1_eof := serial_count < 2
	has_deadline := false
	stop_deadline: time.Tick
	host_canceled := false
	io_buf: [4096]u8

	drain_hvc0 := proc(fd: posix.FD, st: ^Serial_Tracker, buf: []u8) -> (eof: bool) {
		for _ in 0 ..< 16 {
			n := posix.read(fd, &buf[0], c.size_t(len(buf)))
			if n > 0 {
				for b in buf[:int(n)] {
					serial_on_tx(st, b)
				}
				continue
			}
			if n == 0 {
				return true
			}
			err := posix.errno()
			if err == .EINTR {
				continue
			}
			if err == .EAGAIN || err == .EWOULDBLOCK {
				return false
			}
			return true
		}
		return false
	}

	drain_hvc1 := proc(fd: posix.FD, ct: ^VZ_Ctrl_Tracker, buf: []u8) -> (eof: bool) {
		for _ in 0 ..< 16 {
			n := posix.read(fd, &buf[0], c.size_t(len(buf)))
			if n > 0 {
				for b in buf[:int(n)] {
					vz_ctrl_on_tx(ct, b)
				}
				continue
			}
			if n == 0 {
				return true
			}
			err := posix.errno()
			if err == .EINTR {
				continue
			}
			if err == .EAGAIN || err == .EWOULDBLOCK {
				return false
			}
			return true
		}
		return false
	}

	for !vm_stopped {
		pfds: [4]posix.pollfd
		nfds := 0

		stop_idx := nfds
		pfds[nfds] = posix.pollfd{fd = vm_stop_pipe[0], events = {.IN}}
		nfds += 1

		hvc0_idx := -1
		if !hvc0_eof {
			hvc0_idx = nfds
			pfds[nfds] = posix.pollfd{fd = g2h_pipes[0][0], events = {.IN}}
			nfds += 1
		}

		hvc1_idx := -1
		if !hvc1_eof {
			hvc1_idx = nfds
			pfds[nfds] = posix.pollfd{fd = g2h_pipes[1][0], events = {.IN}}
			nfds += 1
		}

		sig_idx := -1
		if sig_armed && sig_pipe[0] >= 0 {
			sig_idx = nfds
			pfds[nfds] = posix.pollfd{fd = sig_pipe[0], events = {.IN}}
			nfds += 1
		}

		timeout_ms: c.int = -1
		if has_deadline {
			elapsed := int(time.duration_milliseconds(time.tick_since(stop_deadline)))
			if elapsed >= 0 {
				timeout_ms = 0
			} else {
				rem := -elapsed
				timeout_ms = c.int(min(rem, 50))
			}
		}

		pr := posix.poll(&pfds[0], posix.nfds_t(nfds), timeout_ms)
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}

		if hvc0_idx >= 0 {
			rev := pfds[hvc0_idx].revents
			if (.IN in rev) || (.HUP in rev) || (.ERR in rev) {
				if drain_hvc0(g2h_pipes[0][0], &serial_tracker, io_buf[:]) {
					hvc0_eof = true
				}
			}
		}

		if hvc1_idx >= 0 {
			rev := pfds[hvc1_idx].revents
			if (.IN in rev) || (.HUP in rev) || (.ERR in rev) {
				was_exited := ctrl_tracker.has_exit_code
				if drain_hvc1(g2h_pipes[1][0], &ctrl_tracker, io_buf[:]) {
					hvc1_eof = true
				}
				if !was_exited && ctrl_tracker.has_exit_code && !has_deadline {
					has_deadline = true
					stop_deadline = time.tick_add(time.tick_now(), VZ_EXIT_GRACE_MS * time.Millisecond)
				}
			}
		}

		if sig_idx >= 0 && (.IN in pfds[sig_idx].revents) {
			sb: [16]u8
			sn := posix.read(sig_pipe[0], &sb[0], len(sb))
			if sn > 0 {
				host_canceled = true
				if sync.atomic_load(&guest_ready) && serial_count >= 2 {
					sig_byte := [1]u8{'S'}
					vz_ctrl_send_bytes(h2g_pipes[1][1], &hvc1_tx_mu, sig_byte[:])
					has_deadline = true
					stop_deadline = time.tick_add(time.tick_now(), VZ_SIGTERM_GRACE_MS * time.Millisecond)
				} else {
					stop_err_buf: [256]u8
					_, _ = vz.vm_stop(vm, 3000, stop_err_buf[:])
					vm_stopped = true
					break
				}
			}
		}

		if (.IN in pfds[stop_idx].revents) || (.HUP in pfds[stop_idx].revents) {
			ev: [8]u8
			_ = posix.read(vm_stop_pipe[0], &ev[0], len(ev))
			vm_stopped = true
			break
		}

		if has_deadline && time.tick_diff(stop_deadline, time.tick_now()) >= 0 {
			stop_err_buf: [256]u8
			if req_ok, _ := vz.vm_request_stop(vm, stop_err_buf[:]); !req_ok {
				_, _ = vz.vm_stop(vm, 3000, stop_err_buf[:])
				vm_stopped = true
				break
			}
			// Give ACPI/PSCI requestStop 1s before hard stop.
			_, _ = vz.vm_stop(vm, 2000, stop_err_buf[:])
			vm_stopped = true
			break
		}
	}

	// 11. Final non-blocking drain of hvc0/hvc1 so trailing stdout and DOKAR_EXIT are never lost.
	drain_end := time.tick_add(time.tick_now(), VZ_DRAIN_AFTER_STOP_MS * time.Millisecond)
	for {
		got_any := false
		if !hvc0_eof {
			before := serial_tracker.total_bytes
			if drain_hvc0(g2h_pipes[0][0], &serial_tracker, io_buf[:]) {
				hvc0_eof = true
			}
			if serial_tracker.total_bytes > before {
				got_any = true
			}
		}
		if !hvc1_eof {
			before_exit := ctrl_tracker.has_exit_code
			before_len := ctrl_tracker.line_len
			if drain_hvc1(g2h_pipes[1][0], &ctrl_tracker, io_buf[:]) {
				hvc1_eof = true
			}
			if ctrl_tracker.has_exit_code != before_exit || ctrl_tracker.line_len != before_len {
				got_any = true
			}
		}
		if !got_any || time.tick_diff(drain_end, time.tick_now()) >= 0 {
			break
		}
		time.sleep(2 * time.Millisecond)
	}

	serial_flush(&serial_tracker)
	vz_ctrl_flush(&ctrl_tracker)

	// 12. Query stop reason, stop/destroy VM BEFORE stopping pumps & closing pipes.
	stop_info_buf: [512]u8
	stop_kind, stop_err_str := vz.vm_stop_info(vm, stop_info_buf[:])

	stop_err_buf: [256]u8
	_, _ = vz.vm_stop(vm, 5000, stop_err_buf[:])
	vz.vm_destroy(vm)
	vm_destroyed = true

	// Stop background pumps while FDs are still open (defers close FDs afterwards).
	vz_stdin_pump_stop(&vz_stdin)
	exec_bridge_stop(&exec_bridge)
	vz_net_pump_stop(&vz_net_pump)

	if has_net {
		sync.mutex_lock(&vz_net_pump.stats_mu)
		res.net_stats = vz_net_pump.stats
		sync.mutex_unlock(&vz_net_pump.stats_mu)
	}

	if ctrl_tracker.has_exit_code {
		res.exit_code = ctrl_tracker.exit_code
		res.has_exit_code = true
	}

	switch stop_kind {
	case .Guest:
		res.stop_reason = .System_Off
	case .Error:
		res.stop_reason = .Error
		if len(stop_err_str) > 0 {
			res.err_msg = fmt.tprintf("Virtualization.framework VM stopped with error: %s", stop_err_str)
		} else {
			res.err_msg = "Virtualization.framework VM stopped with error"
		}
	case .Host:
		res.stop_reason = .Canceled if host_canceled && !res.has_exit_code else .System_Off
	case .None:
		res.stop_reason = .Canceled if host_canceled && !res.has_exit_code else .System_Off
	}

	t_exit := time.tick_now()
	res.stats.serial_bytes = serial_tracker.total_bytes
	res.timings.vcpu_to_exit = time.tick_diff(t_vcpu_start, t_exit)
	res.timings.has_first_serial = serial_tracker.has_first_serial
	if serial_tracker.has_first_serial {
		res.timings.vcpu_to_serial = time.tick_diff(t_vcpu_start, serial_tracker.first_serial)
	}
	res.timings.has_init_marker = serial_tracker.has_init_marker
	if serial_tracker.has_init_marker {
		res.timings.vcpu_to_init = time.tick_diff(t_vcpu_start, serial_tracker.init_marker_tick)
	}
	res.timings.total_wall = time.tick_diff(t_total_start, t_exit)
	return
}
