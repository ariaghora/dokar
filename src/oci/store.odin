package oci

import "core:c"
import "core:crypto/hash"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

foreign import libsystem_oci "system:System.framework"

@(default_calling_convention = "c")
foreign libsystem_oci {
	flock :: proc(fd: c.int, operation: c.int) -> c.int ---
}

@(private)
FLOCK_SH :: c.int(1)
@(private)
FLOCK_EX :: c.int(2)
@(private)
FLOCK_UN :: c.int(8)

@(private)
g_store_tmp_seq: u64

INDEX_MAGIC   :: "DOKAROCI"
INDEX_VERSION :: u32(1)

DEFAULT_PULL_CONCURRENCY :: 6

GC_ORPHAN_BLOB_GRACE_SECONDS :: i64(600) // 10-minute grace window protecting recently-written orphan blobs

OCI_Error :: enum {
	None,
	Invalid_Reference,
	HTTP_Failed,
	Auth_Challenge_Malformed,
	Auth_Failed,
	Unauthorized,
	Not_Found,
	Unexpected_Status,
	Invalid_JSON,
	Invalid_Manifest,
	No_Matching_Platform,
	Digest_Mismatch,
	Store_IO_Failed,
	Corrupt_Index,
	Image_Not_Cached,
	Missing_Blob,
	Rootfs_Build_Failed,
}

// Flat DoD table row stored in #soa[dynamic]Image_Index_Entry.
// Layer digests are stored contiguously in Image_Index.layer_digests[layer_start : layer_start+layer_count].
Image_Index_Entry :: struct {
	canonical_ref:   string,
	registry:        string,
	repository:      string,
	tag:             string,
	manifest_digest: string,
	config_digest:   string,
	total_size:      u64,
	pulled_at:       i64,
	layer_start:     u32,
	layer_count:     u32,
}

Image_Index :: struct {
	entries:       #soa[dynamic]Image_Index_Entry,
	layer_digests: [dynamic]string,
}

OCI_Store :: Store

Store :: struct {
	root_dir:                string,
	blobs_dir:               string,
	rootfs_dir:              string,
	tmp_dir:                 string,
	leases_dir:              string,
	index_path:              string,
	index_lock_path:         string,
	index_mu:                sync.Mutex,
	index:                   Image_Index,
	allocator:               mem.Allocator,
	tmp_seq:                 u64,
	gc_orphan_grace_seconds: i64, // 0 => GC_ORPHAN_BLOB_GRACE_SECONDS; <0 => 0 grace
}

PID_Alive_Fn :: #type proc(pid: i32) -> bool

Pull_Options :: struct {
	client:                 HTTP_Client,
	target_os:              string,
	target_arch:            string,
	platform_explicit:      bool,
	insecure_http:          bool,
	force_refresh:          bool,
	docker_config_path:     string,
	disable_docker_config:  bool,
	helper_exec:            Credential_Helper_Exec_Proc,
	helper_userdata:        rawptr,
	helper_search_path:     string,
	timeout_seconds:        i64,
	max_concurrency:        int,
	progress_cb:            Progress_Proc,
	progress_userdata:      rawptr,
	protected_rootfs_paths: []string,
	pid_alive_fn:           PID_Alive_Fn,
}

Pulled_Image :: struct {
	ref:                Image_Ref,
	manifest_digest:    string,
	config_digest:      string,
	config:             Image_Config,
	resolved_os:        string,
	resolved_arch:      string,
	fell_back_to_amd64: bool,
	layer_paths:        []string,
	layer_digests:      []string,
	total_size:         u64,
	pulled_at:          i64,
	from_cache:         bool,
	bytes_downloaded:   u64,
	blobs_downloaded:   int,
	blobs_cached:       int,
}

Image_Summary :: struct {
	canonical_ref:   string,
	display_name:    string,
	registry:        string,
	repository:      string,
	tag:             string,
	manifest_digest: string,
	config_digest:   string,
	os:              string,
	architecture:    string,
	total_size:      u64,
	pulled_at:       i64,
	layer_count:     u32,
	labels:          []Config_KV,
}

Remove_Result :: struct {
	removed_ref:          bool,
	blobs_removed:        int,
	bytes_freed:          u64,
	rootfs_removed:       bool,
	rootfs_removed_count: int,
	tmp_removed:          int,
}

Sweep_Result :: struct {
	blobs_removed:  int,
	rootfs_removed: int,
	tmp_removed:    int,
	bytes_freed:    u64,
}

// Checks whether a host PID is still alive via POSIX kill(pid, 0) / EPERM.
oci_is_pid_alive :: proc(pid: i32) -> bool {
	if pid <= 0 {
		return false
	}
	rc := posix.kill(posix.pid_t(pid), .NONE)
	if rc == .OK {
		return true
	}
	return posix.errno() == .EPERM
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
is_all_ascii_hex :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')) {
			return false
		}
	}
	return true
}

@(private)
parse_positive_i32 :: proc(s: string) -> (val: i32, ok: bool) {
	if !is_all_ascii_digits(s) {
		return 0, false
	}
	acc: i64 = 0
	for i := 0; i < len(s); i += 1 {
		acc = acc * 10 + i64(s[i] - '0')
		if acc > i64(max(i32)) {
			return 0, false
		}
	}
	if acc <= 0 {
		return 0, false
	}
	return i32(acc), true
}

// Parses the owning PID from a temporary file name in oci/tmp/:
// `<prefix>-<pid>-<seq>.part` (e.g. `blob-12345-1.part`, `manifest-12345-2.part`).
parse_tmp_part_pid :: proc(filename: string) -> (pid: i32, ok: bool) {
	if !strings.has_suffix(filename, ".part") || len(filename) <= 5 {
		return 0, false
	}
	stem := filename[:len(filename) - 5]
	seq_dash := strings.last_index_byte(stem, '-')
	if seq_dash <= 0 || !is_all_ascii_digits(stem[seq_dash + 1:]) {
		return 0, false
	}
	before_seq := stem[:seq_dash]
	pid_dash := strings.last_index_byte(before_seq, '-')
	if pid_dash <= 0 {
		return 0, false
	}
	return parse_positive_i32(before_seq[pid_dash + 1:])
}

// Parses the owning PID from a streamed temp blob file name in oci/tmp/:
// `stream-<pid>-<seq>-<hex_ts>.tmp`.
parse_tmp_stream_pid :: proc(filename: string) -> (pid: i32, ok: bool) {
	if !strings.has_prefix(filename, "stream-") || !strings.has_suffix(filename, ".tmp") {
		return 0, false
	}
	if len(filename) <= 11 {
		return 0, false
	}
	body := filename[7 : len(filename) - 4]
	ts_dash := strings.last_index_byte(body, '-')
	if ts_dash <= 0 || !is_all_ascii_hex(body[ts_dash + 1:]) {
		return 0, false
	}
	before_ts := body[:ts_dash]
	seq_dash := strings.last_index_byte(before_ts, '-')
	if seq_dash <= 0 || !is_all_ascii_digits(before_ts[seq_dash + 1:]) {
		return 0, false
	}
	return parse_positive_i32(before_ts[:seq_dash])
}

// Parses the owning PID from an active GC lease file in oci/leases/:
// `lease-<pid>-<seq>.lease`.
parse_gc_lease_pid :: proc(filename: string) -> (pid: i32, ok: bool) {
	if !strings.has_prefix(filename, "lease-") || !strings.has_suffix(filename, ".lease") {
		return 0, false
	}
	if len(filename) <= 12 {
		return 0, false
	}
	body := filename[6 : len(filename) - 6]
	seq_dash := strings.last_index_byte(body, '-')
	if seq_dash <= 0 || !is_all_ascii_digits(body[seq_dash + 1:]) {
		return 0, false
	}
	return parse_positive_i32(body[:seq_dash])
}

Store_GC_Lease :: struct {
	path:      string,
	allocator: mem.Allocator,
}

store_acquire_gc_lease :: proc(store: ^Store, allocator := context.allocator) -> (lease: Store_GC_Lease, ok: bool) {
	if store == nil || len(store.leases_dir) == 0 {
		return {}, false
	}
	if !ensure_dir(store.leases_dir) {
		return {}, false
	}
	for _ in 0 ..< 16 {
		seq := sync.atomic_add(&g_store_tmp_seq, 1) + 1
		cand := fmt.aprintf("%s/lease-%d-%d.lease", store.leases_dir, os.get_pid(), seq, allocator = allocator)
		ccand := strings.clone_to_cstring(cand, context.temp_allocator)
		fd := posix.open(ccand, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
		delete(ccand, context.temp_allocator)
		if fd >= 0 {
			posix.close(fd)
			return Store_GC_Lease{path = cand, allocator = allocator}, true
		}
		delete(cand, allocator)
		if posix.errno() != .EEXIST {
			return {}, false
		}
	}
	return {}, false
}

store_release_gc_lease :: proc(lease: ^Store_GC_Lease) {
	if lease == nil || len(lease.path) == 0 {
		return
	}
	_ = os.remove(lease.path)
	delete(lease.path, lease.allocator)
	lease^ = {}
}

@(private)
has_active_gc_lease_and_sweep_dead_locked :: proc(
	store: ^Store,
	alive_fn: PID_Alive_Fn,
	a: mem.Allocator,
) -> bool {
	if store == nil || len(store.leases_dir) == 0 || !os.is_dir(store.leases_dir) {
		return false
	}
	has_live := false
	if entries, derr := os.read_all_directory_by_path(store.leases_dir, a); derr == nil {
		for fi in entries {
			if fi.type == .Directory do continue
			if !strings.has_prefix(fi.name, "lease-") || !strings.has_suffix(fi.name, ".lease") do continue
			pid, pok := parse_gc_lease_pid(fi.name)
			if is_live_tmp_file(pid, pok, alive_fn) {
				has_live = true
				continue
			}
			full := fmt.aprintf("%s/%s", store.leases_dir, fi.name, allocator = a)
			_ = os.remove(full)
		}
	}
	return has_live
}

@(private)
Build_Cache_Ref_JSON :: struct {
	has_layer:    bool   `json:"has_layer"`,
	layer_digest: string `json:"layer_digest"`,
}

// Collects layer blob digests referenced by sibling `<data_dir>/build-cache/*.json` entries
// under the store lock so concurrent GC never deletes cached build layer blobs.
@(private)
collect_build_cache_live_blobs_locked :: proc(
	store: ^Store,
	live_blobs: ^map[string]struct{},
	a: mem.Allocator,
) {
	if store == nil || len(store.root_dir) == 0 {
		return
	}
	slash := strings.last_index_byte(store.root_dir, '/')
	if slash <= 0 {
		return
	}
	bc_dir := fmt.aprintf("%s/build-cache", store.root_dir[:slash], allocator = a)
	if !os.is_dir(bc_dir) {
		return
	}
	entries, derr := os.read_all_directory_by_path(bc_dir, a)
	if derr != nil {
		return
	}
	for fi in entries {
		if fi.type == .Directory do continue
		if !strings.has_suffix(fi.name, ".json") do continue
		if fi.size <= 0 || fi.size > 1024 * 1024 do continue
		full := fmt.aprintf("%s/%s", bc_dir, fi.name, allocator = a)
		raw, rerr := os.read_entire_file(full, a)
		if rerr != nil do continue
		parsed: Build_Cache_Ref_JSON
		if json.unmarshal(raw, &parsed, .JSON, a) == nil && parsed.has_layer {
			if _, lhex, ok := split_digest(parsed.layer_digest); ok {
				live_blobs[lhex] = {}
			}
		}
	}
}

// Parses the owning PID from a staging rootfs temp file name in oci/rootfs/:
// `.tmp-<hex>-<pid>-<seq>-<ts>.img`.
parse_rootfs_tmp_pid :: proc(filename: string) -> (pid: i32, ok: bool) {
	if !strings.has_prefix(filename, ".tmp-") || !strings.has_suffix(filename, ".img") {
		return 0, false
	}
	if len(filename) <= 9 {
		return 0, false
	}
	body := filename[5 : len(filename) - 4]
	ts_dash := strings.last_index_byte(body, '-')
	if ts_dash <= 0 || !is_all_ascii_hex(body[ts_dash + 1:]) {
		return 0, false
	}
	before_ts := body[:ts_dash]
	seq_dash := strings.last_index_byte(before_ts, '-')
	if seq_dash <= 0 || !is_all_ascii_digits(before_ts[seq_dash + 1:]) {
		return 0, false
	}
	before_seq := before_ts[:seq_dash]
	pid_dash := strings.last_index_byte(before_seq, '-')
	if pid_dash <= 0 {
		return 0, false
	}
	return parse_positive_i32(before_seq[pid_dash + 1:])
}

@(private)
is_live_tmp_file :: proc(pid: i32, parsed: bool, alive_fn: PID_Alive_Fn) -> bool {
	if !parsed {
		return false
	}
	check: PID_Alive_Fn = alive_fn if alive_fn != nil else PID_Alive_Fn(oci_is_pid_alive)
	return check(pid)
}

@(private)
sweep_dead_tmp_dir :: proc(
	tmp_dir: string,
	alive_fn: PID_Alive_Fn,
	a: mem.Allocator,
) -> (removed: int, bytes_freed: u64) {
	if len(tmp_dir) == 0 || !os.is_dir(tmp_dir) {
		return 0, 0
	}
	if entries, derr := os.read_all_directory_by_path(tmp_dir, a); derr == nil {
		for fi in entries {
			if fi.type == .Directory do continue
			pid: i32
			pok: bool
			if strings.has_suffix(fi.name, ".part") {
				pid, pok = parse_tmp_part_pid(fi.name)
			} else if strings.has_prefix(fi.name, "stream-") && strings.has_suffix(fi.name, ".tmp") {
				pid, pok = parse_tmp_stream_pid(fi.name)
			} else {
				continue
			}
			if is_live_tmp_file(pid, pok, alive_fn) do continue
			full := fmt.aprintf("%s/%s", tmp_dir, fi.name, allocator = a)
			if os.remove(full) == nil {
				removed += 1
				if fi.size > 0 {
					bytes_freed += u64(fi.size)
				}
			}
		}
	}
	return removed, bytes_freed
}

// Sweeps dead-PID and unparseable stale temporary files in store.tmp_dir (*.part)
// and store.rootfs_dir (.tmp-*.img and *.part), preserving any temp files owned by live PIDs.
sweep_dead_tmp_files :: proc(
	store: ^Store,
	alive_fn: PID_Alive_Fn = oci_is_pid_alive,
) -> (removed: int, bytes_freed: u64) {
	if store == nil {
		return 0, 0
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	rm_tmp, bytes_tmp := sweep_dead_tmp_dir(store.tmp_dir, alive_fn, a)
	removed += rm_tmp
	bytes_freed += bytes_tmp

	if os.is_dir(store.rootfs_dir) {
		if entries, derr := os.read_all_directory_by_path(store.rootfs_dir, a); derr == nil {
			for fi in entries {
				if fi.type == .Directory do continue
				if strings.has_prefix(fi.name, ".tmp-") && strings.has_suffix(fi.name, ".img") {
					pid, pok := parse_rootfs_tmp_pid(fi.name)
					if is_live_tmp_file(pid, pok, alive_fn) do continue
					full := fmt.aprintf("%s/%s", store.rootfs_dir, fi.name, allocator = a)
					if os.remove(full) == nil {
						removed += 1
						if fi.size > 0 {
							bytes_freed += u64(fi.size)
						}
					}
				} else if strings.has_suffix(fi.name, ".part") {
					pid, pok := parse_tmp_part_pid(fi.name)
					if is_live_tmp_file(pid, pok, alive_fn) do continue
					full := fmt.aprintf("%s/%s", store.rootfs_dir, fi.name, allocator = a)
					if os.remove(full) == nil {
						removed += 1
						if fi.size > 0 {
							bytes_freed += u64(fi.size)
						}
					}
				}
			}
		}
	}

	return removed, bytes_freed
}

@(private)
Replaced_Entry_Info :: struct {
	replaced:        bool,
	manifest_digest: string,
	config_digest:   string,
	layer_digests:   []string,
}

// Collects artifacts left unreferenced after an existing tag was overwritten to a different
// manifest_digest (caller must hold the exclusive store_index_lock and have saved index.dat).
// Only deletes the overwritten entry's rootfs/blobs that are no longer referenced by any remaining
// index entry (or protected_rootfs_paths) so concurrent in-flight builds/pulls and multi-stage
// build-cache blobs are never disturbed.
@(private)
gc_replaced_entries_locked :: proc(
	store: ^Store,
	replaced: []Replaced_Entry_Info,
	protected_rootfs_paths: []string,
	alive_fn: PID_Alive_Fn,
	a: mem.Allocator,
) {
	if store == nil || len(replaced) == 0 {
		return
	}

	live_blobs := make(map[string]struct{}, max(len(store.index.layer_digests) + len(store.index.entries) * 2, 16), a)
	live_rootfs := make(map[string]struct{}, max(len(store.index.entries) + len(protected_rootfs_paths) * 2, 16), a)

	for i := 0; i < len(store.index.entries); i += 1 {
		e := store.index.entries[i]
		if _, mhex, ok := split_digest(e.manifest_digest); ok {
			live_blobs[mhex] = {}
			live_rootfs[fmt.aprintf("%s.img", mhex, allocator = a)] = {}
		}
		if _, chex, ok := split_digest(e.config_digest); ok {
			live_blobs[chex] = {}
		}
	}
	for d in store.index.layer_digests {
		if _, lhex, ok := split_digest(d); ok {
			live_blobs[lhex] = {}
		}
	}
	collect_build_cache_live_blobs_locked(store, &live_blobs, a)
	active_lease := has_active_gc_lease_and_sweep_dead_locked(store, alive_fn, a)

	for p in protected_rootfs_paths {
		if len(p) == 0 do continue
		live_rootfs[p] = {}
		if slash := strings.last_index_byte(p, '/'); slash >= 0 && slash + 1 < len(p) {
			live_rootfs[p[slash + 1:]] = {}
		}
	}

	for rep in replaced {
		if !rep.replaced do continue

		if _, mhex, ok := split_digest(rep.manifest_digest); ok {
			rname := fmt.aprintf("%s.img", mhex, allocator = a)
			rpath := fmt.aprintf("%s/%s", store.rootfs_dir, rname, allocator = a)
			if rname not_in live_rootfs && rpath not_in live_rootfs {
				if os.is_file(rpath) {
					_ = os.remove(rpath)
				}
			}
			if !active_lease && mhex not_in live_blobs {
				bpath := fmt.aprintf("%s/%s", store.blobs_dir, mhex, allocator = a)
				if os.is_file(bpath) {
					_ = os.remove(bpath)
				}
			}
		}

		if !active_lease {
			if _, chex, ok := split_digest(rep.config_digest); ok && chex not_in live_blobs {
				bpath := fmt.aprintf("%s/%s", store.blobs_dir, chex, allocator = a)
				if os.is_file(bpath) {
					_ = os.remove(bpath)
				}
			}

			for ld in rep.layer_digests {
				if _, lhex, ok := split_digest(ld); ok && lhex not_in live_blobs {
					bpath := fmt.aprintf("%s/%s", store.blobs_dir, lhex, allocator = a)
					if os.is_file(bpath) {
						_ = os.remove(bpath)
					}
				}
			}
		}
	}

	_, _ = sweep_dead_tmp_files(store, alive_fn)
}

// =============================================================================
// Binary Flat Index Persistence ($DOKAR_HOME/oci/index.dat)
// =============================================================================

@(private)
append_u32le :: proc(buf: ^[dynamic]u8, v: u32) {
	tmp: [4]u8
	endian.put_u32(tmp[:], .Little, v)
	append(buf, ..tmp[:])
}

@(private)
append_u64le :: proc(buf: ^[dynamic]u8, v: u64) {
	tmp: [8]u8
	endian.put_u64(tmp[:], .Little, v)
	append(buf, ..tmp[:])
}

@(private)
append_str :: proc(buf: ^[dynamic]u8, s: string) {
	append_u32le(buf, u32(len(s)))
	if len(s) > 0 {
		append(buf, ..transmute([]u8)s)
	}
}

@(private)
read_u32le :: proc(data: []u8, pos: ^int) -> (v: u32, ok: bool) {
	if pos^ + 4 > len(data) {
		return 0, false
	}
	v, ok = endian.get_u32(data[pos^ : pos^ + 4], .Little)
	pos^ += 4
	return v, ok
}

@(private)
read_u64le :: proc(data: []u8, pos: ^int) -> (v: u64, ok: bool) {
	if pos^ + 8 > len(data) {
		return 0, false
	}
	v, ok = endian.get_u64(data[pos^ : pos^ + 8], .Little)
	pos^ += 8
	return v, ok
}

@(private)
read_str :: proc(data: []u8, pos: ^int, allocator: mem.Allocator) -> (s: string, ok: bool) {
	n, nok := read_u32le(data, pos)
	if !nok || pos^ + int(n) > len(data) {
		return "", false
	}
	slice := data[pos^ : pos^ + int(n)]
	pos^ += int(n)
	return strings.clone(string(slice), allocator), true
}

@(private)
index_destroy :: proc(idx: ^Image_Index, allocator: mem.Allocator) {
	for i := 0; i < len(idx.entries); i += 1 {
		delete(idx.entries[i].canonical_ref, allocator)
		delete(idx.entries[i].registry, allocator)
		delete(idx.entries[i].repository, allocator)
		delete(idx.entries[i].tag, allocator)
		delete(idx.entries[i].manifest_digest, allocator)
		delete(idx.entries[i].config_digest, allocator)
	}
	delete_soa(idx.entries)
	for d in idx.layer_digests {
		delete(d, allocator)
	}
	delete(idx.layer_digests)
	idx^ = {}
}

@(private)
flock_acquire :: proc(lock_path: string, exclusive: bool) -> (fd: posix.FD, ok: bool) {
	if len(lock_path) == 0 {
		return -1, false
	}
	cpath := strings.clone_to_cstring(lock_path, context.temp_allocator)
	defer delete(cpath, context.temp_allocator)
	fd = posix.open(cpath, {.RDWR, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		return -1, false
	}
	op := FLOCK_EX if exclusive else FLOCK_SH
	for {
		if flock(c.int(fd), op) == 0 {
			return fd, true
		}
		if posix.errno() != .EINTR {
			posix.close(fd)
			return -1, false
		}
	}
}

@(private)
flock_release :: proc(fd: posix.FD) {
	if fd < 0 {
		return
	}
	_ = flock(c.int(fd), FLOCK_UN)
	posix.close(fd)
}

@(private)
store_index_lock :: proc(store: ^Store, exclusive: bool) -> (fd: posix.FD, ok: bool) {
	sync.mutex_lock(&store.index_mu)
	if len(store.index_lock_path) == 0 {
		return -1, true
	}
	fd, ok = flock_acquire(store.index_lock_path, exclusive)
	if !ok {
		sync.mutex_unlock(&store.index_mu)
		return -1, false
	}
	return fd, true
}

@(private)
store_index_unlock :: proc(store: ^Store, fd: posix.FD) {
	flock_release(fd)
	sync.mutex_unlock(&store.index_mu)
}

@(private)
index_load_into :: proc(index_path: string, idx: ^Image_Index, allocator: mem.Allocator) -> OCI_Error {
	if !os.is_file(index_path) {
		return .None
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	raw, rerr := os.read_entire_file(index_path, a)
	if rerr != nil {
		return .Store_IO_Failed
	}
	if len(raw) < 20 {
		return .Corrupt_Index
	}
	if string(raw[:8]) != INDEX_MAGIC {
		return .Corrupt_Index
	}

	pos := 8
	version, vok := read_u32le(raw, &pos)
	entry_count, eok := read_u32le(raw, &pos)
	layer_count, lok := read_u32le(raw, &pos)
	if !vok || !eok || !lok || version != INDEX_VERSION {
		return .Corrupt_Index
	}

	for _ in 0 ..< layer_count {
		d, dok := read_str(raw, &pos, allocator)
		if !dok {
			return .Corrupt_Index
		}
		append(&idx.layer_digests, d)
	}

	for _ in 0 ..< entry_count {
		canon, ok1 := read_str(raw, &pos, allocator)
		reg, ok2 := read_str(raw, &pos, allocator)
		repo, ok3 := read_str(raw, &pos, allocator)
		tag, ok4 := read_str(raw, &pos, allocator)
		mdig, ok5 := read_str(raw, &pos, allocator)
		cdig, ok6 := read_str(raw, &pos, allocator)
		tsize, ok7 := read_u64le(raw, &pos)
		pulled, ok8 := read_u64le(raw, &pos)
		lstart, ok9 := read_u32le(raw, &pos)
		lcnt, ok10 := read_u32le(raw, &pos)

		if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8 && ok9 && ok10) ||
			u64(lstart) + u64(lcnt) > u64(len(idx.layer_digests)) {
			delete(canon, allocator)
			delete(reg, allocator)
			delete(repo, allocator)
			delete(tag, allocator)
			delete(mdig, allocator)
			delete(cdig, allocator)
			return .Corrupt_Index
		}

		append_soa(&idx.entries, Image_Index_Entry{
			canonical_ref   = canon,
			registry        = reg,
			repository      = repo,
			tag             = tag,
			manifest_digest = mdig,
			config_digest   = cdig,
			total_size      = tsize,
			pulled_at       = i64(pulled),
			layer_start     = lstart,
			layer_count     = lcnt,
		})
	}

	return .None
}

// Re-reads the latest on-disk index.dat under an already-held index lock (mutex + flock)
// so concurrent processes or threads never clobber each other's updates.
@(private)
index_reload_locked :: proc(store: ^Store) -> OCI_Error {
	fresh: Image_Index
	fresh.entries = make(#soa[dynamic]Image_Index_Entry, 0, max(len(store.index.entries), 16), store.allocator)
	fresh.layer_digests = make([dynamic]string, 0, max(len(store.index.layer_digests), 32), store.allocator)
	if err := index_load_into(store.index_path, &fresh, store.allocator); err != .None {
		index_destroy(&fresh, store.allocator)
		return err
	}
	index_destroy(&store.index, store.allocator)
	store.index = fresh
	return .None
}

@(private)
index_load :: proc(store: ^Store) -> OCI_Error {
	return index_load_into(store.index_path, &store.index, store.allocator)
}

@(private)
next_tmp_path :: proc(store: ^Store, prefix: string, allocator: mem.Allocator) -> string {
	seq := sync.atomic_add(&g_store_tmp_seq, 1) + 1
	return fmt.aprintf("%s/%s-%d-%d.part", store.tmp_dir, prefix, os.get_pid(), seq, allocator = allocator)
}

@(private)
index_save :: proc(store: ^Store) -> OCI_Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	buf := make([dynamic]u8, 0, 1024, a)
	append(&buf, ..transmute([]u8)string(INDEX_MAGIC))
	append_u32le(&buf, INDEX_VERSION)
	append_u32le(&buf, u32(len(store.index.entries)))
	append_u32le(&buf, u32(len(store.index.layer_digests)))

	for d in store.index.layer_digests {
		append_str(&buf, d)
	}

	for i := 0; i < len(store.index.entries); i += 1 {
		e := store.index.entries[i]
		append_str(&buf, e.canonical_ref)
		append_str(&buf, e.registry)
		append_str(&buf, e.repository)
		append_str(&buf, e.tag)
		append_str(&buf, e.manifest_digest)
		append_str(&buf, e.config_digest)
		append_u64le(&buf, e.total_size)
		append_u64le(&buf, u64(e.pulled_at))
		append_u32le(&buf, e.layer_start)
		append_u32le(&buf, e.layer_count)
	}

	seq := sync.atomic_add(&g_store_tmp_seq, 1) + 1
	tmp := fmt.aprintf("%s/index.dat.%d.%d.tmp", store.root_dir, os.get_pid(), seq, allocator = a)
	if werr := os.write_entire_file(tmp, buf[:]); werr != nil {
		_ = os.remove(tmp)
		return .Store_IO_Failed
	}
	if rerr := os.rename(tmp, store.index_path); rerr != nil {
		_ = os.remove(tmp)
		return .Store_IO_Failed
	}
	return .None
}

// Persists the in-memory OCI image index to disk atomically.
store_save_index :: proc(store: ^Store) -> OCI_Error {
	lock_fd, lok := store_index_lock(store, true)
	if !lok {
		return .Store_IO_Failed
	}
	defer store_index_unlock(store, lock_fd)
	return index_save(store)
}

@(private)
index_find :: proc(idx: ^Image_Index, canonical_ref: string) -> int {
	// Linear scan over contiguous SoA canonical_ref array (L1-friendly).
	for i := 0; i < len(idx.entries); i += 1 {
		if idx.entries[i].canonical_ref == canonical_ref {
			return i
		}
	}
	return -1
}

// Rebuilds layer_digests compactly after an entry update or removal so zero stale strings accumulate.
@(private)
index_compact_layers :: proc(idx: ^Image_Index, allocator: mem.Allocator) {
	new_layers := make([dynamic]string, 0, len(idx.layer_digests), allocator)
	for i := 0; i < len(idx.entries); i += 1 {
		old_start := int(idx.entries[i].layer_start)
		cnt := int(idx.entries[i].layer_count)
		new_start := u32(len(new_layers))
		for j := 0; j < cnt; j += 1 {
			append(&new_layers, strings.clone(idx.layer_digests[old_start + j], allocator))
		}
		idx.entries[i].layer_start = new_start
	}
	for d in idx.layer_digests {
		delete(d, allocator)
	}
	delete(idx.layer_digests)
	idx.layer_digests = new_layers
}

@(private)
index_upsert :: proc(
	store: ^Store,
	ref: Image_Ref,
	manifest_digest: string,
	config_digest: string,
	layer_digests: []string,
	total_size: u64,
	pulled_at: i64,
	scratch_alloc: mem.Allocator,
) -> Replaced_Entry_Info {
	a := store.allocator
	existing := index_find(&store.index, ref.canonical)
	if existing >= 0 {
		old_entry := store.index.entries[existing]
		info: Replaced_Entry_Info
		if old_entry.manifest_digest != manifest_digest {
			info.replaced = true
			info.manifest_digest = strings.clone(old_entry.manifest_digest, scratch_alloc)
			info.config_digest = strings.clone(old_entry.config_digest, scratch_alloc)
			old_start := int(old_entry.layer_start)
			old_cnt := int(old_entry.layer_count)
			if old_cnt > 0 {
				info.layer_digests = make([]string, old_cnt, scratch_alloc)
				for j := 0; j < old_cnt; j += 1 {
					info.layer_digests[j] = strings.clone(store.index.layer_digests[old_start + j], scratch_alloc)
				}
			}
		}

		delete(store.index.entries[existing].manifest_digest, a)
		delete(store.index.entries[existing].config_digest, a)
		store.index.entries[existing].manifest_digest = strings.clone(manifest_digest, a)
		store.index.entries[existing].config_digest = strings.clone(config_digest, a)
		store.index.entries[existing].total_size = total_size
		store.index.entries[existing].pulled_at = pulled_at
		new_start := u32(len(store.index.layer_digests))
		for d in layer_digests {
			append(&store.index.layer_digests, strings.clone(d, a))
		}
		store.index.entries[existing].layer_start = new_start
		store.index.entries[existing].layer_count = u32(len(layer_digests))
		index_compact_layers(&store.index, a)
		return info
	}

	lstart := u32(len(store.index.layer_digests))
	for d in layer_digests {
		append(&store.index.layer_digests, strings.clone(d, a))
	}
	append_soa(&store.index.entries, Image_Index_Entry{
		canonical_ref   = strings.clone(ref.canonical, a),
		registry        = strings.clone(ref.registry, a),
		repository      = strings.clone(ref.repository, a),
		tag             = strings.clone(ref.tag, a),
		manifest_digest = strings.clone(manifest_digest, a),
		config_digest   = strings.clone(config_digest, a),
		total_size      = total_size,
		pulled_at       = pulled_at,
		layer_start     = lstart,
		layer_count     = u32(len(layer_digests)),
	})
	return {}
}

// =============================================================================
// Store Lifecycle & Blob Paths
// =============================================================================

@(private)
ensure_dir :: proc(dir: string) -> bool {
	if os.is_dir(dir) {
		return true
	}
	err := os.make_directory_all(dir)
	return err == nil || os.is_dir(dir)
}

store_open :: proc(root_dir: string, allocator := context.allocator) -> (store: Store, err: OCI_Error) {
	trimmed := strings.trim_right(root_dir, "/")
	if len(trimmed) == 0 {
		return {}, .Store_IO_Failed
	}

	s := Store{
		root_dir        = strings.clone(trimmed, allocator),
		blobs_dir       = fmt.aprintf("%s/blobs/sha256", trimmed, allocator = allocator),
		rootfs_dir      = fmt.aprintf("%s/rootfs", trimmed, allocator = allocator),
		tmp_dir         = fmt.aprintf("%s/tmp", trimmed, allocator = allocator),
		leases_dir      = fmt.aprintf("%s/leases", trimmed, allocator = allocator),
		index_path      = fmt.aprintf("%s/index.dat", trimmed, allocator = allocator),
		index_lock_path = fmt.aprintf("%s/index.lock", trimmed, allocator = allocator),
		allocator       = allocator,
	}
	s.index.entries = make(#soa[dynamic]Image_Index_Entry, 0, 16, allocator)
	s.index.layer_digests = make([dynamic]string, 0, 32, allocator)

	if !ensure_dir(s.blobs_dir) || !ensure_dir(s.tmp_dir) || !ensure_dir(s.leases_dir) {
		store_close(&s)
		return {}, .Store_IO_Failed
	}

	lock_fd, lok := flock_acquire(s.index_lock_path, false)
	lerr := index_load(&s)
	if lok {
		flock_release(lock_fd)
	}
	if lerr != .None {
		store_close(&s)
		return {}, lerr
	}

	return s, .None
}

store_close :: proc(store: ^Store) {
	a := store.allocator
	index_destroy(&store.index, a)
	delete(store.root_dir, a)
	delete(store.blobs_dir, a)
	delete(store.rootfs_dir, a)
	delete(store.tmp_dir, a)
	delete(store.leases_dir, a)
	delete(store.index_path, a)
	delete(store.index_lock_path, a)
	store^ = {}
}

store_blob_path :: proc(store: ^Store, digest: string, allocator := context.allocator) -> (path: string, ok: bool) {
	algo, hex_str, valid := split_digest(digest)
	if !valid || algo != "sha256" {
		return "", false
	}
	return fmt.aprintf("%s/%s", store.blobs_dir, hex_str, allocator = allocator), true
}

// Checks whether a sha256 blob exists in the store and returns its byte size.
store_blob_size :: proc(store: ^Store, digest: string) -> (size: i64, ok: bool) {
	if store == nil {
		return 0, false
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	bpath, pok := store_blob_path(store, digest, a)
	if !pok || !os.is_file(bpath) {
		return 0, false
	}
	fi, serr := os.stat(bpath, a)
	if serr != nil {
		return 0, false
	}
	sz := fi.size
	os.file_info_delete(fi, a)
	return sz, true
}

// Detects the OCI layer media type from the first 4 magic bytes of a stored blob
// (gzip 1f 8b, zstd 28 b5 2f fd, or uncompressed OCI tar).
@(private)
store_blob_layer_media_type :: proc(store: ^Store, digest: string, allocator: mem.Allocator) -> string {
	bpath, pok := store_blob_path(store, digest, allocator)
	if !pok {
		return MEDIA_TYPE_OCI_LAYER_GZIP
	}
	cpath := strings.clone_to_cstring(bpath, allocator)
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return MEDIA_TYPE_OCI_LAYER_GZIP
	}
	defer posix.close(fd)
	magic: [4]u8
	n := posix.read(fd, &magic[0], 4)
	if n >= 2 && magic[0] == 0x1F && magic[1] == 0x8B {
		return MEDIA_TYPE_OCI_LAYER_GZIP
	}
	if n >= 4 && magic[0] == 0x28 && magic[1] == 0xB5 && magic[2] == 0x2F && magic[3] == 0xFD {
		return MEDIA_TYPE_OCI_LAYER_ZSTD
	}
	return MEDIA_TYPE_OCI_LAYER_TAR
}

// Content-addressed atomic blob write into blobs/sha256/<hex>.
// Deduplicates when an identical blob already exists on disk.
store_put_blob :: proc(
	store: ^Store,
	data: []u8,
	allocator := context.allocator,
) -> (digest: string, size: i64, err: OCI_Error) {
	if store == nil {
		return "", 0, .Store_IO_Failed
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	dig := compute_sha256_digest(data, allocator)
	defer if err != .None {
		delete(dig, allocator)
	}
	bpath, pok := store_blob_path(store, dig, a)
	if !pok {
		return "", 0, .Store_IO_Failed
	}
	if os.is_file(bpath) {
		if fi, serr := os.stat(bpath, a); serr == nil {
			existing_sz := fi.size
			os.file_info_delete(fi, a)
			if existing_sz == i64(len(data)) {
				return dig, existing_sz, .None
			}
		}
	}

	tmp := next_tmp_path(store, "blob", a)
	defer _ = os.remove(tmp)
	if werr := os.write_entire_file(tmp, data); werr != nil {
		return "", 0, .Store_IO_Failed
	}
	if rerr := os.rename(tmp, bpath); rerr != nil {
		if !os.is_file(bpath) {
			return "", 0, .Store_IO_Failed
		}
	}
	return dig, i64(len(data)), .None
}

@(private = "file")
format_unix_rfc3339 :: proc(unix_sec: i64, allocator: mem.Allocator) -> string {
	t := time.unix(unix_sec, 0)
	y, mon, d := time.date(t)
	h, m, s := time.clock(t)
	return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, int(mon), d, h, m, s, allocator = allocator)
}

// Commits a locally built OCI image (config JSON, manifest JSON, and index entries for all tags)
// into the store. Layer blobs must already be stored via `store_put_blob`.
// When `refs` is empty, records an untagged `<none>:<none>` entry indexed by manifest_digest.
store_commit_local_image :: proc(
	store: ^Store,
	refs: []string,
	cfg: Image_Config,
	layer_digests: []string,
	layer_sizes: []i64,
	history: []History_Entry = nil,
	created_at: i64 = 0,
	allocator := context.allocator,
	protected_rootfs_paths: []string = nil,
	alive_fn: PID_Alive_Fn = oci_is_pid_alive,
) -> (manifest_digest: string, config_digest: string, err: OCI_Error) {
	if store == nil || len(layer_digests) != len(layer_sizes) {
		return "", "", .Store_IO_Failed
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	// Validate all target refs upfront before mutating store index.
	parsed_refs := make([]Image_Ref, len(refs), a)
	for r, i in refs {
		pr, rerr := parse_image_ref(r, a)
		if rerr != .None || len(pr.digest) > 0 {
			return "", "", .Invalid_Reference
		}
		parsed_refs[i] = pr
	}

	// Verify all referenced layer blobs exist.
	descs := make([]Descriptor, len(layer_digests), a)
	layers_total: u64 = 0
	for d, i in layer_digests {
		sz, ok := store_blob_size(store, d)
		if !ok {
			return "", "", .Missing_Blob
		}
		eff_sz := layer_sizes[i] if layer_sizes[i] > 0 else sz
		descs[i] = Descriptor{
			media_type = store_blob_layer_media_type(store, d, a),
			digest     = d,
			size       = eff_sz,
		}
		if eff_sz > 0 {
			layers_total += u64(eff_sz)
		}
	}

	ts := created_at if created_at > 0 else time.to_unix_seconds(time.now())
	created_str := format_unix_rfc3339(ts, a)

	cfg_bytes := marshal_image_config_json(cfg, created_str, history, a)
	cfg_dig, cfg_sz, cfg_err := store_put_blob(store, cfg_bytes, allocator)
	if cfg_err != .None {
		return "", "", cfg_err
	}
	defer if err != .None {
		delete(cfg_dig, allocator)
	}

	manifest_bytes := marshal_image_manifest_json(cfg_dig, cfg_sz, descs, a)
	man_dig, man_sz, man_err := store_put_blob(store, manifest_bytes, allocator)
	if man_err != .None {
		return "", "", man_err
	}
	defer if err != .None {
		delete(man_dig, allocator)
	}

	total_size := layers_total + u64(max(cfg_sz, 0)) + u64(max(man_sz, 0))

	{
		lock_fd, lok := store_index_lock(store, true)
		if !lok {
			return "", "", .Store_IO_Failed
		}
		defer store_index_unlock(store, lock_fd)

		if rlerr := index_reload_locked(store); rlerr != .None {
			return "", "", rlerr
		}
		replaced := make([dynamic]Replaced_Entry_Info, 0, max(len(parsed_refs), 1), a)
		if len(parsed_refs) == 0 {
			untagged := Image_Ref{
				registry   = "",
				repository = "<none>",
				tag        = "<none>",
				canonical  = man_dig,
			}
			rep := index_upsert(store, untagged, man_dig, cfg_dig, layer_digests, total_size, ts, a)
			if rep.replaced do append(&replaced, rep)
		} else {
			for pr in parsed_refs {
				rep := index_upsert(store, pr, man_dig, cfg_dig, layer_digests, total_size, ts, a)
				if rep.replaced do append(&replaced, rep)
			}
		}
		if serr := index_save(store); serr != .None {
			return "", "", serr
		}
		if len(replaced) > 0 {
			gc_replaced_entries_locked(store, replaced[:], protected_rootfs_paths, alive_fn, a)
		}
	}
	return man_dig, cfg_dig, .None
}

// Resolves a store index entry by canonical image ref, exact manifest/config digest,
// or unambiguous hex digest prefix (>= 3 chars).
@(private)
find_index_by_ref_or_id :: proc(store: ^Store, query: string) -> (idx: int, err: OCI_Error) {
	if store == nil || len(query) == 0 {
		return -1, .Invalid_Reference
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	// 1. Direct exact canonical ref lookup (including untagged manifest_digest canonical refs).
	if exact := index_find(&store.index, query); exact >= 0 {
		return exact, .None
	}

	// 2. Parsed OCI image reference lookup.
	if ref, ref_err := parse_image_ref(query, a); ref_err == .None {
		if found := index_find(&store.index, ref.canonical); found >= 0 {
			return found, .None
		}
	}

	// 3. Match by full manifest/config digest or hex prefix (>= 3 chars).
	q_hex := query
	if _, h, ok := split_digest(query); ok {
		q_hex = h
	}
	matched_idx := -1
	matched_manifest := ""
	distinct_count := 0
	for i := 0; i < len(store.index.entries); i += 1 {
		e := store.index.entries[i]
		hit := false
		if e.manifest_digest == query || e.config_digest == query {
			hit = true
		} else if len(q_hex) >= 3 {
			if _, mh, ok := split_digest(e.manifest_digest); ok && strings.has_prefix(mh, q_hex) {
				hit = true
			} else if _, ch, ok := split_digest(e.config_digest); ok && strings.has_prefix(ch, q_hex) {
				hit = true
			}
		}
		if hit {
			if distinct_count == 0 {
				matched_idx = i
				matched_manifest = e.manifest_digest
				distinct_count = 1
			} else if e.manifest_digest != matched_manifest {
				distinct_count += 1
			}
		}
	}
	if distinct_count == 1 {
		return matched_idx, .None
	}
	if distinct_count > 1 {
		return -1, .Invalid_Reference
	}
	return -1, .Image_Not_Cached
}

// Tags an existing local OCI image (by ref or ID prefix) under a new repository[:tag] reference
// without duplicating any blobs.
tag_image :: proc(
	store: ^Store,
	source_ref: string,
	target_ref: string,
	protected_rootfs_paths: []string = nil,
	alive_fn: PID_Alive_Fn = oci_is_pid_alive,
) -> OCI_Error {
	if store == nil {
		return .Store_IO_Failed
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	dst_ref, dst_err := parse_image_ref(target_ref, a)
	if dst_err != .None || len(dst_ref.digest) > 0 {
		return .Invalid_Reference
	}

	lock_fd, lok := store_index_lock(store, true)
	if !lok {
		return .Store_IO_Failed
	}
	defer store_index_unlock(store, lock_fd)
	if rlerr := index_reload_locked(store); rlerr != .None {
		return rlerr
	}

	src_idx, serr := find_index_by_ref_or_id(store, source_ref)
	if serr != .None {
		return serr
	}

	src_entry := store.index.entries[src_idx]
	manifest_dig := strings.clone(src_entry.manifest_digest, a)
	config_dig := strings.clone(src_entry.config_digest, a)
	total_sz := src_entry.total_size
	pulled_at := src_entry.pulled_at

	lstart := int(src_entry.layer_start)
	lcount := int(src_entry.layer_count)
	layers_copy := make([]string, lcount, a)
	for i in 0 ..< lcount {
		layers_copy[i] = strings.clone(store.index.layer_digests[lstart + i], a)
	}

	rep := index_upsert(store, dst_ref, manifest_dig, config_dig, layers_copy, total_sz, pulled_at, a)
	if save_err := index_save(store); save_err != .None {
		return save_err
	}
	if rep.replaced {
		reps := [1]Replaced_Entry_Info{rep}
		gc_replaced_entries_locked(store, reps[:], protected_rootfs_paths, alive_fn, a)
	}
	return .None
}

// Looks up a locally cached image by image ref OR by digest/ID prefix (including untagged images).
lookup_image_by_ref_or_id :: proc(
	store: ^Store,
	query: string,
	allocator := context.allocator,
	target_os := "",
	target_arch := "",
	platform_explicit := false,
) -> (img: Pulled_Image, err: OCI_Error) {
	if store == nil {
		return {}, .Store_IO_Failed
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	reg: string
	repo: string
	tag: string
	canon: string
	man_dig: string
	cfg_dig: string
	total_sz: u64
	pulled_at: i64
	snap_layers: []string

	{
		lock_fd, lok := store_index_lock(store, false)
		if !lok {
			return {}, .Store_IO_Failed
		}
		defer store_index_unlock(store, lock_fd)
		if rlerr := index_reload_locked(store); rlerr != .None {
			return {}, rlerr
		}
		idx, ferr := find_index_by_ref_or_id(store, query)
		if ferr != .None {
			return {}, ferr
		}
		entry := store.index.entries[idx]
		reg = strings.clone(entry.registry, a)
		repo = strings.clone(entry.repository, a)
		tag = strings.clone(entry.tag, a)
		canon = strings.clone(entry.canonical_ref, a)
		man_dig = strings.clone(entry.manifest_digest, a)
		cfg_dig = strings.clone(entry.config_digest, a)
		total_sz = entry.total_size
		pulled_at = entry.pulled_at
		n_l := int(entry.layer_count)
		lstart := int(entry.layer_start)
		snap_layers = make([]string, n_l, a)
		for i := 0; i < n_l; i += 1 {
			snap_layers[i] = strings.clone(store.index.layer_digests[lstart + i], a)
		}
	}

	cfg_path, cfg_pok := store_blob_path(store, cfg_dig, a)
	if !cfg_pok || !os.is_file(cfg_path) {
		return {}, .Missing_Blob
	}
	cfg_bytes, rerr := os.read_entire_file(cfg_path, a)
	if rerr != nil {
		return {}, .Store_IO_Failed
	}
	img_cfg, perr := parse_image_config(cfg_bytes, allocator)
	if perr != .None {
		return {}, perr
	}
	defer if err != .None {
		image_config_destroy(&img_cfg, allocator)
	}

	cfg_os, cfg_arch, cfg_plat_ok := resolve_config_platform(img_cfg.os, img_cfg.architecture)
	if !cfg_plat_ok {
		cfg_os = img_cfg.os if len(img_cfg.os) > 0 else "linux"
		cfg_arch = img_cfg.architecture if len(img_cfg.architecture) > 0 else "arm64"
	}
	if !platform_matches_lookup(cfg_os, cfg_arch, target_os, target_arch, platform_explicit) {
		return {}, .No_Matching_Platform
	}

	n_layers := len(snap_layers)
	layer_paths := make([]string, n_layers, allocator)
	layer_digests := make([]string, n_layers, allocator)
	defer if err != .None {
		for p in layer_paths do delete(p, allocator)
		delete(layer_paths, allocator)
		for d in layer_digests do delete(d, allocator)
		delete(layer_digests, allocator)
	}

	for i := 0; i < n_layers; i += 1 {
		dig := snap_layers[i]
		lpath, pok := store_blob_path(store, dig, allocator)
		if !pok || !os.is_file(lpath) {
			delete(lpath, allocator)
			return {}, .Missing_Blob
		}
		layer_paths[i] = lpath
		layer_digests[i] = strings.clone(dig, allocator)
	}

	ref := Image_Ref{
		registry   = strings.clone(reg, allocator),
		repository = strings.clone(repo, allocator),
		tag        = strings.clone(tag, allocator),
		canonical  = strings.clone(canon, allocator),
	}

	return Pulled_Image{
		ref              = ref,
		manifest_digest  = strings.clone(man_dig, allocator),
		config_digest    = strings.clone(cfg_dig, allocator),
		config           = img_cfg,
		resolved_os      = strings.clone(cfg_os, allocator),
		resolved_arch    = strings.clone(cfg_arch, allocator),
		layer_paths      = layer_paths,
		layer_digests    = layer_digests,
		total_size       = total_sz,
		pulled_at        = pulled_at,
		from_cache       = true,
		bytes_downloaded = 0,
		blobs_downloaded = 0,
		blobs_cached     = 1 + n_layers,
	}, .None
}

@(private)
platform_matches_lookup :: proc(
	img_os: string,
	img_arch: string,
	target_os: string,
	target_arch: string,
	platform_explicit: bool,
) -> bool {
	if len(target_os) == 0 && len(target_arch) == 0 && !platform_explicit {
		return true
	}
	eff_os := target_os if len(target_os) > 0 else "linux"
	eff_arch := target_arch if len(target_arch) > 0 else "arm64"
	plat_buf: [64]u8
	plat_str := fmt.bprintf(plat_buf[:], "%s/%s", eff_os, eff_arch)
	want_os, want_arch, plat_ok := normalize_platform(plat_str)
	if !plat_ok {
		return false
	}
	if img_os == want_os && img_arch == want_arch {
		return true
	}
	// When --platform was omitted and target is default linux/arm64, a locally cached
	// linux/amd64 image (e.g. pulled via auto-fallback) is a valid cache hit.
	if !platform_explicit && want_os == "linux" && want_arch == "arm64" && img_os == "linux" && img_arch == "amd64" {
		return true
	}
	return false
}

// =============================================================================
// Authenticated Registry HTTP Helpers
// =============================================================================

@(private)
registry_scheme :: proc(opts: Pull_Options) -> string {
	return "http" if opts.insecure_http else "https"
}

@(private)
compute_sha256_digest :: proc(data: []u8, allocator: mem.Allocator) -> string {
	raw: [32]u8
	_ = hash.hash_bytes_to_buffer(.SHA256, data, raw[:])
	hex_bytes := hex.encode(raw[:], allocator)
	defer delete(hex_bytes, allocator)
	return fmt.aprintf("sha256:%s", string(hex_bytes), allocator = allocator)
}

@(private)
Shared_Auth_State :: struct {
	mu:              sync.Mutex,
	bearer_token:    string,
	token_allocator: mem.Allocator,
	use_basic:       bool,
	basic_auth:      string,
	username:        string,
	identity_token:  string,
}

@(private)
shared_auth_destroy :: proc(auth: ^Shared_Auth_State) {
	if auth == nil do return
	sync.mutex_lock(&auth.mu)
	defer sync.mutex_unlock(&auth.mu)
	if len(auth.bearer_token) > 0 {
		zero_string_bytes(auth.bearer_token)
		delete(auth.bearer_token, auth.token_allocator)
		auth.bearer_token = ""
	}
}

@(private)
shared_auth_snapshot :: proc(auth: ^Shared_Auth_State, allocator: mem.Allocator) -> string {
	if auth == nil do return ""
	sync.mutex_lock(&auth.mu)
	defer sync.mutex_unlock(&auth.mu)
	if len(auth.bearer_token) == 0 do return ""
	return strings.clone(auth.bearer_token, allocator)
}

@(private)
shared_auth_has_newer_token :: proc(auth: ^Shared_Auth_State, prev_token: string) -> bool {
	if auth == nil do return false
	sync.mutex_lock(&auth.mu)
	defer sync.mutex_unlock(&auth.mu)
	return len(auth.bearer_token) > 0 && auth.bearer_token != prev_token
}

@(private)
shared_auth_set_token :: proc(auth: ^Shared_Auth_State, new_token: string) {
	if auth == nil do return
	sync.mutex_lock(&auth.mu)
	defer sync.mutex_unlock(&auth.mu)
	if len(auth.bearer_token) > 0 {
		zero_string_bytes(auth.bearer_token)
		delete(auth.bearer_token, auth.token_allocator)
	}
	auth.bearer_token = strings.clone(new_token, auth.token_allocator)
	auth.use_basic = false
}

@(private)
shared_auth_should_use_basic :: proc(auth: ^Shared_Auth_State) -> bool {
	if auth == nil do return false
	sync.mutex_lock(&auth.mu)
	defer sync.mutex_unlock(&auth.mu)
	return auth.use_basic
}

@(private)
shared_auth_enable_basic :: proc(auth: ^Shared_Auth_State) {
	if auth == nil do return
	sync.mutex_lock(&auth.mu)
	defer sync.mutex_unlock(&auth.mu)
	auth.use_basic = true
}

// Executes an HTTP request against an OCI v2 registry with automatic Bearer & Basic
// challenge negotiation (including scope upgrades on 401).
@(private)
registry_request_with_auth :: proc(
	client: HTTP_Client,
	base_req: HTTP_Request,
	auth: ^Shared_Auth_State,
	basic_auth: string,
	timeout_seconds: i64,
	allocator: mem.Allocator,
	progress_cb: Progress_Proc = nil,
	progress_userdata: rawptr = nil,
	cancel_flag: ^bool = nil,
	send_auth := true,
) -> (
	resp: HTTP_Response,
	err: OCI_Error,
) {
	eff_basic := basic_auth
	eff_user := ""
	eff_id_tok := ""
	if auth != nil {
		if len(eff_basic) == 0 do eff_basic = auth.basic_auth
		eff_user = auth.username
		eff_id_tok = auth.identity_token
	}

	for attempt := 0; attempt < 2; attempt += 1 {
		if cancel_flag != nil && sync.atomic_load(cancel_flag) {
			return {}, .HTTP_Failed
		}

		hdrs := make([dynamic]HTTP_Header, 0, len(base_req.headers) + 1, allocator)
		defer delete(hdrs)
		for h in base_req.headers {
			append(&hdrs, h)
		}

		tok_snap := shared_auth_snapshot(auth, allocator)
		defer {
			zero_string_bytes(tok_snap)
			delete(tok_snap, allocator)
		}
		auth_buf := ""
		defer {
			zero_string_bytes(auth_buf)
			delete(auth_buf, allocator)
		}
		sent_basic := false

		if send_auth {
			if len(tok_snap) > 0 {
				auth_buf = fmt.aprintf("Bearer %s", tok_snap, allocator = allocator)
				append(&hdrs, HTTP_Header{name = "Authorization", value = auth_buf})
			} else if shared_auth_should_use_basic(auth) && len(eff_basic) > 0 {
				append(&hdrs, HTTP_Header{name = "Authorization", value = eff_basic})
				sent_basic = true
			} else if len(eff_basic) > 0 && attempt > 0 {
				append(&hdrs, HTTP_Header{name = "Authorization", value = eff_basic})
				sent_basic = true
			}
		}

		req := base_req
		req.headers = hdrs[:]
		if req.timeout_seconds <= 0 {
			req.timeout_seconds = timeout_seconds
		}
		if req.cancel_flag == nil {
			req.cancel_flag = cancel_flag
		}

		r, herr := client.request(client.user_data, req, allocator)
		if herr != .None {
			return {}, .HTTP_Failed
		}

		if r.status_code == 401 && attempt == 0 && send_auth {
			www_hdr, has_www := http_header_get(r.headers[:], "WWW-Authenticate")
			if !has_www {
				http_response_destroy(&r, allocator)
				return {}, .Unauthorized
			}
			ch, chok := parse_www_authenticate(www_hdr, allocator)
			http_response_destroy(&r, allocator)
			if !chok {
				return {}, .Auth_Challenge_Malformed
			}
			defer auth_challenge_destroy(&ch, allocator)

			switch ch.kind {
			case .Bearer:
				if shared_auth_has_newer_token(auth, tok_snap) {
					continue
				}
				emit_progress(progress_cb, progress_userdata, Progress_Event{
					phase  = .Authenticating,
					detail = ch.realm,
				})
				new_tok, terr := fetch_bearer_token(
					client,
					Bearer_Challenge{realm = ch.realm, service = ch.service, scope = ch.scope},
					eff_basic,
					timeout_seconds,
					allocator,
					cancel_flag,
					eff_user,
					eff_id_tok,
					base_req.insecure_http,
				)
				if terr != .None {
					return {}, terr
				}
				defer {
					zero_string_bytes(new_tok)
					delete(new_tok, allocator)
				}
				shared_auth_set_token(auth, new_tok)
				continue

			case .Basic:
				if sent_basic || len(eff_basic) == 0 {
					return {}, .Unauthorized
				}
				shared_auth_enable_basic(auth)
				continue

			case .Unknown:
				return {}, .Auth_Challenge_Malformed
			}
		}

		return r, .None
	}

	return {}, .Unauthorized
}

@(private)
Guarded_Progress :: struct {
	mu:       sync.Mutex,
	cb:       Progress_Proc,
	userdata: rawptr,
}

@(private)
guarded_progress_cb :: proc(user_data: rawptr, ev: Progress_Event) {
	if user_data == nil do return
	gp := (^Guarded_Progress)(user_data)
	if gp.cb == nil do return
	sync.mutex_lock(&gp.mu)
	defer sync.mutex_unlock(&gp.mu)
	gp.cb(gp.userdata, ev)
}

// Zero-allocation streaming SHA-256 verification of a file on disk against a `sha256:<hex>` digest.
@(private)
verify_file_sha256_matches_digest :: proc(path: string, digest: string) -> bool {
	algo, expected_hex, valid := split_digest(digest)
	if !valid || algo != "sha256" {
		return false
	}
	f, oerr := os.open(path, os.O_RDONLY)
	if oerr != nil {
		return false
	}
	defer _ = os.close(f)

	ctx: hash.Context
	hash.init(&ctx, .SHA256)

	buf: [64 * 1024]u8
	for {
		n, rerr := os.read(f, buf[:])
		if n > 0 {
			hash.update(&ctx, buf[:n])
		}
		if rerr == .EOF {
			break
		}
		if rerr != nil {
			return false
		}
		if n == 0 {
			break
		}
	}

	raw: [32]u8
	hash.final(&ctx, raw[:])
	hex_digits := "0123456789abcdef"
	actual_hex: [64]u8
	for b, i in raw {
		actual_hex[i * 2] = hex_digits[b >> 4]
		actual_hex[i * 2 + 1] = hex_digits[b & 0x0F]
	}
	return string(actual_hex[:]) == expected_hex
}

@(private)
check_cached_blob :: proc(
	store: ^Store,
	digest: string,
	expected_size: i64,
	scratch_alloc: mem.Allocator,
) -> (
	final_path: string,
	path_ok: bool,
	cached: bool,
	bytes_on_disk: u64,
) {
	final_path, path_ok = store_blob_path(store, digest, scratch_alloc)
	if !path_ok {
		return "", false, false, 0
	}
	if os.is_file(final_path) {
		fi, serr := os.stat(final_path, scratch_alloc)
		if serr == nil {
			sz_i64 := fi.size
			os.file_info_delete(fi, scratch_alloc)
			if sz_i64 >= 0 {
				sz := u64(sz_i64)
				if expected_size > 0 {
					if sz > 0 && sz == u64(expected_size) {
						return final_path, true, true, sz
					}
				} else {
					// Zero or unknown expected_size: verify full SHA-256 on disk
					// so empty/truncated/corrupt cached files never pass as cache hits.
					if verify_file_sha256_matches_digest(final_path, digest) {
						return final_path, true, true, sz
					}
				}
			}
		}
	}
	return final_path, true, false, 0
}

@(private)
registry_get_with_auth :: proc(
	client: HTTP_Client,
	url: string,
	accept: string,
	auth: ^Shared_Auth_State,
	basic_auth: string,
	timeout_seconds: i64,
	allocator: mem.Allocator,
	progress_cb: Progress_Proc = nil,
	progress_userdata: rawptr = nil,
	cancel_flag: ^bool = nil,
	insecure_http := false,
) -> (
	resp: HTTP_Response,
	err: OCI_Error,
) {
	hdrs: [1]HTTP_Header
	hdr_slice: []HTTP_Header = nil
	if len(accept) > 0 {
		hdrs[0] = HTTP_Header{name = "Accept", value = accept}
		hdr_slice = hdrs[:1]
	}
	return registry_request_with_auth(client, HTTP_Request{
		method          = "GET",
		url             = url,
		headers         = hdr_slice,
		timeout_seconds = timeout_seconds,
		cancel_flag     = cancel_flag,
		insecure_http   = insecure_http,
	}, auth, basic_auth, timeout_seconds, allocator, progress_cb, progress_userdata, cancel_flag)
}

@(private)
Blob_Progress_Bridge :: struct {
	cb:        Progress_Proc,
	userdata:  rawptr,
	blob_kind: Blob_Kind,
	digest:    string,
	index:     int,
	total:     int,
}

@(private)
blob_http_progress_cb :: proc(user_data: rawptr, downloaded: u64, total: u64) {
	if user_data == nil do return
	b := (^Blob_Progress_Bridge)(user_data)
	if b.cb == nil do return
	b.cb(b.userdata, Progress_Event{
		phase       = .Blob_Download_Progress,
		blob_kind   = b.blob_kind,
		digest      = b.digest,
		index       = b.index,
		total       = b.total,
		bytes_done  = downloaded,
		bytes_total = total,
	})
}

@(private)
ensure_blob_present :: proc(
	store: ^Store,
	client: HTTP_Client,
	scheme: string,
	ref: Image_Ref,
	desc: Descriptor,
	auth: ^Shared_Auth_State,
	basic_auth: string,
	timeout_seconds: i64,
	scratch_alloc: mem.Allocator,
	blob_kind: Blob_Kind = .Layer,
	blob_index := 0,
	blob_total := 1,
	progress_cb: Progress_Proc = nil,
	progress_userdata: rawptr = nil,
	cancel_flag: ^bool = nil,
) -> (
	blob_path: string,
	downloaded: bool,
	bytes_on_disk: u64,
	err: OCI_Error,
) {
	final_path, pok, is_cached, cached_sz := check_cached_blob(store, desc.digest, desc.size, scratch_alloc)
	if !pok {
		return "", false, 0, .Invalid_Manifest
	}

	if cancel_flag != nil && sync.atomic_load(cancel_flag) {
		return "", false, 0, .HTTP_Failed
	}

	// Fast O(1) content-addressed cache hit!
	if is_cached {
		emit_progress(progress_cb, progress_userdata, Progress_Event{
			phase       = .Blob_Cached,
			blob_kind   = blob_kind,
			digest      = desc.digest,
			index       = blob_index,
			total       = blob_total,
			bytes_done  = cached_sz,
			bytes_total = cached_sz,
			done        = true,
		})
		return final_path, false, cached_sz, .None
	}

	expected_sz := u64(desc.size) if desc.size > 0 else 0
	emit_progress(progress_cb, progress_userdata, Progress_Event{
		phase       = .Blob_Download_Start,
		blob_kind   = blob_kind,
		digest      = desc.digest,
		index       = blob_index,
		total       = blob_total,
		bytes_total = expected_sz,
	})

	blob_url := fmt.aprintf("%s://%s/v2/%s/blobs/%s", scheme, ref.registry, ref.repository, desc.digest, allocator = scratch_alloc)
	tmp_path := next_tmp_path(store, "blob", scratch_alloc)
	defer _ = os.remove(tmp_path) // no-op after successful atomic rename

	bridge := Blob_Progress_Bridge{
		cb        = progress_cb,
		userdata  = progress_userdata,
		blob_kind = blob_kind,
		digest    = desc.digest,
		index     = blob_index,
		total     = blob_total,
	}

	eff_basic := basic_auth
	eff_user := ""
	eff_id_tok := ""
	if auth != nil {
		if len(eff_basic) == 0 do eff_basic = auth.basic_auth
		eff_user = auth.username
		eff_id_tok = auth.identity_token
	}

	for attempt := 0; attempt < 2; attempt += 1 {
		if cancel_flag != nil && sync.atomic_load(cancel_flag) {
			return "", false, 0, .HTTP_Failed
		}
		hdrs: [1]HTTP_Header
		hdr_count := 0
		tok_snap := shared_auth_snapshot(auth, scratch_alloc)
		defer {
			zero_string_bytes(tok_snap)
			delete(tok_snap, scratch_alloc)
		}
		auth_buf := ""
		defer {
			zero_string_bytes(auth_buf)
			delete(auth_buf, scratch_alloc)
		}
		sent_basic := false
		if len(tok_snap) > 0 {
			auth_buf = fmt.aprintf("Bearer %s", tok_snap, allocator = scratch_alloc)
			hdrs[0] = HTTP_Header{name = "Authorization", value = auth_buf}
			hdr_count = 1
		} else if shared_auth_should_use_basic(auth) && len(eff_basic) > 0 {
			hdrs[0] = HTTP_Header{name = "Authorization", value = eff_basic}
			hdr_count = 1
			sent_basic = true
		}

		dl, herr := client.download_to_file(client.user_data, HTTP_Request{
			method            = "GET",
			url               = blob_url,
			headers           = hdrs[:hdr_count],
			timeout_seconds   = timeout_seconds,
			progress_cb       = blob_http_progress_cb if progress_cb != nil else nil,
			progress_userdata = rawptr(&bridge) if progress_cb != nil else nil,
			expected_size     = expected_sz,
			cancel_flag       = cancel_flag,
			insecure_http     = scheme == "http",
		}, tmp_path, scratch_alloc)
		if herr != .None {
			return "", false, 0, .HTTP_Failed
		}
		defer http_download_result_destroy(&dl, scratch_alloc)

		if dl.status_code == 401 && attempt == 0 {
			www_hdr, has_www := http_header_get(dl.headers[:], "WWW-Authenticate")
			if !has_www {
				return "", false, 0, .Unauthorized
			}
			ch, chok := parse_www_authenticate(www_hdr, scratch_alloc)
			if !chok {
				return "", false, 0, .Auth_Challenge_Malformed
			}
			defer auth_challenge_destroy(&ch, scratch_alloc)

			switch ch.kind {
			case .Bearer:
				if shared_auth_has_newer_token(auth, tok_snap) {
					continue
				}

				emit_progress(progress_cb, progress_userdata, Progress_Event{
					phase  = .Authenticating,
					detail = ch.realm,
				})
				new_tok, terr := fetch_bearer_token(
					client,
					Bearer_Challenge{realm = ch.realm, service = ch.service, scope = ch.scope},
					eff_basic,
					timeout_seconds,
					scratch_alloc,
					cancel_flag,
					eff_user,
					eff_id_tok,
					scheme == "http",
				)
				if terr != .None {
					return "", false, 0, terr
				}
				defer {
					zero_string_bytes(new_tok)
					delete(new_tok, scratch_alloc)
				}
				shared_auth_set_token(auth, new_tok)
				continue

			case .Basic:
				if sent_basic || len(eff_basic) == 0 {
					return "", false, 0, .Unauthorized
				}
				shared_auth_enable_basic(auth)
				continue

			case .Unknown:
				return "", false, 0, .Auth_Challenge_Malformed
			}
		}

		if dl.status_code == 404 {
			return "", false, 0, .Not_Found
		}
		if dl.status_code == 401 || dl.status_code == 403 {
			return "", false, 0, .Unauthorized
		}
		if dl.status_code < 200 || dl.status_code >= 300 {
			return "", false, 0, .Unexpected_Status
		}

		emit_progress(progress_cb, progress_userdata, Progress_Event{
			phase       = .Blob_Verifying,
			blob_kind   = blob_kind,
			digest      = desc.digest,
			index       = blob_index,
			total       = blob_total,
			bytes_done  = dl.bytes_written,
			bytes_total = dl.bytes_written,
		})

		// Verify streaming SHA-256 against manifest descriptor digest!
		actual_digest := fmt.aprintf("sha256:%s", dl.sha256_hex, allocator = scratch_alloc)
		if actual_digest != desc.digest {
			_ = os.remove(tmp_path)
			return "", false, 0, .Digest_Mismatch
		}

		// Atomically publish verified blob into content-addressed store.
		if rerr := os.rename(tmp_path, final_path); rerr != nil {
			_ = os.remove(tmp_path)
			if !os.is_file(final_path) {
				return "", false, 0, .Store_IO_Failed
			}
		}
		emit_progress(progress_cb, progress_userdata, Progress_Event{
			phase       = .Blob_Verified,
			blob_kind   = blob_kind,
			digest      = desc.digest,
			index       = blob_index,
			total       = blob_total,
			bytes_done  = dl.bytes_written,
			bytes_total = dl.bytes_written,
			done        = true,
		})
		return final_path, true, dl.bytes_written, .None
	}

	return "", false, 0, .Unauthorized
}

@(private)
Layer_Slot_Kind :: enum u8 {
	Cached,
	Job,
	Duplicate_Of_Job,
}

@(private)
Layer_Slot_Plan :: struct {
	kind:          Layer_Slot_Kind,
	job_idx:       int,
	final_path:    string,
	bytes_on_disk: u64,
}

@(private)
Layer_Download_Job :: struct {
	desc:          Descriptor,
	final_path:    string,
	primary_index: int,
	downloaded:    bool,
	bytes_on_disk: u64,
	succeeded:     bool,
}

@(private)
Layer_Worker_Pool :: struct {
	store:             ^Store,
	base_client:       HTTP_Client,
	use_curl_sessions: bool,
	scheme:            string,
	ref:               Image_Ref,
	auth:              ^Shared_Auth_State,
	basic_auth:        string,
	timeout_sec:       i64,
	total_layers:      int,
	progress_cb:       Progress_Proc,
	progress_userdata: rawptr,

	jobs:              []Layer_Download_Job,
	next_job:          int,
	failed:            bool,
	err_mu:            sync.Mutex,
	first_err:         OCI_Error,
}

@(private)
layer_worker_run :: proc(pool: ^Layer_Worker_Pool) {
	worker_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&worker_arena)
	defer mem.dynamic_arena_destroy(&worker_arena)
	worker_alloc := mem.dynamic_arena_allocator(&worker_arena)

	worker_sess: Curl_Worker_Session
	worker_client := pool.base_client
	if pool.use_curl_sessions {
		worker_sess = curl_worker_session_init()
		worker_client = curl_worker_http_client(&worker_sess)
	}
	defer if pool.use_curl_sessions {
		curl_worker_session_destroy(&worker_sess)
	}

	for {
		if sync.atomic_load(&pool.failed) {
			break
		}
		idx := sync.atomic_add(&pool.next_job, 1)
		if idx >= len(pool.jobs) {
			break
		}
		free_all(worker_alloc)

		job := &pool.jobs[idx]
		_, ldl, lsz, lerr := ensure_blob_present(
			pool.store,
			worker_client,
			pool.scheme,
			pool.ref,
			job.desc,
			pool.auth,
			pool.basic_auth,
			pool.timeout_sec,
			worker_alloc,
			.Layer,
			job.primary_index,
			pool.total_layers,
			pool.progress_cb,
			pool.progress_userdata,
			&pool.failed,
		)
		if lerr != .None {
			sync.mutex_lock(&pool.err_mu)
			if pool.first_err == .None {
				pool.first_err = lerr
			}
			sync.mutex_unlock(&pool.err_mu)
			sync.atomic_store(&pool.failed, true)
			break
		}

		job.downloaded = ldl
		job.bytes_on_disk = lsz
		job.succeeded = true
	}
}

@(private)
layer_worker_thread_proc :: proc(th: ^thread.Thread) {
	defer free_all(context.temp_allocator)
	pool := (^Layer_Worker_Pool)(th.data)
	if pool == nil do return
	layer_worker_run(pool)
}

// =============================================================================
// Public Store Operations: pull_image, lookup_image, list_images, remove_image
// =============================================================================

pull_image :: proc(
	store: ^Store,
	ref_str: string,
	opts := Pull_Options{},
	allocator := context.allocator,
) -> (
	img: Pulled_Image,
	err: OCI_Error,
) {
	ref, ref_err := parse_image_ref(ref_str, allocator)
	if ref_err != .None {
		return {}, .Invalid_Reference
	}
	defer if err != .None {
		destroy_image_ref(&ref, allocator)
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	alive_fn: PID_Alive_Fn = opts.pid_alive_fn if opts.pid_alive_fn != nil else PID_Alive_Fn(oci_is_pid_alive)
	// Self-heal dead-PID temp files from aborted pulls while preserving live concurrent pulls.
	_, _ = sweep_dead_tmp_files(store, alive_fn)

	client := opts.client
	if client.request == nil || client.download_to_file == nil {
		client = default_http_client()
	}
	use_curl_sessions := is_default_curl_client(client)
	main_sess: Curl_Worker_Session
	main_client := client
	if use_curl_sessions {
		main_sess = curl_worker_session_init()
		main_client = curl_worker_http_client(&main_sess)
	}
	defer if use_curl_sessions {
		curl_worker_session_destroy(&main_sess)
	}

	target_os := "linux"
	target_arch := "arm64"
	if len(opts.target_os) > 0 || len(opts.target_arch) > 0 {
		eff_os := opts.target_os if len(opts.target_os) > 0 else "linux"
		eff_arch := opts.target_arch if len(opts.target_arch) > 0 else "arm64"
		plat_buf: [64]u8
		plat_str := fmt.bprintf(plat_buf[:], "%s/%s", eff_os, eff_arch)
		norm_os, norm_arch, plat_ok := normalize_platform(plat_str)
		if !plat_ok {
			return {}, .No_Matching_Platform
		}
		target_os = norm_os
		target_arch = norm_arch
	}
	allow_amd64_fallback := !opts.platform_explicit && target_os == "linux" && target_arch == "arm64"

	timeout_sec := opts.timeout_seconds if opts.timeout_seconds > 0 else i64(120)
	scheme := registry_scheme(opts)

	basic_auth := ""
	creds_username := ""
	creds_id_token := ""
	creds_password := ""
	if !opts.disable_docker_config {
		creds, found := resolve_registry_credentials(ref.registry, Auth_Options{
			config_path        = opts.docker_config_path,
			disable_config     = opts.disable_docker_config,
			helper_exec        = opts.helper_exec,
			helper_userdata    = opts.helper_userdata,
			helper_search_path = opts.helper_search_path,
		}, a)
		if found {
			if ba, bok := credentials_to_basic_auth_header(creds, a); bok {
				basic_auth = ba
			}
			creds_username = creds.username
			creds_password = creds.password
			creds_id_token = creds.identity_token
		}
	}
	defer {
		zero_string_bytes(basic_auth)
		zero_string_bytes(creds_password)
		zero_string_bytes(creds_id_token)
	}

	gc_lease, _ := store_acquire_gc_lease(store, a)
	defer store_release_gc_lease(&gc_lease)

	auth := Shared_Auth_State{
		token_allocator = allocator,
		basic_auth      = basic_auth,
		username        = creds_username,
		identity_token  = creds_id_token,
	}
	defer shared_auth_destroy(&auth)

	emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
		phase         = .Pull_Start,
		ref_input     = ref_str,
		canonical_ref = ref.canonical,
		detail        = ref.registry,
	})

	// 1. Fetch top-level manifest (or manifest list / OCI index).
	man_ref := image_ref_manifest_reference(ref)
	man_url := fmt.aprintf("%s://%s/v2/%s/manifests/%s", scheme, ref.registry, ref.repository, man_ref, allocator = a)

	emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
		phase         = .Manifest_Resolving,
		ref_input     = ref_str,
		canonical_ref = ref.canonical,
		detail        = "manifest",
	})

	man_resp, merr := registry_get_with_auth(main_client, man_url, ACCEPT_MANIFEST_HEADER, &auth, basic_auth, timeout_sec, a, opts.progress_cb, opts.progress_userdata, nil, opts.insecure_http)
	if merr != .None {
		return {}, merr
	}
	if man_resp.status_code == 404 {
		return {}, .Not_Found
	}
	if man_resp.status_code == 401 || man_resp.status_code == 403 {
		return {}, .Unauthorized
	}
	if man_resp.status_code < 200 || man_resp.status_code >= 300 {
		return {}, .Unexpected_Status
	}

	// If pinned by @sha256:..., verify top-level manifest digest.
	top_actual_dig := compute_sha256_digest(man_resp.body[:], a)
	if len(ref.digest) > 0 && top_actual_dig != ref.digest {
		return {}, .Digest_Mismatch
	}

	ct, _ := http_header_get(man_resp.headers[:], "Content-Type")
	parsed_doc, perr := parse_manifest_or_index(man_resp.body[:], ct, a)
	if perr != .None {
		return {}, perr
	}

	manifest_bytes := man_resp.body[:]
	manifest_digest := top_actual_dig
	platform_manifest: Image_Manifest
	resolved_os := target_os
	resolved_arch := target_arch
	fell_back_to_amd64 := false
	from_index := parsed_doc.kind == .Index

	// 2. If OCI Index / Docker Manifest List, select requested platform (with optional
	//    linux/amd64 auto-fallback when --platform was not explicitly pinned) and fetch it.
	if from_index {
		selected, sel_ok := select_platform_descriptor(parsed_doc.manifests, target_os, target_arch)
		if !sel_ok && allow_amd64_fallback {
			selected, sel_ok = select_platform_descriptor(parsed_doc.manifests, "linux", "amd64")
			if sel_ok {
				resolved_os = "linux"
				resolved_arch = "amd64"
				fell_back_to_amd64 = true
			}
		}
		if !sel_ok {
			return {}, .No_Matching_Platform
		}

		plat_buf: [64]u8
		plat_detail := fmt.bprintf(plat_buf[:], "%s/%s", resolved_os, resolved_arch)
		emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
			phase         = .Manifest_Resolving,
			ref_input     = ref_str,
			canonical_ref = ref.canonical,
			detail        = plat_detail,
			digest        = selected.digest,
		})

		plat_url := fmt.aprintf("%s://%s/v2/%s/manifests/%s", scheme, ref.registry, ref.repository, selected.digest, allocator = a)
		plat_resp, plerr := registry_get_with_auth(main_client, plat_url, ACCEPT_SINGLE_MANIFEST_HEADER, &auth, basic_auth, timeout_sec, a, opts.progress_cb, opts.progress_userdata, nil, opts.insecure_http)
		if plerr != .None {
			return {}, plerr
		}
		if plat_resp.status_code == 404 {
			return {}, .Not_Found
		}
		if plat_resp.status_code < 200 || plat_resp.status_code >= 300 {
			return {}, .Unexpected_Status
		}

		plat_actual_dig := compute_sha256_digest(plat_resp.body[:], a)
		if plat_actual_dig != selected.digest {
			return {}, .Digest_Mismatch
		}

		plat_ct, _ := http_header_get(plat_resp.headers[:], "Content-Type")
		plat_doc, pderr := parse_manifest_or_index(plat_resp.body[:], plat_ct, a)
		if pderr != .None || plat_doc.kind != .Image {
			return {}, .Invalid_Manifest
		}

		manifest_bytes = plat_resp.body[:]
		manifest_digest = plat_actual_dig
		platform_manifest = plat_doc.image
	} else {
		platform_manifest = parsed_doc.image
	}

	expected_total: u64 = 0
	if platform_manifest.config.size > 0 {
		expected_total += u64(platform_manifest.config.size)
	}
	for l in platform_manifest.layers {
		if l.size > 0 {
			expected_total += u64(l.size)
		}
	}
	emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
		phase       = .Manifest_Resolved,
		digest      = manifest_digest,
		total       = len(platform_manifest.layers),
		bytes_total = expected_total,
	})

	// Announce every layer descriptor upfront (with O(1) cache status) so structured
	// progress consumers can render the complete layer table and compute monotonic
	// aggregate byte-weighted progress before any layer download starts.
	if opts.progress_cb != nil {
		n_manifest_layers := len(platform_manifest.layers)
		for l, i in platform_manifest.layers {
			_, _, l_cached, _ := check_cached_blob(store, l.digest, l.size, a)
			emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
				phase       = .Manifest_Layer,
				blob_kind   = .Layer,
				digest      = l.digest,
				index       = i,
				total       = n_manifest_layers,
				bytes_total = u64(l.size) if l.size > 0 else 0,
				cached      = l_cached,
			})
		}
	}

	// 3. Download (or hit cache) & verify config blob.
	bytes_downloaded: u64 = 0
	blobs_downloaded := 0
	blobs_cached := 0
	total_size: u64 = 0

	cfg_path, cfg_dl, cfg_sz, cfg_err := ensure_blob_present(
		store,
		main_client,
		scheme,
		ref,
		platform_manifest.config,
		&auth,
		basic_auth,
		timeout_sec,
		a,
		.Config,
		0,
		1,
		opts.progress_cb,
		opts.progress_userdata,
	)
	if cfg_err != .None {
		return {}, cfg_err
	}
	total_size += cfg_sz
	if cfg_dl {
		bytes_downloaded += cfg_sz
		blobs_downloaded += 1
	} else {
		blobs_cached += 1
	}

	cfg_bytes, cfg_rerr := os.read_entire_file(cfg_path, a)
	if cfg_rerr != nil {
		return {}, .Store_IO_Failed
	}
	img_cfg, cfg_perr := parse_image_config(cfg_bytes, allocator)
	if cfg_perr != .None {
		return {}, cfg_perr
	}
	defer if err != .None {
		image_config_destroy(&img_cfg, allocator)
	}

	// Validate architecture/os from the image config blob (critical for single-arch manifests
	// and defensive against mislabeled OCI indices).
	cfg_os, cfg_arch, cfg_plat_ok := resolve_config_platform(img_cfg.os, img_cfg.architecture)
	if !cfg_plat_ok {
		return {}, .No_Matching_Platform
	}
	if from_index {
		if len(img_cfg.architecture) > 0 && (cfg_os != resolved_os || cfg_arch != resolved_arch) {
			if allow_amd64_fallback && cfg_os == "linux" && cfg_arch == "amd64" {
				resolved_os = "linux"
				resolved_arch = "amd64"
				fell_back_to_amd64 = true
			} else {
				return {}, .No_Matching_Platform
			}
		}
	} else {
		if cfg_os == target_os && cfg_arch == target_arch {
			resolved_os = cfg_os
			resolved_arch = cfg_arch
		} else if allow_amd64_fallback && cfg_os == "linux" && cfg_arch == "amd64" {
			resolved_os = "linux"
			resolved_arch = "amd64"
			fell_back_to_amd64 = true
		} else {
			return {}, .No_Matching_Platform
		}
	}

	// 4. Download (or hit cache) & verify each ordered layer blob.
	n_layers := len(platform_manifest.layers)
	layer_paths := make([]string, n_layers, allocator)
	layer_digests := make([]string, n_layers, allocator)
	defer if err != .None {
		for p in layer_paths do delete(p, allocator)
		delete(layer_paths, allocator)
		for d in layer_digests do delete(d, allocator)
		delete(layer_digests, allocator)
	}

	slots := make([]Layer_Slot_Plan, n_layers, a)
	uncached_jobs := make([dynamic]Layer_Download_Job, 0, n_layers, a)
	seen_digest := make(map[string]int, n_layers, a)

	// Pre-scan layers: validate digests, check O(1) cache hits, and deduplicate
	// unique uncached digests before dispatch.
	for l, i in platform_manifest.layers {
		if first_idx, seen := seen_digest[l.digest]; seen {
			first_slot := slots[first_idx]
			if first_slot.kind == .Cached {
				slots[i] = Layer_Slot_Plan{
					kind          = .Cached,
					final_path    = first_slot.final_path,
					bytes_on_disk = first_slot.bytes_on_disk,
				}
				emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
					phase       = .Blob_Cached,
					blob_kind   = .Layer,
					digest      = l.digest,
					index       = i,
					total       = n_layers,
					bytes_done  = first_slot.bytes_on_disk,
					bytes_total = first_slot.bytes_on_disk,
					done        = true,
				})
			} else {
				slots[i] = Layer_Slot_Plan{
					kind       = .Duplicate_Of_Job,
					job_idx    = first_slot.job_idx,
					final_path = first_slot.final_path,
				}
			}
			continue
		}

		final_path, pok, is_cached, cached_sz := check_cached_blob(store, l.digest, l.size, a)
		if !pok {
			return {}, .Invalid_Manifest
		}
		seen_digest[l.digest] = i

		if is_cached {
			slots[i] = Layer_Slot_Plan{
				kind          = .Cached,
				final_path    = final_path,
				bytes_on_disk = cached_sz,
			}
			emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
				phase       = .Blob_Cached,
				blob_kind   = .Layer,
				digest      = l.digest,
				index       = i,
				total       = n_layers,
				bytes_done  = cached_sz,
				bytes_total = cached_sz,
				done        = true,
			})
		} else {
			job_idx := len(uncached_jobs)
			append(&uncached_jobs, Layer_Download_Job{
				desc          = l,
				final_path    = final_path,
				primary_index = i,
			})
			slots[i] = Layer_Slot_Plan{
				kind       = .Job,
				job_idx    = job_idx,
				final_path = final_path,
			}
		}
	}

	eff_conc := opts.max_concurrency if opts.max_concurrency > 0 else DEFAULT_PULL_CONCURRENCY
	if len(uncached_jobs) == 1 || (len(uncached_jobs) > 1 && eff_conc == 1) {
		for &job in uncached_jobs {
			_, ldl, lsz, lerr := ensure_blob_present(
				store,
				main_client,
				scheme,
				ref,
				job.desc,
				&auth,
				basic_auth,
				timeout_sec,
				a,
				.Layer,
				job.primary_index,
				n_layers,
				opts.progress_cb,
				opts.progress_userdata,
			)
			if lerr != .None {
				return {}, lerr
			}
			job.downloaded = ldl
			job.bytes_on_disk = lsz
			job.succeeded = true
		}
	} else if len(uncached_jobs) > 1 {
		gp := Guarded_Progress{
			cb       = opts.progress_cb,
			userdata = opts.progress_userdata,
		}
		pool_progress_cb: Progress_Proc = guarded_progress_cb if opts.progress_cb != nil else nil
		pool_progress_ud: rawptr = &gp if opts.progress_cb != nil else nil

		pool := Layer_Worker_Pool{
			store             = store,
			base_client       = client,
			use_curl_sessions = use_curl_sessions,
			scheme            = scheme,
			ref               = ref,
			auth              = &auth,
			basic_auth        = basic_auth,
			timeout_sec       = timeout_sec,
			total_layers      = n_layers,
			progress_cb       = pool_progress_cb,
			progress_userdata = pool_progress_ud,
			jobs              = uncached_jobs[:],
		}

		worker_count := min(eff_conc, len(uncached_jobs))
		workers := make([dynamic]^thread.Thread, 0, worker_count, a)
		for _ in 0 ..< worker_count {
			th := thread.create(layer_worker_thread_proc)
			if th == nil {
				break
			}
			th.data = &pool
			append(&workers, th)
			thread.start(th)
		}
		if len(workers) == 0 {
			layer_worker_run(&pool)
		} else {
			for th in workers {
				thread.join(th)
				thread.destroy(th)
			}
		}
		if sync.atomic_load(&pool.failed) {
			return {}, pool.first_err if pool.first_err != .None else .HTTP_Failed
		}
	}

	for l, i in platform_manifest.layers {
		slot := slots[i]
		switch slot.kind {
		case .Cached:
			total_size += slot.bytes_on_disk
			blobs_cached += 1
			layer_paths[i] = strings.clone(slot.final_path, allocator)
			layer_digests[i] = strings.clone(l.digest, allocator)
		case .Job:
			job := uncached_jobs[slot.job_idx]
			total_size += job.bytes_on_disk
			if job.downloaded {
				bytes_downloaded += job.bytes_on_disk
				blobs_downloaded += 1
			} else {
				blobs_cached += 1
			}
			layer_paths[i] = strings.clone(job.final_path, allocator)
			layer_digests[i] = strings.clone(l.digest, allocator)
		case .Duplicate_Of_Job:
			job := uncached_jobs[slot.job_idx]
			emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
				phase       = .Blob_Cached,
				blob_kind   = .Layer,
				digest      = l.digest,
				index       = i,
				total       = n_layers,
				bytes_done  = job.bytes_on_disk,
				bytes_total = job.bytes_on_disk,
				done        = true,
			})
			total_size += job.bytes_on_disk
			blobs_cached += 1
			layer_paths[i] = strings.clone(job.final_path, allocator)
			layer_digests[i] = strings.clone(l.digest, allocator)
		}
	}

	// 5. Persist verified platform manifest JSON blob only after all content blobs succeed.
	man_blob_path, man_pok := store_blob_path(store, manifest_digest, a)
	if !man_pok {
		return {}, .Invalid_Manifest
	}
	if !os.is_file(man_blob_path) {
		tmp_man := next_tmp_path(store, "manifest", a)
		if werr := os.write_entire_file(tmp_man, manifest_bytes); werr != nil {
			_ = os.remove(tmp_man)
			return {}, .Store_IO_Failed
		}
		if rerr := os.rename(tmp_man, man_blob_path); rerr != nil {
			_ = os.remove(tmp_man)
			if !os.is_file(man_blob_path) {
				return {}, .Store_IO_Failed
			}
		}
	}

	// 6. Record in flat #soa Image_Index and persist atomically to index.dat.
	pulled_at := time.to_unix_seconds(time.now())
	replaced_old := false
	{
		lock_fd, lok := store_index_lock(store, true)
		if !lok {
			return {}, .Store_IO_Failed
		}
		defer store_index_unlock(store, lock_fd)
		if rlerr := index_reload_locked(store); rlerr != .None {
			return {}, rlerr
		}
		rep := index_upsert(store, ref, manifest_digest, platform_manifest.config.digest, layer_digests, total_size, pulled_at, a)
		if serr := index_save(store); serr != .None {
			return {}, serr
		}
		// Release our own pull lease before running tag-overwrite GC so we don't block ourselves,
		// while any other concurrent pull's lease continues to protect its in-flight blobs.
		store_release_gc_lease(&gc_lease)
		if rep.replaced {
			replaced_old = true
			reps := [1]Replaced_Entry_Info{rep}
			gc_replaced_entries_locked(store, reps[:], opts.protected_rootfs_paths, alive_fn, a)
		}
	}
	if !replaced_old {
		_, _ = sweep_dead_tmp_files(store, alive_fn)
	}

	return Pulled_Image{
		ref                = ref,
		manifest_digest    = strings.clone(manifest_digest, allocator),
		config_digest      = strings.clone(platform_manifest.config.digest, allocator),
		config             = img_cfg,
		resolved_os        = strings.clone(resolved_os, allocator),
		resolved_arch      = strings.clone(resolved_arch, allocator),
		fell_back_to_amd64 = fell_back_to_amd64,
		layer_paths        = layer_paths,
		layer_digests      = layer_digests,
		total_size         = total_size,
		pulled_at          = pulled_at,
		from_cache         = blobs_downloaded == 0,
		bytes_downloaded   = bytes_downloaded,
		blobs_downloaded   = blobs_downloaded,
		blobs_cached       = blobs_cached,
	}, .None
}

lookup_image :: proc(
	store: ^Store,
	ref_str: string,
	allocator := context.allocator,
	target_os := "",
	target_arch := "",
	platform_explicit := false,
) -> (
	img: Pulled_Image,
	err: OCI_Error,
) {
	if store == nil {
		return {}, .Store_IO_Failed
	}
	ref, ref_err := parse_image_ref(ref_str, allocator)
	if ref_err != .None {
		return {}, .Invalid_Reference
	}
	defer if err != .None {
		destroy_image_ref(&ref, allocator)
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	man_dig: string
	cfg_dig: string
	total_sz: u64
	pulled_at: i64
	snap_layers: []string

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
		total_sz = entry.total_size
		pulled_at = entry.pulled_at
		n_l := int(entry.layer_count)
		lstart := int(entry.layer_start)
		snap_layers = make([]string, n_l, a)
		for i := 0; i < n_l; i += 1 {
			snap_layers[i] = strings.clone(store.index.layer_digests[lstart + i], a)
		}
	}

	cfg_path, cfg_pok := store_blob_path(store, cfg_dig, a)
	if !cfg_pok || !os.is_file(cfg_path) {
		return {}, .Missing_Blob
	}
	cfg_bytes, rerr := os.read_entire_file(cfg_path, a)
	if rerr != nil {
		return {}, .Store_IO_Failed
	}
	img_cfg, perr := parse_image_config(cfg_bytes, allocator)
	if perr != .None {
		return {}, perr
	}
	defer if err != .None {
		image_config_destroy(&img_cfg, allocator)
	}

	cfg_os, cfg_arch, cfg_plat_ok := resolve_config_platform(img_cfg.os, img_cfg.architecture)
	if !cfg_plat_ok {
		cfg_os = img_cfg.os if len(img_cfg.os) > 0 else "linux"
		cfg_arch = img_cfg.architecture if len(img_cfg.architecture) > 0 else "arm64"
	}
	if !platform_matches_lookup(cfg_os, cfg_arch, target_os, target_arch, platform_explicit) {
		return {}, .No_Matching_Platform
	}

	n_layers := len(snap_layers)
	layer_paths := make([]string, n_layers, allocator)
	layer_digests := make([]string, n_layers, allocator)
	defer if err != .None {
		for p in layer_paths do delete(p, allocator)
		delete(layer_paths, allocator)
		for d in layer_digests do delete(d, allocator)
		delete(layer_digests, allocator)
	}

	for i := 0; i < n_layers; i += 1 {
		dig := snap_layers[i]
		lpath, pok := store_blob_path(store, dig, allocator)
		if !pok || !os.is_file(lpath) {
			delete(lpath, allocator)
			return {}, .Missing_Blob
		}
		layer_paths[i] = lpath
		layer_digests[i] = strings.clone(dig, allocator)
	}

	return Pulled_Image{
		ref              = ref,
		manifest_digest  = strings.clone(man_dig, allocator),
		config_digest    = strings.clone(cfg_dig, allocator),
		config           = img_cfg,
		resolved_os      = strings.clone(cfg_os, allocator),
		resolved_arch    = strings.clone(cfg_arch, allocator),
		layer_paths      = layer_paths,
		layer_digests    = layer_digests,
		total_size       = total_sz,
		pulled_at        = pulled_at,
		from_cache       = true,
		bytes_downloaded = 0,
		blobs_downloaded = 0,
		blobs_cached     = 1 + n_layers,
	}, .None
}

list_images :: proc(store: ^Store, allocator := context.allocator) -> []Image_Summary {
	if store == nil {
		return nil
	}
	lock_fd, lok := store_index_lock(store, false)
	if !lok {
		return nil
	}
	defer store_index_unlock(store, lock_fd)
	_ = index_reload_locked(store)

	n := len(store.index.entries)
	if n == 0 {
		return nil
	}
	out := make([]Image_Summary, n, allocator)
	for i := 0; i < n; i += 1 {
		e := store.index.entries[i]
		tmp_ref := Image_Ref{
			registry   = e.registry,
			repository = e.repository,
			tag        = e.tag,
		}
		img_labels: []Config_KV
		img_os := ""
		img_arch := ""
		if len(e.config_digest) > 0 {
			if cpath, cok := store_blob_path(store, e.config_digest, allocator); cok {
				if cdata, cerr := os.read_entire_file(cpath, allocator); cerr == nil {
					if cfg, perr := parse_image_config(cdata, allocator); perr == .None {
						img_labels = cfg.labels
						cfg.labels = nil
						cfg_os, cfg_arch, cfg_plat_ok := resolve_config_platform(cfg.os, cfg.architecture)
						if cfg_plat_ok {
							img_os = strings.clone(cfg_os, allocator)
							img_arch = strings.clone(cfg_arch, allocator)
						} else {
							img_os = strings.clone(cfg.os if len(cfg.os) > 0 else "linux", allocator)
							img_arch = strings.clone(cfg.architecture if len(cfg.architecture) > 0 else "arm64", allocator)
						}
						image_config_destroy(&cfg, allocator)
					}
					delete(cdata, allocator)
				}
				delete(cpath, allocator)
			}
		}
		if len(img_os) == 0 do img_os = strings.clone("linux", allocator)
		if len(img_arch) == 0 do img_arch = strings.clone("arm64", allocator)

		out[i] = Image_Summary{
			canonical_ref   = strings.clone(e.canonical_ref, allocator),
			display_name    = image_ref_display_name(tmp_ref, allocator),
			registry        = strings.clone(e.registry, allocator),
			repository      = strings.clone(e.repository, allocator),
			tag             = strings.clone(e.tag, allocator),
			manifest_digest = strings.clone(e.manifest_digest, allocator),
			config_digest   = strings.clone(e.config_digest, allocator),
			os              = img_os,
			architecture    = img_arch,
			total_size      = e.total_size,
			pulled_at       = e.pulled_at,
			layer_count     = e.layer_count,
			labels          = img_labels,
		}
	}
	return out
}

remove_image :: proc(
	store: ^Store,
	ref_str: string,
	protected_rootfs_paths: []string = nil,
	alive_fn: PID_Alive_Fn = oci_is_pid_alive,
) -> (res: Remove_Result, err: OCI_Error) {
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

	lock_fd, lok := store_index_lock(store, true)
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

	// Record the blobs owned by the removed image so they can be reclaimed immediately
	// (unless still referenced by another tag, build-cache, or an active concurrent GC lease).
	removed_blobs := make(map[string]struct{}, int(store.index.entries[idx].layer_count) + 2, a)
	if _, mhex, ok := split_digest(store.index.entries[idx].manifest_digest); ok {
		removed_blobs[strings.clone(mhex, a)] = {}
	}
	if _, chex, ok := split_digest(store.index.entries[idx].config_digest); ok {
		removed_blobs[strings.clone(chex, a)] = {}
	}
	rm_lstart := int(store.index.entries[idx].layer_start)
	rm_lcnt := int(store.index.entries[idx].layer_count)
	for j := 0; j < rm_lcnt; j += 1 {
		if _, lhex, ok := split_digest(store.index.layer_digests[rm_lstart + j]); ok {
			removed_blobs[strings.clone(lhex, a)] = {}
		}
	}

	// Free strings owned by removed entry and remove from #soa table.
	sa := store.allocator
	delete(store.index.entries[idx].canonical_ref, sa)
	delete(store.index.entries[idx].registry, sa)
	delete(store.index.entries[idx].repository, sa)
	delete(store.index.entries[idx].tag, sa)
	delete(store.index.entries[idx].manifest_digest, sa)
	delete(store.index.entries[idx].config_digest, sa)
	ordered_remove_soa(&store.index.entries, idx)
	index_compact_layers(&store.index, sa)

	if serr := index_save(store); serr != .None {
		return {}, serr
	}

	// Sweep all unreferenced blobs, all unreferenced rootfs/*.img (respecting
	// protected_rootfs_paths), and all dead-PID tmp/*.part + rootfs/.tmp-*.img files.
	sw := sweep_unreferenced_artifacts_locked(store, protected_rootfs_paths, alive_fn, a, removed_blobs)

	return Remove_Result{
		removed_ref          = true,
		blobs_removed        = sw.blobs_removed,
		bytes_freed          = sw.bytes_freed,
		rootfs_removed       = sw.rootfs_removed > 0,
		rootfs_removed_count = sw.rootfs_removed,
		tmp_removed          = sw.tmp_removed,
	}, .None
}

// Sweeps orphaned blobs (blobs/sha256/*), unreferenced cached rootfs images (rootfs/*.img),
// and dead-PID / stale temporary download parts (tmp/*.part, rootfs/.tmp-*.img) not referenced
// by index.dat, protected_rootfs_paths, or a live owning PID.
sweep_unreferenced_artifacts :: proc(
	store: ^Store,
	protected_rootfs_paths: []string = nil,
	alive_fn: PID_Alive_Fn = oci_is_pid_alive,
) -> Sweep_Result {
	if store == nil {
		return {}
	}
	lock_fd, lok := store_index_lock(store, true)
	if !lok {
		return {}
	}
	defer store_index_unlock(store, lock_fd)
	_ = index_reload_locked(store)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	return sweep_unreferenced_artifacts_locked(store, protected_rootfs_paths, alive_fn, a)
}

@(private)
sweep_unreferenced_artifacts_locked :: proc(
	store: ^Store,
	protected_rootfs_paths: []string,
	alive_fn: PID_Alive_Fn,
	a: mem.Allocator,
	removed_blobs: map[string]struct{} = nil,
) -> Sweep_Result {
	live_blobs := make(map[string]struct{}, 32, a)
	live_rootfs := make(map[string]struct{}, 16, a)
	for i := 0; i < len(store.index.entries); i += 1 {
		e := store.index.entries[i]
		if _, mhex, ok := split_digest(e.manifest_digest); ok {
			live_blobs[mhex] = {}
			live_rootfs[fmt.aprintf("%s.img", mhex, allocator = a)] = {}
		}
		if _, chex, ok := split_digest(e.config_digest); ok {
			live_blobs[chex] = {}
		}
	}
	for d in store.index.layer_digests {
		if _, lhex, ok := split_digest(d); ok {
			live_blobs[lhex] = {}
		}
	}
	collect_build_cache_live_blobs_locked(store, &live_blobs, a)
	active_lease := has_active_gc_lease_and_sweep_dead_locked(store, alive_fn, a)

	for p in protected_rootfs_paths {
		if len(p) == 0 do continue
		live_rootfs[p] = {}
		if slash := strings.last_index_byte(p, '/'); slash >= 0 && slash + 1 < len(p) {
			live_rootfs[p[slash + 1:]] = {}
		}
	}

	res: Sweep_Result

	grace_sec := store.gc_orphan_grace_seconds
	if grace_sec == 0 {
		grace_sec = GC_ORPHAN_BLOB_GRACE_SECONDS
	} else if grace_sec < 0 {
		grace_sec = 0
	}
	now_sec := time.to_unix_seconds(time.now())

	if !active_lease && os.is_dir(store.blobs_dir) {
		if entries, derr := os.read_all_directory_by_path(store.blobs_dir, a); derr == nil {
			for fi in entries {
				if fi.type == .Directory do continue
				if _, is_live := live_blobs[fi.name]; is_live do continue
				is_removed := (removed_blobs != nil) && (fi.name in removed_blobs)
				if !is_removed && grace_sec > 0 {
					mtime_sec := time.to_unix_seconds(fi.modification_time)
					if mtime_sec > now_sec - grace_sec {
						continue
					}
				}
				full := fmt.aprintf("%s/%s", store.blobs_dir, fi.name, allocator = a)
				if os.remove(full) == nil {
					res.blobs_removed += 1
					if fi.size > 0 {
						res.bytes_freed += u64(fi.size)
					}
				}
			}
		}
	}

	if os.is_dir(store.rootfs_dir) {
		if entries, derr := os.read_all_directory_by_path(store.rootfs_dir, a); derr == nil {
			for fi in entries {
				if fi.type == .Directory do continue
				if strings.has_prefix(fi.name, ".tmp-") && strings.has_suffix(fi.name, ".img") {
					pid, pok := parse_rootfs_tmp_pid(fi.name)
					if is_live_tmp_file(pid, pok, alive_fn) do continue
					full := fmt.aprintf("%s/%s", store.rootfs_dir, fi.name, allocator = a)
					if os.remove(full) == nil {
						res.tmp_removed += 1
						if fi.size > 0 {
							res.bytes_freed += u64(fi.size)
						}
					}
				} else if strings.has_suffix(fi.name, ".part") {
					pid, pok := parse_tmp_part_pid(fi.name)
					if is_live_tmp_file(pid, pok, alive_fn) do continue
					full := fmt.aprintf("%s/%s", store.rootfs_dir, fi.name, allocator = a)
					if os.remove(full) == nil {
						res.tmp_removed += 1
						if fi.size > 0 {
							res.bytes_freed += u64(fi.size)
						}
					}
				} else if strings.has_suffix(fi.name, ".img") {
					full := fmt.aprintf("%s/%s", store.rootfs_dir, fi.name, allocator = a)
					if _, is_live_name := live_rootfs[fi.name]; is_live_name do continue
					if _, is_live_path := live_rootfs[full]; is_live_path do continue
					if os.remove(full) == nil {
						res.rootfs_removed += 1
						if fi.size > 0 {
							res.bytes_freed += u64(fi.size)
						}
					}
				}
			}
		}
	}

	tmp_rm, tmp_bytes := sweep_dead_tmp_dir(store.tmp_dir, alive_fn, a)
	res.tmp_removed += tmp_rm
	res.bytes_freed += tmp_bytes

	return res
}

pulled_image_destroy :: proc(img: ^Pulled_Image, allocator := context.allocator) {
	destroy_image_ref(&img.ref, allocator)
	delete(img.manifest_digest, allocator)
	delete(img.config_digest, allocator)
	image_config_destroy(&img.config, allocator)
	delete(img.resolved_os, allocator)
	delete(img.resolved_arch, allocator)
	for p in img.layer_paths do delete(p, allocator)
	delete(img.layer_paths, allocator)
	for d in img.layer_digests do delete(d, allocator)
	delete(img.layer_digests, allocator)
	img^ = {}
}

image_summaries_destroy :: proc(summaries: []Image_Summary, allocator := context.allocator) {
	for s in summaries {
		delete(s.canonical_ref, allocator)
		delete(s.display_name, allocator)
		delete(s.registry, allocator)
		delete(s.repository, allocator)
		delete(s.tag, allocator)
		delete(s.manifest_digest, allocator)
		delete(s.config_digest, allocator)
		delete(s.os, allocator)
		delete(s.architecture, allocator)
		for kv in s.labels {
			delete(kv.key, allocator)
			delete(kv.value, allocator)
		}
		delete(s.labels, allocator)
	}
	delete(summaries, allocator)
}

oci_error_string :: proc(err: OCI_Error) -> string {
	switch err {
	case .None:                     return "no error"
	case .Invalid_Reference:        return "invalid image reference"
	case .HTTP_Failed:              return "HTTP transport failed"
	case .Auth_Challenge_Malformed: return "malformed WWW-Authenticate Bearer challenge"
	case .Auth_Failed:              return "registry token authentication failed"
	case .Unauthorized:             return "unauthorized by registry"
	case .Not_Found:                return "image or blob not found in registry"
	case .Unexpected_Status:        return "unexpected HTTP status from registry"
	case .Invalid_JSON:             return "failed to parse registry JSON payload"
	case .Invalid_Manifest:         return "invalid OCI/Docker image manifest"
	case .No_Matching_Platform:     return "image does not provide a manifest for the requested platform"
	case .Digest_Mismatch:          return "downloaded blob SHA-256 digest mismatch"
	case .Store_IO_Failed:          return "OCI store filesystem I/O failed"
	case .Corrupt_Index:            return "OCI store index.dat is corrupt or unsupported"
	case .Image_Not_Cached:         return "image not found in local OCI store"
	case .Missing_Blob:             return "cached image is missing a required blob on disk"
	case .Rootfs_Build_Failed:      return "failed to materialize ext2 rootfs image from OCI layers"
	}
	return "unknown OCI error"
}
