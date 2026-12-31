package guest

// Pure-Odin freestanding Linux ARM64 PID 1 /init for dokar microVMs.
// Zero libc, zero C, zero Zig, zero heap allocations.

g_sigchld_write_fd: i32 = -1
g_cfg: Run_Config
g_exec_rx: Exec_Rx_Parser
g_exec_table: Exec_Session_Table
g_vol_copy_buf: [16384]u8
g_initramfs_root_fd: i32 = -1
g_overlay_upper_mounted: bool = false

// Linux binfmt_misc registration for x86_64 ELF binaries via Apple Rosetta 2.
// OCF flags: O=open-binary, C=credentials, F=fix-binary (pins interpreter fd across pivot_root + umount2).
ROSETTA_BINFMT_REG :: `:rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/mnt/rosetta/rosetta:OCF`

bytes_equal_slice :: proc "contextless" (a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i := 0; i < len(a); i += 1 {
		if a[i] != b[i] do return false
	}
	return true
}

on_sigchld :: proc "c" (signo: i32) {
	_ = signo
	fd := g_sigchld_write_fd
	if fd >= 0 {
		b := u8('C')
		_ = sys_write(fd, &b, 1)
	}
}

poweroff_now :: proc "contextless" () -> ! {
	sys_sync()
	if g_overlay_upper_mounted && g_initramfs_root_fd >= 0 {
		g_overlay_upper_mounted = false
		fd := g_initramfs_root_fd
		g_initramfs_root_fd = -1
		if sys_fchdir(fd) == 0 && sys_chroot(".") == 0 {
			_ = sys_chdir("/")
			_ = sys_close(fd)
			_ = sys_umount2("/mnt/root", MNT_DETACH)
			if sys_umount2("/mnt/upper", 0) != 0 {
				_ = sys_umount2("/mnt/upper", MNT_DETACH)
			}
			sys_sync()
		} else {
			_ = sys_close(fd)
		}
	}
	_ = sys_reboot_poweroff()
	for {
		sys_pause()
	}
}

report_exit_and_poweroff :: proc "contextless" (ctrl_fd: i32, exit_code: i32) -> ! {
	if ctrl_fd >= 0 {
		line: [64]u8
		p := append_str(line[:], 0, "\nDOKAR_EXIT:")
		p = append_u64(line[:], p, u64(u32(exit_code) & 0xFF))
		p = append_str(line[:], p, "\n")
		write_all(ctrl_fd, line[:p])
		tcdrain(ctrl_fd)
	}
	poweroff_now()
}

parse_ctrl_time_line :: proc "contextless" (line: []u8) -> (sec, nsec: i64, ok: bool) {
	end := len(line)
	for end > 0 && (line[end - 1] == '\r' || line[end - 1] == '\n') {
		end -= 1
	}
	s := line[:end]
	prefix :: "DOKAR_TIME:"
	if !has_prefix(s, prefix) {
		return 0, 0, false
	}
	rest := s[len(prefix):]
	colon := find_byte(rest, ':')
	if colon <= 0 || colon + 1 >= len(rest) {
		return 0, 0, false
	}
	sec_val, ok_sec := parse_i64(rest[:colon])
	nsec_val, ok_nsec := parse_i64(rest[colon + 1:])
	if !ok_sec || !ok_nsec || sec_val <= 0 || nsec_val < 0 || nsec_val >= 1_000_000_000 {
		return 0, 0, false
	}
	return sec_val, nsec_val, true
}

// Queries current host UTC wall-clock time synchronously over /dev/ttyAMA1 or /dev/hvc1
// and adjusts for half round-trip time using CLOCK_MONOTONIC. Bounded to 50 ms so
// older hosts that ignore DOKAR_TIME_REQ fall back cleanly to /dokar.cfg TIME_*.
sync_wall_clock_from_host :: proc "contextless" (ctrl_fd: i32) -> bool {
	if ctrl_fd < 0 {
		return false
	}
	TIMEOUT_NS :: i64(50_000_000)

	t0: Timespec
	_ = sys_clock_gettime(CLOCK_MONOTONIC, &t0)
	write_all_str(ctrl_fd, "\nDOKAR_TIME_REQ\n")

	line_buf: [64]u8
	line_len := 0
	chunk: [64]u8
	for {
		now: Timespec
		_ = sys_clock_gettime(CLOCK_MONOTONIC, &now)
		elapsed_ns := (now.tv_sec - t0.tv_sec) * 1_000_000_000 + (now.tv_nsec - t0.tv_nsec)
		if elapsed_ns >= TIMEOUT_NS {
			return false
		}
		rem_ms := i32((TIMEOUT_NS - elapsed_ns + 999_999) / 1_000_000)
		if rem_ms < 1 do rem_ms = 1
		if rem_ms > 50 do rem_ms = 50

		pfd := Pollfd{fd = ctrl_fd, events = POLLIN}
		pr := sys_poll(&pfd, 1, rem_ms)
		if pr < 0 {
			if -pr == EINTR do continue
			return false
		}
		if pr == 0 || (pfd.revents & POLLIN) == 0 {
			return false
		}

		n := sys_read(ctrl_fd, &chunk[0], len(chunk))
		if n <= 0 {
			if n < 0 && -n == EINTR do continue
			return false
		}
		for i := 0; i < n; i += 1 {
			ch := chunk[i]
			if ch == '\n' {
				t1: Timespec
				_ = sys_clock_gettime(CLOCK_MONOTONIC, &t1)
				if host_sec, host_nsec, ok := parse_ctrl_time_line(line_buf[:line_len]); ok {
					rtt_ns := (t1.tv_sec - t0.tv_sec) * 1_000_000_000 + (t1.tv_nsec - t0.tv_nsec)
					if rtt_ns < 0 do rtt_ns = 0
					adj_nsec := host_nsec + rtt_ns / 2
					adj_sec := host_sec + adj_nsec / 1_000_000_000
					adj_nsec = adj_nsec % 1_000_000_000
					ts := Timespec{tv_sec = adj_sec, tv_nsec = adj_nsec}
					_ = sys_clock_settime(CLOCK_REALTIME, &ts)
					return true
				}
				line_len = 0
			} else if ch != '\r' && line_len < len(line_buf) {
				line_buf[line_len] = ch
				line_len += 1
			}
		}
	}
}

open_serial_with_retry :: proc "contextless" (path: cstring, flags: u32, max_attempts: int) -> i32 {
	for attempt := 0; attempt < max_attempts; attempt += 1 {
		fd := sys_open(path, flags)
		if fd >= 0 {
			return fd
		}
		if -fd != ENOENT && -fd != ENODEV && -fd != ENXIO {
			return fd
		}
		ts := Timespec{tv_sec = 0, tv_nsec = 1_000_000}
		_ = sys_nanosleep(&ts)
	}
	return -ENOENT
}

load_module_if_present :: proc "contextless" (path: cstring) {
	fd := sys_open(path, O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return
	}
	_ = sys_finit_module(fd, "", 0)
	_ = sys_close(fd)
}

mount_root_blk :: proc "contextless" (dev, target: cstring, flags: uintptr) -> int {
	if r := sys_mount(dev, target, "ext4", flags, nil); r == 0 {
		return 0
	}
	return sys_mount(dev, target, "ext2", flags, nil)
}

effective_cap_drop_mask :: proc "contextless" (cfg: ^Run_Config) -> u64 {
	if cfg != nil && cfg.has_cap_drop_mask {
		return cfg.cap_drop_mask
	}
	return DEFAULT_DROPPED_CAPS_MASK
}

// Drops bounding and ambient capabilities according to `drop_mask` while still UID 0
// (holding CAP_SETPCAP), before any setgroups/setgid/setuid transition.
drop_container_bounding_capabilities :: proc "contextless" (drop_mask: u64) {
	for c := u32(0); c < LINUX_CAP_COUNT; c += 1 {
		if (drop_mask & (u64(1) << c)) != 0 {
			_ = sys_prctl(PR_CAPBSET_DROP, uintptr(c))
		}
	}
	_ = sys_prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL)
}

// Drops effective, permitted, and inheritable capabilities according to `drop_mask`.
drop_container_process_capabilities :: proc "contextless" (drop_mask: u64) {
	hdr := Cap_User_Header{version = LINUX_CAPABILITY_VERSION_3, pid = 0}
	data: [2]Cap_User_Data
	if sys_capget(&hdr, &data[0]) == 0 {
		lo_keep := ~u32(drop_mask & 0xFFFF_FFFF)
		hi_keep := ~u32((drop_mask >> 32) & 0xFFFF_FFFF)
		data[0].effective &= lo_keep
		data[0].permitted &= lo_keep
		data[0].inheritable &= lo_keep
		data[1].effective &= hi_keep
		data[1].permitted &= hi_keep
		data[1].inheritable &= hi_keep
		_ = sys_capset(&hdr, &data[0])
	}
}

// Drops Linux capabilities specified by `drop_mask` from bounding, ambient, effective,
// permitted, and inheritable sets.
drop_container_capabilities :: proc "contextless" (drop_mask: u64) {
	drop_container_bounding_capabilities(drop_mask)
	drop_container_process_capabilities(drop_mask)
}

// Walks `path` component-by-component strictly inside `root_fd` using O_NOFOLLOW | O_DIRECTORY,
// creating missing directories. Rejects ".." and any symlink component so untrusted image
// symlinks cannot escape into initramfs or overwrite files inside writable host bind mounts.
walk_create_dirs_nofollow :: proc "contextless" (
	root_fd: i32,
	path: []u8,
	create_leaf_dir: bool,
) -> (dir_fd: i32, leaf: []u8, err: int) {
	if root_fd < 0 || len(path) == 0 || path[0] != '/' {
		return -1, nil, -EINVAL
	}
	cur_fd := sys_openat(root_fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	if cur_fd < 0 {
		return -1, nil, int(cur_fd)
	}

	pos := 0
	for pos < len(path) {
		for pos < len(path) && path[pos] == '/' {
			pos += 1
		}
		if pos >= len(path) {
			break
		}
		start := pos
		for pos < len(path) && path[pos] != '/' {
			pos += 1
		}
		comp := path[start:pos]

		// Check if there are any further non-slash components after this one.
		next_pos := pos
		for next_pos < len(path) && path[next_pos] == '/' {
			next_pos += 1
		}
		is_last := (next_pos >= len(path))

		if len(comp) == 1 && comp[0] == '.' {
			continue
		}
		if len(comp) == 2 && comp[0] == '.' && comp[1] == '.' {
			_ = sys_close(cur_fd)
			return -1, nil, -EINVAL
		}
		if len(comp) >= 255 {
			_ = sys_close(cur_fd)
			return -1, nil, -ENAMETOOLONG
		}
		if is_last && !create_leaf_dir {
			return cur_fd, comp, 0
		}

		cbuf: [256]u8
		copy_bytes(cbuf[:], comp)
		cbuf[len(comp)] = 0
		cname := cstring(&cbuf[0])

		next_fd := sys_openat(cur_fd, cname, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
		if next_fd < 0 && -next_fd == ENOENT {
			mr := sys_mkdirat(cur_fd, cname, 0o755)
			if mr != 0 && -mr != EEXIST {
				_ = sys_close(cur_fd)
				return -1, nil, mr
			}
			next_fd = sys_openat(cur_fd, cname, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
		}
		if next_fd < 0 {
			_ = sys_close(cur_fd)
			return -1, nil, int(next_fd)
		}
		_ = sys_close(cur_fd)
		cur_fd = next_fd
	}

	if !create_leaf_dir {
		_ = sys_close(cur_fd)
		return -1, nil, -EINVAL
	}
	return cur_fd, nil, 0
}

ensure_mount_dir :: proc "contextless" (root, guest_path: cstring, out_buf: []u8) -> int {
	if root == nil || guest_path == nil {
		return -EINVAL
	}
	rb := cstr_bytes(root)
	gb := cstr_bytes(guest_path)
	if len(gb) == 0 || gb[0] != '/' {
		return -EINVAL
	}
	if len(rb) + len(gb) + 1 > len(out_buf) {
		return -ENAMETOOLONG
	}
	root_fd := sys_open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	if root_fd < 0 {
		return int(root_fd)
	}
	defer _ = sys_close(root_fd)

	dir_fd, _, werr := walk_create_dirs_nofollow(root_fd, gb, true)
	if werr != 0 {
		return werr
	}
	_ = sys_close(dir_fd)

	copy_bytes(out_buf, rb)
	copy_bytes(out_buf[len(rb):], gb)
	out_buf[len(rb) + len(gb)] = 0
	return 0
}

ensure_mount_file :: proc "contextless" (root, guest_path: cstring, out_buf: []u8) -> int {
	if root == nil || guest_path == nil {
		return -EINVAL
	}
	rb := cstr_bytes(root)
	gb := cstr_bytes(guest_path)
	if len(gb) == 0 || gb[0] != '/' {
		return -EINVAL
	}
	if len(rb) + len(gb) + 1 > len(out_buf) {
		return -ENAMETOOLONG
	}
	root_fd := sys_open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	if root_fd < 0 {
		return int(root_fd)
	}
	defer _ = sys_close(root_fd)

	parent_fd, leaf, werr := walk_create_dirs_nofollow(root_fd, gb, false)
	if werr != 0 {
		return werr
	}
	defer _ = sys_close(parent_fd)

	cbuf: [256]u8
	copy_bytes(cbuf[:], leaf)
	cbuf[len(leaf)] = 0
	cname := cstring(&cbuf[0])

	st: Stat
	if r := sys_fstatat(parent_fd, cname, &st, AT_SYMLINK_NOFOLLOW); r == 0 {
		ftype := st.st_mode & S_IFMT
		if ftype == S_IFLNK {
			return -ELOOP
		}
		if is_dir_mode(st.st_mode) {
			return -EISDIR
		}
		if ftype != S_IFREG {
			return -EINVAL
		}
	} else if -r == ENOENT {
		fd := sys_openat(parent_fd, cname, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o644)
		if fd < 0 {
			return int(fd)
		}
		_ = sys_close(fd)
	} else {
		return r
	}

	copy_bytes(out_buf, rb)
	copy_bytes(out_buf[len(rb):], gb)
	out_buf[len(rb) + len(gb)] = 0
	return 0
}

mount_virtiofs_retry :: proc "contextless" (tag, target: cstring, read_only: bool) -> int {
	flags := read_only ? MS_RDONLY : uintptr(0)
	for attempt := 0; attempt < 100; attempt += 1 {
		r := sys_mount(tag, target, "virtiofs", flags, nil)
		if r == 0 {
			return 0
		}
		if -r != ENODEV {
			return r
		}
		ts := Timespec{tv_sec = 0, tv_nsec = 2_000_000}
		_ = sys_nanosleep(&ts)
	}
	return -ENODEV
}

// Mounts Apple Rosetta 2 VirtIO-FS read-only at /mnt/rosetta, mounts binfmt_misc inside
// <new_root>/proc/sys/fs/binfmt_misc (so the binfmt_misc superblock survives detaching
// initramfs /proc and pivot_root), registers x86_64 ELF magic with OCF (fix-binary), and
// optionally launches /mnt/rosetta/rosettad in an isolated initramfs tmpfs cache dir when
// ROSETTA_CACHE=1. Caller detaches /mnt/rosetta before switching into <new_root> so zero
// Rosetta files leak into the container rootfs.
setup_rosetta_binfmt :: proc "contextless" (
	tag: cstring,
	new_root: cstring,
	enable_cache: bool,
	app_fd, ctrl_fd, exec_fd: i32,
) -> (rosettad_pid: i32, mounted: bool) {
	rosettad_pid = -1
	_ = sys_mkdir("/mnt/rosetta", 0o755)
	if r := mount_virtiofs_retry(tag, "/mnt/rosetta", true); r != 0 {
		log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
		if log_fd >= 0 {
			emsg: [256]u8
			ep := append_str(emsg[:], 0, "failed to mount Rosetta virtiofs ")
			ep = append_cstr(emsg[:], ep, tag)
			log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
			tcdrain(log_fd)
		}
		report_exit_and_poweroff(ctrl_fd, 125)
	}

	bm_dir_buf: [128]u8
	bm_dir := join_root_path(bm_dir_buf[:], new_root, "/proc/sys/fs/binfmt_misc")
	if r := sys_mount("binfmt_misc", bm_dir, "binfmt_misc", 0, nil); r != 0 && -r != EBUSY {
		log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
		if log_fd >= 0 {
			log_err_errno_fd(log_fd, "failed to mount binfmt_misc", -r)
			tcdrain(log_fd)
		}
		report_exit_and_poweroff(ctrl_fd, 125)
	}

	bm_reg_buf: [160]u8
	bm_reg := join_root_path(bm_reg_buf[:], new_root, "/proc/sys/fs/binfmt_misc/register")
	rfd := sys_open(bm_reg, O_WRONLY | O_CLOEXEC)
	if rfd < 0 {
		log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
		if log_fd >= 0 {
			log_err_errno_fd(log_fd, "failed to open binfmt_misc/register", -int(rfd))
			tcdrain(log_fd)
		}
		report_exit_and_poweroff(ctrl_fd, 125)
	}
	reg_str := ROSETTA_BINFMT_REG
	wn := sys_write(rfd, raw_data(reg_str), len(reg_str))
	_ = sys_close(rfd)
	if wn != len(reg_str) && !(wn < 0 && -wn == EEXIST) {
		err := (wn < 0) ? -wn : EIO
		log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
		if log_fd >= 0 {
			log_err_errno_fd(log_fd, "failed to register Rosetta binfmt_misc handler", err)
			tcdrain(log_fd)
		}
		report_exit_and_poweroff(ctrl_fd, 125)
	}

	rst: Stat
	if enable_cache && sys_stat("/mnt/rosetta/rosettad", &rst) == 0 && is_reg_mode(rst.st_mode) {
		_ = sys_mkdir("/run", 0o755)
		_ = sys_mkdir("/run/rosettad", 0o700)
		_ = sys_mount("tmpfs", "/run/rosettad", "tmpfs", MS_NOSUID | MS_NODEV, "mode=700,size=256m")
		sync_pipe := [2]i32{-1, -1}
		has_sync := (sys_pipe(&sync_pipe, O_CLOEXEC) == 0)
		rpid := sys_fork()
		if rpid == 0 {
			if has_sync do _ = sys_close(sync_pipe[0])
			if ctrl_fd >= 0 do _ = sys_close(ctrl_fd)
			if exec_fd >= 0 do _ = sys_close(exec_fd)
			if app_fd >= 0 do _ = sys_close(app_fd)
			if g_initramfs_root_fd >= 0 do _ = sys_close(g_initramfs_root_fd)
			_ = sys_setsid()
			nfd := sys_open("/dev/null", O_RDWR)
			if nfd >= 0 {
				_ = sys_dup2(nfd, STDIN_FILENO)
				_ = sys_dup2(nfd, STDOUT_FILENO)
				_ = sys_dup2(nfd, STDERR_FILENO)
				if nfd > 2 do _ = sys_close(nfd)
			}
			argv := [4]cstring{"/mnt/rosetta/rosettad", "daemon", "/run/rosettad", nil}
			envp := [2]cstring{"HOME=/run/rosettad", nil}
			_ = sys_execve("/mnt/rosetta/rosettad", &argv[0], &envp[0])
			sys_exit(1)
		}
		if has_sync {
			_ = sys_close(sync_pipe[1])
			if rpid > 0 {
				b: u8 = 0
				for {
					rn := sys_read(sync_pipe[0], &b, 1)
					if rn < 0 && -rn == EINTR do continue
					break
				}
			}
			_ = sys_close(sync_pipe[0])
		}
		if rpid > 0 {
			rosettad_pid = rpid
		}
	}

	return rosettad_pid, true
}

dir_is_empty :: proc "contextless" (dir_path: cstring) -> bool {
	fd := sys_open(dir_path, O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return false
	}
	defer _ = sys_close(fd)
	dbuf: [1024]u8
	for {
		n := sys_getdents64(fd, &dbuf[0], len(dbuf))
		if n <= 0 {
			return true
		}
		pos := 0
		for pos + 19 <= n {
			reclen := int(u16(dbuf[pos + 16]) | (u16(dbuf[pos + 17]) << 8))
			if reclen <= 0 || pos + reclen > n {
				break
			}
			name_ptr := cstring(&dbuf[pos + 19])
			nb := cstr_bytes(name_ptr)
			is_dot := (len(nb) == 1 && nb[0] == '.') || (len(nb) == 2 && nb[0] == '.' && nb[1] == '.')
			if !is_dot && len(nb) > 0 {
				return false
			}
			pos += reclen
		}
	}
	return true
}

copy_file_to_volume :: proc "contextless" (src_path, dst_path: cstring, mode, uid, gid: u32) {
	sfd := sys_open(src_path, O_RDONLY | O_CLOEXEC)
	if sfd < 0 {
		return
	}
	defer _ = sys_close(sfd)
	dfd := sys_open(dst_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode & 0o7777)
	if dfd < 0 {
		return
	}
	for {
		n := sys_read(sfd, &g_vol_copy_buf[0], len(g_vol_copy_buf))
		if n < 0 {
			if -n == EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break
		}
		off := 0
		for off < n {
			w := sys_write(dfd, &g_vol_copy_buf[off], n - off)
			if w < 0 {
				if -w == EINTR {
					continue
				}
				off = n
				break
			}
			if w == 0 {
				break
			}
			off += w
		}
	}
	_ = sys_close(dfd)
	_ = sys_chown(dst_path, uid, gid)
	_ = sys_chmod(dst_path, mode & 0o7777)
}

copy_dir_contents_to_volume :: proc "contextless" (src_dir, dst_dir: cstring, depth: int) {
	if depth >= 32 {
		return
	}
	fd := sys_open(src_dir, O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return
	}
	defer _ = sys_close(fd)
	dbuf: [2048]u8
	for {
		n := sys_getdents64(fd, &dbuf[0], len(dbuf))
		if n <= 0 {
			break
		}
		pos := 0
		for pos + 19 <= n {
			reclen := int(u16(dbuf[pos + 16]) | (u16(dbuf[pos + 17]) << 8))
			if reclen <= 0 || pos + reclen > n {
				break
			}
			name_ptr := cstring(&dbuf[pos + 19])
			nb := cstr_bytes(name_ptr)
			pos += reclen
			is_dot := (len(nb) == 1 && nb[0] == '.') || (len(nb) == 2 && nb[0] == '.' && nb[1] == '.')
			if is_dot || len(nb) == 0 {
				continue
			}

			src_child: [1024]u8
			sp := append_cstr(src_child[:], 0, src_dir)
			if sp > 0 && src_child[sp - 1] != '/' && sp < len(src_child) - 1 {
				src_child[sp] = '/'
				sp += 1
			}
			sp = append_bytes(src_child[:], sp, nb)
			if sp >= len(src_child) - 1 {
				continue
			}
			src_child[sp] = 0

			dst_child: [1024]u8
			dp := append_cstr(dst_child[:], 0, dst_dir)
			if dp > 0 && dst_child[dp - 1] != '/' && dp < len(dst_child) - 1 {
				dst_child[dp] = '/'
				dp += 1
			}
			dp = append_bytes(dst_child[:], dp, nb)
			if dp >= len(dst_child) - 1 {
				continue
			}
			dst_child[dp] = 0

			sc := cstring(&src_child[0])
			dc := cstring(&dst_child[0])
			st: Stat
			if sys_lstat(sc, &st) != 0 {
				continue
			}
			ftype := st.st_mode & S_IFMT
			if ftype == S_IFDIR {
				_ = sys_mkdir(dc, st.st_mode & 0o7777)
				copy_dir_contents_to_volume(sc, dc, depth + 1)
				_ = sys_chown(dc, st.st_uid, st.st_gid)
				_ = sys_chmod(dc, st.st_mode & 0o7777)
			} else if ftype == S_IFREG {
				copy_file_to_volume(sc, dc, st.st_mode, st.st_uid, st.st_gid)
			} else if ftype == S_IFLNK {
				lbuf: [1024]u8
				ln := sys_readlink(sc, &lbuf[0], len(lbuf) - 1)
				if ln > 0 {
					lbuf[ln] = 0
					_ = sys_symlink(cstring(&lbuf[0]), dc)
					_ = sys_lchown(dc, st.st_uid, st.st_gid)
				}
			}
		}
	}
}

path_is_existing_dir :: proc "contextless" (root, guest_path: cstring) -> bool {
	if root == nil || guest_path == nil {
		return false
	}
	rb := cstr_bytes(root)
	gb := cstr_bytes(guest_path)
	if len(gb) == 0 || gb[0] != '/' {
		return false
	}
	buf: [1024]u8
	if len(rb) + len(gb) + 1 > len(buf) {
		return false
	}
	copy_bytes(buf[:], rb)
	copy_bytes(buf[len(rb):], gb)
	buf[len(rb) + len(gb)] = 0
	st: Stat
	if sys_stat(cstring(&buf[0]), &st) != 0 {
		return false
	}
	return is_dir_mode(st.st_mode)
}

hosts_has_line :: proc "contextless" (existing: []u8, ip_bytes: []u8, host_bytes: []u8) -> bool {
	pos := 0
	for pos < len(existing) {
		line_start := pos
		for pos < len(existing) && existing[pos] != '\n' {
			pos += 1
		}
		line_end := pos
		if pos < len(existing) && existing[pos] == '\n' {
			pos += 1
		}
		line := existing[line_start:line_end]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		if len(line) == len(ip_bytes) + 1 + len(host_bytes) {
			sep := line[len(ip_bytes)]
			if (sep == '\t' || sep == ' ') &&
				bytes_eq(line[:len(ip_bytes)], ip_bytes) &&
				bytes_eq(line[len(ip_bytes) + 1:], host_bytes) {
				return true
			}
		}
	}
	return false
}

write_extra_hosts_file :: proc "contextless" (hosts: []Extra_Host) {
	if len(hosts) == 0 {
		return
	}
	etc_fd := sys_open("/etc", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	if etc_fd < 0 {
		return
	}
	defer _ = sys_close(etc_fd)

	hst: Stat
	if sys_fstatat(etc_fd, "hosts", &hst, AT_SYMLINK_NOFOLLOW) == 0 && !is_reg_mode(hst.st_mode) {
		return
	}
	fd := sys_openat(etc_fd, "hosts", O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o644)
	if fd < 0 {
		// Read-only rootfs returns EROFS; user-space DNS handler still resolves custom hosts.
		return
	}
	fst: Stat
	if sys_fstat(fd, &fst) != 0 || !is_reg_mode(fst.st_mode) {
		_ = sys_close(fd)
		return
	}
	existing: [4096]u8
	existing_len := 0
	for existing_len < len(existing) {
		n := sys_read(fd, &existing[existing_len], len(existing) - existing_len)
		if n < 0 {
			if -n == EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break
		}
		existing_len += n
	}
	need_leading_nl := existing_len > 0 && existing[existing_len - 1] != '\n'
	for i := 0; i < len(hosts); i += 1 {
		ip_b := cstr_bytes(hosts[i].ip)
		host_b := cstr_bytes(hosts[i].hostname)
		if len(ip_b) == 0 || len(host_b) == 0 {
			continue
		}
		if hosts_has_line(existing[:existing_len], ip_b, host_b) {
			continue
		}
		line: [320]u8
		p := 0
		if need_leading_nl {
			line[p] = '\n'
			p += 1
			need_leading_nl = false
		}
		p = append_bytes(line[:], p, ip_b)
		if p < len(line) {
			line[p] = '\t'
			p += 1
		}
		p = append_bytes(line[:], p, host_b)
		if p < len(line) {
			line[p] = '\n'
			p += 1
		}
		write_all(fd, line[:p])
	}
	_ = sys_close(fd)
}

exec_container_child :: proc "contextless" (cfg: ^Run_Config) -> ! {
	eff_has_uid := cfg.has_uid
	eff_uid := cfg.uid
	eff_has_gid := cfg.has_gid
	eff_gid := cfg.gid
	if eff_has_uid && !eff_has_gid {
		p_gid: u32 = 0
		_ = lookup_passwd_by_uid("/etc/passwd", eff_uid, &p_gid, nil, nil, nil, nil)
		eff_gid = p_gid
		eff_has_gid = true
	}

	cap_drop_mask := effective_cap_drop_mask(cfg)
	drop_container_bounding_capabilities(cap_drop_mask)

	if eff_has_uid || eff_has_gid {
		if r := sys_setgroups(0, nil); r != 0 {
			write_child_err("setgroups failed", nil, -r)
			sys_exit(125)
		}
	}
	if eff_has_gid {
		if r := sys_setgid(eff_gid); r != 0 {
			write_child_err("setgid failed", nil, -r)
			sys_exit(125)
		}
	}
	if eff_has_uid {
		if r := sys_setuid(eff_uid); r != 0 {
			write_child_err("setuid failed", nil, -r)
			sys_exit(125)
		}
	}
	drop_container_process_capabilities(cap_drop_mask)
	if cfg.workdir != nil && cstr_len(cfg.workdir) > 0 {
		if r := sys_chdir(cfg.workdir); r != 0 {
			write_child_err("chdir failed for", cfg.workdir, -r)
			sys_exit(125)
		}
	}
	err := execvp_with_env(cfg.argv[0], &cfg.argv[0], &g_env)
	write_child_err("exec failed for", cfg.argv[0], err)
	sys_exit(err == ENOENT ? 127 : 126)
}

run_container :: proc "contextless" () -> ! {
	if !parse_run_config("/dokar.cfg", &g_cfg) {
		poweroff_now()
	}
	// Immediately remove /dokar.cfg (which contains container env vars/secrets) from initramfs.
	_ = sys_unlink("/dokar.cfg")
	if g_cfg.has_time {
		ts := Timespec{
			tv_sec  = g_cfg.time_sec,
			tv_nsec = g_cfg.time_nsec,
		}
		_ = sys_clock_settime(CLOCK_REALTIME, &ts)
	}

	_ = sys_mkdir("/dev", 0o755)
	_ = sys_mount("devtmpfs", "/dev", "devtmpfs", 0, nil)
	_ = sys_mkdir("/proc", 0o755)
	_ = sys_mount("proc", "/proc", "proc", 0, nil)
	// Match Docker Engine >= 20.10 default: allow non-root processes inside the container's
	// isolated network namespace to bind privileged ports (< 1024), e.g. pgadmin4 binding :80.
	if ufd := sys_open("/proc/sys/net/ipv4/ip_unprivileged_port_start", O_WRONLY | O_CLOEXEC); ufd >= 0 {
		write_all_str(ufd, "0\n")
		_ = sys_close(ufd)
	}
	_ = sys_mkdir("/sys", 0o755)
	_ = sys_mount("sysfs", "/sys", "sysfs", 0, nil)
	_ = sys_mkdir("/mnt", 0o755)

	app_fd: i32 = -1
	ctrl_fd: i32 = -1
	exec_fd: i32 = -1
	use_hvc := g_cfg.console_hvc

	if !use_hvc {
		app_fd = sys_open("/dev/ttyAMA0", O_RDWR | O_NOCTTY)
		if app_fd < 0 {
			// Auto-fallback to VirtIO console (/dev/hvc0..2) when PL011 is absent
			// (e.g. Apple Virtualization.framework without explicit CONSOLE=hvc).
			use_hvc = true
		}
	}
	if use_hvc {
		max_wait := g_cfg.console_hvc ? 500 : 100
		app_fd = open_serial_with_retry("/dev/hvc0", O_RDWR | O_NOCTTY, max_wait)
		if app_fd >= 0 {
			ctrl_fd = open_serial_with_retry("/dev/hvc1", O_RDWR | O_NOCTTY | O_CLOEXEC, 50)
			exec_fd = open_serial_with_retry("/dev/hvc2", O_RDWR | O_NOCTTY | O_CLOEXEC, 50)
		}
	} else {
		ctrl_fd = sys_open("/dev/ttyAMA1", O_RDWR | O_NOCTTY | O_CLOEXEC)
		exec_fd = sys_open("/dev/ttyAMA2", O_RDWR | O_NOCTTY | O_CLOEXEC)
	}
	if app_fd < 0 {
		app_fd = sys_open("/dev/console", O_RDWR | O_NOCTTY)
	}

	if ctrl_fd >= 0 {
		set_fd_raw(ctrl_fd)
		_ = sync_wall_clock_from_host(ctrl_fd)
	}
	if exec_fd >= 0 {
		set_fd_raw(exec_fd)
		_ = sys_fcntl(exec_fd, F_SETFL, uintptr(O_NONBLOCK))
	}

	has_upper_dev := g_cfg.overlay_upper_dev != nil
	want_overlay := (g_cfg.use_overlay || has_upper_dev) && !g_cfg.read_only
	mod_st: Stat
	if sys_stat("/lib/modules", &mod_st) == 0 {
		load_module_if_present("/lib/modules/virtio_mmio.ko")
		load_module_if_present("/lib/modules/virtio_blk.ko")
		load_module_if_present("/lib/modules/virtio_balloon.ko")
		load_module_if_present("/lib/modules/crc16.ko")
		load_module_if_present("/lib/modules/mbcache.ko")
		load_module_if_present("/lib/modules/jbd2.ko")
		load_module_if_present("/lib/modules/ext4.ko")

		if want_overlay || (g_cfg.read_only && g_cfg.tmpfs_count > 0) {
			load_module_if_present("/lib/modules/overlay.ko")
		}
		if g_cfg.enable_net {
			load_module_if_present("/lib/modules/failover.ko")
			load_module_if_present("/lib/modules/net_failover.ko")
			load_module_if_present("/lib/modules/virtio_net.ko")
		}
		has_rosetta := g_cfg.rosetta_tag != nil && cstr_len(g_cfg.rosetta_tag) > 0
		if g_cfg.mount_count > 0 || has_rosetta {
			load_module_if_present("/lib/modules/fuse.ko")
			load_module_if_present("/lib/modules/virtiofs.ko")
		}
	}
	// Lock kernel module loading once required drivers are loaded.
	if mfd := sys_open("/proc/sys/kernel/modules_disabled", O_WRONLY | O_CLOEXEC); mfd >= 0 {
		write_all_str(mfd, "1\n")
		_ = sys_close(mfd)
	}

	st: Stat
	dev_ready := false
	for attempt := 0; attempt < 2000; attempt += 1 {
		if sys_stat(g_cfg.root_dev, &st) == 0 {
			dev_ready = true
			break
		}
		ts := Timespec{tv_sec = 0, tv_nsec = 1_000_000}
		_ = sys_nanosleep(&ts)
	}
	if !dev_ready {
		if app_fd >= 0 {
			emsg: [128]u8
			p := append_str(emsg[:], 0, "root block device ")
			p = append_cstr(emsg[:], p, g_cfg.root_dev)
			p = append_str(emsg[:], p, " did not appear")
			log_err_bytes_fd(app_fd, emsg[:p])
			tcdrain(app_fd)
		}
		report_exit_and_poweroff(ctrl_fd, 125)
	}

	if has_upper_dev {
		for k := 0; k < g_cfg.overlay_lower_count; k += 1 {
			ldev := g_cfg.overlay_lower_devs[k]
			l_ready := false
			for attempt := 0; attempt < 2000; attempt += 1 {
				if sys_stat(ldev, &st) == 0 {
					l_ready = true
					break
				}
				ts := Timespec{tv_sec = 0, tv_nsec = 1_000_000}
				_ = sys_nanosleep(&ts)
			}
			if !l_ready {
				if app_fd >= 0 {
					log_err_bytes_fd(app_fd, transmute([]u8)string("overlay lower delta block device did not appear"))
					tcdrain(app_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
		}

		upper_ready := false
		for attempt := 0; attempt < 2000; attempt += 1 {
			if sys_stat(g_cfg.overlay_upper_dev, &st) == 0 {
				upper_ready = true
				break
			}
			ts := Timespec{tv_sec = 0, tv_nsec = 1_000_000}
			_ = sys_nanosleep(&ts)
		}
		if !upper_ready {
			if app_fd >= 0 {
				emsg: [128]u8
				p := append_str(emsg[:], 0, "overlay upper block device ")
				p = append_cstr(emsg[:], p, g_cfg.overlay_upper_dev)
				p = append_str(emsg[:], p, " did not appear")
				log_err_bytes_fd(app_fd, emsg[:p])
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
	}

	new_root: cstring = want_overlay ? "/mnt/root" : "/mnt"

	if want_overlay {
		_ = sys_mkdir("/mnt/lower", 0o755)
		_ = sys_mkdir("/mnt/upper", 0o755)
		_ = sys_mkdir("/mnt/root", 0o755)

		if r := mount_root_blk(g_cfg.root_dev, "/mnt/lower", MS_RDONLY | MS_NOATIME | MS_NODIRATIME); r != 0 {
			if app_fd >= 0 {
				log_err_errno_fd(app_fd, "failed to mount lower rootfs read-only", -r)
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
		for k := 0; k < g_cfg.overlay_lower_count; k += 1 {
			lpath: [32]u8
			lp := append_str(lpath[:], 0, "/mnt/l")
			lp = append_u64(lpath[:], lp, u64(k))
			lpath[lp] = 0
			_ = sys_mkdir(cstring(&lpath[0]), 0o755)
			if r := mount_root_blk(g_cfg.overlay_lower_devs[k], cstring(&lpath[0]), MS_RDONLY | MS_NOATIME | MS_NODIRATIME); r != 0 {
				if app_fd >= 0 {
					log_err_errno_fd(app_fd, "failed to mount overlay lower delta read-only", -r)
					tcdrain(app_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
		}

		if has_upper_dev {
			if r := mount_root_blk(g_cfg.overlay_upper_dev, "/mnt/upper", MS_NOATIME | MS_NODIRATIME); r != 0 {
				if app_fd >= 0 {
					log_err_errno_fd(app_fd, "failed to mount block overlay upper rw", -r)
					tcdrain(app_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
			g_overlay_upper_mounted = true
		} else {
			if r := sys_mount("tmpfs", "/mnt/upper", "tmpfs", 0, nil); r != 0 {
				if app_fd >= 0 {
					log_err_errno_fd(app_fd, "failed to mount tmpfs for overlay upper", -r)
					tcdrain(app_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
		}
		r1 := sys_mkdir("/mnt/upper/upper", 0o755)
		r2 := sys_mkdir("/mnt/upper/work", 0o755)
		if (r1 != 0 && -r1 != EEXIST) || (r2 != 0 && -r2 != EEXIST) {
			err := (r1 != 0 && -r1 != EEXIST) ? -r1 : -r2
			if app_fd >= 0 {
				log_err_errno_fd(app_fd, "failed to create overlay upper/work dirs", err)
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}

		// Build OverlayFS mount options with topmost (newest) delta lowerdir listed first.
		ov_opts: [512]u8
		op := append_str(ov_opts[:], 0, "lowerdir=")
		for k := g_cfg.overlay_lower_count - 1; k >= 0; k -= 1 {
			op = append_str(ov_opts[:], op, "/mnt/l")
			op = append_u64(ov_opts[:], op, u64(k))
			op = append_str(ov_opts[:], op, "/upper:")
		}
		op = append_str(ov_opts[:], op, "/mnt/lower,upperdir=/mnt/upper/upper,workdir=/mnt/upper/work")
		base_op := op
		if has_upper_dev {
			// Build RUN overlayfs: `volatile` makes guest fsync()/fdatasync()/syncfs()
			// instant no-ops while umount("/mnt/root") + umount("/mnt/upper") still
			// cleanly flushes all dirty pages to /dev/vdb before poweroff.
			op = append_str(ov_opts[:], op, ",volatile")
		}
		ov_opts[op] = 0

		ov_flags := MS_NOATIME | MS_NODIRATIME
		r_ov := sys_mount("overlay", "/mnt/root", "overlay", ov_flags, cstring(&ov_opts[0]))
		if r_ov != 0 && has_upper_dev {
			// Fallback without `volatile` if a custom kernel does not support it.
			ov_opts[base_op] = 0
			r_ov = sys_mount("overlay", "/mnt/root", "overlay", ov_flags, cstring(&ov_opts[0]))
		}
		if r_ov != 0 {
			if app_fd >= 0 {
				log_err_errno_fd(app_fd, "failed to mount overlayfs on /mnt/root", -r_ov)
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
	} else {
		if g_cfg.read_only && g_cfg.tmpfs_count > 0 {
			_ = sys_mkdir("/mnt/lower", 0o755)
			if r := mount_root_blk(g_cfg.root_dev, "/mnt/lower", MS_RDONLY); r != 0 {
				if app_fd >= 0 {
					log_err_errno_fd(app_fd, "failed to mount rootfs", -r)
					tcdrain(app_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
			new_root = "/mnt/lower"
			missing_tmpfs_dir := false
			for i := 0; i < g_cfg.tmpfs_count; i += 1 {
				if !path_is_existing_dir("/mnt/lower", g_cfg.tmpfs_mounts[i].guest_path) {
					missing_tmpfs_dir = true
					break
				}
			}
			if missing_tmpfs_dir {
				// Create missing tmpfs mountpoints on a read-only overlay upper layer without
				// ever writing to the immutable base rootfs block device.
				load_module_if_present("/lib/modules/overlay.ko")
				_ = sys_mkdir("/mnt/upper", 0o755)
				_ = sys_mkdir("/mnt/root", 0o755)
				if sys_mount("tmpfs", "/mnt/upper", "tmpfs", 0, nil) == 0 {
					_ = sys_mkdir("/mnt/upper/upper", 0o755)
					_ = sys_mkdir("/mnt/upper/work", 0o755)
					if sys_mount("overlay", "/mnt/root", "overlay", 0, "lowerdir=/mnt/lower,upperdir=/mnt/upper/upper,workdir=/mnt/upper/work") == 0 {
						tmp_target: [1024]u8
						for i := 0; i < g_cfg.tmpfs_count; i += 1 {
							_ = ensure_mount_dir("/mnt/root", g_cfg.tmpfs_mounts[i].guest_path, tmp_target[:])
						}
						_ = sys_mount(nil, "/mnt/root", nil, MS_REMOUNT | MS_RDONLY, nil)
						new_root = "/mnt/root"
					}
				}
			}
		} else {
			mflags := g_cfg.read_only ? MS_RDONLY : uintptr(0)
			if r := mount_root_blk(g_cfg.root_dev, "/mnt", mflags); r != 0 {
				if app_fd >= 0 {
					log_err_errno_fd(app_fd, "failed to mount rootfs", -r)
					tcdrain(app_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
		}
	}

	// Mount a minimal private tmpfs at <new_root>/dev populated ONLY with safe container
	// device nodes (never expose /dev/ttyAMA*, /dev/hvc*, /dev/vda*, or /dev/mem).
	{
		mp: [64]u8
		p := join_root_path(mp[:], new_root, "/dev")
		_ = sys_mkdir(p, 0o755)
		_ = sys_mount("tmpfs", p, "tmpfs", MS_NOSUID, "mode=755,size=65536k")

		dev_fd := sys_open(p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
		if dev_fd >= 0 {
			old_umask := sys_umask(0)
			Dev_Node :: struct {
				name: cstring,
				mode: u32,
				maj:  u32,
				min:  u32,
			}
			nodes := [?]Dev_Node{
				{"null",    S_IFCHR | 0o666, 1, 3},
				{"zero",    S_IFCHR | 0o666, 1, 5},
				{"full",    S_IFCHR | 0o666, 1, 7},
				{"random",  S_IFCHR | 0o666, 1, 8},
				{"urandom", S_IFCHR | 0o666, 1, 9},
				{"tty",     S_IFCHR | 0o666, 5, 0},
				{"console", S_IFCHR | 0o620, 5, 1},
			}
			for ni := 0; ni < len(nodes); ni += 1 {
				n := nodes[ni]
				_ = sys_mknodat(dev_fd, n.name, n.mode, linux_makedev(n.maj, n.min))
				_ = sys_fchmodat(dev_fd, n.name, n.mode & 0o777, 0)
			}

			_ = sys_mkdirat(dev_fd, "pts", 0o755)
			p_pts := join_root_path(mp[:], new_root, "/dev/pts")
			if sys_mount("devpts", p_pts, "devpts", MS_NOSUID | MS_NOEXEC, "newinstance,ptmxmode=0666,mode=620,gid=5") != 0 {
				_ = sys_mount("devpts", p_pts, "devpts", MS_NOSUID | MS_NOEXEC, "gid=5,mode=620,ptmxmode=0666")
			}

			ptmx_st: Stat
			if sys_fstatat(dev_fd, "pts/ptmx", &ptmx_st, AT_SYMLINK_NOFOLLOW) == 0 {
				_ = sys_symlinkat("pts/ptmx", dev_fd, "ptmx")
			} else {
				_ = sys_mknodat(dev_fd, "ptmx", S_IFCHR | 0o666, linux_makedev(5, 2))
				_ = sys_fchmodat(dev_fd, "ptmx", 0o666, 0)
			}

			_ = sys_mkdirat(dev_fd, "shm", 0o1777)
			p_shm := join_root_path(mp[:], new_root, "/dev/shm")
			_ = sys_mount("tmpfs", p_shm, "tmpfs", MS_NOSUID | MS_NODEV, "mode=1777,size=256m")

			_ = sys_symlinkat("/proc/self/fd", dev_fd, "fd")
			_ = sys_symlinkat("/proc/self/fd/0", dev_fd, "stdin")
			_ = sys_symlinkat("/proc/self/fd/1", dev_fd, "stdout")
			_ = sys_symlinkat("/proc/self/fd/2", dev_fd, "stderr")

			_ = sys_umask(old_umask)
			_ = sys_close(dev_fd)
		}

		p = join_root_path(mp[:], new_root, "/proc")
		_ = sys_mkdir(p, 0o755)
		_ = sys_mount("proc", p, "proc", 0, nil)

		p = join_root_path(mp[:], new_root, "/sys")
		_ = sys_mkdir(p, 0o755)
		_ = sys_mount("sysfs", p, "sysfs", 0, nil)
	}

	rosettad_pid: i32 = -1
	rosetta_mounted := false
	if g_cfg.rosetta_tag != nil && cstr_len(g_cfg.rosetta_tag) > 0 {
		rosettad_pid, rosetta_mounted = setup_rosetta_binfmt(g_cfg.rosetta_tag, new_root, g_cfg.rosetta_cache, app_fd, ctrl_fd, exec_fd)
	}

	// Phase 1: Initialize empty named volumes from the unshadowed container image rootfs BEFORE
	// any bind mounts are applied. Without this two-phase order, a parent bind mount (e.g.
	// ./frontend:/app) shadows the image's /app/node_modules before the child named volume
	// (frontend-node-modules:/app/node_modules) copies up, wrongly copying host files instead
	// of image contents.
	staged_vol: [MAX_BIND_MOUNTS]bool
	for i := 0; i < g_cfg.mount_count; i += 1 {
		m := &g_cfg.mounts[i]
		if m.is_file || !m.is_volume || m.read_only {
			continue
		}
		img_src: [1024]u8
		rb := cstr_bytes(new_root)
		gb := cstr_bytes(m.guest_path)
		if len(rb) + len(gb) + 1 > len(img_src) {
			continue
		}
		copy_bytes(img_src[:], rb)
		copy_bytes(img_src[len(rb):], gb)
		img_src[len(rb) + len(gb)] = 0
		orig_st: Stat
		if sys_stat(cstring(&img_src[0]), &orig_st) != 0 || !is_dir_mode(orig_st.st_mode) {
			continue
		}
		_ = sys_mkdir("/dokar-vol", 0o755)
		stage_dir: [64]u8
		sp := append_str(stage_dir[:], 0, "/dokar-vol/")
		sp = append_u64(stage_dir[:], sp, u64(i))
		stage_dir[sp] = 0
		_ = sys_mkdir(cstring(&stage_dir[0]), 0o755)
		if r := mount_virtiofs_retry(m.tag, cstring(&stage_dir[0]), false); r != 0 {
			log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
			if log_fd >= 0 {
				emsg: [256]u8
				ep := append_str(emsg[:], 0, "failed to mount virtiofs ")
				ep = append_cstr(emsg[:], ep, m.tag)
				ep = append_str(emsg[:], ep, " at ")
				ep = append_cstr(emsg[:], ep, m.guest_path)
				log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
				tcdrain(log_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
		if dir_is_empty(cstring(&stage_dir[0])) {
			copy_dir_contents_to_volume(cstring(&img_src[0]), cstring(&stage_dir[0]), 0)
			_ = sys_chown(cstring(&stage_dir[0]), orig_st.st_uid, orig_st.st_gid)
			_ = sys_chmod(cstring(&stage_dir[0]), orig_st.st_mode & 0o7777)
		}
		staged_vol[i] = true
	}

	// Phase 2: Mount all bind/volume mounts sorted by guest_path length ascending (stable
	// insertion sort) so parent mounts (e.g. /app) always mount before nested child mounts
	// (e.g. /app/node_modules), matching Docker Engine mount ordering.
	mount_order: [MAX_BIND_MOUNTS]int
	for k := 0; k < g_cfg.mount_count; k += 1 {
		key_len := cstr_len(g_cfg.mounts[k].guest_path)
		j := k
		for j > 0 && cstr_len(g_cfg.mounts[mount_order[j - 1]].guest_path) > key_len {
			mount_order[j] = mount_order[j - 1]
			j -= 1
		}
		mount_order[j] = k
	}

	created_bind_mp: [MAX_BIND_MOUNTS]bool
	created_tmpfs_mp: [MAX_TMPFS_MOUNTS]bool
	for ord := 0; ord < g_cfg.mount_count; ord += 1 {
		i := mount_order[ord]
		m := &g_cfg.mounts[i]
		target: [1024]u8
		if m.is_file {
			if g_overlay_upper_mounted {
				chk: [1024]u8
				cp := join_root_path(chk[:], new_root, string(cstr_bytes(m.guest_path)))
				st_chk: Stat
				if sys_lstat(cp, &st_chk) != 0 {
					created_bind_mp[i] = true
				}
			}
			if r := ensure_mount_file(new_root, m.guest_path, target[:]); r != 0 {
				log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
				if log_fd >= 0 {
					emsg: [256]u8
					ep := append_str(emsg[:], 0, "failed to prepare file bind mount target ")
					ep = append_cstr(emsg[:], ep, m.guest_path)
					log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
					tcdrain(log_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
			_ = sys_mkdir("/dokar-fs", 0o755)
			stage_dir: [64]u8
			sp := append_str(stage_dir[:], 0, "/dokar-fs/")
			sp = append_u64(stage_dir[:], sp, u64(i))
			stage_dir[sp] = 0
			_ = sys_mkdir(cstring(&stage_dir[0]), 0o755)

			if r := mount_virtiofs_retry(m.tag, cstring(&stage_dir[0]), m.read_only); r != 0 {
				log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
				if log_fd >= 0 {
					emsg: [256]u8
					ep := append_str(emsg[:], 0, "failed to mount virtiofs ")
					ep = append_cstr(emsg[:], ep, m.tag)
					ep = append_str(emsg[:], ep, " for file ")
					ep = append_cstr(emsg[:], ep, m.guest_path)
					log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
					tcdrain(log_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}

			src_file: [320]u8
			fp := append_bytes(src_file[:], 0, stage_dir[:sp])
			fp = append_str(src_file[:], fp, "/")
			if m.file_name != nil && cstr_len(m.file_name) > 0 {
				fp = append_cstr(src_file[:], fp, m.file_name)
			} else {
				fp = append_str(src_file[:], fp, "file")
			}
			src_file[fp] = 0
			if r := sys_mount(cstring(&src_file[0]), cstring(&target[0]), nil, MS_BIND, nil); r != 0 {
				log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
				if log_fd >= 0 {
					emsg: [256]u8
					ep := append_str(emsg[:], 0, "failed to bind mount file ")
					ep = append_cstr(emsg[:], ep, m.guest_path)
					log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
					tcdrain(log_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
			if m.read_only {
				_ = sys_mount(nil, cstring(&target[0]), nil, MS_BIND | MS_REMOUNT | MS_RDONLY, nil)
			}
		} else {
			if g_overlay_upper_mounted {
				chk: [1024]u8
				cp := join_root_path(chk[:], new_root, string(cstr_bytes(m.guest_path)))
				st_chk: Stat
				if sys_lstat(cp, &st_chk) != 0 {
					created_bind_mp[i] = true
				}
			}
			if r := ensure_mount_dir(new_root, m.guest_path, target[:]); r != 0 {
				log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
				if log_fd >= 0 {
					emsg: [256]u8
					ep := append_str(emsg[:], 0, "failed to prepare bind mount target ")
					ep = append_cstr(emsg[:], ep, m.guest_path)
					log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
					tcdrain(log_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
			if staged_vol[i] {
				stage_dir: [64]u8
				sp := append_str(stage_dir[:], 0, "/dokar-vol/")
				sp = append_u64(stage_dir[:], sp, u64(i))
				stage_dir[sp] = 0
				if sys_mount(cstring(&stage_dir[0]), cstring(&target[0]), nil, MS_MOVE, nil) != 0 {
					_ = sys_umount2(cstring(&stage_dir[0]), 0)
					if r := mount_virtiofs_retry(m.tag, cstring(&target[0]), m.read_only); r != 0 {
						report_exit_and_poweroff(ctrl_fd, 125)
					}
				}
			} else if r := mount_virtiofs_retry(m.tag, cstring(&target[0]), m.read_only); r != 0 {
				log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
				if log_fd >= 0 {
					emsg: [256]u8
					ep := append_str(emsg[:], 0, "failed to mount virtiofs ")
					ep = append_cstr(emsg[:], ep, m.tag)
					ep = append_str(emsg[:], ep, " at ")
					ep = append_cstr(emsg[:], ep, m.guest_path)
					log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
					tcdrain(log_fd)
				}
				report_exit_and_poweroff(ctrl_fd, 125)
			}
		}
	}

	for i := 0; i < g_cfg.tmpfs_count; i += 1 {
		tm := &g_cfg.tmpfs_mounts[i]
		target: [1024]u8
		if g_overlay_upper_mounted {
			chk: [1024]u8
			cp := join_root_path(chk[:], new_root, string(cstr_bytes(tm.guest_path)))
			st_chk: Stat
			if sys_lstat(cp, &st_chk) != 0 {
				created_tmpfs_mp[i] = true
			}
		}
		if r := ensure_mount_dir(new_root, tm.guest_path, target[:]); r != 0 {
			log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
			if log_fd >= 0 {
				emsg: [256]u8
				ep := append_str(emsg[:], 0, "failed to prepare tmpfs mount target ")
				ep = append_cstr(emsg[:], ep, tm.guest_path)
				log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
				tcdrain(log_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
		if r := sys_mount("tmpfs", cstring(&target[0]), "tmpfs", tm.flags, tm.options); r != 0 {
			log_fd := (app_fd >= 0) ? app_fd : ctrl_fd
			if log_fd >= 0 {
				emsg: [256]u8
				ep := append_str(emsg[:], 0, "failed to mount tmpfs at ")
				ep = append_cstr(emsg[:], ep, tm.guest_path)
				log_err_bytes_errno_fd(log_fd, emsg[:ep], -r)
				tcdrain(log_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
	}

	setup_guest_network(g_cfg.enable_net, g_cfg.net_ip, g_cfg.net_mask, g_cfg.net_gw)

	if app_fd >= 0 {
		if g_cfg.rows > 0 && g_cfg.cols > 0 {
			ws := Winsize{
				ws_row = u16(g_cfg.rows),
				ws_col = u16(g_cfg.cols),
			}
			_ = sys_ioctl(app_fd, TIOCSWINSZ, uintptr(&ws))
		}
		if g_cfg.is_tty {
			set_fd_cooked_tty(app_fd)
		} else {
			set_fd_raw(app_fd)
		}
	}

	if g_overlay_upper_mounted {
		g_initramfs_root_fd = sys_open("/", O_RDONLY | O_CLOEXEC)
	}

	// Detach /mnt/rosetta before switching into <new_root> so zero Rosetta files are
	// reachable inside the container. binfmt_misc OCF pins the interpreter fd in kernel.
	if rosettad_pid > 0 {
		ts := Timespec{tv_sec = 0, tv_nsec = 5_000_000}
		_ = sys_nanosleep(&ts)
	}
	if rosetta_mounted {
		_ = sys_umount2("/mnt/rosetta", MNT_DETACH)
	}

	// Detach initramfs pseudo-filesystems now that PID 1 holds ctrl_fd/exec_fd/app_fd
	// and the container rootfs has its own minimal /dev, /proc, /sys.
	_ = sys_umount2("/dev", MNT_DETACH)
	_ = sys_umount2("/proc", MNT_DETACH)
	_ = sys_umount2("/sys", MNT_DETACH)

	if r1 := sys_chdir(new_root); r1 != 0 {
		if app_fd >= 0 {
			log_err_errno_fd(app_fd, "failed to chroot into rootfs", -r1)
			tcdrain(app_fd)
		}
		report_exit_and_poweroff(ctrl_fd, 125)
	}

	// Switch root using pivot_root(".", ".") + umount2(".", MNT_DETACH) where supported,
	// falling back to MS_MOVE over "/" + chroot(".") when initial "/" is Linux rootfs
	// (initramfs has no parent mount so the kernel returns EINVAL to pivot_root directly).
	pivoted := false
	if !g_overlay_upper_mounted && sys_pivot_root(".", ".") == 0 {
		_ = sys_umount2(".", MNT_DETACH)
		if sys_chdir("/") == 0 {
			pivoted = true
		}
	}
	if !pivoted {
		if !g_overlay_upper_mounted {
			_ = sys_mount(".", "/", nil, MS_MOVE, nil)
		}
		if r2 := sys_chroot("."); r2 != 0 {
			if app_fd >= 0 {
				log_err_errno_fd(app_fd, "failed to switch into rootfs", -r2)
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
		if r3 := sys_chdir("/"); r3 != 0 {
			if app_fd >= 0 {
				log_err_errno_fd(app_fd, "failed to switch into rootfs", -r3)
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
	}

	resolv_created_by_init := false
	resolv_default_buf: [64]u8
	resolv_default_len := 0
	if g_cfg.enable_net {
		p := append_str(resolv_default_buf[:], 0, "nameserver ")
		p = append_u64(resolv_default_buf[:], p, u64(g_cfg.net_dns[0]))
		p = append_str(resolv_default_buf[:], p, ".")
		p = append_u64(resolv_default_buf[:], p, u64(g_cfg.net_dns[1]))
		p = append_str(resolv_default_buf[:], p, ".")
		p = append_u64(resolv_default_buf[:], p, u64(g_cfg.net_dns[2]))
		p = append_str(resolv_default_buf[:], p, ".")
		p = append_u64(resolv_default_buf[:], p, u64(g_cfg.net_dns[3]))
		p = append_str(resolv_default_buf[:], p, "\n")
		resolv_default_len = p

		if etc_fd := sys_open("/etc", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); etc_fd >= 0 {
			need_write_resolv := true
			rst: Stat
			if sys_fstatat(etc_fd, "resolv.conf", &rst, AT_SYMLINK_NOFOLLOW) != 0 {
				resolv_created_by_init = true
			} else if !is_reg_mode(rst.st_mode) {
				// Never follow or overwrite a symlink/special file at /etc/resolv.conf.
				need_write_resolv = false
			} else if efd := sys_openat(etc_fd, "resolv.conf", O_RDONLY | O_NOFOLLOW | O_CLOEXEC); efd >= 0 {
				fst: Stat
				if sys_fstat(efd, &fst) == 0 && is_reg_mode(fst.st_mode) {
					existing_buf: [64]u8
					en := sys_read(efd, &existing_buf[0], len(existing_buf))
					if en == resolv_default_len && bytes_equal_slice(existing_buf[:en], resolv_default_buf[:resolv_default_len]) {
						need_write_resolv = false
					}
				} else {
					need_write_resolv = false
				}
				_ = sys_close(efd)
			}
			if need_write_resolv {
				rfd := sys_openat(etc_fd, "resolv.conf", O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
				if rfd >= 0 {
					fst: Stat
					if sys_fstat(rfd, &fst) == 0 && is_reg_mode(fst.st_mode) {
						write_all(rfd, resolv_default_buf[:resolv_default_len])
					}
					_ = sys_close(rfd)
				}
			}
			_ = sys_close(etc_fd)
		}
	}

	write_extra_hosts_file(g_cfg.extra_hosts[:g_cfg.extra_host_count])

	if g_cfg.hostname != nil && cstr_len(g_cfg.hostname) > 0 {
		hb := cstr_bytes(g_cfg.hostname)
		if r := sys_sethostname(&hb[0], len(hb)); r != 0 {
			if app_fd >= 0 {
				log_err_errno_fd(app_fd, "sethostname failed", -r)
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
		// Match Docker /etc/hosts convention: ensure the container's own hostname resolves.
		self_ip_buf: [24]u8
		sp := 0
		if g_cfg.enable_net {
			sp = append_u64(self_ip_buf[:], sp, u64(g_cfg.net_ip[0]))
			sp = append_str(self_ip_buf[:], sp, ".")
			sp = append_u64(self_ip_buf[:], sp, u64(g_cfg.net_ip[1]))
			sp = append_str(self_ip_buf[:], sp, ".")
			sp = append_u64(self_ip_buf[:], sp, u64(g_cfg.net_ip[2]))
			sp = append_str(self_ip_buf[:], sp, ".")
			sp = append_u64(self_ip_buf[:], sp, u64(g_cfg.net_ip[3]))
		} else {
			sp = append_str(self_ip_buf[:], sp, "127.0.0.1")
		}
		self_ip_buf[sp] = 0
		self_hosts := [1]Extra_Host{{hostname = g_cfg.hostname, ip = cstring(&self_ip_buf[0])}}
		write_extra_hosts_file(self_hosts[:])
	}

	resolved_user: Resolved_User
	if g_cfg.user_spec != nil && cstr_len(g_cfg.user_spec) > 0 {
		uerr_buf: [256]u8
		uerr_len, uok := resolve_user_spec(cstr_bytes(g_cfg.user_spec), &resolved_user, uerr_buf[:])
		if !uok {
			if app_fd >= 0 {
				log_err_bytes_fd(app_fd, uerr_buf[:uerr_len])
				tcdrain(app_fd)
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
		g_cfg.uid = resolved_user.uid
		g_cfg.has_uid = resolved_user.has_uid
		g_cfg.gid = resolved_user.gid
		g_cfg.has_gid = resolved_user.has_gid
	}

	env_reset(&g_env)
	is_root := !g_cfg.has_uid || g_cfg.uid == 0
	env_set_str(&g_env, "PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
	env_set_str(&g_env, "TERM", "xterm-256color")
	if resolved_user.has_home {
		hkey := "HOME"
		env_set_kv(&g_env, ([^]u8)(raw_data(hkey))[:len(hkey)], resolved_user.home_buf[:resolved_user.home_len])
	} else {
		env_set_str(&g_env, "HOME", is_root ? "/root" : "/")
	}
	if resolved_user.has_uname {
		ukey := "USER"
		env_set_kv(&g_env, ([^]u8)(raw_data(ukey))[:len(ukey)], resolved_user.uname_buf[:resolved_user.uname_len])
	} else if is_root {
		env_set_str(&g_env, "USER", "root")
	} else {
		env_unset(&g_env, "USER")
	}
	if g_cfg.hostname != nil && cstr_len(g_cfg.hostname) > 0 {
		hb := cstr_bytes(g_cfg.hostname)
		key := "HOSTNAME"
		env_set_kv(&g_env, ([^]u8)(raw_data(key))[:len(key)], hb)
	}
	for i := 0; i < g_cfg.envc; i += 1 {
		env_set_entry_cstr(&g_env, g_cfg.envs[i])
	}

	docker_sock_table_init(&g_docker_sock_table)
	if g_cfg.docker_sock != nil && cstr_len(g_cfg.docker_sock) > 0 && exec_fd >= 0 {
		// Bind & listen with mode 0600 owned by the container's configured UID/GID.
		sock_uid := g_cfg.has_uid ? g_cfg.uid : u32(0)
		sock_gid := g_cfg.has_gid ? g_cfg.gid : u32(0)
		_ = docker_sock_setup(&g_docker_sock_table, g_cfg.docker_sock, sock_uid, sock_gid)
	}

	sig_pipe := [2]i32{-1, -1}
	if sys_pipe(&sig_pipe, O_NONBLOCK) != 0 {
		if app_fd >= 0 {
			log_err_fd(app_fd, "pipe failed")
		}
		report_exit_and_poweroff(ctrl_fd, 125)
	}
	g_sigchld_write_fd = sig_pipe[1]

	sa := Kernel_Sigaction{
		handler = rawptr(on_sigchld),
		flags   = SA_RESTART,
	}
	_ = sys_sigaction(SIGCHLD, &sa)
	sys_signal_ignore(SIGPIPE)

	in_pipe := [2]i32{-1, -1}
	out_pipe := [2]i32{-1, -1}
	if !g_cfg.snap_idle && !g_cfg.is_tty {
		if sys_pipe(&in_pipe) != 0 {
			if app_fd >= 0 {
				log_err_fd(app_fd, "pipe failed")
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
		if sys_pipe(&out_pipe, O_CLOEXEC) != 0 {
			_ = sys_close(in_pipe[0])
			_ = sys_close(in_pipe[1])
			if app_fd >= 0 {
				log_err_fd(app_fd, "output pipe failed")
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
	}

	// Re-sync wall clock immediately before spawning the container entrypoint (after rootfs,
	// overlay, bind mounts, and network setup) so inter-container clock skew stays < 1 ms,
	// then signal DOKAR_READY so stdin_pump / exec_bridge can begin pushing UART traffic.
	if ctrl_fd >= 0 {
		_ = sync_wall_clock_from_host(ctrl_fd)
		write_all_str(ctrl_fd, "\nDOKAR_READY\n")
		tcdrain(ctrl_fd)
	}

	pid: i32 = -1
	if g_cfg.snap_idle {
		sys_sync()
		if ctrl_fd >= 0 {
			write_all_str(ctrl_fd, "\nDOKAR_SNAP_READY\n")
			tcdrain(ctrl_fd)
		}
	} else {
		pid = sys_fork()
		if pid < 0 {
			if app_fd >= 0 {
				log_err_fd(app_fd, "fork failed")
			}
			report_exit_and_poweroff(ctrl_fd, 125)
		}
	}

	if pid == 0 {
		sys_signal_default(SIGCHLD)
		sys_signal_default(SIGPIPE)
		_ = sys_close(sig_pipe[0])
		_ = sys_close(sig_pipe[1])
		if exec_fd >= 0 {
			_ = sys_close(exec_fd)
		}
		if g_initramfs_root_fd >= 0 {
			_ = sys_close(g_initramfs_root_fd)
			g_initramfs_root_fd = -1
		}
		docker_sock_close_all(&g_docker_sock_table)
		if g_cfg.is_tty {
			_ = sys_setsid()
			if app_fd >= 0 {
				_ = sys_ioctl(app_fd, TIOCSCTTY, 0)
				_ = sys_dup2(app_fd, STDIN_FILENO)
				_ = sys_dup2(app_fd, STDOUT_FILENO)
				_ = sys_dup2(app_fd, STDERR_FILENO)
				if app_fd > 2 {
					_ = sys_close(app_fd)
				}
			}
		} else {
			_ = sys_setpgid(0, 0)
			_ = sys_dup2(in_pipe[0], STDIN_FILENO)
			_ = sys_dup2(out_pipe[1], STDOUT_FILENO)
			_ = sys_dup2(out_pipe[1], STDERR_FILENO)
			_ = sys_fcntl(STDIN_FILENO, F_SETFD, 0)
			_ = sys_fcntl(STDOUT_FILENO, F_SETFD, 0)
			_ = sys_fcntl(STDERR_FILENO, F_SETFD, 0)
			if app_fd > 2 {
				_ = sys_close(app_fd)
			}
			if in_pipe[0] > 2 do _ = sys_close(in_pipe[0])
			if in_pipe[1] > 2 do _ = sys_close(in_pipe[1])
			if out_pipe[0] > 2 do _ = sys_close(out_pipe[0])
			if out_pipe[1] > 2 do _ = sys_close(out_pipe[1])
		}
		exec_container_child(&g_cfg)
	}

	stdin_open := false
	if !g_cfg.snap_idle && !g_cfg.is_tty {
		_ = sys_close(in_pipe[0])
		in_pipe[0] = -1
		stdin_open = true
		_ = sys_close(out_pipe[1])
		out_pipe[1] = -1
		_ = sys_fcntl(out_pipe[0], F_SETFL, uintptr(O_NONBLOCK))
	}

	eof_requested := false
	child_done := false
	main_status: i32 = 0
	io_buf: [4096]u8
	ctrl_poll_open := (ctrl_fd >= 0)
	exec_poll_open := (exec_fd >= 0)

	g_exec_rx = {}
	exec_table_init(&g_exec_table)

	for !child_done {
		// Reap any exited children (main container, active exec, or orphans).
		for {
			wst: i32 = 0
			r := sys_waitpid(-1, &wst, WNOHANG)
			if r <= 0 {
				break
			}
			if pid > 0 && r == pid {
				main_status = wst
				child_done = true
			} else if rosettad_pid > 0 && r == rosettad_pid {
				rosettad_pid = -1
			} else {
				es_idx := exec_table_find_by_pid(&g_exec_table, r)
				if es_idx >= 0 {
					g_exec_table.slots[es_idx].child_exited = true
					if wifexited(wst) {
						g_exec_table.slots[es_idx].exit_code = wexitstatus(wst)
					} else if wifsignaled(wst) {
						g_exec_table.slots[es_idx].exit_code = 128 + wtermsig(wst)
					} else {
						g_exec_table.slots[es_idx].exit_code = 1
					}
					exec_session_close_in_fd(&g_exec_table, es_idx)
				} else {
					exec_table_reap_detached_pid(&g_exec_table, r)
				}
			}
		}
		if child_done {
			break
		}

		exec_table_maybe_finish(&g_exec_table, exec_fd)

		pfds: [6 + EXEC_MAX_SESSIONS * 3 + DOCKER_SOCK_MAX_CONNS]Pollfd
		nfds := 0
		sig_idx := -1
		app_idx := -1
		out_idx := -1
		ctrl_idx := -1
		exec_idx := -1
		ds_listen_idx := -1
		eout_idx: [EXEC_MAX_SESSIONS]int
		eerr_idx: [EXEC_MAX_SESSIONS]int
		ein_idx: [EXEC_MAX_SESSIONS]int
		ds_conn_idx: [DOCKER_SOCK_MAX_CONNS]int

		sig_idx = nfds
		pfds[nfds] = Pollfd{fd = sig_pipe[0], events = POLLIN}
		nfds += 1

		if !g_cfg.is_tty && stdin_open && app_fd >= 0 {
			app_idx = nfds
			pfds[nfds] = Pollfd{fd = app_fd, events = POLLIN}
			nfds += 1
		}
		if out_pipe[0] >= 0 {
			out_idx = nfds
			pfds[nfds] = Pollfd{fd = out_pipe[0], events = POLLIN}
			nfds += 1
		}
		if ctrl_poll_open && ctrl_fd >= 0 {
			ctrl_idx = nfds
			pfds[nfds] = Pollfd{fd = ctrl_fd, events = POLLIN}
			nfds += 1
		}
		if exec_poll_open && exec_fd >= 0 {
			exec_idx = nfds
			pfds[nfds] = Pollfd{fd = exec_fd, events = POLLIN}
			nfds += 1
		}
		if g_docker_sock_table.listen_fd >= 0 {
			if docker_sock_find_free(&g_docker_sock_table) >= 0 {
				ds_listen_idx = nfds
				pfds[nfds] = Pollfd{fd = g_docker_sock_table.listen_fd, events = POLLIN}
				nfds += 1
			}
		}
		for i := 0; i < DOCKER_SOCK_MAX_CONNS; i += 1 {
			ds_conn_idx[i] = -1
			if !g_docker_sock_table.slots[i].active || g_docker_sock_table.slots[i].fd < 0 {
				continue
			}
			evs: i16 = 0
			if !g_docker_sock_table.slots[i].guest_eof {
				evs |= POLLIN
			}
			if g_docker_sock_table.slots[i].out_len > 0 {
				evs |= POLLOUT
			}
			if evs != 0 {
				ds_conn_idx[i] = nfds
				pfds[nfds] = Pollfd{fd = g_docker_sock_table.slots[i].fd, events = evs}
				nfds += 1
			}
		}
		for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
			eout_idx[i] = -1
			eerr_idx[i] = -1
			ein_idx[i] = -1
			if !g_exec_table.slots[i].active {
				continue
			}
			if g_exec_table.slots[i].out_fd >= 0 {
				evs: i16 = POLLIN
				if g_exec_table.slots[i].use_tty && g_exec_table.slots[i].in_buf_len > 0 {
					evs |= POLLOUT
				}
				eout_idx[i] = nfds
				pfds[nfds] = Pollfd{fd = g_exec_table.slots[i].out_fd, events = evs}
				nfds += 1
			}
			if g_exec_table.slots[i].err_fd >= 0 {
				eerr_idx[i] = nfds
				pfds[nfds] = Pollfd{fd = g_exec_table.slots[i].err_fd, events = POLLIN}
				nfds += 1
			}
			if !g_exec_table.slots[i].use_tty && g_exec_table.slots[i].in_fd >= 0 && g_exec_table.slots[i].in_buf_len > 0 {
				ein_idx[i] = nfds
				pfds[nfds] = Pollfd{fd = g_exec_table.slots[i].in_fd, events = POLLOUT}
				nfds += 1
			}
		}

		pr := sys_poll(&pfds[0], nfds, -1)
		if pr < 0 && -pr == EINTR {
			continue
		}

		if sig_idx >= 0 && (pfds[sig_idx].revents & POLLIN) != 0 {
			drain: [32]u8
			for sys_read(sig_pipe[0], &drain[0], len(drain)) > 0 {}
		}

		if app_idx >= 0 {
			arev := pfds[app_idx].revents
			if (arev & POLLIN) != 0 {
				n := sys_read(app_fd, &io_buf[0], len(io_buf))
				if n > 0 && stdin_open {
					off := 0
					for off < n {
						wn := sys_write(in_pipe[1], &io_buf[off], n - off)
						if wn <= 0 {
							if wn < 0 && -wn == EINTR {
								continue
							}
							_ = sys_close(in_pipe[1])
							in_pipe[1] = -1
							stdin_open = false
							break
						}
						off += wn
					}
				}
			} else if (arev & (POLLHUP | POLLERR)) != 0 {
				if stdin_open && in_pipe[1] >= 0 {
					_ = sys_close(in_pipe[1])
					in_pipe[1] = -1
					stdin_open = false
				}
			}
		}

		if out_idx >= 0 && (pfds[out_idx].revents & (POLLIN | POLLHUP | POLLERR)) != 0 {
			for chunk := 0; chunk < 8; chunk += 1 {
				n := sys_read(out_pipe[0], &io_buf[0], len(io_buf))
				if n > 0 {
					if app_fd >= 0 {
						write_all(app_fd, io_buf[:n])
					}
				} else if n < 0 && (-n == EAGAIN || -n == EINTR) {
					break
				} else {
					_ = sys_close(out_pipe[0])
					out_pipe[0] = -1
					break
				}
			}
		}

		if ctrl_idx >= 0 {
			crev := pfds[ctrl_idx].revents
			if (crev & POLLIN) != 0 {
				cbuf: [16]u8
				n := sys_read(ctrl_fd, &cbuf[0], len(cbuf))
				for i := 0; i < n; i += 1 {
					if cbuf[i] == 'E' {
						eof_requested = true
					} else if cbuf[i] == 'S' {
						// Graceful host SIGTERM: flush ext2 page cache immediately and forward SIGTERM to container pgrp.
						sys_sync()
						if pid > 0 {
							_ = sys_kill(-pid, SIGTERM)
							_ = sys_kill(pid, SIGTERM)
						} else {
							poweroff_now()
						}
					} else if cbuf[i] == 'Q' {
						// Clean sync + poweroff requested by host (e.g., after snapshot-restored exec completes).
						poweroff_now()
					}
				}
			} else if (crev & (POLLHUP | POLLERR)) != 0 {
				ctrl_poll_open = false
			}
		}

		if !g_cfg.is_tty && stdin_open && eof_requested {
			chk := Pollfd{fd = app_fd, events = POLLIN}
			if app_fd < 0 || sys_poll(&chk, 1, 0) <= 0 {
				_ = sys_close(in_pipe[1])
				in_pipe[1] = -1
				stdin_open = false
			}
		}

		for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
			if !g_exec_table.slots[i].active {
				continue
			}
			if ein_idx[i] >= 0 && (pfds[ein_idx[i]].revents & (POLLOUT | POLLERR | POLLHUP)) != 0 {
				exec_session_flush_stdin(&g_exec_table, i)
			}
			if eout_idx[i] >= 0 {
				rev := pfds[eout_idx[i]].revents
				if g_exec_table.slots[i].use_tty && (rev & POLLOUT) != 0 && g_exec_table.slots[i].in_buf_len > 0 {
					exec_session_flush_stdin(&g_exec_table, i)
				}
				if (rev & (POLLIN | POLLHUP | POLLERR)) != 0 && g_exec_table.slots[i].out_fd >= 0 {
					sid := g_exec_table.slots[i].session_id
					// Cap chunks per tick so no single chatty session can starve others.
					for chunk := 0; chunk < 4; chunk += 1 {
						n := sys_read(g_exec_table.slots[i].out_fd, &io_buf[0], len(io_buf))
						if n > 0 {
							exec_send_frame(exec_fd, sid, EXEC_MSG_STDOUT, io_buf[:n])
						} else if n < 0 && (-n == EAGAIN || -n == EINTR) {
							break
						} else {
							fd_to_close := g_exec_table.slots[i].out_fd
							g_exec_table.slots[i].out_fd = -1
							if g_exec_table.slots[i].in_fd == fd_to_close {
								g_exec_table.slots[i].in_fd = -1
							}
							_ = sys_close(fd_to_close)
							break
						}
					}
				}
			}
			if eerr_idx[i] >= 0 && (pfds[eerr_idx[i]].revents & (POLLIN | POLLHUP | POLLERR)) != 0 && g_exec_table.slots[i].err_fd >= 0 {
				sid := g_exec_table.slots[i].session_id
				for chunk := 0; chunk < 4; chunk += 1 {
					n := sys_read(g_exec_table.slots[i].err_fd, &io_buf[0], len(io_buf))
					if n > 0 {
						exec_send_frame(exec_fd, sid, EXEC_MSG_STDERR, io_buf[:n])
					} else if n < 0 && (-n == EAGAIN || -n == EINTR) {
						break
					} else {
						_ = sys_close(g_exec_table.slots[i].err_fd)
						g_exec_table.slots[i].err_fd = -1
						break
					}
				}
			}
		}

		if ds_listen_idx >= 0 && (pfds[ds_listen_idx].revents & POLLIN) != 0 {
			docker_sock_accept(&g_docker_sock_table, exec_fd)
		}
		for i := 0; i < DOCKER_SOCK_MAX_CONNS; i += 1 {
			pidx := ds_conn_idx[i]
			if pidx < 0 || !g_docker_sock_table.slots[i].active || g_docker_sock_table.slots[i].fd < 0 {
				continue
			}
			rev := pfds[pidx].revents
			if (rev & (POLLOUT | POLLERR | POLLHUP)) != 0 && g_docker_sock_table.slots[i].out_len > 0 {
				docker_sock_flush_out(&g_docker_sock_table, i, exec_fd)
				if !g_docker_sock_table.slots[i].active {
					continue
				}
			}
			if (rev & (POLLIN | POLLHUP | POLLERR)) != 0 && !g_docker_sock_table.slots[i].guest_eof && g_docker_sock_table.slots[i].fd >= 0 {
				cid := g_docker_sock_table.slots[i].conn_id
				for chunk := 0; chunk < 4; chunk += 1 {
					n := sys_read(g_docker_sock_table.slots[i].fd, &io_buf[0], len(io_buf))
					if n > 0 {
						exec_send_frame(exec_fd, cid, EXEC_MSG_DOCKER_DATA, io_buf[:n])
					} else if n == 0 {
						g_docker_sock_table.slots[i].guest_eof = true
						exec_send_frame(exec_fd, cid, EXEC_MSG_DOCKER_EOF, nil)
						if (g_docker_sock_table.slots[i].host_eof || g_docker_sock_table.slots[i].host_close) && g_docker_sock_table.slots[i].out_len == 0 {
							docker_sock_close_slot(&g_docker_sock_table, i)
						}
						break
					} else if -n == EAGAIN || -n == EINTR {
						break
					} else {
						docker_sock_close_slot(&g_docker_sock_table, i)
						exec_send_frame(exec_fd, cid, EXEC_MSG_DOCKER_CLOSE, nil)
						break
					}
				}
			}
		}

		if exec_idx >= 0 {
			erev := pfds[exec_idx].revents
			if (erev & POLLIN) != 0 {
				ebuf: [1024]u8
				for {
					n := sys_read(exec_fd, &ebuf[0], len(ebuf))
					if n <= 0 {
						break
					}
					exec_feed_bytes(
						&g_exec_rx, &g_exec_table, exec_fd, &g_cfg, ebuf[:n],
						app_fd, ctrl_fd, in_pipe[1], sig_pipe[0], sig_pipe[1],
					)
				}
			} else if (erev & (POLLHUP | POLLERR)) != 0 {
				exec_poll_open = false
			}
		}

		exec_table_maybe_finish(&g_exec_table, exec_fd)
	}

	if rosettad_pid > 0 {
		_ = sys_kill(rosettad_pid, SIGTERM)
		_ = sys_waitpid(rosettad_pid, nil, WNOHANG)
		rosettad_pid = -1
	}
	exec_table_kill_all(&g_exec_table)
	docker_sock_close_all(&g_docker_sock_table)
	if out_pipe[0] >= 0 {
		for {
			n := sys_read(out_pipe[0], &io_buf[0], len(io_buf))
			if n > 0 {
				if app_fd >= 0 {
					write_all(app_fd, io_buf[:n])
				}
				continue
			}
			if n < 0 && -n == EINTR {
				continue
			}
			if n < 0 && -n == EAGAIN {
				pfd := Pollfd{fd = out_pipe[0], events = POLLIN}
				pr := sys_poll(&pfd, 1, 20)
				if pr > 0 && (pfd.revents & POLLIN) != 0 {
					continue
				}
			}
			break
		}
		_ = sys_close(out_pipe[0])
		out_pipe[0] = -1
	}
	if stdin_open && in_pipe[1] >= 0 {
		_ = sys_close(in_pipe[1])
	}
	if exec_fd >= 0 {
		_ = sys_close(exec_fd)
	}
	g_sigchld_write_fd = -1
	_ = sys_close(sig_pipe[0])
	_ = sys_close(sig_pipe[1])

	exit_code: i32 = 1
	if wifexited(main_status) {
		exit_code = wexitstatus(main_status)
	} else if wifsignaled(main_status) {
		exit_code = 128 + wtermsig(main_status)
	}

	if app_fd >= 0 {
		tcdrain(app_fd)
	}

	for sys_waitpid(-1, nil, WNOHANG) > 0 {}

	// Keep block-backed OverlayFS upperdir free of transient default /etc/resolv.conf
	// when it did not exist in the lower layers and was left unmodified by the command.
	if g_overlay_upper_mounted && resolv_created_by_init && resolv_default_len > 0 {
		if etc_fd := sys_open("/etc", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); etc_fd >= 0 {
			if cfd := sys_openat(etc_fd, "resolv.conf", O_RDONLY | O_NOFOLLOW | O_CLOEXEC); cfd >= 0 {
				fst: Stat
				if sys_fstat(cfd, &fst) == 0 && is_reg_mode(fst.st_mode) {
					chk_buf: [64]u8
					cn := sys_read(cfd, &chk_buf[0], len(chk_buf))
					if cn == resolv_default_len && bytes_equal_slice(chk_buf[:cn], resolv_default_buf[:resolv_default_len]) {
						_ = sys_unlinkat(etc_fd, "resolv.conf", 0)
					}
				}
				_ = sys_close(cfd)
			}
			_ = sys_close(etc_fd)
		}
	}

	// Remove transient ephemeral bind/tmpfs mountpoint stubs created in the OverlayFS
	// upperdir so chained multi-lowerdir RUN steps never observe stale mountpoints.
	if g_overlay_upper_mounted {
		for i := g_cfg.tmpfs_count - 1; i >= 0; i -= 1 {
			if created_tmpfs_mp[i] {
				_ = sys_umount2(g_cfg.tmpfs_mounts[i].guest_path, MNT_DETACH)
				_ = sys_rmdir(g_cfg.tmpfs_mounts[i].guest_path)
			}
		}
		for ord := g_cfg.mount_count - 1; ord >= 0; ord -= 1 {
			i := mount_order[ord]
			if created_bind_mp[i] {
				m := &g_cfg.mounts[i]
				_ = sys_umount2(m.guest_path, MNT_DETACH)
				if m.is_file {
					_ = sys_unlink(m.guest_path)
				} else {
					_ = sys_rmdir(m.guest_path)
				}
			}
		}
	}

	report_exit_and_poweroff(ctrl_fd, exit_code)
}

boot_smoke_test :: proc "contextless" () -> ! {
	ts: Timespec
	_ = sys_clock_gettime(CLOCK_MONOTONIC, &ts)

	// Ensure console output works even if /dev/console was not pre-opened.
	fd := STDOUT_FILENO
	if sys_fcntl(fd, F_GETFD) < 0 {
		_ = sys_mkdir("/dev", 0o755)
		_ = sys_mount("devtmpfs", "/dev", "devtmpfs", 0, nil)
		cfd := sys_open("/dev/console", O_WRONLY)
		if cfd >= 0 {
			fd = cfd
		}
	}

	ms := u64(ts.tv_sec) * 1000 + u64(ts.tv_nsec) / 1_000_000
	us_rem := (u64(ts.tv_nsec) % 1_000_000) / 1000

	uts: Utsname
	has_uts := sys_uname(&uts) == 0

	// Format into a single buffer so console output is emitted in one write().
	msg: [256]u8
	p := append_str(msg[:], 0, "\nDOKAR_INIT_OK: hello from dokar guest /init (guest_uptime=")
	p = append_u64(msg[:], p, ms)
	p = append_str(msg[:], p, ".")
	if us_rem < 100 { p = append_str(msg[:], p, "0") }
	if us_rem < 10  { p = append_str(msg[:], p, "0") }
	p = append_u64(msg[:], p, us_rem)
	p = append_str(msg[:], p, "ms")
	if has_uts {
		p = append_str(msg[:], p, ", kernel=")
		p = append_cstr(msg[:], p, cstring(&uts.release[0]))
		p = append_str(msg[:], p, ", arch=")
		p = append_cstr(msg[:], p, cstring(&uts.machine[0]))
	}
	p = append_str(msg[:], p, ")\n")
	write_all(fd, msg[:p])

	poweroff_now()
}

@(export, link_name="_start")
_start :: proc "c" () -> ! {
	if sys_access("/dokar.cfg", R_OK) == 0 {
		run_container()
	}
	boot_smoke_test()
}

when ODIN_OS != .Linux {
	// Allows host-side `odin check guest` without `-no-entry-point`.
	main :: proc() {}
}
