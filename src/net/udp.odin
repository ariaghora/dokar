package net

import "core:c"
import "core:sys/posix"

UDP_IDLE_TIMEOUT_NS :: i64(60 * 1_000_000_000)
MAX_UDP_PAYLOAD     :: FRAME_BUF_SIZE - ETH_HDR_LEN - IPV4_MIN_HDR_LEN - UDP_HDR_LEN
MAX_UDP_PF_PEERS    :: 128

UDP_PF_Peer :: struct {
	active:         bool,
	pf_slot:        u16,
	peer_ip:        [4]u8,
	peer_port:      u16,
	virt_port:      u16,
	guest_port:     u16,
	last_active_ns: i64,
}

UDP_Flow :: struct {
	active:         bool,
	is_dns:         bool,
	dns_txid:       u16,
	fd:             posix.FD,
	guest_ip:       [4]u8,
	guest_port:     u16,
	dst_ip:         [4]u8,
	dst_port:       u16,
	target_ip:      [4]u8,
	target_port:    u16,
	last_active_ns: i64,
}

@(private)
dns_set_pending :: #force_inline proc(s: ^Stack, i: int, val: bool) {
	if s.dns_failover.pending[i] == val {
		return
	}
	s.dns_failover.pending[i] = val
	if val {
		s.dns_pending_count += 1
	} else if s.dns_pending_count > 0 {
		s.dns_pending_count -= 1
	}
}

@(private)
udp_close_slot :: proc(s: ^Stack, i: int) {
	if s.udp_flows.active[i] {
		if s.udp_flows.fd[i] >= 0 {
			posix.close(s.udp_flows.fd[i])
		}
		s.udp_flows.active[i] = false
		s.udp_flows.is_dns[i] = false
		s.udp_flows.dns_txid[i] = 0
		s.udp_flows.fd[i] = -1
		s.udp_flows.target_ip[i] = {}
		s.udp_flows.target_port[i] = 0
		dns_set_pending(s, i, false)
		s.dns_failover.connected[i] = false
		s.dns_failover.candidate_count[i] = 0
		s.dns_failover.candidate_idx[i] = 0
		s.dns_failover.query_len[i] = 0
		s.dns_failover.connected_port[i] = 0
		s.dns_failover.connected_ip[i] = {}
		s.dns_failover.attempt_sent_ns[i] = 0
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
	dns_txid: u16,
	now_ns: i64,
) -> int {
	free_slot := -1
	oldest_slot := 0
	oldest_ns := max(i64)

	for i in 0 ..< MAX_UDP_FLOWS {
		if s.udp_flows.active[i] {
			if s.udp_flows.is_dns[i] == is_dns &&
				s.udp_flows.guest_ip[i] == guest_ip &&
				s.udp_flows.guest_port[i] == guest_port &&
				s.udp_flows.dst_ip[i] == dst_ip &&
				s.udp_flows.dst_port[i] == dst_port &&
				(!is_dns || s.udp_flows.dns_txid[i] == dns_txid) {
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
	s.udp_flows.dns_txid[slot] = dns_txid
	s.udp_flows.fd[slot] = fd
	s.udp_flows.guest_ip[slot] = guest_ip
	s.udp_flows.guest_port[slot] = guest_port
	s.udp_flows.dst_ip[slot] = dst_ip
	s.udp_flows.dst_port[slot] = dst_port
	s.udp_flows.target_ip[slot] = {}
	s.udp_flows.target_port[slot] = 0
	s.udp_flows.last_active_ns[slot] = now_ns
	dns_set_pending(s, slot, false)
	s.dns_failover.connected[slot] = false
	s.dns_failover.candidate_count[slot] = 0
	s.dns_failover.candidate_idx[slot] = 0
	s.dns_failover.query_len[slot] = 0
	s.dns_failover.connected_port[slot] = 0
	s.dns_failover.connected_ip[slot] = {}
	s.dns_failover.attempt_sent_ns[slot] = 0
	return slot
}

@(private)
udp_pf_clear :: proc(s: ^Stack) {
	for i in 0 ..< MAX_UDP_PF_PEERS {
		s.udp_pf_peers.active[i] = false
	}
}

@(private)
udp_pf_virt_port_in_use :: proc(s: ^Stack, guest_port: u16, virt_port: u16) -> bool {
	for i in 0 ..< MAX_UDP_PF_PEERS {
		if s.udp_pf_peers.active[i] &&
			s.udp_pf_peers.guest_port[i] == guest_port &&
			s.udp_pf_peers.virt_port[i] == virt_port {
			return true
		}
	}
	return false
}

@(private)
udp_pf_find_or_alloc :: proc(
	s: ^Stack,
	pf_slot: u16,
	guest_port: u16,
	peer_ip: [4]u8,
	peer_port: u16,
	now_ns: i64,
) -> int {
	free_slot := -1
	oldest_slot := 0
	oldest_ns := max(i64)

	for i in 0 ..< MAX_UDP_PF_PEERS {
		if s.udp_pf_peers.active[i] {
			if s.udp_pf_peers.pf_slot[i] == pf_slot &&
				s.udp_pf_peers.peer_ip[i] == peer_ip &&
				s.udp_pf_peers.peer_port[i] == peer_port {
				s.udp_pf_peers.last_active_ns[i] = now_ns
				return i
			}
			if s.udp_pf_peers.last_active_ns[i] < oldest_ns {
				oldest_ns = s.udp_pf_peers.last_active_ns[i]
				oldest_slot = i
			}
		} else if free_slot < 0 {
			free_slot = i
		}
	}

	slot := free_slot if free_slot >= 0 else oldest_slot

	virt_port := peer_port
	if virt_port == 0 || virt_port == DHCP_SERVER_PORT || virt_port == 53 || udp_pf_virt_port_in_use(s, guest_port, virt_port) {
		for _ in 0 ..< 16384 {
			s.pf_port_counter += 1
			if s.pf_port_counter < 49152 {
				s.pf_port_counter = 49152
			}
			if !udp_pf_virt_port_in_use(s, guest_port, s.pf_port_counter) {
				virt_port = s.pf_port_counter
				break
			}
		}
	}

	s.udp_pf_peers.active[slot] = true
	s.udp_pf_peers.pf_slot[slot] = pf_slot
	s.udp_pf_peers.peer_ip[slot] = peer_ip
	s.udp_pf_peers.peer_port[slot] = peer_port
	s.udp_pf_peers.virt_port[slot] = virt_port
	s.udp_pf_peers.guest_port[slot] = guest_port
	s.udp_pf_peers.last_active_ns[slot] = now_ns
	return slot
}

@(private)
udp_pf_find_reply_peer :: proc(s: ^Stack, guest_port: u16, virt_port: u16) -> int {
	for i in 0 ..< MAX_UDP_PF_PEERS {
		if s.udp_pf_peers.active[i] &&
			s.udp_pf_peers.guest_port[i] == guest_port &&
			s.udp_pf_peers.virt_port[i] == virt_port {
			return i
		}
	}
	return -1
}

@(private)
udp_port_forward_poll :: proc(s: ^Stack, pf_slot: int, now_ns: i64) -> int {
	lfd := s.port_forwards.listen_fd[pf_slot]
	if !s.port_forwards.active[pf_slot] || lfd < 0 {
		return 0
	}
	guest_port := s.port_forwards.guest_port[pf_slot]
	emitted := 0
	buf: [MAX_UDP_PAYLOAD]u8
	for _ in 0 ..< 8 {
		if rx_ring_free(&s.rx_ring) == 0 {
			break
		}
		peer: posix.sockaddr_in
		plen := posix.socklen_t(size_of(peer))
		rn := posix.recvfrom(lfd, &buf[0], len(buf), {}, (^posix.sockaddr)(&peer), &plen)
		if rn < 0 {
			break
		}
		raw_ip := u32(peer.sin_addr.s_addr)
		peer_ip := [4]u8{
			u8((raw_ip >> 24) & 0xFF),
			u8((raw_ip >> 16) & 0xFF),
			u8((raw_ip >> 8) & 0xFF),
			u8(raw_ip & 0xFF),
		}
		peer_port := u16(peer.sin_port)

		peer_slot := udp_pf_find_or_alloc(s, u16(pf_slot), guest_port, peer_ip, peer_port, now_ns)
		slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
		if !slot_ok {
			s.stats.rx_dropped += 1
			break
		}
		n := build_udp_frame(
			slot_buf,
			s.guest_mac,
			s.gateway_mac,
			s.gateway_ip,
			s.guest_ip,
			s.udp_pf_peers.virt_port[peer_slot],
			guest_port,
			buf[:rn],
			next_ip_id(s),
		)
		if n > 0 {
			rx_ring_commit(&s.rx_ring, u16(n))
			s.stats.rx_frames += 1
			s.stats.udp_rx += 1
			s.stats.port_fwd_accepts += 1
			emitted += 1
		}
	}
	return emitted
}

@(private)
udp_pf_expire_idle :: proc(s: ^Stack, now_ns: i64) {
	for i in 0 ..< MAX_UDP_PF_PEERS {
		if s.udp_pf_peers.active[i] && now_ns - s.udp_pf_peers.last_active_ns[i] > UDP_IDLE_TIMEOUT_NS {
			s.udp_pf_peers.active[i] = false
		}
	}
}

@(private)
handle_udp :: proc(s: ^Stack, ip_hdr: IPv4_Header, raw_udp: []u8, skip_csum := false) {
	hdr, payload, ok := parse_udp(ip_hdr.src_ip, ip_hdr.dst_ip, raw_udp, skip_csum)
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
	if is_dns {
		if handle_local_dns(s, ip_hdr, hdr, payload) {
			return
		}
	}

	now_ns := monotonic_ns()

	// Route guest replies for published UDP ports back to the original host sender.
	if !is_dns && ip_hdr.dst_ip == s.gateway_ip {
		if peer_slot := udp_pf_find_reply_peer(s, hdr.src_port, hdr.dst_port); peer_slot >= 0 {
			pf_slot := int(s.udp_pf_peers.pf_slot[peer_slot])
			if pf_slot >= 0 && pf_slot < MAX_PORT_FORWARDS &&
				s.port_forwards.active[pf_slot] && s.port_forwards.listen_fd[pf_slot] >= 0 {
				s.udp_pf_peers.last_active_ns[peer_slot] = now_ns
				sa := make_sockaddr_in(s.udp_pf_peers.peer_ip[peer_slot], s.udp_pf_peers.peer_port[peer_slot])
				ptr: rawptr = raw_data(payload) if len(payload) > 0 else nil
				sent := posix.sendto(
					s.port_forwards.listen_fd[pf_slot],
					ptr,
					c.size_t(len(payload)),
					{},
					(^posix.sockaddr)(&sa),
					size_of(sa),
				)
				if sent >= 0 {
					s.stats.udp_tx += 1
				}
				return
			}
		}
	}

	if !is_dns {
		if is_blocked_egress_ip(ip_hdr.dst_ip) || (ip_hdr.dst_ip == s.gateway_ip && s.block_host_loopback) {
			return
		}
	}

	dns_txid: u16 = 0
	if is_dns && len(payload) >= 2 {
		dns_txid = (u16(payload[0]) << 8) | u16(payload[1])
	}

	slot := udp_find_or_alloc(s, ip_hdr.src_ip, hdr.src_port, ip_hdr.dst_ip, hdr.dst_port, is_dns, dns_txid, now_ns)
	if slot < 0 {
		return
	}

	if is_dns {
		handle_dns_forward(s, slot, payload)
		return
	}

	target_ip := ip_hdr.dst_ip
	target_port := hdr.dst_port
	if target_ip == s.gateway_ip {
		target_ip = {127, 0, 0, 1}
	}

	s.udp_flows.target_ip[slot] = target_ip
	s.udp_flows.target_port[slot] = target_port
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
dns_bytes_equal :: proc(a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// Connects (recreating the UDP socket when switching peers so macOS clears sticky loopback
// source bindings and stale so_error) and transmits the cached DNS query starting at
// candidate_idx, advancing immediately on synchronous connect/send failures.
// Zero heap allocations.
@(private)
dns_try_send_candidates :: proc(s: ^Stack, slot: int, now_ns: i64, reset_timer: bool) -> bool {
	do_reset := reset_timer
	for int(s.dns_failover.candidate_idx[slot]) < int(s.dns_failover.candidate_count[slot]) {
		idx := int(s.dns_failover.candidate_idx[slot])
		cand_ip := s.dns_failover.candidates[slot][idx]
		cand_port := s.dns_failover.candidate_ports[slot][idx]

		need_recreate := s.udp_flows.fd[slot] < 0 ||
			(s.dns_failover.connected[slot] &&
				(s.dns_failover.connected_ip[slot] != cand_ip || s.dns_failover.connected_port[slot] != cand_port))
		if need_recreate {
			if s.udp_flows.fd[slot] >= 0 {
				posix.close(s.udp_flows.fd[slot])
				s.udp_flows.fd[slot] = -1
			}
			s.dns_failover.connected[slot] = false
			new_fd := posix.socket(.INET, .DGRAM, .UDP)
			if new_fd < 0 {
				dns_set_pending(s, slot, false)
				return false
			}
			set_nonblocking(new_fd)
			s.udp_flows.fd[slot] = new_fd
		}

		if !s.dns_failover.connected[slot] {
			sa := make_sockaddr_in(cand_ip, cand_port)
			if posix.connect(s.udp_flows.fd[slot], (^posix.sockaddr)(&sa), size_of(sa)) != .OK {
				s.dns_failover.candidate_idx[slot] += 1
				do_reset = true
				continue
			}
			s.dns_failover.connected[slot] = true
			s.dns_failover.connected_ip[slot] = cand_ip
			s.dns_failover.connected_port[slot] = cand_port
		}

		qlen := int(s.dns_failover.query_len[slot])
		ptr: rawptr = &s.dns_failover.query_buf[slot][0] if qlen > 0 else nil
		sent := posix.send(s.udp_flows.fd[slot], ptr, c.size_t(qlen), {})
		if sent >= 0 {
			s.stats.udp_tx += 1
			if do_reset {
				s.dns_failover.attempt_sent_ns[slot] = now_ns
			}
			dns_set_pending(s, slot, true)
			return true
		}
		err := posix.errno()
		if err == .EAGAIN || err == .EWOULDBLOCK || err == .EINTR {
			if do_reset {
				s.dns_failover.attempt_sent_ns[slot] = now_ns
			}
			dns_set_pending(s, slot, true)
			return true
		}
		// Immediate refusal / unreachable (ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, etc.):
		// advance immediately to the next upstream candidate.
		s.dns_failover.candidate_idx[slot] += 1
		do_reset = true
	}

	dns_set_pending(s, slot, false)
	return false
}

@(private)
handle_dns_forward :: proc(s: ^Stack, slot: int, payload: []u8) {
	dns_now := dns_now_ns(s)

	// Fallback for oversized non-standard UDP packets to port 53 (> DNS_MAX_QUERY_LEN).
	if len(payload) > DNS_MAX_QUERY_LEN {
		cands: [MAX_DNS_CANDIDATES][4]u8
		cports: [MAX_DNS_CANDIDATES]u16
		n := dns_select_upstream_candidates(s, payload, &cands, &cports)
		if n <= 0 {
			return
		}
		if s.dns_failover.connected[slot] {
			if s.udp_flows.fd[slot] >= 0 {
				posix.close(s.udp_flows.fd[slot])
			}
			s.udp_flows.fd[slot] = posix.socket(.INET, .DGRAM, .UDP)
			if s.udp_flows.fd[slot] < 0 {
				return
			}
			set_nonblocking(s.udp_flows.fd[slot])
			s.dns_failover.connected[slot] = false
		}
		dns_set_pending(s, slot, false)
		s.udp_flows.target_ip[slot] = cands[0]
		s.udp_flows.target_port[slot] = cports[0]
		sa := make_sockaddr_in(cands[0], cports[0])
		ptr: rawptr = raw_data(payload) if len(payload) > 0 else nil
		if posix.sendto(s.udp_flows.fd[slot], ptr, c.size_t(len(payload)), {}, (^posix.sockaddr)(&sa), size_of(sa)) >= 0 {
			s.stats.udp_tx += 1
		}
		return
	}

	// Preserve the active failover cursor when the guest retries an identical in-flight query.
	if s.dns_failover.pending[slot] &&
		int(s.dns_failover.query_len[slot]) == len(payload) &&
		dns_bytes_equal(s.dns_failover.query_buf[slot][:len(payload)], payload) {
		timeout_ns := s.dns_failover_timeout_ns if s.dns_failover_timeout_ns > 0 else DNS_FAILOVER_TIMEOUT_NS
		if int(s.dns_failover.candidate_idx[slot]) + 1 < int(s.dns_failover.candidate_count[slot]) &&
			dns_now - s.dns_failover.attempt_sent_ns[slot] >= timeout_ns {
			s.dns_failover.candidate_idx[slot] += 1
			_ = dns_try_send_candidates(s, slot, dns_now, true)
		} else {
			_ = dns_try_send_candidates(s, slot, dns_now, false)
		}
		return
	}

	cand_count := dns_select_upstream_candidates(
		s,
		payload,
		&s.dns_failover.candidates[slot],
		&s.dns_failover.candidate_ports[slot],
	)
	s.dns_failover.candidate_count[slot] = u8(cand_count)
	s.dns_failover.candidate_idx[slot] = 0
	if len(payload) > 0 {
		copy(s.dns_failover.query_buf[slot][:len(payload)], payload)
	}
	s.dns_failover.query_len[slot] = u16(len(payload))
	_ = dns_try_send_candidates(s, slot, dns_now, true)
}

// Returns milliseconds until the earliest pending multi-server DNS failover deadline,
// or -1 if no DNS flow has another upstream candidate waiting for timeout failover.
@(private)
dns_next_failover_timeout_ms :: proc(s: ^Stack) -> i32 {
	timeout_ns := s.dns_failover_timeout_ns if s.dns_failover_timeout_ns > 0 else DNS_FAILOVER_TIMEOUT_NS
	best_ms: i32 = -1
	dns_now: i64 = 0
	has_now := false
	for i in 0 ..< MAX_UDP_FLOWS {
		if !s.udp_flows.active[i] || !s.udp_flows.is_dns[i] || !s.dns_failover.pending[i] {
			continue
		}
		if int(s.dns_failover.candidate_idx[i]) + 1 >= int(s.dns_failover.candidate_count[i]) {
			continue
		}
		if !has_now {
			dns_now = dns_now_ns(s)
			has_now = true
		}
		rem_ns := (s.dns_failover.attempt_sent_ns[i] + timeout_ns) - dns_now
		rem_ms := i32(1)
		if rem_ns > 0 {
			rem_ms = i32((rem_ns + 999_999) / 1_000_000)
			if rem_ms < 1 {
				rem_ms = 1
			}
		}
		if best_ms < 0 || rem_ms < best_ms {
			best_ms = rem_ms
		}
	}
	return best_ms
}

// Advances any pending multi-server DNS queries whose current upstream attempt timed out.
@(private)
dns_poll_failover_timeouts :: proc(s: ^Stack, dns_now: i64) {
	timeout_ns := s.dns_failover_timeout_ns if s.dns_failover_timeout_ns > 0 else DNS_FAILOVER_TIMEOUT_NS
	for i in 0 ..< MAX_UDP_FLOWS {
		if !s.udp_flows.active[i] || !s.udp_flows.is_dns[i] || !s.dns_failover.pending[i] {
			continue
		}
		if int(s.dns_failover.candidate_idx[i]) + 1 >= int(s.dns_failover.candidate_count[i]) {
			continue
		}
		if dns_now - s.dns_failover.attempt_sent_ns[i] >= timeout_ns {
			s.dns_failover.candidate_idx[i] += 1
			_ = dns_try_send_candidates(s, i, dns_now, true)
		}
	}
}

@(private)
udp_poll_ready :: proc(s: ^Stack, slot: int, now_ns: i64) -> int {
	if !s.udp_flows.active[slot] || s.udp_flows.fd[slot] < 0 {
		return 0
	}
	emitted := 0
	buf: [MAX_UDP_PAYLOAD]u8
	is_dns := s.udp_flows.is_dns[slot]
	for _ in 0 ..< 8 {
		if rx_ring_free(&s.rx_ring) == 0 {
			break
		}
		rn: int
		peer: posix.sockaddr_in
		used_connected := is_dns && s.dns_failover.connected[slot]
		if is_dns && s.dns_failover.connected[slot] {
			rn = int(posix.recv(s.udp_flows.fd[slot], &buf[0], len(buf), {}))
		} else {
			plen := posix.socklen_t(size_of(peer))
			rn = int(posix.recvfrom(s.udp_flows.fd[slot], &buf[0], len(buf), {}, (^posix.sockaddr)(&peer), &plen))
		}
		if rn < 0 {
			err := posix.errno()
			if err == .EINTR {
				continue
			}
			if is_dns {
				if err != .EAGAIN && err != .EWOULDBLOCK {
					// Asynchronous ICMP Port/Host/Net Unreachable on connected DNS socket:
					// fail over immediately to the next upstream candidate.
					if s.dns_failover.pending[slot] &&
						int(s.dns_failover.candidate_idx[slot]) + 1 < int(s.dns_failover.candidate_count[slot]) {
						s.dns_failover.candidate_idx[slot] += 1
						_ = dns_try_send_candidates(s, slot, dns_now_ns(s), true)
					} else {
						dns_set_pending(s, slot, false)
					}
				}
			}
			break
		}
		if !used_connected {
			raw_ip := u32(peer.sin_addr.s_addr)
			peer_ip := [4]u8{
				u8((raw_ip >> 24) & 0xFF),
				u8((raw_ip >> 16) & 0xFF),
				u8((raw_ip >> 8) & 0xFF),
				u8(raw_ip & 0xFF),
			}
			peer_port := u16(peer.sin_port)
			if peer_ip != s.udp_flows.target_ip[slot] || peer_port != s.udp_flows.target_port[slot] {
				continue
			}
		}
		s.udp_flows.last_active_ns[slot] = now_ns
		if is_dns {
			dns_set_pending(s, slot, false)
		}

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
