package ext2

import "core:c"
import "core:encoding/endian"
import "core:mem"
import "core:strings"
import "core:sys/posix"

// Pure-Odin ext2/ext4-compat filesystem reader into VFS_Tree.
// Supports rev-0/rev-1 ext2 block maps (direct, single-, double-, and triple-indirect blocks),
// ext4 extent trees (EXT4_EXTENTS_FL), sparse file-backed pread with a block cache,
// OverlayFS S_IFCHR(0,0) whiteouts, and ext2/ext4 external + inline xattrs (trusted.overlay.opaque).

@(private = "file")
EXT4_EXTENTS_FL :: u32(0x0008_0000)

@(private = "file")
EXT4_EXTENT_MAGIC :: u16(0xF30A)

@(private = "file")
EXT4_MAX_EXTENT_DEPTH :: u16(5)

@(private = "file")
EXT2_XATTR_MAGIC :: u32(0xEA02_0000)

@(private = "file")
EXT2_XATTR_INDEX_TRUSTED :: u8(4)

@(private = "file")
READER_CACHE_SLOTS :: 64

// Default maximum bytes read into host RAM for a single ext2/ext4 inode (512 MiB).
DEFAULT_MAX_INODE_READ_BYTES :: u64(512 * 1024 * 1024)

@(private = "file")
Ext2_Reader :: struct {
	img:              []u8, // non-nil in memory mode; nil in pread file mode
	fd:               posix.FD,
	is_file_backed:   bool,
	file_size:        u64,
	block_size:       u32,
	blocks_per_group: u32,
	inodes_per_group: u32,
	total_inodes:     u32,
	total_blocks:     u32,
	inode_size:       u32,
	first_data_block: u32,
	num_groups:       u32,
	gdt_offset:       u64,
	desc_size:        u32,
	max_file_bytes:   u64,
	cache_tags:       [READER_CACHE_SLOTS]u32,
	cache_valid:      [READER_CACHE_SLOTS]bool,
	cache_buf:        []u8, // READER_CACHE_SLOTS * block_size (only allocated in file mode)
	allocator:        mem.Allocator,
}

@(private = "file")
Ext2_Inode_Raw :: struct {
	mode:       u16,
	uid:        u16,
	gid:        u16,
	mtime:      u32,
	mtime_nsec: u32,
	size:       u64,
	blocks:     u32,
	flags:      u32,
	file_acl:   u32,
	is_opaque:  bool,
	block_raw:  [60]u8,
}

@(private = "file")
pread_exact :: proc(fd: posix.FD, dst: []u8, offset: u64) -> bool {
	got := 0
	for got < len(dst) {
		rem := len(dst) - got
		n := posix.pread(fd, raw_data(dst[got:]), c.size_t(rem), posix.off_t(offset + u64(got)))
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
	return true
}

// Reads one filesystem block into the direct-mapped cache (file mode) or slices r.img (memory mode).
// Note: in file mode, the returned slice is valid only until the next cache fill; callers that recurse
// must copy into a local buffer via `reader_read_block_into`.
@(private = "file")
reader_read_block_cached :: proc(r: ^Ext2_Reader, blk: u32) -> (slice: []u8, ok: bool) {
	if blk == 0 || blk >= r.total_blocks {
		return nil, false
	}
	off := u64(blk) * u64(r.block_size)
	if off > r.file_size || u64(r.block_size) > r.file_size - off {
		return nil, false
	}
	end := off + u64(r.block_size)
	if !r.is_file_backed {
		return r.img[int(off):int(end)], true
	}
	slot := int(blk & (READER_CACHE_SLOTS - 1))
	slot_off := slot * int(r.block_size)
	slot_slice := r.cache_buf[slot_off : slot_off + int(r.block_size)]
	if r.cache_valid[slot] && r.cache_tags[slot] == blk {
		return slot_slice, true
	}
	if !pread_exact(r.fd, slot_slice, off) {
		return nil, false
	}
	r.cache_tags[slot] = blk
	r.cache_valid[slot] = true
	return slot_slice, true
}

@(private = "file")
reader_read_block_into :: proc(r: ^Ext2_Reader, blk: u32, dst: []u8) -> bool {
	if blk == 0 || blk >= r.total_blocks {
		return false
	}
	off := u64(blk) * u64(r.block_size)
	if off > r.file_size || u64(len(dst)) > r.file_size - off {
		return false
	}
	end := off + u64(len(dst))
	if !r.is_file_backed {
		copy(dst, r.img[int(off) : int(end)])
		return true
	}
	slot := int(blk & (READER_CACHE_SLOTS - 1))
	if r.cache_valid[slot] && r.cache_tags[slot] == blk && len(dst) <= int(r.block_size) {
		slot_off := slot * int(r.block_size)
		copy(dst, r.cache_buf[slot_off : slot_off + len(dst)])
		return true
	}
	return pread_exact(r.fd, dst, off)
}

// Reads an arbitrary byte range `[off, off+len(dst))` using the block cache (for GDT / inode table metadata).
@(private = "file")
reader_read_meta_bytes :: proc(r: ^Ext2_Reader, off: u64, dst: []u8) -> bool {
	if off > r.file_size || u64(len(dst)) > r.file_size - off {
		return false
	}
	if !r.is_file_backed {
		copy(dst, r.img[int(off) : int(off) + len(dst)])
		return true
	}
	pos := 0
	cur_off := off
	for pos < len(dst) {
		blk := u32(cur_off / u64(r.block_size))
		in_blk := int(cur_off % u64(r.block_size))
		chunk := min(len(dst) - pos, int(r.block_size) - in_blk)
		if blk == 0 {
			if !pread_exact(r.fd, dst[pos : pos + chunk], cur_off) {
				return false
			}
		} else {
			bs, bok := reader_read_block_cached(r, blk)
			if !bok {
				return false
			}
			copy(dst[pos : pos + chunk], bs[in_blk : in_blk + chunk])
		}
		pos += chunk
		cur_off += u64(chunk)
	}
	return true
}

// Parses ext2/ext4 xattr entries looking for `trusted.overlay.opaque == "y"`.
// `entries_region` begins at the first ext2_xattr_entry; `value_base` is the slice relative to
// which `e_value_offs` is measured (block start for external xattr blocks; entry_base for inline).
@(private = "file")
xattr_entries_has_overlay_opaque :: proc(entries_region: []u8, value_base: []u8) -> bool {
	pos := 0
	for pos + 4 <= len(entries_region) {
		term, _ := endian.get_u32(entries_region[pos : pos + 4], .Little)
		if term == 0 {
			break
		}
		if pos + 16 > len(entries_region) {
			break
		}
		name_len := int(entries_region[pos + 0])
		name_idx := entries_region[pos + 1]
		val_offs, _ := endian.get_u16(entries_region[pos + 2 : pos + 4], .Little)
		val_inum, _ := endian.get_u32(entries_region[pos + 4 : pos + 8], .Little)
		val_size, _ := endian.get_u32(entries_region[pos + 8 : pos + 12], .Little)
		if pos + 16 + name_len > len(entries_region) {
			break
		}
		if name_idx == EXT2_XATTR_INDEX_TRUSTED && val_inum == 0 && name_len == len("overlay.opaque") {
			name_str := string(entries_region[pos + 16 : pos + 16 + name_len])
			if name_str == "overlay.opaque" && val_size == 1 {
				voff := int(val_offs)
				if voff >= 0 && voff + 1 <= len(value_base) && value_base[voff] == 'y' {
					return true
				}
			}
		}
		stride := (16 + name_len + 3) & ~int(3)
		if stride <= 0 {
			break
		}
		pos += stride
	}
	return false
}

// Decodes Linux ext2/ext4 char/block device rdev stored in i_block[0] (16-bit old) or i_block[1] (32-bit new).
@(private = "file")
reader_decode_rdev :: proc(block_raw: []u8) -> (major: u32, minor: u32) {
	v0, _ := endian.get_u32(block_raw[0:4], .Little)
	if v0 != 0 {
		return (v0 >> 8) & 0xFF, v0 & 0xFF
	}
	v1, _ := endian.get_u32(block_raw[4:8], .Little)
	major = (v1 >> 8) & 0xFFF
	minor = (v1 & 0xFF) | ((v1 >> 12) & 0xFFF00)
	return major, minor
}

@(private = "file")
reader_read_inode :: proc(r: ^Ext2_Reader, ino: u32) -> (out: Ext2_Inode_Raw, ok: bool) {
	if ino == 0 || ino > r.total_inodes {
		return {}, false
	}
	group := (ino - 1) / r.inodes_per_group
	idx_in_group := (ino - 1) % r.inodes_per_group
	if group >= r.num_groups {
		return {}, false
	}

	gdesc_off := r.gdt_offset + u64(group) * u64(r.desc_size)
	gdesc_raw: [32]u8
	if !reader_read_meta_bytes(r, gdesc_off, gdesc_raw[:]) {
		return {}, false
	}
	itbl_blk, _ := endian.get_u32(gdesc_raw[8:12], .Little)
	if itbl_blk == 0 || itbl_blk >= r.total_blocks {
		return {}, false
	}
	ino_off := u64(itbl_blk) * u64(r.block_size) + u64(idx_in_group) * u64(r.inode_size)

	read_sz := int(min(r.inode_size, u32(512)))
	if read_sz < 128 {
		read_sz = 128
	}
	raw_buf: [512]u8
	raw := raw_buf[:read_sz]
	if !reader_read_meta_bytes(r, ino_off, raw) {
		return {}, false
	}

	out.mode, _ = endian.get_u16(raw[0:2], .Little)
	out.uid, _ = endian.get_u16(raw[2:4], .Little)
	size_lo, _ := endian.get_u32(raw[4:8], .Little)
	out.mtime, _ = endian.get_u32(raw[16:20], .Little)
	out.gid, _ = endian.get_u16(raw[24:26], .Little)
	out.blocks, _ = endian.get_u32(raw[28:32], .Little)
	out.flags, _ = endian.get_u32(raw[32:36], .Little)
	copy(out.block_raw[:], raw[40:100])
	out.file_acl, _ = endian.get_u32(raw[104:108], .Little)
	size_hi: u32 = 0
	if (out.mode & S_IFMT) == S_IFREG {
		size_hi, _ = endian.get_u32(raw[108:112], .Little)
	}
	out.size = (u64(size_hi) << 32) | u64(size_lo)

	// Decode ext4 extra nanosecond timestamp when inode is >= 256 bytes and i_extra_isize covers i_mtime_extra.
	if read_sz >= 140 {
		extra_isize, _ := endian.get_u16(raw[128:130], .Little)
		if int(extra_isize) >= 12 && 128 + int(extra_isize) <= read_sz {
			mtime_extra, _ := endian.get_u32(raw[136:140], .Little)
			_, out.mtime_nsec = ext4_decode_extra_time(out.mtime, mtime_extra)
		}
	}

	// For directories, check inline and external xattrs for `trusted.overlay.opaque == "y"`.
	if (out.mode & S_IFMT) == S_IFDIR {
		if read_sz > 132 {
			extra_isize, _ := endian.get_u16(raw[128:130], .Little)
			inline_start := 128 + int(extra_isize)
			if inline_start + 4 <= read_sz {
				imagic, _ := endian.get_u32(raw[inline_start : inline_start + 4], .Little)
				if imagic == EXT2_XATTR_MAGIC && inline_start + 4 < read_sz {
					entry_base := raw[inline_start + 4 : read_sz]
					out.is_opaque = xattr_entries_has_overlay_opaque(entry_base, entry_base)
				}
			}
		}
		if !out.is_opaque && out.file_acl != 0 && out.file_acl < r.total_blocks {
			if xblk, xok := reader_read_block_cached(r, out.file_acl); xok && len(xblk) >= 32 {
				xmagic, _ := endian.get_u32(xblk[0:4], .Little)
				if xmagic == EXT2_XATTR_MAGIC {
					out.is_opaque = xattr_entries_has_overlay_opaque(xblk[32:], xblk)
				}
			}
		}
	}
	return out, true
}

@(private = "file")
reader_read_extent_node :: proc(r: ^Ext2_Reader, node_bytes: []u8, out: []u8, expected_depth: int = -1) -> bool {
	if len(node_bytes) < 12 {
		return false
	}
	magic, _ := endian.get_u16(node_bytes[0:2], .Little)
	if magic != EXT4_EXTENT_MAGIC {
		return false
	}
	entries, _ := endian.get_u16(node_bytes[2:4], .Little)
	depth, _ := endian.get_u16(node_bytes[6:8], .Little)
	if depth > EXT4_MAX_EXTENT_DEPTH {
		return false
	}
	if expected_depth >= 0 && int(depth) != expected_depth {
		return false
	}

	if depth == 0 {
		for i in 0 ..< int(entries) {
			off := 12 + i * 12
			if off + 12 > len(node_bytes) {
				break
			}
			ee_block, _ := endian.get_u32(node_bytes[off : off + 4], .Little)
			ee_len_raw, _ := endian.get_u16(node_bytes[off + 4 : off + 6], .Little)
			ee_start_hi, _ := endian.get_u16(node_bytes[off + 6 : off + 8], .Little)
			ee_start_lo, _ := endian.get_u32(node_bytes[off + 8 : off + 12], .Little)
			// Uninitialized extents have ee_len > 32768 (zero-filled).
			if ee_len_raw > 32768 {
				continue
			}
			phys_start := (u64(ee_start_hi) << 32) | u64(ee_start_lo)
			for b in u64(0) ..< u64(ee_len_raw) {
				logical_blk := u64(ee_block) + b
				if logical_blk > u64(len(out)) / u64(r.block_size) {
					break
				}
				logical_off := logical_blk * u64(r.block_size)
				if logical_off >= u64(len(out)) {
					break
				}
				phys_blk := phys_start + b
				if phys_blk == 0 || phys_blk >= u64(r.total_blocks) {
					return false
				}
				to_copy := min(int(r.block_size), len(out) - int(logical_off))
				if !reader_read_block_into(r, u32(phys_blk), out[int(logical_off) : int(logical_off) + to_copy]) {
					return false
				}
			}
		}
		return true
	}

	for i in 0 ..< int(entries) {
		off := 12 + i * 12
		if off + 12 > len(node_bytes) {
			break
		}
		ei_leaf_lo, _ := endian.get_u32(node_bytes[off + 4 : off + 8], .Little)
		ei_leaf_hi, _ := endian.get_u16(node_bytes[off + 8 : off + 10], .Little)
		leaf_blk := (u64(ei_leaf_hi) << 32) | u64(ei_leaf_lo)
		if leaf_blk == 0 || leaf_blk >= u64(r.total_blocks) {
			return false
		}
		next_depth := int(depth) - 1
		if !r.is_file_backed {
			blk_slice, bok := reader_read_block_cached(r, u32(leaf_blk))
			if !bok {
				return false
			}
			if !reader_read_extent_node(r, blk_slice, out, next_depth) {
				return false
			}
		} else {
			blk_copy := make([]u8, int(r.block_size), r.allocator)
			if !reader_read_block_into(r, u32(leaf_blk), blk_copy) {
				delete(blk_copy, r.allocator)
				return false
			}
			ok := reader_read_extent_node(r, blk_copy, out, next_depth)
			delete(blk_copy, r.allocator)
			if !ok {
				return false
			}
		}
	}
	return true
}

@(private = "file")
reader_copy_indirect_block :: proc(
	r: ^Ext2_Reader,
	ind_blk: u32,
	level: int,
	logical_blk: ^u64,
	out: []u8,
) -> bool {
	ptrs_per_blk := u64(r.block_size / 4)
	span: u64 = 1
	for _ in 0 ..< level {
		span *= ptrs_per_blk
	}
	if ind_blk == 0 {
		logical_blk^ += span
		return true
	}
	blk_data: []u8
	owned_blk := false
	if !r.is_file_backed {
		bok: bool
		blk_data, bok = reader_read_block_cached(r, ind_blk)
		if !bok {
			return false
		}
	} else {
		blk_data = make([]u8, int(r.block_size), r.allocator)
		owned_blk = true
		if !reader_read_block_into(r, ind_blk, blk_data) {
			delete(blk_data, r.allocator)
			return false
		}
	}
	defer if owned_blk {
		delete(blk_data, r.allocator)
	}

	for i in u64(0) ..< ptrs_per_blk {
		if logical_blk^ * u64(r.block_size) >= u64(len(out)) {
			break
		}
		ptr, _ := endian.get_u32(blk_data[int(i * 4) : int(i * 4 + 4)], .Little)
		if level == 1 {
			if ptr != 0 {
				dst_off := int(logical_blk^ * u64(r.block_size))
				to_copy := min(int(r.block_size), len(out) - dst_off)
				if !reader_read_block_into(r, ptr, out[dst_off : dst_off + to_copy]) {
					return false
				}
			}
			logical_blk^ += 1
		} else {
			if !reader_copy_indirect_block(r, ptr, level - 1, logical_blk, out) {
				return false
			}
		}
	}
	return true
}

@(private = "file")
reader_read_inode_data :: proc(r: ^Ext2_Reader, ino: ^Ext2_Inode_Raw, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	if ino.size == 0 {
		return nil, true
	}
	if ino.size > r.file_size || ino.size > r.max_file_bytes || ino.size > u64(max(int)) {
		return nil, false
	}
	out := make([]u8, int(ino.size), allocator)
	defer if !ok {
		delete(out, allocator)
	}

	if (ino.flags & EXT4_EXTENTS_FL) != 0 {
		if !reader_read_extent_node(r, ino.block_raw[:], out, -1) {
			return nil, false
		}
		return out, true
	}

	logical_blk: u64 = 0
	for i in 0 ..< 12 {
		if logical_blk * u64(r.block_size) >= ino.size {
			break
		}
		ptr, _ := endian.get_u32(ino.block_raw[i * 4 : i * 4 + 4], .Little)
		if ptr != 0 {
			dst_off := int(logical_blk * u64(r.block_size))
			to_copy := min(int(r.block_size), len(out) - dst_off)
			if !reader_read_block_into(r, ptr, out[dst_off : dst_off + to_copy]) {
				return nil, false
			}
		}
		logical_blk += 1
	}

	if logical_blk * u64(r.block_size) < ino.size {
		s_ind, _ := endian.get_u32(ino.block_raw[12 * 4 : 13 * 4], .Little)
		if !reader_copy_indirect_block(r, s_ind, 1, &logical_blk, out) {
			return nil, false
		}
	}
	if logical_blk * u64(r.block_size) < ino.size {
		d_ind, _ := endian.get_u32(ino.block_raw[13 * 4 : 14 * 4], .Little)
		if !reader_copy_indirect_block(r, d_ind, 2, &logical_blk, out) {
			return nil, false
		}
	}
	if logical_blk * u64(r.block_size) < ino.size {
		t_ind, _ := endian.get_u32(ino.block_raw[14 * 4 : 15 * 4], .Little)
		if !reader_copy_indirect_block(r, t_ind, 3, &logical_blk, out) {
			return nil, false
		}
	}
	return out, true
}

@(private = "file")
reader_walk_dir :: proc(
	r: ^Ext2_Reader,
	tree: ^VFS_Tree,
	dir_ino: u32,
	dir_vnode_id: u32,
	ino_map: ^map[u32]u32,
	depth: int,
	skip_file_data := false,
	deferred_tag := u32(0),
) -> bool {
	if depth > 128 {
		return false
	}
	raw_dir, rok := reader_read_inode(r, dir_ino)
	if !rok || (raw_dir.mode & S_IFMT) != S_IFDIR {
		return false
	}

	dir_bytes, dok := reader_read_inode_data(r, &raw_dir, r.allocator)
	if !dok {
		return false
	}
	defer delete(dir_bytes, r.allocator)

	pos := 0
	for pos + 8 <= len(dir_bytes) {
		ent_ino, _ := endian.get_u32(dir_bytes[pos : pos + 4], .Little)
		rec_len, _ := endian.get_u16(dir_bytes[pos + 4 : pos + 6], .Little)
		name_len := int(dir_bytes[pos + 6])
		if rec_len < 8 || pos + int(rec_len) > len(dir_bytes) {
			break
		}
		if ent_ino == 0 || name_len == 0 || pos + 8 + name_len > len(dir_bytes) {
			pos += int(rec_len)
			continue
		}
		if 8 + name_len > int(rec_len) {
			return false
		}
		name := string(dir_bytes[pos + 8 : pos + 8 + name_len])
		pos += int(rec_len)

		if name == "." || name == ".." {
			continue
		}
		for i in 0 ..< len(name) {
			if name[i] == '/' || name[i] == 0 {
				return false
			}
		}
		// Skip ext2/ext4 auto-generated lost+found at root.
		if dir_ino == EXT2_ROOT_INO && name == "lost+found" {
			continue
		}

		// Hardlink deduplication for non-directories.
		if existing_vid, seen := ino_map[ent_ino]; seen {
			if tree.nodes[existing_vid].kind != .Dir {
				tree.nodes[existing_vid].ref_count += 1
				vfs_append_child(tree, dir_vnode_id, name, existing_vid)
				continue
			}
		}

		child_raw, cok := reader_read_inode(r, ent_ino)
		if !cok {
			return false
		}

		ft := child_raw.mode & S_IFMT
		switch ft {
		case S_IFDIR:
			if _, seen_dir := ino_map[ent_ino]; seen_dir {
				continue
			}
			vid := vfs_alloc_node(tree, VNode{
				kind       = .Dir,
				mode       = child_raw.mode & 0o7777,
				uid        = child_raw.uid,
				gid        = child_raw.gid,
				mtime      = child_raw.mtime,
				mtime_nsec = child_raw.mtime_nsec,
				is_opaque  = child_raw.is_opaque,
				ref_count  = 1,
				children   = make([dynamic]VChild, 0, 8, tree.allocator),
			})
			ino_map[ent_ino] = vid
			vfs_append_child(tree, dir_vnode_id, name, vid)
			if !reader_walk_dir(r, tree, ent_ino, vid, ino_map, depth + 1, skip_file_data, deferred_tag) {
				return false
			}

		case S_IFREG:
			fdata: []u8 = nil
			dsize: u64 = 0
			dtag: u32 = 0
			keep_inline := (name == "resolv.conf" && child_raw.size <= 512) ||
				((name == "passwd" || name == "group") && child_raw.size <= 64 * 1024)
			if skip_file_data && !keep_inline {
				dsize = child_raw.size
				if child_raw.size > 0 {
					dtag = deferred_tag
				}
			} else {
				fok: bool
				fdata, fok = reader_read_inode_data(r, &child_raw, tree.allocator)
				if !fok {
					return false
				}
			}
			vid := vfs_alloc_node(tree, VNode{
				kind          = .File,
				mode          = child_raw.mode & 0o7777,
				uid           = child_raw.uid,
				gid           = child_raw.gid,
				mtime         = child_raw.mtime,
				mtime_nsec    = child_raw.mtime_nsec,
				ref_count     = 1,
				data          = fdata,
				ext2_ino      = ent_ino if (skip_file_data && !keep_inline && child_raw.size > 0) else 0,
				deferred_tag  = dtag,
				deferred_size = dsize,
			})
			ino_map[ent_ino] = vid
			vfs_append_child(tree, dir_vnode_id, name, vid)

		case S_IFLNK:
			target_str: string
			if child_raw.size <= len(child_raw.block_raw) && child_raw.blocks == 0 {
				target_str = strings.clone(string(child_raw.block_raw[:int(child_raw.size)]), tree.allocator)
			} else {
				ldata, lok := reader_read_inode_data(r, &child_raw, tree.allocator)
				if !lok {
					return false
				}
				target_str = string(ldata)
			}
			vid := vfs_alloc_node(tree, VNode{
				kind       = .Symlink,
				mode       = 0o777,
				uid        = child_raw.uid,
				gid        = child_raw.gid,
				mtime      = child_raw.mtime,
				mtime_nsec = child_raw.mtime_nsec,
				ref_count  = 1,
				target     = target_str,
			})
			ino_map[ent_ino] = vid
			vfs_append_child(tree, dir_vnode_id, name, vid)

		case S_IFCHR:
			major, minor := reader_decode_rdev(child_raw.block_raw[:])
			if major == 0 && minor == 0 {
				// Linux OverlayFS whiteout marker (char device 0/0).
				vid := vfs_alloc_node(tree, VNode{
					kind      = .Whiteout,
					ref_count = 1,
				})
				vfs_append_child(tree, dir_vnode_id, name, vid)
			}

		case:
			// Ignore non-whiteout character/block devices, sockets, FIFOs.
		}
	}
	return true
}

// Resolves a relative directory path (e.g. "upper" or "/upper/sub") to its ext2 inode number.
@(private = "file")
reader_lookup_dir_ino :: proc(r: ^Ext2_Reader, subpath: string) -> (ino: u32, ok: bool) {
	cur_ino := EXT2_ROOT_INO
	rest := strings.trim(subpath, "/")
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		seg := rest
		if slash >= 0 {
			seg = rest[:slash]
			rest = rest[slash + 1:]
		} else {
			rest = ""
		}
		if len(seg) == 0 || seg == "." {
			continue
		}
		raw_dir, rok := reader_read_inode(r, cur_ino)
		if !rok || (raw_dir.mode & S_IFMT) != S_IFDIR {
			return 0, false
		}
		dir_bytes, dok := reader_read_inode_data(r, &raw_dir, r.allocator)
		if !dok {
			return 0, false
		}
		found_next: u32 = 0
		pos := 0
		for pos + 8 <= len(dir_bytes) {
			ent_ino, _ := endian.get_u32(dir_bytes[pos : pos + 4], .Little)
			rec_len, _ := endian.get_u16(dir_bytes[pos + 4 : pos + 6], .Little)
			name_len := int(dir_bytes[pos + 6])
			if rec_len < 8 || pos + int(rec_len) > len(dir_bytes) {
				break
			}
			if ent_ino != 0 && name_len > 0 && pos + 8 + name_len <= len(dir_bytes) {
				if string(dir_bytes[pos + 8 : pos + 8 + name_len]) == seg {
					found_next = ent_ino
					break
				}
			}
			pos += int(rec_len)
		}
		delete(dir_bytes, r.allocator)
		if found_next == 0 {
			return 0, false
		}
		cur_ino = found_next
	}
	return cur_ino, true
}

@(private = "file")
reader_parse_superblock :: proc(
	sb: []u8,
	file_size: u64,
	img: []u8,
	fd: posix.FD,
	is_file_backed: bool,
	allocator: mem.Allocator,
	max_file_bytes: u64 = DEFAULT_MAX_INODE_READ_BYTES,
) -> (reader: Ext2_Reader, ok: bool) {
	if len(sb) < 1024 || file_size < 2048 {
		return {}, false
	}
	magic, _ := endian.get_u16(sb[56:58], .Little)
	if magic != EXT2_MAGIC {
		return {}, false
	}

	total_inodes, _ := endian.get_u32(sb[0:4], .Little)
	total_blocks, _ := endian.get_u32(sb[4:8], .Little)
	first_data_block, _ := endian.get_u32(sb[20:24], .Little)
	log_block_size, _ := endian.get_u32(sb[24:28], .Little)
	if log_block_size > 6 {
		return {}, false
	}
	block_size := u32(1024) << log_block_size
	blocks_per_group, _ := endian.get_u32(sb[32:36], .Little)
	inodes_per_group, _ := endian.get_u32(sb[40:44], .Little)
	rev_level, _ := endian.get_u32(sb[76:80], .Little)
	inode_size := u32(128)
	if rev_level >= 1 {
		sz, _ := endian.get_u16(sb[88:90], .Little)
		inode_size = u32(sz)
	}
	if inode_size < 128 || inode_size > block_size || (inode_size & (inode_size - 1)) != 0 {
		return {}, false
	}
	if blocks_per_group == 0 || inodes_per_group == 0 || total_blocks == 0 || total_inodes == 0 {
		return {}, false
	}
	if first_data_block >= total_blocks {
		return {}, false
	}
	num_groups_u64 := (u64(total_blocks - first_data_block) + u64(blocks_per_group) - 1) / u64(blocks_per_group)
	if num_groups_u64 == 0 || num_groups_u64 > u64(max(u32)) {
		return {}, false
	}
	num_groups := u32(num_groups_u64)

	gdt_blk := u64(first_data_block) + 1
	gdt_offset := gdt_blk * u64(block_size)
	if gdt_offset >= file_size {
		return {}, false
	}
	desc_size := u32(32)
	incompat_feat, _ := endian.get_u32(sb[96:100], .Little)
	if (incompat_feat & 0x80) != 0 { // EXT4_FEATURE_INCOMPAT_64BIT
		ds, _ := endian.get_u16(sb[254:256], .Little)
		if ds >= 32 {
			desc_size = u32(ds)
		}
	}
	if desc_size < 32 || desc_size > block_size || (desc_size & (desc_size - 1)) != 0 {
		return {}, false
	}
	if u64(num_groups) * u64(desc_size) > file_size - gdt_offset {
		return {}, false
	}

	reader = Ext2_Reader{
		img              = img,
		fd               = fd,
		is_file_backed   = is_file_backed,
		file_size        = file_size,
		block_size       = block_size,
		blocks_per_group = blocks_per_group,
		inodes_per_group = inodes_per_group,
		total_inodes     = total_inodes,
		total_blocks     = total_blocks,
		inode_size       = inode_size,
		first_data_block = first_data_block,
		num_groups       = num_groups,
		gdt_offset       = gdt_offset,
		desc_size        = desc_size,
		max_file_bytes   = max_file_bytes,
		allocator        = allocator,
	}
	if is_file_backed {
		reader.cache_buf = make([]u8, READER_CACHE_SLOTS * int(block_size), allocator)
	}
	return reader, true
}

@(private = "file")
reader_extract_subpath :: proc(reader: ^Ext2_Reader, subpath: string, allocator: mem.Allocator, skip_file_data := false, deferred_tag := u32(0)) -> (tree: VFS_Tree, ok: bool) {
	start_ino := EXT2_ROOT_INO
	if len(strings.trim(subpath, "/")) > 0 {
		var_ino, lok := reader_lookup_dir_ino(reader, subpath)
		if !lok {
			return {}, false
		}
		start_ino = var_ino
	}

	root_raw, rok := reader_read_inode(reader, start_ino)
	if !rok || (root_raw.mode & S_IFMT) != S_IFDIR {
		return {}, false
	}

	res: VFS_Tree
	vfs_init(&res, allocator)
	defer if !ok {
		vfs_destroy(&res)
	}

	root_node := &res.nodes[res.root_id]
	root_node.mode = root_raw.mode & 0o7777
	root_node.uid = root_raw.uid
	root_node.gid = root_raw.gid
	root_node.mtime = root_raw.mtime
	root_node.mtime_nsec = root_raw.mtime_nsec
	root_node.is_opaque = root_raw.is_opaque

	ino_map := make(map[u32]u32, 128, allocator)
	defer delete(ino_map)
	ino_map[start_ino] = res.root_id

	if !reader_walk_dir(reader, &res, start_ino, res.root_id, &ino_map, 0, skip_file_data, deferred_tag) {
		return {}, false
	}

	return res, true
}

// Reads a complete ext2 (or ext4-compat) disk image from memory into a VFS_Tree.
read_ext2_to_vfs :: proc(
	img: []u8,
	allocator := context.allocator,
	max_file_bytes := DEFAULT_MAX_INODE_READ_BYTES,
) -> (tree: VFS_Tree, ok: bool) {
	return read_ext2_subpath_bytes_to_vfs(img, "", allocator, max_file_bytes)
}

// Reads a directory subtree (e.g. "upper") from an in-memory ext2/ext4 image into a VFS_Tree.
read_ext2_subpath_bytes_to_vfs :: proc(
	img: []u8,
	subpath: string,
	allocator := context.allocator,
	max_file_bytes := DEFAULT_MAX_INODE_READ_BYTES,
) -> (tree: VFS_Tree, ok: bool) {
	if len(img) < 2048 {
		return {}, false
	}
	reader, rok := reader_parse_superblock(img[1024:2048], u64(len(img)), img, -1, false, allocator, max_file_bytes)
	if !rok {
		return {}, false
	}
	return reader_extract_subpath(&reader, subpath, allocator)
}

// Reads a complete ext2/ext4 disk image from `path` using sparse pread (never loads whole file into RAM).
read_ext2_file_to_vfs :: proc(
	path: string,
	allocator := context.allocator,
	max_file_bytes := DEFAULT_MAX_INODE_READ_BYTES,
) -> (tree: VFS_Tree, ok: bool) {
	return read_ext2_subpath_to_vfs(path, "", allocator, false, 0, max_file_bytes)
}

// Reads only `subpath` (e.g. "upper" for OverlayFS upperdir) from an ext2/ext4 image on disk
// using sparse pread with a small block cache — never reads untouched blocks or loads the full image.
read_ext2_subpath_to_vfs :: proc(
	path: string,
	subpath: string,
	allocator := context.allocator,
	skip_file_data := false,
	deferred_tag := u32(0),
	max_file_bytes := DEFAULT_MAX_INODE_READ_BYTES,
) -> (tree: VFS_Tree, ok: bool) {
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return {}, false
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_size < 2048 {
		return {}, false
	}

	// Fast zero-syscall path: map the sparse ext2 file read-only via mmap(PROT_READ, MAP_PRIVATE).
	// Untouched APFS sparse holes are never faulted (0 RAM, 0 I/O), and all block/inode reads
	// avoid per-block pread syscall overhead. Falls back to sparse pread if mmap fails.
	mapped_ptr := posix.mmap(nil, c.size_t(st.st_size), {.READ}, {.PRIVATE}, fd, 0)
	if mapped_ptr != nil && mapped_ptr != posix.MAP_FAILED {
		defer _ = posix.munmap(mapped_ptr, c.size_t(st.st_size))
		mapped := ([^]u8)(mapped_ptr)[:int(st.st_size)]
		reader, rok := reader_parse_superblock(mapped[1024:2048], u64(st.st_size), mapped, -1, false, allocator, max_file_bytes)
		if !rok {
			return {}, false
		}
		return reader_extract_subpath(&reader, subpath, allocator, skip_file_data, deferred_tag)
	}

	sb: [1024]u8
	if !pread_exact(fd, sb[:], 1024) {
		return {}, false
	}

	reader, rok := reader_parse_superblock(sb[:], u64(st.st_size), nil, fd, true, allocator, max_file_bytes)
	if !rok {
		return {}, false
	}
	defer delete(reader.cache_buf, allocator)

	return reader_extract_subpath(&reader, subpath, allocator, skip_file_data, deferred_tag)
}

@(private = "file")
reader_hydrate_node :: proc(r: ^Ext2_Reader, tree: ^VFS_Tree, nid: u32, target_tag: u32) -> bool {
	if int(nid) >= len(tree.nodes) {
		return true
	}
	n := &tree.nodes[nid]
	if n.kind != .File || n.deferred_tag != target_tag {
		return true
	}
	if n.ext2_ino == 0 {
		return false
	}
	raw, rok := reader_read_inode(r, n.ext2_ino)
	if !rok || (raw.mode & S_IFMT) != S_IFREG {
		return false
	}
	fdata, fok := reader_read_inode_data(r, &raw, tree.allocator)
	if !fok {
		return false
	}
	if len(n.data) > 0 {
		delete(n.data, tree.allocator)
	}
	n.data = fdata
	n.deferred_tag = 0
	n.deferred_size = 0
	n.ext2_ino = 0
	return true
}

// Directly hydrates deferred regular-file payloads in `tree` from `ext2_path` using their
// recorded `ext2_ino` without constructing an intermediate VFS_Tree or walking directories.
// When `node_ids` is non-empty, only those specific VNode IDs are hydrated; when nil/empty,
// every node in `tree` matching `target_tag` is hydrated.
vfs_hydrate_nodes_from_ext2 :: proc(
	tree: ^VFS_Tree,
	ext2_path: string,
	target_tag: u32,
	node_ids: []u32 = nil,
	allocator := context.allocator,
	max_file_bytes := DEFAULT_MAX_INODE_READ_BYTES,
) -> bool {
	if tree == nil || target_tag == 0 || len(ext2_path) == 0 {
		return false
	}
	cpath := strings.clone_to_cstring(ext2_path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_size < 2048 {
		return false
	}

	mapped_ptr := posix.mmap(nil, c.size_t(st.st_size), {.READ}, {.PRIVATE}, fd, 0)
	if mapped_ptr != nil && mapped_ptr != posix.MAP_FAILED {
		defer _ = posix.munmap(mapped_ptr, c.size_t(st.st_size))
		mapped := ([^]u8)(mapped_ptr)[:int(st.st_size)]
		reader, rok := reader_parse_superblock(mapped[1024:2048], u64(st.st_size), mapped, -1, false, allocator, max_file_bytes)
		if !rok {
			return false
		}
		if len(node_ids) > 0 {
			for nid in node_ids {
				if !reader_hydrate_node(&reader, tree, nid, target_tag) {
					return false
				}
			}
		} else {
			for nid in u32(0) ..< u32(len(tree.nodes)) {
				if !reader_hydrate_node(&reader, tree, nid, target_tag) {
					return false
				}
			}
		}
		return true
	}

	sb: [1024]u8
	if !pread_exact(fd, sb[:], 1024) {
		return false
	}
	reader, rok := reader_parse_superblock(sb[:], u64(st.st_size), nil, fd, true, allocator, max_file_bytes)
	if !rok {
		return false
	}
	defer delete(reader.cache_buf, allocator)

	if len(node_ids) > 0 {
		for nid in node_ids {
			if !reader_hydrate_node(&reader, tree, nid, target_tag) {
				return false
			}
		}
	} else {
		for nid in u32(0) ..< u32(len(tree.nodes)) {
			if !reader_hydrate_node(&reader, tree, nid, target_tag) {
				return false
			}
		}
	}
	return true
}
