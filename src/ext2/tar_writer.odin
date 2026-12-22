package ext2

import "core:c"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// Pure-Odin deterministic POSIX ustar/PAX tar writer, VFS diff generator (with OCI
// .wh.<name> / .wh..wh..opq whiteouts), OverlayFS upperdir serializer, and single-pass
// streaming OCI layer encoder (tar -> CC_SHA256 diff_id -> libz gzip -> CC_SHA256 blob_digest -> fd).

Tar_Sink_Proc :: #type proc(user_data: rawptr, data: []u8) -> bool

Tar_Writer :: struct {
	buf:           [dynamic]u8, // populated in in-memory mode (sink_fn == nil)
	sink_fn:       Tar_Sink_Proc,
	sink_userdata: rawptr,
	bytes_written: u64,
	had_error:     bool,
	allocator:     mem.Allocator,
}

tar_writer_init :: proc(w: ^Tar_Writer, allocator := context.allocator) {
	w^ = Tar_Writer{
		buf       = make([dynamic]u8, 0, 4096, allocator),
		allocator = allocator,
	}
}

tar_writer_init_sink :: proc(w: ^Tar_Writer, sink_fn: Tar_Sink_Proc, sink_userdata: rawptr, allocator := context.allocator) {
	w^ = Tar_Writer{
		sink_fn       = sink_fn,
		sink_userdata = sink_userdata,
		allocator     = allocator,
	}
}

tar_writer_destroy :: proc(w: ^Tar_Writer) {
	delete(w.buf)
	w^ = {}
}

@(private = "file")
tar_writer_emit :: proc(w: ^Tar_Writer, data: []u8) {
	if len(data) == 0 || w.had_error {
		return
	}
	w.bytes_written += u64(len(data))
	if w.sink_fn != nil {
		if !w.sink_fn(w.sink_userdata, data) {
			w.had_error = true
		}
	} else {
		append(&w.buf, ..data)
	}
}

@(private = "file")
write_octal_field :: proc(dst: []u8, val: u64) {
	n := len(dst)
	if n == 0 {
		return
	}
	digits := n - 1
	v := val
	for i := digits - 1; i >= 0; i -= 1 {
		dst[i] = u8('0' + (v & 7))
		v >>= 3
	}
	dst[n - 1] = 0
}

@(private = "file")
append_pax_record :: proc(pax_buf: ^[dynamic]u8, key, val: string) {
	body_len := 1 + len(key) + 1 + len(val) + 1
	total_len := body_len + 1
	for {
		tmp: [32]u8
		s := fmt.bprintf(tmp[:], "%d", total_len)
		if len(s) + body_len == total_len {
			append(pax_buf, ..transmute([]u8)s)
			append(pax_buf, ' ')
			append(pax_buf, ..transmute([]u8)key)
			append(pax_buf, '=')
			append(pax_buf, ..transmute([]u8)val)
			append(pax_buf, '\n')
			return
		}
		total_len = len(s) + body_len
	}
}

@(private = "file")
write_raw_header :: proc(
	w: ^Tar_Writer,
	name: string,
	mode: u16,
	uid: u16,
	gid: u16,
	size: u64,
	mtime: u32,
	typeflag: u8,
	linkname: string,
) {
	hdr: [512]u8

	n_copy := min(len(name), 100)
	copy(hdr[0:n_copy], transmute([]u8)name[:n_copy])
	write_octal_field(hdr[100:108], u64(mode & 0o7777))
	write_octal_field(hdr[108:116], u64(uid))
	write_octal_field(hdr[116:124], u64(gid))
	if size <= 0o77777777777 {
		write_octal_field(hdr[124:136], size)
	} else {
		hdr[124] = 0x80
		v := size
		for i := 135; i >= 125; i -= 1 {
			hdr[i] = u8(v & 0xFF)
			v >>= 8
		}
	}
	write_octal_field(hdr[136:148], u64(mtime))
	for i in 148 ..< 156 {
		hdr[i] = ' '
	}
	hdr[156] = typeflag
	l_copy := min(len(linkname), 100)
	copy(hdr[157 : 157 + l_copy], transmute([]u8)linkname[:l_copy])
	copy(hdr[257:263], transmute([]u8)string("ustar\x00"))
	hdr[263] = '0'
	hdr[264] = '0'

	sum: u64 = 0
	for b in hdr {
		sum += u64(b)
	}
	write_octal_field(hdr[148:155], sum)
	hdr[155] = ' '

	tar_writer_emit(w, hdr[:])
}

@(private = "file")
append_padded_payload :: proc(w: ^Tar_Writer, data: []u8) {
	if len(data) == 0 {
		return
	}
	tar_writer_emit(w, data)
	rem := len(data) & 511
	if rem != 0 {
		pad := 512 - rem
		zeros: [512]u8
		tar_writer_emit(w, zeros[:pad])
	}
}

@(private = "file")
write_entry_with_pax :: proc(
	w: ^Tar_Writer,
	raw_path: string,
	mode: u16,
	uid: u16,
	gid: u16,
	mtime: u32,
	typeflag: u8,
	linkname: string,
	payload: []u8,
) {
	path := strings.trim_left(raw_path, "/")
	if len(path) == 0 {
		return
	}

	need_pax := len(path) > 100 || len(linkname) > 100 || u64(len(payload)) > 0o77777777777
	if need_pax {
		pax_buf := make([dynamic]u8, 0, 128, w.allocator)
		defer delete(pax_buf)
		if len(path) > 100 {
			append_pax_record(&pax_buf, "path", path)
		}
		if len(linkname) > 100 {
			append_pax_record(&pax_buf, "linkpath", linkname)
		}
		if u64(len(payload)) > 0o77777777777 {
			sz_tmp: [32]u8
			sz_str := fmt.bprintf(sz_tmp[:], "%d", len(payload))
			append_pax_record(&pax_buf, "size", sz_str)
		}
		write_raw_header(w, "PaxHeaders.0/entry", 0o644, 0, 0, u64(len(pax_buf)), 0, 'x', "")
		append_padded_payload(w, pax_buf[:])
	}

	write_raw_header(w, path, mode, uid, gid, u64(len(payload)), mtime, typeflag, linkname)
	append_padded_payload(w, payload)
}

tar_writer_add_dir :: proc(w: ^Tar_Writer, path: string, mode: u16 = 0o755, uid: u16 = 0, gid: u16 = 0, mtime: u32 = 0) {
	trimmed := strings.trim(path, "/")
	if len(trimmed) == 0 {
		return
	}
	dir_path := fmt.aprintf("%s/", trimmed, allocator = w.allocator)
	defer delete(dir_path, w.allocator)
	write_entry_with_pax(w, dir_path, mode, uid, gid, mtime, '5', "", nil)
}

tar_writer_add_file :: proc(w: ^Tar_Writer, path: string, data: []u8, mode: u16 = 0o644, uid: u16 = 0, gid: u16 = 0, mtime: u32 = 0) {
	write_entry_with_pax(w, path, mode, uid, gid, mtime, '0', "", data)
}

tar_writer_add_symlink :: proc(w: ^Tar_Writer, path: string, target: string, uid: u16 = 0, gid: u16 = 0, mtime: u32 = 0) {
	write_entry_with_pax(w, path, 0o777, uid, gid, mtime, '2', target, nil)
}

tar_writer_add_hardlink :: proc(w: ^Tar_Writer, path: string, target: string) {
	write_entry_with_pax(w, path, 0o644, 0, 0, 0, '1', strings.trim_left(target, "/"), nil)
}

tar_writer_add_whiteout :: proc(w: ^Tar_Writer, parent_dir: string, name: string) {
	trimmed_parent := strings.trim(parent_dir, "/")
	wh_path: string
	if len(trimmed_parent) == 0 {
		wh_path = fmt.aprintf(".wh.%s", name, allocator = w.allocator)
	} else {
		wh_path = fmt.aprintf("%s/.wh.%s", trimmed_parent, name, allocator = w.allocator)
	}
	defer delete(wh_path, w.allocator)
	write_entry_with_pax(w, wh_path, 0o644, 0, 0, 0, '0', "", nil)
}

tar_writer_add_opaque_whiteout :: proc(w: ^Tar_Writer, dir_path: string) {
	trimmed := strings.trim(dir_path, "/")
	wh_path: string
	if len(trimmed) == 0 {
		wh_path = strings.clone(".wh..wh..opq", w.allocator)
	} else {
		wh_path = fmt.aprintf("%s/.wh..wh..opq", trimmed, allocator = w.allocator)
	}
	defer delete(wh_path, w.allocator)
	write_entry_with_pax(w, wh_path, 0o644, 0, 0, 0, '0', "", nil)
}

// Appends the standard 1024-byte EOF trailer and transfers ownership of the tar buffer to caller.
tar_writer_finish :: proc(w: ^Tar_Writer) -> []u8 {
	eof: [1024]u8
	tar_writer_emit(w, eof[:])
	out := w.buf[:]
	w.buf = nil
	return out
}

// =============================================================================
// Deterministic VFS Diff -> OCI Tar Layer (with .wh.<name> Whiteouts)
// =============================================================================

Diff_Options :: struct {
	// When true, suppresses the transient `/etc/resolv.conf` ("nameserver 10.0.2.3\n")
	// written by guest /init during microVM RUN execution.
	ignore_default_resolv_conf: bool,
}

Diff_Stats :: struct {
	added:     int,
	modified:  int,
	deleted:   int,
	whiteouts: int,
}

@(private = "file")
DEFAULT_GUEST_RESOLV_CONF :: "nameserver 10.0.2.3\n"

@(private = "file")
sorted_children_copy :: proc(children: []VChild, allocator: mem.Allocator) -> []VChild {
	if len(children) == 0 {
		return nil
	}
	out := make([]VChild, len(children), allocator)
	copy(out, children)
	slice.sort_by(out, proc(a, b: VChild) -> bool {
		return a.name < b.name
	})
	return out
}

@(private = "file")
emit_entire_subtree :: proc(
	w: ^Tar_Writer,
	tree: ^VFS_Tree,
	node_id: u32,
	rel_path: string,
	stats: ^Diff_Stats,
	allocator: mem.Allocator,
) {
	n := &tree.nodes[node_id]
	switch n.kind {
	case .Whiteout, .Free:
		return
	case .File:
		tar_writer_add_file(w, rel_path, n.data, n.mode, n.uid, n.gid, n.mtime)
		stats.added += 1
	case .Symlink:
		tar_writer_add_symlink(w, rel_path, n.target, n.uid, n.gid, n.mtime)
		stats.added += 1
	case .Dir:
		tar_writer_add_dir(w, rel_path, n.mode, n.uid, n.gid, n.mtime)
		stats.added += 1
		order := sorted_children_copy(n.children[:], allocator)
		defer delete(order, allocator)
		for ch in order {
			child_path := fmt.aprintf("%s/%s", rel_path, ch.name, allocator = allocator) if len(rel_path) > 0 else strings.clone(ch.name, allocator)
			emit_entire_subtree(w, tree, ch.node_id, child_path, stats, allocator)
			delete(child_path, allocator)
		}
	}
}

@(private = "file")
vnodes_equal_shallow :: proc(a, b: ^VNode) -> bool {
	if a.kind != b.kind {
		return false
	}
	if (a.mode & 0o7777) != (b.mode & 0o7777) || a.uid != b.uid || a.gid != b.gid {
		return false
	}
	switch a.kind {
	case .File:
		if len(a.data) != len(b.data) {
			return false
		}
		return bytes_equal_simd(a.data, b.data)
	case .Symlink:
		return a.target == b.target
	case .Dir, .Whiteout, .Free:
		return true
	}
	return false
}

@(private = "file")
diff_dirs_recursive :: proc(
	w: ^Tar_Writer,
	before: ^VFS_Tree,
	before_dir_id: u32,
	after: ^VFS_Tree,
	after_dir_id: u32,
	rel_dir: string,
	opts: Diff_Options,
	stats: ^Diff_Stats,
	allocator: mem.Allocator,
) {
	bdir := &before.nodes[before_dir_id]
	adir := &after.nodes[after_dir_id]

	// Single-pass O(N log N) sort + O(N) two-pointer merge-join over sorted child lists.
	b_sorted := sorted_children_copy(bdir.children[:], allocator)
	defer delete(b_sorted, allocator)
	a_sorted := sorted_children_copy(adir.children[:], allocator)
	defer delete(a_sorted, allocator)

	bi := 0
	ai := 0
	for bi < len(b_sorted) || ai < len(a_sorted) {
		if ai >= len(a_sorted) || (bi < len(b_sorted) && b_sorted[bi].name < a_sorted[ai].name) {
			// Deleted child: present in before, absent in after -> emit .wh.<name>.
			bch := b_sorted[bi]
			bi += 1
			tar_writer_add_whiteout(w, rel_dir, bch.name)
			stats.deleted += 1
			stats.whiteouts += 1
			continue
		}

		if bi >= len(b_sorted) || a_sorted[ai].name < b_sorted[bi].name {
			// Added child: absent in before, present in after.
			ach := a_sorted[ai]
			ai += 1
			child_path := fmt.aprintf("%s/%s", rel_dir, ach.name, allocator = allocator) if len(rel_dir) > 0 else strings.clone(ach.name, allocator)
			anode := &after.nodes[ach.node_id]
			if !(opts.ignore_default_resolv_conf && child_path == "etc/resolv.conf" && anode.kind == .File && string(anode.data) == DEFAULT_GUEST_RESOLV_CONF) {
				emit_entire_subtree(w, after, ach.node_id, child_path, stats, allocator)
			}
			delete(child_path, allocator)
			continue
		}

		// Same name in both before and after.
		bch := b_sorted[bi]
		ach := a_sorted[ai]
		bi += 1
		ai += 1

		child_path := fmt.aprintf("%s/%s", rel_dir, ach.name, allocator = allocator) if len(rel_dir) > 0 else strings.clone(ach.name, allocator)
		anode := &after.nodes[ach.node_id]

		// Ignore transient /etc/resolv.conf written by guest /init during RUN.
		if opts.ignore_default_resolv_conf && child_path == "etc/resolv.conf" && anode.kind == .File {
			if string(anode.data) == DEFAULT_GUEST_RESOLV_CONF {
				delete(child_path, allocator)
				continue
			}
		}

		bnode := &before.nodes[bch.node_id]

		if bnode.kind != anode.kind {
			tar_writer_add_whiteout(w, rel_dir, ach.name)
			stats.whiteouts += 1
			emit_entire_subtree(w, after, ach.node_id, child_path, stats, allocator)
			delete(child_path, allocator)
			continue
		}

		switch anode.kind {
		case .Dir:
			if !vnodes_equal_shallow(bnode, anode) {
				tar_writer_add_dir(w, child_path, anode.mode, anode.uid, anode.gid, anode.mtime)
				stats.modified += 1
			}
			diff_dirs_recursive(w, before, bch.node_id, after, ach.node_id, child_path, opts, stats, allocator)
		case .File:
			if !vnodes_equal_shallow(bnode, anode) {
				tar_writer_add_file(w, child_path, anode.data, anode.mode, anode.uid, anode.gid, anode.mtime)
				stats.modified += 1
			}
		case .Symlink:
			if !vnodes_equal_shallow(bnode, anode) {
				tar_writer_add_symlink(w, child_path, anode.target, anode.uid, anode.gid, anode.mtime)
				stats.modified += 1
			}
		case .Whiteout, .Free:
		}
		delete(child_path, allocator)
	}
}

// Diffs `before` vs `after` VFS_Trees and emits a deterministic OCI tar archive containing
// all additions, modifications, and `.wh.<name>` whiteouts.
// If there are no differences, returns empty slice (len == 0) with ok == true.
diff_vfs_to_tar :: proc(
	before: ^VFS_Tree,
	after: ^VFS_Tree,
	opts := Diff_Options{},
	allocator := context.allocator,
) -> (tar_bytes: []u8, stats: Diff_Stats, ok: bool) {
	w: Tar_Writer
	tar_writer_init(&w, allocator)
	diff_dirs_recursive(&w, before, before.root_id, after, after.root_id, "", opts, &stats, allocator)
	if len(w.buf) == 0 {
		tar_writer_destroy(&w)
		return nil, stats, true
	}
	return tar_writer_finish(&w), stats, true
}

// Compresses an uncompressed tar stream into a standard gzip OCI layer blob using system libz.
compress_tar_to_oci_layer :: proc(
	tar_bytes: []u8,
	allocator := context.allocator,
) -> (gz_bytes: []u8, ok: bool) {
	return gzip_compress(tar_bytes, GZIP_DEFAULT_LEVEL, allocator)
}

// =============================================================================
// Single-Pass Streaming OCI Layer Pipeline
// tar chunk -> CC_SHA256(diff_id) -> libz deflate (64 KiB scratch) ->
// CC_SHA256(blob_digest) -> write(fd). Zero full-tar or full-gzip RAM buffering.
// =============================================================================

OCI_Layer_Stream_Writer :: struct {
	tar:               Tar_Writer,
	diff_sha:          SHA256_Stream,
	blob_sha:          SHA256_Stream,
	pgz:               Parallel_Gzip_Stream,
	raw_tar:           bool,
	raw_buf:           []u8,
	raw_buf_len:       int,
	fd:                posix.FD,
	owns_fd:           bool,
	compressed_size:   i64,
	uncompressed_size: u64,
	io_failed:         bool,
	finished:          bool,
	allocator:         mem.Allocator,
}

@(private = "file")
write_all_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		rem := len(data) - written
		n := posix.write(fd, raw_data(data[written:]), c.size_t(rem))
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

@(private = "file")
oci_layer_stream_gz_sink :: proc(user_data: rawptr, chunk: []u8) -> bool {
	sw := (^OCI_Layer_Stream_Writer)(user_data)
	if sw.io_failed {
		return false
	}
	sha256_update(&sw.blob_sha, chunk)
	if !write_all_fd(sw.fd, chunk) {
		sw.io_failed = true
		return false
	}
	sw.compressed_size += i64(len(chunk))
	return true
}

@(private = "file")
oci_layer_stream_tar_sink :: proc(user_data: rawptr, chunk: []u8) -> bool {
	sw := (^OCI_Layer_Stream_Writer)(user_data)
	if sw.io_failed {
		return false
	}
	sha256_update(&sw.diff_sha, chunk)
	sw.uncompressed_size += u64(len(chunk))
	if sw.raw_tar {
		if sw.raw_buf_len + len(chunk) <= len(sw.raw_buf) {
			copy(sw.raw_buf[sw.raw_buf_len:], chunk)
			sw.raw_buf_len += len(chunk)
			return true
		}
		if sw.raw_buf_len > 0 {
			if !write_all_fd(sw.fd, sw.raw_buf[:sw.raw_buf_len]) {
				sw.io_failed = true
				return false
			}
			sw.raw_buf_len = 0
		}
		if len(chunk) >= len(sw.raw_buf) {
			if !write_all_fd(sw.fd, chunk) {
				sw.io_failed = true
				return false
			}
		} else {
			copy(sw.raw_buf[:len(chunk)], chunk)
			sw.raw_buf_len = len(chunk)
		}
		return true
	}
	if !pgz_stream_write(&sw.pgz, chunk) {
		sw.io_failed = true
		return false
	}
	return true
}

oci_layer_stream_init_file :: proc(
	sw: ^OCI_Layer_Stream_Writer,
	out_path: string,
	level: c.int = GZIP_DEFAULT_LEVEL,
	allocator := context.allocator,
	compress := true,
) -> bool {
	sw^ = OCI_Layer_Stream_Writer{
		raw_tar   = !compress,
		fd        = -1,
		allocator = allocator,
	}
	cpath := strings.clone_to_cstring(out_path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.RDWR, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		return false
	}
	sw.fd = fd
	sw.owns_fd = true
	sha256_init(&sw.diff_sha)
	if compress {
		sha256_init(&sw.blob_sha)
		pgz_stream_init(&sw.pgz, oci_layer_stream_gz_sink, sw, level, PGZ_DEFAULT_WORKERS, allocator)
	} else {
		sw.raw_buf = make([]u8, 256 * 1024, allocator)
	}
	tar_writer_init_sink(&sw.tar, oci_layer_stream_tar_sink, sw, allocator)
	return true
}

oci_layer_stream_destroy :: proc(sw: ^OCI_Layer_Stream_Writer) {
	if sw.raw_tar {
		if len(sw.raw_buf) > 0 {
			delete(sw.raw_buf, sw.allocator)
			sw.raw_buf = nil
		}
	} else {
		pgz_stream_destroy(&sw.pgz)
	}
	if sw.owns_fd && sw.fd >= 0 {
		posix.close(sw.fd)
		sw.fd = -1
		sw.owns_fd = false
	}
	tar_writer_destroy(&sw.tar)
}

// Writes the 1024-byte tar EOF trailer, flushes libz, closes the output file, and returns
// both the uncompressed tar `diff_id` and compressed gzip `blob_digest` ("sha256:<hex>").
oci_layer_stream_finish :: proc(
	sw: ^OCI_Layer_Stream_Writer,
	allocator := context.allocator,
) -> (diff_id: string, blob_digest: string, blob_size: i64, ok: bool) {
	if sw.finished || sw.io_failed || sw.tar.had_error {
		return "", "", 0, false
	}
	eof: [1024]u8
	tar_writer_emit(&sw.tar, eof[:])
	if sw.io_failed || sw.tar.had_error {
		return "", "", 0, false
	}
	if sw.raw_tar {
		if sw.raw_buf_len > 0 {
			if !write_all_fd(sw.fd, sw.raw_buf[:sw.raw_buf_len]) {
				sw.io_failed = true
				return "", "", 0, false
			}
			sw.raw_buf_len = 0
		}
	} else {
		if !pgz_stream_finish(&sw.pgz) || sw.io_failed {
			return "", "", 0, false
		}
		pgz_stream_destroy(&sw.pgz)
	}
	if sw.owns_fd && sw.fd >= 0 {
		posix.close(sw.fd)
		sw.fd = -1
		sw.owns_fd = false
	}
	sw.finished = true
	diff_id = sha256_final_digest(&sw.diff_sha, allocator)
	if sw.raw_tar {
		return diff_id, strings.clone(diff_id, allocator), i64(sw.uncompressed_size), true
	}
	blob_digest = sha256_final_digest(&sw.blob_sha, allocator)
	return diff_id, blob_digest, sw.compressed_size, true
}

// Streams `before` vs `after` VFS diff directly through tar -> CC_SHA256(diff_id) ->
// libz gzip -> CC_SHA256(blob_digest) -> `out_path` without buffering the tar or gzip in RAM.
// If there are zero differences, returns `has_changes = false, ok = true` and leaves no file.
stream_vfs_diff_to_oci_file :: proc(
	before: ^VFS_Tree,
	after: ^VFS_Tree,
	out_path: string,
	opts := Diff_Options{},
	allocator := context.allocator,
	compress := true,
) -> (diff_id: string, blob_digest: string, blob_size: i64, stats: Diff_Stats, has_changes: bool, ok: bool) {
	sw: OCI_Layer_Stream_Writer
	if !oci_layer_stream_init_file(&sw, out_path, GZIP_DEFAULT_LEVEL, allocator, compress) {
		return "", "", 0, stats, false, false
	}
	defer oci_layer_stream_destroy(&sw)

	diff_dirs_recursive(&sw.tar, before, before.root_id, after, after.root_id, "", opts, &stats, allocator)
	if sw.io_failed || sw.tar.had_error {
		return "", "", 0, stats, false, false
	}
	if sw.uncompressed_size == 0 {
		return "", "", 0, stats, false, true
	}
	did, bdig, bsz, fok := oci_layer_stream_finish(&sw, allocator)
	if !fok {
		return "", "", 0, stats, false, false
	}
	return did, bdig, bsz, stats, true, true
}

// =============================================================================
// OverlayFS Upperdir Pruning, Single-Pass OCI Streaming & In-Memory Delta Apply
// =============================================================================

// Strips ignored default `/etc/resolv.conf` and empty unchanged copy-up directories from an
// OverlayFS upperdir tree so no-op RUN steps emit zero entries (`empty_layer = true`).
prune_overlay_upper_dir :: proc(
	base: ^VFS_Tree,
	base_dir_id: i64,
	upper: ^VFS_Tree,
	upper_dir_id: u32,
	rel_dir: string,
	opts: Diff_Options,
	allocator: mem.Allocator,
) -> (pruned_transient: bool) {
	udir := &upper.nodes[upper_dir_id]
	if udir.kind != .Dir {
		return false
	}
	had_entries := len(udir.children) > 0
	i := 0
	for i < len(udir.children) {
		ch := udir.children[i]
		unode := &upper.nodes[ch.node_id]
		child_path := fmt.aprintf("%s/%s", rel_dir, ch.name, allocator = allocator) if len(rel_dir) > 0 else strings.clone(ch.name, allocator)

		if opts.ignore_default_resolv_conf && child_path == "etc/resolv.conf" && unode.kind == .File {
			if string(unode.data) == DEFAULT_GUEST_RESOLV_CONF {
				delete(child_path, allocator)
				vfs_unlink_child(upper, upper_dir_id, ch.name)
				udir = &upper.nodes[upper_dir_id]
				pruned_transient = true
				continue
			}
		}

		if unode.kind == .Dir {
			b_child_id := i64(-1)
			if base_dir_id >= 0 && !unode.is_opaque {
				if bidx := vfs_find_child_index(base, u32(base_dir_id), ch.name); bidx >= 0 {
					bid := base.nodes[u32(base_dir_id)].children[bidx].node_id
					if base.nodes[bid].kind == .Dir {
						b_child_id = i64(bid)
					}
				}
			}
			child_pruned_transient := prune_overlay_upper_dir(base, b_child_id, upper, ch.node_id, child_path, opts, allocator)
			unode = &upper.nodes[ch.node_id]
			// Prune empty non-opaque copy-up directory if its metadata matches base,
			// OR if it became empty solely because a transient guest /init file (e.g. /etc/resolv.conf) was stripped.
			if !unode.is_opaque && len(unode.children) == 0 {
				matches_base := false
				if b_child_id >= 0 {
					bnode := &base.nodes[u32(b_child_id)]
					matches_base = (bnode.mode & 0o7777) == (unode.mode & 0o7777) && bnode.uid == unode.uid && bnode.gid == unode.gid
				}
				if matches_base || child_pruned_transient {
					delete(child_path, allocator)
					vfs_unlink_child(upper, upper_dir_id, ch.name)
					udir = &upper.nodes[upper_dir_id]
					continue
				}
			}
		}
		delete(child_path, allocator)
		i += 1
	}
	return pruned_transient && had_entries && len(udir.children) == 0
}

@(private = "file")
emit_overlay_upper_dir :: proc(
	w: ^Tar_Writer,
	base: ^VFS_Tree,
	base_dir_id: i64,
	upper: ^VFS_Tree,
	upper_dir_id: u32,
	rel_dir: string,
	emitted_inodes: ^map[u32]string,
	stats: ^Diff_Stats,
	allocator: mem.Allocator,
) {
	udir := &upper.nodes[upper_dir_id]
	order := sorted_children_copy(udir.children[:], allocator)
	defer delete(order, allocator)

	for ch in order {
		unode := &upper.nodes[ch.node_id]
		child_path := fmt.aprintf("%s/%s", rel_dir, ch.name, allocator = allocator) if len(rel_dir) > 0 else strings.clone(ch.name, allocator)

		b_exists := false
		b_id: u32 = 0
		if base_dir_id >= 0 {
			if bidx := vfs_find_child_index(base, u32(base_dir_id), ch.name); bidx >= 0 {
				b_exists = true
				b_id = base.nodes[u32(base_dir_id)].children[bidx].node_id
			}
		}

		switch unode.kind {
		case .Whiteout:
			tar_writer_add_whiteout(w, rel_dir, ch.name)
			stats.deleted += 1
			stats.whiteouts += 1

		case .File:
			if b_exists && base.nodes[b_id].kind == .Dir {
				tar_writer_add_whiteout(w, rel_dir, ch.name)
				stats.whiteouts += 1
			}
			if prev_path, seen := emitted_inodes[ch.node_id]; seen {
				tar_writer_add_hardlink(w, child_path, prev_path)
			} else {
				tar_writer_add_file(w, child_path, unode.data, unode.mode, unode.uid, unode.gid, unode.mtime)
				if unode.ref_count > 1 {
					emitted_inodes[ch.node_id] = strings.clone(child_path, allocator)
				}
			}
			if b_exists {
				stats.modified += 1
			} else {
				stats.added += 1
			}

		case .Symlink:
			if b_exists && base.nodes[b_id].kind == .Dir {
				tar_writer_add_whiteout(w, rel_dir, ch.name)
				stats.whiteouts += 1
			}
			if prev_path, seen := emitted_inodes[ch.node_id]; seen {
				tar_writer_add_hardlink(w, child_path, prev_path)
			} else {
				tar_writer_add_symlink(w, child_path, unode.target, unode.uid, unode.gid, unode.mtime)
				if unode.ref_count > 1 {
					emitted_inodes[ch.node_id] = strings.clone(child_path, allocator)
				}
			}
			if b_exists {
				stats.modified += 1
			} else {
				stats.added += 1
			}

		case .Dir:
			if b_exists && base.nodes[b_id].kind != .Dir {
				tar_writer_add_whiteout(w, rel_dir, ch.name)
				stats.whiteouts += 1
			}
			tar_writer_add_dir(w, child_path, unode.mode, unode.uid, unode.gid, unode.mtime)
			if unode.is_opaque {
				tar_writer_add_opaque_whiteout(w, child_path)
				stats.whiteouts += 1
			}
			if b_exists {
				stats.modified += 1
			} else {
				stats.added += 1
			}
			next_base := i64(b_id) if (b_exists && base.nodes[b_id].kind == .Dir && !unode.is_opaque) else i64(-1)
			emit_overlay_upper_dir(w, base, next_base, upper, ch.node_id, child_path, emitted_inodes, stats, allocator)

		case .Free:
		}
		delete(child_path, allocator)
	}
}

// Streams an OverlayFS `/upper` VFS tree directly through tar -> CC_SHA256(diff_id) ->
// libz gzip -> CC_SHA256(blob_digest) -> `out_path`. Mutates `upper` by pruning ignored
// default `/etc/resolv.conf` and empty unchanged copy-up directories first.
stream_overlay_upper_to_oci_file :: proc(
	base: ^VFS_Tree,
	upper: ^VFS_Tree,
	out_path: string,
	opts := Diff_Options{},
	allocator := context.allocator,
	compress := true,
) -> (diff_id: string, blob_digest: string, blob_size: i64, stats: Diff_Stats, has_changes: bool, ok: bool) {
	prune_overlay_upper_dir(base, i64(base.root_id), upper, upper.root_id, "", opts, allocator)
	if len(upper.nodes[upper.root_id].children) == 0 {
		return "", "", 0, stats, false, true
	}

	sw: OCI_Layer_Stream_Writer
	if !oci_layer_stream_init_file(&sw, out_path, GZIP_DEFAULT_LEVEL, allocator, compress) {
		return "", "", 0, stats, false, false
	}
	defer oci_layer_stream_destroy(&sw)

	emitted_inodes := make(map[u32]string, 16, allocator)
	defer {
		for _, p in emitted_inodes {
			delete(p, allocator)
		}
		delete(emitted_inodes)
	}

	emit_overlay_upper_dir(&sw.tar, base, i64(base.root_id), upper, upper.root_id, "", &emitted_inodes, &stats, allocator)
	if sw.io_failed || sw.tar.had_error {
		return "", "", 0, stats, false, false
	}
	if sw.uncompressed_size == 0 {
		return "", "", 0, stats, false, true
	}
	did, bdig, bsz, fok := oci_layer_stream_finish(&sw, allocator)
	if !fok {
		return "", "", 0, stats, false, false
	}
	return did, bdig, bsz, stats, true, true
}

// Self-contained metadata snapshot of how an OverlayFS upperdir interacts with `base`,
// extracted in ~2 ms on the main thread so a background worker can stream the full
// OCI layer from the immutable upperdir ext2 disk without ever touching `base`.
Overlay_Base_Hint :: struct {
	matching_base_dirs: map[string]bool, // upper dir paths whose base entry is a Dir with identical mode/uid/gid
	type_swap_paths:    map[string]bool, // upper paths replacing a base Dir with non-Dir or non-Dir with Dir
	allocator:          mem.Allocator,
}

overlay_base_hint_destroy :: proc(h: ^Overlay_Base_Hint) {
	if h == nil || h.allocator.procedure == nil {
		return
	}
	for k in h.matching_base_dirs do delete(k, h.allocator)
	delete(h.matching_base_dirs)
	for k in h.type_swap_paths do delete(k, h.allocator)
	delete(h.type_swap_paths)
	h^ = {}
}

@(private = "file")
collect_overlay_base_hint_dir :: proc(
	base: ^VFS_Tree,
	base_dir_id: i64,
	upper: ^VFS_Tree,
	upper_dir_id: u32,
	rel_dir: string,
	hint: ^Overlay_Base_Hint,
	allocator: mem.Allocator,
) {
	if base_dir_id < 0 {
		return
	}
	udir := &upper.nodes[upper_dir_id]
	if udir.kind != .Dir {
		return
	}
	for ch in udir.children {
		bidx := vfs_find_child_index(base, u32(base_dir_id), ch.name)
		if bidx < 0 {
			continue
		}
		bid := base.nodes[u32(base_dir_id)].children[bidx].node_id
		bnode := &base.nodes[bid]
		unode := &upper.nodes[ch.node_id]
		child_path := fmt.aprintf("%s/%s", rel_dir, ch.name, allocator = allocator) if len(rel_dir) > 0 else strings.clone(ch.name, allocator)

		switch unode.kind {
		case .File, .Symlink:
			if bnode.kind == .Dir {
				hint.type_swap_paths[strings.clone(child_path, allocator)] = true
			}
		case .Dir:
			if bnode.kind != .Dir {
				hint.type_swap_paths[strings.clone(child_path, allocator)] = true
			} else if !unode.is_opaque {
				if (bnode.mode & 0o7777) == (unode.mode & 0o7777) && bnode.uid == unode.uid && bnode.gid == unode.gid {
					hint.matching_base_dirs[strings.clone(child_path, allocator)] = true
				}
				collect_overlay_base_hint_dir(base, i64(bid), upper, ch.node_id, child_path, hint, allocator)
			}
		case .Whiteout, .Free:
		}
		delete(child_path, allocator)
	}
}

extract_overlay_base_hint :: proc(base: ^VFS_Tree, upper: ^VFS_Tree, allocator := context.allocator) -> Overlay_Base_Hint {
	hint := Overlay_Base_Hint{
		matching_base_dirs = make(map[string]bool, 16, allocator),
		type_swap_paths    = make(map[string]bool, 4, allocator),
		allocator          = allocator,
	}
	if base != nil && upper != nil {
		collect_overlay_base_hint_dir(base, i64(base.root_id), upper, upper.root_id, "", &hint, allocator)
	}
	return hint
}

@(private = "file")
prune_overlay_upper_dir_detached :: proc(
	hint: ^Overlay_Base_Hint,
	upper: ^VFS_Tree,
	upper_dir_id: u32,
	rel_dir: string,
	opts: Diff_Options,
	allocator: mem.Allocator,
) -> (pruned_transient: bool) {
	udir := &upper.nodes[upper_dir_id]
	if udir.kind != .Dir {
		return false
	}
	had_entries := len(udir.children) > 0
	i := 0
	for i < len(udir.children) {
		ch := udir.children[i]
		unode := &upper.nodes[ch.node_id]
		child_path := fmt.aprintf("%s/%s", rel_dir, ch.name, allocator = allocator) if len(rel_dir) > 0 else strings.clone(ch.name, allocator)

		if opts.ignore_default_resolv_conf && child_path == "etc/resolv.conf" && unode.kind == .File {
			if string(unode.data) == DEFAULT_GUEST_RESOLV_CONF {
				delete(child_path, allocator)
				vfs_unlink_child(upper, upper_dir_id, ch.name)
				udir = &upper.nodes[upper_dir_id]
				pruned_transient = true
				continue
			}
		}

		if unode.kind == .Dir {
			child_pruned_transient := prune_overlay_upper_dir_detached(hint, upper, ch.node_id, child_path, opts, allocator)
			unode = &upper.nodes[ch.node_id]
			if !unode.is_opaque && len(unode.children) == 0 {
				matches_base := hint != nil && (child_path in hint.matching_base_dirs)
				if matches_base || child_pruned_transient {
					delete(child_path, allocator)
					vfs_unlink_child(upper, upper_dir_id, ch.name)
					udir = &upper.nodes[upper_dir_id]
					continue
				}
			}
		}
		delete(child_path, allocator)
		i += 1
	}
	return pruned_transient && had_entries && len(udir.children) == 0
}

@(private = "file")
emit_overlay_upper_dir_detached :: proc(
	w: ^Tar_Writer,
	hint: ^Overlay_Base_Hint,
	upper: ^VFS_Tree,
	upper_dir_id: u32,
	rel_dir: string,
	emitted_inodes: ^map[u32]string,
	stats: ^Diff_Stats,
	allocator: mem.Allocator,
) {
	udir := &upper.nodes[upper_dir_id]
	order := sorted_children_copy(udir.children[:], allocator)
	defer delete(order, allocator)

	for ch in order {
		unode := &upper.nodes[ch.node_id]
		child_path := fmt.aprintf("%s/%s", rel_dir, ch.name, allocator = allocator) if len(rel_dir) > 0 else strings.clone(ch.name, allocator)
		is_swap := hint != nil && (child_path in hint.type_swap_paths)

		switch unode.kind {
		case .Whiteout:
			tar_writer_add_whiteout(w, rel_dir, ch.name)
			stats.deleted += 1
			stats.whiteouts += 1
		case .File:
			if is_swap {
				tar_writer_add_whiteout(w, rel_dir, ch.name)
				stats.whiteouts += 1
			}
			if prev_path, seen := emitted_inodes[ch.node_id]; seen {
				tar_writer_add_hardlink(w, child_path, prev_path)
			} else {
				tar_writer_add_file(w, child_path, unode.data, unode.mode, unode.uid, unode.gid, unode.mtime)
				if unode.ref_count > 1 {
					emitted_inodes[ch.node_id] = strings.clone(child_path, allocator)
				}
			}
			stats.added += 1
		case .Symlink:
			if is_swap {
				tar_writer_add_whiteout(w, rel_dir, ch.name)
				stats.whiteouts += 1
			}
			if prev_path, seen := emitted_inodes[ch.node_id]; seen {
				tar_writer_add_hardlink(w, child_path, prev_path)
			} else {
				tar_writer_add_symlink(w, child_path, unode.target, unode.uid, unode.gid, unode.mtime)
				if unode.ref_count > 1 {
					emitted_inodes[ch.node_id] = strings.clone(child_path, allocator)
				}
			}
			stats.added += 1
		case .Dir:
			if is_swap {
				tar_writer_add_whiteout(w, rel_dir, ch.name)
				stats.whiteouts += 1
			}
			tar_writer_add_dir(w, child_path, unode.mode, unode.uid, unode.gid, unode.mtime)
			if unode.is_opaque {
				tar_writer_add_opaque_whiteout(w, child_path)
				stats.whiteouts += 1
			}
			stats.added += 1
			emit_overlay_upper_dir_detached(w, hint, upper, ch.node_id, child_path, emitted_inodes, stats, allocator)
		case .Free:
		}
		delete(child_path, allocator)
	}
}

// Thread-safe detached variant of `stream_overlay_upper_to_oci_file` that uses a pre-extracted
// `Overlay_Base_Hint` instead of reading `base` concurrently.
stream_overlay_upper_detached_to_oci_file :: proc(
	hint: ^Overlay_Base_Hint,
	upper: ^VFS_Tree,
	out_path: string,
	opts := Diff_Options{},
	allocator := context.allocator,
	compress := true,
) -> (diff_id: string, blob_digest: string, blob_size: i64, stats: Diff_Stats, has_changes: bool, ok: bool) {
	prune_overlay_upper_dir_detached(hint, upper, upper.root_id, "", opts, allocator)
	if len(upper.nodes[upper.root_id].children) == 0 {
		return "", "", 0, stats, false, true
	}

	sw: OCI_Layer_Stream_Writer
	if !oci_layer_stream_init_file(&sw, out_path, GZIP_DEFAULT_LEVEL, allocator, compress) {
		return "", "", 0, stats, false, false
	}
	defer oci_layer_stream_destroy(&sw)

	emitted_inodes := make(map[u32]string, 16, allocator)
	defer {
		for _, p in emitted_inodes {
			delete(p, allocator)
		}
		delete(emitted_inodes)
	}

	emit_overlay_upper_dir_detached(&sw.tar, hint, upper, upper.root_id, "", &emitted_inodes, &stats, allocator)
	if sw.io_failed || sw.tar.had_error {
		return "", "", 0, stats, false, false
	}
	if sw.uncompressed_size == 0 {
		return "", "", 0, stats, false, true
	}
	did, bdig, bsz, fok := oci_layer_stream_finish(&sw, allocator)
	if !fok {
		return "", "", 0, stats, false, false
	}
	return did, bdig, bsz, stats, true, true
}

@(private = "file")
apply_overlay_upper_dir_in_place :: proc(
	base: ^VFS_Tree,
	base_dir_id: u32,
	upper: ^VFS_Tree,
	upper_dir_id: u32,
	node_map: ^map[u32]u32,
	deferred_tag: u32 = 0,
) {
	udir := &upper.nodes[upper_dir_id]
	for ch in udir.children {
		unode := &upper.nodes[ch.node_id]
		switch unode.kind {
		case .Whiteout:
			vfs_unlink_child(base, base_dir_id, ch.name)

		case .Dir:
			child_base_id: u32
			have_dir := false
			if bidx := vfs_find_child_index(base, base_dir_id, ch.name); bidx >= 0 {
				existing_id := base.nodes[base_dir_id].children[bidx].node_id
				if base.nodes[existing_id].kind == .Dir {
					child_base_id = existing_id
					have_dir = true
					if unode.is_opaque {
						vfs_clear_dir_children(base, child_base_id)
					}
				} else {
					vfs_unlink_child(base, base_dir_id, ch.name)
				}
			}
			if !have_dir {
				child_base_id = vfs_alloc_node(base, VNode{
					kind      = .Dir,
					mode      = unode.mode & 0o7777,
					uid       = unode.uid,
					gid       = unode.gid,
					mtime     = unode.mtime,
					ref_count = 1,
					children  = make([dynamic]VChild, 0, len(unode.children), base.allocator),
				})
				vfs_append_child(base, base_dir_id, ch.name, child_base_id)
			} else {
				bn := &base.nodes[child_base_id]
				bn.mode = unode.mode & 0o7777
				bn.uid = unode.uid
				bn.gid = unode.gid
				bn.mtime = unode.mtime
			}
			apply_overlay_upper_dir_in_place(base, child_base_id, upper, ch.node_id, node_map, deferred_tag)

		case .File:
			vfs_unlink_child(base, base_dir_id, ch.name)
			if existing_bid, seen := node_map[ch.node_id]; seen {
				base.nodes[existing_bid].ref_count += 1
				vfs_append_child(base, base_dir_id, ch.name, existing_bid)
			} else {
				dcopy: []u8
				if upper.allocator == base.allocator {
					// Zero-copy move when allocators match (upper is immediately destroyed by caller).
					dcopy = unode.data
					unode.data = nil
				} else if len(unode.data) > 0 {
					dcopy = make([]u8, len(unode.data), base.allocator)
					copy(dcopy, unode.data)
				}
				// Only mark a file deferred if its payload wasn't already loaded (e.g. resolv.conf).
				node_dtag := deferred_tag if (deferred_tag > 0 && len(dcopy) == 0 && unode.deferred_size > 0) else u32(0)
				node_dsize := unode.deferred_size if node_dtag > 0 else u64(0)
				new_id := vfs_alloc_node(base, VNode{
					kind          = .File,
					mode          = unode.mode & 0o7777,
					uid           = unode.uid,
					gid           = unode.gid,
					mtime         = unode.mtime,
					ref_count     = 1,
					data          = dcopy,
					ext2_ino      = unode.ext2_ino if node_dtag > 0 else 0,
					deferred_tag  = node_dtag,
					deferred_size = node_dsize,
				})
				if unode.ref_count > 1 {
					node_map[ch.node_id] = new_id
				}
				vfs_append_child(base, base_dir_id, ch.name, new_id)
			}

		case .Symlink:
			vfs_unlink_child(base, base_dir_id, ch.name)
			if existing_bid, seen := node_map[ch.node_id]; seen {
				base.nodes[existing_bid].ref_count += 1
				vfs_append_child(base, base_dir_id, ch.name, existing_bid)
			} else {
				tcopy: string
				if upper.allocator == base.allocator {
					tcopy = unode.target
					unode.target = ""
				} else {
					tcopy = strings.clone(unode.target, base.allocator)
				}
				new_id := vfs_alloc_node(base, VNode{
					kind      = .Symlink,
					mode      = 0o777,
					uid       = unode.uid,
					gid       = unode.gid,
					mtime     = unode.mtime,
					ref_count = 1,
					target    = tcopy,
				})
				if unode.ref_count > 1 {
					node_map[ch.node_id] = new_id
				}
				vfs_append_child(base, base_dir_id, ch.name, new_id)
			}

		case .Free:
		}
	}
}

// Applies a (pruned) OverlayFS upperdir delta directly onto `base` in O(|upper|) time,
// preserving hardlinks, whiteouts, and opaque directories with zero decompression.
vfs_apply_overlay_upper :: proc(base: ^VFS_Tree, upper: ^VFS_Tree, allocator := context.allocator) {
	vfs_apply_overlay_upper_tagged(base, upper, 0, allocator)
}

vfs_apply_overlay_upper_tagged :: proc(base: ^VFS_Tree, upper: ^VFS_Tree, deferred_tag: u32, allocator := context.allocator) {
	node_map := make(map[u32]u32, 16, allocator)
	defer delete(node_map)
	apply_overlay_upper_dir_in_place(base, base.root_id, upper, upper.root_id, &node_map, deferred_tag)
}

@(private = "file")
hydrate_overlay_upper_dir :: proc(
	base: ^VFS_Tree,
	base_dir_id: u32,
	upper: ^VFS_Tree,
	upper_dir_id: u32,
	target_tag: u32,
) {
	udir := &upper.nodes[upper_dir_id]
	for ch in udir.children {
		bidx := vfs_find_child_index(base, base_dir_id, ch.name)
		if bidx < 0 {
			continue
		}
		bid := base.nodes[base_dir_id].children[bidx].node_id
		bnode := &base.nodes[bid]
		unode := &upper.nodes[ch.node_id]
		if unode.kind == .Dir && bnode.kind == .Dir {
			hydrate_overlay_upper_dir(base, bid, upper, ch.node_id, target_tag)
		} else if unode.kind == .File && bnode.kind == .File && bnode.deferred_tag == target_tag {
			if upper.allocator == base.allocator {
				bnode.data = unode.data
				unode.data = nil
			} else if len(unode.data) > 0 {
				dcopy := make([]u8, len(unode.data), base.allocator)
				copy(dcopy, unode.data)
				bnode.data = dcopy
			}
			bnode.deferred_tag = 0
			bnode.deferred_size = 0
		}
	}
}

// Moves file payloads from a fully-read OverlayFS upper tree into matching `deferred_tag`
// file nodes in `base` (on-demand hydration for `COPY --from` or fallback ext2 rebuilds).
vfs_hydrate_overlay_upper :: proc(base: ^VFS_Tree, upper: ^VFS_Tree, target_tag: u32) {
	if base == nil || upper == nil || target_tag == 0 {
		return
	}
	hydrate_overlay_upper_dir(base, base.root_id, upper, upper.root_id, target_tag)
}

// Deterministic pre-order tree comparator for relative `/`-delimited paths:
// parent directories precede children, and siblings are ordered lexicographically.
@(private)
path_less_tree_order :: proc(a, b: string) -> bool {
	ia, ib := 0, 0
	for ia < len(a) && ib < len(b) {
		sa := ia
		for sa < len(a) && a[sa] != '/' do sa += 1
		sb := ib
		for sb < len(b) && b[sb] != '/' do sb += 1
		sega := a[ia:sa]
		segb := b[ib:sb]
		if sega != segb {
			return sega < segb
		}
		ia = sa + 1 if sa < len(a) else len(a)
		ib = sb + 1 if sb < len(b) else len(b)
	}
	return len(a) < len(b)
}

// Streams only the explicitly tracked canonical changed paths from `tree` in deterministic
// OCI tree-walk order directly through tar -> CC_SHA256(diff_id) -> libz -> CC_SHA256(blob) -> disk.
// Avoids cloning or diff-walking unchanged parts of `tree` during COPY / ADD / WORKDIR.
stream_vfs_changed_paths_to_oci_file :: proc(
	tree: ^VFS_Tree,
	changed: ^map[string]bool,
	out_path: string,
	allocator := context.allocator,
	compress := true,
) -> (diff_id: string, blob_digest: string, blob_size: i64, has_changes: bool, ok: bool) {
	if changed == nil || len(changed) == 0 {
		return "", "", 0, false, true
	}

	paths := make([]string, len(changed), allocator)
	defer delete(paths, allocator)
	pi := 0
	for k in changed {
		paths[pi] = k
		pi += 1
	}
	slice.sort_by(paths, path_less_tree_order)

	sw: OCI_Layer_Stream_Writer
	if !oci_layer_stream_init_file(&sw, out_path, GZIP_DEFAULT_LEVEL, allocator, compress) {
		return "", "", 0, false, false
	}
	defer oci_layer_stream_destroy(&sw)

	parts_buf := make([dynamic]string, 0, 16, allocator)
	defer delete(parts_buf)

	for p in paths {
		clear(&parts_buf)
		rest := p
		for seg in strings.split_iterator(&rest, "/") {
			if len(seg) > 0 {
				append(&parts_buf, seg)
			}
		}
		nid, found := vfs_lookup_parts(tree, parts_buf[:], false)
		if !found {
			continue
		}
		n := &tree.nodes[nid]
		switch n.kind {
		case .File:
			tar_writer_add_file(&sw.tar, p, n.data, n.mode, n.uid, n.gid, n.mtime)
		case .Dir:
			tar_writer_add_dir(&sw.tar, p, n.mode, n.uid, n.gid, n.mtime)
		case .Symlink:
			tar_writer_add_symlink(&sw.tar, p, n.target, n.uid, n.gid, n.mtime)
		case .Whiteout, .Free:
		}
		if sw.io_failed || sw.tar.had_error {
			return "", "", 0, false, false
		}
	}

	if sw.uncompressed_size == 0 {
		return "", "", 0, false, true
	}
	did, bdig, bsz, fok := oci_layer_stream_finish(&sw, allocator)
	if !fok {
		return "", "", 0, false, false
	}
	return did, bdig, bsz, true, true
}
