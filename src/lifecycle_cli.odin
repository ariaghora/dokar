package dokar

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "docker_api"
import "vmm"

// =============================================================================
// Persistent Container Lifecycle: dokar start & dokar restart
// =============================================================================

Start_CLI_Options :: struct {
	attach:      bool,
	interactive: bool,
	targets:     [dynamic]string,
	show_help:   bool,
	err_msg:     string,
}

Restart_CLI_Options :: struct {
	timeout_seconds: int,
	targets:         [dynamic]string,
	show_help:       bool,
	err_msg:         string,
}

destroy_start_cli_options :: proc(opts: ^Start_CLI_Options) {
	delete(opts.targets)
	opts.targets = nil
}

destroy_restart_cli_options :: proc(opts: ^Restart_CLI_Options) {
	delete(opts.targets)
	opts.targets = nil
}

parse_start_args :: proc(
	args: []string,
	allocator := context.allocator,
) -> (opts: Start_CLI_Options, ok: bool) {
	opts.targets = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		if arg == "-h" || arg == "--help" {
			destroy_start_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if arg == "-a" || arg == "--attach" {
			opts.attach = true
			continue
		}
		if arg == "-i" || arg == "--interactive" {
			opts.interactive = true
			continue
		}
		if arg == "-ai" || arg == "-ia" {
			opts.attach = true
			opts.interactive = true
			continue
		}
		if strings.has_prefix(arg, "-") {
			destroy_start_cli_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		append(&opts.targets, arg)
	}
	if len(opts.targets) == 0 {
		destroy_start_cli_options(&opts)
		opts.err_msg = "start requires at least 1 container name or ID"
		return opts, false
	}
	if (opts.attach || opts.interactive) && len(opts.targets) > 1 {
		destroy_start_cli_options(&opts)
		opts.err_msg = "you cannot start and attach multiple containers at once"
		return opts, false
	}
	return opts, true
}

parse_restart_args :: proc(
	args: []string,
	allocator := context.allocator,
) -> (opts: Restart_CLI_Options, ok: bool) {
	opts.timeout_seconds = 10
	opts.targets = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_restart_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-t", "--time":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_restart_cli_options(&opts)
						opts.err_msg = "--time requires a non-negative integer (seconds)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				secs, sok := strconv.parse_int(val)
				if !sok || secs < 0 {
					destroy_restart_cli_options(&opts)
					opts.err_msg = "invalid --time value (expected non-negative seconds)"
					return opts, false
				}
				opts.timeout_seconds = secs
			case:
				destroy_restart_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.targets, arg)
	}
	if len(opts.targets) == 0 {
		destroy_restart_cli_options(&opts)
		opts.err_msg = "restart requires at least 1 container name or ID"
		return opts, false
	}
	return opts, true
}

@(private)
parse_port_forward_from_saved :: proc(raw: string) -> (pf: vmm.Port_Forward, ok: bool) {
	if len(raw) == 0 {
		return {}, false
	}
	if pf_direct, dok := parse_port_forward(raw); dok {
		return pf_direct, true
	}
	// Legacy state format: "127.0.0.1:8080->80/tcp"
	arrow := strings.index(raw, "->")
	if arrow < 0 {
		return {}, false
	}
	converted := fmt.aprintf("%s:%s", raw[:arrow], raw[arrow + 2:], allocator = context.temp_allocator)
	defer delete(converted, context.temp_allocator)
	return parse_port_forward(converted)
}

@(private)
prepare_saved_mounts :: proc(
	mounts: []vmm.Bind_Mount,
	volumes_dir: string,
	allocator := context.allocator,
) -> (out: []vmm.Bind_Mount, err_msg: string, ok: bool) {
	if len(mounts) == 0 {
		return nil, "", true
	}
	res := make([dynamic]vmm.Bind_Mount, 0, len(mounts), allocator)
	for m in mounts {
		switch m.kind {
		case .Docker_Sock:
			append(&res, vmm.Bind_Mount{
				kind       = .Docker_Sock,
				host_path  = strings.clone(m.host_path, allocator),
				guest_path = strings.clone(m.guest_path, allocator),
				read_only  = m.read_only,
			})
		case .Volume:
			host_mp := ""
			if len(m.volume_name) > 0 {
				mp, verr, vok := ensure_named_volume(volumes_dir, m.volume_name, allocator)
				if !vok {
					destroy_bind_mounts(res[:], allocator)
					delete(res)
					return nil, verr, false
				}
				host_mp = mp
			} else if len(m.host_path) > 0 && os.is_dir(m.host_path) {
				host_mp = strings.clone(m.host_path, allocator)
			} else {
				destroy_bind_mounts(res[:], allocator)
				delete(res)
				return nil, fmt.aprintf("saved volume mount '%s' is unavailable", m.guest_path, allocator = allocator), false
			}
			append(&res, vmm.Bind_Mount{
				kind         = .Volume,
				volume_name  = strings.clone(m.volume_name, allocator),
				host_path    = host_mp,
				guest_path   = strings.clone(m.guest_path, allocator),
				read_only    = m.read_only,
				is_file      = false,
				is_anonymous = m.is_anonymous,
			})
		case .Bind:
			if is_docker_sock_host_path(m.host_path) {
				append(&res, vmm.Bind_Mount{
					kind       = .Docker_Sock,
					host_path  = strings.clone(m.host_path, allocator),
					guest_path = strings.clone(m.guest_path, allocator),
					read_only  = m.read_only,
				})
				continue
			}
			canon, is_file, verr, vok := validate_bind_mount_host_path(m.host_path, allocator)
			if !vok {
				destroy_bind_mounts(res[:], allocator)
				delete(res)
				return nil, verr, false
			}
			append(&res, vmm.Bind_Mount{
				kind       = .Bind,
				host_path  = canon,
				guest_path = strings.clone(m.guest_path, allocator),
				read_only  = m.read_only,
				is_file    = is_file,
			})
		}
	}
	return res[:], "", true
}

@(private)
run_saved_container :: proc(
	env: Env_Paths,
	containers_dir: string,
	rec: Container_Record,
	attached: bool,
	interactive: bool,
	log_path: string,
	ready_path: string,
) -> int {
	defer if len(ready_path) > 0 {
		_ = os.remove(ready_path)
	}

	resolved_kernel := resolve_asset_path_with(
		rec.kernel_path,
		len(rec.kernel_path) > 0,
		DEFAULT_KERNEL_NAME,
		env,
		os.is_file,
		LOCAL_CACHE_DIR,
		context.allocator,
	)
	defer delete(resolved_kernel)

	resolved_initrd := resolve_asset_path_with(
		rec.initrd_path,
		len(rec.initrd_path) > 0,
		DEFAULT_INITRD_NAME,
		env,
		os.is_file,
		LOCAL_CACHE_DIR,
		context.allocator,
	)
	defer delete(resolved_initrd)

	if len(resolved_kernel) == 0 || !os.is_file(resolved_kernel) {
		fmt.eprintf("error: kernel image not found at '%s'\n", resolved_kernel)
		return 1
	}
	if len(resolved_initrd) == 0 || !os.is_file(resolved_initrd) {
		fmt.eprintf("error: initramfs archive not found at '%s'\n", resolved_initrd)
		return 1
	}

	effective_rootfs := ""
	if len(rec.rootfs_path) > 0 && os.is_file(rec.rootfs_path) {
		effective_rootfs = rec.rootfs_path
	} else if rec.rootfs_owned {
		fmt.eprintf("error: saved container rootfs '%s' for container '%s' no longer exists\n", rec.rootfs_path, rec.name)
		return 1
	} else if len(rec.base_rootfs_path) > 0 && os.is_file(rec.base_rootfs_path) {
		effective_rootfs = rec.base_rootfs_path
	} else {
		fmt.eprintf("error: container '%s' has no replayable rootfs image recorded\n", rec.name)
		return 1
	}

	volumes_dir := resolve_volumes_dir(env, context.allocator)
	defer delete(volumes_dir)

	canonical_mounts, mount_err, mount_ok := prepare_saved_mounts(rec.mounts, volumes_dir, context.allocator)
	defer {
		destroy_bind_mounts(canonical_mounts, context.allocator)
		delete(canonical_mounts, context.allocator)
		delete(mount_err, context.allocator)
	}
	if !mount_ok {
		fmt.eprintf("error: %s\n", mount_err)
		return 125
	}

	pfs := make([dynamic]vmm.Port_Forward, 0, len(rec.port_specs) + len(rec.ports))
	defer delete(pfs)
	port_src := rec.port_specs if len(rec.port_specs) > 0 else rec.ports
	for ps in port_src {
		if pf, pok := parse_port_forward_from_saved(ps); pok {
			append(&pfs, pf)
		}
	}

	port_strs := format_port_forwards_for_state(pfs[:], context.allocator)
	defer {
		for s in port_strs do delete(s)
		delete(port_strs)
	}

	exec_dir := resolve_exec_dir(env, context.allocator)
	defer delete(exec_dir)
	exec_sock_path := strings.clone(rec.exec_sock_path) if len(rec.exec_sock_path) > 0 else container_exec_sock_path(exec_dir, rec.id)
	defer delete(exec_sock_path)

	stats_dir := resolve_stats_dir(env, context.allocator)
	defer delete(stats_dir)
	stats_path := container_stats_path(stats_dir, rec.id, context.allocator)
	defer delete(stats_path)

	eff_log_path := strings.clone(log_path) if len(log_path) > 0 else ""
	defer delete(eff_log_path)
	if attached && len(eff_log_path) == 0 {
		storage_root := resolve_container_storage_root(env, context.allocator)
		eff_log_path = container_console_log_path(storage_root, rec.id, context.allocator)
		delete(storage_root)
	}
	vmm_console_log := ""
	vmm_console_ts_log := ""
	defer delete(vmm_console_ts_log)
	if attached && len(eff_log_path) > 0 {
		if slash := strings.last_index_byte(eff_log_path, '/'); slash > 0 {
			_ = os.make_directory_all(eff_log_path[:slash])
		}
		if lf, lerr := os.open(eff_log_path, {.Write, .Create, .Append}); lerr == nil {
			_ = os.close(lf)
		}
		vmm_console_log = eff_log_path
	} else if !attached && len(eff_log_path) > 0 {
		vmm_console_ts_log = container_log_ts_path(eff_log_path, context.allocator)
	}

	extra_hosts := parse_extra_hosts_from_state(rec.extra_hosts, context.allocator)
	defer {
		destroy_extra_hosts(extra_hosts, context.allocator)
		delete(extra_hosts, context.allocator)
	}
	tmpfs_mounts := parse_tmpfs_from_state(rec.tmpfs_specs, context.allocator)
	defer {
		destroy_tmpfs_mounts(tmpfs_mounts, context.allocator)
		delete(tmpfs_mounts, context.allocator)
	}

	networks_dir := resolve_networks_dir(env, context.allocator)
	defer delete(networks_dir)

	ep, ep_err, ep_ok := prepare_container_network_endpoint(
		networks_dir,
		rec.network_mode,
		rec.id,
		rec.network_ip,
		nil,
		is_pid_alive,
		context.allocator,
		containers_dir,
	)
	defer destroy_network_endpoint(&ep, context.allocator)
	defer delete(ep_err)
	if !ep_ok {
		fmt.eprintf("error: %s\n", ep_err)
		return 125
	}
	net_ip_str := format_ipv4(ep.guest_ip, context.allocator) if ep.network_name != "none" else strings.clone("")
	defer delete(net_ip_str)
	net_gw_str := format_ipv4(ep.gateway_ip, context.allocator) if ep.network_name != "none" else strings.clone("")
	defer delete(net_gw_str)
	net_mac_str := format_mac(ep.guest_mac, context.allocator) if ep.network_name != "none" else strings.clone("")
	defer delete(net_mac_str)

	if !update_container_running_state(
		containers_dir,
		rec.id,
		i32(posix.getpid()),
		port_strs,
		eff_log_path,
		exec_sock_path,
		!attached,
		context.allocator,
		ep.network_id,
		net_ip_str,
		net_gw_str,
		net_mac_str,
	) {
		fmt.eprintf("error: failed to update state for container '%s'\n", rec.name)
		return 1
	}

	final_exit_code := 1
	defer {
		_ = mark_container_exited(containers_dir, rec.id, final_exit_code, time.to_unix_seconds(time.now()), context.allocator)
		_ = os.remove(exec_sock_path)
		_ = os.remove(stats_path)
	}

	ports_ctx := Run_Ports_Bound_Ctx{
		containers_dir = containers_dir,
		container_id   = rec.id,
		ready_path     = ready_path,
		detached       = !attached,
	}

	fallback_cmd: []string
	owns_fallback_cmd := false
	defer if owns_fallback_cmd {
		delete(fallback_cmd)
	}
	cmd_argv := rec.argv
	if len(cmd_argv) == 0 && !rec.has_entrypoint && len(rec.command) > 0 {
		fallback_cmd = strings.fields(rec.command, context.allocator)
		owns_fallback_cmd = true
		cmd_argv = fallback_cmd
	}

	cfg_uid: u32 = 0
	cfg_has_uid := false
	cfg_gid: u32 = 0
	cfg_has_gid := false
	if len(rec.user) > 0 {
		if uspec, uok := parse_user_spec_full(rec.user); uok {
			cfg_uid = uspec.uid
			cfg_has_uid = uspec.has_uid
			cfg_gid = uspec.gid
			cfg_has_gid = uspec.has_gid
		}
	}

	eff_mem := rec.mem_mib if rec.mem_mib >= 32 else resolve_default_run_mem_mib()
	eff_vcpus := rec.vcpus if rec.vcpus > 0 else resolve_default_run_cpus()
	enable_net := ep.network_name != "none"
	no_tty := !attached || (!rec.tty && !interactive)
	saved_dns := make([dynamic][4]u8, 0, len(rec.dns_servers), context.allocator)
	defer delete(saved_dns)
	for ds in rec.dns_servers {
		if ip, dok := parse_dns_ipv4(ds); dok {
			append(&saved_dns, ip)
		}
	}
	vmm_net_cfg := build_vmm_net_config(ep, rec.id, rec.name, rec.network_aliases, i32(posix.getpid()), saved_dns[:])

	docker_api_srv: docker_api.Server
	has_docker_sock, docker_sock_ro := find_docker_sock_mount(canonical_mounts)
	if has_docker_sock {
		dokar_home := resolve_data_dir_from_env(env, context.allocator)
		oci_dir := resolve_oci_store_dir(env, context.allocator)
		docker_api.server_init(&docker_api_srv, docker_api.Config{
			dokar_home     = dokar_home,
			containers_dir = containers_dir,
			networks_dir   = networks_dir,
			oci_dir        = oci_dir,
			read_only      = docker_sock_ro,
			server_version = DOKAR_VERSION,
		}, context.allocator)
		delete(dokar_home)
		delete(oci_dir)
	}
	defer if has_docker_sock {
		docker_api.server_destroy(&docker_api_srv)
	}
	docker_sock_handler := docker_api.server_handler(&docker_api_srv) if has_docker_sock else vmm.Docker_Sock_Handler{}

	cap_drop_mask, has_cap_drop_mask, bad_cap, cap_ok := resolve_cap_drop_mask(rec.cap_add, rec.cap_drop)
	if !cap_ok {
		fmt.eprintf("error: invalid saved Linux capability '%s'\n", bad_cap)
		return 125
	}

	cfg := vmm.Boot_Config{
		kernel_path      = resolved_kernel,
		initrd_path      = resolved_initrd,
		rootfs_path      = effective_rootfs,
		cmdline          = RUN_CMDLINE_QUIET,
		mem_mib          = eff_mem,
		vcpu_count       = eff_vcpus,
		run_mode         = true,
		read_only        = rec.read_only,
		use_overlay      = rec.use_overlay && !rec.read_only,
		enable_net       = enable_net,
		use_rosetta      = container_uses_rosetta(rec),
		net_config       = vmm_net_cfg,
		port_forwards    = pfs[:],
		mounts           = canonical_mounts,
		extra_hosts      = extra_hosts,
		tmpfs_mounts     = tmpfs_mounts,
		cap_drop_mask     = cap_drop_mask,
		has_cap_drop_mask = has_cap_drop_mask,
		console_log_path = vmm_console_log,
		console_ts_log_path = vmm_console_ts_log,
		no_tty           = no_tty,
		workdir          = rec.workdir,
		hostname            = rec.hostname if len(rec.hostname) > 0 else rec.id,
		entrypoint          = rec.entrypoint,
		has_entrypoint      = rec.has_entrypoint,
		user_spec           = rec.user,
		uid                 = cfg_uid,
		has_uid             = cfg_has_uid,
		gid                 = cfg_gid,
		has_gid             = cfg_has_gid,
		envs                = rec.env,
		command             = cmd_argv,
		exec_sock_path      = exec_sock_path,
		stats_path          = stats_path,
		on_ports_bound      = on_run_ports_bound,
		on_ports_bound_data = &ports_ctx,
		docker_sock_handler = docker_sock_handler,
	}

	sup := run_supervised_boot(cfg, rec.restart_policy, containers_dir, rec.id, pfs[:], &ports_ctx, rec.healthcheck)
	res := sup.last_boot_result
	if res.stop_reason == .Error {
		fmt.eprintf("dokar error: %s\n", res.err_msg)
		final_exit_code = 1
		return 1
	}
	final_exit_code = sup.exit_code
	return sup.exit_code
}

@(private)
launch_started_container_detached :: proc(
	env: Env_Paths,
	id: string,
	existing_log_path: string,
) -> (err_msg: string, ok: bool) {
	run_dir := resolve_ephemeral_run_dir(env, context.allocator)
	defer delete(run_dir)
	_ = ensure_private_dir(run_dir, context.allocator)
	real_run, _ := canonicalize_state_dir(run_dir, context.allocator)
	defer delete(real_run)
	allowed_run := [1]string{real_run}

	log_path := ""
	owns_log_path := false
	if len(existing_log_path) > 0 && len(real_run) > 0 && is_path_parent_within_canonical_roots(existing_log_path, allowed_run[:], context.allocator) {
		log_path = existing_log_path
		slash := strings.last_index_byte(log_path, '/')
		if slash > 0 {
			_ = ensure_private_dir(log_path[:slash], context.allocator)
		}
	} else {
		logs_dir := resolve_logs_dir(env, context.allocator)
		defer delete(logs_dir)
		if !ensure_private_dir(logs_dir, context.allocator) {
			return fmt.aprintf("failed to create logs directory '%s'", logs_dir), false
		}
		log_path = container_log_path(logs_dir, id, context.allocator)
		owns_log_path = true
	}
	defer if owns_log_path {
		delete(log_path)
	}

	log_start_offset: i64 = 0
	if fi, ferr := os.stat(log_path, context.allocator); ferr == nil {
		log_start_offset = fi.size
		os.file_info_delete(fi, context.allocator)
	}

	log_file, lerr := os.open(log_path, {.Write, .Create, .Append})
	if lerr != nil {
		return fmt.aprintf("failed to open container log '%s': %v", log_path, lerr), false
	}

	ready_name := fmt.aprintf(".ready-start-%s", id)
	ready_path := join_dir_file(run_dir, ready_name)
	delete(ready_name)
	defer delete(ready_path)
	_ = os.remove(ready_path)

	exe_path, exe_err := os.get_executable_path(context.allocator)
	owns_exe := exe_err == nil && len(exe_path) > 0
	if !owns_exe {
		exe_path = os.args[0]
	}
	defer if owns_exe {
		delete(exe_path)
	}

	child_cmd := [?]string{exe_path, "_start-detached", id, log_path, ready_path}
	proc_h, serr := os.process_start(os.Process_Desc{
		command = child_cmd[:],
		stdout  = log_file,
		stderr  = log_file,
		stdin   = nil,
	})
	_ = os.close(log_file)
	if serr != nil {
		return fmt.aprintf("failed to spawn container start process: %v", serr), false
	}

	start := time.tick_now()
	for {
		if os.is_file(ready_path) {
			_ = os.remove(ready_path)
			return "", true
		}
		wstatus: c.int = 0
		wpid := posix.waitpid(posix.pid_t(proc_h.pid), &wstatus, {.NOHANG})
		if wpid == posix.pid_t(proc_h.pid) {
			if os.is_file(ready_path) {
				_ = os.remove(ready_path)
				return "", true
			}
			if posix.WIFEXITED(wstatus) && int(posix.WEXITSTATUS(wstatus)) == 0 {
				// Short-lived container started and exited cleanly before ready_path check.
				return "", true
			}
			return format_detached_start_failure(id, log_path, log_start_offset, context.allocator), false
		}
		if time.duration_milliseconds(time.tick_since(start)) >= 10_000 {
			_ = os.remove(ready_path)
			return strings.clone("timed out waiting for container to start"), false
		}
		time.sleep(5 * time.Millisecond)
	}
}

@(private)
extract_startup_error_from_log :: proc(
	log_path: string,
	start_offset: i64 = 0,
	allocator := context.allocator,
) -> string {
	data, rerr := os.read_entire_file(log_path, context.allocator)
	if rerr != nil {
		return ""
	}
	defer delete(data)
	view := data
	if start_offset > 0 && start_offset <= i64(len(data)) {
		view = data[int(start_offset):]
	}
	text := string(view)
	lines: [2]string
	count := 0
	it := text
	for len(it) > 0 && count < len(lines) {
		nl := strings.last_index_byte(it, '\n')
		line: string
		if nl >= 0 {
			line = it[nl + 1:]
			it = it[:nl]
		} else {
			line = it
			it = ""
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 {
			continue
		}
		lines[count] = trimmed
		count += 1
	}
	if count == 0 {
		return ""
	}
	sb := strings.builder_make(allocator)
	for i := count - 1; i >= 0; i -= 1 {
		if i < count - 1 {
			strings.write_string(&sb, " | ")
		}
		seg := lines[i]
		if len(seg) > 256 {
			seg = seg[:256]
		}
		strings.write_string(&sb, seg)
	}
	return strings.to_string(sb)
}

@(private)
format_detached_start_failure :: proc(
	id: string,
	log_path: string,
	start_offset: i64 = 0,
	allocator := context.allocator,
) -> string {
	detail := extract_startup_error_from_log(log_path, start_offset, context.allocator)
	defer delete(detail)
	if len(detail) > 0 {
		return fmt.aprintf("container '%s' failed to start: %s (see '%s logs %s')", id, detail, cli_prog_name(), id, allocator = allocator)
	}
	return fmt.aprintf("container '%s' failed to start (see '%s logs %s')", id, cli_prog_name(), id, allocator = allocator)
}

cmd_start_detached :: proc(args: []string) -> int {
	// Expected: <id> <log_path> <ready_path>
	if len(args) != 3 {
		fmt.eprintln("error: invalid internal _start-detached invocation")
		return 2
	}
	id := args[0]
	log_path := args[1]
	ready_path := args[2]
	if !is_valid_container_id(id) {
		fmt.eprintln("error: invalid container ID in internal _start-detached invocation")
		return 2
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	run_dir := resolve_ephemeral_run_dir(env, context.allocator)
	defer delete(run_dir)
	real_run, rok := canonicalize_state_dir(run_dir, context.allocator)
	defer delete(real_run)
	if !rok {
		fmt.eprintln("error: runtime directory does not exist for internal _start-detached invocation")
		return 2
	}
	allowed := [1]string{real_run}
	if !is_path_parent_within_canonical_roots(log_path, allowed[:], context.allocator) ||
	   !is_path_parent_within_canonical_roots(ready_path, allowed[:], context.allocator) {
		fmt.eprintln("error: detached start log/ready path must reside inside $DOKAR_HOME/run")
		return 2
	}
	_ = posix.setsid()

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	fname := fmt.aprintf("%s.json", id)
	fpath := join_dir_file(cdir, fname)
	delete(fname)
	defer delete(fpath)

	rec, ok := load_container_record(fpath, context.allocator)
	if !ok {
		fmt.eprintf("error: No such container: %s\n", id)
		return 1
	}
	defer destroy_container_record(&rec, context.allocator)

	return run_saved_container(env, cdir, rec, false, false, log_path, ready_path)
}

cmd_start :: proc(args: []string) -> int {
	opts, ok := parse_start_args(args, context.allocator)
	defer destroy_start_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown start option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("start [-a|--attach] [-i|--interactive] <container...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("start [-a|--attach] [-i|--interactive] <container...>", "Start one or more stopped containers (detached by default; use -a/-i to attach stdio).")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	if opts.attach || opts.interactive {
		target := opts.targets[0]
		idx, status := resolve_container_target(recs, target)
		if status != .Found {
			if status == .Ambiguous {
				fmt.eprintf("error: multiple containers match prefix '%s'\n", target)
			} else {
				fmt.eprintf("error: No such container: %s\n", target)
			}
			return 1
		}
		rec := recs[idx]
		if rec.status != "exited" && is_pid_alive(rec.pid) {
			fmt.println(target)
			return 0
		}
		return run_saved_container(env, cdir, rec, true, opts.interactive, rec.log_path, "")
	}

	had_error := false
	for target in opts.targets {
		idx, status := resolve_container_target(recs, target)
		if status != .Found {
			if status == .Ambiguous {
				fmt.eprintf("error: multiple containers match prefix '%s'\n", target)
			} else {
				fmt.eprintf("error: No such container: %s\n", target)
			}
			had_error = true
			continue
		}
		rec := recs[idx]
		if rec.status != "exited" && is_pid_alive(rec.pid) {
			fmt.println(target)
			continue
		}
		emsg, sok := launch_started_container_detached(env, rec.id, rec.log_path)
		defer delete(emsg)
		if !sok {
			fmt.eprintf("error: %s\n", emsg)
			had_error = true
			continue
		}
		fmt.println(target)
	}
	return 1 if had_error else 0
}

cmd_restart :: proc(args: []string) -> int {
	opts, ok := parse_restart_args(args, context.allocator)
	defer destroy_restart_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown restart option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("restart [-t|--time <seconds>] <container...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("restart [-t|--time <seconds>] <container...>", "Restart one or more containers (stops cleanly if running, then starts preserving rootfs & config).")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	had_error := false
	for target in opts.targets {
		idx, status := resolve_container_target(recs, target)
		if status != .Found {
			if status == .Ambiguous {
				fmt.eprintf("error: multiple containers match prefix '%s'\n", target)
			} else {
				fmt.eprintf("error: No such container: %s\n", target)
			}
			had_error = true
			continue
		}
		rec := recs[idx]
		if rec.status != "exited" && is_pid_alive(rec.pid) {
			if rec.auto_rm {
				fmt.eprintf("error: cannot restart container '%s' started with --rm\n", target)
				had_error = true
				continue
			}
			stop_outs, stop_code := stop_containers_in_dir(cdir, []string{rec.id}, opts.timeout_seconds, context.allocator)
			if stop_code != 0 {
				for o in stop_outs {
					if !o.ok {
						fmt.eprintf("error: %s\n", o.err_msg)
					}
				}
				destroy_signal_outcomes(stop_outs, context.allocator)
				had_error = true
				continue
			}
			destroy_signal_outcomes(stop_outs, context.allocator)
		}

		emsg, sok := launch_started_container_detached(env, rec.id, rec.log_path)
		defer delete(emsg)
		if !sok {
			fmt.eprintf("error: %s\n", emsg)
			had_error = true
			continue
		}
		fmt.println(target)
	}
	return 1 if had_error else 0
}
