package dokar

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
exec_mock_lookup_env :: proc(key: string, allocator: mem.Allocator) -> (string, bool) {
	switch key {
	case "HOST_EXEC_VAR":
		return strings.clone("from-host-env", allocator), true
	case "INHERIT_ME":
		return strings.clone("inherited-val", allocator), true
	}
	return "", false
}

@(test)
test_parse_exec_args_flags_env_file_and_command_isolation :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar_exec_parse_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	_ = os.make_directory_all(tmp_dir)

	env_path := fmt.aprintf("%s/exec.env", tmp_dir)
	defer delete(env_path)
	env_content := "# comment\nFROM_FILE=1\nOVERRIDE=file_val\nINHERIT_ME\n"
	testing.expect(t, os.write_entire_file(env_path, transmute([]u8)env_content) == nil, "write exec.env")

	// Full flag set + combined -it + --env-file overridden by -e + flags after command preserved.
	o1, ok1 := parse_exec_args_with_env([]string{
		"-it",
		"-e", "OVERRIDE=cli_val",
		"-e", "HOST_EXEC_VAR",
		"--env-file", env_path,
		"-w", "/tmp",
		"-u", "1000:2000",
		"exec-box",
		"sh", "-c", "echo -i -t -d",
	}, exec_mock_lookup_env)
	defer destroy_exec_cli_options(&o1)
	testing.expectf(t, ok1, "parse_exec_args failed: %s", o1.err_msg)
	testing.expect_value(t, o1.interactive, true)
	testing.expect_value(t, o1.tty, true)
	testing.expect_value(t, o1.detach, false)
	testing.expect_value(t, o1.workdir, "/tmp")
	testing.expect_value(t, o1.has_uid, true)
	testing.expect_value(t, o1.uid, u32(1000))
	testing.expect_value(t, o1.has_gid, true)
	testing.expect_value(t, o1.gid, u32(2000))
	testing.expect_value(t, o1.container, "exec-box")
	testing.expect_value(t, len(o1.command), 3)
	if len(o1.command) == 3 {
		testing.expect_value(t, o1.command[0], "sh")
		testing.expect_value(t, o1.command[1], "-c")
		testing.expect_value(t, o1.command[2], "echo -i -t -d")
	}
	// Env precedence: --env-file entries first, explicit -e overrides OVERRIDE in place and appends HOST_EXEC_VAR.
	testing.expect_value(t, len(o1.envs), 4)
	if len(o1.envs) == 4 {
		testing.expect_value(t, o1.envs[0], "FROM_FILE=1")
		testing.expect_value(t, o1.envs[1], "OVERRIDE=cli_val")
		testing.expect_value(t, o1.envs[2], "INHERIT_ME=inherited-val")
		testing.expect_value(t, o1.envs[3], "HOST_EXEC_VAR=from-host-env")
	}

	// Combined -dit + explicit -- separator + numeric uid only.
	o2, ok2 := parse_exec_args_with_env([]string{
		"-dit", "--user=500", "--workdir=/var/tmp", "mybox", "--", "-flag-cmd", "arg1",
	}, exec_mock_lookup_env)
	defer destroy_exec_cli_options(&o2)
	testing.expect(t, ok2, "parse -dit with --")
	testing.expect(t, o2.detach && o2.interactive && o2.tty, "-dit sets all three")
	testing.expect(t, o2.has_uid && o2.uid == 500 && !o2.has_gid, "uid only")
	testing.expect_value(t, o2.workdir, "/var/tmp")
	testing.expect_value(t, o2.container, "mybox")
	testing.expect_value(t, len(o2.command), 2)
	if len(o2.command) == 2 {
		testing.expect_value(t, o2.command[0], "-flag-cmd")
	}

	// Named user specs in exec (-u nobody, --user=nobody:65534, -u 1000:nogroup).
	o3, ok3 := parse_exec_args_with_env([]string{"-u", "nobody:65534", "mybox", "id"}, exec_mock_lookup_env)
	defer destroy_exec_cli_options(&o3)
	testing.expect(t, ok3, "exec -u nobody:65534")
	testing.expect_value(t, o3.user_spec, "nobody:65534")
	testing.expect_value(t, o3.has_uid, false)
	testing.expect_value(t, o3.has_gid, true)
	testing.expect_value(t, o3.gid, u32(65534))

	// Error cases must return exit_code 125.
	bad_cases := [?][]string{
		{},
		{"only-container"},
		{"only-container", "--"},
		{"--unknown-flag", "box", "true"},
		{"-u", "", "box", "true"},
		{"-u", ":1000", "box", "true"},
		{"-u", "nobody:", "box", "true"},
		{"-u", "-1", "box", "true"},
		{"--env-file", "/tmp/does-not-exist-dokar-exec.env", "box", "true"},
	}
	for bad in bad_cases {
		bo, bok := parse_exec_args_with_env(bad, exec_mock_lookup_env)
		defer destroy_exec_cli_options(&bo)
		testing.expect(t, !bok, "invalid exec args must fail")
		testing.expect_value(t, bo.err_exit_code, 125)
	}
}

@(test)
test_resolve_exec_target_running_exited_missing_ambiguous :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_exec_target_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)

	now_unix := time.to_unix_seconds(time.now())
	self_pid := i32(posix.getpid())

	r1 := Container_Record{
		id           = "aaaa11110001",
		name         = "exec-live-1",
		pid          = self_pid,
		image        = "alpine",
		command      = "sleep 30",
		created_unix = now_unix,
		mem_mib      = 128,
		vcpus        = 1,
		network_mode = "user",
		status       = "running",
	}
	p1, ok1 := save_container_record(cdir, r1)
	defer delete(p1)
	testing.expect(t, ok1, "save r1")

	r2 := Container_Record{
		id           = "aaaa22220002",
		name         = "exec-live-2",
		pid          = self_pid,
		image        = "alpine",
		command      = "sleep 30",
		created_unix = now_unix,
		mem_mib      = 128,
		vcpus        = 1,
		network_mode = "user",
		status       = "running",
	}
	p2, ok2 := save_container_record(cdir, r2)
	defer delete(p2)
	testing.expect(t, ok2, "save r2")

	r3 := Container_Record{
		id            = "bbbb33330003",
		name          = "exec-exited",
		pid           = 0,
		image         = "alpine",
		command       = "true",
		created_unix  = now_unix - 10,
		finished_unix = now_unix - 2,
		mem_mib       = 128,
		vcpus         = 1,
		network_mode  = "user",
		detached      = true,
		status        = "exited",
		exit_code     = 0,
	}
	p3, ok3 := save_container_record(cdir, r3)
	defer delete(p3)
	testing.expect(t, ok3, "save r3")

	// 1. Live container by name & unique ID prefix succeeds and returns exec/<id>.sock path.
	info1, err1, code1, found1 := resolve_exec_target_in_dir(cdir, "exec-live-1")
	defer destroy_exec_target_info(&info1)
	defer delete(err1)
	testing.expectf(t, found1 && code1 == 0, "resolve live by name: %s", err1)
	testing.expect_value(t, info1.id, "aaaa11110001")
	testing.expect(t, strings.has_suffix(info1.exec_sock_path, "/run/exec/aaaa11110001.sock"), "exec sock path")

	info_pref, err_pref, code_pref, found_pref := resolve_exec_target_in_dir(cdir, "aaaa2")
	defer destroy_exec_target_info(&info_pref)
	defer delete(err_pref)
	testing.expect(t, found_pref && code_pref == 0 && info_pref.name == "exec-live-2", "resolve live by unique prefix")

	// 2. Exited container fails with exit 125 ("not running").
	info_ex, err_ex, code_ex, found_ex := resolve_exec_target_in_dir(cdir, "exec-exited")
	defer destroy_exec_target_info(&info_ex)
	defer delete(err_ex)
	testing.expect(t, !found_ex && code_ex == 125, "exited container rejected with 125")
	testing.expect(t, strings.contains(err_ex, "not running"), "exited error mentions not running")

	// 3. Ambiguous prefix fails with exit 125.
	info_amb, err_amb, code_amb, found_amb := resolve_exec_target_in_dir(cdir, "aaaa")
	defer destroy_exec_target_info(&info_amb)
	defer delete(err_amb)
	testing.expect(t, !found_amb && code_amb == 125, "ambiguous prefix rejected with 125")

	// 4. Missing container fails with exit 125.
	info_miss, err_miss, code_miss, found_miss := resolve_exec_target_in_dir(cdir, "nope")
	defer destroy_exec_target_info(&info_miss)
	defer delete(err_miss)
	testing.expect(t, !found_miss && code_miss == 125, "missing container rejected with 125")
}
