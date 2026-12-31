package ext2

import "core:c"
import "core:encoding/endian"
import "core:mem"
import "core:strings"
import "core:sys/posix"

BLOCK_SIZE       :: u32(4096)
INODE_SIZE       :: u32(256)
BLOCKS_PER_GROUP :: u32(BLOCK_SIZE * 8) // 32768 blocks = 128 MiB per block group
INODES_PER_GROUP :: u32(4096)           // 256 blocks of inode table per group
INODE_TBL_BLOCKS :: u32((INODES_PER_GROUP * INODE_SIZE) / BLOCK_SIZE)

EXT2_MAGIC       :: u16(0xEF53)
EXT2_ROOT_INO    :: u32(2)
EXT2_FIRST_INO   :: u32(11)
EXT2_VALID_FS    :: u16(1)
EXT2_ERRORS_CONT :: u16(1)

EXT2_FEATURE_INCOMPAT_FILETYPE     :: u32(0x0002)
EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER :: u32(0x0001)
EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE  :: u32(0x0040)
EXT4_INODE_EXTRA_ISIZE              :: u16(32)

// POSIX file mode bits
S_IFMT  :: u16(0o170000)
S_IFLNK :: u16(0o120000)
S_IFREG :: u16(0o100000)
S_IFDIR :: u16(0o040000)
S_IFCHR :: u16(0o020000)

// Directory entry file_type values (EXT2_FT_*)
FT_UNKNOWN :: u8(0)
FT_REG     :: u8(1)
FT_DIR     :: u8(2)
FT_SYMLINK :: u8(7)

DIRECT_BLOCKS    :: u32(12)
PTRS_PER_BLOCK   :: u32(BLOCK_SIZE / 4) // 1024 u32 block pointers per 4 KiB block
// Linux ext4_iget() requires fast symlinks (i_blocks == 0) to leave room for a trailing NUL
// byte inside i_block[60] (i_size < sizeof(i_data) = 60), rejecting exact 60-byte fast symlinks
// with -EFSCORRUPTED (EUCLEAN / "Structure needs cleaning").
FAST_SYMLINK_MAX :: 59

Dir_Child :: struct {
	name:      string,
	ino:       u32,
	file_type: u8,
}

Inode_Meta :: struct {
	ino:         u32,
	parent_ino:  u32,
	mode:        u16,
	uid:         u16,
	gid:         u16,
	mtime:       u32,
	mtime_nsec:  u32,
	size:        u32,
	links_count: u16,
	is_dir:      bool,
	children:    [dynamic]Dir_Child,
}

Group_Info :: struct {
	block_bitmap_blk: u32,
	inode_bitmap_blk: u32,
	inode_table_blk:  u32,
	free_blocks:      u16,
	free_inodes:      u16,
	used_dirs:        u16,
	first_data_blk:   u32,
	blocks_in_group:  u32,
	next_block_bit:   u32,
	next_inode_bit:   u32,
}

// Cross-file 1 MiB contiguous block write-coalescing buffer for sparse file-backed images.
WRITE_BUF_BLOCKS :: u32(256)

Builder :: struct {
	img:              []u8, // non-nil in in-memory mode; nil in sparse file-backed mode
	fd:               posix.FD,
	is_file_backed:   bool,
	total_blocks:     u32,
	total_inodes:     u32,
	inodes_per_group: u32,
	inode_tbl_blocks: u32,
	num_groups:       u32,
	gdt_blocks:       u32,
	groups:           [dynamic]Group_Info,
	block_bitmaps:    []u8, // num_groups * BLOCK_SIZE
	inode_bitmaps:    []u8, // num_groups * BLOCK_SIZE
	inodes:           [dynamic]Inode_Meta, // indexed by ino - 1
	raw_inodes:       [dynamic][INODE_SIZE]u8, // indexed by ino - 1 (flushed once in finish)
	path_to_ino:      map[string]u32,
	next_alloc_group: u32,
	write_buf:        []u8, // WRITE_BUF_BLOCKS * BLOCK_SIZE when is_file_backed
	write_buf_start:  u32,
	write_buf_count:  u32,
	allocator:        mem.Allocator,
}

@(private)
is_power_of :: proc(n, base: u32) -> bool {
	if n == 0 {
		return false
	}
	v := n
	for v > 1 {
		if v % base != 0 {
			return false
		}
		v /= base
	}
	return true
}

@(private)
has_super_backup :: proc(g: u32) -> bool {
	return g == 0 || g == 1 || is_power_of(g, 3) || is_power_of(g, 5) || is_power_of(g, 7)
}

@(private)
group_bitmap_set :: proc(bitmaps: []u8, g: u32, bit_idx: u32) {
	byte_off := int(g) * int(BLOCK_SIZE) + int(bit_idx >> 3)
	bitmaps[byte_off] |= u8(1) << (bit_idx & 7)
}

@(private)
group_bitmap_is_set :: proc(bitmaps: []u8, g: u32, bit_idx: u32) -> bool {
	byte_off := int(g) * int(BLOCK_SIZE) + int(bit_idx >> 3)
	return (bitmaps[byte_off] & (u8(1) << (bit_idx & 7))) != 0
}

@(private)
pwrite_all :: proc(fd: posix.FD, data: []u8, offset: i64) -> bool {
	written := 0
	for written < len(data) {
		rem := len(data) - written
		n := posix.pwrite(fd, raw_data(data[written:]), c.size_t(rem), posix.off_t(offset + i64(written)))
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
sink_flush_write_buf :: proc(b: ^Builder) -> bool {
	if !b.is_file_backed || b.write_buf_count == 0 {
		return true
	}
	byte_len := int(b.write_buf_count) * int(BLOCK_SIZE)
	ok := pwrite_all(b.fd, b.write_buf[:byte_len], i64(b.write_buf_start) * i64(BLOCK_SIZE))
	b.write_buf_count = 0
	return ok
}

@(private)
sink_write_at :: proc(b: ^Builder, offset: i64, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	if b.is_file_backed {
		if !sink_flush_write_buf(b) {
			return false
		}
		return pwrite_all(b.fd, data, offset)
	}
	off := int(offset)
	copy(b.img[off : off + len(data)], data)
	return true
}

// Writes one block (or partial tail <= BLOCK_SIZE) to the backing sink.
// In sparse file-backed mode, skips all-zero blocks via NEON SIMD so they stay 0-byte APFS holes.
// Contiguous non-zero blocks are coalesced across files into 1 MiB sequential pwrite batches.
@(private)
sink_write_block_sparse :: proc(b: ^Builder, blk: u32, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	if b.is_file_backed {
		if block_is_all_zero(data) {
			return true
		}
		if b.write_buf_count > 0 && (blk != b.write_buf_start + b.write_buf_count || b.write_buf_count >= WRITE_BUF_BLOCKS) {
			if !sink_flush_write_buf(b) {
				return false
			}
		}
		if b.write_buf_count == 0 {
			b.write_buf_start = blk
		}
		dst_off := int(b.write_buf_count) * int(BLOCK_SIZE)
		copy(b.write_buf[dst_off : dst_off + len(data)], data)
		if len(data) < int(BLOCK_SIZE) {
			mem.zero(&b.write_buf[dst_off + len(data)], int(BLOCK_SIZE) - len(data))
		}
		b.write_buf_count += 1
		return true
	}
	off := int(blk) * int(BLOCK_SIZE)
	copy(b.img[off : off + len(data)], data)
	return true
}

// Initializes a new ext2 image builder with the requested size in MiB (minimum 4 MiB).
builder_init :: proc(b: ^Builder, size_mib: u32, allocator := context.allocator) -> bool {
	return builder_init_with_geometry(b, size_mib, INODES_PER_GROUP, allocator)
}

// Initializes a new ext2 image builder with explicit size (MiB, >= 4) and inodes_per_group
// (multiple of 32, between 32 and BLOCK_SIZE * 8 = 32768).
builder_init_with_geometry :: proc(
	b: ^Builder,
	size_mib: u32,
	inodes_per_group := INODES_PER_GROUP,
	allocator := context.allocator,
) -> bool {
	return builder_init_internal(b, size_mib, inodes_per_group, -1, false, allocator)
}

// Initializes a sparse file-backed ext2 builder that writes non-zero metadata and data blocks
// directly to `fd` via `ftruncate` + `pwrite`, avoiding multi-GiB in-memory image buffers.
// Caller retains ownership of `fd` and must close it after `finish_to_file` / `builder_destroy`.
builder_init_file_with_geometry :: proc(
	b: ^Builder,
	fd: posix.FD,
	size_mib: u32,
	inodes_per_group := INODES_PER_GROUP,
	allocator := context.allocator,
) -> bool {
	if fd < 0 {
		return false
	}
	return builder_init_internal(b, size_mib, inodes_per_group, fd, true, allocator)
}

@(private)
builder_init_internal :: proc(
	b: ^Builder,
	size_mib: u32,
	inodes_per_group: u32,
	fd: posix.FD,
	is_file_backed: bool,
	allocator: mem.Allocator,
) -> bool {
	if size_mib < 4 {
		return false
	}
	if inodes_per_group < 32 || inodes_per_group > BLOCK_SIZE * 8 || (inodes_per_group % 32) != 0 {
		return false
	}
	total_bytes := u64(size_mib) * 1024 * 1024
	total_blocks := u32(total_bytes / u64(BLOCK_SIZE))
	num_groups := (total_blocks + BLOCKS_PER_GROUP - 1) / BLOCKS_PER_GROUP
	gdt_blocks := (num_groups * 32 + BLOCK_SIZE - 1) / BLOCK_SIZE
	itbl_blocks := (inodes_per_group * INODE_SIZE) / BLOCK_SIZE

	img_buf: []u8
	wbuf: []u8
	if is_file_backed {
		if posix.ftruncate(fd, posix.off_t(total_bytes)) != .OK {
			return false
		}
		wbuf = make([]u8, int(WRITE_BUF_BLOCKS) * int(BLOCK_SIZE), allocator)
	} else {
		img_buf = make([]u8, int(total_bytes), allocator)
	}

	b^ = Builder{
		img              = img_buf,
		fd               = fd,
		is_file_backed   = is_file_backed,
		total_blocks     = total_blocks,
		total_inodes     = num_groups * inodes_per_group,
		inodes_per_group = inodes_per_group,
		inode_tbl_blocks = itbl_blocks,
		num_groups       = num_groups,
		gdt_blocks       = gdt_blocks,
		groups           = make([dynamic]Group_Info, num_groups, allocator),
		block_bitmaps    = make([]u8, int(num_groups) * int(BLOCK_SIZE), allocator),
		inode_bitmaps    = make([]u8, int(num_groups) * int(BLOCK_SIZE), allocator),
		inodes           = make([dynamic]Inode_Meta, 0, 1024, allocator),
		raw_inodes       = make([dynamic][INODE_SIZE]u8, 0, 1024, allocator),
		path_to_ino      = make(map[string]u32, 1024, allocator),
		write_buf        = wbuf,
		allocator        = allocator,
	}

	// Lay out each block group's metadata and mark metadata + padding bits used.
	for g in u32(0) ..< num_groups {
		g_start := g * BLOCKS_PER_GROUP
		rem := total_blocks - g_start
		g_blocks := min(rem, BLOCKS_PER_GROUP)

		cur := g_start
		if has_super_backup(g) {
			cur += 1 + gdt_blocks // Superblock block + GDT blocks
		}
		bbmp := cur
		ibmp := cur + 1
		itbl := cur + 2
		first_data := itbl + itbl_blocks
		if first_data >= g_start + g_blocks {
			builder_destroy(b)
			return false
		}

		meta_count := first_data - g_start
		b.groups[g] = Group_Info{
			block_bitmap_blk = bbmp,
			inode_bitmap_blk = ibmp,
			inode_table_blk  = itbl,
			free_blocks      = u16(g_blocks - meta_count),
			free_inodes      = u16(inodes_per_group),
			used_dirs        = 0,
			first_data_blk   = first_data,
			blocks_in_group  = g_blocks,
			next_block_bit   = meta_count,
			next_inode_bit   = u32(EXT2_FIRST_INO - 1) if g == 0 else u32(0),
		}

		for blk := u32(0); blk < meta_count; blk += 1 {
			group_bitmap_set(b.block_bitmaps, g, blk)
		}
		// Mark unused tail bits past g_blocks in the last group as allocated.
		for blk := g_blocks; blk < BLOCKS_PER_GROUP; blk += 1 {
			group_bitmap_set(b.block_bitmaps, g, blk)
		}
		// Mark unused tail bits past inodes_per_group in inode bitmap as allocated (e2fsck clean).
		for bit := inodes_per_group; bit < BLOCK_SIZE * 8; bit += 1 {
			group_bitmap_set(b.inode_bitmaps, g, bit)
		}
	}

	// Reserve inodes 1..10 in group 0 (inode 2 is root "/").
	for ino in u32(1) ..= (EXT2_FIRST_INO - 1) {
		group_bitmap_set(b.inode_bitmaps, 0, ino - 1)
		b.groups[0].free_inodes -= 1
		append(&b.inodes, Inode_Meta{ino = ino})
		append(&b.raw_inodes, [INODE_SIZE]u8{})
	}

	// Initialize root directory at inode 2.
	root := &b.inodes[EXT2_ROOT_INO - 1]
	root.ino = EXT2_ROOT_INO
	root.parent_ino = EXT2_ROOT_INO
	root.mode = S_IFDIR | 0o755
	root.links_count = 2
	root.is_dir = true
	root.children = make([dynamic]Dir_Child, 0, 32, allocator)
	b.groups[0].used_dirs += 1
	b.path_to_ino[""] = EXT2_ROOT_INO

	return true
}

builder_destroy :: proc(b: ^Builder) {
	for &inod in b.inodes {
		for ch in inod.children {
			delete(ch.name, b.allocator)
		}
		delete(inod.children)
	}
	delete(b.inodes)
	delete(b.raw_inodes)
	for k in b.path_to_ino {
		if len(k) > 0 {
			delete(k, b.allocator)
		}
	}
	delete(b.path_to_ino)
	delete(b.groups)
	delete(b.block_bitmaps, b.allocator)
	delete(b.inode_bitmaps, b.allocator)
	delete(b.write_buf, b.allocator)
	delete(b.img, b.allocator)
	b^ = Builder{}
}

@(private)
alloc_block :: proc(b: ^Builder) -> (u32, bool) {
	for attempt in u32(0) ..< b.num_groups {
		g := (b.next_alloc_group + attempt) % b.num_groups
		gi := &b.groups[g]
		if gi.free_blocks == 0 {
			continue
		}
		g_start := g * BLOCKS_PER_GROUP
		start_bit := gi.next_block_bit
		for bit := start_bit; bit < gi.blocks_in_group; bit += 1 {
			if !group_bitmap_is_set(b.block_bitmaps, g, bit) {
				group_bitmap_set(b.block_bitmaps, g, bit)
				gi.free_blocks -= 1
				gi.next_block_bit = bit + 1
				b.next_alloc_group = g
				return g_start + bit, true
			}
		}
	}
	return 0, false
}

@(private)
alloc_inode :: proc(b: ^Builder, is_dir: bool) -> (u32, bool) {
	for g in u32(0) ..< b.num_groups {
		gi := &b.groups[g]
		if gi.free_inodes == 0 {
			continue
		}
		start_bit := gi.next_inode_bit
		for bit := start_bit; bit < b.inodes_per_group; bit += 1 {
			if !group_bitmap_is_set(b.inode_bitmaps, g, bit) {
				group_bitmap_set(b.inode_bitmaps, g, bit)
				gi.free_inodes -= 1
				gi.next_inode_bit = bit + 1
				if is_dir {
					gi.used_dirs += 1
				}
				ino := g * b.inodes_per_group + bit + 1
				for u32(len(b.inodes)) < ino {
					append(&b.inodes, Inode_Meta{ino = u32(len(b.inodes) + 1)})
					append(&b.raw_inodes, [INODE_SIZE]u8{})
				}
				return ino, true
			}
		}
	}
	return 0, false
}

@(private)
inode_slice :: proc(b: ^Builder, ino: u32) -> []u8 {
	return b.raw_inodes[ino - 1][:]
}

@(private)
normalize_path :: proc(raw: string) -> (norm: string, ok: bool) {
	p := raw
	for {
		if strings.has_prefix(p, "./") {
			p = p[2:]
		} else if strings.has_prefix(p, "/") {
			p = p[1:]
		} else {
			break
		}
	}
	p = strings.trim_right(p, "/")
	if p == "." {
		return "", true
	}
	rest := p
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		seg := rest
		if slash >= 0 {
			seg = rest[:slash]
			rest = rest[slash + 1:]
		} else {
			rest = ""
		}
		if seg == ".." || seg == "." || len(seg) == 0 {
			return "", false
		}
		for i in 0 ..< len(seg) {
			if seg[i] == 0 {
				return "", false
			}
		}
	}
	return p, true
}

@(private)
split_parent_name :: proc(norm: string) -> (parent: string, name: string) {
	idx := strings.last_index_byte(norm, '/')
	if idx < 0 {
		return "", norm
	}
	return norm[:idx], norm[idx + 1:]
}

@(private)
add_child_unique :: proc(b: ^Builder, parent_ino: u32, name: string, child_ino: u32, file_type: u8) {
	p := &b.inodes[parent_ino - 1]
	for &ch in p.children {
		if ch.name == name {
			ch.ino = child_ino
			ch.file_type = file_type
			return
		}
	}
	append(&p.children, Dir_Child{
		name      = strings.clone(name, b.allocator),
		ino       = child_ino,
		file_type = file_type,
	})
}

// Fast unchecked child append used when emitting from VFS_Tree (which already guarantees unique names).
@(private)
add_child_direct :: proc(b: ^Builder, parent_ino: u32, name: string, child_ino: u32, file_type: u8) {
	p := &b.inodes[parent_ino - 1]
	append(&p.children, Dir_Child{
		name      = strings.clone(name, b.allocator),
		ino       = child_ino,
		file_type = file_type,
	})
}

// Encodes an ext4 32-bit extra timestamp field following Linux's ext4_encode_extra_time:
// bits [31:2] store nanoseconds (0..999_999_999), bits [1:0] store 2-bit epoch extension.
@(private)
ext4_encode_extra_time :: proc(sec: i64, nsec: u32) -> u32 {
	clamped_nsec := nsec if nsec < 1_000_000_000 else u32(999_999_999)
	epoch := u32(u64(sec - i64(i32(sec))) >> 32) & u32(0x3)
	return ((clamped_nsec & 0x3FFF_FFFF) << 2) | epoch
}

// Decodes an ext4 32-bit raw timestamp + 32-bit extra timestamp field into 64-bit seconds + nanoseconds.
@(private)
ext4_decode_extra_time :: proc(raw_sec: u32, extra: u32) -> (sec: i64, nsec: u32) {
	epoch := u64(extra & 0x3)
	sec = i64(i32(raw_sec)) + i64(epoch << 32)
	nsec = extra >> 2
	if nsec >= 1_000_000_000 {
		nsec = 0
	}
	return sec, nsec
}

@(private)
write_inode_common :: proc(raw: []u8, m: ^Inode_Meta, sector_blocks: u32) {
	endian.put_u16(raw[0:2], .Little, m.mode)
	endian.put_u16(raw[2:4], .Little, m.uid)
	endian.put_u32(raw[4:8], .Little, m.size)
	endian.put_u32(raw[8:12], .Little, m.mtime)  // i_atime
	endian.put_u32(raw[12:16], .Little, m.mtime) // i_ctime
	endian.put_u32(raw[16:20], .Little, m.mtime) // i_mtime
	endian.put_u32(raw[20:24], .Little, 0)       // i_dtime
	endian.put_u16(raw[24:26], .Little, m.gid)
	endian.put_u16(raw[26:28], .Little, m.links_count)
	endian.put_u32(raw[28:32], .Little, sector_blocks)
	endian.put_u32(raw[32:36], .Little, 0)       // i_flags

	// Ext4 256-byte inode extra fields (offsets 128..160, i_extra_isize = 32):
	//   128..130: i_extra_isize (32)
	//   130..132: i_checksum_hi (0)
	//   132..136: i_ctime_extra
	//   136..140: i_mtime_extra
	//   140..144: i_atime_extra
	//   144..148: i_crtime
	//   148..152: i_crtime_extra
	//   152..156: i_version_hi (0)
	//   156..160: i_projid (0)
	if len(raw) >= 128 + int(EXT4_INODE_EXTRA_ISIZE) {
		extra_time := ext4_encode_extra_time(i64(m.mtime), m.mtime_nsec)
		endian.put_u16(raw[128:130], .Little, EXT4_INODE_EXTRA_ISIZE)
		endian.put_u16(raw[130:132], .Little, 0)          // i_checksum_hi
		endian.put_u32(raw[132:136], .Little, extra_time) // i_ctime_extra
		endian.put_u32(raw[136:140], .Little, extra_time) // i_mtime_extra
		endian.put_u32(raw[140:144], .Little, extra_time) // i_atime_extra
		endian.put_u32(raw[144:148], .Little, m.mtime)    // i_crtime
		endian.put_u32(raw[148:152], .Little, extra_time) // i_crtime_extra
		endian.put_u32(raw[152:156], .Little, 0)          // i_version_hi
		endian.put_u32(raw[156:160], .Little, 0)          // i_projid
	}
}

// Writes payload bytes to newly allocated direct, single-indirect, and double-indirect blocks.
// Coalesces contiguous non-zero blocks into batched pwrite calls and skips all-zero blocks via NEON.
@(private)
write_inode_data :: proc(b: ^Builder, ino: u32, data: []u8) -> (sector_blocks: u32, ok: bool) {
	raw := inode_slice(b, ino)
	if len(data) == 0 {
		return 0, true
	}
	if u64(len(data)) > u64(max(u32)) {
		return 0, false
	}

	num_data_blks_u64 := (u64(len(data)) + u64(BLOCK_SIZE) - 1) / u64(BLOCK_SIZE)
	max_supported := u64(DIRECT_BLOCKS) + u64(PTRS_PER_BLOCK) + u64(PTRS_PER_BLOCK) * u64(PTRS_PER_BLOCK)
	if num_data_blks_u64 > max_supported {
		return 0, false
	}
	num_data_blks := u32(num_data_blks_u64)

	total_4k_blks: u32 = 0
	s_ind_blk: u32 = 0
	d_ind_blk: u32 = 0
	cur_d_l1: u32 = max(u32)
	cur_d_l2_blk: u32 = 0

	s_ind_buf: [BLOCK_SIZE]u8
	d_ind_buf: [BLOCK_SIZE]u8
	d_l2_buf: [BLOCK_SIZE]u8
	has_s_ind := false
	has_d_ind := false
	has_d_l2 := false

	// Large payloads (>= 64 KiB) stream zero-copy via direct 1 MiB contiguous pwrite runs;
	// smaller payloads (< 64 KiB, including tiny files and dir blocks) coalesce across files in b.write_buf.
	use_direct_runs := b.is_file_backed && len(data) >= 64 * 1024
	MAX_COALESCE_BLOCKS :: u32(256)
	run_start_blk: u32 = 0
	run_data_off := 0
	run_blocks: u32 = 0

	flush_run :: proc(b: ^Builder, data: []u8, start_blk: u32, data_off: int, blocks: u32) -> bool {
		if blocks == 0 {
			return true
		}
		if !sink_flush_write_buf(b) {
			return false
		}
		byte_len := int(blocks) * int(BLOCK_SIZE)
		return pwrite_all(b.fd, data[data_off : data_off + byte_len], i64(start_blk) * i64(BLOCK_SIZE))
	}

	for idx := u32(0); idx < num_data_blks; idx += 1 {
		dblk, bok := alloc_block(b)
		if !bok {
			return 0, false
		}
		total_4k_blks += 1

		src_off := int(idx) * int(BLOCK_SIZE)
		src_end := min(src_off + int(BLOCK_SIZE), len(data))
		blk_src := data[src_off:src_end]

		if use_direct_runs {
			if block_is_all_zero(blk_src) {
				if !flush_run(b, data, run_start_blk, run_data_off, run_blocks) {
					return 0, false
				}
				run_blocks = 0
			} else if len(blk_src) == int(BLOCK_SIZE) {
				if run_blocks > 0 && dblk == run_start_blk + run_blocks && run_blocks < MAX_COALESCE_BLOCKS {
					run_blocks += 1
				} else {
					if !flush_run(b, data, run_start_blk, run_data_off, run_blocks) {
						return 0, false
					}
					run_start_blk = dblk
					run_data_off = src_off
					run_blocks = 1
				}
			} else {
				if !flush_run(b, data, run_start_blk, run_data_off, run_blocks) {
					return 0, false
				}
				run_blocks = 0
				if !sink_write_block_sparse(b, dblk, blk_src) {
					return 0, false
				}
			}
		} else if b.is_file_backed {
			if !sink_write_block_sparse(b, dblk, blk_src) {
				return 0, false
			}
		} else {
			off := int(dblk) * int(BLOCK_SIZE)
			copy(b.img[off : off + len(blk_src)], blk_src)
		}

		if idx < DIRECT_BLOCKS {
			p_off := 40 + int(idx) * 4
			endian.put_u32(raw[p_off : p_off + 4], .Little, dblk)
		} else if idx < DIRECT_BLOCKS + PTRS_PER_BLOCK {
			if s_ind_blk == 0 {
				s_ind_blk, bok = alloc_block(b)
				if !bok {
					return 0, false
				}
				total_4k_blks += 1
				has_s_ind = true
				endian.put_u32(raw[40 + 12 * 4 : 40 + 13 * 4], .Little, s_ind_blk)
			}
			slot := idx - DIRECT_BLOCKS
			endian.put_u32(s_ind_buf[int(slot) * 4 : int(slot) * 4 + 4], .Little, dblk)
		} else {
			if d_ind_blk == 0 {
				d_ind_blk, bok = alloc_block(b)
				if !bok {
					return 0, false
				}
				total_4k_blks += 1
				has_d_ind = true
				endian.put_u32(raw[40 + 13 * 4 : 40 + 14 * 4], .Little, d_ind_blk)
			}
			rem := idx - (DIRECT_BLOCKS + PTRS_PER_BLOCK)
			l1 := rem / PTRS_PER_BLOCK
			l2 := rem % PTRS_PER_BLOCK
			if l1 != cur_d_l1 {
				if has_d_l2 {
					if !sink_write_block_sparse(b, cur_d_l2_blk, d_l2_buf[:]) {
						return 0, false
					}
					mem.zero(&d_l2_buf[0], int(BLOCK_SIZE))
				}
				cur_d_l2_blk, bok = alloc_block(b)
				if !bok {
					return 0, false
				}
				total_4k_blks += 1
				has_d_l2 = true
				endian.put_u32(d_ind_buf[int(l1) * 4 : int(l1) * 4 + 4], .Little, cur_d_l2_blk)
				cur_d_l1 = l1
			}
			endian.put_u32(d_l2_buf[int(l2) * 4 : int(l2) * 4 + 4], .Little, dblk)
		}
	}

	if use_direct_runs {
		if !flush_run(b, data, run_start_blk, run_data_off, run_blocks) {
			return 0, false
		}
	}
	if has_s_ind {
		if !sink_write_block_sparse(b, s_ind_blk, s_ind_buf[:]) {
			return 0, false
		}
	}
	if has_d_l2 {
		if !sink_write_block_sparse(b, cur_d_l2_blk, d_l2_buf[:]) {
			return 0, false
		}
	}
	if has_d_ind {
		if !sink_write_block_sparse(b, d_ind_blk, d_ind_buf[:]) {
			return 0, false
		}
	}

	return total_4k_blks * (BLOCK_SIZE / 512), true
}

// Ensures a directory exists at path (creating intermediate parents if needed)
// and updates its metadata.
add_dir :: proc(b: ^Builder, raw_path: string, perm: u16 = 0o755, uid: u16 = 0, gid: u16 = 0, mtime: u32 = 0, mtime_nsec: u32 = 0) -> (u32, bool) {
	norm, nok := normalize_path(raw_path)
	if !nok {
		return 0, false
	}
	if ino, exists := b.path_to_ino[norm]; exists {
		m := &b.inodes[ino - 1]
		m.mode = S_IFDIR | (perm & 0o7777)
		m.uid = uid
		m.gid = gid
		if mtime != 0 || mtime_nsec != 0 {
			m.mtime = mtime
			m.mtime_nsec = mtime_nsec
		}
		return ino, true
	}

	parent_path, name := split_parent_name(norm)
	parent_ino, pok := ensure_dir(b, parent_path)
	if !pok {
		return 0, false
	}

	ino, iok := alloc_inode(b, true)
	if !iok {
		return 0, false
	}
	m := &b.inodes[ino - 1]
	m.ino = ino
	m.parent_ino = parent_ino
	m.mode = S_IFDIR | (perm & 0o7777)
	m.uid = uid
	m.gid = gid
	m.mtime = mtime
	m.mtime_nsec = mtime_nsec
	m.links_count = 2
	m.is_dir = true
	m.children = make([dynamic]Dir_Child, 0, 8, b.allocator)

	b.inodes[parent_ino - 1].links_count += 1
	add_child_unique(b, parent_ino, name, ino, FT_DIR)
	b.path_to_ino[strings.clone(norm, b.allocator)] = ino
	return ino, true
}

@(private)
ensure_dir :: proc(b: ^Builder, norm_path: string) -> (u32, bool) {
	if ino, exists := b.path_to_ino[norm_path]; exists {
		return ino, true
	}
	return add_dir(b, norm_path, 0o755, 0, 0, 0)
}

add_file :: proc(b: ^Builder, raw_path: string, data: []u8, perm: u16 = 0o644, uid: u16 = 0, gid: u16 = 0, mtime: u32 = 0, mtime_nsec: u32 = 0) -> (u32, bool) {
	if u64(len(data)) > u64(max(u32)) {
		return 0, false
	}
	norm, nok := normalize_path(raw_path)
	if !nok || len(norm) == 0 {
		return 0, false
	}
	parent_path, name := split_parent_name(norm)
	parent_ino, pok := ensure_dir(b, parent_path)
	if !pok {
		return 0, false
	}

	ino, iok := alloc_inode(b, false)
	if !iok {
		return 0, false
	}
	m := &b.inodes[ino - 1]
	m.ino = ino
	m.parent_ino = parent_ino
	m.mode = S_IFREG | (perm & 0o7777)
	m.uid = uid
	m.gid = gid
	m.mtime = mtime
	m.mtime_nsec = mtime_nsec
	m.size = u32(len(data))
	m.links_count = 1

	sec_blks, dok := write_inode_data(b, ino, data)
	if !dok {
		return 0, false
	}
	write_inode_common(inode_slice(b, ino), m, sec_blks)
	add_child_unique(b, parent_ino, name, ino, FT_REG)

	if _, exists := b.path_to_ino[norm]; !exists {
		b.path_to_ino[strings.clone(norm, b.allocator)] = ino
	} else {
		b.path_to_ino[norm] = ino
	}
	return ino, true
}

add_symlink :: proc(b: ^Builder, raw_path: string, target: string, uid: u16 = 0, gid: u16 = 0, mtime: u32 = 0, mtime_nsec: u32 = 0) -> (u32, bool) {
	if u64(len(target)) > u64(max(u32)) {
		return 0, false
	}
	norm, nok := normalize_path(raw_path)
	if !nok || len(norm) == 0 {
		return 0, false
	}
	parent_path, name := split_parent_name(norm)
	parent_ino, pok := ensure_dir(b, parent_path)
	if !pok {
		return 0, false
	}

	ino, iok := alloc_inode(b, false)
	if !iok {
		return 0, false
	}
	m := &b.inodes[ino - 1]
	m.ino = ino
	m.parent_ino = parent_ino
	m.mode = S_IFLNK | 0o777
	m.uid = uid
	m.gid = gid
	m.mtime = mtime
	m.mtime_nsec = mtime_nsec
	m.size = u32(len(target))
	m.links_count = 1

	raw := inode_slice(b, ino)
	target_bytes := transmute([]u8)target
	sec_blks: u32 = 0
	if len(target_bytes) <= FAST_SYMLINK_MAX {
		// Fast symlink: stored directly in i_block[0..14] (bytes 40..100).
		copy(raw[40 : 40 + len(target_bytes)], target_bytes)
	} else {
		dok: bool
		sec_blks, dok = write_inode_data(b, ino, target_bytes)
		if !dok {
			return 0, false
		}
	}
	write_inode_common(raw, m, sec_blks)
	add_child_unique(b, parent_ino, name, ino, FT_SYMLINK)

	if _, exists := b.path_to_ino[norm]; !exists {
		b.path_to_ino[strings.clone(norm, b.allocator)] = ino
	} else {
		b.path_to_ino[norm] = ino
	}
	return ino, true
}

add_hardlink :: proc(b: ^Builder, raw_path: string, raw_target: string) -> bool {
	norm, nok := normalize_path(raw_path)
	target_norm, tnok := normalize_path(raw_target)
	if !nok || !tnok || len(norm) == 0 {
		return false
	}
	target_ino, ok := b.path_to_ino[target_norm]
	if !ok {
		return false
	}
	parent_path, name := split_parent_name(norm)
	parent_ino, pok := ensure_dir(b, parent_path)
	if !pok {
		return false
	}

	m := &b.inodes[target_ino - 1]
	m.links_count += 1
	// Update links_count in on-disk inode (offset 26).
	raw := inode_slice(b, target_ino)
	endian.put_u16(raw[26:28], .Little, m.links_count)

	ft := FT_REG
	if (m.mode & S_IFMT) == S_IFLNK {
		ft = FT_SYMLINK
	} else if m.is_dir {
		ft = FT_DIR
	}
	add_child_unique(b, parent_ino, name, target_ino, ft)
	if _, exists := b.path_to_ino[norm]; !exists {
		b.path_to_ino[strings.clone(norm, b.allocator)] = target_ino
	} else {
		b.path_to_ino[norm] = target_ino
	}
	return true
}

// Direct parent-inode emission helpers used by the single-pass OCI tree materializer.
@(private)
add_dir_under :: proc(b: ^Builder, parent_ino: u32, name: string, perm: u16, uid: u16, gid: u16, mtime: u32, mtime_nsec: u32 = 0) -> (u32, bool) {
	ino, iok := alloc_inode(b, true)
	if !iok {
		return 0, false
	}
	m := &b.inodes[ino - 1]
	m.ino = ino
	m.parent_ino = parent_ino
	m.mode = S_IFDIR | (perm & 0o7777)
	m.uid = uid
	m.gid = gid
	m.mtime = mtime
	m.mtime_nsec = mtime_nsec
	m.links_count = 2
	m.is_dir = true
	m.children = make([dynamic]Dir_Child, 0, 8, b.allocator)

	b.inodes[parent_ino - 1].links_count += 1
	add_child_direct(b, parent_ino, name, ino, FT_DIR)
	return ino, true
}

@(private)
add_file_under :: proc(b: ^Builder, parent_ino: u32, name: string, data: []u8, perm: u16, uid: u16, gid: u16, mtime: u32, mtime_nsec: u32 = 0) -> (u32, bool) {
	if u64(len(data)) > u64(max(u32)) {
		return 0, false
	}
	ino, iok := alloc_inode(b, false)
	if !iok {
		return 0, false
	}
	m := &b.inodes[ino - 1]
	m.ino = ino
	m.parent_ino = parent_ino
	m.mode = S_IFREG | (perm & 0o7777)
	m.uid = uid
	m.gid = gid
	m.mtime = mtime
	m.mtime_nsec = mtime_nsec
	m.size = u32(len(data))
	m.links_count = 1

	sec_blks, dok := write_inode_data(b, ino, data)
	if !dok {
		return 0, false
	}
	write_inode_common(inode_slice(b, ino), m, sec_blks)
	add_child_direct(b, parent_ino, name, ino, FT_REG)
	return ino, true
}

@(private)
add_symlink_under :: proc(b: ^Builder, parent_ino: u32, name: string, target: string, uid: u16, gid: u16, mtime: u32, mtime_nsec: u32 = 0) -> (u32, bool) {
	if u64(len(target)) > u64(max(u32)) {
		return 0, false
	}
	ino, iok := alloc_inode(b, false)
	if !iok {
		return 0, false
	}
	m := &b.inodes[ino - 1]
	m.ino = ino
	m.parent_ino = parent_ino
	m.mode = S_IFLNK | 0o777
	m.uid = uid
	m.gid = gid
	m.mtime = mtime
	m.mtime_nsec = mtime_nsec
	m.size = u32(len(target))
	m.links_count = 1

	raw := inode_slice(b, ino)
	target_bytes := transmute([]u8)target
	sec_blks: u32 = 0
	if len(target_bytes) <= FAST_SYMLINK_MAX {
		copy(raw[40 : 40 + len(target_bytes)], target_bytes)
	} else {
		dok: bool
		sec_blks, dok = write_inode_data(b, ino, target_bytes)
		if !dok {
			return 0, false
		}
	}
	write_inode_common(raw, m, sec_blks)
	add_child_direct(b, parent_ino, name, ino, FT_SYMLINK)
	return ino, true
}

@(private)
add_hardlink_under :: proc(b: ^Builder, parent_ino: u32, name: string, target_ino: u32) {
	m := &b.inodes[target_ino - 1]
	m.links_count += 1
	raw := inode_slice(b, target_ino)
	endian.put_u16(raw[26:28], .Little, m.links_count)
	ft := FT_REG
	if (m.mode & S_IFMT) == S_IFLNK {
		ft = FT_SYMLINK
	} else if m.is_dir {
		ft = FT_DIR
	}
	add_child_direct(b, parent_ino, name, target_ino, ft)
}

@(private)
align4 :: proc(v: int) -> int {
	return (v + 3) & ~int(3)
}

@(private)
flush_directory :: proc(b: ^Builder, m: ^Inode_Meta) -> bool {
	// Build packed 4 KiB directory blocks containing ".", "..", and all children.
	buf := make([dynamic]u8, 0, int(BLOCK_SIZE), b.allocator)
	defer delete(buf)

	blk_start := 0
	last_entry_off := -1
	resize(&buf, int(BLOCK_SIZE))
	cur := 0

	emit_entry := proc(buf: ^[dynamic]u8, blk_start: ^int, cur: ^int, last_entry_off: ^int, ino: u32, ft: u8, name: string) {
		name_len := min(len(name), 255)
		needed := align4(8 + name_len)
		blk_end := blk_start^ + int(BLOCK_SIZE)
		if cur^ + needed > blk_end {
			// Stretch previous entry's rec_len to fill current block, then start a new block.
			if last_entry_off^ >= 0 {
				rem := u16(blk_end - last_entry_off^)
				endian.put_u16(buf[last_entry_off^ + 4 : last_entry_off^ + 6], .Little, rem)
			}
			blk_start^ = blk_end
			cur^ = blk_start^
			last_entry_off^ = -1
			resize(buf, blk_start^ + int(BLOCK_SIZE))
		}
		off := cur^
		endian.put_u32(buf[off : off + 4], .Little, ino)
		endian.put_u16(buf[off + 4 : off + 6], .Little, u16(needed))
		buf[off + 6] = u8(name_len)
		buf[off + 7] = ft
		copy(buf[off + 8 : off + 8 + name_len], transmute([]u8)name[:name_len])
		last_entry_off^ = off
		cur^ += needed
	}

	emit_entry(&buf, &blk_start, &cur, &last_entry_off, m.ino, FT_DIR, ".")
	emit_entry(&buf, &blk_start, &cur, &last_entry_off, m.parent_ino, FT_DIR, "..")
	for ch in m.children {
		emit_entry(&buf, &blk_start, &cur, &last_entry_off, ch.ino, ch.file_type, ch.name)
	}

	// Stretch final entry to reach end of final block.
	if last_entry_off >= 0 {
		rem := u16(len(buf) - last_entry_off)
		endian.put_u16(buf[last_entry_off + 4 : last_entry_off + 6], .Little, rem)
	}

	m.size = u32(len(buf))
	sec_blks, ok := write_inode_data(b, m.ino, buf[:])
	if !ok {
		return false
	}
	write_inode_common(inode_slice(b, m.ino), m, sec_blks)
	return true
}

@(private)
write_superblock :: proc(dst: []u8, b: ^Builder, free_blocks, free_inodes: u32, block_group_nr: u16) {
	endian.put_u32(dst[0:4], .Little, b.total_inodes)
	endian.put_u32(dst[4:8], .Little, b.total_blocks)
	endian.put_u32(dst[8:12], .Little, 0)                      // s_r_blocks_count
	endian.put_u32(dst[12:16], .Little, free_blocks)           // s_free_blocks_count
	endian.put_u32(dst[16:20], .Little, free_inodes)           // s_free_inodes_count
	endian.put_u32(dst[20:24], .Little, 0)                     // s_first_data_block (0 for 4 KiB)
	endian.put_u32(dst[24:28], .Little, 2)                     // s_log_block_size (1024 << 2 = 4096)
	endian.put_u32(dst[28:32], .Little, 2)                     // s_log_frag_size
	endian.put_u32(dst[32:36], .Little, BLOCKS_PER_GROUP)      // s_blocks_per_group
	endian.put_u32(dst[36:40], .Little, BLOCKS_PER_GROUP)      // s_frags_per_group
	endian.put_u32(dst[40:44], .Little, b.inodes_per_group)    // s_inodes_per_group
	endian.put_u32(dst[44:48], .Little, 0)                     // s_mtime
	endian.put_u32(dst[48:52], .Little, 1)                     // s_wtime
	endian.put_u16(dst[52:54], .Little, 0)                     // s_mnt_count
	endian.put_u16(dst[54:56], .Little, 0xFFFF)                // s_max_mnt_count
	endian.put_u16(dst[56:58], .Little, EXT2_MAGIC)            // s_magic
	endian.put_u16(dst[58:60], .Little, EXT2_VALID_FS)         // s_state
	endian.put_u16(dst[60:62], .Little, EXT2_ERRORS_CONT)      // s_errors
	endian.put_u16(dst[62:64], .Little, 0)                     // s_minor_rev_level
	endian.put_u32(dst[64:68], .Little, 0)                     // s_lastcheck
	endian.put_u32(dst[68:72], .Little, 0)                     // s_checkinterval
	endian.put_u32(dst[72:76], .Little, 0)                     // s_creator_os (LINUX)
	endian.put_u32(dst[76:80], .Little, 1)                     // s_rev_level (DYNAMIC_REV)
	endian.put_u16(dst[80:82], .Little, 0)                     // s_def_resuid
	endian.put_u16(dst[82:84], .Little, 0)                     // s_def_resgid
	endian.put_u32(dst[84:88], .Little, EXT2_FIRST_INO)        // s_first_ino
	endian.put_u16(dst[88:90], .Little, u16(INODE_SIZE))       // s_inode_size
	endian.put_u16(dst[90:92], .Little, block_group_nr)        // s_block_group_nr
	endian.put_u32(dst[92:96], .Little, 0)                     // s_feature_compat
	endian.put_u32(dst[96:100], .Little, EXT2_FEATURE_INCOMPAT_FILETYPE)
	endian.put_u32(dst[100:104], .Little, EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER | EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE)
	// Deterministic non-zero UUID ("DOKAR-EXT2-ROOT0")
	uuid := [16]u8{0x44, 0x4F, 0x4B, 0x41, 0x52, 0x2D, 0x45, 0x58, 0x54, 0x32, 0x2D, 0x52, 0x4F, 0x4F, 0x54, 0x30}
	copy(dst[104:120], uuid[:])
	vol := "dokar"
	copy(dst[120 : 120 + len(vol)], transmute([]u8)vol)
	// Ext4 extra inode size fields in struct ext4_super_block:
	//   0x15C (348..350): s_min_extra_isize
	//   0x15E (350..352): s_want_extra_isize
	endian.put_u16(dst[348:350], .Little, EXT4_INODE_EXTRA_ISIZE)
	endian.put_u16(dst[350:352], .Little, EXT4_INODE_EXTRA_ISIZE)
}

// Flushes all directories, bitmaps, populated inode tables, superblock(s), and GDTs to the sink.
@(private)
finish_common :: proc(b: ^Builder) -> bool {
	// Flush every directory inode.
	for &m in b.inodes {
		if m.is_dir {
			if !flush_directory(b, &m) {
				return false
			}
		}
	}

	total_free_blocks: u32 = 0
	total_free_inodes: u32 = 0
	for g in b.groups {
		total_free_blocks += u32(g.free_blocks)
		total_free_inodes += u32(g.free_inodes)
	}

	// Flush per-group block and inode bitmaps.
	for g in u32(0) ..< b.num_groups {
		gi := b.groups[g]
		bm_off := int(g) * int(BLOCK_SIZE)
		if !sink_write_block_sparse(b, gi.block_bitmap_blk, b.block_bitmaps[bm_off : bm_off + int(BLOCK_SIZE)]) {
			return false
		}
		if !sink_write_block_sparse(b, gi.inode_bitmap_blk, b.inode_bitmaps[bm_off : bm_off + int(BLOCK_SIZE)]) {
			return false
		}
	}
	if !sink_flush_write_buf(b) {
		return false
	}

	// Flush only populated inode table slices per group (unallocated trailing inode blocks stay sparse holes).
	num_alloc_inodes := u32(len(b.raw_inodes))
	for g in u32(0) ..< b.num_groups {
		g_first_ino := g * b.inodes_per_group
		if g_first_ino >= num_alloc_inodes {
			break
		}
		count := min(b.inodes_per_group, num_alloc_inodes - g_first_ino)
		if count == 0 {
			continue
		}
		raw_bytes := mem.slice_to_bytes(b.raw_inodes[g_first_ino : g_first_ino + count])
		itbl_off := i64(b.groups[g].inode_table_blk) * i64(BLOCK_SIZE)
		if !sink_write_at(b, itbl_off, raw_bytes) {
			return false
		}
	}

	// Build GDT table once (num_groups * 32 bytes) and write to primary + backup groups.
	gdt_buf := make([]u8, int(b.num_groups) * 32, b.allocator)
	defer delete(gdt_buf, b.allocator)
	for dg in u32(0) ..< b.num_groups {
		gi := b.groups[dg]
		off := int(dg) * 32
		endian.put_u32(gdt_buf[off + 0 : off + 4], .Little, gi.block_bitmap_blk)
		endian.put_u32(gdt_buf[off + 4 : off + 8], .Little, gi.inode_bitmap_blk)
		endian.put_u32(gdt_buf[off + 8 : off + 12], .Little, gi.inode_table_blk)
		endian.put_u16(gdt_buf[off + 12 : off + 14], .Little, gi.free_blocks)
		endian.put_u16(gdt_buf[off + 14 : off + 16], .Little, gi.free_inodes)
		endian.put_u16(gdt_buf[off + 16 : off + 18], .Little, gi.used_dirs)
	}

	// Write primary superblock at byte 1024 and primary GDT at block 1,
	// plus sparse backups in qualifying groups.
	sb_buf: [1024]u8
	for g in u32(0) ..< b.num_groups {
		if !has_super_backup(g) {
			continue
		}
		mem.zero(&sb_buf[0], len(sb_buf))
		write_superblock(sb_buf[:], b, total_free_blocks, total_free_inodes, u16(g))
		sb_off := i64(1024) if g == 0 else i64(g * BLOCKS_PER_GROUP) * i64(BLOCK_SIZE)
		if !sink_write_at(b, sb_off, sb_buf[:]) {
			return false
		}

		gdt_blk := u32(1) if g == 0 else g * BLOCKS_PER_GROUP + 1
		gdt_off := i64(gdt_blk) * i64(BLOCK_SIZE)
		if !sink_write_at(b, gdt_off, gdt_buf) {
			return false
		}
	}
	return true
}

// Finalizes an in-memory ext2 Builder and returns a slice referencing b.img (valid until builder_destroy).
finish :: proc(b: ^Builder) -> ([]u8, bool) {
	if b.is_file_backed {
		return nil, false
	}
	if !finish_common(b) {
		return nil, false
	}
	return b.img, true
}

// Finalizes a sparse file-backed ext2 Builder directly to b.fd.
finish_to_file :: proc(b: ^Builder) -> bool {
	if !b.is_file_backed {
		return false
	}
	return finish_common(b)
}

// Creates a fresh sparse ext2 disk image pre-populated with `/upper` and `/work` directories
// for Linux OverlayFS writable upperdir mounts (< 1 MiB actual APFS blocks, < 1 ms creation).
create_sparse_overlay_upper_disk :: proc(path: string, size_mib: u32 = 4096, allocator := context.allocator) -> bool {
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	fd := posix.open(cpath, {.RDWR, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)

	b: Builder
	if !builder_init_file_with_geometry(&b, fd, size_mib, INODES_PER_GROUP, allocator) {
		return false
	}
	defer builder_destroy(&b)

	if _, ok := add_dir(&b, "/upper", 0o755); !ok do return false
	if _, ok := add_dir(&b, "/work", 0o755); !ok do return false
	return finish_to_file(&b)
}
