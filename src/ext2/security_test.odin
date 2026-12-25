package ext2

import "core:encoding/endian"
import "core:mem"
import "core:strings"
import "core:testing"

// Regression tests for src/ext2 security audit remediations:
//   - H-3: gzip & zstd decompression ceilings, zstd single_seg window_size, RLE regen_size, per-block output limit
//   - H-4: PAX inverted-slice panic ("1 x\n"), PAX metadata cap, tar size/padding integer overflows, Tar_Stream_Parser size cap
//   - H-5 & C-1: ext2/ext4 dir entry '/' and '\x00' rejection, cyclic/over-depth extent trees, 32-bit ee_block wrap & 48-bit phys_start,
//                superblock underflow/inode_size/gdt_offset validation, sparse-inode RAM read ceiling
//   - L-1: normalize_path ".." / "." / NUL rejection and >max(u32) payload rejection in add_file / add_file_under / write_inode_data

@(private = "file")
TEST_EXT4_EXTENTS_FL   :: u32(0x0008_0000)
@(private = "file")
TEST_EXT4_EXTENT_MAGIC :: u16(0xF30A)

@(private = "file")
make_tar_header_with_base256_size :: proc(name: string, typeflag: u8, size: u64) -> [512]u8 {
	hdr: [512]u8
	copy(hdr[0:100], transmute([]u8)name)
	copy(hdr[100:108], transmute([]u8)string("0000644\x00"))
	copy(hdr[108:116], transmute([]u8)string("0000000\x00"))
	copy(hdr[116:124], transmute([]u8)string("0000000\x00"))
	// GNU base-256 encoding: high bit set in hdr[124], 8-byte big-endian u64 in hdr[128:136].
	hdr[124] = 0x80
	endian.put_u64(hdr[128:136], .Big, size)
	copy(hdr[136:148], transmute([]u8)string("00000000000\x00"))
	hdr[156] = typeflag
	copy(hdr[257:263], transmute([]u8)string("ustar\x00"))
	hdr[263] = '0'
	hdr[264] = '0'
	return hdr
}

@(test)
test_security_h3_gzip_decompress_ceiling :: proc(t: ^testing.T) {
	// Compress a 64 KiB all-zero payload (high compression ratio).
	zeros := make([]u8, 64 * 1024)
	defer delete(zeros)
	gz, cok := gzip_compress(zeros)
	testing.expect(t, cok && len(gz) < 2048, "gzip_compress 64 KiB zeros")
	if !cok do return
	defer delete(gz)

	// Exact ceiling succeeds.
	exact, eok := gzip_decompress(gz, context.allocator, 64 * 1024)
	testing.expect(t, eok && len(exact) == 64 * 1024, "gzip_decompress succeeds at exact ceiling")
	if eok do delete(exact)

	// One byte below ceiling rejects cleanly with zero leaks.
	over1, ook1 := gzip_decompress(gz, context.allocator, 64 * 1024 - 1)
	testing.expect(t, !ook1 && over1 == nil, "gzip_decompress rejects output exceeding ceiling by 1 byte")

	// Small ceiling rejects bomb quickly with zero leaks.
	over2, ook2 := gzip_decompress(gz, context.allocator, 1024)
	testing.expect(t, !ook2 && over2 == nil, "gzip_decompress rejects bomb at 1 KiB ceiling")

	// Negative ceiling rejects cleanly.
	neg, nok := gzip_decompress(gz, context.allocator, -1)
	testing.expect(t, !nok && neg == nil, "gzip_decompress rejects negative ceiling")

	// Multi-member concatenated gzip enforces cumulative ceiling across members.
	concat := make([dynamic]u8, 0, len(gz) * 2)
	defer delete(concat)
	append(&concat, ..gz)
	append(&concat, ..gz)

	mm_ok_out, mm_ok := gzip_decompress(concat[:], context.allocator, 128 * 1024)
	testing.expect(t, mm_ok && len(mm_ok_out) == 128 * 1024, "multi-member gzip succeeds at cumulative ceiling")
	if mm_ok do delete(mm_ok_out)

	mm_fail_out, mm_fail := gzip_decompress(concat[:], context.allocator, 128 * 1024 - 1)
	testing.expect(t, !mm_fail && mm_fail_out == nil, "multi-member gzip rejects when cumulative output exceeds ceiling")
}

@(test)
test_security_h3_zstd_ceilings_window_rle_and_block_limit :: proc(t: ^testing.T) {
	// 1. Multi-block RLE decompression bomb ceiling (4 x 1024B RLE blocks = 4096B total).
	rle_bomb := make([dynamic]u8)
	defer delete(rle_bomb)
	// Magic + FHD(single_seg=0, fcs_flag=0) + WD(0x00 => window_size = 1024).
	append(&rle_bomb, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00)
	for i in 0 ..< 4 {
		last := u32(1) if i == 3 else u32(0)
		bh := last | (u32(1) << 1) | (u32(1024) << 3) // blk_type=1 (RLE), size=1024
		append(&rle_bomb, u8(bh & 0xFF), u8((bh >> 8) & 0xFF), u8((bh >> 16) & 0xFF), 'A')
	}

	ok_out, ok_dec := decompress_zstd(rle_bomb[:], context.allocator, 4096)
	testing.expect(t, ok_dec && len(ok_out) == 4096, "zstd multi-block RLE succeeds at exact ceiling")
	if ok_dec {
		testing.expect(t, ok_out[0] == 'A' && ok_out[4095] == 'A', "zstd RLE payload intact")
		delete(ok_out)
	}

	over_out, over_ok := decompress_zstd(rle_bomb[:], context.allocator, 4095)
	testing.expect(t, !over_ok && over_out == nil, "zstd rejects output exceeding max_out_bytes by 1 byte")

	small_out, small_ok := decompress_zstd(rle_bomb[:], context.allocator, 512)
	testing.expect(t, !small_ok && small_out == nil, "zstd rejects bomb exceeding 512B ceiling")

	neg_out, neg_ok := decompress_zstd(rle_bomb[:], context.allocator, -1)
	testing.expect(t, !neg_ok && neg_out == nil, "zstd rejects negative max_out_bytes")

	// 2. single_seg frame with window_size (= fcs) > ZSTD_MAX_WINDOW_SIZE (512 MiB + 1) must be rejected.
	big_ss := make([dynamic]u8)
	defer delete(big_ss)
	// FHD: fcs_flag=3 (8-byte FCS), single_seg=1 => (3 << 6) | (1 << 5) = 0xE0
	append(&big_ss, 0x28, 0xB5, 0x2F, 0xFD, 0xE0)
	fcs_buf: [8]u8
	endian.put_u64(fcs_buf[:], .Little, ZSTD_MAX_WINDOW_SIZE + 1)
	append(&big_ss, ..fcs_buf[:])
	append(&big_ss, 0x01, 0x00, 0x00) // empty last raw block
	ss_out, ss_ok := decompress_zstd(big_ss[:])
	testing.expect(t, !ss_ok && ss_out == nil, "zstd rejects single_seg frame with window_size > ZSTD_MAX_WINDOW_SIZE")

	// 3. RLE literals with regen_size > ZSTD_MAX_BLOCK_SIZE (128 KiB + 1) in a Compressed_Block must be rejected.
	//    lit_type=1 (RLE), size_fmt=3 (20-bit regen_size=0x20001=131073):
	//    b0 = (1 << 4) | (3 << 2) | 1 = 0x1D, b1 = 0x00, b2 = 0x20, val='X', num_seq=0
	bad_rle_lit := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x40, // single_seg=0, WD=0x40 (256 KiB window)
		0x2D, 0x00, 0x00,                   // last=1, blk_type=2 (Compressed), blk_size=5
		0x1D, 0x00, 0x20, 'X', 0x00,        // RLE literals regen_size=131073 > 128 KiB, num_seq=0
	}
	rl_out, rl_ok := decompress_zstd(bad_rle_lit[:])
	testing.expect(t, !rl_ok && rl_out == nil, "zstd rejects RLE literals with regen_size > ZSTD_MAX_BLOCK_SIZE")

	// 4. Per-block decoded output limit: len(out) - block_start <= min(ZSTD_MAX_BLOCK_SIZE, window_size).
	// 4a. Compressed_Block with num_seq=0 and RLE literals regen_size=1025 > window_size=1024 must fail;
	//     regen_size=1024 == window_size=1024 must succeed.
	over_blk_lit := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00, // window_size = 1024
		0x25, 0x00, 0x00,                   // last=1, blk_type=2 (Compressed), blk_size=4
		0x15, 0x40, 'B', 0x00,              // RLE literals size_fmt=1, regen_size=1025, num_seq=0
	}
	obl_out, obl_ok := decompress_zstd(over_blk_lit[:])
	testing.expect(t, !obl_ok && obl_out == nil, "zstd rejects compressed block literals exceeding min(128K, window_size)")

	exact_blk_lit := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00, // window_size = 1024
		0x25, 0x00, 0x00,                   // last=1, blk_type=2 (Compressed), blk_size=4
		0x05, 0x40, 'B', 0x00,              // RLE literals size_fmt=1, regen_size=1024, num_seq=0
	}
	ebl_out, ebl_ok := decompress_zstd(exact_blk_lit[:])
	testing.expect(t, ebl_ok && len(ebl_out) == 1024, "zstd accepts compressed block literals equal to window_size")
	if ebl_ok do delete(ebl_out)

	// 4b. Compressed_Block with sequence match pushing block output to 10 + 1027 = 1037 > window_size(1024) must fail;
	//     10 + 515 = 525 <= window_size(1024) must succeed.
	//     RLE literals: regen_size=10 ('Z') => 0x51, 'Z'.
	//     num_seq=1 => 0x01; modes=0x54 (LL=RLE, OF=RLE, ML=RLE); symbols: ll=10, of=0 (rep0=1), ml=46 (1027 + 10b extra).
	//     rev bitstream: 10 zero bits + sentinel => {0x00, 0x04}.
	over_seq_blk := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00, // window_size = 1024
		0x4D, 0x00, 0x00,                   // last=1, blk_type=2 (Compressed), blk_size=9
		0x51, 'Z',                          // RLE literals: 10 x 'Z'
		0x01, 0x54, 10, 0, 46,              // 1 seq, all RLE: lit_len=10, offset=rep0(1), match_len=1027
		0x00, 0x04,                         // 10 extra bits (0) + sentinel bit
	}
	osb_out, osb_ok := decompress_zstd(over_seq_blk[:])
	testing.expect(t, !osb_ok && osb_out == nil, "zstd rejects compressed block sequence match exceeding window_size")

	ok_seq_blk := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00, // window_size = 1024
		0x4D, 0x00, 0x00,                   // last=1, blk_type=2 (Compressed), blk_size=9
		0x51, 'Z',                          // RLE literals: 10 x 'Z'
		0x01, 0x54, 10, 0, 45,              // 1 seq, all RLE: lit_len=10, offset=rep0(1), match_len=515
		0x00, 0x02,                         // 9 extra bits (0) + sentinel bit
	}
	ksb_out, ksb_ok := decompress_zstd(ok_seq_blk[:])
	testing.expect(t, ksb_ok && len(ksb_out) == 525, "zstd accepts compressed block sequence match within window_size")
	if ksb_ok do delete(ksb_out)
}

@(test)
test_security_h4_pax_inverted_slice_and_tar_overflow :: proc(t: ^testing.T) {
	// 1. parse_pax_records must not panic on inverted-slice inputs like "1 x\n", "2 x\n", or huge rec_len.
	bad_pax_cases := [?]string{
		"1 x\n",
		"2 x\n",
		"0 path=a\n",
		"-5 path=a\n",
		"9223372036854775807 path=a\n",
		"10 path=a\n9223372036854775807 path=b\n",
	}
	for raw in bad_pax_cases {
		pax: Pax_Overrides
		parse_pax_records(transmute([]u8)raw, &pax)
		pax_overrides_clear(&pax)
	}

	// Oversized PAX metadata (> TAR_MAX_META_SIZE) must be rejected/ignored without allocating.
	huge_pax := make([]u8, TAR_MAX_META_SIZE + 64)
	defer delete(huge_pax)
	copy(huge_pax, transmute([]u8)string("14 path=bad\n"))
	pax_big: Pax_Overrides
	parse_pax_records(huge_pax, &pax_big)
	testing.expect(t, len(pax_big.path) == 0, "oversized PAX metadata must be ignored")
	pax_overrides_clear(&pax_big)

	// 2. "1 x\n" PAX record embedded inside a real tar stream must not panic in unpack_tar_bytes or tar_cursor_next.
	pax_tar := make([dynamic]u8)
	defer delete(pax_tar)
	append_tar_entry(&pax_tar, "PaxHeaders/bad", 'x', transmute([]u8)string("1 x\n"), "", 0o644)
	append_tar_entry(&pax_tar, "ok.txt", '0', transmute([]u8)string("safe"), "", 0o644)
	append_tar_eof(&pax_tar)

	b_pax: Builder
	testing.expect(t, builder_init(&b_pax, 4), "builder_init for PAX test")
	defer builder_destroy(&b_pax)
	_, pax_uok := unpack_tar_bytes(&b_pax, pax_tar[:])
	testing.expect(t, pax_uok, "unpack_tar_bytes handles malformed '1 x\\n' PAX without panic")

	cur_pax := Tar_Cursor{tar_data = pax_tar[:], allocator = context.allocator}
	defer tar_cursor_destroy(&cur_pax)
	ent_pax, more_pax, cok_pax := tar_cursor_next(&cur_pax)
	testing.expect(t, cok_pax && more_pax && ent_pax.path == "ok.txt", "tar_cursor_next handles '1 x\\n' PAX without panic")

	// 3. Huge tar sizes near max(int) / max(u64) must not overflow pos + size or padded = (size + 511) & ~511.
	overflow_sizes := [?]u64{
		u64(max(int)) - 100, // wraps (size + 511) & ~511 and pos + size
		u64(max(int)),       // max signed int
		max(u64),            // max unsigned u64
	}
	for sz in overflow_sizes {
		bad_tar := make([dynamic]u8)
		hdr := make_tar_header_with_base256_size("overflow.bin", '0', sz)
		append(&bad_tar, ..hdr[:])
		append_tar_eof(&bad_tar)

		b_ov: Builder
		testing.expect(t, builder_init(&b_ov, 4), "builder_init overflow test")
		_, uok := unpack_tar_bytes(&b_ov, bad_tar[:])
		testing.expect(t, !uok, "unpack_tar_bytes rejects huge base-256 tar size cleanly")
		builder_destroy(&b_ov)

		cur := Tar_Cursor{tar_data = bad_tar[:], allocator = context.allocator}
		_, _, tok := tar_cursor_next(&cur)
		testing.expect(t, !tok, "tar_cursor_next rejects huge base-256 tar size cleanly")
		tar_cursor_destroy(&cur)

		delete(bad_tar)
	}

	// 4. Huge PAX size=9223372036854775807 must be rejected cleanly by unpack_tar_bytes, tar_cursor_next, and Tar_Stream_Parser.
	pax_sz_tar := make([dynamic]u8)
	defer delete(pax_sz_tar)
	append_pax_entry(&pax_sz_tar, []string{"size=9223372036854775807"})
	append_tar_entry(&pax_sz_tar, "huge_pax.bin", '0', nil, "", 0o644)
	append_tar_eof(&pax_sz_tar)

	b_psz: Builder
	testing.expect(t, builder_init(&b_psz, 4), "builder_init PAX size overflow")
	defer builder_destroy(&b_psz)
	_, psz_uok := unpack_tar_bytes(&b_psz, pax_sz_tar[:])
	testing.expect(t, !psz_uok, "unpack_tar_bytes rejects max(i64) PAX size")

	cur_psz := Tar_Cursor{tar_data = pax_sz_tar[:], allocator = context.allocator}
	defer tar_cursor_destroy(&cur_psz)
	_, _, psz_tok := tar_cursor_next(&cur_psz)
	testing.expect(t, !psz_tok, "tar_cursor_next rejects max(i64) PAX size")

	// 5. Tar_Stream_Parser rejects size > max(i64) - 512 before computing size + pad across all typeflags.
	stream_typeflags := [?]u8{'0', '5', '2', '1', '6'}
	for tf in stream_typeflags {
		p: Tar_Stream_Parser
		tar_stream_init(&p, Tar_Stream_Callbacks{})
		hdr := make_tar_header_with_base256_size("stream_ov", tf, u64(max(i64) - 511))
		ok_feed := tar_stream_feed(&p, hdr[:])
		testing.expect(t, !ok_feed, "Tar_Stream_Parser rejects size > max(i64)-512 before size+pad")
		tar_stream_destroy(&p)
	}

	p_pax: Tar_Stream_Parser
	tar_stream_init(&p_pax, Tar_Stream_Callbacks{})
	defer tar_stream_destroy(&p_pax)
	testing.expect(t, !tar_stream_feed(&p_pax, pax_sz_tar[:]), "Tar_Stream_Parser rejects PAX size=max(i64)")
}

@(test)
test_security_h5_c1_ext2_reader_hardening :: proc(t: ^testing.T) {
	// Build a clean 4 MiB baseline ext2 image with one regular file.
	b: Builder
	testing.expect(t, builder_init(&b, 4), "builder_init 4 MiB")
	defer builder_destroy(&b)
	file_ino, fok := add_file(&b, "/hello.txt", transmute([]u8)string("baseline-payload"), 0o644)
	testing.expect(t, fok, "add baseline file")
	base_img, fin_ok := finish(&b)
	testing.expect(t, fin_ok, "finish baseline image")

	// Helper to clone baseline image for each mutation test.
	clone_img :: proc(src: []u8) -> []u8 {
		dst := make([]u8, len(src))
		copy(dst, src)
		return dst
	}

	// Locate root directory's first data block and file_ino's raw inode offset.
	root_raw := read_inode_raw(base_img, EXT2_ROOT_INO)
	root_blk := read_u32le(root_raw, 40)
	root_blk_off := int(root_blk) * int(BLOCK_SIZE)
	hello_name_off := strings.index(string(base_img[root_blk_off : root_blk_off + int(BLOCK_SIZE)]), "hello.txt")
	testing.expect(t, hello_name_off >= 8, "found hello.txt in root dir block")

	// 1. reader_walk_dir rejects directory entries containing '/' or '\x00'.
	{
		img := clone_img(base_img)
		defer delete(img)
		img[root_blk_off + hello_name_off + 3] = '/' // "hel/o.txt"
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "reader_walk_dir rejects dir entry name containing '/'")
	}
	{
		img := clone_img(base_img)
		defer delete(img)
		img[root_blk_off + hello_name_off + 3] = 0 // "hel\x00o.txt"
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "reader_walk_dir rejects dir entry name containing NUL")
	}

	// Compute file_ino raw inode offset and a valid data block inside the image.
	file_raw_base := read_inode_raw(base_img, file_ino)
	file_data_blk := read_u32le(file_raw_base, 40)
	testing.expect(t, file_data_blk > 0, "file has valid data block")

	// 2a. Over-depth ext4 extent tree (depth = 6 > 5) must be rejected.
	{
		img := clone_img(base_img)
		defer delete(img)
		raw := read_inode_raw(img, file_ino)
		endian.put_u32(raw[32:36], .Little, TEST_EXT4_EXTENTS_FL)
		mem.zero(&raw[40], 60)
		endian.put_u16(raw[40:42], .Little, TEST_EXT4_EXTENT_MAGIC)
		endian.put_u16(raw[42:44], .Little, 0) // entries
		endian.put_u16(raw[44:46], .Little, 4) // max
		endian.put_u16(raw[46:48], .Little, 6) // depth=6 > 5
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "reader rejects ext4 extent tree with depth > 5")
	}

	// 2b. Cyclic ext4 extent tree (depth=1 node pointing to itself with depth=1) must be rejected immediately.
	{
		img := clone_img(base_img)
		defer delete(img)
		raw := read_inode_raw(img, file_ino)
		endian.put_u32(raw[32:36], .Little, TEST_EXT4_EXTENTS_FL)
		mem.zero(&raw[40], 60)
		endian.put_u16(raw[40:42], .Little, TEST_EXT4_EXTENT_MAGIC)
		endian.put_u16(raw[42:44], .Little, 1) // 1 index entry
		endian.put_u16(raw[44:46], .Little, 4)
		endian.put_u16(raw[46:48], .Little, 1) // depth=1
		// Index entry pointing to file_data_blk
		endian.put_u32(raw[52:56], .Little, 0)             // ei_block
		endian.put_u32(raw[56:60], .Little, file_data_blk) // ei_leaf_lo
		endian.put_u16(raw[60:62], .Little, 0)             // ei_leaf_hi

		// Craft self-referential extent node at file_data_blk with depth=1 (cycle!).
		blk := img[int(file_data_blk) * int(BLOCK_SIZE) : int(file_data_blk + 1) * int(BLOCK_SIZE)]
		mem.zero(&blk[0], len(blk))
		endian.put_u16(blk[0:2], .Little, TEST_EXT4_EXTENT_MAGIC)
		endian.put_u16(blk[2:4], .Little, 1)
		endian.put_u16(blk[4:6], .Little, 10)
		endian.put_u16(blk[6:8], .Little, 1) // depth=1 != expected_depth(0) => cycle rejected!
		endian.put_u32(blk[16:20], .Little, file_data_blk)

		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "reader rejects cyclic ext4 extent tree without infinite recursion")
	}

	// 2c. 48-bit phys_start with high 16 bits non-zero (>= total_blocks) must be rejected before u32 cast.
	{
		img := clone_img(base_img)
		defer delete(img)
		raw := read_inode_raw(img, file_ino)
		endian.put_u32(raw[32:36], .Little, TEST_EXT4_EXTENTS_FL)
		mem.zero(&raw[40], 60)
		endian.put_u16(raw[40:42], .Little, TEST_EXT4_EXTENT_MAGIC)
		endian.put_u16(raw[42:44], .Little, 1) // 1 leaf entry
		endian.put_u16(raw[44:46], .Little, 4)
		endian.put_u16(raw[46:48], .Little, 0) // depth=0
		endian.put_u32(raw[52:56], .Little, 0)             // ee_block
		endian.put_u16(raw[56:58], .Little, 1)             // ee_len
		endian.put_u16(raw[58:60], .Little, 1)             // ee_start_hi = 1 => phys_start = (1<<32)|file_data_blk >= total_blocks
		endian.put_u32(raw[60:64], .Little, file_data_blk) // ee_start_lo

		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "reader rejects 48-bit extent phys_start >= total_blocks before u32 truncation")
	}

	// 2d. 32-bit ee_block + b wraparound must NOT overwrite logical block 0.
	{
		img := clone_img(base_img)
		defer delete(img)
		raw := read_inode_raw(img, file_ino)
		endian.put_u32(raw[32:36], .Little, TEST_EXT4_EXTENTS_FL)
		mem.zero(&raw[40], 60)
		endian.put_u16(raw[40:42], .Little, TEST_EXT4_EXTENT_MAGIC)
		endian.put_u16(raw[42:44], .Little, 1)
		endian.put_u16(raw[44:46], .Little, 4)
		endian.put_u16(raw[46:48], .Little, 0)
		// ee_block = 0xFFFF_FFFF, ee_len = 2 => previously 0xFFFF_FFFF + 1 wrapped to 0 and overwrote block 0!
		endian.put_u32(raw[52:56], .Little, 0xFFFF_FFFF)
		endian.put_u16(raw[56:58], .Little, 2)
		endian.put_u16(raw[58:60], .Little, 0)
		endian.put_u32(raw[60:64], .Little, file_data_blk)

		tree, ok := read_ext2_to_vfs(img)
		testing.expect(t, ok, "reader handles high ee_block without u32 wraparound")
		if ok {
			defer vfs_destroy(&tree)
			nid, found := vfs_lookup_parts(&tree, []string{"hello.txt"})
			testing.expect(t, found && len(tree.nodes[nid].data) == len("baseline-payload"), "found hello.txt")
			all_zero := true
			for ch in tree.nodes[nid].data {
				if ch != 0 {
					all_zero = false
					break
				}
			}
			testing.expect(t, all_zero, "wrapped ee_block+1 must not overwrite logical block 0")
		}
	}

	// 3. Superblock validation: first_data_block >= total_blocks, bad inode_size, gdt_offset >= file_size.
	{
		// first_data_block == total_blocks (would underflow / wrap)
		img := clone_img(base_img)
		defer delete(img)
		total_blks := read_u32le(img, 1024 + 4)
		endian.put_u32(img[1024 + 20 : 1024 + 24], .Little, total_blks)
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "superblock rejects first_data_block == total_blocks")
	}
	{
		// first_data_block == 0xFFFF_FFFF (would underflow total_blocks - first_data_block and wrap gdt_blk to 0)
		img := clone_img(base_img)
		defer delete(img)
		endian.put_u32(img[1024 + 20 : 1024 + 24], .Little, 0xFFFF_FFFF)
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "superblock rejects first_data_block == 0xFFFF_FFFF")
	}
	{
		// Non-power-of-2 inode_size (192)
		img := clone_img(base_img)
		defer delete(img)
		endian.put_u16(img[1024 + 88 : 1024 + 90], .Little, 192)
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "superblock rejects non-power-of-2 inode_size")
	}
	{
		// inode_size > block_size (8192 > 4096)
		img := clone_img(base_img)
		defer delete(img)
		endian.put_u16(img[1024 + 88 : 1024 + 90], .Little, 8192)
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "superblock rejects inode_size > block_size")
	}
	{
		// inode_size < 128 in rev 1 (64)
		img := clone_img(base_img)
		defer delete(img)
		endian.put_u16(img[1024 + 88 : 1024 + 90], .Little, 64)
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "superblock rejects inode_size < 128 in rev 1")
	}
	{
		// first_data_block == total_blocks - 1 => gdt_blk == total_blocks => gdt_offset == file_size
		img := clone_img(base_img)
		defer delete(img)
		total_blks := read_u32le(img, 1024 + 4)
		endian.put_u32(img[1024 + 20 : 1024 + 24], .Little, total_blks - 1)
		tree, ok := read_ext2_to_vfs(img)
		if ok do vfs_destroy(&tree)
		testing.expect(t, !ok, "superblock rejects gdt_offset >= file_size")
	}

	// 4. Sparse-inode RAM allocation ceiling in reader_read_inode_data.
	{
		img := clone_img(base_img)
		defer delete(img)
		raw := read_inode_raw(img, file_ino)
		// Turn hello.txt into a 1 MiB sparse file (all zero block pointers, i_size = 1 MiB).
		endian.put_u32(raw[4:8], .Little, 1024 * 1024)
		endian.put_u32(raw[28:32], .Little, 0)
		mem.zero(&raw[40], 60)

		// Reject when ceiling < 1 MiB.
		t_fail, ok_fail := read_ext2_to_vfs(img, context.allocator, 64 * 1024)
		if ok_fail do vfs_destroy(&t_fail)
		testing.expect(t, !ok_fail, "reader rejects sparse inode exceeding max_file_bytes ceiling")

		// Succeed when ceiling >= 1 MiB.
		t_ok, ok_pass := read_ext2_to_vfs(img, context.allocator, 1024 * 1024)
		testing.expect(t, ok_pass, "reader accepts sparse inode within max_file_bytes ceiling")
		if ok_pass {
			defer vfs_destroy(&t_ok)
			nid, found := vfs_lookup_parts(&t_ok, []string{"hello.txt"})
			testing.expect(t, found && len(t_ok.nodes[nid].data) == 1024 * 1024, "sparse inode materialized to exact size")
		}
	}
}

@(test)
test_security_l1_normalize_path_and_payload_bounds :: proc(t: ^testing.T) {
	// 1. normalize_path accepts clean paths and rejects "..", inner ".", empty segments, and NUL bytes.
	{
		n, ok := normalize_path("/etc/passwd")
		testing.expect(t, ok && n == "etc/passwd", "normalize /etc/passwd")
	}
	{
		n, ok := normalize_path("./bin/sh/")
		testing.expect(t, ok && n == "bin/sh", "normalize ./bin/sh/")
	}
	{
		n, ok := normalize_path(".")
		testing.expect(t, ok && n == "", "normalize '.' to root")
	}
	{
		n, ok := normalize_path("/")
		testing.expect(t, ok && n == "", "normalize '/' to root")
	}

	bad_paths := [?]string{
		"..",
		"../etc/passwd",
		"/../etc/passwd",
		"./../etc/passwd",
		"etc/../passwd",
		"etc/..",
		"etc/./passwd",
		"etc//passwd",
		"etc/bad\x00name",
	}
	for bp in bad_paths {
		n, ok := normalize_path(bp)
		testing.expectf(t, !ok && n == "", "normalize_path must reject %q", bp)
	}

	// 2. Builder helpers reject traversal paths cleanly.
	b: Builder
	testing.expect(t, builder_init(&b, 4), "builder_init 4 MiB")
	defer builder_destroy(&b)

	_, ok_seed := add_file(&b, "/etc/seed.txt", transmute([]u8)string("ok"), 0o644)
	testing.expect(t, ok_seed, "add valid seed file")

	_, ok_d := add_dir(&b, "../escape_dir", 0o755)
	testing.expect(t, !ok_d, "add_dir rejects '..' path")

	_, ok_f := add_file(&b, "etc/../escape.txt", transmute([]u8)string("x"), 0o644)
	testing.expect(t, !ok_f, "add_file rejects '..' path")

	_, ok_s := add_symlink(&b, "../escape_sym", "/bin/sh")
	testing.expect(t, !ok_s, "add_symlink rejects '..' path")

	testing.expect(t, !add_hardlink(&b, "../escape_hl", "/etc/seed.txt"), "add_hardlink rejects '..' link path")
	testing.expect(t, !add_hardlink(&b, "/etc/hl", "../etc/seed.txt"), "add_hardlink rejects '..' target path")

	// 3. Payloads with len(data) > max(u32) must be rejected cleanly before allocation/truncation.
	//    Construct a non-allocating slice header of length max(u32)+1 (never dereferenced).
	dummy: u8 = 0
	oversized := mem.slice_ptr(&dummy, int(u64(max(u32)) + 1))

	_, ov_f := add_file(&b, "/huge.bin", oversized, 0o644)
	testing.expect(t, !ov_f, "add_file rejects payload len > max(u32)")

	_, ov_fu := add_file_under(&b, EXT2_ROOT_INO, "huge_under.bin", oversized, 0o644, 0, 0, 0)
	testing.expect(t, !ov_fu, "add_file_under rejects payload len > max(u32)")

	_, ov_wd := write_inode_data(&b, EXT2_ROOT_INO, oversized)
	testing.expect(t, !ov_wd, "write_inode_data rejects payload len > max(u32)")
}
