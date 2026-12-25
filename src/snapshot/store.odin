package snapshot

import "base:intrinsics"
import "core:c"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:strings"
import "core:sys/posix"

MAX_META_SNAP_BYTES :: 4 * 1024 * 1024 // 4 MiB ceiling for meta.snap
MAX_INFO_JSON_BYTES :: 1 * 1024 * 1024 // 1 MiB ceiling for info.json

when ODIN_OS == .Darwin {
	foreign import libsystem_snap_store "system:System.framework"

	@(default_calling_convention = "c")
	foreign libsystem_snap_store {
		clonefile :: proc(src: cstring, dst: cstring, flags: u32) -> c.int ---
	}
}

Mapped_Memory :: struct {
	ptr:  rawptr,
	size: u64,
	fd:   posix.FD,
}

@(private)
g_tmp_seq: u64

Snapshot_Info :: struct {
	name:          string,
	source:        string,
	source_kind:   string, // "image" or "container"
	image:         string,
	created_unix:  i64,
	mem_mib:       u64,
	vcpus:         u32,
	nonzero_pages: u64,
	ram_size:      u64,
	has_rootfs:    bool,
	has_net:       bool,
	read_only:     bool,
	use_overlay:   bool,
	image_idle:    bool,
	default_cmd:   []string,
	default_env:   []string,
	workdir:       string,
	hostname:      string,
	user:          string,
}

Snapshot_List_Entry :: struct {
	info:       Snapshot_Info,
	disk_bytes: u64,
}

destroy_snapshot_info :: proc(info: ^Snapshot_Info, allocator := context.allocator) {
	delete(info.name, allocator)
	delete(info.source, allocator)
	delete(info.source_kind, allocator)
	delete(info.image, allocator)
	for s in info.default_cmd do delete(s, allocator)
	delete(info.default_cmd, allocator)
	for s in info.default_env do delete(s, allocator)
	delete(info.default_env, allocator)
	delete(info.workdir, allocator)
	delete(info.hostname, allocator)
	delete(info.user, allocator)
	info^ = {}
}

destroy_snapshot_list :: proc(entries: []Snapshot_List_Entry, allocator := context.allocator) {
	for &e in entries do destroy_snapshot_info(&e.info, allocator)
	delete(entries, allocator)
}

mapped_memory_slice :: proc(m: ^Mapped_Memory) -> []u8 {
	if m.ptr == nil || m.size == 0 {
		return nil
	}
	return ([^]u8)(m.ptr)[:m.size]
}

@(private)
path_to_cstr_buf :: proc(buf: []u8, path: string) -> (cstring, bool) {
	if len(path) == 0 || len(path) >= len(buf) {
		return nil, false
	}
	copy(buf[:len(path)], path)
	buf[len(path)] = 0
	return cstring(raw_data(buf)), true
}

@(private)
pwrite_all :: proc(fd: posix.FD, data: []u8, offset: posix.off_t) -> bool {
	written := 0
	for written < len(data) {
		rem := len(data) - written
		n := posix.pwrite(fd, raw_data(data[written:]), c.size_t(rem), offset + posix.off_t(written))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		written += int(n)
	}
	return true
}

// Validates a snapshot name or cache key: [a-zA-Z0-9][a-zA-Z0-9_.-]* (1..128 chars, no path traversal).
is_valid_snapshot_key :: proc(key: string) -> bool {
	if len(key) == 0 || len(key) > 128 {
		return false
	}
	first := key[0]
	first_ok := (first >= '0' && first <= '9') ||
	            (first >= 'a' && first <= 'z') ||
	            (first >= 'A' && first <= 'Z')
	if !first_ok {
		return false
	}
	for i in 0 ..< len(key) {
		ch := key[i]
		ok := (ch >= '0' && ch <= '9') ||
		      (ch >= 'a' && ch <= 'z') ||
		      (ch >= 'A' && ch <= 'Z') ||
		      ch == '-' || ch == '_' || ch == '.'
		if !ok {
			return false
		}
	}
	return !strings.contains(key, "..")
}

@(private)
read_file_bounded :: proc(path: string, max_bytes: int, allocator := context.allocator) -> ([]u8, bool) {
	if len(path) == 0 || max_bytes <= 0 {
		return nil, false
	}
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)

	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return nil, false
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
		return nil, false
	}
	if st.st_size < 0 || st.st_size > posix.off_t(max_bytes) {
		return nil, false
	}

	buf := make([]u8, int(st.st_size) + 1, allocator)
	total := 0
	for total < len(buf) {
		rem := len(buf) - total
		n := posix.read(fd, raw_data(buf[total:]), c.size_t(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			delete(buf, allocator)
			return nil, false
		}
		if n == 0 {
			break
		}
		total += int(n)
	}
	if total > max_bytes {
		delete(buf, allocator)
		return nil, false
	}
	exact := make([]u8, total, allocator)
	copy(exact, buf[:total])
	delete(buf, allocator)
	return exact, true
}

@(private)
ensure_dir_all :: proc(dir: string) -> bool {
	if len(dir) == 0 {
		return false
	}
	if os.is_dir(dir) {
		return true
	}
	trimmed := strings.trim_right(dir, "/")
	if len(trimmed) == 0 {
		return os.is_dir("/")
	}
	for i := 1; i < len(trimmed); i += 1 {
		if trimmed[i] == '/' {
			sub := trimmed[:i]
			if !os.is_dir(sub) {
				cbuf: [1024]u8
				if csub, ok := path_to_cstr_buf(cbuf[:], sub); ok {
					_ = posix.mkdir(csub, {.IRUSR, .IWUSR, .IXUSR})
				} else {
					_ = os.make_directory(sub)
				}
			}
		}
	}
	cbuf: [1024]u8
	if !os.is_dir(trimmed) {
		if cdir, ok := path_to_cstr_buf(cbuf[:], trimmed); ok {
			_ = posix.mkdir(cdir, {.IRUSR, .IWUSR, .IXUSR})
		} else {
			_ = os.make_directory(trimmed)
		}
	}
	if cdir, ok := path_to_cstr_buf(cbuf[:], trimmed); ok {
		_ = posix.chmod(cdir, {.IRUSR, .IWUSR, .IXUSR})
	}
	return os.is_dir(trimmed)
}

@(private)
copy_or_clone_file :: proc(src_path, dst_path: string, allocator := context.allocator) -> bool {
	src_c := strings.clone_to_cstring(src_path, allocator)
	defer delete(src_c, allocator)
	dst_c := strings.clone_to_cstring(dst_path, allocator)
	defer delete(dst_c, allocator)

	when ODIN_OS == .Darwin {
		if clonefile(src_c, dst_c, 0) == 0 {
			_ = posix.chmod(dst_c, {.IRUSR, .IWUSR})
			return true
		}
	}

	sfd := posix.open(src_c, {.CLOEXEC})
	if sfd < 0 {
		return false
	}
	defer posix.close(sfd)

	dfd := posix.open(dst_c, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	if dfd < 0 {
		return false
	}
	defer posix.close(dfd)

	buf := make([]u8, 256 * 1024, allocator)
	defer delete(buf, allocator)
	off: posix.off_t = 0
	for {
		n := posix.read(sfd, raw_data(buf), c.size_t(len(buf)))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			break
		}
		if !pwrite_all(dfd, buf[:n], off) {
			return false
		}
		off += posix.off_t(n)
	}
	return true
}

@(private)
file_allocated_bytes :: proc(path: string, allocator := context.allocator) -> u64 {
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	st: posix.stat_t
	if posix.stat(cpath, &st) != .OK {
		return 0
	}
	if st.st_blocks > 0 {
		return u64(st.st_blocks) * 512
	}
	if st.st_size > 0 {
		return u64(st.st_size)
	}
	return 0
}

snapshot_disk_usage_bytes :: proc(snapshots_dir, key: string, allocator := context.allocator) -> u64 {
	if len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) {
		return 0
	}
	files := [4]string{"mem.raw", "meta.snap", "rootfs.img", "info.json"}
	total: u64 = 0
	for f in files {
		p := fmt.aprintf("%s/%s/%s", snapshots_dir, key, f, allocator = allocator)
		total += file_allocated_bytes(p, allocator)
		delete(p, allocator)
	}
	return total
}

snapshot_rootfs_path :: proc(snapshots_dir, key: string, allocator := context.allocator) -> string {
	if len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) {
		return ""
	}
	return fmt.aprintf("%s/%s/rootfs.img", snapshots_dir, key, allocator = allocator)
}

encode_snapshot_info :: proc(info: ^Snapshot_Info, allocator := context.allocator) -> ([]u8, bool) {
	if info == nil {
		return nil, false
	}
	data, err := json.marshal(info^, {pretty = true}, allocator)
	if err != nil {
		return nil, false
	}
	return data, true
}

decode_snapshot_info :: proc(raw: []u8, out: ^Snapshot_Info, allocator := context.allocator) -> bool {
	if out == nil || len(raw) == 0 {
		return false
	}
	destroy_snapshot_info(out, allocator)
	err := json.unmarshal(raw, out, allocator = allocator)
	if err != nil {
		destroy_snapshot_info(out, allocator)
		return false
	}
	return true
}

load_snapshot_info :: proc(
	snapshots_dir: string,
	key: string,
	out: ^Snapshot_Info,
	allocator := context.allocator,
) -> bool {
	if out == nil || len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) {
		return false
	}
	info_path := fmt.aprintf("%s/%s/info.json", snapshots_dir, key, allocator = allocator)
	defer delete(info_path, allocator)

	raw, rok := read_file_bounded(info_path, MAX_INFO_JSON_BYTES, allocator)
	if !rok {
		return false
	}
	defer delete(raw, allocator)
	return decode_snapshot_info(raw, out, allocator)
}

list_snapshots :: proc(snapshots_dir: string, allocator := context.allocator) -> []Snapshot_List_Entry {
	if len(snapshots_dir) == 0 || !os.is_dir(snapshots_dir) {
		return nil
	}
	entries_raw, err := os.read_all_directory_by_path(snapshots_dir, allocator)
	if err != nil {
		return nil
	}
	defer os.file_info_slice_delete(entries_raw, allocator)

	res := make([dynamic]Snapshot_List_Entry, 0, len(entries_raw), allocator)
	for fi in entries_raw {
		if fi.type != .Directory {
			continue
		}
		name := fi.name
		if !is_valid_snapshot_key(name) {
			continue
		}
		if !snapshot_exists(snapshots_dir, name) {
			continue
		}
		info: Snapshot_Info
		if !load_snapshot_info(snapshots_dir, name, &info, allocator) {
			meta := new(Snapshot_Meta, allocator)
			if load_snapshot_meta(snapshots_dir, name, meta, allocator) == .None {
				info.name = strings.clone(name, allocator)
				info.source = strings.clone("<unknown>", allocator)
				info.source_kind = strings.clone("image", allocator)
				info.mem_mib = meta.header.ram_size / (1024 * 1024)
				info.vcpus = meta.header.vcpu_count
				info.nonzero_pages = meta.header.nonzero_pages
				info.ram_size = meta.header.ram_size
				info.has_rootfs = (meta.device_meta.flags & SNAP_FLAG_HAS_BLK) != 0
				info.has_net = (meta.device_meta.flags & SNAP_FLAG_HAS_NET) != 0
				info.image_idle = (meta.device_meta.flags & SNAP_FLAG_IMAGE_IDLE) != 0
				snapshot_meta_destroy(meta, allocator)
			}
			free(meta, allocator)
		}
		if len(info.name) == 0 {
			info.name = strings.clone(name, allocator)
		}
		disk_bytes := snapshot_disk_usage_bytes(snapshots_dir, name, allocator)
		append(&res, Snapshot_List_Entry{
			info       = info,
			disk_bytes = disk_bytes,
		})
	}

	slice.sort_by(res[:], proc(a, b: Snapshot_List_Entry) -> bool {
		if a.info.created_unix != b.info.created_unix {
			return a.info.created_unix > b.info.created_unix
		}
		return a.info.name < b.info.name
	})
	return res[:]
}

// Atomically saves meta.snap, sparse mem.raw, optional rootfs.img (APFS CoW clonefile),
// and optional info.json into <snapshots_dir>/<key>/.
save_snapshot_bundle :: proc(
	snapshots_dir: string,
	key: string,
	meta: ^Snapshot_Meta,
	ram: []u8,
	rootfs_src_path: string = "",
	info: ^Snapshot_Info = nil,
	allocator := context.allocator,
) -> Snapshot_Error {
	if meta == nil || len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) || len(ram) == 0 {
		return .Invalid_Argument
	}
	if u64(len(ram)) % PAGE_SIZE != 0 {
		return .Invalid_Argument
	}

	if !ensure_dir_all(snapshots_dir) {
		return .IO_Error
	}

	seq := sync.atomic_add(&g_tmp_seq, 1)
	stage_dir := fmt.aprintf("%s/.tmp-%s-%d-%d", snapshots_dir, key, posix.getpid(), seq, allocator = allocator)
	defer delete(stage_dir, allocator)
	final_dir := fmt.aprintf("%s/%s", snapshots_dir, key, allocator = allocator)
	defer delete(final_dir, allocator)

	stage_mk_c := strings.clone_to_cstring(stage_dir, allocator)
	defer delete(stage_mk_c, allocator)
	if posix.mkdir(stage_mk_c, {.IRUSR, .IWUSR, .IXUSR}) != .OK {
		return .IO_Error
	}
	committed := false
	defer if !committed {
		_ = os.remove_all(stage_dir)
	}

	words := bitmap_word_count(u64(len(ram)))
	stack_bm: [512]u64
	bm: []u64
	dyn_bm: []u64
	if words <= len(stack_bm) {
		bm = stack_bm[:words]
	} else {
		dyn_bm = make([]u64, words, allocator)
		bm = dyn_bm
	}
	defer if dyn_bm != nil { delete(dyn_bm, allocator) }

	nonzero_pages := build_nonzero_page_bitmap(ram, bm)

	mem_path := fmt.aprintf("%s/mem.raw", stage_dir, allocator = allocator)
	defer delete(mem_path, allocator)
	written_pages, serr := save_sparse_memory(mem_path, ram, bm)
	if serr != .None {
		return serr
	}

	meta.header.page_size = PAGE_SIZE
	meta.header.ram_size = u64(len(ram))
	meta.header.nonzero_pages = written_pages if written_pages == nonzero_pages else nonzero_pages
	meta.header.mem_checksum = sha256_bytes(ram)

	encoded, eerr := encode_snapshot_meta(meta, allocator)
	if eerr != .None {
		return eerr
	}
	defer delete(encoded, allocator)

	meta_path := fmt.aprintf("%s/meta.snap", stage_dir, allocator = allocator)
	defer delete(meta_path, allocator)
	meta_cpath := strings.clone_to_cstring(meta_path, allocator)
	defer delete(meta_cpath, allocator)

	mfd := posix.open(meta_cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	if mfd < 0 {
		return .IO_Error
	}
	write_ok := pwrite_all(mfd, encoded, 0)
	posix.close(mfd)
	if !write_ok {
		return .IO_Error
	}

	if len(rootfs_src_path) > 0 {
		rootfs_dst := fmt.aprintf("%s/rootfs.img", stage_dir, allocator = allocator)
		defer delete(rootfs_dst, allocator)
		if !copy_or_clone_file(rootfs_src_path, rootfs_dst, allocator) {
			return .IO_Error
		}
	}

	if info != nil {
		info.nonzero_pages = meta.header.nonzero_pages
		info.ram_size = meta.header.ram_size
		info.vcpus = meta.header.vcpu_count
		info.mem_mib = meta.header.ram_size / (1024 * 1024)
		info.has_rootfs = len(rootfs_src_path) > 0

		info_bytes, iok := encode_snapshot_info(info, allocator)
		if !iok {
			return .IO_Error
		}
		defer delete(info_bytes, allocator)

		info_path := fmt.aprintf("%s/info.json", stage_dir, allocator = allocator)
		defer delete(info_path, allocator)
		info_cpath := strings.clone_to_cstring(info_path, allocator)
		defer delete(info_cpath, allocator)

		ifd := posix.open(info_cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
		if ifd < 0 {
			return .IO_Error
		}
		iwrite_ok := pwrite_all(ifd, info_bytes, 0)
		posix.close(ifd)
		if !iwrite_ok {
			return .IO_Error
		}
	}

	stage_c := strings.clone_to_cstring(stage_dir, allocator)
	defer delete(stage_c, allocator)
	final_c := strings.clone_to_cstring(final_dir, allocator)
	defer delete(final_c, allocator)

	backup_dir := fmt.aprintf("%s/.old-%s-%d-%d", snapshots_dir, key, posix.getpid(), seq, allocator = allocator)
	defer delete(backup_dir, allocator)
	backup_c := strings.clone_to_cstring(backup_dir, allocator)
	defer delete(backup_c, allocator)

	had_old := false
	if os.is_dir(final_dir) {
		if posix.rename(final_c, backup_c) == 0 {
			had_old = true
		} else {
			_ = os.remove_all(final_dir)
		}
	}

	if posix.rename(stage_c, final_c) != 0 {
		if had_old {
			_ = posix.rename(backup_c, final_c)
		}
		return .IO_Error
	}
	committed = true
	if had_old {
		_ = os.remove_all(backup_dir)
	}
	return .None
}

// Writes a sparse mem.raw file containing only non-zero 16 KiB pages indicated by
// nonzero_bitmap, using ftruncate so zero pages occupy 0 APFS blocks on disk.
// Zero heap allocations.
save_sparse_memory :: proc(path: string, ram: []u8, nonzero_bitmap: []u64) -> (nonzero_pages: u64, err: Snapshot_Error) {
	if len(ram) == 0 || len(path) == 0 {
		return 0, .Invalid_Argument
	}
	cpath_buf: [1024]u8
	cpath, ok := path_to_cstr_buf(cpath_buf[:], path)
	if !ok {
		return 0, .Invalid_Argument
	}

	fd := posix.open(cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return 0, .IO_Error
	}
	defer posix.close(fd)

	if posix.ftruncate(fd, posix.off_t(len(ram))) != .OK {
		return 0, .IO_Error
	}

	total_pages := (u64(len(ram)) + PAGE_SIZE - 1) / PAGE_SIZE
	for w_idx in 0 ..< len(nonzero_bitmap) {
		word := nonzero_bitmap[w_idx]
		for word != 0 {
			bit := u64(intrinsics.count_trailing_zeros(word))
			page_idx := u64(w_idx) * 64 + bit
			if page_idx >= total_pages {
				break
			}
			off := int(page_idx * PAGE_SIZE)
			end := min(off + PAGE_SIZE, len(ram))
			if !pwrite_all(fd, ram[off:end], posix.off_t(off)) {
				return nonzero_pages, .IO_Error
			}
			nonzero_pages += 1
			word &= word - 1
		}
	}

	return nonzero_pages, .None
}

// Maps a sparse mem.raw snapshot file with MAP_PRIVATE so untouched pages are
// demand-paged zero-copy from the host page cache and guest writes trigger
// hardware Copy-on-Write without modifying mem.raw on disk. Zero heap allocations.
map_snapshot_memory :: proc(path: string, expected_size: u64 = 0, expected_sha256: ^[32]u8 = nil) -> (mapped: Mapped_Memory, err: Snapshot_Error) {
	cpath_buf: [1024]u8
	cpath, ok := path_to_cstr_buf(cpath_buf[:], path)
	if !ok {
		return {}, .Invalid_Argument
	}

	// O_RDONLY is 0 in posix.O_Flags bit_set
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return {}, .IO_Error
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) || st.st_size <= 0 {
		return {}, .IO_Error
	}
	file_size := u64(st.st_size)
	if expected_size > 0 && file_size != expected_size {
		return {}, .Truncated
	}
	if file_size % PAGE_SIZE != 0 {
		return {}, .Corrupt_Header
	}

	if expected_sha256 != nil {
		ctx: sha2.Context_256
		sha2.init_256(&ctx)
		chunk: [64 * 1024]u8
		total_read: u64 = 0
		for total_read < file_size {
			want := min(u64(len(chunk)), file_size - total_read)
			n := posix.read(fd, &chunk[0], c.size_t(want))
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return {}, .IO_Error
			}
			if n == 0 {
				return {}, .Truncated
			}
			sha2.update(&ctx, chunk[:n])
			total_read += u64(n)
		}
		digest: [32]u8
		sha2.final(&ctx, digest[:])
		if digest != expected_sha256^ {
			return {}, .Checksum_Mismatch
		}
	}

	ptr := posix.mmap(nil, c.size_t(file_size), {.READ, .WRITE}, {.PRIVATE}, fd, 0)
	if ptr == nil || ptr == posix.MAP_FAILED {
		return {}, .Mmap_Failed
	}
	return Mapped_Memory{ptr = ptr, size = file_size, fd = -1}, .None
}

unmap_snapshot_memory :: proc(m: ^Mapped_Memory) {
	if m == nil {
		return
	}
	if m.ptr != nil && m.size > 0 {
		_ = posix.munmap(m.ptr, c.size_t(m.size))
	}
	if m.fd >= 0 {
		posix.close(m.fd)
	}
	m^ = Mapped_Memory{fd = -1}
}

// Atomically saves meta.snap and sparse mem.raw into <snapshots_dir>/<key>/.
// Uses a staging directory and atomic rename so readers never observe partial state.
save_snapshot :: proc(
	snapshots_dir: string,
	key: string,
	meta: ^Snapshot_Meta,
	ram: []u8,
	allocator := context.allocator,
) -> Snapshot_Error {
	return save_snapshot_bundle(snapshots_dir, key, meta, ram, "", nil, allocator)
}

load_snapshot_meta :: proc(
	snapshots_dir: string,
	key: string,
	out: ^Snapshot_Meta,
	allocator := context.allocator,
) -> Snapshot_Error {
	if out == nil || len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) {
		return .Invalid_Argument
	}
	meta_path := fmt.aprintf("%s/%s/meta.snap", snapshots_dir, key, allocator = allocator)
	defer delete(meta_path, allocator)

	raw, rok := read_file_bounded(meta_path, MAX_META_SNAP_BYTES, allocator)
	if !rok {
		return .IO_Error
	}
	defer delete(raw, allocator)

	return decode_snapshot_meta(raw, out, allocator)
}

load_snapshot :: proc(
	snapshots_dir: string,
	key: string,
	out_meta: ^Snapshot_Meta,
	out_mem: ^Mapped_Memory,
	allocator := context.allocator,
) -> Snapshot_Error {
	if out_meta == nil || out_mem == nil || len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) {
		return .Invalid_Argument
	}
	out_mem^ = Mapped_Memory{fd = -1}

	if err := load_snapshot_meta(snapshots_dir, key, out_meta, allocator); err != .None {
		return err
	}

	mem_path := fmt.aprintf("%s/%s/mem.raw", snapshots_dir, key, allocator = allocator)
	defer delete(mem_path, allocator)

	mapped, merr := map_snapshot_memory(mem_path, out_meta.header.ram_size, &out_meta.header.mem_checksum)
	if merr != .None {
		snapshot_meta_destroy(out_meta, allocator)
		out_meta^ = {}
		return merr
	}
	out_mem^ = mapped
	return .None
}

snapshot_exists :: proc(snapshots_dir: string, key: string) -> bool {
	if len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) {
		return false
	}
	buf: [1024]u8
	meta_path := fmt.bprintf(buf[:len(buf) - 1], "%s/%s/meta.snap", snapshots_dir, key)
	buf[len(meta_path)] = 0
	st: posix.stat_t
	if posix.stat(cstring(raw_data(buf[:])), &st) != .OK {
		return false
	}
	mem_path := fmt.bprintf(buf[:len(buf) - 1], "%s/%s/mem.raw", snapshots_dir, key)
	buf[len(mem_path)] = 0
	return posix.stat(cstring(raw_data(buf[:])), &st) == .OK
}

delete_snapshot :: proc(snapshots_dir: string, key: string) -> bool {
	if len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) {
		return false
	}
	dir := fmt.aprintf("%s/%s", snapshots_dir, key)
	defer delete(dir)
	if !os.is_dir(dir) {
		return false
	}
	return os.remove_all(dir) == nil
}
