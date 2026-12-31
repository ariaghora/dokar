package guest

import "base:intrinsics"

// Linux ARM64 (aarch64) syscall numbers (asm-generic/unistd.h).
SYS_dup3          :: uintptr(24)
SYS_fcntl         :: uintptr(25)
SYS_ioctl         :: uintptr(29)
SYS_mknodat       :: uintptr(33)
SYS_mkdirat       :: uintptr(34)
SYS_unlinkat      :: uintptr(35)
SYS_symlinkat     :: uintptr(36)
SYS_umount2       :: uintptr(39)
SYS_mount         :: uintptr(40)
SYS_pivot_root    :: uintptr(41)
SYS_faccessat     :: uintptr(48)
SYS_chdir         :: uintptr(49)
SYS_fchdir        :: uintptr(50)
SYS_chroot        :: uintptr(51)
SYS_fchmodat      :: uintptr(53)
SYS_fchownat      :: uintptr(54)
SYS_openat        :: uintptr(56)
SYS_close         :: uintptr(57)
SYS_pipe2         :: uintptr(59)
SYS_getdents64    :: uintptr(61)
SYS_read          :: uintptr(63)
SYS_write         :: uintptr(64)
SYS_ppoll         :: uintptr(73)
SYS_readlinkat    :: uintptr(78)
SYS_fstatat       :: uintptr(79)
SYS_fstat         :: uintptr(80)
SYS_sync          :: uintptr(81)
SYS_capget        :: uintptr(90)
SYS_capset        :: uintptr(91)
SYS_exit_group    :: uintptr(94)
SYS_nanosleep     :: uintptr(101)
SYS_clock_settime :: uintptr(112)
SYS_clock_gettime :: uintptr(113)
SYS_kill          :: uintptr(129)
SYS_rt_sigaction  :: uintptr(134)
SYS_reboot        :: uintptr(142)
SYS_setgid        :: uintptr(144)
SYS_setuid        :: uintptr(146)
SYS_setpgid       :: uintptr(154)
SYS_setsid        :: uintptr(157)
SYS_setgroups     :: uintptr(159)
SYS_uname         :: uintptr(160)
SYS_sethostname   :: uintptr(161)
SYS_umask         :: uintptr(166)
SYS_prctl         :: uintptr(167)
SYS_socket        :: uintptr(198)
SYS_bind          :: uintptr(200)
SYS_listen        :: uintptr(201)
SYS_shutdown      :: uintptr(210)
SYS_clone         :: uintptr(220)
SYS_execve        :: uintptr(221)
SYS_accept4       :: uintptr(242)
SYS_wait4         :: uintptr(260)
SYS_finit_module  :: uintptr(273)

// Standard file descriptors.
STDIN_FILENO  :: i32(0)
STDOUT_FILENO :: i32(1)
STDERR_FILENO :: i32(2)

AT_FDCWD :: ~uintptr(99)
AT_SYMLINK_NOFOLLOW :: uintptr(0x100)
R_OK     :: i32(4)

// Open flags (Linux ARM64 asm-generic/fcntl.h).
O_RDONLY   :: u32(0)
O_WRONLY   :: u32(1)
O_RDWR     :: u32(2)
O_CREAT    :: u32(0o0000100)
O_EXCL     :: u32(0o0000200)
O_NOCTTY   :: u32(0o0000400)
O_TRUNC    :: u32(0o0001000)
O_APPEND   :: u32(0o0002000)
O_NONBLOCK :: u32(0o0004000)
O_DIRECTORY :: u32(0o0040000) // Linux ARM64 arch/arm64/include/uapi/asm/fcntl.h
O_NOFOLLOW  :: u32(0o0100000) // Linux ARM64 arch/arm64/include/uapi/asm/fcntl.h
O_CLOEXEC  :: u32(0o2000000)

// fcntl commands & flags.
F_GETFD    :: uintptr(1)
F_SETFD    :: uintptr(2)
F_SETFL    :: uintptr(4)
FD_CLOEXEC :: uintptr(1)

// Mount flags.
MS_RDONLY  :: uintptr(1)
MS_NOSUID  :: uintptr(2)
MS_NODEV   :: uintptr(4)
MS_NOEXEC  :: uintptr(8)
MS_REMOUNT :: uintptr(32)
MS_NOATIME :: uintptr(1024)
MS_NODIRATIME :: uintptr(2048)
MS_BIND    :: uintptr(4096)
MS_MOVE    :: uintptr(8192)
MNT_DETACH :: uintptr(2)

// Reboot magic & command (linux/reboot.h).
LINUX_REBOOT_MAGIC1        :: uintptr(0xfee1dead)
LINUX_REBOOT_MAGIC2        :: uintptr(0x28121969)
LINUX_REBOOT_CMD_POWER_OFF :: uintptr(0x4321fedc)

// Clocks.
CLOCK_REALTIME  :: i32(0)
CLOCK_MONOTONIC :: i32(1)

// Signals.
SIGKILL    :: i32(9)
SIGPIPE    :: i32(13)
SIGTERM    :: i32(15)
SIGCHLD    :: i32(17)
SA_RESTART :: u64(0x10000000)
SIG_DFL    :: uintptr(0)
SIG_IGN    :: uintptr(1)

// Wait flags.
WNOHANG :: i32(1)

// Poll events.
POLLIN  :: i16(0x0001)
POLLOUT :: i16(0x0004)
POLLERR :: i16(0x0008)
POLLHUP :: i16(0x0010)

// Stat mode masks.
S_IFMT   :: u32(0o170000)
S_IFCHR  :: u32(0o020000)
S_IFDIR  :: u32(0o040000)
S_IFREG  :: u32(0o100000)
S_IFLNK  :: u32(0o120000)
S_IFSOCK :: u32(0o140000)

// Linux capability & prctl constants (include/uapi/linux/capability.h, prctl.h).
PR_CAPBSET_DROP          :: uintptr(24)
PR_CAP_AMBIENT           :: uintptr(47)
PR_CAP_AMBIENT_CLEAR_ALL :: uintptr(4)
LINUX_CAPABILITY_VERSION_3 :: u32(0x20080522)

LINUX_CAP_COUNT  :: u32(41) // Linux 6.12: CAP_CHOWN (0) .. CAP_CHECKPOINT_RESTORE (40)
CAP_SYS_MODULE   :: u32(16)
CAP_SYS_RAWIO    :: u32(17)
CAP_SYS_CHROOT   :: u32(18)
CAP_SYS_PTRACE   :: u32(19)
CAP_SYS_ADMIN    :: u32(21)
CAP_SYS_BOOT     :: u32(22)
CAP_SYS_TIME     :: u32(25)
CAP_MKNOD        :: u32(27)
CAP_MAC_OVERRIDE :: u32(32)
CAP_MAC_ADMIN    :: u32(33)
CAP_SYSLOG       :: u32(34)
CAP_PERFMON      :: u32(38)
CAP_BPF          :: u32(39)

DEFAULT_DROPPED_CAPS_MASK :: u64(
	(u64(1) << CAP_SYS_MODULE) |
	(u64(1) << CAP_SYS_RAWIO) |
	(u64(1) << CAP_SYS_CHROOT) |
	(u64(1) << CAP_SYS_PTRACE) |
	(u64(1) << CAP_SYS_ADMIN) |
	(u64(1) << CAP_SYS_BOOT) |
	(u64(1) << CAP_SYS_TIME) |
	(u64(1) << CAP_MKNOD) |
	(u64(1) << CAP_MAC_OVERRIDE) |
	(u64(1) << CAP_MAC_ADMIN) |
	(u64(1) << CAP_SYSLOG) |
	(u64(1) << CAP_PERFMON) |
	(u64(1) << CAP_BPF),
)

// TTY / PTY ioctl requests (Linux asm-generic/ioctls.h).
TCGETS     :: uintptr(0x5401)
TCSETS     :: uintptr(0x5402)
TCSBRK     :: uintptr(0x5409)
TIOCSCTTY  :: uintptr(0x540E)
TIOCSWINSZ :: uintptr(0x5414)
TIOCGPTN   :: uintptr(0x80045430)
TIOCSPTLCK :: uintptr(0x40045431)

// Termios flags & c_cc indices (Linux asm-generic/termbits.h).
NCCS :: 19

VINTR  :: 0
VQUIT  :: 1
VERASE :: 2
VKILL  :: 3
VEOF   :: 4
VTIME  :: 5
VMIN   :: 6
VSUSP  :: 10

IGNBRK :: u32(0x00000001)
BRKINT :: u32(0x00000002)
PARMRK :: u32(0x00000008)
ISTRIP :: u32(0x00000020)
INLCR  :: u32(0x00000040)
IGNCR  :: u32(0x00000080)
ICRNL  :: u32(0x00000100)
IXON   :: u32(0x00000400)

OPOST :: u32(0x00000001)
ONLCR :: u32(0x00000004)

CSIZE  :: u32(0x00000030)
CS8    :: u32(0x00000030)
CREAD  :: u32(0x00000080)
PARENB :: u32(0x00000100)
HUPCL  :: u32(0x00000400)
CLOCAL :: u32(0x00000800)

ISIG   :: u32(0x00000001)
ICANON :: u32(0x00000002)
ECHO   :: u32(0x00000008)
ECHOE  :: u32(0x00000010)
ECHOK  :: u32(0x00000020)
ECHONL :: u32(0x00000040)
IEXTEN :: u32(0x00008000)

// Networking socket & ioctl constants (Linux uapi).
AF_UNIX        :: u16(1)
AF_INET        :: u16(2)
SOCK_STREAM    :: i32(1)
SOCK_DGRAM     :: i32(2)
SOCK_NONBLOCK  :: i32(0o0004000)
SOCK_CLOEXEC   :: i32(0o2000000)
SHUT_RD        :: i32(0)
SHUT_WR        :: i32(1)
SHUT_RDWR      :: i32(2)
IFNAMSIZ       :: 16
SIOCADDRT      :: uintptr(0x890B)
SIOCGIFFLAGS   :: uintptr(0x8913)
SIOCSIFFLAGS   :: uintptr(0x8914)
SIOCSIFADDR    :: uintptr(0x8916)
SIOCSIFNETMASK :: uintptr(0x891C)
SIOCSIFMTU     :: uintptr(0x8922)
IFF_UP         :: i16(0x0001)
IFF_RUNNING    :: i16(0x0040)
RTF_UP         :: u16(0x0001)
RTF_GATEWAY    :: u16(0x0002)

// Common Linux errno values.
EPERM        :: 1
ENOENT       :: 2
ESRCH        :: 3
EINTR        :: 4
EIO          :: 5
ENXIO        :: 6
ENOEXEC      :: 8
EBADF        :: 9
ECHILD       :: 10
EAGAIN       :: 11
ENOMEM       :: 12
EACCES       :: 13
EBUSY        :: 16
EEXIST       :: 17
ENODEV       :: 19
ENOTDIR      :: 20
EISDIR       :: 21
EINVAL       :: 22
EMFILE       :: 24
ENOSPC       :: 28
EROFS        :: 30
EPIPE        :: 32
ENAMETOOLONG :: 36
ENOSYS       :: 38
ELOOP        :: 40

// Linux ARM64 kernel ABI structs.

Cap_User_Header :: struct {
	version: u32,
	pid:     i32,
}

Cap_User_Data :: struct {
	effective:   u32,
	permitted:   u32,
	inheritable: u32,
}

Timespec :: struct {
	tv_sec:  i64,
	tv_nsec: i64,
}
#assert(size_of(Timespec) == 16)

Utsname :: struct {
	sysname:    [65]u8,
	nodename:   [65]u8,
	release:    [65]u8,
	version:    [65]u8,
	machine:    [65]u8,
	domainname: [65]u8,
}
#assert(size_of(Utsname) == 390)

Stat :: struct {
	st_dev:     u64,
	st_ino:     u64,
	st_mode:    u32,
	st_nlink:   u32,
	st_uid:     u32,
	st_gid:     u32,
	st_rdev:    u64,
	_pad1:      u64,
	st_size:    i64,
	st_blksize: i32,
	_pad2:      i32,
	st_blocks:  i64,
	st_atime:   Timespec,
	st_mtime:   Timespec,
	st_ctime:   Timespec,
	_unused:    [2]u32,
}
#assert(size_of(Stat) == 128)

Pollfd :: struct {
	fd:      i32,
	events:  i16,
	revents: i16,
}
#assert(size_of(Pollfd) == 8)

Kernel_Sigaction :: struct {
	handler:  rawptr,
	flags:    u64,
	restorer: rawptr,
	mask:     u64,
}
#assert(size_of(Kernel_Sigaction) == 32)

Termios :: struct {
	c_iflag: u32,
	c_oflag: u32,
	c_cflag: u32,
	c_lflag: u32,
	c_line:  u8,
	c_cc:    [NCCS]u8,
}
#assert(size_of(Termios) == 36)

Winsize :: struct {
	ws_row:    u16,
	ws_col:    u16,
	ws_xpixel: u16,
	ws_ypixel: u16,
}
#assert(size_of(Winsize) == 8)

Sockaddr_In :: struct {
	sin_family: u16,
	sin_port:   u16,
	sin_addr:   [4]u8,
	sin_zero:   [8]u8,
}
#assert(size_of(Sockaddr_In) == 16)

Sockaddr_Un :: struct {
	sun_family: u16,
	sun_path:   [108]u8,
}
#assert(size_of(Sockaddr_Un) == 110)

Ifreq :: struct {
	ifr_name: [IFNAMSIZ]u8,
	using ifru: struct #raw_union {
		ifr_addr:  Sockaddr_In,
		ifr_flags: i16,
		ifr_mtu:   i32,
		_pad:      [24]u8,
	},
}
#assert(size_of(Ifreq) == 40)

Rtentry :: struct {
	rt_pad1:    u64,
	rt_dst:     Sockaddr_In,
	rt_gateway: Sockaddr_In,
	rt_genmask: Sockaddr_In,
	rt_flags:   u16,
	rt_pad2:    i16,
	rt_pad3:    u64,
	rt_pad4:    rawptr,
	rt_metric:  i16,
	rt_dev:     [^]u8,
	rt_mtu:     u64,
	rt_window:  u64,
	rt_irtt:    u16,
}
#assert(size_of(Rtentry) == 120)
#assert(offset_of(Rtentry, rt_dst) == 8)
#assert(offset_of(Rtentry, rt_gateway) == 24)
#assert(offset_of(Rtentry, rt_genmask) == 40)
#assert(offset_of(Rtentry, rt_flags) == 56)
#assert(offset_of(Rtentry, rt_dev) == 88)

// Raw syscall wrappers. Negative returns in [-4095, -1] encode -errno.

sys_read :: proc "contextless" (fd: i32, buf: rawptr, count: int) -> int {
	return int(intrinsics.syscall(SYS_read, uintptr(fd), uintptr(buf), uintptr(count)))
}

sys_write :: proc "contextless" (fd: i32, buf: rawptr, count: int) -> int {
	return int(intrinsics.syscall(SYS_write, uintptr(fd), uintptr(buf), uintptr(count)))
}

sys_open :: proc "contextless" (path: cstring, flags: u32, mode: u32 = 0) -> i32 {
	return i32(intrinsics.syscall(SYS_openat, AT_FDCWD, uintptr(rawptr(path)), uintptr(flags), uintptr(mode)))
}

sys_openat :: proc "contextless" (dirfd: i32, path: cstring, flags: u32, mode: u32 = 0) -> i32 {
	return i32(intrinsics.syscall(SYS_openat, uintptr(dirfd), uintptr(rawptr(path)), uintptr(flags), uintptr(mode)))
}

sys_close :: proc "contextless" (fd: i32) -> int {
	return int(intrinsics.syscall(SYS_close, uintptr(fd)))
}

sys_access :: proc "contextless" (path: cstring, mode: i32) -> int {
	return int(intrinsics.syscall(SYS_faccessat, AT_FDCWD, uintptr(rawptr(path)), uintptr(mode), 0))
}

sys_stat :: proc "contextless" (path: cstring, st: ^Stat) -> int {
	return int(intrinsics.syscall(SYS_fstatat, AT_FDCWD, uintptr(rawptr(path)), uintptr(st), 0))
}

sys_lstat :: proc "contextless" (path: cstring, st: ^Stat) -> int {
	return int(intrinsics.syscall(SYS_fstatat, AT_FDCWD, uintptr(rawptr(path)), uintptr(st), AT_SYMLINK_NOFOLLOW))
}

sys_fstatat :: proc "contextless" (dirfd: i32, path: cstring, st: ^Stat, flags: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_fstatat, uintptr(dirfd), uintptr(rawptr(path)), uintptr(st), flags))
}

sys_fstat :: proc "contextless" (fd: i32, st: ^Stat) -> int {
	return int(intrinsics.syscall(SYS_fstat, uintptr(fd), uintptr(st)))
}

sys_mkdir :: proc "contextless" (path: cstring, mode: u32) -> int {
	return int(intrinsics.syscall(SYS_mkdirat, AT_FDCWD, uintptr(rawptr(path)), uintptr(mode)))
}

sys_mkdirat :: proc "contextless" (dirfd: i32, path: cstring, mode: u32) -> int {
	return int(intrinsics.syscall(SYS_mkdirat, uintptr(dirfd), uintptr(rawptr(path)), uintptr(mode)))
}

sys_mknodat :: proc "contextless" (dirfd: i32, path: cstring, mode: u32, dev: u64) -> int {
	return int(intrinsics.syscall(SYS_mknodat, uintptr(dirfd), uintptr(rawptr(path)), uintptr(mode), uintptr(dev)))
}

sys_unlinkat :: proc "contextless" (dirfd: i32, path: cstring, flags: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_unlinkat, uintptr(dirfd), uintptr(rawptr(path)), flags))
}

sys_unlink :: proc "contextless" (path: cstring) -> int {
	return int(intrinsics.syscall(SYS_unlinkat, AT_FDCWD, uintptr(rawptr(path)), 0))
}

sys_rmdir :: proc "contextless" (path: cstring) -> int {
	return int(intrinsics.syscall(SYS_unlinkat, AT_FDCWD, uintptr(rawptr(path)), 0x200)) // AT_REMOVEDIR
}

sys_symlink :: proc "contextless" (target, linkpath: cstring) -> int {
	return int(intrinsics.syscall(SYS_symlinkat, uintptr(rawptr(target)), AT_FDCWD, uintptr(rawptr(linkpath))))
}

sys_symlinkat :: proc "contextless" (target: cstring, newdirfd: i32, linkpath: cstring) -> int {
	return int(intrinsics.syscall(SYS_symlinkat, uintptr(rawptr(target)), uintptr(newdirfd), uintptr(rawptr(linkpath))))
}

sys_readlink :: proc "contextless" (path: cstring, buf: rawptr, bufsiz: int) -> int {
	return int(intrinsics.syscall(SYS_readlinkat, AT_FDCWD, uintptr(rawptr(path)), uintptr(buf), uintptr(bufsiz)))
}

sys_readlinkat :: proc "contextless" (dirfd: i32, path: cstring, buf: rawptr, bufsiz: int) -> int {
	return int(intrinsics.syscall(SYS_readlinkat, uintptr(dirfd), uintptr(rawptr(path)), uintptr(buf), uintptr(bufsiz)))
}

sys_chmod :: proc "contextless" (path: cstring, mode: u32) -> int {
	return int(intrinsics.syscall(SYS_fchmodat, AT_FDCWD, uintptr(rawptr(path)), uintptr(mode), 0))
}

sys_chown :: proc "contextless" (path: cstring, uid, gid: u32) -> int {
	return int(intrinsics.syscall(SYS_fchownat, AT_FDCWD, uintptr(rawptr(path)), uintptr(uid), uintptr(gid), 0))
}

sys_lchown :: proc "contextless" (path: cstring, uid, gid: u32) -> int {
	return int(intrinsics.syscall(SYS_fchownat, AT_FDCWD, uintptr(rawptr(path)), uintptr(uid), uintptr(gid), AT_SYMLINK_NOFOLLOW))
}

sys_fchmodat :: proc "contextless" (dirfd: i32, path: cstring, mode: u32, flags: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_fchmodat, uintptr(dirfd), uintptr(rawptr(path)), uintptr(mode), flags))
}

sys_fchownat :: proc "contextless" (dirfd: i32, path: cstring, uid, gid: u32, flags: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_fchownat, uintptr(dirfd), uintptr(rawptr(path)), uintptr(uid), uintptr(gid), flags))
}

sys_getdents64 :: proc "contextless" (fd: i32, buf: rawptr, count: int) -> int {
	return int(intrinsics.syscall(SYS_getdents64, uintptr(fd), uintptr(buf), uintptr(count)))
}

sys_umount2 :: proc "contextless" (target: cstring, flags: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_umount2, uintptr(rawptr(target)), flags))
}

sys_chdir :: proc "contextless" (path: cstring) -> int {
	return int(intrinsics.syscall(SYS_chdir, uintptr(rawptr(path))))
}

sys_fchdir :: proc "contextless" (fd: i32) -> int {
	return int(intrinsics.syscall(SYS_fchdir, uintptr(fd)))
}

sys_chroot :: proc "contextless" (path: cstring) -> int {
	return int(intrinsics.syscall(SYS_chroot, uintptr(rawptr(path))))
}

sys_pivot_root :: proc "contextless" (new_root, put_old: cstring) -> int {
	return int(intrinsics.syscall(SYS_pivot_root, uintptr(rawptr(new_root)), uintptr(rawptr(put_old))))
}

sys_mount :: proc "contextless" (source, target, fstype: cstring, flags: uintptr, data: cstring) -> int {
	return int(intrinsics.syscall(
		SYS_mount,
		uintptr(rawptr(source)),
		uintptr(rawptr(target)),
		uintptr(rawptr(fstype)),
		flags,
		uintptr(rawptr(data)),
	))
}

sys_pipe :: proc "contextless" (fds: ^[2]i32, flags: u32 = 0) -> int {
	return int(intrinsics.syscall(SYS_pipe2, uintptr(fds), uintptr(flags)))
}

sys_dup2 :: proc "contextless" (oldfd, newfd: i32) -> i32 {
	if oldfd == newfd {
		return newfd
	}
	return i32(intrinsics.syscall(SYS_dup3, uintptr(oldfd), uintptr(newfd), 0))
}

sys_fcntl :: proc "contextless" (fd: i32, cmd: uintptr, arg: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_fcntl, uintptr(fd), cmd, arg))
}

sys_ioctl :: proc "contextless" (fd: i32, req: uintptr, arg: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_ioctl, uintptr(fd), req, arg))
}

sys_nanosleep :: proc "contextless" (req: ^Timespec) -> int {
	return int(intrinsics.syscall(SYS_nanosleep, uintptr(req), 0))
}

sys_clock_settime :: proc "contextless" (clock_id: i32, ts: ^Timespec) -> int {
	return int(intrinsics.syscall(SYS_clock_settime, uintptr(clock_id), uintptr(ts)))
}

sys_clock_gettime :: proc "contextless" (clock_id: i32, ts: ^Timespec) -> int {
	return int(intrinsics.syscall(SYS_clock_gettime, uintptr(clock_id), uintptr(ts)))
}

sys_uname :: proc "contextless" (uts: ^Utsname) -> int {
	return int(intrinsics.syscall(SYS_uname, uintptr(uts)))
}

sys_sync :: proc "contextless" () {
	_ = intrinsics.syscall(SYS_sync)
}

sys_reboot_poweroff :: proc "contextless" () -> int {
	return int(intrinsics.syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2, LINUX_REBOOT_CMD_POWER_OFF, 0))
}

sys_sethostname :: proc "contextless" (name: rawptr, length: int) -> int {
	return int(intrinsics.syscall(SYS_sethostname, uintptr(name), uintptr(length)))
}

sys_setgroups :: proc "contextless" (size: int, list: rawptr) -> int {
	return int(intrinsics.syscall(SYS_setgroups, uintptr(size), uintptr(list)))
}

sys_umask :: proc "contextless" (mask: u32) -> u32 {
	return u32(intrinsics.syscall(SYS_umask, uintptr(mask)))
}

sys_prctl :: proc "contextless" (option: uintptr, arg2: uintptr = 0, arg3: uintptr = 0, arg4: uintptr = 0, arg5: uintptr = 0) -> int {
	return int(intrinsics.syscall(SYS_prctl, option, arg2, arg3, arg4, arg5))
}

sys_capget :: proc "contextless" (hdr: ^Cap_User_Header, data: [^]Cap_User_Data) -> int {
	return int(intrinsics.syscall(SYS_capget, uintptr(hdr), uintptr(data)))
}

sys_capset :: proc "contextless" (hdr: ^Cap_User_Header, data: [^]Cap_User_Data) -> int {
	return int(intrinsics.syscall(SYS_capset, uintptr(hdr), uintptr(data)))
}

linux_makedev :: proc "contextless" (maj, min: u32) -> u64 {
	return (u64(maj & 0xFFF) << 8) |
		(u64(min & 0xFF)) |
		(u64(min & 0xFFFF_FF00) << 12) |
		(u64(maj & 0xFFFF_F000) << 32)
}

is_reg_mode :: proc "contextless" (mode: u32) -> bool {
	return (mode & S_IFMT) == S_IFREG
}

sys_setgid :: proc "contextless" (gid: u32) -> int {
	return int(intrinsics.syscall(SYS_setgid, uintptr(gid)))
}

sys_setuid :: proc "contextless" (uid: u32) -> int {
	return int(intrinsics.syscall(SYS_setuid, uintptr(uid)))
}

sys_setsid :: proc "contextless" () -> i32 {
	return i32(intrinsics.syscall(SYS_setsid))
}

sys_setpgid :: proc "contextless" (pid, pgid: i32) -> int {
	return int(intrinsics.syscall(SYS_setpgid, uintptr(pid), uintptr(pgid)))
}

sys_execve :: proc "contextless" (path: cstring, argv: [^]cstring, envp: [^]cstring) -> int {
	return int(intrinsics.syscall(SYS_execve, uintptr(rawptr(path)), uintptr(argv), uintptr(envp)))
}

sys_fork :: proc "contextless" () -> i32 {
	// On Linux ARM64, fork() is clone(SIGCHLD, 0, 0, 0, 0).
	return i32(intrinsics.syscall(SYS_clone, uintptr(SIGCHLD), 0, 0, 0, 0))
}

sys_waitpid :: proc "contextless" (pid: i32, status: ^i32, options: i32) -> i32 {
	return i32(intrinsics.syscall(SYS_wait4, uintptr(int(pid)), uintptr(status), uintptr(options), 0))
}

sys_kill :: proc "contextless" (pid: i32, sig: i32) -> int {
	return int(intrinsics.syscall(SYS_kill, uintptr(int(pid)), uintptr(sig)))
}

sys_sigaction :: proc "contextless" (sig: i32, act: ^Kernel_Sigaction) -> int {
	return int(intrinsics.syscall(SYS_rt_sigaction, uintptr(sig), uintptr(act), 0, size_of(u64)))
}

sys_signal_ignore :: proc "contextless" (sig: i32) {
	act := Kernel_Sigaction{handler = rawptr(SIG_IGN)}
	_ = sys_sigaction(sig, &act)
}

sys_signal_default :: proc "contextless" (sig: i32) {
	act := Kernel_Sigaction{handler = rawptr(SIG_DFL)}
	_ = sys_sigaction(sig, &act)
}

sys_poll :: proc "contextless" (fds: [^]Pollfd, nfds: int, timeout_ms: i32) -> int {
	if timeout_ms < 0 {
		return int(intrinsics.syscall(SYS_ppoll, uintptr(fds), uintptr(nfds), 0, 0, size_of(u64)))
	}
	ts := Timespec{
		tv_sec  = i64(timeout_ms / 1000),
		tv_nsec = i64(timeout_ms % 1000) * 1_000_000,
	}
	return int(intrinsics.syscall(SYS_ppoll, uintptr(fds), uintptr(nfds), uintptr(&ts), 0, size_of(u64)))
}

sys_pause :: proc "contextless" () {
	_ = intrinsics.syscall(SYS_ppoll, 0, 0, 0, 0, size_of(u64))
}

sys_socket :: proc "contextless" (domain: u16, sock_type: i32, protocol: i32) -> i32 {
	return i32(intrinsics.syscall(SYS_socket, uintptr(domain), uintptr(sock_type), uintptr(protocol)))
}

sys_bind :: proc "contextless" (fd: i32, addr: rawptr, addrlen: u32) -> int {
	return int(intrinsics.syscall(SYS_bind, uintptr(fd), uintptr(addr), uintptr(addrlen)))
}

sys_listen :: proc "contextless" (fd: i32, backlog: i32) -> int {
	return int(intrinsics.syscall(SYS_listen, uintptr(fd), uintptr(backlog)))
}

sys_accept4 :: proc "contextless" (fd: i32, addr: rawptr, addrlen: ^u32, flags: i32) -> i32 {
	return i32(intrinsics.syscall(SYS_accept4, uintptr(fd), uintptr(addr), uintptr(addrlen), uintptr(flags)))
}

sys_shutdown :: proc "contextless" (fd: i32, how: i32) -> int {
	return int(intrinsics.syscall(SYS_shutdown, uintptr(fd), uintptr(how)))
}

sys_finit_module :: proc "contextless" (fd: i32, params: cstring, flags: i32) -> int {
	return int(intrinsics.syscall(SYS_finit_module, uintptr(fd), uintptr(rawptr(params)), uintptr(flags)))
}

sys_exit :: proc "contextless" (code: i32) -> ! {
	_ = intrinsics.syscall(SYS_exit_group, uintptr(code))
	for {}
}

// Wait-status helpers (Linux waitpid status encoding).

wtermsig :: proc "contextless" (status: i32) -> i32 {
	return status & 0x7f
}

wifexited :: proc "contextless" (status: i32) -> bool {
	return wtermsig(status) == 0
}

wexitstatus :: proc "contextless" (status: i32) -> i32 {
	return (status >> 8) & 0xff
}

wifsignaled :: proc "contextless" (status: i32) -> bool {
	s := wtermsig(status)
	return s != 0 && s != 0x7f
}

is_dir_mode :: proc "contextless" (mode: u32) -> bool {
	return (mode & S_IFMT) == S_IFDIR
}

errno_name :: proc "contextless" (err: int) -> string {
	switch err {
	case EPERM:        return "Operation not permitted"
	case ENOENT:       return "No such file or directory"
	case ESRCH:        return "No such process"
	case EINTR:        return "Interrupted system call"
	case EIO:          return "I/O error"
	case ENXIO:        return "No such device or address"
	case ENOEXEC:      return "Exec format error"
	case EBADF:        return "Bad file descriptor"
	case ECHILD:       return "No child processes"
	case EAGAIN:       return "Resource temporarily unavailable"
	case ENOMEM:       return "Out of memory"
	case EACCES:       return "Permission denied"
	case EBUSY:        return "Device or resource busy"
	case EEXIST:       return "File exists"
	case ENODEV:       return "No such device"
	case ENOTDIR:      return "Not a directory"
	case EISDIR:       return "Is a directory"
	case EINVAL:       return "Invalid argument"
	case EMFILE:       return "Too many open files"
	case ENOSPC:       return "No space left on device"
	case EROFS:        return "Read-only file system"
	case EPIPE:        return "Broken pipe"
	case ENAMETOOLONG: return "File name too long"
	case ENOSYS:       return "Function not implemented"
	}
	return "Unknown error"
}
