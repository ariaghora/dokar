package oci

import "core:c"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// Canonical Docker Hub key written to config.json and passed to credential helpers.
DOCKER_HUB_AUTH_SERVER :: "https://index.docker.io/v1/"

CREDENTIAL_HELPER_MAX_STDOUT_BYTES   :: 64 * 1024 // 64 KiB cap on helper stdout
DEFAULT_CREDENTIAL_HELPER_TIMEOUT_MS :: 20_000    // 20s timeout on helper execution

@(private)
g_auth_config_mu: sync.Mutex
@(private)
g_auth_tmp_seq: u64

@(private)
zero_string_bytes :: proc(s: string) {
	if len(s) > 0 {
		mem.zero_explicit(raw_data(s), len(s))
	}
}

@(private)
zero_bytes :: proc(b: []u8) {
	if len(b) > 0 {
		mem.zero_explicit(raw_data(b), len(b))
	}
}

Registry_Credentials :: struct {
	username:       string,
	password:       string,
	identity_token: string,
	server_url:     string,
}

registry_credentials_destroy :: proc(creds: ^Registry_Credentials, allocator := context.allocator) {
	zero_string_bytes(creds.password)
	zero_string_bytes(creds.identity_token)
	delete(creds.username, allocator)
	delete(creds.password, allocator)
	delete(creds.identity_token, allocator)
	delete(creds.server_url, allocator)
	creds^ = {}
}

registry_credentials_clone :: proc(creds: Registry_Credentials, allocator := context.allocator) -> Registry_Credentials {
	return Registry_Credentials{
		username       = strings.clone(creds.username, allocator),
		password       = strings.clone(creds.password, allocator),
		identity_token = strings.clone(creds.identity_token, allocator),
		server_url     = strings.clone(creds.server_url, allocator),
	}
}

registry_credentials_empty :: proc(creds: Registry_Credentials) -> bool {
	return len(creds.username) == 0 && len(creds.password) == 0 && len(creds.identity_token) == 0
}

credentials_to_basic_auth_header :: proc(
	creds: Registry_Credentials,
	allocator := context.allocator,
) -> (header: string, ok: bool) {
	if len(creds.username) == 0 && len(creds.password) == 0 {
		return "", false
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	raw := fmt.aprintf("%s:%s", creds.username, creds.password, allocator = a)
	defer zero_string_bytes(raw)
	encoded := base64.encode(transmute([]u8)raw, allocator = a)
	defer zero_string_bytes(encoded)
	return fmt.aprintf("Basic %s", encoded, allocator = allocator), true
}

Credential_Helper_Action :: enum u8 {
	Get,
	Store,
	Erase,
}

// Injectable hook for executing docker-credential-<helper> binaries.
// Tests can override this (or set helper_search_path to a temp mock script dir)
// without ever touching the host OS keychain.
Credential_Helper_Exec_Proc :: #type proc(
	user_data: rawptr,
	helper_name: string,
	action: Credential_Helper_Action,
	stdin_data: string,
	allocator: mem.Allocator,
) -> (
	stdout_data: string,
	exit_code: int,
	ok: bool,
)

Auth_Options :: struct {
	config_path:        string,
	disable_config:     bool,
	helper_exec:        Credential_Helper_Exec_Proc,
	helper_userdata:    rawptr,
	helper_search_path: string,
	helper_timeout_ms:  int,
}

Login_Options :: struct {
	client:          HTTP_Client,
	insecure_http:   bool,
	timeout_seconds: i64,
}

// =============================================================================
// Registry Host Normalization (Docker CLI Conventions)
// =============================================================================

// Normalizes any Docker registry reference or URL to its canonical host[:port],
// mapping Docker Hub aliases ("", "docker.io", "index.docker.io",
// "https://index.docker.io/v1/", "registry-1.docker.io", "registry.hub.docker.com")
// to DEFAULT_REGISTRY ("registry-1.docker.io").
normalize_auth_registry :: proc(raw: string, allocator := context.allocator) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return strings.clone(DEFAULT_REGISTRY, allocator)
	}
	norm, _, ok := canonicalize_registry_host(s, "https", true, allocator)
	if !ok {
		return ""
	}
	return norm
}

// Returns the canonical key stored in Docker's config.json `auths` / credential store:
// "https://index.docker.io/v1/" for Docker Hub, or normalized host[:port] for all other registries.
docker_config_auth_key :: proc(registry: string, allocator := context.allocator) -> string {
	norm := normalize_auth_registry(registry, allocator)
	if norm == DEFAULT_REGISTRY {
		delete(norm, allocator)
		return strings.clone(DOCKER_HUB_AUTH_SERVER, allocator)
	}
	return norm
}

registry_key_matches :: proc(entry_key: string, target_registry: string) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	k_norm := normalize_auth_registry(entry_key, a)
	t_norm := normalize_auth_registry(target_registry, a)
	if len(k_norm) == 0 || len(t_norm) == 0 {
		return false
	}
	return k_norm == t_norm
}

// Parses a `dokar login`/`logout` server argument into effective scheme, host[:port],
// and canonical Docker config key.
parse_login_server :: proc(
	raw_server: string,
	insecure_http := false,
	allocator := context.allocator,
) -> (
	scheme: string,
	host: string,
	config_key: string,
	ok: bool,
) {
	s := strings.trim_space(raw_server)
	if len(s) == 0 {
		return strings.clone("http" if insecure_http else "https", allocator),
			strings.clone(DEFAULT_REGISTRY, allocator),
			strings.clone(DOCKER_HUB_AUTH_SERVER, allocator),
			true
	}

	scheme_hint := "http" if insecure_http else "https"
	norm_host, eff_scheme, cok := canonicalize_registry_host(s, scheme_hint, true, allocator)
	if !cok {
		return "", "", "", false
	}
	cfg_key := docker_config_auth_key(norm_host, allocator)
	return strings.clone(eff_scheme, allocator), norm_host, cfg_key, true
}

// =============================================================================
// Docker Config Path Resolution ($DOKAR_CONFIG -> $DOCKER_CONFIG -> ~/.docker)
// =============================================================================

resolve_docker_config_path :: proc(config_path := "", allocator := context.allocator) -> (path: string, ok: bool) {
	if len(config_path) > 0 {
		return strings.clone(config_path, allocator), true
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	dokar_cfg_dir := os.get_env("DOKAR_CONFIG", a)
	if len(dokar_cfg_dir) > 0 {
		return fmt.aprintf("%s/config.json", strings.trim_right(dokar_cfg_dir, "/"), allocator = allocator), true
	}

	docker_cfg_dir := os.get_env("DOCKER_CONFIG", a)
	if len(docker_cfg_dir) > 0 {
		return fmt.aprintf("%s/config.json", strings.trim_right(docker_cfg_dir, "/"), allocator = allocator), true
	}

	home := os.get_env("HOME", a)
	if len(home) == 0 {
		return "", false
	}
	return fmt.aprintf("%s/.docker/config.json", strings.trim_right(home, "/"), allocator = allocator), true
}

// =============================================================================
// Docker Credential Helper Execution (docker-credential-<helper>)
// =============================================================================

@(private)
credential_helper_action_str :: proc(action: Credential_Helper_Action) -> string {
	switch action {
	case .Get:   return "get"
	case .Store: return "store"
	case .Erase: return "erase"
	}
	return "get"
}

// Strictly validates credential helper suffix against [A-Za-z0-9._-]+ (non-empty, not "." or "..").
is_valid_credential_helper_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 || name == "." || name == ".." {
		return false
	}
	for i := 0; i < len(name); i += 1 {
		ch := name[i]
		valid := (ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '.' || ch == '_' || ch == '-'
		if !valid {
			return false
		}
	}
	return true
}

@(private)
is_safe_executable_helper :: proc(dir: string, bin_path: string, scratch: mem.Allocator) -> bool {
	if len(dir) == 0 || dir[0] != '/' || len(bin_path) == 0 {
		return false
	}
	cdir := strings.clone_to_cstring(dir, scratch)
	dir_st: posix.stat_t
	if posix.stat(cdir, &dir_st) != .OK {
		return false
	}
	if !posix.S_ISDIR(dir_st.st_mode) || (.IWOTH in dir_st.st_mode) {
		return false
	}

	cbin := strings.clone_to_cstring(bin_path, scratch)
	bin_st: posix.stat_t
	// Use lstat so symlinks (and non-regular files such as FIFOs/sockets/dirs) are rejected.
	if posix.lstat(cbin, &bin_st) != .OK {
		return false
	}
	if !posix.S_ISREG(bin_st.st_mode) || (.IWOTH in bin_st.st_mode) {
		return false
	}
	return posix.access(cbin, {.X_OK}) == .OK
}

@(private)
find_credential_helper_binary :: proc(
	helper_name: string,
	search_path: string,
	allocator: mem.Allocator,
) -> (exe_path: string, found: bool) {
	if !is_valid_credential_helper_name(helper_name) {
		return "", false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	bin_name := fmt.aprintf("docker-credential-%s", helper_name, allocator = a)
	path_env := search_path
	if len(path_env) == 0 {
		path_env = os.get_env("PATH", a)
	}
	if len(path_env) == 0 {
		return "", false
	}

	rest := path_env
	for len(rest) > 0 {
		colon := strings.index_byte(rest, ':')
		dir := rest[:colon] if colon >= 0 else rest
		rest = rest[colon + 1:] if colon >= 0 else ""
		// Skip empty and non-absolute PATH entries (e.g. "." or relative paths).
		if len(dir) == 0 || dir[0] != '/' {
			continue
		}
		trimmed_dir := strings.trim_right(dir, "/")
		cand := fmt.aprintf("%s/%s", trimmed_dir, bin_name, allocator = a)
		if is_safe_executable_helper(dir, cand, a) {
			return strings.clone(cand, allocator), true
		}
	}
	return "", false
}

@(private)
set_fd_nonblock :: proc(fd: posix.FD) {
	flags := posix.fcntl(fd, .GETFL)
	if flags >= 0 {
		_ = posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
	}
}

// Default credential helper runner executing `docker-credential-<helper> <get|store|erase>`.
default_credential_helper_exec :: proc(
	user_data: rawptr,
	helper_name: string,
	action: Credential_Helper_Action,
	stdin_data: string,
	allocator: mem.Allocator,
) -> (
	stdout_data: string,
	exit_code: int,
	ok: bool,
) {
	search_path := ""
	if user_data != nil {
		search_path = (^string)(user_data)^
	}
	return default_credential_helper_exec_with_timeout(
		search_path,
		helper_name,
		action,
		stdin_data,
		DEFAULT_CREDENTIAL_HELPER_TIMEOUT_MS,
		allocator,
	)
}

@(private)
default_credential_helper_exec_with_timeout :: proc(
	search_path: string,
	helper_name: string,
	action: Credential_Helper_Action,
	stdin_data: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (
	stdout_data: string,
	exit_code: int,
	ok: bool,
) {
	if !is_valid_credential_helper_name(helper_name) {
		return "", -1, false
	}
	eff_timeout_ms := timeout_ms if timeout_ms > 0 else DEFAULT_CREDENTIAL_HELPER_TIMEOUT_MS

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	exe_path, found := find_credential_helper_binary(helper_name, search_path, a)
	if !found {
		return "", -1, false
	}

	in_r, in_w, perr1 := os.pipe()
	if perr1 != nil {
		return "", -1, false
	}
	out_r, out_w, perr2 := os.pipe()
	if perr2 != nil {
		_ = os.close(in_r)
		_ = os.close(in_w)
		return "", -1, false
	}
	devnull, nerr := os.open("/dev/null", os.O_WRONLY)
	if nerr != nil {
		_ = os.close(in_r)
		_ = os.close(in_w)
		_ = os.close(out_r)
		_ = os.close(out_w)
		return "", -1, false
	}

	cmd := [2]string{exe_path, credential_helper_action_str(action)}
	proc_h, serr := os.process_start(os.Process_Desc{
		command = cmd[:],
		stdin   = in_r,
		stdout  = out_w,
		stderr  = devnull,
	})
	_ = os.close(in_r)
	_ = os.close(out_w)
	_ = os.close(devnull)
	if serr != nil {
		_ = os.close(in_w)
		_ = os.close(out_r)
		return "", -1, false
	}

	in_fd := posix.FD(os.fd(in_w))
	out_fd := posix.FD(os.fd(out_r))
	set_fd_nonblock(in_fd)
	set_fd_nonblock(out_fd)

	in_open := true
	out_open := true
	if len(stdin_data) == 0 {
		_ = os.close(in_w)
		in_open = false
	}

	raw_in := transmute([]u8)stdin_data
	written := 0
	out_buf := make([dynamic]u8, 0, 256, allocator)
	chunk: [1024]u8
	defer zero_bytes(chunk[:])

	deadline := time.tick_add(time.tick_now(), time.Duration(eff_timeout_ms) * time.Millisecond)
	aborted := false

	for in_open || out_open {
		rem := time.tick_diff(time.tick_now(), deadline)
		if rem <= 0 {
			aborted = true
			break
		}
		rem_ms := int(rem / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}

		pfds: [2]posix.pollfd
		nfds: posix.nfds_t = 0
		in_slot := -1
		out_slot := -1
		if in_open {
			in_slot = int(nfds)
			pfds[nfds] = posix.pollfd{fd = in_fd, events = {.OUT}}
			nfds += 1
		}
		if out_open {
			out_slot = int(nfds)
			pfds[nfds] = posix.pollfd{fd = out_fd, events = {.IN}}
			nfds += 1
		}

		prc := posix.poll(&pfds[0], nfds, c.int(rem_ms))
		if prc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			aborted = true
			break
		}
		if prc == 0 {
			aborted = true
			break
		}

		if in_slot >= 0 && pfds[in_slot].revents != {} {
			if (.ERR in pfds[in_slot].revents) || (.HUP in pfds[in_slot].revents) || (.NVAL in pfds[in_slot].revents) {
				_ = os.close(in_w)
				in_open = false
			} else if .OUT in pfds[in_slot].revents {
				rem_in := len(raw_in) - written
				nw := posix.write(in_fd, raw_data(raw_in[written:]), uint(rem_in))
				if nw > 0 {
					written += int(nw)
					if written >= len(raw_in) {
						_ = os.close(in_w)
						in_open = false
					}
				} else if nw < 0 {
					en := posix.errno()
					if en != .EAGAIN && en != .EWOULDBLOCK && en != .EINTR {
						_ = os.close(in_w)
						in_open = false
					}
				} else {
					_ = os.close(in_w)
					in_open = false
				}
			}
		}

		if out_slot >= 0 && pfds[out_slot].revents != {} {
			nr := posix.read(out_fd, &chunk[0], len(chunk))
			if nr > 0 {
				if len(out_buf) + int(nr) > CREDENTIAL_HELPER_MAX_STDOUT_BYTES {
					aborted = true
					break
				}
				append(&out_buf, ..chunk[:int(nr)])
			} else if nr == 0 {
				_ = os.close(out_r)
				out_open = false
			} else {
				en := posix.errno()
				if en != .EAGAIN && en != .EWOULDBLOCK && en != .EINTR {
					_ = os.close(out_r)
					out_open = false
				}
			}
		}
	}

	if in_open {
		_ = os.close(in_w)
	}
	if out_open {
		_ = os.close(out_r)
	}

	if aborted {
		_ = os.process_kill(proc_h)
		_, _ = os.process_wait(proc_h, 2 * time.Second)
		zero_bytes(out_buf[:])
		delete(out_buf)
		return "", -1, false
	}

	rem_wait := time.tick_diff(time.tick_now(), deadline)
	if rem_wait <= 0 {
		rem_wait = time.Millisecond
	}
	state, werr := os.process_wait(proc_h, rem_wait)
	if werr != nil {
		_ = os.process_kill(proc_h)
		_, _ = os.process_wait(proc_h, 2 * time.Second)
		zero_bytes(out_buf[:])
		delete(out_buf)
		return "", -1, false
	}

	return string(out_buf[:]), state.exit_code, true
}

@(private)
invoke_credential_helper :: proc(
	opts: Auth_Options,
	helper_name: string,
	action: Credential_Helper_Action,
	stdin_data: string,
	allocator: mem.Allocator,
) -> (
	stdout_data: string,
	exit_code: int,
	ok: bool,
) {
	if !is_valid_credential_helper_name(helper_name) {
		return "", -1, false
	}
	if opts.helper_exec != nil {
		return opts.helper_exec(opts.helper_userdata, helper_name, action, stdin_data, allocator)
	}
	return default_credential_helper_exec_with_timeout(
		opts.helper_search_path,
		helper_name,
		action,
		stdin_data,
		opts.helper_timeout_ms,
		allocator,
	)
}

@(private)
Credential_Helper_JSON :: struct {
	server_url: string `json:"ServerURL"`,
	username:   string `json:"Username"`,
	secret:     string `json:"Secret"`,
}

@(private)
helper_get_credentials :: proc(
	opts: Auth_Options,
	helper_name: string,
	registry: string,
	allocator: mem.Allocator,
) -> (creds: Registry_Credentials, found: bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	norm := normalize_auth_registry(registry, a)
	// Build candidate server URLs matching Docker CLI / osxkeychain conventions.
	candidates := make([dynamic]string, 0, 4, a)
	if norm == DEFAULT_REGISTRY {
		append(&candidates, DOCKER_HUB_AUTH_SERVER)
		append(&candidates, "registry-1.docker.io")
		append(&candidates, "index.docker.io")
		append(&candidates, "docker.io")
	} else {
		append(&candidates, norm)
		append(&candidates, fmt.aprintf("https://%s", norm, allocator = a))
	}

	for cand in candidates {
		out, code, ok := invoke_credential_helper(opts, helper_name, .Get, cand, a)
		defer zero_string_bytes(out)
		if !ok || code != 0 || len(strings.trim_space(out)) == 0 {
			continue
		}
		parsed: Credential_Helper_JSON
		defer zero_string_bytes(parsed.secret)
		if uerr := json.unmarshal(transmute([]u8)out, &parsed, .JSON, a); uerr != nil {
			continue
		}
		if len(parsed.username) == 0 && len(parsed.secret) == 0 {
			continue
		}
		if parsed.username == "<token>" {
			return Registry_Credentials{
				identity_token = strings.clone(parsed.secret, allocator),
				server_url     = strings.clone(parsed.server_url if len(parsed.server_url) > 0 else cand, allocator),
			}, true
		}
		return Registry_Credentials{
			username   = strings.clone(parsed.username, allocator),
			password   = strings.clone(parsed.secret, allocator),
			server_url = strings.clone(parsed.server_url if len(parsed.server_url) > 0 else cand, allocator),
		}, true
	}

	return {}, false
}

@(private)
helper_store_credentials :: proc(
	opts: Auth_Options,
	helper_name: string,
	server_key: string,
	username: string,
	password: string,
) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	sb := strings.builder_make(a)
	defer zero_bytes(sb.buf[:])
	strings.write_string(&sb, `{"ServerURL":`)
	write_json_string_auth(&sb, server_key)
	strings.write_string(&sb, `,"Username":`)
	write_json_string_auth(&sb, username)
	strings.write_string(&sb, `,"Secret":`)
	write_json_string_auth(&sb, password)
	strings.write_byte(&sb, '}')

	_, code, ok := invoke_credential_helper(opts, helper_name, .Store, strings.to_string(sb), a)
	return ok && code == 0
}

@(private)
helper_erase_credentials :: proc(
	opts: Auth_Options,
	helper_name: string,
	server_key: string,
) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	_, code, ok := invoke_credential_helper(opts, helper_name, .Erase, server_key, a)
	return ok && code == 0
}

@(private = "file")
write_json_string_auth :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\b': strings.write_string(sb, `\b`)
		case '\f': strings.write_string(sb, `\f`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			if c < 0x20 {
				fmt.sbprintf(sb, "\\u%04x", c)
			} else {
				strings.write_byte(sb, c)
			}
		}
	}
	strings.write_byte(sb, '"')
}

// =============================================================================
// Docker config.json Reading & Credential Resolution
// =============================================================================

@(private)
Docker_Auth_Entry :: struct {
	auth:           string `json:"auth"`,
	username:       string `json:"username"`,
	password:       string `json:"password"`,
	identity_token: string `json:"identitytoken"`,
}

@(private)
Docker_Config_JSON :: struct {
	auths:        map[string]Docker_Auth_Entry `json:"auths"`,
	creds_store:  string                       `json:"credsStore"`,
	cred_helpers: map[string]string            `json:"credHelpers"`,
}

@(private)
decode_basic_auth_b64 :: proc(
	encoded: string,
	allocator: mem.Allocator,
) -> (username: string, password: string, ok: bool) {
	trimmed := strings.trim_space(encoded)
	if len(trimmed) == 0 {
		return "", "", false
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	decoded, derr := base64.decode(trimmed, allocator = a)
	if derr != nil {
		return "", "", false
	}
	defer zero_bytes(decoded)
	raw := string(decoded)
	colon := strings.index_byte(raw, ':')
	if colon < 0 {
		return "", "", false
	}
	return strings.clone(raw[:colon], allocator), strings.clone(raw[colon + 1:], allocator), true
}

@(private)
select_helper_for_registry :: proc(
	parsed: Docker_Config_JSON,
	registry: string,
) -> (helper_name: string, use_helper: bool) {
	// 1. Per-registry credHelpers takes precedence over global credsStore.
	//    An explicit empty string ("") disables credsStore for that host per Docker spec.
	for k, helper in parsed.cred_helpers {
		if registry_key_matches(k, registry) {
			if len(helper) > 0 {
				return helper, true
			}
			return "", false
		}
	}
	// 2. Global credsStore (e.g. "osxkeychain").
	if len(parsed.creds_store) > 0 {
		return parsed.creds_store, true
	}
	return "", false
}

// Resolves registry credentials from Docker config.json (`credHelpers` -> `credsStore` -> `auths`).
resolve_registry_credentials :: proc(
	registry: string,
	opts := Auth_Options{},
	allocator := context.allocator,
) -> (creds: Registry_Credentials, found: bool) {
	if opts.disable_config {
		return {}, false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	path, pok := resolve_docker_config_path(opts.config_path, a)
	if !pok || !os.is_file(path) {
		return {}, false
	}

	raw, rerr := os.read_entire_file(path, a)
	if rerr != nil || len(raw) == 0 {
		return {}, false
	}
	defer zero_bytes(raw)

	parsed: Docker_Config_JSON
	if uerr := json.unmarshal(raw, &parsed, .JSON, a); uerr != nil {
		return {}, false
	}

	// 1. Try credHelpers / credsStore if configured.
	if helper_name, use_helper := select_helper_for_registry(parsed, registry); use_helper {
		if hcreds, hfound := helper_get_credentials(opts, helper_name, registry, allocator); hfound {
			return hcreds, true
		}
	}

	// 2. Fall back to `auths` entries in config.json.
	for key, entry in parsed.auths {
		if !registry_key_matches(key, registry) {
			continue
		}
		if len(entry.auth) > 0 {
			u, p, dok := decode_basic_auth_b64(entry.auth, allocator)
			if dok {
				return Registry_Credentials{
					username       = u,
					password       = p,
					identity_token = strings.clone(entry.identity_token, allocator),
					server_url     = strings.clone(key, allocator),
				}, true
			}
		}
		if len(entry.username) > 0 || len(entry.password) > 0 {
			return Registry_Credentials{
				username       = strings.clone(entry.username, allocator),
				password       = strings.clone(entry.password, allocator),
				identity_token = strings.clone(entry.identity_token, allocator),
				server_url     = strings.clone(key, allocator),
			}, true
		}
		if len(entry.identity_token) > 0 {
			return Registry_Credentials{
				identity_token = strings.clone(entry.identity_token, allocator),
				server_url     = strings.clone(key, allocator),
			}, true
		}
	}

	return {}, false
}

// Backward-compatible Basic Authorization header lookup from Docker config.json / helpers.
lookup_docker_config_basic_auth :: proc(
	registry: string,
	config_path := "",
	allocator := context.allocator,
) -> (
	auth_value: string,
	found: bool,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	creds, ok := resolve_registry_credentials(registry, Auth_Options{config_path = config_path}, a)
	if !ok {
		return "", false
	}
	defer zero_string_bytes(creds.password)
	defer zero_string_bytes(creds.identity_token)
	return credentials_to_basic_auth_header(creds, allocator)
}

// =============================================================================
// Docker config.json Writing & Logout (Preserves Unrelated Keys, 0600 Perms)
// =============================================================================

@(private)
acquire_config_lock :: proc(path: string, create_parent: bool, scratch: mem.Allocator) -> (fd: posix.FD, ok: bool) {
	sync.mutex_lock(&g_auth_config_mu)
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		parent := path[:slash]
		if !os.is_dir(parent) {
			if !create_parent {
				sync.mutex_unlock(&g_auth_config_mu)
				return -1, false
			}
			if merr := os.make_directory_all(parent); merr != nil && !os.is_dir(parent) {
				sync.mutex_unlock(&g_auth_config_mu)
				return -1, false
			}
			_ = os.chmod(parent, {.Read_User, .Write_User, .Execute_User})
		}
	}
	lock_path := fmt.aprintf("%s.lock", path, allocator = scratch)
	clock := strings.clone_to_cstring(lock_path, scratch)
	lfd := posix.open(clock, {.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
	if lfd < 0 {
		sync.mutex_unlock(&g_auth_config_mu)
		return -1, false
	}
	_ = posix.fchmod(lfd, posix.mode_t{.IRUSR, .IWUSR})
	for {
		if flock(c.int(lfd), FLOCK_EX) == 0 {
			return lfd, true
		}
		if posix.errno() != .EINTR {
			posix.close(lfd)
			sync.mutex_unlock(&g_auth_config_mu)
			return -1, false
		}
	}
}

@(private)
release_config_lock :: proc(fd: posix.FD) {
	flock_release(fd)
	sync.mutex_unlock(&g_auth_config_mu)
}

@(private)
write_config_file_atomic_0600 :: proc(path: string, data: []u8, scratch: mem.Allocator) -> OCI_Error {
	// Ensure parent directory exists with 0700 permissions if newly created.
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		parent := path[:slash]
		if !os.is_dir(parent) {
			if merr := os.make_directory_all(parent); merr != nil && !os.is_dir(parent) {
				return .Store_IO_Failed
			}
			_ = os.chmod(parent, {.Read_User, .Write_User, .Execute_User})
		}
	}

	tmp_path: string
	fd: posix.FD = -1
	for _ in 0 ..< 16 {
		seq := sync.atomic_add(&g_auth_tmp_seq, 1) + 1
		cand := fmt.aprintf("%s.tmp.%d.%d.%x", path, os.get_pid(), seq, u64(time.now()._nsec), allocator = scratch)
		ccand := strings.clone_to_cstring(cand, scratch)
		opened := posix.open(ccand, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
		if opened >= 0 {
			tmp_path = cand
			fd = opened
			break
		}
		if posix.errno() != .EEXIST {
			return .Store_IO_Failed
		}
	}
	if fd < 0 {
		return .Store_IO_Failed
	}
	defer _ = os.remove(tmp_path)

	// Enforce exact 0600 permissions on the open descriptor regardless of process umask.
	if posix.fchmod(fd, posix.mode_t{.IRUSR, .IWUSR}) != .OK {
		posix.close(fd)
		return .Store_IO_Failed
	}

	written := 0
	write_failed := false
	for written < len(data) {
		rem_data := len(data) - written
		nw := posix.write(fd, raw_data(data[written:]), uint(rem_data))
		if nw > 0 {
			written += int(nw)
		} else if nw < 0 && posix.errno() == .EINTR {
			continue
		} else {
			write_failed = true
			break
		}
	}
	close_ok := posix.close(fd) == .OK
	if write_failed || !close_ok {
		return .Store_IO_Failed
	}

	if rerr := os.rename(tmp_path, path); rerr != nil {
		return .Store_IO_Failed
	}
	return .None
}

@(private)
load_config_root_object :: proc(path: string, a: mem.Allocator) -> (root: json.Object, err: OCI_Error) {
	if !os.is_file(path) {
		return make(json.Object, 4, a), .None
	}
	raw, rerr := os.read_entire_file(path, a)
	if rerr != nil {
		return nil, .Store_IO_Failed
	}
	if len(strings.trim_space(string(raw))) == 0 {
		return make(json.Object, 4, a), .None
	}
	val, perr := json.parse(raw, .JSON, false, a)
	if perr != .None {
		return nil, .Invalid_JSON
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return nil, .Invalid_JSON
	}
	return obj, .None
}

@(private)
extract_helper_from_root_obj :: proc(root: json.Object, registry: string) -> (helper_name: string, use_helper: bool) {
	if ch_val, has_ch := root["credHelpers"]; has_ch {
		if ch_obj, ok := ch_val.(json.Object); ok {
			for k, v in ch_obj {
				if registry_key_matches(k, registry) {
					if s, sok := v.(json.String); sok && len(s) > 0 {
						return string(s), true
					}
					return "", false
				}
			}
		}
	}
	if cs_val, has_cs := root["credsStore"]; has_cs {
		if s, sok := cs_val.(json.String); sok && len(s) > 0 {
			return string(s), true
		}
	}
	return "", false
}

// Saves registry credentials into Docker config.json (or configured credHelpers/credsStore),
// preserving unrelated config keys and enforcing 0600 file permissions.
save_docker_config_credentials :: proc(
	registry: string,
	username: string,
	password: string,
	opts := Auth_Options{},
) -> OCI_Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	path, pok := resolve_docker_config_path(opts.config_path, a)
	if !pok {
		return .Store_IO_Failed
	}

	lock_fd, lok := acquire_config_lock(path, true, a)
	if !lok {
		return .Store_IO_Failed
	}
	defer release_config_lock(lock_fd)

	root, lerr := load_config_root_object(path, a)
	if lerr != .None {
		return lerr
	}

	canonical_key := docker_config_auth_key(registry, a)

	auths_obj: json.Object
	if av, has_auths := root["auths"]; has_auths {
		if existing, ok := av.(json.Object); ok {
			auths_obj = existing
		}
	}
	if auths_obj == nil {
		auths_obj = make(json.Object, 4, a)
	}

	// Remove any older alias entries for the same registry so credentials stay unambiguous.
	stale_keys := make([dynamic]string, 0, 4, a)
	for k in auths_obj {
		if k != canonical_key && registry_key_matches(k, registry) {
			append(&stale_keys, k)
		}
	}
	for sk in stale_keys {
		delete_key(&auths_obj, sk)
	}

	b64_auth := ""
	defer zero_string_bytes(b64_auth)
	entry_obj := make(json.Object, 2, a)
	if helper_name, use_helper := extract_helper_from_root_obj(root, registry); use_helper {
		if !helper_store_credentials(opts, helper_name, canonical_key, username, password) {
			return .Auth_Failed
		}
		// Docker writes an empty `{}` entry in `auths` when backed by a credential helper.
	} else {
		raw_pair := fmt.aprintf("%s:%s", username, password, allocator = a)
		defer zero_string_bytes(raw_pair)
		b64_auth = base64.encode(transmute([]u8)raw_pair, allocator = a)
		entry_obj["auth"] = json.String(b64_auth)
	}

	auths_obj[canonical_key] = entry_obj
	root["auths"] = auths_obj

	out_bytes, merr := json.marshal(json.Value(root), json.Marshal_Options{
		pretty     = true,
		use_spaces = true,
		spaces     = 2,
	}, a)
	if merr != nil {
		return .Store_IO_Failed
	}
	defer zero_bytes(out_bytes)

	// Append trailing newline for clean POSIX text file formatting.
	final_buf := make([]u8, len(out_bytes) + 1, a)
	defer zero_bytes(final_buf)
	copy(final_buf, out_bytes)
	final_buf[len(out_bytes)] = '\n'

	return write_config_file_atomic_0600(path, final_buf, a)
}

// Removes stored credentials for a registry from Docker config.json (and configured helper/store),
// preserving all unrelated keys and enforcing 0600 permissions when rewriting config.json.
remove_docker_config_credentials :: proc(
	registry: string,
	opts := Auth_Options{},
) -> OCI_Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	path, pok := resolve_docker_config_path(opts.config_path, a)
	if !pok {
		return .Store_IO_Failed
	}
	if !os.is_file(path) {
		return .None
	}

	lock_fd, lok := acquire_config_lock(path, false, a)
	if !lok {
		return .Store_IO_Failed
	}
	defer release_config_lock(lock_fd)

	root, lerr := load_config_root_object(path, a)
	if lerr != .None {
		return lerr
	}

	canonical_key := docker_config_auth_key(registry, a)

	// Erase from credential helper if configured (also erase any matching alias keys).
	helper_name, use_helper := extract_helper_from_root_obj(root, registry)
	if use_helper {
		_ = helper_erase_credentials(opts, helper_name, canonical_key)
	}

	changed := false
	if av, has_auths := root["auths"]; has_auths {
		if auths_obj, ok := av.(json.Object); ok {
			to_delete := make([dynamic]string, 0, 4, a)
			for k in auths_obj {
				if registry_key_matches(k, registry) {
					append(&to_delete, k)
					if use_helper && k != canonical_key {
						_ = helper_erase_credentials(opts, helper_name, k)
					}
				}
			}
			for dk in to_delete {
				delete_key(&auths_obj, dk)
				changed = true
			}
			root["auths"] = auths_obj
		}
	}

	if !changed {
		return .None
	}

	out_bytes, merr := json.marshal(json.Value(root), json.Marshal_Options{
		pretty     = true,
		use_spaces = true,
		spaces     = 2,
	}, a)
	if merr != nil {
		return .Store_IO_Failed
	}
	defer zero_bytes(out_bytes)
	final_buf := make([]u8, len(out_bytes) + 1, a)
	defer zero_bytes(final_buf)
	copy(final_buf, out_bytes)
	final_buf[len(out_bytes)] = '\n'

	return write_config_file_atomic_0600(path, final_buf, a)
}

// =============================================================================
// Registry Login Verification (/v2/ Endpoint — Bearer & Basic Challenges)
// =============================================================================

verify_registry_login :: proc(
	server: string,
	username: string,
	password: string,
	opts := Login_Options{},
	allocator := context.allocator,
) -> OCI_Error {
	_ = allocator
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	scheme, host, _, sok := parse_login_server(server, opts.insecure_http, a)
	if !sok {
		return .Invalid_Reference
	}

	client := opts.client
	if client.request == nil {
		client = default_http_client()
	}
	timeout := opts.timeout_seconds if opts.timeout_seconds > 0 else i64(30)

	v2_url := fmt.aprintf("%s://%s/v2/", scheme, host, allocator = a)
	allow_http := scheme == "http"

	// 1. Probe /v2/ unauthenticated to discover challenge (Bearer or Basic).
	probe_resp, herr := client.request(client.user_data, HTTP_Request{
		method          = "GET",
		url             = v2_url,
		timeout_seconds = timeout,
		insecure_http   = allow_http,
	}, a)
	if herr != .None {
		return .HTTP_Failed
	}

	if probe_resp.status_code >= 200 && probe_resp.status_code < 300 {
		return .None
	}
	if probe_resp.status_code == 403 {
		return .Unauthorized
	}
	if probe_resp.status_code != 401 {
		return .Unexpected_Status
	}

	www_hdr, has_www := http_header_get(probe_resp.headers[:], "WWW-Authenticate")
	if !has_www {
		return .Unauthorized
	}

	ch, chok := parse_www_authenticate(www_hdr, a)
	if !chok {
		return .Auth_Challenge_Malformed
	}

	creds := Registry_Credentials{
		username = username,
		password = password,
	}
	basic_hdr, has_basic := credentials_to_basic_auth_header(creds, a)
	defer zero_string_bytes(basic_hdr)

	switch ch.kind {
	case .Bearer:
		tok, terr := fetch_bearer_token(
			client,
			Bearer_Challenge{realm = ch.realm, service = ch.service, scope = ch.scope},
			basic_hdr if has_basic else "",
			timeout,
			a,
			nil,
			username,
			"",
			allow_http,
		)
		if terr != .None {
			return terr
		}
		defer zero_string_bytes(tok)
		auth_val := fmt.aprintf("Bearer %s", tok, allocator = a)
		defer zero_string_bytes(auth_val)
		hdrs := [1]HTTP_Header{{name = "Authorization", value = auth_val}}
		auth_resp, aherr := client.request(client.user_data, HTTP_Request{
			method          = "GET",
			url             = v2_url,
			headers         = hdrs[:],
			timeout_seconds = timeout,
			insecure_http   = allow_http,
		}, a)
		if aherr != .None {
			return .HTTP_Failed
		}
		if auth_resp.status_code >= 200 && auth_resp.status_code < 300 {
			return .None
		}
		if auth_resp.status_code == 401 || auth_resp.status_code == 403 {
			return .Unauthorized
		}
		return .Unexpected_Status

	case .Basic:
		if !has_basic {
			return .Unauthorized
		}
		hdrs := [1]HTTP_Header{{name = "Authorization", value = basic_hdr}}
		auth_resp, aherr := client.request(client.user_data, HTTP_Request{
			method          = "GET",
			url             = v2_url,
			headers         = hdrs[:],
			timeout_seconds = timeout,
			insecure_http   = allow_http,
		}, a)
		if aherr != .None {
			return .HTTP_Failed
		}
		if auth_resp.status_code >= 200 && auth_resp.status_code < 300 {
			return .None
		}
		if auth_resp.status_code == 401 || auth_resp.status_code == 403 {
			return .Unauthorized
		}
		return .Unexpected_Status

	case .Unknown:
		return .Auth_Challenge_Malformed
	}

	return .Unauthorized
}
