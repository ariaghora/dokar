package loader

import "core:compress/deflate"
import "core:encoding/endian"
import "core:testing"

@(private)
make_valid_header :: proc(text_offset: u64, image_size: u64, flags: u64) -> [ARM64_HEADER_SIZE]u8 {
	buf: [ARM64_HEADER_SIZE]u8
	endian.put_u32(buf[0x00:0x04], .Little, 0x14000001)
	endian.put_u64(buf[0x08:0x10], .Little, text_offset)
	endian.put_u64(buf[0x10:0x18], .Little, image_size)
	endian.put_u64(buf[0x18:0x20], .Little, flags)
	endian.put_u32(buf[0x38:0x3C], .Little, ARM64_IMAGE_MAGIC)
	return buf
}

@(test)
test_parse_valid_arm64_header :: proc(t: ^testing.T) {
	// 4K pages (bits 2:1 = 1 -> 0b0010), physical placement anywhere (bit 3 = 1 -> 0b1000) => 0xA
	buf := make_valid_header(0x0, 0x01A0_0000, 0x0A)
	hdr, err := parse_arm64_header(buf[:])
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, hdr.magic, ARM64_IMAGE_MAGIC)
	testing.expect_value(t, hdr.text_offset, u64(0))
	testing.expect_value(t, hdr.image_size, u64(0x01A0_0000))
	testing.expect_value(t, hdr.big_endian, false)
	testing.expect_value(t, hdr.page_size, Page_Size.Size_4K)
	testing.expect_value(t, hdr.anywhere, true)
}

@(test)
test_parse_header_errors :: proc(t: ^testing.T) {
	// Too small
	small: [32]u8
	_, err1 := parse_arm64_header(small[:])
	testing.expect_value(t, err1, Error.Too_Small)

	// Bad magic
	bad := make_valid_header(0, 0x10000, 0)
	endian.put_u32(bad[0x38:0x3C], .Little, 0xDEADBEEF)
	_, err2 := parse_arm64_header(bad[:])
	testing.expect_value(t, err2, Error.Bad_Magic)

	// Unsupported big-endian kernel flag (bit 0 = 1)
	be := make_valid_header(0, 0x10000, 1)
	_, err3 := parse_arm64_header(be[:])
	testing.expect_value(t, err3, Error.Unsupported_Big_Endian)
}

@(test)
test_legacy_zero_image_size_default_offset :: proc(t: ^testing.T) {
	buf := make_valid_header(0, 0, 0)
	hdr, err := parse_arm64_header(buf[:])
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, hdr.text_offset, u64(0x80000))
	testing.expect(t, effective_image_size(hdr, 64) >= 16 * 1024 * 1024, "legacy kernel gets safety margin")
}

@(test)
test_zboot_detection_and_corrupt_header :: proc(t: ^testing.T) {
	buf: [64]u8
	buf[0] = 'M'; buf[1] = 'Z'
	buf[4] = 'z'; buf[5] = 'i'; buf[6] = 'm'; buf[7] = 'g'
	endian.put_u32(buf[8:12], .Little, 128) // out of bounds
	endian.put_u32(buf[12:16], .Little, 64)
	testing.expect(t, is_efi_zboot(buf[:]), "should recognize zimg magic")

	_, _, _, err := prepare_kernel_image(buf[:])
	testing.expect_value(t, err, Error.Corrupt_Zboot_Header)
}

@(test)
test_align_up :: proc(t: ^testing.T) {
	testing.expect_value(t, align_up(0, 0x4000), u64(0))
	testing.expect_value(t, align_up(1, 0x4000), u64(0x4000))
	testing.expect_value(t, align_up(0x4000, 0x4000), u64(0x4000))
	testing.expect_value(t, align_up(0x4001, 0x4000), u64(0x8000))
	// L-2: Overflow-safe align_up near max(u64) must not wrap to 0.
	testing.expect_value(t, align_up(max(u64) - 8, 0x4000), max(u64))
}

@(test)
test_security_l2_gzip_bomb_output_cap :: proc(t: ^testing.T) {
	// Build a valid 128 KiB ARM64 kernel image filled with zeros (high gzip ratio).
	raw := make([]u8, 128 * 1024)
	defer delete(raw)
	hdr_bytes := make_valid_header(0, 128 * 1024, 0x0A)
	copy(raw[:ARM64_HEADER_SIZE], hdr_bytes[:])

	gz := make([dynamic]u8)
	defer delete(gz)
	cerr := deflate.compress_gzip(&gz, raw)
	testing.expect(t, cerr == nil && len(gz) < 4096, "compress_gzip test kernel")
	if cerr != nil {
		return
	}

	// 1. Decompression exceeding cap must fail with Decompressed_Too_Large and 0 leaks.
	img_over, _, owned_over, err_over := prepare_kernel_image(gz[:], context.allocator, 32 * 1024)
	testing.expect_value(t, err_over, Error.Decompressed_Too_Large)
	testing.expect(t, !owned_over && img_over == nil, "rejected bomb must not return buffer")

	// 2. Decompression within cap succeeds cleanly.
	img_ok, hdr_ok, owned_ok, err_ok := prepare_kernel_image(gz[:], context.allocator, 256 * 1024)
	defer if owned_ok { delete(img_ok) }
	testing.expect_value(t, err_ok, Error.None)
	testing.expect_value(t, len(img_ok), len(raw))
	testing.expect_value(t, hdr_ok.magic, ARM64_IMAGE_MAGIC)
}
