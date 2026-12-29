package dokar

import "core:encoding/json"
import "core:fmt"
import "core:c"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/darwin"
import "core:sys/posix"
import "core:time"

import "build"
import "net"
import "oci"
import "vmm"

DEFAULT_BUILD_MEM_MIB :: u64(4096)
DEFAULT_BUILD_CPUS    :: u32(4)

// Resolves default vCPU count for standalone `dokar build` RUN microVMs from host online CPUs.
resolve_default_build_cpus :: proc() -> u32 {
	host_cpus := detect_compose_cpu_count()
	return u32(clamp((host_cpus + 1) / 2, 2, 6))
}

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
		print_subcommand_usage_err("tag <source_image> <target_image>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("tag <source_image> <target_image>", "Create a tag TARGET_IMAGE that refers to SOURCE_IMAGE in the local OCI store.")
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

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	protected := collect_protected_rootfs_paths(cdir, is_pid_alive, context.allocator)
	defer destroy_protected_rootfs_paths(protected, context.allocator)

	terr := oci.tag_image(&store, opts.source_ref, opts.target_ref, protected)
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
	platform_explicit: bool,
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

BUILD_USAGE_TEMPLATE :: `Usage: {PROG} build [options] <context_path>

Build a local OCI container image from a Dockerfile using ephemeral Apple Silicon microVMs.

Options:
  -t, --tag <name[:tag]>    Name and optionally a tag for the built image (repeatable)
  -f, --file <Dockerfile>   Path to the Dockerfile, or '-' to read from stdin
                            (default: <context_path>/Dockerfile)
  --build-arg <KEY[=VAL]>   Set build-time variables (repeatable; KEY inherits host env)
  --target <stage>          Set the target build stage to build
  --no-cache                Do not use cache when building the image
  --pull                    Always attempt to pull a newer version of the base image
  --platform <os/arch>      Target platform (linux/arm64 [default] or linux/amd64 via Rosetta 2)
  -q, --quiet               Suppress build output and print image digest on success
  --progress <mode>         Progress output format: auto, plain, or quiet (default: auto)
  --cpus <N>                Guest vCPUs for RUN steps, 1..16 (default: auto up to 6)
  --mem, --memory, -m <sz>  Guest RAM for RUN steps in MiB or m/g suffix (default: 4096)
  --kernel <path>           Override ARM64 Linux kernel Image path
  --initrd <path>           Override initramfs.cpio path
  --verbose-boot            Print guest kernel boot logs to stderr during RUN steps
  -h, --help                Show this help message`

format_build_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(BUILD_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

print_build_usage :: proc() {
	out := format_build_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

parse_build_args_with_env :: proc(
	args: []string,
	lookup_env: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (opts: Build_CLI_Options, ok: bool) {
	opts.platform = "linux/arm64"
	opts.cpus = resolve_default_build_cpus()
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
						opts.err_msg = "--platform requires a platform (e.g. linux/arm64 or linux/amd64)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				os_str, arch_str, plat_ok := oci.normalize_platform(val)
				if !plat_ok {
					destroy_build_cli_options(&opts)
					opts.err_msg = oci.UNSUPPORTED_PLATFORM_ERR_MSG
					return opts, false
				}
				opts.platform = oci.canonical_platform(os_str, arch_str)
				opts.platform_explicit = true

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
		opts.err_msg = "build requires a context path argument"
		return opts, false
	}
	return opts, true
}

parse_build_args :: proc(args: []string, allocator := context.allocator) -> (opts: Build_CLI_Options, ok: bool) {
	return parse_build_args_with_env(args, os.lookup_env, allocator)
}

// =============================================================================
// Live Build Progress Renderer (ANSI/CR Sanitizer + BuildKit Rolling Viewport)
// =============================================================================

BUILD_VIEWPORT_MAX_LINES :: 8
BUILD_LINE_CAP           :: 1024
BUILD_DRAW_INTERVAL_NS   :: i64(60_000_000) // 60 ms
BUILD_MAX_ACTIVE_STAGES  :: 16

Ansi_Parse_State :: enum u8 {
	Normal,
	Esc,
	Esc_Charset,
	CSI,
	OSC,
	OSC_Esc,
}

// Flat per-stage live progress slot (zero heap allocations).
Build_Stage_Slot :: struct {
	active:        bool,
	stage_index:   int,
	stage_buf:     [64]u8,
	stage_len:     int,
	inst_buf:      [256]u8,
	inst_len:      int,
	step_num:      int,
	step_total:    int,
	step_start_ns: i64,

	ansi_state:    Ansi_Parse_State,
	cr_pending:    bool,
	cur_line:      [BUILD_LINE_CAP]u8,
	cur_len:       int,
	ring_lines:    [BUILD_VIEWPORT_MAX_LINES][BUILD_LINE_CAP]u8,
	ring_lens:     [BUILD_VIEWPORT_MAX_LINES]int,
	ring_head:     int,
	ring_count:    int,
}

// Flat, zero-heap-allocation build progress renderer supporting:
// - TTY mode (--progress=auto on a TTY): BuildKit-style live rolling viewport (up to 8
//   width-clamped sanitized lines + elapsed timer across 1 or more concurrent active stages),
//   freezing completed stages cleanly above the live viewport and keeping recent output lines
//   visible on FAILED.
// - Plain / piped mode (--progress=plain or non-TTY): mutex-serialized ANSI/CR-sanitized
//   output with per-stage line buffers (no partial-line interleaving) and zero cursor sequences.
Build_Progress_Renderer :: struct {
	mu:                   sync.Mutex,
	quiet:                bool,
	is_tty:               bool,
	term_cols:            int,
	max_viewport_lines:   int,
	draw_interval_ns:     i64,

	// Injectable hooks for deterministic unit testing.
	write_fn:             Progress_Write_Proc,
	write_userdata:       rawptr,
	clock_fn:             Progress_Clock_Proc,
	clock_userdata:       rawptr,

	// Active stage slots & viewport accounting (fixed buffers, zero heap allocations).
	slots:                [BUILD_MAX_ACTIVE_STAGES]Build_Stage_Slot,
	active_count:         int,
	last_stage_slot:      int,
	saw_concurrent:       bool,
	last_draw_ns:         i64,
	viewport_drawn_lines: int,
}

@(private = "file")
get_stderr_terminal_cols :: proc() -> int {
	ws: vmm.Winsize
	if darwin.syscall_ioctl(c.int(posix.STDERR_FILENO), darwin.TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
		return max(int(ws.ws_col), 20)
	}
	if darwin.syscall_ioctl(c.int(posix.STDOUT_FILENO), darwin.TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
		return max(int(ws.ws_col), 20)
	}
	return 80
}

build_progress_renderer_init :: proc(quiet: bool, mode: Progress_Mode) -> Build_Progress_Renderer {
	eff_quiet := quiet || mode == .Quiet
	is_tty := false if (eff_quiet || mode == .Plain) else bool(posix.isatty(posix.STDERR_FILENO))
	cols := get_stderr_terminal_cols() if is_tty else 80
	return Build_Progress_Renderer{
		quiet              = eff_quiet,
		is_tty             = is_tty,
		term_cols          = cols,
		max_viewport_lines = BUILD_VIEWPORT_MAX_LINES,
		draw_interval_ns   = BUILD_DRAW_INTERVAL_NS,
	}
}

@(private = "file")
build_renderer_now_ns :: proc(r: ^Build_Progress_Renderer) -> i64 {
	if r.clock_fn != nil {
		return r.clock_fn(r.clock_userdata)
	}
	return time.tick_now()._nsec
}

@(private = "file")
build_renderer_write :: proc(r: ^Build_Progress_Renderer, data: []u8) {
	if len(data) == 0 {
		return
	}
	if r.write_fn != nil {
		r.write_fn(r.write_userdata, data)
		return
	}
	os.write(os.stderr, data)
}

@(private = "file")
build_renderer_write_str :: proc(r: ^Build_Progress_Renderer, s: string) {
	build_renderer_write(r, transmute([]u8)s)
}

@(private = "file")
build_format_duration :: proc(buf: []u8, duration_ms: f64) -> string {
	if duration_ms < 1000.0 {
		return fmt.bprintf(buf, "%.1fms", max(duration_ms, 0.0))
	}
	return fmt.bprintf(buf, "%.1fs", duration_ms / 1000.0)
}

// Collapses embedded newlines/tabs/control bytes into single spaces so step headers are
// strictly single-line (critical for exact TTY cursor-up line accounting).
@(private = "file")
build_sanitize_single_line :: proc(dst: []u8, src: string) -> int {
	out := 0
	prev_space := false
	for i := 0; i < len(src) && out < len(dst); i += 1 {
		ch := src[i]
		if ch == '\r' || ch == '\n' || ch == '\t' || ch == ' ' {
			if out > 0 && !prev_space {
				dst[out] = ' '
				out += 1
				prev_space = true
			}
			continue
		}
		if ch < 0x20 || ch == 0x7F {
			continue
		}
		dst[out] = ch
		out += 1
		prev_space = false
	}
	for out > 0 && dst[out - 1] == ' ' {
		out -= 1
	}
	return out
}

// Clamps a sanitized single-line UTF-8 string to at most `max_cols` display columns,
// appending "..." when truncated. Never splits a multi-byte UTF-8 sequence.
build_clamp_line :: proc(dst: []u8, src: string, max_cols: int) -> string {
	if max_cols <= 0 || len(dst) == 0 {
		return ""
	}
	limit := min(max_cols, len(dst))

	// Count UTF-8 codepoints (non-continuation bytes) to see if clamping is needed.
	cols := 0
	for i := 0; i < len(src); i += 1 {
		if (src[i] & 0xC0) != 0x80 {
			cols += 1
		}
	}
	if cols <= max_cols && len(src) <= len(dst) {
		copy(dst, src)
		return string(dst[:len(src)])
	}

	add_dots := max_cols >= 4 && len(dst) >= 4
	target_cols := max_cols - 3 if add_dots else max_cols
	target_bytes := len(dst) - 3 if add_dots else len(dst)

	out_bytes := 0
	used_cols := 0
	i := 0
	for i < len(src) {
		// Determine UTF-8 sequence length.
		b0 := src[i]
		seq_len := 1
		if (b0 & 0xE0) == 0xC0 {
			seq_len = 2
		} else if (b0 & 0xF0) == 0xE0 {
			seq_len = 3
		} else if (b0 & 0xF8) == 0xF0 {
			seq_len = 4
		}
		if i + seq_len > len(src) {
			seq_len = len(src) - i
		}
		if used_cols + 1 > target_cols || out_bytes + seq_len > target_bytes {
			break
		}
		for k in 0 ..< seq_len {
			dst[out_bytes + k] = src[i + k]
		}
		out_bytes += seq_len
		used_cols += 1
		i += seq_len
	}
	if add_dots {
		dst[out_bytes] = '.'
		dst[out_bytes + 1] = '.'
		dst[out_bytes + 2] = '.'
		out_bytes += 3
	}
	_ = limit
	return string(dst[:out_bytes])
}

@(private = "file")
build_renderer_reset_step_bufs :: proc(slot: ^Build_Stage_Slot) {
	slot.ansi_state = .Normal
	slot.cr_pending = false
	slot.cur_len = 0
	slot.ring_head = 0
	slot.ring_count = 0
}

@(private = "file")
build_renderer_find_or_alloc_slot :: proc(r: ^Build_Progress_Renderer, stage_idx: int, stage_name: string, create: bool) -> int {
	if len(stage_name) > 0 {
		for i in 0 ..< BUILD_MAX_ACTIVE_STAGES {
			if r.slots[i].active && r.slots[i].stage_index == stage_idx &&
				string(r.slots[i].stage_buf[:r.slots[i].stage_len]) == stage_name {
				return i
			}
		}
	} else if r.last_stage_slot >= 0 && r.last_stage_slot < BUILD_MAX_ACTIVE_STAGES && r.slots[r.last_stage_slot].active {
		return r.last_stage_slot
	} else {
		for i in 0 ..< BUILD_MAX_ACTIVE_STAGES {
			if r.slots[i].active && r.slots[i].stage_index == stage_idx {
				return i
			}
		}
	}
	if !create {
		return -1
	}
	for i in 0 ..< BUILD_MAX_ACTIVE_STAGES {
		if !r.slots[i].active {
			r.slots[i].active = true
			r.slots[i].stage_index = stage_idx
			r.slots[i].stage_len = build_sanitize_single_line(r.slots[i].stage_buf[:], stage_name)
			build_renderer_reset_step_bufs(&r.slots[i])
			r.active_count += 1
			if r.active_count > 1 {
				r.saw_concurrent = true
			}
			return i
		}
	}
	return 0
}

@(private = "file")
build_renderer_release_slot :: proc(r: ^Build_Progress_Renderer, slot_idx: int) {
	if slot_idx < 0 || slot_idx >= BUILD_MAX_ACTIVE_STAGES || !r.slots[slot_idx].active {
		return
	}
	r.slots[slot_idx].active = false
	build_renderer_reset_step_bufs(&r.slots[slot_idx])
	if r.active_count > 0 {
		r.active_count -= 1
	}
}

@(private = "file")
build_renderer_push_ring_line :: proc(r: ^Build_Progress_Renderer, slot: ^Build_Stage_Slot, line: []u8) {
	cap_lines := r.max_viewport_lines
	if cap_lines <= 0 || cap_lines > BUILD_VIEWPORT_MAX_LINES {
		cap_lines = BUILD_VIEWPORT_MAX_LINES
	}
	pos: int
	if slot.ring_count < cap_lines {
		pos = (slot.ring_head + slot.ring_count) % cap_lines
		slot.ring_count += 1
	} else {
		pos = slot.ring_head
		slot.ring_head = (slot.ring_head + 1) % cap_lines
	}
	n := min(len(line), BUILD_LINE_CAP)
	copy(slot.ring_lines[pos][:n], line[:n])
	slot.ring_lens[pos] = n
}

@(private = "file")
build_renderer_emit_plain_line :: proc(r: ^Build_Progress_Renderer, slot: ^Build_Stage_Slot, line: []u8) {
	out: [BUILD_LINE_CAP + 80]u8
	prefix_len := 0
	if r.saw_concurrent && slot != nil && slot.stage_len > 0 {
		p := fmt.bprintf(out[:72], "[%s] | ", string(slot.stage_buf[:slot.stage_len]))
		prefix_len = len(p)
	} else {
		copy(out[:4], "  | ")
		prefix_len = 4
	}
	n := min(len(line), BUILD_LINE_CAP)
	copy(out[prefix_len : prefix_len + n], line[:n])
	out[prefix_len + n] = '\n'
	build_renderer_write(r, out[:prefix_len + n + 1])
}

// Feeds raw guest bytes through the ANSI CSI/OSC stripper & CR line-overwrite sanitizer.
// Returns true if any visible content changed.
@(private = "file")
build_renderer_feed_bytes :: proc(r: ^Build_Progress_Renderer, slot: ^Build_Stage_Slot, data: []u8) -> bool {
	changed := false
	for b in data {
		switch slot.ansi_state {
		case .Normal:
			if b == 0x1B { // ESC
				slot.ansi_state = .Esc
				continue
			}
			if b == '\r' {
				slot.cr_pending = true
				continue
			}
			if b == '\n' {
				slot.cr_pending = false
				if r.is_tty {
					build_renderer_push_ring_line(r, slot, slot.cur_line[:slot.cur_len])
				} else {
					build_renderer_emit_plain_line(r, slot, slot.cur_line[:slot.cur_len])
				}
				slot.cur_len = 0
				changed = true
				continue
			}
			if slot.cr_pending {
				// Bare '\r' followed by non-'\n' overwrites the current line cleanly.
				slot.cur_len = 0
				slot.cr_pending = false
				changed = true
			}
			if b == '\b' {
				if slot.cur_len > 0 {
					slot.cur_len -= 1
					changed = true
				}
				continue
			}
			if b == '\t' {
				for _ in 0 ..< 4 {
					if slot.cur_len < BUILD_LINE_CAP {
						slot.cur_line[slot.cur_len] = ' '
						slot.cur_len += 1
					}
				}
				changed = true
				continue
			}
			if b < 0x20 || b == 0x7F {
				continue
			}
			if slot.cur_len < BUILD_LINE_CAP {
				slot.cur_line[slot.cur_len] = b
				slot.cur_len += 1
				changed = true
			}

		case .Esc:
			if b == '[' {
				slot.ansi_state = .CSI
			} else if b == ']' {
				slot.ansi_state = .OSC
			} else if b == '(' || b == ')' || b == '*' || b == '+' {
				slot.ansi_state = .Esc_Charset
			} else {
				slot.ansi_state = .Normal
			}

		case .Esc_Charset:
			slot.ansi_state = .Normal

		case .CSI:
			// CSI terminates on final byte in 0x40..0x7E.
			if b >= 0x40 && b <= 0x7E {
				slot.ansi_state = .Normal
			}

		case .OSC:
			if b == 0x07 { // BEL
				slot.ansi_state = .Normal
			} else if b == 0x1B {
				slot.ansi_state = .OSC_Esc
			}

		case .OSC_Esc:
			if b == '\\' {
				slot.ansi_state = .Normal
			} else {
				slot.ansi_state = .OSC
			}
		}
	}
	return changed
}

@(private = "file")
build_renderer_draw_tty_viewport :: proc(r: ^Build_Progress_Renderer, now_ns: i64) {
	if !r.is_tty || r.active_count <= 0 {
		return
	}
	cols := r.term_cols if r.term_cols >= 20 else 80
	cap_lines := r.max_viewport_lines
	if cap_lines <= 0 || cap_lines > BUILD_VIEWPORT_MAX_LINES {
		cap_lines = BUILD_VIEWPORT_MAX_LINES
	}
	per_stage_cap := cap_lines if r.active_count <= 1 else max(2, cap_lines / r.active_count)

	frame: [32 * 1024]u8
	pos := 0
	append_str := proc(dst: []u8, pos: ^int, s: string) {
		n := min(len(s), len(dst) - pos^)
		if n > 0 {
			copy(dst[pos^ : pos^ + n], s[:n])
			pos^ += n
		}
	}

	// Erase previous viewport in-place (cursor sits on line below last drawn line).
	if r.viewport_drawn_lines > 0 {
		ebuf: [32]u8
		es := fmt.bprintf(ebuf[:], "\x1b[%dA\r\x1b[J", r.viewport_drawn_lines)
		append_str(frame[:], &pos, es)
	}

	dur_buf: [32]u8
	hdr_raw: [512]u8
	hdr_clamped_buf: [512]u8
	line_raw: [BUILD_LINE_CAP + 8]u8
	line_clamped_buf: [BUILD_LINE_CAP + 8]u8
	drawn := 0

	for s_idx in 0 ..< BUILD_MAX_ACTIVE_STAGES {
		slot := &r.slots[s_idx]
		if !slot.active {
			continue
		}
		elapsed_ms := f64(max(now_ns - slot.step_start_ns, 0)) / 1_000_000.0
		dur_s := build_format_duration(dur_buf[:], elapsed_ms)
		hdr_s := fmt.bprintf(
			hdr_raw[:],
			"[%s %d/%d] %s (%s)",
			string(slot.stage_buf[:slot.stage_len]),
			slot.step_num,
			slot.step_total,
			string(slot.inst_buf[:slot.inst_len]),
			dur_s,
		)
		hdr_clamped := build_clamp_line(hdr_clamped_buf[:], hdr_s, cols)
		append_str(frame[:], &pos, hdr_clamped)
		append_str(frame[:], &pos, "\n")
		drawn += 1

		has_partial := slot.cur_len > 0
		total_avail := slot.ring_count + (1 if has_partial else 0)
		skip := max(total_avail - per_stage_cap, 0)

		for i := skip; i < total_avail; i += 1 {
			copy(line_raw[:4], "  | ")
			content_len := 0
			if i < slot.ring_count {
				ring_pos := (slot.ring_head + i) % cap_lines
				content_len = slot.ring_lens[ring_pos]
				copy(line_raw[4 : 4 + content_len], slot.ring_lines[ring_pos][:content_len])
			} else {
				content_len = slot.cur_len
				copy(line_raw[4 : 4 + content_len], slot.cur_line[:content_len])
			}
			clamped := build_clamp_line(line_clamped_buf[:], string(line_raw[:4 + content_len]), cols)
			append_str(frame[:], &pos, clamped)
			append_str(frame[:], &pos, "\n")
			drawn += 1
		}
	}

	build_renderer_write(r, frame[:pos])
	r.viewport_drawn_lines = drawn
	r.last_draw_ns = now_ns
}

@(private = "file")
build_renderer_erase_tty_viewport :: proc(r: ^Build_Progress_Renderer) {
	if !r.is_tty || r.viewport_drawn_lines <= 0 {
		return
	}
	ebuf: [32]u8
	es := fmt.bprintf(ebuf[:], "\x1b[%dA\r\x1b[J", r.viewport_drawn_lines)
	build_renderer_write_str(r, es)
	r.viewport_drawn_lines = 0
}

// Ensures any partial buffered line or open viewport is finalized before printing final error/status.
build_progress_finish :: proc(r: ^Build_Progress_Renderer) {
	if r == nil || r.quiet {
		return
	}
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)
	if r.active_count <= 0 {
		return
	}
	if r.is_tty {
		// Leave the last rendered lines visible if a step exited unexpectedly.
		build_renderer_draw_tty_viewport(r, build_renderer_now_ns(r))
		r.viewport_drawn_lines = 0
	} else {
		for i in 0 ..< BUILD_MAX_ACTIVE_STAGES {
			slot := &r.slots[i]
			if slot.active && slot.cur_len > 0 {
				build_renderer_emit_plain_line(r, slot, slot.cur_line[:slot.cur_len])
				slot.cur_len = 0
			}
		}
	}
	for i in 0 ..< BUILD_MAX_ACTIVE_STAGES {
		r.slots[i].active = false
		build_renderer_reset_step_bufs(&r.slots[i])
	}
	r.active_count = 0
}

build_progress_cb :: proc(user_data: rawptr, ev: build.Build_Progress_Event) {
	r := cast(^Build_Progress_Renderer)user_data
	if r == nil || r.quiet {
		return
	}
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)

	line_buf: [512]u8
	clamp_buf: [512]u8
	dur_buf: [32]u8

	switch ev.kind {
	case .Stage_Start:
		if r.is_tty && r.viewport_drawn_lines > 0 {
			build_renderer_erase_tty_viewport(r)
		}
		inst_clean_buf: [256]u8
		n_inst := build_sanitize_single_line(inst_clean_buf[:], ev.instruction)
		s := fmt.bprintf(line_buf[:], "\n==> [%s] %s\n", ev.stage_name, string(inst_clean_buf[:n_inst]))
		build_renderer_write_str(r, s)
		if r.is_tty && r.active_count > 0 {
			build_renderer_draw_tty_viewport(r, build_renderer_now_ns(r))
		}

	case .Step_Start:
		slot_idx := build_renderer_find_or_alloc_slot(r, ev.stage_index, ev.stage_name, true)
		slot := &r.slots[slot_idx]
		r.last_stage_slot = slot_idx
		build_renderer_reset_step_bufs(slot)
		slot.stage_index = ev.stage_index
		slot.stage_len = build_sanitize_single_line(slot.stage_buf[:], ev.stage_name)
		slot.inst_len = build_sanitize_single_line(slot.inst_buf[:], ev.instruction)
		slot.step_num = ev.step_num
		slot.step_total = ev.step_total
		now_ns := build_renderer_now_ns(r)
		slot.step_start_ns = now_ns

		if r.is_tty {
			build_renderer_draw_tty_viewport(r, now_ns)
		} else {
			s := fmt.bprintf(
				line_buf[:],
				"[%s %d/%d] %s\n",
				string(slot.stage_buf[:slot.stage_len]),
				ev.step_num,
				ev.step_total,
				string(slot.inst_buf[:slot.inst_len]),
			)
			build_renderer_write_str(r, s)
		}

	case .Step_Cached:
		slot_idx := build_renderer_find_or_alloc_slot(r, ev.stage_index, ev.stage_name, false)
		inst_s := ev.instruction
		if slot_idx >= 0 {
			inst_s = string(r.slots[slot_idx].inst_buf[:r.slots[slot_idx].inst_len])
		}
		if r.is_tty {
			build_renderer_erase_tty_viewport(r)
			cols := r.term_cols if r.term_cols >= 20 else 80
			raw_s := fmt.bprintf(line_buf[:], "[%s %d/%d] CACHED %s", ev.stage_name, ev.step_num, ev.step_total, inst_s)
			clamped := build_clamp_line(clamp_buf[:], raw_s, cols)
			build_renderer_write_str(r, clamped)
			build_renderer_write_str(r, "\n")
			build_renderer_release_slot(r, slot_idx)
			if r.active_count > 0 {
				build_renderer_draw_tty_viewport(r, build_renderer_now_ns(r))
			}
		} else {
			inst_clean_buf: [256]u8
			n_inst := build_sanitize_single_line(inst_clean_buf[:], ev.instruction)
			s := fmt.bprintf(line_buf[:], "[%s %d/%d] CACHED %s\n", ev.stage_name, ev.step_num, ev.step_total, string(inst_clean_buf[:n_inst]))
			build_renderer_write_str(r, s)
			build_renderer_release_slot(r, slot_idx)
		}

	case .Step_Output:
		if len(ev.output) == 0 {
			return
		}
		slot_idx := build_renderer_find_or_alloc_slot(r, ev.stage_index, ev.stage_name, false)
		if slot_idx < 0 {
			return
		}
		slot := &r.slots[slot_idx]
		changed := build_renderer_feed_bytes(r, slot, ev.output)
		if r.is_tty && r.active_count > 0 {
			now_ns := build_renderer_now_ns(r)
			interval := r.draw_interval_ns if r.draw_interval_ns > 0 else BUILD_DRAW_INTERVAL_NS
			if changed && (r.last_draw_ns == 0 || now_ns - r.last_draw_ns >= interval) {
				build_renderer_draw_tty_viewport(r, now_ns)
			}
		}

	case .Step_Done:
		slot_idx := build_renderer_find_or_alloc_slot(r, ev.stage_index, ev.stage_name, false)
		inst_s := ev.instruction
		if slot_idx >= 0 {
			inst_s = string(r.slots[slot_idx].inst_buf[:r.slots[slot_idx].inst_len])
		}
		dur_s := build_format_duration(dur_buf[:], ev.duration_ms)
		if r.is_tty {
			build_renderer_erase_tty_viewport(r)
			if !ev.cached {
				cols := r.term_cols if r.term_cols >= 20 else 80
				raw_s := fmt.bprintf(line_buf[:], "[%s %d/%d] DONE (%s) %s", ev.stage_name, ev.step_num, ev.step_total, dur_s, inst_s)
				clamped := build_clamp_line(clamp_buf[:], raw_s, cols)
				build_renderer_write_str(r, clamped)
				build_renderer_write_str(r, "\n")
			}
			build_renderer_release_slot(r, slot_idx)
			if r.active_count > 0 {
				build_renderer_draw_tty_viewport(r, build_renderer_now_ns(r))
			}
		} else {
			if slot_idx >= 0 && r.slots[slot_idx].cur_len > 0 {
				build_renderer_emit_plain_line(r, &r.slots[slot_idx], r.slots[slot_idx].cur_line[:r.slots[slot_idx].cur_len])
				r.slots[slot_idx].cur_len = 0
			}
			if !ev.cached {
				s := fmt.bprintf(line_buf[:], "[%s %d/%d] DONE (%s)\n", ev.stage_name, ev.step_num, ev.step_total, dur_s)
				build_renderer_write_str(r, s)
			}
			build_renderer_release_slot(r, slot_idx)
		}

	case .Step_Failed:
		slot_idx := build_renderer_find_or_alloc_slot(r, ev.stage_index, ev.stage_name, false)
		dur_s := build_format_duration(dur_buf[:], ev.duration_ms)
		if r.is_tty {
			// Erase live viewport, print the failed stage's recent lines permanently, then redraw any sibling stages.
			build_renderer_erase_tty_viewport(r)
			if slot_idx >= 0 {
				slot := &r.slots[slot_idx]
				cols := r.term_cols if r.term_cols >= 20 else 80
				cap_lines := r.max_viewport_lines
				if cap_lines <= 0 || cap_lines > BUILD_VIEWPORT_MAX_LINES {
					cap_lines = BUILD_VIEWPORT_MAX_LINES
				}
				has_partial := slot.cur_len > 0
				total_avail := slot.ring_count + (1 if has_partial else 0)
				skip := max(total_avail - cap_lines, 0)
				line_raw: [BUILD_LINE_CAP + 8]u8
				for i := skip; i < total_avail; i += 1 {
					copy(line_raw[:4], "  | ")
					content_len := 0
					if i < slot.ring_count {
						ring_pos := (slot.ring_head + i) % cap_lines
						content_len = slot.ring_lens[ring_pos]
						copy(line_raw[4 : 4 + content_len], slot.ring_lines[ring_pos][:content_len])
					} else {
						content_len = slot.cur_len
						copy(line_raw[4 : 4 + content_len], slot.cur_line[:content_len])
					}
					clamped := build_clamp_line(clamp_buf[:], string(line_raw[:4 + content_len]), cols)
					build_renderer_write_str(r, clamped)
					build_renderer_write_str(r, "\n")
				}
			}
			s := fmt.bprintf(line_buf[:], "[%s %d/%d] FAILED (%s)\n", ev.stage_name, ev.step_num, ev.step_total, dur_s)
			build_renderer_write_str(r, s)
			build_renderer_release_slot(r, slot_idx)
			if r.active_count > 0 {
				build_renderer_draw_tty_viewport(r, build_renderer_now_ns(r))
			}
		} else {
			if slot_idx >= 0 && r.slots[slot_idx].cur_len > 0 {
				build_renderer_emit_plain_line(r, &r.slots[slot_idx], r.slots[slot_idx].cur_line[:r.slots[slot_idx].cur_len])
				r.slots[slot_idx].cur_len = 0
			}
			s := fmt.bprintf(line_buf[:], "[%s %d/%d] FAILED (%s)\n", ev.stage_name, ev.step_num, ev.step_total, dur_s)
			build_renderer_write_str(r, s)
			build_renderer_release_slot(r, slot_idx)
		}

	case .Export_Start:
		if r.is_tty && r.viewport_drawn_lines > 0 {
			build_renderer_erase_tty_viewport(r)
		}
		s := fmt.bprintf(line_buf[:], "\n==> [exporting] writing %d OCI layer(s) to local store...\n", ev.layer_count)
		build_renderer_write_str(r, s)

	case .Export_Done:
		dur_s := build_format_duration(dur_buf[:], ev.duration_ms)
		s := fmt.bprintf(line_buf[:], "==> [exporting] DONE %s (%d layers, %s)\n", ev.digest, ev.layer_count, dur_s)
		build_renderer_write_str(r, s)
	}
}

// =============================================================================
// MicroVM RUN Executor & Base Image Puller Callbacks
// =============================================================================

@(private = "file")
Build_VM_Ctx :: struct {
	kernel_path:          string,
	initrd_path:          string,
	exe_path:             string,
	run_tmp_dir:          string,
	cpus:                 u32,
	mem_mib:              u64,
	verbose_boot:         bool,
	in_process_vm_active: bool,
	subproc_seq:          u64,
}

Build_Run_Subproc_Bind_Mount :: struct {
	host_path:  string `json:"host_path"`,
	guest_path: string `json:"guest_path"`,
	read_only:  bool   `json:"read_only"`,
	is_file:    bool   `json:"is_file"`,
}

Build_Run_Subproc_Tmpfs_Mount :: struct {
	guest_path: string `json:"guest_path"`,
	size:       string `json:"size"`,
	read_only:  bool   `json:"read_only"`,
}

Build_Run_Subproc_Spec :: struct {
	kernel_path:        string                          `json:"kernel_path"`,
	initrd_path:        string                          `json:"initrd_path"`,
	rootfs_path:        string                          `json:"rootfs_path"`,
	upper_rootfs_path:  string                          `json:"upper_rootfs_path"`,
	lower_rootfs_paths: []string                        `json:"lower_rootfs_paths"`,
	result_path:       string                          `json:"result_path"`,
	cpus:              u32                             `json:"cpus"`,
	mem_mib:           u64                             `json:"mem_mib"`,
	verbose_boot:      bool                            `json:"verbose_boot"`,
	workdir:           string                          `json:"workdir"`,
	user:              string                          `json:"user"`,
	disable_net:       bool                            `json:"disable_net"`,
	use_rosetta:       bool                            `json:"use_rosetta"`,
	argv:              []string                        `json:"argv"`,
	env:               []string                        `json:"env"`,
	mounts:            []Build_Run_Subproc_Bind_Mount  `json:"mounts"`,
	tmpfs_mounts:      []Build_Run_Subproc_Tmpfs_Mount `json:"tmpfs_mounts"`,
}

Build_Run_Subproc_Result :: struct {
	ok:        bool   `json:"ok"`,
	exit_code: int    `json:"exit_code"`,
	err_msg:   string `json:"err_msg"`,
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
build_write_all_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, raw_data(data[off:]), uint(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		off += int(n)
	}
	return true
}

// Creates a dedicated 0700 directory for a subprocess RUN spec/result pair and returns
// an open O_DIRECTORY|O_NOFOLLOW dirfd alongside the spec/result paths.
@(private)
prepare_build_run_subproc_dir :: proc(
	base_tmp_dir: string,
	seq: u64,
	allocator: mem.Allocator,
) -> (run_dir: string, dir_fd: posix.FD, spec_name: string, spec_path: string, res_path: string, ok: bool) {
	tmp_dir := base_tmp_dir if len(base_tmp_dir) > 0 else "/tmp"
	if !os.is_dir(tmp_dir) {
		_ = os.make_directory_all(tmp_dir)
	}
	pid := os.get_pid()
	trimmed := strings.trim_right(tmp_dir, "/")
	run_dir = fmt.aprintf("%s/dokar-run-%d-%d", trimmed, pid, seq, allocator = allocator)
	crun_dir := strings.clone_to_cstring(run_dir, context.temp_allocator)
	if posix.mkdir(crun_dir, transmute(posix.mode_t)u16(0o700)) != .OK {
		delete(run_dir, allocator)
		return "", -1, "", "", "", false
	}
	dir_fd = posix.open(crun_dir, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir_fd < 0 {
		_ = os.remove_all(run_dir)
		delete(run_dir, allocator)
		return "", -1, "", "", "", false
	}
	_ = posix.fchmod(dir_fd, transmute(posix.mode_t)u16(0o700))
	spec_name = fmt.aprintf("dokar-run-spec-%d-%d.json", pid, seq, allocator = allocator)
	spec_path = fmt.aprintf("%s/%s", run_dir, spec_name, allocator = allocator)
	res_path = fmt.aprintf("%s/dokar-run-res-%d-%d.json", run_dir, pid, seq, allocator = allocator)
	return run_dir, dir_fd, spec_name, spec_path, res_path, true
}

// Atomically creates a 0600 file inside `dir_fd` using O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC.
@(private)
write_private_run_spec_file :: proc(dir_fd: posix.FD, file_name: string, data: []u8) -> bool {
	if dir_fd < 0 || len(file_name) == 0 {
		return false
	}
	cname := strings.clone_to_cstring(file_name, context.temp_allocator)
	fd := posix.openat(dir_fd, cname, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		return false
	}
	wok := build_write_all_fd(fd, data)
	_ = posix.fchmod(fd, transmute(posix.mode_t)u16(0o600))
	posix.close(fd)
	if !wok {
		_ = posix.unlinkat(dir_fd, cname, {})
		return false
	}
	return true
}

@(private = "file")
build_microvm_run_step_subprocess :: proc(
	vm: ^Build_VM_Ctx,
	req: build.Run_Step_Request,
	allocator: mem.Allocator,
) -> build.Run_Step_Result {
	tmp_dir := vm.run_tmp_dir if len(vm.run_tmp_dir) > 0 else "/tmp"
	seq := sync.atomic_add(&vm.subproc_seq, 1) + 1
	run_dir, dir_fd, spec_name, spec_path, res_path, dir_ok := prepare_build_run_subproc_dir(tmp_dir, seq, allocator)
	if !dir_ok {
		return build.Run_Step_Result{exit_code = 1, err_msg = strings.clone("failed to create private _build-run directory", allocator), ok = false}
	}
	defer {
		_ = os.remove_all(run_dir)
		delete(run_dir, allocator)
		delete(spec_name, allocator)
		delete(spec_path, allocator)
		delete(res_path, allocator)
	}

	bm_list := make([]Build_Run_Subproc_Bind_Mount, len(req.mounts), allocator)
	defer delete(bm_list, allocator)
	for m, i in req.mounts {
		bm_list[i] = Build_Run_Subproc_Bind_Mount{
			host_path  = m.host_path,
			guest_path = m.guest_path,
			read_only  = m.read_only,
			is_file    = m.is_file,
		}
	}
	tm_list := make([]Build_Run_Subproc_Tmpfs_Mount, len(req.tmpfs_mounts), allocator)
	defer delete(tm_list, allocator)
	for tm, i in req.tmpfs_mounts {
		tm_list[i] = Build_Run_Subproc_Tmpfs_Mount{
			guest_path = tm.guest_path,
			size       = tm.size,
			read_only  = tm.read_only,
		}
	}

	spec := Build_Run_Subproc_Spec{
		kernel_path        = vm.kernel_path,
		initrd_path        = vm.initrd_path,
		rootfs_path        = req.rootfs_path,
		upper_rootfs_path  = req.upper_rootfs_path,
		lower_rootfs_paths = req.lower_rootfs_paths,
		result_path       = res_path,
		cpus              = vm.cpus,
		mem_mib           = vm.mem_mib,
		verbose_boot      = vm.verbose_boot,
		workdir           = req.workdir,
		user              = req.user,
		disable_net       = req.disable_net,
		use_rosetta       = req.use_rosetta,
		argv              = req.argv,
		env               = req.env,
		mounts            = bm_list,
		tmpfs_mounts      = tm_list,
	}
	spec_json, merr := json.marshal(spec, {}, allocator)
	if merr != nil {
		posix.close(dir_fd)
		return build.Run_Step_Result{exit_code = 1, err_msg = strings.clone("failed to marshal _build-run spec", allocator), ok = false}
	}
	defer delete(spec_json, allocator)
	wrote_spec := write_private_run_spec_file(dir_fd, spec_name, spec_json)
	posix.close(dir_fd)
	if !wrote_spec {
		return build.Run_Step_Result{exit_code = 1, err_msg = strings.clone("failed to write _build-run spec", allocator), ok = false}
	}

	pipe_r, pipe_w, perr := os.pipe()
	if perr != nil {
		return build.Run_Step_Result{exit_code = 1, err_msg = strings.clone("failed to create pipe for parallel RUN microVM", allocator), ok = false}
	}

	cmd := [?]string{vm.exe_path, "_build-run", spec_path}
	proc_h, serr := os.process_start(os.Process_Desc{
		command = cmd[:],
		stdout  = pipe_w,
		stderr  = os.stderr if vm.verbose_boot else pipe_w,
	})
	_ = os.close(pipe_w)
	if serr != nil {
		_ = os.close(pipe_r)
		return build.Run_Step_Result{exit_code = 1, err_msg = fmt.aprintf("failed to launch parallel RUN microVM helper: %v", serr, allocator = allocator), ok = false}
	}

	buf: [4096]u8
	for {
		n, rerr := os.read(pipe_r, buf[:])
		if n > 0 && req.output_cb != nil {
			req.output_cb(req.output_userdata, buf[:n])
		}
		if n <= 0 || rerr != nil {
			break
		}
	}
	_ = os.close(pipe_r)
	_, _ = os.process_wait(proc_h)

	res_raw, rrerr := os.read_entire_file(res_path, allocator)
	if rrerr != nil {
		return build.Run_Step_Result{exit_code = 1, err_msg = strings.clone("parallel RUN microVM helper exited without writing result", allocator), ok = false}
	}
	defer delete(res_raw, allocator)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	parsed: Build_Run_Subproc_Result
	if uerr := json.unmarshal(res_raw, &parsed, .JSON, a); uerr != nil {
		return build.Run_Step_Result{exit_code = 1, err_msg = strings.clone("failed to parse parallel RUN microVM result", allocator), ok = false}
	}
	return build.Run_Step_Result{
		exit_code = parsed.exit_code,
		err_msg   = strings.clone(parsed.err_msg, allocator) if len(parsed.err_msg) > 0 else "",
		ok        = parsed.ok,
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
	// Apple Silicon Hypervisor.framework permits at most one active hv_vm_create() per process.
	// Run the first active VM directly in-process (zero fork overhead) and isolate any concurrent
	// sibling stage RUN step in a short-lived `dokar _build-run` child process.
	_, acquired_in_proc := sync.atomic_compare_exchange_strong(&vm.in_process_vm_active, false, true)
	if !acquired_in_proc {
		if len(vm.exe_path) > 0 {
			return build_microvm_run_step_subprocess(vm, req, allocator)
		}
		// Fallback if exe_path unavailable: spin-wait for in-process slot.
		for {
			_, ok_slot := sync.atomic_compare_exchange_strong(&vm.in_process_vm_active, false, true)
			if ok_slot do break
			time.sleep(5 * time.Millisecond)
		}
	}
	defer sync.atomic_store(&vm.in_process_vm_active, false)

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
			cache_mode = true,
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

	use_overlay_upper := len(req.upper_rootfs_path) > 0
	cfg := vmm.Boot_Config{
		kernel_path        = vm.kernel_path,
		initrd_path        = vm.initrd_path,
		rootfs_path        = req.rootfs_path,
		upper_rootfs_path  = req.upper_rootfs_path,
		extra_lower_paths  = req.lower_rootfs_paths,
		cmdline           = RUN_CMDLINE_VERBOSE if vm.verbose_boot else RUN_CMDLINE_QUIET,
		mem_mib           = vm.mem_mib,
		vcpu_count        = vm.cpus,
		run_mode          = true,
		read_only         = false,
		use_overlay       = use_overlay_upper, // Dual-blk OverlayFS upperdir capture when upper_rootfs_path is set
		enable_net        = !req.disable_net,
		use_rosetta       = req.use_rosetta,
		net_config        = net.Stack_Config{block_host_loopback = true},
		disable_balloon   = true, // Ephemeral build RUN VMs do not need background balloon stats polling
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
build_subproc_stdout_cb :: proc(_: rawptr, data: []u8) {
	if len(data) > 0 {
		_, _ = os.write(os.stdout, data)
	}
}

// Internal helper subcommand `dokar _build-run <spec.json>` used by parallel multi-stage
// `dokar build` to run concurrent ARM64 microVMs in separate Hypervisor.framework processes.
cmd_build_run_internal :: proc(args: []string) -> int {
	if len(args) != 1 || !os.is_file(args[0]) {
		return 2
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	raw, rerr := os.read_entire_file(args[0], a)
	if rerr != nil {
		return 1
	}
	spec: Build_Run_Subproc_Spec
	if uerr := json.unmarshal(raw, &spec, .JSON, a); uerr != nil {
		return 1
	}

	mounts := make([]build.Run_Bind_Mount, len(spec.mounts), a)
	for m, i in spec.mounts {
		mounts[i] = build.Run_Bind_Mount{
			host_path  = m.host_path,
			guest_path = m.guest_path,
			read_only  = m.read_only,
			is_file    = m.is_file,
		}
	}
	tmpfs := make([]build.Run_Tmpfs_Mount, len(spec.tmpfs_mounts), a)
	for tm, i in spec.tmpfs_mounts {
		tmpfs[i] = build.Run_Tmpfs_Mount{
			guest_path = tm.guest_path,
			size       = tm.size,
			read_only  = tm.read_only,
		}
	}

	vm := Build_VM_Ctx{
		kernel_path  = spec.kernel_path,
		initrd_path  = spec.initrd_path,
		cpus         = spec.cpus,
		mem_mib      = spec.mem_mib,
		verbose_boot = spec.verbose_boot,
	}
	step_res := build_microvm_run_step(&vm, build.Run_Step_Request{
		rootfs_path        = spec.rootfs_path,
		upper_rootfs_path  = spec.upper_rootfs_path,
		lower_rootfs_paths = spec.lower_rootfs_paths,
		argv               = spec.argv,
		env               = spec.env,
		workdir           = spec.workdir,
		user              = spec.user,
		mounts            = mounts,
		tmpfs_mounts      = tmpfs,
		disable_net       = spec.disable_net,
		use_rosetta       = spec.use_rosetta,
		output_cb         = build_subproc_stdout_cb,
	}, a)

	out_payload := Build_Run_Subproc_Result{
		ok        = step_res.ok,
		exit_code = step_res.exit_code,
		err_msg   = step_res.err_msg,
	}
	if out_bytes, merr := json.marshal(out_payload, {}, a); merr == nil {
		cres := strings.clone_to_cstring(spec.result_path, a)
		rfd := posix.open(cres, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if rfd >= 0 {
			_ = build_write_all_fd(rfd, out_bytes)
			_ = posix.fchmod(rfd, transmute(posix.mode_t)u16(0o600))
			posix.close(rfd)
		}
	}
	return 0 if step_res.ok else 1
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
	target_os: string,
	target_arch: string,
	platform_explicit: bool,
	allocator: mem.Allocator,
) -> (img: oci.Pulled_Image, err: oci.OCI_Error) {
	pctx := cast(^Build_Pull_Ctx)user_data
	quiet := pctx.quiet if pctx != nil else false
	pmode := pctx.progress_mode if pctx != nil else Progress_Mode.Auto

	if !force_refresh {
		if looked, lerr := oci.lookup_image(store, ref_str, allocator, target_os, target_arch, platform_explicit); lerr == .None {
			return looked, .None
		}
	}

	reporter := progress_reporter_init_stderr(quiet, pmode)
	pull_opts := progress_pull_options(&reporter)
	pull_opts.target_os = target_os
	pull_opts.target_arch = target_arch
	pull_opts.platform_explicit = platform_explicit
	pulled, perr := oci.pull_image(store, ref_str, pull_opts, allocator)
	progress_reporter_finish(&reporter)
	if perr == .None && pulled.fell_back_to_amd64 && !quiet {
		fmt.eprintln(AMD64_FALLBACK_NOTICE)
	}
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
		print_subcommand_usage_err("build [options] <context_path>")
		fmt.eprintf("Run '%s build --help' for all options.\n", cli_prog_name())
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

	exe_path := resolve_canonical_executable_path(context.allocator)
	defer delete(exe_path)

	renderer := build_progress_renderer_init(opts.quiet, eff_progress)
	vm_ctx := Build_VM_Ctx{
		kernel_path  = resolved_kernel,
		initrd_path  = resolved_initrd,
		exe_path     = exe_path,
		run_tmp_dir  = run_tmp_dir,
		cpus         = opts.cpus,
		mem_mib      = opts.mem_mib,
		verbose_boot = opts.verbose_boot,
	}
	pull_ctx := Build_Pull_Ctx{
		quiet         = progress_quiet,
		progress_mode = eff_progress,
	}

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	protected := collect_protected_rootfs_paths(cdir, is_pid_alive, context.allocator)
	defer destroy_protected_rootfs_paths(protected, context.allocator)

	bopts := build.Build_Options{
		dockerfile_content = string(dockerfile_bytes),
		dockerfile_name    = dockerfile_name,
		context_dir        = opts.context_path,
		tags               = opts.tags[:],
		build_args         = opts.build_args[:],
		target             = opts.target,
		platform           = opts.platform,
		platform_explicit  = opts.platform_explicit,
		no_cache           = opts.no_cache,
		pull_always        = opts.pull_always,
		cache_dir          = cache_dir,
		run_tmp_dir        = run_tmp_dir,
		supports_overlay_upper = true,
		run_fn             = build_microvm_run_step,
		run_userdata       = &vm_ctx,
		pull_fn            = build_pull_base_image,
		pull_userdata      = &pull_ctx,
		progress_cb        = build_progress_cb,
		progress_userdata  = &renderer,
		protected_rootfs_paths = protected,
	}

	res := build.execute_build(&store, bopts, context.allocator)
	defer build.build_result_destroy(&res, context.allocator)
	build_progress_finish(&renderer)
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
