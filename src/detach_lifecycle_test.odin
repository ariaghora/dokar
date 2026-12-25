package dokar

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// =============================================================================
// 1. --cpus / --memory / -d / --detach / logs / wait / rm CLI Parsing Tests
// =============================================================================

@(test)
test_parse_cpus_memory_detach_and_boot_cli_args :: proc(t: ^testing.T) {
	// Valid --cpus values (integers & fractional Docker syntax)
	valid_cpus := [?]struct {
		raw:  string,
		want: u32,
	}{
		{"1", 1},
		{"2", 2},
		{"2.0", 2},
		{"4", 4},
		{"1.5", 2},
		{"0.5", 1},
		{"16", 16},
		{"16.0", 16},
	}
	for tc in valid_cpus {
		v, ok := parse_cpus(tc.raw)
		testing.expectf(t, ok, "parse_cpus(%q) should succeed", tc.raw)
		testing.expect_value(t, v, tc.want)
	}

	// Invalid --cpus values
	for bad in ([?]string{"", "0", "0.0", "-1", "17", "16.1", "abc", "nan", "inf", "1e2", "2.0.0"}) {
		_, ok := parse_cpus(bad)
		testing.expectf(t, !ok, "parse_cpus(%q) should fail", bad)
	}

	// dokar run --cpus, --memory, -d, --detach, combined -dit / -di / --rm
	o1, ok1 := parse_run_args([]string{"-d", "--cpus", "2", "--memory=512m", "--name", "web", "alpine", "sleep", "10"})
	defer destroy_run_cli_options(&o1)
	testing.expect(t, ok1, "parse run -d --cpus 2 --memory=512m")
	testing.expect_value(t, o1.detach, true)
	testing.expect_value(t, o1.auto_rm, false)
	testing.expect_value(t, o1.cpus, u32(2))
	testing.expect_value(t, o1.mem_mib, u64(512))
	testing.expect_value(t, o1.name, "web")

	o2, ok2 := parse_run_args([]string{"-dit", "--rm", "--cpus=4.0", "--memory", "1g", "alpine", "nproc"})
	defer destroy_run_cli_options(&o2)
	testing.expect(t, ok2, "parse run -dit --rm --cpus=4.0 --memory 1g")
	testing.expect_value(t, o2.detach, true)
	testing.expect_value(t, o2.auto_rm, true)
	testing.expect_value(t, o2.cpus, u32(4))
	testing.expect_value(t, o2.mem_mib, u64(1024))

	o3, ok3 := parse_run_args([]string{"-di", "alpine", "true"})
	defer destroy_run_cli_options(&o3)
	testing.expect(t, ok3 && o3.detach, "parse run -di succeeds")
	testing.expect_value(t, o3.cpus, resolve_default_run_cpus())
	testing.expect_value(t, o3.mem_mib, resolve_default_run_mem_mib())

	o4, ok4 := parse_run_args([]string{"--cpus", "1", "--mem", "128", "alpine", "true"})
	defer destroy_run_cli_options(&o4)
	testing.expect(t, ok4, "parse run explicit --cpus 1 --mem 128")
	testing.expect_value(t, o4.cpus, u32(1))
	testing.expect_value(t, o4.mem_mib, u64(128))

	o_bad_cpu, ok_bad_cpu := parse_run_args([]string{"--cpus", "0", "alpine", "true"})
	defer destroy_run_cli_options(&o_bad_cpu)
	testing.expect(t, !ok_bad_cpu, "run --cpus 0 must fail")

	o_bad_cpu2, ok_bad_cpu2 := parse_run_args([]string{"--cpus=99", "alpine", "true"})
	defer destroy_run_cli_options(&o_bad_cpu2)
	testing.expect(t, !ok_bad_cpu2, "run --cpus=99 must fail")

	// dokar boot --cpus & --memory
	b1, bok1 := parse_boot_args([]string{"--cpus", "4", "--memory=256m", "--quiet-serial"})
	testing.expect(t, bok1, "parse boot --cpus 4 --memory=256m")
	testing.expect_value(t, b1.vcpu_count, u32(4))
	testing.expect_value(t, b1.mem_mib, u64(256))
	testing.expect_value(t, b1.quiet_serial, true)

	b2, bok2 := parse_boot_args([]string{"--cpus=2.0", "--mem", "512"})
	testing.expect(t, bok2, "parse boot --cpus=2.0 --mem 512")
	testing.expect_value(t, b2.vcpu_count, u32(2))
	testing.expect_value(t, b2.mem_mib, u64(512))

	_, bok_bad := parse_boot_args([]string{"--cpus", "0"})
	testing.expect(t, !bok_bad, "boot --cpus 0 must fail")

	// logs / wait / rm parsers
	l1, lok1 := parse_logs_args([]string{"-f", "--tail", "25", "bg-web"})
	testing.expect(t, lok1 && l1.follow && !l1.tail_all && l1.tail_lines == 25 && l1.target == "bg-web", "parse logs -f --tail 25 bg-web")

	l2, lok2 := parse_logs_args([]string{"-n", "5", "bg-web"})
	testing.expect(t, lok2 && !l2.follow && !l2.tail_all && l2.tail_lines == 5, "parse logs -n 5 bg-web")

	l3, lok3 := parse_logs_args([]string{"--tail=all", "bg-web"})
	testing.expect(t, lok3 && l3.tail_all && l3.target == "bg-web", "parse logs --tail=all")

	_, lok_bad := parse_logs_args([]string{"--tail", "-3", "bg-web"})
	testing.expect(t, !lok_bad, "logs rejects negative --tail")

	_, lok_empty := parse_logs_args([]string{"-f"})
	testing.expect(t, !lok_empty, "logs requires container target")

	w1, wok1 := parse_wait_args([]string{"c1", "c2"})
	defer destroy_wait_cli_options(&w1)
	testing.expect(t, wok1 && len(w1.targets) == 2, "parse wait c1 c2")

	w_empty, wok_empty := parse_wait_args([]string{})
	defer destroy_wait_cli_options(&w_empty)
	testing.expect(t, !wok_empty, "wait requires at least 1 target")

	rm1, rmok1 := parse_rm_args([]string{"-f", "c1", "c2"})
	defer destroy_rm_cli_options(&rm1)
	testing.expect(t, rmok1 && rm1.force && len(rm1.targets) == 2, "parse rm -f c1 c2")

	rm_empty, rmok_empty := parse_rm_args([]string{"--force"})
	defer destroy_rm_cli_options(&rm_empty)
	testing.expect(t, !rmok_empty, "rm requires at least 1 target")
}

// =============================================================================
// 2. Exited State Round-Trip, ps vs ps -a, inspect NanoCpus/Memory/State
// =============================================================================

@(test)
test_exited_state_roundtrip_ps_all_and_inspect_nanocpus :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_exited_state_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	ldir := resolve_logs_dir(env)
	defer delete(ldir)
	testing.expect(t, strings.has_suffix(ldir, "/run/logs"), "resolve_logs_dir ends with /run/logs")

	_ = os.make_directory_all(ldir)
	log1 := container_log_path(ldir, "aaaa11112222")
	defer delete(log1)
	testing.expect(t, os.write_entire_file(log1, transmute([]u8)string("line1\nline2\nline3\n")) == nil, "write log1")

	now_unix := time.to_unix_seconds(time.now())

	// Running container with 2 vCPUs and 256 MiB RAM.
	rec_run := Container_Record{
		id           = "aaaa11112222",
		name         = "live-smp",
		pid          = i32(posix.getpid()),
		image        = "alpine:3.21",
		command      = "sleep 30",
		created_unix = now_unix - 12,
		mem_mib      = 256,
		vcpus        = 2,
		ports        = []string{"127.0.0.1:18089->8080/tcp"},
		network_mode = "user",
		ephemeral    = true,
		detached     = true,
		status       = "running",
		log_path     = log1,
	}
	p_run, ok_run := save_container_record(cdir, rec_run)
	defer delete(p_run)
	testing.expect(t, ok_run, "save running smp record")

	// Exited detached container with exit_code=7 and 4 vCPUs.
	log2 := container_log_path(ldir, "bbbb33334444")
	defer delete(log2)
	testing.expect(t, os.write_entire_file(log2, transmute([]u8)string("boot-ok\ndone-ok\n")) == nil, "write log2")

	rec_exit := Container_Record{
		id            = "bbbb33334444",
		name          = "done-job",
		pid           = 0,
		image         = "alpine",
		command       = "sh -c exit 7",
		created_unix  = now_unix - 60,
		finished_unix = now_unix - 5,
		mem_mib       = 512,
		vcpus         = 4,
		network_mode  = "user",
		ephemeral     = true,
		detached      = true,
		status        = "exited",
		exit_code     = 7,
		log_path      = log2,
	}
	p_exit, ok_exit := save_container_record(cdir, rec_exit)
	defer delete(p_exit)
	testing.expect(t, ok_exit, "save exited record")

	// Crashed dead-PID record (status="running", dead PID) must be pruned, while exited record MUST survive!
	rec_crash := Container_Record{
		id           = "cccc55556666",
		name         = "crashed-box",
		pid          = 99_999_998,
		image        = "alpine",
		command      = "boom",
		created_unix = now_unix - 90,
		mem_mib      = 128,
		vcpus        = 1,
		network_mode = "user",
		status       = "running",
	}
	p_crash, ok_crash := save_container_record(cdir, rec_crash)
	defer delete(p_crash)
	testing.expect(t, ok_crash, "save crashed record")

	// Round-trip load exited record preserves vcpus, status, exit_code, finished_unix, log_path.
	loaded_exit, lex_ok := load_container_record(p_exit)
	defer destroy_container_record(&loaded_exit)
	testing.expect(t, lex_ok, "load exited record")
	testing.expect_value(t, loaded_exit.vcpus, u32(4))
	testing.expect_value(t, loaded_exit.status, "exited")
	testing.expect_value(t, loaded_exit.exit_code, 7)
	testing.expect_value(t, loaded_exit.finished_unix, now_unix - 5)
	testing.expect_value(t, loaded_exit.log_path, log2)

	// `ps` (live only) shows ONLY live-smp and does NOT delete exited done-job (while pruning crashed-box).
	live := list_live_containers(cdir)
	defer destroy_container_records(live)
	testing.expect_value(t, len(live), 1)
	if len(live) == 1 {
		testing.expect_value(t, live[0].name, "live-smp")
	}
	testing.expect(t, !os.is_file(p_crash), "crashed dead-PID record pruned")
	testing.expect(t, os.is_file(p_exit), "recorded exited detached record preserved")

	// `ps -a` shows BOTH live-smp ("Up ...") and done-job ("Exited (7) ... ago").
	all := list_all_containers(cdir)
	defer destroy_container_records(all)
	testing.expect_value(t, len(all), 2)

	ps_all_str := format_ps_output(all, PS_CLI_Options{all = true}, now_unix)
	defer delete(ps_all_str)
	testing.expect(t, strings.contains(ps_all_str, "live-smp"), "ps -a contains live-smp")
	testing.expect(t, strings.contains(ps_all_str, "Up "), "ps -a shows Up for running")
	testing.expect(t, strings.contains(ps_all_str, "done-job"), "ps -a contains done-job")
	testing.expect(t, strings.contains(ps_all_str, "Exited (7)"), "ps -a shows Exited (7) for exited")

	// `dokar inspect` surfaces NanoCpus, Memory, and State (Running/Status/ExitCode) for both running and exited!
	ins_json, ins_errs, ins_code := build_inspect_json(env, []string{"live-smp", "done-job"}, .Container_Only)
	defer {
		delete(ins_json)
		for e in ins_errs do delete(e)
		delete(ins_errs)
	}
	testing.expect_value(t, ins_code, 0)
	testing.expect_value(t, len(ins_errs), 0)

	val, jerr := json.parse(transmute([]u8)ins_json, parse_integers = true)
	testing.expectf(t, jerr == .None, "inspect JSON valid: %v\n%s", jerr, ins_json)
	if jerr == .None {
		defer json.destroy_value(val)
		arr := val.(json.Array)
		testing.expect_value(t, len(arr), 2)
		if len(arr) == 2 {
			o0 := arr[0].(json.Object)
			hc0 := o0["HostConfig"].(json.Object)
			st0 := o0["State"].(json.Object)
			testing.expect_value(t, hc0["Memory"].(json.Integer), json.Integer(256 * 1024 * 1024))
			testing.expect_value(t, hc0["NanoCpus"].(json.Integer), json.Integer(2_000_000_000))
			testing.expect_value(t, st0["Status"].(json.String), "running")
			testing.expect_value(t, st0["Running"].(json.Boolean), true)

			o1 := arr[1].(json.Object)
			hc1 := o1["HostConfig"].(json.Object)
			st1 := o1["State"].(json.Object)
			testing.expect_value(t, hc1["Memory"].(json.Integer), json.Integer(512 * 1024 * 1024))
			testing.expect_value(t, hc1["NanoCpus"].(json.Integer), json.Integer(4_000_000_000))
			testing.expect_value(t, st1["Status"].(json.String), "exited")
			testing.expect_value(t, st1["Running"].(json.Boolean), false)
			testing.expect_value(t, st1["ExitCode"].(json.Integer), json.Integer(7))
		}
	}
}

// =============================================================================
// 3. logs --tail, wait (already exited & real process), and rm (refuse running / -f / exited)
// =============================================================================

@(test)
test_logs_tail_wait_and_rm_behaviors :: proc(t: ^testing.T) {
	// Pure slice_tail_lines boundary cases
	sample := transmute([]u8)string("line1\nline2\nline3\nline4\n")
	testing.expect_value(t, string(slice_tail_lines(sample, 2)), "line3\nline4\n")
	testing.expect_value(t, string(slice_tail_lines(sample, 0)), "")
	testing.expect_value(t, string(slice_tail_lines(sample, 10)), "line1\nline2\nline3\nline4\n")
	no_trail := transmute([]u8)string("a\nb\nc")
	testing.expect_value(t, string(slice_tail_lines(no_trail, 2)), "b\nc")

	base_dir := fmt.aprintf("/tmp/dokar_logs_rm_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	ldir := resolve_logs_dir(env)
	defer delete(ldir)
	_ = os.make_directory_all(ldir)

	// 1. Exited container with log file -> logs --tail, wait, and rm.
	ex_log := container_log_path(ldir, "1111aaaa2222")
	defer delete(ex_log)
	testing.expect(t, os.write_entire_file(ex_log, transmute([]u8)string("boot-ok\nmid\ndone-ok\n")) == nil, "write ex_log")

	ex_rec := Container_Record{
		id            = "1111aaaa2222",
		name          = "exited-worker",
		pid           = 0,
		image         = "alpine",
		command       = "echo done",
		created_unix  = time.to_unix_seconds(time.now()) - 10,
		finished_unix = time.to_unix_seconds(time.now()) - 2,
		mem_mib       = 128,
		vcpus         = 1,
		network_mode  = "user",
		detached      = true,
		status        = "exited",
		exit_code     = 42,
		log_path      = ex_log,
	}
	ex_path, ex_ok := save_container_record(cdir, ex_rec)
	defer delete(ex_path)
	testing.expect(t, ex_ok, "save exited-worker")

	// logs --tail 2 returns last 2 lines
	log_tail, log_err, log_ok := read_container_logs_in_dir(cdir, "exited-worker", false, 2)
	defer delete(log_tail)
	defer delete(log_err)
	testing.expect(t, log_ok, "read_container_logs_in_dir --tail 2")
	testing.expect_value(t, string(log_tail), "mid\ndone-ok\n")

	// wait returns recorded exit_code=42 immediately
	w_out, w_code := wait_containers_in_dir(cdir, []string{"exited-worker"})
	defer destroy_wait_outcomes(w_out)
	testing.expect_value(t, w_code, 0)
	testing.expect_value(t, len(w_out), 1)
	if len(w_out) == 1 {
		testing.expect(t, w_out[0].ok, "wait exited-worker ok")
		testing.expect_value(t, w_out[0].exit_code, 42)
	}

	// rm removes exited state + log file
	rm_ex, rm_ex_code := rm_containers_in_dir(cdir, []string{"exited-worker"}, false)
	defer destroy_signal_outcomes(rm_ex)
	testing.expect_value(t, rm_ex_code, 0)
	testing.expect(t, !os.is_file(ex_path), "exited state json deleted by rm")
	testing.expect(t, !os.is_file(ex_log), "exited log file deleted by rm")

	// 2. Real running process: rm WITHOUT -f must refuse (exit 1); rm WITH -f stops & cleans state + log!
	proc_h, perr := os.process_start(os.Process_Desc{command = {"/bin/sleep", "30"}})
	testing.expectf(t, perr == nil, "spawn sleep 30 failed: %v", perr)
	if perr != nil {
		return
	}
	defer {
		_ = os.process_kill(proc_h)
		_, _ = os.process_wait(proc_h)
	}

	run_log := container_log_path(ldir, "3333bbbb4444")
	defer delete(run_log)
	testing.expect(t, os.write_entire_file(run_log, transmute([]u8)string("running-log\n")) == nil, "write run_log")

	run_rec := Container_Record{
		id           = "3333bbbb4444",
		name         = "running-sleeper",
		pid          = i32(proc_h.pid),
		image        = "alpine",
		command      = "sleep 30",
		created_unix = time.to_unix_seconds(time.now()),
		mem_mib      = 128,
		vcpus        = 1,
		network_mode = "user",
		detached     = true,
		status       = "running",
		log_path     = run_log,
	}
	run_path, run_ok := save_container_record(cdir, run_rec)
	defer delete(run_path)
	testing.expect(t, run_ok, "save running-sleeper")

	// rm without -f MUST fail and leave process + state + log intact
	rm_refuse, rm_refuse_code := rm_containers_in_dir(cdir, []string{"running-sleeper"}, false)
	defer destroy_signal_outcomes(rm_refuse)
	testing.expect_value(t, rm_refuse_code, 1)
	testing.expect(t, is_pid_alive(i32(proc_h.pid)), "sleep process must stay alive when rm lacks -f")
	testing.expect(t, os.is_file(run_path), "state file must stay intact when rm lacks -f")
	testing.expect(t, os.is_file(run_log), "log file must stay intact when rm lacks -f")

	verify_sleep_rm_pid :: proc(rec: Container_Record) -> bool {
		path, pok := get_pid_executable_path(rec.pid, context.temp_allocator)
		defer delete(path, context.temp_allocator)
		return pok && strings.has_suffix(path, "/sleep")
	}

	// rm -f stops process and removes both state + log
	rm_force, rm_force_code := rm_containers_in_dir(cdir, []string{"running-sleeper"}, true, context.allocator, verify_sleep_rm_pid)
	defer destroy_signal_outcomes(rm_force)
	testing.expect_value(t, rm_force_code, 0)
	testing.expect(t, !is_pid_alive(i32(proc_h.pid)), "sleep process terminated by rm -f")
	testing.expect(t, !os.is_file(run_path), "state file removed by rm -f")
	testing.expect(t, !os.is_file(run_log), "log file removed by rm -f")
}
