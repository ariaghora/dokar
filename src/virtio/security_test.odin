package virtio

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Regression tests for VirtIO-FS, VirtIO-MMIO, VirtIO-Queue, VirtIO-Blk, and VirtIO-Balloon
// security audit remediations (C-1, H-1, H-2, H-3, M-4, M-6, L-1, L-4, L-5).

@(test)
test_security_c1_concurrent_readdir_same_fh_and_destroy_sync :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("sec_c1_readdir_destroy")
	defer os.remove_all(dir)

	for i in 0 ..< 24 {
		p := fmt.aprintf("%s/item_%02d.txt", dir, i)
		_ = os.write_entire_file(p, transmute([]u8)string("ok"))
		delete(p)
	}

	dev := new(FS_Device)
	defer free(dev)
	testing.expect(t, fs_init(dev, dir, "dokar_c1", false, nil, nil, 128, 128, 3), "fs_init 3 req queues")
	defer fs_destroy(dev)

	// Open a single directory handle on root.
	rlen, oerr := fs_handle_opendir(dev, &dev.q_states[1], FUSE_ROOT_ID)
	testing.expect_value(t, oerr, i32(0))
	testing.expect_value(t, rlen, FUSE_OPEN_OUT_SIZE)
	fh, _ := endian.get_u64(dev.q_states[1].resp_buf[0:8], .Little)

	Worker :: struct {
		dev:   ^FS_Device,
		q_idx: int,
		fh:    u64,
		iters: int,
		ok:    bool,
	}

	readdir_worker :: proc(th: ^thread.Thread) {
		w := (^Worker)(th.data)
		qs := &w.dev.q_states[w.q_idx]
		for i in 0 ..< w.iters {
			sync.mutex_lock(&qs.mu)
			body: [40]u8
			endian.put_u64(body[0:8], .Little, w.fh)
			endian.put_u64(body[8:16], .Little, u64(i % 5))
			endian.put_u32(body[16:20], .Little, 256)
			_, err := fs_handle_readdir(w.dev, qs, FUSE_ROOT_ID, body[:], (i & 1) == 1, 256)
			sync.mutex_unlock(&qs.mu)
			if err != 0 && err != -LINUX_EBADF {
				return
			}
		}
		w.ok = true
	}

	destroy_worker :: proc(th: ^thread.Thread) {
		w := (^Worker)(th.data)
		time.sleep(2 * time.Millisecond)
		fs_lock_all_queues(w.dev)
		sync.mutex_lock(&w.dev.table_mu)
		fs_close_non_root_state(w.dev)
		sync.mutex_unlock(&w.dev.table_mu)
		fs_unlock_all_queues(w.dev)
		w.ok = true
	}

	w1 := Worker{dev = dev, q_idx = 1, fh = fh, iters = 40}
	w2 := Worker{dev = dev, q_idx = 2, fh = fh, iters = 40}
	w3 := Worker{dev = dev, q_idx = 3, fh = fh, iters = 1}

	th1 := thread.create(readdir_worker); th1.data = &w1
	th2 := thread.create(readdir_worker); th2.data = &w2
	th3 := thread.create(destroy_worker); th3.data = &w3
	thread.start(th1); thread.start(th2); thread.start(th3)
	thread.join(th1); thread.join(th2); thread.join(th3)
	thread.destroy(th1); thread.destroy(th2); thread.destroy(th3)

	testing.expect(t, w1.ok, "concurrent readdir worker 1 completed cleanly")
	testing.expect(t, w2.ok, "concurrent readdir worker 2 completed cleanly")
	testing.expect(t, w3.ok, "synchronized destroy worker completed cleanly")
	testing.expect_value(t, fs_active_handles(dev), 0)
}

@(test)
test_security_h1_single_file_readdir_negative_and_oob_offset :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("sec_h1_single_file")
	defer os.remove_all(dir)

	fpath := fmt.aprintf("%s/conf.ini", dir)
	defer delete(fpath)
	testing.expect(t, os.write_entire_file(fpath, transmute([]u8)string("k=v\n")) == nil, "write conf.ini")

	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init_file(t, rig, fpath, "dokar_h1", false), "fs_rig_init_file")
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	od_in: [8]u8
	err, obody, _ := fs_call(t, rig, FUSE_OPENDIR, FUSE_ROOT_ID, od_in[:], 64)
	testing.expect_value(t, err, i32(0))
	fh, _ := endian.get_u64(obody[0:8], .Little)

	// Offset = max(u64) (negative if cast to int) must return 0 bytes without OOB panic.
	rd_in: [40]u8
	endian.put_u64(rd_in[0:8], .Little, fh)
	endian.put_u64(rd_in[8:16], .Little, max(u64))
	endian.put_u32(rd_in[16:20], .Little, 4096)
	rerr, rbody, _ := fs_call(t, rig, FUSE_READDIR, FUSE_ROOT_ID, rd_in[:], 4096)
	testing.expect_value(t, rerr, i32(0))
	testing.expect_value(t, len(rbody), 0)

	// Offset = 1 << 63 (min(i64)) must also return 0 bytes cleanly.
	endian.put_u64(rd_in[8:16], .Little, u64(1) << 63)
	rerr2, rbody2, _ := fs_call(t, rig, FUSE_READDIRPLUS, FUSE_ROOT_ID, rd_in[:], 4096)
	testing.expect_value(t, rerr2, i32(0))
	testing.expect_value(t, len(rbody2), 0)
}

@(test)
test_security_h2_access_never_follows_symlinks_on_host :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("sec_h2_access_symlink")
	defer os.remove_all(dir)

	// Dangling symlink pointing outside the mount root.
	link_path := fmt.aprintf("%s/escape_link", dir)
	defer delete(link_path)
	clink := strings.clone_to_cstring(link_path)
	defer delete(clink)
	testing.expect(t, posix.symlink("/nonexistent_dokar_host_probe_99999", clink) == .OK, "create dangling symlink")

	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	lerr, lbody, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("escape_link\x00"), 256)
	testing.expect_value(t, lerr, i32(0))
	link_nid, _ := endian.get_u64(lbody[0:8], .Little)

	// FUSE_ACCESS must NOT dereference the symlink (dereferencing would return -ENOENT!).
	acc_in: [8]u8
	endian.put_u32(acc_in[0:4], .Little, 4) // R_OK
	aerr, _, _ := fs_call(t, rig, FUSE_ACCESS, link_nid, acc_in[:], 32)
	testing.expect_value(t, aerr, i32(0))
}

@(test)
test_security_h3_and_l5_mmio_ready_guards_driver_ok_and_ro_config :: proc(t: ^testing.T) {
	// 1. mmio_write rejects config-space writes on non-balloon devices and num_pages on balloon.
	blk_tr: MMIO_Transport
	qs := [1]u16{16}
	mmio_init(&blk_tr, VIRTIO_ID_BLOCK, VIRTIO_F_VERSION_1, qs[:])
	endian.put_u64(blk_tr.config[0:8], .Little, 12345)
	blk_tr.config_len = 24
	_, _ = mmio_write(&blk_tr, MMIO_CONFIG_SPACE, 0xDEAD_BEEF, 4)
	testing.expect_value(t, mmio_read(&blk_tr, MMIO_CONFIG_SPACE, 8), u64(12345))

	// Balloon allows only actual [4..8), rejects num_pages [0..4).
	bal_tr: MMIO_Transport
	bqs := [2]u16{16, 16}
	mmio_init(&bal_tr, VIRTIO_ID_BALLOON, VIRTIO_F_VERSION_1, bqs[:])
	endian.put_u32(bal_tr.config[0:4], .Little, 512)
	bal_tr.config_len = BALLOON_CFG_SIZE
	_, _ = mmio_write(&bal_tr, MMIO_CONFIG_SPACE + BALLOON_CFG_NUM_PAGES, 9999, 4)
	testing.expect_value(t, mmio_read(&bal_tr, MMIO_CONFIG_SPACE + BALLOON_CFG_NUM_PAGES, 4), u64(512))
	_, _ = mmio_write(&bal_tr, MMIO_CONFIG_SPACE + BALLOON_CFG_ACTUAL, 256, 4)
	testing.expect_value(t, mmio_read(&bal_tr, MMIO_CONFIG_SPACE + BALLOON_CFG_ACTUAL, 4), u64(256))

	// 2. mmio_write rejects mutations to QUEUE_NUM and QUEUE_*_{LOW,HIGH} once queue.ready == true.
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_SEL, 0, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_NUM, 16, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_DESC_LOW, 0x4000_1000, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_DRIVER_LOW, 0x4000_2000, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_DEVICE_LOW, 0x4000_3000, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_READY, 1, 4)

	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_NUM, 8, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_DESC_LOW, 0x5000_0000, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_DESC_HIGH, 0x1, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_DRIVER_LOW, 0x5000_1000, 4)
	_, _ = mmio_write(&blk_tr, MMIO_QUEUE_DEVICE_LOW, 0x5000_2000, 4)

	testing.expect_value(t, blk_tr.queues[0].size, u16(16))
	testing.expect_value(t, blk_tr.queues[0].desc_gpa, u64(0x4000_1000))
	testing.expect_value(t, blk_tr.queues[0].avail_gpa, u64(0x4000_2000))
	testing.expect_value(t, blk_tr.queues[0].used_gpa, u64(0x4000_3000))

	// 3. gpa_add rejects u64 overflow.
	_, ov := gpa_add(max(u64) - 4, 8)
	testing.expect(t, !ov, "gpa_add must reject u64 wrap-around")
	sum, ok_add := gpa_add(0x4000_0000, 0x1000)
	testing.expect(t, ok_add && sum == 0x4000_1000, "gpa_add valid sum")

	// 4. fs_mmio_write ignores MMIO_QUEUE_NOTIFY before STATUS_DRIVER_OK.
	dir := fs_make_tmp_dir("sec_h3_driver_ok")
	defer os.remove_all(dir)
	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	// Clear STATUS_DRIVER_OK via status write (keep ACKNOWLEDGE|DRIVER|FEATURES_OK).
	fs_mmio_write(&rig.dev, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK), 4, rig.gmem)
	before_kicks := sync.atomic_load(&rig.dev.stats.kicks)
	fs_mmio_write(&rig.dev, MMIO_QUEUE_NOTIFY, FS_QUEUE_REQUEST, 4, rig.gmem)
	testing.expect_value(t, sync.atomic_load(&rig.dev.stats.kicks), before_kicks)
}

@(test)
test_security_m4_open_rejects_fifo_and_inode_swap :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("sec_m4_open")
	defer os.remove_all(dir)

	// 1. FIFO in mount dir: LOOKUP succeeds, FUSE_OPEN must not block and must return -ENXIO.
	fifo_path := fmt.aprintf("%s/pipe0", dir)
	defer delete(fifo_path)
	cfifo := strings.clone_to_cstring(fifo_path)
	defer delete(cfifo)
	testing.expect(t, posix.mkfifo(cfifo, {.IRUSR, .IWUSR}) == .OK, "mkfifo")

	// 2. Regular file replaced with a different inode after LOOKUP -> -ESTALE.
	swap_path := fmt.aprintf("%s/swap.txt", dir)
	defer delete(swap_path)
	testing.expect(t, os.write_entire_file(swap_path, transmute([]u8)string("v1")) == nil, "write v1")

	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	lerr, lbody, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("pipe0\x00"), 256)
	testing.expect_value(t, lerr, i32(0))
	fifo_nid, _ := endian.get_u64(lbody[0:8], .Little)

	open_in: [8]u8
	endian.put_u32(open_in[0:4], .Little, LINUX_O_RDONLY)
	oerr, _, _ := fs_call(t, rig, FUSE_OPEN, fifo_nid, open_in[:], 64)
	testing.expect_value(t, oerr, -LINUX_ENXIO)

	serr, sbody, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("swap.txt\x00"), 256)
	testing.expect_value(t, serr, i32(0))
	swap_nid, _ := endian.get_u64(sbody[0:8], .Little)

	// Replace swap.txt on host with a fresh inode (unlink + create new file).
	_ = os.remove(swap_path)
	testing.expect(t, os.write_entire_file(swap_path, transmute([]u8)string("v2-new-inode")) == nil, "write v2")

	soerr, _, _ := fs_call(t, rig, FUSE_OPEN, swap_nid, open_in[:], 64)
	testing.expect_value(t, soerr, -LINUX_ESTALE)
}

@(test)
test_security_m6_l1_l4_fs_caps_and_suid_strip :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("sec_m6_l1_l4")
	defer os.remove_all(dir)

	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	// L-1: FUSE_CREATE with S_ISUID | S_ISGID (0o6755) must strip setuid/setgid on host.
	cr_in: [32]u8
	endian.put_u32(cr_in[0:4], .Little, LINUX_O_RDWR | LINUX_O_CREAT)
	endian.put_u32(cr_in[4:8], .Little, 0o106755)
	copy(cr_in[16:], transmute([]u8)string("suid.bin\x00"))
	cerr, cbody, _ := fs_call(t, rig, FUSE_CREATE, FUSE_ROOT_ID, cr_in[:25], 256)
	testing.expect_value(t, cerr, i32(0))
	nid, _ := endian.get_u64(cbody[0:8], .Little)
	fh, _ := endian.get_u64(cbody[FUSE_ENTRY_OUT_SIZE : FUSE_ENTRY_OUT_SIZE + 8], .Little)

	host_suid := fmt.aprintf("%s/suid.bin", dir)
	defer delete(host_suid)
	csuid := strings.clone_to_cstring(host_suid)
	defer delete(csuid)
	st: posix.stat_t
	testing.expect(t, posix.stat(csuid, &st) == .OK, "stat suid.bin")
	mode_bits := u32(transmute(u16)st.st_mode) & 0o7777
	testing.expect_value(t, mode_bits & 0o6000, u32(0))

	// L-1: FUSE_SETATTR trying to set 0o6755 must also strip setuid/setgid.
	sa_in: [88]u8
	endian.put_u32(sa_in[0:4], .Little, FATTR_MODE)
	endian.put_u32(sa_in[68:72], .Little, 0o6755)
	saerr, _, _ := fs_call(t, rig, FUSE_SETATTR, nid, sa_in[:], 256)
	testing.expect_value(t, saerr, i32(0))
	testing.expect(t, posix.stat(csuid, &st) == .OK, "stat suid.bin after setattr")
	testing.expect_value(t, u32(transmute(u16)st.st_mode) & 0o6000, u32(0))

	// M-6: FUSE_READ and FUSE_WRITE with size > FS_MAX_WRITE rejected with -EINVAL.
	rd_in: [40]u8
	endian.put_u64(rd_in[0:8], .Little, fh)
	endian.put_u64(rd_in[8:16], .Little, 0)
	endian.put_u32(rd_in[16:20], .Little, FS_MAX_WRITE + 1)
	rerr, _, _ := fs_call(t, rig, FUSE_READ, nid, rd_in[:], 64)
	testing.expect_value(t, rerr, -LINUX_EINVAL)

	werr, _, _ := fs_call(t, rig, FUSE_WRITE, nid, rd_in[:], 64)
	testing.expect_value(t, werr, -LINUX_EINVAL)

	// L-4 (a): Regular-file lookups past max_anchor_fds evict idle non-directory anchor FDs
	// without returning -ENFILE while strictly keeping active_anchor_fds <= max_anchor_fds.
	rig.dev.max_anchor_fds = 4
	for i in 0 ..< 20 {
		fpath := fmt.aprintf("%s/reg_%02d.txt", dir, i)
		testing.expect(t, os.write_entire_file(fpath, transmute([]u8)string("x")) == nil, "write reg file")
		delete(fpath)
		lname := fmt.aprintf("reg_%02d.txt\x00", i)
		lerr, _, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)lname, 256)
		delete(lname)
		testing.expect_value(t, lerr, i32(0))
		testing.expect(t, fs_active_anchor_fds(&rig.dev) <= 4, "regular-file eviction keeps active_anchor_fds <= cap")
	}
	testing.expect(t, fs_active_inodes(&rig.dev) >= 21, "eviction keeps inode entries alive without dropping them")

	// L-4 (b): Fill all max_anchor_fds slots with non-evictable directory anchor FDs
	// (root + 3 subdirs = 4). Once all slots are non-evictable directories, further
	// directory or file lookups must return -LINUX_ENFILE to prevent host-FD DoS.
	for i in 0 ..< 3 {
		dpath := fmt.aprintf("%s/dir_%02d", dir, i)
		testing.expect(t, os.make_directory(dpath) == nil, "mkdir host dir")
		delete(dpath)
		dname := fmt.aprintf("dir_%02d\x00", i)
		derr, _, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)dname, 256)
		delete(dname)
		testing.expect_value(t, derr, i32(0))
		testing.expect(t, fs_active_anchor_fds(&rig.dev) <= 4, "dir lookup respects cap by evicting regular files")
	}
	testing.expect_value(t, fs_active_anchor_fds(&rig.dev), 4)

	over_dir := fmt.aprintf("%s/dir_over_cap", dir)
	defer delete(over_dir)
	testing.expect(t, os.make_directory(over_dir) == nil, "mkdir dir_over_cap")
	cap_dir_err, _, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("dir_over_cap\x00"), 256)
	testing.expect_value(t, cap_dir_err, -LINUX_ENFILE)

	over_file := fmt.aprintf("%s/file_over_cap.txt", dir)
	defer delete(over_file)
	testing.expect(t, os.write_entire_file(over_file, transmute([]u8)string("x")) == nil, "write file_over_cap")
	cap_file_err, _, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("file_over_cap.txt\x00"), 256)
	testing.expect_value(t, cap_file_err, -LINUX_ENFILE)
}

@(test)
test_security_evicted_anchor_symlink_swap_confinement :: proc(t: ^testing.T) {
	dir := fs_make_tmp_dir("sec_evicted_swap")
	defer os.remove_all(dir)

	// Secret file OUTSIDE the virtio-fs mount root.
	outside_secret := fmt.aprintf("/tmp/dokar_evicted_secret_%d.txt", posix.getpid())
	defer delete(outside_secret)
	defer _ = os.remove(outside_secret)
	testing.expect(t, os.write_entire_file(outside_secret, transmute([]u8)string("TOP-SECRET-HOST")) == nil, "write outside secret")

	victim_path := fmt.aprintf("%s/victim.txt", dir)
	defer delete(victim_path)
	testing.expect(t, os.write_entire_file(victim_path, transmute([]u8)string("inside-v1")) == nil, "write victim.txt")

	swap_reg_path := fmt.aprintf("%s/swap_reg.txt", dir)
	defer delete(swap_reg_path)
	testing.expect(t, os.write_entire_file(swap_reg_path, transmute([]u8)string("reg-v1")) == nil, "write swap_reg.txt")

	sym_path := fmt.aprintf("%s/victim_link", dir)
	defer delete(sym_path)
	csym := strings.clone_to_cstring(sym_path)
	defer delete(csym)
	testing.expect(t, posix.symlink("inside-target", csym) == .OK, "create initial symlink")

	rig := new(FS_Test_Rig)
	defer free(rig)
	testing.expect(t, fs_rig_init(t, rig, dir), "fs_rig_init")
	defer fs_rig_destroy(rig)
	_, _, _, _ = fs_do_init(t, rig)

	rig.dev.max_anchor_fds = 4

	lerr1, lout1, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("victim.txt\x00"), 256)
	testing.expect_value(t, lerr1, i32(0))
	victim_nid, _ := endian.get_u64(lout1[0:8], .Little)

	lerr2, lout2, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("swap_reg.txt\x00"), 256)
	testing.expect_value(t, lerr2, i32(0))
	swap_reg_nid, _ := endian.get_u64(lout2[0:8], .Little)

	lerr3, lout3, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)string("victim_link\x00"), 256)
	testing.expect_value(t, lerr3, i32(0))
	sym_nid, _ := endian.get_u64(lout3[0:8], .Little)

	// Look up 12 padding files to guarantee victim.txt, swap_reg.txt, and victim_link are evicted.
	for i in 0 ..< 12 {
		p := fmt.aprintf("%s/pad_%02d.txt", dir, i)
		testing.expect(t, os.write_entire_file(p, transmute([]u8)string("p")) == nil, "write pad")
		delete(p)
		nm := fmt.aprintf("pad_%02d.txt\x00", i)
		perr, _, _ := fs_call(t, rig, FUSE_LOOKUP, FUSE_ROOT_ID, transmute([]u8)nm, 256)
		delete(nm)
		testing.expect_value(t, perr, i32(0))
	}

	vs := fs_find_inode(&rig.dev, victim_nid)
	rs := fs_find_inode(&rig.dev, swap_reg_nid)
	ss := fs_find_inode(&rig.dev, sym_nid)
	testing.expect(t, vs > 0 && rig.dev.inodes.host_fd[vs] < 0, "victim.txt anchor FD must be evicted")
	testing.expect(t, rs > 0 && rig.dev.inodes.host_fd[rs] < 0, "swap_reg.txt anchor FD must be evicted")
	testing.expect(t, ss > 0 && rig.dev.inodes.host_fd[ss] < 0, "victim_link anchor FD must be evicted")

	// Attack 1: Replace evicted victim.txt with a symlink pointing outside the mount root.
	_ = os.remove(victim_path)
	cvictim := strings.clone_to_cstring(victim_path)
	defer delete(cvictim)
	coutside := strings.clone_to_cstring(outside_secret)
	defer delete(coutside)
	testing.expect(t, posix.symlink(coutside, cvictim) == .OK, "swap victim.txt with escape symlink")

	open_in: [8]u8
	endian.put_u32(open_in[0:4], .Little, LINUX_O_RDWR)
	oerr, _, _ := fs_call(t, rig, FUSE_OPEN, victim_nid, open_in[:], 64)
	testing.expect(t, oerr == -LINUX_ELOOP || oerr == -LINUX_ESTALE, "OPEN on symlink-swapped evicted file must reject")

	ga_in: [16]u8
	gerr, _, _ := fs_call(t, rig, FUSE_GETATTR, victim_nid, ga_in[:], 256)
	testing.expect_value(t, gerr, -LINUX_ESTALE)

	sa_in: [88]u8
	endian.put_u32(sa_in[0:4], .Little, FATTR_SIZE | FATTR_MODE)
	endian.put_u64(sa_in[16:24], .Little, 0)
	endian.put_u32(sa_in[68:72], .Little, 0o777)
	saerr, _, _ := fs_call(t, rig, FUSE_SETATTR, victim_nid, sa_in[:], 256)
	testing.expect_value(t, saerr, -LINUX_ESTALE)

	// Confirm outside secret file was NOT truncated or modified.
	secret_bytes, read_err := os.read_entire_file_from_path(outside_secret, context.allocator)
	testing.expect(t, read_err == nil && string(secret_bytes) == "TOP-SECRET-HOST", "outside secret must remain intact")
	delete(secret_bytes)

	acc_in: [8]u8
	endian.put_u32(acc_in[0:4], .Little, 4)
	aerr, _, _ := fs_call(t, rig, FUSE_ACCESS, victim_nid, acc_in[:], 32)
	testing.expect_value(t, aerr, -LINUX_ESTALE)

	lk_in: [32]u8
	endian.put_u64(lk_in[0:8], .Little, victim_nid)
	copy(lk_in[8:], transmute([]u8)string("escaped_link\x00"))
	lkerr, _, _ := fs_call(t, rig, FUSE_LINK, FUSE_ROOT_ID, lk_in[:21], 256)
	testing.expect_value(t, lkerr, -LINUX_ESTALE)

	// Attack 2: Replace evicted symlink with a symlink pointing outside the mount root.
	_ = os.remove(sym_path)
	testing.expect(t, posix.symlink(coutside, csym) == .OK, "swap symlink with escape symlink")
	rlerr, _, _ := fs_call(t, rig, FUSE_READLINK, sym_nid, nil, 256)
	testing.expect_value(t, rlerr, -LINUX_ESTALE)

	// Attack 3: Replace evicted regular file with a different regular file (different inode).
	_ = os.remove(swap_reg_path)
	testing.expect(t, os.write_entire_file(swap_reg_path, transmute([]u8)string("reg-v2-different")) == nil, "replace swap_reg.txt")
	gerr2, _, _ := fs_call(t, rig, FUSE_GETATTR, swap_reg_nid, ga_in[:], 256)
	testing.expect_value(t, gerr2, -LINUX_ESTALE)
	saerr2, _, _ := fs_call(t, rig, FUSE_SETATTR, swap_reg_nid, sa_in[:], 256)
	testing.expect_value(t, saerr2, -LINUX_ESTALE)
	oerr2, _, _ := fs_call(t, rig, FUSE_OPEN, swap_reg_nid, open_in[:], 64)
	testing.expect_value(t, oerr2, -LINUX_ESTALE)
	aerr2, _, _ := fs_call(t, rig, FUSE_ACCESS, swap_reg_nid, acc_in[:], 32)
	testing.expect_value(t, aerr2, -LINUX_ESTALE)
}

@(test)
test_security_m6_and_l5_blk_cloexec_drain_cap_and_max_req_bytes :: proc(t: ^testing.T) {
	img_path := fmt.aprintf("/tmp/dokar_sec_blk_%d.img", posix.getpid())
	defer delete(img_path)
	defer _ = os.remove(img_path)

	img := make([]u8, 16 * 1024)
	defer delete(img)
	testing.expect(t, os.write_entire_file(img_path, img) == nil, "write temp blk img")

	blk: Blk_Device
	irq_log: Test_IRQ_Log
	defer delete(irq_log.levels)
	testing.expect(t, blk_open(&blk, img_path, false, test_on_irq, &irq_log), "blk_open")
	defer blk_destroy(&blk)

	// L-5: blk_open sets FD_CLOEXEC.
	fd_flags := posix.fcntl(blk.fd, .GETFD)
	testing.expect(t, fd_flags >= 0 && (fd_flags & posix.FD_CLOEXEC) != 0, "blk fd must have FD_CLOEXEC")

	// M-6: per-kick drain loop stops at int(q.size) even if guest sets avail_idx far ahead.
	ram := make([]u8, 64 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	QSIZE :: u16(4)
	setup_blk_transport(t, &blk, GPA_BASE, 0x1000, 0x2000, 0x3000, QSIZE, VIRTIO_F_VERSION_1)

	// Populate 4 FLUSH requests, then maliciously bump avail_idx to 100.
	hdr_off := 0x4000
	endian.put_u32(ram[hdr_off : hdr_off + 4], .Little, VIRTIO_BLK_T_FLUSH)
	for i in u16(0) ..< QSIZE {
		d0 := i * 2
		d1 := i * 2 + 1
		if int(d1) >= int(QSIZE) {
			break
		}
		put_desc(ram, 0x1000, d0, GPA_BASE + u64(hdr_off), 16, VRING_DESC_F_NEXT, d1)
		put_desc(ram, 0x1000, d1, GPA_BASE + 0x5000 + u64(i), 1, VRING_DESC_F_WRITE, 0)
	}
	for s in u16(0) ..< QSIZE {
		put_avail(ram, 0x2000, QSIZE, s, 0, 100)
	}
	blk_process_queue(&blk, gmem)
	testing.expect_value(t, blk.transport.queues[0].last_used_idx, QSIZE)
}
