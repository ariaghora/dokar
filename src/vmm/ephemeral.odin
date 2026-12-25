package vmm

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"

foreign import libsystem_ephem "system:System.framework"

@(default_calling_convention = "c")
foreign libsystem_ephem {
	clonefile  :: proc(src: cstring, dst: cstring, flags: u32) -> c.int ---
	arc4random :: proc() -> u32 ---
}

Clone_Fn :: #type proc "c" (src: cstring, dst: cstring, flags: u32) -> c.int

Ephemeral_Rootfs :: struct {
	path:         string,
	is_clone:     bool,
	use_overlay:  bool,
	signal_armed: bool,
	persistent:   bool,
	active:       bool,
}

@(private)
MAX_CLEANUP_PATH :: 1024

@(private)
g_cleanup_path_buf: [MAX_CLEANUP_PATH]u8

@(private)
g_cleanup_path_active: bool

@(private)
g_extra_cleanup_path_buf: [MAX_CLEANUP_PATH]u8

@(private)
g_extra_cleanup_path_active: bool

@(private)
g_exec_sock_cleanup_buf: [MAX_CLEANUP_PATH]u8

@(private)
g_exec_sock_cleanup_active: bool

@(private)
g_stats_cleanup_buf: [MAX_CLEANUP_PATH]u8

@(private)
g_stats_cleanup_active: bool

@(private)
g_ephemeral_tmp_seq: u64

@(private)
ephemeral_register_signal_cleanup :: proc(path: string) {
	if len(path) == 0 || len(path) >= MAX_CLEANUP_PATH {
		return
	}
	sync.atomic_store(&g_cleanup_path_active, false)
	copy(g_cleanup_path_buf[:len(path)], transmute([]u8)path)
	g_cleanup_path_buf[len(path)] = 0
	sync.atomic_store(&g_cleanup_path_active, true)
	sync_signal_handlers()
}

@(private)
ephemeral_unregister_signal_cleanup :: proc() {
	sync.atomic_store(&g_cleanup_path_active, false)
	sync_signal_handlers()
}

register_extra_signal_cleanup :: proc(path: string) {
	if len(path) == 0 || len(path) >= MAX_CLEANUP_PATH {
		return
	}
	sync.atomic_store(&g_extra_cleanup_path_active, false)
	copy(g_extra_cleanup_path_buf[:len(path)], transmute([]u8)path)
	g_extra_cleanup_path_buf[len(path)] = 0
	sync.atomic_store(&g_extra_cleanup_path_active, true)
	sync_signal_handlers()
}

unregister_extra_signal_cleanup :: proc() {
	sync.atomic_store(&g_extra_cleanup_path_active, false)
	sync_signal_handlers()
}

register_exec_sock_signal_cleanup :: proc(path: string) {
	if len(path) == 0 || len(path) >= MAX_CLEANUP_PATH {
		return
	}
	sync.atomic_store(&g_exec_sock_cleanup_active, false)
	copy(g_exec_sock_cleanup_buf[:len(path)], transmute([]u8)path)
	g_exec_sock_cleanup_buf[len(path)] = 0
	sync.atomic_store(&g_exec_sock_cleanup_active, true)
	sync_signal_handlers()
}

unregister_exec_sock_signal_cleanup :: proc() {
	sync.atomic_store(&g_exec_sock_cleanup_active, false)
	sync_signal_handlers()
}

register_stats_signal_cleanup :: proc(path: string) {
	if len(path) == 0 || len(path) >= MAX_CLEANUP_PATH {
		return
	}
	sync.atomic_store(&g_stats_cleanup_active, false)
	copy(g_stats_cleanup_buf[:len(path)], transmute([]u8)path)
	g_stats_cleanup_buf[len(path)] = 0
	sync.atomic_store(&g_stats_cleanup_active, true)
	sync_signal_handlers()
}

unregister_stats_signal_cleanup :: proc() {
	sync.atomic_store(&g_stats_cleanup_active, false)
	sync_signal_handlers()
}

@(private)
ensure_dir_all :: proc(dir: string) -> bool {
	if len(dir) == 0 {
		return false
	}
	if os.is_dir(dir) {
		return true
	}
	trimmed := strings.trim_right(dir, "/")
	if len(trimmed) == 0 {
		return os.is_dir("/")
	}
	cbuf: [MAX_CLEANUP_PATH]u8
	for i := 1; i < len(trimmed); i += 1 {
		if trimmed[i] == '/' {
			sub := trimmed[:i]
			if !os.is_dir(sub) {
				if len(sub) < len(cbuf) {
					copy(cbuf[:len(sub)], sub)
					cbuf[len(sub)] = 0
					_ = posix.mkdir(cstring(&cbuf[0]), {.IRUSR, .IWUSR, .IXUSR})
				} else {
					_ = os.make_directory(sub)
				}
			}
		}
	}
	if len(trimmed) < len(cbuf) {
		copy(cbuf[:len(trimmed)], trimmed)
		cbuf[len(trimmed)] = 0
		if !os.is_dir(trimmed) {
			_ = posix.mkdir(cstring(&cbuf[0]), {.IRUSR, .IWUSR, .IXUSR})
		}
		_ = posix.chmod(cstring(&cbuf[0]), {.IRUSR, .IWUSR, .IXUSR})
	} else if !os.is_dir(trimmed) {
		_ = os.make_directory(trimmed)
	}
	return os.is_dir(trimmed)
}

ephemeral_prepare_with :: proc(
	src_path: string,
	run_dir: string,
	clone_fn: Clone_Fn,
	register_signal := true,
	allocator := context.allocator,
) -> (ephem: Ephemeral_Rootfs, ok: bool) {
	if len(src_path) == 0 {
		return {}, false
	}

	if clone_fn != nil && len(run_dir) > 0 && ensure_dir_all(run_dir) {
		src_cstr := strings.clone_to_cstring(src_path, context.temp_allocator)
		defer delete(src_cstr, context.temp_allocator)

		pid := posix.getpid()
		trimmed_dir := strings.trim_right(run_dir, "/")
		if len(trimmed_dir) == 0 {
			trimmed_dir = "/"
		}

		for _ in 0 ..< 4 {
			seq := sync.atomic_add(&g_ephemeral_tmp_seq, 1) + 1
			r1 := arc4random()
			r2 := arc4random()
			dst_path: string
			if trimmed_dir == "/" {
				dst_path = fmt.aprintf("/ephemeral-%d-%d-%08x%08x.img", pid, seq, r1, r2, allocator = allocator)
			} else {
				dst_path = fmt.aprintf("%s/ephemeral-%d-%d-%08x%08x.img", trimmed_dir, pid, seq, r1, r2, allocator = allocator)
			}
			dst_cstr := strings.clone_to_cstring(dst_path, context.temp_allocator)
			rc := clone_fn(src_cstr, dst_cstr, 0)
			if rc == 0 {
				_ = posix.chmod(dst_cstr, {.IRUSR, .IWUSR})
			}
			delete(dst_cstr, context.temp_allocator)

			if rc == 0 {
				if register_signal {
					ephemeral_register_signal_cleanup(dst_path)
				}
				return Ephemeral_Rootfs{
					path         = dst_path,
					is_clone     = true,
					use_overlay  = false,
					signal_armed = register_signal,
					active       = true,
				}, true
			}
			err := posix.errno()
			delete(dst_path, allocator)
			if err != .EEXIST {
				break
			}
		}
	}

	// Automatic fallback: attach base image read-only and let guest /init mount overlayfs + tmpfs.
	return Ephemeral_Rootfs{
		path         = strings.clone(src_path, allocator),
		is_clone     = false,
		use_overlay  = true,
		signal_armed = false,
		active       = true,
	}, true
}

ephemeral_prepare :: proc(
	src_path: string,
	run_dir: string,
	force_overlay := false,
	allocator := context.allocator,
) -> (ephem: Ephemeral_Rootfs, ok: bool) {
	if force_overlay {
		return ephemeral_prepare_with(src_path, run_dir, nil, true, allocator)
	}
	return ephemeral_prepare_with(src_path, run_dir, clonefile, true, allocator)
}

// Clones src_path to an explicit persistent destination path (e.g. $DOKAR_HOME/containers/<id>/rootfs.img)
// via APFS clonefile CoW without arming auto-deletion on exit. Falls back to overlayfs if cloning fails.
clone_rootfs_to_path_with :: proc(
	src_path: string,
	dst_path: string,
	clone_fn: Clone_Fn,
	allocator := context.allocator,
) -> (ephem: Ephemeral_Rootfs, ok: bool) {
	if len(src_path) == 0 {
		return {}, false
	}

	if clone_fn != nil && len(dst_path) > 0 {
		slash := strings.last_index_byte(dst_path, '/')
		parent := dst_path[:slash] if slash > 0 else "/"
		if ensure_dir_all(parent) {
			if os.is_file(dst_path) {
				_ = os.remove(dst_path)
			}
			src_cstr := strings.clone_to_cstring(src_path, context.temp_allocator)
			dst_cstr := strings.clone_to_cstring(dst_path, context.temp_allocator)
			rc := clone_fn(src_cstr, dst_cstr, 0)
			if rc == 0 {
				_ = posix.chmod(dst_cstr, {.IRUSR, .IWUSR})
			}
			delete(src_cstr, context.temp_allocator)
			delete(dst_cstr, context.temp_allocator)

			if rc == 0 {
				return Ephemeral_Rootfs{
					path         = strings.clone(dst_path, allocator),
					is_clone     = true,
					use_overlay  = false,
					signal_armed = false,
					persistent   = true,
					active       = true,
				}, true
			}
		}
	}

	return Ephemeral_Rootfs{
		path         = strings.clone(src_path, allocator),
		is_clone     = false,
		use_overlay  = true,
		signal_armed = false,
		persistent   = false,
		active       = true,
	}, true
}

clone_rootfs_to_path :: proc(
	src_path: string,
	dst_path: string,
	force_overlay := false,
	allocator := context.allocator,
) -> (ephem: Ephemeral_Rootfs, ok: bool) {
	if force_overlay {
		return clone_rootfs_to_path_with(src_path, dst_path, nil, allocator)
	}
	return clone_rootfs_to_path_with(src_path, dst_path, clonefile, allocator)
}

ephemeral_cleanup :: proc(ephem: ^Ephemeral_Rootfs, allocator := context.allocator) {
	if !ephem.active {
		return
	}
	if ephem.signal_armed {
		ephemeral_unregister_signal_cleanup()
		ephem.signal_armed = false
	}
	if ephem.is_clone && !ephem.persistent && len(ephem.path) > 0 {
		_ = os.remove(ephem.path)
	}
	if len(ephem.path) > 0 {
		delete(ephem.path, allocator)
		ephem.path = ""
	}
	ephem.is_clone = false
	ephem.use_overlay = false
	ephem.persistent = false
	ephem.active = false
}
