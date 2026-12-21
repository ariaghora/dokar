package dokar

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
test_parse_restart_policy_and_cli_conflicts :: proc(t: ^testing.T) {
	// Valid policies
	p_no, _, ok_no := parse_restart_policy("no")
	testing.expect(t, ok_no && p_no.kind == .No && p_no.max_retry_count == 0, "parse no")

	p_always, _, ok_always := parse_restart_policy("always")
	testing.expect(t, ok_always && p_always.kind == .Always && p_always.max_retry_count == 0, "parse always")

	p_us, _, ok_us := parse_restart_policy("unless-stopped")
	testing.expect(t, ok_us && p_us.kind == .Unless_Stopped && p_us.max_retry_count == 0, "parse unless-stopped")

	p_of, _, ok_of := parse_restart_policy("on-failure")
	testing.expect(t, ok_of && p_of.kind == .On_Failure && p_of.max_retry_count == 0, "parse on-failure unlimited")

	p_of2, _, ok_of2 := parse_restart_policy("on-failure:2")
	testing.expect(t, ok_of2 && p_of2.kind == .On_Failure && p_of2.max_retry_count == 2, "parse on-failure:2")

	p_of0, _, ok_of0 := parse_restart_policy("on-failure:0")
	testing.expect(t, ok_of0 && p_of0.kind == .On_Failure && p_of0.max_retry_count == 0, "parse on-failure:0")

	// Invalid policies
	bad_policies := [?]string{"", "never", "always:2", "unless-stopped:1", "on-failure:", "on-failure:-1", "on-failure:abc"}
	for bp in bad_policies {
		_, _, ok := parse_restart_policy(bp)
		testing.expect(t, !ok, fmt.tprintf("expected '%s' to be rejected", bp))
	}

	// CLI parsing of --restart with --restart=on-failure:3 and space-separated form
	opts, ok := parse_run_args({"--restart=on-failure:3", "alpine", "/bin/false"})
	defer destroy_run_cli_options(&opts)
	testing.expect(t, ok, "parse_run_args --restart=on-failure:3 succeeds")
	testing.expect_value(t, opts.restart_policy.kind, Restart_Policy_Kind.On_Failure)
	testing.expect_value(t, opts.restart_policy.max_retry_count, 3)

	// --rm + --restart=no is allowed
	opts_rm_no, ok_rm_no := parse_run_args({"--rm", "--restart", "no", "alpine", "/bin/true"})
	defer destroy_run_cli_options(&opts_rm_no)
	testing.expect(t, ok_rm_no, "--rm with --restart no is allowed")

	// --rm + active --restart policy is rejected with exit code 125
	opts_conflict, ok_conflict := parse_run_args({"--rm", "--restart", "always", "alpine", "/bin/true"})
	defer destroy_run_cli_options(&opts_conflict)
	testing.expect(t, !ok_conflict, "--rm with --restart always must fail")
	testing.expect_value(t, opts_conflict.err_exit_code, 125)
}

@(test)
test_restart_policy_decision_and_exponential_backoff :: proc(t: ^testing.T) {
	// no -> never restarts
	testing.expect(t, !should_restart_container({kind = .No}, 1, 0, false, false), "no never restarts")

	// always -> restarts on 0 and non-0, stops on explicit stop signal or manual stop
	testing.expect(t, should_restart_container({kind = .Always}, 0, 0, false, false), "always restarts on exit 0")
	testing.expect(t, should_restart_container({kind = .Always}, 1, 5, false, false), "always restarts on exit 1")
	testing.expect(t, !should_restart_container({kind = .Always}, 1, 0, true, false), "always stops on stop signal")
	testing.expect(t, !should_restart_container({kind = .Always}, 1, 0, false, true), "always stops on manual stop")

	// unless-stopped -> restarts unless manually stopped
	testing.expect(t, should_restart_container({kind = .Unless_Stopped}, 0, 0, false, false), "unless-stopped restarts normally")
	testing.expect(t, !should_restart_container({kind = .Unless_Stopped}, 1, 0, false, true), "unless-stopped respects manual stop")

	// on-failure:2 -> restarts on non-zero when restart_count < 2, stops on exit 0 or count == 2
	of2 := Restart_Policy{kind = .On_Failure, max_retry_count = 2}
	testing.expect(t, !should_restart_container(of2, 0, 0, false, false), "on-failure does not restart on exit 0")
	testing.expect(t, should_restart_container(of2, 1, 0, false, false), "on-failure:2 allows retry 1")
	testing.expect(t, should_restart_container(of2, 1, 1, false, false), "on-failure:2 allows retry 2")
	testing.expect(t, !should_restart_container(of2, 1, 2, false, false), "on-failure:2 stops after 2 retries")

	// on-failure (unlimited) -> restarts regardless of restart_count on non-zero exit
	of_unlim := Restart_Policy{kind = .On_Failure, max_retry_count = 0}
	testing.expect(t, should_restart_container(of_unlim, 2, 100, false, false), "on-failure unlimited retries")

	// Exponential backoff doubles and caps at RESTART_BACKOFF_MAX_MS, resets after 10s healthy run
	b := next_restart_backoff_ms(0, 50)
	testing.expect_value(t, b, RESTART_BACKOFF_INITIAL_MS)
	b = next_restart_backoff_ms(b, 50)
	testing.expect_value(t, b, RESTART_BACKOFF_INITIAL_MS * 2)
	b = next_restart_backoff_ms(b, 50)
	testing.expect_value(t, b, RESTART_BACKOFF_INITIAL_MS * 4)
	capped := next_restart_backoff_ms(RESTART_BACKOFF_MAX_MS, 50)
	testing.expect_value(t, capped, RESTART_BACKOFF_MAX_MS)
	reset := next_restart_backoff_ms(32_000, RESTART_HEALTHY_RESET_MS)
	testing.expect_value(t, reset, RESTART_BACKOFF_INITIAL_MS)
}

@(test)
test_parse_add_host_spec_and_cli_validation :: proc(t: ^testing.T) {
	eh1, err1, ok1 := parse_add_host_spec("api.local:10.0.2.2")
	defer { destroy_extra_host(&eh1); delete(err1) }
	testing.expect(t, ok1, "parse api.local:10.0.2.2")
	testing.expect_value(t, eh1.hostname, "api.local")
	testing.expect_value(t, eh1.ip, [4]u8{10, 0, 2, 2})

	eh2, err2, ok2 := parse_add_host_spec("host.local:host-gateway")
	defer { destroy_extra_host(&eh2); delete(err2) }
	testing.expect(t, ok2, "parse host.local:host-gateway")
	testing.expect_value(t, eh2.hostname, "host.local")
	testing.expect_value(t, eh2.ip, [4]u8{10, 0, 2, 2})

	eh3, err3, ok3 := parse_add_host_spec("my_svc.internal:192.168.50.10")
	defer { destroy_extra_host(&eh3); delete(err3) }
	testing.expect(t, ok3, "parse underscore service hostname")
	testing.expect_value(t, eh3.ip, [4]u8{192, 168, 50, 10})

	bad_specs := [?]string{
		"",
		"no-colon",
		":10.0.2.2",
		"api.local:",
		"api.local:999.0.0.1",
		"api.local:10.0.2",
		"api.local:10.0.2.2.1",
		"api.local:::1",
		"-bad.local:10.0.2.2",
		"bad..local:10.0.2.2",
		".leading:10.0.2.2",
		"bad host:10.0.2.2",
	}
	for bs in bad_specs {
		eh, emsg, ok := parse_add_host_spec(bs)
		destroy_extra_host(&eh)
		delete(emsg)
		testing.expect(t, !ok, fmt.tprintf("expected --add-host '%s' to fail", bs))
	}

	// Repeatable --add-host in parse_run_args
	opts, ok := parse_run_args({
		"--add-host", "api.local:10.0.2.2",
		"--add-host=host.local:host-gateway",
		"alpine", "/bin/true",
	})
	defer destroy_run_cli_options(&opts)
	testing.expect(t, ok, "repeatable --add-host succeeds")
	testing.expect_value(t, len(opts.extra_hosts), 2)
	if len(opts.extra_hosts) == 2 {
		testing.expect_value(t, opts.extra_hosts[0].hostname, "api.local")
		testing.expect_value(t, opts.extra_hosts[1].hostname, "host.local")
		testing.expect_value(t, opts.extra_hosts[1].ip, [4]u8{10, 0, 2, 2})
	}
}

@(test)
test_parse_tmpfs_spec_and_cli_validation :: proc(t: ^testing.T) {
	tm1, err1, ok1 := parse_tmpfs_spec("/run:rw,size=16m")
	defer { destroy_tmpfs_mount(&tm1); delete(err1) }
	testing.expect(t, ok1, "parse /run:rw,size=16m")
	testing.expect_value(t, tm1.guest_path, "/run")
	testing.expect_value(t, tm1.read_only, false)
	testing.expect_value(t, tm1.data_opts, "size=16m")
	testing.expect_value(t, tm1.raw_opts, "rw,size=16m")

	tm2, err2, ok2 := parse_tmpfs_spec("/var/cache/:ro,noexec,nosuid,nodev,size=65536b,mode=1777")
	defer { destroy_tmpfs_mount(&tm2); delete(err2) }
	testing.expect(t, ok2, "parse full tmpfs options")
	testing.expect_value(t, tm2.guest_path, "/var/cache")
	testing.expect_value(t, tm2.read_only, true)
	testing.expect_value(t, tm2.noexec, true)
	testing.expect_value(t, tm2.nosuid, true)
	testing.expect_value(t, tm2.nodev, true)
	testing.expect_value(t, tm2.data_opts, "size=65536,mode=1777")

	tm3, err3, ok3 := parse_tmpfs_spec("/tmp")
	defer { destroy_tmpfs_mount(&tm3); delete(err3) }
	testing.expect(t, ok3, "parse bare /tmp")
	testing.expect_value(t, tm3.guest_path, "/tmp")
	testing.expect_value(t, tm3.data_opts, "")
	testing.expect_value(t, tm3.raw_opts, "")

	bad_tmpfs := [?]string{
		"",
		"relative/path",
		"/",
		"/run:",
		"/run:ro,rw",
		"/run:size=0",
		"/run:size=-4m",
		"/run:size=101%",
		"/run:size=16x",
		"/run:mode=888",
		"/run:mode=07777",
		"/run:unknownopt",
		"/run:rw:extra",
	}
	for bt in bad_tmpfs {
		tm, emsg, ok := parse_tmpfs_spec(bt)
		destroy_tmpfs_mount(&tm)
		delete(emsg)
		testing.expect(t, !ok, fmt.tprintf("expected --tmpfs '%s' to fail", bt))
	}

	// Duplicate --tmpfs target rejected
	opts_dup, ok_dup := parse_run_args({"--tmpfs", "/run", "--tmpfs=/run:size=8m", "alpine", "/bin/true"})
	defer destroy_run_cli_options(&opts_dup)
	testing.expect(t, !ok_dup && opts_dup.err_exit_code == 125, "duplicate --tmpfs target must fail with 125")

	// Conflict between --tmpfs and -v on same destination rejected
	opts_vc, ok_vc := parse_run_args({"-v", "mydata:/run", "--tmpfs", "/run", "alpine", "/bin/true"})
	defer destroy_run_cli_options(&opts_vc)
	testing.expect(t, !ok_vc && opts_vc.err_exit_code == 125, "conflicting --tmpfs and -v destination must fail with 125")
}

@(test)
test_runtime_flags_state_roundtrip_inspect_and_fg_log_lifecycle :: proc(t: ^testing.T) {
	tag := fmt.aprintf("dokar-rtflags-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(tag)
	base_dir := fmt.aprintf("/tmp/%s", tag)
	defer delete(base_dir)
	defer _ = os.remove_all(base_dir)

	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	storage_root := resolve_container_storage_root(env)
	defer delete(storage_root)

	// 1. Non---rm foreground container: console.log under $DOKAR_HOME/containers/<id>/console.log survives exit.
	fg_id := "aa11bb22cc33"
	fg_log := container_console_log_path(storage_root, fg_id)
	defer delete(fg_log)
	testing.expect(t, strings.has_suffix(fg_log, "/containers/aa11bb22cc33/console.log"), "foreground log path layout")
	_ = os.make_directory_all(fg_log[:strings.last_index_byte(fg_log, '/')])
	testing.expect(t, os.write_entire_file(fg_log, transmute([]u8)string("fg line 1\nfg line 2\n")) == nil, "write fg console.log")

	extra_hosts := [?]string{"api.local:10.0.2.2", "host.local:10.0.2.2"}
	tmpfs_specs := [?]string{"/run:rw,size=16m", "/tmp"}
	replay := Container_Replay_Config{
		restart_policy = Restart_Policy{kind = .On_Failure, max_retry_count = 2},
		extra_hosts    = extra_hosts[:],
		tmpfs_specs    = tmpfs_specs[:],
	}

	h, rerr, rmsg := register_container_state(
		cdir,
		"fg-svc",
		i32(posix.getpid()),
		"alpine",
		"sh -c 'exit 1'",
		128,
		nil,
		"user",
		true,
		false,
		false,
		context.allocator,
		nil,
		1,
		false, // foreground!
		false, // non---rm!
		fg_log,
		fg_id,
		"fg-svc",
		"",
		replay,
	)
	delete(rmsg)
	testing.expect_value(t, rerr, Container_Register_Error.None)

	testing.expect(t, update_container_restart_count(cdir, fg_id, 2), "update restart count")
	testing.expect(t, mark_container_manually_stopped(cdir, fg_id, true), "mark manually stopped")
	testing.expect(t, is_container_manually_stopped(cdir, fg_id), "read manually stopped")

	// Finish container state -> retains record & foreground console.log
	finish_container_state(&h, 1)
	testing.expect(t, os.is_file(fg_log), "non---rm foreground console.log must persist after exit")

	// Verify dokar logs reads foreground console.log
	log_bytes, log_err, log_ok := read_container_logs_in_dir(cdir, "fg-svc", true, 0)
	defer { delete(log_bytes); delete(log_err) }
	testing.expect(t, log_ok, "read_container_logs_in_dir reads foreground log")
	testing.expect_value(t, string(log_bytes), "fg line 1\nfg line 2\n")

	// Verify dokar inspect JSON includes RestartCount, HostConfig.RestartPolicy, ExtraHosts, Tmpfs
	recs := list_all_containers(cdir)
	defer destroy_container_records(recs)
	testing.expect_value(t, len(recs), 1)
	if len(recs) == 1 {
		testing.expect_value(t, recs[0].restart_policy.kind, Restart_Policy_Kind.On_Failure)
		testing.expect_value(t, recs[0].restart_policy.max_retry_count, 2)
		testing.expect_value(t, recs[0].restart_count, 2)
		testing.expect_value(t, recs[0].manually_stopped, true)
		testing.expect_value(t, len(recs[0].extra_hosts), 2)
		testing.expect_value(t, len(recs[0].tmpfs_specs), 2)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		append_container_inspect_json(&sb, recs[0])
		jstr := strings.to_string(sb)
		val, jerr := json.parse(transmute([]u8)jstr, parse_integers = true)
		testing.expect_value(t, jerr, json.Error.None)
		if jerr == .None {
			defer json.destroy_value(val)
			obj := val.(json.Object)
			testing.expect_value(t, obj["RestartCount"].(json.Integer), json.Integer(2))
			hc := obj["HostConfig"].(json.Object)
			rp := hc["RestartPolicy"].(json.Object)
			testing.expect_value(t, rp["Name"].(json.String), "on-failure")
			testing.expect_value(t, rp["MaximumRetryCount"].(json.Integer), json.Integer(2))
			ehs := hc["ExtraHosts"].(json.Array)
			testing.expect_value(t, len(ehs), 2)
			testing.expect_value(t, ehs[0].(json.String), "api.local:10.0.2.2")
			tfs := hc["Tmpfs"].(json.Object)
			testing.expect_value(t, tfs["/run"].(json.String), "rw,size=16m")
			testing.expect_value(t, tfs["/tmp"].(json.String), "")
		}
	}

	// Restarting resets manually_stopped and restart_count
	testing.expect(t, update_container_running_state(cdir, fg_id, i32(posix.getpid()), nil, fg_log, "", false), "update_container_running_state")
	testing.expect(t, !is_container_manually_stopped(cdir, fg_id), "update_container_running_state resets manually_stopped")

	// 2. --rm foreground container cleans up console.log and empty container dir on exit.
	rm_id := "dd44ee55ff66"
	rm_log := container_console_log_path(storage_root, rm_id)
	defer delete(rm_log)
	rm_dir := container_storage_dir(storage_root, rm_id)
	defer delete(rm_dir)
	_ = os.make_directory_all(rm_dir)
	testing.expect(t, os.write_entire_file(rm_log, transmute([]u8)string("ephemeral\n")) == nil, "write --rm console.log")

	h_rm, rm_err, rm_msg := register_container_state(
		cdir,
		"rm-fg",
		i32(posix.getpid()),
		"alpine",
		"echo hi",
		128,
		nil,
		"user",
		false,
		true,
		false,
		context.allocator,
		nil,
		1,
		false, // foreground
		true,  // --rm!
		rm_log,
		rm_id,
		"rm-fg",
	)
	delete(rm_msg)
	testing.expect_value(t, rm_err, Container_Register_Error.None)
	finish_container_state(&h_rm, 0)
	testing.expect(t, !os.is_file(rm_log), "--rm foreground console.log must be deleted on exit")
	testing.expect(t, !os.is_dir(rm_dir), "--rm empty container dir must be deleted on exit")
}
