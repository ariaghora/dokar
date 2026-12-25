package net

import "core:c"
import "core:sys/posix"
import "core:time"

when ODIN_OS == .Darwin {
	foreign import libsystem_netrand "system:System.framework"

	@(private = "file")
	@(default_calling_convention = "c")
	foreign libsystem_netrand {
		arc4random_buf :: proc(buf: rawptr, nbytes: c.size_t) ---
	}
}

FRAME_BUF_SIZE    :: 2048
RX_RING_CAP       :: 1024
RX_RING_MASK      :: RX_RING_CAP - 1
MAX_UDP_FLOWS     :: 128
MAX_ICMP_FLOWS    :: 32
MAX_OUTBOUND_TCP_FLOWS :: 128
MAX_INBOUND_TCP_FLOWS  :: 64
MAX_TCP_FLOWS          :: MAX_OUTBOUND_TCP_FLOWS + MAX_INBOUND_TCP_FLOWS
MAX_PORT_FORWARDS :: 32
TCP_TX_BUF_SIZE   :: 131072
MAX_POLL_FDS      :: MAX_UDP_FLOWS + MAX_ICMP_FLOWS + MAX_TCP_FLOWS + MAX_PORT_FORWARDS + 1

GSO_RING_CAP      :: 32
GSO_RING_MASK     :: GSO_RING_CAP - 1
GSO_BUF_SIZE      :: 65536
TCP_GSO_MAX_DATA  :: 44 * int(TCP_MSS) // 64240 B payload (54B hdr + 64240B <= 65536B, IP total_len = 64280 <= 65535)

RX_FRAME_FLAG_CSUM_VALID :: u8(1 << 0) // Offloaded/verified L4 csum -> VIRTIO_NET_HDR_F_DATA_VALID
RX_FRAME_FLAG_GSO_TCPV4  :: u8(1 << 1) // TCPv4 GSO super-frame -> VIRTIO_NET_HDR_F_NEEDS_CSUM + GSO_TCPV4

// Pre-allocated fixed 2 KiB packet buffer ring pool (zero heap allocs on TX/RX).
// Large TCP GSO frames use the separate 32 x 64 KiB slab (untouched pages stay unmapped on macOS).
RX_Ring :: struct {
	frames:     [RX_RING_CAP][FRAME_BUF_SIZE]u8,
	lens:       [RX_RING_CAP]u32,
	flags:      [RX_RING_CAP]u8,
	gso_slot:   [RX_RING_CAP]i16,
	gso_size:   [RX_RING_CAP]u16,
	head:       u32,
	tail:       u32,
	gso_frames: [GSO_RING_CAP][GSO_BUF_SIZE]u8,
	gso_head:   u32,
	gso_tail:   u32,
}

@(private)
Poll_Kind :: enum u8 {
	UDP,
	ICMP,
	TCP,
	Port_Forward,
	Switch,
}

@(private)
Poll_Meta :: struct {
	kind: Poll_Kind,
	slot: u16,
}

Stack_Config :: struct {
	gateway_ip:                [4]u8,
	guest_ip:                  [4]u8,
	dns_ip:                    [4]u8,
	netmask:                   [4]u8,
	gateway_mac:               [6]u8,
	guest_mac:                 [6]u8,
	upstream_dns_ip:           [4]u8,
	upstream_dns_servers:      [MAX_UPSTREAM_DNS][4]u8,
	upstream_dns_ports:        [MAX_UPSTREAM_DNS]u16,
	upstream_dns_server_count: int,
	upstream_dns_port:         u16,
	dns_refresh_ttl_ns:        i64,
	dns_failover_timeout_ns:   i64,
	block_host_loopback:       bool,
	switch_cfg:                Switch_Config,
}

Stack_Stats :: struct {
	tx_frames:         u64,
	rx_frames:         u64,
	rx_dropped:        u64,
	malformed_dropped: u64,
	arp_replies:       u64,
	dhcp_replies:      u64,
	icmp_replies:      u64,
	udp_tx:            u64,
	udp_rx:            u64,
	tcp_tx:            u64,
	tcp_rx:            u64,
	tcp_resets:        u64,
	port_fwd_accepts:  u64,
	dns_local_replies: u64,
	dns_peer_replies:  u64,
	switch_tx:         u64,
	switch_rx:         u64,
	switch_bcast:      u64,
	switch_drops:      u64,
}

Stack :: struct {
	gateway_ip:        [4]u8,
	guest_ip:          [4]u8,
	dns_ip:            [4]u8,
	netmask:           [4]u8,
	gateway_mac:       [6]u8,
	guest_mac:         [6]u8,
	upstream_dns_ip:              [4]u8,
	upstream_dns_ips:             [MAX_UPSTREAM_DNS][4]u8,
	upstream_dns_ports:           [MAX_UPSTREAM_DNS]u16,
	upstream_dns_count:           int,
	upstream_dns_resolved:        bool,
	upstream_dns_explicit:        bool,
	upstream_dns_last_refresh_ns: i64,
	dns_refresh_ttl_ns:           i64,
	dns_failover_timeout_ns:      i64,
	dns_pending_count:            int,
	dns_clock_fn:                 DNS_Clock_Fn,
	dns_discover_fn:              DNS_Discover_Fn,
	dns_hook_ctx:                 rawptr,
	dns_routes:                   [MAX_DNS_ROUTES]DNS_Domain_Route,
	dns_route_count:              int,
	extra_hosts:                  [MAX_EXTRA_HOSTS]DNS_Host_Entry,
	extra_host_count:             int,
	upstream_dns_port: u16,
	ip_id_counter:     u16,
	tcp_isn_counter:   u32,
	pf_port_counter:   u16,
	block_host_loopback: bool,
	active_tcp_flows:  int,
	tx_batch_active:   bool,
	rx_csum_offload:   bool,
	rx_gso_enabled:    bool,

	// Pre-allocated flat SoA NAT tables & packet ring pool
	rx_ring:       RX_Ring,
	udp_flows:     #soa[MAX_UDP_FLOWS]UDP_Flow,
	dns_failover:  #soa[MAX_UDP_FLOWS]DNS_Failover,
	udp_pf_peers:  #soa[MAX_UDP_PF_PEERS]UDP_PF_Peer,
	icmp_flows:    #soa[MAX_ICMP_FLOWS]ICMP_Flow,
	tcp_flows:     #soa[MAX_TCP_FLOWS]TCP_Flow,
	port_forwards: #soa[MAX_PORT_FORWARDS]Port_Forward,
	peer_switch:   Peer_Switch,

	// Inline poll arrays -> zero heap allocations in stack_poll()
	poll_fds:  [MAX_POLL_FDS]posix.pollfd,
	poll_meta: [MAX_POLL_FDS]Poll_Meta,

	stats: Stack_Stats,
}

@(private)
rx_ring_count :: #force_inline proc(r: ^RX_Ring) -> int {
	return int(r.tail - r.head)
}

@(private)
rx_ring_free :: #force_inline proc(r: ^RX_Ring) -> int {
	return RX_RING_CAP - rx_ring_count(r)
}

@(private)
rx_ring_alloc :: proc(r: ^RX_Ring) -> ([]u8, bool) {
	if rx_ring_free(r) == 0 {
		return nil, false
	}
	idx := r.tail & RX_RING_MASK
	return r.frames[idx][:], true
}

@(private)
rx_ring_commit :: proc(r: ^RX_Ring, length: u16, flags: u8 = 0) {
	idx := r.tail & RX_RING_MASK
	r.lens[idx] = u32(length)
	r.flags[idx] = flags
	r.gso_slot[idx] = -1
	r.gso_size[idx] = 0
	r.tail += 1
}

@(private)
gso_ring_count :: #force_inline proc(r: ^RX_Ring) -> int {
	return int(r.gso_tail - r.gso_head)
}

@(private)
gso_ring_free :: #force_inline proc(r: ^RX_Ring) -> int {
	return GSO_RING_CAP - gso_ring_count(r)
}

@(private)
rx_ring_alloc_gso :: proc(r: ^RX_Ring) -> ([]u8, u32, bool) {
	if rx_ring_free(r) == 0 || gso_ring_free(r) == 0 {
		return nil, 0, false
	}
	gslot := r.gso_tail & GSO_RING_MASK
	return r.gso_frames[gslot][:], gslot, true
}

@(private)
rx_ring_commit_gso :: proc(r: ^RX_Ring, gslot: u32, length: u32, flags: u8, gso_size: u16) {
	idx := r.tail & RX_RING_MASK
	r.lens[idx] = length
	r.flags[idx] = flags
	r.gso_slot[idx] = i16(gslot)
	r.gso_size[idx] = gso_size
	r.gso_tail += 1
	r.tail += 1
}

@(private)
seed_net_rand_u32 :: proc() -> u32 {
	val: u32
	when ODIN_OS == .Darwin {
		arc4random_buf(&val, size_of(val))
	} else {
		t := u64(monotonic_ns()) ~ (u64(posix.getpid()) << 32)
		val = u32(t ~ (t >> 32))
	}
	return val
}

@(private)
seed_net_rand_u16 :: proc() -> u16 {
	val: u16
	when ODIN_OS == .Darwin {
		arc4random_buf(&val, size_of(val))
	} else {
		val = u16(seed_net_rand_u32())
	}
	return val
}

// Unconditionally blocks direct guest egress to host loopback (127.0.0.0/8),
// "this network" (0.0.0.0/8, which routes to localhost on BSD/macOS), and
// link-local / metadata addresses (169.254.0.0/16).
@(private)
is_blocked_egress_ip :: #force_inline proc(ip: [4]u8) -> bool {
	return ip[0] == 127 || ip[0] == 0 || (ip[0] == 169 && ip[1] == 254)
}

@(private)
next_ip_id :: #force_inline proc(s: ^Stack) -> u16 {
	s.ip_id_counter += 1
	return s.ip_id_counter
}

@(private)
monotonic_ns :: #force_inline proc() -> i64 {
	return time.tick_now()._nsec
}

@(private)
set_nonblocking :: proc(fd: posix.FD) {
	flags := posix.fcntl(fd, .GETFL)
	if flags >= 0 {
		_ = posix.fcntl(fd, .SETFL, flags | posix.O_NONBLOCK)
	}
}

@(private)
set_tcp_socket_opts :: proc(fd: posix.FD) {
	one: c.int = 1
	_ = posix.setsockopt(fd, c.int(posix.Protocol.TCP), posix.Sock_Option(posix.TCP_NODELAY), &one, size_of(one))
	buf_sz: c.int = 2 * 1024 * 1024
	_ = posix.setsockopt(fd, posix.SOL_SOCKET, .RCVBUF, &buf_sz, size_of(buf_sz))
	_ = posix.setsockopt(fd, posix.SOL_SOCKET, .SNDBUF, &buf_sz, size_of(buf_sz))
	when ODIN_OS == .Darwin {
		SO_NOSIGPIPE :: posix.Sock_Option(0x1022)
		_ = posix.setsockopt(fd, posix.SOL_SOCKET, SO_NOSIGPIPE, &one, size_of(one))
	}
}

@(private)
make_sockaddr_in :: proc(ip: [4]u8, port: u16) -> posix.sockaddr_in {
	sa: posix.sockaddr_in
	when ODIN_OS == .Darwin {
		sa.sin_len = size_of(posix.sockaddr_in)
	}
	sa.sin_family = .INET
	sa.sin_port = posix.in_port_t(port)
	raw_ip := (u32(ip[0]) << 24) | (u32(ip[1]) << 16) | (u32(ip[2]) << 8) | u32(ip[3])
	sa.sin_addr.s_addr = posix.in_addr_t(raw_ip)
	return sa
}

@(private)
parse_ipv4_ascii :: proc(s: []u8) -> (ip: [4]u8, ok: bool) {
	octet_idx := 0
	val: u32 = 0
	digits := 0
	for ch in s {
		if ch >= '0' && ch <= '9' {
			val = val * 10 + u32(ch - '0')
			if val > 255 {
				return {}, false
			}
			digits += 1
		} else if ch == '.' {
			if digits == 0 || octet_idx >= 3 {
				return {}, false
			}
			ip[octet_idx] = u8(val)
			octet_idx += 1
			val = 0
			digits = 0
		} else if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == '#' {
			break
		} else {
			return {}, false
		}
	}
	if digits == 0 || octet_idx != 3 {
		return {}, false
	}
	ip[3] = u8(val)
	return ip, true
}

stack_init :: proc(s: ^Stack, cfg: Stack_Config = {}) {
	// Initialize scalar & SoA metadata fields WITHOUT zeroing the large packet/TX
	// ring data slabs (rx_ring.frames, rx_ring.gso_frames, tcp_flows.tx_buf), so
	// untouched virtual pages are never faulted into physical RSS on idle microVMs.
	s.rx_ring.head = 0
	s.rx_ring.tail = 0
	s.rx_ring.gso_head = 0
	s.rx_ring.gso_tail = 0
	s.stats = {}
	s.peer_switch = {}
	s.gateway_ip = cfg.gateway_ip if cfg.gateway_ip != {} else DEFAULT_GATEWAY_IP
	s.guest_ip = cfg.guest_ip if cfg.guest_ip != {} else DEFAULT_GUEST_IP
	s.dns_ip = cfg.dns_ip if cfg.dns_ip != {} else DEFAULT_DNS_IP
	s.netmask = cfg.netmask if cfg.netmask != {} else DEFAULT_NETMASK
	s.gateway_mac = cfg.gateway_mac if cfg.gateway_mac != {} else DEFAULT_GATEWAY_MAC
	s.guest_mac = cfg.guest_mac if cfg.guest_mac != {} else DEFAULT_GUEST_MAC
	s.upstream_dns_ips = {}
	s.upstream_dns_ports = {}
	s.upstream_dns_count = 0
	s.dns_route_count = 0
	s.extra_host_count = 0
	s.ip_id_counter = 0
	s.upstream_dns_explicit = false
	s.upstream_dns_last_refresh_ns = 0
	s.dns_refresh_ttl_ns = cfg.dns_refresh_ttl_ns if cfg.dns_refresh_ttl_ns > 0 else DNS_DISCOVERY_TTL_NS
	s.dns_failover_timeout_ns = cfg.dns_failover_timeout_ns if cfg.dns_failover_timeout_ns > 0 else DNS_FAILOVER_TIMEOUT_NS
	s.dns_pending_count = 0
	s.dns_clock_fn = nil
	s.dns_discover_fn = nil
	s.dns_hook_ctx = nil

	if cfg.upstream_dns_server_count > 0 {
		limit := min(cfg.upstream_dns_server_count, MAX_UPSTREAM_DNS)
		for idx in 0 ..< limit {
			ip := cfg.upstream_dns_servers[idx]
			port := cfg.upstream_dns_ports[idx]
			if ip == {0, 0, 0, 0} || s.upstream_dns_count >= MAX_UPSTREAM_DNS {
				continue
			}
			dup := false
			for k in 0 ..< s.upstream_dns_count {
				if s.upstream_dns_ips[k] == ip && s.upstream_dns_ports[k] == port {
					dup = true
					break
				}
			}
			if !dup {
				s.upstream_dns_ips[s.upstream_dns_count] = ip
				s.upstream_dns_ports[s.upstream_dns_count] = port
				s.upstream_dns_count += 1
			}
		}
		if s.upstream_dns_count > 0 {
			s.upstream_dns_ip = s.upstream_dns_ips[0]
			s.upstream_dns_resolved = true
			s.upstream_dns_explicit = true
		}
	} else if cfg.upstream_dns_ip != {} {
		s.upstream_dns_ip = cfg.upstream_dns_ip
		s.upstream_dns_ips[0] = cfg.upstream_dns_ip
		s.upstream_dns_count = 1
		s.upstream_dns_resolved = true
		s.upstream_dns_explicit = true
	}
	if !s.upstream_dns_explicit {
		// Defer host DNS discovery (macOS scutil --dns / /etc/resolv.conf) until
		// the first forwarded DNS query so cold boots pay zero subprocess overhead.
		s.upstream_dns_ip = {1, 1, 1, 1}
		s.upstream_dns_resolved = false
	}
	s.upstream_dns_port = cfg.upstream_dns_port if cfg.upstream_dns_port != 0 else 53
	s.block_host_loopback = cfg.block_host_loopback
	s.ip_id_counter = seed_net_rand_u16()
	s.tcp_isn_counter = seed_net_rand_u32()
	s.pf_port_counter = 49152 + (seed_net_rand_u16() % 16384)
	s.active_tcp_flows = 0
	s.tx_batch_active = false
	s.rx_csum_offload = false
	s.rx_gso_enabled = false

	for i in 0 ..< MAX_UDP_FLOWS {
		s.udp_flows.active[i] = false
		s.udp_flows.is_dns[i] = false
		s.udp_flows.dns_txid[i] = 0
		s.udp_flows.fd[i] = -1
		s.dns_failover.pending[i] = false
		s.dns_failover.connected[i] = false
		s.dns_failover.candidate_count[i] = 0
		s.dns_failover.candidate_idx[i] = 0
		s.dns_failover.query_len[i] = 0
		s.dns_failover.connected_port[i] = 0
		s.dns_failover.connected_ip[i] = {}
		s.dns_failover.attempt_sent_ns[i] = 0
	}
	for i in 0 ..< MAX_UDP_PF_PEERS {
		s.udp_pf_peers.active[i] = false
	}
	for i in 0 ..< MAX_ICMP_FLOWS {
		s.icmp_flows.active[i] = false
		s.icmp_flows.fd[i] = -1
	}
	for i in 0 ..< MAX_TCP_FLOWS {
		s.tcp_flows.state[i] = .Closed
		s.tcp_flows.fd[i] = -1
		s.tcp_flows.tx_head[i] = 0
		s.tcp_flows.tx_tail[i] = 0
		s.tcp_flows.pending_ack[i] = false
		s.tcp_flows.pending_tx_flush[i] = false
		s.tcp_flows.snd_wscale[i] = 0
		s.tcp_flows.wscale_enabled[i] = false
	}
	for i in 0 ..< MAX_PORT_FORWARDS {
		s.port_forwards.active[i] = false
		s.port_forwards.listen_fd[i] = -1
	}
	s.peer_switch.sock_fd = -1

	if cfg.switch_cfg.enabled {
		_ = switch_init(&s.peer_switch, cfg.switch_cfg, s.guest_ip, s.guest_mac)
	}
}

stack_destroy :: proc(s: ^Stack) {
	switch_destroy(&s.peer_switch)
	for i in 0 ..< MAX_UDP_FLOWS {
		udp_close_slot(s, i)
	}
	udp_pf_clear(s)
	for i in 0 ..< MAX_ICMP_FLOWS {
		icmp_close_slot(s, i)
	}
	for i in 0 ..< MAX_TCP_FLOWS {
		tcp_close_slot(s, i)
	}
	for i in 0 ..< MAX_PORT_FORWARDS {
		if s.port_forwards.active[i] {
			if s.port_forwards.listen_fd[i] >= 0 {
				posix.close(s.port_forwards.listen_fd[i])
			}
			s.port_forwards.active[i] = false
			s.port_forwards.listen_fd[i] = -1
		}
	}
}

// Binds a non-blocking TCP or UDP socket on bind_ip:host_port (pass host_port=0 for an
// ephemeral OS-assigned port) and forwards inbound traffic to guest_ip:guest_port.
stack_add_port_forward :: proc(
	s: ^Stack,
	host_port: u16,
	guest_port: u16,
	bind_ip := [4]u8{0, 0, 0, 0},
	proto := Port_Proto.TCP,
) -> (bound_port: u16, ok: bool) {
	slot := -1
	for i in 0 ..< MAX_PORT_FORWARDS {
		if !s.port_forwards.active[i] {
			slot = i
			break
		}
	}
	if slot < 0 || guest_port == 0 {
		return 0, false
	}

	fd: posix.FD = -1
	if proto == .UDP {
		fd = posix.socket(.INET, .DGRAM, .UDP)
	} else {
		fd = posix.socket(.INET, .STREAM, .TCP)
	}
	if fd < 0 {
		return 0, false
	}
	one: c.int = 1
	_ = posix.setsockopt(fd, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
	set_nonblocking(fd)

	sa := make_sockaddr_in(bind_ip, host_port)
	if posix.bind(fd, (^posix.sockaddr)(&sa), size_of(sa)) != .OK {
		posix.close(fd)
		return 0, false
	}
	if proto == .TCP {
		if posix.listen(fd, 16) != .OK {
			posix.close(fd)
			return 0, false
		}
	}

	bound: posix.sockaddr_in
	blen := posix.socklen_t(size_of(bound))
	if posix.getsockname(fd, (^posix.sockaddr)(&bound), &blen) != .OK {
		posix.close(fd)
		return 0, false
	}
	actual_port := u16(bound.sin_port)

	s.port_forwards.active[slot] = true
	s.port_forwards.proto[slot] = proto
	s.port_forwards.bind_ip[slot] = bind_ip
	s.port_forwards.listen_fd[slot] = fd
	s.port_forwards.host_port[slot] = actual_port
	s.port_forwards.guest_port[slot] = guest_port
	return actual_port, true
}

@(private)
handle_arp :: proc(s: ^Stack, data: []u8) {
	arp, ok := parse_arp(data)
	if !ok {
		s.stats.malformed_dropped += 1
		return
	}
	if arp.htype != 1 || arp.ptype != ETH_TYPE_IPV4 || arp.hlen != 6 || arp.plen != 4 {
		return
	}
	if !s.peer_switch.enabled && (arp.sha[0] & 1) == 0 && arp.sha != {} {
		s.guest_mac = arp.sha
	}
	if arp.oper != ARP_OP_REQUEST {
		return
	}
	if arp.tpa != s.gateway_ip && arp.tpa != s.dns_ip {
		return
	}

	slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
	if !slot_ok {
		s.stats.rx_dropped += 1
		return
	}
	n := build_arp_frame(
		slot_buf,
		arp.sha,
		s.gateway_mac,
		ARP_OP_REPLY,
		s.gateway_mac,
		arp.tpa,
		arp.sha,
		arp.spa,
	)
	if n > 0 {
		rx_ring_commit(&s.rx_ring, u16(n))
		s.stats.rx_frames += 1
		s.stats.arp_replies += 1
	}
}

// Ingests a raw Ethernet frame transmitted by the guest (zero heap allocations).
// Immediate replies (ARP, DHCP, gateway ICMP, TCP ACK/SYN-ACK) are queued in rx_ring.
stack_push_tx_frame :: proc(s: ^Stack, eth_frame: []u8) {
	stack_push_tx_frame_ex(s, eth_frame, false)
}

stack_push_tx_frame_ex :: proc(s: ^Stack, eth_frame: []u8, skip_l4_csum: bool) {
	s.stats.tx_frames += 1
	eth, payload, ok := parse_eth(eth_frame)
	if !ok {
		s.stats.malformed_dropped += 1
		return
	}
	// Learn unicast guest MAC from incoming frames (disabled when peer switch locks endpoint identity).
	if !s.peer_switch.enabled && (eth.src_mac[0] & 1) == 0 && eth.src_mac != {} {
		s.guest_mac = eth.src_mac
	}

	if switch_tx_frame(s, eth, eth_frame) {
		return
	}

	switch eth.ethertype {
	case ETH_TYPE_ARP:
		handle_arp(s, payload)
	case ETH_TYPE_IPV4:
		ip_hdr, ip_pay, iok := parse_ipv4(payload)
		if !iok {
			s.stats.malformed_dropped += 1
			return
		}
		switch ip_hdr.proto {
		case IP_PROTO_ICMP:
			handle_icmp(s, ip_hdr, ip_pay)
		case IP_PROTO_UDP:
			handle_udp(s, ip_hdr, ip_pay, skip_l4_csum)
		case IP_PROTO_TCP:
			handle_tcp(s, ip_hdr, ip_pay, skip_l4_csum)
		}
	}
}

// Begins a batched TX kick drain so per-segment TCP send() calls and pure ACKs
// can be coalesced across the entire virtqueue burst. Zero heap allocations.
stack_begin_tx_batch :: proc(s: ^Stack) {
	s.tx_batch_active = true
}

// Ends a batched TX kick drain, flushing any buffered guest->host TCP bytes in
// one send() per active flow and emitting at most one coalesced ACK per flow.
stack_end_tx_batch :: proc(s: ^Stack) {
	s.tx_batch_active = false
	if s.active_tcp_flows <= 0 {
		return
	}
	tcp_flush_tx_batch(s)
}

@(private)
stack_fill_poll_fds :: proc(s: ^Stack, out_fds: []posix.pollfd, fill_meta: bool) -> int {
	nfds := 0
	cap_fds := len(out_fds)
	has_rx_room := rx_ring_free(&s.rx_ring) >= 2

	if s.peer_switch.enabled && s.peer_switch.sock_fd >= 0 && has_rx_room && nfds < cap_fds {
		out_fds[nfds] = posix.pollfd{fd = s.peer_switch.sock_fd, events = {.IN}}
		if fill_meta {
			s.poll_meta[nfds] = Poll_Meta{kind = .Switch, slot = 0}
		}
		nfds += 1
	}

	for i in 0 ..< MAX_PORT_FORWARDS {
		if nfds >= cap_fds {
			return nfds
		}
		if s.port_forwards.active[i] && s.port_forwards.listen_fd[i] >= 0 && has_rx_room {
			out_fds[nfds] = posix.pollfd{fd = s.port_forwards.listen_fd[i], events = {.IN}}
			if fill_meta {
				s.poll_meta[nfds] = Poll_Meta{kind = .Port_Forward, slot = u16(i)}
			}
			nfds += 1
		}
	}

	for i in 0 ..< MAX_UDP_FLOWS {
		if nfds >= cap_fds {
			return nfds
		}
		if s.udp_flows.active[i] && s.udp_flows.fd[i] >= 0 && has_rx_room {
			out_fds[nfds] = posix.pollfd{fd = s.udp_flows.fd[i], events = {.IN}}
			if fill_meta {
				s.poll_meta[nfds] = Poll_Meta{kind = .UDP, slot = u16(i)}
			}
			nfds += 1
		}
	}

	for i in 0 ..< MAX_ICMP_FLOWS {
		if nfds >= cap_fds {
			return nfds
		}
		if s.icmp_flows.active[i] && s.icmp_flows.fd[i] >= 0 && has_rx_room {
			out_fds[nfds] = posix.pollfd{fd = s.icmp_flows.fd[i], events = {.IN}}
			if fill_meta {
				s.poll_meta[nfds] = Poll_Meta{kind = .ICMP, slot = u16(i)}
			}
			nfds += 1
		}
	}

	for i in 0 ..< MAX_TCP_FLOWS {
		if nfds >= cap_fds {
			return nfds
		}
		st := s.tcp_flows.state[i]
		if st == .Closed || s.tcp_flows.fd[i] < 0 {
			continue
		}
		ev: posix.Poll_Event = {}
		if st == .Connecting {
			ev |= {.OUT}
		} else {
			if tcp_tx_used(s, i) > 0 {
				ev |= {.OUT}
			}
			has_tcp_rx_room := has_rx_room && (!s.rx_gso_enabled || gso_ring_free(&s.rx_ring) > 0)
			if (st == .Established || st == .Close_Wait) && has_tcp_rx_room {
				in_flight := s.tcp_flows.snd_nxt[i] - s.tcp_flows.snd_una[i]
				if in_flight < s.tcp_flows.snd_wnd[i] {
					ev |= {.IN}
				}
			}
		}
		if ev != {} {
			out_fds[nfds] = posix.pollfd{fd = s.tcp_flows.fd[i], events = ev}
			if fill_meta {
				s.poll_meta[nfds] = Poll_Meta{kind = .TCP, slot = u16(i)}
			}
			nfds += 1
		}
	}

	return nfds
}

// Copies the currently active pollfd descriptors into out so an external poll
// thread can block in posix.poll() without holding the device mutex.
stack_collect_poll_fds :: proc(s: ^Stack, out: []posix.pollfd) -> int {
	return stack_fill_poll_fds(s, out, false)
}

// Computes the optimal idle poll timeout (in ms) for an external network pump thread:
//   - 10 ms when rx_ring still holds undelivered frames waiting on guest RX buffers,
//   - Remaining ms until the next multi-server DNS failover deadline when pending,
//   - 250 ms when the peer switch is enabled (matching SWITCH_REFRESH_NS),
//   - 1000 ms when NAT flows are active (idle timeouts are 30s-300s),
//   - -1 (event-driven indefinite sleep) when completely idle with no active flows or peer switch.
// Zero heap allocations.
stack_next_poll_timeout_ms :: proc(s: ^Stack) -> i32 {
	if rx_ring_count(&s.rx_ring) > 0 {
		return 10
	}
	best_ms: i32 = -1
	if s.peer_switch.enabled {
		best_ms = 250
	}
	if s.dns_pending_count > 0 {
		if dns_ms := dns_next_failover_timeout_ms(s); dns_ms >= 0 {
			if best_ms < 0 || dns_ms < best_ms {
				best_ms = dns_ms
			}
		}
	}
	for i in 0 ..< MAX_UDP_FLOWS {
		if s.udp_flows.active[i] {
			if best_ms < 0 || best_ms > 1000 {
				best_ms = 1000
			}
			break
		}
	}
	if best_ms >= 0 {
		return best_ms
	}
	for i in 0 ..< MAX_TCP_FLOWS {
		if s.tcp_flows.state[i] != .Closed {
			return 1000
		}
	}
	for i in 0 ..< MAX_UDP_PF_PEERS {
		if s.udp_pf_peers.active[i] {
			return 1000
		}
	}
	for i in 0 ..< MAX_ICMP_FLOWS {
		if s.icmp_flows.active[i] {
			return 1000
		}
	}
	return -1
}

// Polls all active host sockets (UDP, ICMP, TCP, port-forward listeners) with a
// single poll() syscall and emits ready inbound frames into rx_ring. Zero heap allocs.
stack_poll :: proc(s: ^Stack, timeout_ms: i32) -> int {
	if s.dns_pending_count > 0 {
		dns_poll_failover_timeouts(s, dns_now_ns(s))
	}
	nfds := stack_fill_poll_fds(s, s.poll_fds[:], true)
	eff_timeout_ms := timeout_ms
	if eff_timeout_ms != 0 && s.dns_pending_count > 0 {
		if dns_ms := dns_next_failover_timeout_ms(s); dns_ms >= 0 {
			if eff_timeout_ms < 0 || dns_ms < eff_timeout_ms {
				eff_timeout_ms = dns_ms
			}
		}
	}
	ready: c.int = 0
	if nfds > 0 {
		ready = posix.poll(&s.poll_fds[0], posix.nfds_t(nfds), c.int(eff_timeout_ms))
	}
	now_ns := monotonic_ns()
	emitted := 0

	if ready > 0 {
		for idx in 0 ..< nfds {
			rev := s.poll_fds[idx].revents
			if rev == {} {
				continue
			}
			meta := s.poll_meta[idx]
			switch meta.kind {
			case .Port_Forward:
				pf_slot := int(meta.slot)
				if .NVAL in rev {
					s.port_forwards.active[pf_slot] = false
					s.port_forwards.listen_fd[pf_slot] = -1
				} else if s.port_forwards.proto[pf_slot] == .UDP {
					emitted += udp_port_forward_poll(s, pf_slot, now_ns)
				} else {
					emitted += port_forward_accept(s, pf_slot, now_ns)
				}
			case .UDP:
				if .NVAL in rev {
					udp_close_slot(s, int(meta.slot))
				} else {
					emitted += udp_poll_ready(s, int(meta.slot), now_ns)
				}
			case .ICMP:
				if .NVAL in rev {
					icmp_close_slot(s, int(meta.slot))
				} else {
					emitted += icmp_poll_ready(s, int(meta.slot), now_ns)
				}
			case .TCP:
				emitted += tcp_poll_event(s, int(meta.slot), rev, now_ns)
			case .Switch:
				emitted += switch_poll_rx(s)
			}
		}
	}

	if s.dns_pending_count > 0 {
		dns_poll_failover_timeouts(s, dns_now_ns(s))
	}
	udp_expire_idle(s, now_ns)
	udp_pf_expire_idle(s, now_ns)
	icmp_expire_idle(s, now_ns)
	tcp_expire_idle(s, now_ns)
	switch_maybe_refresh(&s.peer_switch, now_ns)
	return emitted
}

stack_rx_pending :: proc(s: ^Stack) -> int {
	return rx_ring_count(&s.rx_ring)
}

// Returns a zero-copy slice of the next queued RX frame without removing it.
stack_peek_rx_frame :: proc(s: ^Stack) -> ([]u8, bool) {
	frame, _, _, ok := stack_peek_rx_frame_meta(s)
	return frame, ok
}

// Returns a zero-copy slice of the next queued RX frame plus offload metadata without removing it.
stack_peek_rx_frame_meta :: proc(s: ^Stack) -> (frame: []u8, flags: u8, gso_size: u16, ok: bool) {
	if rx_ring_count(&s.rx_ring) == 0 {
		return nil, 0, 0, false
	}
	idx := s.rx_ring.head & RX_RING_MASK
	length := s.rx_ring.lens[idx]
	flags = s.rx_ring.flags[idx]
	gso_size = s.rx_ring.gso_size[idx]
	gslot := s.rx_ring.gso_slot[idx]
	if gslot >= 0 {
		return s.rx_ring.gso_frames[gslot][:length], flags, gso_size, true
	}
	return s.rx_ring.frames[idx][:length], flags, gso_size, true
}

// Advances the RX ring consumer head after stack_peek_rx_frame().
stack_consume_rx_frame :: proc(s: ^Stack) {
	if rx_ring_count(&s.rx_ring) > 0 {
		idx := s.rx_ring.head & RX_RING_MASK
		if s.rx_ring.gso_slot[idx] >= 0 {
			s.rx_ring.gso_head += 1
		}
		s.rx_ring.head += 1
	}
}

// Copies the next queued RX frame into out and advances the RX ring.
stack_pop_rx_frame :: proc(s: ^Stack, out: []u8) -> (int, bool) {
	frame, ok := stack_peek_rx_frame(s)
	if !ok {
		return 0, false
	}
	n := min(len(frame), len(out))
	copy(out[:n], frame[:n])
	stack_consume_rx_frame(s)
	return n, true
}
