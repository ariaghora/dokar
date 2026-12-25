package net

import "core:encoding/endian"

// L2 Ethernet constants
ETH_HDR_LEN   :: 14
ETH_TYPE_IPV4 :: u16(0x0800)
ETH_TYPE_ARP  :: u16(0x0806)

// L3 IPv4 constants
IPV4_MIN_HDR_LEN :: 20
IP_PROTO_ICMP    :: u8(1)
IP_PROTO_TCP     :: u8(6)
IP_PROTO_UDP     :: u8(17)

// L4 protocol constants
ARP_HDR_LEN       :: 28
ARP_OP_REQUEST    :: u16(1)
ARP_OP_REPLY      :: u16(2)
ICMP_HDR_LEN      :: 8
ICMP_ECHO_REPLY   :: u8(0)
ICMP_ECHO_REQUEST :: u8(8)
UDP_HDR_LEN       :: 8
TCP_MIN_HDR_LEN   :: 20
TCP_MSS           :: u16(1460)
TCP_RCV_WSCALE    :: u8(4) // Advertised RFC 7323 window scale shift (supports up to 1 MiB receive window)
TCP_GSO_HDR_LEN   :: ETH_HDR_LEN + IPV4_MIN_HDR_LEN + TCP_MIN_HDR_LEN

TCP_FIN :: u8(0x01)
TCP_SYN :: u8(0x02)
TCP_RST :: u8(0x04)
TCP_PSH :: u8(0x08)
TCP_ACK :: u8(0x10)

// DHCP constants
DHCP_SERVER_PORT  :: u16(67)
DHCP_CLIENT_PORT  :: u16(68)
DHCP_MIN_LEN      :: 240
DHCP_MAGIC_0      :: u8(99)
DHCP_MAGIC_1      :: u8(130)
DHCP_MAGIC_2      :: u8(83)
DHCP_MAGIC_3      :: u8(99)
DHCP_MSG_DISCOVER :: u8(1)
DHCP_MSG_OFFER    :: u8(2)
DHCP_MSG_REQUEST  :: u8(3)
DHCP_MSG_ACK      :: u8(5)
DHCP_LEASE_SECS   :: u32(86400)

// Classic slirp / microVM network layout
DEFAULT_GATEWAY_IP  :: [4]u8{10, 0, 2, 2}
DEFAULT_GUEST_IP    :: [4]u8{10, 0, 2, 15}
DEFAULT_DNS_IP      :: [4]u8{10, 0, 2, 3}
DEFAULT_NETMASK     :: [4]u8{255, 255, 255, 0}
DEFAULT_GATEWAY_MAC :: [6]u8{0x52, 0x55, 0x0A, 0x00, 0x02, 0x02}
DEFAULT_GUEST_MAC   :: [6]u8{0x52, 0x54, 0x00, 0x12, 0x34, 0x56}
BROADCAST_MAC       :: [6]u8{0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF}

Eth_Header :: struct {
	dst_mac:   [6]u8,
	src_mac:   [6]u8,
	ethertype: u16,
}

ARP_Packet :: struct {
	htype: u16,
	ptype: u16,
	hlen:  u8,
	plen:  u8,
	oper:  u16,
	sha:   [6]u8,
	spa:   [4]u8,
	tha:   [6]u8,
	tpa:   [4]u8,
}

IPv4_Header :: struct {
	ihl:       u8,
	total_len: u16,
	id:        u16,
	flags_off: u16,
	ttl:       u8,
	proto:     u8,
	checksum:  u16,
	src_ip:    [4]u8,
	dst_ip:    [4]u8,
}

ICMP_Header :: struct {
	type:     u8,
	code:     u8,
	checksum: u16,
	id:       u16,
	seq:      u16,
}

UDP_Header :: struct {
	src_port: u16,
	dst_port: u16,
	length:   u16,
	checksum: u16,
}

TCP_Header :: struct {
	src_port:   u16,
	dst_port:   u16,
	seq:        u32,
	ack:        u32,
	data_off:   u8,
	flags:      u8,
	window:     u16,
	checksum:   u16,
	urgent:     u16,
	mss:        u16,
	wscale:     u8,
	has_wscale: bool,
}

// RFC 1071 one's complement accumulator over big-endian 16-bit words (64-bit batched).
checksum_add :: proc(sum: u32, data: []u8) -> u32 {
	s := u64(sum)
	n := len(data)
	i := 0
	for i + 8 <= n {
		w0 := (u64(data[i + 0]) << 8) | u64(data[i + 1])
		w1 := (u64(data[i + 2]) << 8) | u64(data[i + 3])
		w2 := (u64(data[i + 4]) << 8) | u64(data[i + 5])
		w3 := (u64(data[i + 6]) << 8) | u64(data[i + 7])
		s += w0 + w1 + w2 + w3
		i += 8
	}
	for i + 1 < n {
		s += (u64(data[i]) << 8) | u64(data[i + 1])
		i += 2
	}
	if i < n {
		s += u64(data[i]) << 8
	}
	for (s >> 32) != 0 {
		s = (s & 0xFFFF_FFFF) + (s >> 32)
	}
	return u32(s)
}

checksum_fold :: proc(sum: u32) -> u16 {
	s := sum
	for (s >> 16) != 0 {
		s = (s & 0xFFFF) + (s >> 16)
	}
	return ~u16(s)
}

ipv4_checksum :: proc(hdr: []u8) -> u16 {
	return checksum_fold(checksum_add(0, hdr))
}

transport_checksum :: proc(src_ip, dst_ip: [4]u8, proto: u8, segment: []u8) -> u16 {
	s: u32 = 0
	s += (u32(src_ip[0]) << 8) | u32(src_ip[1])
	s += (u32(src_ip[2]) << 8) | u32(src_ip[3])
	s += (u32(dst_ip[0]) << 8) | u32(dst_ip[1])
	s += (u32(dst_ip[2]) << 8) | u32(dst_ip[3])
	s += u32(proto)
	s += u32(len(segment))
	s = checksum_add(s, segment)
	return checksum_fold(s)
}

// Returns the uncomplemented RFC 1071 16-bit fold of the IPv4 transport pseudo-header
// (used in TCP header checksum for VIRTIO_NET_HDR_F_NEEDS_CSUM / GSO_TCPV4).
pseudo_header_partial_sum :: proc(src_ip, dst_ip: [4]u8, proto: u8, length: u16) -> u16 {
	s: u32 = 0
	s += (u32(src_ip[0]) << 8) | u32(src_ip[1])
	s += (u32(src_ip[2]) << 8) | u32(src_ip[3])
	s += (u32(dst_ip[0]) << 8) | u32(dst_ip[1])
	s += (u32(dst_ip[2]) << 8) | u32(dst_ip[3])
	s += u32(proto)
	s += u32(length)
	for (s >> 16) != 0 {
		s = (s & 0xFFFF) + (s >> 16)
	}
	return u16(s)
}

verify_ipv4_checksum :: proc(hdr: []u8) -> bool {
	return checksum_fold(checksum_add(0, hdr)) == 0
}

verify_transport_checksum :: proc(src_ip, dst_ip: [4]u8, proto: u8, segment: []u8) -> bool {
	return transport_checksum(src_ip, dst_ip, proto, segment) == 0
}

parse_eth :: proc(frame: []u8) -> (hdr: Eth_Header, payload: []u8, ok: bool) {
	if len(frame) < ETH_HDR_LEN {
		return {}, nil, false
	}
	copy(hdr.dst_mac[:], frame[0:6])
	copy(hdr.src_mac[:], frame[6:12])
	hdr.ethertype, _ = endian.get_u16(frame[12:14], .Big)
	return hdr, frame[ETH_HDR_LEN:], true
}

parse_arp :: proc(data: []u8) -> (pkt: ARP_Packet, ok: bool) {
	if len(data) < ARP_HDR_LEN {
		return {}, false
	}
	pkt.htype, _ = endian.get_u16(data[0:2], .Big)
	pkt.ptype, _ = endian.get_u16(data[2:4], .Big)
	pkt.hlen = data[4]
	pkt.plen = data[5]
	pkt.oper, _ = endian.get_u16(data[6:8], .Big)
	copy(pkt.sha[:], data[8:14])
	copy(pkt.spa[:], data[14:18])
	copy(pkt.tha[:], data[18:24])
	copy(pkt.tpa[:], data[24:28])
	return pkt, true
}

parse_ipv4 :: proc(data: []u8) -> (hdr: IPv4_Header, payload: []u8, ok: bool) {
	if len(data) < IPV4_MIN_HDR_LEN {
		return {}, nil, false
	}
	ver := data[0] >> 4
	ihl_words := data[0] & 0x0F
	if ver != 4 || ihl_words < 5 {
		return {}, nil, false
	}
	ihl := int(ihl_words) * 4
	if ihl > len(data) {
		return {}, nil, false
	}
	total_len, _ := endian.get_u16(data[2:4], .Big)
	if int(total_len) < ihl || int(total_len) > len(data) {
		return {}, nil, false
	}
	if !verify_ipv4_checksum(data[:ihl]) {
		return {}, nil, false
	}
	flags_off, _ := endian.get_u16(data[6:8], .Big)
	// Reject IPv4 fragments (MF bit 0x2000 or non-zero fragment offset 0x1FFF).
	if (flags_off & 0x3FFF) != 0 {
		return {}, nil, false
	}
	hdr.ihl = u8(ihl)
	hdr.total_len = total_len
	hdr.id, _ = endian.get_u16(data[4:6], .Big)
	hdr.flags_off = flags_off
	hdr.ttl = data[8]
	hdr.proto = data[9]
	hdr.checksum, _ = endian.get_u16(data[10:12], .Big)
	copy(hdr.src_ip[:], data[12:16])
	copy(hdr.dst_ip[:], data[16:20])
	return hdr, data[ihl:int(total_len)], true
}

parse_icmp :: proc(data: []u8) -> (hdr: ICMP_Header, payload: []u8, ok: bool) {
	if len(data) < ICMP_HDR_LEN {
		return {}, nil, false
	}
	if checksum_fold(checksum_add(0, data)) != 0 {
		return {}, nil, false
	}
	hdr.type = data[0]
	hdr.code = data[1]
	hdr.checksum, _ = endian.get_u16(data[2:4], .Big)
	hdr.id, _ = endian.get_u16(data[4:6], .Big)
	hdr.seq, _ = endian.get_u16(data[6:8], .Big)
	return hdr, data[ICMP_HDR_LEN:], true
}

parse_udp :: proc(src_ip, dst_ip: [4]u8, data: []u8, skip_csum := false) -> (hdr: UDP_Header, payload: []u8, ok: bool) {
	if len(data) < UDP_HDR_LEN {
		return {}, nil, false
	}
	hdr.src_port, _ = endian.get_u16(data[0:2], .Big)
	hdr.dst_port, _ = endian.get_u16(data[2:4], .Big)
	hdr.length, _ = endian.get_u16(data[4:6], .Big)
	hdr.checksum, _ = endian.get_u16(data[6:8], .Big)
	if int(hdr.length) < UDP_HDR_LEN || int(hdr.length) > len(data) {
		return {}, nil, false
	}
	seg := data[:int(hdr.length)]
	if !skip_csum && hdr.checksum != 0 && !verify_transport_checksum(src_ip, dst_ip, IP_PROTO_UDP, seg) {
		return {}, nil, false
	}
	return hdr, seg[UDP_HDR_LEN:], true
}

parse_tcp :: proc(src_ip, dst_ip: [4]u8, data: []u8, skip_csum := false) -> (hdr: TCP_Header, payload: []u8, ok: bool) {
	if len(data) < TCP_MIN_HDR_LEN {
		return {}, nil, false
	}
	doff := int(data[12] >> 4) * 4
	if doff < TCP_MIN_HDR_LEN || doff > len(data) {
		return {}, nil, false
	}
	if !skip_csum && !verify_transport_checksum(src_ip, dst_ip, IP_PROTO_TCP, data) {
		return {}, nil, false
	}
	hdr.src_port, _ = endian.get_u16(data[0:2], .Big)
	hdr.dst_port, _ = endian.get_u16(data[2:4], .Big)
	hdr.seq, _ = endian.get_u32(data[4:8], .Big)
	hdr.ack, _ = endian.get_u32(data[8:12], .Big)
	hdr.data_off = u8(doff)
	hdr.flags = data[13]
	hdr.window, _ = endian.get_u16(data[14:16], .Big)
	hdr.checksum, _ = endian.get_u16(data[16:18], .Big)
	hdr.urgent, _ = endian.get_u16(data[18:20], .Big)
	hdr.mss = TCP_MSS

	i := TCP_MIN_HDR_LEN
	for i < doff {
		kind := data[i]
		if kind == 0 {
			break
		}
		if kind == 1 {
			i += 1
			continue
		}
		if i + 1 >= doff {
			break
		}
		olen := int(data[i + 1])
		if olen < 2 || i + olen > doff {
			break
		}
		if kind == 2 && olen == 4 {
			m, _ := endian.get_u16(data[i + 2 : i + 4], .Big)
			if m >= 536 && m < hdr.mss {
				hdr.mss = m
			}
		} else if kind == 3 && olen == 3 {
			hdr.has_wscale = true
			hdr.wscale = min(data[i + 2], u8(14))
		}
		i += olen
	}
	return hdr, data[doff:], true
}

write_eth_hdr :: proc(buf: []u8, dst_mac, src_mac: [6]u8, ethertype: u16) {
	dm := dst_mac
	sm := src_mac
	copy(buf[0:6], dm[:])
	copy(buf[6:12], sm[:])
	endian.put_u16(buf[12:14], .Big, ethertype)
}

write_ipv4_hdr :: proc(buf: []u8, src_ip, dst_ip: [4]u8, proto: u8, payload_len: u16, id: u16) {
	si := src_ip
	di := dst_ip
	total_len := u16(IPV4_MIN_HDR_LEN) + payload_len
	buf[0] = 0x45
	buf[1] = 0x00
	endian.put_u16(buf[2:4], .Big, total_len)
	endian.put_u16(buf[4:6], .Big, id)
	endian.put_u16(buf[6:8], .Big, 0x4000)
	buf[8] = 64
	buf[9] = proto
	buf[10] = 0
	buf[11] = 0
	copy(buf[12:16], si[:])
	copy(buf[16:20], di[:])
	csum := ipv4_checksum(buf[:IPV4_MIN_HDR_LEN])
	endian.put_u16(buf[10:12], .Big, csum)
}

build_arp_frame :: proc(
	buf: []u8,
	dst_mac, src_mac: [6]u8,
	op: u16,
	sha: [6]u8,
	spa: [4]u8,
	tha: [6]u8,
	tpa: [4]u8,
) -> int {
	total := ETH_HDR_LEN + ARP_HDR_LEN
	if len(buf) < total {
		return 0
	}
	write_eth_hdr(buf[0:ETH_HDR_LEN], dst_mac, src_mac, ETH_TYPE_ARP)
	a := buf[ETH_HDR_LEN:total]
	endian.put_u16(a[0:2], .Big, 1)
	endian.put_u16(a[2:4], .Big, ETH_TYPE_IPV4)
	a[4] = 6
	a[5] = 4
	endian.put_u16(a[6:8], .Big, op)
	sha_v := sha
	spa_v := spa
	tha_v := tha
	tpa_v := tpa
	copy(a[8:14], sha_v[:])
	copy(a[14:18], spa_v[:])
	copy(a[18:24], tha_v[:])
	copy(a[24:28], tpa_v[:])
	return total
}

build_icmp_frame :: proc(
	buf: []u8,
	dst_mac, src_mac: [6]u8,
	src_ip, dst_ip: [4]u8,
	icmp_type, icmp_code: u8,
	id, seq: u16,
	payload: []u8,
	ip_id: u16,
) -> int {
	icmp_len := ICMP_HDR_LEN + len(payload)
	total := ETH_HDR_LEN + IPV4_MIN_HDR_LEN + icmp_len
	if len(buf) < total || icmp_len > 0xFFFF - IPV4_MIN_HDR_LEN {
		return 0
	}
	write_eth_hdr(buf[0:ETH_HDR_LEN], dst_mac, src_mac, ETH_TYPE_IPV4)
	write_ipv4_hdr(buf[ETH_HDR_LEN : ETH_HDR_LEN + IPV4_MIN_HDR_LEN], src_ip, dst_ip, IP_PROTO_ICMP, u16(icmp_len), ip_id)

	ic := buf[ETH_HDR_LEN + IPV4_MIN_HDR_LEN : total]
	ic[0] = icmp_type
	ic[1] = icmp_code
	ic[2] = 0
	ic[3] = 0
	endian.put_u16(ic[4:6], .Big, id)
	endian.put_u16(ic[6:8], .Big, seq)
	copy(ic[ICMP_HDR_LEN:], payload)
	csum := checksum_fold(checksum_add(0, ic))
	endian.put_u16(ic[2:4], .Big, csum)
	return total
}

build_udp_frame :: proc(
	buf: []u8,
	dst_mac, src_mac: [6]u8,
	src_ip, dst_ip: [4]u8,
	src_port, dst_port: u16,
	payload: []u8,
	ip_id: u16,
) -> int {
	udp_len := UDP_HDR_LEN + len(payload)
	total := ETH_HDR_LEN + IPV4_MIN_HDR_LEN + udp_len
	if len(buf) < total || udp_len > 0xFFFF - IPV4_MIN_HDR_LEN {
		return 0
	}
	write_eth_hdr(buf[0:ETH_HDR_LEN], dst_mac, src_mac, ETH_TYPE_IPV4)
	write_ipv4_hdr(buf[ETH_HDR_LEN : ETH_HDR_LEN + IPV4_MIN_HDR_LEN], src_ip, dst_ip, IP_PROTO_UDP, u16(udp_len), ip_id)

	u := buf[ETH_HDR_LEN + IPV4_MIN_HDR_LEN : total]
	endian.put_u16(u[0:2], .Big, src_port)
	endian.put_u16(u[2:4], .Big, dst_port)
	endian.put_u16(u[4:6], .Big, u16(udp_len))
	u[6] = 0
	u[7] = 0
	copy(u[UDP_HDR_LEN:], payload)
	csum := transport_checksum(src_ip, dst_ip, IP_PROTO_UDP, u)
	if csum == 0 {
		csum = 0xFFFF
	}
	endian.put_u16(u[6:8], .Big, csum)
	return total
}

build_tcp_frame :: proc(
	buf: []u8,
	dst_mac, src_mac: [6]u8,
	src_ip, dst_ip: [4]u8,
	src_port, dst_port: u16,
	seq, ack: u32,
	flags: u8,
	window: u16,
	mss: u16,
	payload: []u8,
	ip_id: u16,
	send_wscale := false,
	skip_csum := false,
) -> int {
	opt_len := (4 if mss != 0 else 0) + (4 if send_wscale else 0)
	hdr_len := TCP_MIN_HDR_LEN + opt_len
	tcp_len := hdr_len + len(payload)
	total := ETH_HDR_LEN + IPV4_MIN_HDR_LEN + tcp_len
	if len(buf) < total || tcp_len > 0xFFFF - IPV4_MIN_HDR_LEN {
		return 0
	}
	write_eth_hdr(buf[0:ETH_HDR_LEN], dst_mac, src_mac, ETH_TYPE_IPV4)
	write_ipv4_hdr(buf[ETH_HDR_LEN : ETH_HDR_LEN + IPV4_MIN_HDR_LEN], src_ip, dst_ip, IP_PROTO_TCP, u16(tcp_len), ip_id)

	t := buf[ETH_HDR_LEN + IPV4_MIN_HDR_LEN : total]
	endian.put_u16(t[0:2], .Big, src_port)
	endian.put_u16(t[2:4], .Big, dst_port)
	endian.put_u32(t[4:8], .Big, seq)
	endian.put_u32(t[8:12], .Big, ack)
	t[12] = u8(hdr_len / 4) << 4
	t[13] = flags
	endian.put_u16(t[14:16], .Big, window)
	t[16] = 0
	t[17] = 0
	t[18] = 0
	t[19] = 0
	opt_pos := 20
	if mss != 0 {
		t[opt_pos] = 2
		t[opt_pos + 1] = 4
		endian.put_u16(t[opt_pos + 2 : opt_pos + 4], .Big, mss)
		opt_pos += 4
	}
	if send_wscale {
		// RFC 7323 Window Scale option (NOP + Kind=3, Len=3, Shift=TCP_RCV_WSCALE) enables bidirectional window scaling.
		t[opt_pos] = 1
		t[opt_pos + 1] = 3
		t[opt_pos + 2] = 3
		t[opt_pos + 3] = TCP_RCV_WSCALE
	}
	copy(t[hdr_len:], payload)
	if !skip_csum {
		csum := transport_checksum(src_ip, dst_ip, IP_PROTO_TCP, t)
		endian.put_u16(t[16:18], .Big, csum)
	}
	return total
}

// Writes Ethernet + IPv4 + minimal 20-byte TCP headers in-place ahead of payload_len bytes
// already stored at buf[TCP_GSO_HDR_LEN : TCP_GSO_HDR_LEN + payload_len] (zero payload copy).
// When is_gso is true, writes the partial pseudo-header sum required by VIRTIO_NET_HDR_F_NEEDS_CSUM.
build_tcp_hdr_inplace :: proc(
	buf: []u8,
	dst_mac, src_mac: [6]u8,
	src_ip, dst_ip: [4]u8,
	src_port, dst_port: u16,
	seq, ack: u32,
	flags: u8,
	window: u16,
	payload_len: int,
	ip_id: u16,
	is_gso: bool,
) -> int {
	tcp_len := TCP_MIN_HDR_LEN + payload_len
	total := TCP_GSO_HDR_LEN + payload_len
	if len(buf) < total || tcp_len > 0xFFFF - IPV4_MIN_HDR_LEN {
		return 0
	}
	write_eth_hdr(buf[0:ETH_HDR_LEN], dst_mac, src_mac, ETH_TYPE_IPV4)
	write_ipv4_hdr(buf[ETH_HDR_LEN : ETH_HDR_LEN + IPV4_MIN_HDR_LEN], src_ip, dst_ip, IP_PROTO_TCP, u16(tcp_len), ip_id)

	t := buf[ETH_HDR_LEN + IPV4_MIN_HDR_LEN : TCP_GSO_HDR_LEN]
	endian.put_u16(t[0:2], .Big, src_port)
	endian.put_u16(t[2:4], .Big, dst_port)
	endian.put_u32(t[4:8], .Big, seq)
	endian.put_u32(t[8:12], .Big, ack)
	t[12] = u8(TCP_MIN_HDR_LEN / 4) << 4
	t[13] = flags
	endian.put_u16(t[14:16], .Big, window)
	csum: u16 = pseudo_header_partial_sum(src_ip, dst_ip, IP_PROTO_TCP, 0) if is_gso else 0
	endian.put_u16(t[16:18], .Big, csum)
	t[18] = 0
	t[19] = 0
	return total
}
