package dokar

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

@(private = "file")
hc_test_always_alive :: proc(pid: i32) -> bool {
	return pid > 0
}

@(test)
test_healthcheck_duration_parser :: proc(t: ^testing.T) {
	ns, ok := parse_healthcheck_duration_ns("0s")
	testing.expect(t, ok && ns == 0, "0s must parse to 0")

	ns, ok = parse_healthcheck_duration_ns("0")
	testing.expect(t, ok && ns == 0, "0 must parse to 0")

	ns, ok = parse_healthcheck_duration_ns("500ms")
	testing.expect(t, ok && ns == 500_000_000, "500ms")

	ns, ok = parse_healthcheck_duration_ns("2s")
	testing.expect(t, ok && ns == 2_000_000_000, "2s")

	ns, ok = parse_healthcheck_duration_ns("1m30s")
	testing.expect(t, ok && ns == 90_000_000_000, "1m30s")

	ns, ok = parse_healthcheck_duration_ns("1h")
	testing.expect(t, ok && ns == 3_600_000_000_000, "1h")

	ns, ok = parse_healthcheck_duration_ns("1.5s")
	testing.expect(t, ok && ns == 1_500_000_000, "1.5s")

	ns, ok = parse_healthcheck_duration_ns("250us")
	testing.expect(t, ok && ns == 250_000, "250us")

	ns, ok = parse_healthcheck_duration_ns("100ns")
	testing.expect(t, ok && ns == 100, "100ns")

	invalid_cases := [?]string{"", "-1s", "+5s", "abc", "30", "5d", "10s-1s", "s", ".s"}
	for bad in invalid_cases {
		_, bok := parse_healthcheck_duration_ns(bad)
		testing.expectf(t, !bok, "invalid duration '%s' must be rejected", bad)
	}
}

@(test)
test_healthcheck_state_machine_full_lifecycle :: proc(t: ^testing.T) {
	sec :: i64(1_000_000_000)
	test_cmd := [?]string{"CMD-SHELL", "test -f /tmp/ready"}
	cfg := Healthcheck_Config{
		test              = test_cmd[:],
		interval_ns       = 10 * sec,
		timeout_ns        = 2 * sec,
		start_period_ns   = 5 * sec,
		start_interval_ns = 1 * sec,
		retries           = 2,
	}

	m: Health_Machine
	health_machine_init(&m, cfg)
	defer health_machine_destroy(&m)

	// Initial state is starting, failing_streak = 0, next delay uses start_interval during start_period.
	testing.expect_value(t, m.status, Health_Status.Starting)
	testing.expect_value(t, m.failing_streak, 0)
	testing.expect_value(t, health_machine_next_delay_ns(&m, 0), 1 * sec)
	testing.expect_value(t, health_machine_next_delay_ns(&m, 4 * sec), 1 * sec)
	testing.expect_value(t, health_machine_next_delay_ns(&m, 5 * sec), 10 * sec)

	// When start_interval == 0, fall back to interval during start_period.
	cfg_zero_si := cfg
	cfg_zero_si.start_interval_ns = 0
	m_zero: Health_Machine
	health_machine_init(&m_zero, cfg_zero_si)
	defer health_machine_destroy(&m_zero)
	testing.expect_value(t, health_machine_next_delay_ns(&m_zero, 1 * sec), 10 * sec)

	base_ts :: i64(1_700_000_000) * sec

	// Probe 1 & 2 fail during start_period: recorded in log, stay starting, failing_streak stays 0.
	health_machine_apply_probe(&m, Health_Probe_Result{
		start_unix_ns = base_ts + 1 * sec,
		end_unix_ns   = base_ts + 1 * sec + 50_000_000,
		exit_code     = 1,
		output        = "not ready yet",
	}, 1 * sec)
	testing.expect_value(t, m.status, Health_Status.Starting)
	testing.expect_value(t, m.failing_streak, 0)
	testing.expect_value(t, len(m.log), 1)

	health_machine_apply_probe(&m, Health_Probe_Result{
		start_unix_ns = base_ts + 2 * sec,
		end_unix_ns   = base_ts + 4 * sec,
		timed_out     = true,
		output        = "partial",
	}, 2 * sec)
	testing.expect_value(t, m.status, Health_Status.Starting)
	testing.expect_value(t, m.failing_streak, 0)
	testing.expect_value(t, len(m.log), 2)
	testing.expect_value(t, m.log[1].exit_code, -1)
	testing.expect(t, strings.contains(m.log[1].output, "timeout"), "timeout note recorded")

	// Probe 3 succeeds (exit 0) STILL inside start_period -> immediately transitions to healthy,
	// failing_streak = 0, and subsequent probes switch to regular interval (10s).
	health_machine_apply_probe(&m, Health_Probe_Result{
		start_unix_ns = base_ts + 3 * sec,
		end_unix_ns   = base_ts + 3 * sec + 10_000_000,
		exit_code     = 0,
		output        = "ok",
	}, 3 * sec)
	testing.expect_value(t, m.status, Health_Status.Healthy)
	testing.expect_value(t, m.failing_streak, 0)
	testing.expect_value(t, health_machine_next_delay_ns(&m, 3 * sec), 10 * sec)

	// Probe 4 returns exit code 2 (reserved by Docker spec): logged, NO state transition or streak change.
	health_machine_apply_probe(&m, Health_Probe_Result{
		start_unix_ns = base_ts + 13 * sec,
		end_unix_ns   = base_ts + 13 * sec + 10_000_000,
		exit_code     = 2,
		output        = "reserved exit 2",
	}, 13 * sec)
	testing.expect_value(t, m.status, Health_Status.Healthy)
	testing.expect_value(t, m.failing_streak, 0)
	testing.expect_value(t, len(m.log), 4)
	testing.expect_value(t, m.log[3].exit_code, 2)

	// Probe 5 fails (exit 1): failing_streak = 1 (< retries=2), stays healthy.
	health_machine_apply_probe(&m, Health_Probe_Result{
		start_unix_ns = base_ts + 23 * sec,
		end_unix_ns   = base_ts + 23 * sec + 10_000_000,
		exit_code     = 1,
		output        = "fail-1",
	}, 23 * sec)
	testing.expect_value(t, m.status, Health_Status.Healthy)
	testing.expect_value(t, m.failing_streak, 1)
	testing.expect_value(t, len(m.log), 5)

	// Probe 6 fails (timeout) with oversized output (> 4096 bytes):
	// failing_streak = 2 >= retries -> unhealthy!
	// Log ring stays capped at 5 entries (oldest dropped) and output truncated to 4096 bytes.
	huge_out := strings.repeat("A", 6000)
	defer delete(huge_out)
	health_machine_apply_probe(&m, Health_Probe_Result{
		start_unix_ns = base_ts + 33 * sec,
		end_unix_ns   = base_ts + 35 * sec,
		timed_out     = true,
		output        = huge_out,
	}, 33 * sec)
	testing.expect_value(t, m.status, Health_Status.Unhealthy)
	testing.expect_value(t, m.failing_streak, 2)
	testing.expect_value(t, len(m.log), HEALTHCHECK_MAX_LOG_ENTRIES)
	testing.expect_value(t, m.log[0].exit_code, -1) // oldest ("not ready yet") dropped; entry 1 is now at index 0
	testing.expect_value(t, m.log[4].exit_code, -1)
	testing.expect_value(t, len(m.log[4].output), HEALTHCHECK_MAX_OUTPUT_BYTES)

	// Probe 7 succeeds (exit 0): recovers from unhealthy -> healthy, resets failing_streak to 0.
	normal_huge := strings.repeat("B", 5000)
	defer delete(normal_huge)
	health_machine_apply_probe(&m, Health_Probe_Result{
		start_unix_ns = base_ts + 45 * sec,
		end_unix_ns   = base_ts + 45 * sec + 5_000_000,
		exit_code     = 0,
		output        = normal_huge,
	}, 45 * sec)
	testing.expect_value(t, m.status, Health_Status.Healthy)
	testing.expect_value(t, m.failing_streak, 0)
	testing.expect_value(t, len(m.log), HEALTHCHECK_MAX_LOG_ENTRIES)
	testing.expect_value(t, len(m.log[4].output), HEALTHCHECK_MAX_OUTPUT_BYTES)
}

@(test)
test_healthcheck_cli_flags_and_oci_inheritance :: proc(t: ^testing.T) {
	// 1. Valid CLI flags (both space-separated and = form)
	o1, ok1 := parse_run_args([]string{
		"--health-cmd", "test -f /tmp/ready",
		"--health-interval=1s",
		"--health-timeout", "500ms",
		"--health-start-period=2s",
		"--health-start-interval", "250ms",
		"--health-retries=4",
		"alpine", "sleep", "30",
	})
	defer destroy_run_cli_options(&o1)
	testing.expect(t, ok1, "valid --health-* flags must parse")
	testing.expect(t, o1.healthcheck.has_cmd && o1.healthcheck.cmd == "test -f /tmp/ready", "health cmd")
	testing.expect_value(t, o1.healthcheck.interval_ns, i64(1_000_000_000))
	testing.expect_value(t, o1.healthcheck.timeout_ns, i64(500_000_000))
	testing.expect_value(t, o1.healthcheck.start_period_ns, i64(2_000_000_000))
	testing.expect_value(t, o1.healthcheck.start_interval_ns, i64(250_000_000))
	testing.expect_value(t, o1.healthcheck.retries, 4)

	// 2. Direct exec form via --health-test-json
	o2, ok2 := parse_run_args([]string{
		"--health-test-json", `["CMD","test","-f","/tmp/ok with spaces"]`,
		"alpine",
	})
	defer destroy_run_cli_options(&o2)
	testing.expect(t, ok2 && o2.healthcheck.has_exec_test, "valid --health-test-json")
	testing.expect_value(t, len(o2.healthcheck.exec_test), 4)
	testing.expect_value(t, o2.healthcheck.exec_test[0], "CMD")
	testing.expect_value(t, o2.healthcheck.exec_test[3], "/tmp/ok with spaces")

	// 3. Invalid durations, negative retries, and --no-healthcheck conflicts must exit 125
	bad_cases := [?][]string{
		{"--health-interval", "-2s", "alpine"},
		{"--health-timeout", "bogus", "alpine"},
		{"--health-start-period", "5days", "alpine"},
		{"--health-start-interval", "", "alpine"},
		{"--health-retries", "-1", "alpine"},
		{"--health-retries", "abc", "alpine"},
		{"--no-healthcheck", "--health-cmd", "true", "alpine"},
		{"--no-healthcheck", "--health-interval", "5s", "alpine"},
		{"--health-cmd", "true", "--health-test-json", `["CMD","true"]`, "alpine"},
		{"--health-test-json", `["INVALID","true"]`, "alpine"},
	}
	for bc in bad_cases {
		bo, bok := parse_run_args(bc)
		testing.expectf(t, !bok && bo.err_exit_code == 125, "expected exit 125 for %v, got ok=%v code=%d", bc, bok, bo.err_exit_code)
		destroy_run_cli_options(&bo)
	}

	// 4. OCI image inheritance + field-level CLI overrides + --no-healthcheck
	img_test := [?]string{"CMD-SHELL", "wget -qO- http://127.0.0.1:8080/health"}
	img_hc := oci.Healthcheck_Config{
		test           = img_test[:],
		interval       = 15_000_000_000,
		timeout        = 3_000_000_000,
		start_period   = 10_000_000_000,
		start_interval = 2_000_000_000,
		retries        = 5,
	}

	// Pure inheritance (no CLI flags)
	eff_inherited := resolve_effective_healthcheck(true, img_hc, Healthcheck_CLI_Flags{})
	defer destroy_healthcheck_config(&eff_inherited)
	testing.expect(t, healthcheck_is_active(eff_inherited), "inherited healthcheck active")
	testing.expect_value(t, len(eff_inherited.test), 2)
	testing.expect_value(t, eff_inherited.test[1], "wget -qO- http://127.0.0.1:8080/health")
	testing.expect_value(t, eff_inherited.interval_ns, i64(15_000_000_000))
	testing.expect_value(t, eff_inherited.retries, 5)

	// Partial CLI override (override interval + start-period to 0s, keep image test & retries)
	o_ov, ok_ov := parse_run_args([]string{"--health-interval", "2s", "--health-start-period", "0s", "alpine"})
	defer destroy_run_cli_options(&o_ov)
	testing.expect(t, ok_ov, "partial override parse")
	eff_ov := resolve_effective_healthcheck(true, img_hc, o_ov.healthcheck)
	defer destroy_healthcheck_config(&eff_ov)
	testing.expect(t, healthcheck_is_active(eff_ov), "override active")
	testing.expect_value(t, eff_ov.test[1], "wget -qO- http://127.0.0.1:8080/health")
	testing.expect_value(t, eff_ov.interval_ns, i64(2_000_000_000))
	testing.expect_value(t, eff_ov.start_period_ns, i64(0))
	testing.expect_value(t, eff_ov.retries, 5)

	// --no-healthcheck disables inherited image healthcheck
	o_no, ok_no := parse_run_args([]string{"--no-healthcheck", "alpine"})
	defer destroy_run_cli_options(&o_no)
	testing.expect(t, ok_no, "--no-healthcheck parse")
	eff_no := resolve_effective_healthcheck(true, img_hc, o_no.healthcheck)
	defer destroy_healthcheck_config(&eff_no)
	testing.expect(t, !healthcheck_is_active(eff_no) && eff_no.disabled, "--no-healthcheck disables inherited healthcheck")

	// Probe argv builder for CMD-SHELL vs CMD
	shell_buf: [3]string
	sh_argv, sh_ok := healthcheck_build_probe_argv(eff_inherited, &shell_buf)
	testing.expect(t, sh_ok && len(sh_argv) == 3 && sh_argv[0] == "/bin/sh" && sh_argv[1] == "-c", "CMD-SHELL argv")

	eff_exec := resolve_effective_healthcheck(false, {}, o2.healthcheck)
	defer destroy_healthcheck_config(&eff_exec)
	ex_argv, ex_ok := healthcheck_build_probe_argv(eff_exec, &shell_buf)
	testing.expect(t, ex_ok && len(ex_argv) == 3 && ex_argv[0] == "test" && ex_argv[2] == "/tmp/ok with spaces", "CMD exec argv preserved verbatim")
}

@(test)
test_healthcheck_container_record_roundtrip_and_atomic_update :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_hc_state_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base_dir)
		delete(base_dir)
	}
	cdir := join_dir_file(base_dir, "run/containers")
	defer delete(cdir)
	_ = os.make_directory_all(cdir)

	hc_test := [?]string{"CMD-SHELL", "test -f /tmp/ready"}
	hc_cfg := Healthcheck_Config{
		test              = hc_test[:],
		interval_ns       = 1_000_000_000,
		timeout_ns        = 500_000_000,
		start_period_ns   = 2_000_000_000,
		start_interval_ns = 500_000_000,
		retries           = 2,
	}
	ports := [?]string{"127.0.0.1:8080->80/tcp"}

	// Register container with active healthcheck -> initial state is "starting".
	h, rerr, rmsg := register_container_state(
		cdir, "hc-app", i32(posix.getpid()), "alpine", "sleep 60", 128,
		ports[:], "user", false, true, false, context.allocator,
		nil, 1, true, false, "", "", "", "/tmp/fake.sock",
		Container_Replay_Config{healthcheck = hc_cfg},
	)
	delete(rmsg)
	testing.expect_value(t, rerr, Container_Register_Error.None)
	cid := strings.clone(h.id)
	defer delete(cid)
	defer unregister_container_state(&h)

	loaded1, lok1 := load_container_record(h.state_path)
	testing.expect(t, lok1, "load initial registered record")
	defer destroy_container_record(&loaded1)
	testing.expect_value(t, loaded1.health.status, "starting")
	testing.expect_value(t, loaded1.healthcheck.interval_ns, i64(1_000_000_000))
	testing.expect_value(t, loaded1.healthcheck.retries, 2)
	testing.expect_value(t, len(loaded1.healthcheck.test), 2)

	// Atomic health update preserves ports & other fields.
	logs := [?]Health_Log_Entry{
		{start = "2026-12-22T09:00:00Z", end = "2026-12-22T09:00:00.05Z", exit_code = 0, output = "ready\n"},
	}
	uok := update_container_health(cdir, cid, Health_State{
		status         = "healthy",
		failing_streak = 0,
		log            = logs[:],
	})
	testing.expect(t, uok, "update_container_health succeeded")

	loaded2, lok2 := load_container_record(h.state_path)
	testing.expect(t, lok2, "load updated record")
	defer destroy_container_record(&loaded2)
	testing.expect_value(t, loaded2.health.status, "healthy")
	testing.expect_value(t, len(loaded2.health.log), 1)
	testing.expect_value(t, loaded2.health.log[0].output, "ready\n")
	testing.expect(t, len(loaded2.ports) == 1 && loaded2.ports[0] == "127.0.0.1:8080->80/tcp", "ports preserved")

	// Restart / update_container_running_state resets health to "starting" with empty log.
	rok := update_container_running_state(cdir, cid, i32(posix.getpid()), ports[:], "", "/tmp/fake.sock", true)
	testing.expect(t, rok, "update_container_running_state succeeded")
	loaded3, lok3 := load_container_record(h.state_path)
	testing.expect(t, lok3, "load restarted record")
	defer destroy_container_record(&loaded3)
	testing.expect_value(t, loaded3.health.status, "starting")
	testing.expect_value(t, len(loaded3.health.log), 0)

	// Backward compatibility: container without healthcheck has empty health state.
	h_plain, rerr2, rmsg2 := register_container_state(
		cdir, "plain-app", i32(posix.getpid()), "alpine", "sleep 60", 128,
		nil, "user", false, true, false,
	)
	delete(rmsg2)
	testing.expect_value(t, rerr2, Container_Register_Error.None)
	defer unregister_container_state(&h_plain)
	loaded_plain, lok_plain := load_container_record(h_plain.state_path)
	testing.expect(t, lok_plain, "load plain record")
	defer destroy_container_record(&loaded_plain)
	testing.expect_value(t, loaded_plain.health.status, "")
	testing.expect(t, !healthcheck_has_config(loaded_plain.healthcheck), "plain container has no healthcheck")
}

@(test)
test_healthcheck_ps_formatting_filter_and_inspect :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_hc_ps_inspect_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	_ = os.make_directory_all(cdir)

	now_unix := time.to_unix_seconds(time.now())
	self_pid := i32(posix.getpid())
	hc_test := [?]string{"CMD-SHELL", "test -f /tmp/ready"}
	hc_cfg := Healthcheck_Config{
		test              = hc_test[:],
		interval_ns       = 1_000_000_000,
		timeout_ns        = 500_000_000,
		start_period_ns   = 2_000_000_000,
		start_interval_ns = 500_000_000,
		retries           = 2,
	}
	hlog := [?]Health_Log_Entry{
		{start = "2026-12-22T09:00:00Z", end = "2026-12-22T09:00:01Z", exit_code = 1, output = "missing"},
	}

	rec_starting := Container_Record{
		id = "hc0000000001", name = "svc-starting", pid = self_pid, image = "alpine",
		command = "sleep 60", created_unix = now_unix - 10, mem_mib = 128, vcpus = 1,
		status = "running", healthcheck = hc_cfg, health = Health_State{status = "starting"},
	}
	rec_healthy := Container_Record{
		id = "hc0000000002", name = "svc-healthy", pid = self_pid, image = "alpine",
		command = "sleep 60", created_unix = now_unix - 20, mem_mib = 128, vcpus = 1,
		status = "running", healthcheck = hc_cfg, health = Health_State{status = "healthy"},
	}
	rec_unhealthy := Container_Record{
		id = "hc0000000003", name = "svc-unhealthy", pid = self_pid, image = "alpine",
		command = "sleep 60", created_unix = now_unix - 30, mem_mib = 128, vcpus = 1,
		status = "running", healthcheck = hc_cfg,
		health = Health_State{status = "unhealthy", failing_streak = 2, log = hlog[:]},
	}
	rec_none := Container_Record{
		id = "hc0000000004", name = "svc-plain", pid = self_pid, image = "alpine",
		command = "sleep 60", created_unix = now_unix - 40, mem_mib = 128, vcpus = 1,
		status = "running",
	}

	p1, s1 := save_container_record(cdir, rec_starting); delete(p1)
	p2, s2 := save_container_record(cdir, rec_healthy); delete(p2)
	p3, s3 := save_container_record(cdir, rec_unhealthy); delete(p3)
	p4, s4 := save_container_record(cdir, rec_none); delete(p4)
	testing.expect(t, s1 && s2 && s3 && s4, "saved test containers")

	recs := [?]Container_Record{rec_starting, rec_healthy, rec_unhealthy, rec_none}

	// Table output renders health suffix cleanly.
	tbl := format_ps_output(recs[:], PS_CLI_Options{}, now_unix)
	defer delete(tbl)
	testing.expect(t, strings.contains(tbl, "(health: starting)"), "ps table shows (health: starting)")
	testing.expect(t, strings.contains(tbl, "(healthy)"), "ps table shows (healthy)")
	testing.expect(t, strings.contains(tbl, "(unhealthy)"), "ps table shows (unhealthy)")

	// --format '{{.Names}}|{{.Status}}' reflects health status.
	ps_fmt_opts, pfok := parse_ps_args([]string{"--format", "{{.Names}}|{{.Status}}"})
	defer destroy_ps_cli_options(&ps_fmt_opts)
	testing.expect(t, pfok, "parse ps format")
	fmt_out, fmt_err, fmt_ok := format_ps_output_checked(recs[:], ps_fmt_opts, now_unix)
	defer delete(fmt_out)
	defer delete(fmt_err)
	testing.expect(t, fmt_ok, "format ps checked")
	testing.expect(t, strings.contains(fmt_out, "svc-starting|Up 10 seconds (health: starting)"), "format starting")
	testing.expect(t, strings.contains(fmt_out, "svc-healthy|Up 20 seconds (healthy)"), "format healthy")
	testing.expect(t, strings.contains(fmt_out, "svc-unhealthy|Up 30 seconds (unhealthy)"), "format unhealthy")
	testing.expect(t, strings.contains(fmt_out, "svc-plain|Up 40 seconds\n"), "format plain without suffix")

	// --filter health=unhealthy / health=none / invalid value
	f_unh, fok_unh := parse_ps_args([]string{"-f", "health=unhealthy", "--format", "{{.Names}}"})
	defer destroy_ps_cli_options(&f_unh)
	testing.expect(t, fok_unh, "parse health=unhealthy")
	unh_out, unh_err, unh_ok := format_ps_output_checked(recs[:], f_unh, now_unix)
	defer delete(unh_out)
	defer delete(unh_err)
	testing.expect(t, unh_ok && strings.trim_space(unh_out) == "svc-unhealthy", "filter health=unhealthy")

	f_none, fok_none := parse_ps_args([]string{"--filter=health=none", "--format", "{{.Names}}"})
	defer destroy_ps_cli_options(&f_none)
	testing.expect(t, fok_none, "parse health=none")
	none_out, none_err, none_ok := format_ps_output_checked(recs[:], f_none, now_unix)
	defer delete(none_out)
	defer delete(none_err)
	testing.expect(t, none_ok && strings.trim_space(none_out) == "svc-plain", "filter health=none")

	f_bad, fok_bad := parse_ps_args([]string{"-f", "health=broken"})
	defer destroy_ps_cli_options(&f_bad)
	testing.expect(t, !fok_bad, "invalid health filter rejected")

	// dokar inspect JSON & --format '{{.State.Health.Status}}'
	insp_status, ierrs1, icode1 := build_inspect_output(env, []string{"svc-unhealthy"}, .Container_Only, "{{.State.Health.Status}}")
	defer delete(insp_status)
	defer {
		for e in ierrs1 do delete(e)
		delete(ierrs1)
	}
	testing.expect(t, icode1 == 0 && strings.trim_space(insp_status) == "unhealthy", "inspect .State.Health.Status")

	// Full inspect JSON includes State.Health and Config.Healthcheck for healthy/unhealthy container,
	// and omits them for plain container.
	insp_full, ierrs2, icode2 := build_inspect_output(env, []string{"svc-unhealthy", "svc-plain"}, .Container_Only, "")
	defer delete(insp_full)
	defer {
		for e in ierrs2 do delete(e)
		delete(ierrs2)
	}
	testing.expect_value(t, icode2, 0)
	jval, jerr := json.parse(transmute([]u8)insp_full, parse_integers = true)
	testing.expectf(t, jerr == .None, "inspect JSON must be valid: %v", jerr)
	if jerr == .None {
		defer json.destroy_value(jval)
		arr := jval.(json.Array)
		testing.expect_value(t, len(arr), 2)

		c0 := arr[0].(json.Object)
		st0 := c0["State"].(json.Object)
		_, has_h0 := st0["Health"]
		testing.expect(t, has_h0, "unhealthy container has State.Health")
		h0 := st0["Health"].(json.Object)
		testing.expect_value(t, h0["Status"].(json.String), "unhealthy")
		testing.expect_value(t, h0["FailingStreak"].(json.Integer), 2)
		testing.expect_value(t, len(h0["Log"].(json.Array)), 1)

		cfg0 := c0["Config"].(json.Object)
		_, has_hc0 := cfg0["Healthcheck"]
		testing.expect(t, has_hc0, "unhealthy container has Config.Healthcheck")
		hc0 := cfg0["Healthcheck"].(json.Object)
		testing.expect_value(t, hc0["Retries"].(json.Integer), 2)
		testing.expect_value(t, hc0["StartInterval"].(json.Integer), 500_000_000)

		c1 := arr[1].(json.Object)
		st1 := c1["State"].(json.Object)
		_, has_h1 := st1["Health"]
		testing.expect(t, !has_h1, "plain container must NOT populate State.Health")
		cfg1 := c1["Config"].(json.Object)
		_, has_hc1 := cfg1["Healthcheck"]
		testing.expect(t, !has_hc1, "plain container must NOT populate Config.Healthcheck")
	}
}

@(private = "file")
Compose_Health_Updater_Ctx :: struct {
	containers_dir: string,
	container_id:   string,
	next_status:    string,
	delay_ms:       i64,
}

@(private = "file")
compose_health_updater_proc :: proc(t: ^thread.Thread) {
	ctx := (^Compose_Health_Updater_Ctx)(t.data)
	time.sleep(time.Duration(ctx.delay_ms) * time.Millisecond)
	_ = update_container_health(ctx.containers_dir, ctx.container_id, Health_State{status = ctx.next_status})
}

@(test)
test_compose_healthcheck_argv_and_depends_on_wait :: proc(t: ^testing.T) {
	// 1. Parse Compose YAML with CMD-SHELL, CMD, start_interval, and disable: true
	yaml_src := `
services:
  db:
    image: alpine
    healthcheck:
      test: ["CMD-SHELL", "test -f /tmp/ready"]
      interval: 1s
      timeout: 500ms
      retries: 3
      start_period: 2s
      start_interval: 250ms
  worker:
    image: alpine
    healthcheck:
      test: ["CMD", "test", "-f", "/tmp/w ok"]
      interval: 5s
  quiet:
    image: alpine
    healthcheck:
      disable: true
  app:
    image: alpine
    depends_on:
      db:
        condition: service_healthy
`
	base_dir := fmt.aprintf("/tmp/dokar_hc_compose_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base_dir)
		delete(base_dir)
	}
	_ = os.make_directory_all(base_dir)
	cfile := join_dir_file(base_dir, "compose.yaml")
	defer delete(cfile)
	testing.expect(t, os.write_entire_file(cfile, transmute([]u8)yaml_src) == nil, "write compose.yaml")

	proj, perr, pok := load_compose_project([]string{cfile}, nil, "hctest", base_dir, base_dir, nil)
	defer destroy_compose_project(&proj)
	defer delete(perr)
	testing.expectf(t, pok, "load compose project failed: %s", perr)

	has_pair :: proc(args: []string, k, v: string) -> bool {
		for i := 0; i + 1 < len(args); i += 1 {
			if args[i] == k && args[i + 1] == v do return true
		}
		return false
	}
	has_flag :: proc(args: []string, k: string) -> bool {
		for a in args {
			if a == k do return true
		}
		return false
	}

	db_svc, has_db := compose_find_service(&proj, "db")
	testing.expect(t, has_db, "find db service")
	testing.expect_value(t, db_svc.healthcheck.start_interval, "250ms")
	db_argv, db_err, db_ok := build_service_run_args(&proj, db_svc, COMPOSE_FULL_CAPABILITIES)
	defer destroy_compose_string_list(&db_argv)
	defer delete(db_err)
	testing.expect(t, db_ok, "build db run args")
	testing.expect(t, has_pair(db_argv[:], "--health-cmd", "test -f /tmp/ready"), "db --health-cmd")
	testing.expect(t, has_pair(db_argv[:], "--health-interval", "1s"), "db --health-interval")
	testing.expect(t, has_pair(db_argv[:], "--health-timeout", "500ms"), "db --health-timeout")
	testing.expect(t, has_pair(db_argv[:], "--health-start-period", "2s"), "db --health-start-period")
	testing.expect(t, has_pair(db_argv[:], "--health-start-interval", "250ms"), "db --health-start-interval")
	testing.expect(t, has_pair(db_argv[:], "--health-retries", "3"), "db --health-retries")
	parsed_db, pd_ok := parse_run_args(db_argv[:])
	defer destroy_run_cli_options(&parsed_db)
	testing.expect(t, pd_ok, "db generated run argv must parse cleanly")

	wk_svc, has_wk := compose_find_service(&proj, "worker")
	testing.expect(t, has_wk, "find worker service")
	wk_argv, wk_err, wk_ok := build_service_run_args(&proj, wk_svc, COMPOSE_FULL_CAPABILITIES)
	defer destroy_compose_string_list(&wk_argv)
	defer delete(wk_err)
	testing.expect(t, wk_ok, "build worker run args")
	testing.expect(t, has_pair(wk_argv[:], "--health-test-json", `["CMD","test","-f","/tmp/w ok"]`), "worker CMD exec form preserved")
	parsed_wk, pw_ok := parse_run_args(wk_argv[:])
	defer destroy_run_cli_options(&parsed_wk)
	testing.expect(t, pw_ok && parsed_wk.healthcheck.has_exec_test, "worker generated run argv parses cleanly")

	q_svc, has_q := compose_find_service(&proj, "quiet")
	testing.expect(t, has_q, "find quiet service")
	q_argv, q_err, q_ok := build_service_run_args(&proj, q_svc, COMPOSE_FULL_CAPABILITIES)
	defer destroy_compose_string_list(&q_argv)
	defer delete(q_err)
	testing.expect(t, q_ok && has_flag(q_argv[:], "--no-healthcheck"), "disable: true emits --no-healthcheck")

	// 2. Test compose_wait_for_service_healthy_in_dir transitions & error cases
	cdir := join_dir_file(base_dir, "run/containers")
	defer delete(cdir)
	_ = os.make_directory_all(cdir)

	hc_test := [?]string{"CMD-SHELL", "true"}
	rec_db := Container_Record{
		id = "db0000000001", name = "hctest-db-1", pid = i32(posix.getpid()),
		image = "alpine", command = "sleep 60", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "running",
		healthcheck = Healthcheck_Config{test = hc_test[:]},
		health      = Health_State{status = "starting"},
	}
	sp_db, sok_db := save_container_record(cdir, rec_db)
	delete(sp_db)
	testing.expect(t, sok_db, "save db record")

	// Transition starting -> healthy from background thread
	ctx_ok := Compose_Health_Updater_Ctx{containers_dir = cdir, container_id = "db0000000001", next_status = "healthy", delay_ms = 40}
	th_ok := thread.create(compose_health_updater_proc)
	th_ok.data = &ctx_ok
	thread.start(th_ok)
	w_ready := compose_wait_for_service_healthy_in_dir(cdir, "db", "hctest-db-1", hc_test_always_alive, nil, 15 * time.Millisecond, false)
	thread.join(th_ok)
	thread.destroy(th_ok)
	defer destroy_compose_dep_wait_result(&w_ready)
	testing.expect_value(t, w_ready.status, Compose_Dep_Wait_Status.Ready)

	// Transition to unhealthy fails clearly
	_ = update_container_health(cdir, "db0000000001", Health_State{status = "unhealthy"})
	w_unh := compose_wait_for_service_healthy_in_dir(cdir, "db", "hctest-db-1", hc_test_always_alive, nil, 15 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_unh)
	testing.expect_value(t, w_unh.status, Compose_Dep_Wait_Status.Unhealthy)

	// Interruptible wait via stop_flag
	_ = update_container_health(cdir, "db0000000001", Health_State{status = "starting"})
	stop_now := true
	w_int := compose_wait_for_service_healthy_in_dir(cdir, "db", "hctest-db-1", hc_test_always_alive, &stop_now, 15 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_int)
	testing.expect_value(t, w_int.status, Compose_Dep_Wait_Status.Interrupted)

	// Container without healthcheck returns No_Healthcheck
	rec_nohc := Container_Record{
		id = "nohc00000001", name = "hctest-nohc-1", pid = i32(posix.getpid()),
		image = "alpine", command = "sleep 60", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "running",
	}
	sp_nohc, _ := save_container_record(cdir, rec_nohc); delete(sp_nohc)
	w_nohc := compose_wait_for_service_healthy_in_dir(cdir, "nohc", "hctest-nohc-1", hc_test_always_alive, nil, 15 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_nohc)
	testing.expect_value(t, w_nohc.status, Compose_Dep_Wait_Status.No_Healthcheck)

	// service_completed_successfully: exit 0 -> Ready, exit 1 -> Failed_Exit
	rec_done0 := Container_Record{
		id = "done00000001", name = "hctest-migrate-1", pid = 0,
		image = "alpine", command = "true", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "exited", exit_code = 0,
	}
	sp_d0, _ := save_container_record(cdir, rec_done0); delete(sp_d0)
	w_d0 := compose_wait_for_service_completed_in_dir(cdir, "migrate", "hctest-migrate-1", hc_test_always_alive, nil, 15 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_d0)
	testing.expect_value(t, w_d0.status, Compose_Dep_Wait_Status.Ready)

	rec_done1 := Container_Record{
		id = "done00000002", name = "hctest-fail-1", pid = 0,
		image = "alpine", command = "false", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "exited", exit_code = 1,
	}
	sp_d1, _ := save_container_record(cdir, rec_done1); delete(sp_d1)
	w_d1 := compose_wait_for_service_completed_in_dir(cdir, "fail", "hctest-fail-1", hc_test_always_alive, nil, 15 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_d1)
	testing.expect_value(t, w_d1.status, Compose_Dep_Wait_Status.Failed_Exit)
	testing.expect_value(t, w_d1.exit_code, 1)

	_ = sync.atomic_load(&stop_now)
}
