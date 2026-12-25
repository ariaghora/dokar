package vmm

import "core:c"
import "core:sync"
import "core:sys/darwin"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "../device"
import "../hv"

foreign import libsystem_term "system:System.framework"

@(default_calling_convention = "c")
foreign libsystem_term {
	cfmakeraw :: proc(termios_p: ^posix.termios) ---
}

Winsize :: struct {
	ws_row:    u16,
	ws_col:    u16,
	ws_xpixel: u16,
	ws_ypixel: u16,
}

Term_Guard :: struct {
	active: bool,
	fd:     posix.FD,
	saved:  posix.termios,
}

@(private)
g_active_term: Term_Guard

@(private)
g_graceful_sig_fd: posix.FD = -1

@(private)
g_graceful_sig_armed: bool

@(private)
g_graceful_sigint_armed: bool

@(private)
g_supervisor_sig_armed: bool

@(private)
g_vm_sig_active: bool

@(private)
g_stop_signal_received: i32

reset_stop_signal :: proc() {
	sync.atomic_store(&g_stop_signal_received, 0)
}

stop_signal_received :: proc() -> i32 {
	return sync.atomic_load(&g_stop_signal_received)
}

supervisor_signal_arm :: proc() {
	sync.atomic_store(&g_supervisor_sig_armed, true)
	sync_signal_handlers()
}

supervisor_signal_disarm :: proc() {
	sync.atomic_store(&g_supervisor_sig_armed, false)
	sync_signal_handlers()
}

@(private)
restore_term_on_signal :: proc "c" (sig: posix.Signal) {
	want_graceful := sig == .SIGTERM || (sig == .SIGINT && (sync.atomic_load(&g_graceful_sigint_armed) || sync.atomic_load(&g_supervisor_sig_armed)))
	if want_graceful {
		if sync.atomic_load(&g_vm_sig_active) {
			if sync.atomic_exchange(&g_graceful_sig_armed, false) {
				sync.atomic_store(&g_stop_signal_received, i32(sig))
				fd := sync.atomic_load(&g_graceful_sig_fd)
				if fd >= 0 {
					b := u8('S')
					_ = posix.write(fd, &b, 1)
				}
				return
			}
		} else if sync.atomic_exchange(&g_supervisor_sig_armed, false) {
			sync.atomic_store(&g_stop_signal_received, i32(sig))
			return
		}
	}
	if sync.atomic_exchange(&g_active_term.active, false) {
		_ = posix.tcsetattr(g_active_term.fd, .TCSANOW, &g_active_term.saved)
	}
	if sync.atomic_exchange(&g_cleanup_path_active, false) {
		_ = posix.unlink(cstring(&g_cleanup_path_buf[0]))
	}
	if sync.atomic_exchange(&g_extra_cleanup_path_active, false) {
		_ = posix.unlink(cstring(&g_extra_cleanup_path_buf[0]))
	}
	if sync.atomic_exchange(&g_exec_sock_cleanup_active, false) {
		_ = posix.unlink(cstring(&g_exec_sock_cleanup_buf[0]))
	}
	if sync.atomic_exchange(&g_stats_cleanup_active, false) {
		_ = posix.unlink(cstring(&g_stats_cleanup_buf[0]))
	}
	posix.signal(sig, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	_ = posix.raise(sig)
}

@(private)
sync_signal_handlers :: proc() {
	if sync.atomic_load(&g_active_term.active) ||
		sync.atomic_load(&g_cleanup_path_active) ||
		sync.atomic_load(&g_extra_cleanup_path_active) ||
		sync.atomic_load(&g_exec_sock_cleanup_active) ||
		sync.atomic_load(&g_stats_cleanup_active) ||
		sync.atomic_load(&g_graceful_sig_armed) ||
		sync.atomic_load(&g_supervisor_sig_armed) {
		posix.signal(.SIGINT, restore_term_on_signal)
		posix.signal(.SIGTERM, restore_term_on_signal)
		posix.signal(.SIGHUP, restore_term_on_signal)
	} else {
		posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGHUP, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	}
}

is_stdin_tty :: proc() -> bool {
	return bool(posix.isatty(posix.STDIN_FILENO))
}

get_terminal_size :: proc() -> (rows: int, cols: int) {
	ws: Winsize
	if darwin.syscall_ioctl(c.int(posix.STDIN_FILENO), darwin.TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0 && ws.ws_col > 0 {
		return int(ws.ws_row), int(ws.ws_col)
	}
	if darwin.syscall_ioctl(c.int(posix.STDOUT_FILENO), darwin.TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0 && ws.ws_col > 0 {
		return int(ws.ws_row), int(ws.ws_col)
	}
	return 24, 80
}

term_enter_raw :: proc(tg: ^Term_Guard) -> bool {
	tg^ = Term_Guard{fd = posix.STDIN_FILENO}
	if !posix.isatty(posix.STDIN_FILENO) {
		return false
	}
	if posix.tcgetattr(posix.STDIN_FILENO, &tg.saved) != .OK {
		return false
	}
	raw := tg.saved
	cfmakeraw(&raw)
	if posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &raw) != .OK {
		return false
	}
	// Write fd and saved termios BEFORE publishing active=true atomically so an
	// asynchronous signal handler can never observe active=true with stale saved state.
	tg.active = true
	sync.atomic_store(&g_active_term.active, false)
	g_active_term.fd = tg.fd
	g_active_term.saved = tg.saved
	sync.atomic_store(&g_active_term.active, true)
	sync_signal_handlers()
	return true
}

term_restore :: proc(tg: ^Term_Guard) {
	if tg.active {
		_ = sync.atomic_exchange(&g_active_term.active, false)
		_ = posix.tcsetattr(tg.fd, .TCSANOW, &tg.saved)
		tg.active = false
		sync_signal_handlers()
	}
}

Stdin_Pump :: struct {
	uart0:          ^device.PL011,
	uart1:          ^device.PL011,
	uart_mu:        ^sync.Mutex,
	vcpu:           hv.VCPU,
	wake_vcpu:      bool,
	wake_requested: ^bool,
	guest_ready:    ^bool,
	stdin_fd:       posix.FD,
	poll_iters:     u64,
	stop_pipe:      [2]posix.FD,
	sig_pipe:       [2]posix.FD,
	is_tty:         bool,
	th:             ^thread.Thread,
	started:        bool,
}

@(private)
stdin_pump_proc :: proc(t: ^thread.Thread) {
	p := (^Stdin_Pump)(t.data)
	buf: [512]u8

	// Wait until guest /init has opened ttyAMA0/ttyAMA1 so Linux pl011_startup
	// cannot flush pre-buffered piped stdin or EOF bytes.
	for !sync.atomic_load(p.guest_ready) {
		sp := posix.pollfd{fd = p.stop_pipe[0], events = {.IN}}
		if posix.poll(&sp, 1, 1) > 0 {
			return
		}
	}

	stdin_eof := p.stdin_fd < 0
	sig_closed := p.sig_pipe[0] < 0
	for {
		pfds: [3]posix.pollfd
		nfds := 0
		stop_idx := nfds
		pfds[nfds] = posix.pollfd{fd = p.stop_pipe[0], events = {.IN}}
		nfds += 1

		sig_idx := -1
		if !sig_closed && p.sig_pipe[0] >= 0 {
			sig_idx = nfds
			pfds[nfds] = posix.pollfd{fd = p.sig_pipe[0], events = {.IN}}
			nfds += 1
		}

		stdin_idx := -1
		if !stdin_eof {
			stdin_idx = nfds
			pfds[nfds] = posix.pollfd{fd = p.stdin_fd, events = {.IN}}
			nfds += 1
		}

		r := posix.poll(&pfds[0], posix.nfds_t(nfds), -1)
		_ = sync.atomic_add(&p.poll_iters, 1)
		if r < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		stop_rev := pfds[stop_idx].revents
		if (.IN in stop_rev) || (.HUP in stop_rev) || (.ERR in stop_rev) || (.NVAL in stop_rev) {
			break
		}
		if sig_idx >= 0 {
			sig_rev := pfds[sig_idx].revents
			if .IN in sig_rev {
				sb: [16]u8
				sn := posix.read(p.sig_pipe[0], &sb[0], len(sb))
				if sn > 0 && p.uart1 != nil {
					sync.mutex_lock(p.uart_mu)
					_ = device.pl011_push_rx(p.uart1, 'S')
					sync.mutex_unlock(p.uart_mu)
					sync.atomic_store(p.wake_requested, true)
					if p.wake_vcpu {
						v := p.vcpu
						_ = hv.hv_vcpus_exit(&v, 1)
					}
				} else if sn == 0 {
					sig_closed = true
				}
			} else if (.HUP in sig_rev) || (.ERR in sig_rev) || (.NVAL in sig_rev) {
				sig_closed = true
			}
		}
		if stdin_idx >= 0 {
			// On macOS (Darwin/XNU), poll(2) returns POLLNVAL for /dev/null (default stdin
			// of detached containers) and closed descriptors rather than POLLIN/POLLHUP.
			// Handle .ERR and .NVAL here so stdin hits EOF cleanly instead of spinning in poll().
			srev := pfds[stdin_idx].revents
			if (.IN in srev) || (.HUP in srev) || (.ERR in srev) || (.NVAL in srev) {
				sync.mutex_lock(p.uart_mu)
				space := device.pl011_rx_space(p.uart0)
				sync.mutex_unlock(p.uart_mu)
				if space <= 0 {
					time.sleep(1 * time.Millisecond)
					continue
				}

				to_read := min(len(buf), space)
				n := posix.read(p.stdin_fd, raw_data(buf[:]), c.size_t(to_read))
				if n > 0 {
					sync.mutex_lock(p.uart_mu)
					_ = device.pl011_push_rx_slice(p.uart0, buf[:n])
					sync.mutex_unlock(p.uart_mu)
					sync.atomic_store(p.wake_requested, true)
					if p.wake_vcpu {
						v := p.vcpu
						_ = hv.hv_vcpus_exit(&v, 1)
					}
				} else if n == 0 {
					if !p.is_tty && p.uart1 != nil {
						sync.mutex_lock(p.uart_mu)
						_ = device.pl011_push_rx(p.uart1, 'E')
						sync.mutex_unlock(p.uart_mu)
						sync.atomic_store(p.wake_requested, true)
						if p.wake_vcpu {
							v := p.vcpu
							_ = hv.hv_vcpus_exit(&v, 1)
						}
					}
					stdin_eof = true
				} else {
					err := posix.errno()
					if !(.NVAL in srev) && (err == .EINTR || err == .EAGAIN || err == .EWOULDBLOCK) {
						continue
					}
					if !p.is_tty && p.uart1 != nil {
						sync.mutex_lock(p.uart_mu)
						_ = device.pl011_push_rx(p.uart1, 'E')
						sync.mutex_unlock(p.uart_mu)
						sync.atomic_store(p.wake_requested, true)
						if p.wake_vcpu {
							v := p.vcpu
							_ = hv.hv_vcpus_exit(&v, 1)
						}
					}
					stdin_eof = true
				}
			}
		}
	}
}

stdin_pump_start :: proc(
	p: ^Stdin_Pump,
	uart0: ^device.PL011,
	uart1: ^device.PL011,
	uart_mu: ^sync.Mutex,
	vcpu: hv.VCPU,
	wake_requested: ^bool,
	guest_ready: ^bool,
	is_tty: bool,
	stdin_fd: posix.FD = posix.STDIN_FILENO,
	wake_vcpu: bool = true,
	arm_signals: bool = true,
) -> bool {
	p^ = Stdin_Pump{
		uart0          = uart0,
		uart1          = uart1,
		uart_mu        = uart_mu,
		vcpu           = vcpu,
		wake_vcpu      = wake_vcpu,
		wake_requested = wake_requested,
		guest_ready    = guest_ready,
		stdin_fd       = stdin_fd,
		is_tty         = is_tty,
		stop_pipe      = {-1, -1},
		sig_pipe       = {-1, -1},
	}
	if posix.pipe(&p.stop_pipe) != .OK {
		return false
	}
	if arm_signals && posix.pipe(&p.sig_pipe) == .OK {
		sync.atomic_store(&g_graceful_sig_fd, p.sig_pipe[1])
		sync.atomic_store(&g_graceful_sig_armed, true)
		sync.atomic_store(&g_graceful_sigint_armed, !is_tty)
		sync.atomic_store(&g_vm_sig_active, true)
		sync_signal_handlers()
	}
	p.th = thread.create(stdin_pump_proc)
	if p.th == nil {
		sync.atomic_store(&g_graceful_sig_armed, false)
		sync.atomic_store(&g_graceful_sigint_armed, false)
		sync.atomic_store(&g_vm_sig_active, false)
		sync.atomic_store(&g_graceful_sig_fd, -1)
		sync_signal_handlers()
		if p.sig_pipe[0] >= 0 do posix.close(p.sig_pipe[0])
		if p.sig_pipe[1] >= 0 do posix.close(p.sig_pipe[1])
		p.sig_pipe = {-1, -1}
		posix.close(p.stop_pipe[0])
		posix.close(p.stop_pipe[1])
		p.stop_pipe = {-1, -1}
		return false
	}
	p.th.data = p
	p.started = true
	thread.start(p.th)
	return true
}

stdin_pump_stop :: proc(p: ^Stdin_Pump) {
	if !p.started {
		return
	}
	if p.sig_pipe[0] >= 0 {
		sync.atomic_store(&g_graceful_sig_armed, false)
		sync.atomic_store(&g_graceful_sigint_armed, false)
		sync.atomic_store(&g_vm_sig_active, false)
		sync.atomic_store(&g_graceful_sig_fd, -1)
		sync_signal_handlers()
	}
	b: u8 = 'S'
	_ = posix.write(p.stop_pipe[1], &b, 1)
	thread.join(p.th)
	thread.destroy(p.th)
	if p.sig_pipe[0] >= 0 do posix.close(p.sig_pipe[0])
	if p.sig_pipe[1] >= 0 do posix.close(p.sig_pipe[1])
	p.sig_pipe = {-1, -1}
	posix.close(p.stop_pipe[0])
	posix.close(p.stop_pipe[1])
	p.stop_pipe = {-1, -1}
	p.started = false
}

// =============================================================================
// Zero-Allocation Per-Line UTC RFC3339Nano Timestamped Log Writer
// =============================================================================

Log_Timestamp_Writer :: struct {
	fd:            posix.FD,
	active:        bool,
	at_line_start: bool,
}

// Formats Unix epoch nanoseconds as fixed-width UTC RFC3339Nano:
// "YYYY-MM-DDTHH:MM:SS.nnnnnnnnnZ" (30 bytes). Zero heap allocations.
format_rfc3339_nano_buf :: proc(buf: []u8, unix_ns: i64) -> int {
	if len(buf) < 30 {
		return 0
	}
	sec := unix_ns / 1_000_000_000
	nsec := unix_ns % 1_000_000_000
	if nsec < 0 {
		nsec += 1_000_000_000
		sec -= 1
	}
	secs_per_day :: i64(86400)
	z := sec / secs_per_day
	rem := sec % secs_per_day
	if rem < 0 {
		rem += secs_per_day
		z -= 1
	}
	// Howard Hinnant's civil-from-days algorithm.
	z += 719468
	era := (z if z >= 0 else z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + (3 if mp < 10 else -9)
	if m <= 2 {
		y += 1
	}
	hh := rem / 3600
	mm := (rem % 3600) / 60
	ss := rem % 60

	write_digits :: proc(dst: []u8, val: i64, width: int) {
		v := val if val >= 0 else 0
		for i := width - 1; i >= 0; i -= 1 {
			dst[i] = u8('0' + (v % 10))
			v /= 10
		}
	}

	write_digits(buf[0:4], y, 4)
	buf[4] = '-'
	write_digits(buf[5:7], m, 2)
	buf[7] = '-'
	write_digits(buf[8:10], d, 2)
	buf[10] = 'T'
	write_digits(buf[11:13], hh, 2)
	buf[13] = ':'
	write_digits(buf[14:16], mm, 2)
	buf[16] = ':'
	write_digits(buf[17:19], ss, 2)
	buf[19] = '.'
	write_digits(buf[20:29], nsec, 9)
	buf[29] = 'Z'
	return 30
}

log_ts_writer_open :: proc(w: ^Log_Timestamp_Writer, path: string) -> bool {
	w^ = Log_Timestamp_Writer{fd = -1, at_line_start = true}
	if len(path) == 0 || len(path) >= 1024 {
		return false
	}
	path_buf: [1024]u8
	copy(path_buf[:len(path)], path)
	path_buf[len(path)] = 0
	fd := posix.open(cstring(&path_buf[0]), {.WRONLY, .CREAT, .APPEND, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return false
	}
	w.fd = fd
	w.active = true
	w.at_line_start = true
	return true
}

log_ts_writer_close :: proc(w: ^Log_Timestamp_Writer) {
	if w.active && w.fd >= 0 {
		posix.close(w.fd)
	}
	w.fd = -1
	w.active = false
	w.at_line_start = true
}

// Writes chunk to the companion timestamped log file, prefixing the start of each
// line with "<RFC3339Nano> ". Zero heap allocations (hot-path safe).
log_ts_writer_write :: proc(w: ^Log_Timestamp_Writer, chunk: []u8, now_ns: i64 = -1) {
	if w == nil || !w.active || w.fd < 0 || len(chunk) == 0 {
		return
	}
	ts_ns := now_ns if now_ns >= 0 else time.to_unix_nanoseconds(time.now())
	ts_buf: [32]u8
	ts_len := format_rfc3339_nano_buf(ts_buf[:], ts_ns)
	ts_buf[ts_len] = ' '
	ts_prefix := ts_buf[:ts_len + 1]

	pos := 0
	for pos < len(chunk) {
		if w.at_line_start {
			write_all_fd(w.fd, ts_prefix)
			w.at_line_start = false
		}
		end := pos
		for end < len(chunk) && chunk[end] != '\n' {
			end += 1
		}
		if end < len(chunk) {
			// Include '\n' and mark next byte as start of a new line.
			end += 1
			write_all_fd(w.fd, chunk[pos:end])
			w.at_line_start = true
		} else {
			write_all_fd(w.fd, chunk[pos:end])
		}
		pos = end
	}
}
