package net

import "core:c"
import "core:encoding/endian"
import "core:sys/posix"

ICMP_IDLE_TIMEOUT_NS :: i64(30 * 1_000_000_000)

ICMP_Flow :: struct {
	active:         bool,
	fd:             posix.FD,
	guest_ip:       [4]u8,
	dst_ip:         [4]u8,
	guest_id:       u16,
	last_active_ns: i64,
}

@(private)
icmp_close_slot :: proc(s: ^Stack, i: int) {
	if s.icmp_flows.active[i] {
		if s.icmp_flows.fd[i] >= 0 {
			posix.close(s.icmp_flows.fd[i])
		}
		s.icmp_flows.active[i] = false
		s.icmp_flows.fd[i] = -1
	}
}

@(private)
icmp_find_or_alloc :: proc(s: ^Stack, guest_ip, dst_ip: [4]u8, guest_id: u16, now_ns: i64) -> int {
	free_slot := -1
	oldest_slot := 0
	oldest_ns := max(i64)

	for i in 0 ..< MAX_ICMP_FLOWS {
		if s.icmp_flows.active[i] {
			if s.icmp_flows.guest_ip[i] == guest_ip &&
				s.icmp_flows.dst_ip[i] == dst_ip &&
				s.icmp_flows.guest_id[i] == guest_id {
				s.icmp_flows.last_active_ns[i] = now_ns
				return i
			}
			if s.icmp_flows.last_active_ns[i] < oldest_ns {
				oldest_ns = s.icmp_flows.last_active_ns[i]
				oldest_slot = i
			}
		} else if free_slot < 0 {
			free_slot = i
		}
	}

	slot := free_slot
	if slot < 0 {
		icmp_close_slot(s, oldest_slot)
		slot = oldest_slot
	}

	// Unprivileged macOS ICMP datagram socket (no sudo required!)
	fd := posix.socket(.INET, .DGRAM, .ICMP)
	if fd < 0 {
		return -1
	}
	set_nonblocking(fd)

	s.icmp_flows.active[slot] = true
	s.icmp_flows.fd[slot] = fd
	s.icmp_flows.guest_ip[slot] = guest_ip
	s.icmp_flows.dst_ip[slot] = dst_ip
	s.icmp_flows.guest_id[slot] = guest_id
	s.icmp_flows.last_active_ns[slot] = now_ns
	return slot
}

@(private)
handle_icmp :: proc(s: ^Stack, ip_hdr: IPv4_Header, raw_icmp: []u8) {
	hdr, payload, ok := parse_icmp(raw_icmp)
	if !ok {
		s.stats.malformed_dropped += 1
		return
	}
	if hdr.type != ICMP_ECHO_REQUEST || hdr.code != 0 {
		return
	}

	// Direct gateway / DNS echo reply (zero syscalls)
	if ip_hdr.dst_ip == s.gateway_ip || ip_hdr.dst_ip == s.dns_ip {
		slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
		if !slot_ok {
			s.stats.rx_dropped += 1
			return
		}
		n := build_icmp_frame(
			slot_buf,
			s.guest_mac,
			s.gateway_mac,
			ip_hdr.dst_ip,
			ip_hdr.src_ip,
			ICMP_ECHO_REPLY,
			0,
			hdr.id,
			hdr.seq,
			payload,
			next_ip_id(s),
		)
		if n > 0 {
			rx_ring_commit(&s.rx_ring, u16(n))
			s.stats.rx_frames += 1
			s.stats.icmp_replies += 1
		}
		return
	}

	// Unconditionally block direct guest ICMP egress to 127.0.0.0/8, 0.0.0.0/8, 169.254.0.0/16.
	if is_blocked_egress_ip(ip_hdr.dst_ip) {
		return
	}

	// External ICMP proxy via unprivileged SOCK_DGRAM IPPROTO_ICMP
	now_ns := monotonic_ns()
	slot := icmp_find_or_alloc(s, ip_hdr.src_ip, ip_hdr.dst_ip, hdr.id, now_ns)
	if slot < 0 {
		return
	}
	sa := make_sockaddr_in(ip_hdr.dst_ip, 0)
	_ = posix.sendto(
		s.icmp_flows.fd[slot],
		raw_data(raw_icmp),
		c.size_t(len(raw_icmp)),
		{},
		(^posix.sockaddr)(&sa),
		size_of(sa),
	)
}

@(private)
icmp_poll_ready :: proc(s: ^Stack, slot: int, now_ns: i64) -> int {
	if !s.icmp_flows.active[slot] || s.icmp_flows.fd[slot] < 0 {
		return 0
	}
	emitted := 0
	buf: [FRAME_BUF_SIZE]u8
	for _ in 0 ..< 4 {
		if rx_ring_free(&s.rx_ring) == 0 {
			break
		}
		peer: posix.sockaddr_in
		plen := posix.socklen_t(size_of(peer))
		rn := posix.recvfrom(s.icmp_flows.fd[slot], &buf[0], len(buf), {}, (^posix.sockaddr)(&peer), &plen)
		if rn <= 0 {
			if rn < 0 && posix.errno() == .EINTR {
				continue
			}
			break
		}
		raw_ip := u32(peer.sin_addr.s_addr)
		peer_ip := [4]u8{
			u8((raw_ip >> 24) & 0xFF),
			u8((raw_ip >> 16) & 0xFF),
			u8((raw_ip >> 8) & 0xFF),
			u8(raw_ip & 0xFF),
		}
		if peer_ip != s.icmp_flows.dst_ip[slot] {
			continue
		}
		s.icmp_flows.last_active_ns[slot] = now_ns

		icmp_data := buf[:rn]
		// On Darwin/BSD, SOCK_DGRAM IPPROTO_ICMP recvfrom prepends the IPv4 header.
		if rn >= IPV4_MIN_HDR_LEN + ICMP_HDR_LEN && (buf[0] >> 4) == 4 {
			ihl := int(buf[0] & 0x0F) * 4
			if ihl >= IPV4_MIN_HDR_LEN && ihl + ICMP_HDR_LEN <= int(rn) {
				icmp_data = buf[ihl:rn]
			}
		}
		if len(icmp_data) < ICMP_HDR_LEN || icmp_data[0] != ICMP_ECHO_REPLY {
			continue
		}
		seq, _ := endian.get_u16(icmp_data[6:8], .Big)
		payload := icmp_data[ICMP_HDR_LEN:]

		slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
		if !slot_ok {
			s.stats.rx_dropped += 1
			break
		}
		n := build_icmp_frame(
			slot_buf,
			s.guest_mac,
			s.gateway_mac,
			s.icmp_flows.dst_ip[slot],
			s.icmp_flows.guest_ip[slot],
			ICMP_ECHO_REPLY,
			0,
			s.icmp_flows.guest_id[slot],
			seq,
			payload,
			next_ip_id(s),
		)
		if n > 0 {
			rx_ring_commit(&s.rx_ring, u16(n))
			s.stats.rx_frames += 1
			s.stats.icmp_replies += 1
			emitted += 1
		}
	}
	return emitted
}

@(private)
icmp_expire_idle :: proc(s: ^Stack, now_ns: i64) {
	for i in 0 ..< MAX_ICMP_FLOWS {
		if s.icmp_flows.active[i] && now_ns - s.icmp_flows.last_active_ns[i] > ICMP_IDLE_TIMEOUT_NS {
			icmp_close_slot(s, i)
		}
	}
}
