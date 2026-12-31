package dokar

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "oci"
import "vmm"

when ODIN_OS == .Darwin {
	foreign import libsystem_cstate "system:System.framework"

	@(private = "file")
	PROC_PIDTBSDINFO :: c.int(3)
	@(private = "file")
	PROC_PIDT_SHORTBSDINFO :: c.int(13)
	@(private = "file")
	PROC_PIDPATHINFO_MAXSIZE :: 4096
	@(private = "file")
	DARWIN_SZOMB :: u32(5)
	@(private = "file")
	DARWIN_PROC_FLAG_INEXIT :: u32(4)
	@(private = "file")
	FLOCK_EX :: c.int(2)
	@(private = "file")
	FLOCK_UN :: c.int(8)

	@(private = "file")
	Proc_BSD_Short_Info :: struct {
		pbsi_pid:    u32,
		pbsi_ppid:   u32,
		pbsi_pgid:   u32,
		pbsi_status: u32,
		pbsi_comm:   [16]u8,
		pbsi_flags:  u32,
		pbsi_uid:    u32,
		pbsi_gid:    u32,
		pbsi_ruid:   u32,
		pbsi_rgid:   u32,
		pbsi_svuid:  u32,
		pbsi_svgid:  u32,
		pbsi_rfu:    u32,
	}

	@(private = "file")
	Proc_BSD_Info :: struct {
		pbi_flags:        u32,
		pbi_status:       u32,
		pbi_xstatus:      u32,
		pbi_pid:          u32,
		_pad:             [104]u8,
		pbi_start_tvsec:  u64,
		pbi_start_tvusec: u64,
	}
	#assert(size_of(Proc_BSD_Info) == 136)
	#assert(offset_of(Proc_BSD_Info, pbi_start_tvsec) == 120)
	#assert(offset_of(Proc_BSD_Info, pbi_start_tvusec) == 128)

	@(default_calling_convention = "c")
	foreign libsystem_cstate {
		arc4random   :: proc() -> u32 ---
		proc_pidinfo :: proc(pid: c.int, flavor: c.int, arg: u64, buffer: rawptr, buffersize: c.int) -> c.int ---
		proc_pidpath :: proc(pid: c.int, buffer: rawptr, buffersize: u32) -> c.int ---
		flock        :: proc(fd: c.int, operation: c.int) -> c.int ---
	}
}

@(private)
g_container_state_mu: sync.Mutex

@(private)
g_save_tmp_seq: u64

Container_Label :: struct {
	key:   string,
	value: string,
}

Container_Replay_Config :: struct {
	rootfs_path:      string,
	rootfs_owned:     bool,
	base_rootfs_path: string,
	kernel_path:      string,
	initrd_path:      string,
	use_overlay:      bool,
	persist:          bool,
	argv:             []string,
	entrypoint:       string,
	has_entrypoint:   bool,
	env:              []string,
	workdir:          string,
	hostname:         string,
	user:             string,
	use_init:         bool,
	tty:              bool,
	interactive:      bool,
	port_specs:       []string,
	restart_policy:   Restart_Policy,
	extra_hosts:      []string,
	dns_servers:      []string,
	tmpfs_specs:      []string,
	cap_add:          []string,
	cap_drop:         []string,
	platform:         string,
	network_id:       string,
	network_ip:       string,
	network_gateway:  string,
	network_mac:      string,
	network_aliases:  []string,
	labels:           []Container_Label,
	healthcheck:      Healthcheck_Config,
}

Container_Record :: struct {
	id:             string,
	name:           string,
	pid:            i32,
	pid_start_usec: u64,
	image:          string,
	command:      string,
	created_unix: i64,
	finished_unix: i64,
	mem_mib:      u64,
	vcpus:        u32,
	ports:        []string,
	mounts:       []vmm.Bind_Mount,
	network_mode: string,
	read_only:    bool,
	ephemeral:    bool,
	detached:     bool,
	auto_rm:      bool,
	status:       string,
	exit_code:    int,
	log_path:     string,
	exec_sock_path: string,
	// Replayable container launch configuration (backward-compatible optional JSON fields).
	rootfs_path:      string,
	rootfs_owned:     bool,
	base_rootfs_path: string,
	kernel_path:      string,
	initrd_path:      string,
	use_overlay:      bool,
	persist:          bool,
	argv:             []string,
	entrypoint:       string,
	has_entrypoint:   bool,
	env:              []string,
	workdir:          string,
	hostname:         string,
	user:             string,
	use_init:         bool,
	tty:              bool,
	interactive:      bool,
	port_specs:       []string,
	restart_policy:   Restart_Policy,
	restart_count:    int,
	manually_stopped: bool,
	extra_hosts:      []string,
	dns_servers:      []string,
	tmpfs_specs:      []string,
	cap_add:          []string,
	cap_drop:         []string,
	platform:         string,
	network_id:       string,
	network_ip:       string,
	network_gateway:  string,
	network_mac:      string,
	network_aliases:  []string,
	labels:           []Container_Label,
	healthcheck:      Healthcheck_Config,
	health:           Health_State,
}

Container_State_Handle :: struct {
	state_path:         string,
	log_path:           string,
	exec_sock_path:     string,
	id:                 string,
	name:               string,
	signal_armed:       bool,
	keep_on_exit:       bool,
	remove_log_on_exit: bool,
	active:             bool,
}

Container_Lookup_Status :: enum {
	Found,
	Not_Found,
	Ambiguous,
}

Container_Register_Error :: enum {
	None,
	Invalid_Name,
	Duplicate_Name,
	IO_Error,
}

PID_Alive_Fn :: #type proc(pid: i32) -> bool
PID_Verify_Fn :: #type proc(rec: Container_Record) -> bool

// Resolves canonical (platform, os, arch) for a Container_Record, defaulting legacy
// records without a persisted platform field to ("linux/arm64", "linux", "arm64").
container_effective_platform :: proc(rec: Container_Record) -> (platform: string, os_str: string, arch_str: string) {
	if len(rec.platform) > 0 {
		if norm_os, norm_arch, ok := oci.normalize_platform(rec.platform); ok {
			canon := oci.canonical_platform(norm_os, norm_arch)
			if len(canon) > 0 {
				return canon, norm_os, norm_arch
			}
		}
	}
	return "linux/arm64", "linux", "arm64"
}

container_uses_rosetta :: proc(rec: Container_Record) -> bool {
	_, _, arch := container_effective_platform(rec)
	return arch == "amd64"
}

destroy_container_labels :: proc(labels: []Container_Label, allocator := context.allocator) {
	for l in labels {
		delete(l.key, allocator)
		delete(l.value, allocator)
	}
	delete(labels, allocator)
}

upsert_container_label :: proc(
	labels: ^[dynamic]Container_Label,
	key: string,
	value: string,
	allocator := context.allocator,
) {
	for &existing in labels^ {
		if existing.key == key {
			delete(existing.value, allocator)
			existing.value = strings.clone(value, allocator)
			return
		}
	}
	append(labels, Container_Label{
		key   = strings.clone(key, allocator),
		value = strings.clone(value, allocator),
	})
}

// Parses a Docker CLI `-l`/`--label KEY[=VALUE]` specification.
// When `=VALUE` is omitted, looks up `KEY` in host env (or defaults to "" per Docker CLI).
append_label_flag :: proc(
	labels: ^[dynamic]Container_Label,
	spec: string,
	lookup_env: Env_Lookup_Fn,
	allocator := context.allocator,
) -> bool {
	if len(spec) == 0 {
		return false
	}
	if eq_idx := strings.index_byte(spec, '='); eq_idx >= 0 {
		if eq_idx == 0 {
			return false
		}
		upsert_container_label(labels, spec[:eq_idx], spec[eq_idx + 1:], allocator)
		return true
	}
	val := ""
	owns_val := false
	if lookup_env != nil {
		if env_val, found := lookup_env(spec, allocator); found {
			val = env_val
			owns_val = true
		}
	}
	defer if owns_val do delete(val, allocator)
	upsert_container_label(labels, spec, val, allocator)
	return true
}

parse_label_file_contents :: proc(
	contents: string,
	lookup_env: Env_Lookup_Fn,
	out: ^[dynamic]Container_Label,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	rem := contents
	line_no := 0
	for {
		line_no += 1
		nl := strings.index_byte(rem, '\n')
		line := rem if nl < 0 else rem[:nl]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) > 0 && trimmed[0] != '#' {
			left_trimmed := strings.trim_left(line, " \t")
			if eq := strings.index_byte(left_trimmed, '='); eq >= 0 {
				key := strings.trim_space(left_trimmed[:eq])
				if len(key) == 0 {
					return fmt.aprintf("invalid label-file line %d: empty label key", line_no, allocator = allocator), false
				}
				val := left_trimmed[eq + 1:]
				upsert_container_label(out, key, val, allocator)
			} else {
				_ = append_label_flag(out, trimmed, lookup_env, allocator)
			}
		}
		if nl < 0 {
			break
		}
		rem = rem[nl + 1:]
	}
	return "", true
}

load_label_file_into :: proc(
	path: string,
	lookup_env: Env_Lookup_Fn,
	out: ^[dynamic]Container_Label,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	if len(path) == 0 {
		return strings.clone("--label-file requires a non-empty file path", allocator), false
	}
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return fmt.aprintf("failed to read --label-file '%s': %v", path, rerr, allocator = allocator), false
	}
	defer delete(data, allocator)

	perr, pok := parse_label_file_contents(string(data), lookup_env, out, allocator)
	if !pok {
		full := fmt.aprintf("invalid --label-file '%s': %s", path, perr, allocator = allocator)
		delete(perr, allocator)
		return full, false
	}
	return "", true
}

merge_container_labels :: proc(
	base: []Container_Label,
	overrides: []Container_Label,
	allocator := context.allocator,
) -> []Container_Label {
	if len(base) == 0 && len(overrides) == 0 {
		return nil
	}
	out := make([dynamic]Container_Label, 0, len(base) + len(overrides), allocator)
	for l in base {
		upsert_container_label(&out, l.key, l.value, allocator)
	}
	for l in overrides {
		upsert_container_label(&out, l.key, l.value, allocator)
	}
	slice.sort_by(out[:], proc(a, b: Container_Label) -> bool {
		return a.key < b.key
	})
	return out[:]
}

destroy_container_record :: proc(rec: ^Container_Record, allocator := context.allocator) {
	delete(rec.id, allocator)
	delete(rec.name, allocator)
	delete(rec.image, allocator)
	delete(rec.command, allocator)
	for p in rec.ports do delete(p, allocator)
	delete(rec.ports, allocator)
	destroy_bind_mounts(rec.mounts, allocator)
	delete(rec.mounts, allocator)
	delete(rec.network_mode, allocator)
	delete(rec.status, allocator)
	delete(rec.log_path, allocator)
	delete(rec.exec_sock_path, allocator)
	delete(rec.rootfs_path, allocator)
	delete(rec.base_rootfs_path, allocator)
	delete(rec.kernel_path, allocator)
	delete(rec.initrd_path, allocator)
	for a in rec.argv do delete(a, allocator)
	delete(rec.argv, allocator)
	delete(rec.entrypoint, allocator)
	for e in rec.env do delete(e, allocator)
	delete(rec.env, allocator)
	delete(rec.workdir, allocator)
	delete(rec.hostname, allocator)
	delete(rec.user, allocator)
	for ps in rec.port_specs do delete(ps, allocator)
	delete(rec.port_specs, allocator)
	for eh in rec.extra_hosts do delete(eh, allocator)
	delete(rec.extra_hosts, allocator)
	for ds in rec.dns_servers do delete(ds, allocator)
	delete(rec.dns_servers, allocator)
	for ts in rec.tmpfs_specs do delete(ts, allocator)
	delete(rec.tmpfs_specs, allocator)
	for c in rec.cap_add do delete(c, allocator)
	delete(rec.cap_add, allocator)
	for c in rec.cap_drop do delete(c, allocator)
	delete(rec.cap_drop, allocator)
	delete(rec.platform, allocator)
	delete(rec.network_id, allocator)
	delete(rec.network_ip, allocator)
	delete(rec.network_gateway, allocator)
	delete(rec.network_mac, allocator)
	for na in rec.network_aliases do delete(na, allocator)
	delete(rec.network_aliases, allocator)
	destroy_container_labels(rec.labels, allocator)
	destroy_healthcheck_config(&rec.healthcheck, allocator)
	destroy_health_state(&rec.health, allocator)
	rec^ = {}
}

destroy_container_records :: proc(recs: []Container_Record, allocator := context.allocator) {
	for &r in recs {
		destroy_container_record(&r, allocator)
	}
	delete(recs, allocator)
}

// Returns <data_dir>/run/containers without creating any directories.
resolve_containers_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	run_dir := join_dir_file(data_dir, "run", allocator)
	defer delete(run_dir, allocator)
	return join_dir_file(run_dir, "containers", allocator)
}

// Returns <data_dir>/containers (persistent per-container CoW rootfs storage) without creating directories.
resolve_container_storage_root :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	return join_dir_file(data_dir, "containers", allocator)
}

container_storage_dir :: proc(storage_root: string, id: string, allocator := context.allocator) -> string {
	return join_dir_file(storage_root, id, allocator)
}

container_rootfs_path :: proc(storage_root: string, id: string, allocator := context.allocator) -> string {
	cdir := container_storage_dir(storage_root, id, allocator)
	defer delete(cdir, allocator)
	return join_dir_file(cdir, "rootfs.img", allocator)
}

container_console_log_path :: proc(storage_root: string, id: string, allocator := context.allocator) -> string {
	cdir := container_storage_dir(storage_root, id, allocator)
	defer delete(cdir, allocator)
	return join_dir_file(cdir, "console.log", allocator)
}

container_log_ts_path :: proc(log_path: string, allocator := context.allocator) -> string {
	if len(log_path) == 0 {
		return ""
	}
	return fmt.aprintf("%s.ts", log_path, allocator = allocator)
}

// Derives <data_dir>/containers/<id> from <data_dir>/run/containers when structured as standard layout.
container_storage_dir_from_containers_dir :: proc(containers_dir: string, id: string, allocator := context.allocator) -> string {
	trimmed := trim_trailing_slashes(containers_dir)
	if !strings.has_suffix(trimmed, "/run/containers") || len(id) == 0 {
		return ""
	}
	data_dir := trimmed[:len(trimmed) - len("/run/containers")]
	storage_root := join_dir_file(data_dir, "containers", allocator)
	defer delete(storage_root, allocator)
	return join_dir_file(storage_root, id, allocator)
}

// Validates container IDs strictly: 12..64 lowercase hexadecimal characters.
is_valid_container_id :: proc(id: string) -> bool {
	if len(id) < 12 || len(id) > 64 {
		return false
	}
	for i := 0; i < len(id); i += 1 {
		ch := id[i]
		if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')) {
			return false
		}
	}
	return true
}

// Ensures a directory exists and has restrictive 0700 permissions.
@(private)
ensure_private_dir :: proc(dir_path: string, allocator := context.allocator) -> bool {
	if len(dir_path) == 0 || strings.index_byte(dir_path, 0) >= 0 {
		return false
	}
	if !os.is_dir(dir_path) {
		if mk_err := os.make_directory_all(dir_path); mk_err != nil && !os.is_dir(dir_path) {
			return false
		}
	}
	cpath := strings.clone_to_cstring(dir_path, allocator)
	defer delete(cpath, allocator)
	_ = posix.chmod(cpath, {.IRUSR, .IWUSR, .IXUSR})
	return true
}

// Atomically writes a file with mode 0600 (never group/world readable).
@(private)
write_private_file_atomic :: proc(
	tmp_path: string,
	final_path: string,
	data: []u8,
	allocator := context.allocator,
) -> bool {
	ctmp := strings.clone_to_cstring(tmp_path, allocator)
	defer delete(ctmp, allocator)

	fd := posix.open(ctmp, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return false
	}
	_ = posix.chmod(ctmp, {.IRUSR, .IWUSR})

	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, raw_data(data[off:]), uint(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			_ = posix.close(fd)
			_ = os.remove(tmp_path)
			return false
		}
		if n == 0 {
			_ = posix.close(fd)
			_ = os.remove(tmp_path)
			return false
		}
		off += int(n)
	}
	if posix.close(fd) != .OK {
		_ = os.remove(tmp_path)
		return false
	}
	if rerr := os.rename(tmp_path, final_path); rerr != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}

@(private)
canonicalize_state_dir :: proc(path: string, allocator := context.allocator) -> (resolved: string, ok: bool) {
	if len(path) == 0 || strings.index_byte(path, 0) >= 0 {
		return "", false
	}
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	buf: [4096]u8
	res := posix.realpath(cpath, &buf[0])
	if res == nil {
		return "", false
	}
	return strings.clone(string(res), allocator), true
}

@(private)
is_canonical_path_within_root :: proc(real_path: string, real_root: string) -> bool {
	if len(real_root) == 0 || len(real_path) < len(real_root) {
		return false
	}
	if real_path == real_root {
		return true
	}
	if strings.has_prefix(real_path, real_root) {
		if real_root == "/" {
			return true
		}
		return real_path[len(real_root)] == '/'
	}
	return false
}

// Validates that `path`'s parent directory resolves inside one of `real_roots`,
// that its basename is safe (not empty/./..), and that `path` itself (if present) is not a symlink.
is_path_parent_within_canonical_roots :: proc(
	path: string,
	real_roots: []string,
	allocator := context.allocator,
) -> bool {
	if len(path) == 0 || strings.index_byte(path, 0) >= 0 {
		return false
	}
	trimmed := trim_trailing_slashes(path)
	slash := strings.last_index_byte(trimmed, '/')
	if slash <= 0 || slash + 1 >= len(trimmed) {
		return false
	}
	parent := trimmed[:slash]
	base := trimmed[slash + 1:]
	if len(base) == 0 || base == "." || base == ".." {
		return false
	}
	real_parent, pok := canonicalize_state_dir(parent, allocator)
	if !pok {
		return false
	}
	defer delete(real_parent, allocator)

	allowed := false
	for r in real_roots {
		if len(r) > 0 && is_canonical_path_within_root(real_parent, r) {
			allowed = true
			break
		}
	}
	if !allowed {
		return false
	}
	// Never follow symlinks on the target path itself.
	cpath := strings.clone_to_cstring(trimmed, allocator)
	defer delete(cpath, allocator)
	st: posix.stat_t
	if posix.lstat(cpath, &st) == .OK && posix.S_ISLNK(st.st_mode) {
		return false
	}
	return true
}

@(private)
safe_remove_file_under_roots :: proc(path: string, real_roots: []string, allocator := context.allocator) {
	if !is_path_parent_within_canonical_roots(path, real_roots, allocator) {
		return
	}
	trimmed := trim_trailing_slashes(path)
	cpath := strings.clone_to_cstring(trimmed, allocator)
	defer delete(cpath, allocator)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {
		return
	}
	if posix.S_ISLNK(st.st_mode) || posix.S_ISDIR(st.st_mode) {
		return
	}
	_ = posix.unlink(cpath)
}

@(private)
safe_remove_dir_tree_under_root :: proc(
	dir_path: string,
	real_root: string,
	depth: int = 0,
	allocator := context.allocator,
) {
	if depth > 32 || len(dir_path) == 0 || len(real_root) == 0 || strings.index_byte(dir_path, 0) >= 0 {
		return
	}
	trimmed := trim_trailing_slashes(dir_path)
	cdir := strings.clone_to_cstring(trimmed, allocator)
	defer delete(cdir, allocator)
	st: posix.stat_t
	if posix.lstat(cdir, &st) != .OK {
		return
	}
	if posix.S_ISLNK(st.st_mode) || !posix.S_ISDIR(st.st_mode) {
		return
	}
	real_dir, rok := canonicalize_state_dir(trimmed, allocator)
	if !rok {
		return
	}
	defer delete(real_dir, allocator)
	// Must be strictly beneath real_root (never delete real_root itself).
	if len(real_dir) <= len(real_root) || !is_canonical_path_within_root(real_dir, real_root) {
		return
	}

	entries, derr := os.read_all_directory_by_path(trimmed, allocator)
	if derr == nil {
		defer os.file_info_slice_delete(entries, allocator)
		for fi in entries {
			if fi.name == "." || fi.name == ".." {
				continue
			}
			child := join_dir_file(trimmed, fi.name, allocator)
			defer delete(child, allocator)
			cchild := strings.clone_to_cstring(child, allocator)
			defer delete(cchild, allocator)
			cst: posix.stat_t
			if posix.lstat(cchild, &cst) != .OK {
				continue
			}
			if posix.S_ISLNK(cst.st_mode) {
				// Remove the symlink entry itself without ever following it.
				_ = posix.unlink(cchild)
			} else if posix.S_ISDIR(cst.st_mode) {
				safe_remove_dir_tree_under_root(child, real_root, depth + 1, allocator)
			} else {
				_ = posix.unlink(cchild)
			}
		}
	}
	_ = posix.rmdir(cdir)
}

// Removes container log, exec socket, and owned persistent CoW rootfs storage directory.
// Strictly validates container ID and canonicalizes parents beneath $DOKAR_HOME/{run,containers}
// without following symlinks.
cleanup_container_storage :: proc(containers_dir: string, rec: Container_Record, allocator := context.allocator) {
	if len(containers_dir) == 0 || !is_valid_container_id(rec.id) {
		return
	}

	trimmed_cdir := trim_trailing_slashes(containers_dir)
	run_root := ""
	storage_root := ""
	if strings.has_suffix(trimmed_cdir, "/run/containers") {
		data_dir := trimmed_cdir[:len(trimmed_cdir) - len("/run/containers")]
		run_root = join_dir_file(data_dir, "run", allocator)
		storage_root = join_dir_file(data_dir, "containers", allocator)
	} else {
		slash := strings.last_index_byte(trimmed_cdir, '/')
		run_root = strings.clone(trimmed_cdir[:slash] if slash > 0 else trimmed_cdir, allocator)
	}
	defer delete(run_root, allocator)
	defer delete(storage_root, allocator)

	real_run, _ := canonicalize_state_dir(run_root, allocator)
	defer delete(real_run, allocator)
	real_storage, _ := canonicalize_state_dir(storage_root, allocator)
	defer delete(real_storage, allocator)

	allowed_roots := [2]string{real_run, real_storage}

	if len(rec.log_path) > 0 {
		safe_remove_file_under_roots(rec.log_path, allowed_roots[:], allocator)
		ts_path := container_log_ts_path(rec.log_path, allocator)
		safe_remove_file_under_roots(ts_path, allowed_roots[:], allocator)
		delete(ts_path, allocator)
	}
	if len(rec.exec_sock_path) > 0 {
		safe_remove_file_under_roots(rec.exec_sock_path, allowed_roots[:], allocator)
	} else {
		sp := exec_sock_path_from_containers_dir(containers_dir, rec.id, allocator)
		safe_remove_file_under_roots(sp, allowed_roots[:], allocator)
		delete(sp, allocator)
	}
	{
		stp := stats_path_from_containers_dir(containers_dir, rec.id, allocator)
		safe_remove_file_under_roots(stp, allowed_roots[:], allocator)
		delete(stp, allocator)
	}
	if rec.rootfs_owned && len(rec.rootfs_path) > 0 {
		safe_remove_file_under_roots(rec.rootfs_path, allowed_roots[:], allocator)
		if strings.has_suffix(rec.rootfs_path, "/rootfs.img") {
			parent := rec.rootfs_path[:len(rec.rootfs_path) - len("/rootfs.img")]
			if strings.has_suffix(parent, rec.id) {
				target_root := real_storage if len(real_storage) > 0 else real_run
				safe_remove_dir_tree_under_root(parent, target_root, 0, allocator)
			}
		}
	}
	sdir := container_storage_dir_from_containers_dir(containers_dir, rec.id, allocator)
	if len(sdir) > 0 {
		if len(real_storage) > 0 {
			safe_remove_dir_tree_under_root(sdir, real_storage, 0, allocator)
		}
		delete(sdir, allocator)
	}
}

// Cross-process advisory flock(LOCK_EX) on <containers_dir>/.lock.
@(private)
acquire_container_state_flock :: proc(
	containers_dir: string,
	allocator := context.allocator,
) -> (fd: posix.FD, ok: bool) {
	if len(containers_dir) == 0 {
		return -1, false
	}
	trimmed := trim_trailing_slashes(containers_dir)
	if strings.has_suffix(trimmed, "/run/containers") {
		run_dir := trimmed[:len(trimmed) - len("/containers")]
		_ = ensure_private_dir(run_dir, allocator)
	}
	if !ensure_private_dir(containers_dir, allocator) {
		return -1, false
	}
	lock_path := join_dir_file(containers_dir, ".lock", allocator)
	defer delete(lock_path, allocator)
	clock := strings.clone_to_cstring(lock_path, allocator)
	defer delete(clock, allocator)

	fd = posix.open(clock, {.RDWR, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return -1, false
	}
	_ = posix.chmod(clock, {.IRUSR, .IWUSR})
	when ODIN_OS == .Darwin {
		for {
			if flock(c.int(fd), FLOCK_EX) == 0 {
				return fd, true
			}
			if posix.errno() == .EINTR {
				continue
			}
			_ = posix.close(fd)
			return -1, false
		}
	} else {
		return fd, true
	}
}

@(private)
release_container_state_flock :: proc(fd: posix.FD) {
	if fd < 0 {
		return
	}
	when ODIN_OS == .Darwin {
		_ = flock(c.int(fd), FLOCK_UN)
	}
	_ = posix.close(fd)
}

// Returns <data_dir>/run/logs without creating any directories.
resolve_logs_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	run_dir := join_dir_file(data_dir, "run", allocator)
	defer delete(run_dir, allocator)
	return join_dir_file(run_dir, "logs", allocator)
}

container_log_path :: proc(logs_dir: string, id: string, allocator := context.allocator) -> string {
	fname := fmt.aprintf("%s.log", id, allocator = allocator)
	defer delete(fname, allocator)
	return join_dir_file(logs_dir, fname, allocator)
}

// Returns <data_dir>/run/exec without creating any directories.
resolve_exec_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	run_dir := join_dir_file(data_dir, "run", allocator)
	defer delete(run_dir, allocator)
	return join_dir_file(run_dir, "exec", allocator)
}

container_exec_sock_path :: proc(exec_dir: string, id: string, allocator := context.allocator) -> string {
	fname := fmt.aprintf("%s.sock", id, allocator = allocator)
	defer delete(fname, allocator)
	return join_dir_file(exec_dir, fname, allocator)
}

// Derives sibling <run_dir>/exec/<id>.sock from <run_dir>/containers.
exec_sock_path_from_containers_dir :: proc(containers_dir: string, id: string, allocator := context.allocator) -> string {
	trimmed := trim_trailing_slashes(containers_dir)
	slash := strings.last_index_byte(trimmed, '/')
	run_dir := trimmed[:slash] if slash > 0 else trimmed
	exec_dir := join_dir_file(run_dir, "exec", allocator)
	defer delete(exec_dir, allocator)
	return container_exec_sock_path(exec_dir, id, allocator)
}

// Returns <data_dir>/run/stats without creating any directories.
resolve_stats_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	run_dir := join_dir_file(data_dir, "run", allocator)
	defer delete(run_dir, allocator)
	return join_dir_file(run_dir, "stats", allocator)
}

container_stats_path :: proc(stats_dir: string, id: string, allocator := context.allocator) -> string {
	fname := fmt.aprintf("%s.stats", id, allocator = allocator)
	defer delete(fname, allocator)
	return join_dir_file(stats_dir, fname, allocator)
}

// Derives sibling <run_dir>/stats/<id>.stats from <run_dir>/containers.
stats_path_from_containers_dir :: proc(containers_dir: string, id: string, allocator := context.allocator) -> string {
	trimmed := trim_trailing_slashes(containers_dir)
	slash := strings.last_index_byte(trimmed, '/')
	run_dir := trimmed[:slash] if slash > 0 else trimmed
	stats_dir := join_dir_file(run_dir, "stats", allocator)
	defer delete(stats_dir, allocator)
	return container_stats_path(stats_dir, id, allocator)
}

// Validates Docker container names: [a-zA-Z0-9][a-zA-Z0-9_.-]*
is_valid_container_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 {
		return false
	}
	is_alnum :: proc(b: u8) -> bool {
		return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
	}
	if !is_alnum(name[0]) {
		return false
	}
	for i := 1; i < len(name); i += 1 {
		b := name[i]
		if !(is_alnum(b) || b == '_' || b == '.' || b == '-') {
			return false
		}
	}
	return true
}

generate_container_id :: proc(allocator := context.allocator) -> string {
	hi: u64
	lo: u64
	when ODIN_OS == .Darwin {
		hi = u64(arc4random())
		lo = u64(arc4random())
	} else {
		hi = u64(time.tick_now()._nsec)
		lo = u64(posix.getpid()) * 2654435761
	}
	mixed := ((hi << 32) | lo) & 0x0000_FFFF_FFFF_FFFF
	return fmt.aprintf("%012x", mixed, allocator = allocator)
}

generate_container_name :: proc(id: string, allocator := context.allocator) -> string {
	n := min(6, len(id))
	return fmt.aprintf("dokar-%s", id[:n], allocator = allocator)
}

// Checks whether a host process PID is alive (treating macOS zombies / exiting processes as dead).
is_pid_alive :: proc(pid: i32) -> bool {
	if pid <= 0 {
		return false
	}
	rc := posix.kill(posix.pid_t(pid), .NONE)
	if rc != .OK {
		err := posix.errno()
		return err == .EPERM
	}
	when ODIN_OS == .Darwin {
		info: Proc_BSD_Short_Info
		n := proc_pidinfo(c.int(pid), PROC_PIDT_SHORTBSDINFO, 0, &info, c.int(size_of(info)))
		if n <= 0 {
			// On macOS, kill(pid, 0) succeeds for un-reaped zombies while proc_pidinfo returns 0.
			return posix.errno() == .EPERM
		}
		if info.pbsi_status == DARWIN_SZOMB || (info.pbsi_flags & DARWIN_PROC_FLAG_INEXIT) != 0 {
			return false
		}
	}
	return true
}

// Returns the process start timestamp in microseconds since Unix epoch (macOS PROC_PIDTBSDINFO).
get_pid_start_usec :: proc(pid: i32) -> (usec: u64, ok: bool) {
	if pid <= 0 {
		return 0, false
	}
	when ODIN_OS == .Darwin {
		info: Proc_BSD_Info
		n := proc_pidinfo(c.int(pid), PROC_PIDTBSDINFO, 0, &info, c.int(size_of(info)))
		if n != c.int(size_of(info)) {
			return 0, false
		}
		if info.pbi_status == DARWIN_SZOMB || (info.pbi_flags & DARWIN_PROC_FLAG_INEXIT) != 0 {
			return 0, false
		}
		return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec, true
	} else {
		return 0, false
	}
}

// Returns the resolved executable path of a live process via macOS proc_pidpath.
get_pid_executable_path :: proc(pid: i32, allocator := context.allocator) -> (path: string, ok: bool) {
	if pid <= 0 {
		return "", false
	}
	when ODIN_OS == .Darwin {
		buf: [PROC_PIDPATHINFO_MAXSIZE]u8
		n := proc_pidpath(c.int(pid), &buf[0], u32(len(buf)))
		if n <= 0 {
			return "", false
		}
		return strings.clone(string(buf[:n]), allocator), true
	} else {
		return "", false
	}
}

is_dokar_executable_path :: proc(path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	trimmed := trim_trailing_slashes(path)
	slash := strings.last_index_byte(trimmed, '/')
	base := trimmed[slash + 1:] if slash >= 0 else trimmed
	return base == "dokar"
}

// Verifies before sending SIGTERM/SIGKILL that the live PID still matches both
// the recorded process start timestamp (guarding against PID reuse) and a `dokar` executable.
verify_container_pid_for_signal :: proc(rec: Container_Record) -> bool {
	if rec.pid <= 0 {
		return false
	}
	exe_path, has_exe := get_pid_executable_path(rec.pid, context.temp_allocator)
	defer delete(exe_path, context.temp_allocator)
	if !has_exe || !is_dokar_executable_path(exe_path) {
		return false
	}
	cur_start, has_start := get_pid_start_usec(rec.pid)
	if !has_start {
		return false
	}
	if rec.pid_start_usec > 0 && cur_start != rec.pid_start_usec {
		return false
	}
	return true
}

format_port_forwards_for_state :: proc(pfs: []vmm.Port_Forward, allocator := context.allocator) -> []string {
	if len(pfs) == 0 {
		return nil
	}
	out := make([]string, len(pfs), allocator)
	for pf, i in pfs {
		ip := vmm.port_forward_bind_ip(pf)
		proto := "udp" if pf.proto == .UDP else "tcp"
		out[i] = fmt.aprintf(
			"%d.%d.%d.%d:%d->%d/%s",
			ip[0], ip[1], ip[2], ip[3],
			pf.host_port, pf.guest_port, proto,
			allocator = allocator,
		)
	}
	return out
}

format_port_forward_spec :: proc(pf: vmm.Port_Forward, allocator := context.allocator) -> string {
	ip := vmm.port_forward_bind_ip(pf)
	proto := "udp" if pf.proto == .UDP else "tcp"
	return fmt.aprintf(
		"%d.%d.%d.%d:%d:%d/%s",
		ip[0], ip[1], ip[2], ip[3],
		pf.host_port, pf.guest_port, proto,
		allocator = allocator,
	)
}

format_port_specs_for_state :: proc(pfs: []vmm.Port_Forward, allocator := context.allocator) -> []string {
	if len(pfs) == 0 {
		return nil
	}
	out := make([]string, len(pfs), allocator)
	for pf, i in pfs {
		out[i] = format_port_forward_spec(pf, allocator)
	}
	return out
}

format_command_for_state :: proc(
	has_entrypoint: bool,
	entrypoint: string,
	command: []string,
	allocator := context.allocator,
) -> string {
	sb := strings.builder_make(allocator)
	first := true
	if has_entrypoint && len(entrypoint) > 0 {
		strings.write_string(&sb, entrypoint)
		first = false
	}
	for arg in command {
		if !first {
			strings.write_byte(&sb, ' ')
		}
		strings.write_string(&sb, arg)
		first = false
	}
	if first {
		strings.write_string(&sb, "/bin/sh")
	}
	return strings.to_string(sb)
}

@(private)
write_json_escaped_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\b':
			strings.write_string(b, `\b`)
		case '\f':
			strings.write_string(b, `\f`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case:
			if ch < 0x20 {
				fmt.sbprintf(b, "\\u%04x", ch)
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
marshal_container_record_json :: proc(rec: Container_Record, allocator := context.allocator) -> string {
	eff_vcpus := rec.vcpus if rec.vcpus > 0 else 1
	eff_status := rec.status if len(rec.status) > 0 else "running"
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "{\n")
	strings.write_string(&sb, `  "id": `)
	write_json_escaped_string(&sb, rec.id)
	strings.write_string(&sb, ",\n  \"name\": ")
	write_json_escaped_string(&sb, rec.name)
	fmt.sbprintf(&sb, ",\n  \"pid\": %d", rec.pid)
	if rec.pid_start_usec > 0 {
		fmt.sbprintf(&sb, ",\n  \"pid_start_usec\": %d", rec.pid_start_usec)
	}
	strings.write_string(&sb, ",\n  \"image\": ")
	write_json_escaped_string(&sb, rec.image)
	strings.write_string(&sb, ",\n  \"command\": ")
	write_json_escaped_string(&sb, rec.command)
	fmt.sbprintf(
		&sb,
		",\n  \"created_unix\": %d,\n  \"finished_unix\": %d,\n  \"mem_mib\": %d,\n  \"vcpus\": %d,\n  \"ports\": [",
		rec.created_unix, rec.finished_unix, rec.mem_mib, eff_vcpus,
	)
	for p, i in rec.ports {
		if i > 0 {
			strings.write_string(&sb, ", ")
		}
		write_json_escaped_string(&sb, p)
	}
	strings.write_string(&sb, "],\n  \"mounts\": [")
	for m, i in rec.mounts {
		if i > 0 {
			strings.write_string(&sb, ", ")
		}
		strings.write_string(&sb, `{"type": `)
		mtype_s: string
		switch m.kind {
		case .Bind:
			mtype_s = "bind"
		case .Volume:
			mtype_s = "volume"
		case .Docker_Sock:
			mtype_s = "docker_sock"
		}
		write_json_escaped_string(&sb, mtype_s)
		if m.kind == .Volume && len(m.volume_name) > 0 {
			strings.write_string(&sb, `, "name": `)
			write_json_escaped_string(&sb, m.volume_name)
		}
		strings.write_string(&sb, `, "source": `)
		write_json_escaped_string(&sb, m.host_path)
		strings.write_string(&sb, `, "destination": `)
		write_json_escaped_string(&sb, m.guest_path)
		fmt.sbprintf(&sb, `, "read_only": %s`, "true" if m.read_only else "false")
		if m.is_file {
			strings.write_string(&sb, `, "is_file": true`)
		}
		if m.is_anonymous {
			strings.write_string(&sb, `, "is_anonymous": true`)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "],\n  \"network_mode\": ")
	write_json_escaped_string(&sb, rec.network_mode)
	fmt.sbprintf(
		&sb,
		",\n  \"read_only\": %s,\n  \"ephemeral\": %s,\n  \"detached\": %s,\n  \"auto_rm\": %s,\n  \"status\": ",
		"true" if rec.read_only else "false",
		"true" if rec.ephemeral else "false",
		"true" if rec.detached else "false",
		"true" if rec.auto_rm else "false",
	)
	write_json_escaped_string(&sb, eff_status)
	fmt.sbprintf(&sb, ",\n  \"exit_code\": %d,\n  \"log_path\": ", rec.exit_code)
	write_json_escaped_string(&sb, rec.log_path)
	strings.write_string(&sb, ",\n  \"exec_sock_path\": ")
	write_json_escaped_string(&sb, rec.exec_sock_path)
	if len(rec.rootfs_path) > 0 {
		strings.write_string(&sb, ",\n  \"rootfs_path\": ")
		write_json_escaped_string(&sb, rec.rootfs_path)
	}
	if rec.rootfs_owned {
		strings.write_string(&sb, ",\n  \"rootfs_owned\": true")
	}
	if len(rec.base_rootfs_path) > 0 {
		strings.write_string(&sb, ",\n  \"base_rootfs_path\": ")
		write_json_escaped_string(&sb, rec.base_rootfs_path)
	}
	if len(rec.kernel_path) > 0 {
		strings.write_string(&sb, ",\n  \"kernel_path\": ")
		write_json_escaped_string(&sb, rec.kernel_path)
	}
	if len(rec.initrd_path) > 0 {
		strings.write_string(&sb, ",\n  \"initrd_path\": ")
		write_json_escaped_string(&sb, rec.initrd_path)
	}
	if rec.use_overlay {
		strings.write_string(&sb, ",\n  \"use_overlay\": true")
	}
	if rec.persist {
		strings.write_string(&sb, ",\n  \"persist\": true")
	}
	if len(rec.platform) > 0 {
		eff_plat, _, eff_arch := container_effective_platform(rec)
		strings.write_string(&sb, ",\n  \"platform\": ")
		write_json_escaped_string(&sb, eff_plat)
		strings.write_string(&sb, ",\n  \"architecture\": ")
		write_json_escaped_string(&sb, eff_arch)
	}
	if len(rec.argv) > 0 {
		strings.write_string(&sb, ",\n  \"argv\": [")
		for a, i in rec.argv {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, a)
		}
		strings.write_byte(&sb, ']')
	}
	if rec.has_entrypoint {
		strings.write_string(&sb, ",\n  \"has_entrypoint\": true,\n  \"entrypoint\": ")
		write_json_escaped_string(&sb, rec.entrypoint)
	}
	if len(rec.env) > 0 {
		strings.write_string(&sb, ",\n  \"env\": [")
		for e, i in rec.env {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, e)
		}
		strings.write_byte(&sb, ']')
	}
	if len(rec.workdir) > 0 {
		strings.write_string(&sb, ",\n  \"workdir\": ")
		write_json_escaped_string(&sb, rec.workdir)
	}
	if len(rec.hostname) > 0 {
		strings.write_string(&sb, ",\n  \"hostname\": ")
		write_json_escaped_string(&sb, rec.hostname)
	}
	if len(rec.user) > 0 {
		strings.write_string(&sb, ",\n  \"user\": ")
		write_json_escaped_string(&sb, rec.user)
	}
	if rec.use_init {
		strings.write_string(&sb, ",\n  \"use_init\": true")
	}
	if rec.tty {
		strings.write_string(&sb, ",\n  \"tty\": true")
	}
	if rec.interactive {
		strings.write_string(&sb, ",\n  \"interactive\": true")
	}
	if len(rec.port_specs) > 0 {
		strings.write_string(&sb, ",\n  \"port_specs\": [")
		for ps, i in rec.port_specs {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, ps)
		}
		strings.write_byte(&sb, ']')
	}
	if rec.restart_policy.kind != .No {
		strings.write_string(&sb, ",\n  \"restart_policy\": ")
		write_json_escaped_string(&sb, restart_policy_name(rec.restart_policy.kind))
		if rec.restart_policy.max_retry_count > 0 {
			fmt.sbprintf(&sb, ",\n  \"restart_max_retries\": %d", rec.restart_policy.max_retry_count)
		}
	}
	if rec.restart_count > 0 {
		fmt.sbprintf(&sb, ",\n  \"restart_count\": %d", rec.restart_count)
	}
	if rec.manually_stopped {
		strings.write_string(&sb, ",\n  \"manually_stopped\": true")
	}
	if len(rec.extra_hosts) > 0 {
		strings.write_string(&sb, ",\n  \"extra_hosts\": [")
		for eh, i in rec.extra_hosts {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, eh)
		}
		strings.write_byte(&sb, ']')
	}
	if len(rec.dns_servers) > 0 {
		strings.write_string(&sb, ",\n  \"dns_servers\": [")
		for ds, i in rec.dns_servers {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, ds)
		}
		strings.write_byte(&sb, ']')
	}
	if len(rec.tmpfs_specs) > 0 {
		strings.write_string(&sb, ",\n  \"tmpfs_specs\": [")
		for ts, i in rec.tmpfs_specs {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, ts)
		}
		strings.write_byte(&sb, ']')
	}
	if len(rec.cap_add) > 0 {
		strings.write_string(&sb, ",\n  \"cap_add\": [")
		for c, i in rec.cap_add {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, c)
		}
		strings.write_byte(&sb, ']')
	}
	if len(rec.cap_drop) > 0 {
		strings.write_string(&sb, ",\n  \"cap_drop\": [")
		for c, i in rec.cap_drop {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, c)
		}
		strings.write_byte(&sb, ']')
	}
	if len(rec.network_id) > 0 {
		strings.write_string(&sb, ",\n  \"network_id\": ")
		write_json_escaped_string(&sb, rec.network_id)
	}
	if len(rec.network_ip) > 0 {
		strings.write_string(&sb, ",\n  \"network_ip\": ")
		write_json_escaped_string(&sb, rec.network_ip)
	}
	if len(rec.network_gateway) > 0 {
		strings.write_string(&sb, ",\n  \"network_gateway\": ")
		write_json_escaped_string(&sb, rec.network_gateway)
	}
	if len(rec.network_mac) > 0 {
		strings.write_string(&sb, ",\n  \"network_mac\": ")
		write_json_escaped_string(&sb, rec.network_mac)
	}
	if len(rec.network_aliases) > 0 {
		strings.write_string(&sb, ",\n  \"network_aliases\": [")
		for na, i in rec.network_aliases {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, na)
		}
		strings.write_byte(&sb, ']')
	}
	if len(rec.labels) > 0 {
		strings.write_string(&sb, ",\n  \"labels\": {")
		for l, i in rec.labels {
			if i > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, l.key)
			strings.write_string(&sb, ": ")
			write_json_escaped_string(&sb, l.value)
		}
		strings.write_byte(&sb, '}')
	}
	if healthcheck_has_config(rec.healthcheck) {
		strings.write_string(&sb, ",\n  \"healthcheck\": {")
		hc_comma := false
		if len(rec.healthcheck.test) > 0 {
			strings.write_string(&sb, `"test": [`)
			for t, ti in rec.healthcheck.test {
				if ti > 0 do strings.write_string(&sb, ", ")
				write_json_escaped_string(&sb, t)
			}
			strings.write_byte(&sb, ']')
			hc_comma = true
		}
		if rec.healthcheck.interval_ns > 0 {
			if hc_comma do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, `"interval_ns": %d`, rec.healthcheck.interval_ns)
			hc_comma = true
		}
		if rec.healthcheck.timeout_ns > 0 {
			if hc_comma do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, `"timeout_ns": %d`, rec.healthcheck.timeout_ns)
			hc_comma = true
		}
		if rec.healthcheck.start_period_ns > 0 {
			if hc_comma do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, `"start_period_ns": %d`, rec.healthcheck.start_period_ns)
			hc_comma = true
		}
		if rec.healthcheck.start_interval_ns > 0 {
			if hc_comma do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, `"start_interval_ns": %d`, rec.healthcheck.start_interval_ns)
			hc_comma = true
		}
		if rec.healthcheck.retries > 0 {
			if hc_comma do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, `"retries": %d`, rec.healthcheck.retries)
			hc_comma = true
		}
		if rec.healthcheck.disabled {
			if hc_comma do strings.write_string(&sb, ", ")
			strings.write_string(&sb, `"disabled": true`)
		}
		strings.write_byte(&sb, '}')
	}
	if len(rec.health.status) > 0 {
		strings.write_string(&sb, ",\n  \"health\": {\n    \"status\": ")
		write_json_escaped_string(&sb, rec.health.status)
		fmt.sbprintf(&sb, ",\n    \"failing_streak\": %d,\n    \"log\": [", rec.health.failing_streak)
		for entry, li in rec.health.log {
			if li > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, `{"start": `)
			write_json_escaped_string(&sb, entry.start)
			strings.write_string(&sb, `, "end": `)
			write_json_escaped_string(&sb, entry.end)
			fmt.sbprintf(&sb, `, "exit_code": %d, "output": `, entry.exit_code)
			write_json_escaped_string(&sb, entry.output)
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]\n  }")
	}
	strings.write_string(&sb, "\n}\n")
	return strings.to_string(sb)
}

@(private)
json_obj_string :: proc(obj: json.Object, key: string, allocator := context.allocator) -> string {
	val, ok := obj[key]
	if !ok {
		return ""
	}
	s, is_s := val.(json.String)
	if !is_s {
		return ""
	}
	return strings.clone(s, allocator)
}

@(private)
json_obj_i64 :: proc(obj: json.Object, key: string) -> i64 {
	val, ok := obj[key]
	if !ok {
		return 0
	}
	#partial switch v in val {
	case json.Integer:
		return i64(v)
	case json.Float:
		return i64(v)
	}
	return 0
}

@(private)
json_obj_bool :: proc(obj: json.Object, key: string) -> bool {
	val, ok := obj[key]
	if !ok {
		return false
	}
	b, is_b := val.(json.Boolean)
	return b if is_b else false
}

save_container_record :: proc(
	containers_dir: string,
	rec: Container_Record,
	allocator := context.allocator,
) -> (path: string, ok: bool) {
	if len(containers_dir) == 0 || !is_valid_container_id(rec.id) {
		return "", false
	}
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)
	return save_container_record_unlocked(containers_dir, rec, allocator)
}

@(private)
save_container_record_unlocked :: proc(
	containers_dir: string,
	rec: Container_Record,
	allocator := context.allocator,
) -> (path: string, ok: bool) {
	if len(containers_dir) == 0 || !is_valid_container_id(rec.id) {
		return "", false
	}
	trimmed := trim_trailing_slashes(containers_dir)
	if strings.has_suffix(trimmed, "/run/containers") {
		run_dir := trimmed[:len(trimmed) - len("/containers")]
		_ = ensure_private_dir(run_dir, allocator)
	}
	if !ensure_private_dir(containers_dir, allocator) {
		return "", false
	}
	json_str := marshal_container_record_json(rec, allocator)
	defer delete(json_str, allocator)

	final_name := fmt.aprintf("%s.json", rec.id, allocator = allocator)
	defer delete(final_name, allocator)
	final_path := join_dir_file(containers_dir, final_name, allocator)

	tmp_seq := sync.atomic_add(&g_save_tmp_seq, 1)
	tmp_name := fmt.aprintf(".tmp-%s-%d-%d.json", rec.id, posix.getpid(), tmp_seq, allocator = allocator)
	defer delete(tmp_name, allocator)
	tmp_path := join_dir_file(containers_dir, tmp_name, allocator)
	defer delete(tmp_path, allocator)

	if !write_private_file_atomic(tmp_path, final_path, transmute([]u8)json_str, allocator) {
		delete(final_path, allocator)
		return "", false
	}
	return final_path, true
}

load_container_record :: proc(path: string, allocator := context.allocator) -> (rec: Container_Record, ok: bool) {
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return {}, false
	}
	defer delete(data, allocator)

	val, jerr := json.parse(data, allocator = allocator)
	if jerr != .None {
		return {}, false
	}
	defer json.destroy_value(val, allocator)

	obj, is_obj := val.(json.Object)
	if !is_obj {
		return {}, false
	}

	rec.id = json_obj_string(obj, "id", allocator)
	rec.name = json_obj_string(obj, "name", allocator)
	rec.pid = i32(json_obj_i64(obj, "pid"))
	rec.pid_start_usec = u64(max(json_obj_i64(obj, "pid_start_usec"), 0))
	rec.image = json_obj_string(obj, "image", allocator)
	rec.command = json_obj_string(obj, "command", allocator)
	rec.created_unix = json_obj_i64(obj, "created_unix")
	rec.finished_unix = json_obj_i64(obj, "finished_unix")
	rec.mem_mib = u64(max(json_obj_i64(obj, "mem_mib"), 0))
	vcpus_raw := json_obj_i64(obj, "vcpus")
	rec.vcpus = u32(vcpus_raw) if vcpus_raw > 0 else 1
	rec.network_mode = json_obj_string(obj, "network_mode", allocator)
	rec.read_only = json_obj_bool(obj, "read_only")
	rec.ephemeral = json_obj_bool(obj, "ephemeral")
	rec.detached = json_obj_bool(obj, "detached")
	rec.auto_rm = json_obj_bool(obj, "auto_rm")
	rec.exit_code = int(json_obj_i64(obj, "exit_code"))
	rec.log_path = json_obj_string(obj, "log_path", allocator)
	rec.exec_sock_path = json_obj_string(obj, "exec_sock_path", allocator)
	rec.rootfs_path = json_obj_string(obj, "rootfs_path", allocator)
	rec.rootfs_owned = json_obj_bool(obj, "rootfs_owned")
	rec.base_rootfs_path = json_obj_string(obj, "base_rootfs_path", allocator)
	rec.kernel_path = json_obj_string(obj, "kernel_path", allocator)
	rec.initrd_path = json_obj_string(obj, "initrd_path", allocator)
	rec.use_overlay = json_obj_bool(obj, "use_overlay")
	rec.persist = json_obj_bool(obj, "persist")
	rec.has_entrypoint = json_obj_bool(obj, "has_entrypoint")
	rec.entrypoint = json_obj_string(obj, "entrypoint", allocator)
	rec.workdir = json_obj_string(obj, "workdir", allocator)
	rec.hostname = json_obj_string(obj, "hostname", allocator)
	rec.user = json_obj_string(obj, "user", allocator)
	rec.use_init = json_obj_bool(obj, "use_init")
	rec.tty = json_obj_bool(obj, "tty")
	rec.interactive = json_obj_bool(obj, "interactive")
	plat_raw := json_obj_string(obj, "platform", allocator)
	if len(plat_raw) == 0 {
		delete(plat_raw, allocator)
		plat_raw = json_obj_string(obj, "architecture", allocator)
	}
	if len(plat_raw) > 0 {
		if norm_os, norm_arch, pok := oci.normalize_platform(plat_raw); pok {
			rec.platform = strings.clone(oci.canonical_platform(norm_os, norm_arch), allocator)
			delete(plat_raw, allocator)
		} else {
			rec.platform = plat_raw
		}
	} else {
		delete(plat_raw, allocator)
	}
	rec.network_id = json_obj_string(obj, "network_id", allocator)
	rec.network_ip = json_obj_string(obj, "network_ip", allocator)
	rec.network_gateway = json_obj_string(obj, "network_gateway", allocator)
	rec.network_mac = json_obj_string(obj, "network_mac", allocator)
	rec.restart_count = int(max(json_obj_i64(obj, "restart_count"), 0))
	rec.manually_stopped = json_obj_bool(obj, "manually_stopped")
	rp_name := json_obj_string(obj, "restart_policy", allocator)
	if len(rp_name) > 0 {
		if rp, _, rpok := parse_restart_policy(rp_name); rpok {
			rec.restart_policy = rp
			if rp.kind == .On_Failure {
				mr := int(max(json_obj_i64(obj, "restart_max_retries"), 0))
				if mr > 0 do rec.restart_policy.max_retry_count = mr
			}
		}
	}
	delete(rp_name, allocator)

	st := json_obj_string(obj, "status", allocator)
	if len(st) == 0 {
		delete(st, allocator)
		st = strings.clone("running", allocator)
	}
	rec.status = st

	if ports_val, has_ports := obj["ports"]; has_ports {
		if parr, is_arr := ports_val.(json.Array); is_arr && len(parr) > 0 {
			plist := make([dynamic]string, 0, len(parr), allocator)
			for elem in parr {
				if ps, is_s := elem.(json.String); is_s {
					append(&plist, strings.clone(ps, allocator))
				}
			}
			rec.ports = plist[:]
		}
	}

	if argv_val, has_argv := obj["argv"]; has_argv {
		if aarr, is_arr := argv_val.(json.Array); is_arr && len(aarr) > 0 {
			alist := make([dynamic]string, 0, len(aarr), allocator)
			for elem in aarr {
				if s, is_s := elem.(json.String); is_s {
					append(&alist, strings.clone(s, allocator))
				}
			}
			rec.argv = alist[:]
		}
	}

	if env_val, has_env := obj["env"]; has_env {
		if earr, is_arr := env_val.(json.Array); is_arr && len(earr) > 0 {
			elist := make([dynamic]string, 0, len(earr), allocator)
			for elem in earr {
				if s, is_s := elem.(json.String); is_s {
					append(&elist, strings.clone(s, allocator))
				}
			}
			rec.env = elist[:]
		}
	}

	if ps_val, has_ps := obj["port_specs"]; has_ps {
		if parr, is_arr := ps_val.(json.Array); is_arr && len(parr) > 0 {
			plist := make([dynamic]string, 0, len(parr), allocator)
			for elem in parr {
				if s, is_s := elem.(json.String); is_s {
					append(&plist, strings.clone(s, allocator))
				}
			}
			rec.port_specs = plist[:]
		}
	}

	if eh_val, has_eh := obj["extra_hosts"]; has_eh {
		if earr, is_arr := eh_val.(json.Array); is_arr && len(earr) > 0 {
			elist := make([dynamic]string, 0, len(earr), allocator)
			for elem in earr {
				if s, is_s := elem.(json.String); is_s {
					append(&elist, strings.clone(s, allocator))
				}
			}
			rec.extra_hosts = elist[:]
		}
	}

	if dns_val, has_dns := obj["dns_servers"]; has_dns {
		if darr, is_arr := dns_val.(json.Array); is_arr && len(darr) > 0 {
			dlist := make([dynamic]string, 0, len(darr), allocator)
			for elem in darr {
				if s, is_s := elem.(json.String); is_s {
					append(&dlist, strings.clone(s, allocator))
				}
			}
			rec.dns_servers = dlist[:]
		}
	}

	if tf_val, has_tf := obj["tmpfs_specs"]; has_tf {
		if tarr, is_arr := tf_val.(json.Array); is_arr && len(tarr) > 0 {
			tlist := make([dynamic]string, 0, len(tarr), allocator)
			for elem in tarr {
				if s, is_s := elem.(json.String); is_s {
					append(&tlist, strings.clone(s, allocator))
				}
			}
			rec.tmpfs_specs = tlist[:]
		}
	}

	if ca_val, has_ca := obj["cap_add"]; has_ca {
		if carr, is_arr := ca_val.(json.Array); is_arr && len(carr) > 0 {
			clist := make([dynamic]string, 0, len(carr), allocator)
			for elem in carr {
				if s, is_s := elem.(json.String); is_s {
					append(&clist, strings.clone(s, allocator))
				}
			}
			rec.cap_add = clist[:]
		}
	}
	if cd_val, has_cd := obj["cap_drop"]; has_cd {
		if carr, is_arr := cd_val.(json.Array); is_arr && len(carr) > 0 {
			clist := make([dynamic]string, 0, len(carr), allocator)
			for elem in carr {
				if s, is_s := elem.(json.String); is_s {
					append(&clist, strings.clone(s, allocator))
				}
			}
			rec.cap_drop = clist[:]
		}
	}

	if na_val, has_na := obj["network_aliases"]; has_na {
		if narr, is_arr := na_val.(json.Array); is_arr && len(narr) > 0 {
			nlist := make([dynamic]string, 0, len(narr), allocator)
			for elem in narr {
				if s, is_s := elem.(json.String); is_s {
					append(&nlist, strings.clone(s, allocator))
				}
			}
			rec.network_aliases = nlist[:]
		}
	}

	if labels_val, has_labels := obj["labels"]; has_labels {
		if lobj, is_lobj := labels_val.(json.Object); is_lobj && len(lobj) > 0 {
			llist := make([dynamic]Container_Label, 0, len(lobj), allocator)
			for k, v in lobj {
				if vs, is_vs := v.(json.String); is_vs {
					append(&llist, Container_Label{
						key   = strings.clone(k, allocator),
						value = strings.clone(vs, allocator),
					})
				}
			}
			slice.sort_by(llist[:], proc(a, b: Container_Label) -> bool {
				return a.key < b.key
			})
			rec.labels = llist[:]
		}
	}

	if mounts_val, has_mounts := obj["mounts"]; has_mounts {
		if marr, is_arr := mounts_val.(json.Array); is_arr && len(marr) > 0 {
			mlist := make([dynamic]vmm.Bind_Mount, 0, len(marr), allocator)
			for elem in marr {
				if mobj, is_mobj := elem.(json.Object); is_mobj {
					mtype := json_obj_string(mobj, "type", allocator)
					vname := json_obj_string(mobj, "name", allocator)
					src := json_obj_string(mobj, "source", allocator)
					dst := json_obj_string(mobj, "destination", allocator)
					ro := json_obj_bool(mobj, "read_only")
					is_file := json_obj_bool(mobj, "is_file")
					is_anon := json_obj_bool(mobj, "is_anonymous")
					kind := vmm.Mount_Kind.Bind
					if mtype == "volume" {
						kind = .Volume
					} else if mtype == "docker_sock" || is_docker_sock_host_path(src) {
						kind = .Docker_Sock
					}
					delete(mtype, allocator)
					if len(src) > 0 && len(dst) > 0 {
						append(&mlist, vmm.Bind_Mount{
							kind         = kind,
							volume_name  = vname,
							host_path    = src,
							guest_path   = dst,
							read_only    = ro,
							is_file      = is_file,
							is_anonymous = is_anon,
						})
					} else {
						delete(vname, allocator)
						delete(src, allocator)
						delete(dst, allocator)
					}
				}
			}
			rec.mounts = mlist[:]
		}
	}

	if hc_val, has_hc := obj["healthcheck"]; has_hc {
		if hobj, is_hobj := hc_val.(json.Object); is_hobj {
			rec.healthcheck.interval_ns = max(json_obj_i64(hobj, "interval_ns"), 0)
			rec.healthcheck.timeout_ns = max(json_obj_i64(hobj, "timeout_ns"), 0)
			rec.healthcheck.start_period_ns = max(json_obj_i64(hobj, "start_period_ns"), 0)
			rec.healthcheck.start_interval_ns = max(json_obj_i64(hobj, "start_interval_ns"), 0)
			rec.healthcheck.retries = int(max(json_obj_i64(hobj, "retries"), 0))
			rec.healthcheck.disabled = json_obj_bool(hobj, "disabled")
			if t_val, has_t := hobj["test"]; has_t {
				if tarr, is_arr := t_val.(json.Array); is_arr && len(tarr) > 0 {
					tlist := make([dynamic]string, 0, len(tarr), allocator)
					for elem in tarr {
						if s, is_s := elem.(json.String); is_s {
							append(&tlist, strings.clone(s, allocator))
						}
					}
					rec.healthcheck.test = tlist[:]
				}
			}
		}
	}

	if h_val, has_h := obj["health"]; has_h {
		if hobj, is_hobj := h_val.(json.Object); is_hobj {
			rec.health.status = json_obj_string(hobj, "status", allocator)
			rec.health.failing_streak = int(max(json_obj_i64(hobj, "failing_streak"), 0))
			if l_val, has_l := hobj["log"]; has_l {
				if larr, is_arr := l_val.(json.Array); is_arr && len(larr) > 0 {
					llist := make([dynamic]Health_Log_Entry, 0, len(larr), allocator)
					for elem in larr {
						if eobj, is_eobj := elem.(json.Object); is_eobj {
							append(&llist, Health_Log_Entry{
								start     = json_obj_string(eobj, "start", allocator),
								end       = json_obj_string(eobj, "end", allocator),
								exit_code = int(json_obj_i64(eobj, "exit_code")),
								output    = json_obj_string(eobj, "output", allocator),
							})
						}
					}
					rec.health.log = llist[:]
				}
			}
		}
	}

	if !is_valid_container_id(rec.id) || (rec.status != "exited" && rec.pid <= 0) {
		destroy_container_record(&rec, allocator)
		return {}, false
	}
	return rec, true
}

list_live_containers_with :: proc(
	containers_dir: string,
	alive_fn: PID_Alive_Fn,
	allocator := context.allocator,
) -> []Container_Record {
	return list_containers_with(containers_dir, false, alive_fn, allocator)
}

list_live_containers :: proc(containers_dir: string, allocator := context.allocator) -> []Container_Record {
	return list_live_containers_with(containers_dir, is_pid_alive, allocator)
}

// Scans containers_dir, prunes stale dead-PID running records and corrupt JSON files,
// and returns matching records (running only, or running + recorded exited) sorted newest-first.
// Does NOT create containers_dir if it does not exist.
list_containers_with :: proc(
	containers_dir: string,
	include_exited: bool,
	alive_fn: PID_Alive_Fn,
	allocator := context.allocator,
) -> []Container_Record {
	if len(containers_dir) == 0 || !os.is_dir(containers_dir) {
		return nil
	}
	entries, derr := os.read_all_directory_by_path(containers_dir, allocator)
	if derr != nil {
		return nil
	}
	defer os.file_info_slice_delete(entries, allocator)

	out := make([dynamic]Container_Record, 0, len(entries), allocator)
	for fi in entries {
		if fi.type == .Directory {
			continue
		}
		if strings.has_prefix(fi.name, ".tmp-") || !strings.has_suffix(fi.name, ".json") {
			continue
		}
		stem := fi.name[:len(fi.name) - len(".json")]
		if !is_valid_container_id(stem) {
			continue
		}
		full_path := join_dir_file(containers_dir, fi.name, allocator)
		rec, lok := load_container_record(full_path, allocator)
		if !lok {
			_ = os.remove(full_path)
			delete(full_path, allocator)
			continue
		}
		if rec.id != stem {
			destroy_container_record(&rec, allocator)
			delete(full_path, allocator)
			continue
		}
		if rec.status == "exited" {
			delete(full_path, allocator)
			if include_exited {
				append(&out, rec)
			} else {
				destroy_container_record(&rec, allocator)
			}
			continue
		}
		alive := alive_fn(rec.pid) if alive_fn != nil else is_pid_alive(rec.pid)
		if !alive {
			// Process died without recording an exited status (crash / SIGKILL): prune stale state.
			_ = os.remove(full_path)
			if rec.auto_rm {
				cleanup_container_storage(containers_dir, rec, allocator)
			} else {
				rec_no_log := rec
				rec_no_log.log_path = ""
				cleanup_container_storage(containers_dir, rec_no_log, allocator)
			}
			destroy_container_record(&rec, allocator)
			delete(full_path, allocator)
			continue
		}
		delete(full_path, allocator)
		append(&out, rec)
	}

	slice.sort_by(out[:], proc(a, b: Container_Record) -> bool {
		if a.created_unix != b.created_unix {
			return a.created_unix > b.created_unix
		}
		return a.id > b.id
	})

	return out[:]
}

list_all_containers_with :: proc(
	containers_dir: string,
	alive_fn: PID_Alive_Fn,
	allocator := context.allocator,
) -> []Container_Record {
	return list_containers_with(containers_dir, true, alive_fn, allocator)
}

list_all_containers :: proc(containers_dir: string, allocator := context.allocator) -> []Container_Record {
	return list_all_containers_with(containers_dir, is_pid_alive, allocator)
}

mark_container_exited :: proc(
	containers_dir: string,
	id: string,
	exit_code: int,
	finished_unix: i64,
	allocator := context.allocator,
) -> bool {
	if !is_valid_container_id(id) {
		return false
	}
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)

	rec, ok := load_container_record(fpath, allocator)
	if !ok {
		return false
	}
	defer destroy_container_record(&rec, allocator)

	delete(rec.status, allocator)
	rec.status = strings.clone("exited", allocator)
	rec.pid = 0
	rec.pid_start_usec = 0
	rec.exit_code = exit_code
	rec.finished_unix = finished_unix

	saved_path, sok := save_container_record_unlocked(containers_dir, rec, allocator)
	if !sok {
		return false
	}
	delete(saved_path, allocator)
	return true
}

container_state_file_exists :: proc(
	containers_dir: string,
	id: string,
	allocator := context.allocator,
) -> bool {
	if len(containers_dir) == 0 || !is_valid_container_id(id) {
		return false
	}
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)
	return os.is_file(fpath)
}

is_container_manually_stopped :: proc(
	containers_dir: string,
	id: string,
	allocator := context.allocator,
) -> bool {
	if len(containers_dir) == 0 || !is_valid_container_id(id) {
		return false
	}
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)
	rec, ok := load_container_record(fpath, allocator)
	if !ok {
		return false
	}
	defer destroy_container_record(&rec, allocator)
	return rec.manually_stopped
}

mark_container_manually_stopped :: proc(
	containers_dir: string,
	id: string,
	stopped: bool,
	allocator := context.allocator,
) -> bool {
	if !is_valid_container_id(id) {
		return false
	}
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)
	rec, ok := load_container_record(fpath, allocator)
	if !ok {
		return false
	}
	defer destroy_container_record(&rec, allocator)
	rec.manually_stopped = stopped
	saved_path, sok := save_container_record_unlocked(containers_dir, rec, allocator)
	if !sok do return false
	delete(saved_path, allocator)
	return true
}

update_container_restart_count :: proc(
	containers_dir: string,
	id: string,
	restart_count: int,
	allocator := context.allocator,
) -> bool {
	if !is_valid_container_id(id) {
		return false
	}
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)
	rec, ok := load_container_record(fpath, allocator)
	if !ok {
		return false
	}
	defer destroy_container_record(&rec, allocator)
	rec.restart_count = restart_count
	saved_path, sok := save_container_record_unlocked(containers_dir, rec, allocator)
	if !sok do return false
	delete(saved_path, allocator)
	return true
}

update_container_ports :: proc(
	containers_dir: string,
	id: string,
	ports: []string,
	allocator := context.allocator,
) -> bool {
	if !is_valid_container_id(id) {
		return false
	}
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)

	rec, ok := load_container_record(fpath, allocator)
	if !ok {
		return false
	}
	defer destroy_container_record(&rec, allocator)

	for p in rec.ports do delete(p, allocator)
	delete(rec.ports, allocator)
	if len(ports) > 0 {
		new_ports := make([]string, len(ports), allocator)
		for p, i in ports {
			new_ports[i] = strings.clone(p, allocator)
		}
		rec.ports = new_ports
	} else {
		rec.ports = nil
	}

	saved_path, sok := save_container_record_unlocked(containers_dir, rec, allocator)
	if !sok {
		return false
	}
	delete(saved_path, allocator)
	return true
}

// Atomically updates only the container's live Health_State in state.json without
// clobbering concurrent updates to ports, restart_count, or lifecycle status.
update_container_health :: proc(
	containers_dir: string,
	id: string,
	health: Health_State,
	allocator := context.allocator,
) -> bool {
	if len(containers_dir) == 0 || !is_valid_container_id(id) {
		return false
	}
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)

	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)

	rec, ok := load_container_record(fpath, allocator)
	if !ok {
		return false
	}
	defer destroy_container_record(&rec, allocator)

	destroy_health_state(&rec.health, allocator)
	rec.health = clone_health_state(health, allocator)

	saved_path, sok := save_container_record_unlocked(containers_dir, rec, allocator)
	if !sok {
		return false
	}
	delete(saved_path, allocator)
	return true
}

reset_container_health_starting :: proc(
	containers_dir: string,
	id: string,
	allocator := context.allocator,
) -> bool {
	return update_container_health(containers_dir, id, Health_State{status = "starting"}, allocator)
}

update_container_running_state :: proc(
	containers_dir: string,
	id: string,
	pid: i32,
	ports: []string,
	log_path: string,
	exec_sock_path: string,
	detached: bool,
	allocator := context.allocator,
	network_id := "",
	network_ip := "",
	network_gateway := "",
	network_mac := "",
) -> bool {
	if !is_valid_container_id(id) {
		return false
	}
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)

	rec, ok := load_container_record(fpath, allocator)
	if !ok {
		return false
	}
	defer destroy_container_record(&rec, allocator)

	delete(rec.status, allocator)
	rec.status = strings.clone("running", allocator)
	rec.pid = pid
	rec.pid_start_usec = 0
	if pid > 0 {
		if st_usec, sok_u := get_pid_start_usec(pid); sok_u {
			rec.pid_start_usec = st_usec
		}
	}
	rec.finished_unix = 0
	rec.exit_code = 0
	rec.detached = detached
	rec.manually_stopped = false
	rec.restart_count = 0
	if len(log_path) > 0 {
		delete(rec.log_path, allocator)
		rec.log_path = strings.clone(log_path, allocator)
	}
	if len(exec_sock_path) > 0 {
		delete(rec.exec_sock_path, allocator)
		rec.exec_sock_path = strings.clone(exec_sock_path, allocator)
	}
	if len(network_id) > 0 {
		delete(rec.network_id, allocator)
		rec.network_id = strings.clone(network_id, allocator)
	}
	if len(network_ip) > 0 {
		delete(rec.network_ip, allocator)
		rec.network_ip = strings.clone(network_ip, allocator)
	}
	if len(network_gateway) > 0 {
		delete(rec.network_gateway, allocator)
		rec.network_gateway = strings.clone(network_gateway, allocator)
	}
	if len(network_mac) > 0 {
		delete(rec.network_mac, allocator)
		rec.network_mac = strings.clone(network_mac, allocator)
	}
	for p in rec.ports do delete(p, allocator)
	delete(rec.ports, allocator)
	if len(ports) > 0 {
		new_ports := make([]string, len(ports), allocator)
		for p, i in ports {
			new_ports[i] = strings.clone(p, allocator)
		}
		rec.ports = new_ports
	} else {
		rec.ports = nil
	}
	destroy_health_state(&rec.health, allocator)
	if healthcheck_is_active(rec.healthcheck) {
		rec.health = Health_State{status = strings.clone("starting", allocator)}
	}

	saved_path, sok := save_container_record_unlocked(containers_dir, rec, allocator)
	if !sok {
		return false
	}
	delete(saved_path, allocator)
	return true
}

allocate_container_identity :: proc(
	containers_dir: string,
	requested_name: string,
	allocator := context.allocator,
) -> (id: string, name: string, err: Container_Register_Error, err_msg: string) {
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)
	return allocate_container_identity_unlocked(containers_dir, requested_name, allocator)
}

@(private)
allocate_container_identity_unlocked :: proc(
	containers_dir: string,
	requested_name: string,
	allocator := context.allocator,
) -> (id: string, name: string, err: Container_Register_Error, err_msg: string) {
	if len(requested_name) > 0 && !is_valid_container_name(requested_name) {
		return "", "", .Invalid_Name, fmt.aprintf(
			"invalid container name '%s' (expected [a-zA-Z0-9][a-zA-Z0-9_.-]*)",
			requested_name,
			allocator = allocator,
		)
	}

	// Prune stale dead-PID records and check for name/id conflicts across running & exited containers.
	existing := list_all_containers(containers_dir, allocator)
	defer destroy_container_records(existing, allocator)

	if len(requested_name) > 0 {
		for r in existing {
			if r.name == requested_name {
				if r.status == "exited" {
					return "", "", .Duplicate_Name, fmt.aprintf(
						"conflict: container name '%s' is already in use by exited container %s (remove it with '%s rm %s')",
						requested_name, r.id, cli_prog_name(), requested_name,
						allocator = allocator,
					)
				}
				return "", "", .Duplicate_Name, fmt.aprintf(
					"conflict: container name '%s' is already in use by running container %s (pid %d)",
					requested_name, r.id, r.pid,
					allocator = allocator,
				)
			}
		}
	}

	for _ in 0 ..< 8 {
		cand := generate_container_id(allocator)
		collision := false
		for r in existing {
			if r.id == cand {
				collision = true
				break
			}
		}
		if !collision {
			id = cand
			break
		}
		delete(cand, allocator)
	}
	if len(id) == 0 {
		return "", "", .IO_Error, strings.clone("failed to allocate unique container ID", allocator)
	}

	name = strings.clone(requested_name, allocator) if len(requested_name) > 0 else generate_container_name(id, allocator)
	return id, name, .None, ""
}

register_container_state :: proc(
	containers_dir: string,
	requested_name: string,
	pid: i32,
	image: string,
	command: string,
	mem_mib: u64,
	ports: []string,
	network_mode: string,
	read_only: bool,
	ephemeral: bool,
	arm_signal := true,
	allocator := context.allocator,
	mounts: []vmm.Bind_Mount = nil,
	vcpus: u32 = 1,
	detached := false,
	auto_rm := false,
	log_path := "",
	pre_id := "",
	pre_name := "",
	exec_sock_path := "",
	replay: Container_Replay_Config = {},
) -> (handle: Container_State_Handle, err: Container_Register_Error, err_msg: string) {
	sync.mutex_lock(&g_container_state_mu)
	defer sync.mutex_unlock(&g_container_state_mu)
	lock_fd, _ := acquire_container_state_flock(containers_dir, allocator)
	defer release_container_state_flock(lock_fd)

	id: string
	name: string
	if len(pre_id) > 0 {
		if !is_valid_container_id(pre_id) {
			return {}, .Invalid_Name, strings.clone("invalid container ID", allocator)
		}
		id = strings.clone(pre_id, allocator)
		name = strings.clone(pre_name, allocator) if len(pre_name) > 0 else generate_container_name(id, allocator)
	} else {
		alloc_id, alloc_name, alloc_err, alloc_msg := allocate_container_identity_unlocked(containers_dir, requested_name, allocator)
		if alloc_err != .None {
			return {}, alloc_err, alloc_msg
		}
		id = alloc_id
		name = alloc_name
	}

	init_health: Health_State
	if healthcheck_is_active(replay.healthcheck) {
		init_health = Health_State{status = "starting"}
	}

	pid_start: u64 = 0
	if pid > 0 {
		if st_usec, sok_u := get_pid_start_usec(pid); sok_u {
			pid_start = st_usec
		}
	}

	eff_vcpus := vcpus if vcpus > 0 else 1
	rec := Container_Record{
		id             = id,
		name           = name,
		pid            = pid,
		pid_start_usec = pid_start,
		image        = image,
		command      = command,
		created_unix = time.to_unix_seconds(time.now()),
		mem_mib      = mem_mib,
		vcpus        = eff_vcpus,
		ports        = ports,
		mounts       = mounts,
		network_mode = network_mode,
		read_only    = read_only,
		ephemeral    = ephemeral,
		detached     = detached,
		auto_rm      = auto_rm,
		status       = "running",
		log_path     = log_path,
		exec_sock_path = exec_sock_path,
		rootfs_path      = replay.rootfs_path,
		rootfs_owned     = replay.rootfs_owned,
		base_rootfs_path = replay.base_rootfs_path,
		kernel_path      = replay.kernel_path,
		initrd_path      = replay.initrd_path,
		use_overlay      = replay.use_overlay,
		persist          = replay.persist,
		argv             = replay.argv,
		entrypoint       = replay.entrypoint,
		has_entrypoint   = replay.has_entrypoint,
		env              = replay.env,
		workdir          = replay.workdir,
		hostname         = replay.hostname,
		user             = replay.user,
		use_init         = replay.use_init,
		tty              = replay.tty,
		interactive      = replay.interactive,
		port_specs       = replay.port_specs,
		restart_policy   = replay.restart_policy,
		extra_hosts      = replay.extra_hosts,
		dns_servers      = replay.dns_servers,
		tmpfs_specs      = replay.tmpfs_specs,
		cap_add          = replay.cap_add,
		cap_drop         = replay.cap_drop,
		platform         = replay.platform,
		network_id       = replay.network_id,
		network_ip       = replay.network_ip,
		network_gateway  = replay.network_gateway,
		network_mac      = replay.network_mac,
		network_aliases  = replay.network_aliases,
		labels           = replay.labels,
		healthcheck      = replay.healthcheck,
		health           = init_health,
	}

	state_path, sok := save_container_record_unlocked(containers_dir, rec, allocator)
	if !sok {
		delete(id, allocator)
		delete(name, allocator)
		return {}, .IO_Error, fmt.aprintf("failed to write container state under '%s'", containers_dir, allocator = allocator)
	}

	keep_on_exit := !auto_rm
	remove_log_on_exit := auto_rm && len(log_path) > 0
	armed := arm_signal && !keep_on_exit
	if armed {
		vmm.register_extra_signal_cleanup(state_path)
	}

	return Container_State_Handle{
		state_path         = state_path,
		log_path           = strings.clone(log_path, allocator) if len(log_path) > 0 else "",
		exec_sock_path     = strings.clone(exec_sock_path, allocator) if len(exec_sock_path) > 0 else "",
		id                 = id,
		name               = name,
		signal_armed       = armed,
		keep_on_exit       = keep_on_exit,
		remove_log_on_exit = remove_log_on_exit,
		active             = true,
	}, .None, ""
}

finish_container_state :: proc(handle: ^Container_State_Handle, exit_code: int, allocator := context.allocator) {
	if !handle.active {
		return
	}
	if handle.signal_armed {
		vmm.unregister_extra_signal_cleanup()
		handle.signal_armed = false
	}
	if handle.keep_on_exit && len(handle.state_path) > 0 {
		slash := strings.last_index_byte(handle.state_path, '/')
		if slash > 0 {
			cdir := handle.state_path[:slash]
			_ = mark_container_exited(cdir, handle.id, exit_code, time.to_unix_seconds(time.now()), allocator)
		}
	} else {
		if len(handle.state_path) > 0 {
			_ = os.remove(handle.state_path)
		}
		if handle.remove_log_on_exit && len(handle.log_path) > 0 {
			_ = os.remove(handle.log_path)
			ts_path := container_log_ts_path(handle.log_path, allocator)
			_ = os.remove(ts_path)
			delete(ts_path, allocator)
			if strings.has_suffix(handle.log_path, "/console.log") {
				parent := handle.log_path[:len(handle.log_path) - len("/console.log")]
				if len(handle.id) > 0 && strings.has_suffix(parent, handle.id) {
					_ = os.remove(parent)
				}
			}
		}
	}
	if len(handle.exec_sock_path) > 0 {
		_ = os.remove(handle.exec_sock_path)
	}
	if len(handle.state_path) > 0 && len(handle.id) > 0 {
		if slash := strings.last_index_byte(handle.state_path, '/'); slash > 0 {
			stp := stats_path_from_containers_dir(handle.state_path[:slash], handle.id, allocator)
			_ = os.remove(stp)
			delete(stp, allocator)
		}
	}
	delete(handle.state_path, allocator)
	delete(handle.log_path, allocator)
	delete(handle.exec_sock_path, allocator)
	delete(handle.id, allocator)
	delete(handle.name, allocator)
	handle^ = {}
}

unregister_container_state :: proc(handle: ^Container_State_Handle, allocator := context.allocator) {
	if !handle.active {
		return
	}
	if handle.signal_armed {
		vmm.unregister_extra_signal_cleanup()
		handle.signal_armed = false
	}
	if len(handle.state_path) > 0 {
		_ = os.remove(handle.state_path)
		delete(handle.state_path, allocator)
	}
	if len(handle.exec_sock_path) > 0 {
		_ = os.remove(handle.exec_sock_path)
	}
	if len(handle.state_path) > 0 && len(handle.id) > 0 {
		if slash := strings.last_index_byte(handle.state_path, '/'); slash > 0 {
			stp := stats_path_from_containers_dir(handle.state_path[:slash], handle.id, allocator)
			_ = os.remove(stp)
			delete(stp, allocator)
		}
	}
	delete(handle.log_path, allocator)
	delete(handle.exec_sock_path, allocator)
	delete(handle.id, allocator)
	delete(handle.name, allocator)
	handle^ = {}
}

// Lookup order: exact name -> exact id -> unique id prefix.
resolve_container_target :: proc(
	recs: []Container_Record,
	query: string,
) -> (idx: int, status: Container_Lookup_Status) {
	if len(query) == 0 {
		return -1, .Not_Found
	}
	for r, i in recs {
		if r.name == query {
			return i, .Found
		}
	}
	for r, i in recs {
		if r.id == query {
			return i, .Found
		}
	}
	match_idx := -1
	matches := 0
	for r, i in recs {
		if strings.has_prefix(r.id, query) {
			match_idx = i
			matches += 1
		}
	}
	if matches == 1 {
		return match_idx, .Found
	}
	if matches > 1 {
		return -1, .Ambiguous
	}
	return -1, .Not_Found
}
