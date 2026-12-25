package vmm

import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import "../device"

@(test)
test_exec_proto_roundtrip_all_frame_types :: proc(t: ^testing.T) {
	req := Exec_Start_Request{
		use_tty    = true,
		stdin_open = true,
		has_uid    = true,
		has_gid    = true,
		detach     = false,
		rows       = 42,
		cols       = 132,
		uid        = 1000,
		gid        = 2000,
		user_spec  = "nobody:nogroup",
		workdir    = "/tmp/work",
		argv       = {"/bin/sh", "-c", "echo hi && id"},
		envs       = {"FOO=bar", "MULTI=a=b=c"},
	}

	payload := make([dynamic]u8)
	defer delete(payload)
	testing.expect(t, exec_encode_start_payload(&payload, req), "encode start payload")

	wire := make([dynamic]u8)
	defer delete(wire)
	testing.expect(t, exec_encode_frame(&wire, .Start, payload[:]), "encode Start frame")
	testing.expect(t, exec_encode_frame(&wire, .Stdin, transmute([]u8)string("hello stdin\n")), "encode Stdin frame")
	testing.expect(t, exec_encode_frame(&wire, .Stdin_EOF, nil), "encode Stdin_EOF frame")
	testing.expect(t, exec_encode_winch(&wire, 50, 120), "encode Winch frame")
	testing.expect(t, exec_encode_signal(&wire, 15), "encode Signal frame")
	testing.expect(t, exec_encode_exit(&wire, 42), "encode Exit frame")

	// Feed 1 byte at a time to exercise every partial header and partial payload boundary.
	parser: Exec_Frame_Parser
	exec_parser_init(&parser)
	defer exec_parser_destroy(&parser)

	got_frames := 0
	for i := 0; i < len(wire); {
		chunk := wire[i : i + 1]
		consumed, frame, st := exec_parser_feed(&parser, chunk)
		testing.expect(t, st != .Protocol_Error, "valid byte stream must not fail")
		testing.expect_value(t, consumed, 1)
		i += consumed
		if st != .Frame_Ready {
			continue
		}
		switch got_frames {
		case 0:
			testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Start)
			dec, dok := exec_decode_start_payload(frame.payload)
			defer exec_start_request_destroy(&dec)
			testing.expect(t, dok, "decode start payload")
			testing.expect_value(t, dec.use_tty, true)
			testing.expect_value(t, dec.stdin_open, true)
			testing.expect_value(t, dec.has_uid, true)
			testing.expect_value(t, dec.has_gid, true)
			testing.expect_value(t, dec.detach, false)
			testing.expect_value(t, dec.rows, u16(42))
			testing.expect_value(t, dec.cols, u16(132))
			testing.expect_value(t, dec.uid, u32(1000))
			testing.expect_value(t, dec.gid, u32(2000))
			testing.expect_value(t, dec.user_spec, "nobody:nogroup")
			testing.expect_value(t, dec.workdir, "/tmp/work")
			testing.expect_value(t, len(dec.argv), 3)
			if len(dec.argv) == 3 {
				testing.expect_value(t, dec.argv[0], "/bin/sh")
				testing.expect_value(t, dec.argv[1], "-c")
				testing.expect_value(t, dec.argv[2], "echo hi && id")
			}
			testing.expect_value(t, len(dec.envs), 2)
			if len(dec.envs) == 2 {
				testing.expect_value(t, dec.envs[0], "FOO=bar")
				testing.expect_value(t, dec.envs[1], "MULTI=a=b=c")
			}
		case 1:
			testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Stdin)
			testing.expect_value(t, string(frame.payload), "hello stdin\n")
		case 2:
			testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Stdin_EOF)
			testing.expect_value(t, len(frame.payload), 0)
		case 3:
			testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Winch)
			r, c, wok := exec_decode_winch(frame.payload)
			testing.expect(t, wok && r == 50 && c == 120, "decode winch")
		case 4:
			testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Signal)
			sig, sok := exec_decode_signal(frame.payload)
			testing.expect(t, sok && sig == 15, "decode signal")
		case 5:
			testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Exit)
			ec, eok := exec_decode_exit(frame.payload)
			testing.expect(t, eok && ec == 42, "decode exit")
		}
		got_frames += 1
	}
	testing.expect_value(t, got_frames, 6)
}

@(test)
test_exec_proto_large_payload_and_error_rejection :: proc(t: ^testing.T) {
	// 48 KiB binary payload fed in odd 137-byte chunks.
	big := make([]u8, 48 * 1024)
	defer delete(big)
	for i in 0 ..< len(big) {
		big[i] = u8((i * 37 + 13) & 0xFF)
	}

	wire := make([dynamic]u8)
	defer delete(wire)
	testing.expect(t, exec_encode_frame(&wire, .Stdout, big), "encode 48KiB stdout frame")

	parser: Exec_Frame_Parser
	exec_parser_init(&parser)
	defer exec_parser_destroy(&parser)

	got := false
	for pos := 0; pos < len(wire); {
		step := min(137, len(wire) - pos)
		consumed, frame, st := exec_parser_feed(&parser, wire[pos : pos + step])
		testing.expect(t, st != .Protocol_Error, "chunked large frame must parse cleanly")
		if consumed <= 0 {
			break
		}
		pos += consumed
		if st == .Frame_Ready {
			testing.expect_value(t, frame.msg_type, Exec_Msg_Type.Stdout)
			testing.expect(t, slice.equal(frame.payload, big), "48KiB payload byte-exact")
			got = true
		}
	}
	testing.expect(t, got, "received large frame")

	// Reject oversized payload > EXEC_MAX_PAYLOAD on encode.
	too_big := make([]u8, EXEC_MAX_PAYLOAD + 1)
	defer delete(too_big)
	testing.expect(t, !exec_encode_frame(&wire, .Stdout, too_big), "oversized payload rejected on encode")

	// Reject bad magic on decode.
	exec_parser_reset(&parser)
	bad_magic := [EXEC_HEADER_SIZE]u8{'X', 'Y', 1, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	_, _, bad_st := exec_parser_feed(&parser, bad_magic[:])
	testing.expect_value(t, bad_st, Exec_Parse_Result.Protocol_Error)
}

@(test)
test_exec_bridge_unix_socket_roundtrip_and_cleanup :: proc(t: ^testing.T) {
	sock_path := fmt.aprintf("/tmp/dokar_exec_bridge_test_%d_%d.sock", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove(sock_path)
		delete(sock_path)
	}

	uart2: device.PL011
	uart_mu: sync.Mutex
	wake_req := false
	guest_ready := true
	bridge: Exec_Bridge
	device.pl011_init(&uart2, exec_uart_on_tx, &bridge)

	ok_start := exec_bridge_start(&bridge, sock_path, &uart2, &uart_mu, 0, &wake_req, &guest_ready, false)
	testing.expect(t, ok_start, "exec_bridge_start succeeds")
	if !ok_start {
		return
	}

	// Connect a client Unix socket to sock_path.
	cfd := posix.socket(.UNIX, .STREAM)
	testing.expect(t, cfd >= 0, "create client unix socket")
	defer if cfd >= 0 do posix.close(cfd)

	addr: posix.sockaddr_un
	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(sock_path) {
		addr.sun_path[i] = c.char(sock_path[i])
	}
	testing.expect(t, posix.connect(cfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK, "connect to exec bridge")

	// Send an EXEC_START frame from client -> bridge -> uart2 RX FIFO.
	start_pl := make([dynamic]u8)
	defer delete(start_pl)
	_ = exec_encode_start_payload(&start_pl, Exec_Start_Request{argv = {"echo", "hi"}})
	wire_in := make([dynamic]u8)
	defer delete(wire_in)
	_ = exec_encode_frame(&wire_in, .Start, start_pl[:])
	nw := posix.write(cfd, raw_data(wire_in[:]), c.size_t(len(wire_in)))
	testing.expect_value(t, int(nw), len(wire_in))

	// Drain uart2 RX FIFO from simulated guest side and verify Start frame arrived with assigned session_id!
	got_guest := make([dynamic]u8)
	defer delete(got_guest)
	deadline := time.tick_now()
	for len(got_guest) < len(wire_in) {
		sync.mutex_lock(&uart_mu)
		for (device.pl011_read(&uart2, device.PL011_FR) & u64(device.PL011_FR_RXFE)) == 0 {
			b := u8(device.pl011_read(&uart2, device.PL011_DR) & 0xFF)
			append(&got_guest, b)
		}
		sync.mutex_unlock(&uart_mu)
		if len(got_guest) >= len(wire_in) || time.duration_milliseconds(time.tick_since(deadline)) > 2000 {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, len(got_guest), len(wire_in))

	gparser: Exec_Fixed_Parser
	cons_g, gframe, gst := exec_fixed_parser_feed(&gparser, got_guest[:])
	testing.expect_value(t, cons_g, len(wire_in))
	testing.expect_value(t, gst, Exec_Parse_Result.Frame_Ready)
	testing.expect_value(t, gframe.msg_type, Exec_Msg_Type.Start)
	testing.expect(t, gframe.session_id != 0, "bridge must assign non-zero session_id")
	testing.expect(t, slice.equal(gframe.payload, start_pl[:]), "start payload preserved byte-for-byte")
	sid := gframe.session_id

	// Simulate guest writing EXEC_STDOUT + EXEC_EXIT back through uart2 TX -> bridge -> client socket.
	wire_out := make([dynamic]u8)
	defer delete(wire_out)
	_ = exec_encode_frame(&wire_out, .Stdout, transmute([]u8)string("hello-from-guest\n"), 0, sid)
	_ = exec_encode_exit(&wire_out, 7, sid)
	sync.mutex_lock(&uart_mu)
	for b in wire_out {
		device.pl011_write(&uart2, device.PL011_DR, u64(b))
	}
	sync.mutex_unlock(&uart_mu)

	// Read frames back on client socket.
	parser: Exec_Frame_Parser
	exec_parser_init(&parser)
	defer exec_parser_destroy(&parser)
	got_stdout := ""
	defer delete(got_stdout)
	got_exit: i32 = -1
	rbuf: [256]u8
	for got_exit < 0 {
		pfd := posix.pollfd{fd = cfd, events = {.IN}}
		if posix.poll(&pfd, 1, 2000) <= 0 {
			break
		}
		nr := posix.read(cfd, &rbuf[0], len(rbuf))
		if nr <= 0 {
			break
		}
		for pos := 0; pos < int(nr); {
			cons, f, st := exec_parser_feed(&parser, rbuf[pos:int(nr)])
			if cons <= 0 || st == .Protocol_Error do break
			pos += cons
			if st == .Frame_Ready {
				if f.msg_type == .Stdout {
					got_stdout = fmt.aprintf("%s%s", got_stdout, string(f.payload))
				} else if f.msg_type == .Exit {
					got_exit, _ = exec_decode_exit(f.payload)
				}
			}
		}
	}
	testing.expect_value(t, got_stdout, "hello-from-guest\n")
	testing.expect_value(t, got_exit, i32(7))

	exec_bridge_stop(&bridge)
	testing.expect(t, !os.is_file(sock_path), "exec_bridge_stop unlinks socket cleanly")
}

@(test)
test_exec_proto_multiplexed_session_ids_and_fixed_parser :: proc(t: ^testing.T) {
	wire := make([dynamic]u8)
	defer delete(wire)

	testing.expect(t, exec_encode_frame(&wire, .Stdin, transmute([]u8)string("alpha"), 0, 101))
	testing.expect(t, exec_encode_frame(&wire, .Stdout, transmute([]u8)string("beta"), 0, 202))
	testing.expect(t, exec_encode_winch(&wire, 30, 100, 303))
	testing.expect(t, exec_encode_signal(&wire, 2, 404))
	testing.expect(t, exec_encode_exit(&wire, 17, 505))

	// Verify fixed-buffer encoder matches dynamic encoder.
	fixed_buf: [64]u8
	w_len, w_ok := exec_encode_frame_into(fixed_buf[:], .Stderr, transmute([]u8)string("err!"), 606, 0)
	testing.expect(t, w_ok && w_len == EXEC_HEADER_SIZE + 4)
	append(&wire, ..fixed_buf[:w_len])

	fp: Exec_Fixed_Parser
	got := 0
	for i := 0; i < len(wire); {
		cons, f, st := exec_fixed_parser_feed(&fp, wire[i : i + 1])
		testing.expect(t, st != .Protocol_Error, "fixed parser must accept valid multiplexed frames")
		testing.expect_value(t, cons, 1)
		i += cons
		if st != .Frame_Ready do continue
		switch got {
		case 0:
			testing.expect_value(t, f.msg_type, Exec_Msg_Type.Stdin)
			testing.expect_value(t, f.session_id, u32(101))
			testing.expect_value(t, string(f.payload), "alpha")
		case 1:
			testing.expect_value(t, f.msg_type, Exec_Msg_Type.Stdout)
			testing.expect_value(t, f.session_id, u32(202))
			testing.expect_value(t, string(f.payload), "beta")
		case 2:
			testing.expect_value(t, f.msg_type, Exec_Msg_Type.Winch)
			testing.expect_value(t, f.session_id, u32(303))
			r, c, wok := exec_decode_winch(f.payload)
			testing.expect(t, wok && r == 30 && c == 100)
		case 3:
			testing.expect_value(t, f.msg_type, Exec_Msg_Type.Signal)
			testing.expect_value(t, f.session_id, u32(404))
			s, sok := exec_decode_signal(f.payload)
			testing.expect(t, sok && s == 2)
		case 4:
			testing.expect_value(t, f.msg_type, Exec_Msg_Type.Exit)
			testing.expect_value(t, f.session_id, u32(505))
			ec, eok := exec_decode_exit(f.payload)
			testing.expect(t, eok && ec == 17)
		case 5:
			testing.expect_value(t, f.msg_type, Exec_Msg_Type.Stderr)
			testing.expect_value(t, f.session_id, u32(606))
			testing.expect_value(t, string(f.payload), "err!")
		}
		got += 1
	}
	testing.expect_value(t, got, 6)
}

@(private = "file")
connect_test_unix_socket :: proc(sock_path: string) -> posix.FD {
	cfd := posix.socket(.UNIX, .STREAM)
	if cfd < 0 do return -1
	addr: posix.sockaddr_un
	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(sock_path) {
		addr.sun_path[i] = c.char(sock_path[i])
	}
	if posix.connect(cfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		posix.close(cfd)
		return -1
	}
	return cfd
}

@(private = "file")
Captured_Exec_Frame :: struct {
	msg_type:   Exec_Msg_Type,
	session_id: u32,
	payload:    []u8,
}

@(private = "file")
drain_uart_rx_frames :: proc(
	uart2: ^device.PL011,
	uart_mu: ^sync.Mutex,
	parser: ^Exec_Frame_Parser,
	want_frames: int,
	timeout_ms: i64,
	allocator := context.allocator,
) -> [dynamic]Captured_Exec_Frame {
	out := make([dynamic]Captured_Exec_Frame, 0, want_frames, allocator)
	tmp := make([dynamic]u8, 0, 512, allocator)
	defer delete(tmp)
	start := time.tick_now()
	for len(out) < want_frames {
		clear(&tmp)
		sync.mutex_lock(uart_mu)
		for (device.pl011_read(uart2, device.PL011_FR) & u64(device.PL011_FR_RXFE)) == 0 {
			append(&tmp, u8(device.pl011_read(uart2, device.PL011_DR) & 0xFF))
		}
		sync.mutex_unlock(uart_mu)
		for pos := 0; pos < len(tmp); {
			cons, f, st := exec_parser_feed(parser, tmp[pos:])
			if cons <= 0 || st == .Protocol_Error do break
			pos += cons
			if st == .Frame_Ready {
				pl_copy := make([]u8, len(f.payload), allocator)
				copy(pl_copy, f.payload)
				append(&out, Captured_Exec_Frame{msg_type = f.msg_type, session_id = f.session_id, payload = pl_copy})
			}
		}
		if len(out) >= want_frames || time.duration_milliseconds(time.tick_since(start)) > f64(timeout_ms) {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	return out
}

@(test)
test_exec_bridge_concurrent_multiplexed_sessions :: proc(t: ^testing.T) {
	sock_path := fmt.aprintf("/tmp/dokar_exec_mux_test_%d_%d.sock", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove(sock_path)
		delete(sock_path)
	}

	uart2: device.PL011
	uart_mu: sync.Mutex
	wake_req := false
	guest_ready := true
	bridge: Exec_Bridge
	device.pl011_init(&uart2, exec_uart_on_tx, &bridge)
	testing.expect(t, exec_bridge_start(&bridge, sock_path, &uart2, &uart_mu, 0, &wake_req, &guest_ready, false))
	defer exec_bridge_stop(&bridge)

	// Connect 3 concurrent exec clients simultaneously.
	cfds: [3]posix.FD
	for i in 0 ..< 3 {
		cfds[i] = connect_test_unix_socket(sock_path)
		testing.expect(t, cfds[i] >= 0, "connect concurrent exec client")
	}
	defer for fd in cfds {
		if fd >= 0 do posix.close(fd)
	}

	// Send Start frames from all 3 clients with partial split writes to test atomic framing!
	cmds := [3]string{"sess-A", "sess-B", "sess-C"}
	wires: [3][dynamic]u8
	defer for &w in wires do delete(w)
	for i in 0 ..< 3 {
		pl := make([dynamic]u8)
		defer delete(pl)
		_ = exec_encode_start_payload(&pl, Exec_Start_Request{argv = {cmds[i]}})
		_ = exec_encode_frame(&wires[i], .Start, pl[:])
		_ = exec_encode_frame(&wires[i], .Stdin, transmute([]u8)cmds[i])
	}

	// Write first 5 bytes (partial header) of every client first, then the remainder!
	for i in 0 ..< 3 {
		_ = posix.write(cfds[i], raw_data(wires[i][:5]), 5)
	}
	time.sleep(10 * time.Millisecond)
	for i in 0 ..< 3 {
		rem := wires[i][5:]
		_ = posix.write(cfds[i], raw_data(rem), c.size_t(len(rem)))
	}

	gparser: Exec_Frame_Parser
	exec_parser_init(&gparser)
	defer exec_parser_destroy(&gparser)

	frames := drain_uart_rx_frames(&uart2, &uart_mu, &gparser, 6, 3000)
	defer {
		for f in frames do delete(f.payload)
		delete(frames)
	}
	testing.expect_value(t, len(frames), 6)

	// Map each command name ("sess-A"/"sess-B"/"sess-C") to the session_id assigned by the bridge.
	sids: [3]u32
	stdin_seen: [3]bool
	for f in frames {
		if f.msg_type == .Start {
			dec, dok := exec_decode_start_payload(f.payload)
			defer exec_start_request_destroy(&dec)
			testing.expect(t, dok)
			if dok && len(dec.argv) == 1 {
				for i in 0 ..< 3 {
					if dec.argv[0] == cmds[i] {
						sids[i] = f.session_id
					}
				}
			}
		} else if f.msg_type == .Stdin {
			for i in 0 ..< 3 {
				if string(f.payload) == cmds[i] {
					testing.expect_value(t, f.session_id, sids[i])
					stdin_seen[i] = true
				}
			}
		}
	}
	testing.expect(t, sids[0] != 0 && sids[1] != 0 && sids[2] != 0, "all 3 sessions got non-zero session IDs")
	testing.expect(t, sids[0] != sids[1] && sids[1] != sids[2] && sids[0] != sids[2], "all 3 session IDs distinct")
	testing.expect(t, stdin_seen[0] && stdin_seen[1] && stdin_seen[2], "all 3 stdin frames matched their session IDs")

	// Interleave guest stdout/stderr/exit across all 3 sessions in scrambled order!
	tx_wire := make([dynamic]u8)
	defer delete(tx_wire)
	_ = exec_encode_frame(&tx_wire, .Stdout, transmute([]u8)string("out-C-1;"), 0, sids[2])
	_ = exec_encode_frame(&tx_wire, .Stdout, transmute([]u8)string("out-A-1;"), 0, sids[0])
	_ = exec_encode_frame(&tx_wire, .Stderr, transmute([]u8)string("err-B-1;"), 0, sids[1])
	_ = exec_encode_frame(&tx_wire, .Stdout, transmute([]u8)string("out-C-2"), 0, sids[2])
	_ = exec_encode_exit(&tx_wire, 42, sids[2])
	_ = exec_encode_frame(&tx_wire, .Stdout, transmute([]u8)string("out-B-1"), 0, sids[1])
	_ = exec_encode_exit(&tx_wire, 7, sids[1])
	_ = exec_encode_frame(&tx_wire, .Stdout, transmute([]u8)string("out-A-2"), 0, sids[0])
	_ = exec_encode_exit(&tx_wire, 0, sids[0])

	sync.mutex_lock(&uart_mu)
	for b in tx_wire {
		device.pl011_write(&uart2, device.PL011_DR, u64(b))
	}
	sync.mutex_unlock(&uart_mu)

	// Verify each client receives ONLY its own isolated stdout/stderr and exact exit code!
	expected_out := [3]string{"out-A-1;out-A-2", "out-B-1", "out-C-1;out-C-2"}
	expected_err := [3]string{"", "err-B-1;", ""}
	expected_exit := [3]i32{0, 7, 42}

	for i in 0 ..< 3 {
		cp: Exec_Frame_Parser
		exec_parser_init(&cp)
		defer exec_parser_destroy(&cp)
		sout := make([dynamic]u8)
		defer delete(sout)
		serr := make([dynamic]u8)
		defer delete(serr)
		ec: i32 = -1
		rbuf: [256]u8
		for ec < 0 {
			pfd := posix.pollfd{fd = cfds[i], events = {.IN}}
			if posix.poll(&pfd, 1, 2000) <= 0 do break
			nr := posix.read(cfds[i], &rbuf[0], len(rbuf))
			if nr <= 0 do break
			for pos := 0; pos < int(nr); {
				cons, f, st := exec_parser_feed(&cp, rbuf[pos:int(nr)])
				if cons <= 0 || st == .Protocol_Error do break
				pos += cons
				if st == .Frame_Ready {
					if f.msg_type == .Stdout do append(&sout, ..f.payload)
					else if f.msg_type == .Stderr do append(&serr, ..f.payload)
					else if f.msg_type == .Exit do ec, _ = exec_decode_exit(f.payload)
				}
			}
		}
		testing.expect_value(t, string(sout[:]), expected_out[i])
		testing.expect_value(t, string(serr[:]), expected_err[i])
		testing.expect_value(t, ec, expected_exit[i])
	}
}

@(test)
test_exec_bridge_disconnect_abort_isolated_to_session :: proc(t: ^testing.T) {
	sock_path := fmt.aprintf("/tmp/dokar_exec_abort_test_%d_%d.sock", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove(sock_path)
		delete(sock_path)
	}

	uart2: device.PL011
	uart_mu: sync.Mutex
	wake_req := false
	guest_ready := true
	bridge: Exec_Bridge
	device.pl011_init(&uart2, exec_uart_on_tx, &bridge)
	testing.expect(t, exec_bridge_start(&bridge, sock_path, &uart2, &uart_mu, 0, &wake_req, &guest_ready, false))
	defer exec_bridge_stop(&bridge)

	c1 := connect_test_unix_socket(sock_path)
	c2 := connect_test_unix_socket(sock_path)
	testing.expect(t, c1 >= 0 && c2 >= 0)
	defer if c2 >= 0 do posix.close(c2)

	w1 := make([dynamic]u8); defer delete(w1)
	w2 := make([dynamic]u8); defer delete(w2)
	p1 := make([dynamic]u8); defer delete(p1)
	p2 := make([dynamic]u8); defer delete(p2)
	_ = exec_encode_start_payload(&p1, Exec_Start_Request{argv = {"c1"}})
	_ = exec_encode_start_payload(&p2, Exec_Start_Request{argv = {"c2"}})
	_ = exec_encode_frame(&w1, .Start, p1[:])
	_ = exec_encode_frame(&w2, .Start, p2[:])
	_ = posix.write(c1, raw_data(w1[:]), c.size_t(len(w1)))
	_ = posix.write(c2, raw_data(w2[:]), c.size_t(len(w2)))

	gp: Exec_Frame_Parser
	exec_parser_init(&gp)
	defer exec_parser_destroy(&gp)

	starts := drain_uart_rx_frames(&uart2, &uart_mu, &gp, 2, 2000)
	defer {
		for f in starts do delete(f.payload)
		delete(starts)
	}
	testing.expect_value(t, len(starts), 2)
	sid1, sid2: u32
	for f in starts {
		dec, dok := exec_decode_start_payload(f.payload)
		defer exec_start_request_destroy(&dec)
		if dok && len(dec.argv) == 1 {
			if dec.argv[0] == "c1" do sid1 = f.session_id
			if dec.argv[0] == "c2" do sid2 = f.session_id
		}
	}
	testing.expect(t, sid1 != 0 && sid2 != 0 && sid1 != sid2)

	// Abruptly close c1: bridge must send Stdin_EOF + Signal(SIGKILL) for sid1 ONLY!
	posix.close(c1)
	c1 = -1

	aborts := drain_uart_rx_frames(&uart2, &uart_mu, &gp, 2, 2000)
	defer {
		for f in aborts do delete(f.payload)
		delete(aborts)
	}
	testing.expect_value(t, len(aborts), 2)
	if len(aborts) == 2 {
		testing.expect_value(t, aborts[0].msg_type, Exec_Msg_Type.Stdin_EOF)
		testing.expect_value(t, aborts[0].session_id, sid1)
		testing.expect_value(t, aborts[1].msg_type, Exec_Msg_Type.Signal)
		testing.expect_value(t, aborts[1].session_id, sid1)
		sig, sok := exec_decode_signal(aborts[1].payload)
		testing.expect(t, sok && sig == u32(posix.Signal.SIGKILL))
	}

	// Guest finishes aborted sid1 (stale stdout + exit) and completes sid2 cleanly.
	tx := make([dynamic]u8); defer delete(tx)
	_ = exec_encode_frame(&tx, .Stdout, transmute([]u8)string("ignored-from-c1"), 0, sid1)
	_ = exec_encode_exit(&tx, 137, sid1)
	_ = exec_encode_frame(&tx, .Stdout, transmute([]u8)string("alive-c2"), 0, sid2)
	_ = exec_encode_exit(&tx, 0, sid2)
	sync.mutex_lock(&uart_mu)
	for b in tx {
		device.pl011_write(&uart2, device.PL011_DR, u64(b))
	}
	sync.mutex_unlock(&uart_mu)

	cp2: Exec_Frame_Parser
	exec_parser_init(&cp2)
	defer exec_parser_destroy(&cp2)
	out2 := make([dynamic]u8); defer delete(out2)
	ec2: i32 = -1
	rbuf: [256]u8
	for ec2 < 0 {
		pfd := posix.pollfd{fd = c2, events = {.IN}}
		if posix.poll(&pfd, 1, 2000) <= 0 do break
		nr := posix.read(c2, &rbuf[0], len(rbuf))
		if nr <= 0 do break
		for pos := 0; pos < int(nr); {
			cons, f, st := exec_parser_feed(&cp2, rbuf[pos:int(nr)])
			if cons <= 0 || st == .Protocol_Error do break
			pos += cons
			if st == .Frame_Ready {
				if f.msg_type == .Stdout do append(&out2, ..f.payload)
				else if f.msg_type == .Exit do ec2, _ = exec_decode_exit(f.payload)
			}
		}
	}
	testing.expect_value(t, string(out2[:]), "alive-c2")
	testing.expect_value(t, ec2, i32(0))
}

@(test)
test_exec_bridge_surfaces_guest_protocol_mismatch_error :: proc(t: ^testing.T) {
	sock_path := fmt.aprintf("/tmp/dokar_exec_proto_mismatch_%d_%d.sock", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove(sock_path)
		delete(sock_path)
	}

	uart2: device.PL011
	uart_mu: sync.Mutex
	wake_req := false
	guest_ready := true
	bridge: Exec_Bridge
	device.pl011_init(&uart2, exec_uart_on_tx, &bridge)
	testing.expect(t, exec_bridge_start(&bridge, sock_path, &uart2, &uart_mu, 0, &wake_req, &guest_ready, false))
	defer exec_bridge_stop(&bridge)

	cfd := connect_test_unix_socket(sock_path)
	testing.expect(t, cfd >= 0, "connect exec client")
	defer if cfd >= 0 do posix.close(cfd)

	pl := make([dynamic]u8); defer delete(pl)
	wire := make([dynamic]u8); defer delete(wire)
	_ = exec_encode_start_payload(&pl, Exec_Start_Request{argv = {"/bin/sh"}})
	_ = exec_encode_frame(&wire, .Start, pl[:])
	_ = posix.write(cfd, raw_data(wire[:]), c.size_t(len(wire)))

	gp: Exec_Frame_Parser
	exec_parser_init(&gp)
	defer exec_parser_destroy(&gp)
	starts := drain_uart_rx_frames(&uart2, &uart_mu, &gp, 1, 2000)
	defer {
		for f in starts do delete(f.payload)
		delete(starts)
	}
	testing.expect_value(t, len(starts), 1)

	// Simulate a stale 8-byte guest /init replying with legacy 8-byte EXEC_MSG_ERROR + EXEC_MSG_EXIT(125).
	legacy_msg := "malformed exec start payload"
	legacy_tx := make([dynamic]u8); defer delete(legacy_tx)
	append(&legacy_tx, 'D', 'E', u8(Exec_Msg_Type.Error), 0, u8(len(legacy_msg)), 0, 0, 0)
	append(&legacy_tx, ..transmute([]u8)legacy_msg)
	append(&legacy_tx, 'D', 'E', u8(Exec_Msg_Type.Exit), 0, 4, 0, 0, 0, 125, 0, 0, 0)

	sync.mutex_lock(&uart_mu)
	for b in legacy_tx {
		device.pl011_write(&uart2, device.PL011_DR, u64(b))
	}
	sync.mutex_unlock(&uart_mu)

	cp: Exec_Frame_Parser
	exec_parser_init(&cp)
	defer exec_parser_destroy(&cp)
	err_out := make([dynamic]u8); defer delete(err_out)
	ec: i32 = -1
	rbuf: [512]u8
	for ec < 0 {
		pfd := posix.pollfd{fd = cfd, events = {.IN}}
		if posix.poll(&pfd, 1, 2000) <= 0 do break
		nr := posix.read(cfd, &rbuf[0], len(rbuf))
		if nr <= 0 do break
		for pos := 0; pos < int(nr); {
			cons, f, st := exec_parser_feed(&cp, rbuf[pos:int(nr)])
			if cons <= 0 || st == .Protocol_Error do break
			pos += cons
			if st == .Frame_Ready {
				if f.msg_type == .Error do append(&err_out, ..f.payload)
				else if f.msg_type == .Exit do ec, _ = exec_decode_exit(f.payload)
			}
		}
	}
	testing.expect_value(t, ec, i32(125))
	testing.expect(t, strings.contains(string(err_out[:]), "protocol mismatch"), "client receives protocol mismatch diagnostic")
	testing.expect(t, strings.contains(string(err_out[:]), "initramfs.cpio"), "diagnostic mentions initramfs.cpio")
}

@(test)
test_exec_proto_set_time_roundtrip_and_validation :: proc(t: ^testing.T) {
	// Post-2038 64-bit timestamp to verify zero 32-bit truncation.
	sec_in: i64 = 4_102_444_800
	nsec_in: i64 = 987_654_321

	// 1. Dynamic encoder vs zero-alloc fixed encoder must produce identical bytes.
	dyn_wire := make([dynamic]u8)
	defer delete(dyn_wire)
	testing.expect(t, exec_encode_set_time(&dyn_wire, sec_in, nsec_in, 0), "encode Set_Time dynamic")

	fixed_wire: [EXEC_SET_TIME_FRAME_SIZE]u8
	exec_encode_set_time_frame_fixed(&fixed_wire, sec_in, nsec_in, 0)
	testing.expect_value(t, len(dyn_wire), EXEC_SET_TIME_FRAME_SIZE)
	testing.expect(t, slice.equal(dyn_wire[:], fixed_wire[:]), "fixed and dynamic Set_Time frames match byte-for-byte")

	// 2. Byte-by-byte parsing through both Exec_Frame_Parser and Exec_Fixed_Parser.
	dp: Exec_Frame_Parser
	exec_parser_init(&dp)
	defer exec_parser_destroy(&dp)

	fp := new(Exec_Fixed_Parser)
	defer free(fp)

	dyn_got := false
	fix_got := false
	for i in 0 ..< len(fixed_wire) {
		c1, f1, st1 := exec_parser_feed(&dp, fixed_wire[i : i + 1])
		testing.expect_value(t, c1, 1)
		testing.expect(t, st1 != .Protocol_Error, "Exec_Frame_Parser accepts Set_Time")
		if st1 == .Frame_Ready {
			testing.expect_value(t, f1.msg_type, Exec_Msg_Type.Set_Time)
			testing.expect_value(t, f1.session_id, u32(0))
			s, ns, ok := exec_decode_set_time(f1.payload)
			testing.expect(t, ok, "decode Set_Time from Exec_Frame_Parser")
			testing.expect_value(t, s, sec_in)
			testing.expect_value(t, ns, nsec_in)
			dyn_got = true
		}

		c2, f2, st2 := exec_fixed_parser_feed(fp, fixed_wire[i : i + 1])
		testing.expect_value(t, c2, 1)
		testing.expect(t, st2 != .Protocol_Error, "Exec_Fixed_Parser accepts Set_Time")
		if st2 == .Frame_Ready {
			testing.expect_value(t, f2.msg_type, Exec_Msg_Type.Set_Time)
			testing.expect_value(t, f2.session_id, u32(0))
			s, ns, ok := exec_decode_set_time(f2.payload)
			testing.expect(t, ok, "decode Set_Time from Exec_Fixed_Parser")
			testing.expect_value(t, s, sec_in)
			testing.expect_value(t, ns, nsec_in)
			fix_got = true
		}
	}
	testing.expect(t, dyn_got, "Exec_Frame_Parser delivered Set_Time")
	testing.expect(t, fix_got, "Exec_Fixed_Parser delivered Set_Time")

	// 3. Invalid payload rejection.
	_, _, ok_short := exec_decode_set_time(fixed_wire[EXEC_HEADER_SIZE : EXEC_HEADER_SIZE + 8])
	testing.expect(t, !ok_short, "short Set_Time payload rejected")

	bad_zero: [EXEC_SET_TIME_FRAME_SIZE]u8
	exec_encode_set_time_frame_fixed(&bad_zero, 0, 0, 0)
	_, _, ok_zero := exec_decode_set_time(bad_zero[EXEC_HEADER_SIZE:])
	testing.expect(t, !ok_zero, "sec=0 rejected")

	bad_nsec: [EXEC_SET_TIME_FRAME_SIZE]u8
	exec_encode_set_time_frame_fixed(&bad_nsec, 1_700_000_000, 1_000_000_000, 0)
	_, _, ok_nsec := exec_decode_set_time(bad_nsec[EXEC_HEADER_SIZE:])
	testing.expect(t, !ok_nsec, "nsec>=1e9 rejected")
}

@(test)
test_exec_proto_pids_roundtrip_and_bridge_isolation :: proc(t: ^testing.T) {
	// 1. Pids_Req + Pids_Resp wire round-trip through both parsers (byte-by-byte).
	{
		wire := make([dynamic]u8)
		defer delete(wire)
		testing.expect(t, exec_encode_pids_req(&wire, 11), "encode Pids_Req")
		testing.expect(t, exec_encode_pids_resp(&wire, 42, 11), "encode Pids_Resp")

		dp: Exec_Frame_Parser
		exec_parser_init(&dp)
		defer exec_parser_destroy(&dp)
		fp := new(Exec_Fixed_Parser)
		defer free(fp)

		dyn_req, dyn_resp, fix_req, fix_resp: bool
		for i in 0 ..< len(wire) {
			c1, f1, st1 := exec_parser_feed(&dp, wire[i : i + 1])
			testing.expect(t, c1 == 1 && st1 != .Protocol_Error, "Exec_Frame_Parser accepts Pids_*")
			if st1 == .Frame_Ready {
				if f1.msg_type == .Pids_Req {
					testing.expect_value(t, f1.session_id, u32(11))
					testing.expect_value(t, len(f1.payload), 0)
					dyn_req = true
				} else if f1.msg_type == .Pids_Resp {
					testing.expect_value(t, f1.session_id, u32(11))
					cnt, ok := exec_decode_pids_resp(f1.payload)
					testing.expect(t, ok && cnt == 42, "decode Pids_Resp from Exec_Frame_Parser")
					dyn_resp = true
				}
			}

			c2, f2, st2 := exec_fixed_parser_feed(fp, wire[i : i + 1])
			testing.expect(t, c2 == 1 && st2 != .Protocol_Error, "Exec_Fixed_Parser accepts Pids_*")
			if st2 == .Frame_Ready {
				if f2.msg_type == .Pids_Req {
					fix_req = true
				} else if f2.msg_type == .Pids_Resp {
					cnt, ok := exec_decode_pids_resp(f2.payload)
					testing.expect(t, ok && cnt == 42, "decode Pids_Resp from Exec_Fixed_Parser")
					fix_resp = true
				}
			}
		}
		testing.expect(t, dyn_req && dyn_resp && fix_req && fix_resp, "both parsers round-tripped Pids_Req & Pids_Resp")

		short_pl := [4]u8{1, 2, 3, 4}
		_, bad_ok := exec_decode_pids_resp(short_pl[:])
		testing.expect(t, !bad_ok, "short Pids_Resp payload rejected")
	}

	// 2. End-to-end Exec_Bridge round-trip alongside an active concurrent exec session,
	//    plus clean timeout fallback (older initramfs) and missing socket handling.
	{
		_, missing_ok := exec_ipc_query_pids("/tmp/dokar_no_such_pids_sock.sock", 50)
		testing.expect(t, !missing_ok, "missing socket returns false immediately")

		sock_path := fmt.aprintf("/tmp/dokar_pids_bridge_test_%d_%d.sock", os.get_pid(), time.tick_now()._nsec)
		defer {
			_ = os.remove(sock_path)
			delete(sock_path)
		}

		uart2: device.PL011
		uart_mu: sync.Mutex
		wake_req := false
		guest_ready := true
		bridge: Exec_Bridge
		device.pl011_init(&uart2, exec_uart_on_tx, &bridge)

		ok_start := exec_bridge_start(&bridge, sock_path, &uart2, &uart_mu, 0, &wake_req, &guest_ready, false)
		testing.expect(t, ok_start, "exec_bridge_start succeeds")
		if !ok_start {
			return
		}
		defer exec_bridge_stop(&bridge)

		// Open concurrent exec session 1 so we verify zero interference.
		cfd := posix.socket(.UNIX, .STREAM)
		testing.expect(t, cfd >= 0, "create exec client socket")
		defer if cfd >= 0 do posix.close(cfd)
		addr: posix.sockaddr_un
		addr.sun_family = .UNIX
		when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
			addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
		}
		for i in 0 ..< len(sock_path) do addr.sun_path[i] = c.char(sock_path[i])
		testing.expect(t, posix.connect(cfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK, "connect exec client")

		start_pl := make([dynamic]u8)
		defer delete(start_pl)
		_ = exec_encode_start_payload(&start_pl, Exec_Start_Request{argv = {"/bin/sh"}})
		wire_start := make([dynamic]u8)
		defer delete(wire_start)
		_ = exec_encode_frame(&wire_start, .Start, start_pl[:])
		_ = posix.write(cfd, raw_data(wire_start[:]), c.size_t(len(wire_start)))

		// Simulated guest loop on UART2: answers Pids_Req with 7 while keeping exec session alive.
		Guest_Sim :: struct {
			uart2:       ^device.PL011,
			uart_mu:     ^sync.Mutex,
			stop:        bool,
			reply_pids:  bool,
			exec_sid:    u32,
		}
		sim := Guest_Sim{uart2 = &uart2, uart_mu = &uart_mu, reply_pids = true}
		sim_proc :: proc(th: ^thread.Thread) {
			s := (^Guest_Sim)(th.data)
			gp := new(Exec_Fixed_Parser)
			defer free(gp)
			resp_wire := make([dynamic]u8, 0, 64)
			defer delete(resp_wire)
			for !sync.atomic_load(&s.stop) {
				buf: [256]u8
				n := 0
				sync.mutex_lock(s.uart_mu)
				for n < len(buf) && (device.pl011_read(s.uart2, device.PL011_FR) & u64(device.PL011_FR_RXFE)) == 0 {
					buf[n] = u8(device.pl011_read(s.uart2, device.PL011_DR) & 0xFF)
					n += 1
				}
				sync.mutex_unlock(s.uart_mu)
				if n == 0 {
					time.sleep(1 * time.Millisecond)
					continue
				}
				for pos := 0; pos < n; {
					cons, f, st := exec_fixed_parser_feed(gp, buf[pos:n])
					if cons <= 0 do break
					pos += cons
					if st == .Frame_Ready {
						if f.msg_type == .Start {
							sync.atomic_store(&s.exec_sid, f.session_id)
						} else if f.msg_type == .Pids_Req && sync.atomic_load(&s.reply_pids) {
							clear(&resp_wire)
							_ = exec_encode_pids_resp(&resp_wire, 7, f.session_id)
							sync.mutex_lock(s.uart_mu)
							for b in resp_wire {
								device.pl011_write(s.uart2, device.PL011_DR, u64(b))
							}
							sync.mutex_unlock(s.uart_mu)
						}
					}
				}
			}
		}
		sim_th := thread.create(sim_proc)
		sim_th.data = &sim
		thread.start(sim_th)
		defer {
			sync.atomic_store(&sim.stop, true)
			thread.join(sim_th)
			thread.destroy(sim_th)
		}

		// Wait for exec session Start to reach simulated guest.
		for i := 0; i < 100 && sync.atomic_load(&sim.exec_sid) == 0; i += 1 {
			time.sleep(5 * time.Millisecond)
		}
		exec_sid := sync.atomic_load(&sim.exec_sid)
		testing.expect(t, exec_sid != 0, "exec session started concurrently")

		// Query PIDS while exec session is open.
		got_pids, got_ok := exec_ipc_query_pids(sock_path, 1500)
		testing.expect(t, got_ok, "exec_ipc_query_pids succeeds alongside concurrent exec session")
		testing.expect_value(t, got_pids, u64(7))

		// Verify concurrent exec session still receives Stdout + Exit cleanly afterward.
		wire_out := make([dynamic]u8)
		defer delete(wire_out)
		_ = exec_encode_frame(&wire_out, .Stdout, transmute([]u8)string("still-alive"), 0, exec_sid)
		_ = exec_encode_exit(&wire_out, 0, exec_sid)
		sync.mutex_lock(&uart_mu)
		for b in wire_out {
			device.pl011_write(&uart2, device.PL011_DR, u64(b))
		}
		sync.mutex_unlock(&uart_mu)

		cparser: Exec_Frame_Parser
		exec_parser_init(&cparser)
		defer exec_parser_destroy(&cparser)
		got_exec_out := false
		got_exec_exit := false
		rbuf: [128]u8
		for !got_exec_exit {
			pfd := posix.pollfd{fd = cfd, events = {.IN}}
			if posix.poll(&pfd, 1, 1000) <= 0 do break
			nr := posix.read(cfd, &rbuf[0], len(rbuf))
			if nr <= 0 do break
			for pos := 0; pos < int(nr); {
				cons, f, st := exec_parser_feed(&cparser, rbuf[pos:int(nr)])
				if cons <= 0 || st == .Protocol_Error do break
				pos += cons
				if st == .Frame_Ready {
					if f.msg_type == .Stdout && string(f.payload) == "still-alive" do got_exec_out = true
					if f.msg_type == .Exit do got_exec_exit = true
				}
			}
		}
		testing.expect(t, got_exec_out && got_exec_exit, "concurrent exec session unaffected by Pids_Req/Pids_Resp")

		// Simulate older initramfs that ignores Pids_Req -> bounded timeout returns (0, false).
		sync.atomic_store(&sim.reply_pids, false)
		t_to := time.tick_now()
		_, to_ok := exec_ipc_query_pids(sock_path, 40)
		elapsed_ms := time.duration_milliseconds(time.tick_since(t_to))
		testing.expect(t, !to_ok, "unanswered Pids_Req times out cleanly")
		testing.expect(t, elapsed_ms >= 30 && elapsed_ms < 500, "timeout stays tightly bounded")
	}
}

@(test)
test_exec_bridge_socket_permissions_and_peer_uid_enforcement :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_exec_perm_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	exec_dir := fmt.aprintf("%s/run/exec", base_dir)
	sock_path := fmt.aprintf("%s/cid123.sock", exec_dir)
	defer {
		_ = os.remove_all(base_dir)
		delete(sock_path)
		delete(exec_dir)
		delete(base_dir)
	}

	// Pre-create exec_dir with permissive 0755 mode; exec_bridge_start must tighten it to 0700.
	_ = os.make_directory_all(exec_dir)
	cdir := strings.clone_to_cstring(exec_dir)
	defer delete(cdir)
	_ = posix.chmod(cdir, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})

	uart2: device.PL011
	uart_mu: sync.Mutex
	wake_req := false
	guest_ready := true
	bridge: Exec_Bridge
	device.pl011_init(&uart2, exec_uart_on_tx, &bridge)

	ok_start := exec_bridge_start(&bridge, sock_path, &uart2, &uart_mu, 0, &wake_req, &guest_ready, false)
	testing.expect(t, ok_start, "exec_bridge_start succeeds")
	if !ok_start do return
	defer exec_bridge_stop(&bridge)

	// 1. Verify exec_dir is 0700 and socket file is 0600
	dir_st: posix.stat_t
	testing.expect(t, posix.lstat(cdir, &dir_st) == .OK, "lstat exec_dir")
	testing.expect_value(t, u16(transmute(u16)dir_st.st_mode) & 0o777, u16(0o700))

	csock := strings.clone_to_cstring(sock_path)
	defer delete(csock)
	sock_st: posix.stat_t
	testing.expect(t, posix.lstat(csock, &sock_st) == .OK, "lstat sock_path")
	testing.expect_value(t, u16(transmute(u16)sock_st.st_mode) & 0o777, u16(0o600))

	// 2. Verify exec_bridge_peer_authorized rejects non-socket FD (pipe) and accepts same-UID Unix socket
	pfd: [2]posix.FD
	testing.expect(t, posix.pipe(&pfd) == .OK, "create pipe")
	testing.expect(t, !exec_bridge_peer_authorized(pfd[0]), "non-socket FD fails getpeereid check")
	posix.close(pfd[0])
	posix.close(pfd[1])

	// 3. Simulate unauthorized peer UID via peer_auth_fn -> accept() must immediately close socket
	deny_peer :: proc(_: posix.FD) -> bool { return false }
	sync.atomic_store(&bridge.peer_auth_fn, deny_peer)

	bad_fd := connect_test_unix_socket(sock_path)
	testing.expect(t, bad_fd >= 0, "connect unauthorized test client")
	if bad_fd >= 0 {
		defer posix.close(bad_fd)
		// Bridge should close the peer immediately without reading frames
		p := posix.pollfd{fd = bad_fd, events = {.IN}}
		pr := posix.poll(&p, 1, 1000)
		testing.expect(t, pr > 0, "unauthorized client observes close/EOF promptly")
		buf: [16]u8
		nr := posix.read(bad_fd, &buf[0], len(buf))
		testing.expect(t, nr <= 0, "unauthorized connection closed by bridge")
	}

	// 4. Restore default real getpeereid check -> same-UID client connects and sends Start cleanly
	sync.atomic_store(&bridge.peer_auth_fn, nil)
	good_fd := connect_test_unix_socket(sock_path)
	testing.expect(t, good_fd >= 0, "connect authorized same-UID client")
	if good_fd >= 0 {
		defer posix.close(good_fd)
		testing.expect(t, exec_bridge_peer_authorized(good_fd), "same-UID Unix socket passes real getpeereid check")
		pl := make([dynamic]u8); defer delete(pl)
		wire := make([dynamic]u8); defer delete(wire)
		_ = exec_encode_start_payload(&pl, Exec_Start_Request{argv = {"/bin/true"}})
		_ = exec_encode_frame(&wire, .Start, pl[:])
		_ = posix.write(good_fd, raw_data(wire[:]), c.size_t(len(wire)))

		gp: Exec_Frame_Parser
		exec_parser_init(&gp)
		defer exec_parser_destroy(&gp)
		frames := drain_uart_rx_frames(&uart2, &uart_mu, &gp, 1, 1000)
		defer {
			for f in frames do delete(f.payload)
			delete(frames)
		}
		testing.expect_value(t, len(frames), 1)
		if len(frames) == 1 {
			testing.expect_value(t, frames[0].msg_type, Exec_Msg_Type.Start)
		}
	}
}

@(test)
test_exec_bridge_client_frame_type_allowlist :: proc(t: ^testing.T) {
	// 1. Direct allowlist matrix check
	allowed := [7]Exec_Msg_Type{.Start, .Stdin, .Stdin_EOF, .Winch, .Signal, .Pids_Req, .Snapshot_Create}
	for mt in allowed {
		testing.expect(t, exec_client_msg_type_allowed(mt), "expected host-client frame type allowed")
	}
	blocked := [12]Exec_Msg_Type{
		.None, .Set_Time, .Docker_Open, .Docker_Data, .Docker_EOF, .Docker_Close,
		.Stdout, .Stderr, .Exit, .Error, .Pids_Resp, .Snapshot_Result,
	}
	for mt in blocked {
		testing.expect(t, !exec_client_msg_type_allowed(mt), "expected non-client frame type rejected")
	}

	// 2. End-to-end bridge test: .Set_Time and .Docker_Open from exec.sock are rejected and never forwarded to UART2
	sock_path := fmt.aprintf("/tmp/dokar_exec_allowlist_%d_%d.sock", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove(sock_path)
		delete(sock_path)
	}
	uart2: device.PL011
	uart_mu: sync.Mutex
	wake_req := false
	guest_ready := true
	bridge: Exec_Bridge
	device.pl011_init(&uart2, exec_uart_on_tx, &bridge)

	testing.expect(t, exec_bridge_start(&bridge, sock_path, &uart2, &uart_mu, 0, &wake_req, &guest_ready, false))
	defer exec_bridge_stop(&bridge)

	// Send .Set_Time from exec.sock client -> must be closed without forwarding to guest
	{
		cfd := connect_test_unix_socket(sock_path)
		testing.expect(t, cfd >= 0, "connect client for Set_Time")
		defer if cfd >= 0 do posix.close(cfd)
		wire := make([dynamic]u8); defer delete(wire)
		_ = exec_encode_set_time(&wire, 1700000000, 0, 1)
		_ = posix.write(cfd, raw_data(wire[:]), c.size_t(len(wire)))
		p := posix.pollfd{fd = cfd, events = {.IN}}
		pr := posix.poll(&p, 1, 1000)
		testing.expect(t, pr > 0, "Set_Time client closed promptly")
		buf: [16]u8
		testing.expect(t, posix.read(cfd, &buf[0], len(buf)) <= 0, "Set_Time client got EOF")
	}

	// Send .Docker_Open from exec.sock client -> must be closed without forwarding to guest
	{
		cfd := connect_test_unix_socket(sock_path)
		testing.expect(t, cfd >= 0, "connect client for Docker_Open")
		defer if cfd >= 0 do posix.close(cfd)
		wire := make([dynamic]u8); defer delete(wire)
		_ = exec_encode_frame(&wire, .Docker_Open, nil, 0, 99)
		_ = posix.write(cfd, raw_data(wire[:]), c.size_t(len(wire)))
		p := posix.pollfd{fd = cfd, events = {.IN}}
		pr := posix.poll(&p, 1, 1000)
		testing.expect(t, pr > 0, "Docker_Open client closed promptly")
		buf: [16]u8
		testing.expect(t, posix.read(cfd, &buf[0], len(buf)) <= 0, "Docker_Open client got EOF")
	}

	// Verify zero bytes leaked into UART2 RX from the rejected frames
	time.sleep(20 * time.Millisecond)
	sync.mutex_lock(&uart_mu)
	rx_empty := (device.pl011_read(&uart2, device.PL011_FR) & u64(device.PL011_FR_RXFE)) != 0
	sync.mutex_unlock(&uart_mu)
	testing.expect(t, rx_empty, "rejected frames must never be forwarded to guest UART2 RX")
}

@(test)
test_exec_bridge_docker_send_cancellation_when_stalled :: proc(t: ^testing.T) {
	uart2: device.PL011
	uart_mu: sync.Mutex
	wake_req := false
	guest_ready := false // stalled UART2 RX
	bridge: Exec_Bridge
	device.pl011_init(&uart2, exec_uart_on_tx, &bridge)

	noop_on_frame :: proc(_: rawptr, _: Exec_Msg_Type, _: u32, _: []u8, _: Docker_Sock_Send_Fn, _: rawptr) {}
	dh := Docker_Sock_Handler{on_frame = noop_on_frame}
	testing.expect(t, exec_bridge_start(&bridge, "", &uart2, &uart_mu, 0, &wake_req, &guest_ready, false, dh))
	defer exec_bridge_stop(&bridge)

	// Fill both rt.rx_buf (EXEC_RX_RING_CAP) and docker_rx_buf (DOCKER_BRIDGE_MAX_QUEUED) so send blocks
	sync.mutex_lock(&bridge.docker_rx_mu)
	resize(&bridge.docker_rx_buf, DOCKER_BRIDGE_MAX_QUEUED + EXEC_RX_RING_CAP + 64)
	bridge.docker_rx_off = 0
	sync.mutex_unlock(&bridge.docker_rx_mu)

	Cancel_State :: struct {
		bridge:    ^Exec_Bridge,
		cancelled: bool,
		done:      bool,
		result:    bool,
	}
	st := Cancel_State{bridge = &bridge}
	check_cancel :: proc(ctx: rawptr) -> bool {
		s := (^Cancel_State)(ctx)
		return sync.atomic_load(&s.cancelled)
	}
	th := thread.create(proc(th: ^thread.Thread) {
		s := (^Cancel_State)(th.data)
		payload := transmute([]u8)string("blocked-response")
		s.result = exec_bridge_docker_send(s.bridge, .Docker_Data, 7, payload, check_cancel, s)
		sync.atomic_store(&s.done, true)
	})
	th.data = &st
	thread.start(th)

	time.sleep(20 * time.Millisecond)
	testing.expect(t, !sync.atomic_load(&st.done), "send should be waiting on full queue before cancel")
	sync.atomic_store(&st.cancelled, true)

	start_t := time.tick_now()
	for !sync.atomic_load(&st.done) && time.duration_milliseconds(time.tick_since(start_t)) < 1000 {
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&st.done), "exec_bridge_docker_send returned promptly on cancel")
	testing.expect(t, !st.result, "cancelled exec_bridge_docker_send returned false")
	thread.join(th)
	thread.destroy(th)
}

@(test)
test_exec_bridge_tx_ring_overrun_resync_without_teardown :: proc(t: ^testing.T) {
	// 1. Verify exec_uart_on_tx detects overrun cleanly without overwriting buffered bytes
	b := Exec_Bridge{
		wake_pipe = {-1, -1},
		tx_ring   = make([]u8, 64),
		started   = true,
	}
	defer delete(b.tx_ring)

	for i in 0 ..< 64 {
		exec_uart_on_tx(&b, u8(i))
	}
	testing.expect_value(t, b.tx_count, 64)
	testing.expect(t, !b.tx_overrun, "exact fill is not an overrun")
	testing.expect_value(t, b.tx_dropped_bytes, u64(0))

	for i in 0 ..< 10 {
		exec_uart_on_tx(&b, u8(0xAA + i))
	}
	testing.expect_value(t, b.tx_count, 64)
	testing.expect(t, b.tx_overrun, "overflow sets tx_overrun")
	testing.expect_value(t, b.tx_dropped_bytes, u64(10))
	testing.expect_value(t, b.tx_ring[0], u8(0))
	testing.expect_value(t, b.tx_ring[63], u8(63))

	// 2. Verify exec_bridge_process_tx_bytes drops truncated mid-frame bytes and resyncs
	//    without corrupting framing or tearing down unrelated active sessions.
	rt := new(Exec_Bridge_Runtime)
	defer free(rt)
	for i in 0 ..< EXEC_MAX_SESSIONS {
		rt.slots[i].fd = -1
	}
	rt.slots[0] = Exec_Bridge_Slot{state = .Active, fd = -1, session_id = 1, started = true}
	rt.slots[1] = Exec_Bridge_Slot{state = .Active, fd = -1, session_id = 2, started = true}

	// Burst 1: complete frame for sid=1 + truncated partial frame for sid=2, followed by overrun
	burst1 := make([dynamic]u8); defer delete(burst1)
	_ = exec_encode_frame(&burst1, .Stdout, transmute([]u8)string("before-1"), 0, 1)
	trunc_frame := make([dynamic]u8); defer delete(trunc_frame)
	_ = exec_encode_frame(&trunc_frame, .Stdout, transmute([]u8)string("THIS-PARTIAL-FRAME-MUST-BE-DROPPED"), 0, 2)
	append(&burst1, ..trunc_frame[:EXEC_HEADER_SIZE + 8]) // cut off mid-payload

	exec_bridge_process_tx_bytes(&b, rt, burst1[:], true)
	testing.expect(t, rt.guest_resyncing, "bridge enters resync mode after overrun")
	testing.expect(t, !rt.slots[0].guest_exited, "session 1 must not be torn down on overrun")
	testing.expect(t, !rt.slots[1].guest_exited, "session 2 must not be torn down on overrun")

	// Burst 2: orphaned tail bytes + decoy 'DE' magic + valid frames for both sessions
	burst2 := make([dynamic]u8); defer delete(burst2)
	append(&burst2, 'X', 'Y', 'Z', 'D', 'E', 0xFF, 0x00, 1, 0, 0, 0, 5, 0, 0, 0) // invalid msg_type decoy
	_ = exec_encode_frame(&burst2, .Stdout, transmute([]u8)string("wrong-sid"), 0, 99999) // unknown sid decoy
	_ = exec_encode_frame(&burst2, .Stdout, transmute([]u8)string("after-1"), 0, 1)
	_ = exec_encode_exit(&burst2, 0, 1)
	_ = exec_encode_frame(&burst2, .Stdout, transmute([]u8)string("after-2"), 0, 2)
	_ = exec_encode_exit(&burst2, 0, 2)

	exec_bridge_process_tx_bytes(&b, rt, burst2[:], false)
	testing.expect(t, !rt.guest_resyncing, "bridge resynced cleanly onto valid frame boundary")

	// Helper to decode all frames queued in slot_out_buf[idx]
	collect_slot_output :: proc(rt: ^Exec_Bridge_Runtime, idx: int) -> (stdout: string, exit_code: i32, saw_err: bool) {
		p: Exec_Frame_Parser
		exec_parser_init(&p)
		defer exec_parser_destroy(&p)
		out := make([dynamic]u8)
		ec: i32 = -1
		data := rt.slot_out_buf[idx][rt.slots[idx].out_head : rt.slots[idx].out_head + rt.slots[idx].out_count]
		for pos := 0; pos < len(data); {
			cons, f, st := exec_parser_feed(&p, data[pos:])
			if cons <= 0 || st == .Protocol_Error do break
			pos += cons
			if st == .Frame_Ready {
				if f.msg_type == .Stdout do append(&out, ..f.payload)
				else if f.msg_type == .Exit do ec, _ = exec_decode_exit(f.payload)
				else if f.msg_type == .Error do saw_err = true
			}
		}
		return string(out[:]), ec, saw_err
	}

	out1, ec1, err1 := collect_slot_output(rt, 0)
	defer delete(out1)
	out2, ec2, err2 := collect_slot_output(rt, 1)
	defer delete(out2)

	testing.expect_value(t, out1, "before-1after-1")
	testing.expect_value(t, ec1, i32(0))
	testing.expect(t, !err1, "session 1 received no protocol mismatch error")

	testing.expect_value(t, out2, "after-2")
	testing.expect_value(t, ec2, i32(0))
	testing.expect(t, !err2, "session 2 received no protocol mismatch error and no corrupted partial frame")
}
