package ext2

import "core:strings"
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
