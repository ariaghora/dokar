package ext2

import "core:encoding/endian"
import "core:mem"
import "core:strings"

// Pure-Odin ext2/ext4-compat filesystem reader into VFS_Tree.
// Supports rev-0/rev-1 ext2 block maps (direct, single-, double-, and triple-indirect blocks)
// as well as ext4 extent trees (EXT4_EXTENTS_FL) in case Linux's ext4 driver writes extents.

@(private = "file")
EXT4_EXTENTS_FL :: u32(0x0008_0000)

@(private = "file")
EXT4_EXTENT_MAGIC :: u16(0xF30A)

@(private = "file")
Ext2_Reader :: struct {
	img:              []u8,
	block_size:       u32,
	blocks_per_group: u32,
	inodes_per_group: u32,
	total_inodes:     u32,
	total_blocks:     u32,
	inode_size:       u32,
	first_data_block: u32,
	num_groups:       u32,
	gdt_offset:       int,
	desc_size:        u32,
	allocator:        mem.Allocator,
}

@(private = "file")
Ext2_Inode_Raw :: struct {
	mode:      u16,
	uid:       u16,
	gid:       u16,
	mtime:     u32,
	size:      u64,
	blocks:    u32,
	flags:     u32,
	block_raw: [60]u8,
}

@(private = "file")
reader_read_block :: proc(r: ^Ext2_Reader, blk: u32) -> (slice: []u8, ok: bool) {
	if blk == 0 || blk >= r.total_blocks {
		return nil, false
	}
	off := u64(blk) * u64(r.block_size)
	end := off + u64(r.block_size)
	if end > u64(len(r.img)) {
		return nil, false
	}
	return r.img[int(off):int(end)], true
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

	gdesc_off := r.gdt_offset + int(group) * int(r.desc_size)
	if gdesc_off + 32 > len(r.img) {
		return {}, false
	}
	itbl_blk, _ := endian.get_u32(r.img[gdesc_off + 8 : gdesc_off + 12], .Little)
	ino_off := u64(itbl_blk) * u64(r.block_size) + u64(idx_in_group) * u64(r.inode_size)
	if ino_off + 128 > u64(len(r.img)) {
		return {}, false
	}
	raw := r.img[int(ino_off) : int(ino_off) + 128]

	out.mode, _ = endian.get_u16(raw[0:2], .Little)
	out.uid, _ = endian.get_u16(raw[2:4], .Little)
	size_lo, _ := endian.get_u32(raw[4:8], .Little)
	out.mtime, _ = endian.get_u32(raw[16:20], .Little)
	out.gid, _ = endian.get_u16(raw[24:26], .Little)
	out.blocks, _ = endian.get_u32(raw[28:32], .Little)
	out.flags, _ = endian.get_u32(raw[32:36], .Little)
	copy(out.block_raw[:], raw[40:100])
	size_hi: u32 = 0
	if (out.mode & S_IFMT) == S_IFREG {
		size_hi, _ = endian.get_u32(raw[108:112], .Little)
	}
	out.size = (u64(size_hi) << 32) | u64(size_lo)
	return out, true
}

@(private = "file")
reader_read_extent_node :: proc(r: ^Ext2_Reader, node_bytes: []u8, out: []u8) -> bool {
	if len(node_bytes) < 12 {
		return false
	}
	magic, _ := endian.get_u16(node_bytes[0:2], .Little)
	if magic != EXT4_EXTENT_MAGIC {
		return false
	}
	entries, _ := endian.get_u16(node_bytes[2:4], .Little)
	depth, _ := endian.get_u16(node_bytes[6:8], .Little)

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
			for b in u32(0) ..< u32(ee_len_raw) {
				logical_off := u64(ee_block + b) * u64(r.block_size)
				if logical_off >= u64(len(out)) {
					break
				}
				blk_data, bok := reader_read_block(r, u32(phys_start + u64(b)))
				if !bok {
					return false
				}
				to_copy := min(int(r.block_size), len(out) - int(logical_off))
				copy(out[int(logical_off) : int(logical_off) + to_copy], blk_data[:to_copy])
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
		blk_data, bok := reader_read_block(r, u32(leaf_blk))
		if !bok {
			return false
		}
		if !reader_read_extent_node(r, blk_data, out) {
			return false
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
	blk_data, bok := reader_read_block(r, ind_blk)
	if !bok {
		return false
	}
	for i in u64(0) ..< ptrs_per_blk {
		if logical_blk^ * u64(r.block_size) >= u64(len(out)) {
			break
		}
		ptr, _ := endian.get_u32(blk_data[int(i * 4) : int(i * 4 + 4)], .Little)
		if level == 1 {
			if ptr != 0 {
				d, dok := reader_read_block(r, ptr)
				if !dok {
					return false
				}
				dst_off := int(logical_blk^ * u64(r.block_size))
				to_copy := min(int(r.block_size), len(out) - dst_off)
				copy(out[dst_off : dst_off + to_copy], d[:to_copy])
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
	if ino.size > u64(len(r.img)) {
		return nil, false
	}
	out := make([]u8, int(ino.size), allocator)
	defer if !ok {
		delete(out, allocator)
	}

	if (ino.flags & EXT4_EXTENTS_FL) != 0 {
		if !reader_read_extent_node(r, ino.block_raw[:], out) {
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
			d, dok := reader_read_block(r, ptr)
			if !dok {
				return nil, false
			}
			dst_off := int(logical_blk * u64(r.block_size))
			to_copy := min(int(r.block_size), len(out) - dst_off)
			copy(out[dst_off : dst_off + to_copy], d[:to_copy])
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
		name := string(dir_bytes[pos + 8 : pos + 8 + name_len])
		pos += int(rec_len)

		if name == "." || name == ".." {
			continue
		}
		// Skip ext2/ext4 auto-generated lost+found at root.
		if dir_ino == EXT2_ROOT_INO && name == "lost+found" {
			continue
		}

		// Hardlink deduplication for non-directories.
		if existing_vid, seen := ino_map[ent_ino]; seen {
			if tree.nodes[existing_vid].kind != .Dir {
				tree.nodes[existing_vid].ref_count += 1
				append(&tree.nodes[dir_vnode_id].children, VChild{
					name    = strings.clone(name, tree.allocator),
					node_id = existing_vid,
				})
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
				kind      = .Dir,
				mode      = child_raw.mode & 0o7777,
				uid       = child_raw.uid,
				gid       = child_raw.gid,
				mtime     = child_raw.mtime,
				ref_count = 1,
				children  = make([dynamic]VChild, 0, 8, tree.allocator),
			})
			ino_map[ent_ino] = vid
			append(&tree.nodes[dir_vnode_id].children, VChild{
				name    = strings.clone(name, tree.allocator),
				node_id = vid,
			})
			if !reader_walk_dir(r, tree, ent_ino, vid, ino_map, depth + 1) {
				return false
			}

		case S_IFREG:
			fdata, fok := reader_read_inode_data(r, &child_raw, tree.allocator)
			if !fok {
				return false
			}
			vid := vfs_alloc_node(tree, VNode{
				kind      = .File,
				mode      = child_raw.mode & 0o7777,
				uid       = child_raw.uid,
				gid       = child_raw.gid,
				mtime     = child_raw.mtime,
				ref_count = 1,
				data      = fdata,
			})
			ino_map[ent_ino] = vid
			append(&tree.nodes[dir_vnode_id].children, VChild{
				name    = strings.clone(name, tree.allocator),
				node_id = vid,
			})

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
				kind      = .Symlink,
				mode      = 0o777,
				uid       = child_raw.uid,
				gid       = child_raw.gid,
				mtime     = child_raw.mtime,
				ref_count = 1,
				target    = target_str,
			})
			ino_map[ent_ino] = vid
			append(&tree.nodes[dir_vnode_id].children, VChild{
				name    = strings.clone(name, tree.allocator),
				node_id = vid,
			})

		case:
			// Ignore character/block devices, sockets, FIFOs (matches ext2 builder scope).
		}
	}
	return true
}

// Reads a complete ext2 (or ext4-compat) disk image into an in-memory VFS_Tree.
read_ext2_to_vfs :: proc(img: []u8, allocator := context.allocator) -> (tree: VFS_Tree, ok: bool) {
	if len(img) < 2048 {
		return {}, false
	}
	sb := img[1024:2048]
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
		if sz >= 128 {
			inode_size = u32(sz)
		}
	}
	if blocks_per_group == 0 || inodes_per_group == 0 || total_blocks == 0 || total_inodes == 0 {
		return {}, false
	}
	num_groups := (total_blocks - first_data_block + blocks_per_group - 1) / blocks_per_group
	if num_groups == 0 {
		return {}, false
	}

	gdt_blk := first_data_block + 1
	desc_size := u32(32)
	incompat_feat, _ := endian.get_u32(sb[96:100], .Little)
	if (incompat_feat & 0x80) != 0 { // EXT4_FEATURE_INCOMPAT_64BIT
		ds, _ := endian.get_u16(sb[254:256], .Little)
		if ds >= 32 {
			desc_size = u32(ds)
		}
	}

	reader := Ext2_Reader{
		img              = img,
		block_size       = block_size,
		blocks_per_group = blocks_per_group,
		inodes_per_group = inodes_per_group,
		total_inodes     = total_inodes,
		total_blocks     = total_blocks,
		inode_size       = inode_size,
		first_data_block = first_data_block,
		num_groups       = num_groups,
		gdt_offset       = int(gdt_blk) * int(block_size),
		desc_size        = desc_size,
		allocator        = allocator,
	}

	root_raw, rok := reader_read_inode(&reader, EXT2_ROOT_INO)
	if !rok || (root_raw.mode & S_IFMT) != S_IFDIR {
		return {}, false
	}

	vfs_init(&tree, allocator)
	defer if !ok {
		vfs_destroy(&tree)
	}

	root_node := &tree.nodes[tree.root_id]
	root_node.mode = root_raw.mode & 0o7777
	root_node.uid = root_raw.uid
	root_node.gid = root_raw.gid
	root_node.mtime = root_raw.mtime

	ino_map := make(map[u32]u32, 256, allocator)
	defer delete(ino_map)
	ino_map[EXT2_ROOT_INO] = tree.root_id

	if !reader_walk_dir(&reader, &tree, EXT2_ROOT_INO, tree.root_id, &ino_map, 0) {
		return {}, false
	}

	return tree, true
}
