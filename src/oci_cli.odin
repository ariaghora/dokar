package dokar

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "ext2"
import "oci"

Pull_Policy :: enum {
	Missing,
	Always,
	Never,
}

AMD64_FALLBACK_NOTICE :: "note: image only provides linux/amd64; pulling linux/amd64 (Rosetta 2)"

Pull_CLI_Options :: struct {
	image_ref:         string,
	platform:          string,
	target_os:         string,
	target_arch:       string,
	platform_explicit: bool,
	quiet:             bool,
	progress_mode:     Progress_Mode,
	has_progress_mode: bool,
	show_help:         bool,
	err_msg:           string,
}

Push_CLI_Options :: struct {
	image_ref:         string,
	quiet:             bool,
	progress_mode:     Progress_Mode,
	has_progress_mode: bool,
	show_help:         bool,
	err_msg:           string,
}

Login_CLI_Options :: struct {
	server:         string,
	username:       string,
	has_username:   bool,
	password:       string,
	has_password:   bool,
	password_stdin: bool,
	show_help:      bool,
	err_msg:        string,
}

Logout_CLI_Options :: struct {
	server:    string,
	show_help: bool,
	err_msg:   string,
}

Images_CLI_Options :: struct {
	quiet:       bool,
	no_trunc:    bool,
	filter_repo: string,
	format:      string,
	filters:     [dynamic]Filter_KV,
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
	ref_str:              string,
	removed:              bool,
	blobs_removed:        int,
	bytes_freed:          u64,
	rootfs_removed:       bool,
	rootfs_removed_count: int,
	tmp_removed:          int,
	err:                  oci.OCI_Error,
	err_msg:              string,
}

OCI_Run_Target :: struct {
	rootfs_path:        string,
	resolved_os:        string,
	resolved_arch:      string,
	fell_back_to_amd64: bool,
	used_local_fast:    bool,
	pulled_now:         bool,
	rootfs_hit:         bool,
	resolved_exec:      oci.Resolved_Exec,
	image_labels:       []Container_Label,
	exposed_ports:      []string,
	healthcheck:        oci.Healthcheck_Config,
	has_healthcheck:    bool,
	user_spec:          string,
	has_uid:            bool,
	uid:                u32,
	has_gid:            bool,
	gid:                u32,
	err_msg:            string,
	err_hint:           string,
	exit_code:          int,
}

destroy_rmi_cli_options :: proc(opts: ^Rmi_CLI_Options) {
	delete(opts.refs)
	opts.refs = nil
}

destroy_images_cli_options :: proc(opts: ^Images_CLI_Options) {
	delete(opts.filters)
	opts.filters = nil
}

destroy_oci_run_target :: proc(target: ^OCI_Run_Target, allocator := context.allocator) {
	delete(target.rootfs_path, allocator)
	delete(target.resolved_os, allocator)
	delete(target.resolved_arch, allocator)
	oci.resolved_exec_destroy(&target.resolved_exec, allocator)
	destroy_container_labels(target.image_labels, allocator)
	for ep in target.exposed_ports do delete(ep, allocator)
	delete(target.exposed_ports, allocator)
	for s in target.healthcheck.test do delete(s, allocator)
	delete(target.healthcheck.test, allocator)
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

// Collects all rootfs paths referenced by existing containers (running or stopped)
// so automatic GC / `dokar rmi` / tag overwrites never delete a rootfs still needed by a container.
collect_protected_rootfs_paths :: proc(
	containers_dir: string,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> []string {
	if len(containers_dir) == 0 || !os.is_dir(containers_dir) {
		return nil
	}
	containers := list_all_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(containers, allocator)

	out := make([dynamic]string, 0, len(containers) * 2, allocator)
	for c in containers {
		if len(c.base_rootfs_path) > 0 do append(&out, strings.clone(c.base_rootfs_path, allocator))
		if len(c.rootfs_path) > 0 do append(&out, strings.clone(c.rootfs_path, allocator))
	}
	return out[:]
}

destroy_protected_rootfs_paths :: proc(paths: []string, allocator := context.allocator) {
	for p in paths do delete(p, allocator)
	delete(paths, allocator)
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
	opts.target_os = "linux"
	opts.target_arch = "arm64"
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if arg == "--" {
			if i + 1 < len(args) {
				if len(opts.image_ref) > 0 || i + 2 < len(args) {
					opts.err_msg = "pull accepts exactly 1 image reference"
					return opts, false
				}
				opts.image_ref = args[i + 1]
			}
			break
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-q", "--quiet":
				opts.quiet = true
			case "--image":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--image requires an OCI image reference"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if len(opts.image_ref) > 0 {
					opts.err_msg = "pull accepts exactly 1 image reference"
					return opts, false
				}
				if !compose_is_valid_image_ref(val) {
					opts.err_msg = "invalid --image reference"
					return opts, false
				}
				opts.image_ref = val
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
						opts.err_msg = "--platform requires a platform (e.g. linux/arm64 or linux/amd64)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				norm_os, norm_arch, plat_ok := oci.normalize_platform(val)
				if !plat_ok {
					opts.err_msg = oci.UNSUPPORTED_PLATFORM_ERR_MSG
					return opts, false
				}
				opts.target_os = norm_os
				opts.target_arch = norm_arch
				opts.platform = oci.canonical_platform(norm_os, norm_arch)
				opts.platform_explicit = true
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
		opts.err_msg = "pull requires an image reference"
		return opts, false
	}
	return opts, true
}

parse_push_args :: proc(args: []string) -> (opts: Push_CLI_Options, ok: bool) {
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
				if has_eq {
					opts.err_msg = arg
					return opts, false
				}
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
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		if len(opts.image_ref) > 0 {
			opts.err_msg = "push accepts exactly 1 image reference"
			return opts, false
		}
		opts.image_ref = arg
	}
	if len(opts.image_ref) == 0 {
		opts.err_msg = "push requires an image reference"
		return opts, false
	}
	return opts, true
}

parse_login_args :: proc(args: []string) -> (opts: Login_CLI_Options, ok: bool) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-u", "--username":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--username (-u) requires a value"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.username = val
				opts.has_username = true
			case "-p", "--password":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--password (-p) requires a value"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.password = val
				opts.has_password = true
			case "--password-stdin":
				if has_eq {
					opts.err_msg = arg
					return opts, false
				}
				opts.password_stdin = true
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		if len(opts.server) > 0 {
			opts.err_msg = "login accepts at most 1 registry server argument"
			return opts, false
		}
		opts.server = arg
	}
	if opts.password_stdin && opts.has_password {
		opts.err_msg = "--password and --password-stdin are mutually exclusive"
		return opts, false
	}
	if opts.password_stdin && !opts.has_username {
		opts.err_msg = "must provide --username with --password-stdin"
		return opts, false
	}
	return opts, true
}

parse_logout_args :: proc(args: []string) -> (opts: Logout_CLI_Options, ok: bool) {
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
		if len(opts.server) > 0 {
			opts.err_msg = "logout accepts at most 1 registry server argument"
			return opts, false
		}
		opts.server = arg
	}
	return opts, true
}

parse_images_args :: proc(args: []string, allocator := context.allocator) -> (opts: Images_CLI_Options, ok: bool) {
	opts.filters.allocator = allocator
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_images_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-q", "--quiet":
				if has_eq {
					destroy_images_cli_options(&opts)
					opts.err_msg = arg
					return opts, false
				}
				opts.quiet = true
			case "--no-trunc":
				if has_eq {
					destroy_images_cli_options(&opts)
					opts.err_msg = arg
					return opts, false
				}
				opts.no_trunc = true
			case "-a", "--all":
				if has_eq {
					destroy_images_cli_options(&opts)
					opts.err_msg = arg
					return opts, false
				}
			case "--format":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_images_cli_options(&opts)
						opts.err_msg = "--format requires a format string"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.format = val
			case "-f", "--filter":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_images_cli_options(&opts)
						opts.err_msg = "--filter (-f) requires a key=value filter"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				kv, kv_ok := parse_filter_kv(val)
				if !kv_ok {
					destroy_images_cli_options(&opts)
					opts.err_msg = "invalid --filter value (expected key=value)"
					return opts, false
				}
				switch kv.key {
				case "reference", "before", "since":
					if len(kv.val) == 0 {
						destroy_images_cli_options(&opts)
						opts.err_msg = "images filter value cannot be empty"
						return opts, false
					}
				case "dangling":
					if kv.val != "true" && kv.val != "false" && kv.val != "TRUE" && kv.val != "FALSE" {
						destroy_images_cli_options(&opts)
						opts.err_msg = "invalid dangling filter (expected true or false)"
						return opts, false
					}
				case "label":
					if len(kv.val) == 0 || kv.val[0] == '=' {
						destroy_images_cli_options(&opts)
						opts.err_msg = "invalid label filter (expected key or key=value)"
						return opts, false
					}
				case:
					destroy_images_cli_options(&opts)
					opts.err_msg = "unsupported images filter key (supported: reference, dangling, before, since, label)"
					return opts, false
				}
				append(&opts.filters, kv)
			case:
				destroy_images_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		if len(opts.filter_repo) > 0 {
			destroy_images_cli_options(&opts)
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
image_summary_is_dangling :: proc(s: oci.Image_Summary) -> bool {
	return len(s.tag) == 0 || s.tag == "<none>" || len(s.repository) == 0 || s.repository == "<none>"
}

@(private)
pattern_has_glob :: proc(p: string) -> bool {
	for i := 0; i < len(p); i += 1 {
		if p[i] == '*' || p[i] == '?' || p[i] == '[' {
			return true
		}
	}
	return false
}

image_summary_matches_reference :: proc(s: oci.Image_Summary, pattern: string) -> bool {
	if len(pattern) == 0 {
		return true
	}
	has_glob := pattern_has_glob(pattern)
	if !has_glob {
		if image_summary_matches_filter(s, pattern) {
			return true
		}
		if s.canonical_ref == pattern {
			return true
		}
		// Also check normalized repo[:tag] matching (e.g. library/alpine:3.21 vs alpine:3.21)
		p_repo, p_tag, p_has_tag := split_normalized_image_ref(pattern)
		repo_disp := s.display_name if len(s.display_name) > 0 else s.repository
		s_repo, _, _ := split_normalized_image_ref(repo_disp)
		if p_has_tag {
			return s_repo == p_repo && s.tag == p_tag
		}
		return s_repo == p_repo || strings.has_prefix(s_repo, p_repo)
	}

	repo_disp := s.display_name if len(s.display_name) > 0 else s.repository
	repo_full := s.repository
	tag := s.tag

	disp_buf: [512]u8
	disp_with_tag := fmt.bprintf(disp_buf[:], "%s:%s", repo_disp, tag) if len(tag) > 0 else repo_disp
	full_buf: [512]u8
	full_with_tag := fmt.bprintf(full_buf[:], "%s:%s", repo_full, tag) if len(tag) > 0 else repo_full

	last_slash := strings.last_index_byte(pattern, '/')
	last_colon := strings.last_index_byte(pattern, ':')
	if last_colon > last_slash {
		pat_repo := pattern[:last_colon]
		pat_tag := pattern[last_colon + 1:]
		if !glob_match(pat_tag, tag) {
			return false
		}
		return glob_match(pat_repo, repo_disp) ||
			glob_match(pat_repo, repo_full) ||
			glob_match(pattern, disp_with_tag) ||
			glob_match(pattern, full_with_tag) ||
			glob_match(pattern, s.canonical_ref)
	}

	return glob_match(pattern, repo_disp) ||
		glob_match(pattern, repo_full) ||
		glob_match(pattern, disp_with_tag) ||
		glob_match(pattern, full_with_tag) ||
		glob_match(pattern, s.canonical_ref)
}

@(private)
resolve_image_anchor :: proc(summaries: []oci.Image_Summary, query: string) -> (anchor: oci.Image_Summary, found: bool) {
	// 1. Exact ref or digest match.
	for s in summaries {
		if s.canonical_ref == query || s.manifest_digest == query || s.config_digest == query {
			return s, true
		}
		repo_disp := s.display_name if len(s.display_name) > 0 else s.repository
		buf: [512]u8
		if len(s.tag) > 0 {
			if fmt.bprintf(buf[:], "%s:%s", repo_disp, s.tag) == query {
				return s, true
			}
			if fmt.bprintf(buf[:], "%s:%s", s.repository, s.tag) == query {
				return s, true
			}
		}
		if (repo_disp == query || s.repository == query) && s.tag == "latest" {
			return s, true
		}
	}
	// 2. Repo without explicit tag (if no :latest found, match first entry with that repo).
	for s in summaries {
		repo_disp := s.display_name if len(s.display_name) > 0 else s.repository
		if repo_disp == query || s.repository == query {
			return s, true
		}
	}
	// 3. Digest hex prefix match (>= 3 hex chars).
	q_hex := query
	if _, h, ok := oci.split_digest(query); ok {
		q_hex = h
	}
	if len(q_hex) >= 3 {
		for s in summaries {
			if _, mh, ok := oci.split_digest(s.manifest_digest); ok && strings.has_prefix(mh, q_hex) {
				return s, true
			}
			if _, ch, ok := oci.split_digest(s.config_digest); ok && strings.has_prefix(ch, q_hex) {
				return s, true
			}
		}
	}
	return {}, false
}

@(private)
image_summary_matches_label :: proc(s: oci.Image_Summary, spec: string) -> bool {
	if eq := strings.index_byte(spec, '='); eq >= 0 {
		lkey := spec[:eq]
		lval := spec[eq + 1:]
		for l in s.labels {
			if l.key == lkey && l.value == lval {
				return true
			}
		}
		return false
	}
	for l in s.labels {
		if l.key == spec {
			return true
		}
	}
	return false
}

filter_image_summaries :: proc(
	summaries: []oci.Image_Summary,
	opts: Images_CLI_Options,
	allocator := context.allocator,
) -> (matched: []oci.Image_Summary, err_msg: string, ok: bool) {
	before_anchors := make([dynamic]oci.Image_Summary, 0, 2, allocator)
	defer delete(before_anchors)
	since_anchors := make([dynamic]oci.Image_Summary, 0, 2, allocator)
	defer delete(since_anchors)

	has_ref := false
	has_dangling := false
	has_before := false
	has_since := false

	for f in opts.filters {
		switch f.key {
		case "reference":
			has_ref = true
		case "dangling":
			has_dangling = true
		case "before":
			has_before = true
			anchor, found := resolve_image_anchor(summaries, f.val)
			if !found {
				return nil, fmt.aprintf("No such image: %s", f.val, allocator = allocator), false
			}
			append(&before_anchors, anchor)
		case "since":
			has_since = true
			anchor, found := resolve_image_anchor(summaries, f.val)
			if !found {
				return nil, fmt.aprintf("No such image: %s", f.val, allocator = allocator), false
			}
			append(&since_anchors, anchor)
		}
	}

	out := make([dynamic]oci.Image_Summary, 0, len(summaries), allocator)
	for s in summaries {
		if len(opts.filter_repo) > 0 && !image_summary_matches_reference(s, opts.filter_repo) {
			continue
		}
		if has_ref {
			ref_ok := false
			for f in opts.filters {
				if f.key == "reference" && image_summary_matches_reference(s, f.val) {
					ref_ok = true
					break
				}
			}
			if !ref_ok do continue
		}
		if has_dangling {
			is_d := image_summary_is_dangling(s)
			d_ok := false
			for f in opts.filters {
				if f.key == "dangling" {
					want := f.val == "true" || f.val == "TRUE"
					if is_d == want {
						d_ok = true
						break
					}
				}
			}
			if !d_ok do continue
		}
		if has_before {
			b_ok := false
			for a in before_anchors {
				if s.canonical_ref != a.canonical_ref && s.pulled_at < a.pulled_at {
					b_ok = true
					break
				}
			}
			if !b_ok do continue
		}
		if has_since {
			s_ok := false
			for a in since_anchors {
				if s.canonical_ref != a.canonical_ref && s.pulled_at > a.pulled_at {
					s_ok = true
					break
				}
			}
			if !s_ok do continue
		}
		// Per Docker CLI semantics, multiple `label` filters are ANDed together.
		label_ok := true
		for f in opts.filters {
			if f.key == "label" && !image_summary_matches_label(s, f.val) {
				label_ok = false
				break
			}
		}
		if !label_ok do continue
		append(&out, s)
	}
	return out[:], "", true
}

@(private)
images_table_headers :: proc(alloc: mem.Allocator) -> map[string]string {
	m := make(map[string]string, 13, alloc)
	m["ID"] = "IMAGE ID"
	m["Repository"] = "REPOSITORY"
	m["Tag"] = "TAG"
	m["Digest"] = "DIGEST"
	m["CreatedAt"] = "CREATED AT"
	m["CreatedSince"] = "CREATED"
	m["Size"] = "SIZE"
	m["VirtualSize"] = "VIRTUAL SIZE"
	m["Os"] = "OS"
	m["Architecture"] = "ARCHITECTURE"
	m["Platform"] = "PLATFORM"
	return m
}

@(private)
build_image_row_json :: proc(
	s: oci.Image_Summary,
	no_trunc: bool,
	now_unix: i64,
	alloc: mem.Allocator,
) -> json.Value {
	dig := s.manifest_digest if len(s.manifest_digest) > 0 else s.config_digest
	repo := s.display_name if len(s.display_name) > 0 else (s.repository if len(s.repository) > 0 else "<none>")
	tag := s.tag if len(s.tag) > 0 else "<none>"
	digest_s := s.manifest_digest if len(s.manifest_digest) > 0 else "<none>"
	id_s := format_image_id(dig, no_trunc)
	sz_s := format_human_size(s.total_size, alloc)

	created_at := "N/A"
	created_since := "N/A"
	if s.pulled_at > 0 {
		created_at = format_unix_rfc3339(s.pulled_at, alloc)
		span := format_relative_span(now_unix - s.pulled_at, alloc)
		created_since = fmt.aprintf("%s ago", span, allocator = alloc)
	}

	os_s := s.os if len(s.os) > 0 else "linux"
	arch_s := s.architecture if len(s.architecture) > 0 else "arm64"
	plat_s := fmt.aprintf("%s/%s", os_s, arch_s, allocator = alloc)

	obj := make(json.Object, 13, alloc)
	obj["ID"] = json.String(id_s)
	obj["Repository"] = json.String(repo)
	obj["Tag"] = json.String(tag)
	obj["Digest"] = json.String(digest_s)
	obj["CreatedAt"] = json.String(created_at)
	obj["CreatedSince"] = json.String(created_since)
	obj["Size"] = json.String(sz_s)
	obj["VirtualSize"] = json.String(sz_s)
	obj["Os"] = json.String(os_s)
	obj["Architecture"] = json.String(arch_s)
	obj["Platform"] = json.String(plat_s)
	return obj
}

@(private)
write_padded_col :: proc(b: ^strings.Builder, text: string, width: int) {
	strings.write_string(b, text)
	pad := width - len(text)
	for _ in 0 ..< pad {
		strings.write_byte(b, ' ')
	}
}

format_images_output_checked :: proc(
	summaries: []oci.Image_Summary,
	opts: Images_CLI_Options,
	now_unix: i64 = -1,
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	has_fmt := len(opts.format) > 0
	tmpl: Template
	if has_fmt {
		t, perr, pok := template_parse(opts.format, allocator)
		if !pok {
			return "", perr, false
		}
		tmpl = t
	}
	defer if has_fmt do template_destroy(&tmpl)

	filtered, ferr, fok := filter_image_summaries(summaries, opts, allocator)
	if !fok {
		return "", ferr, false
	}
	defer delete(filtered, allocator)

	if has_fmt {
		eff_now := now_unix if now_unix >= 0 else time.to_unix_seconds(time.now())
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)

		headers := images_table_headers(a)
		items := make([]json.Value, len(filtered), a)
		for s, i in filtered {
			items[i] = build_image_row_json(s, opts.no_trunc, eff_now, a)
		}
		return template_render_items(&tmpl, items, headers, true, allocator)
	}

	sb := strings.builder_make(allocator)

	if opts.quiet {
		for s in filtered {
			dig := s.manifest_digest if len(s.manifest_digest) > 0 else s.config_digest
			strings.write_string(&sb, format_image_id(dig, opts.no_trunc))
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb), "", true
	}

	Row :: struct {
		repo: string,
		tag:  string,
		id:   string,
		size: string,
	}

	rows := make([dynamic]Row, 0, len(filtered), allocator)
	defer {
		for r in rows {
			delete(r.size, allocator)
		}
		delete(rows)
	}

	w_repo := len("REPOSITORY")
	w_tag := len("TAG")
	w_id := len("IMAGE ID")

	for s in filtered {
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

	return strings.to_string(sb), "", true
}

format_images_output :: proc(
	summaries: []oci.Image_Summary,
	opts: Images_CLI_Options,
	allocator := context.allocator,
) -> string {
	out, err_msg, ok := format_images_output_checked(summaries, opts, -1, allocator)
	if !ok {
		delete(err_msg, allocator)
		return strings.clone("", allocator)
	}
	return out
}

@(private)
oci_actionable_hint :: proc(err: oci.OCI_Error, image_ref: string, allocator := context.allocator) -> string {
	#partial switch err {
	case .Unauthorized, .Auth_Failed:
		return fmt.aprintf("authenticate with '%s login' or verify credentials in ~/.docker/config.json", cli_prog_name(), allocator = allocator)
	case .Not_Found:
		return fmt.aprintf("verify that '%s' exists and its tag/digest is spelled correctly", image_ref, allocator = allocator)
	case .No_Matching_Platform:
		return strings.clone("dokar runs native Apple Silicon linux/arm64 and Rosetta 2 linux/amd64 images; verify the image supports the requested platform", allocator)
	case .HTTP_Failed:
		return strings.clone("check network connectivity and registry reachability", allocator)
	case .Image_Not_Cached:
		return fmt.aprintf("run '%s pull %s' first, or omit '--pull=never'", cli_prog_name(), image_ref, allocator = allocator)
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
	protected_rootfs_paths: []string = nil,
	alive_fn: oci.PID_Alive_Fn = oci.oci_is_pid_alive,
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

		res, rerr := oci.remove_image(store, ref_str, protected_rootfs_paths, alive_fn)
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
			ref_str              = ref_str,
			removed              = res.removed_ref,
			blobs_removed        = res.blobs_removed,
			bytes_freed          = res.bytes_freed,
			rootfs_removed       = res.rootfs_removed,
			rootfs_removed_count = res.rootfs_removed_count,
			tmp_removed          = res.tmp_removed,
			err                  = .None,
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

	wants_amd64 := false
	if len(pull_opts.target_arch) > 0 {
		if _, norm_arch, plat_ok := oci.normalize_platform(pull_opts.target_arch); plat_ok && norm_arch == "amd64" {
			wants_amd64 = true
		}
	}

	// 2. Offline fast path for `alpine` / `alpine:latest`:
	//    When --pull != always and not requesting linux/amd64, check the OCI store first if index.dat exists.
	//    If alpine is NOT in the OCI store and local default alpine.img exists,
	//    run directly from alpine.img with zero network calls (~100ms cold boot).
	if opts.pull_policy != .Always && is_alpine_image_ref(opts.image_ref) && !wants_amd64 {
		index_path := join_dir_file(store_dir, "index.dat", allocator)
		has_index := os.is_file(index_path)
		delete(index_path, allocator)

		store_had_wrong_platform := false
		if has_index {
			s, serr := oci.store_open(store_dir, allocator)
			if serr != .None {
				target.err_msg = fmt.aprintf("failed to open OCI store '%s': %s", store_dir, oci.oci_error_string(serr), allocator = allocator)
				target.exit_code = 1
				return target, false
			}
			store = s
			store_opened = true

			looked, lerr := oci.lookup_image(&store, opts.image_ref, allocator, pull_opts.target_os, pull_opts.target_arch, pull_opts.platform_explicit)
			if lerr == .None {
				img = looked
				have_img = true
			} else if lerr == .No_Matching_Platform {
				store_had_wrong_platform = true
			}
		}

		if !have_img && !store_had_wrong_platform {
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
				target.resolved_os = strings.clone("linux", allocator)
				target.resolved_arch = strings.clone("arm64", allocator)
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
			looked, lerr := oci.lookup_image(&store, opts.image_ref, allocator, pull_opts.target_os, pull_opts.target_arch, pull_opts.platform_explicit)
			if lerr != .None {
				if lerr == .Image_Not_Cached {
					target.err_msg = fmt.aprintf("image '%s' is not cached locally (--pull=never)", opts.image_ref, allocator = allocator)
				} else if lerr == .No_Matching_Platform {
					target.err_msg = fmt.aprintf("cached image '%s' does not match requested platform (--pull=never)", opts.image_ref, allocator = allocator)
				} else {
					target.err_msg = fmt.aprintf("failed to load cached image '%s': %s", opts.image_ref, oci.oci_error_string(lerr), allocator = allocator)
				}
				target.err_hint = oci_actionable_hint(lerr, opts.image_ref, allocator)
				target.exit_code = 1
				return target, false
			}
			img = looked
			have_img = true

		case .Missing, .Always:
			eff_pull_opts := pull_opts
			owned_protected: []string
			if len(eff_pull_opts.protected_rootfs_paths) == 0 {
				cdir := resolve_containers_dir(env, allocator)
				owned_protected = collect_protected_rootfs_paths(cdir, is_pid_alive, allocator)
				delete(cdir, allocator)
				eff_pull_opts.protected_rootfs_paths = owned_protected
			}
			defer destroy_protected_rootfs_paths(owned_protected, allocator)

			if opts.pull_policy == .Missing {
				looked, lerr := oci.lookup_image(&store, opts.image_ref, allocator, eff_pull_opts.target_os, eff_pull_opts.target_arch, eff_pull_opts.platform_explicit)
				if lerr == .None {
					img = looked
					have_img = true
				} else if lerr == .Image_Not_Cached || lerr == .Missing_Blob || lerr == .No_Matching_Platform {
					oci.emit_progress(eff_pull_opts.progress_cb, eff_pull_opts.progress_userdata, oci.Progress_Event{
						phase     = .Image_Not_Found_Locally,
						ref_input = opts.image_ref,
					})
					pulled, perr := oci.pull_image(&store, opts.image_ref, eff_pull_opts, allocator)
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
			} else {
				pulled, perr := oci.pull_image(&store, opts.image_ref, eff_pull_opts, allocator)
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
	target.resolved_os = strings.clone(img.resolved_os, allocator)
	target.resolved_arch = strings.clone(img.resolved_arch, allocator)
	target.fell_back_to_amd64 = img.fell_back_to_amd64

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

	if len(img.config.labels) > 0 {
		ilabels := make([]Container_Label, len(img.config.labels), allocator)
		for l, i in img.config.labels {
			ilabels[i] = Container_Label{
				key   = strings.clone(l.key, allocator),
				value = strings.clone(l.value, allocator),
			}
		}
		target.image_labels = ilabels
	}
	if len(img.config.exposed_ports) > 0 {
		eports := make([]string, len(img.config.exposed_ports), allocator)
		for ep, i in img.config.exposed_ports {
			eports[i] = strings.clone(ep, allocator)
		}
		target.exposed_ports = eports
	}
	if img.config.has_healthcheck && len(img.config.healthcheck.test) > 0 {
		t := make([]string, len(img.config.healthcheck.test), allocator)
		for s, i in img.config.healthcheck.test {
			t[i] = strings.clone(s, allocator)
		}
		target.has_healthcheck = true
		target.healthcheck = oci.Healthcheck_Config{
			test           = t,
			interval       = img.config.healthcheck.interval,
			timeout        = img.config.healthcheck.timeout,
			start_period   = img.config.healthcheck.start_period,
			start_interval = img.config.healthcheck.start_interval,
			retries        = img.config.healthcheck.retries,
		}
	}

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
		print_subcommand_usage_err("pull [-q|--quiet] [--progress auto|plain|json|quiet] [--platform linux/arm64|linux/amd64] <image>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("pull [-q|--quiet] [--progress auto|plain|json|quiet] [--platform linux/arm64|linux/amd64] <image>", "Pull an OCI image (linux/arm64 or linux/amd64) and materialize its cached ext2 rootfs.")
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

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)
	protected := collect_protected_rootfs_paths(cdir, is_pid_alive, context.allocator)
	defer destroy_protected_rootfs_paths(protected, context.allocator)

	eff_progress := resolve_progress_mode(opts.progress_mode, opts.has_progress_mode)
	reporter := progress_reporter_init_stdout(opts.quiet, eff_progress)
	pull_opts := progress_pull_options(&reporter)
	pull_opts.target_os = opts.target_os
	pull_opts.target_arch = opts.target_arch
	pull_opts.platform_explicit = opts.platform_explicit
	pull_opts.protected_rootfs_paths = protected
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

	if pulled.fell_back_to_amd64 && !opts.quiet {
		fmt.eprintln(AMD64_FALLBACK_NOTICE)
	}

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

	resolved_plat := oci.canonical_platform(pulled.resolved_os, pulled.resolved_arch)
	if len(resolved_plat) == 0 {
		resolved_plat = opts.platform
	}
	fmt.printf("Pulled %s%s%s (%s)\n", disp, sep, tag_or_dig, resolved_plat)
	fmt.printf("Digest: %s\n", pulled.manifest_digest)
	fmt.printf("Layers: %d (%d blobs downloaded, %d cached)\n", len(pulled.layer_digests), pulled.blobs_downloaded, pulled.blobs_cached)
	fmt.printf("Rootfs: %s (%s)\n", rootfs_sz, rootfs_state)
	return 0
}

cmd_images :: proc(args: []string) -> int {
	opts, ok := parse_images_args(args, context.allocator)
	defer destroy_images_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown images option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("images [-q|--quiet] [--no-trunc] [-f|--filter <key=value>] [--format <template>] [repository]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("images [-q|--quiet] [--no-trunc] [-f|--filter <key=value>] [--format <template>] [repository]", "List locally cached OCI images.")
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
		out, err_msg, fok := format_images_output_checked(nil, opts, -1, context.allocator)
		if !fok {
			defer delete(err_msg)
			fmt.eprintf("error: %s\n", err_msg)
			return 1
		}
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

	out, err_msg, fok := format_images_output_checked(summaries, opts, -1, context.allocator)
	if !fok {
		defer delete(err_msg)
		fmt.eprintf("error: %s\n", err_msg)
		return 1
	}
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
		print_subcommand_usage_err("rmi [-f|--force] <image...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("rmi [-f|--force] <image...>", "Remove one or more cached OCI images and garbage-collect unreferenced blobs and rootfs images.")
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

	outcomes, code := remove_images_from_store(&store, opts.refs[:], opts.force, context.allocator, protected)
	defer destroy_rmi_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if !o.removed {
			fmt.eprintf("error: %s\n", o.err_msg)
			continue
		}
		fmt.printf("Untagged: %s\n", o.ref_str)
		if o.blobs_removed > 0 || o.rootfs_removed || o.tmp_removed > 0 || o.bytes_freed > 0 {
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

IMAGE_USAGE_TEMPLATE :: `Usage: {PROG} image <ls|rm|tag|push|inspect|prune> [options]
  {PROG} image ls [-q|--quiet] [--no-trunc] [-f|--filter <k=v>] [--format <tpl>] [repository]
  {PROG} image rm [-f|--force] <image...>
  {PROG} image tag <source_image> <target_image>
  {PROG} image push [-q|--quiet] [--progress auto|plain|json|quiet] <image>
  {PROG} image inspect [-f|--format <tpl>] <image...>
  {PROG} image prune [-a|--all] [-f|--force]`

format_image_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(IMAGE_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_image :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		out := format_image_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}
	switch args[0] {
	case "ls", "list":
		return cmd_images(args[1:])
	case "rm", "remove":
		return cmd_rmi(args[1:])
	case "tag":
		return cmd_tag(args[1:])
	case "push":
		return cmd_push(args[1:])
	case "inspect":
		return cmd_inspect(args[1:], .Image_Only)
	case "prune":
		return cmd_image_prune(args[1:])
	case:
		fmt.eprintf("error: unknown image subcommand '%s' (supported: ls, rm, tag, push, inspect, prune)\n", args[0])
		return 2
	}
}

// =============================================================================
// CLI Subcommands: dokar login, dokar logout, dokar push
// =============================================================================

@(private)
read_line_from_stdin :: proc(allocator := context.allocator) -> (line: string, ok: bool) {
	buf := make([dynamic]u8, 0, 128, allocator)
	b: [1]u8
	defer b[0] = 0
	read_any := false
	for {
		n, rerr := os.read(os.stdin, b[:])
		if n > 0 {
			read_any = true
			if b[0] == '\n' {
				break
			}
			append(&buf, b[0])
			if len(buf) >= 64 * 1024 {
				break
			}
		} else {
			if rerr != nil && !read_any {
				if len(buf) > 0 do mem.zero_explicit(raw_data(buf[:]), len(buf))
				delete(buf)
				return "", false
			}
			break
		}
	}
	for len(buf) > 0 && buf[len(buf) - 1] == '\r' {
		pop(&buf)
	}
	return string(buf[:]), read_any || len(buf) > 0
}

@(private)
read_all_stdin_trimmed_eol :: proc(allocator := context.allocator) -> (data: string, ok: bool) {
	buf := make([dynamic]u8, 0, 256, allocator)
	chunk: [1024]u8
	defer mem.zero_explicit(&chunk[0], len(chunk))
	for {
		n, rerr := os.read(os.stdin, chunk[:])
		if n > 0 {
			append(&buf, ..chunk[:n])
			if len(buf) >= 64 * 1024 {
				break
			}
		}
		if n <= 0 || rerr != nil {
			break
		}
	}
	for len(buf) > 0 && (buf[len(buf) - 1] == '\n' || buf[len(buf) - 1] == '\r') {
		pop(&buf)
	}
	return string(buf[:]), true
}

@(private)
read_password_noecho :: proc(allocator := context.allocator) -> (pass: string, ok: bool) {
	orig: posix.termios
	restored := false
	is_tty := bool(posix.isatty(posix.STDIN_FILENO))
	if is_tty && posix.tcgetattr(posix.STDIN_FILENO, &orig) == .OK {
		noecho := orig
		noecho.c_lflag -= {.ECHO}
		if posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &noecho) == .OK {
			restored = true
		}
	}
	defer if restored {
		_ = posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &orig)
		fmt.eprintln("")
	}
	return read_line_from_stdin(allocator)
}

cmd_login :: proc(args: []string) -> int {
	opts, ok := parse_login_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown login option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("login [-u|--username <user>] [-p|--password <pass> | --password-stdin] [SERVER]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("login [-u|--username <user>] [-p|--password <pass> | --password-stdin] [SERVER]", "Authenticate with an OCI/Docker container registry (defaults to Docker Hub).")
		return 0
	}

	scheme, host, cfg_key, sok := oci.parse_login_server(opts.server, false, context.allocator)
	if !sok {
		fmt.eprintf("error: invalid registry server '%s'\n", opts.server)
		return 2
	}
	defer delete(scheme)
	defer delete(host)
	defer delete(cfg_key)

	username := opts.username
	owned_username := false
	defer if owned_username do delete(username)

	password := opts.password
	owned_password := false
	defer if owned_password {
		if len(password) > 0 {
			mem.zero_explicit(raw_data(password), len(password))
		}
		delete(password)
	}

	if opts.has_password {
		fmt.eprintln("WARNING! Using --password via the CLI is insecure. Use --password-stdin.")
	}

	if !opts.has_username {
		if !bool(posix.isatty(posix.STDIN_FILENO)) {
			fmt.eprintln("error: cannot perform an interactive login from a non-TTY device (pass -u and --password-stdin)")
			return 1
		}
		fmt.eprint("Username: ")
		u_in, u_ok := read_line_from_stdin(context.allocator)
		if !u_ok || len(strings.trim_space(u_in)) == 0 {
			delete(u_in)
			fmt.eprintln("error: username cannot be empty")
			return 1
		}
		username = strings.trim_space(u_in)
		if username != u_in {
			trimmed := strings.clone(username)
			delete(u_in)
			username = trimmed
		}
		owned_username = true
	}

	if opts.password_stdin {
		p_in, p_ok := read_all_stdin_trimmed_eol(context.allocator)
		if !p_ok || len(p_in) == 0 {
			if len(p_in) > 0 do mem.zero_explicit(raw_data(p_in), len(p_in))
			delete(p_in)
			fmt.eprintln("error: password read from stdin is empty")
			return 1
		}
		password = p_in
		owned_password = true
	} else if !opts.has_password {
		if !bool(posix.isatty(posix.STDIN_FILENO)) {
			fmt.eprintln("error: cannot read password interactively from a non-TTY device (use --password-stdin)")
			return 1
		}
		fmt.eprint("Password: ")
		p_in, p_ok := read_password_noecho(context.allocator)
		if !p_ok || len(p_in) == 0 {
			if len(p_in) > 0 do mem.zero_explicit(raw_data(p_in), len(p_in))
			delete(p_in)
			fmt.eprintln("error: password cannot be empty")
			return 1
		}
		password = p_in
		owned_password = true
	}

	verr := oci.verify_registry_login(opts.server, username, password, oci.Login_Options{
		insecure_http = scheme == "http",
	})
	if verr != .None {
		fmt.eprintf("error: login to %s failed: %s\n", cfg_key, oci.oci_error_string(verr))
		return 1
	}

	serr := oci.save_docker_config_credentials(host, username, password)
	if serr != .None {
		fmt.eprintf("error: failed to save credentials for %s: %s\n", cfg_key, oci.oci_error_string(serr))
		return 1
	}

	fmt.println("Login Succeeded")
	return 0
}

cmd_logout :: proc(args: []string) -> int {
	opts, ok := parse_logout_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown logout option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("logout [SERVER]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("logout [SERVER]", "Remove stored credentials for an OCI/Docker registry (defaults to Docker Hub).")
		return 0
	}

	scheme, host, cfg_key, sok := oci.parse_login_server(opts.server, false, context.allocator)
	if !sok {
		fmt.eprintf("error: invalid registry server '%s'\n", opts.server)
		return 2
	}
	defer delete(scheme)
	defer delete(host)
	defer delete(cfg_key)

	fmt.printf("Removing login credentials for %s\n", cfg_key)
	if rerr := oci.remove_docker_config_credentials(host); rerr != .None {
		fmt.eprintf("error: failed to remove credentials for %s: %s\n", cfg_key, oci.oci_error_string(rerr))
		return 1
	}
	return 0
}

cmd_push :: proc(args: []string) -> int {
	opts, ok := parse_push_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown push option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("push [-q|--quiet] [--progress auto|plain|json|quiet] <image>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("push [-q|--quiet] [--progress auto|plain|json|quiet] <image>", "Push a locally cached or built OCI image to a container registry.")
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
	push_opts := progress_push_options(&reporter)
	pushed, perr := oci.push_image(&store, opts.image_ref, push_opts)
	progress_reporter_finish(&reporter)
	if perr != .None {
		fmt.eprintf("error: failed to push '%s': %s\n", opts.image_ref, oci.oci_error_string(perr))
		if perr == .Image_Not_Cached {
			fmt.eprintf("  hint: build or tag '%s' locally first (e.g. '%s tag <src> %s')\n", opts.image_ref, cli_prog_name(), opts.image_ref)
		} else {
			hint := oci_actionable_hint(perr, opts.image_ref)
			if len(hint) > 0 {
				fmt.eprintf("  hint: %s\n", hint)
				delete(hint)
			}
		}
		return 1
	}
	defer oci.pushed_image_destroy(&pushed)

	if opts.quiet {
		fmt.println(pushed.manifest_digest)
		return 0
	}

	if reporter.json_mode {
		progress_reporter_emit_push_complete(
			&reporter,
			pushed.ref.canonical,
			pushed.manifest_digest,
			pushed.layers_total,
			pushed.blobs_uploaded,
			pushed.blobs_skipped,
			pushed.bytes_uploaded,
		)
		return 0
	}

	tag_or_dig := oci.image_ref_manifest_reference(pushed.ref)
	fmt.printf("%s: digest: %s size: %d\n", tag_or_dig, pushed.manifest_digest, pushed.manifest_size)
	return 0
}
