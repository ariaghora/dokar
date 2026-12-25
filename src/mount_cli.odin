package dokar

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

import "vmm"

@(private)
HOST_REALPATH_BUF_SIZE :: 4096

destroy_bind_mount :: proc(m: ^vmm.Bind_Mount, allocator := context.allocator) {
	delete(m.volume_name, allocator)
	delete(m.host_path, allocator)
	delete(m.guest_path, allocator)
	m^ = {}
}

destroy_bind_mounts :: proc(mounts: []vmm.Bind_Mount, allocator := context.allocator) {
	for &m in mounts {
		destroy_bind_mount(&m, allocator)
	}
}

@(private)
is_bind_mount_host_path :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if s[0] == '/' || s[0] == '.' || s[0] == '~' {
		return true
	}
	return strings.contains_rune(s, '/')
}

is_docker_sock_host_path :: proc(path: string) -> bool {
	return path == "/var/run/docker.sock" || path == "/run/docker.sock" || path == "/private/var/run/docker.sock"
}

find_docker_sock_mount :: proc(mounts: []vmm.Bind_Mount) -> (found: bool, read_only: bool) {
	for m in mounts {
		if m.kind == .Docker_Sock {
			return true, m.read_only
		}
	}
	return false, false
}

@(private)
resolve_host_bind_path :: proc(
	host_raw: string,
	cwd: string,
	allocator := context.allocator,
) -> (
	resolved: string,
	err_msg: string,
	ok: bool,
) {
	if host_raw[0] == '/' {
		ch, ch_err := filepath.clean(host_raw, allocator)
		if ch_err != nil {
			return "", strings.clone("failed to normalize host path", allocator), false
		}
		return ch, "", true
	}
	if host_raw[0] == '~' {
		if len(host_raw) > 1 && host_raw[1] != '/' {
			return "", fmt.aprintf("unsupported '~' host path '%s' (expected '~' or '~/...')", host_raw, allocator = allocator), false
		}
		home, has_home := os.lookup_env("HOME", allocator)
		defer delete(home, allocator)
		if !has_home || len(home) == 0 {
			return "", strings.clone("cannot expand '~' in mount source: HOME is not set", allocator), false
		}
		expanded := strings.clone(home, allocator) if len(host_raw) == 1 else fmt.aprintf("%s%s", home, host_raw[1:], allocator = allocator)
		defer delete(expanded, allocator)
		ch, ch_err := filepath.clean(expanded, allocator)
		if ch_err != nil {
			return "", strings.clone("failed to normalize '~' host path", allocator), false
		}
		return ch, "", true
	}

	joined := fmt.aprintf("%s/%s", cwd, host_raw, allocator = allocator) if len(cwd) > 0 else strings.clone(host_raw, allocator)
	defer delete(joined, allocator)
	ch, ch_err := filepath.clean(joined, allocator)
	if ch_err != nil {
		return "", strings.clone("failed to normalize relative host path", allocator), false
	}
	return ch, "", true
}

// Parses a Docker-compatible volume or bind mount specification:
//   <host_path>:<container_path>[:<opts>]   (host directory or single-file bind mount)
//   <volume_name>:<container_path>[:<opts>] (named volume: [a-zA-Z0-9][a-zA-Z0-9_.-]*)
//   <container_path>                        (anonymous volume, must start with '/')
// where <opts> is a comma-separated list of ro, rw, cached, delegated, consistent, z, or Z.
parse_volume_spec :: proc(
	raw: string,
	cwd: string,
	allocator := context.allocator,
) -> (
	mount: vmm.Bind_Mount,
	err_msg: string,
	ok: bool,
) {
	if len(raw) == 0 {
		return {}, strings.clone("volume spec cannot be empty (expected <source>:<container_path>[:ro|rw] or <container_path>)", allocator), false
	}
	if strings.contains_rune(raw, 0) {
		return {}, strings.clone("volume spec cannot contain NUL byte", allocator), false
	}

	first_colon := strings.index_byte(raw, ':')
	if first_colon < 0 {
		// Anonymous volume syntax: -v /container/path
		if raw[0] != '/' {
			return {}, fmt.aprintf("invalid volume spec '%s': missing ':' separator (expected <source>:<container_path>[:ro|rw] or absolute <container_path>)", raw, allocator = allocator), false
		}
		cleaned_anon, ca_err := filepath.clean(raw, allocator)
		if ca_err != nil {
			return {}, strings.clone("failed to normalize container path", allocator), false
		}
		if len(cleaned_anon) == 0 || cleaned_anon == "/" {
			delete(cleaned_anon, allocator)
			return {}, fmt.aprintf("invalid volume spec '%s': container path cannot be root '/'", raw, allocator = allocator), false
		}
		return vmm.Bind_Mount{
			kind         = .Volume,
			guest_path   = cleaned_anon,
			is_anonymous = true,
		}, "", true
	}

	host_raw := raw[:first_colon]
	rest := raw[first_colon + 1:]

	guest_raw := rest
	opts_raw := ""
	has_opts := false
	if second_colon := strings.index_byte(rest, ':'); second_colon >= 0 {
		guest_raw = rest[:second_colon]
		opts_raw = rest[second_colon + 1:]
		has_opts = true
		if strings.index_byte(opts_raw, ':') >= 0 {
			return {}, fmt.aprintf("invalid volume spec format '%s': too many ':' segments (expected <host_path>:<container_path>[:opts])", raw, allocator = allocator), false
		}
	}

	if len(host_raw) == 0 {
		return {}, fmt.aprintf("invalid volume spec '%s': host path cannot be empty", raw, allocator = allocator), false
	}
	is_host_path := is_bind_mount_host_path(host_raw)
	if !is_host_path && !is_valid_volume_name(host_raw) {
		return {}, fmt.aprintf(
			"invalid volume name '%s' in '%s': volume names must match [a-zA-Z0-9][a-zA-Z0-9_.-]* (or prefix host paths with '/', './', '../', or '~/')",
			host_raw, raw, allocator = allocator,
		), false
	}

	if len(guest_raw) == 0 {
		return {}, fmt.aprintf("invalid volume spec '%s': container path cannot be empty", raw, allocator = allocator), false
	}
	if guest_raw[0] != '/' {
		return {}, fmt.aprintf("invalid volume spec '%s': container path '%s' must be an absolute path starting with '/'", raw, guest_raw, allocator = allocator), false
	}

	cleaned_guest, cg_err := filepath.clean(guest_raw, allocator)
	if cg_err != nil {
		return {}, strings.clone("failed to normalize container path", allocator), false
	}
	if len(cleaned_guest) == 0 || cleaned_guest == "/" {
		delete(cleaned_guest, allocator)
		return {}, fmt.aprintf("invalid volume spec '%s': container path cannot be root '/'", raw, allocator = allocator), false
	}

	read_only := false
	if has_opts {
		if len(opts_raw) == 0 {
			delete(cleaned_guest, allocator)
			return {}, fmt.aprintf("invalid volume spec '%s': empty mount option after ':'", raw, allocator = allocator), false
		}
		has_ro := false
		has_rw := false
		rem := opts_raw
		for {
			comma := strings.index_byte(rem, ',')
			tok := rem if comma < 0 else rem[:comma]
			if len(tok) == 0 {
				delete(cleaned_guest, allocator)
				return {}, fmt.aprintf("invalid volume spec '%s': empty mount option in '%s'", raw, opts_raw, allocator = allocator), false
			}
			switch tok {
			case "ro":
				has_ro = true
			case "rw":
				has_rw = true
			case "cached", "delegated", "consistent", "z", "Z":
				// Accepted Docker macOS/SELinux compatibility options (no-op for virtio-fs).
			case:
				delete(cleaned_guest, allocator)
				return {}, fmt.aprintf("unknown volume mount option '%s' in '%s' (supported: ro, rw, cached, delegated, consistent, z, Z)", tok, raw, allocator = allocator), false
			}
			if comma < 0 {
				break
			}
			rem = rem[comma + 1:]
		}
		if has_ro && has_rw {
			delete(cleaned_guest, allocator)
			return {}, fmt.aprintf("conflicting volume mount options 'ro' and 'rw' in '%s'", raw, allocator = allocator), false
		}
		read_only = has_ro
	}

	if !is_host_path {
		return vmm.Bind_Mount{
			kind        = .Volume,
			volume_name = strings.clone(host_raw, allocator),
			guest_path  = cleaned_guest,
			read_only   = read_only,
		}, "", true
	}

	resolved_host, rerr, rok := resolve_host_bind_path(host_raw, cwd, allocator)
	if !rok {
		delete(cleaned_guest, allocator)
		return {}, rerr, false
	}
	mkind := vmm.Mount_Kind.Docker_Sock if is_docker_sock_host_path(resolved_host) else vmm.Mount_Kind.Bind
	return vmm.Bind_Mount{
		kind       = mkind,
		host_path  = resolved_host,
		guest_path = cleaned_guest,
		read_only  = read_only,
	}, "", true
}

// Validates that host_path exists and is either a directory or a regular file on the host,
// returning its canonical symlink-resolved absolute path and whether it is a single file.
validate_bind_mount_host_path :: proc(
	host_path: string,
	allocator := context.allocator,
) -> (
	canonical_path: string,
	is_file: bool,
	err_msg: string,
	ok: bool,
) {
	if len(host_path) == 0 {
		return "", false, strings.clone("bind mount host path cannot be empty", allocator), false
	}
	if strings.contains_rune(host_path, 0) {
		return "", false, strings.clone("bind mount host path cannot contain NUL byte", allocator), false
	}

	cpath := strings.clone_to_cstring(host_path, allocator)
	defer delete(cpath, allocator)

	st: posix.stat_t
	if posix.stat(cpath, &st) != .OK {
		e := posix.errno()
		if e == .ENOENT {
			return "", false, fmt.aprintf("bind mount host path '%s' does not exist", host_path, allocator = allocator), false
		}
		if e == .ENOTDIR {
			return "", false, fmt.aprintf("bind mount host path '%s' has a non-directory path component", host_path, allocator = allocator), false
		}
		return "", false, fmt.aprintf("cannot stat bind mount host path '%s' (errno=%v)", host_path, e, allocator = allocator), false
	}

	is_dir := posix.S_ISDIR(st.st_mode)
	is_reg := posix.S_ISREG(st.st_mode)
	if !is_dir && !is_reg {
		return "", false, fmt.aprintf("bind mount host path '%s' must be a directory or regular file", host_path, allocator = allocator), false
	}

	resolved_buf: [HOST_REALPATH_BUF_SIZE]u8
	res := posix.realpath(cpath, &resolved_buf[0])
	if res == nil {
		e := posix.errno()
		return "", false, fmt.aprintf("failed to resolve canonical path for '%s' (errno=%v)", host_path, e, allocator = allocator), false
	}

	return strings.clone(string(res), allocator), is_reg, "", true
}

// Validates that host_path exists and is a directory on the host, returning
// its canonical symlink-resolved absolute path.
validate_bind_mount_host_dir :: proc(
	host_path: string,
	allocator := context.allocator,
) -> (
	canonical_path: string,
	err_msg: string,
	ok: bool,
) {
	canon, is_file, err, vok := validate_bind_mount_host_path(host_path, allocator)
	if !vok {
		return "", err, false
	}
	if is_file {
		delete(canon, allocator)
		return "", fmt.aprintf("bind mount host path '%s' is not a directory", host_path, allocator = allocator), false
	}
	return canon, "", true
}

parse_mount_spec :: proc(
	raw: string,
	cwd: string,
	allocator := context.allocator,
) -> (
	mount: vmm.Bind_Mount,
	err_msg: string,
	ok: bool,
) {
	if len(raw) == 0 {
		return {}, strings.clone("--mount spec cannot be empty (expected type=bind|volume,source=<src>,target=<guest>[,readonly])", allocator), false
	}
	if strings.contains_rune(raw, 0) {
		return {}, strings.clone("--mount spec cannot contain NUL byte", allocator), false
	}

	has_type := false
	mount_type := ""
	has_source := false
	has_target := false
	has_ro := false
	source_raw := ""
	target_raw := ""
	read_only := false

	rem := raw
	for {
		comma := strings.index_byte(rem, ',')
		tok := rem if comma < 0 else rem[:comma]
		if len(tok) == 0 {
			return {}, fmt.aprintf("invalid --mount spec '%s': empty field", raw, allocator = allocator), false
		}

		eq := strings.index_byte(tok, '=')
		key_raw := tok if eq < 0 else tok[:eq]
		val_raw := "" if eq < 0 else tok[eq + 1:]
		has_eq := eq >= 0

		key := strings.to_lower(key_raw, context.temp_allocator)
		switch key {
		case "type":
			if has_type {
				return {}, fmt.aprintf("invalid --mount spec '%s': duplicate 'type' field", raw, allocator = allocator), false
			}
			if !has_eq || len(val_raw) == 0 {
				return {}, fmt.aprintf("invalid --mount spec '%s': 'type' requires a value (e.g. type=bind)", raw, allocator = allocator), false
			}
			if val_raw != "bind" && val_raw != "volume" {
				return {}, fmt.aprintf("unsupported --mount type '%s' in '%s' (supported: bind, volume)", val_raw, raw, allocator = allocator), false
			}
			mount_type = val_raw
			has_type = true
		case "source", "src":
			if has_source {
				return {}, fmt.aprintf("invalid --mount spec '%s': duplicate 'source' field", raw, allocator = allocator), false
			}
			if !has_eq || len(val_raw) == 0 {
				return {}, fmt.aprintf("invalid --mount spec '%s': '%s' requires a non-empty host path", raw, key_raw, allocator = allocator), false
			}
			source_raw = val_raw
			has_source = true
		case "target", "dst", "destination":
			if has_target {
				return {}, fmt.aprintf("invalid --mount spec '%s': duplicate 'target' field", raw, allocator = allocator), false
			}
			if !has_eq || len(val_raw) == 0 {
				return {}, fmt.aprintf("invalid --mount spec '%s': '%s' requires a non-empty container path", raw, key_raw, allocator = allocator), false
			}
			target_raw = val_raw
			has_target = true
		case "readonly", "ro":
			if has_ro {
				return {}, fmt.aprintf("invalid --mount spec '%s': duplicate 'readonly' field", raw, allocator = allocator), false
			}
			if !has_eq {
				read_only = true
			} else {
				val_low := strings.to_lower(val_raw, context.temp_allocator)
				switch val_low {
				case "true", "1":
					read_only = true
				case "false", "0":
					read_only = false
				case:
					return {}, fmt.aprintf("invalid --mount readonly value '%s' in '%s' (expected true, 1, false, or 0)", val_raw, raw, allocator = allocator), false
				}
			}
			has_ro = true
		case "consistency":
			if !has_eq {
				return {}, fmt.aprintf("invalid --mount spec '%s': 'consistency' requires a value", raw, allocator = allocator), false
			}
			switch val_raw {
			case "cached", "delegated", "consistent", "default":
				// Accepted Docker macOS compatibility option (no-op for virtio-fs).
			case:
				return {}, fmt.aprintf("invalid --mount consistency '%s' in '%s'", val_raw, raw, allocator = allocator), false
			}
		case:
			return {}, fmt.aprintf("unknown --mount field '%s' in '%s' (supported: type, source/src, target/dst/destination, readonly/ro)", key_raw, raw, allocator = allocator), false
		}

		if comma < 0 {
			break
		}
		rem = rem[comma + 1:]
	}

	if !has_target {
		return {}, fmt.aprintf("invalid --mount spec '%s': missing required 'target' (or 'dst'/'destination') field", raw, allocator = allocator), false
	}
	if target_raw[0] != '/' {
		return {}, fmt.aprintf("invalid --mount spec '%s': target path '%s' must be an absolute path starting with '/'", raw, target_raw, allocator = allocator), false
	}

	cleaned_target, ct_err := filepath.clean(target_raw, allocator)
	if ct_err != nil {
		return {}, strings.clone("failed to normalize --mount target path", allocator), false
	}
	if len(cleaned_target) == 0 || cleaned_target == "/" {
		delete(cleaned_target, allocator)
		return {}, fmt.aprintf("invalid --mount spec '%s': target path cannot be root '/'", raw, allocator = allocator), false
	}

	// Determine effective mount kind: explicit type=bind|volume, or infer from source
	// (host path -> bind; omitted or bare volume name -> volume, matching Docker default).
	is_volume := false
	if has_type {
		is_volume = (mount_type == "volume")
	} else if !has_source || !is_bind_mount_host_path(source_raw) {
		is_volume = true
	}

	if is_volume {
		if !has_source {
			return vmm.Bind_Mount{
				kind         = .Volume,
				guest_path   = cleaned_target,
				read_only    = read_only,
				is_anonymous = true,
			}, "", true
		}
		if !is_valid_volume_name(source_raw) {
			delete(cleaned_target, allocator)
			return {}, fmt.aprintf(
				"invalid --mount volume source '%s' in '%s': volume names must match [a-zA-Z0-9][a-zA-Z0-9_.-]*",
				source_raw, raw, allocator = allocator,
			), false
		}
		return vmm.Bind_Mount{
			kind        = .Volume,
			volume_name = strings.clone(source_raw, allocator),
			guest_path  = cleaned_target,
			read_only   = read_only,
		}, "", true
	}

	if !has_source {
		delete(cleaned_target, allocator)
		return {}, fmt.aprintf("invalid --mount spec '%s': missing required 'source' (or 'src') field", raw, allocator = allocator), false
	}
	resolved_host, rerr, rok := resolve_host_bind_path(source_raw, cwd, allocator)
	if !rok {
		delete(cleaned_target, allocator)
		return {}, rerr, false
	}
	mkind := vmm.Mount_Kind.Docker_Sock if is_docker_sock_host_path(resolved_host) else vmm.Mount_Kind.Bind
	return vmm.Bind_Mount{
		kind       = mkind,
		host_path  = resolved_host,
		guest_path = cleaned_target,
		read_only  = read_only,
	}, "", true
}

validate_and_canonicalize_bind_mounts :: proc(
	mounts: []vmm.Bind_Mount,
	allocator := context.allocator,
	volumes_dir: string = "",
	materialize_volumes: bool = true,
) -> (
	canonical: []vmm.Bind_Mount,
	err_msg: string,
	ok: bool,
) {
	fs_count := 0
	docker_sock_count := 0
	for m in mounts {
		switch m.kind {
		case .Docker_Sock:
			docker_sock_count += 1
		case .Bind:
			if is_docker_sock_host_path(m.host_path) {
				docker_sock_count += 1
			} else {
				fs_count += 1
			}
		case .Volume:
			fs_count += 1
		}
	}
	if fs_count > vmm.MAX_BIND_MOUNTS {
		return nil, fmt.aprintf(
			"too many bind mounts (%d specified, maximum is %d)",
			fs_count,
			vmm.MAX_BIND_MOUNTS,
			allocator = allocator,
		), false
	}
	if docker_sock_count > 1 {
		return nil, strings.clone("at most one Docker socket mount (/var/run/docker.sock) is supported per container", allocator), false
	}
	for i := 0; i < len(mounts); i += 1 {
		for j := i + 1; j < len(mounts); j += 1 {
			if mounts[i].guest_path == mounts[j].guest_path {
				return nil, fmt.aprintf(
					"duplicate bind mount target '%s'",
					mounts[i].guest_path,
					allocator = allocator,
				), false
			}
		}
	}
	if len(mounts) == 0 {
		return nil, "", true
	}

	out := make([dynamic]vmm.Bind_Mount, 0, len(mounts), allocator)
	for m in mounts {
		switch m.kind {
		case .Docker_Sock:
			append(&out, vmm.Bind_Mount{
				kind       = .Docker_Sock,
				host_path  = strings.clone(m.host_path, allocator),
				guest_path = strings.clone(m.guest_path, allocator),
				read_only  = m.read_only,
			})
		case .Volume:
			vol_name: string
			if m.is_anonymous || len(m.volume_name) == 0 {
				vol_name = generate_anonymous_volume_name(allocator) if materialize_volumes else strings.clone("", allocator)
			} else {
				if !is_valid_volume_name(m.volume_name) {
					destroy_bind_mounts(out[:], allocator)
					delete(out)
					return nil, fmt.aprintf("invalid volume name '%s'", m.volume_name, allocator = allocator), false
				}
				vol_name = strings.clone(m.volume_name, allocator)
			}
			host_mp := ""
			if materialize_volumes {
				mp, verr, vok := ensure_named_volume(volumes_dir, vol_name, allocator)
				if !vok {
					delete(vol_name, allocator)
					destroy_bind_mounts(out[:], allocator)
					delete(out)
					return nil, verr, false
				}
				host_mp = mp
			}
			append(&out, vmm.Bind_Mount{
				kind         = .Volume,
				volume_name  = vol_name,
				host_path    = host_mp,
				guest_path   = strings.clone(m.guest_path, allocator),
				read_only    = m.read_only,
				is_file      = false,
				is_anonymous = m.is_anonymous,
			})
		case .Bind:
			if is_docker_sock_host_path(m.host_path) {
				append(&out, vmm.Bind_Mount{
					kind       = .Docker_Sock,
					host_path  = strings.clone(m.host_path, allocator),
					guest_path = strings.clone(m.guest_path, allocator),
					read_only  = m.read_only,
				})
				continue
			}
			canon_host, is_file, verr, vok := validate_bind_mount_host_path(m.host_path, allocator)
			if !vok {
				destroy_bind_mounts(out[:], allocator)
				delete(out)
				return nil, verr, false
			}
			append(&out, vmm.Bind_Mount{
				kind       = .Bind,
				host_path  = canon_host,
				guest_path = strings.clone(m.guest_path, allocator),
				read_only  = m.read_only,
				is_file    = is_file,
			})
		}
	}
	return out[:], "", true
}

@(private)
env_entry_key :: proc(entry: string) -> string {
	if eq := strings.index_byte(entry, '='); eq >= 0 {
		return entry[:eq]
	}
	return entry
}

upsert_env_entry :: proc(
	envs: ^[dynamic]string,
	entry: string,
	allocator := context.allocator,
) {
	key := env_entry_key(entry)
	for existing, idx in envs^ {
		if env_entry_key(existing) == key {
			delete(existing, allocator)
			envs[idx] = strings.clone(entry, allocator)
			return
		}
	}
	append(envs, strings.clone(entry, allocator))
}

parse_env_file_contents :: proc(
	contents: string,
	lookup_env: Env_Lookup_Fn,
	out: ^[dynamic]string,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	rem := contents
	line_no := 0
	for {
		line_no += 1
		nl := strings.index_byte(rem, '\n')
		line := rem if nl < 0 else rem[:nl]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		if strings.index_byte(line, 0) >= 0 {
			return fmt.aprintf("invalid env-file line %d: NUL byte is not allowed", line_no, allocator = allocator), false
		}

		trimmed := strings.trim_space(line)
		if len(trimmed) > 0 && trimmed[0] != '#' {
			left_trimmed := strings.trim_left(line, " \t")
			if eq := strings.index_byte(left_trimmed, '='); eq >= 0 {
				key := strings.trim_space(left_trimmed[:eq])
				if len(key) == 0 {
					return fmt.aprintf("invalid env-file line %d: empty variable name", line_no, allocator = allocator), false
				}
				val := left_trimmed[eq + 1:]
				kv := fmt.aprintf("%s=%s", key, val, allocator = allocator)
				defer delete(kv, allocator)
				upsert_env_entry(out, kv, allocator)
			} else {
				key := trimmed
				if lookup_env != nil {
					if val, found := lookup_env(key, allocator); found {
						defer delete(val, allocator)
						if strings.index_byte(val, 0) >= 0 {
							return fmt.aprintf("invalid env-file line %d: NUL byte is not allowed", line_no, allocator = allocator), false
						}
						kv := fmt.aprintf("%s=%s", key, val, allocator = allocator)
						defer delete(kv, allocator)
						upsert_env_entry(out, kv, allocator)
					}
				}
			}
		}

		if nl < 0 {
			break
		}
		rem = rem[nl + 1:]
	}
	return "", true
}

load_env_file_into :: proc(
	path: string,
	lookup_env: Env_Lookup_Fn,
	out: ^[dynamic]string,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	if len(path) == 0 {
		return strings.clone("--env-file requires a non-empty file path", allocator), false
	}
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return fmt.aprintf("failed to read --env-file '%s': %v", path, rerr, allocator = allocator), false
	}
	defer delete(data, allocator)

	perr, pok := parse_env_file_contents(string(data), lookup_env, out, allocator)
	if !pok {
		full := fmt.aprintf("invalid --env-file '%s': %s", path, perr, allocator = allocator)
		delete(perr, allocator)
		return full, false
	}
	return "", true
}
