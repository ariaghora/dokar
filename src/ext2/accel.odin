package ext2

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:simd"
import "core:sync"
import "core:thread"

// =============================================================================
// Hardware-Accelerated Gzip (macOS system libz), Hardware SHA-256 (Apple
// CommonCrypto ARMv8.2 SHA2), and ARM64 NEON SIMD Block/Memory Helpers.
// Zero third-party dependencies — strictly built-in macOS SDK + pure Odin.
// =============================================================================

foreign import libz "system:z"
foreign import libsystem_accel "system:System"

// --- macOS system libz (zlib 1.2.x LP64 ABI) ---

Z_NO_FLUSH         :: c.int(0)
Z_FINISH           :: c.int(4)
Z_OK               :: c.int(0)
Z_STREAM_END       :: c.int(1)
Z_BUF_ERROR        :: c.int(-5)
Z_DEFLATED         :: c.int(8)
Z_BEST_SPEED       :: c.int(1)
Z_DEFAULT_STRATEGY :: c.int(0)

// Level 1 (Z_BEST_SPEED) yields ~6-10x faster compression than pure-Odin deflate while
// staying within ~10% of default size — ideal for local OCI `dokar build` layers.
GZIP_DEFAULT_LEVEL :: Z_BEST_SPEED

// Default maximum decompressed byte ceiling (4 GiB) for single-shot gzip / zstd decoders.
DEFAULT_MAX_DECOMPRESS_BYTES :: int(4 * 1024 * 1024 * 1024)

@(private = "file")
Z_MAX_CHUNK :: int(0x4000_0000) // 1 GiB safe uInt chunk ceiling

Z_Stream :: struct {
	next_in:   [^]u8,
	avail_in:  c.uint,
	total_in:  c.ulong,
	next_out:  [^]u8,
	avail_out: c.uint,
	total_out: c.ulong,
	msg:       cstring,
	state:     rawptr,
	zalloc:    rawptr,
	zfree:     rawptr,
	opaque:    rawptr,
	data_type: c.int,
	adler:     c.ulong,
	reserved:  c.ulong,
}

@(default_calling_convention = "c")
foreign libz {
	zlibVersion  :: proc() -> cstring ---
	deflateInit2_ :: proc(
		strm: ^Z_Stream,
		level: c.int,
		method: c.int,
		windowBits: c.int,
		memLevel: c.int,
		strategy: c.int,
		version: cstring,
		stream_size: c.int,
	) -> c.int ---
	deflate      :: proc(strm: ^Z_Stream, flush: c.int) -> c.int ---
	deflateEnd   :: proc(strm: ^Z_Stream) -> c.int ---
	deflateBound :: proc(strm: ^Z_Stream, sourceLen: c.ulong) -> c.ulong ---
	inflateInit2_ :: proc(
		strm: ^Z_Stream,
		windowBits: c.int,
		version: cstring,
		stream_size: c.int,
	) -> c.int ---
	inflate      :: proc(strm: ^Z_Stream, flush: c.int) -> c.int ---
	inflateReset :: proc(strm: ^Z_Stream) -> c.int ---
	inflateEnd   :: proc(strm: ^Z_Stream) -> c.int ---
}

// Single-shot gzip compression backed by macOS system libz (RFC 1952 gzip header/trailer).
gzip_compress :: proc(
	src: []u8,
	level: c.int = GZIP_DEFAULT_LEVEL,
	allocator := context.allocator,
) -> (out: []u8, ok: bool) {
	zs: Z_Stream
	if deflateInit2_(&zs, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, zlibVersion(), size_of(Z_Stream)) != Z_OK {
		return nil, false
	}
	defer _ = deflateEnd(&zs)

	bound := int(deflateBound(&zs, c.ulong(len(src)))) + 64
	buf := make([]u8, bound, allocator)
	defer delete(buf, allocator)

	in_off := 0
	out_off := 0
	for {
		if zs.avail_in == 0 && in_off < len(src) {
			chunk := min(len(src) - in_off, Z_MAX_CHUNK)
			zs.next_in = raw_data(src[in_off:])
			zs.avail_in = c.uint(chunk)
			in_off += chunk
		}
		flush := Z_FINISH if in_off >= len(src) else Z_NO_FLUSH

		if out_off >= len(buf) {
			new_cap := len(buf) + max(len(buf) / 2, 65536)
			grown := make([]u8, new_cap, allocator)
			copy(grown, buf[:out_off])
			delete(buf, allocator)
			buf = grown
		}

		avail_out := min(len(buf) - out_off, Z_MAX_CHUNK)
		zs.next_out = raw_data(buf[out_off:])
		zs.avail_out = c.uint(avail_out)

		ret := deflate(&zs, flush)
		produced := avail_out - int(zs.avail_out)
		out_off += produced

		if ret == Z_STREAM_END {
			break
		}
		if ret != Z_OK && ret != Z_BUF_ERROR {
			return nil, false
		}
	}

	exact := make([]u8, out_off, allocator)
	copy(exact, buf[:out_off])
	return exact, true
}

// Single-shot multi-member gzip decompression backed by macOS system libz.
// Loops cleanly across concatenated RFC 1952 gzip members (produced by pigz / OCI registries).
gzip_decompress :: proc(
	src: []u8,
	allocator := context.allocator,
	max_out_bytes := DEFAULT_MAX_DECOMPRESS_BYTES,
) -> (out: []u8, ok: bool) {
	if max_out_bytes < 0 || len(src) < 10 || src[0] != 0x1F || src[1] != 0x8B {
		return nil, false
	}

	zs: Z_Stream
	// 15 + 32 enables automatic gzip + zlib header detection.
	if inflateInit2_(&zs, 15 + 32, zlibVersion(), size_of(Z_Stream)) != Z_OK {
		return nil, false
	}
	defer _ = inflateEnd(&zs)

	cap_limit := max_out_bytes + 1 if max_out_bytes < max(int) else max(int)

	// Hint initial capacity from gzip ISIZE trailer (last 4 bytes mod 2^32) clamped sensibly.
	init_cap := max(len(src) * 3, 4096)
	if len(src) >= 18 {
		isize := u32(src[len(src) - 4]) |
			(u32(src[len(src) - 3]) << 8) |
			(u32(src[len(src) - 2]) << 16) |
			(u32(src[len(src) - 1]) << 24)
		if int(isize) > init_cap && int(isize) <= min(len(src) * 32, 256 * 1024 * 1024) {
			init_cap = int(isize)
		}
	}
	if init_cap > cap_limit {
		init_cap = cap_limit
	}

	buf := make([dynamic]u8, 0, init_cap, allocator)
	defer if !ok {
		delete(buf)
	}

	in_off := 0
	for {
		if zs.avail_in == 0 && in_off < len(src) {
			chunk := min(len(src) - in_off, Z_MAX_CHUNK)
			zs.next_in = raw_data(src[in_off:])
			zs.avail_in = c.uint(chunk)
			in_off += chunk
		}

		// Ensure spare output capacity per inflate call without exceeding cap_limit.
		cur_len := len(buf)
		if cur_len > max_out_bytes {
			return nil, false
		}
		max_step := cap_limit - cur_len
		if max_step <= 0 {
			return nil, false
		}
		want_spare := min(65536, max_step)
		if cap(buf) - cur_len < want_spare {
			doubled := cap(buf) * 2 if cap(buf) <= cap_limit / 2 else cap_limit
			min_need := cur_len + want_spare
			new_cap := min(max(doubled, min_need), cap_limit)
			reserve(&buf, new_cap)
		}
		avail_out := min(cap(buf) - cur_len, min(Z_MAX_CHUNK, max_step))
		resize(&buf, cur_len + avail_out)

		zs.next_out = raw_data(buf[cur_len:])
		zs.avail_out = c.uint(avail_out)

		ret := inflate(&zs, Z_NO_FLUSH)
		produced := avail_out - int(zs.avail_out)
		resize(&buf, cur_len + produced)
		if len(buf) > max_out_bytes {
			return nil, false
		}

		if ret == Z_STREAM_END {
			// Check for concatenated gzip member immediately following this member.
			rem_in := int(zs.avail_in) + (len(src) - in_off)
			if rem_in == 0 {
				break
			}
			// Recompute exact byte offset of next unread input byte.
			next_pos := in_off - int(zs.avail_in)
			if next_pos >= 0 && 2 <= len(src) - next_pos && src[next_pos] == 0x1F && src[next_pos + 1] == 0x8B {
				if inflateReset(&zs) != Z_OK {
					return nil, false
				}
				continue
			}
			// Allow trailing all-zero padding (rare tar-in-gzip streams), reject garbage.
			all_zero := true
			for i := next_pos; i < len(src); i += 1 {
				if src[i] != 0 {
					all_zero = false
					break
				}
			}
			if all_zero {
				break
			}
			return nil, false
		}

		if ret != Z_OK {
			if ret == Z_BUF_ERROR && zs.avail_in == 0 && in_off >= len(src) {
				// Truncated gzip stream.
				return nil, false
			}
			if ret != Z_BUF_ERROR {
				return nil, false
			}
		}
	}

	return buf[:], true
}

// Streaming gzip encoder backed by libz with a fixed 64 KiB internal scratch buffer.
// Zero per-chunk heap allocations; invokes `cb` whenever compressed bytes are produced.
Gzip_Out_Proc :: #type proc(user_data: rawptr, chunk: []u8) -> bool

Gzip_Stream_Encoder :: struct {
	zs:          Z_Stream,
	initialized: bool,
	out_buf:     [65536]u8,
}

gzip_stream_init :: proc(enc: ^Gzip_Stream_Encoder, level: c.int = GZIP_DEFAULT_LEVEL) -> bool {
	enc.zs = {}
	enc.initialized = false
	if deflateInit2_(&enc.zs, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, zlibVersion(), size_of(Z_Stream)) != Z_OK {
		return false
	}
	enc.initialized = true
	return true
}

gzip_stream_destroy :: proc(enc: ^Gzip_Stream_Encoder) {
	if enc.initialized {
		_ = deflateEnd(&enc.zs)
		enc.initialized = false
	}
}

gzip_stream_write :: proc(enc: ^Gzip_Stream_Encoder, data: []u8, cb: Gzip_Out_Proc, user_data: rawptr) -> bool {
	if !enc.initialized {
		return false
	}
	if len(data) == 0 {
		return true
	}
	in_off := 0
	for in_off < len(data) {
		chunk := min(len(data) - in_off, Z_MAX_CHUNK)
		enc.zs.next_in = raw_data(data[in_off:])
		enc.zs.avail_in = c.uint(chunk)
		in_off += chunk

		for enc.zs.avail_in > 0 {
			enc.zs.next_out = &enc.out_buf[0]
			enc.zs.avail_out = c.uint(len(enc.out_buf))
			ret := deflate(&enc.zs, Z_NO_FLUSH)
			if ret != Z_OK && ret != Z_BUF_ERROR {
				return false
			}
			produced := len(enc.out_buf) - int(enc.zs.avail_out)
			if produced > 0 {
				if cb != nil && !cb(user_data, enc.out_buf[:produced]) {
					return false
				}
			}
		}
	}
	return true
}

gzip_stream_finish :: proc(enc: ^Gzip_Stream_Encoder, cb: Gzip_Out_Proc, user_data: rawptr) -> bool {
	if !enc.initialized {
		return false
	}
	enc.zs.next_in = nil
	enc.zs.avail_in = 0
	for {
		enc.zs.next_out = &enc.out_buf[0]
		enc.zs.avail_out = c.uint(len(enc.out_buf))
		ret := deflate(&enc.zs, Z_FINISH)
		produced := len(enc.out_buf) - int(enc.zs.avail_out)
		if produced > 0 {
			if cb != nil && !cb(user_data, enc.out_buf[:produced]) {
				return false
			}
		}
		if ret == Z_STREAM_END {
			return true
		}
		if ret != Z_OK && ret != Z_BUF_ERROR {
			return false
		}
	}
}

// --- Parallel Multi-Member RFC 1952 Gzip Stream Encoder (pigz-style) ---
// Compresses independent 1 MiB blocks across worker threads with libz Z_BEST_SPEED,
// emitting valid concatenated RFC 1952 gzip members in strict sequence order.
// Streams <= 1 MiB stay single-threaded with zero thread spawn overhead.

PGZ_BLOCK_SIZE      :: 1024 * 1024
PGZ_OUT_CAP         :: PGZ_BLOCK_SIZE + 65536
PGZ_SLOTS           :: 8
PGZ_DEFAULT_WORKERS :: 4

@(private = "file")
PGZ_Slot_State :: enum u8 {
	Free,
	Pending,
	Working,
	Done,
}

@(private = "file")
PGZ_Slot :: struct {
	state:   PGZ_Slot_State,
	seq:     u64,
	in_buf:  []u8,
	in_len:  int,
	out_buf: []u8,
	out_len: int,
	ok:      bool,
}

Parallel_Gzip_Stream :: struct {
	level:         c.int,
	num_workers:   int,
	cb:            Gzip_Out_Proc,
	user_data:     rawptr,
	allocator:     mem.Allocator,

	// Staging buffer for accumulating up to PGZ_BLOCK_SIZE before dispatching.
	stage_buf:     [dynamic]u8,

	// Lazily started worker pool (only allocated/spawned when input exceeds PGZ_BLOCK_SIZE).
	pool_active:   bool,
	mu:            sync.Mutex,
	work_cond:     sync.Cond,
	done_cond:     sync.Cond,
	stop:          bool,
	failed:        bool,
	next_submit:   u64,
	next_flush:    u64,
	slots:         [PGZ_SLOTS]PGZ_Slot,
	workers:       [PGZ_DEFAULT_WORKERS]^thread.Thread,
	worker_count:  int,
}

@(private = "file")
pgz_compress_block_into :: proc(src: []u8, dst: []u8, level: c.int) -> (out_len: int, ok: bool) {
	zs: Z_Stream
	if deflateInit2_(&zs, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, zlibVersion(), size_of(Z_Stream)) != Z_OK {
		return 0, false
	}
	defer _ = deflateEnd(&zs)

	zs.next_in = raw_data(src) if len(src) > 0 else nil
	zs.avail_in = c.uint(len(src))
	zs.next_out = raw_data(dst)
	zs.avail_out = c.uint(len(dst))

	ret := deflate(&zs, Z_FINISH)
	if ret != Z_STREAM_END {
		return 0, false
	}
	return len(dst) - int(zs.avail_out), true
}

@(private = "file")
pgz_worker_proc :: proc(th: ^thread.Thread) {
	p := (^Parallel_Gzip_Stream)(th.data)
	if p == nil {
		return
	}
	for {
		sync.mutex_lock(&p.mu)
		slot_idx := -1
		for !p.stop {
			best_seq := max(u64)
			for i in 0 ..< PGZ_SLOTS {
				if p.slots[i].state == .Pending && p.slots[i].seq < best_seq {
					best_seq = p.slots[i].seq
					slot_idx = i
				}
			}
			if slot_idx >= 0 {
				p.slots[slot_idx].state = .Working
				break
			}
			sync.cond_wait(&p.work_cond, &p.mu)
		}
		if slot_idx < 0 {
			sync.mutex_unlock(&p.mu)
			return
		}
		src := p.slots[slot_idx].in_buf[:p.slots[slot_idx].in_len]
		dst := p.slots[slot_idx].out_buf
		lvl := p.level
		sync.mutex_unlock(&p.mu)

		olen, cok := pgz_compress_block_into(src, dst, lvl)

		sync.mutex_lock(&p.mu)
		p.slots[slot_idx].out_len = olen
		p.slots[slot_idx].ok = cok
		p.slots[slot_idx].state = .Done
		if !cok {
			p.failed = true
		}
		sync.cond_broadcast(&p.done_cond)
		sync.mutex_unlock(&p.mu)
	}
}

@(private = "file")
pgz_activate_pool :: proc(p: ^Parallel_Gzip_Stream) -> bool {
	if p.pool_active {
		return true
	}
	for i in 0 ..< PGZ_SLOTS {
		p.slots[i] = PGZ_Slot{
			state   = .Free,
			in_buf  = make([]u8, PGZ_BLOCK_SIZE, p.allocator),
			out_buf = make([]u8, PGZ_OUT_CAP, p.allocator),
		}
	}
	nw := clamp(p.num_workers, 1, PGZ_DEFAULT_WORKERS)
	p.worker_count = 0
	for i in 0 ..< nw {
		th := thread.create(pgz_worker_proc)
		if th == nil {
			break
		}
		th.data = p
		p.workers[p.worker_count] = th
		p.worker_count += 1
		thread.start(th)
	}
	if p.worker_count == 0 {
		for i in 0 ..< PGZ_SLOTS {
			delete(p.slots[i].in_buf, p.allocator)
			delete(p.slots[i].out_buf, p.allocator)
			p.slots[i] = {}
		}
		return false
	}
	p.pool_active = true
	return true
}

@(private = "file")
pgz_flush_ready :: proc(p: ^Parallel_Gzip_Stream, wait_all: bool) -> bool {
	for {
		sync.mutex_lock(&p.mu)
		target := p.next_flush
		if target >= p.next_submit {
			sync.mutex_unlock(&p.mu)
			return !p.failed
		}
		slot_idx := int(target % PGZ_SLOTS)
		for p.slots[slot_idx].state != .Done && !p.failed {
			if !wait_all {
				sync.mutex_unlock(&p.mu)
				return true
			}
			sync.cond_wait(&p.done_cond, &p.mu)
		}
		if p.failed || !p.slots[slot_idx].ok {
			sync.mutex_unlock(&p.mu)
			return false
		}
		out_slice := p.slots[slot_idx].out_buf[:p.slots[slot_idx].out_len]
		sync.mutex_unlock(&p.mu)

		cb_ok := true
		if len(out_slice) > 0 && p.cb != nil {
			cb_ok = p.cb(p.user_data, out_slice)
		}

		sync.mutex_lock(&p.mu)
		p.slots[slot_idx].state = .Free
		p.next_flush += 1
		if !cb_ok {
			p.failed = true
		}
		sync.cond_broadcast(&p.done_cond)
		sync.mutex_unlock(&p.mu)

		if !cb_ok {
			return false
		}
	}
}

@(private = "file")
pgz_submit_block :: proc(p: ^Parallel_Gzip_Stream, block: []u8) -> bool {
	if len(block) == 0 {
		return true
	}
	if !pgz_activate_pool(p) {
		return false
	}
	if !pgz_flush_ready(p, false) {
		return false
	}

	seq := p.next_submit
	slot_idx := int(seq % PGZ_SLOTS)
	for {
		sync.mutex_lock(&p.mu)
		if p.failed {
			sync.mutex_unlock(&p.mu)
			return false
		}
		if p.slots[slot_idx].state == .Free {
			copy(p.slots[slot_idx].in_buf[:len(block)], block)
			p.slots[slot_idx].in_len = len(block)
			p.slots[slot_idx].seq = seq
			p.slots[slot_idx].ok = false
			p.slots[slot_idx].state = .Pending
			p.next_submit += 1
			sync.cond_signal(&p.work_cond)
			sync.mutex_unlock(&p.mu)
			return true
		}
		// Slot still occupied by seq - PGZ_SLOTS; wait for head to complete and flush it.
		if p.slots[int(p.next_flush % PGZ_SLOTS)].state != .Done {
			sync.cond_wait(&p.done_cond, &p.mu)
		}
		sync.mutex_unlock(&p.mu)
		if !pgz_flush_ready(p, false) {
			return false
		}
	}
}

pgz_stream_init :: proc(
	p: ^Parallel_Gzip_Stream,
	cb: Gzip_Out_Proc,
	user_data: rawptr,
	level: c.int = GZIP_DEFAULT_LEVEL,
	workers: int = PGZ_DEFAULT_WORKERS,
	allocator := context.allocator,
) {
	p^ = Parallel_Gzip_Stream{
		level       = level,
		num_workers = workers,
		cb          = cb,
		user_data   = user_data,
		allocator   = allocator,
		stage_buf   = make([dynamic]u8, 0, 4096, allocator),
	}
}

pgz_stream_write :: proc(p: ^Parallel_Gzip_Stream, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	off := 0
	for off < len(data) {
		space := PGZ_BLOCK_SIZE - len(p.stage_buf)
		take := min(len(data) - off, space)
		append(&p.stage_buf, ..data[off : off + take])
		off += take
		if len(p.stage_buf) == PGZ_BLOCK_SIZE && (off < len(data) || p.pool_active) {
			if !pgz_submit_block(p, p.stage_buf[:]) {
				return false
			}
			clear(&p.stage_buf)
		}
	}
	return true
}

pgz_stream_finish :: proc(p: ^Parallel_Gzip_Stream) -> bool {
	if !p.pool_active {
		// Fast single-threaded path for layers <= 1 MiB (0 threads, 0 pool allocations).
		enc: Gzip_Stream_Encoder
		if !gzip_stream_init(&enc, p.level) {
			return false
		}
		defer gzip_stream_destroy(&enc)
		if len(p.stage_buf) > 0 {
			if !gzip_stream_write(&enc, p.stage_buf[:], p.cb, p.user_data) {
				return false
			}
		}
		return gzip_stream_finish(&enc, p.cb, p.user_data)
	}

	if len(p.stage_buf) > 0 {
		if !pgz_submit_block(p, p.stage_buf[:]) {
			return false
		}
		clear(&p.stage_buf)
	}
	return pgz_flush_ready(p, true)
}

pgz_stream_destroy :: proc(p: ^Parallel_Gzip_Stream) {
	if p.pool_active {
		sync.mutex_lock(&p.mu)
		p.stop = true
		sync.cond_broadcast(&p.work_cond)
		sync.mutex_unlock(&p.mu)
		for i in 0 ..< p.worker_count {
			if p.workers[i] != nil {
				thread.join(p.workers[i])
				thread.destroy(p.workers[i])
				p.workers[i] = nil
			}
		}
		for i in 0 ..< PGZ_SLOTS {
			delete(p.slots[i].in_buf, p.allocator)
			delete(p.slots[i].out_buf, p.allocator)
			p.slots[i] = {}
		}
		p.pool_active = false
		p.worker_count = 0
	}
	delete(p.stage_buf)
	p.stage_buf = nil
}

// --- Apple CommonCrypto Hardware SHA-256 (ARMv8.2 SHA2 instructions) ---

CC_SHA256_CTX :: struct {
	count: [2]u32,
	hash:  [8]u32,
	wbuf:  [16]u32,
}

@(default_calling_convention = "c")
foreign libsystem_accel {
	CC_SHA256_Init   :: proc(ctx: ^CC_SHA256_CTX) -> c.int ---
	CC_SHA256_Update :: proc(ctx: ^CC_SHA256_CTX, data: rawptr, len: u32) -> c.int ---
	CC_SHA256_Final  :: proc(md: [^]u8, ctx: ^CC_SHA256_CTX) -> c.int ---
	CC_SHA256        :: proc(data: rawptr, len: u32, md: [^]u8) -> [^]u8 ---
}

SHA256_Stream :: struct {
	ctx: CC_SHA256_CTX,
}

sha256_init :: proc(s: ^SHA256_Stream) {
	_ = CC_SHA256_Init(&s.ctx)
}

sha256_update :: proc(s: ^SHA256_Stream, data: []u8) {
	if len(data) == 0 {
		return
	}
	off := 0
	for off < len(data) {
		chunk := min(len(data) - off, Z_MAX_CHUNK)
		_ = CC_SHA256_Update(&s.ctx, raw_data(data[off:]), u32(chunk))
		off += chunk
	}
}

sha256_final :: proc(s: ^SHA256_Stream) -> (sum: [32]u8) {
	_ = CC_SHA256_Final(&sum[0], &s.ctx)
	return sum
}

@(private = "file")
encode_sha256_hex_slice :: proc(sum: [32]u8, dst: []u8) {
	digits := "0123456789abcdef"
	for i in 0 ..< 32 {
		b := sum[i]
		dst[i * 2] = digits[b >> 4]
		dst[i * 2 + 1] = digits[b & 0x0F]
	}
}

// Formats a 32-byte SHA-256 digest as lowercase 64-char hex into a caller stack buffer (zero alloc).
sha256_hex_into :: proc(sum: [32]u8, out: ^[64]u8) -> string {
	encode_sha256_hex_slice(sum, out[:])
	return string(out[:])
}

sha256_final_hex :: proc(s: ^SHA256_Stream, allocator := context.allocator) -> string {
	sum := sha256_final(s)
	buf := make([]u8, 64, allocator)
	encode_sha256_hex_slice(sum, buf)
	return string(buf)
}

sha256_final_digest :: proc(s: ^SHA256_Stream, allocator := context.allocator) -> string {
	sum := sha256_final(s)
	buf := make([]u8, 7 + 64, allocator)
	copy(buf[0:7], transmute([]u8)string("sha256:"))
	encode_sha256_hex_slice(sum, buf[7:])
	return string(buf)
}

sha256_bytes :: proc(data: []u8) -> (sum: [32]u8) {
	if len(data) <= Z_MAX_CHUNK {
		ptr: rawptr = raw_data(data) if len(data) > 0 else nil
		_ = CC_SHA256(ptr, u32(len(data)), &sum[0])
		return sum
	}
	s: SHA256_Stream
	sha256_init(&s)
	sha256_update(&s, data)
	return sha256_final(&s)
}

sha256_bytes_hex :: proc(data: []u8, allocator := context.allocator) -> string {
	sum := sha256_bytes(data)
	buf := make([]u8, 64, allocator)
	encode_sha256_hex_slice(sum, buf)
	return string(buf)
}

sha256_bytes_digest :: proc(data: []u8, allocator := context.allocator) -> string {
	sum := sha256_bytes(data)
	buf := make([]u8, 7 + 64, allocator)
	copy(buf[0:7], transmute([]u8)string("sha256:"))
	encode_sha256_hex_slice(sum, buf[7:])
	return string(buf)
}

// --- ARM64 NEON SIMD Zero-Block & Equality Scanners ---

// ARM64 NEON #simd[2]u64 4x-unrolled (64 bytes/iter) bitwise-OR zero-block detector.
// Used to skip writing all-zero blocks when creating sparse ext2 images so untouched
// regions remain 0-byte APFS sparse holes. Zero heap allocations.
block_is_all_zero :: proc(buf: []u8) -> bool {
	n := len(buf)
	if n == 0 {
		return true
	}
	ptr := uintptr(raw_data(buf))
	i := 0

	aligned_end := n & ~int(63)
	for i < aligned_end {
		blk_end := min(i + 1024, aligned_end)
		acc0, acc1, acc2, acc3: #simd[2]u64
		for i < blk_end {
			acc0 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i)))
			acc1 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i + 16)))
			acc2 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i + 32)))
			acc3 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i + 48)))
			i += 64
		}
		if simd.reduce_or((acc0 | acc1) | (acc2 | acc3)) != 0 {
			return false
		}
	}

	for i + 16 <= n {
		v := intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i)))
		if simd.reduce_or(v) != 0 {
			return false
		}
		i += 16
	}

	for i < n {
		if buf[i] != 0 {
			return false
		}
		i += 1
	}
	return true
}

// ARM64 NEON #simd[2]u64 4x-unrolled (64 bytes/iter) XOR-OR equality scanner.
// Zero heap allocations; safe for arbitrary alignment and lengths.
bytes_equal_simd :: proc(a, b: []u8) -> bool {
	n := len(a)
	if n != len(b) {
		return false
	}
	if n == 0 {
		return true
	}
	pa := uintptr(raw_data(a))
	pb := uintptr(raw_data(b))
	if pa == pb {
		return true
	}
	i := 0

	aligned_end := n & ~int(63)
	for i < aligned_end {
		blk_end := min(i + 1024, aligned_end)
		acc0, acc1, acc2, acc3: #simd[2]u64
		for i < blk_end {
			acc0 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i)))
			acc1 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i + 16))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i + 16)))
			acc2 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i + 32))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i + 32)))
			acc3 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i + 48))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i + 48)))
			i += 64
		}
		if simd.reduce_or((acc0 | acc1) | (acc2 | acc3)) != 0 {
			return false
		}
	}

	for i + 16 <= n {
		va := intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i)))
		vb := intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i)))
		if simd.reduce_or(va ~ vb) != 0 {
			return false
		}
		i += 16
	}

	for i < n {
		if a[i] != b[i] {
			return false
		}
		i += 1
	}
	return true
}
