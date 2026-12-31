package dokar

import "core:c"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "oci"

foreign import libsystem_compose "system:System.framework"

@(default_calling_convention = "c")
foreign libsystem_compose {
	sysconf :: proc(name: c.int) -> c.long ---
}

@(private = "file")
COMPOSE_SC_NPROCESSORS_ONLN :: c.int(58)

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

compose_usage_text :: proc() -> string {
	return `Usage: dokar compose [options] <command> [args...]

Manage multi-service container stacks defined in Compose YAML files.

Global options:
  -f, --file <path>              Compose configuration file (repeatable)
  -p, --project-name <name>      Specify an alternate project name
  --env-file <path>              Specify an alternate environment file (repeatable)
  --project-directory <dir>      Specify an alternate working directory
  --profile <name>               Enable a Compose profile (repeatable)
  -h, --help                     Show this help message

Commands:
  up [-d] [--wait] [--wait-timeout N] [--build] [--force-recreate] [--no-deps] [--remove-orphans] [services...]
  down [-v|--volumes] [--remove-orphans] [-t|--timeout N]
  run [--rm] [--build] [-d] [-e K=V] [-v SPEC] [-w dir] [-u user] [--entrypoint cmd] [-p port] [--service-ports] [--use-aliases] [--no-deps] [-T] [-i] [-t] [--name name] [-l K=V] <service> [cmd...]
  ps [-q|--quiet] [-a|--all] [services...]
  logs [-f|--follow] [--tail N|all] [-n N] [--no-color] [services...]
  exec [-T] [-i] [-t] [-d] [-u user] [-w dir] [-e K=V] [--env-file path] <service> <cmd...>
  stop [-t|--timeout N] [services...]
  start [services...]
  restart [-t|--timeout N] [services...]
  rm [-f|--force] [-s|--stop] [-v|--volumes] [services...]
  build [--no-cache] [--parallel|--no-parallel] [--progress <auto|plain|quiet>] [--build-arg K=V] [services...]
  pull [-q|--quiet] [--ignore-pull-failures] [--include-deps] [--policy <always|missing>] [services...]
  config [--format <yaml|json>] [--services] [--volumes] [--profiles]
  ls [-q|--quiet]
  version [--short] [-f|--format <pretty|json>]`
}

COMPOSE_USAGE_TEMPLATE :: `Usage: {PROG} compose [options] <command> [args...]

Manage multi-service container stacks defined in Compose YAML files.

Global options:
  -f, --file <path>              Compose configuration file (repeatable)
  -p, --project-name <name>      Specify an alternate project name
  --env-file <path>              Specify an alternate environment file (repeatable)
  --project-directory <dir>      Specify an alternate working directory
  --profile <name>               Enable a Compose profile (repeatable)
  -h, --help                     Show this help message

Commands:
  up [-d] [--wait] [--wait-timeout N] [--build] [--force-recreate] [--no-deps] [--remove-orphans] [services...]
  down [-v|--volumes] [--remove-orphans] [-t|--timeout N]
  run [--rm] [--build] [-d] [-e K=V] [-v SPEC] [-w dir] [-u user] [--entrypoint cmd] [-p port] [--service-ports] [--use-aliases] [--no-deps] [-T] [-i] [-t] [--name name] [-l K=V] <service> [cmd...]
  ps [-q|--quiet] [-a|--all] [services...]
  logs [-f|--follow] [--tail N|all] [-n N] [--no-color] [services...]
  exec [-T] [-i] [-t] [-d] [-u user] [-w dir] [-e K=V] [--env-file path] <service> <cmd...>
  stop [-t|--timeout N] [services...]
  start [services...]
  restart [-t|--timeout N] [services...]
  rm [-f|--force] [-s|--stop] [-v|--volumes] [services...]
  build [--no-cache] [--parallel|--no-parallel] [--progress <auto|plain|quiet>] [--build-arg K=V] [services...]
  pull [-q|--quiet] [--ignore-pull-failures] [--include-deps] [--policy <always|missing>] [services...]
  config [--format <yaml|json>] [--services] [--volumes] [--profiles]
  ls [-q|--quiet]
  version [--short] [-f|--format <pretty|json>]`

format_compose_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(COMPOSE_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

print_compose_usage :: proc() {
	out := format_compose_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

compose_up_usage_text :: proc() -> string {
	return `Usage: dokar compose up [-d|--detach] [--wait] [--wait-timeout <seconds>] [--build] [--force-recreate] [--no-deps] [--remove-orphans] [-t|--timeout <seconds>] [services...]

Create and start containers for services defined in Compose files.

Options:
  -d, --detach                   Detached mode: Run containers in the background
  --wait                         Wait for services to be running|healthy (implies detached mode)
  --wait-timeout <seconds>       Maximum duration in seconds to wait for services to be running|healthy
  --build                        Build images before starting containers
  --force-recreate               Recreate containers even if their configuration hasn't changed
  --no-recreate                  If containers already exist, don't recreate them
  --no-deps                      Don't start linked services
  --remove-orphans               Remove containers for services not defined in the Compose file
  --no-color                     Produce monochrome output
  -t, --timeout <seconds>        Use this timeout in seconds for container shutdown (default: 10)
  -h, --help                     Show this help message`
}

COMPOSE_UP_USAGE_TEMPLATE :: `Usage: {PROG} compose up [-d|--detach] [--wait] [--wait-timeout <seconds>] [--build] [--force-recreate] [--no-deps] [--remove-orphans] [-t|--timeout <seconds>] [services...]

Create and start containers for services defined in Compose files.

Options:
  -d, --detach                   Detached mode: Run containers in the background
  --wait                         Wait for services to be running|healthy (implies detached mode)
  --wait-timeout <seconds>       Maximum duration in seconds to wait for services to be running|healthy
  --build                        Build images before starting containers
  --force-recreate               Recreate containers even if their configuration hasn't changed
  --no-recreate                  If containers already exist, don't recreate them
  --no-deps                      Don't start linked services
  --remove-orphans               Remove containers for services not defined in the Compose file
  --no-color                     Produce monochrome output
  -t, --timeout <seconds>        Use this timeout in seconds for container shutdown (default: 10)
  -h, --help                     Show this help message`

format_compose_up_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(COMPOSE_UP_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

print_compose_up_usage :: proc() {
	out := format_compose_up_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

compose_config_usage_text :: proc() -> string {
	return `Usage: dokar compose config [--format <yaml|json>] [--services] [--volumes] [--profiles]

Validate and print the resolved Compose configuration.

Options:
  --format <yaml|json>           Format the output (yaml, json) (default: yaml)
  --services                     Print the service names, one per line
  --volumes                      Print the volume names, one per line
  --profiles                     Print the profile names, one per line
  -h, --help                     Show this help message`
}

COMPOSE_CONFIG_USAGE_TEMPLATE :: `Usage: {PROG} compose config [--format <yaml|json>] [--services] [--volumes] [--profiles]

Validate and print the resolved Compose configuration.

Options:
  --format <yaml|json>           Format the output (yaml, json) (default: yaml)
  --services                     Print the service names, one per line
  --volumes                      Print the volume names, one per line
  --profiles                     Print the profile names, one per line
  -h, --help                     Show this help message`

format_compose_config_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(COMPOSE_CONFIG_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

print_compose_config_usage :: proc() {
	out := format_compose_config_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

compose_pull_usage_text :: proc() -> string {
	return `Usage: dokar compose pull [-q|--quiet] [--ignore-pull-failures] [--include-deps] [--policy <always|missing>] [services...]

Pull service images defined in Compose files.

Options:
  -q, --quiet                    Pull without printing progress information
  --ignore-pull-failures         Pull what it can and ignores images with pull failures
  --include-deps                 Also pull services declared as dependencies
  --policy <always|missing>      Apply pull policy (always, missing) (default: always)
  -h, --help                     Show this help message`
}

COMPOSE_PULL_USAGE_TEMPLATE :: `Usage: {PROG} compose pull [-q|--quiet] [--ignore-pull-failures] [--include-deps] [--policy <always|missing>] [services...]

Pull service images defined in Compose files.

Options:
  -q, --quiet                    Pull without printing progress information
  --ignore-pull-failures         Pull what it can and ignores images with pull failures
  --include-deps                 Also pull services declared as dependencies
  --policy <always|missing>      Apply pull policy (always, missing) (default: always)
  -h, --help                     Show this help message`

format_compose_pull_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(COMPOSE_PULL_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

print_compose_pull_usage :: proc() {
	out := format_compose_pull_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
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
	detach:               bool,
	wait:                 bool,
	wait_timeout_seconds: int,
	has_wait_timeout:     bool,
	build:                bool,
	force_recreate:       bool,
	no_deps:              bool,
	remove_orphans:       bool,
	no_color:             bool,
	timeout_seconds:      int,
	services:             [dynamic]string,
	show_help:            bool,
	err_msg:              string,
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
	no_cache:          bool,
	no_parallel:       bool,
	progress_mode:     Progress_Mode,
	has_progress_mode: bool,
	build_args:        [dynamic]string,
	services:          [dynamic]string,
	show_help:         bool,
	err_msg:           string,
}

Compose_Config_Options :: struct {
	services_only: bool,
	volumes_only:  bool,
	profiles_only: bool,
	format:        string, // "yaml" | "json"
	show_help:     bool,
	err_msg:       string,
}

Compose_Pull_Options :: struct {
	quiet:                bool,
	ignore_pull_failures: bool,
	include_deps:         bool,
	policy:               string, // "always" | "missing"
	services:             [dynamic]string,
	show_help:            bool,
	err_msg:              string,
}

destroy_compose_pull_options :: proc(opts: ^Compose_Pull_Options) {
	delete(opts.services)
	opts.services = nil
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
			case "--no-recreate":
				// Accepted Compose flag.
			case "--wait":
				opts.wait = true
				opts.detach = true
			case "--wait-timeout":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						delete(opts.services)
						opts.services = nil
						opts.err_msg = "--wait-timeout requires non-negative seconds"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				secs, sok := strconv.parse_int(val)
				if !sok || secs < 0 {
					delete(opts.services)
					opts.services = nil
					opts.err_msg = "invalid --wait-timeout value"
					return opts, false
				}
				opts.wait_timeout_seconds = secs
				opts.has_wait_timeout = true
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
	clear_exec_allocs :: proc(o: ^Compose_Exec_Options) {
		delete(o.envs)
		delete(o.env_files)
		o.envs = nil
		o.env_files = nil
	}
	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			clear_exec_allocs(&opts)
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
					clear_exec_allocs(&opts)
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
					clear_exec_allocs(&opts)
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
					clear_exec_allocs(&opts)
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
					clear_exec_allocs(&opts)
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
					clear_exec_allocs(&opts)
					opts.err_msg = "--index requires an integer"
					return opts, false
				}
				i += 1
			}
		case:
			clear_exec_allocs(&opts)
			opts.err_msg = arg
			return opts, false
		}
		i += 1
	}

	if i >= len(args) {
		clear_exec_allocs(&opts)
		opts.err_msg = "compose exec requires <service> and <command>"
		return opts, false
	}
	opts.service = args[i]
	rest := args[i + 1:]
	if len(rest) > 0 && rest[0] == "--" {
		rest = rest[1:]
	}
	if len(rest) == 0 {
		clear_exec_allocs(&opts)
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
	clear_build_allocs :: proc(o: ^Compose_Build_Options) {
		delete(o.build_args)
		delete(o.services)
		o.build_args = nil
		o.services = nil
	}
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			clear_build_allocs(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "--no-cache":
				opts.no_cache = true
			case "--parallel":
				opts.no_parallel = false
			case "--no-parallel":
				opts.no_parallel = true
			case "--progress":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						clear_build_allocs(&opts)
						opts.err_msg = "--progress requires auto, plain, or quiet"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				pm, pok := parse_progress_mode(val)
				if !pok || pm == .JSON {
					clear_build_allocs(&opts)
					opts.err_msg = "--progress must be auto, plain, or quiet"
					return opts, false
				}
				opts.progress_mode = pm
				opts.has_progress_mode = true
			case "--build-arg":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						clear_build_allocs(&opts)
						opts.err_msg = "--build-arg requires KEY=VAL"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				append(&opts.build_args, val)
			case:
				clear_build_allocs(&opts)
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
	opts.format = "yaml"
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "--services":
			if has_eq {
				opts.err_msg = arg
				return opts, false
			}
			opts.services_only = true
		case "--volumes":
			if has_eq {
				opts.err_msg = arg
				return opts, false
			}
			opts.volumes_only = true
		case "--profiles":
			if has_eq {
				opts.err_msg = arg
				return opts, false
			}
			opts.profiles_only = true
		case "--format":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--format requires 'yaml' or 'json'"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if val != "yaml" && val != "json" {
				opts.err_msg = "--format must be 'yaml' or 'json'"
				return opts, false
			}
			opts.format = val
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

parse_compose_pull_args :: proc(args: []string, allocator := context.allocator) -> (opts: Compose_Pull_Options, ok: bool) {
	opts.policy = "always"
	opts.services = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_compose_pull_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-q", "--quiet":
				bval, bok := parse_compose_bool_flag(inline_val, has_eq)
				if !bok {
					destroy_compose_pull_options(&opts)
					opts.err_msg = arg
					return opts, false
				}
				opts.quiet = bval
			case "--ignore-pull-failures":
				bval, bok := parse_compose_bool_flag(inline_val, has_eq)
				if !bok {
					destroy_compose_pull_options(&opts)
					opts.err_msg = arg
					return opts, false
				}
				opts.ignore_pull_failures = bval
			case "--include-deps":
				bval, bok := parse_compose_bool_flag(inline_val, has_eq)
				if !bok {
					destroy_compose_pull_options(&opts)
					opts.err_msg = arg
					return opts, false
				}
				opts.include_deps = bval
			case "--policy":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_compose_pull_options(&opts)
						opts.err_msg = "--policy requires 'always' or 'missing'"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if val != "always" && val != "missing" {
					destroy_compose_pull_options(&opts)
					opts.err_msg = "--policy must be 'always' or 'missing'"
					return opts, false
				}
				opts.policy = val
			case:
				destroy_compose_pull_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.services, arg)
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
		cap_add_flag       = probe_run_flag({"--cap-add", "NET_BIND_SERVICE", "alpine"}),
		cap_drop_flag      = probe_run_flag({"--cap-drop", "MKNOD", "alpine"}),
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
		fmt.eprintf("error: failed to run '%s %s': %v\n", cli_prog_name(), subcmd, serr)
		return 1
	}
	st, werr := os.process_wait(proc_h)
	if werr != nil {
		return 1
	}
	return st.exit_code
}

@(private = "file")
compose_image_exists_locally :: proc(env: Env_Paths, image_ref: string, platform := "") -> bool {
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
	target_os := ""
	target_arch := ""
	platform_explicit := false
	if len(platform) > 0 {
		if nos, narch, pok := oci.normalize_platform(platform); pok {
			target_os, target_arch, platform_explicit = nos, narch, true
		}
	}
	img, lerr := oci.lookup_image(&store, image_ref, context.allocator, target_os, target_arch, platform_explicit)
	if lerr != .None {
		return false
	}
	oci.pulled_image_destroy(&img, context.allocator)
	return true
}

@(private = "file")
collect_active_profiles :: proc(
	cli_profiles: []string,
	dotenv_profiles: string = "",
	allocator := context.allocator,
) -> [dynamic]string {
	return collect_active_profiles_with_lookup(cli_profiles, os.lookup_env, dotenv_profiles, allocator)
}

collect_active_profiles_with_lookup :: proc(
	cli_profiles: []string,
	env_lookup: proc(key: string, allocator := context.allocator) -> (string, bool),
	dotenv_profiles: string = "",
	allocator := context.allocator,
) -> [dynamic]string {
	out := make([dynamic]string, 0, len(cli_profiles) + 2, allocator)
	for p in cli_profiles {
		append(&out, strings.clone(p, allocator))
	}
	env_src := dotenv_profiles
	owns_env := false
	if env_lookup != nil {
		if env_p, ok := env_lookup("COMPOSE_PROFILES", allocator); ok {
			env_src = env_p
			owns_env = true
		}
	}
	defer if owns_env do delete(env_src, allocator)

	if len(env_src) > 0 {
		rem := env_src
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
ensure_compose_network :: proc(exe_path: string, net_name: string, driver: string, to_stderr := false) -> bool {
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
		if to_stderr {
			fmt.eprintf("Network %s  Created\n", net_name)
		} else {
			fmt.printf("Network %s  Created\n", net_name)
		}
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

// =============================================================================
// Parallel Compose Service Builder & Multi-Service BuildKit Progress UX
// =============================================================================

COMPOSE_BUILD_TAIL_LINES :: 3
COMPOSE_BUILD_LINE_CAP   :: 512
COMPOSE_BUILD_DRAW_NS    :: i64(75_000_000) // 75 ms

Compose_Build_Job :: struct {
	service_idx:      int,
	service_name:     string,
	image_name:       string,
	dup_service_idxs: [dynamic]int, // other services sharing identical target image_name
}

Compose_Build_Job_Status :: enum u8 {
	Pending,
	Building,
	Done,
	Failed,
	Cancelled,
}

Compose_Build_Slot :: struct {
	service_name: string,
	image_name:   string,
	status:       Compose_Build_Job_Status,
	start_ns:     i64,
	end_ns:       i64,
	step_buf:     [256]u8,
	step_len:     int,
	ring_lines:   [COMPOSE_BUILD_TAIL_LINES][COMPOSE_BUILD_LINE_CAP]u8,
	ring_lens:    [COMPOSE_BUILD_TAIL_LINES]int,
	ring_head:    int,
	ring_count:   int,
	cur_line:     [COMPOSE_BUILD_LINE_CAP]u8,
	cur_len:      int,
}

Compose_Build_Progress :: struct {
	mu:                   sync.Mutex,
	is_tty:               bool,
	quiet:                bool,
	term_cols:            int,
	draw_interval_ns:     i64,
	write_fn:             Progress_Write_Proc,
	write_userdata:       rawptr,
	clock_fn:             Progress_Clock_Proc,
	clock_userdata:       rawptr,

	slots:                []Compose_Build_Slot,
	done_count:           int,
	active_count:         int,
	last_draw_ns:         i64,
	viewport_drawn_lines: int,
}

Compose_Build_Line_Fn :: #type proc(user_data: rawptr, job_idx: int, data: []u8)
Compose_Build_Exec_Fn :: #type proc(
	user_data: rawptr,
	job_idx: int,
	job: ^Compose_Build_Job,
	on_output: Compose_Build_Line_Fn,
	on_output_ud: rawptr,
	stop_flag: ^bool,
) -> int

Compose_Parallel_Build_Result :: struct {
	exit_codes:        []int,    // parallel to jobs slice
	failed_services:   [dynamic]string, // includes deduplicated alias services
	interrupted:       bool,
	any_failed:        bool,
	effective_workers: int,
}

destroy_compose_parallel_build_result :: proc(res: ^Compose_Parallel_Build_Result, allocator := context.allocator) {
	delete(res.exit_codes, allocator)
	for s in res.failed_services do delete(s, allocator)
	delete(res.failed_services)
	res^ = {}
}

destroy_compose_build_jobs :: proc(jobs: ^[dynamic]Compose_Build_Job, allocator := context.allocator) {
	for &j in jobs {
		delete(j.image_name, allocator)
		delete(j.dup_service_idxs)
	}
	delete(jobs^)
	jobs^ = nil
}

@(private)
detect_compose_cpu_count :: proc() -> int {
	n := sysconf(COMPOSE_SC_NPROCESSORS_ONLN)
	if n < 1 {
		return 4
	}
	return int(n)
}

// Resolves bounded parallel Compose build concurrency:
// !parallel or <= 1 job -> 1;
// COMPOSE_PARALLEL_LIMIT env var (if valid positive int) -> min(job_count, clamp(limit, 1, 32));
// default -> min(job_count, clamp(cpu_count, 2, 8)) so multi-service stacks launch concurrently.
resolve_compose_build_concurrency :: proc(
	job_count: int,
	parallel: bool,
	lookup_env: Env_Lookup_Fn = os.lookup_env,
	cpu_count := 0,
) -> int {
	if job_count <= 1 || !parallel {
		return 1
	}
	if lookup_env != nil {
		if val, ok := lookup_env("COMPOSE_PARALLEL_LIMIT", context.temp_allocator); ok {
			defer delete(val, context.temp_allocator)
			if parsed, pok := strconv.parse_int(strings.trim_space(val)); pok && parsed > 0 {
				return min(job_count, clamp(parsed, 1, 32))
			}
		}
	}
	cpus := cpu_count if cpu_count > 0 else detect_compose_cpu_count()
	default_cap := clamp(cpus, 2, 8)
	return min(job_count, default_cap)
}

Compose_Image_Exists_Fn :: #type proc(user_data: rawptr, image_name: string) -> bool
Compose_Image_Exists_Platform_Fn :: #type proc(user_data: rawptr, image_name: string, platform: string) -> bool

// Collects services in `order` that need building, deduplicating identical target image names
// so multiple services sharing one built image only execute a single `dokar build`.
plan_compose_build_jobs :: proc(
	proj: ^Compose_Project,
	order: []int,
	only_missing: bool,
	exists_fn: Compose_Image_Exists_Fn = nil,
	exists_ud: rawptr = nil,
	allocator := context.allocator,
	exists_platform_fn: Compose_Image_Exists_Platform_Fn = nil,
) -> [dynamic]Compose_Build_Job {
	jobs := make([dynamic]Compose_Build_Job, 0, len(order), allocator)
	for idx in order {
		svc := &proj.services[idx]
		if !svc.build.has_build {
			continue
		}
		img_name := compose_service_image_name(proj, svc, allocator)
		img_exists := false
		if only_missing {
			if exists_platform_fn != nil do img_exists = exists_platform_fn(exists_ud, img_name, svc.platform)
			else if exists_fn != nil do img_exists = exists_fn(exists_ud, img_name)
		}
		if img_exists {
			delete(img_name, allocator)
			continue
		}
		// Deduplicate identical target image name.
		dup_of := -1
		for j, ji in jobs {
			if j.image_name == img_name && proj.services[j.service_idx].platform == svc.platform {
				dup_of = ji
				break
			}
		}
		if dup_of >= 0 {
			delete(img_name, allocator)
			append(&jobs[dup_of].dup_service_idxs, idx)
			continue
		}
		append(&jobs, Compose_Build_Job{
			service_idx      = idx,
			service_name     = svc.name,
			image_name       = img_name,
			dup_service_idxs = make([dynamic]int, 0, 1, allocator),
		})
	}
	return jobs
}

@(private = "file")
compose_bp_now_ns :: proc(p: ^Compose_Build_Progress) -> i64 {
	if p.clock_fn != nil {
		return p.clock_fn(p.clock_userdata)
	}
	return time.tick_now()._nsec
}

@(private = "file")
compose_bp_write :: proc(p: ^Compose_Build_Progress, data: []u8) {
	if len(data) == 0 {
		return
	}
	if p.write_fn != nil {
		p.write_fn(p.write_userdata, data)
		return
	}
	_, _ = os.write(os.stderr, data)
}

@(private = "file")
compose_bp_write_str :: proc(p: ^Compose_Build_Progress, s: string) {
	compose_bp_write(p, transmute([]u8)s)
}

@(private = "file")
compose_bp_format_dur :: proc(buf: []u8, dur_ms: f64) -> string {
	if dur_ms < 1000.0 {
		return fmt.bprintf(buf, "%.0fms", max(dur_ms, 0.0))
	}
	return fmt.bprintf(buf, "%.1fs", dur_ms / 1000.0)
}

@(private = "file")
compose_bp_push_ring :: proc(slot: ^Compose_Build_Slot, line: []u8) {
	pos: int
	if slot.ring_count < COMPOSE_BUILD_TAIL_LINES {
		pos = (slot.ring_head + slot.ring_count) % COMPOSE_BUILD_TAIL_LINES
		slot.ring_count += 1
	} else {
		pos = slot.ring_head
		slot.ring_head = (slot.ring_head + 1) % COMPOSE_BUILD_TAIL_LINES
	}
	n := min(len(line), COMPOSE_BUILD_LINE_CAP)
	copy(slot.ring_lines[pos][:n], line[:n])
	slot.ring_lens[pos] = n
}

@(private = "file")
compose_bp_erase_viewport_locked :: proc(p: ^Compose_Build_Progress) {
	if !p.is_tty || p.viewport_drawn_lines <= 0 {
		return
	}
	ebuf: [32]u8
	es := fmt.bprintf(ebuf[:], "\x1b[%dA\r\x1b[J", p.viewport_drawn_lines)
	compose_bp_write_str(p, es)
	p.viewport_drawn_lines = 0
}

@(private = "file")
compose_bp_draw_viewport_locked :: proc(p: ^Compose_Build_Progress, now_ns: i64) {
	if !p.is_tty || p.quiet || p.active_count <= 0 {
		return
	}
	cols := p.term_cols if p.term_cols >= 24 else 80
	frame: [32 * 1024]u8
	pos := 0
	append_str := proc(dst: []u8, pos: ^int, s: string) {
		n := min(len(s), len(dst) - pos^)
		if n > 0 {
			copy(dst[pos^ : pos^ + n], s[:n])
			pos^ += n
		}
	}

	if p.viewport_drawn_lines > 0 {
		ebuf: [32]u8
		es := fmt.bprintf(ebuf[:], "\x1b[%dA\r\x1b[J", p.viewport_drawn_lines)
		append_str(frame[:], &pos, es)
	}

	hdr_buf: [256]u8
	clamp_buf: [COMPOSE_BUILD_LINE_CAP + 32]u8
	dur_buf: [32]u8
	raw_line: [COMPOSE_BUILD_LINE_CAP + 32]u8

	top_s := fmt.bprintf(hdr_buf[:], "[+] Building %d/%d (%d active)", p.done_count, len(p.slots), p.active_count)
	append_str(frame[:], &pos, build_clamp_line(clamp_buf[:], top_s, cols))
	append_str(frame[:], &pos, "\n")
	drawn := 1

	tail_per_svc := 3 if p.active_count <= 2 else 2
	for &slot in p.slots {
		if slot.status != .Building {
			continue
		}
		elapsed_ms := f64(max(now_ns - slot.start_ns, 0)) / 1_000_000.0
		dur_s := compose_bp_format_dur(dur_buf[:], elapsed_ms)
		step_s := string(slot.step_buf[:slot.step_len]) if slot.step_len > 0 else "building..."
		svc_hdr := fmt.bprintf(raw_line[:], " => [%s] %s (%s)", slot.service_name, step_s, dur_s)
		append_str(frame[:], &pos, build_clamp_line(clamp_buf[:], svc_hdr, cols))
		append_str(frame[:], &pos, "\n")
		drawn += 1

		skip := max(slot.ring_count - tail_per_svc, 0)
		for i := skip; i < slot.ring_count; i += 1 {
			rpos := (slot.ring_head + i) % COMPOSE_BUILD_TAIL_LINES
			lstr := fmt.bprintf(raw_line[:], "    | %s", string(slot.ring_lines[rpos][:slot.ring_lens[rpos]]))
			append_str(frame[:], &pos, build_clamp_line(clamp_buf[:], lstr, cols))
			append_str(frame[:], &pos, "\n")
			drawn += 1
		}
	}

	compose_bp_write(p, frame[:pos])
	p.viewport_drawn_lines = drawn
	p.last_draw_ns = now_ns
}

compose_build_progress_init :: proc(
	p: ^Compose_Build_Progress,
	jobs: []Compose_Build_Job,
	is_tty: bool,
	quiet: bool,
	term_cols := 80,
	allocator := context.allocator,
) {
	p^ = Compose_Build_Progress{
		is_tty           = is_tty && !quiet,
		quiet            = quiet,
		term_cols        = term_cols if term_cols >= 24 else 80,
		draw_interval_ns = COMPOSE_BUILD_DRAW_NS,
		slots            = make([]Compose_Build_Slot, len(jobs), allocator),
	}
	for j, i in jobs {
		p.slots[i].service_name = j.service_name
		p.slots[i].image_name = j.image_name
		p.slots[i].status = .Pending
	}
}

compose_build_progress_destroy :: proc(p: ^Compose_Build_Progress, allocator := context.allocator) {
	delete(p.slots, allocator)
	p.slots = nil
}

compose_build_progress_on_start :: proc(p: ^Compose_Build_Progress, job_idx: int) {
	if p == nil || p.quiet || job_idx < 0 || job_idx >= len(p.slots) {
		return
	}
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	now_ns := compose_bp_now_ns(p)
	slot := &p.slots[job_idx]
	slot.status = .Building
	slot.start_ns = now_ns
	p.active_count += 1
	if p.is_tty {
		compose_bp_draw_viewport_locked(p, now_ns)
	} else {
		lbuf: [256]u8
		s := fmt.bprintf(lbuf[:], "[%s] Building %s...\n", slot.service_name, slot.image_name)
		compose_bp_write_str(p, s)
	}
}

@(private = "file")
compose_bp_handle_line_locked :: proc(p: ^Compose_Build_Progress, slot: ^Compose_Build_Slot, line: []u8) {
	trimmed := strings.trim_space(string(line))
	if len(trimmed) == 0 {
		return
	}
	// Track current BuildKit step header (e.g. "[stage 2/5] RUN ..." or "==> [stage] FROM ...").
	if strings.has_prefix(trimmed, "[") || strings.has_prefix(trimmed, "==>") {
		n := min(len(trimmed), len(slot.step_buf))
		copy(slot.step_buf[:n], trimmed[:n])
		slot.step_len = n
	} else {
		compose_bp_push_ring(slot, transmute([]u8)trimmed)
	}
	if !p.is_tty {
		out: [COMPOSE_BUILD_LINE_CAP + 96]u8
		s := fmt.bprintf(out[:], "[%s] %s\n", slot.service_name, trimmed)
		compose_bp_write_str(p, s)
	}
}

compose_build_progress_on_output :: proc(user_data: rawptr, job_idx: int, chunk: []u8) {
	p := (^Compose_Build_Progress)(user_data)
	if p == nil || p.quiet || job_idx < 0 || job_idx >= len(p.slots) || len(chunk) == 0 {
		return
	}
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	slot := &p.slots[job_idx]
	changed := false
	for b in chunk {
		if b == '\r' {
			continue
		}
		if b == '\n' {
			compose_bp_handle_line_locked(p, slot, slot.cur_line[:slot.cur_len])
			slot.cur_len = 0
			changed = true
			continue
		}
		if b < 0x20 && b != '\t' {
			continue
		}
		if slot.cur_len < COMPOSE_BUILD_LINE_CAP {
			slot.cur_line[slot.cur_len] = ' ' if b == '\t' else b
			slot.cur_len += 1
		}
	}
	if p.is_tty && changed && p.active_count > 0 {
		now_ns := compose_bp_now_ns(p)
		interval := p.draw_interval_ns if p.draw_interval_ns > 0 else COMPOSE_BUILD_DRAW_NS
		if p.last_draw_ns == 0 || now_ns - p.last_draw_ns >= interval {
			compose_bp_draw_viewport_locked(p, now_ns)
		}
	}
}

compose_build_progress_on_finish :: proc(p: ^Compose_Build_Progress, job_idx: int, exit_code: int, cancelled: bool) {
	if p == nil || p.quiet || job_idx < 0 || job_idx >= len(p.slots) {
		return
	}
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	now_ns := compose_bp_now_ns(p)
	slot := &p.slots[job_idx]
	if slot.cur_len > 0 {
		compose_bp_handle_line_locked(p, slot, slot.cur_line[:slot.cur_len])
		slot.cur_len = 0
	}
	slot.end_ns = now_ns
	if p.active_count > 0 {
		p.active_count -= 1
	}
	p.done_count += 1
	if cancelled {
		slot.status = .Cancelled
	} else if exit_code == 0 {
		slot.status = .Done
	} else {
		slot.status = .Failed
	}

	dur_ms := f64(max(now_ns - slot.start_ns, 0)) / 1_000_000.0
	dur_buf: [32]u8
	dur_s := compose_bp_format_dur(dur_buf[:], dur_ms)
	lbuf: [384]u8

	if p.is_tty {
		compose_bp_erase_viewport_locked(p)
		if cancelled {
			s := fmt.bprintf(lbuf[:], "[!] Image %s (%s)  CANCELLED (%s)\n", slot.image_name, slot.service_name, dur_s)
			compose_bp_write_str(p, s)
		} else if exit_code == 0 {
			s := fmt.bprintf(lbuf[:], "[+] Image %s (%s)  Built (%s)\n", slot.image_name, slot.service_name, dur_s)
			compose_bp_write_str(p, s)
		} else {
			s := fmt.bprintf(lbuf[:], "[!] Image %s (%s)  FAILED (exit %d, %s)\n", slot.image_name, slot.service_name, exit_code, dur_s)
			compose_bp_write_str(p, s)
			for i := 0; i < slot.ring_count; i += 1 {
				rpos := (slot.ring_head + i) % COMPOSE_BUILD_TAIL_LINES
				tl := fmt.bprintf(lbuf[:], "    | %s\n", string(slot.ring_lines[rpos][:slot.ring_lens[rpos]]))
				compose_bp_write_str(p, tl)
			}
		}
		if p.active_count > 0 {
			compose_bp_draw_viewport_locked(p, now_ns)
		}
	} else {
		if cancelled {
			s := fmt.bprintf(lbuf[:], "[%s] CANCELLED (%s)\n", slot.service_name, dur_s)
			compose_bp_write_str(p, s)
		} else if exit_code == 0 {
			s := fmt.bprintf(lbuf[:], "[%s] Built %s (%s)\n", slot.service_name, slot.image_name, dur_s)
			compose_bp_write_str(p, s)
		} else {
			s := fmt.bprintf(lbuf[:], "[%s] FAILED building %s (exit %d, %s)\n", slot.service_name, slot.image_name, exit_code, dur_s)
			compose_bp_write_str(p, s)
		}
	}
}

@(private = "file")
Compose_Build_Pool :: struct {
	jobs:       []Compose_Build_Job,
	exit_codes: []int,
	next_job:   int,
	exec_fn:    Compose_Build_Exec_Fn,
	exec_ud:    rawptr,
	progress:   ^Compose_Build_Progress,
	stop_flag:  ^bool,
}

@(private = "file")
compose_build_worker_run :: proc(pool: ^Compose_Build_Pool) {
	for {
		if pool.stop_flag != nil && sync.atomic_load(pool.stop_flag) {
			break
		}
		idx := sync.atomic_add(&pool.next_job, 1)
		if idx >= len(pool.jobs) {
			break
		}
		compose_build_progress_on_start(pool.progress, idx)
		code := pool.exec_fn(pool.exec_ud, idx, &pool.jobs[idx], compose_build_progress_on_output, pool.progress, pool.stop_flag)
		cancelled := pool.stop_flag != nil && sync.atomic_load(pool.stop_flag) && code != 0
		pool.exit_codes[idx] = 130 if cancelled else code
		compose_build_progress_on_finish(pool.progress, idx, pool.exit_codes[idx], cancelled)
	}
}

@(private = "file")
compose_build_worker_thread_proc :: proc(th: ^thread.Thread) {
	defer free_all(context.temp_allocator)
	pool := (^Compose_Build_Pool)(th.data)
	if pool == nil do return
	compose_build_worker_run(pool)
}

// Executes a slice of planned Compose build jobs concurrently with bounded workers,
// fault isolation (other independent builds continue when one fails), and clean cancellation.
compose_run_parallel_builds :: proc(
	proj: ^Compose_Project,
	jobs: []Compose_Build_Job,
	parallel: bool,
	exec_fn: Compose_Build_Exec_Fn,
	exec_ud: rawptr,
	progress: ^Compose_Build_Progress = nil,
	stop_flag: ^bool = nil,
	lookup_env: Env_Lookup_Fn = os.lookup_env,
	allocator := context.allocator,
) -> Compose_Parallel_Build_Result {
	res := Compose_Parallel_Build_Result{
		exit_codes      = make([]int, len(jobs), allocator),
		failed_services = make([dynamic]string, 0, len(jobs), allocator),
	}
	if len(jobs) == 0 {
		res.effective_workers = 0
		return res
	}

	eff_workers := resolve_compose_build_concurrency(len(jobs), parallel, lookup_env)
	res.effective_workers = eff_workers

	pool := Compose_Build_Pool{
		jobs       = jobs,
		exit_codes = res.exit_codes,
		exec_fn    = exec_fn,
		exec_ud    = exec_ud,
		progress   = progress,
		stop_flag  = stop_flag,
	}

	if eff_workers <= 1 {
		compose_build_worker_run(&pool)
	} else {
		workers := make([dynamic]^thread.Thread, 0, eff_workers, allocator)
		defer delete(workers)
		for _ in 0 ..< eff_workers {
			th := thread.create(compose_build_worker_thread_proc)
			if th == nil {
				break
			}
			th.data = &pool
			append(&workers, th)
			thread.start(th)
		}
		if len(workers) == 0 {
			compose_build_worker_run(&pool)
		} else {
			for th in workers {
				thread.join(th)
				thread.destroy(th)
			}
		}
	}

	res.interrupted = stop_flag != nil && sync.atomic_load(stop_flag)
	for job, i in jobs {
		if res.exit_codes[i] != 0 {
			res.any_failed = true
			append(&res.failed_services, strings.clone(job.service_name, allocator))
			for dup_idx in job.dup_service_idxs {
				if dup_idx >= 0 && dup_idx < len(proj.services) {
					append(&res.failed_services, strings.clone(proj.services[dup_idx].name, allocator))
				}
			}
		}
	}
	return res
}

@(private = "file")
Compose_Child_Build_Ctx :: struct {
	exe_path:           string,
	proj:               ^Compose_Project,
	no_cache:           bool,
	extra_build_args:   []string,
	per_job_build_cpus: u32,
}

@(private = "file")
compose_build_child_exec :: proc(
	user_data: rawptr,
	job_idx: int,
	job: ^Compose_Build_Job,
	on_output: Compose_Build_Line_Fn,
	on_output_ud: rawptr,
	stop_flag: ^bool,
) -> int {
	ctx := (^Compose_Child_Build_Ctx)(user_data)
	if ctx == nil || ctx.proj == nil || job == nil {
		return 1
	}
	if stop_flag != nil && sync.atomic_load(stop_flag) {
		return 130
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	svc := &ctx.proj.services[job.service_idx]
	bargs, berr, bok := build_service_build_args(ctx.proj, svc, ctx.no_cache, ctx.extra_build_args, a)
	if !bok {
		if on_output != nil && len(berr) > 0 {
			msg := fmt.aprintf("error: %s\n", berr, allocator = a)
			on_output(on_output_ud, job_idx, transmute([]u8)msg)
		}
		return 1
	}

	// Always force child `dokar build` to emit `--progress=plain` over our pipe so concurrent
	// child processes never contend for direct TTY ANSI cursor movement.
	cmd := make([dynamic]string, 0, len(bargs) + 6, a)
	append(&cmd, ctx.exe_path, "build", "--progress=plain")
	if ctx.per_job_build_cpus > 0 {
		cpus_s := fmt.aprintf("--cpus=%d", ctx.per_job_build_cpus, allocator = a)
		append(&cmd, cpus_s)
	}
	for arg in bargs {
		append(&cmd, arg)
	}

	pipe_r, pipe_w, perr := os.pipe()
	if perr != nil {
		return 1
	}

	proc_h, serr := os.process_start(os.Process_Desc{
		command = cmd[:],
		stdout  = pipe_w,
		stderr  = pipe_w,
	})
	_ = os.close(pipe_w)
	if serr != nil {
		_ = os.close(pipe_r)
		return 1
	}

	rfd := posix.FD(os.fd(pipe_r))
	signalled_child := false
	buf: [4096]u8
	for {
		if stop_flag != nil && sync.atomic_load(stop_flag) && !signalled_child {
			signalled_child = true
			if proc_h.pid > 0 {
				_ = posix.kill(posix.pid_t(proc_h.pid), .SIGTERM)
			}
		}
		pfd := posix.pollfd{fd = rfd, events = {.IN}}
		pr := posix.poll(&pfd, 1, 50)
		if pr == 0 {
			continue
		}
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		n, rerr := os.read(pipe_r, buf[:])
		if n > 0 && on_output != nil {
			on_output(on_output_ud, job_idx, buf[:n])
		}
		if n <= 0 || rerr != nil {
			break
		}
	}
	_ = os.close(pipe_r)

	st, werr := os.process_wait(proc_h)
	if werr != nil {
		return 130 if signalled_child else 1
	}
	if signalled_child {
		return 130
	}
	return st.exit_code
}

@(private = "file")
compose_build_services_parallel :: proc(
	exe_path: string,
	caps: Compose_Run_Capabilities,
	proj: ^Compose_Project,
	jobs: []Compose_Build_Job,
	no_cache: bool,
	extra_build_args: []string,
	parallel: bool,
	progress_mode: Progress_Mode,
	has_progress_mode: bool,
	allocator := context.allocator,
) -> Compose_Parallel_Build_Result {
	if len(jobs) == 0 {
		return {}
	}
	if !caps.build_cli {
		res := Compose_Parallel_Build_Result{
			exit_codes      = make([]int, len(jobs), allocator),
			failed_services = make([dynamic]string, 0, len(jobs), allocator),
			any_failed      = true,
		}
		for j, i in jobs {
			res.exit_codes[i] = 1
			fmt.eprintf("error: service '%s' requires building an image, but '%s build' is not yet available in this binary\n", j.service_name, cli_prog_name())
			append(&res.failed_services, strings.clone(j.service_name, allocator))
			for dup_idx in j.dup_service_idxs {
				if dup_idx >= 0 && dup_idx < len(proj.services) {
					append(&res.failed_services, strings.clone(proj.services[dup_idx].name, allocator))
				}
			}
		}
		return res
	}

	eff_mode := resolve_progress_mode(progress_mode, has_progress_mode)
	quiet := eff_mode == .Quiet
	is_tty := false if (quiet || eff_mode == .Plain) else bool(posix.isatty(posix.STDERR_FILENO))
	cols := 80
	if is_tty {
		tr := build_progress_renderer_init(false, .Auto)
		cols = tr.term_cols
	}

	prog: Compose_Build_Progress
	compose_build_progress_init(&prog, jobs, is_tty, quiet, cols, allocator)
	defer compose_build_progress_destroy(&prog, allocator)

	sync.atomic_store(&g_compose_signal_stop, false)
	posix.signal(.SIGINT, on_compose_signal)
	posix.signal(.SIGTERM, on_compose_signal)
	defer {
		posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	}

	// Budget guest vCPUs across concurrent Compose build workers so CPU-heavy steps
	// (Python bytecode compile, Vite/esbuild, Go compiler, dpkg) burst across multiple cores
	// without severe Hypervisor oversubscription.
	host_cpus := detect_compose_cpu_count()
	eff_workers := resolve_compose_build_concurrency(len(jobs), parallel, os.lookup_env)
	per_job_cpus: u32
	if eff_workers <= 1 {
		per_job_cpus = u32(clamp(host_cpus, 2, 6))
	} else if eff_workers == 2 {
		per_job_cpus = u32(clamp(host_cpus / 2 + 1, 2, 6))
	} else {
		// Avoid Hypervisor vCPU spinlock oversubscription when 3+ Compose services build concurrently.
		per_job_cpus = u32(clamp((host_cpus * 2 + eff_workers - 1) / eff_workers, 2, 4))
	}
	child_ctx := Compose_Child_Build_Ctx{
		exe_path           = exe_path,
		proj               = proj,
		no_cache           = no_cache,
		extra_build_args   = extra_build_args,
		per_job_build_cpus = per_job_cpus,
	}
	return compose_run_parallel_builds(
		proj,
		jobs,
		parallel,
		compose_build_child_exec,
		&child_ctx,
		&prog,
		&g_compose_signal_stop,
		os.lookup_env,
		allocator,
	)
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
		fmt.eprintf("error: service '%s' requires building an image, but '%s build' is not yet available in this binary\n", svc.name, cli_prog_name())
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
	Timeout,
	Interrupted,
}

Compose_Wait_Target :: struct {
	service:        string,
	container_name: string,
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

// Waits until all target services satisfy Docker Compose `--wait` readiness:
// - Healthchecked services (Compose or image HEALTHCHECK, not disabled): must reach `healthy`;
//   fails on `unhealthy`, unexpected exit, or dead PID.
// - Services without a healthcheck: ready when `running` (with live PID) or exited cleanly (`exit_code == 0`);
//   fails on non-zero exit or unexpected termination.
// Honors optional `timeout` (`<= 0` means wait indefinitely) and `stop_flag` for SIGINT/SIGTERM cancellation.
compose_wait_for_services_ready_in_dir :: proc(
	containers_dir: string,
	targets: []Compose_Wait_Target,
	timeout: time.Duration = 0,
	alive_fn: PID_Alive_Fn = nil,
	stop_flag: ^bool = nil,
	poll_interval := 100 * time.Millisecond,
	print_progress := true,
	allocator := context.allocator,
) -> Compose_Dep_Wait_Result {
	if len(targets) == 0 {
		return Compose_Dep_Wait_Result{status = .Ready}
	}

	eff_alive: PID_Alive_Fn = alive_fn if alive_fn != nil else is_pid_alive
	start_tick := time.tick_now()
	printed_waiting := make([]bool, len(targets), allocator)
	defer delete(printed_waiting, allocator)
	printed_ready := make([]bool, len(targets), allocator)
	defer delete(printed_ready, allocator)
	pending_names := make([dynamic]string, 0, len(targets), allocator)
	defer delete(pending_names)

	for {
		if stop_flag != nil && sync.atomic_load(stop_flag) {
			return Compose_Dep_Wait_Result{
				status  = .Interrupted,
				err_msg = fmt.aprintf("interrupted while waiting for services to become ready", allocator = allocator),
			}
		}

		clear(&pending_names)

		recs := list_all_containers_with(containers_dir, eff_alive, allocator)
		defer destroy_container_records(recs, allocator)

		for t, i in targets {
			idx, st := resolve_container_target(recs, t.container_name)
			if st != .Found {
				return Compose_Dep_Wait_Result{
					status  = .Not_Found,
					err_msg = fmt.aprintf("service '%s' (container '%s') not found while waiting to become ready", t.service, t.container_name, allocator = allocator),
				}
			}

			rec := recs[idx]
			has_hc := healthcheck_is_active(rec.healthcheck) || len(rec.health.status) > 0

			if has_hc {
				if rec.status == "exited" {
					return Compose_Dep_Wait_Result{
						status    = .Exited,
						exit_code = rec.exit_code,
						err_msg   = fmt.aprintf("service '%s' (container '%s') exited unexpectedly (exit code %d) while waiting to become healthy", t.service, t.container_name, rec.exit_code, allocator = allocator),
					}
				}
				if !eff_alive(rec.pid) {
					return Compose_Dep_Wait_Result{
						status  = .Exited,
						err_msg = fmt.aprintf("service '%s' (container '%s') died unexpectedly while waiting to become healthy", t.service, t.container_name, allocator = allocator),
					}
				}
				if rec.health.status == "unhealthy" {
					return Compose_Dep_Wait_Result{
						status  = .Unhealthy,
						err_msg = fmt.aprintf("service '%s' (container '%s') became unhealthy", t.service, t.container_name, allocator = allocator),
					}
				}
				if rec.health.status == "healthy" {
					if print_progress && printed_waiting[i] && !printed_ready[i] {
						fmt.printf("Container %s  Healthy\n", t.container_name)
						printed_ready[i] = true
					}
					continue
				}
				if print_progress && !printed_waiting[i] {
					fmt.printf("Container %s  Waiting\n", t.container_name)
					printed_waiting[i] = true
				}
				append(&pending_names, t.service)
			} else {
				if rec.status == "exited" {
					if rec.exit_code == 0 {
						if print_progress && printed_waiting[i] && !printed_ready[i] {
							fmt.printf("Container %s  Exited (0)\n", t.container_name)
							printed_ready[i] = true
						}
						continue
					}
					return Compose_Dep_Wait_Result{
						status    = .Failed_Exit,
						exit_code = rec.exit_code,
						err_msg   = fmt.aprintf("service '%s' (container '%s') exited with code %d", t.service, t.container_name, rec.exit_code, allocator = allocator),
					}
				}
				if rec.status == "running" {
					if !eff_alive(rec.pid) {
						return Compose_Dep_Wait_Result{
							status  = .Exited,
							err_msg = fmt.aprintf("service '%s' (container '%s') terminated unexpectedly while waiting to become ready", t.service, t.container_name, allocator = allocator),
						}
					}
					if print_progress && printed_waiting[i] && !printed_ready[i] {
						fmt.printf("Container %s  Running\n", t.container_name)
						printed_ready[i] = true
					}
					continue
				}
				if print_progress && !printed_waiting[i] {
					fmt.printf("Container %s  Waiting\n", t.container_name)
					printed_waiting[i] = true
				}
				append(&pending_names, t.service)
			}
		}

		if len(pending_names) == 0 {
			return Compose_Dep_Wait_Result{status = .Ready}
		}

		sleep_dur := poll_interval
		if timeout > 0 {
			elapsed := time.tick_since(start_tick)
			if elapsed >= timeout {
				joined := strings.join(pending_names[:], ", ", allocator)
				defer delete(joined, allocator)
				return Compose_Dep_Wait_Result{
					status  = .Timeout,
					err_msg = fmt.aprintf("timed out waiting for service(s) to become ready: %s", joined, allocator = allocator),
				}
			}
			remaining := timeout - elapsed
			if remaining < sleep_dur {
				sleep_dur = remaining
			}
		}

		if !compose_wait_sleep(sleep_dur, stop_flag) {
			return Compose_Dep_Wait_Result{
				status  = .Interrupted,
				err_msg = fmt.aprintf("interrupted while waiting for services to become ready", allocator = allocator),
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
		usage := format_compose_up_usage(cli_prog_name(), false, context.allocator)
		defer delete(usage)
		fmt.eprint(usage)
		return 2
	}
	if opts.show_help {
		print_compose_up_usage()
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

	active_profiles := collect_active_profiles(gopts.profiles[:], proj.dotenv_compose_profiles, context.allocator)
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
	failed_build_names := make([dynamic]string, 0, len(order))
	defer {
		for s in failed_build_names do delete(s)
		delete(failed_build_names)
	}

	warnings := make([dynamic]string, 0, 4)
	defer {
		for w in warnings do delete(w)
		delete(warnings)
	}

	// 2b. Parallel pre-build phase: build all needed service images concurrently before starting containers.
	exists_env_plat_cb :: proc(ud: rawptr, img: string, plat: string) -> bool {
		e := (^Env_Paths)(ud)
		return compose_image_exists_locally(e^, img, plat)
	}
	pre_build_jobs := plan_compose_build_jobs(&proj, order[:], !opts.build, nil, &env, context.allocator, exists_env_plat_cb)
	defer destroy_compose_build_jobs(&pre_build_jobs, context.allocator)
	if len(pre_build_jobs) > 0 {
		bres := compose_build_services_parallel(exe_path, caps, &proj, pre_build_jobs[:], false, nil, true, .Auto, false, context.allocator)
		defer destroy_compose_parallel_build_result(&bres, context.allocator)
		if bres.interrupted {
			return 130
		}
		for fs in bres.failed_services {
			fmt.eprintf("error: failed to build service '%s'\n", fs)
			cloned := strings.clone(fs)
			append(&failed_build_names, cloned)
			append(&failed_services, cloned)
		}
	}

	for idx in order {
		svc := &proj.services[idx]

		// Skip services whose pre-build failed (dependents are skipped below via failed_services).
		build_failed := false
		for fn in failed_services {
			if fn == svc.name {
				build_failed = true
				break
			}
		}
		if build_failed {
			continue
		}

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

	if opts.wait {
		if len(failed_services) > 0 {
			return 1
		}
		if len(started_services) > 0 {
			wait_targets := make([]Compose_Wait_Target, len(started_services))
			defer delete(wait_targets)
			for ss, i in started_services {
				wait_targets[i] = Compose_Wait_Target{
					service        = ss.service,
					container_name = ss.container_name,
				}
			}
			sync.atomic_store(&g_compose_signal_stop, false)
			posix.signal(.SIGINT, on_compose_signal)
			posix.signal(.SIGTERM, on_compose_signal)
			defer {
				posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
				posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
			}
			wait_timeout := time.Duration(opts.wait_timeout_seconds) * time.Second if opts.wait_timeout_seconds > 0 else 0
			wres := compose_wait_for_services_ready_in_dir(cdir, wait_targets, wait_timeout, is_pid_alive, &g_compose_signal_stop, 100 * time.Millisecond, true, context.allocator)
			defer destroy_compose_dep_wait_result(&wres, context.allocator)
			if wres.status != .Ready {
				fmt.eprintf("error: %s\n", wres.err_msg)
				if wres.status == .Interrupted {
					return 130
				}
				return 1
			}
		}
		return 0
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
		print_subcommand_usage_err("compose down [-v|--volumes] [--remove-orphans] [-t|--timeout N]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose down [-v|--volumes] [--remove-orphans] [-t|--timeout N]", "Stop and remove containers, networks, and optionally volumes created by compose up.")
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
		print_subcommand_usage_err("compose ps [-q|--quiet] [-a|--all] [services...]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose ps [-q|--quiet] [-a|--all] [services...]", "List containers belonging to the Compose project.")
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
		print_subcommand_usage_err("compose logs [-f|--follow] [--tail N|all] [-n N] [--no-color] [services...]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose logs [-f|--follow] [--tail N|all] [-n N] [--no-color] [services...]", "View output from Compose project containers.")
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
		print_subcommand_usage_err("compose exec [-T] [-i] [-t] [-d] [-u user] [-w dir] [-e K=V] [--env-file path] <service> <cmd...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose exec [-T] [-i] [-t] [-d] [-u user] [-w dir] [-e K=V] [--env-file path] <service> <cmd...>", "Execute a command in a running Compose service container.")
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
	if !compose_is_safe_field(target_container) {
		fmt.eprintf("error: invalid target container name '%s'\n", target_container)
		return 1
	}
	append(&exec_args, "--", target_container, "--")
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
		print_subcommand_usage_err("compose stop [-t|--timeout N] [services...]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose stop [-t|--timeout N] [services...]", "Stop running Compose service containers without removing them.")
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
		print_subcommand_usage_err("compose start [services...]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose start [services...]", "Start existing stopped Compose service containers.")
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
			fmt.eprintf("error: container '%s' for service '%s' does not exist (run '%s compose up' first)\n", t.container_name, t.service, cli_prog_name())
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
		print_subcommand_usage_err("compose restart [-t|--timeout N] [services...]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose restart [-t|--timeout N] [services...]", "Restart Compose service containers.")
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
		print_subcommand_usage_err("compose rm [-f|--force] [-s|--stop] [-v|--volumes] [services...]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose rm [-f|--force] [-s|--stop] [-v|--volumes] [services...]", "Remove stopped Compose service containers.")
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
		print_subcommand_usage_err("compose build [--no-cache] [--parallel|--no-parallel] [--progress <auto|plain|quiet>] [--build-arg K=V] [services...]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("compose build [--no-cache] [--parallel|--no-parallel] [--progress <auto|plain|quiet>] [--build-arg K=V] [services...]", "Build or rebuild images for Compose services with a 'build' section.")
		return 0
	}

	proj, perr, pok := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	if !pok {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	active_profiles := collect_active_profiles(gopts.profiles[:], proj.dotenv_compose_profiles, context.allocator)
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

	jobs := plan_compose_build_jobs(&proj, order[:], false, nil, nil, context.allocator)
	defer destroy_compose_build_jobs(&jobs, context.allocator)
	if len(jobs) == 0 {
		fmt.println("No services with a 'build' configuration to build.")
		return 0
	}

	bres := compose_build_services_parallel(
		exe_path,
		caps,
		&proj,
		jobs[:],
		opts.no_cache,
		opts.build_args[:],
		!opts.no_parallel,
		opts.progress_mode,
		opts.has_progress_mode,
		context.allocator,
	)
	defer destroy_compose_parallel_build_result(&bres, context.allocator)
	if bres.interrupted {
		return 130
	}
	if bres.any_failed {
		failed_list := strings.join(bres.failed_services[:], ", ", context.allocator)
		defer delete(failed_list)
		fmt.eprintf("error: failed to build %d service(s): %s\n", len(bres.failed_services), failed_list)
		return 1
	}
	return 0
}

// =============================================================================
// `dokar compose pull`
// =============================================================================

Compose_Pull_Job :: struct {
	service_idx:      int,
	service_name:     string,
	image_ref:        string,
	canonical_key:    string,
	platform:         string,
	dup_service_idxs: [dynamic]int,
}

destroy_compose_pull_jobs :: proc(jobs: ^[dynamic]Compose_Pull_Job, allocator := context.allocator) {
	for &j in jobs^ {
		delete(j.image_ref, allocator)
		delete(j.canonical_key, allocator)
		delete(j.dup_service_idxs)
	}
	delete(jobs^)
	jobs^ = nil
}

// Plans distinct OCI image pull jobs for target services in `order`.
// Skips services without an `image:` field (e.g. build-only services) or with pull_policy never/build,
// skips already-present local images when policy == "missing", and deduplicates equivalent image references.
plan_compose_pull_jobs :: proc(
	proj: ^Compose_Project,
	order: []int,
	policy: string = "always",
	exists_fn: Compose_Image_Exists_Fn = nil,
	exists_ud: rawptr = nil,
	allocator := context.allocator,
	exists_platform_fn: Compose_Image_Exists_Platform_Fn = nil,
) -> [dynamic]Compose_Pull_Job {
	jobs := make([dynamic]Compose_Pull_Job, 0, len(order), allocator)
	only_missing := (policy == "missing")
	for idx in order {
		if idx < 0 || idx >= len(proj.services) {
			continue
		}
		svc := &proj.services[idx]
		img_ref := strings.trim_space(svc.image)
		if len(img_ref) == 0 {
			continue
		}
		if svc.pull_policy == "never" || svc.pull_policy == "build" {
			continue
		}

		canon_key: string
		if parsed, rerr := oci.parse_image_ref(img_ref, allocator); rerr == .None {
			canon_key = strings.clone(parsed.canonical, allocator)
			oci.destroy_image_ref(&parsed, allocator)
		} else {
			canon_key = strings.clone(img_ref, allocator)
		}

		img_exists := false
		if only_missing {
			if exists_platform_fn != nil do img_exists = exists_platform_fn(exists_ud, img_ref, svc.platform)
			else if exists_fn != nil do img_exists = exists_fn(exists_ud, img_ref)
		}
		if img_exists {
			delete(canon_key, allocator)
			continue
		}

		dup_of := -1
		for j, ji in jobs {
			if j.canonical_key == canon_key && j.platform == svc.platform {
				dup_of = ji
				break
			}
		}
		if dup_of >= 0 {
			delete(canon_key, allocator)
			append(&jobs[dup_of].dup_service_idxs, idx)
			continue
		}

		append(&jobs, Compose_Pull_Job{
			service_idx      = idx,
			service_name     = svc.name,
			image_ref        = strings.clone(img_ref, allocator),
			canonical_key    = canon_key,
			platform         = svc.platform,
			dup_service_idxs = make([dynamic]int, 0, 1, allocator),
		})
	}
	return jobs
}

Compose_Pull_Exec_Fn :: proc(
	user_data: rawptr,
	job_idx: int,
	job: ^Compose_Pull_Job,
	stop_flag: ^bool,
	allocator: mem.Allocator,
) -> (
	exit_code: int,
	err_msg: string,
)

Compose_Parallel_Pull_Result :: struct {
	exit_codes:        []int,
	err_msgs:          []string,
	failed_services:   [dynamic]string,
	failed_images:     [dynamic]string,
	effective_workers: int,
	any_failed:        bool,
	interrupted:       bool,
}

destroy_compose_parallel_pull_result :: proc(res: ^Compose_Parallel_Pull_Result, allocator := context.allocator) {
	delete(res.exit_codes, allocator)
	for m in res.err_msgs {
		delete(m, allocator)
	}
	delete(res.err_msgs, allocator)
	destroy_compose_string_list(&res.failed_services, allocator)
	destroy_compose_string_list(&res.failed_images, allocator)
	res^ = {}
}

@(private = "file")
Compose_Pull_Pool :: struct {
	proj:                 ^Compose_Project,
	jobs:                 []Compose_Pull_Job,
	exit_codes:           []int,
	err_msgs:             []string,
	next_job:             int,
	exec_fn:              Compose_Pull_Exec_Fn,
	exec_ud:              rawptr,
	stop_flag:            ^bool,
	quiet:                bool,
	ignore_pull_failures: bool,
	out_mu:               sync.Mutex,
	allocator:            mem.Allocator,
}

@(private = "file")
compose_pull_job_label :: proc(proj: ^Compose_Project, job: ^Compose_Pull_Job, allocator := context.temp_allocator) -> string {
	if len(job.dup_service_idxs) == 0 {
		return strings.clone(job.service_name, allocator)
	}
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, job.service_name)
	for dup_idx in job.dup_service_idxs {
		if dup_idx >= 0 && dup_idx < len(proj.services) {
			strings.write_string(&sb, ", ")
			strings.write_string(&sb, proj.services[dup_idx].name)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
compose_pull_worker_run :: proc(pool: ^Compose_Pull_Pool) {
	for {
		if pool.stop_flag != nil && sync.atomic_load(pool.stop_flag) {
			break
		}
		idx := sync.atomic_add(&pool.next_job, 1)
		if idx >= len(pool.jobs) {
			break
		}
		job := &pool.jobs[idx]
		label := compose_pull_job_label(pool.proj, job, context.temp_allocator)
		if !pool.quiet {
			sync.mutex_lock(&pool.out_mu)
			fmt.printf("Pulling %s (%s)...\n", label, job.image_ref)
			sync.mutex_unlock(&pool.out_mu)
		}

		code, emsg := pool.exec_fn(pool.exec_ud, idx, job, pool.stop_flag, pool.allocator)
		cancelled := pool.stop_flag != nil && sync.atomic_load(pool.stop_flag) && code != 0
		final_code := 130 if cancelled else code
		pool.exit_codes[idx] = final_code
		pool.err_msgs[idx] = emsg

		if !pool.quiet || (final_code != 0 && !cancelled) {
			sync.mutex_lock(&pool.out_mu)
			if final_code == 0 {
				fmt.printf("Pulled %s (%s)\n", label, job.image_ref)
			} else if !cancelled {
				prefix := "warning" if pool.ignore_pull_failures else "error"
				if len(emsg) > 0 {
					fmt.eprintf("%s: failed to pull %s (%s): %s\n", prefix, label, job.image_ref, emsg)
				} else {
					fmt.eprintf("%s: failed to pull %s (%s)\n", prefix, label, job.image_ref)
				}
			}
			sync.mutex_unlock(&pool.out_mu)
		}
		delete(label, context.temp_allocator)
	}
}

@(private = "file")
compose_pull_worker_thread_proc :: proc(th: ^thread.Thread) {
	defer free_all(context.temp_allocator)
	pool := (^Compose_Pull_Pool)(th.data)
	if pool == nil do return
	compose_pull_worker_run(pool)
}

compose_run_parallel_pulls :: proc(
	proj: ^Compose_Project,
	jobs: []Compose_Pull_Job,
	exec_fn: Compose_Pull_Exec_Fn,
	exec_ud: rawptr,
	quiet := false,
	ignore_pull_failures := false,
	stop_flag: ^bool = nil,
	lookup_env: Env_Lookup_Fn = os.lookup_env,
	allocator := context.allocator,
) -> Compose_Parallel_Pull_Result {
	res := Compose_Parallel_Pull_Result{
		exit_codes      = make([]int, len(jobs), allocator),
		err_msgs        = make([]string, len(jobs), allocator),
		failed_services = make([dynamic]string, 0, len(jobs), allocator),
		failed_images   = make([dynamic]string, 0, len(jobs), allocator),
	}
	if len(jobs) == 0 {
		res.effective_workers = 0
		return res
	}

	eff_workers := resolve_compose_build_concurrency(len(jobs), true, lookup_env)
	res.effective_workers = eff_workers

	pool := Compose_Pull_Pool{
		proj                 = proj,
		jobs                 = jobs,
		exit_codes           = res.exit_codes,
		err_msgs             = res.err_msgs,
		exec_fn              = exec_fn,
		exec_ud              = exec_ud,
		stop_flag            = stop_flag,
		quiet                = quiet,
		ignore_pull_failures = ignore_pull_failures,
		allocator            = allocator,
	}

	if eff_workers <= 1 {
		compose_pull_worker_run(&pool)
	} else {
		workers := make([dynamic]^thread.Thread, 0, eff_workers, allocator)
		defer delete(workers)
		for _ in 0 ..< eff_workers {
			th := thread.create(compose_pull_worker_thread_proc)
			if th == nil {
				break
			}
			th.data = &pool
			append(&workers, th)
			thread.start(th)
		}
		if len(workers) == 0 {
			compose_pull_worker_run(&pool)
		} else {
			for th in workers {
				thread.join(th)
				thread.destroy(th)
			}
		}
	}

	res.interrupted = stop_flag != nil && sync.atomic_load(stop_flag)
	for job, i in jobs {
		if res.exit_codes[i] != 0 {
			res.any_failed = true
			append(&res.failed_images, strings.clone(job.image_ref, allocator))
			append(&res.failed_services, strings.clone(job.service_name, allocator))
			for dup_idx in job.dup_service_idxs {
				if dup_idx >= 0 && dup_idx < len(proj.services) {
					append(&res.failed_services, strings.clone(proj.services[dup_idx].name, allocator))
				}
			}
		}
	}
	return res
}

@(private = "file")
Compose_Child_Pull_Ctx :: struct {
	exe_path: string,
}

@(private = "file")
compose_pull_child_exec :: proc(
	user_data: rawptr,
	job_idx: int,
	job: ^Compose_Pull_Job,
	stop_flag: ^bool,
	allocator: mem.Allocator,
) -> (
	exit_code: int,
	err_msg: string,
) {
	_ = job_idx
	ctx := (^Compose_Child_Pull_Ctx)(user_data)
	if ctx == nil || job == nil {
		return 1, strings.clone("internal compose pull context error", allocator)
	}
	if stop_flag != nil && sync.atomic_load(stop_flag) {
		return 130, ""
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	if !compose_is_valid_image_ref(job.image_ref) {
		return 1, fmt.aprintf("invalid image reference '%s'", job.image_ref, allocator = allocator)
	}

	cmd := make([dynamic]string, 0, 6, a)
	append(&cmd, ctx.exe_path, "pull", "-q")
	if len(job.platform) > 0 {
		append(&cmd, "--platform", job.platform)
	}
	append(&cmd, fmt.aprintf("--image=%s", job.image_ref, allocator = a))

	pipe_r, pipe_w, perr := os.pipe()
	if perr != nil {
		return 1, strings.clone("failed to create pipe for pull subprocess", allocator)
	}

	proc_h, serr := os.process_start(os.Process_Desc{
		command = cmd[:],
		stdout  = pipe_w,
		stderr  = pipe_w,
	})
	_ = os.close(pipe_w)
	if serr != nil {
		_ = os.close(pipe_r)
		return 1, fmt.aprintf("failed to start dokar pull: %v", serr, allocator = allocator)
	}

	out_buf := make([dynamic]u8, 0, 256, a)
	rfd := posix.FD(os.fd(pipe_r))
	signalled_child := false
	buf: [1024]u8
	for {
		if stop_flag != nil && sync.atomic_load(stop_flag) && !signalled_child {
			signalled_child = true
			if proc_h.pid > 0 {
				_ = posix.kill(posix.pid_t(proc_h.pid), .SIGTERM)
			}
		}
		pfd := posix.pollfd{fd = rfd, events = {.IN}}
		pr := posix.poll(&pfd, 1, 50)
		if pr == 0 {
			continue
		}
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		n, rerr := os.read(pipe_r, buf[:])
		if n > 0 {
			for b in buf[:n] {
				append(&out_buf, b)
			}
		}
		if n <= 0 || rerr != nil {
			break
		}
	}
	_ = os.close(pipe_r)

	st, werr := os.process_wait(proc_h)
	if werr != nil {
		return 130 if signalled_child else 1, strings.clone("failed waiting for dokar pull", allocator)
	}
	if signalled_child {
		return 130, ""
	}
	if st.exit_code != 0 {
		raw := strings.trim_space(string(out_buf[:]))
		if nl := strings.index_byte(raw, '\n'); nl >= 0 {
			raw = strings.trim_space(raw[:nl])
		}
		raw = strings.trim_prefix(raw, "error: ")
		if len(raw) > 0 {
			return st.exit_code, strings.clone(raw, allocator)
		}
		return st.exit_code, fmt.aprintf("dokar pull exited with code %d", st.exit_code, allocator = allocator)
	}
	return 0, ""
}

@(private = "file")
cmd_compose_pull :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_pull_args(gopts.sub_args, context.allocator)
	defer destroy_compose_pull_options(&opts)
	if !ok {
		fmt.eprintf("error: invalid compose pull option '%s'\n", opts.err_msg)
		usage := format_compose_pull_usage(cli_prog_name(), false, context.allocator)
		defer delete(usage)
		fmt.eprint(usage)
		return 2
	}
	if opts.show_help {
		print_compose_pull_usage()
		return 0
	}

	proj, perr, pok := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, os.lookup_env, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	if !pok {
		fmt.eprintf("error: %s\n", perr)
		return 1
	}

	active_profiles := collect_active_profiles(gopts.profiles[:], proj.dotenv_compose_profiles, context.allocator)
	defer destroy_compose_string_list(&active_profiles, context.allocator)

	order, oerr, ook := compose_resolve_service_order(&proj, opts.services[:], active_profiles[:], !opts.include_deps, context.allocator)
	defer delete(order)
	defer delete(oerr)
	if !ook {
		fmt.eprintf("error: %s\n", oerr)
		return 1
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	exists_env_plat_cb :: proc(ud: rawptr, img: string, plat: string) -> bool {
		e := (^Env_Paths)(ud)
		return compose_image_exists_locally(e^, img, plat)
	}

	jobs := plan_compose_pull_jobs(&proj, order[:], opts.policy, nil, &env, context.allocator, exists_env_plat_cb)
	defer destroy_compose_pull_jobs(&jobs, context.allocator)
	if len(jobs) == 0 {
		return 0
	}

	exe_path := resolve_self_exe_path(context.allocator)
	defer delete(exe_path)

	sync.atomic_store(&g_compose_signal_stop, false)
	posix.signal(.SIGINT, on_compose_signal)
	posix.signal(.SIGTERM, on_compose_signal)
	defer {
		posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	}

	child_ctx := Compose_Child_Pull_Ctx{exe_path = exe_path}
	pres := compose_run_parallel_pulls(
		&proj,
		jobs[:],
		compose_pull_child_exec,
		&child_ctx,
		opts.quiet,
		opts.ignore_pull_failures,
		&g_compose_signal_stop,
		os.lookup_env,
		context.allocator,
	)
	defer destroy_compose_parallel_pull_result(&pres, context.allocator)
	if pres.interrupted {
		return 130
	}
	if pres.any_failed && !opts.ignore_pull_failures {
		failed_list := strings.join(pres.failed_services[:], ", ", context.allocator)
		defer delete(failed_list)
		fmt.eprintf("error: failed to pull %d service(s): %s\n", len(pres.failed_services), failed_list)
		return 1
	}
	return 0
}

@(private = "file")
cmd_compose_config :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	stdout_buf := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&stdout_buf)
	stderr_buf := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&stderr_buf)

	code := run_compose_config_with_lookup(gopts, cwd, os.lookup_env, &stdout_buf, &stderr_buf, context.allocator)
	if strings.builder_len(stdout_buf) > 0 {
		fmt.print(strings.to_string(stdout_buf))
	}
	if strings.builder_len(stderr_buf) > 0 {
		fmt.eprint(strings.to_string(stderr_buf))
	}
	return code
}

run_compose_config_with_lookup :: proc(
	gopts: Compose_Global_Options,
	cwd: string,
	env_lookup: proc(key: string, allocator := context.allocator) -> (string, bool),
	stdout_buf: ^strings.Builder,
	stderr_buf: ^strings.Builder,
	allocator := context.allocator,
) -> int {
	opts, ok := parse_compose_config_args(gopts.sub_args)
	if !ok {
		fmt.sbprintf(stderr_buf, "error: invalid compose config option '%s'\n", opts.err_msg)
		usage := format_compose_config_usage(cli_prog_name(), false, allocator)
		defer delete(usage, allocator)
		strings.write_string(stderr_buf, usage)
		return 2
	}
	if opts.show_help {
		usage := format_compose_config_usage(cli_prog_name(), true, allocator)
		defer delete(usage, allocator)
		strings.write_string(stdout_buf, usage)
		return 0
	}

	proj, perr, pok := load_compose_project(gopts.files[:], gopts.env_files[:], gopts.project_name, gopts.project_dir, cwd, env_lookup, allocator)
	defer destroy_compose_project(&proj, allocator)
	defer delete(perr, allocator)
	if !pok {
		fmt.sbprintf(stderr_buf, "error: %s\n", perr)
		return 1
	}

	if opts.profiles_only {
		profiles := compose_collect_defined_profiles(&proj, allocator)
		defer destroy_compose_string_list(&profiles, allocator)
		for p in profiles {
			strings.write_string(stdout_buf, p)
			strings.write_byte(stdout_buf, '\n')
		}
		return 0
	}

	active_profiles := collect_active_profiles_with_lookup(gopts.profiles[:], env_lookup, proj.dotenv_compose_profiles, allocator)
	defer destroy_compose_string_list(&active_profiles, allocator)

	if opts.services_only {
		svcs := compose_list_services_for_profiles(&proj, active_profiles[:], allocator)
		defer destroy_compose_string_list(&svcs, allocator)
		for name in svcs {
			strings.write_string(stdout_buf, name)
			strings.write_byte(stdout_buf, '\n')
		}
		return 0
	}
	if opts.volumes_only {
		for v in proj.volumes {
			strings.write_string(stdout_buf, v.key)
			strings.write_byte(stdout_buf, '\n')
		}
		return 0
	}

	rendered: string
	if opts.format == "json" {
		rendered = render_compose_config_json_for_profiles(&proj, active_profiles[:], allocator)
	} else {
		rendered = render_compose_config_yaml_for_profiles(&proj, active_profiles[:], allocator)
	}
	defer delete(rendered, allocator)
	strings.write_string(stdout_buf, rendered)
	return 0
}

@(private = "file")
cmd_compose_ls :: proc(gopts: Compose_Global_Options) -> int {
	quiet := false
	for arg in gopts.sub_args {
		switch arg {
		case "-h", "--help":
			print_subcommand_help("compose ls [-q|--quiet]", "List tracked Compose projects.")
			return 0
		case "-q", "--quiet":
			quiet = true
		case:
			fmt.eprintf("error: unknown compose ls option '%s'\n", arg)
			print_subcommand_usage_err("compose ls [-q|--quiet]")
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

// =============================================================================
// `dokar compose version`
// =============================================================================

Compose_Version_Options :: struct {
	short:     bool,
	format:    string, // "" | "pretty" | "json"
	show_help: bool,
	err_msg:   string,
}

@(private = "file")
parse_compose_bool_flag :: proc(inline_val: string, has_eq: bool) -> (val: bool, ok: bool) {
	if !has_eq {
		return true, true
	}
	switch inline_val {
	case "true", "1", "TRUE", "True":
		return true, true
	case "false", "0", "FALSE", "False":
		return false, true
	case:
		return false, false
	}
}

parse_compose_version_args :: proc(args: []string) -> (opts: Compose_Version_Options, ok: bool) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "--short":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				opts.err_msg = arg
				return opts, false
			}
			opts.short = bval
		case "-f", "--format":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--format (-f) requires 'pretty' or 'json'"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if val != "pretty" && val != "json" {
				opts.err_msg = "--format (-f) must be 'pretty' or 'json'"
				return opts, false
			}
			opts.format = val
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

format_compose_version_output :: proc(opts: Compose_Version_Options, allocator := context.allocator) -> string {
	if opts.short {
		return fmt.aprintf("%s\n", DOKAR_VERSION, allocator = allocator)
	}
	if opts.format == "json" {
		return fmt.aprintf("{{\"version\":\"v%s\"}}\n", DOKAR_VERSION, allocator = allocator)
	}
	return fmt.aprintf("Dokar Compose version v%s\n", DOKAR_VERSION, allocator = allocator)
}

COMPOSE_VERSION_USAGE_TEMPLATE :: `Usage: {PROG} compose version [options]

Show the Dokar Compose version information.

Options:
  -f, --format <pretty|json>  Format the output (pretty, json)
      --short                 Show only Compose's version number
  -h, --help                  Show this help message`

format_compose_version_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(COMPOSE_VERSION_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

@(private = "file")
print_compose_version_usage :: proc() {
	out := format_compose_version_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

@(private = "file")
cmd_compose_version :: proc(gopts: Compose_Global_Options) -> int {
	opts, ok := parse_compose_version_args(gopts.sub_args)
	if !ok {
		fmt.eprintf("error: invalid compose version option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("compose version [--short] [-f|--format <pretty|json>]")
		return 2
	}
	if opts.show_help {
		print_compose_version_usage()
		return 0
	}
	out := format_compose_version_output(opts, context.allocator)
	defer delete(out)
	fmt.print(out)
	return 0
}

// =============================================================================
// `dokar compose run`
// =============================================================================

Compose_Run_Options :: struct {
	rm:              bool,
	build:           bool,
	detach:          bool,
	envs:            [dynamic]string,
	volumes:         [dynamic]string,
	workdir:         string,
	user:            string,
	entrypoint:      string,
	has_entrypoint:  bool,
	ports:           [dynamic]string,
	service_ports:   bool,
	use_aliases:     bool,
	no_deps:         bool,
	no_tty:          bool,
	interactive:     bool,
	has_interactive: bool,
	tty:             bool,
	has_tty:         bool,
	name:            string,
	labels:          [dynamic]string,
	quiet_pull:      bool,
	remove_orphans:  bool,
	pull_policy:     string,
	service:         string,
	command:         []string,
	show_help:       bool,
	err_msg:         string,
}

destroy_compose_run_options :: proc(opts: ^Compose_Run_Options) {
	delete(opts.envs)
	delete(opts.volumes)
	delete(opts.ports)
	delete(opts.labels)
	opts.envs = nil
	opts.volumes = nil
	opts.ports = nil
	opts.labels = nil
}

parse_compose_run_args :: proc(args: []string, allocator := context.allocator) -> (opts: Compose_Run_Options, ok: bool) {
	opts.envs = make([dynamic]string, 0, 4, allocator)
	opts.volumes = make([dynamic]string, 0, 4, allocator)
	opts.ports = make([dynamic]string, 0, 2, allocator)
	opts.labels = make([dynamic]string, 0, 2, allocator)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_compose_run_options(&opts)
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
		case "--rm":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.rm = bval
		case "--build":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.build = bval
		case "-d", "--detach":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.detach = bval
		case "--service-ports":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.service_ports = bval
		case "--use-aliases":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.use_aliases = bval
		case "--no-deps":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.no_deps = bval
		case "-T", "--no-TTY", "--no-tty":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.no_tty = bval
		case "-i", "--interactive":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.has_interactive = true
			opts.interactive = bval
		case "-t", "--tty":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.has_tty = true
			opts.tty = bval
		case "--quiet-pull":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.quiet_pull = bval
		case "--remove-orphans":
			bval, bok := parse_compose_bool_flag(inline_val, has_eq)
			if !bok {
				destroy_compose_run_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			opts.remove_orphans = bval
		case "-e", "--env":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--env (-e) requires KEY=VAL or KEY"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_run_options(&opts)
				opts.err_msg = "--env (-e) requires KEY=VAL or KEY"
				return opts, false
			}
			append(&opts.envs, val)
		case "-v", "--volume":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--volume (-v) requires a volume spec"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_run_options(&opts)
				opts.err_msg = "--volume (-v) requires a non-empty volume spec"
				return opts, false
			}
			append(&opts.volumes, val)
		case "-w", "--workdir":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--workdir (-w) requires a directory"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_run_options(&opts)
				opts.err_msg = "--workdir (-w) requires a non-empty directory"
				return opts, false
			}
			opts.workdir = val
		case "-u", "--user":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--user (-u) requires a value"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_run_options(&opts)
				opts.err_msg = "--user (-u) requires a non-empty value"
				return opts, false
			}
			opts.user = val
		case "--entrypoint":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--entrypoint requires a command (use \"\" to clear)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.has_entrypoint = true
			opts.entrypoint = val
		case "-p", "--publish":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--publish (-p) requires a port spec"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_run_options(&opts)
				opts.err_msg = "--publish (-p) requires a non-empty port spec"
				return opts, false
			}
			append(&opts.ports, val)
		case "--name":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--name requires a container name"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_run_options(&opts)
				opts.err_msg = "--name requires a non-empty container name"
				return opts, false
			}
			opts.name = val
		case "-l", "--label":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--label (-l) requires KEY=VAL or KEY"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_compose_run_options(&opts)
				opts.err_msg = "--label (-l) requires KEY=VAL or KEY"
				return opts, false
			}
			append(&opts.labels, val)
		case "--pull":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_compose_run_options(&opts)
					opts.err_msg = "--pull requires a policy (always, missing, never, policy, or build)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			switch val {
			case "always", "missing", "never", "policy":
				opts.pull_policy = val
			case "build":
				opts.pull_policy = val
				opts.build = true
			case:
				destroy_compose_run_options(&opts)
				opts.err_msg = "invalid --pull policy (expected always, missing, never, policy, or build)"
				return opts, false
			}
		case:
			// Accept combined short boolean flags made of {i, t, d, T} (e.g. -it, -ti, -di, -dit, -iT).
			if !has_eq && len(flag) >= 2 && flag[0] == '-' && flag[1] != '-' {
				all_short := true
				for k := 1; k < len(flag); k += 1 {
					switch flag[k] {
					case 'i', 't', 'd', 'T':
					case:
						all_short = false
					}
				}
				if all_short {
					for k := 1; k < len(flag); k += 1 {
						switch flag[k] {
						case 'i':
							opts.has_interactive = true
							opts.interactive = true
						case 't':
							opts.has_tty = true
							opts.tty = true
						case 'd':
							opts.detach = true
						case 'T':
							opts.no_tty = true
						}
					}
					i += 1
					continue
				}
			}
			destroy_compose_run_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		i += 1
	}

	if i >= len(args) {
		destroy_compose_run_options(&opts)
		opts.err_msg = "compose run requires <service>"
		return opts, false
	}
	opts.service = args[i]
	rest := args[i + 1:]
	if len(rest) > 0 && rest[0] == "--" {
		rest = rest[1:]
	}
	opts.command = rest
	return opts, true
}

COMPOSE_RUN_USAGE_TEMPLATE :: `Usage: {PROG} compose run [options] <service> [command] [args...]

Run a one-off command on a Compose service.

Options:
      --build                  Build image before starting container
  -d, --detach                 Run container in background and print container ID
      --entrypoint <cmd>       Override the entrypoint of the image
  -e, --env <KEY=VAL>          Set environment variables (repeatable)
  -i, --interactive            Keep STDIN open even if not attached
  -l, --label <KEY=VAL>        Add or override a label (repeatable)
      --name <name>            Assign a custom name to the container
      --no-deps                Don't start linked/depends_on services
  -p, --publish <port>         Publish a container's port(s) to the host (repeatable)
      --pull <policy>          Pull image before running (always|missing|never|policy|build)
      --quiet-pull             Pull without printing progress information
      --remove-orphans         Remove containers for services not defined in the Compose file
      --rm                     Automatically remove the container when it exits
      --service-ports          Run command with all service's ports enabled and mapped to the host
  -T, --no-TTY                 Disable pseudo-TTY allocation
  -t, --tty                    Allocate a pseudo-TTY
      --use-aliases            Use the service's network aliases in the network(s) it connects to
  -u, --user <user>            Run as specified username or uid
  -v, --volume <spec>          Bind mount a volume (repeatable)
  -w, --workdir <dir>          Working directory inside the container
  -h, --help                   Show this help message`

format_compose_run_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(COMPOSE_RUN_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

@(private = "file")
print_compose_run_usage :: proc() {
	out := format_compose_run_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

compose_oneoff_container_name :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	custom_name: string,
	allocator := context.allocator,
) -> string {
	if len(custom_name) > 0 {
		return strings.clone(custom_name, allocator)
	}
	hex := generate_container_id(allocator)
	defer delete(hex, allocator)
	return fmt.aprintf("%s-%s-run-%s", proj.name, svc.name, hex, allocator = allocator)
}

@(private = "file")
compose_run_env_overridden :: proc(key: string, cli_envs: []string) -> bool {
	for e in cli_envs {
		if eq := strings.index_byte(e, '='); eq > 0 && e[:eq] == key {
			return true
		}
	}
	return false
}

// Translates a Compose service + `compose run` CLI overrides into `dokar run` arguments
// (excluding the leading "run"). Caller frees with `destroy_compose_string_list`.
build_service_oneoff_run_args :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	opts: ^Compose_Run_Options,
	container_name: string,
	stdio_is_tty: bool,
	caps := COMPOSE_FULL_CAPABILITIES,
	warnings: ^[dynamic]string = nil,
	allocator := context.allocator,
) -> (
	argv: [dynamic]string,
	err_msg: string,
	ok: bool,
) {
	image := compose_service_image_name(proj, svc, allocator)
	if len(image) == 0 {
		delete(image, allocator)
		return nil, fmt.aprintf("service '%s' has neither 'image' nor 'build' specified", svc.name, allocator = allocator), false
	}
	defer delete(image, allocator)
	if !compose_is_valid_image_ref(image) {
		return nil, fmt.aprintf("service '%s': invalid image reference '%s'", svc.name, image, allocator = allocator), false
	}
	if !compose_is_safe_field(container_name) || !is_valid_container_name(container_name) {
		return nil, fmt.aprintf("service '%s': invalid container name '%s'", svc.name, container_name, allocator = allocator), false
	}

	argv = make([dynamic]string, 0, 28, allocator)
	if opts.rm {
		append(&argv, strings.clone("--rm", allocator))
	}
	if opts.detach {
		append(&argv, strings.clone("-d", allocator))
		if opts.interactive || (!opts.has_interactive && svc.stdin_open) {
			append(&argv, strings.clone("-i", allocator))
		}
		if !opts.no_tty && (opts.tty || (!opts.has_tty && svc.tty)) {
			append(&argv, strings.clone("-t", allocator))
		}
	} else {
		if !opts.has_interactive || opts.interactive {
			append(&argv, strings.clone("-i", allocator))
		}
		want_tty := !opts.no_tty && stdio_is_tty && (!opts.has_tty || opts.tty)
		if want_tty {
			append(&argv, strings.clone("-t", allocator))
		} else {
			append(&argv, strings.clone("--no-tty", allocator))
		}
	}

	append(&argv, strings.clone("--name", allocator), strings.clone(container_name, allocator))

	if len(svc.cpus) > 0 {
		append(&argv, strings.clone("--cpus", allocator), strings.clone(svc.cpus, allocator))
	}
	if len(svc.mem_limit) > 0 {
		append(&argv, strings.clone("--memory", allocator), strings.clone(svc.mem_limit, allocator))
	}
	if len(svc.hostname) > 0 {
		append(&argv, strings.clone("--hostname", allocator), strings.clone(svc.hostname, allocator))
	}

	eff_workdir := opts.workdir if len(opts.workdir) > 0 else svc.working_dir
	if len(eff_workdir) > 0 {
		append(&argv, strings.clone("-w", allocator), strings.clone(eff_workdir, allocator))
	}
	eff_user := opts.user if len(opts.user) > 0 else svc.user
	if len(eff_user) > 0 {
		append(&argv, strings.clone("-u", allocator), strings.clone(eff_user, allocator))
	}
	if svc.read_only {
		append(&argv, strings.clone("--read-only", allocator))
	}
	if svc.init {
		append(&argv, strings.clone("--init", allocator))
	}
	if len(svc.platform) > 0 {
		append(&argv, strings.clone("--platform", allocator), strings.clone(svc.platform, allocator))
	}

	eff_pull := ""
	if opts.pull_policy == "missing" || opts.pull_policy == "always" || opts.pull_policy == "never" {
		eff_pull = opts.pull_policy
	} else if svc.pull_policy == "missing" || svc.pull_policy == "always" || svc.pull_policy == "never" {
		eff_pull = svc.pull_policy
	}
	if len(eff_pull) > 0 {
		append(&argv, strings.clone("--pull", allocator), strings.clone(eff_pull, allocator))
	}
	if opts.quiet_pull {
		append(&argv, strings.clone("--progress", allocator), strings.clone("quiet", allocator))
	}

	for eh in svc.extra_hosts {
		if caps.add_host_flag {
			append(&argv, strings.clone("--add-host", allocator), strings.clone(eh, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --add-host not yet supported by runtime; ignoring extra_hosts=%s", svc.name, eh, allocator = allocator))
		}
	}
	for tm in svc.tmpfs {
		if caps.tmpfs_flag {
			append(&argv, strings.clone("--tmpfs", allocator), strings.clone(tm, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --tmpfs not yet supported by runtime; ignoring tmpfs=%s", svc.name, tm, allocator = allocator))
		}
	}
	for ca in svc.cap_add {
		if caps.cap_add_flag {
			append(&argv, strings.clone("--cap-add", allocator), strings.clone(ca, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --cap-add not yet supported by runtime; ignoring cap_add=%s", svc.name, ca, allocator = allocator))
		}
	}
	for cd in svc.cap_drop {
		if caps.cap_drop_flag {
			append(&argv, strings.clone("--cap-drop", allocator), strings.clone(cd, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': --cap-drop not yet supported by runtime; ignoring cap_drop=%s", svc.name, cd, allocator = allocator))
		}
	}
	for ef in svc.env_files {
		append(&argv, strings.clone("--env-file", allocator), strings.clone(ef, allocator))
	}
	for kv in svc.environment {
		if compose_run_env_overridden(kv.key, opts.envs[:]) {
			continue
		}
		if kv.has_value {
			append(&argv, strings.clone("-e", allocator), fmt.aprintf("%s=%s", kv.key, kv.value, allocator = allocator))
		} else {
			append(&argv, strings.clone("-e", allocator), strings.clone(kv.key, allocator))
		}
	}
	for ce in opts.envs {
		append(&argv, strings.clone("-e", allocator), strings.clone(ce, allocator))
	}

	// Standard Compose one-off labels + service labels + CLI labels
	append(&argv, strings.clone("-l", allocator), fmt.aprintf("com.docker.compose.project=%s", proj.name, allocator = allocator))
	append(&argv, strings.clone("-l", allocator), fmt.aprintf("com.docker.compose.service=%s", svc.name, allocator = allocator))
	append(&argv, strings.clone("-l", allocator), strings.clone("com.docker.compose.oneoff=True", allocator))
	if len(proj.project_dir) > 0 {
		append(&argv, strings.clone("-l", allocator), fmt.aprintf("com.docker.compose.project.working_dir=%s", proj.project_dir, allocator = allocator))
	}
	for kv in svc.labels {
		if kv.has_value {
			append(&argv, strings.clone("-l", allocator), fmt.aprintf("%s=%s", kv.key, kv.value, allocator = allocator))
		} else {
			append(&argv, strings.clone("-l", allocator), strings.clone(kv.key, allocator))
		}
	}
	for cl in opts.labels {
		append(&argv, strings.clone("-l", allocator), strings.clone(cl, allocator))
	}

	// Ports: omit service ports by default unless --service-ports is specified.
	if opts.service_ports {
		for p in svc.ports {
			append(&argv, strings.clone("-p", allocator), format_compose_port_spec(p, allocator))
		}
	}
	for cp in opts.ports {
		append(&argv, strings.clone("-p", allocator), strings.clone(cp, allocator))
	}

	// Volumes: service mounts + CLI mounts.
	for v in svc.volumes {
		spec: string
		switch v.mount_type {
		case .Volume:
			if v.is_anonymous {
				spec = strings.clone(v.target, allocator)
			} else if v.read_only {
				spec = fmt.aprintf("%s:%s:ro", v.source, v.target, allocator = allocator)
			} else {
				spec = fmt.aprintf("%s:%s", v.source, v.target, allocator = allocator)
			}
		case .Bind:
			if v.read_only {
				spec = fmt.aprintf("%s:%s:ro", v.source, v.target, allocator = allocator)
			} else {
				spec = fmt.aprintf("%s:%s", v.source, v.target, allocator = allocator)
			}
		case .Tmpfs:
			continue
		}
		append(&argv, strings.clone("-v", allocator), spec)
	}
	for cv in opts.volumes {
		append(&argv, strings.clone("-v", allocator), strings.clone(cv, allocator))
	}

	// Network attachment (aliases registered only when --use-aliases is passed).
	if len(svc.network_mode) > 0 {
		if svc.network_mode == "none" || svc.network_mode == "bridge" || svc.network_mode == "default" || svc.network_mode == "user" {
			append(&argv, strings.clone("--network", allocator), strings.clone(svc.network_mode, allocator))
		} else if caps.custom_network {
			append(&argv, strings.clone("--network", allocator), strings.clone(svc.network_mode, allocator))
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': custom network_mode '%s' not yet supported; using default network", svc.name, svc.network_mode, allocator = allocator))
		}
	} else if len(svc.networks) > 0 {
		primary_net := svc.networks[0]
		if caps.custom_network {
			append(&argv, strings.clone("--network", allocator), strings.clone(primary_net.resolved_name, allocator))
			if opts.use_aliases && caps.network_alias_flag {
				append(&argv, strings.clone("--network-alias", allocator), strings.clone(svc.name, allocator))
				for alias in primary_net.aliases {
					if alias != svc.name {
						append(&argv, strings.clone("--network-alias", allocator), strings.clone(alias, allocator))
					}
				}
			}
		} else if warnings != nil {
			append(warnings, fmt.aprintf("service '%s': custom network '%s' not yet supported by runtime; using default NAT network", svc.name, primary_net.resolved_name, allocator = allocator))
		}
	}

	// Entrypoint & Command
	if opts.has_entrypoint {
		ep_words := split_compose_shell_words(opts.entrypoint, allocator)
		defer destroy_compose_string_list(&ep_words, allocator)
		if len(ep_words) == 0 {
			append(&argv, strings.clone("--entrypoint", allocator), strings.clone("", allocator))
		} else {
			append(&argv, strings.clone("--entrypoint", allocator), strings.clone(ep_words[0], allocator))
		}
		append(&argv, fmt.aprintf("--image=%s", image, allocator = allocator))
		extra_ep := ep_words[1:] if len(ep_words) > 1 else nil
		if len(extra_ep) > 0 || len(opts.command) > 0 {
			append(&argv, strings.clone("--", allocator))
			for a in extra_ep {
				append(&argv, strings.clone(a, allocator))
			}
			for a in opts.command {
				append(&argv, strings.clone(a, allocator))
			}
		}
	} else {
		if svc.has_entrypoint {
			if len(svc.entrypoint) == 0 {
				append(&argv, strings.clone("--entrypoint", allocator), strings.clone("", allocator))
			} else {
				append(&argv, strings.clone("--entrypoint", allocator), strings.clone(svc.entrypoint[0], allocator))
			}
		}
		append(&argv, fmt.aprintf("--image=%s", image, allocator = allocator))
		extra_ep := svc.entrypoint[1:] if (svc.has_entrypoint && len(svc.entrypoint) > 1) else nil
		eff_cmd := opts.command if len(opts.command) > 0 else (svc.command[:] if svc.has_command else nil)
		if len(extra_ep) > 0 || len(eff_cmd) > 0 {
			append(&argv, strings.clone("--", allocator))
			for a in extra_ep {
				append(&argv, strings.clone(a, allocator))
			}
			for a in eff_cmd {
				append(&argv, strings.clone(a, allocator))
			}
		}
	}

	return argv, "", true
}

@(private = "file")
compose_wait_for_service_deps :: proc(
	proj: ^Compose_Project,
	svc: ^Compose_Service,
	cdir: string,
) -> (
	ok: bool,
	interrupted: bool,
) {
	need_wait := false
	for dep in svc.depends_on {
		if dep.condition == "service_healthy" || dep.condition == "service_completed_successfully" {
			need_wait = true
			break
		}
	}
	if !need_wait {
		return true, false
	}

	sync.atomic_store(&g_compose_signal_stop, false)
	posix.signal(.SIGINT, on_compose_signal)
	posix.signal(.SIGTERM, on_compose_signal)
	defer {
		posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	}

	for dep in svc.depends_on {
		if dep.condition == "service_healthy" {
			dep_svc, has_dep := compose_find_service(proj, dep.service)
			if !has_dep {
				continue
			}
			dep_cname := compose_service_container_name(proj, dep_svc, context.allocator)
			defer delete(dep_cname)
			wres := compose_wait_for_service_healthy_in_dir(cdir, dep.service, dep_cname, is_pid_alive, &g_compose_signal_stop, 100 * time.Millisecond, true, context.allocator)
			defer destroy_compose_dep_wait_result(&wres, context.allocator)
			if wres.status != .Ready {
				fmt.eprintf("error: %s\n", wres.err_msg)
				return false, wres.status == .Interrupted
			}
		} else if dep.condition == "service_completed_successfully" {
			dep_svc, has_dep := compose_find_service(proj, dep.service)
			if !has_dep {
				continue
			}
			dep_cname := compose_service_container_name(proj, dep_svc, context.allocator)
			defer delete(dep_cname)
			wres := compose_wait_for_service_completed_in_dir(cdir, dep.service, dep_cname, is_pid_alive, &g_compose_signal_stop, 100 * time.Millisecond, true, context.allocator)
			defer destroy_compose_dep_wait_result(&wres, context.allocator)
			if wres.status != .Ready {
				fmt.eprintf("error: %s\n", wres.err_msg)
				return false, wres.status == .Interrupted
			}
		}
	}
	return true, false
}

@(private = "file")
cmd_compose_run :: proc(gopts: Compose_Global_Options, cwd: string) -> int {
	opts, ok := parse_compose_run_args(gopts.sub_args, context.allocator)
	defer destroy_compose_run_options(&opts)
	if !ok {
		fmt.eprintf("error: %s\n", opts.err_msg)
		print_subcommand_usage_err("compose run [options] <service> [command] [args...]")
		return 2
	}
	if opts.show_help {
		print_compose_run_usage()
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

	active_profiles := collect_active_profiles(gopts.profiles[:], proj.dotenv_compose_profiles, context.allocator)
	defer destroy_compose_string_list(&active_profiles, context.allocator)

	order, oerr, ook := compose_resolve_service_order(&proj, []string{opts.service}, active_profiles[:], opts.no_deps, context.allocator)
	defer delete(order)
	defer delete(oerr)
	if !ook {
		fmt.eprintf("error: %s\n", oerr)
		return 1
	}
	target_idx := -1
	for s, si in proj.services {
		if s.name == opts.service {
			target_idx = si
			break
		}
	}
	if target_idx < 0 {
		fmt.eprintf("error: no such service: '%s'\n", opts.service)
		return 1
	}
	target_svc := &proj.services[target_idx]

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
			_ = ensure_compose_network(exe_path, ndef.resolved_name, ndef.driver, true)
		}
		append(&tracked_nets, Compose_Tracked_Resource{
			key      = strings.clone(ndef.key),
			name     = strings.clone(ndef.resolved_name),
			external = ndef.external,
		})
	}
	if proj.uses_default_network && !saw_default {
		if !proj.default_network_external && caps.network_cli {
			_ = ensure_compose_network(exe_path, proj.default_network_name, "bridge", true)
		}
		append(&tracked_nets, Compose_Tracked_Resource{
			key      = strings.clone("default"),
			name     = strings.clone(proj.default_network_name),
			external = proj.default_network_external,
		})
	}

	// 3. Build target service image (if --build or missing) and any missing dependency images.
	build_idxs := make([dynamic]int, 0, len(order))
	defer delete(build_idxs)
	for idx in order {
		s := &proj.services[idx]
		if !s.build.has_build {
			continue
		}
		if idx == target_idx && opts.build {
			append(&build_idxs, idx)
			continue
		}
		img := compose_service_image_name(&proj, s, context.allocator)
		exists := compose_image_exists_locally(env, img, s.platform)
		delete(img)
		if !exists {
			append(&build_idxs, idx)
		}
	}
	if len(build_idxs) > 0 {
		build_jobs := plan_compose_build_jobs(&proj, build_idxs[:], false, nil, nil, context.allocator)
		defer destroy_compose_build_jobs(&build_jobs, context.allocator)
		if len(build_jobs) > 0 {
			bres := compose_build_services_parallel(exe_path, caps, &proj, build_jobs[:], false, nil, true, .Auto, false, context.allocator)
			defer destroy_compose_parallel_build_result(&bres, context.allocator)
			if bres.interrupted {
				return 130
			}
			if bres.any_failed {
				for fs in bres.failed_services {
					fmt.eprintf("error: failed to build service '%s'\n", fs)
				}
				return 1
			}
		}
	}

	warnings := make([dynamic]string, 0, 4)
	defer {
		for w in warnings do delete(w)
		delete(warnings)
	}

	// 4. Start depends_on services in topological order unless --no-deps.
	prev_state, has_prev := load_compose_project_state(compose_dir, proj.name, context.allocator)
	defer if has_prev do destroy_compose_project_state(&prev_state, context.allocator)

	started_deps := make([dynamic]Compose_Tracked_Service, 0, len(order))
	defer {
		for &s in started_deps do destroy_compose_tracked_service(&s, context.allocator)
		delete(started_deps)
	}

	if !opts.no_deps {
		for idx in order {
			if idx == target_idx {
				continue
			}
			dep_svc := &proj.services[idx]
			wait_ok, wait_int := compose_wait_for_service_deps(&proj, dep_svc, cdir)
			if wait_int {
				return 130
			}
			if !wait_ok {
				return 1
			}

			dep_img := compose_service_image_name(&proj, dep_svc, context.allocator)
			defer delete(dep_img)
			dep_cname := compose_service_container_name(&proj, dep_svc, context.allocator)
			defer delete(dep_cname)

			recs := list_all_containers(cdir, context.allocator)
			existing_idx, existing_st := resolve_container_target(recs, dep_cname)
			existing_found := existing_st == .Found && recs[existing_idx].name == dep_cname
			existing_running := existing_found && recs[existing_idx].status != "exited" && is_pid_alive(recs[existing_idx].pid)
			existing_id := strings.clone(recs[existing_idx].id) if existing_found else strings.clone("")
			destroy_container_records(recs, context.allocator)
			defer delete(existing_id)

			final_id := ""
			if existing_found {
				if existing_running {
					fmt.eprintf("Container %s  Running\n", dep_cname)
					final_id = strings.clone(existing_id)
				} else {
					fmt.eprintf("Container %s  Starting\n", dep_cname)
					scode := cmd_start([]string{dep_cname})
					if scode != 0 {
						fmt.eprintf("error: failed to start dependency service '%s' (container '%s', exit %d)\n", dep_svc.name, dep_cname, scode)
						return 1
					}
					fmt.eprintf("Container %s  Started\n", dep_cname)
					final_id = strings.clone(existing_id)
				}
			} else {
				dep_run_args, drerr, drok := build_service_run_args(&proj, dep_svc, caps, &warnings, context.allocator)
				defer destroy_compose_string_list(&dep_run_args, context.allocator)
				defer delete(drerr)
				if !drok {
					fmt.eprintf("error: %s\n", drerr)
					return 1
				}
				fmt.eprintf("Container %s  Starting\n", dep_cname)
				rcode, out_s, err_s, exec_ok := run_dokar_captured(exe_path, "run", dep_run_args[:], context.allocator)
				defer delete(out_s)
				defer delete(err_s)
				if !exec_ok || rcode != 0 {
					if len(err_s) > 0 {
						_, _ = os.write(os.stderr, transmute([]u8)err_s)
					}
					fmt.eprintf("error: failed to start dependency service '%s' (container '%s', exit %d)\n", dep_svc.name, dep_cname, rcode)
					return 1
				}
				cid := strings.trim_space(out_s)
				if nl := strings.last_index_byte(cid, '\n'); nl >= 0 {
					cid = strings.trim_space(cid[nl + 1:])
				}
				final_id = strings.clone(cid)
				fmt.eprintf("Container %s  Started\n", dep_cname)
			}

			append(&started_deps, Compose_Tracked_Service{
				service        = strings.clone(dep_svc.name),
				container_name = strings.clone(dep_cname),
				container_id   = final_id,
				image          = strings.clone(dep_img),
				labels         = build_compose_service_labels(&proj, dep_svc, context.allocator),
			})
		}

		// Handle --remove-orphans if requested.
		if opts.remove_orphans && has_prev {
			for ps in prev_state.services {
				if _, still_exists := compose_find_service(&proj, ps.service); !still_exists {
					stop_o, _ := stop_containers_in_dir(cdir, []string{ps.container_name}, 10, context.allocator)
					destroy_signal_outcomes(stop_o, context.allocator)
					rm_o, _ := rm_containers_in_dir(cdir, []string{ps.container_name}, true, context.allocator)
					destroy_signal_outcomes(rm_o, context.allocator)
					fmt.eprintf("Container %s  Removed (orphan)\n", ps.container_name)
				}
			}
		}

		// Persist project state if dependencies, networks, or volumes were created/started.
		if len(started_deps) > 0 || !has_prev || opts.remove_orphans {
			all_tracked := make([dynamic]Compose_Tracked_Service, 0, len(started_deps) + (len(prev_state.services) if has_prev else 0))
			defer {
				for &s in all_tracked do destroy_compose_tracked_service(&s, context.allocator)
				delete(all_tracked)
			}
			for ss in started_deps {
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
		}

		// Wait on target service's own depends_on conditions before launching the one-off container.
		wait_ok, wait_int := compose_wait_for_service_deps(&proj, target_svc, cdir)
		if wait_int {
			return 130
		}
		if !wait_ok {
			return 1
		}
	}

	// 5. Build one-off container run args and execute directly, propagating exact exit code.
	oneoff_name := compose_oneoff_container_name(&proj, target_svc, opts.name, context.allocator)
	defer delete(oneoff_name)

	stdio_is_tty := bool(posix.isatty(posix.STDIN_FILENO)) && bool(posix.isatty(posix.STDOUT_FILENO))
	run_args, rerr, rok := build_service_oneoff_run_args(&proj, target_svc, &opts, oneoff_name, stdio_is_tty, caps, &warnings, context.allocator)
	defer destroy_compose_string_list(&run_args, context.allocator)
	defer delete(rerr)
	for w in warnings {
		fmt.eprintf("warning: %s\n", w)
	}
	if !rok {
		fmt.eprintf("error: %s\n", rerr)
		return 1
	}

	return cmd_run(run_args[:])
}

cmd_compose :: proc(args: []string) -> int {
	gopts, ok := parse_compose_global_args(args, context.allocator)
	defer destroy_compose_global_options(&gopts)
	if !ok {
		fmt.eprintf("error: invalid compose option '%s'\n", gopts.err_msg)
		usage := format_compose_usage(cli_prog_name(), false, context.allocator)
		defer delete(usage)
		fmt.eprint(usage)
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
	case "run":
		return cmd_compose_run(gopts, eff_cwd)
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
	case "pull":
		return cmd_compose_pull(gopts, eff_cwd)
	case "config":
		return cmd_compose_config(gopts, eff_cwd)
	case "ls":
		return cmd_compose_ls(gopts)
	case "version":
		return cmd_compose_version(gopts)
	case "help":
		print_compose_usage()
		return 0
	case:
		fmt.eprintf("error: unknown compose command '%s'\n\n", gopts.subcommand)
		usage := format_compose_usage(cli_prog_name(), false, context.allocator)
		defer delete(usage)
		fmt.eprint(usage)
		return 2
	}
}
