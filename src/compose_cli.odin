package dokar

import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "oci"

// =============================================================================
// dokar compose — CLI Parsing & Multi-Service Orchestration
// =============================================================================

Compose_Global_Options :: struct {
	files:        [dynamic]string,
	env_files:    [dynamic]string,
	profiles:     [dynamic]string,
	project_name: string,
	project_dir:  string,
	subcommand:   string,
	sub_args:     []string,
	show_help:    bool,
	err_msg:      string,
}

destroy_compose_global_options :: proc(opts: ^Compose_Global_Options) {
	delete(opts.files)
	delete(opts.env_files)
	delete(opts.profiles)
	opts^ = {}
}

print_compose_usage :: proc() {
	fmt.println(`Usage: dokar compose [options] <command> [args...]

Manage multi-service container stacks defined in Compose YAML files.

Global options:
  -f, --file <path>              Compose configuration file (repeatable)
  -p, --project-name <name>      Specify an alternate project name
  --env-file <path>              Specify an alternate environment file (repeatable)
  --project-directory <dir>      Specify an alternate working directory
  --profile <name>               Enable a Compose profile (repeatable)
  -h, --help                     Show this help message

Commands:
  up [-d] [--build] [--force-recreate] [--no-deps] [--remove-orphans] [services...]
  down [-v|--volumes] [--remove-orphans] [-t|--timeout N]
  ps [-q|--quiet] [-a|--all] [services...]
  logs [-f|--follow] [--tail N|all] [-n N] [--no-color] [services...]
  exec [-T] [-i] [-t] [-d] [-u user] [-w dir] [-e K=V] [--env-file path] <service> <cmd...>
  stop [-t|--timeout N] [services...]
  start [services...]
  restart [-t|--timeout N] [services...]
  rm [-f|--force] [-s|--stop] [-v|--volumes] [services...]
  build [--no-cache] [--build-arg K=V] [services...]
  config [--services] [--volumes]
  ls [-q|--quiet]`)
}

parse_compose_global_args :: proc(
	args: []string,
	allocator := context.allocator,
) -> (
	opts: Compose_Global_Options,
	ok: bool,
) {
	opts.files = make([dynamic]string, 0, 2, allocator)
	opts.env_files = make([dynamic]string, 0, 2, allocator)
	opts.profiles = make([dynamic]string, 0, 2, allocator)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if !strings.has_prefix(arg, "-") {
			opts.subcommand = arg
			opts.sub_args = args[i + 1:]
			return opts, true
		}

		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "-f", "--file":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_global_options(&opts)
					opts.err_msg = "--file (-f) requires a file path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_global_options(&opts)
				opts.err_msg = "--file (-f) requires a non-empty file path"
				return opts, false
			}
			append(&opts.files, val)
		case "-p", "--project-name":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_global_options(&opts)
					opts.err_msg = "--project-name (-p) requires a name"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_global_options(&opts)
				opts.err_msg = "--project-name (-p) requires a non-empty name"
				return opts, false
			}
			opts.project_name = val
		case "--env-file":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_global_options(&opts)
					opts.err_msg = "--env-file requires a file path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_global_options(&opts)
				opts.err_msg = "--env-file requires a non-empty file path"
				return opts, false
			}
			append(&opts.env_files, val)
		case "--project-directory":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_global_options(&opts)
					opts.err_msg = "--project-directory requires a directory path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_global_options(&opts)
				opts.err_msg = "--project-directory requires a non-empty path"
				return opts, false
			}
			opts.project_dir = val
		case "--profile":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_global_options(&opts)
					opts.err_msg = "--profile requires a profile name"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) > 0 {
				append(&opts.profiles, val)
			}
		case:
			destroy_compose_global_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		i += 1
	}

	opts.show_help = true
	return opts, true
}

// =============================================================================
// Subcommand Option Parsers
// =============================================================================

Compose_Up_Options :: struct {
	detach:          bool,
	build:           bool,
	force_recreate:  bool,
	no_deps:         bool,
	remove_orphans:  bool,
	no_color:        bool,
	timeout_seconds: int,
	services:        [dynamic]string,
	show_help:       bool,
	err_msg:         string,
}

Compose_Down_Options :: struct {
	volumes:         bool,
	remove_orphans:  bool,
	timeout_seconds: int,
	show_help:       bool,
	err_msg:         string,
}

Compose_PS_Options :: struct {
	quiet:     bool,
	all:       bool,
	services:  [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Compose_Logs_Options :: struct {
	follow:     bool,
	tail_all:   bool,
	tail_lines: int,
	no_color:   bool,
	services:   [dynamic]string,
	show_help:  bool,
	err_msg:    string,
}

Compose_Exec_Options :: struct {
	no_tty:      bool,
	interactive: bool,
	has_tty:     bool,
	tty:         bool,
	detach:      bool,
	user:        string,
	workdir:     string,
	envs:        [dynamic]string,
	env_files:   [dynamic]string,
	service:     string,
	command:     []string,
	show_help:   bool,
	err_msg:     string,
}

Compose_Lifecycle_Options :: struct {
	timeout_seconds: int,
	force:           bool,
	stop:            bool,
	volumes:         bool,
	services:        [dynamic]string,
	show_help:       bool,
	err_msg:         string,
}

Compose_Build_Options :: struct {
	no_cache:   bool,
	build_args: [dynamic]string,
	services:   [dynamic]string,
	show_help:  bool,
	err_msg:    string,
}

Compose_Config_Options :: struct {
	services_only: bool,
	volumes_only:  bool,
	show_help:     bool,
	err_msg:       string,
}

parse_compose_up_args :: proc(args: []string, allocator := context.allocator) -> (opts: Compose_Up_Options, ok: bool) {
	opts.timeout_seconds = 10
	opts.services = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			delete(opts.services)
			opts.services = nil
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-d", "--detach":
				opts.detach = true
			case "--build":
				opts.build = true
			case "--force-recreate":
				opts.force_recreate = true
			case "--no-deps":
				opts.no_deps = true
			case "--remove-orphans":
				opts.remove_orphans = true
			case "--no-color":
				opts.no_color = true
			case "--no-recreate", "--wait":
				// Accepted Compose flags.
			case "-t", "--timeout":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						delete(opts.services)
						opts.services = nil
						opts.err_msg = "--timeout requires non-negative seconds"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				secs, sok := strconv.parse_int(val)
				if !sok || secs < 0 {
					delete(opts.services)
					opts.services = nil
					opts.err_msg = "invalid --timeout value"
					return opts, false
				}
				opts.timeout_seconds = secs
			case:
				delete(opts.services)
				opts.services = nil
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.services, arg)
	}
	return opts, true
}

parse_compose_down_args :: proc(args: []string) -> (opts: Compose_Down_Options, ok: bool) {
	opts.timeout_seconds = 10
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "-v", "--volumes":
			opts.volumes = true
		case "--remove-orphans":
			opts.remove_orphans = true
		case "-t", "--timeout":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--timeout requires non-negative seconds"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			secs, sok := strconv.parse_int(val)
			if !sok || secs < 0 {
				opts.err_msg = "invalid --timeout value"
				return opts, false
			}
			opts.timeout_seconds = secs
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

parse_compose_ps_args :: proc(args: []string, allocator := context.allocator) -> (opts: Compose_PS_Options, ok: bool) {
	opts.services = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		switch arg {
		case "-h", "--help":
			delete(opts.services)
			opts.services = nil
			opts.show_help = true
			return opts, true
		case "-q", "--quiet":
			opts.quiet = true
		case "-a", "--all":
			opts.all = true
		case "-aq", "-qa":
			opts.all = true
			opts.quiet = true
		case:
			if strings.has_prefix(arg, "-") {
				delete(opts.services)
				opts.services = nil
				opts.err_msg = arg
				return opts, false
			}
			append(&opts.services, arg)
		}
	}
	return opts, true
}

parse_compose_logs_args :: proc(args: []string, allocator := context.allocator) -> (opts: Compose_Logs_Options, ok: bool) {
	opts.tail_all = true
	opts.services = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			delete(opts.services)
			opts.services = nil
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-f", "--follow":
				opts.follow = true
			case "--no-color":
				opts.no_color = true
			case "--tail", "-n":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						delete(opts.services)
						opts.services = nil
						opts.err_msg = "--tail requires a non-negative integer or 'all'"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if val == "all" {
					opts.tail_all = true
					opts.tail_lines = 0
				} else {
					n, nok := strconv.parse_int(val)
					if !nok || n < 0 {
						delete(opts.services)
						opts.services = nil
						opts.err_msg = "invalid --tail value (expected integer >= 0 or 'all')"
						return opts, false
					}
					opts.tail_all = false
					opts.tail_lines = n
				}
			case:
				delete(opts.services)
				opts.services = nil
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.services, arg)
	}
	return opts, true
}

parse_compose_exec_args :: proc(args: []string, allocator := context.allocator) -> (opts: Compose_Exec_Options, ok: bool) {
	opts.envs = make([dynamic]string, 0, 4, allocator)
	opts.env_files = make([dynamic]string, 0, 2, allocator)
	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			delete(opts.envs)
			delete(opts.env_files)
			opts.envs = nil
			opts.env_files = nil
			opts.show_help = true
			return opts, true
		}
		if arg == "--" {
			i += 1
			break
		}
		if !strings.has_prefix(arg, "-") {
			break
		}
		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "-T", "--no-TTY":
			opts.no_tty = true
		case "-i", "--interactive":
			opts.interactive = true
		case "-t", "--tty":
			opts.has_tty = true
			opts.tty = true
		case "-it", "-ti":
			opts.interactive = true
			opts.has_tty = true
			opts.tty = true
		case "-d", "--detach":
			opts.detach = true
		case "-u", "--user":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					delete(opts.envs)
					delete(opts.env_files)
					opts.err_msg = "--user (-u) requires a value"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.user = val
		case "-w", "--workdir":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					delete(opts.envs)
					delete(opts.env_files)
					opts.err_msg = "--workdir (-w) requires a directory"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.workdir = val
		case "-e", "--env":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					delete(opts.envs)
					delete(opts.env_files)
					opts.err_msg = "--env (-e) requires KEY=VAL or KEY"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			append(&opts.envs, val)
		case "--env-file":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					delete(opts.envs)
					delete(opts.env_files)
					opts.err_msg = "--env-file requires a path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			append(&opts.env_files, val)
		case "--index":
			if !has_eq {
				if i + 1 >= len(args) {
					delete(opts.envs)
					delete(opts.env_files)
					opts.err_msg = "--index requires an integer"
					return opts, false
				}
				i += 1
			}
		case:
			delete(opts.envs)
			delete(opts.env_files)
			opts.err_msg = arg
			return opts, false
		}
		i += 1
	}

	if i >= len(args) {
		delete(opts.envs)
		delete(opts.env_files)
		opts.err_msg = "compose exec requires <service> and <command>"
		return opts, false
	}
	opts.service = args[i]
	rest := args[i + 1:]
	if len(rest) > 0 && rest[0] == "--" {
		rest = rest[1:]
	}
	if len(rest) == 0 {
		delete(opts.envs)
		delete(opts.env_files)
		opts.err_msg = "compose exec requires a command to execute"
		return opts, false
	}
	opts.command = rest
	return opts, true
}

parse_compose_lifecycle_args :: proc(
	args: []string,
	allow_timeout: bool,
	allow_rm_flags: bool,
	allocator := context.allocator,
) -> (opts: Compose_Lifecycle_Options, ok: bool) {
	opts.timeout_seconds = 10
	opts.services = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			delete(opts.services)
			opts.services = nil
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			if allow_timeout && (flag == "-t" || flag == "--timeout" || flag == "--time") {
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						delete(opts.services)
						opts.services = nil
						opts.err_msg = "--timeout requires non-negative seconds"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				secs, sok := strconv.parse_int(val)
				if !sok || secs < 0 {
					delete(opts.services)
					opts.services = nil
					opts.err_msg = "invalid --timeout value"
					return opts, false
				}
				opts.timeout_seconds = secs
				continue
			}
			if allow_rm_flags {
				switch flag {
				case "-f", "--force":
					opts.force = true
					continue
				case "-s", "--stop":
					opts.stop = true
					continue
				case "-v", "--volumes":
					opts.volumes = true
					continue
				case "-fs", "-sf":
					opts.force = true
					opts.stop = true
					continue
				case "-fsv", "-sfv", "-vfs", "-vsf":
					opts.force = true
					opts.stop = true
					opts.volumes = true
					continue
				}
			}
			delete(opts.services)
			opts.services = nil
			opts.err_msg = arg
			return opts, false
		}
		append(&opts.services, arg)
	}
	return opts, true
}

parse_compose_build_args :: proc(args: []string, allocator := context.allocator) -> (opts: Compose_Build_Options, ok: bool) {
	opts.build_args = make([dynamic]string, 0, 4, allocator)
	opts.services = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			delete(opts.build_args)
			delete(opts.services)
			opts.build_args = nil
			opts.services = nil
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "--no-cache":
				opts.no_cache = true
			case "--build-arg":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						delete(opts.build_args)
						delete(opts.services)
						opts.err_msg = "--build-arg requires KEY=VAL"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				append(&opts.build_args, val)
			case:
				delete(opts.build_args)
				delete(opts.services)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.services, arg)
	}
	return opts, true
}

parse_compose_config_args :: proc(args: []string) -> (opts: Compose_Config_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "--services":
			opts.services_only = true
		case "--volumes":
			opts.volumes_only = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

// =============================================================================
// Runtime Capability Detection & Subprocess Helpers
// =============================================================================

@(private = "file")
probe_run_flag :: proc(test_args: []string) -> bool {
	opts, ok := parse_run_args_with_context(test_args, nil, "/tmp", context.allocator)
	defer destroy_run_cli_options(&opts, context.allocator)
	return ok
}

@(private = "file")
resolve_self_exe_path :: proc(allocator := context.allocator) -> string {
	if exe_path, err := os.get_executable_path(allocator); err == nil && len(exe_path) > 0 {
		return exe_path
	}
	return strings.clone(os.args[0], allocator)
}

@(private = "file")
probe_subcommand_available :: proc(exe_path: string, subcmd: string) -> bool {
	cmd := [?]string{exe_path, subcmd, "--help"}
	st, stdout, stderr, perr := os.process_exec(os.Process_Desc{command = cmd[:]}, context.allocator)
	delete(stdout)
	delete(stderr)
	return perr == nil && st.exit_code == 0
}

probe_compose_runtime_capabilities :: proc(exe_path: string) -> Compose_Run_Capabilities {
	return Compose_Run_Capabilities{
		custom_network     = probe_run_flag({"--network", "dokar_compose_probe_net", "alpine"}),
		network_alias_flag = probe_run_flag({"--network-alias", "web", "alpine"}),
		restart_flag       = probe_run_flag({"--restart", "no", "alpine"}),
		add_host_flag      = probe_run_flag({"--add-host", "example.local:127.0.0.1", "alpine"}),
		tmpfs_flag         = probe_run_flag({"--tmpfs", "/tmp", "alpine"}),
		build_cli          = probe_subcommand_available(exe_path, "build"),
		network_cli        = probe_subcommand_available(exe_path, "network"),
	}
}

@(private = "file")
run_dokar_captured :: proc(
	exe_path: string,
	subcmd: string,
	sub_args: []string,
	allocator := context.allocator,
) -> (
	exit_code: int,
	stdout_str: string,
	stderr_str: string,
	ok: bool,
) {
	cmd := make([dynamic]string, 0, len(sub_args) + 2, allocator)
	defer delete(cmd)
	append(&cmd, exe_path, subcmd)
	for a in sub_args {
		append(&cmd, a)
	}
	st, out_b, err_b, perr := os.process_exec(os.Process_Desc{command = cmd[:]}, allocator)
	if perr != nil {
		delete(out_b, allocator)
		delete(err_b, allocator)
		return 1, "", fmt.aprintf("failed to execute '%s %s': %v", exe_path, subcmd, perr, allocator = allocator), false
	}
	return st.exit_code, string(out_b), string(err_b), true
}

@(private = "file")
run_dokar_streaming :: proc(exe_path: string, subcmd: string, sub_args: []string) -> int {
	cmd := make([dynamic]string, 0, len(sub_args) + 2)
	defer delete(cmd)
	append(&cmd, exe_path, subcmd)
	for a in sub_args {
		append(&cmd, a)
	}
	proc_h, serr := os.process_start(os.Process_Desc{
		command = cmd[:],
		stdout  = os.stdout,
		stderr  = os.stderr,
		stdin   = os.stdin,
	})
	if serr != nil {
		fmt.eprintf("error: failed to run 'dokar %s': %v\n", subcmd, serr)
		return 1
	}
	st, werr := os.process_wait(proc_h)
	if werr != nil {
		return 1
	}
	return st.exit_code
}

@(private = "file")
compose_image_exists_locally :: proc(env: Env_Paths, image_ref: string) -> bool {
	if len(image_ref) == 0 {
		return false
	}
	store_dir := resolve_oci_store_dir(env, context.allocator)
	defer delete(store_dir)
	if !os.is_dir(store_dir) {
		return false
	}
	store, serr := oci.store_open(store_dir, context.allocator)
	if serr != .None {
		return false
	}
	defer oci.store_close(&store)
	img, lerr := oci.lookup_image(&store, image_ref, context.allocator)
	if lerr != .None {
		return false
	}
	oci.pulled_image_destroy(&img, context.allocator)
	return true
}

@(private = "file")
collect_active_profiles :: proc(cli_profiles: []string, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, len(cli_profiles) + 2, allocator)
	for p in cli_profiles {
		append(&out, strings.clone(p, allocator))
	}
	if env_p, ok := os.lookup_env("COMPOSE_PROFILES", allocator); ok {
		defer delete(env_p, allocator)
		rem := env_p
		for {
			comma := strings.index_byte(rem, ',')
			tok := strings.trim_space(rem if comma < 0 else rem[:comma])
			if len(tok) > 0 {
				append(&out, strings.clone(tok, allocator))
			}
			if comma < 0 do break
			rem = rem[comma + 1:]
		}
	}
	return out
}

// =============================================================================
// Multiplexed Color-Prefixed Log Streamer (with Ctrl-C handling)
// =============================================================================

@(private = "file")
COMPOSE_LOG_COLORS :: [6]string{
	"\x1b[36m", // cyan
	"\x1b[33m", // yellow
	"\x1b[32m", // green
	"\x1b[35m", // magenta
	"\x1b[34m", // blue
	"\x1b[96m", // bright cyan
}

@(private = "file")
COMPOSE_COLOR_RESET :: "\x1b[0m"

@(private = "file")
g_compose_signal_stop: bool

@(private = "file")
on_compose_signal :: proc "c" (_: posix.Signal) {
	sync.atomic_store(&g_compose_signal_stop, true)
}

@(private = "file")
Compose_Log_Target :: struct {
	service:        string,
	container_name: string,
	container_id:   string,
	pid:            i32,
	log_path:       string,
	state_path:     string,
	file:           ^os.File,
	pending:        [dynamic]u8,
	exited:         bool,
	color_idx:      int,
}

@(private = "file")
write_prefixed_log_line :: proc(
	label: string,
	pad_width: int,
	color_idx: int,
	use_color: bool,
	line: []u8,
) {
	sb := strings.builder_make(context.temp_allocator)
	defer strings.builder_destroy(&sb)
	if use_color {
		colors := COMPOSE_LOG_COLORS
		strings.write_string(&sb, colors[color_idx % len(colors)])
	}
	strings.write_string(&sb, label)
	for k := len(label); k < pad_width; k += 1 {
		strings.write_byte(&sb, ' ')
	}
	strings.write_string(&sb, " |")
	if use_color {
		strings.write_string(&sb, COMPOSE_COLOR_RESET)
	}
	strings.write_byte(&sb, ' ')
	prefix := strings.to_string(sb)
	_, _ = os.write(os.stdout, transmute([]u8)prefix)
	if len(line) > 0 {
		_, _ = os.write(os.stdout, line)
	}
	_, _ = os.write(os.stdout, transmute([]u8)string("\n"))
}

@(private = "file")
emit_log_chunk_lines :: proc(
	target: ^Compose_Log_Target,
	chunk: []u8,
	pad_width: int,
	use_color: bool,
) {
	for b in chunk {
		if b == '\n' {
			line := target.pending[:]
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			write_prefixed_log_line(target.service, pad_width, target.color_idx, use_color, line)
			clear(&target.pending)
		} else {
			append(&target.pending, b)
		}
	}
}

@(private = "file")
flush_pending_log_line :: proc(target: ^Compose_Log_Target, pad_width: int, use_color: bool) {
	if len(target.pending) > 0 {
		line := target.pending[:]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		write_prefixed_log_line(target.service, pad_width, target.color_idx, use_color, line)
		clear(&target.pending)
	}
}

@(private = "file")
compose_stream_logs :: proc(
	containers_dir: string,
	targets_in: []Compose_Tracked_Service,
	follow: bool,
	tail_all: bool,
	tail_lines: int,
	no_color: bool,
) -> (interrupted: bool) {
	recs := list_all_containers(containers_dir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	targets := make([dynamic]Compose_Log_Target, 0, len(targets_in))
	defer {
		for &t in targets {
			if t.file != nil {
				_ = os.close(t.file)
			}
			delete(t.log_path)
			delete(t.state_path)
			delete(t.pending)
		}
		delete(targets)
	}

	pad_width := 0
	for ts, color_i in targets_in {
		key := ts.container_id if len(ts.container_id) > 0 else ts.container_name
		idx, status := resolve_container_target(recs, key)
		if status != .Found && len(ts.container_name) > 0 && key != ts.container_name {
			idx, status = resolve_container_target(recs, ts.container_name)
		}
		if status != .Found {
			continue
		}
		rec := recs[idx]
		if len(ts.service) > pad_width {
			pad_width = len(ts.service)
		}
		fname := fmt.aprintf("%s.json", rec.id)
		spath := join_dir_file(containers_dir, fname)
		delete(fname)
		append(&targets, Compose_Log_Target{
			service        = ts.service,
			container_name = ts.container_name,
			container_id   = rec.id,
			pid            = rec.pid,
			log_path       = strings.clone(rec.log_path),
			state_path     = spath,
			pending        = make([dynamic]u8, 0, 256),
			exited         = rec.status == "exited" || !is_pid_alive(rec.pid),
			color_idx      = color_i,
		})
	}

	if len(targets) == 0 {
		return false
	}

	use_color := !no_color

	// Print initial log contents (respecting --tail) and position file handles for follow.
	for &t in targets {
		if len(t.log_path) == 0 || !os.is_file(t.log_path) {
			continue
		}
		raw, rerr := os.read_entire_file(t.log_path, context.allocator)
		if rerr != nil {
			continue
		}
		offset := i64(len(raw))
		to_show := raw if tail_all else slice_tail_lines(raw, tail_lines)
		if len(to_show) > 0 {
			emit_log_chunk_lines(&t, to_show, pad_width, use_color)
			if !follow {
				flush_pending_log_line(&t, pad_width, use_color)
			}
		}
		delete(raw)

		if follow {
			if f, ferr := os.open(t.log_path, {.Read}); ferr == nil {
				_, _ = os.seek(f, offset, io.Seek_From.Start)
				t.file = f
			}
		}
	}

	if !follow {
		return false
	}

	sync.atomic_store(&g_compose_signal_stop, false)
	posix.signal(.SIGINT, on_compose_signal)
	posix.signal(.SIGTERM, on_compose_signal)
	defer {
		posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	}

	buf: [4096]u8
	for !sync.atomic_load(&g_compose_signal_stop) {
		alive_count := 0
		for &t in targets {
			if t.file == nil && len(t.log_path) > 0 && os.is_file(t.log_path) {
				if f, ferr := os.open(t.log_path, {.Read}); ferr == nil {
					t.file = f
				}
			}
			if t.file != nil {
				for {
					n, rerr := os.read(t.file, buf[:])
					if n > 0 {
						emit_log_chunk_lines(&t, buf[:n], pad_width, use_color)
					}
					if n <= 0 || rerr != nil {
						break
					}
				}
			}
			if !t.exited {
				done := !is_pid_alive(t.pid)
				if !done && os.is_file(t.state_path) {
					if latest, lok := load_container_record(t.state_path, context.allocator); lok {
						done = latest.status == "exited"
						destroy_container_record(&latest, context.allocator)
					}
				}
				if done {
					t.exited = true
					// Drain final bytes
					if t.file != nil {
						for {
							n, rerr := os.read(t.file, buf[:])
							if n > 0 {
								emit_log_chunk_lines(&t, buf[:n], pad_width, use_color)
							}
							if n <= 0 || rerr != nil {
								break
							}
						}
					}
					flush_pending_log_line(&t, pad_width, use_color)
				} else {
					alive_count += 1
				}
			}
		}
		if alive_count == 0 {
			break
		}
		time.sleep(25 * time.Millisecond)
	}

	for &t in targets {
		flush_pending_log_line(&t, pad_width, use_color)
	}
	return sync.atomic_load(&g_compose_signal_stop)
}

// =============================================================================
// Service Resolution & State Helpers
// =============================================================================

@(private = "file")
build_compose_service_labels :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	allocator := context.allocator,
) -> []string {
	labels := make([dynamic]string, 0, len(svc.labels) + 4, allocator)
	append(&labels, fmt.aprintf("com.docker.compose.project=%s", proj.name, allocator = allocator))
	append(&labels, fmt.aprintf("com.docker.compose.service=%s", svc.name, allocator = allocator))
	append(&labels, strings.clone("com.docker.compose.container-number=1", allocator))
	if len(proj.project_dir) > 0 {
		append(&labels, fmt.aprintf("com.docker.compose.project.working_dir=%s", proj.project_dir, allocator = allocator))
	}
	for kv in svc.labels {
		if kv.has_value {
			append(&labels, fmt.aprintf("%s=%s", kv.key, kv.value, allocator = allocator))
		} else {
			append(&labels, strings.clone(kv.key, allocator))
		}
	}
	return labels[:]
}

@(private = "file")
resolve_tracked_services_for_project :: proc(
	proj: ^Compose_Project,
	has_proj: bool,
	saved: ^Compose_Project_State,
	has_saved: bool,
	filter_services: []string,
	allocator := context.allocator,
) -> (out: [dynamic]Compose_Tracked_Service, err_msg: string, ok: bool) {
	out = make([dynamic]Compose_Tracked_Service, 0, 8, allocator)

	matches_filter :: proc(svc_name: string, filter: []string) -> bool {
		if len(filter) == 0 {
			return true
		}
		for f in filter {
			if f == svc_name {
				return true
			}
		}
		return false
	}

	// Validate explicit filter service names if project is loaded
	if len(filter_services) > 0 && has_proj {
		for f in filter_services {
			if _, found := compose_find_service(proj, f); !found {
				found_in_saved := false
				if has_saved {
					for s in saved.services {
						if s.service == f {
							found_in_saved = true
							break
						}
					}
				}
				if !found_in_saved {
					for &o in out do destroy_compose_tracked_service(&o, allocator)
					delete(out)
					return nil, fmt.aprintf("no such service: '%s'", f, allocator = allocator), false
				}
			}
		}
	}

	if has_proj {
		for &svc in proj.services {
			if !matches_filter(svc.name, filter_services) {
				continue
			}
			cname := compose_service_container_name(proj, &svc, allocator)
			cid := ""
			if has_saved {
				for ss in saved.services {
					if ss.service == svc.name {
						cid = strings.clone(ss.container_id, allocator)
						break
					}
				}
			}
			append(&out, Compose_Tracked_Service{
				service        = strings.clone(svc.name, allocator),
				container_name = cname,
				container_id   = cid,
				image          = compose_service_image_name(proj, &svc, allocator),
			})
		}
	}

	// Include any saved services not already in `out` (e.g. when compose file is absent or orphans exist).
	if has_saved {
		for ss in saved.services {
			if !matches_filter(ss.service, filter_services) {
				continue
			}
			already := false
			for existing in out {
				if existing.service == ss.service || existing.container_name == ss.container_name {
					already = true
					break
				}
			}
			if !already {
				append(&out, Compose_Tracked_Service{
					service        = strings.clone(ss.service, allocator),
					container_name = strings.clone(ss.container_name, allocator),
					container_id   = strings.clone(ss.container_id, allocator),
					image          = strings.clone(ss.image, allocator),
				})
			}
		}
	}

	return out, "", true
}

@(private = "file")
ensure_compose_network :: proc(exe_path: string, net_name: string, driver: string) -> bool {
	args := make([dynamic]string, 0, 4)
	defer delete(args)
	append(&args, "create")
	if len(driver) > 0 {
		append(&args, "--driver", driver)
	}
	append(&args, net_name)
	code, out_s, err_s, ok := run_dokar_captured(exe_path, "network", args[:], context.allocator)
	defer delete(out_s)
	defer delete(err_s)
	if !ok {
		return false
	}
	if code == 0 {
		fmt.printf("Network %s  Created\n", net_name)
		return true
	}
	// Idempotent: ignore "already exists" errors
	low_err := strings.to_lower(err_s, context.temp_allocator)
	defer delete(low_err, context.temp_allocator)
	if strings.contains(low_err, "already exists") {
		return true
	}
	fmt.eprintf("warning: failed to create network '%s': %s\n", net_name, strings.trim_space(err_s))
	return false
}

@(private = "file")
remove_compose_network :: proc(exe_path: string, net_name: string) {
	args := [?]string{"rm", net_name}
	code, out_s, err_s, ok := run_dokar_captured(exe_path, "network", args[:], context.allocator)
	defer delete(out_s)
	defer delete(err_s)
	if ok && code == 0 {
		fmt.printf("Network %s  Removed\n", net_name)
	}
}

@(private = "file")
compose_build_one_service :: proc(
	exe_path: string,
	caps: Compose_Run_Capabilities,
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	no_cache: bool,
	extra_build_args: []string,
) -> int {
	if !caps.build_cli {
		fmt.eprintf("error: service '%s' requires building an image, but 'dokar build' is not yet available in this binary\n", svc.name)
		return 1
	}
	bargs, berr, bok := build_service_build_args(proj, svc, no_cache, extra_build_args, context.allocator)
	defer destroy_compose_string_list(&bargs, context.allocator)
	defer delete(berr)
	if !bok {
		fmt.eprintf("error: %s\n", berr)
		return 1
	}
	fmt.printf("Building %s...\n", svc.name)
	return run_dokar_streaming(exe_path, "build", bargs[:])
}

// =============================================================================
// Subcommand Implementations
// =============================================================================

Compose_Dep_Wait_Status :: enum {
	Ready,
	Unhealthy,
	Exited,
	No_Healthcheck,
	Not_Found,
	Failed_Exit,
	Interrupted,
}

Compose_Dep_Wait_Result :: struct {
	status:    Compose_Dep_Wait_Status,
	exit_code: int,
	err_msg:   string,
}

destroy_compose_dep_wait_result :: proc(res: ^Compose_Dep_Wait_Result, allocator := context.allocator) {
	delete(res.err_msg, allocator)
	res^ = {}
}

@(private = "file")
compose_wait_sleep :: proc(d: time.Duration, stop_flag: ^bool) -> bool {
	rem_ms := i64(time.duration_milliseconds(d))
	if rem_ms <= 0 {
		return stop_flag == nil || !sync.atomic_load(stop_flag)
	}
	for rem_ms > 0 {
		if stop_flag != nil && sync.atomic_load(stop_flag) {
			return false
		}
		step := min(i64(50), rem_ms)
		time.sleep(time.Duration(step) * time.Millisecond)
		rem_ms -= step
	}
	return stop_flag == nil || !sync.atomic_load(stop_flag)
}

compose_wait_for_service_healthy_in_dir :: proc(
	containers_dir: string,
	dep_service: string,
	dep_container_name: string,
	alive_fn: PID_Alive_Fn = nil,
	stop_flag: ^bool = nil,
	poll_interval := 100 * time.Millisecond,
	print_progress := true,
	allocator := context.allocator,
) -> Compose_Dep_Wait_Result {
	eff_alive: PID_Alive_Fn = alive_fn if alive_fn != nil else is_pid_alive
	printed_waiting := false

	for {
		if stop_flag != nil && sync.atomic_load(stop_flag) {
			return Compose_Dep_Wait_Result{
				status  = .Interrupted,
				err_msg = fmt.aprintf("interrupted while waiting for dependency '%s' to become healthy", dep_service, allocator = allocator),
			}
		}

		recs := list_all_containers_with(containers_dir, eff_alive, allocator)
		idx, st := resolve_container_target(recs, dep_container_name)
		if st != .Found {
			destroy_container_records(recs, allocator)
			return Compose_Dep_Wait_Result{
				status  = .Not_Found,
				err_msg = fmt.aprintf("dependency service '%s' (container '%s') is not running", dep_service, dep_container_name, allocator = allocator),
			}
		}

		rec := recs[idx]
		c_status := strings.clone(rec.status, allocator)
		c_pid := rec.pid
		c_exit := rec.exit_code
		c_hc_active := healthcheck_is_active(rec.healthcheck)
		c_health_status := strings.clone(rec.health.status, allocator)
		destroy_container_records(recs, allocator)
		defer delete(c_status, allocator)
		defer delete(c_health_status, allocator)

		if c_status == "exited" {
			return Compose_Dep_Wait_Result{
				status    = .Exited,
				exit_code = c_exit,
				err_msg   = fmt.aprintf("dependency service '%s' exited unexpectedly (exit code %d) while waiting to become healthy", dep_service, c_exit, allocator = allocator),
			}
		}
		if !eff_alive(c_pid) {
			return Compose_Dep_Wait_Result{
				status  = .Exited,
				err_msg = fmt.aprintf("dependency service '%s' died unexpectedly while waiting to become healthy", dep_service, allocator = allocator),
			}
		}
		if !c_hc_active && len(c_health_status) == 0 {
			return Compose_Dep_Wait_Result{
				status  = .No_Healthcheck,
				err_msg = fmt.aprintf("dependency service '%s' is required to be healthy (condition: service_healthy), but has no healthcheck configured", dep_service, allocator = allocator),
			}
		}
		if c_health_status == "healthy" {
			if print_progress && printed_waiting {
				fmt.eprintf("Dependency '%s' (%s) is healthy.\n", dep_service, dep_container_name)
			}
			return Compose_Dep_Wait_Result{status = .Ready}
		}
		if c_health_status == "unhealthy" {
			return Compose_Dep_Wait_Result{
				status  = .Unhealthy,
				err_msg = fmt.aprintf("dependency service '%s' (container '%s') became unhealthy", dep_service, dep_container_name, allocator = allocator),
			}
		}

		if print_progress && !printed_waiting {
			fmt.eprintf("Waiting for dependency '%s' (%s) to become healthy...\n", dep_service, dep_container_name)
			printed_waiting = true
		}
		if !compose_wait_sleep(poll_interval, stop_flag) {
			return Compose_Dep_Wait_Result{
				status  = .Interrupted,
				err_msg = fmt.aprintf("interrupted while waiting for dependency '%s' to become healthy", dep_service, allocator = allocator),
			}
		}
	}
}

compose_wait_for_service_completed_in_dir :: proc(
	containers_dir: string,
	dep_service: string,
	dep_container_name: string,
	alive_fn: PID_Alive_Fn = nil,
	stop_flag: ^bool = nil,
	poll_interval := 100 * time.Millisecond,
	print_progress := true,
	allocator := context.allocator,
) -> Compose_Dep_Wait_Result {
	eff_alive: PID_Alive_Fn = alive_fn if alive_fn != nil else is_pid_alive
	printed_waiting := false

	for {
		if stop_flag != nil && sync.atomic_load(stop_flag) {
			return Compose_Dep_Wait_Result{
				status  = .Interrupted,
				err_msg = fmt.aprintf("interrupted while waiting for dependency '%s' to complete", dep_service, allocator = allocator),
			}
		}

		recs := list_all_containers_with(containers_dir, eff_alive, allocator)
		idx, st := resolve_container_target(recs, dep_container_name)
		if st != .Found {
			destroy_container_records(recs, allocator)
			return Compose_Dep_Wait_Result{
				status  = .Not_Found,
				err_msg = fmt.aprintf("dependency service '%s' (container '%s') not found", dep_service, dep_container_name, allocator = allocator),
			}
		}

		rec := recs[idx]
		c_status := strings.clone(rec.status, allocator)
		c_pid := rec.pid
		c_exit := rec.exit_code
		destroy_container_records(recs, allocator)
		defer delete(c_status, allocator)

		if c_status == "exited" {
			if c_exit == 0 {
				if print_progress && printed_waiting {
					fmt.eprintf("Dependency '%s' (%s) completed successfully.\n", dep_service, dep_container_name)
				}
				return Compose_Dep_Wait_Result{status = .Ready}
			}
			return Compose_Dep_Wait_Result{
				status    = .Failed_Exit,
				exit_code = c_exit,
				err_msg   = fmt.aprintf("dependency service '%s' exited with code %d (expected 0)", dep_service, c_exit, allocator = allocator),
			}
		}
		if !eff_alive(c_pid) {
			return Compose_Dep_Wait_Result{
				status    = .Failed_Exit,
				exit_code = 1,
				err_msg   = fmt.aprintf("dependency service '%s' terminated unexpectedly while waiting for completion", dep_service, allocator = allocator),
			}
		}

		if print_progress && !printed_waiting {
			fmt.eprintf("Waiting for dependency '%s' (%s) to complete...\n", dep_service, dep_container_name)
			printed_waiting = true
		}
		if !compose_wait_sleep(poll_interval, stop_flag) {
			return Compose_Dep_Wait_Result{
				status  = .Interrupted,
				err_msg = fmt.aprintf("interrupted while waiting for dependency '%s' to complete", dep_service, allocator = allocator),
			}
		}
	}
}

@(private = "file")
cmd_compose_up :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_up_args(gopts.sub_args, context.allocator)
	defer delete(opts.services)
	if !ok {
		fmt.eprintf("error: invalid compose up option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose up [-d|--detach] [--build] [--force-recreate] [--no-deps] [--remove-orphans] [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose up [-d|--detach] [--build] [--force-recreate] [--no-deps] [--remove-orphans] [services...]")
		fmt.println("Create and start containers for services defined in Compose files.")
		return 0
	}

	proj, perr, pok := load_compose_project(
		gopts.files[:],
		gopts.env_files[:],
		gopts.project_name,
		gopts.project_dir,
		cwd,
		os.lookup_env,
		context.allocator,
	)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	if !pok {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	active_profiles := collect_active_profiles(gopts.profiles[:], context.allocator)
	defer destroy_compose_string_list(&active_profiles, context.allocator)

	order, oerr, ook := compose_resolve_service_order(&proj, opts.services[:], active_profiles[:], opts.no_deps, context.allocator)
	defer delete(order)
	defer delete(oerr)
	if !ook {
		fmt.eprintf("error: %s\n", oerr)
		return 1
	}
	if len(order) == 0 {
		fmt.eprintln("error: no services selected to start")
		return 1
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)
	exe_path := resolve_self_exe_path(context.allocator)
	defer delete(exe_path)

	caps := probe_compose_runtime_capabilities(exe_path)

	// 1. Ensure declared non-external volumes exist.
	tracked_vols := make([dynamic]Compose_Tracked_Resource, 0, len(proj.volumes))
	defer {
		for v in tracked_vols {
			delete(v.key)
			delete(v.name)
		}
		delete(tracked_vols)
	}
	for vdef in proj.volumes {
		if !vdef.external {
			mp, verr, vok := ensure_named_volume(vdir, vdef.resolved_name, context.allocator)
			delete(mp)
			if !vok {
				fmt.eprintf("error: %s\n", verr)
				delete(verr)
				return 1
			}
		}
		append(&tracked_vols, Compose_Tracked_Resource{
			key      = strings.clone(vdef.key),
			name     = strings.clone(vdef.resolved_name),
			external = vdef.external,
		})
	}

	// 2. Ensure declared non-external networks exist (including project default network).
	tracked_nets := make([dynamic]Compose_Tracked_Resource, 0, len(proj.networks) + 1)
	defer {
		for n in tracked_nets {
			delete(n.key)
			delete(n.name)
		}
		delete(tracked_nets)
	}
	saw_default := false
	for ndef in proj.networks {
		if ndef.key == "default" do saw_default = true
		if !ndef.external && caps.network_cli {
			_ = ensure_compose_network(exe_path, ndef.resolved_name, ndef.driver)
		}
		append(&tracked_nets, Compose_Tracked_Resource{
			key      = strings.clone(ndef.key),
			name     = strings.clone(ndef.resolved_name),
			external = ndef.external,
		})
	}
	if proj.uses_default_network && !saw_default {
		if !proj.default_network_external && caps.network_cli {
			_ = ensure_compose_network(exe_path, proj.default_network_name, "bridge")
		}
		append(&tracked_nets, Compose_Tracked_Resource{
			key      = strings.clone("default"),
			name     = strings.clone(proj.default_network_name),
			external = proj.default_network_external,
		})
	}

	// Load previous project state (if any) for orphan removal & preserving untouched services.
	prev_state, has_prev := load_compose_project_state(compose_dir, proj.name, context.allocator)
	defer if has_prev do destroy_compose_project_state(&prev_state, context.allocator)

	// 3. Build & start services in topological order.
	started_services := make([dynamic]Compose_Tracked_Service, 0, len(order))
	defer {
		for &s in started_services do destroy_compose_tracked_service(&s, context.allocator)
		delete(started_services)
	}
	failed_tracked := make([dynamic]Compose_Tracked_Service, 0, len(order))
	defer {
		for &s in failed_tracked do destroy_compose_tracked_service(&s, context.allocator)
		delete(failed_tracked)
	}
	failed_services := make([dynamic]string, 0, len(order))
	defer delete(failed_services)

	warnings := make([dynamic]string, 0, 4)
	defer {
		for w in warnings do delete(w)
		delete(warnings)
	}

	for idx in order {
		svc := &proj.services[idx]

		// Respect dependency completion conditions before starting this service.
		if !opts.no_deps {
			if failed_dep, has_failed_dep := compose_find_failed_dependency(svc, failed_services[:]); has_failed_dep {
				fmt.eprintf("error: skipping service '%s' because dependency '%s' failed to start\n", svc.name, failed_dep)
				append(&failed_services, svc.name)
				continue
			}
			dep_wait_failed := false
			need_wait := false
			for dep in svc.depends_on {
				if dep.condition == "service_healthy" || dep.condition == "service_completed_successfully" {
					need_wait = true
					break
				}
			}
			if need_wait {
				sync.atomic_store(&g_compose_signal_stop, false)
				posix.signal(.SIGINT, on_compose_signal)
				posix.signal(.SIGTERM, on_compose_signal)
				defer {
					posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
					posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
				}
				for dep in svc.depends_on {
					if dep.condition == "service_healthy" {
						dep_svc, has_dep := compose_find_service(&proj, dep.service)
						if !has_dep {
							continue
						}
						dep_cname := compose_service_container_name(&proj, dep_svc, context.allocator)
						defer delete(dep_cname)
						wres := compose_wait_for_service_healthy_in_dir(cdir, dep.service, dep_cname, is_pid_alive, &g_compose_signal_stop, 100 * time.Millisecond, true, context.allocator)
						defer destroy_compose_dep_wait_result(&wres, context.allocator)
						if wres.status != .Ready {
							fmt.eprintf("error: %s\n", wres.err_msg)
							if wres.status == .Interrupted {
								return 130
							}
							dep_wait_failed = true
							break
						}
					} else if dep.condition == "service_completed_successfully" {
						dep_svc, has_dep := compose_find_service(&proj, dep.service)
						if !has_dep {
							continue
						}
						dep_cname := compose_service_container_name(&proj, dep_svc, context.allocator)
						defer delete(dep_cname)
						wres := compose_wait_for_service_completed_in_dir(cdir, dep.service, dep_cname, is_pid_alive, &g_compose_signal_stop, 100 * time.Millisecond, true, context.allocator)
						defer destroy_compose_dep_wait_result(&wres, context.allocator)
						if wres.status != .Ready {
							fmt.eprintf("error: %s\n", wres.err_msg)
							if wres.status == .Interrupted {
								return 130
							}
							dep_wait_failed = true
							break
						}
					}
				}
			}
			if dep_wait_failed {
				append(&failed_services, svc.name)
				continue
			}
		}

		img_name := compose_service_image_name(&proj, svc, context.allocator)
		defer delete(img_name)

		if svc.build.has_build {
			need_build := opts.build || !compose_image_exists_locally(env, img_name)
			if need_build {
				bcode := compose_build_one_service(exe_path, caps, &proj, svc, false, nil)
				if bcode != 0 {
					fmt.eprintf("error: failed to build service '%s' (exit %d)\n", svc.name, bcode)
					append(&failed_services, svc.name)
					continue
				}
			}
		}

		cname := compose_service_container_name(&proj, svc, context.allocator)
		defer delete(cname)

		// Check if container already exists
		recs := list_all_containers(cdir, context.allocator)
		existing_idx, existing_st := resolve_container_target(recs, cname)
		existing_found := existing_st == .Found && recs[existing_idx].name == cname
		existing_running := existing_found && recs[existing_idx].status != "exited" && is_pid_alive(recs[existing_idx].pid)
		existing_id := strings.clone(recs[existing_idx].id) if existing_found else strings.clone("")
		destroy_container_records(recs, context.allocator)
		defer delete(existing_id)

		final_id := ""
		if existing_found && !opts.force_recreate && !opts.build {
			if existing_running {
				fmt.printf("Container %s  Running\n", cname)
				final_id = strings.clone(existing_id)
			} else {
				fmt.printf("Container %s  Starting\n", cname)
				scode := cmd_start([]string{cname})
				if scode != 0 {
					append(&failed_services, svc.name)
					append(&failed_tracked, Compose_Tracked_Service{
						service        = strings.clone(svc.name),
						container_name = strings.clone(cname),
						container_id   = strings.clone(existing_id),
						image          = strings.clone(img_name),
						labels         = build_compose_service_labels(&proj, svc, context.allocator),
					})
					continue
				}
				fmt.printf("Container %s  Started\n", cname)
				final_id = strings.clone(existing_id)
			}
		} else {
			if existing_found {
				if existing_running {
					stop_o, _ := stop_containers_in_dir(cdir, []string{cname}, opts.timeout_seconds, context.allocator)
					destroy_signal_outcomes(stop_o, context.allocator)
				}
				rm_o, _ := rm_containers_in_dir(cdir, []string{cname}, true, context.allocator)
				destroy_signal_outcomes(rm_o, context.allocator)
			}

			run_args, rerr, rok := build_service_run_args(&proj, svc, caps, &warnings, context.allocator)
			defer destroy_compose_string_list(&run_args, context.allocator)
			defer delete(rerr)
			if !rok {
				fmt.eprintf("error: %s\n", rerr)
				append(&failed_services, svc.name)
				continue
			}

			fmt.printf("Container %s  Starting\n", cname)
			rcode, out_s, err_s, exec_ok := run_dokar_captured(exe_path, "run", run_args[:], context.allocator)
			defer delete(out_s)
			defer delete(err_s)
			if !exec_ok || rcode != 0 {
				if len(err_s) > 0 {
					_, _ = os.write(os.stderr, transmute([]u8)err_s)
				}
				fmt.eprintf("error: failed to start service '%s' (container '%s', exit %d)\n", svc.name, cname, rcode)
				append(&failed_services, svc.name)
				post_recs := list_all_containers(cdir, context.allocator)
				post_idx, post_st := resolve_container_target(post_recs, cname)
				if post_st == .Found && post_recs[post_idx].name == cname {
					append(&failed_tracked, Compose_Tracked_Service{
						service        = strings.clone(svc.name),
						container_name = strings.clone(cname),
						container_id   = strings.clone(post_recs[post_idx].id),
						image          = strings.clone(img_name),
						labels         = build_compose_service_labels(&proj, svc, context.allocator),
					})
				}
				destroy_container_records(post_recs, context.allocator)
				continue
			}
			cid := strings.trim_space(out_s)
			if nl := strings.last_index_byte(cid, '\n'); nl >= 0 {
				cid = strings.trim_space(cid[nl + 1:])
			}
			final_id = strings.clone(cid)
			fmt.printf("Container %s  Started\n", cname)
		}

		append(&started_services, Compose_Tracked_Service{
			service        = strings.clone(svc.name),
			container_name = strings.clone(cname),
			container_id   = final_id,
			image          = strings.clone(img_name),
			labels         = build_compose_service_labels(&proj, svc, context.allocator),
		})
	}

	for w in warnings {
		fmt.eprintf("warning: %s\n", w)
	}

	// 4. Handle --remove-orphans if previous state tracked services no longer in compose file.
	if opts.remove_orphans && has_prev {
		for ps in prev_state.services {
			if _, still_exists := compose_find_service(&proj, ps.service); !still_exists {
				stop_o, _ := stop_containers_in_dir(cdir, []string{ps.container_name}, opts.timeout_seconds, context.allocator)
				destroy_signal_outcomes(stop_o, context.allocator)
				rm_o, _ := rm_containers_in_dir(cdir, []string{ps.container_name}, true, context.allocator)
				destroy_signal_outcomes(rm_o, context.allocator)
				fmt.printf("Container %s  Removed (orphan)\n", ps.container_name)
			}
		}
	}

	// 5. Persist merged project state under $DOKAR_HOME/compose/<project>/project.json.
	all_tracked := make([dynamic]Compose_Tracked_Service, 0, len(started_services) + len(failed_tracked) + (len(prev_state.services) if has_prev else 0))
	defer {
		for &s in all_tracked do destroy_compose_tracked_service(&s, context.allocator)
		delete(all_tracked)
	}
	for ss in started_services {
		lcopy := make([]string, len(ss.labels))
		for l, j in ss.labels do lcopy[j] = strings.clone(l)
		append(&all_tracked, Compose_Tracked_Service{
			service        = strings.clone(ss.service),
			container_name = strings.clone(ss.container_name),
			container_id   = strings.clone(ss.container_id),
			image          = strings.clone(ss.image),
			labels         = lcopy,
		})
	}
	for fs in failed_tracked {
		lcopy := make([]string, len(fs.labels))
		for l, j in fs.labels do lcopy[j] = strings.clone(l)
		append(&all_tracked, Compose_Tracked_Service{
			service        = strings.clone(fs.service),
			container_name = strings.clone(fs.container_name),
			container_id   = strings.clone(fs.container_id),
			image          = strings.clone(fs.image),
			labels         = lcopy,
		})
	}
	if has_prev {
		for ps in prev_state.services {
			if opts.remove_orphans {
				if _, still_exists := compose_find_service(&proj, ps.service); !still_exists {
					continue
				}
			}
			already := false
			for cur in all_tracked {
				if cur.service == ps.service {
					already = true
					break
				}
			}
			if !already {
				lcopy := make([]string, len(ps.labels))
				for l, j in ps.labels do lcopy[j] = strings.clone(l)
				append(&all_tracked, Compose_Tracked_Service{
					service        = strings.clone(ps.service),
					container_name = strings.clone(ps.container_name),
					container_id   = strings.clone(ps.container_id),
					image          = strings.clone(ps.image),
					labels         = lcopy,
				})
			}
		}
	}

	state := Compose_Project_State{
		name          = proj.name,
		project_dir   = proj.project_dir,
		compose_files = proj.compose_files[:],
		updated_unix  = time.now()._nsec / 1_000_000_000,
		networks      = tracked_nets[:],
		volumes       = tracked_vols[:],
		services      = all_tracked[:],
	}
	if serr, sok := save_compose_project_state(compose_dir, state, context.allocator); !sok {
		fmt.eprintf("warning: %s\n", serr)
		delete(serr)
	}

	if len(failed_services) > 0 {
		failed_list := strings.join(failed_services[:], ", ", context.allocator)
		defer delete(failed_list)
		fmt.eprintf("error: %d service(s) failed to start: %s\n", len(failed_services), failed_list)
	}

	if opts.detach {
		return 1 if len(failed_services) > 0 else 0
	}
	if len(started_services) == 0 {
		return 1 if len(failed_services) > 0 else 0
	}

	// 6. Foreground mode: stream color-prefixed multiplexed logs and stop cleanly on Ctrl-C.
	fmt.println("Attaching to services (Ctrl-C to stop)...")
	interrupted := compose_stream_logs(cdir, started_services[:], true, true, 0, opts.no_color)
	if interrupted {
		fmt.println("\nGracefully stopping...")
		rev_targets := make([]string, len(started_services))
		defer delete(rev_targets)
		for i := 0; i < len(started_services); i += 1 {
			rev_targets[i] = started_services[len(started_services) - 1 - i].container_name
		}
		stop_o, _ := stop_containers_in_dir(cdir, rev_targets, opts.timeout_seconds, context.allocator)
		for o in stop_o {
			if o.ok {
				fmt.printf("Container %s  Stopped\n", o.target)
			}
		}
		destroy_signal_outcomes(stop_o, context.allocator)
	}
	return 1 if len(failed_services) > 0 else 0
}

@(private)
compose_find_failed_dependency :: proc(svc: ^Compose_Service, failed_names: []string) -> (dep_name: string, found: bool) {
	for dep in svc.depends_on {
		for fn in failed_names {
			if fn == dep.service {
				return dep.service, true
			}
		}
	}
	return "", false
}

@(private = "file")
cmd_compose_down :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_down_args(gopts.sub_args)
	if !ok {
		fmt.eprintf("error: invalid compose down option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose down [-v|--volumes] [--remove-orphans] [-t|--timeout N]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose down [-v|--volumes] [--remove-orphans] [-t|--timeout N]")
		fmt.println("Stop and remove containers, networks, and optionally volumes created by compose up.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(
		gopts.files[:],
		gopts.env_files[:],
		gopts.project_name,
		gopts.project_dir,
		cwd,
		os.lookup_env,
		context.allocator,
	)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)
	exe_path := resolve_self_exe_path(context.allocator)
	defer delete(exe_path)

	proj_name := ""
	owns_pname := false
	if has_proj {
		proj_name = proj.name
	} else if len(gopts.project_name) > 0 {
		proj_name = sanitize_compose_project_name(gopts.project_name, context.allocator)
		owns_pname = true
	} else {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}
	defer if owns_pname do delete(proj_name)

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(
		&proj if has_proj else nil,
		has_proj,
		&saved if has_saved else nil,
		has_saved,
		nil,
		context.allocator,
	)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok {
		fmt.eprintf("error: %s\n", terr)
		return 1
	}

	// Stop and remove project containers in reverse order.
	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	for i := len(tracked) - 1; i >= 0; i -= 1 {
		t := tracked[i]
		key := t.container_id if len(t.container_id) > 0 else t.container_name
		ridx, st := resolve_container_target(recs, key)
		if st != .Found && len(t.container_name) > 0 && key != t.container_name {
			ridx, st = resolve_container_target(recs, t.container_name)
		}
		if st != .Found {
			continue
		}
		rec := recs[ridx]
		if rec.status != "exited" && is_pid_alive(rec.pid) {
			stop_o, _ := stop_containers_in_dir(cdir, []string{rec.id}, opts.timeout_seconds, context.allocator)
			destroy_signal_outcomes(stop_o, context.allocator)
			fmt.printf("Container %s  Stopped\n", rec.name)
		}
		rm_o, _ := rm_containers_in_dir(cdir, []string{rec.id}, true, context.allocator)
		if len(rm_o) > 0 && rm_o[0].ok {
			fmt.printf("Container %s  Removed\n", rec.name)
		}
		destroy_signal_outcomes(rm_o, context.allocator)
	}

	// Remove project non-external networks if network CLI is available.
	caps := probe_compose_runtime_capabilities(exe_path)
	if caps.network_cli {
		removed_nets := make([dynamic]string, 0, 4)
		defer {
			for rn in removed_nets do delete(rn)
			delete(removed_nets)
		}
		try_rm_net :: proc(exe_path: string, name: string, external: bool, seen: ^[dynamic]string) {
			if external || len(name) == 0 do return
			for s in seen^ {
				if s == name do return
			}
			append(seen, strings.clone(name))
			remove_compose_network(exe_path, name)
		}
		if has_saved {
			for n in saved.networks {
				try_rm_net(exe_path, n.name, n.external, &removed_nets)
			}
		}
		if has_proj {
			for n in proj.networks {
				try_rm_net(exe_path, n.resolved_name, n.external, &removed_nets)
			}
			if proj.uses_default_network {
				try_rm_net(exe_path, proj.default_network_name, proj.default_network_external, &removed_nets)
			}
		}
	}

	// Optionally remove non-external project volumes with -v / --volumes.
	if opts.volumes {
		vol_names := make([dynamic]string, 0, 4)
		defer {
			for vn in vol_names do delete(vn)
			delete(vol_names)
		}
		add_vol :: proc(name: string, external: bool, list: ^[dynamic]string) {
			if external || len(name) == 0 do return
			for s in list^ {
				if s == name do return
			}
			append(list, strings.clone(name))
		}
		if has_saved {
			for v in saved.volumes {
				add_vol(v.name, v.external, &vol_names)
			}
		}
		if has_proj {
			for v in proj.volumes {
				add_vol(v.resolved_name, v.external, &vol_names)
			}
		}
		if len(vol_names) > 0 {
			v_outcomes, _ := remove_volumes_in_dir(vdir, cdir, vol_names[:], true, is_pid_alive, context.allocator)
			for vo in v_outcomes {
				if vo.removed {
					fmt.printf("Volume %s  Removed\n", vo.name)
				}
			}
			destroy_volume_rm_outcomes(v_outcomes, context.allocator)
		}
	}

	delete_compose_project_state(compose_dir, proj_name, context.allocator)
	return 0
}

@(private = "file")
cmd_compose_ps :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_ps_args(gopts.sub_args, context.allocator)
	defer delete(opts.services)
	if !ok {
		fmt.eprintf("error: invalid compose ps option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose ps [-q|--quiet] [-a|--all] [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose ps [-q|--quiet] [-a|--all] [services...]")
		fmt.println("List containers belonging to the Compose project.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(
		gopts.files[:],
		gopts.env_files[:],
		gopts.project_name,
		gopts.project_dir,
		cwd,
		os.lookup_env,
		context.allocator,
	)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	proj_name := ""
	owns_pname := false
	if has_proj {
		proj_name = proj.name
	} else if len(gopts.project_name) > 0 {
		proj_name = sanitize_compose_project_name(gopts.project_name, context.allocator)
		owns_pname = true
	} else {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}
	defer if owns_pname do delete(proj_name)

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(
		&proj if has_proj else nil,
		has_proj,
		&saved if has_saved else nil,
		has_saved,
		opts.services[:],
		context.allocator,
	)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok {
		fmt.eprintf("error: %s\n", terr)
		return 1
	}

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	if !opts.quiet {
		fmt.println("NAME                 IMAGE                SERVICE          STATUS          PORTS")
	}
	for t in tracked {
		key := t.container_id if len(t.container_id) > 0 else t.container_name
		ridx, st := resolve_container_target(recs, key)
		if st != .Found && len(t.container_name) > 0 && key != t.container_name {
			ridx, st = resolve_container_target(recs, t.container_name)
		}
		if st != .Found {
			continue
		}
		rec := recs[ridx]
		running := rec.status != "exited" && is_pid_alive(rec.pid)
		if !opts.all && !running {
			continue
		}
		if opts.quiet {
			fmt.println(rec.id)
			continue
		}
		status_str := "running" if running else fmt.tprintf("exited (%d)", rec.exit_code)
		ports_str := strings.join(rec.ports, ", ", context.temp_allocator) if len(rec.ports) > 0 else ""
		fmt.printf("%-20s %-20s %-16s %-15s %s\n", rec.name, rec.image, t.service, status_str, ports_str)
	}
	return 0
}

@(private = "file")
cmd_compose_logs :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_logs_args(gopts.sub_args, context.allocator)
	defer delete(opts.services)
	if !ok {
		fmt.eprintf("error: invalid compose logs option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose logs [-f|--follow] [--tail N|all] [-n N] [--no-color] [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose logs [-f|--follow] [--tail N|all] [-n N] [--no-color] [services...]")
		fmt.println("View output from Compose project containers.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(
		gopts.files[:],
		gopts.env_files[:],
		gopts.project_name,
		gopts.project_dir,
		cwd,
		os.lookup_env,
		context.allocator,
	)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	proj_name := ""
	owns_pname := false
	if has_proj {
		proj_name = proj.name
	} else if len(gopts.project_name) > 0 {
		proj_name = sanitize_compose_project_name(gopts.project_name, context.allocator)
		owns_pname = true
	} else {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}
	defer if owns_pname do delete(proj_name)

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(
		&proj if has_proj else nil,
		has_proj,
		&saved if has_saved else nil,
		has_saved,
		opts.services[:],
		context.allocator,
	)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok {
		fmt.eprintf("error: %s\n", terr)
		return 1
	}

	_ = compose_stream_logs(cdir, tracked[:], opts.follow, opts.tail_all, opts.tail_lines, opts.no_color)
	return 0
}

@(private = "file")
cmd_compose_exec :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_exec_args(gopts.sub_args, context.allocator)
	defer {
		delete(opts.envs)
		delete(opts.env_files)
	}
	if !ok {
		fmt.eprintf("error: %s\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose exec [-T] [-i] [-t] [-d] [-u user] [-w dir] [-e K=V] [--env-file path] <service> <cmd...>")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose exec [-T] [-i] [-t] [-d] [-u user] [-w dir] [-e K=V] [--env-file path] <service> <cmd...>")
		fmt.println("Execute a command in a running Compose service container.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(
		gopts.files[:],
		gopts.env_files[:],
		gopts.project_name,
		gopts.project_dir,
		cwd,
		os.lookup_env,
		context.allocator,
	)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	proj_name := ""
	owns_pname := false
	if has_proj {
		proj_name = proj.name
	} else if len(gopts.project_name) > 0 {
		proj_name = sanitize_compose_project_name(gopts.project_name, context.allocator)
		owns_pname = true
	} else {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}
	defer if owns_pname do delete(proj_name)

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(
		&proj if has_proj else nil,
		has_proj,
		&saved if has_saved else nil,
		has_saved,
		[]string{opts.service},
		context.allocator,
	)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok || len(tracked) == 0 {
		if len(terr) > 0 {
			fmt.eprintf("error: %s\n", terr)
		} else {
			fmt.eprintf("error: no container found for service '%s'\n", opts.service)
		}
		return 1
	}

	target_container := tracked[0].container_name

	exec_args := make([dynamic]string, 0, len(opts.command) + len(opts.envs) * 2 + 12)
	defer delete(exec_args)

	if opts.detach {
		append(&exec_args, "-d")
	}
	if opts.interactive {
		append(&exec_args, "-i")
	}
	use_tty := !opts.no_tty && !opts.detach && (opts.tty || (!opts.has_tty && bool(posix.isatty(posix.STDIN_FILENO))))
	if use_tty {
		append(&exec_args, "-t")
		if !opts.interactive {
			append(&exec_args, "-i")
		}
	}
	if len(opts.user) > 0 {
		append(&exec_args, "-u", opts.user)
	}
	if len(opts.workdir) > 0 {
		append(&exec_args, "-w", opts.workdir)
	}
	for e in opts.envs {
		append(&exec_args, "-e", e)
	}
	for ef in opts.env_files {
		append(&exec_args, "--env-file", ef)
	}
	append(&exec_args, target_container, "--")
	for c in opts.command {
		append(&exec_args, c)
	}

	return cmd_exec(exec_args[:])
}

@(private = "file")
cmd_compose_stop :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_lifecycle_args(gopts.sub_args, true, false, context.allocator)
	defer delete(opts.services)
	if !ok {
		fmt.eprintf("error: invalid compose stop option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose stop [-t|--timeout N] [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose stop [-t|--timeout N] [services...]")
		fmt.println("Stop running Compose service containers without removing them.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	proj_name := proj.name if has_proj else (sanitize_compose_project_name(gopts.project_name, context.allocator) if len(gopts.project_name) > 0 else "")
	defer if !has_proj && len(proj_name) > 0 do delete(proj_name)
	if len(proj_name) == 0 {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(&proj if has_proj else nil, has_proj, &saved if has_saved else nil, has_saved, opts.services[:], context.allocator)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok {
		fmt.eprintf("error: %s\n", terr)
		return 1
	}

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	targets := make([dynamic]string, 0, len(tracked))
	defer delete(targets)
	for i := len(tracked) - 1; i >= 0; i -= 1 {
		t := tracked[i]
		if ridx, st := resolve_container_target(recs, t.container_name); st == .Found {
			if recs[ridx].status != "exited" && is_pid_alive(recs[ridx].pid) {
				append(&targets, t.container_name)
			}
		}
	}
	if len(targets) == 0 {
		return 0
	}
	outcomes, code := stop_containers_in_dir(cdir, targets[:], opts.timeout_seconds, context.allocator)
	defer destroy_signal_outcomes(outcomes, context.allocator)
	for o in outcomes {
		if o.ok {
			fmt.printf("Container %s  Stopped\n", o.target)
		} else {
			fmt.eprintf("error: %s\n", o.err_msg)
		}
	}
	return code
}

@(private = "file")
cmd_compose_start :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_lifecycle_args(gopts.sub_args, false, false, context.allocator)
	defer delete(opts.services)
	if !ok {
		fmt.eprintf("error: invalid compose start option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose start [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose start [services...]")
		fmt.println("Start existing stopped Compose service containers.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	proj_name := proj.name if has_proj else (sanitize_compose_project_name(gopts.project_name, context.allocator) if len(gopts.project_name) > 0 else "")
	defer if !has_proj && len(proj_name) > 0 do delete(proj_name)
	if len(proj_name) == 0 {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(&proj if has_proj else nil, has_proj, &saved if has_saved else nil, has_saved, opts.services[:], context.allocator)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok {
		fmt.eprintf("error: %s\n", terr)
		return 1
	}

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	had_err := false
	for t in tracked {
		ridx, st := resolve_container_target(recs, t.container_name)
		if st != .Found {
			fmt.eprintf("error: container '%s' for service '%s' does not exist (run 'dokar compose up' first)\n", t.container_name, t.service)
			had_err = true
			continue
		}
		if recs[ridx].status != "exited" && is_pid_alive(recs[ridx].pid) {
			fmt.printf("Container %s  Running\n", t.container_name)
			continue
		}
		if cmd_start([]string{t.container_name}) != 0 {
			had_err = true
		} else {
			fmt.printf("Container %s  Started\n", t.container_name)
		}
	}
	return 1 if had_err else 0
}

@(private = "file")
cmd_compose_restart :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_lifecycle_args(gopts.sub_args, true, false, context.allocator)
	defer delete(opts.services)
	if !ok {
		fmt.eprintf("error: invalid compose restart option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose restart [-t|--timeout N] [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose restart [-t|--timeout N] [services...]")
		fmt.println("Restart Compose service containers.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	proj_name := proj.name if has_proj else (sanitize_compose_project_name(gopts.project_name, context.allocator) if len(gopts.project_name) > 0 else "")
	defer if !has_proj && len(proj_name) > 0 do delete(proj_name)
	if len(proj_name) == 0 {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(&proj if has_proj else nil, has_proj, &saved if has_saved else nil, has_saved, opts.services[:], context.allocator)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok {
		fmt.eprintf("error: %s\n", terr)
		return 1
	}

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	timeout_str := fmt.aprintf("%d", opts.timeout_seconds)
	defer delete(timeout_str)

	had_err := false
	for t in tracked {
		if _, st := resolve_container_target(recs, t.container_name); st != .Found {
			continue
		}
		if cmd_restart([]string{"-t", timeout_str, t.container_name}) != 0 {
			had_err = true
		} else {
			fmt.printf("Container %s  Restarted\n", t.container_name)
		}
	}
	return 1 if had_err else 0
}

@(private = "file")
cmd_compose_rm :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_lifecycle_args(gopts.sub_args, false, true, context.allocator)
	defer delete(opts.services)
	if !ok {
		fmt.eprintf("error: invalid compose rm option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose rm [-f|--force] [-s|--stop] [-v|--volumes] [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose rm [-f|--force] [-s|--stop] [-v|--volumes] [services...]")
		fmt.println("Remove stopped Compose service containers.")
		return 0
	}

	proj, perr, has_proj := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer if has_proj do destroy_compose_project(&proj, context.allocator)
	defer delete(perr)

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	proj_name := proj.name if has_proj else (sanitize_compose_project_name(gopts.project_name, context.allocator) if len(gopts.project_name) > 0 else "")
	defer if !has_proj && len(proj_name) > 0 do delete(proj_name)
	if len(proj_name) == 0 {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	saved, has_saved := load_compose_project_state(compose_dir, proj_name, context.allocator)
	defer if has_saved do destroy_compose_project_state(&saved, context.allocator)

	tracked, terr, tok := resolve_tracked_services_for_project(&proj if has_proj else nil, has_proj, &saved if has_saved else nil, has_saved, opts.services[:], context.allocator)
	defer {
		for &t in tracked do destroy_compose_tracked_service(&t, context.allocator)
		delete(tracked)
	}
	defer delete(terr)
	if !tok {
		fmt.eprintf("error: %s\n", terr)
		return 1
	}

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	had_err := false
	for t in tracked {
		ridx, st := resolve_container_target(recs, t.container_name)
		if st != .Found {
			continue
		}
		rec := recs[ridx]
		running := rec.status != "exited" && is_pid_alive(rec.pid)
		if running && opts.stop {
			stop_o, _ := stop_containers_in_dir(cdir, []string{rec.id}, 10, context.allocator)
			destroy_signal_outcomes(stop_o, context.allocator)
			fmt.printf("Container %s  Stopped\n", rec.name)
		}
		rm_o, rcode := rm_containers_in_dir(cdir, []string{rec.id}, opts.force || opts.stop, context.allocator)
		if rcode != 0 {
			had_err = true
			for o in rm_o {
				if !o.ok do fmt.eprintf("error: %s\n", o.err_msg)
			}
		} else {
			fmt.printf("Container %s  Removed\n", rec.name)
		}
		destroy_signal_outcomes(rm_o, context.allocator)
	}
	return 1 if had_err else 0
}

@(private = "file")
cmd_compose_build :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_build_args(gopts.sub_args, context.allocator)
	defer {
		delete(opts.build_args)
		delete(opts.services)
	}
	if !ok {
		fmt.eprintf("error: invalid compose build option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose build [--no-cache] [--build-arg K=V] [services...]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose build [--no-cache] [--build-arg K=V] [services...]")
		fmt.println("Build or rebuild images for Compose services with a 'build' section.")
		return 0
	}

	proj, perr, pok := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	if !pok {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	active_profiles := collect_active_profiles(gopts.profiles[:], context.allocator)
	defer destroy_compose_string_list(&active_profiles, context.allocator)

	order, oerr, ook := compose_resolve_service_order(&proj, opts.services[:], active_profiles[:], true, context.allocator)
	defer delete(order)
	defer delete(oerr)
	if !ook {
		fmt.eprintf("error: %s\n", oerr)
		return 1
	}

	exe_path := resolve_self_exe_path(context.allocator)
	defer delete(exe_path)
	caps := probe_compose_runtime_capabilities(exe_path)

	built_any := false
	for idx in order {
		svc := &proj.services[idx]
		if !svc.build.has_build {
			continue
		}
		built_any = true
		code := compose_build_one_service(exe_path, caps, &proj, svc, opts.no_cache, opts.build_args[:])
		if code != 0 {
			return code
		}
	}
	if !built_any {
		fmt.println("No services with a 'build' configuration to build.")
	}
	return 0
}

@(private = "file")
cmd_compose_config :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_config_args(gopts.sub_args)
	if !ok {
		fmt.eprintf("error: invalid compose config option '%s'\n", opts.err_msg)
		fmt.eprintln("Usage: dokar compose config [--services] [--volumes]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar compose config [--services] [--volumes]")
		fmt.println("Validate and print the resolved Compose configuration.")
		return 0
	}

	proj, perr, pok := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	if !pok {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	if opts.services_only {
		for s in proj.services {
			fmt.println(s.name)
		}
		return 0
	}
	if opts.volumes_only {
		for v in proj.volumes {
			fmt.println(v.key)
		}
		return 0
	}

	rendered := render_compose_config_yaml(&proj, context.allocator)
	defer delete(rendered)
	fmt.print(rendered)
	return 0
}

@(private = "file")
cmd_compose_ls :: proc(gopts: Compose_Global_Options) -> int {
	quiet := false
	for arg in gopts.sub_args {
		switch arg {
		case "-h", "--help":
			fmt.println("Usage: dokar compose ls [-q|--quiet]")
			fmt.println("List tracked Compose projects.")
			return 0
		case "-q", "--quiet":
			quiet = true
		case:
			fmt.eprintf("error: unknown compose ls option '%s'\n", arg)
			return 2
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	compose_dir := resolve_compose_dir(env, context.allocator)
	defer delete(compose_dir)

	states := list_compose_project_states(compose_dir, context.allocator)
	defer destroy_compose_project_states(states, context.allocator)

	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	if !quiet {
		fmt.println("NAME                 STATUS              CONFIG FILES")
	}
	for st in states {
		if quiet {
			fmt.println(st.name)
			continue
		}
		running := 0
		exited := 0
		for s in st.services {
			if ridx, rst := resolve_container_target(recs, s.container_name); rst == .Found {
				if recs[ridx].status != "exited" && is_pid_alive(recs[ridx].pid) {
					running += 1
				} else {
					exited += 1
				}
			}
		}
		status_str := fmt.tprintf("running(%d)", running) if running > 0 else fmt.tprintf("exited(%d)", exited)
		files_str := strings.join(st.compose_files, ",", context.temp_allocator) if len(st.compose_files) > 0 else ""
		fmt.printf("%-20s %-19s %s\n", st.name, status_str, files_str)
	}
	return 0
}

cmd_compose :: proc(args: []string) -> int {
	gopts, ok := parse_compose_global_args(args, context.allocator)
	defer destroy_compose_global_options(&gopts)
	if !ok {
		fmt.eprintf("error: invalid compose option '%s'\n", gopts.err_msg)
		print_compose_usage()
		return 2
	}
	if gopts.show_help || len(gopts.subcommand) == 0 {
		print_compose_usage()
		return 0
	}

	cwd, cwd_err := os.get_working_directory(context.allocator)
	defer if cwd_err == nil do delete(cwd)
	eff_cwd := cwd if cwd_err == nil else "."

	switch gopts.subcommand {
	case "up":
		return cmd_compose_up(gopts, eff_cwd)
	case "down":
		return cmd_compose_down(gopts, eff_cwd)
	case "ps":
		return cmd_compose_ps(gopts, eff_cwd)
	case "logs":
		return cmd_compose_logs(gopts, eff_cwd)
	case "exec":
		return cmd_compose_exec(gopts, eff_cwd)
	case "stop":
		return cmd_compose_stop(gopts, eff_cwd)
	case "start":
		return cmd_compose_start(gopts, eff_cwd)
	case "restart":
		return cmd_compose_restart(gopts, eff_cwd)
	case "rm":
		return cmd_compose_rm(gopts, eff_cwd)
	case "build":
		return cmd_compose_build(gopts, eff_cwd)
	case "config":
		return cmd_compose_config(gopts, eff_cwd)
	case "ls":
		return cmd_compose_ls(gopts)
	case "help":
		print_compose_usage()
		return 0
	case:
		fmt.eprintf("error: unknown compose command '%s'\n\n", gopts.subcommand)
		print_compose_usage()
		return 2
	}
}
