package net

import "core:c"
import "core:sys/posix"

TCP_IDLE_TIMEOUT_NS :: i64(300 * 1_000_000_000)
TCP_TX_BUF_MASK     :: TCP_TX_BUF_SIZE - 1

TCP_State :: enum u8 {
	Closed,
	Connecting,  // Outbound: non-blocking connect() in progress
	Syn_Sent,    // Inbound (-p): accepted host client, sent SYN to guest
	Syn_Rcvd,    // Outbound: connected, sent SYN-ACK to guest
	Established, // Bidirectional data streaming
	Fin_Wait,    // Host EOF sent FIN to guest, waiting for guest FIN/ACK
	Close_Wait,  // Guest sent FIN (shutdown WR on host), draining host RX
	Last_Ack,    // Both sides sent FIN, waiting for guest final ACK
}

TCP_Flow :: struct {
	state:            TCP_State,
	guest_fin_rcvd:   bool,
	host_shut_wr:     bool,
	pending_ack:      bool,
	pending_tx_flush: bool,
	fd:             posix.FD,
	guest_ip:       [4]u8,
	guest_port:     u16,
	dst_ip:         [4]u8,
	dst_port:       u16,
	mss:            u16,
	snd_wscale:     u8,   // Peer (guest) RFC 7323 window scale shift
	wscale_enabled: bool,
	snd_nxt:        u32, // Next sequence number we will send to guest
	snd_una:        u32, // Oldest unacknowledged sequence number from guest
	rcv_nxt:        u32, // Next sequence number expected from guest
	snd_wnd:        u32, // Guest advertised receive window
	tx_head:        u32, // Ring buffer consumer index (host send)
	tx_tail:        u32, // Ring buffer producer index (guest write)
	tx_buf:         [TCP_TX_BUF_SIZE]u8,
	last_active_ns: i64,
}

Port_Proto :: enum u8 {
	TCP,
	UDP,
}

Port_Forward :: struct {
	active:     bool,
	proto:      Port_Proto,
	bind_ip:    [4]u8,
	listen_fd:  posix.FD,
	host_port:  u16,
	guest_port: u16,
}

@(private)
tcp_tx_used :: #force_inline proc(s: ^Stack, i: int) -> u32 {
	return s.tcp_flows.tx_tail[i] - s.tcp_flows.tx_head[i]
}

@(private)
tcp_tx_free :: #force_inline proc(s: ^Stack, i: int) -> u32 {
	return u32(TCP_TX_BUF_SIZE) - tcp_tx_used(s, i)
}

@(private)
tcp_set_state :: #force_inline proc(s: ^Stack, i: int, next: TCP_State) {
	prev := s.tcp_flows.state[i]
	if prev == .Closed && next != .Closed {
		s.active_tcp_flows += 1
	} else if prev != .Closed && next == .Closed {
		if s.active_tcp_flows > 0 {
			s.active_tcp_flows -= 1
		}
	}
	s.tcp_flows.state[i] = next
}

@(private)
tcp_close_slot :: proc(s: ^Stack, i: int) {
	if s.tcp_flows.fd[i] >= 0 {
		posix.close(s.tcp_flows.fd[i])
	}
	s.tcp_flows.fd[i] = -1
	tcp_set_state(s, i, .Closed)
	s.tcp_flows.guest_fin_rcvd[i] = false
	s.tcp_flows.host_shut_wr[i] = false
	s.tcp_flows.pending_ack[i] = false
	s.tcp_flows.pending_tx_flush[i] = false
	s.tcp_flows.tx_head[i] = 0
	s.tcp_flows.tx_tail[i] = 0
	s.tcp_flows.snd_wscale[i] = 0
	s.tcp_flows.wscale_enabled[i] = false
}

@(private)
tcp_emit :: proc(
	s: ^Stack,
	src_ip, dst_ip: [4]u8,
	src_port, dst_port: u16,
	seq, ack: u32,
	flags: u8,
	window: u16,
	mss: u16,
	payload: []u8,
	send_wscale := false,
) -> bool {
	slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
	if !slot_ok {
		s.stats.rx_dropped += 1
		return false
	}
	skip_csum := s.rx_csum_offload
	n := build_tcp_frame(
		slot_buf,
		s.guest_mac,
		s.gateway_mac,
		src_ip,
		dst_ip,
		src_port,
		dst_port,
		seq,
		ack,
		flags,
		window,
		mss,
		payload,
		next_ip_id(s),
		send_wscale,
		skip_csum,
	)
	if n <= 0 {
		return false
	}
	rx_flags := RX_FRAME_FLAG_CSUM_VALID if skip_csum else u8(0)
	rx_ring_commit(&s.rx_ring, u16(n), rx_flags)
	s.stats.rx_frames += 1
	s.stats.tcp_rx += 1
	if (flags & TCP_RST) != 0 {
		s.stats.tcp_resets += 1
	}
	return true
}

@(private)
tcp_flow_advertised_wnd :: #force_inline proc(s: ^Stack, i: int, flags: u8) -> u16 {
	free_bytes := tcp_tx_free(s, i)
	if (flags & TCP_SYN) == 0 && s.tcp_flows.wscale_enabled[i] {
		return u16(min(free_bytes >> TCP_RCV_WSCALE, u32(65535)))
	}
	return u16(min(free_bytes, u32(65535)))
}

@(private)
tcp_emit_flow :: proc(s: ^Stack, i: int, flags: u8, mss: u16, payload: []u8) -> bool {
	wnd := tcp_flow_advertised_wnd(s, i, flags)
	send_ws := ((flags & TCP_SYN) != 0) && s.tcp_flows.wscale_enabled[i]
	return tcp_emit(
		s,
		s.tcp_flows.dst_ip[i],
		s.tcp_flows.guest_ip[i],
		s.tcp_flows.dst_port[i],
		s.tcp_flows.guest_port[i],
		s.tcp_flows.snd_nxt[i],
		s.tcp_flows.rcv_nxt[i],
		flags,
		wnd,
		mss,
		payload,
		send_ws,
	)
}

@(private)
tcp_find_flow :: proc(s: ^Stack, guest_ip: [4]u8, guest_port: u16, dst_ip: [4]u8, dst_port: u16) -> int {
	for i in 0 ..< MAX_TCP_FLOWS {
		if s.tcp_flows.state[i] != .Closed &&
			s.tcp_flows.guest_ip[i] == guest_ip &&
			s.tcp_flows.guest_port[i] == guest_port &&
			s.tcp_flows.dst_ip[i] == dst_ip &&
			s.tcp_flows.dst_port[i] == dst_port {
			return i
		}
	}
	return -1
}

@(private)
tcp_alloc_outbound_slot :: proc(s: ^Stack) -> int {
	oldest_slot := -1
	oldest_ns := max(i64)
	for i in 0 ..< MAX_OUTBOUND_TCP_FLOWS {
		if s.tcp_flows.state[i] == .Closed {
			return i
		}
		if s.tcp_flows.last_active_ns[i] < oldest_ns {
			oldest_ns = s.tcp_flows.last_active_ns[i]
			oldest_slot = i
		}
	}
	if oldest_slot >= 0 {
		_ = tcp_emit_flow(s, oldest_slot, TCP_RST | TCP_ACK, 0, nil)
		tcp_close_slot(s, oldest_slot)
	}
	return oldest_slot
}

// Allocates a dedicated inbound port-forward TCP slot without touching outbound flows.
// Refuses new inbound accepts when the inbound budget is exhausted instead of evicting active flows.
@(private)
tcp_alloc_inbound_slot :: proc(s: ^Stack) -> int {
	for i in MAX_OUTBOUND_TCP_FLOWS ..< MAX_TCP_FLOWS {
		if s.tcp_flows.state[i] == .Closed {
			return i
		}
	}
	return -1
}

@(private)
tcp_tx_write :: proc(s: ^Stack, i: int, data: []u8) -> int {
	avail := int(tcp_tx_free(s, i))
	to_write := min(len(data), avail)
	if to_write == 0 {
		return 0
	}
	tail := s.tcp_flows.tx_tail[i]
	idx := int(tail & TCP_TX_BUF_MASK)
	first := min(to_write, TCP_TX_BUF_SIZE - idx)
	copy(s.tcp_flows.tx_buf[i][idx : idx + first], data[:first])
	if to_write > first {
		copy(s.tcp_flows.tx_buf[i][0 : to_write - first], data[first:to_write])
	}
	s.tcp_flows.tx_tail[i] = tail + u32(to_write)
	return to_write
}

@(private)
tcp_tx_flush :: proc(s: ^Stack, i: int) -> bool {
	fd := s.tcp_flows.fd[i]
	if fd < 0 {
		return false
	}
	for tcp_tx_used(s, i) > 0 {
		head := s.tcp_flows.tx_head[i]
		used := int(tcp_tx_used(s, i))
		idx := int(head & TCP_TX_BUF_MASK)
		contig := min(used, TCP_TX_BUF_SIZE - idx)
		sent := posix.send(fd, &s.tcp_flows.tx_buf[i][idx], c.size_t(contig), {.NOSIGNAL})
		if sent > 0 {
			s.tcp_flows.tx_head[i] = head + u32(sent)
			continue
		}
		if sent < 0 {
			err := posix.errno()
			if err == .EAGAIN || err == .EWOULDBLOCK || err == .EINTR {
				break
			}
			// Broken pipe / reset by peer
			_ = tcp_emit_flow(s, i, TCP_RST | TCP_ACK, 0, nil)
			tcp_close_slot(s, i)
			return false
		}
		break
	}

	if tcp_tx_used(s, i) == 0 && s.tcp_flows.guest_fin_rcvd[i] && !s.tcp_flows.host_shut_wr[i] {
		_ = posix.shutdown(fd, .WR)
		s.tcp_flows.host_shut_wr[i] = true
	}
	return true
}

@(private)
tcp_next_isn :: proc(s: ^Stack) -> u32 {
	s.tcp_isn_counter += 64000 + (seed_net_rand_u32() & 0xFFFF)
	return s.tcp_isn_counter
}

@(private)
tcp_flush_tx_batch :: proc(s: ^Stack) {
	for i in 0 ..< MAX_TCP_FLOWS {
		if s.tcp_flows.state[i] == .Closed {
			continue
		}
		if s.tcp_flows.pending_tx_flush[i] {
			s.tcp_flows.pending_tx_flush[i] = false
			if !tcp_tx_flush(s, i) {
				continue
			}
		}
		if s.tcp_flows.pending_ack[i] {
			s.tcp_flows.pending_ack[i] = false
			if s.tcp_flows.state[i] != .Closed {
				_ = tcp_emit_flow(s, i, TCP_ACK, 0, nil)
			}
		}
	}
}

@(private)
handle_tcp :: proc(s: ^Stack, ip_hdr: IPv4_Header, raw_tcp: []u8, skip_csum := false) {
	hdr, payload, ok := parse_tcp(ip_hdr.src_ip, ip_hdr.dst_ip, raw_tcp, skip_csum)
	if !ok {
		s.stats.malformed_dropped += 1
		return
	}
	s.stats.tcp_tx += 1
	now_ns := monotonic_ns()

	slot := tcp_find_flow(s, ip_hdr.src_ip, hdr.src_port, ip_hdr.dst_ip, hdr.dst_port)

	// Handle RST for existing or unknown flow
	if (hdr.flags & TCP_RST) != 0 {
		if slot >= 0 {
			tcp_close_slot(s, slot)
		}
		return
	}

	// New outbound connection (SYN without ACK)
	if (hdr.flags & TCP_SYN) != 0 && (hdr.flags & TCP_ACK) == 0 {
		if slot >= 0 {
			// Duplicate SYN retransmission: re-emit SYN-ACK if already Syn_Rcvd
			if s.tcp_flows.state[slot] == .Syn_Rcvd {
				orig_seq := s.tcp_flows.snd_nxt[slot] - 1
				wnd := u16(min(tcp_tx_free(s, slot), u32(65535)))
				_ = tcp_emit(
					s,
					s.tcp_flows.dst_ip[slot],
					s.tcp_flows.guest_ip[slot],
					s.tcp_flows.dst_port[slot],
					s.tcp_flows.guest_port[slot],
					orig_seq,
					s.tcp_flows.rcv_nxt[slot],
					TCP_SYN | TCP_ACK,
					wnd,
					TCP_MSS,
					nil,
					s.tcp_flows.wscale_enabled[slot],
				)
			}
			return
		}

		// Unconditionally block direct guest egress to 127.0.0.0/8, 0.0.0.0/8, 169.254.0.0/16,
		// and block gateway_ip -> host loopback NAT when block_host_loopback is enabled.
		if is_blocked_egress_ip(ip_hdr.dst_ip) || (ip_hdr.dst_ip == s.gateway_ip && s.block_host_loopback) {
			_ = tcp_emit(s, ip_hdr.dst_ip, ip_hdr.src_ip, hdr.dst_port, hdr.src_port, 0, hdr.seq + 1, TCP_RST | TCP_ACK, 0, 0, nil)
			return
		}

		slot = tcp_alloc_outbound_slot(s)
		if slot < 0 {
			_ = tcp_emit(s, ip_hdr.dst_ip, ip_hdr.src_ip, hdr.dst_port, hdr.src_port, 0, hdr.seq + 1, TCP_RST | TCP_ACK, 0, 0, nil)
			return
		}

		fd := posix.socket(.INET, .STREAM, .TCP)
		if fd < 0 {
			_ = tcp_emit(s, ip_hdr.dst_ip, ip_hdr.src_ip, hdr.dst_port, hdr.src_port, 0, hdr.seq + 1, TCP_RST | TCP_ACK, 0, 0, nil)
			return
		}
		set_nonblocking(fd)
		set_tcp_socket_opts(fd)

		target_ip := ip_hdr.dst_ip
		if target_ip == s.gateway_ip {
			target_ip = {127, 0, 0, 1}
		}
		sa := make_sockaddr_in(target_ip, hdr.dst_port)
		res := posix.connect(fd, (^posix.sockaddr)(&sa), size_of(sa))

		isn := tcp_next_isn(s)
		s.tcp_flows.fd[slot] = fd
		s.tcp_flows.guest_ip[slot] = ip_hdr.src_ip
		s.tcp_flows.guest_port[slot] = hdr.src_port
		s.tcp_flows.dst_ip[slot] = ip_hdr.dst_ip
		s.tcp_flows.dst_port[slot] = hdr.dst_port
		s.tcp_flows.mss[slot] = hdr.mss
		s.tcp_flows.snd_wscale[slot] = hdr.wscale if hdr.has_wscale else 0
		s.tcp_flows.wscale_enabled[slot] = hdr.has_wscale
		s.tcp_flows.snd_nxt[slot] = isn
		s.tcp_flows.snd_una[slot] = isn
		s.tcp_flows.rcv_nxt[slot] = hdr.seq + 1
		s.tcp_flows.snd_wnd[slot] = u32(hdr.window)
		s.tcp_flows.tx_head[slot] = 0
		s.tcp_flows.tx_tail[slot] = 0
		s.tcp_flows.guest_fin_rcvd[slot] = false
		s.tcp_flows.host_shut_wr[slot] = false
		s.tcp_flows.pending_ack[slot] = false
		s.tcp_flows.pending_tx_flush[slot] = false
		s.tcp_flows.last_active_ns[slot] = now_ns

		if res == .OK {
			// Loopback connect completed immediately
			tcp_set_state(s, slot, .Syn_Rcvd)
			_ = tcp_emit_flow(s, slot, TCP_SYN | TCP_ACK, TCP_MSS, nil)
			s.tcp_flows.snd_nxt[slot] += 1
		} else if posix.errno() == .EINPROGRESS {
			tcp_set_state(s, slot, .Connecting)
		} else {
			tcp_close_slot(s, slot)
			_ = tcp_emit(s, ip_hdr.dst_ip, ip_hdr.src_ip, hdr.dst_port, hdr.src_port, 0, hdr.seq + 1, TCP_RST | TCP_ACK, 0, 0, nil)
		}
		return
	}

	if slot < 0 {
		// Segment for unknown connection -> reply RST per RFC 793
		if (hdr.flags & TCP_ACK) != 0 {
			_ = tcp_emit(s, ip_hdr.dst_ip, ip_hdr.src_ip, hdr.dst_port, hdr.src_port, hdr.ack, 0, TCP_RST, 0, 0, nil)
		} else {
			_ = tcp_emit(s, ip_hdr.dst_ip, ip_hdr.src_ip, hdr.dst_port, hdr.src_port, 0, hdr.seq + u32(len(payload)), TCP_RST | TCP_ACK, 0, 0, nil)
		}
		return
	}

	s.tcp_flows.last_active_ns[slot] = now_ns
	state := s.tcp_flows.state[slot]

	// Inbound port-forward handshake completion: guest replies SYN|ACK to our SYN
	if state == .Syn_Sent {
		if (hdr.flags & (TCP_SYN | TCP_ACK)) == (TCP_SYN | TCP_ACK) && hdr.ack == s.tcp_flows.snd_nxt[slot] {
			s.tcp_flows.rcv_nxt[slot] = hdr.seq + 1
			s.tcp_flows.snd_una[slot] = hdr.ack
			if hdr.has_wscale {
				s.tcp_flows.snd_wscale[slot] = hdr.wscale
				s.tcp_flows.wscale_enabled[slot] = true
			}
			s.tcp_flows.snd_wnd[slot] = u32(hdr.window)
			if hdr.mss >= 536 && hdr.mss < s.tcp_flows.mss[slot] {
				s.tcp_flows.mss[slot] = hdr.mss
			}
			tcp_set_state(s, slot, .Established)
			_ = tcp_emit_flow(s, slot, TCP_ACK, 0, nil)
		}
		return
	}

	if (hdr.flags & TCP_ACK) != 0 {
		// Update snd_una if ack advances within [snd_una, snd_nxt]
		if i32(hdr.ack - s.tcp_flows.snd_una[slot]) > 0 && i32(s.tcp_flows.snd_nxt[slot] - hdr.ack) >= 0 {
			s.tcp_flows.snd_una[slot] = hdr.ack
		}
		ws := s.tcp_flows.snd_wscale[slot] if s.tcp_flows.wscale_enabled[slot] else 0
		s.tcp_flows.snd_wnd[slot] = u32(hdr.window) << ws
	}

	if state == .Syn_Rcvd {
		if (hdr.flags & TCP_ACK) != 0 && hdr.ack == s.tcp_flows.snd_nxt[slot] {
			tcp_set_state(s, slot, .Established)
			state = .Established
		} else {
			return
		}
	}

	if state == .Last_Ack {
		if (hdr.flags & TCP_ACK) != 0 && hdr.ack == s.tcp_flows.snd_nxt[slot] {
			tcp_close_slot(s, slot)
		}
		return
	}

	if state != .Established && state != .Fin_Wait && state != .Close_Wait {
		return
	}

	need_ack := false

	// Accept in-order or partially overlapping guest payload bytes
	if len(payload) > 0 {
		rcv_nxt := s.tcp_flows.rcv_nxt[slot]
		delta := i32(rcv_nxt - hdr.seq)
		if delta >= 0 && int(delta) < len(payload) {
			fresh := payload[int(delta):]
			written := tcp_tx_write(s, slot, fresh)
			s.tcp_flows.rcv_nxt[slot] = rcv_nxt + u32(written)
			if s.tx_batch_active && (hdr.flags & TCP_FIN) == 0 {
				s.tcp_flows.pending_ack[slot] = true
				if tcp_tx_free(s, slot) < 16384 {
					s.tcp_flows.pending_tx_flush[slot] = false
					if !tcp_tx_flush(s, slot) {
						return
					}
				} else {
					s.tcp_flows.pending_tx_flush[slot] = true
				}
			} else {
				need_ack = true
				if !tcp_tx_flush(s, slot) {
					return
				}
			}
		} else {
			// Duplicate or out-of-order segment -> re-ACK current rcv_nxt
			need_ack = true
		}
	}

	// Handle FIN from guest
	if (hdr.flags & TCP_FIN) != 0 {
		end_seq := hdr.seq + u32(len(payload))
		if end_seq == s.tcp_flows.rcv_nxt[slot] {
			s.tcp_flows.rcv_nxt[slot] += 1
			s.tcp_flows.guest_fin_rcvd[slot] = true
			need_ack = true
			s.tcp_flows.pending_tx_flush[slot] = false
			if !tcp_tx_flush(s, slot) {
				return
			}
			if state == .Established {
				tcp_set_state(s, slot, .Close_Wait)
			} else if state == .Fin_Wait {
				s.tcp_flows.pending_ack[slot] = false
				_ = tcp_emit_flow(s, slot, TCP_ACK, 0, nil)
				tcp_close_slot(s, slot)
				return
			}
		}
	}

	if need_ack {
		s.tcp_flows.pending_ack[slot] = false
		_ = tcp_emit_flow(s, slot, TCP_ACK, 0, nil)
	}
}

@(private)
tcp_poll_event :: proc(s: ^Stack, slot: int, revents: posix.Poll_Event, now_ns: i64) -> int {
	state := s.tcp_flows.state[slot]
	fd := s.tcp_flows.fd[slot]
	if state == .Closed || fd < 0 {
		return 0
	}
	if .NVAL in revents {
		tcp_close_slot(s, slot)
		return 0
	}
	emitted := 0

	// 1. Outbound non-blocking connect() completion
	if state == .Connecting {
		if .OUT in revents || .ERR in revents || .HUP in revents {
			so_err: c.int = 0
			elen := posix.socklen_t(size_of(so_err))
			_ = posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &so_err, &elen)
			if so_err != 0 {
				_ = tcp_emit(
					s,
					s.tcp_flows.dst_ip[slot],
					s.tcp_flows.guest_ip[slot],
					s.tcp_flows.dst_port[slot],
					s.tcp_flows.guest_port[slot],
					0,
					s.tcp_flows.rcv_nxt[slot],
					TCP_RST | TCP_ACK,
					0,
					0,
					nil,
				)
				tcp_close_slot(s, slot)
				return 1
			}
			tcp_set_state(s, slot, .Syn_Rcvd)
			s.tcp_flows.last_active_ns[slot] = now_ns
			if tcp_emit_flow(s, slot, TCP_SYN | TCP_ACK, TCP_MSS, nil) {
				s.tcp_flows.snd_nxt[slot] += 1
				emitted += 1
			}
		}
		return emitted
	}

	// 2. Flush buffered guest -> host TX bytes if writable
	if (.OUT in revents || .ERR in revents || .HUP in revents) && tcp_tx_used(s, slot) > 0 {
		prev_free := tcp_tx_free(s, slot)
		s.tcp_flows.last_active_ns[slot] = now_ns
		if !tcp_tx_flush(s, slot) {
			return 1
		}
		// Send a window update ACK when significant TX buffer space reopened so the guest never stalls on zero-window.
		if prev_free < u32(TCP_TX_BUF_SIZE) / 2 && tcp_tx_free(s, slot) >= u32(TCP_TX_BUF_SIZE) / 2 {
			if tcp_emit_flow(s, slot, TCP_ACK, 0, nil) {
				emitted += 1
			}
		}
	}

	// 3. Read host -> guest RX bytes if readable and connection can send to guest
	if (.IN in revents || .HUP in revents || .ERR in revents) && (state == .Established || state == .Close_Wait) {
		mss := int(min(u32(s.tcp_flows.mss[slot]), u32(TCP_MSS)))
		if mss <= 0 {
			mss = int(TCP_MSS)
		}
		if s.rx_gso_enabled {
			// Zero-copy GSO fast path: recv() up to 64 KiB directly into a GSO ring slab
			// after the 54-byte Eth+IP+TCP header, avoiding intermediate copies and 44x
			// per-MSS framing/virtqueue/skb overhead.
			for _ in 0 ..< 16 {
				in_flight := s.tcp_flows.snd_nxt[slot] - s.tcp_flows.snd_una[slot]
				if in_flight >= s.tcp_flows.snd_wnd[slot] {
					break
				}
				avail_wnd := int(s.tcp_flows.snd_wnd[slot] - in_flight)
				max_read := min(avail_wnd, TCP_GSO_MAX_DATA)
				if max_read <= 0 {
					break
				}
				gbuf, gslot, gok := rx_ring_alloc_gso(&s.rx_ring)
				if !gok {
					break
				}
				rn := posix.recv(fd, &gbuf[TCP_GSO_HDR_LEN], c.size_t(max_read), {})
				if rn > 0 {
					s.tcp_flows.last_active_ns[slot] = now_ns
					is_gso := int(rn) > mss
					wnd := tcp_flow_advertised_wnd(s, slot, TCP_PSH | TCP_ACK)
					total_len := build_tcp_hdr_inplace(
						gbuf,
						s.guest_mac,
						s.gateway_mac,
						s.tcp_flows.dst_ip[slot],
						s.tcp_flows.guest_ip[slot],
						s.tcp_flows.dst_port[slot],
						s.tcp_flows.guest_port[slot],
						s.tcp_flows.snd_nxt[slot],
						s.tcp_flows.rcv_nxt[slot],
						TCP_PSH | TCP_ACK,
						wnd,
						int(rn),
						next_ip_id(s),
						is_gso,
					)
					if total_len <= 0 {
						break
					}
					rx_flags := RX_FRAME_FLAG_GSO_TCPV4 if is_gso else RX_FRAME_FLAG_CSUM_VALID
					gso_sz := u16(mss) if is_gso else u16(0)
					rx_ring_commit_gso(&s.rx_ring, gslot, u32(total_len), rx_flags, gso_sz)
					s.stats.rx_frames += 1
					s.stats.tcp_rx += 1
					s.tcp_flows.snd_nxt[slot] += u32(rn)
					emitted += 1
					if int(rn) < max_read {
						break
					}
					continue
				}
				if rn == 0 {
					s.tcp_flows.last_active_ns[slot] = now_ns
					if tcp_emit_flow(s, slot, TCP_FIN | TCP_ACK, 0, nil) {
						s.tcp_flows.snd_nxt[slot] += 1
						emitted += 1
					}
					tcp_set_state(s, slot, .Fin_Wait if state == .Established else .Last_Ack)
					break
				}
				err := posix.errno()
				if err == .EAGAIN || err == .EWOULDBLOCK || err == .EINTR {
					break
				}
				_ = tcp_emit_flow(s, slot, TCP_RST | TCP_ACK, 0, nil)
				tcp_close_slot(s, slot)
				emitted += 1
				break
			}
			return emitted
		}

		buf: [64 * int(TCP_MSS)]u8
		segs_emitted := 0
		for segs_emitted < 256 {
			free_slots := rx_ring_free(&s.rx_ring) - 1
			if free_slots <= 0 {
				break
			}
			in_flight := s.tcp_flows.snd_nxt[slot] - s.tcp_flows.snd_una[slot]
			if in_flight >= s.tcp_flows.snd_wnd[slot] {
				break
			}
			avail_wnd := int(s.tcp_flows.snd_wnd[slot] - in_flight)
			max_segs := min(free_slots, 256 - segs_emitted)
			max_read := min(avail_wnd, min(max_segs * mss, len(buf)))
			if max_read <= 0 {
				break
			}

			rn := posix.recv(fd, &buf[0], c.size_t(max_read), {})
			if rn > 0 {
				s.tcp_flows.last_active_ns[slot] = now_ns
				off := 0
				for off < int(rn) {
					seg_len := min(int(rn) - off, mss)
					flags: u8 = (TCP_PSH | TCP_ACK) if (off + seg_len >= int(rn)) else TCP_ACK
					if !tcp_emit_flow(s, slot, flags, 0, buf[off : off + seg_len]) {
						break
					}
					s.tcp_flows.snd_nxt[slot] += u32(seg_len)
					emitted += 1
					segs_emitted += 1
					off += seg_len
				}
				if int(rn) < max_read {
					break
				}
				continue
			}
			if rn == 0 {
				// Host closed write half -> send FIN|ACK to guest
				s.tcp_flows.last_active_ns[slot] = now_ns
				if tcp_emit_flow(s, slot, TCP_FIN | TCP_ACK, 0, nil) {
					s.tcp_flows.snd_nxt[slot] += 1
					emitted += 1
				}
				tcp_set_state(s, slot, .Fin_Wait if state == .Established else .Last_Ack)
				break
			}
			// rn < 0
			err := posix.errno()
			if err == .EAGAIN || err == .EWOULDBLOCK || err == .EINTR {
				break
			}
			_ = tcp_emit_flow(s, slot, TCP_RST | TCP_ACK, 0, nil)
			tcp_close_slot(s, slot)
			emitted += 1
			break
		}
	}

	return emitted
}

@(private)
port_forward_accept :: proc(s: ^Stack, pf_slot: int, now_ns: i64) -> int {
	lfd := s.port_forwards.listen_fd[pf_slot]
	if !s.port_forwards.active[pf_slot] || lfd < 0 {
		return 0
	}
	emitted := 0
	for _ in 0 ..< 4 {
		if rx_ring_free(&s.rx_ring) < 2 {
			break
		}
		peer: posix.sockaddr_in
		plen := posix.socklen_t(size_of(peer))
		cfd := posix.accept(lfd, (^posix.sockaddr)(&peer), &plen)
		if cfd < 0 {
			break
		}
		set_nonblocking(cfd)
		set_tcp_socket_opts(cfd)

		slot := tcp_alloc_inbound_slot(s)
		if slot < 0 {
			posix.close(cfd)
			break
		}

		peer_port := u16(peer.sin_port)
		// Guarantee a unique 4-tuple ephemeral peer port across all active TCP flows.
		if peer_port == 0 || tcp_find_flow(s, s.guest_ip, s.port_forwards.guest_port[pf_slot], s.gateway_ip, peer_port) >= 0 {
			found_port := false
			for _ in 0 ..< 16384 {
				s.pf_port_counter += 1
				if s.pf_port_counter < 49152 {
					s.pf_port_counter = 49152
				}
				if tcp_find_flow(s, s.guest_ip, s.port_forwards.guest_port[pf_slot], s.gateway_ip, s.pf_port_counter) < 0 {
					peer_port = s.pf_port_counter
					found_port = true
					break
				}
			}
			if !found_port {
				posix.close(cfd)
				break
			}
		}

		isn := tcp_next_isn(s)
		s.tcp_flows.fd[slot] = cfd
		tcp_set_state(s, slot, .Syn_Sent)
		s.tcp_flows.guest_ip[slot] = s.guest_ip
		s.tcp_flows.guest_port[slot] = s.port_forwards.guest_port[pf_slot]
		s.tcp_flows.dst_ip[slot] = s.gateway_ip
		s.tcp_flows.dst_port[slot] = peer_port
		s.tcp_flows.mss[slot] = TCP_MSS
		s.tcp_flows.snd_wscale[slot] = 0
		s.tcp_flows.wscale_enabled[slot] = true
		s.tcp_flows.snd_nxt[slot] = isn
		s.tcp_flows.snd_una[slot] = isn
		s.tcp_flows.rcv_nxt[slot] = 0
		s.tcp_flows.snd_wnd[slot] = 32768
		s.tcp_flows.tx_head[slot] = 0
		s.tcp_flows.tx_tail[slot] = 0
		s.tcp_flows.guest_fin_rcvd[slot] = false
		s.tcp_flows.host_shut_wr[slot] = false
		s.tcp_flows.pending_ack[slot] = false
		s.tcp_flows.pending_tx_flush[slot] = false
		s.tcp_flows.last_active_ns[slot] = now_ns

		s.stats.port_fwd_accepts += 1
		if tcp_emit_flow(s, slot, TCP_SYN, TCP_MSS, nil) {
			s.tcp_flows.snd_nxt[slot] += 1
			emitted += 1
		}
	}
	return emitted
}

@(private)
tcp_expire_idle :: proc(s: ^Stack, now_ns: i64) {
	for i in 0 ..< MAX_TCP_FLOWS {
		if s.tcp_flows.state[i] != .Closed && now_ns - s.tcp_flows.last_active_ns[i] > TCP_IDLE_TIMEOUT_NS {
			tcp_close_slot(s, i)
		}
	}
}
