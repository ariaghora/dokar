package guest

// Zero-allocation freestanding /etc/passwd and /etc/group lookup for guest /init and exec.

Resolved_User :: struct {
	uid:       u32,
	gid:       u32,
	has_uid:   bool,
	has_gid:   bool,
	has_home:  bool,
	home_buf:  [256]u8,
	home_len:  int,
	has_uname: bool,
	uname_buf: [128]u8,
	uname_len: int,
}

@(private = "file")
parse_passwd_line :: proc "contextless" (
	line: []u8,
	target_name: []u8,
	out_uid: ^u32,
	out_gid: ^u32,
	home_buf: []u8,
	home_len: ^int,
) -> bool {
	if len(line) == 0 || line[0] == '#' {
		return false
	}
	// Format: name:passwd:uid:gid:gecos:home:shell
	fields: [7][]u8
	fidx := 0
	start := 0
	for i := 0; i <= len(line); i += 1 {
		if i == len(line) || line[i] == ':' {
			if fidx < 7 {
				fields[fidx] = line[start:i]
			}
			fidx += 1
			start = i + 1
		}
	}
	if fidx < 6 {
		return false
	}
	if !bytes_eq(fields[0], target_name) {
		return false
	}
	u, uok := parse_u32(fields[2])
	g, gok := parse_u32(fields[3])
	if !uok || !gok {
		return false
	}
	out_uid^ = u
	out_gid^ = g
	if home_len != nil && len(home_buf) > 0 {
		home_len^ = copy_bytes(home_buf, fields[5])
	}
	return true
}

@(private = "file")
parse_passwd_line_by_uid :: proc "contextless" (
	line: []u8,
	target_uid: u32,
	out_gid: ^u32,
	uname_buf: []u8,
	uname_len: ^int,
	home_buf: []u8,
	home_len: ^int,
) -> bool {
	if len(line) == 0 || line[0] == '#' {
		return false
	}
	fields: [7][]u8
	fidx := 0
	start := 0
	for i := 0; i <= len(line); i += 1 {
		if i == len(line) || line[i] == ':' {
			if fidx < 7 {
				fields[fidx] = line[start:i]
			}
			fidx += 1
			start = i + 1
		}
	}
	if fidx < 6 {
		return false
	}
	u, uok := parse_u32(fields[2])
	g, gok := parse_u32(fields[3])
	if !uok || !gok || u != target_uid {
		return false
	}
	out_gid^ = g
	if uname_len != nil && len(uname_buf) > 0 {
		uname_len^ = copy_bytes(uname_buf, fields[0])
	}
	if home_len != nil && len(home_buf) > 0 {
		home_len^ = copy_bytes(home_buf, fields[5])
	}
	return true
}

@(private = "file")
parse_group_line :: proc "contextless" (
	line: []u8,
	target_name: []u8,
	out_gid: ^u32,
) -> bool {
	if len(line) == 0 || line[0] == '#' {
		return false
	}
	// Format: name:passwd:gid:members
	fields: [4][]u8
	fidx := 0
	start := 0
	for i := 0; i <= len(line); i += 1 {
		if i == len(line) || line[i] == ':' {
			if fidx < 4 {
				fields[fidx] = line[start:i]
			}
			fidx += 1
			start = i + 1
		}
	}
	if fidx < 3 {
		return false
	}
	if !bytes_eq(fields[0], target_name) {
		return false
	}
	g, gok := parse_u32(fields[2])
	if !gok {
		return false
	}
	out_gid^ = g
	return true
}

lookup_passwd_by_name :: proc "contextless" (
	path: cstring,
	name: []u8,
	out_uid: ^u32,
	out_gid: ^u32,
	home_buf: []u8,
	home_len: ^int,
) -> bool {
	if len(name) == 0 {
		return false
	}
	fd := sys_open(path, O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return false
	}

	read_buf: [2048]u8
	line_buf: [1024]u8
	line_len := 0
	line_overflow := false
	found := false

	for !found {
		n := sys_read(fd, &read_buf[0], len(read_buf))
		if n < 0 {
			if -n == EINTR {
				continue
			}
			break
		}
		if n == 0 {
			if line_len > 0 && !line_overflow {
				eff := line_len
				if eff > 0 && line_buf[eff - 1] == '\r' {
					eff -= 1
				}
				if parse_passwd_line(line_buf[:eff], name, out_uid, out_gid, home_buf, home_len) {
					found = true
				}
			}
			break
		}
		for i := 0; i < n; i += 1 {
			ch := read_buf[i]
			if ch == '\n' {
				if !line_overflow && line_len > 0 {
					eff := line_len
					if eff > 0 && line_buf[eff - 1] == '\r' {
						eff -= 1
					}
					if parse_passwd_line(line_buf[:eff], name, out_uid, out_gid, home_buf, home_len) {
						found = true
						break
					}
				}
				line_len = 0
				line_overflow = false
			} else if !line_overflow {
				if line_len < len(line_buf) {
					line_buf[line_len] = ch
					line_len += 1
				} else {
					line_overflow = true
				}
			}
		}
	}

	_ = sys_close(fd)
	return found
}

lookup_passwd_by_uid :: proc "contextless" (
	path: cstring,
	target_uid: u32,
	out_gid: ^u32,
	uname_buf: []u8,
	uname_len: ^int,
	home_buf: []u8,
	home_len: ^int,
) -> bool {
	fd := sys_open(path, O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return false
	}

	read_buf: [2048]u8
	line_buf: [1024]u8
	line_len := 0
	line_overflow := false
	found := false

	for !found {
		n := sys_read(fd, &read_buf[0], len(read_buf))
		if n < 0 {
			if -n == EINTR {
				continue
			}
			break
		}
		if n == 0 {
			if line_len > 0 && !line_overflow {
				eff := line_len
				if eff > 0 && line_buf[eff - 1] == '\r' {
					eff -= 1
				}
				if parse_passwd_line_by_uid(line_buf[:eff], target_uid, out_gid, uname_buf, uname_len, home_buf, home_len) {
					found = true
				}
			}
			break
		}
		for i := 0; i < n; i += 1 {
			ch := read_buf[i]
			if ch == '\n' {
				if !line_overflow && line_len > 0 {
					eff := line_len
					if eff > 0 && line_buf[eff - 1] == '\r' {
						eff -= 1
					}
					if parse_passwd_line_by_uid(line_buf[:eff], target_uid, out_gid, uname_buf, uname_len, home_buf, home_len) {
						found = true
						break
					}
				}
				line_len = 0
				line_overflow = false
			} else if !line_overflow {
				if line_len < len(line_buf) {
					line_buf[line_len] = ch
					line_len += 1
				} else {
					line_overflow = true
				}
			}
		}
	}

	_ = sys_close(fd)
	return found
}

lookup_group_by_name :: proc "contextless" (
	path: cstring,
	name: []u8,
	out_gid: ^u32,
) -> bool {
	if len(name) == 0 {
		return false
	}
	fd := sys_open(path, O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return false
	}

	read_buf: [2048]u8
	line_buf: [1024]u8
	line_len := 0
	line_overflow := false
	found := false

	for !found {
		n := sys_read(fd, &read_buf[0], len(read_buf))
		if n < 0 {
			if -n == EINTR {
				continue
			}
			break
		}
		if n == 0 {
			if line_len > 0 && !line_overflow {
				eff := line_len
				if eff > 0 && line_buf[eff - 1] == '\r' {
					eff -= 1
				}
				if parse_group_line(line_buf[:eff], name, out_gid) {
					found = true
				}
			}
			break
		}
		for i := 0; i < n; i += 1 {
			ch := read_buf[i]
			if ch == '\n' {
				if !line_overflow && line_len > 0 {
					eff := line_len
					if eff > 0 && line_buf[eff - 1] == '\r' {
						eff -= 1
					}
					if parse_group_line(line_buf[:eff], name, out_gid) {
						found = true
						break
					}
				}
				line_len = 0
				line_overflow = false
			} else if !line_overflow {
				if line_len < len(line_buf) {
					line_buf[line_len] = ch
					line_len += 1
				} else {
					line_overflow = true
				}
			}
		}
	}

	_ = sys_close(fd)
	return found
}

// Resolves a Docker-compatible user spec (<user|uid>[:<group|gid>]) against
// /etc/passwd and /etc/group inside the mounted container rootfs.
resolve_user_spec :: proc "contextless" (
	spec: []u8,
	out: ^Resolved_User,
	err_buf: []u8,
) -> (err_len: int, ok: bool) {
	out^ = {}
	if len(spec) == 0 {
		p := append_str(err_buf, 0, "empty user specification")
		return p, false
	}

	colon := find_byte(spec, ':')
	user_tok := spec
	group_tok: []u8 = nil
	has_group_tok := false

	if colon >= 0 {
		user_tok = spec[:colon]
		group_tok = spec[colon + 1:]
		has_group_tok = true
		if len(user_tok) == 0 || len(group_tok) == 0 || find_byte(group_tok, ':') >= 0 {
			p := append_str(err_buf, 0, "invalid user specification: ")
			p = append_bytes(err_buf, p, spec)
			return p, false
		}
	}

	// Resolve user token (numeric UID or /etc/passwd name).
	if u, uok := parse_u32(user_tok); uok {
		out.uid = u
		out.has_uid = true
		if !has_group_tok {
			p_gid: u32 = 0
			ulen := 0
			hlen := 0
			if lookup_passwd_by_uid("/etc/passwd", u, &p_gid, out.uname_buf[:], &ulen, out.home_buf[:], &hlen) {
				out.gid = p_gid
				out.uname_len = ulen
				out.has_uname = (ulen > 0)
				out.home_len = hlen
				out.has_home = (hlen > 0)
			}
			out.has_gid = true
		}
	} else {
		p_uid: u32 = 0
		p_gid: u32 = 0
		hlen := 0
		if !lookup_passwd_by_name("/etc/passwd", user_tok, &p_uid, &p_gid, out.home_buf[:], &hlen) {
			p := append_str(err_buf, 0, "unable to find user '")
			p = append_bytes(err_buf, p, user_tok)
			p = append_str(err_buf, p, "': no matching entries in /etc/passwd")
			return p, false
		}
		out.uid = p_uid
		out.has_uid = true
		out.home_len = hlen
		out.has_home = (hlen > 0)
		out.uname_len = copy_bytes(out.uname_buf[:], user_tok)
		out.has_uname = (out.uname_len > 0)
		if !has_group_tok {
			out.gid = p_gid
			out.has_gid = true
		}
	}

	// Resolve optional group token (numeric GID or /etc/group name).
	if has_group_tok {
		if g, gok := parse_u32(group_tok); gok {
			out.gid = g
			out.has_gid = true
		} else {
			g_gid: u32 = 0
			if !lookup_group_by_name("/etc/group", group_tok, &g_gid) {
				p := append_str(err_buf, 0, "unable to find group '")
				p = append_bytes(err_buf, p, group_tok)
				p = append_str(err_buf, p, "': no matching entries in /etc/group")
				return p, false
			}
			out.gid = g_gid
			out.has_gid = true
		}
	}

	return 0, true
}
