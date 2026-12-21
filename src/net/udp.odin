package net

import "core:c"
import "core:sys/posix"

UDP_IDLE_TIMEOUT_NS :: i64(60 * 1_000_000_000)
MAX_UDP_PAYLOAD     :: FRAME_BUF_SIZE - ETH_HDR_LEN - IPV4_MIN_HDR_LEN - UDP_HDR_LEN

UDP_Flow :: struct {
	active:         bool,
	is_dns:         bool,
	fd:             posix.FD,
	guest_ip:       [4]u8,
	guest_port:     u16,
	dst_ip:         [4]u8,
	dst_port:       u16,
	last_active_ns: i64,
}

@(private)
udp_close_slot :: proc(s: ^Stack, i: int) {
	if s.udp_flows.active[i] {
		if s.udp_flows.fd[i] >= 0 {
			posix.close(s.udp_flows.fd[i])
		}
		s.udp_flows.active[i] = false
		s.udp_flows.is_dns[i] = false
		s.udp_flows.fd[i] = -1
	}
}

@(private)
udp_find_or_alloc :: proc(
	s: ^Stack,
	guest_ip: [4]u8,
	guest_port: u16,
	dst_ip: [4]u8,
	dst_port: u16,
	is_dns: bool,
	now_ns: i64,
) -> int {
	free_slot := -1
	oldest_slot := 0
	oldest_ns := max(i64)

	for i in 0 ..< MAX_UDP_FLOWS {
		if s.udp_flows.active[i] {
			if s.udp_flows.guest_ip[i] == guest_ip &&
				s.udp_flows.guest_port[i] == guest_port &&
				s.udp_flows.dst_ip[i] == dst_ip &&
				s.udp_flows.dst_port[i] == dst_port {
				s.udp_flows.last_active_ns[i] = now_ns
				return i
			}
			if s.udp_flows.last_active_ns[i] < oldest_ns {
				oldest_ns = s.udp_flows.last_active_ns[i]
				oldest_slot = i
			}
		} else if free_slot < 0 {
			free_slot = i
		}
	}

	slot := free_slot
	if slot < 0 {
		udp_close_slot(s, oldest_slot)
		slot = oldest_slot
	}

	fd := posix.socket(.INET, .DGRAM, .UDP)
	if fd < 0 {
		return -1
	}
	set_nonblocking(fd)

	s.udp_flows.active[slot] = true
	s.udp_flows.is_dns[slot] = is_dns
	s.udp_flows.fd[slot] = fd
	s.udp_flows.guest_ip[slot] = guest_ip
	s.udp_flows.guest_port[slot] = guest_port
	s.udp_flows.dst_ip[slot] = dst_ip
	s.udp_flows.dst_port[slot] = dst_port
	s.udp_flows.last_active_ns[slot] = now_ns
	return slot
}

@(private)
handle_udp :: proc(s: ^Stack, ip_hdr: IPv4_Header, raw_udp: []u8) {
	hdr, payload, ok := parse_udp(ip_hdr.src_ip, ip_hdr.dst_ip, raw_udp)
	if !ok {
		s.stats.malformed_dropped += 1
		return
	}

	// Intercept DHCP server requests (port 67)
	if hdr.dst_port == DHCP_SERVER_PORT {
		handle_dhcp(s, ip_hdr, hdr, payload)
		return
	}

	// Drop broadcast/multicast UDP other than DHCP
	if ip_hdr.dst_ip == {255, 255, 255, 255} || (ip_hdr.dst_ip[0] & 0xF0) == 0xE0 {
		return
	}

	is_dns := ip_hdr.dst_ip == s.dns_ip && hdr.dst_port == 53
	now_ns := monotonic_ns()
	slot := udp_find_or_alloc(s, ip_hdr.src_ip, hdr.src_port, ip_hdr.dst_ip, hdr.dst_port, is_dns, now_ns)
	if slot < 0 {
		return
	}

	target_ip := ip_hdr.dst_ip
	target_port := hdr.dst_port
	if is_dns {
		target_ip = s.upstream_dns_ip
		target_port = s.upstream_dns_port
	} else if target_ip == s.gateway_ip {
		target_ip = {127, 0, 0, 1}
	}

	sa := make_sockaddr_in(target_ip, target_port)
	ptr: rawptr = raw_data(payload) if len(payload) > 0 else nil
	sent := posix.sendto(
		s.udp_flows.fd[slot],
		ptr,
		c.size_t(len(payload)),
		{},
		(^posix.sockaddr)(&sa),
		size_of(sa),
	)
	if sent >= 0 {
		s.stats.udp_tx += 1
	}
}

@(private)
udp_poll_ready :: proc(s: ^Stack, slot: int, now_ns: i64) -> int {
	if !s.udp_flows.active[slot] || s.udp_flows.fd[slot] < 0 {
		return 0
	}
	emitted := 0
	buf: [MAX_UDP_PAYLOAD]u8
	for _ in 0 ..< 8 {
		if rx_ring_free(&s.rx_ring) == 0 {
			break
		}
		peer: posix.sockaddr_in
		plen := posix.socklen_t(size_of(peer))
		rn := posix.recvfrom(s.udp_flows.fd[slot], &buf[0], len(buf), {}, (^posix.sockaddr)(&peer), &plen)
		if rn < 0 {
			break
		}
		s.udp_flows.last_active_ns[slot] = now_ns

		slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
		if !slot_ok {
			s.stats.rx_dropped += 1
			break
		}
		// Rewrite reply source IP/port back to original guest destination (10.0.2.3:53 for DNS)
		n := build_udp_frame(
			slot_buf,
			s.guest_mac,
			s.gateway_mac,
			s.udp_flows.dst_ip[slot],
			s.udp_flows.guest_ip[slot],
			s.udp_flows.dst_port[slot],
			s.udp_flows.guest_port[slot],
			buf[:rn],
			next_ip_id(s),
		)
		if n > 0 {
			rx_ring_commit(&s.rx_ring, u16(n))
			s.stats.rx_frames += 1
			s.stats.udp_rx += 1
			emitted += 1
		}
	}
	return emitted
}

@(private)
udp_expire_idle :: proc(s: ^Stack, now_ns: i64) {
	for i in 0 ..< MAX_UDP_FLOWS {
		if s.udp_flows.active[i] && now_ns - s.udp_flows.last_active_ns[i] > UDP_IDLE_TIMEOUT_NS {
			udp_close_slot(s, i)
		}
	}
}
