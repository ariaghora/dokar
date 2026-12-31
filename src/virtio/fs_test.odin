package virtio

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private)
FS_TEST_RAM_SIZE :: 256 * 1024
@(private)
FS_TEST_GPA_BASE :: u64(0x4000_0000)

@(private)
FS_Test_Rig :: struct {
	ram:       []u8,
	gmem:      Guest_Mem,
	irq_log:   Test_IRQ_Log,
	dev:       FS_Device,
	qsize:     u16,
	hp_avail:  u16,
	req_avail: u16,
	next_uniq: u64,
}

@(private)
FS_HP_DESC   :: 0x1000
@(private)
FS_HP_AVAIL  :: 0x2000
@(private)
FS_HP_USED   :: 0x3000
@(private)
FS_REQ_DESC  :: 0x4000
@(private)
FS_REQ_AVAIL :: 0x5000
@(private)
FS_REQ_USED  :: 0x6000
@(private)
FS_IN_BUF    :: 0x10000
@(private)
FS_OUT_BUF   :: 0x20000

@(private)
fs_rig_init :: proc(t: ^testing.T, rig: ^FS_Test_Rig, host_dir: string, tag := "dokar0", read_only := false) -> bool {
	rig^ = FS_Test_Rig{
		ram       = make([]u8, FS_TEST_RAM_SIZE),
		qsize     = 16,
		next_uniq = 1,
	}
	rig.gmem = Guest_Mem{ptr = raw_data(rig.ram), gpa_base = FS_TEST_GPA_BASE, size = u64(len(rig.ram))}
	if !fs_init(&rig.dev, host_dir, tag, read_only, test_on_irq, &rig.irq_log) {
		delete(rig.ram)
		rig.ram = nil
		return false
	}

	tr := &rig.dev.transport
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER), 4)
	feats := VIRTIO_F_VERSION_1 | VIRTIO_RING_F_EVENT_IDX | VIRTIO_RING_F_INDIRECT_DESC
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 0, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, feats & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 1, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, (feats >> 32) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK), 4)

	// Queue 0: hiprio
	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, FS_QUEUE_HIPRIO, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(rig.qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (FS_TEST_GPA_BASE + FS_HP_DESC) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (FS_TEST_GPA_BASE + FS_HP_DESC) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (FS_TEST_GPA_BASE + FS_HP_AVAIL) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (FS_TEST_GPA_BASE + FS_HP_AVAIL) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (FS_TEST_GPA_BASE + FS_HP_USED) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (FS_TEST_GPA_BASE + FS_HP_USED) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)

	// Queue 1: request
	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, FS_QUEUE_REQUEST, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(rig.qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (FS_TEST_GPA_BASE + FS_REQ_DESC) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (FS_TEST_GPA_BASE + FS_REQ_DESC) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (FS_TEST_GPA_BASE + FS_REQ_AVAIL) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (FS_TEST_GPA_BASE + FS_REQ_AVAIL) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (FS_TEST_GPA_BASE + FS_REQ_USED) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (FS_TEST_GPA_BASE + FS_REQ_USED) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)

	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4)
	_ = t
	return true
}

@(private)
fs_rig_destroy :: proc(rig: ^FS_Test_Rig) {
	fs_destroy(&rig.dev)
	delete(rig.irq_log.levels)
	delete(rig.ram)
}

@(private)
fs_put_in_hdr :: proc(dst: []u8, total_len: u32, opcode: u32, unique: u64, nodeid: u64) {
	for i in 0 ..< 40 {
		dst[i] = 0
	}
	endian.put_u32(dst[0:4], .Little, total_len)
	endian.put_u32(dst[4:8], .Little, opcode)
	endian.put_u64(dst[8:16], .Little, unique)
	endian.put_u64(dst[16:24], .Little, nodeid)
}

@(private)
fs_call :: proc(
	t: ^testing.T,
	rig: ^FS_Test_Rig,
	opcode: u32,
	nodeid: u64,
	in_body: []u8,
	out_cap: u32,
	queue_idx: int = FS_QUEUE_REQUEST,
) -> (err: i32, out_body: []u8, used_len: u32) {
	uniq := rig.next_uniq
	rig.next_uniq += 1

	total_in := u32(40 + len(in_body))
	fs_put_in_hdr(rig.ram[FS_IN_BUF : FS_IN_BUF + 40], total_in, opcode, uniq, nodeid)
	if len(in_body) > 0 {
		copy(rig.ram[FS_IN_BUF + 40 : FS_IN_BUF + int(total_in)], in_body)
	}

	desc_off := FS_REQ_DESC if queue_idx == FS_QUEUE_REQUEST else FS_HP_DESC
	avail_off := FS_REQ_AVAIL if queue_idx == FS_QUEUE_REQUEST else FS_HP_AVAIL
	used_off := FS_REQ_USED if queue_idx == FS_QUEUE_REQUEST else FS_HP_USED
	slot_ptr := &rig.req_avail if queue_idx == FS_QUEUE_REQUEST else &rig.hp_avail

	if out_cap > 0 {
		put_desc(rig.ram, desc_off, 0, FS_TEST_GPA_BASE + FS_IN_BUF, total_in, VRING_DESC_F_NEXT, 1)
		put_desc(rig.ram, desc_off, 1, FS_TEST_GPA_BASE + FS_OUT_BUF, out_cap, VRING_DESC_F_WRITE, 0)
	} else {
		put_desc(rig.ram, desc_off, 0, FS_TEST_GPA_BASE + FS_IN_BUF, total_in, 0, 0)
	}

	slot := slot_ptr^
	slot_ptr^ += 1
	put_avail(rig.ram, avail_off, rig.qsize, slot, 0, slot_ptr^)

	q_idx, kicked := mmio_write(&rig.dev.transport, MMIO_QUEUE_NOTIFY, u64(queue_idx), 4)
	testing.expect(t, kicked && q_idx == queue_idx, "notify must kick target queue")
	_ = fs_handle_kick(&rig.dev, q_idx, rig.gmem)

	used_idx, id, ulen := get_used(rig.ram, used_off, rig.qsize, slot)
	testing.expect_value(t, used_idx, slot_ptr^)
	testing.expect_value(t, id, u32(0))

	if out_cap == 0 || ulen < 16 {
		return 0, nil, ulen
	}
	out_len, _ := endian.get_u32(rig.ram[FS_OUT_BUF : FS_OUT_BUF + 4], .Little)
	out_err, _ := endian.get_i32(rig.ram[FS_OUT_BUF + 4 : FS_OUT_BUF + 8], .Little)
	out_uniq, _ := endian.get_u64(rig.ram[FS_OUT_BUF + 8 : FS_OUT_BUF + 16], .Little)
	testing.expect_value(t, out_uniq, uniq)
	testing.expect_value(t, out_len, ulen)
	return out_err, rig.ram[FS_OUT_BUF + 16 : FS_OUT_BUF + int(ulen)], ulen
}

@(private)
fs_do_init :: proc(t: ^testing.T, rig: ^FS_Test_Rig) -> (major, minor, flags, max_write: u32) {
	body: [64]u8
	endian.put_u32(body[0:4], .Little, 7)
	endian.put_u32(body[4:8], .Little, 39)
	endian.put_u32(body[8:12], .Little, 131072)
	req_flags := FUSE_ASYNC_READ | FUSE_ATOMIC_O_TRUNC | FUSE_BIG_WRITES | FUSE_DO_READDIRPLUS | FUSE_READDIRPLUS_AUTO | FUSE_MAX_PAGES | FUSE_PARALLEL_DIROPS
	endian.put_u32(body[12:16], .Little, req_flags)

	err, out, _ := fs_call(t, rig, FUSE_INIT, 0, body[:], 128)
	testing.expect_value(t, err, i32(0))
	if len(out) < 64 {
		return 0, 0, 0, 0
	}
	major, _ = endian.get_u32(out[0:4], .Little)
	minor, _ = endian.get_u32(out[4:8], .Little)
	flags, _ = endian.get_u32(out[12:16], .Little)
	max_write, _ = endian.get_u32(out[20:24], .Little)
	return
}

@(private)
fs_make_tmp_dir :: proc(suffix: string) -> string {
	path := fmt.tprintf("/tmp/dokar_test_fs_%s_%d", suffix, posix.getpid())
	_ = os.remove_all(path)
	_ = os.make_directory(path)
	return path
}

@(test)
test_virtio_fs_mmio_config_features_and_queues :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("cfg")
	defer os.remove_all(dir)

	d := new(FS_Device)
	defer free(d)
	ok := fs_init(d, dir, "dokar0", false)
	testing.expect(t, ok, "fs_init must succeed on valid directory")
	if !ok {
		return
	}
	defer fs_destroy(d)

	tr := &d.transport
	testing.expect_value(t, mmio_read(tr, MMIO_MAGIC_VALUE, 4), u64(VIRTIO_MMIO_MAGIC))
	testing.expect_value(t, mmio_read(tr, MMIO_VERSION, 4), u64(2))
	testing.expect_value(t, mmio_read(tr, MMIO_DEVICE_ID, 4), u64(VIRTIO_ID_FS))

	_, _ = mmio_write(tr, MMIO_DEVICE_FEATURES_SEL, 0, 4)
	f_lo := mmio_read(tr, MMIO_DEVICE_FEATURES, 4)
	_, _ = mmio_write(tr, MMIO_DEVICE_FEATURES_SEL, 1, 4)
	f_hi := mmio_read(tr, MMIO_DEVICE_FEATURES, 4)
	feats := (f_hi << 32) | f_lo
	testing.expect(t, (feats & VIRTIO_F_VERSION_1) != 0, "VERSION_1 advertised")
	testing.expect(t, (feats & VIRTIO_RING_F_EVENT_IDX) != 0, "EVENT_IDX advertised")

	// Config space: tag[36] + num_request_queues(u32le)
	expected_tag := "dokar0"
	for i in 0 ..< FS_TAG_MAX_LEN {
		got_b := u8(mmio_read(tr, MMIO_CONFIG_SPACE + u64(i), 1))
		exp_b := expected_tag[i] if i < len(expected_tag) else u8(0)
		testing.expect_value(t, got_b, exp_b)
	}
	testing.expect_value(t, mmio_read(tr, MMIO_CONFIG_SPACE + 36, 4), u64(1))

	// 2 queues: hiprio (0) and request (1)
	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, FS_QUEUE_HIPRIO, 4)
	testing.expect(t, mmio_read(tr, MMIO_QUEUE_NUM_MAX, 4) >= 64, "hiprio queue present")
	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, FS_QUEUE_REQUEST, 4)
	testing.expect(t, mmio_read(tr, MMIO_QUEUE_NUM_MAX, 4) >= 64, "request queue present")
	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, 2, 4)
	testing.expect_value(t, mmio_read(tr, MMIO_QUEUE_NUM_MAX, 4), u64(0))
}

@(test)
test_virtio_fs_init_lookup_getattr_open_read_release_forget :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("read")
	defer os.remove_all(dir)

	// Create 6000-byte deterministic test file
	file_path := fmt.tprintf("%s/hello.txt", dir)
	payload := make([]u8, 6000)
	defer delete(payload)
	for i in 0 ..< len(payload) {
		payload[i] = u8((i * 7 + 13) & 0xFF)
	}
	testing.expect(t, os.write_entire_file(file_path, payload) == nil, "write hello.txt")

	rig := new(FS_Test_Rig)
	defer free(rig)
	ok := fs_rig_init(t, rig, dir)
	testing.expect(t, ok, "fs_rig_init")
	if !ok {
		return
	}
	defer fs_rig_destroy(rig)

	major, minor, flags, max_write := fs_do_init(t, rig)
	testing.expect_value(t, major, u32(7))
	testing.expect(t, minor >= 31, "negotiated FUSE minor >= 31")
	testing.expect(t, (flags & FUSE_DO_READDIRPLUS) != 0, "FUSE_DO_READDIRPLUS negotiated")
	testing.expect(t, (flags & FUSE_ATOMIC_O_TRUNC) != 0, "FUSE_ATOMIC_O_TRUNC negotiated")
	testing.expect(t, (flags & FUSE_BIG_WRITES) != 0, "FUSE_BIG_WRITES negotiated")
	testing.expect(t, max_write >= 4096, "max_write negotiated")

	// LOOKUP("hello.txt")
	name := "hello.txt\x00"
	err, out, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)name, 256)
	testing.expect_value(t, err, i32(0))
	testing.expect_value(t, len(out), 128)
	if len(out) < 128 {
		return
	}
	nodeid, _ := endian.get_u64(out[0:8], .Little)
	size, _ := endian.get_u64(out[48:56], .Little)
	testing.expect(t, nodeid > FUSE_ROOT_ID, "child nodeid > 1")
	testing.expect_value(t, size, u64(6000))

	// GETATTR
	ga_in: [16]u8
	err, out, _ = fs_call(t, rig, FUSE_GETATTR, nodeid, ga_in[:], 256)
	testing.expect_value(t, err, i32(0))
	testing.expect_value(t, len(out), 104)
	if len(out) >= 104 {
		ga_size, _ := endian.get_u64(out[24:32], .Little)
		testing.expect_value(t, ga_size, u64(6000))
	}

	// OPEN (O_RDONLY)
	open_in: [8]u8
	endian.put_u32(open_in[0:4], .Little, LINUX_O_RDONLY)
	err, out, _ = fs_call(t, rig, FUSE_OPEN, nodeid, open_in[:], 64)
	testing.expect_value(t, err, i32(0))
	testing.expect_value(t, len(out), 16)
	if len(out) < 16 {
		return
	}
	fh, _ := endian.get_u64(out[0:8], .Little)
	testing.expect(t, fh > 0, "valid file handle")

	// Scatter-gather FUSE_READ at offset 1024 across TWO writable output descriptors (1500 + 2500 = 4000 bytes)
	uniq := rig.next_uniq
	rig.next_uniq += 1
	fs_put_in_hdr(rig.ram[FS_IN_BUF : FS_IN_BUF + 40], 80, FUSE_READ, uniq, nodeid)
	rd_in := rig.ram[FS_IN_BUF + 40 : FS_IN_BUF + 80]
	for i in 0 ..< 40 {
		rd_in[i] = 0
	}
	endian.put_u64(rd_in[0:8], .Little, fh)
	endian.put_u64(rd_in[8:16], .Little, 1024)
	endian.put_u32(rd_in[16:20], .Little, 4000)

	OUT_HDR_OFF :: 0x20000
	OUT_P1_OFF  :: 0x21000
	OUT_P2_OFF  :: 0x23000
	put_desc(rig.ram, FS_REQ_DESC, 0, FS_TEST_GPA_BASE + FS_IN_BUF, 80, VRING_DESC_F_NEXT, 1)
	put_desc(rig.ram, FS_REQ_DESC, 1, FS_TEST_GPA_BASE + OUT_HDR_OFF, 16, VRING_DESC_F_WRITE | VRING_DESC_F_NEXT, 2)
	put_desc(rig.ram, FS_REQ_DESC, 2, FS_TEST_GPA_BASE + OUT_P1_OFF, 1500, VRING_DESC_F_WRITE | VRING_DESC_F_NEXT, 3)
	put_desc(rig.ram, FS_REQ_DESC, 3, FS_TEST_GPA_BASE + OUT_P2_OFF, 2500, VRING_DESC_F_WRITE, 0)
	slot := rig.req_avail
	rig.req_avail += 1
	put_avail(rig.ram, FS_REQ_AVAIL, rig.qsize, slot, 0, rig.req_avail)
	_ = fs_handle_kick(&rig.dev, FS_QUEUE_REQUEST, rig.gmem)

	_, _, ulen := get_used(rig.ram, FS_REQ_USED, rig.qsize, slot)
	testing.expect_value(t, ulen, u32(16 + 4000))
	rd_err, _ := endian.get_i32(rig.ram[OUT_HDR_OFF + 4 : OUT_HDR_OFF + 8], .Little)
	testing.expect_value(t, rd_err, i32(0))
	for i in 0 ..< 1500 {
		if rig.ram[OUT_P1_OFF + i] != payload[1024 + i] {
			testing.expect_value(t, rig.ram[OUT_P1_OFF + i], payload[1024 + i])
			break
		}
	}
	for i in 0 ..< 2500 {
		if rig.ram[OUT_P2_OFF + i] != payload[1024 + 1500 + i] {
			testing.expect_value(t, rig.ram[OUT_P2_OFF + i], payload[1024 + 1500 + i])
			break
		}
	}

	// LSEEK SEEK_END -> 6000
	ls_in: [24]u8
	endian.put_u64(ls_in[0:8], .Little, fh)
	endian.put_u64(ls_in[8:16], .Little, 0)
	endian.put_u32(ls_in[16:20], .Little, 2) // SEEK_END
	err, out, _ = fs_call(t, rig, FUSE_LSEEK, nodeid, ls_in[:], 64)
	testing.expect_value(t, err, i32(0))
	if len(out) >= 8 {
		end_off, _ := endian.get_u64(out[0:8], .Little)
		testing.expect_value(t, end_off, u64(6000))
	}

	// RELEASE
	rel_in: [24]u8
	endian.put_u64(rel_in[0:8], .Little, fh)
	err, _, _ = fs_call(t, rig, FUSE_RELEASE, nodeid, rel_in[:], 32)
	testing.expect_value(t, err, i32(0))

	// Second lookup so refcount == 2, then FORGET(1) + BATCH_FORGET(1) on hiprio queue 0
	err, _, _ = fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)name, 256)
	testing.expect_value(t, err, i32(0))
	testing.expect_value(t, fs_active_inodes(&rig.dev), 2)

	fgt_in: [8]u8
	endian.put_u64(fgt_in[0:8], .Little, 1)
	_, _, fgt_ulen := fs_call(t, rig, FUSE_FORGET, nodeid, fgt_in[:], 0, FS_QUEUE_HIPRIO)
	testing.expect_value(t, fgt_ulen, u32(0))
	testing.expect_value(t, fs_active_inodes(&rig.dev), 2) // refcount still 1

	bf_in: [24]u8
	endian.put_u32(bf_in[0:4], .Little, 1) // count = 1
	endian.put_u64(bf_in[8:16], .Little, nodeid)
	endian.put_u64(bf_in[16:24], .Little, 1)
	_, _, bf_ulen := fs_call(t, rig, FUSE_BATCH_FORGET, 0, bf_in[:], 0, FS_QUEUE_HIPRIO)
	testing.expect_value(t, bf_ulen, u32(0))
	testing.expect_value(t, fs_active_inodes(&rig.dev), 1) // only root remains
	testing.expect(t, len(rig.irq_log.levels) >= 1 && rig.irq_log.levels[0], "SPI IRQ raised")
}

@(test)
test_virtio_fs_full_write_mkdir_rename2_symlink_readdir_statfs_workflow :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("rw")
	defer os.remove_all(dir)

	rig := new(FS_Test_Rig)
	defer free(rig)
	ok := fs_rig_init(t, rig, dir)
	testing.expect(t, ok, "fs_rig_init rw")
	if !ok {
		return
	}
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	// 1. FUSE_CREATE with Linux aarch64 O_CREAT | O_RDWR | O_TRUNC
	cr_buf: [64]u8
	cr_name := "alpha.txt\x00"
	endian.put_u32(cr_buf[0:4], .Little, LINUX_O_CREAT | LINUX_O_RDWR | LINUX_O_TRUNC)
	endian.put_u32(cr_buf[4:8], .Little, 0o100644)
	endian.put_u32(cr_buf[8:12], .Little, 0)
	copy(cr_buf[16:], transmute([]u8)cr_name)
	err, out, _ := fs_call(t, rig, FUSE_CREATE, FUSE_ROOT_ID, cr_buf[:16 + len(cr_name)], 256)
	testing.expect_value(t, err, i32(0))
	testing.expect_value(t, len(out), 144)
	if len(out) < 144 {
		return
	}
	alpha_id, _ := endian.get_u64(out[0:8], .Little)
	alpha_fh, _ := endian.get_u64(out[128:136], .Little)

	// 2. FUSE_WRITE ("Hello, virtio-fs!")
	msg := "Hello, virtio-fs!"
	wr_buf: [128]u8
	endian.put_u64(wr_buf[0:8], .Little, alpha_fh)
	endian.put_u64(wr_buf[8:16], .Little, 0)
	endian.put_u32(wr_buf[16:20], .Little, u32(len(msg)))
	copy(wr_buf[40:], transmute([]u8)msg)
	err, out, _ = fs_call(t, rig, FUSE_WRITE, alpha_id, wr_buf[:40 + len(msg)], 64)
	testing.expect_value(t, err, i32(0))
	if len(out) >= 8 {
		wsize, _ := endian.get_u32(out[0:4], .Little)
		testing.expect_value(t, wsize, u32(len(msg)))
	}

	// FSYNC & FLUSH
	fsync_in: [16]u8
	endian.put_u64(fsync_in[0:8], .Little, alpha_fh)
	err, _, _ = fs_call(t, rig, FUSE_FSYNC, alpha_id, fsync_in[:], 32)
	testing.expect_value(t, err, i32(0))
	flush_in: [24]u8
	endian.put_u64(flush_in[0:8], .Little, alpha_fh)
	err, _, _ = fs_call(t, rig, FUSE_FLUSH, alpha_id, flush_in[:], 32)
	testing.expect_value(t, err, i32(0))

	// 2b. FUSE_FALLOCATE: mode=0 extends size to 32; mode=1 returns -EOPNOTSUPP (-95)
	fa_in: [32]u8
	endian.put_u64(fa_in[0:8], .Little, alpha_fh)
	endian.put_u64(fa_in[8:16], .Little, 0)
	endian.put_u64(fa_in[16:24], .Little, 32)
	endian.put_u32(fa_in[24:28], .Little, 0)
	err, _, _ = fs_call(t, rig, FUSE_FALLOCATE, alpha_id, fa_in[:], 32)
	testing.expect_value(t, err, i32(0))

	endian.put_u32(fa_in[24:28], .Little, 1) // FALLOC_FL_KEEP_SIZE unsupported
	err, _, _ = fs_call(t, rig, FUSE_FALLOCATE, alpha_id, fa_in[:], 32)
	testing.expect_value(t, err, -LINUX_EOPNOTSUPP)

	// 3. FUSE_SETATTR: truncate to 5 bytes ("Hello") + chmod 0o600 + explicit atime/mtime
	sa_in: [88]u8
	endian.put_u32(sa_in[0:4], .Little, FATTR_SIZE | FATTR_MODE | FATTR_ATIME | FATTR_MTIME | FATTR_FH)
	endian.put_u64(sa_in[8:16], .Little, alpha_fh)
	endian.put_u64(sa_in[16:24], .Little, 5)
	endian.put_u64(sa_in[32:40], .Little, 1700000000)
	endian.put_u64(sa_in[40:48], .Little, 1700000123)
	endian.put_u32(sa_in[68:72], .Little, 0o600)
	err, out, _ = fs_call(t, rig, FUSE_SETATTR, alpha_id, sa_in[:], 256)
	testing.expect_value(t, err, i32(0))
	if len(out) >= 104 {
		sz, _ := endian.get_u64(out[24:32], .Little)
		mt, _ := endian.get_u64(out[48:56], .Little)
		md, _ := endian.get_u32(out[76:80], .Little)
		testing.expect_value(t, sz, u64(5))
		testing.expect_value(t, mt, u64(1700000123))
		testing.expect_value(t, md & 0o777, u32(0o600))
	}

	// 3b. FUSE_ACCESS (R_OK | W_OK) succeeds on rw mount
	acc_in: [8]u8
	endian.put_u32(acc_in[0:4], .Little, 6) // R_OK(4) | W_OK(2)
	err, _, _ = fs_call(t, rig, FUSE_ACCESS, alpha_id, acc_in[:], 32)
	testing.expect_value(t, err, i32(0))

	// RELEASE alpha_fh
	rel_in: [24]u8
	endian.put_u64(rel_in[0:8], .Little, alpha_fh)
	err, _, _ = fs_call(t, rig, FUSE_RELEASE, alpha_id, rel_in[:], 32)
	testing.expect_value(t, err, i32(0))

	// Verify exact bytes on host filesystem
	host_bytes, read_err := os.read_entire_file(fmt.tprintf("%s/alpha.txt", dir), context.allocator)
	defer delete(host_bytes)
	testing.expect(t, read_err == nil, "read host alpha.txt")
	testing.expect_value(t, string(host_bytes), "Hello")

	// 4. FUSE_MKDIR("sub") + create file inside it -> RMDIR fails with -ENOTEMPTY (-39)
	mk_buf: [32]u8
	sub_name := "sub\x00"
	endian.put_u32(mk_buf[0:4], .Little, 0o755)
	copy(mk_buf[8:], transmute([]u8)sub_name)
	err, out, _ = fs_call(t, rig, FUSE_MKDIR, FUSE_ROOT_ID, mk_buf[:8 + len(sub_name)], 256)
	testing.expect_value(t, err, i32(0))
	sub_id, _ := endian.get_u64(out[0:8], .Little)

	// Create child inside sub
	cr_child := "inside.txt\x00"
	for i in 0 ..< len(cr_buf) { cr_buf[i] = 0 }
	endian.put_u32(cr_buf[0:4], .Little, LINUX_O_CREAT | LINUX_O_WRONLY)
	endian.put_u32(cr_buf[4:8], .Little, 0o100644)
	copy(cr_buf[16:], transmute([]u8)cr_child)
	err, out, _ = fs_call(t, rig, FUSE_CREATE, sub_id, cr_buf[:16 + len(cr_child)], 256)
	testing.expect_value(t, err, i32(0))
	if len(out) >= 144 {
		cfh, _ := endian.get_u64(out[128:136], .Little)
		endian.put_u64(rel_in[0:8], .Little, cfh)
		_, _, _ = fs_call(t, rig, FUSE_RELEASE, sub_id, rel_in[:], 32)
	}

	// RMDIR non-empty -> -LINUX_ENOTEMPTY (-39)
	err, _, _ = fs_call(t, rig, FUSE_RMDIR, FUSE_ROOT_ID, transmute([]u8)sub_name, 32)
	testing.expect_value(t, err, -LINUX_ENOTEMPTY)

	// 5. FUSE_RENAME2 with RENAME_NOREPLACE: create beta.txt, rename alpha.txt -> beta.txt fails with -EEXIST, then -> gamma.txt succeeds
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/beta.txt", dir), transmute([]u8)string("B")) == nil, "write beta.txt")
	rn2_buf: [64]u8
	endian.put_u64(rn2_buf[0:8], .Little, FUSE_ROOT_ID)
	endian.put_u32(rn2_buf[8:12], .Little, LINUX_RENAME_NOREPLACE)
	pair1 := "alpha.txt\x00beta.txt\x00"
	copy(rn2_buf[16:], transmute([]u8)pair1)
	err, _, _ = fs_call(t, rig, FUSE_RENAME2, FUSE_ROOT_ID, rn2_buf[:16 + len(pair1)], 32)
	testing.expect_value(t, err, -LINUX_EEXIST)

	pair2 := "alpha.txt\x00gamma.txt\x00"
	copy(rn2_buf[16:], transmute([]u8)pair2)
	err, _, _ = fs_call(t, rig, FUSE_RENAME2, FUSE_ROOT_ID, rn2_buf[:16 + len(pair2)], 32)
	testing.expect_value(t, err, i32(0))
	testing.expect(t, os.is_file(fmt.tprintf("%s/gamma.txt", dir)), "gamma.txt exists after rename2")
	testing.expect(t, !os.is_file(fmt.tprintf("%s/alpha.txt", dir)), "alpha.txt gone after rename2")

	// 5b. FUSE_LINK (hard link gamma.txt -> gamma_hard.txt)
	lnk_buf: [64]u8
	hlink_name := "gamma_hard.txt\x00"
	endian.put_u64(lnk_buf[0:8], .Little, alpha_id)
	copy(lnk_buf[8:], transmute([]u8)hlink_name)
	err, _, _ = fs_call(t, rig, FUSE_LINK, FUSE_ROOT_ID, lnk_buf[:8 + len(hlink_name)], 256)
	testing.expect_value(t, err, i32(0))
	testing.expect(t, os.is_file(fmt.tprintf("%s/gamma_hard.txt", dir)), "hard link created on host")

	// 6. FUSE_SYMLINK & FUSE_READLINK
	sym_body := "mylink\x00gamma.txt\x00"
	err, out, _ = fs_call(t, rig, FUSE_SYMLINK, FUSE_ROOT_ID, transmute([]u8)sym_body, 256)
	testing.expect_value(t, err, i32(0))
	sym_id, _ := endian.get_u64(out[0:8], .Little)
	sym_mode, _ := endian.get_u32(out[100:104], .Little)
	testing.expect_value(t, sym_mode & 0o170000, u32(0o120000)) // S_IFLNK

	err, out, _ = fs_call(t, rig, FUSE_READLINK, sym_id, nil, 256)
	testing.expect_value(t, err, i32(0))
	testing.expect_value(t, string(out), "gamma.txt")

	// 7. FUSE_OPENDIR + paginated FUSE_READDIR (tiny 64-byte buffer forces multiple pages!)
	od_in: [8]u8
	err, out, _ = fs_call(t, rig, FUSE_OPENDIR, FUSE_ROOT_ID, od_in[:], 64)
	testing.expect_value(t, err, i32(0))
	dir_fh, _ := endian.get_u64(out[0:8], .Little)

	found_gamma := false
	found_mylink := false
	found_sub := false
	cookie: u64 = 0
	pages := 0
	for _ in 0 ..< 32 {
		rdir_in: [40]u8
		endian.put_u64(rdir_in[0:8], .Little, dir_fh)
		endian.put_u64(rdir_in[8:16], .Little, cookie)
		endian.put_u32(rdir_in[16:20], .Little, 64) // deliberately tiny to force pagination
		err, out, _ = fs_call(t, rig, FUSE_READDIR, FUSE_ROOT_ID, rdir_in[:], 16 + 64)
		testing.expect_value(t, err, i32(0))
		if len(out) == 0 {
			break
		}
		pages += 1
		pos := 0
		for pos + 24 <= len(out) {
			next_off, _ := endian.get_u64(out[pos + 8 : pos + 16], .Little)
			nlen, _ := endian.get_u32(out[pos + 16 : pos + 20], .Little)
			if pos + 24 + int(nlen) > len(out) {
				break
			}
			ename := string(out[pos + 24 : pos + 24 + int(nlen)])
			if ename == "gamma.txt" { found_gamma = true }
			if ename == "mylink" { found_mylink = true }
			if ename == "sub" { found_sub = true }
			cookie = next_off
			rec_sz := ((24 + int(nlen)) + 7) & ~int(7)
			pos += rec_sz
		}
	}
	testing.expect(t, pages >= 2, "small READDIR buffer must paginate across >= 2 calls")
	testing.expect(t, found_gamma && found_mylink && found_sub, "READDIR found all entries")

	// FUSE_READDIRPLUS from offset 0
	rdirp_in: [40]u8
	endian.put_u64(rdirp_in[0:8], .Little, dir_fh)
	endian.put_u64(rdirp_in[8:16], .Little, 0)
	endian.put_u32(rdirp_in[16:20], .Little, 4096)
	err, out, _ = fs_call(t, rig, FUSE_READDIRPLUS, FUSE_ROOT_ID, rdirp_in[:], 16 + 4096)
	testing.expect_value(t, err, i32(0))
	rp_found_gamma := false
	rp_pos := 0
	for rp_pos + 152 <= len(out) {
		enid, _ := endian.get_u64(out[rp_pos : rp_pos + 8], .Little)
		nlen, _ := endian.get_u32(out[rp_pos + 144 : rp_pos + 148], .Little)
		if rp_pos + 152 + int(nlen) > len(out) {
			break
		}
		ename := string(out[rp_pos + 152 : rp_pos + 152 + int(nlen)])
		if ename == "." || ename == ".." {
			testing.expect_value(t, enid, u64(0))
		} else if ename == "gamma.txt" {
			testing.expect(t, enid > FUSE_ROOT_ID, "READDIRPLUS populates nodeid for real entries")
			rp_found_gamma = true
		}
		rp_pos += ((152 + int(nlen)) + 7) & ~int(7)
	}
	testing.expect(t, rp_found_gamma, "READDIRPLUS found gamma.txt with valid entry_out")

	// RELEASEDIR
	endian.put_u64(rel_in[0:8], .Little, dir_fh)
	err, _, _ = fs_call(t, rig, FUSE_RELEASEDIR, FUSE_ROOT_ID, rel_in[:], 32)
	testing.expect_value(t, err, i32(0))

	// 8. FUSE_STATFS
	err, out, _ = fs_call(t, rig, FUSE_STATFS, FUSE_ROOT_ID, nil, 128)
	testing.expect_value(t, err, i32(0))
	testing.expect_value(t, len(out), 80)
	if len(out) >= 80 {
		bsize, _ := endian.get_u32(out[40:44], .Little)
		namelen, _ := endian.get_u32(out[44:48], .Little)
		testing.expect(t, bsize > 0, "statfs bsize > 0")
		testing.expect(t, namelen >= 255, "statfs namelen >= 255")
	}

	// 9. UNLINK inside.txt + RMDIR sub succeeds
	err, _, _ = fs_call(t, rig, FUSE_UNLINK, sub_id, transmute([]u8)cr_child, 32)
	testing.expect_value(t, err, i32(0))
	err, _, _ = fs_call(t, rig, FUSE_RMDIR, FUSE_ROOT_ID, transmute([]u8)sub_name, 32)
	testing.expect_value(t, err, i32(0))
	testing.expect(t, !os.is_dir(fmt.tprintf("%s/sub", dir)), "sub removed")

	// 10. Optional unimplemented opcodes (GETXATTR / LISTXATTR) return -ENOSYS (-38)
	gx_in: [16]u8
	err, _, _ = fs_call(t, rig, FUSE_GETXATTR, FUSE_ROOT_ID, gx_in[:], 32)
	testing.expect_value(t, err, -LINUX_ENOSYS)
	err, _, _ = fs_call(t, rig, FUSE_LISTXATTR, FUSE_ROOT_ID, gx_in[:], 32)
	testing.expect_value(t, err, -LINUX_ENOSYS)

	// 11. FUSE_DESTROY succeeds
	err, _, _ = fs_call(t, rig, FUSE_DESTROY, 0, nil, 32)
	testing.expect_value(t, err, i32(0))
}

@(test)
test_virtio_fs_linux_arm64_errno_and_open_flags_mapping :: proc(t: ^testing.T) {
	testing.expect_value(t, darwin_errno_to_linux(.ENOTEMPTY), LINUX_ENOTEMPTY)
	testing.expect_value(t, darwin_errno_to_linux(.EROFS), LINUX_EROFS)
	testing.expect_value(t, darwin_errno_to_linux(.ENOSYS), LINUX_ENOSYS)
	testing.expect_value(t, darwin_errno_to_linux(.ENOENT), LINUX_ENOENT)
	testing.expect_value(t, darwin_errno_to_linux(.EEXIST), LINUX_EEXIST)
	testing.expect_value(t, darwin_errno_to_linux(.EOPNOTSUPP), LINUX_EOPNOTSUPP)
	testing.expect_value(t, darwin_errno_to_linux(.ENAMETOOLONG), LINUX_ENAMETOOLONG)
	testing.expect_value(t, darwin_errno_to_linux(.ELOOP), LINUX_ELOOP)
	testing.expect_value(t, darwin_errno_to_linux(.ENODATA), LINUX_ENODATA)
	testing.expect_value(t, darwin_errno_to_linux(.EAGAIN), LINUX_EAGAIN)

	f := linux_open_flags_to_darwin(LINUX_O_RDWR | LINUX_O_CREAT | LINUX_O_TRUNC | LINUX_O_APPEND | LINUX_O_EXCL)
	testing.expect(t, .RDWR in f && .CREAT in f && .TRUNC in f && .APPEND in f && .EXCL in f, "mapped RDWR|CREAT|TRUNC|APPEND|EXCL")

	fd := linux_open_flags_to_darwin(LINUX_O_RDONLY | LINUX_O_DIRECTORY | LINUX_O_NOFOLLOW)
	testing.expect(t, .DIRECTORY in fd && .NOFOLLOW in fd && !(.WRONLY in fd) && !(.RDWR in fd), "mapped aarch64 DIRECTORY|NOFOLLOW")
}

@(test)
test_virtio_fs_security_ro_containment_and_oob_gpa :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("sec")
	defer os.remove_all(dir)

	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/data.txt", dir), transmute([]u8)string("readonly-ok")) == nil, "write data.txt")
	escape_c := fmt.ctprintf("%s/escape", dir)
	_ = posix.symlink("/etc/passwd", escape_c)

	rig := new(FS_Test_Rig)
	defer free(rig)
	ok := fs_rig_init(t, rig, dir, "rotag", true)
	testing.expect(t, ok, "fs_rig_init read_only=true")
	if !ok {
		return
	}
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	// 1. Path escape names rejected with -EINVAL (-22)
	bad_names := [?]string{"..\x00", ".\x00", "\x00", "a/b\x00", "../etc\x00"}
	for bn in bad_names {
		err, _, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)bn, 256)
		testing.expect_value(t, err, -LINUX_EINVAL)
	}

	// 2. Host symlink pointing to /etc/passwd is surfaced as S_IFLNK and CANNOT be opened
	esc_name := "escape\x00"
	err, out, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)esc_name, 256)
	testing.expect_value(t, err, i32(0))
	if len(out) >= 128 {
		esc_id, _ := endian.get_u64(out[0:8], .Little)
		esc_mode, _ := endian.get_u32(out[100:104], .Little)
		testing.expect_value(t, esc_mode & 0o170000, u32(0o120000))

		err, rl_out, _ := fs_call(t, rig, FUSE_READLINK, esc_id, nil, 256)
		testing.expect_value(t, err, i32(0))
		testing.expect_value(t, string(rl_out), "/etc/passwd")

		op_in: [8]u8
		endian.put_u32(op_in[0:4], .Little, LINUX_O_RDONLY)
		err, _, _ = fs_call(t, rig, FUSE_OPEN, esc_id, op_in[:], 64)
		testing.expect_value(t, err, -LINUX_ELOOP)
	}

	// 3. Read-only mount allows reading existing file
	data_name := "data.txt\x00"
	err, out, _ = fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)data_name, 256)
	testing.expect_value(t, err, i32(0))
	data_id, _ := endian.get_u64(out[0:8], .Little)

	op_ro: [8]u8
	endian.put_u32(op_ro[0:4], .Little, LINUX_O_RDONLY)
	err, out, _ = fs_call(t, rig, FUSE_OPEN, data_id, op_ro[:], 64)
	testing.expect_value(t, err, i32(0))
	ro_fh, _ := endian.get_u64(out[0:8], .Little)

	// 4. Read-only mount rejects EVERY mutating operation with -EROFS (-30)
	op_wr: [8]u8
	endian.put_u32(op_wr[0:4], .Little, LINUX_O_WRONLY)
	err, _, _ = fs_call(t, rig, FUSE_OPEN, data_id, op_wr[:], 64)
	testing.expect_value(t, err, -LINUX_EROFS)

	endian.put_u32(op_wr[0:4], .Little, LINUX_O_RDONLY | LINUX_O_TRUNC)
	err, _, _ = fs_call(t, rig, FUSE_OPEN, data_id, op_wr[:], 64)
	testing.expect_value(t, err, -LINUX_EROFS)

	wr_in: [48]u8
	endian.put_u64(wr_in[0:8], .Little, ro_fh)
	endian.put_u32(wr_in[16:20], .Little, 4)
	err, _, _ = fs_call(t, rig, FUSE_WRITE, data_id, wr_in[:], 64)
	testing.expect_value(t, err, -LINUX_EROFS)

	cr_in: [32]u8
	copy(cr_in[16:], transmute([]u8)string("new.txt\x00"))
	err, _, _ = fs_call(t, rig, FUSE_CREATE, FUSE_ROOT_ID, cr_in[:24], 256)
	testing.expect_value(t, err, -LINUX_EROFS)

	mk_in: [16]u8
	copy(mk_in[8:], transmute([]u8)string("newd\x00"))
	err, _, _ = fs_call(t, rig, FUSE_MKDIR, FUSE_ROOT_ID, mk_in[:13], 256)
	testing.expect_value(t, err, -LINUX_EROFS)

	err, _, _ = fs_call(t, rig, FUSE_UNLINK, FUSE_ROOT_ID, transmute([]u8)data_name, 32)
	testing.expect_value(t, err, -LINUX_EROFS)

	err, _, _ = fs_call(t, rig, FUSE_RMDIR, FUSE_ROOT_ID, transmute([]u8)string("sub\x00"), 32)
	testing.expect_value(t, err, -LINUX_EROFS)

	rn_in: [32]u8
	endian.put_u64(rn_in[0:8], .Little, FUSE_ROOT_ID)
	copy(rn_in[8:], transmute([]u8)string("data.txt\x00x\x00"))
	err, _, _ = fs_call(t, rig, FUSE_RENAME, FUSE_ROOT_ID, rn_in[:19], 32)
	testing.expect_value(t, err, -LINUX_EROFS)

	err, _, _ = fs_call(t, rig, FUSE_SYMLINK, FUSE_ROOT_ID, transmute([]u8)string("l\x00t\x00"), 256)
	testing.expect_value(t, err, -LINUX_EROFS)

	sa_in: [88]u8
	endian.put_u32(sa_in[0:4], .Little, FATTR_SIZE)
	err, _, _ = fs_call(t, rig, FUSE_SETATTR, data_id, sa_in[:], 256)
	testing.expect_value(t, err, -LINUX_EROFS)

	fa_in: [32]u8
	endian.put_u64(fa_in[0:8], .Little, ro_fh)
	err, _, _ = fs_call(t, rig, FUSE_FALLOCATE, data_id, fa_in[:], 32)
	testing.expect_value(t, err, -LINUX_EROFS)

	acc_w: [8]u8
	endian.put_u32(acc_w[0:4], .Little, 2) // W_OK
	err, _, _ = fs_call(t, rig, FUSE_ACCESS, data_id, acc_w[:], 32)
	testing.expect_value(t, err, -LINUX_EROFS)

	// 5. Out-of-bounds GPA descriptor fails safely without panicking
	put_desc(rig.ram, FS_REQ_DESC, 0, FS_TEST_GPA_BASE + u64(FS_TEST_RAM_SIZE) + 0x1000, 64, 0, 0)
	slot := rig.req_avail
	rig.req_avail += 1
	put_avail(rig.ram, FS_REQ_AVAIL, rig.qsize, slot, 0, rig.req_avail)
	_ = fs_handle_kick(&rig.dev, FS_QUEUE_REQUEST, rig.gmem)
	testing.expect(t, rig.dev.stats.errors >= 1, "OOB GPA must increment stats.errors safely")
}

@(test)
test_virtio_fs_batched_requests_coalesce_single_irq :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("batch")
	defer os.remove_all(dir)

	rig := new(FS_Test_Rig)
	defer free(rig)
	ok := fs_rig_init(t, rig, dir)
	testing.expect(t, ok, "fs_rig_init batch")
	if !ok {
		return
	}
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	// Clear prior IRQ and ACK interrupt status
	_, _ = mmio_write(&rig.dev.transport, MMIO_INTERRUPT_ACK, u64(IRQ_USED_BUFFER), 4)
	irqs_before := rig.dev.stats.irqs
	// Arm EVENT_IDX used_event at the next used index (1) as the Linux virtio driver does.
	used_event_off := FS_REQ_AVAIL + 4 + int(rig.qsize) * 2
	endian.put_u16(rig.ram[used_event_off : used_event_off + 2], .Little, rig.dev.transport.queues[FS_QUEUE_REQUEST].last_used_idx)

	// Enqueue 3 FUSE_STATFS requests before a single QueueNotify kick
	for i in u16(0) ..< 3 {
		in_off := FS_IN_BUF + int(i) * 128
		out_off := FS_OUT_BUF + int(i) * 256
		uniq := rig.next_uniq
		rig.next_uniq += 1
		fs_put_in_hdr(rig.ram[in_off : in_off + 40], 40, FUSE_STATFS, uniq, FUSE_ROOT_ID)
		d0 := i * 2
		d1 := i * 2 + 1
		put_desc(rig.ram, FS_REQ_DESC, d0, FS_TEST_GPA_BASE + u64(in_off), 40, VRING_DESC_F_NEXT, d1)
		put_desc(rig.ram, FS_REQ_DESC, d1, FS_TEST_GPA_BASE + u64(out_off), 128, VRING_DESC_F_WRITE, 0)
		slot := rig.req_avail
		rig.req_avail += 1
		put_avail(rig.ram, FS_REQ_AVAIL, rig.qsize, slot, d0, rig.req_avail)
	}

	processed := fs_handle_kick(&rig.dev, FS_QUEUE_REQUEST, rig.gmem)
	testing.expect_value(t, processed, 3)
	testing.expect_value(t, rig.dev.stats.irqs, irqs_before + 1)

	for i in u16(0) ..< 3 {
		out_off := FS_OUT_BUF + int(i) * 256
		out_err, _ := endian.get_i32(rig.ram[out_off + 4 : out_off + 8], .Little)
		out_len, _ := endian.get_u32(rig.ram[out_off : out_off + 4], .Little)
		testing.expect_value(t, out_err, i32(0))
		testing.expect_value(t, out_len, u32(FUSE_OUT_HEADER_SIZE + FUSE_STATFS_OUT_SIZE))
	}
}

@(test)
test_virtio_fs_high_inode_capacity_and_forget_reclamation :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("high_inodes")
	defer os.remove_all(dir)

	// Create 2,200 host files (well above the legacy 1,024 cap) to verify high-capacity
	// flat #soa + O(1) hash tables and FUSE_FORGET / FUSE_BATCH_FORGET reclamation.
	FILE_COUNT :: 2200
	for i in 0 ..< FILE_COUNT {
		p := fmt.aprintf("%s/f_%04d.txt", dir, i)
		werr := os.write_entire_file(p, transmute([]u8)string("x"))
		delete(p)
		testing.expect(t, werr == nil, "create host file for high-inode test")
		if werr != nil {
			return
		}
	}

	rig := new(FS_Test_Rig)
	defer free(rig)
	ok := fs_rig_init(t, rig, dir)
	testing.expect(t, ok, "fs_rig_init high_inodes")
	if !ok {
		return
	}
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	nids := make([]u64, FILE_COUNT)
	defer delete(nids)

	for i in 0 ..< FILE_COUNT {
		name := fmt.aprintf("f_%04d.txt\x00", i)
		err, body, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)name, 256)
		delete(name)
		testing.expect_value(t, err, i32(0))
		if err != 0 {
			return
		}
		nid, _ := endian.get_u64(body[0:8], .Little)
		nids[i] = nid
	}
	testing.expect_value(t, fs_active_inodes(&rig.dev), FILE_COUNT + 1)

	// Forget first 200 individually via FUSE_FORGET on hiprio queue.
	for i in 0 ..< 200 {
		fg: [8]u8
		endian.put_u64(fg[0:8], .Little, 1)
		_, _, _ = fs_call(t, rig, FUSE_FORGET, nids[i], fg[:], 0, FS_QUEUE_HIPRIO)
	}
	testing.expect_value(t, fs_active_inodes(&rig.dev), FILE_COUNT - 200 + 1)

	// Batch-forget the remaining 2,000 in chunks of 100 via FUSE_BATCH_FORGET.
	batch_buf: [8 + 100 * 16]u8
	idx := 200
	for idx < FILE_COUNT {
		cnt := min(100, FILE_COUNT - idx)
		endian.put_u32(batch_buf[0:4], .Little, u32(cnt))
		endian.put_u32(batch_buf[4:8], .Little, 0)
		for k in 0 ..< cnt {
			off := 8 + k * 16
			endian.put_u64(batch_buf[off : off + 8], .Little, nids[idx + k])
			endian.put_u64(batch_buf[off + 8 : off + 16], .Little, 1)
		}
		_, _, _ = fs_call(t, rig, FUSE_BATCH_FORGET, 0, batch_buf[:8 + cnt * 16], 0, FS_QUEUE_HIPRIO)
		idx += cnt
	}
	testing.expect_value(t, fs_active_inodes(&rig.dev), 1)

	// Re-lookup after full forget must cleanly reuse freed slots with zero hash corruption.
	for i in 0 ..< 50 {
		name := fmt.aprintf("f_%04d.txt\x00", i)
		err, _, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)name, 256)
		delete(name)
		testing.expect_value(t, err, i32(0))
	}
	testing.expect_value(t, fs_active_inodes(&rig.dev), 51)
}

@(test)
test_virtio_fs_high_handle_capacity_and_release :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("high_handles")
	defer os.remove_all(dir)

	fpath := fmt.aprintf("%s/shared.txt", dir)
	defer delete(fpath)
	testing.expect(t, os.write_entire_file(fpath, transmute([]u8)string("hello")) == nil, "write shared.txt")

	rig := new(FS_Test_Rig)
	defer free(rig)
	ok := fs_rig_init(t, rig, dir)
	testing.expect(t, ok, "fs_rig_init high_handles")
	if !ok {
		return
	}
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	err, body, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("shared.txt\x00"), 256)
	testing.expect_value(t, err, i32(0))
	nid, _ := endian.get_u64(body[0:8], .Little)

	// Open 400 simultaneous handles (exceeding the legacy 256 cap).
	HANDLE_COUNT :: 400
	fhs := make([]u64, HANDLE_COUNT)
	defer delete(fhs)

	open_in: [8]u8
	endian.put_u32(open_in[0:4], .Little, LINUX_O_RDONLY)
	for i in 0 ..< HANDLE_COUNT {
		oerr, obody, _ := fs_call(t, rig, FUSE_OPEN, nid, open_in[:], 64)
		testing.expect_value(t, oerr, i32(0))
		if oerr != 0 {
			return
		}
		fhs[i], _ = endian.get_u64(obody[0:8], .Little)
	}
	testing.expect_value(t, fs_active_handles(&rig.dev), HANDLE_COUNT)

	// Release all 400 handles and confirm complete reclamation.
	for fh in fhs {
		rel_in: [24]u8
		endian.put_u64(rel_in[0:8], .Little, fh)
		rerr, _, _ := fs_call(t, rig, FUSE_RELEASE, nid, rel_in[:], 32)
		testing.expect_value(t, rerr, i32(0))
	}
	testing.expect_value(t, fs_active_handles(&rig.dev), 0)
}

@(private)
fs_rig_init_file :: proc(t: ^testing.T, rig: ^FS_Test_Rig, host_file: string, tag := "dokar0", read_only := false) -> bool {
	rig^ = FS_Test_Rig{
		ram       = make([]u8, FS_TEST_RAM_SIZE),
		qsize     = 16,
		next_uniq = 1,
	}
	rig.gmem = Guest_Mem{ptr = raw_data(rig.ram), gpa_base = FS_TEST_GPA_BASE, size = u64(len(rig.ram))}
	if !fs_init_file(&rig.dev, host_file, tag, read_only, test_on_irq, &rig.irq_log) {
		delete(rig.ram)
		rig.ram = nil
		return false
	}

	tr := &rig.dev.transport
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER), 4)
	feats := VIRTIO_F_VERSION_1 | VIRTIO_RING_F_EVENT_IDX | VIRTIO_RING_F_INDIRECT_DESC
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 0, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, feats & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 1, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, (feats >> 32) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK), 4)

	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, FS_QUEUE_HIPRIO, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(rig.qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (FS_TEST_GPA_BASE + FS_HP_DESC) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (FS_TEST_GPA_BASE + FS_HP_DESC) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (FS_TEST_GPA_BASE + FS_HP_AVAIL) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (FS_TEST_GPA_BASE + FS_HP_AVAIL) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (FS_TEST_GPA_BASE + FS_HP_USED) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (FS_TEST_GPA_BASE + FS_HP_USED) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)

	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, FS_QUEUE_REQUEST, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(rig.qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (FS_TEST_GPA_BASE + FS_REQ_DESC) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (FS_TEST_GPA_BASE + FS_REQ_DESC) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (FS_TEST_GPA_BASE + FS_REQ_AVAIL) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (FS_TEST_GPA_BASE + FS_REQ_AVAIL) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (FS_TEST_GPA_BASE + FS_REQ_USED) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (FS_TEST_GPA_BASE + FS_REQ_USED) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)

	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4)
	_ = t
	return true
}

@(test)
test_virtio_fs_single_file_rw_ro_and_sibling_isolation :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("single_file")
	defer os.remove_all(dir)

	conf_path := fmt.aprintf("%s/nginx.conf", dir)
	defer delete(conf_path)
	sibling_path := fmt.aprintf("%s/secret.env", dir)
	defer delete(sibling_path)
	testing.expect(t, os.write_entire_file(conf_path, transmute([]u8)string("worker 1;\n")) == nil, "write nginx.conf")
	testing.expect(t, os.write_entire_file(sibling_path, transmute([]u8)string("SECRET=123\n")) == nil, "write sibling secret")

	// Rejects directory path in fs_init_file.
	bad_dev := new(FS_Device)
	defer free(bad_dev)
	testing.expect(t, !fs_init_file(bad_dev, dir, "dokar0", false), "fs_init_file must reject directories")

	// 1. Read-write single-file mount
	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init_file(t, rig, conf_path, "dokar0", false), "fs_rig_init_file rw")
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	// Root getattr returns synthetic directory mode 0555.
	ga_in: [16]u8
	err, ga_body, _ := fs_call(t, rig, FUSE_GETATTR, FUSE_ROOT_ID, ga_in[:], 256)
	testing.expect_value(t, err, i32(0))
	root_mode, _ := endian.get_u32(ga_body[16 + 60 : 16 + 64], .Little)
	testing.expect_value(t, root_mode, u32(0o040555))

	// Sibling file lookup MUST return -ENOENT (no host parent leak).
	err, _, _ = fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("secret.env\x00"), 256)
	testing.expect_value(t, err, -LINUX_ENOENT)
	err, _, _ = fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("nginx.conf\x00"), 256)
	testing.expect_value(t, err, -LINUX_ENOENT)

	// Directory mutations on synthetic root MUST return -EROFS.
	mk_in: [16]u8
	copy(mk_in[8:], transmute([]u8)string("sub\x00"))
	err, _, _ = fs_call(t, rig, FUSE_MKDIR, FUSE_ROOT_ID, mk_in[:12], 256)
	testing.expect_value(t, err, -LINUX_EROFS)
	err, _, _ = fs_call(t, rig, FUSE_UNLINK, FUSE_ROOT_ID, transmute([]u8)string("file\x00"), 32)
	testing.expect_value(t, err, -LINUX_EROFS)

	// LOOKUP("file") succeeds and OPEN + READ returns host content.
	e_lk, ent_body, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("file\x00"), 256)
	testing.expect_value(t, e_lk, i32(0))
	file_nid, _ := endian.get_u64(ent_body[0:8], .Little)

	open_rw: [8]u8
	endian.put_u32(open_rw[0:4], .Little, LINUX_O_RDWR)
	e_op, open_body, _ := fs_call(t, rig, FUSE_OPEN, file_nid, open_rw[:], 64)
	testing.expect_value(t, e_op, i32(0))
	fh, _ := endian.get_u64(open_body[0:8], .Little)

	rd_in: [40]u8
	endian.put_u64(rd_in[0:8], .Little, fh)
	endian.put_u64(rd_in[8:16], .Little, 0)
	endian.put_u32(rd_in[16:20], .Little, 64)
	e_rd, rd_body, _ := fs_call(t, rig, FUSE_READ, file_nid, rd_in[:], 128)
	testing.expect_value(t, e_rd, i32(0))
	testing.expect_value(t, string(rd_body), "worker 1;\n")

	// WRITE + FATTR_SIZE truncate on rw single-file persists to host file.
	new_content := "worker 4;\n"
	wr_in: [40 + 16]u8
	endian.put_u64(wr_in[0:8], .Little, fh)
	endian.put_u64(wr_in[8:16], .Little, 0)
	endian.put_u32(wr_in[16:20], .Little, u32(len(new_content)))
	copy(wr_in[40:], transmute([]u8)new_content)
	err, _, _ = fs_call(t, rig, FUSE_WRITE, file_nid, wr_in[:40 + len(new_content)], 64)
	testing.expect_value(t, err, i32(0))

	host_bytes, rerr := os.read_entire_file(conf_path, context.allocator)
	testing.expect(t, rerr == nil, "read updated host file")
	defer delete(host_bytes)
	testing.expect_value(t, string(host_bytes), "worker 4;\n")

	// 2. Read-only single-file mount rejects writes with -EROFS.
	ro_rig := new(FS_Test_Rig)
	defer free(ro_rig)
	testing.expect(t, fs_rig_init_file(t, ro_rig, conf_path, "dokar1", true), "fs_rig_init_file ro")
	defer fs_rig_destroy(ro_rig)
	_, _, _, _ = fs_do_init(t, ro_rig)

	e_ro_lk, ro_ent, _ := fs_call(t, ro_rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("file\x00"), 256)
	testing.expect_value(t, e_ro_lk, i32(0))
	ro_nid, _ := endian.get_u64(ro_ent[0:8], .Little)

	err, _, _ = fs_call(t, ro_rig, FUSE_OPEN, ro_nid, open_rw[:], 64)
	testing.expect_value(t, err, -LINUX_EROFS)

	open_ro: [8]u8
	endian.put_u32(open_ro[0:4], .Little, LINUX_O_RDONLY)
	e_ro_op, ro_open_body, _ := fs_call(t, ro_rig, FUSE_OPEN, ro_nid, open_ro[:], 64)
	testing.expect_value(t, e_ro_op, i32(0))
	ro_fh, _ := endian.get_u64(ro_open_body[0:8], .Little)
	endian.put_u64(rd_in[0:8], .Little, ro_fh)
	e_ro_rd, ro_rd, _ := fs_call(t, ro_rig, FUSE_READ, ro_nid, rd_in[:], 128)
	testing.expect_value(t, e_ro_rd, i32(0))
	testing.expect_value(t, string(ro_rd), "worker 4;\n")
}

@(test)
test_virtio_fs_virtual_ugid_persistence_and_dynamic_inode_growth :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("ugid_grow")
	defer os.remove_all(dir)

	// 1. Virtual guest UID/GID remaps host owner -> 0:0, persists chown via xattr across restart.
	{
		rig := new(FS_Test_Rig)
		defer free(rig)
		testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init ugid 1")
		defer fs_rig_destroy(rig)
		_, _, _, _ = fs_do_init(t, rig)

		// Root dir starts remapped to 0:0 (guest root).
		ga_in: [16]u8
		gerr, gbody, _ := fs_call(t, rig, FUSE_GETATTR, FUSE_ROOT_ID, ga_in[:], 256)
		testing.expect_value(t, gerr, i32(0))
		root_uid, _ := endian.get_u32(gbody[16 + 68 : 16 + 72], .Little)
		root_gid, _ := endian.get_u32(gbody[16 + 72 : 16 + 76], .Little)
		testing.expect_value(t, root_uid, u32(0))
		testing.expect_value(t, root_gid, u32(0))

		// Chown root dir to 10001:10001 (e.g. rustfs) via FUSE_SETATTR.
		sa_in: [88]u8
		endian.put_u32(sa_in[0:4], .Little, FATTR_UID | FATTR_GID)
		endian.put_u32(sa_in[76:80], .Little, 10001)
		endian.put_u32(sa_in[80:84], .Little, 10001)
		serr, sbody, _ := fs_call(t, rig, FUSE_SETATTR, FUSE_ROOT_ID, sa_in[:], 256)
		testing.expect_value(t, serr, i32(0))
		new_uid, _ := endian.get_u32(sbody[16 + 68 : 16 + 72], .Little)
		new_gid, _ := endian.get_u32(sbody[16 + 72 : 16 + 76], .Little)
		testing.expect_value(t, new_uid, u32(10001))
		testing.expect_value(t, new_gid, u32(10001))
	}

	// Re-mount same host directory and verify 10001:10001 persisted via xattr.
	{
		rig := new(FS_Test_Rig)
		defer free(rig)
		testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init ugid 2")
		defer fs_rig_destroy(rig)
		_, _, _, _ = fs_do_init(t, rig)

		ga_in: [16]u8
		gerr, gbody, _ := fs_call(t, rig, FUSE_GETATTR, FUSE_ROOT_ID, ga_in[:], 256)
		testing.expect_value(t, gerr, i32(0))
		persisted_uid, _ := endian.get_u32(gbody[16 + 68 : 16 + 72], .Little)
		persisted_gid, _ := endian.get_u32(gbody[16 + 72 : 16 + 76], .Little)
		testing.expect_value(t, persisted_uid, u32(10001))
		testing.expect_value(t, persisted_gid, u32(10001))
	}

	// 2. Dynamic inode table growth: start with tiny cap=8 and look up 40 files without ENOMEM.
	grow_dir := fs_make_tmp_dir("inode_grow")
	defer os.remove_all(grow_dir)
	for i in 0 ..< 40 {
		p := fmt.aprintf("%s/g_%02d.txt", grow_dir, i)
		werr := os.write_entire_file(p, transmute([]u8)string("hi"))
		delete(p)
		testing.expect(t, werr == nil, "write grow file")
	}

	dev: FS_Device
	testing.expect(t, fs_init(&dev, grow_dir, "grow", false, nil, nil, 8, 16), "fs_init small cap=8")
	defer fs_destroy(&dev)
	testing.expect_value(t, len(dev.inodes), 8)

	for i in 0 ..< 40 {
		name := fmt.aprintf("g_%02d.txt", i)
		slot, _, lerr := fs_lookup_child(&dev, 0, transmute([]u8)name, true)
		delete(name)
		testing.expect_value(t, lerr, i32(0))
		testing.expect(t, slot > 0, "valid grown inode slot")
	}
	testing.expect_value(t, fs_active_inodes(&dev), 41)
	testing.expect(t, len(dev.inodes) >= 64, "inode table grew dynamically past initial cap")
}

@(test)
test_virtio_fs_multiqueue_config_and_linear_large_readdirplus :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("mq_readdir")
	defer os.remove_all(dir)

	// Create 120 files to force multi-chunk READDIRPLUS pagination (verifying O(N) pending-entry cache).
	FILE_COUNT :: 120
	for i in 0 ..< FILE_COUNT {
		p := fmt.aprintf("%s/item_%03d.txt", dir, i)
		body := fmt.aprintf("payload-%03d", i)
		werr := os.write_entire_file(p, transmute([]u8)body)
		delete(p)
		delete(body)
		testing.expect(t, werr == nil, "write readdir test file")
	}

	// 1. Verify multi-queue config space & per-queue readiness (4 request queues + 1 hiprio = 5 queues).
	mq_dev := new(FS_Device)
	defer free(mq_dev)
	testing.expect(t, fs_init(mq_dev, dir, "dokar_mq", false, nil, nil, MAX_FS_INODES, MAX_FS_HANDLES, 4), "fs_init 4 req queues")
	defer fs_destroy(mq_dev)
	testing.expect_value(t, mmio_read(&mq_dev.transport, MMIO_CONFIG_SPACE + 36, 4), u64(4))
	testing.expect_value(t, mq_dev.transport.num_queues, u32(5))
	testing.expect_value(t, len(mq_dev.q_states), 5)
	for qi in u64(0) ..< 5 {
		_, _ = mmio_write(&mq_dev.transport, MMIO_QUEUE_SEL, qi, 4)
		testing.expect_value(t, mmio_read(&mq_dev.transport, MMIO_QUEUE_NUM_MAX, 4), u64(FS_QUEUE_SIZE))
	}
	_, _ = mmio_write(&mq_dev.transport, MMIO_QUEUE_SEL, 5, 4)
	testing.expect_value(t, mmio_read(&mq_dev.transport, MMIO_QUEUE_NUM_MAX, 4), u64(0))

	// 2. Paginate all 120 files + "." + ".." through READDIRPLUS in small 2048-byte chunks
	//    and verify every entry is seen exactly once with zero duplicates and zero drops.
	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	rig.dev.cache_mode = true

	init_in: [16]u8
	endian.put_u32(init_in[0:4], .Little, FUSE_KERNEL_VERSION)
	endian.put_u32(init_in[4:8], .Little, FUSE_KERNEL_MINOR_VERSION)
	endian.put_u32(init_in[8:12], .Little, 128 * 1024)
	endian.put_u32(init_in[12:16], .Little, FUSE_DO_READDIRPLUS | FUSE_READDIRPLUS_AUTO)
	err_i, _, _ := fs_call(t, rig, FUSE_INIT, 0, init_in[:], 128)
	testing.expect_value(t, err_i, i32(0))

	opendir_in: [8]u8
	err_od, od_out, _ := fs_call(t, rig, FUSE_OPENDIR, FUSE_ROOT_ID, opendir_in[:], 64)
	testing.expect_value(t, err_od, i32(0))
	dir_fh, _ := endian.get_u64(od_out[0:8], .Little)

	seen := make(map[string]int, FILE_COUNT + 4)
	defer {
		for k in seen { delete(k) }
		delete(seen)
	}
	cookie: u64 = 0
	chunks := 0
	for {
		rd_in: [40]u8
		endian.put_u64(rd_in[0:8], .Little, dir_fh)
		endian.put_u64(rd_in[8:16], .Little, cookie)
		endian.put_u32(rd_in[16:20], .Little, 2048)
		err_r, rd_out, _ := fs_call(t, rig, FUSE_READDIRPLUS, FUSE_ROOT_ID, rd_in[:], 2048)
		testing.expect_value(t, err_r, i32(0))
		if len(rd_out) == 0 {
			break
		}
		chunks += 1
		pos := 0
		for pos + FUSE_DIRENTPLUS_HDR <= len(rd_out) {
			doff := pos + FUSE_ENTRY_OUT_SIZE
			next_off, _ := endian.get_u64(rd_out[doff + 8 : doff + 16], .Little)
			nlen, _ := endian.get_u32(rd_out[doff + 16 : doff + 20], .Little)
			name_str := string(rd_out[doff + 24 : doff + 24 + int(nlen)])
			if _, exists := seen[name_str]; !exists {
				seen[strings.clone(name_str)] = 1
			} else {
				seen[name_str] += 1
			}
			cookie = next_off
			pos += ((FUSE_DIRENTPLUS_HDR + int(nlen)) + 7) & ~int(7)
		}
	}
	testing.expect(t, chunks >= 5, "small chunk size must paginate across multiple READDIRPLUS calls")
	testing.expect_value(t, len(seen), FILE_COUNT + 2)
	for name, cnt in seen {
		testing.expect_value(t, cnt, 1)
		_ = name
	}

	// Rewind to offset 0 and verify first chunk still returns entries cleanly after EOF.
	rd_rewind: [40]u8
	endian.put_u64(rd_rewind[0:8], .Little, dir_fh)
	endian.put_u64(rd_rewind[8:16], .Little, 0)
	endian.put_u32(rd_rewind[16:20], .Little, 2048)
	err_rw, rw_out, _ := fs_call(t, rig, FUSE_READDIRPLUS, FUSE_ROOT_ID, rd_rewind[:], 2048)
	testing.expect_value(t, err_rw, i32(0))
	testing.expect(t, len(rw_out) > 0, "rewind to offset 0 must return directory entries")

	rel_in: [24]u8
	endian.put_u64(rel_in[0:8], .Little, dir_fh)
	err_rel, _, _ := fs_call(t, rig, FUSE_RELEASEDIR, FUSE_ROOT_ID, rel_in[:], 64)
	testing.expect_value(t, err_rel, i32(0))
	testing.expect_value(t, fs_active_handles(&rig.dev), 0)
}

@(test)
test_virtio_fs_concurrent_multiqueue_lookup_open_read_release :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("mq_conc")
	defer os.remove_all(dir)

	N_FILES :: 32
	for i in 0 ..< N_FILES {
		p := fmt.aprintf("%s/f_%02d.bin", dir, i)
		buf := make([]u8, 4096)
		for j in 0 ..< len(buf) {
			buf[j] = u8((i * 17 + j) & 0xFF)
		}
		werr := os.write_entire_file(p, buf)
		delete(buf)
		delete(p)
		testing.expect(t, werr == nil, "write concurrent test file")
	}

	dev := new(FS_Device)
	defer free(dev)
	testing.expect(t, fs_init(dev, dir, "dokar_conc", false, nil, nil, 64, 256, 4), "fs_init 4 queues")
	defer fs_destroy(dev)
	dev.cache_mode = true

	Worker_Ctx :: struct {
		dev:    ^FS_Device,
		q_idx:  int,
		ok:     bool,
	}
	worker_proc :: proc(th: ^thread.Thread) {
		ctx := (^Worker_Ctx)(th.data)
		qs := &ctx.dev.q_states[ctx.q_idx]
		for iter in 0 ..< 4 {
			for i in 0 ..< N_FILES {
				name_buf: [32]u8
				name_s := fmt.bprintf(name_buf[:], "f_%02d.bin", i)
				body_buf: [40]u8
				copy(body_buf[:len(name_s)], transmute([]u8)name_s)
				body_buf[len(name_s)] = 0
				rlen, lerr := fs_handle_lookup(ctx.dev, qs, FUSE_ROOT_ID, body_buf[:len(name_s) + 1])
				if lerr != 0 || rlen != FUSE_ENTRY_OUT_SIZE {
					return
				}
				nid, _ := endian.get_u64(qs.resp_buf[0:8], .Little)
				open_in: [8]u8
				endian.put_u32(open_in[0:4], .Little, LINUX_O_RDONLY)
				olen, oerr := fs_handle_open(ctx.dev, qs, nid, open_in[:])
				if oerr != 0 || olen != FUSE_OPEN_OUT_SIZE {
					return
				}
				fh, _ := endian.get_u64(qs.resp_buf[0:8], .Little)
				fs_release_handle(ctx.dev, fh)
				_ = iter
			}
		}
		ctx.ok = true
	}

	ctxs: [4]Worker_Ctx
	threads: [4]^thread.Thread
	for i in 0 ..< 4 {
		ctxs[i] = Worker_Ctx{dev = dev, q_idx = i + 1}
		threads[i] = thread.create(worker_proc)
		threads[i].data = &ctxs[i]
		thread.start(threads[i])
	}
	for i in 0 ..< 4 {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect(t, ctxs[i].ok, "concurrent virtio-fs worker succeeded without race")
	}
	testing.expect_value(t, fs_active_handles(dev), 0)
	testing.expect_value(t, fs_active_inodes(dev), N_FILES + 1)
}

@(test)
test_virtio_fs_cache_mode_flush_returns_enosys :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("cache_flush")
	defer os.remove_all(dir)
	fpath := fmt.aprintf("%s/a.txt", dir)
	defer delete(fpath)
	testing.expect(t, os.write_entire_file(fpath, transmute([]u8)string("hello")) == nil, "write a.txt")

	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	rig.dev.cache_mode = true

	err_l, l_out, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("a.txt\x00"), 256)
	testing.expect_value(t, err_l, i32(0))
	nid, _ := endian.get_u64(l_out[0:8], .Little)

	open_in: [8]u8
	endian.put_u32(open_in[0:4], .Little, LINUX_O_RDONLY)
	err_o, o_out, _ := fs_call(t, rig, FUSE_OPEN, nid, open_in[:], 64)
	testing.expect_value(t, err_o, i32(0))
	fh, _ := endian.get_u64(o_out[0:8], .Little)

	flush_in: [24]u8
	endian.put_u64(flush_in[0:8], .Little, fh)
	err_f, _, _ := fs_call(t, rig, FUSE_FLUSH, nid, flush_in[:], 32)
	testing.expect_value(t, err_f, -LINUX_ENOSYS)

	rel_in: [24]u8
	endian.put_u64(rel_in[0:8], .Little, fh)
	err_r, _, _ := fs_call(t, rig, FUSE_RELEASE, nid, rel_in[:], 32)
	testing.expect_value(t, err_r, i32(0))
}

@(test)
test_virtio_fs_anchor_eviction_stress_and_handle_growth :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("anchor_evict_stress")
	defer os.remove_all(dir)

	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	// 1. Verify RLIMIT_NOFILE-aware default max_anchor_fds is bounded safely below rlim_cur.
	rl: posix.rlimit
	if posix.getrlimit(.NOFILE, &rl) == .OK && rl.rlim_cur != posix.RLIM_INFINITY {
		testing.expect(t, rig.dev.max_anchor_fds > 0 && rig.dev.max_anchor_fds <= MAX_FS_ANCHOR_FDS, "max_anchor_fds in valid range")
		testing.expect(t, u64(rig.dev.max_anchor_fds) < u64(rl.rlim_cur), "max_anchor_fds strictly below RLIMIT_NOFILE")
	}

	// Constrain anchor FD budget to 32 (non-cache_mode) to stress clock eviction heavily.
	CAP :: 32
	FILE_COUNT :: 320
	rig.dev.max_anchor_fds = CAP

	// Create a subdirectory; its O_DIRECTORY anchor FD must never be evicted.
	mk_in: [16]u8
	endian.put_u32(mk_in[0:4], .Little, 0o755)
	copy(mk_in[8:], transmute([]u8)string("sub\x00"))
	mk_err, mk_out, _ := fs_call(t, rig, FUSE_MKDIR, FUSE_ROOT_ID, mk_in[:12], 256)
	testing.expect_value(t, mk_err, i32(0))
	sub_nid, _ := endian.get_u64(mk_out[0:8], .Little)

	nids := make([]u64, FILE_COUNT)
	defer delete(nids)

	// Create, write, fsync, and close 320 files without sending FUSE_FORGET.
	for i in 0 ..< FILE_COUNT {
		name := fmt.aprintf("file_%03d.dat\x00", i)
		cr_in: [48]u8
		endian.put_u32(cr_in[0:4], .Little, LINUX_O_RDWR | LINUX_O_CREAT | LINUX_O_TRUNC)
		endian.put_u32(cr_in[4:8], .Little, 0o100644)
		copy(cr_in[16:], transmute([]u8)name)
		cerr, cout, _ := fs_call(t, rig, FUSE_CREATE, FUSE_ROOT_ID, cr_in[:16 + len(name)], 256)
		delete(name)
		testing.expect_value(t, cerr, i32(0))
		if cerr != 0 {
			return
		}
		testing.expect(t, fs_active_anchor_fds(&rig.dev) <= CAP, "active_anchor_fds must stay <= max_anchor_fds")

		nid, _ := endian.get_u64(cout[0:8], .Little)
		fh, _ := endian.get_u64(cout[FUSE_ENTRY_OUT_SIZE : FUSE_ENTRY_OUT_SIZE + 8], .Little)
		nids[i] = nid

		payload := fmt.aprintf("payload-%03d-ok", i)
		wr_in: [80]u8
		endian.put_u64(wr_in[0:8], .Little, fh)
		endian.put_u64(wr_in[8:16], .Little, 0)
		endian.put_u32(wr_in[16:20], .Little, u32(len(payload)))
		copy(wr_in[40:], transmute([]u8)payload)
		werr, wout, _ := fs_call(t, rig, FUSE_WRITE, nid, wr_in[:40 + len(payload)], 64)
		testing.expect_value(t, werr, i32(0))
		wrote, _ := endian.get_u32(wout[0:4], .Little)
		testing.expect_value(t, wrote, u32(len(payload)))
		delete(payload)

		rel_in: [24]u8
		endian.put_u64(rel_in[0:8], .Little, fh)
		rerr, _, _ := fs_call(t, rig, FUSE_RELEASE, nid, rel_in[:], 32)
		testing.expect_value(t, rerr, i32(0))
	}

	testing.expect_value(t, fs_active_inodes(&rig.dev), FILE_COUNT + 2)
	testing.expect(t, fs_active_anchor_fds(&rig.dev) <= CAP, "active_anchor_fds <= cap after 320 creates")

	// Directory anchor FD must remain open while early regular-file anchor FDs were evicted.
	sub_slot := fs_find_inode(&rig.dev, sub_nid)
	testing.expect(t, sub_slot > 0 && rig.dev.inodes.host_fd[sub_slot] >= 0, "directory anchor FD must never be evicted")
	evicted_idx := -1
	for i in 0 ..< 100 {
		s := fs_find_inode(&rig.dev, nids[i])
		if s > 0 && rig.dev.inodes.host_fd[s] < 0 {
			evicted_idx = i
			break
		}
	}
	testing.expect(t, evicted_idx >= 0, "at least one early file must have an evicted anchor FD")
	if evicted_idx < 0 {
		return
	}

	// Verify lookup, getattr, open, and read across all 320 files (both anchored and evicted).
	for i in 0 ..< FILE_COUNT {
		name := fmt.aprintf("file_%03d.dat\x00", i)
		lerr, lout, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)name, 256)
		delete(name)
		testing.expect_value(t, lerr, i32(0))
		lnid, _ := endian.get_u64(lout[0:8], .Little)
		testing.expect_value(t, lnid, nids[i])

		ga_in: [16]u8
		gerr, gout, _ := fs_call(t, rig, FUSE_GETATTR, nids[i], ga_in[:], 256)
		testing.expect_value(t, gerr, i32(0))
		fsize, _ := endian.get_u64(gout[16 + 8 : 16 + 16], .Little)
		testing.expect_value(t, fsize, u64(14))

		open_in: [8]u8
		endian.put_u32(open_in[0:4], .Little, LINUX_O_RDONLY)
		oerr, oout, _ := fs_call(t, rig, FUSE_OPEN, nids[i], open_in[:], 64)
		testing.expect_value(t, oerr, i32(0))
		fh, _ := endian.get_u64(oout[0:8], .Little)

		rd_in: [40]u8
		endian.put_u64(rd_in[0:8], .Little, fh)
		endian.put_u64(rd_in[8:16], .Little, 0)
		endian.put_u32(rd_in[16:20], .Little, 64)
		rerr, rout, _ := fs_call(t, rig, FUSE_READ, nids[i], rd_in[:], 128)
		testing.expect_value(t, rerr, i32(0))
		expected := fmt.aprintf("payload-%03d-ok", i)
		testing.expect_value(t, string(rout), expected)
		delete(expected)

		rel_in: [24]u8
		endian.put_u64(rel_in[0:8], .Little, fh)
		_, _, _ = fs_call(t, rig, FUSE_RELEASE, nids[i], rel_in[:], 32)
		testing.expect(t, fs_active_anchor_fds(&rig.dev) <= CAP, "active_anchor_fds <= cap during readback")
	}

	// Exercise SETATTR (chmod + virtual chown + truncate), ACCESS, LINK, and RENAME on evicted files.
	ev_nid := nids[evicted_idx]
	ev_slot := fs_find_inode(&rig.dev, ev_nid)
	testing.expect(t, ev_slot > 0 && rig.dev.inodes.host_fd[ev_slot] < 0, "target file still anchorless")

	sa_in: [88]u8
	endian.put_u32(sa_in[0:4], .Little, FATTR_MODE | FATTR_UID | FATTR_GID | FATTR_SIZE)
	endian.put_u64(sa_in[16:24], .Little, 7) // truncate to "payload"
	endian.put_u32(sa_in[68:72], .Little, 0o600)
	endian.put_u32(sa_in[76:80], .Little, 1234)
	endian.put_u32(sa_in[80:84], .Little, 5678)
	saerr, saout, _ := fs_call(t, rig, FUSE_SETATTR, ev_nid, sa_in[:], 256)
	testing.expect_value(t, saerr, i32(0))
	sa_size, _ := endian.get_u64(saout[16 + 8 : 16 + 16], .Little)
	sa_uid, _ := endian.get_u32(saout[16 + 68 : 16 + 72], .Little)
	sa_gid, _ := endian.get_u32(saout[16 + 72 : 16 + 76], .Little)
	testing.expect_value(t, sa_size, u64(7))
	testing.expect_value(t, sa_uid, u32(1234))
	testing.expect_value(t, sa_gid, u32(5678))

	acc_in: [8]u8
	endian.put_u32(acc_in[0:4], .Little, 6) // R_OK | W_OK
	aerr, _, _ := fs_call(t, rig, FUSE_ACCESS, ev_nid, acc_in[:], 32)
	testing.expect_value(t, aerr, i32(0))

	// Rename evicted file into sub/moved.dat and verify GETATTR + OPEN + READ still work via node_id.
	old_name := fmt.aprintf("file_%03d.dat\x00", evicted_idx)
	new_name := "moved.dat\x00"
	rn_in: [80]u8
	endian.put_u64(rn_in[0:8], .Little, sub_nid)
	copy(rn_in[8:], transmute([]u8)old_name)
	copy(rn_in[8 + len(old_name):], transmute([]u8)new_name)
	rn_err, _, _ := fs_call(t, rig, FUSE_RENAME, FUSE_ROOT_ID, rn_in[:8 + len(old_name) + len(new_name)], 32)
	delete(old_name)
	testing.expect_value(t, rn_err, i32(0))

	ga_in: [16]u8
	gerr2, gout2, _ := fs_call(t, rig, FUSE_GETATTR, ev_nid, ga_in[:], 256)
	testing.expect_value(t, gerr2, i32(0))
	uid2, _ := endian.get_u32(gout2[16 + 68 : 16 + 72], .Little)
	gid2, _ := endian.get_u32(gout2[16 + 72 : 16 + 76], .Little)
	testing.expect_value(t, uid2, u32(1234))
	testing.expect_value(t, gid2, u32(5678))

	open_in: [8]u8
	endian.put_u32(open_in[0:4], .Little, LINUX_O_RDWR)
	oerr2, oout2, _ := fs_call(t, rig, FUSE_OPEN, ev_nid, open_in[:], 64)
	testing.expect_value(t, oerr2, i32(0))
	ev_fh, _ := endian.get_u64(oout2[0:8], .Little)

	// Unlink the evicted file while open: READ, GETATTR (without FH!), and SETATTR must keep working!
	uerr, _, _ := fs_call(t, rig, FUSE_UNLINK, sub_nid, transmute([]u8)string("moved.dat\x00"), 32)
	testing.expect_value(t, uerr, i32(0))

	rd_in: [40]u8
	endian.put_u64(rd_in[0:8], .Little, ev_fh)
	endian.put_u64(rd_in[8:16], .Little, 0)
	endian.put_u32(rd_in[16:20], .Little, 32)
	rerr2, rout2, _ := fs_call(t, rig, FUSE_READ, ev_nid, rd_in[:], 64)
	testing.expect_value(t, rerr2, i32(0))
	testing.expect_value(t, string(rout2), "payload")

	// GETATTR without FUSE_GETATTR_FH on unlinked-while-open anchorless inode.
	gerr3, gout3, _ := fs_call(t, rig, FUSE_GETATTR, ev_nid, ga_in[:], 256)
	testing.expect_value(t, gerr3, i32(0))
	sz3, _ := endian.get_u64(gout3[16 + 8 : 16 + 16], .Little)
	testing.expect_value(t, sz3, u64(7))

	// SETATTR size without FATTR_FH on unlinked-while-open anchorless inode.
	sa_unlinked: [88]u8
	endian.put_u32(sa_unlinked[0:4], .Little, FATTR_SIZE)
	endian.put_u64(sa_unlinked[16:24], .Little, 3)
	saerr2, saout2, _ := fs_call(t, rig, FUSE_SETATTR, ev_nid, sa_unlinked[:], 256)
	testing.expect_value(t, saerr2, i32(0))
	sz4, _ := endian.get_u64(saout2[16 + 8 : 16 + 16], .Little)
	testing.expect_value(t, sz4, u64(3))

	rel_in: [24]u8
	endian.put_u64(rel_in[0:8], .Little, ev_fh)
	_, _, _ = fs_call(t, rig, FUSE_RELEASE, ev_nid, rel_in[:], 32)

	// Hard-link another evicted file into sub/linked.dat.
	ev2_idx := (evicted_idx + 1) % 100
	ev2_nid := nids[ev2_idx]
	lk_in: [40]u8
	endian.put_u64(lk_in[0:8], .Little, ev2_nid)
	copy(lk_in[8:], transmute([]u8)string("linked.dat\x00"))
	lk_err, _, _ := fs_call(t, rig, FUSE_LINK, sub_nid, lk_in[:19], 256)
	testing.expect_value(t, lk_err, i32(0))

	// FUSE_RENAME2 (RENAME_EXCHANGE) between two anchorless evicted files must swap cached parent/name accurately.
	ex_a_idx := (evicted_idx + 2) % 100
	ex_b_idx := (evicted_idx + 3) % 100
	ex_a_nid := nids[ex_a_idx]
	ex_b_nid := nids[ex_b_idx]
	ex_a_name := fmt.aprintf("file_%03d.dat\x00", ex_a_idx)
	ex_b_name := fmt.aprintf("file_%03d.dat\x00", ex_b_idx)
	rn2_in: [96]u8
	endian.put_u64(rn2_in[0:8], .Little, FUSE_ROOT_ID)
	endian.put_u32(rn2_in[8:12], .Little, LINUX_RENAME_EXCHANGE)
	copy(rn2_in[16:], transmute([]u8)ex_a_name)
	copy(rn2_in[16 + len(ex_a_name):], transmute([]u8)ex_b_name)
	rn2_err, _, _ := fs_call(t, rig, FUSE_RENAME2, FUSE_ROOT_ID, rn2_in[:16 + len(ex_a_name) + len(ex_b_name)], 32)
	delete(ex_a_name)
	delete(ex_b_name)
	testing.expect_value(t, rn2_err, i32(0))

	for pair in ([2]struct{ nid: u64, idx: int }{{ex_a_nid, ex_a_idx}, {ex_b_nid, ex_b_idx}}) {
		open_ex: [8]u8
		endian.put_u32(open_ex[0:4], .Little, LINUX_O_RDONLY)
		oerr_ex, oout_ex, _ := fs_call(t, rig, FUSE_OPEN, pair.nid, open_ex[:], 64)
		testing.expect_value(t, oerr_ex, i32(0))
		fh_ex, _ := endian.get_u64(oout_ex[0:8], .Little)
		rd_ex: [40]u8
		endian.put_u64(rd_ex[0:8], .Little, fh_ex)
		endian.put_u64(rd_ex[8:16], .Little, 0)
		endian.put_u32(rd_ex[16:20], .Little, 64)
		rerr_ex, rout_ex, _ := fs_call(t, rig, FUSE_READ, pair.nid, rd_ex[:], 128)
		testing.expect_value(t, rerr_ex, i32(0))
		exp_ex := fmt.aprintf("payload-%03d-ok", pair.idx)
		testing.expect_value(t, string(rout_ex), exp_ex)
		delete(exp_ex)
		rel_ex: [24]u8
		endian.put_u64(rel_ex[0:8], .Little, fh_ex)
		_, _, _ = fs_call(t, rig, FUSE_RELEASE, pair.nid, rel_ex[:], 32)
	}

	// Symlink + eviction + READLINK.
	sl_in := "ev_sym\x00target/rel/path\x00"
	sl_err, sl_out, _ := fs_call(t, rig, FUSE_SYMLINK, FUSE_ROOT_ID, transmute([]u8)sl_in, 256)
	testing.expect_value(t, sl_err, i32(0))
	sym_nid, _ := endian.get_u64(sl_out[0:8], .Little)
	// Create 40 extra files to force ev_sym's anchor FD to be evicted.
	for i in 0 ..< 40 {
		extra := fmt.aprintf("sym_evict_%02d.txt\x00", i)
		cr_in: [48]u8
		endian.put_u32(cr_in[0:4], .Little, LINUX_O_RDWR | LINUX_O_CREAT)
		endian.put_u32(cr_in[4:8], .Little, 0o100644)
		copy(cr_in[16:], transmute([]u8)extra)
		cerr, cout, _ := fs_call(t, rig, FUSE_CREATE, FUSE_ROOT_ID, cr_in[:16 + len(extra)], 256)
		delete(extra)
		testing.expect_value(t, cerr, i32(0))
		efh, _ := endian.get_u64(cout[FUSE_ENTRY_OUT_SIZE : FUSE_ENTRY_OUT_SIZE + 8], .Little)
		enid, _ := endian.get_u64(cout[0:8], .Little)
		rel2: [24]u8
		endian.put_u64(rel2[0:8], .Little, efh)
		_, _, _ = fs_call(t, rig, FUSE_RELEASE, enid, rel2[:], 32)
	}
	sym_slot := fs_find_inode(&rig.dev, sym_nid)
	testing.expect(t, sym_slot > 0 && rig.dev.inodes.host_fd[sym_slot] < 0, "symlink anchor FD evicted")
	rl_err, rl_out, _ := fs_call(t, rig, FUSE_READLINK, sym_nid, nil, 256)
	testing.expect_value(t, rl_err, i32(0))
	testing.expect_value(t, string(rl_out), "target/rel/path")
	testing.expect(t, fs_active_anchor_fds(&rig.dev) <= CAP, "active_anchor_fds <= cap at end of stress")

	// 2. Dynamic handle-table growth: start with small initial max_handles=16 and open 48 FHs.
	hdir := fs_make_tmp_dir("handle_grow")
	defer os.remove_all(hdir)
	hp := fmt.aprintf("%s/h.txt", hdir)
	defer delete(hp)
	testing.expect(t, os.write_entire_file(hp, transmute([]u8)string("grow")) == nil, "write h.txt")

	hdev := new(FS_Device)
	defer free(hdev)
	testing.expect(t, fs_init(hdev, hdir, "hgrow", false, nil, nil, 32, 16), "fs_init small handles=16")
	defer fs_destroy(hdev)
	testing.expect_value(t, len(hdev.handles), 16)

	rlen, lerr := fs_handle_lookup(hdev, &hdev.q_states[1], FUSE_ROOT_ID, transmute([]u8)string("h.txt\x00"))
	testing.expect_value(t, lerr, i32(0))
	testing.expect_value(t, rlen, FUSE_ENTRY_OUT_SIZE)
	hnid, _ := endian.get_u64(hdev.q_states[1].resp_buf[0:8], .Little)

	fhs: [48]u64
	open_ro: [8]u8
	endian.put_u32(open_ro[0:4], .Little, LINUX_O_RDONLY)
	for i in 0 ..< len(fhs) {
		olen, oerr := fs_handle_open(hdev, &hdev.q_states[1], hnid, open_ro[:])
		testing.expect_value(t, oerr, i32(0))
		testing.expect_value(t, olen, FUSE_OPEN_OUT_SIZE)
		fhs[i], _ = endian.get_u64(hdev.q_states[1].resp_buf[0:8], .Little)
	}
	testing.expect_value(t, fs_active_handles(hdev), len(fhs))
	testing.expect(t, len(hdev.handles) >= len(fhs), "handle table grew dynamically")
	for fh in fhs {
		fs_release_handle(hdev, fh)
	}
	testing.expect_value(t, fs_active_handles(hdev), 0)

	// 3. Concurrent multi-queue eviction under non-cache_mode with tight max_anchor_fds = 16.
	cdir := fs_make_tmp_dir("conc_anchor_evict")
	defer os.remove_all(cdir)
	CONC_FILES :: 80
	for i in 0 ..< CONC_FILES {
		p := fmt.aprintf("%s/c_%03d.txt", cdir, i)
		werr := os.write_entire_file(p, transmute([]u8)string("concurrent"))
		delete(p)
		testing.expect(t, werr == nil, "write concurrent eviction file")
	}

	cdev := new(FS_Device)
	defer free(cdev)
	testing.expect(t, fs_init(cdev, cdir, "cev", false, nil, nil, 64, 64, 4), "fs_init 4 queues non-cache")
	defer fs_destroy(cdev)
	cdev.max_anchor_fds = 16

	Evict_Worker :: struct {
		dev:   ^FS_Device,
		q_idx: int,
		ok:    bool,
	}
	evict_worker :: proc(th: ^thread.Thread) {
		w := (^Evict_Worker)(th.data)
		qs := &w.dev.q_states[w.q_idx]
		for iter in 0 ..< 2 {
			for i in 0 ..< CONC_FILES {
				nbuf: [32]u8
				ns := fmt.bprintf(nbuf[:], "c_%03d.txt", i)
				bbuf: [40]u8
				copy(bbuf[:len(ns)], transmute([]u8)ns)
				bbuf[len(ns)] = 0
				rlen, lerr := fs_handle_lookup(w.dev, qs, FUSE_ROOT_ID, bbuf[:len(ns) + 1])
				if lerr != 0 || rlen != FUSE_ENTRY_OUT_SIZE {
					return
				}
				nid, _ := endian.get_u64(qs.resp_buf[0:8], .Little)
				ga: [16]u8
				if _, gerr := fs_handle_getattr(w.dev, qs, nid, ga[:]); gerr != 0 {
					return
				}
				op: [8]u8
				endian.put_u32(op[0:4], .Little, LINUX_O_RDONLY)
				if _, oerr := fs_handle_open(w.dev, qs, nid, op[:]); oerr != 0 {
					return
				}
				fh, _ := endian.get_u64(qs.resp_buf[0:8], .Little)
				fs_release_handle(w.dev, fh)
				_ = iter
			}
		}
		w.ok = true
	}
	ew: [4]Evict_Worker
	eths: [4]^thread.Thread
	for i in 0 ..< 4 {
		ew[i] = Evict_Worker{dev = cdev, q_idx = i + 1}
		eths[i] = thread.create(evict_worker)
		eths[i].data = &ew[i]
		thread.start(eths[i])
	}
	for i in 0 ..< 4 {
		thread.join(eths[i])
		thread.destroy(eths[i])
		testing.expect(t, ew[i].ok, "concurrent eviction worker succeeded without race or ENFILE")
	}
	testing.expect(t, fs_active_anchor_fds(cdev) <= 16, "concurrent active_anchor_fds <= cap")
	testing.expect_value(t, fs_active_handles(cdev), 0)
}
