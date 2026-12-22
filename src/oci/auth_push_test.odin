package oci

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// =============================================================================
// 1. Registry Host Normalization & Login Server Parsing Tests
// =============================================================================

@(test)
test_registry_host_normalization_and_login_server_parsing :: proc(t: ^testing.T) {
	hub_aliases := []string{
		"",
		"docker.io",
		"DOCKER.IO",
		"index.docker.io",
		"registry-1.docker.io",
		"https://index.docker.io/v1/",
		"https://registry-1.docker.io/v2/",
		"registry.hub.docker.com",
	}
	for alias in hub_aliases {
		norm := normalize_auth_registry(alias)
		defer delete(norm)
		testing.expect_value(t, norm, DEFAULT_REGISTRY)

		key := docker_config_auth_key(alias)
		defer delete(key)
		testing.expect_value(t, key, DOCKER_HUB_AUTH_SERVER)

		testing.expect(t, registry_key_matches(alias, DEFAULT_REGISTRY), "Docker Hub alias should match DEFAULT_REGISTRY")
		testing.expect(t, registry_key_matches(DOCKER_HUB_AUTH_SERVER, alias), "canonical Docker Hub key should match alias")
	}

	ghcr_norm := normalize_auth_registry("https://GHCR.IO/org/app")
	defer delete(ghcr_norm)
	testing.expect_value(t, ghcr_norm, "ghcr.io")

	ghcr_key := docker_config_auth_key("https://GHCR.IO/")
	defer delete(ghcr_key)
	testing.expect_value(t, ghcr_key, "ghcr.io")

	ecr_host := "123456789012.dkr.ecr.us-east-1.amazonaws.com"
	testing.expect(t, registry_key_matches("https://123456789012.dkr.ecr.us-east-1.amazonaws.com/", ecr_host), "ECR host match")
	testing.expect(t, !registry_key_matches("ghcr.io", ecr_host), "distinct hosts must not match")

	// Login server URL parsing
	{
		scheme, host, key, ok := parse_login_server("")
		defer { delete(scheme); delete(host); delete(key) }
		testing.expect(t, ok, "empty server defaults to Docker Hub")
		testing.expect_value(t, scheme, "https")
		testing.expect_value(t, host, DEFAULT_REGISTRY)
		testing.expect_value(t, key, DOCKER_HUB_AUTH_SERVER)
	}
	{
		scheme, host, key, ok := parse_login_server("http://127.0.0.1:5000/v2/")
		defer { delete(scheme); delete(host); delete(key) }
		testing.expect(t, ok, "explicit http:// local registry")
		testing.expect_value(t, scheme, "http")
		testing.expect_value(t, host, "127.0.0.1:5000")
		testing.expect_value(t, key, "127.0.0.1:5000")
	}
	{
		scheme, host, key, ok := parse_login_server("ghcr.io")
		defer { delete(scheme); delete(host); delete(key) }
		testing.expect(t, ok, "ghcr.io server")
		testing.expect_value(t, scheme, "https")
		testing.expect_value(t, host, "ghcr.io")
		testing.expect_value(t, key, "ghcr.io")
	}
	{
		scheme, host, key, ok := parse_login_server("bad host:99999")
		defer { delete(scheme); delete(host); delete(key) }
		testing.expect(t, !ok, "malformed registry server rejected")
	}
}

// =============================================================================
// 2. WWW-Authenticate Parsing (Bearer + Basic)
// =============================================================================

@(test)
test_parse_www_authenticate_bearer_and_basic :: proc(t: ^testing.T) {
	{
		ch, ok := parse_www_authenticate(`Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:org/app:pull,push"`)
		defer auth_challenge_destroy(&ch)
		testing.expect(t, ok, "parse Bearer challenge")
		testing.expect_value(t, ch.kind, Auth_Challenge_Kind.Bearer)
		testing.expect_value(t, ch.realm, "https://ghcr.io/token")
		testing.expect_value(t, ch.service, "ghcr.io")
		testing.expect_value(t, ch.scope, "repository:org/app:pull,push")
	}
	{
		ch, ok := parse_www_authenticate(`Basic realm="Private Registry"`)
		defer auth_challenge_destroy(&ch)
		testing.expect(t, ok, "parse Basic challenge with realm")
		testing.expect_value(t, ch.kind, Auth_Challenge_Kind.Basic)
		testing.expect_value(t, ch.realm, "Private Registry")
	}
	{
		ch, ok := parse_www_authenticate("Basic")
		defer auth_challenge_destroy(&ch)
		testing.expect(t, ok, "parse bare Basic challenge")
		testing.expect_value(t, ch.kind, Auth_Challenge_Kind.Basic)
		testing.expect_value(t, ch.realm, "")
	}
	{
		ch, ok := parse_www_authenticate(`Digest realm="foo"`)
		defer auth_challenge_destroy(&ch)
		testing.expect(t, !ok, "unknown auth scheme rejected")
	}
}

// =============================================================================
// 3. Docker config.json Read/Write/Remove, Key Preservation & 0600 Permissions
// =============================================================================

@(test)
test_docker_config_save_remove_preserves_keys_and_0600_perms :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar_auth_cfg_rw_%d", os.get_pid())
	defer {
		os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	testing.expect(t, os.make_directory_all(tmp_dir) == nil, "mkdir temp config dir")
	cfg_path := fmt.aprintf("%s/config.json", tmp_dir)
	defer delete(cfg_path)

	initial_json := `{
  "experimental": "enabled",
  "currentContext": "orbstack",
  "proxies": {
    "default": {
      "httpProxy": "http://127.0.0.1:8888"
    }
  },
  "auths": {
    "ghcr.io": {
      "auth": "Z2hfdXNlcjpnaF9wYXNz"
    }
  }
}`
	testing.expect(t, os.write_entire_file(cfg_path, transmute([]u8)initial_json) == nil, "write initial config.json")

	auth_opts := Auth_Options{config_path = cfg_path}

	// Save Docker Hub credentials using alias "docker.io" with colon inside password.
	serr := save_docker_config_credentials("docker.io", "alice", "p@ss:with:colons", auth_opts)
	testing.expect_value(t, serr, OCI_Error.None)

	// Verify strict 0600 permissions.
	fi, st_err := os.stat(cfg_path, context.allocator)
	testing.expect(t, st_err == nil, "stat written config.json")
	if st_err == nil {
		defer os.file_info_delete(fi, context.allocator)
		testing.expect_value(t, fi.mode, os.Permissions{.Read_User, .Write_User})
	}

	// Verify Docker Hub credentials resolve across all aliases.
	check_aliases := []string{"docker.io", "index.docker.io", "registry-1.docker.io", DOCKER_HUB_AUTH_SERVER}
	for alias in check_aliases {
		creds, found := resolve_registry_credentials(alias, auth_opts)
		defer registry_credentials_destroy(&creds)
		testing.expectf(t, found, "expected Docker Hub creds for %q", alias)
		testing.expect_value(t, creds.username, "alice")
		testing.expect_value(t, creds.password, "p@ss:with:colons")
	}

	// Verify existing ghcr.io credentials and unrelated keys were preserved intact.
	{
		gh, gh_found := resolve_registry_credentials("ghcr.io", auth_opts)
		defer registry_credentials_destroy(&gh)
		testing.expect(t, gh_found, "ghcr.io creds preserved")
		testing.expect_value(t, gh.username, "gh_user")
		testing.expect_value(t, gh.password, "gh_pass")
	}
	{
		raw, rerr := os.read_entire_file(cfg_path, context.allocator)
		testing.expect(t, rerr == nil, "read updated config.json")
		defer delete(raw)
		txt := string(raw)
		testing.expect(t, strings.contains(txt, `"experimental"`), "experimental key preserved")
		testing.expect(t, strings.contains(txt, `"orbstack"`), "currentContext preserved")
		testing.expect(t, strings.contains(txt, `"http://127.0.0.1:8888"`), "proxies preserved")
		testing.expect(t, strings.contains(txt, `"https://index.docker.io/v1/"`), "canonical Docker Hub key written")
	}

	// Remove Docker Hub credentials via alias "index.docker.io".
	rerr := remove_docker_config_credentials("index.docker.io", auth_opts)
	testing.expect_value(t, rerr, OCI_Error.None)

	{
		creds, found := resolve_registry_credentials("registry-1.docker.io", auth_opts)
		defer registry_credentials_destroy(&creds)
		testing.expect(t, !found, "Docker Hub creds removed after logout")
	}
	{
		gh, gh_found := resolve_registry_credentials("ghcr.io", auth_opts)
		defer registry_credentials_destroy(&gh)
		testing.expect(t, gh_found, "ghcr.io creds still present after Docker Hub logout")
	}
}

// =============================================================================
// 4. Mock Credential Helpers (credsStore & credHelpers) — Zero Real Keychain
// =============================================================================

@(test)
test_credential_helpers_and_creds_store_with_mock_scripts :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar_cred_helper_test_%d", os.get_pid())
	defer {
		os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	bin_dir := fmt.aprintf("%s/bin", tmp_dir)
	defer delete(bin_dir)
	store_db_dir := fmt.aprintf("%s/db", tmp_dir)
	defer delete(store_db_dir)
	testing.expect(t, os.make_directory_all(bin_dir) == nil, "mkdir mock bin dir")
	testing.expect(t, os.make_directory_all(store_db_dir) == nil, "mkdir mock db dir")

	// Create temporary executable mock `docker-credential-mockstore` implementing store/get/erase.
	mock_store_path := fmt.aprintf("%s/docker-credential-mockstore", bin_dir)
	defer delete(mock_store_path)
	mock_store_script := fmt.aprintf(`#!/bin/sh
DB="%s"
action="$1"
if [ "$action" = "store" ]; then
  payload=$(cat)
  srv=$(printf '%%s' "$payload" | sed -n 's/.*"ServerURL":"\([^"]*\)".*/\1/p')
  key=$(printf '%%s' "$srv" | tr '/:' '__')
  printf '%%s' "$payload" > "$DB/$key.json"
  exit 0
elif [ "$action" = "get" ]; then
  srv=$(cat)
  key=$(printf '%%s' "$srv" | tr '/:' '__')
  if [ -f "$DB/$key.json" ]; then
    cat "$DB/$key.json"
    exit 0
  fi
  exit 1
elif [ "$action" = "erase" ]; then
  srv=$(cat)
  key=$(printf '%%s' "$srv" | tr '/:' '__')
  rm -f "$DB/$key.json"
  exit 0
fi
exit 1
`, store_db_dir)
	defer delete(mock_store_script)
	testing.expect(t, os.write_entire_file(mock_store_path, transmute([]u8)mock_store_script) == nil, "write mockstore script")
	testing.expect(t, os.chmod(mock_store_path, {.Read_User, .Write_User, .Execute_User}) == nil, "chmod +x mockstore")

	// Create temporary executable mock `docker-credential-mockecr` returning ECR credentials and <token> identitytoken.
	mock_ecr_path := fmt.aprintf("%s/docker-credential-mockecr", bin_dir)
	defer delete(mock_ecr_path)
	mock_ecr_script := `#!/bin/sh
action="$1"
if [ "$action" = "get" ]; then
  srv=$(cat)
  if [ "$srv" = "123456.dkr.ecr.us-east-1.amazonaws.com" ]; then
    printf '{"ServerURL":"123456.dkr.ecr.us-east-1.amazonaws.com","Username":"AWS","Secret":"ecr-short-lived-token"}'
    exit 0
  elif [ "$srv" = "idtok.example.io" ]; then
    printf '{"ServerURL":"idtok.example.io","Username":"<token>","Secret":"refresh-tok-999"}'
    exit 0
  fi
fi
exit 1
`
	testing.expect(t, os.write_entire_file(mock_ecr_path, transmute([]u8)mock_ecr_script) == nil, "write mockecr script")
	testing.expect(t, os.chmod(mock_ecr_path, {.Read_User, .Write_User, .Execute_User}) == nil, "chmod +x mockecr")

	cfg_path := fmt.aprintf("%s/config.json", tmp_dir)
	defer delete(cfg_path)
	plain_b64 := base64.encode(transmute([]u8)string("plainuser:plainpass"))
	defer delete(plain_b64)

	cfg_json := fmt.aprintf(`{{
  "credsStore": "mockstore",
  "credHelpers": {{
    "123456.dkr.ecr.us-east-1.amazonaws.com": "mockecr",
    "idtok.example.io": "mockecr",
    "plain.local:5000": ""
  }},
  "auths": {{
    "plain.local:5000": {{ "auth": "%s" }}
  }}
}}`, plain_b64)
	defer delete(cfg_json)
	testing.expect(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_json) == nil, "write helper config.json")

	opts := Auth_Options{
		config_path        = cfg_path,
		helper_search_path = bin_dir, // Isolated temp PATH — never invokes real OS keychain!
	}

	// 1. Store creds via global credsStore -> writes empty `{}` marker in config.json, secret stays in helper.
	serr := save_docker_config_credentials("ghcr.io", "gh_bot", "ghp_secret123", opts)
	testing.expect_value(t, serr, OCI_Error.None)

	raw_cfg, _ := os.read_entire_file(cfg_path, context.allocator)
	defer delete(raw_cfg)
	testing.expect(t, !strings.contains(string(raw_cfg), "ghp_secret123"), "secret must NOT be stored plaintext when credsStore is active")

	{
		c, ok := resolve_registry_credentials("ghcr.io", opts)
		defer registry_credentials_destroy(&c)
		testing.expect(t, ok, "credsStore get should return ghcr.io credentials")
		testing.expect_value(t, c.username, "gh_bot")
		testing.expect_value(t, c.password, "ghp_secret123")
	}

	// 2. Per-registry credHelpers overrides credsStore (ECR).
	{
		c, ok := resolve_registry_credentials("123456.dkr.ecr.us-east-1.amazonaws.com", opts)
		defer registry_credentials_destroy(&c)
		testing.expect(t, ok, "credHelpers should resolve ECR credentials")
		testing.expect_value(t, c.username, "AWS")
		testing.expect_value(t, c.password, "ecr-short-lived-token")
	}

	// 3. Helper returning Username="<token>" populates identity_token.
	{
		c, ok := resolve_registry_credentials("idtok.example.io", opts)
		defer registry_credentials_destroy(&c)
		testing.expect(t, ok, "credHelpers should resolve <token> identity token")
		testing.expect_value(t, c.username, "")
		testing.expect_value(t, c.identity_token, "refresh-tok-999")
	}

	// 4. Explicit empty string in credHelpers disables credsStore and falls back to auths.
	{
		c, ok := resolve_registry_credentials("plain.local:5000", opts)
		defer registry_credentials_destroy(&c)
		testing.expect(t, ok, "empty credHelper override should fall back to auths")
		testing.expect_value(t, c.username, "plainuser")
		testing.expect_value(t, c.password, "plainpass")
	}

	// 5. Logout erases from credsStore and removes config.json marker.
	eerr := remove_docker_config_credentials("ghcr.io", opts)
	testing.expect_value(t, eerr, OCI_Error.None)
	{
		c, ok := resolve_registry_credentials("ghcr.io", opts)
		defer registry_credentials_destroy(&c)
		testing.expect(t, !ok, "ghcr.io creds must be gone after erase")
	}
}

// =============================================================================
// 5. Full Loopback Private OCI Registry v2 (Login -> Push -> Pull Round-Trip)
// =============================================================================

@(private)
Mock_Push_Auth_Mode :: enum {
	Bearer,
	Basic,
}

@(private)
Mock_Push_Manifest :: struct {
	content_type: string,
	digest:       string,
	body:         []u8,
}

@(private)
Mock_Push_Registry :: struct {
	sock:           posix.FD,
	port:           int,
	stop:           bool,
	auth_mode:      Mock_Push_Auth_Mode,
	expected_basic: string,
	pull_token:     string,
	push_token:     string,

	mu:             sync.Mutex,
	arena:          mem.Dynamic_Arena,
	uploads:        map[string][dynamic]u8,
	blobs:          map[string][]u8,
	manifests:      map[string]Mock_Push_Manifest,
	next_upload_id: int,

	head_hits:      i64,
	patch_hits:     i64,
	put_blob_hits:  i64,
	put_man_hits:   i64,
	token_hits:     i64,
	scope_upgrades: i64,
}

@(private)
read_full_http_request :: proc(
	sock: posix.FD,
	a: mem.Allocator,
) -> (
	method: string,
	target: string,
	headers: map[string]string,
	body: []u8,
	ok: bool,
) {
	raw := make([dynamic]u8, 0, 4096, a)
	chunk: [4096]u8
	hdr_end := -1
	for {
		n := posix.recv(sock, raw_data(chunk[:]), uint(len(chunk)), {})
		if n <= 0 {
			break
		}
		append(&raw, ..chunk[:int(n)])
		if idx := strings.index(string(raw[:]), "\r\n\r\n"); idx >= 0 {
			hdr_end = idx
			break
		}
		if len(raw) > 1024 * 1024 {
			return "", "", nil, nil, false
		}
	}
	if hdr_end < 0 {
		return "", "", nil, nil, false
	}

	hdr_str := string(raw[:hdr_end])
	lines := strings.split(hdr_str, "\r\n", a)
	if len(lines) == 0 {
		return "", "", nil, nil, false
	}
	req_parts := strings.split(lines[0], " ", a)
	if len(req_parts) < 2 {
		return "", "", nil, nil, false
	}
	method = req_parts[0]
	target = req_parts[1]

	hdrs := make(map[string]string, 16, a)
	content_len := 0
	for i := 1; i < len(lines); i += 1 {
		line := lines[i]
		if colon := strings.index_byte(line, ':'); colon > 0 {
			k := strings.to_lower(strings.trim_space(line[:colon]), a)
			v := strings.trim_space(line[colon + 1:])
			hdrs[k] = v
			if k == "content-length" {
				if cl, cok := strconv.parse_int(v, 10); cok && cl > 0 {
					content_len = cl
				}
			}
		}
	}

	body_start := hdr_end + 4
	for len(raw) - body_start < content_len {
		n := posix.recv(sock, raw_data(chunk[:]), uint(len(chunk)), {})
		if n <= 0 {
			break
		}
		append(&raw, ..chunk[:int(n)])
	}
	if content_len > 0 && len(raw) - body_start >= content_len {
		body = raw[body_start : body_start + content_len]
	}
	return method, target, hdrs, body, true
}

@(private)
query_param_get :: proc(target: string, key: string, a: mem.Allocator) -> (val: string, found: bool) {
	q := strings.index_byte(target, '?')
	if q < 0 || q + 1 >= len(target) {
		return "", false
	}
	rest := target[q + 1:]
	for len(rest) > 0 {
		amp := strings.index_byte(rest, '&')
		pair := rest[:amp] if amp >= 0 else rest
		rest = rest[amp + 1:] if amp >= 0 else ""
		eq := strings.index_byte(pair, '=')
		if eq > 0 && pair[:eq] == key {
			enc := pair[eq + 1:]
			// Minimal percent-decode for %3A (':') etc.
			b := strings.builder_make(a)
			for i := 0; i < len(enc); i += 1 {
				if enc[i] == '%' && i + 2 < len(enc) {
					if v, ok := strconv.parse_u64_of_base(enc[i + 1 : i + 3], 16); ok {
						strings.write_byte(&b, u8(v))
						i += 2
						continue
					}
				}
				strings.write_byte(&b, enc[i])
			}
			return strings.to_string(b), true
		}
	}
	return "", false
}

@(private)
mock_push_registry_thread :: proc(th: ^thread.Thread) {
	st := (^Mock_Push_Registry)(th.data)
	req_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&req_arena)
	defer mem.dynamic_arena_destroy(&req_arena)
	ra := mem.dynamic_arena_allocator(&req_arena)

	for !sync.atomic_load(&st.stop) {
		peer: posix.sockaddr
		plen := posix.socklen_t(size_of(peer))
		client := posix.accept(st.sock, &peer, &plen)
		if client < 0 {
			if sync.atomic_load(&st.stop) {
				break
			}
			continue
		}
		free_all(ra)

		method, target, hdrs, body, ok := read_full_http_request(client, ra)
		if !ok {
			posix.close(client)
			continue
		}

		auth := hdrs["authorization"]
		path := target
		if q := strings.index_byte(path, '?'); q >= 0 {
			path = path[:q]
		}

		// Token endpoint (Bearer mode).
		if path == "/token" {
			sync.atomic_add(&st.token_hits, 1)
			if auth != st.expected_basic {
				send_http_response(client, "401 Unauthorized", "", transmute([]u8)string(`{"errors":[{"code":"UNAUTHORIZED"}]}`))
				posix.close(client)
				continue
			}
			scope, _ := query_param_get(target, "scope", ra)
			tok := st.pull_token
			if strings.contains(scope, "push") {
				tok = st.push_token
			}
			resp_body := fmt.aprintf(`{{"token":"%s"}}`, tok, allocator = ra)
			send_http_response(client, "200 OK", "Content-Type: application/json\r\n", transmute([]u8)resp_body)
			posix.close(client)
			continue
		}

		// Auth check for /v2/* endpoints.
		is_write := method == "POST" || method == "PATCH" || method == "PUT"
		if st.auth_mode == .Basic {
			if auth != st.expected_basic {
				send_http_response(client, "401 Unauthorized", "WWW-Authenticate: Basic realm=\"Mock Private\"\r\n", transmute([]u8)string("unauthorized"))
				posix.close(client)
				continue
			}
		} else {
			want_push := fmt.aprintf("Bearer %s", st.push_token, allocator = ra)
			want_pull := fmt.aprintf("Bearer %s", st.pull_token, allocator = ra)
			authorized := false
			if is_write {
				authorized = (auth == want_push)
				if auth == want_pull {
					sync.atomic_add(&st.scope_upgrades, 1)
				}
			} else {
				authorized = (auth == want_push || auth == want_pull)
			}
			if !authorized {
				req_scope := "repository:org/app:pull,push" if is_write else "repository:org/app:pull"
				www := fmt.aprintf(
					`WWW-Authenticate: Bearer realm="http://127.0.0.1:%d/token",service="mock-reg",scope="%s"` + "\r\n",
					st.port,
					req_scope,
					allocator = ra,
				)
				send_http_response(client, "401 Unauthorized", www, transmute([]u8)string(`{"errors":[{"code":"UNAUTHORIZED"}]}`))
				posix.close(client)
				continue
			}
		}

		// GET /v2/
		if path == "/v2/" && method == "GET" {
			send_http_response(client, "200 OK", "Docker-Distribution-Api-Version: registry/2.0\r\n", transmute([]u8)string("{}"))
			posix.close(client)
			continue
		}

		// POST /v2/<repo>/blobs/uploads/
		if method == "POST" && strings.has_suffix(path, "/blobs/uploads/") {
			sync.mutex_lock(&st.mu)
			sa := mem.dynamic_arena_allocator(&st.arena)
			st.next_upload_id += 1
			uid := fmt.aprintf("u%d", st.next_upload_id, allocator = sa)
			st.uploads[uid] = make([dynamic]u8, 0, 256, sa)
			sync.mutex_unlock(&st.mu)

			loc := fmt.aprintf("Location: %s%s\r\n", path, uid, allocator = ra)
			send_http_response(client, "202 Accepted", loc, nil)
			posix.close(client)
			continue
		}

		// PATCH /v2/<repo>/blobs/uploads/<uid>
		if method == "PATCH" && strings.contains(path, "/blobs/uploads/") {
			sync.atomic_add(&st.patch_hits, 1)
			last_slash := strings.last_index_byte(path, '/')
			uid := path[last_slash + 1:]
			sync.mutex_lock(&st.mu)
			if buf, exists := &st.uploads[uid]; exists {
				append(buf, ..body)
			}
			sync.mutex_unlock(&st.mu)

			loc := fmt.aprintf("Location: %s\r\n", path, allocator = ra)
			send_http_response(client, "202 Accepted", loc, nil)
			posix.close(client)
			continue
		}

		// PUT /v2/<repo>/blobs/uploads/<uid>?digest=...
		if method == "PUT" && strings.contains(path, "/blobs/uploads/") {
			sync.atomic_add(&st.put_blob_hits, 1)
			last_slash := strings.last_index_byte(path, '/')
			uid := path[last_slash + 1:]
			want_dig, has_dig := query_param_get(target, "digest", ra)
			if !has_dig {
				send_http_response(client, "400 Bad Request", "", transmute([]u8)string("missing digest"))
				posix.close(client)
				continue
			}

			sync.mutex_lock(&st.mu)
			sa := mem.dynamic_arena_allocator(&st.arena)
			if buf, exists := &st.uploads[uid]; exists {
				if len(body) > 0 {
					append(buf, ..body)
				}
				actual := compute_sha256_digest(buf[:], sa)
				if actual != want_dig {
					sync.mutex_unlock(&st.mu)
					send_http_response(client, "400 Bad Request", "", transmute([]u8)string("digest mismatch"))
					posix.close(client)
					continue
				}
				blob_copy := make([]u8, len(buf^), sa)
				copy(blob_copy, buf[:])
				st.blobs[actual] = blob_copy
				sync.mutex_unlock(&st.mu)
				extra := fmt.aprintf("Docker-Content-Digest: %s\r\n", want_dig, allocator = ra)
				send_http_response(client, "201 Created", extra, nil)
				posix.close(client)
				continue
			}
			sync.mutex_unlock(&st.mu)
			send_http_response(client, "404 Not Found", "", nil)
			posix.close(client)
			continue
		}

		// HEAD / GET /v2/<repo>/blobs/<digest>
		if (method == "HEAD" || method == "GET") && strings.contains(path, "/blobs/") {
			last_slash := strings.last_index_byte(path, '/')
			dig := path[last_slash + 1:]
			sync.mutex_lock(&st.mu)
			data, exists := st.blobs[dig]
			sync.mutex_unlock(&st.mu)
			if method == "HEAD" {
				sync.atomic_add(&st.head_hits, 1)
				if !exists {
					send_http_response(client, "404 Not Found", "", nil)
				} else {
					hdr := fmt.aprintf(
						"HTTP/1.1 200 OK\r\nDocker-Content-Digest: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
						dig, len(data), allocator = ra,
					)
					send_all_tcp(client, transmute([]u8)hdr)
				}
				posix.close(client)
				continue
			}
			if !exists {
				send_http_response(client, "404 Not Found", "", nil)
			} else {
				extra := fmt.aprintf("Content-Type: application/octet-stream\r\nDocker-Content-Digest: %s\r\n", dig, allocator = ra)
				send_http_response(client, "200 OK", extra, data)
			}
			posix.close(client)
			continue
		}

		// PUT / GET /v2/<repo>/manifests/<ref>
		if strings.contains(path, "/manifests/") {
			if method == "PUT" {
				sync.atomic_add(&st.put_man_hits, 1)
				ct := hdrs["content-type"]
				sync.mutex_lock(&st.mu)
				sa := mem.dynamic_arena_allocator(&st.arena)
				body_copy := make([]u8, len(body), sa)
				copy(body_copy, body)
				man_dig := compute_sha256_digest(body_copy, sa)
				key_copy := strings.clone(path, sa)
				st.manifests[key_copy] = Mock_Push_Manifest{
					content_type = strings.clone(ct, sa),
					digest       = man_dig,
					body         = body_copy,
				}
				sync.mutex_unlock(&st.mu)
				extra := fmt.aprintf("Docker-Content-Digest: %s\r\n", man_dig, allocator = ra)
				send_http_response(client, "201 Created", extra, nil)
				posix.close(client)
				continue
			}
			if method == "GET" {
				sync.mutex_lock(&st.mu)
				m, exists := st.manifests[path]
				sync.mutex_unlock(&st.mu)
				if !exists {
					send_http_response(client, "404 Not Found", "", nil)
				} else {
					extra := fmt.aprintf("Content-Type: %s\r\nDocker-Content-Digest: %s\r\n", m.content_type, m.digest, allocator = ra)
					send_http_response(client, "200 OK", extra, m.body)
				}
				posix.close(client)
				continue
			}
		}

		send_http_response(client, "404 Not Found", "", nil)
		posix.close(client)
	}
}

@(test)
test_loopback_private_registry_login_push_pull_roundtrip_bearer_and_basic :: proc(t: ^testing.T) {
	sock, port, ok := listen_loopback_tcp()
	testing.expect(t, ok, "listen loopback mock push registry")
	if !ok do return

	creds_pair := base64.encode(transmute([]u8)string("alice:secret123"))
	defer delete(creds_pair)
	expected_basic := fmt.aprintf("Basic %s", creds_pair)
	defer delete(expected_basic)

	st := Mock_Push_Registry{
		sock           = sock,
		port           = port,
		auth_mode      = .Bearer,
		expected_basic = expected_basic,
		pull_token     = "tok-pull-only",
		push_token     = "tok-pull-and-push",
	}
	mem.dynamic_arena_init(&st.arena)
	defer mem.dynamic_arena_destroy(&st.arena)
	sa := mem.dynamic_arena_allocator(&st.arena)
	st.uploads = make(map[string][dynamic]u8, 8, sa)
	st.blobs = make(map[string][]u8, 16, sa)
	st.manifests = make(map[string]Mock_Push_Manifest, 8, sa)

	th := thread.create(mock_push_registry_thread)
	th.data = &st
	thread.start(th)
	defer {
		sync.atomic_store(&st.stop, true)
		posix.shutdown(sock, .RDWR)
		posix.close(sock)
		thread.join(th)
		thread.destroy(th)
	}
	time.sleep(10 * time.Millisecond)

	tmp_root := fmt.aprintf("/tmp/dokar_push_roundtrip_%d", os.get_pid())
	defer {
		os.remove_all(tmp_root)
		delete(tmp_root)
	}
	testing.expect(t, os.make_directory_all(tmp_root) == nil, "mkdir tmp root")

	cfg_path := fmt.aprintf("%s/config.json", tmp_root)
	defer delete(cfg_path)
	server_host := fmt.aprintf("127.0.0.1:%d", port)
	defer delete(server_host)
	server_http := fmt.aprintf("http://%s", server_host)
	defer delete(server_http)

	// 1. Login verification against Bearer registry: wrong password rejected, right password succeeds.
	bad_err := verify_registry_login(server_http, "alice", "wrongpass", Login_Options{timeout_seconds = 5})
	testing.expect(t, bad_err == .Auth_Failed || bad_err == .Unauthorized, "wrong password must fail login")

	good_err := verify_registry_login(server_http, "alice", "secret123", Login_Options{timeout_seconds = 5})
	testing.expect_value(t, good_err, OCI_Error.None)

	// Persist verified credentials into temp config.json.
	testing.expect_value(t, save_docker_config_credentials(server_host, "alice", "secret123", Auth_Options{config_path = cfg_path}), OCI_Error.None)

	// 2. Build/commit a local 2-layer OCI image in Store A.
	store_a_dir := fmt.aprintf("%s/store_a", tmp_root)
	defer delete(store_a_dir)
	store_a, sa_err := store_open(store_a_dir)
	testing.expect_value(t, sa_err, OCI_Error.None)
	defer store_close(&store_a)

	layer0_data := make([]u8, 4096)
	defer delete(layer0_data)
	for i in 0 ..< len(layer0_data) do layer0_data[i] = u8((i * 7 + 3) & 0xFF)
	layer1_data := transmute([]u8)string("layer-1-payload-dokar-push-test")

	l0_dig, l0_sz, l0_err := store_put_blob(&store_a, layer0_data)
	defer delete(l0_dig)
	testing.expect_value(t, l0_err, OCI_Error.None)
	l1_dig, l1_sz, l1_err := store_put_blob(&store_a, layer1_data)
	defer delete(l1_dig)
	testing.expect_value(t, l1_err, OCI_Error.None)

	img_ref := fmt.aprintf("%s/org/app:v1", server_host)
	defer delete(img_ref)
	cfg := Image_Config{
		architecture = "arm64",
		os           = "linux",
		cmd          = []string{"/bin/sh", "-c", "echo pushed"},
		env          = []string{"APP_ENV=prod"},
		working_dir  = "/app",
		diff_ids     = []string{l0_dig, l1_dig},
	}
	man_dig, cfg_dig, cm_err := store_commit_local_image(
		&store_a,
		[]string{img_ref},
		cfg,
		[]string{l0_dig, l1_dig},
		[]i64{l0_sz, l1_sz},
	)
	defer { delete(man_dig); delete(cfg_dig) }
	testing.expect_value(t, cm_err, OCI_Error.None)

	// 3. Unauthenticated push must fail with Unauthorized / Auth_Failed.
	{
		noauth_res, noauth_err := push_image(&store_a, img_ref, Push_Options{
			insecure_http         = true,
			disable_docker_config = true,
			timeout_seconds       = 5,
		})
		defer pushed_image_destroy(&noauth_res)
		testing.expect(t, noauth_err == .Auth_Failed || noauth_err == .Unauthorized, "unauthenticated push must fail")
	}

	// 4. Authenticated push (PATCH+PUT + Bearer scope upgrade pull -> pull,push + live progress).
	phases := make([dynamic]Progress_Phase)
	defer delete(phases)
	record_phase :: proc(ud: rawptr, ev: Progress_Event) {
		append((^[dynamic]Progress_Phase)(ud), ev.phase)
	}

	pushed1, p1_err := push_image(&store_a, img_ref, Push_Options{
		insecure_http      = true,
		docker_config_path = cfg_path,
		timeout_seconds    = 10,
		progress_cb        = record_phase,
		progress_userdata  = &phases,
	})
	defer pushed_image_destroy(&pushed1)
	testing.expect_value(t, p1_err, OCI_Error.None)
	testing.expect_value(t, pushed1.manifest_digest, man_dig)
	testing.expect_value(t, pushed1.blobs_uploaded, 3)
	testing.expect_value(t, pushed1.blobs_skipped, 0)
	testing.expect(t, sync.atomic_load(&st.scope_upgrades) >= 1, "Bearer token should upgrade from pull to pull,push")
	testing.expect(t, sync.atomic_load(&st.patch_hits) == 3, "PATCH+PUT flow should PATCH 3 blobs")

	// Verify expected push progress phases fired.
	has_phase :: proc(list: []Progress_Phase, want: Progress_Phase) -> bool {
		for p in list {
			if p == want do return true
		}
		return false
	}
	testing.expect(t, has_phase(phases[:], .Push_Start), "Push_Start emitted")
	testing.expect(t, has_phase(phases[:], .Blob_Check), "Blob_Check emitted")
	testing.expect(t, has_phase(phases[:], .Blob_Upload_Start), "Blob_Upload_Start emitted")
	testing.expect(t, has_phase(phases[:], .Blob_Upload_Progress), "Blob_Upload_Progress emitted")
	testing.expect(t, has_phase(phases[:], .Blob_Uploaded), "Blob_Uploaded emitted")
	testing.expect(t, has_phase(phases[:], .Manifest_Push_Start), "Manifest_Push_Start emitted")
	testing.expect(t, has_phase(phases[:], .Manifest_Push_Done), "Manifest_Push_Done emitted")

	// 5. Second push skips all existing remote blobs via HEAD (0 uploaded, 3 skipped).
	pushed2, p2_err := push_image(&store_a, img_ref, Push_Options{
		insecure_http      = true,
		docker_config_path = cfg_path,
		timeout_seconds    = 10,
	})
	defer pushed_image_destroy(&pushed2)
	testing.expect_value(t, p2_err, OCI_Error.None)
	testing.expect_value(t, pushed2.blobs_uploaded, 0)
	testing.expect_value(t, pushed2.blobs_skipped, 3)

	// 6. Monolithic PUT push flow with a fresh unique layer.
	mono_layer := transmute([]u8)string("monolithic-put-layer-bytes-1234567890")
	ml_dig, ml_sz, ml_err := store_put_blob(&store_a, mono_layer)
	defer delete(ml_dig)
	testing.expect_value(t, ml_err, OCI_Error.None)
	mono_ref := fmt.aprintf("%s/org/app:mono", server_host)
	defer delete(mono_ref)
	m_man, m_cfg, m_cerr := store_commit_local_image(&store_a, []string{mono_ref}, cfg, []string{ml_dig}, []i64{ml_sz})
	defer { delete(m_man); delete(m_cfg) }
	testing.expect_value(t, m_cerr, OCI_Error.None)

	patch_before := sync.atomic_load(&st.patch_hits)
	pushed_mono, pm_err := push_image(&store_a, mono_ref, Push_Options{
		insecure_http      = true,
		docker_config_path = cfg_path,
		timeout_seconds    = 10,
		monolithic_upload  = true,
	})
	defer pushed_image_destroy(&pushed_mono)
	testing.expect_value(t, pm_err, OCI_Error.None)
	testing.expect_value(t, sync.atomic_load(&st.patch_hits), patch_before)
	testing.expect(t, pushed_mono.blobs_uploaded >= 1, "monolithic PUT uploaded new blob")

	// 7. Authenticated pull into fresh Store B verifies full push -> pull round-trip!
	store_b_dir := fmt.aprintf("%s/store_b", tmp_root)
	defer delete(store_b_dir)
	store_b, sb_err := store_open(store_b_dir)
	testing.expect_value(t, sb_err, OCI_Error.None)
	defer store_close(&store_b)

	pulled_b, pb_err := pull_image(&store_b, img_ref, Pull_Options{
		insecure_http      = true,
		docker_config_path = cfg_path,
		timeout_seconds    = 10,
	})
	defer pulled_image_destroy(&pulled_b)
	testing.expect_value(t, pb_err, OCI_Error.None)
	testing.expect_value(t, pulled_b.manifest_digest, man_dig)
	testing.expect_value(t, pulled_b.config.working_dir, "/app")
	testing.expect_value(t, len(pulled_b.layer_paths), 2)
	if len(pulled_b.layer_paths) == 2 {
		got_l0, r0 := os.read_entire_file(pulled_b.layer_paths[0], context.allocator)
		defer delete(got_l0)
		testing.expect(t, r0 == nil && len(got_l0) == len(layer0_data), "layer 0 round-trip bytes")
		got_l1, r1 := os.read_entire_file(pulled_b.layer_paths[1], context.allocator)
		defer delete(got_l1)
		testing.expect(t, r1 == nil && string(got_l1) == string(layer1_data), "layer 1 round-trip bytes")
	}

	// 8. Switch mock registry to Basic Auth mode -> login, push, and pull all work!
	st.auth_mode = .Basic
	testing.expect_value(t, verify_registry_login(server_http, "alice", "badpass", Login_Options{timeout_seconds = 5}), OCI_Error.Unauthorized)
	testing.expect_value(t, verify_registry_login(server_http, "alice", "secret123", Login_Options{timeout_seconds = 5}), OCI_Error.None)

	basic_tag := fmt.aprintf("%s/org/app:basic", server_host)
	defer delete(basic_tag)
	testing.expect_value(t, tag_image(&store_a, img_ref, basic_tag), OCI_Error.None)

	pushed_basic, pbas_err := push_image(&store_a, basic_tag, Push_Options{
		insecure_http      = true,
		docker_config_path = cfg_path,
		timeout_seconds    = 10,
	})
	defer pushed_image_destroy(&pushed_basic)
	testing.expect_value(t, pbas_err, OCI_Error.None)

	store_c_dir := fmt.aprintf("%s/store_c", tmp_root)
	defer delete(store_c_dir)
	store_c, sc_err := store_open(store_c_dir)
	testing.expect_value(t, sc_err, OCI_Error.None)
	defer store_close(&store_c)

	pulled_c, pc_err := pull_image(&store_c, basic_tag, Pull_Options{
		insecure_http      = true,
		docker_config_path = cfg_path,
		timeout_seconds    = 10,
	})
	defer pulled_image_destroy(&pulled_c)
	testing.expect_value(t, pc_err, OCI_Error.None)
	testing.expect_value(t, pulled_c.manifest_digest, man_dig)

	// 9. Logout removes credentials -> subsequent pull from private registry fails with Unauthorized.
	testing.expect_value(t, remove_docker_config_credentials(server_host, Auth_Options{config_path = cfg_path}), OCI_Error.None)
	store_d_dir := fmt.aprintf("%s/store_d", tmp_root)
	defer delete(store_d_dir)
	store_d, sd_err := store_open(store_d_dir)
	testing.expect_value(t, sd_err, OCI_Error.None)
	defer store_close(&store_d)

	pulled_d, pd_err := pull_image(&store_d, basic_tag, Pull_Options{
		insecure_http      = true,
		docker_config_path = cfg_path,
		timeout_seconds    = 10,
	})
	defer pulled_image_destroy(&pulled_d)
	testing.expect_value(t, pd_err, OCI_Error.Unauthorized)
}
