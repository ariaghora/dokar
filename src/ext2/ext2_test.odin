package ext2

import "core:compress/deflate"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private)
read_u16le :: proc(img: []u8, off: int) -> u16 {
	v, _ := endian.get_u16(img[off : off + 2], .Little)
	return v
}

@(private)
read_u32le :: proc(img: []u8, off: int) -> u32 {
	v, _ := endian.get_u32(img[off : off + 4], .Little)
	return v
}

@(private)
read_inode_raw :: proc(img: []u8, ino: u32) -> []u8 {
	ipg := read_u32le(img, 1024 + 40)
	if ipg == 0 {
		ipg = INODES_PER_GROUP
	}
	g := (ino - 1) / ipg
	idx := (ino - 1) % ipg
	gdt_off := int(BLOCK_SIZE) + int(g) * 32
	itbl_blk := read_u32le(img, gdt_off + 8)
	off := int(itbl_blk) * int(BLOCK_SIZE) + int(idx) * int(INODE_SIZE)
	return img[off : off + int(INODE_SIZE)]
}

@(private)
read_file_via_inode :: proc(img: []u8, ino: u32, allocator := context.allocator) -> []u8 {
	raw := read_inode_raw(img, ino)
	size := int(read_u32le(raw, 4))
	out := make([]u8, size, allocator)
	num_blks := (u32(size) + BLOCK_SIZE - 1) / BLOCK_SIZE

	for idx := u32(0); idx < num_blks; idx += 1 {
		blk: u32 = 0
		if idx < DIRECT_BLOCKS {
			blk = read_u32le(raw, 40 + int(idx) * 4)
		} else if idx < DIRECT_BLOCKS + PTRS_PER_BLOCK {
			s_blk := read_u32le(raw, 40 + 12 * 4)
			slot := idx - DIRECT_BLOCKS
			blk = read_u32le(img, int(s_blk) * int(BLOCK_SIZE) + int(slot) * 4)
		} else {
			d_blk := read_u32le(raw, 40 + 13 * 4)
			rem := idx - (DIRECT_BLOCKS + PTRS_PER_BLOCK)
			l1 := rem / PTRS_PER_BLOCK
			l2 := rem % PTRS_PER_BLOCK
			l2_blk := read_u32le(img, int(d_blk) * int(BLOCK_SIZE) + int(l1) * 4)
			blk = read_u32le(img, int(l2_blk) * int(BLOCK_SIZE) + int(l2) * 4)
		}
		dst_off := int(idx) * int(BLOCK_SIZE)
		dst_end := min(dst_off + int(BLOCK_SIZE), size)
		src_off := int(blk) * int(BLOCK_SIZE)
		copy(out[dst_off:dst_end], img[src_off : src_off + (dst_end - dst_off)])
	}
	return out
}

@(private)
lookup_dir_child :: proc(img: []u8, dir_ino: u32, want_name: string) -> (child_ino: u32, ft: u8, found: bool) {
	dir_bytes := read_file_via_inode(img, dir_ino)
	defer delete(dir_bytes)

	pos := 0
	for pos + 8 <= len(dir_bytes) {
		ino := read_u32le(dir_bytes, pos)
		rec_len := int(read_u16le(dir_bytes, pos + 4))
		name_len := int(dir_bytes[pos + 6])
		file_type := dir_bytes[pos + 7]
		if rec_len < 8 || pos + rec_len > len(dir_bytes) {
			break
		}
		if ino != 0 && string(dir_bytes[pos + 8 : pos + 8 + name_len]) == want_name {
			return ino, file_type, true
		}
		pos += rec_len
	}
	return 0, 0, false
}

@(test)
test_ext2_superblock_bitmaps_symlinks_hardlinks_and_double_indirect :: proc(t: ^testing.T) {
	b: Builder
	// 12 MiB image — big enough to test a 4.2 MiB double-indirect file!
	testing.expect(t, builder_init(&b, 12), "builder_init 12 MiB")
	defer builder_destroy(&b)

	// 1. Small file, fast symlink (<=59B), exact 60B symlink (must be slow for Linux ext4), slow symlink (>60B), and hardlink.
	_, ok1 := add_file(&b, "/etc/hello.txt", transmute([]u8)string("dokar-ext2-ok\n"), 0o644)
	testing.expect(t, ok1, "add small file")
	_, ok2 := add_symlink(&b, "/bin/sh", "/bin/busybox")
	testing.expect(t, ok2, "add fast symlink")
	exact59_target := "/usr/share/postgresql/16/man/man7/ALTER_OPERATOR_FAMIL.7.gz"
	_, ok2_59 := add_symlink(&b, "/etc/alternatives/exact59.7.gz", exact59_target)
	testing.expect(t, ok2_59 && len(exact59_target) == 59, "add 59-byte fast symlink")
	exact60_target := "/usr/share/postgresql/16/man/man7/ALTER_OPERATOR_FAMILY.7.gz"
	_, ok2_60 := add_symlink(&b, "/etc/alternatives/ALTER_OPERATOR_FAMILY.7.gz", exact60_target)
	testing.expect(t, ok2_60 && len(exact60_target) == 60, "add 60-byte slow symlink")
	long_target := "/usr/local/share/very/long/symlink/target/path/exceeding/sixty/bytes/file.so"
	_, ok3 := add_symlink(&b, "/lib/long.so", long_target)
	testing.expect(t, ok3, "add slow symlink")
	testing.expect(t, add_hardlink(&b, "/etc/hello_link.txt", "/etc/hello.txt"), "add hardlink")

	// 2. Large file (4.2 MiB > 12*4K + 1024*4K = 4144 KiB) exercising double-indirect blocks!
	big_size := 4300 * 1024
	big_data := make([]u8, big_size)
	defer delete(big_data)
	for i in 0 ..< big_size {
		big_data[i] = u8((i * 31 + (i >> 12)) & 0xFF)
	}
	_, ok4 := add_file(&b, "/usr/big.bin", big_data, 0o755)
	testing.expect(t, ok4, "add 4.2 MiB double-indirect file")

	img, fok := finish(&b)
	testing.expect(t, fok, "finish ext2 image")
	testing.expect_value(t, len(img), 12 * 1024 * 1024)

	// Verify superblock invariants.
	sb := img[1024:2048]
	testing.expect_value(t, read_u16le(sb, 56), EXT2_MAGIC)
	testing.expect_value(t, read_u32le(sb, 24), u32(2)) // 4 KiB blocks
	testing.expect_value(t, read_u32le(sb, 76), u32(1)) // rev 1
	testing.expect_value(t, read_u16le(sb, 88), u16(256))
	testing.expect_value(t, read_u32le(sb, 100), EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER | EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE)
	testing.expect_value(t, read_u16le(sb, 348), EXT4_INODE_EXTRA_ISIZE) // s_min_extra_isize (0x15C)
	testing.expect_value(t, read_u16le(sb, 350), EXT4_INODE_EXTRA_ISIZE) // s_want_extra_isize (0x15E)

	// Verify block bitmap popcount matches total_blocks - free_blocks exactly.
	total_blks := read_u32le(sb, 4)
	free_blks := read_u32le(sb, 12)
	bbmp_blk := read_u32le(img, int(BLOCK_SIZE) + 0)
	bbmp := img[int(bbmp_blk) * int(BLOCK_SIZE) : int(bbmp_blk + 1) * int(BLOCK_SIZE)]
	set_bits_in_range: u32 = 0
	for bit := u32(0); bit < total_blks; bit += 1 {
		if (bbmp[bit >> 3] & (u8(1) << (bit & 7))) != 0 {
			set_bits_in_range += 1
		}
	}
	testing.expect_value(t, set_bits_in_range + free_blks, total_blks)

	// Walk directories from root inode 2 and verify exact contents.
	etc_ino, etc_ft, ok_etc := lookup_dir_child(img, EXT2_ROOT_INO, "etc")
	testing.expect(t, ok_etc && etc_ft == FT_DIR, "find /etc")
	hello_ino, hello_ft, ok_hello := lookup_dir_child(img, etc_ino, "hello.txt")
	link_ino, link_ft, ok_link := lookup_dir_child(img, etc_ino, "hello_link.txt")
	testing.expect(t, ok_hello && ok_link && hello_ft == FT_REG && link_ft == FT_REG, "find file & hardlink")
	testing.expect_value(t, hello_ino, link_ino)
	testing.expect_value(t, read_u16le(read_inode_raw(img, hello_ino), 26), u16(2)) // links_count == 2

	hello_read := read_file_via_inode(img, hello_ino)
	defer delete(hello_read)
	testing.expect_value(t, string(hello_read), "dokar-ext2-ok\n")

	// Verify fast symlink stored inline in i_block with i_blocks == 0.
	bin_ino, _, ok_bin := lookup_dir_child(img, EXT2_ROOT_INO, "bin")
	testing.expect(t, ok_bin, "find /bin")
	sh_ino, sh_ft, ok_sh := lookup_dir_child(img, bin_ino, "sh")
	testing.expect(t, ok_sh && sh_ft == FT_SYMLINK, "find /bin/sh")
	sh_raw := read_inode_raw(img, sh_ino)
	testing.expect_value(t, read_u32le(sh_raw, 28), u32(0)) // fast symlink uses 0 blocks
	testing.expect_value(t, string(sh_raw[40 : 40 + len("/bin/busybox")]), "/bin/busybox")

	// Verify 59-byte symlink stays fast (i_blocks == 0) while exact 60-byte symlink uses a data block
	// (i_blocks > 0) so Linux ext4 does not reject it with EUCLEAN ("Structure needs cleaning").
	alt_ino, _, ok_alt := lookup_dir_child(img, etc_ino, "alternatives")
	testing.expect(t, ok_alt, "find /etc/alternatives")
	s59_ino, s59_ft, ok_s59 := lookup_dir_child(img, alt_ino, "exact59.7.gz")
	testing.expect(t, ok_s59 && s59_ft == FT_SYMLINK, "find 59-byte symlink")
	testing.expect_value(t, read_u32le(read_inode_raw(img, s59_ino), 28), u32(0))
	s59_read := read_symlink_via_inode(img, s59_ino)
	defer delete(s59_read)
	testing.expect_value(t, s59_read, exact59_target)
	s60_ino, s60_ft, ok_s60 := lookup_dir_child(img, alt_ino, "ALTER_OPERATOR_FAMILY.7.gz")
	testing.expect(t, ok_s60 && s60_ft == FT_SYMLINK, "find 60-byte symlink")
	testing.expect(t, read_u32le(read_inode_raw(img, s60_ino), 28) > 0, "60-byte symlink must use data block (not fast symlink)")
	s60_read := read_symlink_via_inode(img, s60_ino)
	defer delete(s60_read)
	testing.expect_value(t, s60_read, exact60_target)

	// Verify slow symlink (>60 bytes) stored in data block.
	lib_ino, _, ok_lib := lookup_dir_child(img, EXT2_ROOT_INO, "lib")
	testing.expect(t, ok_lib, "find /lib")
	long_ino, long_ft, ok_long := lookup_dir_child(img, lib_ino, "long.so")
	testing.expect(t, ok_long && long_ft == FT_SYMLINK, "find /lib/long.so")
	long_read := read_file_via_inode(img, long_ino)
	defer delete(long_read)
	testing.expect_value(t, string(long_read), long_target)

	// Verify 4.2 MiB double-indirect file byte-for-byte.
	usr_ino, _, ok_usr := lookup_dir_child(img, EXT2_ROOT_INO, "usr")
	testing.expect(t, ok_usr, "find /usr")
	big_ino, _, ok_big := lookup_dir_child(img, usr_ino, "big.bin")
	testing.expect(t, ok_big, "find /usr/big.bin")
	big_read := read_file_via_inode(img, big_ino)
	defer delete(big_read)
	testing.expect_value(t, len(big_read), big_size)
	// Spot check start, single-indirect boundary, double-indirect boundary, and final byte.
	check_offsets := [6]int{0, 48 * 1024 - 1, 48 * 1024, 4144 * 1024 - 1, 4144 * 1024, big_size - 1}
	for pos in check_offsets {
		testing.expect_value(t, big_read[pos], big_data[pos])
	}
}

@(private)
append_tar_entry :: proc(tar: ^[dynamic]u8, name: string, typeflag: u8, data: []u8, linkname := "", mode := u32(0o644), uid := u32(0), gid := u32(0), mtime := u32(1700000000)) {
	hdr: [512]u8
	copy(hdr[0:100], transmute([]u8)name)
	// Octal fields: mode, uid, gid, size, mtime
	write_octal :: proc(dst: []u8, v: u64) {
		n := len(dst) - 1
		val := v
		dst[n] = 0
		for i := n - 1; i >= 0; i -= 1 {
			dst[i] = u8('0' + (val & 7))
			val >>= 3
		}
	}
	write_octal(hdr[100:108], u64(mode))
	write_octal(hdr[108:116], u64(uid))
	write_octal(hdr[116:124], u64(gid))
	write_octal(hdr[124:136], u64(len(data)))
	write_octal(hdr[136:148], u64(mtime))
	hdr[156] = typeflag
	copy(hdr[157:257], transmute([]u8)linkname)
	copy(hdr[257:263], transmute([]u8)string("ustar\x00"))
	hdr[263] = '0'
	hdr[264] = '0'
	append(tar, ..hdr[:])
	if len(data) > 0 {
		append(tar, ..data)
		rem := len(data) & 511
		if rem != 0 {
			for _ in 0 ..< (512 - rem) {
				append(tar, 0)
			}
		}
	}
}

@(test)
test_tar_unpack_creates_files_symlinks_and_mountpoints :: proc(t: ^testing.T) {
	tar := make([dynamic]u8)
	defer delete(tar)

	append_tar_entry(&tar, "./etc/", '5', nil, "", 0o755)
	append_tar_entry(&tar, "./etc/os-release", '0', transmute([]u8)string("ID=alpine\n"), "", 0o644)
	append_tar_entry(&tar, "./bin/sh", '2', nil, "busybox", 0o777)
	// Two zero blocks EOF marker
	zeros: [1024]u8
	append(&tar, ..zeros[:])

	b: Builder
	testing.expect(t, builder_init(&b, 4), "builder_init 4 MiB")
	defer builder_destroy(&b)

	stats, ok := unpack_tar_bytes(&b, tar[:])
	testing.expect(t, ok, "unpack_tar_bytes")
	testing.expect_value(t, stats.dirs, 1)
	testing.expect_value(t, stats.files, 1)
	testing.expect_value(t, stats.symlinks, 1)

	img, fok := finish(&b)
	testing.expect(t, fok, "finish")

	// Verify /etc/os-release and auto-created /proc & /tmp mountpoints.
	etc_ino, _, ok_etc := lookup_dir_child(img, EXT2_ROOT_INO, "etc")
	testing.expect(t, ok_etc, "find /etc")
	osrel_ino, _, ok_osrel := lookup_dir_child(img, etc_ino, "os-release")
	testing.expect(t, ok_osrel, "find /etc/os-release")
	osrel := read_file_via_inode(img, osrel_ino)
	defer delete(osrel)
	testing.expect_value(t, string(osrel), "ID=alpine\n")

	bin_ino, _, ok_bin := lookup_dir_child(img, EXT2_ROOT_INO, "bin")
	testing.expect(t, ok_bin, "find /bin")
	sh_ino, sh_ft, ok_sh := lookup_dir_child(img, bin_ino, "sh")
	testing.expect(t, ok_sh && sh_ft == FT_SYMLINK, "find /bin/sh symlink")
	sh_raw := read_inode_raw(img, sh_ino)
	testing.expect_value(t, string(sh_raw[40 : 40 + len("busybox")]), "busybox")

	_, proc_ft, ok_proc := lookup_dir_child(img, EXT2_ROOT_INO, "proc")
	testing.expect(t, ok_proc && proc_ft == FT_DIR, "auto-created /proc")
	tmp_ino, tmp_ft, ok_tmp := lookup_dir_child(img, EXT2_ROOT_INO, "tmp")
	testing.expect(t, ok_tmp && tmp_ft == FT_DIR, "auto-created /tmp")
	testing.expect_value(t, read_u16le(read_inode_raw(img, tmp_ino), 0), S_IFDIR | 0o1777)
}

@(private)
append_tar_eof :: proc(tar: ^[dynamic]u8) {
	zeros: [1024]u8
	append(tar, ..zeros[:])
}

@(private)
append_pax_entry :: proc(tar: ^[dynamic]u8, records: []string) {
	payload := make([dynamic]u8)
	defer delete(payload)
	for rec in records {
		// Format: "<len> <rec>\n"
		line := fmt.tprintf(" %s\n", rec)
		total := len(line) + 1
		for {
			digits := fmt.tprintf("%d", total)
			if len(digits) + len(line) == total {
				append(&payload, ..transmute([]u8)digits)
				append(&payload, ..transmute([]u8)line)
				break
			}
			total = len(digits) + len(line)
		}
	}
	append_tar_entry(tar, "PaxHeaders/entry", 'x', payload[:], "", 0o644)
}

@(private)
read_symlink_via_inode :: proc(img: []u8, ino: u32, allocator := context.allocator) -> string {
	raw := read_inode_raw(img, ino)
	size := int(read_u32le(raw, 4))
	if size <= FAST_SYMLINK_MAX && read_u32le(raw, 28) == 0 {
		return strings.clone(string(raw[40 : 40 + size]), allocator)
	}
	b := read_file_via_inode(img, ino, allocator)
	return string(b)
}

@(private)
resolve_ext2_path :: proc(img: []u8, path: string) -> (ino: u32, ft: u8, found: bool) {
	norm, nok := normalize_path(path)
	if !nok {
		return 0, 0, false
	}
	if len(norm) == 0 {
		return EXT2_ROOT_INO, FT_DIR, true
	}
	cur := EXT2_ROOT_INO
	cur_ft := FT_DIR
	rest := norm
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest
		if slash >= 0 {
			part = rest[:slash]
			rest = rest[slash + 1:]
		} else {
			rest = ""
		}
		if len(part) == 0 {
			continue
		}
		next_ino, next_ft, ok := lookup_dir_child(img, cur, part)
		if !ok {
			return 0, 0, false
		}
		cur = next_ino
		cur_ft = next_ft
	}
	return cur, cur_ft, true
}

@(private)
assert_no_whiteouts_in_ext2 :: proc(t: ^testing.T, img: []u8, dir_ino: u32) {
	dir_bytes := read_file_via_inode(img, dir_ino)
	defer delete(dir_bytes)
	pos := 0
	for pos + 8 <= len(dir_bytes) {
		ino := read_u32le(dir_bytes, pos)
		rec_len := int(read_u16le(dir_bytes, pos + 4))
		name_len := int(dir_bytes[pos + 6])
		ft := dir_bytes[pos + 7]
		if rec_len < 8 || pos + rec_len > len(dir_bytes) {
			break
		}
		if ino != 0 {
			name := string(dir_bytes[pos + 8 : pos + 8 + name_len])
			testing.expect(t, !strings.has_prefix(name, ".wh."), "whiteout entry leaked into ext2")
			if ft == FT_DIR && name != "." && name != ".." {
				assert_no_whiteouts_in_ext2(t, img, ino)
			}
		}
		pos += rec_len
	}
}

@(private)
verify_ext2_superblock_and_bitmaps :: proc(t: ^testing.T, img: []u8) {
	sb := img[1024:2048]
	testing.expect_value(t, read_u16le(sb, 56), EXT2_MAGIC)
	testing.expect_value(t, read_u32le(sb, 24), u32(2)) // 4 KiB blocks
	testing.expect_value(t, read_u32le(sb, 76), u32(1)) // rev 1
	testing.expect_value(t, read_u16le(sb, 88), u16(256))
	testing.expect(t, (read_u32le(sb, 100) & EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE) != 0, "EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE must be set")
	testing.expect_value(t, read_u16le(sb, 348), EXT4_INODE_EXTRA_ISIZE)
	testing.expect_value(t, read_u16le(sb, 350), EXT4_INODE_EXTRA_ISIZE)
	total_inodes := read_u32le(sb, 0)
	total_blks := read_u32le(sb, 4)
	free_blks := read_u32le(sb, 12)
	free_inodes := read_u32le(sb, 16)
	bpg := read_u32le(sb, 32)
	ipg := read_u32le(sb, 40)
	num_groups := (total_blks + bpg - 1) / bpg
	testing.expect_value(t, total_inodes, num_groups * ipg)

	sum_used_blks: u32 = 0
	sum_free_blks: u32 = 0
	sum_used_inodes: u32 = 0
	sum_free_inodes: u32 = 0
	for g in u32(0) ..< num_groups {
		g_start := g * bpg
		g_blks := min(total_blks - g_start, bpg)
		gdt_off := int(BLOCK_SIZE) + int(g) * 32
		bbmp_blk := read_u32le(img, gdt_off + 0)
		ibmp_blk := read_u32le(img, gdt_off + 4)
		g_free_blks := u32(read_u16le(img, gdt_off + 12))
		g_free_inodes := u32(read_u16le(img, gdt_off + 14))
		sum_free_blks += g_free_blks
		sum_free_inodes += g_free_inodes

		bbmp := img[int(bbmp_blk) * int(BLOCK_SIZE) : int(bbmp_blk + 1) * int(BLOCK_SIZE)]
		g_set_blks: u32 = 0
		for bit := u32(0); bit < g_blks; bit += 1 {
			if (bbmp[bit >> 3] & (u8(1) << (bit & 7))) != 0 {
				g_set_blks += 1
			}
		}
		testing.expect_value(t, g_set_blks + g_free_blks, g_blks)
		sum_used_blks += g_set_blks

		ibmp := img[int(ibmp_blk) * int(BLOCK_SIZE) : int(ibmp_blk + 1) * int(BLOCK_SIZE)]
		g_set_inodes: u32 = 0
		for bit := u32(0); bit < ipg; bit += 1 {
			if (ibmp[bit >> 3] & (u8(1) << (bit & 7))) != 0 {
				g_set_inodes += 1
			}
		}
		testing.expect_value(t, g_set_inodes + g_free_inodes, ipg)
		sum_used_inodes += g_set_inodes
	}
	testing.expect_value(t, sum_free_blks, free_blks)
	testing.expect_value(t, sum_used_blks + free_blks, total_blks)
	testing.expect_value(t, sum_free_inodes, free_inodes)
	testing.expect_value(t, sum_used_inodes + free_inodes, total_inodes)
}

@(test)
test_oci_multilayer_overwrites_type_changes_and_metadata :: proc(t: ^testing.T) {
	// Layer 0 (base): files, setuid/sticky modes, uid/gid/mtime, hardlink, PAX & GNU long names.
	l0 := make([dynamic]u8)
	defer delete(l0)
	append_tar_entry(&l0, "./etc/app.conf", '0', transmute([]u8)string("version=1\n"), "", 0o644, 0, 0, 1700000001)
	append_tar_entry(&l0, "/bin/busybox", '0', transmute([]u8)string("ELF-BUSYBOX"), "", 0o4755, 0, 0, 1700000010)
	append_tar_entry(&l0, "var/target", '0', transmute([]u8)string("old-regular-file"), "", 0o644)
	append_tar_entry(&l0, "var/swapdir/", '5', nil, "", 0o755)
	append_tar_entry(&l0, "var/swapdir/inner.txt", '0', transmute([]u8)string("inside-old-dir"), "", 0o644)
	append_tar_entry(&l0, "var/file_to_dir", '0', transmute([]u8)string("will-become-dir"), "", 0o644)
	append_tar_entry(&l0, "usr/bin/orig", '0', transmute([]u8)string("shared-payload-v0"), "", 0o755, 1000, 2000, 1700000020)
	append_tar_entry(&l0, "usr/bin/hlink1", '1', nil, "usr/bin/orig")
	append_tar_entry(&l0, "tmp/", '5', nil, "", 0o1777)
	append_tar_eof(&l0)

	// Layer 1: overwrites, file->symlink, dir->file, file->dir, cross-layer hardlink, PAX path/linkpath/size & GNU LongName.
	l1 := make([dynamic]u8)
	defer delete(l1)
	append_tar_entry(&l1, "etc/app.conf", '0', transmute([]u8)string("version=2-upper\n"), "", 0o640, 100, 200, 1700000100)
	append_tar_entry(&l1, "./var/target", '2', nil, "/etc/app.conf", 0o777)
	append_tar_entry(&l1, "var/swapdir", '0', transmute([]u8)string("now-a-regular-file"), "", 0o600)
	append_tar_entry(&l1, "var/file_to_dir/child.txt", '0', transmute([]u8)string("inside-new-dir"), "", 0o644)
	append_tar_entry(&l1, "usr/bin/hlink2", '1', nil, "./usr/bin/orig")
	append_tar_entry(&l1, "srv/shared/", '5', nil, "", 0o2755, 500, 501, 1700000150)

	// PAX extended header with path + size (zeroing ustar size field to verify PAX size wins).
	pax_body := "pax-sized-body-12345"
	pax_long_path := "opt/very/deep/directory/hierarchy/with/a/really/long/filename/exceeding/one/hundred/bytes/pax_file_verified.txt"
	append_pax_entry(&l1, []string{
		fmt.tprintf("path=%s", pax_long_path),
		fmt.tprintf("size=%d", len(pax_body)),
	})
	{
		hdr: [512]u8
		copy(hdr[0:10], transmute([]u8)string("short_name"))
		copy(hdr[100:108], transmute([]u8)string("0000644\x00"))
		copy(hdr[124:136], transmute([]u8)string("00000000000\x00")) // zero octal size; PAX size=20 must be used
		hdr[156] = '0'
		copy(hdr[257:263], transmute([]u8)string("ustar\x00"))
		append(&l1, ..hdr[:])
		append(&l1, ..transmute([]u8)pax_body)
		for _ in 0 ..< (512 - len(pax_body)) {
			append(&l1, 0)
		}
	}

	// PAX extended header with linkpath > 100 bytes.
	pax_long_target := "/usr/share/something/very/long/target/path/that/exceeds/one/hundred/characters/in/length/for/pax/linkpath/test.so"
	append_pax_entry(&l1, []string{
		"path=opt/pax_symlink",
		fmt.tprintf("linkpath=%s", pax_long_target),
	})
	append_tar_entry(&l1, "ignored_name", '2', nil, "ignored_link", 0o777)

	// GNU LongName ('L') + GNU LongLink ('K').
	gnu_long_path := "opt/gnu/long/path/component/that/definitely/exceeds/one/hundred/bytes/in/total/length/gnu_symlink_entry"
	gnu_long_link := "/lib/gnu/long/target/path/that/also/exceeds/one/hundred/bytes/to/verify/gnu/longlink/handling/libtest.so"
	append_tar_entry(&l1, "././@LongLink", 'L', transmute([]u8)gnu_long_path, "", 0o644)
	append_tar_entry(&l1, "././@LongLink", 'K', transmute([]u8)gnu_long_link, "", 0o644)
	append_tar_entry(&l1, "short_gnu", '2', nil, "short_tgt", 0o777)
	append_tar_eof(&l1)

	// Layer 2: overwrite usr/bin/orig — hardlinks hlink1 & hlink2 must retain original inode & payload!
	l2 := make([dynamic]u8)
	defer delete(l2)
	append_tar_entry(&l2, "usr/bin/orig", '0', transmute([]u8)string("replaced-orig-v2"), "", 0o755)
	append_tar_eof(&l2)

	layers := []Layer_Source{l0[:], l1[:], l2[:]}
	img, stats, ok := build_ext2_from_oci_layers(layers, OCI_Build_Options{min_size_mib = 4})
	testing.expect(t, ok, "build_ext2_from_oci_layers should succeed")
	if !ok {
		return
	}
	defer delete(img)

	testing.expect_value(t, stats.layers_applied, 3)
	verify_ext2_superblock_and_bitmaps(t, img)
	assert_no_whiteouts_in_ext2(t, img, EXT2_ROOT_INO)

	// Verify upper layer overwrote /etc/app.conf + metadata.
	app_ino, app_ft, ok_app := resolve_ext2_path(img, "/etc/app.conf")
	testing.expect(t, ok_app && app_ft == FT_REG, "find /etc/app.conf")
	app_data := read_file_via_inode(img, app_ino)
	defer delete(app_data)
	testing.expect_value(t, string(app_data), "version=2-upper\n")
	app_raw := read_inode_raw(img, app_ino)
	testing.expect_value(t, read_u16le(app_raw, 0), S_IFREG | 0o640)
	testing.expect_value(t, read_u16le(app_raw, 2), u16(100))
	testing.expect_value(t, read_u16le(app_raw, 24), u16(200))
	testing.expect_value(t, read_u32le(app_raw, 16), u32(1700000100))

	// Verify setuid (/bin/busybox 04755), setgid (/srv/shared 02755), sticky (/tmp 01777).
	bb_ino, _, ok_bb := resolve_ext2_path(img, "/bin/busybox")
	testing.expect(t, ok_bb, "find /bin/busybox")
	testing.expect_value(t, read_u16le(read_inode_raw(img, bb_ino), 0), S_IFREG | 0o4755)

	srv_ino, srv_ft, ok_srv := resolve_ext2_path(img, "/srv/shared")
	testing.expect(t, ok_srv && srv_ft == FT_DIR, "find /srv/shared")
	testing.expect_value(t, read_u16le(read_inode_raw(img, srv_ino), 0), S_IFDIR | 0o2755)

	tmp_ino, tmp_ft, ok_tmp := resolve_ext2_path(img, "/tmp")
	testing.expect(t, ok_tmp && tmp_ft == FT_DIR, "find /tmp")
	testing.expect_value(t, read_u16le(read_inode_raw(img, tmp_ino), 0), S_IFDIR | 0o1777)

	// Verify file -> symlink (/var/target).
	tgt_ino, tgt_ft, ok_tgt := resolve_ext2_path(img, "/var/target")
	testing.expect(t, ok_tgt && tgt_ft == FT_SYMLINK, "/var/target should now be symlink")
	tgt_val := read_symlink_via_inode(img, tgt_ino)
	defer delete(tgt_val)
	testing.expect_value(t, tgt_val, "/etc/app.conf")

	// Verify dir -> regular file (/var/swapdir).
	swap_ino, swap_ft, ok_swap := resolve_ext2_path(img, "/var/swapdir")
	testing.expect(t, ok_swap && swap_ft == FT_REG, "/var/swapdir should now be regular file")
	swap_data := read_file_via_inode(img, swap_ino)
	defer delete(swap_data)
	testing.expect_value(t, string(swap_data), "now-a-regular-file")

	// Verify file -> dir (/var/file_to_dir/child.txt).
	ftd_ino, ftd_ft, ok_ftd := resolve_ext2_path(img, "/var/file_to_dir/child.txt")
	testing.expect(t, ok_ftd && ftd_ft == FT_REG, "/var/file_to_dir/child.txt should exist")
	ftd_data := read_file_via_inode(img, ftd_ino)
	defer delete(ftd_data)
	testing.expect_value(t, string(ftd_data), "inside-new-dir")

	// Verify hardlink isolation on overwrite: hlink1 & hlink2 share old inode, orig has new inode.
	orig_ino, _, ok_orig := resolve_ext2_path(img, "/usr/bin/orig")
	h1_ino, _, ok_h1 := resolve_ext2_path(img, "/usr/bin/hlink1")
	h2_ino, _, ok_h2 := resolve_ext2_path(img, "/usr/bin/hlink2")
	testing.expect(t, ok_orig && ok_h1 && ok_h2, "orig, hlink1, hlink2 all exist")
	testing.expect(t, orig_ino != h1_ino, "overwriting orig allocates new inode")
	testing.expect_value(t, h1_ino, h2_ino)
	testing.expect_value(t, read_u16le(read_inode_raw(img, h1_ino), 26), u16(2))
	testing.expect_value(t, read_u16le(read_inode_raw(img, orig_ino), 26), u16(1))
	h1_data := read_file_via_inode(img, h1_ino)
	defer delete(h1_data)
	orig_data := read_file_via_inode(img, orig_ino)
	defer delete(orig_data)
	testing.expect_value(t, string(h1_data), "shared-payload-v0")
	testing.expect_value(t, string(orig_data), "replaced-orig-v2")

	// Verify PAX path/size, PAX linkpath, and GNU LongName/LongLink.
	pax_ino, pax_ft, ok_pax := resolve_ext2_path(img, pax_long_path)
	testing.expect(t, ok_pax && pax_ft == FT_REG, "find PAX long path file")
	pax_read := read_file_via_inode(img, pax_ino)
	defer delete(pax_read)
	testing.expect_value(t, string(pax_read), pax_body)

	pax_sym_ino, pax_sym_ft, ok_pax_sym := resolve_ext2_path(img, "/opt/pax_symlink")
	testing.expect(t, ok_pax_sym && pax_sym_ft == FT_SYMLINK, "find PAX symlink")
	pax_sym_val := read_symlink_via_inode(img, pax_sym_ino)
	defer delete(pax_sym_val)
	testing.expect_value(t, pax_sym_val, pax_long_target)

	gnu_sym_ino, gnu_sym_ft, ok_gnu_sym := resolve_ext2_path(img, gnu_long_path)
	testing.expect(t, ok_gnu_sym && gnu_sym_ft == FT_SYMLINK, "find GNU LongName/LongLink symlink")
	gnu_sym_val := read_symlink_via_inode(img, gnu_sym_ino)
	defer delete(gnu_sym_val)
	testing.expect_value(t, gnu_sym_val, gnu_long_link)
}

@(test)
test_oci_whiteouts_explicit_recursive_and_no_leakage :: proc(t: ^testing.T) {
	l0 := make([dynamic]u8)
	defer delete(l0)
	append_tar_entry(&l0, "etc/secret.txt", '0', transmute([]u8)string("top-secret"), "", 0o600)
	append_tar_entry(&l0, "etc/keep.txt", '0', transmute([]u8)string("keep-me\n"), "", 0o644)
	append_tar_entry(&l0, "opt/olddir/a.txt", '0', transmute([]u8)string("aaa"), "", 0o644)
	append_tar_entry(&l0, "opt/olddir/sub/deep/b.txt", '0', transmute([]u8)string("bbb"), "", 0o644)
	append_tar_entry(&l0, "bin/busybox", '0', transmute([]u8)string("BUSYBOX-BIN"), "", 0o755)
	append_tar_entry(&l0, "bin/ls", '1', nil, "bin/busybox")
	append_tar_eof(&l0)

	l1 := make([dynamic]u8)
	defer delete(l1)
	append_tar_entry(&l1, "etc/.wh.secret.txt", '0', nil, "", 0o000)
	append_tar_entry(&l1, "opt/.wh.olddir", '0', nil, "", 0o000)
	append_tar_entry(&l1, "etc/.wh.does_not_exist", '0', nil, "", 0o000)
	append_tar_entry(&l1, "ghostdir/.wh.missing", '0', nil, "", 0o000)
	append_tar_entry(&l1, "bin/.wh.busybox", '0', nil, "", 0o000)
	append_tar_eof(&l1)

	img, stats, ok := build_ext2_from_oci_layers([]Layer_Source{l0[:], l1[:]}, OCI_Build_Options{min_size_mib = 4})
	testing.expect(t, ok, "build_ext2_from_oci_layers whiteout test")
	if !ok {
		return
	}
	defer delete(img)

	testing.expect(t, stats.whiteouts_applied >= 3, "at least 3 whiteouts applied")
	verify_ext2_superblock_and_bitmaps(t, img)
	assert_no_whiteouts_in_ext2(t, img, EXT2_ROOT_INO)

	_, _, has_secret := resolve_ext2_path(img, "/etc/secret.txt")
	testing.expect(t, !has_secret, "/etc/secret.txt must be deleted by .wh.secret.txt")

	keep_ino, _, has_keep := resolve_ext2_path(img, "/etc/keep.txt")
	testing.expect(t, has_keep, "/etc/keep.txt must survive")
	keep_data := read_file_via_inode(img, keep_ino)
	defer delete(keep_data)
	testing.expect_value(t, string(keep_data), "keep-me\n")

	_, _, has_olddir := resolve_ext2_path(img, "/opt/olddir")
	testing.expect(t, !has_olddir, "/opt/olddir must be recursively deleted")

	_, _, has_ghost := resolve_ext2_path(img, "/ghostdir")
	testing.expect(t, !has_ghost, "dangling whiteout must not create /ghostdir")

	_, _, has_bb := resolve_ext2_path(img, "/bin/busybox")
	testing.expect(t, !has_bb, "/bin/busybox must be deleted")
	ls_ino, ls_ft, has_ls := resolve_ext2_path(img, "/bin/ls")
	testing.expect(t, has_ls && ls_ft == FT_REG, "hardlink /bin/ls must survive deletion of /bin/busybox")
	testing.expect_value(t, read_u16le(read_inode_raw(img, ls_ino), 26), u16(1))
	ls_data := read_file_via_inode(img, ls_ino)
	defer delete(ls_data)
	testing.expect_value(t, string(ls_data), "BUSYBOX-BIN")
}

@(test)
test_oci_opaque_whiteout_order_independent :: proc(t: ^testing.T) {
	l0 := make([dynamic]u8)
	defer delete(l0)
	append_tar_entry(&l0, "etc/conf.d/", '5', nil, "", 0o755)
	append_tar_entry(&l0, "etc/conf.d/old1.conf", '0', transmute([]u8)string("old1"), "", 0o644)
	append_tar_entry(&l0, "etc/conf.d/old2.conf", '0', transmute([]u8)string("old2"), "", 0o644)
	append_tar_entry(&l0, "etc/conf.d/nested/old3.conf", '0', transmute([]u8)string("old3"), "", 0o644)
	append_tar_eof(&l0)

	// Layer 1 deliberately places new same-layer children BEFORE .wh..wh..opq AND AFTER it!
	l1 := make([dynamic]u8)
	defer delete(l1)
	append_tar_entry(&l1, "etc/conf.d/new_before.conf", '0', transmute([]u8)string("before-ok"), "", 0o644)
	append_tar_entry(&l1, "etc/conf.d/nested/new_nested.conf", '0', transmute([]u8)string("nested-ok"), "", 0o644)
	append_tar_entry(&l1, "etc/conf.d/.wh..wh..opq", '0', nil, "", 0o000)
	append_tar_entry(&l1, "etc/conf.d/", '5', nil, "", 0o750)
	append_tar_entry(&l1, "etc/conf.d/new_after.conf", '0', transmute([]u8)string("after-ok"), "", 0o644)
	append_tar_eof(&l1)

	img, stats, ok := build_ext2_from_oci_layers([]Layer_Source{l0[:], l1[:]}, OCI_Build_Options{min_size_mib = 4})
	testing.expect(t, ok, "build_ext2_from_oci_layers opaque test")
	if !ok {
		return
	}
	defer delete(img)

	testing.expect_value(t, stats.opaque_dirs_applied, 1)
	verify_ext2_superblock_and_bitmaps(t, img)
	assert_no_whiteouts_in_ext2(t, img, EXT2_ROOT_INO)

	confd_ino, confd_ft, has_confd := resolve_ext2_path(img, "/etc/conf.d")
	testing.expect(t, has_confd && confd_ft == FT_DIR, "/etc/conf.d must remain a directory")
	testing.expect_value(t, read_u16le(read_inode_raw(img, confd_ino), 0), S_IFDIR | 0o750)

	_, _, has_old1 := resolve_ext2_path(img, "/etc/conf.d/old1.conf")
	_, _, has_old2 := resolve_ext2_path(img, "/etc/conf.d/old2.conf")
	_, _, has_old3 := resolve_ext2_path(img, "/etc/conf.d/nested/old3.conf")
	testing.expect(t, !has_old1 && !has_old2 && !has_old3, "all lower-layer children of opaque dir must be wiped")

	nb_ino, _, has_nb := resolve_ext2_path(img, "/etc/conf.d/new_before.conf")
	nn_ino, _, has_nn := resolve_ext2_path(img, "/etc/conf.d/nested/new_nested.conf")
	na_ino, _, has_na := resolve_ext2_path(img, "/etc/conf.d/new_after.conf")
	testing.expect(t, has_nb && has_nn && has_na, "same-layer entries before and after .wh..wh..opq must survive")

	nb_data := read_file_via_inode(img, nb_ino)
	defer delete(nb_data)
	nn_data := read_file_via_inode(img, nn_ino)
	defer delete(nn_data)
	na_data := read_file_via_inode(img, na_ino)
	defer delete(na_data)
	testing.expect_value(t, string(nb_data), "before-ok")
	testing.expect_value(t, string(nn_data), "nested-ok")
	testing.expect_value(t, string(na_data), "after-ok")
}

@(test)
test_oci_implicit_parents_and_magic_detected_raw_gzip_zstd :: proc(t: ^testing.T) {
	// Layer 0 (raw tar, distroless style): ONLY app/bin/server, no parent dir entries!
	l0_raw := make([dynamic]u8)
	defer delete(l0_raw)
	append_tar_entry(&l0_raw, "app/bin/server", '0', transmute([]u8)string("SERVER-BIN-V1"), "", 0o755)
	append_tar_eof(&l0_raw)

	// Layer 1 (gzip-compressed tar, passed as extensionless file path on disk in /tmp).
	l1_tar := make([dynamic]u8)
	defer delete(l1_tar)
	append_tar_entry(&l1_tar, "etc/gzip-layer.txt", '0', transmute([]u8)string("from-gzip-extensionless-blob\n"), "", 0o644)
	append_tar_eof(&l1_tar)

	l1_gz := make([dynamic]u8)
	defer delete(l1_gz)
	gz_err := deflate.compress_gzip(&l1_gz, l1_tar[:])
	testing.expect(t, gz_err == nil, "compress_gzip layer 1")
	testing.expect_value(t, detect_layer_encoding(l0_raw[:]), Layer_Encoding.Raw)
	testing.expect_value(t, detect_layer_encoding(l1_gz[:]), Layer_Encoding.Gzip)

	// Write extensionless OCI-style blob to /tmp (never inside the repo) and remove in defer.
	tmp_blob_path := "/tmp/dokar_oci_test_blob_sha256_9f86d081884c7d659a2feaa0c55ad015"
	w_err := os.write_entire_file(tmp_blob_path, l1_gz[:])
	testing.expect(t, w_err == nil, "write temp extensionless gzip blob")
	defer _ = os.remove(tmp_blob_path)

	// Layer 2 (authentic zstd -3 --check compressed tar with Huffman literals, FSE sequences, XXH64 checksum).
	l2_zst := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x58, 0x05, 0x06, 0x00, 0x72, 0x08, 0x1D, 0x1D, 0x50, 0xAB, 0x73,
		0xC3, 0x88, 0x0D, 0x70, 0x3C, 0x9B, 0x6C, 0xCF, 0xA6, 0x7F, 0x1F, 0x20, 0x70, 0xB6, 0x9E, 0xA0,
		0xC9, 0xDF, 0x4A, 0xA4, 0x53, 0x6E, 0x16, 0x62, 0x1C, 0x12, 0xC8, 0x33, 0x45, 0x4F, 0x4A, 0x30,
		0x3B, 0x82, 0x50, 0x2A, 0xAD, 0x31, 0x4E, 0xFE, 0xA4, 0xC9, 0x75, 0x85, 0x30, 0x89, 0x6C, 0x0A,
		0x4C, 0xB3, 0x20, 0xF2, 0x60, 0x58, 0x14, 0x08, 0xD4, 0xCF, 0x3D, 0x4E, 0x12, 0x06, 0xAC, 0xB4,
		0x4D, 0x98, 0x3E, 0x5F, 0x43, 0x08, 0x52, 0xCD, 0x48, 0xE8, 0xA6, 0x2F, 0xCA, 0x89, 0xD5, 0xE2,
		0x80, 0xC5, 0x92, 0x55, 0xFD, 0xBA, 0xF2, 0x99, 0x97, 0xB5, 0xD5, 0xC5, 0xCA, 0xDA, 0xFF, 0x5D,
		0xE5, 0xFF, 0x57, 0x6C, 0xC4, 0x00, 0xD5, 0x0E, 0x27, 0xCA, 0x17, 0xAB, 0x87, 0xC0, 0xC5, 0x0E,
		0x18, 0x00, 0x25, 0x06, 0x7A, 0xD8, 0x6E, 0x17, 0x14, 0xF0, 0xF2, 0x24, 0x8D, 0x5E, 0x68, 0xA7,
		0x4F, 0x31, 0x30, 0x06, 0xD4, 0x01, 0x10, 0x01, 0x02, 0xF6, 0x0B, 0x1D, 0x40, 0x0B, 0x84, 0xC0,
		0x70, 0xD6, 0x80, 0x61, 0x01, 0x5B, 0x40, 0x01, 0x90, 0x92, 0x41, 0xAA, 0x32, 0xA5, 0xA6, 0x7C,
		0x1E, 0x20, 0xE8, 0xFF, 0xAB, 0x35, 0x08, 0x50, 0x41, 0xBC, 0x21, 0x35, 0xA0, 0x81, 0xCD, 0x30,
		0xE8, 0x00, 0xE8, 0x56, 0xAE, 0xDD, 0x51, 0x10, 0x06, 0x43, 0x03, 0xC6, 0xC1,
	}
	testing.expect_value(t, detect_layer_encoding(l2_zst[:]), Layer_Encoding.Zstd)

	layers := []Layer_Source{l0_raw[:], tmp_blob_path, l2_zst[:]}
	img, stats, ok := build_ext2_from_oci_layers(layers, OCI_Build_Options{min_size_mib = 4})
	testing.expect(t, ok, "build_ext2_from_oci_layers raw+gzip(disk)+zstd")
	if !ok {
		return
	}
	defer delete(img)

	testing.expect_value(t, stats.layers_applied, 3)
	verify_ext2_superblock_and_bitmaps(t, img)

	// Verify implicit parent directories /app and /app/bin with mode 0755.
	app_ino, app_ft, ok_app := resolve_ext2_path(img, "/app")
	bin_ino, bin_ft, ok_bin := resolve_ext2_path(img, "/app/bin")
	srv_ino, srv_ft, ok_srv := resolve_ext2_path(img, "/app/bin/server")
	testing.expect(t, ok_app && app_ft == FT_DIR, "implicit /app dir")
	testing.expect(t, ok_bin && bin_ft == FT_DIR, "implicit /app/bin dir")
	testing.expect(t, ok_srv && srv_ft == FT_REG, "find /app/bin/server")
	testing.expect_value(t, read_u16le(read_inode_raw(img, app_ino), 0), S_IFDIR | 0o755)
	testing.expect_value(t, read_u16le(read_inode_raw(img, bin_ino), 0), S_IFDIR | 0o755)
	srv_data := read_file_via_inode(img, srv_ino)
	defer delete(srv_data)
	testing.expect_value(t, string(srv_data), "SERVER-BIN-V1")

	// Verify gzip disk-blob layer landed.
	gz_ino, gz_ft, ok_gz := resolve_ext2_path(img, "/etc/gzip-layer.txt")
	testing.expect(t, ok_gz && gz_ft == FT_REG, "find /etc/gzip-layer.txt")
	gz_data := read_file_via_inode(img, gz_ino)
	defer delete(gz_data)
	testing.expect_value(t, string(gz_data), "from-gzip-extensionless-blob\n")

	// Verify zstd layer landed byte-for-byte.
	zst_ino, zst_ft, ok_zst := resolve_ext2_path(img, "/etc/zstd-layer.txt")
	testing.expect(t, ok_zst && zst_ft == FT_REG, "find /etc/zstd-layer.txt")
	zst_data := read_file_via_inode(img, zst_ino)
	defer delete(zst_data)
	expected_zst := strings.concatenate({
		strings.repeat("zstd-oci-layer-verified-0123456789-abcdef\n", 64, context.temp_allocator),
		"TAIL-MARKER-OK\n",
	}, context.temp_allocator)
	testing.expect_value(t, string(zst_data), expected_zst)

	zst2_ino, zst2_ft, ok_zst2 := resolve_ext2_path(img, "/etc/zstd-second.txt")
	testing.expect(t, ok_zst2 && zst2_ft == FT_REG, "find /etc/zstd-second.txt")
	testing.expect_value(t, read_u16le(read_inode_raw(img, zst2_ino), 0), S_IFREG | 0o600)
	zst2_data := read_file_via_inode(img, zst2_ino)
	defer delete(zst2_data)
	testing.expect_value(t, string(zst2_data), strings.repeat("second-file-in-zstd-blob\n", 10, context.temp_allocator))
}

@(test)
test_oci_autosizing_high_inode_count_and_multigroup_ext2 :: proc(t: ^testing.T) {
	// 1. Default options produce >= 32 MiB image with >= 25% free blocks & inodes.
	tiny := make([dynamic]u8)
	defer delete(tiny)
	append_tar_entry(&tiny, "hello.txt", '0', transmute([]u8)string("hi\n"), "", 0o644)
	append_tar_eof(&tiny)

	img_def, stats_def, ok_def := build_ext2_from_oci_layers([]Layer_Source{tiny[:]})
	testing.expect(t, ok_def, "default build_ext2_from_oci_layers")
	if !ok_def {
		return
	}
	defer delete(img_def)
	testing.expect(t, stats_def.image_size_mib >= DEFAULT_OCI_MIN_SIZE_MIB, "default min size >= 32 MiB")
	testing.expect_value(t, len(img_def), int(stats_def.image_size_mib) * 1024 * 1024)
	verify_ext2_superblock_and_bitmaps(t, img_def)

	// 2. High-inode tree (> 4,500 files exceeding default 4,096 INODES_PER_GROUP) auto-scales cleanly.
	many := make([dynamic]u8)
	defer delete(many)
	num_files :: 4600
	for i in 0 ..< num_files {
		path := fmt.tprintf("many/d%02d/f%04d.txt", i / 200, i)
		content := fmt.tprintf("file-%d", i)
		append_tar_entry(&many, path, '0', transmute([]u8)content, "", 0o644)
	}
	append_tar_eof(&many)

	img_many, stats_many, ok_many := build_ext2_from_oci_layers([]Layer_Source{many[:]}, OCI_Build_Options{min_size_mib = 16})
	testing.expect(t, ok_many, "high-inode auto-sized build")
	if !ok_many {
		return
	}
	defer delete(img_many)
	verify_ext2_superblock_and_bitmaps(t, img_many)

	sb_many := img_many[1024:2048]
	free_blks := read_u32le(sb_many, 12)
	free_inodes := read_u32le(sb_many, 16)
	total_blks := read_u32le(sb_many, 4)
	total_inodes := read_u32le(sb_many, 0)
	testing.expect(t, free_blks * 100 >= total_blks * 25, "at least 25% free blocks")
	testing.expect(t, free_inodes * 100 >= total_inodes * 25, "at least 25% free inodes")
	testing.expect(t, stats_many.inodes_per_group > INODES_PER_GROUP || stats_many.num_groups > 1, "scaled inode capacity")

	// Read back files at the beginning and past inode 4096.
	f_last_ino, f_last_ft, ok_last := resolve_ext2_path(img_many, "many/d22/f4599.txt")
	testing.expect(t, ok_last && f_last_ft == FT_REG, "find file past inode 4096")
	f_last_data := read_file_via_inode(img_many, f_last_ino)
	defer delete(f_last_data)
	testing.expect_value(t, string(f_last_data), "file-4599")

	// 3. Multi-group geometry calculation & real 2-group ext2 image (> 128 MiB -> group 0 + group 1).
	mg_mib, mg_ipg := compute_ext2_geometry(35000, 10000, 32, 25)
	testing.expect(t, mg_mib > 128, "35000 data blocks + 25% headroom requires > 128 MiB (multi-group)")
	testing.expect(t, mg_ipg >= INODES_PER_GROUP && mg_ipg <= MAX_INODES_PER_GROUP, "valid inodes_per_group")

	// Build a real 136 MiB 2-group ext2 image and verify backup superblock in group 1 and full bitmaps.
	mg_tar := make([dynamic]u8)
	defer delete(mg_tar)
	append_tar_entry(&mg_tar, "etc/multigroup.txt", '0', transmute([]u8)string("two-groups-ok\n"), "", 0o644)
	append_tar_eof(&mg_tar)
	img_mg, stats_mg, ok_mg := build_ext2_from_oci_layers([]Layer_Source{mg_tar[:]}, OCI_Build_Options{min_size_mib = 136})
	testing.expect(t, ok_mg, "2-group 136 MiB ext2 build")
	if !ok_mg {
		return
	}
	defer delete(img_mg)
	testing.expect_value(t, stats_mg.num_groups, u32(2))
	verify_ext2_superblock_and_bitmaps(t, img_mg)

	// Verify group 1 backup superblock at block 32768 (byte offset 128 MiB).
	sb_g1 := img_mg[int(BLOCKS_PER_GROUP) * int(BLOCK_SIZE) : int(BLOCKS_PER_GROUP) * int(BLOCK_SIZE) + 1024]
	testing.expect_value(t, read_u16le(sb_g1, 56), EXT2_MAGIC)
	testing.expect_value(t, read_u16le(sb_g1, 90), u16(1)) // s_block_group_nr == 1
	mg_ino, _, ok_mg_file := resolve_ext2_path(img_mg, "/etc/multigroup.txt")
	testing.expect(t, ok_mg_file, "find /etc/multigroup.txt in 2-group image")
	mg_data := read_file_via_inode(img_mg, mg_ino)
	defer delete(mg_data)
	testing.expect_value(t, string(mg_data), "two-groups-ok\n")
}

@(test)
test_zstd_multiframe_skippable_and_checksum_rejection :: proc(t: ^testing.T) {
	// Build a raw zstd frame (single-segment, content checksum=0, 1 raw block "HELLO") + skippable frame + 2nd raw frame ("WORLD").
	skippable := [?]u8{0x55, 0x2A, 0x4D, 0x18, 0x04, 0x00, 0x00, 0x00, 'S', 'K', 'I', 'P'}
	frame1 := [?]u8{0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x05, 0x29, 0x00, 0x00, 'H', 'E', 'L', 'L', 'O'}
	frame2 := [?]u8{0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x05, 0x29, 0x00, 0x00, 'W', 'O', 'R', 'L', 'D'}

	stream := make([dynamic]u8)
	defer delete(stream)
	append(&stream, ..skippable[:])
	append(&stream, ..frame1[:])
	append(&stream, ..skippable[:])
	append(&stream, ..frame2[:])

	testing.expect_value(t, detect_layer_encoding(stream[:]), Layer_Encoding.Zstd)
	dec, ok := decompress_zstd(stream[:])
	testing.expect(t, ok, "decompress skippable + multi-frame zstd")
	if ok {
		defer delete(dec)
		testing.expect_value(t, string(dec), "HELLOWORLD")
	}

	// Corrupting the 4-byte XXH64 checksum trailer of a real zstd frame must fail cleanly with zero leaks.
	bad_zst := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x24, 0x05, // single_segment=1, checksum=1, fcs=5
		0x29, 0x00, 0x00,                   // last_block=1, raw_block=0, size=5
		'H', 'E', 'L', 'L', 'O',
		0xDE, 0xAD, 0xBE, 0xEF,             // wrong XXH64 low-32 checksum
	}
	bad_out, bad_ok := decompress_zstd(bad_zst[:])
	testing.expect(t, !bad_ok && bad_out == nil, "corrupt zstd checksum must be rejected")

	// Single-tarball unpack_tar_bytes must also support zstd via magic bytes.
	b: Builder
	testing.expect(t, builder_init(&b, 4), "builder_init 4 MiB")
	defer builder_destroy(&b)
	_, z_bad_ok := unpack_tar_bytes(&b, bad_zst[:])
	testing.expect(t, !z_bad_ok, "unpack_tar_bytes rejects corrupt zstd cleanly")
}

@(test)
test_oci_build_progress_callbacks :: proc(t: ^testing.T) {
	// Layer 0 with 70 files to trigger intermediate extraction progress ticks (>= 64 entries).
	l0 := make([dynamic]u8)
	defer delete(l0)
	for i in 0 ..< 70 {
		name := fmt.tprintf("usr/share/f%03d.txt", i)
		append_tar_entry(&l0, name, '0', transmute([]u8)string("ok\n"), "", 0o644)
	}
	append_tar_eof(&l0)

	// Layer 1 with 2 files.
	l1 := make([dynamic]u8)
	defer delete(l1)
	append_tar_entry(&l1, "etc/release", '0', transmute([]u8)string("v2\n"), "", 0o644)
	append_tar_entry(&l1, "bin/hello", '0', transmute([]u8)string("#!/bin/sh\n"), "", 0o755)
	append_tar_eof(&l1)

	Rec :: struct {
		events: [dynamic]OCI_Build_Progress,
	}
	rec := Rec{events = make([dynamic]OCI_Build_Progress)}
	defer delete(rec.events)

	cb :: proc(user_data: rawptr, ev: OCI_Build_Progress) {
		r := (^Rec)(user_data)
		append(&r.events, ev)
	}

	labels := []string{"sha256:aaaa", "sha256:bbbb"}
	img, stats, ok := build_ext2_from_oci_layers(
		[]Layer_Source{l0[:], l1[:]},
		OCI_Build_Options{
			min_size_mib      = 4,
			layer_labels      = labels,
			progress_cb       = cb,
			progress_userdata = &rec,
		},
	)
	testing.expect(t, ok, "build_ext2_from_oci_layers with progress callback")
	if !ok do return
	defer delete(img)
	testing.expect_value(t, stats.layers_applied, 2)

	saw_dec0, saw_ext0_mid, saw_ext0_done := false, false, false
	saw_dec1, saw_ext1_done := false, false
	saw_build_start, saw_build_done := false, false
	for ev in rec.events {
		switch ev.phase {
		case .Decompress_Layer:
			if ev.layer_index == 0 && ev.layer_count == 2 && ev.layer_label == "sha256:aaaa" do saw_dec0 = true
			if ev.layer_index == 1 && ev.layer_count == 2 && ev.layer_label == "sha256:bbbb" do saw_dec1 = true
		case .Extract_Layer:
			if ev.layer_index == 0 && !ev.done && ev.entries_done >= 64 do saw_ext0_mid = true
			if ev.layer_index == 0 && ev.done && ev.entries_done == 70 do saw_ext0_done = true
			if ev.layer_index == 1 && ev.done && ev.entries_done == 2 do saw_ext1_done = true
		case .Build_Ext2:
			if !ev.done && ev.entries_done == 0 && ev.image_size_mib >= 4 do saw_build_start = true
			if ev.done && ev.entries_done == ev.entries_total && ev.entries_total > 0 && ev.image_size_mib >= 4 do saw_build_done = true
		}
	}
	testing.expect(t, saw_dec0 && saw_ext0_mid && saw_ext0_done, "layer 0 decompress + mid extract + done")
	testing.expect(t, saw_dec1 && saw_ext1_done, "layer 1 decompress + done")
	testing.expect(t, saw_build_start && saw_build_done, "ext2 build start + done")
	testing.expect(t, len(rec.events) > 0 && rec.events[0].phase == .Decompress_Layer, "first event is Decompress_Layer")
	testing.expect(t, rec.events[len(rec.events) - 1].phase == .Build_Ext2 && rec.events[len(rec.events) - 1].done, "last event is Build_Ext2 done")
}

@(test)
test_ext4_256b_inodes_extra_isize_and_nanosecond_timestamps :: proc(t: ^testing.T) {
	// 1. Verify ext4 extra timestamp encoding/decoding across standard and post-2038 epochs.
	{
		e0 := ext4_encode_extra_time(1700000001, 0)
		testing.expect_value(t, e0, u32(0))
		s0, ns0 := ext4_decode_extra_time(1700000001, e0)
		testing.expect_value(t, s0, i64(1700000001))
		testing.expect_value(t, ns0, u32(0))

		e1 := ext4_encode_extra_time(1700000001, 123_456_789)
		testing.expect_value(t, e1, u32(123_456_789) << 2)
		s1, ns1 := ext4_decode_extra_time(1700000001, e1)
		testing.expect_value(t, s1, i64(1700000001))
		testing.expect_value(t, ns1, u32(123_456_789))

		// Post-2038 unsigned timestamp (2_500_000_000 = year 2049) sets epoch bit 1.
		e2 := ext4_encode_extra_time(2_500_000_000, 999_999_999)
		testing.expect_value(t, e2, (u32(999_999_999) << 2) | u32(1))
		s2, ns2 := ext4_decode_extra_time(u32(2_500_000_000), e2)
		testing.expect_value(t, s2, i64(2_500_000_000))
		testing.expect_value(t, ns2, u32(999_999_999))
	}

	// 2. Direct Builder API: verify superblock + on-disk 256B inode extra fields for dir, file, fast & slow symlinks.
	{
		b: Builder
		testing.expect(t, builder_init(&b, 4), "builder_init 4 MiB")
		defer builder_destroy(&b)

		dir_ino, dok := add_dir(&b, "/app", 0o755, 0, 0, 1700000010, 250_000_000)
		testing.expect(t, dok, "add_dir with nsec")
		file_ino, fok := add_file(&b, "/app/nano.txt", transmute([]u8)string("hi-nsec\n"), 0o644, 0, 0, 1700000020, 876_543_210)
		testing.expect(t, fok, "add_file with nsec")
		fast_ino, fsok := add_symlink(&b, "/app/fast", "nano.txt", 0, 0, 1700000030, 111_222_333)
		testing.expect(t, fsok, "add fast symlink with nsec")
		long_tgt := strings.repeat("dir/", 20)
		defer delete(long_tgt)
		slow_ino, ssok := add_symlink(&b, "/app/slow", long_tgt, 0, 0, 2_500_000_000, 987_654_321)
		testing.expect(t, ssok, "add slow symlink with post-2038 nsec")

		img, fin_ok := finish(&b)
		testing.expect(t, fin_ok, "finish image")
		verify_ext2_superblock_and_bitmaps(t, img)

		sb := img[1024:2048]
		testing.expect_value(t, read_u16le(sb, 88), u16(256))
		testing.expect_value(t, read_u32le(sb, 100), EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER | EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE)
		testing.expect_value(t, read_u16le(sb, 254), u16(0)) // s_desc_size (0xFE) must remain untouched
		testing.expect_value(t, read_u16le(sb, 348), u16(32)) // s_min_extra_isize (0x15C)
		testing.expect_value(t, read_u16le(sb, 350), u16(32)) // s_want_extra_isize (0x15E)

		check_inode_ts :: proc(t: ^testing.T, img: []u8, ino: u32, want_sec: u32, want_nsec: u32) {
			raw := read_inode_raw(img, ino)
			testing.expect_value(t, len(raw), 256)
			testing.expect_value(t, read_u16le(raw, 128), u16(32)) // i_extra_isize
			testing.expect_value(t, read_u32le(raw, 8), want_sec)  // i_atime
			testing.expect_value(t, read_u32le(raw, 12), want_sec) // i_ctime
			testing.expect_value(t, read_u32le(raw, 16), want_sec) // i_mtime
			testing.expect_value(t, read_u32le(raw, 144), want_sec) // i_crtime
			want_extra := ext4_encode_extra_time(i64(want_sec), want_nsec)
			testing.expect_value(t, read_u32le(raw, 132), want_extra) // i_ctime_extra
			testing.expect_value(t, read_u32le(raw, 136), want_extra) // i_mtime_extra
			testing.expect_value(t, read_u32le(raw, 140), want_extra) // i_atime_extra
			testing.expect_value(t, read_u32le(raw, 148), want_extra) // i_crtime_extra
		}

		check_inode_ts(t, img, EXT2_ROOT_INO, 0, 0)
		check_inode_ts(t, img, dir_ino, 1700000010, 250_000_000)
		check_inode_ts(t, img, file_ino, 1700000020, 876_543_210)
		check_inode_ts(t, img, fast_ino, 1700000030, 111_222_333)
		check_inode_ts(t, img, slow_ino, 2_500_000_000, 987_654_321)

		// Fast symlink remains inline in i_block[0..59] with i_blocks == 0.
		fast_raw := read_inode_raw(img, fast_ino)
		testing.expect_value(t, read_u32le(fast_raw, 28), u32(0))
		testing.expect_value(t, string(fast_raw[40 : 40 + len("nano.txt")]), "nano.txt")
	}

	// 3. PAX sub-second mtime preservation through BOTH unpack_tar_bytes and build_ext2_from_oci_layers + read_ext2_to_vfs.
	{
		tar := make([dynamic]u8)
		defer delete(tar)
		append_pax_entry(&tar, []string{"mtime=1700000042.123456789"})
		append_tar_entry(&tar, "etc/precise.txt", '0', transmute([]u8)string("precise\n"), "", 0o644, 0, 0, 1700000000)
		append_pax_entry(&tar, []string{"mtime=1700000043.5"})
		append_tar_entry(&tar, "etc/halfsec.txt", '0', transmute([]u8)string("half\n"), "", 0o644, 0, 0, 1700000000)
		append_pax_entry(&tar, []string{"mtime=1700000044.000000007"})
		append_tar_entry(&tar, "etc/seven_ns", '5', nil, "", 0o755, 0, 0, 1700000000)
		append_tar_eof(&tar)

		// 3a. Direct unpack_tar_bytes path
		b: Builder
		testing.expect(t, builder_init(&b, 4), "builder_init tar nsec")
		defer builder_destroy(&b)
		_, uok := unpack_tar_bytes(&b, tar[:])
		testing.expect(t, uok, "unpack_tar_bytes with PAX mtime")
		img_tar, fok := finish(&b)
		testing.expect(t, fok, "finish tar image")

		p_ino, _, p_ok := resolve_ext2_path(img_tar, "/etc/precise.txt")
		testing.expect(t, p_ok, "find /etc/precise.txt in unpack_tar_bytes image")
		if p_ok {
			raw := read_inode_raw(img_tar, p_ino)
			testing.expect_value(t, read_u32le(raw, 16), u32(1700000042))
			testing.expect_value(t, read_u32le(raw, 136), ext4_encode_extra_time(1700000042, 123_456_789))
		}

		// 3b. OCI layer path + read_ext2_to_vfs round-trip
		img_oci, _, ook := build_ext2_from_oci_layers([]Layer_Source{tar[:]}, OCI_Build_Options{min_size_mib = 4})
		testing.expect(t, ook, "build_ext2_from_oci_layers with PAX mtime")
		if !ook do return
		defer delete(img_oci)

		got, rok := read_ext2_to_vfs(img_oci)
		testing.expect(t, rok, "read_ext2_to_vfs on 256B PAX mtime image")
		if !rok do return
		defer vfs_destroy(&got)

		pid, pf := vfs_lookup_parts(&got, []string{"etc", "precise.txt"})
		testing.expect(t, pf, "lookup etc/precise.txt")
		if pf {
			testing.expect_value(t, got.nodes[pid].mtime, u32(1700000042))
			testing.expect_value(t, got.nodes[pid].mtime_nsec, u32(123_456_789))
		}
		hid, hf := vfs_lookup_parts(&got, []string{"etc", "halfsec.txt"})
		testing.expect(t, hf, "lookup etc/halfsec.txt")
		if hf {
			testing.expect_value(t, got.nodes[hid].mtime, u32(1700000043))
			testing.expect_value(t, got.nodes[hid].mtime_nsec, u32(500_000_000))
		}
		did, df := vfs_lookup_parts(&got, []string{"etc", "seven_ns"})
		testing.expect(t, df, "lookup etc/seven_ns")
		if df {
			testing.expect_value(t, got.nodes[did].mtime, u32(1700000044))
			testing.expect_value(t, got.nodes[did].mtime_nsec, u32(7))
		}
	}
}
