package dokar

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "vmm"

STATS_NO_STREAM_SAMPLE_MS :: 250
STATS_STREAM_INTERVAL_MS  :: 1000
STATS_PIDS_TIMEOUT_MS     :: 180

when ODIN_OS == .Darwin {
	foreign import libsystem_stats "system:System.framework"

	@(private = "file")
	DARWIN_RUSAGE_INFO_V4 :: c.int(4)
	@(private = "file")
	DARWIN_RUSAGE_INFO_V6 :: c.int(6)

	@(private = "file")
	Mach_Timebase_Info :: struct {
		numer: u32,
		denom: u32,
	}

	@(default_calling_convention = "c")
	foreign libsystem_stats {
		proc_pid_rusage    :: proc(pid: c.int, flavor: c.int, buffer: rawptr) -> c.int ---
		mach_timebase_info :: proc(info: ^Mach_Timebase_Info) -> c.int ---
	}

	@(private = "file")
	g_mach_tb_numer: u32

	@(private = "file")
	g_mach_tb_denom: u32

	@(private = "file")
	mach_ticks_to_ns :: proc(ticks: u64) -> u64 {
		numer := sync.atomic_load_explicit(&g_mach_tb_numer, .Relaxed)
		denom := sync.atomic_load_explicit(&g_mach_tb_denom, .Relaxed)
		if denom == 0 {
			tb: Mach_Timebase_Info
			if mach_timebase_info(&tb) == 0 && tb.denom > 0 {
				numer = tb.numer
				denom = tb.denom
				sync.atomic_store_explicit(&g_mach_tb_numer, numer, .Relaxed)
				sync.atomic_store_explicit(&g_mach_tb_denom, denom, .Relaxed)
			} else {
				return ticks
			}
		}
		return u64((u128(ticks) * u128(numer)) / u128(denom))
	}
}

Proc_Rusage_Sample :: struct {
	cpu_ns:         u64,
	phys_footprint: u64,
	resident_size:  u64,
	ok:             bool,
}

Rusage_Fn :: #type proc(pid: i32) -> Proc_Rusage_Sample
Pids_Fn   :: #type proc(sock_path: string) -> (pids: u64, ok: bool)

sample_container_pids :: proc(sock_path: string) -> (pids: u64, ok: bool) {
	if len(sock_path) == 0 {
		return 0, false
	}
	return vmm.exec_ipc_query_pids(sock_path, STATS_PIDS_TIMEOUT_MS)
}

// Reads host VMM process CPU time (user + system converted from Mach ticks to ns)
// and physical memory footprint (ri_phys_footprint, matching macOS Activity Monitor
// and reflecting virtio-balloon memory reclamation) via proc_pid_rusage without
// waking any guest vCPU.
sample_proc_rusage :: proc(pid: i32) -> Proc_Rusage_Sample {
	if pid <= 0 {
		return {}
	}
	when ODIN_OS == .Darwin {
		// Verified darwin/arm64 ABI layout for struct rusage_info_v4 (296B) & v6 (464B):
		//   offset 16 (u64[2]): ri_user_time (Mach absolute ticks)
		//   offset 24 (u64[3]): ri_system_time (Mach absolute ticks)
		//   offset 64 (u64[8]): ri_resident_size (bytes)
		//   offset 72 (u64[9]): ri_phys_footprint (bytes)
		buf: [58]u64
		rc := proc_pid_rusage(c.int(pid), DARWIN_RUSAGE_INFO_V6, &buf[0])
		if rc != 0 {
			buf = {}
			rc = proc_pid_rusage(c.int(pid), DARWIN_RUSAGE_INFO_V4, &buf[0])
			if rc != 0 {
				return {}
			}
		}
		total_ticks := buf[2] + buf[3]
		return Proc_Rusage_Sample{
			cpu_ns         = mach_ticks_to_ns(total_ticks),
			resident_size  = buf[8],
			phys_footprint = buf[9],
			ok             = true,
		}
	} else {
		return {}
	}
}

Stats_CLI_Options :: struct {
	all:        bool,
	no_stream:  bool,
	no_trunc:   bool,
	format:     string,
	containers: [dynamic]string,
	show_help:  bool,
	err_msg:    string,
}

destroy_stats_cli_options :: proc(opts: ^Stats_CLI_Options, allocator := context.allocator) {
	delete(opts.containers)
	opts.containers = nil
}

parse_stats_args :: proc(args: []string, allocator := context.allocator) -> (opts: Stats_CLI_Options, ok: bool) {
	opts.containers = make([dynamic]string, 0, len(args), allocator)
	parse_flags := true
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !parse_flags {
			append(&opts.containers, arg)
			continue
		}
		if arg == "--" {
			parse_flags = false
			continue
		}
		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "-a", "--all":
			if has_eq {
				opts.err_msg = arg
				destroy_stats_cli_options(&opts, allocator)
				return opts, false
			}
			opts.all = true
		case "--no-stream":
			if has_eq {
				opts.err_msg = arg
				destroy_stats_cli_options(&opts, allocator)
				return opts, false
			}
			opts.no_stream = true
		case "--no-trunc":
			if has_eq {
				opts.err_msg = arg
				destroy_stats_cli_options(&opts, allocator)
				return opts, false
			}
			opts.no_trunc = true
		case "--format":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--format requires a template string"
					destroy_stats_cli_options(&opts, allocator)
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.format = val
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case:
			if strings.has_prefix(arg, "-") {
				opts.err_msg = arg
				destroy_stats_cli_options(&opts, allocator)
				return opts, false
			}
			append(&opts.containers, arg)
		}
	}
	return opts, true
}

compute_cpu_percent :: proc(prev_cpu_ns: u64, curr_cpu_ns: u64, elapsed_ns: i64) -> f64 {
	if elapsed_ns <= 0 || curr_cpu_ns <= prev_cpu_ns {
		return 0.0
	}
	delta_cpu := f64(curr_cpu_ns - prev_cpu_ns)
	return (delta_cpu / f64(elapsed_ns)) * 100.0
}

compute_mem_percent :: proc(mem_used: u64, mem_limit: u64) -> f64 {
	if mem_limit == 0 || mem_used == 0 {
		return 0.0
	}
	return (f64(mem_used) / f64(mem_limit)) * 100.0
}

truncate_container_id :: proc(id: string, no_trunc: bool) -> string {
	if no_trunc || len(id) <= 12 {
		return id
	}
	return id[:12]
}

@(private = "file")
format_scaled_bytes :: proc(bytes: u64, base: f64, units: []string, allocator := context.allocator) -> string {
	if bytes == 0 {
		return strings.clone("0B", allocator)
	}
	if f64(bytes) < base {
		return fmt.aprintf("%dB", bytes, allocator = allocator)
	}
	val := f64(bytes)
	unit_idx := -1
	for val >= base && unit_idx + 1 < len(units) {
		val /= base
		unit_idx += 1
	}
	// Promote if rounding would hit base (e.g. 1023.96 KiB -> 1 MiB).
	if unit_idx + 1 < len(units) && val >= base - 0.05 {
		val /= base
		unit_idx += 1
	}

	raw: string
	if val >= 100.0 {
		raw = fmt.aprintf("%.1f", val, allocator = allocator)
	} else {
		raw = fmt.aprintf("%.2f", val, allocator = allocator)
	}
	defer delete(raw, allocator)

	trimmed := raw
	if strings.index_byte(trimmed, '.') >= 0 {
		trimmed = strings.trim_right(trimmed, "0")
		trimmed = strings.trim_right(trimmed, ".")
	}
	return fmt.aprintf("%s%s", trimmed, units[unit_idx], allocator = allocator)
}

// Binary IEC units (B, KiB, MiB, GiB, TiB) matching Docker MemUsage / MemLimit formatting.
format_iec_bytes :: proc(bytes: u64, allocator := context.allocator) -> string {
	units := [5]string{"KiB", "MiB", "GiB", "TiB", "PiB"}
	return format_scaled_bytes(bytes, 1024.0, units[:], allocator)
}

// Decimal SI units (B, kB, MB, GB, TB) matching Docker NetIO / BlockIO formatting.
format_si_bytes :: proc(bytes: u64, allocator := context.allocator) -> string {
	units := [5]string{"kB", "MB", "GB", "TB", "PB"}
	return format_scaled_bytes(bytes, 1000.0, units[:], allocator)
}

Stats_Row :: struct {
	container:   string,
	id:          string,
	name:        string,
	running:     bool,
	cpu_percent: f64,
	mem_used:    u64,
	mem_limit:   u64,
	mem_percent: f64,
	net_rx:      u64,
	net_tx:      u64,
	blk_read:    u64,
	blk_write:   u64,
	has_pids:    bool,
	pids:        u64,
}

@(private)
stats_table_headers :: proc(alloc: mem.Allocator) -> map[string]string {
	m := make(map[string]string, 12, alloc)
	m["Container"] = "CONTAINER"
	m["ID"] = "CONTAINER ID"
	m["Name"] = "NAME"
	m["CPUPerc"] = "CPU %"
	m["MemUsage"] = "MEM USAGE / LIMIT"
	m["MemPerc"] = "MEM %"
	m["NetIO"] = "NET I/O"
	m["BlockIO"] = "BLOCK I/O"
	m["PIDs"] = "PIDS"
	return m
}

@(private = "file")
format_stats_row_strings :: proc(
	row: Stats_Row,
	alloc: mem.Allocator,
) -> (
	cpu_s: string,
	mem_usage_s: string,
	mem_perc_s: string,
	net_io_s: string,
	blk_io_s: string,
	pids_s: string,
) {
	if !row.running {
		return "0.00%", "0B / 0B", "0.00%", "0B / 0B", "0B / 0B", "--"
	}
	cpu_s = fmt.aprintf("%.2f%%", row.cpu_percent, allocator = alloc)
	used_s := format_iec_bytes(row.mem_used, alloc)
	lim_s := format_iec_bytes(row.mem_limit, alloc)
	mem_usage_s = fmt.aprintf("%s / %s", used_s, lim_s, allocator = alloc)
	mem_perc_s = fmt.aprintf("%.2f%%", row.mem_percent, allocator = alloc)
	rx_s := format_si_bytes(row.net_rx, alloc)
	tx_s := format_si_bytes(row.net_tx, alloc)
	net_io_s = fmt.aprintf("%s / %s", rx_s, tx_s, allocator = alloc)
	br_s := format_si_bytes(row.blk_read, alloc)
	bw_s := format_si_bytes(row.blk_write, alloc)
	blk_io_s = fmt.aprintf("%s / %s", br_s, bw_s, allocator = alloc)
	pids_s = fmt.aprintf("%d", row.pids, allocator = alloc) if row.has_pids else "--"
	return
}

@(private)
build_stats_row_json :: proc(row: Stats_Row, alloc: mem.Allocator) -> json.Value {
	cpu_s, mem_usage_s, mem_perc_s, net_io_s, blk_io_s, pids_s := format_stats_row_strings(row, alloc)

	obj := make(json.Object, 12, alloc)
	obj["Container"] = json.String(row.container)
	obj["ID"] = json.String(row.id)
	obj["Name"] = json.String(row.name)
	obj["CPUPerc"] = json.String(cpu_s)
	obj["MemUsage"] = json.String(mem_usage_s)
	obj["MemPerc"] = json.String(mem_perc_s)
	obj["NetIO"] = json.String(net_io_s)
	obj["BlockIO"] = json.String(blk_io_s)
	obj["PIDs"] = json.String(pids_s)
	return obj
}

format_stats_output_checked :: proc(
	rows: []Stats_Row,
	opts: Stats_CLI_Options,
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	if len(opts.format) > 0 {
		tmpl, perr, pok := template_parse(opts.format, allocator)
		if !pok {
			return "", perr, false
		}
		defer template_destroy(&tmpl)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)

		headers := stats_table_headers(a)
		items := make([]json.Value, len(rows), a)
		for r, i in rows {
			items[i] = build_stats_row_json(r, a)
		}
		return template_render_items(&tmpl, items, headers, true, allocator)
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	Display_Row :: struct {
		id:        string,
		name:      string,
		cpu:       string,
		mem_usage: string,
		mem_perc:  string,
		net_io:    string,
		blk_io:    string,
		pids:      string,
	}

	drows := make([]Display_Row, len(rows), a)
	w_id := len("CONTAINER ID")
	w_name := len("NAME")
	w_cpu := len("CPU %")
	w_mem := len("MEM USAGE / LIMIT")
	w_mperc := len("MEM %")
	w_net := len("NET I/O")
	w_blk := len("BLOCK I/O")

	for r, i in rows {
		cpu_s, mem_usage_s, mem_perc_s, net_io_s, blk_io_s, pids_s := format_stats_row_strings(r, a)
		drows[i] = Display_Row{
			id        = r.id,
			name      = r.name,
			cpu       = cpu_s,
			mem_usage = mem_usage_s,
			mem_perc  = mem_perc_s,
			net_io    = net_io_s,
			blk_io    = blk_io_s,
			pids      = pids_s,
		}
		if len(r.id) > w_id do w_id = len(r.id)
		if len(r.name) > w_name do w_name = len(r.name)
		if len(cpu_s) > w_cpu do w_cpu = len(cpu_s)
		if len(mem_usage_s) > w_mem do w_mem = len(mem_usage_s)
		if len(mem_perc_s) > w_mperc do w_mperc = len(mem_perc_s)
		if len(net_io_s) > w_net do w_net = len(net_io_s)
		if len(blk_io_s) > w_blk do w_blk = len(blk_io_s)
	}

	sb := strings.builder_make(allocator)
	write_padded_col(&sb, "CONTAINER ID", w_id + 3)
	write_padded_col(&sb, "NAME", w_name + 3)
	write_padded_col(&sb, "CPU %", w_cpu + 3)
	write_padded_col(&sb, "MEM USAGE / LIMIT", w_mem + 3)
	write_padded_col(&sb, "MEM %", w_mperc + 3)
	write_padded_col(&sb, "NET I/O", w_net + 3)
	write_padded_col(&sb, "BLOCK I/O", w_blk + 3)
	strings.write_string(&sb, "PIDS\n")

	for d in drows {
		write_padded_col(&sb, d.id, w_id + 3)
		write_padded_col(&sb, d.name, w_name + 3)
		write_padded_col(&sb, d.cpu, w_cpu + 3)
		write_padded_col(&sb, d.mem_usage, w_mem + 3)
		write_padded_col(&sb, d.mem_perc, w_mperc + 3)
		write_padded_col(&sb, d.net_io, w_net + 3)
		write_padded_col(&sb, d.blk_io, w_blk + 3)
		strings.write_string(&sb, d.pids)
		strings.write_byte(&sb, '\n')
	}

	return strings.to_string(sb), "", true
}

// Removes stale or corrupt *.stats files whose VMM process is no longer alive.
// Never creates stats_dir if it does not exist.
prune_stale_stats_files_with :: proc(
	stats_dir: string,
	alive_fn: PID_Alive_Fn,
	allocator := context.allocator,
) -> int {
	if len(stats_dir) == 0 || !os.is_dir(stats_dir) {
		return 0
	}
	entries, derr := os.read_all_directory_by_path(stats_dir, allocator)
	if derr != nil {
		return 0
	}
	defer os.file_info_slice_delete(entries, allocator)

	removed := 0
	for fi in entries {
		if fi.type == .Directory || !strings.has_suffix(fi.name, ".stats") {
			continue
		}
		fpath := join_dir_file(stats_dir, fi.name, allocator)
		snap, ok := vmm.stats_snapshot_read_file(fpath)
		alive := ok && snap.pid > 0 && (alive_fn(snap.pid) if alive_fn != nil else is_pid_alive(snap.pid))
		if !alive {
			if os.remove(fpath) == nil {
				removed += 1
			}
		}
		delete(fpath, allocator)
	}
	return removed
}

prune_stale_stats_files :: proc(stats_dir: string, allocator := context.allocator) -> int {
	return prune_stale_stats_files_with(stats_dir, is_pid_alive, allocator)
}

@(private)
Stats_Target :: struct {
	query: string,
	rec:   Container_Record,
}

@(private)
destroy_stats_targets :: proc(targets: []Stats_Target, allocator := context.allocator) {
	for &t in targets {
		delete(t.query, allocator)
		destroy_container_record(&t.rec, allocator)
	}
	delete(targets, allocator)
}

@(private)
resolve_stats_targets_with :: proc(
	containers_dir: string,
	opts: Stats_CLI_Options,
	alive_fn: PID_Alive_Fn,
	allocator := context.allocator,
) -> (targets: []Stats_Target, err_msg: string, ok: bool) {
	if len(opts.containers) == 0 {
		recs := list_all_containers_with(containers_dir, alive_fn, allocator) if opts.all else list_live_containers_with(containers_dir, alive_fn, allocator)
		out := make([]Stats_Target, len(recs), allocator)
		for r, i in recs {
			out[i] = Stats_Target{
				query = strings.clone(truncate_container_id(r.id, opts.no_trunc), allocator),
				rec   = r,
			}
		}
		delete(recs, allocator)
		return out, "", true
	}

	all := list_all_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(all, allocator)

	used := make([]bool, len(all), allocator)
	defer delete(used, allocator)

	out := make([dynamic]Stats_Target, 0, len(opts.containers), allocator)
	for q in opts.containers {
		idx, status := resolve_container_target(all, q)
		switch status {
		case .Not_Found:
			destroy_stats_targets(out[:], allocator)
			return nil, fmt.aprintf("no such container: %s", q, allocator = allocator), false
		case .Ambiguous:
			destroy_stats_targets(out[:], allocator)
			return nil, fmt.aprintf("multiple containers match prefix '%s'", q, allocator = allocator), false
		case .Found:
			// Avoid duplicate rows if the same container is referenced twice; clone ownership by moving once.
			if used[idx] {
				continue
			}
			used[idx] = true
			append(&out, Stats_Target{
				query = strings.clone(q, allocator),
				rec   = all[idx],
			})
			// Zero out slot in `all` so defer destroy_container_records doesn't double-free moved record.
			all[idx] = {}
		}
	}
	return out[:], "", true
}

Prev_CPU_Sample :: struct {
	pid:    i32,
	cpu_ns: u64,
	tick:   time.Tick,
}

@(private)
collect_stats_rows :: proc(
	targets: []Stats_Target,
	stats_dir: string,
	no_trunc: bool,
	prev_map: ^map[string]Prev_CPU_Sample,
	now_tick: time.Tick,
	rusage_fn: Rusage_Fn,
	allocator := context.allocator,
	exec_dir: string = "",
	pids_fn: Pids_Fn = nil,
) -> []Stats_Row {
	rows := make([]Stats_Row, len(targets), allocator)
	sample_fn: Rusage_Fn = rusage_fn if rusage_fn != nil else sample_proc_rusage
	query_pids: Pids_Fn = pids_fn if pids_fn != nil else sample_container_pids

	for t, i in targets {
		r := t.rec
		running := container_effective_status(r) == "running" && r.pid > 0
		disp_id := truncate_container_id(r.id, no_trunc)
		row := Stats_Row{
			container = t.query if len(t.query) > 0 else disp_id,
			id        = disp_id,
			name      = r.name,
			running   = running,
		}
		if running {
			mem_limit := r.mem_mib * 1024 * 1024
			row.mem_limit = mem_limit

			ru := sample_fn(r.pid)
			if ru.ok {
				row.mem_used = ru.phys_footprint if ru.phys_footprint > 0 else ru.resident_size
				row.mem_percent = compute_mem_percent(row.mem_used, mem_limit)

				if prev_map != nil {
					if prev, has_prev := prev_map^[r.id]; has_prev && prev.pid == r.pid {
						elapsed_ns := time.duration_nanoseconds(time.tick_diff(prev.tick, now_tick))
						row.cpu_percent = compute_cpu_percent(prev.cpu_ns, ru.cpu_ns, elapsed_ns)
					}
					if _, exists := prev_map^[r.id]; !exists {
						prev_map^[strings.clone(r.id, allocator)] = Prev_CPU_Sample{
							pid    = r.pid,
							cpu_ns = ru.cpu_ns,
							tick   = now_tick,
						}
					} else {
						prev_map^[r.id] = Prev_CPU_Sample{
							pid    = r.pid,
							cpu_ns = ru.cpu_ns,
							tick   = now_tick,
						}
					}
				}
			}

			if len(stats_dir) > 0 {
				stp := container_stats_path(stats_dir, r.id, allocator)
				if snap, sok := vmm.stats_snapshot_read_file(stp); sok && (snap.pid == 0 || snap.pid == r.pid) {
					row.net_rx = snap.net_rx_bytes
					row.net_tx = snap.net_tx_bytes
					row.blk_read = snap.blk_read_bytes
					row.blk_write = snap.blk_write_bytes
				}
				delete(stp, allocator)
			}

			// Query guest PIDS strictly on-demand AFTER sampling CPU rusage so the
			// measurement window is uncontaminated and idle containers stay at 0.00% CPU.
			sock_path := r.exec_sock_path
			owns_sock_path := false
			if len(sock_path) == 0 && len(exec_dir) > 0 {
				sock_path = container_exec_sock_path(exec_dir, r.id, allocator)
				owns_sock_path = true
			}
			if len(sock_path) > 0 {
				if pids, pok := query_pids(sock_path); pok {
					row.has_pids = true
					row.pids = pids
				}
			}
			if owns_sock_path {
				delete(sock_path, allocator)
			}
		}
		rows[i] = row
	}
	return rows
}

@(private = "file")
destroy_prev_cpu_map :: proc(m: ^map[string]Prev_CPU_Sample, allocator := context.allocator) {
	for k in m^ {
		delete(k, allocator)
	}
	delete(m^)
}

@(private = "file")
g_stats_stream_stop: bool

@(private = "file")
on_stats_stream_signal :: proc "c" (sig: posix.Signal) {
	_ = sig
	sync.atomic_store(&g_stats_stream_stop, true)
}

@(private = "file")
stats_sleep_interruptible_ms :: proc(total_ms: int) {
	rem := total_ms
	for rem > 0 && !sync.atomic_load(&g_stats_stream_stop) {
		step := min(50, rem)
		time.sleep(time.Duration(step) * time.Millisecond)
		rem -= step
	}
}

@(private = "file")
stats_write_stdout :: proc(s: string) {
	if len(s) == 0 {
		return
	}
	_, _ = os.write(os.stdout, transmute([]u8)s)
}

STATS_USAGE_TEMPLATE :: `Usage: {PROG} stats [OPTIONS] [CONTAINER...]
Display a live stream of container(s) resource usage statistics (daemonless).

Options:
  -a, --all            Show all containers (default shows just running)
      --format string  Format output using a Go template ('json', 'table ...', '{{...}}')
      --no-stream      Disable streaming stats and only pull the first result
      --no-trunc       Do not truncate output`

format_stats_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(STATS_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_stats :: proc(args: []string) -> int {
	opts, ok := parse_stats_args(args, context.allocator)
	defer destroy_stats_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown stats option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("stats [OPTIONS] [CONTAINER...]")
		return 2
	}
	if opts.show_help {
		out := format_stats_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}

	// Validate --format template upfront before sampling.
	if len(opts.format) > 0 {
		check_out, check_err, check_ok := format_stats_output_checked(nil, opts, context.allocator)
		delete(check_out)
		if !check_ok {
			defer delete(check_err)
			fmt.eprintf("error: %s\n", check_err)
			return 1
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	sdir := resolve_stats_dir(env, context.allocator)
	defer delete(sdir)
	edir := resolve_exec_dir(env, context.allocator)
	defer delete(edir)

	_ = prune_stale_stats_files(sdir, context.allocator)

	prev_map := make(map[string]Prev_CPU_Sample, 16, context.allocator)
	defer destroy_prev_cpu_map(&prev_map, context.allocator)

	// Initial target resolution and baseline CPU sample (t0).
	targets0, terr0, tok0 := resolve_stats_targets_with(cdir, opts, is_pid_alive, context.allocator)
	if !tok0 {
		defer delete(terr0)
		fmt.eprintf("error: %s\n", terr0)
		return 1
	}
	has_any_running := false
	t0 := time.tick_now()
	for t in targets0 {
		if container_effective_status(t.rec) == "running" && t.rec.pid > 0 {
			has_any_running = true
			ru := sample_proc_rusage(t.rec.pid)
			if ru.ok {
				prev_map[strings.clone(t.rec.id, context.allocator)] = Prev_CPU_Sample{
					pid    = t.rec.pid,
					cpu_ns = ru.cpu_ns,
					tick   = t0,
				}
			}
		}
	}

	if opts.no_stream {
		defer destroy_stats_targets(targets0, context.allocator)
		if has_any_running {
			time.sleep(STATS_NO_STREAM_SAMPLE_MS * time.Millisecond)
		}
		now_tick := time.tick_now()
		rows := collect_stats_rows(targets0, sdir, opts.no_trunc, &prev_map, now_tick, sample_proc_rusage, context.allocator, edir, sample_container_pids)
		defer delete(rows)
		out, ferr, fok := format_stats_output_checked(rows, opts, context.allocator)
		if !fok {
			defer delete(ferr)
			fmt.eprintf("error: %s\n", ferr)
			return 1
		}
		defer delete(out)
		stats_write_stdout(out)
		return 0
	}

	destroy_stats_targets(targets0, context.allocator)

	// Streaming mode: catch SIGINT / SIGTERM cleanly so terminal state stays clean.
	sync.atomic_store(&g_stats_stream_stop, false)
	posix.signal(.SIGINT, on_stats_stream_signal)
	posix.signal(.SIGTERM, on_stats_stream_signal)
	defer {
		posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	}

	if has_any_running {
		stats_sleep_interruptible_ms(STATS_NO_STREAM_SAMPLE_MS)
	}

	is_tty := bool(posix.isatty(posix.STDOUT_FILENO))

	for !sync.atomic_load(&g_stats_stream_stop) {
		targets, terr, tok := resolve_stats_targets_with(cdir, opts, is_pid_alive, context.allocator)
		if !tok {
			// If an explicit container was removed mid-stream, render empty/remaining cleanly or stop.
			delete(terr)
			break
		}

		now_tick := time.tick_now()
		rows := collect_stats_rows(targets, sdir, opts.no_trunc, &prev_map, now_tick, sample_proc_rusage, context.allocator, edir, sample_container_pids)
		out, ferr, fok := format_stats_output_checked(rows, opts, context.allocator)
		delete(rows)
		destroy_stats_targets(targets, context.allocator)

		if !fok {
			delete(ferr)
			return 1
		}

		if is_tty {
			frame := fmt.aprintf("\x1b[2J\x1b[H%s", out, allocator = context.allocator)
			stats_write_stdout(frame)
			delete(frame)
		} else {
			stats_write_stdout(out)
		}
		delete(out)

		stats_sleep_interruptible_ms(STATS_STREAM_INTERVAL_MS)
	}
	return 0
}
