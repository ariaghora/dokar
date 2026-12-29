package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "net"
import "oci"
import "snapshot"
import "vmm"

SNAPSHOT_AMD64_UNSUPPORTED_MSG :: "VM memory snapshots require the native linux/arm64 Hypervisor.framework VMM (linux/amd64 runs via Apple Virtualization.framework with Rosetta 2 AOT caching)"

resolve_snapshots_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	return join_dir_file(data_dir, "snapshots", allocator)
}

SNAPSHOT_USAGE_TEMPLATE :: `Usage:
  {PROG} snapshot create [options] <container_or_image> <snapshot_name>
  {PROG} snapshot ls [-q|--quiet]
  {PROG} snapshot rm <name>...

Subcommands:
  create    Capture a live snapshot of a running container, or boot an image to a warm-ready snapshot
  ls        List saved VM snapshots (aliases: list)
  rm        Remove one or more saved VM snapshots (aliases: remove, delete)

Create options:
  --cpus <N>          Number of guest vCPUs for image snapshots, 1..16 (default: auto up to 8)
  --mem, -m <size>    Guest RAM in MiB or with m/g suffix for image snapshots (default: auto 2048..4096 MiB)
  --network <mode>    Network mode for image snapshots: bridge/user (default) or none
  --pull <policy>     Pull policy for OCI images: missing (default), always, or never
  --platform <plat>   Target platform (only linux/arm64 supports VM memory snapshots)
  --rootfs <path>     Explicit ext2/ext4 rootfs image path
  --kernel <path>     Override ARM64 Linux kernel Image path
  --initrd <path>     Override initramfs.cpio path
  --ro, --read-only   Attach image rootfs read-only
  -f, --force         Overwrite an existing snapshot with the same name
  --verbose-boot      Print guest kernel boot logs during image snapshot creation
  -h, --help          Show this help message`

format_snapshot_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(SNAPSHOT_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

print_snapshot_usage :: proc() {
	out := format_snapshot_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

Snapshot_Create_Options :: struct {
	target:              string,
	snapshot_name:       string,
	explicit_kernel:     string,
	has_explicit_kernel: bool,
	explicit_initrd:     string,
	has_explicit_initrd: bool,
	explicit_rootfs:     string,
	has_explicit_rootfs: bool,
	platform:            string,
	target_os:           string,
	target_arch:         string,
	platform_explicit:   bool,
	pull_policy:         Pull_Policy,
	mem_mib:             u64,
	cpus:                u32,
	enable_net:          bool,
	read_only:           bool,
	force:               bool,
	verbose_boot:        bool,
	show_help:           bool,
	err_msg:             string,
}

parse_snapshot_create_args :: proc(args: []string) -> (opts: Snapshot_Create_Options, ok: bool) {
	opts.mem_mib = resolve_default_run_mem_mib()
	opts.cpus = resolve_default_run_cpus()
	opts.enable_net = true

	pos: [2]string
	pos_count := 0

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !strings.has_prefix(arg, "-") {
			if pos_count >= 2 {
				opts.err_msg = "snapshot create accepts at most 2 positional arguments: <container_or_image> <snapshot_name>"
				return opts, false
			}
			pos[pos_count] = arg
			pos_count += 1
			continue
		}

		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-f", "--force":
			if has_eq {
				opts.err_msg = arg
				return opts, false
			}
			opts.force = true
		case "--ro", "--read-only":
			if has_eq {
				opts.err_msg = arg
				return opts, false
			}
			opts.read_only = true
		case "--verbose-boot":
			if has_eq {
				opts.err_msg = arg
				return opts, false
			}
			opts.verbose_boot = true
		case "--cpus":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--cpus requires a count (1..16)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			v, cok := parse_cpus(val)
			if !cok {
				opts.err_msg = "invalid --cpus count (expected 1..16)"
				return opts, false
			}
			opts.cpus = v
		case "--mem", "-m", "--memory":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--mem requires a size (MiB, e.g. 128 or 256m)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			v, mok := parse_mem_mib(val)
			if !mok || v < 32 {
				opts.err_msg = "invalid memory size (minimum 32 MiB)"
				return opts, false
			}
			opts.mem_mib = v
		case "--network", "--net":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--network requires bridge, user, default, or none"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			switch val {
			case "none":
				opts.enable_net = false
			case "bridge", "default", "user", "":
				opts.enable_net = true
			case:
				opts.err_msg = "snapshot create supports --network bridge/user or none"
				return opts, false
			}
		case "--pull":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--pull requires missing, always, or never"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			pp, pok := parse_pull_policy(val)
			if !pok {
				opts.err_msg = "invalid --pull policy (expected missing, always, or never)"
				return opts, false
			}
			opts.pull_policy = pp
		case "--platform":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--platform requires a platform (e.g. linux/arm64)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			os_str, arch_str, plat_ok := oci.normalize_platform(val)
			if !plat_ok {
				opts.err_msg = oci.UNSUPPORTED_PLATFORM_ERR_MSG
				return opts, false
			}
			opts.target_os = os_str
			opts.target_arch = arch_str
			opts.platform = oci.canonical_platform(os_str, arch_str)
			opts.platform_explicit = true
		case "--rootfs":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--rootfs requires a path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.explicit_rootfs = val
			opts.has_explicit_rootfs = true
		case "--kernel":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--kernel requires a path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.explicit_kernel = val
			opts.has_explicit_kernel = true
		case "--initrd":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--initrd requires a path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.explicit_initrd = val
			opts.has_explicit_initrd = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}

	if opts.has_explicit_rootfs && pos_count == 1 {
		opts.target = opts.explicit_rootfs
		opts.snapshot_name = pos[0]
	} else if pos_count == 2 {
		opts.target = pos[0]
		opts.snapshot_name = pos[1]
	} else {
		opts.err_msg = "snapshot create requires <container_or_image> <snapshot_name>"
		return opts, false
	}

	if !snapshot.is_valid_snapshot_key(opts.snapshot_name) {
		opts.err_msg = "invalid snapshot name (expected [a-zA-Z0-9][a-zA-Z0-9._-]*, max 128 chars)"
		return opts, false
	}
	return opts, true
}

Snapshot_LS_Options :: struct {
	quiet:     bool,
	show_help: bool,
	err_msg:   string,
}

parse_snapshot_ls_args :: proc(args: []string) -> (opts: Snapshot_LS_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-q", "--quiet":
			opts.quiet = true
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

Snapshot_RM_Options :: struct {
	names:     []string,
	show_help: bool,
	err_msg:   string,
}

parse_snapshot_rm_args :: proc(args: []string) -> (opts: Snapshot_RM_Options, ok: bool) {
	if len(args) == 0 {
		opts.err_msg = "snapshot rm requires at least one snapshot name"
		return opts, false
	}
	for arg in args {
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			opts.err_msg = arg
			return opts, false
		}
	}
	opts.names = args
	return opts, true
}

format_snapshots_table :: proc(
	entries: []snapshot.Snapshot_List_Entry,
	quiet: bool,
	now_unix: i64,
	allocator := context.allocator,
) -> string {
	b: strings.Builder
	strings.builder_init(&b, allocator)

	if quiet {
		for e in entries {
			fmt.sbprintf(&b, "%s\n", e.info.name)
		}
		return strings.to_string(b)
	}

	name_w := len("NAME")
	src_w := len("SOURCE")
	mem_w := len("MEMORY")
	cpu_w := len("CPUS")
	disk_w := len("DISK")

	Row :: struct {
		name:    string,
		source:  string,
		mem:     string,
		cpus:    string,
		disk:    string,
		created: string,
	}
	rows := make([]Row, len(entries), allocator)
	defer {
		for r in rows {
			delete(r.mem, allocator)
			delete(r.cpus, allocator)
			delete(r.disk, allocator)
			delete(r.created, allocator)
		}
		delete(rows, allocator)
	}

	for e, idx in entries {
		src := e.info.source
		if len(src) == 0 {
			src = e.info.image if len(e.info.image) > 0 else "-"
		}
		mem_s := fmt.aprintf("%d MiB", e.info.mem_mib, allocator = allocator)
		cpu_s := fmt.aprintf("%d", e.info.vcpus, allocator = allocator)
		disk_s := format_human_size(e.disk_bytes, allocator)
		created_s: string
		if e.info.created_unix > 0 {
			span := format_relative_span(now_unix - e.info.created_unix, allocator)
			created_s = fmt.aprintf("%s ago", span, allocator = allocator)
			delete(span, allocator)
		} else {
			created_s = strings.clone("-", allocator)
		}
		rows[idx] = Row{
			name    = e.info.name,
			source  = src,
			mem     = mem_s,
			cpus    = cpu_s,
			disk    = disk_s,
			created = created_s,
		}
		if len(rows[idx].name) > name_w do name_w = len(rows[idx].name)
		if len(rows[idx].source) > src_w do src_w = len(rows[idx].source)
		if len(rows[idx].mem) > mem_w do mem_w = len(rows[idx].mem)
		if len(rows[idx].cpus) > cpu_w do cpu_w = len(rows[idx].cpus)
		if len(rows[idx].disk) > disk_w do disk_w = len(rows[idx].disk)
	}

	write_padded := proc(b: ^strings.Builder, s: string, width: int) {
		strings.write_string(b, s)
		for k := len(s); k < width + 2; k += 1 {
			strings.write_byte(b, ' ')
		}
	}

	write_padded(&b, "NAME", name_w)
	write_padded(&b, "SOURCE", src_w)
	write_padded(&b, "MEMORY", mem_w)
	write_padded(&b, "CPUS", cpu_w)
	write_padded(&b, "DISK", disk_w)
	strings.write_string(&b, "CREATED\n")

	for r in rows {
		write_padded(&b, r.name, name_w)
		write_padded(&b, r.source, src_w)
		write_padded(&b, r.mem, mem_w)
		write_padded(&b, r.cpus, cpu_w)
		write_padded(&b, r.disk, disk_w)
		strings.write_string(&b, r.created)
		strings.write_byte(&b, '\n')
	}

	return strings.to_string(b)
}

cmd_snapshot :: proc(args: []string) -> int {
	if len(args) == 0 {
		print_snapshot_usage()
		return 0
	}
	sub := args[0]
	switch sub {
	case "create":
		return cmd_snapshot_create(args[1:])
	case "ls", "list":
		return cmd_snapshot_ls(args[1:])
	case "rm", "remove", "delete":
		return cmd_snapshot_rm(args[1:])
	case "-h", "--help", "help":
		print_snapshot_usage()
		return 0
	case:
		fmt.eprintf("error: unknown snapshot subcommand '%s'\n", sub)
		out := format_snapshot_usage(cli_prog_name(), false, context.allocator)
		defer delete(out)
		fmt.eprint(out)
		return 2
	}
}

@(private)
cmd_snapshot_ls :: proc(args: []string) -> int {
	opts, ok := parse_snapshot_ls_args(args)
	if !ok {
		fmt.eprintf("error: unknown snapshot ls option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("snapshot ls [-q|--quiet]")
		return 2
	}
	if opts.show_help {
		print_snapshot_usage()
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	snapshots_dir := resolve_snapshots_dir(env, context.allocator)
	defer delete(snapshots_dir)

	entries := snapshot.list_snapshots(snapshots_dir, context.allocator)
	defer snapshot.destroy_snapshot_list(entries, context.allocator)

	now_unix := time.to_unix_seconds(time.now())
	out := format_snapshots_table(entries, opts.quiet, now_unix, context.allocator)
	defer delete(out)
	fmt.print(out)
	return 0
}

@(private)
cmd_snapshot_rm :: proc(args: []string) -> int {
	opts, ok := parse_snapshot_rm_args(args)
	if !ok {
		fmt.eprintf("error: %s\n", opts.err_msg)
		print_subcommand_usage_err("snapshot rm <name>...")
		return 2
	}
	if opts.show_help {
		print_snapshot_usage()
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	snapshots_dir := resolve_snapshots_dir(env, context.allocator)
	defer delete(snapshots_dir)

	rc := 0
	for name in opts.names {
		if !snapshot.is_valid_snapshot_key(name) {
			fmt.eprintf("error: invalid snapshot name '%s'\n", name)
			rc = 1
			continue
		}
		if !snapshot.delete_snapshot(snapshots_dir, name) {
			fmt.eprintf("error: snapshot '%s' not found\n", name)
			rc = 1
			continue
		}
		fmt.println(name)
	}
	return rc
}

@(private)
cmd_snapshot_create :: proc(args: []string) -> int {
	opts, ok := parse_snapshot_create_args(args)
	if !ok {
		fmt.eprintf("error: %s\n", opts.err_msg)
		print_subcommand_usage_err("snapshot create [options] <container_or_image> <snapshot_name>")
		return 2
	}
	if opts.show_help {
		print_snapshot_usage()
		return 0
	}

	if opts.platform_explicit && opts.target_arch == "amd64" {
		fmt.eprintf("error: cannot snapshot linux/amd64 target '%s': %s\n", opts.target, SNAPSHOT_AMD64_UNSUPPORTED_MSG)
		return 1
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	snapshots_dir := resolve_snapshots_dir(env, context.allocator)
	defer delete(snapshots_dir)

	if !opts.force && snapshot.snapshot_exists(snapshots_dir, opts.snapshot_name) {
		fmt.eprintf("error: snapshot '%s' already exists (pass --force to overwrite or remove it with '%s snapshot rm %s')\n",
			opts.snapshot_name, cli_prog_name(), opts.snapshot_name)
		return 1
	}

	// 1. Check whether target matches a live running container.
	if !opts.has_explicit_rootfs && !is_rootfs_image_path(opts.target) {
		containers_dir := resolve_containers_dir(env, context.allocator)
		defer delete(containers_dir)

		live := list_live_containers(containers_dir, context.allocator)
		defer destroy_container_records(live, context.allocator)

		idx, st := resolve_container_target(live, opts.target)
		if st == .Ambiguous {
			fmt.eprintf("error: multiple running containers match '%s'\n", opts.target)
			return 1
		}
		if st == .Found {
			rec := live[idx]
			if container_uses_rosetta(rec) {
				fmt.eprintf("error: cannot snapshot linux/amd64 container '%s': %s\n", rec.name, SNAPSHOT_AMD64_UNSUPPORTED_MSG)
				return 1
			}
			if len(rec.mounts) > 0 {
				fmt.eprintf("error: cannot snapshot container '%s' with active virtio-fs bind/volume mounts\n", rec.name)
				return 1
			}
			t0 := time.tick_now()
			ipc_req := vmm.Snapshot_IPC_Request{
				snapshots_dir = snapshots_dir,
				snapshot_name = opts.snapshot_name,
				source        = rec.name,
				image         = rec.image,
			}
			ipc_res, ipc_ok := vmm.snapshot_ipc_send_create(rec.exec_sock_path, ipc_req, context.allocator)
			defer vmm.destroy_snapshot_ipc_result(&ipc_res, context.allocator)
			if !ipc_ok {
				emsg := ipc_res.err_msg if len(ipc_res.err_msg) > 0 else "live snapshot capture failed"
				fmt.eprintf("error: %s\n", emsg)
				return 1
			}
			elapsed := time.tick_since(t0)
			disk_s := format_human_size(ipc_res.disk_bytes, context.allocator)
			defer delete(disk_s)
			fmt.printf("Snapshot '%s' captured from container '%s' (%d pages, %s on disk, %.1f ms)\n",
				opts.snapshot_name, rec.name, ipc_res.nonzero_pages, disk_s, duration_ms(elapsed))
			return 0
		}
	}

	// 2. Boot image / rootfs to an idle warm-ready snapshot state.
	resolved_kernel := resolve_asset_path_with(
		opts.explicit_kernel,
		opts.has_explicit_kernel,
		DEFAULT_KERNEL_NAME,
		env,
		os.is_file,
		LOCAL_CACHE_DIR,
		context.allocator,
	)
	defer delete(resolved_kernel)

	resolved_initrd := resolve_asset_path_with(
		opts.explicit_initrd,
		opts.has_explicit_initrd,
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

	oci_target: OCI_Run_Target
	has_oci_target := false
	defer if has_oci_target {
		destroy_oci_run_target(&oci_target, context.allocator)
	}

	resolved_rootfs := ""
	owns_resolved_rootfs := false
	defer if owns_resolved_rootfs {
		delete(resolved_rootfs)
	}

	cfg_workdir := ""
	cfg_hostname := ""
	cfg_user_spec := ""
	cfg_envs: []string = nil
	cfg_default_cmd: []string = nil

	if opts.has_explicit_rootfs || is_rootfs_image_path(opts.target) {
		rpath := opts.explicit_rootfs if opts.has_explicit_rootfs else opts.target
		resolved_rootfs = strings.clone(rpath, context.allocator)
		owns_resolved_rootfs = true
	} else {
		run_opts := Run_CLI_Options{
			image_ref     = opts.target,
			has_image_ref = true,
			pull_policy   = opts.pull_policy,
		}
		eff_progress := resolve_progress_mode(.Auto, false)
		rep := progress_reporter_init_stderr(false, eff_progress)
		pull_opts := progress_pull_options(&rep)
		if opts.platform_explicit {
			pull_opts.target_os = opts.target_os
			pull_opts.target_arch = opts.target_arch
			pull_opts.platform_explicit = true
		}
		t, tok := resolve_oci_run_target(run_opts, env, pull_opts)
		progress_reporter_finish(&rep)
		oci_target = t
		has_oci_target = true
		if !tok {
			fmt.eprintf("error: %s\n", oci_target.err_msg)
			if len(oci_target.err_hint) > 0 {
				fmt.eprintf("  hint: %s\n", oci_target.err_hint)
			}
			return oci_target.exit_code if oci_target.exit_code != 0 else 1
		}
		if oci_target.resolved_arch == "amd64" {
			fmt.eprintf("error: cannot snapshot linux/amd64 image '%s': %s\n", opts.target, SNAPSHOT_AMD64_UNSUPPORTED_MSG)
			return 1
		}
		resolved_rootfs = oci_target.rootfs_path
		if !oci_target.used_local_fast {
			cfg_workdir = oci_target.resolved_exec.workdir
			cfg_hostname = oci_target.resolved_exec.hostname
			cfg_user_spec = oci_target.user_spec
			cfg_envs = oci_target.resolved_exec.env
			cfg_default_cmd = oci_target.resolved_exec.argv
		}
	}

	if len(resolved_rootfs) == 0 || !os.is_file(resolved_rootfs) {
		fmt.eprintf("error: rootfs image not found at '%s'\n", resolved_rootfs)
		return 1
	}

	// Prepare an isolated ephemeral CoW copy so base image remains completely immutable.
	effective_rootfs := resolved_rootfs
	use_overlay := false
	ephem: vmm.Ephemeral_Rootfs
	defer vmm.ephemeral_cleanup(&ephem)

	if !opts.read_only {
		force_overlay_val, has_force_overlay := os.lookup_env("DOKAR_NO_CLONEFILE", context.allocator)
		force_overlay := has_force_overlay && force_overlay_val == "1"
		if has_force_overlay {
			delete(force_overlay_val)
		}
		run_dir := resolve_ephemeral_run_dir(env, context.allocator)
		defer delete(run_dir)

		e, eok := vmm.ephemeral_prepare(resolved_rootfs, run_dir, force_overlay, context.allocator)
		if !eok {
			fmt.eprintf("error: failed to prepare ephemeral rootfs from '%s'\n", resolved_rootfs)
			return 1
		}
		ephem = e
		effective_rootfs = ephem.path
		use_overlay = ephem.use_overlay
	}

	snap_info := snapshot.Snapshot_Info{
		name         = opts.snapshot_name,
		source       = opts.target,
		source_kind  = "image",
		image        = opts.target,
		created_unix = time.to_unix_seconds(time.now()),
		mem_mib      = opts.mem_mib,
		vcpus        = opts.cpus,
		has_net      = opts.enable_net,
		read_only    = opts.read_only,
		use_overlay  = use_overlay,
		image_idle   = true,
		default_cmd  = cfg_default_cmd,
		default_env  = cfg_envs,
		workdir      = cfg_workdir,
		hostname     = cfg_hostname,
		user         = cfg_user_spec,
	}

	vmm_cfg := vmm.Boot_Config{
		kernel_path        = resolved_kernel,
		initrd_path        = resolved_initrd,
		rootfs_path        = effective_rootfs,
		cmdline            = RUN_CMDLINE_VERBOSE if opts.verbose_boot else RUN_CMDLINE_QUIET,
		mem_mib            = opts.mem_mib,
		vcpu_count         = opts.cpus,
		run_mode           = true,
		read_only          = opts.read_only,
		use_overlay        = use_overlay,
		enable_net         = opts.enable_net,
		net_config         = net.Stack_Config{},
		no_tty             = true,
		disable_stdin      = true,
		verbose_boot       = opts.verbose_boot,
		enable_uart2       = true,
		workdir            = cfg_workdir,
		hostname           = cfg_hostname,
		snapshot_on_ready  = true,
		snapshot_idle_mode = true,
		snapshot_dir       = snapshots_dir,
		snapshot_name      = opts.snapshot_name,
		snapshot_info      = snap_info,
	}

	res := vmm.boot(vmm_cfg)
	if res.stop_reason != .Snapshot_Captured {
		emsg := res.err_msg if len(res.err_msg) > 0 else fmt.tprintf("unexpected stop reason: %v", res.stop_reason)
		fmt.eprintf("error: failed to capture snapshot '%s': %s\n", opts.snapshot_name, emsg)
		return 1
	}

	disk_s := format_human_size(res.snapshot_disk_bytes, context.allocator)
	defer delete(disk_s)
	fmt.printf("Snapshot '%s' created from '%s' (%d MiB RAM, %d vCPU, %d non-zero pages, %s on disk, %.1f ms)\n",
		opts.snapshot_name, opts.target, opts.mem_mib, opts.cpus,
		res.snapshot_nonzero_pages, disk_s, duration_ms(res.timings.total_wall))
	return 0
}

// =============================================================================
// `dokar run --from-snapshot <name> [options] [cmd...]`
// =============================================================================

@(private)
merge_snapshot_envs :: proc(
	base_envs: []string,
	override_envs: []string,
	allocator := context.allocator,
) -> [dynamic]string {
	merged := make([dynamic]string, 0, len(base_envs) + len(override_envs), allocator)
	for kv in base_envs {
		upsert_env_entry(&merged, kv, allocator)
	}
	for kv in override_envs {
		upsert_env_entry(&merged, kv, allocator)
	}
	return merged
}

@(private)
run_from_snapshot_internal :: proc(
	opts: Run_CLI_Options,
	orig_args: []string,
	env: Env_Paths,
	detached_ctx: Detached_Run_Ctx,
) -> int {
	snapshots_dir := resolve_snapshots_dir(env, context.allocator)
	defer delete(snapshots_dir)

	if !snapshot.snapshot_exists(snapshots_dir, opts.from_snapshot) {
		fmt.eprintf("error: snapshot '%s' not found (run '%s snapshot ls' to see available snapshots)\n", opts.from_snapshot, cli_prog_name())
		return 1
	}

	// Peek meta header + info.json to validate rootfs/net/vcpu/memory before spawning or restoring.
	peek_meta := new(snapshot.Snapshot_Meta)
	defer {
		snapshot.snapshot_meta_destroy(peek_meta)
		free(peek_meta)
	}
	if merr := snapshot.load_snapshot_meta(snapshots_dir, opts.from_snapshot, peek_meta); merr != .None {
		fmt.eprintf("error: failed to read snapshot '%s' metadata: %v\n", opts.from_snapshot, merr)
		return 1
	}

	info: snapshot.Snapshot_Info
	_ = snapshot.load_snapshot_info(snapshots_dir, opts.from_snapshot, &info, context.allocator)
	defer snapshot.destroy_snapshot_info(&info, context.allocator)

	dm := &peek_meta.device_meta
	snap_has_blk := (dm.flags & snapshot.SNAP_FLAG_HAS_BLK) != 0
	snap_has_net := (dm.flags & snapshot.SNAP_FLAG_HAS_NET) != 0
	snap_blk_ro := (dm.flags & snapshot.SNAP_FLAG_BLK_RO) != 0 || (dm.flags & snapshot.SNAP_FLAG_BLK_OVERLAY) != 0
	snap_image_idle := (dm.flags & snapshot.SNAP_FLAG_IMAGE_IDLE) != 0 || info.image_idle
	snap_mem_mib := peek_meta.header.ram_size / (1024 * 1024)
	snap_vcpus := peek_meta.header.vcpu_count

	containers_dir := resolve_containers_dir(env, context.allocator)
	defer delete(containers_dir)

	networks_dir := resolve_networks_dir(env, context.allocator)
	defer delete(networks_dir)

	auto_rm_effective := detached_ctx.auto_rm if detached_ctx.active else opts.auto_rm

	if opts.detach && !detached_ctx.active {
		pre_id, pre_name, id_err, id_msg := allocate_container_identity(containers_dir, opts.name, context.allocator)
		defer delete(pre_id)
		defer delete(pre_name)
		defer delete(id_msg)
		if id_err != .None {
			fmt.eprintf("error: %s\n", id_msg)
			return 125 if (id_err == .Invalid_Name || id_err == .Duplicate_Name) else 1
		}
		return launch_detached_container(orig_args, env, pre_id, pre_name, opts.auto_rm)
	}

	pre_id := detached_ctx.id
	pre_name := detached_ctx.name
	owns_pre_ident := false
	defer if owns_pre_ident {
		delete(pre_id)
		delete(pre_name)
	}
	if len(pre_id) == 0 {
		aid, aname, aerr, amsg := allocate_container_identity(containers_dir, opts.name, context.allocator)
		defer delete(amsg)
		if aerr != .None {
			fmt.eprintf("error: %s\n", amsg)
			return 125 if (aerr == .Invalid_Name || aerr == .Duplicate_Name) else 1
		}
		pre_id = aid
		pre_name = aname
		owns_pre_ident = true
	}

	// Prepare fresh isolated CoW rootfs from snapshot's immutable rootfs.img!
	effective_rootfs := ""
	rootfs_owned := false
	ephem: vmm.Ephemeral_Rootfs
	defer vmm.ephemeral_cleanup(&ephem)

	snap_rootfs := snapshot.snapshot_rootfs_path(snapshots_dir, opts.from_snapshot, context.allocator)
	defer delete(snap_rootfs)

	if snap_has_blk {
		if !os.is_file(snap_rootfs) {
			fmt.eprintf("error: snapshot '%s' is missing rootfs.img\n", opts.from_snapshot)
			return 1
		}
		if opts.read_only || snap_blk_ro {
			effective_rootfs = snap_rootfs
		} else {
			force_overlay_val, has_force_overlay := os.lookup_env("DOKAR_NO_CLONEFILE", context.allocator)
			force_overlay := has_force_overlay && force_overlay_val == "1"
			if has_force_overlay {
				delete(force_overlay_val)
			}
			if auto_rm_effective {
				run_dir := resolve_ephemeral_run_dir(env, context.allocator)
				defer delete(run_dir)
				e, eok := vmm.ephemeral_prepare(snap_rootfs, run_dir, force_overlay, context.allocator)
				if !eok {
					fmt.eprintf("error: failed to prepare isolated CoW rootfs from snapshot '%s'\n", opts.from_snapshot)
					return 1
				}
				ephem = e
			} else {
				storage_root := resolve_container_storage_root(env, context.allocator)
				defer delete(storage_root)
				dst_rootfs := container_rootfs_path(storage_root, pre_id, context.allocator)
				defer delete(dst_rootfs)
				e, eok := vmm.clone_rootfs_to_path(snap_rootfs, dst_rootfs, force_overlay, context.allocator)
				if !eok {
					fmt.eprintf("error: failed to prepare container CoW rootfs at '%s'\n", dst_rootfs)
					return 1
				}
				ephem = e
				rootfs_owned = ephem.is_clone
			}
			effective_rootfs = ephem.path
		}
	}

	// Prepare network stack config (preserving snapshot MAC for guest ARP consistency).
	net_target := "none"
	if snap_has_net && opts.enable_net {
		net_target = opts.network if len(opts.network) > 0 else "bridge"
	}
	ep, ep_err, ep_ok := prepare_container_network_endpoint(
		networks_dir,
		net_target,
		pre_id,
		"",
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

	// Determine whether to run a command over UART2 or resume the live container process.
	run_exec_cmd := snap_image_idle || len(opts.command) > 0
	fallback_sh := [1]string{"/bin/sh"}
	exec_cmd: []string = nil
	if run_exec_cmd {
		if len(opts.command) > 0 {
			exec_cmd = opts.command
		} else if len(info.default_cmd) > 0 {
			exec_cmd = info.default_cmd
		} else {
			exec_cmd = fallback_sh[:]
		}
	}

	merged_envs := merge_snapshot_envs(info.default_env, opts.envs[:], context.allocator)
	defer {
		for e in merged_envs do delete(e)
		delete(merged_envs)
	}

	eff_workdir := opts.workdir if len(opts.workdir) > 0 else info.workdir
	eff_user_spec := opts.user_spec if len(opts.user_spec) > 0 else info.user

	display_image := fmt.aprintf("snapshot:%s", opts.from_snapshot)
	defer delete(display_image)
	cmd_display := format_command_for_state(false, "", exec_cmd, context.allocator)
	defer delete(cmd_display)

	port_strs := format_port_forwards_for_state(opts.port_forwards[:], context.allocator)
	defer {
		for ps in port_strs do delete(ps)
		delete(port_strs)
	}

	net_mode := "none"
	if snap_has_net && opts.enable_net {
		net_mode = ep.network_name if ep.is_named else (opts.network if len(opts.network) > 0 else "user")
	}

	exec_dir := resolve_exec_dir(env, context.allocator)
	defer delete(exec_dir)
	exec_sock_path := container_exec_sock_path(exec_dir, pre_id, context.allocator)
	defer delete(exec_sock_path)

	fg_log_path := ""
	defer delete(fg_log_path)
	state_log_path := detached_ctx.log_path
	vmm_console_log_path := ""
	vmm_console_ts_log_path := ""
	defer delete(vmm_console_ts_log_path)
	if !detached_ctx.active {
		storage_root := resolve_container_storage_root(env, context.allocator)
		fg_log_path = container_console_log_path(storage_root, pre_id, context.allocator)
		delete(storage_root)
		if slash := strings.last_index_byte(fg_log_path, '/'); slash > 0 {
			_ = os.make_directory_all(fg_log_path[:slash])
		}
		if lf, lerr := os.open(fg_log_path, {.Write, .Create, .Trunc}); lerr == nil {
			_ = os.close(lf)
			state_log_path = fg_log_path
			vmm_console_log_path = fg_log_path
		} else {
			state_log_path = ""
		}
	} else if len(state_log_path) > 0 {
		vmm_console_ts_log_path = container_log_ts_path(state_log_path, context.allocator)
	}

	eff_healthcheck := resolve_effective_healthcheck(false, {}, opts.healthcheck, context.allocator)
	defer destroy_healthcheck_config(&eff_healthcheck, context.allocator)

	dns_strs := make([]string, len(opts.dns_servers), context.allocator)
	for ip, idx in opts.dns_servers {
		dns_strs[idx] = format_ipv4(ip, context.allocator)
	}
	defer {
		for ds in dns_strs do delete(ds)
		delete(dns_strs)
	}

	final_exit_code := 1
	container_handle, reg_err, reg_msg := register_container_state(
		containers_dir,
		opts.name,
		i32(posix.getpid()),
		display_image,
		cmd_display,
		snap_mem_mib,
		port_strs,
		net_mode,
		opts.read_only || snap_blk_ro,
		!opts.read_only,
		true,
		context.allocator,
		nil,
		snap_vcpus,
		detached_ctx.active,
		auto_rm_effective,
		state_log_path,
		pre_id,
		pre_name,
		exec_sock_path,
		Container_Replay_Config{
			rootfs_path  = effective_rootfs,
			rootfs_owned = rootfs_owned,
			dns_servers  = dns_strs,
			healthcheck  = eff_healthcheck,
		},
	)
	defer delete(reg_msg)
	if reg_err != .None {
		fmt.eprintf("error: %s\n", reg_msg)
		return 125 if (reg_err == .Invalid_Name || reg_err == .Duplicate_Name) else 1
	}
	defer finish_container_state(&container_handle, final_exit_code, context.allocator)

	ports_ctx := Run_Ports_Bound_Ctx{
		containers_dir = containers_dir,
		container_id   = container_handle.id,
		ready_path     = detached_ctx.ready_path,
		detached       = detached_ctx.active,
	}

	vmm_net_cfg := build_vmm_net_config(ep, container_handle.id, container_handle.name, opts.network_aliases[:], i32(posix.getpid()), opts.dns_servers[:])
	vmm_net_cfg.block_host_loopback = opts.no_host_gateway
	if snap_has_net && dm.net_mac != {} {
		vmm_net_cfg.guest_mac = dm.net_mac
	}

	stats_dir := resolve_stats_dir(env, context.allocator)
	defer delete(stats_dir)
	stats_path := container_stats_path(stats_dir, container_handle.id, context.allocator)
	defer delete(stats_path)

	rcfg := vmm.Restore_Config{
		snapshots_dir       = snapshots_dir,
		snapshot_name       = opts.from_snapshot,
		rootfs_path         = effective_rootfs,
		read_only           = opts.read_only || snap_blk_ro,
		port_forwards       = opts.port_forwards[:],
		net_config          = vmm_net_cfg,
		extra_hosts         = opts.extra_hosts[:],
		console_log_path    = vmm_console_log_path,
		console_ts_log_path = vmm_console_ts_log_path,
		no_tty              = opts.no_tty || detached_ctx.active,
		verbose_boot        = opts.verbose_boot,
		disable_stdin       = detached_ctx.active,
		exec_sock_path      = exec_sock_path,
		stats_path          = stats_path,
		on_ports_bound      = on_run_ports_bound,
		on_ports_bound_data = &ports_ctx,
		run_exec_cmd        = run_exec_cmd,
		sync_on_exit        = !auto_rm_effective && !opts.read_only && !snap_blk_ro,
		command             = exec_cmd,
		envs                = merged_envs[:],
		workdir             = eff_workdir,
		user_spec           = eff_user_spec,
		uid                 = opts.uid,
		has_uid             = opts.has_uid,
		gid                 = opts.gid,
		has_gid             = opts.has_gid,
	}

	hc_runner: Healthcheck_Runner
	hc_active := healthcheck_is_active(eff_healthcheck)
	if hc_active {
		_ = healthcheck_runner_start(&hc_runner, Healthcheck_Runner_Config{
			healthcheck    = eff_healthcheck,
			containers_dir = containers_dir,
			container_id   = container_handle.id,
			exec_sock_path = exec_sock_path,
			workdir        = eff_workdir,
			user_spec      = eff_user_spec,
			uid            = opts.uid,
			has_uid        = opts.has_uid,
			gid            = opts.gid,
			has_gid        = opts.has_gid,
			envs           = merged_envs[:],
		})
	}

	res := vmm.restore_from_snapshot(rcfg)

	if hc_active {
		healthcheck_runner_stop(&hc_runner)
	}

	if opts.verbose_boot {
		fmt.eprintf(
			"dokar restore stats: snapshot=%s load_mmap=%.3fms hv_gic=%.3fms vcpu_dev=%.3fms restore_ready=%.3fms vcpu_to_exit=%.3fms wall=%.3fms stop=%v exit=%d\n",
			opts.from_snapshot,
			duration_ms(res.timings.restore_load_mmap),
			duration_ms(res.timings.restore_hv_gic),
			duration_ms(res.timings.restore_vcpu_dev),
			duration_ms(res.timings.vm_setup),
			duration_ms(res.timings.vcpu_to_exit),
			duration_ms(res.timings.total_wall),
			res.stop_reason,
			res.exit_code,
		)
	}

	if res.stop_reason == .Error {
		fmt.eprintf("dokar error: %s\n", res.err_msg)
		final_exit_code = 1
		return 1
	}

	final_exit_code = res.exit_code if res.has_exit_code else 0
	return final_exit_code
}
