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
	if g_active_term.active {
		_ = posix.tcsetattr(g_active_term.fd, .TCSANOW, &g_active_term.saved)
		g_active_term.active = false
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
	posix.signal(sig, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	_ = posix.raise(sig)
}

@(private)
sync_signal_handlers :: proc() {
	if g_active_term.active ||
		sync.atomic_load(&g_cleanup_path_active) ||
		sync.atomic_load(&g_extra_cleanup_path_active) ||
		sync.atomic_load(&g_exec_sock_cleanup_active) ||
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
	tg.active = true
	g_active_term = tg^
	sync_signal_handlers()
	return true
}

term_restore :: proc(tg: ^Term_Guard) {
	if tg.active {
		_ = posix.tcsetattr(tg.fd, .TCSANOW, &tg.saved)
		tg.active = false
		g_active_term.active = false
		sync_signal_handlers()
	}
}

Stdin_Pump :: struct {
	uart0:          ^device.PL011,
	uart1:          ^device.PL011,
	uart_mu:        ^sync.Mutex,
	vcpu:           hv.VCPU,
	wake_requested: ^bool,
	guest_ready:    ^bool,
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

	stdin_eof := false
	for {
		pfds: [3]posix.pollfd
		nfds := 0
		stop_idx := nfds
		pfds[nfds] = posix.pollfd{fd = p.stop_pipe[0], events = {.IN}}
		nfds += 1

		sig_idx := -1
		if p.sig_pipe[0] >= 0 {
			sig_idx = nfds
			pfds[nfds] = posix.pollfd{fd = p.sig_pipe[0], events = {.IN}}
			nfds += 1
		}

		stdin_idx := -1
		if !stdin_eof {
			stdin_idx = nfds
			pfds[nfds] = posix.pollfd{fd = posix.STDIN_FILENO, events = {.IN}}
			nfds += 1
		}

		r := posix.poll(&pfds[0], posix.nfds_t(nfds), -1)
		if r < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if (.IN in pfds[stop_idx].revents) || (.HUP in pfds[stop_idx].revents) {
			break
		}
		if sig_idx >= 0 && (.IN in pfds[sig_idx].revents) {
			sb: [16]u8
			sn := posix.read(p.sig_pipe[0], &sb[0], len(sb))
			if sn > 0 && p.uart1 != nil {
				sync.mutex_lock(p.uart_mu)
				_ = device.pl011_push_rx(p.uart1, 'S')
				sync.mutex_unlock(p.uart_mu)
				sync.atomic_store(p.wake_requested, true)
				v := p.vcpu
				_ = hv.hv_vcpus_exit(&v, 1)
			}
		}
		if stdin_idx >= 0 && ((.IN in pfds[stdin_idx].revents) || (.HUP in pfds[stdin_idx].revents)) {
			sync.mutex_lock(p.uart_mu)
			space := device.pl011_rx_space(p.uart0)
			sync.mutex_unlock(p.uart_mu)
			if space <= 0 {
				time.sleep(1 * time.Millisecond)
				continue
			}

			to_read := min(len(buf), space)
			n := posix.read(posix.STDIN_FILENO, raw_data(buf[:]), c.size_t(to_read))
			if n > 0 {
				sync.mutex_lock(p.uart_mu)
				_ = device.pl011_push_rx_slice(p.uart0, buf[:n])
				sync.mutex_unlock(p.uart_mu)
				sync.atomic_store(p.wake_requested, true)
				v := p.vcpu
				_ = hv.hv_vcpus_exit(&v, 1)
			} else if n == 0 {
				if !p.is_tty && p.uart1 != nil {
					sync.mutex_lock(p.uart_mu)
					_ = device.pl011_push_rx(p.uart1, 'E')
					sync.mutex_unlock(p.uart_mu)
					sync.atomic_store(p.wake_requested, true)
					v := p.vcpu
					_ = hv.hv_vcpus_exit(&v, 1)
				}
				stdin_eof = true
			} else {
				err := posix.errno()
				if err == .EINTR || err == .EAGAIN {
					continue
				}
				stdin_eof = true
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
) -> bool {
	p^ = Stdin_Pump{
		uart0          = uart0,
		uart1          = uart1,
		uart_mu        = uart_mu,
		vcpu           = vcpu,
		wake_requested = wake_requested,
		guest_ready    = guest_ready,
		is_tty         = is_tty,
		stop_pipe      = {-1, -1},
		sig_pipe       = {-1, -1},
	}
	if posix.pipe(&p.stop_pipe) != .OK {
		return false
	}
	if posix.pipe(&p.sig_pipe) == .OK {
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
	sync.atomic_store(&g_graceful_sig_armed, false)
	sync.atomic_store(&g_graceful_sigint_armed, false)
	sync.atomic_store(&g_vm_sig_active, false)
	sync.atomic_store(&g_graceful_sig_fd, -1)
	sync_signal_handlers()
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
