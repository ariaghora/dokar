package snapshot

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private)
make_tmp_snap_dir :: proc(suffix: string) -> string {
	dir := fmt.aprintf("/tmp/dokar_snap_test_%s_%d_%d", suffix, posix.getpid(), time.tick_now()._nsec)
	_ = os.remove_all(dir)
	_ = os.make_directory(dir)
	return dir
}

@(test)
test_simd_zero_page_differential_and_unaligned :: proc(t: ^testing.T) {
	raw := make([]u8, PAGE_SIZE + 32)
	defer delete(raw)

	page := raw[:PAGE_SIZE]
	testing.expect(t, is_page_zero_scalar(page), "scalar: all-zero page must be true")
	testing.expect(t, is_page_zero_simd(page), "simd: all-zero page must be true")

	offsets := [?]int{0, 1, 7, 15, 16, 31, 32, 63, 64, 65, 127, 128, 8191, 8192, 16382, 16383}
	for off in offsets {
		page[off] = 0x01
		testing.expect(t, !is_page_zero_scalar(page), "scalar must detect non-zero byte")
		testing.expect(t, !is_page_zero_simd(page), "simd must detect non-zero byte")
		testing.expect_value(t, is_page_zero_simd(page), is_page_zero_scalar(page))
		page[off] = 0x00
	}

	for shift in ([?]int{1, 3, 7, 13}) {
		sub := raw[shift : shift + PAGE_SIZE - 5]
		testing.expect(t, is_page_zero_simd(sub), "unaligned zero slice must be zero")
		testing.expect_value(t, is_page_zero_simd(sub), is_page_zero_scalar(sub))

		sub[len(sub) - 1] = 0x80
		testing.expect(t, !is_page_zero_simd(sub), "unaligned tail byte must be detected")
		testing.expect_value(t, is_page_zero_simd(sub), is_page_zero_scalar(sub))
		sub[len(sub) - 1] = 0x00

		sub[0] = 0x04
		testing.expect(t, !is_page_zero_simd(sub), "unaligned first byte must be detected")
		sub[0] = 0x00
	}

	testing.expect(t, is_page_zero_simd(nil), "empty slice is zero")
	testing.expect(t, is_page_zero_scalar(nil), "empty slice scalar is zero")
}

@(test)
test_bitmap_and_diff_dirty_pages_simd :: proc(t: ^testing.T) {
	RAM_SIZE :: 4 * 1024 * 1024
	NUM_PAGES :: RAM_SIZE / PAGE_SIZE
	testing.expect_value(t, bitmap_word_count(RAM_SIZE), 4)
	testing.expect_value(t, bitmap_word_count(128 * 1024 * 1024), 128)

	base := make([]u8, RAM_SIZE)
	defer delete(base)
	cur := make([]u8, RAM_SIZE)
	defer delete(cur)

	nz_pages := [?]u64{0, 1, 63, 64, 127, 200, 255}
	for p in nz_pages {
		base[int(p) * PAGE_SIZE + int(p % 97)] = 0xA5
	}
	copy(cur, base)

	bm: [4]u64
	got_nz := build_nonzero_page_bitmap(base, bm[:])
	testing.expect_value(t, got_nz, u64(len(nz_pages)))
	for p in u64(0) ..< NUM_PAGES {
		expected := false
		for x in nz_pages {
			if x == p {
				expected = true
				break
			}
		}
		testing.expect_value(t, bitmap_is_set(bm[:], p), expected)
	}

	cur[10 * PAGE_SIZE + 500] = 0x42
	cur[64 * PAGE_SIZE + PAGE_SIZE - 1] = 0xFF
	cur[200 * PAGE_SIZE + int(200 % 97)] = 0x00

	dirty_bm: [4]u64
	got_dirty := diff_dirty_pages_simd(base, cur, dirty_bm[:])
	testing.expect_value(t, got_dirty, u64(3))
	testing.expect(t, bitmap_is_set(dirty_bm[:], 10), "page 10 dirty")
	testing.expect(t, bitmap_is_set(dirty_bm[:], 64), "page 64 dirty")
	testing.expect(t, bitmap_is_set(dirty_bm[:], 200), "page 200 dirty")
	testing.expect(t, !bitmap_is_set(dirty_bm[:], 0), "page 0 clean")
	testing.expect(t, !bitmap_is_set(dirty_bm[:], 255), "page 255 clean")
}

@(test)
test_sparse_save_st_blocks_and_cow_mmap_restore :: proc(t: ^testing.T) {
	dir := make_tmp_snap_dir("sparse")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	// 64 MiB guest RAM (above APFS's 16 MiB sparse-hole promotion threshold) with 4 non-zero pages.
	RAM_SIZE :: 64 * 1024 * 1024
	ram := make([]u8, RAM_SIZE)
	defer delete(ram)

	touched := [?]u64{0, 17, 2048, 4095}
	for p, idx in touched {
		off := int(p) * PAGE_SIZE
		ram[off] = u8(0x10 + idx)
		ram[off + 4096] = u8(0x50 + idx)
		ram[off + PAGE_SIZE - 1] = u8(0x90 + idx)
	}

	bm := make([]u64, bitmap_word_count(RAM_SIZE))
	defer delete(bm)
	nz := build_nonzero_page_bitmap(ram, bm)
	testing.expect_value(t, nz, u64(len(touched)))

	mem_path := fmt.aprintf("%s/mem.raw", dir)
	defer delete(mem_path)

	written, serr := save_sparse_memory(mem_path, ram, bm)
	testing.expect_value(t, serr, Snapshot_Error.None)
	testing.expect_value(t, written, u64(len(touched)))

	mem_cpath := strings.clone_to_cstring(mem_path)
	defer delete(mem_cpath)
	st: posix.stat_t
	testing.expect(t, posix.stat(mem_cpath, &st) == .OK, "stat mem.raw")
	testing.expect_value(t, u64(st.st_size), u64(RAM_SIZE))
	allocated_bytes := u64(st.st_blocks) * 512
	testing.expect(t, allocated_bytes < 1024 * 1024, "sparse mem.raw must allocate far less than 1 MiB for 4 non-zero pages")

	mapped, merr := map_snapshot_memory(mem_path, RAM_SIZE)
	testing.expect_value(t, merr, Snapshot_Error.None)
	defer unmap_snapshot_memory(&mapped)

	restored := mapped_memory_slice(&mapped)
	testing.expect_value(t, len(restored), RAM_SIZE)
	if len(restored) != RAM_SIZE {
		return
	}

	for p, idx in touched {
		off := int(p) * PAGE_SIZE
		testing.expect_value(t, restored[off], u8(0x10 + idx))
		testing.expect_value(t, restored[off + 4096], u8(0x50 + idx))
		testing.expect_value(t, restored[off + PAGE_SIZE - 1], u8(0x90 + idx))
	}
	testing.expect(t, is_page_zero_simd(restored[1 * PAGE_SIZE : 2 * PAGE_SIZE]), "untouched page 1 must read back all zero")

	// Mutate restored RAM -> CoW must NOT modify mem.raw on disk
	restored[0] = 0xEE
	restored[1 * PAGE_SIZE + 123] = 0xDD

	mapped2, merr2 := map_snapshot_memory(mem_path, RAM_SIZE)
	testing.expect_value(t, merr2, Snapshot_Error.None)
	defer unmap_snapshot_memory(&mapped2)
	restored2 := mapped_memory_slice(&mapped2)
	testing.expect_value(t, restored2[0], u8(0x10))
	testing.expect_value(t, restored2[1 * PAGE_SIZE + 123], u8(0x00))
}

@(test)
test_meta_roundtrip_cache_key_atomic_store_and_corruption_rejection :: proc(t: ^testing.T) {
	k1 := compute_snapshot_key("kern_sha_aaa", "rootfs_sha_bbb", 256, 2)
	k2 := compute_snapshot_key("kern_sha_aaa", "rootfs_sha_bbb", 256, 2)
	k3 := compute_snapshot_key("kern_sha_aaa", "rootfs_sha_bbb", 512, 2)
	k4 := compute_snapshot_key("kern_sha_aaa", "rootfs_sha_bbb", 256, 4)
	k5 := compute_snapshot_key("kern_sha_ccc", "rootfs_sha_bbb", 256, 2)
	testing.expect_value(t, k1, k2)
	testing.expect(t, k1 != k3, "mem_mib must change snapshot key")
	testing.expect(t, k1 != k4, "vcpu_count must change snapshot key")
	testing.expect(t, k1 != k5, "kernel_hash must change snapshot key")
	for b in k1 {
		is_hex := (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')
		testing.expect(t, is_hex, "snapshot key must be lowercase hex")
	}

	meta := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(meta)
		free(meta)
	}
	meta.header.vcpu_count = 2
	for c in u32(0) ..< 2 {
		v := &meta.vcpus[c]
		v.vcpu_idx = c
		v.online = 1
		v.vtimer_masked = u8(c)
		v.pending_irq = 1
		v.pending_fiq = 0
		v.vtimer_offset = 0x1122_3344_5566_7700 + u64(c)
		for r in 0 ..< NUM_GP_REGS {
			v.gp_regs[r] = 0xA000_0000_0000_0000 | (u64(c) << 32) | u64(r)
		}
		for q in 0 ..< NUM_SIMD_REGS {
			for b in 0 ..< 16 {
				v.simd_regs[q][b] = u8((int(c) * 37 + q * 13 + b) & 0xFF)
			}
		}
		v.sys_reg_count = 3
		v.sys_regs[0] = Sys_Reg_Entry{id = 0xc080, value = 0x30D0_0805 + u64(c)}
		v.sys_regs[1] = Sys_Reg_Entry{id = 0xc100, value = 0x4010_0000 + u64(c) * 0x1000}
		v.sys_regs[2] = Sys_Reg_Entry{id = 0xc600, value = 0xFFFF_8000_8001_0000}
		v.icc_reg_count = 2
		v.icc_regs[0] = Sys_Reg_Entry{id = 0xc230, value = 0xF0}
		v.icc_regs[1] = Sys_Reg_Entry{id = 0xc667, value = 1}
	}
	meta.device_meta = Device_Snapshot_Meta{
		ram_base         = 0x4000_0000,
		dtb_gpa          = 0x47E0_0000,
		gic_dist_base    = 0x0800_0000,
		gic_rdist_base   = 0x0A00_0000,
		guest_ctrl_base  = 0x0902_0000,
		uart0_base       = 0x0900_0000,
		uart1_base       = 0x0901_0000,
		uart2_base       = 0x0903_0000,
		virtio_blk_base  = 0x0910_0000,
		virtio_net_base  = 0x0910_1000,
		host_cnt_capture = 0x0001_2345_6789_ABCD,
		blk_image_size   = 64 * 1024 * 1024,
		flags            = SNAP_FLAG_RUN_MODE | SNAP_FLAG_HAS_BLK | SNAP_FLAG_HAS_NET | SNAP_FLAG_HAS_EXEC | SNAP_FLAG_HAS_BALLOON,
		guest_ctrl_exit  = 7,
		guest_ctrl_has   = 1,
		net_mac          = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56},
		net_mtu          = 1500,
		virtio_balloon_base    = 0x0910_A000,
		balloon_target_pages   = 8192,
		balloon_actual_pages   = 8192,
		balloon_stats_head_idx = 3,
		balloon_has_stats_buf  = 1,
		uarts = {
			{present = 1, irq_level = 0, rx_len = 3, lcr_h = 0x70, cr = 0x301, ifls = 0x12, imsc = 0x50, ris = 0x20, rx_buf = {0 = 'a', 1 = 'b', 2 = 'c'}},
			{present = 1, irq_level = 1, rx_len = 0, lcr_h = 0x70, cr = 0x301, ifls = 0x12, imsc = 0x50, ris = 0x50},
			{present = 1, irq_level = 0, rx_len = 2, lcr_h = 0x70, cr = 0x301, ifls = 0x12, imsc = 0x50, ris = 0x00, rx_buf = {0 = 'D', 1 = 'E'}},
		},
		virtio_blk = Virtio_MMIO_Snapshot{
			present         = 1,
			irq_level       = 0,
			read_only       = 0,
			device_id       = 2,
			device_features = 0x1_3000_0266,
			driver_features = 0x1_3000_0266,
			num_queues      = 1,
			status          = 0xF,
			queues = {
				{
					max_size       = 256,
					size           = 128,
					ready          = 1,
					desc_gpa       = 0x4100_0000,
					avail_gpa      = 0x4100_1000,
					used_gpa       = 0x4100_2000,
					last_avail_idx = 42,
					last_used_idx  = 42,
				},
				{},
				{},
				{},
			},
		},
		virtio_net = Virtio_MMIO_Snapshot{
			present          = 1,
			irq_level        = 1,
			device_id        = 1,
			device_features  = 0x1_3001_0028,
			driver_features  = 0x1_3001_0028,
			num_queues       = 2,
			status           = 0xF,
			interrupt_status = 1,
			queues = {
				{max_size = 256, size = 256, ready = 1, desc_gpa = 0x4200_0000, avail_gpa = 0x4200_1000, used_gpa = 0x4200_2000, last_avail_idx = 16, last_used_idx = 4},
				{max_size = 256, size = 256, ready = 1, desc_gpa = 0x4210_0000, avail_gpa = 0x4210_1000, used_gpa = 0x4210_2000, last_avail_idx = 9, last_used_idx = 9},
				{},
				{},
			},
		},
		virtio_balloon = Virtio_MMIO_Snapshot{
			present           = 1,
			irq_level         = 0,
			device_id         = 5,
			device_features   = 0x1_3000_0026,
			driver_features   = 0x1_3000_0026,
			num_queues        = 4,
			status            = 0xF,
			interrupt_status  = 0,
			config_generation = 2,
			queues = {
				{max_size = 256, size = 256, ready = 1, desc_gpa = 0x4300_0000, avail_gpa = 0x4300_1000, used_gpa = 0x4300_2000, last_avail_idx = 4, last_used_idx = 4},
				{max_size = 256, size = 256, ready = 1, desc_gpa = 0x4310_0000, avail_gpa = 0x4310_1000, used_gpa = 0x4310_2000, last_avail_idx = 1, last_used_idx = 1},
				{max_size = 256, size = 256, ready = 1, desc_gpa = 0x4320_0000, avail_gpa = 0x4320_1000, used_gpa = 0x4320_2000, last_avail_idx = 2, last_used_idx = 1},
				{max_size = 256, size = 256, ready = 1, desc_gpa = 0x4330_0000, avail_gpa = 0x4330_1000, used_gpa = 0x4330_2000, last_avail_idx = 7, last_used_idx = 7},
			},
		},
	}
	meta.gic_state = make([]u8, 1024)
	for i in 0 ..< len(meta.gic_state) {
		meta.gic_state[i] = u8((i * 29 + 7) & 0xFF)
	}

	store_dir := make_tmp_snap_dir("store")
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}
	ram := make([]u8, 2 * 1024 * 1024)
	defer delete(ram)
	ram[PAGE_SIZE * 5 + 42] = 0x77
	ram[PAGE_SIZE * 100 + 99] = 0x88

	key_str := string(k1[:])
	testing.expect(t, !snapshot_exists(store_dir, key_str), "snapshot must not exist before save")
	serr := save_snapshot(store_dir, key_str, meta, ram)
	testing.expect_value(t, serr, Snapshot_Error.None)
	testing.expect(t, snapshot_exists(store_dir, key_str), "snapshot must exist after save")

	loaded := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(loaded)
		free(loaded)
	}
	lmem: Mapped_Memory
	lerr := load_snapshot(store_dir, key_str, loaded, &lmem)
	testing.expect_value(t, lerr, Snapshot_Error.None)
	defer unmap_snapshot_memory(&lmem)
	if lerr != .None {
		return
	}

	testing.expect_value(t, loaded.header.magic, SNAPSHOT_MAGIC)
	testing.expect_value(t, loaded.header.version, SNAPSHOT_VERSION)
	testing.expect_value(t, loaded.header.page_size, u32(PAGE_SIZE))
	testing.expect_value(t, loaded.header.vcpu_count, u32(2))
	testing.expect_value(t, loaded.header.ram_size, u64(len(ram)))
	testing.expect_value(t, loaded.header.nonzero_pages, u64(2))
	testing.expect_value(t, loaded.vcpus[0].gp_regs[31], meta.vcpus[0].gp_regs[31])
	testing.expect_value(t, loaded.vcpus[1].gp_regs[34], meta.vcpus[1].gp_regs[34])
	testing.expect_value(t, loaded.vcpus[1].simd_regs[31], meta.vcpus[1].simd_regs[31])
	testing.expect_value(t, loaded.vcpus[1].sys_reg_count, u32(3))
	testing.expect_value(t, loaded.vcpus[1].sys_regs[1], meta.vcpus[1].sys_regs[1])
	testing.expect_value(t, loaded.vcpus[0].icc_reg_count, u32(2))
	testing.expect_value(t, loaded.vcpus[0].icc_regs[0], meta.vcpus[0].icc_regs[0])
	testing.expect_value(t, loaded.device_meta, meta.device_meta)
	testing.expect_value(t, len(loaded.gic_state), len(meta.gic_state))
	if len(loaded.gic_state) == len(meta.gic_state) {
		testing.expect_value(t, loaded.gic_state[777], meta.gic_state[777])
	}
	lslice := mapped_memory_slice(&lmem)
	testing.expect_value(t, lslice[PAGE_SIZE * 5 + 42], u8(0x77))
	testing.expect_value(t, lslice[PAGE_SIZE * 100 + 99], u8(0x88))

	encoded, eerr := encode_snapshot_meta(meta)
	testing.expect_value(t, eerr, Snapshot_Error.None)
	defer delete(encoded)
	if eerr != .None {
		return
	}

	bad_meta := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(bad_meta)
		free(bad_meta)
	}

	testing.expect_value(t, decode_snapshot_meta(encoded[:16], bad_meta), Snapshot_Error.Truncated)

	corrupt_magic := make([]u8, len(encoded))
	defer delete(corrupt_magic)
	copy(corrupt_magic, encoded)
	corrupt_magic[0] = 'X'
	testing.expect_value(t, decode_snapshot_meta(corrupt_magic, bad_meta), Snapshot_Error.Invalid_Magic)

	corrupt_pay := make([]u8, len(encoded))
	defer delete(corrupt_pay)
	copy(corrupt_pay, encoded)
	corrupt_pay[len(corrupt_pay) - 1] ~= 0x01
	testing.expect_value(t, decode_snapshot_meta(corrupt_pay, bad_meta), Snapshot_Error.Checksum_Mismatch)

	testing.expect_value(t, decode_snapshot_meta(encoded[:len(encoded) - 8], bad_meta), Snapshot_Error.Truncated)

	// Unsupported version rejected
	corrupt_ver := make([]u8, len(encoded))
	defer delete(corrupt_ver)
	copy(corrupt_ver, encoded)
	corrupt_ver[8] = 99
	testing.expect_value(t, decode_snapshot_meta(corrupt_ver, bad_meta), Snapshot_Error.Unsupported_Version)

	// Atomic overwrite of existing snapshot key works cleanly
	ram[PAGE_SIZE * 7 + 11] = 0x99
	testing.expect_value(t, save_snapshot(store_dir, key_str, meta, ram), Snapshot_Error.None)
	loaded2 := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(loaded2)
		free(loaded2)
	}
	lmem2: Mapped_Memory
	testing.expect_value(t, load_snapshot(store_dir, key_str, loaded2, &lmem2), Snapshot_Error.None)
	defer unmap_snapshot_memory(&lmem2)
	testing.expect_value(t, loaded2.header.nonzero_pages, u64(3))

	testing.expect(t, delete_snapshot(store_dir, key_str), "delete_snapshot must succeed")
	testing.expect(t, !snapshot_exists(store_dir, key_str), "snapshot must be gone after delete")
}

@(test)
test_neon_scan_bandwidth_128mib :: proc(t: ^testing.T) {
	RAM_SIZE :: 128 * 1024 * 1024
	ram := make([]u8, RAM_SIZE)
	defer delete(ram)

	// Touch 16 scattered pages across 128 MiB so 99.8% are zero (typical booted microVM)
	for i in 0 ..< 16 {
		ram[i * 512 * PAGE_SIZE + 1234] = u8(i + 1)
	}

	gibs, nz := benchmark_zero_scan_gibs(ram, 4)
	testing.expect_value(t, nz, u64(16))
	testing.expect(t, gibs > 1.0, "NEON scan throughput on 128 MiB must exceed 1 GiB/s even in unoptimized debug test build")
}

@(test)
test_snapshot_name_validation_and_bundle_store :: proc(t: ^testing.T) {
	testing.expect(t, is_valid_snapshot_key("alpine-warm"), "alphanumeric + dash allowed")
	testing.expect(t, is_valid_snapshot_key("snap_v1.2"), "underscore and dot allowed")
	testing.expect(t, !is_valid_snapshot_key(""), "empty rejected")
	testing.expect(t, !is_valid_snapshot_key(".hidden"), "leading dot rejected")
	testing.expect(t, !is_valid_snapshot_key("-dash"), "leading dash rejected")
	testing.expect(t, !is_valid_snapshot_key("../escape"), "traversal rejected")
	testing.expect(t, !is_valid_snapshot_key("a..b"), "double dot rejected")
	testing.expect(t, !is_valid_snapshot_key("a/b"), "slash rejected")

	store_dir := make_tmp_snap_dir("bundle")
	defer {
		_ = os.remove_all(store_dir)
		delete(store_dir)
	}

	// Create a fake rootfs image to verify CoW cloning into snapshot bundle.
	src_rootfs := fmt.aprintf("%s/src.img", store_dir)
	defer delete(src_rootfs)
	rootfs_data := make([]u8, 64 * 1024)
	defer delete(rootfs_data)
	rootfs_data[0] = 0x55
	rootfs_data[4096] = 0xAA
	testing.expect(t, os.write_entire_file(src_rootfs, rootfs_data) == nil, "write src rootfs")

	ram := make([]u8, 2 * 1024 * 1024)
	defer delete(ram)
	ram[PAGE_SIZE * 2] = 0x42

	meta := new(Snapshot_Meta)
	defer {
		snapshot_meta_destroy(meta)
		free(meta)
	}
	meta.header.vcpu_count = 1
	meta.vcpus[0].online = 1
	meta.device_meta.flags = SNAP_FLAG_RUN_MODE | SNAP_FLAG_IMAGE_IDLE | SNAP_FLAG_HAS_BLK | SNAP_FLAG_HAS_NET
	meta.device_meta.blk_image_size = u64(len(rootfs_data))

	cmd := [?]string{"/bin/sh"}
	envs := [?]string{"PATH=/bin"}
	info := Snapshot_Info{
		name         = "warm-alpine.1",
		source       = "alpine:3.21",
		source_kind  = "image",
		image        = "alpine:3.21",
		created_unix = 1700000100,
		has_net      = true,
		image_idle   = true,
		default_cmd  = cmd[:],
		default_env  = envs[:],
		workdir      = "/",
		hostname     = "warmbox",
	}

	err := save_snapshot_bundle(store_dir, "warm-alpine.1", meta, ram, src_rootfs, &info)
	testing.expect_value(t, err, Snapshot_Error.None)

	loaded_info: Snapshot_Info
	defer destroy_snapshot_info(&loaded_info)
	testing.expect(t, load_snapshot_info(store_dir, "warm-alpine.1", &loaded_info), "load_snapshot_info must succeed")
	testing.expect_value(t, loaded_info.name, "warm-alpine.1")
	testing.expect_value(t, loaded_info.source, "alpine:3.21")
	testing.expect_value(t, loaded_info.source_kind, "image")
	testing.expect_value(t, loaded_info.mem_mib, u64(2))
	testing.expect_value(t, loaded_info.vcpus, u32(1))
	testing.expect_value(t, loaded_info.nonzero_pages, u64(1))
	testing.expect_value(t, loaded_info.has_rootfs, true)
	testing.expect_value(t, loaded_info.image_idle, true)
	testing.expect_value(t, loaded_info.hostname, "warmbox")
	testing.expect_value(t, len(loaded_info.default_cmd), 1)

	snap_rootfs := snapshot_rootfs_path(store_dir, "warm-alpine.1")
	defer delete(snap_rootfs)
	copied, cerr := os.read_entire_file(snap_rootfs, context.allocator)
	testing.expect(t, cerr == nil, "rootfs.img must exist in snapshot bundle")
	defer delete(copied)
	if len(copied) == len(rootfs_data) {
		testing.expect_value(t, copied[0], u8(0x55))
		testing.expect_value(t, copied[4096], u8(0xAA))
	}

	entries := list_snapshots(store_dir)
	defer destroy_snapshot_list(entries)
	testing.expect_value(t, len(entries), 1)
	if len(entries) == 1 {
		testing.expect_value(t, entries[0].info.name, "warm-alpine.1")
		testing.expect(t, entries[0].disk_bytes > 0, "disk_bytes must be non-zero")
	}

	testing.expect(t, delete_snapshot(store_dir, "warm-alpine.1"), "delete_snapshot must remove bundle")
}
