package ext2

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
test_ext2_reader_roundtrip :: proc(t: ^testing.T) {
	src: VFS_Tree
	vfs_init(&src, context.allocator)
	defer vfs_destroy(&src)

	vfs_set_dir(&src, []string{"app"}, 0o755, 1000, 1000, 1700000000)
	vfs_set_dir(&src, []string{"app", "sub"}, 0o750, 0, 0, 1700000001)
	vfs_set_file(&src, []string{"app", "hello.txt"}, transmute([]u8)string("hello ext2 reader!\n"), 0o644, 1000, 1000, 1700000002)

	// Multi-block file (> 12 direct blocks = > 48 KiB) to exercise single-indirect blocks.
	big_data := make([]u8, 70_000)
	defer delete(big_data)
	for i in 0 ..< len(big_data) {
		big_data[i] = u8((i * 31 + 7) & 0xFF)
	}
	vfs_set_file(&src, []string{"app", "big.bin"}, big_data, 0o600, 0, 0, 1700000003)

	// Fast symlink (<= 60 bytes) and slow symlink (> 60 bytes).
	vfs_set_symlink(&src, []string{"app", "fast_link"}, "hello.txt", 0, 0, 1700000004)
	long_target := strings.repeat("a/", 40)
	defer delete(long_target)
	vfs_set_symlink(&src, []string{"app", "slow_link"}, long_target, 0, 0, 1700000005)

	// Hardlink.
	testing.expect(t, vfs_set_hardlink(&src, []string{"app", "hello_hl.txt"}, []string{"app", "hello.txt"}), "hardlink set")

	img, _, build_ok := vfs_build_ext2(&src, OCI_Build_Options{min_size_mib = 4, skip_default_mountpoints = true})
	testing.expect(t, build_ok && len(img) > 0, "vfs_build_ext2 failed")
	defer delete(img)

	got, read_ok := read_ext2_to_vfs(img)
	testing.expect(t, read_ok, "read_ext2_to_vfs failed")
	defer vfs_destroy(&got)

	// Verify file contents & metadata.
	fid, fok := vfs_lookup_parts(&got, []string{"app", "hello.txt"})
	testing.expect(t, fok, "missing hello.txt")
	if fok {
		testing.expect_value(t, string(got.nodes[fid].data), "hello ext2 reader!\n")
		testing.expect_value(t, got.nodes[fid].mode, u16(0o644))
		testing.expect_value(t, got.nodes[fid].uid, u16(1000))
		testing.expect_value(t, got.nodes[fid].gid, u16(1000))
	}

	// Verify big indirect file byte-for-byte.
	bid, bok := vfs_lookup_parts(&got, []string{"app", "big.bin"})
	testing.expect(t, bok, "missing big.bin")
	if bok {
		testing.expect_value(t, len(got.nodes[bid].data), len(big_data))
		mismatch := false
		for i in 0 ..< min(len(got.nodes[bid].data), len(big_data)) {
			if got.nodes[bid].data[i] != big_data[i] {
				mismatch = true
				break
			}
		}
		testing.expect(t, !mismatch, "big.bin contents corrupted across indirect blocks")
	}

	// Verify fast & slow symlinks.
	flid, flok := vfs_lookup_parts(&got, []string{"app", "fast_link"})
	testing.expect(t, flok && got.nodes[flid].kind == .Symlink && got.nodes[flid].target == "hello.txt", "fast symlink mismatch")
	slid, slok := vfs_lookup_parts(&got, []string{"app", "slow_link"})
	testing.expect(t, slok && got.nodes[slid].kind == .Symlink && got.nodes[slid].target == long_target, "slow symlink mismatch")

	// Verify hardlink shares node_id.
	hlid, hlok := vfs_lookup_parts(&got, []string{"app", "hello_hl.txt"})
	testing.expect(t, hlok && hlid == fid, "hardlink did not share vnode")
}

@(test)
test_tar_writer_pax_diff_whiteouts_and_gzip_layer :: proc(t: ^testing.T) {
	before: VFS_Tree
	vfs_init(&before, context.allocator)
	defer vfs_destroy(&before)

	vfs_set_dir(&before, []string{"etc"}, 0o755, 0, 0, 0)
	vfs_set_file(&before, []string{"etc", "keep.conf"}, transmute([]u8)string("v1"), 0o644, 0, 0, 0)
	vfs_set_file(&before, []string{"etc", "remove_me.conf"}, transmute([]u8)string("bye"), 0o644, 0, 0, 0)
	vfs_set_file(&before, []string{"etc", "swap_to_dir"}, transmute([]u8)string("was file"), 0o644, 0, 0, 0)

	after := vfs_clone(&before)
	defer vfs_destroy(&after)

	// Modify file, delete file, swap file->dir, add deep long-path file (>100 chars), inject default resolv.conf.
	vfs_set_file(&after, []string{"etc", "keep.conf"}, transmute([]u8)string("v2-updated"), 0o600, 0, 0, 0)
	if etc_id, ok := vfs_lookup_parts(&after, []string{"etc"}); ok {
		vfs_unlink_child(&after, etc_id, "remove_me.conf")
	}
	vfs_set_dir(&after, []string{"etc", "swap_to_dir"}, 0o755, 0, 0, 0)
	vfs_set_file(&after, []string{"etc", "swap_to_dir", "inside.txt"}, transmute([]u8)string("now inside dir"), 0o644, 0, 0, 0)
	vfs_set_file(&after, []string{"etc", "resolv.conf"}, transmute([]u8)string("nameserver 10.0.2.3\n"), 0o644, 0, 0, 0)

	long_seg := strings.repeat("segment_", 16) // 128 chars -> forces PAX header
	defer delete(long_seg)
	vfs_set_file(&after, []string{"deep", long_seg, "payload.txt"}, transmute([]u8)string("pax-ok"), 0o755, 1000, 1000, 0)

	tar_bytes, dstats, dok := diff_vfs_to_tar(&before, &after, Diff_Options{ignore_default_resolv_conf = true})
	testing.expect(t, dok && len(tar_bytes) > 0, "diff_vfs_to_tar failed")
	defer delete(tar_bytes)

	testing.expect(t, dstats.whiteouts >= 2, "expected whiteouts for deletion and file->dir swap")
	testing.expect(t, is_tar_archive(tar_bytes), "raw tar should be detected as tar archive")

	// Compress to gzip OCI layer and verify detection + round-trip application onto `before`.
	gz_bytes, gok := compress_tar_to_oci_layer(tar_bytes)
	testing.expect(t, gok && len(gz_bytes) > 0, "compress_tar_to_oci_layer failed")
	defer delete(gz_bytes)
	testing.expect_value(t, detect_layer_encoding(gz_bytes), Layer_Encoding.Gzip)
	testing.expect(t, is_tar_archive(gz_bytes), "gzip tar should be detected as tar archive")

	rebuilt := vfs_clone(&before)
	defer vfs_destroy(&rebuilt)
	astats, aok := vfs_apply_layer_bytes(&rebuilt, gz_bytes)
	testing.expect(t, aok, "vfs_apply_layer_bytes failed")
	testing.expect(t, astats.whiteouts_applied >= 1, "expected whiteout applied")

	// Verify removed file is gone.
	_, rm_found := vfs_lookup_parts(&rebuilt, []string{"etc", "remove_me.conf"})
	testing.expect(t, !rm_found, "remove_me.conf should be deleted by whiteout")

	// Verify transient resolv.conf was ignored.
	_, rc_found := vfs_lookup_parts(&rebuilt, []string{"etc", "resolv.conf"})
	testing.expect(t, !rc_found, "default guest resolv.conf should have been ignored")

	// Verify modified file.
	kid, kok := vfs_lookup_parts(&rebuilt, []string{"etc", "keep.conf"})
	testing.expect(t, kok && string(rebuilt.nodes[kid].data) == "v2-updated" && rebuilt.nodes[kid].mode == 0o600, "keep.conf mismatch")

	// Verify file->dir swap.
	iid, iok := vfs_lookup_parts(&rebuilt, []string{"etc", "swap_to_dir", "inside.txt"})
	testing.expect(t, iok && string(rebuilt.nodes[iid].data) == "now inside dir", "swap_to_dir mismatch")

	// Verify PAX long path.
	pid, pok := vfs_lookup_parts(&rebuilt, []string{"deep", long_seg, "payload.txt"})
	testing.expect(t, pok && string(rebuilt.nodes[pid].data) == "pax-ok" && rebuilt.nodes[pid].uid == 1000, "PAX long path mismatch")
}

@(test)
test_usr_merged_symlink_preservation_and_resolution :: proc(t: ^testing.T) {
	// Simulate a usr-merged Debian/Python base image: /usr/bin/dash, /usr/bin/sh -> dash, /bin -> usr/bin.
	base: VFS_Tree
	vfs_init(&base, context.allocator)
	defer vfs_destroy(&base)

	vfs_set_dir(&base, []string{"usr"}, 0o755, 0, 0, 0)
	vfs_set_dir(&base, []string{"usr", "bin"}, 0o755, 0, 0, 0)
	vfs_set_file(&base, []string{"usr", "bin", "dash"}, transmute([]u8)string("ELF-dash"), 0o755, 0, 0, 0)
	vfs_set_symlink(&base, []string{"usr", "bin", "sh"}, "dash", 0, 0, 0)
	vfs_set_symlink(&base, []string{"bin"}, "usr/bin", 0, 0, 0)

	// 1. Writing /bin/uv via vfs_set_file (e.g. COPY --from=... /uv /bin/) must preserve /bin -> usr/bin
	//    and keep /bin/sh intact while placing uv inside /usr/bin.
	after := vfs_clone(&base)
	defer vfs_destroy(&after)
	vfs_set_file(&after, []string{"bin", "uv"}, transmute([]u8)string("ELF-uv"), 0o755, 0, 0, 0)
	// Also test directory-over-symlink leaf semantics: tar entry `bin/` must merge into usr/bin, not unlink /bin.
	vfs_set_dir(&after, []string{"bin"}, 0o755, 0, 0, 0)

	bin_lid, bin_lok := vfs_lookup_parts(&after, []string{"bin"}, false)
	testing.expect(t, bin_lok && after.nodes[bin_lid].kind == .Symlink && after.nodes[bin_lid].target == "usr/bin", "/bin symlink must remain intact")
	bin_did, bin_dok := vfs_lookup_parts(&after, []string{"bin"}, true)
	testing.expect(t, bin_dok && after.nodes[bin_did].kind == .Dir, "/bin with follow_final=true must resolve to usr/bin dir")

	sh_id, sh_ok := vfs_lookup_parts(&after, []string{"bin", "sh"}, false)
	testing.expect(t, sh_ok && after.nodes[sh_id].kind == .Symlink && after.nodes[sh_id].target == "dash", "/bin/sh symlink must remain intact")
	sh_real, sh_real_ok := vfs_lookup_parts(&after, []string{"bin", "sh"}, true)
	testing.expect(t, sh_real_ok && after.nodes[sh_real].kind == .File && string(after.nodes[sh_real].data) == "ELF-dash", "/bin/sh target must resolve to dash")

	uv_via_bin, uv1_ok := vfs_lookup_parts(&after, []string{"bin", "uv"})
	uv_via_usr, uv2_ok := vfs_lookup_parts(&after, []string{"usr", "bin", "uv"})
	testing.expect(t, uv1_ok && uv2_ok && uv_via_bin == uv_via_usr && string(after.nodes[uv_via_usr].data) == "ELF-uv", "/bin/uv must land in /usr/bin/uv")

	// 2. Verify diff_vfs_to_tar emits usr/bin/uv without clobbering /bin symlink, and round-trips through ext2.
	diff_tar, _, dok := diff_vfs_to_tar(&base, &after)
	testing.expect(t, dok && len(diff_tar) > 0, "diff_vfs_to_tar should capture usr/bin/uv")
	defer delete(diff_tar)

	rebuilt := vfs_clone(&base)
	defer vfs_destroy(&rebuilt)
	_, aok := vfs_apply_layer_bytes(&rebuilt, diff_tar)
	testing.expect(t, aok, "apply diff tar onto usr-merged base")

	img, _, bok := vfs_build_ext2(&rebuilt, OCI_Build_Options{min_size_mib = 4, skip_default_mountpoints = true})
	testing.expect(t, bok && len(img) > 0, "build ext2 from usr-merged VFS")
	defer delete(img)

	from_ext2, rok := read_ext2_to_vfs(img)
	testing.expect(t, rok, "read_ext2_to_vfs on usr-merged image")
	defer vfs_destroy(&from_ext2)

	e_bin, e_bin_ok := vfs_lookup_parts(&from_ext2, []string{"bin"}, false)
	testing.expect(t, e_bin_ok && from_ext2.nodes[e_bin].kind == .Symlink && from_ext2.nodes[e_bin].target == "usr/bin", "ext2 round-trip must preserve /bin -> usr/bin")
	e_sh, e_sh_ok := vfs_lookup_parts(&from_ext2, []string{"bin", "sh"}, true)
	testing.expect(t, e_sh_ok && string(from_ext2.nodes[e_sh].data) == "ELF-dash", "ext2 round-trip must preserve /bin/sh")
	e_uv, e_uv_ok := vfs_lookup_parts(&from_ext2, []string{"bin", "uv"})
	testing.expect(t, e_uv_ok && string(from_ext2.nodes[e_uv].data) == "ELF-uv", "ext2 round-trip must preserve /bin/uv")

	// 3. Verify OCI tar extraction with `bin/` + `bin/uvx` over `/bin -> usr/bin` preserves symlink.
	tw: Tar_Writer
	tar_writer_init(&tw, context.allocator)
	tar_writer_add_dir(&tw, "bin", 0o755, 0, 0, 0)
	tar_writer_add_file(&tw, "bin/uvx", transmute([]u8)string("ELF-uvx"), 0o755, 0, 0, 0)
	layer_tar := tar_writer_finish(&tw)
	defer delete(layer_tar)

	_, lok := vfs_apply_layer_bytes(&from_ext2, layer_tar)
	testing.expect(t, lok, "apply OCI tar containing bin/ and bin/uvx")
	e_bin2, e_bin2_ok := vfs_lookup_parts(&from_ext2, []string{"bin"}, false)
	testing.expect(t, e_bin2_ok && from_ext2.nodes[e_bin2].kind == .Symlink && from_ext2.nodes[e_bin2].target == "usr/bin", "OCI tar dir entry must keep /bin symlink")
	e_uvx, e_uvx_ok := vfs_lookup_parts(&from_ext2, []string{"usr", "bin", "uvx"})
	testing.expect(t, e_uvx_ok && string(from_ext2.nodes[e_uvx].data) == "ELF-uvx", "OCI tar /bin/uvx must land in /usr/bin/uvx")
	e_sh2, e_sh2_ok := vfs_lookup_parts(&from_ext2, []string{"bin", "sh"}, true)
	testing.expect(t, e_sh2_ok && string(from_ext2.nodes[e_sh2].data) == "ELF-dash", "/bin/sh must survive OCI tar layer")
}

@(test)
test_vfs_symlink_edge_cases_chains_clamping_dangling_and_loops :: proc(t: ^testing.T) {
	tree: VFS_Tree
	vfs_init(&tree, context.allocator)
	defer vfs_destroy(&tree)

	// Relative, absolute, chained symlinks, and `..` clamping past root.
	vfs_set_dir(&tree, []string{"real", "target"}, 0o755, 0, 0, 0)
	vfs_set_symlink(&tree, []string{"a", "b", "rel_link"}, "../../real/target", 0, 0, 0)
	vfs_set_symlink(&tree, []string{"abs_link"}, "/a/b/rel_link", 0, 0, 0)
	vfs_set_symlink(&tree, []string{"escape_link"}, "../../../../../../real/target", 0, 0, 0)

	vfs_set_file(&tree, []string{"abs_link", "hello.txt"}, transmute([]u8)string("chained-ok"), 0o644, 0, 0, 0)
	fid, fok := vfs_lookup_parts(&tree, []string{"real", "target", "hello.txt"})
	testing.expect(t, fok && string(tree.nodes[fid].data) == "chained-ok", "chained relative+absolute symlink write should reach /real/target/hello.txt")

	eid, eok := vfs_lookup_parts(&tree, []string{"escape_link", "hello.txt"})
	testing.expect(t, eok && eid == fid, ".. clamping symlink should resolve inside root")

	// Dangling symlink: writing through it must create target directory chain and keep symlink intact.
	vfs_set_symlink(&tree, []string{"dangling_bin"}, "opt/custom/bin", 0, 0, 0)
	vfs_set_file(&tree, []string{"dangling_bin", "tool"}, transmute([]u8)string("tool-data"), 0o755, 0, 0, 0)
	dlid, dlok := vfs_lookup_parts(&tree, []string{"dangling_bin"}, false)
	testing.expect(t, dlok && tree.nodes[dlid].kind == .Symlink && tree.nodes[dlid].target == "opt/custom/bin", "dangling symlink must stay intact")
	tid, tok := vfs_lookup_parts(&tree, []string{"opt", "custom", "bin", "tool"})
	testing.expect(t, tok && string(tree.nodes[tid].data) == "tool-data", "dangling symlink target chain must be auto-created")

	// Symlink to regular file: creating dir over symlink replaces symlink, not target file.
	vfs_set_file(&tree, []string{"precious.txt"}, transmute([]u8)string("keep-me"), 0o644, 0, 0, 0)
	vfs_set_symlink(&tree, []string{"sym_to_file"}, "precious.txt", 0, 0, 0)
	vfs_set_dir(&tree, []string{"sym_to_file"}, 0o755, 0, 0, 0)
	pfid, pfok := vfs_lookup_parts(&tree, []string{"precious.txt"})
	testing.expect(t, pfok && tree.nodes[pfid].kind == .File && string(tree.nodes[pfid].data) == "keep-me", "target file must not be clobbered")
	sfid, sfok := vfs_lookup_parts(&tree, []string{"sym_to_file"}, false)
	testing.expect(t, sfok && tree.nodes[sfid].kind == .Dir, "symlink-to-file replaced with dir")

	// Symlink loop protection (must terminate cleanly and not corrupt tree).
	vfs_set_symlink(&tree, []string{"loop_a"}, "loop_b", 0, 0, 0)
	vfs_set_symlink(&tree, []string{"loop_b"}, "loop_a", 0, 0, 0)
	_, loop_ok := vfs_lookup_parts(&tree, []string{"loop_a", "child"})
	testing.expect(t, !loop_ok, "symlink loop lookup must fail cleanly")
	_, loop_follow_ok := vfs_lookup_parts(&tree, []string{"loop_a"}, true)
	testing.expect(t, !loop_follow_ok, "symlink loop follow_final must fail cleanly")
	_, ensure_ok := vfs_ensure_dir_parts_checked(&tree, []string{"loop_a", "sub"})
	testing.expect(t, !ensure_ok, "vfs_ensure_dir_parts_checked must fail cleanly on symlink loop")
	// Loop symlinks remain intact and writing through them is a safe no-op.
	vfs_set_file(&tree, []string{"loop_a", "x"}, transmute([]u8)string("nope"), 0o644, 0, 0, 0)
	la_id, la_ok := vfs_lookup_parts(&tree, []string{"loop_a"}, false)
	testing.expect(t, la_ok && tree.nodes[la_id].kind == .Symlink, "loop_a symlink intact")
}

@(test)
test_accel_libz_multimember_cc_sha256_and_neon_simd :: proc(t: ^testing.T) {
	// 1. CommonCrypto hardware SHA-256 against NIST test vectors (one-shot + streaming).
	h_empty := sha256_bytes_hex(nil)
	defer delete(h_empty)
	testing.expect_value(t, h_empty, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

	h_abc := sha256_bytes_hex(transmute([]u8)string("abc"))
	defer delete(h_abc)
	testing.expect_value(t, h_abc, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

	s: SHA256_Stream
	sha256_init(&s)
	sha256_update(&s, transmute([]u8)string("a"))
	sha256_update(&s, transmute([]u8)string("bc"))
	d_abc := sha256_final_digest(&s)
	defer delete(d_abc)
	testing.expect_value(t, d_abc, "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

	// 2. libz single-member and multi-member concatenated gzip round-trip.
	p1 := "first-member-payload-"
	p2 := "second-member-payload-with-more-bytes-0123456789"
	p3 := "third-member-ok!"
	gz1, ok1 := gzip_compress(transmute([]u8)string(p1))
	testing.expect(t, ok1, "gzip_compress p1")
	defer delete(gz1)
	gz2, ok2 := gzip_compress(transmute([]u8)string(p2))
	testing.expect(t, ok2, "gzip_compress p2")
	defer delete(gz2)
	gz3, ok3 := gzip_compress(transmute([]u8)string(p3))
	testing.expect(t, ok3, "gzip_compress p3")
	defer delete(gz3)

	concat := make([dynamic]u8, 0, len(gz1) + len(gz2) + len(gz3))
	defer delete(concat)
	append(&concat, ..gz1)
	append(&concat, ..gz2)
	append(&concat, ..gz3)

	dec, dok := gzip_decompress(concat[:])
	testing.expect(t, dok, "multi-member gzip_decompress failed")
	defer delete(dec)
	testing.expect_value(t, string(dec), "first-member-payload-second-member-payload-with-more-bytes-0123456789third-member-ok!")

	// Truncated / corrupt gzip must fail cleanly with 0 leaks.
	_, bad_ok := gzip_decompress(gz1[:len(gz1) / 2])
	testing.expect(t, !bad_ok, "truncated gzip must fail")
	_, bad_magic := gzip_decompress(transmute([]u8)string("not-gzip-at-all"))
	testing.expect(t, !bad_magic, "non-gzip magic must fail")

	// 3. ARM64 NEON SIMD block_is_all_zero & bytes_equal_simd across alignments and tails.
	buf := make([]u8, 4096 + 19)
	defer delete(buf)
	testing.expect(t, block_is_all_zero(buf), "zero buffer must test all-zero")
	testing.expect(t, block_is_all_zero(buf[3:]), "unaligned zero slice must test all-zero")
	for pos in ([?]int{0, 1, 15, 16, 63, 64, 1023, 1024, 4095, len(buf) - 1}) {
		buf[pos] = 0x42
		testing.expectf(t, !block_is_all_zero(buf), "nonzero byte at %d must be detected", pos)
		buf[pos] = 0
	}

	b2 := make([]u8, len(buf))
	defer delete(b2)
	for i in 0 ..< len(buf) {
		buf[i] = u8((i * 17 + 3) & 0xFF)
		b2[i] = buf[i]
	}
	testing.expect(t, bytes_equal_simd(buf, b2), "identical slices equal")
	b2[len(b2) - 1] ~= 1
	testing.expect(t, !bytes_equal_simd(buf, b2), "tail mismatch detected")
	b2[len(b2) - 1] ~= 1
	b2[1337] ~= 0x80
	testing.expect(t, !bytes_equal_simd(buf, b2), "mid mismatch detected")
}

@(test)
test_sparse_ext2_file_writer_pread_reader_and_xattr_whiteouts :: proc(t: ^testing.T) {
	// 1. Build a 256 MiB logical ext2 image containing sparse zero-filled data + real files via file sink.
	src: VFS_Tree
	vfs_init(&src, context.allocator)
	defer vfs_destroy(&src)

	vfs_set_dir(&src, []string{"upper"}, 0o755, 0, 0, 1700000000)
	vfs_set_dir(&src, []string{"upper", "sub"}, 0o750, 1000, 1000, 1700000001)
	vfs_set_file(&src, []string{"upper", "sub", "hello.txt"}, transmute([]u8)string("sparse-hello!\n"), 0o644, 1000, 1000, 1700000002)
	// 128 KiB file whose middle 64 KiB are all zeros (exercises NEON zero-block skipping + indirect blocks).
	mixed := make([]u8, 128 * 1024)
	defer delete(mixed)
	for i in 0 ..< 32 * 1024 do mixed[i] = u8((i * 13 + 5) & 0xFF)
	for i in 96 * 1024 ..< 128 * 1024 do mixed[i] = u8((i * 7 + 11) & 0xFF)
	vfs_set_file(&src, []string{"upper", "mixed.bin"}, mixed, 0o600, 0, 0, 1700000003)
	vfs_set_symlink(&src, []string{"upper", "lnk"}, "sub/hello.txt", 0, 0, 1700000004)

	img_path := fmt.aprintf("/tmp/dokar-sparse-test-%d.img", posix.getpid())
	defer {
		_ = os.remove(img_path)
		delete(img_path)
	}

	stats, bok := vfs_build_ext2_to_file(&src, img_path, OCI_Build_Options{
		min_size_mib             = 256,
		skip_default_mountpoints = true,
	})
	testing.expect(t, bok, "vfs_build_ext2_to_file failed")
	testing.expect_value(t, stats.image_size_mib, u32(256))

	// Verify logical size is 256 MiB while actual allocated disk blocks are tiny (< 8 MiB on APFS).
	cpath := strings.clone_to_cstring(img_path)
	defer delete(cpath)
	st: posix.stat_t
	testing.expect(t, posix.stat(cpath, &st) == .OK, "stat sparse ext2")
	testing.expect_value(t, i64(st.st_size), i64(256 * 1024 * 1024))
	alloc_bytes := i64(st.st_blocks) * 512
	testing.expectf(t, alloc_bytes < 8 * 1024 * 1024, "expected sparse APFS allocation < 8 MiB, got %d bytes", alloc_bytes)

	// 2. Read ONLY /upper via sparse pread reader and verify byte-for-byte integrity.
	upper_got, rok := read_ext2_subpath_to_vfs(img_path, "upper")
	testing.expect(t, rok, "read_ext2_subpath_to_vfs failed")
	defer vfs_destroy(&upper_got)

	hid, hok := vfs_lookup_parts(&upper_got, []string{"sub", "hello.txt"})
	testing.expect(t, hok && string(upper_got.nodes[hid].data) == "sparse-hello!\n", "hello.txt roundtrip")
	mid, mok := vfs_lookup_parts(&upper_got, []string{"mixed.bin"})
	testing.expect(t, mok && bytes_equal_simd(upper_got.nodes[mid].data, mixed), "mixed.bin sparse blocks roundtrip")
	lid, lok := vfs_lookup_parts(&upper_got, []string{"lnk"}, false)
	testing.expect(t, lok && upper_got.nodes[lid].kind == .Symlink && upper_got.nodes[lid].target == "sub/hello.txt", "symlink roundtrip")

	// 3. Synthetic ext2 xattr (external i_file_acl `trusted.overlay.opaque="y"`) and S_IFCHR(0,0) whiteout test.
	b: Builder
	testing.expect(t, builder_init(&b, 4), "init synthetic ext2")
	defer builder_destroy(&b)
	op_ino, op_ok := add_dir(&b, "/upper/opaque_dir", 0o755)
	testing.expect(t, op_ok, "add opaque_dir")
	wh_ino, wh_ok := add_file(&b, "/upper/deleted_entry", nil, 0o644)
	testing.expect(t, wh_ok, "add whiteout placeholder")
	chr_ino, chr_ok := add_file(&b, "/upper/dev_null_like", nil, 0o666)
	testing.expect(t, chr_ok, "add char dev placeholder")
	xattr_blk, xok := alloc_block(&b)
	testing.expect(t, xok, "alloc xattr block")

	img_mem, fok := finish(&b)
	testing.expect(t, fok, "finish synthetic ext2")

	// Patch opaque_dir's on-disk inode i_file_acl -> xattr_blk, and populate xattr block with trusted.overlay.opaque="y".
	itbl_off := int(b.groups[0].inode_table_blk) * int(BLOCK_SIZE)
	op_off := itbl_off + int(op_ino - 1) * int(INODE_SIZE)
	endian.put_u32(img_mem[op_off + 104 : op_off + 108], .Little, xattr_blk)

	xb_off := int(xattr_blk) * int(BLOCK_SIZE)
	xb := img_mem[xb_off : xb_off + int(BLOCK_SIZE)]
	endian.put_u32(xb[0:4], .Little, 0xEA02_0000) // EXT2_XATTR_MAGIC
	endian.put_u32(xb[4:8], .Little, 1)           // h_refcount
	endian.put_u32(xb[8:12], .Little, 1)          // h_blocks
	xname := "overlay.opaque"
	val_off := u16(BLOCK_SIZE - 4)
	xb[32 + 0] = u8(len(xname))
	xb[32 + 1] = 4 // EXT2_XATTR_INDEX_TRUSTED
	endian.put_u16(xb[32 + 2 : 32 + 4], .Little, val_off)
	endian.put_u32(xb[32 + 4 : 32 + 8], .Little, 0)
	endian.put_u32(xb[32 + 8 : 32 + 12], .Little, 1)
	copy(xb[32 + 16 : 32 + 16 + len(xname)], transmute([]u8)xname)
	xb[val_off] = 'y'

	// Patch wh_ino mode -> S_IFCHR with rdev 0/0 (OverlayFS whiteout), and chr_ino -> S_IFCHR with rdev 1/3 (ignored).
	wh_off := itbl_off + int(wh_ino - 1) * int(INODE_SIZE)
	endian.put_u16(img_mem[wh_off : wh_off + 2], .Little, S_IFCHR)
	chr_off := itbl_off + int(chr_ino - 1) * int(INODE_SIZE)
	endian.put_u16(img_mem[chr_off : chr_off + 2], .Little, S_IFCHR | 0o666)
	endian.put_u32(img_mem[chr_off + 40 : chr_off + 44], .Little, (1 << 8) | 3)

	syn_upper, sok := read_ext2_subpath_bytes_to_vfs(img_mem, "upper")
	testing.expect(t, sok, "read synthetic upper subpath")
	defer vfs_destroy(&syn_upper)

	oid, ook := vfs_lookup_parts(&syn_upper, []string{"opaque_dir"})
	testing.expect(t, ook && syn_upper.nodes[oid].kind == .Dir && syn_upper.nodes[oid].is_opaque, "external xattr trusted.overlay.opaque='y' must set is_opaque")
	wid, wok := vfs_lookup_parts(&syn_upper, []string{"deleted_entry"})
	testing.expect(t, wok && syn_upper.nodes[wid].kind == .Whiteout, "S_IFCHR(0,0) must decode as .Whiteout")
	_, cok := vfs_lookup_parts(&syn_upper, []string{"dev_null_like"})
	testing.expect(t, !cok, "non-0/0 char device must be ignored")
}

@(test)
test_vfs_large_dir_hash_index_merge_join_diff_and_streaming_oci_layer :: proc(t: ^testing.T) {
	// Exercise lazy child_index (> 32 children), O(1) lookup, unordered_remove index fixup,
	// O(N) merge-join diff, and single-pass OCI_Layer_Stream_Writer + OverlayFS upperdir streaming.
	base: VFS_Tree
	vfs_init(&base, context.allocator)
	defer vfs_destroy(&base)
	vfs_set_dir(&base, []string{"big"}, 0o755, 0, 0, 0)

	N :: 250
	for i in 0 ..< N {
		name := fmt.aprintf("entry_%04d.txt", i, allocator = context.temp_allocator)
		body := fmt.aprintf("val=%d", i, allocator = context.temp_allocator)
		vfs_set_file(&base, []string{"big", name}, transmute([]u8)body, 0o644, 0, 0, 100)
	}

	big_id, big_ok := vfs_lookup_parts(&base, []string{"big"})
	testing.expect(t, big_ok && base.nodes[big_id].child_index != nil, "child_index must be lazily populated")

	after := vfs_clone(&base)
	defer vfs_destroy(&after)
	after_big_id, _ := vfs_lookup_parts(&after, []string{"big"})
	// Delete first, middle, and last entries to verify unordered_remove keeps child_index 100% consistent.
	testing.expect(t, vfs_unlink_child(&after, after_big_id, "entry_0000.txt"), "unlink first")
	testing.expect(t, vfs_unlink_child(&after, after_big_id, "entry_0125.txt"), "unlink middle")
	testing.expect(t, vfs_unlink_child(&after, after_big_id, "entry_0249.txt"), "unlink last")
	testing.expect(t, vfs_find_child_index(&after, after_big_id, "entry_0248.txt") >= 0, "remaining neighbor lookup after swap-remove")
	testing.expect(t, vfs_find_child_index(&after, after_big_id, "entry_0125.txt") < 0, "deleted entry absent")

	vfs_set_file(&after, []string{"big", "entry_0050.txt"}, transmute([]u8)string("modified-50"), 0o600, 0, 0, 101)
	vfs_set_file(&after, []string{"big", "brand_new.txt"}, transmute([]u8)string("brand-new"), 0o644, 0, 0, 102)

	out_gz := fmt.aprintf("/tmp/dokar-stream-layer-%d.tar.gz", posix.getpid())
	defer {
		_ = os.remove(out_gz)
		delete(out_gz)
	}
	diff_id, blob_dig, blob_sz, dstats, has_changes, sok := stream_vfs_diff_to_oci_file(&base, &after, out_gz)
	testing.expect(t, sok && has_changes, "stream_vfs_diff_to_oci_file failed")
	defer delete(diff_id)
	defer delete(blob_dig)
	testing.expect_value(t, dstats.deleted, 3)
	testing.expect_value(t, dstats.modified, 1)
	testing.expect_value(t, dstats.added, 1)

	// Verify streamed blob digest & diff_id match exact independent computation.
	disk_gz, rerr := os.read_entire_file(out_gz, context.allocator)
	testing.expect(t, rerr == nil, "read streamed gz")
	defer delete(disk_gz)
	testing.expect_value(t, i64(len(disk_gz)), blob_sz)

	exp_blob_dig := sha256_bytes_digest(disk_gz)
	defer delete(exp_blob_dig)
	testing.expect_value(t, blob_dig, exp_blob_dig)

	dec_tar, dec_ok := gzip_decompress(disk_gz)
	testing.expect(t, dec_ok, "decompress streamed gz")
	defer delete(dec_tar)
	exp_diff_id := sha256_bytes_digest(dec_tar)
	defer delete(exp_diff_id)
	testing.expect_value(t, diff_id, exp_diff_id)

	// Round-trip apply streamed layer onto `base` and verify exact match with `after`.
	rebuilt := vfs_clone(&base)
	defer vfs_destroy(&rebuilt)
	_, aok := vfs_apply_layer_bytes(&rebuilt, disk_gz)
	testing.expect(t, aok, "apply streamed layer")
	_, gone := vfs_lookup_parts(&rebuilt, []string{"big", "entry_0125.txt"})
	testing.expect(t, !gone, "whiteout deleted entry_0125.txt")
	m50, m50_ok := vfs_lookup_parts(&rebuilt, []string{"big", "entry_0050.txt"})
	testing.expect(t, m50_ok && string(rebuilt.nodes[m50].data) == "modified-50" && rebuilt.nodes[m50].mode == 0o600, "modified entry")
	bn, bn_ok := vfs_lookup_parts(&rebuilt, []string{"big", "brand_new.txt"})
	testing.expect(t, bn_ok && string(rebuilt.nodes[bn].data) == "brand-new", "added entry")

	// Verify OverlayFS upperdir streaming with opaque dir + whiteout + in-place apply.
	upper: VFS_Tree
	vfs_init(&upper, context.allocator)
	defer vfs_destroy(&upper)
	vfs_set_dir(&upper, []string{"big"}, 0o755, 0, 0, 0)
	ub_id, _ := vfs_lookup_parts(&upper, []string{"big"})
	upper.nodes[ub_id].is_opaque = true
	vfs_set_file(&upper, []string{"big", "only_this.txt"}, transmute([]u8)string("fresh-dir"), 0o644, 0, 0, 200)

	u_gz := fmt.aprintf("/tmp/dokar-upper-layer-%d.tar.gz", posix.getpid())
	defer {
		_ = os.remove(u_gz)
		delete(u_gz)
	}
	udid, ubdig, _, _, uhas, uok := stream_overlay_upper_to_oci_file(&rebuilt, &upper, u_gz)
	testing.expect(t, uok && uhas, "stream_overlay_upper_to_oci_file")
	defer delete(udid)
	defer delete(ubdig)

	vfs_apply_overlay_upper(&rebuilt, &upper)
	rb_id, _ := vfs_lookup_parts(&rebuilt, []string{"big"})
	testing.expect_value(t, len(rebuilt.nodes[rb_id].children), 1)
	ot_id, ot_ok := vfs_lookup_parts(&rebuilt, []string{"big", "only_this.txt"})
	testing.expect(t, ot_ok && string(rebuilt.nodes[ot_id].data) == "fresh-dir", "opaque dir replaced children")
}

@(test)
test_parallel_gzip_layer_stream_meta_only_reader_and_delta_ext2_perms :: proc(t: ^testing.T) {
	// 1. Parallel multi-member RFC 1952 gzip in OCI_Layer_Stream_Writer (>= 2 MiB payload).
	base: VFS_Tree
	vfs_init(&base, context.allocator)
	defer vfs_destroy(&base)
	vfs_set_dir(&base, []string{"opt"}, 0o750, 1000, 1000, 100)
	vfs_set_dir(&base, []string{"opt", "app"}, 0o700, 1000, 1000, 100)

	after := vfs_clone(&base)
	defer vfs_destroy(&after)
	big_payload := make([]u8, 3 * 1024 * 1024 + 137)
	defer delete(big_payload)
	for i in 0 ..< len(big_payload) {
		big_payload[i] = u8((i * 131 + (i >> 8)) & 0xFF)
	}
	vfs_set_file(&after, []string{"opt", "app", "big.bin"}, big_payload, 0o644, 1000, 1000, 200)

	out_gz := fmt.aprintf("/tmp/dokar-pgz-%d.tar.gz", posix.getpid())
	defer {
		_ = os.remove(out_gz)
		delete(out_gz)
	}
	diff_id, blob_dig, blob_sz, _, has_changes, sok := stream_vfs_diff_to_oci_file(&base, &after, out_gz)
	testing.expect(t, sok && has_changes, "parallel stream_vfs_diff_to_oci_file")
	defer delete(diff_id)
	defer delete(blob_dig)

	gz_disk, rerr := os.read_entire_file(out_gz, context.allocator)
	testing.expect(t, rerr == nil && i64(len(gz_disk)) == blob_sz, "read parallel gz blob")
	defer delete(gz_disk)
	exp_blob_dig := sha256_bytes_digest(gz_disk)
	defer delete(exp_blob_dig)
	testing.expect_value(t, blob_dig, exp_blob_dig)

	// Multi-member gzip decompress must recover exact uncompressed tar matching diff_id.
	tar_dec, dec_ok := gzip_decompress(gz_disk)
	testing.expect(t, dec_ok, "multi-member gzip_decompress")
	defer delete(tar_dec)
	exp_diff_id := sha256_bytes_digest(tar_dec)
	defer delete(exp_diff_id)
	testing.expect_value(t, diff_id, exp_diff_id)

	// 2. Delta ext2 disk preserves ancestor dir permissions/ownership (0o750 / 0o700, uid 1000).
	delta_img := fmt.aprintf("/tmp/dokar-delta-%d.img", posix.getpid())
	defer {
		_ = os.remove(delta_img)
		delete(delta_img)
	}
	changed := make(map[string]bool)
	defer delete(changed)
	changed["opt/app/big.bin"] = true
	testing.expect(t, vfs_build_ext2_delta_to_file(&after, &changed, delta_img), "vfs_build_ext2_delta_to_file")

	// 3. Metadata-only sparse ext2 reader populates metadata without loading file bytes,
	//    and lazy hydration loads exact bytes on demand.
	meta_vfs, mok := read_ext2_subpath_to_vfs(delta_img, "upper", context.allocator, true)
	testing.expect(t, mok, "read_ext2_subpath_to_vfs skip_file_data=true")
	defer vfs_destroy(&meta_vfs)

	opt_id, opt_ok := vfs_lookup_parts(&meta_vfs, []string{"opt"})
	testing.expect(t, opt_ok && meta_vfs.nodes[opt_id].mode == 0o750 && meta_vfs.nodes[opt_id].uid == 1000, "ancestor /opt perms preserved")
	app_id, app_ok := vfs_lookup_parts(&meta_vfs, []string{"opt", "app"})
	testing.expect(t, app_ok && meta_vfs.nodes[app_id].mode == 0o700, "ancestor /opt/app perms preserved")
	big_id, big_ok := vfs_lookup_parts(&meta_vfs, []string{"opt", "app", "big.bin"})
	testing.expect(t, big_ok, "big.bin metadata present")
	testing.expect(t, len(meta_vfs.nodes[big_id].data) == 0, "meta-only payload slice empty")

	vfs_apply_overlay_upper_tagged(&base, &meta_vfs, 7)
	b_big_id, b_big_ok := vfs_lookup_parts(&base, []string{"opt", "app", "big.bin"})
	testing.expect(t, b_big_ok && base.nodes[b_big_id].deferred_tag == 7 && len(base.nodes[b_big_id].data) == 0, "deferred_tag set on metadata apply")

	full_vfs, fok := read_ext2_subpath_to_vfs(delta_img, "upper", context.allocator, false)
	testing.expect(t, fok, "read_ext2_subpath_to_vfs full")
	defer vfs_destroy(&full_vfs)
	vfs_hydrate_overlay_upper(&base, &full_vfs, 7)
	testing.expect(t, base.nodes[b_big_id].deferred_tag == 0 && bytes_equal_simd(base.nodes[b_big_id].data, big_payload), "hydrated bytes match exact payload")
}

@(test)
test_ext2_mmap_targeted_hydration_and_selective_prefix_extract :: proc(t: ^testing.T) {
	// 1. Build a sparse ext2 image with inline metadata files (/etc/passwd, /etc/group, /etc/resolv.conf)
	//    plus regular binary payloads (/bin/tool_a, /bin/tool_b, /usr/share/huge.bin).
	src: VFS_Tree
	vfs_init(&src, context.allocator)
	defer vfs_destroy(&src)
	vfs_set_file(&src, []string{"etc", "passwd"}, transmute([]u8)string("root:x:0:0:root:/root:/bin/sh\napp:x:1000:1000::/home/app:/bin/sh\n"), 0o644, 0, 0, 100)
	vfs_set_file(&src, []string{"etc", "group"}, transmute([]u8)string("root:x:0:\napp:x:1000:\n"), 0o644, 0, 0, 100)
	vfs_set_file(&src, []string{"etc", "resolv.conf"}, transmute([]u8)string("nameserver 10.0.2.3\n"), 0o644, 0, 0, 100)
	vfs_set_file(&src, []string{"bin", "tool_a"}, transmute([]u8)string("TOOL_A_PAYLOAD_12345"), 0o755, 0, 0, 101)
	vfs_set_file(&src, []string{"bin", "tool_b"}, transmute([]u8)string("TOOL_B_PAYLOAD_67890"), 0o755, 0, 0, 102)
	vfs_set_file(&src, []string{"usr", "share", "huge.bin"}, transmute([]u8)string("HUGE_SHARED_DATA_XYZ"), 0o644, 0, 0, 103)
	vfs_set_symlink(&src, []string{"uv_link"}, "bin/tool_a", 0, 0, 104)

	img_path := fmt.aprintf("/tmp/dokar-meta-hydrate-%d.img", posix.getpid())
	defer {
		_ = os.remove(img_path)
		delete(img_path)
	}
	_, bok := vfs_build_ext2_to_file(&src, img_path, OCI_Build_Options{min_size_mib = 4})
	testing.expect(t, bok, "vfs_build_ext2_to_file")

	// Metadata-only mmap load with deferred_tag = 3 keeps /etc/passwd, /etc/group, /etc/resolv.conf inline
	// and records ext2_ino + deferred_tag + deferred_size for other regular files.
	meta, mok := read_ext2_subpath_to_vfs(img_path, "", context.allocator, true, 3)
	testing.expect(t, mok, "read_ext2_subpath_to_vfs metadata-only with deferred_tag=3")
	defer vfs_destroy(&meta)

	pw_id, pw_ok := vfs_lookup_parts(&meta, []string{"etc", "passwd"})
	testing.expect(t, pw_ok && meta.nodes[pw_id].deferred_tag == 0 && strings.contains(string(meta.nodes[pw_id].data), "app:x:1000"), "/etc/passwd stays inline")
	gr_id, gr_ok := vfs_lookup_parts(&meta, []string{"etc", "group"})
	testing.expect(t, gr_ok && meta.nodes[gr_id].deferred_tag == 0 && strings.contains(string(meta.nodes[gr_id].data), "app:x:1000"), "/etc/group stays inline")
	rc_id, rc_ok := vfs_lookup_parts(&meta, []string{"etc", "resolv.conf"})
	testing.expect(t, rc_ok && meta.nodes[rc_id].deferred_tag == 0 && len(meta.nodes[rc_id].data) > 0, "/etc/resolv.conf stays inline")

	ta_id, ta_ok := vfs_lookup_parts(&meta, []string{"bin", "tool_a"})
	tb_id, tb_ok := vfs_lookup_parts(&meta, []string{"bin", "tool_b"})
	hg_id, hg_ok := vfs_lookup_parts(&meta, []string{"usr", "share", "huge.bin"})
	testing.expect(t, ta_ok && meta.nodes[ta_id].deferred_tag == 3 && len(meta.nodes[ta_id].data) == 0 && meta.nodes[ta_id].ext2_ino != 0, "tool_a deferred")
	testing.expect(t, tb_ok && meta.nodes[tb_id].deferred_tag == 3 && len(meta.nodes[tb_id].data) == 0, "tool_b deferred")
	testing.expect(t, hg_ok && meta.nodes[hg_id].deferred_tag == 3 && meta.nodes[hg_id].deferred_size == u64(len("HUGE_SHARED_DATA_XYZ")), "huge.bin deferred_size")

	// Targeted hydration loads ONLY tool_a; tool_b and huge.bin stay deferred.
	testing.expect(t, vfs_hydrate_nodes_from_ext2(&meta, img_path, 3, []u32{ta_id}), "targeted hydrate tool_a")
	testing.expect(t, meta.nodes[ta_id].deferred_tag == 0 && string(meta.nodes[ta_id].data) == "TOOL_A_PAYLOAD_12345", "tool_a hydrated")
	testing.expect(t, meta.nodes[tb_id].deferred_tag == 3 && len(meta.nodes[tb_id].data) == 0, "tool_b still deferred")
	testing.expect(t, meta.nodes[hg_id].deferred_tag == 3 && len(meta.nodes[hg_id].data) == 0, "huge.bin still deferred")

	// Full hydration (node_ids = nil) loads all remaining tag-3 files.
	testing.expect(t, vfs_hydrate_nodes_from_ext2(&meta, img_path, 3, nil), "full hydrate tag 3")
	testing.expect(t, meta.nodes[tb_id].deferred_tag == 0 && string(meta.nodes[tb_id].data) == "TOOL_B_PAYLOAD_67890", "tool_b hydrated")
	testing.expect(t, meta.nodes[hg_id].deferred_tag == 0 && string(meta.nodes[hg_id].data) == "HUGE_SHARED_DATA_XYZ", "huge.bin hydrated")

	// 2. Selective prefix extraction on OCI tar layers keeps matched prefix payloads and
	//    marks skipped files with VFS_DEFERRED_SKIPPED while preserving symlinks.
	empty: VFS_Tree
	vfs_init(&empty, context.allocator)
	defer vfs_destroy(&empty)
	tar_bytes, _, dok := diff_vfs_to_tar(&empty, &src)
	testing.expect(t, dok && len(tar_bytes) > 0, "diff_vfs_to_tar")
	defer delete(tar_bytes)

	sel: VFS_Tree
	vfs_init(&sel, context.allocator)
	defer vfs_destroy(&sel)
	_, sok := vfs_apply_layer_sources(&sel, []Layer_Source{tar_bytes}, context.allocator, []string{"bin"})
	testing.expect(t, sok, "selective prefix vfs_apply_layer_sources")

	sta_id, sta_ok := vfs_lookup_parts(&sel, []string{"bin", "tool_a"})
	testing.expect(t, sta_ok && sel.nodes[sta_id].deferred_tag == 0 && string(sel.nodes[sta_id].data) == "TOOL_A_PAYLOAD_12345", "matched prefix bin/tool_a extracted")
	shg_id, shg_ok := vfs_lookup_parts(&sel, []string{"usr", "share", "huge.bin"})
	testing.expect(t, shg_ok && sel.nodes[shg_id].deferred_tag == VFS_DEFERRED_SKIPPED && len(sel.nodes[shg_id].data) == 0, "unmatched file marked VFS_DEFERRED_SKIPPED")
	slk_id, slk_ok := vfs_lookup_parts(&sel, []string{"uv_link"}, false)
	testing.expect(t, slk_ok && sel.nodes[slk_id].kind == .Symlink && sel.nodes[slk_id].target == "bin/tool_a", "symlink preserved under prefix filter")
	slk_res, slk_res_ok := vfs_lookup_parts(&sel, []string{"uv_link"}, true)
	testing.expect(t, slk_res_ok && sel.nodes[slk_res].deferred_tag == 0 && string(sel.nodes[slk_res].data) == "TOOL_A_PAYLOAD_12345", "symlink resolves to extracted file")
}

@(test)
test_ext2_reader_compat_legacy_128b_and_256b_inodes :: proc(t: ^testing.T) {
	// Build a 4 MiB ext2 image with dirs, files, fast/slow symlinks, hardlink, and an opaque dir.
	b: Builder
	testing.expect(t, builder_init(&b, 4), "builder_init 4 MiB")
	defer builder_destroy(&b)

	_, ok1 := add_file(&b, "/etc/hello.txt", transmute([]u8)string("compat-payload\n"), 0o644, 1000, 1000, 1700000100, 444_555_666)
	testing.expect(t, ok1, "add file")
	_, ok2 := add_symlink(&b, "/etc/fast_link", "hello.txt", 0, 0, 1700000101, 111_000_222)
	testing.expect(t, ok2, "add fast symlink")
	long_tgt := strings.repeat("seg/", 20)
	defer delete(long_tgt)
	_, ok3 := add_symlink(&b, "/etc/slow_link", long_tgt, 0, 0, 1700000102, 333_000_444)
	testing.expect(t, ok3, "add slow symlink")
	testing.expect(t, add_hardlink(&b, "/etc/hello_hl.txt", "/etc/hello.txt"), "add hardlink")
	op_ino, ok4 := add_dir(&b, "/etc/opaque_dir", 0o755, 0, 0, 1700000103, 555_000_666)
	testing.expect(t, ok4, "add opaque dir")
	xattr_blk, xok := alloc_block(&b)
	testing.expect(t, xok, "alloc external xattr block")

	num_inodes := len(b.raw_inodes)
	itbl_off := int(b.groups[0].inode_table_blk) * int(BLOCK_SIZE)

	img_256, fin_ok := finish(&b)
	testing.expect(t, fin_ok, "finish 256B image")

	// 1. Add inline xattr (`trusted.overlay.opaque="y"`) at inode offset 128+32=160 on 256B image
	//    and verify read_ext2_to_vfs decodes both inline xattr and nanosecond timestamps cleanly.
	{
		img := make([]u8, len(img_256))
		defer delete(img)
		copy(img, img_256)

		op_off := itbl_off + int(op_ino - 1) * 256
		// Inline xattr starts at 128 + i_extra_isize (32) = 160; total ibody space = 96 bytes.
		endian.put_u32(img[op_off + 160 : op_off + 164], .Little, 0xEA02_0000) // EXT2_XATTR_MAGIC
		ebase := op_off + 164
		xname := "overlay.opaque"
		val_off := u16(88) // within 92-byte entry_base
		img[ebase + 0] = u8(len(xname))
		img[ebase + 1] = 4 // EXT2_XATTR_INDEX_TRUSTED
		endian.put_u16(img[ebase + 2 : ebase + 4], .Little, val_off)
		endian.put_u32(img[ebase + 4 : ebase + 8], .Little, 0)
		endian.put_u32(img[ebase + 8 : ebase + 12], .Little, 1)
		copy(img[ebase + 16 : ebase + 16 + len(xname)], transmute([]u8)xname)
		img[ebase + int(val_off)] = 'y'

		got, rok := read_ext2_to_vfs(img)
		testing.expect(t, rok, "read_ext2_to_vfs on 256B image with inline xattr")
		if rok {
			defer vfs_destroy(&got)
			fid, ff := vfs_lookup_parts(&got, []string{"etc", "hello.txt"})
			testing.expect(t, ff && string(got.nodes[fid].data) == "compat-payload\n", "256B file payload")
			testing.expect_value(t, got.nodes[fid].mtime, u32(1700000100))
			testing.expect_value(t, got.nodes[fid].mtime_nsec, u32(444_555_666))
			oid, of := vfs_lookup_parts(&got, []string{"etc", "opaque_dir"})
			testing.expect(t, of && got.nodes[oid].kind == .Dir && got.nodes[oid].is_opaque, "256B inline xattr opaque dir")
			testing.expect_value(t, got.nodes[oid].mtime_nsec, u32(555_000_666))
		}
	}

	// 2. Repack inode table from 256B stride to legacy 128B stride, clear EXTRA_ISIZE, attach external
	//    xattr block on opaque_dir, and verify read_ext2_to_vfs reads legacy 128B images cleanly.
	{
		img := make([]u8, len(img_256))
		defer delete(img)
		copy(img, img_256)

		// Repack populated inodes to 128-byte stride (i*128 <= i*256 so forward copy is overlap-safe).
		for i in 0 ..< num_inodes {
			src_off := itbl_off + i * 256
			dst_off := itbl_off + i * 128
			copy(img[dst_off : dst_off + 128], img[src_off : src_off + 128])
		}
		// Clear trailing half of repacked region.
		for p := itbl_off + num_inodes * 128; p < itbl_off + num_inodes * 256; p += 1 {
			img[p] = 0
		}
		// Patch superblock to legacy 128B inode format.
		endian.put_u16(img[1024 + 88 : 1024 + 90], .Little, u16(128))
		endian.put_u32(img[1024 + 100 : 1024 + 104], .Little, EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER)
		endian.put_u16(img[1024 + 348 : 1024 + 350], .Little, u16(0))
		endian.put_u16(img[1024 + 350 : 1024 + 352], .Little, u16(0))

		// Attach external xattr block on opaque_dir in the 128B inode table.
		op_off := itbl_off + int(op_ino - 1) * 128
		endian.put_u32(img[op_off + 104 : op_off + 108], .Little, xattr_blk)
		xb_off := int(xattr_blk) * int(BLOCK_SIZE)
		xb := img[xb_off : xb_off + int(BLOCK_SIZE)]
		endian.put_u32(xb[0:4], .Little, 0xEA02_0000)
		endian.put_u32(xb[4:8], .Little, 1)
		endian.put_u32(xb[8:12], .Little, 1)
		xname := "overlay.opaque"
		val_off := u16(BLOCK_SIZE - 4)
		xb[32 + 0] = u8(len(xname))
		xb[32 + 1] = 4
		endian.put_u16(xb[32 + 2 : 32 + 4], .Little, val_off)
		endian.put_u32(xb[32 + 4 : 32 + 8], .Little, 0)
		endian.put_u32(xb[32 + 8 : 32 + 12], .Little, 1)
		copy(xb[32 + 16 : 32 + 16 + len(xname)], transmute([]u8)xname)
		xb[val_off] = 'y'

		got, rok := read_ext2_to_vfs(img)
		testing.expect(t, rok, "read_ext2_to_vfs must read legacy 128B inode images")
		if rok {
			defer vfs_destroy(&got)
			fid, ff := vfs_lookup_parts(&got, []string{"etc", "hello.txt"})
			testing.expect(t, ff && string(got.nodes[fid].data) == "compat-payload\n", "128B file payload")
			testing.expect_value(t, got.nodes[fid].mtime, u32(1700000100))
			testing.expect_value(t, got.nodes[fid].mtime_nsec, u32(0))
			hlid, hlf := vfs_lookup_parts(&got, []string{"etc", "hello_hl.txt"})
			testing.expect(t, hlf && hlid == fid, "128B hardlink shares vnode")
			flid, flf := vfs_lookup_parts(&got, []string{"etc", "fast_link"}, false)
			testing.expect(t, flf && got.nodes[flid].kind == .Symlink && got.nodes[flid].target == "hello.txt", "128B fast symlink")
			slid, slf := vfs_lookup_parts(&got, []string{"etc", "slow_link"}, false)
			testing.expect(t, slf && got.nodes[slid].kind == .Symlink && got.nodes[slid].target == long_tgt, "128B slow symlink")
			oid, of := vfs_lookup_parts(&got, []string{"etc", "opaque_dir"})
			testing.expect(t, of && got.nodes[oid].kind == .Dir && got.nodes[oid].is_opaque, "128B external xattr opaque dir")
		}
	}
}
