package virtio

import "core:c"
import "core:mem"
import "core:encoding/endian"
import "core:sync"
import "core:sys/posix"

foreign import libsystem_fs "system:System"

@(default_calling_convention = "c")
foreign libsystem_fs {
	@(link_name = "renameatx_np")
	fs_renameatx_np :: proc(fromfd: posix.FD, from: cstring, tofd: posix.FD, to: cstring, flags: c.uint) -> c.int ---
	@(link_name = "fgetxattr")
	fs_fgetxattr :: proc(fd: posix.FD, name: cstring, value: rawptr, size: c.size_t, position: u32, options: c.int) -> c.ssize_t ---
	@(link_name = "fsetxattr")
	fs_fsetxattr :: proc(fd: posix.FD, name: cstring, value: rawptr, size: c.size_t, position: u32, options: c.int) -> c.int ---
}

VIRTIO_ID_FS :: u32(26)

FS_QUEUE_HIPRIO  :: 0
FS_QUEUE_REQUEST :: 1
FS_MAX_REQ_QUEUES :: 8
FS_QUEUE_SIZE    :: u16(256)
FS_TAG_MAX_LEN   :: 36

MAX_FS_INODES      :: 4096
MAX_FS_INODES_HARD :: 262144
MAX_FS_ANCHOR_FDS  :: 16384
MAX_FS_HANDLES      :: 2048
MAX_FS_HANDLES_HARD :: 16384
FS_MAX_WRITE     :: u32(256 * 1024)
FS_MAX_PAGES     :: u16(64)
FS_REQ_BUF_SIZE  :: 64 * 1024
FS_RESP_BUF_SIZE :: 64 * 1024 + 256
FS_SINGLE_FILE_ENTRY :: "file"
FS_UGID_XATTR_NAME   :: "com.dokar.ugid"
FOPEN_KEEP_CACHE     :: u32(1 << 1)

FUSE_KERNEL_VERSION       :: u32(7)
FUSE_KERNEL_MINOR_VERSION :: u32(31)
FUSE_ROOT_ID              :: u64(1)

FUSE_IN_HEADER_SIZE  :: 40
FUSE_OUT_HEADER_SIZE :: 16
FUSE_ATTR_SIZE       :: 88
FUSE_ENTRY_OUT_SIZE  :: 128
FUSE_ATTR_OUT_SIZE   :: 104
FUSE_OPEN_OUT_SIZE   :: 16
FUSE_INIT_OUT_SIZE   :: 64
FUSE_STATFS_OUT_SIZE :: 80
FUSE_DIRENT_HDR_SIZE :: 24
FUSE_DIRENTPLUS_HDR  :: 152

// Darwin-specific open flags for symlink-safe descriptor anchoring
@(private)
DARWIN_O_RDONLY    :: c.int(0x00000000)
@(private)
DARWIN_O_NONBLOCK  :: c.int(0x00000004)
@(private)
DARWIN_O_NOFOLLOW  :: c.int(0x00000100)
@(private)
DARWIN_O_EVTONLY   :: c.int(0x00008000)
@(private)
DARWIN_O_DIRECTORY :: c.int(0x00100000)
@(private)
DARWIN_O_SYMLINK   :: c.int(0x00200000)
@(private)
DARWIN_O_CLOEXEC   :: c.int(0x01000000)

@(private)
DARWIN_RENAME_SWAP :: c.uint(0x00000002)
@(private)
DARWIN_RENAME_EXCL :: c.uint(0x00000004)

// FUSE opcodes
FUSE_LOOKUP       :: u32(1)
FUSE_FORGET       :: u32(2)
FUSE_GETATTR      :: u32(3)
FUSE_SETATTR      :: u32(4)
FUSE_READLINK     :: u32(5)
FUSE_SYMLINK      :: u32(6)
FUSE_MKNOD        :: u32(8)
FUSE_MKDIR        :: u32(9)
FUSE_UNLINK       :: u32(10)
FUSE_RMDIR        :: u32(11)
FUSE_RENAME       :: u32(12)
FUSE_LINK         :: u32(13)
FUSE_OPEN         :: u32(14)
FUSE_READ         :: u32(15)
FUSE_WRITE        :: u32(16)
FUSE_STATFS       :: u32(17)
FUSE_RELEASE      :: u32(18)
FUSE_FSYNC        :: u32(20)
FUSE_SETXATTR     :: u32(21)
FUSE_GETXATTR     :: u32(22)
FUSE_LISTXATTR    :: u32(23)
FUSE_REMOVEXATTR  :: u32(24)
FUSE_FLUSH        :: u32(25)
FUSE_INIT         :: u32(26)
FUSE_OPENDIR      :: u32(27)
FUSE_READDIR      :: u32(28)
FUSE_RELEASEDIR   :: u32(29)
FUSE_FSYNCDIR     :: u32(30)
FUSE_ACCESS       :: u32(34)
FUSE_CREATE       :: u32(35)
FUSE_INTERRUPT    :: u32(36)
FUSE_DESTROY      :: u32(38)
FUSE_BATCH_FORGET :: u32(42)
FUSE_FALLOCATE    :: u32(43)
FUSE_READDIRPLUS  :: u32(44)
FUSE_RENAME2      :: u32(45)
FUSE_LSEEK        :: u32(46)

// FUSE INIT flags
FUSE_ASYNC_READ       :: u32(1 << 0)
FUSE_ATOMIC_O_TRUNC   :: u32(1 << 3)
FUSE_BIG_WRITES       :: u32(1 << 5)
FUSE_DO_READDIRPLUS   :: u32(1 << 13)
FUSE_READDIRPLUS_AUTO :: u32(1 << 14)
FUSE_WRITEBACK_CACHE  :: u32(1 << 16)
FUSE_PARALLEL_DIROPS  :: u32(1 << 18)
FUSE_MAX_PAGES        :: u32(1 << 22)
FUSE_CACHE_SYMLINKS   :: u32(1 << 23)

// FUSE SETATTR valid bits
FATTR_MODE         :: u32(1 << 0)
FATTR_UID          :: u32(1 << 1)
FATTR_GID          :: u32(1 << 2)
FATTR_SIZE         :: u32(1 << 3)
FATTR_ATIME        :: u32(1 << 4)
FATTR_MTIME        :: u32(1 << 5)
FATTR_FH           :: u32(1 << 6)
FATTR_ATIME_NOW    :: u32(1 << 7)
FATTR_MTIME_NOW    :: u32(1 << 8)
FATTR_CTIME        :: u32(1 << 10)
FATTR_KILL_SUIDGID :: u32(1 << 11)

FUSE_GETATTR_FH :: u32(1 << 0)

// Linux rename2 flags
LINUX_RENAME_NOREPLACE :: u32(1 << 0)
LINUX_RENAME_EXCHANGE  :: u32(1 << 1)

// Linux aarch64 open flags (arch/arm64/include/uapi/asm/fcntl.h + asm-generic/fcntl.h)
LINUX_O_ACCMODE   :: u32(0o000003)
LINUX_O_RDONLY    :: u32(0o000000)
LINUX_O_WRONLY    :: u32(0o000001)
LINUX_O_RDWR      :: u32(0o000002)
LINUX_O_CREAT     :: u32(0o000100)
LINUX_O_EXCL      :: u32(0o000200)
LINUX_O_TRUNC     :: u32(0o001000)
LINUX_O_APPEND    :: u32(0o002000)
LINUX_O_NONBLOCK  :: u32(0o004000)
LINUX_O_DIRECTORY :: u32(0o040000)
LINUX_O_NOFOLLOW  :: u32(0o100000)

// Linux ARM64 errno constants
LINUX_EPERM        :: i32(1)
LINUX_ENOENT       :: i32(2)
LINUX_EIO          :: i32(5)
LINUX_ENXIO        :: i32(6)
LINUX_EBADF        :: i32(9)
LINUX_EAGAIN       :: i32(11)
LINUX_ENOMEM       :: i32(12)
LINUX_EACCES       :: i32(13)
LINUX_EFAULT       :: i32(14)
LINUX_EBUSY        :: i32(16)
LINUX_EEXIST       :: i32(17)
LINUX_EXDEV        :: i32(18)
LINUX_ENODEV       :: i32(19)
LINUX_ENOTDIR      :: i32(20)
LINUX_EISDIR       :: i32(21)
LINUX_EINVAL       :: i32(22)
LINUX_ENFILE       :: i32(23)
LINUX_EMFILE       :: i32(24)
LINUX_ETXTBSY      :: i32(26)
LINUX_EFBIG        :: i32(27)
LINUX_ENOSPC       :: i32(28)
LINUX_ESPIPE       :: i32(29)
LINUX_EROFS        :: i32(30)
LINUX_EMLINK       :: i32(31)
LINUX_EPIPE        :: i32(32)
LINUX_ENAMETOOLONG :: i32(36)
LINUX_ENOLCK       :: i32(37)
LINUX_ENOSYS       :: i32(38)
LINUX_ENOTEMPTY    :: i32(39)
LINUX_ELOOP        :: i32(40)
LINUX_ENODATA      :: i32(61)
LINUX_EOVERFLOW    :: i32(75)
LINUX_EOPNOTSUPP   :: i32(95)
LINUX_ESTALE       :: i32(116)

FS_Inode :: struct {
	node_id:    u64,
	parent_id:  u64,
	refcount:   u64,
	pin:        i32,
	dev:        posix.dev_t,
	ino:        posix.ino_t,
	host_fd:    posix.FD,
	virt_uid:     u32,
	virt_gid:     u32,
	has_virt_uid: bool,
	has_virt_gid: bool,
	is_dir:        bool,
	is_symlink:    bool,
	anchor_recent: bool,
	used:          bool,
	name_len:   u16,
	name:       [256]u8,
}

FS_Handle :: struct {
	fh:               u64,
	node_id:          u64,
	host_fd:          posix.FD,
	dir_stream:       posix.DIR,
	dir_pos:          u64,
	in_flight:        i32,
	is_dir:           bool,
	used:             bool,
	closing:          bool,
	has_pending:      bool,
	pending_ino:      u64,
	pending_type:     u8,
	pending_name_len: u16,
	pending_name:     [256]u8,
}

// Per-virtqueue scratch & lock state so concurrent vCPUs drain distinct queues in parallel.
FS_Queue_State :: struct {
	mu:       sync.Mutex,
	req_buf:  [FS_REQ_BUF_SIZE]u8,
	resp_buf: [FS_RESP_BUF_SIZE]u8,
	iovecs:   [MAX_CHAIN_DESCS]posix.iovec,
}

FS_Stats :: struct {
	kicks:      u64,
	requests:   u64,
	hiprio_ops: u64,
	bytes_read: u64,
	bytes_writ: u64,
	errors:     u64,
	irqs:       u64,
}

FS_Device :: struct {
	transport:            MMIO_Transport,
	allocator:            mem.Allocator,
	host_uid:             u32,
	host_gid:             u32,
	read_only:            bool,
	cache_mode:           bool, // Build cache/bind mounts: longer entry/attr TTL, FOPEN_KEEP_CACHE, skip ugid xattr
	single_file:          bool,
	single_file_name_len: u16,
	single_file_name:     [256]u8,
	initialized:          bool,
	irq_mu:               sync.Mutex,
	table_mu:             sync.Mutex,
	q_states:             []FS_Queue_State,
	next_node_id:         u64,
	next_fh:              u64,
	inodes:               #soa[]FS_Inode,
	handles:              #soa[]FS_Handle,
	readdir_mus:          [64]sync.Mutex,
	node_id_hash:         []i32,
	dev_ino_hash:         []i32,
	handle_hash:          []i32,
	inode_free_next:      []i32,
	handle_free_next:     []i32,
	inode_free_head:      i32,
	handle_free_head:     i32,
	active_inodes:        int,
	active_handles:       int,
	active_anchor_fds:    int,
	max_anchor_fds:       int,
	anchor_evict_cursor:  int,
	max_handles_hard:     int,
	stats:                FS_Stats,
}

// Explicit macOS/Darwin errno -> Linux ARM64 errno mapping.
darwin_errno_to_linux :: proc(err: posix.Errno) -> i32 {
	#partial switch err {
	case .NONE:         return 0
	case .EPERM:        return LINUX_EPERM
	case .ENOENT:       return LINUX_ENOENT
	case .EIO:          return LINUX_EIO
	case .ENXIO:        return LINUX_ENXIO
	case .EBADF:        return LINUX_EBADF
	case .EAGAIN:       return LINUX_EAGAIN
	case .ENOMEM:       return LINUX_ENOMEM
	case .EACCES:       return LINUX_EACCES
	case .EFAULT:       return LINUX_EFAULT
	case .EBUSY:        return LINUX_EBUSY
	case .EEXIST:       return LINUX_EEXIST
	case .EXDEV:        return LINUX_EXDEV
	case .ENODEV:       return LINUX_ENODEV
	case .ENOTDIR:      return LINUX_ENOTDIR
	case .EISDIR:       return LINUX_EISDIR
	case .EINVAL:       return LINUX_EINVAL
	case .ENFILE:       return LINUX_ENFILE
	case .EMFILE:       return LINUX_EMFILE
	case .ETXTBSY:      return LINUX_ETXTBSY
	case .EFBIG:        return LINUX_EFBIG
	case .ENOSPC:       return LINUX_ENOSPC
	case .ESPIPE:       return LINUX_ESPIPE
	case .EROFS:        return LINUX_EROFS
	case .EMLINK:       return LINUX_EMLINK
	case .EPIPE:        return LINUX_EPIPE
	case .ENAMETOOLONG: return LINUX_ENAMETOOLONG
	case .ENOLCK:       return LINUX_ENOLCK
	case .ENOSYS:       return LINUX_ENOSYS
	case .ENOTEMPTY:    return LINUX_ENOTEMPTY
	case .ELOOP:        return LINUX_ELOOP
	case .ENODATA:      return LINUX_ENODATA
	case .EOVERFLOW:    return LINUX_EOVERFLOW
	case .EOPNOTSUPP:   return LINUX_EOPNOTSUPP
	case .ESTALE:       return LINUX_ESTALE
	}
	return LINUX_EIO
}

// Explicit Linux aarch64 O_* open flags -> macOS/Darwin posix.O_Flags mapping.
linux_open_flags_to_darwin :: proc(linux_flags: u32) -> posix.O_Flags {
	out: posix.O_Flags
	switch linux_flags & LINUX_O_ACCMODE {
	case LINUX_O_WRONLY:
		out += {.WRONLY}
	case LINUX_O_RDWR:
		out += {.RDWR}
	}
	if (linux_flags & LINUX_O_CREAT) != 0 {
		out += {.CREAT}
	}
	if (linux_flags & LINUX_O_EXCL) != 0 {
		out += {.EXCL}
	}
	if (linux_flags & LINUX_O_TRUNC) != 0 {
		out += {.TRUNC}
	}
	if (linux_flags & LINUX_O_APPEND) != 0 {
		out += {.APPEND}
	}
	if (linux_flags & LINUX_O_NONBLOCK) != 0 {
		out += {.NONBLOCK}
	}
	if (linux_flags & LINUX_O_DIRECTORY) != 0 {
		out += {.DIRECTORY}
	}
	if (linux_flags & LINUX_O_NOFOLLOW) != 0 {
		out += {.NOFOLLOW}
	}
	return out
}

// Strictly validates a single path component name to prevent traversal/escape.
fs_validate_name :: proc(name: []u8) -> bool {
	if len(name) == 0 || len(name) > 255 {
		return false
	}
	if len(name) == 1 && name[0] == '.' {
		return false
	}
	if len(name) == 2 && name[0] == '.' && name[1] == '.' {
		return false
	}
	for b in name {
		if b == '/' || b == 0 {
			return false
		}
	}
	return true
}

@(private)
fs_parse_nul_str :: proc(buf: []u8) -> (str_bytes: []u8, rest: []u8, ok: bool) {
	for i in 0 ..< len(buf) {
		if buf[i] == 0 {
			return buf[:i], buf[i + 1:], true
		}
	}
	return nil, nil, false
}

@(private)
fs_name_to_cstr :: proc(buf: ^[256]u8, name: []u8) -> cstring {
	n := min(len(name), 255)
	copy(buf[:n], name[:n])
	buf[n] = 0
	return cstring(&buf[0])
}

// Raises the process soft RLIMIT_NOFILE on macOS so high-inode virtio-fs walks
// and open handle tables do not hit macOS's conservative 256-FD default soft limit.
fs_raise_nofile_rlimit :: proc() {
	rl: posix.rlimit
	if posix.getrlimit(.NOFILE, &rl) != .OK {
		return
	}
	targets := [?]posix.rlim_t{92160, 65536, 32768, 24576, 16384, 10240, 8192, 4096}
	for target in targets {
		cand := target
		if rl.rlim_max != posix.RLIM_INFINITY && cand > rl.rlim_max {
			cand = rl.rlim_max
		}
		if cand <= rl.rlim_cur {
			return
		}
		nrl := posix.rlimit{rlim_cur = cand, rlim_max = rl.rlim_max}
		if posix.setrlimit(.NOFILE, &nrl) == .OK {
			return
		}
	}
}

// Computes a safe anchor-FD budget strictly below the effective process soft RLIMIT_NOFILE,
// leaving headroom for open file handles, sockets, VMM FDs, and sibling bind mounts.
@(private)
fs_compute_max_anchor_fds :: proc() -> int {
	rl: posix.rlimit
	if posix.getrlimit(.NOFILE, &rl) != .OK || rl.rlim_cur == posix.RLIM_INFINITY {
		return MAX_FS_ANCHOR_FDS
	}
	if rl.rlim_cur < 1024 {
		return max(16, int(rl.rlim_cur) / 2)
	}
	quarter := rl.rlim_cur / 4
	if quarter >= posix.rlim_t(MAX_FS_ANCHOR_FDS) {
		return MAX_FS_ANCHOR_FDS
	}
	return clamp(int(quarter), 256, MAX_FS_ANCHOR_FDS)
}

// Computes a safe dynamic handle-table growth ceiling below the effective soft RLIMIT_NOFILE.
@(private)
fs_compute_max_handles_hard :: proc(initial_cap: int) -> int {
	rl: posix.rlimit
	if posix.getrlimit(.NOFILE, &rl) != .OK || rl.rlim_cur == posix.RLIM_INFINITY {
		return max(initial_cap, MAX_FS_HANDLES_HARD)
	}
	half := rl.rlim_cur / 2
	if half >= posix.rlim_t(MAX_FS_HANDLES_HARD) {
		return max(initial_cap, MAX_FS_HANDLES_HARD)
	}
	return max(initial_cap, max(64, int(half)))
}

@(private)
fs_next_pow2 :: proc(n: int) -> int {
	p := 8
	for p < n {
		p <<= 1
	}
	return p
}

@(private)
fs_hash_u64 :: proc(x: u64) -> u64 {
	h := x
	h ~= h >> 30
	h *= 0xbf58476d1ce4e5b9
	h ~= h >> 27
	h *= 0x94d049bb133111eb
	h ~= h >> 31
	return h
}

@(private)
fs_hash_dev_ino :: proc(dev: posix.dev_t, ino: posix.ino_t) -> u64 {
	return fs_hash_u64(u64(ino) ~ (u64(dev) * 0x9e3779b97f4a7c15))
}

@(private)
fs_alloc_tables :: proc(d: ^FS_Device, max_inodes, max_handles, num_queues: int, allocator: mem.Allocator) -> bool {
	in_cap := max(max_inodes, 4)
	h_cap := max(max_handles, 16)
	in_hash_cap := fs_next_pow2(in_cap * 2)
	h_hash_cap := fs_next_pow2(h_cap * 2)

	d.allocator = allocator
	d.inodes = make(#soa[]FS_Inode, in_cap, allocator)
	d.handles = make(#soa[]FS_Handle, h_cap, allocator)
	d.node_id_hash = make([]i32, in_hash_cap, allocator)
	d.dev_ino_hash = make([]i32, in_hash_cap, allocator)
	d.handle_hash = make([]i32, h_hash_cap, allocator)
	d.inode_free_next = make([]i32, in_cap, allocator)
	d.handle_free_next = make([]i32, h_cap, allocator)
	d.q_states = make([]FS_Queue_State, max(num_queues, 2), allocator)

	for i in 0 ..< in_cap {
		d.inodes.host_fd[i] = -1
	}
	for i in 0 ..< h_cap {
		d.handles.host_fd[i] = -1
	}
	d.anchor_evict_cursor = 1
	fs_reset_indices(d)
	return true
}

@(private)
fs_lock_all_queues :: proc(d: ^FS_Device) {
	for i in 0 ..< len(d.q_states) {
		sync.mutex_lock(&d.q_states[i].mu)
	}
}

@(private)
fs_unlock_all_queues :: proc(d: ^FS_Device) {
	for i := len(d.q_states) - 1; i >= 0; i -= 1 {
		sync.mutex_unlock(&d.q_states[i].mu)
	}
}

@(private)
fs_reset_indices :: proc(d: ^FS_Device) {
	for i in 0 ..< len(d.node_id_hash) {
		d.node_id_hash[i] = -1
	}
	for i in 0 ..< len(d.dev_ino_hash) {
		d.dev_ino_hash[i] = -1
	}
	for i in 0 ..< len(d.handle_hash) {
		d.handle_hash[i] = -1
	}
	// Slot 0 is reserved for root; free list links 1 ..< len(d.inodes).
	d.inode_free_head = -1
	if len(d.inodes) > 1 {
		d.inode_free_head = 1
		for i in 1 ..< len(d.inodes) - 1 {
			d.inode_free_next[i] = i32(i + 1)
		}
		d.inode_free_next[len(d.inodes) - 1] = -1
	}
	d.handle_free_head = -1
	if len(d.handles) > 0 {
		d.handle_free_head = 0
		for i in 0 ..< len(d.handles) - 1 {
			d.handle_free_next[i] = i32(i + 1)
		}
		d.handle_free_next[len(d.handles) - 1] = -1
	}
}

@(private)
fs_node_hash_insert :: proc(d: ^FS_Device, node_id: u64, slot: int) {
	mask := u64(len(d.node_id_hash) - 1)
	idx := fs_hash_u64(node_id) & mask
	for d.node_id_hash[idx] >= 0 {
		if d.inodes.node_id[d.node_id_hash[idx]] == node_id {
			d.node_id_hash[idx] = i32(slot)
			return
		}
		idx = (idx + 1) & mask
	}
	d.node_id_hash[idx] = i32(slot)
}

@(private)
fs_node_hash_remove :: proc(d: ^FS_Device, node_id: u64) {
	if len(d.node_id_hash) == 0 {
		return
	}
	mask := u64(len(d.node_id_hash) - 1)
	idx := fs_hash_u64(node_id) & mask
	for {
		s := d.node_id_hash[idx]
		if s < 0 {
			return
		}
		if d.inodes.node_id[s] == node_id {
			break
		}
		idx = (idx + 1) & mask
	}
	hole := idx
	curr := (hole + 1) & mask
	for {
		s := d.node_id_hash[curr]
		if s < 0 {
			d.node_id_hash[hole] = -1
			return
		}
		ideal := fs_hash_u64(d.inodes.node_id[s]) & mask
		if ((hole - ideal) & mask) < ((curr - ideal) & mask) {
			d.node_id_hash[hole] = s
			hole = curr
		}
		curr = (curr + 1) & mask
	}
}

@(private)
fs_dev_ino_hash_insert :: proc(d: ^FS_Device, dev: posix.dev_t, ino: posix.ino_t, slot: int) {
	mask := u64(len(d.dev_ino_hash) - 1)
	idx := fs_hash_dev_ino(dev, ino) & mask
	for d.dev_ino_hash[idx] >= 0 {
		s := d.dev_ino_hash[idx]
		if d.inodes.dev[s] == dev && d.inodes.ino[s] == ino {
			d.dev_ino_hash[idx] = i32(slot)
			return
		}
		idx = (idx + 1) & mask
	}
	d.dev_ino_hash[idx] = i32(slot)
}

@(private)
fs_dev_ino_hash_remove :: proc(d: ^FS_Device, dev: posix.dev_t, ino: posix.ino_t) {
	if len(d.dev_ino_hash) == 0 {
		return
	}
	mask := u64(len(d.dev_ino_hash) - 1)
	idx := fs_hash_dev_ino(dev, ino) & mask
	for {
		s := d.dev_ino_hash[idx]
		if s < 0 {
			return
		}
		if d.inodes.dev[s] == dev && d.inodes.ino[s] == ino {
			break
		}
		idx = (idx + 1) & mask
	}
	hole := idx
	curr := (hole + 1) & mask
	for {
		s := d.dev_ino_hash[curr]
		if s < 0 {
			d.dev_ino_hash[hole] = -1
			return
		}
		ideal := fs_hash_dev_ino(d.inodes.dev[s], d.inodes.ino[s]) & mask
		if ((hole - ideal) & mask) < ((curr - ideal) & mask) {
			d.dev_ino_hash[hole] = s
			hole = curr
		}
		curr = (curr + 1) & mask
	}
}

@(private)
fs_handle_hash_insert :: proc(d: ^FS_Device, fh: u64, slot: int) {
	mask := u64(len(d.handle_hash) - 1)
	idx := fs_hash_u64(fh) & mask
	for d.handle_hash[idx] >= 0 {
		if d.handles.fh[d.handle_hash[idx]] == fh {
			d.handle_hash[idx] = i32(slot)
			return
		}
		idx = (idx + 1) & mask
	}
	d.handle_hash[idx] = i32(slot)
}

@(private)
fs_handle_hash_remove :: proc(d: ^FS_Device, fh: u64) {
	if len(d.handle_hash) == 0 {
		return
	}
	mask := u64(len(d.handle_hash) - 1)
	idx := fs_hash_u64(fh) & mask
	for {
		s := d.handle_hash[idx]
		if s < 0 {
			return
		}
		if d.handles.fh[s] == fh {
			break
		}
		idx = (idx + 1) & mask
	}
	hole := idx
	curr := (hole + 1) & mask
	for {
		s := d.handle_hash[curr]
		if s < 0 {
			d.handle_hash[hole] = -1
			return
		}
		ideal := fs_hash_u64(d.handles.fh[s]) & mask
		if ((hole - ideal) & mask) < ((curr - ideal) & mask) {
			d.handle_hash[hole] = s
			hole = curr
		}
		curr = (curr + 1) & mask
	}
}

// Initializes a VirtIO 1.2 virtio-fs device anchored at host_dir (node_id = 1).
fs_init :: proc(
	d: ^FS_Device,
	host_dir: string,
	tag: string = "dokar0",
	read_only: bool = false,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
	max_inodes: int = MAX_FS_INODES,
	max_handles: int = MAX_FS_HANDLES,
	num_req_queues: int = 1,
	allocator := context.allocator,
) -> bool {
	d^ = {}
	if len(host_dir) == 0 || len(host_dir) >= 4096 || len(tag) == 0 || len(tag) > FS_TAG_MAX_LEN {
		return false
	}
	fs_raise_nofile_rlimit()

	path_buf: [4096]u8
	copy(path_buf[:len(host_dir)], transmute([]u8)host_dir)
	path_buf[len(host_dir)] = 0

	root_fd := posix.open(cstring(&path_buf[0]), {.DIRECTORY, .CLOEXEC})
	if root_fd < 0 {
		return false
	}
	st: posix.stat_t
	if posix.fstat(root_fd, &st) != .OK || !posix.S_ISDIR(st.st_mode) {
		posix.close(root_fd)
		return false
	}

	d.host_uid = u32(posix.getuid())
	d.host_gid = u32(posix.getgid())
	d.read_only = read_only
	d.next_node_id = 2
	d.next_fh = 1

	n_req := clamp(num_req_queues, 1, FS_MAX_REQ_QUEUES)
	total_queues := 1 + n_req
	fs_alloc_tables(d, max_inodes, max_handles, total_queues, allocator)

	// Slot 0 is permanently anchored to FUSE_ROOT_ID (1).
	d.inodes.node_id[0] = FUSE_ROOT_ID
	d.inodes.parent_id[0] = FUSE_ROOT_ID
	d.inodes.refcount[0] = 1
	d.inodes.dev[0] = st.st_dev
	d.inodes.ino[0] = st.st_ino
	d.inodes.host_fd[0] = root_fd
	d.inodes.is_dir[0] = true
	d.inodes.is_symlink[0] = false
	d.inodes.used[0] = true
	d.inodes.name_len[0] = 0
	d.active_inodes = 1
	d.active_anchor_fds = 1
	d.max_anchor_fds = fs_compute_max_anchor_fds()
	d.max_handles_hard = fs_compute_max_handles_hard(len(d.handles))
	fs_load_virt_ugid(d, 0, root_fd)
	fs_dev_ino_hash_insert(d, st.st_dev, st.st_ino, 0)

	features := VIRTIO_F_VERSION_1 | VIRTIO_RING_F_INDIRECT_DESC | VIRTIO_RING_F_EVENT_IDX
	q_sizes: [1 + FS_MAX_REQ_QUEUES]u16
	for qi in 0 ..< total_queues {
		q_sizes[qi] = FS_QUEUE_SIZE
	}
	mmio_init(&d.transport, VIRTIO_ID_FS, features, q_sizes[:total_queues], on_irq, irq_ctx)

	// VirtIO 1.2 §5.11.4 config space (>= 0x100):
	//   [0..36]  tag[36] (UTF-8, NUL-padded)
	//   [36..40] num_request_queues (u32le) = n_req
	copy(d.transport.config[0:len(tag)], transmute([]u8)tag)
	endian.put_u32(d.transport.config[36:40], .Little, u32(n_req))
	d.transport.config_len = 40
	return true
}

// Initializes a VirtIO 1.2 virtio-fs device exporting a single regular host file
// safely inside a synthetic read-only root directory containing only "file".
fs_init_file :: proc(
	d: ^FS_Device,
	host_file_path: string,
	tag: string = "dokar0",
	read_only: bool = false,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
	max_handles: int = 256,
	allocator := context.allocator,
) -> bool {
	d^ = {}
	if len(host_file_path) == 0 || len(host_file_path) >= 4096 || len(tag) == 0 || len(tag) > FS_TAG_MAX_LEN {
		return false
	}
	fs_raise_nofile_rlimit()

	slash := -1
	for i := len(host_file_path) - 1; i >= 0; i -= 1 {
		if host_file_path[i] == '/' {
			slash = i
			break
		}
	}
	if slash < 0 || slash + 1 >= len(host_file_path) {
		return false
	}
	parent_dir := "/" if slash == 0 else host_file_path[:slash]
	base_name := host_file_path[slash + 1:]
	if !fs_validate_name(transmute([]u8)base_name) {
		return false
	}

	pbuf: [4096]u8
	copy(pbuf[:len(parent_dir)], transmute([]u8)parent_dir)
	pbuf[len(parent_dir)] = 0

	parent_fd := posix.open(cstring(&pbuf[0]), {.DIRECTORY, .CLOEXEC})
	if parent_fd < 0 {
		return false
	}

	nbuf: [256]u8
	cname := fs_name_to_cstr(&nbuf, transmute([]u8)base_name)
	fst: posix.stat_t
	if posix.fstatat(parent_fd, cname, &fst, {.SYMLINK_NOFOLLOW}) != .OK || !posix.S_ISREG(fst.st_mode) {
		_ = posix.close(parent_fd)
		return false
	}

	d.host_uid = u32(posix.getuid())
	d.host_gid = u32(posix.getgid())
	d.read_only = read_only
	d.single_file = true
	d.single_file_name_len = u16(len(base_name))
	copy(d.single_file_name[:len(base_name)], transmute([]u8)base_name)
	d.single_file_name[len(base_name)] = 0
	d.next_node_id = 2
	d.next_fh = 1

	fs_alloc_tables(d, 4, max_handles, 2, allocator)

	d.inodes.node_id[0] = FUSE_ROOT_ID
	d.inodes.parent_id[0] = FUSE_ROOT_ID
	d.inodes.refcount[0] = 1
	d.inodes.host_fd[0] = parent_fd
	d.inodes.is_dir[0] = true
	d.inodes.is_symlink[0] = false
	d.inodes.used[0] = true
	d.inodes.name_len[0] = 0
	d.active_inodes = 1
	d.active_anchor_fds = 1
	d.max_anchor_fds = fs_compute_max_anchor_fds()
	d.max_handles_hard = fs_compute_max_handles_hard(len(d.handles))

	features := VIRTIO_F_VERSION_1 | VIRTIO_RING_F_INDIRECT_DESC | VIRTIO_RING_F_EVENT_IDX
	q_sizes := [2]u16{FS_QUEUE_SIZE, FS_QUEUE_SIZE}
	mmio_init(&d.transport, VIRTIO_ID_FS, features, q_sizes[:], on_irq, irq_ctx)

	copy(d.transport.config[0:len(tag)], transmute([]u8)tag)
	endian.put_u32(d.transport.config[36:40], .Little, 1)
	d.transport.config_len = 40
	return true
}

@(private)
fs_close_non_root_state :: proc(d: ^FS_Device) {
	for i in 0 ..< len(d.handles) {
		if d.handles.used[i] {
			// Caller must hold all q_states[0..N].mu (or be in post-vCPU fs_destroy)
			// so in_flight == 0; never close an active FD if a pin somehow remains.
			if d.handles.in_flight[i] != 0 {
				continue
			}
			if d.handles.is_dir[i] && d.handles.dir_stream[i] != nil {
				_ = posix.closedir(d.handles.dir_stream[i])
				d.handles.dir_stream[i] = nil
				d.handles.host_fd[i] = -1
			} else if d.handles.host_fd[i] >= 0 {
				_ = posix.close(d.handles.host_fd[i])
				d.handles.host_fd[i] = -1
			}
			d.handles.used[i] = false
			d.handles.fh[i] = 0
			d.handles.in_flight[i] = 0
			d.handles.closing[i] = false
			d.handles.has_pending[i] = false
		}
	}
	d.active_handles = 0
	for i in 1 ..< len(d.inodes) {
		if d.inodes.used[i] {
			if d.inodes.pin[i] != 0 {
				continue
			}
			if d.inodes.host_fd[i] >= 0 {
				_ = posix.close(d.inodes.host_fd[i])
				d.inodes.host_fd[i] = -1
			}
			d.inodes.used[i] = false
			d.inodes.node_id[i] = 0
			d.inodes.refcount[i] = 0
			d.inodes.pin[i] = 0
			d.inodes.virt_uid[i] = 0
			d.inodes.virt_gid[i] = 0
			d.inodes.has_virt_uid[i] = false
			d.inodes.has_virt_gid[i] = false
			d.inodes.anchor_recent[i] = false
		}
	}
	d.active_inodes = 1 if (len(d.inodes) > 0 && d.inodes.used[0]) else 0
	d.active_anchor_fds = 1 if (len(d.inodes) > 0 && d.inodes.used[0] && d.inodes.host_fd[0] >= 0) else 0
	d.anchor_evict_cursor = 1
	fs_reset_indices(d)
	if !d.single_file && len(d.inodes) > 0 && d.inodes.used[0] {
		fs_dev_ino_hash_insert(d, d.inodes.dev[0], d.inodes.ino[0], 0)
	}
}

fs_destroy :: proc(d: ^FS_Device) {
	fs_close_non_root_state(d)
	if len(d.inodes) > 0 && d.inodes.used[0] && d.inodes.host_fd[0] >= 0 {
		_ = posix.close(d.inodes.host_fd[0])
		d.inodes.host_fd[0] = -1
		d.inodes.used[0] = false
	}
	d.active_inodes = 0
	d.active_handles = 0
	d.active_anchor_fds = 0
	if d.allocator.procedure != nil {
		delete(d.inodes, d.allocator)
		delete(d.handles, d.allocator)
		delete(d.node_id_hash, d.allocator)
		delete(d.dev_ino_hash, d.allocator)
		delete(d.handle_hash, d.allocator)
		delete(d.inode_free_next, d.allocator)
		delete(d.handle_free_next, d.allocator)
		delete(d.q_states, d.allocator)
	}
	d.inodes = nil
	d.handles = nil
	d.node_id_hash = nil
	d.dev_ino_hash = nil
	d.handle_hash = nil
	d.inode_free_next = nil
	d.handle_free_next = nil
	d.q_states = nil
	d.initialized = false
}

fs_active_inodes :: proc(d: ^FS_Device) -> int {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	return d.active_inodes
}

fs_active_handles :: proc(d: ^FS_Device) -> int {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	return d.active_handles
}

fs_active_anchor_fds :: proc(d: ^FS_Device) -> int {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	return d.active_anchor_fds
}

// =============================================================================
// Inode & Handle Table Operations (Flat #soa, Zero Heap Allocations)
// =============================================================================

@(private)
fs_find_inode :: proc(d: ^FS_Device, node_id: u64) -> int {
	if node_id == FUSE_ROOT_ID {
		return 0 if (len(d.inodes) > 0 && d.inodes.used[0]) else -1
	}
	if len(d.node_id_hash) == 0 || node_id == 0 {
		return -1
	}
	mask := u64(len(d.node_id_hash) - 1)
	idx := fs_hash_u64(node_id) & mask
	for {
		s := d.node_id_hash[idx]
		if s < 0 {
			return -1
		}
		if d.inodes.node_id[s] == node_id {
			return int(s)
		}
		idx = (idx + 1) & mask
	}
}

@(private)
fs_find_inode_by_dev_ino :: proc(d: ^FS_Device, dev: posix.dev_t, ino: posix.ino_t) -> int {
	if len(d.dev_ino_hash) == 0 {
		return -1
	}
	mask := u64(len(d.dev_ino_hash) - 1)
	idx := fs_hash_dev_ino(dev, ino) & mask
	for {
		s := d.dev_ino_hash[idx]
		if s < 0 {
			return -1
		}
		if d.inodes.dev[s] == dev && d.inodes.ino[s] == ino {
			return int(s)
		}
		idx = (idx + 1) & mask
	}
}

@(private)
fs_find_inode_by_parent_name :: proc(d: ^FS_Device, parent_id: u64, name: []u8) -> int {
	pslot := fs_find_inode(d, parent_id)
	if pslot < 0 || !d.inodes.is_dir[pslot] || d.inodes.host_fd[pslot] < 0 {
		return -1
	}
	cbuf: [256]u8
	cname := fs_name_to_cstr(&cbuf, name)
	st: posix.stat_t
	if posix.fstatat(d.inodes.host_fd[pslot], cname, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return -1
	}
	slot := fs_find_inode_by_dev_ino(d, st.st_dev, st.st_ino)
	if slot <= 0 {
		return -1
	}
	nlen := u16(len(name))
	if d.inodes.parent_id[slot] == parent_id && d.inodes.name_len[slot] == nlen {
		for k in 0 ..< int(nlen) {
			if d.inodes.name[slot][k] != name[k] {
				return -1
			}
		}
		return slot
	}
	return -1
}

@(private)
fs_open_inode_anchor_fd :: proc(parent_fd: posix.FD, cname: cstring, st: ^posix.stat_t) -> (posix.FD, i32) {
	if posix.S_ISDIR(st.st_mode) {
		fd := posix.openat(parent_fd, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd < 0 {
			return -1, darwin_errno_to_linux(posix.errno())
		}
		return fd, 0
	}
	// Regular files, symlinks, FIFOs: O_EVTONLY | O_SYMLINK | O_NONBLOCK never follows
	// symlinks, never blocks on FIFOs/devices, and works even on mode 0000 files while
	// supporting fstat/fchmod/futimens.
	raw_flags := transmute(posix.O_Flags)(DARWIN_O_EVTONLY | DARWIN_O_SYMLINK | DARWIN_O_CLOEXEC | DARWIN_O_NONBLOCK)
	fd := posix.openat(parent_fd, cname, raw_flags)
	if fd < 0 {
		return -1, darwin_errno_to_linux(posix.errno())
	}
	return fd, 0
}

@(private)
fs_evict_batch_size :: proc(d: ^FS_Device) -> int {
	if d.max_anchor_fds <= 4 {
		return 1
	}
	return clamp(d.max_anchor_fds / 16, 1, 32)
}

// Zero-allocation clock-hand eviction of idle, unpinned, non-directory O_EVTONLY anchor FDs.
// Preserves the inode slot, node_id, parent_id, name, dev, ino, and cached virtual UID/GID.
// Caller must hold d.table_mu and MUST close out_fds[:evicted] (preferably after unlocking).
@(private)
fs_evict_anchor_fds_locked :: proc(d: ^FS_Device, max_evict: int, out_fds: []posix.FD) -> int {
	n := len(d.inodes)
	if n <= 1 || max_evict <= 0 || len(out_fds) == 0 || d.active_anchor_fds <= 0 {
		return 0
	}
	if d.inodes.used[0] && d.inodes.host_fd[0] >= 0 && d.active_anchor_fds <= 1 {
		return 0
	}
	target := min(max_evict, len(out_fds))
	evicted := 0
	cursor := d.anchor_evict_cursor
	if cursor < 1 || cursor >= n {
		cursor = 1
	}
	total_slots := n - 1
	saw_recent := false
	for step in 0 ..< total_slots * 2 {
		if step == total_slots && !saw_recent {
			break
		}
		slot := cursor
		cursor += 1
		if cursor >= n {
			cursor = 1
		}
		if !d.inodes.used[slot] || d.inodes.is_dir[slot] || d.inodes.pin[slot] != 0 || d.inodes.host_fd[slot] < 0 {
			continue
		}
		if d.inodes.anchor_recent[slot] {
			d.inodes.anchor_recent[slot] = false
			saw_recent = true
			continue
		}
		fd := d.inodes.host_fd[slot]
		d.inodes.host_fd[slot] = -1
		if d.active_anchor_fds > 0 {
			d.active_anchor_fds -= 1
		}
		out_fds[evicted] = fd
		evicted += 1
		if evicted >= target {
			break
		}
	}
	d.anchor_evict_cursor = cursor
	return evicted
}

@(private)
fs_evict_and_close_anchors :: proc(d: ^FS_Device, batch: int = 32) -> int {
	evict_fds: [32]posix.FD
	sync.mutex_lock(&d.table_mu)
	n := fs_evict_anchor_fds_locked(d, min(batch, len(evict_fds)), evict_fds[:])
	sync.mutex_unlock(&d.table_mu)
	for i in 0 ..< n {
		_ = posix.close(evict_fds[i])
	}
	return n
}

@(private)
fs_evict_and_close_anchors_locked :: proc(d: ^FS_Device, batch: int = 32) -> int {
	evict_fds: [32]posix.FD
	n := fs_evict_anchor_fds_locked(d, min(batch, len(evict_fds)), evict_fds[:])
	for i in 0 ..< n {
		_ = posix.close(evict_fds[i])
	}
	return n
}

// Registers or increments an inode for validated child `name` under `parent_slot`.
@(private)
fs_lookup_child :: proc(
	d: ^FS_Device,
	parent_slot: int,
	name: []u8,
	bump_ref: bool = true,
) -> (slot: int, st: posix.stat_t, err: i32) {
	if !fs_validate_name(name) {
		return -1, {}, LINUX_EINVAL
	}
	parent_fd := d.inodes.host_fd[parent_slot]
	parent_id := d.inodes.node_id[parent_slot]

	cbuf: [256]u8
	cname := fs_name_to_cstr(&cbuf, name)
	if posix.fstatat(parent_fd, cname, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return -1, {}, darwin_errno_to_linux(posix.errno())
	}

	existing := fs_find_inode_by_dev_ino(d, st.st_dev, st.st_ino)
	if existing >= 0 {
		if bump_ref {
			d.inodes.refcount[existing] += 1
		}
		if existing != 0 {
			d.inodes.parent_id[existing] = parent_id
			d.inodes.name_len[existing] = u16(len(name))
			copy(d.inodes.name[existing][:len(name)], name)
			d.inodes.name[existing][len(name)] = 0
			if d.inodes.host_fd[existing] >= 0 && !d.inodes.is_dir[existing] {
				d.inodes.anchor_recent[existing] = true
			}
		}
		return existing, st, 0
	}

	if d.inode_free_head < 0 {
		if !fs_grow_inodes(d) {
			return -1, {}, LINUX_ENOMEM
		}
	}
	free_slot := int(d.inode_free_head)
	d.inode_free_head = d.inode_free_next[free_slot]

	// In cache_mode, skip O_EVTONLY anchor FDs for regular files/symlinks: eliminates
	// tens of thousands of openat/close syscalls on large package caches (e.g. uv/npm).
	fd := posix.FD(-1)
	if !d.cache_mode || posix.S_ISDIR(st.st_mode) {
		if d.max_anchor_fds > 0 {
			for d.active_anchor_fds >= d.max_anchor_fds {
				want := max(fs_evict_batch_size(d), (d.active_anchor_fds - d.max_anchor_fds) + 1)
				if fs_evict_and_close_anchors_locked(d, want) == 0 {
					break
				}
			}
			if d.active_anchor_fds >= d.max_anchor_fds {
				d.inode_free_next[free_slot] = d.inode_free_head
				d.inode_free_head = i32(free_slot)
				return -1, {}, LINUX_ENFILE
			}
		}
		ferr: i32
		fd, ferr = fs_open_inode_anchor_fd(parent_fd, cname, &st)
		if (ferr == LINUX_EMFILE || ferr == LINUX_ENFILE) && fs_evict_and_close_anchors_locked(d, 32) > 0 {
			fd, ferr = fs_open_inode_anchor_fd(parent_fd, cname, &st)
		}
		if ferr != 0 {
			d.inode_free_next[free_slot] = d.inode_free_head
			d.inode_free_head = i32(free_slot)
			return -1, {}, ferr
		}
		d.active_anchor_fds += 1
	}

	nid := d.next_node_id
	d.next_node_id += 1
	d.inodes.node_id[free_slot] = nid
	d.inodes.parent_id[free_slot] = parent_id
	d.inodes.refcount[free_slot] = 1 if bump_ref else 0
	d.inodes.pin[free_slot] = 0
	d.inodes.dev[free_slot] = st.st_dev
	d.inodes.ino[free_slot] = st.st_ino
	d.inodes.host_fd[free_slot] = fd
	d.inodes.virt_uid[free_slot] = 0
	d.inodes.virt_gid[free_slot] = 0
	d.inodes.has_virt_uid[free_slot] = false
	d.inodes.has_virt_gid[free_slot] = false
	d.inodes.is_dir[free_slot] = posix.S_ISDIR(st.st_mode)
	d.inodes.is_symlink[free_slot] = posix.S_ISLNK(st.st_mode)
	d.inodes.anchor_recent[free_slot] = fd >= 0 && !posix.S_ISDIR(st.st_mode)
	d.inodes.used[free_slot] = true
	d.inodes.name_len[free_slot] = u16(len(name))
	copy(d.inodes.name[free_slot][:len(name)], name)
	d.inodes.name[free_slot][len(name)] = 0
	fs_load_virt_ugid(d, free_slot, fd)
	d.active_inodes += 1
	fs_node_hash_insert(d, nid, free_slot)
	fs_dev_ino_hash_insert(d, st.st_dev, st.st_ino, free_slot)
	return free_slot, st, 0
}

@(private)
fs_register_child_and_encode :: proc(
	d: ^FS_Device,
	parent_id: u64,
	parent_fd: posix.FD,
	name: []u8,
	st: ^posix.stat_t,
	bump_ref: bool,
	entry_out: []u8,
) -> i32 {
	need_anchor := !d.cache_mode || posix.S_ISDIR(st.st_mode)

	// Fast path: already tracked by (dev, ino).
	sync.mutex_lock(&d.table_mu)
	existing := fs_find_inode_by_dev_ino(d, st.st_dev, st.st_ino)
	if existing >= 0 {
		if bump_ref {
			d.inodes.refcount[existing] += 1
		}
		if existing != 0 {
			d.inodes.parent_id[existing] = parent_id
			d.inodes.name_len[existing] = u16(len(name))
			copy(d.inodes.name[existing][:len(name)], name)
			d.inodes.name[existing][len(name)] = 0
			if d.inodes.host_fd[existing] >= 0 && !d.inodes.is_dir[existing] {
				d.inodes.anchor_recent[existing] = true
			}
		}
		if len(entry_out) >= FUSE_ENTRY_OUT_SIZE {
			fs_encode_entry_out(d, entry_out[:FUSE_ENTRY_OUT_SIZE], existing, st)
		}
		sync.mutex_unlock(&d.table_mu)
		return 0
	}

	fd := posix.FD(-1)
	post_evict_fds: [32]posix.FD
	post_evict_n := 0
	if need_anchor {
		for d.max_anchor_fds > 0 && d.active_anchor_fds >= d.max_anchor_fds {
			evict_fds: [32]posix.FD
			want := max(fs_evict_batch_size(d), (d.active_anchor_fds - d.max_anchor_fds) + 1)
			n_evict := fs_evict_anchor_fds_locked(d, min(want, len(evict_fds)), evict_fds[:])
			if n_evict == 0 {
				sync.mutex_unlock(&d.table_mu)
				return LINUX_ENFILE
			}
			sync.mutex_unlock(&d.table_mu)
			for i in 0 ..< n_evict {
				_ = posix.close(evict_fds[i])
			}
			sync.mutex_lock(&d.table_mu)
		}
		// Release table_mu while opening directory/non-cache anchor FD, then re-lock
		// and double-check against concurrent lookup races.
		sync.mutex_unlock(&d.table_mu)

		cbuf: [256]u8
		cname := fs_name_to_cstr(&cbuf, name)
		ferr: i32
		fd, ferr = fs_open_inode_anchor_fd(parent_fd, cname, st)
		if (ferr == LINUX_EMFILE || ferr == LINUX_ENFILE) && fs_evict_and_close_anchors(d, 32) > 0 {
			fd, ferr = fs_open_inode_anchor_fd(parent_fd, cname, st)
		}
		if ferr != 0 {
			return ferr
		}

		sync.mutex_lock(&d.table_mu)
		if existing2 := fs_find_inode_by_dev_ino(d, st.st_dev, st.st_ino); existing2 >= 0 {
			if bump_ref {
				d.inodes.refcount[existing2] += 1
			}
			if existing2 != 0 {
				d.inodes.parent_id[existing2] = parent_id
				d.inodes.name_len[existing2] = u16(len(name))
				copy(d.inodes.name[existing2][:len(name)], name)
				d.inodes.name[existing2][len(name)] = 0
				if d.inodes.host_fd[existing2] >= 0 && !d.inodes.is_dir[existing2] {
					d.inodes.anchor_recent[existing2] = true
				}
			}
			if len(entry_out) >= FUSE_ENTRY_OUT_SIZE {
				fs_encode_entry_out(d, entry_out[:FUSE_ENTRY_OUT_SIZE], existing2, st)
			}
			sync.mutex_unlock(&d.table_mu)
			if fd >= 0 {
				_ = posix.close(fd)
			}
			return 0
		}
		for d.max_anchor_fds > 0 && d.active_anchor_fds >= d.max_anchor_fds {
			want := max(fs_evict_batch_size(d), (d.active_anchor_fds - d.max_anchor_fds) + 1)
			n_evict := fs_evict_anchor_fds_locked(d, min(want, len(post_evict_fds)), post_evict_fds[:])
			if n_evict == 0 {
				sync.mutex_unlock(&d.table_mu)
				if fd >= 0 {
					_ = posix.close(fd)
				}
				return LINUX_ENFILE
			}
			if d.active_anchor_fds < d.max_anchor_fds {
				post_evict_n = n_evict
				break
			}
			sync.mutex_unlock(&d.table_mu)
			for i in 0 ..< n_evict {
				_ = posix.close(post_evict_fds[i])
			}
			sync.mutex_lock(&d.table_mu)
			if existing3 := fs_find_inode_by_dev_ino(d, st.st_dev, st.st_ino); existing3 >= 0 {
				if bump_ref {
					d.inodes.refcount[existing3] += 1
				}
				if existing3 != 0 {
					d.inodes.parent_id[existing3] = parent_id
					d.inodes.name_len[existing3] = u16(len(name))
					copy(d.inodes.name[existing3][:len(name)], name)
					d.inodes.name[existing3][len(name)] = 0
					if d.inodes.host_fd[existing3] >= 0 && !d.inodes.is_dir[existing3] {
						d.inodes.anchor_recent[existing3] = true
					}
				}
				if len(entry_out) >= FUSE_ENTRY_OUT_SIZE {
					fs_encode_entry_out(d, entry_out[:FUSE_ENTRY_OUT_SIZE], existing3, st)
				}
				sync.mutex_unlock(&d.table_mu)
				if fd >= 0 {
					_ = posix.close(fd)
				}
				return 0
			}
		}
	}
	if d.inode_free_head < 0 {
		if !fs_grow_inodes(d) {
			sync.mutex_unlock(&d.table_mu)
			for i in 0 ..< post_evict_n { _ = posix.close(post_evict_fds[i]) }
			if fd >= 0 {
				_ = posix.close(fd)
			}
			return LINUX_ENOMEM
		}
	}
	free_slot := int(d.inode_free_head)
	d.inode_free_head = d.inode_free_next[free_slot]

	nid := d.next_node_id
	d.next_node_id += 1
	d.inodes.node_id[free_slot] = nid
	d.inodes.parent_id[free_slot] = parent_id
	d.inodes.refcount[free_slot] = 1 if bump_ref else 0
	d.inodes.pin[free_slot] = 0
	d.inodes.dev[free_slot] = st.st_dev
	d.inodes.ino[free_slot] = st.st_ino
	d.inodes.host_fd[free_slot] = fd
	d.inodes.virt_uid[free_slot] = 0
	d.inodes.virt_gid[free_slot] = 0
	d.inodes.has_virt_uid[free_slot] = false
	d.inodes.has_virt_gid[free_slot] = false
	d.inodes.is_dir[free_slot] = posix.S_ISDIR(st.st_mode)
	d.inodes.is_symlink[free_slot] = posix.S_ISLNK(st.st_mode)
	d.inodes.anchor_recent[free_slot] = fd >= 0 && !posix.S_ISDIR(st.st_mode)
	d.inodes.used[free_slot] = true
	d.inodes.name_len[free_slot] = u16(len(name))
	copy(d.inodes.name[free_slot][:len(name)], name)
	d.inodes.name[free_slot][len(name)] = 0
	fs_load_virt_ugid(d, free_slot, fd)
	d.active_inodes += 1
	if fd >= 0 {
		d.active_anchor_fds += 1
	}
	fs_node_hash_insert(d, nid, free_slot)
	fs_dev_ino_hash_insert(d, st.st_dev, st.st_ino, free_slot)
	if len(entry_out) >= FUSE_ENTRY_OUT_SIZE {
		fs_encode_entry_out(d, entry_out[:FUSE_ENTRY_OUT_SIZE], free_slot, st)
	}
	sync.mutex_unlock(&d.table_mu)
	for i in 0 ..< post_evict_n {
		_ = posix.close(post_evict_fds[i])
	}
	return 0
}

@(private)
fs_free_inode_slot_locked :: proc(d: ^FS_Device, slot: int) -> posix.FD {
	fs_node_hash_remove(d, d.inodes.node_id[slot])
	fs_dev_ino_hash_remove(d, d.inodes.dev[slot], d.inodes.ino[slot])
	fd := d.inodes.host_fd[slot]
	if fd >= 0 && d.active_anchor_fds > 0 {
		d.active_anchor_fds -= 1
	}
	d.inodes.host_fd[slot] = -1
	d.inodes.used[slot] = false
	d.inodes.node_id[slot] = 0
	d.inodes.dev[slot] = 0
	d.inodes.ino[slot] = 0
	d.inodes.pin[slot] = 0
	d.inodes.virt_uid[slot] = 0
	d.inodes.virt_gid[slot] = 0
	d.inodes.has_virt_uid[slot] = false
	d.inodes.has_virt_gid[slot] = false
	d.inodes.anchor_recent[slot] = false
	d.inode_free_next[slot] = d.inode_free_head
	d.inode_free_head = i32(slot)
	d.active_inodes -= 1
	return fd
}

@(private)
fs_forget_inode_locked :: proc(d: ^FS_Device, node_id: u64, nlookup: u64) -> posix.FD {
	if node_id <= FUSE_ROOT_ID {
		return -1
	}
	slot := fs_find_inode(d, node_id)
	if slot <= 0 {
		return -1
	}
	if nlookup >= d.inodes.refcount[slot] {
		d.inodes.refcount[slot] = 0
	} else {
		d.inodes.refcount[slot] -= nlookup
	}
	if d.inodes.refcount[slot] == 0 && d.inodes.pin[slot] == 0 {
		return fs_free_inode_slot_locked(d, slot)
	}
	return -1
}

@(private)
fs_unpin_inode_locked :: proc(d: ^FS_Device, node_id: u64) -> posix.FD {
	slot := fs_find_inode(d, node_id)
	if slot >= 0 {
		if d.inodes.pin[slot] > 0 {
			d.inodes.pin[slot] -= 1
		}
		if slot > 0 && d.inodes.refcount[slot] == 0 && d.inodes.pin[slot] == 0 {
			return fs_free_inode_slot_locked(d, slot)
		}
	}
	return -1
}

@(private)
fs_unpin_inode_by_id :: proc(d: ^FS_Device, node_id: u64) {
	sync.mutex_lock(&d.table_mu)
	close_fd := fs_unpin_inode_locked(d, node_id)
	sync.mutex_unlock(&d.table_mu)
	if close_fd >= 0 {
		_ = posix.close(close_fd)
	}
}

// Registers an already-stat'd child under `parent_id` (caller holds a pin on parent_id and
// supplies `parent_fd`), opening any required anchor FD outside `d.table_mu` and encoding
// FUSE_ENTRY_OUT directly into `entry_out` while holding `d.table_mu`.
@(private)
fs_forget_inode :: proc(d: ^FS_Device, node_id: u64, nlookup: u64) {
	fd := fs_forget_inode_locked(d, node_id, nlookup)
	if fd >= 0 {
		_ = posix.close(fd)
	}
}

@(private)
fs_grow_inodes :: proc(d: ^FS_Device) -> bool {
	old_cap := len(d.inodes)
	if old_cap <= 0 || old_cap >= MAX_FS_INODES_HARD || d.allocator.procedure == nil {
		return false
	}
	new_cap := min(old_cap * 2, MAX_FS_INODES_HARD)
	new_hash_cap := fs_next_pow2(new_cap * 2)

	new_inodes := make(#soa[]FS_Inode, new_cap, d.allocator)
	new_free_next := make([]i32, new_cap, d.allocator)
	new_node_hash := make([]i32, new_hash_cap, d.allocator)
	new_dev_hash := make([]i32, new_hash_cap, d.allocator)

	for i in 0 ..< old_cap {
		new_inodes[i] = d.inodes[i]
	}
	for i in old_cap ..< new_cap {
		new_inodes.host_fd[i] = -1
	}
	for i in 0 ..< new_hash_cap {
		new_node_hash[i] = -1
		new_dev_hash[i] = -1
	}

	delete(d.inodes, d.allocator)
	delete(d.inode_free_next, d.allocator)
	delete(d.node_id_hash, d.allocator)
	delete(d.dev_ino_hash, d.allocator)

	d.inodes = new_inodes
	d.inode_free_next = new_free_next
	d.node_id_hash = new_node_hash
	d.dev_ino_hash = new_dev_hash

	for i in 0 ..< old_cap {
		if d.inodes.used[i] {
			if i > 0 {
				fs_node_hash_insert(d, d.inodes.node_id[i], i)
			}
			if !d.single_file || i > 0 {
				fs_dev_ino_hash_insert(d, d.inodes.dev[i], d.inodes.ino[i], i)
			}
		}
	}

	for i in old_cap ..< new_cap - 1 {
		d.inode_free_next[i] = i32(i + 1)
	}
	d.inode_free_next[new_cap - 1] = d.inode_free_head
	d.inode_free_head = i32(old_cap)
	return true
}

@(private)
fs_load_virt_ugid :: proc(d: ^FS_Device, slot: int, fd: posix.FD) {
	if d.cache_mode || fd < 0 || d.inodes.is_symlink[slot] {
		return
	}
	buf: [8]u8
	n := fs_fgetxattr(fd, FS_UGID_XATTR_NAME, &buf[0], len(buf), 0, 0)
	if n == 8 {
		uid, _ := endian.get_u32(buf[0:4], .Little)
		gid, _ := endian.get_u32(buf[4:8], .Little)
		d.inodes.virt_uid[slot] = uid
		d.inodes.virt_gid[slot] = gid
		d.inodes.has_virt_uid[slot] = true
		d.inodes.has_virt_gid[slot] = true
	}
}

@(private)
fs_save_virt_ugid :: proc(d: ^FS_Device, slot: int, fd: posix.FD) {
	if d.read_only || d.cache_mode || fd < 0 || d.inodes.is_symlink[slot] {
		return
	}
	buf: [8]u8
	endian.put_u32(buf[0:4], .Little, d.inodes.virt_uid[slot])
	endian.put_u32(buf[4:8], .Little, d.inodes.virt_gid[slot])
	_ = fs_fsetxattr(fd, FS_UGID_XATTR_NAME, &buf[0], len(buf), 0, 0)
}

@(private)
fs_set_created_ugid :: proc(d: ^FS_Device, slot: int, req_uid, req_gid: u32, fallback_fd: posix.FD = -1) {
	if req_uid == 0 && req_gid == 0 {
		return
	}
	d.inodes.virt_uid[slot] = req_uid
	d.inodes.virt_gid[slot] = req_gid
	d.inodes.has_virt_uid[slot] = true
	d.inodes.has_virt_gid[slot] = true
	fd := d.inodes.host_fd[slot]
	if fd < 0 {
		fd = fallback_fd
	}
	fs_save_virt_ugid(d, slot, fd)
}

@(private)
fs_effective_ugid :: proc(d: ^FS_Device, slot: int, st: ^posix.stat_t) -> (uid: u32, gid: u32) {
	if slot >= 0 && slot < len(d.inodes) && d.inodes.has_virt_uid[slot] {
		uid = d.inodes.virt_uid[slot]
	} else if u32(st.st_uid) == d.host_uid {
		uid = 0
	} else {
		uid = u32(st.st_uid)
	}
	if slot >= 0 && slot < len(d.inodes) && d.inodes.has_virt_gid[slot] {
		gid = d.inodes.virt_gid[slot]
	} else if u32(st.st_gid) == d.host_gid {
		gid = 0
	} else {
		gid = u32(st.st_gid)
	}
	return uid, gid
}

@(private)
fs_grow_handles :: proc(d: ^FS_Device) -> bool {
	old_cap := len(d.handles)
	hard := d.max_handles_hard if d.max_handles_hard > 0 else MAX_FS_HANDLES_HARD
	if old_cap <= 0 || old_cap >= hard || d.allocator.procedure == nil {
		return false
	}
	new_cap := min(old_cap * 2, hard)
	new_hash_cap := fs_next_pow2(new_cap * 2)

	new_handles := make(#soa[]FS_Handle, new_cap, d.allocator)
	new_free_next := make([]i32, new_cap, d.allocator)
	new_handle_hash := make([]i32, new_hash_cap, d.allocator)

	for i in 0 ..< old_cap {
		new_handles[i] = d.handles[i]
	}
	for i in old_cap ..< new_cap {
		new_handles.host_fd[i] = -1
	}
	for i in 0 ..< new_hash_cap {
		new_handle_hash[i] = -1
	}

	delete(d.handles, d.allocator)
	delete(d.handle_free_next, d.allocator)
	delete(d.handle_hash, d.allocator)

	d.handles = new_handles
	d.handle_free_next = new_free_next
	d.handle_hash = new_handle_hash

	for i in 0 ..< old_cap {
		if d.handles.used[i] && !d.handles.closing[i] {
			fs_handle_hash_insert(d, d.handles.fh[i], i)
		}
	}

	for i in old_cap ..< new_cap - 1 {
		d.handle_free_next[i] = i32(i + 1)
	}
	d.handle_free_next[new_cap - 1] = d.handle_free_head
	d.handle_free_head = i32(old_cap)
	return true
}

@(private)
fs_alloc_handle :: proc(d: ^FS_Device, node_id: u64, fd: posix.FD, dir_stream: posix.DIR, is_dir: bool) -> (fh: u64, ok: bool) {
	if d.handle_free_head < 0 {
		if !fs_grow_handles(d) {
			return 0, false
		}
	}
	i := int(d.handle_free_head)
	d.handle_free_head = d.handle_free_next[i]
	fh = d.next_fh
	d.next_fh += 1
	d.handles.fh[i] = fh
	d.handles.node_id[i] = node_id
	d.handles.host_fd[i] = fd
	d.handles.dir_stream[i] = dir_stream
	d.handles.dir_pos[i] = 0
	d.handles.in_flight[i] = 0
	d.handles.is_dir[i] = is_dir
	d.handles.used[i] = true
	d.handles.closing[i] = false
	d.handles.has_pending[i] = false
	d.active_handles += 1
	fs_handle_hash_insert(d, fh, i)
	return fh, true
}

@(private)
fs_find_handle :: proc(d: ^FS_Device, fh: u64) -> int {
	if fh == 0 || len(d.handle_hash) == 0 {
		return -1
	}
	mask := u64(len(d.handle_hash) - 1)
	idx := fs_hash_u64(fh) & mask
	for {
		s := d.handle_hash[idx]
		if s < 0 {
			return -1
		}
		if d.handles.fh[s] == fh {
			return int(s)
		}
		idx = (idx + 1) & mask
	}
}

@(private)
fs_free_handle_slot_locked :: proc(d: ^FS_Device, slot: int) -> (close_fd: posix.FD, close_dir: posix.DIR) {
	close_fd = -1
	close_dir = nil
	if d.handles.is_dir[slot] && d.handles.dir_stream[slot] != nil {
		close_dir = d.handles.dir_stream[slot]
		d.handles.dir_stream[slot] = nil
		d.handles.host_fd[slot] = -1
	} else if d.handles.host_fd[slot] >= 0 {
		close_fd = d.handles.host_fd[slot]
		d.handles.host_fd[slot] = -1
	}
	d.handles.used[slot] = false
	d.handles.fh[slot] = 0
	d.handles.in_flight[slot] = 0
	d.handles.closing[slot] = false
	d.handles.has_pending[slot] = false
	d.handle_free_next[slot] = d.handle_free_head
	d.handle_free_head = i32(slot)
	d.active_handles -= 1
	return close_fd, close_dir
}

@(private)
fs_pin_handle :: proc(d: ^FS_Device, fh: u64, want_dir: bool) -> (hslot: int, fd: posix.FD, dirp: posix.DIR, ok: bool) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	s := fs_find_handle(d, fh)
	if s < 0 || d.handles.closing[s] || d.handles.is_dir[s] != want_dir {
		return -1, -1, nil, false
	}
	if !want_dir && d.handles.host_fd[s] < 0 {
		return -1, -1, nil, false
	}
	if want_dir && !d.single_file && d.handles.dir_stream[s] == nil {
		return -1, -1, nil, false
	}
	d.handles.in_flight[s] += 1
	return s, d.handles.host_fd[s], d.handles.dir_stream[s], true
}

@(private)
fs_pin_any_handle_for_node_locked :: proc(d: ^FS_Device, node_id: u64, want_dir: bool) -> (hslot: int, fd: posix.FD) {
	for hi in 0 ..< len(d.handles) {
		if d.handles.used[hi] && !d.handles.closing[hi] && d.handles.node_id[hi] == node_id && d.handles.is_dir[hi] == want_dir && d.handles.host_fd[hi] >= 0 {
			d.handles.in_flight[hi] += 1
			return hi, d.handles.host_fd[hi]
		}
	}
	return -1, -1
}

@(private)
fs_unpin_handle_locked :: proc(d: ^FS_Device, hslot: int) -> (close_fd: posix.FD, close_dir: posix.DIR) {
	close_fd = -1
	close_dir = nil
	if hslot >= 0 && hslot < len(d.handles) && d.handles.used[hslot] {
		if d.handles.in_flight[hslot] > 0 {
			d.handles.in_flight[hslot] -= 1
		}
		if d.handles.closing[hslot] && d.handles.in_flight[hslot] == 0 {
			return fs_free_handle_slot_locked(d, hslot)
		}
	}
	return close_fd, close_dir
}

@(private)
fs_unpin_handle :: proc(d: ^FS_Device, hslot: int) {
	sync.mutex_lock(&d.table_mu)
	close_fd, close_dir := fs_unpin_handle_locked(d, hslot)
	sync.mutex_unlock(&d.table_mu)
	if close_dir != nil {
		_ = posix.closedir(close_dir)
	} else if close_fd >= 0 {
		_ = posix.close(close_fd)
	}
}

@(private)
fs_release_handle :: proc(d: ^FS_Device, fh: u64) {
	close_fd := posix.FD(-1)
	close_dir: posix.DIR = nil
	sync.mutex_lock(&d.table_mu)
	slot := fs_find_handle(d, fh)
	if slot >= 0 {
		fs_handle_hash_remove(d, fh)
		if d.handles.in_flight[slot] > 0 {
			d.handles.closing[slot] = true
		} else {
			close_fd, close_dir = fs_free_handle_slot_locked(d, slot)
		}
	}
	sync.mutex_unlock(&d.table_mu)
	if close_dir != nil {
		_ = posix.closedir(close_dir)
	} else if close_fd >= 0 {
		_ = posix.close(close_fd)
	}
}

// =============================================================================
// FUSE Wire Encoding Helpers
// =============================================================================

@(private)
fs_encode_attr :: proc(dst: []u8, node_id: u64, st: ^posix.stat_t, uid, gid: u32) {
	for i in 0 ..< FUSE_ATTR_SIZE {
		dst[i] = 0
	}
	endian.put_u64(dst[0:8], .Little, u64(st.st_ino) if st.st_ino != 0 else node_id)
	endian.put_u64(dst[8:16], .Little, u64(max(st.st_size, 0)))
	endian.put_u64(dst[16:24], .Little, u64(max(st.st_blocks, 0)))
	endian.put_u64(dst[24:32], .Little, u64(max(st.st_atim.tv_sec, 0)))
	endian.put_u64(dst[32:40], .Little, u64(max(st.st_mtim.tv_sec, 0)))
	endian.put_u64(dst[40:48], .Little, u64(max(st.st_ctim.tv_sec, 0)))
	endian.put_u32(dst[48:52], .Little, u32(max(st.st_atim.tv_nsec, 0)))
	endian.put_u32(dst[52:56], .Little, u32(max(st.st_mtim.tv_nsec, 0)))
	endian.put_u32(dst[56:60], .Little, u32(max(st.st_ctim.tv_nsec, 0)))
	endian.put_u32(dst[60:64], .Little, u32(transmute(u16)st.st_mode))
	endian.put_u32(dst[64:68], .Little, u32(st.st_nlink))
	endian.put_u32(dst[68:72], .Little, uid)
	endian.put_u32(dst[72:76], .Little, gid)
	endian.put_u32(dst[76:80], .Little, u32(st.st_rdev))
	blksize := u32(st.st_blksize) if st.st_blksize > 0 else u32(4096)
	endian.put_u32(dst[80:84], .Little, blksize)
	endian.put_u32(dst[84:88], .Little, 0)
}

@(private)
fs_encode_entry_out :: proc(d: ^FS_Device, dst: []u8, slot: int, st: ^posix.stat_t) {
	node_id := d.inodes.node_id[slot]
	uid, gid := fs_effective_ugid(d, slot, st)
	for i in 0 ..< 40 {
		dst[i] = 0
	}
	ttl := u64(60) if d.cache_mode else u64(1)
	endian.put_u64(dst[0:8], .Little, node_id)
	endian.put_u64(dst[8:16], .Little, 0)   // generation
	endian.put_u64(dst[16:24], .Little, ttl) // entry_valid
	endian.put_u64(dst[24:32], .Little, ttl) // attr_valid
	fs_encode_attr(dst[40:128], node_id, st, uid, gid)
}

@(private)
fs_encode_attr_out :: proc(d: ^FS_Device, dst: []u8, slot: int, node_id: u64, st: ^posix.stat_t) {
	uid, gid := fs_effective_ugid(d, slot, st)
	for i in 0 ..< 16 {
		dst[i] = 0
	}
	ttl := u64(60) if d.cache_mode else u64(1)
	endian.put_u64(dst[0:8], .Little, ttl) // attr_valid
	fs_encode_attr(dst[16:104], node_id, st, uid, gid)
}

@(private)
fs_encode_open_out :: proc(dst: []u8, fh: u64, open_flags: u32 = 0) {
	endian.put_u64(dst[0:8], .Little, fh)
	endian.put_u32(dst[8:12], .Little, open_flags)
	endian.put_u32(dst[12:16], .Little, 0)
}

// =============================================================================
// Descriptor Chain Scatter-Gather Helpers (Strict Overflow-Safe GPA Bounds)
// =============================================================================

@(private)
fs_chain_read_bytes :: proc(q: ^Queue, gmem: Guest_Mem, skip: int, dst: []u8) -> (copied: int, ok: bool) {
	pos := 0
	rem_skip := skip
	for i in u16(0) ..< q.chain.count {
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0 {
			continue
		}
		seg_len := int(q.chain.lens[i])
		if seg_len == 0 {
			continue
		}
		if rem_skip >= seg_len {
			rem_skip -= seg_len
			continue
		}
		seg, sok := gpa_to_slice(gmem, q.chain.addrs[i], u64(seg_len))
		if !sok {
			return 0, false
		}
		avail := seg[rem_skip:]
		rem_skip = 0
		n := min(len(avail), len(dst) - pos)
		if n > 0 {
			copy(dst[pos : pos + n], avail[:n])
			pos += n
		}
		if pos >= len(dst) {
			break
		}
	}
	return pos, true
}

@(private)
fs_chain_total_readable :: proc(q: ^Queue) -> int {
	total := 0
	for i in u16(0) ..< q.chain.count {
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) == 0 {
			total += int(q.chain.lens[i])
		}
	}
	return total
}

@(private)
fs_chain_total_writable :: proc(q: ^Queue) -> int {
	total := 0
	for i in u16(0) ..< q.chain.count {
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0 {
			total += int(q.chain.lens[i])
		}
	}
	return total
}

@(private)
fs_chain_write_bytes :: proc(q: ^Queue, gmem: Guest_Mem, skip: int, src: []u8) -> (written: int, ok: bool) {
	pos := 0
	rem_skip := skip
	for i in u16(0) ..< q.chain.count {
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) == 0 {
			continue
		}
		seg_len := int(q.chain.lens[i])
		if seg_len == 0 {
			continue
		}
		if rem_skip >= seg_len {
			rem_skip -= seg_len
			continue
		}
		seg, sok := gpa_to_slice(gmem, q.chain.addrs[i], u64(seg_len))
		if !sok {
			return 0, false
		}
		avail := seg[rem_skip:]
		rem_skip = 0
		n := min(len(avail), len(src) - pos)
		if n > 0 {
			copy(avail[:n], src[pos : pos + n])
			pos += n
		}
		if pos >= len(src) {
			break
		}
	}
	return pos, pos == len(src)
}

@(private)
fs_write_reply :: proc(q: ^Queue, gmem: Guest_Mem, unique: u64, err_linux: i32, body: []u8) -> (used_len: u32, ok: bool) {
	total := u32(FUSE_OUT_HEADER_SIZE + len(body))
	hdr: [FUSE_OUT_HEADER_SIZE]u8
	endian.put_u32(hdr[0:4], .Little, total)
	endian.put_i32(hdr[4:8], .Little, err_linux)
	endian.put_u64(hdr[8:16], .Little, unique)

	_, hok := fs_chain_write_bytes(q, gmem, 0, hdr[:])
	if !hok {
		return 0, false
	}
	if len(body) > 0 {
		_, bok := fs_chain_write_bytes(q, gmem, FUSE_OUT_HEADER_SIZE, body)
		if !bok {
			return 0, false
		}
	}
	return total, true
}

// =============================================================================
// FUSE Request Handlers
// =============================================================================

@(private)
fs_handle_init :: proc(d: ^FS_Device, qs: ^FS_Queue_State, body: []u8) -> (resp_len: int, err: i32) {
	if len(body) < 16 {
		return 0, -LINUX_EINVAL
	}
	major, _ := endian.get_u32(body[0:4], .Little)
	minor, _ := endian.get_u32(body[4:8], .Little)
	max_readahead, _ := endian.get_u32(body[8:12], .Little)
	in_flags, _ := endian.get_u32(body[12:16], .Little)

	if major != FUSE_KERNEL_VERSION {
		// Reply with our supported major so kernel can renegotiate.
		out := qs.resp_buf[:FUSE_INIT_OUT_SIZE]
		for i in 0 ..< len(out) { out[i] = 0 }
		endian.put_u32(out[0:4], .Little, FUSE_KERNEL_VERSION)
		endian.put_u32(out[4:8], .Little, FUSE_KERNEL_MINOR_VERSION)
		return FUSE_INIT_OUT_SIZE, 0
	}

	supported_flags := FUSE_ASYNC_READ |
		FUSE_ATOMIC_O_TRUNC |
		FUSE_BIG_WRITES |
		FUSE_DO_READDIRPLUS |
		FUSE_READDIRPLUS_AUTO |
		FUSE_PARALLEL_DIROPS |
		FUSE_MAX_PAGES |
		FUSE_CACHE_SYMLINKS
	if d.cache_mode && !d.read_only {
		supported_flags |= FUSE_WRITEBACK_CACHE
	}
	out_flags := in_flags & supported_flags
	neg_minor := min(minor, FUSE_KERNEL_MINOR_VERSION)
	ra := min(max_readahead, u32(1024 * 1024))

	out := qs.resp_buf[:FUSE_INIT_OUT_SIZE]
	for i in 0 ..< len(out) {
		out[i] = 0
	}
	endian.put_u32(out[0:4], .Little, FUSE_KERNEL_VERSION)
	endian.put_u32(out[4:8], .Little, neg_minor)
	endian.put_u32(out[8:12], .Little, ra)
	endian.put_u32(out[12:16], .Little, out_flags)
	endian.put_u16(out[16:18], .Little, 128)         // max_background
	endian.put_u16(out[18:20], .Little, 96)          // congestion_threshold
	endian.put_u32(out[20:24], .Little, FS_MAX_WRITE) // max_write
	endian.put_u32(out[24:28], .Little, 1)           // time_gran (1ns)
	endian.put_u16(out[28:30], .Little, FS_MAX_PAGES) // max_pages
	endian.put_u16(out[30:32], .Little, 0)           // map_alignment
	sync.atomic_store(&d.initialized, true)
	return FUSE_INIT_OUT_SIZE, 0
}

@(private)
fs_single_file_root_stat :: proc(d: ^FS_Device) -> posix.stat_t {
	st: posix.stat_t
	if len(d.inodes) > 0 && d.inodes.host_fd[0] >= 0 {
		_ = posix.fstat(d.inodes.host_fd[0], &st)
	}
	st.st_ino = posix.ino_t(FUSE_ROOT_ID)
	st.st_mode = transmute(posix.mode_t)u16(0o040555)
	st.st_nlink = 2
	st.st_size = 0
	st.st_blocks = 0
	return st
}

@(private)
fs_bytes_eq_str :: proc(a: []u8, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private)
fs_handle_lookup :: proc(d: ^FS_Device, qs: ^FS_Queue_State, parent_id: u64, body: []u8) -> (resp_len: int, err: i32) {
	name, _, ok := fs_parse_nul_str(body)
	if !ok || !fs_validate_name(name) {
		return 0, -LINUX_EINVAL
	}
	if d.single_file {
		sync.mutex_lock(&d.table_mu)
		defer sync.mutex_unlock(&d.table_mu)
		if parent_id != FUSE_ROOT_ID || !fs_bytes_eq_str(name, FS_SINGLE_FILE_ENTRY) {
			return 0, -LINUX_ENOENT
		}
		real_name := d.single_file_name[:d.single_file_name_len]
		slot, st, lerr := fs_lookup_child(d, 0, real_name, true)
		if lerr != 0 {
			return 0, -lerr
		}
		if !posix.S_ISREG(st.st_mode) {
			_ = fs_forget_inode_locked(d, d.inodes.node_id[slot], 1)
			return 0, -LINUX_ELOOP
		}
		fs_encode_entry_out(d, qs.resp_buf[:FUSE_ENTRY_OUT_SIZE], slot, &st)
		return FUSE_ENTRY_OUT_SIZE, 0
	}

	// Pin parent directory under table_mu, then run fstatat completely unlocked.
	sync.mutex_lock(&d.table_mu)
	parent_slot := fs_find_inode(d, parent_id)
	if parent_slot < 0 || !d.inodes.is_dir[parent_slot] || d.inodes.host_fd[parent_slot] < 0 {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ENOENT
	}
	parent_fd := d.inodes.host_fd[parent_slot]
	d.inodes.pin[parent_slot] += 1
	sync.mutex_unlock(&d.table_mu)
	defer fs_unpin_inode_by_id(d, parent_id)

	cbuf: [256]u8
	cname := fs_name_to_cstr(&cbuf, name)
	st: posix.stat_t
	if posix.fstatat(parent_fd, cname, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}

	lerr := fs_register_child_and_encode(d, parent_id, parent_fd, name, &st, true, qs.resp_buf[:FUSE_ENTRY_OUT_SIZE])
	if lerr != 0 {
		return 0, -lerr
	}
	return FUSE_ENTRY_OUT_SIZE, 0
}

@(private)
fs_handle_getattr :: proc(d: ^FS_Device, qs: ^FS_Queue_State, node_id: u64, body: []u8) -> (resp_len: int, err: i32) {
	if d.single_file && node_id == FUSE_ROOT_ID {
		sync.mutex_lock(&d.table_mu)
		st := fs_single_file_root_stat(d)
		fs_encode_attr_out(d, qs.resp_buf[:FUSE_ATTR_OUT_SIZE], -1, FUSE_ROOT_ID, &st)
		sync.mutex_unlock(&d.table_mu)
		return FUSE_ATTR_OUT_SIZE, 0
	}

	pinned_hslot := -1
	pinned_node_id := u64(0)
	fd := posix.FD(-1)
	parent_fd := posix.FD(-1)
	name_buf: [256]u8
	has_name := false
	expected_dev := posix.dev_t(0)
	expected_ino := posix.ino_t(0)

	sync.mutex_lock(&d.table_mu)
	if len(body) >= 16 {
		gflags, _ := endian.get_u32(body[0:4], .Little)
		fh, _ := endian.get_u64(body[8:16], .Little)
		if (gflags & FUSE_GETATTR_FH) != 0 && fh != 0 {
			hslot := fs_find_handle(d, fh)
			if hslot >= 0 && !d.handles.closing[hslot] && d.handles.host_fd[hslot] >= 0 {
				fd = d.handles.host_fd[hslot]
				d.handles.in_flight[hslot] += 1
				pinned_hslot = hslot
			}
		}
	}
	if fd < 0 {
		slot := fs_find_inode(d, node_id)
		if slot < 0 {
			sync.mutex_unlock(&d.table_mu)
			return 0, -LINUX_ENOENT
		}
		fd = d.inodes.host_fd[slot]
		if fd >= 0 {
			if !d.inodes.is_dir[slot] {
				d.inodes.anchor_recent[slot] = true
			}
			d.inodes.pin[slot] += 1
			pinned_node_id = node_id
		} else {
			expected_dev = d.inodes.dev[slot]
			expected_ino = d.inodes.ino[slot]
			pid := d.inodes.parent_id[slot]
			pslot := fs_find_inode(d, pid)
			if pslot >= 0 && d.inodes.host_fd[pslot] >= 0 && d.inodes.name_len[slot] > 0 {
				parent_fd = d.inodes.host_fd[pslot]
				nlen := int(d.inodes.name_len[slot])
				copy(name_buf[:nlen], d.inodes.name[slot][:nlen])
				name_buf[nlen] = 0
				has_name = true
				d.inodes.pin[pslot] += 1
				pinned_node_id = pid
			} else {
				pinned_hslot, fd = fs_pin_any_handle_for_node_locked(d, node_id, d.inodes.is_dir[slot])
				if fd < 0 {
					sync.mutex_unlock(&d.table_mu)
					return 0, -LINUX_ENOENT
				}
			}
		}
	}
	sync.mutex_unlock(&d.table_mu)
	defer {
		if pinned_hslot >= 0 {
			fs_unpin_handle(d, pinned_hslot)
		}
		if pinned_node_id != 0 {
			fs_unpin_inode_by_id(d, pinned_node_id)
		}
	}

	st: posix.stat_t
	if fd >= 0 {
		if posix.fstat(fd, &st) != .OK {
			return 0, -darwin_errno_to_linux(posix.errno())
		}
	} else if has_name {
		stat_ok := posix.fstatat(parent_fd, cstring(&name_buf[0]), &st, {.SYMLINK_NOFOLLOW}) == .OK
		stat_err := posix.errno()
		stale := stat_ok && (st.st_dev != expected_dev || st.st_ino != expected_ino)
		if !stat_ok || stale {
			// File may have been unlinked or replaced while still open: fall back to an open handle.
			sync.mutex_lock(&d.table_mu)
			fh_slot, hfd := fs_pin_any_handle_for_node_locked(d, node_id, false)
			sync.mutex_unlock(&d.table_mu)
			if fh_slot >= 0 {
				pinned_hslot = fh_slot
				if posix.fstat(hfd, &st) != .OK {
					return 0, -darwin_errno_to_linux(posix.errno())
				}
			} else {
				if stale {
					return 0, -LINUX_ESTALE
				}
				return 0, -darwin_errno_to_linux(stat_err)
			}
		}
	} else {
		return 0, -LINUX_ENOENT
	}

	// Coalesce attr encoding + handle/inode unpin into a single table_mu acquisition.
	close_hfd := posix.FD(-1)
	close_dir: posix.DIR = nil
	close_ifd := posix.FD(-1)
	sync.mutex_lock(&d.table_mu)
	slot := fs_find_inode(d, node_id)
	if slot >= 0 && !d.inodes.is_dir[slot] && d.inodes.host_fd[slot] >= 0 {
		d.inodes.anchor_recent[slot] = true
	}
	fs_encode_attr_out(d, qs.resp_buf[:FUSE_ATTR_OUT_SIZE], slot, node_id, &st)
	if pinned_hslot >= 0 {
		close_hfd, close_dir = fs_unpin_handle_locked(d, pinned_hslot)
		pinned_hslot = -1
	}
	if pinned_node_id != 0 {
		close_ifd = fs_unpin_inode_locked(d, pinned_node_id)
		pinned_node_id = 0
	}
	sync.mutex_unlock(&d.table_mu)
	if close_dir != nil { _ = posix.closedir(close_dir) } else if close_hfd >= 0 { _ = posix.close(close_hfd) }
	if close_ifd >= 0 { _ = posix.close(close_ifd) }
	return FUSE_ATTR_OUT_SIZE, 0
}

@(private)
fs_handle_setattr :: proc(d: ^FS_Device, qs: ^FS_Queue_State, node_id: u64, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if len(body) < 88 {
		return 0, -LINUX_EINVAL
	}
	valid, _ := endian.get_u32(body[0:4], .Little)
	mut_mask := FATTR_MODE | FATTR_UID | FATTR_GID | FATTR_SIZE | FATTR_ATIME | FATTR_MTIME | FATTR_ATIME_NOW | FATTR_MTIME_NOW | FATTR_CTIME | FATTR_KILL_SUIDGID
	if d.read_only && (valid & mut_mask) != 0 {
		return 0, -LINUX_EROFS
	}
	if d.single_file && node_id == FUSE_ROOT_ID {
		return 0, -LINUX_EROFS
	}

	slot := fs_find_inode(d, node_id)
	if slot < 0 {
		return 0, -LINUX_ENOENT
	}
	fh, _ := endian.get_u64(body[8:16], .Little)
	new_size, _ := endian.get_u64(body[16:24], .Little)
	atime, _ := endian.get_u64(body[32:40], .Little)
	mtime, _ := endian.get_u64(body[40:48], .Little)
	atimensec, _ := endian.get_u32(body[56:60], .Little)
	mtimensec, _ := endian.get_u32(body[60:64], .Little)
	new_mode, _ := endian.get_u32(body[68:72], .Little)
	new_uid, _ := endian.get_u32(body[76:80], .Little)
	new_gid, _ := endian.get_u32(body[80:84], .Little)

	if d.inodes.host_fd[slot] >= 0 && !d.inodes.is_dir[slot] {
		d.inodes.anchor_recent[slot] = true
	}
	target_fd := d.inodes.host_fd[slot]
	tmp_anchor_fd := posix.FD(-1)
	defer if tmp_anchor_fd >= 0 {
		_ = posix.close(tmp_anchor_fd)
	}
	if (valid & FATTR_FH) != 0 && fh != 0 {
		hslot := fs_find_handle(d, fh)
		if hslot >= 0 && !d.handles.closing[hslot] && d.handles.host_fd[hslot] >= 0 {
			target_fd = d.handles.host_fd[hslot]
		}
	}
	if target_fd < 0 && slot > 0 {
		target_stale := false
		target_err := posix.Errno.ENOENT
		pslot := fs_find_inode(d, d.inodes.parent_id[slot])
		if pslot >= 0 && d.inodes.host_fd[pslot] >= 0 && d.inodes.name_len[slot] > 0 {
			raw_flags := transmute(posix.O_Flags)(DARWIN_O_EVTONLY | DARWIN_O_SYMLINK | DARWIN_O_CLOEXEC | DARWIN_O_NONBLOCK)
			tfd := posix.openat(d.inodes.host_fd[pslot], cstring(&d.inodes.name[slot][0]), raw_flags)
			if tfd < 0 {
				target_err = posix.errno()
				if (target_err == .EMFILE || target_err == .ENFILE) && fs_evict_and_close_anchors_locked(d, 32) > 0 {
					tfd = posix.openat(d.inodes.host_fd[pslot], cstring(&d.inodes.name[slot][0]), raw_flags)
					if tfd < 0 {
						target_err = posix.errno()
					}
				}
			}
			if tfd >= 0 {
				chk_st: posix.stat_t
				if posix.fstat(tfd, &chk_st) != .OK || chk_st.st_dev != d.inodes.dev[slot] || chk_st.st_ino != d.inodes.ino[slot] {
					_ = posix.close(tfd)
					target_stale = true
				} else {
					tmp_anchor_fd = tfd
					target_fd = tfd
				}
			}
		}
		if target_fd < 0 {
			for hi in 0 ..< len(d.handles) {
				if d.handles.used[hi] && !d.handles.closing[hi] && d.handles.node_id[hi] == node_id && d.handles.host_fd[hi] >= 0 {
					target_fd = d.handles.host_fd[hi]
					break
				}
			}
		}
		if target_fd < 0 {
			if target_stale {
				return 0, -LINUX_ESTALE
			}
			return 0, -darwin_errno_to_linux(target_err)
		}
	}
	if target_fd < 0 {
		return 0, -LINUX_EBADF
	}

	if (valid & FATTR_SIZE) != 0 {
		trunc_fd := posix.FD(-1)
		need_close := false
		trunc_stale := false
		trunc_err := posix.Errno.EBADF
		if (valid & FATTR_FH) != 0 && fh != 0 {
			hslot := fs_find_handle(d, fh)
			if hslot >= 0 && !d.handles.closing[hslot] && !d.handles.is_dir[hslot] && d.handles.host_fd[hslot] >= 0 {
				trunc_fd = d.handles.host_fd[hslot]
			}
		}
		if trunc_fd < 0 && slot > 0 {
			pslot := fs_find_inode(d, d.inodes.parent_id[slot])
			if pslot >= 0 && d.inodes.host_fd[pslot] >= 0 && d.inodes.name_len[slot] > 0 {
				cname := cstring(&d.inodes.name[slot][0])
				trunc_fd = posix.openat(d.inodes.host_fd[pslot], cname, {.WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
				if trunc_fd < 0 {
					trunc_err = posix.errno()
					if (trunc_err == .EMFILE || trunc_err == .ENFILE) && fs_evict_and_close_anchors_locked(d, 32) > 0 {
						trunc_fd = posix.openat(d.inodes.host_fd[pslot], cname, {.WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
						if trunc_fd < 0 {
							trunc_err = posix.errno()
						}
					}
				}
				if trunc_fd >= 0 {
					tst: posix.stat_t
					if posix.fstat(trunc_fd, &tst) != .OK || tst.st_dev != d.inodes.dev[slot] || tst.st_ino != d.inodes.ino[slot] {
						_ = posix.close(trunc_fd)
						trunc_fd = -1
						trunc_stale = true
					} else if !posix.S_ISREG(tst.st_mode) {
						_ = posix.close(trunc_fd)
						return 0, -LINUX_ENXIO
					} else {
						need_close = true
					}
				} else if trunc_err == .ELOOP && !d.inodes.is_symlink[slot] {
					trunc_stale = true
				}
			}
		}
		if trunc_fd < 0 {
			// Fallback to any open handle for this inode
			for hi in 0 ..< len(d.handles) {
				if d.handles.used[hi] && !d.handles.closing[hi] && d.handles.node_id[hi] == node_id && !d.handles.is_dir[hi] && d.handles.host_fd[hi] >= 0 {
					trunc_fd = d.handles.host_fd[hi]
					break
				}
			}
		}
		if trunc_fd < 0 {
			if trunc_stale {
				return 0, -LINUX_ESTALE
			}
			return 0, -darwin_errno_to_linux(trunc_err)
		}
		tr_res := posix.ftruncate(trunc_fd, posix.off_t(new_size))
		tr_err := posix.errno()
		if need_close {
			_ = posix.close(trunc_fd)
		}
		if tr_res != .OK {
			return 0, -darwin_errno_to_linux(tr_err)
		}
	}

	if (valid & FATTR_MODE) != 0 {
		// Strip S_ISUID | S_ISGID so guests cannot create host setuid/setgid files.
		m := transmute(posix.mode_t)u16(new_mode & 0o1777)
		if posix.fchmod(target_fd, m) != .OK {
			return 0, -darwin_errno_to_linux(posix.errno())
		}
	}

	if (valid & (FATTR_UID | FATTR_GID)) != 0 {
		// Persist virtual guest ownership in inode table + xattr so guest VFS honors chown.
		// Never call host fchown so guest operations cannot alter host filesystem ownership.
		cur_st: posix.stat_t
		cur_uid, cur_gid: u32
		if posix.fstat(target_fd, &cur_st) == .OK {
			cur_uid, cur_gid = fs_effective_ugid(d, slot, &cur_st)
		}
		if (valid & FATTR_UID) != 0 {
			cur_uid = new_uid
		}
		if (valid & FATTR_GID) != 0 {
			cur_gid = new_gid
		}
		d.inodes.virt_uid[slot] = cur_uid
		d.inodes.virt_gid[slot] = cur_gid
		d.inodes.has_virt_uid[slot] = true
		d.inodes.has_virt_gid[slot] = true
		fs_save_virt_ugid(d, slot, target_fd)
	}

	if (valid & (FATTR_ATIME | FATTR_MTIME | FATTR_ATIME_NOW | FATTR_MTIME_NOW)) != 0 {
		times: [2]posix.timespec
		if (valid & FATTR_ATIME_NOW) != 0 {
			times[0] = posix.timespec{tv_sec = 0, tv_nsec = posix.UTIME_NOW}
		} else if (valid & FATTR_ATIME) != 0 {
			times[0] = posix.timespec{tv_sec = posix.time_t(atime), tv_nsec = c.long(atimensec)}
		} else {
			times[0] = posix.timespec{tv_sec = 0, tv_nsec = posix.UTIME_OMIT}
		}

		if (valid & FATTR_MTIME_NOW) != 0 {
			times[1] = posix.timespec{tv_sec = 0, tv_nsec = posix.UTIME_NOW}
		} else if (valid & FATTR_MTIME) != 0 {
			times[1] = posix.timespec{tv_sec = posix.time_t(mtime), tv_nsec = c.long(mtimensec)}
		} else {
			times[1] = posix.timespec{tv_sec = 0, tv_nsec = posix.UTIME_OMIT}
		}
		if posix.futimens(target_fd, &times) != .OK {
			return 0, -darwin_errno_to_linux(posix.errno())
		}
	}

	st: posix.stat_t
	if posix.fstat(target_fd, &st) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	fs_encode_attr_out(d, qs.resp_buf[:FUSE_ATTR_OUT_SIZE], slot, node_id, &st)
	return FUSE_ATTR_OUT_SIZE, 0
}

@(private)
fs_handle_readlink :: proc(d: ^FS_Device, qs: ^FS_Queue_State, node_id: u64) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	slot := fs_find_inode(d, node_id)
	if slot <= 0 || !d.inodes.is_symlink[slot] {
		return 0, -LINUX_EINVAL
	}
	pslot := fs_find_inode(d, d.inodes.parent_id[slot])
	if pslot < 0 || d.inodes.host_fd[pslot] < 0 || d.inodes.name_len[slot] == 0 {
		return 0, -LINUX_ENOENT
	}
	if d.inodes.host_fd[slot] >= 0 {
		d.inodes.anchor_recent[slot] = true
	}
	cname := cstring(&d.inodes.name[slot][0])
	st: posix.stat_t
	if posix.fstatat(d.inodes.host_fd[pslot], cname, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	if st.st_dev != d.inodes.dev[slot] || st.st_ino != d.inodes.ino[slot] {
		return 0, -LINUX_ESTALE
	}
	if !posix.S_ISLNK(st.st_mode) {
		return 0, -LINUX_EINVAL
	}
	n := posix.readlinkat(d.inodes.host_fd[pslot], cname, &qs.resp_buf[0], 4096)
	if n < 0 {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	return int(n), 0
}

@(private)
fs_handle_open :: proc(d: ^FS_Device, qs: ^FS_Queue_State, node_id: u64, body: []u8) -> (resp_len: int, err: i32) {
	if len(body) < 8 {
		return 0, -LINUX_EINVAL
	}
	linux_flags, _ := endian.get_u32(body[0:4], .Little)
	acc := linux_flags & LINUX_O_ACCMODE
	if d.read_only {
		if acc != LINUX_O_RDONLY || (linux_flags & (LINUX_O_CREAT | LINUX_O_TRUNC | LINUX_O_APPEND)) != 0 {
			return 0, -LINUX_EROFS
		}
	}

	// Pin parent directory and copy filename under table_mu, then run openat completely unlocked.
	name_buf: [256]u8
	parent_id := u64(0)
	parent_fd := posix.FD(-1)
	expected_dev := posix.dev_t(0)
	expected_ino := posix.ino_t(0)
	sync.mutex_lock(&d.table_mu)
	slot := fs_find_inode(d, node_id)
	if slot < 0 {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ENOENT
	}
	if d.inodes.is_symlink[slot] {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ELOOP
	}
	if d.inodes.is_dir[slot] {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_EISDIR
	}
	if d.inodes.host_fd[slot] >= 0 {
		d.inodes.anchor_recent[slot] = true
	}
	parent_id = d.inodes.parent_id[slot]
	pslot := fs_find_inode(d, parent_id)
	if pslot < 0 || d.inodes.host_fd[pslot] < 0 || d.inodes.name_len[slot] == 0 {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ENOENT
	}
	parent_fd = d.inodes.host_fd[pslot]
	expected_dev = d.inodes.dev[slot]
	expected_ino = d.inodes.ino[slot]
	nlen := int(d.inodes.name_len[slot])
	copy(name_buf[:nlen], d.inodes.name[slot][:nlen])
	name_buf[nlen] = 0
	d.inodes.pin[pslot] += 1
	sync.mutex_unlock(&d.table_mu)
	defer fs_unpin_inode_by_id(d, parent_id)

	// Never pass O_CREAT on FUSE_OPEN (only FUSE_CREATE creates); always enforce
	// O_NOFOLLOW + O_CLOEXEC + O_NONBLOCK so a FIFO/device swap cannot block the vCPU.
	dflags := linux_open_flags_to_darwin(linux_flags & ~LINUX_O_CREAT) + {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	fd := posix.openat(parent_fd, cstring(&name_buf[0]), dflags)
	if fd < 0 {
		e := posix.errno()
		if (e == .EMFILE || e == .ENFILE) && fs_evict_and_close_anchors(d, 32) > 0 {
			fd = posix.openat(parent_fd, cstring(&name_buf[0]), dflags)
			if fd < 0 {
				e = posix.errno()
			}
		}
		if fd < 0 {
			return 0, -darwin_errno_to_linux(e)
		}
	}

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		e := posix.errno()
		_ = posix.close(fd)
		return 0, -darwin_errno_to_linux(e)
	}
	if !posix.S_ISREG(st.st_mode) {
		_ = posix.close(fd)
		return 0, -LINUX_ENXIO
	}
	if st.st_dev != expected_dev || st.st_ino != expected_ino {
		_ = posix.close(fd)
		return 0, -LINUX_ESTALE
	}
	if (linux_flags & LINUX_O_NONBLOCK) == 0 {
		fl := posix.fcntl(fd, .GETFL)
		if fl >= 0 {
			_ = posix.fcntl(fd, .SETFL, fl &~ c.int(posix.O_NONBLOCK))
		}
	}

	// Coalesce handle allocation + parent unpin into one table_mu acquisition.
	sync.mutex_lock(&d.table_mu)
	fh, ok := fs_alloc_handle(d, node_id, fd, nil, false)
	close_pfd := fs_unpin_inode_locked(d, parent_id)
	parent_id = 0
	sync.mutex_unlock(&d.table_mu)
	if close_pfd >= 0 {
		_ = posix.close(close_pfd)
	}
	if !ok {
		_ = posix.close(fd)
		return 0, -LINUX_EMFILE
	}
	oflags := FOPEN_KEEP_CACHE if d.cache_mode else u32(0)
	fs_encode_open_out(qs.resp_buf[:FUSE_OPEN_OUT_SIZE], fh, oflags)
	return FUSE_OPEN_OUT_SIZE, 0
}

@(private)
fs_handle_create :: proc(d: ^FS_Device, qs: ^FS_Queue_State, parent_id: u64, req_uid, req_gid: u32, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if d.read_only || d.single_file {
		return 0, -LINUX_EROFS
	}
	if len(body) < 17 {
		return 0, -LINUX_EINVAL
	}
	linux_flags, _ := endian.get_u32(body[0:4], .Little)
	mode, _ := endian.get_u32(body[4:8], .Little)
	name, _, ok := fs_parse_nul_str(body[16:])
	if !ok || !fs_validate_name(name) {
		return 0, -LINUX_EINVAL
	}
	parent_slot := fs_find_inode(d, parent_id)
	if parent_slot < 0 || !d.inodes.is_dir[parent_slot] || d.inodes.host_fd[parent_slot] < 0 {
		return 0, -LINUX_ENOENT
	}

	dflags := linux_open_flags_to_darwin(linux_flags | LINUX_O_CREAT) + {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	cbuf: [256]u8
	cname := fs_name_to_cstr(&cbuf, name)
	// Strip S_ISUID | S_ISGID so guests cannot create host setuid/setgid files.
	perm := transmute(posix.mode_t)u16(mode & 0o1777)

	pre_st: posix.stat_t
	existed := posix.fstatat(d.inodes.host_fd[parent_slot], cname, &pre_st, {.SYMLINK_NOFOLLOW}) == .OK

	fd := posix.openat(d.inodes.host_fd[parent_slot], cname, dflags, perm)
	if fd < 0 {
		e := posix.errno()
		if (e == .EMFILE || e == .ENFILE) && fs_evict_and_close_anchors_locked(d, 32) > 0 {
			fd = posix.openat(d.inodes.host_fd[parent_slot], cname, dflags, perm)
			if fd < 0 {
				e = posix.errno()
			}
		}
		if fd < 0 {
			return 0, -darwin_errno_to_linux(e)
		}
	}
	fst: posix.stat_t
	if posix.fstat(fd, &fst) != .OK {
		e := posix.errno()
		_ = posix.close(fd)
		return 0, -darwin_errno_to_linux(e)
	}
	if !posix.S_ISREG(fst.st_mode) {
		_ = posix.close(fd)
		return 0, -LINUX_ENXIO
	}
	if (linux_flags & LINUX_O_NONBLOCK) == 0 {
		fl := posix.fcntl(fd, .GETFL)
		if fl >= 0 {
			_ = posix.fcntl(fd, .SETFL, fl &~ c.int(posix.O_NONBLOCK))
		}
	}
	if !existed {
		_ = posix.fchmod(fd, perm)
	}

	slot, st, lerr := fs_lookup_child(d, parent_slot, name, true)
	if lerr != 0 {
		_ = posix.close(fd)
		return 0, -lerr
	}
	if !existed {
		fs_set_created_ugid(d, slot, req_uid, req_gid, fd)
	}
	fh, hok := fs_alloc_handle(d, d.inodes.node_id[slot], fd, nil, false)
	if !hok {
		_ = posix.close(fd)
		fs_forget_inode(d, d.inodes.node_id[slot], 1)
		return 0, -LINUX_EMFILE
	}

	fs_encode_entry_out(d, qs.resp_buf[0:FUSE_ENTRY_OUT_SIZE], slot, &st)
	oflags := FOPEN_KEEP_CACHE if d.cache_mode else u32(0)
	fs_encode_open_out(qs.resp_buf[FUSE_ENTRY_OUT_SIZE : FUSE_ENTRY_OUT_SIZE + FUSE_OPEN_OUT_SIZE], fh, oflags)
	return FUSE_ENTRY_OUT_SIZE + FUSE_OPEN_OUT_SIZE, 0
}

// Zero-copy direct preadv into guest writable descriptor slices (unlocked during syscall).
@(private)
fs_handle_read :: proc(d: ^FS_Device, qs: ^FS_Queue_State, q: ^Queue, gmem: Guest_Mem, unique: u64, body: []u8, bytes_read_out: ^u64) -> (used_len: u32, ok: bool) {
	if len(body) < 40 {
		return fs_write_reply(q, gmem, unique, -LINUX_EINVAL, nil)
	}
	fh, _ := endian.get_u64(body[0:8], .Little)
	offset, _ := endian.get_u64(body[8:16], .Little)
	size, _ := endian.get_u32(body[16:20], .Little)
	if size > FS_MAX_WRITE {
		return fs_write_reply(q, gmem, unique, -LINUX_EINVAL, nil)
	}

	hslot, fd, _, pok := fs_pin_handle(d, fh, false)
	if !pok {
		return fs_write_reply(q, gmem, unique, -LINUX_EBADF, nil)
	}
	defer fs_unpin_handle(d, hslot)

	max_out_payload := fs_chain_total_writable(q) - FUSE_OUT_HEADER_SIZE
	if max_out_payload < 0 {
		return 0, false
	}
	want := min(int(size), max_out_payload)
	iov_cnt := 0
	iov_total := 0
	rem_skip := FUSE_OUT_HEADER_SIZE

	for i in u16(0) ..< q.chain.count {
		if iov_total >= want || iov_cnt >= len(qs.iovecs) {
			break
		}
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) == 0 {
			continue
		}
		seg_len := int(q.chain.lens[i])
		if seg_len == 0 {
			continue
		}
		if rem_skip >= seg_len {
			rem_skip -= seg_len
			continue
		}
		seg, sok := gpa_to_slice(gmem, q.chain.addrs[i], u64(seg_len))
		if !sok {
			return 0, false
		}
		avail := seg[rem_skip:]
		rem_skip = 0

		chunk_want := min(len(avail), want - iov_total)
		if chunk_want == 0 {
			continue
		}
		qs.iovecs[iov_cnt] = posix.iovec{
			iov_base = raw_data(avail),
			iov_len  = c.size_t(chunk_want),
		}
		iov_cnt += 1
		iov_total += chunk_want
	}

	total_read := 0
	if iov_cnt == 1 {
		// Fast path for single contiguous guest buffer: direct pread avoids XNU iovec copyin.
		cur_off := posix.off_t(offset)
		base := uintptr(qs.iovecs[0].iov_base)
		for total_read < iov_total {
			rn := posix.pread(fd, ([^]u8)(base + uintptr(total_read)), c.size_t(iov_total - total_read), cur_off)
			if rn < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return fs_write_reply(q, gmem, unique, -darwin_errno_to_linux(posix.errno()), nil)
			}
			if rn == 0 {
				break
			}
			total_read += int(rn)
			cur_off += posix.off_t(rn)
		}
	} else if iov_cnt > 1 {
		cur_off := posix.off_t(offset)
		idx := 0
		for total_read < iov_total && idx < iov_cnt {
			rn := preadv(fd, &qs.iovecs[idx], c.int(iov_cnt - idx), cur_off)
			if rn < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return fs_write_reply(q, gmem, unique, -darwin_errno_to_linux(posix.errno()), nil)
			}
			if rn == 0 {
				break
			}
			rem := int(rn)
			total_read += rem
			cur_off += posix.off_t(rn)
			for idx < iov_cnt && rem > 0 {
				slen := int(qs.iovecs[idx].iov_len)
				if rem >= slen {
					rem -= slen
					idx += 1
				} else {
					qs.iovecs[idx].iov_base = rawptr(uintptr(qs.iovecs[idx].iov_base) + uintptr(rem))
					qs.iovecs[idx].iov_len = c.size_t(slen - rem)
					rem = 0
				}
			}
		}
	}

	bytes_read_out^ += u64(total_read)
	if total_read < 0 || total_read > int(max(u32)) - FUSE_OUT_HEADER_SIZE {
		return 0, false
	}
	total := u32(FUSE_OUT_HEADER_SIZE + total_read)
	hdr: [FUSE_OUT_HEADER_SIZE]u8
	endian.put_u32(hdr[0:4], .Little, total)
	endian.put_i32(hdr[4:8], .Little, 0)
	endian.put_u64(hdr[8:16], .Little, unique)
	_, hok := fs_chain_write_bytes(q, gmem, 0, hdr[:])
	if !hok {
		return 0, false
	}
	return total, true
}

// Zero-copy direct pwritev from guest readable descriptor slices (unlocked during syscall).
@(private)
fs_handle_write :: proc(d: ^FS_Device, qs: ^FS_Queue_State, q: ^Queue, gmem: Guest_Mem, unique: u64, body: []u8, bytes_writ_out: ^u64) -> (used_len: u32, ok: bool) {
	if d.read_only {
		return fs_write_reply(q, gmem, unique, -LINUX_EROFS, nil)
	}
	if len(body) < 40 {
		return fs_write_reply(q, gmem, unique, -LINUX_EINVAL, nil)
	}
	fh, _ := endian.get_u64(body[0:8], .Little)
	offset, _ := endian.get_u64(body[8:16], .Little)
	size, _ := endian.get_u32(body[16:20], .Little)
	if size > FS_MAX_WRITE {
		return fs_write_reply(q, gmem, unique, -LINUX_EINVAL, nil)
	}

	hslot, fd, _, pok := fs_pin_handle(d, fh, false)
	if !pok {
		return fs_write_reply(q, gmem, unique, -LINUX_EBADF, nil)
	}
	defer fs_unpin_handle(d, hslot)

	data_start := FUSE_IN_HEADER_SIZE + 40
	avail_data := fs_chain_total_readable(q) - data_start
	if avail_data < int(size) {
		return fs_write_reply(q, gmem, unique, -LINUX_EINVAL, nil)
	}

	want := int(size)
	iov_cnt := 0
	iov_total := 0
	rem_skip := data_start

	for i in u16(0) ..< q.chain.count {
		if iov_total >= want || iov_cnt >= len(qs.iovecs) {
			break
		}
		if (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0 {
			continue
		}
		seg_len := int(q.chain.lens[i])
		if seg_len == 0 {
			continue
		}
		if rem_skip >= seg_len {
			rem_skip -= seg_len
			continue
		}
		seg, sok := gpa_to_slice(gmem, q.chain.addrs[i], u64(seg_len))
		if !sok {
			return 0, false
		}
		avail := seg[rem_skip:]
		rem_skip = 0

		chunk_want := min(len(avail), want - iov_total)
		if chunk_want == 0 {
			continue
		}
		qs.iovecs[iov_cnt] = posix.iovec{
			iov_base = raw_data(avail),
			iov_len  = c.size_t(chunk_want),
		}
		iov_cnt += 1
		iov_total += chunk_want
	}

	total_written := 0
	if iov_cnt == 1 {
		// Fast path for single contiguous guest buffer: direct pwrite avoids XNU iovec copyin.
		cur_off := posix.off_t(offset)
		base := uintptr(qs.iovecs[0].iov_base)
		for total_written < iov_total {
			wn := posix.pwrite(fd, ([^]u8)(base + uintptr(total_written)), c.size_t(iov_total - total_written), cur_off)
			if wn < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return fs_write_reply(q, gmem, unique, -darwin_errno_to_linux(posix.errno()), nil)
			}
			if wn == 0 {
				break
			}
			total_written += int(wn)
			cur_off += posix.off_t(wn)
		}
	} else if iov_cnt > 1 {
		cur_off := posix.off_t(offset)
		idx := 0
		for total_written < iov_total && idx < iov_cnt {
			wn := pwritev(fd, &qs.iovecs[idx], c.int(iov_cnt - idx), cur_off)
			if wn < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return fs_write_reply(q, gmem, unique, -darwin_errno_to_linux(posix.errno()), nil)
			}
			if wn == 0 {
				break
			}
			rem := int(wn)
			total_written += rem
			cur_off += posix.off_t(wn)
			for idx < iov_cnt && rem > 0 {
				slen := int(qs.iovecs[idx].iov_len)
				if rem >= slen {
					rem -= slen
					idx += 1
				} else {
					qs.iovecs[idx].iov_base = rawptr(uintptr(qs.iovecs[idx].iov_base) + uintptr(rem))
					qs.iovecs[idx].iov_len = c.size_t(slen - rem)
					rem = 0
				}
			}
		}
	}

	bytes_writ_out^ += u64(total_written)
	out: [8]u8
	endian.put_u32(out[0:4], .Little, u32(total_written))
	endian.put_u32(out[4:8], .Little, 0)
	return fs_write_reply(q, gmem, unique, 0, out[:])
}

@(private)
fs_handle_mkdir :: proc(d: ^FS_Device, qs: ^FS_Queue_State, parent_id: u64, req_uid, req_gid: u32, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if d.read_only || d.single_file {
		return 0, -LINUX_EROFS
	}
	if len(body) < 9 {
		return 0, -LINUX_EINVAL
	}
	mode, _ := endian.get_u32(body[0:4], .Little)
	name, _, ok := fs_parse_nul_str(body[8:])
	if !ok || !fs_validate_name(name) {
		return 0, -LINUX_EINVAL
	}
	pslot := fs_find_inode(d, parent_id)
	if pslot < 0 || !d.inodes.is_dir[pslot] || d.inodes.host_fd[pslot] < 0 {
		return 0, -LINUX_ENOENT
	}
	cbuf: [256]u8
	cname := fs_name_to_cstr(&cbuf, name)
	// Strip S_ISUID | S_ISGID so guests cannot create host setuid/setgid directories.
	perm := transmute(posix.mode_t)u16(mode & 0o1777)
	if posix.mkdirat(d.inodes.host_fd[pslot], cname, perm) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	slot, st, lerr := fs_lookup_child(d, pslot, name, true)
	if lerr != 0 {
		return 0, -lerr
	}
	_ = posix.fchmod(d.inodes.host_fd[slot], perm)
	_ = posix.fstat(d.inodes.host_fd[slot], &st)
	fs_set_created_ugid(d, slot, req_uid, req_gid)
	fs_encode_entry_out(d, qs.resp_buf[:FUSE_ENTRY_OUT_SIZE], slot, &st)
	return FUSE_ENTRY_OUT_SIZE, 0
}

@(private)
fs_handle_unlink :: proc(d: ^FS_Device, parent_id: u64, body: []u8, is_rmdir: bool) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if d.read_only || d.single_file {
		return 0, -LINUX_EROFS
	}
	name, _, ok := fs_parse_nul_str(body)
	if !ok || !fs_validate_name(name) {
		return 0, -LINUX_EINVAL
	}
	pslot := fs_find_inode(d, parent_id)
	if pslot < 0 || !d.inodes.is_dir[pslot] || d.inodes.host_fd[pslot] < 0 {
		return 0, -LINUX_ENOENT
	}
	unlinked_slot := fs_find_inode_by_parent_name(d, parent_id, name)
	cbuf: [256]u8
	cname := fs_name_to_cstr(&cbuf, name)
	flags: posix.AT_Flags = {.REMOVEDIR} if is_rmdir else {}
	if posix.unlinkat(d.inodes.host_fd[pslot], cname, flags) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	if unlinked_slot > 0 {
		d.inodes.name_len[unlinked_slot] = 0
		d.inodes.name[unlinked_slot][0] = 0
	}
	return 0, 0
}

@(private)
fs_handle_rename :: proc(d: ^FS_Device, old_dir_id: u64, body: []u8, is_v2: bool) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if d.read_only || d.single_file {
		return 0, -LINUX_EROFS
	}
	hdr_len := 16 if is_v2 else 8
	if len(body) < hdr_len + 4 {
		return 0, -LINUX_EINVAL
	}
	new_dir_id, _ := endian.get_u64(body[0:8], .Little)
	rflags: u32 = 0
	if is_v2 {
		rflags, _ = endian.get_u32(body[8:12], .Little)
	}
	old_name, rest, ok1 := fs_parse_nul_str(body[hdr_len:])
	if !ok1 || !fs_validate_name(old_name) {
		return 0, -LINUX_EINVAL
	}
	new_name, _, ok2 := fs_parse_nul_str(rest)
	if !ok2 || !fs_validate_name(new_name) {
		return 0, -LINUX_EINVAL
	}

	old_pslot := fs_find_inode(d, old_dir_id)
	new_pslot := fs_find_inode(d, new_dir_id)
	if old_pslot < 0 || new_pslot < 0 || !d.inodes.is_dir[old_pslot] || !d.inodes.is_dir[new_pslot] || d.inodes.host_fd[old_pslot] < 0 || d.inodes.host_fd[new_pslot] < 0 {
		return 0, -LINUX_ENOENT
	}

	old_cbuf, new_cbuf: [256]u8
	old_c := fs_name_to_cstr(&old_cbuf, old_name)
	new_c := fs_name_to_cstr(&new_cbuf, new_name)

	// Remember tracked inodes before rename so we can update cached parent/name.
	moved_slot := fs_find_inode_by_parent_name(d, old_dir_id, old_name)
	target_slot := fs_find_inode_by_parent_name(d, new_dir_id, new_name)
	swapped_slot := -1
	if (rflags & LINUX_RENAME_EXCHANGE) != 0 {
		swapped_slot = target_slot
	}

	if rflags == 0 {
		if posix.renameat(d.inodes.host_fd[old_pslot], old_c, d.inodes.host_fd[new_pslot], new_c) != .OK {
			return 0, -darwin_errno_to_linux(posix.errno())
		}
	} else {
		if (rflags & ~(LINUX_RENAME_NOREPLACE | LINUX_RENAME_EXCHANGE)) != 0 {
			return 0, -LINUX_EINVAL
		}
		d_rflags: c.uint = 0
		if (rflags & LINUX_RENAME_NOREPLACE) != 0 {
			d_rflags |= DARWIN_RENAME_EXCL
		}
		if (rflags & LINUX_RENAME_EXCHANGE) != 0 {
			d_rflags |= DARWIN_RENAME_SWAP
		}
		if fs_renameatx_np(d.inodes.host_fd[old_pslot], old_c, d.inodes.host_fd[new_pslot], new_c, d_rflags) != 0 {
			return 0, -darwin_errno_to_linux(posix.errno())
		}
	}

	if moved_slot > 0 {
		d.inodes.parent_id[moved_slot] = new_dir_id
		d.inodes.name_len[moved_slot] = u16(len(new_name))
		copy(d.inodes.name[moved_slot][:len(new_name)], new_name)
		d.inodes.name[moved_slot][len(new_name)] = 0
		if d.inodes.host_fd[moved_slot] >= 0 && !d.inodes.is_dir[moved_slot] {
			d.inodes.anchor_recent[moved_slot] = true
		}
	}
	if swapped_slot > 0 {
		d.inodes.parent_id[swapped_slot] = old_dir_id
		d.inodes.name_len[swapped_slot] = u16(len(old_name))
		copy(d.inodes.name[swapped_slot][:len(old_name)], old_name)
		d.inodes.name[swapped_slot][len(old_name)] = 0
		if d.inodes.host_fd[swapped_slot] >= 0 && !d.inodes.is_dir[swapped_slot] {
			d.inodes.anchor_recent[swapped_slot] = true
		}
	} else if target_slot > 0 && target_slot != moved_slot {
		d.inodes.name_len[target_slot] = 0
		d.inodes.name[target_slot][0] = 0
	}
	return 0, 0
}

@(private)
fs_handle_symlink :: proc(d: ^FS_Device, qs: ^FS_Queue_State, parent_id: u64, req_uid, req_gid: u32, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if d.read_only || d.single_file {
		return 0, -LINUX_EROFS
	}
	name, rest, ok1 := fs_parse_nul_str(body)
	if !ok1 || !fs_validate_name(name) {
		return 0, -LINUX_EINVAL
	}
	target, _, ok2 := fs_parse_nul_str(rest)
	if !ok2 || len(target) == 0 || len(target) >= 4096 {
		return 0, -LINUX_EINVAL
	}
	pslot := fs_find_inode(d, parent_id)
	if pslot < 0 || !d.inodes.is_dir[pslot] || d.inodes.host_fd[pslot] < 0 {
		return 0, -LINUX_ENOENT
	}
	nbuf: [256]u8
	tbuf: [4096]u8
	cname := fs_name_to_cstr(&nbuf, name)
	copy(tbuf[:len(target)], target)
	tbuf[len(target)] = 0

	if posix.symlinkat(cstring(&tbuf[0]), d.inodes.host_fd[pslot], cname) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	slot, st, lerr := fs_lookup_child(d, pslot, name, true)
	if lerr != 0 {
		return 0, -lerr
	}
	fs_set_created_ugid(d, slot, req_uid, req_gid)
	fs_encode_entry_out(d, qs.resp_buf[:FUSE_ENTRY_OUT_SIZE], slot, &st)
	return FUSE_ENTRY_OUT_SIZE, 0
}

@(private)
fs_handle_link :: proc(d: ^FS_Device, qs: ^FS_Queue_State, new_dir_id: u64, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if d.read_only || d.single_file {
		return 0, -LINUX_EROFS
	}
	if len(body) < 9 {
		return 0, -LINUX_EINVAL
	}
	old_node_id, _ := endian.get_u64(body[0:8], .Little)
	new_name, _, ok := fs_parse_nul_str(body[8:])
	if !ok || !fs_validate_name(new_name) {
		return 0, -LINUX_EINVAL
	}
	old_slot := fs_find_inode(d, old_node_id)
	new_pslot := fs_find_inode(d, new_dir_id)
	if old_slot <= 0 || new_pslot < 0 || !d.inodes.is_dir[new_pslot] || d.inodes.host_fd[new_pslot] < 0 {
		return 0, -LINUX_ENOENT
	}
	old_pslot := fs_find_inode(d, d.inodes.parent_id[old_slot])
	if old_pslot < 0 || d.inodes.host_fd[old_pslot] < 0 || d.inodes.name_len[old_slot] == 0 {
		return 0, -LINUX_ENOENT
	}
	if d.inodes.host_fd[old_slot] >= 0 && !d.inodes.is_dir[old_slot] {
		d.inodes.anchor_recent[old_slot] = true
	}
	old_c := cstring(&d.inodes.name[old_slot][0])
	old_st: posix.stat_t
	if posix.fstatat(d.inodes.host_fd[old_pslot], old_c, &old_st, {.SYMLINK_NOFOLLOW}) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	if old_st.st_dev != d.inodes.dev[old_slot] || old_st.st_ino != d.inodes.ino[old_slot] {
		return 0, -LINUX_ESTALE
	}
	new_buf: [256]u8
	new_c := fs_name_to_cstr(&new_buf, new_name)
	if posix.linkat(d.inodes.host_fd[old_pslot], old_c, d.inodes.host_fd[new_pslot], new_c, {}) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	slot, st, lerr := fs_lookup_child(d, new_pslot, new_name, true)
	if lerr != 0 {
		return 0, -lerr
	}
	fs_encode_entry_out(d, qs.resp_buf[:FUSE_ENTRY_OUT_SIZE], slot, &st)
	return FUSE_ENTRY_OUT_SIZE, 0
}

@(private)
fs_handle_opendir :: proc(d: ^FS_Device, qs: ^FS_Queue_State, node_id: u64) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	slot := fs_find_inode(d, node_id)
	if slot < 0 {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ENOENT
	}
	if !d.inodes.is_dir[slot] {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ENOTDIR
	}
	if d.single_file {
		fh, ok := fs_alloc_handle(d, node_id, -1, nil, true)
		sync.mutex_unlock(&d.table_mu)
		if !ok {
			return 0, -LINUX_EMFILE
		}
		fs_encode_open_out(qs.resp_buf[:FUSE_OPEN_OUT_SIZE], fh, 0)
		return FUSE_OPEN_OUT_SIZE, 0
	}
	dir_fd := d.inodes.host_fd[slot]
	if dir_fd < 0 {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ENOENT
	}
	d.inodes.pin[slot] += 1
	sync.mutex_unlock(&d.table_mu)
	defer fs_unpin_inode_by_id(d, node_id)

	// Open an independent directory description unlocked.
	dfd := posix.openat(dir_fd, ".", {.DIRECTORY, .CLOEXEC})
	if dfd < 0 {
		e := posix.errno()
		if (e == .EMFILE || e == .ENFILE) && fs_evict_and_close_anchors(d, 32) > 0 {
			dfd = posix.openat(dir_fd, ".", {.DIRECTORY, .CLOEXEC})
			if dfd < 0 {
				e = posix.errno()
			}
		}
		if dfd < 0 {
			return 0, -darwin_errno_to_linux(e)
		}
	}
	dirp := posix.fdopendir(dfd)
	if dirp == nil {
		e := posix.errno()
		_ = posix.close(dfd)
		return 0, -darwin_errno_to_linux(e)
	}
	sync.mutex_lock(&d.table_mu)
	fh, ok := fs_alloc_handle(d, node_id, dfd, dirp, true)
	sync.mutex_unlock(&d.table_mu)
	if !ok {
		_ = posix.closedir(dirp)
		return 0, -LINUX_EMFILE
	}
	fs_encode_open_out(qs.resp_buf[:FUSE_OPEN_OUT_SIZE], fh, 0)
	return FUSE_OPEN_OUT_SIZE, 0
}

@(private)
fs_handle_readdir :: proc(d: ^FS_Device, qs: ^FS_Queue_State, dir_node_id: u64, body: []u8, plus: bool, max_out_cap: int) -> (resp_len: int, err: i32) {
	if len(body) < 40 {
		return 0, -LINUX_EINVAL
	}
	fh, _ := endian.get_u64(body[0:8], .Little)
	offset, _ := endian.get_u64(body[8:16], .Little)
	req_size, _ := endian.get_u32(body[16:20], .Little)

	if d.single_file {
		sync.mutex_lock(&d.table_mu)
		defer sync.mutex_unlock(&d.table_mu)
		hslot := fs_find_handle(d, fh)
		if hslot < 0 || !d.handles.is_dir[hslot] {
			return 0, -LINUX_EBADF
		}
		if dir_node_id != FUSE_ROOT_ID {
			return 0, -LINUX_ENOTDIR
		}
		limit := min(int(req_size), min(max_out_cap, FS_RESP_BUF_SIZE))
		pos := 0
		hdr_size := FUSE_DIRENTPLUS_HDR if plus else FUSE_DIRENT_HDR_SIZE
		entries := [3]string{".", "..", FS_SINGLE_FILE_ENTRY}
		if offset >= u64(len(entries)) {
			return 0, 0
		}
		for idx := offset; idx < u64(len(entries)); idx += 1 {
			name_str := entries[idx]
			nlen := len(name_str)
			rec_size := ((hdr_size + nlen) + 7) & ~int(7)
			if pos + rec_size > limit {
				break
			}
			for z in 0 ..< rec_size {
				qs.resp_buf[pos + z] = 0
			}
			ent_ino := FUSE_ROOT_ID
			ent_type := u32(4) // DT_DIR
			if idx == 2 {
				ent_type = u32(8) // DT_REG
				real_name := d.single_file_name[:d.single_file_name_len]
				if plus {
					cslot, cst, lerr := fs_lookup_child(d, 0, real_name, true)
					if lerr == 0 && posix.S_ISREG(cst.st_mode) {
						ent_ino = u64(cst.st_ino) if cst.st_ino != 0 else d.inodes.node_id[cslot]
						fs_encode_entry_out(d, qs.resp_buf[pos : pos + FUSE_ENTRY_OUT_SIZE], cslot, &cst)
					} else if lerr == 0 {
						_ = fs_forget_inode_locked(d, d.inodes.node_id[cslot], 1)
						continue
					} else {
						continue
					}
				} else {
					nbuf: [256]u8
					cname := fs_name_to_cstr(&nbuf, real_name)
					fst: posix.stat_t
					if posix.fstatat(d.inodes.host_fd[0], cname, &fst, {.SYMLINK_NOFOLLOW}) != .OK || !posix.S_ISREG(fst.st_mode) {
						continue
					}
					ent_ino = u64(fst.st_ino) if fst.st_ino != 0 else 2
				}
			}
			next_cookie := idx + 1
			doff := (pos + FUSE_ENTRY_OUT_SIZE) if plus else pos
			endian.put_u64(qs.resp_buf[doff : doff + 8], .Little, ent_ino)
			endian.put_u64(qs.resp_buf[doff + 8 : doff + 16], .Little, next_cookie)
			endian.put_u32(qs.resp_buf[doff + 16 : doff + 20], .Little, u32(nlen))
			endian.put_u32(qs.resp_buf[doff + 20 : doff + 24], .Little, ent_type)
			copy(qs.resp_buf[doff + 24 : doff + 24 + nlen], transmute([]u8)name_str)
			pos += rec_size
		}
		d.handles.dir_pos[hslot] = u64(len(entries))
		return pos, 0
	}

	// Pin handle + parent directory inode under table_mu, then stream readdir + fstatat unlocked.
	sync.mutex_lock(&d.table_mu)
	hslot := fs_find_handle(d, fh)
	if hslot < 0 || d.handles.closing[hslot] || !d.handles.is_dir[hslot] || d.handles.dir_stream[hslot] == nil {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_EBADF
	}
	dir_slot := fs_find_inode(d, dir_node_id)
	if dir_slot < 0 || !d.inodes.is_dir[dir_slot] || d.inodes.host_fd[dir_slot] < 0 {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_ENOENT
	}
	dir_fd := d.inodes.host_fd[dir_slot]
	d.handles.in_flight[hslot] += 1
	d.inodes.pin[dir_slot] += 1
	sync.mutex_unlock(&d.table_mu)
	defer fs_unpin_inode_by_id(d, dir_node_id)
	defer fs_unpin_handle(d, hslot)

	// Serialize concurrent FUSE_READDIR/READDIRPLUS calls on the same fh so two
	// virtqueues never call rewinddir()/readdir() on the same DIR* simultaneously.
	rd_mu := &d.readdir_mus[fh & u64(len(d.readdir_mus) - 1)]
	sync.mutex_lock(rd_mu)
	defer sync.mutex_unlock(rd_mu)

	// Read current stream cursor after acquiring handle_readdir_mus[hslot] so we
	// observe the latest position from any prior serialized call on this fh.
	sync.mutex_lock(&d.table_mu)
	if !d.handles.used[hslot] || d.handles.fh[hslot] != fh || d.handles.closing[hslot] || d.handles.dir_stream[hslot] == nil {
		sync.mutex_unlock(&d.table_mu)
		return 0, -LINUX_EBADF
	}
	dirp := d.handles.dir_stream[hslot]
	cur_pos := d.handles.dir_pos[hslot]
	has_pending := d.handles.has_pending[hslot]
	pending_ino := d.handles.pending_ino[hslot]
	pending_type := d.handles.pending_type[hslot]
	pending_nlen := int(d.handles.pending_name_len[hslot])
	pending_name: [256]u8
	if has_pending && pending_nlen > 0 && pending_nlen <= 255 {
		copy(pending_name[:pending_nlen], d.handles.pending_name[hslot][:pending_nlen])
	}
	sync.mutex_unlock(&d.table_mu)

	defer {
		sync.mutex_lock(&d.table_mu)
		if d.handles.used[hslot] && d.handles.fh[hslot] == fh {
			d.handles.dir_pos[hslot] = cur_pos
			d.handles.has_pending[hslot] = has_pending
			if has_pending {
				d.handles.pending_ino[hslot] = pending_ino
				d.handles.pending_type[hslot] = pending_type
				d.handles.pending_name_len[hslot] = u16(pending_nlen)
				copy(d.handles.pending_name[hslot][:pending_nlen], pending_name[:pending_nlen])
			}
		}
		sync.mutex_unlock(&d.table_mu)
	}

	// Rewind only on an actual seek/reset — sequential calls consume the 1-entry peek buffer
	// and stream posix.readdir() in O(N) instead of O(N^2) rewinddir() storms.
	if (offset == 0 && (cur_pos != 0 || has_pending)) || offset != cur_pos {
		posix.rewinddir(dirp)
		cur_pos = 0
		has_pending = false
		for cur_pos < offset {
			ent := posix.readdir(dirp)
			if ent == nil {
				return 0, 0
			}
			cur_pos += 1
		}
	}

	limit := min(int(req_size), min(max_out_cap, FS_RESP_BUF_SIZE))
	pos := 0
	hdr_size := FUSE_DIRENTPLUS_HDR if plus else FUSE_DIRENT_HDR_SIZE
	ent_name_buf: [256]u8

	for {
		ent_ino: u64
		ent_type: u8
		nlen: int
		if has_pending {
			ent_ino = pending_ino
			ent_type = pending_type
			nlen = pending_nlen
			copy(ent_name_buf[:nlen], pending_name[:nlen])
			ent_name_buf[nlen] = 0
			has_pending = false
		} else {
			posix.set_errno(.NONE)
			ent := posix.readdir(dirp)
			if ent == nil {
				if e := posix.errno(); e != .NONE {
					return 0, -darwin_errno_to_linux(e)
				}
				break
			}
			nlen = int(ent.d_namelen)
			if nlen == 0 {
				for k in 0 ..< len(ent.d_name) {
					if ent.d_name[k] == 0 {
						nlen = k
						break
					}
				}
			}
			if nlen <= 0 || nlen > 255 {
				cur_pos += 1
				continue
			}
			ent_ino = u64(ent.d_ino)
			ent_type = u8(ent.d_type)
			copy(ent_name_buf[:nlen], ([^]u8)(&ent.d_name[0])[:nlen])
			ent_name_buf[nlen] = 0
		}

		rec_size := ((hdr_size + nlen) + 7) & ~int(7)
		if pos + rec_size > limit {
			// Stash this entry for the next sequential call (no rewinddir needed).
			pending_ino = ent_ino
			pending_type = ent_type
			pending_nlen = nlen
			copy(pending_name[:nlen], ent_name_buf[:nlen])
			has_pending = true
			break
		}

		cur_pos += 1
		next_cookie := cur_pos
		name_bytes := ent_name_buf[:nlen]

		for z in 0 ..< rec_size {
			qs.resp_buf[pos + z] = 0
		}

		if plus {
			is_dot := (nlen == 1 && name_bytes[0] == '.') || (nlen == 2 && name_bytes[0] == '.' && name_bytes[1] == '.')
			if !is_dot {
				cst: posix.stat_t
				if posix.fstatat(dir_fd, cstring(&ent_name_buf[0]), &cst, {.SYMLINK_NOFOLLOW}) == .OK {
					_ = fs_register_child_and_encode(d, dir_node_id, dir_fd, name_bytes, &cst, true, qs.resp_buf[pos : pos + FUSE_ENTRY_OUT_SIZE])
				}
			}
			doff := pos + FUSE_ENTRY_OUT_SIZE
			endian.put_u64(qs.resp_buf[doff : doff + 8], .Little, ent_ino)
			endian.put_u64(qs.resp_buf[doff + 8 : doff + 16], .Little, next_cookie)
			endian.put_u32(qs.resp_buf[doff + 16 : doff + 20], .Little, u32(nlen))
			endian.put_u32(qs.resp_buf[doff + 20 : doff + 24], .Little, u32(ent_type))
			copy(qs.resp_buf[doff + 24 : doff + 24 + nlen], name_bytes)
		} else {
			endian.put_u64(qs.resp_buf[pos : pos + 8], .Little, ent_ino)
			endian.put_u64(qs.resp_buf[pos + 8 : pos + 16], .Little, next_cookie)
			endian.put_u32(qs.resp_buf[pos + 16 : pos + 20], .Little, u32(nlen))
			endian.put_u32(qs.resp_buf[pos + 20 : pos + 24], .Little, u32(ent_type))
			copy(qs.resp_buf[pos + 24 : pos + 24 + nlen], name_bytes)
		}
		pos += rec_size
	}
	return pos, 0
}

@(private)
fs_handle_statfs :: proc(d: ^FS_Device, qs: ^FS_Queue_State) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if !d.inodes.used[0] || d.inodes.host_fd[0] < 0 {
		return 0, -LINUX_EIO
	}
	stv: posix.statvfs_t
	if posix.fstatvfs(d.inodes.host_fd[0], &stv) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	out := qs.resp_buf[:FUSE_STATFS_OUT_SIZE]
	for i in 0 ..< len(out) {
		out[i] = 0
	}
	bsize := u32(stv.f_bsize) if stv.f_bsize > 0 else u32(4096)
	frsize := u32(stv.f_frsize) if stv.f_frsize > 0 else bsize
	namelen := u32(stv.f_namemax) if stv.f_namemax > 0 else u32(255)
	endian.put_u64(out[0:8], .Little, u64(stv.f_blocks))
	endian.put_u64(out[8:16], .Little, u64(stv.f_bfree))
	endian.put_u64(out[16:24], .Little, u64(stv.f_bavail))
	endian.put_u64(out[24:32], .Little, u64(stv.f_files))
	endian.put_u64(out[32:40], .Little, u64(stv.f_ffree))
	endian.put_u32(out[40:44], .Little, bsize)
	endian.put_u32(out[44:48], .Little, namelen)
	endian.put_u32(out[48:52], .Little, frsize)
	return FUSE_STATFS_OUT_SIZE, 0
}

@(private)
fs_handle_access :: proc(d: ^FS_Device, node_id: u64, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if len(body) < 8 {
		return 0, -LINUX_EINVAL
	}
	mask, _ := endian.get_u32(body[0:4], .Little)
	if d.read_only && (mask & 2) != 0 {
		return 0, -LINUX_EROFS
	}
	slot := fs_find_inode(d, node_id)
	if slot < 0 {
		return 0, -LINUX_ENOENT
	}
	// Never follow symlinks on the host filesystem during FUSE_ACCESS.
	if d.inodes.is_symlink[slot] {
		return 0, 0
	}
	amode: posix.Mode_Flags
	if (mask & 4) != 0 { amode += {.R_OK} }
	if (mask & 2) != 0 { amode += {.W_OK} }
	if (mask & 1) != 0 { amode += {.X_OK} }
	if slot == 0 {
		if d.single_file {
			if (mask & 2) != 0 {
				return 0, -LINUX_EROFS
			}
			return 0, 0
		}
		if posix.faccessat(d.inodes.host_fd[0], ".", amode, {}) != .OK {
			return 0, -darwin_errno_to_linux(posix.errno())
		}
		return 0, 0
	}
	pslot := fs_find_inode(d, d.inodes.parent_id[slot])
	if pslot < 0 || d.inodes.host_fd[pslot] < 0 || d.inodes.name_len[slot] == 0 {
		return 0, -LINUX_ENOENT
	}
	if d.inodes.host_fd[slot] >= 0 && !d.inodes.is_dir[slot] {
		d.inodes.anchor_recent[slot] = true
	}
	cname := cstring(&d.inodes.name[slot][0])
	// Guard against symlink/inode replacement TOCTOU: verify (dev, ino) match and never follow symlinks.
	st: posix.stat_t
	if posix.fstatat(d.inodes.host_fd[pslot], cname, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	if st.st_dev != d.inodes.dev[slot] || st.st_ino != d.inodes.ino[slot] {
		return 0, -LINUX_ESTALE
	}
	if posix.S_ISLNK(st.st_mode) {
		return 0, 0
	}
	if posix.faccessat(d.inodes.host_fd[pslot], cname, amode, {.SYMLINK_NOFOLLOW}) != .OK {
		e := posix.errno()
		if e == .EINVAL {
			// Darwin's faccessat rejects AT_SYMLINK_NOFOLLOW; evaluate mode bits from lstat
			// without ever dereferencing symlinks on the host.
			mode := u32(transmute(u16)st.st_mode)
			if (mask & 4) != 0 && (mode & 0o444) == 0 {
				return 0, -LINUX_EACCES
			}
			if (mask & 2) != 0 && (mode & 0o222) == 0 {
				return 0, -LINUX_EACCES
			}
			if (mask & 1) != 0 && (mode & 0o111) == 0 {
				return 0, -LINUX_EACCES
			}
			return 0, 0
		}
		return 0, -darwin_errno_to_linux(e)
	}
	return 0, 0
}

@(private)
fs_handle_lseek :: proc(d: ^FS_Device, qs: ^FS_Queue_State, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if len(body) < 24 {
		return 0, -LINUX_EINVAL
	}
	fh, _ := endian.get_u64(body[0:8], .Little)
	off, _ := endian.get_u64(body[8:16], .Little)
	linux_whence, _ := endian.get_u32(body[16:20], .Little)

	hslot := fs_find_handle(d, fh)
	if hslot < 0 || d.handles.is_dir[hslot] || d.handles.host_fd[hslot] < 0 {
		return 0, -LINUX_EBADF
	}

	// Linux SEEK_DATA=3, SEEK_HOLE=4 are swapped vs Darwin SEEK_HOLE=3, SEEK_DATA=4!
	darwin_whence: posix.Whence
	switch linux_whence {
	case 0: darwin_whence = .SET
	case 1: darwin_whence = .CUR
	case 2: darwin_whence = .END
	case 3: darwin_whence = posix.Whence(4) // Darwin SEEK_DATA
	case 4: darwin_whence = posix.Whence(3) // Darwin SEEK_HOLE
	case:
		return 0, -LINUX_EINVAL
	}

	res := posix.lseek(d.handles.host_fd[hslot], posix.off_t(off), darwin_whence)
	if res < 0 {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	endian.put_u64(qs.resp_buf[0:8], .Little, u64(res))
	return 8, 0
}

@(private)
fs_handle_fallocate :: proc(d: ^FS_Device, body: []u8) -> (resp_len: int, err: i32) {
	sync.mutex_lock(&d.table_mu)
	defer sync.mutex_unlock(&d.table_mu)
	if d.read_only {
		return 0, -LINUX_EROFS
	}
	if len(body) < 32 {
		return 0, -LINUX_EINVAL
	}
	fh, _ := endian.get_u64(body[0:8], .Little)
	off, _ := endian.get_u64(body[8:16], .Little)
	length, _ := endian.get_u64(body[16:24], .Little)
	mode, _ := endian.get_u32(body[24:28], .Little)

	if mode != 0 {
		return 0, -LINUX_EOPNOTSUPP
	}
	hslot := fs_find_handle(d, fh)
	if hslot < 0 || d.handles.is_dir[hslot] || d.handles.host_fd[hslot] < 0 {
		return 0, -LINUX_EBADF
	}
	if length > max(u64) - off {
		return 0, -LINUX_EFBIG
	}
	target := off + length
	st: posix.stat_t
	if posix.fstat(d.handles.host_fd[hslot], &st) != .OK {
		return 0, -darwin_errno_to_linux(posix.errno())
	}
	if i64(target) > i64(st.st_size) {
		if posix.ftruncate(d.handles.host_fd[hslot], posix.off_t(target)) != .OK {
			return 0, -darwin_errno_to_linux(posix.errno())
		}
	}
	return 0, 0
}

// =============================================================================
// Virtqueue Request Dispatch & Batch Draining
// =============================================================================

@(private)
fs_dispatch_request :: proc(
	d: ^FS_Device,
	queue_idx: int,
	qs: ^FS_Queue_State,
	q: ^Queue,
	gmem: Guest_Mem,
	is_hiprio: bool,
	batch_bytes_read: ^u64,
	batch_bytes_writ: ^u64,
) -> (used_len: u32, ok: bool) {
	in_hdr: [FUSE_IN_HEADER_SIZE]u8
	got, rok := fs_chain_read_bytes(q, gmem, 0, in_hdr[:])
	if !rok || got < FUSE_IN_HEADER_SIZE {
		return 0, false
	}
	in_len, _ := endian.get_u32(in_hdr[0:4], .Little)
	opcode, _ := endian.get_u32(in_hdr[4:8], .Little)
	unique, _ := endian.get_u64(in_hdr[8:16], .Little)
	nodeid, _ := endian.get_u64(in_hdr[16:24], .Little)
	req_uid, _ := endian.get_u32(in_hdr[24:28], .Little)
	req_gid, _ := endian.get_u32(in_hdr[28:32], .Little)

	if in_len < FUSE_IN_HEADER_SIZE {
		return 0, false
	}

	// Fast paths for READ / WRITE: zero-copy direct pread/pwrite on guest RAM slices.
	if opcode == FUSE_READ {
		rd_in: [40]u8
		rc, ok_r := fs_chain_read_bytes(q, gmem, FUSE_IN_HEADER_SIZE, rd_in[:])
		if !ok_r {
			return 0, false
		}
		return fs_handle_read(d, qs, q, gmem, unique, rd_in[:rc], batch_bytes_read)
	}
	if opcode == FUSE_WRITE {
		wr_in: [40]u8
		wc, ok_w := fs_chain_read_bytes(q, gmem, FUSE_IN_HEADER_SIZE, wr_in[:])
		if !ok_w {
			return 0, false
		}
		return fs_handle_write(d, qs, q, gmem, unique, wr_in[:wc], batch_bytes_writ)
	}

	// All metadata / hiprio opcodes copy into pre-allocated per-queue qs.req_buf (zero allocs).
	body_len := int(in_len) - FUSE_IN_HEADER_SIZE
	if body_len > FS_REQ_BUF_SIZE {
		return fs_write_reply(q, gmem, unique, -LINUX_EINVAL, nil)
	}
	body: []u8 = nil
	if body_len > 0 {
		bc, bok := fs_chain_read_bytes(q, gmem, FUSE_IN_HEADER_SIZE, qs.req_buf[:body_len])
		if !bok || bc < body_len {
			return 0, false
		}
		body = qs.req_buf[:body_len]
	}

	// No-reply hiprio opcodes
	switch opcode {
	case FUSE_FORGET:
		if len(body) >= 8 {
			nlookup, _ := endian.get_u64(body[0:8], .Little)
			sync.mutex_lock(&d.table_mu)
			fd := fs_forget_inode_locked(d, nodeid, nlookup)
			sync.mutex_unlock(&d.table_mu)
			if fd >= 0 {
				_ = posix.close(fd)
			}
		}
		return 0, true
	case FUSE_BATCH_FORGET:
		if len(body) >= 8 {
			count, _ := endian.get_u32(body[0:4], .Little)
			off := 8
			// Close released anchor FDs in small batches outside table_mu.
			to_close: [64]posix.FD
			n_close := 0
			sync.mutex_lock(&d.table_mu)
			for _ in u32(0) ..< count {
				if off + 16 > len(body) {
					break
				}
				nid, _ := endian.get_u64(body[off : off + 8], .Little)
				nlk, _ := endian.get_u64(body[off + 8 : off + 16], .Little)
				if fd := fs_forget_inode_locked(d, nid, nlk); fd >= 0 {
					to_close[n_close] = fd
					n_close += 1
					if n_close == len(to_close) {
						sync.mutex_unlock(&d.table_mu)
						for ci in 0 ..< n_close {
							_ = posix.close(to_close[ci])
						}
						n_close = 0
						sync.mutex_lock(&d.table_mu)
					}
				}
				off += 16
			}
			sync.mutex_unlock(&d.table_mu)
			for ci in 0 ..< n_close {
				_ = posix.close(to_close[ci])
			}
		}
		return 0, true
	case FUSE_INTERRUPT:
		return 0, true
	}

	resp_len := 0
	err: i32 = 0

	switch opcode {
	case FUSE_INIT:
		resp_len, err = fs_handle_init(d, qs, body)
	case FUSE_DESTROY:
		// Synchronize against all other queues in canonical ascending lock order so no
		// concurrent request holds an active FD/DIR* pin while we close non-root state.
		saved_chain := q.chain
		sync.mutex_unlock(&d.q_states[queue_idx].mu)
		fs_lock_all_queues(d)
		sync.mutex_lock(&d.table_mu)
		fs_close_non_root_state(d)
		sync.mutex_unlock(&d.table_mu)
		sync.atomic_store(&d.initialized, false)
		for j := len(d.q_states) - 1; j >= 0; j -= 1 {
			if j != queue_idx {
				sync.mutex_unlock(&d.q_states[j].mu)
			}
		}
		q.chain = saved_chain
		if !q.ready {
			return 0, false
		}
	case FUSE_LOOKUP:
		resp_len, err = fs_handle_lookup(d, qs, nodeid, body)
	case FUSE_GETATTR:
		resp_len, err = fs_handle_getattr(d, qs, nodeid, body)
	case FUSE_SETATTR:
		resp_len, err = fs_handle_setattr(d, qs, nodeid, body)
	case FUSE_READLINK:
		resp_len, err = fs_handle_readlink(d, qs, nodeid)
	case FUSE_OPEN:
		resp_len, err = fs_handle_open(d, qs, nodeid, body)
	case FUSE_CREATE:
		resp_len, err = fs_handle_create(d, qs, nodeid, req_uid, req_gid, body)
	case FUSE_FLUSH:
		if d.cache_mode {
			// Per Linux fs/fuse/file.c, returning -ENOSYS sets fc->no_flush=1 so the kernel
			// skips FUSE_FLUSH VM-exits on every subsequent close() for cache mounts.
			err = -LINUX_ENOSYS
		} else if len(body) >= 8 {
			fh, _ := endian.get_u64(body[0:8], .Little)
			sync.mutex_lock(&d.table_mu)
			found := fs_find_handle(d, fh) >= 0
			sync.mutex_unlock(&d.table_mu)
			if !found {
				err = -LINUX_EBADF
			}
		}
	case FUSE_RELEASE:
		if len(body) >= 8 {
			fh, _ := endian.get_u64(body[0:8], .Little)
			fs_release_handle(d, fh)
		}
	case FUSE_FSYNC, FUSE_FSYNCDIR:
		if len(body) >= 8 {
			fh, _ := endian.get_u64(body[0:8], .Little)
			sync.mutex_lock(&d.table_mu)
			hslot := fs_find_handle(d, fh)
			if hslot < 0 || d.handles.closing[hslot] {
				sync.mutex_unlock(&d.table_mu)
				err = -LINUX_EBADF
			} else if d.cache_mode || (d.single_file && opcode == FUSE_FSYNCDIR && d.handles.is_dir[hslot]) {
				sync.mutex_unlock(&d.table_mu)
				err = 0
			} else if d.handles.host_fd[hslot] < 0 {
				sync.mutex_unlock(&d.table_mu)
				err = -LINUX_EBADF
			} else {
				sync_fd := d.handles.host_fd[hslot]
				d.handles.in_flight[hslot] += 1
				sync.mutex_unlock(&d.table_mu)
				if posix.fsync(sync_fd) != .OK {
					err = -darwin_errno_to_linux(posix.errno())
				}
				fs_unpin_handle(d, hslot)
			}
		}
	case FUSE_OPENDIR:
		resp_len, err = fs_handle_opendir(d, qs, nodeid)
	case FUSE_READDIR:
		max_cap := max(fs_chain_total_writable(q) - FUSE_OUT_HEADER_SIZE, 0)
		resp_len, err = fs_handle_readdir(d, qs, nodeid, body, false, max_cap)
	case FUSE_READDIRPLUS:
		max_cap := max(fs_chain_total_writable(q) - FUSE_OUT_HEADER_SIZE, 0)
		resp_len, err = fs_handle_readdir(d, qs, nodeid, body, true, max_cap)
	case FUSE_RELEASEDIR:
		if len(body) >= 8 {
			fh, _ := endian.get_u64(body[0:8], .Little)
			fs_release_handle(d, fh)
		}
	case FUSE_MKDIR:
		resp_len, err = fs_handle_mkdir(d, qs, nodeid, req_uid, req_gid, body)
	case FUSE_UNLINK:
		resp_len, err = fs_handle_unlink(d, nodeid, body, false)
	case FUSE_RMDIR:
		resp_len, err = fs_handle_unlink(d, nodeid, body, true)
	case FUSE_RENAME:
		resp_len, err = fs_handle_rename(d, nodeid, body, false)
	case FUSE_RENAME2:
		resp_len, err = fs_handle_rename(d, nodeid, body, true)
	case FUSE_SYMLINK:
		resp_len, err = fs_handle_symlink(d, qs, nodeid, req_uid, req_gid, body)
	case FUSE_LINK:
		resp_len, err = fs_handle_link(d, qs, nodeid, body)
	case FUSE_STATFS:
		resp_len, err = fs_handle_statfs(d, qs)
	case FUSE_ACCESS:
		resp_len, err = fs_handle_access(d, nodeid, body)
	case FUSE_LSEEK:
		resp_len, err = fs_handle_lseek(d, qs, body)
	case FUSE_FALLOCATE:
		resp_len, err = fs_handle_fallocate(d, body)
	case FUSE_MKNOD, FUSE_SETXATTR, FUSE_REMOVEXATTR:
		err = -LINUX_EROFS if d.read_only else -LINUX_ENOSYS
	case:
		err = -LINUX_ENOSYS
	}

	resp_slice: []u8 = qs.resp_buf[:resp_len] if (err == 0 && resp_len > 0) else nil
	return fs_write_reply(q, gmem, unique, err, resp_slice)
}

// Lock-safe MMIO register accessors: MMIO_QUEUE_NOTIFY bypasses irq_mu so multi-queue
// vCPU kicks run completely in parallel without serializing on a single device mutex.
fs_mmio_read :: proc(d: ^FS_Device, offset: u64, access_bytes: u64) -> u64 {
	sync.mutex_lock(&d.irq_mu)
	val := mmio_read(&d.transport, offset, access_bytes)
	sync.mutex_unlock(&d.irq_mu)
	return val
}

fs_mmio_write :: proc(d: ^FS_Device, offset: u64, value: u64, access_bytes: u64, gmem: Guest_Mem) {
	if offset == MMIO_QUEUE_NOTIFY {
		if (sync.atomic_load(&d.transport.status) & STATUS_DRIVER_OK) == 0 {
			return
		}
		q_idx := int(u32(value))
		if q_idx >= 0 && q_idx < int(d.transport.num_queues) {
			_ = fs_handle_kick(d, q_idx, gmem)
		}
		return
	}
	needs_queue_quiesce := false
	switch offset {
	case MMIO_STATUS,
	     MMIO_QUEUE_SEL,
	     MMIO_QUEUE_NUM,
	     MMIO_QUEUE_READY,
	     MMIO_QUEUE_DESC_LOW,
	     MMIO_QUEUE_DESC_HIGH,
	     MMIO_QUEUE_DRIVER_LOW,
	     MMIO_QUEUE_DRIVER_HIGH,
	     MMIO_QUEUE_DEVICE_LOW,
	     MMIO_QUEUE_DEVICE_HIGH:
		needs_queue_quiesce = true
	}
	if needs_queue_quiesce {
		fs_lock_all_queues(d)
		defer fs_unlock_all_queues(d)
	}
	sync.mutex_lock(&d.irq_mu)
	q_idx, kicked := mmio_write(&d.transport, offset, value, access_bytes)
	if offset == MMIO_STATUS && u32(value) == 0 {
		sync.mutex_lock(&d.table_mu)
		fs_close_non_root_state(d)
		sync.mutex_unlock(&d.table_mu)
		sync.atomic_store(&d.initialized, false)
	}
	sync.mutex_unlock(&d.irq_mu)
	if kicked {
		_ = fs_handle_kick(d, q_idx, gmem)
	}
}

// Drains the specified virtio-fs virtqueue (0 = hiprio, 1..N = request) in one batch
// and coalesces at most one GICv3 SPI interrupt. Zero heap allocations.
fs_handle_kick :: proc(d: ^FS_Device, queue_idx: int, gmem: Guest_Mem) -> int {
	if queue_idx < 0 || queue_idx >= int(d.transport.num_queues) || queue_idx >= len(d.q_states) {
		return 0
	}
	qs := &d.q_states[queue_idx]
	sync.mutex_lock(&qs.mu)
	defer sync.mutex_unlock(&qs.mu)

	if (sync.atomic_load(&d.transport.status) & STATUS_DRIVER_OK) == 0 {
		return 0
	}
	q := &d.transport.queues[queue_idx]
	if !q.ready || q.size == 0 {
		return 0
	}
	event_idx := mmio_has_feature(&d.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx
	is_hiprio := queue_idx == FS_QUEUE_HIPRIO
	processed := 0
	batch_reqs: u64 = 0
	batch_hiprio: u64 = 0
	batch_errors: u64 = 0
	batch_bytes_read: u64 = 0
	batch_bytes_writ: u64 = 0
	max_chains := int(q.size)

	for drained := 0; drained < max_chains; drained += 1 {
		if !q.ready {
			break
		}
		has_item, valid := queue_pop(q, gmem, event_idx)
		if !has_item {
			break
		}
		if !valid || q.chain.count == 0 {
			batch_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}

		if is_hiprio {
			batch_hiprio += 1
		} else {
			batch_reqs += 1
		}
		used_len, ok := fs_dispatch_request(d, queue_idx, qs, q, gmem, is_hiprio, &batch_bytes_read, &batch_bytes_writ)
		if !ok {
			batch_errors += 1
			if !q.ready {
				break
			}
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}
		_ = queue_push_used(q, gmem, q.chain.head_idx, used_len)
		processed += 1
	}

	_ = sync.atomic_add(&d.stats.kicks, 1)
	if batch_reqs > 0 { _ = sync.atomic_add(&d.stats.requests, batch_reqs) }
	if batch_hiprio > 0 { _ = sync.atomic_add(&d.stats.hiprio_ops, batch_hiprio) }
	if batch_bytes_read > 0 { _ = sync.atomic_add(&d.stats.bytes_read, batch_bytes_read) }
	if batch_bytes_writ > 0 { _ = sync.atomic_add(&d.stats.bytes_writ, batch_bytes_writ) }
	if batch_errors > 0 { _ = sync.atomic_add(&d.stats.errors, batch_errors) }

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		_ = sync.atomic_add(&d.stats.irqs, 1)
		sync.mutex_lock(&d.irq_mu)
		mmio_raise_irq(&d.transport, IRQ_USED_BUFFER)
		sync.mutex_unlock(&d.irq_mu)
	}
	return processed
}
