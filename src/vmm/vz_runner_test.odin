package vmm

import "core:c"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../net"
import "../virtio"
import "../vz"

@(test)
test_build_run_cfg_payload_rosetta_emits_console_hvc_and_rosetta_tag :: proc(t: ^testing.T) {
	cfg_rosetta := Boot_Config{
		run_mode    = true,
		use_rosetta = true,
		enable_net  = true,
		command     = {"/bin/uname", "-m"},
	}
	payload_r, ok_r := build_run_cfg_payload(cfg_rosetta, false, 24, 80, context.allocator, 1_700_000_000, 0)
	testing.expect(t, ok_r, "build_run_cfg_payload(use_rosetta=true) must succeed")
	defer delete(payload_r)

	recs_r := split_nul_records(payload_r)
	defer delete(recs_r)

	has_console_hvc := false
	has_rosetta_tag := false
	for rec in recs_r {
		if rec == "CONSOLE=hvc" do has_console_hvc = true
		if rec == "ROSETTA_TAG=" + vz.ROSETTA_TAG do has_rosetta_tag = true
	}
	testing.expect(t, has_console_hvc, "/dokar.cfg with use_rosetta=true must contain CONSOLE=hvc")
	testing.expect(t, has_rosetta_tag, "/dokar.cfg with use_rosetta=true must contain ROSETTA_TAG=dokar-rosetta")

	// Native Hypervisor.framework path must NOT emit CONSOLE=hvc or ROSETTA_TAG.
	cfg_native := Boot_Config{
		run_mode    = true,
		use_rosetta = false,
		enable_net  = true,
		command     = {"/bin/uname", "-m"},
	}
	payload_n, ok_n := build_run_cfg_payload(cfg_native, false, 24, 80, context.allocator, 1_700_000_000, 0)
	testing.expect(t, ok_n, "build_run_cfg_payload(use_rosetta=false) must succeed")
	defer delete(payload_n)

	recs_n := split_nul_records(payload_n)
	defer delete(recs_n)
	for rec in recs_n {
		testing.expect(t, !strings.has_prefix(rec, "CONSOLE="), "native arm64 /dokar.cfg must not emit CONSOLE=")
		testing.expect(t, !strings.has_prefix(rec, "ROSETTA_TAG="), "native arm64 /dokar.cfg must not emit ROSETTA_TAG=")
	}
}

@(test)
test_vz_build_cmdline_rewrites_ttyama_and_strips_pl011_earlycon :: proc(t: ^testing.T) {
	c1 := vz_build_cmdline(Boot_Config{
		run_mode = true,
		cmdline  = "console=ttyAMA1 earlycon=pl011,0x09010000 rdinit=/init panic=-1 quiet",
	})
	defer delete(c1)
	testing.expect_value(t, c1, "console=hvc1 rdinit=/init panic=-1 quiet")

	c2 := vz_build_cmdline(Boot_Config{
		run_mode = false,
		cmdline  = "console=ttyAMA0 earlycon=pl011,0x09000000 rdinit=/init panic=-1",
	})
	defer delete(c2)
	testing.expect_value(t, c2, "console=hvc0 rdinit=/init panic=-1")

	c3 := vz_build_cmdline(Boot_Config{
		run_mode = true,
		cmdline  = "rdinit=/init panic=-1",
	})
	defer delete(c3)
	testing.expect_value(t, c3, "console=hvc1 rdinit=/init panic=-1")

	c4 := vz_build_cmdline(Boot_Config{
		run_mode     = true,
		verbose_boot = false,
		cmdline      = "",
	})
	defer delete(c4)
	testing.expect(t, strings.contains(c4, "console=hvc1"), "default run_mode cmdline uses console=hvc1")
	testing.expect(t, strings.contains(c4, "quiet"), "default non-verbose run_mode cmdline includes quiet")
}

@(test)
test_vz_prepare_patched_initrd_mode_0600_and_cpio_payload :: proc(t: ^testing.T) {
	base_path := fmt.aprintf("/tmp/dokar-vz-test-base-initrd-%d.cpio", posix.getpid())
	defer {
		_ = os.remove(base_path)
		delete(base_path)
	}
	base_bytes := [?]u8{'0', '7', '0', '7', '0', '1', 'A', 'B', 'C'} // 9 bytes (exercises 4-byte padding)
	testing.expect(t, os.write_entire_file(base_path, base_bytes[:]) == nil, "write base initrd")

	cfg := Boot_Config{
		initrd_path = base_path,
		run_mode    = true,
		use_rosetta = true,
		command     = {"/bin/sh"},
	}
	patched_path, owned_temp, orig_size, ok, emsg := vz_prepare_patched_initrd(cfg, false, 24, 80)
	testing.expectf(t, ok, "vz_prepare_patched_initrd must succeed: %s", emsg)
	testing.expect(t, owned_temp, "run_mode patched initrd must be an owned temp file")
	testing.expect_value(t, orig_size, len(base_bytes))
	defer {
		if owned_temp {
			_ = os.remove(patched_path)
		}
		delete(patched_path)
	}

	// Verify strict 0600 permissions.
	cpath := strings.clone_to_cstring(patched_path)
	defer delete(cpath)
	st: posix.stat_t
	testing.expect(t, posix.stat(cpath, &st) == .OK, "stat patched initrd")
	perm := st.st_mode & {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	testing.expect_value(t, perm, posix.mode_t{.IRUSR, .IWUSR})

	// Verify appended CPIO trailer contains dokar.cfg with CONSOLE=hvc & ROSETTA_TAG=dokar-rosetta.
	patched_data, rerr := os.read_entire_file(patched_path, context.allocator)
	testing.expect(t, rerr == nil, "read patched initrd")
	defer delete(patched_data)
	content_str := string(patched_data)
	testing.expect(t, strings.contains(content_str, "dokar.cfg"), "patched initrd must contain dokar.cfg")
	testing.expect(t, strings.contains(content_str, "CONSOLE=hvc"), "patched initrd must contain CONSOLE=hvc")
	testing.expect(t, strings.contains(content_str, "ROSETTA_TAG=dokar-rosetta"), "patched initrd must contain ROSETTA_TAG=dokar-rosetta")
}

@(private)
vz_test_build_dhcp_discover :: proc(buf: []u8, xid: u32, mac: [6]u8) -> int {
	for i in 0 ..< len(buf) {
		buf[i] = 0
	}
	buf[0] = 1
	buf[1] = 1
	buf[2] = 6
	endian.put_u32(buf[4:8], .Big, xid)
	mac_v := mac
	copy(buf[28:34], mac_v[:])
	buf[236] = net.DHCP_MAGIC_0
	buf[237] = net.DHCP_MAGIC_1
	buf[238] = net.DHCP_MAGIC_2
	buf[239] = net.DHCP_MAGIC_3
	buf[240] = 53
	buf[241] = 1
	buf[242] = net.DHCP_MSG_DISCOVER
	buf[243] = 255
	return 244
}

@(test)
test_vz_socketpair_net_stack_arp_dhcp_and_tcp_bridge :: proc(t: ^testing.T) {
	fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .DGRAM, posix.Protocol(0), &fds) == .OK, "create AF_UNIX SOCK_DGRAM socketpair")
	defer {
		posix.close(fds[0])
		posix.close(fds[1])
	}
	testing.expect(t, vz_configure_dgram_sockbuf(fds[0]), "configure VZ-side sockbuf")
	testing.expect(t, vz_configure_dgram_sockbuf(fds[1]), "configure host-side sockbuf")
	set_fd_nonblock(fds[0])
	set_fd_nonblock(fds[1])

	stack := new(net.Stack)
	defer {
		net.stack_destroy(stack)
		free(stack)
	}
	net.stack_init(stack)

	guest_mac := stack.guest_mac
	stats: virtio.Net_Stats
	tx_buf: [net.FRAME_BUF_SIZE]u8
	rx_buf: [net.FRAME_BUF_SIZE]u8

	// 1. ARP Request -> socketpair -> net.Stack -> ARP Reply back over socketpair.
	arp_len := net.build_arp_frame(
		tx_buf[:],
		net.BROADCAST_MAC,
		guest_mac,
		net.ARP_OP_REQUEST,
		guest_mac,
		stack.guest_ip,
		{},
		stack.gateway_ip,
	)
	testing.expect(t, arp_len > 0, "build ARP request frame")
	sent := posix.send(fds[0], &tx_buf[0], c.size_t(arp_len), {})
	testing.expect_value(t, int(sent), arp_len)

	tx_n, rx_n, wb := vz_net_bridge_step(stack, fds[1], &stats)
	testing.expect_value(t, tx_n, 1)
	testing.expect_value(t, rx_n, 1)
	testing.expect(t, !wb, "socketpair must not block on single ARP reply")

	got := posix.recv(fds[0], &rx_buf[0], len(rx_buf), {})
	testing.expect(t, got >= net.ETH_HDR_LEN + net.ARP_HDR_LEN, "receive ARP reply from socketpair")
	eth, eth_pl, eth_ok := net.parse_eth(rx_buf[:int(got)])
	testing.expect(t, eth_ok && eth.ethertype == net.ETH_TYPE_ARP, "reply must be ARP frame")
	arp, arp_ok := net.parse_arp(eth_pl)
	testing.expect(t, arp_ok && arp.oper == net.ARP_OP_REPLY, "ARP reply opcode")
	testing.expect_value(t, arp.spa, stack.gateway_ip)
	testing.expect_value(t, arp.sha, stack.gateway_mac)

	// 2. DHCP Discover -> socketpair -> net.Stack -> DHCP Offer back over socketpair.
	dhcp_pl: [300]u8
	dhcp_len := vz_test_build_dhcp_discover(dhcp_pl[:], 0x11223344, guest_mac)
	udp_len := net.build_udp_frame(
		tx_buf[:],
		net.BROADCAST_MAC,
		guest_mac,
		{0, 0, 0, 0},
		{255, 255, 255, 255},
		net.DHCP_CLIENT_PORT,
		net.DHCP_SERVER_PORT,
		dhcp_pl[:dhcp_len],
		1,
	)
	testing.expect(t, udp_len > 0, "build DHCP Discover frame")
	sent = posix.send(fds[0], &tx_buf[0], c.size_t(udp_len), {})
	testing.expect_value(t, int(sent), udp_len)

	tx_n, rx_n, _ = vz_net_bridge_step(stack, fds[1], &stats)
	testing.expect_value(t, tx_n, 1)
	testing.expect_value(t, rx_n, 1)

	got = posix.recv(fds[0], &rx_buf[0], len(rx_buf), {})
	testing.expect(t, got > net.ETH_HDR_LEN + net.IPV4_MIN_HDR_LEN + net.UDP_HDR_LEN, "receive DHCP Offer from socketpair")
	eth2, ip_raw, ok2 := net.parse_eth(rx_buf[:int(got)])
	testing.expect(t, ok2 && eth2.ethertype == net.ETH_TYPE_IPV4, "DHCP reply must be IPv4")
	ip_hdr, ip_pl, ip_ok := net.parse_ipv4(ip_raw)
	testing.expect(t, ip_ok && ip_hdr.proto == net.IP_PROTO_UDP, "DHCP reply must be UDP")
	udp_hdr, udp_pl, udp_ok := net.parse_udp(ip_hdr.src_ip, ip_hdr.dst_ip, ip_pl)
	testing.expect(t, udp_ok && udp_hdr.src_port == net.DHCP_SERVER_PORT && udp_hdr.dst_port == net.DHCP_CLIENT_PORT, "DHCP Offer ports")
	testing.expect(t, len(udp_pl) >= 240, "DHCP Offer payload length")
	offered_ip := [4]u8{udp_pl[16], udp_pl[17], udp_pl[18], udp_pl[19]}
	testing.expect_value(t, offered_ip, stack.guest_ip)

	// 3. Inbound TCP port-forward -> socketpair -> guest SYN / SYN-ACK / PSH roundtrip.
	guest_port := u16(8080)
	host_port, pf_ok := net.stack_add_port_forward(stack, 0, guest_port, {127, 0, 0, 1}, .TCP)
	testing.expect(t, pf_ok && host_port > 0, "bind ephemeral TCP port forward")

	cli_fd := posix.socket(.INET, .STREAM, .TCP)
	testing.expect(t, cli_fd >= 0, "create host TCP client")
	defer posix.close(cli_fd)
	set_fd_nonblock(cli_fd)

	sa: posix.sockaddr_in
	when ODIN_OS == .Darwin {
		sa.sin_len = size_of(posix.sockaddr_in)
	}
	sa.sin_family = .INET
	sa.sin_port = posix.in_port_t(host_port)
	sa.sin_addr.s_addr = posix.in_addr_t(0x7F00_0001)
	_ = posix.connect(cli_fd, (^posix.sockaddr)(&sa), size_of(sa))

	// Pump until guest receives SYN frame over fds[0].
	got_syn := false
	syn_src_port: u16 = 0
	syn_seq: u32 = 0
	for _ in 0 ..< 50 {
		_, _, _ = vz_net_bridge_step(stack, fds[1], &stats)
		n := posix.recv(fds[0], &rx_buf[0], len(rx_buf), {})
		if n > 0 {
			e, pl, eok := net.parse_eth(rx_buf[:int(n)])
			if eok && e.ethertype == net.ETH_TYPE_IPV4 {
				ih, ipl, iok := net.parse_ipv4(pl)
				if iok && ih.proto == net.IP_PROTO_TCP {
					th, _, tok := net.parse_tcp(ih.src_ip, ih.dst_ip, ipl)
					if tok && (th.flags & net.TCP_SYN) != 0 && th.dst_port == guest_port {
						got_syn = true
						syn_src_port = th.src_port
						syn_seq = th.seq
						break
					}
				}
			}
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, got_syn, "host TCP connect to port forward must deliver SYN frame to guest via socketpair")

	// Guest replies SYN-ACK over fds[0].
	guest_isn := u32(0x4000_1000)
	synack_len := net.build_tcp_frame(
		tx_buf[:],
		stack.gateway_mac,
		guest_mac,
		stack.guest_ip,
		stack.gateway_ip,
		guest_port,
		syn_src_port,
		guest_isn,
		syn_seq + 1,
		net.TCP_SYN | net.TCP_ACK,
		65535,
		0,
		nil,
		2,
	)
	testing.expect(t, synack_len > 0, "build guest SYN-ACK frame")
	_ = posix.send(fds[0], &tx_buf[0], c.size_t(synack_len), {})
	_, _, _ = vz_net_bridge_step(stack, fds[1], &stats)

	// Guest sends TCP PSH+ACK payload "hello-vz" to host TCP client.
	msg := transmute([]u8)string("hello-vz")
	data_len := net.build_tcp_frame(
		tx_buf[:],
		stack.gateway_mac,
		guest_mac,
		stack.guest_ip,
		stack.gateway_ip,
		guest_port,
		syn_src_port,
		guest_isn + 1,
		syn_seq + 1,
		net.TCP_PSH | net.TCP_ACK,
		65535,
		0,
		msg,
		3,
	)
	_ = posix.send(fds[0], &tx_buf[0], c.size_t(data_len), {})

	host_recv: [32]u8
	got_payload := ""
	for _ in 0 ..< 50 {
		_, _, _ = vz_net_bridge_step(stack, fds[1], &stats)
		rn := posix.recv(cli_fd, &host_recv[0], len(host_recv), {})
		if rn > 0 {
			got_payload = string(host_recv[:int(rn)])
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, got_payload, "hello-vz")
	testing.expect(t, stats.tx_packets >= 4 && stats.rx_packets >= 3, "Net_Stats must count bridged TX and RX frames")
}

@(test)
test_vz_ctrl_channel_time_req_ready_and_exit_code :: proc(t: ^testing.T) {
	pipe_fds: [2]posix.FD
	testing.expect(t, posix.pipe(&pipe_fds) == .OK, "create hvc1 host->guest pipe")
	defer {
		posix.close(pipe_fds[0])
		posix.close(pipe_fds[1])
	}
	set_fd_nonblock(pipe_fds[0])
	set_fd_nonblock(pipe_fds[1])

	guest_ready := false
	tx_mu: sync.Mutex
	fixed_clock :: proc() -> (i64, i64) {
		return 1_765_432_100, 123_456_789
	}
	ct := VZ_Ctrl_Tracker{
		guest_ready = &guest_ready,
		ctrl_tx_fd  = pipe_fds[1],
		ctrl_tx_mu  = &tx_mu,
		clock_fn    = fixed_clock,
	}

	input := "DOKAR_TIME_REQ\nDOKAR_READY\nDOKAR_EXIT:42\n"
	for b in transmute([]u8)input {
		vz_ctrl_on_tx(&ct, b)
	}

	testing.expect(t, sync.atomic_load(&guest_ready), "DOKAR_READY must flip guest_ready")
	testing.expect(t, ct.has_exit_code, "DOKAR_EXIT must set has_exit_code")
	testing.expect_value(t, ct.exit_code, 42)

	reply_buf: [64]u8
	rn := posix.read(pipe_fds[0], &reply_buf[0], len(reply_buf))
	testing.expect(t, rn > 0, "DOKAR_TIME_REQ must emit DOKAR_TIME reply on hvc1 pipe")
	sec, nsec, parsed := parse_ctrl_time_reply(string(reply_buf[:int(rn)]))
	testing.expect(t, parsed, "DOKAR_TIME reply must parse cleanly")
	testing.expect_value(t, sec, i64(1_765_432_100))
	testing.expect_value(t, nsec, i64(123_456_789))
}

@(test)
test_vz_exec_bridge_pipe_transport_roundtrip_and_docker_sock :: proc(t: ^testing.T) {
	h2g: [2]posix.FD
	g2h: [2]posix.FD
	testing.expect(t, posix.pipe(&h2g) == .OK && posix.pipe(&g2h) == .OK, "create hvc2 pipes")
	defer {
		posix.close(h2g[0])
		posix.close(h2g[1])
		posix.close(g2h[0])
		posix.close(g2h[1])
	}
	set_fd_nonblock(h2g[0])
	set_fd_nonblock(h2g[1])
	set_fd_nonblock(g2h[0])
	set_fd_nonblock(g2h[1])

	sock_path := fmt.aprintf("/tmp/dokar-vz-exec-test-%d.sock", posix.getpid())
	defer {
		_ = os.remove(sock_path)
		delete(sock_path)
	}

	Docker_Mock :: struct {
		got_data: bool,
		conn_id:  u32,
	}
	mock: Docker_Mock
	on_docker_frame :: proc(ctx: rawptr, msg_type: Exec_Msg_Type, conn_id: u32, payload: []u8, send_fn: Docker_Sock_Send_Fn, send_ctx: rawptr) {
		m := (^Docker_Mock)(ctx)
		if msg_type == .Docker_Data && string(payload) == "GET /_ping" {
			m.got_data = true
			m.conn_id = conn_id
			_ = send_fn(send_ctx, .Docker_Data, conn_id, transmute([]u8)string("OK"))
		}
	}

	guest_ready := true
	bridge: Exec_Bridge
	started := exec_bridge_start_pipes(
		&bridge,
		sock_path,
		g2h[0],
		h2g[1],
		&guest_ready,
		false,
		Docker_Sock_Handler{ctx = &mock, on_frame = on_docker_frame},
	)
	testing.expect(t, started, "exec_bridge_start_pipes must start cleanly")
	defer exec_bridge_stop(&bridge)

	// 1. Test /var/run/docker.sock multiplexing over hvc2 pipes.
	req_hdr: [EXEC_HEADER_SIZE]u8
	req_pl := transmute([]u8)string("GET /_ping")
	testing.expect(t, exec_encode_header(&req_hdr, .Docker_Data, len(req_pl), 9), "encode docker frame")
	_ = posix.write(g2h[1], &req_hdr[0], len(req_hdr))
	_ = posix.write(g2h[1], raw_data(req_pl), c.size_t(len(req_pl)))

	parser: Exec_Fixed_Parser
	got_docker_reply := false
	rbuf: [256]u8
	for _ in 0 ..< 100 {
		n := posix.read(h2g[0], &rbuf[0], len(rbuf))
		if n > 0 {
			for pos := 0; pos < int(n); {
				cons, frame, st := exec_fixed_parser_feed(&parser, rbuf[pos:int(n)])
				if cons <= 0 do break
				pos += cons
				if st == .Frame_Ready && frame.msg_type == .Docker_Data && frame.session_id == 9 {
					testing.expect_value(t, string(frame.payload), "OK")
					got_docker_reply = true
					break
				}
			}
			if got_docker_reply do break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, mock.got_data && mock.conn_id == 9, "docker_sock_handler must receive guest frame")
	testing.expect(t, got_docker_reply, "guest hvc2 pipe must receive docker_sock reply frame")

	// 2. Test exec.sock client -> hvc2 pipe -> guest -> exec.sock client roundtrip.
	cfd := posix.socket(.UNIX, .STREAM)
	testing.expect(t, cfd >= 0, "create unix client socket")
	defer posix.close(cfd)
	addr: posix.sockaddr_un
	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for ch, idx in transmute([]u8)sock_path {
		addr.sun_path[idx] = c.char(ch)
	}
	testing.expect(t, posix.connect(cfd, (^posix.sockaddr)(&addr), size_of(addr)) == .OK, "connect to exec.sock")
	set_fd_nonblock(cfd)

	start_pl: [dynamic]u8
	defer delete(start_pl)
	testing.expect(t, exec_encode_start_payload(&start_pl, Exec_Start_Request{argv = {"/bin/true"}}), "encode exec start payload")
	start_frame: [dynamic]u8
	defer delete(start_frame)
	testing.expect(t, exec_encode_frame(&start_frame, .Start, start_pl[:], 0), "encode exec start frame")
	_ = posix.write(cfd, raw_data(start_frame), c.size_t(len(start_frame)))

	// Guest reads Start frame from h2g[0] and replies with Stdout + Exit(7) on g2h[1].
	exec_fixed_parser_reset(&parser)
	sid: u32 = 0
	for _ in 0 ..< 100 {
		n := posix.read(h2g[0], &rbuf[0], len(rbuf))
		if n > 0 {
			for pos := 0; pos < int(n); {
				cons, frame, st := exec_fixed_parser_feed(&parser, rbuf[pos:int(n)])
				if cons <= 0 do break
				pos += cons
				if st == .Frame_Ready && frame.msg_type == .Start {
					sid = frame.session_id
					break
				}
			}
			if sid != 0 do break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, sid != 0, "guest hvc2 pipe must receive Exec .Start frame with assigned session_id")

	out_pl := transmute([]u8)string("vz-exec-ok\n")
	out_hdr: [EXEC_HEADER_SIZE]u8
	_ = exec_encode_header(&out_hdr, .Stdout, len(out_pl), sid)
	_ = posix.write(g2h[1], &out_hdr[0], len(out_hdr))
	_ = posix.write(g2h[1], raw_data(out_pl), c.size_t(len(out_pl)))

	exit_pl: [4]u8
	endian.put_u32(exit_pl[:], .Little, u32(7))
	exit_hdr: [EXEC_HEADER_SIZE]u8
	_ = exec_encode_header(&exit_hdr, .Exit, len(exit_pl), sid)
	_ = posix.write(g2h[1], &exit_hdr[0], len(exit_hdr))
	_ = posix.write(g2h[1], &exit_pl[0], len(exit_pl))

	cli_parser: Exec_Fixed_Parser
	got_stdout := false
	got_exit := false
	for _ in 0 ..< 100 {
		n := posix.read(cfd, &rbuf[0], len(rbuf))
		if n > 0 {
			for pos := 0; pos < int(n); {
				cons, frame, st := exec_fixed_parser_feed(&cli_parser, rbuf[pos:int(n)])
				if cons <= 0 do break
				pos += cons
				if st == .Frame_Ready {
					if frame.msg_type == .Stdout && string(frame.payload) == "vz-exec-ok\n" {
						got_stdout = true
					} else if frame.msg_type == .Exit && len(frame.payload) == 4 {
						code, _ := endian.get_u32(frame.payload[:4], .Little)
						testing.expect_value(t, code, u32(7))
						got_exit = true
					}
				}
			}
			if got_stdout && got_exit do break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, got_stdout && got_exit, "exec.sock client must receive Stdout and Exit(7) over VZ hvc2 pipe bridge")
}

@(test)
test_vz_single_file_mount_staging_hardlink_and_copy_fallback :: proc(t: ^testing.T) {
	host_file := fmt.aprintf("/tmp/dokar-vz-singlefile-%d.txt", posix.getpid())
	defer {
		_ = os.remove(host_file)
		delete(host_file)
	}
	testing.expect(t, os.write_entire_file(host_file, transmute([]u8)string("v1")) == nil, "write host file")

	// 1. Hardlink mode (default on same APFS volume): live inode sharing.
	staged1, ok1 := vz_stage_file_mount(host_file, false, 0, force_copy = false)
	testing.expect(t, ok1, "stage single file via hardlink")
	testing.expect(t, !staged1.copied, "same-volume staging should use zero-copy hardlink")
	testing.expect(t, os.write_entire_file(staged1.stage_file, transmute([]u8)string("v2-live")) == nil, "mutate staged file")

	live_data, r1 := os.read_entire_file(host_file, context.allocator)
	testing.expect(t, r1 == nil && string(live_data) == "v2-live", "hardlink mutation must be visible immediately in host file")
	delete(live_data)

	stage_dir1 := strings.clone(staged1.stage_dir)
	defer delete(stage_dir1)
	vz_cleanup_file_mount(&staged1)
	testing.expect(t, !os.is_dir(stage_dir1), "cleanup must remove staging directory")

	// 2. Copy fallback mode (simulates cross-volume EXDEV): RW changes sync back on cleanup.
	staged2, ok2 := vz_stage_file_mount(host_file, false, 1, force_copy = true)
	testing.expect(t, ok2 && staged2.copied, "stage single file via copy fallback")
	testing.expect(t, os.write_entire_file(staged2.stage_file, transmute([]u8)string("v3-sync")) == nil, "mutate copied staged file")
	stage_dir2 := strings.clone(staged2.stage_dir)
	defer delete(stage_dir2)
	vz_cleanup_file_mount(&staged2)
	testing.expect(t, !os.is_dir(stage_dir2), "cleanup must remove fallback staging directory")

	synced_data, r2 := os.read_entire_file(host_file, context.allocator)
	testing.expect(t, r2 == nil && string(synced_data) == "v3-sync", "RW copy fallback must sync back on cleanup")
	delete(synced_data)
}
