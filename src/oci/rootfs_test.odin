package oci

import "../ext2"
import "core:compress/deflate"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// =============================================================================
// Minimal Ext2 On-Disk Readers (for boundary verification of materialized .img)
// =============================================================================

@(private = "file")
read_u16le_img :: proc(img: []u8, off: int) -> u16 {
	v, _ := endian.get_u16(img[off : off + 2], .Little)
	return v
}

@(private = "file")
read_u32le_img :: proc(img: []u8, off: int) -> u32 {
	v, _ := endian.get_u32(img[off : off + 4], .Little)
	return v
}

@(private = "file")
read_inode_raw_img :: proc(img: []u8, ino: u32) -> []u8 {
	ipg := read_u32le_img(img, 1024 + 40)
	if ipg == 0 {
		ipg = ext2.INODES_PER_GROUP
	}
	g := (ino - 1) / ipg
	idx := (ino - 1) % ipg
	gdt_off := int(ext2.BLOCK_SIZE) + int(g) * 32
	itbl_blk := read_u32le_img(img, gdt_off + 8)
	off := int(itbl_blk) * int(ext2.BLOCK_SIZE) + int(idx) * int(ext2.INODE_SIZE)
	return img[off : off + int(ext2.INODE_SIZE)]
}

@(private = "file")
read_file_via_inode_img :: proc(img: []u8, ino: u32, allocator := context.allocator) -> []u8 {
	raw := read_inode_raw_img(img, ino)
	size := int(read_u32le_img(raw, 4))
	out := make([]u8, size, allocator)
	rem := size
	written := 0
	for i := 0; i < int(ext2.DIRECT_BLOCKS) && rem > 0; i += 1 {
		blk := read_u32le_img(raw, 40 + i * 4)
		if blk == 0 {
			break
		}
		n := min(rem, int(ext2.BLOCK_SIZE))
		off := int(blk) * int(ext2.BLOCK_SIZE)
		copy(out[written : written + n], img[off : off + n])
		written += n
		rem -= n
	}
	return out
}

@(private = "file")
lookup_dir_child_img :: proc(img: []u8, dir_ino: u32, want_name: string) -> (ino: u32, ft: u8, found: bool) {
	dir_bytes := read_file_via_inode_img(img, dir_ino)
	defer delete(dir_bytes)
	pos := 0
	for pos + 8 <= len(dir_bytes) {
		e_ino := read_u32le_img(dir_bytes, pos)
		rec_len := int(read_u16le_img(dir_bytes, pos + 4))
		name_len := int(dir_bytes[pos + 6])
		e_ft := dir_bytes[pos + 7]
		if rec_len < 8 || pos + rec_len > len(dir_bytes) {
			break
		}
		if e_ino != 0 && pos + 8 + name_len <= len(dir_bytes) {
			name := string(dir_bytes[pos + 8 : pos + 8 + name_len])
			if name == want_name {
				return e_ino, e_ft, true
			}
		}
		pos += rec_len
	}
	return 0, 0, false
}

@(private = "file")
resolve_ext2_path_img :: proc(img: []u8, path: string) -> (ino: u32, ft: u8, found: bool) {
	trimmed := strings.trim(path, "/")
	if len(trimmed) == 0 {
		return ext2.EXT2_ROOT_INO, ext2.FT_DIR, true
	}
	cur := ext2.EXT2_ROOT_INO
	cur_ft := ext2.FT_DIR
	rest := trimmed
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
		next_ino, next_ft, ok := lookup_dir_child_img(img, cur, part)
		if !ok {
			return 0, 0, false
		}
		cur = next_ino
		cur_ft = next_ft
	}
	return cur, cur_ft, true
}

@(private = "file")
assert_no_whiteouts_img :: proc(t: ^testing.T, img: []u8, dir_ino: u32) {
	dir_bytes := read_file_via_inode_img(img, dir_ino)
	defer delete(dir_bytes)
	pos := 0
	for pos + 8 <= len(dir_bytes) {
		ino := read_u32le_img(dir_bytes, pos)
		rec_len := int(read_u16le_img(dir_bytes, pos + 4))
		name_len := int(dir_bytes[pos + 6])
		ft := dir_bytes[pos + 7]
		if rec_len < 8 || pos + rec_len > len(dir_bytes) {
			break
		}
		if ino != 0 && pos + 8 + name_len <= len(dir_bytes) {
			name := string(dir_bytes[pos + 8 : pos + 8 + name_len])
			testing.expect(t, !strings.has_prefix(name, ".wh."), "whiteout entry leaked into materialized ext2")
			if ft == ext2.FT_DIR && name != "." && name != ".." {
				assert_no_whiteouts_img(t, img, ino)
			}
		}
		pos += rec_len
	}
}

@(private = "file")
append_ustar_file :: proc(tar: ^[dynamic]u8, name: string, data: []u8, mode := u32(0o644)) {
	hdr: [512]u8
	copy(hdr[0:100], transmute([]u8)name)
	write_octal :: proc(dst: []u8, v: u64) {
		n := len(dst) - 1
		dst[n] = 0
		val := v
		for i := n - 1; i >= 0; i -= 1 {
			dst[i] = u8('0' + (val & 7))
			val >>= 3
		}
	}
	write_octal(hdr[100:108], u64(mode))
	write_octal(hdr[108:116], 0)
	write_octal(hdr[116:124], 0)
	write_octal(hdr[124:136], u64(len(data)))
	write_octal(hdr[136:148], 1700000400)
	hdr[156] = '0'
	copy(hdr[257:263], transmute([]u8)string("ustar\x00"))
	hdr[263] = '0'
	hdr[264] = '0'
	for i in 148 ..< 156 {
		hdr[i] = ' '
	}
	csum: u64 = 0
	for b in hdr {
		csum += u64(b)
	}
	write_octal(hdr[148:155], csum)
	hdr[155] = ' '

	append(tar, ..hdr[:])
	if len(data) > 0 {
		append(tar, ..data)
		pad := (512 - (len(data) % 512)) % 512
		for _ in 0 ..< pad {
			append(tar, 0)
		}
	}
}

// =============================================================================
// 1. End-to-End Pull -> Materialize Rootfs Cache -> Cache Hit -> Multi-Tag GC
// =============================================================================

@(test)
test_oci_pull_materialize_rootfs_cache_hit_and_multitag_gc :: proc(t: ^testing.T) {
	// Layer 0 (gzip): base files + files to be overwritten / whited out in Layer 1.
	l0_tar := make([dynamic]u8)
	defer delete(l0_tar)
	append_ustar_file(&l0_tar, "etc/app.conf", transmute([]u8)string("version=1\nfrom=layer0-gzip\n"), 0o644)
	append_ustar_file(&l0_tar, "etc/secret.txt", transmute([]u8)string("remove-me-in-layer1\n"), 0o600)
	append_ustar_file(&l0_tar, "etc/keep.txt", transmute([]u8)string("kept-from-layer0\n"), 0o644)
	append_ustar_file(&l0_tar, "opt/olddir/nested.txt", transmute([]u8)string("old-nested\n"), 0o644)
	eof_zeros: [1024]u8
	append(&l0_tar, ..eof_zeros[:])

	l0_gz := make([dynamic]u8)
	defer delete(l0_gz)
	gz_err := deflate.compress_gzip(&l0_gz, l0_tar[:])
	testing.expect(t, gz_err == nil, "compress layer 0 gzip")

	// Layer 1 (authentic zstd -3 --check tar):
	//   - etc/app.conf (0640) = "version=2\nfrom=layer1-zstd\n" (overwrite)
	//   - etc/.wh.secret.txt (file whiteout)
	//   - opt/.wh.olddir (recursive dir whiteout)
	//   - usr/local/bin/hello.sh (0755) = "#!/bin/sh\necho hello-oci\n"
	l1_zst := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x58, 0xA5, 0x06, 0x00, 0x32, 0x8A, 0x20, 0x1B, 0x80, 0xA5, 0x79,
		0x31, 0x46, 0x7C, 0xF6, 0xB1, 0xF4, 0x73, 0x9A, 0x96, 0x5F, 0x42, 0x51, 0x05, 0xE1, 0x1C, 0x37,
		0x49, 0x1A, 0x20, 0x74, 0x08, 0x8B, 0x44, 0x5B, 0x47, 0x42, 0x27, 0x06, 0x8F, 0xB0, 0x4F, 0xAC,
		0x03, 0xC2, 0x2E, 0x56, 0xBC, 0x5A, 0x2B, 0x62, 0x45, 0x3E, 0x67, 0xC7, 0x94, 0xC8, 0x42, 0x9A,
		0x0F, 0xFA, 0x4C, 0xB4, 0x2E, 0xCE, 0xB1, 0xA5, 0xF2, 0x38, 0xA6, 0xBF, 0xE2, 0xCD, 0x29, 0xFE,
		0x81, 0x47, 0xDF, 0x14, 0x76, 0x45, 0x51, 0x00, 0x25, 0xF8, 0x7D, 0x8E, 0xAF, 0x05, 0x04, 0xD3,
		0x26, 0x78, 0xD3, 0x00, 0x70, 0x8A, 0x1C, 0x65, 0x24, 0x2E, 0x2B, 0xED, 0x80, 0x35, 0xF4, 0x7D,
		0x5D, 0x76, 0x30, 0x8B, 0xD5, 0xF2, 0x1A, 0xE6, 0x16, 0x17, 0x05, 0x53, 0x8D, 0xB1, 0x59, 0x6B,
		0x77, 0x77, 0x99, 0xDB, 0xDD, 0x35, 0x48, 0xE2, 0x10, 0x29, 0xCA, 0x4B, 0xF0, 0x3B, 0x1B, 0x00,
		0x98, 0x9D, 0xEB, 0x41, 0x02, 0xA4, 0x09, 0x88, 0x70, 0xFE, 0x75, 0xE1, 0x31, 0xA0, 0x12, 0xD0,
		0x61, 0x60, 0x0F, 0x0F, 0xD0, 0x36, 0x06, 0x54, 0x2A, 0x9C, 0xA0, 0xFB, 0x17, 0x2A, 0x03, 0x84,
		0x30, 0xC6, 0x80, 0x4A, 0x03, 0x64, 0x09, 0x17, 0x64, 0x01, 0x0B, 0x64, 0x02, 0xF6, 0x4B, 0x0D,
		0xFC, 0xD9, 0x42, 0xE3, 0x09, 0x54, 0x3B, 0x24, 0x66, 0xA8, 0x81, 0x00, 0x65, 0xC5, 0x1B, 0x52,
		0x03, 0x19, 0x38, 0x12, 0x33, 0x0D, 0x30, 0xDB, 0x8A, 0xB0, 0xD1, 0x04, 0xBE, 0x93, 0x4D, 0x83,
		0x3D,
	}

	l0_dig := sha256_digest_str(l0_gz[:])
	defer delete(l0_dig)
	l1_dig := sha256_digest_str(l1_zst[:])
	defer delete(l1_dig)

	l0_tar_dec, _, l0_dec_owned, l0_dec_ok := ext2.decompress_layer_bytes(l0_gz[:])
	defer if l0_dec_owned do delete(l0_tar_dec)
	testing.expect(t, l0_dec_ok, "decompress l0_gz for OCI diff_id")
	l1_tar_dec, _, l1_dec_owned, l1_dec_ok := ext2.decompress_layer_bytes(l1_zst[:])
	defer if l1_dec_owned do delete(l1_tar_dec)
	testing.expect(t, l1_dec_ok, "decompress l1_zst for OCI diff_id")
	l0_diff_id := sha256_digest_str(l0_tar_dec)
	defer delete(l0_diff_id)
	l1_diff_id := sha256_digest_str(l1_tar_dec)
	defer delete(l1_diff_id)

	config_json := fmt.aprintf(
		`{{"architecture":"arm64","os":"linux","config":{{"Entrypoint":["/usr/local/bin/hello.sh"],"Cmd":[],"Env":["PATH=/usr/local/bin:/usr/bin:/bin"],"WorkingDir":"/etc"}},"rootfs":{{"type":"layers","diff_ids":["%s","%s"]}}}}`,
		l0_diff_id,
		l1_diff_id,
	)
	defer delete(config_json)
	config_bytes := transmute([]u8)config_json
	config_dig := sha256_digest_str(config_bytes)
	defer delete(config_dig)

	arm64_manifest := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","digest":"%s","size":%d}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":%d}},{{"mediaType":"application/vnd.oci.image.layer.v1.tar+zstd","digest":"%s","size":%d}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST,
		MEDIA_TYPE_OCI_CONFIG,
		config_dig,
		len(config_bytes),
		l0_dig,
		len(l0_gz),
		l1_dig,
		len(l1_zst),
	)
	defer delete(arm64_manifest)
	arm64_dig := sha256_digest_str(transmute([]u8)arm64_manifest)
	defer delete(arm64_dig)

	index_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","manifests":[{{"mediaType":"%s","digest":"%s","size":%d,"platform":{{"os":"linux","architecture":"arm64","variant":"v8"}}}}]}}`,
		MEDIA_TYPE_OCI_INDEX,
		MEDIA_TYPE_OCI_MANIFEST,
		arm64_dig,
		len(arm64_manifest),
	)
	defer delete(index_json)
	index_dig := sha256_digest_str(transmute([]u8)index_json)
	defer delete(index_dig)

	reg_sock, reg_port, reg_ok := listen_loopback_tcp()
	testing.expect(t, reg_ok, "listen loopback registry")

	cdn_sock, cdn_port, cdn_ok := listen_loopback_tcp()
	testing.expect(t, cdn_ok, "listen loopback cdn")

	blobs := [3]Mock_Blob{
		{digest = config_dig, data = config_bytes},
		{digest = l0_dig, data = l0_gz[:]},
		{digest = l1_dig, data = l1_zst[:]},
	}

	state := Mock_Registry_State{
		reg_socket     = reg_sock,
		cdn_socket     = cdn_sock,
		reg_port       = reg_port,
		cdn_port       = cdn_port,
		expected_token = "rootfs-test-tok",
		index_json     = index_json,
		index_digest   = index_dig,
		arm64_manifest = arm64_manifest,
		arm64_digest   = arm64_dig,
		blobs          = blobs[:],
	}

	reg_th := thread.create(registry_server_thread)
	reg_th.data = &state
	thread.start(reg_th)

	cdn_th := thread.create(cdn_server_thread)
	cdn_th.data = &state
	thread.start(cdn_th)

	servers_stopped := false
	stop_servers := proc(st: ^Mock_Registry_State, rth, cth: ^thread.Thread, stopped: ^bool) {
		if stopped^ {
			return
		}
		stopped^ = true
		sync.atomic_store(&st.stop, true)
		posix.close(st.reg_socket)
		posix.close(st.cdn_socket)
		thread.join(rth)
		thread.destroy(rth)
		thread.join(cth)
		thread.destroy(cth)
	}
	defer stop_servers(&state, reg_th, cdn_th, &servers_stopped)

	store_dir := fmt.aprintf("/tmp/dokar_oci_rootfs_e2e_%d_%d", os.get_pid(), reg_port)
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}

	store, open_err := store_open(store_dir)
	testing.expectf(t, open_err == .None, "store_open failed: %v", open_err)
	defer store_close(&store)

	pull_opts := Pull_Options{
		insecure_http         = true,
		disable_docker_config = true,
		timeout_seconds       = 15,
	}

	ref_321 := fmt.aprintf("127.0.0.1:%d/test/alpine:3.21", reg_port)
	defer delete(ref_321)
	pulled, p_err := pull_image(&store, ref_321, pull_opts)
	testing.expectf(t, p_err == .None, "pull_image 3.21 failed: %v", p_err)
	if p_err != .None {
		return
	}
	defer pulled_image_destroy(&pulled)

	// Pull a second tag pointing to the exact same manifest digest.
	ref_alias := fmt.aprintf("127.0.0.1:%d/test/alpine:alias", reg_port)
	defer delete(ref_alias)
	pulled_alias, pa_err := pull_image(&store, ref_alias, pull_opts)
	testing.expectf(t, pa_err == .None, "pull_image alias failed: %v", pa_err)
	defer pulled_image_destroy(&pulled_alias)
	testing.expect_value(t, pulled_alias.manifest_digest, pulled.manifest_digest)

	stop_servers(&state, reg_th, cdn_th, &servers_stopped)

	// Verify rootfs_image_path computes <store.root_dir>/rootfs/<manifest-hex>.img.
	expected_path, path_ok := rootfs_image_path(&store, pulled.manifest_digest)
	testing.expect(t, path_ok, "rootfs_image_path should succeed")
	defer delete(expected_path)
	_, mhex, _ := split_digest(pulled.manifest_digest)
	expected_suffix := fmt.tprintf("/rootfs/%s.img", mhex)
	testing.expect(t, strings.has_suffix(expected_path, expected_suffix), "rootfs path must be <root>/rootfs/<manifest-hex>.img")

	// First materialization (cache miss): gzip Layer 0 + zstd Layer 1.
	res1, r1_err := ensure_pulled_image_rootfs(&store, pulled, ext2.OCI_Build_Options{min_size_mib = 4})
	testing.expectf(t, r1_err == .None, "ensure_pulled_image_rootfs failed: %v", r1_err)
	if r1_err != .None {
		return
	}
	defer rootfs_result_destroy(&res1)

	testing.expect(t, !res1.cache_hit, "first ensure_image_rootfs must be a cache miss")
	testing.expect_value(t, res1.path, expected_path)
	testing.expect_value(t, res1.size_bytes, i64(4 * 1024 * 1024))
	testing.expect_value(t, res1.stats.layers_applied, 2)
	testing.expect_value(t, res1.stats.whiteouts_applied, 2)
	testing.expect(t, os.is_file(res1.path), "materialized .img must exist on disk")

	// Confirm no leftover .tmp-* files in rootfs directory (atomic rename cleaned up).
	rootfs_entries, rdir_err := os.read_all_directory_by_path(store.rootfs_dir, context.temp_allocator)
	testing.expect(t, rdir_err == nil, "read rootfs dir")
	for fi in rootfs_entries {
		testing.expect(t, !strings.has_prefix(fi.name, ".tmp-"), "no leftover atomic temp file in rootfs dir")
	}

	// Read back the actual ext2 image from disk and verify superblock, files, overwrites, and whiteouts!
	disk_img, read_err := os.read_entire_file(res1.path, context.allocator)
	testing.expect(t, read_err == nil, "read materialized ext2 image from disk")
	defer delete(disk_img)
	testing.expect_value(t, len(disk_img), int(res1.size_bytes))

	sb := disk_img[1024:2048]
	testing.expect_value(t, read_u16le_img(sb, 56), ext2.EXT2_MAGIC)
	testing.expect_value(t, read_u32le_img(sb, 24), u32(2)) // 4 KiB blocks
	testing.expect_value(t, read_u32le_img(sb, 76), u32(1)) // rev 1

	assert_no_whiteouts_img(t, disk_img, ext2.EXT2_ROOT_INO)

	// /etc/app.conf overwritten by zstd Layer 1 (mode 0640).
	app_ino, app_ft, has_app := resolve_ext2_path_img(disk_img, "/etc/app.conf")
	testing.expect(t, has_app && app_ft == ext2.FT_REG, "find /etc/app.conf")
	app_data := read_file_via_inode_img(disk_img, app_ino)
	defer delete(app_data)
	testing.expect_value(t, string(app_data), "version=2\nfrom=layer1-zstd\n")
	testing.expect_value(t, read_u16le_img(read_inode_raw_img(disk_img, app_ino), 0), ext2.S_IFREG | 0o640)

	// /etc/keep.txt preserved from gzip Layer 0.
	keep_ino, keep_ft, has_keep := resolve_ext2_path_img(disk_img, "/etc/keep.txt")
	testing.expect(t, has_keep && keep_ft == ext2.FT_REG, "find /etc/keep.txt")
	keep_data := read_file_via_inode_img(disk_img, keep_ino)
	defer delete(keep_data)
	testing.expect_value(t, string(keep_data), "kept-from-layer0\n")

	// /etc/secret.txt and /opt/olddir deleted by zstd Layer 1 whiteouts.
	_, _, has_secret := resolve_ext2_path_img(disk_img, "/etc/secret.txt")
	testing.expect(t, !has_secret, "/etc/secret.txt must be deleted by .wh.secret.txt")
	_, _, has_olddir := resolve_ext2_path_img(disk_img, "/opt/olddir")
	testing.expect(t, !has_olddir, "/opt/olddir must be recursively deleted by .wh.olddir")

	// /usr/local/bin/hello.sh added by zstd Layer 1 with implicit 0755 parent dirs.
	bin_ino, bin_ft, has_bin := resolve_ext2_path_img(disk_img, "/usr/local/bin")
	testing.expect(t, has_bin && bin_ft == ext2.FT_DIR, "implicit /usr/local/bin dir")
	testing.expect_value(t, read_u16le_img(read_inode_raw_img(disk_img, bin_ino), 0), ext2.S_IFDIR | 0o755)
	hello_ino, hello_ft, has_hello := resolve_ext2_path_img(disk_img, "/usr/local/bin/hello.sh")
	testing.expect(t, has_hello && hello_ft == ext2.FT_REG, "find /usr/local/bin/hello.sh")
	testing.expect_value(t, read_u16le_img(read_inode_raw_img(disk_img, hello_ino), 0), ext2.S_IFREG | 0o755)
	hello_data := read_file_via_inode_img(disk_img, hello_ino)
	defer delete(hello_data)
	testing.expect_value(t, string(hello_data), "#!/bin/sh\necho hello-oci\n")

	// Second call: cache hit fast path (even passing nil layer_digests proves blobs aren't touched!).
	res2, r2_err := ensure_image_rootfs(&store, pulled.manifest_digest, nil)
	testing.expectf(t, r2_err == .None, "second ensure_image_rootfs failed: %v", r2_err)
	defer rootfs_result_destroy(&res2)
	testing.expect(t, res2.cache_hit, "second ensure_image_rootfs must hit cache")
	testing.expect_value(t, res2.path, res1.path)
	testing.expect_value(t, res2.size_bytes, res1.size_bytes)

	// Convenience ref wrapper also hits cache cleanly.
	res3, r3_err := ensure_ref_rootfs(&store, ref_321)
	testing.expectf(t, r3_err == .None, "ensure_ref_rootfs failed: %v", r3_err)
	defer rootfs_result_destroy(&res3)
	testing.expect(t, res3.cache_hit, "ensure_ref_rootfs must hit cache")
	testing.expect_value(t, res3.path, res1.path)
	testing.expect_value(t, res3.size_bytes, res1.size_bytes)

	// Multi-tag GC: removing tag 1 must PRESERVE rootfs/<manifest-hex>.img while tag 2 still references it.
	rm1, rm1_err := remove_image(&store, ref_321)
	testing.expectf(t, rm1_err == .None, "remove_image tag 1 failed: %v", rm1_err)
	testing.expect(t, rm1.removed_ref, "tag 1 removed")
	testing.expect(t, !rm1.rootfs_removed, "rootfs must NOT be pruned while sibling tag still references manifest")
	testing.expect(t, os.is_file(res1.path), "cached rootfs .img must still exist after removing first tag")

	// Removing tag 2 (last referencing tag) must DELETE rootfs/<manifest-hex>.img!
	rm2, rm2_err := remove_image(&store, ref_alias)
	testing.expectf(t, rm2_err == .None, "remove_image tag 2 failed: %v", rm2_err)
	testing.expect(t, rm2.removed_ref, "tag 2 removed")
	testing.expect(t, rm2.rootfs_removed, "rootfs must be pruned when last referencing tag is removed")
	testing.expect(t, rm2.bytes_freed >= u64(res1.size_bytes), "bytes_freed must include pruned rootfs image")
	testing.expect(t, !os.is_file(res1.path), "cached rootfs .img must be deleted after removing last tag")
}

// =============================================================================
// 2. Rootfs Cache Error Handling (Invalid Digest & Missing Blob)
// =============================================================================

@(test)
test_oci_ensure_image_rootfs_error_cases :: proc(t: ^testing.T) {
	store_dir := fmt.aprintf("/tmp/dokar_oci_rootfs_errs_%d", os.get_pid())
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}
	store, open_err := store_open(store_dir)
	testing.expect(t, open_err == .None, "store_open")
	defer store_close(&store)

	// Invalid manifest digest rejected.
	_, bad_ok := rootfs_image_path(&store, "md5:1234")
	testing.expect(t, !bad_ok, "non-sha256 digest rejected")

	bad_res, bad_err := ensure_image_rootfs(&store, "not-a-digest", nil)
	defer rootfs_result_destroy(&bad_res)
	testing.expect_value(t, bad_err, OCI_Error.Invalid_Manifest)

	// Missing layer blob returns .Missing_Blob and leaves no .img on disk.
	fake_man := "sha256:1111111111111111111111111111111111111111111111111111111111111111"
	fake_layer := "sha256:2222222222222222222222222222222222222222222222222222222222222222"
	miss_res, miss_err := ensure_image_rootfs(&store, fake_man, []string{fake_layer})
	defer rootfs_result_destroy(&miss_res)
	testing.expect_value(t, miss_err, OCI_Error.Missing_Blob)

	expected_p, ok_p := rootfs_image_path(&store, fake_man)
	testing.expect(t, ok_p, "valid sha256 manifest digest")
	defer delete(expected_p)
	testing.expect(t, !os.is_file(expected_p), "failed materialization must not leave .img on disk")
}

// =============================================================================
// 3. Docker-Spec Image_Config Execution Resolver Matrix
// =============================================================================

@(private = "file")
expect_str_slice :: proc(t: ^testing.T, got: []string, want: []string, label: string) {
	testing.expectf(t, len(got) == len(want), "%s: len got=%d want=%d (got=%v want=%v)", label, len(got), len(want), got, want)
	if len(got) != len(want) {
		return
	}
	for i in 0 ..< len(want) {
		testing.expectf(t, got[i] == want[i], "%s[%d]: got=%q want=%q", label, i, got[i], want[i])
	}
}

@(test)
test_resolve_container_exec_docker_spec_matrix :: proc(t: ^testing.T) {
	base_cfg := Image_Config{
		entrypoint  = {"/bin/app", "--flag"},
		cmd         = {"serve"},
		env         = {"PATH=/usr/bin:/bin", "APP_ENV=prod", "KEEP=1", "BARE"},
		working_dir = "/work",
		user        = "1000:1000",
	}

	// Case 1: No overrides -> Entrypoint + Cmd, image WorkingDir/User/Env preserved, Hostname "".
	{
		res, ok := resolve_container_exec(base_cfg, Exec_Overrides{})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 1 ok")
		expect_str_slice(t, res.argv, {"/bin/app", "--flag", "serve"}, "case 1 argv")
		expect_str_slice(t, res.env, {"PATH=/usr/bin:/bin", "APP_ENV=prod", "KEEP=1", "BARE"}, "case 1 env")
		testing.expect_value(t, res.workdir, "/work")
		testing.expect_value(t, res.user, "1000:1000")
		testing.expect_value(t, res.hostname, "")
	}

	// Case 2: CLI cmd overrides image Cmd while keeping image Entrypoint.
	{
		res, ok := resolve_container_exec(base_cfg, Exec_Overrides{
			cmd = {"status"},
		})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 2 ok")
		expect_str_slice(t, res.argv, {"/bin/app", "--flag", "status"}, "case 2 argv")
	}

	// Case 3: --entrypoint /bin/sh clears image Cmd (exact Docker rule).
	{
		res, ok := resolve_container_exec(base_cfg, Exec_Overrides{
			has_entrypoint = true,
			entrypoint     = "/bin/sh",
		})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 3 ok")
		expect_str_slice(t, res.argv, {"/bin/sh"}, "case 3 argv")
	}

	// Case 4: --entrypoint /bin/sh + CLI cmd appends CLI cmd to new entrypoint.
	{
		res, ok := resolve_container_exec(base_cfg, Exec_Overrides{
			has_entrypoint = true,
			entrypoint     = "/bin/sh",
			cmd            = {"-c", "echo hi"},
		})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 4 ok")
		expect_str_slice(t, res.argv, {"/bin/sh", "-c", "echo hi"}, "case 4 argv")
	}

	// Case 5: --entrypoint "" clears Entrypoint and Cmd -> falls back to ["/bin/sh"].
	{
		res, ok := resolve_container_exec(base_cfg, Exec_Overrides{
			has_entrypoint = true,
			entrypoint     = "",
		})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 5 ok")
		expect_str_slice(t, res.argv, {"/bin/sh"}, "case 5 argv")
	}

	// Case 6: --entrypoint "" + CLI cmd ["echo", "hi"] -> ["echo", "hi"].
	{
		res, ok := resolve_container_exec(base_cfg, Exec_Overrides{
			has_entrypoint = true,
			entrypoint     = "",
			cmd            = {"echo", "hi"},
		})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 6 ok")
		expect_str_slice(t, res.argv, {"echo", "hi"}, "case 6 argv")
	}

	// Case 7: Empty image config falls back to argv=["/bin/sh"], workdir="/", user="".
	{
		res, ok := resolve_container_exec(Image_Config{}, Exec_Overrides{})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 7 ok")
		expect_str_slice(t, res.argv, {"/bin/sh"}, "case 7 argv")
		testing.expect_value(t, res.workdir, "/")
		testing.expect_value(t, res.user, "")
		testing.expect_value(t, res.hostname, "")
	}

	// Case 8: Env merge & in-place key replacement + WorkingDir/User/Hostname overrides.
	{
		res, ok := resolve_container_exec(base_cfg, Exec_Overrides{
			env = {
				"APP_ENV=dev",
				"NEW_VAR=a=b=c",
				"BARE=now-set",
				"NOEQ",
				"NEW_VAR=final-val",
			},
			workdir  = "/custom/dir",
			user     = "0:0",
			hostname = "dokar-box",
		})
		defer resolved_exec_destroy(&res)
		testing.expect(t, ok, "case 8 ok")
		expect_str_slice(
			t,
			res.env,
			{"PATH=/usr/bin:/bin", "APP_ENV=dev", "KEEP=1", "BARE=now-set", "NEW_VAR=final-val", "NOEQ"},
			"case 8 env",
		)
		testing.expect_value(t, res.workdir, "/custom/dir")
		testing.expect_value(t, res.user, "0:0")
		testing.expect_value(t, res.hostname, "dokar-box")
	}
}

// =============================================================================
// 4. Pull & Rootfs Phased Progress Callback Order Tests
// =============================================================================

@(test)
test_oci_pull_and_rootfs_progress_phases :: proc(t: ^testing.T) {
	// Build 2 minimal valid tar layers.
	l0 := make([dynamic]u8)
	defer delete(l0)
	append_ustar_file(&l0, "etc/base.txt", transmute([]u8)string("layer-zero-payload-0123456789\n"), 0o644)
	eof0: [1024]u8
	append(&l0, ..eof0[:])

	l1 := make([dynamic]u8)
	defer delete(l1)
	append_ustar_file(&l1, "usr/bin/app", transmute([]u8)string("#!/bin/sh\necho ok\n"), 0o755)
	eof1: [1024]u8
	append(&l1, ..eof1[:])

	cfg_json := `{"architecture":"arm64","os":"linux","config":{"Cmd":["/usr/bin/app"]}}`
	cfg_bytes := transmute([]u8)cfg_json
	cfg_dig := sha256_digest_str(cfg_bytes)
	defer delete(cfg_dig)
	l0_dig := sha256_digest_str(l0[:])
	defer delete(l0_dig)
	l1_dig := sha256_digest_str(l1[:])
	defer delete(l1_dig)

	man_json := fmt.aprintf(
		`{{"schemaVersion":2,"mediaType":"%s","config":{{"mediaType":"%s","size":%d,"digest":"%s"}},"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar","size":%d,"digest":"%s"}},{{"mediaType":"application/vnd.oci.image.layer.v1.tar","size":%d,"digest":"%s"}}]}}`,
		MEDIA_TYPE_OCI_MANIFEST,
		MEDIA_TYPE_OCI_CONFIG,
		len(cfg_bytes),
		cfg_dig,
		len(l0),
		l0_dig,
		len(l1),
		l1_dig,
	)
	defer delete(man_json)

	Mock_Blob :: struct {
		digest: string,
		data:   []u8,
	}
	Mock_Reg :: struct {
		manifest:  string,
		blobs:     []Mock_Blob,
		authed_ok: bool,
	}

	mock_req :: proc(user_data: rawptr, req: HTTP_Request, allocator := context.allocator) -> (resp: HTTP_Response, err: HTTP_Error) {
		st := (^Mock_Reg)(user_data)
		resp.headers = make([dynamic]HTTP_Header, 0, 2, allocator)
		resp.body = make([dynamic]u8, 0, 256, allocator)
		resp.final_url = strings.clone(req.url, allocator)

		if strings.contains(req.url, "/token") {
			resp.status_code = 200
			append(&resp.body, ..transmute([]u8)string(`{"token":"mock-tok-123"}`))
			return resp, .None
		}
		if strings.contains(req.url, "/manifests/") {
			auth_val, has_auth := http_header_get(req.headers, "Authorization")
			if !has_auth || auth_val != "Bearer mock-tok-123" {
				resp.status_code = 401
				append(&resp.headers, HTTP_Header{
					name  = strings.clone("WWW-Authenticate", allocator),
					value = strings.clone(`Bearer realm="http://127.0.0.1/token",service="mock",scope="repository:library/demo:pull"`, allocator),
				})
				return resp, .None
			}
			st.authed_ok = true
			resp.status_code = 200
			append(&resp.headers, HTTP_Header{
				name  = strings.clone("Content-Type", allocator),
				value = strings.clone(MEDIA_TYPE_OCI_MANIFEST, allocator),
			})
			append(&resp.body, ..transmute([]u8)st.manifest)
			return resp, .None
		}
		resp.status_code = 404
		return resp, .None
	}

	mock_dl :: proc(user_data: rawptr, req: HTTP_Request, dest_path: string, allocator := context.allocator) -> (res: HTTP_Download_Result, err: HTTP_Error) {
		st := (^Mock_Reg)(user_data)
		res.headers = make([dynamic]HTTP_Header, 0, 1, allocator)
		res.final_url = strings.clone(req.url, allocator)
		if idx := strings.index(req.url, "/blobs/"); idx >= 0 {
			dig := req.url[idx + len("/blobs/"):]
			for b in st.blobs {
				if b.digest == dig {
					if werr := os.write_entire_file(dest_path, b.data); werr != nil {
						return res, .File_Write_Failed
					}
					// Simulate 2 streaming chunks so Blob_Download_Progress fires deterministically.
					if req.progress_cb != nil && len(b.data) > 0 {
						half := u64(len(b.data) / 2)
						total := req.expected_size if req.expected_size > 0 else u64(len(b.data))
						if half > 0 {
							req.progress_cb(req.progress_userdata, half, total)
						}
						req.progress_cb(req.progress_userdata, u64(len(b.data)), total)
					}
					res.status_code = 200
					res.bytes_written = u64(len(b.data))
					full_dig := sha256_digest_str(b.data, allocator)
					defer delete(full_dig, allocator)
					_, hex_part, _ := split_digest(full_dig)
					res.sha256_hex = strings.clone(hex_part, allocator)
					return res, .None
				}
			}
		}
		res.status_code = 404
		return res, .None
	}

	blobs := [?]Mock_Blob{
		{digest = cfg_dig, data = cfg_bytes},
		{digest = l0_dig, data = l0[:]},
		{digest = l1_dig, data = l1[:]},
	}
	reg := Mock_Reg{manifest = man_json, blobs = blobs[:]}

	store_dir := fmt.aprintf("/tmp/dokar_oci_progress_test_%d", os.get_pid())
	defer {
		os.remove_all(store_dir)
		delete(store_dir)
	}
	store, open_err := store_open(store_dir)
	testing.expect(t, open_err == .None, "store_open")
	defer store_close(&store)

	phases := make([dynamic]Progress_Phase)
	defer delete(phases)
	record_cb :: proc(user_data: rawptr, ev: Progress_Event) {
		arr := (^[dynamic]Progress_Phase)(user_data)
		append(arr, ev.phase)
	}

	pull_opts := Pull_Options{
		client = HTTP_Client{
			user_data        = &reg,
			request          = mock_req,
			download_to_file = mock_dl,
		},
		insecure_http         = true,
		disable_docker_config = true,
		progress_cb           = record_cb,
		progress_userdata     = &phases,
	}

	// 1. Cold pull emits auth, manifest, chunked download progress, and verification phases in order.
	img1, err1 := pull_image(&store, "demo:v1", pull_opts)
	testing.expectf(t, err1 == .None, "cold pull_image failed: %v", err1)
	if err1 != .None do return
	defer pulled_image_destroy(&img1)

	expect_phase_order :: proc(t: ^testing.T, got: []Progress_Phase, required: []Progress_Phase, label: string) {
		pos := 0
		for p in got {
			if pos < len(required) && p == required[pos] {
				pos += 1
			}
		}
		testing.expectf(t, pos == len(required), "%s: matched %d/%d required phases in %v", label, pos, len(required), got)
	}

	expect_phase_order(t, phases[:], {
		.Pull_Start,
		.Manifest_Resolving,
		.Authenticating,
		.Manifest_Resolved,
		.Manifest_Layer,
		.Manifest_Layer,
		.Blob_Download_Start,
		.Blob_Download_Progress,
		.Blob_Verifying,
		.Blob_Verified,
		.Blob_Download_Start,
		.Blob_Download_Progress,
		.Blob_Verifying,
		.Blob_Verified,
	}, "cold pull phase order")

	// 2. Second pull hits local blob cache (emits Blob_Cached, zero Blob_Download_Start).
	clear(&phases)
	img2, err2 := pull_image(&store, "demo:v1", pull_opts)
	testing.expectf(t, err2 == .None, "warm pull_image failed: %v", err2)
	defer pulled_image_destroy(&img2)
	cached_count := 0
	dl_start_count := 0
	for p in phases {
		if p == .Blob_Cached do cached_count += 1
		if p == .Blob_Download_Start do dl_start_count += 1
	}
	testing.expect_value(t, cached_count, 3) // config + 2 layers
	testing.expect_value(t, dl_start_count, 0)

	// 3. First rootfs materialization emits decompress -> extract -> build -> write phases.
	clear(&phases)
	rres1, rerr1 := ensure_pulled_image_rootfs(&store, img1, ext2.OCI_Build_Options{min_size_mib = 4}, context.allocator, record_cb, &phases)
	testing.expectf(t, rerr1 == .None, "first rootfs materialize failed: %v", rerr1)
	defer rootfs_result_destroy(&rres1)
	expect_phase_order(t, phases[:], {
		.Rootfs_Decompress_Layer,
		.Rootfs_Extract_Layer,
		.Rootfs_Decompress_Layer,
		.Rootfs_Extract_Layer,
		.Rootfs_Build_Ext2,
		.Rootfs_Write_Start,
		.Rootfs_Write_Done,
	}, "rootfs build phase order")

	// 4. Second rootfs call hits cache and emits ZERO progress events.
	clear(&phases)
	rres2, rerr2 := ensure_pulled_image_rootfs(&store, img1, ext2.OCI_Build_Options{min_size_mib = 4}, context.allocator, record_cb, &phases)
	testing.expectf(t, rerr2 == .None, "cached rootfs failed: %v", rerr2)
	defer rootfs_result_destroy(&rres2)
	testing.expect(t, rres2.cache_hit, "second rootfs must be cache hit")
	testing.expect_value(t, len(phases), 0)
}

@(test)
test_multiarch_rootfs_coexistence_and_platform_aware_ref_lookup :: proc(t: ^testing.T) {
	store_dir := fmt.aprintf("/tmp/dokar_multiarch_rootfs_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer { _ = os.remove_all(store_dir); delete(store_dir) }
	store, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)

	// Build distinct tar layers for arm64 and amd64.
	eof: [1024]u8
	arm_tar := make([dynamic]u8)
	defer delete(arm_tar)
	append_ustar_file(&arm_tar, "etc/arch", transmute([]u8)string("arm64\n"), 0o644)
	append(&arm_tar, ..eof[:])

	amd_tar := make([dynamic]u8)
	defer delete(amd_tar)
	append_ustar_file(&amd_tar, "etc/arch", transmute([]u8)string("amd64\n"), 0o644)
	append(&amd_tar, ..eof[:])

	arm_ldig, arm_lsz, arm_lerr := store_put_blob(&store, arm_tar[:])
	testing.expect_value(t, arm_lerr, OCI_Error.None)
	defer delete(arm_ldig)
	amd_ldig, amd_lsz, amd_lerr := store_put_blob(&store, amd_tar[:])
	testing.expect_value(t, amd_lerr, OCI_Error.None)
	defer delete(amd_ldig)

	arm_man, arm_cfg, c1 := store_commit_local_image(
		&store,
		[]string{"demo/app:arm64", "demo/app:latest"},
		Image_Config{architecture = "arm64", os = "linux", diff_ids = []string{arm_ldig}},
		[]string{arm_ldig},
		[]i64{arm_lsz},
	)
	testing.expect_value(t, c1, OCI_Error.None)
	defer { delete(arm_man); delete(arm_cfg) }

	amd_man, amd_cfg, c2 := store_commit_local_image(
		&store,
		[]string{"demo/app:amd64"},
		Image_Config{architecture = "amd64", os = "linux", diff_ids = []string{amd_ldig}},
		[]string{amd_ldig},
		[]i64{amd_lsz},
	)
	testing.expect_value(t, c2, OCI_Error.None)
	defer { delete(amd_man); delete(amd_cfg) }
	testing.expect(t, arm_man != amd_man, "arm64 and amd64 manifests must have distinct digests")

	// Materialize both rootfs images; both coexist keyed by manifest digest.
	r_arm, e_arm := ensure_ref_rootfs(&store, "demo/app:arm64", ext2.OCI_Build_Options{min_size_mib = 4}, context.allocator, "linux", "arm64", true)
	testing.expect_value(t, e_arm, OCI_Error.None)
	defer rootfs_result_destroy(&r_arm)

	r_amd, e_amd := ensure_ref_rootfs(&store, "demo/app:amd64", ext2.OCI_Build_Options{min_size_mib = 4}, context.allocator, "linux", "amd64", true)
	testing.expect_value(t, e_amd, OCI_Error.None)
	defer rootfs_result_destroy(&r_amd)

	testing.expect(t, r_arm.path != r_amd.path, "arm64 and amd64 rootfs paths must be distinct")
	testing.expect(t, os.is_file(r_arm.path), "arm64 rootfs file must exist")
	testing.expect(t, os.is_file(r_amd.path), "amd64 rootfs file must exist")

	// Explicit platform mismatch on ensure_ref_rootfs returns .No_Matching_Platform.
	_, e_wrong1 := ensure_ref_rootfs(&store, "demo/app:arm64", ext2.OCI_Build_Options{min_size_mib = 4}, context.allocator, "linux", "amd64", true)
	testing.expect_value(t, e_wrong1, OCI_Error.No_Matching_Platform)
	_, e_wrong2 := ensure_ref_rootfs(&store, "demo/app:amd64", ext2.OCI_Build_Options{min_size_mib = 4}, context.allocator, "linux", "arm64", true)
	testing.expect_value(t, e_wrong2, OCI_Error.No_Matching_Platform)

	// Switch demo/app:latest from arm64 to amd64; because demo/app:arm64 still references
	// arm_man, both rootfs files coexist intact without corruption.
	terr := tag_image(&store, "demo/app:amd64", "demo/app:latest")
	testing.expect_value(t, terr, OCI_Error.None)

	r_latest_amd, e_la := ensure_ref_rootfs(&store, "demo/app:latest", ext2.OCI_Build_Options{min_size_mib = 4}, context.allocator, "linux", "amd64", true)
	testing.expect_value(t, e_la, OCI_Error.None)
	defer rootfs_result_destroy(&r_latest_amd)
	testing.expect(t, r_latest_amd.cache_hit, "switched tag must hit existing amd64 rootfs cache")
	testing.expect_value(t, r_latest_amd.path, r_amd.path)
	testing.expect(t, os.is_file(r_arm.path), "sibling arm64 rootfs must still exist intact")

	// Verify distinct ext2 file contents in both images.
	arm_bytes, arm_ok := os.read_entire_file(r_arm.path, context.allocator)
	testing.expect(t, arm_ok == nil, "read arm64 rootfs")
	defer delete(arm_bytes)
	amd_bytes, amd_ok := os.read_entire_file(r_amd.path, context.allocator)
	testing.expect(t, amd_ok == nil, "read amd64 rootfs")
	defer delete(amd_bytes)

	arm_ino, arm_ft, arm_found := resolve_ext2_path_img(arm_bytes, "/etc/arch")
	testing.expect(t, arm_found && arm_ft == ext2.FT_REG, "find arm64 /etc/arch")
	if arm_found {
		arm_content := read_file_via_inode_img(arm_bytes, arm_ino)
		defer delete(arm_content)
		testing.expect_value(t, string(arm_content), "arm64\n")
	}
	amd_ino, amd_ft, amd_found := resolve_ext2_path_img(amd_bytes, "/etc/arch")
	testing.expect(t, amd_found && amd_ft == ext2.FT_REG, "find amd64 /etc/arch")
	if amd_found {
		amd_content := read_file_via_inode_img(amd_bytes, amd_ino)
		defer delete(amd_content)
		testing.expect_value(t, string(amd_content), "amd64\n")
	}
}

@(test)
test_oci_ensure_rootfs_auto_upgrades_stale_128b_cached_image :: proc(t: ^testing.T) {
	store_dir := fmt.aprintf("/tmp/dokar_stale_128b_rootfs_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}
	store, serr := store_open(store_dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)

	eof: [1024]u8
	layer_tar := make([dynamic]u8)
	defer delete(layer_tar)
	append_ustar_file(&layer_tar, "etc/hello.txt", transmute([]u8)string("nanosec-upgrade-ok\n"), 0o644)
	append(&layer_tar, ..eof[:])

	ldig, lsz, lerr := store_put_blob(&store, layer_tar[:])
	testing.expect_value(t, lerr, OCI_Error.None)
	defer delete(ldig)

	man_dig, cfg_dig, cerr := store_commit_local_image(
		&store,
		[]string{"demo/nsec:v1"},
		Image_Config{architecture = "arm64", os = "linux", diff_ids = []string{ldig}},
		[]string{ldig},
		[]i64{lsz},
	)
	testing.expect_value(t, cerr, OCI_Error.None)
	defer {
		delete(man_dig)
		delete(cfg_dig)
	}

	// 1. Initial materialization produces a 256-byte inode image with EXTRA_ISIZE.
	res1, err1 := ensure_image_rootfs(&store, man_dig, []string{ldig}, ext2.OCI_Build_Options{min_size_mib = 4})
	testing.expect_value(t, err1, OCI_Error.None)
	if err1 != .None do return
	defer rootfs_result_destroy(&res1)
	testing.expect(t, !res1.cache_hit, "initial build must be cache miss")

	verify_256b_rootfs :: proc(t: ^testing.T, path: string) {
		raw, rerr := os.read_entire_file(path, context.allocator)
		testing.expect(t, rerr == nil, "read rootfs image")
		if rerr != nil do return
		defer delete(raw)
		sb := raw[1024:2048]
		testing.expect_value(t, read_u16le_img(sb, 56), ext2.EXT2_MAGIC)
		testing.expect_value(t, read_u16le_img(sb, 88), u16(256))
		testing.expect(t, (read_u32le_img(sb, 100) & ext2.EXT4_FEATURE_RO_COMPAT_EXTRA_ISIZE) != 0, "EXTRA_ISIZE set")
		testing.expect_value(t, read_u16le_img(sb, 348), ext2.EXT4_INODE_EXTRA_ISIZE)
		testing.expect_value(t, read_u16le_img(sb, 350), ext2.EXT4_INODE_EXTRA_ISIZE)

		ino, ft, found := resolve_ext2_path_img(raw, "/etc/hello.txt")
		testing.expect(t, found && ft == ext2.FT_REG, "find /etc/hello.txt in upgraded rootfs")
		if found {
			content := read_file_via_inode_img(raw, ino)
			defer delete(content)
			testing.expect_value(t, string(content), "nanosec-upgrade-ok\n")
		}
	}

	verify_256b_rootfs(t, res1.path)

	// 2. Subsequent call hits cache cleanly.
	res_hit, err_hit := ensure_image_rootfs(&store, man_dig, nil)
	testing.expect_value(t, err_hit, OCI_Error.None)
	defer rootfs_result_destroy(&res_hit)
	testing.expect(t, res_hit.cache_hit, "256B cached image must be a cache hit")

	// Helper to downgrade cached .img superblock to legacy 128-byte inode format on disk.
	downgrade_to_128b :: proc(t: ^testing.T, path: string) {
		cpath := strings.clone_to_cstring(path)
		defer delete(cpath)
		fd := posix.open(cpath, {.RDWR, .CLOEXEC})
		testing.expect(t, fd >= 0, "open cached .img for downgrade")
		if fd < 0 do return
		defer posix.close(fd)
		sb_patch: [2]u8
		endian.put_u16(sb_patch[:], .Little, u16(128))
		nw := posix.pwrite(fd, raw_data(sb_patch[:]), 2, 1024 + 88)
		testing.expect_value(t, int(nw), 2)
	}

	// 3. Stale 128-byte cached image triggers automatic cache-miss rebuild via ensure_image_rootfs.
	downgrade_to_128b(t, res1.path)
	res_up1, err_up1 := ensure_image_rootfs(&store, man_dig, []string{ldig}, ext2.OCI_Build_Options{min_size_mib = 4})
	testing.expect_value(t, err_up1, OCI_Error.None)
	if err_up1 != .None do return
	defer rootfs_result_destroy(&res_up1)
	testing.expect(t, !res_up1.cache_hit, "stale 128B cached image must be treated as cache miss")
	verify_256b_rootfs(t, res_up1.path)

	// 4. Subsequent ensure_ref_rootfs hits the newly upgraded 256B cache.
	res_ref_hit, err_ref_hit := ensure_ref_rootfs(&store, "demo/nsec:v1")
	testing.expect_value(t, err_ref_hit, OCI_Error.None)
	defer rootfs_result_destroy(&res_ref_hit)
	testing.expect(t, res_ref_hit.cache_hit, "upgraded 256B image must hit cache via ensure_ref_rootfs")

	// 5. Downgrade again and verify ensure_ref_rootfs also auto-rebuilds stale 128B cache.
	downgrade_to_128b(t, res1.path)
	res_up2, err_up2 := ensure_ref_rootfs(&store, "demo/nsec:v1", ext2.OCI_Build_Options{min_size_mib = 4})
	testing.expect_value(t, err_up2, OCI_Error.None)
	if err_up2 != .None do return
	defer rootfs_result_destroy(&res_up2)
	testing.expect(t, !res_up2.cache_hit, "stale 128B cached image must be rebuilt by ensure_ref_rootfs")
	verify_256b_rootfs(t, res_up2.path)
}
