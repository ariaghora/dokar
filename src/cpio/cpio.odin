package cpio

import "core:strings"

NEWC_MAGIC  :: "070701"
HEADER_SIZE :: 110
TRAILER     :: "TRAILER!!!"

// Standard POSIX file mode bits for cpio newc entries
S_IFDIR :: u32(0o040000)
S_IFCHR :: u32(0o020000)
S_IFREG :: u32(0o100000)

Entry :: struct {
	path:      string,
	mode:      u32,
	data:      []u8,
	rdevmajor: u32,
	rdevminor: u32,
}

Writer :: struct {
	buf:      [dynamic]u8,
	next_ino: u32,
}

writer_init :: proc(w: ^Writer, initial_cap := 4096, allocator := context.allocator) {
	w.buf = make([dynamic]u8, 0, initial_cap, allocator)
	w.next_ino = 1
}

writer_destroy :: proc(w: ^Writer) {
	delete(w.buf)
}

@(private)
append_hex8 :: proc(buf: ^[dynamic]u8, v: u32) {
	hex := "0123456789ABCDEF"
	tmp: [8]u8
	for i := 7; i >= 0; i -= 1 {
		tmp[i] = hex[(v >> u32((7 - i) * 4)) & 0xF]
	}
	append(buf, ..tmp[:])
}

@(private)
pad_to_4 :: proc(buf: ^[dynamic]u8) {
	rem := len(buf) & 3
	if rem != 0 {
		for _ in 0 ..< (4 - rem) {
			append(buf, 0)
		}
	}
}

@(private)
write_record :: proc(
	w: ^Writer,
	name: string,
	ino: u32,
	mode: u32,
	nlink: u32,
	rdevmajor: u32,
	rdevminor: u32,
	data: []u8,
) {
	clean_name := strings.trim_left(name, "/")
	namesize := u32(len(clean_name) + 1)
	filesize := u32(len(data))

	append(&w.buf, ..transmute([]u8)string(NEWC_MAGIC))
	append_hex8(&w.buf, ino)
	append_hex8(&w.buf, mode)
	append_hex8(&w.buf, 0) // uid
	append_hex8(&w.buf, 0) // gid
	append_hex8(&w.buf, nlink)
	append_hex8(&w.buf, 0) // mtime
	append_hex8(&w.buf, filesize)
	append_hex8(&w.buf, 0) // devmajor
	append_hex8(&w.buf, 0) // devminor
	append_hex8(&w.buf, rdevmajor)
	append_hex8(&w.buf, rdevminor)
	append_hex8(&w.buf, namesize)
	append_hex8(&w.buf, 0) // check

	append(&w.buf, ..transmute([]u8)clean_name)
	append(&w.buf, 0)
	pad_to_4(&w.buf)

	if len(data) > 0 {
		append(&w.buf, ..data)
		pad_to_4(&w.buf)
	}
}

add_dir :: proc(w: ^Writer, path: string, perm: u32 = 0o755) {
	ino := w.next_ino
	w.next_ino += 1
	write_record(w, path, ino, S_IFDIR | (perm & 0o7777), 2, 0, 0, nil)
}

add_char_dev :: proc(w: ^Writer, path: string, major: u32, minor: u32, perm: u32 = 0o600) {
	ino := w.next_ino
	w.next_ino += 1
	write_record(w, path, ino, S_IFCHR | (perm & 0o7777), 1, major, minor, nil)
}

add_file :: proc(w: ^Writer, path: string, data: []u8, perm: u32 = 0o755) {
	ino := w.next_ino
	w.next_ino += 1
	write_record(w, path, ino, S_IFREG | (perm & 0o7777), 1, 0, 0, data)
}

finish :: proc(w: ^Writer) -> []u8 {
	write_record(w, TRAILER, 0, 0, 1, 0, 0, nil)
	return w.buf[:]
}

// Packs a minimal Linux initramfs containing /dev, /dev/console (5,1), and /init.
pack_minimal_initramfs :: proc(init_binary: []u8, allocator := context.allocator) -> []u8 {
	w: Writer
	writer_init(&w, len(init_binary) + 1024, allocator)
	add_dir(&w, "dev", 0o755)
	add_char_dev(&w, "dev/console", 5, 1, 0o600)
	add_file(&w, "init", init_binary, 0o755)
	return finish(&w)
}

Module_File :: struct {
	name: string,
	data: []u8,
}

// Packs an initramfs containing /dev, /dev/console, /init, and optional /lib/modules/<name> files.
pack_initramfs_with_modules :: proc(init_binary: []u8, modules: []Module_File, allocator := context.allocator) -> []u8 {
	total_mod_bytes := 0
	for m in modules {
		total_mod_bytes += len(m.data) + 256
	}
	w: Writer
	writer_init(&w, len(init_binary) + total_mod_bytes + 1024, allocator)
	add_dir(&w, "dev", 0o755)
	add_char_dev(&w, "dev/console", 5, 1, 0o600)
	add_file(&w, "init", init_binary, 0o755)
	if len(modules) > 0 {
		add_dir(&w, "lib", 0o755)
		add_dir(&w, "lib/modules", 0o755)
		path_buf: [256]u8
		for m in modules {
			prefix := "lib/modules/"
			n := copy(path_buf[:], transmute([]u8)prefix)
			n += copy(path_buf[n:], transmute([]u8)m.name)
			add_file(&w, string(path_buf[:n]), m.data, 0o644)
		}
	}
	return finish(&w)
}

// Packs a single file into a standalone newc CPIO member (for in-RAM initramfs concatenation).
pack_single_file :: proc(path: string, data: []u8, perm: u32 = 0o600, allocator := context.allocator) -> []u8 {
	w: Writer
	writer_init(&w, len(data) + 512, allocator)
	add_file(&w, path, data, perm)
	return finish(&w)
}
