package guest

import "base:intrinsics"

// Zero-allocation byte/string/TTY/environment utilities for guest PID 1.

// Provide freestanding strlen in case LLVM loop-idiom recognition lowers a NUL-scan loop to strlen.
@(export, link_name="strlen")
_freestanding_strlen :: proc "c" (s: [^]u8) -> uint {
	if s == nil {
		return 0
	}
	n: uint = 0
	for intrinsics.volatile_load(&s[n]) != 0 {
		n += 1
	}
	return n
}

cstr_len :: proc "contextless" (s: cstring) -> int {
	return int(_freestanding_strlen(([^]u8)(s)))
}

cstr_bytes :: proc "contextless" (s: cstring) -> []u8 {
	if s == nil {
		return nil
	}
	p := ([^]u8)(s)
	return p[:cstr_len(s)]
}

bytes_eq :: proc "contextless" (a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i := 0; i < len(a); i += 1 {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

has_prefix :: proc "contextless" (s: []u8, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	for i := 0; i < len(prefix); i += 1 {
		if s[i] != prefix[i] {
			return false
		}
	}
	return true
}

find_byte :: proc "contextless" (s: []u8, b: u8) -> int {
	for i := 0; i < len(s); i += 1 {
		if s[i] == b {
			return i
		}
	}
	return -1
}

copy_bytes :: proc "contextless" (dst: []u8, src: []u8) -> int {
	n := len(src)
	if n > len(dst) {
		n = len(dst)
	}
	for i := 0; i < n; i += 1 {
		dst[i] = src[i]
	}
	return n
}

zero_bytes :: proc "contextless" (dst: []u8) {
	for i := 0; i < len(dst); i += 1 {
		dst[i] = 0
	}
}

append_str :: proc "contextless" (dst: []u8, pos: int, s: string) -> int {
	p := pos
	for i := 0; i < len(s) && p < len(dst); i += 1 {
		dst[p] = s[i]
		p += 1
	}
	return p
}

append_bytes :: proc "contextless" (dst: []u8, pos: int, s: []u8) -> int {
	p := pos
	for i := 0; i < len(s) && p < len(dst); i += 1 {
		dst[p] = s[i]
		p += 1
	}
	return p
}

append_cstr :: proc "contextless" (dst: []u8, pos: int, s: cstring) -> int {
	return append_bytes(dst, pos, cstr_bytes(s))
}

append_u64 :: proc "contextless" (dst: []u8, pos: int, val: u64) -> int {
	p := pos
	if val == 0 {
		if p < len(dst) {
			dst[p] = '0'
			p += 1
		}
		return p
	}
	tmp: [24]u8
	n := 0
	v := val
	for v > 0 {
		tmp[n] = u8('0' + (v % 10))
		n += 1
		v /= 10
	}
	for i := 0; i < n && p < len(dst); i += 1 {
		dst[p] = tmp[n - 1 - i]
		p += 1
	}
	return p
}

parse_u32 :: proc "contextless" (s: []u8) -> (u32, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val: u64 = 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		val = val * 10 + u64(c - '0')
		if val > 0xFFFF_FFFF {
			return 0, false
		}
	}
	return u32(val), true
}

parse_u64_hex :: proc "contextless" (s: []u8) -> (u64, bool) {
	if len(s) == 0 || len(s) > 16 {
		return 0, false
	}
	val: u64 = 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		d: u64
		if c >= '0' && c <= '9' {
			d = u64(c - '0')
		} else if c >= 'a' && c <= 'f' {
			d = u64(c - 'a' + 10)
		} else if c >= 'A' && c <= 'F' {
			d = u64(c - 'A' + 10)
		} else {
			return 0, false
		}
		val = (val << 4) | d
	}
	return val, true
}

parse_i64 :: proc "contextless" (s: []u8) -> (i64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val: u64 = 0
	max_i64 :: u64(0x7FFF_FFFF_FFFF_FFFF)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if val > (max_i64 - d) / 10 {
			return 0, false
		}
		val = val * 10 + d
	}
	return i64(val), true
}

parse_int_decimal :: proc "contextless" (s: []u8) -> int {
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	neg := false
	if i < len(s) && (s[i] == '-' || s[i] == '+') {
		neg = (s[i] == '-')
		i += 1
	}
	val := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		val = val * 10 + int(s[i] - '0')
		i += 1
	}
	return neg ? -val : val
}

write_all :: proc "contextless" (fd: i32, data: []u8) {
	off := 0
	for off < len(data) {
		n := sys_write(fd, &data[off], len(data) - off)
		if n < 0 {
			if -n == EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break
		}
		off += n
	}
}

write_all_str :: proc "contextless" (fd: i32, s: string) {
	if len(s) == 0 {
		return
	}
	write_all(fd, ([^]u8)(raw_data(s))[:len(s)])
}

tcdrain :: proc "contextless" (fd: i32) {
	if fd >= 0 {
		_ = sys_ioctl(fd, TCSBRK, 1)
	}
}

set_fd_raw :: proc "contextless" (fd: i32) {
	tio: Termios
	if sys_ioctl(fd, TCGETS, uintptr(&tio)) == 0 {
		tio.c_iflag &= ~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON)
		tio.c_oflag &= ~OPOST
		tio.c_lflag &= ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN)
		tio.c_cflag &= ~(CSIZE | PARENB | HUPCL)
		tio.c_cflag |= CS8 | CLOCAL | CREAD
		tio.c_cc[VMIN] = 1
		tio.c_cc[VTIME] = 0
		_ = sys_ioctl(fd, TCSETS, uintptr(&tio))
	}
}

set_fd_cooked_tty :: proc "contextless" (fd: i32) {
	tio: Termios
	if sys_ioctl(fd, TCGETS, uintptr(&tio)) == 0 {
		tio.c_iflag = ICRNL | IXON
		tio.c_oflag = OPOST | ONLCR
		tio.c_cflag = CS8 | CREAD | CLOCAL
		tio.c_lflag = ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN
		tio.c_cc[VINTR] = 3
		tio.c_cc[VQUIT] = 28
		tio.c_cc[VERASE] = 127
		tio.c_cc[VKILL] = 21
		tio.c_cc[VEOF] = 4
		tio.c_cc[VSUSP] = 26
		tio.c_cc[VMIN] = 1
		tio.c_cc[VTIME] = 0
		_ = sys_ioctl(fd, TCSETS, uintptr(&tio))
	}
}

log_err_fd :: proc "contextless" (fd: i32, msg: string) {
	write_all_str(fd, "dokar /init error: ")
	write_all_str(fd, msg)
	write_all_str(fd, "\n")
}

log_err_bytes_fd :: proc "contextless" (fd: i32, msg: []u8) {
	write_all_str(fd, "dokar /init error: ")
	write_all(fd, msg)
	write_all_str(fd, "\n")
}

log_err_errno_fd :: proc "contextless" (fd: i32, msg: string, err: int) {
	write_all_str(fd, "dokar /init error: ")
	write_all_str(fd, msg)
	write_all_str(fd, ": ")
	write_all_str(fd, errno_name(err))
	write_all_str(fd, "\n")
}

log_err_bytes_errno_fd :: proc "contextless" (fd: i32, msg: []u8, err: int) {
	write_all_str(fd, "dokar /init error: ")
	write_all(fd, msg)
	write_all_str(fd, ": ")
	write_all_str(fd, errno_name(err))
	write_all_str(fd, "\n")
}

write_child_err :: proc "contextless" (msg: string, detail: cstring, err: int) {
	write_all_str(STDERR_FILENO, "dokar: ")
	write_all_str(STDERR_FILENO, msg)
	if detail != nil && cstr_len(detail) > 0 {
		write_all_str(STDERR_FILENO, " ")
		write_all(STDERR_FILENO, cstr_bytes(detail))
	}
	write_all_str(STDERR_FILENO, ": ")
	write_all_str(STDERR_FILENO, errno_name(err))
	write_all_str(STDERR_FILENO, "\n")
}

join_root_path :: proc "contextless" (dst: []u8, root: cstring, sub: string) -> cstring {
	if len(dst) == 0 {
		return nil
	}
	p := append_cstr(dst[:len(dst) - 1], 0, root)
	p = append_str(dst[:len(dst) - 1], p, sub)
	dst[p] = 0
	return cstring(&dst[0])
}

// ============================================================================
// Fixed-capacity static environment table & zero-allocation execvp
// ============================================================================

MAX_ENV_TABLE :: 320
ENV_ARENA_CAP :: 65536

Env_Table :: struct {
	arena:     [ENV_ARENA_CAP]u8,
	arena_pos: int,
	entries:   [MAX_ENV_TABLE]cstring,
	count:     int,
}

g_env: Env_Table

env_reset :: proc "contextless" (t: ^Env_Table) {
	t.arena_pos = 0
	t.count = 0
}

env_key_matches :: proc "contextless" (entry: cstring, key: []u8) -> bool {
	eb := cstr_bytes(entry)
	if len(eb) <= len(key) || eb[len(key)] != '=' {
		return false
	}
	for i := 0; i < len(key); i += 1 {
		if eb[i] != key[i] {
			return false
		}
	}
	return true
}

env_unset :: proc "contextless" (t: ^Env_Table, key: string) {
	kb := ([^]u8)(raw_data(key))[:len(key)]
	for i := 0; i < t.count; i += 1 {
		if env_key_matches(t.entries[i], kb) {
			for j := i; j + 1 < t.count; j += 1 {
				t.entries[j] = t.entries[j + 1]
			}
			t.count -= 1
			return
		}
	}
}

env_set_kv :: proc "contextless" (t: ^Env_Table, key: []u8, val: []u8) {
	if len(key) == 0 {
		return
	}
	need := len(key) + 1 + len(val) + 1
	if t.arena_pos + need > ENV_ARENA_CAP {
		return
	}
	start := t.arena_pos
	pos := start
	for i := 0; i < len(key); i += 1 {
		t.arena[pos] = key[i]
		pos += 1
	}
	t.arena[pos] = '='
	pos += 1
	for i := 0; i < len(val); i += 1 {
		t.arena[pos] = val[i]
		pos += 1
	}
	t.arena[pos] = 0
	t.arena_pos = pos + 1

	entry := cstring(&t.arena[start])
	for i := 0; i < t.count; i += 1 {
		if env_key_matches(t.entries[i], key) {
			t.entries[i] = entry
			return
		}
	}
	if t.count < MAX_ENV_TABLE {
		t.entries[t.count] = entry
		t.count += 1
	}
}

env_set_str :: proc "contextless" (t: ^Env_Table, key, val: string) {
	kb := ([^]u8)(raw_data(key))[:len(key)]
	vb := ([^]u8)(raw_data(val))[:len(val)]
	env_set_kv(t, kb, vb)
}

env_set_entry_cstr :: proc "contextless" (t: ^Env_Table, kv: cstring) {
	b := cstr_bytes(kv)
	eq := find_byte(b, '=')
	if eq <= 0 {
		return
	}
	env_set_kv(t, b[:eq], b[eq + 1:])
}

env_get :: proc "contextless" (t: ^Env_Table, key: string) -> ([]u8, bool) {
	kb := ([^]u8)(raw_data(key))[:len(key)]
	for i := 0; i < t.count; i += 1 {
		if env_key_matches(t.entries[i], kb) {
			eb := cstr_bytes(t.entries[i])
			return eb[len(kb) + 1:], true
		}
	}
	return nil, false
}

// execvp_with_env searches PATH if file contains no '/' and returns positive errno on failure.
execvp_with_env :: proc "contextless" (file: cstring, argv: [^]cstring, env: ^Env_Table) -> int {
	envp: [MAX_ENV_TABLE + 1]cstring
	for i := 0; i < env.count; i += 1 {
		envp[i] = env.entries[i]
	}
	envp[env.count] = nil

	fb := cstr_bytes(file)
	if len(fb) == 0 {
		return ENOENT
	}

	if find_byte(fb, '/') >= 0 {
		r := sys_execve(file, argv, &envp[0])
		err := -r
		if err == ENOEXEC {
			return exec_via_sh(file, argv, &envp[0])
		}
		return err
	}

	default_path := "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
	path_bytes, has_path := env_get(env, "PATH")
	if !has_path {
		path_bytes = ([^]u8)(raw_data(default_path))[:len(default_path)]
	}

	cand: [4096]u8
	seen_eacces := false
	last_err := ENOENT

	start := 0
	for start <= len(path_bytes) {
		end := start
		for end < len(path_bytes) && path_bytes[end] != ':' {
			end += 1
		}
		dir := path_bytes[start:end]

		pos := 0
		if len(dir) == 0 {
			pos = append_str(cand[:len(cand) - 1], pos, ".")
		} else {
			pos = append_bytes(cand[:len(cand) - 1], pos, dir)
		}
		if pos > 0 && cand[pos - 1] != '/' && pos < len(cand) - 1 {
			cand[pos] = '/'
			pos += 1
		}
		if pos + len(fb) < len(cand) {
			pos = append_bytes(cand[:len(cand) - 1], pos, fb)
			cand[pos] = 0
			r := sys_execve(cstring(&cand[0]), argv, &envp[0])
			err := -r
			if err == ENOEXEC {
				return exec_via_sh(cstring(&cand[0]), argv, &envp[0])
			}
			if err == EACCES {
				seen_eacces = true
			} else if err != ENOENT && err != ENOTDIR {
				return err
			}
			last_err = err
		}

		if end == len(path_bytes) {
			break
		}
		start = end + 1
	}

	return seen_eacces ? EACCES : last_err
}

@(private)
exec_via_sh :: proc "contextless" (script_path: cstring, orig_argv: [^]cstring, envp: [^]cstring) -> int {
	sh_argv: [MAX_ARGS + 3]cstring
	sh_argv[0] = "/bin/sh"
	sh_argv[1] = script_path
	i := 1
	for i < MAX_ARGS && orig_argv[i] != nil {
		sh_argv[i + 1] = orig_argv[i]
		i += 1
	}
	sh_argv[i + 1] = nil
	r := sys_execve("/bin/sh", &sh_argv[0], envp)
	return -r
}
