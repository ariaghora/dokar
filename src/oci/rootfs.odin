package oci

import "../ext2"
import "core:c"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// =============================================================================
// Content-Addressed Immutable Ext2 Rootfs Cache & Docker-Spec Exec Resolver
// =============================================================================

Rootfs_Result :: struct {
	path:       string,
	cache_hit:  bool,
	size_bytes: i64,
	stats:      ext2.OCI_Build_Stats,
}

Exec_Overrides :: struct {
	has_entrypoint: bool,
	entrypoint:     string,
	cmd:            []string,
	env:            []string,
	workdir:        string,
	user:           string,
	hostname:       string,
}

Resolved_Exec :: struct {
	argv:     []string,
	env:      []string,
	workdir:  string,
	user:     string,
	hostname: string,
}

rootfs_result_destroy :: proc(res: ^Rootfs_Result, allocator := context.allocator) {
	delete(res.path, allocator)
	res^ = {}
}

resolved_exec_destroy :: proc(res: ^Resolved_Exec, allocator := context.allocator) {
	for s in res.argv do delete(s, allocator)
	delete(res.argv, allocator)
	for s in res.env do delete(s, allocator)
	delete(res.env, allocator)
	delete(res.workdir, allocator)
	delete(res.user, allocator)
	delete(res.hostname, allocator)
	res^ = {}
}

@(private = "file")
store_rootfs_dir :: proc(store: ^Store, allocator: mem.Allocator) -> string {
	if len(store.rootfs_dir) > 0 {
		return store.rootfs_dir
	}
	return fmt.aprintf("%s/rootfs", strings.trim_right(store.root_dir, "/"), allocator = allocator)
}

// Returns the content-addressed ext2 cache path: <store.root_dir>/rootfs/<manifest-hex>.img.
rootfs_image_path :: proc(store: ^Store, manifest_digest: string, allocator := context.allocator) -> (path: string, ok: bool) {
	if store == nil {
		return "", false
	}
	algo, hex_str, valid := split_digest(manifest_digest)
	if !valid || algo != "sha256" {
		return "", false
	}
	rdir := store.rootfs_dir
	if len(rdir) > 0 {
		return fmt.aprintf("%s/%s.img", rdir, hex_str, allocator = allocator), true
	}
	trimmed := strings.trim_right(store.root_dir, "/")
	if len(trimmed) == 0 {
		return "", false
	}
	return fmt.aprintf("%s/rootfs/%s.img", trimmed, hex_str, allocator = allocator), true
}

@(private = "file")
Rootfs_Progress_Bridge :: struct {
	cb:            Progress_Proc,
	userdata:      rawptr,
	layer_digests: []string,
}

@(private = "file")
rootfs_ext2_progress_cb :: proc(user_data: rawptr, ev: ext2.OCI_Build_Progress) {
	if user_data == nil do return
	b := (^Rootfs_Progress_Bridge)(user_data)
	if b.cb == nil do return
	dig := ""
	if ev.layer_index >= 0 && ev.layer_index < len(b.layer_digests) {
		dig = b.layer_digests[ev.layer_index]
	}
	phase: Progress_Phase
	switch ev.phase {
	case .Decompress_Layer:
		phase = .Rootfs_Decompress_Layer
	case .Extract_Layer:
		phase = .Rootfs_Extract_Layer
	case .Build_Ext2:
		phase = .Rootfs_Build_Ext2
	}
	b.cb(b.userdata, Progress_Event{
		phase          = phase,
		digest         = dig,
		index          = ev.layer_index,
		total          = ev.layer_count,
		bytes_done     = ev.bytes_done,
		bytes_total    = ev.bytes_total,
		entries_done   = ev.entries_done,
		entries_total  = ev.entries_total,
		image_size_mib = ev.image_size_mib,
		done           = ev.done,
	})
}

// Verifies a layer blob's uncompressed tar SHA-256 against its config.rootfs.diff_ids entry.
@(private = "file")
verify_layer_diff_id :: proc(layer_path: string, expected_diff_id: string) -> bool {
	algo, _, valid := split_digest(expected_diff_id)
	if !valid || algo != "sha256" {
		return false
	}

	// Peek first 4 bytes to detect encoding without loading raw tar layers into RAM.
	f, oerr := os.open(layer_path, os.O_RDONLY)
	if oerr != nil {
		return false
	}
	magic: [4]u8
	n, _ := os.read(f, magic[:])
	_ = os.close(f)
	enc := ext2.detect_layer_encoding(magic[:max(n, 0)])
	if enc == .Raw {
		return verify_file_sha256_matches_digest(layer_path, expected_diff_id)
	}

	layer_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&layer_arena)
	defer mem.dynamic_arena_destroy(&layer_arena)
	la := mem.dynamic_arena_allocator(&layer_arena)

	raw, rerr := os.read_entire_file(layer_path, la)
	if rerr != nil {
		return false
	}
	tar_bytes, _, _, dec_ok := ext2.decompress_layer_bytes(raw, la)
	if !dec_ok {
		return false
	}
	actual_diff_id := ext2.sha256_bytes_digest(tar_bytes, la)
	return actual_diff_id == expected_diff_id
}

// Inspects an existing cached ext2/ext4 rootfs image's superblock at file offset 1024.
// Returns true iff the image has valid EXT2_MAGIC, rev >= 1, and s_inode_size >= 256
// (required for ext4 nanosecond timestamp support). Legacy 128-byte inode images return
// false so ensure_image_rootfs transparently rebuilds and atomically replaces them.
@(private = "file")
rootfs_has_256b_inodes :: proc(path: string, allocator: mem.Allocator) -> bool {
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)

	// Read superblock bytes [56..90) (file offset 1024+56..1024+90 = 34 bytes) covering
	// s_magic (56..58), s_rev_level (76..80), and s_inode_size (88..90).
	buf: [34]u8
	got := 0
	for got < len(buf) {
		n := posix.pread(fd, raw_data(buf[got:]), c.size_t(len(buf) - got), posix.off_t(1024 + 56 + got))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		got += int(n)
	}
	magic, _ := endian.get_u16(buf[0:2], .Little)
	if magic != ext2.EXT2_MAGIC {
		return false
	}
	rev_level, _ := endian.get_u32(buf[20:24], .Little)
	if rev_level < 1 {
		return false
	}
	inode_size, _ := endian.get_u16(buf[32:34], .Little)
	return inode_size >= 256
}

// Ensures the immutable base ext2 image for manifest_digest exists in <store.root_dir>/rootfs/.
// Cache hit fast path: returns immediately without touching layer blobs when <manifest-hex>.img
// already exists, is non-empty, and uses 256-byte inodes (s_inode_size >= 256).
// Cache miss path: validates all ordered layer blobs exist, materializes them via
// ext2.build_ext2_from_oci_layers, and publishes the image atomically via temp file + rename.
ensure_image_rootfs :: proc(
	store: ^Store,
	manifest_digest: string,
	layer_digests: []string,
	opts := ext2.OCI_Build_Options{},
	allocator := context.allocator,
	progress_cb: Progress_Proc = nil,
	progress_userdata: rawptr = nil,
	expected_diff_ids: []string = nil,
) -> (
	res: Rootfs_Result,
	err: OCI_Error,
) {
	if store == nil {
		return {}, .Store_IO_Failed
	}

	final_path, pok := rootfs_image_path(store, manifest_digest, allocator)
	if !pok {
		return {}, .Invalid_Manifest
	}
	defer if err != .None {
		delete(final_path, allocator)
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	// 1. O(1) cache hit fast path — never touch layer blobs if materialized image already exists
	//    and has 256-byte inodes (automatically rebuilds legacy 128-byte cached images).
	if os.is_file(final_path) {
		fi, serr := os.stat(final_path, a)
		if serr == nil {
			sz := fi.size
			os.file_info_delete(fi, a)
			if sz > 0 && rootfs_has_256b_inodes(final_path, a) {
				return Rootfs_Result{
					path       = final_path,
					cache_hit  = true,
					size_bytes = sz,
				}, .None
			}
		}
	}

	// 2. Ensure <store.root_dir>/rootfs directory exists.
	rdir := store_rootfs_dir(store, a)
	if !ensure_dir(rdir) {
		return {}, .Store_IO_Failed
	}

	// 3. Resolve & validate every ordered layer blob on disk before building.
	if len(expected_diff_ids) > 0 && len(expected_diff_ids) != len(layer_digests) {
		return {}, .Digest_Mismatch
	}
	sources := make([]ext2.Layer_Source, len(layer_digests), a)
	for d, i in layer_digests {
		lpath, lpok := store_blob_path(store, d, a)
		if !lpok {
			return {}, .Invalid_Manifest
		}
		if !os.is_file(lpath) {
			return {}, .Missing_Blob
		}
		if len(expected_diff_ids) > 0 {
			if !verify_layer_diff_id(lpath, expected_diff_ids[i]) {
				return {}, .Digest_Mismatch
			}
		}
		sources[i] = lpath
	}

	// 4. Materialize multi-layer OCI tree into immutable rev-1 ext2 image in a single pass.
	build_opts := opts
	bridge := Rootfs_Progress_Bridge{
		cb            = progress_cb,
		userdata      = progress_userdata,
		layer_digests = layer_digests,
	}
	if progress_cb != nil && build_opts.progress_cb == nil {
		build_opts.layer_labels = layer_digests
		build_opts.progress_cb = rootfs_ext2_progress_cb
		build_opts.progress_userdata = rawptr(&bridge)
	}

	// 4. Materialize multi-layer OCI tree directly into a sparse rev-1 ext2 temp file
	// via ftruncate + pwrite (zero multi-GiB RAM buffer), then publish atomically via rename.
	// never observe a half-written image.
	_, mhex, _ := split_digest(manifest_digest)
	seq := sync.atomic_add(&g_store_tmp_seq, 1) + 1
	tmp_path := fmt.aprintf(
		"%s/.tmp-%s-%d-%d-%x.img",
		rdir,
		mhex,
		os.get_pid(),
		seq,
		u64(time.now()._nsec),
		allocator = a,
	)
	defer _ = os.remove(tmp_path) // no-op after successful atomic rename

	stats, build_ok := ext2.build_oci_rootfs_to_file(sources, tmp_path, build_opts, allocator)
	if !build_ok {
		return {}, .Rootfs_Build_Failed
	}

	written_size := i64(u64(stats.image_size_mib) * 1024 * 1024)
	if fi, serr := os.stat(tmp_path, a); serr == nil {
		written_size = fi.size
		os.file_info_delete(fi, a)
	}

	emit_progress(progress_cb, progress_userdata, Progress_Event{
		phase       = .Rootfs_Write_Start,
		digest      = manifest_digest,
		bytes_total = u64(written_size),
	})

	if rerr := os.rename(tmp_path, final_path); rerr != nil {
		existing_ok := false
		if os.is_file(final_path) {
			if fi, serr := os.stat(final_path, a); serr == nil {
				existing_ok = fi.size > 0 && rootfs_has_256b_inodes(final_path, a)
				os.file_info_delete(fi, a)
			}
		}
		if !existing_ok {
			return {}, .Store_IO_Failed
		}
	}

	emit_progress(progress_cb, progress_userdata, Progress_Event{
		phase       = .Rootfs_Write_Done,
		digest      = manifest_digest,
		bytes_done  = u64(written_size),
		bytes_total = u64(written_size),
		done        = true,
	})

	return Rootfs_Result{
		path       = final_path,
		cache_hit  = false,
		size_bytes = written_size,
		stats      = stats,
	}, .None
}

// Allocates a unique same-filesystem temporary path inside <store.root_dir>/tmp for streaming blob writes.
store_temp_blob_path :: proc(store: ^Store, allocator := context.allocator) -> (path: string, ok: bool) {
	if store == nil {
		return "", false
	}
	tdir := fmt.aprintf("%s/tmp", store.root_dir, allocator = context.temp_allocator)
	if !ensure_dir(tdir) {
		return "", false
	}
	seq := sync.atomic_add(&g_store_tmp_seq, 1) + 1
	return fmt.aprintf("%s/stream-%d-%d-%x.tmp", tdir, os.get_pid(), seq, u64(time.now()._nsec), allocator = allocator), true
}

// Atomically commits a finished streamed temp blob into blobs/sha256/<hex> with deduplication.
store_commit_temp_blob :: proc(store: ^Store, tmp_path: string, digest: string, size: i64) -> OCI_Error {
	if store == nil {
		return .Store_IO_Failed
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	bpath, pok := store_blob_path(store, digest, a)
	if !pok {
		return .Store_IO_Failed
	}
	if os.is_file(bpath) {
		if fi, serr := os.stat(bpath, a); serr == nil {
			existing_sz := fi.size
			os.file_info_delete(fi, a)
			if existing_sz == size {
				_ = os.remove(tmp_path)
				return .None
			}
		}
	}
	if rerr := os.rename(tmp_path, bpath); rerr != nil {
		if !os.is_file(bpath) {
			return .Store_IO_Failed
		}
		_ = os.remove(tmp_path)
	}
	return .None
}

// Convenience wrapper to ensure the cached ext2 rootfs for an already-pulled or looked-up image.
ensure_pulled_image_rootfs :: proc(
	store: ^Store,
	img: Pulled_Image,
	opts := ext2.OCI_Build_Options{},
	allocator := context.allocator,
	progress_cb: Progress_Proc = nil,
	progress_userdata: rawptr = nil,
) -> (
	res: Rootfs_Result,
	err: OCI_Error,
) {
	return ensure_image_rootfs(store, img.manifest_digest, img.layer_digests, opts, allocator, progress_cb, progress_userdata, img.config.diff_ids)
}

// Convenience wrapper to ensure the cached ext2 rootfs directly from a stored image reference.
ensure_ref_rootfs :: proc(
	store: ^Store,
	ref_str: string,
	opts := ext2.OCI_Build_Options{},
	allocator := context.allocator,
	target_os := "",
	target_arch := "",
	platform_explicit := false,
) -> (
	res: Rootfs_Result,
	err: OCI_Error,
) {
	if store == nil {
		return {}, .Store_IO_Failed
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	ref, ref_err := parse_image_ref(ref_str, a)
	if ref_err != .None {
		return {}, .Invalid_Reference
	}
	man_dig: string
	cfg_dig: string
	layers_snap: []string
	{
		lock_fd, lok := store_index_lock(store, false)
		if !lok {
			return {}, .Store_IO_Failed
		}
		defer store_index_unlock(store, lock_fd)
		if rlerr := index_reload_locked(store); rlerr != .None {
			return {}, rlerr
		}
		idx := index_find(&store.index, ref.canonical)
		if idx < 0 {
			return {}, .Image_Not_Cached
		}
		entry := store.index.entries[idx]
		man_dig = strings.clone(entry.manifest_digest, a)
		cfg_dig = strings.clone(entry.config_digest, a)
		start := int(entry.layer_start)
		cnt := int(entry.layer_count)
		layers_snap = make([]string, cnt, a)
		for i in 0 ..< cnt {
			layers_snap[i] = strings.clone(store.index.layer_digests[start + i], a)
		}
	}

	diff_ids: []string
	if cfg_path, cpok := store_blob_path(store, cfg_dig, a); cpok && os.is_file(cfg_path) {
		if cfg_bytes, rerr := os.read_entire_file(cfg_path, a); rerr == nil {
			if img_cfg, perr := parse_image_config(cfg_bytes, a); perr == .None {
				cfg_os, cfg_arch, cfg_plat_ok := resolve_config_platform(img_cfg.os, img_cfg.architecture)
				if !cfg_plat_ok {
					cfg_os = img_cfg.os if len(img_cfg.os) > 0 else "linux"
					cfg_arch = img_cfg.architecture if len(img_cfg.architecture) > 0 else "arm64"
				}
				if !platform_matches_lookup(cfg_os, cfg_arch, target_os, target_arch, platform_explicit) {
					return {}, .No_Matching_Platform
				}
				diff_ids = img_cfg.diff_ids
			}
		}
	} else if len(target_os) > 0 || len(target_arch) > 0 || platform_explicit {
		return {}, .Missing_Blob
	}

	return ensure_image_rootfs(store, man_dig, layers_snap, opts, allocator, nil, nil, diff_ids)
}

// =============================================================================
// Docker / OCI Runtime Spec Execution Resolver
// =============================================================================

@(private = "file")
env_entry_key :: proc(entry: string) -> string {
	if eq := strings.index_byte(entry, '='); eq >= 0 {
		return entry[:eq]
	}
	return entry
}

// Resolves container argv, env, working directory, user, and hostname according to
// Docker / OCI Runtime Spec precedence rules.
resolve_container_exec :: proc(
	cfg: Image_Config,
	overrides: Exec_Overrides,
	allocator := context.allocator,
) -> (
	res: Resolved_Exec,
	ok: bool,
) {
	// 1. Entrypoint & Cmd resolution (exact Docker precedence):
	//    - has_entrypoint: effective entrypoint is [overrides.entrypoint] if non-empty, else [];
	//      image cfg.cmd is cleared.
	//    - !has_entrypoint: effective entrypoint is cfg.entrypoint.
	//    - effective cmd: overrides.cmd if non-empty, else (only when !has_entrypoint) cfg.cmd.
	//    - final argv = effective_entrypoint ++ effective_cmd, falling back to ["/bin/sh"] if empty.
	argv_dyn := make([dynamic]string, 0, len(cfg.entrypoint) + len(cfg.cmd) + len(overrides.cmd) + 1, allocator)

	if overrides.has_entrypoint {
		if len(overrides.entrypoint) > 0 {
			append(&argv_dyn, strings.clone(overrides.entrypoint, allocator))
		}
		for c in overrides.cmd {
			append(&argv_dyn, strings.clone(c, allocator))
		}
	} else {
		for ep in cfg.entrypoint {
			append(&argv_dyn, strings.clone(ep, allocator))
		}
		effective_cmd := overrides.cmd if len(overrides.cmd) > 0 else cfg.cmd
		for c in effective_cmd {
			append(&argv_dyn, strings.clone(c, allocator))
		}
	}

	if len(argv_dyn) == 0 {
		append(&argv_dyn, strings.clone("/bin/sh", allocator))
	}

	// 2. Env merge: preserve cfg.env order, replace matching keys in place, append new keys.
	env_dyn := make([dynamic]string, 0, len(cfg.env) + len(overrides.env), allocator)
	for e in cfg.env {
		append(&env_dyn, strings.clone(e, allocator))
	}
	for ov in overrides.env {
		if len(ov) == 0 {
			continue
		}
		k := env_entry_key(ov)
		replaced := false
		for i := 0; i < len(env_dyn); {
			if env_entry_key(env_dyn[i]) == k {
				if !replaced {
					delete(env_dyn[i], allocator)
					env_dyn[i] = strings.clone(ov, allocator)
					replaced = true
					i += 1
				} else {
					delete(env_dyn[i], allocator)
					ordered_remove(&env_dyn, i)
				}
			} else {
				i += 1
			}
		}
		if !replaced {
			append(&env_dyn, strings.clone(ov, allocator))
		}
	}

	// 3. WorkingDir: overrides.workdir -> cfg.working_dir -> "/".
	workdir_src := "/"
	if len(overrides.workdir) > 0 {
		workdir_src = overrides.workdir
	} else if len(cfg.working_dir) > 0 {
		workdir_src = cfg.working_dir
	}

	// 4. User: overrides.user -> cfg.user.
	user_src := overrides.user if len(overrides.user) > 0 else cfg.user

	// 5. Hostname: overrides.hostname -> "" (runtime default handled by caller).
	hostname_src := overrides.hostname if len(overrides.hostname) > 0 else ""

	return Resolved_Exec{
		argv     = argv_dyn[:],
		env      = env_dyn[:],
		workdir  = strings.clone(workdir_src, allocator),
		user     = strings.clone(user_src, allocator),
		hostname = strings.clone(hostname_src, allocator),
	}, true
}
