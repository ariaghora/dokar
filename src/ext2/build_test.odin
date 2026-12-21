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
