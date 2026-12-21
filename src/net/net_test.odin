package net

import "core:c"
import "core:encoding/endian"
import "core:sys/posix"
import "core:testing"

@(private)
test_set_nonblock :: proc(fd: posix.FD) {
	flags := posix.fcntl(fd, .GETFL)
	if flags >= 0 {
		_ = posix.fcntl(fd, .SETFL, flags | posix.O_NONBLOCK)
	}
}

@(private)
test_loopback_sockaddr :: proc(port: u16) -> posix.sockaddr_in {
	sa: posix.sockaddr_in
	when ODIN_OS == .Darwin {
		sa.sin_len = size_of(posix.sockaddr_in)
	}
	sa.sin_family = .INET
	sa.sin_port = posix.in_port_t(port)
	sa.sin_addr.s_addr = posix.in_addr_t(0x7F00_0001)
	return sa
}

@(private)
test_bind_udp_loopback :: proc() -> (fd: posix.FD, port: u16, ok: bool) {
	fd = posix.socket(.INET, .DGRAM, .UDP)
	if fd < 0 {
		return -1, 0, false
	}
	test_set_nonblock(fd)
	sa := test_loopback_sockaddr(0)
	if posix.bind(fd, (^posix.sockaddr)(&sa), size_of(sa)) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	bound: posix.sockaddr_in
	blen := posix.socklen_t(size_of(bound))
	if posix.getsockname(fd, (^posix.sockaddr)(&bound), &blen) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	return fd, u16(bound.sin_port), true
}

@(private)
test_bind_tcp_loopback :: proc() -> (fd: posix.FD, port: u16, ok: bool) {
	fd = posix.socket(.INET, .STREAM, .TCP)
	if fd < 0 {
		return -1, 0, false
	}
	one: c.int = 1
	_ = posix.setsockopt(fd, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
	test_set_nonblock(fd)
	sa := test_loopback_sockaddr(0)
	if posix.bind(fd, (^posix.sockaddr)(&sa), size_of(sa)) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	if posix.listen(fd, 8) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	bound: posix.sockaddr_in
	blen := posix.socklen_t(size_of(bound))
	if posix.getsockname(fd, (^posix.sockaddr)(&bound), &blen) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	return fd, u16(bound.sin_port), true
}

@(private)
build_dhcp_request_payload :: proc(buf: []u8, msg_type: u8, xid: u32, mac: [6]u8, req_ip: [4]u8, has_req_ip: bool) -> int {
	for i in 0 ..< len(buf) {
		buf[i] = 0
	}
	buf[0] = 1
	buf[1] = 1
	buf[2] = 6
	endian.put_u32(buf[4:8], .Big, xid)
	mac_v := mac
	copy(buf[28:34], mac_v[:])
	buf[236] = DHCP_MAGIC_0
	buf[237] = DHCP_MAGIC_1
	buf[238] = DHCP_MAGIC_2
	buf[239] = DHCP_MAGIC_3

	off := 240
	buf[off] = 53
	buf[off + 1] = 1
	buf[off + 2] = msg_type
	off += 3
	if has_req_ip {
		rip := req_ip
		buf[off] = 50
		buf[off + 1] = 4
		copy(buf[off + 2 : off + 6], rip[:])
		off += 6
	}
	buf[off] = 255
	off += 1
	return off
}

@(test)
test_arp_gateway_and_dns_reply :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	guest_mac := [6]u8{0x52, 0x54, 0x00, 0xAA, 0xBB, 0xCC}
	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8

	n := build_arp_frame(tx[:], BROADCAST_MAC, guest_mac, ARP_OP_REQUEST, guest_mac, DEFAULT_GUEST_IP, {}, DEFAULT_GATEWAY_IP)
	stack_push_tx_frame(s, tx[:n])

	rx_len, got := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected ARP reply for gateway 10.0.2.2")
	if !got {
		return
	}
	eth, epay, eok := parse_eth(rx[:rx_len])
	testing.expect(t, eok && eth.ethertype == ETH_TYPE_ARP, "reply must be Ethernet ARP")
	testing.expect_value(t, eth.dst_mac, guest_mac)
	testing.expect_value(t, eth.src_mac, DEFAULT_GATEWAY_MAC)

	arp, aok := parse_arp(epay)
	testing.expect(t, aok, "valid ARP payload")
	testing.expect_value(t, arp.oper, ARP_OP_REPLY)
	testing.expect_value(t, arp.sha, DEFAULT_GATEWAY_MAC)
	testing.expect_value(t, arp.spa, DEFAULT_GATEWAY_IP)
	testing.expect_value(t, arp.tha, guest_mac)
	testing.expect_value(t, arp.tpa, DEFAULT_GUEST_IP)
	testing.expect_value(t, s.guest_mac, guest_mac)

	n = build_arp_frame(tx[:], BROADCAST_MAC, guest_mac, ARP_OP_REQUEST, guest_mac, DEFAULT_GUEST_IP, {}, DEFAULT_DNS_IP)
	stack_push_tx_frame(s, tx[:n])

	rx_len, got = stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected ARP reply for DNS 10.0.2.3")
	if got {
		_, epay2, _ := parse_eth(rx[:rx_len])
		arp2, _ := parse_arp(epay2)
		testing.expect_value(t, arp2.oper, ARP_OP_REPLY)
		testing.expect_value(t, arp2.sha, DEFAULT_GATEWAY_MAC)
		testing.expect_value(t, arp2.spa, DEFAULT_DNS_IP)
	}
}

@(test)
test_dhcp_discover_offer_request_ack :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	guest_mac := [6]u8{0x52, 0x54, 0x00, 0xDE, 0xAD, 0x01}
	xid := u32(0x1234_5678)
	dhcp_buf: [512]u8
	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8

	dlen := build_dhcp_request_payload(dhcp_buf[:], DHCP_MSG_DISCOVER, xid, guest_mac, {}, false)
	n := build_udp_frame(tx[:], BROADCAST_MAC, guest_mac, {0, 0, 0, 0}, {255, 255, 255, 255}, DHCP_CLIENT_PORT, DHCP_SERVER_PORT, dhcp_buf[:dlen], 1)
	stack_push_tx_frame(s, tx[:n])

	rx_len, got := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected DHCPOFFER reply")
	if !got {
		return
	}
	eth, epay, eok := parse_eth(rx[:rx_len])
	testing.expect(t, eok && eth.ethertype == ETH_TYPE_IPV4, "DHCPOFFER must be IPv4")
	ip, ipay, iok := parse_ipv4(epay)
	testing.expect(t, iok && ip.proto == IP_PROTO_UDP, "DHCPOFFER must be valid IPv4/UDP")
	udp, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
	testing.expect(t, uok && udp.src_port == DHCP_SERVER_PORT && udp.dst_port == DHCP_CLIENT_PORT, "DHCP ports 67->68")
	testing.expect(t, len(upay) >= DHCP_MIN_LEN, "DHCP payload min length")
	if len(upay) < DHCP_MIN_LEN {
		return
	}
	testing.expect_value(t, upay[0], u8(2))
	rx_xid, _ := endian.get_u32(upay[4:8], .Big)
	testing.expect_value(t, rx_xid, xid)
	yiaddr := [4]u8{upay[16], upay[17], upay[18], upay[19]}
	testing.expect_value(t, yiaddr, DEFAULT_GUEST_IP)

	msg_type: u8 = 0
	mask: [4]u8
	router: [4]u8
	dns: [4]u8
	lease: u32 = 0
	off := 240
	for off < len(upay) {
		opt := upay[off]
		if opt == 255 {
			break
		}
		if opt == 0 {
			off += 1
			continue
		}
		if off + 1 >= len(upay) {
			break
		}
		olen := int(upay[off + 1])
		if off + 2 + olen > len(upay) {
			break
		}
		val := upay[off + 2 : off + 2 + olen]
		switch opt {
		case 53: if olen == 1 { msg_type = val[0] }
		case 1:  if olen == 4 { copy(mask[:], val) }
		case 3:  if olen == 4 { copy(router[:], val) }
		case 6:  if olen == 4 { copy(dns[:], val) }
		case 51: if olen == 4 { lease, _ = endian.get_u32(val, .Big) }
		}
		off += 2 + olen
	}
	testing.expect_value(t, msg_type, DHCP_MSG_OFFER)
	testing.expect_value(t, mask, DEFAULT_NETMASK)
	testing.expect_value(t, router, DEFAULT_GATEWAY_IP)
	testing.expect_value(t, dns, DEFAULT_DNS_IP)
	testing.expect_value(t, lease, DHCP_LEASE_SECS)

	dlen = build_dhcp_request_payload(dhcp_buf[:], DHCP_MSG_REQUEST, xid, guest_mac, DEFAULT_GUEST_IP, true)
	n = build_udp_frame(tx[:], BROADCAST_MAC, guest_mac, {0, 0, 0, 0}, {255, 255, 255, 255}, DHCP_CLIENT_PORT, DHCP_SERVER_PORT, dhcp_buf[:dlen], 2)
	stack_push_tx_frame(s, tx[:n])

	rx_len, got = stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected DHCPACK reply")
	if !got {
		return
	}
	_, epay2, _ := parse_eth(rx[:rx_len])
	ip2, ipay2, _ := parse_ipv4(epay2)
	_, upay2, _ := parse_udp(ip2.src_ip, ip2.dst_ip, ipay2)
	testing.expect(t, len(upay2) >= DHCP_MIN_LEN, "DHCPACK min len")
	ack_type: u8 = 0
	off = 240
	for off < len(upay2) {
		opt := upay2[off]
		if opt == 255 {
			break
		}
		if opt == 0 {
			off += 1
			continue
		}
		if off + 1 >= len(upay2) {
			break
		}
		olen := int(upay2[off + 1])
		if off + 2 + olen > len(upay2) {
			break
		}
		if opt == 53 && olen == 1 {
			ack_type = upay2[off + 2]
		}
		off += 2 + olen
	}
	testing.expect_value(t, ack_type, DHCP_MSG_ACK)
}

@(test)
test_icmp_gateway_echo_reply :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	payload := "dokar-ping-test-payload-0123456789"

	n := build_icmp_frame(
		tx[:],
		DEFAULT_GATEWAY_MAC,
		DEFAULT_GUEST_MAC,
		DEFAULT_GUEST_IP,
		DEFAULT_GATEWAY_IP,
		ICMP_ECHO_REQUEST,
		0,
		0x4242,
		7,
		transmute([]u8)payload,
		10,
	)
	stack_push_tx_frame(s, tx[:n])

	rx_len, got := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected ICMP Echo Reply from gateway")
	if !got {
		return
	}
	eth, epay, eok := parse_eth(rx[:rx_len])
	testing.expect(t, eok && eth.ethertype == ETH_TYPE_IPV4, "valid Ethernet")
	ip, ipay, iok := parse_ipv4(epay)
	testing.expect(t, iok && ip.proto == IP_PROTO_ICMP, "valid IPv4/ICMP")
	testing.expect_value(t, ip.src_ip, DEFAULT_GATEWAY_IP)
	testing.expect_value(t, ip.dst_ip, DEFAULT_GUEST_IP)
	icmp, rpay, icok := parse_icmp(ipay)
	testing.expect(t, icok, "valid ICMP checksum")
	testing.expect_value(t, icmp.type, ICMP_ECHO_REPLY)
	testing.expect_value(t, icmp.code, u8(0))
	testing.expect_value(t, icmp.id, u16(0x4242))
	testing.expect_value(t, icmp.seq, u16(7))
	testing.expect_value(t, string(rpay), payload)
}

@(test)
test_udp_nat_loopback_echo_and_dns_forwarder :: proc(t: ^testing.T) {
	echo_fd, echo_port, ok := test_bind_udp_loopback()
	testing.expect(t, ok, "bind loopback UDP echo server")
	if !ok {
		return
	}
	defer posix.close(echo_fd)

	dns_fd, dns_port, dok := test_bind_udp_loopback()
	testing.expect(t, dok, "bind loopback mock DNS server")
	if !dok {
		return
	}
	defer posix.close(dns_fd)

	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{
		upstream_dns_ip   = {127, 0, 0, 1},
		upstream_dns_port = dns_port,
	})
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8

	msg := "hello-udp-nat-loopback"
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, 40001, echo_port, transmute([]u8)msg, 20)
	stack_push_tx_frame(s, tx[:n])

	srv_buf: [512]u8
	peer: posix.sockaddr_in
	plen := posix.socklen_t(size_of(peer))
	pfd := posix.pollfd{fd = echo_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn := posix.recvfrom(echo_fd, &srv_buf[0], len(srv_buf), {}, (^posix.sockaddr)(&peer), &plen)
	testing.expect_value(t, int(rn), len(msg))
	if rn > 0 {
		testing.expect_value(t, string(srv_buf[:rn]), msg)
		_ = posix.sendto(echo_fd, &srv_buf[0], c.size_t(rn), {}, (^posix.sockaddr)(&peer), plen)
	}

	_ = stack_poll(s, 200)
	rx_len, got := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected echoed UDP frame from NAT")
	if got {
		_, epay, eok := parse_eth(rx[:rx_len])
		ip, ipay, iok := parse_ipv4(epay)
		udp, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, eok && iok && uok, "valid Eth/IPv4/UDP reply")
		testing.expect_value(t, ip.src_ip, [4]u8{127, 0, 0, 1})
		testing.expect_value(t, ip.dst_ip, DEFAULT_GUEST_IP)
		testing.expect_value(t, udp.src_port, echo_port)
		testing.expect_value(t, udp.dst_port, u16(40001))
		testing.expect_value(t, string(upay), msg)
	}

	dns_query := "DNS-QUERY-XYZ"
	dns_resp := "DNS-RESP-10-0-2-3"
	n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 53001, 53, transmute([]u8)dns_query, 21)
	stack_push_tx_frame(s, tx[:n])

	plen = posix.socklen_t(size_of(peer))
	pfd = posix.pollfd{fd = dns_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn = posix.recvfrom(dns_fd, &srv_buf[0], len(srv_buf), {}, (^posix.sockaddr)(&peer), &plen)
	testing.expect_value(t, int(rn), len(dns_query))
	if rn > 0 {
		resp_bytes := transmute([]u8)dns_resp
		_ = posix.sendto(dns_fd, raw_data(resp_bytes), c.size_t(len(resp_bytes)), {}, (^posix.sockaddr)(&peer), plen)
	}

	_ = stack_poll(s, 200)
	rx_len, got = stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected DNS reply from 10.0.2.3:53")
	if got {
		_, epay, _ := parse_eth(rx[:rx_len])
		ip, ipay, _ := parse_ipv4(epay)
		udp, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, uok, "valid DNS UDP checksum")
		testing.expect_value(t, ip.src_ip, DEFAULT_DNS_IP)
		testing.expect_value(t, udp.src_port, u16(53))
		testing.expect_value(t, ip.dst_ip, DEFAULT_GUEST_IP)
		testing.expect_value(t, udp.dst_port, u16(53001))
		testing.expect_value(t, string(upay), dns_resp)
	}
}

@(test)
test_tcp_nat_outbound_loopback_echo_and_rst :: proc(t: ^testing.T) {
	srv_fd, srv_port, ok := test_bind_tcp_loopback()
	testing.expect(t, ok, "bind loopback TCP server")
	if !ok {
		return
	}
	defer posix.close(srv_fd)

	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	guest_port := u16(45001)
	guest_seq := u32(0x1000_0000)

	n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, guest_port, srv_port, guest_seq, 0, TCP_SYN, 32768, TCP_MSS, nil, 30)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += 1

	conn_fd := posix.FD(-1)
	defer if conn_fd >= 0 { posix.close(conn_fd) }

	got_synack := false
	srv_seq: u32 = 0
	for _ in 0 ..< 20 {
		if conn_fd < 0 {
			peer: posix.sockaddr_in
			plen := posix.socklen_t(size_of(peer))
			cfd := posix.accept(srv_fd, (^posix.sockaddr)(&peer), &plen)
			if cfd >= 0 {
				conn_fd = cfd
				test_set_nonblock(conn_fd)
			}
		}
		_ = stack_poll(s, 20)
		for {
			rx_len, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rx_len])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if tok && (tcp.flags & (TCP_SYN | TCP_ACK)) == (TCP_SYN | TCP_ACK) {
				testing.expect_value(t, tcp.ack, guest_seq)
				srv_seq = tcp.seq + 1
				got_synack = true
			}
		}
		if got_synack && conn_fd >= 0 {
			break
		}
	}
	testing.expect(t, got_synack && conn_fd >= 0, "TCP 3-way handshake must produce SYN-ACK and accepted host socket")
	if !got_synack || conn_fd < 0 {
		return
	}

	payload := "dokar-outbound-tcp-data-12345"
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, guest_port, srv_port, guest_seq, srv_seq, TCP_ACK | TCP_PSH, 32768, 0, transmute([]u8)payload, 31)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += u32(len(payload))

	srv_buf: [256]u8
	pfd := posix.pollfd{fd = conn_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn := posix.recv(conn_fd, &srv_buf[0], len(srv_buf), {})
	testing.expect_value(t, int(rn), len(payload))
	if rn > 0 {
		testing.expect_value(t, string(srv_buf[:rn]), payload)
		_ = posix.send(conn_fd, &srv_buf[0], c.size_t(rn), {.NOSIGNAL})
	}

	echoed: [256]u8
	echoed_len := 0
	for _ in 0 ..< 20 {
		_ = stack_poll(s, 20)
		for {
			rx_len, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rx_len])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, tpay, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if tok && len(tpay) > 0 {
				copy(echoed[echoed_len:], tpay)
				echoed_len += len(tpay)
				srv_seq += u32(len(tpay))
			}
		}
		if echoed_len >= len(payload) {
			break
		}
	}
	testing.expect_value(t, string(echoed[:echoed_len]), payload)

	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, guest_port, srv_port, guest_seq, srv_seq, TCP_FIN | TCP_ACK, 32768, 0, nil, 32)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += 1

	pfd = posix.pollfd{fd = conn_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	eof_n := posix.recv(conn_fd, &srv_buf[0], len(srv_buf), {})
	testing.expect_value(t, int(eof_n), 0)

	tmp_fd, closed_port, cok := test_bind_tcp_loopback()
	testing.expect(t, cok, "allocate ephemeral port to close")
	if cok {
		posix.close(tmp_fd)
	}
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, 45099, closed_port, 0x2000, 0, TCP_SYN, 32768, TCP_MSS, nil, 33)
	stack_push_tx_frame(s, tx[:n])

	got_rst := false
	for _ in 0 ..< 20 {
		_ = stack_poll(s, 20)
		for {
			rx_len, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rx_len])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if tok && tcp.src_port == closed_port && (tcp.flags & TCP_RST) != 0 {
				got_rst = true
			}
		}
		if got_rst {
			break
		}
	}
	testing.expect(t, got_rst, "SYN to closed port must emit TCP RST")
}

@(test)
test_tcp_inbound_port_forward_end_to_end :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	bound_port, pf_ok := stack_add_port_forward(s, 0, 8080)
	testing.expect(t, pf_ok && bound_port > 0, "register loopback port forward -> guest :8080")
	if !pf_ok {
		return
	}

	cli_fd := posix.socket(.INET, .STREAM, .TCP)
	testing.expect(t, cli_fd >= 0, "host client socket")
	if cli_fd < 0 {
		return
	}
	defer posix.close(cli_fd)
	test_set_nonblock(cli_fd)

	sa := test_loopback_sockaddr(bound_port)
	_ = posix.connect(cli_fd, (^posix.sockaddr)(&sa), size_of(sa))

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	got_syn := false
	host_peer_port: u16 = 0
	host_seq: u32 = 0
	for _ in 0 ..< 20 {
		_ = stack_poll(s, 20)
		rx_len, has := stack_pop_rx_frame(s, rx[:])
		if !has {
			continue
		}
		_, epay, _ := parse_eth(rx[:rx_len])
		ip, ipay, _ := parse_ipv4(epay)
		tcp, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
		if tok && tcp.dst_port == 8080 && (tcp.flags & TCP_SYN) != 0 {
			testing.expect_value(t, ip.dst_ip, DEFAULT_GUEST_IP)
			testing.expect_value(t, ip.src_ip, DEFAULT_GATEWAY_IP)
			host_peer_port = tcp.src_port
			host_seq = tcp.seq + 1
			got_syn = true
			break
		}
	}
	testing.expect(t, got_syn, "inbound connection must emit SYN to guest :8080")
	if !got_syn {
		return
	}

	guest_seq := u32(0x7000_0000)
	n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 8080, host_peer_port, guest_seq, host_seq, TCP_SYN | TCP_ACK, 32768, TCP_MSS, nil, 40)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += 1

	rx_len, got_ack := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got_ack, "stack must complete inbound handshake with ACK")
	if got_ack {
		_, epay, _ := parse_eth(rx[:rx_len])
		ip, ipay, _ := parse_ipv4(epay)
		tcp, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, tok && (tcp.flags & TCP_ACK) != 0 && tcp.ack == guest_seq, "valid handshake ACK")
	}

	req := "GET /health HTTP/1.1\r\n\r\n"
	req_bytes := transmute([]u8)req
	pfd := posix.pollfd{fd = cli_fd, events = {.OUT}}
	_ = posix.poll(&pfd, 1, 200)
	_ = posix.send(cli_fd, raw_data(req_bytes), c.size_t(len(req_bytes)), {.NOSIGNAL})

	recv_guest: [256]u8
	recv_guest_len := 0
	for _ in 0 ..< 20 {
		_ = stack_poll(s, 20)
		for {
			rl, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rl])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, tpay, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if tok && len(tpay) > 0 {
				copy(recv_guest[recv_guest_len:], tpay)
				recv_guest_len += len(tpay)
				host_seq += u32(len(tpay))
			}
		}
		if recv_guest_len >= len(req) {
			break
		}
	}
	testing.expect_value(t, string(recv_guest[:recv_guest_len]), req)

	resp := "HTTP/1.1 200 OK\r\n\r\nok"
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 8080, host_peer_port, guest_seq, host_seq, TCP_PSH | TCP_ACK, 32768, 0, transmute([]u8)resp, 41)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += u32(len(resp))

	cli_buf: [256]u8
	pfd = posix.pollfd{fd = cli_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn := posix.recv(cli_fd, &cli_buf[0], len(cli_buf), {})
	testing.expect_value(t, int(rn), len(resp))
	if rn > 0 {
		testing.expect_value(t, string(cli_buf[:rn]), resp)
	}
}

@(test)
test_malformed_frames_dropped_without_panic :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	stack_push_tx_frame(s, nil)
	short := [5]u8{1, 2, 3, 4, 5}
	stack_push_tx_frame(s, short[:])

	tx: [FRAME_BUF_SIZE]u8
	n := build_icmp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, ICMP_ECHO_REQUEST, 0, 1, 1, nil, 50)
	tx[ETH_HDR_LEN + 10] ~= 0xFF
	stack_push_tx_frame(s, tx[:n])

	trunc_arp: [ETH_HDR_LEN + 4]u8
	write_eth_hdr(trunc_arp[:ETH_HDR_LEN], BROADCAST_MAC, DEFAULT_GUEST_MAC, ETH_TYPE_ARP)
	stack_push_tx_frame(s, trunc_arp[:])

	testing.expect_value(t, stack_rx_pending(s), 0)
	testing.expect(t, s.stats.malformed_dropped >= 3, "malformed frames must be counted and dropped")
}

@(test)
test_tcp_multi_segment_mss_and_full_teardown :: proc(t: ^testing.T) {
	srv_fd, srv_port, ok := test_bind_tcp_loopback()
	testing.expect(t, ok, "bind loopback TCP server")
	if !ok {
		return
	}
	defer posix.close(srv_fd)

	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	guest_port := u16(46001)
	guest_seq := u32(0x3000_0000)

	// Connect
	n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, guest_port, srv_port, guest_seq, 0, TCP_SYN, 16384, TCP_MSS, nil, 60)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += 1

	conn_fd := posix.FD(-1)
	defer if conn_fd >= 0 { posix.close(conn_fd) }
	srv_seq: u32 = 0
	got_synack := false
	for _ in 0 ..< 20 {
		if conn_fd < 0 {
			peer: posix.sockaddr_in
			plen := posix.socklen_t(size_of(peer))
			cfd := posix.accept(srv_fd, (^posix.sockaddr)(&peer), &plen)
			if cfd >= 0 {
				conn_fd = cfd
				test_set_nonblock(conn_fd)
			}
		}
		_ = stack_poll(s, 20)
		for {
			rl, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rl])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if tok && (tcp.flags & (TCP_SYN | TCP_ACK)) == (TCP_SYN | TCP_ACK) {
				srv_seq = tcp.seq + 1
				got_synack = true
			}
		}
		if got_synack && conn_fd >= 0 {
			break
		}
	}
	testing.expect(t, got_synack && conn_fd >= 0, "handshake complete")
	if !got_synack || conn_fd < 0 {
		return
	}

	// Complete 3-way handshake
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, guest_port, srv_port, guest_seq, srv_seq, TCP_ACK, 16384, 0, nil, 61)
	stack_push_tx_frame(s, tx[:n])

	// Host sends 4096 bytes (> 2 * MSS) -> must arrive segmented <= 1460 bytes per segment
	BIG_LEN :: 4096
	expected: [BIG_LEN]u8
	for i in 0 ..< BIG_LEN {
		expected[i] = u8((i * 31 + 7) & 0xFF)
	}
	sent_total := 0
	for sent_total < BIG_LEN {
		sn := posix.send(conn_fd, &expected[sent_total], c.size_t(BIG_LEN - sent_total), {.NOSIGNAL})
		if sn > 0 {
			sent_total += int(sn)
		}
	}

	got_buf: [BIG_LEN]u8
	got_len := 0
	seg_count := 0
	for _ in 0 ..< 40 {
		_ = stack_poll(s, 20)
		for {
			rl, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rl])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, tpay, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if tok && len(tpay) > 0 {
				testing.expect(t, len(tpay) <= int(TCP_MSS), "segment must respect MSS 1460")
				testing.expect_value(t, tcp.seq, srv_seq)
				copy(got_buf[got_len:], tpay)
				got_len += len(tpay)
				srv_seq += u32(len(tpay))
				seg_count += 1
			}
		}
		// Guest ACKs received bytes to keep window open
		if got_len > 0 {
			n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, guest_port, srv_port, guest_seq, srv_seq, TCP_ACK, 16384, 0, nil, 62)
			stack_push_tx_frame(s, tx[:n])
		}
		if got_len >= BIG_LEN {
			break
		}
	}
	testing.expect_value(t, got_len, BIG_LEN)
	testing.expect(t, seg_count >= 3, "4096 bytes must span >= 3 MSS segments")
	testing.expect_value(t, got_buf, expected)

	// Full teardown: host closes -> stack sends FIN|ACK -> guest sends FIN|ACK -> flow closes
	posix.close(conn_fd)
	conn_fd = -1

	got_fin := false
	for _ in 0 ..< 20 {
		_ = stack_poll(s, 20)
		for {
			rl, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rl])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if tok && (tcp.flags & TCP_FIN) != 0 {
				srv_seq = tcp.seq + 1
				got_fin = true
			}
		}
		if got_fin {
			break
		}
	}
	testing.expect(t, got_fin, "host close must emit FIN|ACK to guest")

	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, {127, 0, 0, 1}, guest_port, srv_port, guest_seq, srv_seq, TCP_FIN | TCP_ACK, 16384, 0, nil, 63)
	stack_push_tx_frame(s, tx[:n])

	// Verify all TCP flow slots are cleanly closed
	active_tcp := 0
	for i in 0 ..< MAX_TCP_FLOWS {
		if s.tcp_flows.state[i] != .Closed {
			active_tcp += 1
		}
	}
	testing.expect_value(t, active_tcp, 0)
}
