package vmm

import "core:c"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

import "../device"
import "../hv"

Exec_Bridge :: struct {
	sock_path:      string,
	listen_fd:      posix.FD,
	client_fd:      posix.FD,
	wake_pipe:      [2]posix.FD,

	uart2:          ^device.PL011,
	uart_mu:        ^sync.Mutex,
	vcpu:           hv.VCPU,
	wake_requested: ^bool,
	guest_ready:    ^bool,

	tx_mu:          sync.Mutex,
	tx_buf:         [dynamic]u8,

	stop:           bool,
	started:        bool,
	th:             ^thread.Thread,
}

// Called from vCPU thread under uart_mu whenever guest writes a byte to ttyAMA2.
// Never blocks: appends to tx_buf and edge-triggers wake_pipe.
exec_uart_on_tx :: proc(ctx: rawptr, ch: u8) {
	b := (^Exec_Bridge)(ctx)
	if b == nil || !b.started {
		return
	}
	sync.mutex_lock(&b.tx_mu)
	was_empty := len(b.tx_buf) == 0
	append(&b.tx_buf, ch)
	sync.mutex_unlock(&b.tx_mu)
	if was_empty && b.wake_pipe[1] >= 0 {
		w: u8 = 'T'
		_ = posix.write(b.wake_pipe[1], &w, 1)
	}
}

@(private)
exec_bridge_push_abort :: proc(rx_queue: ^[dynamic]u8) {
	_ = exec_encode_frame(rx_queue, .Stdin_EOF, nil)
	_ = exec_encode_signal(rx_queue, u32(posix.Signal.SIGKILL))
}

@(private)
exec_bridge_proc :: proc(t: ^thread.Thread) {
	b := (^Exec_Bridge)(t.data)

	local_tx := make([dynamic]u8, 0, 4096)
	defer delete(local_tx)

	rx_queue := make([dynamic]u8, 0, 4096)
	defer delete(rx_queue)
	rx_head := 0

	client_out := make([dynamic]u8, 0, 4096)
	defer delete(client_out)
	out_head := 0

	guest_parser: Exec_Frame_Parser
	exec_parser_init(&guest_parser)
	defer exec_parser_destroy(&guest_parser)

	session_active := false
	draining_abort := false
	client_eof := false

	drain_buf: [64]u8
	read_buf: [4096]u8

	for !sync.atomic_load(&b.stop) {
		// 1. Drain guest TX bytes (ttyAMA2 -> host socket).
		clear(&local_tx)
		sync.mutex_lock(&b.tx_mu)
		if len(b.tx_buf) > 0 {
			append(&local_tx, ..b.tx_buf[:])
			clear(&b.tx_buf)
		}
		sync.mutex_unlock(&b.tx_mu)

		if len(local_tx) > 0 {
			pos := 0
			for pos < len(local_tx) {
				consumed, frame, st := exec_parser_feed(&guest_parser, local_tx[pos:])
				if consumed == 0 {
					break
				}
				pos += consumed
				if st == .Protocol_Error {
					exec_parser_reset(&guest_parser)
					continue
				}
				if st == .Frame_Ready {
					if frame.msg_type == .Exit {
						if !draining_abort && b.client_fd >= 0 {
							_ = exec_encode_frame(&client_out, frame.msg_type, frame.payload, frame.flags)
						}
						session_active = false
						draining_abort = false
					} else if !draining_abort && b.client_fd >= 0 {
						_ = exec_encode_frame(&client_out, frame.msg_type, frame.payload, frame.flags)
					}
				}
			}
		}

		// 2. Flush queued guest->host bytes to client_fd.
		if b.client_fd >= 0 && out_head < len(client_out) {
			for out_head < len(client_out) {
				rem_out := len(client_out) - out_head
				n := posix.write(b.client_fd, &client_out[out_head], c.size_t(rem_out))
				if n > 0 {
					out_head += int(n)
					continue
				}
				err := posix.errno()
				if err == .EINTR {
					continue
				}
				if err == .EAGAIN || err == .EWOULDBLOCK {
					break
				}
				// Client write failed (broken pipe / disconnected).
				posix.close(b.client_fd)
				b.client_fd = -1
				clear(&client_out)
				out_head = 0
				if session_active {
					draining_abort = true
					exec_bridge_push_abort(&rx_queue)
				}
				break
			}
			if out_head >= len(client_out) {
				clear(&client_out)
				out_head = 0
			}
		}

		// If client already closed cleanly and session finished & all output flushed, close client_fd.
		if b.client_fd >= 0 && client_eof && !session_active && out_head >= len(client_out) {
			posix.close(b.client_fd)
			b.client_fd = -1
			client_eof = false
			clear(&client_out)
			out_head = 0
		}

		// 3. Push queued host->guest bytes into UART2 RX FIFO once guest_ready is true.
		rx_backpressure := false
		if rx_head < len(rx_queue) {
			if sync.atomic_load(b.guest_ready) {
				sync.mutex_lock(b.uart_mu)
				space := device.pl011_rx_space(b.uart2)
				pushed := 0
				if space > 0 {
					rem := len(rx_queue) - rx_head
					pushed = device.pl011_push_rx_slice(b.uart2, rx_queue[rx_head : rx_head + min(rem, space)])
				}
				sync.mutex_unlock(b.uart_mu)
				if pushed > 0 {
					rx_head += pushed
					if rx_head >= len(rx_queue) {
						clear(&rx_queue)
						rx_head = 0
					}
					sync.atomic_store(b.wake_requested, true)
					if b.vcpu != 0 {
						v := b.vcpu
						_ = hv.hv_vcpus_exit(&v, 1)
					}
				}
				if rx_head < len(rx_queue) {
					rx_backpressure = true
				}
			} else {
				rx_backpressure = true
			}
		}

		if sync.atomic_load(&b.stop) {
			break
		}

		// 4. Sleep in poll() with zero busy-wait when idle!
		pfds: [3]posix.pollfd
		nfds := 0
		wake_idx := nfds
		pfds[nfds] = posix.pollfd{fd = b.wake_pipe[0], events = {.IN}}
		nfds += 1

		listen_idx := -1
		client_idx := -1
		if b.client_fd < 0 && !draining_abort && b.listen_fd >= 0 {
			listen_idx = nfds
			pfds[nfds] = posix.pollfd{fd = b.listen_fd, events = {.IN}}
			nfds += 1
		} else if b.client_fd >= 0 {
			evs: posix.Poll_Event
			if !client_eof && (len(rx_queue) - rx_head) < 128 * 1024 {
				evs += {.IN}
			}
			if out_head < len(client_out) {
				evs += {.OUT}
			}
			if evs != {} {
				client_idx = nfds
				pfds[nfds] = posix.pollfd{fd = b.client_fd, events = evs}
				nfds += 1
			}
		}

		timeout_ms: c.int = 2 if rx_backpressure else -1
		pr := posix.poll(&pfds[0], posix.nfds_t(nfds), timeout_ms)
		if pr < 0 {
			continue
		}

		if .IN in pfds[wake_idx].revents {
			for posix.read(b.wake_pipe[0], &drain_buf[0], len(drain_buf)) > 0 {}
		}

		if listen_idx >= 0 && (.IN in pfds[listen_idx].revents) {
			cfd := posix.accept(b.listen_fd, nil, nil)
			if cfd >= 0 {
				set_fd_nonblock(cfd)
				b.client_fd = cfd
				session_active = true
				draining_abort = false
				client_eof = false
				clear(&client_out)
				out_head = 0
				clear(&rx_queue)
				rx_head = 0
			}
		}

		if client_idx >= 0 && b.client_fd >= 0 {
			if (.IN in pfds[client_idx].revents) || (.HUP in pfds[client_idx].revents) || (.ERR in pfds[client_idx].revents) {
				n := posix.read(b.client_fd, &read_buf[0], len(read_buf))
				if n > 0 {
					append(&rx_queue, ..read_buf[:n])
				} else if n == 0 {
					client_eof = true
					if session_active {
						// Client closed before EXEC_EXIT arrived -> abort guest exec cleanly.
						posix.close(b.client_fd)
						b.client_fd = -1
						client_eof = false
						clear(&client_out)
						out_head = 0
						draining_abort = true
						exec_bridge_push_abort(&rx_queue)
					}
				} else {
					err := posix.errno()
					if err != .EINTR && err != .EAGAIN && err != .EWOULDBLOCK {
						posix.close(b.client_fd)
						b.client_fd = -1
						client_eof = false
						clear(&client_out)
						out_head = 0
						if session_active {
							draining_abort = true
							exec_bridge_push_abort(&rx_queue)
						}
					}
				}
			}
		}
	}

	if b.client_fd >= 0 {
		posix.close(b.client_fd)
		b.client_fd = -1
	}
}

exec_bridge_start :: proc(
	b: ^Exec_Bridge,
	sock_path: string,
	uart2: ^device.PL011,
	uart_mu: ^sync.Mutex,
	vcpu: hv.VCPU,
	wake_requested: ^bool,
	guest_ready: ^bool,
	register_signal := true,
) -> bool {
	b^ = Exec_Bridge{
		listen_fd      = -1,
		client_fd      = -1,
		wake_pipe      = {-1, -1},
		uart2          = uart2,
		uart_mu        = uart_mu,
		vcpu           = vcpu,
		wake_requested = wake_requested,
		guest_ready    = guest_ready,
	}
	if len(sock_path) == 0 {
		return false
	}

	addr: posix.sockaddr_un
	if len(sock_path) >= len(addr.sun_path) {
		return false
	}

	if slash := strings.last_index_byte(sock_path, '/'); slash > 0 {
		if !ensure_dir_all(sock_path[:slash]) {
			return false
		}
	}
	_ = os.remove(sock_path)

	lfd := posix.socket(.UNIX, .STREAM)
	if lfd < 0 {
		return false
	}

	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(sock_path) {
		addr.sun_path[i] = c.char(sock_path[i])
	}
	addr.sun_path[len(sock_path)] = 0

	if posix.bind(lfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		posix.close(lfd)
		return false
	}
	if posix.listen(lfd, 8) != .OK {
		posix.close(lfd)
		_ = os.remove(sock_path)
		return false
	}
	set_fd_nonblock(lfd)

	if posix.pipe(&b.wake_pipe) != .OK {
		posix.close(lfd)
		_ = os.remove(sock_path)
		return false
	}
	set_fd_nonblock(b.wake_pipe[0])
	set_fd_nonblock(b.wake_pipe[1])

	b.listen_fd = lfd
	b.sock_path = strings.clone(sock_path)
	b.tx_buf = make([dynamic]u8, 0, 4096)
	if register_signal {
		register_exec_sock_signal_cleanup(b.sock_path)
	}

	b.th = thread.create(exec_bridge_proc)
	if b.th == nil {
		if register_signal {
			unregister_exec_sock_signal_cleanup()
		}
		delete(b.tx_buf)
		delete(b.sock_path)
		posix.close(b.wake_pipe[0])
		posix.close(b.wake_pipe[1])
		posix.close(b.listen_fd)
		_ = os.remove(sock_path)
		b^ = Exec_Bridge{listen_fd = -1, client_fd = -1, wake_pipe = {-1, -1}}
		return false
	}
	b.th.data = b
	b.started = true
	thread.start(b.th)
	return true
}

exec_bridge_stop :: proc(b: ^Exec_Bridge) {
	if !b.started {
		return
	}
	sync.atomic_store(&b.stop, true)
	if b.wake_pipe[1] >= 0 {
		w: u8 = 'S'
		_ = posix.write(b.wake_pipe[1], &w, 1)
	}
	thread.join(b.th)
	thread.destroy(b.th)
	if b.client_fd >= 0 {
		posix.close(b.client_fd)
		b.client_fd = -1
	}
	if b.listen_fd >= 0 {
		posix.close(b.listen_fd)
		b.listen_fd = -1
	}
	posix.close(b.wake_pipe[0])
	posix.close(b.wake_pipe[1])
	b.wake_pipe = {-1, -1}
	unregister_exec_sock_signal_cleanup()
	if len(b.sock_path) > 0 {
		_ = os.remove(b.sock_path)
		delete(b.sock_path)
		b.sock_path = ""
	}
	delete(b.tx_buf)
	b.started = false
}
