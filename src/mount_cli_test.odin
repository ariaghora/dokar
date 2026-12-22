package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "vmm"

@(test)
test_parse_volume_spec_valid_absolute_relative_and_options :: proc(t: ^testing.T) {
	cwd := "/Users/dev/project"

	// 1. Absolute host path, default rw
	m1, err1, ok1 := parse_volume_spec("/tmp/data:/app/data", cwd)
	defer destroy_bind_mount(&m1)
	defer delete(err1)
	testing.expect(t, ok1, "absolute host:container must succeed")
	testing.expect_value(t, m1.host_path, "/tmp/data")
	testing.expect_value(t, m1.guest_path, "/app/data")
	testing.expect_value(t, m1.read_only, false)

	// 2. Relative '.' -> cwd with :ro
	m2, err2, ok2 := parse_volume_spec(".:/workspace:ro", cwd)
	defer destroy_bind_mount(&m2)
	defer delete(err2)
	testing.expect(t, ok2, ".:/workspace:ro must succeed")
	testing.expect_value(t, m2.host_path, "/Users/dev/project")
	testing.expect_value(t, m2.guest_path, "/workspace")
	testing.expect_value(t, m2.read_only, true)

	// 3. Relative './foo' with macOS Docker options :ro,delegated
	m3, err3, ok3 := parse_volume_spec("./sub/dir:/mnt/sub:ro,delegated", cwd)
	defer destroy_bind_mount(&m3)
	defer delete(err3)
	testing.expect(t, ok3, "./sub/dir:/mnt/sub:ro,delegated must succeed")
	testing.expect_value(t, m3.host_path, "/Users/dev/project/sub/dir")
	testing.expect_value(t, m3.guest_path, "/mnt/sub")
	testing.expect_value(t, m3.read_only, true)

	// 4. Relative '../sibling' + :cached,rw,z,Z,consistent
	m4, err4, ok4 := parse_volume_spec("../sibling:/opt/sib:cached,rw,z,Z,consistent", cwd)
	defer destroy_bind_mount(&m4)
	defer delete(err4)
	testing.expect(t, ok4, "../sibling with Docker compat opts must succeed")
	testing.expect_value(t, m4.host_path, "/Users/dev/sibling")
	testing.expect_value(t, m4.guest_path, "/opt/sib")
	testing.expect_value(t, m4.read_only, false)

	// 5. Relative subdir with slash (no leading dot) resolves against cwd
	m5, err5, ok5 := parse_volume_spec("subdir/nested:/var/nested/", cwd)
	defer destroy_bind_mount(&m5)
	defer delete(err5)
	testing.expect(t, ok5, "subdir/nested relative path must succeed")
	testing.expect_value(t, m5.host_path, "/Users/dev/project/subdir/nested")
	testing.expect_value(t, m5.guest_path, "/var/nested")
	testing.expect_value(t, m5.read_only, false)

	// 6. Named volume (-v myvol:/data and -v pg.data-1_a:/var/lib/pg:ro)
	m6, err6, ok6 := parse_volume_spec("myvol:/data", cwd)
	defer destroy_bind_mount(&m6)
	defer delete(err6)
	testing.expectf(t, ok6, "named volume must succeed: %s", err6)
	testing.expect_value(t, m6.kind, vmm.Mount_Kind.Volume)
	testing.expect_value(t, m6.volume_name, "myvol")
	testing.expect_value(t, m6.guest_path, "/data")
	testing.expect_value(t, m6.read_only, false)
	testing.expect_value(t, m6.is_anonymous, false)

	// 7. Anonymous volume (-v /var/cache)
	m7, err7, ok7 := parse_volume_spec("/var/cache/", cwd)
	defer destroy_bind_mount(&m7)
	defer delete(err7)
	testing.expectf(t, ok7, "anonymous volume must succeed: %s", err7)
	testing.expect_value(t, m7.kind, vmm.Mount_Kind.Volume)
	testing.expect_value(t, m7.is_anonymous, true)
	testing.expect_value(t, m7.guest_path, "/var/cache")
}

@(test)
test_parse_volume_spec_rejects_invalid_inputs :: proc(t: ^testing.T) {
	cwd := "/Users/dev/project"

	Case :: struct {
		raw:         string,
		err_substr:  string,
		description: string,
	}

	cases := [?]Case{
		{"", "empty", "empty spec"},
		{"onlyone", ":", "missing colon and not absolute path"},
		{"/", "root", "anonymous volume cannot target '/'"},
		{":/app", "host", "empty host path"},
		{"/tmp/a:", "container", "empty container path"},
		{"/tmp/a:relative/path", "absolute", "relative container path"},
		{"/tmp/a:/", "root", "container path cannot be '/'"},
		{"/tmp/a:///.", "root", "normalized '/' container path"},
		{"-badvol:/data", "invalid volume name", "invalid volume name starting with dash"},
		{"bad$name:/data", "invalid volume name", "invalid volume name with dollar"},
		{"/tmp/a:/data:ro,rw", "conflicting", "conflicting ro and rw"},
		{"/tmp/a:/data:bogus", "unknown", "unknown mount option"},
		{"/tmp/a:/data:", "option", "empty option string after colon"},
		{"/tmp/a:/data:ro,", "option", "empty option after trailing comma"},
		{"/tmp/a:/data:ro:extra", "format", "too many colon segments"},
	}

	for tc in cases {
		m, err_msg, ok := parse_volume_spec(tc.raw, cwd)
		defer destroy_bind_mount(&m)
		defer delete(err_msg)
		testing.expect(t, !ok, tc.description)
		testing.expect(t, len(err_msg) > 0, tc.description)
		lower_err := strings.to_lower(err_msg)
		defer delete(lower_err)
		testing.expect(t, strings.contains(lower_err, tc.err_substr), tc.description)
	}
}

@(test)
test_validate_bind_mount_host_dir_real_paths :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_mount_cli_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(base)
	_ = os.remove_all(base)
	testing.expect(t, os.make_directory(base) == nil, "create temp base dir")
	defer _ = os.remove_all(base)

	real_dir := fmt.aprintf("%s/real_dir", base)
	defer delete(real_dir)
	testing.expect(t, os.make_directory(real_dir) == nil, "create real_dir")

	file_path := fmt.aprintf("%s/plain.txt", base)
	defer delete(file_path)
	testing.expect(t, os.write_entire_file(file_path, transmute([]u8)string("hi")) == nil, "create plain file")

	missing_path := fmt.aprintf("%s/does_not_exist", base)
	defer delete(missing_path)

	sym_dir := fmt.aprintf("%s/link_to_dir", base)
	defer delete(sym_dir)
	sym_c := strings.clone_to_cstring(sym_dir)
	defer delete(sym_c)
	real_c := strings.clone_to_cstring(real_dir)
	defer delete(real_c)
	testing.expect(t, posix.symlink(real_c, sym_c) == .OK, "create symlink to real_dir")

	// 1. Existing directory succeeds & returns canonical path
	canon1, err1, ok1 := validate_bind_mount_host_dir(real_dir)
	defer delete(canon1)
	defer delete(err1)
	testing.expect(t, ok1, "valid directory must pass")
	testing.expect(t, len(canon1) > 0 && strings.has_suffix(canon1, "/real_dir"), "canonical path ends in /real_dir")

	// 2. Symlink to directory resolves to identical canonical path
	canon2, err2, ok2 := validate_bind_mount_host_dir(sym_dir)
	defer delete(canon2)
	defer delete(err2)
	testing.expect(t, ok2, "symlink to directory must pass")
	testing.expect_value(t, canon2, canon1)

	// 3. Missing path fails cleanly
	canon3, err3, ok3 := validate_bind_mount_host_dir(missing_path)
	defer delete(canon3)
	defer delete(err3)
	testing.expect(t, !ok3, "missing host path must fail")
	testing.expect(t, len(err3) > 0 && strings.contains(err3, "does not exist"), "missing path error message")

	// 4. validate_bind_mount_host_dir still rejects regular file, while validate_bind_mount_host_path accepts it
	canon4, err4, ok4 := validate_bind_mount_host_dir(file_path)
	defer delete(canon4)
	defer delete(err4)
	testing.expect(t, !ok4, "validate_bind_mount_host_dir rejects regular file")
	testing.expect(t, len(err4) > 0 && strings.contains(err4, "not a directory"), "file-not-dir error message")

	canon5, is_file5, err5, ok5 := validate_bind_mount_host_path(file_path)
	defer delete(canon5)
	defer delete(err5)
	testing.expectf(t, ok5, "validate_bind_mount_host_path accepts regular file: %s", err5)
	testing.expect_value(t, is_file5, true)
	testing.expect(t, strings.has_suffix(canon5, "/plain.txt"), "canonical file path ends in /plain.txt")

	canon6, is_file6, err6, ok6 := validate_bind_mount_host_path(real_dir)
	defer delete(canon6)
	defer delete(err6)
	testing.expectf(t, ok6, "validate_bind_mount_host_path accepts directory: %s", err6)
	testing.expect_value(t, is_file6, false)
	testing.expect_value(t, canon6, canon1)
}

@(test)
test_parse_mount_spec_valid_and_invalid :: proc(t: ^testing.T) {
	cwd := "/Users/dev/project"

	// 1. Explicit type=bind, source, target (default rw)
	m1, e1, ok1 := parse_mount_spec("type=bind,source=/tmp/data,target=/workspace", cwd)
	defer destroy_bind_mount(&m1)
	defer delete(e1)
	testing.expectf(t, ok1, "valid explicit --mount failed: %s", e1)
	testing.expect_value(t, m1.host_path, "/tmp/data")
	testing.expect_value(t, m1.guest_path, "/workspace")
	testing.expect_value(t, m1.read_only, false)

	// 2. Implicit default type=bind, src, dst, bare readonly
	m2, e2, ok2 := parse_mount_spec("src=./sub,dst=/mnt/data/,readonly", cwd)
	defer destroy_bind_mount(&m2)
	defer delete(e2)
	testing.expectf(t, ok2, "valid implicit --mount failed: %s", e2)
	testing.expect_value(t, m2.host_path, "/Users/dev/project/sub")
	testing.expect_value(t, m2.guest_path, "/mnt/data")
	testing.expect_value(t, m2.read_only, true)

	// 3. destination alias + ro=1 and readonly=false / ro=0
	m3, e3, ok3 := parse_mount_spec("type=bind,src=../other,destination=/opt/other,ro=1", cwd)
	defer destroy_bind_mount(&m3)
	defer delete(e3)
	testing.expectf(t, ok3, "valid destination+ro=1 failed: %s", e3)
	testing.expect_value(t, m3.host_path, "/Users/dev/other")
	testing.expect_value(t, m3.guest_path, "/opt/other")
	testing.expect_value(t, m3.read_only, true)

	m4, e4, ok4 := parse_mount_spec("type=bind,src=/tmp/rw,dst=/rw,readonly=false", cwd)
	defer destroy_bind_mount(&m4)
	defer delete(e4)
	testing.expectf(t, ok4, "valid readonly=false failed: %s", e4)
	testing.expect_value(t, m4.read_only, false)

	m5, e5, ok5 := parse_mount_spec("src=/tmp/rw,target=/rw2,ro=0", cwd)
	defer destroy_bind_mount(&m5)
	defer delete(e5)
	testing.expectf(t, ok5, "valid ro=0 failed: %s", e5)
	testing.expect_value(t, m5.read_only, false)

	m6, e6, ok6 := parse_mount_spec("src=/tmp/ro,dst=/ro,readonly=true", cwd)
	defer destroy_bind_mount(&m6)
	defer delete(e6)
	testing.expectf(t, ok6, "valid readonly=true failed: %s", e6)
	testing.expect_value(t, m6.read_only, true)

	// 7. Named volume via --mount type=volume
	m7, e7, ok7 := parse_mount_spec("type=volume,source=app_data,target=/data,readonly", cwd)
	defer destroy_bind_mount(&m7)
	defer delete(e7)
	testing.expectf(t, ok7, "valid type=volume failed: %s", e7)
	testing.expect_value(t, m7.kind, vmm.Mount_Kind.Volume)
	testing.expect_value(t, m7.volume_name, "app_data")
	testing.expect_value(t, m7.guest_path, "/data")
	testing.expect_value(t, m7.read_only, true)
	testing.expect_value(t, m7.is_anonymous, false)

	// 8. Anonymous volume via --mount type=volume without source (and implicit volume default)
	m8, e8, ok8 := parse_mount_spec("type=volume,dst=/var/lib/data", cwd)
	defer destroy_bind_mount(&m8)
	defer delete(e8)
	testing.expectf(t, ok8, "valid anonymous type=volume failed: %s", e8)
	testing.expect_value(t, m8.kind, vmm.Mount_Kind.Volume)
	testing.expect_value(t, m8.is_anonymous, true)
	testing.expect_value(t, m8.guest_path, "/var/lib/data")

	m9, e9, ok9 := parse_mount_spec("src=myvol,dst=/data", cwd)
	defer destroy_bind_mount(&m9)
	defer delete(e9)
	testing.expectf(t, ok9, "implicit bare volume name in --mount failed: %s", e9)
	testing.expect_value(t, m9.kind, vmm.Mount_Kind.Volume)
	testing.expect_value(t, m9.volume_name, "myvol")

	// Invalid --mount specs
	bad_specs := [?]string{
		"",
		"type=volume,src=/host/path,dst=/data",
		"type=volume,src=-bad,dst=/data",
		"type=tmpfs,dst=/tmp/mem",
		"type=bind,dst=/data",
		"type=bind,src=/tmp/a",
		"type=bind,src=/tmp/a,dst=relative/path",
		"type=bind,src=/tmp/a,dst=/",
		"type=bind,src=/tmp/a,dst=/data,readonly=maybe",
		"type=bind,src=/tmp/a,dst=/data,unknown=1",
		"type=bind,src=/tmp/a,dst=/data,",
		"type=bind,src=,dst=/data",
		"type=bind,src=/tmp/a,dst=/data,src=/tmp/b",
	}
	for bad in bad_specs {
		mb, eb, okb := parse_mount_spec(bad, cwd)
		defer destroy_bind_mount(&mb)
		defer delete(eb)
		testing.expectf(t, !okb, "invalid --mount %q must fail", bad)
		testing.expectf(t, len(eb) > 0, "invalid --mount %q must return error message", bad)
	}
}

@(test)
test_run_cli_bind_mounts_and_env_file :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_run_mount_env_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(base)
	_ = os.remove_all(base)
	testing.expect(t, os.make_directory(base) == nil, "create temp base dir")
	defer _ = os.remove_all(base)

	d1 := fmt.aprintf("%s/d1", base)
	defer delete(d1)
	d2 := fmt.aprintf("%s/d2", base)
	defer delete(d2)
	testing.expect(t, os.make_directory(d1) == nil, "create d1")
	testing.expect(t, os.make_directory(d2) == nil, "create d2")

	// Write two .env files with comments, blank lines, CRLF, '=' in values, and bare host-env inheritance.
	env1_path := fmt.aprintf("%s/one.env", base)
	defer delete(env1_path)
	env1_body := "# leading comment\r\n\r\n  # indented comment\nFROM_FILE=one\r\nSHARED=from_one\nCOMPLEX=a=b=c\r\nINHERITED\nUNSET_HOST_KEY\nEMPTY_VAL=\n"
	testing.expect(t, os.write_entire_file(env1_path, transmute([]u8)env1_body) == nil, "write one.env")

	env2_path := fmt.aprintf("%s/two.env", base)
	defer delete(env2_path)
	env2_body := "SHARED=from_two\nSECOND_ONLY=yes\n"
	testing.expect(t, os.write_entire_file(env2_path, transmute([]u8)env2_body) == nil, "write two.env")

	// Put -e SHARED=from_cli BEFORE --env-file to verify Docker precedence (-e always overrides --env-file).
	args := []string{
		"-e", "SHARED=from_cli",
		"--env-file", env1_path,
		fmt.tprintf("--env-file=%s", env2_path),
		"-e", "EXTRA=cli_only",
		"-v", fmt.tprintf("%s:/work", d1),
		fmt.tprintf("--volume=%s:/ro:ro", d2),
		"--mount", fmt.tprintf("type=bind,src=%s,dst=/mnt/data,readonly", d1),
		fmt.tprintf("--mount=src=./d2,target=/mnt/rel"),
		"alpine",
		"true",
	}

	o, ok := parse_run_args_with_context(args, mock_lookup_env, base)
	defer destroy_run_cli_options(&o)
	testing.expectf(t, ok, "parse_run_args_with_context with mounts & env-files failed: %s", o.err_msg)
	if !ok {
		return
	}

	// Verify 4 parsed mounts.
	testing.expect_value(t, len(o.mounts), 4)
	if len(o.mounts) == 4 {
		testing.expect_value(t, o.mounts[0].guest_path, "/work")
		testing.expect_value(t, o.mounts[0].read_only, false)
		testing.expect_value(t, o.mounts[1].guest_path, "/ro")
		testing.expect_value(t, o.mounts[1].read_only, true)
		testing.expect_value(t, o.mounts[2].guest_path, "/mnt/data")
		testing.expect_value(t, o.mounts[2].read_only, true)
		testing.expect_value(t, o.mounts[3].host_path, d2)
		testing.expect_value(t, o.mounts[3].guest_path, "/mnt/rel")
		testing.expect_value(t, o.mounts[3].read_only, false)
	}

	// Canonicalize and validate all 4 mounts against real host directories.
	canon, cerr, cok := validate_and_canonicalize_bind_mounts(o.mounts[:])
	defer {
		destroy_bind_mounts(canon)
		delete(canon)
		delete(cerr)
	}
	testing.expectf(t, cok, "validate_and_canonicalize_bind_mounts failed: %s", cerr)
	testing.expect_value(t, len(canon), 4)

	// Verify env-file order, CRLF stripping, host inheritance, and -e override precedence.
	expected_envs := [?]string{
		"FROM_FILE=one",
		"SHARED=from_cli",
		"COMPLEX=a=b=c",
		"INHERITED=ok",
		"EMPTY_VAL=",
		"SECOND_ONLY=yes",
		"EXTRA=cli_only",
	}
	testing.expect_value(t, len(o.envs), len(expected_envs))
	if len(o.envs) == len(expected_envs) {
		for want, idx in expected_envs {
			testing.expect_value(t, o.envs[idx], want)
		}
	}

	// Duplicate target guest_path rejected (even with trailing slash).
	dup_args := []string{"-v", fmt.tprintf("%s:/data", d1), "--mount", fmt.tprintf("src=%s,dst=/data/", d2), "alpine"}
	o_dup, ok_dup := parse_run_args_with_context(dup_args, mock_lookup_env, base)
	defer destroy_run_cli_options(&o_dup)
	testing.expect(t, !ok_dup, "duplicate guest mount target must be rejected")
	testing.expect(t, len(o_dup.err_msg) > 0, "duplicate target returns error message")

	// Exceeding MAX_BIND_MOUNTS (9 mounts) rejected.
	too_many := make([dynamic]string)
	defer delete(too_many)
	for i in 0 ..< 9 {
		append(&too_many, "-v")
		append(&too_many, fmt.tprintf("%s:/m%d", d1, i))
	}
	append(&too_many, "alpine")
	o_max, ok_max := parse_run_args_with_context(too_many[:], mock_lookup_env, base)
	defer destroy_run_cli_options(&o_max)
	testing.expect(t, !ok_max, "more than MAX_BIND_MOUNTS must be rejected")

	// Missing --env-file rejected cleanly.
	o_miss_env, ok_miss_env := parse_run_args_with_context([]string{"--env-file", fmt.tprintf("%s/missing.env", base), "alpine"}, mock_lookup_env, base)
	defer destroy_run_cli_options(&o_miss_env)
	testing.expect(t, !ok_miss_env, "missing --env-file must fail cleanly")
	testing.expect(t, len(o_miss_env.err_msg) > 0, "missing --env-file returns error message")

	// Missing host directory fails in validate_and_canonicalize_bind_mounts cleanly.
	bad_m, _, bad_mok := parse_volume_spec(fmt.tprintf("%s/nope:/mnt/nope", base), base)
	defer destroy_bind_mount(&bad_m)
	testing.expect(t, bad_mok, "parse_volume_spec syntax valid")
	bad_canon, bad_cerr, bad_cok := validate_and_canonicalize_bind_mounts([]vmm.Bind_Mount{bad_m})
	defer {
		destroy_bind_mounts(bad_canon)
		delete(bad_canon)
		delete(bad_cerr)
	}
	testing.expect(t, !bad_cok, "nonexistent host dir must fail validation")
	testing.expect(t, strings.contains(bad_cerr, "does not exist"), "nonexistent host dir error message")
}

@(test)
test_docker_sock_mount_parsing_and_validation :: proc(t: ^testing.T) {
	// -v /var/run/docker.sock:/var/run/docker.sock:ro
	m1, e1, ok1 := parse_volume_spec("/var/run/docker.sock:/var/run/docker.sock:ro", "/tmp")
	defer destroy_bind_mount(&m1)
	defer delete(e1)
	testing.expectf(t, ok1, "parse -v docker.sock:ro failed: %s", e1)
	testing.expect_value(t, m1.kind, vmm.Mount_Kind.Docker_Sock)
	testing.expect_value(t, m1.host_path, "/var/run/docker.sock")
	testing.expect_value(t, m1.guest_path, "/var/run/docker.sock")
	testing.expect_value(t, m1.read_only, true)

	// -v /run/docker.sock:/custom/docker.sock (default rw)
	m2, e2, ok2 := parse_volume_spec("/run/docker.sock:/custom/docker.sock", "/tmp")
	defer destroy_bind_mount(&m2)
	defer delete(e2)
	testing.expectf(t, ok2, "parse -v /run/docker.sock failed: %s", e2)
	testing.expect_value(t, m2.kind, vmm.Mount_Kind.Docker_Sock)
	testing.expect_value(t, m2.guest_path, "/custom/docker.sock")
	testing.expect_value(t, m2.read_only, false)

	// --mount type=bind,source=/var/run/docker.sock,target=/var/run/docker.sock,readonly
	m3, e3, ok3 := parse_mount_spec("type=bind,source=/var/run/docker.sock,target=/var/run/docker.sock,readonly", "/tmp")
	defer destroy_bind_mount(&m3)
	defer delete(e3)
	testing.expectf(t, ok3, "parse --mount docker.sock failed: %s", e3)
	testing.expect_value(t, m3.kind, vmm.Mount_Kind.Docker_Sock)
	testing.expect_value(t, m3.read_only, true)

	// Validation succeeds even if /var/run/docker.sock does NOT exist on the host!
	canon, cerr, cok := validate_and_canonicalize_bind_mounts([]vmm.Bind_Mount{m1})
	defer {
		destroy_bind_mounts(canon)
		delete(canon)
		delete(cerr)
	}
	testing.expectf(t, cok, "docker.sock validation must succeed without host socket: %s", cerr)
	testing.expect_value(t, len(canon), 1)
	testing.expect_value(t, canon[0].kind, vmm.Mount_Kind.Docker_Sock)
	testing.expect_value(t, canon[0].read_only, true)

	// Two docker.sock mounts are rejected
	dup_canon, dup_err, dup_ok := validate_and_canonicalize_bind_mounts([]vmm.Bind_Mount{m1, m2})
	defer {
		destroy_bind_mounts(dup_canon)
		delete(dup_canon)
		delete(dup_err)
	}
	testing.expect(t, !dup_ok, "multiple docker.sock mounts must be rejected")
}

@(test)
test_run_cli_labels_and_label_file :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_label_test_%d", os.get_pid())
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	_ = os.make_directory_all(base)
	lfile := fmt.aprintf("%s/labels.txt", base)
	defer delete(lfile)
	_ = os.write_entire_file(lfile, transmute([]u8)string("# comment\n\napp=from_file\ntier=backend\nFROM_ENV\nMISSING_ENV\n"))

	mock_env :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		if key == "FROM_ENV" do return strings.clone("env_val", allocator), true
		if key == "CLI_ENV" do return strings.clone("cli_env_val", allocator), true
		return "", false
	}

	args := []string{
		"--label-file", lfile,
		"-l", "app=from_cli",
		"--label", "CLI_ENV",
		"-l", "UNSET_KEY",
		"alpine", "true",
	}
	o, ok := parse_run_args_with_context(args, mock_env, base)
	defer destroy_run_cli_options(&o)
	testing.expectf(t, ok, "parse labels failed: %s", o.err_msg)

	find_lbl :: proc(list: []Container_Label, k: string) -> (string, bool) {
		for l in list {
			if l.key == k do return l.value, true
		}
		return "", false
	}
	v_app, ok_app := find_lbl(o.labels[:], "app"); testing.expect(t, ok_app && v_app == "from_cli", "CLI -l overrides --label-file")
	v_tier, ok_tier := find_lbl(o.labels[:], "tier"); testing.expect(t, ok_tier && v_tier == "backend", "label-file value")
	v_fe, ok_fe := find_lbl(o.labels[:], "FROM_ENV"); testing.expect(t, ok_fe && v_fe == "env_val", "label-file host env lookup")
	v_me, ok_me := find_lbl(o.labels[:], "MISSING_ENV"); testing.expect(t, ok_me && v_me == "", "label-file unset env defaults to empty string")
	v_ce, ok_ce := find_lbl(o.labels[:], "CLI_ENV"); testing.expect(t, ok_ce && v_ce == "cli_env_val", "CLI -l KEY looks up host env")
	v_uk, ok_uk := find_lbl(o.labels[:], "UNSET_KEY"); testing.expect(t, ok_uk && v_uk == "", "CLI -l KEY defaults to empty string")
}
