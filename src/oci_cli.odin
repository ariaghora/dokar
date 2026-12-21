package dokar

import "core:fmt"
import "core:os"
import "core:strings"

import "ext2"
import "oci"

Pull_Policy :: enum {
	Missing,
	Always,
	Never,
}

Pull_CLI_Options :: struct {
	image_ref:         string,
	platform:          string,
	quiet:             bool,
	progress_mode:     Progress_Mode,
	has_progress_mode: bool,
	show_help:         bool,
	err_msg:           string,
}

Images_CLI_Options :: struct {
	quiet:       bool,
	no_trunc:    bool,
	filter_repo: string,
	show_help:   bool,
	err_msg:     string,
}

Rmi_CLI_Options :: struct {
	force:     bool,
	refs:      [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Rmi_Item_Outcome :: struct {
	ref_str:        string,
	removed:        bool,
	blobs_removed:  int,
	bytes_freed:    u64,
	rootfs_removed: bool,
	err:            oci.OCI_Error,
	err_msg:        string,
}

OCI_Run_Target :: struct {
	rootfs_path:     string,
	used_local_fast: bool,
	pulled_now:      bool,
	rootfs_hit:      bool,
	resolved_exec:   oci.Resolved_Exec,
	user_spec:       string,
	has_uid:         bool,
	uid:             u32,
	has_gid:         bool,
	gid:             u32,
	err_msg:         string,
	err_hint:        string,
	exit_code:       int,
}

destroy_rmi_cli_options :: proc(opts: ^Rmi_CLI_Options) {
	delete(opts.refs)
	opts.refs = nil
}

destroy_oci_run_target :: proc(target: ^OCI_Run_Target, allocator := context.allocator) {
	delete(target.rootfs_path, allocator)
	oci.resolved_exec_destroy(&target.resolved_exec, allocator)
	delete(target.user_spec, allocator)
	delete(target.err_msg, allocator)
	delete(target.err_hint, allocator)
	target^ = {}
}

destroy_rmi_outcomes :: proc(outcomes: []Rmi_Item_Outcome, allocator := context.allocator) {
	for o in outcomes {
		delete(o.err_msg, allocator)
	}
	delete(outcomes, allocator)
}

// Resolves the OCI store directory: <data_dir>/oci (default ~/.local/share/dokar/oci or $DOKAR_HOME/oci).
resolve_oci_store_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	return join_dir_file(data_dir, "oci", allocator)
}

parse_pull_policy :: proc(s: string) -> (Pull_Policy, bool) {
	switch s {
	case "missing":
		return .Missing, true
	case "always":
		return .Always, true
	case "never":
		return .Never, true
	}
	return .Missing, false
}

parse_pull_args :: proc(args: []string) -> (opts: Pull_CLI_Options, ok: bool) {
	opts.platform = "linux/arm64"
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-q", "--quiet":
				opts.quiet = true
			case "--progress":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--progress requires a mode (auto, plain, json, or quiet)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				pm, pm_ok := parse_progress_mode(val)
				if !pm_ok {
					opts.err_msg = "invalid --progress mode (expected auto, plain, json, or quiet)"
					return opts, false
				}
				opts.progress_mode = pm
				opts.has_progress_mode = true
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
				if !is_supported_platform(val) {
					opts.err_msg = "unsupported platform (dokar only supports linux/arm64)"
					return opts, false
				}
				opts.platform = val
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		if len(opts.image_ref) > 0 {
			opts.err_msg = "pull accepts exactly 1 image reference"
			return opts, false
		}
		opts.image_ref = arg
	}
	if len(opts.image_ref) == 0 {
		opts.err_msg = "pull requires an image reference (e.g. 'dokar pull alpine:3.21')"
		return opts, false
	}
	return opts, true
}

parse_images_args :: proc(args: []string) -> (opts: Images_CLI_Options, ok: bool) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			switch arg {
			case "-q", "--quiet":
				opts.quiet = true
			case "--no-trunc":
				opts.no_trunc = true
			case "-a", "--all":
				// Accepted Docker-compatible flag.
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		if len(opts.filter_repo) > 0 {
			opts.err_msg = "images accepts at most 1 repository filter"
			return opts, false
		}
		opts.filter_repo = arg
	}
	return opts, true
}

parse_rmi_args :: proc(args: []string, allocator := context.allocator) -> (opts: Rmi_CLI_Options, ok: bool) {
	opts.refs = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_rmi_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			switch arg {
			case "-f", "--force":
				opts.force = true
			case:
				destroy_rmi_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.refs, arg)
	}
	if len(opts.refs) == 0 {
		destroy_rmi_cli_options(&opts)
		opts.err_msg = "rmi requires at least 1 image reference"
		return opts, false
	}
	return opts, true
}

format_image_id :: proc(digest: string, no_trunc: bool) -> string {
	if no_trunc {
		return digest
	}
	if _, hex_str, ok := oci.split_digest(digest); ok {
		n := min(12, len(hex_str))
		return hex_str[:n]
	}
	n := min(12, len(digest))
	return digest[:n]
}

format_human_size :: proc(bytes: u64, allocator := context.allocator) -> string {
	if bytes < 1000 {
		return fmt.aprintf("%dB", bytes, allocator = allocator)
	}
	if bytes < 1_000_000 {
		return fmt.aprintf("%.1fKB", f64(bytes) / 1000.0, allocator = allocator)
	}
	if bytes < 1_000_000_000 {
		return fmt.aprintf("%.2fMB", f64(bytes) / 1_000_000.0, allocator = allocator)
	}
	return fmt.aprintf("%.2fGB", f64(bytes) / 1_000_000_000.0, allocator = allocator)
}

@(private)
image_summary_matches_filter :: proc(s: oci.Image_Summary, filter: string) -> bool {
	if len(filter) == 0 {
		return true
	}
	last_slash := strings.last_index_byte(filter, '/')
	last_colon := strings.last_index_byte(filter, ':')
	if last_colon > last_slash {
		repo_part := filter[:last_colon]
		tag_part := filter[last_colon + 1:]
		if s.tag != tag_part {
			return false
		}
		return s.display_name == repo_part || s.repository == repo_part
	}
	if s.display_name == filter || s.repository == filter {
		return true
	}
	if strings.has_prefix(s.display_name, filter) || strings.has_prefix(s.repository, filter) {
		return true
	}
	return false
}

@(private)
write_padded_col :: proc(b: ^strings.Builder, text: string, width: int) {
	strings.write_string(b, text)
	pad := width - len(text)
	for _ in 0 ..< pad {
		strings.write_byte(b, ' ')
	}
}

format_images_output :: proc(
	summaries: []oci.Image_Summary,
	opts: Images_CLI_Options,
	allocator := context.allocator,
) -> string {
	sb := strings.builder_make(allocator)

	if opts.quiet {
		for s in summaries {
			if !image_summary_matches_filter(s, opts.filter_repo) {
				continue
			}
			dig := s.manifest_digest if len(s.manifest_digest) > 0 else s.config_digest
			strings.write_string(&sb, format_image_id(dig, opts.no_trunc))
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb)
	}

	Row :: struct {
		repo: string,
		tag:  string,
		id:   string,
		size: string,
	}

	rows := make([dynamic]Row, 0, len(summaries), allocator)
	defer {
		for r in rows {
			delete(r.size, allocator)
		}
		delete(rows)
	}

	w_repo := len("REPOSITORY")
	w_tag := len("TAG")
	w_id := len("IMAGE ID")

	for s in summaries {
		if !image_summary_matches_filter(s, opts.filter_repo) {
			continue
		}
		dig := s.manifest_digest if len(s.manifest_digest) > 0 else s.config_digest
		repo := s.display_name if len(s.display_name) > 0 else s.repository
		tag := s.tag if len(s.tag) > 0 else "<none>"
		id := format_image_id(dig, opts.no_trunc)
		sz := format_human_size(s.total_size, allocator)
		append(&rows, Row{repo = repo, tag = tag, id = id, size = sz})
		if len(repo) > w_repo do w_repo = len(repo)
		if len(tag) > w_tag do w_tag = len(tag)
		if len(id) > w_id do w_id = len(id)
	}

	gap :: 3
	write_padded_col(&sb, "REPOSITORY", w_repo + gap)
	write_padded_col(&sb, "TAG", w_tag + gap)
	write_padded_col(&sb, "IMAGE ID", w_id + gap)
	strings.write_string(&sb, "SIZE\n")

	for r in rows {
		write_padded_col(&sb, r.repo, w_repo + gap)
		write_padded_col(&sb, r.tag, w_tag + gap)
		write_padded_col(&sb, r.id, w_id + gap)
		strings.write_string(&sb, r.size)
		strings.write_byte(&sb, '\n')
	}

	return strings.to_string(sb)
}

@(private)
oci_actionable_hint :: proc(err: oci.OCI_Error, image_ref: string, allocator := context.allocator) -> string {
	#partial switch err {
	case .Unauthorized, .Auth_Failed:
		return strings.clone("check registry credentials in ~/.docker/config.json (e.g. 'docker login')", allocator)
	case .Not_Found:
		return fmt.aprintf("verify that '%s' exists and its tag/digest is spelled correctly", image_ref, allocator = allocator)
	case .No_Matching_Platform:
		return strings.clone("dokar runs native Apple Silicon linux/arm64 images; choose an arm64-compatible tag", allocator)
	case .HTTP_Failed:
		return strings.clone("check network connectivity and registry reachability", allocator)
	case .Image_Not_Cached:
		return fmt.aprintf("run 'dokar pull %s' first, or omit '--pull=never'", image_ref, allocator = allocator)
	case .Rootfs_Build_Failed:
		return strings.clone("check available disk space or re-pull the image", allocator)
	}
	return ""
}

pull_and_materialize :: proc(
	store: ^oci.Store,
	image_ref: string,
	pull_opts := oci.Pull_Options{},
	rootfs_opts := ext2.OCI_Build_Options{},
	allocator := context.allocator,
) -> (
	pulled: oci.Pulled_Image,
	rootfs: oci.Rootfs_Result,
	err: oci.OCI_Error,
) {
	img, perr := oci.pull_image(store, image_ref, pull_opts, allocator)
	if perr != .None {
		return {}, {}, perr
	}
	rres, rerr := oci.ensure_pulled_image_rootfs(store, img, rootfs_opts, allocator, pull_opts.progress_cb, pull_opts.progress_userdata)
	if rerr != .None {
		oci.pulled_image_destroy(&img, allocator)
		return {}, {}, rerr
	}
	return img, rres, .None
}

remove_images_from_store :: proc(
	store: ^oci.Store,
	refs: []string,
	force: bool,
	allocator := context.allocator,
) -> (
	outcomes: []Rmi_Item_Outcome,
	exit_code: int,
) {
	_ = force // Accepted for Docker drop-in parity; missing refs still report cleanly with exit 1.
	out := make([]Rmi_Item_Outcome, len(refs), allocator)
	had_error := false
	for ref_str, i in refs {
		parsed, ref_err := oci.parse_image_ref(ref_str, allocator)
		if ref_err != .None {
			out[i] = Rmi_Item_Outcome{
				ref_str = ref_str,
				err     = .Invalid_Reference,
				err_msg = fmt.aprintf("invalid image reference '%s': %s", ref_str, oci.ref_error_string(ref_err), allocator = allocator),
			}
			had_error = true
			continue
		}
		oci.destroy_image_ref(&parsed, allocator)

		res, rerr := oci.remove_image(store, ref_str)
		if rerr != .None {
			msg := ""
			if rerr == .Image_Not_Cached {
				msg = fmt.aprintf("No such image: %s", ref_str, allocator = allocator)
			} else {
				msg = fmt.aprintf("failed to remove '%s': %s", ref_str, oci.oci_error_string(rerr), allocator = allocator)
			}
			out[i] = Rmi_Item_Outcome{
				ref_str = ref_str,
				err     = rerr,
				err_msg = msg,
			}
			had_error = true
			continue
		}

		out[i] = Rmi_Item_Outcome{
			ref_str        = ref_str,
			removed        = res.removed_ref,
			blobs_removed  = res.blobs_removed,
			bytes_freed    = res.bytes_freed,
			rootfs_removed = res.rootfs_removed,
			err            = .None,
		}
	}
	return out, 1 if had_error else 0
}

resolve_oci_run_target :: proc(
	opts: Run_CLI_Options,
	env: Env_Paths,
	pull_opts := oci.Pull_Options{},
	rootfs_opts := ext2.OCI_Build_Options{},
	local_cache_dir := LOCAL_CACHE_DIR,
	allocator := context.allocator,
) -> (
	target: OCI_Run_Target,
	ok: bool,
) {
	// 1. Validate image reference syntax up front.
	parsed_ref, ref_err := oci.parse_image_ref(opts.image_ref, allocator)
	if ref_err != .None {
		target.err_msg = fmt.aprintf(
			"invalid image reference '%s': %s",
			opts.image_ref,
			oci.ref_error_string(ref_err),
			allocator = allocator,
		)
		target.exit_code = 2
		return target, false
	}
	oci.destroy_image_ref(&parsed_ref, allocator)

	store_dir := resolve_oci_store_dir(env, allocator)
	defer delete(store_dir, allocator)

	store: oci.Store
	store_opened := false
	defer if store_opened {
		oci.store_close(&store)
	}

	img: oci.Pulled_Image
	have_img := false
	defer if have_img {
		oci.pulled_image_destroy(&img, allocator)
	}

	// 2. Offline fast path for `alpine` / `alpine:latest`:
	//    When --pull != always, check the OCI store first if index.dat exists.
	//    If alpine is NOT in the OCI store and local default alpine.img exists,
	//    run directly from alpine.img with zero network calls (~100ms cold boot).
	if opts.pull_policy != .Always && is_alpine_image_ref(opts.image_ref) {
		index_path := join_dir_file(store_dir, "index.dat", allocator)
		has_index := os.is_file(index_path)
		delete(index_path, allocator)

		if has_index {
			s, serr := oci.store_open(store_dir, allocator)
			if serr != .None {
				target.err_msg = fmt.aprintf("failed to open OCI store '%s': %s", store_dir, oci.oci_error_string(serr), allocator = allocator)
				target.exit_code = 1
				return target, false
			}
			store = s
			store_opened = true

			looked, lerr := oci.lookup_image(&store, opts.image_ref, allocator)
			if lerr == .None {
				img = looked
				have_img = true
			}
		}

		if !have_img {
			local_alpine := resolve_asset_path_with(
				"",
				false,
				DEFAULT_ROOTFS_NAME,
				env,
				os.is_file,
				local_cache_dir,
				allocator,
			)
			if len(local_alpine) > 0 && os.is_file(local_alpine) {
				target.rootfs_path = local_alpine
				target.used_local_fast = true
				return target, true
			}
			delete(local_alpine, allocator)
		}
	}

	// 3. General OCI store resolution (missing / always / never).
	if !have_img {
		if !store_opened {
			s, serr := oci.store_open(store_dir, allocator)
			if serr != .None {
				target.err_msg = fmt.aprintf("failed to open OCI store '%s': %s", store_dir, oci.oci_error_string(serr), allocator = allocator)
				target.exit_code = 1
				return target, false
			}
			store = s
			store_opened = true
		}

		switch opts.pull_policy {
		case .Never:
			looked, lerr := oci.lookup_image(&store, opts.image_ref, allocator)
			if lerr != .None {
				if lerr == .Image_Not_Cached {
					target.err_msg = fmt.aprintf("image '%s' is not cached locally (--pull=never)", opts.image_ref, allocator = allocator)
				} else {
					target.err_msg = fmt.aprintf("failed to load cached image '%s': %s", opts.image_ref, oci.oci_error_string(lerr), allocator = allocator)
				}
				target.err_hint = oci_actionable_hint(lerr, opts.image_ref, allocator)
				target.exit_code = 1
				return target, false
			}
			img = looked
			have_img = true

		case .Missing:
			looked, lerr := oci.lookup_image(&store, opts.image_ref, allocator)
			if lerr == .None {
				img = looked
				have_img = true
			} else if lerr == .Image_Not_Cached || lerr == .Missing_Blob {
				oci.emit_progress(pull_opts.progress_cb, pull_opts.progress_userdata, oci.Progress_Event{
					phase     = .Image_Not_Found_Locally,
					ref_input = opts.image_ref,
				})
				pulled, perr := oci.pull_image(&store, opts.image_ref, pull_opts, allocator)
				if perr != .None {
					target.err_msg = fmt.aprintf("failed to pull '%s': %s", opts.image_ref, oci.oci_error_string(perr), allocator = allocator)
					target.err_hint = oci_actionable_hint(perr, opts.image_ref, allocator)
					target.exit_code = 1
					return target, false
				}
				img = pulled
				have_img = true
				target.pulled_now = true
			} else {
				target.err_msg = fmt.aprintf("failed to load cached image '%s': %s", opts.image_ref, oci.oci_error_string(lerr), allocator = allocator)
				target.err_hint = oci_actionable_hint(lerr, opts.image_ref, allocator)
				target.exit_code = 1
				return target, false
			}

		case .Always:
			pulled, perr := oci.pull_image(&store, opts.image_ref, pull_opts, allocator)
			if perr != .None {
				target.err_msg = fmt.aprintf("failed to pull '%s': %s", opts.image_ref, oci.oci_error_string(perr), allocator = allocator)
				target.err_hint = oci_actionable_hint(perr, opts.image_ref, allocator)
				target.exit_code = 1
				return target, false
			}
			img = pulled
			have_img = true
			target.pulled_now = true
		}
	}

	// 4. Materialize (or hit cached) immutable ext2 rootfs image.
	rres, rerr := oci.ensure_pulled_image_rootfs(&store, img, rootfs_opts, allocator, pull_opts.progress_cb, pull_opts.progress_userdata)
	if rerr != .None {
		target.err_msg = fmt.aprintf("failed to materialize rootfs for '%s': %s", opts.image_ref, oci.oci_error_string(rerr), allocator = allocator)
		target.err_hint = oci_actionable_hint(rerr, opts.image_ref, allocator)
		target.exit_code = 1
		return target, false
	}
	target.rootfs_path = rres.path // ownership transferred to target
	target.rootfs_hit = rres.cache_hit

	// 5. Resolve Docker-spec Entrypoint / Cmd / Env / WorkingDir / User / Hostname.
	cli_user := ""
	cli_user_alloc := false
	if len(opts.user_spec) > 0 {
		cli_user = opts.user_spec
	} else if opts.has_uid && opts.has_gid {
		cli_user = fmt.aprintf("%d:%d", opts.uid, opts.gid, allocator = allocator)
		cli_user_alloc = true
	} else if opts.has_uid {
		cli_user = fmt.aprintf("%d", opts.uid, allocator = allocator)
		cli_user_alloc = true
	}
	defer if cli_user_alloc {
		delete(cli_user, allocator)
	}

	overrides := oci.Exec_Overrides{
		has_entrypoint = opts.has_entrypoint,
		entrypoint     = opts.entrypoint,
		cmd            = opts.command,
		env            = opts.envs[:],
		workdir        = opts.workdir,
		user           = cli_user,
		hostname       = opts.hostname,
	}
	resolved, exec_ok := oci.resolve_container_exec(img.config, overrides, allocator)
	if !exec_ok {
		destroy_oci_run_target(&target, allocator)
		target.err_msg = strings.clone("failed to resolve container execution config", allocator)
		target.exit_code = 1
		return target, false
	}
	target.resolved_exec = resolved

	// 6. Apply user/uid/gid: CLI -u always wins; otherwise propagate image Config.User (ignoring default root).
	if len(opts.user_spec) > 0 {
		target.user_spec = strings.clone(opts.user_spec, allocator)
		target.has_uid = opts.has_uid
		target.uid = opts.uid
		target.has_gid = opts.has_gid
		target.gid = opts.gid
	} else if opts.has_uid {
		target.has_uid = true
		target.uid = opts.uid
		target.has_gid = opts.has_gid
		target.gid = opts.gid
	} else if len(resolved.user) > 0 &&
		resolved.user != "0" &&
		resolved.user != "root" &&
		resolved.user != "0:0" &&
		resolved.user != "root:root" {
		if uspec, uok := parse_user_spec_full(resolved.user); uok {
			target.user_spec = strings.clone(resolved.user, allocator)
			target.uid = uspec.uid
			target.has_uid = uspec.has_uid
			target.gid = uspec.gid
			target.has_gid = uspec.has_gid
		}
	}

	return target, true
}

// =============================================================================
// CLI Subcommands: dokar pull, dokar images / image ls, dokar rmi / image rm
// =============================================================================

cmd_pull :: proc(args: []string) -> int {
	opts, ok := parse_pull_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown pull option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		fmt.eprintln("Usage: dokar pull [-q|--quiet] [--progress auto|plain|json|quiet] [--platform linux/arm64] <image>")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar pull [-q|--quiet] [--progress auto|plain|json|quiet] [--platform linux/arm64] <image>")
		fmt.println("Pull a linux/arm64 OCI image and materialize its cached ext2 rootfs.")
		return 0
	}

	parsed_ref, ref_err := oci.parse_image_ref(opts.image_ref)
	if ref_err != .None {
		fmt.eprintf("error: invalid image reference '%s': %s\n", opts.image_ref, oci.ref_error_string(ref_err))
		return 2
	}
	oci.destroy_image_ref(&parsed_ref)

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

	eff_progress := resolve_progress_mode(opts.progress_mode, opts.has_progress_mode)
	reporter := progress_reporter_init_stdout(opts.quiet, eff_progress)
	pull_opts := progress_pull_options(&reporter)
	pulled, rres, perr := pull_and_materialize(&store, opts.image_ref, pull_opts)
	progress_reporter_finish(&reporter)
	if perr != .None {
		fmt.eprintf("error: failed to pull '%s': %s\n", opts.image_ref, oci.oci_error_string(perr))
		hint := oci_actionable_hint(perr, opts.image_ref)
		if len(hint) > 0 {
			fmt.eprintf("  hint: %s\n", hint)
			delete(hint)
		}
		return 1
	}
	defer oci.pulled_image_destroy(&pulled)
	defer oci.rootfs_result_destroy(&rres)

	if opts.quiet {
		fmt.println(pulled.manifest_digest)
		return 0
	}

	if reporter.json_mode {
		progress_reporter_emit_pull_complete(
			&reporter,
			pulled.ref.canonical,
			pulled.manifest_digest,
			len(pulled.layer_digests),
			u64(max(rres.size_bytes, 0)),
			rres.cache_hit,
		)
		return 0
	}

	disp := oci.image_ref_display_name(pulled.ref)
	defer delete(disp)
	tag_or_dig := oci.image_ref_manifest_reference(pulled.ref)
	sep := "@" if len(pulled.ref.digest) > 0 else ":"
	rootfs_sz := format_human_size(u64(max(rres.size_bytes, 0)))
	defer delete(rootfs_sz)
	rootfs_state := "cached" if rres.cache_hit else "built"

	fmt.printf("Pulled %s%s%s (%s)\n", disp, sep, tag_or_dig, opts.platform)
	fmt.printf("Digest: %s\n", pulled.manifest_digest)
	fmt.printf("Layers: %d (%d blobs downloaded, %d cached)\n", len(pulled.layer_digests), pulled.blobs_downloaded, pulled.blobs_cached)
	fmt.printf("Rootfs: %s (%s)\n", rootfs_sz, rootfs_state)
	return 0
}

cmd_images :: proc(args: []string) -> int {
	opts, ok := parse_images_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown images option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		fmt.eprintln("Usage: dokar images [-q|--quiet] [--no-trunc] [repository]")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar images [-q|--quiet] [--no-trunc] [repository]")
		fmt.println("List locally cached OCI images.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	store_dir := resolve_oci_store_dir(env, context.allocator)
	defer delete(store_dir)

	// If store has never been created yet, print empty table/quiet output without creating dirs.
	index_path := join_dir_file(store_dir, "index.dat", context.allocator)
	has_index := os.is_file(index_path)
	delete(index_path)
	if !has_index {
		out := format_images_output(nil, opts)
		defer delete(out)
		fmt.print(out)
		return 0
	}

	store, serr := oci.store_open(store_dir, context.allocator)
	if serr != .None {
		fmt.eprintf("error: failed to open OCI store '%s': %s\n", store_dir, oci.oci_error_string(serr))
		return 1
	}
	defer oci.store_close(&store)

	summaries := oci.list_images(&store, context.allocator)
	defer oci.image_summaries_destroy(summaries, context.allocator)

	out := format_images_output(summaries, opts, context.allocator)
	defer delete(out)
	fmt.print(out)
	return 0
}

cmd_rmi :: proc(args: []string) -> int {
	opts, ok := parse_rmi_args(args, context.allocator)
	defer destroy_rmi_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown rmi option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		fmt.eprintln("Usage: dokar rmi [-f|--force] <image...>")
		return 2
	}
	if opts.show_help {
		fmt.println("Usage: dokar rmi [-f|--force] <image...>")
		fmt.println("Remove one or more cached OCI images and garbage-collect unreferenced blobs and rootfs images.")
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

	outcomes, code := remove_images_from_store(&store, opts.refs[:], opts.force, context.allocator)
	defer destroy_rmi_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if !o.removed {
			fmt.eprintf("error: %s\n", o.err_msg)
			continue
		}
		fmt.printf("Untagged: %s\n", o.ref_str)
		if o.blobs_removed > 0 || o.rootfs_removed || o.bytes_freed > 0 {
			freed_str := format_human_size(o.bytes_freed)
			defer delete(freed_str)
			if o.rootfs_removed {
				fmt.printf("Reclaimed: %s (%d blobs, rootfs cache removed)\n", freed_str, o.blobs_removed)
			} else {
				fmt.printf("Reclaimed: %s (%d blobs)\n", freed_str, o.blobs_removed)
			}
		}
	}

	return code
}

cmd_image :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		fmt.println("Usage: dokar image <ls|rm|inspect|prune> [options]")
		fmt.println("  dokar image ls [-q|--quiet] [--no-trunc] [repository]")
		fmt.println("  dokar image rm [-f|--force] <image...>")
		fmt.println("  dokar image inspect <image...>")
		fmt.println("  dokar image prune [-a|--all] [-f|--force]")
		return 0
	}
	switch args[0] {
	case "ls", "list":
		return cmd_images(args[1:])
	case "rm", "remove":
		return cmd_rmi(args[1:])
	case "inspect":
		return cmd_inspect(args[1:], .Image_Only)
	case "prune":
		return cmd_image_prune(args[1:])
	case:
		fmt.eprintf("error: unknown image subcommand '%s' (supported: ls, rm, inspect, prune)\n", args[0])
		return 2
	}
}
