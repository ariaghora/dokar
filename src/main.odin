package dokar

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "cpio"
import "ext2"
import "snapshot"
import "net"
import "docker_api"
import "oci"
import "vmm"

DEFAULT_KERNEL_NAME :: "Image"
DEFAULT_INITRD_NAME :: "initramfs.cpio"
DEFAULT_ROOTFS_NAME :: "alpine.img"
LOCAL_CACHE_DIR     :: ".cache"
LOCAL_CACHE_KERNEL  :: ".cache/Image"
LOCAL_CACHE_INITRD  :: ".cache/initramfs.cpio"
LOCAL_CACHE_ROOTFS  :: ".cache/alpine.img"
DEFAULT_CMDLINE     :: "console=ttyAMA0 earlycon=pl011,0x09000000 rdinit=/init panic=-1 random.trust_bootloader=on"
RUN_CMDLINE_QUIET   :: "console=ttyAMA1 rdinit=/init panic=-1 quiet loglevel=0 random.trust_bootloader=on"
RUN_CMDLINE_VERBOSE :: "console=ttyAMA1 earlycon=pl011,0x09010000 rdinit=/init panic=-1 random.trust_bootloader=on"
DEFAULT_MARKER      :: "DOKAR_INIT_OK"
DEFAULT_MEM_MIB     :: u64(2048)
DEFAULT_RUN_CPUS_FALLBACK :: u32(4)
DEFAULT_RUN_CPUS_MIN      :: u32(1)
DEFAULT_RUN_CPUS_MAX      :: u32(8)
DEFAULT_RUN_MEM_MIN_MIB   :: u64(2048)
DEFAULT_RUN_MEM_MAX_MIB   :: u64(4096)
DEFAULT_ROOTFS_MIB  :: u32(64)

TOP_LEVEL_USAGE_BODY_TEMPLATE :: `Usage:
  {PROG} run [options] [image] [--] [command args...]
  {PROG} build [options] <context_path>
  {PROG} builder prune [-a|--all] [-f|--force]
  {PROG} tag <source_image> <target_image>
  {PROG} pull [-q|--quiet] [--platform <os/arch>] <image>
  {PROG} push [-q|--quiet] [--progress auto|plain|json|quiet] <image>
  {PROG} login [-u|--username <user>] [-p|--password <pass> | --password-stdin] [SERVER]
  {PROG} logout [SERVER]
  {PROG} images [-q|--quiet] [--no-trunc] [-f|--filter <k=v>] [--format <tpl>] [repository]
  {PROG} image <ls|rm|tag|push|inspect|prune> [options]
  {PROG} rmi [-f|--force] <image...>
  {PROG} ps [-a|--all] [-n|--last <N>] [-q|--quiet] [--no-trunc] [-f|--filter <k=v>] [--format <tpl>]
  {PROG} start [-a|--attach] [-i|--interactive] <container...>
  {PROG} restart [-t|--time <seconds>] <container...>
  {PROG} exec [-i] [-t] [-d] [-e K[=V]] [--env-file <path>] [-w <dir>] [-u <u[:g]>] <container> [--] <cmd> [args...]
  {PROG} cp [-a|--archive] [-L|--follow-link] [-q|--quiet] <CONTAINER:SRC|SRC|-> <DEST|-|CONTAINER:DEST>
  {PROG} logs [-f|--follow] [-t|--timestamps] [--since <time|dur>] [--until <time|dur>] [--tail <N|all>] [-n <N>] <container>
  {PROG} port <container> [private_port[/proto]]
  {PROG} wait <container...>
  {PROG} rm [-f|--force] <container...>
  {PROG} stop [-t|--time <seconds>] <container...>
  {PROG} kill [-s|--signal <sig>] <container...>
  {PROG} stats [-a|--all] [--no-stream] [--no-trunc] [--format <tpl>] [container...]
  {PROG} inspect [--type <container|image|volume|network>] [-f|--format <tpl>] <target...>
  {PROG} container <ls|ps|start|restart|exec|cp|logs|port|wait|rm|stop|kill|stats|inspect|prune> [options]
  {PROG} volume <create|ls|inspect|rm|prune> [options]
  {PROG} network <create|ls|inspect|rm|prune> [options]
  {PROG} compose [options] <up|down|run|ps|logs|exec|stop|start|restart|rm|build|pull|config|ls|version> [args...]
  {PROG} snapshot <create|ls|rm> [options]
  {PROG} system <df|info|prune> [options]
  {PROG} version [-f|--format <tpl>] | -v | --version
  {PROG} info
  {PROG} boot [options]
  {PROG} mkrootfs --tar <rootfs.tar.gz> --out <image.img> [--size <MiB>]
  {PROG} pack-initrd --init <path> [--modules-dir <dir>] --out <path>
  {PROG} --help

Examples:
  {PROG} run --rm alpine echo hi
  {PROG} run --rm -it alpine
  {PROG} run --rm alpine:3.21 cat /etc/os-release
  {PROG} snapshot create alpine warm-alpine && {PROG} run --rm --from-snapshot warm-alpine echo hi
  {PROG} build -t myapp:latest .
  {PROG} tag myapp:latest myapp:v1
  {PROG} pull busybox:1.37 && {PROG} run --rm busybox:1.37 uname -a
  {PROG} run --rm --name web -p 8080:80 alpine httpd -f -p 80
  {PROG} run --rm --cpus 4 alpine nproc
  {PROG} run -d --name bg-web --cpus 2 -p 8080:80 alpine sh -c 'echo ready; sleep 5'
  {PROG} ps && {PROG} logs -f bg-web && {PROG} wait bg-web && {PROG} rm bg-web
  {PROG} run --rm -v "$PWD":/workspace -w /workspace alpine ls -la
  {PROG} run --rm --mount type=bind,src=/tmp,dst=/mnt/tmp,readonly --env-file .env alpine env
  {PROG} run -e FOO=bar -w /tmp --hostname mybox alpine sh -c 'echo "$FOO:$(pwd):$(hostname)"'
  {PROG} run --rm --network=none alpine ip link
  {PROG} run -- /bin/sh

Run options:
  -d, --detach        Run container in background (daemonless) and print container ID
  --name <name>       Assign a name to the running container ([a-zA-Z0-9][a-zA-Z0-9_.-]*)
  --pull <policy>     Pull policy for OCI images: missing (default), always, or never
  --rootfs <path>     Path to custom ext2/ext4 rootfs image
                      (optional; omit to run an OCI image such as 'alpine')
  --from-snapshot <n> Restore a microVM from a saved snapshot into an isolated CoW container
  --cpus <N>          Number of guest vCPUs, 1..16 (accepts fractional Docker values, default: auto up to 8)
  --mem, --memory, -m <size> Guest RAM in MiB, or with m/g suffix (default: auto 2048..4096 MiB)
  -e, --env <K[=V]>   Set container env var (repeatable; -e KEY inherits from host if set)
  --env-file <path>   Read env vars from a Docker .env file (repeatable; -e overrides)
  -l, --label <K[=V]> Set container metadata label (repeatable; -l KEY inherits from host or "")
  --label-file <path> Read container labels from a file (repeatable; -l overrides)
  -v, --volume <spec> Bind-mount host dir/file or named/anonymous volume: [<src>:]<guest>[:ro|rw]
  --mount <csv>       Mount bind or volume: type=bind|volume[,src=<src>],dst=<guest>[,readonly]
  -w, --workdir <dir> Working directory inside the container
  --entrypoint <prog> Override container entrypoint ("" clears entrypoint)
  --hostname <name>   Set container hostname (also sets default HOSTNAME env)
  -u, --user <u[:g]>  Run as user/uid or user:group/uid:gid (resolves /etc/passwd & /etc/group)
  -p, --publish <spec> Publish port or range: [[ip:][host[-end]]:]<guest[-end]>[/tcp|/udp] (default 0.0.0.0)
  -P, --publish-all   Publish all image ExposedPorts to random ephemeral host ports
  --network, --net <n> Network: named network, bridge/default/user (default), or none
  --network-alias <a>  Add network-scoped DNS alias for container (repeatable)
  --restart <policy>  Restart policy: no (default), always, on-failure[:max-retries], unless-stopped
  --dns <ipv4>        Set custom upstream IPv4 DNS server (repeatable; overrides host discovery)
  --add-host <h:ip>   Add custom host-to-IP mapping (repeatable; supports 'host-gateway')
  --no-host-gateway   Disable host.docker.internal / gateway -> host loopback NAT
  --tmpfs <path[:o]>  Mount a Linux tmpfs filesystem in guest (repeatable; rw,ro,noexec,nosuid,nodev,size=,mode=)
  --cap-add <cap>     Add Linux capability (repeatable; e.g. SYS_ADMIN, NET_ADMIN, or ALL)
  --cap-drop <cap>    Drop Linux capability (repeatable; e.g. ALL, NET_RAW, or MKNOD)
  --health-cmd <cmd>  Command to run to check container health (CMD-SHELL)
  --health-interval <d> Time between running the check (ms|s|m|h) (default: 30s)
  --health-retries <n> Consecutive failures needed to report unhealthy (default: 3)
  --health-timeout <d> Maximum time to allow one check to run (ms|s|m|h) (default: 30s)
  --health-start-period <d> Start period for container initialization before retries count (default: 0s)
  --health-start-interval <d> Time between checks during start period (default: 5s)
  --no-healthcheck    Disable any container-specified or image-inherited HEALTHCHECK
  --ro, --read-only   Attach rootfs block device strictly read-only (no writable overlay)
  --persist           Attach rootfs image read-write in place (default is ephemeral CoW)
  --no-tty            Force non-interactive mode (no host raw TTY)
  -i, -t, -it, --rm   Accepted Docker-compatible flags (all runs are ephemeral by default)
  --init              Accepted Docker-compatible flag (guest /init always reaps zombies)
  --platform <plat>   Target platform (linux/arm64 [default] or linux/amd64 via Rosetta 2)
  --kernel <path>     Override ARM64 Linux kernel Image path
  --initrd <path>     Override initramfs.cpio path
  --verbose-boot      Print guest kernel boot logs to stderr

Boot options:
  --kernel <path>     Path to ARM64 Linux Image/vmlinuz
                      (default: $DOKAR_HOME/Image, $XDG_DATA_HOME/dokar/Image,
                       ~/.local/share/dokar/Image, or .cache/Image)
  --initrd <path>     Path to cpio initramfs archive
                      (default: $DOKAR_HOME/initramfs.cpio, $XDG_DATA_HOME/dokar/initramfs.cpio,
                       ~/.local/share/dokar/initramfs.cpio, or .cache/initramfs.cpio)
  --cpus <N>          Number of guest vCPUs, 1..16 (default: auto up to 8)
  --mem, --memory <size> Guest RAM in MiB, >= 32 (default: auto 2048..4096 MiB)
  --cmdline <str>     Kernel command line
  --marker <str>      Serial marker string timed for /init (default: DOKAR_INIT_OK)
  --quiet-serial      Suppress guest serial console output
  -h, --help          Show this help message

Environment:
  DOKAR_HOME          Directory for runtime state, OCI images, and optional guest assets
                      (default: $XDG_DATA_HOME/dokar or ~/.local/share/dokar)`

format_top_level_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	eff := prog if len(prog) > 0 else cli_prog_name()
	b: strings.Builder
	strings.builder_init(&b, allocator)
	strings.write_string(&b, "dokar - minimal Apple Silicon microVM runtime in Odin\n")
	if include_shim_notice {
		write_cli_shim_notice(&b, eff, false)
	}
	strings.write_byte(&b, '\n')
	write_with_prog(&b, TOP_LEVEL_USAGE_BODY_TEMPLATE, eff)
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}

print_usage :: proc() {
	out := format_top_level_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

print_usage_err :: proc() {
	out := format_top_level_usage(cli_prog_name(), false, context.allocator)
	defer delete(out)
	fmt.eprint(out)
}

duration_ms :: proc(d: time.Duration) -> f64 {
	return f64(time.duration_nanoseconds(d)) / 1_000_000.0
}

when ODIN_OS == .Darwin {
	foreign import libsystem_exec "system:System.framework"

	@(private = "file")
	@(default_calling_convention = "c")
	foreign libsystem_exec {
		_NSGetExecutablePath :: proc(buf: [^]u8, bufsize: ^u32) -> c.int ---
		sysctlbyname         :: proc(name: cstring, oldp: rawptr, oldlenp: ^c.size_t, newp: rawptr, newlen: c.size_t) -> c.int ---
	}
}

// Computes default guest vCPU count from host logical CPUs: clamp(host_cpus, 1, 8),
// falling back to 4 vCPUs when host CPU detection is unavailable.
compute_default_run_cpus :: proc(host_logical_cpus: int) -> u32 {
	if host_logical_cpus <= 0 {
		return DEFAULT_RUN_CPUS_FALLBACK
	}
	return u32(clamp(host_logical_cpus, int(DEFAULT_RUN_CPUS_MIN), int(DEFAULT_RUN_CPUS_MAX)))
}

// Computes default guest RAM ceiling in MiB from host physical memory bytes:
// clamp(host_ram_mib / 4, 2048, 4096), falling back to 2048 MiB if unavailable.
compute_default_run_mem_mib :: proc(host_ram_bytes: u64) -> u64 {
	host_ram_mib := host_ram_bytes / (1024 * 1024)
	if host_ram_mib == 0 {
		return DEFAULT_MEM_MIB
	}
	return clamp(host_ram_mib / 4, DEFAULT_RUN_MEM_MIN_MIB, DEFAULT_RUN_MEM_MAX_MIB)
}

detect_host_logical_cpus :: proc() -> int {
	when ODIN_OS == .Darwin {
		ncpu: c.int = 0
		size := c.size_t(size_of(ncpu))
		if sysctlbyname("hw.logicalcpu", &ncpu, &size, nil, 0) == 0 && size == size_of(ncpu) && ncpu > 0 {
			return int(ncpu)
		}
	}
	return detect_compose_cpu_count()
}

detect_host_ram_bytes :: proc() -> u64 {
	when ODIN_OS == .Darwin {
		memsize: u64 = 0
		size := c.size_t(size_of(memsize))
		if sysctlbyname("hw.memsize", &memsize, &size, nil, 0) == 0 && size == size_of(memsize) && memsize > 0 {
			return memsize
		}
	}
	return 0
}

resolve_default_run_cpus :: proc() -> u32 {
	return compute_default_run_cpus(detect_host_logical_cpus())
}

resolve_default_run_mem_mib :: proc() -> u64 {
	return compute_default_run_mem_mib(detect_host_ram_bytes())
}

Env_Paths :: struct {
	dokar_home:        string,
	xdg_data_home:     string,
	home:              string,
	bundled_guest_dir: string,
}

trim_trailing_slashes :: proc(p: string) -> string {
	trimmed := strings.trim_right(p, "/")
	if len(trimmed) == 0 && len(p) > 0 {
		return "/"
	}
	return trimmed
}

join_dir_file :: proc(dir, name: string, allocator := context.allocator) -> string {
	if len(dir) == 0 {
		return strings.clone(name, allocator)
	}
	trimmed := trim_trailing_slashes(dir)
	if trimmed == "/" {
		return fmt.aprintf("/%s", name, allocator = allocator)
	}
	return fmt.aprintf("%s/%s", trimmed, name, allocator = allocator)
}

resolve_data_dir_from_env :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	if len(env.dokar_home) > 0 {
		return strings.clone(trim_trailing_slashes(env.dokar_home), allocator)
	}
	if len(env.xdg_data_home) > 0 {
		return join_dir_file(env.xdg_data_home, "dokar", allocator)
	}
	if len(env.home) > 0 {
		return join_dir_file(env.home, ".local/share/dokar", allocator)
	}
	return strings.clone(LOCAL_CACHE_DIR, allocator)
}

resolve_ephemeral_run_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	if len(env.dokar_home) > 0 || len(env.xdg_data_home) > 0 || len(env.home) > 0 {
		data_dir := resolve_data_dir_from_env(env, allocator)
		defer delete(data_dir, allocator)
		return join_dir_file(data_dir, "run", allocator)
	}
	return strings.clone("/tmp/dokar-run", allocator)
}

// Resolves the canonical filesystem path of the running executable (following symlinks
// such as ~/.local/bin/dokar -> ~/Applications/Dokar.app/Contents/Helpers/dokar).
resolve_canonical_executable_path :: proc(allocator := context.allocator) -> string {
	when ODIN_OS == .Darwin {
		stack_buf: [4096]u8
		bufsize := u32(len(stack_buf))
		rc := _NSGetExecutablePath(&stack_buf[0], &bufsize)
		raw_cstr: cstring = nil
		heap_buf: []u8
		defer if len(heap_buf) > 0 {
			delete(heap_buf, allocator)
		}
		if rc == 0 {
			raw_cstr = cstring(&stack_buf[0])
		} else if bufsize > 0 {
			heap_buf = make([]u8, int(bufsize) + 1, allocator)
			bufsize_retry := u32(len(heap_buf))
			if _NSGetExecutablePath(&heap_buf[0], &bufsize_retry) == 0 {
				raw_cstr = cstring(&heap_buf[0])
			}
		}
		if raw_cstr == nil {
			return ""
		}
		resolved_buf: [4096]u8
		res := posix.realpath(raw_cstr, &resolved_buf[0])
		if res != nil {
			return strings.clone(string(res), allocator)
		}
		return strings.clone(string(raw_cstr), allocator)
	} else {
		return ""
	}
}

// Derives "<exe_dir>/../Resources/guest" from a canonical executable path.
bundled_guest_dir_from_exe_path :: proc(exe_path: string, allocator := context.allocator) -> string {
	trimmed := trim_trailing_slashes(exe_path)
	if len(trimmed) == 0 {
		return ""
	}
	exe_slash := strings.last_index_byte(trimmed, '/')
	if exe_slash <= 0 {
		return ""
	}
	exe_dir := trimmed[:exe_slash]
	parent_slash := strings.last_index_byte(exe_dir, '/')
	if parent_slash < 0 {
		return ""
	}
	parent_dir := "/" if parent_slash == 0 else exe_dir[:parent_slash]
	return join_dir_file(parent_dir, "Resources/guest", allocator)
}

resolve_bundled_guest_dir :: proc(allocator := context.allocator) -> string {
	exe_path := resolve_canonical_executable_path(allocator)
	defer delete(exe_path, allocator)
	if len(exe_path) == 0 {
		return ""
	}
	return bundled_guest_dir_from_exe_path(exe_path, allocator)
}

resolve_asset_path_with :: proc(
	explicit_path: string,
	has_explicit: bool,
	filename: string,
	env: Env_Paths,
	exists_fn: proc(path: string) -> bool,
	local_cache_dir := LOCAL_CACHE_DIR,
	allocator := context.allocator,
) -> string {
	if has_explicit {
		return strings.clone(explicit_path, allocator)
	}

	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)

	default_path := join_dir_file(data_dir, filename, allocator)

	// 1. Explicit $DOKAR_HOME override takes precedence over bundled guest assets.
	if len(env.dokar_home) > 0 && exists_fn(default_path) {
		return default_path
	}

	// 2. Bundled guest assets inside Dokar.app/Contents/Resources/guest/ were
	// compiled lock-step with this binary and beat implicit ~/.local/share/dokar
	// or $XDG_DATA_HOME/dokar copies so stale legacy files never shadow upgrades.
	if len(env.bundled_guest_dir) > 0 {
		bundled_path := join_dir_file(env.bundled_guest_dir, filename, allocator)
		if exists_fn(bundled_path) {
			delete(default_path, allocator)
			return bundled_path
		}
		delete(bundled_path, allocator)
	}

	// 3. Implicit data dir ($XDG_DATA_HOME/dokar or $HOME/.local/share/dokar)
	// for --cli-only installs and optional assets not included in the lean bundle.
	if len(env.dokar_home) == 0 && exists_fn(default_path) {
		return default_path
	}

	// 4. Repo-local development cache (.cache).
	local_path := join_dir_file(local_cache_dir, filename, allocator)
	if exists_fn(local_path) {
		delete(default_path, allocator)
		return local_path
	}

	delete(local_path, allocator)
	return default_path
}

read_env_paths :: proc(allocator := context.allocator) -> Env_Paths {
	return Env_Paths{
		dokar_home        = os.get_env("DOKAR_HOME", allocator),
		xdg_data_home     = os.get_env("XDG_DATA_HOME", allocator),
		home              = os.get_env("HOME", allocator),
		bundled_guest_dir = resolve_bundled_guest_dir(allocator),
	}
}

destroy_env_paths :: proc(env: Env_Paths, allocator := context.allocator) {
	delete(env.dokar_home, allocator)
	delete(env.xdg_data_home, allocator)
	delete(env.home, allocator)
	delete(env.bundled_guest_dir, allocator)
}

cmd_pack_initrd :: proc(args: []string) -> int {
	init_path := ""
	modules_dir := ""
	out_path := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch arg {
		case "--init":
			if i + 1 >= len(args) {
				fmt.eprintln("error: --init requires a path")
				return 2
			}
			i += 1
			init_path = args[i]
		case "--modules-dir":
			if i + 1 >= len(args) {
				fmt.eprintln("error: --modules-dir requires a directory path")
				return 2
			}
			i += 1
			modules_dir = args[i]
		case "--out":
			if i + 1 >= len(args) {
				fmt.eprintln("error: --out requires a path")
				return 2
			}
			i += 1
			out_path = args[i]
		case "-h", "--help":
			print_subcommand_help("pack-initrd --init <binary> [--modules-dir <dir>] --out <initramfs.cpio>", "")
			return 0
		case:
			fmt.eprintf("error: unknown pack-initrd flag '%s'\n", arg)
			return 2
		}
	}

	if len(init_path) == 0 || len(out_path) == 0 {
		fmt.eprintln("error: pack-initrd requires --init <path> and --out <path>")
		return 2
	}

	init_bytes, r_err := os.read_entire_file(init_path, context.allocator)
	if r_err != nil {
		fmt.eprintf("error: failed to read '%s': %v\n", init_path, r_err)
		return 1
	}
	defer delete(init_bytes)

	modules := make([dynamic]cpio.Module_File)
	defer {
		for m in modules {
			delete(m.name)
			delete(m.data)
		}
		delete(modules)
	}

	if len(modules_dir) > 0 && os.is_dir(modules_dir) {
		entries, d_err := os.read_all_directory_by_path(modules_dir, context.allocator)
		if d_err != nil {
			fmt.eprintf("error: failed to read modules directory '%s': %v\n", modules_dir, d_err)
			return 1
		}
		defer os.file_info_slice_delete(entries, context.allocator)

		for fi in entries {
			if fi.type != .Regular || !strings.has_suffix(fi.name, ".ko") {
				continue
			}
			full := join_dir_file(modules_dir, fi.name, context.allocator)
			defer delete(full)
			data, m_err := os.read_entire_file(full, context.allocator)
			if m_err != nil {
				fmt.eprintf("error: failed to read module '%s': %v\n", full, m_err)
				return 1
			}
			append(&modules, cpio.Module_File{
				name = strings.clone(fi.name),
				data = data,
			})
		}
	}

	archive: []u8
	if len(modules) > 0 {
		archive = cpio.pack_initramfs_with_modules(init_bytes, modules[:], context.allocator)
	} else {
		archive = cpio.pack_minimal_initramfs(init_bytes, context.allocator)
	}
	defer delete(archive)

	if w_err := os.write_entire_file(out_path, archive); w_err != nil {
		fmt.eprintf("error: failed to write '%s': %v\n", out_path, w_err)
		return 1
	}

	fmt.printf("Packed %s (%d bytes, %d modules) -> %s (%d bytes, newc cpio)\n", init_path, len(init_bytes), len(modules), out_path, len(archive))
	return 0
}

cmd_mkrootfs :: proc(args: []string) -> int {
	tar_path := ""
	out_path := ""
	size_mib := DEFAULT_ROOTFS_MIB

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch arg {
		case "--tar":
			if i + 1 >= len(args) {
				fmt.eprintln("error: --tar requires a path to a .tar or .tar.gz archive")
				return 2
			}
			i += 1
			tar_path = args[i]
		case "--out":
			if i + 1 >= len(args) {
				fmt.eprintln("error: --out requires an output image path")
				return 2
			}
			i += 1
			out_path = args[i]
		case "--size":
			if i + 1 >= len(args) {
				fmt.eprintln("error: --size requires an integer (MiB)")
				return 2
			}
			i += 1
			v, ok := strconv.parse_u64(args[i])
			if !ok || v < 4 || v > 4096 {
				fmt.eprintf("error: invalid --size '%s' (expected 4..4096 MiB)\n", args[i])
				return 2
			}
			size_mib = u32(v)
		case "-h", "--help":
			print_subcommand_help("mkrootfs --tar <rootfs.tar.gz> --out <image.img> [--size <MiB>]", "")
			return 0
		case:
			fmt.eprintf("error: unknown mkrootfs flag '%s'\n", arg)
			return 2
		}
	}

	if len(tar_path) == 0 || len(out_path) == 0 {
		fmt.eprintln("error: mkrootfs requires --tar <path> and --out <path>")
		return 2
	}

	tar_bytes, r_err := os.read_entire_file(tar_path, context.allocator)
	if r_err != nil {
		fmt.eprintf("error: failed to read '%s': %v\n", tar_path, r_err)
		return 1
	}
	defer delete(tar_bytes)

	b: ext2.Builder
	if !ext2.builder_init(&b, size_mib, context.allocator) {
		fmt.eprintf("error: failed to initialize %d MiB ext2 image\n", size_mib)
		return 1
	}
	defer ext2.builder_destroy(&b)

	stats, uok := ext2.unpack_tar_bytes(&b, tar_bytes, context.allocator)
	if !uok {
		fmt.eprintf("error: failed to unpack '%s' into %d MiB ext2 image (try a larger --size)\n", tar_path, size_mib)
		return 1
	}

	img, fok := ext2.finish(&b)
	if !fok {
		fmt.eprintln("error: failed to finalize ext2 filesystem metadata")
		return 1
	}

	if w_err := os.write_entire_file(out_path, img); w_err != nil {
		fmt.eprintf("error: failed to write '%s': %v\n", out_path, w_err)
		return 1
	}

	fmt.printf("Built ext2 rootfs %s (%d MiB: %d dirs, %d files, %d symlinks, %d hardlinks)\n",
		out_path, size_mib, stats.dirs, stats.files, stats.symlinks, stats.hardlinks)
	return 0
}

Env_Lookup_Fn :: #type proc(key: string, allocator := context.allocator) -> (string, bool)

Run_CLI_Options :: struct {
	explicit_kernel:     string,
	has_explicit_kernel: bool,
	explicit_initrd:     string,
	has_explicit_initrd: bool,
	explicit_rootfs:     string,
	has_explicit_rootfs: bool,
	image_ref:           string,
	has_image_ref:       bool,
	from_snapshot:       string,
	has_from_snapshot:   bool,
	platform:            string,
	target_os:           string,
	target_arch:         string,
	platform_explicit:   bool,
	pull_policy:         Pull_Policy,
	progress_mode:       Progress_Mode,
	has_progress_mode:   bool,
	name:                string,
	mem_mib:             u64,
	cpus:                u32,
	detach:              bool,
	auto_rm:             bool,
	read_only:           bool,
	persist:             bool,
	no_tty:              bool,
	tty:                 bool,
	interactive:         bool,
	use_init:            bool,
	verbose_boot:        bool,
	enable_net:          bool,
	no_host_gateway:     bool,
	network:             string,
	network_aliases:     [dynamic]string,
	publish_all:         bool,
	port_forwards:       [dynamic]vmm.Port_Forward,
	mounts:              [dynamic]vmm.Bind_Mount,
	extra_hosts:         [dynamic]vmm.Extra_Host,
	dns_servers:         [dynamic][4]u8,
	tmpfs_mounts:        [dynamic]vmm.Tmpfs_Mount,
	cap_add:             [dynamic]string,
	cap_drop:            [dynamic]string,
	restart_policy:      Restart_Policy,
	healthcheck:         Healthcheck_CLI_Flags,
	show_help:           bool,
	workdir:             string,
	hostname:            string,
	entrypoint:          string,
	has_entrypoint:      bool,
	user_spec:           string,
	uid:                 u32,
	has_uid:             bool,
	gid:                 u32,
	has_gid:             bool,
	envs:                [dynamic]string,
	labels:              [dynamic]Container_Label,
	command:             []string,
	err_msg:             string,
	err_msg_owned:       bool,
	err_exit_code:       int,
}

destroy_run_cli_options :: proc(opts: ^Run_CLI_Options, allocator := context.allocator) {
	for e in opts.envs {
		delete(e, allocator)
	}
	delete(opts.envs)
	opts.envs = nil
	for l in opts.labels {
		delete(l.key, allocator)
		delete(l.value, allocator)
	}
	delete(opts.labels)
	opts.labels = nil
	delete(opts.network_aliases)
	opts.network_aliases = nil
	delete(opts.port_forwards)
	opts.port_forwards = nil
	destroy_bind_mounts(opts.mounts[:], allocator)
	delete(opts.mounts)
	opts.mounts = nil
	destroy_extra_hosts(opts.extra_hosts[:], allocator)
	delete(opts.extra_hosts)
	opts.extra_hosts = nil
	delete(opts.dns_servers)
	opts.dns_servers = nil
	destroy_tmpfs_mounts(opts.tmpfs_mounts[:], allocator)
	delete(opts.tmpfs_mounts)
	opts.tmpfs_mounts = nil
	for c in opts.cap_add do delete(c, allocator)
	delete(opts.cap_add)
	opts.cap_add = nil
	for c in opts.cap_drop do delete(c, allocator)
	delete(opts.cap_drop)
	opts.cap_drop = nil
	destroy_healthcheck_cli_flags(&opts.healthcheck, allocator)
	if opts.err_msg_owned {
		delete(opts.err_msg, allocator)
		opts.err_msg = ""
		opts.err_msg_owned = false
	}
}

parse_mem_mib :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	last := s[len(s) - 1]
	mult: u64 = 1
	num_str := s
	switch last {
	case 'm', 'M':
		mult = 1
		num_str = s[:len(s) - 1]
	case 'g', 'G':
		mult = 1024
		num_str = s[:len(s) - 1]
	}
	v, ok := strconv.parse_u64(num_str)
	if !ok || v == 0 {
		return 0, false
	}
	return v * mult, true
}

// Parses Docker-style --cpus values: positive integers 1..vmm.MAX_VCPUS or positive
// decimal values (e.g. "2.0", "1.5", "0.5") rounded to nearest integer >= 1.
parse_cpus :: proc(s: string) -> (vcpus: u32, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	dots := 0
	digits := 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= '0' && ch <= '9' {
			digits += 1
		} else if ch == '.' {
			dots += 1
			if dots > 1 {
				return 0, false
			}
		} else {
			return 0, false
		}
	}
	if digits == 0 {
		return 0, false
	}
	val, fok := strconv.parse_f64(s)
	if !fok || val <= 0.0 || val > f64(vmm.MAX_VCPUS) {
		return 0, false
	}
	rounded := u32(val + 0.5)
	if rounded < 1 {
		rounded = 1
	}
	if rounded > vmm.MAX_VCPUS {
		return 0, false
	}
	return rounded, true
}

Boot_CLI_Options :: struct {
	explicit_kernel:     string,
	has_explicit_kernel: bool,
	explicit_initrd:     string,
	has_explicit_initrd: bool,
	mem_mib:             u64,
	vcpu_count:          u32,
	cmdline:             string,
	init_marker:         string,
	quiet_serial:        bool,
	show_help:           bool,
	err_msg:             string,
}

parse_boot_args :: proc(args: []string) -> (opts: Boot_CLI_Options, ok: bool) {
	opts.cmdline = DEFAULT_CMDLINE
	opts.mem_mib = resolve_default_run_mem_mib()
	opts.vcpu_count = resolve_default_run_cpus()
	opts.init_marker = DEFAULT_MARKER

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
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
		case "--mem", "-m", "--memory":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--mem requires a size (MiB, >= 32)"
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
		case "--cpus":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--cpus requires a value (1..16)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			v, cok := parse_cpus(val)
			if !cok {
				opts.err_msg = "invalid --cpus value (expected positive number 1..16)"
				return opts, false
			}
			opts.vcpu_count = v
		case "--cmdline":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--cmdline requires a string"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.cmdline = val
		case "--marker":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					opts.err_msg = "--marker requires a string"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.init_marker = val
		case "--quiet-serial":
			if has_eq {
				opts.err_msg = arg
				return opts, false
			}
			opts.quiet_serial = true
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

is_alpine_image_ref :: proc(s: string) -> bool {
	switch s {
	case "alpine",
		"alpine:latest",
		"library/alpine",
		"library/alpine:latest",
		"docker.io/library/alpine",
		"docker.io/library/alpine:latest":
		return true
	}
	return false
}

is_rootfs_image_path :: proc(s: string) -> bool {
	return strings.has_suffix(s, ".img") ||
		strings.has_suffix(s, ".ext2") ||
		strings.has_suffix(s, ".ext4")
}

Parsed_User_Spec :: struct {
	raw:       string,
	user:      string,
	group:     string,
	uid:       u32,
	gid:       u32,
	has_uid:   bool,
	has_gid:   bool,
	has_user:  bool,
	has_group: bool,
}

@(private)
is_all_ascii_digits :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private)
is_valid_user_or_group_name :: proc(tok: string) -> bool {
	if len(tok) == 0 || len(tok) > 128 {
		return false
	}
	if tok[0] == '-' {
		return false
	}
	for i := 0; i < len(tok); i += 1 {
		ch := tok[i]
		if ch <= 0x20 || ch >= 0x7f || ch == ':' || ch == '/' {
			return false
		}
	}
	return true
}

// Parses Docker-compatible user specification: <name|uid>[:<group|gid>].
parse_user_spec_full :: proc(s: string) -> (spec: Parsed_User_Spec, ok: bool) {
	if len(s) == 0 {
		return {}, false
	}
	colon := strings.index_byte(s, ':')
	user_tok := s
	group_tok := ""
	has_group := false
	if colon >= 0 {
		user_tok = s[:colon]
		group_tok = s[colon + 1:]
		has_group = true
		if len(user_tok) == 0 || len(group_tok) == 0 || strings.index_byte(group_tok, ':') >= 0 {
			return {}, false
		}
	}

	spec.raw = s
	spec.user = user_tok
	spec.has_user = true
	if is_all_ascii_digits(user_tok) {
		u, uok := strconv.parse_u64(user_tok)
		if !uok || u > u64(max(u32)) {
			return {}, false
		}
		spec.uid = u32(u)
		spec.has_uid = true
	} else if !is_valid_user_or_group_name(user_tok) {
		return {}, false
	}

	if has_group {
		spec.group = group_tok
		spec.has_group = true
		if is_all_ascii_digits(group_tok) {
			g, gok := strconv.parse_u64(group_tok)
			if !gok || g > u64(max(u32)) {
				return {}, false
			}
			spec.gid = u32(g)
			spec.has_gid = true
		} else if !is_valid_user_or_group_name(group_tok) {
			return {}, false
		}
	}
	return spec, true
}

parse_user_spec :: proc(s: string) -> (uid: u32, has_uid: bool, gid: u32, has_gid: bool, ok: bool) {
	if len(s) == 0 {
		return 0, false, 0, false, false
	}
	colon := strings.index_byte(s, ':')
	if colon < 0 {
		u, uok := strconv.parse_u64(s)
		if !uok || u > u64(max(u32)) {
			return 0, false, 0, false, false
		}
		return u32(u), true, 0, false, true
	}
	uid_str := s[:colon]
	gid_str := s[colon + 1:]
	if len(uid_str) == 0 || len(gid_str) == 0 || strings.index_byte(gid_str, ':') >= 0 {
		return 0, false, 0, false, false
	}
	u, uok := strconv.parse_u64(uid_str)
	g, gok := strconv.parse_u64(gid_str)
	if !uok || !gok || u > u64(max(u32)) || g > u64(max(u32)) {
		return 0, false, 0, false, false
	}
	return u32(u), true, u32(g), true, true
}

is_supported_platform :: proc(p: string) -> bool {
	_, _, ok := oci.normalize_platform(p)
	return ok
}

@(private)
append_env_flag :: proc(
	envs: ^[dynamic]string,
	spec: string,
	lookup_env: Env_Lookup_Fn,
	allocator := context.allocator,
) -> bool {
	if len(spec) == 0 || strings.index_byte(spec, 0) >= 0 {
		return false
	}
	if eq_idx := strings.index_byte(spec, '='); eq_idx >= 0 {
		if eq_idx == 0 {
			return false
		}
		append(envs, strings.clone(spec, allocator))
		return true
	}
	if lookup_env != nil {
		if val, found := lookup_env(spec, allocator); found {
			defer delete(val, allocator)
			if strings.index_byte(val, 0) >= 0 {
				return false
			}
			append(envs, fmt.aprintf("%s=%s", spec, val, allocator = allocator))
		}
	}
	return true
}

@(private)
split_flag_eq :: proc(arg: string) -> (flag: string, val: string, has_eq: bool) {
	if strings.has_prefix(arg, "-") {
		if idx := strings.index_byte(arg, '='); idx > 0 {
			return arg[:idx], arg[idx + 1:], true
		}
	}
	return arg, "", false
}

@(private)
finalize_run_opts :: proc(
	opts: ^Run_CLI_Options,
	env_files: []string,
	label_files: []string,
	lookup_env: Env_Lookup_Fn,
	allocator := context.allocator,
) -> bool {
	if opts.persist && opts.read_only {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--persist cannot be combined with --read-only"
		return false
	}
	if opts.has_image_ref && opts.has_explicit_rootfs {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--image cannot be combined with --rootfs"
		opts.err_exit_code = 125
		return false
	}
	if opts.has_image_ref && opts.has_from_snapshot {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--image cannot be combined with --from-snapshot"
		opts.err_exit_code = 125
		return false
	}
	if opts.has_from_snapshot {
		if opts.has_explicit_rootfs {
			destroy_run_cli_options(opts, allocator)
			opts.err_msg = "--from-snapshot cannot be combined with --rootfs"
			opts.err_exit_code = 125
			return false
		}
		if opts.persist {
			destroy_run_cli_options(opts, allocator)
			opts.err_msg = "--from-snapshot always creates an isolated CoW rootfs and cannot be combined with --persist"
			opts.err_exit_code = 125
			return false
		}
		if len(opts.mounts) > 0 {
			destroy_run_cli_options(opts, allocator)
			opts.err_msg = "--from-snapshot cannot be combined with host bind/volume mounts (VirtIO-FS cannot be attached after kernel boot)"
			opts.err_exit_code = 125
			return false
		}
		if len(opts.tmpfs_mounts) > 0 {
			destroy_run_cli_options(opts, allocator)
			opts.err_msg = "--from-snapshot cannot be combined with --tmpfs"
			opts.err_exit_code = 125
			return false
		}
	}
	if opts.auto_rm && opts.restart_policy.kind != .No {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "conflicting options: --restart and --rm cannot be combined"
		opts.err_exit_code = 125
		return false
	}
	if opts.healthcheck.no_healthcheck && healthcheck_cli_has_any_health_flag(opts.healthcheck) {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--no-healthcheck cannot be combined with --health-* options"
		opts.err_exit_code = 125
		return false
	}
	if opts.healthcheck.has_cmd && opts.healthcheck.has_exec_test {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--health-cmd cannot be combined with --health-test-json"
		opts.err_exit_code = 125
		return false
	}
	if !opts.enable_net && len(opts.port_forwards) > 0 {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--publish (-p) cannot be combined with --network=none"
		return false
	}
	if !opts.enable_net && opts.publish_all {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--publish-all (-P) cannot be combined with --network=none"
		return false
	}
	if len(opts.port_forwards) > net.MAX_PORT_FORWARDS {
		cnt := len(opts.port_forwards)
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = fmt.aprintf("too many published ports (%d specified, maximum is %d)", cnt, net.MAX_PORT_FORWARDS, allocator = allocator)
		opts.err_msg_owned = true
		opts.err_exit_code = 125
		return false
	}
	if !opts.enable_net && len(opts.network_aliases) > 0 {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "--network-alias cannot be combined with --network=none"
		opts.err_exit_code = 125
		return false
	}
	if len(opts.dns_servers) > net.MAX_UPSTREAM_DNS {
		cnt := len(opts.dns_servers)
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = fmt.aprintf("too many --dns servers (%d specified, maximum is %d)", cnt, net.MAX_UPSTREAM_DNS, allocator = allocator)
		opts.err_msg_owned = true
		opts.err_exit_code = 125
		return false
	}
	if len(opts.network_aliases) > MAX_NETWORK_ALIASES {
		cnt := len(opts.network_aliases)
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = fmt.aprintf("too many --network-alias entries (%d specified, maximum is %d)", cnt, MAX_NETWORK_ALIASES, allocator = allocator)
		opts.err_msg_owned = true
		opts.err_exit_code = 125
		return false
	}
	fs_mount_cnt := 0
	docker_sock_cnt := 0
	for m in opts.mounts {
		switch m.kind {
		case .Docker_Sock:
			docker_sock_cnt += 1
		case .Bind, .Volume:
			fs_mount_cnt += 1
		}
	}
	if fs_mount_cnt > vmm.MAX_BIND_MOUNTS {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = fmt.aprintf("too many bind mounts (%d specified, maximum is %d)", fs_mount_cnt, vmm.MAX_BIND_MOUNTS, allocator = allocator)
		opts.err_msg_owned = true
		opts.err_exit_code = 125
		return false
	}
	if docker_sock_cnt > 1 {
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = "at most one Docker socket mount (/var/run/docker.sock) is supported per container"
		opts.err_exit_code = 125
		return false
	}
	if len(opts.extra_hosts) > vmm.MAX_EXTRA_HOSTS {
		cnt := len(opts.extra_hosts)
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = fmt.aprintf("too many --add-host entries (%d specified, maximum is %d)", cnt, vmm.MAX_EXTRA_HOSTS, allocator = allocator)
		opts.err_msg_owned = true
		opts.err_exit_code = 125
		return false
	}
	if len(opts.tmpfs_mounts) > vmm.MAX_TMPFS_MOUNTS {
		cnt := len(opts.tmpfs_mounts)
		destroy_run_cli_options(opts, allocator)
		opts.err_msg = fmt.aprintf("too many --tmpfs mounts (%d specified, maximum is %d)", cnt, vmm.MAX_TMPFS_MOUNTS, allocator = allocator)
		opts.err_msg_owned = true
		opts.err_exit_code = 125
		return false
	}
	for i := 0; i < len(opts.mounts); i += 1 {
		for j := i + 1; j < len(opts.mounts); j += 1 {
			if opts.mounts[i].guest_path == opts.mounts[j].guest_path {
				dup := strings.clone(opts.mounts[i].guest_path, allocator)
				destroy_run_cli_options(opts, allocator)
				opts.err_msg = fmt.aprintf("duplicate mount destination '%s'", dup, allocator = allocator)
				delete(dup, allocator)
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return false
			}
		}
	}
	for i := 0; i < len(opts.tmpfs_mounts); i += 1 {
		for j := i + 1; j < len(opts.tmpfs_mounts); j += 1 {
			if opts.tmpfs_mounts[i].guest_path == opts.tmpfs_mounts[j].guest_path {
				dup := strings.clone(opts.tmpfs_mounts[i].guest_path, allocator)
				destroy_run_cli_options(opts, allocator)
				opts.err_msg = fmt.aprintf("duplicate --tmpfs destination '%s'", dup, allocator = allocator)
				delete(dup, allocator)
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return false
			}
		}
		for m in opts.mounts {
			if m.guest_path == opts.tmpfs_mounts[i].guest_path {
				dup := strings.clone(m.guest_path, allocator)
				destroy_run_cli_options(opts, allocator)
				opts.err_msg = fmt.aprintf("duplicate mount destination '%s' (specified by both --tmpfs and volume/bind mount)", dup, allocator = allocator)
				delete(dup, allocator)
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return false
			}
		}
	}
	if len(env_files) > 0 {
		merged := make([dynamic]string, 0, len(opts.envs), allocator)
		for path in env_files {
			emsg, eok := load_env_file_into(path, lookup_env, &merged, allocator)
			if !eok {
				for e in merged do delete(e, allocator)
				delete(merged)
				destroy_run_cli_options(opts, allocator)
				opts.err_msg = emsg
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return false
			}
		}
		for kv in opts.envs {
			upsert_env_entry(&merged, kv, allocator)
		}
		for e in opts.envs do delete(e, allocator)
		delete(opts.envs)
		opts.envs = merged
	}
	if len(label_files) > 0 {
		merged_labels := make([dynamic]Container_Label, 0, len(opts.labels), allocator)
		for path in label_files {
			lmsg, lok := load_label_file_into(path, lookup_env, &merged_labels, allocator)
			if !lok {
				for l in merged_labels {
					delete(l.key, allocator)
					delete(l.value, allocator)
				}
				delete(merged_labels)
				destroy_run_cli_options(opts, allocator)
				opts.err_msg = lmsg
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return false
			}
		}
		for l in opts.labels {
			upsert_container_label(&merged_labels, l.key, l.value, allocator)
		}
		for l in opts.labels {
			delete(l.key, allocator)
			delete(l.value, allocator)
		}
		delete(opts.labels)
		opts.labels = merged_labels
	}
	return true
}

parse_run_args_with_env :: proc(
	args: []string,
	lookup_env: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (opts: Run_CLI_Options, ok: bool) {
	cwd, cwd_err := os.get_working_directory(allocator)
	defer if cwd_err == nil {
		delete(cwd, allocator)
	}
	eff_cwd := cwd if cwd_err == nil else ""
	return parse_run_args_with_context(args, lookup_env, eff_cwd, allocator)
}

parse_run_args_with_context_impl :: proc(
	args: []string,
	lookup_env: Env_Lookup_Fn,
	cwd: string,
	allocator := context.allocator,
) -> (opts: Run_CLI_Options, ok: bool) {
	opts.mem_mib = resolve_default_run_mem_mib()
	opts.cpus = resolve_default_run_cpus()
	opts.enable_net = true
	opts.envs = make([dynamic]string, 0, 0, allocator)
	opts.labels = make([dynamic]Container_Label, 0, 0, allocator)
	opts.port_forwards = make([dynamic]vmm.Port_Forward, 0, 0, allocator)
	opts.mounts = make([dynamic]vmm.Bind_Mount, 0, 0, allocator)
	opts.network_aliases = make([dynamic]string, 0, 0, allocator)
	opts.cap_add = make([dynamic]string, 0, 0, allocator)
	opts.cap_drop = make([dynamic]string, 0, 0, allocator)

	env_files := make([dynamic]string, 0, 0, allocator)
	defer delete(env_files)
	label_files := make([dynamic]string, 0, 0, allocator)
	defer delete(label_files)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "--" {
			opts.command = args[i + 1:]
			if !finalize_run_opts(&opts, env_files[:], label_files[:], lookup_env, allocator) {
				return opts, false
			}
			return opts, true
		}
		if !strings.has_prefix(arg, "-") {
			if opts.has_from_snapshot {
				opts.command = args[i:]
				if !finalize_run_opts(&opts, env_files[:], label_files[:], lookup_env, allocator) {
					return opts, false
				}
				return opts, true
			}
			if !opts.has_explicit_rootfs && !opts.has_image_ref {
				if is_rootfs_image_path(arg) {
					opts.explicit_rootfs = arg
					opts.has_explicit_rootfs = true
					rest := args[i + 1:]
					if len(rest) > 0 && rest[0] == "--" {
						rest = rest[1:]
					}
					opts.command = rest
					if !finalize_run_opts(&opts, env_files[:], label_files[:], lookup_env, allocator) {
						return opts, false
					}
					return opts, true
				}
				if strings.has_prefix(arg, "/") {
					opts.command = args[i:]
					if !finalize_run_opts(&opts, env_files[:], label_files[:], lookup_env, allocator) {
						return opts, false
					}
					return opts, true
				}
				opts.image_ref = arg
				opts.has_image_ref = true
				rest := args[i + 1:]
				if len(rest) > 0 && rest[0] == "--" {
					rest = rest[1:]
				}
				opts.command = rest
				if !finalize_run_opts(&opts, env_files[:], label_files[:], lookup_env, allocator) {
					return opts, false
				}
				return opts, true
			}
			opts.command = args[i:]
			if !finalize_run_opts(&opts, env_files[:], label_files[:], lookup_env, allocator) {
				return opts, false
			}
			return opts, true
		}

		flag, inline_val, has_eq := split_flag_eq(arg)
		switch flag {
		case "--image":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--image requires an OCI image reference"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if !compose_is_valid_image_ref(val) {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --image reference"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.image_ref = val
			opts.has_image_ref = true
		case "--rootfs":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--rootfs requires a path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.explicit_rootfs = val
			opts.has_explicit_rootfs = true
		case "--from-snapshot":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--from-snapshot requires a snapshot name"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if !snapshot.is_valid_snapshot_key(val) {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --from-snapshot name (expected [a-zA-Z0-9][a-zA-Z0-9._-]*)"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.from_snapshot = val
			opts.has_from_snapshot = true
		case "--kernel":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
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
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--initrd requires a path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			opts.explicit_initrd = val
			opts.has_explicit_initrd = true
		case "--mem", "-m", "--memory":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--mem requires a size (MiB, e.g. 128 or 256m)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			v, mok := parse_mem_mib(val)
			if !mok || v < 32 {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid memory size (minimum 32 MiB)"
				return opts, false
			}
			opts.mem_mib = v
		case "--cpus":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--cpus requires a value (1..16)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			v, cok := parse_cpus(val)
			if !cok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --cpus value (expected positive number 1..16)"
				return opts, false
			}
			opts.cpus = v
		case "-e", "--env":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--env requires KEY=VAL or KEY"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if !append_env_flag(&opts.envs, val, lookup_env, allocator) {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --env specification (expected KEY=VAL or KEY)"
				return opts, false
			}
		case "--env-file":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--env-file requires a file path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "--env-file requires a non-empty file path"
				return opts, false
			}
			append(&env_files, val)
		case "-l", "--label":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--label (-l) requires KEY=VALUE or KEY"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if !append_label_flag(&opts.labels, val, lookup_env, allocator) {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --label specification (expected KEY=VALUE or KEY)"
				opts.err_exit_code = 125
				return opts, false
			}
		case "--label-file":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--label-file requires a file path"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "--label-file requires a non-empty file path"
				opts.err_exit_code = 125
				return opts, false
			}
			append(&label_files, val)
		case "-v", "--volume":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--volume (-v) requires <host_path>:<container_path>[:ro|rw]"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			m, merr, mok := parse_volume_spec(val, cwd, allocator)
			if !mok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = merr
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.mounts, m)
		case "--mount":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--mount requires type=bind,source=<host>,target=<guest>[,readonly]"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			m, merr, mok := parse_mount_spec(val, cwd, allocator)
			if !mok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = merr
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.mounts, m)
		case "-w", "--workdir":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--workdir requires a path"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 || strings.index_byte(val, 0) >= 0 {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "--workdir requires a non-empty path without NUL bytes"
				return opts, false
			}
			opts.workdir = val
		case "--entrypoint":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--entrypoint requires a value (use \"\" to clear)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if strings.index_byte(val, 0) >= 0 {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "--entrypoint must not contain NUL bytes"
				return opts, false
			}
			opts.entrypoint = val
			opts.has_entrypoint = true
		case "--hostname":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--hostname requires a name"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(val) == 0 || compose_has_control_chars(val) {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "--hostname requires a non-empty name without control characters"
				return opts, false
			}
			opts.hostname = val
		case "-u", "--user":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--user requires <user|uid>[:<group|gid>]"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			uspec, uok := parse_user_spec_full(val)
			if !uok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --user value (expected <user|uid>[:<group|gid>])"
				return opts, false
			}
			opts.user_spec = val
			opts.uid = uspec.uid
			opts.has_uid = uspec.has_uid
			opts.gid = uspec.gid
			opts.has_gid = uspec.has_gid
		case "--platform":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--platform requires a platform (e.g. linux/arm64 or linux/amd64)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			os_str, arch_str, plat_ok := oci.normalize_platform(val)
			if !plat_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = oci.UNSUPPORTED_PLATFORM_ERR_MSG
				return opts, false
			}
			opts.target_os = os_str
			opts.target_arch = arch_str
			opts.platform = oci.canonical_platform(os_str, arch_str)
			opts.platform_explicit = true
		case "--pull":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--pull requires a policy (missing, always, or never)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			pp, pp_ok := parse_pull_policy(val)
			if !pp_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --pull policy (expected missing, always, or never)"
				return opts, false
			}
			opts.pull_policy = pp
		case "--progress":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--progress requires a mode (auto, plain, json, or quiet)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			pm, pm_ok := parse_progress_mode(val)
			if !pm_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --progress mode (expected auto, plain, json, or quiet)"
				return opts, false
			}
			opts.progress_mode = pm
			opts.has_progress_mode = true
		case "--name":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--name requires a container name"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if !is_valid_container_name(val) {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid container name (expected [a-zA-Z0-9][a-zA-Z0-9_.-]*)"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.name = val
		case "-p", "--publish":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--publish (-p) requires [[ip:][host_port]:]<guest_port>[/tcp|/udp]"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			pf_err, pf_ok := parse_port_forward_spec(val, &opts.port_forwards, net.MAX_PORT_FORWARDS)
			if !pf_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = pf_err
				return opts, false
			}
		case "-P", "--publish-all":
			if has_eq {
				if flag == "-P" {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = arg
					return opts, false
				}
				switch inline_val {
				case "true", "1":
					opts.publish_all = true
				case "false", "0":
					opts.publish_all = false
				case:
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "invalid --publish-all boolean value (expected true or false)"
					return opts, false
				}
			} else {
				opts.publish_all = true
			}
		case "--network", "--net":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--network requires a network name or mode (bridge, default, user, none)"
					return opts, false
				}
				i += 1
				val = args[i]
			}
			en, nok := parse_network_mode(val)
			if !nok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "unsupported or invalid --network value ('host' is unsupported; expected a valid network name, bridge, default, user, or none)"
				return opts, false
			}
			opts.enable_net = en
			opts.network = val
		case "--network-alias":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--network-alias requires a DNS alias name"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if !is_valid_network_alias(val) {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --network-alias (expected [a-zA-Z0-9][a-zA-Z0-9_.-]* not ending in '.' or '-')"
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.network_aliases, val)
		case "--restart":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--restart requires a policy (no, always, on-failure[:max-retries], or unless-stopped)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			rp, rp_err, rp_ok := parse_restart_policy(val)
			if !rp_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = rp_err
				opts.err_exit_code = 125
				return opts, false
			}
			opts.restart_policy = rp
		case "--dns":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--dns requires an IPv4 address (e.g. 1.1.1.1)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			dns_ip, dns_ok := parse_dns_ipv4(val)
			if !dns_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --dns IPv4 address (expected dotted IPv4 such as 1.1.1.1)"
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.dns_servers, dns_ip)
		case "--add-host":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--add-host requires <hostname>:<ip|host-gateway>"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			eh, eh_err, eh_ok := parse_add_host_spec(val, allocator)
			if !eh_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = eh_err
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.extra_hosts, eh)
		case "--tmpfs":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--tmpfs requires <container_path>[:options]"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			tm, tm_err, tm_ok := parse_tmpfs_spec(val, allocator)
			if !tm_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = tm_err
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.tmpfs_mounts, tm)
		case "--cap-add":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--cap-add requires a Linux capability name (e.g. SYS_ADMIN or ALL)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			canon, _, _, cok := parse_linux_capability(val)
			if !cok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = fmt.aprintf("invalid --cap-add capability '%s' (unknown Linux capability)", val, allocator = allocator)
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.cap_add, strings.clone(canon, allocator))
		case "--cap-drop":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--cap-drop requires a Linux capability name (e.g. ALL or NET_RAW)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			canon, _, _, cok := parse_linux_capability(val)
			if !cok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = fmt.aprintf("invalid --cap-drop capability '%s' (unknown Linux capability)", val, allocator = allocator)
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.cap_drop, strings.clone(canon, allocator))
		case "--health-cmd":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--health-cmd requires a command string"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			if len(strings.trim_space(val)) == 0 {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "--health-cmd requires a non-empty command string"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.healthcheck.cmd = val
			opts.healthcheck.has_cmd = true
		case "--health-test-json":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--health-test-json requires a JSON string array"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			parsed_test, pt_err, pt_ok := parse_health_test_json(val, allocator)
			if !pt_ok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = pt_err
				opts.err_exit_code = 125
				return opts, false
			}
			for prev in opts.healthcheck.exec_test do delete(prev, allocator)
			delete(opts.healthcheck.exec_test)
			opts.healthcheck.exec_test = parsed_test
			opts.healthcheck.has_exec_test = true
		case "--health-interval":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--health-interval requires a duration (e.g. 500ms, 30s, 1m)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			ns, dok := parse_healthcheck_duration_ns(val)
			if !dok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --health-interval duration (expected non-negative Go/Docker duration such as 500ms, 30s, 1m30s, 0s)"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.healthcheck.interval_ns = ns
			opts.healthcheck.has_interval = true
		case "--health-timeout":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--health-timeout requires a duration (e.g. 500ms, 30s, 1m)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			ns, dok := parse_healthcheck_duration_ns(val)
			if !dok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --health-timeout duration (expected non-negative Go/Docker duration such as 500ms, 30s, 1m30s, 0s)"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.healthcheck.timeout_ns = ns
			opts.healthcheck.has_timeout = true
		case "--health-start-period":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--health-start-period requires a duration (e.g. 0s, 5s, 1m)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			ns, dok := parse_healthcheck_duration_ns(val)
			if !dok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --health-start-period duration (expected non-negative Go/Docker duration such as 0s, 5s, 1m30s)"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.healthcheck.start_period_ns = ns
			opts.healthcheck.has_start_period = true
		case "--health-start-interval":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--health-start-interval requires a duration (e.g. 500ms, 5s, 0s)"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			ns, dok := parse_healthcheck_duration_ns(val)
			if !dok {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --health-start-interval duration (expected non-negative Go/Docker duration such as 500ms, 5s, 0s)"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.healthcheck.start_interval_ns = ns
			opts.healthcheck.has_start_interval = true
		case "--health-retries":
			val := inline_val
			if !has_eq {
				if i + 1 >= len(args) {
					destroy_run_cli_options(&opts, allocator)
					opts.err_msg = "--health-retries requires a non-negative integer"
					opts.err_exit_code = 125
					return opts, false
				}
				i += 1
				val = args[i]
			}
			rv, rok := strconv.parse_int(val)
			if !rok || rv < 0 {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = "invalid --health-retries value (expected non-negative integer)"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.healthcheck.retries = rv
			opts.healthcheck.has_retries = true
		case "--no-healthcheck":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				opts.err_exit_code = 125
				return opts, false
			}
			opts.healthcheck.no_healthcheck = true
		case "--ro", "--read-only":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.read_only = true
		case "--persist":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.persist = true
		case "--no-tty":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.no_tty = true
		case "--no-host-gateway":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.no_host_gateway = true
		case "--verbose-boot":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.verbose_boot = true
		case "--rm":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.auto_rm = true
		case "-d", "--detach":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.detach = true
		case "--interactive":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.interactive = true
		case "--tty":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.tty = true
		case "--init":
			if has_eq {
				destroy_run_cli_options(&opts, allocator)
				opts.err_msg = arg
				return opts, false
			}
			opts.use_init = true
		case "-h", "--help":
			destroy_run_cli_options(&opts, allocator)
			opts.show_help = true
			return opts, true
		case:
			// Accept combined Docker short boolean flags made of {i, t, d, P} (e.g. -i, -t, -it, -di, -dit, -td, -dP, -itP).
			if !has_eq && len(flag) >= 2 && flag[0] == '-' && flag[1] != '-' {
				all_short := true
				has_d := false
				has_i := false
				has_t := false
				has_P := false
				for k := 1; k < len(flag); k += 1 {
					switch flag[k] {
					case 'i':
						has_i = true
					case 't':
						has_t = true
					case 'd':
						has_d = true
					case 'P':
						has_P = true
					case:
						all_short = false
					}
				}
				if all_short {
					if has_d do opts.detach = true
					if has_i do opts.interactive = true
					if has_t do opts.tty = true
					if has_P do opts.publish_all = true
					break
				}
			}
			destroy_run_cli_options(&opts, allocator)
			opts.err_msg = arg
			return opts, false
		}
		i += 1
	}

	if !finalize_run_opts(&opts, env_files[:], label_files[:], lookup_env, allocator) {
		return opts, false
	}
	return opts, true
}

parse_run_args_with_context :: proc(
	args: []string,
	lookup_env: Env_Lookup_Fn,
	cwd: string,
	allocator := context.allocator,
) -> (opts: Run_CLI_Options, ok: bool) {
	return parse_run_args_with_context_impl(args, lookup_env, cwd, allocator)
}

parse_run_args :: proc(args: []string, allocator := context.allocator) -> (opts: Run_CLI_Options, ok: bool) {
	return parse_run_args_with_env(args, os.lookup_env, allocator)
}

@(private)
Detached_Run_Ctx :: struct {
	active:     bool,
	id:         string,
	name:       string,
	log_path:   string,
	ready_path: string,
	auto_rm:    bool,
}

@(private)
Run_Ports_Bound_Ctx :: struct {
	containers_dir: string,
	container_id:   string,
	ready_path:     string,
	detached:       bool,
	ready_signaled: bool,
}

@(private)
on_run_ports_bound :: proc(user_data: rawptr, bound_ports: []vmm.Port_Forward) {
	ctx := (^Run_Ports_Bound_Ctx)(user_data)
	if ctx == nil {
		return
	}
	if len(bound_ports) > 0 {
		updated := format_port_forwards_for_state(bound_ports, context.allocator)
		defer {
			for s in updated do delete(s)
			delete(updated)
		}
		_ = update_container_ports(ctx.containers_dir, ctx.container_id, updated, context.allocator)
	}
	if ctx.detached && len(ctx.ready_path) > 0 && !ctx.ready_signaled {
		_ = os.write_entire_file(ctx.ready_path, transmute([]u8)string("ok\n"))
		ctx.ready_signaled = true
	}
}

@(private)
launch_detached_container :: proc(
	orig_args: []string,
	env: Env_Paths,
	id: string,
	name: string,
	auto_rm: bool,
) -> int {
	run_dir := resolve_ephemeral_run_dir(env, context.allocator)
	defer delete(run_dir)
	_ = ensure_private_dir(run_dir, context.allocator)

	logs_dir := resolve_logs_dir(env, context.allocator)
	defer delete(logs_dir)
	if !ensure_private_dir(logs_dir, context.allocator) {
		fmt.eprintf("error: failed to create logs directory '%s'\n", logs_dir)
		return 1
	}

	log_path := container_log_path(logs_dir, id, context.allocator)
	defer delete(log_path)

	log_file, lerr := os.open(log_path, {.Write, .Create, .Trunc})
	if lerr != nil {
		fmt.eprintf("error: failed to create container log '%s': %v\n", log_path, lerr)
		return 1
	}

	ready_name := fmt.aprintf(".ready-%s", id)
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

	child_cmd := make([dynamic]string, 0, len(orig_args) + 8)
	defer delete(child_cmd)
	append(&child_cmd, exe_path, "_run-detached", id, name, log_path, ready_path, "1" if auto_rm else "0", "--")
	for a in orig_args {
		append(&child_cmd, a)
	}

	proc_h, serr := os.process_start(os.Process_Desc{
		command = child_cmd[:],
		stdout  = log_file,
		stderr  = log_file,
		stdin   = nil,
	})
	_ = os.close(log_file)
	if serr != nil {
		_ = os.remove(log_path)
		fmt.eprintf("error: failed to spawn detached container process: %v\n", serr)
		return 1
	}

	// Wait for child to register container state (writing ready_path) or fail early.
	start := time.tick_now()
	for {
		if os.is_file(ready_path) {
			_ = os.remove(ready_path)
			fmt.println(id)
			return 0
		}
		wstatus: c.int = 0
		wpid := posix.waitpid(posix.pid_t(proc_h.pid), &wstatus, {.NOHANG})
		if wpid == posix.pid_t(proc_h.pid) {
			if os.is_file(ready_path) {
				_ = os.remove(ready_path)
				fmt.println(id)
				return 0
			}
			// Child exited before registering container state — propagate its error output.
			if err_bytes, rerr := os.read_entire_file(log_path, context.allocator); rerr == nil {
				if len(err_bytes) > 0 {
					_, _ = os.write(os.stderr, err_bytes)
				}
				delete(err_bytes)
			}
			_ = os.remove(log_path)
			if posix.WIFEXITED(wstatus) {
				ec := int(posix.WEXITSTATUS(wstatus))
				return ec if ec != 0 else 1
			}
			return 1
		}
		if time.duration_milliseconds(time.tick_since(start)) >= 10_000 {
			_ = os.remove(ready_path)
			fmt.eprintln("error: timed out waiting for detached container to start")
			return 1
		}
		time.sleep(5 * time.Millisecond)
	}
}

cmd_run_detached :: proc(args: []string) -> int {
	// Expected: <id> <name> <log_path> <ready_path> <auto_rm:0|1> -- <orig_run_args...>
	if len(args) < 6 || args[5] != "--" {
		fmt.eprintln("error: invalid internal detached invocation")
		return 2
	}
	id := args[0]
	name := args[1]
	log_path := args[2]
	ready_path := args[3]
	if !is_valid_container_id(id) {
		fmt.eprintln("error: invalid container ID in internal detached invocation")
		return 2
	}
	if len(name) > 0 && !is_valid_container_name(name) {
		fmt.eprintln("error: invalid container name in internal detached invocation")
		return 2
	}
	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	run_dir := resolve_ephemeral_run_dir(env, context.allocator)
	defer delete(run_dir)
	real_run, rok := canonicalize_state_dir(run_dir, context.allocator)
	defer delete(real_run)
	if !rok {
		fmt.eprintln("error: runtime directory does not exist for internal detached invocation")
		return 2
	}
	allowed := [1]string{real_run}
	if !is_path_parent_within_canonical_roots(log_path, allowed[:], context.allocator) ||
	   !is_path_parent_within_canonical_roots(ready_path, allowed[:], context.allocator) {
		fmt.eprintln("error: detached log/ready path must reside inside $DOKAR_HOME/run")
		return 2
	}
	_ = posix.setsid()
	ctx := Detached_Run_Ctx{
		active     = true,
		id         = args[0],
		name       = args[1],
		log_path   = args[2],
		ready_path = args[3],
		auto_rm    = args[4] == "1",
	}
	return cmd_run_internal(args[6:], ctx)
}

cmd_run :: proc(args: []string) -> int {
	return cmd_run_internal(args, Detached_Run_Ctx{})
}

@(private)
cmd_run_internal :: proc(args: []string, detached_ctx: Detached_Run_Ctx) -> int {
	defer if detached_ctx.active && len(detached_ctx.ready_path) > 0 {
		_ = os.remove(detached_ctx.ready_path)
	}

	opts, ok := parse_run_args(args)
	defer destroy_run_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown run option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		fmt.eprintf("Run '%s --help' for usage.\n", cli_prog_name())
		return opts.err_exit_code if opts.err_exit_code != 0 else 2
	}
	if opts.show_help {
		print_usage()
		return 0
	}
	if detached_ctx.active {
		opts.detach = false
		opts.no_tty = true
		if opts.pull_policy == .Always {
			// Parent already pulled the latest manifest before spawning detached child.
			opts.pull_policy = .Missing
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	if opts.has_from_snapshot {
		return run_from_snapshot_internal(opts, args, env, detached_ctx)
	}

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

	cfg_workdir := opts.workdir
	cfg_hostname := opts.hostname
	cfg_entrypoint := opts.entrypoint
	cfg_has_entrypoint := opts.has_entrypoint
	cfg_user_spec := opts.user_spec
	cfg_uid := opts.uid
	cfg_has_uid := opts.has_uid
	cfg_gid := opts.gid
	cfg_has_gid := opts.has_gid
	cfg_envs := opts.envs[:]
	cfg_command := opts.command

	if opts.has_image_ref {
		eff_progress := resolve_progress_mode(opts.progress_mode, opts.has_progress_mode)
		run_reporter := progress_reporter_init_stderr(detached_ctx.active, eff_progress)
		run_pull_opts := progress_pull_options(&run_reporter)
		if opts.platform_explicit {
			run_pull_opts.target_os = opts.target_os
			run_pull_opts.target_arch = opts.target_arch
			run_pull_opts.platform_explicit = true
		}
		t, tok := resolve_oci_run_target(opts, env, run_pull_opts)
		progress_reporter_finish(&run_reporter)
		oci_target = t
		has_oci_target = true
		if !tok {
			fmt.eprintf("error: %s\n", oci_target.err_msg)
			if len(oci_target.err_hint) > 0 {
				fmt.eprintf("  hint: %s\n", oci_target.err_hint)
			}
			return oci_target.exit_code if oci_target.exit_code != 0 else 1
		}
		if oci_target.fell_back_to_amd64 && !detached_ctx.active {
			fmt.eprintln(AMD64_FALLBACK_NOTICE)
		}
		resolved_rootfs = oci_target.rootfs_path
		if !oci_target.used_local_fast {
			// oci.resolve_container_exec already combined Entrypoint + Cmd into argv;
			// leave cfg_has_entrypoint=false so VMM never double-prepends entrypoint.
			cfg_workdir = oci_target.resolved_exec.workdir
			cfg_hostname = oci_target.resolved_exec.hostname
			cfg_entrypoint = ""
			cfg_has_entrypoint = false
			cfg_user_spec = oci_target.user_spec
			cfg_uid = oci_target.uid
			cfg_has_uid = oci_target.has_uid
			cfg_gid = oci_target.gid
			cfg_has_gid = oci_target.has_gid
			cfg_envs = oci_target.resolved_exec.env
			cfg_command = oci_target.resolved_exec.argv
		}
	} else {
		resolved_rootfs = resolve_asset_path_with(
			opts.explicit_rootfs,
			opts.has_explicit_rootfs,
			DEFAULT_ROOTFS_NAME,
			env,
			os.is_file,
			LOCAL_CACHE_DIR,
			context.allocator,
		)
		owns_resolved_rootfs = true
	}

	// Determine resolved container architecture & execution lane (Rosetta 2 for linux/amd64).
	container_os := "linux"
	container_arch := "arm64"
	if has_oci_target {
		if len(oci_target.resolved_os) > 0 do container_os = oci_target.resolved_os
		if len(oci_target.resolved_arch) > 0 do container_arch = oci_target.resolved_arch
	} else if opts.platform_explicit {
		container_os = opts.target_os
		container_arch = opts.target_arch
	}
	container_platform := oci.canonical_platform(container_os, container_arch)
	if len(container_platform) == 0 {
		container_platform = "linux/arm64"
	}
	use_rosetta := container_arch == "amd64"

	if len(resolved_kernel) == 0 || !os.is_file(resolved_kernel) {
		fmt.eprintf("error: kernel image not found at '%s'\n", resolved_kernel)
		fmt.eprintln("  hint: run 'scripts/install.sh' to install guest assets, or pass '--kernel <path>'")
		return 1
	}
	if len(resolved_initrd) == 0 || !os.is_file(resolved_initrd) {
		fmt.eprintf("error: initramfs archive not found at '%s'\n", resolved_initrd)
		fmt.eprintln("  hint: run 'scripts/install.sh' to install guest assets, or pass '--initrd <path>'")
		return 1
	}
	if len(resolved_rootfs) == 0 || !os.is_file(resolved_rootfs) {
		if !opts.has_explicit_rootfs {
			fmt.eprintln("error: no image or --rootfs specified (and no local alpine.img found)")
			fmt.eprintf("  hint: specify an OCI image such as '%s run --rm alpine /bin/sh', or pass '--rootfs <path>'\n", cli_prog_name())
		} else {
			fmt.eprintf("error: rootfs image not found at '%s'\n", resolved_rootfs)
			fmt.eprintf("  hint: check the '--rootfs <path>' argument or build one with '%s mkrootfs --tar <rootfs.tar.gz> --out <img.ext2>'\n", cli_prog_name())
		}
		return 1
	}

	volumes_dir := resolve_volumes_dir(env, context.allocator)
	defer delete(volumes_dir)

	materialize_vols := !opts.detach || detached_ctx.active
	canonical_mounts, mount_err, mount_ok := validate_and_canonicalize_bind_mounts(
		opts.mounts[:],
		context.allocator,
		volumes_dir,
		materialize_vols,
	)
	defer {
		destroy_bind_mounts(canonical_mounts, context.allocator)
		delete(canonical_mounts, context.allocator)
		delete(mount_err, context.allocator)
	}
	if !mount_ok {
		fmt.eprintf("error: %s\n", mount_err)
		return 125
	}
	// For --rm runs, remove anonymous volumes automatically when the container exits (matching Docker).
	auto_rm_effective := detached_ctx.auto_rm if detached_ctx.active else opts.auto_rm
	defer if materialize_vols && auto_rm_effective {
		for m in canonical_mounts {
			if m.kind == .Volume && m.is_anonymous && len(m.volume_name) > 0 {
				vpath := volume_dir_path(volumes_dir, m.volume_name, context.allocator)
				_ = os.remove_all(vpath)
				delete(vpath)
			}
		}
	}

	containers_dir := resolve_containers_dir(env, context.allocator)
	defer delete(containers_dir)

	networks_dir := resolve_networks_dir(env, context.allocator)
	defer delete(networks_dir)

	// Validate named network existence up front (before spawning detached child).
	if opts.enable_net && !is_default_bridge_mode(opts.network) {
		nrec, nst := resolve_network_in_dir(networks_dir, opts.network, context.allocator)
		destroy_network_record(&nrec, context.allocator)
		if nst == .Not_Found {
			fmt.eprintf("error: network '%s' not found\n", opts.network)
			return 125
		}
		if nst == .Ambiguous {
			fmt.eprintf("error: multiple networks match prefix '%s'\n", opts.network)
			return 125
		}
	}

	// Detached parent path: validate name uniqueness & allocate ID before spawning fresh child process
	// (safe on macOS ARM64 — Hypervisor.framework is never initialized before spawn/exec).
	if opts.detach && !detached_ctx.active {
		pre_id, pre_name, id_err, id_msg := allocate_container_identity(containers_dir, opts.name, context.allocator)
		defer delete(pre_id)
		defer delete(pre_name)
		defer delete(id_msg)
		if id_err != .None {
			fmt.eprintf("error: %s\n", id_msg)
			return 125 if (id_err == .Invalid_Name || id_err == .Duplicate_Name) else 1
		}
		return launch_detached_container(args, env, pre_id, pre_name, opts.auto_rm)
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

	net_target := opts.network if opts.enable_net else "none"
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
	net_ip_str := format_ipv4(ep.guest_ip, context.allocator) if opts.enable_net else strings.clone("")
	defer delete(net_ip_str)
	net_gw_str := format_ipv4(ep.gateway_ip, context.allocator) if opts.enable_net else strings.clone("")
	defer delete(net_gw_str)
	net_mac_str := format_mac(ep.guest_mac, context.allocator) if opts.enable_net else strings.clone("")
	defer delete(net_mac_str)

	effective_rootfs := resolved_rootfs
	rootfs_owned := false
	use_overlay := false
	ephem: vmm.Ephemeral_Rootfs
	defer vmm.ephemeral_cleanup(&ephem)

	if !opts.read_only && !opts.persist {
		force_overlay_val, has_force_overlay := os.lookup_env("DOKAR_NO_CLONEFILE", context.allocator)
		force_overlay := has_force_overlay && force_overlay_val == "1"
		if has_force_overlay {
			delete(force_overlay_val)
		}

		if auto_rm_effective {
			run_dir := resolve_ephemeral_run_dir(env, context.allocator)
			defer delete(run_dir)

			e, eok := vmm.ephemeral_prepare(resolved_rootfs, run_dir, force_overlay, context.allocator)
			if !eok {
				fmt.eprintf("error: failed to prepare ephemeral rootfs from '%s'\n", resolved_rootfs)
				return 1
			}
			ephem = e
		} else {
			storage_root := resolve_container_storage_root(env, context.allocator)
			defer delete(storage_root)
			dst_rootfs := container_rootfs_path(storage_root, pre_id, context.allocator)
			defer delete(dst_rootfs)

			e, eok := vmm.clone_rootfs_to_path(resolved_rootfs, dst_rootfs, force_overlay, context.allocator)
			if !eok {
				fmt.eprintf("error: failed to prepare container rootfs at '%s'\n", dst_rootfs)
				return 1
			}
			ephem = e
			rootfs_owned = ephem.is_clone
		}
		effective_rootfs = ephem.path
		use_overlay = ephem.use_overlay
	}

	// Register daemonless running-container state record (retained as exited when !--rm, cleaned when --rm).
	display_image := opts.image_ref if opts.has_image_ref else resolved_rootfs
	cmd_display := format_command_for_state(cfg_has_entrypoint, cfg_entrypoint, cfg_command, context.allocator)
	defer delete(cmd_display)
	if opts.publish_all && has_oci_target && !oci_target.used_local_fast && len(oci_target.exposed_ports) > 0 {
		if pa_err, pa_ok := merge_exposed_ports_for_publish_all(&opts.port_forwards, oci_target.exposed_ports, net.MAX_PORT_FORWARDS); !pa_ok {
			fmt.eprintf("error: %s\n", pa_err)
			return 125
		}
	}
	port_strs := format_port_forwards_for_state(opts.port_forwards[:], context.allocator)
	defer {
		for ps in port_strs do delete(ps)
		delete(port_strs)
	}
	port_spec_strs := format_port_specs_for_state(opts.port_forwards[:], context.allocator)
	defer {
		for ps in port_spec_strs do delete(ps)
		delete(port_spec_strs)
	}
	extra_host_strs := format_extra_hosts_for_state(opts.extra_hosts[:], context.allocator)
	defer {
		for eh in extra_host_strs do delete(eh)
		delete(extra_host_strs)
	}
	dns_strs := make([]string, len(opts.dns_servers), context.allocator)
	for ip, idx in opts.dns_servers {
		dns_strs[idx] = format_ipv4(ip, context.allocator)
	}
	defer {
		for ds in dns_strs do delete(ds)
		delete(dns_strs)
	}
	tmpfs_spec_strs := format_tmpfs_specs_for_state(opts.tmpfs_mounts[:], context.allocator)
	defer {
		for ts in tmpfs_spec_strs do delete(ts)
		delete(tmpfs_spec_strs)
	}
	net_mode := "none"
	if opts.enable_net {
		if ep.is_named {
			net_mode = ep.network_name
		} else {
			net_mode = opts.network if len(opts.network) > 0 else "user"
		}
	}

	exec_dir := resolve_exec_dir(env, context.allocator)
	defer delete(exec_dir)
	exec_sock_path := container_exec_sock_path(exec_dir, pre_id, context.allocator)
	defer delete(exec_sock_path)

	stats_dir := resolve_stats_dir(env, context.allocator)
	defer delete(stats_dir)
	stats_path := container_stats_path(stats_dir, pre_id, context.allocator)
	defer delete(stats_path)

	// Foreground containers capture console output to $DOKAR_HOME/containers/<id>/console.log
	// alongside live terminal output; detached containers already redirect stdout/stderr to detached_ctx.log_path.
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

	image_labels := oci_target.image_labels if (has_oci_target && !oci_target.used_local_fast) else nil
	merged_labels := merge_container_labels(image_labels, opts.labels[:], context.allocator)
	defer destroy_container_labels(merged_labels, context.allocator)

	has_img_hc := has_oci_target && !oci_target.used_local_fast && oci_target.has_healthcheck
	eff_healthcheck := resolve_effective_healthcheck(has_img_hc, oci_target.healthcheck, opts.healthcheck, context.allocator)
	defer destroy_healthcheck_config(&eff_healthcheck, context.allocator)

	// Docker Engine defaults container hostname to the 12-char container ID when --hostname is omitted,
	// avoiding Linux's default "(none)" which rejects hostname validators (e.g. postfix in pgadmin4).
	if len(cfg_hostname) == 0 && len(pre_id) > 0 {
		cfg_hostname = pre_id
	}
	replay_cfg := Container_Replay_Config{
		rootfs_path      = effective_rootfs,
		rootfs_owned     = rootfs_owned,
		base_rootfs_path = resolved_rootfs,
		kernel_path      = opts.explicit_kernel if opts.has_explicit_kernel else "",
		initrd_path      = opts.explicit_initrd if opts.has_explicit_initrd else "",
		use_overlay      = use_overlay,
		persist          = opts.persist,
		argv             = cfg_command,
		entrypoint       = cfg_entrypoint,
		has_entrypoint   = cfg_has_entrypoint,
		env              = cfg_envs,
		workdir          = cfg_workdir,
		hostname         = cfg_hostname,
		user             = cfg_user_spec,
		use_init         = opts.use_init,
		tty              = opts.tty,
		interactive      = opts.interactive,
		port_specs       = port_spec_strs,
		restart_policy   = opts.restart_policy,
		extra_hosts      = extra_host_strs,
		dns_servers      = dns_strs,
		tmpfs_specs      = tmpfs_spec_strs,
		cap_add          = opts.cap_add[:],
		cap_drop         = opts.cap_drop[:],
		platform         = container_platform,
		network_id       = ep.network_id,
		network_ip       = net_ip_str,
		network_gateway  = net_gw_str,
		network_mac      = net_mac_str,
		network_aliases  = opts.network_aliases[:],
		labels           = merged_labels,
		healthcheck      = eff_healthcheck,
	}

	final_exit_code := 1
	container_handle, reg_err, reg_msg := register_container_state(
		containers_dir,
		opts.name,
		i32(posix.getpid()),
		display_image,
		cmd_display,
		opts.mem_mib,
		port_strs,
		net_mode,
		opts.read_only,
		!opts.read_only && !opts.persist,
		true,
		context.allocator,
		canonical_mounts,
		opts.cpus,
		detached_ctx.active,
		auto_rm_effective,
		state_log_path,
		pre_id,
		pre_name,
		exec_sock_path,
		replay_cfg,
	)
	defer delete(reg_msg)
	if reg_err != .None {
		if rootfs_owned && len(effective_rootfs) > 0 {
			storage_root := resolve_container_storage_root(env, context.allocator)
			sdir := container_storage_dir(storage_root, pre_id, context.allocator)
			_ = os.remove_all(sdir)
			delete(sdir)
			delete(storage_root)
		}
		if len(fg_log_path) > 0 {
			_ = os.remove(fg_log_path)
			if strings.has_suffix(fg_log_path, "/console.log") {
				parent := fg_log_path[:len(fg_log_path) - len("/console.log")]
				if strings.has_suffix(parent, pre_id) {
					_ = os.remove(parent)
				}
			}
		}
		fmt.eprintf("error: %s\n", reg_msg)
		return 125 if (reg_err == .Invalid_Name || reg_err == .Duplicate_Name) else 1
	}
	defer finish_container_state(&container_handle, final_exit_code, context.allocator)

	// Persist actual OS-assigned ephemeral ports to container state and signal detached readiness
	// once VMM devices and host port listeners have bound cleanly.
	ports_ctx := Run_Ports_Bound_Ctx{
		containers_dir = containers_dir,
		container_id   = container_handle.id,
		ready_path     = detached_ctx.ready_path,
		detached       = detached_ctx.active,
	}

	vmm_net_cfg := build_vmm_net_config(ep, container_handle.id, container_handle.name, opts.network_aliases[:], i32(posix.getpid()), opts.dns_servers[:])
	vmm_net_cfg.block_host_loopback = opts.no_host_gateway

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

	trusted_snapshots_dir := resolve_snapshots_dir(env, context.allocator)
	defer delete(trusted_snapshots_dir)

	cap_drop_mask, has_cap_drop_mask, bad_cap, cap_ok := resolve_cap_drop_mask(opts.cap_add[:], opts.cap_drop[:])
	if !cap_ok {
		fmt.eprintf("error: invalid Linux capability '%s'\n", bad_cap)
		return 125
	}

	cfg := vmm.Boot_Config{
		kernel_path      = resolved_kernel,
		initrd_path      = resolved_initrd,
		rootfs_path      = effective_rootfs,
		cmdline          = RUN_CMDLINE_VERBOSE if opts.verbose_boot else RUN_CMDLINE_QUIET,
		mem_mib          = opts.mem_mib,
		vcpu_count       = opts.cpus,
		run_mode         = true,
		read_only        = opts.read_only,
		use_overlay      = use_overlay,
		enable_net       = opts.enable_net,
		use_rosetta      = use_rosetta,
		net_config       = vmm_net_cfg,
		port_forwards    = opts.port_forwards[:],
		mounts           = canonical_mounts,
		extra_hosts      = opts.extra_hosts[:],
		tmpfs_mounts     = opts.tmpfs_mounts[:],
		cap_drop_mask     = cap_drop_mask,
		has_cap_drop_mask = has_cap_drop_mask,
		console_log_path = vmm_console_log_path,
		console_ts_log_path = vmm_console_ts_log_path,
		no_tty           = opts.no_tty,
		verbose_boot     = opts.verbose_boot,
		workdir        = cfg_workdir,
		hostname       = cfg_hostname,
		entrypoint     = cfg_entrypoint,
		has_entrypoint = cfg_has_entrypoint,
		user_spec      = cfg_user_spec,
		uid            = cfg_uid,
		has_uid        = cfg_has_uid,
		gid            = cfg_gid,
		has_gid        = cfg_has_gid,
		envs           = cfg_envs,
		command        = cfg_command,
		exec_sock_path = exec_sock_path,
		stats_path     = stats_path,
		snapshot_dir   = trusted_snapshots_dir,
		on_ports_bound      = on_run_ports_bound,
		on_ports_bound_data = &ports_ctx,
		docker_sock_handler = docker_sock_handler,
	}

	sup := run_supervised_boot(cfg, opts.restart_policy, containers_dir, container_handle.id, opts.port_forwards[:], &ports_ctx, eff_healthcheck)
	res := sup.last_boot_result

	if opts.verbose_boot {
		total_exits := res.stats.mmio_reads +
			res.stats.mmio_writes +
			res.stats.hvc_calls +
			res.stats.smc_calls +
			res.stats.sysreg_traps +
			res.stats.wfi_traps +
			res.stats.vtimer_exits
		fmt.eprintf(
			"dokar run stats: stop=%v exit=%d(has=%v) wall=%.3fms exits[total=%d mmio_r=%d mmio_w=%d hvc=%d sysreg=%d wfi=%d vtimer=%d] blk[kicks=%d irqs=%d r=%d(%dB) w=%d(%dB) flush=%d err=%d] net[tx=%d(%dB) rx=%d(%dB) irqs=%d]\n",
			res.stop_reason, res.exit_code, res.has_exit_code,
			duration_ms(res.timings.total_wall),
			total_exits,
			res.stats.mmio_reads, res.stats.mmio_writes,
			res.stats.hvc_calls, res.stats.sysreg_traps,
			res.stats.wfi_traps, res.stats.vtimer_exits,
			res.blk_stats.kicks, res.blk_stats.irqs,
			res.blk_stats.reads, res.blk_stats.bytes_read,
			res.blk_stats.writes, res.blk_stats.bytes_written,
			res.blk_stats.flushes, res.blk_stats.io_errors,
			res.net_stats.tx_packets, res.net_stats.tx_bytes,
			res.net_stats.rx_packets, res.net_stats.rx_bytes,
			res.net_stats.irqs,
		)
		if len(canonical_mounts) > 0 {
			fmt.eprintf(
				"dokar fs stats: mounts=%d kicks=%d req=%d hiprio=%d r=%dB w=%dB err=%d irqs=%d\n",
				len(canonical_mounts),
				res.fs_stats.kicks, res.fs_stats.requests, res.fs_stats.hiprio_ops,
				res.fs_stats.bytes_read, res.fs_stats.bytes_writ,
				res.fs_stats.errors, res.fs_stats.irqs,
			)
		}
		if res.balloon_stats.reporting_kicks > 0 || res.balloon_stats.stats_kicks > 0 || res.balloon_stats.inflate_kicks > 0 || res.balloon_stats.total_bytes_reclaimed > 0 {
			fmt.eprintf(
				"dokar balloon stats: reclaimed=%dB(report=%dB inflate=%dB) madvise=%d(err=%d) kicks[inf=%d def=%d stats=%d rep=%d] pages[target=%d actual=%d] ctrl[inf=%d def=%d majflt=%d]\n",
				res.balloon_stats.total_bytes_reclaimed,
				res.balloon_stats.reporting_bytes_reclaimed,
				res.balloon_stats.inflate_bytes_reclaimed,
				res.balloon_stats.madvise_calls,
				res.balloon_stats.madvise_errors,
				res.balloon_stats.inflate_kicks, res.balloon_stats.deflate_kicks,
				res.balloon_stats.stats_kicks, res.balloon_stats.reporting_kicks,
				res.balloon_stats.target_pages, res.balloon_stats.actual_pages,
				res.balloon_stats.controller_inflates, res.balloon_stats.controller_deflates, res.balloon_stats.controller_majflt_backoffs,
			)
		}
		if opts.cpus > 1 {
			fmt.eprintf("dokar smp: vcpus=%d\n", opts.cpus)
		}
	}

	if res.stop_reason == .Error {
		fmt.eprintf("dokar error: %s\n", res.err_msg)
		final_exit_code = 1
		return 1
	}
	final_exit_code = sup.exit_code
	return sup.exit_code
}

cmd_boot :: proc(args: []string, exe_path: string) -> int {
	opts, ok := parse_boot_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown boot option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		fmt.eprintf("Run '%s --help' for usage.\n", cli_prog_name())
		return 2
	}
	if opts.show_help {
		print_usage()
		return 0
	}

	cfg := vmm.Boot_Config{
		cmdline      = opts.cmdline,
		mem_mib      = opts.mem_mib,
		vcpu_count   = opts.vcpu_count,
		init_marker  = opts.init_marker,
		quiet_serial = opts.quiet_serial,
	}
	explicit_kernel := opts.explicit_kernel
	has_explicit_kernel := opts.has_explicit_kernel
	explicit_initrd := opts.explicit_initrd
	has_explicit_initrd := opts.has_explicit_initrd

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	resolved_kernel := resolve_asset_path_with(
		explicit_kernel,
		has_explicit_kernel,
		DEFAULT_KERNEL_NAME,
		env,
		os.is_file,
		LOCAL_CACHE_DIR,
		context.allocator,
	)
	defer delete(resolved_kernel)

	resolved_initrd := resolve_asset_path_with(
		explicit_initrd,
		has_explicit_initrd,
		DEFAULT_INITRD_NAME,
		env,
		os.is_file,
		LOCAL_CACHE_DIR,
		context.allocator,
	)
	defer delete(resolved_initrd)

	cfg.kernel_path = resolved_kernel
	cfg.initrd_path = resolved_initrd

	if len(cfg.kernel_path) == 0 || !os.is_file(cfg.kernel_path) {
		fmt.eprintf("error: kernel image not found at '%s'\n", cfg.kernel_path)
		if !has_explicit_kernel {
			fmt.eprintf("  checked default data dir and local fallback '%s'\n", LOCAL_CACHE_KERNEL)
			fmt.eprintln("  hint: run 'scripts/install.sh' to install guest assets, or pass '--kernel <path>'")
		} else {
			fmt.eprintln("  hint: check the '--kernel <path>' argument, or run 'scripts/install.sh' to install default assets")
		}
		return 1
	}

	if len(cfg.initrd_path) > 0 && !os.is_file(cfg.initrd_path) {
		fmt.eprintf("error: initramfs archive not found at '%s'\n", cfg.initrd_path)
		if !has_explicit_initrd {
			fmt.eprintf("  checked default data dir and local fallback '%s'\n", LOCAL_CACHE_INITRD)
			fmt.eprintln("  hint: run 'scripts/install.sh' to install guest assets, or pass '--initrd <path>'")
		} else {
			fmt.eprintln("  hint: check the '--initrd <path>' argument, or run 'scripts/install.sh' to install default assets")
		}
		return 1
	}

	res := vmm.boot(cfg)

	// Measure dokar binary size
	bin_size: i64 = -1
	if fi, serr := os.stat(exe_path, context.allocator); serr == nil {
		bin_size = fi.size
		os.file_info_delete(fi, context.allocator)
	}

	fmt.eprintln("\n--- dokar boot summary ---")
	fmt.eprintf("Stop reason:           %v\n", res.stop_reason)
	if len(res.err_msg) > 0 {
		fmt.eprintf("Error:                 %s\n", res.err_msg)
	}
	if cfg.vcpu_count > 1 {
		fmt.eprintf("vCPUs:                 %d\n", cfg.vcpu_count)
	}
	fmt.eprintf("VM/RAM/GIC/vCPU setup: %.3f ms\n", duration_ms(res.timings.vm_setup))
	fmt.eprintf("Kernel+initrd+FDT load:%.3f ms (kernel=%d B, initrd=%d B, dtb=%d B)\n",
		duration_ms(res.timings.image_load), res.kernel_size, res.initrd_size, res.dtb_size)
	if res.timings.has_first_serial {
		fmt.eprintf("vCPU -> first serial:  %.3f ms\n", duration_ms(res.timings.vcpu_to_serial))
	} else {
		fmt.eprintln("vCPU -> first serial:  n/a")
	}
	if res.timings.has_init_marker {
		fmt.eprintf("vCPU -> /init marker:  %.3f ms\n", duration_ms(res.timings.vcpu_to_init))
	} else {
		fmt.eprintln("vCPU -> /init marker:  n/a")
	}
	fmt.eprintf("vCPU -> clean exit:    %.3f ms\n", duration_ms(res.timings.vcpu_to_exit))
	fmt.eprintf("Total boot-to-exit:    %.3f ms\n", duration_ms(res.timings.total_wall))
	if bin_size >= 0 {
		fmt.eprintf("dokar binary size:     %d bytes (%.1f KiB)\n", bin_size, f64(bin_size) / 1024.0)
	}
	fmt.eprintf("VM exits:              mmio_r=%d mmio_w=%d hvc=%d smc=%d sysreg=%d wfi=%d vtimer=%d serial_bytes=%d\n",
		res.stats.mmio_reads,
		res.stats.mmio_writes,
		res.stats.hvc_calls,
		res.stats.smc_calls,
		res.stats.sysreg_traps,
		res.stats.wfi_traps,
		res.stats.vtimer_exits,
		res.stats.serial_bytes,
	)

	if res.stop_reason == .System_Off || res.stop_reason == .System_Reset || res.stop_reason == .CPU_Off {
		return 0
	}
	return 1
}

main :: proc() {
	args := os.args
	if len(args) > 0 {
		set_cli_prog_name(args[0])
	}
	if len(args) < 2 {
		print_usage()
		os.exit(0)
	}

	subcmd := args[1]
	code := 0
	switch subcmd {
	case "run":
		code = cmd_run(args[2:])
	case "build":
		code = cmd_build(args[2:])
	case "builder":
		code = cmd_builder(args[2:])
	case "_build-run":
		code = cmd_build_run_internal(args[2:])
	case "tag":
		code = cmd_tag(args[2:])
	case "_run-detached":
		code = cmd_run_detached(args[2:])
	case "_start-detached":
		code = cmd_start_detached(args[2:])
	case "pull":
		code = cmd_pull(args[2:])
	case "push":
		code = cmd_push(args[2:])
	case "login":
		code = cmd_login(args[2:])
	case "logout":
		code = cmd_logout(args[2:])
	case "images":
		code = cmd_images(args[2:])
	case "image":
		code = cmd_image(args[2:])
	case "rmi":
		code = cmd_rmi(args[2:])
	case "ps":
		code = cmd_ps(args[2:])
	case "start":
		code = cmd_start(args[2:])
	case "restart":
		code = cmd_restart(args[2:])
	case "exec":
		code = cmd_exec(args[2:])
	case "cp":
		code = cmd_cp(args[2:])
	case "logs":
		code = cmd_logs(args[2:])
	case "port":
		code = cmd_port(args[2:])
	case "wait":
		code = cmd_wait(args[2:])
	case "rm":
		code = cmd_rm(args[2:])
	case "stop":
		code = cmd_stop(args[2:])
	case "kill":
		code = cmd_kill(args[2:])
	case "stats":
		code = cmd_stats(args[2:])
	case "inspect":
		code = cmd_inspect(args[2:], .Auto)
	case "container":
		code = cmd_container(args[2:])
	case "volume":
		code = cmd_volume(args[2:])
	case "network":
		code = cmd_network(args[2:])
	case "compose":
		code = cmd_compose(args[2:])
	case "snapshot":
		code = cmd_snapshot(args[2:])
	case "system":
		code = cmd_system(args[2:])
	case "version", "--version", "-v":
		code = cmd_version(args[2:])
	case "info":
		code = cmd_info(args[2:])
	case "boot":
		code = cmd_boot(args[2:], args[0])
	case "mkrootfs":
		code = cmd_mkrootfs(args[2:])
	case "pack-initrd":
		code = cmd_pack_initrd(args[2:])
	case "help", "-h", "--help":
		print_usage()
		code = 0
	case:
		fmt.eprintf("error: unknown command '%s'\n\n", subcmd)
		print_usage_err()
		code = 2
	}
	os.exit(code)
}

@(private)
parse_port_u16 :: proc(s: string, allow_zero: bool) -> (u16, bool) {
	if len(s) == 0 {
		return 0, false
	}
	v: u32 = 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		v = v * 10 + u32(ch - '0')
		if v > 65535 {
			return 0, false
		}
	}
	if !allow_zero && v == 0 {
		return 0, false
	}
	return u16(v), true
}

@(private)
parse_bind_ipv4 :: proc(s: string) -> (ip: [4]u8, ok: bool) {
	if len(s) == 0 {
		return {}, false
	}
	if s == "localhost" {
		return {127, 0, 0, 1}, true
	}
	octet_idx := 0
	val: u32 = 0
	digits := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch >= '0' && ch <= '9' {
			val = val * 10 + u32(ch - '0')
			if val > 255 {
				return {}, false
			}
			digits += 1
		} else if ch == '.' {
			if digits == 0 || octet_idx >= 3 {
				return {}, false
			}
			ip[octet_idx] = u8(val)
			octet_idx += 1
			val = 0
			digits = 0
		} else {
			return {}, false
		}
	}
	if digits == 0 || octet_idx != 3 {
		return {}, false
	}
	ip[3] = u8(val)
	return ip, true
}

// Strict IPv4 parser for --dns (rejects hostnames such as "localhost" and unspecified 0.0.0.0).
parse_dns_ipv4 :: proc(s: string) -> (ip: [4]u8, ok: bool) {
	if len(s) == 0 || s == "localhost" {
		return {}, false
	}
	ip, ok = parse_bind_ipv4(s)
	if !ok || ip == {0, 0, 0, 0} {
		return {}, false
	}
	return ip, true
}

@(private)
parse_port_range_u16 :: proc(s: string, allow_zero_single: bool) -> (start_port: u16, end_port: u16, is_range: bool, ok: bool) {
	if len(s) == 0 {
		return 0, 0, false, false
	}
	dash := strings.index_byte(s, '-')
	if dash < 0 {
		p, pok := parse_port_u16(s, allow_zero_single)
		if !pok {
			return 0, 0, false, false
		}
		return p, p, false, true
	}
	// Reject multiple dashes or empty endpoints.
	if strings.index_byte(s[dash + 1:], '-') >= 0 {
		return 0, 0, false, false
	}
	sp, sok := parse_port_u16(s[:dash], false)
	if !sok {
		return 0, 0, false, false
	}
	ep, eok := parse_port_u16(s[dash + 1:], false)
	if !eok || ep < sp {
		return 0, 0, false, false
	}
	return sp, ep, true, true
}

parse_port_forward :: proc(spec: string) -> (pf: vmm.Port_Forward, ok: bool) {
	if len(spec) == 0 {
		return {}, false
	}
	base := spec
	proto := vmm.Port_Proto.TCP
	if slash := strings.index_byte(base, '/'); slash >= 0 {
		switch base[slash + 1:] {
		case "tcp":
			proto = .TCP
		case "udp":
			proto = .UDP
		case:
			return {}, false
		}
		base = base[:slash]
	}
	if len(base) == 0 {
		return {}, false
	}

	bind_ip := [4]u8{0, 0, 0, 0}
	has_bind_ip := false
	host_port: u16 = 0
	guest_str: string

	c1 := strings.index_byte(base, ':')
	if c1 < 0 {
		// Ephemeral host port: `<guest>` (e.g. 80, 80/tcp, 80/udp)
		guest_str = base
	} else {
		rest := base[c1 + 1:]
		c2 := strings.index_byte(rest, ':')
		host_str: string
		if c2 < 0 {
			// `[host]:<guest>` (e.g. 8080:80, 0:80, :80)
			host_str = base[:c1]
			guest_str = rest
		} else {
			// `<ip>:[host]:<guest>` (e.g. 127.0.0.1:8080:80, 0.0.0.0:5353:5353/udp, 0.0.0.0:0:80)
			ip_ok: bool
			bind_ip, ip_ok = parse_bind_ipv4(base[:c1])
			if !ip_ok {
				return {}, false
			}
			has_bind_ip = true
			host_str = rest[:c2]
			guest_str = rest[c2 + 1:]
			if strings.index_byte(guest_str, ':') >= 0 {
				return {}, false
			}
		}
		if len(host_str) > 0 {
			hok: bool
			host_port, hok = parse_port_u16(host_str, true)
			if !hok {
				return {}, false
			}
		}
	}

	gp, gok := parse_port_u16(guest_str, false)
	if !gok {
		return {}, false
	}
	return vmm.Port_Forward{
		bind_ip     = bind_ip,
		has_bind_ip = has_bind_ip,
		host_port   = host_port,
		guest_port  = gp,
		proto       = proto,
	}, true
}

// Parses a single port or port-range -p / --publish spec and appends all expanded
// forwards to `out`, validating matching range lengths and respecting `max_total`.
parse_port_forward_spec :: proc(
	spec: string,
	out: ^[dynamic]vmm.Port_Forward,
	max_total := net.MAX_PORT_FORWARDS,
) -> (err_msg: string, ok: bool) {
	if len(spec) == 0 {
		return "invalid --publish (-p) port spec (expected [[ip:][host_port[-end]]:]<guest_port[-end]>[/tcp|/udp] with guest port 1..65535)", false
	}
	base := spec
	proto := vmm.Port_Proto.TCP
	if slash := strings.index_byte(base, '/'); slash >= 0 {
		switch base[slash + 1:] {
		case "tcp":
			proto = .TCP
		case "udp":
			proto = .UDP
		case:
			return "invalid --publish (-p) protocol (expected /tcp or /udp)", false
		}
		base = base[:slash]
	}
	if len(base) == 0 {
		return "invalid --publish (-p) port spec (expected [[ip:][host_port[-end]]:]<guest_port[-end]>[/tcp|/udp] with guest port 1..65535)", false
	}

	bind_ip := [4]u8{0, 0, 0, 0}
	has_bind_ip := false
	host_str := ""
	guest_str := ""

	c1 := strings.index_byte(base, ':')
	if c1 < 0 {
		guest_str = base
	} else {
		rest := base[c1 + 1:]
		c2 := strings.index_byte(rest, ':')
		if c2 < 0 {
			host_str = base[:c1]
			guest_str = rest
		} else {
			ip_ok: bool
			bind_ip, ip_ok = parse_bind_ipv4(base[:c1])
			if !ip_ok {
				return "invalid --publish (-p) bind IPv4 address", false
			}
			has_bind_ip = true
			host_str = rest[:c2]
			guest_str = rest[c2 + 1:]
			if strings.index_byte(guest_str, ':') >= 0 {
				return "invalid --publish (-p) port spec (expected [[ip:][host_port[-end]]:]<guest_port[-end]>[/tcp|/udp] with guest port 1..65535)", false
			}
		}
	}

	g_start, g_end, g_is_range, gok := parse_port_range_u16(guest_str, false)
	if !gok {
		return "invalid --publish (-p) port spec (expected [[ip:][host_port[-end]]:]<guest_port[-end]>[/tcp|/udp] with guest port 1..65535)", false
	}
	count := int(g_end) - int(g_start) + 1

	h_start: u16 = 0
	use_ephemeral_host := len(host_str) == 0
	if !use_ephemeral_host {
		h_end: u16
		hok: bool
		h_start, h_end, _, hok = parse_port_range_u16(host_str, !g_is_range)
		if !hok {
			return "invalid --publish (-p) host port or port range (expected 1..65535 or 0 for single ephemeral port)", false
		}
		h_count := int(h_end) - int(h_start) + 1
		if h_count != count {
			return "invalid --publish (-p) port range (host and container port ranges must have equal length)", false
		}
	}

	if len(out^) + count > max_total {
		return "too many published ports (exceeds maximum of 32 port forwards per container)", false
	}

	for offset in 0 ..< count {
		hp: u16 = 0 if use_ephemeral_host else (h_start + u16(offset))
		append(out, vmm.Port_Forward{
			bind_ip     = bind_ip,
			has_bind_ip = has_bind_ip,
			host_port   = hp,
			guest_port  = g_start + u16(offset),
			proto       = proto,
		})
	}
	return "", true
}

// Expands OCI image ExposedPorts (e.g. "80/tcp", "53/udp", "8080") into ephemeral
// host port forwards (0.0.0.0:0 -> <guest>/<proto>) for `-P` / `--publish-all`,
// skipping any (guest_port, proto) already explicitly published via `-p`.
merge_exposed_ports_for_publish_all :: proc(
	dst: ^[dynamic]vmm.Port_Forward,
	exposed_ports: []string,
	max_total := net.MAX_PORT_FORWARDS,
) -> (err_msg: string, ok: bool) {
	tmp := make([dynamic]vmm.Port_Forward, 0, len(exposed_ports), context.temp_allocator)
	defer delete(tmp)
	for spec in exposed_ports {
		clear(&tmp)
		if _, pok := parse_port_forward_spec(spec, &tmp, max_total); !pok {
			continue
		}
		for pf in tmp {
			// Force ephemeral 0.0.0.0:0 host binding for image ExposedPorts.
			cand := vmm.Port_Forward{
				bind_ip     = {0, 0, 0, 0},
				has_bind_ip = false,
				host_port   = 0,
				guest_port  = pf.guest_port,
				proto       = pf.proto,
			}
			already := false
			for existing in dst^ {
				if existing.guest_port == cand.guest_port && existing.proto == cand.proto {
					already = true
					break
				}
			}
			if already {
				continue
			}
			if len(dst^) >= max_total {
				return "too many published ports from --publish-all (-P) (exceeds maximum of 32 port forwards per container)", false
			}
			append(dst, cand)
		}
	}
	return "", true
}

parse_network_mode :: proc(mode: string) -> (enable_net: bool, ok: bool) {
	switch mode {
	case "user", "bridge", "default":
		return true, true
	case "none":
		return false, true
	case "host":
		return false, false
	}
	return is_valid_network_name(mode), is_valid_network_name(mode)
}
