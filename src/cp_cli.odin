package dokar

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

import "ext2"
import "vmm"

// Drop-in `dokar cp` / `dokar container cp`:
// - Bidirectional file/directory copy between host and running containers (via multiplexed exec channel)
// - Bidirectional file/directory copy between host and stopped persistent containers (via pure-Odin ext2)
// - `-` stdin/stdout tar streaming, `-a`/`--archive`, `-L`/`--follow-link`, `-q`/`--quiet`

CP_STREAM_CHUNK_SIZE :: 32 * 1024

Cp_Direction :: enum u8 {
	From_Container,
	To_Container,
}

Cp_CLI_Options :: struct {
	archive:        bool,
	follow_link:    bool,
	quiet:          bool,
	direction:      Cp_Direction,
	container:      string,
	container_path: string,
	host_path:      string,
	show_help:      bool,
	err_msg:        string,
	err_msg_owned:  bool,
	err_exit_code:  int,
}

destroy_cp_cli_options :: proc(opts: ^Cp_CLI_Options, allocator := context.allocator) {
	if opts.err_msg_owned {
		delete(opts.err_msg, allocator)
	}
	opts^ = {}
}

CP_USAGE_TEMPLATE :: `Usage:
  {PROG} cp [OPTIONS] CONTAINER:SRC_PATH DEST_PATH|-
  {PROG} cp [OPTIONS] SRC_PATH|- CONTAINER:DEST_PATH

Copy files/folders between a container and the local filesystem.
Use '-' as the source to read a tar archive from stdin and extract it to a directory
destination in a container. Use '-' as the destination to stream a tar archive of a
container source to stdout.

Options:
  -a, --archive       Archive mode (copy all uid/gid information)
  -L, --follow-link   Always follow symbol link in SRC_PATH
  -q, --quiet         Suppress progress output during copy
  -h, --help          Show this help message`

format_cp_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(CP_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

print_cp_usage :: proc() {
	out := format_cp_usage(cli_prog_name(), true, context.allocator)
	defer delete(out)
	fmt.print(out)
}

@(private)
is_cp_short_cluster :: proc(arg: string) -> bool {
	if len(arg) < 2 || arg[0] != '-' || arg[1] == '-' {
		return false
	}
	for i := 1; i < len(arg); i += 1 {
		switch arg[i] {
		case 'a', 'L', 'q':
		case:
			return false
		}
	}
	return true
}

// Classifies a `cp` endpoint argument as either `CONTAINER:PATH` or a host path (or `-`).
split_cp_endpoint :: proc(arg: string) -> (container: string, path: string, is_container: bool) {
	if arg == "-" || len(arg) == 0 {
		return "", arg, false
	}
	if strings.has_prefix(arg, "/") ||
	   strings.has_prefix(arg, "./") ||
	   strings.has_prefix(arg, "../") ||
	   arg == "." || arg == ".." {
		return "", arg, false
	}
	colon := strings.index_byte(arg, ':')
	if colon <= 0 {
		return "", arg, false
	}
	prefix := arg[:colon]
	if strings.index_byte(prefix, '/') >= 0 {
		return "", arg, false
	}
	rest := arg[colon + 1:]
	if len(rest) == 0 {
		rest = "."
	}
	return prefix, rest, true
}

parse_cp_args :: proc(args: []string, allocator := context.allocator) -> (opts: Cp_CLI_Options, ok: bool) {
	pos := make([dynamic]string, 0, 4, allocator)
	defer delete(pos)

	stop_flags := false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !stop_flags {
			if arg == "-h" || arg == "--help" {
				opts.show_help = true
				return opts, true
			}
			if arg == "--" {
				stop_flags = true
				continue
			}
			if arg == "--archive" {
				opts.archive = true
				continue
			}
			if arg == "--follow-link" {
				opts.follow_link = true
				continue
			}
			if arg == "--quiet" {
				opts.quiet = true
				continue
			}
			if is_cp_short_cluster(arg) {
				for k := 1; k < len(arg); k += 1 {
					switch arg[k] {
					case 'a': opts.archive = true
					case 'L': opts.follow_link = true
					case 'q': opts.quiet = true
					}
				}
				continue
			}
			if len(arg) > 1 && arg[0] == '-' {
				opts.err_msg = fmt.aprintf("unknown flag: %s", arg, allocator = allocator)
				opts.err_msg_owned = true
				opts.err_exit_code = 125
				return opts, false
			}
		}
		append(&pos, arg)
	}

	if len(pos) != 2 {
		opts.err_msg = fmt.aprintf(`"%s cp" requires exactly 2 arguments`, cli_prog_name(), allocator = allocator)
		opts.err_msg_owned = true
		opts.err_exit_code = 1
		return opts, false
	}

	src_c, src_p, src_is_c := split_cp_endpoint(pos[0])
	dst_c, dst_p, dst_is_c := split_cp_endpoint(pos[1])

	if src_is_c && dst_is_c {
		opts.err_msg = "copying between containers is not supported"
		opts.err_exit_code = 1
		return opts, false
	}
	if !src_is_c && !dst_is_c {
		opts.err_msg = "must specify at least one container source"
		opts.err_exit_code = 1
		return opts, false
	}

	if src_is_c {
		opts.direction = .From_Container
		opts.container = src_c
		opts.container_path = src_p
		opts.host_path = dst_p
	} else {
		opts.direction = .To_Container
		opts.container = dst_c
		opts.container_path = dst_p
		opts.host_path = src_p
	}
	return opts, true
}

// =============================================================================
// Docker Path Normalization & Destination Resolution Matrix
// =============================================================================

Cp_Path_Kind :: enum u8 {
	Missing,
	File,
	Dir,
	Symlink_File,
	Symlink_Dir,
	Symlink_Dangling,
	Stdio,
}

Cp_Plan :: struct {
	follow_src_symlink: bool,
	src_is_dir:         bool,
	copy_contents_only: bool,
	create_dst_dir:     bool,
	src_clean:          string,
	dst_clean:          string,
	extract_base_dir:   string,
	rebase_name:        string,
	err_msg:            string,
}

destroy_cp_plan :: proc(p: ^Cp_Plan, allocator := context.allocator) {
	delete(p.src_clean, allocator)
	delete(p.dst_clean, allocator)
	delete(p.extract_base_dir, allocator)
	delete(p.rebase_name, allocator)
	delete(p.err_msg, allocator)
	p^ = {}
}

cp_path_ends_with_slash_dot :: proc(raw: string) -> bool {
	if raw == "." {
		return true
	}
	return strings.has_suffix(raw, "/.")
}

cp_path_ends_with_slash_or_slash_dot :: proc(raw: string) -> bool {
	if len(raw) == 0 {
		return false
	}
	return strings.has_suffix(raw, "/") || strings.has_suffix(raw, "/.") || raw == "."
}

// Normalizes a POSIX path (preserving leading '/' if absolute, resolving '.' and '..',
// and collapsing redundant slashes). Preserves "/" for root and "." for empty relative path.
cp_clean_path :: proc(raw: string, allocator := context.allocator) -> string {
	if len(raw) == 0 {
		return strings.clone(".", allocator)
	}
	is_abs := raw[0] == '/'
	parts := make([dynamic]string, 0, 16, allocator)
	defer delete(parts)

	rest := raw
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		seg := rest
		if slash >= 0 {
			seg = rest[:slash]
			rest = rest[slash + 1:]
		} else {
			rest = ""
		}
		if len(seg) == 0 || seg == "." {
			continue
		}
		if seg == ".." {
			if len(parts) > 0 && parts[len(parts) - 1] != ".." {
				pop(&parts)
			} else if !is_abs {
				append(&parts, "..")
			}
			continue
		}
		append(&parts, seg)
	}

	if len(parts) == 0 {
		return strings.clone("/" if is_abs else ".", allocator)
	}
	sb := strings.builder_make(allocator)
	if is_abs {
		strings.write_byte(&sb, '/')
	}
	for p, i in parts {
		if i > 0 {
			strings.write_byte(&sb, '/')
		}
		strings.write_string(&sb, p)
	}
	return strings.to_string(sb)
}

cp_basename :: proc(cleaned: string) -> string {
	if len(cleaned) == 0 || cleaned == "/" || cleaned == "." {
		return ""
	}
	trimmed := strings.trim_right(cleaned, "/")
	if len(trimmed) == 0 {
		return ""
	}
	if slash := strings.last_index_byte(trimmed, '/'); slash >= 0 {
		return trimmed[slash + 1:]
	}
	return trimmed
}

cp_dirname :: proc(cleaned: string) -> string {
	if len(cleaned) == 0 {
		return "."
	}
	if cleaned == "/" {
		return "/"
	}
	trimmed := strings.trim_right(cleaned, "/")
	if len(trimmed) == 0 {
		return "/"
	}
	slash := strings.last_index_byte(trimmed, '/')
	if slash < 0 {
		return "."
	}
	if slash == 0 {
		return "/"
	}
	return trimmed[:slash]
}

// Resolves a relative container path against the container's WORKDIR (defaulting to "/"),
// preserving trailing "/" and "/." markers for Docker cp path resolution.
resolve_container_cp_path :: proc(raw_path: string, workdir: string, allocator := context.allocator) -> string {
	base := workdir if (len(workdir) > 0 && workdir[0] == '/') else "/"
	if len(raw_path) == 0 || raw_path == "." {
		trimmed_base := trim_trailing_slashes(base)
		if trimmed_base == "/" {
			return strings.clone("/.", allocator)
		}
		return fmt.aprintf("%s/.", trimmed_base, allocator = allocator)
	}
	if raw_path[0] == '/' {
		return strings.clone(raw_path, allocator)
	}
	trimmed_base := trim_trailing_slashes(base)
	if trimmed_base == "/" {
		return fmt.aprintf("/%s", raw_path, allocator = allocator)
	}
	return fmt.aprintf("%s/%s", trimmed_base, raw_path, allocator = allocator)
}

// Plans a Docker-compatible `cp` operation from source/destination syntax and stat kinds.
// Shared across running containers, stopped containers, both directions, and unit tests.
plan_cp_operation :: proc(
	src_raw: string,
	dst_raw: string,
	src_kind: Cp_Path_Kind,
	dst_kind: Cp_Path_Kind,
	dst_parent_kind: Cp_Path_Kind,
	follow_link: bool,
	allocator := context.allocator,
) -> (plan: Cp_Plan, ok: bool) {
	// Case 1: stdin tar -> CONTAINER:DEST
	if src_kind == .Stdio {
		dst_clean := cp_clean_path(dst_raw, allocator)
		if dst_kind == .Missing {
			delete(dst_clean, allocator)
			plan.err_msg = fmt.aprintf("Could not find the file %s in container", dst_raw, allocator = allocator)
			return plan, false
		}
		if dst_kind != .Dir && dst_kind != .Symlink_Dir {
			delete(dst_clean, allocator)
			plan.err_msg = fmt.aprintf("destination %s must be a directory when extracting from stdin", dst_raw, allocator = allocator)
			return plan, false
		}
		plan.copy_contents_only = true
		plan.dst_clean = dst_clean
		plan.extract_base_dir = strings.clone(dst_clean, allocator)
		return plan, true
	}

	src_ends_slash_dot := cp_path_ends_with_slash_dot(src_raw)
	src_ends_slash := !src_ends_slash_dot && strings.has_suffix(src_raw, "/")
	src_clean := cp_clean_path(src_raw, allocator)
	src_is_root := src_clean == "/"

	if src_kind == .Missing {
		delete(src_clean, allocator)
		plan.err_msg = fmt.aprintf("Could not find the file %s", src_raw, allocator = allocator)
		return plan, false
	}

	is_sym := src_kind == .Symlink_File || src_kind == .Symlink_Dir || src_kind == .Symlink_Dangling
	follow_sym := is_sym && (follow_link || src_ends_slash || src_ends_slash_dot)

	if follow_sym && src_kind == .Symlink_Dangling {
		delete(src_clean, allocator)
		plan.err_msg = fmt.aprintf("Could not find the file %s (broken symlink)", src_raw, allocator = allocator)
		return plan, false
	}

	src_is_dir := (src_kind == .Dir) || (src_kind == .Symlink_Dir && follow_sym)
	if !src_is_dir && (src_ends_slash || src_ends_slash_dot) {
		delete(src_clean, allocator)
		plan.err_msg = fmt.aprintf("not a directory: %s", src_raw, allocator = allocator)
		return plan, false
	}

	plan.follow_src_symlink = follow_sym
	plan.src_is_dir = src_is_dir
	plan.src_clean = src_clean

	// Case 2: CONTAINER:SRC -> stdout tar (-)
	if dst_kind == .Stdio {
		if src_is_dir {
			contents_only := src_ends_slash_dot || src_is_root
			plan.copy_contents_only = contents_only
			if !contents_only {
				plan.rebase_name = strings.clone(cp_basename(src_clean), allocator)
			}
		} else {
			plan.rebase_name = strings.clone(cp_basename(src_clean), allocator)
		}
		return plan, true
	}

	// Case 3: Path -> Path
	dst_ends_slash := cp_path_ends_with_slash_or_slash_dot(dst_raw)
	dst_clean := cp_clean_path(dst_raw, allocator)
	plan.dst_clean = dst_clean

	dst_exists := dst_kind != .Missing
	dst_is_dir := dst_kind == .Dir || dst_kind == .Symlink_Dir
	dst_parent_is_dir := dst_parent_kind == .Dir || dst_parent_kind == .Symlink_Dir

	if src_is_dir {
		if dst_exists && !dst_is_dir {
			destroy_cp_plan(&plan, allocator)
			plan.err_msg = fmt.aprintf("cannot copy directory to non-directory: %s", dst_raw, allocator = allocator)
			return plan, false
		}
		if dst_exists && dst_is_dir {
			contents_only := src_ends_slash_dot || src_is_root
			plan.copy_contents_only = contents_only
			plan.extract_base_dir = strings.clone(dst_clean, allocator)
			if !contents_only {
				base := cp_basename(src_clean)
				if len(base) == 0 {
					plan.copy_contents_only = true
				} else {
					plan.rebase_name = strings.clone(base, allocator)
				}
			}
			return plan, true
		}
		// dst does not exist -> create dst and copy contents of src into dst
		if !dst_parent_is_dir {
			destroy_cp_plan(&plan, allocator)
			plan.err_msg = fmt.aprintf("destination directory does not exist: %s", dst_raw, allocator = allocator)
			return plan, false
		}
		plan.create_dst_dir = true
		plan.copy_contents_only = true
		plan.extract_base_dir = strings.clone(dst_clean, allocator)
		return plan, true
	}

	// Source is a single file or unfollowed symlink
	if dst_exists && dst_is_dir {
		plan.extract_base_dir = strings.clone(dst_clean, allocator)
		plan.rebase_name = strings.clone(cp_basename(src_clean), allocator)
		return plan, true
	}
	if dst_exists && !dst_is_dir {
		if dst_ends_slash {
			destroy_cp_plan(&plan, allocator)
			plan.err_msg = fmt.aprintf("cannot copy to non-directory: %s", dst_raw, allocator = allocator)
			return plan, false
		}
		plan.extract_base_dir = strings.clone(cp_dirname(dst_clean), allocator)
		plan.rebase_name = strings.clone(cp_basename(dst_clean), allocator)
		return plan, true
	}
	// dst does not exist
	if dst_ends_slash {
		destroy_cp_plan(&plan, allocator)
		plan.err_msg = fmt.aprintf("destination directory does not exist: %s", dst_raw, allocator = allocator)
		return plan, false
	}
	if !dst_parent_is_dir {
		destroy_cp_plan(&plan, allocator)
		plan.err_msg = fmt.aprintf("destination directory does not exist: %s", dst_raw, allocator = allocator)
		return plan, false
	}
	plan.extract_base_dir = strings.clone(cp_dirname(dst_clean), allocator)
	plan.rebase_name = strings.clone(cp_basename(dst_clean), allocator)
	return plan, true
}

// =============================================================================
// Low-Level POSIX Host Filesystem Helpers
// =============================================================================

@(private = "file")
cp_write_all_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, &data[off], c.size_t(rem))
		if n > 0 {
			off += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		return false
	}
	return true
}

@(private = "file")
cp_read_all_fd :: proc(fd: posix.FD, allocator := context.allocator) -> ([]u8, bool) {
	out := make([dynamic]u8, 0, 4096, allocator)
	buf: [32 * 1024]u8
	for {
		n := posix.read(fd, &buf[0], len(buf))
		if n > 0 {
			append(&out, ..buf[:int(n)])
			continue
		}
		if n == 0 {
			return out[:], true
		}
		if posix.errno() == .EINTR {
			continue
		}
		delete(out)
		return nil, false
	}
}

@(private = "file")
cp_stat_host_path :: proc(path: string, allocator := context.allocator) -> Cp_Path_Kind {
	if len(path) == 0 {
		return .Missing
	}
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	lst: posix.stat_t
	if posix.lstat(cpath, &lst) != .OK {
		return .Missing
	}
	if posix.S_ISLNK(lst.st_mode) {
		st: posix.stat_t
		if posix.stat(cpath, &st) != .OK {
			return .Symlink_Dangling
		}
		if posix.S_ISDIR(st.st_mode) {
			return .Symlink_Dir
		}
		return .Symlink_File
	}
	if posix.S_ISDIR(lst.st_mode) {
		return .Dir
	}
	return .File
}

// Validates a single host/VFS path component (must be non-empty, not "." or "..", and free of '/' and NUL).
@(private)
cp_is_valid_component :: proc(name: string) -> bool {
	if len(name) == 0 || name == "." || name == ".." {
		return false
	}
	for i := 0; i < len(name); i += 1 {
		b := name[i]
		if b == '/' || b == 0 {
			return false
		}
	}
	return true
}

@(private = "file")
cp_component_to_cstr :: proc(buf: ^[256]u8, seg: string) -> (cstring, bool) {
	if !cp_is_valid_component(seg) || len(seg) >= len(buf) {
		return nil, false
	}
	copy(buf[:len(seg)], seg)
	buf[len(seg)] = 0
	return cstring(&buf[0]), true
}

@(private = "file")
cp_string_has_nul :: proc(s: string) -> bool {
	for i := 0; i < len(s); i += 1 {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

// Parses a tar entry path into validated relative components.
// Allows root markers (".", "./") and leading "./" prefixes produced by `tar -cf - .`,
// as well as trailing slashes on directories, while strictly rejecting leading '/',
// NUL bytes, "..", interior ".", and empty interior segments.
@(private)
cp_parse_tar_rel_components :: proc(raw: string, out: ^[dynamic]string) -> bool {
	clear(out)
	if cp_string_has_nul(raw) {
		return false
	}
	if len(raw) == 0 {
		return true
	}
	if raw[0] == '/' {
		return false
	}
	s := raw
	for strings.has_prefix(s, "./") {
		s = s[2:]
	}
	s = strings.trim_right(s, "/")
	if len(s) == 0 || s == "." {
		return true
	}
	rest := s
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		seg := rest
		if slash >= 0 {
			seg = rest[:slash]
			rest = rest[slash + 1:]
		} else {
			rest = ""
		}
		if !cp_is_valid_component(seg) {
			clear(out)
			return false
		}
		append(out, seg)
	}
	return true
}

// Sanitizes an archive entry path to a safe relative path without leading '/' or '..' escape.
@(private = "file")
cp_sanitize_tar_rel_path :: proc(raw: string, allocator := context.allocator) -> (rel: string, ok: bool) {
	parts := make([dynamic]string, 0, 16, allocator)
	defer delete(parts)
	if !cp_parse_tar_rel_components(raw, &parts) {
		return "", false
	}
	if len(parts) == 0 {
		return "", true
	}
	sb := strings.builder_make(allocator)
	for p, i in parts {
		if i > 0 {
			strings.write_byte(&sb, '/')
		}
		strings.write_string(&sb, p)
	}
	return strings.to_string(sb), true
}

@(private = "file")
cp_apply_fd_meta :: proc(fd: posix.FD, mode: u16, uid: u16, gid: u16, mtime: u32, archive: bool) {
	// Strip S_ISUID | S_ISGID | S_ISVTX bits (M-6).
	safe_mode := mode & 0o0777
	_ = posix.fchmod(fd, transmute(posix.mode_t)safe_mode)
	if archive {
		_ = posix.fchown(fd, posix.uid_t(uid), posix.gid_t(gid))
	}
	if mtime != 0 {
		times := [2]posix.timespec{
			{tv_sec = posix.time_t(mtime), tv_nsec = 0},
			{tv_sec = posix.time_t(mtime), tv_nsec = 0},
		}
		_ = posix.futimens(fd, &times)
	}
}

@(private = "file")
cp_apply_symlink_meta_at :: proc(parent_fd: posix.FD, cname: cstring, uid: u16, gid: u16, mtime: u32, archive: bool) {
	if archive {
		_ = posix.fchownat(parent_fd, cname, posix.uid_t(uid), posix.gid_t(gid), {.SYMLINK_NOFOLLOW})
	}
	if mtime == 0 {
		return
	}
	times := [2]posix.timespec{
		{tv_sec = posix.time_t(mtime), tv_nsec = 0},
		{tv_sec = posix.time_t(mtime), tv_nsec = 0},
	}
	_ = posix.utimensat(parent_fd, cname, &times, {.SYMLINK_NOFOLLOW})
}

// Walks an existing relative directory path from `root_fd` strictly using O_DIRECTORY | O_NOFOLLOW.
// Never creates directories and never traverses symlinks (defeating APFS case-collision escapes).
// If `owned` is true, caller must close the returned fd.
@(private = "file")
cp_dirfd_walk_existing :: proc(root_fd: posix.FD, parts: []string) -> (fd: posix.FD, owned: bool, ok: bool) {
	if root_fd < 0 {
		return -1, false, false
	}
	cur_fd := root_fd
	cur_owned := false
	cbuf: [256]u8
	for seg in parts {
		cseg, cok := cp_component_to_cstr(&cbuf, seg)
		if !cok {
			if cur_owned do posix.close(cur_fd)
			return -1, false, false
		}
		next_fd := posix.openat(cur_fd, cseg, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if next_fd < 0 {
			if cur_owned do posix.close(cur_fd)
			return -1, false, false
		}
		if cur_owned do posix.close(cur_fd)
		cur_fd = next_fd
		cur_owned = true
	}
	return cur_fd, cur_owned, true
}

// Walks or creates each directory component in `parts` strictly anchored inside `root_fd`.
// Every step uses O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC; any existing symlink or non-directory
// (including case-insensitive APFS case-collisions such as symlink `a` + dir `A`) is rejected.
// If `owned` is true, caller must close the returned fd.
@(private = "file")
cp_dirfd_walk_or_mkdir :: proc(root_fd: posix.FD, parts: []string) -> (fd: posix.FD, owned: bool, ok: bool) {
	if root_fd < 0 {
		return -1, false, false
	}
	cur_fd := root_fd
	cur_owned := false
	cbuf: [256]u8
	for seg in parts {
		cseg, cok := cp_component_to_cstr(&cbuf, seg)
		if !cok {
			if cur_owned do posix.close(cur_fd)
			return -1, false, false
		}
		next_fd := posix.openat(cur_fd, cseg, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if next_fd < 0 {
			if posix.errno() != .ENOENT {
				if cur_owned do posix.close(cur_fd)
				return -1, false, false
			}
			if posix.mkdirat(cur_fd, cseg, transmute(posix.mode_t)u16(0o755)) != .OK {
				if posix.errno() != .EEXIST {
					if cur_owned do posix.close(cur_fd)
					return -1, false, false
				}
			}
			next_fd = posix.openat(cur_fd, cseg, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if next_fd < 0 {
				if cur_owned do posix.close(cur_fd)
				return -1, false, false
			}
		}
		if cur_owned do posix.close(cur_fd)
		cur_fd = next_fd
		cur_owned = true
	}
	return cur_fd, cur_owned, true
}

// Applies deferred directory metadata strictly via root_fd + O_DIRECTORY | O_NOFOLLOW (deepest first).
@(private)
cp_apply_deferred_host_dirs :: proc(root_fd: posix.FD, deferred_dirs: []Cp_Deferred_Host_Dir, archive: bool, allocator: mem.Allocator) {
	if root_fd < 0 {
		return
	}
	parts := make([dynamic]string, 0, 16, allocator)
	defer delete(parts)
	for i := len(deferred_dirs) - 1; i >= 0; i -= 1 {
		d := deferred_dirs[i]
		if len(d.path) == 0 {
			cp_apply_fd_meta(root_fd, d.mode, d.uid, d.gid, d.mtime, archive)
			continue
		}
		if !cp_parse_tar_rel_components(d.path, &parts) {
			continue
		}
		dfd, owned, ok := cp_dirfd_walk_existing(root_fd, parts[:])
		if !ok {
			continue
		}
		cp_apply_fd_meta(dfd, d.mode, d.uid, d.gid, d.mtime, archive)
		if owned {
			posix.close(dfd)
		}
	}
}

// Opens (and if required by `plan`, creates via mkdirat + O_NOFOLLOW) the destination root dirfd.
@(private)
cp_open_extract_root_dirfd :: proc(plan: Cp_Plan, allocator: mem.Allocator) -> (root_fd: posix.FD, err_msg: string, ok: bool) {
	if !plan.src_is_dir {
		if !cp_is_valid_component(plan.rebase_name) {
			return -1, fmt.aprintf("unsafe destination filename '%s'", plan.rebase_name, allocator = allocator), false
		}
		cbase := strings.clone_to_cstring(plan.extract_base_dir, allocator)
		defer delete(cbase, allocator)
		fd := posix.open(cbase, {.DIRECTORY, .CLOEXEC})
		if fd < 0 {
			return -1, fmt.aprintf("failed to open destination directory '%s'", plan.extract_base_dir, allocator = allocator), false
		}
		return fd, "", true
	}

	if plan.copy_contents_only && !plan.create_dst_dir {
		cbase := strings.clone_to_cstring(plan.extract_base_dir, allocator)
		defer delete(cbase, allocator)
		fd := posix.open(cbase, {.DIRECTORY, .CLOEXEC})
		if fd < 0 {
			return -1, fmt.aprintf("failed to open destination directory '%s'", plan.extract_base_dir, allocator = allocator), false
		}
		return fd, "", true
	}

	if plan.create_dst_dir {
		parent := cp_dirname(plan.extract_base_dir)
		leaf := cp_basename(plan.extract_base_dir)
		cbuf: [256]u8
		cleaf, cok := cp_component_to_cstr(&cbuf, leaf)
		if !cok {
			return -1, fmt.aprintf("unsafe destination directory name '%s'", leaf, allocator = allocator), false
		}
		cparent := strings.clone_to_cstring(parent, allocator)
		defer delete(cparent, allocator)
		pfd := posix.open(cparent, {.DIRECTORY, .CLOEXEC})
		if pfd < 0 {
			return -1, fmt.aprintf("failed to open destination parent directory '%s'", parent, allocator = allocator), false
		}
		defer posix.close(pfd)
		if posix.mkdirat(pfd, cleaf, transmute(posix.mode_t)u16(0o700)) != .OK {
			if posix.errno() != .EEXIST {
				return -1, fmt.aprintf("failed to create destination directory '%s'", plan.extract_base_dir, allocator = allocator), false
			}
		}
		fd := posix.openat(pfd, cleaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd < 0 {
			return -1, fmt.aprintf("failed to open destination directory '%s'", plan.extract_base_dir, allocator = allocator), false
		}
		return fd, "", true
	}

	// Copy directory into existing extract_base_dir/rebase_name
	cbuf: [256]u8
	crebase, cok := cp_component_to_cstr(&cbuf, plan.rebase_name)
	if !cok {
		return -1, fmt.aprintf("unsafe destination directory name '%s'", plan.rebase_name, allocator = allocator), false
	}
	cbase := strings.clone_to_cstring(plan.extract_base_dir, allocator)
	defer delete(cbase, allocator)
	bfd := posix.open(cbase, {.DIRECTORY, .CLOEXEC})
	if bfd < 0 {
		return -1, fmt.aprintf("failed to open destination directory '%s'", plan.extract_base_dir, allocator = allocator), false
	}
	defer posix.close(bfd)
	fd := posix.openat(bfd, crebase, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		if posix.errno() != .ENOENT {
			return -1, fmt.aprintf("refusing to traverse non-directory or symlink '%s'", plan.rebase_name, allocator = allocator), false
		}
		if posix.mkdirat(bfd, crebase, transmute(posix.mode_t)u16(0o700)) != .OK {
			if posix.errno() != .EEXIST {
				return -1, fmt.aprintf("failed to create destination directory '%s'", plan.rebase_name, allocator = allocator), false
			}
		}
		fd = posix.openat(bfd, crebase, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd < 0 {
			return -1, fmt.aprintf("failed to open destination directory '%s'", plan.rebase_name, allocator = allocator), false
		}
	}
	return fd, "", true
}

@(private = "file")
Cp_Host_Inode_Key :: struct {
	dev: u64,
	ino: u64,
}

@(private)
Cp_Deferred_Host_Dir :: struct {
	path:  string,
	mode:  u16,
	uid:   u16,
	gid:   u16,
	mtime: u32,
}

// =============================================================================
// Streaming Tar -> Host Extractor (O(1) RAM for Running Container -> Host)
// =============================================================================

@(private)
Cp_Host_Tar_Extractor :: struct {
	root_fd:          posix.FD,
	root_fd_owned:    bool,
	single_rebase:    string, // non-empty when extracting a single file/symlink with rename
	single_handled:   bool,
	update_root_meta: bool, // only chmod/utimes root_dir when newly created
	archive:          bool,
	cur_fd:           posix.FD,
	cur_path:         string,
	cur_mode:         u16,
	cur_uid:          u16,
	cur_gid:          u16,
	cur_mtime:        u32,
	deferred_dirs:    [dynamic]Cp_Deferred_Host_Dir,
	err_msg:          string,
	allocator:        mem.Allocator,
}

@(private)
cp_host_extractor_init_fd :: proc(
	ex: ^Cp_Host_Tar_Extractor,
	root_fd: posix.FD,
	take_ownership: bool,
	single_rebase: string,
	update_root_meta: bool,
	archive: bool,
	allocator := context.allocator,
) {
	ex^ = Cp_Host_Tar_Extractor{
		root_fd          = root_fd,
		root_fd_owned    = take_ownership,
		single_rebase    = single_rebase,
		update_root_meta = update_root_meta,
		archive          = archive,
		cur_fd           = -1,
		deferred_dirs    = make([dynamic]Cp_Deferred_Host_Dir, 0, 16, allocator),
		allocator        = allocator,
	}
}

@(private)
cp_host_extractor_init :: proc(
	ex: ^Cp_Host_Tar_Extractor,
	root_dir: string,
	single_rebase: string,
	update_root_meta: bool,
	archive: bool,
	allocator := context.allocator,
) -> bool {
	croot := strings.clone_to_cstring(root_dir, allocator)
	defer delete(croot, allocator)
	fd := posix.open(croot, {.DIRECTORY, .CLOEXEC})
	if fd < 0 {
		ex^ = {}
		return false
	}
	cp_host_extractor_init_fd(ex, fd, true, single_rebase, update_root_meta, archive, allocator)
	return true
}

@(private)
cp_host_extractor_destroy :: proc(ex: ^Cp_Host_Tar_Extractor) {
	if ex.cur_fd >= 0 {
		posix.close(ex.cur_fd)
		ex.cur_fd = -1
	}
	if ex.root_fd >= 0 && ex.root_fd_owned {
		posix.close(ex.root_fd)
		ex.root_fd = -1
	}
	delete(ex.cur_path, ex.allocator)
	for d in ex.deferred_dirs {
		delete(d.path, ex.allocator)
	}
	delete(ex.deferred_dirs)
	delete(ex.err_msg, ex.allocator)
	ex^ = {}
}

// Resolves a tar leaf entry to (parent_fd, leaf_name) strictly anchored inside ex.root_fd.
@(private = "file")
cp_host_extractor_open_leaf_parent :: proc(
	ex: ^Cp_Host_Tar_Extractor,
	tar_path: string,
	parts_buf: ^[dynamic]string,
) -> (parent_fd: posix.FD, parent_owned: bool, leaf: string, skip: bool, ok: bool) {
	if len(ex.single_rebase) > 0 {
		if ex.single_handled {
			return -1, false, "", true, true
		}
		if !cp_is_valid_component(ex.single_rebase) {
			ex.err_msg = fmt.aprintf("unsafe destination filename '%s'", ex.single_rebase, allocator = ex.allocator)
			return -1, false, "", false, false
		}
		ex.single_handled = true
		return ex.root_fd, false, ex.single_rebase, false, true
	}
	if !cp_parse_tar_rel_components(tar_path, parts_buf) {
		ex.err_msg = fmt.aprintf("unsafe archive path '%s'", tar_path, allocator = ex.allocator)
		return -1, false, "", false, false
	}
	if len(parts_buf^) == 0 {
		return -1, false, "", true, true
	}
	pfd, powned, pok := cp_dirfd_walk_or_mkdir(ex.root_fd, parts_buf[:len(parts_buf^) - 1])
	if !pok {
		ex.err_msg = fmt.aprintf("refusing to traverse unsafe or non-directory parent for '%s'", tar_path, allocator = ex.allocator)
		return -1, false, "", false, false
	}
	return pfd, powned, parts_buf[len(parts_buf^) - 1], false, true
}

@(private)
cp_host_ex_on_dir :: proc(ctx: rawptr, path: string, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool {
	ex := (^Cp_Host_Tar_Extractor)(ctx)
	if len(ex.single_rebase) > 0 {
		ex.err_msg = strings.clone("unexpected directory entry when extracting single file", ex.allocator)
		return false
	}
	parts := make([dynamic]string, 0, 16, ex.allocator)
	defer delete(parts)
	if !cp_parse_tar_rel_components(path, &parts) {
		ex.err_msg = fmt.aprintf("unsafe archive directory path '%s'", path, allocator = ex.allocator)
		return false
	}

	safe_final_mode := (mode & 0o0777) if mode != 0 else u16(0o755)
	if len(parts) == 0 {
		if !ex.update_root_meta {
			return true
		}
		append(&ex.deferred_dirs, Cp_Deferred_Host_Dir{
			path  = "",
			mode  = safe_final_mode,
			uid   = uid,
			gid   = gid,
			mtime = mtime,
		})
		return true
	}

	pfd, powned, pok := cp_dirfd_walk_or_mkdir(ex.root_fd, parts[:len(parts) - 1])
	if !pok {
		ex.err_msg = fmt.aprintf("refusing to traverse unsafe or non-directory parent for '%s'", path, allocator = ex.allocator)
		return false
	}
	defer if powned do posix.close(pfd)

	leaf := parts[len(parts) - 1]
	cbuf: [256]u8
	cleaf, cok := cp_component_to_cstr(&cbuf, leaf)
	if !cok {
		ex.err_msg = fmt.aprintf("unsafe archive directory component '%s'", leaf, allocator = ex.allocator)
		return false
	}

	dfd := posix.openat(pfd, cleaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dfd >= 0 {
		posix.close(dfd)
	} else {
		if posix.errno() != .ENOENT {
			ex.err_msg = fmt.aprintf("refusing to overwrite or traverse symlink/non-directory '%s'", path, allocator = ex.allocator)
			return false
		}
		// Create with owner rwx so nested files can be extracted even into 0555 dirs.
		eff_mode := (mode & 0o0777) | 0o700
		if posix.mkdirat(pfd, cleaf, transmute(posix.mode_t)eff_mode) != .OK {
			if posix.errno() != .EEXIST {
				ex.err_msg = fmt.aprintf("failed to create directory '%s'", path, allocator = ex.allocator)
				return false
			}
		}
		vfd := posix.openat(pfd, cleaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if vfd < 0 {
			ex.err_msg = fmt.aprintf("refusing to traverse symlink/non-directory '%s'", path, allocator = ex.allocator)
			return false
		}
		posix.close(vfd)
	}

	rel := strings.join(parts[:], "/", ex.allocator)
	append(&ex.deferred_dirs, Cp_Deferred_Host_Dir{
		path  = rel,
		mode  = safe_final_mode,
		uid   = uid,
		gid   = gid,
		mtime = mtime,
	})
	return true
}

@(private)
cp_host_ex_on_symlink :: proc(ctx: rawptr, path: string, target: string, uid: u16, gid: u16, mtime: u32) -> bool {
	ex := (^Cp_Host_Tar_Extractor)(ctx)
	if cp_string_has_nul(target) {
		ex.err_msg = strings.clone("unsafe symlink target containing NUL byte", ex.allocator)
		return false
	}
	parts := make([dynamic]string, 0, 16, ex.allocator)
	defer delete(parts)
	pfd, powned, leaf, skip, ok := cp_host_extractor_open_leaf_parent(ex, path, &parts)
	if !ok {
		return false
	}
	if skip {
		return true
	}
	defer if powned do posix.close(pfd)

	cbuf: [256]u8
	cleaf, cok := cp_component_to_cstr(&cbuf, leaf)
	if !cok {
		ex.err_msg = fmt.aprintf("unsafe symlink name '%s'", leaf, allocator = ex.allocator)
		return false
	}
	ctgt := strings.clone_to_cstring(target, ex.allocator)
	defer delete(ctgt, ex.allocator)

	_ = posix.unlinkat(pfd, cleaf, {})
	if posix.symlinkat(ctgt, pfd, cleaf) != .OK {
		ex.err_msg = fmt.aprintf("failed to create symlink '%s'", path, allocator = ex.allocator)
		return false
	}
	cp_apply_symlink_meta_at(pfd, cleaf, uid, gid, mtime, ex.archive)
	return true
}

@(private)
cp_host_ex_on_hardlink :: proc(ctx: rawptr, path: string, target: string) -> bool {
	ex := (^Cp_Host_Tar_Extractor)(ctx)
	if len(ex.single_rebase) > 0 {
		ex.err_msg = strings.clone("unexpected hardlink entry when extracting single file", ex.allocator)
		return false
	}
	tparts := make([dynamic]string, 0, 16, ex.allocator)
	defer delete(tparts)
	if !cp_parse_tar_rel_components(target, &tparts) || len(tparts) == 0 {
		ex.err_msg = fmt.aprintf("unsafe hardlink target '%s'", target, allocator = ex.allocator)
		return false
	}

	tpfd, tpowned, tpok := cp_dirfd_walk_existing(ex.root_fd, tparts[:len(tparts) - 1])
	if !tpok {
		ex.err_msg = fmt.aprintf("unsafe or missing hardlink target parent '%s'", target, allocator = ex.allocator)
		return false
	}
	defer if tpowned do posix.close(tpfd)

	tbuf: [256]u8
	ctleaf, tcok := cp_component_to_cstr(&tbuf, tparts[len(tparts) - 1])
	if !tcok {
		ex.err_msg = fmt.aprintf("unsafe hardlink target component '%s'", target, allocator = ex.allocator)
		return false
	}
	tst: posix.stat_t
	if posix.fstatat(tpfd, ctleaf, &tst, {.SYMLINK_NOFOLLOW}) != .OK || !posix.S_ISREG(tst.st_mode) {
		ex.err_msg = fmt.aprintf("hardlink target '%s' is not an extracted regular file", target, allocator = ex.allocator)
		return false
	}

	dparts := make([dynamic]string, 0, 16, ex.allocator)
	defer delete(dparts)
	dpfd, dpowned, dleaf, skip, ok := cp_host_extractor_open_leaf_parent(ex, path, &dparts)
	if !ok {
		return false
	}
	if skip {
		return true
	}
	defer if dpowned do posix.close(dpfd)

	dbuf: [256]u8
	cdleaf, dcok := cp_component_to_cstr(&dbuf, dleaf)
	if !dcok {
		ex.err_msg = fmt.aprintf("unsafe hardlink destination '%s'", path, allocator = ex.allocator)
		return false
	}
	_ = posix.unlinkat(dpfd, cdleaf, {})
	if posix.linkat(tpfd, ctleaf, dpfd, cdleaf, {}) != .OK {
		ex.err_msg = fmt.aprintf("failed to create hardlink '%s' -> '%s'", path, target, allocator = ex.allocator)
		return false
	}
	return true
}

@(private)
cp_host_ex_on_file_begin :: proc(ctx: rawptr, path: string, size: u64, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool {
	_ = size
	ex := (^Cp_Host_Tar_Extractor)(ctx)
	if ex.cur_fd >= 0 {
		posix.close(ex.cur_fd)
		ex.cur_fd = -1
	}
	parts := make([dynamic]string, 0, 16, ex.allocator)
	defer delete(parts)
	pfd, powned, leaf, skip, ok := cp_host_extractor_open_leaf_parent(ex, path, &parts)
	if !ok {
		return false
	}
	if skip {
		ex.cur_fd = -1
		return true
	}
	defer if powned do posix.close(pfd)

	cbuf: [256]u8
	cleaf, cok := cp_component_to_cstr(&cbuf, leaf)
	if !cok {
		ex.err_msg = fmt.aprintf("unsafe archive filename '%s'", path, allocator = ex.allocator)
		return false
	}
	_ = posix.unlinkat(pfd, cleaf, {})
	fd := posix.openat(pfd, cleaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		ex.err_msg = fmt.aprintf("failed to create host file '%s'", path, allocator = ex.allocator)
		return false
	}
	delete(ex.cur_path, ex.allocator)
	ex.cur_fd = fd
	ex.cur_path = strings.clone(path, ex.allocator)
	ex.cur_mode = mode & 0o0777
	ex.cur_uid = uid
	ex.cur_gid = gid
	ex.cur_mtime = mtime
	return true
}

@(private)
cp_host_ex_on_file_chunk :: proc(ctx: rawptr, data: []u8) -> bool {
	ex := (^Cp_Host_Tar_Extractor)(ctx)
	if ex.cur_fd < 0 || len(data) == 0 {
		return true
	}
	if !cp_write_all_fd(ex.cur_fd, data) {
		ex.err_msg = fmt.aprintf("failed writing host file '%s'", ex.cur_path, allocator = ex.allocator)
		return false
	}
	return true
}

@(private)
cp_host_ex_on_file_end :: proc(ctx: rawptr) -> bool {
	ex := (^Cp_Host_Tar_Extractor)(ctx)
	if ex.cur_fd >= 0 {
		cp_apply_fd_meta(ex.cur_fd, ex.cur_mode, ex.cur_uid, ex.cur_gid, ex.cur_mtime, ex.archive)
		posix.close(ex.cur_fd)
		ex.cur_fd = -1
	}
	if len(ex.cur_path) > 0 {
		delete(ex.cur_path, ex.allocator)
		ex.cur_path = ""
	}
	return true
}

@(private)
cp_host_extractor_finish :: proc(ex: ^Cp_Host_Tar_Extractor) {
	if ex.cur_fd >= 0 {
		_ = cp_host_ex_on_file_end(ex)
	}
	cp_apply_deferred_host_dirs(ex.root_fd, ex.deferred_dirs[:], ex.archive, ex.allocator)
}

// =============================================================================
// Streaming Tar Prefix Rewriter (for `dokar cp -L running:symlink_dir -`)
// =============================================================================

@(private = "file")
Cp_Tar_Prefix_Rewriter :: struct {
	prefix:    string,
	writer:    ^ext2.Tar_Writer,
	cur_size:  u64,
	in_file:   bool,
	allocator: mem.Allocator,
}

@(private = "file")
cp_rw_join_path :: proc(rw: ^Cp_Tar_Prefix_Rewriter, raw_path: string) -> (out: string, ok: bool) {
	rel, rok := cp_sanitize_tar_rel_path(raw_path, rw.allocator)
	if !rok {
		return "", false
	}
	defer delete(rel, rw.allocator)
	if len(rel) == 0 {
		return strings.clone(rw.prefix, rw.allocator), true
	}
	return fmt.aprintf("%s/%s", rw.prefix, rel, allocator = rw.allocator), true
}

@(private = "file")
cp_rw_on_dir :: proc(ctx: rawptr, path: string, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool {
	rw := (^Cp_Tar_Prefix_Rewriter)(ctx)
	p, ok := cp_rw_join_path(rw, path)
	if !ok do return false
	defer delete(p, rw.allocator)
	ext2.tar_writer_add_dir(rw.writer, p, mode, uid, gid, mtime)
	return !rw.writer.had_error
}

@(private = "file")
cp_rw_on_symlink :: proc(ctx: rawptr, path: string, target: string, uid: u16, gid: u16, mtime: u32) -> bool {
	rw := (^Cp_Tar_Prefix_Rewriter)(ctx)
	p, ok := cp_rw_join_path(rw, path)
	if !ok do return false
	defer delete(p, rw.allocator)
	ext2.tar_writer_add_symlink(rw.writer, p, target, uid, gid, mtime)
	return !rw.writer.had_error
}

@(private = "file")
cp_rw_on_hardlink :: proc(ctx: rawptr, path: string, target: string) -> bool {
	rw := (^Cp_Tar_Prefix_Rewriter)(ctx)
	p, ok1 := cp_rw_join_path(rw, path)
	if !ok1 do return false
	defer delete(p, rw.allocator)
	t, ok2 := cp_rw_join_path(rw, target)
	if !ok2 do return false
	defer delete(t, rw.allocator)
	ext2.tar_writer_add_hardlink(rw.writer, p, t)
	return !rw.writer.had_error
}

@(private = "file")
cp_rw_on_file_begin :: proc(ctx: rawptr, path: string, size: u64, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool {
	rw := (^Cp_Tar_Prefix_Rewriter)(ctx)
	p, ok := cp_rw_join_path(rw, path)
	if !ok do return false
	defer delete(p, rw.allocator)
	ext2.tar_writer_begin_file(rw.writer, p, size, mode, uid, gid, mtime)
	rw.cur_size = size
	rw.in_file = true
	return !rw.writer.had_error
}

@(private = "file")
cp_rw_on_file_chunk :: proc(ctx: rawptr, data: []u8) -> bool {
	rw := (^Cp_Tar_Prefix_Rewriter)(ctx)
	ext2.tar_writer_write_file_chunk(rw.writer, data)
	return !rw.writer.had_error
}

@(private = "file")
cp_rw_on_file_end :: proc(ctx: rawptr) -> bool {
	rw := (^Cp_Tar_Prefix_Rewriter)(ctx)
	if rw.in_file {
		ext2.tar_writer_end_file(rw.writer, rw.cur_size)
		rw.in_file = false
		rw.cur_size = 0
	}
	return !rw.writer.had_error
}

// =============================================================================
// Host -> Tar Streaming Emitter (O(1) RAM for Host -> Running Container)
// =============================================================================

@(private = "file")
cp_stream_host_file_to_tar :: proc(
	w: ^ext2.Tar_Writer,
	host_path: string,
	tar_path: string,
	st: posix.stat_t,
	archive: bool,
	hardlinks: ^map[Cp_Host_Inode_Key]string,
	allocator: mem.Allocator,
) -> bool {
	if st.st_nlink > 1 {
		key := Cp_Host_Inode_Key{dev = u64(st.st_dev), ino = u64(st.st_ino)}
		if first, seen := hardlinks[key]; seen {
			ext2.tar_writer_add_hardlink(w, tar_path, first)
			return !w.had_error
		}
		hardlinks[key] = strings.clone(tar_path, allocator)
	}

	mode := u16(transmute(u16)st.st_mode) & 0o7777
	uid := u16(st.st_uid & 0xFFFF) if archive else u16(0)
	gid := u16(st.st_gid & 0xFFFF) if archive else u16(0)
	mtime := u32(max(st.st_mtim.tv_sec, 0))
	size := u64(max(st.st_size, 0))

	cpath := strings.clone_to_cstring(host_path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)

	ext2.tar_writer_begin_file(w, tar_path, size, mode, uid, gid, mtime)
	if w.had_error {
		return false
	}

	buf: [CP_STREAM_CHUNK_SIZE]u8
	rem := size
	for rem > 0 {
		want := int(min(rem, u64(len(buf))))
		n := posix.read(fd, &buf[0], c.size_t(want))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			// File shrank concurrently; pad remaining bytes with zeros to keep tar framing valid.
			zeros: [4096]u8
			for rem > 0 {
				z := int(min(rem, u64(len(zeros))))
				ext2.tar_writer_write_file_chunk(w, zeros[:z])
				if w.had_error do return false
				rem -= u64(z)
			}
			break
		}
		ext2.tar_writer_write_file_chunk(w, buf[:int(n)])
		if w.had_error {
			return false
		}
		rem -= u64(n)
	}
	ext2.tar_writer_end_file(w, size)
	return !w.had_error
}

@(private = "file")
cp_stream_host_dir_recursive_to_tar :: proc(
	w: ^ext2.Tar_Writer,
	host_dir: string,
	tar_prefix: string,
	archive: bool,
	hardlinks: ^map[Cp_Host_Inode_Key]string,
	allocator: mem.Allocator,
) -> bool {
	entries, derr := os.read_all_directory_by_path(host_dir, allocator)
	if derr != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for fi in entries {
		child_host := join_dir_file(host_dir, fi.name, allocator)
		child_tar := fmt.aprintf("%s/%s", tar_prefix, fi.name, allocator = allocator) if len(tar_prefix) > 0 else strings.clone(fi.name, allocator)
		defer delete(child_host, allocator)
		defer delete(child_tar, allocator)

		ch_c := strings.clone_to_cstring(child_host, allocator)
		st: posix.stat_t
		sok := posix.lstat(ch_c, &st) == .OK
		if !sok {
			delete(ch_c, allocator)
			continue
		}

		mode := u16(transmute(u16)st.st_mode) & 0o7777
		uid := u16(st.st_uid & 0xFFFF) if archive else u16(0)
		gid := u16(st.st_gid & 0xFFFF) if archive else u16(0)
		mtime := u32(max(st.st_mtim.tv_sec, 0))

		if posix.S_ISDIR(st.st_mode) {
			delete(ch_c, allocator)
			ext2.tar_writer_add_dir(w, child_tar, mode, uid, gid, mtime)
			if w.had_error {
				return false
			}
			if !cp_stream_host_dir_recursive_to_tar(w, child_host, child_tar, archive, hardlinks, allocator) {
				return false
			}
		} else if posix.S_ISLNK(st.st_mode) {
			lbuf: [4096]u8
			ln := posix.readlink(ch_c, &lbuf[0], len(lbuf))
			delete(ch_c, allocator)
			if ln < 0 {
				return false
			}
			ext2.tar_writer_add_symlink(w, child_tar, string(lbuf[:int(ln)]), uid, gid, mtime)
			if w.had_error {
				return false
			}
		} else if posix.S_ISREG(st.st_mode) {
			delete(ch_c, allocator)
			if !cp_stream_host_file_to_tar(w, child_host, child_tar, st, archive, hardlinks, allocator) {
				return false
			}
		} else {
			delete(ch_c, allocator)
		}
	}
	return true
}

@(private = "file")
cp_stream_host_plan_to_tar :: proc(
	w: ^ext2.Tar_Writer,
	plan: Cp_Plan,
	archive: bool,
	allocator := context.allocator,
) -> bool {
	hardlinks := make(map[Cp_Host_Inode_Key]string, 16, allocator)
	defer {
		for _, v in hardlinks {
			delete(v, allocator)
		}
		delete(hardlinks)
	}

	csrc := strings.clone_to_cstring(plan.src_clean, allocator)
	defer delete(csrc, allocator)

	st: posix.stat_t
	sok := (posix.stat(csrc, &st) == .OK) if plan.follow_src_symlink else (posix.lstat(csrc, &st) == .OK)
	if !sok {
		return false
	}

	mode := u16(transmute(u16)st.st_mode) & 0o7777
	uid := u16(st.st_uid & 0xFFFF) if archive else u16(0)
	gid := u16(st.st_gid & 0xFFFF) if archive else u16(0)
	mtime := u32(max(st.st_mtim.tv_sec, 0))

	if !plan.src_is_dir {
		if posix.S_ISLNK(st.st_mode) {
			lbuf: [4096]u8
			ln := posix.readlink(csrc, &lbuf[0], len(lbuf))
			if ln < 0 {
				return false
			}
			ext2.tar_writer_add_symlink(w, plan.rebase_name, string(lbuf[:int(ln)]), uid, gid, mtime)
			return !w.had_error
		}
		return cp_stream_host_file_to_tar(w, plan.src_clean, plan.rebase_name, st, archive, &hardlinks, allocator)
	}

	if plan.copy_contents_only {
		return cp_stream_host_dir_recursive_to_tar(w, plan.src_clean, "", archive, &hardlinks, allocator)
	}
	ext2.tar_writer_add_dir(w, plan.rebase_name, mode, uid, gid, mtime)
	if w.had_error {
		return false
	}
	return cp_stream_host_dir_recursive_to_tar(w, plan.src_clean, plan.rebase_name, archive, &hardlinks, allocator)
}

// =============================================================================
// Running Container Transfers via Multiplexed Exec Socket
// =============================================================================

@(private = "file")
cp_exec_run_capture :: proc(
	sock_path: string,
	pid: i32,
	argv: []string,
	allocator := context.allocator,
) -> (stdout_str: string, stderr_str: string, exit_code: int, ok: bool) {
	sfd, cok := exec_connect_with_retry(sock_path, pid)
	if !cok {
		return "", "", 1, false
	}
	defer posix.close(sfd)

	start_pl := make([dynamic]u8, 0, 512, allocator)
	defer delete(start_pl)
	req := vmm.Exec_Start_Request{
		use_tty    = false,
		stdin_open = false,
		has_uid    = true,
		has_gid    = true,
		uid        = 0,
		gid        = 0,
		argv       = argv,
	}
	if !vmm.exec_encode_start_payload(&start_pl, req) {
		return "", "", 1, false
	}
	tx := make([dynamic]u8, 0, len(start_pl) + vmm.EXEC_HEADER_SIZE, allocator)
	defer delete(tx)
	if !vmm.exec_encode_frame(&tx, .Start, start_pl[:]) {
		return "", "", 1, false
	}
	if !exec_write_all_fd(sfd, tx[:]) {
		return "", "", 1, false
	}

	parser: vmm.Exec_Frame_Parser
	vmm.exec_parser_init(&parser, allocator)
	defer vmm.exec_parser_destroy(&parser)

	out_buf := make([dynamic]u8, 0, 128, allocator)
	err_buf := make([dynamic]u8, 0, 128, allocator)
	defer delete(out_buf)
	defer delete(err_buf)

	rbuf: [4096]u8
	for {
		nr := posix.read(sfd, &rbuf[0], len(rbuf))
		if nr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return "", "", 1, false
		}
		if nr == 0 {
			return "", "", 1, false
		}
		for pos := 0; pos < int(nr); {
			cons, frame, st := vmm.exec_parser_feed(&parser, rbuf[pos:int(nr)])
			if cons <= 0 || st == .Protocol_Error {
				return "", "", 1, false
			}
			pos += cons
			if st != .Frame_Ready {
				continue
			}
			#partial switch frame.msg_type {
			case .Stdout:
				append(&out_buf, ..frame.payload)
			case .Stderr, .Error:
				append(&err_buf, ..frame.payload)
			case .Exit:
				ec, eok := vmm.exec_decode_exit(frame.payload)
				return strings.clone(string(out_buf[:]), allocator),
					strings.clone(string(err_buf[:]), allocator),
					int(ec) if eok else 1,
					true
			}
		}
	}
}

@(private = "file")
cp_parse_guest_stat_token :: proc(tok: string) -> Cp_Path_Kind {
	switch strings.trim_space(tok) {
	case "D":  return .Dir
	case "F":  return .File
	case "LD": return .Symlink_Dir
	case "LF": return .Symlink_File
	case "LX": return .Symlink_Dangling
	case:      return .Missing
	}
}

@(private = "file")
cp_exec_stat_guest_one :: proc(
	sock_path: string,
	pid: i32,
	guest_path: string,
	allocator := context.allocator,
) -> (kind: Cp_Path_Kind, err_msg: string, ok: bool) {
	script := `p=$1
if [ -L "$p" ]; then
  if [ -d "$p" ]; then printf 'LD\n'
  elif [ -e "$p" ]; then printf 'LF\n'
  else printf 'LX\n'; fi
elif [ -d "$p" ]; then printf 'D\n'
elif [ -e "$p" ]; then printf 'F\n'
else printf 'N\n'; fi`
	argv := []string{"/bin/sh", "-c", script, "_", guest_path}
	out_s, err_s, ec, rok := cp_exec_run_capture(sock_path, pid, argv, allocator)
	defer delete(out_s, allocator)
	defer delete(err_s, allocator)
	if !rok {
		return .Missing, strings.clone("failed to communicate with running container exec channel", allocator), false
	}
	if ec != 0 {
		msg := strings.trim_space(err_s)
		if len(msg) == 0 {
			msg = "container stat helper failed (container may lack /bin/sh)"
		}
		return .Missing, strings.clone(msg, allocator), false
	}
	return cp_parse_guest_stat_token(out_s), "", true
}

@(private = "file")
cp_exec_stat_guest_pair :: proc(
	sock_path: string,
	pid: i32,
	dst_path: string,
	parent_path: string,
	allocator := context.allocator,
) -> (dst_kind: Cp_Path_Kind, parent_kind: Cp_Path_Kind, err_msg: string, ok: bool) {
	script := `stat_one() {
  p=$1
  if [ -L "$p" ]; then
    if [ -d "$p" ]; then printf 'LD'
    elif [ -e "$p" ]; then printf 'LF'
    else printf 'LX'; fi
  elif [ -d "$p" ]; then printf 'D'
  elif [ -e "$p" ]; then printf 'F'
  else printf 'N'; fi
}
stat_one "$1"; printf ' '; stat_one "$2"; printf '\n'`
	argv := []string{"/bin/sh", "-c", script, "_", dst_path, parent_path}
	out_s, err_s, ec, rok := cp_exec_run_capture(sock_path, pid, argv, allocator)
	defer delete(out_s, allocator)
	defer delete(err_s, allocator)
	if !rok {
		return .Missing, .Missing, strings.clone("failed to communicate with running container exec channel", allocator), false
	}
	if ec != 0 {
		msg := strings.trim_space(err_s)
		if len(msg) == 0 {
			msg = "container stat helper failed (container may lack /bin/sh)"
		}
		return .Missing, .Missing, strings.clone(msg, allocator), false
	}
	trimmed := strings.trim_space(out_s)
	sp := strings.index_byte(trimmed, ' ')
	if sp < 0 {
		return .Missing, .Missing, strings.clone("unexpected stat output from container", allocator), false
	}
	return cp_parse_guest_stat_token(trimmed[:sp]), cp_parse_guest_stat_token(trimmed[sp + 1:]), "", true
}

// ACK-paced host -> guest exec stdin sender.
// Sends at most CP_STREAM_CHUNK_SIZE (32 KiB) per round-trip (`<len>\n` + raw bytes)
// and waits for a 1-byte '.' ACK on guest stdout, guaranteeing zero drops in guest/exec.odin's
// non-blocking stdin pipe buffer even for multi-MB binary files.
@(private = "file")
Cp_Exec_Paced_Sender :: struct {
	sfd:          posix.FD,
	parser:       vmm.Exec_Frame_Parser,
	tx_frame:     [dynamic]u8,
	pending_buf:  [CP_STREAM_CHUNK_SIZE]u8,
	pending_len:  int,
	guest_exited: bool,
	guest_code:   int,
	failed:       bool,
	err_msg:      string,
	stderr_fd:    posix.FD,
	allocator:    mem.Allocator,
}

@(private = "file")
cp_paced_sender_init :: proc(ps: ^Cp_Exec_Paced_Sender, sfd: posix.FD, stderr_fd: posix.FD, allocator := context.allocator) {
	ps^ = Cp_Exec_Paced_Sender{
		sfd       = sfd,
		tx_frame  = make([dynamic]u8, 0, CP_STREAM_CHUNK_SIZE + 64, allocator),
		stderr_fd = stderr_fd,
		allocator = allocator,
	}
	vmm.exec_parser_init(&ps.parser, allocator)
}

@(private = "file")
cp_paced_sender_destroy :: proc(ps: ^Cp_Exec_Paced_Sender) {
	vmm.exec_parser_destroy(&ps.parser)
	delete(ps.tx_frame)
	delete(ps.err_msg, ps.allocator)
	ps^ = {}
}

@(private = "file")
cp_paced_send_stdin_raw :: proc(ps: ^Cp_Exec_Paced_Sender, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		take := min(len(data) - off, 16384)
		clear(&ps.tx_frame)
		if !vmm.exec_encode_frame(&ps.tx_frame, .Stdin, data[off : off + take]) {
			return false
		}
		if !exec_write_all_fd(ps.sfd, ps.tx_frame[:]) {
			return false
		}
		off += take
	}
	return true
}

@(private = "file")
cp_paced_wait_ack :: proc(ps: ^Cp_Exec_Paced_Sender) -> bool {
	rbuf: [4096]u8
	for {
		nr := posix.read(ps.sfd, &rbuf[0], len(rbuf))
		if nr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			ps.failed = true
			return false
		}
		if nr == 0 {
			ps.failed = true
			return false
		}
		got_ack := false
		for pos := 0; pos < int(nr); {
			cons, frame, st := vmm.exec_parser_feed(&ps.parser, rbuf[pos:int(nr)])
			if cons <= 0 || st == .Protocol_Error {
				ps.failed = true
				return false
			}
			pos += cons
			if st != .Frame_Ready {
				continue
			}
			#partial switch frame.msg_type {
			case .Stdout:
				if len(frame.payload) > 0 {
					got_ack = true
				}
			case .Stderr:
				if len(frame.payload) > 0 && ps.stderr_fd >= 0 {
					_ = cp_write_all_fd(ps.stderr_fd, frame.payload)
				}
			case .Error:
				if len(frame.payload) > 0 {
					delete(ps.err_msg, ps.allocator)
					ps.err_msg = strings.clone(string(frame.payload), ps.allocator)
				}
			case .Exit:
				ec, eok := vmm.exec_decode_exit(frame.payload)
				ps.guest_exited = true
				ps.guest_code = int(ec) if eok else 1
				ps.failed = true
				return false
			}
		}
		if got_ack {
			return true
		}
	}
}

@(private = "file")
cp_paced_send_chunk :: proc(ps: ^Cp_Exec_Paced_Sender, data: []u8) -> bool {
	if ps.failed || len(data) == 0 {
		return !ps.failed
	}
	off := 0
	for off < len(data) {
		take := min(len(data) - off, CP_STREAM_CHUNK_SIZE)
		hdr_buf: [32]u8
		hdr := fmt.bprintf(hdr_buf[:], "%d\n", take)
		if !cp_paced_send_stdin_raw(ps, transmute([]u8)hdr) {
			ps.failed = true
			return false
		}
		if !cp_paced_send_stdin_raw(ps, data[off : off + take]) {
			ps.failed = true
			return false
		}
		if !cp_paced_wait_ack(ps) {
			return false
		}
		off += take
	}
	return true
}

@(private = "file")
cp_paced_flush :: proc(ps: ^Cp_Exec_Paced_Sender) -> bool {
	if ps.pending_len == 0 {
		return !ps.failed
	}
	n := ps.pending_len
	ps.pending_len = 0
	return cp_paced_send_chunk(ps, ps.pending_buf[:n])
}

@(private = "file")
cp_paced_tar_sink :: proc(user_data: rawptr, data: []u8) -> bool {
	ps := (^Cp_Exec_Paced_Sender)(user_data)
	if ps.failed {
		return false
	}
	off := 0
	for off < len(data) {
		room := len(ps.pending_buf) - ps.pending_len
		take := min(room, len(data) - off)
		copy(ps.pending_buf[ps.pending_len : ps.pending_len + take], data[off : off + take])
		ps.pending_len += take
		off += take
		if ps.pending_len == len(ps.pending_buf) {
			if !cp_paced_flush(ps) {
				return false
			}
		}
	}
	return true
}

@(private = "file")
cp_paced_finish_and_wait_exit :: proc(ps: ^Cp_Exec_Paced_Sender) -> int {
	if !ps.guest_exited && !ps.failed {
		_ = cp_paced_send_stdin_raw(ps, transmute([]u8)string("0\n"))
		clear(&ps.tx_frame)
		if vmm.exec_encode_frame(&ps.tx_frame, .Stdin_EOF, nil) {
			_ = exec_write_all_fd(ps.sfd, ps.tx_frame[:])
		}
	}
	if ps.guest_exited {
		return ps.guest_code
	}
	rbuf: [4096]u8
	for {
		nr := posix.read(ps.sfd, &rbuf[0], len(rbuf))
		if nr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return 1
		}
		if nr == 0 {
			return 1
		}
		for pos := 0; pos < int(nr); {
			cons, frame, st := vmm.exec_parser_feed(&ps.parser, rbuf[pos:int(nr)])
			if cons <= 0 || st == .Protocol_Error {
				return 1
			}
			pos += cons
			if st != .Frame_Ready {
				continue
			}
			#partial switch frame.msg_type {
			case .Stderr:
				if len(frame.payload) > 0 && ps.stderr_fd >= 0 {
					_ = cp_write_all_fd(ps.stderr_fd, frame.payload)
				}
			case .Error:
				if len(frame.payload) > 0 {
					fmt.eprintf("error: %s\n", string(frame.payload))
				}
			case .Exit:
				ec, eok := vmm.exec_decode_exit(frame.payload)
				return int(ec) if eok else 1
			}
		}
	}
}

@(private = "file")
cp_fd_tar_sink :: proc(user_data: rawptr, data: []u8) -> bool {
	fd := (^posix.FD)(user_data)^
	return cp_write_all_fd(fd, data)
}

@(private)
cp_build_running_from_argv :: proc(
	plan: Cp_Plan,
	to_stdout: bool,
	argv_storage: ^[6]string,
) -> (argv: []string, use_prefix_rewrite: bool) {
	parent_dir := cp_dirname(plan.src_clean)
	base_name := cp_basename(plan.src_clean)
	if to_stdout {
		if plan.src_is_dir {
			if plan.copy_contents_only {
				argv_storage^ = {"/bin/sh", "-c", `cd -- "$1" && tar -cf - .`, "_", plan.src_clean, ""}
				return argv_storage[:5], false
			} else if plan.follow_src_symlink {
				// Follow top-level symlink via `cd` while preserving nested symlinks; rewrite prefix to rebase_name.
				argv_storage^ = {"/bin/sh", "-c", `cd -- "$1" && tar -cf - .`, "_", plan.src_clean, ""}
				return argv_storage[:5], true
			} else {
				argv_storage^ = {"/bin/sh", "-c", `tar -cf - -C "$1" -- "$2"`, "_", parent_dir, base_name}
				return argv_storage[:6], false
			}
		}
		if plan.follow_src_symlink {
			argv_storage^ = {"/bin/sh", "-c", `tar -chf - -C "$1" -- "$2"`, "_", parent_dir, base_name}
		} else {
			argv_storage^ = {"/bin/sh", "-c", `tar -cf - -C "$1" -- "$2"`, "_", parent_dir, base_name}
		}
		return argv_storage[:6], false
	}

	if plan.src_is_dir {
		argv_storage^ = {"/bin/sh", "-c", `cd -- "$1" && tar -cf - .`, "_", plan.src_clean, ""}
		return argv_storage[:5], false
	}
	if plan.follow_src_symlink {
		argv_storage^ = {"/bin/sh", "-c", `tar -chf - -C "$1" -- "$2"`, "_", parent_dir, base_name}
	} else {
		argv_storage^ = {"/bin/sh", "-c", `tar -cf - -C "$1" -- "$2"`, "_", parent_dir, base_name}
	}
	return argv_storage[:6], false
}

// Live `CONTAINER:SRC -> HOST:DEST` (or `-`) over the running container's exec socket.
@(private = "file")
cp_running_from_container :: proc(
	opts: Cp_CLI_Options,
	rec: Container_Record,
	sock_path: string,
	stdout_fd: posix.FD,
	stderr_fd: posix.FD,
	allocator := context.allocator,
) -> int {
	cpath_raw := resolve_container_cp_path(opts.container_path, rec.workdir, allocator)
	defer delete(cpath_raw, allocator)

	src_clean_for_stat := cp_clean_path(cpath_raw, allocator)
	defer delete(src_clean_for_stat, allocator)

	src_kind, stat_err, sok := cp_exec_stat_guest_one(sock_path, rec.pid, src_clean_for_stat, allocator)
	defer delete(stat_err, allocator)
	if !sok {
		fmt.eprintf("error: %s\n", stat_err)
		return 1
	}

	dst_kind := Cp_Path_Kind.Stdio
	dst_parent_kind := Cp_Path_Kind.Dir
	if opts.host_path != "-" {
		dst_clean_tmp := cp_clean_path(opts.host_path, allocator)
		dst_kind = cp_stat_host_path(dst_clean_tmp, allocator)
		dst_parent_kind = cp_stat_host_path(cp_dirname(dst_clean_tmp), allocator)
		delete(dst_clean_tmp, allocator)
	}

	plan, pok := plan_cp_operation(cpath_raw, opts.host_path, src_kind, dst_kind, dst_parent_kind, opts.follow_link, allocator)
	defer destroy_cp_plan(&plan, allocator)
	if !pok {
		fmt.eprintf("error: %s\n", plan.err_msg)
		return 1
	}

	// Build guest tar producer command.
	argv_storage: [6]string
	argv, use_prefix_rewrite := cp_build_running_from_argv(plan, opts.host_path == "-", &argv_storage)

	sfd, cok := exec_connect_with_retry(sock_path, rec.pid)
	if !cok {
		fmt.eprintf("error: failed to connect to exec channel for container '%s'\n", opts.container)
		return 1
	}
	defer posix.close(sfd)

	start_pl := make([dynamic]u8, 0, 512, allocator)
	defer delete(start_pl)
	req := vmm.Exec_Start_Request{
		use_tty    = false,
		stdin_open = false,
		has_uid    = true,
		has_gid    = true,
		uid        = 0,
		gid        = 0,
		argv       = argv,
	}
	if !vmm.exec_encode_start_payload(&start_pl, req) {
		fmt.eprintln("error: cp exec request exceeds protocol limits")
		return 1
	}
	tx := make([dynamic]u8, 0, len(start_pl) + vmm.EXEC_HEADER_SIZE, allocator)
	defer delete(tx)
	if !vmm.exec_encode_frame(&tx, .Start, start_pl[:]) || !exec_write_all_fd(sfd, tx[:]) {
		fmt.eprintln("error: failed to send cp exec request to container")
		return 1
	}

	// Prepare output consumer (raw stdout, prefix-rewritten stdout, or host tar extractor).
	host_ex: Cp_Host_Tar_Extractor
	has_host_ex := false
	defer if has_host_ex do cp_host_extractor_destroy(&host_ex)

	rw_writer: ext2.Tar_Writer
	rw_ctx: Cp_Tar_Prefix_Rewriter
	has_rw := false
	defer if has_rw do ext2.tar_writer_destroy(&rw_writer)

	tar_parser: ext2.Tar_Stream_Parser
	use_tar_parser := false
	defer if use_tar_parser do ext2.tar_stream_destroy(&tar_parser)

	out_fd_copy := stdout_fd

	if opts.host_path != "-" {
		root_fd, rerr, rok := cp_open_extract_root_dirfd(plan, allocator)
		defer delete(rerr, allocator)
		if !rok {
			fmt.eprintf("error: %s\n", rerr)
			return 1
		}
		if plan.src_is_dir {
			update_root := plan.create_dst_dir || !plan.copy_contents_only
			cp_host_extractor_init_fd(&host_ex, root_fd, true, "", update_root, opts.archive, allocator)
		} else {
			cp_host_extractor_init_fd(&host_ex, root_fd, true, plan.rebase_name, false, opts.archive, allocator)
		}
		has_host_ex = true
		ext2.tar_stream_init(&tar_parser, ext2.Tar_Stream_Callbacks{
			ctx           = &host_ex,
			on_dir        = cp_host_ex_on_dir,
			on_symlink    = cp_host_ex_on_symlink,
			on_hardlink   = cp_host_ex_on_hardlink,
			on_file_begin = cp_host_ex_on_file_begin,
			on_file_chunk = cp_host_ex_on_file_chunk,
			on_file_end   = cp_host_ex_on_file_end,
		}, allocator)
		use_tar_parser = true
	} else if use_prefix_rewrite {
		ext2.tar_writer_init_sink(&rw_writer, cp_fd_tar_sink, &out_fd_copy, allocator)
		has_rw = true
		rw_ctx = Cp_Tar_Prefix_Rewriter{
			prefix    = plan.rebase_name,
			writer    = &rw_writer,
			allocator = allocator,
		}
		ext2.tar_stream_init(&tar_parser, ext2.Tar_Stream_Callbacks{
			ctx           = &rw_ctx,
			on_dir        = cp_rw_on_dir,
			on_symlink    = cp_rw_on_symlink,
			on_hardlink   = cp_rw_on_hardlink,
			on_file_begin = cp_rw_on_file_begin,
			on_file_chunk = cp_rw_on_file_chunk,
			on_file_end   = cp_rw_on_file_end,
		}, allocator)
		use_tar_parser = true
	}

	exec_parser: vmm.Exec_Frame_Parser
	vmm.exec_parser_init(&exec_parser, allocator)
	defer vmm.exec_parser_destroy(&exec_parser)

	rbuf: [64 * 1024]u8
	stream_failed := false
	exit_code := 1
	got_exit := false

	for !got_exit {
		nr := posix.read(sfd, &rbuf[0], len(rbuf))
		if nr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			fmt.eprintln("error: lost connection to container exec channel")
			return 1
		}
		if nr == 0 {
			fmt.eprintln("error: container exec channel closed unexpectedly")
			return 1
		}
		for pos := 0; pos < int(nr); {
			cons, frame, st := vmm.exec_parser_feed(&exec_parser, rbuf[pos:int(nr)])
			if cons <= 0 || st == .Protocol_Error {
				fmt.eprintln("error: malformed exec frame from container")
				return 1
			}
			pos += cons
			if st != .Frame_Ready {
				continue
			}
			#partial switch frame.msg_type {
			case .Stdout:
				if len(frame.payload) > 0 && !stream_failed {
					if use_tar_parser {
						if !ext2.tar_stream_feed(&tar_parser, frame.payload) {
							stream_failed = true
						}
					} else {
						if !cp_write_all_fd(stdout_fd, frame.payload) {
							stream_failed = true
						}
					}
				}
			case .Stderr:
				if len(frame.payload) > 0 && stderr_fd >= 0 {
					_ = cp_write_all_fd(stderr_fd, frame.payload)
				}
			case .Error:
				if len(frame.payload) > 0 {
					fmt.eprintf("error: %s\n", string(frame.payload))
				}
			case .Exit:
				ec, eok := vmm.exec_decode_exit(frame.payload)
				exit_code = int(ec) if eok else 1
				got_exit = true
			}
		}
	}

	if has_host_ex {
		cp_host_extractor_finish(&host_ex)
	}
	if has_rw && !stream_failed {
		if !ext2.tar_writer_finish_sink(&rw_writer) {
			stream_failed = true
		}
	}
	if exit_code != 0 {
		return exit_code
	}
	if stream_failed {
		if has_host_ex && len(host_ex.err_msg) > 0 {
			fmt.eprintf("error: %s\n", host_ex.err_msg)
		} else {
			fmt.eprintln("error: failed to write copied data to destination")
		}
		return 1
	}
	if use_tar_parser && !ext2.tar_stream_finish(&tar_parser) {
		fmt.eprintln("error: truncated tar stream from container")
		return 1
	}
	return 0
}

// Live `HOST:SRC` (or `-`) -> `CONTAINER:DEST` over the running container's exec socket.
@(private = "file")
cp_running_to_container :: proc(
	opts: Cp_CLI_Options,
	rec: Container_Record,
	sock_path: string,
	stdin_fd: posix.FD,
	stderr_fd: posix.FD,
	allocator := context.allocator,
) -> int {
	if rec.read_only {
		fmt.eprintf("error: cannot copy into read-only container '%s'\n", opts.container)
		return 1
	}

	cpath_raw := resolve_container_cp_path(opts.container_path, rec.workdir, allocator)
	defer delete(cpath_raw, allocator)

	dst_clean_for_stat := cp_clean_path(cpath_raw, allocator)
	defer delete(dst_clean_for_stat, allocator)
	dst_parent_for_stat := cp_dirname(dst_clean_for_stat)

	dst_kind, dst_parent_kind, stat_err, sok := cp_exec_stat_guest_pair(sock_path, rec.pid, dst_clean_for_stat, dst_parent_for_stat, allocator)
	defer delete(stat_err, allocator)
	if !sok {
		fmt.eprintf("error: %s\n", stat_err)
		return 1
	}

	src_kind := Cp_Path_Kind.Stdio
	if opts.host_path != "-" {
		src_clean_tmp := cp_clean_path(opts.host_path, allocator)
		src_kind = cp_stat_host_path(src_clean_tmp, allocator)
		delete(src_clean_tmp, allocator)
	}

	plan, pok := plan_cp_operation(opts.host_path, cpath_raw, src_kind, dst_kind, dst_parent_kind, opts.follow_link, allocator)
	defer destroy_cp_plan(&plan, allocator)
	if !pok {
		fmt.eprintf("error: %s\n", plan.err_msg)
		return 1
	}

	// Guest receiver: creates target dir if needed, cd's into extract_base_dir,
	// reads ACK-paced chunks (`<n>\n` + `<n bytes>`) via `head -c "$n"`, and pipes to `tar -x`.
	tar_flag := "-xpf" if (opts.archive || opts.host_path != "-") else "-xpof"
	RECV_SCRIPT_MKDIR :: `set -e
mkdir -- "$1"
cd -- "$1"
exec 3>&1
umask 0
{
  while IFS= read -r n; do
    [ "$n" = "0" ] && break
    head -c "$n" || exit 1
    printf . >&3
  done
} | tar "$2" -`
	RECV_SCRIPT_EXISTING :: `set -e
cd -- "$1"
exec 3>&1
umask 0
{
  while IFS= read -r n; do
    [ "$n" = "0" ] && break
    head -c "$n" || exit 1
    printf . >&3
  done
} | tar "$2" -`
	recv_script := RECV_SCRIPT_MKDIR if plan.create_dst_dir else RECV_SCRIPT_EXISTING

	argv := []string{"/bin/sh", "-c", recv_script, "_", plan.extract_base_dir, tar_flag}

	sfd, cok := exec_connect_with_retry(sock_path, rec.pid)
	if !cok {
		fmt.eprintf("error: failed to connect to exec channel for container '%s'\n", opts.container)
		return 1
	}
	defer posix.close(sfd)

	start_pl := make([dynamic]u8, 0, 1024, allocator)
	defer delete(start_pl)
	req := vmm.Exec_Start_Request{
		use_tty    = false,
		stdin_open = true,
		has_uid    = true,
		has_gid    = true,
		uid        = 0,
		gid        = 0,
		argv       = argv,
	}
	if !vmm.exec_encode_start_payload(&start_pl, req) {
		fmt.eprintln("error: cp exec request exceeds protocol limits")
		return 1
	}
	tx := make([dynamic]u8, 0, len(start_pl) + vmm.EXEC_HEADER_SIZE, allocator)
	defer delete(tx)
	if !vmm.exec_encode_frame(&tx, .Start, start_pl[:]) || !exec_write_all_fd(sfd, tx[:]) {
		fmt.eprintln("error: failed to send cp exec request to container")
		return 1
	}

	ps: Cp_Exec_Paced_Sender
	cp_paced_sender_init(&ps, sfd, stderr_fd, allocator)
	defer cp_paced_sender_destroy(&ps)

	send_ok := true
	if opts.host_path == "-" {
		buf: [CP_STREAM_CHUNK_SIZE]u8
		for {
			nr := posix.read(stdin_fd, &buf[0], len(buf))
			if nr < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				send_ok = false
				break
			}
			if nr == 0 {
				break
			}
			if !cp_paced_send_chunk(&ps, buf[:int(nr)]) {
				send_ok = false
				break
			}
		}
	} else {
		tw: ext2.Tar_Writer
		ext2.tar_writer_init_sink(&tw, cp_paced_tar_sink, &ps, allocator)
		defer ext2.tar_writer_destroy(&tw)

		if !cp_stream_host_plan_to_tar(&tw, plan, opts.archive, allocator) {
			send_ok = false
		} else if !ext2.tar_writer_finish_sink(&tw) {
			send_ok = false
		} else if !cp_paced_flush(&ps) {
			send_ok = false
		}
	}

	ec := cp_paced_finish_and_wait_exit(&ps)
	if len(ps.err_msg) > 0 {
		fmt.eprintf("error: %s\n", ps.err_msg)
	}
	if ec != 0 {
		return ec
	}
	if !send_ok {
		fmt.eprintln("error: failed to stream data into container")
		return 1
	}
	return 0
}

// =============================================================================
// Stopped Persistent Container Transfers (Direct Pure-Odin ext2 Rootfs Access)
// =============================================================================

@(private = "file")
cp_split_vfs_parts :: proc(cleaned_abs: string, parts: ^[dynamic]string) {
	clear(parts)
	rest := strings.trim(cleaned_abs, "/")
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		seg := rest
		if slash >= 0 {
			seg = rest[:slash]
			rest = rest[slash + 1:]
		} else {
			rest = ""
		}
		if len(seg) > 0 && seg != "." {
			append(parts, seg)
		}
	}
}

@(private = "file")
cp_vfs_stat_path :: proc(tree: ^ext2.VFS_Tree, cleaned_abs: string, allocator := context.allocator) -> Cp_Path_Kind {
	parts := make([dynamic]string, 0, 16, allocator)
	defer delete(parts)
	cp_split_vfs_parts(cleaned_abs, &parts)

	nid, found := ext2.vfs_lookup_parts(tree, parts[:], false)
	if !found {
		return .Missing
	}
	n := &tree.nodes[nid]
	switch n.kind {
	case .Dir:
		return .Dir
	case .File:
		return .File
	case .Symlink:
		tid, tfound := ext2.vfs_lookup_parts(tree, parts[:], true)
		if !tfound {
			return .Symlink_Dangling
		}
		if tree.nodes[tid].kind == .Dir {
			return .Symlink_Dir
		}
		return .Symlink_File
	case .Whiteout, .Free:
		return .Missing
	}
	return .Missing
}

@(private)
cp_vfs_extract_node_recursive_to_host :: proc(
	tree: ^ext2.VFS_Tree,
	node_id: u32,
	root_fd: posix.FD,
	parent_fd: posix.FD,
	name: string,
	rel_path: string,
	archive: bool,
	emitted_files: ^map[u32]string,
	deferred_dirs: ^[dynamic]Cp_Deferred_Host_Dir,
	allocator: mem.Allocator,
) -> bool {
	cbuf: [256]u8
	cname, cok := cp_component_to_cstr(&cbuf, name)
	if !cok {
		return false
	}
	n := &tree.nodes[node_id]
	switch n.kind {
	case .Whiteout, .Free:
		return true
	case .File:
		_ = posix.unlinkat(parent_fd, cname, {})

		if first_rel, seen := emitted_files[node_id]; seen {
			tparts := make([dynamic]string, 0, 16, allocator)
			defer delete(tparts)
			if cp_parse_tar_rel_components(first_rel, &tparts) && len(tparts) > 0 {
				tpfd, tpowned, tpok := cp_dirfd_walk_existing(root_fd, tparts[:len(tparts) - 1])
				if tpok {
					defer if tpowned do posix.close(tpfd)
					tbuf: [256]u8
					if ctleaf, tcok := cp_component_to_cstr(&tbuf, tparts[len(tparts) - 1]); tcok {
						tst: posix.stat_t
						if posix.fstatat(tpfd, ctleaf, &tst, {.SYMLINK_NOFOLLOW}) == .OK && posix.S_ISREG(tst.st_mode) {
							if posix.linkat(tpfd, ctleaf, parent_fd, cname, {}) == .OK {
								return true
							}
						}
					}
				}
			}
		}
		fd := posix.openat(parent_fd, cname, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 {
			return false
		}
		wok := cp_write_all_fd(fd, n.data)
		cp_apply_fd_meta(fd, n.mode, n.uid, n.gid, n.mtime, archive)
		posix.close(fd)
		if !wok {
			return false
		}
		if n.ref_count > 1 {
			emitted_files[node_id] = strings.clone(rel_path, allocator)
		}
		return true
	case .Symlink:
		if cp_string_has_nul(n.target) {
			return false
		}
		ctgt := strings.clone_to_cstring(n.target, allocator)
		defer delete(ctgt, allocator)
		_ = posix.unlinkat(parent_fd, cname, {})
		if posix.symlinkat(ctgt, parent_fd, cname) != .OK {
			return false
		}
		cp_apply_symlink_meta_at(parent_fd, cname, n.uid, n.gid, n.mtime, archive)
		return true
	case .Dir:
		dfd := posix.openat(parent_fd, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if dfd < 0 {
			if posix.errno() != .ENOENT {
				return false
			}
			eff_mode := (n.mode & 0o0777) | 0o700
			if posix.mkdirat(parent_fd, cname, transmute(posix.mode_t)eff_mode) != .OK {
				if posix.errno() != .EEXIST {
					return false
				}
			}
			dfd = posix.openat(parent_fd, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if dfd < 0 {
				return false
			}
		}
		defer posix.close(dfd)

		safe_mode := (n.mode & 0o0777) if n.mode != 0 else u16(0o755)
		append(deferred_dirs, Cp_Deferred_Host_Dir{
			path  = strings.clone(rel_path, allocator),
			mode  = safe_mode,
			uid   = n.uid,
			gid   = n.gid,
			mtime = n.mtime,
		})
		for ch in n.children {
			if !cp_is_valid_component(ch.name) {
				return false
			}
			child_rel := fmt.aprintf("%s/%s", rel_path, ch.name, allocator = allocator) if len(rel_path) > 0 else strings.clone(ch.name, allocator)
			ok := cp_vfs_extract_node_recursive_to_host(tree, ch.node_id, root_fd, dfd, ch.name, child_rel, archive, emitted_files, deferred_dirs, allocator)
			delete(child_rel, allocator)
			if !ok {
				return false
			}
		}
		return true
	}
	return true
}

@(private = "file")
cp_host_insert_dir_into_vfs :: proc(
	tree: ^ext2.VFS_Tree,
	host_dir: string,
	dst_parts: ^[dynamic]string,
	archive: bool,
	hardlinks: ^map[Cp_Host_Inode_Key][]string,
	allocator: mem.Allocator,
) -> bool {
	entries, derr := os.read_all_directory_by_path(host_dir, allocator)
	if derr != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for fi in entries {
		child_host := join_dir_file(host_dir, fi.name, allocator)
		defer delete(child_host, allocator)

		cchild := strings.clone_to_cstring(child_host, allocator)
		st: posix.stat_t
		sok := posix.lstat(cchild, &st) == .OK
		if !sok {
			delete(cchild, allocator)
			continue
		}

		append(dst_parts, fi.name)
		defer pop(dst_parts)

		mode := u16(transmute(u16)st.st_mode) & 0o7777
		uid := u16(st.st_uid & 0xFFFF) if archive else u16(0)
		gid := u16(st.st_gid & 0xFFFF) if archive else u16(0)
		mtime := u32(max(st.st_mtim.tv_sec, 0))

		if posix.S_ISDIR(st.st_mode) {
			delete(cchild, allocator)
			ext2.vfs_set_dir(tree, dst_parts[:], mode, uid, gid, mtime)
			if !cp_host_insert_dir_into_vfs(tree, child_host, dst_parts, archive, hardlinks, allocator) {
				return false
			}
		} else if posix.S_ISLNK(st.st_mode) {
			lbuf: [4096]u8
			ln := posix.readlink(cchild, &lbuf[0], len(lbuf))
			delete(cchild, allocator)
			if ln < 0 {
				return false
			}
			ext2.vfs_set_symlink(tree, dst_parts[:], string(lbuf[:int(ln)]), uid, gid, mtime)
		} else if posix.S_ISREG(st.st_mode) {
			delete(cchild, allocator)
			if st.st_nlink > 1 {
				key := Cp_Host_Inode_Key{dev = u64(st.st_dev), ino = u64(st.st_ino)}
				if prev_parts, seen := hardlinks[key]; seen {
					_ = ext2.vfs_set_hardlink(tree, dst_parts[:], prev_parts)
					continue
				}
				saved := make([]string, len(dst_parts), allocator)
				for seg, idx in dst_parts {
					saved[idx] = strings.clone(seg, allocator)
				}
				hardlinks[key] = saved
			}
			data, rerr := os.read_entire_file(child_host, allocator)
			if rerr != nil {
				return false
			}
			ext2.vfs_set_file(tree, dst_parts[:], data, mode, uid, gid, mtime)
			delete(data, allocator)
		} else {
			delete(cchild, allocator)
		}
	}
	return true
}

@(private = "file")
cp_stopped_write_vfs_atomic :: proc(tree: ^ext2.VFS_Tree, rootfs_path: string, allocator := context.allocator) -> bool {
	orig_mib := u32(4)
	if fi, serr := os.stat(rootfs_path, allocator); serr == nil {
		mib := fi.size / (1024 * 1024)
		if mib > 4 {
			orig_mib = u32(mib)
		}
		os.file_info_delete(fi, allocator)
	}

	tmp_path := fmt.aprintf("%s.cp.%d.tmp", rootfs_path, int(posix.getpid()), allocator = allocator)
	defer delete(tmp_path, allocator)

	build_opts := ext2.OCI_Build_Options{
		min_size_mib             = orig_mib,
		headroom_percent         = 25,
		skip_default_mountpoints = true,
	}
	_, ok := ext2.vfs_build_ext2_to_file(tree, tmp_path, build_opts, allocator)
	if !ok {
		_ = os.remove(tmp_path)
		return false
	}

	if os.rename(tmp_path, rootfs_path) != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}

@(private = "file")
cp_stopped_from_container :: proc(
	opts: Cp_CLI_Options,
	rec: Container_Record,
	stdout_fd: posix.FD,
	allocator := context.allocator,
) -> int {
	if rec.use_overlay {
		fmt.eprintf("error: stopped container '%s' used ephemeral overlayfs+tmpfs and has no retained persistent rootfs\n", opts.container)
		return 1
	}
	if len(rec.rootfs_path) == 0 {
		fmt.eprintf("error: stopped container '%s' has no retained persistent rootfs image\n", opts.container)
		return 1
	}
	if !os.is_file(rec.rootfs_path) {
		fmt.eprintf("error: retained rootfs image for container '%s' is missing ('%s')\n", opts.container, rec.rootfs_path)
		return 1
	}

	tree, tok := ext2.read_ext2_file_to_vfs(rec.rootfs_path, allocator)
	if !tok {
		fmt.eprintf("error: failed to read ext2 rootfs image '%s' for container '%s'\n", rec.rootfs_path, opts.container)
		return 1
	}
	defer ext2.vfs_destroy(&tree)

	cpath_raw := resolve_container_cp_path(opts.container_path, rec.workdir, allocator)
	defer delete(cpath_raw, allocator)

	src_clean_for_stat := cp_clean_path(cpath_raw, allocator)
	defer delete(src_clean_for_stat, allocator)
	src_kind := cp_vfs_stat_path(&tree, src_clean_for_stat, allocator)

	dst_kind := Cp_Path_Kind.Stdio
	dst_parent_kind := Cp_Path_Kind.Dir
	if opts.host_path != "-" {
		dst_clean_tmp := cp_clean_path(opts.host_path, allocator)
		dst_kind = cp_stat_host_path(dst_clean_tmp, allocator)
		dst_parent_kind = cp_stat_host_path(cp_dirname(dst_clean_tmp), allocator)
		delete(dst_clean_tmp, allocator)
	}

	plan, pok := plan_cp_operation(cpath_raw, opts.host_path, src_kind, dst_kind, dst_parent_kind, opts.follow_link, allocator)
	defer destroy_cp_plan(&plan, allocator)
	if !pok {
		fmt.eprintf("error: %s\n", plan.err_msg)
		return 1
	}

	src_parts := make([dynamic]string, 0, 16, allocator)
	defer delete(src_parts)
	cp_split_vfs_parts(plan.src_clean, &src_parts)

	src_nid, found := ext2.vfs_lookup_parts(&tree, src_parts[:], plan.follow_src_symlink)
	if !found {
		fmt.eprintf("error: Could not find the file %s in container %s\n", opts.container_path, opts.container)
		return 1
	}

	if opts.host_path == "-" {
		out_fd_copy := stdout_fd
		w: ext2.Tar_Writer
		ext2.tar_writer_init_sink(&w, cp_fd_tar_sink, &out_fd_copy, allocator)
		defer ext2.tar_writer_destroy(&w)

		if !ext2.vfs_emit_node_to_tar(&w, &tree, src_nid, plan.rebase_name, plan.copy_contents_only, allocator) {
			fmt.eprintln("error: failed to stream tar archive to stdout")
			return 1
		}
		if !ext2.tar_writer_finish_sink(&w) {
			fmt.eprintln("error: failed to finalize tar archive on stdout")
			return 1
		}
		return 0
	}

	emitted_files := make(map[u32]string, 16, allocator)
	defer {
		for _, v in emitted_files {
			delete(v, allocator)
		}
		delete(emitted_files)
	}
	deferred_dirs := make([dynamic]Cp_Deferred_Host_Dir, 0, 16, allocator)
	defer {
		for d in deferred_dirs {
			delete(d.path, allocator)
		}
		delete(deferred_dirs)
	}

	root_fd, rerr, rok := cp_open_extract_root_dirfd(plan, allocator)
	defer delete(rerr, allocator)
	if !rok {
		fmt.eprintf("error: %s\n", rerr)
		return 1
	}
	defer posix.close(root_fd)

	extract_ok := false
	if plan.src_is_dir {
		dir_node := &tree.nodes[src_nid]
		if plan.create_dst_dir || !plan.copy_contents_only {
			safe_root_mode := (dir_node.mode & 0o0777) if dir_node.mode != 0 else u16(0o755)
			append(&deferred_dirs, Cp_Deferred_Host_Dir{
				path  = "",
				mode  = safe_root_mode,
				uid   = dir_node.uid,
				gid   = dir_node.gid,
				mtime = dir_node.mtime,
			})
		}
		extract_ok = true
		for ch in dir_node.children {
			if !cp_is_valid_component(ch.name) {
				extract_ok = false
				break
			}
			if !cp_vfs_extract_node_recursive_to_host(&tree, ch.node_id, root_fd, root_fd, ch.name, ch.name, opts.archive, &emitted_files, &deferred_dirs, allocator) {
				extract_ok = false
				break
			}
		}
	} else {
		extract_ok = cp_vfs_extract_node_recursive_to_host(&tree, src_nid, root_fd, root_fd, plan.rebase_name, plan.rebase_name, opts.archive, &emitted_files, &deferred_dirs, allocator)
	}

	cp_apply_deferred_host_dirs(root_fd, deferred_dirs[:], opts.archive, allocator)

	if !extract_ok {
		fmt.eprintf("error: failed to copy '%s' from container '%s' to '%s'\n", opts.container_path, opts.container, opts.host_path)
		return 1
	}
	return 0
}

@(private = "file")
cp_stopped_to_container :: proc(
	opts: Cp_CLI_Options,
	rec: Container_Record,
	stdin_fd: posix.FD,
	allocator := context.allocator,
) -> int {
	if rec.read_only {
		fmt.eprintf("error: cannot copy into read-only container '%s'\n", opts.container)
		return 1
	}
	if rec.use_overlay {
		fmt.eprintf("error: cannot copy into stopped container '%s': container uses ephemeral overlayfs+tmpfs without a retained persistent rootfs\n", opts.container)
		return 1
	}
	if len(rec.rootfs_path) == 0 {
		fmt.eprintf("error: cannot copy into stopped container '%s': no retained persistent rootfs image\n", opts.container)
		return 1
	}
	if !rec.rootfs_owned && !rec.persist {
		fmt.eprintf("error: cannot copy into stopped container '%s': rootfs image is shared/immutable (not container-owned or --persist)\n", opts.container)
		return 1
	}
	if !os.is_file(rec.rootfs_path) {
		fmt.eprintf("error: retained rootfs image for container '%s' is missing ('%s')\n", opts.container, rec.rootfs_path)
		return 1
	}

	tree, tok := ext2.read_ext2_file_to_vfs(rec.rootfs_path, allocator)
	if !tok {
		fmt.eprintf("error: failed to read ext2 rootfs image '%s' for container '%s'\n", rec.rootfs_path, opts.container)
		return 1
	}
	defer ext2.vfs_destroy(&tree)

	cpath_raw := resolve_container_cp_path(opts.container_path, rec.workdir, allocator)
	defer delete(cpath_raw, allocator)

	dst_clean_for_stat := cp_clean_path(cpath_raw, allocator)
	defer delete(dst_clean_for_stat, allocator)
	dst_kind := cp_vfs_stat_path(&tree, dst_clean_for_stat, allocator)
	dst_parent_kind := cp_vfs_stat_path(&tree, cp_dirname(dst_clean_for_stat), allocator)

	src_kind := Cp_Path_Kind.Stdio
	if opts.host_path != "-" {
		src_clean_tmp := cp_clean_path(opts.host_path, allocator)
		src_kind = cp_stat_host_path(src_clean_tmp, allocator)
		delete(src_clean_tmp, allocator)
	}

	plan, pok := plan_cp_operation(opts.host_path, cpath_raw, src_kind, dst_kind, dst_parent_kind, opts.follow_link, allocator)
	defer destroy_cp_plan(&plan, allocator)
	if !pok {
		fmt.eprintf("error: %s\n", plan.err_msg)
		return 1
	}

	dst_parts := make([dynamic]string, 0, 24, allocator)
	defer delete(dst_parts)
	cp_split_vfs_parts(plan.extract_base_dir, &dst_parts)

	if opts.host_path == "-" {
		tar_bytes, rok := cp_read_all_fd(stdin_fd, allocator)
		if !rok {
			fmt.eprintln("error: failed to read tar stream from stdin")
			return 1
		}
		defer delete(tar_bytes, allocator)

		if !ext2.vfs_extract_tar_bytes_into_dir(&tree, dst_parts[:], tar_bytes, opts.archive, allocator) {
			fmt.eprintln("error: failed to extract tar archive from stdin into container rootfs")
			return 1
		}
	} else {
		csrc := strings.clone_to_cstring(plan.src_clean, allocator)
		defer delete(csrc, allocator)

		st: posix.stat_t
		sok := (posix.stat(csrc, &st) == .OK) if plan.follow_src_symlink else (posix.lstat(csrc, &st) == .OK)
		if !sok {
			fmt.eprintf("error: failed to stat host source '%s'\n", opts.host_path)
			return 1
		}

		mode := u16(transmute(u16)st.st_mode) & 0o7777
		uid := u16(st.st_uid & 0xFFFF) if opts.archive else u16(0)
		gid := u16(st.st_gid & 0xFFFF) if opts.archive else u16(0)
		mtime := u32(max(st.st_mtim.tv_sec, 0))

		if !plan.src_is_dir {
			append(&dst_parts, plan.rebase_name)
			if posix.S_ISLNK(st.st_mode) {
				lbuf: [4096]u8
				ln := posix.readlink(csrc, &lbuf[0], len(lbuf))
				if ln < 0 {
					fmt.eprintf("error: failed to read symlink '%s'\n", opts.host_path)
					return 1
				}
				ext2.vfs_set_symlink(&tree, dst_parts[:], string(lbuf[:int(ln)]), uid, gid, mtime)
			} else {
				data, rerr := os.read_entire_file(plan.src_clean, allocator)
				if rerr != nil {
					fmt.eprintf("error: failed to read host file '%s'\n", opts.host_path)
					return 1
				}
				ext2.vfs_set_file(&tree, dst_parts[:], data, mode, uid, gid, mtime)
				delete(data, allocator)
			}
		} else {
			if plan.create_dst_dir {
				ext2.vfs_set_dir(&tree, dst_parts[:], mode, uid, gid, mtime)
			} else if !plan.copy_contents_only && len(plan.rebase_name) > 0 {
				append(&dst_parts, plan.rebase_name)
				ext2.vfs_set_dir(&tree, dst_parts[:], mode, uid, gid, mtime)
			}

			hardlinks := make(map[Cp_Host_Inode_Key][]string, 16, allocator)
			defer {
				for _, arr in hardlinks {
					for seg in arr do delete(seg, allocator)
					delete(arr, allocator)
				}
				delete(hardlinks)
			}
			if !cp_host_insert_dir_into_vfs(&tree, plan.src_clean, &dst_parts, opts.archive, &hardlinks, allocator) {
				fmt.eprintf("error: failed to read host directory '%s'\n", opts.host_path)
				return 1
			}
		}
	}

	if !cp_stopped_write_vfs_atomic(&tree, rec.rootfs_path, allocator) {
		fmt.eprintf("error: failed to write updated ext2 rootfs '%s' for container '%s'\n", rec.rootfs_path, opts.container)
		return 1
	}
	return 0
}

// =============================================================================
// Entry Point & Testable Execution Driver
// =============================================================================

execute_cp_in_dir :: proc(
	containers_dir: string,
	opts: Cp_CLI_Options,
	stdin_fd: posix.FD = posix.STDIN_FILENO,
	stdout_fd: posix.FD = posix.STDOUT_FILENO,
	stderr_fd: posix.FD = posix.STDERR_FILENO,
	allocator := context.allocator,
) -> int {
	recs := list_all_containers(containers_dir, allocator)
	defer destroy_container_records(recs, allocator)

	idx, status := resolve_container_target(recs, opts.container)
	if status != .Found {
		if status == .Ambiguous {
			fmt.eprintf("error: multiple containers match prefix '%s'\n", opts.container)
		} else {
			fmt.eprintf("error: No such container: %s\n", opts.container)
		}
		return 1
	}

	rec := recs[idx]
	running := rec.status != "exited" && is_pid_alive(rec.pid)

	if running {
		sock := strings.clone(rec.exec_sock_path, allocator) if len(rec.exec_sock_path) > 0 else exec_sock_path_from_containers_dir(containers_dir, rec.id, allocator)
		defer delete(sock, allocator)
		switch opts.direction {
		case .From_Container:
			return cp_running_from_container(opts, rec, sock, stdout_fd, stderr_fd, allocator)
		case .To_Container:
			return cp_running_to_container(opts, rec, sock, stdin_fd, stderr_fd, allocator)
		}
	} else {
		switch opts.direction {
		case .From_Container:
			return cp_stopped_from_container(opts, rec, stdout_fd, allocator)
		case .To_Container:
			return cp_stopped_to_container(opts, rec, stdin_fd, allocator)
		}
	}
	return 1
}

cmd_cp :: proc(args: []string) -> int {
	opts, ok := parse_cp_args(args, context.allocator)
	defer destroy_cp_cli_options(&opts, context.allocator)
	if !ok {
		fmt.eprintf("error: %s\n", opts.err_msg)
		fmt.eprintf("See '%s cp --help'.\n", cli_prog_name())
		return opts.err_exit_code if opts.err_exit_code != 0 else 1
	}
	if opts.show_help {
		print_cp_usage()
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	return execute_cp_in_dir(cdir, opts, posix.STDIN_FILENO, posix.STDOUT_FILENO, posix.STDERR_FILENO, context.allocator)
}
