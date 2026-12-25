package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// =============================================================================
// Security Regression Tests: F-01, F-02, F-04, F-06, F-07, F-08, F-09, F-10, F-11
// =============================================================================

@(test)
test_security_f01_compose_flag_and_image_injection_blocked :: proc(t: ^testing.T) {
	empty_dotenv := make(map[string]string)
	defer delete(empty_dotenv)

	bad_cases := [?]struct {
		name: string,
		yaml: string,
	}{
		{"image leading dash", "services:\n  web:\n    image: \"--rootfs=/etc/passwd\"\n"},
		{"image host .img path", "services:\n  web:\n    image: /tmp/evil.img\n"},
		{"image host .ext4 path", "services:\n  web:\n    image: ./disk.ext4\n"},
		{"image host .ext2 path", "services:\n  web:\n    image: rootfs.ext2\n"},
		{"image newline", "services:\n  web:\n    image: \"alpine\\n--kernel=/tmp/k\"\n"},
		{"container_name leading dash", "services:\n  web:\n    image: alpine:3.21\n    container_name: \"--evil\"\n"},
		{"container_name control char", "services:\n  web:\n    image: alpine:3.21\n    container_name: \"bad\\rname\"\n"},
		{"build context leading dash", "services:\n  web:\n    build: \"--kernel\"\n"},
		{"build map context leading dash", "services:\n  web:\n    build:\n      context: \"-evil\"\n"},
		{"network name leading dash", "services:\n  web:\n    image: alpine:3.21\nnetworks:\n  \"--badnet\": {}\n"},
		{"network explicit name leading dash", "services:\n  web:\n    image: alpine:3.21\nnetworks:\n  app:\n    name: \"--badnet\"\n"},
		{"volume name leading dash", "services:\n  web:\n    image: alpine:3.21\nvolumes:\n  \"--badvol\": {}\n"},
		{"volume explicit name control char", "services:\n  web:\n    image: alpine:3.21\nvolumes:\n  data:\n    name: \"bad\\nvol\"\n"},
		{"service name leading dash", "services:\n  \"--badsvc\":\n    image: alpine:3.21\n"},
	}

	for tc in bad_cases {
		proj, err_msg, ok := parse_compose_documents(
			[]string{tc.yaml},
			[]string{"/work"},
			[]string{"/work/compose.yaml"},
			"secproj",
			"/work",
			empty_dotenv,
			nil,
		)
		defer if ok do destroy_compose_project(&proj)
		defer delete(err_msg)
		testing.expectf(t, !ok, "expected rejection for F-01 case '%s'", tc.name)
	}

	// Verify safe Compose emits --image=<ref> for run/oneoff and -- before context for build.
	good_yaml := `
services:
  app:
    image: alpine:3.21
    build: ./app
    command: ["echo", "ok"]
`
	proj, perr, pok := parse_compose_documents(
		[]string{good_yaml},
		[]string{"/work"},
		[]string{"/work/compose.yaml"},
		"secproj",
		"/work",
		empty_dotenv,
		nil,
	)
	defer if pok do destroy_compose_project(&proj)
	defer delete(perr)
	testing.expectf(t, pok, "valid compose parse failed: %s", perr)
	if !pok do return

	run_args, rerr, rok := build_service_run_args(&proj, &proj.services[0])
	defer destroy_compose_string_list(&run_args)
	defer delete(rerr)
	testing.expectf(t, rok, "build_service_run_args failed: %s", rerr)
	found_img_flag := false
	for a in run_args {
		if a == "--image=alpine:3.21" {
			found_img_flag = true
		}
	}
	testing.expect(t, found_img_flag, "build_service_run_args emits --image=alpine:3.21")

	bargs, berr, bok := build_service_build_args(&proj, &proj.services[0], false, nil)
	defer destroy_compose_string_list(&bargs)
	defer delete(berr)
	testing.expectf(t, bok, "build_service_build_args failed: %s", berr)
	testing.expect(t, len(bargs) >= 2 && bargs[len(bargs) - 2] == "--" && bargs[len(bargs) - 1] == "/work/app", "build args separate context with --")

	// Verify `dokar run --image=<ref>` parses cleanly and rejects smuggling.
	ro1, rok1 := parse_run_args_with_context([]string{"--image=alpine:3.21", "--", "sh", "-c", "id"}, nil, "/work")
	defer destroy_run_cli_options(&ro1)
	testing.expectf(t, rok1 && ro1.has_image_ref && ro1.image_ref == "alpine:3.21" && len(ro1.command) == 3, "run --image=... parses cleanly: %s", ro1.err_msg)

	ro_bad1, rok_bad1 := parse_run_args_with_context([]string{"--image=/tmp/evil.img"}, nil, "/work")
	defer destroy_run_cli_options(&ro_bad1)
	testing.expect(t, !rok_bad1, "run --image rejects .img rootfs path")

	ro_bad2, rok_bad2 := parse_run_args_with_context([]string{"--image=--kernel=/tmp/k"}, nil, "/work")
	defer destroy_run_cli_options(&ro_bad2)
	testing.expect(t, !rok_bad2, "run --image rejects leading dash")

	// Verify `dokar pull --image=<ref>` and `-- <ref>`.
	po1, pok1 := parse_pull_args([]string{"--image=alpine:3.21"})
	testing.expect(t, pok1 && po1.image_ref == "alpine:3.21", "pull --image=... succeeds")
	po2, pok2 := parse_pull_args([]string{"--", "alpine:3.21"})
	testing.expect(t, pok2 && po2.image_ref == "alpine:3.21", "pull -- <ref> succeeds")
	_, pok3 := parse_pull_args([]string{"--image=--evil"})
	testing.expect(t, !pok3, "pull --image rejects leading dash")
	_, pok4 := parse_pull_args([]string{"--image=/tmp/a.img"})
	testing.expect(t, !pok4, "pull --image rejects .img path")

	// Verify `dokar exec -- <container> -- <cmd...>`.
	eo, eok := parse_exec_args_with_env([]string{"-i", "--", "mybox", "--", "echo", "hi"}, nil)
	defer destroy_exec_cli_options(&eo)
	testing.expectf(t, eok && eo.container == "mybox" && len(eo.command) == 2 && eo.command[0] == "echo", "exec -- <container> -- <cmd>: %s", eo.err_msg)
}

@(test)
test_security_f02_nul_byte_rejection_across_ingress :: proc(t: ^testing.T) {
	// 1. parse_env_file_contents rejects raw NUL byte
	envs := make([dynamic]string)
	defer {
		for e in envs do delete(e)
		delete(envs)
	}
	ef_err, ef_ok := parse_env_file_contents("FOO=bar\x00baz\n", nil, &envs)
	defer delete(ef_err)
	testing.expect(t, !ef_ok, "parse_env_file_contents rejects NUL byte")

	// 2. append_env_flag rejects NUL byte in spec and in looked-up value
	testing.expect(t, !append_env_flag(&envs, "KEY=val\x00x", nil), "append_env_flag rejects NUL in value")
	nul_lookup :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		_ = key
		return strings.clone("abc\x00def", allocator), true
	}
	testing.expect(t, !append_env_flag(&envs, "SECRET", nul_lookup), "append_env_flag rejects NUL from host env")

	// 3. CLI --workdir, --hostname, --entrypoint reject NUL bytes
	ro_w, ok_w := parse_run_args_with_context([]string{"-w", "/app\x00/etc", "alpine"}, nil, "/work")
	defer destroy_run_cli_options(&ro_w)
	testing.expect(t, !ok_w, "run --workdir rejects NUL")

	ro_h, ok_h := parse_run_args_with_context([]string{"--hostname", "box\x00name", "alpine"}, nil, "/work")
	defer destroy_run_cli_options(&ro_h)
	testing.expect(t, !ok_h, "run --hostname rejects NUL")

	ro_ep, ok_ep := parse_run_args_with_context([]string{"--entrypoint", "/bin/sh\x00-c", "alpine"}, nil, "/work")
	defer destroy_run_cli_options(&ro_ep)
	testing.expect(t, !ok_ep, "run --entrypoint rejects NUL")

	eo_w, ok_ew := parse_exec_args_with_env([]string{"-w", "/tmp\x00bad", "mybox", "ls"}, nil)
	defer destroy_exec_cli_options(&eo_w)
	testing.expect(t, !ok_ew, "exec --workdir rejects NUL")

	// 4. YAML parser rejects raw NUL, \0, and \u0000 escapes
	n1, e1, ok1 := yaml_parse("a: \"hello\\0world\"\n")
	defer yaml_node_destroy(&n1)
	defer delete(e1)
	testing.expect(t, !ok1, "yaml_parse rejects \\0 escape")

	n2, e2, ok2 := yaml_parse("a: \"hello\\u0000world\"\n")
	defer yaml_node_destroy(&n2)
	defer delete(e2)
	testing.expect(t, !ok2, "yaml_parse rejects \\u0000 escape")

	n3, e3, ok3 := yaml_parse("a: hello\x00world\n")
	defer yaml_node_destroy(&n3)
	defer delete(e3)
	testing.expect(t, !ok3, "yaml_parse rejects raw NUL")

	// 5. parse_compose_dotenv rejects raw NUL and \0 escape
	dotenv := make(map[string]string)
	defer destroy_string_map(&dotenv)
	de1, dok1 := parse_compose_dotenv("A=\"foo\\0bar\"\n", &dotenv)
	defer delete(de1)
	testing.expect(t, !dok1, "parse_compose_dotenv rejects \\0 escape")

	de2, dok2 := parse_compose_dotenv("A=foo\x00bar\n", &dotenv)
	defer delete(de2)
	testing.expect(t, !dok2, "parse_compose_dotenv rejects raw NUL")
}

@(test)
test_security_f04_f07_state_validation_cleanup_bounds_perms_and_pid_guard :: proc(t: ^testing.T) {
	// 1. Strict container ID validation
	testing.expect(t, is_valid_container_id("0123456789ab"), "12-char hex valid")
	testing.expect(t, is_valid_container_id("abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"), "64-char hex valid")
	testing.expect(t, !is_valid_container_id("0123456789a"), "11-char rejected")
	testing.expect(t, !is_valid_container_id("ABCDEF012345"), "uppercase rejected")
	testing.expect(t, !is_valid_container_id("../0123456789ab"), "traversal rejected")
	testing.expect(t, !is_valid_container_id("0123456789ag"), "non-hex rejected")

	base := fmt.aprintf("/tmp/dokar_sec_f04_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	env := Env_Paths{dokar_home = base}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	run_dir := resolve_ephemeral_run_dir(env)
	defer delete(run_dir)
	storage_root := resolve_container_storage_root(env)
	defer delete(storage_root)
	_ = ensure_private_dir(storage_root)

	// 2. Outside victim file & symlink trap MUST NOT be deleted by cleanup_container_storage
	victim_dir := fmt.aprintf("/tmp/dokar_sec_victim_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(victim_dir)
		delete(victim_dir)
	}
	_ = os.make_directory_all(victim_dir)
	victim_file := join_dir_file(victim_dir, "keep.txt")
	defer delete(victim_file)
	testing.expect(t, os.write_entire_file(victim_file, transmute([]u8)string("precious")) == nil, "create victim file")

	// Create symlink inside run/logs pointing to victim_file
	logs_dir := resolve_logs_dir(env)
	defer delete(logs_dir)
	_ = ensure_private_dir(logs_dir)
	sym_log := join_dir_file(logs_dir, "112233445566.log")
	defer delete(sym_log)
	cvictim := strings.clone_to_cstring(victim_file)
	defer delete(cvictim)
	csym := strings.clone_to_cstring(sym_log)
	defer delete(csym)
	testing.expect(t, posix.symlink(cvictim, csym) == .OK, "create symlink trap")

	evil_rec := Container_Record{
		id             = "112233445566",
		name           = "evil-box",
		pid            = 0,
		status         = "exited",
		log_path       = sym_log,
		exec_sock_path = victim_file,
		rootfs_path    = victim_file,
		rootfs_owned   = true,
	}
	p_saved, sok := save_container_record(cdir, evil_rec)
	defer delete(p_saved)
	testing.expect(t, sok, "save valid hex container record")

	// Check 0700 dir and 0600 state file permissions
	c_cdir := strings.clone_to_cstring(cdir)
	defer delete(c_cdir)
	st_dir: posix.stat_t
	testing.expect(t, posix.lstat(c_cdir, &st_dir) == .OK, "stat containers_dir")
	testing.expect_value(t, transmute(u16)st_dir.st_mode & 0o777, u16(0o700))

	c_saved := strings.clone_to_cstring(p_saved)
	defer delete(c_saved)
	st_file: posix.stat_t
	testing.expect(t, posix.lstat(c_saved, &st_file) == .OK, "stat state.json")
	testing.expect_value(t, transmute(u16)st_file.st_mode & 0o777, u16(0o600))

	cleanup_container_storage(cdir, evil_rec)
	testing.expect(t, os.is_file(victim_file), "cleanup_container_storage MUST NOT delete outside victim file or follow symlinks")

	// 3. list_containers_with rejects record whose JSON id != filename stem
	mismatch_path := join_dir_file(cdir, "aaaaaaaaaaaa.json")
	defer delete(mismatch_path)
	mismatch_json := `{"id":"bbbbbbbbbbbb","name":"spoof","pid":0,"status":"exited"}`
	testing.expect(t, os.write_entire_file(mismatch_path, transmute([]u8)mismatch_json) == nil, "write mismatched json")
	listed := list_all_containers(cdir)
	defer destroy_container_records(listed)
	for r in listed {
		testing.expect(t, r.name != "spoof", "mismatched filename/id record must be skipped")
	}

	// 4. Detached path guard rejects paths outside $DOKAR_HOME/run and symlinks
	real_run, rrok := canonicalize_state_dir(run_dir)
	defer delete(real_run)
	testing.expect(t, rrok, "canonicalize run_dir")
	allowed_run := [1]string{real_run}
	testing.expect(t, !is_path_parent_within_canonical_roots(victim_file, allowed_run[:]), "outside path rejected")
	testing.expect(t, !is_path_parent_within_canonical_roots(sym_log, allowed_run[:]), "symlink target rejected")
	good_log := join_dir_file(logs_dir, "good.log")
	defer delete(good_log)
	testing.expect(t, is_path_parent_within_canonical_roots(good_log, allowed_run[:]), "valid path inside run/ accepted")

	// 5. PID-reuse & proc_pidpath guard: default stop/kill/rm -f MUST NOT signal /bin/sleep!
	slp, serr := os.process_start(os.Process_Desc{command = {"/bin/sleep", "30"}})
	testing.expectf(t, serr == nil, "spawn sleep failed: %v", serr)
	if serr != nil do return
	defer {
		_ = os.process_kill(slp)
		_, _ = os.process_wait(slp)
	}

	start_usec, has_usec := get_pid_start_usec(i32(slp.pid))
	testing.expect(t, has_usec && start_usec > 0, "PROC_PIDTBSDINFO returns valid pid_start_usec")

	foreign_rec := Container_Record{
		id             = "fedcba987654",
		name           = "foreign-proc",
		pid            = i32(slp.pid),
		pid_start_usec = start_usec,
		image          = "alpine:3.21",
		command        = "sleep 30",
		created_unix   = time.to_unix_seconds(time.now()),
		status         = "running",
	}
	fp, fsok := save_container_record(cdir, foreign_rec)
	defer delete(fp)
	testing.expect(t, fsok, "save foreign_rec")

	// Reload and confirm pid_start_usec persisted
	reloaded, rlok := load_container_record(fp)
	defer destroy_container_record(&reloaded)
	testing.expect(t, rlok && reloaded.pid_start_usec == start_usec, "pid_start_usec round-tripped in JSON")

	// Default stop_containers_in_dir refuses because /bin/sleep != dokar
	stop_out, stop_code := stop_containers_in_dir(cdir, []string{"foreign-proc"}, 1)
	defer destroy_signal_outcomes(stop_out)
	testing.expect_value(t, stop_code, 1)
	testing.expect(t, is_pid_alive(i32(slp.pid)), "stop MUST NOT signal non-dokar process")

	// Default kill_containers_in_dir refuses because /bin/sleep != dokar
	kill_out, kill_code := kill_containers_in_dir(cdir, []string{"foreign-proc"}, .SIGKILL)
	defer destroy_signal_outcomes(kill_out)
	testing.expect_value(t, kill_code, 1)
	testing.expect(t, is_pid_alive(i32(slp.pid)), "kill MUST NOT signal non-dokar process")

	// Default rm -f cleans state WITHOUT signaling /bin/sleep!
	rm_out, rm_code := rm_containers_in_dir(cdir, []string{"foreign-proc"}, true)
	defer destroy_signal_outcomes(rm_out)
	testing.expect_value(t, rm_code, 0)
	testing.expect(t, is_pid_alive(i32(slp.pid)), "rm -f MUST NOT signal non-dokar process")

	// Also verify pid_start_usec mismatch fails verify_container_pid_for_signal
	wrong_start_rec := foreign_rec
	wrong_start_rec.pid_start_usec = start_usec + 12345
	testing.expect(t, !verify_container_pid_for_signal(wrong_start_rec), "mismatched pid_start_usec rejected")
}

@(test)
test_security_f06_yaml_billion_laughs_depth_and_interpolation_caps :: proc(t: ^testing.T) {
	// 1. Billion Laughs alias expansion bomb
	bomb := `
a: &a ["lol", "lol", "lol", "lol", "lol", "lol", "lol", "lol", "lol", "lol"]
b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]
c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]
d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]
e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]
f: [*e, *e, *e, *e, *e, *e, *e, *e, *e, *e]
`
	n1, e1, ok1 := yaml_parse(bomb)
	defer yaml_node_destroy(&n1)
	defer delete(e1)
	testing.expect(t, !ok1, "YAML Billion Laughs bomb must be rejected by node/size cap")

	// 2. Deep flow nesting (> 64)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 80 do strings.write_byte(&sb, '[')
	strings.write_string(&sb, "1")
	for _ in 0 ..< 80 do strings.write_byte(&sb, ']')
	n2, e2, ok2 := yaml_parse(strings.to_string(sb))
	defer yaml_node_destroy(&n2)
	defer delete(e2)
	testing.expect(t, !ok2, "deeply nested flow YAML (> 64) must be rejected")

	// 3. Deep block nesting (> 64)
	bsb := strings.builder_make()
	defer strings.builder_destroy(&bsb)
	for lvl in 0 ..< 75 {
		for _ in 0 ..< lvl * 2 do strings.write_byte(&bsb, ' ')
		fmt.sbprintf(&bsb, "k%d:\n", lvl)
	}
	for _ in 0 ..< 75 * 2 do strings.write_byte(&bsb, ' ')
	strings.write_string(&bsb, "leaf: 1\n")
	n3, e3, ok3 := yaml_parse(strings.to_string(bsb))
	defer yaml_node_destroy(&n3)
	defer delete(e3)
	testing.expect(t, !ok3, "deeply nested block YAML (> 64) must be rejected")

	// 4. Deep variable interpolation (> 64)
	isb := strings.builder_make()
	defer strings.builder_destroy(&isb)
	for _ in 0 ..< 72 do strings.write_string(&isb, "${UNSET:-")
	strings.write_string(&isb, "leaf")
	for _ in 0 ..< 72 do strings.write_byte(&isb, '}')
	dotenv := make(map[string]string)
	defer destroy_string_map(&dotenv)
	io1, ie1, iok1 := interpolate_compose_string(strings.to_string(isb), dotenv, nil)
	defer delete(io1)
	defer delete(ie1)
	testing.expect(t, !iok1, "deeply nested interpolation (> 64) must be rejected")

	// 5. Interpolation expanded string size cap (> 4 MiB)
	big_val := strings.repeat("A", 1024 * 1024)
	defer delete(big_val)
	upsert_string_map(&dotenv, "BIG", big_val)
	io2, ie2, iok2 := interpolate_compose_string("${BIG}${BIG}${BIG}${BIG}${BIG}", dotenv, nil)
	defer delete(io2)
	defer delete(ie2)
	testing.expect(t, !iok2, "interpolation exceeding 4 MiB cap must be rejected")
}

@(test)
test_security_f08_logs_strip_ansi_and_bidi :: proc(t: ^testing.T) {
	lo, lok := parse_logs_args([]string{"--strip-ansi", "mybox"})
	testing.expect(t, lok && lo.strip_ansi && lo.target == "mybox", "parse_logs_args accepts --strip-ansi")

	raw := "\x1b[31mRED\x1b[0m\t\x1b]52;c;ZXZpbA==\x07ok\u202ehidden\u2066iso\x01\x7f\n"
	clean := sanitize_log_bytes_strip_ansi(transmute([]u8)raw)
	defer delete(clean)
	testing.expect_value(t, string(clean), "RED\tokhiddeniso\n")
}

@(test)
test_security_f09_glob_linear_time_and_regex_nfa_caps :: proc(t: ^testing.T) {
	// 1. Pathological wildcard backtracking pattern must complete instantly
	pat := "*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b"
	txt := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	start := time.tick_now()
	matched := glob_match(pat, txt)
	elapsed_ms := time.duration_milliseconds(time.tick_since(start))
	testing.expect(t, !matched, "pathological glob must return false")
	testing.expectf(t, elapsed_ms < 50, "glob_match should finish in linear time, took %.2fms", elapsed_ms)

	// Normal globs still work accurately
	testing.expect(t, glob_match("app-[a-z]?*.log", "app-x1-prod.log"), "class + ? + * glob matches")
	testing.expect(t, !glob_match("app-[!0-9].log", "app-5.log"), "negated class glob rejects")
	testing.expect(t, glob_match(`a\*b`, "a*b"), "escaped star matches literal")
	testing.expect(t, !glob_match(`a\*b`, "axb"), "escaped star does not wildcard")

	// 2. Nested quantifier NFA blowup rejected by MAX_RX_INSTS (4096)
	m1, ok1 := regex_search("((a{20}){20}){20}", "aaaa")
	testing.expect(t, !ok1 && !m1, "nested quantifier NFA blowup must be rejected")

	// 3. Deep parenthesized nesting rejected by MAX_RX_DEPTH (32)
	dsb := strings.builder_make()
	defer strings.builder_destroy(&dsb)
	for _ in 0 ..< 40 do strings.write_byte(&dsb, '(')
	strings.write_byte(&dsb, 'a')
	for _ in 0 ..< 40 do strings.write_byte(&dsb, ')')
	m2, ok2 := regex_search(strings.to_string(dsb), "a")
	testing.expect(t, !ok2 && !m2, "deeply nested regex (> 32) must be rejected")
}

@(test)
test_security_f10_volume_size_refuses_symlinks_and_dedups_inodes :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_sec_f10_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	vol_dir := join_dir_file(base, "vol")
	defer delete(vol_dir)
	ext_dir := join_dir_file(base, "external")
	defer delete(ext_dir)
	_ = os.make_directory_all(vol_dir)
	_ = os.make_directory_all(ext_dir)

	// External 10 KiB file
	ext_file := join_dir_file(ext_dir, "big.bin")
	defer delete(ext_file)
	big_buf := make([]u8, 10240)
	defer delete(big_buf)
	testing.expect(t, os.write_entire_file(ext_file, big_buf) == nil, "write external file")

	// Real 100-byte file inside volume + hardlink to it
	f1 := join_dir_file(vol_dir, "real.bin")
	defer delete(f1)
	f2 := join_dir_file(vol_dir, "hardlink.bin")
	defer delete(f2)
	small_buf := make([]u8, 100)
	defer delete(small_buf)
	testing.expect(t, os.write_entire_file(f1, small_buf) == nil, "write real.bin")
	cf1 := strings.clone_to_cstring(f1); defer delete(cf1)
	cf2 := strings.clone_to_cstring(f2); defer delete(cf2)
	testing.expect(t, posix.link(cf1, cf2) == .OK, "create hardlink")

	// Symlink to external 10 KiB file AND symlink loop to vol_dir itself
	sym_ext := join_dir_file(vol_dir, "escape.bin")
	defer delete(sym_ext)
	sym_loop := join_dir_file(vol_dir, "loop_dir")
	defer delete(sym_loop)
	cext := strings.clone_to_cstring(ext_file); defer delete(cext)
	csym_ext := strings.clone_to_cstring(sym_ext); defer delete(csym_ext)
	cvol := strings.clone_to_cstring(vol_dir); defer delete(cvol)
	csym_loop := strings.clone_to_cstring(sym_loop); defer delete(csym_loop)
	testing.expect(t, posix.symlink(cext, csym_ext) == .OK, "symlink external")
	testing.expect(t, posix.symlink(cvol, csym_loop) == .OK, "symlink loop")

	sz := compute_dir_size_bytes(vol_dir)
	testing.expect_value(t, sz, u64(100))
}

@(test)
test_security_f11_compose_state_project_name_validation_and_perms :: proc(t: ^testing.T) {
	testing.expect(t, is_valid_compose_project_name("myapp_1-dev"), "valid compose project name")
	testing.expect(t, !is_valid_compose_project_name(""), "empty rejected")
	testing.expect(t, !is_valid_compose_project_name("../victim"), "traversal rejected")
	testing.expect(t, !is_valid_compose_project_name("-leading-dash"), "leading dash rejected")
	testing.expect(t, !is_valid_compose_project_name("UpperCase"), "uppercase rejected")
	testing.expect(t, !is_valid_compose_project_name("a/b"), "slash rejected")

	base := fmt.aprintf("/tmp/dokar_sec_f11_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	cdir := join_dir_file(base, "compose")
	defer delete(cdir)
	victim := join_dir_file(base, "victim")
	defer delete(victim)
	_ = os.make_directory_all(cdir)
	_ = os.make_directory_all(victim)

	// Traversal save & delete must be rejected and leave sibling `victim` intact
	serr, sok := save_compose_project_state(cdir, Compose_Project_State{name = "../victim"})
	defer delete(serr)
	testing.expect(t, !sok, "save_compose_project_state rejects ../victim")

	delete_compose_project_state(cdir, "../victim")
	testing.expect(t, os.is_dir(victim), "delete_compose_project_state must not traverse to sibling victim dir")

	// Valid save enforces 0700 dir and 0600 project.json
	serr2, sok2 := save_compose_project_state(cdir, Compose_Project_State{name = "demo_app"})
	defer delete(serr2)
	testing.expectf(t, sok2, "valid save_compose_project_state failed: %s", serr2)

	pfile := compose_project_state_path(cdir, "demo_app")
	defer delete(pfile)
	cpfile := strings.clone_to_cstring(pfile)
	defer delete(cpfile)
	st: posix.stat_t
	testing.expect(t, posix.lstat(cpfile, &st) == .OK, "stat project.json")
	testing.expect_value(t, transmute(u16)st.st_mode & 0o777, u16(0o600))

	ccdir := strings.clone_to_cstring(cdir)
	defer delete(ccdir)
	dst: posix.stat_t
	testing.expect(t, posix.lstat(ccdir, &dst) == .OK, "stat compose dir")
	testing.expect_value(t, transmute(u16)dst.st_mode & 0o777, u16(0o700))
}
