package ext2

import "core:strconv"
import "core:strings"

@(private)
TAR_MAX_META_SIZE :: 1024 * 1024 // 1 MiB ceiling for PAX / GNU LongName / LongLink metadata

@(private)
parse_tar_octal :: proc(field: []u8) -> u64 {
	// Handle GNU base-256 binary encoding (high bit set)
	if len(field) > 0 && (field[0] & 0x80) != 0 {
		v: u64 = u64(field[0] & 0x7F)
		for i in 1 ..< len(field) {
			if v > (max(u64) >> 8) {
				return max(u64)
			}
			v = (v << 8) | u64(field[i])
		}
		return v
	}
	// Trim leading spaces/NULs and trailing spaces/NULs
	start := 0
	for start < len(field) && (field[start] == ' ' || field[start] == 0) {
		start += 1
	}
	end := start
	for end < len(field) && field[end] >= '0' && field[end] <= '7' {
		end += 1
	}
	if end == start {
		return 0
	}
	v, _ := strconv.parse_u64_of_base(string(field[start:end]), 8)
	return v
}

@(private)
cstr_field :: proc(field: []u8) -> string {
	end := 0
	for end < len(field) && field[end] != 0 {
		end += 1
	}
	return string(field[:end])
}

@(private)
is_zero_block :: proc(blk: []u8) -> bool {
	for b in blk {
		if b != 0 {
			return false
		}
	}
	return true
}

@(private)
Pax_Overrides :: struct {
	path:       string,
	linkpath:   string,
	size:       i64,
	has_size:   bool,
	mtime:      u32,
	mtime_nsec: u32,
	has_mtime:  bool,
}

@(private)
pax_overrides_clear :: proc(p: ^Pax_Overrides, allocator := context.allocator) {
	if len(p.path) > 0 {
		delete(p.path, allocator)
		p.path = ""
	}
	if len(p.linkpath) > 0 {
		delete(p.linkpath, allocator)
		p.linkpath = ""
	}
	p.size = 0
	p.has_size = false
	p.mtime = 0
	p.mtime_nsec = 0
	p.has_mtime = false
}

// Parses a POSIX PAX timestamp string "<sec>[.<frac>]" into seconds + nanoseconds (0..999_999_999).
@(private)
parse_pax_mtime :: proc(val: string) -> (sec: u32, nsec: u32, ok: bool) {
	if len(val) == 0 {
		return 0, 0, false
	}
	dot := strings.index_byte(val, '.')
	sec_str := val if dot < 0 else val[:dot]
	if len(sec_str) == 0 {
		return 0, 0, false
	}
	sec_u64, sok := strconv.parse_u64_of_base(sec_str, 10)
	if !sok {
		return 0, 0, false
	}
	ns: u32 = 0
	if dot >= 0 {
		frac := val[dot + 1:]
		mul := u32(100_000_000)
		for i in 0 ..< len(frac) {
			ch := frac[i]
			if ch < '0' || ch > '9' {
				return 0, 0, false
			}
			if mul > 0 {
				ns += u32(ch - '0') * mul
				mul /= 10
			}
		}
	}
	return u32(sec_u64 & 0xFFFF_FFFF), ns, true
}

@(private)
parse_pax_records :: proc(data: []u8, pax: ^Pax_Overrides, allocator := context.allocator) {
	if len(data) > TAR_MAX_META_SIZE {
		return
	}
	pos := 0
	for pos < len(data) {
		// Format: "<decimal_len> <key>=<value>\n"
		sp := pos
		for sp < len(data) && data[sp] != ' ' {
			sp += 1
		}
		if sp >= len(data) {
			break
		}
		rec_len, ok := strconv.parse_int(string(data[pos:sp]))
		if !ok || rec_len <= (sp - pos) + 1 || rec_len > len(data) - pos {
			break
		}
		rec := string(data[sp + 1 : pos + rec_len])
		rec = strings.trim_right(rec, "\n")
		if strings.has_prefix(rec, "path=") {
			delete(pax.path, allocator)
			pax.path = strings.clone(rec[5:], allocator)
		} else if strings.has_prefix(rec, "linkpath=") {
			delete(pax.linkpath, allocator)
			pax.linkpath = strings.clone(rec[9:], allocator)
		} else if strings.has_prefix(rec, "size=") {
			if sz, sz_ok := strconv.parse_i64(rec[5:]); sz_ok && sz >= 0 {
				pax.size = sz
				pax.has_size = true
			}
		} else if strings.has_prefix(rec, "mtime=") {
			if sec, nsec, mok := parse_pax_mtime(rec[6:]); mok {
				pax.mtime = sec
				pax.mtime_nsec = nsec
				pax.has_mtime = true
			}
		}
		pos += rec_len
	}
}

Tar_Stats :: struct {
	dirs:      int,
	files:     int,
	symlinks:  int,
	hardlinks: int,
}

// Unpacks a raw .tar, gzip-compressed .tar.gz, or zstd-compressed .tar.zst archive
// (auto-detected by magic bytes) directly into an ext2 Builder.
// Also ensures /dev, /proc, /sys, /tmp, /root, /etc exist for clean Linux boot.
unpack_tar_bytes :: proc(b: ^Builder, archive_bytes: []u8, allocator := context.allocator) -> (stats: Tar_Stats, ok: bool) {
	tar_data, _, owned, dec_ok := decompress_layer_bytes(archive_bytes, allocator)
	if !dec_ok {
		return stats, false
	}
	defer if owned { delete(tar_data, allocator) }

	pax: Pax_Overrides
	gnu_longname := ""
	gnu_longlink := ""
	defer {
		pax_overrides_clear(&pax, allocator)
		delete(gnu_longname, allocator)
		delete(gnu_longlink, allocator)
	}

	// Defer hardlinks until end of pass in case tar emits hardlink target ordering variations.
	Deferred_Hardlink :: struct {
		path:   string,
		target: string,
	}
	hardlinks := make([dynamic]Deferred_Hardlink, 0, 16, allocator)
	defer {
		for hl in hardlinks {
			delete(hl.path, allocator)
			delete(hl.target, allocator)
		}
		delete(hardlinks)
	}

	pos := 0
	for len(tar_data) - pos >= 512 {
		hdr := tar_data[pos : pos + 512]
		pos += 512
		if is_zero_block(hdr) {
			break
		}

		typeflag := hdr[156]
		raw_size := parse_tar_octal(hdr[124:136])
		if pax.has_size && typeflag != 'x' && typeflag != 'g' && typeflag != 'L' && typeflag != 'K' {
			if pax.size < 0 {
				return stats, false
			}
			raw_size = u64(pax.size)
		}
		if raw_size > u64(max(int) - 511) {
			return stats, false
		}
		size := int(raw_size)
		if size > len(tar_data) - pos {
			return stats, false
		}
		if (typeflag == 'x' || typeflag == 'g' || typeflag == 'L' || typeflag == 'K') && size > TAR_MAX_META_SIZE {
			return stats, false
		}
		payload := tar_data[pos : pos + size]
		padded := (size + 511) & ~int(511)
		if padded > len(tar_data) - pos {
			pos = len(tar_data)
		} else {
			pos += padded
		}

		switch typeflag {
		case 'x':
			parse_pax_records(payload, &pax, allocator)
			continue
		case 'g':
			// Global PAX header — ignore
			continue
		case 'L':
			delete(gnu_longname, allocator)
			gnu_longname = strings.clone(strings.trim_right(string(payload), "\x00"), allocator)
			continue
		case 'K':
			delete(gnu_longlink, allocator)
			gnu_longlink = strings.clone(strings.trim_right(string(payload), "\x00"), allocator)
			continue
		}

		// Resolve entry path: PAX > GNU LongName > ustar prefix+name
		name_buf: [512]u8
		entry_path := ""
		if len(pax.path) > 0 {
			entry_path = pax.path
		} else if len(gnu_longname) > 0 {
			entry_path = gnu_longname
		} else {
			prefix := cstr_field(hdr[345:500])
			name := cstr_field(hdr[0:100])
			if len(prefix) > 0 {
				n := copy(name_buf[:], transmute([]u8)prefix)
				if n < len(name_buf) {
					name_buf[n] = '/'
					n += 1
				}
				n += copy(name_buf[n:], transmute([]u8)name)
				entry_path = string(name_buf[:n])
			} else {
				entry_path = name
			}
		}

		link_target := cstr_field(hdr[157:257])
		if len(pax.linkpath) > 0 {
			link_target = pax.linkpath
		} else if len(gnu_longlink) > 0 {
			link_target = gnu_longlink
		}

		mode := u16(parse_tar_octal(hdr[100:108]) & 0o7777)
		uid := u16(parse_tar_octal(hdr[108:116]) & 0xFFFF)
		gid := u16(parse_tar_octal(hdr[116:124]) & 0xFFFF)
		mtime := u32(parse_tar_octal(hdr[136:148]) & 0xFFFF_FFFF)
		mtime_nsec := u32(0)
		if pax.has_mtime {
			mtime = pax.mtime
			mtime_nsec = pax.mtime_nsec
		}

		// Handle V7 tar directories encoded as typeflag 0/'0' with trailing '/'.
		if (typeflag == '0' || typeflag == 0) && size == 0 && strings.has_suffix(entry_path, "/") {
			typeflag = '5'
		}

		switch typeflag {
		case '5':
			if _, dok := add_dir(b, entry_path, mode, uid, gid, mtime, mtime_nsec); !dok {
				return stats, false
			}
			stats.dirs += 1
		case '0', 0:
			if _, fok := add_file(b, entry_path, payload, mode, uid, gid, mtime, mtime_nsec); !fok {
				return stats, false
			}
			stats.files += 1
		case '2':
			if _, sok := add_symlink(b, entry_path, link_target, uid, gid, mtime, mtime_nsec); !sok {
				return stats, false
			}
			stats.symlinks += 1
		case '1':
			append(&hardlinks, Deferred_Hardlink{
				path   = strings.clone(entry_path, allocator),
				target = strings.clone(link_target, allocator),
			})
		}

		// Clear per-entry overrides
		pax_overrides_clear(&pax, allocator)
		if len(gnu_longname) > 0 {
			delete(gnu_longname, allocator)
			gnu_longname = ""
		}
		if len(gnu_longlink) > 0 {
			delete(gnu_longlink, allocator)
			gnu_longlink = ""
		}
	}

	for hl in hardlinks {
		if add_hardlink(b, hl.path, hl.target) {
			stats.hardlinks += 1
		}
	}

	// Guarantee core Linux mountpoint directories exist.
	req_dirs := [5]string{"dev", "proc", "sys", "etc", "root"}
	for req_dir in req_dirs {
		if _, exists := b.path_to_ino[req_dir]; !exists {
			_, _ = add_dir(b, req_dir, 0o755)
		}
	}
	if _, exists := b.path_to_ino["tmp"]; !exists {
		_, _ = add_dir(b, "tmp", 0o1777)
	}

	return stats, true
}
