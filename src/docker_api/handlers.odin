package docker_api

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"

Filter_Entry :: struct {
	key:    string,
	values: []string,
}

Filter_Set :: struct {
	entries: []Filter_Entry,
}

Events_Options :: struct {
	filters:    Filter_Set,
	since:      i64,
	has_since:  bool,
	until:      i64,
	has_until:  bool,
	is_head:    bool,
	keep_alive: bool,
}

Container_Snap :: struct {
	id:            string,
	name:          string,
	image:         string,
	status:        string,
	health_status: string,
	exit_code:     int,
	created_unix:  i64,
	finished_unix: i64,
	labels:        []Label_KV,
}

Docker_Event :: struct {
	action:        string,
	id:            string,
	name:          string,
	image:         string,
	exit_code:     int,
	has_exit_code: bool,
	labels:        []Label_KV,
	time_sec:      i64,
	time_nano:     i64,
}

destroy_filter_set :: proc(fs: ^Filter_Set, allocator := context.allocator) {
	for e in fs.entries {
		delete(e.key, allocator)
		for v in e.values do delete(v, allocator)
		delete(e.values, allocator)
	}
	delete(fs.entries, allocator)
	fs^ = {}
}

destroy_events_options :: proc(opts: ^Events_Options, allocator := context.allocator) {
	destroy_filter_set(&opts.filters, allocator)
	opts^ = {}
}

destroy_container_snaps :: proc(snaps: []Container_Snap, allocator := context.allocator) {
	for s in snaps {
		delete(s.id, allocator)
		delete(s.name, allocator)
		delete(s.image, allocator)
		delete(s.status, allocator)
		delete(s.health_status, allocator)
		destroy_labels(s.labels, allocator)
	}
	delete(snaps, allocator)
}

destroy_docker_events :: proc(evs: []Docker_Event, allocator := context.allocator) {
	for e in evs {
		delete(e.action, allocator)
		delete(e.id, allocator)
		delete(e.name, allocator)
		delete(e.image, allocator)
		destroy_labels(e.labels, allocator)
	}
	delete(evs, allocator)
}

@(private)
clone_labels :: proc(src: []Label_KV, allocator: mem.Allocator) -> []Label_KV {
	if len(src) == 0 do return nil
	out := make([]Label_KV, len(src), allocator)
	for l, i in src {
		out[i] = Label_KV{
			key   = strings.clone(l.key, allocator),
			value = strings.clone(l.value, allocator),
		}
	}
	return out
}

FILTERS_MAX_BYTES :: 8 * 1024
FILTERS_MAX_DEPTH :: 8

@(private)
json_within_max_depth :: proc(raw: string, max_depth: int) -> bool {
	depth := 0
	in_str := false
	escaped := false
	for i := 0; i < len(raw); i += 1 {
		ch := raw[i]
		if in_str {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				in_str = false
			}
			continue
		}
		switch ch {
		case '"':
			in_str = true
		case '{', '[':
			depth += 1
			if depth > max_depth {
				return false
			}
		case '}', ']':
			depth -= 1
			if depth < 0 {
				return false
			}
		}
	}
	return !in_str && depth == 0
}

// Parses Docker API `filters` JSON parameter supporting both:
//   {"status":["running"],"label":["a=1","b"]}
// and legacy map-of-bool form:
//   {"status":{"running":true},"label":{"a=1":true}}
parse_filters_json :: proc(raw: string, allocator := context.allocator) -> (fs: Filter_Set, ok: bool) {
	if len(raw) > FILTERS_MAX_BYTES {
		return {}, false
	}
	if len(strings.trim_space(raw)) == 0 {
		return {}, true
	}
	if !json_within_max_depth(raw, FILTERS_MAX_DEPTH) {
		return {}, false
	}
	val, jerr := json.parse(transmute([]u8)raw, allocator = allocator)
	if jerr != .None {
		return {}, false
	}
	defer json.destroy_value(val, allocator)

	obj, is_obj := val.(json.Object)
	if !is_obj {
		return {}, false
	}
	entries := make([dynamic]Filter_Entry, 0, len(obj), allocator)
	for k, v in obj {
		vals := make([dynamic]string, 0, 2, allocator)
		#partial switch x in v {
		case json.Array:
			for elem in x {
				if s, is_s := elem.(json.String); is_s {
					append(&vals, strings.clone(s, allocator))
				}
			}
		case json.Object:
			for vk, vv in x {
				keep := true
				if b, is_b := vv.(json.Boolean); is_b {
					keep = b
				}
				if keep {
					append(&vals, strings.clone(vk, allocator))
				}
			}
		case json.String:
			append(&vals, strings.clone(x, allocator))
		case:
			delete(vals)
			for e in entries {
				delete(e.key, allocator)
				for ev in e.values do delete(ev, allocator)
				delete(e.values, allocator)
			}
			delete(entries)
			return {}, false
		}
		append(&entries, Filter_Entry{
			key    = strings.clone(k, allocator),
			values = vals[:],
		})
	}
	return Filter_Set{entries = entries[:]}, true
}

@(private)
filter_values :: proc(fs: Filter_Set, key: string) -> (vals: []string, present: bool) {
	for e in fs.entries {
		if e.key == key {
			return e.values, true
		}
	}
	return nil, false
}

@(private)
labels_match_spec :: proc(labels: []Label_KV, spec: string) -> bool {
	if eq := strings.index_byte(spec, '='); eq >= 0 {
		lk := spec[:eq]
		lv := spec[eq + 1:]
		for l in labels {
			if l.key == lk && l.value == lv {
				return true
			}
		}
		return false
	}
	for l in labels {
		if l.key == spec {
			return true
		}
	}
	return false
}

@(private)
write_json_str :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\b': strings.write_string(sb, `\b`)
		case '\f': strings.write_string(sb, `\f`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			if ch < 0x20 {
				fmt.sbprintf(sb, "\\u%04x", ch)
			} else {
				strings.write_byte(sb, ch)
			}
		}
	}
	strings.write_byte(sb, '"')
}

@(private)
write_json_str_array :: proc(sb: ^strings.Builder, items: []string) {
	strings.write_byte(sb, '[')
	for s, i in items {
		if i > 0 do strings.write_byte(sb, ',')
		write_json_str(sb, s)
	}
	strings.write_byte(sb, ']')
}

@(private)
write_json_labels :: proc(sb: ^strings.Builder, labels: []Label_KV) {
	strings.write_byte(sb, '{')
	for l, i in labels {
		if i > 0 do strings.write_byte(sb, ',')
		write_json_str(sb, l.key)
		strings.write_byte(sb, ':')
		write_json_str(sb, l.value)
	}
	strings.write_byte(sb, '}')
}

@(private)
json_error_response :: proc(
	status_code: int,
	message: string,
	is_head: bool,
	keep_alive: bool,
	allocator: mem.Allocator,
) -> []u8 {
	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"message":`)
	write_json_str(&sb, message)
	strings.write_string(&sb, "}\n")
	return build_http_response(status_code, "application/json", sb.buf[:], is_head, keep_alive, nil, allocator)
}

@(private)
format_status_human :: proc(c: Container_Info, now_unix: i64, allocator: mem.Allocator) -> string {
	span_str :: proc(sec: i64, a: mem.Allocator) -> string {
		s := max(sec, 0)
		if s < 1 do return strings.clone("Less than a second", a)
		if s == 1 do return strings.clone("1 second", a)
		if s < 60 do return fmt.aprintf("%d seconds", s, allocator = a)
		m := s / 60
		if m == 1 do return strings.clone("About a minute", a)
		if m < 60 do return fmt.aprintf("%d minutes", m, allocator = a)
		h := m / 60
		if h == 1 do return strings.clone("About an hour", a)
		if h < 24 do return fmt.aprintf("%d hours", h, allocator = a)
		d := h / 24
		if d == 1 do return strings.clone("1 day", a)
		return fmt.aprintf("%d days", d, allocator = a)
	}
	if c.status == "exited" {
		fin := c.finished_unix if c.finished_unix > 0 else c.created_unix
		sp := span_str(now_unix - fin, allocator)
		defer delete(sp, allocator)
		return fmt.aprintf("Exited (%d) %s ago", c.exit_code, sp, allocator = allocator)
	}
	if c.status == "created" {
		return strings.clone("Created", allocator)
	}
	sp := span_str(now_unix - c.created_unix, allocator)
	defer delete(sp, allocator)
	switch c.health.status {
	case "starting":
		return fmt.aprintf("Up %s (health: starting)", sp, allocator = allocator)
	case "healthy":
		return fmt.aprintf("Up %s (healthy)", sp, allocator = allocator)
	case "unhealthy":
		return fmt.aprintf("Up %s (unhealthy)", sp, allocator = allocator)
	}
	return fmt.aprintf("Up %s", sp, allocator = allocator)
}

@(private)
Resolved_Net_Endpoint :: struct {
	net_name:    string,
	net_id:      string,
	ip_addr:     string,
	prefix_len:  int,
	gateway:     string,
	mac_addr:    string,
	aliases:     []string,
}

@(private)
resolve_container_net_endpoint :: proc(
	cfg: Config,
	c: Container_Info,
	nets: []Network_Info,
	allocator: mem.Allocator,
) -> (ep: Resolved_Net_Endpoint) {
	net_name := docker_network_name(c.network_mode)
	ep.net_name = strings.clone(net_name, allocator)
	ep.prefix_len = 24

	for n in nets {
		if n.name == net_name {
			ep.net_id = strings.clone(n.id, allocator)
			ep.prefix_len = parse_cidr_prefix_len(n.subnet)
			if len(n.gateway) > 0 {
				ep.gateway = strings.clone(n.gateway, allocator)
			}
			break
		}
	}
	if len(ep.net_id) == 0 {
		if len(c.network_id) > 0 {
			ep.net_id = strings.clone(c.network_id, allocator)
		} else if net_name == "none" {
			ep.net_id = strings.clone(BUILTIN_NONE_NETWORK_ID, allocator)
		} else if net_name == "bridge" {
			ep.net_id = strings.clone(BUILTIN_BRIDGE_NETWORK_ID, allocator)
		}
	}

	if c.status == "running" && net_name != "none" && net_name != "bridge" {
		peers := read_network_peers(cfg, net_name, allocator)
		defer destroy_peer_infos(peers, allocator)
		for p in peers {
			if p.id == c.id {
				if len(p.ip) > 0 {
					ep.ip_addr = strings.clone(p.ip, allocator)
				}
				if len(p.mac) > 0 {
					ep.mac_addr = strings.clone(p.mac, allocator)
				}
				if len(p.aliases) > 0 {
					al := make([]string, len(p.aliases), allocator)
					for a, i in p.aliases do al[i] = strings.clone(a, allocator)
					ep.aliases = al
				}
				break
			}
		}
	}

	if c.status == "running" && net_name != "none" {
		if len(ep.ip_addr) == 0 {
			ep.ip_addr = strings.clone(c.network_ip, allocator) if len(c.network_ip) > 0 else strings.clone(BUILTIN_BRIDGE_IP, allocator)
		}
		if len(ep.gateway) == 0 {
			ep.gateway = strings.clone(c.network_gateway, allocator) if len(c.network_gateway) > 0 else strings.clone(BUILTIN_BRIDGE_GATEWAY, allocator)
		}
		if len(ep.mac_addr) == 0 {
			ep.mac_addr = strings.clone(c.network_mac, allocator) if len(c.network_mac) > 0 else strings.clone(BUILTIN_BRIDGE_MAC, allocator)
		}
	}
	if len(ep.aliases) == 0 && len(c.network_aliases) > 0 {
		al := make([]string, len(c.network_aliases), allocator)
		for a, i in c.network_aliases do al[i] = strings.clone(a, allocator)
		ep.aliases = al
	}
	return ep
}

@(private)
destroy_resolved_net_endpoint :: proc(ep: ^Resolved_Net_Endpoint, allocator: mem.Allocator) {
	delete(ep.net_name, allocator)
	delete(ep.net_id, allocator)
	delete(ep.ip_addr, allocator)
	delete(ep.gateway, allocator)
	delete(ep.mac_addr, allocator)
	for a in ep.aliases do delete(a, allocator)
	delete(ep.aliases, allocator)
	ep^ = {}
}

@(private)
container_matches_filters :: proc(c: Container_Info, fs: Filter_Set) -> bool {
	if len(fs.entries) == 0 do return true

	if vals, has := filter_values(fs, "status"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if c.status == v {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "id"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if strings.contains(c.id, v) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "name"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			nv := strings.trim_left(v, "/")
			if strings.contains(c.name, nv) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "network"); has && len(vals) > 0 {
		eff_net := docker_network_name(c.network_mode)
		matched := false
		for v in vals {
			if eff_net == v || c.network_mode == v ||
			   (len(c.network_id) > 0 && (c.network_id == v || strings.has_prefix(c.network_id, v))) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "label"); has && len(vals) > 0 {
		for v in vals {
			if !labels_match_spec(c.labels, v) {
				return false
			}
		}
	}
	if vals, has := filter_values(fs, "health"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if v == "none" {
				if len(c.health.status) == 0 {
					matched = true
					break
				}
			} else if c.health.status == v {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	return true
}

@(private)
write_mounts_array :: proc(sb: ^strings.Builder, mounts: []Mount_Info, expose_sensitive: bool) {
	strings.write_byte(sb, '[')
	for m, i in mounts {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"Type":`)
		mtype := "volume" if m.kind == "volume" else "bind"
		write_json_str(sb, mtype)
		if m.kind == "volume" && len(m.name) > 0 {
			strings.write_string(sb, `,"Name":`)
			write_json_str(sb, m.name)
		}
		strings.write_string(sb, `,"Source":`)
		write_json_str(sb, m.source if expose_sensitive else "")
		strings.write_string(sb, `,"Destination":`)
		write_json_str(sb, m.destination)
		fmt.sbprintf(sb, `,"Mode":"%s","RW":%s,"Propagation":"rprivate"`, "ro" if m.read_only else "rw", "false" if m.read_only else "true")
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

@(private)
write_endpoint_settings :: proc(sb: ^strings.Builder, c_id: string, ep: Resolved_Net_Endpoint) {
	strings.write_string(sb, `{"NetworkID":`)
	write_json_str(sb, ep.net_id)
	strings.write_string(sb, `,"EndpointID":`)
	write_json_str(sb, c_id)
	strings.write_string(sb, `,"Gateway":`)
	write_json_str(sb, ep.gateway)
	strings.write_string(sb, `,"IPAddress":`)
	write_json_str(sb, ep.ip_addr)
	fmt.sbprintf(sb, `,"IPPrefixLen":%d,"MacAddress":`, ep.prefix_len if len(ep.ip_addr) > 0 else 0)
	write_json_str(sb, ep.mac_addr)
	strings.write_string(sb, `,"Aliases":`)
	if len(ep.aliases) > 0 {
		write_json_str_array(sb, ep.aliases)
	} else {
		strings.write_string(sb, "null")
	}
	strings.write_byte(sb, '}')
}

@(private)
handle_version :: proc(cfg: Config, is_head, keep_alive: bool, allocator: mem.Allocator) -> []u8 {
	ver := cfg.server_version if len(cfg.server_version) > 0 else "0.2.0"
	kver := cfg.kernel_version if len(cfg.kernel_version) > 0 else "linux-arm64"
	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"Platform":{"Name":"dokar"},"Components":[{"Name":"Engine","Version":`)
	write_json_str(&sb, ver)
	strings.write_string(&sb, `,"Details":{"ApiVersion":"` + DOCKER_API_VERSION + `","Arch":"arm64","MinAPIVersion":"` + DOCKER_MIN_API_VERSION + `","Os":"linux"}}],"Version":`)
	write_json_str(&sb, ver)
	strings.write_string(&sb, `,"ApiVersion":"` + DOCKER_API_VERSION + `","MinAPIVersion":"` + DOCKER_MIN_API_VERSION + `","Os":"linux","Arch":"arm64","KernelVersion":`)
	write_json_str(&sb, kver)
	strings.write_string(&sb, "}\n")
	return build_http_response(200, "application/json", sb.buf[:], is_head, keep_alive, nil, allocator)
}

@(private)
handle_info :: proc(cfg: Config, is_head, keep_alive: bool, allocator: mem.Allocator) -> []u8 {
	ver := cfg.server_version if len(cfg.server_version) > 0 else "0.2.0"
	all_c := read_containers(cfg, true, allocator)
	defer destroy_container_infos(all_c, allocator)
	running := 0
	stopped := 0
	for c in all_c {
		if c.status == "running" {
			running += 1
		} else {
			stopped += 1
		}
	}
	imgs := read_images(cfg, allocator)
	defer destroy_image_infos(imgs, allocator)

	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	fmt.sbprintf(
		&sb,
		`"ID":"dokar-local","Containers":%d,"ContainersRunning":%d,"ContainersPaused":0,"ContainersStopped":%d,"Images":%d,"Driver":"apfs-clonefile","ServerVersion":`,
		len(all_c), running, stopped, len(imgs),
	)
	write_json_str(&sb, ver)
	strings.write_string(&sb, `,"OSType":"linux","Architecture":"aarch64","OperatingSystem":"dokar microVM","Name":"dokar"}` + "\n")
	return build_http_response(200, "application/json", sb.buf[:], is_head, keep_alive, nil, allocator)
}

@(private)
handle_containers_list :: proc(cfg: Config, req: HTTP_Request, allocator: mem.Allocator) -> []u8 {
	is_head := req.method == "HEAD"
	params := parse_query_params(req.query, allocator)
	defer destroy_query_params(params, allocator)

	include_all := query_bool(params, "all")
	limit := 0
	if lstr, has_l := query_get(params, "limit"); has_l && len(lstr) > 0 {
		if lv, lok := strconv.parse_int(lstr); lok && lv > 0 {
			limit = lv
			include_all = true
		}
	}

	fs: Filter_Set
	defer destroy_filter_set(&fs, allocator)
	if fraw, has_f := query_get(params, "filters"); has_f && len(fraw) > 0 {
		parsed, fok := parse_filters_json(fraw, allocator)
		if !fok {
			return json_error_response(400, "invalid filters JSON", is_head, req.keep_alive, allocator)
		}
		fs = parsed
		if svals, has_s := filter_values(fs, "status"); has_s {
			for sv in svals {
				if sv != "running" {
					include_all = true
				}
			}
		}
	}

	recs := read_containers(cfg, include_all, allocator)
	defer destroy_container_infos(recs, allocator)
	nets := read_networks(cfg, allocator)
	defer destroy_network_infos(nets, allocator)

	now_unix := time.to_unix_seconds(time.now())
	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')

	emitted := 0
	for c in recs {
		if !container_matches_filters(c, fs) {
			continue
		}
		if limit > 0 && emitted >= limit {
			break
		}
		if emitted > 0 do strings.write_byte(&sb, ',')
		emitted += 1

		status_human := format_status_human(c, now_unix, allocator)
		defer delete(status_human, allocator)
		ep := resolve_container_net_endpoint(cfg, c, nets, allocator)
		defer destroy_resolved_net_endpoint(&ep, allocator)

		slash_name := fmt.aprintf("/%s", c.name, allocator = allocator)
		defer delete(slash_name, allocator)

		strings.write_string(&sb, `{"Id":`)
		write_json_str(&sb, c.id)
		strings.write_string(&sb, `,"Names":[`)
		write_json_str(&sb, slash_name)
		strings.write_string(&sb, `],"Image":`)
		write_json_str(&sb, c.image)
		strings.write_string(&sb, `,"ImageID":`)
		write_json_str(&sb, c.image)
		strings.write_string(&sb, `,"Command":`)
		write_json_str(&sb, c.command)
		fmt.sbprintf(&sb, `,"Created":%d,"Ports":[`, c.created_unix)
		pcount := 0
		if c.status == "running" {
			for pspec in c.ports {
				if pb, pok := parse_port_binding(pspec); pok {
					if pcount > 0 do strings.write_byte(&sb, ',')
					pcount += 1
					strings.write_string(&sb, `{"IP":`)
					write_json_str(&sb, pb.host_ip)
					fmt.sbprintf(&sb, `,"PrivatePort":%d,"PublicPort":%d,"Type":`, pb.container_port, pb.host_port)
					write_json_str(&sb, pb.proto)
					strings.write_byte(&sb, '}')
				}
			}
		}
		strings.write_string(&sb, `],"Labels":`)
		write_json_labels(&sb, c.labels)
		strings.write_string(&sb, `,"State":`)
		write_json_str(&sb, c.status)
		strings.write_string(&sb, `,"Status":`)
		write_json_str(&sb, status_human)
		strings.write_string(&sb, `,"HostConfig":{"NetworkMode":`)
		write_json_str(&sb, ep.net_name)
		strings.write_string(&sb, `},"NetworkSettings":{"Networks":{`)
		write_json_str(&sb, ep.net_name)
		strings.write_byte(&sb, ':')
		write_endpoint_settings(&sb, c.id, ep)
		strings.write_string(&sb, `}},"Mounts":`)
		write_mounts_array(&sb, c.mounts, cfg.expose_sensitive)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]\n")
	return build_http_response(200, "application/json", sb.buf[:], is_head, req.keep_alive, nil, allocator)
}

@(private)
resolve_container_by_query :: proc(recs: []Container_Info, query: string) -> int {
	q := strings.trim_left(query, "/")
	if len(q) == 0 do return -1
	for c, i in recs {
		if c.name == q do return i
	}
	for c, i in recs {
		if c.id == q do return i
	}
	match_idx := -1
	for c, i in recs {
		if strings.has_prefix(c.id, q) {
			if match_idx >= 0 do return -1
			match_idx = i
		}
	}
	return match_idx
}

@(private)
handle_container_inspect :: proc(cfg: Config, req: HTTP_Request, target_id: string, allocator: mem.Allocator) -> []u8 {
	is_head := req.method == "HEAD"
	recs := read_containers(cfg, true, allocator)
	defer destroy_container_infos(recs, allocator)

	idx := resolve_container_by_query(recs, target_id)
	if idx < 0 {
		msg := fmt.aprintf("No such container: %s", target_id, allocator = allocator)
		defer delete(msg, allocator)
		return json_error_response(404, msg, is_head, req.keep_alive, allocator)
	}
	c := recs[idx]
	nets := read_networks(cfg, allocator)
	defer destroy_network_infos(nets, allocator)
	ep := resolve_container_net_endpoint(cfg, c, nets, allocator)
	defer destroy_resolved_net_endpoint(&ep, allocator)

	created_iso := format_unix_rfc3339(c.created_unix, allocator)
	defer delete(created_iso, allocator)
	is_running := c.status == "running"
	started_iso := created_iso
	finished_iso := format_unix_rfc3339(c.finished_unix, allocator) if (!is_running && c.finished_unix > 0) else strings.clone("0001-01-01T00:00:00Z", allocator)
	defer delete(finished_iso, allocator)

	cmd_parts := c.argv
	owns_cmd := false
	if len(cmd_parts) == 0 && len(c.command) > 0 {
		cmd_parts = strings.fields(c.command, allocator)
		owns_cmd = true
	}
	defer if owns_cmd do delete(cmd_parts, allocator)

	path_str := c.entrypoint if (c.has_entrypoint && len(c.entrypoint) > 0) else (cmd_parts[0] if len(cmd_parts) > 0 else "")
	args_slice := cmd_parts if (c.has_entrypoint && len(c.entrypoint) > 0) else (cmd_parts[1:] if len(cmd_parts) > 1 else nil)

	slash_name := fmt.aprintf("/%s", c.name, allocator = allocator)
	defer delete(slash_name, allocator)

	parsed_ports := make([dynamic]Port_Binding, 0, len(c.ports), allocator)
	defer delete(parsed_ports)
	for pspec in c.ports {
		if pb, pok := parse_port_binding(pspec); pok {
			append(&parsed_ports, pb)
		}
	}

	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"Id":`)
	write_json_str(&sb, c.id)
	strings.write_string(&sb, `,"Created":`)
	write_json_str(&sb, created_iso)
	strings.write_string(&sb, `,"Path":`)
	write_json_str(&sb, path_str)
	strings.write_string(&sb, `,"Args":`)
	write_json_str_array(&sb, args_slice)
	strings.write_string(&sb, `,"State":{"Status":`)
	write_json_str(&sb, c.status)
	fmt.sbprintf(
		&sb,
		`,"Running":%s,"Paused":false,"Restarting":false,"OOMKilled":false,"Dead":false,"Pid":%d,"ExitCode":%d,"Error":"","StartedAt":`,
		"true" if is_running else "false",
		c.pid if (is_running && cfg.expose_sensitive) else 0,
		c.exit_code,
	)
	write_json_str(&sb, started_iso)
	strings.write_string(&sb, `,"FinishedAt":`)
	write_json_str(&sb, finished_iso)
	if len(c.health.status) > 0 {
		strings.write_string(&sb, `,"Health":{"Status":`)
		write_json_str(&sb, c.health.status)
		fmt.sbprintf(&sb, `,"FailingStreak":%d,"Log":[`, c.health.failing_streak)
		for entry, li in c.health.log {
			if li > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"Start":`)
			write_json_str(&sb, entry.start)
			strings.write_string(&sb, `,"End":`)
			write_json_str(&sb, entry.end)
			fmt.sbprintf(&sb, `,"ExitCode":%d,"Output":`, entry.exit_code)
			write_json_str(&sb, entry.output)
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, `]}`)
	}
	strings.write_string(&sb, `},"Image":`)
	write_json_str(&sb, c.image)
	strings.write_string(&sb, `,"Name":`)
	write_json_str(&sb, slash_name)
	eff_plat := c.platform if len(c.platform) > 0 else "linux/arm64"
	eff_arch := c.architecture if len(c.architecture) > 0 else "arm64"
	fmt.sbprintf(&sb, `,"RestartCount":%d,"Driver":"apfs-clonefile","Platform":`, c.restart_count)
	write_json_str(&sb, eff_plat)
	strings.write_string(&sb, `,"Architecture":`)
	write_json_str(&sb, eff_arch)
	strings.write_string(&sb, `,"Mounts":`)
	write_mounts_array(&sb, c.mounts, cfg.expose_sensitive)

	eff_hostname := c.hostname if len(c.hostname) > 0 else c.id
	strings.write_string(&sb, `,"Config":{"Hostname":`)
	write_json_str(&sb, eff_hostname)
	strings.write_string(&sb, `,"Domainname":"","User":`)
	write_json_str(&sb, c.user)
	strings.write_string(&sb, `,"AttachStdin":false,"AttachStdout":true,"AttachStderr":true,"ExposedPorts":{`)
	for pb, i in parsed_ports {
		if i > 0 do strings.write_byte(&sb, ',')
		pk := fmt.aprintf("%d/%s", pb.container_port, pb.proto, allocator = allocator)
		write_json_str(&sb, pk)
		delete(pk, allocator)
		strings.write_string(&sb, `:{}`)
	}
	strings.write_byte(&sb, '}')
	fmt.sbprintf(&sb, `,"Tty":%s,"OpenStdin":%s,"Env":`, "true" if c.tty else "false", "true" if c.interactive else "false")
	write_json_str_array(&sb, c.env if cfg.expose_sensitive else nil)
	strings.write_string(&sb, `,"Cmd":`)
	write_json_str_array(&sb, cmd_parts)
	strings.write_string(&sb, `,"Image":`)
	write_json_str(&sb, c.image)
	strings.write_string(&sb, `,"WorkingDir":`)
	write_json_str(&sb, c.workdir)
	strings.write_string(&sb, `,"Entrypoint":`)
	if c.has_entrypoint && len(c.entrypoint) > 0 {
		ep_arr := [1]string{c.entrypoint}
		write_json_str_array(&sb, ep_arr[:])
	} else {
		strings.write_string(&sb, "null")
	}
	strings.write_string(&sb, `,"Labels":`)
	write_json_labels(&sb, c.labels)
	strings.write_byte(&sb, '}')

	eff_vcpus := c.vcpus if c.vcpus > 0 else 1
	strings.write_string(&sb, `,"HostConfig":{"NetworkMode":`)
	write_json_str(&sb, ep.net_name)
	strings.write_string(&sb, `,"PortBindings":{`)
	for pb, i in parsed_ports {
		if i > 0 do strings.write_byte(&sb, ',')
		pk := fmt.aprintf("%d/%s", pb.container_port, pb.proto, allocator = allocator)
		hp := fmt.aprintf("%d", pb.host_port, allocator = allocator)
		write_json_str(&sb, pk)
		strings.write_string(&sb, `:[{"HostIp":`)
		write_json_str(&sb, pb.host_ip)
		strings.write_string(&sb, `,"HostPort":`)
		write_json_str(&sb, hp)
		strings.write_string(&sb, `}]`)
		delete(pk, allocator)
		delete(hp, allocator)
	}
	strings.write_string(&sb, `},"RestartPolicy":{"Name":`)
	write_json_str(&sb, c.restart_policy)
	fmt.sbprintf(&sb, `,"MaximumRetryCount":%d`, c.restart_max_retries)
	strings.write_byte(&sb, '}')
	fmt.sbprintf(
		&sb,
		`,"ReadonlyRootfs":%s,"Memory":%d,"NanoCpus":%d,"ExtraHosts":`,
		"true" if c.read_only else "false",
		c.mem_mib * 1024 * 1024,
		u64(eff_vcpus) * 1_000_000_000,
	)
	write_json_str_array(&sb, c.extra_hosts)
	strings.write_string(&sb, `,"CapAdd":`)
	write_json_str_array(&sb, c.cap_add)
	strings.write_string(&sb, `,"CapDrop":`)
	write_json_str_array(&sb, c.cap_drop)
	strings.write_byte(&sb, '}')

	strings.write_string(&sb, `,"NetworkSettings":{"Bridge":"","Ports":{`)
	for pb, i in parsed_ports {
		if i > 0 do strings.write_byte(&sb, ',')
		pk := fmt.aprintf("%d/%s", pb.container_port, pb.proto, allocator = allocator)
		write_json_str(&sb, pk)
		delete(pk, allocator)
		if is_running {
			hp := fmt.aprintf("%d", pb.host_port, allocator = allocator)
			strings.write_string(&sb, `:[{"HostIp":`)
			write_json_str(&sb, pb.host_ip)
			strings.write_string(&sb, `,"HostPort":`)
			write_json_str(&sb, hp)
			strings.write_string(&sb, `}]`)
			delete(hp, allocator)
		} else {
			strings.write_string(&sb, `:null`)
		}
	}
	strings.write_string(&sb, `},"Gateway":`)
	write_json_str(&sb, ep.gateway)
	strings.write_string(&sb, `,"IPAddress":`)
	write_json_str(&sb, ep.ip_addr)
	fmt.sbprintf(&sb, `,"IPPrefixLen":%d,"MacAddress":`, ep.prefix_len if len(ep.ip_addr) > 0 else 0)
	write_json_str(&sb, ep.mac_addr)
	strings.write_string(&sb, `,"Networks":{`)
	write_json_str(&sb, ep.net_name)
	strings.write_byte(&sb, ':')
	write_endpoint_settings(&sb, c.id, ep)
	strings.write_string(&sb, "}}}\n")

	return build_http_response(200, "application/json", sb.buf[:], is_head, req.keep_alive, nil, allocator)
}

@(private)
write_network_resource :: proc(
	sb: ^strings.Builder,
	cfg: Config,
	n: Network_Info,
	running_containers: []Container_Info,
	allocator: mem.Allocator,
) {
	plen := parse_cidr_prefix_len(n.subnet)
	peers := read_network_peers(cfg, n.name, allocator)
	defer destroy_peer_infos(peers, allocator)

	strings.write_string(sb, `{"Name":`)
	write_json_str(sb, n.name)
	strings.write_string(sb, `,"Id":`)
	write_json_str(sb, n.id)
	strings.write_string(sb, `,"Created":`)
	write_json_str(sb, n.created_at)
	strings.write_string(sb, `,"Scope":"local","Driver":`)
	write_json_str(sb, n.driver)
	strings.write_string(sb, `,"EnableIPv6":false,"IPAM":{"Driver":"default","Options":null,"Config":`)
	if len(n.subnet) > 0 {
		strings.write_string(sb, `[{"Subnet":`)
		write_json_str(sb, n.subnet)
		if len(n.gateway) > 0 {
			strings.write_string(sb, `,"Gateway":`)
			write_json_str(sb, n.gateway)
		}
		strings.write_string(sb, `}]`)
	} else {
		strings.write_string(sb, `[]`)
	}
	strings.write_string(sb, `},"Internal":false,"Attachable":true,"Ingress":false,"Containers":{`)

	emitted := 0
	for c in running_containers {
		if docker_network_name(c.network_mode) != n.name {
			continue
		}
		if emitted > 0 do strings.write_byte(sb, ',')
		emitted += 1

		ip_str := ""
		mac_str := ""
		for p in peers {
			if p.id == c.id {
				ip_str = p.ip
				mac_str = p.mac
				break
			}
		}
		if len(ip_str) == 0 {
			ip_str = c.network_ip if len(c.network_ip) > 0 else (BUILTIN_BRIDGE_IP if n.name == "bridge" else "")
		}
		if len(mac_str) == 0 {
			mac_str = c.network_mac if len(c.network_mac) > 0 else (BUILTIN_BRIDGE_MAC if n.name == "bridge" else "")
		}
		cidr := fmt.aprintf("%s/%d", ip_str, plen, allocator = allocator) if len(ip_str) > 0 else strings.clone("", allocator)
		defer delete(cidr, allocator)

		write_json_str(sb, c.id)
		strings.write_string(sb, `:{"Name":`)
		write_json_str(sb, c.name)
		strings.write_string(sb, `,"EndpointID":`)
		write_json_str(sb, c.id)
		strings.write_string(sb, `,"MacAddress":`)
		write_json_str(sb, mac_str)
		strings.write_string(sb, `,"IPv4Address":`)
		write_json_str(sb, cidr)
		strings.write_string(sb, `,"IPv6Address":""}`)
	}

	strings.write_string(sb, `},"Options":{},"Labels":`)
	write_json_labels(sb, n.labels)
	strings.write_byte(sb, '}')
}

@(private)
network_matches_filters :: proc(n: Network_Info, fs: Filter_Set) -> bool {
	if len(fs.entries) == 0 do return true
	if vals, has := filter_values(fs, "name"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if strings.contains(n.name, v) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "id"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if strings.has_prefix(n.id, v) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "driver"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if n.driver == v {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "type"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if (v == "builtin" && n.builtin) || (v == "custom" && !n.builtin) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "label"); has && len(vals) > 0 {
		for v in vals {
			if !labels_match_spec(n.labels, v) do return false
		}
	}
	return true
}

@(private)
handle_networks_list :: proc(cfg: Config, req: HTTP_Request, allocator: mem.Allocator) -> []u8 {
	is_head := req.method == "HEAD"
	params := parse_query_params(req.query, allocator)
	defer destroy_query_params(params, allocator)

	fs: Filter_Set
	defer destroy_filter_set(&fs, allocator)
	if fraw, has_f := query_get(params, "filters"); has_f && len(fraw) > 0 {
		parsed, fok := parse_filters_json(fraw, allocator)
		if !fok {
			return json_error_response(400, "invalid filters JSON", is_head, req.keep_alive, allocator)
		}
		fs = parsed
	}

	nets := read_networks(cfg, allocator)
	defer destroy_network_infos(nets, allocator)
	running := read_containers(cfg, false, allocator)
	defer destroy_container_infos(running, allocator)

	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	emitted := 0
	for n in nets {
		if !network_matches_filters(n, fs) do continue
		if emitted > 0 do strings.write_byte(&sb, ',')
		emitted += 1
		write_network_resource(&sb, cfg, n, running, allocator)
	}
	strings.write_string(&sb, "]\n")
	return build_http_response(200, "application/json", sb.buf[:], is_head, req.keep_alive, nil, allocator)
}

@(private)
handle_network_inspect :: proc(cfg: Config, req: HTTP_Request, query: string, allocator: mem.Allocator) -> []u8 {
	is_head := req.method == "HEAD"
	nets := read_networks(cfg, allocator)
	defer destroy_network_infos(nets, allocator)

	match_idx := -1
	for n, i in nets {
		if n.name == query || n.id == query {
			match_idx = i
			break
		}
	}
	if match_idx < 0 {
		for n, i in nets {
			if strings.has_prefix(n.id, query) {
				if match_idx >= 0 {
					match_idx = -1
					break
				}
				match_idx = i
			}
		}
	}
	if match_idx < 0 {
		msg := fmt.aprintf("network %s not found", query, allocator = allocator)
		defer delete(msg, allocator)
		return json_error_response(404, msg, is_head, req.keep_alive, allocator)
	}

	running := read_containers(cfg, false, allocator)
	defer destroy_container_infos(running, allocator)

	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	write_network_resource(&sb, cfg, nets[match_idx], running, allocator)
	strings.write_byte(&sb, '\n')
	return build_http_response(200, "application/json", sb.buf[:], is_head, req.keep_alive, nil, allocator)
}

@(private)
handle_images_list :: proc(cfg: Config, req: HTTP_Request, allocator: mem.Allocator) -> []u8 {
	is_head := req.method == "HEAD"
	imgs := read_images(cfg, allocator)
	defer destroy_image_infos(imgs, allocator)

	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for img, i in imgs {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"Id":`)
		write_json_str(&sb, img.id)
		strings.write_string(&sb, `,"ParentId":"","RepoTags":`)
		write_json_str_array(&sb, img.repo_tags)
		strings.write_string(&sb, `,"RepoDigests":`)
		write_json_str_array(&sb, img.repo_digests)
		fmt.sbprintf(&sb, `,"Created":%d,"Size":%d,"SharedSize":-1,"VirtualSize":%d,"Labels":`, img.created, img.size, img.size)
		write_json_labels(&sb, img.labels)
		strings.write_string(&sb, `,"Containers":-1}`)
	}
	strings.write_string(&sb, "]\n")
	return build_http_response(200, "application/json", sb.buf[:], is_head, req.keep_alive, nil, allocator)
}

capture_container_snaps :: proc(cfg: Config, allocator := context.allocator) -> []Container_Snap {
	recs := read_containers(cfg, true, allocator)
	defer destroy_container_infos(recs, allocator)
	if len(recs) == 0 do return nil
	out := make([]Container_Snap, len(recs), allocator)
	for c, i in recs {
		out[i] = Container_Snap{
			id            = strings.clone(c.id, allocator),
			name          = strings.clone(c.name, allocator),
			image         = strings.clone(c.image, allocator),
			status        = strings.clone(c.status, allocator),
			health_status = strings.clone(c.health.status, allocator),
			exit_code     = c.exit_code,
			created_unix  = c.created_unix,
			finished_unix = c.finished_unix,
			labels        = clone_labels(c.labels, allocator),
		}
	}
	return out
}

diff_container_snaps :: proc(
	prev: []Container_Snap,
	curr: []Container_Snap,
	now_sec: i64,
	now_nano: i64,
	allocator := context.allocator,
) -> []Docker_Event {
	out := make([dynamic]Docker_Event, 0, 4, allocator)

	find_snap :: proc(list: []Container_Snap, id: string) -> int {
		for s, i in list {
			if s.id == id do return i
		}
		return -1
	}

	for c in curr {
		pi := find_snap(prev, c.id)
		if pi < 0 {
			if c.status == "running" {
				append(&out, Docker_Event{
					action    = strings.clone("start", allocator),
					id        = strings.clone(c.id, allocator),
					name      = strings.clone(c.name, allocator),
					image     = strings.clone(c.image, allocator),
					labels    = clone_labels(c.labels, allocator),
					time_sec  = now_sec,
					time_nano = now_nano,
				})
				if c.health_status == "healthy" || c.health_status == "unhealthy" {
					append(&out, Docker_Event{
						action    = fmt.aprintf("health_status: %s", c.health_status, allocator = allocator),
						id        = strings.clone(c.id, allocator),
						name      = strings.clone(c.name, allocator),
						image     = strings.clone(c.image, allocator),
						labels    = clone_labels(c.labels, allocator),
						time_sec  = now_sec,
						time_nano = now_nano,
					})
				}
			}
		} else {
			p := prev[pi]
			if p.status != "running" && c.status == "running" {
				append(&out, Docker_Event{
					action    = strings.clone("start", allocator),
					id        = strings.clone(c.id, allocator),
					name      = strings.clone(c.name, allocator),
					image     = strings.clone(c.image, allocator),
					labels    = clone_labels(c.labels, allocator),
					time_sec  = now_sec,
					time_nano = now_nano,
				})
				if c.health_status == "healthy" || c.health_status == "unhealthy" {
					append(&out, Docker_Event{
						action    = fmt.aprintf("health_status: %s", c.health_status, allocator = allocator),
						id        = strings.clone(c.id, allocator),
						name      = strings.clone(c.name, allocator),
						image     = strings.clone(c.image, allocator),
						labels    = clone_labels(c.labels, allocator),
						time_sec  = now_sec,
						time_nano = now_nano,
					})
				}
			} else if p.status == "running" && c.status == "running" {
				if p.health_status != c.health_status &&
				   (c.health_status == "healthy" || c.health_status == "unhealthy") {
					append(&out, Docker_Event{
						action    = fmt.aprintf("health_status: %s", c.health_status, allocator = allocator),
						id        = strings.clone(c.id, allocator),
						name      = strings.clone(c.name, allocator),
						image     = strings.clone(c.image, allocator),
						labels    = clone_labels(c.labels, allocator),
						time_sec  = now_sec,
						time_nano = now_nano,
					})
				}
			} else if p.status == "running" && c.status == "exited" {
				append(&out, Docker_Event{
					action        = strings.clone("die", allocator),
					id            = strings.clone(c.id, allocator),
					name          = strings.clone(c.name, allocator),
					image         = strings.clone(c.image, allocator),
					exit_code     = c.exit_code,
					has_exit_code = true,
					labels        = clone_labels(c.labels, allocator),
					time_sec      = now_sec,
					time_nano     = now_nano,
				})
				append(&out, Docker_Event{
					action    = strings.clone("stop", allocator),
					id        = strings.clone(c.id, allocator),
					name      = strings.clone(c.name, allocator),
					image     = strings.clone(c.image, allocator),
					labels    = clone_labels(c.labels, allocator),
					time_sec  = now_sec,
					time_nano = now_nano,
				})
			}
		}
	}

	for p in prev {
		if find_snap(curr, p.id) < 0 {
			if p.status == "running" {
				append(&out, Docker_Event{
					action        = strings.clone("die", allocator),
					id            = strings.clone(p.id, allocator),
					name          = strings.clone(p.name, allocator),
					image         = strings.clone(p.image, allocator),
					exit_code     = p.exit_code,
					has_exit_code = true,
					labels        = clone_labels(p.labels, allocator),
					time_sec      = now_sec,
					time_nano     = now_nano,
				})
			}
			append(&out, Docker_Event{
				action    = strings.clone("destroy", allocator),
				id        = strings.clone(p.id, allocator),
				name      = strings.clone(p.name, allocator),
				image     = strings.clone(p.image, allocator),
				labels    = clone_labels(p.labels, allocator),
				time_sec  = now_sec,
				time_nano = now_nano,
			})
		}
	}

	return out[:]
}

event_matches_filters :: proc(ev: Docker_Event, fs: Filter_Set) -> bool {
	if len(fs.entries) == 0 do return true
	if vals, has := filter_values(fs, "type"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if v == "container" {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "event"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if ev.action == v || (v == "health_status" && strings.has_prefix(ev.action, "health_status:")) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "container"); has && len(vals) > 0 {
		matched := false
		for v in vals {
			if ev.id == v || ev.name == v || strings.has_prefix(ev.id, v) {
				matched = true
				break
			}
		}
		if !matched do return false
	}
	if vals, has := filter_values(fs, "label"); has && len(vals) > 0 {
		for v in vals {
			if !labels_match_spec(ev.labels, v) do return false
		}
	}
	return true
}

marshal_event_json :: proc(ev: Docker_Event, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"status":`)
	write_json_str(&sb, ev.action)
	strings.write_string(&sb, `,"id":`)
	write_json_str(&sb, ev.id)
	strings.write_string(&sb, `,"from":`)
	write_json_str(&sb, ev.image)
	strings.write_string(&sb, `,"Type":"container","Action":`)
	write_json_str(&sb, ev.action)
	strings.write_string(&sb, `,"Actor":{"ID":`)
	write_json_str(&sb, ev.id)
	strings.write_string(&sb, `,"Attributes":{`)
	first := true
	if ev.has_exit_code {
		ec := fmt.aprintf("%d", ev.exit_code, allocator = allocator)
		strings.write_string(&sb, `"exitCode":`)
		write_json_str(&sb, ec)
		delete(ec, allocator)
		first = false
	}
	if !first do strings.write_byte(&sb, ',')
	strings.write_string(&sb, `"image":`)
	write_json_str(&sb, ev.image)
	strings.write_string(&sb, `,"name":`)
	write_json_str(&sb, ev.name)
	for l in ev.labels {
		if l.key == "image" || l.key == "name" || (ev.has_exit_code && l.key == "exitCode") {
			continue
		}
		strings.write_byte(&sb, ',')
		write_json_str(&sb, l.key)
		strings.write_byte(&sb, ':')
		write_json_str(&sb, l.value)
	}
	strings.write_string(&sb, `}},"scope":"local","time":`)
	fmt.sbprintf(&sb, `%d,"timeNano":%d`, ev.time_sec, ev.time_nano)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Main pure HTTP route dispatcher. Returns either a complete HTTP/1.1 response byte slice
// or `is_events=true` with parsed `Events_Options` for chunked streaming on `/events`.
handle_request :: proc(
	cfg: Config,
	req: HTTP_Request,
	allocator := context.allocator,
) -> (resp: []u8, is_events: bool, events_opts: Events_Options) {
	is_head := req.method == "HEAD"

	if req.method == "POST" || req.method == "PUT" || req.method == "DELETE" || req.method == "PATCH" {
		if cfg.read_only {
			return json_error_response(403, "Docker socket is mounted read-only", is_head, req.keep_alive, allocator), false, {}
		}
		return json_error_response(501, "Docker Engine write endpoints are not implemented (dokar provides a read-only API)", is_head, req.keep_alive, allocator), false, {}
	}
	if req.method != "GET" && req.method != "HEAD" {
		return json_error_response(405, "method not allowed", is_head, req.keep_alive, allocator), false, {}
	}

	path := req.path
	if len(path) > 1 && strings.has_suffix(path, "/") {
		path = strings.trim_right(path, "/")
	}

	switch path {
	case "/_ping":
		ping_body := transmute([]u8)string("OK")
		return build_http_response(200, "text/plain; charset=utf-8", ping_body, is_head, req.keep_alive, nil, allocator), false, {}

	case "/version":
		return handle_version(cfg, is_head, req.keep_alive, allocator), false, {}

	case "/info":
		return handle_info(cfg, is_head, req.keep_alive, allocator), false, {}

	case "/containers/json":
		return handle_containers_list(cfg, req, allocator), false, {}

	case "/networks":
		return handle_networks_list(cfg, req, allocator), false, {}

	case "/images/json":
		return handle_images_list(cfg, req, allocator), false, {}

	case "/events":
		params := parse_query_params(req.query, allocator)
		defer destroy_query_params(params, allocator)
		eopts := Events_Options{
			is_head    = is_head,
			keep_alive = req.keep_alive,
		}
		if fraw, has_f := query_get(params, "filters"); has_f && len(fraw) > 0 {
			parsed, fok := parse_filters_json(fraw, allocator)
			if !fok {
				return json_error_response(400, "invalid filters JSON", is_head, req.keep_alive, allocator), false, {}
			}
			eopts.filters = parsed
		}
		if sraw, has_s := query_get(params, "since"); has_s && len(sraw) > 0 {
			if sv, sok := strconv.parse_i64(sraw); sok {
				eopts.since = sv
				eopts.has_since = true
			}
		}
		if uraw, has_u := query_get(params, "until"); has_u && len(uraw) > 0 {
			if uv, uok := strconv.parse_i64(uraw); uok {
				eopts.until = uv
				eopts.has_until = true
			}
		}
		return nil, true, eopts
	}

	if strings.has_prefix(path, "/containers/") && strings.has_suffix(path, "/json") {
		inner := path[len("/containers/") : len(path) - len("/json")]
		if len(inner) > 0 && strings.index_byte(inner, '/') < 0 {
			return handle_container_inspect(cfg, req, inner, allocator), false, {}
		}
	}

	if strings.has_prefix(path, "/networks/") {
		inner := path[len("/networks/"):]
		if len(inner) > 0 && strings.index_byte(inner, '/') < 0 {
			return handle_network_inspect(cfg, req, inner, allocator), false, {}
		}
	}

	return json_error_response(404, "page not found", is_head, req.keep_alive, allocator), false, {}
}
