package cpio

import "core:strconv"
import "core:testing"

@(private)
parse_hex8 :: proc(b: []u8) -> (u32, bool) {
	v, ok := strconv.parse_u64_of_base(string(b), 16)
	return u32(v), ok
}

@(test)
test_cpio_newc_minimal_initramfs :: proc(t: ^testing.T) {
	fake_init := []u8{0x7f, 'E', 'L', 'F', 0x02, 0x01, 0x01} // 7 bytes (unaligned!)
	archive := pack_minimal_initramfs(fake_init)
	defer delete(archive)

	testing.expect_value(t, len(archive) % 4, 0)

	// Parse back every entry in the archive and verify newc format strictly.
	pos := 0
	Entry_Check :: struct {
		name:      string,
		mode:      u32,
		filesize:  u32,
		rdevmajor: u32,
		rdevminor: u32,
	}
	expected := []Entry_Check{
		{name = "dev", mode = S_IFDIR | 0o755, filesize = 0, rdevmajor = 0, rdevminor = 0},
		{name = "dev/console", mode = S_IFCHR | 0o600, filesize = 0, rdevmajor = 5, rdevminor = 1},
		{name = "init", mode = S_IFREG | 0o755, filesize = u32(len(fake_init)), rdevmajor = 0, rdevminor = 0},
		{name = TRAILER, mode = 0, filesize = 0, rdevmajor = 0, rdevminor = 0},
	}

	for exp in expected {
		testing.expect_value(t, pos % 4, 0)
		testing.expect(t, pos + HEADER_SIZE <= len(archive), "header fits in archive")
		hdr := archive[pos:pos + HEADER_SIZE]
		testing.expect_value(t, string(hdr[0:6]), NEWC_MAGIC)

		mode, ok_mode := parse_hex8(hdr[14:22])
		filesize, ok_fs := parse_hex8(hdr[54:62])
		rdevmaj, ok_maj := parse_hex8(hdr[78:86])
		rdevmin, ok_min := parse_hex8(hdr[86:94])
		namesize, ok_ns := parse_hex8(hdr[94:102])
		testing.expect(t, ok_mode && ok_fs && ok_maj && ok_min && ok_ns, "valid hex8 fields")

		testing.expect_value(t, mode, exp.mode)
		testing.expect_value(t, filesize, exp.filesize)
		testing.expect_value(t, rdevmaj, exp.rdevmajor)
		testing.expect_value(t, rdevmin, exp.rdevminor)

		name_start := pos + HEADER_SIZE
		name_bytes := archive[name_start:name_start + int(namesize) - 1]
		testing.expect_value(t, string(name_bytes), exp.name)
		testing.expect_value(t, archive[name_start + int(namesize) - 1], u8(0))

		pos = (name_start + int(namesize) + 3) & ~int(3)
		if filesize > 0 {
			file_bytes := archive[pos:pos + int(filesize)]
			testing.expect_value(t, len(file_bytes), len(fake_init))
			for i in 0 ..< len(fake_init) {
				testing.expect_value(t, file_bytes[i], fake_init[i])
			}
			pos = (pos + int(filesize) + 3) & ~int(3)
		}
	}

	testing.expect_value(t, pos, len(archive))
}

@(test)
test_cpio_strips_leading_slashes :: proc(t: ^testing.T) {
	w: Writer
	writer_init(&w)
	defer writer_destroy(&w)

	add_file(&w, "/etc/hostname", transmute([]u8)string("dokar\n"), 0o644)
	out := finish(&w)

	// Name immediately follows 110-byte header and must not start with '/'
	testing.expect_value(t, string(out[HEADER_SIZE:HEADER_SIZE + len("etc/hostname")]), "etc/hostname")
}

@(test)
test_cpio_packs_modules_and_single_file_overlay :: proc(t: ^testing.T) {
	fake_init := []u8{0x7f, 'E', 'L', 'F'}
	mods := [2]Module_File{
		{name = "virtio_mmio.ko", data = []u8{1, 2, 3}},
		{name = "virtio_blk.ko", data = []u8{4, 5, 6, 7}},
	}
	archive := pack_initramfs_with_modules(fake_init, mods[:])
	defer delete(archive)

	testing.expect_value(t, len(archive) % 4, 0)

	// Verify both module paths appear with exact payloads.
	pos := 0
	seen_mmio := false
	seen_blk := false
	for pos + HEADER_SIZE <= len(archive) {
		hdr := archive[pos : pos + HEADER_SIZE]
		testing.expect_value(t, string(hdr[0:6]), NEWC_MAGIC)
		filesize, _ := parse_hex8(hdr[54:62])
		namesize, _ := parse_hex8(hdr[94:102])
		name := string(archive[pos + HEADER_SIZE : pos + HEADER_SIZE + int(namesize) - 1])
		pos = (pos + HEADER_SIZE + int(namesize) + 3) & ~int(3)
		payload := archive[pos : pos + int(filesize)]
		if filesize > 0 {
			pos = (pos + int(filesize) + 3) & ~int(3)
		}
		if name == "lib/modules/virtio_mmio.ko" {
			testing.expect_value(t, len(payload), 3)
			testing.expect_value(t, payload[2], u8(3))
			seen_mmio = true
		} else if name == "lib/modules/virtio_blk.ko" {
			testing.expect_value(t, len(payload), 4)
			testing.expect_value(t, payload[3], u8(7))
			seen_blk = true
		} else if name == TRAILER {
			break
		}
	}
	testing.expect(t, seen_mmio && seen_blk, "both kernel modules must be packed under lib/modules/")

	overlay := pack_single_file("dokar.cfg", transmute([]u8)string("mode=run\n"))
	defer delete(overlay)
	testing.expect_value(t, len(overlay) % 4, 0)
	testing.expect_value(t, string(overlay[HEADER_SIZE : HEADER_SIZE + len("dokar.cfg")]), "dokar.cfg")
}
