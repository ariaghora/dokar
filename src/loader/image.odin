package loader

import "core:c"
import "core:encoding/endian"

foreign import libz_loader "system:z"

@(private = "file")
Z_NO_FLUSH   :: c.int(0)
@(private = "file")
Z_OK         :: c.int(0)
@(private = "file")
Z_STREAM_END :: c.int(1)
@(private = "file")
Z_BUF_ERROR  :: c.int(-5)
@(private = "file")
Z_MAX_CHUNK  :: int(0x4000_0000)

@(private = "file")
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
foreign libz_loader {
	zlibVersion   :: proc() -> cstring ---
	inflateInit2_ :: proc(strm: ^Z_Stream, windowBits: c.int, version: cstring, stream_size: c.int) -> c.int ---
	inflate       :: proc(strm: ^Z_Stream, flush: c.int) -> c.int ---
	inflateReset  :: proc(strm: ^Z_Stream) -> c.int ---
	inflateEnd    :: proc(strm: ^Z_Stream) -> c.int ---
}

ARM64_IMAGE_MAGIC             :: u32(0x644d5241) // "ARM\x64" little-endian
ARM64_HEADER_SIZE             :: 64
MAX_KERNEL_DECOMPRESSED_BYTES :: 256 * 1024 * 1024 // 256 MiB gzip bomb ceiling

Page_Size :: enum u8 {
	Unspecified = 0,
	Size_4K     = 1,
	Size_16K    = 2,
	Size_64K    = 3,
}

Image_Header :: struct {
	code0:       u32,
	code1:       u32,
	text_offset: u64,
	image_size:  u64,
	flags:       u64,
	magic:       u32,
	pe_offset:   u32,
	big_endian:  bool,
	page_size:   Page_Size,
	anywhere:    bool,
}

Error :: enum {
	None,
	Too_Small,
	Bad_Magic,
	Unsupported_Big_Endian,
	Unsupported_Zboot_Compression,
	Corrupt_Zboot_Header,
	Gzip_Decompress_Failed,
	Decompressed_Too_Large,
}

parse_arm64_header :: proc(data: []u8) -> (hdr: Image_Header, err: Error) {
	if len(data) < ARM64_HEADER_SIZE {
		return {}, .Too_Small
	}

	code0, _ := endian.get_u32(data[0x00:0x04], .Little)
	code1, _ := endian.get_u32(data[0x04:0x08], .Little)
	text_offset, _ := endian.get_u64(data[0x08:0x10], .Little)
	image_size, _ := endian.get_u64(data[0x10:0x18], .Little)
	flags, _ := endian.get_u64(data[0x18:0x20], .Little)
	magic, _ := endian.get_u32(data[0x38:0x3C], .Little)
	pe_offset, _ := endian.get_u32(data[0x3C:0x40], .Little)

	if magic != ARM64_IMAGE_MAGIC {
		return {}, .Bad_Magic
	}

	big_endian := (flags & 1) != 0
	if big_endian {
		return {}, .Unsupported_Big_Endian
	}

	// Per Documentation/arch/arm64/booting.rst:
	// If image_size == 0, text_offset defaults to 0x80000 for very old kernels.
	if image_size == 0 && text_offset == 0 {
		text_offset = 0x80000
	}

	hdr = Image_Header{
		code0       = code0,
		code1       = code1,
		text_offset = text_offset,
		image_size  = image_size,
		flags       = flags,
		magic       = magic,
		pe_offset   = pe_offset,
		big_endian  = big_endian,
		page_size   = Page_Size((flags >> 1) & 3),
		anywhere    = ((flags >> 3) & 1) != 0,
	}
	return hdr, .None
}

is_gzip :: proc(data: []u8) -> bool {
	return len(data) >= 2 && data[0] == 0x1f && data[1] == 0x8b
}

is_efi_zboot :: proc(data: []u8) -> bool {
	return len(data) >= 32 &&
		data[4] == 'z' && data[5] == 'i' && data[6] == 'm' && data[7] == 'g'
}

// Streaming gzip decompression with hard output byte cap to prevent gzip-bomb OOM.
@(private)
decompress_gzip_bounded :: proc(
	src: []u8,
	max_out_bytes: int,
	allocator := context.allocator,
) -> (out: []u8, err: Error) {
	if max_out_bytes <= 0 || len(src) < 10 || !is_gzip(src) {
		return nil, .Gzip_Decompress_Failed
	}

	zs: Z_Stream
	if inflateInit2_(&zs, 15 + 32, zlibVersion(), size_of(Z_Stream)) != Z_OK {
		return nil, .Gzip_Decompress_Failed
	}
	defer _ = inflateEnd(&zs)

	cap_limit := max_out_bytes + 1 if max_out_bytes < max(int) else max(int)
	init_cap := min(max(len(src) * 3, 4096), cap_limit)
	buf := make([dynamic]u8, 0, init_cap, allocator)
	ok := false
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

		cur_len := len(buf)
		if cur_len > max_out_bytes {
			return nil, .Decompressed_Too_Large
		}
		max_step := cap_limit - cur_len
		if max_step <= 0 {
			return nil, .Decompressed_Too_Large
		}
		want_spare := min(65536, max_step)
		if cap(buf) - cur_len < want_spare {
			doubled := cap(buf) * 2 if cap(buf) <= cap_limit / 2 else cap_limit
			new_cap := min(max(doubled, cur_len + want_spare), cap_limit)
			if reserve(&buf, new_cap) != nil {
				return nil, .Gzip_Decompress_Failed
			}
		}

		avail_out := min(cap(buf) - cur_len, min(max_step, Z_MAX_CHUNK))
		resize(&buf, cur_len + avail_out)
		zs.next_out = raw_data(buf[cur_len:])
		zs.avail_out = c.uint(avail_out)

		ret := inflate(&zs, Z_NO_FLUSH)
		produced := avail_out - int(zs.avail_out)
		resize(&buf, cur_len + produced)

		if len(buf) > max_out_bytes {
			return nil, .Decompressed_Too_Large
		}

		if ret == Z_STREAM_END {
			if zs.avail_in > 0 || in_off < len(src) {
				if inflateReset(&zs) != Z_OK {
					return nil, .Gzip_Decompress_Failed
				}
				continue
			}
			break
		}
		if ret != Z_OK {
			if ret == Z_BUF_ERROR && zs.avail_in == 0 && in_off >= len(src) {
				return nil, .Gzip_Decompress_Failed
			}
			if ret != Z_BUF_ERROR {
				return nil, .Gzip_Decompress_Failed
			}
		}
	}

	ok = true
	return buf[:], .None
}

// Prepares raw ARM64 kernel Image bytes from either an uncompressed Image,
// a raw gzip-compressed Image.gz, or a Linux EFI zboot (MZ..zimg) vmlinuz.
// If decompressed, `owned` is true and the caller owns `image` (allocated with `allocator`).
prepare_kernel_image :: proc(
	raw: []u8,
	allocator := context.allocator,
	max_decompressed_bytes := MAX_KERNEL_DECOMPRESSED_BYTES,
) -> (
	image: []u8,
	hdr: Image_Header,
	owned: bool,
	err: Error,
) {
	if is_gzip(raw) {
		decompressed, gerr := decompress_gzip_bounded(raw, max_decompressed_bytes, allocator)
		if gerr != .None {
			return nil, {}, false, gerr
		}
		h, herr := parse_arm64_header(decompressed)
		if herr != .None {
			delete(decompressed, allocator)
			return nil, {}, false, herr
		}
		return decompressed, h, true, .None
	}

	if is_efi_zboot(raw) {
		payload_off, _ := endian.get_u32(raw[8:12], .Little)
		payload_len, _ := endian.get_u32(raw[12:16], .Little)
		if u64(payload_off) + u64(payload_len) > u64(len(raw)) || payload_len == 0 {
			return nil, {}, false, .Corrupt_Zboot_Header
		}
		// Check compression tag at offset 24 ("gzip\0")
		if !(raw[24] == 'g' && raw[25] == 'z' && raw[26] == 'i' && raw[27] == 'p' && raw[28] == 0) {
			return nil, {}, false, .Unsupported_Zboot_Compression
		}
		payload := raw[payload_off:payload_off + payload_len]
		decompressed, gerr := decompress_gzip_bounded(payload, max_decompressed_bytes, allocator)
		if gerr != .None {
			return nil, {}, false, gerr
		}
		h, herr := parse_arm64_header(decompressed)
		if herr != .None {
			delete(decompressed, allocator)
			return nil, {}, false, herr
		}
		return decompressed, h, true, .None
	}

	h, herr := parse_arm64_header(raw)
	if herr != .None {
		return nil, {}, false, herr
	}
	return raw, h, false, .None
}

// Returns effective memory span the kernel reserves from its load GPA.
effective_image_size :: proc(hdr: Image_Header, file_len: int) -> u64 {
	sz := max(hdr.image_size, u64(file_len))
	// Ensure at least a 2 MiB alignment margin if image_size was 0 (legacy kernel).
	if hdr.image_size == 0 {
		margin := u64(16 * 1024 * 1024)
		if sz <= max(u64) - margin {
			sz += margin
		} else {
			sz = max(u64)
		}
	}
	return sz
}

align_up :: proc(val: u64, align: u64) -> u64 {
	if align <= 1 {
		return val
	}
	if val > max(u64) - (align - 1) {
		return max(u64)
	}
	return (val + align - 1) & ~(align - 1)
}
