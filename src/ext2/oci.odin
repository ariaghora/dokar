package ext2

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

DEFAULT_OCI_MIN_SIZE_MIB     :: u32(32)
DEFAULT_OCI_HEADROOM_PERCENT :: u32(25)
MAX_INODES_PER_GROUP         :: u32(BLOCK_SIZE * 8)

Layer_Encoding :: enum u8 {
	Raw,
	Gzip,
	Zstd,
}

Layer_Source :: union {
	string, // Path to an OCI layer blob on disk (extensionless blobs/sha256/<hex> supported)
	[]u8,   // In-memory OCI layer blob bytes
}

OCI_Build_Phase :: enum u8 {
	Decompress_Layer,
	Extract_Layer,
	Build_Ext2,
}

OCI_Build_Progress :: struct {
	phase:          OCI_Build_Phase,
	layer_index:    int,
	layer_count:    int,
	layer_label:    string,
	entries_done:   u64,
	entries_total:  u64,
	bytes_done:     u64,
	bytes_total:    u64,
	image_size_mib: u32,
	done:           bool,
}

OCI_Build_Progress_Proc :: #type proc(user_data: rawptr, ev: OCI_Build_Progress)

OCI_Build_Options :: struct {
	min_size_mib:             u32,  // Minimum ext2 size in MiB (0 => DEFAULT_OCI_MIN_SIZE_MIB = 32; clamped >= 4)
	headroom_percent:         u32,  // Minimum free block & inode headroom % (0 => DEFAULT_OCI_HEADROOM_PERCENT = 25)
	skip_default_mountpoints: bool, // When false (default), ensures /dev, /proc, /sys, /etc, /root (0755) and /tmp (01777) exist
	layer_labels:             []string,
	progress_cb:              OCI_Build_Progress_Proc,
	progress_userdata:        rawptr,
}

OCI_Build_Stats :: struct {
	layers_applied:      int,
	dirs:                int,
	files:               int,
	symlinks:            int,
	hardlinks:           int,
	whiteouts_applied:   int,
	opaque_dirs_applied: int,
	image_size_mib:      u32,
	inodes_per_group:    u32,
	num_groups:          u32,
	total_blocks:        u32,
	total_inodes:        u32,
	used_blocks:         u32,
	used_inodes:         u32,
}

// Detects layer compression format strictly from magic bytes (never filename extension).
detect_layer_encoding :: proc(data: []u8) -> Layer_Encoding {
	if len(data) >= 2 && data[0] == 0x1F && data[1] == 0x8B {
		return .Gzip
	}
	if len(data) >= 4 {
		// Zstd standard frame magic (28 b5 2f fd) or skippable frame (50..5f 2a 4d 18).
		if data[0] == 0x28 && data[1] == 0xB5 && data[2] == 0x2F && data[3] == 0xFD {
			return .Zstd
		}
		if data[0] >= 0x50 && data[0] <= 0x5F && data[1] == 0x2A && data[2] == 0x4D && data[3] == 0x18 {
			return .Zstd
		}
	}
	return .Raw
}

// Decompresses raw, gzip (1f 8b), or zstd (28 b5 2f fd) layer bytes.
// When encoding is .Raw, returns input directly with owned=false.
// Otherwise allocates and returns decompressed bytes with owned=true.
decompress_layer_bytes :: proc(
	data: []u8,
	allocator := context.allocator,
	max_out_bytes := DEFAULT_MAX_DECOMPRESS_BYTES,
) -> (out: []u8, encoding: Layer_Encoding, owned: bool, ok: bool) {
	encoding = detect_layer_encoding(data)
	switch encoding {
	case .Raw:
		return data, .Raw, false, true
	case .Gzip:
		gz_out, gok := gzip_decompress(data, allocator, max_out_bytes)
		if !gok {
			return nil, .Gzip, false, false
		}
		return gz_out, .Gzip, true, true
	case .Zstd:
		z_out, zok := decompress_zstd(data, allocator, max_out_bytes)
		if !zok {
			return nil, .Zstd, false, false
		}
		return z_out, .Zstd, true, true
	}
	return nil, .Raw, false, false
}

@(private)
ceil_div_u64 :: proc(a, b: u64) -> u64 {
	return (a + b - 1) / b
}

// Computes an ext2 image size (MiB) and inodes_per_group that hold used_data_blocks
// and used_inodes while guaranteeing at least headroom_percent free blocks and free inodes.
compute_ext2_geometry :: proc(
	used_data_blocks: u32,
	used_inodes: u32,
	min_size_mib := DEFAULT_OCI_MIN_SIZE_MIB,
	headroom_percent := DEFAULT_OCI_HEADROOM_PERCENT,
) -> (size_mib: u32, inodes_per_group: u32) {
	eff_min := min_size_mib if min_size_mib > 0 else DEFAULT_OCI_MIN_SIZE_MIB
	if eff_min < 4 {
		eff_min = 4
	}
	eff_headroom := headroom_percent if headroom_percent > 0 else DEFAULT_OCI_HEADROOM_PERCENT
	if eff_headroom > 85 {
		eff_headroom = 85
	}

	keep_pct := u64(100 - eff_headroom)
	target_inodes := max(u64(INODES_PER_GROUP), ceil_div_u64(u64(used_inodes) * 100, keep_pct) + 64)

	size := u64(eff_min)
	for _ in 0 ..< 16 {
		total_blocks := (size * 1024 * 1024) / u64(BLOCK_SIZE)
		num_groups := ceil_div_u64(total_blocks, u64(BLOCKS_PER_GROUP))

		needed_ipg := ceil_div_u64(target_inodes, num_groups)
		if needed_ipg > u64(MAX_INODES_PER_GROUP) {
			// Need more block groups to hold target_inodes.
			need_groups := ceil_div_u64(target_inodes, u64(MAX_INODES_PER_GROUP))
			min_for_groups := (need_groups - 1) * 128 + 16
			size = max(size + 8, min_for_groups)
			continue
		}

		// Round ipg up to a multiple of 32 (divisible by BLOCK_SIZE / INODE_SIZE = 16), at least INODES_PER_GROUP.
		ipg := max(u64(INODES_PER_GROUP), ((needed_ipg + 31) / 32) * 32)
		if ipg > u64(MAX_INODES_PER_GROUP) {
			ipg = u64(MAX_INODES_PER_GROUP)
		}

		gdt_blocks := ceil_div_u64(num_groups * 32, u64(BLOCK_SIZE))
		itbl_blocks := (ipg * u64(INODE_SIZE)) / u64(BLOCK_SIZE)

		total_meta: u64 = 0
		group_too_small := false
		for g in u32(0) ..< u32(num_groups) {
			g_start := u64(g) * u64(BLOCKS_PER_GROUP)
			g_blocks := min(total_blocks - g_start, u64(BLOCKS_PER_GROUP))
			meta_g := u64(2) + itbl_blocks
			if has_super_backup(g) {
				meta_g += 1 + gdt_blocks
			}
			if meta_g + 16 >= g_blocks {
				group_too_small = true
				break
			}
			total_meta += meta_g
		}
		if group_too_small {
			size += 8
			continue
		}

		used_total := total_meta + u64(used_data_blocks)
		req_free := ceil_div_u64(total_blocks * u64(eff_headroom), 100)
		if total_blocks >= used_total + req_free && num_groups * ipg >= target_inodes {
			return u32(size), u32(ipg)
		}

		needed_blocks := ceil_div_u64(used_total * 100, keep_pct) + 256
		next_mib := ceil_div_u64(needed_blocks * u64(BLOCK_SIZE), 1024 * 1024)
		if next_mib <= size {
			next_mib = size + 4
		}
		size = next_mib
	}

	return u32(size), MAX_INODES_PER_GROUP
}

// --- Flat Data-Oriented In-Memory Filesystem Tree for Multi-Layer OCI Materialization ---

VNode_Kind :: enum u8 {
	Free,
	Dir,
	File,
	Symlink,
	Whiteout, // OverlayFS S_IFCHR(0,0) whiteout marker in upperdir VFS trees
}

VChild :: struct {
	name:    string,
	node_id: u32,
}

// Threshold at which a directory lazily allocates its O(1) child name hash index.
VFS_CHILD_INDEX_THRESHOLD :: 32

// Sentinel deferred_tag value for regular files whose payload was skipped by prefix-filtered tar extraction.
VFS_DEFERRED_SKIPPED :: u32(0xFFFF_FFFF)

VNode :: struct {
	kind:          VNode_Kind,
	mode:          u16,
	uid:           u16,
	gid:           u16,
	mtime:         u32,
	mtime_nsec:    u32,
	ref_count:     u32,
	data:          []u8,
	target:        string,
	children:      [dynamic]VChild,
	child_index:   map[string]int, // Lazily built when len(children) >= VFS_CHILD_INDEX_THRESHOLD; keys borrow children[i].name
	ext2_ino:      u32,
	deferred_tag:  u32,            // 0 = hydrated in memory; >0 = payload lives on OverlayFS upper disk (lazy hydration)
	deferred_size: u64,            // Logical byte size when deferred_tag > 0
	is_opaque:     bool,           // OverlayFS trusted.overlay.opaque="y" directory marker
}

VFS_Tree :: struct {
	nodes:     [dynamic]VNode,
	root_id:   u32,
	allocator: mem.Allocator,
}

vfs_init :: proc(tree: ^VFS_Tree, allocator: mem.Allocator) {
	tree^ = VFS_Tree{
		nodes     = make([dynamic]VNode, 0, 256, allocator),
		allocator = allocator,
	}
	append(&tree.nodes, VNode{
		kind      = .Dir,
		mode      = 0o755,
		ref_count = 1,
		children  = make([dynamic]VChild, 0, 32, allocator),
	})
	tree.root_id = 0
}

vfs_destroy :: proc(tree: ^VFS_Tree) {
	for &n in tree.nodes {
		if n.kind == .Free {
			continue
		}
		if n.kind == .Dir {
			delete(n.child_index)
			for ch in n.children {
				delete(ch.name, tree.allocator)
			}
			delete(n.children)
		} else if n.kind == .File {
			if len(n.data) > 0 {
				delete(n.data, tree.allocator)
			}
		} else if n.kind == .Symlink {
			if len(n.target) > 0 {
				delete(n.target, tree.allocator)
			}
		}
	}
	delete(tree.nodes)
	tree^ = VFS_Tree{}
}

@(private)
vfs_alloc_node :: proc(tree: ^VFS_Tree, node: VNode) -> u32 {
	id := u32(len(tree.nodes))
	append(&tree.nodes, node)
	return id
}

@(private)
vfs_release_node :: proc(tree: ^VFS_Tree, node_id: u32) {
	n := &tree.nodes[node_id]
	if n.kind == .Free || n.ref_count == 0 {
		return
	}
	n.ref_count -= 1
	if n.ref_count > 0 {
		return
	}
	switch n.kind {
	case .Dir:
		children := n.children
		cindex := n.child_index
		n.children = nil
		n.child_index = nil
		delete(cindex)
		n.kind = .Free
		for ch in children {
			delete(ch.name, tree.allocator)
			vfs_release_node(tree, ch.node_id)
		}
		delete(children)
	case .File:
		if len(n.data) > 0 {
			delete(n.data, tree.allocator)
			n.data = nil
		}
		n.kind = .Free
	case .Symlink:
		if len(n.target) > 0 {
			delete(n.target, tree.allocator)
			n.target = ""
		}
		n.kind = .Free
	case .Whiteout, .Free:
		n.kind = .Free
	}
}

@(private)
vfs_clear_dir_children :: proc(tree: ^VFS_Tree, dir_id: u32) {
	d := &tree.nodes[dir_id]
	if d.kind != .Dir {
		return
	}
	clear(&d.child_index)
	for ch in d.children {
		delete(ch.name, tree.allocator)
		vfs_release_node(tree, ch.node_id)
	}
	clear(&d.children)
}

@(private)
vfs_ensure_child_index :: proc(tree: ^VFS_Tree, d: ^VNode) {
	if d.child_index != nil || len(d.children) < VFS_CHILD_INDEX_THRESHOLD {
		return
	}
	d.child_index = make(map[string]int, len(d.children) * 2, tree.allocator)
	for ch, i in d.children {
		d.child_index[ch.name] = i
	}
}

// Appends a new unique child entry to `dir_id` and keeps its lazy O(1) child_index in sync.
@(private)
vfs_append_child :: proc(tree: ^VFS_Tree, dir_id: u32, name: string, child_id: u32) {
	d := &tree.nodes[dir_id]
	cloned := strings.clone(name, tree.allocator)
	idx := len(d.children)
	append(&d.children, VChild{
		name    = cloned,
		node_id = child_id,
	})
	if d.child_index != nil {
		d.child_index[cloned] = idx
	} else if len(d.children) >= VFS_CHILD_INDEX_THRESHOLD {
		vfs_ensure_child_index(tree, d)
	}
}

vfs_find_child_index :: proc(tree: ^VFS_Tree, dir_id: u32, name: string) -> int {
	d := &tree.nodes[dir_id]
	if d.kind != .Dir {
		return -1
	}
	if len(d.children) >= VFS_CHILD_INDEX_THRESHOLD {
		vfs_ensure_child_index(tree, d)
		if idx, found := d.child_index[name]; found {
			return idx
		}
		return -1
	}
	for ch, idx in d.children {
		if ch.name == name {
			return idx
		}
	}
	return -1
}

vfs_unlink_child :: proc(tree: ^VFS_Tree, dir_id: u32, name: string) -> bool {
	idx := vfs_find_child_index(tree, dir_id, name)
	if idx < 0 {
		return false
	}
	d := &tree.nodes[dir_id]
	ch := d.children[idx]
	if d.child_index != nil {
		delete_key(&d.child_index, ch.name)
	}
	last_idx := len(d.children) - 1
	unordered_remove(&d.children, idx)
	if idx < last_idx && d.child_index != nil {
		// Update the moved last element's slot index in O(1).
		d.child_index[d.children[idx].name] = idx
	}
	delete(ch.name, tree.allocator)
	vfs_release_node(tree, ch.node_id)
	return true
}

// Cleans an arbitrary tar path into normalized relative components ("a/b/c", or "" for root).
clean_oci_path :: proc(raw: string, out_buf: ^[dynamic]u8, parts: ^[dynamic]string) -> string {
	clear(parts)
	clear(out_buf)
	rest := raw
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
		if seg == ".." {
			if len(parts) > 0 {
				pop(parts)
			}
			continue
		}
		append(parts, seg)
	}
	for seg, i in parts {
		if i > 0 {
			append(out_buf, '/')
		}
		append(out_buf, ..transmute([]u8)seg)
	}
	return string(out_buf[:])
}

@(private)
path_has_whiteout_component :: proc(parts: []string) -> bool {
	for p in parts {
		if strings.has_prefix(p, ".wh.") {
			return true
		}
	}
	return false
}

@(private = "file")
MAX_SYMLINK_HOPS :: 40

// Splits `path` by '/' and pushes non-empty, non-'.' segments onto `pending` in reverse
// order so popping from `pending` traverses segments left-to-right with zero string copies.
@(private = "file")
vfs_push_path_segments_rev :: proc(pending: ^[dynamic]string, path: string) {
	i := len(path)
	for i > 0 {
		for i > 0 && path[i - 1] == '/' {
			i -= 1
		}
		if i == 0 {
			break
		}
		end := i
		for i > 0 && path[i - 1] != '/' {
			i -= 1
		}
		seg := path[i:end]
		if seg == "." {
			continue
		}
		append(pending, seg)
	}
}

// Resolves a symlink target string starting from `init_stack` (the parent directory stack),
// clamping `..` to root and enforcing `MAX_SYMLINK_HOPS`.
@(private = "file")
vfs_lookup_from_stack :: proc(
	tree: ^VFS_Tree,
	init_stack: []u32,
	target: string,
	follow_final: bool,
	start_hops: int,
) -> (node_id: u32, found: bool, hit_loop: bool) {
	if len(target) == 0 {
		return 0, false, false
	}
	dir_stack := make([dynamic]u32, 0, len(init_stack) + 8, tree.allocator)
	defer delete(dir_stack)
	if target[0] == '/' || len(init_stack) == 0 {
		append(&dir_stack, tree.root_id)
	} else {
		append(&dir_stack, ..init_stack)
	}

	pending := make([dynamic]string, 0, 16, tree.allocator)
	defer delete(pending)
	vfs_push_path_segments_rev(&pending, target)

	hops := start_hops + 1
	if hops > MAX_SYMLINK_HOPS {
		return 0, false, true
	}

	for len(pending) > 0 {
		seg := pop(&pending)
		is_last := len(pending) == 0
		if seg == ".." {
			if len(dir_stack) > 1 {
				pop(&dir_stack)
			}
			continue
		}
		cur := dir_stack[len(dir_stack) - 1]
		if tree.nodes[cur].kind != .Dir {
			return 0, false, false
		}
		idx := vfs_find_child_index(tree, cur, seg)
		if idx < 0 {
			return 0, false, false
		}
		child_id := tree.nodes[cur].children[idx].node_id
		switch tree.nodes[child_id].kind {
		case .Dir:
			append(&dir_stack, child_id)
		case .Symlink:
			if is_last && !follow_final {
				return child_id, true, false
			}
			hops += 1
			if hops > MAX_SYMLINK_HOPS {
				return 0, false, true
			}
			sym_target := tree.nodes[child_id].target
			if len(sym_target) == 0 {
				return 0, false, false
			}
			if sym_target[0] == '/' {
				clear(&dir_stack)
				append(&dir_stack, tree.root_id)
			}
			vfs_push_path_segments_rev(&pending, sym_target)
		case .File, .Whiteout:
			if is_last {
				return child_id, true, false
			}
			return 0, false, false
		case .Free:
			return 0, false, false
		}
	}
	return dir_stack[len(dir_stack) - 1], true, false
}

// Resolves `parts` from the VFS root, following symlinks in intermediate path components
// (with root clamping for `..` and a cycle guard of MAX_SYMLINK_HOPS). When `follow_final`
// is true, a symlink at the final component is also resolved (`stat` semantics); otherwise
// the symlink node itself is returned (`lstat` semantics).
vfs_lookup_parts :: proc(tree: ^VFS_Tree, parts: []string, follow_final := false) -> (node_id: u32, found: bool) {
	if len(parts) == 0 {
		return tree.root_id, true
	}
	dir_stack := make([dynamic]u32, 0, len(parts) + 4, tree.allocator)
	defer delete(dir_stack)
	append(&dir_stack, tree.root_id)

	pending := make([dynamic]string, 0, len(parts) + 8, tree.allocator)
	defer delete(pending)
	for i := len(parts) - 1; i >= 0; i -= 1 {
		seg := parts[i]
		if len(seg) == 0 || seg == "." {
			continue
		}
		append(&pending, seg)
	}

	hops := 0
	for len(pending) > 0 {
		seg := pop(&pending)
		is_last := len(pending) == 0
		if seg == ".." {
			if len(dir_stack) > 1 {
				pop(&dir_stack)
			}
			continue
		}
		cur := dir_stack[len(dir_stack) - 1]
		if tree.nodes[cur].kind != .Dir {
			return 0, false
		}
		idx := vfs_find_child_index(tree, cur, seg)
		if idx < 0 {
			return 0, false
		}
		child_id := tree.nodes[cur].children[idx].node_id
		switch tree.nodes[child_id].kind {
		case .Dir:
			append(&dir_stack, child_id)
		case .Symlink:
			if is_last && !follow_final {
				return child_id, true
			}
			hops += 1
			if hops > MAX_SYMLINK_HOPS {
				return 0, false
			}
			sym_target := tree.nodes[child_id].target
			if len(sym_target) == 0 {
				return 0, false
			}
			if sym_target[0] == '/' {
				clear(&dir_stack)
				append(&dir_stack, tree.root_id)
			}
			vfs_push_path_segments_rev(&pending, sym_target)
		case .File, .Whiteout:
			if is_last {
				return child_id, true
			}
			return 0, false
		case .Free:
			return 0, false
		}
	}
	return dir_stack[len(dir_stack) - 1], true
}

// Walks or creates directories along `parts` with 0755 permissions while preserving symlinks
// (e.g. usr-merged `/bin -> usr/bin`): symlinks pointing to directories or not-yet-created
// directory chains are followed instead of unlinked, with `..` clamped to root and cycle
// protection at MAX_SYMLINK_HOPS. Regular files (or symlinks pointing to regular files) are
// replaced with directories per OCI file->dir overwrite semantics.
vfs_ensure_dir_parts_checked :: proc(tree: ^VFS_Tree, parts: []string) -> (dir_id: u32, ok: bool) {
	if len(parts) == 0 {
		return tree.root_id, true
	}
	dir_stack := make([dynamic]u32, 0, len(parts) + 4, tree.allocator)
	defer delete(dir_stack)
	append(&dir_stack, tree.root_id)

	pending := make([dynamic]string, 0, len(parts) + 8, tree.allocator)
	defer delete(pending)
	for i := len(parts) - 1; i >= 0; i -= 1 {
		seg := parts[i]
		if len(seg) == 0 || seg == "." {
			continue
		}
		append(&pending, seg)
	}

	hops := 0
	for len(pending) > 0 {
		seg := pop(&pending)
		if seg == ".." {
			if len(dir_stack) > 1 {
				pop(&dir_stack)
			}
			continue
		}
		cur := dir_stack[len(dir_stack) - 1]
		idx := vfs_find_child_index(tree, cur, seg)
		if idx >= 0 {
			child_id := tree.nodes[cur].children[idx].node_id
			switch tree.nodes[child_id].kind {
			case .Dir:
				append(&dir_stack, child_id)
				continue
			case .Symlink:
				sym_target := tree.nodes[child_id].target
				if len(sym_target) == 0 {
					vfs_unlink_child(tree, cur, seg)
				} else {
					resolved_id, found, hit_loop := vfs_lookup_from_stack(tree, dir_stack[:], sym_target, true, hops)
					if hit_loop {
						return 0, false
					}
					if found && tree.nodes[resolved_id].kind == .File {
						// Symlink resolves to a regular file: replace the symlink itself
						// with a directory instead of clobbering the target file.
						vfs_unlink_child(tree, cur, seg)
					} else {
						// Symlink points to an existing dir or a dangling target: follow it
						// so the symlink stays intact and its target dir chain is created/merged.
						hops += 1
						if hops > MAX_SYMLINK_HOPS {
							return 0, false
						}
						if sym_target[0] == '/' {
							clear(&dir_stack)
							append(&dir_stack, tree.root_id)
						}
						vfs_push_path_segments_rev(&pending, sym_target)
						continue
					}
				}
			case .File, .Whiteout, .Free:
				// Replace existing non-directory with a new directory.
				vfs_unlink_child(tree, cur, seg)
			}
		}
		new_id := vfs_alloc_node(tree, VNode{
			kind      = .Dir,
			mode      = 0o755,
			ref_count = 1,
			children  = make([dynamic]VChild, 0, 8, tree.allocator),
		})
		vfs_append_child(tree, cur, seg, new_id)
		append(&dir_stack, new_id)
	}
	return dir_stack[len(dir_stack) - 1], true
}

vfs_ensure_dir_parts :: proc(tree: ^VFS_Tree, parts: []string) -> u32 {
	dir_id, ok := vfs_ensure_dir_parts_checked(tree, parts)
	if !ok {
		return tree.root_id
	}
	return dir_id
}

vfs_set_dir :: proc(tree: ^VFS_Tree, parts: []string, mode: u16, uid: u16, gid: u16, mtime: u32, mtime_nsec: u32 = 0) {
	dir_id, ok := vfs_ensure_dir_parts_checked(tree, parts)
	if !ok {
		return
	}
	d := &tree.nodes[dir_id]
	d.mode = mode & 0o7777
	d.uid = uid
	d.gid = gid
	d.mtime = mtime
	d.mtime_nsec = mtime_nsec
}

vfs_set_file :: proc(
	tree: ^VFS_Tree,
	parts: []string,
	payload: []u8,
	mode: u16,
	uid: u16,
	gid: u16,
	mtime: u32,
	deferred_tag := u32(0),
	deferred_size := u64(0),
	mtime_nsec := u32(0),
) {
	if len(parts) == 0 {
		return
	}
	parent_id, ok := vfs_ensure_dir_parts_checked(tree, parts[:len(parts) - 1])
	if !ok {
		return
	}
	name := parts[len(parts) - 1]
	vfs_unlink_child(tree, parent_id, name)

	data_copy: []u8
	if len(payload) > 0 {
		data_copy = make([]u8, len(payload), tree.allocator)
		copy(data_copy, payload)
	}
	new_id := vfs_alloc_node(tree, VNode{
		kind          = .File,
		mode          = mode & 0o7777,
		uid           = uid,
		gid           = gid,
		mtime         = mtime,
		mtime_nsec    = mtime_nsec,
		ref_count     = 1,
		data          = data_copy,
		deferred_tag  = deferred_tag,
		deferred_size = deferred_size,
	})
	vfs_append_child(tree, parent_id, name, new_id)
}

vfs_set_symlink :: proc(tree: ^VFS_Tree, parts: []string, target: string, uid: u16, gid: u16, mtime: u32, mtime_nsec: u32 = 0) {
	if len(parts) == 0 {
		return
	}
	parent_id, ok := vfs_ensure_dir_parts_checked(tree, parts[:len(parts) - 1])
	if !ok {
		return
	}
	name := parts[len(parts) - 1]
	vfs_unlink_child(tree, parent_id, name)

	new_id := vfs_alloc_node(tree, VNode{
		kind      = .Symlink,
		mode      = 0o777,
		uid       = uid,
		gid       = gid,
		mtime     = mtime,
		mtime_nsec = mtime_nsec,
		ref_count = 1,
		target    = strings.clone(target, tree.allocator),
	})
	vfs_append_child(tree, parent_id, name, new_id)
}

@(private = "file")
vfs_record_changed_path :: proc(changed: ^map[string]bool, path: string, path_alloc: mem.Allocator) {
	if len(path) == 0 || changed == nil {
		return
	}
	if _, exists := changed[path]; !exists {
		changed[strings.clone(path, path_alloc)] = true
	}
}

@(private = "file")
vfs_join_stack_path :: proc(stack: []string, extra: string, allocator: mem.Allocator) -> string {
	total := len(extra)
	for s in stack {
		total += len(s) + 1
	}
	if len(extra) == 0 && total > 0 {
		total -= 1
	}
	if total == 0 {
		return ""
	}
	buf := make([]u8, total, allocator)
	off := 0
	for s, i in stack {
		if i > 0 {
			buf[off] = '/'
			off += 1
		}
		copy(buf[off:], transmute([]u8)s)
		off += len(s)
	}
	if len(extra) > 0 {
		if off > 0 {
			buf[off] = '/'
			off += 1
		}
		copy(buf[off:], transmute([]u8)extra)
	}
	return string(buf)
}

// Symlink-preserving directory ensure that also tracks every newly-created directory's
// canonical path in `changed` (keys allocated with `path_alloc`).
vfs_ensure_dir_parts_tracked :: proc(
	tree: ^VFS_Tree,
	parts: []string,
	changed: ^map[string]bool,
	path_alloc: mem.Allocator,
) -> (dir_id: u32, canon_dir: string, ok: bool) {
	if len(parts) == 0 {
		return tree.root_id, "", true
	}
	dir_stack := make([dynamic]u32, 0, len(parts) + 4, tree.allocator)
	defer delete(dir_stack)
	append(&dir_stack, tree.root_id)

	name_stack := make([dynamic]string, 0, len(parts) + 4, tree.allocator)
	defer delete(name_stack)

	pending := make([dynamic]string, 0, len(parts) + 8, tree.allocator)
	defer delete(pending)
	for i := len(parts) - 1; i >= 0; i -= 1 {
		seg := parts[i]
		if len(seg) == 0 || seg == "." {
			continue
		}
		append(&pending, seg)
	}

	hops := 0
	for len(pending) > 0 {
		seg := pop(&pending)
		if seg == ".." {
			if len(dir_stack) > 1 {
				pop(&dir_stack)
				pop(&name_stack)
			}
			continue
		}
		cur := dir_stack[len(dir_stack) - 1]
		idx := vfs_find_child_index(tree, cur, seg)
		if idx >= 0 {
			child_id := tree.nodes[cur].children[idx].node_id
			switch tree.nodes[child_id].kind {
			case .Dir:
				append(&dir_stack, child_id)
				append(&name_stack, tree.nodes[cur].children[idx].name)
				continue
			case .Symlink:
				sym_target := tree.nodes[child_id].target
				if len(sym_target) == 0 {
					vfs_unlink_child(tree, cur, seg)
				} else {
					resolved_id, found, hit_loop := vfs_lookup_from_stack(tree, dir_stack[:], sym_target, true, hops)
					if hit_loop {
						return 0, "", false
					}
					if found && tree.nodes[resolved_id].kind == .File {
						vfs_unlink_child(tree, cur, seg)
					} else {
						hops += 1
						if hops > MAX_SYMLINK_HOPS {
							return 0, "", false
						}
						if sym_target[0] == '/' {
							clear(&dir_stack)
							append(&dir_stack, tree.root_id)
							clear(&name_stack)
						}
						vfs_push_path_segments_rev(&pending, sym_target)
						continue
					}
				}
			case .File, .Whiteout, .Free:
				vfs_unlink_child(tree, cur, seg)
			}
		}
		new_id := vfs_alloc_node(tree, VNode{
			kind      = .Dir,
			mode      = 0o755,
			ref_count = 1,
			children  = make([dynamic]VChild, 0, 8, tree.allocator),
		})
		vfs_append_child(tree, cur, seg, new_id)
		// Borrow the stored child name owned by `tree` so `name_stack` stays valid.
		stored_name := tree.nodes[cur].children[len(tree.nodes[cur].children) - 1].name
		rel := vfs_join_stack_path(name_stack[:], stored_name, context.temp_allocator)
		vfs_record_changed_path(changed, rel, path_alloc)
		append(&dir_stack, new_id)
		append(&name_stack, stored_name)
	}
	return dir_stack[len(dir_stack) - 1], vfs_join_stack_path(name_stack[:], "", context.temp_allocator), true
}

// Updates or creates a directory in place without cloning the VFS tree, recording
// any created or metadata-changed canonical path in `changed`.
vfs_set_dir_tracked :: proc(
	tree: ^VFS_Tree,
	parts: []string,
	mode: u16,
	uid: u16,
	gid: u16,
	mtime: u32,
	changed: ^map[string]bool,
	path_alloc: mem.Allocator,
) -> (dir_id: u32, ok: bool) {
	did, canon, dok := vfs_ensure_dir_parts_tracked(tree, parts, changed, path_alloc)
	if !dok {
		return 0, false
	}
	d := &tree.nodes[did]
	m := mode & 0o7777
	if len(canon) > 0 && ((d.mode & 0o7777) != m || d.uid != uid || d.gid != gid) {
		vfs_record_changed_path(changed, canon, path_alloc)
	}
	d.mode = m
	d.uid = uid
	d.gid = gid
	d.mtime = mtime
	return did, true
}

// Sets a regular file in place without cloning `tree` or copying `owned_data` (which must
// have been allocated with `tree.allocator`). Returns `took_ownership = true` when `tree`
// now owns `owned_data`; when the existing file is byte- and metadata-identical, leaves
// `owned_data` owned by the caller and records no change.
vfs_set_file_owned_tracked :: proc(
	tree: ^VFS_Tree,
	parts: []string,
	owned_data: []u8,
	mode: u16,
	uid: u16,
	gid: u16,
	mtime: u32,
	changed: ^map[string]bool,
	path_alloc: mem.Allocator,
) -> (took_ownership: bool, ok: bool) {
	if len(parts) == 0 {
		return false, false
	}
	parent_id, canon_dir, pok := vfs_ensure_dir_parts_tracked(tree, parts[:len(parts) - 1], changed, path_alloc)
	if !pok {
		return false, false
	}
	name := parts[len(parts) - 1]
	m := mode & 0o7777

	if idx := vfs_find_child_index(tree, parent_id, name); idx >= 0 {
		ex_id := tree.nodes[parent_id].children[idx].node_id
		ex := &tree.nodes[ex_id]
		if ex.kind == .File && (ex.mode & 0o7777) == m && ex.uid == uid && ex.gid == gid && bytes_equal_simd(ex.data, owned_data) {
			ex.mtime = mtime
			return false, true
		}
		vfs_unlink_child(tree, parent_id, name)
	}

	new_id := vfs_alloc_node(tree, VNode{
		kind      = .File,
		mode      = m,
		uid       = uid,
		gid       = gid,
		mtime     = mtime,
		ref_count = 1,
		data      = owned_data,
	})
	vfs_append_child(tree, parent_id, name, new_id)
	rel := vfs_join_stack_path([]string{canon_dir}, name, context.temp_allocator) if len(canon_dir) > 0 else name
	vfs_record_changed_path(changed, rel, path_alloc)
	return true, true
}

// Sets a symlink in place without cloning `tree`, recording canonical path in `changed` if modified.
vfs_set_symlink_tracked :: proc(
	tree: ^VFS_Tree,
	parts: []string,
	target: string,
	uid: u16,
	gid: u16,
	mtime: u32,
	changed: ^map[string]bool,
	path_alloc: mem.Allocator,
) -> bool {
	if len(parts) == 0 {
		return false
	}
	parent_id, canon_dir, pok := vfs_ensure_dir_parts_tracked(tree, parts[:len(parts) - 1], changed, path_alloc)
	if !pok {
		return false
	}
	name := parts[len(parts) - 1]
	if idx := vfs_find_child_index(tree, parent_id, name); idx >= 0 {
		ex_id := tree.nodes[parent_id].children[idx].node_id
		ex := &tree.nodes[ex_id]
		if ex.kind == .Symlink && ex.uid == uid && ex.gid == gid && ex.target == target {
			ex.mtime = mtime
			return true
		}
		vfs_unlink_child(tree, parent_id, name)
	}

	new_id := vfs_alloc_node(tree, VNode{
		kind      = .Symlink,
		mode      = 0o777,
		uid       = uid,
		gid       = gid,
		mtime     = mtime,
		ref_count = 1,
		target    = strings.clone(target, tree.allocator),
	})
	vfs_append_child(tree, parent_id, name, new_id)
	rel := vfs_join_stack_path([]string{canon_dir}, name, context.temp_allocator) if len(canon_dir) > 0 else name
	vfs_record_changed_path(changed, rel, path_alloc)
	return true
}

vfs_set_hardlink :: proc(tree: ^VFS_Tree, parts: []string, target_parts: []string) -> bool {
	if len(parts) == 0 || len(target_parts) == 0 {
		return false
	}
	target_id, ok := vfs_lookup_parts(tree, target_parts, false)
	if !ok || tree.nodes[target_id].kind == .Dir || tree.nodes[target_id].kind == .Free {
		return false
	}
	parent_id, pok := vfs_ensure_dir_parts_checked(tree, parts[:len(parts) - 1])
	if !pok {
		return false
	}
	name := parts[len(parts) - 1]
	if idx := vfs_find_child_index(tree, parent_id, name); idx >= 0 {
		if tree.nodes[parent_id].children[idx].node_id == target_id {
			return true
		}
		vfs_unlink_child(tree, parent_id, name)
	}
	tree.nodes[target_id].ref_count += 1
	vfs_append_child(tree, parent_id, name, target_id)
	return true
}

@(private)
Tar_Entry_View :: struct {
	path:        string,
	link_target: string,
	payload:     []u8,
	typeflag:    u8,
	mode:        u16,
	uid:         u16,
	gid:         u16,
	mtime:       u32,
	mtime_nsec:  u32,
}

@(private)
Tar_Cursor :: struct {
	tar_data:     []u8,
	pos:          int,
	pax:          Pax_Overrides,
	gnu_longname: string,
	gnu_longlink: string,
	name_buf:     [512]u8,
	allocator:    mem.Allocator,
}

@(private)
tar_cursor_destroy :: proc(c: ^Tar_Cursor) {
	pax_overrides_clear(&c.pax, c.allocator)
	delete(c.gnu_longname, c.allocator)
	delete(c.gnu_longlink, c.allocator)
	c.gnu_longname = ""
	c.gnu_longlink = ""
}

// Reads the next filesystem entry from a tar stream (transparently resolving PAX 'x',
// GNU LongName 'L', GNU LongLink 'K', and skipping PAX global headers 'g').
// Returned strings/slices remain valid until the next call to tar_cursor_next or tar_cursor_destroy.
@(private)
tar_cursor_next :: proc(c: ^Tar_Cursor) -> (entry: Tar_Entry_View, has_more: bool, ok: bool) {
	pax_overrides_clear(&c.pax, c.allocator)
	if len(c.gnu_longname) > 0 {
		delete(c.gnu_longname, c.allocator)
		c.gnu_longname = ""
	}
	if len(c.gnu_longlink) > 0 {
		delete(c.gnu_longlink, c.allocator)
		c.gnu_longlink = ""
	}

	for len(c.tar_data) - c.pos >= 512 {
		hdr := c.tar_data[c.pos : c.pos + 512]
		c.pos += 512
		if is_zero_block(hdr) {
			return entry, false, true
		}

		typeflag := hdr[156]
		raw_size := parse_tar_octal(hdr[124:136])
		if c.pax.has_size && typeflag != 'x' && typeflag != 'g' && typeflag != 'L' && typeflag != 'K' {
			if c.pax.size < 0 {
				return entry, false, false
			}
			raw_size = u64(c.pax.size)
		}
		if raw_size > u64(max(int) - 511) {
			return entry, false, false
		}
		size := int(raw_size)
		if size > len(c.tar_data) - c.pos {
			return entry, false, false
		}
		if (typeflag == 'x' || typeflag == 'g' || typeflag == 'L' || typeflag == 'K') && size > TAR_MAX_META_SIZE {
			return entry, false, false
		}
		payload := c.tar_data[c.pos : c.pos + size]
		padded := (size + 511) & ~int(511)
		if padded > len(c.tar_data) - c.pos {
			c.pos = len(c.tar_data)
		} else {
			c.pos += padded
		}

		switch typeflag {
		case 'x':
			parse_pax_records(payload, &c.pax, c.allocator)
			continue
		case 'g':
			continue
		case 'L':
			delete(c.gnu_longname, c.allocator)
			c.gnu_longname = strings.clone(strings.trim_right(string(payload), "\x00"), c.allocator)
			continue
		case 'K':
			delete(c.gnu_longlink, c.allocator)
			c.gnu_longlink = strings.clone(strings.trim_right(string(payload), "\x00"), c.allocator)
			continue
		}

		entry_path := ""
		if len(c.pax.path) > 0 {
			entry_path = c.pax.path
		} else if len(c.gnu_longname) > 0 {
			entry_path = c.gnu_longname
		} else {
			prefix := cstr_field(hdr[345:500])
			name := cstr_field(hdr[0:100])
			if len(prefix) > 0 {
				n := copy(c.name_buf[:], transmute([]u8)prefix)
				if n < len(c.name_buf) {
					c.name_buf[n] = '/'
					n += 1
				}
				n += copy(c.name_buf[n:], transmute([]u8)name)
				entry_path = string(c.name_buf[:n])
			} else {
				entry_path = name
			}
		}

		link_target := cstr_field(hdr[157:257])
		if len(c.pax.linkpath) > 0 {
			link_target = c.pax.linkpath
		} else if len(c.gnu_longlink) > 0 {
			link_target = c.gnu_longlink
		}

		if (typeflag == '0' || typeflag == 0) && size == 0 && strings.has_suffix(entry_path, "/") {
			typeflag = '5'
		}

		mtime := u32(parse_tar_octal(hdr[136:148]) & 0xFFFF_FFFF)
		mtime_nsec := u32(0)
		if c.pax.has_mtime {
			mtime = c.pax.mtime
			mtime_nsec = c.pax.mtime_nsec
		}

		entry = Tar_Entry_View{
			path        = entry_path,
			link_target = link_target,
			payload     = payload,
			typeflag    = typeflag,
			mode        = u16(parse_tar_octal(hdr[100:108]) & 0o7777),
			uid         = u16(parse_tar_octal(hdr[108:116]) & 0xFFFF),
			gid         = u16(parse_tar_octal(hdr[116:124]) & 0xFFFF),
			mtime       = mtime,
			mtime_nsec  = mtime_nsec,
		}
		return entry, true, true
	}

	return entry, false, true
}

@(private = "file")
oci_tar_path_matches_prefixes :: proc(norm_path: string, prefixes: []string) -> bool {
	if len(prefixes) == 0 {
		return true
	}
	for raw_p in prefixes {
		p := strings.trim(raw_p, "/")
		if len(p) == 0 || p == "." {
			return true
		}
		if norm_path == p {
			return true
		}
		if len(norm_path) > len(p) && norm_path[len(p)] == '/' && strings.has_prefix(norm_path, p) {
			return true
		}
	}
	return false
}

// Applies a single decompressed OCI layer tar stream to the in-memory VFS_Tree using
// two-pass OCI whiteout semantics:
//   Pass 1: Apply all .wh..wh..opq opaque markers and .wh.<name> explicit whiteouts
//           against lower-layer state only (strictly independent of tar entry order).
//   Pass 2: Skip all .wh.* entries and apply directories, files, symlinks, and hardlinks.
@(private)
apply_oci_tar_layer :: proc(
	tree: ^VFS_Tree,
	tar_data: []u8,
	stats: ^OCI_Build_Stats,
	allocator: mem.Allocator,
	layer_idx := 0,
	layer_count := 0,
	layer_label := "",
	progress_cb: OCI_Build_Progress_Proc = nil,
	progress_userdata: rawptr = nil,
	path_prefixes: []string = nil,
) -> bool {
	path_buf := make([dynamic]u8, 0, 256, allocator)
	defer delete(path_buf)
	parts := make([dynamic]string, 0, 16, allocator)
	defer delete(parts)

	tgt_buf := make([dynamic]u8, 0, 256, allocator)
	defer delete(tgt_buf)
	tgt_parts := make([dynamic]string, 0, 16, allocator)
	defer delete(tgt_parts)

	// Pass 1: Whiteout scan (applied solely against lower layers).
	{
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
			_ = clean_oci_path(entry.path, &path_buf, &parts)
			if len(parts) == 0 {
				continue
			}
			base := parts[len(parts) - 1]
			if !strings.has_prefix(base, ".wh.") {
				continue
			}
			parent_parts := parts[:len(parts) - 1]
			if path_has_whiteout_component(parent_parts) {
				continue
			}

			if base == ".wh..wh..opq" {
				if dir_id, found := vfs_lookup_parts(tree, parent_parts, true); found && tree.nodes[dir_id].kind == .Dir {
					vfs_clear_dir_children(tree, dir_id)
				}
				stats.opaque_dirs_applied += 1
			} else if strings.has_prefix(base, ".wh..wh.") {
				// Reserved AUFS/OCI metadata marker — never emit.
				continue
			} else {
				target_name := base[4:]
				if len(target_name) == 0 {
					continue
				}
				if dir_id, found := vfs_lookup_parts(tree, parent_parts, true); found && tree.nodes[dir_id].kind == .Dir {
					if vfs_unlink_child(tree, dir_id, target_name) {
						stats.whiteouts_applied += 1
					}
				}
			}
		}
	}

	// Pass 2: Materialize non-whiteout entries.
	Deferred_OCI_Hardlink :: struct {
		path:   string,
		target: string,
	}
	deferred_hl := make([dynamic]Deferred_OCI_Hardlink, 0, 16, allocator)
	defer {
		for hl in deferred_hl {
			delete(hl.path, allocator)
			delete(hl.target, allocator)
		}
		delete(deferred_hl)
	}

	entries_done: u64 = 0
	last_reported_entries: u64 = 0
	last_reported_pos := 0

	{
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
			norm := clean_oci_path(entry.path, &path_buf, &parts)
			if path_has_whiteout_component(parts[:]) {
				continue
			}

			switch entry.typeflag {
			case '5':
				vfs_set_dir(tree, parts[:], entry.mode, entry.uid, entry.gid, entry.mtime, entry.mtime_nsec)
				entries_done += 1
			case '0', 0:
				if len(path_prefixes) > 0 && !oci_tar_path_matches_prefixes(norm, path_prefixes) && len(entry.payload) > 0 {
					vfs_set_file(tree, parts[:], nil, entry.mode, entry.uid, entry.gid, entry.mtime, VFS_DEFERRED_SKIPPED, u64(len(entry.payload)), entry.mtime_nsec)
				} else {
					vfs_set_file(tree, parts[:], entry.payload, entry.mode, entry.uid, entry.gid, entry.mtime, mtime_nsec = entry.mtime_nsec)
				}
				entries_done += 1
			case '2':
				vfs_set_symlink(tree, parts[:], entry.link_target, entry.uid, entry.gid, entry.mtime, entry.mtime_nsec)
				entries_done += 1
			case '1':
				_ = clean_oci_path(entry.link_target, &tgt_buf, &tgt_parts)
				if !vfs_set_hardlink(tree, parts[:], tgt_parts[:]) {
					append(&deferred_hl, Deferred_OCI_Hardlink{
						path   = strings.clone(norm, allocator),
						target = strings.clone(entry.link_target, allocator),
					})
				}
				entries_done += 1
			}

			if progress_cb != nil && (entries_done - last_reported_entries >= 64 || cur.pos - last_reported_pos >= 256 * 1024) {
				last_reported_entries = entries_done
				last_reported_pos = cur.pos
				progress_cb(progress_userdata, OCI_Build_Progress{
					phase        = .Extract_Layer,
					layer_index  = layer_idx,
					layer_count  = layer_count,
					layer_label  = layer_label,
					entries_done = entries_done,
					bytes_done   = u64(min(cur.pos, len(tar_data))),
					bytes_total  = u64(len(tar_data)),
				})
			}
		}
	}

	for hl in deferred_hl {
		_ = clean_oci_path(hl.path, &path_buf, &parts)
		_ = clean_oci_path(hl.target, &tgt_buf, &tgt_parts)
		_ = vfs_set_hardlink(tree, parts[:], tgt_parts[:])
	}

	if progress_cb != nil {
		progress_cb(progress_userdata, OCI_Build_Progress{
			phase        = .Extract_Layer,
			layer_index  = layer_idx,
			layer_count  = layer_count,
			layer_label  = layer_label,
			entries_done = entries_done,
			bytes_done   = u64(len(tar_data)),
			bytes_total  = u64(len(tar_data)),
			done         = true,
		})
	}

	return true
}

@(private)
calc_payload_blocks :: proc(byte_len: int) -> u32 {
	if byte_len <= 0 {
		return 0
	}
	data_blks := (u32(byte_len) + BLOCK_SIZE - 1) / BLOCK_SIZE
	total := data_blks
	if data_blks > DIRECT_BLOCKS {
		total += 1 // single-indirect block
	}
	if data_blks > DIRECT_BLOCKS + PTRS_PER_BLOCK {
		rem := data_blks - (DIRECT_BLOCKS + PTRS_PER_BLOCK)
		l2_blks := (rem + PTRS_PER_BLOCK - 1) / PTRS_PER_BLOCK
		total += 1 + l2_blks // double-indirect L1 + L2 blocks
	}
	return total
}

@(private)
calc_dir_blocks :: proc(children: []VChild) -> u32 {
	// Matches flush_directory packing for ".", "..", and every child.
	num_blks: u32 = 1
	cur := align4(8 + 1) + align4(8 + 2) // "." + ".."
	for ch in children {
		needed := align4(8 + min(len(ch.name), 255))
		if cur + needed > int(BLOCK_SIZE) {
			num_blks += 1
			cur = needed
		} else {
			cur += needed
		}
	}
	return calc_payload_blocks(int(num_blks) * int(BLOCK_SIZE))
}

@(private)
vfs_account_resources :: proc(tree: ^VFS_Tree, stats: ^OCI_Build_Stats) -> (data_blocks: u32, used_inodes: u32) {
	// Reserved inodes 1..10 (includes root inode 2).
	used_inodes = EXT2_FIRST_INO - 1
	for &n, idx in tree.nodes {
		if n.kind == .Free {
			continue
		}
		is_root := (u32(idx) == tree.root_id)
		if !is_root {
			used_inodes += 1
		}
		switch n.kind {
		case .Dir:
			if !is_root {
				stats.dirs += 1
			}
			data_blocks += calc_dir_blocks(n.children[:])
		case .File:
			stats.files += 1
			if n.ref_count > 1 {
				stats.hardlinks += int(n.ref_count - 1)
			}
			data_blocks += calc_payload_blocks(len(n.data))
		case .Symlink:
			stats.symlinks += 1
			if n.ref_count > 1 {
				stats.hardlinks += int(n.ref_count - 1)
			}
			if len(n.target) > FAST_SYMLINK_MAX {
				data_blocks += calc_payload_blocks(len(n.target))
			}
		case .Whiteout, .Free:
		}
	}
	return data_blocks, used_inodes
}

@(private)
Emit_Progress_Ctx :: struct {
	cb:            OCI_Build_Progress_Proc,
	userdata:      rawptr,
	emitted:       u64,
	last_reported: u64,
	total:         u64,
	size_mib:      u32,
}

@(private)
emit_progress_tick :: proc(pctx: ^Emit_Progress_Ctx) {
	if pctx == nil || pctx.cb == nil do return
	pctx.emitted += 1
	if pctx.emitted - pctx.last_reported >= 128 {
		pctx.last_reported = pctx.emitted
		pctx.cb(pctx.userdata, OCI_Build_Progress{
			phase          = .Build_Ext2,
			entries_done   = min(pctx.emitted, pctx.total),
			entries_total  = pctx.total,
			image_size_mib = pctx.size_mib,
		})
	}
}

@(private)
vfs_emit_dir_to_ext2 :: proc(b: ^Builder, tree: ^VFS_Tree, dir_id: u32, dir_ino: u32, pctx: ^Emit_Progress_Ctx = nil) -> bool {
	d := &tree.nodes[dir_id]
	for ch in d.children {
		cn := &tree.nodes[ch.node_id]
		switch cn.kind {
		case .Dir:
			ino, ok := add_dir_under(b, dir_ino, ch.name, cn.mode, cn.uid, cn.gid, cn.mtime, cn.mtime_nsec)
			if !ok {
				return false
			}
			cn.ext2_ino = ino
			emit_progress_tick(pctx)
			if !vfs_emit_dir_to_ext2(b, tree, ch.node_id, ino, pctx) {
				return false
			}
		case .File:
			if cn.ext2_ino != 0 {
				add_hardlink_under(b, dir_ino, ch.name, cn.ext2_ino)
			} else {
				ino, ok := add_file_under(b, dir_ino, ch.name, cn.data, cn.mode, cn.uid, cn.gid, cn.mtime, cn.mtime_nsec)
				if !ok {
					return false
				}
				cn.ext2_ino = ino
			}
			emit_progress_tick(pctx)
		case .Symlink:
			if cn.ext2_ino != 0 {
				add_hardlink_under(b, dir_ino, ch.name, cn.ext2_ino)
			} else {
				ino, ok := add_symlink_under(b, dir_ino, ch.name, cn.target, cn.uid, cn.gid, cn.mtime, cn.mtime_nsec)
				if !ok {
					return false
				}
				cn.ext2_ino = ino
			}
			emit_progress_tick(pctx)
		case .Whiteout, .Free:
		}
	}
	return true
}

@(private)
vfs_has_all_default_mountpoints :: proc(tree: ^VFS_Tree) -> bool {
	req_dirs := [6]string{"dev", "proc", "sys", "etc", "root", "tmp"}
	for req in req_dirs {
		if _, found := vfs_lookup_parts(tree, []string{req}); !found {
			return false
		}
	}
	return true
}

@(private)
vfs_ensure_default_mountpoints :: proc(tree: ^VFS_Tree) {
	req_dirs := [5]string{"dev", "proc", "sys", "etc", "root"}
	for req in req_dirs {
		if _, found := vfs_lookup_parts(tree, []string{req}); !found {
			vfs_set_dir(tree, []string{req}, 0o755, 0, 0, 0)
		}
	}
	if _, found := vfs_lookup_parts(tree, []string{"tmp"}); !found {
		vfs_set_dir(tree, []string{"tmp"}, 0o1777, 0, 0, 0)
	}
}

// Materializes ordered OCI layers directly to a sparse ext2 image file at `out_path`
// via ftruncate + pwrite, avoiding multi-GiB in-memory image buffers and zero-block disk writes.
build_oci_rootfs_to_file :: proc(
	layers: []Layer_Source,
	out_path: string,
	opts := OCI_Build_Options{},
	allocator := context.allocator,
) -> (stats: OCI_Build_Stats, ok: bool) {
	tree: VFS_Tree
	vfs_init(&tree, allocator)
	defer vfs_destroy(&tree)

	for layer, layer_idx in layers {
		label := opts.layer_labels[layer_idx] if layer_idx < len(opts.layer_labels) else ""
		if opts.progress_cb != nil {
			opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
				phase       = .Decompress_Layer,
				layer_index = layer_idx,
				layer_count = len(layers),
				layer_label = label,
			})
		}

		raw_blob: []u8
		raw_owned := false
		switch src in layer {
		case string:
			file_bytes, r_err := os.read_entire_file(src, allocator)
			if r_err != nil {
				return stats, false
			}
			raw_blob = file_bytes
			raw_owned = true
		case []u8:
			raw_blob = src
		}

		tar_data, _, dec_owned, dec_ok := decompress_layer_bytes(raw_blob, allocator)
		if raw_owned && dec_owned {
			delete(raw_blob, allocator)
			raw_owned = false
		}
		if !dec_ok {
			if raw_owned {
				delete(raw_blob, allocator)
			}
			return stats, false
		}

		if opts.progress_cb != nil {
			opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
				phase       = .Extract_Layer,
				layer_index = layer_idx,
				layer_count = len(layers),
				layer_label = label,
				bytes_done  = 0,
				bytes_total = u64(len(tar_data)),
			})
		}

		layer_ok := apply_oci_tar_layer(
			&tree,
			tar_data,
			&stats,
			allocator,
			layer_idx,
			len(layers),
			label,
			opts.progress_cb,
			opts.progress_userdata,
		)
		if dec_owned {
			delete(tar_data, allocator)
		}
		if raw_owned {
			delete(raw_blob, allocator)
		}
		if !layer_ok {
			return stats, false
		}
		stats.layers_applied += 1
	}

	if !opts.skip_default_mountpoints {
		vfs_ensure_default_mountpoints(&tree)
	}

	file_opts := opts
	file_opts.skip_default_mountpoints = true
	sub_stats, fok := vfs_build_ext2_to_file(&tree, out_path, file_opts, allocator)
	if !fok {
		return stats, false
	}
	stats.dirs = sub_stats.dirs
	stats.files = sub_stats.files
	stats.symlinks = sub_stats.symlinks
	stats.hardlinks = sub_stats.hardlinks
	stats.image_size_mib = sub_stats.image_size_mib
	stats.inodes_per_group = sub_stats.inodes_per_group
	stats.num_groups = sub_stats.num_groups
	stats.total_blocks = sub_stats.total_blocks
	stats.total_inodes = sub_stats.total_inodes
	stats.used_blocks = sub_stats.used_blocks
	stats.used_inodes = sub_stats.used_inodes
	return stats, true
}

// Materializes ordered OCI layers (base index 0 .. top index len-1) into an in-memory
// tree with complete OCI whiteout semantics, auto-sizes the ext2 geometry, and emits
// an immutable rev-1 ext2 image in a single pass. Caller owns `img` (`delete(img, allocator)`).
build_ext2_from_oci_layers :: proc(
	layers: []Layer_Source,
	opts := OCI_Build_Options{},
	allocator := context.allocator,
) -> (img: []u8, stats: OCI_Build_Stats, ok: bool) {
	tree: VFS_Tree
	vfs_init(&tree, allocator)
	defer vfs_destroy(&tree)

	// Apply each OCI layer strictly from base (0) to top (len-1).
	for layer, layer_idx in layers {
		label := opts.layer_labels[layer_idx] if layer_idx < len(opts.layer_labels) else ""
		if opts.progress_cb != nil {
			opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
				phase       = .Decompress_Layer,
				layer_index = layer_idx,
				layer_count = len(layers),
				layer_label = label,
			})
		}

		raw_blob: []u8
		raw_owned := false
		switch src in layer {
		case string:
			file_bytes, r_err := os.read_entire_file(src, allocator)
			if r_err != nil {
				return nil, stats, false
			}
			raw_blob = file_bytes
			raw_owned = true
		case []u8:
			raw_blob = src
		}

		tar_data, _, dec_owned, dec_ok := decompress_layer_bytes(raw_blob, allocator)
		if raw_owned && dec_owned {
			delete(raw_blob, allocator)
			raw_owned = false
		}
		if !dec_ok {
			if raw_owned {
				delete(raw_blob, allocator)
			}
			return nil, stats, false
		}

		if opts.progress_cb != nil {
			opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
				phase       = .Extract_Layer,
				layer_index = layer_idx,
				layer_count = len(layers),
				layer_label = label,
				bytes_done  = 0,
				bytes_total = u64(len(tar_data)),
			})
		}

		layer_ok := apply_oci_tar_layer(
			&tree,
			tar_data,
			&stats,
			allocator,
			layer_idx,
			len(layers),
			label,
			opts.progress_cb,
			opts.progress_userdata,
		)
		if dec_owned {
			delete(tar_data, allocator)
		}
		if raw_owned {
			delete(raw_blob, allocator)
		}
		if !layer_ok {
			return nil, stats, false
		}
		stats.layers_applied += 1
	}

	// Guarantee core Linux boot mountpoints exist unless opted out.
	if !opts.skip_default_mountpoints {
		req_dirs := [5]string{"dev", "proc", "sys", "etc", "root"}
		for req in req_dirs {
			if _, found := vfs_lookup_parts(&tree, []string{req}); !found {
				vfs_set_dir(&tree, []string{req}, 0o755, 0, 0, 0)
			}
		}
		if _, found := vfs_lookup_parts(&tree, []string{"tmp"}); !found {
			vfs_set_dir(&tree, []string{"tmp"}, 0o1777, 0, 0, 0)
		}
	}

	// Account final live blocks & inodes, auto-size ext2 geometry once.
	used_data_blocks, used_inodes := vfs_account_resources(&tree, &stats)
	size_mib, ipg := compute_ext2_geometry(used_data_blocks, used_inodes, opts.min_size_mib, opts.headroom_percent)

	b: Builder
	if !builder_init_with_geometry(&b, size_mib, ipg, allocator) {
		return nil, stats, false
	}
	defer builder_destroy(&b)

	// Update root inode metadata from materialized tree root.
	root_vnode := &tree.nodes[tree.root_id]
	root_ext2 := &b.inodes[EXT2_ROOT_INO - 1]
	root_ext2.mode = S_IFDIR | (root_vnode.mode & 0o7777)
	root_ext2.uid = root_vnode.uid
	root_ext2.gid = root_vnode.gid
	root_ext2.mtime = root_vnode.mtime
	root_ext2.mtime_nsec = root_vnode.mtime_nsec
	root_vnode.ext2_ino = EXT2_ROOT_INO

	total_entries := u64(stats.dirs + stats.files + stats.symlinks + stats.hardlinks)
	if opts.progress_cb != nil {
		opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
			phase          = .Build_Ext2,
			entries_done   = 0,
			entries_total  = total_entries,
			image_size_mib = size_mib,
		})
	}

	emit_pctx := Emit_Progress_Ctx{
		cb       = opts.progress_cb,
		userdata = opts.progress_userdata,
		total    = total_entries,
		size_mib = size_mib,
	}
	pctx_ptr: ^Emit_Progress_Ctx = &emit_pctx if opts.progress_cb != nil else nil

	// Emit the entire finalized tree in a single pass.
	if !vfs_emit_dir_to_ext2(&b, &tree, tree.root_id, EXT2_ROOT_INO, pctx_ptr) {
		return nil, stats, false
	}

	if _, fok := finish(&b); !fok {
		return nil, stats, false
	}

	if opts.progress_cb != nil {
		opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
			phase          = .Build_Ext2,
			entries_done   = total_entries,
			entries_total  = total_entries,
			image_size_mib = size_mib,
			done           = true,
		})
	}

	total_free_blocks: u32 = 0
	total_free_inodes: u32 = 0
	for g in b.groups {
		total_free_blocks += u32(g.free_blocks)
		total_free_inodes += u32(g.free_inodes)
	}
	stats.image_size_mib = size_mib
	stats.inodes_per_group = b.inodes_per_group
	stats.num_groups = b.num_groups
	stats.total_blocks = b.total_blocks
	stats.total_inodes = b.total_inodes
	stats.used_blocks = b.total_blocks - total_free_blocks
	stats.used_inodes = b.total_inodes - total_free_inodes

	// Transfer ownership of b.img to caller with zero copy.
	img = b.img
	b.img = nil
	return img, stats, true
}

// Applies a single raw/gzip/zstd OCI layer blob directly onto an existing VFS_Tree.
vfs_apply_layer_bytes :: proc(
	tree: ^VFS_Tree,
	layer_bytes: []u8,
	allocator := context.allocator,
) -> (stats: OCI_Build_Stats, ok: bool) {
	tar_data, _, dec_owned, dec_ok := decompress_layer_bytes(layer_bytes, allocator)
	if !dec_ok {
		return stats, false
	}
	defer if dec_owned {
		delete(tar_data, allocator)
	}
	if !apply_oci_tar_layer(tree, tar_data, &stats, allocator) {
		return stats, false
	}
	stats.layers_applied = 1
	return stats, true
}

// Applies ordered OCI Layer_Sources (paths or in-memory blobs) onto an existing VFS_Tree.
vfs_apply_layer_sources :: proc(
	tree: ^VFS_Tree,
	layers: []Layer_Source,
	allocator := context.allocator,
	path_prefixes: []string = nil,
) -> (stats: OCI_Build_Stats, ok: bool) {
	for layer in layers {
		raw_blob: []u8
		raw_owned := false
		switch src in layer {
		case string:
			file_bytes, r_err := os.read_entire_file(src, allocator)
			if r_err != nil {
				return stats, false
			}
			raw_blob = file_bytes
			raw_owned = true
		case []u8:
			raw_blob = src
		}

		tar_data, _, dec_owned, dec_ok := decompress_layer_bytes(raw_blob, allocator)
		if raw_owned && dec_owned {
			delete(raw_blob, allocator)
			raw_owned = false
		}
		if !dec_ok {
			if raw_owned {
				delete(raw_blob, allocator)
			}
			return stats, false
		}

		layer_ok := apply_oci_tar_layer(tree, tar_data, &stats, allocator, path_prefixes = path_prefixes)
		if dec_owned {
			delete(tar_data, allocator)
		}
		if raw_owned {
			delete(raw_blob, allocator)
		}
		if !layer_ok {
			return stats, false
		}
		stats.layers_applied += 1
	}
	return stats, true
}

@(private = "file")
vfs_clone_subtree :: proc(src: ^VFS_Tree, dst: ^VFS_Tree, src_id: u32, id_map: ^map[u32]u32) -> u32 {
	if existing, found := id_map[src_id]; found {
		dst.nodes[existing].ref_count += 1
		return existing
	}
	sn := &src.nodes[src_id]
	switch sn.kind {
	case .Free:
		return 0
	case .Dir:
		new_id := vfs_alloc_node(dst, VNode{
			kind       = .Dir,
			mode       = sn.mode,
			uid        = sn.uid,
			gid        = sn.gid,
			mtime      = sn.mtime,
			mtime_nsec = sn.mtime_nsec,
			is_opaque  = sn.is_opaque,
			ref_count  = 1,
			children   = make([dynamic]VChild, 0, len(sn.children), dst.allocator),
		})
		id_map[src_id] = new_id
		for ch in sn.children {
			child_dst := vfs_clone_subtree(src, dst, ch.node_id, id_map)
			vfs_append_child(dst, new_id, ch.name, child_dst)
		}
		return new_id
	case .File:
		data_copy: []u8
		if len(sn.data) > 0 {
			data_copy = make([]u8, len(sn.data), dst.allocator)
			copy(data_copy, sn.data)
		}
		new_id := vfs_alloc_node(dst, VNode{
			kind          = .File,
			mode          = sn.mode,
			uid           = sn.uid,
			gid           = sn.gid,
			mtime         = sn.mtime,
			mtime_nsec    = sn.mtime_nsec,
			ref_count     = 1,
			data          = data_copy,
			ext2_ino      = sn.ext2_ino if sn.deferred_tag > 0 else 0,
			deferred_tag  = sn.deferred_tag,
			deferred_size = sn.deferred_size,
		})
		id_map[src_id] = new_id
		return new_id
	case .Symlink:
		new_id := vfs_alloc_node(dst, VNode{
			kind       = .Symlink,
			mode       = sn.mode,
			uid        = sn.uid,
			gid        = sn.gid,
			mtime      = sn.mtime,
			mtime_nsec = sn.mtime_nsec,
			ref_count  = 1,
			target     = strings.clone(sn.target, dst.allocator),
		})
		id_map[src_id] = new_id
		return new_id
	case .Whiteout:
		new_id := vfs_alloc_node(dst, VNode{
			kind      = .Whiteout,
			ref_count = 1,
		})
		return new_id
	}
	return 0
}

// Deep-clones a VFS_Tree preserving hardlink node sharing.
vfs_clone :: proc(src: ^VFS_Tree, allocator := context.allocator) -> VFS_Tree {
	dst := VFS_Tree{
		nodes     = make([dynamic]VNode, 0, len(src.nodes), allocator),
		allocator = allocator,
	}
	id_map := make(map[u32]u32, len(src.nodes), allocator)
	defer delete(id_map)
	dst.root_id = vfs_clone_subtree(src, &dst, src.root_id, &id_map)
	return dst
}

// Materializes an existing VFS_Tree into an auto-sized rev-1 ext2 image.
// Does not structurally mutate `tree`. Caller owns `img`.
vfs_build_ext2 :: proc(
	tree: ^VFS_Tree,
	opts := OCI_Build_Options{},
	allocator := context.allocator,
) -> (img: []u8, stats: OCI_Build_Stats, ok: bool) {
	work_tree: VFS_Tree
	use_clone := !opts.skip_default_mountpoints && !vfs_has_all_default_mountpoints(tree)
	target_tree := tree
	if use_clone {
		work_tree = vfs_clone(tree, allocator)
		target_tree = &work_tree
		vfs_ensure_default_mountpoints(target_tree)
	}
	defer if use_clone {
		vfs_destroy(&work_tree)
	}

	// Reset ext2_ino markers so the tree can be materialized repeatedly.
	for &n in target_tree.nodes {
		n.ext2_ino = 0
	}

	used_data_blocks, used_inodes := vfs_account_resources(target_tree, &stats)
	size_mib, ipg := compute_ext2_geometry(used_data_blocks, used_inodes, opts.min_size_mib, opts.headroom_percent)

	b: Builder
	if !builder_init_with_geometry(&b, size_mib, ipg, allocator) {
		return nil, stats, false
	}
	defer builder_destroy(&b)

	root_vnode := &target_tree.nodes[target_tree.root_id]
	root_ext2 := &b.inodes[EXT2_ROOT_INO - 1]
	root_ext2.mode = S_IFDIR | (root_vnode.mode & 0o7777)
	root_ext2.uid = root_vnode.uid
	root_ext2.gid = root_vnode.gid
	root_ext2.mtime = root_vnode.mtime
	root_ext2.mtime_nsec = root_vnode.mtime_nsec
	root_vnode.ext2_ino = EXT2_ROOT_INO

	if !vfs_emit_dir_to_ext2(&b, target_tree, target_tree.root_id, EXT2_ROOT_INO, nil) {
		return nil, stats, false
	}
	if _, fok := finish(&b); !fok {
		return nil, stats, false
	}

	total_free_blocks: u32 = 0
	total_free_inodes: u32 = 0
	for g in b.groups {
		total_free_blocks += u32(g.free_blocks)
		total_free_inodes += u32(g.free_inodes)
	}
	stats.image_size_mib = size_mib
	stats.inodes_per_group = b.inodes_per_group
	stats.num_groups = b.num_groups
	stats.total_blocks = b.total_blocks
	stats.total_inodes = b.total_inodes
	stats.used_blocks = b.total_blocks - total_free_blocks
	stats.used_inodes = b.total_inodes - total_free_inodes

	img = b.img
	b.img = nil
	return img, stats, true
}

// Materializes an existing VFS_Tree directly into a sparse ext2 image file at `out_path`
// via ftruncate + pwrite (skipping all-zero data blocks via NEON SIMD). Never allocates the
// full ext2 disk image in RAM and never structurally mutates `tree`.
vfs_build_ext2_to_file :: proc(
	tree: ^VFS_Tree,
	out_path: string,
	opts := OCI_Build_Options{},
	allocator := context.allocator,
) -> (stats: OCI_Build_Stats, ok: bool) {
	work_tree: VFS_Tree
	use_clone := !opts.skip_default_mountpoints && !vfs_has_all_default_mountpoints(tree)
	target_tree := tree
	if use_clone {
		work_tree = vfs_clone(tree, allocator)
		target_tree = &work_tree
		vfs_ensure_default_mountpoints(target_tree)
	}
	defer if use_clone {
		vfs_destroy(&work_tree)
	}

	for &n in target_tree.nodes {
		n.ext2_ino = 0
	}

	used_data_blocks, used_inodes := vfs_account_resources(target_tree, &stats)
	size_mib, ipg := compute_ext2_geometry(used_data_blocks, used_inodes, opts.min_size_mib, opts.headroom_percent)

	cpath := strings.clone_to_cstring(out_path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.RDWR, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		return stats, false
	}
	defer posix.close(fd)

	b: Builder
	if !builder_init_file_with_geometry(&b, fd, size_mib, ipg, allocator) {
		return stats, false
	}
	defer builder_destroy(&b)

	root_vnode := &target_tree.nodes[target_tree.root_id]
	root_ext2 := &b.inodes[EXT2_ROOT_INO - 1]
	root_ext2.mode = S_IFDIR | (root_vnode.mode & 0o7777)
	root_ext2.uid = root_vnode.uid
	root_ext2.gid = root_vnode.gid
	root_ext2.mtime = root_vnode.mtime
	root_ext2.mtime_nsec = root_vnode.mtime_nsec
	root_vnode.ext2_ino = EXT2_ROOT_INO

	total_entries := u64(stats.dirs + stats.files + stats.symlinks + stats.hardlinks)
	if opts.progress_cb != nil {
		opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
			phase          = .Build_Ext2,
			entries_done   = 0,
			entries_total  = total_entries,
			image_size_mib = size_mib,
		})
	}
	emit_pctx := Emit_Progress_Ctx{
		cb       = opts.progress_cb,
		userdata = opts.progress_userdata,
		total    = total_entries,
		size_mib = size_mib,
	}
	pctx_ptr: ^Emit_Progress_Ctx = &emit_pctx if opts.progress_cb != nil else nil

	if !vfs_emit_dir_to_ext2(&b, target_tree, target_tree.root_id, EXT2_ROOT_INO, pctx_ptr) {
		return stats, false
	}
	if !finish_to_file(&b) {
		return stats, false
	}

	if opts.progress_cb != nil {
		opts.progress_cb(opts.progress_userdata, OCI_Build_Progress{
			phase          = .Build_Ext2,
			entries_done   = total_entries,
			entries_total  = total_entries,
			image_size_mib = size_mib,
			done           = true,
		})
	}

	total_free_blocks: u32 = 0
	total_free_inodes: u32 = 0
	for g in b.groups {
		total_free_blocks += u32(g.free_blocks)
		total_free_inodes += u32(g.free_inodes)
	}
	stats.image_size_mib = size_mib
	stats.inodes_per_group = b.inodes_per_group
	stats.num_groups = b.num_groups
	stats.total_blocks = b.total_blocks
	stats.total_inodes = b.total_inodes
	stats.used_blocks = b.total_blocks - total_free_blocks
	stats.used_inodes = b.total_inodes - total_free_inodes
	return stats, true
}

// Materializes ONLY the specified canonical relative paths from `tree` into a tiny sparse
// ext2 image with an `/upper` root directory suitable for mounting as an OverlayFS lowerdir
// delta disk (`/mnt/l<k>/upper`). Avoids rebuilding the full stage rootfs after COPY/ADD.
vfs_build_ext2_delta_to_file :: proc(
	tree: ^VFS_Tree,
	changed: ^map[string]bool,
	out_path: string,
	allocator := context.allocator,
) -> bool {
	if changed == nil || len(changed) == 0 {
		return false
	}

	paths := make([]string, len(changed), allocator)
	defer delete(paths, allocator)
	pi := 0
	for k in changed {
		paths[pi] = k
		pi += 1
	}
	slice.sort_by(paths, path_less_tree_order)

	// Compute exact data blocks and inode count for the delta subset.
	used_data_blocks: u64 = 4
	used_inodes: u64 = 16
	parts_buf := make([dynamic]string, 0, 16, allocator)
	defer delete(parts_buf)

	for p in paths {
		clear(&parts_buf)
		rest := p
		for seg in strings.split_iterator(&rest, "/") {
			if len(seg) > 0 do append(&parts_buf, seg)
		}
		nid, found := vfs_lookup_parts(tree, parts_buf[:], false)
		if !found do continue
		n := &tree.nodes[nid]
		used_inodes += u64(len(parts_buf)) + 1
		if n.kind == .File {
			blks := (u64(len(n.data)) + u64(BLOCK_SIZE) - 1) / u64(BLOCK_SIZE)
			used_data_blocks += blks + (blks / u64(PTRS_PER_BLOCK)) + 2
		} else if n.kind == .Symlink && len(n.target) > FAST_SYMLINK_MAX {
			used_data_blocks += 2
		} else if n.kind == .Dir {
			used_data_blocks += 1
		}
	}
	size_mib, ipg := compute_ext2_geometry(u32(min(used_data_blocks, u64(max(u32)))), u32(min(used_inodes, u64(max(u32)))), 4, 25)

	cpath := strings.clone_to_cstring(out_path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.RDWR, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)

	b: Builder
	if !builder_init_file_with_geometry(&b, fd, size_mib, ipg, allocator) {
		return false
	}
	defer builder_destroy(&b)

	if _, ok := add_dir(&b, "upper", 0o755, 0, 0, 0); !ok {
		return false
	}
	ancestor_buf := make([dynamic]u8, 0, 256, allocator)
	defer delete(ancestor_buf)
	for p in paths {
		clear(&parts_buf)
		rest := p
		for seg in strings.split_iterator(&rest, "/") {
			if len(seg) > 0 do append(&parts_buf, seg)
		}
		// Preserve exact ancestor directory mode/uid/gid/mtime from `tree` so OverlayFS
		// lowerdir merges never reset existing parent permissions (e.g. /tmp 01777 or non-root dirs).
		if len(parts_buf) > 1 {
			for d := 1; d < len(parts_buf); d += 1 {
				if aid, aok := vfs_lookup_parts(tree, parts_buf[:d], false); aok {
					an := &tree.nodes[aid]
					if an.kind == .Dir {
						apath := fmt.aprintf("upper/%s", strings.join(parts_buf[:d], "/", context.temp_allocator), allocator = context.temp_allocator)
						if _, dok := add_dir(&b, apath, an.mode, an.uid, an.gid, an.mtime, an.mtime_nsec); !dok do return false
					}
				}
			}
		}
		nid, found := vfs_lookup_parts(tree, parts_buf[:], false)
		if !found do continue
		n := &tree.nodes[nid]
		upath := fmt.aprintf("upper/%s", p, allocator = allocator)
		defer delete(upath, allocator)
		switch n.kind {
		case .Dir:
			if _, ok := add_dir(&b, upath, n.mode, n.uid, n.gid, n.mtime, n.mtime_nsec); !ok do return false
		case .File:
			if _, ok := add_file(&b, upath, n.data, n.mode, n.uid, n.gid, n.mtime, n.mtime_nsec); !ok do return false
		case .Symlink:
			if _, ok := add_symlink(&b, upath, n.target, n.uid, n.gid, n.mtime, n.mtime_nsec); !ok do return false
		case .Whiteout, .Free:
		}
	}
	return finish_to_file(&b)
}

// Detects whether `data` is a raw, gzip-compressed, or zstd-compressed tar archive.
is_tar_archive :: proc(data: []u8, allocator := context.allocator) -> bool {
	if len(data) < 4 {
		return false
	}
	tar_data, enc, owned, ok := decompress_layer_bytes(data, allocator)
	if !ok {
		return false
	}
	defer if owned {
		delete(tar_data, allocator)
	}
	if len(tar_data) < 512 {
		return false
	}
	hdr := tar_data[:512]
	if is_zero_block(hdr) {
		return enc != .Raw
	}
	// Check POSIX ustar or GNU tar magic at bytes 257..262.
	magic := string(hdr[257:263])
	if magic == "ustar\x00" || magic == "ustar " {
		return true
	}
	// Fall back to validating classic v7 tar header checksum.
	stored := parse_tar_octal(hdr[148:156])
	if stored == 0 {
		return false
	}
	sum: u64 = 0
	for i in 0 ..< 512 {
		if i >= 148 && i < 156 {
			sum += u64(' ')
		} else {
			sum += u64(hdr[i])
		}
	}
	return sum == stored
}
