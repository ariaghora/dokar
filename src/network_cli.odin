package dokar

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "net"

BUILTIN_BRIDGE_NETWORK_ID :: "000000000001"
BUILTIN_NONE_NETWORK_ID   :: "000000000002"
BUILTIN_BRIDGE_SUBNET     :: "10.0.2.0/24"
BUILTIN_BRIDGE_GATEWAY    :: "10.0.2.2"
BUILTIN_BRIDGE_DNS        :: "10.0.2.3"
MAX_NETWORK_ALIASES       :: net.MAX_PEER_ALIASES

Network_Label :: struct {
	key:   string,
	value: string,
}

Network_Record :: struct {
	id:           string,
	name:         string,
	driver:       string,
	subnet:       string,
	gateway:      string,
	dns_ip:       string,
	created_unix: i64,
	created_at:   string,
	builtin:      bool,
	labels:       []Network_Label,
}

Network_Endpoint :: struct {
	network_id:   string,
	network_name: string,
	peers_dir:    string,
	guest_ip:     [4]u8,
	gateway_ip:   [4]u8,
	dns_ip:       [4]u8,
	netmask:      [4]u8,
	prefix_len:   u8,
	guest_mac:    [6]u8,
	gateway_mac:  [6]u8,
	is_named:     bool,
}

Network_Rm_Outcome :: struct {
	target:  string,
	name:    string,
	removed: bool,
	err_msg: string,
}

Network_Prune_Result :: struct {
	deleted: []string,
}

Network_Create_CLI_Options :: struct {
	name:      string,
	driver:    string,
	subnet:    string,
	gateway:   string,
	labels:    [dynamic]Network_Label,
	show_help: bool,
	err_msg:   string,
}

Network_Ls_CLI_Options :: struct {
	quiet:     bool,
	show_help: bool,
	err_msg:   string,
}

Network_Inspect_CLI_Options :: struct {
	names:     [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Network_Rm_CLI_Options :: struct {
	names:     [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Network_Prune_CLI_Options :: struct {
	force:     bool,
	show_help: bool,
	err_msg:   string,
}

destroy_network_record :: proc(rec: ^Network_Record, allocator := context.allocator) {
	delete(rec.id, allocator)
	delete(rec.name, allocator)
	delete(rec.driver, allocator)
	delete(rec.subnet, allocator)
	delete(rec.gateway, allocator)
	delete(rec.dns_ip, allocator)
	delete(rec.created_at, allocator)
	for l in rec.labels {
		delete(l.key, allocator)
		delete(l.value, allocator)
	}
	delete(rec.labels, allocator)
	rec^ = {}
}

destroy_network_records :: proc(recs: []Network_Record, allocator := context.allocator) {
	for &r in recs {
		destroy_network_record(&r, allocator)
	}
	delete(recs, allocator)
}

destroy_network_endpoint :: proc(ep: ^Network_Endpoint, allocator := context.allocator) {
	delete(ep.network_id, allocator)
	delete(ep.network_name, allocator)
	delete(ep.peers_dir, allocator)
	ep^ = {}
}

destroy_network_rm_outcomes :: proc(outcomes: []Network_Rm_Outcome, allocator := context.allocator) {
	for o in outcomes {
		delete(o.name, allocator)
		delete(o.err_msg, allocator)
	}
	delete(outcomes, allocator)
}

destroy_network_prune_result :: proc(res: ^Network_Prune_Result, allocator := context.allocator) {
	for d in res.deleted {
		delete(d, allocator)
	}
	delete(res.deleted, allocator)
	res^ = {}
}

destroy_network_create_cli_options :: proc(opts: ^Network_Create_CLI_Options) {
	delete(opts.labels)
	opts.labels = nil
}

destroy_network_inspect_cli_options :: proc(opts: ^Network_Inspect_CLI_Options) {
	delete(opts.names)
	opts.names = nil
}

destroy_network_rm_cli_options :: proc(opts: ^Network_Rm_CLI_Options) {
	delete(opts.names)
	opts.names = nil
}

// =============================================================================
// Naming, IPv4, CIDR & MAC Utilities
// =============================================================================

is_builtin_network_name :: proc(name: string) -> bool {
	return name == "bridge" || name == "none"
}

is_default_bridge_mode :: proc(mode: string) -> bool {
	return len(mode) == 0 || mode == "bridge" || mode == "default" || mode == "user"
}

is_reserved_network_create_name :: proc(name: string) -> bool {
	return name == "bridge" || name == "none" || name == "host" || name == "default" || name == "user"
}

// Validates Docker-compatible network name: [a-zA-Z0-9][a-zA-Z0-9_.-]* (1..63 bytes).
is_valid_network_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 63 {
		return false
	}
	first := name[0]
	is_first_alnum := (first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') || (first >= '0' && first <= '9')
	if !is_first_alnum {
		return false
	}
	for i := 1; i < len(name); i += 1 {
		ch := name[i]
		ok := (ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '_' ||
			ch == '.' ||
			ch == '-'
		if !ok {
			return false
		}
	}
	return true
}

// Validates --network-alias DNS name: [a-zA-Z0-9][a-zA-Z0-9_.-]* (1..63 bytes).
is_valid_network_alias :: proc(alias: string) -> bool {
	if !is_valid_network_name(alias) {
		return false
	}
	if alias[len(alias) - 1] == '.' || alias[len(alias) - 1] == '-' {
		return false
	}
	return true
}

ipv4_to_u32 :: #force_inline proc(ip: [4]u8) -> u32 {
	return (u32(ip[0]) << 24) | (u32(ip[1]) << 16) | (u32(ip[2]) << 8) | u32(ip[3])
}

u32_to_ipv4 :: #force_inline proc(v: u32) -> [4]u8 {
	return {u8((v >> 24) & 0xFF), u8((v >> 16) & 0xFF), u8((v >> 8) & 0xFF), u8(v & 0xFF)}
}

format_ipv4 :: proc(ip: [4]u8, allocator := context.allocator) -> string {
	return fmt.aprintf("%d.%d.%d.%d", ip[0], ip[1], ip[2], ip[3], allocator = allocator)
}

format_mac :: proc(mac: [6]u8, allocator := context.allocator) -> string {
	return fmt.aprintf(
		"%02x:%02x:%02x:%02x:%02x:%02x",
		mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
		allocator = allocator,
	)
}

parse_ipv4_str :: proc(s: string) -> (ip: [4]u8, ok: bool) {
	if len(s) == 0 {
		return {}, false
	}
	octet_idx := 0
	val: u32 = 0
	digits := 0
	for i in 0 ..< len(s) {
		ch := s[i]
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

// Parses IPv4 CIDR notation <a.b.c.d>/<prefix> with prefix in 8..30.
parse_cidr :: proc(cidr: string) -> (network: u32, mask: u32, prefix_len: u8, ok: bool) {
	slash := strings.index_byte(cidr, '/')
	if slash <= 0 || slash + 1 >= len(cidr) {
		return 0, 0, 0, false
	}
	ip, iok := parse_ipv4_str(cidr[:slash])
	if !iok {
		return 0, 0, 0, false
	}
	pstr := cidr[slash + 1:]
	pval: u32 = 0
	for i in 0 ..< len(pstr) {
		ch := pstr[i]
		if ch < '0' || ch > '9' {
			return 0, 0, 0, false
		}
		pval = pval * 10 + u32(ch - '0')
		if pval > 32 {
			return 0, 0, 0, false
		}
	}
	if pval < 8 || pval > 30 {
		return 0, 0, 0, false
	}
	m := ~u32(0) << (32 - pval)
	return ipv4_to_u32(ip) & m, m, u8(pval), true
}

cidr_overlaps :: proc(net_a, mask_a, net_b, mask_b: u32) -> bool {
	return (net_a & mask_b) == (net_b & mask_b) || (net_b & mask_a) == (net_a & mask_a)
}

// Docker-compatible deterministic locally-administered unicast MAC from IPv4: 02:42:<ip>.
mac_for_container_ipv4 :: proc(ip: [4]u8) -> [6]u8 {
	return {0x02, 0x42, ip[0], ip[1], ip[2], ip[3]}
}

// Deterministic gateway MAC for a network gateway IP: 52:55:<gw_ip>.
mac_for_gateway_ipv4 :: proc(ip: [4]u8) -> [6]u8 {
	return {0x52, 0x55, ip[0], ip[1], ip[2], ip[3]}
}

@(private)
fnv1a_32 :: proc(s: string) -> u32 {
	h: u32 = 2166136261
	for i in 0 ..< len(s) {
		h ~= u32(s[i])
		h *= 16777619
	}
	return h
}

// Allocates a deterministic non-colliding host IPv4 on subnet_cidr for container_id.
// Prefers preferred_ip_str if valid, in-subnet, and unused (preserving IP across start/restart).
allocate_ip_on_subnet :: proc(
	subnet_cidr: string,
	gateway_str: string,
	dns_str: string,
	container_id: string,
	preferred_ip_str: string,
	used_ips: [][4]u8,
) -> (
	guest_ip: [4]u8,
	gateway_ip: [4]u8,
	dns_ip: [4]u8,
	netmask: [4]u8,
	prefix_len: u8,
	ok: bool,
) {
	net_u32, mask_u32, plen, cok := parse_cidr(subnet_cidr)
	if !cok {
		return {}, {}, {}, {}, 0, false
	}
	bcast_u32 := net_u32 | ~mask_u32
	if bcast_u32 <= net_u32 + 2 {
		return {}, {}, {}, {}, 0, false
	}

	gw_ip, gw_ok := parse_ipv4_str(gateway_str)
	if !gw_ok {
		gw_ip = u32_to_ipv4(net_u32 + 1)
	}
	gw_u32 := ipv4_to_u32(gw_ip)

	d_ip, d_ok := parse_ipv4_str(dns_str)
	if !d_ok {
		d_ip = gw_ip
	}
	dns_u32 := ipv4_to_u32(d_ip)
	nm := u32_to_ipv4(mask_u32)

	is_used :: proc(cand: [4]u8, used: [][4]u8) -> bool {
		for u in used {
			if u == cand {
				return true
			}
		}
		return false
	}

	// 1. Honor preferred IP if valid, inside usable host range, not gateway/dns, and free.
	if len(preferred_ip_str) > 0 {
		if pref, pok := parse_ipv4_str(preferred_ip_str); pok {
			pu := ipv4_to_u32(pref)
			if pu > net_u32 && pu < bcast_u32 && pu != gw_u32 && pu != dns_u32 && !is_used(pref, used_ips) {
				return pref, gw_ip, d_ip, nm, plen, true
			}
		}
	}

	// 2. Deterministic FNV-1a offset + linear probe over usable host addresses.
	usable := bcast_u32 - net_u32 - 1 // hosts are net_u32 + 1 .. bcast_u32 - 1
	start := fnv1a_32(container_id) % usable
	for step: u32 = 0; step < usable; step += 1 {
		off := (start + step) % usable
		cand_u32 := net_u32 + 1 + off
		if cand_u32 == gw_u32 || cand_u32 == dns_u32 {
			continue
		}
		cand := u32_to_ipv4(cand_u32)
		if !is_used(cand, used_ips) {
			return cand, gw_ip, d_ip, nm, plen, true
		}
	}
	return {}, {}, {}, {}, 0, false
}

// =============================================================================
// Network Store under $DOKAR_HOME/networks/
// =============================================================================

// Returns <data_dir>/networks without creating any directories.
resolve_networks_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	return join_dir_file(data_dir, "networks", allocator)
}

network_dir_path :: proc(networks_dir, name: string, allocator := context.allocator) -> string {
	return join_dir_file(networks_dir, name, allocator)
}

network_meta_path :: proc(networks_dir, name: string, allocator := context.allocator) -> string {
	ndir := network_dir_path(networks_dir, name, allocator)
	defer delete(ndir, allocator)
	return join_dir_file(ndir, "meta.json", allocator)
}

network_peers_dir :: proc(networks_dir, name: string, allocator := context.allocator) -> string {
	ndir := network_dir_path(networks_dir, name, allocator)
	defer delete(ndir, allocator)
	return join_dir_file(ndir, "peers", allocator)
}

make_builtin_bridge_network :: proc(allocator := context.allocator) -> Network_Record {
	return Network_Record{
		id         = strings.clone(BUILTIN_BRIDGE_NETWORK_ID, allocator),
		name       = strings.clone("bridge", allocator),
		driver     = strings.clone("bridge", allocator),
		subnet     = strings.clone(BUILTIN_BRIDGE_SUBNET, allocator),
		gateway    = strings.clone(BUILTIN_BRIDGE_GATEWAY, allocator),
		dns_ip     = strings.clone(BUILTIN_BRIDGE_DNS, allocator),
		created_at = strings.clone("0001-01-01T00:00:00Z", allocator),
		builtin    = true,
	}
}

make_builtin_none_network :: proc(allocator := context.allocator) -> Network_Record {
	return Network_Record{
		id         = strings.clone(BUILTIN_NONE_NETWORK_ID, allocator),
		name       = strings.clone("none", allocator),
		driver     = strings.clone("null", allocator),
		created_at = strings.clone("0001-01-01T00:00:00Z", allocator),
		builtin    = true,
	}
}

container_belongs_to_network :: proc(rec: Container_Record, net_name: string) -> bool {
	if net_name == "bridge" {
		return is_default_bridge_mode(rec.network_mode)
	}
	if net_name == "none" {
		return rec.network_mode == "none"
	}
	return rec.network_mode == net_name
}

@(private)
load_user_network_record :: proc(networks_dir, name: string, allocator := context.allocator) -> (rec: Network_Record, ok: bool) {
	if len(networks_dir) == 0 || !is_valid_network_name(name) || is_builtin_network_name(name) {
		return {}, false
	}
	mpath := network_meta_path(networks_dir, name, allocator)
	defer delete(mpath, allocator)
	if !os.is_file(mpath) {
		return {}, false
	}
	data, rerr := os.read_entire_file(mpath, allocator)
	if rerr != nil {
		return {}, false
	}
	defer delete(data, allocator)

	val, jerr := json.parse(data, allocator = allocator)
	if jerr != .None {
		return {}, false
	}
	defer json.destroy_value(val, allocator)

	obj, is_obj := val.(json.Object)
	if !is_obj {
		return {}, false
	}

	id := json_obj_string(obj, "id", allocator)
	rname := json_obj_string(obj, "name", allocator)
	driver := json_obj_string(obj, "driver", allocator)
	subnet := json_obj_string(obj, "subnet", allocator)
	gateway := json_obj_string(obj, "gateway", allocator)
	dns_ip := json_obj_string(obj, "dns_ip", allocator)
	created_unix := json_obj_i64(obj, "created_unix")
	created_at := json_obj_string(obj, "created_at", allocator)

	if len(rname) == 0 {
		delete(rname, allocator)
		rname = strings.clone(name, allocator)
	}
	if len(driver) == 0 {
		delete(driver, allocator)
		driver = strings.clone("bridge", allocator)
	}
	if len(dns_ip) == 0 && len(gateway) > 0 {
		delete(dns_ip, allocator)
		dns_ip = strings.clone(gateway, allocator)
	}
	if len(created_at) == 0 {
		delete(created_at, allocator)
		created_at = format_unix_rfc3339(created_unix, allocator) if created_unix > 0 else strings.clone("0001-01-01T00:00:00Z", allocator)
	}
	if len(id) == 0 || len(subnet) == 0 {
		delete(id, allocator)
		delete(rname, allocator)
		delete(driver, allocator)
		delete(subnet, allocator)
		delete(gateway, allocator)
		delete(dns_ip, allocator)
		delete(created_at, allocator)
		return {}, false
	}

	labels_dyn: [dynamic]Network_Label
	if lval, has_l := obj["labels"]; has_l {
		if lobj, is_lobj := lval.(json.Object); is_lobj && len(lobj) > 0 {
			labels_dyn = make([dynamic]Network_Label, 0, len(lobj), allocator)
			for k, v in lobj {
				if vs, is_vs := v.(json.String); is_vs {
					append(&labels_dyn, Network_Label{
						key   = strings.clone(k, allocator),
						value = strings.clone(vs, allocator),
					})
				}
			}
			slice.sort_by(labels_dyn[:], proc(a, b: Network_Label) -> bool {
				return a.key < b.key
			})
		}
	}

	return Network_Record{
		id           = id,
		name         = rname,
		driver       = driver,
		subnet       = subnet,
		gateway      = gateway,
		dns_ip       = dns_ip,
		created_unix = created_unix,
		created_at   = created_at,
		builtin      = false,
		labels       = labels_dyn[:],
	}, true
}

// Lists built-in networks (bridge, none) followed by user-created networks sorted by name.
// Never creates networks_dir if missing.
list_networks_in_dir :: proc(networks_dir: string, allocator := context.allocator) -> []Network_Record {
	out := make([dynamic]Network_Record, 0, 8, allocator)
	append(&out, make_builtin_bridge_network(allocator))
	append(&out, make_builtin_none_network(allocator))

	if len(networks_dir) == 0 || !os.is_dir(networks_dir) {
		return out[:]
	}

	entries, derr := os.read_all_directory_by_path(networks_dir, allocator)
	if derr != nil {
		return out[:]
	}
	defer os.file_info_slice_delete(entries, allocator)

	user_nets := make([dynamic]Network_Record, 0, len(entries), allocator)
	defer delete(user_nets)

	for fi in entries {
		if fi.type != .Directory || strings.has_prefix(fi.name, ".") {
			continue
		}
		if rec, ok := load_user_network_record(networks_dir, fi.name, allocator); ok {
			append(&user_nets, rec)
		}
	}

	slice.sort_by(user_nets[:], proc(a, b: Network_Record) -> bool {
		return a.name < b.name
	})
	for r in user_nets {
		append(&out, r)
	}
	return out[:]
}

resolve_network_in_dir :: proc(
	networks_dir: string,
	query: string,
	allocator := context.allocator,
) -> (rec: Network_Record, status: Container_Lookup_Status) {
	if len(query) == 0 {
		return {}, .Not_Found
	}
	nets := list_networks_in_dir(networks_dir, allocator)
	defer destroy_network_records(nets, allocator)

	// 1. Exact name match (highest priority).
	for &n in nets {
		if n.name == query {
			res := n
			n = {}
			return res, .Found
		}
	}
	// 2. Exact ID match.
	for &n in nets {
		if n.id == query {
			res := n
			n = {}
			return res, .Found
		}
	}
	// 3. Unique ID prefix match (>= 3 chars).
	if len(query) >= 3 {
		matched_idx := -1
		for n, i in nets {
			if strings.has_prefix(n.id, query) {
				if matched_idx >= 0 {
					return {}, .Ambiguous
				}
				matched_idx = i
			}
		}
		if matched_idx >= 0 {
			res := nets[matched_idx]
			nets[matched_idx] = {}
			return res, .Found
		}
	}
	return {}, .Not_Found
}

@(private)
subnet_overlaps_any :: proc(cand_net, cand_mask: u32, existing: []Network_Record) -> (conflict_name: string, overlaps: bool) {
	for n in existing {
		if len(n.subnet) == 0 {
			continue
		}
		en, em, _, ok := parse_cidr(n.subnet)
		if ok && cidr_overlaps(cand_net, cand_mask, en, em) {
			return n.name, true
		}
	}
	return "", false
}

allocate_next_subnet :: proc(
	existing: []Network_Record,
	allocator := context.allocator,
) -> (subnet_str: string, gateway_str: string, ok: bool) {
	// Pool 1: 172.20.0.0/24 .. 172.31.255.0/24 (Docker-friendly RFC 1918 block)
	mask24: u32 = 0xFFFF_FF00
	for b2: u32 = 20; b2 <= 31; b2 += 1 {
		for b3: u32 = 0; b3 <= 255; b3 += 1 {
			cand_net := (u32(172) << 24) | (b2 << 16) | (b3 << 8)
			if _, ov := subnet_overlaps_any(cand_net, mask24, existing); !ov {
				return fmt.aprintf("172.%d.%d.0/24", b2, b3, allocator = allocator),
					fmt.aprintf("172.%d.%d.1", b2, b3, allocator = allocator),
					true
			}
		}
	}
	// Pool 2: 192.168.100.0/24 .. 192.168.254.0/24
	for b3: u32 = 100; b3 <= 254; b3 += 1 {
		cand_net := (u32(192) << 24) | (u32(168) << 16) | (b3 << 8)
		if _, ov := subnet_overlaps_any(cand_net, mask24, existing); !ov {
			return fmt.aprintf("192.168.%d.0/24", b3, allocator = allocator),
				fmt.aprintf("192.168.%d.1", b3, allocator = allocator),
				true
		}
	}
	return "", "", false
}

create_network_in_dir :: proc(
	networks_dir: string,
	name: string,
	driver_opt: string,
	subnet_opt: string,
	gateway_opt: string,
	labels: []Network_Label = nil,
	allocator := context.allocator,
) -> (rec: Network_Record, err_msg: string, ok: bool) {
	if !is_valid_network_name(name) {
		return {}, fmt.aprintf(
			"invalid network name '%s': must match [a-zA-Z0-9][a-zA-Z0-9_.-]* (1..63 chars)",
			name,
			allocator = allocator,
		), false
	}
	if is_reserved_network_create_name(name) {
		return {}, fmt.aprintf("network name '%s' is reserved", name, allocator = allocator), false
	}
	if len(networks_dir) == 0 {
		return {}, strings.clone("networks directory path cannot be empty", allocator), false
	}
	driver := driver_opt if len(driver_opt) > 0 else "bridge"
	if driver != "bridge" {
		return {}, fmt.aprintf("unsupported network driver '%s' (supported: bridge)", driver, allocator = allocator), false
	}
	if len(gateway_opt) > 0 && len(subnet_opt) == 0 {
		return {}, strings.clone("--gateway requires --subnet", allocator), false
	}

	existing := list_networks_in_dir(networks_dir, allocator)
	defer destroy_network_records(existing, allocator)

	for n in existing {
		if n.name == name {
			return {}, fmt.aprintf("network with name '%s' already exists", name, allocator = allocator), false
		}
	}

	subnet_str := ""
	gateway_str := ""
	defer {
		if !ok {
			delete(subnet_str, allocator)
			delete(gateway_str, allocator)
		}
	}

	if len(subnet_opt) > 0 {
		net_u32, mask_u32, plen, cok := parse_cidr(subnet_opt)
		if !cok {
			return {}, fmt.aprintf("invalid --subnet '%s' (expected IPv4 CIDR with prefix /8../30, e.g. 172.20.0.0/24)", subnet_opt, allocator = allocator), false
		}
		if conflict, ov := subnet_overlaps_any(net_u32, mask_u32, existing); ov {
			return {}, fmt.aprintf("subnet '%s' overlaps with existing network '%s'", subnet_opt, conflict, allocator = allocator), false
		}
		bcast_u32 := net_u32 | ~mask_u32
		net_ip := u32_to_ipv4(net_u32)
		subnet_str = fmt.aprintf("%d.%d.%d.%d/%d", net_ip[0], net_ip[1], net_ip[2], net_ip[3], plen, allocator = allocator)

		if len(gateway_opt) > 0 {
			gw_ip, gok := parse_ipv4_str(gateway_opt)
			if !gok {
				return {}, fmt.aprintf("invalid --gateway IPv4 address '%s'", gateway_opt, allocator = allocator), false
			}
			gw_u32 := ipv4_to_u32(gw_ip)
			if (gw_u32 & mask_u32) != net_u32 || gw_u32 == net_u32 || gw_u32 == bcast_u32 {
				return {}, fmt.aprintf("gateway '%s' is not a valid host address in subnet '%s'", gateway_opt, subnet_str, allocator = allocator), false
			}
			gateway_str = format_ipv4(gw_ip, allocator)
		} else {
			gw_ip := u32_to_ipv4(net_u32 + 1)
			gateway_str = format_ipv4(gw_ip, allocator)
		}
	} else {
		sub, gw, aok := allocate_next_subnet(existing, allocator)
		if !aok {
			return {}, strings.clone("no non-overlapping private subnet available", allocator), false
		}
		subnet_str = sub
		gateway_str = gw
	}

	id := ""
	for _ in 0 ..< 8 {
		cand := generate_container_id(allocator)
		dup := false
		for n in existing {
			if n.id == cand {
				dup = true
				break
			}
		}
		if !dup {
			id = cand
			break
		}
		delete(cand, allocator)
	}
	if len(id) == 0 {
		return {}, strings.clone("failed to allocate unique network ID", allocator), false
	}

	pdir := network_peers_dir(networks_dir, name, allocator)
	defer delete(pdir, allocator)
	if mk_err := os.make_directory_all(pdir); mk_err != nil && !os.is_dir(pdir) {
		delete(id, allocator)
		return {}, fmt.aprintf("failed to create network directory '%s': %v", pdir, mk_err, allocator = allocator), false
	}
	if pdir_cstr, cerr := strings.clone_to_cstring(pdir, allocator); cerr == nil {
		_ = posix.chmod(pdir_cstr, {.IRUSR, .IWUSR, .IXUSR})
		delete(pdir_cstr, allocator)
	}

	now_unix := time.now()._nsec / 1_000_000_000
	created_at := format_unix_rfc3339(now_unix, allocator)

	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "{\n  \"id\": ")
	write_json_escaped_string(&sb, id)
	strings.write_string(&sb, ",\n  \"name\": ")
	write_json_escaped_string(&sb, name)
	strings.write_string(&sb, ",\n  \"driver\": ")
	write_json_escaped_string(&sb, driver)
	strings.write_string(&sb, ",\n  \"subnet\": ")
	write_json_escaped_string(&sb, subnet_str)
	strings.write_string(&sb, ",\n  \"gateway\": ")
	write_json_escaped_string(&sb, gateway_str)
	strings.write_string(&sb, ",\n  \"dns_ip\": ")
	write_json_escaped_string(&sb, gateway_str)
	fmt.sbprintf(&sb, ",\n  \"created_unix\": %d,\n  \"created_at\": ", now_unix)
	write_json_escaped_string(&sb, created_at)
	if len(labels) > 0 {
		strings.write_string(&sb, ",\n  \"labels\": {\n")
		for l, idx in labels {
			if idx > 0 {
				strings.write_string(&sb, ",\n")
			}
			strings.write_string(&sb, "    ")
			write_json_escaped_string(&sb, l.key)
			strings.write_string(&sb, ": ")
			write_json_escaped_string(&sb, l.value)
		}
		strings.write_string(&sb, "\n  }")
	}
	strings.write_string(&sb, "\n}\n")

	ndir := network_dir_path(networks_dir, name, allocator)
	defer delete(ndir, allocator)
	mpath := network_meta_path(networks_dir, name, allocator)
	defer delete(mpath, allocator)
	tmp_name := fmt.aprintf(".tmp-meta-%d.json", posix.getpid(), allocator = allocator)
	defer delete(tmp_name, allocator)
	tmp_path := join_dir_file(ndir, tmp_name, allocator)
	defer delete(tmp_path, allocator)

	if werr := os.write_entire_file(tmp_path, transmute([]u8)strings.to_string(sb)); werr != nil {
		_ = os.remove(tmp_path)
		delete(id, allocator)
		delete(created_at, allocator)
		return {}, fmt.aprintf("failed to write network metadata '%s': %v", mpath, werr, allocator = allocator), false
	}
	if rerr := os.rename(tmp_path, mpath); rerr != nil {
		_ = os.remove(tmp_path)
		delete(id, allocator)
		delete(created_at, allocator)
		return {}, fmt.aprintf("failed to persist network metadata '%s': %v", mpath, rerr, allocator = allocator), false
	}

	cloned_labels: []Network_Label
	if len(labels) > 0 {
		ld := make([]Network_Label, len(labels), allocator)
		for l, idx in labels {
			ld[idx] = Network_Label{
				key   = strings.clone(l.key, allocator),
				value = strings.clone(l.value, allocator),
			}
		}
		cloned_labels = ld
	}

	return Network_Record{
		id           = id,
		name         = strings.clone(name, allocator),
		driver       = strings.clone(driver, allocator),
		subnet       = subnet_str,
		gateway      = gateway_str,
		dns_ip       = strings.clone(gateway_str, allocator),
		created_unix = now_unix,
		created_at   = created_at,
		builtin      = false,
		labels       = cloned_labels,
	}, "", true
}

@(private = "file")
read_peer_file_safe :: proc(path: string, allocator := context.allocator) -> (data: []u8, ok: bool) {
	cpath, cerr := strings.clone_to_cstring(path, allocator)
	if cerr != nil {
		return nil, false
	}
	defer delete(cpath, allocator)

	fd := posix.open(cpath, {.CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return nil, false
	}
	defer posix.close(fd)

	fst: posix.stat_t
	if posix.fstat(fd, &fst) != .OK || !posix.S_ISREG(fst.st_mode) || fst.st_uid != posix.getuid() {
		return nil, false
	}
	buf: [2048]u8
	total := 0
	for total < len(buf) {
		rn := posix.read(fd, &buf[total], uint(len(buf) - total))
		if rn > 0 {
			total += int(rn)
			continue
		}
		if rn < 0 && posix.errno() == .EINTR {
			continue
		}
		break
	}
	if total <= 0 {
		return nil, false
	}
	out := make([]u8, total, allocator)
	copy(out, buf[:total])
	return out, true
}

// Collects currently live peer IPv4 addresses from <peers_dir>/*.peer (pruning dead PIDs).
collect_live_peer_ips :: proc(
	peers_dir: string,
	exclude_id := "",
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> [][4]u8 {
	if len(peers_dir) == 0 || !os.is_dir(peers_dir) {
		return nil
	}
	entries, derr := os.read_all_directory_by_path(peers_dir, allocator)
	if derr != nil {
		return nil
	}
	defer os.file_info_slice_delete(entries, allocator)

	ips := make([dynamic][4]u8, 0, len(entries), allocator)
	for fi in entries {
		if fi.type == .Directory || strings.has_prefix(fi.name, ".tmp-") || !strings.has_suffix(fi.name, ".peer") {
			continue
		}
		fpath := join_dir_file(peers_dir, fi.name, allocator)
		data, rok := read_peer_file_safe(fpath, allocator)
		if !rok {
			delete(fpath, allocator)
			continue
		}
		pid: i32 = 0
		peer_id := ""
		sock_path := ""
		peer_ip: [4]u8
		has_ip := false

		lines := strings.split_lines(string(data), allocator)
		for line in lines {
			tr := strings.trim_space(line)
			if strings.has_prefix(tr, "id=") {
				peer_id = tr[3:]
			} else if strings.has_prefix(tr, "pid=") {
				acc: i64 = 0
				valid := len(tr) > 4
				for ch in tr[4:] {
					if ch < '0' || ch > '9' {
						valid = false
						break
					}
					acc = acc * 10 + i64(ch - '0')
				}
				if valid && acc <= 0x7FFF_FFFF {
					pid = i32(acc)
				}
			} else if strings.has_prefix(tr, "ip=") {
				if ip, ok := parse_ipv4_str(tr[3:]); ok {
					peer_ip = ip
					has_ip = true
				}
			} else if strings.has_prefix(tr, "sock=") {
				sock_path = tr[5:]
			}
		}

		is_alive := true
		if pid > 0 {
			is_alive = alive_fn(pid) if alive_fn != nil else is_pid_alive(pid)
		}
		if !is_alive {
			_ = os.remove(fpath)
			if len(sock_path) > 0 && net.switch_is_valid_sock_path(transmute([]u8)sock_path, transmute([]u8)peers_dir) {
				_ = os.remove(sock_path)
			}
		} else if has_ip && (len(exclude_id) == 0 || peer_id != exclude_id) {
			append(&ips, peer_ip)
		}
		delete(lines, allocator)
		delete(data, allocator)
		delete(fpath, allocator)
	}
	return ips[:]
}

// Resolves a container's --network target into a concrete Network_Endpoint with deterministic
// non-colliding IPv4/MAC allocation on named networks.
prepare_container_network_endpoint :: proc(
	networks_dir: string,
	network_target: string,
	container_id: string,
	preferred_ip_str: string,
	extra_used_ips: [][4]u8 = nil,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
	containers_dir := "",
) -> (ep: Network_Endpoint, err_msg: string, ok: bool) {
	if network_target == "none" {
		return Network_Endpoint{
			network_id   = strings.clone(BUILTIN_NONE_NETWORK_ID, allocator),
			network_name = strings.clone("none", allocator),
			is_named     = false,
		}, "", true
	}
	if is_default_bridge_mode(network_target) {
		return Network_Endpoint{
			network_id   = strings.clone(BUILTIN_BRIDGE_NETWORK_ID, allocator),
			network_name = strings.clone("bridge", allocator),
			guest_ip     = net.DEFAULT_GUEST_IP,
			gateway_ip   = net.DEFAULT_GATEWAY_IP,
			dns_ip       = net.DEFAULT_DNS_IP,
			netmask      = net.DEFAULT_NETMASK,
			prefix_len   = 24,
			guest_mac    = net.DEFAULT_GUEST_MAC,
			gateway_mac  = net.DEFAULT_GATEWAY_MAC,
			is_named     = false,
		}, "", true
	}

	nrec, nst := resolve_network_in_dir(networks_dir, network_target, allocator)
	defer destroy_network_record(&nrec, allocator)
	if nst == .Not_Found {
		return {}, fmt.aprintf("network '%s' not found", network_target, allocator = allocator), false
	}
	if nst == .Ambiguous {
		return {}, fmt.aprintf("multiple networks match prefix '%s'", network_target, allocator = allocator), false
	}
	if nrec.builtin {
		if nrec.name == "none" {
			return prepare_container_network_endpoint(networks_dir, "none", container_id, "", nil, alive_fn, allocator)
		}
		return prepare_container_network_endpoint(networks_dir, "bridge", container_id, "", nil, alive_fn, allocator)
	}

	pdir := network_peers_dir(networks_dir, nrec.name, allocator)
	live_ips := collect_live_peer_ips(pdir, container_id, alive_fn, allocator)
	defer delete(live_ips, allocator)

	used := make([dynamic][4]u8, 0, len(live_ips) + len(extra_used_ips), allocator)
	defer delete(used)
	for ip in live_ips do append(&used, ip)
	for ip in extra_used_ips do append(&used, ip)
	if len(containers_dir) > 0 {
		live_c := list_live_containers_with(containers_dir, alive_fn, allocator)
		defer destroy_container_records(live_c, allocator)
		for c in live_c {
			if c.id == container_id || !container_belongs_to_network(c, nrec.name) {
				continue
			}
			if len(c.network_ip) > 0 {
				if cip, ciok := parse_ipv4_str(c.network_ip); ciok {
					append(&used, cip)
				}
			}
		}
	}

	gip, gwip, dnsip, nm, plen, aok := allocate_ip_on_subnet(
		nrec.subnet,
		nrec.gateway,
		nrec.dns_ip,
		container_id,
		preferred_ip_str,
		used[:],
	)
	if !aok {
		delete(pdir, allocator)
		return {}, fmt.aprintf("no available IPv4 addresses remaining in network '%s' (%s)", nrec.name, nrec.subnet, allocator = allocator), false
	}

	return Network_Endpoint{
		network_id   = strings.clone(nrec.id, allocator),
		network_name = strings.clone(nrec.name, allocator),
		peers_dir    = pdir,
		guest_ip     = gip,
		gateway_ip   = gwip,
		dns_ip       = dnsip,
		netmask      = nm,
		prefix_len   = plen,
		guest_mac    = mac_for_container_ipv4(gip),
		gateway_mac  = mac_for_gateway_ipv4(gwip),
		is_named     = true,
	}, "", true
}

// Builds the VMM net.Stack_Config from a resolved Network_Endpoint.
build_vmm_net_config :: proc(
	ep: Network_Endpoint,
	container_id: string,
	container_name: string,
	aliases: []string,
	pid: i32,
	dns_servers: [][4]u8 = nil,
) -> net.Stack_Config {
	if ep.network_name == "none" {
		return {}
	}
	cfg := net.Stack_Config{
		gateway_ip  = ep.gateway_ip,
		guest_ip    = ep.guest_ip,
		dns_ip      = ep.dns_ip,
		netmask     = ep.netmask,
		gateway_mac = ep.gateway_mac,
		guest_mac   = ep.guest_mac,
	}
	if len(dns_servers) > 0 {
		limit := min(len(dns_servers), net.MAX_UPSTREAM_DNS)
		for idx in 0 ..< limit {
			cfg.upstream_dns_servers[idx] = dns_servers[idx]
		}
		cfg.upstream_dns_server_count = limit
		cfg.upstream_dns_ip = dns_servers[0]
	}
	if ep.is_named {
		cfg.switch_cfg = net.Switch_Config{
			enabled        = true,
			peers_dir      = ep.peers_dir,
			network_id     = ep.network_id,
			container_id   = container_id,
			container_name = container_name,
			aliases        = aliases,
			pid            = pid,
		}
	}
	return cfg
}

// =============================================================================
// Network Inspect, List, Remove & Prune
// =============================================================================

format_network_ls_output :: proc(nets: []Network_Record, quiet: bool, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	if quiet {
		for n in nets {
			strings.write_string(&sb, n.id)
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb)
	}

	name_w := len("NAME")
	driver_w := len("DRIVER")
	for n in nets {
		if len(n.name) > name_w do name_w = len(n.name)
		if len(n.driver) > driver_w do driver_w = len(n.driver)
	}
	name_w += 2
	driver_w += 2

	strings.write_string(&sb, "NETWORK ID     ")
	strings.write_string(&sb, "NAME")
	for _ in len("NAME") ..< name_w do strings.write_byte(&sb, ' ')
	strings.write_string(&sb, "DRIVER")
	for _ in len("DRIVER") ..< driver_w do strings.write_byte(&sb, ' ')
	strings.write_string(&sb, "SCOPE\n")

	for n in nets {
		fmt.sbprintf(&sb, "%-15s", n.id)
		strings.write_string(&sb, n.name)
		for _ in len(n.name) ..< name_w do strings.write_byte(&sb, ' ')
		strings.write_string(&sb, n.driver)
		for _ in len(n.driver) ..< driver_w do strings.write_byte(&sb, ' ')
		strings.write_string(&sb, "local\n")
	}
	return strings.to_string(sb)
}

append_network_inspect_json :: proc(
	sb: ^strings.Builder,
	rec: Network_Record,
	running_containers: []Container_Record,
	peers_dir := "",
	allocator := context.allocator,
) {
	prefix_len: u8 = 24
	if _, _, plen, cok := parse_cidr(rec.subnet); cok {
		prefix_len = plen
	}

	// Build map of container_id -> (ip, mac) from peer files if present.
	peer_ip_map := make(map[string]string, 16, allocator)
	peer_mac_map := make(map[string]string, 16, allocator)
	defer {
		for k, v in peer_ip_map {
			delete(k, allocator)
			delete(v, allocator)
		}
		delete(peer_ip_map)
		for k, v in peer_mac_map {
			delete(k, allocator)
			delete(v, allocator)
		}
		delete(peer_mac_map)
	}
	if len(peers_dir) > 0 && os.is_dir(peers_dir) {
		if entries, derr := os.read_all_directory_by_path(peers_dir, allocator); derr == nil {
			defer os.file_info_slice_delete(entries, allocator)
			for fi in entries {
				if fi.type == .Directory || !strings.has_suffix(fi.name, ".peer") || strings.has_prefix(fi.name, ".tmp-") {
					continue
				}
				fp := join_dir_file(peers_dir, fi.name, allocator)
				if data, rok := read_peer_file_safe(fp, allocator); rok {
					pid_s := ""
					ip_s := ""
					mac_s := ""
					lines := strings.split_lines(string(data), allocator)
					for line in lines {
						tr := strings.trim_space(line)
						if strings.has_prefix(tr, "id=") do pid_s = tr[3:]
						else if strings.has_prefix(tr, "ip=") do ip_s = tr[3:]
						else if strings.has_prefix(tr, "mac=") do mac_s = tr[4:]
					}
					if len(pid_s) > 0 {
						if len(ip_s) > 0 {
							if old, exists := peer_ip_map[pid_s]; exists {
								delete(old, allocator)
								peer_ip_map[pid_s] = strings.clone(ip_s, allocator)
							} else {
								peer_ip_map[strings.clone(pid_s, allocator)] = strings.clone(ip_s, allocator)
							}
						}
						if len(mac_s) > 0 {
							if old, exists := peer_mac_map[pid_s]; exists {
								delete(old, allocator)
								peer_mac_map[pid_s] = strings.clone(mac_s, allocator)
							} else {
								peer_mac_map[strings.clone(pid_s, allocator)] = strings.clone(mac_s, allocator)
							}
						}
					}
					delete(lines, allocator)
					delete(data, allocator)
				}
				delete(fp, allocator)
			}
		}
	}

	strings.write_string(sb, "  {\n")
	strings.write_string(sb, `    "Name": `)
	write_json_escaped_string(sb, rec.name)
	strings.write_string(sb, ",\n    \"Id\": ")
	write_json_escaped_string(sb, rec.id)
	strings.write_string(sb, ",\n    \"Created\": ")
	write_json_escaped_string(sb, rec.created_at)
	strings.write_string(sb, ",\n    \"Scope\": \"local\",\n    \"Driver\": ")
	write_json_escaped_string(sb, rec.driver)
	strings.write_string(sb, ",\n    \"EnableIPv6\": false,\n    \"IPAM\": {\n      \"Driver\": \"default\",\n      \"Config\": ")
	if len(rec.subnet) > 0 {
		strings.write_string(sb, "[\n        {\n          \"Subnet\": ")
		write_json_escaped_string(sb, rec.subnet)
		if len(rec.gateway) > 0 {
			strings.write_string(sb, ",\n          \"Gateway\": ")
			write_json_escaped_string(sb, rec.gateway)
		}
		strings.write_string(sb, "\n        }\n      ]\n")
	} else {
		strings.write_string(sb, "[]\n")
	}
	strings.write_string(sb, "    },\n    \"Internal\": false,\n    \"Attachable\": true,\n    \"Containers\": {")

	emitted_c := 0
	for c in running_containers {
		if !container_belongs_to_network(c, rec.name) {
			continue
		}
		if emitted_c == 0 {
			strings.write_byte(sb, '\n')
		} else {
			strings.write_string(sb, ",\n")
		}
		ip_str := ""
		mac_str := ""
		if p_ip, has_p := peer_ip_map[c.id]; has_p {
			ip_str = p_ip
		} else if len(c.network_ip) > 0 {
			ip_str = c.network_ip
		} else if rec.name == "bridge" {
			ip_str = "10.0.2.15"
		}
		if p_mac, has_m := peer_mac_map[c.id]; has_m {
			mac_str = p_mac
		} else if len(c.network_mac) > 0 {
			mac_str = c.network_mac
		} else if rec.name == "bridge" {
			mac_str = "52:54:00:12:34:56"
		}
		ipv4_cidr := fmt.aprintf("%s/%d", ip_str, prefix_len, allocator = allocator) if len(ip_str) > 0 else strings.clone("", allocator)
		defer delete(ipv4_cidr, allocator)

		strings.write_string(sb, "      ")
		write_json_escaped_string(sb, c.id)
		strings.write_string(sb, ": {\n        \"Name\": ")
		write_json_escaped_string(sb, c.name)
		strings.write_string(sb, ",\n        \"EndpointID\": ")
		write_json_escaped_string(sb, c.id)
		strings.write_string(sb, ",\n        \"MacAddress\": ")
		write_json_escaped_string(sb, mac_str)
		strings.write_string(sb, ",\n        \"IPv4Address\": ")
		write_json_escaped_string(sb, ipv4_cidr)
		strings.write_string(sb, ",\n        \"IPv6Address\": \"\"\n      }")
		emitted_c += 1
	}
	if emitted_c > 0 {
		strings.write_string(sb, "\n    }")
	} else {
		strings.write_byte(sb, '}')
	}

	strings.write_string(sb, ",\n    \"Options\": {},\n    \"Labels\": {")
	for l, idx in rec.labels {
		if idx == 0 {
			strings.write_byte(sb, '\n')
		} else {
			strings.write_string(sb, ",\n")
		}
		strings.write_string(sb, "      ")
		write_json_escaped_string(sb, l.key)
		strings.write_string(sb, ": ")
		write_json_escaped_string(sb, l.value)
	}
	if len(rec.labels) > 0 {
		strings.write_string(sb, "\n    }\n  }")
	} else {
		strings.write_string(sb, "}\n  }")
	}
}

inspect_networks_in_dir :: proc(
	networks_dir: string,
	containers_dir: string,
	targets: []string,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (json_out: string, errors: []string, exit_code: int) {
	live := list_live_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(live, allocator)

	sb := strings.builder_make(allocator)
	err_list := make([dynamic]string, 0, 0, allocator)
	emitted := 0

	strings.write_string(&sb, "[\n")
	for target in targets {
		rec, st := resolve_network_in_dir(networks_dir, target, allocator)
		switch st {
		case .Found:
			defer destroy_network_record(&rec, allocator)
			pdir := ""
			if !rec.builtin {
				pdir = network_peers_dir(networks_dir, rec.name, allocator)
			}
			defer if len(pdir) > 0 do delete(pdir, allocator)
			if emitted > 0 {
				strings.write_string(&sb, ",\n")
			}
			append_network_inspect_json(&sb, rec, live, pdir, allocator)
			emitted += 1
		case .Ambiguous:
			append(&err_list, fmt.aprintf("multiple networks match prefix '%s'", target, allocator = allocator))
		case .Not_Found:
			append(&err_list, fmt.aprintf("No such network: %s", target, allocator = allocator))
		}
	}
	if emitted > 0 {
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "]\n")
	return strings.to_string(sb), err_list[:], 1 if len(err_list) > 0 else 0
}

@(private)
network_has_running_containers :: proc(net_name: string, running: []Container_Record) -> (container_name: string, active: bool) {
	for c in running {
		if container_belongs_to_network(c, net_name) {
			return c.name, true
		}
	}
	return "", false
}

remove_networks_in_dir :: proc(
	networks_dir: string,
	containers_dir: string,
	targets: []string,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (outcomes: []Network_Rm_Outcome, exit_code: int) {
	live := list_live_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(live, allocator)

	out := make([dynamic]Network_Rm_Outcome, 0, len(targets), allocator)
	had_err := false

	for target in targets {
		rec, st := resolve_network_in_dir(networks_dir, target, allocator)
		if st == .Not_Found {
			had_err = true
			append(&out, Network_Rm_Outcome{
				target  = target,
				err_msg = fmt.aprintf("network '%s' not found", target, allocator = allocator),
			})
			continue
		}
		if st == .Ambiguous {
			had_err = true
			append(&out, Network_Rm_Outcome{
				target  = target,
				err_msg = fmt.aprintf("multiple networks match prefix '%s'", target, allocator = allocator),
			})
			continue
		}
		defer destroy_network_record(&rec, allocator)

		if rec.builtin {
			had_err = true
			append(&out, Network_Rm_Outcome{
				target  = target,
				name    = strings.clone(rec.name, allocator),
				err_msg = fmt.aprintf("network '%s' is a pre-defined network and cannot be removed", rec.name, allocator = allocator),
			})
			continue
		}

		if cname, in_use := network_has_running_containers(rec.name, live); in_use {
			had_err = true
			append(&out, Network_Rm_Outcome{
				target  = target,
				name    = strings.clone(rec.name, allocator),
				err_msg = fmt.aprintf("network '%s' has active endpoints (container '%s')", rec.name, cname, allocator = allocator),
			})
			continue
		}

		ndir := network_dir_path(networks_dir, rec.name, allocator)
		rm_err := os.remove_all(ndir)
		delete(ndir, allocator)
		if rm_err != nil {
			had_err = true
			append(&out, Network_Rm_Outcome{
				target  = target,
				name    = strings.clone(rec.name, allocator),
				err_msg = fmt.aprintf("failed to remove network '%s': %v", rec.name, rm_err, allocator = allocator),
			})
			continue
		}

		append(&out, Network_Rm_Outcome{
			target  = target,
			name    = strings.clone(rec.name, allocator),
			removed = true,
		})
	}

	return out[:], 1 if had_err else 0
}

prune_networks_in_dir :: proc(
	networks_dir: string,
	containers_dir: string,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (res: Network_Prune_Result, exit_code: int) {
	nets := list_networks_in_dir(networks_dir, allocator)
	defer destroy_network_records(nets, allocator)

	live := list_live_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(live, allocator)

	deleted := make([dynamic]string, 0, len(nets), allocator)
	had_err := false
	for n in nets {
		if n.builtin {
			continue
		}
		if _, in_use := network_has_running_containers(n.name, live); in_use {
			continue
		}
		ndir := network_dir_path(networks_dir, n.name, allocator)
		rm_err := os.remove_all(ndir)
		delete(ndir, allocator)
		if rm_err != nil {
			had_err = true
			continue
		}
		append(&deleted, strings.clone(n.name, allocator))
	}
	return Network_Prune_Result{deleted = deleted[:]}, 1 if had_err else 0
}

// =============================================================================
// CLI Argument Parsers & Command Entrypoints
// =============================================================================

parse_network_create_args :: proc(args: []string, allocator := context.allocator) -> (opts: Network_Create_CLI_Options, ok: bool) {
	opts.driver = "bridge"
	opts.labels = make([dynamic]Network_Label, 0, 0, allocator)
	i := 0
	for i < len(args) {
		arg := args[i]
		flag := arg
		inline_val := ""
		has_eq := false
		if strings.has_prefix(arg, "-") {
			if eq := strings.index_byte(arg, '='); eq >= 0 {
				flag = arg[:eq]
				inline_val = arg[eq + 1:]
				has_eq = true
			}
		}
		switch flag {
		case "-h", "--help":
			destroy_network_create_cli_options(&opts)
			opts.show_help = true
			return opts, true
		case "-d", "--driver":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_network_create_cli_options(&opts)
					opts.err_msg = "--driver requires a driver name"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if val != "bridge" {
				destroy_network_create_cli_options(&opts)
				opts.err_msg = "unsupported network driver (supported: bridge)"
				return opts, false
			}
			opts.driver = val
		case "--subnet":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_network_create_cli_options(&opts)
					opts.err_msg = "--subnet requires an IPv4 CIDR (e.g. 172.20.0.0/24)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.subnet = val
		case "--gateway":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_network_create_cli_options(&opts)
					opts.err_msg = "--gateway requires an IPv4 address"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.gateway = val
		case "--label", "-l":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_network_create_cli_options(&opts)
					opts.err_msg = "--label requires KEY=VALUE"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			eq := strings.index_byte(val, '=')
			if eq <= 0 {
				if len(val) == 0 {
					destroy_network_create_cli_options(&opts)
					opts.err_msg = "--label requires a non-empty key"
					return opts, false
				}
				append(&opts.labels, Network_Label{key = val, value = ""})
			} else {
				append(&opts.labels, Network_Label{key = val[:eq], value = val[eq + 1:]})
			}
		case:
			if strings.has_prefix(arg, "-") {
				destroy_network_create_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			if len(opts.name) > 0 {
				destroy_network_create_cli_options(&opts)
				opts.err_msg = "network create accepts at most one network name"
				return opts, false
			}
			opts.name = arg
		}
		i += 1
	}
	if len(opts.name) == 0 {
		destroy_network_create_cli_options(&opts)
		opts.err_msg = "network create requires a network name"
		return opts, false
	}
	if len(opts.gateway) > 0 && len(opts.subnet) == 0 {
		destroy_network_create_cli_options(&opts)
		opts.err_msg = "--gateway requires --subnet"
		return opts, false
	}
	return opts, true
}

parse_network_ls_args :: proc(args: []string) -> (opts: Network_Ls_CLI_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-q", "--quiet":
			opts.quiet = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

parse_network_inspect_args :: proc(args: []string, allocator := context.allocator) -> (opts: Network_Inspect_CLI_Options, ok: bool) {
	opts.names = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		if arg == "-h" || arg == "--help" {
			destroy_network_inspect_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			destroy_network_inspect_cli_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		append(&opts.names, arg)
	}
	if len(opts.names) == 0 {
		destroy_network_inspect_cli_options(&opts)
		opts.err_msg = "network inspect requires at least one network name or ID"
		return opts, false
	}
	return opts, true
}

parse_network_rm_args :: proc(args: []string, allocator := context.allocator) -> (opts: Network_Rm_CLI_Options, ok: bool) {
	opts.names = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		if arg == "-h" || arg == "--help" {
			destroy_network_rm_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			destroy_network_rm_cli_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		append(&opts.names, arg)
	}
	if len(opts.names) == 0 {
		destroy_network_rm_cli_options(&opts)
		opts.err_msg = "network rm requires at least one network name or ID"
		return opts, false
	}
	return opts, true
}

parse_network_prune_args :: proc(args: []string) -> (opts: Network_Prune_CLI_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-f", "--force":
			opts.force = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

cmd_network_create :: proc(args: []string) -> int {
	opts, ok := parse_network_create_args(args, context.allocator)
	defer destroy_network_create_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown network create option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("network create [-d|--driver bridge] [--subnet <cidr>] [--gateway <ip>] [--label k=v] <name>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("network create [-d|--driver bridge] [--subnet <cidr>] [--gateway <ip>] [--label k=v] <name>", "Create a daemonless user-defined bridge network under $DOKAR_HOME/networks/<name>.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	ndir := resolve_networks_dir(env, context.allocator)
	defer delete(ndir)

	rec, emsg, cok := create_network_in_dir(ndir, opts.name, opts.driver, opts.subnet, opts.gateway, opts.labels[:], context.allocator)
	defer destroy_network_record(&rec, context.allocator)
	defer delete(emsg)
	if !cok {
		fmt.eprintf("error: %s\n", emsg)
		return 1
	}
	fmt.println(rec.id)
	return 0
}

cmd_network_ls :: proc(args: []string) -> int {
	opts, ok := parse_network_ls_args(args)
	if !ok {
		fmt.eprintf("error: unknown network ls option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("network ls [-q|--quiet]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("network ls [-q|--quiet]", "List built-in and user-defined networks.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	ndir := resolve_networks_dir(env, context.allocator)
	defer delete(ndir)

	nets := list_networks_in_dir(ndir, context.allocator)
	defer destroy_network_records(nets, context.allocator)

	out := format_network_ls_output(nets, opts.quiet, context.allocator)
	defer delete(out)
	fmt.print(out)
	return 0
}

cmd_network_inspect :: proc(args: []string) -> int {
	opts, ok := parse_network_inspect_args(args, context.allocator)
	defer destroy_network_inspect_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown network inspect option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("network inspect <name...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("network inspect <name...>", "Display detailed Docker-compatible JSON information on one or more networks.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	ndir := resolve_networks_dir(env, context.allocator)
	defer delete(ndir)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	out_json, errs, code := inspect_networks_in_dir(ndir, cdir, opts.names[:], is_pid_alive, context.allocator)
	defer {
		delete(out_json)
		for e in errs do delete(e)
		delete(errs)
	}
	fmt.print(out_json)
	for e in errs {
		fmt.eprintf("Error: %s\n", e)
	}
	return code
}

cmd_network_rm :: proc(args: []string) -> int {
	opts, ok := parse_network_rm_args(args, context.allocator)
	defer destroy_network_rm_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown network rm option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("network rm <name...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("network rm <name...>", "Remove one or more user-defined networks (refuses networks with running containers).")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	ndir := resolve_networks_dir(env, context.allocator)
	defer delete(ndir)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	outcomes, code := remove_networks_in_dir(ndir, cdir, opts.names[:], is_pid_alive, context.allocator)
	defer destroy_network_rm_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if o.removed {
			fmt.println(o.target)
		} else if len(o.err_msg) > 0 {
			fmt.eprintf("error: %s\n", o.err_msg)
		}
	}
	return code
}

cmd_network_prune :: proc(args: []string) -> int {
	opts, ok := parse_network_prune_args(args)
	if !ok {
		fmt.eprintf("error: unknown network prune option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("network prune [-f|--force]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("network prune [-f|--force]", "Remove all unused user-defined networks.")
		return 0
	}

	if !opts.force {
		if !confirm_prune_prompt("WARNING! This will remove all custom networks not used by at least one container.") {
			return 0
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	ndir := resolve_networks_dir(env, context.allocator)
	defer delete(ndir)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	res, code := prune_networks_in_dir(ndir, cdir, is_pid_alive, context.allocator)
	defer destroy_network_prune_result(&res, context.allocator)

	if len(res.deleted) > 0 {
		fmt.println("Deleted Networks:")
		for name in res.deleted {
			fmt.println(name)
		}
	}
	return code
}

NETWORK_USAGE_TEMPLATE :: `Usage: {PROG} network <create|ls|inspect|rm|prune> [options]
  {PROG} network create [-d|--driver bridge] [--subnet <cidr>] [--gateway <ip>] <name>
  {PROG} network ls [-q|--quiet]
  {PROG} network inspect <name...>
  {PROG} network rm <name...>
  {PROG} network prune [-f|--force]`

format_network_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(NETWORK_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_network :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		out := format_network_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}
	switch args[0] {
	case "create":
		return cmd_network_create(args[1:])
	case "ls", "list":
		return cmd_network_ls(args[1:])
	case "inspect":
		return cmd_network_inspect(args[1:])
	case "rm", "remove":
		return cmd_network_rm(args[1:])
	case "prune":
		return cmd_network_prune(args[1:])
	case:
		fmt.eprintf("error: unknown network subcommand '%s' (supported: create, ls, inspect, rm, prune)\n", args[0])
		return 2
	}
}
