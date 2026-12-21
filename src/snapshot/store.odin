package snapshot

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:strings"
import "core:sys/posix"

Mapped_Memory :: struct {
	ptr:  rawptr,
	size: u64,
	fd:   posix.FD,
}

@(private)
g_tmp_seq: u64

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

@(private)
is_valid_snapshot_key :: proc(key: string) -> bool {
	if len(key) == 0 || len(key) > 128 {
		return false
	}
	for i in 0 ..< len(key) {
		ch := key[i]
		ok := (ch >= '0' && ch <= '9') ||
		      (ch >= 'a' && ch <= 'f') ||
		      (ch >= 'A' && ch <= 'F') ||
		      ch == '-' || ch == '_'
		if !ok {
			return false
		}
	}
	return true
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

	fd := posix.open(cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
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
map_snapshot_memory :: proc(path: string, expected_size: u64 = 0) -> (mapped: Mapped_Memory, err: Snapshot_Error) {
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
	if posix.fstat(fd, &st) != .OK || st.st_size <= 0 {
		return {}, .IO_Error
	}
	file_size := u64(st.st_size)
	if expected_size > 0 && file_size != expected_size {
		return {}, .Truncated
	}
	if file_size % PAGE_SIZE != 0 {
		return {}, .Corrupt_Header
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
	if meta == nil || len(snapshots_dir) == 0 || !is_valid_snapshot_key(key) || len(ram) == 0 {
		return .Invalid_Argument
	}
	if u64(len(ram)) % PAGE_SIZE != 0 {
		return .Invalid_Argument
	}

	_ = os.make_directory(snapshots_dir)

	seq := sync.atomic_add(&g_tmp_seq, 1)
	stage_dir := fmt.aprintf("%s/.tmp-%s-%d-%d", snapshots_dir, key, posix.getpid(), seq, allocator = allocator)
	defer delete(stage_dir, allocator)
	final_dir := fmt.aprintf("%s/%s", snapshots_dir, key, allocator = allocator)
	defer delete(final_dir, allocator)

	if os.make_directory(stage_dir) != nil {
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

	encoded, eerr := encode_snapshot_meta(meta, allocator)
	if eerr != .None {
		return eerr
	}
	defer delete(encoded, allocator)

	meta_path := fmt.aprintf("%s/meta.snap", stage_dir, allocator = allocator)
	defer delete(meta_path, allocator)
	meta_cpath := strings.clone_to_cstring(meta_path, allocator)
	defer delete(meta_cpath, allocator)

	mfd := posix.open(meta_cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if mfd < 0 {
		return .IO_Error
	}
	write_ok := pwrite_all(mfd, encoded, 0)
	posix.close(mfd)
	if !write_ok {
		return .IO_Error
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

	raw, rerr := os.read_entire_file(meta_path, allocator)
	if rerr != nil {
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

	mapped, merr := map_snapshot_memory(mem_path, out_meta.header.ram_size)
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
