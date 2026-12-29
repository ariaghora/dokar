package oci

import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private)
sha256_digest_str :: proc(data: []u8, allocator := context.allocator) -> string {
	raw := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	hex_bytes := hex.encode(raw, context.temp_allocator)
	return fmt.aprintf("sha256:%s", string(hex_bytes), allocator = allocator)
}

// =============================================================================
// 1. Image Reference Parser Tests
// =============================================================================

@(test)
test_parse_image_ref_valid_and_normalization :: proc(t: ^testing.T) {
	valid_digest := "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

	Case :: struct {
		input:     string,
		registry:  string,
		repo:      string,
		tag:       string,
		digest:    string,
		canonical: string,
	}

	cases := []Case{
		{
			input     = "alpine",
			registry  = "registry-1.docker.io",
			repo      = "library/alpine",
			tag       = "latest",
			digest    = "",
			canonical = "registry-1.docker.io/library/alpine:latest",
		},
		{
			input     = "alpine:3.21",
			registry  = "registry-1.docker.io",
			repo      = "library/alpine",
			tag       = "3.21",
			digest    = "",
			canonical = "registry-1.docker.io/library/alpine:3.21",
		},
		{
			input     = "library/ubuntu:24.04",
			registry  = "registry-1.docker.io",
			repo      = "library/ubuntu",
			tag       = "24.04",
			digest    = "",
			canonical = "registry-1.docker.io/library/ubuntu:24.04",
		},
		{
			input     = "oven/bun:alpine",
			registry  = "registry-1.docker.io",
			repo      = "oven/bun",
			tag       = "alpine",
			digest    = "",
			canonical = "registry-1.docker.io/oven/bun:alpine",
		},
		{
			input     = "docker.io/library/alpine:3.21",
			registry  = "registry-1.docker.io",
			repo      = "library/alpine",
			tag       = "3.21",
			digest    = "",
			canonical = "registry-1.docker.io/library/alpine:3.21",
		},
		{
			input     = "docker.io/alpine:3.21",
			registry  = "registry-1.docker.io",
			repo      = "library/alpine",
			tag       = "3.21",
			digest    = "",
			canonical = "registry-1.docker.io/library/alpine:3.21",
		},
		{
			input     = "index.docker.io/library/alpine",
			registry  = "registry-1.docker.io",
			repo      = "library/alpine",
			tag       = "latest",
			digest    = "",
			canonical = "registry-1.docker.io/library/alpine:latest",
		},
		{
			input     = "ghcr.io/owner/repo:v1.2.3",
			registry  = "ghcr.io",
			repo      = "owner/repo",
			tag       = "v1.2.3",
			digest    = "",
			canonical = "ghcr.io/owner/repo:v1.2.3",
		},
		{
			input     = "localhost:5000/app:dev",
			registry  = "localhost:5000",
			repo      = "app",
			tag       = "dev",
			digest    = "",
			canonical = "localhost:5000/app:dev",
		},
		{
			input     = "localhost:5000/app",
			registry  = "localhost:5000",
			repo      = "app",
			tag       = "latest",
			digest    = "",
			canonical = "localhost:5000/app:latest",
		},
		{
			input     = fmt.tprintf("alpine@%s", valid_digest),
			registry  = "registry-1.docker.io",
			repo      = "library/alpine",
			tag       = "",
			digest    = valid_digest,
			canonical = fmt.tprintf("registry-1.docker.io/library/alpine@%s", valid_digest),
		},
		{
			input     = fmt.tprintf("alpine:3.21@%s", valid_digest),
			registry  = "registry-1.docker.io",
			repo      = "library/alpine",
			tag       = "3.21",
			digest    = valid_digest,
			canonical = fmt.tprintf("registry-1.docker.io/library/alpine:3.21@%s", valid_digest),
		},
		{
			input     = fmt.tprintf("registry:5000/name@%s", valid_digest),
			registry  = "registry:5000",
			repo      = "name",
			tag       = "",
			digest    = valid_digest,
			canonical = fmt.tprintf("registry:5000/name@%s", valid_digest),
		},
	}

	for tc in cases {
		ref, err := parse_image_ref(tc.input)
		defer destroy_image_ref(&ref)
		testing.expectf(t, err == .None, "expected valid ref for %q, got %v", tc.input, err)
		testing.expect_value(t, ref.registry, tc.registry)
		testing.expect_value(t, ref.repository, tc.repo)
		testing.expect_value(t, ref.tag, tc.tag)
		testing.expect_value(t, ref.digest, tc.digest)
		testing.expect_value(t, ref.canonical, tc.canonical)
	}
}

@(test)
test_parse_image_ref_rejects_malformed :: proc(t: ^testing.T) {
	Bad_Case :: struct {
		input: string,
		want:  Ref_Error,
	}

	bad_cases := []Bad_Case{
		{"", .Empty},
		{" alpine", .Invalid_Whitespace},
		{"alpine:3.21 ", .Invalid_Whitespace},
		{"alpine 3.21", .Invalid_Whitespace},
		{"alpine\t3.21", .Invalid_Whitespace},
		{"Alpine:3.21", .Uppercase_Repository},
		{"ghcr.io/Owner/Repo:v1", .Uppercase_Repository},
		{"alpine:", .Invalid_Tag},
		{"alpine:.badtag", .Invalid_Tag},
		{"alpine:-badtag", .Invalid_Tag},
		{"alpine:bad:tag", .Invalid_Tag},
		{"alpine@", .Invalid_Digest},
		{"alpine@md5:0123456789abcdef0123456789abcdef", .Invalid_Digest},
		{"alpine@sha256:short", .Invalid_Digest},
		{"alpine@sha256:0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef", .Invalid_Digest},
		{"/alpine", .Invalid_Repository},
		{"alpine/", .Invalid_Repository},
		{"foo//bar:v1", .Invalid_Repository},
		{"ghcr.io/", .Invalid_Repository},
		{"localhost:99999/app:v1", .Invalid_Registry},
		{"localhost:abc/app:v1", .Invalid_Registry},
	}

	for bc in bad_cases {
		ref, err := parse_image_ref(bc.input)
		defer destroy_image_ref(&ref)
		testing.expectf(t, err == bc.want, "for %q expected %v, got %v", bc.input, bc.want, err)
	}
}

// =============================================================================
// 2. Bearer Auth Challenge & Docker Config Tests
// =============================================================================

@(test)
test_parse_www_authenticate_bearer :: proc(t: ^testing.T) {
	hdr := `Bearer realm="https://auth.docker.io/token",service="registry.docker.io",scope="repository:library/alpine:pull"`
	ch, ok := parse_www_authenticate_bearer(hdr)
	defer bearer_challenge_destroy(&ch)
	testing.expect(t, ok, "should parse standard Docker Hub WWW-Authenticate Bearer header")
	testing.expect_value(t, ch.realm, "https://auth.docker.io/token")
	testing.expect_value(t, ch.service, "registry.docker.io")
	testing.expect_value(t, ch.scope, "repository:library/alpine:pull")

	ch2, ok2 := parse_www_authenticate_bearer(`Basic realm="private"`)
	defer bearer_challenge_destroy(&ch2)
	testing.expect(t, !ok2, "Basic challenge must not parse as Bearer")
}

@(test)
test_docker_config_basic_auth_lookup :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar_oci_cfg_test_%d", os.get_pid())
	defer {
		os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	testing.expect(t, os.make_directory_all(tmp_dir) == nil, "mkdir temp config dir")
	cfg_path := fmt.aprintf("%s/config.json", tmp_dir)
	defer delete(cfg_path)

	cfg_json := `{
		"auths": {
			"https://index.docker.io/v1/": { "auth": "dXNlcjpwYXNz" },
			"ghcr.io": { "auth": "Z2hfdXNlcjpnaF90b2tlbg==" }
		}
	}`
	testing.expect(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_json) == nil, "write temp config.json")

	hub_auth, hub_ok := lookup_docker_config_basic_auth("registry-1.docker.io", cfg_path)
	defer delete(hub_auth)
	testing.expect(t, hub_ok, "should match Docker Hub auth entry")
	testing.expect_value(t, hub_auth, "Basic dXNlcjpwYXNz")

	ghcr_auth, ghcr_ok := lookup_docker_config_basic_auth("ghcr.io", cfg_path)
	defer delete(ghcr_auth)
	testing.expect(t, ghcr_ok, "should match ghcr.io auth entry")
	testing.expect_value(t, ghcr_auth, "Basic Z2hfdXNlcjpnaF90b2tlbg==")

	none_auth, none_ok := lookup_docker_config_basic_auth("quay.io", cfg_path)
	defer delete(none_auth)
	testing.expect(t, !none_ok, "unknown registry should not match")
}

// =============================================================================
// 3. Real Loopback Registry v2 + Cross-Origin CDN End-to-End Integration Test
// =============================================================================

@(private)
Mock_Blob :: struct {
	digest: string,
	data:   []u8,
}

@(private)
Mock_Registry_State :: struct {
	reg_socket:       posix.FD,
	cdn_socket:       posix.FD,
	reg_port:         int,
	cdn_port:         int,
	stop:             bool,

	expected_token:   string,

	index_json:       string,
	index_digest:     string,
	arm64_manifest:   string,
	arm64_digest:     string,
	amd64_only_index: string,
	corrupt_manifest: string,
	corrupt_digest:   string,

	blobs:            []Mock_Blob,
	corrupt_blob_dig: string,
	corrupt_blob_bad: []u8,

	token_requests:   i64,
	manifest_hits:    i64,
	blob_redirects:   i64,
	cdn_hits:         i64,
	cdn_auth_leaks:   i64,
}

@(private)
listen_loopback_tcp :: proc() -> (fd: posix.FD, port: int, ok: bool) {
	fd = posix.socket(.INET, .STREAM, .TCP)
	if fd < 0 {
		return -1, 0, false
	}
	one: c.int = 1
	_ = posix.setsockopt(fd, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
	sa: posix.sockaddr_in
	when ODIN_OS == .Darwin {
		sa.sin_len = size_of(posix.sockaddr_in)
	}
	sa.sin_family = .INET
	sa.sin_port = posix.in_port_t(0)
	sa.sin_addr.s_addr = posix.in_addr_t(0x7F00_0001)
	if posix.bind(fd, (^posix.sockaddr)(&sa), size_of(sa)) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	if posix.listen(fd, 16) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	bound: posix.sockaddr_in
	blen := posix.socklen_t(size_of(bound))
	if posix.getsockname(fd, (^posix.sockaddr)(&bound), &blen) != .OK {
		posix.close(fd)
		return -1, 0, false
	}
	return fd, int(u16(bound.sin_port)), true
}

@(private)
read_http_request :: proc(sock: posix.FD, buf: []u8) -> (req_str: string, ok: bool) {
	total := 0
	for total < len(buf) {
		rem := buf[total:]
		n := posix.recv(sock, raw_data(rem), uint(len(rem)), {})
		if n <= 0 {
			break
		}
		total += int(n)
		if strings.contains(string(buf[:total]), "\r\n\r\n") {
			return string(buf[:total]), true
		}
	}
	return "", false
}

@(private)
parse_req_line_and_auth :: proc(raw: string) -> (method: string, target: string, auth: string) {
	lines := strings.split(raw, "\r\n", context.temp_allocator)
	if len(lines) == 0 {
		return "", "", ""
	}
	parts := strings.split(lines[0], " ", context.temp_allocator)
	if len(parts) >= 2 {
		method = parts[0]
		target = parts[1]
	}
	for i := 1; i < len(lines); i += 1 {
		line := lines[i]
		if len(line) == 0 {
			break
		}
		colon := strings.index_byte(line, ':')
		if colon > 0 {
			k := strings.trim_space(line[:colon])
			v := strings.trim_space(line[colon + 1:])
			if strings.equal_fold(k, "Authorization") {
				auth = v
			}
		}
	}
	return method, target, auth
}

@(private)
send_all_tcp :: proc(sock: posix.FD, data: []u8) {
	off := 0
	for off < len(data) {
		rem := data[off:]
		n := posix.send(sock, raw_data(rem), uint(len(rem)), {})
		if n <= 0 {
			break
		}
		off += int(n)
	}
}

@(private)
send_http_response :: proc(sock: posix.FD, status_line: string, extra_headers: string, body: []u8) {
	hdr := fmt.tprintf(
		"HTTP/1.1 %s\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n",
		status_line,
		extra_headers,
		len(body),
	)
	send_all_tcp(sock, transmute([]u8)hdr)
	if len(body) > 0 {
		send_all_tcp(sock, body)
	}
}

@(private)
registry_server_thread :: proc(th: ^thread.Thread) {
	st := (^Mock_Registry_State)(th.data)
	buf: [8192]u8
	for !sync.atomic_load(&st.stop) {
		peer: posix.sockaddr
		plen := posix.socklen_t(size_of(peer))
		client := posix.accept(st.reg_socket, &peer, &plen)
		if client < 0 {
			if sync.atomic_load(&st.stop) {
				break
			}
			continue
		}
		defer posix.close(client)
		defer free_all(context.temp_allocator)

		raw, ok := read_http_request(client, buf[:])
		if !ok {
			continue
		}
		_, target, auth := parse_req_line_and_auth(raw)

		if strings.has_prefix(target, "/token") {
			sync.atomic_add(&st.token_requests, 1)
			tok_body := fmt.tprintf(`{{"token":"%s","expires_in":300}}`, st.expected_token)
			send_http_response(client, "200 OK", "Content-Type: application/json\r\n", transmute([]u8)tok_body)
			continue
		}

		want_auth := fmt.tprintf("Bearer %s", st.expected_token)
		if auth != want_auth {
			www := fmt.tprintf(
				`WWW-Authenticate: Bearer realm="http://127.0.0.1:%d/token",service="dokar-test",scope="repository:test/alpine:pull"` + "\r\n",
				st.reg_port,
			)
			send_http_response(client, "401 Unauthorized", www, transmute([]u8)string(`{"errors":[{"code":"UNAUTHORIZED"}]}`))
			continue
		}

		if target == "/v2/test/alpine/manifests/3.21" || target == "/v2/test/alpine/manifests/alias" {
			sync.atomic_add(&st.manifest_hits, 1)
			hdrs := fmt.tprintf("Content-Type: %s\r\nDocker-Content-Digest: %s\r\n", MEDIA_TYPE_OCI_INDEX, st.index_digest)
			send_http_response(client, "200 OK", hdrs, transmute([]u8)st.index_json)
			continue
		}
		if target == fmt.tprintf("/v2/test/alpine/manifests/%s", st.arm64_digest) {
			sync.atomic_add(&st.manifest_hits, 1)
			hdrs := fmt.tprintf("Content-Type: %s\r\nDocker-Content-Digest: %s\r\n", MEDIA_TYPE_OCI_MANIFEST, st.arm64_digest)
			send_http_response(client, "200 OK", hdrs, transmute([]u8)st.arm64_manifest)
			continue
		}
		if target == "/v2/test/amd64only/manifests/1.0" {
			sync.atomic_add(&st.manifest_hits, 1)
			hdrs := fmt.tprintf("Content-Type: %s\r\n", MEDIA_TYPE_DOCKER_MANIFEST_LIST)
			send_http_response(client, "200 OK", hdrs, transmute([]u8)st.amd64_only_index)
			continue
		}
		if target == "/v2/test/corrupt/manifests/1.0" {
			sync.atomic_add(&st.manifest_hits, 1)
			hdrs := fmt.tprintf("Content-Type: %s\r\nDocker-Content-Digest: %s\r\n", MEDIA_TYPE_OCI_MANIFEST, st.corrupt_digest)
			send_http_response(client, "200 OK", hdrs, transmute([]u8)st.corrupt_manifest)
			continue
		}

		if strings.has_prefix(target, "/v2/test/alpine/blobs/") || strings.has_prefix(target, "/v2/test/corrupt/blobs/") {
			last_slash := strings.last_index_byte(target, '/')
			dig := target[last_slash + 1:]
			sync.atomic_add(&st.blob_redirects, 1)
			loc := fmt.tprintf("Location: http://127.0.0.1:%d/cdn/blobs/%s\r\n", st.cdn_port, dig)
			send_http_response(client, "302 Found", loc, transmute([]u8)string("redirecting to cdn"))
			continue
		}

		send_http_response(client, "404 Not Found", "", transmute([]u8)string("not found"))
	}
}

@(private)
cdn_server_thread :: proc(th: ^thread.Thread) {
	st := (^Mock_Registry_State)(th.data)
	buf: [8192]u8
	for !sync.atomic_load(&st.stop) {
		peer: posix.sockaddr
		plen := posix.socklen_t(size_of(peer))
		client := posix.accept(st.cdn_socket, &peer, &plen)
		if client < 0 {
			if sync.atomic_load(&st.stop) {
				break
			}
			continue
		}
		defer posix.close(client)
		defer free_all(context.temp_allocator)

		raw, ok := read_http_request(client, buf[:])
		if !ok {
			continue
		}
		_, target, auth := parse_req_line_and_auth(raw)

		if len(auth) > 0 {
			sync.atomic_add(&st.cdn_auth_leaks, 1)
			send_http_response(client, "400 Bad Request", "", transmute([]u8)string("Authorization header leaked across origin"))
			continue
		}

		if strings.has_prefix(target, "/cdn/blobs/") {
			dig := target[len("/cdn/blobs/"):]
			sync.atomic_add(&st.cdn_hits, 1)
			if dig == st.corrupt_blob_dig {
				send_http_response(client, "200 OK", "Content-Type: application/octet-stream\r\n", st.corrupt_blob_bad)
				continue
			}
			for b in st.blobs {
				if b.digest == dig {
					send_http_response(client, "200 OK", "Content-Type: application/octet-stream\r\n", b.data)
					continue
				}
			}
		}

		send_http_response(client, "404 Not Found", "", transmute([]u8)string("blob not found"))
	}
}

@(test)
test_end_to_end_pull_auth_multiarch_redirect_cache_lookup_list_and_gc :: proc(t: ^testing.T) {
	layer1_data := transmute([]u8)string("fake-alpine-layer-1-tar-gzip-payload-0123456789")
	layer2_data := transmute([]u8)string("fake-alpine-layer-2-overlay-payload-abcdefghij")
	layer1_dig := sha256_digest_str(layer1_data)
	defer delete(layer1_dig)
	layer2_dig := sha256_digest_str(layer2_data)
	defer delete(layer2_dig)

	config_json := fmt.aprintf(
		`{{"architecture":"arm64","os":"linux","config":{{"Entrypoint":["/bin/sh","-c"],"Cmd":["echo hi"],"Env":["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin","FOO=bar"],"WorkingDir":"/app","User":"1000:1000"}},"rootfs":{{"type":"layers","diff_ids":["%s","%s"]}}}}`,
		layer1_dig,
		layer2_dig,
	)
	defer delete(config_json)
	config_bytes := transmute([]u8)config_json
	config_dig := sha256_digest_str(config_bytes)
	defer delete(config_dig)

	arm64_manifest := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":%d}},{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST,
		MEDIA_TYPE_OCI_CONFIG,
		config_dig,
		len(config_bytes),
		layer1_dig,
		len(layer1_data),
		layer2_dig,
		len(layer2_data),
	)
	defer delete(arm64_manifest)
	arm64_dig := sha256_digest_str(transmute([]u8)arm64_manifest)
	defer delete(arm64_dig)

	amd64_fake_dig := "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	attest_fake_dig := "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

	index_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","manifests":[{{"mediaType":"%s","digest":"%s","size":100,"platform":{{"os":"linux","architecture":"amd64"}}}},{{"mediaType":"%s","digest":"%s","size":50,"platform":{{"os":"unknown","architecture":"unknown"}}}},{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"arm64","variant":"v8"}}}}]}}`,
		MEDIA_TYPE_OCI_INDEX,
		MEDIA_TYPE_OCI_MANIFEST,
		amd64_fake_dig,
		MEDIA_TYPE_OCI_MANIFEST,
		attest_fake_dig,
		MEDIA_TYPE_OCI_MANIFEST,
		arm64_dig,
		len(arm64_manifest),
	)
	defer delete(index_json)
	index_dig := sha256_digest_str(transmute([]u8)index_json)
	defer delete(index_dig)

	amd64_only_index := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","manifests":[{{"mediaType":"%s","digest":"%s","size":100,"platform":{{"os":"linux","architecture":"amd64"}}}}]}}`,
		MEDIA_TYPE_DOCKER_MANIFEST_LIST,
		MEDIA_TYPE_DOCKER_MANIFEST_V2,
		amd64_fake_dig,
	)
	defer delete(amd64_only_index)

	corrupt_expected_bytes := transmute([]u8)string("good-uncorrupted-layer-content")
	corrupt_tampered_bytes := transmute([]u8)string("BAD!-uncorrupted-layer-content")
	corrupt_blob_dig := sha256_digest_str(corrupt_expected_bytes)
	defer delete(corrupt_blob_dig)

	corrupt_manifest := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST,
		MEDIA_TYPE_OCI_CONFIG,
		config_dig,
		len(config_bytes),
		corrupt_blob_dig,
		len(corrupt_expected_bytes),
	)
	defer delete(corrupt_manifest)
	corrupt_man_dig := sha256_digest_str(transmute([]u8)corrupt_manifest)
	defer delete(corrupt_man_dig)

	reg_sock, reg_port, reg_ok := listen_loopback_tcp()
	testing.expect(t, reg_ok, "listen registry tcp")

	cdn_sock, cdn_port, cdn_ok := listen_loopback_tcp()
	testing.expect(t, cdn_ok, "listen cdn tcp")

	blobs := [3]Mock_Blob{
		{digest = config_dig, data = config_bytes},
		{digest = layer1_dig, data = layer1_data},
		{digest = layer2_dig, data = layer2_data},
	}

	state := Mock_Registry_State{
		reg_socket       = reg_sock,
		cdn_socket       = cdn_sock,
		reg_port         = reg_port,
		cdn_port         = cdn_port,
		expected_token   = "test-token-42",
		index_json       = index_json,
		index_digest     = index_dig,
		arm64_manifest   = arm64_manifest,
		arm64_digest     = arm64_dig,
		amd64_only_index = amd64_only_index,
		corrupt_manifest = corrupt_manifest,
		corrupt_digest   = corrupt_man_dig,
		blobs            = blobs[:],
		corrupt_blob_dig = corrupt_blob_dig,
		corrupt_blob_bad = corrupt_tampered_bytes,
	}

	reg_th := thread.create(registry_server_thread)
	reg_th.data = &state
	thread.start(reg_th)

	cdn_th := thread.create(cdn_server_thread)
	cdn_th.data = &state
	thread.start(cdn_th)

	servers_stopped := false
	stop_servers := proc(st: ^Mock_Registry_State, rth, cth: ^thread.Thread, stopped: ^bool) {
		if stopped^ {
			return
		}
		stopped^ = true
		sync.atomic_store(&st.stop, true)
		posix.close(st.reg_socket)
		posix.close(st.cdn_socket)
		thread.join(rth)
		thread.destroy(rth)
		thread.join(cth)
		thread.destroy(cth)
	}
	defer stop_servers(&state, reg_th, cdn_th, &servers_stopped)

	store_dir := fmt.aprintf("/tmp/dokar_oci_e2e_%d_%d", os.get_pid(), reg_port)
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}

	store, open_err := store_open(store_dir)
	testing.expectf(t, open_err == .None, "store_open failed: %v", open_err)
	store_closed := false
	defer if !store_closed {
		store_close(&store)
	}

	opts := Pull_Options{
		insecure_http         = true,
		disable_docker_config = true,
		timeout_seconds       = 15,
	}

	ref_321 := fmt.aprintf("127.0.0.1:%d/test/alpine:3.21", reg_port)
	defer delete(ref_321)

	pulled, pull_err := pull_image(&store, ref_321, opts)
	defer pulled_image_destroy(&pulled)
	testing.expectf(t, pull_err == .None, "pull_image alpine:3.21 failed: %v", pull_err)
	testing.expect(t, !pulled.from_cache, "cold pull should not be from_cache")
	testing.expect_value(t, pulled.manifest_digest, arm64_dig)
	testing.expect_value(t, pulled.config_digest, config_dig)
	testing.expect_value(t, pulled.blobs_downloaded, 3)
	testing.expect_value(t, pulled.blobs_cached, 0)
	testing.expect_value(t, pulled.bytes_downloaded, u64(len(config_bytes) + len(layer1_data) + len(layer2_data)))
	testing.expect_value(t, sync.atomic_load(&state.cdn_auth_leaks), i64(0))
	testing.expect(t, sync.atomic_load(&state.token_requests) >= 1, "expected Bearer token fetch")
	testing.expect(t, sync.atomic_load(&state.blob_redirects) == 3, "expected 3 redirected blob downloads")
	testing.expect(t, sync.atomic_load(&state.cdn_hits) == 3, "expected 3 CDN blob hits")

	testing.expect_value(t, len(pulled.config.entrypoint), 2)
	if len(pulled.config.entrypoint) == 2 {
		testing.expect_value(t, pulled.config.entrypoint[0], "/bin/sh")
		testing.expect_value(t, pulled.config.entrypoint[1], "-c")
	}
	testing.expect_value(t, len(pulled.config.cmd), 1)
	if len(pulled.config.cmd) == 1 {
		testing.expect_value(t, pulled.config.cmd[0], "echo hi")
	}
	testing.expect_value(t, len(pulled.config.env), 2)
	if len(pulled.config.env) == 2 {
		testing.expect_value(t, pulled.config.env[1], "FOO=bar")
	}
	testing.expect_value(t, pulled.config.working_dir, "/app")
	testing.expect_value(t, pulled.config.user, "1000:1000")
	testing.expect_value(t, len(pulled.config.diff_ids), 2)

	testing.expect_value(t, len(pulled.layer_paths), 2)
	if len(pulled.layer_paths) == 2 {
		b1, r1 := os.read_entire_file(pulled.layer_paths[0], context.allocator)
		defer delete(b1)
		testing.expect(t, r1 == nil && string(b1) == string(layer1_data), "layer 0 bytes on disk")
		b2, r2 := os.read_entire_file(pulled.layer_paths[1], context.allocator)
		defer delete(b2)
		testing.expect(t, r2 == nil && string(b2) == string(layer2_data), "layer 1 bytes on disk")
	}

	explicit_arm64_opts := opts
	explicit_arm64_opts.target_os = "linux"
	explicit_arm64_opts.target_arch = "arm64"
	explicit_arm64_opts.platform_explicit = true
	ref_amd64 := fmt.aprintf("127.0.0.1:%d/test/amd64only:1.0", reg_port)
	defer delete(ref_amd64)
	amd_img, amd_err := pull_image(&store, ref_amd64, explicit_arm64_opts)
	defer pulled_image_destroy(&amd_img)
	testing.expect_value(t, amd_err, OCI_Error.No_Matching_Platform)

	ref_corrupt := fmt.aprintf("127.0.0.1:%d/test/corrupt:1.0", reg_port)
	defer delete(ref_corrupt)
	bad_img, bad_err := pull_image(&store, ref_corrupt, opts)
	defer pulled_image_destroy(&bad_img)
	testing.expect_value(t, bad_err, OCI_Error.Digest_Mismatch)

	bad_blob_path, bad_ok := store_blob_path(&store, corrupt_blob_dig)
	defer delete(bad_blob_path)
	if bad_ok {
		testing.expect(t, !os.exists(bad_blob_path), "corrupt blob must NOT exist in blobs/sha256/")
	}

	cdn_before := sync.atomic_load(&state.cdn_hits)
	pulled2, pull2_err := pull_image(&store, ref_321, opts)
	defer pulled_image_destroy(&pulled2)
	testing.expectf(t, pull2_err == .None, "repeat pull failed: %v", pull2_err)
	testing.expect(t, pulled2.from_cache, "repeat pull must be from_cache")
	testing.expect_value(t, pulled2.blobs_downloaded, 0)
	testing.expect_value(t, pulled2.bytes_downloaded, u64(0))
	testing.expect_value(t, sync.atomic_load(&state.cdn_hits), cdn_before)

	ref_alias := fmt.aprintf("127.0.0.1:%d/test/alpine:alias", reg_port)
	defer delete(ref_alias)
	pulled_alias, alias_err := pull_image(&store, ref_alias, opts)
	defer pulled_image_destroy(&pulled_alias)
	testing.expectf(t, alias_err == .None, "alias pull failed: %v", alias_err)
	testing.expect_value(t, pulled_alias.blobs_downloaded, 0)

	stop_servers(&state, reg_th, cdn_th, &servers_stopped)
	store_close(&store)
	store_closed = true

	store2, open2_err := store_open(store_dir)
	testing.expectf(t, open2_err == .None, "re-open store from index.dat failed: %v", open2_err)
	defer store_close(&store2)

	offline, off_err := lookup_image(&store2, ref_321)
	defer pulled_image_destroy(&offline)
	testing.expectf(t, off_err == .None, "offline lookup_image failed: %v", off_err)
	testing.expect(t, offline.from_cache, "offline lookup must be from_cache")
	testing.expect_value(t, offline.config.working_dir, "/app")
	testing.expect_value(t, offline.config.user, "1000:1000")
	testing.expect_value(t, len(offline.layer_paths), 2)

	summaries := list_images(&store2)
	defer image_summaries_destroy(summaries)
	testing.expect_value(t, len(summaries), 2)

	rm1, rm1_err := remove_image(&store2, ref_321)
	testing.expectf(t, rm1_err == .None, "remove_image tag 1 failed: %v", rm1_err)
	testing.expect(t, rm1.removed_ref, "tag 1 removed")
	testing.expect_value(t, rm1.blobs_removed, 0)

	offline_alias, off_alias_err := lookup_image(&store2, ref_alias)
	defer pulled_image_destroy(&offline_alias)
	testing.expectf(t, off_alias_err == .None, "alias must remain intact after removing sibling tag: %v", off_alias_err)

	rm2, rm2_err := remove_image(&store2, ref_alias)
	testing.expectf(t, rm2_err == .None, "remove_image alias failed: %v", rm2_err)
	testing.expect(t, rm2.removed_ref, "alias removed")
	testing.expect(t, rm2.blobs_removed >= 3, "expected >= 3 blobs GC'd when last tag removed")
	testing.expect(t, rm2.bytes_freed > 0, "expected bytes_freed > 0")

	summaries_after := list_images(&store2)
	defer image_summaries_destroy(summaries_after)
	testing.expect_value(t, len(summaries_after), 0)

	_, missing_err := lookup_image(&store2, ref_321)
	testing.expect_value(t, missing_err, OCI_Error.Image_Not_Cached)
}

@(test)
test_select_platform_descriptor_prefers_v8_and_handles_missing :: proc(t: ^testing.T) {
	d1 := "sha256:1111111111111111111111111111111111111111111111111111111111111111"
	d2 := "sha256:2222222222222222222222222222222222222222222222222222222222222222"
	d3 := "sha256:3333333333333333333333333333333333333333333333333333333333333333"

	descs := []Descriptor{
		{digest = d1, platform = {os = "linux", architecture = "amd64"}},
		{digest = d2, platform = {os = "linux", architecture = "arm64", variant = ""}},
		{digest = d3, platform = {os = "linux", architecture = "arm64", variant = "v8"}},
	}
	chosen, ok := select_platform_descriptor(descs)
	testing.expect(t, ok, "should find linux/arm64")
	testing.expect_value(t, chosen.digest, d3)

	// When only empty-variant arm64 exists, select it cleanly.
	descs_empty := []Descriptor{
		{digest = d1, platform = {os = "linux", architecture = "amd64"}},
		{digest = d2, platform = {os = "linux", architecture = "arm64", variant = ""}},
	}
	chosen2, ok2 := select_platform_descriptor(descs_empty)
	testing.expect(t, ok2, "should find empty-variant linux/arm64")
	testing.expect_value(t, chosen2.digest, d2)

	// When no linux/arm64 exists, return false.
	descs_none := []Descriptor{
		{digest = d1, platform = {os = "linux", architecture = "amd64"}},
		{digest = d2, platform = {os = "windows", architecture = "arm64"}},
	}
	_, ok3 := select_platform_descriptor(descs_none)
	testing.expect(t, !ok3, "must reject when no linux/arm64 exists")
}

@(test)
test_parse_image_config_handles_null_and_omitted_fields :: proc(t: ^testing.T) {
	// Typical real Alpine OCI image config where Entrypoint is null and WorkingDir/User are omitted.
	raw := `{"architecture":"arm64","os":"linux","config":{"Entrypoint":null,"Cmd":["/bin/sh"],"Env":["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]},"rootfs":{"type":"layers","diff_ids":["sha256:0000000000000000000000000000000000000000000000000000000000000001"]}}`
	cfg, err := parse_image_config(transmute([]u8)raw)
	defer image_config_destroy(&cfg)
	testing.expect_value(t, err, OCI_Error.None)
	testing.expect_value(t, cfg.architecture, "arm64")
	testing.expect_value(t, cfg.os, "linux")
	testing.expect_value(t, len(cfg.entrypoint), 0)
	testing.expect_value(t, len(cfg.cmd), 1)
	if len(cfg.cmd) == 1 {
		testing.expect_value(t, cfg.cmd[0], "/bin/sh")
	}
	testing.expect_value(t, cfg.working_dir, "")
	testing.expect_value(t, cfg.user, "")
	testing.expect_value(t, len(cfg.diff_ids), 1)
}

// =============================================================================
// 4. Bounded Parallel Layer Pull Tests (Deterministic Offline Mock Client)
// =============================================================================

@(private)
Offline_Mock_Blob :: struct {
	digest:         string,
	data:           []u8,
	download_count: i64,
}

@(private)
Offline_Parallel_Mock :: struct {
	manifest_json:       string,
	config_digest:       string,
	blobs:               []Offline_Mock_Blob,

	require_token:       string,
	token_fetches:       i64,

	barrier_target:      i64,
	in_flight:           i64,
	max_in_flight:       i64,
	active_workers:      i64,

	fail_digest:         string,
	fail_wait_in_flight: i64,
	cancel_wait_other:   bool,
	saw_cancel:          bool,

	record_order:        bool,
	order_mu:            sync.Mutex,
	download_order:      [dynamic]string,
	download_tids:       [dynamic]int,
	sleep_per_layer:     time.Duration,
}

@(private)
Progress_Test_Recorder :: struct {
	in_callback:      i64,
	overlap_detected: i64,
	manifest_layers:  int,
	dl_starts:        int,
	dl_progress:      int,
	verifying:        int,
	verified:         int,
	cached_slots:     [16]bool,
	cached_count:     int,
}

@(private)
test_progress_recorder_cb :: proc(user_data: rawptr, ev: Progress_Event) {
	rec := (^Progress_Test_Recorder)(user_data)
	cur := sync.atomic_add(&rec.in_callback, 1) + 1
	if cur > 1 {
		sync.atomic_add(&rec.overlap_detected, 1)
	}
	defer sync.atomic_sub(&rec.in_callback, 1)

	#partial switch ev.phase {
	case .Manifest_Layer:
		rec.manifest_layers += 1
	case .Blob_Download_Start:
		if ev.blob_kind == .Layer do rec.dl_starts += 1
	case .Blob_Download_Progress:
		if ev.blob_kind == .Layer do rec.dl_progress += 1
	case .Blob_Verifying:
		if ev.blob_kind == .Layer do rec.verifying += 1
	case .Blob_Verified:
		if ev.blob_kind == .Layer do rec.verified += 1
	case .Blob_Cached:
		if ev.blob_kind == .Layer {
			rec.cached_count += 1
			if ev.index >= 0 && ev.index < len(rec.cached_slots) {
				rec.cached_slots[ev.index] = true
			}
		}
	}
}

@(private)
offline_mock_request :: proc(
	user_data: rawptr,
	req: HTTP_Request,
	allocator := context.allocator,
) -> (
	resp: HTTP_Response,
	err: HTTP_Error,
) {
	m := (^Offline_Parallel_Mock)(user_data)
	headers := make([dynamic]HTTP_Header, 0, 2, allocator)
	body := make([dynamic]u8, 0, 256, allocator)

	if strings.contains(req.url, "/token") {
		sync.atomic_add(&m.token_fetches, 1)
		tok_json := fmt.aprintf(`{{"token":"%s","expires_in":300}}`, m.require_token, allocator = allocator)
		defer delete(tok_json, allocator)
		append(&body, ..transmute([]u8)tok_json)
		append(&headers, HTTP_Header{
			name  = strings.clone("Content-Type", allocator),
			value = strings.clone("application/json", allocator),
		})
		return HTTP_Response{
			status_code = 200,
			headers     = headers,
			body        = body,
			final_url   = strings.clone(req.url, allocator),
		}, .None
	}

	if strings.contains(req.url, "/manifests/") {
		append(&body, ..transmute([]u8)m.manifest_json)
		append(&headers, HTTP_Header{
			name  = strings.clone("Content-Type", allocator),
			value = strings.clone(MEDIA_TYPE_OCI_MANIFEST, allocator),
		})
		return HTTP_Response{
			status_code = 200,
			headers     = headers,
			body        = body,
			final_url   = strings.clone(req.url, allocator),
		}, .None
	}

	return HTTP_Response{
		status_code = 404,
		headers     = headers,
		body        = body,
		final_url   = strings.clone(req.url, allocator),
	}, .None
}

@(private)
offline_mock_download :: proc(
	user_data: rawptr,
	req: HTTP_Request,
	dest_path: string,
	allocator := context.allocator,
) -> (
	res: HTTP_Download_Result,
	err: HTTP_Error,
) {
	m := (^Offline_Parallel_Mock)(user_data)
	last_slash := strings.last_index_byte(req.url, '/')
	if last_slash < 0 || last_slash + 1 >= len(req.url) {
		return {}, .Invalid_URL
	}
	dig := req.url[last_slash + 1:]

	blob: ^Offline_Mock_Blob = nil
	for &b in m.blobs {
		if b.digest == dig {
			blob = &b
			break
		}
	}
	if blob == nil {
		return HTTP_Download_Result{
			status_code = 404,
			headers     = make([dynamic]HTTP_Header, 0, 0, allocator),
			final_url   = strings.clone(req.url, allocator),
		}, .None
	}

	is_layer := dig != m.config_digest
	if is_layer && len(m.require_token) > 0 {
		auth_hdr, _ := http_header_get(req.headers, "Authorization")
		want_auth := fmt.aprintf("Bearer %s", m.require_token, allocator = allocator)
		defer delete(want_auth, allocator)
		if auth_hdr != want_auth {
			headers := make([dynamic]HTTP_Header, 0, 1, allocator)
			append(&headers, HTTP_Header{
				name  = strings.clone("WWW-Authenticate", allocator),
				value = strings.clone(`Bearer realm="http://mock.local/token",service="mock",scope="repository:test/img:pull"`, allocator),
			})
			return HTTP_Download_Result{
				status_code = 401,
				headers     = headers,
				final_url   = strings.clone(req.url, allocator),
			}, .None
		}
	}

	if is_layer {
		sync.atomic_add(&m.active_workers, 1)
		defer sync.atomic_sub(&m.active_workers, 1)

		cur := sync.atomic_add(&m.in_flight, 1) + 1
		defer sync.atomic_sub(&m.in_flight, 1)
		for {
			prev := sync.atomic_load(&m.max_in_flight)
			if cur <= prev do break
			if _, ok := sync.atomic_compare_exchange_weak(&m.max_in_flight, prev, cur); ok do break
		}

		if m.record_order {
			sync.mutex_lock(&m.order_mu)
			append(&m.download_order, blob.digest)
			append(&m.download_tids, sync.current_thread_id())
			sync.mutex_unlock(&m.order_mu)
		}

		if m.barrier_target > 1 {
			deadline := time.tick_now()
			for sync.atomic_load(&m.max_in_flight) < m.barrier_target {
				if req.cancel_flag != nil && sync.atomic_load(req.cancel_flag) {
					break
				}
				if time.tick_since(deadline) > 2 * time.Second {
					break
				}
				time.sleep(1 * time.Millisecond)
			}
		}

		if len(m.fail_digest) > 0 && dig == m.fail_digest {
			if m.fail_wait_in_flight > 1 {
				deadline := time.tick_now()
				for sync.atomic_load(&m.in_flight) < m.fail_wait_in_flight {
					if time.tick_since(deadline) > 2 * time.Second {
						break
					}
					time.sleep(1 * time.Millisecond)
				}
			}
			return HTTP_Download_Result{
				status_code = 404,
				headers     = make([dynamic]HTTP_Header, 0, 0, allocator),
				final_url   = strings.clone(req.url, allocator),
			}, .None
		}

		if m.cancel_wait_other && len(m.fail_digest) > 0 && dig != m.fail_digest {
			// Write a partial temp file to prove cleanup on cancellation.
			_ = os.write_entire_file(dest_path, transmute([]u8)string("partial-layer-bytes"))
			deadline := time.tick_now()
			for {
				if req.cancel_flag != nil && sync.atomic_load(req.cancel_flag) {
					sync.atomic_store(&m.saw_cancel, true)
					return {}, .Transfer_Failed
				}
				if time.tick_since(deadline) > 2 * time.Second {
					break
				}
				time.sleep(1 * time.Millisecond)
			}
		}

		if m.sleep_per_layer > 0 {
			time.sleep(m.sleep_per_layer)
		}
	}

	sync.atomic_add(&blob.download_count, 1)
	if werr := os.write_entire_file(dest_path, blob.data); werr != nil {
		return {}, .File_Write_Failed
	}
	if req.progress_cb != nil {
		total := u64(len(blob.data))
		req.progress_cb(req.progress_userdata, total / 2, total)
		req.progress_cb(req.progress_userdata, total, total)
	}

	raw: [32]u8
	_ = hash.hash_bytes_to_buffer(.SHA256, blob.data, raw[:])
	hex_buf := hex.encode(raw[:], allocator)

	return HTTP_Download_Result{
		status_code   = 200,
		headers       = make([dynamic]HTTP_Header, 0, 0, allocator),
		bytes_written = u64(len(blob.data)),
		sha256_hex    = string(hex_buf),
		final_url     = strings.clone(req.url, allocator),
	}, .None
}

@(private)
build_offline_manifest :: proc(
	config_dig: string,
	config_size: int,
	layer_digests: []string,
	layer_sizes: []int,
	allocator := context.allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, 512, allocator)
	fmt.sbprintf(
		&sb,
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[`,
		MEDIA_TYPE_OCI_MANIFEST,
		MEDIA_TYPE_OCI_CONFIG,
		config_dig,
		config_size,
	)
	for i := 0; i < len(layer_digests); i += 1 {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(
			&sb,
			`{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":%d}}`,
			layer_digests[i],
			layer_sizes[i],
		)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(test)
test_pull_image_parallel_layers_true_concurrency :: proc(t: ^testing.T) {
	cfg_bytes := transmute([]u8)string(`{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/sh"]},"rootfs":{"type":"layers","diff_ids":[]}}`)
	cfg_dig := sha256_digest_str(cfg_bytes)
	defer delete(cfg_dig)

	l0_data := transmute([]u8)string("parallel-layer-payload-zero-0000000000")
	l1_data := transmute([]u8)string("parallel-layer-payload-one--1111111111")
	l2_data := transmute([]u8)string("parallel-layer-payload-two--2222222222")
	l3_data := transmute([]u8)string("parallel-layer-payload-three3333333333")
	l0_dig := sha256_digest_str(l0_data); defer delete(l0_dig)
	l1_dig := sha256_digest_str(l1_data); defer delete(l1_dig)
	l2_dig := sha256_digest_str(l2_data); defer delete(l2_dig)
	l3_dig := sha256_digest_str(l3_data); defer delete(l3_dig)

	layer_digs := [4]string{l0_dig, l1_dig, l2_dig, l3_dig}
	layer_szs := [4]int{len(l0_data), len(l1_data), len(l2_data), len(l3_data)}
	manifest := build_offline_manifest(cfg_dig, len(cfg_bytes), layer_digs[:], layer_szs[:])
	defer delete(manifest)

	blobs := [5]Offline_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0_data},
		{digest = l1_dig, data = l1_data},
		{digest = l2_dig, data = l2_data},
		{digest = l3_dig, data = l3_data},
	}

	mock := Offline_Parallel_Mock{
		manifest_json  = manifest,
		config_digest  = cfg_dig,
		blobs          = blobs[:],
		require_token  = "parallel-tok-99",
		barrier_target = 2,
	}
	rec := Progress_Test_Recorder{}

	store_dir := fmt.aprintf("/tmp/dokar_oci_par_conc_%d", os.get_pid())
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expectf(t, serr == .None, "store_open failed: %v", serr)
	defer store_close(&store)

	opts := Pull_Options{
		client = HTTP_Client{
			user_data        = &mock,
			request          = offline_mock_request,
			download_to_file = offline_mock_download,
		},
		insecure_http         = true,
		disable_docker_config = true,
		max_concurrency       = 0, // exercises default DEFAULT_PULL_CONCURRENCY
		progress_cb           = test_progress_recorder_cb,
		progress_userdata     = &rec,
	}

	pulled, perr := pull_image(&store, "mock.local/test/parallel:v1", opts)
	defer pulled_image_destroy(&pulled)
	testing.expectf(t, perr == .None, "parallel pull_image failed: %v", perr)
	testing.expectf(t, sync.atomic_load(&mock.max_in_flight) >= 2, "expected max_in_flight >= 2, got %d", sync.atomic_load(&mock.max_in_flight))
	testing.expect_value(t, sync.atomic_load(&mock.active_workers), i64(0))
	testing.expect_value(t, sync.atomic_load(&rec.overlap_detected), i64(0))
	testing.expect(t, sync.atomic_load(&mock.token_fetches) >= 1, "expected mutex-guarded bearer token fetch")
	testing.expect_value(t, rec.manifest_layers, 4)
	testing.expect_value(t, rec.dl_starts, 4)
	testing.expect(t, rec.dl_progress >= 8, "expected HTTP progress callbacks for all 4 layers")
	testing.expect_value(t, rec.verifying, 4)
	testing.expect_value(t, rec.verified, 4)

	testing.expect_value(t, pulled.blobs_downloaded, 5)
	testing.expect_value(t, pulled.blobs_cached, 0)
	testing.expect_value(t, len(pulled.layer_paths), 4)
	testing.expect_value(t, len(pulled.layer_digests), 4)
	expected_data := [4][]u8{l0_data, l1_data, l2_data, l3_data}
	for i := 0; i < 4; i += 1 {
		testing.expect_value(t, pulled.layer_digests[i], layer_digs[i])
		got, rerr := os.read_entire_file(pulled.layer_paths[i], context.allocator)
		defer delete(got)
		testing.expectf(t, rerr == nil && string(got) == string(expected_data[i]), "layer %d content mismatch", i)
	}
}

@(test)
test_pull_image_duplicate_layer_deduplication :: proc(t: ^testing.T) {
	cfg_bytes := transmute([]u8)string(`{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/sh"]},"rootfs":{"type":"layers","diff_ids":[]}}`)
	cfg_dig := sha256_digest_str(cfg_bytes)
	defer delete(cfg_dig)

	a_data := transmute([]u8)string("dup-layer-alpha-content-aaaaaaaaaa")
	b_data := transmute([]u8)string("dup-layer-bravo-content-bbbbbbbbbb")
	c_data := transmute([]u8)string("dup-layer-charlie-content-cccccccc")
	a_dig := sha256_digest_str(a_data); defer delete(a_dig)
	b_dig := sha256_digest_str(b_data); defer delete(b_dig)
	c_dig := sha256_digest_str(c_data); defer delete(c_dig)

	// Order: [A, B, A, C, B] -> only 3 unique layer downloads, all 5 slots preserved in order.
	layer_digs := [5]string{a_dig, b_dig, a_dig, c_dig, b_dig}
	layer_szs := [5]int{len(a_data), len(b_data), len(a_data), len(c_data), len(b_data)}
	manifest := build_offline_manifest(cfg_dig, len(cfg_bytes), layer_digs[:], layer_szs[:])
	defer delete(manifest)

	blobs := [4]Offline_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = a_dig, data = a_data},
		{digest = b_dig, data = b_data},
		{digest = c_dig, data = c_data},
	}

	mock := Offline_Parallel_Mock{
		manifest_json = manifest,
		config_digest = cfg_dig,
		blobs         = blobs[:],
	}
	rec := Progress_Test_Recorder{}

	store_dir := fmt.aprintf("/tmp/dokar_oci_par_dedup_%d", os.get_pid())
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expectf(t, serr == .None, "store_open failed: %v", serr)
	defer store_close(&store)

	opts := Pull_Options{
		client = HTTP_Client{
			user_data        = &mock,
			request          = offline_mock_request,
			download_to_file = offline_mock_download,
		},
		insecure_http         = true,
		disable_docker_config = true,
		max_concurrency       = 4,
		progress_cb           = test_progress_recorder_cb,
		progress_userdata     = &rec,
	}

	pulled, perr := pull_image(&store, "mock.local/test/dedup:v1", opts)
	defer pulled_image_destroy(&pulled)
	testing.expectf(t, perr == .None, "dedup pull_image failed: %v", perr)

	// Each unique layer must be downloaded strictly once.
	testing.expect_value(t, sync.atomic_load(&blobs[1].download_count), i64(1))
	testing.expect_value(t, sync.atomic_load(&blobs[2].download_count), i64(1))
	testing.expect_value(t, sync.atomic_load(&blobs[3].download_count), i64(1))

	testing.expect_value(t, pulled.blobs_downloaded, 4) // 1 config + 3 unique layers
	testing.expect_value(t, pulled.blobs_cached, 2)     // 2 duplicate layer slots
	testing.expect_value(t, len(pulled.layer_digests), 5)
	testing.expect_value(t, len(pulled.layer_paths), 5)

	// Exact slot ordering and paths preserved.
	for i := 0; i < 5; i += 1 {
		testing.expect_value(t, pulled.layer_digests[i], layer_digs[i])
	}
	testing.expect_value(t, pulled.layer_paths[0], pulled.layer_paths[2])
	testing.expect_value(t, pulled.layer_paths[1], pulled.layer_paths[4])

	// Duplicate slots emitted Blob_Cached.
	testing.expect_value(t, rec.cached_count, 2)
	testing.expect(t, rec.cached_slots[2], "duplicate slot 2 should emit Blob_Cached")
	testing.expect(t, rec.cached_slots[4], "duplicate slot 4 should emit Blob_Cached")
	testing.expect_value(t, rec.dl_starts, 3)
	testing.expect_value(t, rec.verified, 3)
}

@(test)
test_pull_image_parallel_first_error_cancellation :: proc(t: ^testing.T) {
	cfg_bytes := transmute([]u8)string(`{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/sh"]},"rootfs":{"type":"layers","diff_ids":[]}}`)
	cfg_dig := sha256_digest_str(cfg_bytes)
	defer delete(cfg_dig)

	l0_data := transmute([]u8)string("cancel-layer-0-fails")
	l1_data := transmute([]u8)string("cancel-layer-1-sibling")
	l2_data := transmute([]u8)string("cancel-layer-2-sibling")
	l3_data := transmute([]u8)string("cancel-layer-3-queued")
	l4_data := transmute([]u8)string("cancel-layer-4-queued")
	l5_data := transmute([]u8)string("cancel-layer-5-queued")
	l0_dig := sha256_digest_str(l0_data); defer delete(l0_dig)
	l1_dig := sha256_digest_str(l1_data); defer delete(l1_dig)
	l2_dig := sha256_digest_str(l2_data); defer delete(l2_dig)
	l3_dig := sha256_digest_str(l3_data); defer delete(l3_dig)
	l4_dig := sha256_digest_str(l4_data); defer delete(l4_dig)
	l5_dig := sha256_digest_str(l5_data); defer delete(l5_dig)

	layer_digs := [6]string{l0_dig, l1_dig, l2_dig, l3_dig, l4_dig, l5_dig}
	layer_szs := [6]int{len(l0_data), len(l1_data), len(l2_data), len(l3_data), len(l4_data), len(l5_data)}
	manifest := build_offline_manifest(cfg_dig, len(cfg_bytes), layer_digs[:], layer_szs[:])
	defer delete(manifest)

	blobs := [7]Offline_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0_data},
		{digest = l1_dig, data = l1_data},
		{digest = l2_dig, data = l2_data},
		{digest = l3_dig, data = l3_data},
		{digest = l4_dig, data = l4_data},
		{digest = l5_dig, data = l5_data},
	}

	mock := Offline_Parallel_Mock{
		manifest_json       = manifest,
		config_digest       = cfg_dig,
		blobs               = blobs[:],
		fail_digest         = l0_dig,
		fail_wait_in_flight = 2,
		cancel_wait_other   = true,
	}

	store_dir := fmt.aprintf("/tmp/dokar_oci_par_cancel_%d", os.get_pid())
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expectf(t, serr == .None, "store_open failed: %v", serr)
	defer store_close(&store)

	opts := Pull_Options{
		client = HTTP_Client{
			user_data        = &mock,
			request          = offline_mock_request,
			download_to_file = offline_mock_download,
		},
		insecure_http         = true,
		disable_docker_config = true,
		max_concurrency       = 3,
	}

	pulled, perr := pull_image(&store, "mock.local/test/cancel:v1", opts)
	defer pulled_image_destroy(&pulled)
	testing.expect_value(t, perr, OCI_Error.Not_Found)
	testing.expect(t, sync.atomic_load(&mock.saw_cancel), "expected sibling worker to observe atomic cancel_flag")
	testing.expect_value(t, sync.atomic_load(&mock.active_workers), i64(0))

	// Queued layers must not have been downloaded after first-error cancellation.
	testing.expect_value(t, sync.atomic_load(&blobs[4].download_count), i64(0))
	testing.expect_value(t, sync.atomic_load(&blobs[5].download_count), i64(0))
	testing.expect_value(t, sync.atomic_load(&blobs[6].download_count), i64(0))

	// Temp directory must have zero leftover .part files.
	tmp_entries, derr := os.read_directory_by_path(store.tmp_dir, -1, context.allocator)
	testing.expectf(t, derr == nil, "read tmp_dir failed: %v", derr)
	if derr == nil {
		defer os.file_info_slice_delete(tmp_entries, context.allocator)
		testing.expect_value(t, len(tmp_entries), 0)
	}

	// Failed pull must not be indexed.
	_, lerr := lookup_image(&store, "mock.local/test/cancel:v1")
	testing.expect_value(t, lerr, OCI_Error.Image_Not_Cached)
}

@(test)
test_pull_image_max_concurrency_one_sequential :: proc(t: ^testing.T) {
	cfg_bytes := transmute([]u8)string(`{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/sh"]},"rootfs":{"type":"layers","diff_ids":[]}}`)
	cfg_dig := sha256_digest_str(cfg_bytes)
	defer delete(cfg_dig)

	l0_data := transmute([]u8)string("seq-layer-0")
	l1_data := transmute([]u8)string("seq-layer-1")
	l2_data := transmute([]u8)string("seq-layer-2")
	l3_data := transmute([]u8)string("seq-layer-3")
	l0_dig := sha256_digest_str(l0_data); defer delete(l0_dig)
	l1_dig := sha256_digest_str(l1_data); defer delete(l1_dig)
	l2_dig := sha256_digest_str(l2_data); defer delete(l2_dig)
	l3_dig := sha256_digest_str(l3_data); defer delete(l3_dig)

	layer_digs := [4]string{l0_dig, l1_dig, l2_dig, l3_dig}
	layer_szs := [4]int{len(l0_data), len(l1_data), len(l2_data), len(l3_data)}
	manifest := build_offline_manifest(cfg_dig, len(cfg_bytes), layer_digs[:], layer_szs[:])
	defer delete(manifest)

	blobs := [5]Offline_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0_data},
		{digest = l1_dig, data = l1_data},
		{digest = l2_dig, data = l2_data},
		{digest = l3_dig, data = l3_data},
	}

	caller_tid := sync.current_thread_id()
	mock := Offline_Parallel_Mock{
		manifest_json   = manifest,
		config_digest   = cfg_dig,
		blobs           = blobs[:],
		record_order    = true,
		download_order  = make([dynamic]string, 0, 8),
		download_tids   = make([dynamic]int, 0, 8),
		sleep_per_layer = 2 * time.Millisecond,
	}
	defer delete(mock.download_order)
	defer delete(mock.download_tids)

	store_dir := fmt.aprintf("/tmp/dokar_oci_par_seq_%d", os.get_pid())
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expectf(t, serr == .None, "store_open failed: %v", serr)
	defer store_close(&store)

	opts := Pull_Options{
		client = HTTP_Client{
			user_data        = &mock,
			request          = offline_mock_request,
			download_to_file = offline_mock_download,
		},
		insecure_http         = true,
		disable_docker_config = true,
		max_concurrency       = 1,
	}

	pulled, perr := pull_image(&store, "mock.local/test/seq:v1", opts)
	defer pulled_image_destroy(&pulled)
	testing.expectf(t, perr == .None, "sequential pull_image failed: %v", perr)
	testing.expect_value(t, sync.atomic_load(&mock.max_in_flight), i64(1))
	testing.expect_value(t, len(mock.download_order), 4)
	testing.expect_value(t, len(mock.download_tids), 4)
	for i := 0; i < 4; i += 1 {
		testing.expect_value(t, mock.download_order[i], layer_digs[i])
		testing.expect_value(t, mock.download_tids[i], caller_tid)
		testing.expect_value(t, pulled.layer_digests[i], layer_digs[i])
	}
}

@(private = "file")
Concurrent_Index_Writer_Ctx :: struct {
	store_dir:   string,
	shared:      ^Store, // nil -> open independent Store (simulates separate process)
	worker_id:   int,
	commits:     int,
	failures:    ^i64,
	allocator:   mem.Allocator,
}

@(private = "file")
concurrent_index_writer_proc :: proc(th: ^thread.Thread) {
	defer free_all(context.temp_allocator)
	w := (^Concurrent_Index_Writer_Ctx)(th.data)
	a := w.allocator

	local_store: Store
	target := w.shared
	if target == nil {
		s, serr := store_open(w.store_dir, a)
		if serr != .None {
			sync.atomic_add(w.failures, 1)
			return
		}
		local_store = s
		target = &local_store
	}
	defer if w.shared == nil {
		store_close(&local_store)
	}

	for j in 0 ..< w.commits {
		payload := fmt.aprintf("layer-data-worker-%d-iter-%d", w.worker_id, j, allocator = a)
		defer delete(payload, a)
		dig, sz, berr := store_put_blob(target, transmute([]u8)payload, a)
		if berr != .None {
			sync.atomic_add(w.failures, 1)
			return
		}
		defer delete(dig, a)

		tag := fmt.aprintf("parallel-svc-%d:v%d", w.worker_id, j, allocator = a)
		defer delete(tag, a)

		cfg := Image_Config{
			architecture = "arm64",
			os           = "linux",
			cmd          = []string{"/bin/sh"},
			diff_ids     = []string{dig},
		}
		mdig, cdig, cerr := store_commit_local_image(target, []string{tag}, cfg, []string{dig}, []i64{sz}, nil, 0, a)
		if cerr != .None {
			sync.atomic_add(w.failures, 1)
			return
		}
		delete(mdig, a)
		delete(cdig, a)
	}
}

@(test)
test_oci_store_concurrent_index_commits_no_lost_updates :: proc(t: ^testing.T) {
	store_dir := fmt.aprintf("/tmp/dokar_oci_concurrent_idx_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}

	// Initialize store directory once before spawning concurrent writers.
	shared, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&shared)

	NUM_WORKERS :: 8
	COMMITS_PER_WORKER :: 5
	failures: i64 = 0
	ctxs: [NUM_WORKERS]Concurrent_Index_Writer_Ctx
	threads: [NUM_WORKERS]^thread.Thread

	// Half share one ^Store (multi-stage threads); half open independent Store handles (multi-process compose builds).
	for i in 0 ..< NUM_WORKERS {
		ctxs[i] = Concurrent_Index_Writer_Ctx{
			store_dir = store_dir,
			shared    = &shared if (i % 2 == 0) else nil,
			worker_id = i,
			commits   = COMMITS_PER_WORKER,
			failures  = &failures,
			allocator = context.allocator,
		}
		th := thread.create(concurrent_index_writer_proc)
		testing.expect(t, th != nil, "thread.create failed")
		th.data = &ctxs[i]
		threads[i] = th
		thread.start(th)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, failures, i64(0))

	// Verify on-disk index has every single committed tag with zero lost updates or corruption!
	verify_store, verr := store_open(store_dir)
	testing.expect_value(t, verr, OCI_Error.None)
	defer store_close(&verify_store)

	imgs := list_images(&verify_store)
	defer image_summaries_destroy(imgs)
	testing.expect_value(t, len(imgs), NUM_WORKERS * COMMITS_PER_WORKER)

	for i in 0 ..< NUM_WORKERS {
		for j in 0 ..< COMMITS_PER_WORKER {
			tag := fmt.aprintf("parallel-svc-%d:v%d", i, j, allocator = context.temp_allocator)
			img, lerr := lookup_image(&verify_store, tag)
			testing.expectf(t, lerr == .None, "lost image tag '%s': %v", tag, lerr)
			if lerr == .None {
				pulled_image_destroy(&img)
			}
		}
	}
}

@(test)
test_oci_tmp_pid_parsing_and_concurrency_safe_sweep :: proc(t: ^testing.T) {
	// 1. Verify exact PID parsing for oci/tmp/*.part and oci/rootfs/.tmp-*.img.
	pid1, ok1 := parse_tmp_part_pid("blob-50001-1.part")
	testing.expect(t, ok1 && pid1 == 50001, "parse blob-<pid>-<seq>.part")
	pid2, ok2 := parse_tmp_part_pid("manifest-42-99.part")
	testing.expect(t, ok2 && pid2 == 42, "parse manifest-<pid>-<seq>.part")
	_, bad1 := parse_tmp_part_pid("download-123.part")
	testing.expect(t, !bad1, "reject single-dash .part without pid+seq")
	_, bad2 := parse_tmp_part_pid("blob-0-1.part")
	testing.expect(t, !bad2, "reject zero pid")
	_, bad3 := parse_tmp_part_pid("blob-abc-1.part")
	testing.expect(t, !bad3, "reject non-numeric pid")

	rpid1, rok1 := parse_rootfs_tmp_pid(".tmp-deadbeef0123-50001-3-1a2b3c4d.img")
	testing.expect(t, rok1 && rpid1 == 50001, "parse .tmp-<hex>-<pid>-<seq>-<ts>.img")
	_, rbad1 := parse_rootfs_tmp_pid(".tmp-corrupt.img")
	testing.expect(t, !rbad1, "reject unparseable .tmp-.img")
	_, rbad2 := parse_rootfs_tmp_pid("deadbeef.img")
	testing.expect(t, !rbad2, "reject regular rootfs .img")

	// 2. Verify sweep_dead_tmp_files and sweep_unreferenced_artifacts preserve live-PID temp files
	//    while sweeping dead-PID and unparseable stale temp files.
	store_dir := fmt.aprintf("/tmp/dokar_oci_pid_sweep_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)
	_ = os.make_directory_all(store.rootfs_dir)

	live_part := fmt.aprintf("%s/blob-50001-1.part", store.tmp_dir)
	dead_part := fmt.aprintf("%s/blob-50002-1.part", store.tmp_dir)
	unparseable_part := fmt.aprintf("%s/legacy-123.part", store.tmp_dir)
	live_rtmp := fmt.aprintf("%s/.tmp-aaaa1111-50001-2-1234abcd.img", store.rootfs_dir)
	dead_rtmp := fmt.aprintf("%s/.tmp-bbbb2222-50002-2-1234abcd.img", store.rootfs_dir)
	unparseable_rtmp := fmt.aprintf("%s/.tmp-corrupt.img", store.rootfs_dir)
	defer {
		delete(live_part)
		delete(dead_part)
		delete(unparseable_part)
		delete(live_rtmp)
		delete(dead_rtmp)
		delete(unparseable_rtmp)
	}

	testing.expect(t, os.write_entire_file(live_part, transmute([]u8)string("live-part")) == nil, "write live part")
	testing.expect(t, os.write_entire_file(dead_part, transmute([]u8)string("dead-part-bytes")) == nil, "write dead part")
	testing.expect(t, os.write_entire_file(unparseable_part, transmute([]u8)string("stale-part")) == nil, "write stale part")
	testing.expect(t, os.write_entire_file(live_rtmp, transmute([]u8)string("live-rtmp")) == nil, "write live rootfs tmp")
	testing.expect(t, os.write_entire_file(dead_rtmp, transmute([]u8)string("dead-rtmp-bytes")) == nil, "write dead rootfs tmp")
	testing.expect(t, os.write_entire_file(unparseable_rtmp, transmute([]u8)string("corrupt-rtmp")) == nil, "write corrupt rootfs tmp")

	alive_50001 :: proc(pid: i32) -> bool { return pid == 50001 }

	sw := sweep_unreferenced_artifacts(&store, nil, alive_50001)
	testing.expect_value(t, sw.tmp_removed, 4)
	testing.expect_value(t, sw.rootfs_removed, 0)
	testing.expect(t, sw.bytes_freed > 0, "bytes freed from dead/stale tmp files")
	testing.expect(t, os.is_file(live_part), "live-PID tmp/*.part MUST be preserved")
	testing.expect(t, os.is_file(live_rtmp), "live-PID rootfs/.tmp-*.img MUST be preserved")
	testing.expect(t, !os.is_file(dead_part), "dead-PID tmp/*.part MUST be swept")
	testing.expect(t, !os.is_file(unparseable_part), "unparseable tmp/*.part MUST be swept")
	testing.expect(t, !os.is_file(dead_rtmp), "dead-PID rootfs/.tmp-*.img MUST be swept")
	testing.expect(t, !os.is_file(unparseable_rtmp), "unparseable rootfs/.tmp-*.img MUST be swept")
}

@(test)
test_oci_tag_overwrite_auto_gc_and_protected_rootfs :: proc(t: ^testing.T) {
	store_dir := fmt.aprintf("/tmp/dokar_oci_overwrite_gc_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)
	_ = os.make_directory_all(store.rootfs_dir)

	// Shared base layer + unique v1/v2/v3/v4 layers.
	base_dig, base_sz, e0 := store_put_blob(&store, transmute([]u8)string("shared-base-layer"))
	v1_dig, v1_sz, e1 := store_put_blob(&store, transmute([]u8)string("unique-layer-v1"))
	v2_dig, v2_sz, e2 := store_put_blob(&store, transmute([]u8)string("unique-layer-v2"))
	v3_dig, v3_sz, e3 := store_put_blob(&store, transmute([]u8)string("unique-layer-v3"))
	v4_dig, v4_sz, e4 := store_put_blob(&store, transmute([]u8)string("unique-layer-v4"))
	defer {
		delete(base_dig); delete(v1_dig); delete(v2_dig); delete(v3_dig); delete(v4_dig)
	}
	testing.expect(t, e0 == .None && e1 == .None && e2 == .None && e3 == .None && e4 == .None, "put test blobs")

	cfg := Image_Config{architecture = "arm64", os = "linux"}

	// 1. Commit app:latest (v1) + sibling tag app:v1, materialize synthetic rootfs/<man1>.img.
	man1, cfg1, c1 := store_commit_local_image(&store, []string{"app:latest", "app:v1"}, cfg, []string{base_dig, v1_dig}, []i64{base_sz, v1_sz}, nil, 1700000001)
	defer { delete(man1); delete(cfg1) }
	testing.expect_value(t, c1, OCI_Error.None)
	r1_path, _ := rootfs_image_path(&store, man1)
	defer delete(r1_path)
	testing.expect(t, os.write_entire_file(r1_path, transmute([]u8)string("rootfs-v1-bytes")) == nil, "write rootfs v1")

	// Overwrite app:latest -> v2 while app:v1 STILL references man1.
	man2, cfg2, c2 := store_commit_local_image(&store, []string{"app:latest"}, cfg, []string{base_dig, v2_dig}, []i64{base_sz, v2_sz}, nil, 1700000002)
	defer { delete(man2); delete(cfg2) }
	testing.expect_value(t, c2, OCI_Error.None)
	testing.expect(t, os.is_file(r1_path), "v1 rootfs MUST stay while sibling tag app:v1 still references man1")
	v1_bpath, _ := store_blob_path(&store, v1_dig)
	defer delete(v1_bpath)
	testing.expect(t, os.is_file(v1_bpath), "v1 blob MUST stay while sibling tag app:v1 still references it")

	// 2. Materialize rootfs/<man2>.img, then overwrite app:latest -> v3 (no other tag references man2).
	r2_path, _ := rootfs_image_path(&store, man2)
	defer delete(r2_path)
	testing.expect(t, os.write_entire_file(r2_path, transmute([]u8)string("rootfs-v2-bytes")) == nil, "write rootfs v2")
	v2_bpath, _ := store_blob_path(&store, v2_dig)
	man2_bpath, _ := store_blob_path(&store, man2)
	cfg2_bpath, _ := store_blob_path(&store, cfg2)
	base_bpath, _ := store_blob_path(&store, base_dig)
	defer { delete(v2_bpath); delete(man2_bpath); delete(cfg2_bpath); delete(base_bpath) }

	man3, cfg3, c3 := store_commit_local_image(&store, []string{"app:latest"}, cfg, []string{base_dig, v3_dig}, []i64{base_sz, v3_sz}, nil, 1700000003)
	defer { delete(man3); delete(cfg3) }
	testing.expect_value(t, c3, OCI_Error.None)
	testing.expect(t, !os.is_file(r2_path), "unreferenced overwritten rootfs v2 MUST be auto-removed")
	testing.expect(t, !os.is_file(v2_bpath), "unreferenced overwritten layer v2 MUST be auto-removed")
	testing.expect(t, !os.is_file(man2_bpath), "unreferenced overwritten manifest v2 MUST be auto-removed")
	testing.expect(t, !os.is_file(cfg2_bpath), "unreferenced overwritten config v2 MUST be auto-removed")
	testing.expect(t, os.is_file(base_bpath), "shared base layer MUST be preserved")

	// 3. Materialize rootfs/<man3>.img, protect it as container-in-use, then overwrite app:latest -> v4.
	r3_path, _ := rootfs_image_path(&store, man3)
	defer delete(r3_path)
	testing.expect(t, os.write_entire_file(r3_path, transmute([]u8)string("rootfs-v3-protected")) == nil, "write rootfs v3")
	man4, cfg4, c4 := store_commit_local_image(&store, []string{"app:latest"}, cfg, []string{base_dig, v4_dig}, []i64{base_sz, v4_sz}, nil, 1700000004, context.allocator, []string{r3_path})
	defer { delete(man4); delete(cfg4) }
	testing.expect_value(t, c4, OCI_Error.None)
	testing.expect(t, os.is_file(r3_path), "container-protected rootfs v3 MUST be preserved across tag overwrite")

	// 4. Overwrite app:v1 via tag_image(app:latest -> app:v1): man1 becomes unreferenced and MUST be swept!
	terr := tag_image(&store, "app:latest", "app:v1")
	testing.expect_value(t, terr, OCI_Error.None)
	testing.expect(t, !os.is_file(r1_path), "tag_image overwrite MUST auto-remove unreferenced old rootfs")
	testing.expect(t, !os.is_file(v1_bpath), "tag_image overwrite MUST auto-remove unreferenced old layer blob")
}

@(test)
test_oci_remove_image_sweeps_orphans_and_dead_tmp_safely :: proc(t: ^testing.T) {
	store_dir := fmt.aprintf("/tmp/dokar_oci_rmi_sweep_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)
	_ = os.make_directory_all(store.rootfs_dir)

	ldig, lsz, lerr := store_put_blob(&store, transmute([]u8)string("svc-layer-data"))
	defer delete(ldig)
	testing.expect_value(t, lerr, OCI_Error.None)
	man, cfg_d, cerr := store_commit_local_image(&store, []string{"svc:1"}, Image_Config{architecture = "arm64", os = "linux"}, []string{ldig}, []i64{lsz}, nil, 1700000010)
	defer { delete(man); delete(cfg_d) }
	testing.expect_value(t, cerr, OCI_Error.None)

	svc_rootfs, _ := rootfs_image_path(&store, man)
	orphan_rootfs := fmt.aprintf("%s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.img", store.rootfs_dir)
	prot_rootfs := fmt.aprintf("%s/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.img", store.rootfs_dir)
	live_part := fmt.aprintf("%s/blob-60001-1.part", store.tmp_dir)
	dead_part := fmt.aprintf("%s/blob-60002-1.part", store.tmp_dir)
	live_rtmp := fmt.aprintf("%s/.tmp-cccc-60001-1-ab.img", store.rootfs_dir)
	dead_rtmp := fmt.aprintf("%s/.tmp-dddd-60002-1-ab.img", store.rootfs_dir)
	defer {
		delete(svc_rootfs); delete(orphan_rootfs); delete(prot_rootfs)
		delete(live_part); delete(dead_part); delete(live_rtmp); delete(dead_rtmp)
	}

	_ = os.write_entire_file(svc_rootfs, transmute([]u8)string("svc-rootfs"))
	_ = os.write_entire_file(orphan_rootfs, transmute([]u8)string("orphan-rootfs"))
	_ = os.write_entire_file(prot_rootfs, transmute([]u8)string("protected-rootfs"))
	_ = os.write_entire_file(live_part, transmute([]u8)string("live-part"))
	_ = os.write_entire_file(dead_part, transmute([]u8)string("dead-part"))
	_ = os.write_entire_file(live_rtmp, transmute([]u8)string("live-rtmp"))
	_ = os.write_entire_file(dead_rtmp, transmute([]u8)string("dead-rtmp"))

	alive_60001 :: proc(pid: i32) -> bool { return pid == 60001 }

	rm, rerr := remove_image(&store, "svc:1", []string{prot_rootfs}, alive_60001)
	testing.expect_value(t, rerr, OCI_Error.None)
	testing.expect(t, rm.removed_ref, "svc:1 removed")
	testing.expect(t, rm.rootfs_removed, "rootfs_removed true")
	testing.expect_value(t, rm.rootfs_removed_count, 2)
	testing.expect_value(t, rm.tmp_removed, 2)
	testing.expect(t, !os.is_file(svc_rootfs), "removed image rootfs deleted")
	testing.expect(t, !os.is_file(orphan_rootfs), "previously orphaned rootfs swept by remove_image")
	testing.expect(t, os.is_file(prot_rootfs), "container-protected rootfs preserved by remove_image")
	testing.expect(t, !os.is_file(dead_part), "dead-PID .part swept by remove_image")
	testing.expect(t, !os.is_file(dead_rtmp), "dead-PID .tmp-*.img swept by remove_image")
	testing.expect(t, os.is_file(live_part), "live-PID .part preserved by remove_image")
	testing.expect(t, os.is_file(live_rtmp), "live-PID .tmp-*.img preserved by remove_image")
}

@(test)
test_oci_pull_image_sweeps_dead_tmp_and_overwritten_tag :: proc(t: ^testing.T) {
	Mock_Reg :: struct {
		manifest_json: string,
		config_bytes:  []u8,
		config_dig:    string,
		layer_bytes:   []u8,
		layer_dig:     string,
	}

	mock_req :: proc(ud: rawptr, req: HTTP_Request, allocator := context.allocator) -> (resp: HTTP_Response, err: HTTP_Error) {
		mr := (^Mock_Reg)(ud)
		resp.headers = make([dynamic]HTTP_Header, 0, 2, allocator)
		resp.body = make([dynamic]u8, 0, len(mr.manifest_json), allocator)
		resp.final_url = strings.clone(req.url, allocator)
		if strings.contains(req.url, "/manifests/") {
			resp.status_code = 200
			append(&resp.headers, HTTP_Header{name = strings.clone("Content-Type", allocator), value = strings.clone(MEDIA_TYPE_OCI_MANIFEST, allocator)})
			append(&resp.body, ..transmute([]u8)mr.manifest_json)
			return resp, .None
		}
		resp.status_code = 404
		return resp, .None
	}

	mock_dl :: proc(ud: rawptr, req: HTTP_Request, dest_path: string, allocator := context.allocator) -> (res: HTTP_Download_Result, err: HTTP_Error) {
		mr := (^Mock_Reg)(ud)
		res.headers = make([dynamic]HTTP_Header, 0, 1, allocator)
		res.final_url = strings.clone(req.url, allocator)
		data: []u8
		dig: string
		if strings.has_suffix(req.url, mr.config_dig) {
			data = mr.config_bytes
			dig = mr.config_dig
		} else if strings.has_suffix(req.url, mr.layer_dig) {
			data = mr.layer_bytes
			dig = mr.layer_dig
		} else {
			res.status_code = 404
			return res, .None
		}
		if os.write_entire_file(dest_path, data) != nil {
			return res, .Init_Failed
		}
		_, h, _ := split_digest(dig)
		res.sha256_hex = strings.clone(h, allocator)
		res.status_code = 200
		res.bytes_written = u64(len(data))
		return res, .None
	}

	store_dir := fmt.aprintf("/tmp/dokar_oci_pull_gc_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)
	_ = os.make_directory_all(store.rootfs_dir)

	// Place dead-PID and live-PID .part files before pull_image runs.
	live_part := fmt.aprintf("%s/blob-70001-1.part", store.tmp_dir)
	dead_part := fmt.aprintf("%s/blob-70002-1.part", store.tmp_dir)
	defer { delete(live_part); delete(dead_part) }
	_ = os.write_entire_file(live_part, transmute([]u8)string("live-pull-part"))
	_ = os.write_entire_file(dead_part, transmute([]u8)string("dead-pull-part"))

	alive_70001 :: proc(pid: i32) -> bool { return pid == 70001 }

	cfg1_bytes := transmute([]u8)string(`{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/v1"]}}`)
	lay1_bytes := transmute([]u8)string("pull-layer-v1")
	cfg1_dig := compute_sha256_digest(cfg1_bytes, context.allocator)
	lay1_dig := compute_sha256_digest(lay1_bytes, context.allocator)
	defer { delete(cfg1_dig); delete(lay1_dig) }
	man1_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"%s","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST, MEDIA_TYPE_OCI_CONFIG, cfg1_dig, len(cfg1_bytes), MEDIA_TYPE_OCI_LAYER_GZIP, lay1_dig, len(lay1_bytes),
	)
	defer delete(man1_json)

	mr := Mock_Reg{
		manifest_json = man1_json,
		config_bytes  = cfg1_bytes,
		config_dig    = cfg1_dig,
		layer_bytes   = lay1_bytes,
		layer_dig     = lay1_dig,
	}
	popts := Pull_Options{
		client                = HTTP_Client{user_data = &mr, request = mock_req, download_to_file = mock_dl},
		insecure_http         = true,
		disable_docker_config = true,
		pid_alive_fn          = alive_70001,
	}

	img1, err1 := pull_image(&store, "127.0.0.1:5000/demo/app:latest", popts)
	testing.expect_value(t, err1, OCI_Error.None)
	defer pulled_image_destroy(&img1)
	testing.expect(t, !os.is_file(dead_part), "pull_image MUST self-heal dead-PID .part files")
	testing.expect(t, os.is_file(live_part), "pull_image MUST preserve live-PID .part files")

	// Materialize synthetic rootfs for v1, then re-pull app:latest to v2.
	r1_path, _ := rootfs_image_path(&store, img1.manifest_digest)
	lay1_bpath, _ := store_blob_path(&store, lay1_dig)
	defer { delete(r1_path); delete(lay1_bpath) }
	_ = os.write_entire_file(r1_path, transmute([]u8)string("pulled-rootfs-v1"))

	cfg2_bytes := transmute([]u8)string(`{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/v2"]}}`)
	lay2_bytes := transmute([]u8)string("pull-layer-v2-updated")
	cfg2_dig := compute_sha256_digest(cfg2_bytes, context.allocator)
	lay2_dig := compute_sha256_digest(lay2_bytes, context.allocator)
	defer { delete(cfg2_dig); delete(lay2_dig) }
	man2_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"%s","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST, MEDIA_TYPE_OCI_CONFIG, cfg2_dig, len(cfg2_bytes), MEDIA_TYPE_OCI_LAYER_GZIP, lay2_dig, len(lay2_bytes),
	)
	defer delete(man2_json)
	mr.manifest_json = man2_json
	mr.config_bytes = cfg2_bytes
	mr.config_dig = cfg2_dig
	mr.layer_bytes = lay2_bytes
	mr.layer_dig = lay2_dig

	img2, err2 := pull_image(&store, "127.0.0.1:5000/demo/app:latest", popts)
	testing.expect_value(t, err2, OCI_Error.None)
	defer pulled_image_destroy(&img2)
	testing.expect(t, !os.is_file(r1_path), "re-pulling tag to new digest MUST auto-remove old unreferenced rootfs")
	testing.expect(t, !os.is_file(lay1_bpath), "re-pulling tag to new digest MUST auto-remove old unreferenced layer blob")
	testing.expect(t, os.is_file(live_part), "live-PID .part STILL preserved after tag-overwrite GC")
}

@(test)
test_normalize_platform_and_select_amd64_descriptor :: proc(t: ^testing.T) {
	Arm_Case :: struct {
		input:     string,
		want_os:   string,
		want_arch: string,
		want_ok:   bool,
	}
	cases := [?]Arm_Case{
		{"linux/arm64", "linux", "arm64", true},
		{"linux/arm64/v8", "linux", "arm64", true},
		{"arm64", "linux", "arm64", true},
		{"aarch64", "linux", "arm64", true},
		{"linux/aarch64", "linux", "arm64", true},
		{"LINUX/ARM64/V8", "linux", "arm64", true},
		{"linux/amd64", "linux", "amd64", true},
		{"amd64", "linux", "amd64", true},
		{"x86_64", "linux", "amd64", true},
		{"linux/x86_64", "linux", "amd64", true},
		{"LINUX/AMD64", "linux", "amd64", true},
		{"", "", "", false},
		{"linux/386", "", "", false},
		{"linux/s390x", "", "", false},
		{"linux/riscv64", "", "", false},
		{"linux/arm/v7", "", "", false},
		{"windows/amd64", "", "", false},
		{"darwin/arm64", "", "", false},
		{"bogus", "", "", false},
	}
	for tc in cases {
		got_os, got_arch, got_ok := normalize_platform(tc.input)
		testing.expectf(t, got_ok == tc.want_ok, "normalize_platform(%q) ok=%v want %v", tc.input, got_ok, tc.want_ok)
		testing.expectf(t, got_os == tc.want_os, "normalize_platform(%q) os=%q want %q", tc.input, got_os, tc.want_os)
		testing.expectf(t, got_arch == tc.want_arch, "normalize_platform(%q) arch=%q want %q", tc.input, got_arch, tc.want_arch)
	}

	testing.expect_value(t, canonical_platform("linux", "arm64"), "linux/arm64")
	testing.expect_value(t, canonical_platform("linux", "amd64"), "linux/amd64")
	testing.expect_value(t, canonical_platform("windows", "amd64"), "")
	testing.expect(t, strings.contains(UNSUPPORTED_PLATFORM_ERR_MSG, "linux/arm64"), "error mentions linux/arm64")
	testing.expect(t, strings.contains(UNSUPPORTED_PLATFORM_ERR_MSG, "linux/amd64"), "error mentions linux/amd64")

	d_v3 := "sha256:1111111111111111111111111111111111111111111111111111111111111111"
	d_base := "sha256:2222222222222222222222222222222222222222222222222222222222222222"
	d_arm := "sha256:3333333333333333333333333333333333333333333333333333333333333333"

	descs := []Descriptor{
		{digest = d_v3, platform = {os = "linux", architecture = "amd64", variant = "v3"}},
		{digest = d_arm, platform = {os = "linux", architecture = "arm64", variant = "v8"}},
		{digest = d_base, platform = {os = "linux", architecture = "amd64", variant = ""}},
	}
	chosen_amd, ok_amd := select_platform_descriptor(descs, "linux", "amd64")
	testing.expect(t, ok_amd, "should select linux/amd64")
	testing.expect_value(t, chosen_amd.digest, d_base)

	// Alias x86_64 in descriptor matches amd64.
	alias_descs := []Descriptor{
		{digest = d_base, platform = {os = "linux", architecture = "x86_64"}},
	}
	chosen_alias, ok_alias := select_platform_descriptor(alias_descs, "linux", "amd64")
	testing.expect(t, ok_alias, "should match x86_64 alias as amd64")
	testing.expect_value(t, chosen_alias.digest, d_base)

	// Arm64-only index returns false when requesting linux/amd64.
	arm_only := []Descriptor{
		{digest = d_arm, platform = {os = "linux", architecture = "arm64", variant = "v8"}},
	}
	_, ok_miss := select_platform_descriptor(arm_only, "linux", "amd64")
	testing.expect(t, !ok_miss, "arm64-only index must not match linux/amd64")
}

@(test)
test_multiarch_pull_auto_fallback_explicit_rejection_and_tag_switching :: proc(t: ^testing.T) {
	Manifest_Entry :: struct {
		key:          string, // substring matched after "/v2/"
		content_type: string,
		body:         string,
	}
	Blob_Entry :: struct {
		digest: string,
		data:   []u8,
	}
	Multi_Mock :: struct {
		manifests: []Manifest_Entry,
		blobs:     []Blob_Entry,
	}

	mock_req :: proc(ud: rawptr, req: HTTP_Request, alloc := context.allocator) -> (resp: HTTP_Response, err: HTTP_Error) {
		m := (^Multi_Mock)(ud)
		resp.headers = make([dynamic]HTTP_Header, 0, 2, alloc)
		resp.body = make([dynamic]u8, 0, 0, alloc)
		resp.final_url = strings.clone(req.url, alloc)
		if idx := strings.index(req.url, "/v2/"); idx >= 0 {
			path := req.url[idx + 4:]
			for me in m.manifests {
				if path == me.key {
					resp.status_code = 200
					append(&resp.headers, HTTP_Header{
						name  = strings.clone("Content-Type", alloc),
						value = strings.clone(me.content_type, alloc),
					})
					append(&resp.body, ..transmute([]u8)me.body)
					return resp, .None
				}
			}
		}
		resp.status_code = 404
		return resp, .None
	}
	mock_dl :: proc(ud: rawptr, req: HTTP_Request, dest_path: string, alloc := context.allocator) -> (res: HTTP_Download_Result, err: HTTP_Error) {
		m := (^Multi_Mock)(ud)
		res.headers = make([dynamic]HTTP_Header, 0, 1, alloc)
		res.final_url = strings.clone(req.url, alloc)
		for b in m.blobs {
			if strings.has_suffix(req.url, b.digest) {
				if os.write_entire_file(dest_path, b.data) != nil {
					return res, .File_Write_Failed
				}
				_, hex_part, _ := split_digest(b.digest)
				res.status_code = 200
				res.bytes_written = u64(len(b.data))
				res.sha256_hex = strings.clone(hex_part, alloc)
				return res, .None
			}
		}
		res.status_code = 404
		return res, .None
	}

	arm_layer := transmute([]u8)string("arm64-layer-bytes")
	amd_layer := transmute([]u8)string("amd64-layer-bytes-distinct")
	arm_lay_dig := compute_sha256_digest(arm_layer, context.allocator)
	amd_lay_dig := compute_sha256_digest(amd_layer, context.allocator)
	defer { delete(arm_lay_dig); delete(amd_lay_dig) }

	arm_cfg := transmute([]u8)string(`{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/arm"]}}`)
	amd_cfg := transmute([]u8)string(`{"architecture":"amd64","os":"linux","config":{"Cmd":["/bin/amd"]}}`)
	s390x_cfg := transmute([]u8)string(`{"architecture":"s390x","os":"linux","config":{"Cmd":["/bin/s390x"]}}`)
	win_cfg := transmute([]u8)string(`{"architecture":"amd64","os":"windows","config":{"Cmd":["cmd.exe"]}}`)
	arm_cfg_dig := compute_sha256_digest(arm_cfg, context.allocator)
	amd_cfg_dig := compute_sha256_digest(amd_cfg, context.allocator)
	s390x_cfg_dig := compute_sha256_digest(s390x_cfg, context.allocator)
	win_cfg_dig := compute_sha256_digest(win_cfg, context.allocator)
	defer { delete(arm_cfg_dig); delete(amd_cfg_dig); delete(s390x_cfg_dig); delete(win_cfg_dig) }

	arm_man := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"%s","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST, MEDIA_TYPE_OCI_CONFIG, arm_cfg_dig, len(arm_cfg), MEDIA_TYPE_OCI_LAYER_GZIP, arm_lay_dig, len(arm_layer),
	)
	amd_man := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"%s","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST, MEDIA_TYPE_OCI_CONFIG, amd_cfg_dig, len(amd_cfg), MEDIA_TYPE_OCI_LAYER_GZIP, amd_lay_dig, len(amd_layer),
	)
	s390x_man := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"%s","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST, MEDIA_TYPE_OCI_CONFIG, s390x_cfg_dig, len(s390x_cfg), MEDIA_TYPE_OCI_LAYER_GZIP, amd_lay_dig, len(amd_layer),
	)
	win_man := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"%s","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST, MEDIA_TYPE_OCI_CONFIG, win_cfg_dig, len(win_cfg), MEDIA_TYPE_OCI_LAYER_GZIP, amd_lay_dig, len(amd_layer),
	)
	defer { delete(arm_man); delete(amd_man); delete(s390x_man); delete(win_man) }

	arm_man_dig := compute_sha256_digest(transmute([]u8)arm_man, context.allocator)
	amd_man_dig := compute_sha256_digest(transmute([]u8)amd_man, context.allocator)
	defer { delete(arm_man_dig); delete(amd_man_dig) }

	multi_index := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","manifests":[{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"amd64"}}}},{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"arm64","variant":"v8"}}}}]}}`,
		MEDIA_TYPE_OCI_INDEX,
		MEDIA_TYPE_OCI_MANIFEST, amd_man_dig, len(amd_man),
		MEDIA_TYPE_OCI_MANIFEST, arm_man_dig, len(arm_man),
	)
	amd64_only_index := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","manifests":[{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"amd64"}}}}]}}`,
		MEDIA_TYPE_DOCKER_MANIFEST_LIST,
		MEDIA_TYPE_OCI_MANIFEST, amd_man_dig, len(amd_man),
	)
	defer { delete(multi_index); delete(amd64_only_index) }

	k_multi_arm := fmt.aprintf("demo/multi/manifests/%s", arm_man_dig)
	k_multi_amd := fmt.aprintf("demo/multi/manifests/%s", amd_man_dig)
	k_amd_idx_man := fmt.aprintf("demo/amd64idx/manifests/%s", amd_man_dig)
	defer { delete(k_multi_arm); delete(k_multi_amd); delete(k_amd_idx_man) }

	manifests := []Manifest_Entry{
		{"demo/multi/manifests/latest", MEDIA_TYPE_OCI_INDEX, multi_index},
		{k_multi_arm, MEDIA_TYPE_OCI_MANIFEST, arm_man},
		{k_multi_amd, MEDIA_TYPE_OCI_MANIFEST, amd_man},
		{"demo/amd64idx/manifests/1.0", MEDIA_TYPE_DOCKER_MANIFEST_LIST, amd64_only_index},
		{k_amd_idx_man, MEDIA_TYPE_OCI_MANIFEST, amd_man},
		{"demo/amd64single/manifests/1.0", MEDIA_TYPE_OCI_MANIFEST, amd_man},
		{"demo/arm64single/manifests/1.0", MEDIA_TYPE_OCI_MANIFEST, arm_man},
		{"demo/s390x/manifests/1.0", MEDIA_TYPE_OCI_MANIFEST, s390x_man},
		{"demo/win/manifests/1.0", MEDIA_TYPE_OCI_MANIFEST, win_man},
	}
	blobs := []Blob_Entry{
		{arm_cfg_dig, arm_cfg},
		{amd_cfg_dig, amd_cfg},
		{s390x_cfg_dig, s390x_cfg},
		{win_cfg_dig, win_cfg},
		{arm_lay_dig, arm_layer},
		{amd_lay_dig, amd_layer},
	}
	mm := Multi_Mock{manifests = manifests, blobs = blobs}

	store_dir := fmt.aprintf("/tmp/dokar_multiarch_oci_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer { _ = os.remove_all(store_dir); delete(store_dir) }
	store, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)

	base_opts := Pull_Options{
		client                = HTTP_Client{user_data = &mm, request = mock_req, download_to_file = mock_dl},
		insecure_http         = true,
		disable_docker_config = true,
	}

	// 1. Multi-arch index with default options picks native linux/arm64 without fallback.
	img_arm, err_arm := pull_image(&store, "127.0.0.1:5000/demo/multi:latest", base_opts)
	testing.expect_value(t, err_arm, OCI_Error.None)
	defer pulled_image_destroy(&img_arm)
	testing.expect_value(t, img_arm.manifest_digest, arm_man_dig)
	testing.expect_value(t, img_arm.resolved_os, "linux")
	testing.expect_value(t, img_arm.resolved_arch, "arm64")
	testing.expect_value(t, img_arm.fell_back_to_amd64, false)

	// 2. Local lookup with explicit linux/amd64 MUST NOT falsely hit cached linux/arm64.
	_, miss_err := lookup_image(&store, "127.0.0.1:5000/demo/multi:latest", context.allocator, "linux", "amd64", true)
	testing.expect_value(t, miss_err, OCI_Error.No_Matching_Platform)
	hit_arm, hit_arm_err := lookup_image(&store, "127.0.0.1:5000/demo/multi:latest", context.allocator, "linux", "arm64", true)
	testing.expect_value(t, hit_arm_err, OCI_Error.None)
	testing.expect_value(t, hit_arm.resolved_arch, "arm64")
	pulled_image_destroy(&hit_arm)

	// 3. Pulling same tag with explicit --platform linux/amd64 switches local tag cleanly.
	amd_opts := base_opts
	amd_opts.target_os = "linux"
	amd_opts.target_arch = "amd64"
	amd_opts.platform_explicit = true
	img_amd, err_amd := pull_image(&store, "127.0.0.1:5000/demo/multi:latest", amd_opts)
	testing.expect_value(t, err_amd, OCI_Error.None)
	defer pulled_image_destroy(&img_amd)
	testing.expect_value(t, img_amd.manifest_digest, amd_man_dig)
	testing.expect_value(t, img_amd.resolved_os, "linux")
	testing.expect_value(t, img_amd.resolved_arch, "amd64")
	testing.expect_value(t, img_amd.fell_back_to_amd64, false)

	// Now explicit arm64 lookup fails, explicit amd64 lookup succeeds, and list_images reports amd64.
	_, miss_arm_err := lookup_image(&store, "127.0.0.1:5000/demo/multi:latest", context.allocator, "linux", "arm64", true)
	testing.expect_value(t, miss_arm_err, OCI_Error.No_Matching_Platform)
	hit_amd, hit_amd_err := lookup_image(&store, "127.0.0.1:5000/demo/multi:latest", context.allocator, "linux", "amd64", true)
	testing.expect_value(t, hit_amd_err, OCI_Error.None)
	testing.expect_value(t, hit_amd.resolved_os, "linux")
	testing.expect_value(t, hit_amd.resolved_arch, "amd64")
	pulled_image_destroy(&hit_amd)

	sums := list_images(&store)
	defer image_summaries_destroy(sums)
	testing.expect_value(t, len(sums), 1)
	if len(sums) == 1 {
		testing.expect_value(t, sums[0].os, "linux")
		testing.expect_value(t, sums[0].architecture, "amd64")
	}

	// 4. Auto-fallback on amd64-only OCI index when --platform is omitted.
	fb_idx, fb_idx_err := pull_image(&store, "127.0.0.1:5000/demo/amd64idx:1.0", base_opts)
	testing.expect_value(t, fb_idx_err, OCI_Error.None)
	defer pulled_image_destroy(&fb_idx)
	testing.expect_value(t, fb_idx.fell_back_to_amd64, true)
	testing.expect_value(t, fb_idx.resolved_os, "linux")
	testing.expect_value(t, fb_idx.resolved_arch, "amd64")
	testing.expect_value(t, fb_idx.manifest_digest, amd_man_dig)

	// Non-explicit default lookup hits cached auto-fallback amd64 image.
	hit_fb, hit_fb_err := lookup_image(&store, "127.0.0.1:5000/demo/amd64idx:1.0", context.allocator, "linux", "arm64", false)
	testing.expect_value(t, hit_fb_err, OCI_Error.None)
	testing.expect_value(t, hit_fb.resolved_arch, "amd64")
	pulled_image_destroy(&hit_fb)

	// 5. Explicit --platform linux/arm64 MUST reject amd64-only index.
	explicit_arm_opts := base_opts
	explicit_arm_opts.target_os = "linux"
	explicit_arm_opts.target_arch = "arm64"
	explicit_arm_opts.platform_explicit = true
	_, rej_idx_err := pull_image(&store, "127.0.0.1:5000/demo/amd64idx:1.0", explicit_arm_opts)
	testing.expect_value(t, rej_idx_err, OCI_Error.No_Matching_Platform)

	// 6. Auto-fallback on amd64-only single-architecture manifest when --platform is omitted.
	fb_single, fb_single_err := pull_image(&store, "127.0.0.1:5000/demo/amd64single:1.0", base_opts)
	testing.expect_value(t, fb_single_err, OCI_Error.None)
	defer pulled_image_destroy(&fb_single)
	testing.expect_value(t, fb_single.fell_back_to_amd64, true)
	testing.expect_value(t, fb_single.resolved_os, "linux")
	testing.expect_value(t, fb_single.resolved_arch, "amd64")

	// 7. Explicit --platform linux/arm64 rejects amd64 single-arch manifest;
	//    explicit --platform linux/amd64 rejects arm64 single-arch manifest.
	_, rej_single_arm := pull_image(&store, "127.0.0.1:5000/demo/amd64single:1.0", explicit_arm_opts)
	testing.expect_value(t, rej_single_arm, OCI_Error.No_Matching_Platform)
	_, rej_single_amd := pull_image(&store, "127.0.0.1:5000/demo/arm64single:1.0", amd_opts)
	testing.expect_value(t, rej_single_amd, OCI_Error.No_Matching_Platform)

	// 8. Unsupported single-arch manifests (s390x, windows/amd64) are rejected even without --platform.
	_, rej_s390x := pull_image(&store, "127.0.0.1:5000/demo/s390x:1.0", base_opts)
	testing.expect_value(t, rej_s390x, OCI_Error.No_Matching_Platform)
	_, rej_win := pull_image(&store, "127.0.0.1:5000/demo/win:1.0", base_opts)
	testing.expect_value(t, rej_win, OCI_Error.No_Matching_Platform)
}
