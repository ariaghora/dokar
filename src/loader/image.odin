package loader

import "core:compress/deflate"
import "core:encoding/endian"

ARM64_IMAGE_MAGIC :: u32(0x644d5241) // "ARM\x64" little-endian
ARM64_HEADER_SIZE :: 64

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

// Prepares raw ARM64 kernel Image bytes from either an uncompressed Image,
// a raw gzip-compressed Image.gz, or a Linux EFI zboot (MZ..zimg) vmlinuz.
// If decompressed, `owned` is true and the caller owns `image` (allocated with `allocator`).
prepare_kernel_image :: proc(
	raw: []u8,
	allocator := context.allocator,
) -> (
	image: []u8,
	hdr: Image_Header,
	owned: bool,
	err: Error,
) {
	if is_gzip(raw) {
		buf := make([dynamic]u8, 0, len(raw) * 3, allocator)
		if gerr := deflate.decompress_gzip(&buf, raw, allocator = allocator); gerr != nil {
			delete(buf)
			return nil, {}, false, .Gzip_Decompress_Failed
		}
		decompressed := buf[:]
		h, herr := parse_arm64_header(decompressed)
		if herr != .None {
			delete(buf)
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
		buf := make([dynamic]u8, 0, int(payload_len) * 3, allocator)
		if gerr := deflate.decompress_gzip(&buf, payload, allocator = allocator); gerr != nil {
			delete(buf)
			return nil, {}, false, .Gzip_Decompress_Failed
		}
		decompressed := buf[:]
		h, herr := parse_arm64_header(decompressed)
		if herr != .None {
			delete(buf)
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
		sz += 16 * 1024 * 1024
	}
	return sz
}

align_up :: proc(val: u64, align: u64) -> u64 {
	if align <= 1 {
		return val
	}
	return (val + align - 1) & ~(align - 1)
}
