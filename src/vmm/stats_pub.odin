package vmm

import "core:c"
import "core:encoding/endian"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "../virtio"

STATS_SNAPSHOT_MAGIC   :: u32(0x54534B44) // "DKST" little-endian
STATS_SNAPSHOT_VERSION :: u32(1)
STATS_SNAPSHOT_SIZE    :: 64

STATS_POLL_ACTIVE_MS :: 500
STATS_POLL_IDLE_MS   :: 1000

// Fixed-size daemonless container I/O stats snapshot published atomically to
// $DOKAR_HOME/run/stats/<id>.stats. Host CPU % and physical memory footprint
// (ri_phys_footprint) are queried directly by `dokar stats` via proc_pid_rusage.
Stats_Snapshot :: struct {
	pid:             i32,
	net_rx_bytes:    u64,
	net_tx_bytes:    u64,
	blk_read_bytes:  u64,
	blk_write_bytes: u64,
	updated_unix_ns: i64,
}

@(private = "file")
stats_fnv1a_64 :: proc(data: []u8) -> u64 {
	h := u64(14695981039346656037)
	for b in data {
		h ~= u64(b)
		h *= 1099511628211
	}
	return h
}

stats_snapshot_encode :: proc(snap: Stats_Snapshot, dst: ^[STATS_SNAPSHOT_SIZE]u8) {
	endian.put_u32(dst[0:4], .Little, STATS_SNAPSHOT_MAGIC)
	endian.put_u32(dst[4:8], .Little, STATS_SNAPSHOT_VERSION)
	endian.put_u32(dst[8:12], .Little, u32(snap.pid))
	endian.put_u32(dst[12:16], .Little, 0)
	endian.put_u64(dst[16:24], .Little, snap.net_rx_bytes)
	endian.put_u64(dst[24:32], .Little, snap.net_tx_bytes)
	endian.put_u64(dst[32:40], .Little, snap.blk_read_bytes)
	endian.put_u64(dst[40:48], .Little, snap.blk_write_bytes)
	endian.put_u64(dst[48:56], .Little, u64(snap.updated_unix_ns))
	checksum := stats_fnv1a_64(dst[0:56])
	endian.put_u64(dst[56:64], .Little, checksum)
}

stats_snapshot_decode :: proc(src: []u8) -> (snap: Stats_Snapshot, ok: bool) {
	if len(src) != STATS_SNAPSHOT_SIZE {
		return {}, false
	}
	magic, _ := endian.get_u32(src[0:4], .Little)
	ver, _ := endian.get_u32(src[4:8], .Little)
	if magic != STATS_SNAPSHOT_MAGIC || ver != STATS_SNAPSHOT_VERSION {
		return {}, false
	}
	expected_sum, _ := endian.get_u64(src[56:64], .Little)
	if stats_fnv1a_64(src[0:56]) != expected_sum {
		return {}, false
	}
	pid_u, _ := endian.get_u32(src[8:12], .Little)
	net_rx, _ := endian.get_u64(src[16:24], .Little)
	net_tx, _ := endian.get_u64(src[24:32], .Little)
	blk_r, _ := endian.get_u64(src[32:40], .Little)
	blk_w, _ := endian.get_u64(src[40:48], .Little)
	ts_u, _ := endian.get_u64(src[48:56], .Little)
	return Stats_Snapshot{
		pid             = i32(pid_u),
		net_rx_bytes    = net_rx,
		net_tx_bytes    = net_tx,
		blk_read_bytes  = blk_r,
		blk_write_bytes = blk_w,
		updated_unix_ns = i64(ts_u),
	}, true
}

// Atomically writes a fixed 64-byte stats snapshot using write-to-tmp + rename.
// Zero heap allocations.
stats_snapshot_write_atomic_cstr :: proc(stats_cstr: cstring, tmp_cstr: cstring, snap: Stats_Snapshot) -> bool {
	buf: [STATS_SNAPSHOT_SIZE]u8
	stats_snapshot_encode(snap, &buf)

	fd := posix.open(tmp_cstr, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		return false
	}

	off := 0
	for off < STATS_SNAPSHOT_SIZE {
		n := posix.write(fd, &buf[off], c.size_t(STATS_SNAPSHOT_SIZE - off))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			posix.close(fd)
			_ = posix.unlink(tmp_cstr)
			return false
		}
		if n == 0 {
			posix.close(fd)
			_ = posix.unlink(tmp_cstr)
			return false
		}
		off += int(n)
	}
	posix.close(fd)

	if posix.rename(tmp_cstr, stats_cstr) != 0 {
		_ = posix.unlink(tmp_cstr)
		return false
	}
	return true
}

// Convenience wrapper taking Odin path strings (ensures parent directory exists).
stats_snapshot_write_file :: proc(path: string, snap: Stats_Snapshot) -> bool {
	if len(path) == 0 || len(path) + 4 >= MAX_CLEANUP_PATH {
		return false
	}
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		if !ensure_dir_all(path[:slash]) {
			return false
		}
	}
	stats_buf: [MAX_CLEANUP_PATH]u8
	tmp_buf: [MAX_CLEANUP_PATH]u8
	copy(stats_buf[:len(path)], transmute([]u8)path)
	stats_buf[len(path)] = 0
	copy(tmp_buf[:len(path)], transmute([]u8)path)
	tmp_suffix := ".tmp"
	copy(tmp_buf[len(path):len(path) + len(tmp_suffix)], transmute([]u8)tmp_suffix)
	tmp_buf[len(path) + len(tmp_suffix)] = 0
	return stats_snapshot_write_atomic_cstr(cstring(&stats_buf[0]), cstring(&tmp_buf[0]), snap)
}

// Reads and verifies a 64-byte atomic stats snapshot file without heap allocations.
stats_snapshot_read_file :: proc(path: string) -> (snap: Stats_Snapshot, ok: bool) {
	if len(path) == 0 || len(path) >= MAX_CLEANUP_PATH {
		return {}, false
	}
	path_buf: [MAX_CLEANUP_PATH]u8
	copy(path_buf[:len(path)], transmute([]u8)path)
	path_buf[len(path)] = 0

	fd := posix.open(cstring(&path_buf[0]), {.CLOEXEC})
	if fd < 0 {
		return {}, false
	}
	defer posix.close(fd)

	buf: [STATS_SNAPSHOT_SIZE + 1]u8
	got := 0
	for got < len(buf) {
		n := posix.read(fd, &buf[got], c.size_t(len(buf) - got))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return {}, false
		}
		if n == 0 {
			break
		}
		got += int(n)
	}
	if got != STATS_SNAPSHOT_SIZE {
		return {}, false
	}
	return stats_snapshot_decode(buf[:STATS_SNAPSHOT_SIZE])
}

// Zero-hot-path-overhead background stats publisher.
// Reads flat relaxed atomic u64 counters from virtio-blk and virtio-net without
// taking device locks, allocating heap memory, or ever waking guest vCPUs.
// When counters are unchanged (idle container), performs zero disk I/O.
Stats_Publisher :: struct {
	has_blk:         bool,
	blk_dev:         ^virtio.Blk_Device,
	extra_blk_count: int,
	extra_blk_devs:  ^[MAX_EXTRA_BLK_DISKS]virtio.Blk_Device,
	has_net:         bool,
	net_dev:         ^virtio.Net_Device,
	pid:             i32,
	stats_path_buf:  [MAX_CLEANUP_PATH]u8,
	tmp_path_buf:    [MAX_CLEANUP_PATH]u8,
	has_path:        bool,
	signal_armed:    bool,
	wake_pipe:       [2]posix.FD,
	stop:            bool,
	th:              ^thread.Thread,
	started:         bool,
	override_ms:     int, // > 0 overrides poll interval (used by unit tests)
	publish_count:   u64,
}

@(private = "file")
stats_publisher_sample :: proc(p: ^Stats_Publisher) -> Stats_Snapshot {
	blk_read: u64 = 0
	blk_write: u64 = 0
	if p.has_blk && p.blk_dev != nil {
		blk_read += sync.atomic_load_explicit(&p.blk_dev.stats.bytes_read, .Relaxed)
		blk_write += sync.atomic_load_explicit(&p.blk_dev.stats.bytes_written, .Relaxed)
	}
	if p.extra_blk_devs != nil && p.extra_blk_count > 0 {
		cnt := min(p.extra_blk_count, MAX_EXTRA_BLK_DISKS)
		for i in 0 ..< cnt {
			blk_read += sync.atomic_load_explicit(&p.extra_blk_devs[i].stats.bytes_read, .Relaxed)
			blk_write += sync.atomic_load_explicit(&p.extra_blk_devs[i].stats.bytes_written, .Relaxed)
		}
	}

	net_rx: u64 = 0
	net_tx: u64 = 0
	if p.has_net && p.net_dev != nil {
		net_rx = sync.atomic_load_explicit(&p.net_dev.stats.rx_bytes, .Relaxed)
		net_tx = sync.atomic_load_explicit(&p.net_dev.stats.tx_bytes, .Relaxed)
	}

	return Stats_Snapshot{
		pid             = p.pid,
		net_rx_bytes    = net_rx,
		net_tx_bytes    = net_tx,
		blk_read_bytes  = blk_read,
		blk_write_bytes = blk_write,
		updated_unix_ns = time.to_unix_nanoseconds(time.now()),
	}
}

@(private = "file")
stats_publisher_proc :: proc(t: ^thread.Thread) {
	p := (^Stats_Publisher)(t.data)
	drain: [32]u8
	stats_cstr := cstring(&p.stats_path_buf[0])
	tmp_cstr := cstring(&p.tmp_path_buf[0])

	published_once := false
	last_net_rx: u64 = 0
	last_net_tx: u64 = 0
	last_blk_read: u64 = 0
	last_blk_write: u64 = 0
	was_dirty := true

	for !sync.atomic_load(&p.stop) {
		snap := stats_publisher_sample(p)
		changed := !published_once ||
			snap.net_rx_bytes != last_net_rx ||
			snap.net_tx_bytes != last_net_tx ||
			snap.blk_read_bytes != last_blk_read ||
			snap.blk_write_bytes != last_blk_write

		if changed {
			if stats_snapshot_write_atomic_cstr(stats_cstr, tmp_cstr, snap) {
				published_once = true
				last_net_rx = snap.net_rx_bytes
				last_net_tx = snap.net_tx_bytes
				last_blk_read = snap.blk_read_bytes
				last_blk_write = snap.blk_write_bytes
				sync.atomic_add_explicit(&p.publish_count, 1, .Relaxed)
			}
			was_dirty = true
		} else {
			was_dirty = false
		}

		interval_ms := p.override_ms if p.override_ms > 0 else (STATS_POLL_ACTIVE_MS if was_dirty else STATS_POLL_IDLE_MS)
		pfd := posix.pollfd{fd = p.wake_pipe[0], events = {.IN}}
		rc := posix.poll(&pfd, 1, c.int(interval_ms))
		if sync.atomic_load(&p.stop) {
			break
		}
		if rc > 0 {
			rev := pfd.revents
			if .IN in rev {
				for posix.read(p.wake_pipe[0], &drain[0], len(drain)) > 0 {}
			}
			if (.HUP in rev) || (.ERR in rev) || (.NVAL in rev) {
				break
			}
		}
	}
}

stats_publisher_start :: proc(
	p: ^Stats_Publisher,
	stats_path: string,
	has_blk: bool,
	blk_dev: ^virtio.Blk_Device,
	extra_blk_count: int,
	extra_blk_devs: ^[MAX_EXTRA_BLK_DISKS]virtio.Blk_Device,
	has_net: bool,
	net_dev: ^virtio.Net_Device,
	arm_signal := true,
	override_ms: int = 0,
) -> bool {
	p^ = Stats_Publisher{
		has_blk         = has_blk,
		blk_dev         = blk_dev,
		extra_blk_count = extra_blk_count,
		extra_blk_devs  = extra_blk_devs,
		has_net         = has_net,
		net_dev         = net_dev,
		pid             = i32(posix.getpid()),
		wake_pipe       = {-1, -1},
		override_ms     = override_ms,
	}

	if len(stats_path) == 0 || len(stats_path) + 4 >= MAX_CLEANUP_PATH {
		return false
	}
	if slash := strings.last_index_byte(stats_path, '/'); slash > 0 {
		if !ensure_dir_all(stats_path[:slash]) {
			return false
		}
	}

	copy(p.stats_path_buf[:len(stats_path)], transmute([]u8)stats_path)
	p.stats_path_buf[len(stats_path)] = 0
	copy(p.tmp_path_buf[:len(stats_path)], transmute([]u8)stats_path)
	tmp_suffix := ".tmp"
	copy(p.tmp_path_buf[len(stats_path):len(stats_path) + len(tmp_suffix)], transmute([]u8)tmp_suffix)
	p.tmp_path_buf[len(stats_path) + len(tmp_suffix)] = 0
	p.has_path = true

	if posix.pipe(&p.wake_pipe) != .OK {
		return false
	}
	set_fd_nonblock(p.wake_pipe[0])
	set_fd_nonblock(p.wake_pipe[1])

	if arm_signal {
		register_stats_signal_cleanup(stats_path)
		p.signal_armed = true
	}

	p.th = thread.create(stats_publisher_proc)
	if p.th == nil {
		if p.signal_armed {
			unregister_stats_signal_cleanup()
			p.signal_armed = false
		}
		posix.close(p.wake_pipe[0])
		posix.close(p.wake_pipe[1])
		p.wake_pipe = {-1, -1}
		return false
	}
	p.th.data = p
	p.started = true
	thread.start(p.th)
	return true
}

stats_publisher_stop :: proc(p: ^Stats_Publisher) {
	if !p.started {
		return
	}
	sync.atomic_store(&p.stop, true)
	b: u8 = 'S'
	_ = posix.write(p.wake_pipe[1], &b, 1)
	thread.join(p.th)
	thread.destroy(p.th)
	posix.close(p.wake_pipe[0])
	posix.close(p.wake_pipe[1])
	p.wake_pipe = {-1, -1}
	p.started = false
	if p.signal_armed {
		unregister_stats_signal_cleanup()
		p.signal_armed = false
	}
	if p.has_path {
		_ = posix.unlink(cstring(&p.tmp_path_buf[0]))
		_ = posix.unlink(cstring(&p.stats_path_buf[0]))
		p.has_path = false
	}
}
