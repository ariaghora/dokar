package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

import "build"
import "oci"

// =============================================================================
// Bulk Cleanup: container/image/builder/system prune
// =============================================================================

Container_Prune_CLI_Options :: struct {
	force:     bool,
	show_help: bool,
	err_msg:   string,
}

Image_Prune_CLI_Options :: struct {
	all:       bool,
	force:     bool,
	show_help: bool,
	err_msg:   string,
}

Builder_Prune_CLI_Options :: struct {
	all:       bool,
	force:     bool,
	show_help: bool,
	err_msg:   string,
}

System_Prune_CLI_Options :: struct {
	all:       bool,
	volumes:   bool,
	force:     bool,
	show_help: bool,
	err_msg:   string,
}

Container_Prune_Result :: struct {
	deleted:         []string,
	bytes_reclaimed: u64,
}

Image_Prune_Result :: struct {
	deleted:         []string,
	blobs_removed:   int,
	rootfs_removed:  int,
	tmp_removed:     int,
	bytes_reclaimed: u64,
}

Build_Cache_Prune_Result :: struct {
	entries_removed: int,
	mounts_removed:  int,
	bytes_reclaimed: u64,
}

System_Prune_Result :: struct {
	containers:            Container_Prune_Result,
	volumes:               Volume_Prune_Result,
	images:                Image_Prune_Result,
	build_cache:           Build_Cache_Prune_Result,
	total_bytes_reclaimed: u64,
}

destroy_container_prune_result :: proc(res: ^Container_Prune_Result, allocator := context.allocator) {
	for id in res.deleted do delete(id, allocator)
	delete(res.deleted, allocator)
	res^ = {}
}

destroy_image_prune_result :: proc(res: ^Image_Prune_Result, allocator := context.allocator) {
	for d in res.deleted do delete(d, allocator)
	delete(res.deleted, allocator)
	res^ = {}
}

destroy_system_prune_result :: proc(res: ^System_Prune_Result, allocator := context.allocator) {
	destroy_container_prune_result(&res.containers, allocator)
	destroy_volume_prune_result(&res.volumes, allocator)
	destroy_image_prune_result(&res.images, allocator)
	res^ = {}
}

@(private)
confirm_prune_prompt :: proc(warning_msg: string) -> bool {
	fmt.printf("%s\nAre you sure you want to continue? [y/N] ", warning_msg)
	buf: [64]u8
	n := posix.read(posix.STDIN_FILENO, &buf[0], len(buf))
	if n <= 0 {
		fmt.println()
		return false
	}
	ans := strings.trim_space(string(buf[:n]))
	return ans == "y" || ans == "Y" || ans == "yes" || ans == "YES"
}

@(private)
file_size_bytes :: proc(path: string, allocator := context.allocator) -> u64 {
	if len(path) == 0 {
		return 0
	}
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK || st.st_size <= 0 {
		return 0
	}
	return u64(st.st_size)
}

resolve_build_cache_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	return join_dir_file(data_dir, "build-cache", allocator)
}

// =============================================================================
// CLI Argument Parsers
// =============================================================================

parse_container_prune_args :: proc(args: []string) -> (opts: Container_Prune_CLI_Options, ok: bool) {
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

parse_image_prune_args :: proc(args: []string) -> (opts: Image_Prune_CLI_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-a", "--all":
			opts.all = true
		case "-f", "--force":
			opts.force = true
		case "-af", "-fa":
			opts.all = true
			opts.force = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

parse_builder_prune_args :: proc(args: []string) -> (opts: Builder_Prune_CLI_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-a", "--all":
			opts.all = true
		case "-f", "--force":
			opts.force = true
		case "-af", "-fa":
			opts.all = true
			opts.force = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

parse_system_prune_args :: proc(args: []string) -> (opts: System_Prune_CLI_Options, ok: bool) {
	for arg in args {
		switch arg {
		case "-h", "--help":
			opts.show_help = true
			return opts, true
		case "-a", "--all":
			opts.all = true
		case "--volumes":
			opts.volumes = true
		case "-f", "--force":
			opts.force = true
		case "-af", "-fa":
			opts.all = true
			opts.force = true
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

// =============================================================================
// Core Prune Operations
// =============================================================================

prune_containers_in_dir :: proc(
	containers_dir: string,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (res: Container_Prune_Result, exit_code: int) {
	recs := list_all_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(recs, allocator)

	deleted := make([dynamic]string, 0, len(recs), allocator)
	reclaimed: u64 = 0

	for r in recs {
		running := r.status != "exited" && (alive_fn(r.pid) if alive_fn != nil else is_pid_alive(r.pid))
		if running {
			continue
		}

		fname := fmt.aprintf("%s.json", r.id, allocator = allocator)
		fpath := join_dir_file(containers_dir, fname, allocator)
		delete(fname, allocator)
		reclaimed += file_size_bytes(fpath, allocator)
		_ = os.remove(fpath)
		delete(fpath, allocator)

		if len(r.log_path) > 0 {
			reclaimed += file_size_bytes(r.log_path, allocator)
		}

		sdir := container_storage_dir_from_containers_dir(containers_dir, r.id, allocator)
		counted_storage := false
		if len(sdir) > 0 && os.is_dir(sdir) {
			reclaimed += compute_dir_size_bytes(sdir, allocator)
			counted_storage = true
		}
		if r.rootfs_owned && len(r.rootfs_path) > 0 && !counted_storage {
			reclaimed += file_size_bytes(r.rootfs_path, allocator)
		}
		delete(sdir, allocator)

		cleanup_container_storage(containers_dir, r, allocator)
		append(&deleted, strings.clone(r.id, allocator))
	}

	return Container_Prune_Result{
		deleted         = deleted[:],
		bytes_reclaimed = reclaimed,
	}, 0
}

@(private)
is_image_referenced_by_containers :: proc(
	store: ^oci.Store,
	s: oci.Image_Summary,
	containers: []Container_Record,
	allocator := context.allocator,
) -> bool {
	rpath, has_rpath := oci.rootfs_image_path(store, s.manifest_digest, allocator)
	defer if has_rpath do delete(rpath, allocator)

	for c in containers {
		if len(c.image) > 0 {
			if c.image == s.canonical_ref || c.image == s.display_name || c.image == s.manifest_digest {
				return true
			}
			if pref, perr := oci.parse_image_ref(c.image, allocator); perr == .None {
				matched := (pref.canonical == s.canonical_ref)
				oci.destroy_image_ref(&pref, allocator)
				if matched {
					return true
				}
			}
		}
		if has_rpath {
			if c.base_rootfs_path == rpath || c.rootfs_path == rpath {
				return true
			}
		}
	}
	return false
}

prune_images_in_dir :: proc(
	store_dir: string,
	containers_dir: string,
	all: bool,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (res: Image_Prune_Result, exit_code: int) {
	if len(store_dir) == 0 || !os.is_dir(store_dir) {
		return {}, 0
	}

	containers := list_all_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(containers, allocator)

	store, serr := oci.store_open(store_dir, allocator)
	if serr != .None {
		return {}, 1
	}
	defer oci.store_close(&store)

	protected_rootfs := make([dynamic]string, 0, len(containers) * 2, allocator)
	defer delete(protected_rootfs)
	for c in containers {
		if len(c.base_rootfs_path) > 0 do append(&protected_rootfs, c.base_rootfs_path)
		if len(c.rootfs_path) > 0 do append(&protected_rootfs, c.rootfs_path)
	}

	summaries := oci.list_images(&store, allocator)
	defer oci.image_summaries_destroy(summaries, allocator)

	deleted := make([dynamic]string, 0, len(summaries), allocator)
	reclaimed: u64 = 0
	blobs_removed := 0
	rootfs_removed := 0
	tmp_removed := 0
	had_err := false

	for s in summaries {
		dangling := len(s.tag) == 0 || s.tag == "<none>"
		if !all && !dangling {
			continue
		}
		if is_image_referenced_by_containers(&store, s, containers, allocator) {
			continue
		}
		rres, rerr := oci.remove_image(&store, s.canonical_ref, protected_rootfs[:], alive_fn)
		if rerr != .None {
			had_err = true
			continue
		}
		reclaimed += rres.bytes_freed
		blobs_removed += rres.blobs_removed
		rootfs_removed += rres.rootfs_removed_count
		tmp_removed += rres.tmp_removed
		append(&deleted, fmt.aprintf("untagged: %s", s.canonical_ref, allocator = allocator))
		if len(s.manifest_digest) > 0 {
			append(&deleted, fmt.aprintf("deleted: %s", s.manifest_digest, allocator = allocator))
		}
	}

	sw := oci.sweep_unreferenced_artifacts(&store, protected_rootfs[:], alive_fn)
	reclaimed += sw.bytes_freed
	blobs_removed += sw.blobs_removed
	rootfs_removed += sw.rootfs_removed
	tmp_removed += sw.tmp_removed

	return Image_Prune_Result{
		deleted         = deleted[:],
		blobs_removed   = blobs_removed,
		rootfs_removed  = rootfs_removed,
		tmp_removed     = tmp_removed,
		bytes_reclaimed = reclaimed,
	}, 1 if had_err else 0
}

// Reclaims `$DOKAR_HOME/build-cache/`:
// - Without `-a`/`--all`: removes all step cache metadata (`<hash>.json` and leftover `.tmp-*.json`),
//   preserving persistent `RUN --mount=type=cache` directories under `mounts/`.
// - With `-a`/`--all`: removes both step cache metadata and all persistent `mounts/*` cache directories.
prune_build_cache_in_dir :: proc(
	cache_dir: string,
	all: bool,
	allocator := context.allocator,
) -> (res: Build_Cache_Prune_Result, exit_code: int) {
	b_res := build.prune_build_cache(cache_dir, all, allocator)
	return Build_Cache_Prune_Result{
		entries_removed = b_res.entries_removed,
		mounts_removed  = b_res.mounts_removed,
		bytes_reclaimed = b_res.bytes_reclaimed,
	}, 0
}

prune_system_in_dir :: proc(
	containers_dir: string,
	volumes_dir: string,
	store_dir: string,
	all: bool,
	include_volumes: bool,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
	build_cache_dir: string = "",
) -> (res: System_Prune_Result, exit_code: int) {
	c_res, c_code := prune_containers_in_dir(containers_dir, alive_fn, allocator)
	res.containers = c_res

	v_code := 0
	if include_volumes {
		v_res, vc := prune_volumes_in_dir(volumes_dir, containers_dir, alive_fn, allocator)
		res.volumes = v_res
		v_code = vc
	}

	i_res, i_code := prune_images_in_dir(store_dir, containers_dir, all, alive_fn, allocator)
	res.images = i_res

	eff_cache_dir := build_cache_dir
	derived_cache_dir := ""
	if len(eff_cache_dir) == 0 && len(store_dir) > 0 {
		trimmed_store := strings.trim_right(store_dir, "/")
		if strings.has_suffix(trimmed_store, "/oci") && len(trimmed_store) > 4 {
			parent := trimmed_store[:len(trimmed_store) - 4]
			derived_cache_dir = join_dir_file(parent, "build-cache", allocator)
			eff_cache_dir = derived_cache_dir
		}
	}
	defer if len(derived_cache_dir) > 0 do delete(derived_cache_dir, allocator)

	b_res, b_code := prune_build_cache_in_dir(eff_cache_dir, all, allocator)
	res.build_cache = b_res

	res.total_bytes_reclaimed =
		res.containers.bytes_reclaimed +
		res.volumes.bytes_reclaimed +
		res.images.bytes_reclaimed +
		res.build_cache.bytes_reclaimed
	code := 1 if (c_code != 0 || v_code != 0 || i_code != 0 || b_code != 0) else 0
	return res, code
}

// =============================================================================
// CLI Subcommand Entrypoints
// =============================================================================

cmd_container_prune :: proc(args: []string) -> int {
	opts, ok := parse_container_prune_args(args)
	if !ok {
		fmt.eprintf("error: unknown container prune option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("container prune [-f|--force]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("container prune [-f|--force]", "Remove all stopped containers and their saved rootfs/logs.")
		return 0
	}

	if !opts.force {
		if !confirm_prune_prompt("WARNING! This will remove all stopped containers.") {
			return 0
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	res, code := prune_containers_in_dir(cdir, is_pid_alive, context.allocator)
	defer destroy_container_prune_result(&res, context.allocator)

	if len(res.deleted) > 0 {
		fmt.println("Deleted Containers:")
		for id in res.deleted {
			fmt.println(id)
		}
		fmt.println()
	}
	reclaimed_str := format_human_size(res.bytes_reclaimed, context.allocator)
	defer delete(reclaimed_str)
	fmt.printf("Total reclaimed space: %s\n", reclaimed_str)
	return code
}

cmd_image_prune :: proc(args: []string) -> int {
	opts, ok := parse_image_prune_args(args)
	if !ok {
		fmt.eprintf("error: unknown image prune option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("image prune [-a|--all] [-f|--force]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("image prune [-a|--all] [-f|--force]", "Remove unreferenced/dangling OCI artifacts (with -a, remove all cached images not used by any container).")
		return 0
	}

	if !opts.force {
		warn := "WARNING! This will remove all images without at least one container associated to them." if opts.all else "WARNING! This will remove all dangling images and orphaned image cache artifacts."
		if !confirm_prune_prompt(warn) {
			return 0
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	sdir := resolve_oci_store_dir(env, context.allocator)
	defer delete(sdir)

	res, code := prune_images_in_dir(sdir, cdir, opts.all, is_pid_alive, context.allocator)
	defer destroy_image_prune_result(&res, context.allocator)

	if len(res.deleted) > 0 {
		fmt.println("Deleted Images:")
		for d in res.deleted {
			fmt.println(d)
		}
		fmt.println()
	}
	reclaimed_str := format_human_size(res.bytes_reclaimed, context.allocator)
	defer delete(reclaimed_str)
	fmt.printf("Total reclaimed space: %s\n", reclaimed_str)
	return code
}

cmd_builder_prune :: proc(args: []string) -> int {
	opts, ok := parse_builder_prune_args(args)
	if !ok {
		fmt.eprintf("error: unknown builder prune option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("builder prune [-a|--all] [-f|--force]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("builder prune [-a|--all] [-f|--force]", "Remove build step cache metadata under $DOKAR_HOME/build-cache/ (with -a/--all, also remove persistent RUN --mount=type=cache directories).")
		return 0
	}

	if !opts.force {
		warn := "WARNING! This will remove all build step cache metadata and persistent cache mount directories." if opts.all else "WARNING! This will remove all build step cache metadata."
		if !confirm_prune_prompt(warn) {
			return 0
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	bdir := resolve_build_cache_dir(env, context.allocator)
	defer delete(bdir)

	res, code := prune_build_cache_in_dir(bdir, opts.all, context.allocator)
	if res.entries_removed > 0 || res.mounts_removed > 0 {
		if res.mounts_removed > 0 {
			fmt.printf("Deleted build cache: %d step entries, %d cache mounts\n", res.entries_removed, res.mounts_removed)
		} else {
			fmt.printf("Deleted build cache: %d step entries\n", res.entries_removed)
		}
	}
	reclaimed_str := format_human_size(res.bytes_reclaimed, context.allocator)
	defer delete(reclaimed_str)
	fmt.printf("Total reclaimed space: %s\n", reclaimed_str)
	return code
}

BUILDER_USAGE_TEMPLATE :: `Usage: {PROG} builder <prune> [options]
  {PROG} builder prune [-a|--all] [-f|--force]`

format_builder_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(BUILDER_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_builder :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		out := format_builder_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}
	switch args[0] {
	case "prune":
		return cmd_builder_prune(args[1:])
	case:
		fmt.eprintf("error: unknown builder subcommand '%s' (supported: prune)\n", args[0])
		return 2
	}
}

cmd_system_prune :: proc(args: []string) -> int {
	opts, ok := parse_system_prune_args(args)
	if !ok {
		fmt.eprintf("error: unknown system prune option '%s'\n", opts.err_msg)
		print_subcommand_usage_err("system prune [-a|--all] [--volumes] [-f|--force]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("system prune [-a|--all] [--volumes] [-f|--force]", "Remove all stopped containers, unused images (all with -a), build cache (including cache mounts with -a), and optionally unused volumes (--volumes).")
		return 0
	}

	if !opts.force {
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "WARNING! This will remove:\n  - all stopped containers")
		if opts.volumes {
			strings.write_string(&sb, "\n  - all local volumes not used by at least one container")
		}
		if opts.all {
			strings.write_string(&sb, "\n  - all images without at least one container associated to them")
			strings.write_string(&sb, "\n  - all build cache (step metadata and persistent cache mounts)")
		} else {
			strings.write_string(&sb, "\n  - all dangling images and orphaned cache artifacts")
			strings.write_string(&sb, "\n  - all build step cache metadata")
		}
		if !confirm_prune_prompt(strings.to_string(sb)) {
			return 0
		}
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	vdir := resolve_volumes_dir(env, context.allocator)
	defer delete(vdir)
	sdir := resolve_oci_store_dir(env, context.allocator)
	defer delete(sdir)
	bdir := resolve_build_cache_dir(env, context.allocator)
	defer delete(bdir)

	res, code := prune_system_in_dir(cdir, vdir, sdir, opts.all, opts.volumes, is_pid_alive, context.allocator, bdir)
	defer destroy_system_prune_result(&res, context.allocator)

	if len(res.containers.deleted) > 0 {
		fmt.println("Deleted Containers:")
		for id in res.containers.deleted {
			fmt.println(id)
		}
		fmt.println()
	}
	if len(res.volumes.deleted) > 0 {
		fmt.println("Deleted Volumes:")
		for name in res.volumes.deleted {
			fmt.println(name)
		}
		fmt.println()
	}
	if len(res.images.deleted) > 0 {
		fmt.println("Deleted Images:")
		for d in res.images.deleted {
			fmt.println(d)
		}
		fmt.println()
	}
	if res.build_cache.entries_removed > 0 || res.build_cache.mounts_removed > 0 {
		if res.build_cache.mounts_removed > 0 {
			fmt.printf("Deleted build cache: %d step entries, %d cache mounts\n\n", res.build_cache.entries_removed, res.build_cache.mounts_removed)
		} else {
			fmt.printf("Deleted build cache: %d step entries\n\n", res.build_cache.entries_removed)
		}
	}
	reclaimed_str := format_human_size(res.total_bytes_reclaimed, context.allocator)
	defer delete(reclaimed_str)
	fmt.printf("Total reclaimed space: %s\n", reclaimed_str)
	return code
}

SYSTEM_USAGE_TEMPLATE :: `Usage: {PROG} system <df|info|prune> [options]
  {PROG} system df [-v|--verbose] [--format <template>]
  {PROG} system info
  {PROG} system prune [-a|--all] [--volumes] [-f|--force]`

format_system_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(SYSTEM_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_system :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		out := format_system_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}
	switch args[0] {
	case "df":
		return cmd_system_df(args[1:])
	case "info":
		return cmd_info(args[1:])
	case "prune":
		return cmd_system_prune(args[1:])
	case:
		fmt.eprintf("error: unknown system subcommand '%s' (supported: df, info, prune)\n", args[0])
		return 2
	}
}
