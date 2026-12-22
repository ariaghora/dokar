package ext2

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:simd"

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
) -> (out: []u8, ok: bool) {
	if len(src) < 10 || src[0] != 0x1F || src[1] != 0x8B {
		return nil, false
	}

	zs: Z_Stream
	// 15 + 32 enables automatic gzip + zlib header detection.
	if inflateInit2_(&zs, 15 + 32, zlibVersion(), size_of(Z_Stream)) != Z_OK {
		return nil, false
	}
	defer _ = inflateEnd(&zs)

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

		// Ensure at least 64 KiB of spare output capacity per inflate call.
		cur_len := len(buf)
		if cap(buf) - cur_len < 65536 {
			new_cap := max(cap(buf) * 2, cur_len + 65536)
			reserve(&buf, new_cap)
		}
		avail_out := min(cap(buf) - cur_len, Z_MAX_CHUNK)
		resize(&buf, cur_len + avail_out)

		zs.next_out = raw_data(buf[cur_len:])
		zs.avail_out = c.uint(avail_out)

		ret := inflate(&zs, Z_NO_FLUSH)
		produced := avail_out - int(zs.avail_out)
		resize(&buf, cur_len + produced)

		if ret == Z_STREAM_END {
			// Check for concatenated gzip member immediately following this member.
			rem_in := int(zs.avail_in) + (len(src) - in_off)
			if rem_in == 0 {
				break
			}
			// Recompute exact byte offset of next unread input byte.
			next_pos := in_off - int(zs.avail_in)
			if next_pos + 2 <= len(src) && src[next_pos] == 0x1F && src[next_pos + 1] == 0x8B {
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
