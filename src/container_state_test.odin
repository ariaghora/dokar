package dokar

import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import "oci"
import "vmm"

// =============================================================================
// 1. CLI Parser Tests (--name on run, ps, stop, kill, inspect, version/info)
// =============================================================================

@(test)
test_parse_run_name_and_docker_lifecycle_cli_args :: proc(t: ^testing.T) {
	// --name <val> and --name=<val> on dokar run
	r1, rok1 := parse_run_args([]string{"--rm", "--name", "web_01.prod-a", "alpine", "sleep", "30"})
	defer destroy_run_cli_options(&r1)
	testing.expect(t, rok1, "parse --name web_01.prod-a")
	testing.expect_value(t, r1.name, "web_01.prod-a")
	testing.expect_value(t, r1.image_ref, "alpine")

	r2, rok2 := parse_run_args([]string{"--name=mybox", "alpine"})
	defer destroy_run_cli_options(&r2)
	testing.expect(t, rok2, "parse --name=mybox")
	testing.expect_value(t, r2.name, "mybox")

	// Invalid container names rejected with exit code 125
	for bad in ([?]string{"", "-bad", ".hidden", "_under", "bad/name", "bad name", "bad:name"}) {
		rb, rbok := parse_run_args([]string{"--name", bad, "alpine"})
		defer destroy_run_cli_options(&rb)
		testing.expectf(t, !rbok, "invalid --name %q must fail", bad)
		testing.expect_value(t, rb.err_exit_code, 125)
	}

	// ps args
	p1, pok1 := parse_ps_args([]string{"-a", "-q", "--no-trunc"})
	defer destroy_ps_cli_options(&p1)
	testing.expect(t, pok1 && p1.all && p1.quiet && p1.no_trunc, "parse ps -a -q --no-trunc")
	p2, pok2 := parse_ps_args([]string{"-aq"})
	defer destroy_ps_cli_options(&p2)
	testing.expect(t, pok2 && p2.all && p2.quiet, "parse ps -aq")
	p_bad, pok_bad := parse_ps_args([]string{"--bogus"})
	defer destroy_ps_cli_options(&p_bad)
	testing.expect(t, !pok_bad, "ps rejects unknown option")

	// stop args
	s1, sok1 := parse_stop_args([]string{"-t", "3", "c1", "c2"})
	defer destroy_stop_cli_options(&s1)
	testing.expect(t, sok1 && s1.timeout_seconds == 3 && len(s1.targets) == 2, "parse stop -t 3 c1 c2")
	s2, sok2 := parse_stop_args([]string{"--time=0", "web"})
	defer destroy_stop_cli_options(&s2)
	testing.expect(t, sok2 && s2.timeout_seconds == 0 && len(s2.targets) == 1, "parse stop --time=0 web")
	s_empty, sok_empty := parse_stop_args([]string{"-t", "5"})
	defer destroy_stop_cli_options(&s_empty)
	testing.expect(t, !sok_empty, "stop with no targets fails")

	// kill args + signal parser
	k1, kok1 := parse_kill_args([]string{"-s", "SIGTERM", "web"})
	defer destroy_kill_cli_options(&k1)
	testing.expect(t, kok1 && k1.sig == .SIGTERM && len(k1.targets) == 1, "parse kill -s SIGTERM web")
	k2, kok2 := parse_kill_args([]string{"--signal=9", "c1", "c2"})
	defer destroy_kill_cli_options(&k2)
	testing.expect(t, kok2 && k2.sig == .SIGKILL && len(k2.targets) == 2, "parse kill --signal=9")
	k3, kok3 := parse_kill_args([]string{"web"})
	defer destroy_kill_cli_options(&k3)
	testing.expect(t, kok3 && k3.sig == .SIGKILL, "kill defaults to SIGKILL")
	k_bad, kok_bad := parse_kill_args([]string{"-s", "SIGNOPE", "web"})
	defer destroy_kill_cli_options(&k_bad)
	testing.expect(t, !kok_bad, "kill rejects unknown signal")

	// inspect args
	i1, iok1 := parse_inspect_args([]string{"--type=image", "alpine:3.21"})
	defer destroy_inspect_cli_options(&i1)
	testing.expect(t, iok1 && i1.mode == .Image_Only && len(i1.targets) == 1, "parse inspect --type=image")

	// containers dir resolution
	cdir := resolve_containers_dir(Env_Paths{dokar_home = "/tmp/dokar-home/"})
	defer delete(cdir)
	testing.expect_value(t, cdir, "/tmp/dokar-home/run/containers")
}

// =============================================================================
// 2. Container State Round-Trip, Duplicate Name Rejection, Stale Pruning, Prefix Lookup
// =============================================================================

@(test)
test_container_state_roundtrip_duplicate_stale_pruning_and_prefix :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_cstate_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)

	self_pid := i32(posix.getpid())
	ports := []string{"127.0.0.1:8080->80/tcp"}

	// Register live container with explicit name (arm_signal=false in unit test).
	h1, err1, msg1 := register_container_state(
		cdir,
		"web-live",
		self_pid,
		"alpine:3.21",
		"httpd -f -p 80",
		256,
		ports,
		"user",
		false,
		true,
		false,
	)
	defer delete(msg1)
	defer unregister_container_state(&h1)
	testing.expectf(t, err1 == .None, "register web-live failed: %v (%s)", err1, msg1)
	testing.expect_value(t, len(h1.id), 12)
	testing.expect_value(t, h1.name, "web-live")
	testing.expect(t, os.is_file(h1.state_path), "state json exists on disk")

	// Round-trip load directly from JSON file.
	loaded, lok := load_container_record(h1.state_path)
	defer destroy_container_record(&loaded)
	testing.expect(t, lok, "load_container_record succeeds")
	testing.expect_value(t, loaded.id, h1.id)
	testing.expect_value(t, loaded.name, "web-live")
	testing.expect_value(t, loaded.pid, self_pid)
	testing.expect_value(t, loaded.image, "alpine:3.21")
	testing.expect_value(t, loaded.command, "httpd -f -p 80")
	testing.expect_value(t, loaded.mem_mib, u64(256))
	testing.expect_value(t, loaded.network_mode, "user")
	testing.expect_value(t, loaded.read_only, false)
	testing.expect_value(t, loaded.ephemeral, true)
	testing.expect_value(t, len(loaded.ports), 1)
	if len(loaded.ports) == 1 {
		testing.expect_value(t, loaded.ports[0], "127.0.0.1:8080->80/tcp")
	}

	// Duplicate live --name rejected.
	h_dup, err_dup, msg_dup := register_container_state(
		cdir,
		"web-live",
		self_pid,
		"alpine",
		"true",
		128,
		nil,
		"user",
		false,
		true,
		false,
	)
	defer delete(msg_dup)
	defer unregister_container_state(&h_dup)
	testing.expect_value(t, err_dup, Container_Register_Error.Duplicate_Name)

	// Write a stale record with a guaranteed dead PID (99999999) and verify pruning.
	stale_rec := Container_Record{
		id           = "deadbeef0001",
		name         = "stale-box",
		pid          = 99_999_999,
		image        = "alpine",
		command      = "sleep 99",
		created_unix = 1700000000,
		mem_mib      = 128,
		network_mode = "user",
		ephemeral    = true,
	}
	stale_path, sok := save_container_record(cdir, stale_rec)
	defer delete(stale_path)
	testing.expect(t, sok && os.is_file(stale_path), "saved stale record")

	// Listing live containers must prune stale-box and return only web-live.
	live := list_live_containers(cdir)
	defer destroy_container_records(live)
	testing.expect_value(t, len(live), 1)
	testing.expect(t, !os.is_file(stale_path), "stale dead-PID json must be pruned automatically")

	// Registering a new container with the previously-stale name now succeeds!
	h_reuse, err_reuse, msg_reuse := register_container_state(
		cdir,
		"stale-box",
		self_pid,
		"alpine",
		"sh",
		128,
		nil,
		"none",
		true,
		false,
		false,
	)
	defer delete(msg_reuse)
	defer unregister_container_state(&h_reuse)
	testing.expectf(t, err_reuse == .None, "reusing pruned stale name succeeds: %v", err_reuse)

	// Prefix resolution & ambiguity detection.
	recs := []Container_Record{
		{id = "abcdef111111", name = "alpha"},
		{id = "abcdef222222", name = "beta"},
		{id = "1234567890ab", name = "gamma"},
	}
	idx_name, st_name := resolve_container_target(recs, "beta")
	testing.expect(t, st_name == .Found && idx_name == 1, "exact name match")

	idx_exact, st_exact := resolve_container_target(recs, "abcdef111111")
	testing.expect(t, st_exact == .Found && idx_exact == 0, "exact id match")

	idx_pref, st_pref := resolve_container_target(recs, "abcdef1")
	testing.expect(t, st_pref == .Found && idx_pref == 0, "unique id prefix match")

	_, st_ambig := resolve_container_target(recs, "abcdef")
	testing.expect_value(t, st_ambig, Container_Lookup_Status.Ambiguous)

	_, st_miss := resolve_container_target(recs, "zzzz")
	testing.expect_value(t, st_miss, Container_Lookup_Status.Not_Found)

	// Unregister removes state file cleanly.
	p1_copy := strings.clone(h1.state_path)
	defer delete(p1_copy)
	unregister_container_state(&h1)
	testing.expect(t, !os.is_file(p1_copy), "unregister removes state json")
}

// =============================================================================
// 3. Real OS Process Tests: ps, stop (SIGTERM), kill (SIGKILL), and state cleanup
// =============================================================================

@(test)
test_ps_stop_and_kill_real_os_processes :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_proc_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)

	// Spawn two real /bin/sleep 30 processes.
	p1, perr1 := os.process_start(os.Process_Desc{command = {"/bin/sleep", "30"}})
	testing.expectf(t, perr1 == nil, "spawn sleep #1 failed: %v", perr1)
	if perr1 != nil {
		return
	}
	defer {
		_ = os.process_kill(p1)
		_, _ = os.process_wait(p1)
	}

	p2, perr2 := os.process_start(os.Process_Desc{command = {"/bin/sleep", "30"}})
	testing.expectf(t, perr2 == nil, "spawn sleep #2 failed: %v", perr2)
	if perr2 != nil {
		return
	}
	defer {
		_ = os.process_kill(p2)
		_, _ = os.process_wait(p2)
	}

	h1, e1, m1 := register_container_state(
		cdir,
		"sleeper-stop",
		i32(p1.pid),
		"alpine:3.21",
		"sleep 30",
		128,
		[]string{"127.0.0.1:8081->80/tcp"},
		"user",
		false,
		true,
		false,
	)
	defer delete(m1)
	defer unregister_container_state(&h1)
	testing.expect(t, e1 == .None, "register sleeper-stop")

	h2, e2, m2 := register_container_state(
		cdir,
		"sleeper-kill",
		i32(p2.pid),
		"busybox:1.37",
		"sleep 30",
		64,
		nil,
		"none",
		true,
		false,
		false,
		auto_rm = true,
	)
	defer delete(m2)
	defer unregister_container_state(&h2)
	testing.expect(t, e2 == .None, "register sleeper-kill")

	// Verify `dokar ps` formatting shows both live containers.
	live := list_live_containers(cdir)
	defer destroy_container_records(live)
	testing.expect_value(t, len(live), 2)

	now_unix := time.to_unix_seconds(time.now())
	ps_table := format_ps_output(live, PS_CLI_Options{}, now_unix)
	defer delete(ps_table)
	testing.expect(t, strings.contains(ps_table, "CONTAINER ID"), "ps table has header")
	testing.expect(t, strings.contains(ps_table, "sleeper-stop"), "ps shows sleeper-stop")
	testing.expect(t, strings.contains(ps_table, "sleeper-kill"), "ps shows sleeper-kill")
	testing.expect(t, strings.contains(ps_table, "127.0.0.1:8081->80/tcp"), "ps shows ports")
	testing.expect(t, strings.contains(ps_table, "Up "), "ps shows relative uptime")

	ps_q := format_ps_output(live, PS_CLI_Options{quiet = true}, now_unix)
	defer delete(ps_q)
	testing.expect(t, strings.contains(ps_q, h1.id), "ps -q contains h1.id")
	testing.expect(t, strings.contains(ps_q, h2.id), "ps -q contains h2.id")

	verify_sleep_test_pid :: proc(rec: Container_Record) -> bool {
		cur, ok := get_pid_start_usec(rec.pid)
		if !ok do return false
		if rec.pid_start_usec > 0 && cur != rec.pid_start_usec do return false
		path, pok := get_pid_executable_path(rec.pid, context.temp_allocator)
		defer delete(path, context.temp_allocator)
		return pok && strings.has_suffix(path, "/sleep")
	}

	// `dokar stop` sends SIGTERM to non---rm sleeper-stop, confirms exit, and marks state exited.
	stop_out, stop_code := stop_containers_in_dir(cdir, []string{"sleeper-stop"}, 5, context.allocator, verify_sleep_test_pid)
	defer destroy_signal_outcomes(stop_out)
	testing.expect_value(t, stop_code, 0)
	testing.expect_value(t, len(stop_out), 1)
	if len(stop_out) == 1 {
		testing.expect(t, stop_out[0].ok, "stop sleeper-stop ok")
	}
	testing.expect(t, !is_pid_alive(i32(p1.pid)), "sleep #1 terminated by stop")
	testing.expect(t, os.is_file(h1.state_path), "non---rm sleeper-stop retains exited state file")
	stopped_rec, srok := load_container_record(h1.state_path)
	defer destroy_container_record(&stopped_rec)
	testing.expect(t, srok && stopped_rec.status == "exited" && stopped_rec.pid == 0, "sleeper-stop marked exited")

	// `dokar kill` sends SIGKILL to --rm sleeper-kill by ID prefix, confirms exit, and removes state file.
	if len(h2.id) >= 6 {
		prefix2 := h2.id[:6]
		kill_out, kill_code := kill_containers_in_dir(cdir, []string{prefix2}, .SIGKILL, context.allocator, verify_sleep_test_pid)
		defer destroy_signal_outcomes(kill_out)
		testing.expect_value(t, kill_code, 0)
		testing.expect_value(t, len(kill_out), 1)
		if len(kill_out) == 1 {
			testing.expect(t, kill_out[0].ok, "kill sleeper-kill by prefix ok")
		}
	}
	testing.expect(t, !is_pid_alive(i32(p2.pid)), "sleep #2 terminated by kill")
	testing.expect(t, !os.is_file(h2.state_path), "sleeper-kill state file removed")

	// Missing target returns exit 1.
	miss_out, miss_code := stop_containers_in_dir(cdir, []string{"no-such-box"}, 1)
	defer destroy_signal_outcomes(miss_out)
	testing.expect_value(t, miss_code, 1)

	// No live containers remain.
	after := list_live_containers(cdir)
	defer destroy_container_records(after)
	testing.expect_value(t, len(after), 0)
}

// =============================================================================
// 4. `dokar inspect` JSON (Live Container + Pulled OCI Image) + `version` & `info`
// =============================================================================

@(private = "file")
CS_Mock_Blob :: struct {
	digest: string,
	data:   []u8,
}

@(private = "file")
CS_Mock_Reg :: struct {
	fd:          posix.FD,
	manifest:    string,
	manifest_dg: string,
	blobs:       []CS_Mock_Blob,
	stop:        bool,
}

@(private = "file")
cs_sha256_digest :: proc(data: []u8, allocator := context.allocator) -> string {
	sum := hash.hash_bytes(.SHA256, data, allocator)
	defer delete(sum, allocator)
	hex_b := hex.encode(sum, allocator)
	defer delete(hex_b, allocator)
	return fmt.aprintf("sha256:%s", string(hex_b), allocator = allocator)
}

@(private = "file")
cs_listen_loopback :: proc() -> (fd: posix.FD, port: int, ok: bool) {
	s := posix.socket(.INET, .STREAM, .TCP)
	if s < 0 {
		return -1, 0, false
	}
	one: c.int = 1
	_ = posix.setsockopt(s, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
	addr: posix.sockaddr_in
	when ODIN_OS == .Darwin {
		addr.sin_len = size_of(posix.sockaddr_in)
	}
	addr.sin_family = .INET
	addr.sin_port = posix.in_port_t(0)
	addr.sin_addr.s_addr = posix.in_addr_t(0x7F00_0001)
	if posix.bind(s, cast(^posix.sockaddr)&addr, size_of(addr)) != .OK {
		posix.close(s)
		return -1, 0, false
	}
	if posix.listen(s, 8) != .OK {
		posix.close(s)
		return -1, 0, false
	}
	bound: posix.sockaddr_in
	blen: posix.socklen_t = size_of(bound)
	if posix.getsockname(s, cast(^posix.sockaddr)&bound, &blen) != .OK {
		posix.close(s)
		return -1, 0, false
	}
	return s, int(u16(bound.sin_port)), true
}

@(private = "file")
cs_send_http :: proc(client: posix.FD, status: string, headers: string, body: []u8) {
	hdr := fmt.tprintf("HTTP/1.1 %s\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n", status, headers, len(body))
	send_all :: proc(fd: posix.FD, data: []u8) {
		off := 0
		for off < len(data) {
			rem := data[off:]
			n := posix.send(fd, raw_data(rem), uint(len(rem)), {})
			if n <= 0 {
				break
			}
			off += int(n)
		}
	}
	send_all(client, transmute([]u8)hdr)
	if len(body) > 0 {
		send_all(client, body)
	}
}

@(private = "file")
cs_mock_reg_thread :: proc(th: ^thread.Thread) {
	st := (^CS_Mock_Reg)(th.data)
	buf: [4096]u8
	for !sync.atomic_load(&st.stop) {
		client := posix.accept(st.fd, nil, nil)
		if client < 0 {
			if sync.atomic_load(&st.stop) {
				break
			}
			continue
		}
		n := posix.recv(client, raw_data(buf[:]), uint(len(buf)), {})
		if n > 0 {
			req := string(buf[:int(n)])
			le := strings.index(req, "\r\n")
			first := req if le < 0 else req[:le]
			parts := strings.split(first, " ", context.temp_allocator)
			path := parts[1] if len(parts) >= 2 else ""
			if strings.contains(path, "/manifests/") {
				hdrs := fmt.tprintf("Content-Type: %s\r\nDocker-Content-Digest: %s\r\n", oci.MEDIA_TYPE_OCI_MANIFEST, st.manifest_dg)
				cs_send_http(client, "200 OK", hdrs, transmute([]u8)st.manifest)
			} else if idx := strings.index(path, "/blobs/"); idx >= 0 {
				dig := path[idx + len("/blobs/"):]
				served := false
				for b in st.blobs {
					if b.digest == dig {
						cs_send_http(client, "200 OK", "Content-Type: application/octet-stream\r\n", b.data)
						served = true
						break
					}
				}
				if !served {
					cs_send_http(client, "404 Not Found", "", nil)
				}
			} else {
				cs_send_http(client, "404 Not Found", "", nil)
			}
		}
		posix.close(client)
		free_all(context.temp_allocator)
	}
}

@(test)
test_inspect_container_and_oci_image_json_plus_version_info :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_inspect_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)

	// 1. Pull a real OCI image from loopback mock registry into <base_dir>/oci.
	layer_bytes := make([]u8, 1024)
	defer delete(layer_bytes)
	layer_dig := cs_sha256_digest(layer_bytes)
	defer delete(layer_dig)

	cfg_json := fmt.aprintf(
		`{{"architecture":"arm64","os":"linux","config":{{"Entrypoint":["/bin/app"],"Cmd":["--serve"],"Env":["PATH=/usr/bin:/bin","MODE=prod"],"WorkingDir":"/app","User":"1000:1000"}},"rootfs":{{"type":"layers","diff_ids":["%s"]}}}}`,
		layer_dig,
	)
	defer delete(cfg_json)
	cfg_bytes := transmute([]u8)cfg_json
	cfg_dig := cs_sha256_digest(cfg_bytes)
	defer delete(cfg_dig)

	man_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"%s","size":%d}}]}}`,
		oci.MEDIA_TYPE_OCI_MANIFEST,
		oci.MEDIA_TYPE_OCI_CONFIG,
		cfg_dig,
		len(cfg_bytes),
		layer_dig,
		len(layer_bytes),
	)
	defer delete(man_json)
	man_dig := cs_sha256_digest(transmute([]u8)man_json)
	defer delete(man_dig)

	sfd, port, sok := cs_listen_loopback()
	testing.expect(t, sok, "listen loopback for inspect test")
	if !sok {
		return
	}
	blobs := [2]CS_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = layer_dig, data = layer_bytes},
	}
	reg := CS_Mock_Reg{
		fd          = sfd,
		manifest    = man_json,
		manifest_dg = man_dig,
		blobs       = blobs[:],
	}
	th := thread.create(cs_mock_reg_thread)
	th.data = &reg
	thread.start(th)
	defer {
		sync.atomic_store(&reg.stop, true)
		_ = posix.shutdown(sfd, .RDWR)
		posix.close(sfd)
		thread.join(th)
		thread.destroy(th)
	}

	store_dir := resolve_oci_store_dir(env)
	defer delete(store_dir)
	store, serr := oci.store_open(store_dir)
	testing.expectf(t, serr == .None, "store_open: %v", serr)
	defer oci.store_close(&store)

	img_ref := fmt.aprintf("127.0.0.1:%d/demo/app:v1", port)
	defer delete(img_ref)
	pulled, perr := oci.pull_image(&store, img_ref, oci.Pull_Options{
		insecure_http         = true,
		disable_docker_config = true,
		timeout_seconds       = 10,
	})
	testing.expectf(t, perr == .None, "pull_image for inspect: %v", perr)
	defer oci.pulled_image_destroy(&pulled)

	// 2. Register a live container.
	h, err, msg := register_container_state(
		cdir,
		"inspect-box",
		i32(posix.getpid()),
		img_ref,
		"/bin/app --serve",
		256,
		[]string{"127.0.0.1:9000->80/tcp"},
		"user",
		false,
		true,
		false,
	)
	defer delete(msg)
	defer unregister_container_state(&h)
	testing.expectf(t, err == .None, "register inspect-box: %v", err)

	// 3. Inspect both the live container and the pulled OCI image in one call!
	short_img_id := format_image_id(man_dig, false)
	out_json, errs, code := build_inspect_json(env, []string{"inspect-box", img_ref, short_img_id}, .Auto)
	defer {
		delete(out_json)
		for e in errs do delete(e)
		delete(errs)
	}
	testing.expect_value(t, code, 0)
	testing.expect_value(t, len(errs), 0)

	parsed, jerr := json.parse(transmute([]u8)out_json, parse_integers = true)
	testing.expectf(t, jerr == .None, "inspect output must be valid JSON: %v\n%s", jerr, out_json)
	if jerr == .None {
		defer json.destroy_value(parsed)
		arr, is_arr := parsed.(json.Array)
		testing.expect(t, is_arr && len(arr) == 3, "inspect returns 3-element JSON array")
		if is_arr && len(arr) == 3 {
			// Element 0: live container
			cobj := arr[0].(json.Object)
			testing.expect_value(t, cobj["Id"].(json.String), h.id)
			testing.expect_value(t, cobj["Image"].(json.String), img_ref)
			st := cobj["State"].(json.Object)
			testing.expect_value(t, st["Running"].(json.Boolean), true)
			testing.expect_value(t, st["Status"].(json.String), "running")
			testing.expect_value(t, i32(st["Pid"].(json.Integer)), i32(posix.getpid()))
			hc := cobj["HostConfig"].(json.Object)
			testing.expect_value(t, i64(hc["Memory"].(json.Integer)), i64(256 * 1024 * 1024))
			testing.expect_value(t, hc["NetworkMode"].(json.String), "user")

			// Element 1: OCI image by ref
			iobj := arr[1].(json.Object)
			testing.expect_value(t, iobj["Id"].(json.String), man_dig)
			testing.expect_value(t, iobj["Architecture"].(json.String), "arm64")
			testing.expect_value(t, iobj["Os"].(json.String), "linux")
			icfg := iobj["Config"].(json.Object)
			testing.expect_value(t, icfg["WorkingDir"].(json.String), "/app")
			testing.expect_value(t, icfg["User"].(json.String), "1000:1000")
			rfs := iobj["RootFS"].(json.Object)
			testing.expect_value(t, rfs["Type"].(json.String), "layers")
			layers_arr := rfs["Layers"].(json.Array)
			testing.expect_value(t, len(layers_arr), 1)

			// Element 2: OCI image by 12-char short ID
			iobj2 := arr[2].(json.Object)
			testing.expect_value(t, iobj2["Id"].(json.String), man_dig)
		}
	}

	// Missing inspect target returns exit 1 + error message.
	miss_json, miss_errs, miss_code := build_inspect_json(env, []string{"no-such-object"}, .Auto)
	defer {
		delete(miss_json)
		for e in miss_errs do delete(e)
		delete(miss_errs)
	}
	testing.expect_value(t, miss_code, 1)
	testing.expect_value(t, len(miss_errs), 1)

	// 4. Version & info formatting.
	v_out := format_version_output()
	defer delete(v_out)
	testing.expect(t, strings.contains(v_out, "darwin/arm64"), "version mentions darwin/arm64")
	testing.expect(t, strings.contains(v_out, "linux/arm64"), "version mentions linux/arm64")
	testing.expect(t, strings.contains(v_out, "Hypervisor.framework"), "version mentions Hypervisor.framework")

	info_out := format_info_output(env)
	defer delete(info_out)
	testing.expect(t, strings.contains(info_out, "Containers Running: 1"), "info shows 1 running container")
	testing.expect(t, strings.contains(info_out, "Images:             1"), "info shows 1 OCI image")
	testing.expect(t, strings.contains(info_out, "Daemonless:         true (0 MB idle)"), "info shows daemonless")
	testing.expect(t, strings.contains(info_out, base_dir), "info shows storage root")
}

// =============================================================================
// 5. `scripts/install.sh --docker-shim` Safety & `--uninstall-docker-shim`
// =============================================================================

@(test)
test_install_script_docker_shim_safety_and_uninstall :: proc(t: ^testing.T) {
	if !os.is_file("scripts/install.sh") {
		return
	}
	tmp_root := fmt.aprintf("/tmp/dokar_shim_unit_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(tmp_root)
		delete(tmp_root)
	}
	bin_dir := fmt.aprintf("%s/bin", tmp_root)
	defer delete(bin_dir)
	data_dir := fmt.aprintf("%s/data", tmp_root)
	defer delete(data_dir)
	_ = os.make_directory_all(bin_dir)
	_ = os.make_directory_all(data_dir)

	// 1. Place a real non-dokar `docker` file; `--docker-shim` MUST refuse to overwrite it.
	fake_docker := fmt.aprintf("%s/docker", bin_dir)
	defer delete(fake_docker)
	testing.expect(t, os.write_entire_file(fake_docker, transmute([]u8)string("#!/bin/sh\necho real-docker\n")) == nil, "write fake docker")

	st_refuse, out_r, err_r, perr_r := os.process_exec(
		os.Process_Desc{command = {"/bin/sh", "scripts/install.sh", "--docker-shim", "--bin-dir", bin_dir, "--data-dir", data_dir}},
		context.allocator,
	)
	defer delete(out_r)
	defer delete(err_r)
	testing.expect(t, perr_r == nil, "exec install.sh --docker-shim safety check")
	testing.expect(t, st_refuse.exit_code != 0, "--docker-shim must refuse to overwrite non-dokar docker")
	testing.expect(t, strings.contains(string(err_r), "--force-docker-shim"), "error hints --force-docker-shim")
	testing.expect(t, os.is_file(fake_docker), "non-dokar docker file preserved")

	// 2. `--uninstall-docker-shim` MUST also refuse to delete a non-dokar `docker` file.
	st_un_ref, out_ur, err_ur, perr_ur := os.process_exec(
		os.Process_Desc{command = {"/bin/sh", "scripts/install.sh", "--uninstall-docker-shim", "--bin-dir", bin_dir}},
		context.allocator,
	)
	defer delete(out_ur)
	defer delete(err_ur)
	testing.expect(t, perr_ur == nil, "exec --uninstall-docker-shim on non-dokar")
	testing.expect(t, st_un_ref.exit_code != 0, "--uninstall-docker-shim refuses non-dokar file")
	testing.expect(t, os.is_file(fake_docker), "non-dokar docker still intact")

	// 3. Replace with a dokar-managed symlink (`docker -> dokar`) and verify `--uninstall-docker-shim` removes it cleanly.
	_ = os.remove(fake_docker)
	st_ln, out_ln, err_ln, _ := os.process_exec(
		os.Process_Desc{command = {"/bin/ln", "-s", "dokar", fake_docker}},
		context.allocator,
	)
	defer delete(out_ln)
	defer delete(err_ln)
	testing.expect_value(t, st_ln.exit_code, 0)

	st_un_ok, out_uo, err_uo, perr_uo := os.process_exec(
		os.Process_Desc{command = {"/bin/sh", "scripts/install.sh", "--uninstall-docker-shim", "--bin-dir", bin_dir}},
		context.allocator,
	)
	defer delete(out_uo)
	defer delete(err_uo)
	testing.expect(t, perr_uo == nil, "exec --uninstall-docker-shim on dokar symlink")
	testing.expect_value(t, st_un_ok.exit_code, 0)
	testing.expect(t, !os.exists(fake_docker), "dokar-managed docker shim removed")
}

// =============================================================================
// 6. Container State Mounts Round-Trip & `dokar inspect` "Mounts" JSON Schema
// =============================================================================

@(test)
test_container_state_mounts_roundtrip_and_inspect_json :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_inspect_mounts_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)

	mounts := []vmm.Bind_Mount{
		{host_path = "/private/tmp/work", guest_path = "/workspace", read_only = false},
		{host_path = "/private/tmp/ro-data", guest_path = "/mnt/ro", read_only = true},
	}

	h, err, msg := register_container_state(
		cdir,
		"mount-box",
		i32(posix.getpid()),
		"alpine:3.21",
		"sleep 30",
		128,
		nil,
		"user",
		false,
		true,
		false,
		context.allocator,
		mounts,
	)
	defer delete(msg)
	defer unregister_container_state(&h)
	testing.expectf(t, err == .None, "register mount-box failed: %v (%s)", err, msg)

	loaded, lok := load_container_record(h.state_path)
	defer destroy_container_record(&loaded)
	testing.expect(t, lok, "load_container_record with mounts succeeds")
	testing.expect_value(t, len(loaded.mounts), 2)
	if len(loaded.mounts) == 2 {
		testing.expect_value(t, loaded.mounts[0].host_path, "/private/tmp/work")
		testing.expect_value(t, loaded.mounts[0].guest_path, "/workspace")
		testing.expect_value(t, loaded.mounts[0].read_only, false)
		testing.expect_value(t, loaded.mounts[1].host_path, "/private/tmp/ro-data")
		testing.expect_value(t, loaded.mounts[1].guest_path, "/mnt/ro")
		testing.expect_value(t, loaded.mounts[1].read_only, true)
	}

	out_json, errs, code := build_inspect_json(env, []string{"mount-box"}, .Container_Only)
	defer {
		delete(out_json)
		for e in errs do delete(e)
		delete(errs)
	}
	testing.expect_value(t, code, 0)
	testing.expect_value(t, len(errs), 0)

	parsed, jerr := json.parse(transmute([]u8)out_json, parse_integers = true)
	testing.expectf(t, jerr == .None, "inspect mounts JSON valid: %v\n%s", jerr, out_json)
	if jerr == .None {
		defer json.destroy_value(parsed)
		arr := parsed.(json.Array)
		testing.expect_value(t, len(arr), 1)
		cobj := arr[0].(json.Object)
		mval, has_mounts := cobj["Mounts"]
		testing.expect(t, has_mounts, "inspect JSON contains Mounts field")
		if has_mounts {
			marr := mval.(json.Array)
			testing.expect_value(t, len(marr), 2)
			if len(marr) == 2 {
				m0 := marr[0].(json.Object)
				testing.expect_value(t, m0["Type"].(json.String), "bind")
				testing.expect_value(t, m0["Source"].(json.String), "/private/tmp/work")
				testing.expect_value(t, m0["Destination"].(json.String), "/workspace")
				testing.expect_value(t, m0["Mode"].(json.String), "rw")
				testing.expect_value(t, m0["RW"].(json.Boolean), true)

				m1 := marr[1].(json.Object)
				testing.expect_value(t, m1["Type"].(json.String), "bind")
				testing.expect_value(t, m1["Source"].(json.String), "/private/tmp/ro-data")
				testing.expect_value(t, m1["Destination"].(json.String), "/mnt/ro")
				testing.expect_value(t, m1["Mode"].(json.String), "ro")
				testing.expect_value(t, m1["RW"].(json.Boolean), false)
			}
		}
	}
}

@(test)
test_update_container_ports_and_format :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/dokar_ports_state_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	env := Env_Paths{dokar_home = root}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)

	initial_pfs := []vmm.Port_Forward{
		{bind_ip = {127, 0, 0, 1}, has_bind_ip = true, host_port = 0, guest_port = 80, proto = .TCP},
		{bind_ip = {0, 0, 0, 0}, has_bind_ip = true, host_port = 5353, guest_port = 5353, proto = .UDP},
		{host_port = 80, guest_port = 80, proto = .TCP},
	}
	init_strs := format_port_forwards_for_state(initial_pfs)
	defer {
		for s in init_strs do delete(s)
		delete(init_strs)
	}
	testing.expect_value(t, len(init_strs), 3)
	testing.expect_value(t, init_strs[0], "127.0.0.1:0->80/tcp")
	testing.expect_value(t, init_strs[1], "0.0.0.0:5353->5353/udp")
	testing.expect_value(t, init_strs[2], "0.0.0.0:80->80/tcp")

	handle, reg_err, reg_msg := register_container_state(
		cdir, "port-box", i32(posix.getpid()), "alpine:latest", "httpd", 128,
		init_strs, "user", false, true, false,
	)
	defer delete(reg_msg)
	testing.expect_value(t, reg_err, Container_Register_Error.None)
	defer unregister_container_state(&handle)

	bound_pfs := []vmm.Port_Forward{
		{bind_ip = {127, 0, 0, 1}, has_bind_ip = true, host_port = 54321, guest_port = 80, proto = .TCP},
		{bind_ip = {0, 0, 0, 0}, has_bind_ip = true, host_port = 5353, guest_port = 5353, proto = .UDP},
	}
	bound_strs := format_port_forwards_for_state(bound_pfs)
	defer {
		for s in bound_strs do delete(s)
		delete(bound_strs)
	}
	testing.expect(t, update_container_ports(cdir, handle.id, bound_strs), "update_container_ports must succeed")

	loaded, lok := load_container_record(handle.state_path)
	testing.expect(t, lok, "load updated container state")
	defer destroy_container_record(&loaded)
	testing.expect_value(t, len(loaded.ports), 2)
	if len(loaded.ports) == 2 {
		testing.expect_value(t, loaded.ports[0], "127.0.0.1:54321->80/tcp")
		testing.expect_value(t, loaded.ports[1], "0.0.0.0:5353->5353/udp")
	}
}

@(test)
test_container_labels_persistence_ps_filter_format_and_inspect :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/dokar_labels_state_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	env := Env_Paths{dokar_home = root}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)

	lbls := []Container_Label{
		{key = "com.example.role", value = "web"},
		{key = "traefik.enable", value = "true"},
		{key = "traefik.http.routers.app.rule", value = "Host(`app.localhost`),PathPrefix(`/`)"},
	}
	mounts := []vmm.Bind_Mount{
		{kind = .Docker_Sock, host_path = "/var/run/docker.sock", guest_path = "/var/run/docker.sock", read_only = true},
	}
	replay := Container_Replay_Config{labels = lbls}
	handle, reg_err, reg_msg := register_container_state(
		cdir, "labeled-web", i32(posix.getpid()), "nginx:alpine", "nginx", 128,
		nil, "appnet", false, true, false, context.allocator, mounts, 1, false, false, "", "", "", "", replay,
	)
	defer delete(reg_msg)
	testing.expect_value(t, reg_err, Container_Register_Error.None)
	defer unregister_container_state(&handle)

	loaded, lok := load_container_record(handle.state_path)
	testing.expect(t, lok, "load labeled container record")
	defer destroy_container_record(&loaded)
	testing.expect_value(t, len(loaded.labels), 3)
	testing.expect_value(t, len(loaded.mounts), 1)
	testing.expect_value(t, loaded.mounts[0].kind, vmm.Mount_Kind.Docker_Sock)
	testing.expect_value(t, loaded.mounts[0].read_only, true)

	// ps --filter label=traefik.enable=true --filter label=com.example.role
	ps_opts, ps_ok := parse_ps_args([]string{
		"-f", "label=traefik.enable=true",
		"-f", "label=com.example.role",
		"--format", `{{.Names}}|{{.Label "traefik.http.routers.app.rule"}}|{{.Label "missing"}}`,
	})
	defer destroy_ps_cli_options(&ps_opts)
	testing.expectf(t, ps_ok, "parse_ps_args failed: %s", ps_opts.err_msg)

	ps_out, ps_err, fmt_ok := format_ps_output_checked([]Container_Record{loaded}, ps_opts, loaded.created_unix + 5)
	defer delete(ps_out)
	defer delete(ps_err)
	testing.expectf(t, fmt_ok, "format_ps_output_checked failed: %s", ps_err)
	testing.expect_value(t, ps_out, "labeled-web|Host(`app.localhost`),PathPrefix(`/`)|\n")

	// ps --format '{{.Labels}}'
	ps_opts2, ps_ok2 := parse_ps_args([]string{"--format", "{{.Labels}}"})
	defer destroy_ps_cli_options(&ps_opts2)
	testing.expect(t, ps_ok2, "parse {{.Labels}}")
	ps_out2, ps_err2, fmt_ok2 := format_ps_output_checked([]Container_Record{loaded}, ps_opts2, loaded.created_unix + 5)
	defer delete(ps_out2)
	defer delete(ps_err2)
	testing.expect(t, fmt_ok2, "format {{.Labels}}")
	testing.expect(t, strings.contains(ps_out2, "traefik.enable=true"), "ps .Labels contains k=v")

	// ps filter mismatch excludes container (AND semantics across label filters)
	ps_opts3, _ := parse_ps_args([]string{"-f", "label=traefik.enable=true", "-f", "label=com.example.role=db", "-q"})
	defer destroy_ps_cli_options(&ps_opts3)
	ps_out3, ps_err3, fmt_ok3 := format_ps_output_checked([]Container_Record{loaded}, ps_opts3, loaded.created_unix + 5)
	defer delete(ps_out3)
	defer delete(ps_err3)
	testing.expect(t, fmt_ok3 && len(ps_out3) == 0, "mismatched AND label filter excludes container")

	// dokar inspect populates .Config.Labels as JSON object
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	append_container_inspect_json(&sb, loaded)
	insp_str := strings.to_string(sb)
	val, jerr := json.parse(transmute([]u8)insp_str)
	testing.expect_value(t, jerr, json.Error.None)
	defer json.destroy_value(val)
	cfg_obj := val.(json.Object)["Config"].(json.Object)
	lbl_obj := cfg_obj["Labels"].(json.Object)
	testing.expect_value(t, lbl_obj["traefik.enable"].(json.String), "true")
	testing.expect_value(t, lbl_obj["com.example.role"].(json.String), "web")
}

@(test)
test_port_command_and_port_mapping_formatting :: proc(t: ^testing.T) {
	// 1. CLI arg parsing.
	po1, ok1 := parse_port_args([]string{"web"})
	testing.expect(t, ok1 && po1.target == "web" && po1.private_port == "", "port <container>")

	po2, ok2 := parse_port_args([]string{"web", "80/tcp"})
	testing.expect(t, ok2 && po2.target == "web" && po2.private_port == "80/tcp", "port <container> <port/proto>")

	poh, okh := parse_port_args([]string{"-h"})
	testing.expect(t, okh && poh.show_help, "port -h")

	_, bad0 := parse_port_args([]string{})
	testing.expect(t, !bad0, "port requires container")
	_, bad3 := parse_port_args([]string{"web", "80", "extra"})
	testing.expect(t, !bad3, "port rejects >2 args")
	_, badf := parse_port_args([]string{"--unknown", "web"})
	testing.expect(t, !badf, "port rejects unknown flag")

	// 2. End-to-end container port lookups (running, specific port, UDP, default 0.0.0.0, stopped, missing).
	cdir := fmt.aprintf("/tmp/dokar_port_cmd_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(cdir)
		delete(cdir)
	}

	running_rec := Container_Record{
		id           = "1111aaaa0001",
		name         = "web-live",
		pid          = i32(posix.getpid()),
		image        = "nginx:alpine",
		command      = "nginx",
		created_unix = 1_700_000_100,
		status       = "running",
		ports        = []string{"127.0.0.1:8080->80/tcp", ":5353->53/udp", "9000->9000"},
	}
	p1, s1 := save_container_record(cdir, running_rec)
	delete(p1)
	testing.expect(t, s1, "save running container")

	stopped_rec := Container_Record{
		id           = "2222bbbb0002",
		name         = "web-stopped",
		pid          = 0,
		image        = "nginx:alpine",
		command      = "nginx",
		created_unix = 1_700_000_050,
		status       = "exited",
		ports        = []string{"0.0.0.0:8081->80/tcp"},
	}
	p2, s2 := save_container_record(cdir, stopped_rec)
	delete(p2)
	testing.expect(t, s2, "save stopped container")

	no_ports_rec := Container_Record{
		id           = "3333cccc0003",
		name         = "worker-noport",
		pid          = i32(posix.getpid()),
		image        = "alpine:latest",
		command      = "sleep 60",
		created_unix = 1_700_000_120,
		status       = "running",
	}
	p3, s3 := save_container_record(cdir, no_ports_rec)
	delete(p3)
	testing.expect(t, s3, "save no-port container")

	// List all mapped ports for running container (normalizing empty bind IP -> 0.0.0.0 and missing proto -> tcp).
	out_all, err_all, ok_all := format_container_ports_in_dir(cdir, "web-live", "")
	defer delete(out_all)
	defer delete(err_all)
	testing.expectf(t, ok_all, "port web-live failed: %s", err_all)
	testing.expect_value(t, out_all, "80/tcp -> 127.0.0.1:8080\n53/udp -> 0.0.0.0:5353\n9000/tcp -> 0.0.0.0:9000\n")

	// Specific port queries (default tcp and explicit udp).
	out_80, err_80, ok_80 := format_container_ports_in_dir(cdir, "1111aaaa", "80")
	defer delete(out_80)
	defer delete(err_80)
	testing.expect(t, ok_80 && out_80 == "127.0.0.1:8080\n", "port <prefix> 80 defaults to tcp")

	out_53, err_53, ok_53 := format_container_ports_in_dir(cdir, "web-live", "53/udp")
	defer delete(out_53)
	defer delete(err_53)
	testing.expect(t, ok_53 && out_53 == "0.0.0.0:5353\n", "port web-live 53/udp")

	// Unpublished port errors cleanly.
	out_443, err_443, ok_443 := format_container_ports_in_dir(cdir, "web-live", "443")
	defer delete(out_443)
	defer delete(err_443)
	testing.expect(t, !ok_443 && strings.contains(err_443, "443/tcp"), "unpublished port returns error")

	// Stopped container errors cleanly.
	out_stop, err_stop, ok_stop := format_container_ports_in_dir(cdir, "web-stopped", "")
	defer delete(out_stop)
	defer delete(err_stop)
	testing.expect(t, !ok_stop && strings.contains(err_stop, "not running"), "stopped container returns error")

	// Missing container errors cleanly.
	out_miss, err_miss, ok_miss := format_container_ports_in_dir(cdir, "nope", "")
	defer delete(out_miss)
	defer delete(err_miss)
	testing.expect(t, !ok_miss && strings.contains(err_miss, "No such container"), "missing container returns error")

	// Running container with no ports prints nothing and succeeds.
	out_np, err_np, ok_np := format_container_ports_in_dir(cdir, "worker-noport", "")
	defer delete(out_np)
	defer delete(err_np)
	testing.expect(t, ok_np && out_np == "", "running container with no ports succeeds with empty output")
}

@(test)
test_logs_timestamps_since_until_and_legacy_compat :: proc(t: ^testing.T) {
	// 1. CLI arg parsing for -t/--timestamps, --since, --until, -ft.
	lo1, ok1 := parse_logs_args([]string{"-t", "--since", "10m", "--until=1m", "--tail", "5", "mybox"})
	testing.expect(t, ok1 && lo1.timestamps && lo1.has_since && lo1.since_raw == "10m" && lo1.has_until && lo1.until_raw == "1m" && !lo1.tail_all && lo1.tail_lines == 5 && lo1.target == "mybox", "logs -t --since --until --tail")

	lo2, ok2 := parse_logs_args([]string{"-ft", "--since=2026-01-02T03:04:05.123Z", "mybox"})
	testing.expect(t, ok2 && lo2.follow && lo2.timestamps && lo2.has_since, "logs -ft --since=<rfc3339>")

	_, bad_since := parse_logs_args([]string{"--since", "not-a-time", "mybox"})
	testing.expect(t, !bad_since, "logs --since invalid rejected")

	_, bad_until := parse_logs_args([]string{"--until", "bogus", "mybox"})
	testing.expect(t, !bad_until, "logs --until invalid rejected")

	// 2. Timestamp parsing: RFC3339Nano, timezone offset, Unix seconds, Go relative duration.
	now_ns := i64(1_767_323_045) * 1_000_000_000 // 2026-01-02T03:04:05Z
	ts_rfc, ok_rfc := parse_log_timestamp_spec("2026-01-02T03:04:05.250000000Z", now_ns)
	testing.expect(t, ok_rfc && ts_rfc == now_ns + 250_000_000, "RFC3339Nano parsed accurately")

	ts_tz, ok_tz := parse_log_timestamp_spec("2026-01-02T12:04:05+09:00", now_ns)
	testing.expect(t, ok_tz && ts_tz == now_ns, "RFC3339 +09:00 offset converts to UTC")

	ts_unix, ok_unix := parse_log_timestamp_spec("1767323045", now_ns)
	testing.expect(t, ok_unix && ts_unix == now_ns, "Unix epoch seconds parsed")

	ts_dur, ok_dur := parse_log_timestamp_spec("1h30m", now_ns)
	testing.expect(t, ok_dur && ts_dur == now_ns - 5400 * 1_000_000_000, "relative duration 1h30m subtracted from now")

	// 3. End-to-end reading from companion .ts file vs raw console.log.
	base := fmt.aprintf("/tmp/dokar_logs_ts_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	cdir := fmt.aprintf("%s/run/containers", base)
	defer delete(cdir)
	ldir := fmt.aprintf("%s/run/logs", base)
	defer delete(ldir)
	_ = os.make_directory_all(ldir)

	raw_log := fmt.aprintf("%s/c1.log", ldir)
	defer delete(raw_log)
	ts_log := container_log_ts_path(raw_log)
	defer delete(ts_log)

	raw_body := "line one\nline two\nline three\nline four\n"
	ts_body :=
		"2026-01-02T03:00:00.000000001Z line one\n" +
		"2026-01-02T03:02:00.000000002Z line two\n" +
		"2026-01-02T03:03:30.000000003Z line three\n" +
		"2026-01-02T03:04:00.000000004Z line four\n"
	testing.expect(t, os.write_entire_file(raw_log, transmute([]u8)raw_body) == nil, "write raw log")
	testing.expect(t, os.write_entire_file(ts_log, transmute([]u8)ts_body) == nil, "write ts companion log")

	rec := Container_Record{
		id = "aabbccdd1122", name = "log-ctr", pid = 0, image = "alpine", command = "sh",
		created_unix = 1_767_322_800, status = "exited", log_path = raw_log,
	}
	rp, rok := save_container_record(cdir, rec)
	delete(rp)
	testing.expect(t, rok, "save log container record")

	// Default without -t/--since/--until returns raw container output untouched.
	o_raw, _ := parse_logs_args([]string{"log-ctr"})
	d_raw, e_raw, ok_raw := read_container_logs_in_dir_with_opts(cdir, o_raw, now_ns)
	defer delete(d_raw)
	defer delete(e_raw)
	testing.expect(t, ok_raw && string(d_raw) == raw_body, "default logs returns exact raw output")

	// -t prefixes each line with RFC3339Nano timestamp.
	o_ts, _ := parse_logs_args([]string{"-t", "log-ctr"})
	d_ts, e_ts, ok_ts := read_container_logs_in_dir_with_opts(cdir, o_ts, now_ns)
	defer delete(d_ts)
	defer delete(e_ts)
	testing.expect(t, ok_ts && string(d_ts) == ts_body, "logs -t returns timestamped lines")

	// --since 3m --until 30s (relative to 03:04:05Z -> window [03:01:05Z, 03:03:35Z]) without -t strips timestamps.
	o_win, _ := parse_logs_args([]string{"--since", "3m", "--until", "30s", "log-ctr"})
	d_win, e_win, ok_win := read_container_logs_in_dir_with_opts(cdir, o_win, now_ns)
	defer delete(d_win)
	defer delete(e_win)
	testing.expect(t, ok_win && string(d_win) == "line two\nline three\n", "logs --since --until filters lines and omits timestamps without -t")

	// --since + -t + --tail 1 returns only the last matching timestamped line.
	o_tail, _ := parse_logs_args([]string{"-t", "--since", "2026-01-02T03:01:00Z", "--until", "1767323015", "--tail", "1", "log-ctr"})
	d_tail, e_tail, ok_tail := read_container_logs_in_dir_with_opts(cdir, o_tail, now_ns)
	defer delete(d_tail)
	defer delete(e_tail)
	testing.expect(t, ok_tail && string(d_tail) == "2026-01-02T03:03:30.000000003Z line three\n", "logs -t --since --until --tail 1")

	// 4. Legacy untimestamped plain console.log (no .ts companion file) works cleanly without crashing or corruption.
	legacy_log := fmt.aprintf("%s/legacy.log", ldir)
	defer delete(legacy_log)
	legacy_body := "plain legacy line 1\nplain legacy line 2\n"
	testing.expect(t, os.write_entire_file(legacy_log, transmute([]u8)legacy_body) == nil, "write legacy plain log")
	leg_rec := Container_Record{
		id = "eeff00112233", name = "legacy-ctr", pid = 0, image = "alpine", command = "sh",
		created_unix = 1_767_322_800, status = "exited", log_path = legacy_log,
	}
	lp, lok := save_container_record(cdir, leg_rec)
	delete(lp)
	testing.expect(t, lok, "save legacy container record")

	o_leg_raw, _ := parse_logs_args([]string{"legacy-ctr"})
	d_lraw, e_lraw, ok_lraw := read_container_logs_in_dir_with_opts(cdir, o_leg_raw)
	defer delete(d_lraw)
	defer delete(e_lraw)
	testing.expect(t, ok_lraw && string(d_lraw) == legacy_body, "legacy plain log raw read unchanged")

	o_leg_ts, _ := parse_logs_args([]string{"-t", "--tail", "1", "legacy-ctr"})
	d_lts, e_lts, ok_lts := read_container_logs_in_dir_with_opts(cdir, o_leg_ts)
	defer delete(d_lts)
	defer delete(e_lts)
	testing.expect(t, ok_lts && strings.has_suffix(string(d_lts), " plain legacy line 2\n"), "legacy plain log with -t prefixes cleanly without corruption")

	// 5. cleanup_container_storage removes both raw log and companion .ts file.
	cleanup_container_storage(cdir, rec)
	testing.expect(t, !os.is_file(raw_log), "cleanup removes raw log")
	testing.expect(t, !os.is_file(ts_log), "cleanup removes companion .ts log")
}

@(test)
test_compose_build_and_exec_unknown_flag_no_double_free :: proc(t: ^testing.T) {
	// Regression test for `dokar compose build --bogus` / `-z` / `--foo` / `--unknown`
	// aborting with malloc double-free (exit 134) when caller defers delete() after error.
	cases := [5][]string{
		{"--bogus"},
		{"--foo"},
		{"-z"},
		{"--unknown"},
		{"--no-cache", "--bogus"},
	}
	for args in cases {
		opts, ok := parse_compose_build_args(args, context.allocator)
		delete(opts.build_args)
		delete(opts.services)
		testing.expect(t, !ok, "compose build unknown flag must fail cleanly without double-free")
	}

	exec_cases := [3][]string{
		{"--bogus", "svc", "sh"},
		{"-u"},
		{"svc"},
	}
	for args in exec_cases {
		eopts, eok := parse_compose_exec_args(args, context.allocator)
		delete(eopts.envs)
		delete(eopts.env_files)
		testing.expect(t, !eok, "compose exec invalid args must fail cleanly without double-free")
	}
}
