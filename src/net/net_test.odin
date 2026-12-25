package net

import "core:c"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"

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
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 40001, echo_port, transmute([]u8)msg, 20)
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
		testing.expect_value(t, ip.src_ip, DEFAULT_GATEWAY_IP)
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

	n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, 0, TCP_SYN, 32768, TCP_MSS, nil, 30)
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
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, srv_seq, TCP_ACK | TCP_PSH, 32768, 0, transmute([]u8)payload, 31)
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

	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, srv_seq, TCP_FIN | TCP_ACK, 32768, 0, nil, 32)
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
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 45099, closed_port, 0x2000, 0, TCP_SYN, 32768, TCP_MSS, nil, 33)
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
	n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, 0, TCP_SYN, 16384, TCP_MSS, nil, 60)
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
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, srv_seq, TCP_ACK, 16384, 0, nil, 61)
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
			n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, srv_seq, TCP_ACK, 16384, 0, nil, 62)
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

	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, srv_seq, TCP_FIN | TCP_ACK, 16384, 0, nil, 63)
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

@(private)
test_build_dns_query :: proc(buf: []u8, id: u16, name: string, qtype: u16, qclass: u16 = DNS_CLASS_IN, add_edns: bool = false) -> int {
	for i in 0 ..< DNS_HDR_LEN {
		buf[i] = 0
	}
	endian.put_u16(buf[0:2], .Big, id)
	endian.put_u16(buf[2:4], .Big, 0x0100) // RD=1 standard query
	endian.put_u16(buf[4:6], .Big, 1) // QDCOUNT=1
	if add_edns {
		endian.put_u16(buf[10:12], .Big, 1) // ARCOUNT=1
	}
	off := DNS_HDR_LEN
	s := name
	if len(s) > 0 && s[len(s) - 1] == '.' {
		s = s[:len(s) - 1]
	}
	start := 0
	for start <= len(s) {
		end := start
		for end < len(s) && s[end] != '.' {
			end += 1
		}
		llen := end - start
		if llen > 0 {
			buf[off] = u8(llen)
			off += 1
			for k in 0 ..< llen {
				buf[off] = s[start + k]
				off += 1
			}
		}
		if end >= len(s) {
			break
		}
		start = end + 1
	}
	buf[off] = 0
	off += 1
	endian.put_u16(buf[off : off + 2], .Big, qtype)
	off += 2
	endian.put_u16(buf[off : off + 2], .Big, qclass)
	off += 2
	if add_edns {
		// Minimal EDNS0 OPT RR (root=0, type=41, udp_size=4096, ext_rcode=0, rdlen=0)
		buf[off] = 0
		endian.put_u16(buf[off + 1 : off + 3], .Big, 41)
		endian.put_u16(buf[off + 3 : off + 5], .Big, 4096)
		endian.put_u32(buf[off + 5 : off + 9], .Big, 0)
		endian.put_u16(buf[off + 9 : off + 11], .Big, 0)
		off += 11
	}
	return off
}

@(test)
test_local_dns_host_docker_and_dokar_internal :: proc(t: ^testing.T) {
	dns_fd, dns_port, dok := test_bind_udp_loopback()
	testing.expect(t, dok, "bind mock upstream DNS server")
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

	testing.expect(t, is_local_host_dns_name("host.docker.internal"), "lowercase host.docker.internal")
	testing.expect(t, is_local_host_dns_name("HOST.DOCKER.INTERNAL."), "uppercase + trailing dot")
	testing.expect(t, is_local_host_dns_name("host.dokar.internal"), "host.dokar.internal")
	testing.expect(t, is_local_host_dns_name("Host.Dokar.Internal."), "mixed case host.dokar.internal.")
	testing.expect(t, !is_local_host_dns_name("sub.host.docker.internal"), "subdomain must not match")
	testing.expect(t, !is_local_host_dns_name("example.com"), "external domain must not match")

	qbuf: [256]u8
	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8

	// 1. A queries for host.docker.internal, HOST.DOKAR.INTERNAL., and with EDNS0 OPT record
	a_cases := [?]struct {
		id:   u16,
		name: string,
		edns: bool,
	}{
		{0x1111, "host.docker.internal", false},
		{0x2222, "HOST.DOKAR.INTERNAL.", false},
		{0x3333, "Host.Docker.Internal.", true},
	}
	for tc, idx in a_cases {
		qlen := test_build_dns_query(qbuf[:], tc.id, tc.name, DNS_TYPE_A, DNS_CLASS_IN, tc.edns)
		n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, u16(54000 + idx), 53, qbuf[:qlen], u16(100 + idx))
		stack_push_tx_frame(s, tx[:n])

		rx_len, got := stack_pop_rx_frame(s, rx[:])
		testing.expect(t, got, "expected immediate synthesized DNS A reply")
		if !got {
			continue
		}
		_, epay, eok := parse_eth(rx[:rx_len])
		ip, ipay, iok := parse_ipv4(epay)
		udp, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, eok && iok && uok, "valid DNS UDP response frame")
		testing.expect_value(t, ip.src_ip, DEFAULT_DNS_IP)
		testing.expect_value(t, udp.src_port, u16(53))
		testing.expect_value(t, udp.dst_port, u16(54000 + idx))
		testing.expect(t, len(upay) >= DNS_HDR_LEN + 16, "A answer RR present")
		if len(upay) >= DNS_HDR_LEN + 16 {
			rid, _ := endian.get_u16(upay[0:2], .Big)
			rflags, _ := endian.get_u16(upay[2:4], .Big)
			rqd, _ := endian.get_u16(upay[4:6], .Big)
			ran, _ := endian.get_u16(upay[6:8], .Big)
			rns, _ := endian.get_u16(upay[8:10], .Big)
			rar, _ := endian.get_u16(upay[10:12], .Big)
			testing.expect_value(t, rid, tc.id)
			testing.expect_value(t, rflags & 0x840F, u16(0x8400)) // QR=1, AA=1, RCODE=0 (NOERROR)
			testing.expect_value(t, rqd, u16(1))
			testing.expect_value(t, ran, u16(1))
			testing.expect_value(t, rns, u16(0))
			testing.expect_value(t, rar, u16(0))
			ans := upay[len(upay) - 16:]
			rtype, _ := endian.get_u16(ans[2:4], .Big)
			rclass, _ := endian.get_u16(ans[4:6], .Big)
			rttl, _ := endian.get_u32(ans[6:10], .Big)
			rdlen, _ := endian.get_u16(ans[10:12], .Big)
			testing.expect_value(t, rtype, DNS_TYPE_A)
			testing.expect_value(t, rclass, DNS_CLASS_IN)
			testing.expect_value(t, rttl, DNS_LOCAL_TTL)
			testing.expect_value(t, rdlen, u16(4))
			testing.expect_value(t, [4]u8{ans[12], ans[13], ans[14], ans[15]}, DEFAULT_GATEWAY_IP)
		}
	}

	// 2. AAAA queries must return clean NODATA (NOERROR, ANCOUNT=0) with zero upstream traffic
	aaaa_cases := [?]string{"host.docker.internal", "HOST.DOKAR.INTERNAL"}
	for name, idx in aaaa_cases {
		qlen := test_build_dns_query(qbuf[:], u16(0x4400 + idx), name, DNS_TYPE_AAAA)
		n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, u16(54100 + idx), 53, qbuf[:qlen], u16(110 + idx))
		stack_push_tx_frame(s, tx[:n])

		rx_len, got := stack_pop_rx_frame(s, rx[:])
		testing.expect(t, got, "expected immediate NODATA reply for AAAA")
		if got {
			_, epay, _ := parse_eth(rx[:rx_len])
			ip, ipay, _ := parse_ipv4(epay)
			_, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
			testing.expect(t, uok && len(upay) >= DNS_HDR_LEN, "valid NODATA UDP frame")
			if len(upay) >= DNS_HDR_LEN {
				rflags, _ := endian.get_u16(upay[2:4], .Big)
				ran, _ := endian.get_u16(upay[6:8], .Big)
				testing.expect_value(t, rflags & 0x840F, u16(0x8400)) // QR=1, AA=1, NOERROR
				testing.expect_value(t, ran, u16(0))                  // NODATA
			}
		}
	}

	// Confirm none of the local queries leaked to upstream DNS
	srv_buf: [256]u8
	peer: posix.sockaddr_in
	plen := posix.socklen_t(size_of(peer))
	leaked := posix.recvfrom(dns_fd, &srv_buf[0], len(srv_buf), {}, (^posix.sockaddr)(&peer), &plen)
	testing.expect(t, leaked < 0, "local host.*.internal queries must never hit upstream DNS")
	testing.expect_value(t, s.stats.dns_local_replies, u64(5))

	// 3. Non-local domain forwards cleanly to upstream DNS
	qlen := test_build_dns_query(qbuf[:], 0x5555, "example.com", DNS_TYPE_A)
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 54200, 53, qbuf[:qlen], 120)
	stack_push_tx_frame(s, tx[:n])
	testing.expect_value(t, stack_rx_pending(s), 0)

	pfd := posix.pollfd{fd = dns_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	plen = posix.socklen_t(size_of(peer))
	rn := posix.recvfrom(dns_fd, &srv_buf[0], len(srv_buf), {}, (^posix.sockaddr)(&peer), &plen)
	testing.expect_value(t, int(rn), qlen)

	// 4. Split-DNS domain suffix selection (longest match wins, boundary respected)
	s.upstream_dns_ip = {192, 168, 1, 1}
	dns_cfg := parse_scutil_dns(transmute([]u8)string(
		"DNS configuration\n" +
		"resolver #1\n" +
		"  nameserver[0] : 192.168.1.1\n" +
		"  reach : 0x00000002 (Reachable)\n" +
		"resolver #2\n" +
		"  domain : corp.internal\n" +
		"  nameserver[0] : 10.50.0.53\n" +
		"  reach : 0x00000003 (Reachable,Transient Connection)\n" +
		"resolver #3\n" +
		"  domain : deep.corp.internal\n" +
		"  nameserver[0] : 10.50.1.53\n" +
		"  reach : 0x00000003 (Reachable,Transient Connection)\n",
	))
	s.dns_routes = dns_cfg.routes
	s.dns_route_count = dns_cfg.route_count

	q1 := test_build_dns_query(qbuf[:], 1, "api.corp.internal", DNS_TYPE_A)
	testing.expect_value(t, dns_select_upstream_ip(s, qbuf[:q1]), [4]u8{10, 50, 0, 53})
	q2 := test_build_dns_query(qbuf[:], 2, "svc.deep.corp.internal", DNS_TYPE_A)
	testing.expect_value(t, dns_select_upstream_ip(s, qbuf[:q2]), [4]u8{10, 50, 1, 53})
	q3 := test_build_dns_query(qbuf[:], 3, "evilcorp.internal", DNS_TYPE_A)
	testing.expect_value(t, dns_select_upstream_ip(s, qbuf[:q3]), [4]u8{192, 168, 1, 1})
	q4 := test_build_dns_query(qbuf[:], 4, "example.com", DNS_TYPE_A)
	testing.expect_value(t, dns_select_upstream_ip(s, qbuf[:q4]), [4]u8{192, 168, 1, 1})
}

@(test)
test_gateway_ip_nat_translation_tcp_and_udp :: proc(t: ^testing.T) {
	udp_fd, udp_port, uok := test_bind_udp_loopback()
	testing.expect(t, uok, "bind host loopback UDP server")
	if !uok {
		return
	}
	defer posix.close(udp_fd)

	tcp_fd, tcp_port, tok := test_bind_tcp_loopback()
	testing.expect(t, tok, "bind host loopback TCP server")
	if !tok {
		return
	}
	defer posix.close(tcp_fd)

	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{upstream_dns_ip = {127, 0, 0, 1}, upstream_dns_port = 53})
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8

	// 1. UDP addressed to 10.0.2.2 -> translated to host 127.0.0.1, reply rewrites src_ip back to 10.0.2.2
	umsg := "hello-gateway-udp-10.0.2.2"
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 41001, udp_port, transmute([]u8)umsg, 200)
	stack_push_tx_frame(s, tx[:n])

	srv_buf: [256]u8
	peer: posix.sockaddr_in
	plen := posix.socklen_t(size_of(peer))
	pfd := posix.pollfd{fd = udp_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn := posix.recvfrom(udp_fd, &srv_buf[0], len(srv_buf), {}, (^posix.sockaddr)(&peer), &plen)
	testing.expect_value(t, int(rn), len(umsg))
	if rn > 0 {
		testing.expect_value(t, string(srv_buf[:rn]), umsg)
		_ = posix.sendto(udp_fd, &srv_buf[0], c.size_t(rn), {}, (^posix.sockaddr)(&peer), plen)
	}

	_ = stack_poll(s, 200)
	rx_len, got := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got, "expected UDP reply from 10.0.2.2")
	if got {
		_, epay, _ := parse_eth(rx[:rx_len])
		ip, ipay, _ := parse_ipv4(epay)
		udp, upay, parse_ok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, parse_ok, "valid UDP reply checksum")
		testing.expect_value(t, ip.src_ip, DEFAULT_GATEWAY_IP)
		testing.expect_value(t, udp.src_port, udp_port)
		testing.expect_value(t, udp.dst_port, u16(41001))
		testing.expect_value(t, string(upay), umsg)
	}

	// 2. TCP addressed to 10.0.2.2 -> translated to host 127.0.0.1, replies arrive from 10.0.2.2
	guest_port := u16(47001)
	guest_seq := u32(0x5000_0000)
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, tcp_port, guest_seq, 0, TCP_SYN, 32768, TCP_MSS, nil, 201)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += 1

	conn_fd := posix.FD(-1)
	defer if conn_fd >= 0 { posix.close(conn_fd) }
	srv_seq: u32 = 0
	got_synack := false
	for _ in 0 ..< 20 {
		if conn_fd < 0 {
			cpeer: posix.sockaddr_in
			cplen := posix.socklen_t(size_of(cpeer))
			cfd := posix.accept(tcp_fd, (^posix.sockaddr)(&cpeer), &cplen)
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
			tcp, _, p_ok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if p_ok && (tcp.flags & (TCP_SYN | TCP_ACK)) == (TCP_SYN | TCP_ACK) {
				testing.expect_value(t, ip.src_ip, DEFAULT_GATEWAY_IP)
				srv_seq = tcp.seq + 1
				got_synack = true
			}
		}
		if got_synack && conn_fd >= 0 {
			break
		}
	}
	testing.expect(t, got_synack && conn_fd >= 0, "TCP to 10.0.2.2 must connect to host 127.0.0.1")
	if !got_synack || conn_fd < 0 {
		return
	}

	tmsg := "hello-gateway-tcp-10.0.2.2"
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, tcp_port, guest_seq, srv_seq, TCP_PSH | TCP_ACK, 32768, 0, transmute([]u8)tmsg, 202)
	stack_push_tx_frame(s, tx[:n])
	guest_seq += u32(len(tmsg))

	pfd = posix.pollfd{fd = conn_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn = posix.recv(conn_fd, &srv_buf[0], len(srv_buf), {})
	testing.expect_value(t, int(rn), len(tmsg))
	if rn > 0 {
		testing.expect_value(t, string(srv_buf[:rn]), tmsg)
		_ = posix.send(conn_fd, &srv_buf[0], c.size_t(rn), {.NOSIGNAL})
	}

	echoed: [128]u8
	echoed_len := 0
	for _ in 0 ..< 20 {
		_ = stack_poll(s, 20)
		for {
			rl, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, _ := parse_eth(rx[:rl])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, tpay, p_ok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			if p_ok && len(tpay) > 0 {
				testing.expect_value(t, ip.src_ip, DEFAULT_GATEWAY_IP)
				copy(echoed[echoed_len:], tpay)
				echoed_len += len(tpay)
				srv_seq += u32(len(tpay))
			}
		}
		if echoed_len >= len(tmsg) {
			break
		}
	}
	testing.expect_value(t, string(echoed[:echoed_len]), tmsg)
}

@(test)
test_scutil_dns_parser_and_fallbacks :: proc(t: ^testing.T) {
	// 1. Realistic macOS VPN + scoped IPv6/IPv4 + mdns + duplicate entries
	sample_vpn :=
		"DNS configuration\n" +
		"\n" +
		"resolver #1\n" +
		"  nameserver[0] : 10.10.240.1\n" +
		"  if_index : 23 (utun4)\n" +
		"  flags    : Supplemental, Request A records\n" +
		"  reach    : 0x00000003 (Reachable,Transient Connection)\n" +
		"  order    : 101400\n" +
		"\n" +
		"resolver #2\n" +
		"  nameserver[0] : 10.10.240.1\n" +
		"  nameserver[1] : 10.10.240.2\n" +
		"  if_index : 23 (utun4)\n" +
		"  flags    : Request A records\n" +
		"  reach    : 0x00000003 (Reachable,Transient Connection)\n" +
		"  order    : 200000\n" +
		"\n" +
		"resolver #3\n" +
		"  domain   : local\n" +
		"  options  : mdns\n" +
		"  nameserver[0] : 224.0.0.251\n" +
		"  reach    : 0x00000002 (Reachable)\n" +
		"\n" +
		"resolver #4\n" +
		"  nameserver[0] : 198.51.100.9\n" +
		"  reach    : 0x00000000 (Not Reachable)\n" +
		"\n" +
		"DNS configuration (for scoped queries)\n" +
		"\n" +
		"resolver #1\n" +
		"  search domain[0] : home.arpa\n" +
		"  nameserver[0] : 2400:4050:9820:db00:a10:86ff:fe2a:7108\n" +
		"  nameserver[1] : 192.168.10.1\n" +
		"  if_index : 14 (en0)\n" +
		"  flags    : Scoped, Request A records, Request AAAA records\n" +
		"  reach    : 0x00020002 (Reachable,Directly Reachable Address)\n" +
		"\n" +
		"resolver #2\n" +
		"  nameserver[0] : 10.10.240.1\n" +
		"  if_index : 23 (utun4)\n" +
		"  flags    : Scoped, Request A records\n" +
		"  reach    : 0x00000003 (Reachable,Transient Connection)\n"

	cfg := parse_scutil_dns(transmute([]u8)sample_vpn)
	testing.expect_value(t, cfg.server_count, 3)
	testing.expect_value(t, cfg.servers[0], [4]u8{10, 10, 240, 1})
	testing.expect_value(t, cfg.servers[1], [4]u8{10, 10, 240, 2})
	testing.expect_value(t, cfg.servers[2], [4]u8{192, 168, 10, 1})
	testing.expect_value(t, cfg.route_count, 0)

	// 2. Tailscale MagicDNS + corporate split-DNS
	sample_split :=
		"DNS configuration\n" +
		"resolver #1\n" +
		"  search domain[0] : tail1234.ts.net\n" +
		"  nameserver[0] : fe80::1%en0\n" +
		"  nameserver[1] : 192.168.1.1\n" +
		"  reach : 0x00020002 (Reachable)\n" +
		"resolver #2\n" +
		"  domain : Tail1234.TS.NET.\n" +
		"  nameserver[0] : 100.100.100.100\n" +
		"  flags : Supplemental, Request A records\n" +
		"  reach : 0x00000002 (Reachable)\n" +
		"resolver #3\n" +
		"  domain : corp.internal\n" +
		"  nameserver[0] : 10.50.0.53\n" +
		"  flags : Supplemental, Request A records\n" +
		"  reach : 0x00000003 (Reachable,Transient Connection)\n"

	cfg_split := parse_scutil_dns(transmute([]u8)sample_split)
	testing.expect_value(t, cfg_split.server_count, 1)
	testing.expect_value(t, cfg_split.servers[0], [4]u8{192, 168, 1, 1})
	testing.expect_value(t, cfg_split.route_count, 2)
	if cfg_split.route_count == 2 {
		testing.expect_value(t, string(cfg_split.routes[0].domain[:cfg_split.routes[0].domain_len]), "tail1234.ts.net")
		testing.expect_value(t, cfg_split.routes[0].dns_ip, [4]u8{100, 100, 100, 100})
		testing.expect_value(t, string(cfg_split.routes[1].domain[:cfg_split.routes[1].domain_len]), "corp.internal")
		testing.expect_value(t, cfg_split.routes[1].dns_ip, [4]u8{10, 50, 0, 53})
	}

	// 3. Global IPv6-only falls through to scoped IPv4 resolver cleanly
	sample_v6_primary :=
		"DNS configuration\n" +
		"resolver #1\n" +
		"  nameserver[0] : 2001:4860:4860::8888\n" +
		"  reach : 0x00000002 (Reachable)\n" +
		"DNS configuration (for scoped queries)\n" +
		"resolver #1\n" +
		"  nameserver[0] : 192.168.50.1\n" +
		"  flags : Scoped\n" +
		"  reach : 0x00020002 (Reachable)\n"
	cfg_v6 := parse_scutil_dns(transmute([]u8)sample_v6_primary)
	testing.expect_value(t, cfg_v6.server_count, 1)
	testing.expect_value(t, cfg_v6.servers[0], [4]u8{192, 168, 50, 1})

	// 4. Empty & malformed inputs yield 0 servers (caller falls back to /etc/resolv.conf / 1.1.1.1)
	cfg_empty := parse_scutil_dns(nil)
	testing.expect_value(t, cfg_empty.server_count, 0)
	testing.expect_value(t, cfg_empty.route_count, 0)

	cfg_bad := parse_scutil_dns(transmute([]u8)string(
		"garbage line\n" +
		"resolver #1\n" +
		"  nameserver[0] : 999.1.2.3\n" +
		"  nameserver[1] : 0.0.0.0\n" +
		"  nameserver[2] : not-an-ip\n" +
		"  nameserver[3] : ::1\n",
	))
	testing.expect_value(t, cfg_bad.server_count, 0)

	// 5. resolv.conf fallback parser handles IPv6, comments, deduplication, and 0.0.0.0
	rc_cfg: DNS_Upstream_Config
	rc_text :=
		"# generated resolv.conf\n" +
		"nameserver ::1\n" +
		"nameserver 0.0.0.0\n" +
		"nameserver 9.9.9.9\n" +
		"nameserver 9.9.9.9\n" +
		"  nameserver\t8.8.4.4 # secondary\n"
	parse_resolv_conf(transmute([]u8)rc_text, &rc_cfg)
	testing.expect_value(t, rc_cfg.server_count, 2)
	testing.expect_value(t, rc_cfg.servers[0], [4]u8{9, 9, 9, 9})
	testing.expect_value(t, rc_cfg.servers[1], [4]u8{8, 8, 4, 4})

	// 6. Live detection on host always yields >= 1 valid non-zero IPv4 resolver with zero leaks
	live_cfg := detect_upstream_dns_config()
	testing.expect(t, live_cfg.server_count >= 1, "host DNS detection must yield at least one IPv4 resolver")
	testing.expect(t, live_cfg.servers[0] != {0, 0, 0, 0}, "primary DNS must be non-zero")

	// 7. stack_init with empty upstream_dns_ip defers host DNS discovery until first query
	lazy_s := new(Stack)
	defer free(lazy_s)
	stack_init(lazy_s)
	defer stack_destroy(lazy_s)
	testing.expect(t, !lazy_s.upstream_dns_resolved, "upstream DNS discovery should be deferred on cold boot")
	chosen := dns_select_upstream_ip(lazy_s, nil)
	testing.expect(t, lazy_s.upstream_dns_resolved, "first DNS selection must trigger lazy upstream DNS discovery")
	testing.expect(t, chosen != {0, 0, 0, 0}, "lazy upstream DNS selection must return a non-zero resolver")
}

@(test)
test_udp_inbound_port_forward_round_trip :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{upstream_dns_ip = {127, 0, 0, 1}, upstream_dns_port = 53})
	defer stack_destroy(s)

	bound_port, pf_ok := stack_add_port_forward(s, 0, 5353, {0, 0, 0, 0}, .UDP)
	testing.expect(t, pf_ok && bound_port > 0, "ephemeral UDP port forward must bind and return OS port")
	if !pf_ok {
		return
	}

	// Verify explicit 127.0.0.1 binding succeeds for both TCP and UDP port forwards as well
	lo_tcp, tcp_ok := stack_add_port_forward(s, 0, 8081, {127, 0, 0, 1}, .TCP)
	testing.expect(t, tcp_ok && lo_tcp > 0, "127.0.0.1 ephemeral TCP port forward must bind")
	lo_udp, udp_ok := stack_add_port_forward(s, 0, 5354, {127, 0, 0, 1}, .UDP)
	testing.expect(t, udp_ok && lo_udp > 0, "127.0.0.1 ephemeral UDP port forward must bind")

	// Two distinct host UDP clients send datagrams to 127.0.0.1:bound_port
	cli1, _, ok1 := test_bind_udp_loopback()
	cli2, _, ok2 := test_bind_udp_loopback()
	testing.expect(t, ok1 && ok2, "bind two host UDP clients")
	if !ok1 || !ok2 {
		if ok1 { posix.close(cli1) }
		if ok2 { posix.close(cli2) }
		return
	}
	defer posix.close(cli1)
	defer posix.close(cli2)

	dst_sa := test_loopback_sockaddr(bound_port)
	m1 := "udp-pf-client-1"
	m2 := "udp-pf-client-2"
	_ = posix.sendto(cli1, raw_data(transmute([]u8)m1), c.size_t(len(m1)), {}, (^posix.sockaddr)(&dst_sa), size_of(dst_sa))
	_ = posix.sendto(cli2, raw_data(transmute([]u8)m2), c.size_t(len(m2)), {}, (^posix.sockaddr)(&dst_sa), size_of(dst_sa))

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	virt_port_1: u16 = 0
	virt_port_2: u16 = 0
	for _ in 0 ..< 20 {
		_ = stack_poll(s, 20)
		for {
			rl, has := stack_pop_rx_frame(s, rx[:])
			if !has {
				break
			}
			_, epay, eok := parse_eth(rx[:rl])
			ip, ipay, iok := parse_ipv4(epay)
			udp, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
			if eok && iok && uok && udp.dst_port == 5353 {
				testing.expect_value(t, ip.dst_ip, DEFAULT_GUEST_IP)
				testing.expect_value(t, ip.src_ip, DEFAULT_GATEWAY_IP)
				if string(upay) == m1 {
					virt_port_1 = udp.src_port
				} else if string(upay) == m2 {
					virt_port_2 = udp.src_port
				}
			}
		}
		if virt_port_1 != 0 && virt_port_2 != 0 {
			break
		}
	}
	testing.expect(t, virt_port_1 != 0 && virt_port_2 != 0, "guest must receive both UDP datagrams")
	testing.expect(t, virt_port_1 != virt_port_2, "distinct host clients must get distinct virtual reply ports")
	if virt_port_1 == 0 || virt_port_2 == 0 {
		return
	}

	// Guest replies to each peer via 10.0.2.2:<virt_port> from port 5353
	r1 := "reply-for-client-1"
	r2 := "reply-for-client-2"
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 5353, virt_port_1, transmute([]u8)r1, 210)
	stack_push_tx_frame(s, tx[:n])
	n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 5353, virt_port_2, transmute([]u8)r2, 211)
	stack_push_tx_frame(s, tx[:n])

	buf1: [128]u8
	peer1: posix.sockaddr_in
	plen1 := posix.socklen_t(size_of(peer1))
	pfd1 := posix.pollfd{fd = cli1, events = {.IN}}
	_ = posix.poll(&pfd1, 1, 200)
	rn1 := posix.recvfrom(cli1, &buf1[0], len(buf1), {}, (^posix.sockaddr)(&peer1), &plen1)
	testing.expect_value(t, int(rn1), len(r1))
	if rn1 > 0 {
		testing.expect_value(t, string(buf1[:rn1]), r1)
		testing.expect_value(t, u16(peer1.sin_port), bound_port)
	}

	buf2: [128]u8
	peer2: posix.sockaddr_in
	plen2 := posix.socklen_t(size_of(peer2))
	pfd2 := posix.pollfd{fd = cli2, events = {.IN}}
	_ = posix.poll(&pfd2, 1, 200)
	rn2 := posix.recvfrom(cli2, &buf2[0], len(buf2), {}, (^posix.sockaddr)(&peer2), &plen2)
	testing.expect_value(t, int(rn2), len(r2))
	if rn2 > 0 {
		testing.expect_value(t, string(buf2[:rn2]), r2)
		testing.expect_value(t, u16(peer2.sin_port), bound_port)
	}
}

@(test)
test_local_dns_extra_hosts_synthesis :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{upstream_dns_ip = {127, 0, 0, 1}, upstream_dns_port = 53})
	defer stack_destroy(s)

	testing.expect(t, stack_add_extra_host(s, "api.local", {10, 0, 2, 2}), "add api.local")
	testing.expect(t, stack_add_extra_host(s, "DB.Internal.", {192, 168, 10, 50}), "add DB.Internal with trailing dot")
	// Updating existing entry in place overwrites IP without consuming another slot.
	testing.expect(t, stack_add_extra_host(s, "api.local", {10, 0, 2, 99}), "overwrite api.local")
	testing.expect_value(t, s.extra_host_count, 2)
	testing.expect(t, !stack_add_extra_host(s, "", {1, 2, 3, 4}), "empty hostname rejected")

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	qbuf: [256]u8

	// 1. A query for api.local -> 10.0.2.99
	qlen := test_build_dns_query(qbuf[:], 0x7701, "API.LOCAL", DNS_TYPE_A)
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 54001, 53, qbuf[:qlen], 301)
	stack_push_tx_frame(s, tx[:n])

	rl, has := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, has, "extra host A query must reply immediately")
	if has {
		_, epay, _ := parse_eth(rx[:rl])
		ip, ipay, _ := parse_ipv4(epay)
		udp, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, uok, "valid UDP DNS reply")
		testing.expect_value(t, udp.dst_port, u16(54001))
		if len(upay) >= 16 {
			ancount, _ := endian.get_u16(upay[6:8], .Big)
			testing.expect_value(t, ancount, u16(1))
			got_ip: [4]u8
			copy(got_ip[:], upay[len(upay) - 4:])
			testing.expect_value(t, got_ip, [4]u8{10, 0, 2, 99})
		}
	}

	// 2. A query for db.internal -> 192.168.10.50
	qlen = test_build_dns_query(qbuf[:], 0x7702, "db.internal", DNS_TYPE_A)
	n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 54002, 53, qbuf[:qlen], 302)
	stack_push_tx_frame(s, tx[:n])

	rl, has = stack_pop_rx_frame(s, rx[:])
	testing.expect(t, has, "db.internal A query must reply immediately")
	if has {
		_, epay, _ := parse_eth(rx[:rl])
		ip, ipay, _ := parse_ipv4(epay)
		_, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, uok, "valid UDP DNS reply")
		if len(upay) >= 16 {
			got_ip: [4]u8
			copy(got_ip[:], upay[len(upay) - 4:])
			testing.expect_value(t, got_ip, [4]u8{192, 168, 10, 50})
		}
	}

	// 3. AAAA query for custom extra host -> clean NODATA (NOERROR, ANCOUNT=0)
	qlen = test_build_dns_query(qbuf[:], 0x7703, "api.local", DNS_TYPE_AAAA)
	n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 54003, 53, qbuf[:qlen], 303)
	stack_push_tx_frame(s, tx[:n])

	rl, has = stack_pop_rx_frame(s, rx[:])
	testing.expect(t, has, "extra host AAAA query must return clean NODATA")
	if has {
		_, epay, _ := parse_eth(rx[:rl])
		ip, ipay, _ := parse_ipv4(epay)
		_, upay, _ := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		if len(upay) >= DNS_HDR_LEN {
			flags, _ := endian.get_u16(upay[2:4], .Big)
			ancount, _ := endian.get_u16(upay[6:8], .Big)
			testing.expect_value(t, flags & 0x000F, u16(0)) // NOERROR
			testing.expect_value(t, ancount, u16(0))
		}
	}

	// 4. Built-in host.docker.internal still resolves to gateway_ip (10.0.2.2)
	qlen = test_build_dns_query(qbuf[:], 0x7704, "host.docker.internal", DNS_TYPE_A)
	n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 54004, 53, qbuf[:qlen], 304)
	stack_push_tx_frame(s, tx[:n])
	rl, has = stack_pop_rx_frame(s, rx[:])
	testing.expect(t, has, "host.docker.internal still resolves locally")
	if has {
		_, epay, _ := parse_eth(rx[:rl])
		ip, ipay, _ := parse_ipv4(epay)
		_, upay, _ := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		got_ip: [4]u8
		copy(got_ip[:], upay[len(upay) - 4:])
		testing.expect_value(t, got_ip, DEFAULT_GATEWAY_IP)
	}
}

@(test)
test_peer_switch_l2_routing_arp_isolation_and_stale_pruning :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar-sw-test-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	peers_net1 := fmt.aprintf("%s/net1/peers", base)
	peers_net2 := fmt.aprintf("%s/net2/peers", base)
	defer delete(peers_net1)
	defer delete(peers_net2)

	gw_ip := [4]u8{172, 20, 0, 1}
	gw_mac := [6]u8{0x52, 0x55, 172, 20, 0, 1}
	ip_a := [4]u8{172, 20, 0, 2}
	mac_a := [6]u8{0x02, 0x42, 172, 20, 0, 2}
	ip_b := [4]u8{172, 20, 0, 3}
	mac_b := [6]u8{0x02, 0x42, 172, 20, 0, 3}
	ip_c := [4]u8{172, 21, 0, 2}
	mac_c := [6]u8{0x02, 0x42, 172, 21, 0, 2}

	sa := new(Stack)
	sb := new(Stack)
	sc := new(Stack)
	defer {
		stack_destroy(sa)
		stack_destroy(sb)
		stack_destroy(sc)
		free(sa)
		free(sb)
		free(sc)
	}

	stack_init(sa, Stack_Config{
		gateway_ip        = gw_ip,
		guest_ip          = ip_a,
		dns_ip            = gw_ip,
		netmask           = {255, 255, 255, 0},
		gateway_mac       = gw_mac,
		guest_mac         = mac_a,
		upstream_dns_ip   = {127, 0, 0, 1},
		upstream_dns_port = 53,
		switch_cfg        = Switch_Config{
			enabled        = true,
			peers_dir      = peers_net1,
			network_id     = "net100000001",
			container_id   = "aaaa00000001",
			container_name = "web",
			aliases        = []string{"api", "shared"},
		},
	})
	stack_init(sb, Stack_Config{
		gateway_ip        = gw_ip,
		guest_ip          = ip_b,
		dns_ip            = gw_ip,
		netmask           = {255, 255, 255, 0},
		gateway_mac       = gw_mac,
		guest_mac         = mac_b,
		upstream_dns_ip   = {127, 0, 0, 1},
		upstream_dns_port = 53,
		switch_cfg        = Switch_Config{
			enabled        = true,
			peers_dir      = peers_net1,
			network_id     = "net100000001",
			container_id   = "bbbb00000002",
			container_name = "db",
			aliases        = []string{"postgres", "shared"},
		},
	})
	stack_init(sc, Stack_Config{
		gateway_ip        = {172, 21, 0, 1},
		guest_ip          = ip_c,
		dns_ip            = {172, 21, 0, 1},
		netmask           = {255, 255, 255, 0},
		gateway_mac       = {0x52, 0x55, 172, 21, 0, 1},
		guest_mac         = mac_c,
		upstream_dns_ip   = {127, 0, 0, 1},
		upstream_dns_port = 53,
		switch_cfg        = Switch_Config{
			enabled        = true,
			peers_dir      = peers_net2,
			network_id     = "net200000002",
			container_id   = "cccc00000003",
			container_name = "isolated",
		},
	})

	testing.expect(t, sa.peer_switch.enabled, "stack A peer switch enabled")
	testing.expect(t, sb.peer_switch.enabled, "stack B peer switch enabled")
	testing.expect(t, sc.peer_switch.enabled, "stack C peer switch enabled")

	// Write a stale dead-PID peer file into net1/peers and verify refresh prunes it cleanly.
	stale_peer_path := fmt.aprintf("%s/dead00000099.peer", peers_net1)
	stale_sock_path := fmt.aprintf("%s/dead00000099.sock", peers_net1)
	defer delete(stale_peer_path)
	defer delete(stale_sock_path)
	_ = os.write_entire_file(stale_sock_path, transmute([]u8)string("stale"))
	stale_meta := fmt.aprintf("id=dead00000099\npid=999999\nip=172.20.0.99\nmac=02:42:ac:14:00:63\nname=ghost\nsock=%s\n", stale_sock_path)
	defer delete(stale_meta)
	_ = os.write_entire_file(stale_peer_path, transmute([]u8)stale_meta)

	switch_refresh_peers(&sa.peer_switch)
	testing.expect(t, !os.is_file(stale_peer_path), "stale dead-PID .peer file must be pruned")
	testing.expect(t, !os.is_file(stale_sock_path), "stale dead-PID .sock file must be pruned")
	testing.expect_value(t, sa.peer_switch.peer_count, 2)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8

	// 1. Gateway ARP still answered locally by gateway MAC (not forwarded to peer B).
	n := build_arp_frame(tx[:], BROADCAST_MAC, mac_a, ARP_OP_REQUEST, mac_a, ip_a, {}, gw_ip)
	stack_push_tx_frame(sa, tx[:n])
	rl, has := stack_pop_rx_frame(sa, rx[:])
	testing.expect(t, has, "gateway ARP must reply immediately")
	if has {
		_, epay, _ := parse_eth(rx[:rl])
		arp, aok := parse_arp(epay)
		testing.expect(t, aok && arp.oper == ARP_OP_REPLY && arp.sha == gw_mac && arp.spa == gw_ip, "gateway ARP reply valid")
	}

	// 2. Peer ARP Request from A for B (172.20.0.3) -> delivered to B via switch, NOT to C.
	n = build_arp_frame(tx[:], BROADCAST_MAC, mac_a, ARP_OP_REQUEST, mac_a, ip_a, {}, ip_b)
	stack_push_tx_frame(sa, tx[:n])
	_ = stack_poll(sb, 50)
	_ = stack_poll(sc, 10)

	rl_b, has_b := stack_pop_rx_frame(sb, rx[:])
	testing.expect(t, has_b, "peer B must receive ARP request from peer A")
	if has_b {
		eth_b, epay_b, eok := parse_eth(rx[:rl_b])
		arp_b, aok := parse_arp(epay_b)
		testing.expect(t, eok && aok && eth_b.src_mac == mac_a && arp_b.tpa == ip_b, "ARP request reached B intact")
	}
	_, has_c := stack_pop_rx_frame(sc, rx[:])
	testing.expect(t, !has_c, "isolated network C must NOT receive net1 ARP")

	// 3. Peer ARP Reply from B -> unicast back to A.
	n = build_arp_frame(tx[:], mac_a, mac_b, ARP_OP_REPLY, mac_b, ip_b, mac_a, ip_a)
	stack_push_tx_frame(sb, tx[:n])
	_ = stack_poll(sa, 50)
	rl_a, has_a := stack_pop_rx_frame(sa, rx[:])
	testing.expect(t, has_a, "peer A must receive unicast ARP reply from B")
	if has_a {
		eth_a, epay_a, _ := parse_eth(rx[:rl_a])
		arp_a, aok := parse_arp(epay_a)
		testing.expect(t, aok && eth_a.dst_mac == mac_a && arp_a.sha == mac_b && arp_a.spa == ip_b, "ARP reply intact")
	}

	// 4. Unicast UDP frame from A -> B (direct L2 switching, bypasses NAT).
	msg := "hello-from-web-to-db"
	n = build_udp_frame(tx[:], mac_b, mac_a, ip_a, ip_b, 41000, 5432, transmute([]u8)msg, 701)
	stack_push_tx_frame(sa, tx[:n])
	testing.expect_value(t, sa.stats.udp_tx, u64(0)) // Must NOT enter host NAT!
	_ = stack_poll(sb, 50)
	rl_b, has_b = stack_pop_rx_frame(sb, rx[:])
	testing.expect(t, has_b, "peer B must receive unicast UDP frame from A")
	if has_b {
		_, epay_b, _ := parse_eth(rx[:rl_b])
		ip_h, ip_p, iok := parse_ipv4(epay_b)
		udp_h, udp_p, uok := parse_udp(ip_h.src_ip, ip_h.dst_ip, ip_p)
		testing.expect(t, iok && uok && ip_h.src_ip == ip_a && ip_h.dst_ip == ip_b && udp_h.dst_port == 5432, "UDP headers intact")
		testing.expect_value(t, string(udp_p), msg)
	}

	// 5. Unicast ICMP echo request from A -> B.
	n = build_icmp_frame(tx[:], mac_b, mac_a, ip_a, ip_b, ICMP_ECHO_REQUEST, 0, 42, 7, transmute([]u8)string("ping"), 702)
	stack_push_tx_frame(sa, tx[:n])
	_ = stack_poll(sb, 50)
	rl_b, has_b = stack_pop_rx_frame(sb, rx[:])
	testing.expect(t, has_b, "peer B must receive ICMP echo from A")
	if has_b {
		_, epay_b, _ := parse_eth(rx[:rl_b])
		ip_h, ip_p, iok := parse_ipv4(epay_b)
		icmp_h, icmp_p, cok := parse_icmp(ip_p)
		testing.expect(t, iok && cok && icmp_h.type == ICMP_ECHO_REQUEST && icmp_h.id == 42 && string(icmp_p) == "ping", "ICMP frame intact")
	}

	// 6. Embedded peer DNS: resolve container name ("db"), alias ("postgres"), short ID ("bbbb00000002"),
	//    shared alias ("shared" -> 2 A records), AAAA -> clean NODATA, host.docker.internal -> gateway,
	//    and isolated container name ("isolated") must NOT resolve locally.
	query_dns :: proc(s: ^Stack, gw_mac, guest_mac: [6]u8, guest_ip, dns_ip: [4]u8, qname: string, qtype: u16, sport: u16) -> (ancount: u16, rcode: u16, ips: [4][4]u8, ip_n: int, ok: bool) {
		qb: [256]u8
		txb: [FRAME_BUF_SIZE]u8
		rxb: [FRAME_BUF_SIZE]u8
		ql := test_build_dns_query(qb[:], sport, qname, qtype)
		fn := build_udp_frame(txb[:], gw_mac, guest_mac, guest_ip, dns_ip, sport, 53, qb[:ql], sport)
		stack_push_tx_frame(s, txb[:fn])
		rl, has := stack_pop_rx_frame(s, rxb[:])
		if !has {
			return 0, 0, {}, 0, false
		}
		_, ep, _ := parse_eth(rxb[:rl])
		iph, ipp, iok := parse_ipv4(ep)
		if !iok {
			return 0, 0, {}, 0, false
		}
		_, up, uok := parse_udp(iph.src_ip, iph.dst_ip, ipp)
		if !uok || len(up) < DNS_HDR_LEN {
			return 0, 0, {}, 0, false
		}
		flags, _ := endian.get_u16(up[2:4], .Big)
		ac, _ := endian.get_u16(up[6:8], .Big)
		off := ql
		cnt := 0
		for k in 0 ..< int(ac) {
			if off + 16 > len(up) {
				break
			}
			if cnt < len(ips) {
				copy(ips[cnt][:], up[off + 12 : off + 16])
				cnt += 1
			}
			off += 16
		}
		return ac, flags & 0x000F, ips, cnt, true
	}

	ac1, rc1, ips1, n1, ok1 := query_dns(sa, gw_mac, mac_a, ip_a, gw_ip, "db", DNS_TYPE_A, 55001)
	testing.expect(t, ok1 && rc1 == 0 && ac1 == 1 && n1 == 1 && ips1[0] == ip_b, "DNS must resolve peer name 'db' -> 172.20.0.3")

	ac2, rc2, ips2, n2, ok2 := query_dns(sa, gw_mac, mac_a, ip_a, gw_ip, "POSTGRES.", DNS_TYPE_A, 55002)
	testing.expect(t, ok2 && rc2 == 0 && ac2 == 1 && n2 == 1 && ips2[0] == ip_b, "DNS must resolve alias 'POSTGRES.' case-insensitively")

	ac3, rc3, ips3, n3, ok3 := query_dns(sa, gw_mac, mac_a, ip_a, gw_ip, "bbbb00000002", DNS_TYPE_A, 55003)
	testing.expect(t, ok3 && rc3 == 0 && ac3 == 1 && n3 == 1 && ips3[0] == ip_b, "DNS must resolve peer short ID")

	// Shared alias returns both A and B IPs.
	ac4, rc4, ips4, n4, ok4 := query_dns(sa, gw_mac, mac_a, ip_a, gw_ip, "shared", DNS_TYPE_A, 55004)
	testing.expect(t, ok4 && rc4 == 0 && ac4 == 2 && n4 == 2, "shared alias must return 2 A records")
	if n4 == 2 {
		has_ip_a := (ips4[0] == ip_a || ips4[1] == ip_a)
		has_ip_b := (ips4[0] == ip_b || ips4[1] == ip_b)
		testing.expect(t, has_ip_a && has_ip_b, "shared alias answers contain both peer IPs")
	}

	// AAAA query for peer name returns clean NODATA (NOERROR, ANCOUNT=0).
	ac5, rc5, _, _, ok5 := query_dns(sa, gw_mac, mac_a, ip_a, gw_ip, "db", DNS_TYPE_AAAA, 55005)
	testing.expect(t, ok5 && rc5 == 0 && ac5 == 0, "peer AAAA query must return clean NODATA")

	// host.docker.internal still resolves to network gateway (172.20.0.1).
	ac6, rc6, ips6, n6, ok6 := query_dns(sa, gw_mac, mac_a, ip_a, gw_ip, "host.docker.internal", DNS_TYPE_A, 55006)
	testing.expect(t, ok6 && rc6 == 0 && ac6 == 1 && n6 == 1 && ips6[0] == gw_ip, "host.docker.internal resolves to custom gateway IP")

	// Container on another network ('isolated') must NOT resolve locally on net1!
	_, _, _, _, ok7 := query_dns(sa, gw_mac, mac_a, ip_a, gw_ip, "isolated", DNS_TYPE_A, 55007)
	testing.expect(t, !ok7, "container on different network must NOT resolve locally")
}

@(test)
test_stack_next_poll_timeout_ms_adaptive_idle_backoff :: proc(t: ^testing.T) {
	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{upstream_dns_ip = {127, 0, 0, 1}, upstream_dns_port = 53})
	defer stack_destroy(s)

	// 1. Completely idle (no peer switch, no active flows, no pending RX): sleep indefinitely.
	testing.expect_value(t, stack_next_poll_timeout_ms(s), i32(-1))

	// 2. Active flow (without peer switch): 1000 ms periodic expiry interval.
	s.tcp_flows.state[0] = .Established
	testing.expect_value(t, stack_next_poll_timeout_ms(s), i32(1000))
	s.tcp_flows.state[0] = .Closed

	// 3. Peer switch enabled: 250 ms matching SWITCH_REFRESH_NS.
	s.peer_switch.enabled = true
	testing.expect_value(t, stack_next_poll_timeout_ms(s), i32(250))

	// 4. Undelivered RX frame queued for guest: 10 ms short fallback retry.
	slot_buf, ok := rx_ring_alloc(&s.rx_ring)
	testing.expect(t, ok, "rx_ring_alloc")
	rx_ring_commit(&s.rx_ring, u16(min(64, len(slot_buf))))
	testing.expect_value(t, stack_next_poll_timeout_ms(s), i32(10))
}

@(test)
test_tcp_window_scale_gso_rx_and_tx_batch_coalescing :: proc(t: ^testing.T) {
	testing.expect_value(t, TCP_TX_BUF_SIZE, 131072)
	testing.expect_value(t, TCP_RCV_WSCALE, u8(4))

	// Start a local loopback TCP server that reads 4 KiB and writes back 20 KiB.
	lfd := posix.socket(.INET, .STREAM, .TCP)
	testing.expect(t, lfd >= 0, "listen socket")
	defer posix.close(lfd)
	one: c.int = 1
	_ = posix.setsockopt(lfd, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
	lsa := make_sockaddr_in({127, 0, 0, 1}, 0)
	testing.expect(t, posix.bind(lfd, (^posix.sockaddr)(&lsa), size_of(lsa)) == .OK, "bind loopback")
	testing.expect(t, posix.listen(lfd, 4) == .OK, "listen loopback")
	bound: posix.sockaddr_in
	blen := posix.socklen_t(size_of(bound))
	testing.expect(t, posix.getsockname(lfd, (^posix.sockaddr)(&bound), &blen) == .OK, "getsockname")
	srv_port := u16(bound.sin_port)

	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{upstream_dns_ip = {127, 0, 0, 1}, upstream_dns_port = 53})
	defer stack_destroy(s)
	s.rx_csum_offload = true
	s.rx_gso_enabled = true

	// 1. Guest SYN with RFC 7323 WSCALE=7 (enabling bidirectional window scaling).
	tx: [2048]u8
	guest_port := u16(45001)
	guest_seq := u32(0x1000)
	n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, 0, TCP_SYN, 65535, TCP_MSS, nil, 1, send_wscale = true)
	stack_push_tx_frame(s, tx[:n])

	// Accept on host loopback server.
	cfd := posix.accept(lfd, nil, nil)
	testing.expect(t, cfd >= 0, "accept host loopback connection")
	defer if cfd >= 0 do posix.close(cfd)
	set_nonblocking(cfd)

	// Poll until SYN-ACK arrives (handles both immediate loopback connect and EINPROGRESS).
	synack_seq: u32 = 0
	got_synack := false
	for _ in 0 ..< 10 {
		if stack_rx_pending(s) == 0 {
			_ = stack_poll(s, 5)
		}
		if frm, flags, _, ok := stack_peek_rx_frame_meta(s); ok {
			_, epay, _ := parse_eth(frm)
			ip, ipay, _ := parse_ipv4(epay)
			th, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay, skip_csum = (flags & RX_FRAME_FLAG_CSUM_VALID) != 0)
			stack_consume_rx_frame(s)
			if tok && (th.flags & (TCP_SYN | TCP_ACK)) == (TCP_SYN | TCP_ACK) {
				testing.expect(t, th.has_wscale, "SYN-ACK advertises RFC 7323 WSCALE")
				testing.expect_value(t, th.wscale, TCP_RCV_WSCALE)
				testing.expect_value(t, th.window, u16(65535)) // RFC 7323: SYN-ACK window is unscaled
				synack_seq = th.seq
				got_synack = true
				break
			}
		}
	}
	testing.expect(t, got_synack, "must receive SYN-ACK")
	if !got_synack do return

	// Complete 3-way handshake with large scaled guest receive window (4096 << 4 = 65536).
	guest_seq += 1
	n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, synack_seq + 1, TCP_ACK, 4096, 0, nil, 2)
	stack_push_tx_frame(s, tx[:n])
	testing.expect_value(t, s.active_tcp_flows, 1)

	// 2. TX batching: push 4 x 1024 B guest segments inside a single TX batch -> coalesced into 1 ACK!
	chunk: [1024]u8
	for idx in 0 ..< len(chunk) {
		chunk[idx] = u8(idx & 0xFF)
	}
	stack_begin_tx_batch(s)
	for k in 0 ..< 4 {
		n = build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, guest_port, srv_port, guest_seq, synack_seq + 1, TCP_PSH | TCP_ACK, 4096, 0, chunk[:], u16(10 + k), skip_csum = true)
		stack_push_tx_frame_ex(s, tx[:n], true)
		guest_seq += u32(len(chunk))
	}
	testing.expect_value(t, stack_rx_pending(s), 0) // Deferred until batch end
	stack_end_tx_batch(s)
	testing.expect_value(t, stack_rx_pending(s), 1) // Single coalesced ACK for all 4 segments!

	if frm, flags, _, ok := stack_peek_rx_frame_meta(s); ok {
		_, epay, _ := parse_eth(frm)
		ip, ipay, _ := parse_ipv4(epay)
		th, _, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay, skip_csum = (flags & RX_FRAME_FLAG_CSUM_VALID) != 0)
		testing.expect(t, tok && (th.flags & TCP_ACK) != 0, "coalesced ACK valid")
		testing.expect_value(t, th.ack, guest_seq)
		// Scaled advertised window: 131072 >> 4 = 8192
		testing.expect_value(t, th.window, u16(TCP_TX_BUF_SIZE >> TCP_RCV_WSCALE))
		stack_consume_rx_frame(s)
	}

	// Verify host server received all 4096 bytes intact.
	got_srv: [4096]u8
	got_total := 0
	for _ in 0 ..< 20 {
		rn := posix.recv(cfd, &got_srv[got_total], c.size_t(len(got_srv) - got_total), {})
		if rn > 0 {
			got_total += int(rn)
			if got_total == len(got_srv) do break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect_value(t, got_total, 4096)

	// 3. Host -> Guest GSO super-frame: send 20 KiB from host server -> single GSO_TCPV4 RX frame!
	big_send: [20480]u8
	for idx in 0 ..< len(big_send) {
		big_send[idx] = u8((idx * 7) & 0xFF)
	}
	sent := posix.send(cfd, &big_send[0], len(big_send), {})
	testing.expect_value(t, int(sent), len(big_send))

	gso_seen := false
	rx_payload_bytes := 0
	for _ in 0 ..< 10 {
		_ = stack_poll(s, 5)
		for {
			frm, rflags, gsz, ok := stack_peek_rx_frame_meta(s)
			if !ok do break
			_, epay, eok := parse_eth(frm)
			ip, ipay, iok := parse_ipv4(epay)
			th, pay, tok := parse_tcp(ip.src_ip, ip.dst_ip, ipay, skip_csum = true)
			testing.expect(t, eok && iok && tok, "GSO RX frame IPv4+TCP headers must parse cleanly")
			if (rflags & RX_FRAME_FLAG_GSO_TCPV4) != 0 {
				gso_seen = true
				testing.expect_value(t, gsz, TCP_MSS)
				testing.expect(t, len(pay) > int(TCP_MSS), "GSO super-frame payload exceeds single MSS")
				testing.expect_value(t, th.checksum, pseudo_header_partial_sum(ip.src_ip, ip.dst_ip, IP_PROTO_TCP, 0))
			}
			rx_payload_bytes += len(pay)
			stack_consume_rx_frame(s)
		}
		if rx_payload_bytes >= len(big_send) do break
	}
	testing.expect(t, gso_seen, "rx_gso_enabled must coalesce bulk host->guest TCP into GSO_TCPV4 super-frame")
	testing.expect_value(t, rx_payload_bytes, len(big_send))
}

@(test)
test_dns_lazy_ttl_refresh_and_explicit_override :: proc(t: ^testing.T) {
	Mock_DNS_Env :: struct {
		now_ns:         i64,
		discover_calls: int,
		cfg:            DNS_Upstream_Config,
	}
	mock_clock :: proc(ctx: rawptr) -> i64 {
		return (^Mock_DNS_Env)(ctx).now_ns
	}
	mock_discover :: proc(ctx: rawptr) -> DNS_Upstream_Config {
		m := (^Mock_DNS_Env)(ctx)
		m.discover_calls += 1
		return m.cfg
	}

	env := Mock_DNS_Env{
		now_ns = 10 * 1_000_000_000,
	}
	dns_append_unique_ip(&env.cfg.servers, &env.cfg.server_count, {192, 0, 2, 1})
	dns_append_unique_route(&env.cfg, transmute([]u8)string("corp.local"), {10, 99, 0, 53})

	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{dns_refresh_ttl_ns = 30 * 1_000_000_000})
	defer stack_destroy(s)
	s.dns_clock_fn = mock_clock
	s.dns_discover_fn = mock_discover
	s.dns_hook_ctx = &env

	// 1. Lazy: stack_init performs zero host discovery calls.
	testing.expect_value(t, env.discover_calls, 0)

	q_pub: [128]u8
	q_pub_len := test_build_dns_query(q_pub[:], 0x1111, "example.com", DNS_TYPE_A)
	q_corp: [128]u8
	q_corp_len := test_build_dns_query(q_corp[:], 0x1112, "git.corp.local", DNS_TYPE_A)

	// 2. First query triggers discovery #1.
	testing.expect_value(t, dns_select_upstream_ip(s, q_pub[:q_pub_len]), [4]u8{192, 0, 2, 1})
	testing.expect_value(t, env.discover_calls, 1)
	testing.expect_value(t, dns_select_upstream_ip(s, q_corp[:q_corp_len]), [4]u8{10, 99, 0, 53})
	testing.expect_value(t, env.discover_calls, 1)

	// 3. Before TTL (t = 25s, delta = 15s < 30s): cache is reused with zero discovery calls.
	env.now_ns = 25 * 1_000_000_000
	env.cfg = {}
	dns_append_unique_ip(&env.cfg.servers, &env.cfg.server_count, {198, 51, 100, 2})
	testing.expect_value(t, dns_select_upstream_ip(s, q_pub[:q_pub_len]), [4]u8{192, 0, 2, 1})
	testing.expect_value(t, env.discover_calls, 1)

	// 4. At/past TTL (t = 40s, delta = 30s >= 30s): lazily refreshes and picks up new Wi-Fi/VPN DNS!
	env.now_ns = 40 * 1_000_000_000
	testing.expect_value(t, dns_select_upstream_ip(s, q_pub[:q_pub_len]), [4]u8{198, 51, 100, 2})
	testing.expect_value(t, env.discover_calls, 2)
	// Old split-DNS route was cleared by the new host DNS config.
	testing.expect_value(t, dns_select_upstream_ip(s, q_corp[:q_corp_len]), [4]u8{198, 51, 100, 2})

	// 5. Explicit --dns overrides bypass host discovery completely even past TTL.
	exp_cfg := Stack_Config{
		upstream_dns_servers = {
			0 = {9, 9, 9, 9},
			1 = {1, 1, 1, 1},
		},
		upstream_dns_server_count = 2,
		dns_refresh_ttl_ns        = 5 * 1_000_000_000,
	}
	s2 := new(Stack)
	defer free(s2)
	stack_init(s2, exp_cfg)
	defer stack_destroy(s2)
	env2 := Mock_DNS_Env{now_ns = 100 * 1_000_000_000}
	dns_append_unique_ip(&env2.cfg.servers, &env2.cfg.server_count, {192, 0, 2, 99})
	s2.dns_clock_fn = mock_clock
	s2.dns_discover_fn = mock_discover
	s2.dns_hook_ctx = &env2

	testing.expect_value(t, s2.upstream_dns_count, 2)
	testing.expect_value(t, s2.upstream_dns_ips[0], [4]u8{9, 9, 9, 9})
	testing.expect_value(t, s2.upstream_dns_ips[1], [4]u8{1, 1, 1, 1})
	testing.expect_value(t, dns_select_upstream_ip(s2, q_pub[:q_pub_len]), [4]u8{9, 9, 9, 9})
	env2.now_ns = 500 * 1_000_000_000
	testing.expect_value(t, dns_select_upstream_ip(s2, q_pub[:q_pub_len]), [4]u8{9, 9, 9, 9})
	testing.expect_value(t, env2.discover_calls, 0)
}

@(test)
test_dns_upstream_failover_refusal_timeout_multihop_and_retries :: proc(t: ^testing.T) {
	Mock_Clock :: struct {
		now_ns: i64,
	}
	clock_fn :: proc(ctx: rawptr) -> i64 {
		return (^Mock_Clock)(ctx).now_ns
	}

	alloc_closed_port :: proc() -> (u16, bool) {
		fd, port, ok := test_bind_udp_loopback()
		if !ok {
			return 0, false
		}
		posix.close(fd)
		return port, true
	}

	drain_and_reply :: proc(fd: posix.FD, tag: u8) -> int {
		count := 0
		buf: [512]u8
		for {
			peer: posix.sockaddr_in
			plen := posix.socklen_t(size_of(peer))
			rn := posix.recvfrom(fd, &buf[0], len(buf), {}, (^posix.sockaddr)(&peer), &plen)
			if rn <= 0 {
				break
			}
			count += 1
			// Echo query TXID + marker byte as reply payload.
			resp: [16]u8
			if rn >= 2 {
				resp[0] = buf[0]
				resp[1] = buf[1]
			}
			resp[2] = 0x81
			resp[3] = 0x80
			resp[12] = tag
			_ = posix.sendto(fd, &resp[0], len(resp), {}, (^posix.sockaddr)(&peer), plen)
		}
		return count
	}

	drain_silent :: proc(fd: posix.FD) -> int {
		count := 0
		buf: [512]u8
		for {
			peer: posix.sockaddr_in
			plen := posix.socklen_t(size_of(peer))
			rn := posix.recvfrom(fd, &buf[0], len(buf), {}, (^posix.sockaddr)(&peer), &plen)
			if rn <= 0 {
				break
			}
			count += 1
		}
		return count
	}

	pop_dns_reply :: proc(s: ^Stack) -> (txid: u16, tag: u8, ok: bool) {
		rx: [FRAME_BUF_SIZE]u8
		rl, has := stack_pop_rx_frame(s, rx[:])
		if !has {
			return 0, 0, false
		}
		_, epay, eok := parse_eth(rx[:rl])
		if !eok do return 0, 0, false
		ip, ipay, iok := parse_ipv4(epay)
		if !iok do return 0, 0, false
		udp, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		if !uok || ip.src_ip != DEFAULT_DNS_IP || udp.src_port != 53 || len(upay) < 13 {
			return 0, 0, false
		}
		id := (u16(upay[0]) << 8) | u16(upay[1])
		return id, upay[12], true
	}

	tx: [FRAME_BUF_SIZE]u8
	qbuf: [256]u8

	// 1. Immediate refusal failover: [closed 127.0.0.1 port, working mock responder]
	// Use a long 10 s failover timeout to prove failover is driven by immediate ECONNREFUSED, not timeout.
	closed_p1, cok1 := alloc_closed_port()
	good1_fd, good1_port, gok1 := test_bind_udp_loopback()
	testing.expect(t, cok1 && gok1, "bind test sockets for immediate refusal")
	if !cok1 || !gok1 {
		if gok1 do posix.close(good1_fd)
		return
	}
	defer posix.close(good1_fd)

	s1 := new(Stack)
	defer free(s1)
	stack_init(s1, Stack_Config{
		upstream_dns_servers      = {0 = {127, 0, 0, 1}, 1 = {127, 0, 0, 1}},
		upstream_dns_ports        = {0 = closed_p1, 1 = good1_port},
		upstream_dns_server_count = 2,
		dns_failover_timeout_ns   = 10 * 1_000_000_000,
	})
	defer stack_destroy(s1)

	t_start := time.tick_now()
	qlen := test_build_dns_query(qbuf[:], 0xA001, "example.com", DNS_TYPE_A)
	fn := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 56001, 53, qbuf[:qlen], 1)
	stack_push_tx_frame(s1, tx[:fn])

	got_id: u16 = 0
	got_tag: u8 = 0
	got_ok := false
	for _ in 0 ..< 40 {
		_ = stack_poll(s1, 10)
		_ = drain_and_reply(good1_fd, 0x11)
		if id, tag, ok := pop_dns_reply(s1); ok {
			got_id = id
			got_tag = tag
			got_ok = true
			break
		}
	}
	elapsed_ms := time.duration_milliseconds(time.tick_since(t_start))
	testing.expect(t, got_ok, "immediate refusal must fail over to second upstream server")
	testing.expect_value(t, got_id, u16(0xA001))
	testing.expect_value(t, got_tag, u8(0x11))
	testing.expect(t, elapsed_ms < 2000.0, "refusal failover must resolve immediately without waiting for timeout")
	testing.expect_value(t, s1.dns_pending_count, 0)

	// 2. Parallel dual A + AAAA queries on the same guest_port (glibc/musl getaddrinfo pattern)
	qa_len := test_build_dns_query(qbuf[:], 0xB001, "example.com", DNS_TYPE_A)
	fn = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 56010, 53, qbuf[:qa_len], 2)
	stack_push_tx_frame(s1, tx[:fn])
	qaaaa_len := test_build_dns_query(qbuf[:], 0xB002, "example.com", DNS_TYPE_AAAA)
	fn = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 56010, 53, qbuf[:qaaaa_len], 3)
	stack_push_tx_frame(s1, tx[:fn])

	saw_a := false
	saw_aaaa := false
	for _ in 0 ..< 40 {
		_ = stack_poll(s1, 10)
		_ = drain_and_reply(good1_fd, 0x22)
		for {
			id, tag, ok := pop_dns_reply(s1)
			if !ok do break
			if id == 0xB001 && tag == 0x22 do saw_a = true
			if id == 0xB002 && tag == 0x22 do saw_aaaa = true
		}
		if saw_a && saw_aaaa do break
	}
	testing.expect(t, saw_a && saw_aaaa, "parallel A and AAAA queries sharing guest_port must both fail over cleanly")
	testing.expect_value(t, s1.dns_pending_count, 0)

	// 3. Silent blackhole / timeout failover + guest retry preservation
	bh_fd, bh_port, bok := test_bind_udp_loopback()
	good2_fd, good2_port, gok2 := test_bind_udp_loopback()
	testing.expect(t, bok && gok2, "bind blackhole and responder sockets")
	if !bok || !gok2 {
		if bok do posix.close(bh_fd)
		if gok2 do posix.close(good2_fd)
		return
	}
	defer posix.close(bh_fd)
	defer posix.close(good2_fd)

	clk := Mock_Clock{now_ns = 10_000_000_000}
	s2 := new(Stack)
	defer free(s2)
	stack_init(s2, Stack_Config{
		upstream_dns_servers      = {0 = {127, 0, 0, 1}, 1 = {127, 0, 0, 1}},
		upstream_dns_ports        = {0 = bh_port, 1 = good2_port},
		upstream_dns_server_count = 2,
		dns_failover_timeout_ns   = 1_000 * 1_000_000,
	})
	defer stack_destroy(s2)
	s2.dns_clock_fn = clock_fn
	s2.dns_hook_ctx = &clk

	qlen = test_build_dns_query(qbuf[:], 0xA002, "example.com", DNS_TYPE_A)
	fn = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 56002, 53, qbuf[:qlen], 4)
	stack_push_tx_frame(s2, tx[:fn])

	testing.expect_value(t, s2.dns_pending_count, 1)
	testing.expect_value(t, stack_next_poll_timeout_ms(s2), i32(1000))
	time.sleep(2 * time.Millisecond)
	testing.expect(t, drain_silent(bh_fd) == 1, "first attempt hits blackhole server 0")
	testing.expect_value(t, drain_silent(good2_fd), 0)

	// Guest retries identical query at +600 ms -> stays on candidate 0 and does NOT reset attempt_sent_ns.
	clk.now_ns = 10_600_000_000
	testing.expect_value(t, stack_next_poll_timeout_ms(s2), i32(400))
	stack_push_tx_frame(s2, tx[:fn])
	testing.expect_value(t, stack_next_poll_timeout_ms(s2), i32(400))
	time.sleep(2 * time.Millisecond)
	testing.expect(t, drain_silent(bh_fd) == 1, "guest retry before timeout resends to current candidate")
	testing.expect_value(t, drain_silent(good2_fd), 0)

	// Advance clock to failover deadline (+1000 ms) -> stack_poll advances to candidate 1.
	clk.now_ns = 11_000_000_000
	_ = stack_poll(s2, 5)

	// Guest retries identical query while candidate 1 is in flight -> must NOT reset back to server 0!
	clk.now_ns = 11_100_000_000
	stack_push_tx_frame(s2, tx[:fn])
	time.sleep(2 * time.Millisecond)
	testing.expect_value(t, drain_silent(bh_fd), 0)
	replied_cnt := 0
	got_ok = false
	for _ in 0 ..< 20 {
		replied_cnt += drain_and_reply(good2_fd, 0x33)
		_ = stack_poll(s2, 10)
		if id, tag, ok := pop_dns_reply(s2); ok {
			got_id = id
			got_tag = tag
			got_ok = true
			break
		}
	}
	testing.expect(t, replied_cnt >= 1 && got_ok, "blackhole timeout must fail over to server 1 and return reply")
	testing.expect_value(t, got_id, u16(0xA002))
	testing.expect_value(t, got_tag, u8(0x33))
	testing.expect_value(t, s2.dns_pending_count, 0)

	// 4. Multi-hop 3-server failover: [closed_port, blackhole_fd, good2_fd]
	closed_p2, cok2 := alloc_closed_port()
	testing.expect(t, cok2, "alloc second closed port")
	if !cok2 do return

	clk3 := Mock_Clock{now_ns = 20_000_000_000}
	s3 := new(Stack)
	defer free(s3)
	stack_init(s3, Stack_Config{
		upstream_dns_servers      = {0 = {127, 0, 0, 1}, 1 = {127, 0, 0, 1}, 2 = {127, 0, 0, 1}},
		upstream_dns_ports        = {0 = closed_p2, 1 = bh_port, 2 = good2_port},
		upstream_dns_server_count = 3,
		dns_failover_timeout_ns   = 1_000 * 1_000_000,
	})
	defer stack_destroy(s3)
	s3.dns_clock_fn = clock_fn
	s3.dns_hook_ctx = &clk3

	qlen = test_build_dns_query(qbuf[:], 0xA003, "example.com", DNS_TYPE_A)
	fn = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 56003, 53, qbuf[:qlen], 5)
	stack_push_tx_frame(s3, tx[:fn])

	// Hop 0 -> 1 via immediate refusal.
	hit_bh := false
	for _ in 0 ..< 30 {
		_ = stack_poll(s3, 5)
		if drain_silent(bh_fd) > 0 {
			hit_bh = true
			break
		}
	}
	testing.expect(t, hit_bh, "hop 0 refusal must advance immediately to server 1")

	// Hop 1 -> 2 via blackhole timeout.
	clk3.now_ns = 21_000_000_000
	got_ok = false
	for _ in 0 ..< 20 {
		_ = stack_poll(s3, 10)
		_ = drain_and_reply(good2_fd, 0x44)
		if id, tag, ok := pop_dns_reply(s3); ok {
			got_id = id
			got_tag = tag
			got_ok = true
			break
		}
	}
	testing.expect(t, got_ok, "hop 1 timeout must advance to server 2 and deliver reply")
	testing.expect_value(t, got_id, u16(0xA003))
	testing.expect_value(t, got_tag, u8(0x44))
	testing.expect_value(t, s3.dns_pending_count, 0)

	// 5. Primary-first behavior: when server 0 answers, server 1 is never queried.
	s4 := new(Stack)
	defer free(s4)
	stack_init(s4, Stack_Config{
		upstream_dns_servers      = {0 = {127, 0, 0, 1}, 1 = {127, 0, 0, 1}},
		upstream_dns_ports        = {0 = good1_port, 1 = good2_port},
		upstream_dns_server_count = 2,
	})
	defer stack_destroy(s4)

	_ = drain_silent(good1_fd)
	_ = drain_silent(good2_fd)
	qlen = test_build_dns_query(qbuf[:], 0xA004, "example.com", DNS_TYPE_A)
	fn = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 56004, 53, qbuf[:qlen], 6)
	stack_push_tx_frame(s4, tx[:fn])

	got_ok = false
	for _ in 0 ..< 20 {
		_ = drain_and_reply(good1_fd, 0x55)
		_ = stack_poll(s4, 10)
		if id, tag, ok := pop_dns_reply(s4); ok {
			got_id = id
			got_tag = tag
			got_ok = true
			break
		}
	}
	testing.expect(t, got_ok, "primary server 0 must answer directly")
	testing.expect_value(t, got_id, u16(0xA004))
	testing.expect_value(t, got_tag, u8(0x55))
	testing.expect_value(t, drain_silent(good2_fd), 0)
	testing.expect_value(t, s4.dns_pending_count, 0)

	// 6. Split-DNS route fallback ordering: matched route server first, followed by general upstreams deduplicated.
	s5 := new(Stack)
	defer free(s5)
	stack_init(s5, Stack_Config{
		upstream_dns_servers      = {0 = {192, 168, 1, 1}, 1 = {1, 1, 1, 1}},
		upstream_dns_server_count = 2,
	})
	defer stack_destroy(s5)
	dns_cfg := parse_scutil_dns(transmute([]u8)string(
		"DNS configuration\n" +
		"resolver #1\n" +
		"  domain : corp.internal\n" +
		"  nameserver[0] : 10.50.0.53\n" +
		"  reach : 0x00000002 (Reachable)\n",
	))
	s5.dns_routes = dns_cfg.routes
	s5.dns_route_count = dns_cfg.route_count

	qcorp_len := test_build_dns_query(qbuf[:], 0xA006, "db.corp.internal", DNS_TYPE_A)
	cips: [MAX_DNS_CANDIDATES][4]u8
	cports: [MAX_DNS_CANDIDATES]u16
	cn := dns_select_upstream_candidates(s5, qbuf[:qcorp_len], &cips, &cports)
	testing.expect_value(t, cn, 3)
	testing.expect_value(t, cips[0], [4]u8{10, 50, 0, 53})
	testing.expect_value(t, cips[1], [4]u8{192, 168, 1, 1})
	testing.expect_value(t, cips[2], [4]u8{1, 1, 1, 1})
}

// =============================================================================
// Security Hardening Regression Tests (Network H-1, H-4, M-2, M-3, M-4, M-5, L-1, L-2)
// =============================================================================

@(test)
test_security_egress_blocking_and_build_block_host_loopback :: proc(t: ^testing.T) {
	udp_fd, udp_port, uok := test_bind_udp_loopback()
	testing.expect(t, uok, "bind host loopback UDP server")
	if !uok do return
	defer posix.close(udp_fd)

	tcp_fd, tcp_port, tok := test_bind_tcp_loopback()
	testing.expect(t, tok, "bind host loopback TCP server")
	if !tok do return
	defer posix.close(tcp_fd)

	// 1. Default run/compose stack (block_host_loopback = false) MUST unconditionally
	//    block direct 127.0.0.0/8, 0.0.0.0/8, and 169.254.0.0/16 across TCP, UDP, and ICMP.
	s := new(Stack)
	defer free(s)
	stack_init(s, Stack_Config{upstream_dns_ip = {127, 0, 0, 1}, upstream_dns_port = 53})
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	blocked_ips := [?][4]u8{
		{127, 0, 0, 1},
		{127, 10, 20, 30},
		{0, 0, 0, 0},
		{0, 0, 0, 1},
		{169, 254, 169, 254},
	}

	for bip, idx in blocked_ips {
		// TCP SYN -> immediate RST|ACK, zero TCP flows allocated
		n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, bip, u16(48000 + idx), tcp_port, 0x1000, 0, TCP_SYN, 32768, TCP_MSS, nil, u16(100 + idx))
		stack_push_tx_frame(s, tx[:n])
		rl, got := stack_pop_rx_frame(s, rx[:])
		testing.expect(t, got, "blocked TCP egress must immediately emit RST")
		if got {
			_, epay, _ := parse_eth(rx[:rl])
			ip, ipay, _ := parse_ipv4(epay)
			tcp, _, pok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
			testing.expect(t, pok && (tcp.flags & TCP_RST) != 0, "blocked TCP egress must be RST")
		}
		testing.expect_value(t, s.active_tcp_flows, 0)

		// UDP -> silently dropped, zero UDP flows allocated
		n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, bip, u16(49000 + idx), udp_port, transmute([]u8)string("probe"), u16(200 + idx))
		stack_push_tx_frame(s, tx[:n])

		// ICMP Echo -> dropped, zero ICMP flows allocated
		n = build_icmp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, bip, ICMP_ECHO_REQUEST, 0, u16(10 + idx), 1, transmute([]u8)string("p"), u16(300 + idx))
		stack_push_tx_frame(s, tx[:n])
	}

	// Verify zero UDP or ICMP flows were created and host loopback sockets received nothing.
	for i in 0 ..< MAX_UDP_FLOWS {
		testing.expect(t, !s.udp_flows.active[i], "no UDP flow may be allocated for blocked egress")
	}
	for i in 0 ..< MAX_ICMP_FLOWS {
		testing.expect(t, !s.icmp_flows.active[i], "no ICMP flow may be allocated for blocked egress")
	}
	pfd_u := posix.pollfd{fd = udp_fd, events = {.IN}}
	testing.expect_value(t, int(posix.poll(&pfd_u, 1, 20)), 0)
	pfd_t := posix.pollfd{fd = tcp_fd, events = {.IN}}
	testing.expect_value(t, int(posix.poll(&pfd_t, 1, 20)), 0)

	// 2. Build / --no-host-gateway stack (block_host_loopback = true):
	//    gateway_ip -> 127.0.0.1 TCP/UDP NAT and host.docker.internal/host.dokar.internal DNS synthesis MUST be disabled.
	sb := new(Stack)
	defer free(sb)
	stack_init(sb, Stack_Config{
		upstream_dns_ip     = {127, 0, 0, 1},
		upstream_dns_port   = 53,
		block_host_loopback = true,
	})
	defer stack_destroy(sb)

	// TCP to gateway_ip -> RST|ACK, no host connect
	n := build_tcp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 48100, tcp_port, 0x2000, 0, TCP_SYN, 32768, TCP_MSS, nil, 401)
	stack_push_tx_frame(sb, tx[:n])
	rl, got := stack_pop_rx_frame(sb, rx[:])
	testing.expect(t, got, "blocked gateway TCP must emit RST")
	if got {
		_, epay, _ := parse_eth(rx[:rl])
		ip, ipay, _ := parse_ipv4(epay)
		tcp, _, pok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, pok && (tcp.flags & TCP_RST) != 0, "blocked gateway TCP must be RST")
	}
	testing.expect_value(t, sb.active_tcp_flows, 0)
	testing.expect_value(t, int(posix.poll(&pfd_t, 1, 20)), 0)

	// UDP to gateway_ip -> dropped, no host datagram
	n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 49100, udp_port, transmute([]u8)string("blocked-gw"), 402)
	stack_push_tx_frame(sb, tx[:n])
	testing.expect_value(t, int(posix.poll(&pfd_u, 1, 20)), 0)

	// host.docker.internal & host.dokar.internal NOT synthesized locally when block_host_loopback = true
	_, matched_docker := lookup_local_dns_host(sb, "host.docker.internal")
	_, matched_dokar := lookup_local_dns_host(sb, "host.dokar.internal")
	testing.expect(t, !matched_docker, "host.docker.internal must not resolve locally when block_host_loopback=true")
	testing.expect(t, !matched_dokar, "host.dokar.internal must not resolve locally when block_host_loopback=true")

	qbuf: [256]u8
	qlen := test_build_dns_query(qbuf[:], 0x5151, "host.docker.internal", DNS_TYPE_A)
	n = build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 55100, 53, qbuf[:qlen], 403)
	stack_push_tx_frame(sb, tx[:n])
	testing.expect_value(t, sb.stats.dns_local_replies, u64(0))
}

@(test)
test_security_ipv4_fragment_drop_and_random_seeds :: proc(t: ^testing.T) {
	// L-1: IPv4 fragments (MF bit or non-zero fragment offset) must be dropped and counted.
	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_DNS_IP, 53000, 53, transmute([]u8)string("frag"), 1)

	// Helper to patch IPv4 flags_off and recompute IPv4 header checksum.
	patch_flags_off :: proc(frame: []u8, flags_off: u16) {
		ip_hdr := frame[ETH_HDR_LEN : ETH_HDR_LEN + IPV4_MIN_HDR_LEN]
		endian.put_u16(ip_hdr[6:8], .Big, flags_off)
		ip_hdr[10] = 0
		ip_hdr[11] = 0
		csum := ipv4_checksum(ip_hdr)
		endian.put_u16(ip_hdr[10:12], .Big, csum)
	}

	// DF bit (0x4000) is valid (not fragmented).
	patch_flags_off(tx[:n], 0x4000)
	_, _, ok_df := parse_ipv4(tx[ETH_HDR_LEN:n])
	testing.expect(t, ok_df, "DF-only IPv4 packet must parse")

	// MF bit (0x2000) must be rejected.
	patch_flags_off(tx[:n], 0x2000)
	_, _, ok_mf := parse_ipv4(tx[ETH_HDR_LEN:n])
	testing.expect(t, !ok_mf, "MF-fragmented IPv4 packet must be rejected")
	stack_push_tx_frame(s, tx[:n])
	testing.expect_value(t, s.stats.malformed_dropped, u64(1))

	// Non-zero fragment offset (0x0008) must be rejected.
	patch_flags_off(tx[:n], 0x0008)
	_, _, ok_off := parse_ipv4(tx[ETH_HDR_LEN:n])
	testing.expect(t, !ok_off, "offset-fragmented IPv4 packet must be rejected")
	stack_push_tx_frame(s, tx[:n])
	testing.expect_value(t, s.stats.malformed_dropped, u64(2))

	// L-2: ISN and IP ID counters must be randomly seeded (not deterministic 0x4100_0000 / 0).
	s2 := new(Stack)
	defer free(s2)
	stack_init(s2)
	defer stack_destroy(s2)
	testing.expect(t, s.tcp_isn_counter != 0x4100_0000 || s2.tcp_isn_counter != 0x4100_0000, "tcp_isn_counter must be randomly seeded")
	testing.expect(t, s.tcp_isn_counter != s2.tcp_isn_counter, "distinct stacks must get distinct ISN seeds")
}

@(test)
test_security_udp_reply_source_validation :: proc(t: ^testing.T) {
	// M-4: UDP replies from an unexpected IP/port must be dropped, while legitimate target replies pass.
	echo_fd, echo_port, ok1 := test_bind_udp_loopback()
	rogue_fd, _, ok2 := test_bind_udp_loopback()
	testing.expect(t, ok1 && ok2, "bind echo and rogue UDP sockets")
	if !ok1 || !ok2 {
		if ok1 do posix.close(echo_fd)
		if ok2 do posix.close(rogue_fd)
		return
	}
	defer posix.close(echo_fd)
	defer posix.close(rogue_fd)

	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	n := build_udp_frame(tx[:], DEFAULT_GATEWAY_MAC, DEFAULT_GUEST_MAC, DEFAULT_GUEST_IP, DEFAULT_GATEWAY_IP, 41234, echo_port, transmute([]u8)string("legit-req"), 1)
	stack_push_tx_frame(s, tx[:n])

	// Receive legitimate packet at echo_fd so we learn the NAT socket's host ephemeral address.
	srv_buf: [256]u8
	nat_peer: posix.sockaddr_in
	plen := posix.socklen_t(size_of(nat_peer))
	pfd := posix.pollfd{fd = echo_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn := posix.recvfrom(echo_fd, &srv_buf[0], len(srv_buf), {}, (^posix.sockaddr)(&nat_peer), &plen)
	testing.expect_value(t, int(rn), len("legit-req"))
	if rn <= 0 do return

	// Rogue UDP socket injects a spoofed reply to the NAT socket's ephemeral port -> MUST be dropped!
	spoof := "SPOOFED-PAYLOAD"
	_ = posix.sendto(rogue_fd, raw_data(transmute([]u8)spoof), c.size_t(len(spoof)), {}, (^posix.sockaddr)(&nat_peer), plen)
	_ = stack_poll(s, 50)
	_, got_spoof := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, !got_spoof, "UDP reply from mismatched peer port must be dropped")

	// Legitimate echo server replies -> MUST be delivered!
	good := "LEGIT-REPLY"
	_ = posix.sendto(echo_fd, raw_data(transmute([]u8)good), c.size_t(len(good)), {}, (^posix.sockaddr)(&nat_peer), plen)
	_ = stack_poll(s, 100)
	rl, got_good := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got_good, "legitimate UDP reply must be delivered")
	if got_good {
		_, epay, _ := parse_eth(rx[:rl])
		ip, ipay, _ := parse_ipv4(epay)
		_, upay, uok := parse_udp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, uok && string(upay) == good, "legitimate UDP reply payload intact")
	}
}

@(test)
test_security_tcp_flow_budget_isolation_and_eviction_rst :: proc(t: ^testing.T) {
	// M-5: Inbound port-forward floods must not evict outbound flows or established inbound flows;
	//      outbound eviction must emit TCP RST to the guest.
	s := new(Stack)
	defer free(s)
	stack_init(s)
	defer stack_destroy(s)

	// 1. Place an established outbound flow in slot 0.
	s.tcp_flows.state[0] = .Established
	s.tcp_flows.fd[0] = -1
	s.tcp_flows.guest_ip[0] = DEFAULT_GUEST_IP
	s.tcp_flows.guest_port[0] = 40000
	s.tcp_flows.dst_ip[0] = {93, 184, 216, 34}
	s.tcp_flows.dst_port[0] = 443
	s.tcp_flows.snd_nxt[0] = 1000
	s.tcp_flows.rcv_nxt[0] = 2000
	s.tcp_flows.last_active_ns[0] = 10
	s.active_tcp_flows = 1

	// Fill all MAX_INBOUND_TCP_FLOWS inbound slots.
	for k in 0 ..< MAX_INBOUND_TCP_FLOWS {
		in_slot := tcp_alloc_inbound_slot(s)
		testing.expect(t, in_slot >= MAX_OUTBOUND_TCP_FLOWS && in_slot < MAX_TCP_FLOWS, "inbound slot in dedicated inbound range")
		if in_slot >= 0 {
			tcp_set_state(s, in_slot, .Established)
			s.tcp_flows.last_active_ns[in_slot] = i64(100 + k)
		}
	}

	// One more inbound allocation MUST fail (-1) without evicting outbound slot 0 or any inbound slot.
	overflow_in := tcp_alloc_inbound_slot(s)
	testing.expect_value(t, overflow_in, -1)
	testing.expect_value(t, s.tcp_flows.state[0], TCP_State.Established)
	testing.expect_value(t, s.tcp_flows.guest_port[0], u16(40000))

	// 2. Fill remaining outbound slots (1 ..< MAX_OUTBOUND_TCP_FLOWS), with slot 0 having oldest timestamp.
	for k in 1 ..< MAX_OUTBOUND_TCP_FLOWS {
		out_slot := tcp_alloc_outbound_slot(s)
		testing.expect_value(t, out_slot, k)
		tcp_set_state(s, out_slot, .Established)
		s.tcp_flows.last_active_ns[out_slot] = i64(1000 + k)
	}

	// Next outbound alloc evicts oldest outbound slot (slot 0) and MUST emit TCP_RST|TCP_ACK to guest.
	evicted := tcp_alloc_outbound_slot(s)
	testing.expect_value(t, evicted, 0)
	rx: [FRAME_BUF_SIZE]u8
	rl, got_rst := stack_pop_rx_frame(s, rx[:])
	testing.expect(t, got_rst, "evicting an active outbound TCP flow must emit TCP RST to guest")
	if got_rst {
		_, epay, _ := parse_eth(rx[:rl])
		ip, ipay, _ := parse_ipv4(epay)
		tcp, _, pok := parse_tcp(ip.src_ip, ip.dst_ip, ipay)
		testing.expect(t, pok && (tcp.flags & TCP_RST) != 0 && tcp.dst_port == 40000, "eviction RST matches evicted flow")
	}
}

@(test)
test_security_peer_switch_hardening_and_anti_spoofing :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar-sw-sec-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	_ = os.make_directory_all(base)

	// 1. switch_init rejects symlink peers_dir and non-0700 (0755) peers_dir.
	real_dir := fmt.aprintf("%s/real", base)
	link_dir := fmt.aprintf("%s/link", base)
	wide_dir := fmt.aprintf("%s/wide", base)
	defer {
		delete(real_dir)
		delete(link_dir)
		delete(wide_dir)
	}
	_ = os.make_directory_all(real_dir)
	_ = os.make_directory_all(wide_dir)
	{
		rbuf: [256]u8
		lbuf: [256]u8
		wbuf: [256]u8
		copy(rbuf[:len(real_dir)], transmute([]u8)real_dir)
		copy(lbuf[:len(link_dir)], transmute([]u8)link_dir)
		copy(wbuf[:len(wide_dir)], transmute([]u8)wide_dir)
		_ = posix.chmod(cstring(&rbuf[0]), {.IRUSR, .IWUSR, .IXUSR})
		_ = posix.symlink(cstring(&rbuf[0]), cstring(&lbuf[0]))
		_ = posix.chmod(cstring(&wbuf[0]), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})

		sw_bad: Peer_Switch
		testing.expect(t, !switch_init(&sw_bad, Switch_Config{
			enabled      = true,
			peers_dir    = link_dir,
			network_id   = "secnet",
			container_id = "aaaa11110001",
		}, {172, 24, 0, 2}, {0x02, 0x42, 172, 24, 0, 2}), "switch_init must reject symlink peers_dir")
		testing.expect(t, !switch_init(&sw_bad, Switch_Config{
			enabled      = true,
			peers_dir    = wide_dir,
			network_id   = "secnet",
			container_id = "aaaa11110001",
		}, {172, 24, 0, 2}, {0x02, 0x42, 172, 24, 0, 2}), "switch_init must reject 0755 peers_dir")
	}

	// 2. Normal 0700 switch_init creates 0700 peers_dir, 0600 .peer, 0600 .sock, and strips \r/\n in name/alias.
	peers_dir := fmt.aprintf("%s/peers", base)
	defer delete(peers_dir)

	gw_ip := [4]u8{172, 24, 0, 1}
	gw_mac := [6]u8{0x52, 0x55, 172, 24, 0, 1}
	ip_a := [4]u8{172, 24, 0, 2}
	mac_a := [6]u8{0x02, 0x42, 172, 24, 0, 2}
	ip_b := [4]u8{172, 24, 0, 3}
	mac_b := [6]u8{0x02, 0x42, 172, 24, 0, 3}

	sa := new(Stack)
	sb := new(Stack)
	defer {
		stack_destroy(sa)
		stack_destroy(sb)
		free(sa)
		free(sb)
	}

	stack_init(sa, Stack_Config{
		gateway_ip  = gw_ip,
		guest_ip    = ip_a,
		dns_ip      = gw_ip,
		netmask     = {255, 255, 255, 0},
		gateway_mac = gw_mac,
		guest_mac   = mac_a,
		switch_cfg  = Switch_Config{
			enabled        = true,
			peers_dir      = peers_dir,
			network_id     = "secnet000001",
			container_id   = "aaaa00000001",
			container_name = "web\nsock=/tmp/injected.sock\r",
			aliases        = []string{"api\nid=evil"},
		},
	})
	stack_init(sb, Stack_Config{
		gateway_ip  = gw_ip,
		guest_ip    = ip_b,
		dns_ip      = gw_ip,
		netmask     = {255, 255, 255, 0},
		gateway_mac = gw_mac,
		guest_mac   = mac_b,
		switch_cfg  = Switch_Config{
			enabled        = true,
			peers_dir      = peers_dir,
			network_id     = "secnet000001",
			container_id   = "bbbb00000002",
			container_name = "db",
		},
	})
	testing.expect(t, sa.peer_switch.enabled && sb.peer_switch.enabled, "hardened peer switches initialized")

	// Check 0700 dir, 0600 .peer, 0600 .sock permissions.
	testing.expect(t, switch_verify_secure_dir(cstring(&sa.peer_switch.peers_dir[0])), "peers_dir must be 0700")
	st_peer: posix.stat_t
	st_sock: posix.stat_t
	testing.expect(t, posix.lstat(cstring(&sa.peer_switch.self_peer_path[0]), &st_peer) == .OK, "stat .peer")
	testing.expect(t, (st_peer.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}) == {}, ".peer must be 0600")
	testing.expect(t, posix.lstat(cstring(&sa.peer_switch.self_sock_path[0]), &st_sock) == .OK, "stat .sock")
	testing.expect(t, (st_sock.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}) == {}, ".sock must be 0600")

	// Verify newline injection did not create a fake sock= line.
	peer_raw, rerr := os.read_entire_file(string(sa.peer_switch.self_peer_path[:sa.peer_switch.self_peer_path_len]), context.allocator)
	testing.expect(t, rerr == nil, "read sanitized .peer")
	if rerr == nil {
		defer delete(peer_raw)
		testing.expect(t, !bytes_contains_fold(peer_raw, "\nsock=/tmp/injected.sock"), "newline injection must be stripped")
		testing.expect(t, !bytes_contains_fold(peer_raw, "\nid=evil"), "alias newline injection must be stripped")
	}

	// 3. Dead-PID .peer with arbitrary sock= target outside peers_dir must NOT unlink victim file!
	victim := fmt.aprintf("%s/victim.txt", base)
	defer delete(victim)
	_ = os.write_entire_file(victim, transmute([]u8)string("do-not-delete"))
	evil_peer := fmt.aprintf("%s/evil00000099.peer", peers_dir)
	defer delete(evil_peer)
	evil_meta := fmt.aprintf("id=evil00000099\npid=999999\nip=172.24.0.99\nmac=02:42:ac:18:00:63\nsock=%s\n", victim)
	defer delete(evil_meta)
	_ = os.write_entire_file(evil_peer, transmute([]u8)evil_meta)

	switch_refresh_peers(&sa.peer_switch)
	testing.expect(t, os.is_file(victim), "switch_refresh_peers must NOT unlink arbitrary sock= target")

	// 4. Long peers_dir falls back to a per-UID 0700 directory (never /tmp/dk-<tag>).
	long_peers := fmt.aprintf("%s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/peers", base)
	defer delete(long_peers)
	sw_long: Peer_Switch
	long_ok := switch_init(&sw_long, Switch_Config{
		enabled      = true,
		peers_dir    = long_peers,
		network_id   = "longnet12345",
		container_id = "cccc00000003",
	}, {172, 24, 0, 4}, {0x02, 0x42, 172, 24, 0, 4})
	defer switch_destroy(&sw_long)
	testing.expect(t, long_ok, "long peers_dir must succeed using per-UID 0700 fallback dir")
	if long_ok {
		fb_sock := sw_long.self_sock_path[:sw_long.self_sock_path_len]
		testing.expect(t, !bytes_has_prefix(fb_sock, "/tmp/dk-longnet12345/"), "must not use predictable /tmp/dk-<net_tag> dir")
		testing.expect(t, sw_long.fallback_dir_len > 0 && switch_verify_secure_dir(cstring(&sw_long.fallback_dir[0])), "fallback dir must be verified 0700")
	}

	// 5. M-3: MAC locking & egress anti-spoofing (MAC, ARP, IPv4) and RX sender validation.
	switch_refresh_peers(&sa.peer_switch)
	switch_refresh_peers(&sb.peer_switch)
	tx: [FRAME_BUF_SIZE]u8
	rx: [FRAME_BUF_SIZE]u8
	spoof_mac := [6]u8{0x02, 0x99, 0x99, 0x99, 0x99, 0x99}
	spoof_ip := [4]u8{172, 24, 0, 99}

	// 5a. Spoofed Ethernet src_mac does NOT mutate guest_mac and is dropped.
	n := build_udp_frame(tx[:], mac_b, spoof_mac, ip_a, ip_b, 41000, 5432, transmute([]u8)string("spoof-mac"), 1)
	stack_push_tx_frame(sa, tx[:n])
	testing.expect_value(t, sa.guest_mac, mac_a)
	_ = stack_poll(sb, 30)
	_, got_b := stack_pop_rx_frame(sb, rx[:])
	testing.expect(t, !got_b, "frame with spoofed Ethernet src_mac must be dropped")

	// 5b. Spoofed ARP spa is dropped.
	n = build_arp_frame(tx[:], BROADCAST_MAC, mac_a, ARP_OP_REQUEST, mac_a, spoof_ip, {}, ip_b)
	stack_push_tx_frame(sa, tx[:n])
	_ = stack_poll(sb, 30)
	_, got_b = stack_pop_rx_frame(sb, rx[:])
	testing.expect(t, !got_b, "ARP with spoofed spa must be dropped")

	// 5c. Spoofed IPv4 src_ip is dropped.
	n = build_udp_frame(tx[:], mac_b, mac_a, spoof_ip, ip_b, 41000, 5432, transmute([]u8)string("spoof-ip"), 2)
	stack_push_tx_frame(sa, tx[:n])
	_ = stack_poll(sb, 30)
	_, got_b = stack_pop_rx_frame(sb, rx[:])
	testing.expect(t, !got_b, "IPv4 packet with spoofed src_ip must be dropped")

	// 5d. Rogue unregistered Unix socket sending a frame pretending to be peer A -> dropped by switch_poll_rx!
	rogue_fd := posix.socket(.UNIX, .DGRAM)
	testing.expect(t, rogue_fd >= 0, "create rogue unix dgram socket")
	if rogue_fd >= 0 {
		defer posix.close(rogue_fd)
		n = build_udp_frame(tx[:], mac_b, mac_a, ip_a, ip_b, 41000, 5432, transmute([]u8)string("rogue-rx"), 3)
		b_addr, b_len, bok := switch_make_sockaddr_un(sb.peer_switch.self_sock_path[:sb.peer_switch.self_sock_path_len])
		testing.expect(t, bok, "make peer B sockaddr_un")
		if bok {
			_ = posix.sendto(rogue_fd, &tx[0], c.size_t(n), {}, (^posix.sockaddr)(&b_addr), b_len)
			_ = stack_poll(sb, 30)
			_, got_rogue := stack_pop_rx_frame(sb, rx[:])
			testing.expect(t, !got_rogue, "unregistered Unix socket sender must be dropped by switch_poll_rx")
		}
	}
}
