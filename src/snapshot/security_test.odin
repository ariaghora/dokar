package snapshot

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Regression tests for Snapshot security audit remediations (M-1, M-3).

@(test)
test_security_m1_mem_sha256_vcpu_allowlist_rootfs_path_and_bounds :: proc(t: ^testing.T) {
	// 1. snapshot_rootfs_path rejects invalid / traversal keys.
	testing.expect_value(t, snapshot_rootfs_path("/tmp/snaps", "../escape"), "")
	testing.expect_value(t, snapshot_rootfs_path("/tmp/snaps", ""), "")
	testing.expect_value(t, snapshot_rootfs_path("", "valid-key"), "")
	valid_rp := snapshot_rootfs_path("/tmp/snaps", "valid-key")
	defer delete(valid_rp)
	testing.expect_value(t, valid_rp, "/tmp/snaps/valid-key/rootfs.img")

	store_dir := make_tmp_snap_dir("sec_m1")
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}

	ram := make([]u8, 2 * 1024 * 1024)
	defer delete(ram)
	ram[PAGE_SIZE * 3 + 7] = 0xAB

	meta := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(meta)
		free(meta)
	}
	meta.header.vcpu_count = 1
	meta.vcpus[0].vcpu_idx = 0
	meta.vcpus[0].online = 1
	meta.vcpus[0].sys_reg_count = 1
	meta.vcpus[0].sys_regs[0] = Sys_Reg_Entry{id = 0xc080, value = 1} // SCTLR_EL1 (allowed)
	meta.vcpus[0].icc_reg_count = 1
	meta.vcpus[0].icc_regs[0] = Sys_Reg_Entry{id = 0xc230, value = 0xF0} // PMR_EL1 (allowed)

	info := Snapshot_Info{name = "sec-test", source = "alpine", source_kind = "image"}
	testing.expect_value(t, save_snapshot_bundle(store_dir, "sec-test", meta, ram, "", &info), Snapshot_Error.None)

	// 2. M-3: Verify 0700 directory permissions and 0600 file permissions.
	check_mode :: proc(t: ^testing.T, path: string, want: u32) {
		cpath := strings.clone_to_cstring(path)
		defer delete(cpath)
		st: posix.stat_t
		testing.expect(t, posix.stat(cpath, &st) == .OK, "stat path")
		testing.expect_value(t, u32(transmute(u16)st.st_mode) & 0o777, want)
	}
	snap_dir := fmt.aprintf("%s/sec-test", store_dir); defer delete(snap_dir)
	mem_p := fmt.aprintf("%s/mem.raw", snap_dir); defer delete(mem_p)
	meta_p := fmt.aprintf("%s/meta.snap", snap_dir); defer delete(meta_p)
	info_p := fmt.aprintf("%s/info.json", snap_dir); defer delete(info_p)
	check_mode(t, snap_dir, 0o700)
	check_mode(t, mem_p, 0o600)
	check_mode(t, meta_p, 0o600)
	check_mode(t, info_p, 0o600)

	// 3. M-1: Tampering 1 byte of mem.raw must fail load_snapshot with Checksum_Mismatch.
	cmem := strings.clone_to_cstring(mem_p)
	defer delete(cmem)
	mfd := posix.open(cmem, {.RDWR, .CLOEXEC})
	testing.expect(t, mfd >= 0, "open mem.raw for tamper test")
	if mfd >= 0 {
		bad_b := u8(0xCD)
		_ = posix.pwrite(mfd, &bad_b, 1, posix.off_t(PAGE_SIZE * 3 + 7))
		posix.close(mfd)
	}
	tampered_meta := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(tampered_meta)
		free(tampered_meta)
	}
	tampered_mem: Mapped_Memory
	testing.expect_value(t, load_snapshot(store_dir, "sec-test", tampered_meta, &tampered_mem), Snapshot_Error.Checksum_Mismatch)

	// 4. M-1: Unlisted sys_reg ID and unlisted icc_reg ID rejected by decode_snapshot_meta & restore_vcpu_state.
	bad_sys := new(Snapshot_Meta)
	defer free(bad_sys)
	bad_sys.header.vcpu_count = 1
	bad_sys.vcpus[0].vcpu_idx = 0
	bad_sys.vcpus[0].online = 1
	bad_sys.vcpus[0].sys_reg_count = 1
	bad_sys.vcpus[0].sys_regs[0] = Sys_Reg_Entry{id = 0xDEAD, value = 1}
	enc_bad_sys, e1 := encode_snapshot_meta(bad_sys)
	testing.expect_value(t, e1, Snapshot_Error.None)
	defer delete(enc_bad_sys)
	dec_tmp := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(dec_tmp)
		free(dec_tmp)
	}
	testing.expect_value(t, decode_snapshot_meta(enc_bad_sys, dec_tmp), Snapshot_Error.Corrupt_Header)
	testing.expect_value(t, restore_vcpu_state(0, &bad_sys.vcpus[0]), Snapshot_Error.Corrupt_Header)

	bad_icc := new(Snapshot_Meta)
	defer free(bad_icc)
	bad_icc.header.vcpu_count = 1
	bad_icc.vcpus[0].vcpu_idx = 0
	bad_icc.vcpus[0].online = 1
	bad_icc.vcpus[0].icc_reg_count = 1
	bad_icc.vcpus[0].icc_regs[0] = Sys_Reg_Entry{id = 0xBEEF, value = 1}
	enc_bad_icc, e2 := encode_snapshot_meta(bad_icc)
	testing.expect_value(t, e2, Snapshot_Error.None)
	defer delete(enc_bad_icc)
	testing.expect_value(t, decode_snapshot_meta(enc_bad_icc, dec_tmp), Snapshot_Error.Corrupt_Header)
	testing.expect_value(t, restore_vcpu_state(0, &bad_icc.vcpus[0]), Snapshot_Error.Corrupt_Header)

	// 5. M-1: Offline primary vCPU 0 and mismatched vcpu_idx rejected by decode_snapshot_meta.
	bad_off := new(Snapshot_Meta)
	defer free(bad_off)
	bad_off.header.vcpu_count = 1
	bad_off.vcpus[0].vcpu_idx = 0
	bad_off.vcpus[0].online = 0
	enc_off, e3 := encode_snapshot_meta(bad_off)
	testing.expect_value(t, e3, Snapshot_Error.None)
	defer delete(enc_off)
	testing.expect_value(t, decode_snapshot_meta(enc_off, dec_tmp), Snapshot_Error.Corrupt_Header)

	bad_idx := new(Snapshot_Meta)
	defer free(bad_idx)
	bad_idx.header.vcpu_count = 1
	bad_idx.vcpus[0].vcpu_idx = 5
	bad_idx.vcpus[0].online = 1
	enc_idx, e4 := encode_snapshot_meta(bad_idx)
	testing.expect_value(t, e4, Snapshot_Error.None)
	defer delete(enc_idx)
	testing.expect_value(t, decode_snapshot_meta(enc_idx, dec_tmp), Snapshot_Error.Corrupt_Header)

	// 6. M-1: Oversized meta.snap (> 4 MiB) and info.json (> 1 MiB) rejected before unbounded read.
	cmeta := strings.clone_to_cstring(meta_p)
	defer delete(cmeta)
	if fd := posix.open(cmeta, {.WRONLY, .TRUNC, .CLOEXEC}); fd >= 0 {
		_ = posix.ftruncate(fd, posix.off_t(MAX_META_SNAP_BYTES + 16))
		posix.close(fd)
	}
	testing.expect_value(t, load_snapshot_meta(store_dir, "sec-test", dec_tmp), Snapshot_Error.IO_Error)

	cinfo := strings.clone_to_cstring(info_p)
	defer delete(cinfo)
	if fd := posix.open(cinfo, {.WRONLY, .TRUNC, .CLOEXEC}); fd >= 0 {
		_ = posix.ftruncate(fd, posix.off_t(MAX_INFO_JSON_BYTES + 16))
		posix.close(fd)
	}
	bad_info: Snapshot_Info
	defer destroy_snapshot_info(&bad_info)
	testing.expect(t, !load_snapshot_info(store_dir, "sec-test", &bad_info), "oversized info.json must be rejected")
}
