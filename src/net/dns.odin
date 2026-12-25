package net

import "core:c"
import "core:encoding/endian"
import "core:sys/posix"

when ODIN_OS == .Darwin {
	foreign import libsystem_dns "system:System.framework"

	@(private = "file")
	@(default_calling_convention = "c")
	foreign libsystem_dns {
		posix_spawn_file_actions_init    :: proc(file_actions: ^rawptr) -> c.int ---
		posix_spawn_file_actions_destroy :: proc(file_actions: ^rawptr) -> c.int ---
		posix_spawn_file_actions_adddup2 :: proc(file_actions: ^rawptr, fildes: c.int, newfildes: c.int) -> c.int ---
		posix_spawn_file_actions_addclose :: proc(file_actions: ^rawptr, fildes: c.int) -> c.int ---
		posix_spawn_file_actions_addopen :: proc(file_actions: ^rawptr, fildes: c.int, path: cstring, oflag: c.int, mode: posix.mode_t) -> c.int ---
		posix_spawn                      :: proc(
			pid: ^posix.pid_t,
			path: cstring,
			file_actions: ^rawptr,
			attrp: ^rawptr,
			argv: [^]cstring,
			envp: [^]cstring,
		) -> c.int ---
	}

	@(private = "file")
	DARWIN_O_WRONLY :: c.int(1)
}

DNS_HDR_LEN        :: 12
DNS_TYPE_A         :: u16(1)
DNS_TYPE_AAAA      :: u16(28)
DNS_TYPE_ANY       :: u16(255)
DNS_CLASS_IN       :: u16(1)
DNS_CLASS_ANY      :: u16(255)
DNS_LOCAL_TTL      :: u32(60)
DNS_DISCOVERY_TTL_NS :: i64(30 * 1_000_000_000) // Lazy monotonic TTL for scutil --dns refresh
DNS_FAILOVER_TIMEOUT_NS :: i64(1_000 * 1_000_000) // Per-server failover timeout (1.0 s)
DNS_MAX_QUERY_LEN       :: 512

MAX_UPSTREAM_DNS   :: 8
MAX_DNS_CANDIDATES :: MAX_UPSTREAM_DNS + 1
MAX_DNS_ROUTES     :: 16
MAX_DNS_DOMAIN_LEN :: 128
MAX_EXTRA_HOSTS    :: 32

// Injectable hooks for deterministic unit testing of lazy DNS TTL refresh (nil -> production monotonic_ns / detect_upstream_dns_config).
DNS_Clock_Fn    :: #type proc(ctx: rawptr) -> i64
DNS_Discover_Fn :: #type proc(ctx: rawptr) -> DNS_Upstream_Config

DNS_Host_Entry :: struct {
	name:     [MAX_DNS_DOMAIN_LEN]u8,
	name_len: u8,
	ip:       [4]u8,
}

DNS_Domain_Route :: struct {
	domain:     [MAX_DNS_DOMAIN_LEN]u8,
	domain_len: u8,
	dns_ip:     [4]u8,
}

DNS_Upstream_Config :: struct {
	servers:      [MAX_UPSTREAM_DNS][4]u8,
	server_count: int,
	routes:       [MAX_DNS_ROUTES]DNS_Domain_Route,
	route_count:  int,
}

// Per-UDP-flow upstream DNS failover state (stored in a flat #soa table on Stack;
// query_buf pages remain unmapped on macOS until a forwarded DNS query uses that slot).
DNS_Failover :: struct {
	pending:         bool,
	connected:       bool,
	candidate_count: u8,
	candidate_idx:   u8,
	query_len:       u16,
	connected_port:  u16,
	connected_ip:    [4]u8,
	attempt_sent_ns: i64,
	candidates:      [MAX_DNS_CANDIDATES][4]u8,
	candidate_ports: [MAX_DNS_CANDIDATES]u16,
	query_buf:       [DNS_MAX_QUERY_LEN]u8,
}

@(private)
dns_now_ns :: #force_inline proc(s: ^Stack) -> i64 {
	return s.dns_clock_fn(s.dns_hook_ctx) if s.dns_clock_fn != nil else monotonic_ns()
}

@(private)
ascii_lower_byte :: #force_inline proc(ch: u8) -> u8 {
	if ch >= 'A' && ch <= 'Z' {
		return ch + ('a' - 'A')
	}
	return ch
}

@(private)
bytes_equal_fold :: proc(a: []u8, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if ascii_lower_byte(a[i]) != ascii_lower_byte(b[i]) {
			return false
		}
	}
	return true
}

@(private)
bytes_has_prefix :: proc(s: []u8, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	for i in 0 ..< len(prefix) {
		if s[i] != prefix[i] {
			return false
		}
	}
	return true
}

@(private)
bytes_contains_fold :: proc(haystack: []u8, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(haystack) < len(needle) {
		return false
	}
	limit := len(haystack) - len(needle)
	for i in 0 ..= limit {
		match := true
		for j in 0 ..< len(needle) {
			if ascii_lower_byte(haystack[i + j]) != ascii_lower_byte(needle[j]) {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

@(private)
trim_ascii_ws :: proc(s: []u8) -> []u8 {
	start := 0
	for start < len(s) && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n') {
		start += 1
	}
	end := len(s)
	for end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n') {
		end -= 1
	}
	return s[start:end]
}

// Strict IPv4 parser that requires the entire trimmed slice to be a valid IPv4 address.
@(private)
parse_ipv4_strict :: proc(s: []u8) -> (ip: [4]u8, ok: bool) {
	trimmed := trim_ascii_ws(s)
	if len(trimmed) == 0 {
		return {}, false
	}
	octet_idx := 0
	val: u32 = 0
	digits := 0
	for ch in trimmed {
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

// Matches host.docker.internal and host.dokar.internal (case-insensitive, optional trailing dot).
is_local_host_dns_name :: proc(name: string) -> bool {
	s := name
	if len(s) > 0 && s[len(s) - 1] == '.' {
		s = s[:len(s) - 1]
	}
	raw := transmute([]u8)s
	return bytes_equal_fold(raw, "host.docker.internal") || bytes_equal_fold(raw, "host.dokar.internal")
}

// Registers a custom static host-to-IPv4 mapping for authoritative local DNS synthesis.
// Normalizes hostname to lowercase without trailing dot. Updates in-place if already registered.
// Zero heap allocations.
stack_add_extra_host :: proc(s: ^Stack, hostname: string, ip: [4]u8) -> bool {
	h := hostname
	for len(h) > 0 && h[len(h) - 1] == '.' {
		h = h[:len(h) - 1]
	}
	if len(h) == 0 || len(h) > MAX_DNS_DOMAIN_LEN {
		return false
	}
	raw := transmute([]u8)h
	for i in 0 ..< s.extra_host_count {
		nlen := int(s.extra_hosts[i].name_len)
		if nlen == len(raw) && bytes_equal_fold(s.extra_hosts[i].name[:nlen], h) {
			s.extra_hosts[i].ip = ip
			return true
		}
	}
	if s.extra_host_count >= MAX_EXTRA_HOSTS {
		return false
	}
	slot := &s.extra_hosts[s.extra_host_count]
	for k in 0 ..< len(raw) {
		slot.name[k] = ascii_lower_byte(raw[k])
	}
	slot.name_len = u8(len(raw))
	slot.ip = ip
	s.extra_host_count += 1
	return true
}

// Resolves a lowercased QNAME against registered --add-host mappings first,
// then built-in host.docker.internal / host.dokar.internal aliases.
// Zero heap allocations.
@(private)
lookup_local_dns_host :: proc(s: ^Stack, qname: string) -> (ip: [4]u8, matched: bool) {
	h := qname
	if len(h) > 0 && h[len(h) - 1] == '.' {
		h = h[:len(h) - 1]
	}
	for i in 0 ..< s.extra_host_count {
		nlen := int(s.extra_hosts[i].name_len)
		if nlen == len(h) && bytes_equal_fold(s.extra_hosts[i].name[:nlen], h) {
			return s.extra_hosts[i].ip, true
		}
	}
	if !s.block_host_loopback && is_local_host_dns_name(h) {
		return s.gateway_ip, true
	}
	return {}, false
}

// Parses a DNS QNAME starting at offset 12 into a lowercase dot-separated ASCII buffer.
// Zero heap allocations. Rejects compression pointers and malformed label lengths.
@(private)
dns_parse_qname :: proc(payload: []u8, out: []u8) -> (name_len: int, qname_end: int, ok: bool) {
	if len(payload) < DNS_HDR_LEN + 1 {
		return 0, 0, false
	}
	off := DNS_HDR_LEN
	out_len := 0
	for off < len(payload) {
		label_len := int(payload[off])
		off += 1
		if label_len == 0 {
			if out_len == 0 {
				return 0, 0, false
			}
			return out_len, off, true
		}
		if (label_len & 0xC0) != 0 || label_len > 63 {
			return 0, 0, false
		}
		if off + label_len > len(payload) {
			return 0, 0, false
		}
		if out_len > 0 {
			if out_len >= len(out) {
				return 0, 0, false
			}
			out[out_len] = '.'
			out_len += 1
		}
		if out_len + label_len > len(out) {
			return 0, 0, false
		}
		for k in 0 ..< label_len {
			out[out_len] = ascii_lower_byte(payload[off + k])
			out_len += 1
		}
		off += label_len
	}
	return 0, 0, false
}

// Intercepts local DNS queries for custom --add-host entries as well as
// same-network peer container names/short IDs/--network-alias entries, and
// host.docker.internal / host.dokar.internal.
// Returns true if handled locally (A -> mapped IPv4(s); AAAA / others -> clean NODATA).
// Zero heap allocations and zero syscalls on the hot path.
@(private)
handle_local_dns :: proc(s: ^Stack, ip_hdr: IPv4_Header, udp_hdr: UDP_Header, payload: []u8) -> bool {
	if len(payload) < DNS_HDR_LEN {
		return false
	}
	flags, _ := endian.get_u16(payload[2:4], .Big)
	// Must be a standard query (QR == 0, OPCODE == 0).
	if (flags & 0x8000) != 0 || ((flags >> 11) & 0x0F) != 0 {
		return false
	}
	qdcount, _ := endian.get_u16(payload[4:6], .Big)
	if qdcount != 1 {
		return false
	}

	name_buf: [256]u8
	name_len, qname_end, nok := dns_parse_qname(payload, name_buf[:])
	if !nok || qname_end + 4 > len(payload) {
		return false
	}
	qname := string(name_buf[:name_len])

	ans_ips: [16][4]u8
	ans_count := 0
	ans_ttl := DNS_LOCAL_TTL
	is_peer_reply := false

	// Precedence: 1) --add-host static entries, 2) same-network peers/aliases, 3) host.docker.internal.
	h := qname
	if len(h) > 0 && h[len(h) - 1] == '.' {
		h = h[:len(h) - 1]
	}
	for i in 0 ..< s.extra_host_count {
		nlen := int(s.extra_hosts[i].name_len)
		if nlen == len(h) && bytes_equal_fold(s.extra_hosts[i].name[:nlen], h) {
			ans_ips[0] = s.extra_hosts[i].ip
			ans_count = 1
			break
		}
	}
	if ans_count == 0 && s.peer_switch.enabled {
		ans_count = switch_resolve_dns_ipv4(&s.peer_switch, h, ans_ips[:])
		if ans_count > 0 {
			ans_ttl = DNS_PEER_TTL
			is_peer_reply = true
		}
	}
	if ans_count == 0 {
		if !s.block_host_loopback && is_local_host_dns_name(h) {
			ans_ips[0] = s.gateway_ip
			ans_count = 1
		} else {
			return false
		}
	}

	qtype, _ := endian.get_u16(payload[qname_end : qname_end + 2], .Big)
	qclass, _ := endian.get_u16(payload[qname_end + 2 : qname_end + 4], .Big)
	if qclass != DNS_CLASS_IN && qclass != DNS_CLASS_ANY {
		return false
	}

	question_end := qname_end + 4
	resp: [512]u8
	if question_end + 16 > len(resp) {
		return false
	}

	copy(resp[:question_end], payload[:question_end])
	// QR=1 (0x8000), AA=1 (0x0400), RA=1 (0x0080), preserve RD (0x0100), RCODE=0 (NOERROR).
	resp_flags := u16(0x8480) | (flags & 0x0100)
	endian.put_u16(resp[2:4], .Big, resp_flags)
	endian.put_u16(resp[4:6], .Big, 1) // QDCOUNT = 1
	endian.put_u16(resp[8:10], .Big, 0) // NSCOUNT = 0
	endian.put_u16(resp[10:12], .Big, 0) // ARCOUNT = 0

	resp_len := question_end
	if qtype == DNS_TYPE_A || qtype == DNS_TYPE_ANY {
		emitted_ans: u16 = 0
		for k in 0 ..< ans_count {
			if resp_len + 16 > len(resp) {
				break
			}
			ans := resp[resp_len : resp_len + 16]
			ans[0] = 0xC0 // Compression pointer to offset 12 (QNAME)
			ans[1] = 0x0C
			endian.put_u16(ans[2:4], .Big, DNS_TYPE_A)
			endian.put_u16(ans[4:6], .Big, DNS_CLASS_IN)
			endian.put_u32(ans[6:10], .Big, ans_ttl)
			endian.put_u16(ans[10:12], .Big, 4)
			copy(ans[12:16], ans_ips[k][:])
			resp_len += 16
			emitted_ans += 1
		}
		endian.put_u16(resp[6:8], .Big, emitted_ans)
	} else {
		// Clean NODATA (NOERROR, ANCOUNT = 0) for AAAA and other record types.
		endian.put_u16(resp[6:8], .Big, 0)
	}

	s.stats.udp_tx += 1
	slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
	if !slot_ok {
		s.stats.rx_dropped += 1
		return true
	}
	n := build_udp_frame(
		slot_buf,
		s.guest_mac,
		s.gateway_mac,
		ip_hdr.dst_ip,
		ip_hdr.src_ip,
		udp_hdr.dst_port,
		udp_hdr.src_port,
		resp[:resp_len],
		next_ip_id(s),
	)
	if n > 0 {
		rx_ring_commit(&s.rx_ring, u16(n))
		s.stats.rx_frames += 1
		s.stats.udp_rx += 1
		s.stats.dns_local_replies += 1
		if is_peer_reply {
			s.stats.dns_peer_replies += 1
		}
	}
	return true
}

@(private)
dns_append_unique_target :: proc(
	ips: ^[MAX_DNS_CANDIDATES][4]u8,
	ports: ^[MAX_DNS_CANDIDATES]u16,
	count: ^int,
	ip: [4]u8,
	port: u16,
) {
	if ip == {0, 0, 0, 0} || count^ >= MAX_DNS_CANDIDATES {
		return
	}
	for i in 0 ..< count^ {
		if ips[i] == ip && ports[i] == port {
			return
		}
	}
	ips[count^] = ip
	ports[count^] = port
	count^ += 1
}

// Builds the deduplicated ordered upstream IPv4 candidate list for a forwarded DNS query:
// 1) Longest-suffix split-DNS route server (if any), followed by
// 2) Configured explicit --dns servers or lazily discovered host resolvers.
// Explicit --dns overrides bypass host discovery completely. Host discovery is performed
// lazily and refreshed after dns_refresh_ttl_ns (default 30s) using a monotonic clock
// (zero background threads, zero idle CPU, zero heap allocations).
@(private)
dns_select_upstream_candidates :: proc(
	s: ^Stack,
	payload: []u8,
	out_ips: ^[MAX_DNS_CANDIDATES][4]u8,
	out_ports: ^[MAX_DNS_CANDIDATES]u16,
) -> int {
	if !s.upstream_dns_explicit {
		now_ns := dns_now_ns(s)
		ttl_ns := s.dns_refresh_ttl_ns if s.dns_refresh_ttl_ns > 0 else DNS_DISCOVERY_TTL_NS
		if !s.upstream_dns_resolved || (now_ns - s.upstream_dns_last_refresh_ns >= ttl_ns) {
			dns_cfg := s.dns_discover_fn(s.dns_hook_ctx) if s.dns_discover_fn != nil else detect_upstream_dns_config()
			if dns_cfg.server_count > 0 {
				s.upstream_dns_ip = dns_cfg.servers[0]
				s.upstream_dns_ips = dns_cfg.servers
				s.upstream_dns_ports = {}
				s.upstream_dns_count = dns_cfg.server_count
				s.dns_routes = dns_cfg.routes
				s.dns_route_count = dns_cfg.route_count
			} else if !s.upstream_dns_resolved {
				s.upstream_dns_ip = {1, 1, 1, 1}
				s.upstream_dns_ips = {}
				s.upstream_dns_ports = {}
				s.upstream_dns_ips[0] = {1, 1, 1, 1}
				s.upstream_dns_count = 1
				s.dns_route_count = 0
			}
			s.upstream_dns_resolved = true
			s.upstream_dns_last_refresh_ns = now_ns
		}
	}

	count := 0
	def_port := s.upstream_dns_port if s.upstream_dns_port != 0 else 53

	if s.dns_route_count > 0 && len(payload) >= DNS_HDR_LEN + 1 {
		name_buf: [256]u8
		name_len, _, ok := dns_parse_qname(payload, name_buf[:])
		if ok && name_len > 0 {
			qname := name_buf[:name_len]
			best_len := 0
			best_ip: [4]u8
			for i in 0 ..< s.dns_route_count {
				rlen := int(s.dns_routes[i].domain_len)
				if rlen == 0 || rlen > name_len || rlen < best_len {
					continue
				}
				dom := s.dns_routes[i].domain[:rlen]
				if rlen == name_len {
					match := true
					for k in 0 ..< rlen {
						if qname[k] != dom[k] {
							match = false
							break
						}
					}
					if match {
						best_len = rlen
						best_ip = s.dns_routes[i].dns_ip
					}
				} else if qname[name_len - rlen - 1] == '.' {
					offset := name_len - rlen
					match := true
					for k in 0 ..< rlen {
						if qname[offset + k] != dom[k] {
							match = false
							break
						}
					}
					if match {
						best_len = rlen
						best_ip = s.dns_routes[i].dns_ip
					}
				}
			}
			if best_len > 0 {
				dns_append_unique_target(out_ips, out_ports, &count, best_ip, def_port)
			}
		}
	}

	if s.upstream_dns_ip != {} {
		p0 := def_port
		if s.upstream_dns_count > 0 && s.upstream_dns_ips[0] == s.upstream_dns_ip && s.upstream_dns_ports[0] != 0 {
			p0 = s.upstream_dns_ports[0]
		}
		dns_append_unique_target(out_ips, out_ports, &count, s.upstream_dns_ip, p0)
	}
	for i in 0 ..< s.upstream_dns_count {
		pi := s.upstream_dns_ports[i] if s.upstream_dns_ports[i] != 0 else def_port
		dns_append_unique_target(out_ips, out_ports, &count, s.upstream_dns_ips[i], pi)
	}
	if count == 0 {
		dns_append_unique_target(out_ips, out_ports, &count, {1, 1, 1, 1}, def_port)
	}
	return count
}

// Selects the primary upstream IPv4 resolver for a forwarded DNS query.
@(private)
dns_select_upstream_ip :: proc(s: ^Stack, payload: []u8) -> [4]u8 {
	ips: [MAX_DNS_CANDIDATES][4]u8
	ports: [MAX_DNS_CANDIDATES]u16
	n := dns_select_upstream_candidates(s, payload, &ips, &ports)
	if n > 0 {
		return ips[0]
	}
	return s.upstream_dns_ip
}

@(private)
dns_append_unique_ip :: proc(dst: ^[MAX_UPSTREAM_DNS][4]u8, count: ^int, ip: [4]u8) {
	if ip == {0, 0, 0, 0} || count^ >= MAX_UPSTREAM_DNS {
		return
	}
	for i in 0 ..< count^ {
		if dst[i] == ip {
			return
		}
	}
	dst[count^] = ip
	count^ += 1
}

@(private)
dns_append_unique_route :: proc(cfg: ^DNS_Upstream_Config, domain: []u8, ip: [4]u8) {
	if len(domain) == 0 || len(domain) > MAX_DNS_DOMAIN_LEN || ip == {0, 0, 0, 0} {
		return
	}
	if cfg.route_count >= MAX_DNS_ROUTES {
		return
	}
	for i in 0 ..< cfg.route_count {
		if int(cfg.routes[i].domain_len) == len(domain) {
			same := true
			for k in 0 ..< len(domain) {
				if cfg.routes[i].domain[k] != domain[k] {
					same = false
					break
				}
			}
			if same {
				return
			}
		}
	}
	idx := cfg.route_count
	copy(cfg.routes[idx].domain[:len(domain)], domain)
	cfg.routes[idx].domain_len = u8(len(domain))
	cfg.routes[idx].dns_ip = ip
	cfg.route_count += 1
}

// Parses macOS `scutil --dns` output into an ordered, deduplicated set of active IPv4
// upstream resolvers (primary first, then scoped) plus domain-specific split-DNS routes.
// Pure and deterministic with zero heap allocations.
parse_scutil_dns :: proc(data: []u8) -> DNS_Upstream_Config {
	cfg: DNS_Upstream_Config
	primary_ips: [MAX_UPSTREAM_DNS][4]u8
	primary_count := 0
	scoped_ips: [MAX_UPSTREAM_DNS][4]u8
	scoped_count := 0

	in_scoped_section := false
	in_block := false
	blk_domain: [MAX_DNS_DOMAIN_LEN]u8
	blk_domain_len := 0
	blk_ips: [MAX_UPSTREAM_DNS][4]u8
	blk_ip_count := 0
	blk_is_mdns := false
	blk_is_scoped := false
	blk_not_reachable := false

	flush_block := proc(
		cfg: ^DNS_Upstream_Config,
		primary_ips: ^[MAX_UPSTREAM_DNS][4]u8,
		primary_count: ^int,
		scoped_ips: ^[MAX_UPSTREAM_DNS][4]u8,
		scoped_count: ^int,
		in_block: bool,
		blk_domain: []u8,
		blk_ips: [][4]u8,
		blk_is_mdns: bool,
		blk_is_scoped: bool,
		blk_not_reachable: bool,
	) {
		if !in_block || blk_is_mdns || blk_not_reachable || len(blk_ips) == 0 {
			return
		}
		if len(blk_domain) > 0 {
			dns_append_unique_route(cfg, blk_domain, blk_ips[0])
			return
		}
		for ip in blk_ips {
			if blk_is_scoped {
				dns_append_unique_ip(scoped_ips, scoped_count, ip)
			} else {
				dns_append_unique_ip(primary_ips, primary_count, ip)
			}
		}
	}

	i := 0
	for i < len(data) {
		line_start := i
		for i < len(data) && data[i] != '\n' {
			i += 1
		}
		raw_line := data[line_start:i]
		if i < len(data) {
			i += 1
		}
		line := trim_ascii_ws(raw_line)
		if len(line) == 0 {
			continue
		}

		if bytes_has_prefix(line, "DNS configuration") {
			flush_block(
				&cfg, &primary_ips, &primary_count, &scoped_ips, &scoped_count,
				in_block, blk_domain[:blk_domain_len], blk_ips[:blk_ip_count],
				blk_is_mdns, blk_is_scoped, blk_not_reachable,
			)
			in_block = false
			blk_domain_len = 0
			blk_ip_count = 0
			blk_is_mdns = false
			blk_not_reachable = false
			in_scoped_section = bytes_contains_fold(line, "scoped")
			blk_is_scoped = in_scoped_section
			continue
		}

		if bytes_has_prefix(line, "resolver #") {
			flush_block(
				&cfg, &primary_ips, &primary_count, &scoped_ips, &scoped_count,
				in_block, blk_domain[:blk_domain_len], blk_ips[:blk_ip_count],
				blk_is_mdns, blk_is_scoped, blk_not_reachable,
			)
			in_block = true
			blk_domain_len = 0
			blk_ip_count = 0
			blk_is_mdns = false
			blk_is_scoped = in_scoped_section
			blk_not_reachable = false
			continue
		}

		if !in_block {
			continue
		}

		// Split on the first ':' (preserving IPv6 colons in value).
		colon := -1
		for k in 0 ..< len(line) {
			if line[k] == ':' {
				colon = k
				break
			}
		}
		if colon < 0 {
			continue
		}
		key := trim_ascii_ws(line[:colon])
		val := trim_ascii_ws(line[colon + 1:])
		if len(key) == 0 || len(val) == 0 {
			continue
		}

		if bytes_has_prefix(key, "nameserver[") {
			if ip, ok := parse_ipv4_strict(val); ok && ip != {0, 0, 0, 0} {
				dns_append_unique_ip(&blk_ips, &blk_ip_count, ip)
			}
		} else if bytes_equal_fold(key, "domain") {
			// Normalize lowercase and trim leading/trailing dots.
			dstart := 0
			dend := len(val)
			for dstart < dend && val[dstart] == '.' {
				dstart += 1
			}
			for dend > dstart && val[dend - 1] == '.' {
				dend -= 1
			}
			dlen := dend - dstart
			if dlen > 0 && dlen <= MAX_DNS_DOMAIN_LEN {
				for k in 0 ..< dlen {
					blk_domain[k] = ascii_lower_byte(val[dstart + k])
				}
				blk_domain_len = dlen
			}
		} else if bytes_equal_fold(key, "options") {
			if bytes_contains_fold(val, "mdns") {
				blk_is_mdns = true
			}
		} else if bytes_equal_fold(key, "flags") {
			if bytes_contains_fold(val, "scoped") {
				blk_is_scoped = true
			}
		} else if bytes_equal_fold(key, "reach") {
			if bytes_contains_fold(val, "not reachable") || bytes_has_prefix(val, "0x00000000") {
				blk_not_reachable = true
			}
		}
	}

	flush_block(
		&cfg, &primary_ips, &primary_count, &scoped_ips, &scoped_count,
		in_block, blk_domain[:blk_domain_len], blk_ips[:blk_ip_count],
		blk_is_mdns, blk_is_scoped, blk_not_reachable,
	)

	for idx in 0 ..< primary_count {
		dns_append_unique_ip(&cfg.servers, &cfg.server_count, primary_ips[idx])
	}
	for idx in 0 ..< scoped_count {
		dns_append_unique_ip(&cfg.servers, &cfg.server_count, scoped_ips[idx])
	}
	return cfg
}

// Parses IPv4 `nameserver` entries from resolv.conf content into cfg.servers (deduplicated).
// Pure and deterministic with zero heap allocations.
parse_resolv_conf :: proc(data: []u8, cfg: ^DNS_Upstream_Config) {
	prefix := "nameserver"
	i := 0
	for i < len(data) {
		line_start := i
		for i < len(data) && data[i] != '\n' {
			i += 1
		}
		line := data[line_start:i]
		if i < len(data) {
			i += 1
		}
		p := 0
		for p < len(line) && (line[p] == ' ' || line[p] == '\t') {
			p += 1
		}
		if p + len(prefix) >= len(line) {
			continue
		}
		match := true
		for k in 0 ..< len(prefix) {
			if line[p + k] != prefix[k] {
				match = false
				break
			}
		}
		if !match {
			continue
		}
		p += len(prefix)
		if line[p] != ' ' && line[p] != '\t' {
			continue
		}
		for p < len(line) && (line[p] == ' ' || line[p] == '\t') {
			p += 1
		}
		if ip, ok := parse_ipv4_ascii(line[p:]); ok && ip != {0, 0, 0, 0} {
			dns_append_unique_ip(&cfg.servers, &cfg.server_count, ip)
		}
	}
}

when ODIN_OS == .Darwin {
	// Runs `/usr/sbin/scutil --dns` via posix_spawn (avoiding fork() COW duplication
	// of multi-GiB guest RAM) and captures stdout into a caller-supplied stack buffer
	// with a bounded poll timeout and EINTR-safe read/waitpid. Zero heap allocations.
	@(private = "file")
	SCUTIL_TIMEOUT_NS :: i64(2 * 1_000_000_000)

	@(private = "file")
	run_scutil_dns_stack :: proc(out_buf: []u8) -> (n: int, ok: bool) {
		pipe_fds: [2]posix.FD
		if posix.pipe(&pipe_fds) != .OK {
			return 0, false
		}
		actions: rawptr
		if posix_spawn_file_actions_init(&actions) != 0 {
			posix.close(pipe_fds[0])
			posix.close(pipe_fds[1])
			return 0, false
		}
		defer posix_spawn_file_actions_destroy(&actions)

		_ = posix_spawn_file_actions_addclose(&actions, c.int(pipe_fds[0]))
		_ = posix_spawn_file_actions_adddup2(&actions, c.int(pipe_fds[1]), 1)
		_ = posix_spawn_file_actions_addclose(&actions, c.int(pipe_fds[1]))
		_ = posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", DARWIN_O_WRONLY, {})

		argv := [?]cstring{"/usr/sbin/scutil", "--dns", nil}
		envp := [?]cstring{nil}
		pid: posix.pid_t
		rc := posix_spawn(&pid, "/usr/sbin/scutil", &actions, nil, &argv[0], &envp[0])
		posix.close(pipe_fds[1])
		if rc != 0 {
			posix.close(pipe_fds[0])
			return 0, false
		}
		set_nonblocking(pipe_fds[0])

		deadline_ns := monotonic_ns() + SCUTIL_TIMEOUT_NS
		timed_out := false
		total := 0
		for total < len(out_buf) {
			now_ns := monotonic_ns()
			rem_ns := deadline_ns - now_ns
			if rem_ns <= 0 {
				timed_out = true
				break
			}
			rem_ms := c.int((rem_ns + 999_999) / 1_000_000)
			if rem_ms < 1 {
				rem_ms = 1
			}
			pfd := posix.pollfd{fd = pipe_fds[0], events = {.IN}}
			pr := posix.poll(&pfd, 1, rem_ms)
			if pr < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				break
			}
			if pr == 0 {
				timed_out = true
				break
			}
			rem := len(out_buf) - total
			r := posix.read(pipe_fds[0], &out_buf[total], uint(rem))
			if r > 0 {
				total += int(r)
				continue
			}
			if r == 0 {
				break
			}
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN || err == .EWOULDBLOCK {
				continue
			}
			break
		}
		posix.close(pipe_fds[0])

		if timed_out {
			_ = posix.kill(pid, .SIGKILL)
		}

		status: c.int = -1
		wait_deadline := monotonic_ns() + i64(250_000_000)
		reaped := false
		for {
			wp := posix.waitpid(pid, &status, {.NOHANG})
			if wp == pid {
				reaped = true
				break
			}
			if wp < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				break
			}
			if monotonic_ns() >= wait_deadline {
				_ = posix.kill(pid, .SIGKILL)
				// Final blocking reap retrying EINTR after SIGKILL.
				for {
					bwp := posix.waitpid(pid, &status, {})
					if bwp == pid {
						reaped = true
						break
					}
					if bwp < 0 && posix.errno() == .EINTR {
						continue
					}
					break
				}
				break
			}
			_ = posix.poll(nil, 0, 5)
		}
		return total, (!timed_out && reaped && status == 0 && total > 0)
	}
}

// Discovers active host IPv4 DNS resolvers at stack initialization:
// 1. macOS `scutil --dns` (primary, scoped, and split-DNS resolvers for VPN/Tailscale/Wi-Fi),
// 2. `/etc/resolv.conf` fallback,
// 3. Public fallback (`1.1.1.1`, `8.8.8.8`).
detect_upstream_dns_config :: proc() -> DNS_Upstream_Config {
	cfg: DNS_Upstream_Config

	when ODIN_OS == .Darwin {
		buf: [32 * 1024]u8
		if n, ok := run_scutil_dns_stack(buf[:]); ok {
			cfg = parse_scutil_dns(buf[:n])
		}
	}

	if cfg.server_count == 0 {
		fd := posix.open("/etc/resolv.conf", {})
		if fd >= 0 {
			defer posix.close(fd)
			buf: [4096]u8
			n: int
			for {
				n = int(posix.read(fd, &buf[0], len(buf)))
				if n < 0 && posix.errno() == .EINTR {
					continue
				}
				break
			}
			if n > 0 {
				parse_resolv_conf(buf[:n], &cfg)
			}
		}
	}

	if cfg.server_count == 0 {
		dns_append_unique_ip(&cfg.servers, &cfg.server_count, {1, 1, 1, 1})
		dns_append_unique_ip(&cfg.servers, &cfg.server_count, {8, 8, 8, 8})
	}
	return cfg
}

@(private)
detect_upstream_dns :: proc() -> [4]u8 {
	cfg := detect_upstream_dns_config()
	return cfg.servers[0]
}
