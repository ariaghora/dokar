package dokar

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

Volume_Record :: struct {
	name:         string,
	driver:       string,
	mountpoint:   string,
	created_unix: i64,
	created_at:   string,
}

Volume_Rm_Outcome :: struct {
	name:    string,
	removed: bool,
	skipped: bool,
	err_msg: string,
}

Volume_Prune_Result :: struct {
	deleted:         []string,
	bytes_reclaimed: u64,
}

Volume_Create_CLI_Options :: struct {
	name:      string,
	driver:    string,
	show_help: bool,
	err_msg:   string,
}

Volume_Ls_CLI_Options :: struct {
	quiet:     bool,
	show_help: bool,
	err_msg:   string,
}

Volume_Inspect_CLI_Options :: struct {
	names:     [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Volume_Rm_CLI_Options :: struct {
	force:     bool,
	names:     [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Volume_Prune_CLI_Options :: struct {
	force:     bool,
	show_help: bool,
	err_msg:   string,
}

destroy_volume_record :: proc(rec: ^Volume_Record, allocator := context.allocator) {
	delete(rec.name, allocator)
	delete(rec.driver, allocator)
	delete(rec.mountpoint, allocator)
	delete(rec.created_at, allocator)
	rec^ = {}
}

destroy_volume_records :: proc(recs: []Volume_Record, allocator := context.allocator) {
	for &r in recs {
		destroy_volume_record(&r, allocator)
	}
	delete(recs, allocator)
}

destroy_volume_rm_outcomes :: proc(outcomes: []Volume_Rm_Outcome, allocator := context.allocator) {
	for o in outcomes {
		delete(o.err_msg, allocator)
	}
	delete(outcomes, allocator)
}

destroy_volume_prune_result :: proc(res: ^Volume_Prune_Result, allocator := context.allocator) {
	for d in res.deleted {
		delete(d, allocator)
	}
	delete(res.deleted, allocator)
	res^ = {}
}

destroy_volume_inspect_cli_options :: proc(opts: ^Volume_Inspect_CLI_Options) {
	delete(opts.names)
	opts.names = nil
}

destroy_volume_rm_cli_options :: proc(opts: ^Volume_Rm_CLI_Options) {
	delete(opts.names)
	opts.names = nil
}

// Validates Docker-compatible volume name: [a-zA-Z0-9][a-zA-Z0-9_.-]* (1..255 bytes).
is_valid_volume_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 255 {
		return false
	}
	first := name[0]
	is_first_alnum := (first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') || (first >= '0' && first <= '9')
	if !is_first_alnum {
		return false
	}
	for i := 1; i < len(name); i += 1 {
		ch := name[i]
		ok := (ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '_' ||
			ch == '.' ||
			ch == '-'
		if !ok {
			return false
		}
	}
	return true
}

// Returns <data_dir>/volumes without creating any directories.
resolve_volumes_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	return fmt.aprintf("%s/volumes", data_dir, allocator = allocator)
}

volume_dir_path :: proc(volumes_dir, name: string, allocator := context.allocator) -> string {
	return join_dir_file(volumes_dir, name, allocator)
}

volume_data_path :: proc(volumes_dir, name: string, allocator := context.allocator) -> string {
	vdir := volume_dir_path(volumes_dir, name, allocator)
	defer delete(vdir, allocator)
	return join_dir_file(vdir, "_data", allocator)
}

volume_meta_path :: proc(volumes_dir, name: string, allocator := context.allocator) -> string {
	vdir := volume_dir_path(volumes_dir, name, allocator)
	defer delete(vdir, allocator)
	return join_dir_file(vdir, "meta.json", allocator)
}

// Generates a 64-hex-character Docker-compatible anonymous volume name.
generate_anonymous_volume_name :: proc(allocator := context.allocator) -> string {
	words: [8]u32
	when ODIN_OS == .Darwin {
		for i in 0 ..< 8 {
			words[i] = arc4random()
		}
	} else {
		seed := u64(time.now()._nsec) ~ (u64(posix.getpid()) * 0x9e3779b97f4a7c15)
		for i in 0 ..< 8 {
			seed ~= seed >> 12
			seed ~= seed << 25
			seed ~= seed >> 27
			words[i] = u32((seed * 0x2545F4914F6CDD1D) >> 32)
		}
	}
	return fmt.aprintf(
		"%08x%08x%08x%08x%08x%08x%08x%08x",
		words[0], words[1], words[2], words[3],
		words[4], words[5], words[6], words[7],
		allocator = allocator,
	)
}

@(private)
canonicalize_existing_dir :: proc(path: string, allocator := context.allocator) -> string {
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	resolved_buf: [HOST_REALPATH_BUF_SIZE]u8
	res := posix.realpath(cpath, &resolved_buf[0])
	if res != nil {
		return strings.clone(string(res), allocator)
	}
	return strings.clone(path, allocator)
}

@(private)
write_volume_meta_if_missing :: proc(volumes_dir, name: string, allocator := context.allocator) {
	mpath := volume_meta_path(volumes_dir, name, allocator)
	defer delete(mpath, allocator)
	if os.is_file(mpath) {
		return
	}
	now_unix := time.now()._nsec / 1_000_000_000
	created_at := format_unix_rfc3339(now_unix, allocator)
	defer delete(created_at, allocator)

	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "{\n  \"name\": ")
	write_json_escaped_string(&sb, name)
	strings.write_string(&sb, ",\n  \"driver\": \"local\",\n  \"created_unix\": ")
	fmt.sbprintf(&sb, "%d,\n  \"created_at\": ", now_unix)
	write_json_escaped_string(&sb, created_at)
	strings.write_string(&sb, "\n}\n")

	vdir := volume_dir_path(volumes_dir, name, allocator)
	defer delete(vdir, allocator)
	tmp_name := fmt.aprintf(".tmp-meta-%d.json", posix.getpid(), allocator = allocator)
	defer delete(tmp_name, allocator)
	tmp_path := join_dir_file(vdir, tmp_name, allocator)
	defer delete(tmp_path, allocator)

	if os.write_entire_file(tmp_path, transmute([]u8)strings.to_string(sb)) == nil {
		if os.rename(tmp_path, mpath) != nil {
			_ = os.remove(tmp_path)
		}
	}
}

// Idempotently ensures <volumes_dir>/<name>/_data exists (and writes meta.json if missing),
// returning the canonical mountpoint path.
ensure_named_volume :: proc(
	volumes_dir: string,
	name: string,
	allocator := context.allocator,
) -> (
	mountpoint: string,
	err_msg: string,
	ok: bool,
) {
	if !is_valid_volume_name(name) {
		return "", fmt.aprintf(
			"invalid volume name '%s': must match [a-zA-Z0-9][a-zA-Z0-9_.-]*",
			name,
			allocator = allocator,
		), false
	}
	if len(volumes_dir) == 0 {
		return "", strings.clone("volumes directory path cannot be empty", allocator), false
	}

	dpath := volume_data_path(volumes_dir, name, allocator)
	defer delete(dpath, allocator)

	if !os.is_dir(dpath) {
		if mk_err := os.make_directory_all(dpath); mk_err != nil && !os.is_dir(dpath) {
			return "", fmt.aprintf("failed to create volume '%s' at '%s': %v", name, dpath, mk_err, allocator = allocator), false
		}
	}
	write_volume_meta_if_missing(volumes_dir, name, allocator)
	return canonicalize_existing_dir(dpath, allocator), "", true
}

load_volume_record :: proc(
	volumes_dir: string,
	name: string,
	allocator := context.allocator,
) -> (
	rec: Volume_Record,
	ok: bool,
) {
	if len(volumes_dir) == 0 || !is_valid_volume_name(name) {
		return {}, false
	}
	dpath := volume_data_path(volumes_dir, name, allocator)
	defer delete(dpath, allocator)
	if !os.is_dir(dpath) {
		return {}, false
	}

	created_unix: i64 = 0
	created_at := ""

	mpath := volume_meta_path(volumes_dir, name, allocator)
	defer delete(mpath, allocator)
	if data, rerr := os.read_entire_file(mpath, allocator); rerr == nil {
		defer delete(data, allocator)
		if val, jerr := json.parse(data, allocator = allocator); jerr == .None {
			defer json.destroy_value(val, allocator)
			if obj, is_obj := val.(json.Object); is_obj {
				created_unix = json_obj_i64(obj, "created_unix")
				created_at = json_obj_string(obj, "created_at", allocator)
			}
		}
	}

	if created_unix <= 0 {
		cdpath := strings.clone_to_cstring(dpath, allocator)
		defer delete(cdpath, allocator)
		st: posix.stat_t
		if posix.stat(cdpath, &st) == .OK {
			created_unix = i64(st.st_mtim.tv_sec)
		}
	}
	if len(created_at) == 0 {
		created_at = format_unix_rfc3339(created_unix, allocator)
	}

	return Volume_Record{
		name         = strings.clone(name, allocator),
		driver       = strings.clone("local", allocator),
		mountpoint   = canonicalize_existing_dir(dpath, allocator),
		created_unix = created_unix,
		created_at   = created_at,
	}, true
}

list_volumes_in_dir :: proc(volumes_dir: string, allocator := context.allocator) -> []Volume_Record {
	if len(volumes_dir) == 0 || !os.is_dir(volumes_dir) {
		return nil
	}
	entries, derr := os.read_all_directory_by_path(volumes_dir, allocator)
	if derr != nil {
		return nil
	}
	defer os.file_info_slice_delete(entries, allocator)

	out := make([dynamic]Volume_Record, 0, len(entries), allocator)
	for fi in entries {
		if fi.type != .Directory {
			continue
		}
		if !is_valid_volume_name(fi.name) {
			continue
		}
		if rec, ok := load_volume_record(volumes_dir, fi.name, allocator); ok {
			append(&out, rec)
		}
	}

	slice.sort_by(out[:], proc(a, b: Volume_Record) -> bool {
		return a.name < b.name
	})
	return out[:]
}

format_volume_ls_output :: proc(
	vols: []Volume_Record,
	quiet: bool,
	allocator := context.allocator,
) -> string {
	sb := strings.builder_make(allocator)
	if quiet {
		for v in vols {
			strings.write_string(&sb, v.name)
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb)
	}
	strings.write_string(&sb, "DRIVER    VOLUME NAME\n")
	for v in vols {
		drv := v.driver if len(v.driver) > 0 else "local"
		fmt.sbprintf(&sb, "%-9s %s\n", drv, v.name)
	}
	return strings.to_string(sb)
}

append_volume_inspect_json :: proc(sb: ^strings.Builder, rec: Volume_Record) {
	drv := rec.driver if len(rec.driver) > 0 else "local"
	strings.write_string(sb, "  {\n")
	strings.write_string(sb, `    "CreatedAt": `)
	write_json_escaped_string(sb, rec.created_at)
	strings.write_string(sb, ",\n    \"Driver\": ")
	write_json_escaped_string(sb, drv)
	strings.write_string(sb, ",\n    \"Labels\": null")
	strings.write_string(sb, ",\n    \"Mountpoint\": ")
	write_json_escaped_string(sb, rec.mountpoint)
	strings.write_string(sb, ",\n    \"Name\": ")
	write_json_escaped_string(sb, rec.name)
	strings.write_string(sb, ",\n    \"Options\": null")
	strings.write_string(sb, ",\n    \"Scope\": \"local\"\n")
	strings.write_string(sb, "  }")
}

inspect_volumes_in_dir :: proc(
	volumes_dir: string,
	names: []string,
	allocator := context.allocator,
) -> (json_out: string, errors: []string, exit_code: int) {
	sb := strings.builder_make(allocator)
	err_list := make([dynamic]string, 0, 0, allocator)
	emitted := 0

	strings.write_string(&sb, "[\n")
	for name in names {
		rec, ok := load_volume_record(volumes_dir, name, allocator)
		if !ok {
			append(&err_list, fmt.aprintf("No such volume: %s", name, allocator = allocator))
			continue
		}
		defer destroy_volume_record(&rec, allocator)
		if emitted > 0 {
			strings.write_string(&sb, ",\n")
		}
		append_volume_inspect_json(&sb, rec)
		emitted += 1
	}
	if emitted > 0 {
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "]\n")
	return strings.to_string(sb), err_list[:], 1 if len(err_list) > 0 else 0
}

@(private)
container_uses_volume :: proc(rec: Container_Record, vol_name: string, vol_mountpoint: string) -> bool {
	for m in rec.mounts {
		switch m.kind {
		case .Volume:
			if m.volume_name == vol_name {
				return true
			}
			if len(vol_mountpoint) > 0 && m.host_path == vol_mountpoint {
				return true
			}
		case .Bind:
			if len(vol_mountpoint) > 0 && m.host_path == vol_mountpoint {
				return true
			}
		case .Docker_Sock:
			// In-VM Docker socket bridge does not reference host volume storage.
		}
	}
	return false
}

@(private = "file")
VOLUME_DIR_SIZE_MAX_DEPTH :: 64

@(private = "file")
Volume_Inode_Key :: struct {
	dev: posix.dev_t,
	ino: posix.ino_t,
}

@(private = "file")
compute_dir_size_bytes_impl :: proc(
	dir_path: string,
	depth: int,
	seen: ^map[Volume_Inode_Key]struct{},
	allocator := context.allocator,
) -> u64 {
	if depth > VOLUME_DIR_SIZE_MAX_DEPTH || len(dir_path) == 0 {
		return 0
	}
	cdir := strings.clone_to_cstring(dir_path, allocator)
	defer delete(cdir, allocator)
	dst: posix.stat_t
	if posix.lstat(cdir, &dst) != .OK || posix.S_ISLNK(dst.st_mode) || !posix.S_ISDIR(dst.st_mode) {
		return 0
	}
	dir_key := Volume_Inode_Key{dev = dst.st_dev, ino = dst.st_ino}
	if dir_key in seen^ {
		return 0
	}
	seen[dir_key] = {}

	entries, derr := os.read_all_directory_by_path(dir_path, allocator)
	if derr != nil {
		return 0
	}
	defer os.file_info_slice_delete(entries, allocator)

	total: u64 = 0
	for fi in entries {
		if fi.name == "." || fi.name == ".." {
			continue
		}
		full := join_dir_file(dir_path, fi.name, allocator)
		defer delete(full, allocator)
		cfull := strings.clone_to_cstring(full, allocator)
		defer delete(cfull, allocator)
		st: posix.stat_t
		if posix.lstat(cfull, &st) != .OK {
			continue
		}
		if posix.S_ISLNK(st.st_mode) {
			continue
		}
		if posix.S_ISDIR(st.st_mode) {
			total += compute_dir_size_bytes_impl(full, depth + 1, seen, allocator)
		} else if posix.S_ISREG(st.st_mode) && st.st_size > 0 {
			fkey := Volume_Inode_Key{dev = st.st_dev, ino = st.st_ino}
			if !(fkey in seen^) {
				seen[fkey] = {}
				total += u64(st.st_size)
			}
		}
	}
	return total
}

@(private)
compute_dir_size_bytes :: proc(dir_path: string, allocator := context.allocator) -> u64 {
	seen := make(map[Volume_Inode_Key]struct{}, 64, allocator)
	defer delete(seen)
	return compute_dir_size_bytes_impl(dir_path, 0, &seen, allocator)
}

remove_volumes_in_dir :: proc(
	volumes_dir: string,
	containers_dir: string,
	names: []string,
	force: bool,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (outcomes: []Volume_Rm_Outcome, exit_code: int) {
	live := list_live_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(live, allocator)

	out := make([dynamic]Volume_Rm_Outcome, 0, len(names), allocator)
	had_err := false

	for name in names {
		if !is_valid_volume_name(name) {
			had_err = true
			append(&out, Volume_Rm_Outcome{
				name    = name,
				err_msg = fmt.aprintf("invalid volume name '%s'", name, allocator = allocator),
			})
			continue
		}

		rec, exists := load_volume_record(volumes_dir, name, allocator)
		if !exists {
			if force {
				append(&out, Volume_Rm_Outcome{name = name, skipped = true})
			} else {
				had_err = true
				append(&out, Volume_Rm_Outcome{
					name    = name,
					err_msg = fmt.aprintf("no such volume '%s'", name, allocator = allocator),
				})
			}
			continue
		}
		defer destroy_volume_record(&rec, allocator)

		if !force {
			in_use_by := -1
			for c, idx in live {
				if container_uses_volume(c, name, rec.mountpoint) {
					in_use_by = idx
					break
				}
			}
			if in_use_by >= 0 {
				had_err = true
				holder := live[in_use_by]
				append(&out, Volume_Rm_Outcome{
					name    = name,
					err_msg = fmt.aprintf(
						"volume '%s' is in use by running container '%s' (%s) (use -f to force removal)",
						name, holder.name, holder.id,
						allocator = allocator,
					),
				})
				continue
			}
		}

		vdir := volume_dir_path(volumes_dir, name, allocator)
		defer delete(vdir, allocator)
		if rerr := os.remove_all(vdir); rerr != nil {
			had_err = true
			append(&out, Volume_Rm_Outcome{
				name    = name,
				err_msg = fmt.aprintf("failed to remove volume '%s': %v", name, rerr, allocator = allocator),
			})
			continue
		}
		append(&out, Volume_Rm_Outcome{name = name, removed = true})
	}

	return out[:], 1 if had_err else 0
}

prune_volumes_in_dir :: proc(
	volumes_dir: string,
	containers_dir: string,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (res: Volume_Prune_Result, exit_code: int) {
	all_containers := list_containers_with(containers_dir, true, alive_fn, allocator)
	defer destroy_container_records(all_containers, allocator)

	vols := list_volumes_in_dir(volumes_dir, allocator)
	defer destroy_volume_records(vols, allocator)

	deleted := make([dynamic]string, 0, len(vols), allocator)
	total_reclaimed: u64 = 0
	had_err := false

	for v in vols {
		referenced := false
		for c in all_containers {
			if container_uses_volume(c, v.name, v.mountpoint) {
				referenced = true
				break
			}
		}
		if referenced {
			continue
		}

		vdir := volume_dir_path(volumes_dir, v.name, allocator)
		defer delete(vdir, allocator)
		sz := compute_dir_size_bytes(vdir, allocator)
		if rerr := os.remove_all(vdir); rerr != nil {
			had_err = true
			continue
		}
		total_reclaimed += sz
		append(&deleted, strings.clone(v.name, allocator))
	}

	return Volume_Prune_Result{
		deleted         = deleted[:],
		bytes_reclaimed = total_reclaimed,
	}, 1 if had_err else 0
}

parse_volume_create_args :: proc(args: []string) -> (opts: Volume_Create_CLI_Options, ok: bool) {
	opts.driver = "local"
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-d", "--driver":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--driver requires a value (local)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if val != "local" {
					opts.err_msg = "only driver 'local' is supported"
					return opts, false
				}
				opts.driver = val
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		if len(opts.name) > 0 {
			opts.err_msg = "volume create accepts at most 1 volume name"
			return opts, false
		}
		opts.name = arg
	}
	return opts, true
}

parse_volume_ls_args :: proc(args: []string) -> (opts: Volume_Ls_CLI_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-q", "--quiet":
			opts.quiet = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

parse_volume_inspect_args :: proc(
	args: []string,
	allocator := context.allocator,
) -> (opts: Volume_Inspect_CLI_Options, ok: bool) {
	opts.names = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		if arg == "-h" || arg == "--help" {
			destroy_volume_inspect_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			destroy_volume_inspect_cli_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		append(&opts.names, arg)
	}
	if len(opts.names) == 0 {
		destroy_volume_inspect_cli_options(&opts)
		opts.err_msg = "volume inspect requires at least 1 volume name"
		return opts, false
	}
	return opts, true
}

parse_volume_rm_args :: proc(
	args: []string,
	allocator := context.allocator,
) -> (opts: Volume_Rm_CLI_Options, ok: bool) {
	opts.names = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		if arg == "-h" || arg == "--help" {
			destroy_volume_rm_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if arg == "-f" || arg == "--force" {
			opts.force = true
			continue
		}
		if strings.has_prefix(arg, "-") {
			destroy_volume_rm_cli_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		append(&opts.names, arg)
	}
	if len(opts.names) == 0 {
		destroy_volume_rm_cli_options(&opts)
		opts.err_msg = "volume rm requires at least 1 volume name"
		return opts, false
	}
	return opts, true
}

parse_volume_prune_args :: proc(args: []string) -> (opts: Volume_Prune_CLI_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-f", "--force":
			opts.force = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

@(private)
confirm_volume_prune_prompt :: proc() -> bool {
	fmt.print("WARNING! This will remove all local volumes not used by at least one container.\nAre you sure you want to continue? [y/N] ")
	buf: [64]u8
	n := posix.read(posix.STDIN_FILENO, &buf[0], len(buf))
	if n <= 0 {
		fmt.println()
		return false
	}
	ans := strings.trim_space(string(buf[:n]))
	return ans == "y" || ans == "Y" || ans == "yes" || ans == "YES"
}

cmd_volume_create :: proc(args: []string) -> int {
	opts, ok := parse_volume_create_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown volume create option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("volume create [-d|--driver local] [name]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("volume create [-d|--driver local] [name]", "Create a named local volume under $DOKAR_HOME/volumes/<name>/_data.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)

	vol_name := opts.name
	owns_name := false
	if len(vol_name) == 0 {
		vol_name = generate_anonymous_volume_name(context.allocator)
		owns_name = true
	}
	defer if owns_name { delete(vol_name) }

	mp, emsg, cok := ensure_named_volume(vdir, vol_name, context.allocator)
	defer delete(mp)
	defer delete(emsg)
	if !cok {
		fmt.eprintf("error: %s\n", emsg)
		return 1
	}
	fmt.println(vol_name)
	return 0
}

cmd_volume_ls :: proc(args: []string) -> int {
	opts, ok := parse_volume_ls_args(args)
	if !ok {
		fmt.eprintf("error: unknown volume ls option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("volume ls [-q|--quiet]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("volume ls [-q|--quiet]", "List named volumes.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)

	vols := list_volumes_in_dir(vdir, context.allocator)
	defer destroy_volume_records(vols, context.allocator)

	out := format_volume_ls_output(vols, opts.quiet, context.allocator)
	defer delete(out)
	fmt.print(out)
	return 0
}

cmd_volume_inspect :: proc(args: []string) -> int {
	opts, ok := parse_volume_inspect_args(args, context.allocator)
	defer destroy_volume_inspect_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown volume inspect option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("volume inspect <name...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("volume inspect <name...>", "Display detailed JSON information on one or more volumes.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)

	out_json, errs, code := inspect_volumes_in_dir(vdir, opts.names[:], context.allocator)
	defer {
		delete(out_json)
		for e in errs do delete(e)
		delete(errs)
	}
	fmt.print(out_json)
	for e in errs {
		fmt.eprintf("Error: %s\n", e)
	}
	return code
}

cmd_volume_rm :: proc(args: []string) -> int {
	opts, ok := parse_volume_rm_args(args, context.allocator)
	defer destroy_volume_rm_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown volume rm option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("volume rm [-f|--force] <name...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("volume rm [-f|--force] <name...>", "Remove one or more volumes (refuses volumes mounted by running containers unless -f).")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	outcomes, code := remove_volumes_in_dir(vdir, cdir, opts.names[:], opts.force, is_pid_alive, context.allocator)
	defer destroy_volume_rm_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if o.removed {
			fmt.println(o.name)
		} else if !o.skipped && len(o.err_msg) > 0 {
			fmt.eprintf("error: %s\n", o.err_msg)
		}
	}
	return code
}

cmd_volume_prune :: proc(args: []string) -> int {
	opts, ok := parse_volume_prune_args(args)
	if !ok {
		fmt.eprintf("error: unknown volume prune option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("volume prune [-f|--force]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("volume prune [-f|--force]", "Remove all local volumes not referenced by any container.")
		return 0
	}

	if !opts.force {
		if !confirm_volume_prune_prompt() {
			return 0
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	res, code := prune_volumes_in_dir(vdir, cdir, is_pid_alive, context.allocator)
	defer destroy_volume_prune_result(&res, context.allocator)

	if len(res.deleted) > 0 {
		fmt.println("Deleted Volumes:")
		for name in res.deleted {
			fmt.println(name)
		}
		fmt.println()
	}
	reclaimed_str := format_human_size(res.bytes_reclaimed, context.allocator)
	defer delete(reclaimed_str)
	fmt.printf("Total reclaimed space: %s\n", reclaimed_str)
	return code
}

VOLUME_USAGE_TEMPLATE :: `Usage: {PROG} volume <create|ls|inspect|rm|prune> [options]
  {PROG} volume create [-d|--driver local] [name]
  {PROG} volume ls [-q|--quiet]
  {PROG} volume inspect <name...>
  {PROG} volume rm [-f|--force] <name...>
  {PROG} volume prune [-f|--force]`

format_volume_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(VOLUME_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_volume :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		out := format_volume_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}
	switch args[0] {
	case "create":
		return cmd_volume_create(args[1:])
	case "ls", "list":
		return cmd_volume_ls(args[1:])
	case "inspect":
		return cmd_volume_inspect(args[1:])
	case "rm", "remove":
		return cmd_volume_rm(args[1:])
	case "prune":
		return cmd_volume_prune(args[1:])
	case:
		fmt.eprintf("error: unknown volume subcommand '%s' (supported: create, ls, inspect, rm, prune)\n", args[0])
		return 2
	}
}
