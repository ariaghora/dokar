package vmm

import "core:c"
import "core:encoding/endian"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "../device"
import "../hv"

when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
	foreign import libsystem_exec_bridge "system:System.framework"
	@(default_calling_convention = "c")
	foreign libsystem_exec_bridge {
		getpeereid :: proc(fd: posix.FD, euid: ^posix.uid_t, egid: ^posix.gid_t) -> c.int ---
	}
}

EXEC_TX_RING_CAP      :: 512 * 1024 // Power-of-2 ring for guest->host UART2 TX bytes (zero alloc on vCPU thread)
EXEC_RX_RING_CAP      :: 256 * 1024 // Power-of-2 ring for host->guest UART2 RX frames
EXEC_SLOT_OUT_CAP     :: 128 * 1024 // Power-of-2 outbound ring per concurrent exec client
EXEC_RX_READ_HEADROOM :: EXEC_HEADER_SIZE + EXEC_MAX_PAYLOAD + 8192

Exec_Slot_State :: enum u8 {
	Free     = 0,
	Active   = 1,
	Draining = 2,
}

Exec_Bridge_Slot :: struct {
	state:         Exec_Slot_State,
	fd:            posix.FD,
	session_id:    u32,
	started:       bool,
	guest_exited:  bool,
	client_eof:    bool,
	abort_pending: bool,
	out_head:      int,
	out_count:     int,
}

// Pre-allocated flat DoD runtime owned by the Exec_Bridge thread (zero heap allocations on hot path).
Exec_Bridge_Runtime :: struct {
	slots:        #soa[EXEC_MAX_SESSIONS]Exec_Bridge_Slot,
	slot_parsers: [EXEC_MAX_SESSIONS]Exec_Fixed_Parser,
	slot_out_buf: [EXEC_MAX_SESSIONS][EXEC_SLOT_OUT_CAP]u8,
	rx_buf:       [EXEC_RX_RING_CAP]u8,
	rx_head:      int,
	rx_count:     int,
	local_tx:     [EXEC_TX_RING_CAP]u8,
	guest_parser: Exec_Fixed_Parser,
	guest_resyncing: bool,
	resync_win:      [EXEC_HEADER_SIZE]u8,
	resync_len:      int,
}

Snapshot_Req_Fn :: #type proc(ctx: rawptr, req_payload: []u8, resp_payload: ^[dynamic]u8)

// Optional callback interface for multiplexing in-VM /var/run/docker.sock frames
// over UART2 without coupling src/vmm to HTTP or Docker API logic.
// Zero resources are allocated when `on_frame == nil`.
Docker_Sock_Cancel_Fn :: #type proc(cancel_ctx: rawptr) -> bool
Docker_Sock_Send_Fn :: #type proc(
	bridge_ctx: rawptr,
	msg_type: Exec_Msg_Type,
	conn_id: u32,
	payload: []u8,
	cancel_fn: Docker_Sock_Cancel_Fn = nil,
	cancel_ctx: rawptr = nil,
) -> bool

Exec_Peer_Auth_Fn :: #type proc(fd: posix.FD) -> bool

Docker_Sock_Handler :: struct {
	ctx:      rawptr,
	on_frame: proc(ctx: rawptr, msg_type: Exec_Msg_Type, conn_id: u32, payload: []u8, send_fn: Docker_Sock_Send_Fn, send_ctx: rawptr),
	on_close: proc(ctx: rawptr),
}

Exec_Bridge :: struct {
	sock_path:      string,
	listen_fd:      posix.FD,
	wake_pipe:      [2]posix.FD,

	uart2:          ^device.PL011,
	uart_mu:        ^sync.Mutex,
	vcpu:           hv.VCPU,
	// Optional POSIX pipe transport (used by Virtualization.framework hvc2). When >= 0, bypasses uart2/vcpu.
	guest_tx_fd:    posix.FD,
	host_rx_fd:     posix.FD,
	wake_requested: ^bool,
	guest_ready:    ^bool,

	on_snapshot_req: Snapshot_Req_Fn,
	snapshot_ctx:    rawptr,

	docker_handler:  Docker_Sock_Handler,
	docker_rx_mu:    sync.Mutex,
	docker_rx_buf:   [dynamic]u8,
	docker_rx_off:   int,

	tx_mu:            sync.Mutex,
	tx_ring:          []u8,
	tx_head:          int,
	tx_count:         int,
	tx_overrun:       bool,
	tx_dropped_bytes: u64,

	peer_auth_fn:     Exec_Peer_Auth_Fn,

	stop:           bool,
	started:        bool,
	th:             ^thread.Thread,
}

DOCKER_BRIDGE_CHUNK_SIZE :: 16384
DOCKER_BRIDGE_MAX_QUEUED :: 512 * 1024

// Thread-safe host->guest frame sender passed to `Docker_Sock_Handler.on_frame`.
// Automatically splits payloads larger than DOCKER_BRIDGE_CHUNK_SIZE into framed chunks.
exec_bridge_docker_send :: proc(
	bridge_ctx: rawptr,
	msg_type: Exec_Msg_Type,
	conn_id: u32,
	payload: []u8,
	cancel_fn: Docker_Sock_Cancel_Fn = nil,
	cancel_ctx: rawptr = nil,
) -> bool {
	b := (^Exec_Bridge)(bridge_ctx)
	if b == nil || !b.started || sync.atomic_load(&b.stop) {
		return false
	}
	if cancel_fn != nil && cancel_fn(cancel_ctx) {
		return false
	}

	off := 0
	for {
		if sync.atomic_load(&b.stop) || (cancel_fn != nil && cancel_fn(cancel_ctx)) {
			return false
		}
		rem := len(payload) - off
		chunk_len := min(rem, DOCKER_BRIDGE_CHUNK_SIZE)
		chunk := payload[off : off + chunk_len] if chunk_len > 0 else nil

		// Backpressure wait if outbound queue is temporarily full.
		enqueued := false
		for {
			if sync.atomic_load(&b.stop) || (cancel_fn != nil && cancel_fn(cancel_ctx)) {
				return false
			}
			sync.mutex_lock(&b.docker_rx_mu)
			queued := len(b.docker_rx_buf) - b.docker_rx_off
			if queued < DOCKER_BRIDGE_MAX_QUEUED {
				hdr: [EXEC_HEADER_SIZE]u8
				ok := exec_encode_header(&hdr, msg_type, len(chunk), conn_id)
				if ok {
					append(&b.docker_rx_buf, ..hdr[:])
					if len(chunk) > 0 {
						append(&b.docker_rx_buf, ..chunk)
					}
				}
				sync.mutex_unlock(&b.docker_rx_mu)
				if !ok {
					return false
				}
				if b.wake_pipe[1] >= 0 {
					w: u8 = 'D'
					_ = posix.write(b.wake_pipe[1], &w, 1)
				}
				enqueued = true
				break
			}
			sync.mutex_unlock(&b.docker_rx_mu)
			time.sleep(2 * time.Millisecond)
		}
		if !enqueued {
			return false
		}

		off += chunk_len
		if off >= len(payload) {
			break
		}
	}
	return !sync.atomic_load(&b.stop)
}

// Called from vCPU thread under uart_mu whenever guest writes a byte to ttyAMA2.
// Never blocks and performs zero heap allocations: writes into pre-allocated tx_ring.
exec_uart_on_tx :: proc(ctx: rawptr, ch: u8) {
	b := (^Exec_Bridge)(ctx)
	if b == nil || !b.started {
		return
	}
	sync.mutex_lock(&b.tx_mu)
	was_empty := b.tx_count == 0
	was_overrun := b.tx_overrun
	cap_len := len(b.tx_ring)
	if cap_len > 0 && b.tx_count < cap_len {
		tail := (b.tx_head + b.tx_count) & (cap_len - 1)
		b.tx_ring[tail] = ch
		b.tx_count += 1
	} else if cap_len > 0 {
		b.tx_overrun = true
		b.tx_dropped_bytes += 1
	}
	need_wake := was_empty || (b.tx_count == cap_len / 2) || (b.tx_overrun && !was_overrun)
	sync.mutex_unlock(&b.tx_mu)
	if need_wake && b.wake_pipe[1] >= 0 {
		w: u8 = 'T'
		_ = posix.write(b.wake_pipe[1], &w, 1)
	}
}

@(private)
exec_ring_push_slice :: proc(buf: []u8, head: ^int, count: ^int, src: []u8) -> bool {
	cap_len := len(buf)
	if len(src) > cap_len - count^ {
		return false
	}
	if len(src) == 0 {
		return true
	}
	mask := cap_len - 1
	tail := (head^ + count^) & mask
	first := min(len(src), cap_len - tail)
	copy(buf[tail : tail + first], src[:first])
	if first < len(src) {
		copy(buf[0 : len(src) - first], src[first:])
	}
	count^ += len(src)
	return true
}

@(private)
exec_ring_push_frame :: proc(
	buf: []u8,
	head: ^int,
	count: ^int,
	msg_type: Exec_Msg_Type,
	payload: []u8,
	session_id: u32,
	flags: u8 = 0,
) -> bool {
	total := EXEC_HEADER_SIZE + len(payload)
	if total > len(buf) - count^ {
		return false
	}
	hdr: [EXEC_HEADER_SIZE]u8
	if !exec_encode_header(&hdr, msg_type, len(payload), session_id, flags) {
		return false
	}
	_ = exec_ring_push_slice(buf, head, count, hdr[:])
	if len(payload) > 0 {
		_ = exec_ring_push_slice(buf, head, count, payload)
	}
	return true
}

@(private)
exec_bridge_try_push_abort :: proc(rt: ^Exec_Bridge_Runtime, session_id: u32) -> bool {
	needed := EXEC_HEADER_SIZE + (EXEC_HEADER_SIZE + 4)
	if EXEC_RX_RING_CAP - rt.rx_count < needed {
		return false
	}
	_ = exec_ring_push_frame(rt.rx_buf[:], &rt.rx_head, &rt.rx_count, .Stdin_EOF, nil, session_id)
	sig_pl: [4]u8
	endian.put_u32(sig_pl[0:4], .Little, u32(posix.Signal.SIGKILL))
	_ = exec_ring_push_frame(rt.rx_buf[:], &rt.rx_head, &rt.rx_count, .Signal, sig_pl[:], session_id)
	return true
}

@(private)
exec_bridge_find_slot_by_session :: proc(rt: ^Exec_Bridge_Runtime, session_id: u32) -> int {
	if session_id == 0 {
		return -1
	}
	for i in 0 ..< EXEC_MAX_SESSIONS {
		if rt.slots[i].state != .Free && rt.slots[i].session_id == session_id {
			return i
		}
	}
	return -1
}

@(private)
exec_bridge_find_free_slot :: proc(rt: ^Exec_Bridge_Runtime) -> int {
	for i in 0 ..< EXEC_MAX_SESSIONS {
		if rt.slots[i].state == .Free {
			return i
		}
	}
	return -1
}

@(private)
exec_bridge_release_slot :: proc(rt: ^Exec_Bridge_Runtime, idx: int) {
	if rt.slots[idx].fd >= 0 {
		posix.close(rt.slots[idx].fd)
	}
	rt.slots[idx] = Exec_Bridge_Slot{
		state = .Free,
		fd    = -1,
	}
	exec_fixed_parser_reset(&rt.slot_parsers[idx])
}

@(private)
exec_bridge_abort_slot :: proc(rt: ^Exec_Bridge_Runtime, idx: int) {
	if rt.slots[idx].fd >= 0 {
		posix.close(rt.slots[idx].fd)
		rt.slots[idx].fd = -1
	}
	rt.slots[idx].out_head = 0
	rt.slots[idx].out_count = 0
	exec_fixed_parser_reset(&rt.slot_parsers[idx])
	if rt.slots[idx].started && !rt.slots[idx].guest_exited {
		rt.slots[idx].state = .Draining
		rt.slots[idx].abort_pending = !exec_bridge_try_push_abort(rt, rt.slots[idx].session_id)
	} else {
		rt.slots[idx] = Exec_Bridge_Slot{state = .Free, fd = -1}
	}
}

@(private)
exec_bridge_flush_slot_out :: proc(rt: ^Exec_Bridge_Runtime, idx: int) -> bool {
	if rt.slots[idx].state != .Active || rt.slots[idx].fd < 0 {
		return false
	}
	for rt.slots[idx].out_count > 0 {
		head := rt.slots[idx].out_head
		contig := min(rt.slots[idx].out_count, EXEC_SLOT_OUT_CAP - head)
		n := posix.write(rt.slots[idx].fd, &rt.slot_out_buf[idx][head], c.size_t(contig))
		if n > 0 {
			rt.slots[idx].out_head = (head + int(n)) & (EXEC_SLOT_OUT_CAP - 1)
			rt.slots[idx].out_count -= int(n)
			if rt.slots[idx].out_count == 0 {
				rt.slots[idx].out_head = 0
			}
			continue
		}
		err := posix.errno()
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN || err == .EWOULDBLOCK {
			return true
		}
		// Client write failed (broken pipe / disconnected).
		exec_bridge_abort_slot(rt, idx)
		return false
	}
	return true
}

// Waits briefly for a temporarily full client socket to become writable so bursty
// multi-MB binary streams (e.g. `dokar cp`) apply clean backpressure instead of aborting.
@(private)
exec_bridge_flush_slot_out_wait :: proc(rt: ^Exec_Bridge_Runtime, idx: int, needed: int, max_wait_ms := 500) -> bool {
	if !exec_bridge_flush_slot_out(rt, idx) {
		return false
	}
	if EXEC_SLOT_OUT_CAP - rt.slots[idx].out_count >= needed {
		return true
	}
	start := time.tick_now()
	for rt.slots[idx].state == .Active && rt.slots[idx].fd >= 0 {
		elapsed_ms := time.duration_nanoseconds(time.tick_since(start)) / 1_000_000
		if elapsed_ms >= i64(max_wait_ms) {
			return false
		}
		pfd := posix.pollfd{fd = rt.slots[idx].fd, events = {.OUT}}
		pr := posix.poll(&pfd, 1, 20)
		if pr > 0 {
			if !exec_bridge_flush_slot_out(rt, idx) {
				return false
			}
			if EXEC_SLOT_OUT_CAP - rt.slots[idx].out_count >= needed {
				return true
			}
		}
	}
	return false
}

@(private)
exec_bridge_fail_guest_protocol_mismatch :: proc(rt: ^Exec_Bridge_Runtime) {
	err_msg := "guest exec protocol mismatch (container may be running a stale initramfs.cpio; rebuild/reinstall or restart container)"
	exit_pl: [4]u8
	endian.put_u32(exit_pl[0:4], .Little, u32(125))

	for i in 0 ..< EXEC_MAX_SESSIONS {
		if rt.slots[i].state == .Draining {
			exec_bridge_release_slot(rt, i)
			continue
		}
		if rt.slots[i].state != .Active || !rt.slots[i].started || rt.slots[i].guest_exited {
			continue
		}
		sid := rt.slots[i].session_id
		rt.slots[i].guest_exited = true
		_ = exec_ring_push_frame(
			rt.slot_out_buf[i][:],
			&rt.slots[i].out_head,
			&rt.slots[i].out_count,
			.Error,
			transmute([]u8)err_msg,
			sid,
		)
		_ = exec_ring_push_frame(
			rt.slot_out_buf[i][:],
			&rt.slots[i].out_head,
			&rt.slots[i].out_count,
			.Exit,
			exit_pl[:],
			sid,
		)
		_ = exec_bridge_flush_slot_out(rt, i)
	}
}

@(private)
exec_client_msg_type_allowed :: proc(msg_type: Exec_Msg_Type) -> bool {
	#partial switch msg_type {
	case .Start, .Stdin, .Stdin_EOF, .Winch, .Signal, .Pids_Req, .Snapshot_Create:
		return true
	}
	return false
}

@(private)
exec_bridge_peer_authorized :: proc(cfd: posix.FD) -> bool {
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		peer_uid: posix.uid_t
		peer_gid: posix.gid_t
		if getpeereid(cfd, &peer_uid, &peer_gid) != 0 {
			return false
		}
		return peer_uid == posix.geteuid()
	} else {
		return true
	}
}

@(private)
exec_bridge_is_valid_resync_header :: proc(b: ^Exec_Bridge, rt: ^Exec_Bridge_Runtime, hdr: ^[EXEC_HEADER_SIZE]u8) -> bool {
	if hdr[0] != EXEC_MAGIC_0 || hdr[1] != EXEC_MAGIC_1 || hdr[3] != 0 {
		return false
	}
	mtype := Exec_Msg_Type(hdr[2])
	sid, _ := endian.get_u32(hdr[4:8], .Little)
	plen, _ := endian.get_u32(hdr[8:12], .Little)
	if sid == 0 || plen > EXEC_MAX_PAYLOAD {
		return false
	}
	#partial switch mtype {
	case .Stdout, .Stderr, .Error:
		return exec_bridge_find_slot_by_session(rt, sid) >= 0
	case .Exit:
		return plen == 4 && exec_bridge_find_slot_by_session(rt, sid) >= 0
	case .Pids_Resp:
		return plen == EXEC_PIDS_RESP_PAYLOAD_SIZE && exec_bridge_find_slot_by_session(rt, sid) >= 0
	case .Docker_Open, .Docker_EOF, .Docker_Close:
		return plen == 0 && b.docker_handler.on_frame != nil
	case .Docker_Data:
		return b.docker_handler.on_frame != nil
	}
	return false
}

@(private)
exec_bridge_dispatch_guest_frame :: proc(b: ^Exec_Bridge, rt: ^Exec_Bridge_Runtime, frame: Exec_Frame) {
	if frame.msg_type == .Docker_Open ||
	   frame.msg_type == .Docker_Data ||
	   frame.msg_type == .Docker_EOF ||
	   frame.msg_type == .Docker_Close {
		if b.docker_handler.on_frame != nil {
			b.docker_handler.on_frame(b.docker_handler.ctx, frame.msg_type, frame.session_id, frame.payload, exec_bridge_docker_send, b)
		}
		return
	}

	slot_idx := exec_bridge_find_slot_by_session(rt, frame.session_id)
	if slot_idx < 0 {
		return
	}
	if rt.slots[slot_idx].state == .Draining {
		if frame.msg_type == .Exit {
			exec_bridge_release_slot(rt, slot_idx)
		}
		return
	}
	// Active client slot: route frame to its dedicated outbound ring.
	if frame.msg_type == .Exit || frame.msg_type == .Pids_Resp {
		rt.slots[slot_idx].guest_exited = true
	}
	pushed := exec_ring_push_frame(
		rt.slot_out_buf[slot_idx][:],
		&rt.slots[slot_idx].out_head,
		&rt.slots[slot_idx].out_count,
		frame.msg_type,
		frame.payload,
		frame.session_id,
		frame.flags,
	)
	if !pushed {
		// Apply brief write backpressure before declaring client wedged.
		needed := EXEC_HEADER_SIZE + len(frame.payload)
		if exec_bridge_flush_slot_out_wait(rt, slot_idx, needed) {
			pushed = exec_ring_push_frame(
				rt.slot_out_buf[slot_idx][:],
				&rt.slots[slot_idx].out_head,
				&rt.slots[slot_idx].out_count,
				frame.msg_type,
				frame.payload,
				frame.session_id,
				frame.flags,
			)
		}
		if !pushed && rt.slots[slot_idx].state == .Active {
			exec_bridge_abort_slot(rt, slot_idx)
		}
	}
}

@(private)
exec_bridge_process_tx_bytes :: proc(b: ^Exec_Bridge, rt: ^Exec_Bridge_Runtime, data: []u8, had_overrun: bool) {
	pos := 0
	for pos < len(data) {
		if rt.guest_resyncing {
			ch := data[pos]
			pos += 1
			if rt.resync_len < EXEC_HEADER_SIZE {
				rt.resync_win[rt.resync_len] = ch
				rt.resync_len += 1
			} else {
				copy(rt.resync_win[:EXEC_HEADER_SIZE - 1], rt.resync_win[1:])
				rt.resync_win[EXEC_HEADER_SIZE - 1] = ch
			}
			if rt.resync_len == EXEC_HEADER_SIZE && exec_bridge_is_valid_resync_header(b, rt, &rt.resync_win) {
				exec_fixed_parser_reset(&rt.guest_parser)
				_, frame, st := exec_fixed_parser_feed(&rt.guest_parser, rt.resync_win[:])
				rt.resync_len = 0
				rt.guest_resyncing = false
				if st == .Frame_Ready {
					exec_bridge_dispatch_guest_frame(b, rt, frame)
				}
			}
			continue
		}

		consumed, frame, st := exec_fixed_parser_feed(&rt.guest_parser, data[pos:])
		if consumed == 0 {
			break
		}
		pos += consumed
		if st == .Protocol_Error {
			exec_fixed_parser_reset(&rt.guest_parser)
			exec_bridge_fail_guest_protocol_mismatch(rt)
			// Discard the rest of this corrupted burst so trailing bytes from a
			// legacy header format (e.g. 8-byte EXEC_MSG_EXIT) cannot wedge the parser.
			break
		}
		if st != .Frame_Ready {
			continue
		}
		exec_bridge_dispatch_guest_frame(b, rt, frame)
	}

	if had_overrun {
		// Bytes were dropped immediately after `data`: discard any truncated
		// partial frame so subsequent bytes cannot splice into its payload,
		// and resync onto the next valid frame header without tearing down
		// unrelated active sessions.
		exec_fixed_parser_reset(&rt.guest_parser)
		rt.resync_len = 0
		rt.guest_resyncing = true
	}
}

@(private)
exec_bridge_proc :: proc(t: ^thread.Thread) {
	b := (^Exec_Bridge)(t.data)

	rt := new(Exec_Bridge_Runtime)
	defer free(rt)
	for i in 0 ..< EXEC_MAX_SESSIONS {
		rt.slots[i].fd = -1
	}

	next_session_id: u32 = 1
	drain_buf: [64]u8
	read_buf: [4096]u8
	guest_tx_eof := false

	for !sync.atomic_load(&b.stop) {
		// 0. Retry any deferred abort frames when RX ring has room.
		for i in 0 ..< EXEC_MAX_SESSIONS {
			if rt.slots[i].state == .Draining && rt.slots[i].abort_pending {
				if exec_bridge_try_push_abort(rt, rt.slots[i].session_id) {
					rt.slots[i].abort_pending = false
				}
			}
		}

		// 1. Drain guest TX bytes (ttyAMA2 ring or VZ hvc2 pipe -> host per-session client sockets).
		if b.guest_tx_fd >= 0 {
			if !guest_tx_eof {
				for chunk := 0; chunk < 16; chunk += 1 {
					n := posix.read(b.guest_tx_fd, &read_buf[0], len(read_buf))
					if n > 0 {
						exec_bridge_process_tx_bytes(b, rt, read_buf[:int(n)], false)
						continue
					}
					if n == 0 {
						guest_tx_eof = true
					} else {
						err := posix.errno()
						if err == .EINTR {
							continue
						}
						if err != .EAGAIN && err != .EWOULDBLOCK {
							guest_tx_eof = true
						}
					}
					break
				}
			}
		} else {
			n_tx := 0
			had_overrun := false
			sync.mutex_lock(&b.tx_mu)
			if b.tx_count > 0 && len(b.tx_ring) > 0 {
				cap_len := len(b.tx_ring)
				first := min(b.tx_count, cap_len - b.tx_head)
				copy(rt.local_tx[0:first], b.tx_ring[b.tx_head : b.tx_head + first])
				if first < b.tx_count {
					rem := b.tx_count - first
					copy(rt.local_tx[first : first + rem], b.tx_ring[0:rem])
				}
				n_tx = b.tx_count
				b.tx_head = 0
				b.tx_count = 0
			}
			had_overrun = b.tx_overrun
			b.tx_overrun = false
			sync.mutex_unlock(&b.tx_mu)

			if n_tx > 0 || had_overrun {
				exec_bridge_process_tx_bytes(b, rt, rt.local_tx[:n_tx], had_overrun)
			}
		}

		// 2. Flush queued guest->host frames to every active client socket.
		for i in 0 ..< EXEC_MAX_SESSIONS {
			if rt.slots[i].state != .Active {
				continue
			}
			if rt.slots[i].out_count > 0 {
				_ = exec_bridge_flush_slot_out(rt, i)
			}
			if rt.slots[i].state == .Active && rt.slots[i].client_eof && rt.slots[i].guest_exited && rt.slots[i].out_count == 0 {
				exec_bridge_release_slot(rt, i)
			}
		}

		// 2b. Drain any queued Docker API host->guest frames into rt.rx_buf.
		rx_backpressure := false
		if b.docker_handler.on_frame != nil {
			sync.mutex_lock(&b.docker_rx_mu)
			avail := len(b.docker_rx_buf) - b.docker_rx_off
			if avail > 0 {
				room := EXEC_RX_RING_CAP - rt.rx_count
				take := min(avail, room)
				if take > 0 {
					_ = exec_ring_push_slice(rt.rx_buf[:], &rt.rx_head, &rt.rx_count, b.docker_rx_buf[b.docker_rx_off : b.docker_rx_off + take])
					b.docker_rx_off += take
				}
				if b.docker_rx_off >= len(b.docker_rx_buf) {
					clear(&b.docker_rx_buf)
					b.docker_rx_off = 0
				} else {
					if b.docker_rx_off > 65536 {
						rem := len(b.docker_rx_buf) - b.docker_rx_off
						copy(b.docker_rx_buf[:rem], b.docker_rx_buf[b.docker_rx_off:])
						resize(&b.docker_rx_buf, rem)
						b.docker_rx_off = 0
					}
					rx_backpressure = true
				}
			}
			sync.mutex_unlock(&b.docker_rx_mu)
		}

		// 3. Push queued host->guest bytes into UART2 RX FIFO or VZ hvc2 pipe once guest_ready is true.
		host_rx_wait_out := false
		if rt.rx_count > 0 {
			if sync.atomic_load(b.guest_ready) {
				if b.host_rx_fd >= 0 {
					for rt.rx_count > 0 {
						contig := min(rt.rx_count, EXEC_RX_RING_CAP - rt.rx_head)
						n := posix.write(b.host_rx_fd, &rt.rx_buf[rt.rx_head], c.size_t(contig))
						if n > 0 {
							rt.rx_head = (rt.rx_head + int(n)) & (EXEC_RX_RING_CAP - 1)
							rt.rx_count -= int(n)
							if rt.rx_count == 0 {
								rt.rx_head = 0
							}
							continue
						}
						if n < 0 {
							err := posix.errno()
							if err == .EINTR {
								continue
							}
							if err == .EAGAIN || err == .EWOULDBLOCK {
								host_rx_wait_out = true
								break
							}
						}
						break
					}
				} else if b.uart2 != nil {
					total_pushed := 0
					sync.mutex_lock(b.uart_mu)
					for rt.rx_count > 0 {
						space := device.pl011_rx_space(b.uart2)
						if space <= 0 {
							break
						}
						contig := min(rt.rx_count, EXEC_RX_RING_CAP - rt.rx_head)
						take := min(contig, space)
						pushed := device.pl011_push_rx_slice(b.uart2, rt.rx_buf[rt.rx_head : rt.rx_head + take])
						if pushed <= 0 {
							break
						}
						rt.rx_head = (rt.rx_head + pushed) & (EXEC_RX_RING_CAP - 1)
						rt.rx_count -= pushed
						total_pushed += pushed
						if rt.rx_count == 0 {
							rt.rx_head = 0
						}
					}
					sync.mutex_unlock(b.uart_mu)
					if total_pushed > 0 {
						sync.atomic_store(b.wake_requested, true)
						if b.vcpu != 0 {
							v := b.vcpu
							_ = hv.hv_vcpus_exit(&v, 1)
						}
					}
					if rt.rx_count > 0 {
						rx_backpressure = true
					}
				}
			} else {
				rx_backpressure = true
			}
		}

		if sync.atomic_load(&b.stop) {
			break
		}

		// 4. Sleep in poll() across wake_pipe, listen_fd (if slot free), and all active client sockets.
		pfds: [4 + EXEC_MAX_SESSIONS]posix.pollfd
		slot_pfd_idx: [EXEC_MAX_SESSIONS]int
		nfds := 0
		wake_idx := nfds
		pfds[nfds] = posix.pollfd{fd = b.wake_pipe[0], events = {.IN}}
		nfds += 1

		if b.guest_tx_fd >= 0 && !guest_tx_eof {
			pfds[nfds] = posix.pollfd{fd = b.guest_tx_fd, events = {.IN}}
			nfds += 1
		}

		if b.host_rx_fd >= 0 && host_rx_wait_out {
			pfds[nfds] = posix.pollfd{fd = b.host_rx_fd, events = {.OUT}}
			nfds += 1
		}

		listen_idx := -1
		if b.listen_fd >= 0 && exec_bridge_find_free_slot(rt) >= 0 {
			listen_idx = nfds
			pfds[nfds] = posix.pollfd{fd = b.listen_fd, events = {.IN}}
			nfds += 1
		}

		rx_free := EXEC_RX_RING_CAP - rt.rx_count
		for i in 0 ..< EXEC_MAX_SESSIONS {
			slot_pfd_idx[i] = -1
			if rt.slots[i].state != .Active || rt.slots[i].fd < 0 {
				continue
			}
			evs: posix.Poll_Event
			if !rt.slots[i].client_eof {
				if rt.slots[i].guest_exited || rx_free >= EXEC_RX_READ_HEADROOM {
					evs += {.IN}
				}
			}
			if rt.slots[i].out_count > 0 {
				evs += {.OUT}
			}
			if evs != {} {
				slot_pfd_idx[i] = nfds
				pfds[nfds] = posix.pollfd{fd = rt.slots[i].fd, events = evs}
				nfds += 1
			}
		}

		timeout_ms: c.int = 2 if rx_backpressure else -1
		pr := posix.poll(&pfds[0], posix.nfds_t(nfds), timeout_ms)
		if pr < 0 {
			continue
		}

		wrev := pfds[wake_idx].revents
		if .IN in wrev {
			for posix.read(b.wake_pipe[0], &drain_buf[0], len(drain_buf)) > 0 {}
		} else if (.HUP in wrev) || (.ERR in wrev) || (.NVAL in wrev) {
			break
		}

		if listen_idx >= 0 && (.IN in pfds[listen_idx].revents) {
			for {
				free_idx := exec_bridge_find_free_slot(rt)
				if free_idx < 0 {
					break
				}
				cfd := posix.accept(b.listen_fd, nil, nil)
				if cfd < 0 {
					break
				}
				auth_ok := b.peer_auth_fn(cfd) if b.peer_auth_fn != nil else exec_bridge_peer_authorized(cfd)
				if !auth_ok {
					posix.close(cfd)
					continue
				}
				set_fd_nonblock(cfd)
				sid := next_session_id
				next_session_id += 1
				if next_session_id == 0 {
					next_session_id = 1
				}
				rt.slots[free_idx] = Exec_Bridge_Slot{
					state      = .Active,
					fd         = cfd,
					session_id = sid,
				}
				exec_fixed_parser_reset(&rt.slot_parsers[free_idx])
			}
		}

		for i in 0 ..< EXEC_MAX_SESSIONS {
			pidx := slot_pfd_idx[i]
			if pidx < 0 || rt.slots[i].state != .Active || rt.slots[i].fd < 0 {
				continue
			}
			rev := pfds[pidx].revents
			if .NVAL in rev {
				exec_bridge_abort_slot(rt, i)
				continue
			}
			if (.IN in rev) || (.HUP in rev) || (.ERR in rev) {
				if !rt.slots[i].guest_exited && (EXEC_RX_RING_CAP - rt.rx_count) < EXEC_RX_READ_HEADROOM {
					continue
				}
				n := posix.read(rt.slots[i].fd, &read_buf[0], len(read_buf))
				if n > 0 {
					if rt.slots[i].guest_exited {
						// Ignore stray trailing bytes after guest already exited.
						continue
					}
					pos := 0
					for pos < int(n) {
						cons, frame, st := exec_fixed_parser_feed(&rt.slot_parsers[i], read_buf[pos:int(n)])
						if cons <= 0 {
							break
						}
						pos += cons
						if st == .Protocol_Error {
							exec_bridge_abort_slot(rt, i)
							break
						}
						if st == .Frame_Ready {
							if !exec_client_msg_type_allowed(frame.msg_type) {
								exec_bridge_abort_slot(rt, i)
								break
							}
							if frame.msg_type == .Snapshot_Create {
								resp_pl := make([dynamic]u8, 0, 128)
								if b.on_snapshot_req != nil {
									b.on_snapshot_req(b.snapshot_ctx, frame.payload, &resp_pl)
								} else {
									_ = exec_encode_snapshot_res_payload(&resp_pl, Snapshot_IPC_Result{
										ok      = false,
										err_msg = "live snapshot capture is not enabled on this container",
									})
								}
								_ = exec_ring_push_frame(
									rt.slot_out_buf[i][:],
									&rt.slots[i].out_head,
									&rt.slots[i].out_count,
									.Snapshot_Result,
									resp_pl[:],
									frame.session_id,
								)
								delete(resp_pl)
								rt.slots[i].guest_exited = true
								_ = exec_bridge_flush_slot_out(rt, i)
								continue
							}
							if frame.msg_type == .Start {
								rt.slots[i].started = true
							}
							_ = exec_ring_push_frame(
								rt.rx_buf[:],
								&rt.rx_head,
								&rt.rx_count,
								frame.msg_type,
								frame.payload,
								rt.slots[i].session_id,
								frame.flags,
							)
						}
					}
				} else if n == 0 {
					rt.slots[i].client_eof = true
					if rt.slots[i].started && !rt.slots[i].guest_exited {
						exec_bridge_abort_slot(rt, i)
					} else if !rt.slots[i].started || rt.slots[i].out_count == 0 {
						exec_bridge_release_slot(rt, i)
					}
				} else {
					err := posix.errno()
					if err != .EINTR && err != .EAGAIN && err != .EWOULDBLOCK {
						exec_bridge_abort_slot(rt, i)
					}
				}
			}
		}
	}

	for i in 0 ..< EXEC_MAX_SESSIONS {
		if rt.slots[i].fd >= 0 {
			posix.close(rt.slots[i].fd)
			rt.slots[i].fd = -1
		}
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
	docker_handler: Docker_Sock_Handler = {},
	guest_tx_fd: posix.FD = -1,
	host_rx_fd: posix.FD = -1,
) -> bool {
	b^ = Exec_Bridge{
		listen_fd      = -1,
		wake_pipe      = {-1, -1},
		uart2          = uart2,
		uart_mu        = uart_mu,
		vcpu           = vcpu,
		guest_tx_fd    = guest_tx_fd,
		host_rx_fd     = host_rx_fd,
		wake_requested = wake_requested,
		guest_ready    = guest_ready,
		docker_handler = docker_handler,
	}
	has_exec_sock := len(sock_path) > 0
	has_docker := docker_handler.on_frame != nil
	if !has_exec_sock && !has_docker {
		return false
	}

	lfd := posix.FD(-1)
	if has_exec_sock {
		addr: posix.sockaddr_un
		if len(sock_path) >= len(addr.sun_path) {
			return false
		}

		if slash := strings.last_index_byte(sock_path, '/'); slash > 0 {
			parent := sock_path[:slash]
			if !ensure_dir_all(parent) {
				return false
			}
			is_shared_tmp := parent == "/tmp" || parent == "/private/tmp" || parent == "/var/tmp" || parent == "/private/var/tmp"
			if !is_shared_tmp {
				cparent := strings.clone_to_cstring(parent, context.temp_allocator)
				defer delete(cparent, context.temp_allocator)
				pst: posix.stat_t
				if posix.lstat(cparent, &pst) != .OK || !posix.S_ISDIR(pst.st_mode) {
					return false
				}
				if pst.st_uid != posix.geteuid() {
					return false
				}
				if posix.chmod(cparent, {.IRUSR, .IWUSR, .IXUSR}) != .OK {
					return false
				}
			}
		}
		_ = os.remove(sock_path)

		lfd = posix.socket(.UNIX, .STREAM)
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
		csock := strings.clone_to_cstring(sock_path, context.temp_allocator)
		defer delete(csock, context.temp_allocator)
		if posix.chmod(csock, {.IRUSR, .IWUSR}) != .OK {
			posix.close(lfd)
			_ = os.remove(sock_path)
			return false
		}
		if posix.listen(lfd, 32) != .OK {
			posix.close(lfd)
			_ = os.remove(sock_path)
			return false
		}
		set_fd_nonblock(lfd)
	}

	if posix.pipe(&b.wake_pipe) != .OK {
		if lfd >= 0 {
			posix.close(lfd)
			_ = os.remove(sock_path)
		}
		return false
	}
	set_fd_nonblock(b.wake_pipe[0])
	set_fd_nonblock(b.wake_pipe[1])

	b.listen_fd = lfd
	b.sock_path = strings.clone(sock_path) if has_exec_sock else ""
	b.tx_ring = make([]u8, EXEC_TX_RING_CAP)

	if register_signal && has_exec_sock {
		register_exec_sock_signal_cleanup(b.sock_path)
	}

	b.th = thread.create(exec_bridge_proc)
	if b.th == nil {
		if register_signal && has_exec_sock {
			unregister_exec_sock_signal_cleanup()
		}
		delete(b.tx_ring)
		delete(b.sock_path)
		posix.close(b.wake_pipe[0])
		posix.close(b.wake_pipe[1])
		if b.listen_fd >= 0 {
			posix.close(b.listen_fd)
			_ = os.remove(sock_path)
		}
		b^ = Exec_Bridge{listen_fd = -1, wake_pipe = {-1, -1}, guest_tx_fd = -1, host_rx_fd = -1}
		return false
	}
	b.th.data = b
	b.started = true
	thread.start(b.th)
	return true
}

// Starts Exec_Bridge wired directly to POSIX pipes (Virtualization.framework hvc2),
// reusing 100% of exec.sock session multiplexing and /var/run/docker.sock API proxying.
exec_bridge_start_pipes :: proc(
	b: ^Exec_Bridge,
	sock_path: string,
	guest_tx_fd: posix.FD,
	host_rx_fd: posix.FD,
	guest_ready: ^bool,
	register_signal := true,
	docker_handler: Docker_Sock_Handler = {},
) -> bool {
	if guest_tx_fd < 0 || host_rx_fd < 0 {
		return false
	}
	return exec_bridge_start(b, sock_path, nil, nil, 0, nil, guest_ready, register_signal, docker_handler, guest_tx_fd, host_rx_fd)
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
	if b.docker_handler.on_close != nil {
		b.docker_handler.on_close(b.docker_handler.ctx)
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
	delete(b.docker_rx_buf)
	b.docker_rx_buf = nil
	b.docker_rx_off = 0
	delete(b.tx_ring)
	b.tx_ring = nil
	b.tx_head = 0
	b.tx_count = 0
	b.tx_overrun = false
	b.tx_dropped_bytes = 0
	b.started = false
}

// On-demand client helper: queries current container PID/task count over exec.sock
// with a bounded non-blocking timeout (zero background polling or idle vCPU wakes).
exec_ipc_query_pids :: proc(
	sock_path: string,
	timeout_ms: int = 180,
	allocator := context.allocator,
) -> (pids: u64, ok: bool) {
	if len(sock_path) == 0 || timeout_ms <= 0 {
		return 0, false
	}

	addr: posix.sockaddr_un
	if len(sock_path) >= len(addr.sun_path) {
		return 0, false
	}

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return 0, false
	}
	defer posix.close(fd)
	set_fd_nonblock(fd)

	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(sock_path) {
		addr.sun_path[i] = c.char(sock_path[i])
	}
	addr.sun_path[len(sock_path)] = 0

	start_tick := time.tick_now()
	rem_timeout_ms :: proc(start: time.Tick, limit_ms: int) -> c.int {
		elapsed := int(time.duration_milliseconds(time.tick_since(start)))
		rem := limit_ms - elapsed
		return c.int(rem) if rem > 0 else 0
	}

	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		err := posix.errno()
		if err != .EINPROGRESS && err != .EAGAIN {
			return 0, false
		}
		rem := rem_timeout_ms(start_tick, timeout_ms)
		if rem <= 0 {
			return 0, false
		}
		pfd := posix.pollfd{fd = fd, events = {.OUT}}
		if posix.poll(&pfd, 1, rem) <= 0 || (.ERR in pfd.revents) || (.HUP in pfd.revents) || (.NVAL in pfd.revents) {
			return 0, false
		}
	}

	req_hdr: [EXEC_HEADER_SIZE]u8
	if !exec_encode_header(&req_hdr, .Pids_Req, 0, 1) {
		return 0, false
	}
	off := 0
	for off < len(req_hdr) {
		n := posix.write(fd, &req_hdr[off], c.size_t(len(req_hdr) - off))
		if n > 0 {
			off += int(n)
			continue
		}
		err := posix.errno()
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN || err == .EWOULDBLOCK {
			rem := rem_timeout_ms(start_tick, timeout_ms)
			if rem <= 0 {
				return 0, false
			}
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			if posix.poll(&pfd, 1, rem) <= 0 {
				return 0, false
			}
			continue
		}
		return 0, false
	}

	parser: Exec_Frame_Parser
	exec_parser_init(&parser, allocator)
	defer exec_parser_destroy(&parser)

	rbuf: [128]u8
	for {
		rem := rem_timeout_ms(start_tick, timeout_ms)
		if rem <= 0 {
			return 0, false
		}
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		pr := posix.poll(&pfd, 1, rem)
		if pr < 0 {
			if posix.errno() == .EINTR do continue
			return 0, false
		}
		if pr == 0 {
			return 0, false
		}
		n := posix.read(fd, &rbuf[0], len(rbuf))
		if n < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN || err == .EWOULDBLOCK do continue
			return 0, false
		}
		if n == 0 {
			return 0, false
		}
		for pos := 0; pos < int(n); {
			cons, frame, st := exec_parser_feed(&parser, rbuf[pos:int(n)])
			if cons <= 0 || st == .Protocol_Error {
				return 0, false
			}
			pos += cons
			if st == .Frame_Ready {
				if frame.msg_type == .Pids_Resp {
					return exec_decode_pids_resp(frame.payload)
				}
				if frame.msg_type == .Error || frame.msg_type == .Exit {
					return 0, false
				}
			}
		}
	}
}
