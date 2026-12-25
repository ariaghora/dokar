package virtio

import "core:c"
import "core:encoding/endian"
import "core:strings"
import "core:sync"
import "core:sys/posix"

foreign import libsystem "system:System.framework"

@(default_calling_convention = "c")
foreign libsystem {
	preadv  :: proc(fd: posix.FD, iov: [^]posix.iovec, iovcnt: c.int, offset: posix.off_t) -> c.ssize_t ---
	pwritev :: proc(fd: posix.FD, iov: [^]posix.iovec, iovcnt: c.int, offset: posix.off_t) -> c.ssize_t ---
	sys_icache_invalidate :: proc(start: rawptr, len: c.size_t) ---
}

// VirtIO block feature bits (VirtIO 1.2 §5.2.3)
VIRTIO_BLK_F_SIZE_MAX :: u64(1) << 1
VIRTIO_BLK_F_SEG_MAX  :: u64(1) << 2
VIRTIO_BLK_F_RO       :: u64(1) << 5
VIRTIO_BLK_F_BLK_SIZE :: u64(1) << 6
VIRTIO_BLK_F_FLUSH    :: u64(1) << 9

// VirtIO block request types (VirtIO 1.2 §5.2.6)
VIRTIO_BLK_T_IN     :: u32(0)
VIRTIO_BLK_T_OUT    :: u32(1)
VIRTIO_BLK_T_FLUSH  :: u32(4)
VIRTIO_BLK_T_GET_ID :: u32(8)

// VirtIO block request status bytes
VIRTIO_BLK_S_OK     :: u8(0)
VIRTIO_BLK_S_IOERR  :: u8(1)
VIRTIO_BLK_S_UNSUPP :: u8(2)

BLK_SECTOR_SIZE :: u64(512)
BLK_QUEUE_SIZE  :: u16(256)
BLK_MAX_SEGS    :: MAX_CHAIN_DESCS - 2
BLK_MAX_SEG_SZ    :: u32(1 << 20) // 1 MiB
BLK_MAX_REQ_BYTES :: u64(BLK_MAX_SEGS) * u64(BLK_MAX_SEG_SZ) // 126 MiB; prevents u32 used-len wrap
BLK_ID_STRING   :: "dokar-blk0"

Blk_Stats :: struct {
	kicks:         u64,
	irqs:          u64,
	reads:         u64,
	writes:        u64,
	flushes:       u64,
	bytes_read:    u64,
	bytes_written: u64,
	io_errors:     u64,
}

// Flat zero-allocation virtio-blk device.
// All scatter-gather iovecs and descriptor scratch buffers live inline.
Blk_Device :: struct {
	transport:  MMIO_Transport,
	fd:         posix.FD,
	owns_fd:    bool,
	image_size: u64,
	read_only:  bool,
	no_fsync:   bool, // Ephemeral build scratch disks: skip NVMe fsync barriers (pwritev stays page-cache coherent)
	iovecs:     [MAX_CHAIN_DESCS]posix.iovec,
	stats:      Blk_Stats,
}

blk_init_fd :: proc(
	b: ^Blk_Device,
	fd: posix.FD,
	image_size: u64,
	read_only: bool,
	owns_fd: bool,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
	no_fsync: bool = false,
) {
	b^ = Blk_Device{
		fd         = fd,
		owns_fd    = owns_fd,
		image_size = image_size,
		read_only  = read_only,
		no_fsync   = no_fsync,
	}

	features := VIRTIO_F_VERSION_1 |
		VIRTIO_RING_F_INDIRECT_DESC |
		VIRTIO_RING_F_EVENT_IDX |
		VIRTIO_BLK_F_SIZE_MAX |
		VIRTIO_BLK_F_SEG_MAX |
		VIRTIO_BLK_F_BLK_SIZE
	if !no_fsync {
		features |= VIRTIO_BLK_F_FLUSH
	}
	if read_only {
		features |= VIRTIO_BLK_F_RO
	}

	q_sizes := [1]u16{BLK_QUEUE_SIZE}
	mmio_init(&b.transport, VIRTIO_ID_BLOCK, features, q_sizes[:], on_irq, irq_ctx)

	sectors := image_size / BLK_SECTOR_SIZE
	endian.put_u64(b.transport.config[0:8], .Little, sectors)
	endian.put_u32(b.transport.config[8:12], .Little, BLK_MAX_SEG_SZ)
	endian.put_u32(b.transport.config[12:16], .Little, u32(BLK_MAX_SEGS))
	endian.put_u32(b.transport.config[16:20], .Little, 0)
	endian.put_u32(b.transport.config[20:24], .Little, u32(BLK_SECTOR_SIZE))
	b.transport.config_len = 24
}

blk_open :: proc(
	b: ^Blk_Device,
	path: string,
	read_only: bool,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
	no_fsync: bool = false,
) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	oflags: posix.O_Flags = {.CLOEXEC} if read_only else {.RDWR, .CLOEXEC}
	fd := posix.open(cpath, oflags)
	if fd < 0 {
		return false
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_size < posix.off_t(BLK_SECTOR_SIZE) {
		posix.close(fd)
		return false
	}
	blk_init_fd(b, fd, u64(st.st_size), read_only, true, on_irq, irq_ctx, no_fsync)
	return true
}

blk_destroy :: proc(b: ^Blk_Device) {
	if b.owns_fd && b.fd >= 0 {
		posix.close(b.fd)
		b.fd = -1
		b.owns_fd = false
	}
}

@(private)
do_preadv_all :: proc(fd: posix.FD, iov: []posix.iovec, total: u64, offset: u64) -> bool {
	done: u64 = 0
	idx := 0
	cur_off := offset
	for done < total && idx < len(iov) {
		n := preadv(fd, &iov[idx], c.int(len(iov) - idx), posix.off_t(cur_off))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		rem := u64(n)
		done += rem
		cur_off += rem
		for idx < len(iov) && rem > 0 {
			seg_len := u64(iov[idx].iov_len)
			if rem >= seg_len {
				rem -= seg_len
				idx += 1
			} else {
				iov[idx].iov_base = rawptr(uintptr(iov[idx].iov_base) + uintptr(rem))
				iov[idx].iov_len = c.size_t(seg_len - rem)
				rem = 0
			}
		}
	}
	return done == total
}

@(private)
do_pwritev_all :: proc(fd: posix.FD, iov: []posix.iovec, total: u64, offset: u64) -> bool {
	done: u64 = 0
	idx := 0
	cur_off := offset
	for done < total && idx < len(iov) {
		n := pwritev(fd, &iov[idx], c.int(len(iov) - idx), posix.off_t(cur_off))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		rem := u64(n)
		done += rem
		cur_off += rem
		for idx < len(iov) && rem > 0 {
			seg_len := u64(iov[idx].iov_len)
			if rem >= seg_len {
				rem -= seg_len
				idx += 1
			} else {
				iov[idx].iov_base = rawptr(uintptr(iov[idx].iov_base) + uintptr(rem))
				iov[idx].iov_len = c.size_t(seg_len - rem)
				rem = 0
			}
		}
	}
	return done == total
}

// Processes all available requests in queue 0 in a single batch and raises at
// most one coalesced SPI completion interrupt. Zero heap allocations.
blk_process_queue :: proc(b: ^Blk_Device, gmem: Guest_Mem) {
	q := &b.transport.queues[0]
	if !q.ready || q.size == 0 {
		return
	}
	b.stats.kicks += 1
	event_idx := mmio_has_feature(&b.transport, VIRTIO_RING_F_EVENT_IDX)
	old_used := q.last_used_idx
	max_chains := int(q.size)

	for drained := 0; drained < max_chains; drained += 1 {
		has_item, valid := queue_pop(q, gmem, event_idx)
		if !has_item {
			break
		}
		if !valid || q.chain.count < 2 {
			b.stats.io_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}

		if (q.chain.flags[0] & VRING_DESC_F_WRITE) != 0 || q.chain.lens[0] < 16 {
			b.stats.io_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}
		hdr_slice, hdr_ok := gpa_to_slice(gmem, q.chain.addrs[0], 16)
		if !hdr_ok {
			b.stats.io_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}

		last := q.chain.count - 1
		if (q.chain.flags[last] & VRING_DESC_F_WRITE) == 0 || q.chain.lens[last] < 1 {
			b.stats.io_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}
		status_slice, st_ok := gpa_to_slice(gmem, q.chain.addrs[last], 1)
		if !st_ok {
			b.stats.io_errors += 1
			_ = queue_push_used(q, gmem, q.chain.head_idx, 0)
			continue
		}

		req_type, _ := endian.get_u32(hdr_slice[0:4], .Little)
		sector, _ := endian.get_u64(hdr_slice[8:16], .Little)

		status := VIRTIO_BLK_S_OK
		written: u32 = 1

		switch req_type {
		case VIRTIO_BLK_T_IN, VIRTIO_BLK_T_OUT:
			is_read := req_type == VIRTIO_BLK_T_IN
			if !is_read && b.read_only {
				status = VIRTIO_BLK_S_IOERR
				b.stats.io_errors += 1
				break
			}
			iov_cnt := 0
			total_bytes: u64 = 0
			segs_ok := true
			for i := u16(1); i < last; i += 1 {
				is_dev_writable := (q.chain.flags[i] & VRING_DESC_F_WRITE) != 0
				if is_read != is_dev_writable {
					segs_ok = false
					break
				}
				seg_len := u64(q.chain.lens[i])
				if seg_len == 0 {
					continue
				}
				if total_bytes > BLK_MAX_REQ_BYTES || seg_len > BLK_MAX_REQ_BYTES - total_bytes {
					segs_ok = false
					break
				}
				seg, sok := gpa_to_slice(gmem, q.chain.addrs[i], seg_len)
				if !sok {
					segs_ok = false
					break
				}
				b.iovecs[iov_cnt] = posix.iovec{
					iov_base = raw_data(seg),
					iov_len  = c.size_t(seg_len),
				}
				iov_cnt += 1
				total_bytes += seg_len
			}

			byte_off := sector * BLK_SECTOR_SIZE
			if !segs_ok || sector > (max(u64) / BLK_SECTOR_SIZE) || total_bytes > b.image_size || byte_off > b.image_size - total_bytes {
				status = VIRTIO_BLK_S_IOERR
				b.stats.io_errors += 1
				break
			}

			if iov_cnt > 0 {
				if is_read {
					if do_preadv_all(b.fd, b.iovecs[:iov_cnt], total_bytes, byte_off) {
						// Ensure Apple Silicon I-cache coherence for DMA-read executable pages.
						for i := u16(1); i < last; i += 1 {
							seg_len := u64(q.chain.lens[i])
							if seg_len == 0 {
								continue
							}
							if seg, sok := gpa_to_slice(gmem, q.chain.addrs[i], seg_len); sok {
								sys_icache_invalidate(raw_data(seg), c.size_t(seg_len))
							}
						}
						b.stats.reads += 1
						sync.atomic_add_explicit(&b.stats.bytes_read, total_bytes, .Relaxed)
						written = u32(total_bytes) + 1
					} else {
						status = VIRTIO_BLK_S_IOERR
						b.stats.io_errors += 1
					}
				} else {
					if do_pwritev_all(b.fd, b.iovecs[:iov_cnt], total_bytes, byte_off) {
						b.stats.writes += 1
						sync.atomic_add_explicit(&b.stats.bytes_written, total_bytes, .Relaxed)
					} else {
						status = VIRTIO_BLK_S_IOERR
						b.stats.io_errors += 1
					}
				}
			}

		case VIRTIO_BLK_T_FLUSH:
			if b.no_fsync {
				b.stats.flushes += 1
			} else if posix.fsync(b.fd) == .OK {
				b.stats.flushes += 1
			} else {
				status = VIRTIO_BLK_S_IOERR
				b.stats.io_errors += 1
			}

		case VIRTIO_BLK_T_GET_ID:
			id_bytes := transmute([]u8)string(BLK_ID_STRING)
			copied := 0
			for i := u16(1); i < last && copied < len(id_bytes); i += 1 {
				if (q.chain.flags[i] & VRING_DESC_F_WRITE) == 0 {
					continue
				}
				seg, sok := gpa_to_slice(gmem, q.chain.addrs[i], u64(q.chain.lens[i]))
				if !sok {
					status = VIRTIO_BLK_S_IOERR
					break
				}
				n := copy(seg, id_bytes[copied:])
				copied += n
			}
			written = u32(copied) + 1

		case:
			status = VIRTIO_BLK_S_UNSUPP
		}

		status_slice[0] = status
		_ = queue_push_used(q, gmem, q.chain.head_idx, written)
	}

	if queue_needs_irq(q, gmem, old_used, event_idx) {
		b.stats.irqs += 1
		mmio_raise_irq(&b.transport, IRQ_USED_BUFFER)
	}
}
