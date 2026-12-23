package dokar

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "vmm"

@(test)
test_parse_stats_args :: proc(t: ^testing.T) {
	{
		args := [?]string{"-a", "--no-stream", "--no-trunc", "--format", "{{json .}}", "web", "db"}
		opts, ok := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		testing.expect(t, ok, "valid flags and containers parse")
		testing.expect(t, opts.all, "-a sets all")
		testing.expect(t, opts.no_stream, "--no-stream parsed")
		testing.expect(t, opts.no_trunc, "--no-trunc parsed")
		testing.expect_value(t, opts.format, "{{json .}}")
		testing.expect_value(t, len(opts.containers), 2)
		testing.expect_value(t, opts.containers[0], "web")
		testing.expect_value(t, opts.containers[1], "db")
	}
	{
		args := [?]string{"--all", "--format=table {{.Name}}\t{{.CPUPerc}}", "--", "-weird-name"}
		opts, ok := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		testing.expect(t, ok, "inline --format= and -- terminator parse")
		testing.expect(t, opts.all, "--all sets all")
		testing.expect_value(t, opts.format, "table {{.Name}}\t{{.CPUPerc}}")
		testing.expect_value(t, len(opts.containers), 1)
		testing.expect_value(t, opts.containers[0], "-weird-name")
	}
	{
		args := [?]string{"--help"}
		opts, ok := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		testing.expect(t, ok && opts.show_help, "--help sets show_help")
	}
	{
		args := [?]string{"--format"}
		opts, ok := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		testing.expect(t, !ok, "missing --format arg fails")
	}
	{
		args := [?]string{"--bogus"}
		opts, ok := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		testing.expect(t, !ok, "unknown flag fails")
		testing.expect_value(t, opts.err_msg, "--bogus")
	}
	{
		args := [?]string{"--no-stream=true"}
		opts, ok := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		testing.expect(t, !ok, "boolean flag with =value rejected")
	}
}

@(test)
test_stats_cpu_and_mem_math :: proc(t: ^testing.T) {
	// Idle (0 delta)
	testing.expect(t, math.abs(compute_cpu_percent(1000, 1000, 1_000_000_000)) < 0.0001, "idle cpu is 0%")
	// 50% of 1 core over 1 second
	testing.expect(t, math.abs(compute_cpu_percent(100_000_000, 600_000_000, 1_000_000_000) - 50.0) < 0.001, "50% cpu")
	// 200% across 2 vCPUs over 250 ms
	testing.expect(t, math.abs(compute_cpu_percent(0, 500_000_000, 250_000_000) - 200.0) < 0.001, "200% multi-vcpu")
	// Invalid elapsed or decreasing counter clamped to 0%
	testing.expect_value(t, compute_cpu_percent(500, 400, 1_000_000_000), 0.0)
	testing.expect_value(t, compute_cpu_percent(100, 500, 0), 0.0)
	testing.expect_value(t, compute_cpu_percent(100, 500, -10), 0.0)

	// Memory %
	testing.expect(t, math.abs(compute_mem_percent(512 * 1024 * 1024, 2048 * 1024 * 1024) - 25.0) < 0.001, "25% mem")
	testing.expect_value(t, compute_mem_percent(1024, 0), 0.0)
	testing.expect_value(t, compute_mem_percent(0, 1024), 0.0)
}

@(test)
test_stats_byte_formatting :: proc(t: ^testing.T) {
	check_iec :: proc(t: ^testing.T, val: u64, want: string) {
		got := format_iec_bytes(val)
		defer delete(got)
		testing.expect_value(t, got, want)
	}
	check_si :: proc(t: ^testing.T, val: u64, want: string) {
		got := format_si_bytes(val)
		defer delete(got)
		testing.expect_value(t, got, want)
	}

	check_iec(t, 0, "0B")
	check_iec(t, 512, "512B")
	check_iec(t, 1024, "1KiB")
	check_iec(t, 1536, "1.5KiB")
	check_iec(t, 18 * 1024 * 1024 + 512 * 1024, "18.5MiB")
	check_iec(t, 512 * 1024 * 1024, "512MiB")
	check_iec(t, 2048 * 1024 * 1024, "2GiB")
	check_iec(t, 2560 * 1024 * 1024, "2.5GiB")

	check_si(t, 0, "0B")
	check_si(t, 842, "842B")
	check_si(t, 1000, "1kB")
	check_si(t, 1450, "1.45kB")
	check_si(t, 12_800_000, "12.8MB")
	check_si(t, 1_050_000_000, "1.05GB")

	long_id := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	testing.expect_value(t, truncate_container_id(long_id, false), "0123456789ab")
	testing.expect_value(t, truncate_container_id(long_id, true), long_id)
	testing.expect_value(t, truncate_container_id("aabbccddeeff", false), "aabbccddeeff")
}

@(test)
test_sample_proc_rusage_self :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		self_pid := i32(posix.getpid())
		s1 := sample_proc_rusage(self_pid)
		testing.expect(t, s1.ok, "proc_pid_rusage succeeds for self")
		testing.expect(t, s1.phys_footprint > 0, "self phys_footprint > 0")

		// Burn a tiny amount of CPU so cpu_ns advances monotonically.
		acc: u64 = 0
		for i in u64(0) ..< 200_000 {
			acc += (i * 31) ~ (i >> 3)
		}
		testing.expect(t, acc > 0, "keep loop live")
		s2 := sample_proc_rusage(self_pid)
		testing.expect(t, s2.ok && s2.cpu_ns >= s1.cpu_ns, "cpu_ns is monotonic")

		bad := sample_proc_rusage(-1)
		testing.expect(t, !bad.ok, "invalid pid returns !ok")
	}
}

@(test)
test_stats_stale_file_pruning :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar-test-stats-prune-%d", posix.getpid())
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	_ = os.make_directory_all(tmp_dir)

	live_path := fmt.aprintf("%s/live11112222.stats", tmp_dir)
	dead_path := fmt.aprintf("%s/dead33334444.stats", tmp_dir)
	corrupt_path := fmt.aprintf("%s/bad55556666.stats", tmp_dir)
	defer {
		delete(live_path)
		delete(dead_path)
		delete(corrupt_path)
	}

	testing.expect(t, vmm.stats_snapshot_write_file(live_path, vmm.Stats_Snapshot{pid = 1001, net_rx_bytes = 500}), "write live stats")
	testing.expect(t, vmm.stats_snapshot_write_file(dead_path, vmm.Stats_Snapshot{pid = 2002, net_rx_bytes = 900}), "write dead stats")
	_ = os.write_entire_file(corrupt_path, transmute([]u8)string("not-a-valid-snapshot"))

	mock_alive :: proc(pid: i32) -> bool {
		return pid == 1001
	}
	removed := prune_stale_stats_files_with(tmp_dir, mock_alive)
	testing.expect_value(t, removed, 2)
	testing.expect(t, os.is_file(live_path), "live stats file preserved")
	testing.expect(t, !os.is_file(dead_path), "dead stats file removed")
	testing.expect(t, !os.is_file(corrupt_path), "corrupt stats file removed")
}

@(test)
test_stats_format_table_json_and_templates :: proc(t: ^testing.T) {
	rows := [?]Stats_Row{
		{
			container   = "web",
			id          = "aabbccddeeff",
			name        = "web",
			running     = true,
			cpu_percent = 12.345,
			mem_used    = 24 * 1024 * 1024,
			mem_limit   = 2048 * 1024 * 1024,
			mem_percent = 1.171875,
			net_rx      = 1450,
			net_tx      = 842,
			blk_read    = 4_120_000,
			blk_write   = 128_000,
			has_pids    = false,
		},
		{
			container = "stopped-db",
			id        = "112233445566",
			name      = "stopped-db",
			running   = false,
		},
	}

	// Default table output
	{
		opts := Stats_CLI_Options{}
		out, err, ok := format_stats_output_checked(rows[:], opts)
		defer {
			delete(out)
			delete(err)
		}
		testing.expect(t, ok, "default table formatting succeeds")
		testing.expect(t, strings.contains(out, "CONTAINER ID"), "header has CONTAINER ID")
		testing.expect(t, strings.contains(out, "MEM USAGE / LIMIT"), "header has MEM USAGE / LIMIT")
		testing.expect(t, strings.contains(out, "NET I/O"), "header has NET I/O")
		testing.expect(t, strings.contains(out, "BLOCK I/O"), "header has BLOCK I/O")
		testing.expect(t, strings.contains(out, "PIDS"), "header has PIDS")
		testing.expect(t, strings.contains(out, "12.35%"), "running CPU formatted")
		testing.expect(t, strings.contains(out, "24MiB / 2GiB"), "running MemUsage formatted")
		testing.expect(t, strings.contains(out, "1.17%"), "running MemPerc formatted")
		testing.expect(t, strings.contains(out, "1.45kB / 842B"), "running NetIO formatted")
		testing.expect(t, strings.contains(out, "4.12MB / 128kB"), "running BlockIO formatted")
		testing.expect(t, strings.contains(out, "stopped-db"), "stopped container included")
		testing.expect(t, strings.contains(out, "0B / 0B"), "stopped container shows 0B / 0B")
		testing.expect(t, strings.contains(out, "--"), "unavailable PIDs shows --")
	}

	// {{json .}} template
	{
		opts := Stats_CLI_Options{format = "{{json .}}"}
		out, err, ok := format_stats_output_checked(rows[:], opts)
		defer {
			delete(out)
			delete(err)
		}
		testing.expect(t, ok, "{{json .}} succeeds")
		lines := strings.split_lines(strings.trim_space(out))
		defer delete(lines)
		testing.expect_value(t, len(lines), 2)

		parsed, perr := json.parse(transmute([]u8)lines[0])
		testing.expect(t, perr == .None, "first JSON line parses cleanly")
		defer json.destroy_value(parsed)
		obj := parsed.(json.Object)
		testing.expect_value(t, obj["Container"].(json.String), "web")
		testing.expect_value(t, obj["ID"].(json.String), "aabbccddeeff")
		testing.expect_value(t, obj["Name"].(json.String), "web")
		testing.expect_value(t, obj["CPUPerc"].(json.String), "12.35%")
		testing.expect_value(t, obj["MemUsage"].(json.String), "24MiB / 2GiB")
		testing.expect_value(t, obj["MemPerc"].(json.String), "1.17%")
		testing.expect_value(t, obj["NetIO"].(json.String), "1.45kB / 842B")
		testing.expect_value(t, obj["BlockIO"].(json.String), "4.12MB / 128kB")
		testing.expect_value(t, obj["PIDs"].(json.String), "--")
	}

	// table ... template
	{
		opts := Stats_CLI_Options{format = "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.NetIO}}"}
		out, err, ok := format_stats_output_checked(rows[:], opts)
		defer {
			delete(out)
			delete(err)
		}
		testing.expect(t, ok, "table template succeeds")
		testing.expect(t, strings.contains(out, "NAME"), "table header NAME")
		testing.expect(t, strings.contains(out, "CPU %"), "table header CPU %")
		testing.expect(t, strings.contains(out, "MEM USAGE / LIMIT"), "table header MEM USAGE / LIMIT")
		testing.expect(t, strings.contains(out, "NET I/O"), "table header NET I/O")
		testing.expect(t, strings.contains(out, "24MiB / 2GiB"), "table row value present")
	}

	// Invalid template field fails cleanly with 0 leaks
	{
		opts := Stats_CLI_Options{format = "{{.DoesNotExist}}"}
		out, err, ok := format_stats_output_checked(rows[:], opts)
		defer {
			delete(out)
			delete(err)
		}
		testing.expect(t, !ok, "unknown template field fails")
		testing.expect(t, len(err) > 0, "error message returned")
	}
}

@(test)
test_stats_resolve_and_collect_integration :: proc(t: ^testing.T) {
	tmp_root := fmt.aprintf("/tmp/dokar-test-stats-int-%d", posix.getpid())
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root)
	}
	cdir := fmt.aprintf("%s/run/containers", tmp_root)
	sdir := fmt.aprintf("%s/run/stats", tmp_root)
	defer {
		delete(cdir)
		delete(sdir)
	}

	// Save 1 running container and 1 exited container.
	run_rec := Container_Record{
		id           = "aaaa1111bbbb2222cccc3333dddd4444eeee5555ffff66667777888899990000",
		name         = "api",
		pid          = 7001,
		image        = "alpine:latest",
		command      = "sleep 60",
		created_unix = 1_766_000_000,
		mem_mib      = 1024,
		vcpus        = 2,
		status       = "running",
	}
	p1, ok1 := save_container_record(cdir, run_rec)
	testing.expect(t, ok1, "save running record")
	delete(p1)

	exit_rec := Container_Record{
		id            = "bbbb22223333",
		name          = "worker",
		pid           = 0,
		image         = "alpine:latest",
		command       = "echo done",
		created_unix  = 1_765_000_000,
		finished_unix = 1_765_000_100,
		mem_mib       = 512,
		vcpus         = 1,
		status        = "exited",
	}
	p2, ok2 := save_container_record(cdir, exit_rec)
	testing.expect(t, ok2, "save exited record")
	delete(p2)

	stp := container_stats_path(sdir, run_rec.id)
	defer delete(stp)
	testing.expect(t, vmm.stats_snapshot_write_file(stp, vmm.Stats_Snapshot{
		pid             = 7001,
		net_rx_bytes    = 50_000,
		net_tx_bytes    = 12_500,
		blk_read_bytes  = 2_500_000,
		blk_write_bytes = 500_000,
	}), "write stats snapshot for api")

	mock_alive :: proc(pid: i32) -> bool { return pid == 7001 }
	mock_rusage :: proc(pid: i32) -> Proc_Rusage_Sample {
		if pid == 7001 {
			return Proc_Rusage_Sample{
				cpu_ns         = 250_000_000,
				phys_footprint = 64 * 1024 * 1024,
				ok             = true,
			}
		}
		return {}
	}

	// Default (running only) + truncated ID
	{
		opts := Stats_CLI_Options{}
		targets, err, ok := resolve_stats_targets_with(cdir, opts, mock_alive)
		defer {
			destroy_stats_targets(targets)
			delete(err)
		}
		testing.expect(t, ok && len(targets) == 1, "default resolves running container only")

		prev := make(map[string]Prev_CPU_Sample)
		defer {
			for k in prev do delete(k)
			delete(prev)
		}
		t0 := time.Tick{_nsec = 1_000_000_000}
		t1 := time.Tick{_nsec = 1_500_000_000} // 500ms elapsed
		prev[strings.clone(run_rec.id)] = Prev_CPU_Sample{pid = 7001, cpu_ns = 100_000_000, tick = t0}

		rows := collect_stats_rows(targets, sdir, false, &prev, t1, mock_rusage)
		defer delete(rows)
		testing.expect_value(t, len(rows), 1)
		testing.expect_value(t, rows[0].id, "aaaa1111bbbb")
		testing.expect_value(t, rows[0].name, "api")
		testing.expect(t, math.abs(rows[0].cpu_percent - 30.0) < 0.01, "150ms CPU / 500ms wall = 30%")
		testing.expect_value(t, rows[0].mem_used, u64(64 * 1024 * 1024))
		testing.expect_value(t, rows[0].mem_limit, u64(1024 * 1024 * 1024))
		testing.expect_value(t, rows[0].net_rx, u64(50_000))
		testing.expect_value(t, rows[0].net_tx, u64(12_500))
		testing.expect_value(t, rows[0].blk_read, u64(2_500_000))
		testing.expect_value(t, rows[0].blk_write, u64(500_000))
	}

	// --all + --no-trunc
	{
		opts := Stats_CLI_Options{all = true, no_trunc = true}
		targets, err, ok := resolve_stats_targets_with(cdir, opts, mock_alive)
		defer {
			destroy_stats_targets(targets)
			delete(err)
		}
		testing.expect(t, ok && len(targets) == 2, "--all includes exited container")
		rows := collect_stats_rows(targets, sdir, true, nil, time.tick_now(), mock_rusage)
		defer delete(rows)
		testing.expect_value(t, rows[0].id, run_rec.id)
		testing.expect(t, !rows[1].running, "exited container marked not running")
	}

	// Explicit container name (even exited) + missing container error
	{
		args := [?]string{"worker"}
		opts, pok := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		testing.expect(t, pok, "parse explicit target")
		targets, err, ok := resolve_stats_targets_with(cdir, opts, mock_alive)
		defer {
			destroy_stats_targets(targets)
			delete(err)
		}
		testing.expect(t, ok && len(targets) == 1, "explicit stopped container resolves")
		testing.expect_value(t, targets[0].query, "worker")
	}
	{
		args := [?]string{"does-not-exist"}
		opts, _ := parse_stats_args(args[:])
		defer destroy_stats_cli_options(&opts)
		targets, err, ok := resolve_stats_targets_with(cdir, opts, mock_alive)
		defer {
			destroy_stats_targets(targets)
			delete(err)
		}
		testing.expect(t, !ok, "missing container errors")
		testing.expect(t, strings.contains(err, "no such container"), "clear error message")
	}
}

@(test)
test_stats_pids_live_fallback_and_json_format :: proc(t: ^testing.T) {
	tmp_root := fmt.aprintf("/tmp/dokar-test-stats-pids-%d", posix.getpid())
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root)
	}
	cdir := fmt.aprintf("%s/run/containers", tmp_root)
	sdir := fmt.aprintf("%s/run/stats", tmp_root)
	edir := fmt.aprintf("%s/run/exec", tmp_root)
	defer {
		delete(cdir)
		delete(sdir)
		delete(edir)
	}

	sock_live := fmt.aprintf("%s/live.sock", edir)
	defer delete(sock_live)

	live_rec := Container_Record{
		id             = "1111aaaa2222bbbb",
		name           = "app",
		pid            = 8101,
		image          = "alpine:latest",
		command        = "sleep 60",
		created_unix   = 1_766_000_000,
		mem_mib        = 512,
		vcpus          = 1,
		status         = "running",
		exec_sock_path = sock_live,
	}
	legacy_rec := Container_Record{
		id           = "3333cccc4444dddd",
		name         = "legacy",
		pid          = 8102,
		image        = "alpine:latest",
		command      = "sleep 60",
		created_unix = 1_766_000_001,
		mem_mib      = 512,
		vcpus        = 1,
		status       = "running",
	}
	stopped_rec := Container_Record{
		id            = "5555eeee6666ffff",
		name          = "stopped",
		pid           = 0,
		image         = "alpine:latest",
		command       = "echo bye",
		created_unix  = 1_766_000_002,
		finished_unix = 1_766_000_010,
		mem_mib       = 512,
		vcpus         = 1,
		status        = "exited",
	}
	p1, ok1 := save_container_record(cdir, live_rec); testing.expect(t, ok1, "save live"); delete(p1)
	p2, ok2 := save_container_record(cdir, legacy_rec); testing.expect(t, ok2, "save legacy"); delete(p2)
	p3, ok3 := save_container_record(cdir, stopped_rec); testing.expect(t, ok3, "save stopped"); delete(p3)

	mock_alive :: proc(pid: i32) -> bool { return pid == 8101 || pid == 8102 }
	mock_rusage :: proc(pid: i32) -> Proc_Rusage_Sample {
		return Proc_Rusage_Sample{cpu_ns = 1000, phys_footprint = 16 * 1024 * 1024, ok = pid > 0}
	}
	mock_pids :: proc(sock_path: string) -> (u64, bool) {
		if strings.has_suffix(sock_path, "/live.sock") {
			return 5, true
		}
		return 0, false
	}

	opts_all := Stats_CLI_Options{all = true}
	targets, err, ok := resolve_stats_targets_with(cdir, opts_all, mock_alive)
	defer {
		destroy_stats_targets(targets)
		delete(err)
	}
	testing.expect(t, ok && len(targets) == 3, "resolve all 3 containers")

	rows := collect_stats_rows(targets, sdir, false, nil, time.tick_now(), mock_rusage, context.allocator, edir, mock_pids)
	defer delete(rows)
	testing.expect_value(t, len(rows), 3)
	for r in rows {
		if r.name == "app" {
			testing.expect(t, r.has_pids && r.pids == 5, "live container populates PIDS=5")
		} else {
			testing.expect(t, !r.has_pids, "unavailable/stopped container falls back to has_pids=false")
		}
	}

	// Verify default table, JSON, and Go template rendering of live PIDS + '--' fallback.
	tbl, terr, tok := format_stats_output_checked(rows, Stats_CLI_Options{})
	defer { delete(tbl); delete(terr) }
	testing.expect(t, tok, "table render succeeds")
	testing.expect(t, strings.contains(tbl, "PIDS"), "table header includes PIDS")

	js, jerr, jok := format_stats_output_checked(rows, Stats_CLI_Options{format = "json"})
	defer { delete(js); delete(jerr) }
	testing.expect(t, jok, "json render succeeds")
	testing.expect(t, strings.contains(js, `"PIDs":"5"`), "json includes live PIDs=5")
	testing.expect(t, strings.contains(js, `"PIDs":"--"`), "json includes -- fallback")

	tpl, perr, pok := format_stats_output_checked(rows, Stats_CLI_Options{format = "{{.Name}}:{{.PIDs}}"})
	defer { delete(tpl); delete(perr) }
	testing.expect(t, pok, "template render succeeds")
	testing.expect(t, strings.contains(tpl, "app:5"), "template renders live PIDs=5")
	testing.expect(t, strings.contains(tpl, "legacy:--"), "template renders fallback --")
	testing.expect(t, strings.contains(tpl, "stopped:--"), "template renders stopped --")

	// Real client helper fails cleanly on missing socket.
	_, real_ok := sample_container_pids("/tmp/dokar_missing_stats_pids.sock")
	testing.expect(t, !real_ok, "sample_container_pids falls back cleanly when socket missing")
}
