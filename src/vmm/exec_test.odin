package vmm

import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:sys/posix"
import "core:testing"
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
	bad_magic := [8]u8{'X', 'Y', 1, 0, 0, 0, 0, 0}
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

	// Drain uart2 RX FIFO from simulated guest side and verify exact frame bytes arrived!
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
	testing.expect(t, slice.equal(got_guest[:], wire_in[:]), "client frame reached uart2 RX FIFO byte-for-byte")

	// Simulate guest writing EXEC_STDOUT + EXEC_EXIT back through uart2 TX -> bridge -> client socket.
	wire_out := make([dynamic]u8)
	defer delete(wire_out)
	_ = exec_encode_frame(&wire_out, .Stdout, transmute([]u8)string("hello-from-guest\n"))
	_ = exec_encode_exit(&wire_out, 7)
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
