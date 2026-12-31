package dokar

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "oci"

// =============================================================================
// Docker Compose Model, Parser, Dependency Graph & Argv Translation
// =============================================================================

COMPOSE_DEFAULT_FILES :: [4]string{
	"compose.yaml",
	"compose.yml",
	"docker-compose.yaml",
	"docker-compose.yml",
}

Compose_KV :: struct {
	key:       string,
	value:     string,
	has_value: bool,
}

Compose_Build :: struct {
	has_build:   bool,
	context_dir: string,
	dockerfile:  string,
	target:      string,
	args:        [dynamic]Compose_KV,
}

Compose_Port :: struct {
	host_ip:   string,
	published: string,
	target:    u16,
	protocol:  string, // "tcp" or "udp"
}

Compose_Mount_Type :: enum {
	Bind,
	Volume,
	Tmpfs,
}

Compose_Volume_Mount :: struct {
	mount_type:   Compose_Mount_Type,
	source:       string, // Resolved absolute host path (Bind) or resolved volume name (Volume)
	volume_key:   string, // Original volume key from compose file (for named volumes)
	target:       string,
	read_only:    bool,
	is_anonymous: bool,
}

Compose_Service_Network :: struct {
	key:           string,
	resolved_name: string,
	aliases:       [dynamic]string,
}

Compose_Depends_On :: struct {
	service:   string,
	condition: string, // "service_started", "service_healthy", "service_completed_successfully"
	required:  bool,
}

Compose_Healthcheck :: struct {
	has_healthcheck: bool,
	disabled:        bool,
	test:            [dynamic]string,
	interval:        string,
	timeout:         string,
	retries:         int,
	start_period:    string,
	start_interval:  string,
}

Compose_Network_Def :: struct {
	key:           string,
	name:          string, // Explicit override name, if any
	resolved_name: string,
	external:      bool,
	driver:        string,
	internal:      bool,
}

Compose_Volume_Def :: struct {
	key:           string,
	name:          string, // Explicit override name, if any
	resolved_name: string,
	external:      bool,
	driver:        string,
}

Compose_Service :: struct {
	name:           string,
	image:          string,
	build:          Compose_Build,
	container_name: string,
	command:        [dynamic]string,
	has_command:    bool,
	entrypoint:     [dynamic]string,
	has_entrypoint: bool,
	working_dir:    string,
	user:           string,
	hostname:       string,
	environment:    [dynamic]Compose_KV,
	env_files:      [dynamic]string,
	ports:          [dynamic]Compose_Port,
	volumes:        [dynamic]Compose_Volume_Mount,
	tmpfs:          [dynamic]string,
	extra_hosts:    [dynamic]string,
	cap_add:        [dynamic]string,
	cap_drop:       [dynamic]string,
	networks:       [dynamic]Compose_Service_Network,
	network_mode:   string,
	depends_on:     [dynamic]Compose_Depends_On,
	restart:        string,
	stdin_open:     bool,
	tty:            bool,
	read_only:      bool,
	init:           bool,
	labels:         [dynamic]Compose_KV,
	cpus:           string,
	mem_limit:      string,
	profiles:       [dynamic]string,
	platform:       string,
	pull_policy:    string,
	healthcheck:    Compose_Healthcheck,
}

Compose_Project :: struct {
	name:                     string,
	project_dir:              string,
	dotenv_compose_profiles:  string,
	compose_files:            [dynamic]string,
	services:                 [dynamic]Compose_Service,
	networks:                 [dynamic]Compose_Network_Def,
	volumes:                  [dynamic]Compose_Volume_Def,
	uses_default_network:     bool,
	default_network_name:     string,
	default_network_external: bool,
}

Compose_Run_Capabilities :: struct {
	custom_network:     bool,
	network_alias_flag: bool,
	restart_flag:       bool,
	add_host_flag:      bool,
	tmpfs_flag:         bool,
	cap_add_flag:       bool,
	cap_drop_flag:      bool,
	build_cli:          bool,
	network_cli:        bool,
}

COMPOSE_FULL_CAPABILITIES :: Compose_Run_Capabilities{
	custom_network     = true,
	network_alias_flag = true,
	restart_flag       = true,
	add_host_flag      = true,
	tmpfs_flag         = true,
	cap_add_flag       = true,
	cap_drop_flag      = true,
	build_cli          = true,
	network_cli        = true,
}

destroy_compose_kv_list :: proc(kvs: ^[dynamic]Compose_KV, allocator := context.allocator) {
	for kv in kvs^ {
		delete(kv.key, allocator)
		delete(kv.value, allocator)
	}
	delete(kvs^)
	kvs^ = nil
}

destroy_compose_string_list :: proc(list: ^[dynamic]string, allocator := context.allocator) {
	for s in list^ {
		delete(s, allocator)
	}
	delete(list^)
	list^ = nil
}

destroy_compose_service :: proc(svc: ^Compose_Service, allocator := context.allocator) {
	delete(svc.name, allocator)
	delete(svc.image, allocator)
	delete(svc.build.context_dir, allocator)
	delete(svc.build.dockerfile, allocator)
	delete(svc.build.target, allocator)
	destroy_compose_kv_list(&svc.build.args, allocator)
	delete(svc.container_name, allocator)
	destroy_compose_string_list(&svc.command, allocator)
	destroy_compose_string_list(&svc.entrypoint, allocator)
	delete(svc.working_dir, allocator)
	delete(svc.user, allocator)
	delete(svc.hostname, allocator)
	destroy_compose_kv_list(&svc.environment, allocator)
	destroy_compose_string_list(&svc.env_files, allocator)
	for p in svc.ports {
		delete(p.host_ip, allocator)
		delete(p.published, allocator)
		delete(p.protocol, allocator)
	}
	delete(svc.ports)
	for v in svc.volumes {
		delete(v.source, allocator)
		delete(v.volume_key, allocator)
		delete(v.target, allocator)
	}
	delete(svc.volumes)
	destroy_compose_string_list(&svc.tmpfs, allocator)
	destroy_compose_string_list(&svc.extra_hosts, allocator)
	destroy_compose_string_list(&svc.cap_add, allocator)
	destroy_compose_string_list(&svc.cap_drop, allocator)
	for &n in svc.networks {
		delete(n.key, allocator)
		delete(n.resolved_name, allocator)
		destroy_compose_string_list(&n.aliases, allocator)
	}
	delete(svc.networks)
	delete(svc.network_mode, allocator)
	for d in svc.depends_on {
		delete(d.service, allocator)
		delete(d.condition, allocator)
	}
	delete(svc.depends_on)
	delete(svc.restart, allocator)
	destroy_compose_kv_list(&svc.labels, allocator)
	delete(svc.cpus, allocator)
	delete(svc.mem_limit, allocator)
	destroy_compose_string_list(&svc.profiles, allocator)
	delete(svc.platform, allocator)
	delete(svc.pull_policy, allocator)
	destroy_compose_string_list(&svc.healthcheck.test, allocator)
	delete(svc.healthcheck.interval, allocator)
	delete(svc.healthcheck.timeout, allocator)
	delete(svc.healthcheck.start_period, allocator)
	delete(svc.healthcheck.start_interval, allocator)
	svc^ = {}
}

destroy_compose_project :: proc(proj: ^Compose_Project, allocator := context.allocator) {
	delete(proj.name, allocator)
	delete(proj.project_dir, allocator)
	delete(proj.dotenv_compose_profiles, allocator)
	destroy_compose_string_list(&proj.compose_files, allocator)
	for &s in proj.services {
		destroy_compose_service(&s, allocator)
	}
	delete(proj.services)
	for n in proj.networks {
		delete(n.key, allocator)
		delete(n.name, allocator)
		delete(n.resolved_name, allocator)
		delete(n.driver, allocator)
	}
	delete(proj.networks)
	for v in proj.volumes {
		delete(v.key, allocator)
		delete(v.name, allocator)
		delete(v.resolved_name, allocator)
		delete(v.driver, allocator)
	}
	delete(proj.volumes)
	delete(proj.default_network_name, allocator)
	proj^ = {}
}

@(private)
compose_has_control_chars :: proc(s: string) -> bool {
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch < 0x20 || ch == 0x7f {
			return true
		}
	}
	return false
}

@(private)
compose_is_safe_field :: proc(s: string) -> bool {
	if len(s) == 0 || s[0] == '-' || compose_has_control_chars(s) {
		return false
	}
	return true
}

@(private)
compose_is_valid_image_ref :: proc(image: string) -> bool {
	if !compose_is_safe_field(image) || is_rootfs_image_path(image) {
		return false
	}
	parsed, err := oci.parse_image_ref(image, context.temp_allocator)
	if err != .None {
		return false
	}
	oci.destroy_image_ref(&parsed, context.temp_allocator)
	return true
}

// Sanitizes a project name per Docker Compose rules:
// lowercase ASCII letters, digits, '_', '-'; must start with alphanumeric.
sanitize_compose_project_name :: proc(raw: string, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	for i := 0; i < len(raw); i += 1 {
		ch := raw[i]
		if ch >= 'A' && ch <= 'Z' {
			ch = ch - 'A' + 'a'
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
			strings.write_byte(&sb, ch)
		}
	}
	s := strings.to_string(sb)
	start := 0
	for start < len(s) {
		ch := s[start]
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') {
			break
		}
		start += 1
	}
	if start >= len(s) {
		delete(s, allocator)
		return strings.clone("dokar", allocator)
	}
	if start > 0 {
		trimmed := strings.clone(s[start:], allocator)
		delete(s, allocator)
		return trimmed
	}
	return s
}

// Auto-discovers the first compose file in `dir` in Docker Compose canonical order.
discover_compose_file :: proc(dir: string, allocator := context.allocator) -> (path: string, found: bool) {
	for name in COMPOSE_DEFAULT_FILES {
		cand := join_dir_file(dir, name, allocator)
		if os.is_file(cand) {
			return cand, true
		}
		delete(cand, allocator)
	}
	return "", false
}

// Splits a shell-style command string into argv words, respecting single/double quotes and backslashes.
split_compose_shell_words :: proc(cmd: string, allocator := context.allocator) -> [dynamic]string {
	words := make([dynamic]string, 0, 4, allocator)
	trimmed := strings.trim_space(cmd)
	if len(trimmed) == 0 {
		return words
	}

	cur := strings.builder_make(allocator)
	defer strings.builder_destroy(&cur)
	in_token := false
	in_single := false
	in_double := false

	i := 0
	for i < len(trimmed) {
		ch := trimmed[i]
		if in_single {
			if ch == '\'' {
				in_single = false
			} else {
				strings.write_byte(&cur, ch)
			}
			i += 1
			continue
		}
		if in_double {
			if ch == '\\' && i + 1 < len(trimmed) {
				next := trimmed[i + 1]
				if next == '"' || next == '\\' || next == '$' || next == '`' {
					strings.write_byte(&cur, next)
					i += 2
					continue
				}
			}
			if ch == '"' {
				in_double = false
			} else {
				strings.write_byte(&cur, ch)
			}
			i += 1
			continue
		}
		if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
			if in_token {
				append(&words, strings.clone(strings.to_string(cur), allocator))
				strings.builder_reset(&cur)
				in_token = false
			}
			i += 1
			continue
		}
		in_token = true
		if ch == '\'' {
			in_single = true
			i += 1
		} else if ch == '"' {
			in_double = true
			i += 1
		} else if ch == '\\' && i + 1 < len(trimmed) {
			strings.write_byte(&cur, trimmed[i + 1])
			i += 2
		} else {
			strings.write_byte(&cur, ch)
			i += 1
		}
	}
	if in_token {
		append(&words, strings.clone(strings.to_string(cur), allocator))
	}
	return words
}

// Normalizes Compose memory specifications (e.g. "256m", "1g", "512mb", "512MiB", "268435456")
// into `dokar run --memory` syntax (MiB with 'm' suffix, minimum 32m).
normalize_compose_memory :: proc(raw: string, allocator := context.allocator) -> (out: string, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return "", false
	}
	lower := strings.to_lower(s, context.temp_allocator)
	defer delete(lower, context.temp_allocator)

	num_part := lower
	unit := "b"
	if strings.has_suffix(lower, "gib") {
		num_part = lower[:len(lower) - 3]
		unit = "g"
	} else if strings.has_suffix(lower, "gb") {
		num_part = lower[:len(lower) - 2]
		unit = "g"
	} else if strings.has_suffix(lower, "g") {
		num_part = lower[:len(lower) - 1]
		unit = "g"
	} else if strings.has_suffix(lower, "mib") {
		num_part = lower[:len(lower) - 3]
		unit = "m"
	} else if strings.has_suffix(lower, "mb") {
		num_part = lower[:len(lower) - 2]
		unit = "m"
	} else if strings.has_suffix(lower, "m") {
		num_part = lower[:len(lower) - 1]
		unit = "m"
	} else if strings.has_suffix(lower, "kib") {
		num_part = lower[:len(lower) - 3]
		unit = "k"
	} else if strings.has_suffix(lower, "kb") {
		num_part = lower[:len(lower) - 2]
		unit = "k"
	} else if strings.has_suffix(lower, "k") {
		num_part = lower[:len(lower) - 1]
		unit = "k"
	} else if strings.has_suffix(lower, "b") {
		num_part = lower[:len(lower) - 1]
		unit = "b"
	}

	val_f, fok := strconv.parse_f64(strings.trim_space(num_part))
	if !fok || val_f <= 0 {
		return "", false
	}

	mib: u64 = 0
	switch unit {
	case "g":
		mib = u64(val_f * 1024.0 + 0.5)
	case "m":
		mib = u64(val_f + 0.5)
	case "k":
		mib = u64((val_f + 1023.0) / 1024.0)
	case "b":
		mib = u64((val_f + 1048575.0) / 1048576.0)
	}
	if mib < 32 {
		mib = 32
	}
	return fmt.aprintf("%dm", mib, allocator = allocator), true
}

// Parses short port syntax: [[ip:][published]:]target[/tcp|/udp]
parse_compose_short_port :: proc(
	raw: string,
	allocator := context.allocator,
) -> (
	port: Compose_Port,
	err_msg: string,
	ok: bool,
) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return {}, strings.clone("empty port specification", allocator), false
	}

	proto := "tcp"
	main_part := s
	if slash := strings.last_index_byte(s, '/'); slash >= 0 {
		p := strings.to_lower(strings.trim_space(s[slash + 1:]), context.temp_allocator)
		defer delete(p, context.temp_allocator)
		if p != "tcp" && p != "udp" {
			return {}, fmt.aprintf("unsupported port protocol '%s' in '%s'", p, raw, allocator = allocator), false
		}
		proto = "udp" if p == "udp" else "tcp"
		main_part = s[:slash]
	}

	// Split on ':' (up to 3 segments: [ip]:[published]:target)
	parts: [3]string
	nparts := 0
	rem := main_part
	for {
		if nparts >= 3 {
			return {}, fmt.aprintf("invalid port specification '%s': too many ':' segments", raw, allocator = allocator), false
		}
		colon := strings.index_byte(rem, ':')
		if colon < 0 {
			parts[nparts] = rem
			nparts += 1
			break
		}
		parts[nparts] = rem[:colon]
		nparts += 1
		rem = rem[colon + 1:]
	}

	host_ip := ""
	published := ""
	target_str := ""
	switch nparts {
	case 1:
		target_str = parts[0]
	case 2:
		published = parts[0]
		target_str = parts[1]
	case 3:
		host_ip = parts[0]
		published = parts[1]
		target_str = parts[2]
	}

	target_u, tok := strconv.parse_u64(strings.trim_space(target_str))
	if !tok || target_u == 0 || target_u > 65535 {
		return {}, fmt.aprintf("invalid target port '%s' in '%s'", target_str, raw, allocator = allocator), false
	}
	if len(published) > 0 {
		pub_u, pok := strconv.parse_u64(strings.trim_space(published))
		if !pok || pub_u > 65535 {
			return {}, fmt.aprintf("invalid published port '%s' in '%s'", published, raw, allocator = allocator), false
		}
	}

	return Compose_Port{
		host_ip   = strings.clone(strings.trim_space(host_ip), allocator),
		published = strings.clone(strings.trim_space(published), allocator),
		target    = u16(target_u),
		protocol  = strings.clone(proto, allocator),
	}, "", true
}

format_compose_port_spec :: proc(p: Compose_Port, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	if len(p.host_ip) > 0 {
		strings.write_string(&sb, p.host_ip)
		strings.write_byte(&sb, ':')
		if len(p.published) > 0 {
			strings.write_string(&sb, p.published)
		} else {
			strings.write_byte(&sb, '0')
		}
		strings.write_byte(&sb, ':')
	} else if len(p.published) > 0 {
		strings.write_string(&sb, p.published)
		strings.write_byte(&sb, ':')
	}
	fmt.sbprintf(&sb, "%d", p.target)
	if p.protocol == "udp" {
		strings.write_string(&sb, "/udp")
	}
	return strings.to_string(sb)
}

@(private = "file")
upsert_compose_kv :: proc(list: ^[dynamic]Compose_KV, key: string, val: string, has_val: bool, allocator := context.allocator) {
	for &item in list^ {
		if item.key == key {
			delete(item.value, allocator)
			item.value = strings.clone(val, allocator)
			item.has_value = has_val
			return
		}
	}
	append(list, Compose_KV{
		key       = strings.clone(key, allocator),
		value     = strings.clone(val, allocator),
		has_value = has_val,
	})
}

@(private = "file")
resolve_compose_rel_path :: proc(raw: string, base_dir: string, allocator := context.allocator) -> string {
	if len(raw) == 0 {
		return strings.clone(base_dir, allocator)
	}
	if raw[0] == '/' || raw[0] == '~' {
		resolved, _, rok := resolve_host_bind_path(raw, base_dir, allocator)
		if rok {
			return resolved
		}
		return strings.clone(raw, allocator)
	}
	joined := join_dir_file(base_dir, raw, allocator)
	defer delete(joined, allocator)
	cleaned, cerr := filepath.clean(joined, allocator)
	if cerr != nil {
		return strings.clone(joined, allocator)
	}
	return cleaned
}

@(private = "file")
compose_find_service_idx :: proc(proj: ^Compose_Project, name: string) -> int {
	for s, i in proj.services {
		if s.name == name {
			return i
		}
	}
	return -1
}

compose_find_service :: proc(proj: ^Compose_Project, name: string) -> (^Compose_Service, bool) {
	idx := compose_find_service_idx(proj, name)
	if idx < 0 {
		return nil, false
	}
	return &proj.services[idx], true
}

@(private = "file")
compose_find_network_def :: proc(proj: ^Compose_Project, key: string) -> (^Compose_Network_Def, bool) {
	for &n in proj.networks {
		if n.key == key {
			return &n, true
		}
	}
	return nil, false
}

@(private = "file")
compose_find_volume_def :: proc(proj: ^Compose_Project, key: string) -> (^Compose_Volume_Def, bool) {
	for &v in proj.volumes {
		if v.key == key {
			return &v, true
		}
	}
	return nil, false
}

@(private = "file")
parse_compose_kv_node :: proc(node: ^Yaml_Node, out: ^[dynamic]Compose_KV, allocator := context.allocator) -> (err_msg: string, ok: bool) {
	if node == nil || node.kind == .Null {
		return "", true
	}
	if node.kind == .Mapping {
		for entry in node.entries {
			if entry.value.kind == .Null {
				upsert_compose_kv(out, entry.key, "", false, allocator)
			} else if entry.value.kind == .Scalar {
				upsert_compose_kv(out, entry.key, entry.value.scalar, true, allocator)
			}
		}
		return "", true
	}
	if node.kind == .Sequence {
		for item in node.items {
			if item.kind != .Scalar {
				continue
			}
			s := item.scalar
			if eq := strings.index_byte(s, '='); eq >= 0 {
				upsert_compose_kv(out, s[:eq], s[eq + 1:], true, allocator)
			} else if len(s) > 0 {
				upsert_compose_kv(out, s, "", false, allocator)
			}
		}
		return "", true
	}
	return strings.clone("expected mapping or sequence for key-value list", allocator), false
}

@(private = "file")
parse_compose_string_or_list :: proc(node: ^Yaml_Node, out: ^[dynamic]string, split_shell: bool, allocator := context.allocator) -> bool {
	if node == nil || node.kind == .Null {
		return false
	}
	if node.kind == .Scalar {
		if split_shell {
			if len(strings.trim_space(node.scalar)) == 0 {
				return false
			}
			words := split_compose_shell_words(node.scalar, allocator)
			for w in words {
				append(out, w)
			}
			delete(words)
			return len(out^) > 0
		}
		append(out, strings.clone(node.scalar, allocator))
		return true
	}
	if node.kind == .Sequence {
		for item in node.items {
			if item.kind == .Scalar {
				append(out, strings.clone(item.scalar, allocator))
			}
		}
		return true
	}
	return false
}

@(private = "file")
parse_compose_service_volume :: proc(
	item: ^Yaml_Node,
	compose_dir: string,
	svc: ^Compose_Service,
	allocator := context.allocator,
) -> (err_msg: string, ok: bool) {
	if item.kind == .Scalar {
		spec := strings.trim_space(item.scalar)
		if len(spec) == 0 {
			return "", true
		}
		bm, berr, bok := parse_volume_spec(spec, compose_dir, allocator)
		if !bok {
			return berr, false
		}
		defer destroy_bind_mount(&bm, allocator)
		switch bm.kind {
		case .Bind, .Docker_Sock:
			append(&svc.volumes, Compose_Volume_Mount{
				mount_type = .Bind,
				source     = strings.clone(bm.host_path, allocator),
				target     = strings.clone(bm.guest_path, allocator),
				read_only  = bm.read_only,
			})
		case .Volume:
			append(&svc.volumes, Compose_Volume_Mount{
				mount_type   = .Volume,
				source       = strings.clone(bm.volume_name, allocator),
				volume_key   = strings.clone(bm.volume_name, allocator),
				target       = strings.clone(bm.guest_path, allocator),
				read_only    = bm.read_only,
				is_anonymous = bm.is_anonymous,
			})
		}
		return "", true
	}
	if item.kind == .Mapping {
		mtype_str := ""
		if n, has := yaml_map_get(item, "type"); has && n.kind == .Scalar {
			mtype_str = n.scalar
		}
		src_str := ""
		if n, has := yaml_map_get(item, "source"); has && n.kind == .Scalar {
			src_str = n.scalar
		} else if n2, has2 := yaml_map_get(item, "src"); has2 && n2.kind == .Scalar {
			src_str = n2.scalar
		}
		dst_str := ""
		if n, has := yaml_map_get(item, "target"); has && n.kind == .Scalar {
			dst_str = n.scalar
		} else if n2, has2 := yaml_map_get(item, "dst"); has2 && n2.kind == .Scalar {
			dst_str = n2.scalar
		} else if n3, has3 := yaml_map_get(item, "destination"); has3 && n3.kind == .Scalar {
			dst_str = n3.scalar
		}
		if len(dst_str) == 0 || dst_str[0] != '/' {
			return fmt.aprintf("invalid long-syntax volume: 'target' must be an absolute path, got '%s'", dst_str, allocator = allocator), false
		}
		ro := false
		if n, has := yaml_map_get(item, "read_only"); has {
			if b, bok := yaml_node_as_bool(n^); bok {
				ro = b
			}
		}
		if mtype_str == "tmpfs" {
			tmpfs_spec := strings.clone(dst_str, allocator)
			if tn, has_tn := yaml_map_get(item, "tmpfs"); has_tn && tn.kind == .Mapping {
				if sn, has_sn := yaml_map_get(tn, "size"); has_sn && sn.kind == .Scalar && len(sn.scalar) > 0 {
					delete(tmpfs_spec, allocator)
					tmpfs_spec = fmt.aprintf("%s:size=%s", dst_str, sn.scalar, allocator = allocator)
				}
			}
			append(&svc.tmpfs, tmpfs_spec)
			return "", true
		}
		is_bind := mtype_str == "bind" || (len(mtype_str) == 0 && is_bind_mount_host_path(src_str))
		if is_bind {
			if len(src_str) == 0 {
				return strings.clone("bind volume mount requires 'source'", allocator), false
			}
			resolved := resolve_compose_rel_path(src_str, compose_dir, allocator)
			cleaned_dst, derr := filepath.clean(dst_str, allocator)
			if derr != nil {
				cleaned_dst = strings.clone(dst_str, allocator)
			}
			append(&svc.volumes, Compose_Volume_Mount{
				mount_type = .Bind,
				source     = resolved,
				target     = cleaned_dst,
				read_only  = ro,
			})
			return "", true
		}
		cleaned_dst, derr := filepath.clean(dst_str, allocator)
		if derr != nil {
			cleaned_dst = strings.clone(dst_str, allocator)
		}
		if len(src_str) > 0 && !compose_is_safe_field(src_str) {
			delete(cleaned_dst, allocator)
			return fmt.aprintf("invalid volume name '%s'", src_str, allocator = allocator), false
		}
		append(&svc.volumes, Compose_Volume_Mount{
			mount_type   = .Volume,
			source       = strings.clone(src_str, allocator),
			volume_key   = strings.clone(src_str, allocator),
			target       = cleaned_dst,
			read_only    = ro,
			is_anonymous = len(src_str) == 0,
		})
		return "", true
	}
	return strings.clone("invalid volume entry (expected string or mapping)", allocator), false
}

@(private = "file")
parse_compose_service_port :: proc(
	item: ^Yaml_Node,
	svc: ^Compose_Service,
	allocator := context.allocator,
) -> (err_msg: string, ok: bool) {
	if item.kind == .Scalar {
		p, perr, pok := parse_compose_short_port(item.scalar, allocator)
		if !pok {
			return perr, false
		}
		append(&svc.ports, p)
		return "", true
	}
	if item.kind == .Mapping {
		tn, has_t := yaml_map_get(item, "target")
		if !has_t || tn.kind != .Scalar {
			return strings.clone("long-syntax port requires 'target'", allocator), false
		}
		target_u, tok := strconv.parse_u64(strings.trim_space(tn.scalar))
		if !tok || target_u == 0 || target_u > 65535 {
			return fmt.aprintf("invalid long-syntax port target '%s'", tn.scalar, allocator = allocator), false
		}
		published := ""
		if pn, has_p := yaml_map_get(item, "published"); has_p && pn.kind == .Scalar {
			published = strings.trim_space(pn.scalar)
		}
		host_ip := ""
		if hn, has_h := yaml_map_get(item, "host_ip"); has_h && hn.kind == .Scalar {
			host_ip = strings.trim_space(hn.scalar)
		}
		proto := "tcp"
		if prn, has_pr := yaml_map_get(item, "protocol"); has_pr && prn.kind == .Scalar {
			low := strings.to_lower(strings.trim_space(prn.scalar), context.temp_allocator)
			defer delete(low, context.temp_allocator)
			if low != "tcp" && low != "udp" {
				return fmt.aprintf("unsupported port protocol '%s'", prn.scalar, allocator = allocator), false
			}
			proto = "udp" if low == "udp" else "tcp"
		}
		append(&svc.ports, Compose_Port{
			host_ip   = strings.clone(host_ip, allocator),
			published = strings.clone(published, allocator),
			target    = u16(target_u),
			protocol  = strings.clone(proto, allocator),
		})
		return "", true
	}
	return strings.clone("invalid port entry (expected string, number, or mapping)", allocator), false
}

@(private = "file")
parse_compose_service_node :: proc(
	svc: ^Compose_Service,
	node: ^Yaml_Node,
	compose_dir: string,
	allocator := context.allocator,
) -> (err_msg: string, ok: bool) {
	if node.kind != .Mapping {
		return fmt.aprintf("service '%s' must be a YAML mapping", svc.name, allocator = allocator), false
	}

	for &entry in node.entries {
		k := entry.key
		v := &entry.value
		switch k {
		case "image":
			if v.kind == .Scalar {
				if len(v.scalar) > 0 && !compose_is_valid_image_ref(v.scalar) {
					return fmt.aprintf("service '%s': invalid image reference '%s'", svc.name, v.scalar, allocator = allocator), false
				}
				delete(svc.image, allocator)
				svc.image = strings.clone(v.scalar, allocator)
			}
		case "container_name":
			if v.kind == .Scalar {
				if len(v.scalar) > 0 && (!compose_is_safe_field(v.scalar) || !is_valid_container_name(v.scalar)) {
					return fmt.aprintf("service '%s': invalid container_name '%s'", svc.name, v.scalar, allocator = allocator), false
				}
				delete(svc.container_name, allocator)
				svc.container_name = strings.clone(v.scalar, allocator)
			}
		case "build":
			if v.kind == .Scalar {
				if !compose_is_safe_field(v.scalar) {
					return fmt.aprintf("service '%s': invalid build context '%s'", svc.name, v.scalar, allocator = allocator), false
				}
				delete(svc.build.context_dir, allocator)
				svc.build.context_dir = resolve_compose_rel_path(v.scalar, compose_dir, allocator)
				if !compose_is_safe_field(svc.build.context_dir) {
					return fmt.aprintf("service '%s': invalid resolved build context '%s'", svc.name, svc.build.context_dir, allocator = allocator), false
				}
				svc.build.has_build = true
			} else if v.kind == .Mapping {
				svc.build.has_build = true
				if cn, has_c := yaml_map_get(v, "context"); has_c && cn.kind == .Scalar {
					if !compose_is_safe_field(cn.scalar) {
						return fmt.aprintf("service '%s': invalid build context '%s'", svc.name, cn.scalar, allocator = allocator), false
					}
					delete(svc.build.context_dir, allocator)
					svc.build.context_dir = resolve_compose_rel_path(cn.scalar, compose_dir, allocator)
					if !compose_is_safe_field(svc.build.context_dir) {
						return fmt.aprintf("service '%s': invalid resolved build context '%s'", svc.name, svc.build.context_dir, allocator = allocator), false
					}
				} else if len(svc.build.context_dir) == 0 {
					svc.build.context_dir = strings.clone(compose_dir, allocator)
				}
				if dn, has_d := yaml_map_get(v, "dockerfile"); has_d && dn.kind == .Scalar {
					if len(dn.scalar) > 0 && !compose_is_safe_field(dn.scalar) {
						return fmt.aprintf("service '%s': invalid build dockerfile '%s'", svc.name, dn.scalar, allocator = allocator), false
					}
					delete(svc.build.dockerfile, allocator)
					svc.build.dockerfile = strings.clone(dn.scalar, allocator)
				}
				if tn, has_t := yaml_map_get(v, "target"); has_t && tn.kind == .Scalar {
					if len(tn.scalar) > 0 && !compose_is_safe_field(tn.scalar) {
						return fmt.aprintf("service '%s': invalid build target '%s'", svc.name, tn.scalar, allocator = allocator), false
					}
					delete(svc.build.target, allocator)
					svc.build.target = strings.clone(tn.scalar, allocator)
				}
				if an, has_a := yaml_map_get(v, "args"); has_a {
					if aerr, aok := parse_compose_kv_node(an, &svc.build.args, allocator); !aok {
						return aerr, false
					}
				}
			}
		case "command":
			destroy_compose_string_list(&svc.command, allocator)
			svc.command = make([dynamic]string, 0, 4, allocator)
			if v.kind == .Null || (v.kind == .Scalar && len(strings.trim_space(v.scalar)) == 0) {
				svc.has_command = false
			} else {
				svc.has_command = parse_compose_string_or_list(v, &svc.command, true, allocator)
			}
		case "entrypoint":
			destroy_compose_string_list(&svc.entrypoint, allocator)
			svc.entrypoint = make([dynamic]string, 0, 4, allocator)
			if v.kind == .Scalar && len(v.scalar) == 0 && v.quoted {
				svc.has_entrypoint = true
			} else if v.kind == .Sequence && len(v.items) == 0 {
				svc.has_entrypoint = true
			} else if v.kind != .Null {
				svc.has_entrypoint = parse_compose_string_or_list(v, &svc.entrypoint, true, allocator)
			}
		case "working_dir":
			if v.kind == .Scalar {
				if compose_has_control_chars(v.scalar) {
					return fmt.aprintf("service '%s': invalid working_dir containing control characters", svc.name, allocator = allocator), false
				}
				delete(svc.working_dir, allocator)
				svc.working_dir = strings.clone(v.scalar, allocator)
			}
		case "user":
			if v.kind == .Scalar {
				if compose_has_control_chars(v.scalar) {
					return fmt.aprintf("service '%s': invalid user containing control characters", svc.name, allocator = allocator), false
				}
				delete(svc.user, allocator)
				svc.user = strings.clone(v.scalar, allocator)
			}
		case "hostname":
			if v.kind == .Scalar {
				if len(v.scalar) > 0 && !compose_is_safe_field(v.scalar) {
					return fmt.aprintf("service '%s': invalid hostname '%s'", svc.name, v.scalar, allocator = allocator), false
				}
				delete(svc.hostname, allocator)
				svc.hostname = strings.clone(v.scalar, allocator)
			}
		case "environment":
			if eerr, eok := parse_compose_kv_node(v, &svc.environment, allocator); !eok {
				return eerr, false
			}
		case "env_file":
			if v.kind == .Scalar {
				if len(strings.trim_space(v.scalar)) > 0 {
					append(&svc.env_files, resolve_compose_rel_path(v.scalar, compose_dir, allocator))
				}
			} else if v.kind == .Sequence {
				for &ef in v.items {
					if ef.kind == .Scalar && len(strings.trim_space(ef.scalar)) > 0 {
						append(&svc.env_files, resolve_compose_rel_path(ef.scalar, compose_dir, allocator))
					} else if ef.kind == .Mapping {
						if pn, has_p := yaml_map_get(&ef, "path"); has_p && pn.kind == .Scalar && len(pn.scalar) > 0 {
							req := true
							if rn, has_r := yaml_map_get(&ef, "required"); has_r {
								if b, bok := yaml_node_as_bool(rn^); bok {
									req = b
								}
							}
							resolved := resolve_compose_rel_path(pn.scalar, compose_dir, allocator)
							if req || os.is_file(resolved) {
								append(&svc.env_files, resolved)
							} else {
								delete(resolved, allocator)
							}
						}
					}
				}
			}
		case "ports":
			if v.kind == .Sequence {
				for &pnode in v.items {
					if perr, pok := parse_compose_service_port(&pnode, svc, allocator); !pok {
						return perr, false
					}
				}
			}
		case "volumes":
			if v.kind == .Sequence {
				for &vnode in v.items {
					if verr, vok := parse_compose_service_volume(&vnode, compose_dir, svc, allocator); !vok {
						return verr, false
					}
				}
			}
		case "tmpfs":
			if v.kind == .Scalar && len(v.scalar) > 0 {
				append(&svc.tmpfs, strings.clone(v.scalar, allocator))
			} else if v.kind == .Sequence {
				for item in v.items {
					if item.kind == .Scalar && len(item.scalar) > 0 {
						append(&svc.tmpfs, strings.clone(item.scalar, allocator))
					}
				}
			}
		case "extra_hosts":
			if v.kind == .Sequence {
				for item in v.items {
					if item.kind == .Scalar && len(item.scalar) > 0 {
						s := item.scalar
						// Normalize Docker Compose `host=ip` to `host:ip`
						if eq := strings.index_byte(s, '='); eq > 0 && strings.index_byte(s, ':') < 0 {
							append(&svc.extra_hosts, fmt.aprintf("%s:%s", s[:eq], s[eq + 1:], allocator = allocator))
						} else {
							append(&svc.extra_hosts, strings.clone(s, allocator))
						}
					}
				}
			} else if v.kind == .Mapping {
				for e in v.entries {
					if e.value.kind == .Scalar {
						append(&svc.extra_hosts, fmt.aprintf("%s:%s", e.key, e.value.scalar, allocator = allocator))
					}
				}
			}
		case "cap_add":
			if v.kind == .Sequence {
				for item in v.items {
					if item.kind == .Scalar && len(item.scalar) > 0 {
						canon, _, _, cok := parse_linux_capability(item.scalar)
						if !cok {
							return fmt.aprintf("service '%s': invalid cap_add capability '%s'", svc.name, item.scalar, allocator = allocator), false
						}
						append(&svc.cap_add, strings.clone(canon, allocator))
					}
				}
			} else if v.kind == .Scalar && len(v.scalar) > 0 {
				canon, _, _, cok := parse_linux_capability(v.scalar)
				if !cok {
					return fmt.aprintf("service '%s': invalid cap_add capability '%s'", svc.name, v.scalar, allocator = allocator), false
				}
				append(&svc.cap_add, strings.clone(canon, allocator))
			}
		case "cap_drop":
			if v.kind == .Sequence {
				for item in v.items {
					if item.kind == .Scalar && len(item.scalar) > 0 {
						canon, _, _, cok := parse_linux_capability(item.scalar)
						if !cok {
							return fmt.aprintf("service '%s': invalid cap_drop capability '%s'", svc.name, item.scalar, allocator = allocator), false
						}
						append(&svc.cap_drop, strings.clone(canon, allocator))
					}
				}
			} else if v.kind == .Scalar && len(v.scalar) > 0 {
				canon, _, _, cok := parse_linux_capability(v.scalar)
				if !cok {
					return fmt.aprintf("service '%s': invalid cap_drop capability '%s'", svc.name, v.scalar, allocator = allocator), false
				}
				append(&svc.cap_drop, strings.clone(canon, allocator))
			}
		case "networks":
			if v.kind == .Sequence {
				for item in v.items {
					if item.kind == .Scalar && len(item.scalar) > 0 {
						if !compose_is_safe_field(item.scalar) {
							return fmt.aprintf("service '%s': invalid network name '%s'", svc.name, item.scalar, allocator = allocator), false
						}
						append(&svc.networks, Compose_Service_Network{
							key = strings.clone(item.scalar, allocator),
						})
					}
				}
			} else if v.kind == .Mapping {
				for &e in v.entries {
					if !compose_is_safe_field(e.key) {
						return fmt.aprintf("service '%s': invalid network name '%s'", svc.name, e.key, allocator = allocator), false
					}
					snet := Compose_Service_Network{
						key = strings.clone(e.key, allocator),
					}
					if e.value.kind == .Mapping {
						if an, has_a := yaml_map_get(&e.value, "aliases"); has_a && an.kind == .Sequence {
							for aitem in an.items {
								if aitem.kind == .Scalar && len(aitem.scalar) > 0 {
									if !compose_is_safe_field(aitem.scalar) {
										destroy_compose_string_list(&snet.aliases, allocator)
										delete(snet.key, allocator)
										return fmt.aprintf("service '%s': invalid network alias '%s'", svc.name, aitem.scalar, allocator = allocator), false
									}
									append(&snet.aliases, strings.clone(aitem.scalar, allocator))
								}
							}
						}
					}
					append(&svc.networks, snet)
				}
			}
		case "network_mode":
			if v.kind == .Scalar {
				if len(v.scalar) > 0 && !compose_is_safe_field(v.scalar) {
					return fmt.aprintf("service '%s': invalid network_mode '%s'", svc.name, v.scalar, allocator = allocator), false
				}
				delete(svc.network_mode, allocator)
				svc.network_mode = strings.clone(v.scalar, allocator)
			}
		case "depends_on":
			if v.kind == .Sequence {
				for item in v.items {
					if item.kind == .Scalar && len(item.scalar) > 0 {
						append(&svc.depends_on, Compose_Depends_On{
							service   = strings.clone(item.scalar, allocator),
							condition = strings.clone("service_started", allocator),
							required  = true,
						})
					}
				}
			} else if v.kind == .Mapping {
				for &e in v.entries {
					cond := "service_started"
					req := true
					if e.value.kind == .Mapping {
						if cn, has_c := yaml_map_get(&e.value, "condition"); has_c && cn.kind == .Scalar && len(cn.scalar) > 0 {
							cond = cn.scalar
						}
						if rn, has_r := yaml_map_get(&e.value, "required"); has_r {
							if b, bok := yaml_node_as_bool(rn^); bok {
								req = b
							}
						}
					}
					append(&svc.depends_on, Compose_Depends_On{
						service   = strings.clone(e.key, allocator),
						condition = strings.clone(cond, allocator),
						required  = req,
					})
				}
			}
		case "restart":
			if v.kind == .Scalar {
				delete(svc.restart, allocator)
				svc.restart = strings.clone(v.scalar, allocator)
			}
		case "stdin_open":
			if b, bok := yaml_node_as_bool(v^); bok {
				svc.stdin_open = b
			}
		case "tty":
			if b, bok := yaml_node_as_bool(v^); bok {
				svc.tty = b
			}
		case "read_only":
			if b, bok := yaml_node_as_bool(v^); bok {
				svc.read_only = b
			}
		case "init":
			if b, bok := yaml_node_as_bool(v^); bok {
				svc.init = b
			}
		case "labels":
			if lerr, lok := parse_compose_kv_node(v, &svc.labels, allocator); !lok {
				return lerr, false
			}
		case "cpus":
			if v.kind == .Scalar && len(v.scalar) > 0 {
				delete(svc.cpus, allocator)
				svc.cpus = strings.clone(v.scalar, allocator)
			}
		case "mem_limit":
			if v.kind == .Scalar && len(v.scalar) > 0 {
				if norm, nok := normalize_compose_memory(v.scalar, allocator); nok {
					delete(svc.mem_limit, allocator)
					svc.mem_limit = norm
				} else {
					return fmt.aprintf("service '%s': invalid mem_limit '%s'", svc.name, v.scalar, allocator = allocator), false
				}
			}
		case "deploy":
			if v.kind == .Mapping {
				if rn, has_r := yaml_map_get(v, "resources"); has_r && rn.kind == .Mapping {
					if ln, has_l := yaml_map_get(rn, "limits"); has_l && ln.kind == .Mapping {
						if cn, has_c := yaml_map_get(ln, "cpus"); has_c && cn.kind == .Scalar && len(cn.scalar) > 0 {
							delete(svc.cpus, allocator)
							svc.cpus = strings.clone(cn.scalar, allocator)
						}
						if mn, has_m := yaml_map_get(ln, "memory"); has_m && mn.kind == .Scalar && len(mn.scalar) > 0 {
							if norm, nok := normalize_compose_memory(mn.scalar, allocator); nok {
								delete(svc.mem_limit, allocator)
								svc.mem_limit = norm
							} else {
								return fmt.aprintf("service '%s': invalid deploy.resources.limits.memory '%s'", svc.name, mn.scalar, allocator = allocator), false
							}
						}
					}
				}
			}
		case "profiles":
			if v.kind == .Sequence {
				for item in v.items {
					if item.kind == .Scalar && len(item.scalar) > 0 {
						append(&svc.profiles, strings.clone(item.scalar, allocator))
					}
				}
			}
		case "platform":
			if v.kind == .Scalar {
				delete(svc.platform, allocator)
				svc.platform = strings.clone(v.scalar, allocator)
			}
		case "pull_policy":
			if v.kind == .Scalar {
				delete(svc.pull_policy, allocator)
				svc.pull_policy = strings.clone(v.scalar, allocator)
			}
		case "healthcheck":
			if v.kind == .Mapping {
				svc.healthcheck.has_healthcheck = true
				if dn, has_d := yaml_map_get(v, "disable"); has_d {
					if b, bok := yaml_node_as_bool(dn^); bok {
						svc.healthcheck.disabled = b
					}
				}
				if tn, has_t := yaml_map_get(v, "test"); has_t {
					destroy_compose_string_list(&svc.healthcheck.test, allocator)
					svc.healthcheck.test = make([dynamic]string, 0, 4, allocator)
					_ = parse_compose_string_or_list(tn, &svc.healthcheck.test, false, allocator)
				}
				if in_n, has_i := yaml_map_get(v, "interval"); has_i && in_n.kind == .Scalar {
					delete(svc.healthcheck.interval, allocator)
					svc.healthcheck.interval = strings.clone(in_n.scalar, allocator)
				}
				if to_n, has_to := yaml_map_get(v, "timeout"); has_to && to_n.kind == .Scalar {
					delete(svc.healthcheck.timeout, allocator)
					svc.healthcheck.timeout = strings.clone(to_n.scalar, allocator)
				}
				if rt_n, has_rt := yaml_map_get(v, "retries"); has_rt && rt_n.kind == .Scalar {
					if rv, rok := strconv.parse_int(rt_n.scalar); rok {
						svc.healthcheck.retries = rv
					}
				}
				if sp_n, has_sp := yaml_map_get(v, "start_period"); has_sp && sp_n.kind == .Scalar {
					delete(svc.healthcheck.start_period, allocator)
					svc.healthcheck.start_period = strings.clone(sp_n.scalar, allocator)
				}
				if si_n, has_si := yaml_map_get(v, "start_interval"); has_si && si_n.kind == .Scalar {
					delete(svc.healthcheck.start_interval, allocator)
					svc.healthcheck.start_interval = strings.clone(si_n.scalar, allocator)
				}
			}
		}
	}

	return "", true
}

// Finalizes project-level network/volume names and attaches default networks to services without explicit networks.
@(private = "file")
finalize_compose_project :: proc(proj: ^Compose_Project, allocator := context.allocator) -> (err_msg: string, ok: bool) {
	// Resolve top-level networks
	has_custom_default := false
	for &net in proj.networks {
		if len(net.name) > 0 {
			net.resolved_name = strings.clone(net.name, allocator)
		} else if net.external {
			net.resolved_name = strings.clone(net.key, allocator)
		} else {
			net.resolved_name = fmt.aprintf("%s_%s", proj.name, net.key, allocator = allocator)
		}
		if !compose_is_safe_field(net.resolved_name) {
			return fmt.aprintf("invalid network name '%s'", net.resolved_name, allocator = allocator), false
		}
		if net.key == "default" {
			has_custom_default = true
			proj.default_network_name = strings.clone(net.resolved_name, allocator)
			proj.default_network_external = net.external
		}
	}
	if !has_custom_default {
		proj.default_network_name = fmt.aprintf("%s_default", proj.name, allocator = allocator)
		proj.default_network_external = false
	}

	// Resolve top-level volumes
	for &vol in proj.volumes {
		if len(vol.name) > 0 {
			vol.resolved_name = strings.clone(vol.name, allocator)
		} else if vol.external {
			vol.resolved_name = strings.clone(vol.key, allocator)
		} else {
			vol.resolved_name = fmt.aprintf("%s_%s", proj.name, vol.key, allocator = allocator)
		}
		if !compose_is_safe_field(vol.resolved_name) {
			return fmt.aprintf("invalid volume name '%s'", vol.resolved_name, allocator = allocator), false
		}
	}

	// Resolve per-service volumes and networks
	for &svc in proj.services {
		if len(svc.platform) > 0 {
			trimmed_plat := strings.trim_space(svc.platform)
			os_str, arch_str, plat_ok := oci.normalize_platform(trimmed_plat)
			if !plat_ok {
				return fmt.aprintf("service '%s': %s ('%s')", svc.name, oci.UNSUPPORTED_PLATFORM_ERR_MSG, svc.platform, allocator = allocator), false
			}
			delete(svc.platform, allocator)
			svc.platform = strings.clone(oci.canonical_platform(os_str, arch_str), allocator)
		}

		for &m in svc.volumes {
			if m.mount_type == .Volume && !m.is_anonymous && len(m.volume_key) > 0 {
				if vdef, found := compose_find_volume_def(proj, m.volume_key); found {
					delete(m.source, allocator)
					m.source = strings.clone(vdef.resolved_name, allocator)
				} else {
					if !compose_is_safe_field(m.volume_key) {
						return fmt.aprintf("service '%s': invalid volume name '%s'", svc.name, m.volume_key, allocator = allocator), false
					}
					resolved := fmt.aprintf("%s_%s", proj.name, m.volume_key, allocator = allocator)
					delete(m.source, allocator)
					m.source = resolved
					append(&proj.volumes, Compose_Volume_Def{
						key           = strings.clone(m.volume_key, allocator),
						resolved_name = strings.clone(resolved, allocator),
						driver        = strings.clone("local", allocator),
					})
				}
			}
		}

		if len(svc.network_mode) > 0 {
			continue
		}
		if len(svc.networks) == 0 {
			proj.uses_default_network = true
			append(&svc.networks, Compose_Service_Network{
				key           = strings.clone("default", allocator),
				resolved_name = strings.clone(proj.default_network_name, allocator),
			})
		} else {
			for &snet in svc.networks {
				if snet.key == "default" {
					proj.uses_default_network = true
					snet.resolved_name = strings.clone(proj.default_network_name, allocator)
				} else if ndef, found := compose_find_network_def(proj, snet.key); found {
					snet.resolved_name = strings.clone(ndef.resolved_name, allocator)
				} else {
					return fmt.aprintf(
						"service '%s' refers to undefined network '%s'",
						svc.name, snet.key,
						allocator = allocator,
					), false
				}
			}
		}
	}

	return "", true
}

// Parses one or more YAML texts (with their compose file directories) into a merged Compose_Project.
parse_compose_documents :: proc(
	yaml_texts: []string,
	compose_dirs: []string,
	compose_file_paths: []string,
	explicit_project_name: string,
	project_dir: string,
	dotenv: map[string]string,
	host_lookup: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (
	proj: Compose_Project,
	err_msg: string,
	ok: bool,
) {
	proj.project_dir = strings.clone(project_dir, allocator)
	for p in compose_file_paths {
		append(&proj.compose_files, strings.clone(p, allocator))
	}

	file_project_name := ""
	defer delete(file_project_name, allocator)

	for text, idx in yaml_texts {
		cdir := compose_dirs[idx] if idx < len(compose_dirs) else project_dir
		root, perr, pok := yaml_parse(text, allocator)
		if !pok {
			destroy_compose_project(&proj, allocator)
			return {}, perr, false
		}
		defer yaml_node_destroy(&root, allocator)

		if ierr, iok := yaml_interpolate_node(&root, dotenv, host_lookup, allocator); !iok {
			destroy_compose_project(&proj, allocator)
			return {}, ierr, false
		}

		if root.kind == .Null {
			continue
		}
		if root.kind != .Mapping {
			destroy_compose_project(&proj, allocator)
			return {}, strings.clone("compose file root must be a YAML mapping", allocator), false
		}

		if name_node, has_name := yaml_map_get(&root, "name"); has_name && name_node.kind == .Scalar && len(name_node.scalar) > 0 {
			delete(file_project_name, allocator)
			file_project_name = strings.clone(name_node.scalar, allocator)
		}

		if nets_node, has_nets := yaml_map_get(&root, "networks"); has_nets && nets_node.kind == .Mapping {
			for &entry in nets_node.entries {
				if !compose_is_safe_field(entry.key) {
					destroy_compose_project(&proj, allocator)
					return {}, fmt.aprintf("invalid network name '%s'", entry.key, allocator = allocator), false
				}
				ndef: ^Compose_Network_Def
				if existing, found := compose_find_network_def(&proj, entry.key); found {
					ndef = existing
				} else {
					append(&proj.networks, Compose_Network_Def{
						key    = strings.clone(entry.key, allocator),
						driver = strings.clone("bridge", allocator),
					})
					ndef = &proj.networks[len(proj.networks) - 1]
				}
				if entry.value.kind == .Mapping {
					if nn, has_n := yaml_map_get(&entry.value, "name"); has_n && nn.kind == .Scalar {
						if len(nn.scalar) > 0 && !compose_is_safe_field(nn.scalar) {
							destroy_compose_project(&proj, allocator)
							return {}, fmt.aprintf("invalid network name '%s'", nn.scalar, allocator = allocator), false
						}
						delete(ndef.name, allocator)
						ndef.name = strings.clone(nn.scalar, allocator)
					}
					if en, has_e := yaml_map_get(&entry.value, "external"); has_e {
						if b, bok := yaml_node_as_bool(en^); bok {
							ndef.external = b
						} else if en.kind == .Mapping {
							ndef.external = true
							if enn, has_enn := yaml_map_get(en, "name"); has_enn && enn.kind == .Scalar {
								if len(enn.scalar) > 0 && !compose_is_safe_field(enn.scalar) {
									destroy_compose_project(&proj, allocator)
									return {}, fmt.aprintf("invalid external network name '%s'", enn.scalar, allocator = allocator), false
								}
								delete(ndef.name, allocator)
								ndef.name = strings.clone(enn.scalar, allocator)
							}
						}
					}
					if dn, has_d := yaml_map_get(&entry.value, "driver"); has_d && dn.kind == .Scalar {
						delete(ndef.driver, allocator)
						ndef.driver = strings.clone(dn.scalar, allocator)
					}
					if in_n, has_in := yaml_map_get(&entry.value, "internal"); has_in {
						if b, bok := yaml_node_as_bool(in_n^); bok {
							ndef.internal = b
						}
					}
				}
			}
		}

		if vols_node, has_vols := yaml_map_get(&root, "volumes"); has_vols && vols_node.kind == .Mapping {
			for &entry in vols_node.entries {
				if !compose_is_safe_field(entry.key) {
					destroy_compose_project(&proj, allocator)
					return {}, fmt.aprintf("invalid volume name '%s'", entry.key, allocator = allocator), false
				}
				vdef: ^Compose_Volume_Def
				if existing, found := compose_find_volume_def(&proj, entry.key); found {
					vdef = existing
				} else {
					append(&proj.volumes, Compose_Volume_Def{
						key    = strings.clone(entry.key, allocator),
						driver = strings.clone("local", allocator),
					})
					vdef = &proj.volumes[len(proj.volumes) - 1]
				}
				if entry.value.kind == .Mapping {
					if nn, has_n := yaml_map_get(&entry.value, "name"); has_n && nn.kind == .Scalar {
						if len(nn.scalar) > 0 && !compose_is_safe_field(nn.scalar) {
							destroy_compose_project(&proj, allocator)
							return {}, fmt.aprintf("invalid volume name '%s'", nn.scalar, allocator = allocator), false
						}
						delete(vdef.name, allocator)
						vdef.name = strings.clone(nn.scalar, allocator)
					}
					if en, has_e := yaml_map_get(&entry.value, "external"); has_e {
						if b, bok := yaml_node_as_bool(en^); bok {
							vdef.external = b
						} else if en.kind == .Mapping {
							vdef.external = true
							if enn, has_enn := yaml_map_get(en, "name"); has_enn && enn.kind == .Scalar {
								if len(enn.scalar) > 0 && !compose_is_safe_field(enn.scalar) {
									destroy_compose_project(&proj, allocator)
									return {}, fmt.aprintf("invalid external volume name '%s'", enn.scalar, allocator = allocator), false
								}
								delete(vdef.name, allocator)
								vdef.name = strings.clone(enn.scalar, allocator)
							}
						}
					}
					if dn, has_d := yaml_map_get(&entry.value, "driver"); has_d && dn.kind == .Scalar {
						delete(vdef.driver, allocator)
						vdef.driver = strings.clone(dn.scalar, allocator)
					}
				}
			}
		}

		if svcs_node, has_svcs := yaml_map_get(&root, "services"); has_svcs {
			if svcs_node.kind != .Mapping {
				destroy_compose_project(&proj, allocator)
				return {}, strings.clone("'services' must be a YAML mapping", allocator), false
			}
			for &entry in svcs_node.entries {
				if !compose_is_safe_field(entry.key) {
					destroy_compose_project(&proj, allocator)
					return {}, fmt.aprintf("invalid service name '%s'", entry.key, allocator = allocator), false
				}
				svc_ptr: ^Compose_Service
				if existing, found := compose_find_service(&proj, entry.key); found {
					svc_ptr = existing
				} else {
					append(&proj.services, Compose_Service{
						name = strings.clone(entry.key, allocator),
					})
					svc_ptr = &proj.services[len(proj.services) - 1]
				}
				if serr, sok := parse_compose_service_node(svc_ptr, &entry.value, cdir, allocator); !sok {
					destroy_compose_project(&proj, allocator)
					return {}, serr, false
				}
			}
		}
	}

	// Project name precedence:
	//   1. Explicit -p / --project-name
	//   2. COMPOSE_PROJECT_NAME env var (process env or .env)
	//   3. Top-level `name:` in compose file
	//   4. Sanitized basename of project_dir
	raw_proj_name := ""
	owns_raw_proj := false
	if len(explicit_project_name) > 0 {
		raw_proj_name = explicit_project_name
	} else if host_lookup != nil {
		if hv, hok := host_lookup("COMPOSE_PROJECT_NAME", allocator); hok {
			if len(hv) > 0 {
				raw_proj_name = hv
				owns_raw_proj = true
			} else {
				delete(hv, allocator)
			}
		}
	}
	if len(raw_proj_name) == 0 {
		if dv, dok := dotenv["COMPOSE_PROJECT_NAME"]; dok && len(dv) > 0 {
			raw_proj_name = dv
		} else if len(file_project_name) > 0 {
			raw_proj_name = file_project_name
		} else {
			trimmed_dir := trim_trailing_slashes(project_dir)
			raw_proj_name = filepath.base(trimmed_dir)
		}
	}
	proj.name = sanitize_compose_project_name(raw_proj_name, allocator)
	if owns_raw_proj {
		delete(raw_proj_name, allocator)
	}
	if dp, has_dp := dotenv["COMPOSE_PROFILES"]; has_dp && len(dp) > 0 {
		proj.dotenv_compose_profiles = strings.clone(dp, allocator)
	}

	if ferr, fok := finalize_compose_project(&proj, allocator); !fok {
		destroy_compose_project(&proj, allocator)
		return {}, ferr, false
	}

	return proj, "", true
}

// Loads compose files from disk, resolves `.env` / `--env-file`, and builds a Compose_Project.
load_compose_project :: proc(
	explicit_files: []string,
	explicit_env_files: []string,
	explicit_project_name: string,
	explicit_project_dir: string,
	cwd: string,
	host_lookup: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (
	proj: Compose_Project,
	err_msg: string,
	ok: bool,
) {
	files := make([dynamic]string, 0, max(1, len(explicit_files)), allocator)
	defer destroy_compose_string_list(&files, allocator)

	base_dir := cwd
	owns_base := false
	if len(explicit_project_dir) > 0 {
		base_dir = resolve_compose_rel_path(explicit_project_dir, cwd, allocator)
		owns_base = true
	}
	defer if owns_base do delete(base_dir, allocator)

	if len(explicit_files) > 0 {
		for f in explicit_files {
			resolved := resolve_compose_rel_path(f, cwd, allocator)
			if !os.is_file(resolved) {
				msg := fmt.aprintf("compose file not found: '%s'", f, allocator = allocator)
				delete(resolved, allocator)
				return {}, msg, false
			}
			append(&files, resolved)
		}
	} else {
		// Check COMPOSE_FILE env var before default filename discovery.
		used_env_cf := false
		if host_lookup != nil {
			if cf_env, has_cf := host_lookup("COMPOSE_FILE", allocator); has_cf {
				defer delete(cf_env, allocator)
				if len(strings.trim_space(cf_env)) > 0 {
					used_env_cf = true
					rem := cf_env
					for {
						sep := strings.index_byte(rem, ':')
						tok := rem if sep < 0 else rem[:sep]
						tok = strings.trim_space(tok)
						if len(tok) > 0 {
							resolved := resolve_compose_rel_path(tok, base_dir, allocator)
							if !os.is_file(resolved) {
								msg := fmt.aprintf("compose file from COMPOSE_FILE not found: '%s'", tok, allocator = allocator)
								delete(resolved, allocator)
								return {}, msg, false
							}
							append(&files, resolved)
						}
						if sep < 0 do break
						rem = rem[sep + 1:]
					}
				}
			}
		}
		if !used_env_cf {
			discovered, found := discover_compose_file(base_dir, allocator)
			if !found {
				return {}, fmt.aprintf(
					"no compose file found in '%s' (expected compose.yaml, compose.yml, docker-compose.yaml, or docker-compose.yml)",
					base_dir,
					allocator = allocator,
				), false
			}
			append(&files, discovered)
		}
	}

	eff_proj_dir := base_dir
	owns_eff_dir := false
	if len(explicit_project_dir) == 0 && len(files) > 0 {
		eff_proj_dir = strings.clone(filepath.dir(files[0]), allocator)
		owns_eff_dir = true
	}
	defer if owns_eff_dir do delete(eff_proj_dir, allocator)

	// Load .env files (explicit --env-file or default <project_dir>/.env)
	dotenv := make(map[string]string, 16, allocator)
	defer destroy_string_map(&dotenv, allocator)

	if len(explicit_env_files) > 0 {
		for ef in explicit_env_files {
			resolved := resolve_compose_rel_path(ef, cwd, allocator)
			defer delete(resolved, allocator)
			if eerr, eok := load_compose_dotenv_file(resolved, &dotenv, allocator); !eok {
				return {}, eerr, false
			}
		}
	} else {
		default_env := join_dir_file(eff_proj_dir, ".env", allocator)
		defer delete(default_env, allocator)
		if os.is_file(default_env) {
			if eerr, eok := load_compose_dotenv_file(default_env, &dotenv, allocator); !eok {
				return {}, eerr, false
			}
		}
	}

	texts := make([dynamic]string, 0, len(files), allocator)
	dirs := make([dynamic]string, 0, len(files), allocator)
	defer {
		for t in texts do delete(t, allocator)
		delete(texts)
		for d in dirs do delete(d, allocator)
		delete(dirs)
	}

	for f in files {
		data, rerr := os.read_entire_file(f, allocator)
		if rerr != nil {
			return {}, fmt.aprintf("failed to read compose file '%s': %v", f, rerr, allocator = allocator), false
		}
		append(&texts, string(data))
		if len(explicit_project_dir) > 0 {
			append(&dirs, strings.clone(eff_proj_dir, allocator))
		} else {
			append(&dirs, strings.clone(filepath.dir(f), allocator))
		}
	}

	return parse_compose_documents(
		texts[:],
		dirs[:],
		files[:],
		explicit_project_name,
		eff_proj_dir,
		dotenv,
		host_lookup,
		allocator,
	)
}

// =============================================================================
// Service Selection, Profiles & Topological Sort (with Cycle Detection)
// =============================================================================

compose_service_matches_profiles :: proc(svc: Compose_Service, active_profiles: []string) -> bool {
	if len(svc.profiles) == 0 {
		return true
	}
	for sp in svc.profiles {
		for ap in active_profiles {
			if sp == ap || ap == "*" {
				return true
			}
		}
	}
	return false
}

// Collects unique defined profile names across all services in the project, sorted alphabetically.
compose_collect_defined_profiles :: proc(proj: ^Compose_Project, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 4, allocator)
	for svc in proj.services {
		for p in svc.profiles {
			if len(p) == 0 do continue
			exists := false
			for cur in out {
				if cur == p {
					exists = true
					break
				}
			}
			if !exists {
				append(&out, strings.clone(p, allocator))
			}
		}
	}
	slice.sort(out[:])
	return out
}

// Returns service names matching the active profile list in declaration order.
compose_list_services_for_profiles :: proc(
	proj: ^Compose_Project,
	active_profiles: []string,
	allocator := context.allocator,
) -> [dynamic]string {
	out := make([dynamic]string, 0, len(proj.services), allocator)
	for svc in proj.services {
		if compose_service_matches_profiles(svc, active_profiles) {
			append(&out, strings.clone(svc.name, allocator))
		}
	}
	return out
}

// Resolves target service indices in topological startup order (dependencies before dependents).
// Detects undefined dependency targets and dependency cycles cleanly.
compose_resolve_service_order :: proc(
	proj: ^Compose_Project,
	requested: []string,
	active_profiles: []string,
	no_deps: bool,
	allocator := context.allocator,
) -> (
	order: []int,
	err_msg: string,
	ok: bool,
) {
	n := len(proj.services)
	if n == 0 {
		return nil, "", true
	}

	included := make([]bool, n, allocator)
	defer delete(included, allocator)

	if len(requested) > 0 {
		for name in requested {
			idx := compose_find_service_idx(proj, name)
			if idx < 0 {
				return nil, fmt.aprintf("no such service: '%s'", name, allocator = allocator), false
			}
			included[idx] = true
		}
	} else {
		for svc, i in proj.services {
			if compose_service_matches_profiles(svc, active_profiles) {
				included[i] = true
			}
		}
	}

	// Expand transitive dependencies unless --no-deps
	if !no_deps {
		changed := true
		for changed {
			changed = false
			for i := 0; i < n; i += 1 {
				if !included[i] {
					continue
				}
				for dep in proj.services[i].depends_on {
					didx := compose_find_service_idx(proj, dep.service)
					if didx < 0 {
						if !dep.required {
							continue
						}
						return nil, fmt.aprintf(
							"service '%s' depends on undefined service '%s'",
							proj.services[i].name, dep.service,
							allocator = allocator,
						), false
					}
					if !included[didx] {
						included[didx] = true
						changed = true
					}
				}
			}
		}
	} else {
		// Even with --no-deps, validate that referenced dependencies exist when required.
		for i := 0; i < n; i += 1 {
			if !included[i] do continue
			for dep in proj.services[i].depends_on {
				if compose_find_service_idx(proj, dep.service) < 0 && dep.required {
					return nil, fmt.aprintf(
						"service '%s' depends on undefined service '%s'",
						proj.services[i].name, dep.service,
						allocator = allocator,
					), false
				}
			}
		}
	}

	// Build in-degree counts over the included subgraph (edge: dep -> service)
	in_deg := make([]int, n, allocator)
	defer delete(in_deg, allocator)
	emitted := make([]bool, n, allocator)
	defer delete(emitted, allocator)

	target_count := 0
	for i := 0; i < n; i += 1 {
		if !included[i] do continue
		target_count += 1
		for dep in proj.services[i].depends_on {
			didx := compose_find_service_idx(proj, dep.service)
			if didx >= 0 && included[didx] {
				in_deg[i] += 1
			}
		}
	}

	result := make([dynamic]int, 0, target_count, allocator)
	for len(result) < target_count {
		picked := -1
		for i := 0; i < n; i += 1 {
			if included[i] && !emitted[i] && in_deg[i] == 0 {
				picked = i
				break
			}
		}
		if picked < 0 {
			// Cycle detected — trace exact cycle path for clear error message.
			delete(result)
			cycle_msg := compose_find_cycle_message(proj, included, emitted, allocator)
			return nil, cycle_msg, false
		}
		emitted[picked] = true
		append(&result, picked)
		// Decrement in-degree of services depending on `picked`
		for j := 0; j < n; j += 1 {
			if !included[j] || emitted[j] do continue
			for dep in proj.services[j].depends_on {
				if compose_find_service_idx(proj, dep.service) == picked {
					in_deg[j] -= 1
				}
			}
		}
	}

	return result[:], "", true
}

@(private = "file")
compose_find_cycle_message :: proc(
	proj: ^Compose_Project,
	included: []bool,
	emitted: []bool,
	allocator := context.allocator,
) -> string {
	n := len(proj.services)
	state := make([]u8, n, allocator) // 0=unvisited, 1=visiting, 2=done
	defer delete(state, allocator)
	stack := make([dynamic]int, 0, n, allocator)
	defer delete(stack)

	dfs :: proc(
		proj: ^Compose_Project,
		u: int,
		included: []bool,
		emitted: []bool,
		state: []u8,
		stack: ^[dynamic]int,
		allocator: type_of(context.allocator),
	) -> (msg: string, found: bool) {
		state[u] = 1
		append(stack, u)
		for dep in proj.services[u].depends_on {
			v := compose_find_service_idx(proj, dep.service)
			if v < 0 || !included[v] || emitted[v] {
				continue
			}
			if state[v] == 1 {
				sb := strings.builder_make(allocator)
				strings.write_string(&sb, "dependency cycle detected: ")
				start_pos := 0
				for idx, k in stack^ {
					if idx == v {
						start_pos = k
						break
					}
				}
				for k := start_pos; k < len(stack^); k += 1 {
					strings.write_string(&sb, proj.services[stack[k]].name)
					strings.write_string(&sb, " -> ")
				}
				strings.write_string(&sb, proj.services[v].name)
				return strings.to_string(sb), true
			}
			if state[v] == 0 {
				if m, ok := dfs(proj, v, included, emitted, state, stack, allocator); ok {
					return m, true
				}
			}
		}
		pop(stack)
		state[u] = 2
		return "", false
	}

	for i := 0; i < n; i += 1 {
		if included[i] && !emitted[i] && state[i] == 0 {
			if m, ok := dfs(proj, i, included, emitted, state, &stack, allocator); ok {
				return m
			}
		}
	}
	return strings.clone("dependency cycle detected in depends_on", allocator)
}

// =============================================================================
// Naming & CLI Argv Translation (Compose -> dokar run / dokar build)
// =============================================================================

compose_service_container_name :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	allocator := context.allocator,
) -> string {
	if len(svc.container_name) > 0 {
		return strings.clone(svc.container_name, allocator)
	}
	return fmt.aprintf("%s-%s-1", proj.name, svc.name, allocator = allocator)
}

compose_service_image_name :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	allocator := context.allocator,
) -> string {
	if len(svc.image) > 0 {
		return strings.clone(svc.image, allocator)
	}
	if svc.build.has_build {
		return fmt.aprintf("%s-%s:latest", proj.name, svc.name, allocator = allocator)
	}
	return strings.clone("", allocator)
}

// Translates a Compose service into Docker-standard `dokar run` arguments (excluding the leading "run").
// Returns owned strings; caller frees with `destroy_compose_string_list`.
build_service_run_args :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	caps := COMPOSE_FULL_CAPABILITIES,
	warnings: ^[dynamic]string = nil,
	allocator := context.allocator,
) -> (
	argv: [dynamic]string,
	err_msg: string,
	ok: bool,
) {
	image := compose_service_image_name(proj, svc, allocator)
	if len(image) == 0 {
		delete(image, allocator)
		return nil, fmt.aprintf("service '%s' has neither 'image' nor 'build' specified", svc.name, allocator = allocator), false
	}
	defer delete(image, allocator)
	if !compose_is_valid_image_ref(image) {
		return nil, fmt.aprintf("service '%s': invalid image reference '%s'", svc.name, image, allocator = allocator), false
	}

	cname := compose_service_container_name(proj, svc, allocator)
	defer delete(cname, allocator)
	if !compose_is_safe_field(cname) || !is_valid_container_name(cname) {
		return nil, fmt.aprintf("service '%s': invalid container name '%s'", svc.name, cname, allocator = allocator), false
	}

	argv = make([dynamic]string, 0, 24, allocator)
	append(&argv, strings.clone("-d", allocator))
	append(&argv, strings.clone("--name", allocator), strings.clone(cname, allocator))

	if len(svc.cpus) > 0 {
		append(&argv, strings.clone("--cpus", allocator), strings.clone(svc.cpus, allocator))
	}
	if len(svc.mem_limit) > 0 {
		append(&argv, strings.clone("--memory", allocator), strings.clone(svc.mem_limit, allocator))
	}
	if len(svc.hostname) > 0 {
		append(&argv, strings.clone("--hostname", allocator), strings.clone(svc.hostname, allocator))
	}
	if len(svc.working_dir) > 0 {
		append(&argv, strings.clone("-w", allocator), strings.clone(svc.working_dir, allocator))
	}
	if len(svc.user) > 0 {
		append(&argv, strings.clone("-u", allocator), strings.clone(svc.user, allocator))
	}
	if svc.read_only {
		append(&argv, strings.clone("--read-only", allocator))
	}
	if svc.init {
		append(&argv, strings.clone("--init", allocator))
	}
	if svc.stdin_open {
		append(&argv, strings.clone("-i", allocator))
	}
	if svc.tty {
		append(&argv, strings.clone("-t", allocator))
	}
	if len(svc.platform) > 0 {
		append(&argv, strings.clone("--platform", allocator), strings.clone(svc.platform, allocator))
	}
	if len(svc.pull_policy) > 0 {
		if svc.pull_policy == "missing" || svc.pull_policy == "always" || svc.pull_policy == "never" {
			append(&argv, strings.clone("--pull", allocator), strings.clone(svc.pull_policy, allocator))
		}
	}
	if len(svc.restart) > 0 {
		if caps.restart_flag {
			append(&argv, strings.clone("--restart", allocator), strings.clone(svc.restart, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --restart not yet supported by runtime; ignoring restart=%s", svc.name, svc.restart, allocator = allocator))
		}
	}
	for eh in svc.extra_hosts {
		if caps.add_host_flag {
			append(&argv, strings.clone("--add-host", allocator), strings.clone(eh, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --add-host not yet supported by runtime; ignoring extra_hosts=%s", svc.name, eh, allocator = allocator))
		}
	}
	for tm in svc.tmpfs {
		if caps.tmpfs_flag {
			append(&argv, strings.clone("--tmpfs", allocator), strings.clone(tm, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --tmpfs not yet supported by runtime; ignoring tmpfs=%s", svc.name, tm, allocator = allocator))
		}
	}
	for ca in svc.cap_add {
		if caps.cap_add_flag {
			append(&argv, strings.clone("--cap-add", allocator), strings.clone(ca, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --cap-add not yet supported by runtime; ignoring cap_add=%s", svc.name, ca, allocator = allocator))
		}
	}
	for cd in svc.cap_drop {
		if caps.cap_drop_flag {
			append(&argv, strings.clone("--cap-drop", allocator), strings.clone(cd, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --cap-drop not yet supported by runtime; ignoring cap_drop=%s", svc.name, cd, allocator = allocator))
		}
	}
	for ef in svc.env_files {
		append(&argv, strings.clone("--env-file", allocator), strings.clone(ef, allocator))
	}
	for kv in svc.environment {
		if kv.has_value {
			append(&argv, strings.clone("-e", allocator), fmt.aprintf("%s=%s", kv.key, kv.value, allocator = allocator))
		} else {
			append(&argv, strings.clone("-e", allocator), strings.clone(kv.key, allocator))
		}
	}
	append(&argv, strings.clone("-l", allocator), fmt.aprintf("com.docker.compose.project=%s", proj.name, allocator = allocator))
	append(&argv, strings.clone("-l", allocator), fmt.aprintf("com.docker.compose.service=%s", svc.name, allocator = allocator))
	append(&argv, strings.clone("-l", allocator), strings.clone("com.docker.compose.container-number=1", allocator))
	append(&argv, strings.clone("-l", allocator), strings.clone("com.docker.compose.oneoff=False", allocator))
	for kv in svc.labels {
		if kv.has_value {
			append(&argv, strings.clone("-l", allocator), fmt.aprintf("%s=%s", kv.key, kv.value, allocator = allocator))
		} else {
			append(&argv, strings.clone("-l", allocator), strings.clone(kv.key, allocator))
		}
	}

	// Healthcheck configuration
	if svc.healthcheck.has_healthcheck {
		hc_disabled := svc.healthcheck.disabled || (len(svc.healthcheck.test) == 1 && svc.healthcheck.test[0] == "NONE")
		if hc_disabled {
			append(&argv, strings.clone("--no-healthcheck", allocator))
		} else {
			if len(svc.healthcheck.test) == 1 && len(svc.healthcheck.test[0]) > 0 {
				append(&argv, strings.clone("--health-cmd", allocator), strings.clone(svc.healthcheck.test[0], allocator))
			} else if len(svc.healthcheck.test) == 2 && svc.healthcheck.test[0] == "CMD-SHELL" {
				append(&argv, strings.clone("--health-cmd", allocator), strings.clone(svc.healthcheck.test[1], allocator))
			} else if len(svc.healthcheck.test) >= 2 {
				jsb := strings.builder_make(allocator)
				strings.write_byte(&jsb, '[')
				has_verb := svc.healthcheck.test[0] == "CMD" || svc.healthcheck.test[0] == "CMD-SHELL"
				written := 0
				if !has_verb {
					write_json_escaped_string(&jsb, "CMD")
					written += 1
				}
				for item in svc.healthcheck.test {
					if written > 0 do strings.write_byte(&jsb, ',')
					write_json_escaped_string(&jsb, item)
					written += 1
				}
				strings.write_byte(&jsb, ']')
				append(&argv, strings.clone("--health-test-json", allocator), strings.to_string(jsb))
			}
			if len(svc.healthcheck.interval) > 0 {
				append(&argv, strings.clone("--health-interval", allocator), strings.clone(svc.healthcheck.interval, allocator))
			}
			if len(svc.healthcheck.timeout) > 0 {
				append(&argv, strings.clone("--health-timeout", allocator), strings.clone(svc.healthcheck.timeout, allocator))
			}
			if len(svc.healthcheck.start_period) > 0 {
				append(&argv, strings.clone("--health-start-period", allocator), strings.clone(svc.healthcheck.start_period, allocator))
			}
			if len(svc.healthcheck.start_interval) > 0 {
				append(&argv, strings.clone("--health-start-interval", allocator), strings.clone(svc.healthcheck.start_interval, allocator))
			}
			if svc.healthcheck.retries > 0 {
				append(&argv, strings.clone("--health-retries", allocator), fmt.aprintf("%d", svc.healthcheck.retries, allocator = allocator))
			}
		}
	}

	for p in svc.ports {
		append(&argv, strings.clone("-p", allocator), format_compose_port_spec(p, allocator))
	}
	for v in svc.volumes {
		spec: string
		switch v.mount_type {
		case .Volume:
			if v.is_anonymous {
				spec = strings.clone(v.target, allocator)
			} else if v.read_only {
				spec = fmt.aprintf("%s:%s:ro", v.source, v.target, allocator = allocator)
			} else {
				spec = fmt.aprintf("%s:%s", v.source, v.target, allocator = allocator)
			}
		case .Bind:
			if v.read_only {
				spec = fmt.aprintf("%s:%s:ro", v.source, v.target, allocator = allocator)
			} else {
				spec = fmt.aprintf("%s:%s", v.source, v.target, allocator = allocator)
			}
		case .Tmpfs:
			continue
		}
		append(&argv, strings.clone("-v", allocator), spec)
	}

	// Network configuration
	if len(svc.network_mode) > 0 {
		if svc.network_mode == "none" || svc.network_mode == "bridge" || svc.network_mode == "default" || svc.network_mode == "user" {
			append(&argv, strings.clone("--network", allocator), strings.clone(svc.network_mode, allocator))
		} else if caps.custom_network {
			append(&argv, strings.clone("--network", allocator), strings.clone(svc.network_mode, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': custom network_mode '%s' not yet supported; using default network", svc.name, svc.network_mode, allocator = allocator))
		}
	} else if len(svc.networks) > 0 {
		primary_net := svc.networks[0]
		if caps.custom_network {
			append(&argv, strings.clone("--network", allocator), strings.clone(primary_net.resolved_name, allocator))
			if caps.network_alias_flag {
				append(&argv, strings.clone("--network-alias", allocator), strings.clone(svc.name, allocator))
				for alias in primary_net.aliases {
					if alias != svc.name {
						append(&argv, strings.clone("--network-alias", allocator), strings.clone(alias, allocator))
					}
				}
			}
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': custom network '%s' not yet supported by runtime; using default NAT network", svc.name, primary_net.resolved_name, allocator = allocator))
		}
	}

	// Entrypoint & Command
	if svc.has_entrypoint {
		if len(svc.entrypoint) == 0 {
			append(&argv, strings.clone("--entrypoint", allocator), strings.clone("", allocator))
		} else {
			append(&argv, strings.clone("--entrypoint", allocator), strings.clone(svc.entrypoint[0], allocator))
		}
	}

	append(&argv, fmt.aprintf("--image=%s", image, allocator = allocator))

	extra_ep := svc.entrypoint[1:] if (svc.has_entrypoint && len(svc.entrypoint) > 1) else nil
	if len(extra_ep) > 0 || (svc.has_command && len(svc.command) > 0) {
		append(&argv, strings.clone("--", allocator))
		for a in extra_ep {
			append(&argv, strings.clone(a, allocator))
		}
		if svc.has_command {
			for a in svc.command {
				append(&argv, strings.clone(a, allocator))
			}
		}
	}

	return argv, "", true
}

// Translates a Compose service's `build:` block into Docker-standard `dokar build` arguments
// (excluding the leading "build").
build_service_build_args :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	no_cache: bool,
	extra_build_args: []string,
	allocator := context.allocator,
) -> (
	argv: [dynamic]string,
	err_msg: string,
	ok: bool,
) {
	if !svc.build.has_build {
		return nil, fmt.aprintf("service '%s' does not have a 'build' section", svc.name, allocator = allocator), false
	}
	tag := compose_service_image_name(proj, svc, allocator)
	defer delete(tag, allocator)
	if !compose_is_valid_image_ref(tag) {
		return nil, fmt.aprintf("service '%s': invalid build image tag '%s'", svc.name, tag, allocator = allocator), false
	}
	ctx := svc.build.context_dir if len(svc.build.context_dir) > 0 else proj.project_dir
	if !compose_is_safe_field(ctx) {
		return nil, fmt.aprintf("service '%s': invalid build context '%s'", svc.name, ctx, allocator = allocator), false
	}

	argv = make([dynamic]string, 0, 12, allocator)
	append(&argv, strings.clone("-t", allocator), strings.clone(tag, allocator))
	if len(svc.build.dockerfile) > 0 {
		df_path := resolve_compose_rel_path(svc.build.dockerfile, svc.build.context_dir, allocator)
		append(&argv, strings.clone("-f", allocator), df_path)
	}
	if len(svc.build.target) > 0 {
		append(&argv, strings.clone("--target", allocator), strings.clone(svc.build.target, allocator))
	}
	if len(svc.platform) > 0 {
		append(&argv, strings.clone("--platform", allocator), strings.clone(svc.platform, allocator))
	}
	if no_cache {
		append(&argv, strings.clone("--no-cache", allocator))
	}
	for arg in svc.build.args {
		if arg.has_value {
			append(&argv, strings.clone("--build-arg", allocator), fmt.aprintf("%s=%s", arg.key, arg.value, allocator = allocator))
		} else {
			append(&argv, strings.clone("--build-arg", allocator), strings.clone(arg.key, allocator))
		}
	}
	for earg in extra_build_args {
		append(&argv, strings.clone("--build-arg", allocator), strings.clone(earg, allocator))
	}
	append(&argv, strings.clone("--", allocator))
	append(&argv, strings.clone(ctx, allocator))
	return argv, "", true
}

// =============================================================================
// Compose Config YAML Renderer
// =============================================================================

@(private = "file")
write_yaml_quoted :: proc(sb: ^strings.Builder, s: string) {
	write_json_escaped_string(sb, s)
}

@(private = "file")
yaml_ascii_eq_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	for i := 0; i < len(a); i += 1 {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' do ca += 'a' - 'A'
		if cb >= 'A' && cb <= 'Z' do cb += 'a' - 'A'
		if ca != cb do return false
	}
	return true
}

@(private = "file")
yaml_looks_numeric :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	i := 0
	if s[i] == '+' || s[i] == '-' {
		i += 1
		if i >= len(s) do return false
	}

	// Hex / octal / binary prefixes (0x, 0o, 0b)
	if i + 2 <= len(s) && s[i] == '0' {
		prefix := s[i + 1]
		if prefix == 'x' || prefix == 'X' {
			j := i + 2
			digits := 0
			for j < len(s) {
				c := s[j]
				if (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') {
					digits += 1
				} else if c != '_' {
					return false
				}
				j += 1
			}
			return digits > 0
		}
		if prefix == 'o' || prefix == 'O' {
			j := i + 2
			digits := 0
			for j < len(s) {
				c := s[j]
				if c >= '0' && c <= '7' {
					digits += 1
				} else if c != '_' {
					return false
				}
				j += 1
			}
			return digits > 0
		}
		if prefix == 'b' || prefix == 'B' {
			j := i + 2
			digits := 0
			for j < len(s) {
				c := s[j]
				if c == '0' || c == '1' {
					digits += 1
				} else if c != '_' {
					return false
				}
				j += 1
			}
			return digits > 0
		}
	}

	// Decimal integer, float, or scientific notation
	int_digits := 0
	for i < len(s) {
		c := s[i]
		if c >= '0' && c <= '9' {
			int_digits += 1
			i += 1
		} else if c == '_' && int_digits > 0 {
			i += 1
		} else {
			break
		}
	}

	frac_digits := 0
	if i < len(s) && s[i] == '.' {
		i += 1
		for i < len(s) {
			c := s[i]
			if c >= '0' && c <= '9' {
				frac_digits += 1
				i += 1
			} else if c == '_' && frac_digits > 0 {
				i += 1
			} else {
				break
			}
		}
	}

	if int_digits == 0 && frac_digits == 0 do return false

	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		i += 1
		if i < len(s) && (s[i] == '+' || s[i] == '-') {
			i += 1
		}
		exp_digits := 0
		for i < len(s) {
			c := s[i]
			if c >= '0' && c <= '9' {
				exp_digits += 1
				i += 1
			} else if c == '_' && exp_digits > 0 {
				i += 1
			} else {
				return false
			}
		}
		if exp_digits == 0 do return false
	}

	return i == len(s)
}

yaml_scalar_needs_quoting :: proc(s: string) -> bool {
	if len(s) == 0 do return true

	// Leading dash (sequence indicator / document marker)
	if s[0] == '-' do return true

	// Control chars, whitespace, and YAML indicator characters
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c <= 0x20 || c == 0x7f {
			return true
		}
		switch c {
		case ':', '#', '{', '}', '[', ']', ',', '&', '*', '?', '|', '>', '!', '%', '@', '`', '"', '\'', '\\':
			return true
		}
	}

	// YAML boolean, null, special float, and document marker literals
	if yaml_ascii_eq_fold(s, "true") ||
	   yaml_ascii_eq_fold(s, "false") ||
	   yaml_ascii_eq_fold(s, "yes") ||
	   yaml_ascii_eq_fold(s, "no") ||
	   yaml_ascii_eq_fold(s, "on") ||
	   yaml_ascii_eq_fold(s, "off") ||
	   yaml_ascii_eq_fold(s, "y") ||
	   yaml_ascii_eq_fold(s, "n") ||
	   yaml_ascii_eq_fold(s, "null") ||
	   s == "~" ||
	   yaml_ascii_eq_fold(s, ".inf") ||
	   yaml_ascii_eq_fold(s, "+.inf") ||
	   yaml_ascii_eq_fold(s, "-.inf") ||
	   yaml_ascii_eq_fold(s, ".nan") ||
	   s == "..." ||
	   s == "---" {
		return true
	}

	if yaml_looks_numeric(s) do return true

	return false
}

write_yaml_scalar :: proc(sb: ^strings.Builder, s: string) {
	if yaml_scalar_needs_quoting(s) {
		write_yaml_quoted(sb, s)
	} else {
		strings.write_string(sb, s)
	}
}

render_compose_config_yaml :: proc(proj: ^Compose_Project, allocator := context.allocator) -> string {
	return render_compose_config_yaml_for_profiles(proj, nil, allocator)
}

render_compose_config_yaml_for_profiles :: proc(
	proj: ^Compose_Project,
	active_profiles: []string,
	allocator := context.allocator,
) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "name: ")
	write_yaml_scalar(&sb, proj.name)
	strings.write_byte(&sb, '\n')

	matched_count := 0
	for svc in proj.services {
		if compose_service_matches_profiles(svc, active_profiles) {
			matched_count += 1
		}
	}

	if matched_count == 0 {
		strings.write_string(&sb, "services: {}\n")
	} else {
		strings.write_string(&sb, "services:\n")
	}
	for &svc in proj.services {
		if !compose_service_matches_profiles(svc, active_profiles) {
			continue
		}
		fmt.sbprintf(&sb, "  %s:\n", svc.name)
		if len(svc.image) > 0 {
			strings.write_string(&sb, "    image: ")
			write_yaml_quoted(&sb, svc.image)
			strings.write_byte(&sb, '\n')
		}
		if svc.build.has_build {
			strings.write_string(&sb, "    build:\n")
			strings.write_string(&sb, "      context: ")
			write_yaml_quoted(&sb, svc.build.context_dir)
			strings.write_byte(&sb, '\n')
			if len(svc.build.dockerfile) > 0 {
				strings.write_string(&sb, "      dockerfile: ")
				write_yaml_quoted(&sb, svc.build.dockerfile)
				strings.write_byte(&sb, '\n')
			}
			if len(svc.build.target) > 0 {
				strings.write_string(&sb, "      target: ")
				write_yaml_quoted(&sb, svc.build.target)
				strings.write_byte(&sb, '\n')
			}
			if len(svc.build.args) > 0 {
				strings.write_string(&sb, "      args:\n")
				for kv in svc.build.args {
					fmt.sbprintf(&sb, "        %s: ", kv.key)
					if kv.has_value {
						write_yaml_quoted(&sb, kv.value)
					} else {
						strings.write_string(&sb, "null")
					}
					strings.write_byte(&sb, '\n')
				}
			}
		}
		if len(svc.container_name) > 0 {
			strings.write_string(&sb, "    container_name: ")
			write_yaml_quoted(&sb, svc.container_name)
			strings.write_byte(&sb, '\n')
		}
		if svc.has_entrypoint {
			strings.write_string(&sb, "    entrypoint:\n")
			for e in svc.entrypoint {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, e)
				strings.write_byte(&sb, '\n')
			}
		}
		if svc.has_command && len(svc.command) > 0 {
			strings.write_string(&sb, "    command:\n")
			for c in svc.command {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, c)
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.working_dir) > 0 {
			strings.write_string(&sb, "    working_dir: ")
			write_yaml_quoted(&sb, svc.working_dir)
			strings.write_byte(&sb, '\n')
		}
		if len(svc.user) > 0 {
			strings.write_string(&sb, "    user: ")
			write_yaml_quoted(&sb, svc.user)
			strings.write_byte(&sb, '\n')
		}
		if len(svc.hostname) > 0 {
			strings.write_string(&sb, "    hostname: ")
			write_yaml_quoted(&sb, svc.hostname)
			strings.write_byte(&sb, '\n')
		}
		if len(svc.restart) > 0 {
			strings.write_string(&sb, "    restart: ")
			write_yaml_quoted(&sb, svc.restart)
			strings.write_byte(&sb, '\n')
		}
		if len(svc.cpus) > 0 {
			fmt.sbprintf(&sb, "    cpus: %s\n", svc.cpus)
		}
		if len(svc.mem_limit) > 0 {
			strings.write_string(&sb, "    mem_limit: ")
			write_yaml_quoted(&sb, svc.mem_limit)
			strings.write_byte(&sb, '\n')
		}
		if svc.read_only do strings.write_string(&sb, "    read_only: true\n")
		if svc.init do strings.write_string(&sb, "    init: true\n")
		if svc.stdin_open do strings.write_string(&sb, "    stdin_open: true\n")
		if svc.tty do strings.write_string(&sb, "    tty: true\n")
		if len(svc.env_files) > 0 {
			strings.write_string(&sb, "    env_file:\n")
			for ef in svc.env_files {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, ef)
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.environment) > 0 {
			strings.write_string(&sb, "    environment:\n")
			for kv in svc.environment {
				fmt.sbprintf(&sb, "      %s: ", kv.key)
				if kv.has_value {
					write_yaml_quoted(&sb, kv.value)
				} else {
					strings.write_string(&sb, "null")
				}
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.ports) > 0 {
			strings.write_string(&sb, "    ports:\n")
			for p in svc.ports {
				spec := format_compose_port_spec(p, context.temp_allocator)
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, spec)
				strings.write_byte(&sb, '\n')
				delete(spec, context.temp_allocator)
			}
		}
		if len(svc.volumes) > 0 {
			strings.write_string(&sb, "    volumes:\n")
			for v in svc.volumes {
				strings.write_string(&sb, "      - type: ")
				switch v.mount_type {
				case .Bind:
					strings.write_string(&sb, "bind\n")
				case .Volume:
					strings.write_string(&sb, "volume\n")
				case .Tmpfs:
					strings.write_string(&sb, "tmpfs\n")
				}
				if len(v.source) > 0 {
					strings.write_string(&sb, "        source: ")
					write_yaml_quoted(&sb, v.source)
					strings.write_byte(&sb, '\n')
				}
				strings.write_string(&sb, "        target: ")
				write_yaml_quoted(&sb, v.target)
				strings.write_byte(&sb, '\n')
				if v.read_only {
					strings.write_string(&sb, "        read_only: true\n")
				}
			}
		}
		if len(svc.tmpfs) > 0 {
			strings.write_string(&sb, "    tmpfs:\n")
			for tm in svc.tmpfs {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, tm)
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.extra_hosts) > 0 {
			strings.write_string(&sb, "    extra_hosts:\n")
			for eh in svc.extra_hosts {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, eh)
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.cap_add) > 0 {
			strings.write_string(&sb, "    cap_add:\n")
			for ca in svc.cap_add {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, ca)
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.cap_drop) > 0 {
			strings.write_string(&sb, "    cap_drop:\n")
			for cd in svc.cap_drop {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, cd)
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.depends_on) > 0 {
			strings.write_string(&sb, "    depends_on:\n")
			for d in svc.depends_on {
				fmt.sbprintf(&sb, "      %s:\n        condition: %s\n", d.service, d.condition)
			}
		}
		if len(svc.network_mode) > 0 {
			strings.write_string(&sb, "    network_mode: ")
			write_yaml_quoted(&sb, svc.network_mode)
			strings.write_byte(&sb, '\n')
		} else if len(svc.networks) > 0 {
			strings.write_string(&sb, "    networks:\n")
			for sn in svc.networks {
				fmt.sbprintf(&sb, "      %s:", sn.key)
				if len(sn.aliases) > 0 {
					strings.write_string(&sb, "\n        aliases:\n")
					for al in sn.aliases {
						strings.write_string(&sb, "          - ")
						write_yaml_quoted(&sb, al)
						strings.write_byte(&sb, '\n')
					}
				} else {
					strings.write_string(&sb, " {}\n")
				}
			}
		}
		if len(svc.labels) > 0 {
			strings.write_string(&sb, "    labels:\n")
			for kv in svc.labels {
				fmt.sbprintf(&sb, "      %s: ", kv.key)
				write_yaml_quoted(&sb, kv.value)
				strings.write_byte(&sb, '\n')
			}
		}
		if len(svc.profiles) > 0 {
			strings.write_string(&sb, "    profiles:\n")
			for p in svc.profiles {
				strings.write_string(&sb, "      - ")
				write_yaml_quoted(&sb, p)
				strings.write_byte(&sb, '\n')
			}
		}
		if svc.healthcheck.has_healthcheck {
			strings.write_string(&sb, "    healthcheck:\n")
			if svc.healthcheck.disabled {
				strings.write_string(&sb, "      disable: true\n")
			}
			if len(svc.healthcheck.test) > 0 {
				strings.write_string(&sb, "      test:\n")
				for item in svc.healthcheck.test {
					strings.write_string(&sb, "        - ")
					write_yaml_quoted(&sb, item)
					strings.write_byte(&sb, '\n')
				}
			}
			if len(svc.healthcheck.interval) > 0 {
				strings.write_string(&sb, "      interval: ")
				write_yaml_quoted(&sb, svc.healthcheck.interval)
				strings.write_byte(&sb, '\n')
			}
			if len(svc.healthcheck.timeout) > 0 {
				strings.write_string(&sb, "      timeout: ")
				write_yaml_quoted(&sb, svc.healthcheck.timeout)
				strings.write_byte(&sb, '\n')
			}
			if len(svc.healthcheck.start_period) > 0 {
				strings.write_string(&sb, "      start_period: ")
				write_yaml_quoted(&sb, svc.healthcheck.start_period)
				strings.write_byte(&sb, '\n')
			}
			if len(svc.healthcheck.start_interval) > 0 {
				strings.write_string(&sb, "      start_interval: ")
				write_yaml_quoted(&sb, svc.healthcheck.start_interval)
				strings.write_byte(&sb, '\n')
			}
			if svc.healthcheck.retries > 0 {
				fmt.sbprintf(&sb, "      retries: %d\n", svc.healthcheck.retries)
			}
		}
	}

	if len(proj.networks) > 0 || proj.uses_default_network {
		strings.write_string(&sb, "networks:\n")
		wrote_default := false
		for n in proj.networks {
			if n.key == "default" do wrote_default = true
			fmt.sbprintf(&sb, "  %s:\n    name: ", n.key)
			write_yaml_quoted(&sb, n.resolved_name)
			strings.write_byte(&sb, '\n')
			if n.external {
				strings.write_string(&sb, "    external: true\n")
			}
		}
		if proj.uses_default_network && !wrote_default {
			strings.write_string(&sb, "  default:\n    name: ")
			write_yaml_quoted(&sb, proj.default_network_name)
			strings.write_byte(&sb, '\n')
		}
	}

	if len(proj.volumes) > 0 {
		strings.write_string(&sb, "volumes:\n")
		for v in proj.volumes {
			fmt.sbprintf(&sb, "  %s:\n    name: ", v.key)
			write_yaml_quoted(&sb, v.resolved_name)
			strings.write_byte(&sb, '\n')
			if v.external {
				strings.write_string(&sb, "    external: true\n")
			}
		}
	}

	return strings.to_string(sb)
}

// =============================================================================
// Compose Config JSON Renderer
// =============================================================================

@(private = "file")
json_is_valid_number :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	i := 0
	if s[i] == '-' {
		i += 1
		if i >= len(s) do return false
	}
	if s[i] == '0' {
		i += 1
	} else if s[i] >= '1' && s[i] <= '9' {
		for i < len(s) && s[i] >= '0' && s[i] <= '9' do i += 1
	} else {
		return false
	}
	if i < len(s) && s[i] == '.' {
		i += 1
		if i >= len(s) || s[i] < '0' || s[i] > '9' do return false
		for i < len(s) && s[i] >= '0' && s[i] <= '9' do i += 1
	}
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		i += 1
		if i < len(s) && (s[i] == '+' || s[i] == '-') do i += 1
		if i >= len(s) || s[i] < '0' || s[i] > '9' do return false
		for i < len(s) && s[i] >= '0' && s[i] <= '9' do i += 1
	}
	return i == len(s)
}

@(private = "file")
write_json_indent :: proc(sb: ^strings.Builder, depth: int) {
	for _ in 0 ..< depth {
		strings.write_string(sb, "  ")
	}
}

@(private = "file")
write_json_field_prefix :: proc(sb: ^strings.Builder, depth: int, first: ^bool, key: string) {
	if !first^ {
		strings.write_string(sb, ",\n")
	} else {
		strings.write_byte(sb, '\n')
		first^ = false
	}
	write_json_indent(sb, depth)
	write_json_escaped_string(sb, key)
	strings.write_string(sb, ": ")
}

@(private = "file")
write_json_string_array :: proc(sb: ^strings.Builder, items: []string, depth: int) {
	if len(items) == 0 {
		strings.write_string(sb, "[]")
		return
	}
	strings.write_string(sb, "[\n")
	for item, idx in items {
		if idx > 0 {
			strings.write_string(sb, ",\n")
		}
		write_json_indent(sb, depth + 1)
		write_json_escaped_string(sb, item)
	}
	strings.write_byte(sb, '\n')
	write_json_indent(sb, depth)
	strings.write_byte(sb, ']')
}

render_compose_config_json :: proc(proj: ^Compose_Project, allocator := context.allocator) -> string {
	return render_compose_config_json_for_profiles(proj, nil, allocator)
}

render_compose_config_json_for_profiles :: proc(
	proj: ^Compose_Project,
	active_profiles: []string,
	allocator := context.allocator,
) -> string {
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '{')
	top_first := true

	write_json_field_prefix(&sb, 1, &top_first, "name")
	write_json_escaped_string(&sb, proj.name)

	write_json_field_prefix(&sb, 1, &top_first, "services")
	strings.write_byte(&sb, '{')
	svcs_first := true
	for &svc in proj.services {
		if !compose_service_matches_profiles(svc, active_profiles) {
			continue
		}
		write_json_field_prefix(&sb, 2, &svcs_first, svc.name)
		strings.write_byte(&sb, '{')
		svc_first := true

		if len(svc.image) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "image")
			write_json_escaped_string(&sb, svc.image)
		}
		if svc.build.has_build {
			write_json_field_prefix(&sb, 3, &svc_first, "build")
			strings.write_byte(&sb, '{')
			b_first := true
			write_json_field_prefix(&sb, 4, &b_first, "context")
			write_json_escaped_string(&sb, svc.build.context_dir)
			if len(svc.build.dockerfile) > 0 {
				write_json_field_prefix(&sb, 4, &b_first, "dockerfile")
				write_json_escaped_string(&sb, svc.build.dockerfile)
			}
			if len(svc.build.target) > 0 {
				write_json_field_prefix(&sb, 4, &b_first, "target")
				write_json_escaped_string(&sb, svc.build.target)
			}
			if len(svc.build.args) > 0 {
				write_json_field_prefix(&sb, 4, &b_first, "args")
				strings.write_byte(&sb, '{')
				ba_first := true
				for kv in svc.build.args {
					write_json_field_prefix(&sb, 5, &ba_first, kv.key)
					if kv.has_value {
						write_json_escaped_string(&sb, kv.value)
					} else {
						strings.write_string(&sb, "null")
					}
				}
				strings.write_byte(&sb, '\n')
				write_json_indent(&sb, 4)
				strings.write_byte(&sb, '}')
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 3)
			strings.write_byte(&sb, '}')
		}
		if len(svc.container_name) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "container_name")
			write_json_escaped_string(&sb, svc.container_name)
		}
		if svc.has_entrypoint {
			write_json_field_prefix(&sb, 3, &svc_first, "entrypoint")
			write_json_string_array(&sb, svc.entrypoint[:], 3)
		}
		if svc.has_command && len(svc.command) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "command")
			write_json_string_array(&sb, svc.command[:], 3)
		}
		if len(svc.working_dir) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "working_dir")
			write_json_escaped_string(&sb, svc.working_dir)
		}
		if len(svc.user) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "user")
			write_json_escaped_string(&sb, svc.user)
		}
		if len(svc.hostname) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "hostname")
			write_json_escaped_string(&sb, svc.hostname)
		}
		if len(svc.restart) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "restart")
			write_json_escaped_string(&sb, svc.restart)
		}
		if len(svc.cpus) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "cpus")
			if json_is_valid_number(svc.cpus) {
				strings.write_string(&sb, svc.cpus)
			} else {
				write_json_escaped_string(&sb, svc.cpus)
			}
		}
		if len(svc.mem_limit) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "mem_limit")
			write_json_escaped_string(&sb, svc.mem_limit)
		}
		if svc.read_only {
			write_json_field_prefix(&sb, 3, &svc_first, "read_only")
			strings.write_string(&sb, "true")
		}
		if svc.init {
			write_json_field_prefix(&sb, 3, &svc_first, "init")
			strings.write_string(&sb, "true")
		}
		if svc.stdin_open {
			write_json_field_prefix(&sb, 3, &svc_first, "stdin_open")
			strings.write_string(&sb, "true")
		}
		if svc.tty {
			write_json_field_prefix(&sb, 3, &svc_first, "tty")
			strings.write_string(&sb, "true")
		}
		if len(svc.env_files) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "env_file")
			write_json_string_array(&sb, svc.env_files[:], 3)
		}
		if len(svc.environment) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "environment")
			strings.write_byte(&sb, '{')
			env_first := true
			for kv in svc.environment {
				write_json_field_prefix(&sb, 4, &env_first, kv.key)
				if kv.has_value {
					write_json_escaped_string(&sb, kv.value)
				} else {
					strings.write_string(&sb, "null")
				}
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 3)
			strings.write_byte(&sb, '}')
		}
		if len(svc.ports) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "ports")
			strings.write_string(&sb, "[\n")
			for p, pi in svc.ports {
				if pi > 0 {
					strings.write_string(&sb, ",\n")
				}
				write_json_indent(&sb, 4)
				strings.write_byte(&sb, '{')
				p_first := true
				write_json_field_prefix(&sb, 5, &p_first, "mode")
				write_json_escaped_string(&sb, "ingress")
				if len(p.host_ip) > 0 {
					write_json_field_prefix(&sb, 5, &p_first, "host_ip")
					write_json_escaped_string(&sb, p.host_ip)
				}
				write_json_field_prefix(&sb, 5, &p_first, "target")
				fmt.sbprintf(&sb, "%d", p.target)
				if len(p.published) > 0 {
					write_json_field_prefix(&sb, 5, &p_first, "published")
					write_json_escaped_string(&sb, p.published)
				}
				proto := p.protocol if len(p.protocol) > 0 else "tcp"
				write_json_field_prefix(&sb, 5, &p_first, "protocol")
				write_json_escaped_string(&sb, proto)
				strings.write_byte(&sb, '\n')
				write_json_indent(&sb, 4)
				strings.write_byte(&sb, '}')
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 3)
			strings.write_byte(&sb, ']')
		}
		if len(svc.volumes) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "volumes")
			strings.write_string(&sb, "[\n")
			for v, vi in svc.volumes {
				if vi > 0 {
					strings.write_string(&sb, ",\n")
				}
				write_json_indent(&sb, 4)
				strings.write_byte(&sb, '{')
				v_first := true
				write_json_field_prefix(&sb, 5, &v_first, "type")
				switch v.mount_type {
				case .Bind:
					write_json_escaped_string(&sb, "bind")
				case .Volume:
					write_json_escaped_string(&sb, "volume")
				case .Tmpfs:
					write_json_escaped_string(&sb, "tmpfs")
				}
				if len(v.source) > 0 {
					write_json_field_prefix(&sb, 5, &v_first, "source")
					write_json_escaped_string(&sb, v.source)
				}
				write_json_field_prefix(&sb, 5, &v_first, "target")
				write_json_escaped_string(&sb, v.target)
				if v.read_only {
					write_json_field_prefix(&sb, 5, &v_first, "read_only")
					strings.write_string(&sb, "true")
				}
				strings.write_byte(&sb, '\n')
				write_json_indent(&sb, 4)
				strings.write_byte(&sb, '}')
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 3)
			strings.write_byte(&sb, ']')
		}
		if len(svc.tmpfs) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "tmpfs")
			write_json_string_array(&sb, svc.tmpfs[:], 3)
		}
		if len(svc.extra_hosts) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "extra_hosts")
			write_json_string_array(&sb, svc.extra_hosts[:], 3)
		}
		if len(svc.cap_add) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "cap_add")
			write_json_string_array(&sb, svc.cap_add[:], 3)
		}
		if len(svc.cap_drop) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "cap_drop")
			write_json_string_array(&sb, svc.cap_drop[:], 3)
		}
		if len(svc.depends_on) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "depends_on")
			strings.write_byte(&sb, '{')
			dep_first := true
			for d in svc.depends_on {
				write_json_field_prefix(&sb, 4, &dep_first, d.service)
				strings.write_byte(&sb, '{')
				df_first := true
				write_json_field_prefix(&sb, 5, &df_first, "condition")
				write_json_escaped_string(&sb, d.condition)
				write_json_field_prefix(&sb, 5, &df_first, "required")
				strings.write_string(&sb, "true" if d.required else "false")
				strings.write_byte(&sb, '\n')
				write_json_indent(&sb, 4)
				strings.write_byte(&sb, '}')
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 3)
			strings.write_byte(&sb, '}')
		}
		if len(svc.network_mode) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "network_mode")
			write_json_escaped_string(&sb, svc.network_mode)
		} else if len(svc.networks) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "networks")
			strings.write_byte(&sb, '{')
			sn_first := true
			for sn in svc.networks {
				write_json_field_prefix(&sb, 4, &sn_first, sn.key)
				if len(sn.aliases) > 0 {
					strings.write_byte(&sb, '{')
					al_first := true
					write_json_field_prefix(&sb, 5, &al_first, "aliases")
					write_json_string_array(&sb, sn.aliases[:], 5)
					strings.write_byte(&sb, '\n')
					write_json_indent(&sb, 4)
					strings.write_byte(&sb, '}')
				} else {
					strings.write_string(&sb, "{}")
				}
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 3)
			strings.write_byte(&sb, '}')
		}
		if len(svc.labels) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "labels")
			strings.write_byte(&sb, '{')
			lb_first := true
			for kv in svc.labels {
				write_json_field_prefix(&sb, 4, &lb_first, kv.key)
				write_json_escaped_string(&sb, kv.value)
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 3)
			strings.write_byte(&sb, '}')
		}
		if len(svc.profiles) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "profiles")
			write_json_string_array(&sb, svc.profiles[:], 3)
		}
		if len(svc.platform) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "platform")
			write_json_escaped_string(&sb, svc.platform)
		}
		if len(svc.pull_policy) > 0 {
			write_json_field_prefix(&sb, 3, &svc_first, "pull_policy")
			write_json_escaped_string(&sb, svc.pull_policy)
		}
		if svc.healthcheck.has_healthcheck {
			write_json_field_prefix(&sb, 3, &svc_first, "healthcheck")
			strings.write_byte(&sb, '{')
			hc_first := true
			if svc.healthcheck.disabled {
				write_json_field_prefix(&sb, 4, &hc_first, "disable")
				strings.write_string(&sb, "true")
			}
			if len(svc.healthcheck.test) > 0 {
				write_json_field_prefix(&sb, 4, &hc_first, "test")
				write_json_string_array(&sb, svc.healthcheck.test[:], 4)
			}
			if len(svc.healthcheck.interval) > 0 {
				write_json_field_prefix(&sb, 4, &hc_first, "interval")
				write_json_escaped_string(&sb, svc.healthcheck.interval)
			}
			if len(svc.healthcheck.timeout) > 0 {
				write_json_field_prefix(&sb, 4, &hc_first, "timeout")
				write_json_escaped_string(&sb, svc.healthcheck.timeout)
			}
			if len(svc.healthcheck.start_period) > 0 {
				write_json_field_prefix(&sb, 4, &hc_first, "start_period")
				write_json_escaped_string(&sb, svc.healthcheck.start_period)
			}
			if len(svc.healthcheck.start_interval) > 0 {
				write_json_field_prefix(&sb, 4, &hc_first, "start_interval")
				write_json_escaped_string(&sb, svc.healthcheck.start_interval)
			}
			if svc.healthcheck.retries > 0 {
				write_json_field_prefix(&sb, 4, &hc_first, "retries")
				fmt.sbprintf(&sb, "%d", svc.healthcheck.retries)
			}
			if !hc_first {
				strings.write_byte(&sb, '\n')
				write_json_indent(&sb, 3)
			}
			strings.write_byte(&sb, '}')
		}

		if !svc_first {
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 2)
		}
		strings.write_byte(&sb, '}')
	}
	if !svcs_first {
		strings.write_byte(&sb, '\n')
		write_json_indent(&sb, 1)
	}
	strings.write_byte(&sb, '}')

	if len(proj.networks) > 0 || proj.uses_default_network {
		write_json_field_prefix(&sb, 1, &top_first, "networks")
		strings.write_byte(&sb, '{')
		net_first := true
		wrote_default := false
		for n in proj.networks {
			if n.key == "default" do wrote_default = true
			write_json_field_prefix(&sb, 2, &net_first, n.key)
			strings.write_byte(&sb, '{')
			nf_first := true
			write_json_field_prefix(&sb, 3, &nf_first, "name")
			write_json_escaped_string(&sb, n.resolved_name)
			if n.external {
				write_json_field_prefix(&sb, 3, &nf_first, "external")
				strings.write_string(&sb, "true")
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 2)
			strings.write_byte(&sb, '}')
		}
		if proj.uses_default_network && !wrote_default {
			write_json_field_prefix(&sb, 2, &net_first, "default")
			strings.write_byte(&sb, '{')
			nf_first := true
			write_json_field_prefix(&sb, 3, &nf_first, "name")
			write_json_escaped_string(&sb, proj.default_network_name)
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 2)
			strings.write_byte(&sb, '}')
		}
		if !net_first {
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 1)
		}
		strings.write_byte(&sb, '}')
	}

	if len(proj.volumes) > 0 {
		write_json_field_prefix(&sb, 1, &top_first, "volumes")
		strings.write_byte(&sb, '{')
		vol_first := true
		for v in proj.volumes {
			write_json_field_prefix(&sb, 2, &vol_first, v.key)
			strings.write_byte(&sb, '{')
			vf_first := true
			write_json_field_prefix(&sb, 3, &vf_first, "name")
			write_json_escaped_string(&sb, v.resolved_name)
			if v.external {
				write_json_field_prefix(&sb, 3, &vf_first, "external")
				strings.write_string(&sb, "true")
			}
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 2)
			strings.write_byte(&sb, '}')
		}
		if !vol_first {
			strings.write_byte(&sb, '\n')
			write_json_indent(&sb, 1)
		}
		strings.write_byte(&sb, '}')
	}

	strings.write_string(&sb, "\n}\n")
	return strings.to_string(sb)
}
