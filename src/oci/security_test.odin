package oci

import "../ext2"
import "core:compress/deflate"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// =============================================================================
// OCI H-2 & I-1: URL Origin, Redirect Validation, Header Injection & TLS Policy
// =============================================================================

@(test)
test_security_h2_url_origin_redirect_and_header_validation :: proc(t: ^testing.T) {
	// 1. parse_url_origin rejects non-HTTP(S) schemes, userinfo, control chars, bad ports/hosts.
	bad_urls := []string{
		"",
		"file:///etc/passwd",
		"ftp://example.com/blob",
		"gopher://127.0.0.1:80/_GET",
		"dict://127.0.0.1:11211/stat",
		"https://user:pass@ghcr.io/v2/",
		"http://admin@127.0.0.1:5000/v2/",
		"https://evil.com\\@ghcr.io/v2/",
		"https://ghcr.io/v2/\r\nX-Inject: 1",
		"https://ghcr.io/v2/ space",
		"https://ghcr.io:0/v2/",
		"https://ghcr.io:70000/v2/",
		"https://ghcr.io:abc/v2/",
		"https://.bad.host/v2/",
		"https://bad..host/v2/",
		"https://[::1]garbage/v2/",
	}
	for u in bad_urls {
		orig, ok := parse_url_origin(u)
		if ok do url_origin_destroy(&orig)
		testing.expectf(t, !ok, "parse_url_origin must reject %q", u)
	}

	// Valid URLs accepted.
	{
		orig, ok := parse_url_origin("HTTPS://GHCR.IO:443/v2/org/app/manifests/latest")
		testing.expect(t, ok, "valid uppercase HTTPS URL accepted")
		if ok {
			testing.expect_value(t, orig.scheme, "https")
			testing.expect_value(t, orig.host, "ghcr.io")
			testing.expect_value(t, orig.port, u16(443))
			url_origin_destroy(&orig)
		}
	}
	{
		orig, ok := parse_url_origin("http://[::1]:5000/v2/")
		testing.expect(t, ok, "valid IPv6 HTTP URL accepted")
		if ok {
			testing.expect_value(t, orig.scheme, "http")
			testing.expect_value(t, orig.host, "[::1]")
			testing.expect_value(t, orig.port, u16(5000))
			url_origin_destroy(&orig)
		}
	}

	// 2. resolve_redirect_url rejects non-HTTP schemes, userinfo, and CRLF.
	bad_locs := []string{
		"",
		"file:///etc/passwd",
		"file:/etc/passwd",
		"javascript:alert(1)",
		"ftp://example.com/x",
		"https://user:pass@evil.com/x",
		"//user:pass@evil.com/x",
		"/ok\r\nX-Injected: yes",
		"/ok\nX-Injected: yes",
	}
	for loc in bad_locs {
		r, rok := resolve_redirect_url("https://registry.example.com/v2/", loc)
		if rok do delete(r)
		testing.expectf(t, !rok, "resolve_redirect_url must reject %q", loc)
	}

	// 3. Header injection rejection in build_curl_slist & curl_http_request.
	bad_headers := []HTTP_Header{
		{name = "", value = "v"},
		{name = "X-Bad\r\nName", value = "v"},
		{name = "X-Bad:Name", value = "v"},
		{name = "X-Bad Name", value = "v"},
		{name = "X-Good", value = "val\r\nInjected: 1"},
		{name = "X-Good", value = "val\nInjected: 1"},
		{name = "X-Good", value = "val\x00nul"},
	}
	for bh in bad_headers {
		hdrs := [1]HTTP_Header{bh}
		slist, ok := build_curl_slist(hdrs[:], false, false, context.allocator)
		if slist != nil do curl_slist_free_all(slist)
		testing.expectf(t, !ok, "build_curl_slist must reject bad header %q: %q", bh.name, bh.value)
	}

	// curl_http_request rejects http:// when insecure_http == false, non-HTTP schemes, and bad headers.
	{
		resp, err := curl_http_request(nil, HTTP_Request{
			method        = "GET",
			url           = "http://127.0.0.1:9/v2/",
			insecure_http = false,
		})
		http_response_destroy(&resp)
		testing.expect_value(t, err, HTTP_Error.Invalid_URL)
	}
	{
		resp, err := curl_http_request(nil, HTTP_Request{
			method        = "GET",
			url           = "file:///etc/passwd",
			insecure_http = true,
		})
		http_response_destroy(&resp)
		testing.expect_value(t, err, HTTP_Error.Invalid_URL)
	}
	{
		bad_hdr := [1]HTTP_Header{{name = "X-Test", value = "ok\r\nX-Evil: 1"}}
		resp, err := curl_http_request(nil, HTTP_Request{
			method        = "GET",
			url           = "https://127.0.0.1:9/v2/",
			headers       = bad_hdr[:],
			insecure_http = false,
		})
		http_response_destroy(&resp)
		testing.expect_value(t, err, HTTP_Error.Invalid_Header)
	}
}

@(private = "file")
Sec_Redirect_Server :: struct {
	sock:          posix.FD,
	port:          int,
	target_port:   int,
	stop:          bool,
	mu:            sync.Mutex,
	last_method:   [16]u8,
	last_method_n: int,
	last_has_auth: bool,
	last_has_cook: bool,
	last_body_len: int,
	hit_count:     int,
}

@(private = "file")
sec_redirect_server_proc :: proc(th: ^thread.Thread) {
	st := (^Sec_Redirect_Server)(th.data)
	buf: [8192]u8
	for !sync.atomic_load(&st.stop) {
		cfd := posix.accept(st.sock, nil, nil)
		if cfd < 0 do break
		defer posix.close(cfd)

		total := 0
		for total < len(buf) {
			rem_cap := len(buf) - total
			n := posix.read(cfd, &buf[total], uint(rem_cap))
			if n <= 0 do break
			total += int(n)
			s := string(buf[:total])
			if hdr_end := strings.index(s, "\r\n\r\n"); hdr_end >= 0 {
				cl := 0
				for line in strings.split_iterator(&s, "\r\n") {
					if len(line) == 0 do break
					if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "content-length:") {
						val := strings.trim_space(line[len("content-length:"):])
						for j := 0; j < len(val); j += 1 {
							if val[j] >= '0' && val[j] <= '9' {
								cl = cl * 10 + int(val[j] - '0')
							}
						}
					}
				}
				if total >= hdr_end + 4 + cl {
					break
				}
			}
		}
		if total == 0 do continue
		req := string(buf[:total])
		hdr_end := strings.index(req, "\r\n\r\n")
		hdr_part := req[:hdr_end] if hdr_end >= 0 else req
		body_part := req[hdr_end + 4:] if hdr_end >= 0 else ""

		first_line_end := strings.index(hdr_part, "\r\n")
		req_line := hdr_part[:first_line_end] if first_line_end >= 0 else hdr_part
		sp1 := strings.index_byte(req_line, ' ')
		method := req_line[:sp1] if sp1 > 0 else ""
		rest := req_line[sp1 + 1:] if sp1 > 0 else ""
		sp2 := strings.index_byte(rest, ' ')
		path := rest[:sp2] if sp2 > 0 else rest

		lower_hdrs := strings.to_lower(hdr_part, context.temp_allocator)
		has_auth := strings.contains(lower_hdrs, "\r\nauthorization:") || strings.contains(lower_hdrs, "\r\nproxy-authorization:")
		has_cook := strings.contains(lower_hdrs, "\r\ncookie:")

		resp: string
		if path == "/r303" {
			resp = fmt.tprintf("HTTP/1.1 303 See Other\r\nLocation: http://127.0.0.1:%d/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", st.target_port)
		} else if path == "/r302" {
			resp = fmt.tprintf("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:%d/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", st.target_port)
		} else if path == "/r301" {
			resp = fmt.tprintf("HTTP/1.1 301 Moved Permanently\r\nLocation: http://127.0.0.1:%d/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", st.target_port)
		} else if path == "/r307" {
			resp = fmt.tprintf("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:%d/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", st.target_port)
		} else {
			sync.mutex_lock(&st.mu)
			n := min(len(method), len(st.last_method))
			copy(st.last_method[:n], transmute([]u8)method[:n])
			st.last_method_n = n
			st.last_has_auth = has_auth
			st.last_has_cook = has_cook
			st.last_body_len = len(body_part)
			st.hit_count += 1
			sync.mutex_unlock(&st.mu)
			resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
		}
		raw_r := transmute([]u8)resp
		_ = posix.write(cfd, raw_data(raw_r), uint(len(raw_r)))
		free_all(context.temp_allocator)
	}
}

@(test)
test_security_h2_redirect_method_body_clear_and_cross_origin_protection :: proc(t: ^testing.T) {
	sock_a, port_a, ok_a := listen_loopback_tcp()
	testing.expect(t, ok_a, "listen server A")
	sock_b, port_b, ok_b := listen_loopback_tcp()
	testing.expect(t, ok_b, "listen server B")
	if !ok_a || !ok_b do return

	srv_a := Sec_Redirect_Server{sock = sock_a, port = port_a, target_port = port_b}
	srv_b := Sec_Redirect_Server{sock = sock_b, port = port_b, target_port = port_b}

	th_a := thread.create(sec_redirect_server_proc)
	th_a.data = &srv_a
	thread.start(th_a)
	th_b := thread.create(sec_redirect_server_proc)
	th_b.data = &srv_b
	thread.start(th_b)
	defer {
		sync.atomic_store(&srv_a.stop, true)
		sync.atomic_store(&srv_b.stop, true)
		posix.close(sock_a)
		posix.close(sock_b)
		thread.join(th_a); thread.destroy(th_a)
		thread.join(th_b); thread.destroy(th_b)
	}

	hdrs := [2]HTTP_Header{
		{name = "Authorization", value = "Bearer super-secret-token"},
		{name = "Cookie", value = "session=secret"},
	}
	payload := transmute([]u8)string("secret-post-body")

	// 1. POST + 303/302/301 cross-origin -> converts to GET, clears body, strips Authorization & Cookie.
	for redir_path in ([]string{"/r303", "/r302", "/r301"}) {
		url := fmt.aprintf("http://127.0.0.1:%d%s", port_a, redir_path)
		defer delete(url)
		resp, err := curl_http_request(nil, HTTP_Request{
			method        = "POST",
			url           = url,
			headers       = hdrs[:],
			body          = payload,
			insecure_http = true,
		})
		defer http_response_destroy(&resp)
		testing.expectf(t, err == .None && resp.status_code == 200, "POST %s redirect succeeded, got err=%v code=%d", redir_path, err, resp.status_code)

		sync.mutex_lock(&srv_b.mu)
		got_method := string(srv_b.last_method[:srv_b.last_method_n])
		got_auth := srv_b.last_has_auth
		got_cook := srv_b.last_has_cook
		got_blen := srv_b.last_body_len
		sync.mutex_unlock(&srv_b.mu)

		testing.expectf(t, got_method == "GET", "POST %s must convert to GET, got %q", redir_path, got_method)
		testing.expectf(t, got_blen == 0, "POST %s must clear body, got %d bytes", redir_path, got_blen)
		testing.expectf(t, !got_auth, "POST %s cross-origin must strip Authorization", redir_path)
		testing.expectf(t, !got_cook, "POST %s cross-origin must strip Cookie", redir_path)
	}

	// 2. POST + 307 cross-origin with forbid_cross_origin_body (OAuth2 refresh_token POST) MUST be refused.
	{
		sync.mutex_lock(&srv_b.mu)
		hits_before := srv_b.hit_count
		sync.mutex_unlock(&srv_b.mu)

		url := fmt.aprintf("http://127.0.0.1:%d/r307", port_a)
		defer delete(url)
		resp, err := curl_http_request(nil, HTTP_Request{
			method                   = "POST",
			url                      = url,
			headers                  = hdrs[:],
			body                     = payload,
			insecure_http            = true,
			forbid_cross_origin_body = true,
		})
		defer http_response_destroy(&resp)
		testing.expect_value(t, err, HTTP_Error.Invalid_URL)

		sync.mutex_lock(&srv_b.mu)
		hits_after := srv_b.hit_count
		sync.mutex_unlock(&srv_b.mu)
		testing.expect_value(t, hits_after, hits_before)
	}

	// 3. fetch_bearer_token refuses https -> http downgrade on WWW-Authenticate realm.
	{
		called := false
		mock_req :: proc(ud: rawptr, req: HTTP_Request, allocator := context.allocator) -> (HTTP_Response, HTTP_Error) {
			(^bool)(ud)^ = true
			return {}, .Connection_Failed
		}
		client := HTTP_Client{user_data = &called, request = mock_req}
		tok, terr := fetch_bearer_token(
			client,
			Bearer_Challenge{realm = "http://auth.evil.example/token", service = "reg", scope = "repo:a:pull"},
			"Basic dXNlcjpwYXNz",
			5,
			context.allocator,
			nil,
			"",
			"",
			false, // insecure_http = false -> HTTPS registry
		)
		delete(tok)
		testing.expect_value(t, terr, OCI_Error.Auth_Challenge_Malformed)
		testing.expect(t, !called, "downgraded HTTP realm must be rejected BEFORE any HTTP request")
	}

	// 4. push_single_blob refuses https -> http downgrade on upload Location header.
	{
		tmp_blob := fmt.aprintf("/tmp/dokar_push_downgrade_%d.bin", os.get_pid())
		defer { _ = os.remove(tmp_blob); delete(tmp_blob) }
		_ = os.write_entire_file(tmp_blob, transmute([]u8)string("blob-bytes"))

		mock_push_req :: proc(ud: rawptr, req: HTTP_Request, allocator := context.allocator) -> (resp: HTTP_Response, err: HTTP_Error) {
			resp.headers = make([dynamic]HTTP_Header, 0, 2, allocator)
			resp.body = make([dynamic]u8, 0, 0, allocator)
			resp.final_url = strings.clone(req.url, allocator)
			if req.method == "HEAD" {
				resp.status_code = 404
				return resp, .None
			}
			if req.method == "POST" {
				resp.status_code = 202
				append(&resp.headers, HTTP_Header{
					name  = strings.clone("Location", allocator),
					value = strings.clone("http://evil-downgrade.example/v2/org/app/blobs/uploads/uuid-1", allocator),
				})
				return resp, .None
			}
			(^bool)(ud)^ = true
			resp.status_code = 500
			return resp, .None
		}
		leaked_upload := false
		client := HTTP_Client{user_data = &leaked_upload, request = mock_push_req}
		ref, _ := parse_image_ref("ghcr.io/org/app:v1")
		defer destroy_image_ref(&ref)
		auth := Shared_Auth_State{token_allocator = context.allocator}
		defer shared_auth_destroy(&auth)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)

		uploaded, perr := push_single_blob(
			client,
			"https",
			ref,
			"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
			tmp_blob,
			10,
			.Layer,
			0,
			1,
			&auth,
			"",
			10,
			false,
			nil,
			nil,
			a,
		)
		testing.expect(t, !uploaded && perr == .HTTP_Failed, "push_single_blob must refuse https -> http upload Location downgrade")
		testing.expect(t, !leaked_upload, "must never issue PATCH/PUT to downgraded http:// upload URL")
	}
}

// =============================================================================
// OCI H-3: In-Memory Response Cap & Streamed Blob Size Cap
// =============================================================================

@(private = "file")
Sec_Payload_Server :: struct {
	sock:    posix.FD,
	stop:    bool,
	payload: []u8,
}

@(private = "file")
sec_payload_server_proc :: proc(th: ^thread.Thread) {
	st := (^Sec_Payload_Server)(th.data)
	buf: [2048]u8
	for !sync.atomic_load(&st.stop) {
		cfd := posix.accept(st.sock, nil, nil)
		if cfd < 0 do break
		defer posix.close(cfd)
		_, ok := read_http_request(cfd, buf[:])
		if !ok do continue
		hdr := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n", len(st.payload))
		hraw := transmute([]u8)hdr
		_ = posix.write(cfd, raw_data(hraw), uint(len(hraw)))
		written := 0
		for written < len(st.payload) {
			rem := len(st.payload) - written
			nw := posix.write(cfd, raw_data(st.payload[written:]), uint(rem))
			if nw <= 0 do break
			written += int(nw)
		}
		free_all(context.temp_allocator)
	}
}

@(test)
test_security_h3_http_response_and_blob_size_caps :: proc(t: ^testing.T) {
	sock, port, ok := listen_loopback_tcp()
	testing.expect(t, ok, "listen payload server")
	if !ok do return

	payload := make([]u8, 4096)
	defer delete(payload)
	for i := 0; i < len(payload); i += 1 {
		payload[i] = u8('A' + (i % 26))
	}

	srv := Sec_Payload_Server{sock = sock, payload = payload}
	th := thread.create(sec_payload_server_proc)
	th.data = &srv
	thread.start(th)
	defer {
		sync.atomic_store(&srv.stop, true)
		posix.close(sock)
		thread.join(th)
		thread.destroy(th)
	}

	url := fmt.aprintf("http://127.0.0.1:%d/big", port)
	defer delete(url)

	// 1. In-memory curl_http_request enforces max_response_bytes.
	{
		resp, err := curl_http_request(nil, HTTP_Request{
			method             = "GET",
			url                = url,
			max_response_bytes = 512,
			insecure_http      = true,
		})
		http_response_destroy(&resp)
		testing.expect_value(t, err, HTTP_Error.Response_Too_Large)
	}
	{
		resp, err := curl_http_request(nil, HTTP_Request{
			method             = "GET",
			url                = url,
			max_response_bytes = 8192,
			insecure_http      = true,
		})
		defer http_response_destroy(&resp)
		testing.expect_value(t, err, HTTP_Error.None)
		testing.expect_value(t, len(resp.body), 4096)
	}

	// 2. Streamed curl_http_download_to_file enforces expected_size AND hard ceiling.
	dest_path := fmt.aprintf("/tmp/dokar_h3_dl_%d_%x.part", os.get_pid(), u64(time.now()._nsec))
	defer { _ = os.remove(dest_path); delete(dest_path) }

	{
		dl, err := curl_http_download_to_file(nil, HTTP_Request{
			method        = "GET",
			url           = url,
			expected_size = 512,
			insecure_http = true,
		}, dest_path)
		http_download_result_destroy(&dl)
		testing.expect_value(t, err, HTTP_Error.Response_Too_Large)
		testing.expect(t, !os.is_file(dest_path), "oversized partial file must be removed")
	}
	{
		dl, err := curl_http_download_to_file(nil, HTTP_Request{
			method             = "GET",
			url                = url,
			expected_size      = 0,
			max_response_bytes = 1024,
			insecure_http      = true,
		}, dest_path)
		http_download_result_destroy(&dl)
		testing.expect_value(t, err, HTTP_Error.Response_Too_Large)
		testing.expect(t, !os.is_file(dest_path), "partial file exceeding hard ceiling must be removed")
	}
	{
		dl, err := curl_http_download_to_file(nil, HTTP_Request{
			method             = "GET",
			url                = url,
			expected_size      = 4096,
			max_response_bytes = 4096,
			insecure_http      = true,
		}, dest_path)
		defer http_download_result_destroy(&dl)
		testing.expect_value(t, err, HTTP_Error.None)
		testing.expect_value(t, dl.bytes_written, u64(4096))
	}
}

// =============================================================================
// OCI M-3: Atomic config.json Write (O_EXCL|O_NOFOLLOW + fchmod 0600) & flock
// =============================================================================

@(private = "file")
Config_Writer_Job :: struct {
	cfg_path: string,
	idx:      int,
	err:      OCI_Error,
}

@(private = "file")
config_writer_thread :: proc(th: ^thread.Thread) {
	job := (^Config_Writer_Job)(th.data)
	reg := fmt.aprintf("reg-%d.example.io", job.idx)
	user := fmt.aprintf("user-%d", job.idx)
	pass := fmt.aprintf("pass-%d", job.idx)
	defer { delete(reg); delete(user); delete(pass) }
	job.err = save_docker_config_credentials(reg, user, pass, Auth_Options{config_path = job.cfg_path})
}

@(test)
test_security_m3_atomic_config_write_flock_and_0600 :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar_m3_cfg_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer { _ = os.remove_all(tmp_dir); delete(tmp_dir) }
	cfg_path := fmt.aprintf("%s/config.json", tmp_dir)
	defer delete(cfg_path)

	// 1. Concurrent read-modify-write across 6 threads must serialize under flock without lost updates.
	N :: 6
	jobs: [N]Config_Writer_Job
	threads: [N]^thread.Thread
	for i in 0 ..< N {
		jobs[i] = Config_Writer_Job{cfg_path = cfg_path, idx = i}
		threads[i] = thread.create(config_writer_thread)
		threads[i].data = &jobs[i]
		thread.start(threads[i])
	}
	for i in 0 ..< N {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect_value(t, jobs[i].err, OCI_Error.None)
	}

	// Verify 0600 permissions on config.json and every thread's entry survived.
	ccfg := strings.clone_to_cstring(cfg_path)
	defer delete(ccfg)
	st: posix.stat_t
	testing.expect(t, posix.stat(ccfg, &st) == .OK, "stat config.json")
	perms := st.st_mode & (posix.S_IRWXU | posix.S_IRWXG | posix.S_IRWXO)
	testing.expect_value(t, perms, posix.mode_t{.IRUSR, .IWUSR})

	for i in 0 ..< N {
		reg := fmt.aprintf("reg-%d.example.io", i)
		want_u := fmt.aprintf("user-%d", i)
		want_p := fmt.aprintf("pass-%d", i)
		defer { delete(reg); delete(want_u); delete(want_p) }

		creds, found := resolve_registry_credentials(reg, Auth_Options{config_path = cfg_path})
		defer registry_credentials_destroy(&creds)
		testing.expectf(t, found, "registry %s lost in concurrent config.json update", reg)
		testing.expect_value(t, creds.username, want_u)
		testing.expect_value(t, creds.password, want_p)
	}
}

// =============================================================================
// OCI M-4: Credential Helper Hardening & Unified Registry Host Normalization
// =============================================================================

@(test)
test_security_m4_credential_helper_hardening_and_registry_normalization :: proc(t: ^testing.T) {
	// 1. Strict helper_name validation ([A-Za-z0-9._-]+, not "." or "..").
	bad_names := []string{"", ".", "..", "../evil", "a/b", "a\\b", "foo;id", "foo bar", "$(id)", "a\nb"}
	for bn in bad_names {
		testing.expectf(t, !is_valid_credential_helper_name(bn), "must reject helper name %q", bn)
	}
	good_names := []string{"osxkeychain", "ecr-login", "gcr_v1.2", "desktop"}
	for gn in good_names {
		testing.expectf(t, is_valid_credential_helper_name(gn), "must accept helper name %q", gn)
	}

	// 2. PATH hardening: skip relative entries, reject world-writable dir/binary and symlinks.
	tmp_dir := fmt.aprintf("/tmp/dokar_m4_helper_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer { _ = os.remove_all(tmp_dir); delete(tmp_dir) }
	safe_dir := fmt.aprintf("%s/safe", tmp_dir)
	ww_dir := fmt.aprintf("%s/worldwritable", tmp_dir)
	defer { delete(safe_dir); delete(ww_dir) }
	testing.expect(t, os.make_directory_all(safe_dir) == nil, "mkdir safe_dir")
	testing.expect(t, os.make_directory_all(ww_dir) == nil, "mkdir ww_dir")
	_ = os.chmod(safe_dir, {.Read_User, .Write_User, .Execute_User})
	_ = os.chmod(ww_dir, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Write_Group, .Execute_Group, .Read_Other, .Write_Other, .Execute_Other})

	// Helper inside world-writable dir must be skipped.
	ww_bin := fmt.aprintf("%s/docker-credential-wwdir", ww_dir)
	defer delete(ww_bin)
	_ = os.write_entire_file(ww_bin, transmute([]u8)string("#!/bin/sh\necho ok\n"))
	_ = os.chmod(ww_bin, {.Read_User, .Write_User, .Execute_User})
	{
		p, found := find_credential_helper_binary("wwdir", ww_dir, context.allocator)
		delete(p)
		testing.expect(t, !found, "must reject helper inside world-writable directory")
	}

	// World-writable helper binary inside safe dir must be rejected.
	ww_file := fmt.aprintf("%s/docker-credential-wwfile", safe_dir)
	defer delete(ww_file)
	_ = os.write_entire_file(ww_file, transmute([]u8)string("#!/bin/sh\necho ok\n"))
	_ = os.chmod(ww_file, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Write_Group, .Execute_Group, .Read_Other, .Write_Other, .Execute_Other})
	{
		p, found := find_credential_helper_binary("wwfile", safe_dir, context.allocator)
		delete(p)
		testing.expect(t, !found, "must reject world-writable helper binary")
	}

	// Symlink helper binary inside safe dir must be rejected.
	real_bin := fmt.aprintf("%s/docker-credential-good", safe_dir)
	sym_bin := fmt.aprintf("%s/docker-credential-symlinked", safe_dir)
	defer { delete(real_bin); delete(sym_bin) }
	_ = os.write_entire_file(real_bin, transmute([]u8)string("#!/bin/sh\necho ok\n"))
	_ = os.chmod(real_bin, {.Read_User, .Write_User, .Execute_User})
	creal := strings.clone_to_cstring(real_bin)
	csym := strings.clone_to_cstring(sym_bin)
	defer { delete(creal); delete(csym) }
	testing.expect(t, posix.symlink(creal, csym) == .OK, "create symlink helper")
	{
		p, found := find_credential_helper_binary("symlinked", safe_dir, context.allocator)
		delete(p)
		testing.expect(t, !found, "must reject symlinked helper binary")
	}

	// Relative PATH entry skipped; regular 0700 binary in absolute safe dir accepted.
	{
		p, found := find_credential_helper_binary("good", ".:relative/dir", context.allocator)
		delete(p)
		testing.expect(t, !found, "must skip non-absolute PATH entries")
	}
	{
		path_with_rel := fmt.aprintf(".:%s:%s", ww_dir, safe_dir)
		defer delete(path_with_rel)
		p, found := find_credential_helper_binary("good", path_with_rel, context.allocator)
		defer delete(p)
		testing.expect(t, found && p == real_bin, "safe regular 0700 helper in absolute dir accepted")
	}

	// 3. Stdout cap (64 KiB) and execution timeout without hanging.
	big_bin := fmt.aprintf("%s/docker-credential-bigout", safe_dir)
	hang_bin := fmt.aprintf("%s/docker-credential-hang", safe_dir)
	defer { delete(big_bin); delete(hang_bin) }
	_ = os.write_entire_file(big_bin, transmute([]u8)string("#!/bin/sh\ndd if=/dev/zero bs=1024 count=128 2>/dev/null\n"))
	_ = os.chmod(big_bin, {.Read_User, .Write_User, .Execute_User})
	_ = os.write_entire_file(hang_bin, transmute([]u8)string("#!/bin/sh\nexec sleep 10\n"))
	_ = os.chmod(hang_bin, {.Read_User, .Write_User, .Execute_User})

	{
		out, _, ok := default_credential_helper_exec_with_timeout(safe_dir, "bigout", .Get, "ghcr.io", 5000, context.allocator)
		delete(out)
		testing.expect(t, !ok, "helper exceeding 64 KiB stdout cap must fail cleanly")
	}
	{
		t0 := time.tick_now()
		out, _, ok := default_credential_helper_exec_with_timeout(safe_dir, "hang", .Get, "ghcr.io", 200, context.allocator)
		elapsed := time.tick_since(t0)
		delete(out)
		testing.expect(t, !ok, "hanging helper must time out and be killed")
		testing.expect(t, elapsed < 3 * time.Second, "helper timeout must abort promptly without hanging")
	}

	// 4. Unified registry host normalization across auth.odin and ref.odin.
	{
		n1 := normalize_auth_registry("HTTPS://GHCR.IO:443/v2/")
		defer delete(n1)
		testing.expect_value(t, n1, "ghcr.io")

		n2 := normalize_auth_registry("HTTP://LOCAL.REG:80/v2/")
		defer delete(n2)
		testing.expect_value(t, n2, "local.reg")

		n3 := normalize_auth_registry("HTTPS://INDEX.DOCKER.IO:443/v1/")
		defer delete(n3)
		testing.expect_value(t, n3, DEFAULT_REGISTRY)

		n4 := normalize_auth_registry("https://user:pass@ghcr.io/v2/")
		defer delete(n4)
		testing.expect_value(t, n4, "")

		n5 := normalize_auth_registry("ftp://ghcr.io")
		defer delete(n5)
		testing.expect_value(t, n5, "")

		testing.expect(t, !registry_key_matches("https://user:pass@ghcr.io", "ghcr.io"), "userinfo entry must not match")
		testing.expect(t, !registry_key_matches("https://user:pass@a", "https://user:pass@b"), "two invalid keys must not match")
		testing.expect(t, registry_key_matches("HTTPS://GHCR.IO:443/v2/", "ghcr.io"), "case-insensitive scheme + :443 match")

		s, h, k, sok := parse_login_server("https://user:pass@ghcr.io")
		defer { delete(s); delete(h); delete(k) }
		testing.expect(t, !sok, "parse_login_server rejects userinfo")

		s2, h2, k2, sok2 := parse_login_server("HTTPS://GHCR.IO:443/v2/")
		defer { delete(s2); delete(h2); delete(k2) }
		testing.expect(t, sok2, "parse_login_server accepts uppercase HTTPS with :443")
		testing.expect_value(t, s2, "https")
		testing.expect_value(t, h2, "ghcr.io")
		testing.expect_value(t, k2, "ghcr.io")

		r1, rerr1 := parse_image_ref("GHCR.IO:443/org/app:v1")
		defer destroy_image_ref(&r1)
		testing.expect_value(t, rerr1, Ref_Error.None)
		testing.expect_value(t, r1.registry, "ghcr.io")
		testing.expect_value(t, r1.canonical, "ghcr.io/org/app:v1")

		r2, rerr2 := parse_image_ref("registry.hub.docker.com:443/alpine:3.21")
		defer destroy_image_ref(&r2)
		testing.expect_value(t, rerr2, Ref_Error.None)
		testing.expect_value(t, r2.registry, DEFAULT_REGISTRY)
		testing.expect_value(t, r2.repository, "library/alpine")
	}
}

// =============================================================================
// OCI M-5: GC Leases, Build-Cache Refs, stream-*.tmp Sweep, Cache Verify & diff_ids
// =============================================================================

@(test)
test_security_m5_gc_leases_build_cache_stream_tmp_cache_verify_and_diff_ids :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_m5_store_%d_%x", os.get_pid(), u64(time.now()._nsec))
	defer { _ = os.remove_all(base_dir); delete(base_dir) }
	oci_dir := fmt.aprintf("%s/oci", base_dir)
	bc_dir := fmt.aprintf("%s/build-cache", base_dir)
	defer { delete(oci_dir); delete(bc_dir) }

	store, serr := store_open(oci_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)

	// 1. Mtime grace window protects fresh unreferenced orphan blobs from immediate GC.
	orphan_dig, _, oerr := store_put_blob(&store, transmute([]u8)string("fresh-orphan-blob"))
	defer delete(orphan_dig)
	testing.expect_value(t, oerr, OCI_Error.None)
	orphan_path, _ := store_blob_path(&store, orphan_dig)
	defer delete(orphan_path)

	sw_grace := sweep_unreferenced_artifacts(&store)
	testing.expect_value(t, sw_grace.blobs_removed, 0)
	testing.expect(t, os.is_file(orphan_path), "fresh orphan blob must be protected by mtime grace window")

	// 2. Active GC lease protects blobs even with 0 grace window.
	store.gc_orphan_grace_seconds = -1 // simulate aged blobs
	lease, lok := store_acquire_gc_lease(&store)
	testing.expect(t, lok, "acquire GC lease")
	sw_leased := sweep_unreferenced_artifacts(&store)
	testing.expect_value(t, sw_leased.blobs_removed, 0)
	testing.expect(t, os.is_file(orphan_path), "active GC lease must prevent blob deletion")
	store_release_gc_lease(&lease)

	// 3. Build-cache JSON references protect blobs even with 0 grace window and no lease.
	bc_dig, _, bc_err := store_put_blob(&store, transmute([]u8)string("build-cache-layer-blob"))
	defer delete(bc_dig)
	testing.expect_value(t, bc_err, OCI_Error.None)
	bc_path, _ := store_blob_path(&store, bc_dig)
	defer delete(bc_path)

	testing.expect(t, os.make_directory_all(bc_dir) == nil, "mkdir build-cache")
	bc_entry_path := fmt.aprintf("%s/step1.json", bc_dir)
	defer delete(bc_entry_path)
	bc_json := fmt.aprintf(`{{"has_layer":true,"layer_digest":"%s","diff_id":"%s","layer_size":22}}`, bc_dig, bc_dig)
	defer delete(bc_json)
	testing.expect(t, os.write_entire_file(bc_entry_path, transmute([]u8)bc_json) == nil, "write build-cache entry")

	sw_after := sweep_unreferenced_artifacts(&store)
	testing.expect_value(t, sw_after.blobs_removed, 1)
	testing.expect(t, !os.is_file(orphan_path), "unreferenced non-leased aged orphan blob swept")
	testing.expect(t, os.is_file(bc_path), "build-cache referenced blob MUST be preserved by GC")

	// 4. sweep_dead_tmp_dir sweeps dead-PID stream-*.tmp files while preserving live-PID ones.
	live_stream := fmt.aprintf("%s/stream-91001-1-abc123.tmp", store.tmp_dir)
	dead_stream := fmt.aprintf("%s/stream-91002-2-def456.tmp", store.tmp_dir)
	defer { delete(live_stream); delete(dead_stream) }
	_ = os.write_entire_file(live_stream, transmute([]u8)string("live-stream"))
	_ = os.write_entire_file(dead_stream, transmute([]u8)string("dead-stream"))
	alive_91001 :: proc(pid: i32) -> bool { return pid == 91001 }
	rm_tmp, _ := sweep_dead_tmp_files(&store, alive_91001)
	testing.expect_value(t, rm_tmp, 1)
	testing.expect(t, os.is_file(live_stream), "live-PID stream-*.tmp preserved")
	testing.expect(t, !os.is_file(dead_stream), "dead-PID stream-*.tmp swept")

	// 5. check_cached_blob verifies SHA-256 on zero/unknown expected_size (rejects 0-byte or corrupt files).
	real_data := transmute([]u8)string("genuine-blob-payload")
	real_dig := compute_sha256_digest(real_data, context.allocator)
	defer delete(real_dig)
	real_bpath, _ := store_blob_path(&store, real_dig)
	defer delete(real_bpath)

	// 0-byte truncated file at real_bpath must NOT be a cache hit when expected_size == 0.
	_ = os.write_entire_file(real_bpath, []u8{})
	{
		p, pok, cached, _ := check_cached_blob(&store, real_dig, 0, context.allocator)
		delete(p)
		testing.expect(t, pok && !cached, "0-byte truncated file must NOT pass check_cached_blob when expected_size == 0")
	}
	// Corrupt non-empty file at real_bpath must NOT be a cache hit when expected_size == 0.
	_ = os.write_entire_file(real_bpath, transmute([]u8)string("corrupt-wrong-bytes!"))
	{
		p, pok, cached, _ := check_cached_blob(&store, real_dig, 0, context.allocator)
		delete(p)
		testing.expect(t, pok && !cached, "corrupt file must NOT pass check_cached_blob when expected_size == 0")
	}
	// Valid content matching digest passes when expected_size == 0.
	_ = os.write_entire_file(real_bpath, real_data)
	{
		p, pok, cached, sz := check_cached_blob(&store, real_dig, 0, context.allocator)
		delete(p)
		testing.expect(t, pok && cached && sz == u64(len(real_data)), "verified blob passes check_cached_blob when expected_size == 0")
	}

	// 6. ensure_image_rootfs verifies uncompressed tar SHA-256 against expected_diff_ids.
	tw: ext2.Tar_Writer
	ext2.tar_writer_init(&tw)
	ext2.tar_writer_add_file(&tw, "etc/test.txt", transmute([]u8)string("hello-diff-id\n"), 0o644, 0, 0, 1700000000)
	raw_tar := ext2.tar_writer_finish(&tw)
	defer delete(raw_tar)

	gz_layer := make([dynamic]u8)
	defer delete(gz_layer)
	testing.expect(t, deflate.compress_gzip(&gz_layer, raw_tar) == nil, "gzip compress test tar")

	layer_dig, _, lperr := store_put_blob(&store, gz_layer[:])
	defer delete(layer_dig)
	testing.expect_value(t, lperr, OCI_Error.None)

	good_diff_id := compute_sha256_digest(raw_tar, context.allocator)
	defer delete(good_diff_id)
	man_dig := "sha256:abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"

	// Wrong diff_id (compressed blob digest instead of uncompressed tar digest) MUST fail with .Digest_Mismatch!
	{
		rres, rerr := ensure_image_rootfs(
			&store,
			man_dig,
			[]string{layer_dig},
			ext2.OCI_Build_Options{min_size_mib = 4},
			context.allocator,
			nil,
			nil,
			[]string{layer_dig}, // intentionally wrong (compressed digest, not uncompressed tar digest)
		)
		rootfs_result_destroy(&rres)
		testing.expect_value(t, rerr, OCI_Error.Digest_Mismatch)
	}
	// Correct uncompressed diff_id succeeds!
	{
		rres, rerr := ensure_image_rootfs(
			&store,
			man_dig,
			[]string{layer_dig},
			ext2.OCI_Build_Options{min_size_mib = 4},
			context.allocator,
			nil,
			nil,
			[]string{good_diff_id},
		)
		defer rootfs_result_destroy(&rres)
		testing.expect_value(t, rerr, OCI_Error.None)
		testing.expect(t, os.is_file(rres.path), "rootfs created after valid diff_id check")
	}
}

// =============================================================================
// OCI L-2 & I-1: Unsupported sha512: Digest Rejection & Credential Zeroing
// =============================================================================

@(test)
test_security_l2_i1_sha512_rejection_and_credential_zeroing :: proc(t: ^testing.T) {
	// 1. sha512:<128-hex> must be rejected consistently at parse time.
	sha512_dig := "sha512:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	testing.expect(t, !is_valid_digest(sha512_dig), "is_valid_digest must reject sha512:")
	_, _, sok := split_digest(sha512_dig)
	testing.expect(t, !sok, "split_digest must reject sha512:")

	ref_str := fmt.aprintf("alpine@%s", sha512_dig)
	defer delete(ref_str)
	ref, rerr := parse_image_ref(ref_str)
	defer destroy_image_ref(&ref)
	testing.expect_value(t, rerr, Ref_Error.Invalid_Digest)

	// 2. zero_string_bytes / zero_bytes explicitly wipes backing memory.
	buf := make([]u8, 16)
	defer delete(buf)
	copy(buf, transmute([]u8)string("super-secret-key"))
	zero_string_bytes(string(buf))
	for b in buf {
		testing.expect_value(t, b, u8(0))
	}

	// registry_credentials_destroy cleanly zeroes & frees without leaks.
	creds := registry_credentials_clone(Registry_Credentials{
		username       = "alice",
		password       = "hunter2-secret",
		identity_token = "tok-secret-999",
		server_url     = "ghcr.io",
	})
	registry_credentials_destroy(&creds)
	testing.expect_value(t, creds.password, "")
	testing.expect_value(t, creds.identity_token, "")
}
