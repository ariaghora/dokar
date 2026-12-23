package dokar

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

import "build"
import "oci"

// =============================================================================
// `dokar system df` — Daemonless Sparse-Aware Disk Usage Reporting
// =============================================================================

System_DF_CLI_Options :: struct {
	verbose:   bool,
	format:    string,
	show_help: bool,
	err_msg:   string,
}

System_DF_Category :: struct {
	type_name:         string,
	total_count:       int,
	active_count:      int,
	size_bytes:        u64,
	reclaimable_bytes: u64,
}

System_DF_Image_Entry :: struct {
	repository:      string,
	tag:             string,
	image_id:        string,
	pulled_at:       i64,
	size_bytes:      u64,
	shared_bytes:    u64,
	unique_bytes:    u64,
	container_count: int,
}

System_DF_Container_Entry :: struct {
	id:            string,
	image:         string,
	command:       string,
	local_volumes: int,
	size_bytes:    u64,
	created_unix:  i64,
	finished_unix: i64,
	status:        string,
	health_status: string,
	exit_code:     int,
	name:          string,
	active:        bool,
}

System_DF_Volume_Entry :: struct {
	name:       string,
	links:      int,
	size_bytes: u64,
}

System_DF_Build_Cache_Entry :: struct {
	id:         string,
	cache_type: string,
	size_bytes: u64,
	mtime_unix: i64,
	atime_unix: i64,
	in_use:     bool,
}

System_DF_Report :: struct {
	images_summary:      System_DF_Category,
	containers_summary:  System_DF_Category,
	volumes_summary:     System_DF_Category,
	build_cache_summary: System_DF_Category,

	images:      []System_DF_Image_Entry,
	containers:  []System_DF_Container_Entry,
	volumes:     []System_DF_Volume_Entry,
	build_cache: []System_DF_Build_Cache_Entry,
}

destroy_system_df_report :: proc(r: ^System_DF_Report, allocator := context.allocator) {
	for img in r.images {
		delete(img.repository, allocator)
		delete(img.tag, allocator)
		delete(img.image_id, allocator)
	}
	delete(r.images, allocator)

	for c in r.containers {
		delete(c.id, allocator)
		delete(c.image, allocator)
		delete(c.command, allocator)
		delete(c.status, allocator)
		delete(c.health_status, allocator)
		delete(c.name, allocator)
	}
	delete(r.containers, allocator)

	for v in r.volumes {
		delete(v.name, allocator)
	}
	delete(r.volumes, allocator)

	for b in r.build_cache {
		delete(b.id, allocator)
		delete(b.cache_type, allocator)
	}
	delete(r.build_cache, allocator)

	r^ = {}
}

// =============================================================================
// CLI Argument Parser
// =============================================================================

parse_system_df_args :: proc(args: []string) -> (opts: System_DF_CLI_Options, ok: bool) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch {
		case arg == "-h" || arg == "--help":
			opts.show_help = true
			return opts, true
		case arg == "-v" || arg == "--verbose":
			opts.verbose = true
		case arg == "--format":
			if i + 1 >= len(args) {
				opts.err_msg = "--format requires a value"
				return opts, false
			}
			i += 1
			opts.format = args[i]
		case strings.has_prefix(arg, "--format="):
			opts.format = arg[len("--format="):]
		case:
			opts.err_msg = arg
			return opts, false
		}
	}
	return opts, true
}

// =============================================================================
// Sparse-Aware Disk Measurement with (st_dev, st_ino) Hardlink Deduplication
// =============================================================================

@(private = "file")
DF_Inode_Key :: struct {
	dev: u64,
	ino: u64,
}

@(private = "file")
df_stat_allocated_bytes :: proc(st: posix.stat_t, seen: ^map[DF_Inode_Key]struct{}) -> u64 {
	if posix.S_ISDIR(st.st_mode) {
		return 0
	}
	if st.st_ino != 0 && seen != nil {
		key := DF_Inode_Key{
			dev = u64(st.st_dev),
			ino = u64(st.st_ino),
		}
		if key in seen^ {
			return 0
		}
		seen^[key] = {}
	}
	if st.st_blocks >= 0 {
		return u64(st.st_blocks) * 512
	}
	if st.st_size > 0 {
		return u64(st.st_size)
	}
	return 0
}

@(private = "file")
df_mark_file_inode :: proc(path: string, seen: ^map[DF_Inode_Key]struct{}, scratch: mem.Allocator) {
	if len(path) == 0 || seen == nil {
		return
	}
	cpath := strings.clone_to_cstring(path, scratch)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK || posix.S_ISDIR(st.st_mode) {
		return
	}
	if st.st_ino != 0 {
		seen^[DF_Inode_Key{dev = u64(st.st_dev), ino = u64(st.st_ino)}] = {}
	}
}

@(private = "file")
df_allocated_file_bytes :: proc(path: string, seen: ^map[DF_Inode_Key]struct{}, scratch: mem.Allocator) -> u64 {
	if len(path) == 0 {
		return 0
	}
	cpath := strings.clone_to_cstring(path, scratch)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {
		return 0
	}
	return df_stat_allocated_bytes(st, seen)
}

@(private = "file")
df_measure_path_allocated_bytes :: proc(
	path: string,
	seen: ^map[DF_Inode_Key]struct{},
	scratch: mem.Allocator,
) -> u64 {
	if len(path) == 0 {
		return 0
	}
	cpath := strings.clone_to_cstring(path, scratch)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {
		return 0
	}
	if !posix.S_ISDIR(st.st_mode) {
		return df_stat_allocated_bytes(st, seen)
	}
	entries, derr := os.read_all_directory_by_path(path, scratch)
	if derr != nil {
		return 0
	}
	total: u64 = 0
	for fi in entries {
		full := join_dir_file(path, fi.name, scratch)
		total += df_measure_path_allocated_bytes(full, seen, scratch)
	}
	return total
}

// =============================================================================
// Human Size & Reclaimable Formatting (Docker CLI Readability)
// =============================================================================

@(private = "file")
df_format_unit_val :: proc(val: f64, unit: string, allocator: mem.Allocator) -> string {
	buf: [32]u8
	raw: string
	if val < 10.0 {
		raw = fmt.bprintf(buf[:], "%.2f", val)
	} else if val < 100.0 {
		raw = fmt.bprintf(buf[:], "%.1f", val)
	} else {
		raw = fmt.bprintf(buf[:], "%.0f", val)
	}
	if strings.index_byte(raw, '.') >= 0 {
		end := len(raw)
		for end > 0 && raw[end - 1] == '0' {
			end -= 1
		}
		if end > 0 && raw[end - 1] == '.' {
			end -= 1
		}
		raw = raw[:end]
	}
	return fmt.aprintf("%s%s", raw, unit, allocator = allocator)
}

format_df_size :: proc(bytes: u64, allocator := context.allocator) -> string {
	if bytes == 0 {
		return strings.clone("0B", allocator)
	}
	if bytes < 1000 {
		return fmt.aprintf("%dB", bytes, allocator = allocator)
	}
	f := f64(bytes)
	if f < 999_500.0 {
		return df_format_unit_val(f / 1_000.0, "KB", allocator)
	}
	if f < 999_500_000.0 {
		return df_format_unit_val(f / 1_000_000.0, "MB", allocator)
	}
	if f < 999_500_000_000.0 {
		return df_format_unit_val(f / 1_000_000_000.0, "GB", allocator)
	}
	return df_format_unit_val(f / 1_000_000_000_000.0, "TB", allocator)
}

format_df_reclaimable :: proc(reclaimable: u64, total: u64, allocator := context.allocator) -> string {
	sz := format_df_size(reclaimable, allocator)
	if total == 0 {
		return sz
	}
	defer delete(sz, allocator)
	eff := min(reclaimable, total)
	pct := int((f64(eff) * 100.0) / f64(total) + 0.5)
	if pct < 0 do pct = 0
	if pct > 100 do pct = 100
	return fmt.aprintf("%s (%d%%)", sz, pct, allocator = allocator)
}

// =============================================================================
// Disk Usage Collection from $DOKAR_HOME (Daemonless, Read-Only)
// =============================================================================

@(private = "file")
df_count_containers_referencing_image :: proc(
	store: ^oci.Store,
	canonical_ref: string,
	display_name: string,
	manifest_digest: string,
	containers: []Container_Record,
	scratch: mem.Allocator,
) -> int {
	rpath, has_rpath := oci.rootfs_image_path(store, manifest_digest, scratch)
	count := 0
	for c in containers {
		matched := false
		if len(c.image) > 0 {
			if c.image == canonical_ref || c.image == display_name || c.image == manifest_digest {
				matched = true
			} else if pref, perr := oci.parse_image_ref(c.image, scratch); perr == .None {
				matched = (pref.canonical == canonical_ref)
			}
		}
		if !matched && has_rpath {
			if c.base_rootfs_path == rpath || c.rootfs_path == rpath {
				matched = true
			}
		}
		if matched {
			count += 1
		}
	}
	return count
}

collect_system_df_in_dir :: proc(
	data_dir: string,
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> System_DF_Report {
	report := System_DF_Report{
		images_summary      = System_DF_Category{type_name = "Images"},
		containers_summary  = System_DF_Category{type_name = "Containers"},
		volumes_summary     = System_DF_Category{type_name = "Local Volumes"},
		build_cache_summary = System_DF_Category{type_name = "Build Cache"},
	}

	trimmed_root := trim_trailing_slashes(data_dir)
	if len(trimmed_root) == 0 || !os.is_dir(trimmed_root) {
		return report
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	oci_dir := join_dir_file(trimmed_root, "oci", a)
	run_dir := join_dir_file(trimmed_root, "run", a)
	containers_dir := join_dir_file(run_dir, "containers", a)
	storage_root := join_dir_file(trimmed_root, "containers", a)
	volumes_dir := join_dir_file(trimmed_root, "volumes", a)
	build_cache_dir := join_dir_file(trimmed_root, "build-cache", a)

	// Load tracked containers once (used by Containers, Images, and Local Volumes).
	containers := list_all_containers_with(containers_dir, alive_fn, a)

	// -------------------------------------------------------------------------
	// 1. Containers (allocated bytes under containers/ + run/)
	// -------------------------------------------------------------------------
	seen_containers := make(map[DF_Inode_Key]struct{}, 64, a)
	cont_entries := make([dynamic]System_DF_Container_Entry, 0, len(containers), allocator)
	cont_running_flags := make([]bool, len(containers), a)
	cont_sizes := make([]u64, len(containers), a)
	cont_active_count := 0
	cont_reclaimable: u64 = 0

	for c, i in containers {
		running := c.status != "exited" && (alive_fn(c.pid) if alive_fn != nil else is_pid_alive(c.pid))
		cont_running_flags[i] = running
		if running {
			cont_active_count += 1
		}
	}

	measure_container_files :: proc(
		c: Container_Record,
		containers_dir: string,
		storage_root: string,
		seen: ^map[DF_Inode_Key]struct{},
		scratch: mem.Allocator,
	) -> u64 {
		sz: u64 = 0
		json_path := fmt.aprintf("%s/%s.json", containers_dir, c.id, allocator = scratch)
		sz += df_allocated_file_bytes(json_path, seen, scratch)
		sdir := container_storage_dir(storage_root, c.id, scratch)
		if len(sdir) > 0 && os.is_dir(sdir) {
			sz += df_measure_path_allocated_bytes(sdir, seen, scratch)
		}
		if len(c.log_path) > 0 {
			sz += df_allocated_file_bytes(c.log_path, seen, scratch)
		}
		if c.rootfs_owned && len(c.rootfs_path) > 0 {
			sz += df_allocated_file_bytes(c.rootfs_path, seen, scratch)
		}
		if len(c.exec_sock_path) > 0 {
			sz += df_allocated_file_bytes(c.exec_sock_path, seen, scratch)
		}
		return sz
	}

	// Measure running containers first so any shared hardlink is attributed to active storage.
	cont_total: u64 = 0
	for c, i in containers {
		if !cont_running_flags[i] do continue
		sz := measure_container_files(c, containers_dir, storage_root, &seen_containers, a)
		cont_sizes[i] = sz
		cont_total += sz
	}
	for c, i in containers {
		if cont_running_flags[i] do continue
		sz := measure_container_files(c, containers_dir, storage_root, &seen_containers, a)
		cont_sizes[i] = sz
		cont_total += sz
		cont_reclaimable += sz
	}
	// Sweep remaining files under containers/ + run/ (deduplicated via seen_containers).
	if os.is_dir(storage_root) {
		cont_total += df_measure_path_allocated_bytes(storage_root, &seen_containers, a)
	}
	if os.is_dir(run_dir) {
		cont_total += df_measure_path_allocated_bytes(run_dir, &seen_containers, a)
	}

	for c, i in containers {
		local_vols := 0
		for m in c.mounts {
			if m.kind == .Volume {
				local_vols += 1
			}
		}
		eff_state := container_effective_status(c)
		append(&cont_entries, System_DF_Container_Entry{
			id            = strings.clone(c.id, allocator),
			image         = strings.clone(c.image, allocator),
			command       = strings.clone(c.command, allocator),
			local_volumes = local_vols,
			size_bytes    = cont_sizes[i],
			created_unix  = c.created_unix,
			finished_unix = c.finished_unix,
			status        = strings.clone(eff_state, allocator),
			health_status = strings.clone(c.health.status, allocator),
			exit_code     = c.exit_code,
			name          = strings.clone(c.name, allocator),
			active        = cont_running_flags[i],
		})
	}

	report.containers = cont_entries[:]
	report.containers_summary = System_DF_Category{
		type_name         = "Containers",
		total_count       = len(containers),
		active_count      = cont_active_count,
		size_bytes        = cont_total,
		reclaimable_bytes = min(cont_reclaimable, cont_total),
	}

	// -------------------------------------------------------------------------
	// 2. Images (allocated bytes under oci/)
	// -------------------------------------------------------------------------
	img_entries := make([dynamic]System_DF_Image_Entry, 0, 8, allocator)
	img_active_count := 0
	img_total: u64 = 0
	img_reclaimable: u64 = 0

	if os.is_dir(oci_dir) {
		seen_oci_total := make(map[DF_Inode_Key]struct{}, 64, a)
		img_total = df_measure_path_allocated_bytes(oci_dir, &seen_oci_total, a)

		// Mark active (non-reclaimable) OCI artifacts.
		seen_oci_protected := make(map[DF_Inode_Key]struct{}, 64, a)
		index_path := join_dir_file(oci_dir, "index.dat", a)
		index_lock_path := join_dir_file(oci_dir, "index.lock", a)
		df_mark_file_inode(index_path, &seen_oci_protected, a)
		df_mark_file_inode(index_lock_path, &seen_oci_protected, a)

		// Any container base_rootfs_path / rootfs_path pointing into oci/ is protected.
		for c in containers {
			if len(c.base_rootfs_path) > 0 && strings.has_prefix(c.base_rootfs_path, oci_dir) {
				df_mark_file_inode(c.base_rootfs_path, &seen_oci_protected, a)
			}
			if len(c.rootfs_path) > 0 && strings.has_prefix(c.rootfs_path, oci_dir) {
				df_mark_file_inode(c.rootfs_path, &seen_oci_protected, a)
			}
		}

		// Only open oci.Store when index.dat exists so `system df` never creates directories/files.
		if os.is_file(index_path) {
			if store, serr := oci.store_open(oci_dir, a); serr == .None {
				defer oci.store_close(&store)
				n_imgs := len(store.index.entries)

				// Collect deduplicated on-disk artifact paths per image and global ref counts.
				per_img_paths := make([][]string, n_imgs, a)
				per_img_active_cnt := make([]int, n_imgs, a)
				per_img_display := make([]string, n_imgs, a)
				artifact_refs := make(map[string]int, max(n_imgs * 4, 16), a)

				for idx := 0; idx < n_imgs; idx += 1 {
					e := store.index.entries[idx]
					tmp_ref := oci.Image_Ref{
						registry   = e.registry,
						repository = e.repository,
						tag        = e.tag,
					}
					dname := oci.image_ref_display_name(tmp_ref, a)
					per_img_display[idx] = dname

					c_cnt := df_count_containers_referencing_image(
						&store,
						e.canonical_ref,
						dname,
						e.manifest_digest,
						containers,
						a,
					)
					per_img_active_cnt[idx] = c_cnt
					if c_cnt > 0 {
						img_active_count += 1
					}

					local_seen := make(map[string]struct{}, 8, a)
					paths := make([dynamic]string, 0, 8, a)
					add_artifact :: proc(
						p: string,
						local_seen: ^map[string]struct{},
						paths: ^[dynamic]string,
						artifact_refs: ^map[string]int,
					) {
						if len(p) == 0 || p in local_seen^ {
							return
						}
						local_seen^[p] = {}
						append(paths, p)
						artifact_refs^[p] = (artifact_refs^[p] if p in artifact_refs^ else 0) + 1
					}

					if p, pok := oci.store_blob_path(&store, e.manifest_digest, a); pok {
						add_artifact(p, &local_seen, &paths, &artifact_refs)
					}
					if p, pok := oci.store_blob_path(&store, e.config_digest, a); pok {
						add_artifact(p, &local_seen, &paths, &artifact_refs)
					}
					lstart := int(e.layer_start)
					lcnt := int(e.layer_count)
					for j := 0; j < lcnt && lstart + j < len(store.index.layer_digests); j += 1 {
						if p, pok := oci.store_blob_path(&store, store.index.layer_digests[lstart + j], a); pok {
							add_artifact(p, &local_seen, &paths, &artifact_refs)
						}
					}
					if rp, rpok := oci.rootfs_image_path(&store, e.manifest_digest, a); rpok {
						add_artifact(rp, &local_seen, &paths, &artifact_refs)
					}

					per_img_paths[idx] = paths[:]

					if c_cnt > 0 {
						for p in paths {
							df_mark_file_inode(p, &seen_oci_protected, a)
						}
					}
				}

				// Build per-image verbose rows (shared vs unique allocated bytes).
				for idx := 0; idx < n_imgs; idx += 1 {
					e := store.index.entries[idx]
					img_inode_seen := make(map[DF_Inode_Key]struct{}, 8, a)
					shared_sz: u64 = 0
					unique_sz: u64 = 0
					for p in per_img_paths[idx] {
						sz := df_allocated_file_bytes(p, &img_inode_seen, a)
						if artifact_refs[p] > 1 {
							shared_sz += sz
						} else {
							unique_sz += sz
						}
					}
					dig := e.manifest_digest if len(e.manifest_digest) > 0 else e.config_digest
					repo := per_img_display[idx] if len(per_img_display[idx]) > 0 else (e.repository if len(e.repository) > 0 else "<none>")
					tag := e.tag if len(e.tag) > 0 else "<none>"
					id_s := format_image_id(dig, false)

					append(&img_entries, System_DF_Image_Entry{
						repository      = strings.clone(repo, allocator),
						tag             = strings.clone(tag, allocator),
						image_id        = strings.clone(id_s, allocator),
						pulled_at       = e.pulled_at,
						size_bytes      = shared_sz + unique_sz,
						shared_bytes    = shared_sz,
						unique_bytes    = unique_sz,
						container_count = per_img_active_cnt[idx],
					})
				}

				slice.sort_by(img_entries[:], proc(x, y: System_DF_Image_Entry) -> bool {
					if x.pulled_at != y.pulled_at {
						return x.pulled_at > y.pulled_at
					}
					if x.repository != y.repository {
						return x.repository < y.repository
					}
					return x.tag < y.tag
				})
			}
		}

		// Measure everything under oci/ NOT in seen_oci_protected as reclaimable.
		img_reclaimable = df_measure_path_allocated_bytes(oci_dir, &seen_oci_protected, a)
	}

	report.images = img_entries[:]
	report.images_summary = System_DF_Category{
		type_name         = "Images",
		total_count       = len(img_entries),
		active_count      = img_active_count,
		size_bytes        = img_total,
		reclaimable_bytes = min(img_reclaimable, img_total),
	}

	// -------------------------------------------------------------------------
	// 3. Local Volumes (allocated bytes under volumes/)
	// -------------------------------------------------------------------------
	vols := list_volumes_in_dir(volumes_dir, a)
	vol_entries := make([dynamic]System_DF_Volume_Entry, 0, len(vols), allocator)
	vol_links := make([]int, len(vols), a)
	vol_sizes := make([]u64, len(vols), a)
	vol_active_count := 0
	vol_total: u64 = 0
	vol_reclaimable: u64 = 0
	seen_vols := make(map[DF_Inode_Key]struct{}, 64, a)

	for v, i in vols {
		links := 0
		for c in containers {
			if container_uses_volume(c, v.name, v.mountpoint) {
				links += 1
			}
		}
		vol_links[i] = links
		if links > 0 {
			vol_active_count += 1
		}
	}

	// Measure mounted volumes first so shared hardlinks aren't attributed to reclaimable.
	for v, i in vols {
		if vol_links[i] == 0 do continue
		vpath := volume_dir_path(volumes_dir, v.name, a)
		sz := df_measure_path_allocated_bytes(vpath, &seen_vols, a)
		vol_sizes[i] = sz
		vol_total += sz
	}
	for v, i in vols {
		if vol_links[i] > 0 do continue
		vpath := volume_dir_path(volumes_dir, v.name, a)
		sz := df_measure_path_allocated_bytes(vpath, &seen_vols, a)
		vol_sizes[i] = sz
		vol_total += sz
		vol_reclaimable += sz
	}
	if os.is_dir(volumes_dir) {
		vol_total += df_measure_path_allocated_bytes(volumes_dir, &seen_vols, a)
	}

	for v, i in vols {
		append(&vol_entries, System_DF_Volume_Entry{
			name       = strings.clone(v.name, allocator),
			links      = vol_links[i],
			size_bytes = vol_sizes[i],
		})
	}

	report.volumes = vol_entries[:]
	report.volumes_summary = System_DF_Category{
		type_name         = "Local Volumes",
		total_count       = len(vols),
		active_count      = vol_active_count,
		size_bytes        = vol_total,
		reclaimable_bytes = min(vol_reclaimable, vol_total),
	}

	// -------------------------------------------------------------------------
	// 4. Build Cache (allocated bytes under build-cache/)
	// -------------------------------------------------------------------------
	bc_entries := make([dynamic]System_DF_Build_Cache_Entry, 0, 8, allocator)
	bc_total: u64 = 0
	bc_active_count := 0
	bc_reclaimable: u64 = 0

	if os.is_dir(build_cache_dir) {
		bc_active := build.is_build_cache_active(build_cache_dir)
		seen_bc := make(map[DF_Inode_Key]struct{}, 64, a)

		if top_entries, derr := os.read_all_directory_by_path(build_cache_dir, a); derr == nil {
			for fi in top_entries {
				name := fi.name
				if strings.has_prefix(name, ".") || name == "cache.lock" {
					continue
				}
				full := join_dir_file(build_cache_dir, name, a)
				if name == "mounts" && fi.type == .Directory {
					if m_entries, merr := os.read_all_directory_by_path(full, a); merr == nil {
						for mfi in m_entries {
							if strings.has_prefix(mfi.name, ".") {
								continue
							}
							mpath := join_dir_file(full, mfi.name, a)
							sz := df_measure_path_allocated_bytes(mpath, &seen_bc, a)
							bc_total += sz
							mtime, atime := df_path_times(mpath, a)
							append(&bc_entries, System_DF_Build_Cache_Entry{
								id         = strings.clone(mfi.name, allocator),
								cache_type = strings.clone("exec.cachemount", allocator),
								size_bytes = sz,
								mtime_unix = mtime,
								atime_unix = atime,
								in_use     = bc_active,
							})
						}
					}
					continue
				}
				if fi.type != .Directory && strings.has_suffix(name, ".json") {
					sz := df_allocated_file_bytes(full, &seen_bc, a)
					bc_total += sz
					mtime, atime := df_path_times(full, a)
					stem := name[:len(name) - len(".json")]
					id_len := min(12, len(stem))
					append(&bc_entries, System_DF_Build_Cache_Entry{
						id         = strings.clone(stem[:id_len], allocator),
						cache_type = strings.clone("regular", allocator),
						size_bytes = sz,
						mtime_unix = mtime,
						atime_unix = atime,
						in_use     = bc_active,
					})
				}
			}
		}

		// Pick up any remaining files (e.g. stale .tmp-*.json) under build-cache/.
		bc_total += df_measure_path_allocated_bytes(build_cache_dir, &seen_bc, a)

		slice.sort_by(bc_entries[:], proc(x, y: System_DF_Build_Cache_Entry) -> bool {
			if x.cache_type != y.cache_type {
				return x.cache_type < y.cache_type
			}
			return x.id < y.id
		})

		if bc_active {
			bc_active_count = len(bc_entries)
			bc_reclaimable = 0
		} else {
			bc_active_count = 0
			bc_reclaimable = bc_total
		}
	}

	report.build_cache = bc_entries[:]
	report.build_cache_summary = System_DF_Category{
		type_name         = "Build Cache",
		total_count       = len(bc_entries),
		active_count      = bc_active_count,
		size_bytes        = bc_total,
		reclaimable_bytes = min(bc_reclaimable, bc_total),
	}

	return report
}

@(private = "file")
df_path_times :: proc(path: string, scratch: mem.Allocator) -> (mtime: i64, atime: i64) {
	cpath := strings.clone_to_cstring(path, scratch)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {
		return 0, 0
	}
	return i64(st.st_mtim.tv_sec), i64(st.st_atim.tv_sec)
}

// =============================================================================
// Formatting: Default Summary Table, Go Templates (--format), and Verbose (-v)
// =============================================================================

@(private = "file")
system_df_table_headers :: proc(alloc: mem.Allocator) -> map[string]string {
	m := make(map[string]string, 8, alloc)
	m["Type"] = "TYPE"
	m["TotalCount"] = "TOTAL"
	m["Active"] = "ACTIVE"
	m["Size"] = "SIZE"
	m["Reclaimable"] = "RECLAIMABLE"
	return m
}

@(private = "file")
build_system_df_row_json :: proc(cat: System_DF_Category, alloc: mem.Allocator) -> json.Value {
	obj := make(json.Object, 8, alloc)
	obj["Type"] = json.String(cat.type_name)
	obj["TotalCount"] = json.String(fmt.aprintf("%d", cat.total_count, allocator = alloc))
	obj["Active"] = json.String(fmt.aprintf("%d", cat.active_count, allocator = alloc))
	obj["Size"] = json.String(format_df_size(cat.size_bytes, alloc))
	obj["Reclaimable"] = json.String(format_df_reclaimable(cat.reclaimable_bytes, cat.size_bytes, alloc))
	return obj
}

@(private = "file")
df_write_aligned_table :: proc(sb: ^strings.Builder, rows: [][]string, alloc: mem.Allocator) {
	if len(rows) == 0 {
		return
	}
	max_cols := 0
	for r in rows {
		if len(r) > max_cols do max_cols = len(r)
	}
	widths := make([]int, max_cols, alloc)
	for r in rows {
		for cell, ci in r {
			w := utf8.rune_count_in_string(cell)
			if w > widths[ci] do widths[ci] = w
		}
	}
	gap :: 3
	for r in rows {
		for cell, ci in r {
			strings.write_string(sb, cell)
			if ci + 1 < len(r) {
				pad := (widths[ci] + gap) - utf8.rune_count_in_string(cell)
				for _ in 0 ..< pad {
					strings.write_byte(sb, ' ')
				}
			}
		}
		strings.write_byte(sb, '\n')
	}
}

@(private = "file")
df_format_ago :: proc(unix_ts: i64, now_unix: i64, alloc: mem.Allocator) -> string {
	if unix_ts <= 0 {
		return "N/A"
	}
	span := format_relative_span(now_unix - unix_ts, alloc)
	return fmt.aprintf("%s ago", span, allocator = alloc)
}

@(private = "file")
format_system_df_verbose :: proc(
	report: System_DF_Report,
	now_unix: i64,
	allocator := context.allocator,
) -> string {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	sb := strings.builder_make(allocator)

	// 1. Images space usage
	strings.write_string(&sb, "Images space usage:\n\n")
	img_rows := make([][]string, len(report.images) + 1, a)
	img_hdr := make([]string, 8, a)
	img_hdr[0] = "REPOSITORY"
	img_hdr[1] = "TAG"
	img_hdr[2] = "IMAGE ID"
	img_hdr[3] = "CREATED"
	img_hdr[4] = "SIZE"
	img_hdr[5] = "SHARED SIZE"
	img_hdr[6] = "UNIQUE SIZE"
	img_hdr[7] = "CONTAINERS"
	img_rows[0] = img_hdr
	for img, i in report.images {
		row := make([]string, 8, a)
		row[0] = img.repository
		row[1] = img.tag
		row[2] = img.image_id
		row[3] = df_format_ago(img.pulled_at, now_unix, a)
		row[4] = format_df_size(img.size_bytes, a)
		row[5] = format_df_size(img.shared_bytes, a)
		row[6] = format_df_size(img.unique_bytes, a)
		row[7] = fmt.aprintf("%d", img.container_count, allocator = a)
		img_rows[i + 1] = row
	}
	df_write_aligned_table(&sb, img_rows, a)

	// 2. Containers space usage
	strings.write_string(&sb, "\nContainers space usage:\n\n")
	c_rows := make([][]string, len(report.containers) + 1, a)
	c_hdr := make([]string, 8, a)
	c_hdr[0] = "CONTAINER ID"
	c_hdr[1] = "IMAGE"
	c_hdr[2] = "COMMAND"
	c_hdr[3] = "LOCAL VOLUMES"
	c_hdr[4] = "SIZE"
	c_hdr[5] = "CREATED"
	c_hdr[6] = "STATUS"
	c_hdr[7] = "NAMES"
	c_rows[0] = c_hdr
	for c, i in report.containers {
		status_s: string
		if c.status == "exited" {
			fin := c.finished_unix if c.finished_unix > 0 else c.created_unix
			fin_span := format_relative_span(now_unix - fin, a)
			status_s = fmt.aprintf("Exited (%d) %s ago", c.exit_code, fin_span, allocator = a)
		} else if c.status == "created" {
			status_s = "Created"
		} else {
			span := format_relative_span(now_unix - c.created_unix, a)
			status_s = format_running_status_with_health(span, c.health_status, a)
		}
		row := make([]string, 8, a)
		row[0] = c.id
		row[1] = c.image
		row[2] = format_quoted_command(c.command, false, a)
		row[3] = fmt.aprintf("%d", c.local_volumes, allocator = a)
		row[4] = format_df_size(c.size_bytes, a)
		row[5] = df_format_ago(c.created_unix, now_unix, a)
		row[6] = status_s
		row[7] = c.name
		c_rows[i + 1] = row
	}
	df_write_aligned_table(&sb, c_rows, a)

	// 3. Local Volumes space usage
	strings.write_string(&sb, "\nLocal Volumes space usage:\n\n")
	v_rows := make([][]string, len(report.volumes) + 1, a)
	v_hdr := make([]string, 3, a)
	v_hdr[0] = "VOLUME NAME"
	v_hdr[1] = "LINKS"
	v_hdr[2] = "SIZE"
	v_rows[0] = v_hdr
	for v, i in report.volumes {
		row := make([]string, 3, a)
		row[0] = v.name
		row[1] = fmt.aprintf("%d", v.links, allocator = a)
		row[2] = format_df_size(v.size_bytes, a)
		v_rows[i + 1] = row
	}
	df_write_aligned_table(&sb, v_rows, a)

	// 4. Build cache usage
	bc_sz := format_df_size(report.build_cache_summary.size_bytes, a)
	fmt.sbprintf(&sb, "\nBuild cache usage: %s\n\n", bc_sz)
	b_rows := make([][]string, len(report.build_cache) + 1, a)
	b_hdr := make([]string, 7, a)
	b_hdr[0] = "CACHE ID"
	b_hdr[1] = "CACHE TYPE"
	b_hdr[2] = "SIZE"
	b_hdr[3] = "CREATED"
	b_hdr[4] = "LAST USED"
	b_hdr[5] = "USAGE"
	b_hdr[6] = "SHARED"
	b_rows[0] = b_hdr
	for b, i in report.build_cache {
		last_ts := b.atime_unix if b.atime_unix > 0 else b.mtime_unix
		row := make([]string, 7, a)
		row[0] = b.id
		row[1] = b.cache_type
		row[2] = format_df_size(b.size_bytes, a)
		row[3] = df_format_ago(b.mtime_unix, now_unix, a)
		row[4] = df_format_ago(last_ts, now_unix, a)
		row[5] = "1"
		row[6] = "false"
		b_rows[i + 1] = row
	}
	df_write_aligned_table(&sb, b_rows, a)

	return strings.to_string(sb)
}

format_system_df_output_checked :: proc(
	report: System_DF_Report,
	opts: System_DF_CLI_Options,
	now_unix: i64,
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	if len(opts.format) > 0 {
		tmpl, perr, pok := template_parse(opts.format, allocator)
		if !pok {
			return "", perr, false
		}
		defer template_destroy(&tmpl)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)

		headers := system_df_table_headers(a)
		cats := [4]System_DF_Category{
			report.images_summary,
			report.containers_summary,
			report.volumes_summary,
			report.build_cache_summary,
		}
		items := make([]json.Value, 4, a)
		for cat, i in cats {
			items[i] = build_system_df_row_json(cat, a)
		}
		return template_render_items(&tmpl, items, headers, true, allocator)
	}

	if opts.verbose {
		return format_system_df_verbose(report, now_unix, allocator), "", true
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	cats := [4]System_DF_Category{
		report.images_summary,
		report.containers_summary,
		report.volumes_summary,
		report.build_cache_summary,
	}
	rows := make([][]string, 5, a)
	hdr := make([]string, 5, a)
	hdr[0] = "TYPE"
	hdr[1] = "TOTAL"
	hdr[2] = "ACTIVE"
	hdr[3] = "SIZE"
	hdr[4] = "RECLAIMABLE"
	rows[0] = hdr
	for cat, i in cats {
		row := make([]string, 5, a)
		row[0] = cat.type_name
		row[1] = fmt.aprintf("%d", cat.total_count, allocator = a)
		row[2] = fmt.aprintf("%d", cat.active_count, allocator = a)
		row[3] = format_df_size(cat.size_bytes, a)
		row[4] = format_df_reclaimable(cat.reclaimable_bytes, cat.size_bytes, a)
		rows[i + 1] = row
	}
	sb := strings.builder_make(allocator)
	df_write_aligned_table(&sb, rows, a)
	return strings.to_string(sb), "", true
}

// =============================================================================
// CLI Entrypoint: `dokar system df`
// =============================================================================

SYSTEM_DF_USAGE_TEMPLATE :: `Usage: {PROG} system df [-v|--verbose] [--format <template>]
Show dokar disk usage (images, containers, local volumes, and build cache).

Options:
  -v, --verbose           Show detailed information on space usage
      --format string     Format output using a Go template (e.g. '{{json .}}', 'table ...')
  -h, --help              Show this help message`

format_system_df_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(SYSTEM_DF_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_system_df :: proc(args: []string) -> int {
	opts, ok := parse_system_df_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown system df option '%s'\n", opts.err_msg)
		} else if strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: %s\n", opts.err_msg)
		} else {
			fmt.eprintf("error: unexpected system df argument '%s'\n", opts.err_msg)
		}
		print_subcommand_usage_err("system df [-v|--verbose] [--format <template>]")
		return 2
	}
	if opts.show_help {
		out := format_system_df_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	data_dir := resolve_data_dir_from_env(env, context.allocator)
	defer delete(data_dir)

	report := collect_system_df_in_dir(data_dir, is_pid_alive, context.allocator)
	defer destroy_system_df_report(&report, context.allocator)

	out, err_msg, fok := format_system_df_output_checked(
		report,
		opts,
		time.to_unix_seconds(time.now()),
		context.allocator,
	)
	if !fok {
		defer delete(err_msg)
		fmt.eprintf("error: %s\n", err_msg)
		return 1
	}
	defer delete(out)
	fmt.print(out)
	return 0
}
