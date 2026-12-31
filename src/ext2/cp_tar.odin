package ext2

import "core:fmt"
import "core:mem"
import "core:strings"

// Pure-Odin streaming tar writer/parser and VFS_Tree <-> tar helpers for `dokar cp`
// (supports both running-container streaming and stopped-container direct ext2 access).

// Writes the PAX (if needed) + ustar header for a regular file whose bytes will be
// streamed via `tar_writer_write_file_chunk` and terminated by `tar_writer_end_file`.
tar_writer_begin_file :: proc(
	w: ^Tar_Writer,
	raw_path: string,
	size: u64,
	mode: u16 = 0o644,
	uid: u16 = 0,
	gid: u16 = 0,
	mtime: u32 = 0,
) {
	path := strings.trim_left(raw_path, "/")
	if len(path) == 0 {
		return
	}
	need_pax := len(path) > 100 || size > 0o77777777777
	if need_pax {
		pax_buf := make([dynamic]u8, 0, 128, w.allocator)
		defer delete(pax_buf)
		if len(path) > 100 {
			append_pax_record(&pax_buf, "path", path)
		}
		if size > 0o77777777777 {
			sz_tmp: [32]u8
			sz_str := fmt.bprintf(sz_tmp[:], "%d", size)
			append_pax_record(&pax_buf, "size", sz_str)
		}
		write_raw_header(w, "PaxHeaders.0/entry", 0o644, 0, 0, u64(len(pax_buf)), 0, 'x', "")
		tar_writer_emit(w, pax_buf[:])
		rem := len(pax_buf) & 511
		if rem != 0 {
			zeros: [512]u8
			tar_writer_emit(w, zeros[:512 - rem])
		}
	}
	write_raw_header(w, path, mode, uid, gid, size, mtime, '0', "")
}

tar_writer_write_file_chunk :: proc(w: ^Tar_Writer, data: []u8) {
	tar_writer_emit(w, data)
}

tar_writer_end_file :: proc(w: ^Tar_Writer, total_size: u64) {
	rem := int(total_size & 511)
	if rem != 0 {
		zeros: [512]u8
		tar_writer_emit(w, zeros[:512 - rem])
	}
}

// Writes the standard 1024-byte EOF trailer to a sink-backed Tar_Writer.
tar_writer_finish_sink :: proc(w: ^Tar_Writer) -> bool {
	eof: [1024]u8
	tar_writer_emit(w, eof[:])
	return !w.had_error
}

// =============================================================================
// VFS_Tree Subtree -> Tar Export (for `dokar cp CONTAINER:SRC -`)
// =============================================================================

@(private = "file")
vfs_emit_tar_recursive :: proc(
	w: ^Tar_Writer,
	tree: ^VFS_Tree,
	node_id: u32,
	rel_path: string,
	emitted_files: ^map[u32]string,
	allocator: mem.Allocator,
) -> bool {
	if w.had_error {
		return false
	}
	n := &tree.nodes[node_id]
	switch n.kind {
	case .Whiteout, .Free:
		return true
	case .File:
		if first_path, seen := emitted_files[node_id]; seen {
			tar_writer_add_hardlink(w, rel_path, first_path)
			return !w.had_error
		}
		if n.ref_count > 1 {
			emitted_files[node_id] = strings.clone(rel_path, allocator)
		}
		tar_writer_add_file(w, rel_path, n.data, n.mode, n.uid, n.gid, n.mtime)
		return !w.had_error
	case .Symlink:
		tar_writer_add_symlink(w, rel_path, n.target, n.uid, n.gid, n.mtime)
		return !w.had_error
	case .Dir:
		if len(rel_path) > 0 {
			tar_writer_add_dir(w, rel_path, n.mode, n.uid, n.gid, n.mtime)
			if w.had_error {
				return false
			}
		}
		order := sorted_children_copy(n.children[:], allocator)
		defer delete(order, allocator)
		for ch in order {
			child_path := fmt.aprintf("%s/%s", rel_path, ch.name, allocator = allocator) if len(rel_path) > 0 else strings.clone(ch.name, allocator)
			ok := vfs_emit_tar_recursive(w, tree, ch.node_id, child_path, emitted_files, allocator)
			delete(child_path, allocator)
			if !ok {
				return false
			}
		}
		return true
	}
	return true
}

// Emits a single VFS node (file, symlink, or directory tree) into `w`.
// When `node` is a directory and `contents_only` is true, emits its children directly
// at the tar root (without a wrapping directory). Otherwise wraps under `entry_name`.
vfs_emit_node_to_tar :: proc(
	w: ^Tar_Writer,
	tree: ^VFS_Tree,
	node_id: u32,
	entry_name: string,
	contents_only: bool,
	allocator := context.allocator,
) -> bool {
	if int(node_id) >= len(tree.nodes) {
		return false
	}
	emitted_files := make(map[u32]string, 16, allocator)
	defer {
		for _, v in emitted_files {
			delete(v, allocator)
		}
		delete(emitted_files)
	}

	n := &tree.nodes[node_id]
	if n.kind == .Dir && contents_only {
		return vfs_emit_tar_recursive(w, tree, node_id, "", &emitted_files, allocator)
	}
	trimmed := strings.trim(entry_name, "/")
	if len(trimmed) == 0 {
		if n.kind == .Dir {
			return vfs_emit_tar_recursive(w, tree, node_id, "", &emitted_files, allocator)
		}
		return false
	}
	return vfs_emit_tar_recursive(w, tree, node_id, trimmed, &emitted_files, allocator)
}

// =============================================================================
// Tar Archive -> VFS_Tree Extraction (for `dokar cp - CONTAINER:DEST`)
// =============================================================================

// Extracts a tar (or gzip/zstd-compressed tar) archive directly into `dst_dir_parts`
// inside `tree`. Does NOT interpret OCI `.wh.*` whiteouts; preserves literal filenames.
vfs_extract_tar_bytes_into_dir :: proc(
	tree: ^VFS_Tree,
	dst_dir_parts: []string,
	archive_bytes: []u8,
	archive_owner: bool,
	allocator := context.allocator,
) -> bool {
	tar_data, _, dec_owned, dec_ok := decompress_layer_bytes(archive_bytes, allocator)
	if !dec_ok {
		return false
	}
	defer if dec_owned {
		delete(tar_data, allocator)
	}

	path_buf := make([dynamic]u8, 0, 256, allocator)
	defer delete(path_buf)
	rel_parts := make([dynamic]string, 0, 16, allocator)
	defer delete(rel_parts)
	full_parts := make([dynamic]string, 0, 24, allocator)
	defer delete(full_parts)

	tgt_buf := make([dynamic]u8, 0, 256, allocator)
	defer delete(tgt_buf)
	tgt_rel := make([dynamic]string, 0, 16, allocator)
	defer delete(tgt_rel)
	tgt_full := make([dynamic]string, 0, 24, allocator)
	defer delete(tgt_full)

	Deferred_Hardlink :: struct {
		path:   string,
		target: string,
	}
	hardlinks := make([dynamic]Deferred_Hardlink, 0, 8, allocator)
	defer {
		for hl in hardlinks {
			delete(hl.path, allocator)
			delete(hl.target, allocator)
		}
		delete(hardlinks)
	}

	cur := Tar_Cursor{tar_data = tar_data, allocator = allocator}
	defer tar_cursor_destroy(&cur)

	for {
		entry, more, ok := tar_cursor_next(&cur)
		if !ok {
			return false
		}
		if !more {
			break
		}

		norm := clean_oci_path(entry.path, &path_buf, &rel_parts)
		uid := entry.uid if archive_owner else u16(0)
		gid := entry.gid if archive_owner else u16(0)

		if len(rel_parts) == 0 {
			// Root "." directory entry — preserve existing destination dir metadata unless updating.
			continue
		}

		clear(&full_parts)
		append(&full_parts, ..dst_dir_parts)
		append(&full_parts, ..rel_parts[:])

		switch entry.typeflag {
		case '5':
			mode := entry.mode if entry.mode != 0 else u16(0o755)
			vfs_set_dir(tree, full_parts[:], mode, uid, gid, entry.mtime, entry.mtime_nsec)
		case '0', 0:
			vfs_set_file(tree, full_parts[:], entry.payload, entry.mode, uid, gid, entry.mtime, mtime_nsec = entry.mtime_nsec)
		case '2':
			vfs_set_symlink(tree, full_parts[:], entry.link_target, uid, gid, entry.mtime, entry.mtime_nsec)
		case '1':
			append(&hardlinks, Deferred_Hardlink{
				path   = strings.clone(norm, allocator),
				target = strings.clone(entry.link_target, allocator),
			})
		}
	}

	for hl in hardlinks {
		_ = clean_oci_path(hl.path, &path_buf, &rel_parts)
		_ = clean_oci_path(hl.target, &tgt_buf, &tgt_rel)
		if len(rel_parts) == 0 || len(tgt_rel) == 0 {
			continue
		}
		clear(&full_parts)
		append(&full_parts, ..dst_dir_parts)
		append(&full_parts, ..rel_parts[:])
		clear(&tgt_full)
		append(&tgt_full, ..dst_dir_parts)
		append(&tgt_full, ..tgt_rel[:])
		_ = vfs_set_hardlink(tree, full_parts[:], tgt_full[:])
	}

	return true
}

// =============================================================================
// O(1)-RAM Streaming Tar Parser (for `dokar cp` running-container live streams)
// =============================================================================

Tar_Stream_Callbacks :: struct {
	ctx:           rawptr,
	on_dir:        proc(ctx: rawptr, path: string, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool,
	on_symlink:    proc(ctx: rawptr, path: string, target: string, uid: u16, gid: u16, mtime: u32) -> bool,
	on_hardlink:   proc(ctx: rawptr, path: string, target: string) -> bool,
	on_file_begin: proc(ctx: rawptr, path: string, size: u64, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool,
	on_file_chunk: proc(ctx: rawptr, data: []u8) -> bool,
	on_file_end:   proc(ctx: rawptr) -> bool,
}

@(private = "file")
Tar_Stream_State :: enum u8 {
	Header,
	Meta_Data,
	File_Data,
	Skip_Pad,
	EOF,
	Failed,
}

@(private = "file")
TAR_STREAM_MAX_META :: 65536

Tar_Stream_Parser :: struct {
	state:        Tar_Stream_State,
	hdr:          [512]u8,
	hdr_pos:      int,
	meta_type:    u8,
	remaining:    u64,
	pad_bytes:    u64,
	meta_buf:     [dynamic]u8,
	pax:          Pax_Overrides,
	gnu_longname: string,
	gnu_longlink: string,
	name_buf:     [512]u8,
	cb:           Tar_Stream_Callbacks,
	allocator:    mem.Allocator,
}

tar_stream_init :: proc(p: ^Tar_Stream_Parser, cb: Tar_Stream_Callbacks, allocator := context.allocator) {
	p^ = Tar_Stream_Parser{
		state     = .Header,
		meta_buf  = make([dynamic]u8, 0, 256, allocator),
		cb        = cb,
		allocator = allocator,
	}
}

tar_stream_destroy :: proc(p: ^Tar_Stream_Parser) {
	delete(p.meta_buf)
	pax_overrides_clear(&p.pax, p.allocator)
	delete(p.gnu_longname, p.allocator)
	delete(p.gnu_longlink, p.allocator)
	p^ = {}
}

@(private = "file")
tar_stream_clear_overrides :: proc(p: ^Tar_Stream_Parser) {
	pax_overrides_clear(&p.pax, p.allocator)
	if len(p.gnu_longname) > 0 {
		delete(p.gnu_longname, p.allocator)
		p.gnu_longname = ""
	}
	if len(p.gnu_longlink) > 0 {
		delete(p.gnu_longlink, p.allocator)
		p.gnu_longlink = ""
	}
}

@(private = "file")
tar_stream_handle_header :: proc(p: ^Tar_Stream_Parser) -> bool {
	hdr := p.hdr[:]
	if is_zero_block(hdr) {
		p.state = .EOF
		return true
	}

	typeflag := hdr[156]
	size := parse_tar_octal(hdr[124:136])
	if p.pax.has_size && typeflag != 'x' && typeflag != 'g' && typeflag != 'L' && typeflag != 'K' {
		if p.pax.size < 0 {
			p.state = .Failed
			return false
		}
		size = u64(p.pax.size)
	}
	if size > u64(max(i64) - 512) {
		p.state = .Failed
		return false
	}
	pad := (512 - (size & 511)) & 511

	switch typeflag {
	case 'x', 'g', 'L', 'K':
		if size > TAR_STREAM_MAX_META {
			p.state = .Failed
			return false
		}
		clear(&p.meta_buf)
		p.meta_type = typeflag
		p.remaining = size
		p.pad_bytes = pad
		if size == 0 {
			p.state = .Skip_Pad if pad > 0 else .Header
		} else {
			p.state = .Meta_Data
		}
		return true
	}

	entry_path := ""
	if len(p.pax.path) > 0 {
		entry_path = p.pax.path
	} else if len(p.gnu_longname) > 0 {
		entry_path = p.gnu_longname
	} else {
		prefix := cstr_field(hdr[345:500])
		name := cstr_field(hdr[0:100])
		if len(prefix) > 0 {
			n := copy(p.name_buf[:], transmute([]u8)prefix)
			if n < len(p.name_buf) {
				p.name_buf[n] = '/'
				n += 1
			}
			n += copy(p.name_buf[n:], transmute([]u8)name)
			entry_path = string(p.name_buf[:n])
		} else {
			entry_path = name
		}
	}

	link_target := cstr_field(hdr[157:257])
	if len(p.pax.linkpath) > 0 {
		link_target = p.pax.linkpath
	} else if len(p.gnu_longlink) > 0 {
		link_target = p.gnu_longlink
	}

	mode := u16(parse_tar_octal(hdr[100:108]) & 0o7777)
	uid := u16(parse_tar_octal(hdr[108:116]) & 0xFFFF)
	gid := u16(parse_tar_octal(hdr[116:124]) & 0xFFFF)
	mtime := u32(parse_tar_octal(hdr[136:148]) & 0xFFFF_FFFF)

	if (typeflag == '0' || typeflag == 0) && size == 0 && strings.has_suffix(entry_path, "/") {
		typeflag = '5'
	}

	ok := true
	switch typeflag {
	case '5':
		if p.cb.on_dir != nil {
			ok = p.cb.on_dir(p.cb.ctx, entry_path, mode, uid, gid, mtime)
		}
		tar_stream_clear_overrides(p)
		if !ok {
			p.state = .Failed
			return false
		}
		p.remaining = size
		p.pad_bytes = pad
		if size > 0 {
			p.pad_bytes = size + pad
			p.state = .Skip_Pad
		} else {
			p.state = .Header
		}
	case '2':
		if p.cb.on_symlink != nil {
			ok = p.cb.on_symlink(p.cb.ctx, entry_path, link_target, uid, gid, mtime)
		}
		tar_stream_clear_overrides(p)
		if !ok {
			p.state = .Failed
			return false
		}
		p.pad_bytes = size + pad
		p.state = .Skip_Pad if p.pad_bytes > 0 else .Header
	case '1':
		if p.cb.on_hardlink != nil {
			ok = p.cb.on_hardlink(p.cb.ctx, entry_path, link_target)
		}
		tar_stream_clear_overrides(p)
		if !ok {
			p.state = .Failed
			return false
		}
		p.pad_bytes = size + pad
		p.state = .Skip_Pad if p.pad_bytes > 0 else .Header
	case '0', 0:
		if p.cb.on_file_begin != nil {
			ok = p.cb.on_file_begin(p.cb.ctx, entry_path, size, mode, uid, gid, mtime)
		}
		tar_stream_clear_overrides(p)
		if !ok {
			p.state = .Failed
			return false
		}
		if size == 0 {
			if p.cb.on_file_end != nil && !p.cb.on_file_end(p.cb.ctx) {
				p.state = .Failed
				return false
			}
			p.state = .Header
		} else {
			p.remaining = size
			p.pad_bytes = pad
			p.state = .File_Data
		}
	case:
		// Unknown/unsupported tar entry type (e.g., FIFO/char/block device): skip payload cleanly.
		tar_stream_clear_overrides(p)
		p.pad_bytes = size + pad
		p.state = .Skip_Pad if p.pad_bytes > 0 else .Header
	}
	return true
}

tar_stream_feed :: proc(p: ^Tar_Stream_Parser, data: []u8) -> bool {
	if p.state == .Failed {
		return false
	}
	pos := 0
	for pos < len(data) {
		switch p.state {
		case .EOF:
			// Ignore trailing zero EOF blocks cleanly.
			return true
		case .Failed:
			return false
		case .Header:
			need := 512 - p.hdr_pos
			take := min(need, len(data) - pos)
			copy(p.hdr[p.hdr_pos : p.hdr_pos + take], data[pos : pos + take])
			p.hdr_pos += take
			pos += take
			if p.hdr_pos == 512 {
				p.hdr_pos = 0
				if !tar_stream_handle_header(p) {
					return false
				}
			}
		case .Meta_Data:
			take := int(min(p.remaining, u64(len(data) - pos)))
			append(&p.meta_buf, ..data[pos : pos + take])
			pos += take
			p.remaining -= u64(take)
			if p.remaining == 0 {
				switch p.meta_type {
				case 'x':
					parse_pax_records(p.meta_buf[:], &p.pax, p.allocator)
				case 'L':
					delete(p.gnu_longname, p.allocator)
					p.gnu_longname = strings.clone(strings.trim_right(string(p.meta_buf[:]), "\x00"), p.allocator)
				case 'K':
					delete(p.gnu_longlink, p.allocator)
					p.gnu_longlink = strings.clone(strings.trim_right(string(p.meta_buf[:]), "\x00"), p.allocator)
				}
				clear(&p.meta_buf)
				p.state = .Skip_Pad if p.pad_bytes > 0 else .Header
			}
		case .File_Data:
			take := int(min(p.remaining, u64(len(data) - pos)))
			if take > 0 && p.cb.on_file_chunk != nil {
				if !p.cb.on_file_chunk(p.cb.ctx, data[pos : pos + take]) {
					p.state = .Failed
					return false
				}
			}
			pos += take
			p.remaining -= u64(take)
			if p.remaining == 0 {
				if p.cb.on_file_end != nil {
					if !p.cb.on_file_end(p.cb.ctx) {
						p.state = .Failed
						return false
					}
				}
				p.state = .Skip_Pad if p.pad_bytes > 0 else .Header
			}
		case .Skip_Pad:
			take := int(min(p.pad_bytes, u64(len(data) - pos)))
			pos += take
			p.pad_bytes -= u64(take)
			if p.pad_bytes == 0 {
				p.state = .Header
			}
		}
	}
	return true
}

tar_stream_finish :: proc(p: ^Tar_Stream_Parser) -> bool {
	if p.state == .EOF {
		return true
	}
	if p.state == .Header && p.hdr_pos == 0 {
		return true
	}
	return false
}
