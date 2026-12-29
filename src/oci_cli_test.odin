package dokar

import "core:c"
import "core:compress/deflate"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

import "ext2"
import "oci"

// =============================================================================
// 1. CLI Parser Tests (dokar run OCI refs & --pull, pull, images, rmi)
// =============================================================================

@(test)
test_parse_run_args_oci_refs_and_pull_policy :: proc(t: ^testing.T) {
	// Arbitrary OCI image with command.
	o1, ok1 := parse_run_args([]string{"--rm", "busybox:1.37", "echo", "hi"})
	defer destroy_run_cli_options(&o1)
	testing.expect(t, ok1, "parse busybox:1.37 echo hi")
	testing.expect_value(t, o1.has_image_ref, true)
	testing.expect_value(t, o1.image_ref, "busybox:1.37")
	testing.expect_value(t, o1.pull_policy, Pull_Policy.Missing)
	testing.expect_value(t, o1.has_explicit_rootfs, false)
	testing.expect_value(t, len(o1.command), 2)
	if len(o1.command) == 2 {
		testing.expect_value(t, o1.command[0], "echo")
		testing.expect_value(t, o1.command[1], "hi")
	}

	// Registry-qualified image with optional -- before args.
	o2, ok2 := parse_run_args([]string{"--pull=always", "ghcr.io/org/app:v2", "--", "arg1", "--flag"})
	defer destroy_run_cli_options(&o2)
	testing.expect(t, ok2, "parse ghcr.io/org/app:v2 -- arg1 --flag")
	testing.expect_value(t, o2.has_image_ref, true)
	testing.expect_value(t, o2.image_ref, "ghcr.io/org/app:v2")
	testing.expect_value(t, o2.pull_policy, Pull_Policy.Always)
	testing.expect_value(t, len(o2.command), 2)
	if len(o2.command) == 2 {
		testing.expect_value(t, o2.command[0], "arg1")
		testing.expect_value(t, o2.command[1], "--flag")
	}

	// Tagged alpine with no command + --pull never (space form).
	o3, ok3 := parse_run_args([]string{"--pull", "never", "alpine:3.21"})
	defer destroy_run_cli_options(&o3)
	testing.expect(t, ok3, "parse --pull never alpine:3.21")
	testing.expect_value(t, o3.has_image_ref, true)
	testing.expect_value(t, o3.image_ref, "alpine:3.21")
	testing.expect_value(t, o3.pull_policy, Pull_Policy.Never)
	testing.expect_value(t, len(o3.command), 0)

	// Positional starting with '/' stays direct guest command on default rootfs.
	o4, ok4 := parse_run_args([]string{"--rm", "/bin/sh", "-c", "echo direct"})
	defer destroy_run_cli_options(&o4)
	testing.expect(t, ok4, "parse positional /bin/sh")
	testing.expect_value(t, o4.has_image_ref, false)
	testing.expect_value(t, o4.has_explicit_rootfs, false)
	testing.expect_value(t, len(o4.command), 3)
	if len(o4.command) == 3 {
		testing.expect_value(t, o4.command[0], "/bin/sh")
		testing.expect_value(t, o4.command[1], "-c")
		testing.expect_value(t, o4.command[2], "echo direct")
	}

	// -- <cmd> stays strictly command on default rootfs.
	o5, ok5 := parse_run_args([]string{"--pull=missing", "--", "busybox:1.37", "true"})
	defer destroy_run_cli_options(&o5)
	testing.expect(t, ok5, "parse -- busybox:1.37 true")
	testing.expect_value(t, o5.has_image_ref, false)
	testing.expect_value(t, o5.pull_policy, Pull_Policy.Missing)
	testing.expect_value(t, len(o5.command), 2)

	// --rootfs keeps positional tokens as command.
	o6, ok6 := parse_run_args([]string{"--rootfs", "/tmp/base.img", "busybox:1.37", "true"})
	defer destroy_run_cli_options(&o6)
	testing.expect(t, ok6, "parse --rootfs followed by busybox:1.37")
	testing.expect_value(t, o6.has_explicit_rootfs, true)
	testing.expect_value(t, o6.has_image_ref, false)
	testing.expect_value(t, len(o6.command), 2)

	// Invalid --pull values fail cleanly.
	for bad in ([?][]string{
		{"--pull"},
		{"--pull="},
		{"--pull", "sometimes", "alpine"},
		{"--pull=invalid", "alpine"},
	}) {
		bo, bok := parse_run_args(bad)
		defer destroy_run_cli_options(&bo)
		testing.expect(t, !bok, "invalid --pull must fail")
	}
}

@(test)
test_parse_pull_images_rmi_cli_args :: proc(t: ^testing.T) {
	// pull
	p1, pok1 := parse_pull_args([]string{"alpine:3.21"})
	testing.expect(t, pok1, "parse pull alpine:3.21")
	testing.expect_value(t, p1.image_ref, "alpine:3.21")
	testing.expect_value(t, p1.platform, "linux/arm64")
	testing.expect_value(t, p1.target_os, "linux")
	testing.expect_value(t, p1.target_arch, "arm64")
	testing.expect_value(t, p1.platform_explicit, false)

	p2, pok2 := parse_pull_args([]string{"--platform", "linux/arm64", "busybox:1.37"})
	testing.expect(t, pok2, "parse pull --platform linux/arm64 busybox:1.37")
	testing.expect_value(t, p2.image_ref, "busybox:1.37")
	testing.expect_value(t, p2.platform, "linux/arm64")
	testing.expect_value(t, p2.platform_explicit, true)

	p3, pok3 := parse_pull_args([]string{"--platform=linux/arm64/v8", "ghcr.io/org/app:v1"})
	testing.expect(t, pok3, "parse pull --platform=linux/arm64/v8")
	testing.expect_value(t, p3.image_ref, "ghcr.io/org/app:v1")
	testing.expect_value(t, p3.platform, "linux/arm64")
	testing.expect_value(t, p3.target_arch, "arm64")
	testing.expect_value(t, p3.platform_explicit, true)

	p4, pok4 := parse_pull_args([]string{"-q", "alpine:3.21"})
	testing.expect(t, pok4, "parse pull -q alpine:3.21")
	testing.expect_value(t, p4.quiet, true)
	testing.expect_value(t, p4.image_ref, "alpine:3.21")

	p5, pok5 := parse_pull_args([]string{"alpine:3.21", "--quiet"})
	testing.expect(t, pok5, "parse pull alpine:3.21 --quiet")
	testing.expect_value(t, p5.quiet, true)
	testing.expect_value(t, p5.image_ref, "alpine:3.21")

	for alias in ([]string{"linux/amd64", "amd64", "x86_64", "linux/x86_64"}) {
		pa, poka := parse_pull_args([]string{"--platform", alias, "alpine:3.21"})
		testing.expectf(t, poka, "pull --platform %s must succeed", alias)
		testing.expect_value(t, pa.platform, "linux/amd64")
		testing.expect_value(t, pa.target_os, "linux")
		testing.expect_value(t, pa.target_arch, "amd64")
		testing.expect_value(t, pa.platform_explicit, true)
	}

	for bad_plat in ([]string{"linux/386", "linux/s390x", "windows/amd64", "darwin/arm64"}) {
		pb, pokb := parse_pull_args([]string{"--platform", bad_plat, "alpine:3.21"})
		testing.expectf(t, !pokb, "pull --platform %s must fail", bad_plat)
		testing.expect(t, strings.contains(pb.err_msg, "linux/arm64"), "err_msg mentions linux/arm64")
		testing.expect(t, strings.contains(pb.err_msg, "linux/amd64"), "err_msg mentions linux/amd64")
	}
	_, pok_empty := parse_pull_args([]string{})
	testing.expect(t, !pok_empty, "pull with no image must fail")
	_, pok_extra := parse_pull_args([]string{"alpine", "busybox"})
	testing.expect(t, !pok_extra, "pull with 2 images must fail")

	// images
	im1, imok1 := parse_images_args([]string{})
	defer destroy_images_cli_options(&im1)
	testing.expect(t, imok1 && !im1.quiet && !im1.no_trunc && im1.filter_repo == "", "parse empty images")

	im2, imok2 := parse_images_args([]string{"-q", "--no-trunc", "alpine"})
	defer destroy_images_cli_options(&im2)
	testing.expect(t, imok2 && im2.quiet && im2.no_trunc && im2.filter_repo == "alpine", "parse images -q --no-trunc alpine")

	im_bad, imok_bad := parse_images_args([]string{"--unknown"})
	defer destroy_images_cli_options(&im_bad)
	testing.expect(t, !imok_bad, "images unknown flag must fail")

	// rmi
	rm1, rmok1 := parse_rmi_args([]string{"-f", "alpine:3.21", "busybox:1.37"})
	defer destroy_rmi_cli_options(&rm1)
	testing.expect(t, rmok1 && rm1.force && len(rm1.refs) == 2, "parse rmi -f alpine:3.21 busybox:1.37")
	if len(rm1.refs) == 2 {
		testing.expect_value(t, rm1.refs[0], "alpine:3.21")
		testing.expect_value(t, rm1.refs[1], "busybox:1.37")
	}

	rm_empty, rmok_empty := parse_rmi_args([]string{"-f"})
	defer destroy_rmi_cli_options(&rm_empty)
	testing.expect(t, !rmok_empty, "rmi with no refs must fail")

	// OCI store dir resolution
	sd := resolve_oci_store_dir(Env_Paths{dokar_home = "/opt/dokar/"})
	defer delete(sd)
	testing.expect_value(t, sd, "/opt/dokar/oci")

	sd2 := resolve_oci_store_dir(Env_Paths{home = "/Users/alice"})
	defer delete(sd2)
	testing.expect_value(t, sd2, "/Users/alice/.local/share/dokar/oci")
}

// =============================================================================
// 2. Local Loopback Registry v2 Server + End-to-End OCI CLI Workflow Tests
// =============================================================================

@(private = "file")
CLI_Mock_Blob :: struct {
	digest: string,
	data:   []u8,
}

@(private = "file")
CLI_Mock_Registry :: struct {
	sock:        posix.FD,
	port:        int,
	manifest:    string,
	manifest_dg: string,
	blobs:       []CLI_Mock_Blob,
	pull_hits:   int,
	stop:        bool,
}

@(private = "file")
cli_sha256_digest :: proc(data: []u8, allocator := context.allocator) -> string {
	sum := hash.hash_bytes(.SHA256, data, allocator)
	defer delete(sum, allocator)
	hex_b := hex.encode(sum, allocator)
	defer delete(hex_b, allocator)
	return fmt.aprintf("sha256:%s", string(hex_b), allocator = allocator)
}

@(private = "file")
cli_append_ustar_file :: proc(tar: ^[dynamic]u8, name: string, data: []u8, mode := u32(0o644)) {
	hdr: [512]u8
	copy(hdr[0:100], transmute([]u8)name)
	write_octal :: proc(dst: []u8, v: u64) {
		n := len(dst) - 1
		dst[n] = 0
		val := v
		for i := n - 1; i >= 0; i -= 1 {
			dst[i] = u8('0' + (val & 7))
			val >>= 3
		}
	}
	write_octal(hdr[100:108], u64(mode))
	write_octal(hdr[108:116], 0)
	write_octal(hdr[116:124], 0)
	write_octal(hdr[124:136], u64(len(data)))
	write_octal(hdr[136:148], 1700000800)
	hdr[156] = '0'
	copy(hdr[257:263], transmute([]u8)string("ustar\x00"))
	hdr[263] = '0'
	hdr[264] = '0'
	for i in 148 ..< 156 {
		hdr[i] = ' '
	}
	csum: u64 = 0
	for b in hdr {
		csum += u64(b)
	}
	write_octal(hdr[148:155], csum)
	hdr[155] = ' '

	append(tar, ..hdr[:])
	if len(data) > 0 {
		append(tar, ..data)
		pad := (512 - (len(data) % 512)) % 512
		for _ in 0 ..< pad {
			append(tar, 0)
		}
	}
}

@(private = "file")
cli_send_all :: proc(fd: posix.FD, data: []u8) {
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

@(private = "file")
cli_send_http :: proc(client: posix.FD, status: string, headers: string, body: []u8) {
	hdr := fmt.tprintf("HTTP/1.1 %s\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n", status, headers, len(body))
	cli_send_all(client, transmute([]u8)hdr)
	if len(body) > 0 {
		cli_send_all(client, body)
	}
}

@(private = "file")
cli_listen_loopback :: proc() -> (fd: posix.FD, port: int, ok: bool) {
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

@(private = "file")
cli_mock_registry_thread :: proc(th: ^thread.Thread) {
	st := (^CLI_Mock_Registry)(th.data)
	buf: [4096]u8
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
		n := posix.recv(client, raw_data(buf[:]), len(buf), {})
		if n > 0 {
			req := string(buf[:n])
			line_end := strings.index(req, "\r\n")
			first_line := req if line_end < 0 else req[:line_end]
			parts := strings.split(first_line, " ", context.temp_allocator)
			path := parts[1] if len(parts) >= 2 else ""

			if strings.contains(path, "/manifests/") {
				sync.atomic_add(&st.pull_hits, 1)
				hdrs := fmt.tprintf(
					"Content-Type: %s\r\nDocker-Content-Digest: %s\r\n",
					oci.MEDIA_TYPE_OCI_MANIFEST,
					st.manifest_dg,
				)
				cli_send_http(client, "200 OK", hdrs, transmute([]u8)st.manifest)
			} else if idx := strings.index(path, "/blobs/"); idx >= 0 {
				dig := path[idx + len("/blobs/"):]
				served := false
				for b in st.blobs {
					if b.digest == dig {
						cli_send_http(client, "200 OK", "Content-Type: application/octet-stream\r\n", b.data)
						served = true
						break
					}
				}
				if !served {
					cli_send_http(client, "404 Not Found", "", nil)
				}
			} else {
				cli_send_http(client, "404 Not Found", "", nil)
			}
		}
		posix.close(client)
		free_all(context.temp_allocator)
	}
}

@(test)
test_oci_cli_e2e_pull_images_run_resolve_alpine_fastpath_and_rmi :: proc(t: ^testing.T) {
	// Build a real 2-layer image (gzip layer 0 + raw tar layer 1) with Docker Image_Config.
	l0_tar := make([dynamic]u8)
	defer delete(l0_tar)
	cli_append_ustar_file(&l0_tar, "etc/hello.txt", transmute([]u8)string("from-layer0\n"), 0o644)
	eof: [1024]u8
	append(&l0_tar, ..eof[:])

	l0_gz := make([dynamic]u8)
	defer delete(l0_gz)
	gz_err := deflate.compress_gzip(&l0_gz, l0_tar[:])
	testing.expect(t, gz_err == nil, "compress layer 0 gzip")

	l1_tar := make([dynamic]u8)
	defer delete(l1_tar)
	cli_append_ustar_file(&l1_tar, "usr/bin/app", transmute([]u8)string("#!/bin/sh\necho ok\n"), 0o755)
	append(&l1_tar, ..eof[:])

	l0_dig := cli_sha256_digest(l0_gz[:])
	defer delete(l0_dig)
	l0_diff_id := cli_sha256_digest(l0_tar[:])
	defer delete(l0_diff_id)
	l1_dig := cli_sha256_digest(l1_tar[:])
	defer delete(l1_dig)

	cfg_json := fmt.aprintf(
		`{{"architecture":"arm64","os":"linux","config":{{"Entrypoint":["/usr/bin/app","--serve"],"Cmd":["--port","8080"],"Env":["PATH=/usr/bin:/bin","APP_ENV=prod"],"WorkingDir":"/srv/app","User":"1000:2000"}},"rootfs":{{"type":"layers","diff_ids":["%s","%s"]}}}}`,
		l0_diff_id,
		l1_dig,
	)
	defer delete(cfg_json)
	cfg_bytes := transmute([]u8)cfg_json
	cfg_dig := cli_sha256_digest(cfg_bytes)
	defer delete(cfg_dig)

	manifest_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":%d}},{{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"%s","size":%d}}]}}`,
		oci.MEDIA_TYPE_OCI_MANIFEST,
		oci.MEDIA_TYPE_OCI_CONFIG,
		cfg_dig,
		len(cfg_bytes),
		l0_dig,
		len(l0_gz),
		l1_dig,
		len(l1_tar),
	)
	defer delete(manifest_json)
	manifest_dig := cli_sha256_digest(transmute([]u8)manifest_json)
	defer delete(manifest_dig)

	sock, port, listen_ok := cli_listen_loopback()
	testing.expect(t, listen_ok, "listen loopback mock registry")
	if !listen_ok {
		return
	}

	blobs := [3]CLI_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0_gz[:]},
		{digest = l1_dig, data = l1_tar[:]},
	}
	reg_state := CLI_Mock_Registry{
		sock        = sock,
		port        = port,
		manifest    = manifest_json,
		manifest_dg = manifest_dig,
		blobs       = blobs[:],
	}

	th := thread.create(cli_mock_registry_thread)
	th.data = &reg_state
	thread.start(th)
	defer {
		sync.atomic_store(&reg_state.stop, true)
		posix.close(sock)
		thread.join(th)
		thread.destroy(th)
	}

	home_dir := fmt.aprintf("/tmp/dokar_oci_cli_test_%d_%d", os.get_pid(), port)
	defer {
		os.remove_all(home_dir)
		delete(home_dir)
	}
	_ = os.make_directory_all(home_dir)

	env := Env_Paths{dokar_home = home_dir}
	store_dir := resolve_oci_store_dir(env)
	defer delete(store_dir)

	pull_opts := oci.Pull_Options{
		insecure_http         = true,
		disable_docker_config = true,
		timeout_seconds       = 15,
	}
	rootfs_opts := ext2.OCI_Build_Options{min_size_mib = 4}

	// 1. Offline fast path for `alpine` when alpine is NOT in OCI store and local alpine.img exists.
	local_alpine := fmt.aprintf("%s/%s", home_dir, DEFAULT_ROOTFS_NAME)
	defer delete(local_alpine)
	w_err := os.write_entire_file(local_alpine, transmute([]u8)string("stub-local-alpine-img"))
	testing.expect(t, w_err == nil, "create stub local alpine.img")

	alpine_opts, aok := parse_run_args([]string{"--rm", "alpine", "true"})
	defer destroy_run_cli_options(&alpine_opts)
	testing.expect(t, aok && alpine_opts.has_image_ref && alpine_opts.image_ref == "alpine", "parse alpine true")

	fast_target, fast_ok := resolve_oci_run_target(alpine_opts, env, pull_opts, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&fast_target)
	testing.expect(t, fast_ok, "offline alpine fast path must succeed")
	testing.expect(t, fast_target.used_local_fast, "must take local alpine.img fast path")
	testing.expect_value(t, fast_target.rootfs_path, local_alpine)
	testing.expect_value(t, sync.atomic_load(&reg_state.pull_hits), 0)

	// 2. --pull=never for uncached non-alpine image fails with actionable hint.
	ref_v1 := fmt.aprintf("127.0.0.1:%d/demo/svc:v1", port)
	defer delete(ref_v1)

	never_opts, nok := parse_run_args([]string{"--pull=never", ref_v1})
	defer destroy_run_cli_options(&never_opts)
	testing.expect(t, nok, "parse --pull=never ref_v1")
	never_target, never_ok := resolve_oci_run_target(never_opts, env, pull_opts, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&never_target)
	testing.expect(t, !never_ok, "--pull=never on missing image must fail")
	testing.expect_value(t, never_target.exit_code, 1)
	testing.expect(t, strings.contains(never_target.err_hint, "dokar pull"), "hint should suggest dokar pull")

	// 3. pull_and_materialize (simulating `dokar pull`) pulls + builds cached ext2 rootfs.
	store, serr := oci.store_open(store_dir)
	testing.expectf(t, serr == .None, "store_open failed: %v", serr)
	defer oci.store_close(&store)

	pulled, rres, perr := pull_and_materialize(&store, ref_v1, pull_opts, rootfs_opts)
	testing.expectf(t, perr == .None, "pull_and_materialize failed: %v", perr)
	if perr != .None {
		return
	}
	defer oci.pulled_image_destroy(&pulled)
	defer oci.rootfs_result_destroy(&rres)
	testing.expect(t, !rres.cache_hit, "first pull must build rootfs")
	testing.expect(t, os.is_file(rres.path), "cached rootfs .img must exist")
	hits_after_pull := sync.atomic_load(&reg_state.pull_hits)
	testing.expect(t, hits_after_pull >= 1, "registry received pull")

	// 4. `dokar images` formatting: table, -q, --no-trunc, and repository filter.
	summaries := oci.list_images(&store)
	defer oci.image_summaries_destroy(summaries)
	testing.expect_value(t, len(summaries), 1)

	tbl := format_images_output(summaries, Images_CLI_Options{})
	defer delete(tbl)
	testing.expect(t, strings.contains(tbl, "REPOSITORY"), "header has REPOSITORY")
	testing.expect(t, strings.contains(tbl, "IMAGE ID"), "header has IMAGE ID")
	testing.expect(t, strings.contains(tbl, "demo/svc"), "table shows repo")
	testing.expect(t, strings.contains(tbl, "v1"), "table shows tag")
	short_id := format_image_id(manifest_dig, false)
	testing.expect_value(t, len(short_id), 12)
	testing.expect(t, strings.contains(tbl, short_id), "table shows 12-char sha256 hex ID")

	q_out := format_images_output(summaries, Images_CLI_Options{quiet = true})
	defer delete(q_out)
	testing.expect_value(t, strings.trim_space(q_out), short_id)

	nt_out := format_images_output(summaries, Images_CLI_Options{quiet = true, no_trunc = true})
	defer delete(nt_out)
	testing.expect_value(t, strings.trim_space(nt_out), manifest_dig)

	filt_miss := format_images_output(summaries, Images_CLI_Options{quiet = true, filter_repo = "nonexistent"})
	defer delete(filt_miss)
	testing.expect_value(t, filt_miss, "")

	// 5. resolve_oci_run_target with --pull=missing hits local cache (0 extra registry hits)
	//    and merges Docker Image_Config (Entrypoint+Cmd, Env, WorkingDir, numeric User).
	run_opts1, rok1 := parse_run_args([]string{"-e", "APP_ENV=staging", "-e", "EXTRA=1", ref_v1})
	defer destroy_run_cli_options(&run_opts1)
	testing.expect(t, rok1, "parse run with env overrides")

	t1, t1_ok := resolve_oci_run_target(run_opts1, env, pull_opts, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&t1)
	testing.expect(t, t1_ok, "resolve_oci_run_target cache hit must succeed")
	testing.expect(t, !t1.used_local_fast, "must use OCI store")
	testing.expect(t, !t1.pulled_now, "must not re-pull on --pull=missing cache hit")
	testing.expect(t, t1.rootfs_hit, "must hit materialized rootfs cache")
	testing.expect_value(t, sync.atomic_load(&reg_state.pull_hits), hits_after_pull)
	testing.expect_value(t, t1.rootfs_path, rres.path)
	testing.expect_value(t, t1.resolved_exec.workdir, "/srv/app")
	testing.expect_value(t, t1.has_uid, true)
	testing.expect_value(t, t1.uid, u32(1000))
	testing.expect_value(t, t1.has_gid, true)
	testing.expect_value(t, t1.gid, u32(2000))
	testing.expect_value(t, len(t1.resolved_exec.argv), 4)
	if len(t1.resolved_exec.argv) == 4 {
		testing.expect_value(t, t1.resolved_exec.argv[0], "/usr/bin/app")
		testing.expect_value(t, t1.resolved_exec.argv[1], "--serve")
		testing.expect_value(t, t1.resolved_exec.argv[2], "--port")
		testing.expect_value(t, t1.resolved_exec.argv[3], "8080")
	}
	// APP_ENV replaced in place, EXTRA appended.
	testing.expect_value(t, len(t1.resolved_exec.env), 3)
	if len(t1.resolved_exec.env) == 3 {
		testing.expect_value(t, t1.resolved_exec.env[0], "PATH=/usr/bin:/bin")
		testing.expect_value(t, t1.resolved_exec.env[1], "APP_ENV=staging")
		testing.expect_value(t, t1.resolved_exec.env[2], "EXTRA=1")
	}

	// 6. --entrypoint override clears image Cmd and --pull=always re-contacts registry.
	run_opts2, rok2 := parse_run_args([]string{"--pull=always", "--entrypoint", "/bin/sh", "-w", "/tmp", "-u", "0", ref_v1, "-c", "id"})
	defer destroy_run_cli_options(&run_opts2)
	testing.expect(t, rok2, "parse run with --pull=always and --entrypoint")

	t2, t2_ok := resolve_oci_run_target(run_opts2, env, pull_opts, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&t2)
	testing.expect(t, t2_ok, "resolve_oci_run_target --pull=always must succeed")
	testing.expect(t, t2.pulled_now, "--pull=always must contact registry")
	testing.expect(t, sync.atomic_load(&reg_state.pull_hits) > hits_after_pull, "registry hit count increased")
	testing.expect_value(t, t2.resolved_exec.workdir, "/tmp")
	testing.expect_value(t, t2.has_uid, true)
	testing.expect_value(t, t2.uid, u32(0))
	testing.expect_value(t, len(t2.resolved_exec.argv), 3)
	if len(t2.resolved_exec.argv) == 3 {
		testing.expect_value(t, t2.resolved_exec.argv[0], "/bin/sh")
		testing.expect_value(t, t2.resolved_exec.argv[1], "-c")
		testing.expect_value(t, t2.resolved_exec.argv[2], "id")
	}

	// 7. `dokar rmi` removes image, prunes blobs & cached rootfs .img, and reports missing image cleanly (both without and with -f).
	outcomes, rm_code := remove_images_from_store(&store, []string{ref_v1, "127.0.0.1:9/nope:latest"}, false)
	defer destroy_rmi_outcomes(outcomes)
	testing.expect_value(t, rm_code, 1) // 1 missing image -> exit 1
	testing.expect_value(t, len(outcomes), 2)
	if len(outcomes) == 2 {
		testing.expect(t, outcomes[0].removed, "ref_v1 removed")
		testing.expect(t, outcomes[0].rootfs_removed, "cached rootfs .img pruned")
		testing.expect(t, outcomes[0].blobs_removed >= 2, "unreferenced blobs pruned")
		testing.expect(t, !outcomes[1].removed && outcomes[1].err == .Image_Not_Cached, "missing ref reported")
	}
	testing.expect(t, !os.is_file(rres.path), "cached rootfs .img deleted from disk")

	outcomes_f, rm_code_f := remove_images_from_store(&store, []string{"127.0.0.1:9/nope:latest"}, true)
	defer destroy_rmi_outcomes(outcomes_f)
	testing.expect_value(t, rm_code_f, 1)
	testing.expect_value(t, len(outcomes_f), 1)
	if len(outcomes_f) == 1 {
		testing.expect(t, !outcomes_f[0].removed && outcomes_f[0].err == .Image_Not_Cached, "rmi -f still reports missing ref cleanly")
	}
}

// =============================================================================
// 3. Alpine OCI Store Precedence Over Local alpine.img + Non-Numeric User Handling
// =============================================================================

@(private = "file")
InMem_Registry :: struct {
	manifest:    string,
	manifest_dg: string,
	blobs:       []CLI_Mock_Blob,
}

@(private = "file")
inmem_http_request :: proc(
	user_data: rawptr,
	req: oci.HTTP_Request,
	allocator := context.allocator,
) -> (
	resp: oci.HTTP_Response,
	err: oci.HTTP_Error,
) {
	st := (^InMem_Registry)(user_data)
	resp.headers = make([dynamic]oci.HTTP_Header, 0, 2, allocator)
	resp.body = make([dynamic]u8, 0, 0, allocator)
	resp.final_url = strings.clone(req.url, allocator)

	if strings.contains(req.url, "/manifests/") {
		resp.status_code = 200
		append(&resp.headers, oci.HTTP_Header{
			name  = strings.clone("Content-Type", allocator),
			value = strings.clone(oci.MEDIA_TYPE_OCI_MANIFEST, allocator),
		})
		append(&resp.body, ..transmute([]u8)st.manifest)
		return resp, .None
	}
	resp.status_code = 404
	return resp, .None
}

@(private = "file")
inmem_http_download :: proc(
	user_data: rawptr,
	req: oci.HTTP_Request,
	dest_path: string,
	allocator := context.allocator,
) -> (
	res: oci.HTTP_Download_Result,
	err: oci.HTTP_Error,
) {
	st := (^InMem_Registry)(user_data)
	res.headers = make([dynamic]oci.HTTP_Header, 0, 1, allocator)
	res.final_url = strings.clone(req.url, allocator)

	if idx := strings.index(req.url, "/blobs/"); idx >= 0 {
		dig := req.url[idx + len("/blobs/"):]
		for b in st.blobs {
			if b.digest == dig {
				if werr := os.write_entire_file(dest_path, b.data); werr != nil {
					return res, .File_Write_Failed
				}
				sum := hash.hash_bytes(.SHA256, b.data, allocator)
				defer delete(sum, allocator)
				hex_b := hex.encode(sum, allocator)
				res.status_code = 200
				res.bytes_written = u64(len(b.data))
				res.sha256_hex = string(hex_b)
				return res, .None
			}
		}
	}
	res.status_code = 404
	return res, .None
}

@(test)
test_oci_alpine_store_precedence_and_nonnumeric_user_handling :: proc(t: ^testing.T) {
	l0 := make([dynamic]u8)
	defer delete(l0)
	cli_append_ustar_file(&l0, "etc/alpine-release", transmute([]u8)string("3.21.0\n"), 0o644)
	eof: [1024]u8
	append(&l0, ..eof[:])
	l0_dig := cli_sha256_digest(l0[:])
	defer delete(l0_dig)

	// Non-numeric User ("nobody") must be ignored cleanly without failing uid/gid parsing.
	cfg_json := fmt.aprintf(
		`{{"architecture":"arm64","os":"linux","config":{{"Cmd":["/bin/sh"],"Env":["PATH=/bin"],"WorkingDir":"","User":"nobody"}},"rootfs":{{"type":"layers","diff_ids":["%s"]}}}}`,
		l0_dig,
	)
	defer delete(cfg_json)
	cfg_bytes := transmute([]u8)cfg_json
	cfg_dig := cli_sha256_digest(cfg_bytes)
	defer delete(cfg_dig)

	man_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"%s","size":%d}}]}}`,
		oci.MEDIA_TYPE_OCI_MANIFEST,
		oci.MEDIA_TYPE_OCI_CONFIG,
		cfg_dig,
		len(cfg_bytes),
		l0_dig,
		len(l0),
	)
	defer delete(man_json)
	man_dig := cli_sha256_digest(transmute([]u8)man_json)
	defer delete(man_dig)

	blobs := [2]CLI_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0[:]},
	}
	reg := InMem_Registry{manifest = man_json, manifest_dg = man_dig, blobs = blobs[:]}

	home_dir := fmt.aprintf("/tmp/dokar_oci_alpine_prec_%d", os.get_pid())
	defer {
		os.remove_all(home_dir)
		delete(home_dir)
	}
	_ = os.make_directory_all(home_dir)
	env := Env_Paths{dokar_home = home_dir}

	// Create local alpine.img alongside OCI store.
	local_alpine := fmt.aprintf("%s/%s", home_dir, DEFAULT_ROOTFS_NAME)
	defer delete(local_alpine)
	_ = os.write_entire_file(local_alpine, transmute([]u8)string("local-alpine"))

	// Pull `alpine:latest` into the OCI store via mock client.
	store_dir := resolve_oci_store_dir(env)
	defer delete(store_dir)
	store, serr := oci.store_open(store_dir)
	testing.expect(t, serr == .None, "store_open")
	defer oci.store_close(&store)

	pull_opts := oci.Pull_Options{
		client = oci.HTTP_Client{
			user_data        = &reg,
			request          = inmem_http_request,
			download_to_file = inmem_http_download,
		},
		disable_docker_config = true,
	}
	rootfs_opts := ext2.OCI_Build_Options{min_size_mib = 4}

	pulled, rres, perr := pull_and_materialize(&store, "alpine:latest", pull_opts, rootfs_opts)
	testing.expectf(t, perr == .None, "pull alpine:latest via mock client: %v", perr)
	if perr != .None {
		return
	}
	defer oci.pulled_image_destroy(&pulled)
	defer oci.rootfs_result_destroy(&rres)

	// Now `dokar run alpine` must prefer the OCI store entry over local alpine.img!
	run_opts, rok := parse_run_args([]string{"--rm", "alpine"})
	defer destroy_run_cli_options(&run_opts)
	testing.expect(t, rok, "parse alpine")

	target, tok := resolve_oci_run_target(run_opts, env, pull_opts, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&target)
	testing.expect(t, tok, "resolve alpine from OCI store")
	testing.expect(t, !target.used_local_fast, "OCI store must take precedence over local alpine.img when present")
	testing.expect(t, !target.pulled_now, "must hit local OCI store without re-pulling")
	testing.expect(t, target.rootfs_hit, "must hit materialized rootfs cache")
	testing.expect_value(t, target.rootfs_path, rres.path)
	testing.expect_value(t, target.resolved_exec.workdir, "/")
	testing.expect_value(t, target.has_uid, false)
	testing.expect_value(t, target.has_gid, false)
}

// =============================================================================
// 4. Progress Formatting, TTY vs Non-TTY Throttling, and Run Auto-Pull Tests
// =============================================================================

@(test)
test_progress_formatting_and_tty_vs_pipe_rendering :: proc(t: ^testing.T) {
	buf: [64]u8

	// Byte formatting.
	testing.expect_value(t, format_progress_bytes(buf[:], 0), "0 B")
	testing.expect_value(t, format_progress_bytes(buf[:], 999), "999 B")
	testing.expect_value(t, format_progress_bytes(buf[:], 1_500), "1.5 KB")
	testing.expect_value(t, format_progress_bytes(buf[:], 14_200_000), "14.2 MB")
	testing.expect_value(t, format_progress_bytes(buf[:], 1_250_000_000), "1.25 GB")

	// Speed formatting.
	testing.expect_value(t, format_progress_speed(buf[:], 0), "0 B/s")
	testing.expect_value(t, format_progress_speed(buf[:], 512), "512 B/s")
	testing.expect_value(t, format_progress_speed(buf[:], 125_500), "125.5 KB/s")
	testing.expect_value(t, format_progress_speed(buf[:], 18_400_000), "18.4 MB/s")
	testing.expect_value(t, format_progress_speed(buf[:], 1_200_000_000), "1.20 GB/s")

	// Percentage clamping & unknown total.
	testing.expect_value(t, calc_progress_percent(10, 0), -1)
	testing.expect_value(t, calc_progress_percent(0, 100), 0)
	testing.expect_value(t, calc_progress_percent(29, 100), 29)
	testing.expect_value(t, calc_progress_percent(150, 100), 100)

	// Short digest & progress bar.
	testing.expect_value(t, format_short_digest("sha256:abcdef0123456789ffff"), "abcdef012345")
	testing.expect_value(t, format_short_digest("deadbeef"), "deadbeef")
	testing.expect_value(t, format_progress_bar(buf[:], 0, 10), "[          ]")
	testing.expect_value(t, format_progress_bar(buf[:], 50, 10), "[====>     ]")
	testing.expect_value(t, format_progress_bar(buf[:], 100, 10), "[==========]")

	Sink :: struct {
		out:    [dynamic]u8,
		now_ns: i64,
	}
	sink_write :: proc(user_data: rawptr, data: []u8) {
		s := (^Sink)(user_data)
		append(&s.out, ..data)
	}
	sink_clock :: proc(user_data: rawptr) -> i64 {
		return (^Sink)(user_data).now_ns
	}

	// 1. Non-TTY (piped) mode: clean newline-delimited lines, ZERO \r and ZERO ANSI escapes.
	{
		sink := Sink{out = make([dynamic]u8), now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = false,
			last_emit_pct  = -1,
			write_fn       = sink_write,
			write_userdata = &sink,
			clock_fn       = sink_clock,
			clock_userdata = &sink,
		}

		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Image_Not_Found_Locally, ref_input = "alpine:3.21"})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Pull_Start, ref_input = "alpine:3.21", canonical_ref = "registry-1.docker.io/library/alpine:3.21"})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Resolving, detail = "manifest"})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Authenticating})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Resolved, digest = "sha256:1111222233334444", total = 2, bytes_total = 48_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Cached, blob_kind = .Layer, digest = "sha256:aaaa1111bbbb2222", index = 0, total = 2, bytes_done = 3_400_000, bytes_total = 3_400_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_total = 48_000_000})

		// Rapid tiny tick (5% at +10ms) should be throttled out in pipe mode.
		sink.now_ns += 10_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 2_400_000, bytes_total = 48_000_000})
		// Crossing >=10% at +1s should emit with speed.
		sink.now_ns += 1_000_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 14_400_000, bytes_total = 48_000_000})
		sink.now_ns += 1_000_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Verified, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 48_000_000, bytes_total = 48_000_000, done = true})

		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Rootfs_Decompress_Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Rootfs_Extract_Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, entries_done = 120, bytes_done = 1000, bytes_total = 1000, done = true})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Rootfs_Build_Ext2, image_size_mib = 32, entries_total = 126})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Rootfs_Build_Ext2, image_size_mib = 32, entries_done = 126, entries_total = 126, done = true})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Rootfs_Write_Start, bytes_total = 33_554_432})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Rootfs_Write_Done, bytes_done = 33_554_432, bytes_total = 33_554_432, done = true})
		progress_reporter_finish(&rep)

		out_str := string(sink.out[:])
		testing.expect(t, !strings.contains(out_str, "\r"), "pipe mode must emit zero CR bytes")
		testing.expect(t, !strings.contains(out_str, "\x1b"), "pipe mode must emit zero ANSI escapes")
		testing.expect(t, strings.contains(out_str, "Unable to find image 'alpine:3.21' locally\n"), "missing image notice")
		testing.expect(t, strings.contains(out_str, "Pulling alpine:3.21 (registry-1.docker.io/library/alpine:3.21)...\n"), "pull start line")
		testing.expect(t, strings.contains(out_str, "Authenticating with registry...\n"), "auth line")
		testing.expect(t, strings.contains(out_str, "Layer 1/2 aaaa1111bbbb  Already exists (3.4 MB)\n"), "cached layer line")
		testing.expect(t, !strings.contains(out_str, "2.4 MB / 48.0 MB"), "5% rapid tick should be throttled out")
		testing.expect(t, strings.contains(out_str, "Layer 2/2 cccc3333dddd  14.4 MB / 48.0 MB  30%"), "30% progress line emitted")
		testing.expect(t, strings.contains(out_str, "SHA-256 verified\n"), "verified line")
		testing.expect(t, strings.contains(out_str, "Extracted layer 2/2 (cccc3333dddd)  120 entries\n"), "extracted line")
		testing.expect(t, strings.contains(out_str, "Built ext2 rootfs (32 MiB, 126 entries)\n"), "built ext2 line")
		testing.expect(t, strings.contains(out_str, "Wrote rootfs cache (33.6 MB)\n"), "wrote rootfs line")
	}

	// 2. TTY mode: uses in-place \r\x1b[2K updates with progress bar, throttled to ~75ms, closes cleanly.
	{
		sink := Sink{out = make([dynamic]u8), now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = true,
			last_emit_pct  = -1,
			write_fn       = sink_write,
			write_userdata = &sink,
			clock_fn       = sink_clock,
			clock_userdata = &sink,
		}

		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 0, total = 1, bytes_total = 10_000_000})
		sink.now_ns += 20_000_000 // 20ms < 75ms => throttled
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 0, total = 1, bytes_done = 1_000_000, bytes_total = 10_000_000})
		sink.now_ns += 80_000_000 // +80ms => total 100ms >= 75ms => emitted with bar & speed
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 0, total = 1, bytes_done = 5_000_000, bytes_total = 10_000_000})
		testing.expect(t, rep.has_open_tty_line, "TTY line should remain open during active download")
		progress_reporter_finish(&rep)
		testing.expect(t, !rep.has_open_tty_line, "finish must close open TTY line")

		out_str := string(sink.out[:])
		testing.expect(t, strings.contains(out_str, "\r\x1b[2K"), "TTY mode uses ANSI clear-line")
		testing.expect(t, !strings.contains(out_str, "1.0 MB / 10.0 MB"), "20ms tick throttled in TTY mode")
		testing.expect(t, strings.contains(out_str, "5.0 MB / 10.0 MB  50%"), "100ms tick emitted in TTY mode")
		testing.expect(t, strings.contains(out_str, "[=========>          ]"), "TTY mode includes progress bar")
		testing.expect(t, strings.has_suffix(out_str, "\n"), "finish ends with newline")
	}

	// 3. Quiet mode emits zero bytes.
	{
		sink := Sink{out = make([dynamic]u8), now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = false,
			quiet          = true,
			last_emit_pct  = -1,
			write_fn       = sink_write,
			write_userdata = &sink,
		}
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Pull_Start, ref_input = "alpine"})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Verified, blob_kind = .Layer, bytes_done = 1024})
		progress_reporter_finish(&rep)
		testing.expect_value(t, len(sink.out), 0)
	}

	// 4. Structured NDJSON mode: emits valid newline-delimited JSON with manifest_layer,
	//    throttled ~75ms download progress, blob_verifying, rootfs phases, and pull_complete.
	{
		sink := Sink{out = make([dynamic]u8), now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = false,
			json_mode      = true,
			last_emit_pct  = -1,
			write_fn       = sink_write,
			write_userdata = &sink,
			clock_fn       = sink_clock,
			clock_userdata = &sink,
		}

		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Pull_Start, ref_input = "python:latest", canonical_ref = "registry-1.docker.io/library/python:latest", detail = "registry-1.docker.io"})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Resolved, digest = "sha256:1111222233334444", total = 2, bytes_total = 51_400_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Layer, blob_kind = .Layer, digest = "sha256:aaaa1111bbbb2222", index = 0, total = 2, bytes_total = 3_400_000, cached = true})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Layer, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_total = 48_000_000, cached = false})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Cached, blob_kind = .Layer, digest = "sha256:aaaa1111bbbb2222", index = 0, total = 2, bytes_done = 3_400_000, bytes_total = 3_400_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_total = 48_000_000})
		// 20ms < 75ms -> throttled
		sink.now_ns += 20_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 2_000_000, bytes_total = 48_000_000})
		// +80ms => 100ms >= 75ms -> emitted with speed_bps
		sink.now_ns += 80_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 10_000_000, bytes_total = 48_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Verifying, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 48_000_000, bytes_total = 48_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Verified, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 48_000_000, bytes_total = 48_000_000, done = true})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Rootfs_Write_Done, digest = "sha256:1111222233334444", bytes_done = 64_000_000, bytes_total = 64_000_000, done = true})
		progress_reporter_emit_pull_complete(&rep, "registry-1.docker.io/library/python:latest", "sha256:1111222233334444", 2, 64_000_000, false)
		progress_reporter_finish(&rep)

		out_str := string(sink.out[:])
		testing.expect(t, !strings.contains(out_str, "\r"), "JSON mode must emit zero CR bytes")
		testing.expect(t, !strings.contains(out_str, "\x1b"), "JSON mode must emit zero ANSI escapes")
		testing.expect(t, strings.contains(out_str, `{"event":"manifest_layer","index":0,"total":2,"digest":"sha256:aaaa1111bbbb2222","bytes_total":3400000,"cached":true}`), "manifest_layer cached=true")
		testing.expect(t, strings.contains(out_str, `{"event":"manifest_layer","index":1,"total":2,"digest":"sha256:cccc3333dddd4444","bytes_total":48000000,"cached":false}`), "manifest_layer cached=false")
		testing.expect(t, !strings.contains(out_str, `"bytes_done":2000000`), "20ms tick throttled in JSON mode")
		testing.expect(t, strings.contains(out_str, `"event":"blob_download_progress"`), "100ms tick emitted in JSON mode")
		testing.expect(t, strings.contains(out_str, `"bytes_done":10000000`), "10MB progress bytes present")
		testing.expect(t, strings.contains(out_str, `"event":"blob_verifying"`), "blob_verifying emitted")
		testing.expect(t, strings.contains(out_str, `"event":"pull_complete"`), "pull_complete emitted")
	}

	// 5. CLI flag parsing for --progress on pull and run.
	{
		popts, pok := parse_pull_args([]string{"--progress=json", "python:latest"})
		testing.expect(t, pok, "parse_pull_args --progress=json")
		testing.expect(t, popts.has_progress_mode, "has_progress_mode")
		testing.expect_value(t, popts.progress_mode, Progress_Mode.JSON)

		ropts, rok := parse_run_args([]string{"-d", "--progress", "json", "alpine:3.21", "true"})
		defer destroy_run_cli_options(&ropts)
		testing.expect(t, rok, "parse_run_args --progress json")
		testing.expect(t, ropts.has_progress_mode, "run has_progress_mode")
		testing.expect_value(t, ropts.progress_mode, Progress_Mode.JSON)

		_, bad_pok := parse_pull_args([]string{"--progress=bogus", "alpine"})
		testing.expect(t, !bad_pok, "invalid --progress rejected on pull")
		bad_ropts, bad_rok := parse_run_args([]string{"--progress=bogus", "alpine"})
		defer destroy_run_cli_options(&bad_ropts)
		testing.expect(t, !bad_rok, "invalid --progress rejected on run")
	}
}

@(test)
test_resolve_oci_run_target_progress_miss_vs_cache_hit :: proc(t: ^testing.T) {
	l0 := make([dynamic]u8)
	defer delete(l0)
	cli_append_ustar_file(&l0, "etc/hello.txt", transmute([]u8)string("hi\n"), 0o644)
	eof: [1024]u8
	append(&l0, ..eof[:])

	cfg_json := `{"architecture":"arm64","os":"linux","config":{"Cmd":["/bin/sh"]}}`
	cfg_bytes := transmute([]u8)cfg_json
	cfg_dig := cli_sha256_digest(cfg_bytes)
	defer delete(cfg_dig)
	l0_dig := cli_sha256_digest(l0[:])
	defer delete(l0_dig)

	man_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","size":%d,"digest":"%s"}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar","size":%d,"digest":"%s"}}]}}`,
		oci.MEDIA_TYPE_OCI_MANIFEST,
		oci.MEDIA_TYPE_OCI_CONFIG,
		len(cfg_bytes),
		cfg_dig,
		len(l0),
		l0_dig,
	)
	defer delete(man_json)
	man_dig := cli_sha256_digest(transmute([]u8)man_json)
	defer delete(man_dig)

	blobs := [?]CLI_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0[:]},
	}
	reg := InMem_Registry{manifest = man_json, manifest_dg = man_dig, blobs = blobs[:]}

	home_dir := fmt.aprintf("/tmp/dokar_oci_run_prog_%d", os.get_pid())
	defer {
		os.remove_all(home_dir)
		delete(home_dir)
	}
	_ = os.make_directory_all(home_dir)
	env := Env_Paths{dokar_home = home_dir}

	out := make([dynamic]u8)
	defer delete(out)
	write_buf :: proc(user_data: rawptr, data: []u8) {
		append((^[dynamic]u8)(user_data), ..data)
	}
	rep := Progress_Reporter{
		is_tty         = false,
		last_emit_pct  = -1,
		write_fn       = write_buf,
		write_userdata = &out,
	}

	pull_opts := oci.Pull_Options{
		client = oci.HTTP_Client{
			user_data        = &reg,
			request          = inmem_http_request,
			download_to_file = inmem_http_download,
		},
		disable_docker_config = true,
		progress_cb           = progress_reporter_callback,
		progress_userdata     = &rep,
	}
	rootfs_opts := ext2.OCI_Build_Options{min_size_mib = 4}

	run_opts, rok := parse_run_args([]string{"--rm", "busybox:1.37", "echo", "hello"})
	defer destroy_run_cli_options(&run_opts)
	testing.expect(t, rok, "parse run args")

	// 1. Cold run: must report missing locally + pull + rootfs phases.
	t1, ok1 := resolve_oci_run_target(run_opts, env, pull_opts, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&t1)
	testing.expect(t, ok1, "cold resolve_oci_run_target must succeed")
	out1 := string(out[:])
	testing.expect(t, strings.contains(out1, "Unable to find image 'busybox:1.37' locally\n"), "auto-pull missing notice")
	testing.expect(t, strings.contains(out1, "Pulling busybox:1.37"), "auto-pull start")
	testing.expect(t, strings.contains(out1, "SHA-256 verified"), "auto-pull layer verified")
	testing.expect(t, strings.contains(out1, "Wrote rootfs cache"), "auto-pull rootfs written")

	// 2. Warm cached run: must emit ZERO bytes of progress output!
	clear(&out)
	t2, ok2 := resolve_oci_run_target(run_opts, env, pull_opts, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&t2)
	testing.expect(t, ok2, "warm resolve_oci_run_target must succeed")
	testing.expect(t, !t2.pulled_now && t2.rootfs_hit, "warm run hits image and rootfs cache")
	testing.expect_value(t, len(out), 0)
}

@(test)
test_progress_concurrent_interleaved_layers_json_plain_and_tty :: proc(t: ^testing.T) {
	Sink :: struct {
		out:    [dynamic]u8,
		now_ns: i64,
	}
	sink_write :: proc(user_data: rawptr, data: []u8) {
		s := (^Sink)(user_data)
		append(&s.out, ..data)
	}
	sink_clock :: proc(user_data: rawptr) -> i64 {
		return (^Sink)(user_data).now_ns
	}

	d0 :: "sha256:0000111122223333444455556666777788889999aaaabbbbccccddddeeee0000"
	d1 :: "sha256:111122223333444455556666777788889999aaaabbbbccccddddeeeeffff1111"
	d2 :: "sha256:22223333444455556666777788889999aaaabbbbccccddddeeeeffff00002222"

	// 1. JSON mode: interleaved concurrent layers have independent throttle windows & speeds.
	{
		sink := Sink{out = make([dynamic]u8), now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = false,
			json_mode      = true,
			last_emit_pct  = -1,
			write_fn       = sink_write,
			write_userdata = &sink,
			clock_fn       = sink_clock,
			clock_userdata = &sink,
		}

		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Resolved, digest = d0, total = 3, bytes_total = 30_000_000})
		// Layer 0 and Layer 1 start at t = 1.0s.
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = d0, index = 0, total = 3, bytes_total = 10_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = d1, index = 1, total = 3, bytes_total = 10_000_000})

		// At t = 1.5s, Layer 2 starts (500ms later than Layer 0).
		sink.now_ns += 500_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = d2, index = 2, total = 3, bytes_total = 10_000_000})

		// At t = 2.0s: Layer 0 has elapsed 1.0s (4 MB -> 4_000_000 B/s).
		// Layer 1 ticks 5ms later (t = 2.005s) — must NOT be starved by Layer 0's emit!
		// Layer 2 ticks 5ms later (t = 2.010s, elapsed 0.510s -> ~3_921_568 B/s) — must NOT be starved either!
		sink.now_ns = 2_000_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d0, index = 0, total = 3, bytes_done = 4_000_000, bytes_total = 10_000_000})
		sink.now_ns = 2_005_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d1, index = 1, total = 3, bytes_done = 3_000_000, bytes_total = 10_000_000})
		sink.now_ns = 2_010_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d2, index = 2, total = 3, bytes_done = 2_000_000, bytes_total = 10_000_000})

		// A rapid +20ms tick on Layer 0 MUST still be throttled independently.
		sink.now_ns = 2_020_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d0, index = 0, total = 3, bytes_done = 4_500_000, bytes_total = 10_000_000})

		out_str := string(sink.out[:])
		testing.expect(t, !strings.contains(out_str, "\r"), "JSON mode zero CR")
		testing.expect(t, !strings.contains(out_str, "\x1b"), "JSON mode zero ANSI")
		// Layer 0 exact speed: 4MB / 1.0s = 4000000 (not corrupted by Layer 2 starting at 1.5s!).
		testing.expect(t, strings.contains(out_str, `"index":0,"total":3,"digest":"` + d0 + `","bytes_done":4000000,"bytes_total":10000000,"speed_bps":4000000`), "layer 0 independent speed")
		testing.expect(t, strings.contains(out_str, `"index":1,"total":3,"digest":"` + d1 + `","bytes_done":3000000`), "layer 1 not starved by layer 0")
		testing.expect(t, strings.contains(out_str, `"index":2,"total":3,"digest":"` + d2 + `","bytes_done":2000000`), "layer 2 not starved by layer 1")
		testing.expect(t, !strings.contains(out_str, `"bytes_done":4500000`), "layer 0 20ms rapid tick still throttled")
	}

	// 2. Plain/piped mode: interleaved 10% crossings across concurrent layers do not block each other.
	{
		sink := Sink{out = make([dynamic]u8), now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = false,
			json_mode      = false,
			last_emit_pct  = -1,
			write_fn       = sink_write,
			write_userdata = &sink,
			clock_fn       = sink_clock,
			clock_userdata = &sink,
		}

		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Resolved, digest = d0, total = 2, bytes_total = 20_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = d0, index = 0, total = 2, bytes_total = 10_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = d1, index = 1, total = 2, bytes_total = 10_000_000})

		// Layer 0 reaches 50%, then Layer 1 reaches 20% 10ms later — both must emit!
		sink.now_ns += 500_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d0, index = 0, total = 2, bytes_done = 5_000_000, bytes_total = 10_000_000})
		sink.now_ns += 10_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d1, index = 1, total = 2, bytes_done = 2_000_000, bytes_total = 10_000_000})

		out_str := string(sink.out[:])
		testing.expect(t, !strings.contains(out_str, "\r"), "plain mode zero CR")
		testing.expect(t, !strings.contains(out_str, "\x1b"), "plain mode zero ANSI")
		testing.expect(t, strings.contains(out_str, "Layer 1/2 000011112222  5.0 MB / 10.0 MB  50%"), "layer 0 emitted 50%")
		testing.expect(t, strings.contains(out_str, "Layer 2/2 111122223333  2.0 MB / 10.0 MB  20%"), "layer 1 emitted 20% despite layer 0 already at 50%")
	}

	// 3. TTY mode: concurrent layers render a clean aggregate progress line instead of flickering overwrites.
	{
		sink := Sink{out = make([dynamic]u8), now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = true,
			json_mode      = false,
			last_emit_pct  = -1,
			write_fn       = sink_write,
			write_userdata = &sink,
			clock_fn       = sink_clock,
			clock_userdata = &sink,
		}

		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Resolved, digest = d0, total = 2, bytes_total = 20_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = d0, index = 0, total = 2, bytes_total = 10_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Start, blob_kind = .Layer, digest = d1, index = 1, total = 2, bytes_total = 10_000_000})

		// Advance 100ms and update both layers: 5 MB + 3 MB = 8 MB / 20 MB = 40%.
		sink.now_ns += 100_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d0, index = 0, total = 2, bytes_done = 5_000_000, bytes_total = 10_000_000})
		sink.now_ns += 100_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Download_Progress, blob_kind = .Layer, digest = d1, index = 1, total = 2, bytes_done = 3_000_000, bytes_total = 10_000_000})

		// Layer 0 finishes -> permanent verified line; Layer 1 finishes -> permanent verified line.
		sink.now_ns += 100_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Verified, blob_kind = .Layer, digest = d0, index = 0, total = 2, bytes_done = 10_000_000, bytes_total = 10_000_000, done = true})
		sink.now_ns += 100_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Verified, blob_kind = .Layer, digest = d1, index = 1, total = 2, bytes_done = 10_000_000, bytes_total = 10_000_000, done = true})
		progress_reporter_finish(&rep)

		out_str := string(sink.out[:])
		testing.expect(t, strings.contains(out_str, "Downloading 2 layers (0/2)"), "TTY switches to clean aggregate multi-layer status")
		testing.expect(t, strings.contains(out_str, "8.0 MB / 20.0 MB  40%"), "TTY aggregate bytes sum both concurrent layers")
		testing.expect(t, strings.contains(out_str, "Layer 1/2 000011112222") && strings.contains(out_str, "SHA-256 verified"), "layer 0 permanent verified line")
		testing.expect(t, strings.contains(out_str, "Layer 2/2 111122223333") && strings.contains(out_str, "SHA-256 verified"), "layer 1 permanent verified line")
		testing.expect(t, !rep.has_open_tty_line, "TTY line cleanly closed after finish")
	}
}

@(test)
test_rmi_sweeps_orphans_and_respects_container_protected_rootfs :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_rmi_prot_%d", posix.getpid())
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	env := Env_Paths{dokar_home = base}
	cdir := resolve_containers_dir(env)
	sdir := resolve_oci_store_dir(env)
	defer { delete(cdir); delete(sdir) }

	store, serr := oci.store_open(sdir)
	testing.expect_value(t, serr, oci.OCI_Error.None)
	defer oci.store_close(&store)
	_ = os.make_directory_all(store.rootfs_dir)

	ldig, lsz, lerr := oci.store_put_blob(&store, transmute([]u8)string("rmi-cli-layer"))
	defer delete(ldig)
	testing.expect_value(t, lerr, oci.OCI_Error.None)
	man, cfg_d, cerr := oci.store_commit_local_image(&store, []string{"demo:v1"}, oci.Image_Config{architecture = "arm64", os = "linux"}, []string{ldig}, []i64{lsz}, nil, 1700000020)
	defer { delete(man); delete(cfg_d) }
	testing.expect_value(t, cerr, oci.OCI_Error.None)

	demo_rootfs, _ := oci.rootfs_image_path(&store, man)
	orphan_rootfs := fmt.aprintf("%s/1111111111111111111111111111111111111111111111111111111111111111.img", store.rootfs_dir)
	prot_rootfs := fmt.aprintf("%s/2222222222222222222222222222222222222222222222222222222222222222.img", store.rootfs_dir)
	live_part := fmt.aprintf("%s/blob-80001-1.part", store.tmp_dir)
	dead_part := fmt.aprintf("%s/blob-80002-1.part", store.tmp_dir)
	defer { delete(demo_rootfs); delete(orphan_rootfs); delete(prot_rootfs); delete(live_part); delete(dead_part) }

	_ = os.write_entire_file(demo_rootfs, transmute([]u8)string("demo-rootfs-bytes"))
	_ = os.write_entire_file(orphan_rootfs, transmute([]u8)string("orphan-rootfs-bytes"))
	_ = os.write_entire_file(prot_rootfs, transmute([]u8)string("container-protected-rootfs"))
	_ = os.write_entire_file(live_part, transmute([]u8)string("live-part"))
	_ = os.write_entire_file(dead_part, transmute([]u8)string("dead-part"))

	rec := Container_Record{
		id               = "aaaa00001111",
		name             = "holding-rootfs",
		pid              = 80001,
		image            = "other:1",
		status           = "running",
		base_rootfs_path = prot_rootfs,
	}
	p_rec, ok_rec := save_container_record(cdir, rec)
	defer delete(p_rec)
	testing.expect(t, ok_rec, "save container referencing prot_rootfs")

	alive_80001 :: proc(pid: i32) -> bool { return pid == 80001 }
	protected := collect_protected_rootfs_paths(cdir, alive_80001)
	defer destroy_protected_rootfs_paths(protected)

	outcomes, code := remove_images_from_store(&store, []string{"demo:v1"}, false, context.allocator, protected, alive_80001)
	defer destroy_rmi_outcomes(outcomes)
	testing.expect_value(t, code, 0)
	testing.expect(t, !os.is_file(demo_rootfs), "demo:v1 rootfs removed")
	testing.expect(t, !os.is_file(orphan_rootfs), "orphaned rootfs swept during rmi")
	testing.expect(t, os.is_file(prot_rootfs), "container-referenced rootfs protected during rmi")
	testing.expect(t, !os.is_file(dead_part), "dead-PID .part swept during rmi")
	testing.expect(t, os.is_file(live_part), "live-PID .part preserved during rmi")
}

@(test)
test_parse_login_logout_push_cli_args :: proc(t: ^testing.T) {
	// login defaults to Docker Hub
	{
		o, ok := parse_login_args([]string{})
		testing.expect(t, ok, "bare login valid")
		testing.expect_value(t, o.server, "")
		testing.expect(t, !o.has_username && !o.has_password && !o.password_stdin, "no flags")
	}
	{
		o, ok := parse_login_args([]string{"-u", "alice", "-p", "secret", "ghcr.io"})
		testing.expect(t, ok, "login -u -p server")
		testing.expect_value(t, o.username, "alice")
		testing.expect_value(t, o.password, "secret")
		testing.expect_value(t, o.server, "ghcr.io")
	}
	{
		o, ok := parse_login_args([]string{"--username=bob", "--password-stdin", "gcr.io"})
		testing.expect(t, ok, "login --username= --password-stdin")
		testing.expect_value(t, o.username, "bob")
		testing.expect(t, o.password_stdin, "password_stdin set")
		testing.expect_value(t, o.server, "gcr.io")
	}
	{
		_, ok := parse_login_args([]string{"-u", "bob", "-p", "pw", "--password-stdin"})
		testing.expect(t, !ok, "-p and --password-stdin mutually exclusive")
	}
	{
		_, ok := parse_login_args([]string{"--password-stdin"})
		testing.expect(t, !ok, "--password-stdin requires --username")
	}
	{
		_, ok := parse_login_args([]string{"ghcr.io", "extra"})
		testing.expect(t, !ok, "login rejects multiple servers")
	}

	// logout
	{
		o, ok := parse_logout_args([]string{})
		testing.expect(t, ok, "bare logout valid")
		testing.expect_value(t, o.server, "")
	}
	{
		o, ok := parse_logout_args([]string{"ghcr.io"})
		testing.expect(t, ok, "logout ghcr.io valid")
		testing.expect_value(t, o.server, "ghcr.io")
	}
	{
		_, ok := parse_logout_args([]string{"ghcr.io", "extra"})
		testing.expect(t, !ok, "logout rejects extra args")
	}

	// push
	{
		o, ok := parse_push_args([]string{"ghcr.io/org/app:v1"})
		testing.expect(t, ok, "push ref valid")
		testing.expect_value(t, o.image_ref, "ghcr.io/org/app:v1")
		testing.expect(t, !o.quiet && !o.has_progress_mode, "defaults")
	}
	{
		o, ok := parse_push_args([]string{"-q", "--progress=json", "localhost:5000/app:dev"})
		testing.expect(t, ok, "push -q --progress=json")
		testing.expect(t, o.quiet, "quiet set")
		testing.expect(t, o.has_progress_mode, "has_progress_mode")
		testing.expect_value(t, o.progress_mode, Progress_Mode.JSON)
		testing.expect_value(t, o.image_ref, "localhost:5000/app:dev")
	}
	{
		_, ok := parse_push_args([]string{})
		testing.expect(t, !ok, "push requires image ref")
	}
	{
		_, ok := parse_push_args([]string{"a:1", "b:2"})
		testing.expect(t, !ok, "push rejects multiple image refs")
	}
}

@(test)
test_progress_push_rendering_tty_pipe_and_json :: proc(t: ^testing.T) {
	Push_Sink :: struct {
		out:    [dynamic]u8,
		now_ns: i64,
	}
	write_fn :: proc(ud: rawptr, data: []u8) {
		s := (^Push_Sink)(ud)
		append(&s.out, ..data)
	}
	clock_fn :: proc(ud: rawptr) -> i64 {
		return (^Push_Sink)(ud).now_ns
	}

	// 1. TTY mode: progress bar + bytes + % + speed + dedup + manifest push
	{
		sink := Push_Sink{now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = true,
			last_emit_pct  = -1,
			write_fn       = write_fn,
			write_userdata = &sink,
			clock_fn       = clock_fn,
			clock_userdata = &sink,
		}
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Push_Start, ref_input = "ghcr.io/org/app:v1", canonical_ref = "ghcr.io/org/app:v1", detail = "ghcr.io", total = 2})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Check, blob_kind = .Layer, digest = "sha256:aaaa1111bbbb2222", index = 0, total = 2, bytes_total = 1_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Exists, blob_kind = .Layer, digest = "sha256:aaaa1111bbbb2222", index = 0, total = 2, bytes_done = 1_000_000, bytes_total = 1_000_000, cached = true, done = true})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Upload_Start, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_total = 10_000_000})
		sink.now_ns += 500_000_000 // +500ms -> 5MB => 10.0 MB/s
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Upload_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 5_000_000, bytes_total = 10_000_000})
		sink.now_ns += 500_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Uploaded, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 1, total = 2, bytes_done = 10_000_000, bytes_total = 10_000_000, done = true})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Push_Start, digest = "sha256:eeee5555ffff6666", bytes_total = 512})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Manifest_Push_Done, digest = "sha256:eeee5555ffff6666", bytes_done = 512, bytes_total = 512, done = true})
		progress_reporter_finish(&rep)

		txt := string(sink.out[:])
		testing.expect(t, strings.contains(txt, "Pushing ghcr.io/org/app:v1"), "Push_Start rendered")
		testing.expect(t, strings.contains(txt, "Layer already exists"), "Blob_Exists rendered")
		testing.expect(t, strings.contains(txt, "50%"), "50% upload progress rendered")
		testing.expect(t, strings.contains(txt, "MB/s"), "upload speed rendered")
		testing.expect(t, strings.contains(txt, "Pushed"), "Blob_Uploaded rendered")
		testing.expect(t, strings.contains(txt, "Pushed manifest eeee5555ffff"), "Manifest_Push_Done rendered")
	}

	// 2. JSON mode: NDJSON events + push_complete
	{
		sink := Push_Sink{now_ns = 1_000_000_000}
		defer delete(sink.out)
		rep := Progress_Reporter{
			is_tty         = false,
			json_mode      = true,
			last_emit_pct  = -1,
			write_fn       = write_fn,
			write_userdata = &sink,
			clock_fn       = clock_fn,
			clock_userdata = &sink,
		}
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Push_Start, ref_input = "ghcr.io/org/app:v1", canonical_ref = "ghcr.io/org/app:v1", detail = "ghcr.io", total = 1})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Upload_Start, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 0, total = 1, bytes_total = 4_000_000})
		sink.now_ns += 200_000_000
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Upload_Progress, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 0, total = 1, bytes_done = 2_000_000, bytes_total = 4_000_000})
		progress_reporter_on_event(&rep, oci.Progress_Event{phase = .Blob_Uploaded, blob_kind = .Layer, digest = "sha256:cccc3333dddd4444", index = 0, total = 1, bytes_done = 4_000_000, bytes_total = 4_000_000, done = true})
		progress_reporter_emit_push_complete(&rep, "ghcr.io/org/app:v1", "sha256:eeee5555ffff6666", 1, 2, 0, 4_000_512)
		progress_reporter_finish(&rep)

		txt := string(sink.out[:])
		testing.expect(t, strings.contains(txt, `"event":"push_start"`), "json push_start")
		testing.expect(t, strings.contains(txt, `"event":"blob_upload_progress"`), "json blob_upload_progress")
		testing.expect(t, strings.contains(txt, `"event":"push_complete"`), "json push_complete")
	}
}

@(test)
test_oci_cli_security_sha512_rejected_and_diff_id_enforced :: proc(t: ^testing.T) {
	// 1. Login server parser rejects userinfo and non-HTTP schemes, strips default ports.
	{
		s, h, k, ok := oci.parse_login_server("https://user:pass@ghcr.io/v2/")
		defer { delete(s); delete(h); delete(k) }
		testing.expect(t, !ok, "login server must reject embedded userinfo")
	}
	{
		s, h, k, ok := oci.parse_login_server("file:///etc/passwd")
		defer { delete(s); delete(h); delete(k) }
		testing.expect(t, !ok, "login server must reject file:// scheme")
	}
	{
		s, h, k, ok := oci.parse_login_server("HTTPS://GHCR.IO:443/v2/")
		defer { delete(s); delete(h); delete(k) }
		testing.expect(t, ok, "login server accepts uppercase HTTPS with :443")
		testing.expect_value(t, s, "https")
		testing.expect_value(t, h, "ghcr.io")
		testing.expect_value(t, k, "ghcr.io")
	}

	// 2. sha512: image references are rejected cleanly at parse time.
	sha512_ref := "alpine@sha512:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	ref, rerr := oci.parse_image_ref(sha512_ref)
	defer oci.destroy_image_ref(&ref)
	testing.expect_value(t, rerr, oci.Ref_Error.Invalid_Digest)

	// 3. pull_and_materialize rejects an image whose config.rootfs.diff_ids do not match uncompressed tar SHA-256.
	l0_tar := make([dynamic]u8)
	defer delete(l0_tar)
	cli_append_ustar_file(&l0_tar, "etc/hi.txt", transmute([]u8)string("hi\n"), 0o644)
	eof: [1024]u8
	append(&l0_tar, ..eof[:])

	l0_gz := make([dynamic]u8)
	defer delete(l0_gz)
	testing.expect(t, deflate.compress_gzip(&l0_gz, l0_tar[:]) == nil, "compress layer")
	l0_dig := cli_sha256_digest(l0_gz[:])
	defer delete(l0_dig)

	// Deliberately put wrong diff_id (compressed blob digest instead of uncompressed tar digest).
	cfg_json := fmt.aprintf(
		`{{"architecture":"arm64","os":"linux","config":{{"Cmd":["/bin/sh"]}},"rootfs":{{"type":"layers","diff_ids":["%s"]}}}}`,
		l0_dig,
	)
	defer delete(cfg_json)
	cfg_bytes := transmute([]u8)cfg_json
	cfg_dig := cli_sha256_digest(cfg_bytes)
	defer delete(cfg_dig)

	man_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":%d}}]}}`,
		oci.MEDIA_TYPE_OCI_MANIFEST, oci.MEDIA_TYPE_OCI_CONFIG, cfg_dig, len(cfg_bytes), l0_dig, len(l0_gz),
	)
	defer delete(man_json)
	man_dig := cli_sha256_digest(transmute([]u8)man_json)
	defer delete(man_dig)

	blobs := [2]CLI_Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0_gz[:]},
	}
	reg := InMem_Registry{manifest = man_json, manifest_dg = man_dig, blobs = blobs[:]}

	home_dir := fmt.aprintf("/tmp/dokar_oci_cli_sec_%d", os.get_pid())
	defer { _ = os.remove_all(home_dir); delete(home_dir) }
	_ = os.make_directory_all(home_dir)
	store_dir := resolve_oci_store_dir(Env_Paths{dokar_home = home_dir})
	defer delete(store_dir)
	store, serr := oci.store_open(store_dir)
	testing.expect_value(t, serr, oci.OCI_Error.None)
	defer oci.store_close(&store)

	pull_opts := oci.Pull_Options{
		client = oci.HTTP_Client{
			user_data        = &reg,
			request          = inmem_http_request,
			download_to_file = inmem_http_download,
		},
		disable_docker_config = true,
	}
	pulled, rres, perr := pull_and_materialize(&store, "example.io/bad/diffid:v1", pull_opts, ext2.OCI_Build_Options{min_size_mib = 4})
	defer oci.pulled_image_destroy(&pulled)
	defer oci.rootfs_result_destroy(&rres)
	testing.expect_value(t, perr, oci.OCI_Error.Digest_Mismatch)
}

@(test)
test_oci_cli_multiarch_switch_fallback_images_and_inspect :: proc(t: ^testing.T) {
	Manifest_Route :: struct {
		path_suffix:  string,
		content_type: string,
		body:         string,
	}
	Multi_CLI_Reg :: struct {
		routes: []Manifest_Route,
		blobs:  []CLI_Mock_Blob,
	}

	req_fn :: proc(ud: rawptr, req: oci.HTTP_Request, alloc := context.allocator) -> (resp: oci.HTTP_Response, err: oci.HTTP_Error) {
		st := (^Multi_CLI_Reg)(ud)
		resp.headers = make([dynamic]oci.HTTP_Header, 0, 2, alloc)
		resp.body = make([dynamic]u8, 0, 0, alloc)
		resp.final_url = strings.clone(req.url, alloc)
		for r in st.routes {
			if strings.has_suffix(req.url, r.path_suffix) {
				resp.status_code = 200
				append(&resp.headers, oci.HTTP_Header{
					name  = strings.clone("Content-Type", alloc),
					value = strings.clone(r.content_type, alloc),
				})
				append(&resp.body, ..transmute([]u8)r.body)
				return resp, .None
			}
		}
		resp.status_code = 404
		return resp, .None
	}
	dl_fn :: proc(ud: rawptr, req: oci.HTTP_Request, dest_path: string, alloc := context.allocator) -> (res: oci.HTTP_Download_Result, err: oci.HTTP_Error) {
		st := (^Multi_CLI_Reg)(ud)
		res.headers = make([dynamic]oci.HTTP_Header, 0, 1, alloc)
		res.final_url = strings.clone(req.url, alloc)
		for b in st.blobs {
			if strings.has_suffix(req.url, b.digest) {
				if os.write_entire_file(dest_path, b.data) != nil {
					return res, .File_Write_Failed
				}
				_, h, _ := oci.split_digest(b.digest)
				res.status_code = 200
				res.bytes_written = u64(len(b.data))
				res.sha256_hex = strings.clone(h, alloc)
				return res, .None
			}
		}
		res.status_code = 404
		return res, .None
	}

	eof: [1024]u8
	arm_tar := make([dynamic]u8)
	defer delete(arm_tar)
	cli_append_ustar_file(&arm_tar, "etc/arch", transmute([]u8)string("arm64\n"), 0o644)
	append(&arm_tar, ..eof[:])
	arm_ldig := cli_sha256_digest(arm_tar[:])
	defer delete(arm_ldig)

	amd_tar := make([dynamic]u8)
	defer delete(amd_tar)
	cli_append_ustar_file(&amd_tar, "etc/arch", transmute([]u8)string("amd64\n"), 0o644)
	append(&amd_tar, ..eof[:])
	amd_ldig := cli_sha256_digest(amd_tar[:])
	defer delete(amd_ldig)

	arm_cfg_json := fmt.aprintf(
		`{{"architecture":"arm64","os":"linux","config":{{"Cmd":["/bin/sh"]}},"rootfs":{{"type":"layers","diff_ids":["%s"]}}}}`,
		arm_ldig,
	)
	amd_cfg_json := fmt.aprintf(
		`{{"architecture":"amd64","os":"linux","config":{{"Cmd":["/bin/sh"]}},"rootfs":{{"type":"layers","diff_ids":["%s"]}}}}`,
		amd_ldig,
	)
	defer { delete(arm_cfg_json); delete(amd_cfg_json) }
	arm_cfg_bytes := transmute([]u8)arm_cfg_json
	amd_cfg_bytes := transmute([]u8)amd_cfg_json
	arm_cfg_dig := cli_sha256_digest(arm_cfg_bytes)
	amd_cfg_dig := cli_sha256_digest(amd_cfg_bytes)
	defer { delete(arm_cfg_dig); delete(amd_cfg_dig) }

	arm_man := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"%s","size":%d}}]}}`,
		oci.MEDIA_TYPE_OCI_MANIFEST, oci.MEDIA_TYPE_OCI_CONFIG, arm_cfg_dig, len(arm_cfg_bytes), arm_ldig, len(arm_tar),
	)
	amd_man := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"%s","size":%d}}]}}`,
		oci.MEDIA_TYPE_OCI_MANIFEST, oci.MEDIA_TYPE_OCI_CONFIG, amd_cfg_dig, len(amd_cfg_bytes), amd_ldig, len(amd_tar),
	)
	defer { delete(arm_man); delete(amd_man) }
	arm_man_dig := cli_sha256_digest(transmute([]u8)arm_man)
	amd_man_dig := cli_sha256_digest(transmute([]u8)amd_man)
	defer { delete(arm_man_dig); delete(amd_man_dig) }

	alpine_idx := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","manifests":[{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"arm64","variant":"v8"}}}},{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"amd64"}}}}]}}`,
		oci.MEDIA_TYPE_OCI_INDEX,
		oci.MEDIA_TYPE_OCI_MANIFEST, arm_man_dig, len(arm_man),
		oci.MEDIA_TYPE_OCI_MANIFEST, amd_man_dig, len(amd_man),
	)
	amd_only_idx := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","manifests":[{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"amd64"}}}}]}}`,
		oci.MEDIA_TYPE_OCI_INDEX,
		oci.MEDIA_TYPE_OCI_MANIFEST, amd_man_dig, len(amd_man),
	)
	defer { delete(alpine_idx); delete(amd_only_idx) }

	arm_man_path := fmt.aprintf("/manifests/%s", arm_man_dig)
	amd_man_path := fmt.aprintf("/manifests/%s", amd_man_dig)
	defer { delete(arm_man_path); delete(amd_man_path) }

	routes := []Manifest_Route{
		{"/v2/library/alpine/manifests/latest", oci.MEDIA_TYPE_OCI_INDEX, alpine_idx},
		{"/v2/library/amd64only/manifests/1.0", oci.MEDIA_TYPE_OCI_INDEX, amd_only_idx},
		{arm_man_path, oci.MEDIA_TYPE_OCI_MANIFEST, arm_man},
		{amd_man_path, oci.MEDIA_TYPE_OCI_MANIFEST, amd_man},
	}
	blobs := []CLI_Mock_Blob{
		{arm_cfg_dig, arm_cfg_bytes},
		{amd_cfg_dig, amd_cfg_bytes},
		{arm_ldig, arm_tar[:]},
		{amd_ldig, amd_tar[:]},
	}
	reg := Multi_CLI_Reg{routes = routes, blobs = blobs}

	home_dir := fmt.aprintf("/tmp/dokar_oci_cli_multiarch_%d", os.get_pid())
	defer { _ = os.remove_all(home_dir); delete(home_dir) }
	_ = os.make_directory_all(home_dir)
	env := Env_Paths{dokar_home = home_dir}

	// Place a local arm64 alpine.img to verify --platform linux/amd64 never falsely uses it.
	local_alpine := fmt.aprintf("%s/%s", home_dir, DEFAULT_ROOTFS_NAME)
	defer delete(local_alpine)
	_ = os.write_entire_file(local_alpine, transmute([]u8)string("local-arm64-alpine"))

	base_pull := oci.Pull_Options{
		client                = oci.HTTP_Client{user_data = &reg, request = req_fn, download_to_file = dl_fn},
		disable_docker_config = true,
	}
	rootfs_opts := ext2.OCI_Build_Options{min_size_mib = 4}

	// 1. Pull alpine:latest as native linux/arm64 into the OCI store.
	store_dir := resolve_oci_store_dir(env)
	defer delete(store_dir)
	{
		store, serr := oci.store_open(store_dir)
		testing.expect_value(t, serr, oci.OCI_Error.None)
		defer oci.store_close(&store)
		p_arm, r_arm, err_arm := pull_and_materialize(&store, "alpine:latest", base_pull, rootfs_opts)
		testing.expect_value(t, err_arm, oci.OCI_Error.None)
		testing.expect_value(t, p_arm.resolved_arch, "arm64")
		testing.expect_value(t, p_arm.fell_back_to_amd64, false)
		oci.pulled_image_destroy(&p_arm)
		oci.rootfs_result_destroy(&r_arm)
	}

	// 2. resolve_oci_run_target with explicit linux/amd64 MUST NOT hit cached arm64 or local alpine.img!
	run_opts, rok := parse_run_args([]string{"--rm", "alpine"})
	defer destroy_run_cli_options(&run_opts)
	testing.expect(t, rok, "parse run alpine")

	amd_pull := base_pull
	amd_pull.target_os = "linux"
	amd_pull.target_arch = "amd64"
	amd_pull.platform_explicit = true
	t_amd, ok_amd := resolve_oci_run_target(run_opts, env, amd_pull, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&t_amd)
	testing.expectf(t, ok_amd, "resolve alpine linux/amd64 failed: %s", t_amd.err_msg)
	testing.expect(t, !t_amd.used_local_fast, "must not use local arm64 alpine.img for amd64")
	testing.expect(t, t_amd.pulled_now, "must pull amd64 manifest instead of hitting cached arm64")
	testing.expect_value(t, t_amd.resolved_os, "linux")
	testing.expect_value(t, t_amd.resolved_arch, "amd64")
	testing.expect_value(t, t_amd.fell_back_to_amd64, false)

	// 3. --pull=never with explicit linux/arm64 rejects cached linux/amd64 alpine:latest.
	never_opts, nok := parse_run_args([]string{"--rm", "--pull=never", "alpine"})
	defer destroy_run_cli_options(&never_opts)
	testing.expect(t, nok, "parse --pull=never")
	arm_pull := base_pull
	arm_pull.target_os = "linux"
	arm_pull.target_arch = "arm64"
	arm_pull.platform_explicit = true
	t_never, ok_never := resolve_oci_run_target(never_opts, env, arm_pull, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&t_never)
	testing.expect(t, !ok_never, "--pull=never with explicit arm64 must reject cached amd64 image")

	// 4. resolve_oci_run_target on amd64only:1.0 without --platform auto-falls back to linux/amd64.
	fb_opts, fbok := parse_run_args([]string{"--rm", "amd64only:1.0"})
	defer destroy_run_cli_options(&fb_opts)
	testing.expect(t, fbok, "parse amd64only:1.0")
	t_fb, ok_fb := resolve_oci_run_target(fb_opts, env, base_pull, rootfs_opts, "/nonexistent-cache")
	defer destroy_oci_run_target(&t_fb)
	testing.expectf(t, ok_fb, "auto-fallback run target failed: %s", t_fb.err_msg)
	testing.expect_value(t, t_fb.resolved_os, "linux")
	testing.expect_value(t, t_fb.resolved_arch, "amd64")
	testing.expect_value(t, t_fb.fell_back_to_amd64, true)

	// 5. dokar images --format exposes Platform, Os, Architecture; dokar inspect reports amd64.
	{
		store, serr := oci.store_open(store_dir)
		testing.expect_value(t, serr, oci.OCI_Error.None)
		defer oci.store_close(&store)
		sums := oci.list_images(&store)
		defer oci.image_summaries_destroy(sums)
		im_opts, im_ok := parse_images_args([]string{"--format", "{{.Repository}}:{{.Tag}} {{.Platform}} {{.Os}} {{.Architecture}}"})
		defer destroy_images_cli_options(&im_opts)
		testing.expect(t, im_ok, "parse images --format")
		im_out, im_err, im_fok := format_images_output_checked(sums, im_opts, 1700001000)
		defer { delete(im_out); delete(im_err) }
		testing.expectf(t, im_fok, "format images failed: %s", im_err)
		testing.expect(t, strings.contains(im_out, "alpine:latest linux/amd64 linux amd64"), "images format reports alpine:latest as linux/amd64")
		testing.expect(t, strings.contains(im_out, "amd64only:1.0 linux/amd64 linux amd64"), "images format reports amd64only:1.0 as linux/amd64")
	}

	inspect_out, inspect_errs, inspect_code := build_inspect_json(env, []string{"alpine:latest"}, .Image_Only)
	defer delete(inspect_out)
	defer {
		for e in inspect_errs do delete(e)
		delete(inspect_errs)
	}
	testing.expect_value(t, inspect_code, 0)
	testing.expect(t, strings.contains(inspect_out, `"Architecture": "amd64"`), "inspect JSON reports Architecture=amd64")
	testing.expect(t, strings.contains(inspect_out, `"Os": "linux"`), "inspect JSON reports Os=linux")
}
