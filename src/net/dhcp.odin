package net

import "core:encoding/endian"

// Handles DHCPv4 BOOTP requests (UDP 68 -> 67) with zero heap allocations.
// Supports DHCPDISCOVER -> DHCPOFFER and DHCPREQUEST -> DHCPACK.
@(private)
handle_dhcp :: proc(s: ^Stack, ip_hdr: IPv4_Header, udp_hdr: UDP_Header, payload: []u8) {
	_ = ip_hdr
	_ = udp_hdr
	if len(payload) < DHCP_MIN_LEN {
		s.stats.malformed_dropped += 1
		return
	}
	// Must be BOOTREQUEST (op=1), Ethernet (htype=1), hlen=6, and valid DHCP magic cookie.
	if payload[0] != 1 || payload[1] != 1 || payload[2] != 6 {
		s.stats.malformed_dropped += 1
		return
	}
	if payload[236] != DHCP_MAGIC_0 ||
		payload[237] != DHCP_MAGIC_1 ||
		payload[238] != DHCP_MAGIC_2 ||
		payload[239] != DHCP_MAGIC_3 {
		s.stats.malformed_dropped += 1
		return
	}

	xid, _ := endian.get_u32(payload[4:8], .Big)
	flags, _ := endian.get_u16(payload[10:12], .Big)
	client_mac: [6]u8
	copy(client_mac[:], payload[28:34])

	// Learn client MAC if unicast & non-zero
	if (client_mac[0] & 1) == 0 && client_mac != {} {
		s.guest_mac = client_mac
	}

	// Scan DHCP options for Option 53 (Message Type)
	msg_type: u8 = 0
	off := 240
	for off < len(payload) {
		opt := payload[off]
		if opt == 255 {
			break
		}
		if opt == 0 {
			off += 1
			continue
		}
		if off + 1 >= len(payload) {
			break
		}
		olen := int(payload[off + 1])
		if off + 2 + olen > len(payload) {
			break
		}
		if opt == 53 && olen == 1 {
			msg_type = payload[off + 2]
		}
		off += 2 + olen
	}

	reply_type: u8 = 0
	switch msg_type {
	case DHCP_MSG_DISCOVER:
		reply_type = DHCP_MSG_OFFER
	case DHCP_MSG_REQUEST:
		reply_type = DHCP_MSG_ACK
	case:
		return
	}

	// Build BOOTP/DHCP reply in stack scratch buffer (zero heap alloc)
	resp: [300]u8
	resp[0] = 2 // BOOTREPLY
	resp[1] = 1 // Ethernet
	resp[2] = 6 // MAC length
	resp[3] = 0 // hops
	endian.put_u32(resp[4:8], .Big, xid)
	endian.put_u16(resp[10:12], .Big, flags)
	copy(resp[16:20], s.guest_ip[:])   // yiaddr
	copy(resp[20:24], s.gateway_ip[:]) // siaddr
	copy(resp[28:34], client_mac[:])   // chaddr
	resp[236] = DHCP_MAGIC_0
	resp[237] = DHCP_MAGIC_1
	resp[238] = DHCP_MAGIC_2
	resp[239] = DHCP_MAGIC_3

	o := 240
	// Option 53: DHCP Message Type
	resp[o] = 53
	resp[o + 1] = 1
	resp[o + 2] = reply_type
	o += 3

	// Option 54: Server Identifier (10.0.2.2)
	resp[o] = 54
	resp[o + 1] = 4
	copy(resp[o + 2 : o + 6], s.gateway_ip[:])
	o += 6

	// Option 51: IP Address Lease Time (86400s)
	resp[o] = 51
	resp[o + 1] = 4
	endian.put_u32(resp[o + 2 : o + 6], .Big, DHCP_LEASE_SECS)
	o += 6

	// Option 1: Subnet Mask (255.255.255.0)
	resp[o] = 1
	resp[o + 1] = 4
	copy(resp[o + 2 : o + 6], s.netmask[:])
	o += 6

	// Option 3: Router (10.0.2.2)
	resp[o] = 3
	resp[o + 1] = 4
	copy(resp[o + 2 : o + 6], s.gateway_ip[:])
	o += 6

	// Option 6: DNS Server (10.0.2.3)
	resp[o] = 6
	resp[o + 1] = 4
	copy(resp[o + 2 : o + 6], s.dns_ip[:])
	o += 6

	// Option 255: End
	resp[o] = 255
	o += 1

	dst_mac := client_mac
	dst_ip := s.guest_ip
	if (flags & 0x8000) != 0 {
		dst_mac = BROADCAST_MAC
		dst_ip = {255, 255, 255, 255}
	}

	slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
	if !slot_ok {
		s.stats.rx_dropped += 1
		return
	}
	n := build_udp_frame(
		slot_buf,
		dst_mac,
		s.gateway_mac,
		s.gateway_ip,
		dst_ip,
		DHCP_SERVER_PORT,
		DHCP_CLIENT_PORT,
		resp[:o],
		next_ip_id(s),
	)
	if n > 0 {
		rx_ring_commit(&s.rx_ring, u16(n))
		s.stats.rx_frames += 1
		s.stats.dhcp_replies += 1
	}
}
