package dokar

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"

import "build"
import "oci"
import "vmm"

DEFAULT_BUILD_MEM_MIB :: u64(2048)
DEFAULT_BUILD_CPUS    :: u32(1)

// =============================================================================
// `dokar tag` / `dokar image tag` CLI
// =============================================================================

Tag_CLI_Options :: struct {
	source_ref: string,
	target_ref: string,
	show_help:  bool,
	err_msg:    string,
}

parse_tag_args :: proc(args: []string) -> (opts: Tag_CLI_Options, ok: bool) {
	pos_count := 0
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			opts.err_msg = arg
			return opts, false
		}
		if pos_count == 0 {
			opts.source_ref = arg
			pos_count = 1
		} else if pos_count == 1 {
			opts.target_ref = arg
			pos_count = 2
		} else {
			opts.err_msg = "tag requires exactly 2 arguments: <source_image> <target_image>"
			return opts, false
		}
	}
	if pos_count != 2 {
		opts.err_msg = "tag requires exactly 2 arguments: <source_image> <target_image>"
		return opts, false
	}
	return opts, true
}

cmd_tag :: proc(args: []string) -> int {
	opts, ok := parse_tag_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown tag option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		fmt.eprintln("Usage: dokar tag <source_image> <target_image>")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar tag <source_image> <target_image>")
		fmt.println("Create a tag TARGET_IMAGE that refers to SOURCE_IMAGE in the local OCI store.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	store_dir := resolve_oci_store_dir(env, context.allocator)
	defer delete(store_dir)

	store, serr := oci.store_open(store_dir, context.allocator)
	if serr != .None {
		fmt.eprintf("error: failed to open OCI store '%s': %s\n", store_dir, oci.oci_error_string(serr))
		return 1
	}
	defer oci.store_close(&store)

	terr := oci.tag_image(&store, opts.source_ref, opts.target_ref)
	if terr != .None {
		if terr == .Image_Not_Cached {
			fmt.eprintf("error: No such image: %s\n", opts.source_ref)
		} else if terr == .Invalid_Reference {
			fmt.eprintf("error: invalid image reference ('%s' -> '%s')\n", opts.source_ref, opts.target_ref)
			return 2
		} else {
			fmt.eprintf("error: failed to tag '%s' as '%s': %s\n", opts.source_ref, opts.target_ref, oci.oci_error_string(terr))
		}
		return 1
	}
	return 0
}

// =============================================================================
// `dokar build` CLI Parsing
// =============================================================================

Build_CLI_Options :: struct {
	context_path:      string,
	dockerfile_path:   string, // empty -> <context>/Dockerfile; "-" -> stdin
	tags:              [dynamic]string,
	build_args:        [dynamic]oci.Config_KV,
	target:            string,
	platform:          string,
	no_cache:          bool,
	pull_always:       bool,
	quiet:             bool,
	progress_mode:     Progress_Mode,
	has_progress_mode: bool,
	kernel_path:       string,
	has_kernel:        bool,
	initrd_path:       string,
	has_initrd:        bool,
	cpus:              u32,
	mem_mib:           u64,
	verbose_boot:      bool,
	show_help:         bool,
	err_msg:           string,
	allocator:         mem.Allocator,
}

destroy_build_cli_options :: proc(opts: ^Build_CLI_Options) {
	if opts == nil {
		return
	}
	alloc := opts.allocator
	if alloc.procedure == nil {
		alloc = context.allocator
	}
	delete(opts.tags)
	for kv in opts.build_args {
		delete(kv.key, alloc)
		delete(kv.value, alloc)
	}
	delete(opts.build_args)
	opts.tags = nil
	opts.build_args = nil
}

print_build_usage :: proc() {
	fmt.println(`Usage: dokar build [options] <context_path>

Build a local OCI container image from a Dockerfile using ephemeral Apple Silicon microVMs.

Options:
  -t, --tag <name[:tag]>    Name and optionally a tag for the built image (repeatable)
  -f, --file <Dockerfile>   Path to the Dockerfile, or '-' to read from stdin
                            (default: <context_path>/Dockerfile)
  --build-arg <KEY[=VAL]>   Set build-time variables (repeatable; KEY inherits host env)
  --target <stage>          Set the target build stage to build
  --no-cache                Do not use cache when building the image
  --pull                    Always attempt to pull a newer version of the base image
  --platform <os/arch>      Target platform (only linux/arm64 is supported)
  -q, --quiet               Suppress build output and print image digest on success
  --progress <mode>         Progress output format: auto, plain, or quiet (default: auto)
  --cpus <N>                Guest vCPUs for RUN steps, 1..16 (default: 1)
  --mem, --memory, -m <sz>  Guest RAM for RUN steps in MiB or m/g suffix (default: 2048)
  --kernel <path>           Override ARM64 Linux kernel Image path
  --initrd <path>           Override initramfs.cpio path
  --verbose-boot            Print guest kernel boot logs to stderr during RUN steps
  -h, --help                Show this help message`)
}

parse_build_args_with_env :: proc(
	args: []string,
	lookup_env: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (opts: Build_CLI_Options, ok: bool) {
	opts.platform = "linux/arm64"
	opts.cpus = DEFAULT_BUILD_CPUS
	opts.mem_mib = DEFAULT_BUILD_MEM_MIB
	opts.allocator = allocator
	opts.tags = make([dynamic]string, 0, 2, allocator)
	opts.build_args = make([dynamic]oci.Config_KV, 0, 4, allocator)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_build_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if arg == "--" {
			if i + 1 < len(args) {
				if len(opts.context_path) > 0 || i + 2 < len(args) {
					destroy_build_cli_options(&opts)
					opts.err_msg = "build requires exactly 1 context path argument"
					return opts, false
				}
				opts.context_path = args[i + 1]
			}
			break
		}
		if strings.has_prefix(arg, "-") && len(arg) > 1 {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-t", "--tag":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "-t/--tag requires an image name[:tag]"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if len(val) == 0 {
					destroy_build_cli_options(&opts)
					opts.err_msg = "-t/--tag cannot be empty"
					return opts, false
				}
				parsed_ref, rerr := oci.parse_image_ref(val, context.temp_allocator)
				if rerr != .None {
					destroy_build_cli_options(&opts)
					opts.err_msg = "invalid image reference in -t/--tag"
					return opts, false
				}
				oci.destroy_image_ref(&parsed_ref, context.temp_allocator)
				append(&opts.tags, val)

			case "-f", "--file":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "-f/--file requires a Dockerfile path or '-'"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if len(val) == 0 {
					destroy_build_cli_options(&opts)
					opts.err_msg = "-f/--file requires a non-empty path"
					return opts, false
				}
				opts.dockerfile_path = val

			case "--build-arg":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--build-arg requires KEY[=VALUE]"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if len(val) == 0 {
					destroy_build_cli_options(&opts)
					opts.err_msg = "--build-arg cannot be empty"
					return opts, false
				}
				if eq := strings.index_byte(val, '='); eq >= 0 {
					k := val[:eq]
					v := val[eq + 1:]
					if len(k) == 0 {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--build-arg key cannot be empty"
						return opts, false
					}
					append(&opts.build_args, oci.Config_KV{
						key   = strings.clone(k, allocator),
						value = strings.clone(v, allocator),
					})
				} else {
					if lookup_env != nil {
						if env_val, found := lookup_env(val, allocator); found {
							append(&opts.build_args, oci.Config_KV{
								key   = strings.clone(val, allocator),
								value = env_val,
							})
						}
					}
				}

			case "--target":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--target requires a stage name"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if len(val) == 0 {
					destroy_build_cli_options(&opts)
					opts.err_msg = "--target stage name cannot be empty"
					return opts, false
				}
				opts.target = val

			case "--no-cache":
				if has_eq {
					if inline_val == "true" || inline_val == "1" {
						opts.no_cache = true
					} else if inline_val == "false" || inline_val == "0" {
						opts.no_cache = false
					} else {
						destroy_build_cli_options(&opts)
						opts.err_msg = "invalid boolean value for --no-cache"
						return opts, false
					}
				} else {
					opts.no_cache = true
				}

			case "--pull":
				if has_eq {
					if inline_val == "true" || inline_val == "1" {
						opts.pull_always = true
					} else if inline_val == "false" || inline_val == "0" {
						opts.pull_always = false
					} else {
						destroy_build_cli_options(&opts)
						opts.err_msg = "invalid boolean value for --pull"
						return opts, false
					}
				} else {
					opts.pull_always = true
				}

			case "--platform":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--platform requires a platform (e.g. linux/arm64)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if !is_supported_platform(val) {
					destroy_build_cli_options(&opts)
					opts.err_msg = "unsupported platform (dokar only supports linux/arm64)"
					return opts, false
				}
				opts.platform = val

			case "-q", "--quiet":
				if has_eq {
					destroy_build_cli_options(&opts)
					opts.err_msg = arg
					return opts, false
				}
				opts.quiet = true

			case "--progress":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--progress requires a mode (auto, plain, or quiet)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				pm, pm_ok := parse_progress_mode(val)
				if !pm_ok {
					destroy_build_cli_options(&opts)
					opts.err_msg = "invalid --progress mode (expected auto, plain, or quiet)"
					return opts, false
				}
				opts.progress_mode = pm
				opts.has_progress_mode = true

			case "--cpus":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--cpus requires a count (1..16)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				c, cok := parse_cpus(val)
				if !cok {
					destroy_build_cli_options(&opts)
					opts.err_msg = "invalid --cpus value (expected 1..16)"
					return opts, false
				}
				opts.cpus = c

			case "--mem", "--memory", "-m":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--mem requires a size (e.g. 256, 512m, 1g)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				m, mok := parse_mem_mib(val)
				if !mok {
					destroy_build_cli_options(&opts)
					opts.err_msg = "invalid --mem value (minimum 32 MiB)"
					return opts, false
				}
				opts.mem_mib = m

			case "--kernel":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--kernel requires a path"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.kernel_path = val
				opts.has_kernel = true

			case "--initrd":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_build_cli_options(&opts)
						opts.err_msg = "--initrd requires a path"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.initrd_path = val
				opts.has_initrd = true

			case "--verbose-boot":
				opts.verbose_boot = true

			case:
				destroy_build_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}

		if len(opts.context_path) > 0 {
			destroy_build_cli_options(&opts)
			opts.err_msg = "build accepts exactly 1 context path argument"
			return opts, false
		}
		opts.context_path = arg
	}

	if len(opts.context_path) == 0 {
		destroy_build_cli_options(&opts)
		opts.err_msg = "build requires a context path argument (e.g. 'dokar build -t myapp .')"
		return opts, false
	}
	return opts, true
}

parse_build_args :: proc(args: []string, allocator := context.allocator) -> (opts: Build_CLI_Options, ok: bool) {
	return parse_build_args_with_env(args, os.lookup_env, allocator)
}

// =============================================================================
// Live Build Progress Renderer
// =============================================================================

@(private = "file")
Build_Progress_Renderer :: struct {
	quiet:        bool,
	plain:        bool,
	at_line_head: bool,
}

@(private = "file")
build_progress_cb :: proc(user_data: rawptr, ev: build.Build_Progress_Event) {
	r := cast(^Build_Progress_Renderer)user_data
	if r == nil || r.quiet {
		return
	}

	switch ev.kind {
	case .Stage_Start:
		fmt.eprintf("\n==> [%s] %s\n", ev.stage_name, ev.instruction)

	case .Step_Start:
		fmt.eprintf("[%s %d/%d] %s\n", ev.stage_name, ev.step_num, ev.step_total, ev.instruction)
		r.at_line_head = true

	case .Step_Cached:
		fmt.eprintf("[%s %d/%d] CACHED %s\n", ev.stage_name, ev.step_num, ev.step_total, ev.instruction)

	case .Step_Output:
		if len(ev.output) == 0 {
			return
		}
		// Stream RUN output cleanly with an indented prefix so users never wait blindly.
		for b in ev.output {
			if b == '\r' {
				continue
			}
			if r.at_line_head {
				fmt.eprint("  | ")
				r.at_line_head = false
			}
			if b == '\n' {
				fmt.eprint("\n")
				r.at_line_head = true
			} else {
				ch_buf := [1]u8{b}
				os.write(os.stderr, ch_buf[:])
			}
		}

	case .Step_Done:
		if !r.at_line_head {
			fmt.eprint("\n")
			r.at_line_head = true
		}
		if !ev.cached {
			fmt.eprintf("[%s %d/%d] DONE (%.1fms)\n", ev.stage_name, ev.step_num, ev.step_total, ev.duration_ms)
		}

	case .Export_Start:
		fmt.eprintf("\n==> [exporting] writing %d OCI layer(s) to local store...\n", ev.layer_count)

	case .Export_Done:
		fmt.eprintf("==> [exporting] DONE %s (%d layers, %.1fms)\n", ev.digest, ev.layer_count, ev.duration_ms)
	}
}

// =============================================================================
// MicroVM RUN Executor & Base Image Puller Callbacks
// =============================================================================

@(private = "file")
Build_VM_Ctx :: struct {
	kernel_path:  string,
	initrd_path:  string,
	cpus:         u32,
	mem_mib:      u64,
	verbose_boot: bool,
}

@(private = "file")
Build_Serial_Bridge :: struct {
	cb:       build.Run_Output_Proc,
	userdata: rawptr,
}

@(private = "file")
build_serial_write_cb :: proc(userdata: rawptr, data: []u8) {
	b := cast(^Build_Serial_Bridge)userdata
	if b != nil && b.cb != nil && len(data) > 0 {
		b.cb(b.userdata, data)
	}
}

// Translates a vmm.Boot_Result into a build.Run_Step_Result.
// Never masks missing DOKAR_EXIT status or abnormal VM stops as exit 0.
evaluate_build_boot_result :: proc(res: vmm.Boot_Result, allocator := context.allocator) -> build.Run_Step_Result {
	if res.stop_reason == .Error {
		msg := res.err_msg if len(res.err_msg) > 0 else "microVM execution error"
		return build.Run_Step_Result{
			exit_code = 1,
			err_msg   = strings.clone(msg, allocator),
			ok        = false,
		}
	}
	if !res.has_exit_code {
		return build.Run_Step_Result{
			exit_code = 1,
			err_msg   = fmt.aprintf(
				"microVM exited without reporting command exit status (stop_reason=%v; guest may have crashed, panicked, or run out of memory — try increasing --mem or re-running with --verbose-boot)",
				res.stop_reason,
				allocator = allocator,
			),
			ok = false,
		}
	}
	if res.stop_reason != .System_Off && res.stop_reason != .System_Reset && res.stop_reason != .CPU_Off {
		return build.Run_Step_Result{
			exit_code = 1,
			err_msg   = fmt.aprintf(
				"microVM terminated abnormally (stop_reason=%v, exit_code=%d)",
				res.stop_reason,
				res.exit_code,
				allocator = allocator,
			),
			ok = false,
		}
	}
	return build.Run_Step_Result{
		exit_code = res.exit_code,
		ok        = true,
	}
}

@(private = "file")
build_microvm_run_step :: proc(
	user_data: rawptr,
	req: build.Run_Step_Request,
	allocator: mem.Allocator,
) -> build.Run_Step_Result {
	vm := cast(^Build_VM_Ctx)user_data
	if vm == nil {
		return build.Run_Step_Result{err_msg = strings.clone("internal error: missing build VM context", allocator), ok = false}
	}
	if !os.is_file(vm.kernel_path) {
		return build.Run_Step_Result{
			err_msg = fmt.aprintf("guest kernel Image not found at '%s' (run 'make kernel' or 'scripts/install.sh')", vm.kernel_path, allocator = allocator),
			ok      = false,
		}
	}
	if !os.is_file(vm.initrd_path) {
		return build.Run_Step_Result{
			err_msg = fmt.aprintf("guest initramfs.cpio not found at '%s' (run 'make initrd' or 'scripts/install.sh')", vm.initrd_path, allocator = allocator),
			ok      = false,
		}
	}

	user_spec := ""
	uid: u32 = 0
	has_uid := false
	gid: u32 = 0
	has_gid := false
	if len(req.user) > 0 && req.user != "0" && req.user != "root" && req.user != "0:0" && req.user != "root:root" {
		if uspec, uok := parse_user_spec_full(req.user); uok {
			user_spec = req.user
			uid = uspec.uid
			has_uid = uspec.has_uid
			gid = uspec.gid
			has_gid = uspec.has_gid
		}
	}

	bridge := Build_Serial_Bridge{
		cb       = req.output_cb,
		userdata = req.output_userdata,
	}

	vmm_mounts := make([dynamic]vmm.Bind_Mount, 0, len(req.mounts), allocator)
	defer delete(vmm_mounts)
	for m in req.mounts {
		append(&vmm_mounts, vmm.Bind_Mount{
			kind       = .Bind,
			host_path  = m.host_path,
			guest_path = m.guest_path,
			read_only  = m.read_only,
			is_file    = m.is_file,
		})
	}

	vmm_tmpfs := make([dynamic]vmm.Tmpfs_Mount, 0, len(req.tmpfs_mounts), allocator)
	defer {
		for tm in vmm_tmpfs {
			delete(tm.data_opts, allocator)
		}
		delete(vmm_tmpfs)
	}
	for tm in req.tmpfs_mounts {
		dopts := fmt.aprintf("size=%s", tm.size, allocator = allocator) if len(tm.size) > 0 else ""
		append(&vmm_tmpfs, vmm.Tmpfs_Mount{
			guest_path = tm.guest_path,
			data_opts  = dopts,
			read_only  = tm.read_only,
		})
	}

	cfg := vmm.Boot_Config{
		kernel_path       = vm.kernel_path,
		initrd_path       = vm.initrd_path,
		rootfs_path       = req.rootfs_path,
		cmdline           = RUN_CMDLINE_VERBOSE if vm.verbose_boot else RUN_CMDLINE_QUIET,
		mem_mib           = vm.mem_mib,
		vcpu_count        = vm.cpus,
		run_mode          = true,
		read_only         = false,
		use_overlay       = false, // Write directly to per-step temporary ext2 image for diff capture
		enable_net        = !req.disable_net,
		mounts            = vmm_mounts[:],
		tmpfs_mounts      = vmm_tmpfs[:],
		no_tty            = true,
		disable_stdin     = true,
		verbose_boot      = vm.verbose_boot,
		workdir           = req.workdir,
		hostname          = "dokar-build",
		entrypoint        = "",
		has_entrypoint    = true,
		user_spec         = user_spec,
		uid               = uid,
		has_uid           = has_uid,
		gid               = gid,
		has_gid           = has_gid,
		envs              = req.env,
		command           = req.argv,
		serial_write_fn   = build_serial_write_cb if req.output_cb != nil else nil,
		serial_write_data = &bridge,
	}

	res := vmm.boot(cfg)
	return evaluate_build_boot_result(res, allocator)
}

@(private = "file")
Build_Pull_Ctx :: struct {
	quiet:         bool,
	progress_mode: Progress_Mode,
}

@(private = "file")
build_pull_base_image :: proc(
	user_data: rawptr,
	store: ^oci.Store,
	ref_str: string,
	force_refresh: bool,
	allocator: mem.Allocator,
) -> (img: oci.Pulled_Image, err: oci.OCI_Error) {
	pctx := cast(^Build_Pull_Ctx)user_data
	quiet := pctx.quiet if pctx != nil else false
	pmode := pctx.progress_mode if pctx != nil else Progress_Mode.Auto

	if !force_refresh {
		if looked, lerr := oci.lookup_image(store, ref_str, allocator); lerr == .None {
			return looked, .None
		}
	}

	reporter := progress_reporter_init_stderr(quiet, pmode)
	pull_opts := progress_pull_options(&reporter)
	pulled, perr := oci.pull_image(store, ref_str, pull_opts, allocator)
	progress_reporter_finish(&reporter)
	return pulled, perr
}

@(private = "file")
read_all_stdin :: proc(allocator := context.allocator) -> (data: []u8, ok: bool) {
	buf := make([dynamic]u8, 0, 4096, allocator)
	chunk: [4096]u8
	for {
		n := posix.read(posix.STDIN_FILENO, &chunk[0], len(chunk))
		if n < 0 {
			delete(buf)
			return nil, false
		}
		if n == 0 {
			break
		}
		append(&buf, ..chunk[:n])
	}
	return buf[:], true
}

// =============================================================================
// `dokar build` Command Entrypoint
// =============================================================================

cmd_build :: proc(args: []string) -> int {
	opts, ok := parse_build_args(args, context.allocator)
	defer destroy_build_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown build option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		fmt.eprintln("Usage: dokar build [options] <context_path>")
		fmt.eprintln("Run 'dokar build --help' for all options.")
		return 2
	}
	if opts.show_help {
		print_build_usage()
		return 0
	}

	if !os.is_dir(opts.context_path) {
		fmt.eprintf("error: build context path '%s' does not exist or is not a directory\n", opts.context_path)
		return 1
	}

	// Read Dockerfile from stdin ('-'), explicit path (-f), or <context>/Dockerfile.
	dockerfile_bytes: []u8
	dockerfile_name := "Dockerfile"
	if opts.dockerfile_path == "-" {
		stdin_data, sok := read_all_stdin(context.allocator)
		if !sok {
			fmt.eprintln("error: failed to read Dockerfile from stdin")
			return 1
		}
		dockerfile_bytes = stdin_data
		dockerfile_name = "<stdin>"
	} else {
		df_path: string
		df_path_owned := false
		if len(opts.dockerfile_path) > 0 {
			df_path = opts.dockerfile_path
		} else {
			df_path = join_dir_file(opts.context_path, "Dockerfile", context.allocator)
			df_path_owned = true
		}
		defer if df_path_owned {
			delete(df_path)
		}
		dockerfile_name = df_path
		if !os.is_file(df_path) {
			fmt.eprintf("error: Dockerfile not found at '%s'\n", df_path)
			return 1
		}
		fdata, ferr := os.read_entire_file(df_path, context.allocator)
		if ferr != nil {
			fmt.eprintf("error: failed to read Dockerfile '%s'\n", df_path)
			return 1
		}
		dockerfile_bytes = fdata
	}
	defer delete(dockerfile_bytes)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	data_dir := resolve_data_dir_from_env(env, context.allocator)
	defer delete(data_dir)

	store_dir := resolve_oci_store_dir(env, context.allocator)
	defer delete(store_dir)

	cache_dir := join_dir_file(data_dir, "build-cache", context.allocator)
	defer delete(cache_dir)

	run_tmp_dir := join_dir_file(data_dir, "build-tmp", context.allocator)
	defer delete(run_tmp_dir)

	resolved_kernel := resolve_asset_path_with(
		opts.kernel_path,
		opts.has_kernel,
		DEFAULT_KERNEL_NAME,
		env,
		os.is_file,
		LOCAL_CACHE_DIR,
		context.allocator,
	)
	defer delete(resolved_kernel)

	resolved_initrd := resolve_asset_path_with(
		opts.initrd_path,
		opts.has_initrd,
		DEFAULT_INITRD_NAME,
		env,
		os.is_file,
		LOCAL_CACHE_DIR,
		context.allocator,
	)
	defer delete(resolved_initrd)

	store, serr := oci.store_open(store_dir, context.allocator)
	if serr != .None {
		fmt.eprintf("error: failed to open OCI store '%s': %s\n", store_dir, oci.oci_error_string(serr))
		return 1
	}
	defer oci.store_close(&store)

	eff_progress := resolve_progress_mode(opts.progress_mode, opts.has_progress_mode)
	progress_quiet := opts.quiet || eff_progress == .Quiet

	renderer := Build_Progress_Renderer{
		quiet        = progress_quiet,
		plain        = eff_progress == .Plain,
		at_line_head = true,
	}
	vm_ctx := Build_VM_Ctx{
		kernel_path  = resolved_kernel,
		initrd_path  = resolved_initrd,
		cpus         = opts.cpus,
		mem_mib      = opts.mem_mib,
		verbose_boot = opts.verbose_boot,
	}
	pull_ctx := Build_Pull_Ctx{
		quiet         = progress_quiet,
		progress_mode = eff_progress,
	}

	bopts := build.Build_Options{
		dockerfile_content = string(dockerfile_bytes),
		dockerfile_name    = dockerfile_name,
		context_dir        = opts.context_path,
		tags               = opts.tags[:],
		build_args         = opts.build_args[:],
		target             = opts.target,
		platform           = opts.platform,
		no_cache           = opts.no_cache,
		pull_always        = opts.pull_always,
		cache_dir          = cache_dir,
		run_tmp_dir        = run_tmp_dir,
		run_fn             = build_microvm_run_step,
		run_userdata       = &vm_ctx,
		pull_fn            = build_pull_base_image,
		pull_userdata      = &pull_ctx,
		progress_cb        = build_progress_cb,
		progress_userdata  = &renderer,
	}

	res := build.execute_build(&store, bopts, context.allocator)
	defer build.build_result_destroy(&res, context.allocator)
	if !res.ok {
		fmt.eprintf("error: build failed: %s\n", res.err_msg)
		return 1
	}

	if opts.quiet {
		fmt.println(res.manifest_digest)
		return 0
	}

	if len(opts.tags) > 0 {
		tags_joined := strings.join(opts.tags[:], ", ", context.allocator)
		defer delete(tags_joined)
		fmt.printf("Successfully built %s (tagged: %s, layers: %d, cached: %d/%d)\n",
			res.manifest_digest, tags_joined, res.layer_count, res.steps_cached, res.steps_total)
	} else {
		fmt.printf("Successfully built %s (layers: %d, cached: %d/%d)\n",
			res.manifest_digest, res.layer_count, res.steps_cached, res.steps_total)
	}
	return 0
}
