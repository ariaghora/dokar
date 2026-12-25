package net

import "core:c"
import "core:fmt"
import "core:os"
import "core:sys/posix"

MAX_SWITCH_PEERS       :: 64
MAX_PEER_ALIASES       :: 8
MAX_PEER_NAME_LEN      :: 64
MAX_SWITCH_PATH_LEN    :: 256
SWITCH_REFRESH_NS      :: i64(250_000_000) // 250ms periodic mtime check
SWITCH_SOCK_RCVBUF     :: c.int(262144)    // 256 KiB (~170 full-MTU Ethernet frames)
SWITCH_SOCK_SNDBUF     :: c.int(65536)     // 64 KiB
DNS_PEER_TTL           :: u32(10)

when ODIN_OS == .Darwin {
	foreign import libsystem_netsw "system:System.framework"

	@(private = "file")
	SW_PROC_PIDT_SHORTBSDINFO :: c.int(13)
	@(private = "file")
	SW_DARWIN_SZOMB :: u32(5)
	@(private = "file")
	SW_DARWIN_PROC_FLAG_INEXIT :: u32(4)

	@(private = "file")
	SW_Proc_BSD_Short_Info :: struct {
		pbsi_pid:    u32,
		pbsi_ppid:   u32,
		pbsi_pgid:   u32,
		pbsi_status: u32,
		pbsi_comm:   [16]u8,
		pbsi_flags:  u32,
		pbsi_uid:    u32,
		pbsi_gid:    u32,
		pbsi_ruid:   u32,
		pbsi_rgid:   u32,
		pbsi_svuid:  u32,
		pbsi_svgid:  u32,
		pbsi_rfu:    u32,
	}

	@(private = "file")
	@(default_calling_convention = "c")
	foreign libsystem_netsw {
		proc_pidinfo :: proc(pid: c.int, flavor: c.int, arg: u64, buffer: rawptr, buffersize: c.int) -> c.int ---
		confstr      :: proc(name: c.int, buf: [^]u8, len: c.size_t) -> c.size_t ---
	}

	@(private = "file")
	SW_CS_DARWIN_USER_TEMP_DIR :: c.int(65537)
}

Switch_Config :: struct {
	enabled:        bool,
	peers_dir:      string,
	network_id:     string,
	container_id:   string,
	container_name: string,
	aliases:        []string,
	pid:            i32,
}

Switch_Peer :: struct {
	active:        bool,
	is_self:       bool,
	has_sock:      bool,
	pid:           i32,
	ip:            [4]u8,
	mac:           [6]u8,
	id:            [16]u8,
	id_len:        u8,
	name:          [MAX_PEER_NAME_LEN]u8,
	name_len:      u8,
	aliases:       [MAX_PEER_ALIASES][MAX_PEER_NAME_LEN]u8,
	alias_lens:    [MAX_PEER_ALIASES]u8,
	alias_count:   u8,
	sock_addr:     posix.sockaddr_un,
	sock_addr_len: posix.socklen_t,
}

Peer_Switch :: struct {
	enabled:             bool,
	sock_fd:             posix.FD,
	self_pid:            i32,
	self_id:             [16]u8,
	self_id_len:         u8,
	peers_dir:           [MAX_SWITCH_PATH_LEN]u8,
	peers_dir_len:       u16,
	fallback_dir:        [MAX_SWITCH_PATH_LEN]u8,
	fallback_dir_len:    u16,
	self_peer_path:      [MAX_SWITCH_PATH_LEN]u8,
	self_peer_path_len:  u16,
	self_sock_path:      [MAX_SWITCH_PATH_LEN]u8,
	self_sock_path_len:  u16,
	last_stat_ns:        i64,
	last_mtime_sec:      i64,
	last_mtime_nsec:     i64,
	has_mtime:           bool,
	peer_count:          int,
	peers:               #soa[MAX_SWITCH_PEERS]Switch_Peer,
}

@(private)
switch_has_ctrl_or_nl :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch == '\r' || ch == '\n' || ch == 0 {
			return true
		}
	}
	return false
}

@(private)
switch_is_valid_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 64 {
		return false
	}
	if id == "." || id == ".." {
		return false
	}
	for i in 0 ..< len(id) {
		ch := id[i]
		if ch == '/' || ch == '\\' || ch == '\r' || ch == '\n' || ch == 0 {
			return false
		}
		if ch == '.' && i + 1 < len(id) && id[i + 1] == '.' {
			return false
		}
	}
	return true
}

// Verifies with lstat() that a socket/peer directory is a real directory (not a symlink),
// owned by the current UID, with strict 0700 permissions (no group/other access bits).
// Zero heap allocations.
switch_verify_secure_dir :: proc(dir_cstr: cstring) -> bool {
	if dir_cstr == nil {
		return false
	}
	st: posix.stat_t
	if posix.lstat(dir_cstr, &st) != .OK {
		return false
	}
	if !posix.S_ISDIR(st.st_mode) {
		return false
	}
	if st.st_uid != posix.getuid() {
		return false
	}
	if (st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}) != {} {
		return false
	}
	return true
}

// Builds a per-UID 0700 fallback directory path for Unix sockets when peers_dir exceeds sun_path.
// Prefers macOS confstr(_CS_DARWIN_USER_TEMP_DIR)/dk-<tag>, falling back to /tmp/dk-<uid>-<tag>.
@(private)
switch_format_fallback_dir :: proc(out: []u8, network_id: string, use_tmp_fallback := false) -> (dir_len: int, ok: bool) {
	tag_buf: [16]u8
	tag_len := 0
	src_tag := network_id if len(network_id) > 0 else "net"
	for i := 0; i < len(src_tag) && tag_len < 12; i += 1 {
		ch := src_tag[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
			tag_buf[tag_len] = ch
			tag_len += 1
		}
	}
	if tag_len == 0 {
		copy(tag_buf[:3], transmute([]u8)string("net"))
		tag_len = 3
	}
	tag := string(tag_buf[:tag_len])

	when ODIN_OS == .Darwin {
		if !use_tmp_fallback {
			user_tmp: [192]u8
			n := confstr(SW_CS_DARWIN_USER_TEMP_DIR, &user_tmp[0], len(user_tmp))
			if n > 1 && int(n) <= len(user_tmp) {
				tlen := int(n) - 1
				for tlen > 1 && user_tmp[tlen - 1] == '/' {
					tlen -= 1
				}
				s := fmt.bprintf(out[:len(out) - 1], "%s/dk-%s", string(user_tmp[:tlen]), tag)
				if len(s) > 0 && len(s) < len(out) {
					out[len(s)] = 0
					return len(s), true
				}
			}
		}
	}

	uid := u32(posix.getuid())
	s := fmt.bprintf(out[:len(out) - 1], "/tmp/dk-%d-%s", uid, tag)
	if len(s) == 0 || len(s) >= len(out) {
		return 0, false
	}
	out[len(s)] = 0
	return len(s), true
}

// Validates a peer `sock=` path before unlink/os.remove/sendto:
// - No control/newline/NUL bytes and no `..` traversal
// - Ends with `.sock` with a non-empty basename
// - Parent directory is either the verified peers_dir, the verified fallback_dir,
//   or a verified per-UID 0700 dk-* socket directory.
switch_is_valid_sock_path :: proc(sock_path: []u8, peers_dir: []u8, fallback_dir: []u8 = nil) -> bool {
	if len(sock_path) < 7 || len(sock_path) >= MAX_SWITCH_PATH_LEN {
		return false
	}
	for i in 0 ..< len(sock_path) {
		ch := sock_path[i]
		if ch == '\r' || ch == '\n' || ch == 0 {
			return false
		}
		if ch == '.' && i + 1 < len(sock_path) && sock_path[i + 1] == '.' {
			return false
		}
	}
	if !bytes_equal_fold(sock_path[len(sock_path) - 5:], ".sock") {
		return false
	}
	last_slash := -1
	for i := len(sock_path) - 1; i >= 0; i -= 1 {
		if sock_path[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash <= 0 {
		return false
	}
	base := sock_path[last_slash + 1:]
	if len(base) <= 5 { // must have at least 1 char before ".sock"
		return false
	}
	parent := sock_path[:last_slash]
	pclean := peers_dir
	for len(pclean) > 1 && pclean[len(pclean) - 1] == '/' {
		pclean = pclean[:len(pclean) - 1]
	}
	parent_cstr_buf: [MAX_SWITCH_PATH_LEN]u8
	if len(parent) >= len(parent_cstr_buf) {
		return false
	}
	copy(parent_cstr_buf[:len(parent)], parent)
	parent_cstr_buf[len(parent)] = 0
	if !switch_verify_secure_dir(cstring(&parent_cstr_buf[0])) {
		return false
	}
	if len(pclean) > 0 && len(parent) == len(pclean) && bytes_has_prefix(parent, string(pclean)) {
		return true
	}
	if len(fallback_dir) > 0 {
		fclean := fallback_dir
		for len(fclean) > 1 && fclean[len(fclean) - 1] == '/' {
			fclean = fclean[:len(fclean) - 1]
		}
		if len(parent) == len(fclean) && bytes_has_prefix(parent, string(fclean)) {
			return true
		}
	}
	// Also accept verified per-UID 0700 fallback dirs under DARWIN_USER_TEMP_DIR or /tmp/dk-<uid>-*.
	uid_prefix_buf: [32]u8
	uid_prefix := fmt.bprintf(uid_prefix_buf[:], "/tmp/dk-%d-", u32(posix.getuid()))
	if bytes_has_prefix(parent, uid_prefix) && len(parent) > len(uid_prefix) {
		// Ensure no extra subdirectory beneath /tmp/dk-<uid>-<tag>
		for k in len(uid_prefix) ..< len(parent) {
			if parent[k] == '/' {
				return false
			}
		}
		return true
	}
	when ODIN_OS == .Darwin {
		user_tmp: [192]u8
		n := confstr(SW_CS_DARWIN_USER_TEMP_DIR, &user_tmp[0], len(user_tmp))
		if n > 1 && int(n) <= len(user_tmp) {
			tlen := int(n) - 1
			for tlen > 1 && user_tmp[tlen - 1] == '/' {
				tlen -= 1
			}
			dk_prefix_buf: [224]u8
			dk_prefix := fmt.bprintf(dk_prefix_buf[:], "%s/dk-", string(user_tmp[:tlen]))
			if bytes_has_prefix(parent, dk_prefix) && len(parent) > len(dk_prefix) {
				for k in len(dk_prefix) ..< len(parent) {
					if parent[k] == '/' {
						return false
					}
				}
				return true
			}
		}
	}
	return false
}

@(private)
switch_copy_cstr :: proc(dst: []u8, src: string) -> (int, bool) {
	if len(src) == 0 || len(src) >= len(dst) {
		return 0, false
	}
	copy(dst[:len(src)], transmute([]u8)src)
	dst[len(src)] = 0
	return len(src), true
}

@(private)
switch_make_sockaddr_un :: proc(path: []u8) -> (addr: posix.sockaddr_un, addr_len: posix.socklen_t, ok: bool) {
	if len(path) == 0 || len(path) >= len(addr.sun_path) {
		return {}, 0, false
	}
	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(path) {
		addr.sun_path[i] = c.char(path[i])
	}
	addr.sun_path[len(path)] = 0
	return addr, posix.socklen_t(size_of(posix.sockaddr_un)), true
}

@(private)
switch_is_pid_alive :: proc(pid: i32) -> bool {
	if pid <= 0 {
		return false
	}
	rc := posix.kill(posix.pid_t(pid), .NONE)
	if rc != .OK {
		return posix.errno() == .EPERM
	}
	when ODIN_OS == .Darwin {
		info: SW_Proc_BSD_Short_Info
		n := proc_pidinfo(c.int(pid), SW_PROC_PIDT_SHORTBSDINFO, 0, &info, c.int(size_of(info)))
		if n <= 0 {
			return posix.errno() == .EPERM
		}
		if info.pbsi_status == SW_DARWIN_SZOMB || (info.pbsi_flags & SW_DARWIN_PROC_FLAG_INEXIT) != 0 {
			return false
		}
	}
	return true
}

@(private)
parse_hex_nibble :: proc(ch: u8) -> (u8, bool) {
	if ch >= '0' && ch <= '9' {
		return ch - '0', true
	}
	if ch >= 'a' && ch <= 'f' {
		return 10 + (ch - 'a'), true
	}
	if ch >= 'A' && ch <= 'F' {
		return 10 + (ch - 'A'), true
	}
	return 0, false
}

@(private)
parse_mac_ascii :: proc(s: []u8) -> (mac: [6]u8, ok: bool) {
	trimmed := trim_ascii_ws(s)
	if len(trimmed) != 17 {
		return {}, false
	}
	for i in 0 ..< 6 {
		base := i * 3
		hi, hok := parse_hex_nibble(trimmed[base])
		lo, lok := parse_hex_nibble(trimmed[base + 1])
		if !hok || !lok {
			return {}, false
		}
		if i < 5 && trimmed[base + 2] != ':' {
			return {}, false
		}
		mac[i] = (hi << 4) | lo
	}
	return mac, true
}

@(private)
parse_i32_ascii :: proc(s: []u8) -> (val: i32, ok: bool) {
	trimmed := trim_ascii_ws(s)
	if len(trimmed) == 0 {
		return 0, false
	}
	acc: i64 = 0
	for ch in trimmed {
		if ch < '0' || ch > '9' {
			return 0, false
		}
		acc = acc * 10 + i64(ch - '0')
		if acc > 0x7FFF_FFFF {
			return 0, false
		}
	}
	return i32(acc), true
}

@(private)
parse_peer_file_bytes :: proc(
	data: []u8,
	out_peer: ^Switch_Peer,
	out_sock_path: []u8,
) -> (sock_len: int, ok: bool) {
	out_peer^ = {}
	has_id := false
	has_ip := false
	has_mac := false

	pos := 0
	for pos < len(data) {
		line_start := pos
		for pos < len(data) && data[pos] != '\n' {
			pos += 1
		}
		line := trim_ascii_ws(data[line_start:pos])
		if pos < len(data) && data[pos] == '\n' {
			pos += 1
		}
		if len(line) == 0 || line[0] == '#' {
			continue
		}

		eq := -1
		for k in 0 ..< len(line) {
			if line[k] == '=' {
				eq = k
				break
			}
		}
		if eq <= 0 || eq + 1 >= len(line) {
			continue
		}
		key := line[:eq]
		val := trim_ascii_ws(line[eq + 1:])
		if len(val) == 0 {
			continue
		}

		if bytes_equal_fold(key, "id") {
			n := min(len(val), len(out_peer.id))
			copy(out_peer.id[:n], val[:n])
			out_peer.id_len = u8(n)
			has_id = n > 0
		} else if bytes_equal_fold(key, "pid") {
			if p, pok := parse_i32_ascii(val); pok {
				out_peer.pid = p
			}
		} else if bytes_equal_fold(key, "ip") {
			if ip, iok := parse_ipv4_strict(val); iok {
				out_peer.ip = ip
				has_ip = true
			}
		} else if bytes_equal_fold(key, "mac") {
			if mac, mok := parse_mac_ascii(val); mok {
				out_peer.mac = mac
				has_mac = true
			}
		} else if bytes_equal_fold(key, "name") {
			n := min(len(val), MAX_PEER_NAME_LEN)
			for k in 0 ..< n {
				out_peer.name[k] = ascii_lower_byte(val[k])
			}
			out_peer.name_len = u8(n)
		} else if bytes_equal_fold(key, "alias") {
			if int(out_peer.alias_count) < MAX_PEER_ALIASES {
				aidx := int(out_peer.alias_count)
				n := min(len(val), MAX_PEER_NAME_LEN)
				for k in 0 ..< n {
					out_peer.aliases[aidx][k] = ascii_lower_byte(val[k])
				}
				out_peer.alias_lens[aidx] = u8(n)
				out_peer.alias_count += 1
			}
		} else if bytes_equal_fold(key, "sock") {
			if len(val) < len(out_sock_path) {
				copy(out_sock_path[:len(val)], val)
				out_sock_path[len(val)] = 0
				sock_len = len(val)
			}
		}
	}

	return sock_len, (has_id && has_ip && has_mac)
}

@(private)
switch_write_peer_file :: proc(
	sw: ^Peer_Switch,
	cfg: Switch_Config,
	guest_ip: [4]u8,
	guest_mac: [6]u8,
) -> bool {
	if !switch_is_valid_id(cfg.container_id) {
		return false
	}
	sock_str := string(sw.self_sock_path[:sw.self_sock_path_len])
	if len(sock_str) == 0 || switch_has_ctrl_or_nl(sock_str) {
		return false
	}

	content: [1024]u8
	pos := 0

	append_str :: proc(buf: []u8, pos: int, s: string) -> int {
		n := min(len(s), len(buf) - pos)
		if n > 0 {
			copy(buf[pos : pos + n], transmute([]u8)s[:n])
		}
		return pos + n
	}
	sanitize_field :: proc(dst: []u8, s: string) -> string {
		n := 0
		for i := 0; i < len(s) && n < len(dst); i += 1 {
			ch := s[i]
			if ch == '\r' || ch == '\n' || ch == 0 {
				continue
			}
			dst[n] = ch
			n += 1
		}
		return string(dst[:n])
	}

	line_buf: [256]u8
	pos = append_str(content[:], pos, fmt.bprintf(line_buf[:], "id=%s\n", cfg.container_id))
	pos = append_str(content[:], pos, fmt.bprintf(line_buf[:], "pid=%d\n", sw.self_pid))
	pos = append_str(content[:], pos, fmt.bprintf(line_buf[:], "ip=%d.%d.%d.%d\n", guest_ip[0], guest_ip[1], guest_ip[2], guest_ip[3]))
	pos = append_str(
		content[:],
		pos,
		fmt.bprintf(
			line_buf[:],
			"mac=%02x:%02x:%02x:%02x:%02x:%02x\n",
			guest_mac[0], guest_mac[1], guest_mac[2], guest_mac[3], guest_mac[4], guest_mac[5],
		),
	)
	clean_buf: [MAX_PEER_NAME_LEN]u8
	if len(cfg.container_name) > 0 {
		cname := sanitize_field(clean_buf[:], cfg.container_name)
		if len(cname) > 0 {
			pos = append_str(content[:], pos, fmt.bprintf(line_buf[:], "name=%s\n", cname))
		}
	}
	pos = append_str(content[:], pos, fmt.bprintf(line_buf[:], "sock=%s\n", sock_str))

	alias_written := 0
	for a in cfg.aliases {
		if len(a) == 0 || alias_written >= MAX_PEER_ALIASES {
			continue
		}
		clean_a := sanitize_field(clean_buf[:], a)
		if len(clean_a) == 0 {
			continue
		}
		pos = append_str(content[:], pos, fmt.bprintf(line_buf[:], "alias=%s\n", clean_a))
		alias_written += 1
	}

	tmp_path: [MAX_SWITCH_PATH_LEN]u8
	tmp_str := fmt.bprintf(
		tmp_path[:len(tmp_path) - 1],
		"%s/.tmp-%s-%d-%x.peer",
		string(sw.peers_dir[:sw.peers_dir_len]),
		cfg.container_id,
		sw.self_pid,
		seed_net_rand_u32(),
	)
	tmp_path[len(tmp_str)] = 0

	fd := posix.open(cstring(&tmp_path[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return false
	}
	_ = posix.fchmod(fd, {.IRUSR, .IWUSR})
	written := 0
	for written < pos {
		n := posix.write(fd, &content[written], c.size_t(pos - written))
		if n <= 0 {
			posix.close(fd)
			_ = posix.unlink(cstring(&tmp_path[0]))
			return false
		}
		written += int(n)
	}
	posix.close(fd)

	if posix.rename(cstring(&tmp_path[0]), cstring(&sw.self_peer_path[0])) != 0 {
		_ = posix.unlink(cstring(&tmp_path[0]))
		return false
	}
	return true
}

// Initializes the daemonless peer-to-peer Unix datagram virtual switch for a named network.
// Creates peers_dir, binds the container's AF_UNIX SOCK_DGRAM socket, atomically publishes
// <peers_dir>/<id>.peer, and loads active siblings while pruning dead-PID stale peers.
switch_init :: proc(sw: ^Peer_Switch, cfg: Switch_Config, guest_ip: [4]u8, guest_mac: [6]u8) -> bool {
	sw^ = {}
	sw.sock_fd = -1
	if !cfg.enabled || len(cfg.peers_dir) == 0 || !switch_is_valid_id(cfg.container_id) {
		return false
	}

	dir_clean := cfg.peers_dir
	for len(dir_clean) > 1 && dir_clean[len(dir_clean) - 1] == '/' {
		dir_clean = dir_clean[:len(dir_clean) - 1]
	}
	dlen, dok := switch_copy_cstr(sw.peers_dir[:], dir_clean)
	if !dok {
		return false
	}
	sw.peers_dir_len = u16(dlen)

	st_check: posix.stat_t
	if posix.lstat(cstring(&sw.peers_dir[0]), &st_check) != .OK {
		if err := os.make_directory_all(dir_clean); err != nil && !os.is_dir(dir_clean) {
			return false
		}
		_ = posix.chmod(cstring(&sw.peers_dir[0]), {.IRUSR, .IWUSR, .IXUSR})
	}
	if !switch_verify_secure_dir(cstring(&sw.peers_dir[0])) {
		return false
	}

	id_n := min(len(cfg.container_id), len(sw.self_id))
	copy(sw.self_id[:id_n], transmute([]u8)cfg.container_id[:id_n])
	sw.self_id_len = u8(id_n)
	sw.self_pid = cfg.pid if cfg.pid > 0 else i32(posix.getpid())

	peer_str := fmt.bprintf(sw.self_peer_path[:len(sw.self_peer_path) - 1], "%s/%s.peer", dir_clean, cfg.container_id)
	if len(peer_str) == 0 || len(peer_str) >= len(sw.self_peer_path) {
		return false
	}
	sw.self_peer_path[len(peer_str)] = 0
	sw.self_peer_path_len = u16(len(peer_str))

	// Prefer <peers_dir>/<id>.sock; fall back to a per-UID 0700 directory
	// (macOS _CS_DARWIN_USER_TEMP_DIR/dk-<tag> or /tmp/dk-<uid>-<tag>) if sun_path (104B) would overflow.
	sample_addr: posix.sockaddr_un
	max_sun := len(sample_addr.sun_path) - 1
	sock_str := fmt.bprintf(sw.self_sock_path[:len(sw.self_sock_path) - 1], "%s/%s.sock", dir_clean, cfg.container_id)
	if len(sock_str) > max_sun {
		fb_len, fb_ok := switch_format_fallback_dir(sw.fallback_dir[:], cfg.network_id, false)
		if fb_ok {
			candidate := fmt.bprintf(sw.self_sock_path[:len(sw.self_sock_path) - 1], "%s/%s.sock", string(sw.fallback_dir[:fb_len]), cfg.container_id)
			if len(candidate) > max_sun {
				fb_len, fb_ok = switch_format_fallback_dir(sw.fallback_dir[:], cfg.network_id, true)
			}
		}
		if !fb_ok {
			return false
		}
		sw.fallback_dir_len = u16(fb_len)
		fb_cstr := cstring(&sw.fallback_dir[0])
		fb_st: posix.stat_t
		if posix.lstat(fb_cstr, &fb_st) != .OK {
			if posix.mkdir(fb_cstr, {.IRUSR, .IWUSR, .IXUSR}) != .OK {
				if err := os.make_directory_all(string(sw.fallback_dir[:fb_len])); err != nil {
					return false
				}
			}
			_ = posix.chmod(fb_cstr, {.IRUSR, .IWUSR, .IXUSR})
		}
		if !switch_verify_secure_dir(fb_cstr) {
			return false
		}
		sock_str = fmt.bprintf(sw.self_sock_path[:len(sw.self_sock_path) - 1], "%s/%s.sock", string(sw.fallback_dir[:fb_len]), cfg.container_id)
	}
	if len(sock_str) == 0 || len(sock_str) > max_sun {
		return false
	}
	sw.self_sock_path[len(sock_str)] = 0
	sw.self_sock_path_len = u16(len(sock_str))

	_ = posix.unlink(cstring(&sw.self_sock_path[0]))

	fd := posix.socket(.UNIX, .DGRAM)
	if fd < 0 {
		return false
	}
	set_nonblocking(fd)
	rcv := SWITCH_SOCK_RCVBUF
	snd := SWITCH_SOCK_SNDBUF
	_ = posix.setsockopt(fd, posix.SOL_SOCKET, .RCVBUF, &rcv, size_of(rcv))
	_ = posix.setsockopt(fd, posix.SOL_SOCKET, .SNDBUF, &snd, size_of(snd))

	addr, addr_len, aok := switch_make_sockaddr_un(sw.self_sock_path[:sw.self_sock_path_len])
	if !aok || posix.bind(fd, (^posix.sockaddr)(&addr), addr_len) != .OK {
		posix.close(fd)
		_ = posix.unlink(cstring(&sw.self_sock_path[0]))
		return false
	}
	_ = posix.chmod(cstring(&sw.self_sock_path[0]), {.IRUSR, .IWUSR})

	sw.sock_fd = fd
	if !switch_write_peer_file(sw, cfg, guest_ip, guest_mac) {
		posix.close(fd)
		sw.sock_fd = -1
		_ = posix.unlink(cstring(&sw.self_sock_path[0]))
		return false
	}

	sw.enabled = true
	switch_refresh_peers(sw)
	sw.last_stat_ns = monotonic_ns()
	return true
}

// Closes the switch Unix socket and atomically removes this container's peer files.
// Zero heap allocations.
switch_destroy :: proc(sw: ^Peer_Switch) {
	if sw.sock_fd >= 0 {
		posix.close(sw.sock_fd)
		sw.sock_fd = -1
	}
	if sw.self_peer_path_len > 0 {
		_ = posix.unlink(cstring(&sw.self_peer_path[0]))
		sw.self_peer_path_len = 0
	}
	if sw.self_sock_path_len > 0 {
		_ = posix.unlink(cstring(&sw.self_sock_path[0]))
		sw.self_sock_path_len = 0
	}
	sw.enabled = false
	sw.peer_count = 0
}

// Rescans peers_dir into the flat #soa peer table, pruning any stale dead-PID peer files.
// Zero Odin heap allocations.
switch_refresh_peers :: proc(sw: ^Peer_Switch) {
	if !sw.enabled || sw.peers_dir_len == 0 {
		return
	}
	if !switch_verify_secure_dir(cstring(&sw.peers_dir[0])) {
		return
	}

	st: posix.stat_t
	if posix.stat(cstring(&sw.peers_dir[0]), &st) == .OK {
		sw.last_mtime_sec = i64(st.st_mtim.tv_sec)
		sw.last_mtime_nsec = i64(st.st_mtim.tv_nsec)
		sw.has_mtime = true
	}

	dirp := posix.opendir(cstring(&sw.peers_dir[0]))
	if dirp == nil {
		return
	}
	defer posix.closedir(dirp)

	for i in 0 ..< MAX_SWITCH_PEERS {
		sw.peers.active[i] = false
	}
	count := 0

	dir_slice := string(sw.peers_dir[:sw.peers_dir_len])
	full_path: [MAX_SWITCH_PATH_LEN]u8
	file_buf: [1024]u8
	sock_buf: [MAX_SWITCH_PATH_LEN]u8

	for {
		ent := posix.readdir(dirp)
		if ent == nil {
			break
		}
		nlen := 0
		for k in 0 ..< len(ent.d_name) {
			if ent.d_name[k] == 0 {
				nlen = k
				break
			}
		}
		if nlen < 6 { // shortest valid: "x.peer"
			continue
		}
		name_bytes := ([^]u8)(&ent.d_name[0])[:nlen]
		if bytes_has_prefix(name_bytes, ".tmp-") {
			continue
		}
		if !bytes_equal_fold(name_bytes[nlen - 5:], ".peer") {
			continue
		}

		fp_str := fmt.bprintf(full_path[:len(full_path) - 1], "%s/%s", dir_slice, string(name_bytes))
		if len(fp_str) == 0 || len(fp_str) >= len(full_path) {
			continue
		}
		full_path[len(fp_str)] = 0

		fd := posix.open(cstring(&full_path[0]), {.CLOEXEC, .NOFOLLOW})
		if fd < 0 {
			continue
		}
		fst: posix.stat_t
		if posix.fstat(fd, &fst) != .OK || !posix.S_ISREG(fst.st_mode) || fst.st_uid != posix.getuid() {
			posix.close(fd)
			continue
		}
		rn: int
		for {
			rn = int(posix.read(fd, &file_buf[0], len(file_buf)))
			if rn < 0 && posix.errno() == .EINTR {
				continue
			}
			break
		}
		posix.close(fd)
		if rn <= 0 {
			continue
		}

		peer: Switch_Peer
		slen, pok := parse_peer_file_bytes(file_buf[:rn], &peer, sock_buf[:])
		if !pok {
			continue
		}

		peers_dir_bytes := sw.peers_dir[:sw.peers_dir_len]
		fb_dir_bytes := sw.fallback_dir[:sw.fallback_dir_len]
		is_self := int(peer.id_len) == int(sw.self_id_len) &&
			bytes_equal_fold(peer.id[:peer.id_len], string(sw.self_id[:sw.self_id_len]))

		if !is_self && peer.pid > 0 && peer.pid != sw.self_pid {
			if !switch_is_pid_alive(peer.pid) {
				// Prune crashed/stale peer metadata and socket file automatically.
				_ = posix.unlink(cstring(&full_path[0]))
				if slen > 0 {
					if switch_is_valid_sock_path(sock_buf[:slen], peers_dir_bytes, fb_dir_bytes) {
						_ = posix.unlink(cstring(&sock_buf[0]))
					}
				} else if switch_is_valid_id(string(peer.id[:peer.id_len])) {
					stale_sock: [MAX_SWITCH_PATH_LEN]u8
					ss := fmt.bprintf(stale_sock[:len(stale_sock) - 1], "%s/%s.sock", dir_slice, string(peer.id[:peer.id_len]))
					if len(ss) > 0 && len(ss) < len(stale_sock) {
						stale_sock[len(ss)] = 0
						if switch_is_valid_sock_path(stale_sock[:len(ss)], peers_dir_bytes, fb_dir_bytes) {
							_ = posix.unlink(cstring(&stale_sock[0]))
						}
					}
				}
				continue
			}
		}

		if count >= MAX_SWITCH_PEERS {
			continue
		}

		if slen == 0 && switch_is_valid_id(string(peer.id[:peer.id_len])) {
			ss := fmt.bprintf(sock_buf[:len(sock_buf) - 1], "%s/%s.sock", dir_slice, string(peer.id[:peer.id_len]))
			if len(ss) > 0 && len(ss) < len(sock_buf) {
				sock_buf[len(ss)] = 0
				slen = len(ss)
			}
		}
		if slen > 0 && switch_is_valid_sock_path(sock_buf[:slen], peers_dir_bytes, fb_dir_bytes) {
			if sa, salen, aok := switch_make_sockaddr_un(sock_buf[:slen]); aok {
				peer.sock_addr = sa
				peer.sock_addr_len = salen
				peer.has_sock = true
			}
		}
		peer.active = true
		peer.is_self = is_self
		sw.peers[count] = peer
		count += 1
	}

	sw.peer_count = count
}

// Re-scans peers_dir only if its mtime changed (or has never been scanned).
// Zero heap allocations.
@(private)
switch_refresh_if_changed :: proc(sw: ^Peer_Switch) {
	if !sw.enabled || sw.peers_dir_len == 0 {
		return
	}
	st: posix.stat_t
	if posix.stat(cstring(&sw.peers_dir[0]), &st) != .OK {
		return
	}
	sec := i64(st.st_mtim.tv_sec)
	nsec := i64(st.st_mtim.tv_nsec)
	if !sw.has_mtime || sec != sw.last_mtime_sec || nsec != sw.last_mtime_nsec {
		switch_refresh_peers(sw)
	}
}

@(private)
switch_maybe_refresh :: proc(sw: ^Peer_Switch, now_ns: i64) {
	if !sw.enabled || sw.peers_dir_len == 0 {
		return
	}
	if now_ns - sw.last_stat_ns < SWITCH_REFRESH_NS {
		return
	}
	sw.last_stat_ns = now_ns
	st: posix.stat_t
	if posix.stat(cstring(&sw.peers_dir[0]), &st) == .OK {
		sec := i64(st.st_mtim.tv_sec)
		nsec := i64(st.st_mtim.tv_nsec)
		if !sw.has_mtime || sec != sw.last_mtime_sec || nsec != sw.last_mtime_nsec {
			switch_refresh_peers(sw)
			return
		}
	}
	for i in 0 ..< sw.peer_count {
		if sw.peers.active[i] && !sw.peers.is_self[i] && sw.peers.pid[i] > 0 && sw.peers.pid[i] != sw.self_pid {
			if !switch_is_pid_alive(sw.peers.pid[i]) {
				switch_refresh_peers(sw)
				return
			}
		}
	}
}

@(private)
switch_find_peer_by_mac :: proc(sw: ^Peer_Switch, mac: [6]u8) -> int {
	for i in 0 ..< sw.peer_count {
		if sw.peers.active[i] && !sw.peers.is_self[i] && sw.peers.mac[i] == mac {
			return i
		}
	}
	return -1
}

@(private)
switch_find_peer_by_ip :: proc(sw: ^Peer_Switch, ip: [4]u8) -> int {
	for i in 0 ..< sw.peer_count {
		if sw.peers.active[i] && !sw.peers.is_self[i] && sw.peers.ip[i] == ip {
			return i
		}
	}
	return -1
}

@(private)
switch_find_peer_by_sockaddr :: proc(sw: ^Peer_Switch, addr: ^posix.sockaddr_un, addr_len: posix.socklen_t) -> int {
	if addr == nil || addr.sun_family != .UNIX {
		return -1
	}
	path_off := int(offset_of(posix.sockaddr_un, sun_path))
	if int(addr_len) <= path_off {
		return -1
	}
	max_path := min(int(addr_len) - path_off, len(addr.sun_path))
	slen := 0
	for slen < max_path && addr.sun_path[slen] != 0 {
		slen += 1
	}
	if slen == 0 {
		return -1
	}
	sender_bytes := ([^]u8)(&addr.sun_path[0])[:slen]
	for i in 0 ..< sw.peer_count {
		if !sw.peers.active[i] || sw.peers.is_self[i] || !sw.peers.has_sock[i] {
			continue
		}
		plen := 0
		for plen < len(sw.peers.sock_addr[i].sun_path) && sw.peers.sock_addr[i].sun_path[plen] != 0 {
			plen += 1
		}
		if plen == slen && bytes_has_prefix(([^]u8)(&sw.peers.sock_addr[i].sun_path[0])[:plen], string(sender_bytes)) {
			return i
		}
	}
	return -1
}

@(private)
switch_send_to_peer :: proc(s: ^Stack, peer_idx: int, frame: []u8) {
	sw := &s.peer_switch
	if peer_idx < 0 || peer_idx >= sw.peer_count || !sw.peers.active[peer_idx] || !sw.peers.has_sock[peer_idx] {
		return
	}
	sa := sw.peers.sock_addr[peer_idx]
	salen := sw.peers.sock_addr_len[peer_idx]
	sent := posix.sendto(sw.sock_fd, raw_data(frame), c.size_t(len(frame)), {}, (^posix.sockaddr)(&sa), salen)
	if sent >= 0 {
		s.stats.switch_tx += 1
	} else {
		s.stats.switch_drops += 1
		err := posix.errno()
		if err == .ENOENT || err == .ECONNREFUSED {
			sw.peers.active[peer_idx] = false
		}
	}
}

@(private)
switch_broadcast_frame :: proc(s: ^Stack, frame: []u8) {
	sw := &s.peer_switch
	for i in 0 ..< sw.peer_count {
		if sw.peers.active[i] && !sw.peers.is_self[i] && sw.peers.has_sock[i] {
			switch_send_to_peer(s, i, frame)
		}
	}
	s.stats.switch_bcast += 1
}

@(private)
ip_in_subnet :: #force_inline proc(ip, net_ip, mask: [4]u8) -> bool {
	return (ip[0] & mask[0]) == (net_ip[0] & mask[0]) &&
		(ip[1] & mask[1]) == (net_ip[1] & mask[1]) &&
		(ip[2] & mask[2]) == (net_ip[2] & mask[2]) &&
		(ip[3] & mask[3]) == (net_ip[3] & mask[3])
}

// Attempts to switch a guest-transmitted Ethernet frame directly to peer VMs on the
// same named network. Returns true if consumed by the switch (must NOT enter NAT),
// or false if the gateway/NAT stack should process it. Zero heap allocations.
@(private)
switch_tx_frame :: proc(s: ^Stack, eth: Eth_Header, eth_frame: []u8) -> bool {
	sw := &s.peer_switch
	if !sw.enabled || sw.sock_fd < 0 {
		return false
	}

	// Egress anti-spoofing: guest Ethernet source MAC must match assigned endpoint MAC.
	if eth.src_mac != s.guest_mac {
		s.stats.switch_drops += 1
		return true
	}

	// 1. ARP: gateway/DNS ARP stays local; peer ARP goes through the virtual switch.
	if eth.ethertype == ETH_TYPE_ARP {
		arp, ok := parse_arp(eth_frame[ETH_HDR_LEN:])
		if !ok {
			return false
		}
		// Egress anti-spoofing: enforce ARP sender hardware & protocol addresses.
		if arp.sha != s.guest_mac || arp.spa != s.guest_ip {
			s.stats.switch_drops += 1
			return true
		}
		if arp.oper == ARP_OP_REQUEST {
			if arp.tpa == s.gateway_ip || arp.tpa == s.dns_ip {
				return false
			}
			idx := switch_find_peer_by_ip(sw, arp.tpa)
			if idx < 0 {
				switch_refresh_if_changed(sw)
				idx = switch_find_peer_by_ip(sw, arp.tpa)
			}
			if idx >= 0 && arp.tpa != arp.spa {
				switch_send_to_peer(s, idx, eth_frame)
			} else {
				switch_broadcast_frame(s, eth_frame)
			}
			return true
		}
		if arp.oper == ARP_OP_REPLY {
			if eth.dst_mac == s.gateway_mac {
				return false
			}
			if eth.dst_mac == BROADCAST_MAC {
				switch_broadcast_frame(s, eth_frame)
				return true
			}
			idx := switch_find_peer_by_mac(sw, eth.dst_mac)
			if idx < 0 {
				switch_refresh_if_changed(sw)
				idx = switch_find_peer_by_mac(sw, eth.dst_mac)
			}
			if idx >= 0 {
				switch_send_to_peer(s, idx, eth_frame)
			}
			return true
		}
		return false
	}

	// 2. Frames addressed explicitly to the gateway MAC always enter the local NAT/DNS/port-forward stack.
	if eth.dst_mac == s.gateway_mac {
		return false
	}

	// 3. IPv4 frames addressed to peer MACs or L2 broadcast/multicast.
	if eth.ethertype == ETH_TYPE_IPV4 {
		// Keep DHCP client broadcasts (UDP port 67) strictly local to this VM's gateway.
		ip_hdr, ip_pay, iok := parse_ipv4(eth_frame[ETH_HDR_LEN:])
		if eth.dst_mac == BROADCAST_MAC && len(eth_frame) >= ETH_HDR_LEN + IPV4_MIN_HDR_LEN + UDP_HDR_LEN {
			if iok && ip_hdr.proto == IP_PROTO_UDP {
				if len(ip_pay) >= UDP_HDR_LEN {
					dst_port := (u16(ip_pay[2]) << 8) | u16(ip_pay[3])
					if dst_port == DHCP_SERVER_PORT {
						return false
					}
				}
			}
		}

		// Egress anti-spoofing: switched IPv4 packets must carry the assigned guest IP.
		if !iok || ip_hdr.src_ip != s.guest_ip {
			s.stats.switch_drops += 1
			return true
		}

		// Broadcast or multicast -> flood to all active non-self peers.
		if eth.dst_mac == BROADCAST_MAC || (eth.dst_mac[0] & 1) != 0 {
			switch_broadcast_frame(s, eth_frame)
			return true
		}

		// Unicast peer Ethernet frame -> forward directly by destination MAC.
		idx := switch_find_peer_by_mac(sw, eth.dst_mac)
		if idx < 0 {
			switch_refresh_if_changed(sw)
			idx = switch_find_peer_by_mac(sw, eth.dst_mac)
		}
		if idx < 0 {
			if ip_in_subnet(ip_hdr.dst_ip, s.guest_ip, s.netmask) {
				idx = switch_find_peer_by_ip(sw, ip_hdr.dst_ip)
			}
		}
		if idx >= 0 {
			switch_send_to_peer(s, idx, eth_frame)
		} else {
			s.stats.switch_drops += 1
		}
		return true
	}

	return false
}

// Drains inbound Ethernet frames from the peer switch Unix datagram socket directly
// into s.rx_ring with zero extra copies and zero heap allocations.
@(private)
switch_poll_rx :: proc(s: ^Stack) -> int {
	sw := &s.peer_switch
	if !sw.enabled || sw.sock_fd < 0 {
		return 0
	}
	emitted := 0
	for _ in 0 ..< 32 {
		if rx_ring_free(&s.rx_ring) == 0 {
			break
		}
		slot_buf, slot_ok := rx_ring_alloc(&s.rx_ring)
		if !slot_ok {
			s.stats.rx_dropped += 1
			break
		}
		sender: posix.sockaddr_un
		sender_len := posix.socklen_t(size_of(sender))
		rn := posix.recvfrom(sw.sock_fd, &slot_buf[0], c.size_t(len(slot_buf)), {}, (^posix.sockaddr)(&sender), &sender_len)
		if rn <= 0 {
			break
		}
		if rn < ETH_HDR_LEN {
			s.stats.malformed_dropped += 1
			continue
		}
		// Verify sender sockaddr_un belongs to a known active peer on this switch.
		peer_idx := switch_find_peer_by_sockaddr(sw, &sender, sender_len)
		if peer_idx < 0 {
			switch_refresh_if_changed(sw)
			peer_idx = switch_find_peer_by_sockaddr(sw, &sender, sender_len)
		}
		if peer_idx < 0 {
			s.stats.switch_drops += 1
			continue
		}
		dst_mac: [6]u8
		src_mac: [6]u8
		copy(dst_mac[:], slot_buf[0:6])
		copy(src_mac[:], slot_buf[6:12])
		if src_mac != sw.peers.mac[peer_idx] {
			s.stats.switch_drops += 1
			continue
		}
		if src_mac == s.guest_mac {
			continue
		}
		is_for_us := dst_mac == s.guest_mac || dst_mac == BROADCAST_MAC || (dst_mac[0] & 1) != 0
		if !is_for_us {
			continue
		}
		rx_ring_commit(&s.rx_ring, u16(rn))
		s.stats.rx_frames += 1
		s.stats.switch_rx += 1
		emitted += 1
	}
	return emitted
}

@(private)
switch_match_peers_for_dns :: proc(sw: ^Peer_Switch, name: string, out_ips: [][4]u8) -> int {
	count := 0
	for i in 0 ..< sw.peer_count {
		if !sw.peers.active[i] {
			continue
		}
		matched := false
		if sw.peers.name_len[i] > 0 && bytes_equal_fold(sw.peers.name[i][:sw.peers.name_len[i]], name) {
			matched = true
		} else if sw.peers.id_len[i] > 0 && bytes_equal_fold(sw.peers.id[i][:sw.peers.id_len[i]], name) {
			matched = true
		} else {
			acount := int(sw.peers.alias_count[i])
			for a in 0 ..< acount {
				alen := int(sw.peers.alias_lens[i][a])
				if alen > 0 && bytes_equal_fold(sw.peers.aliases[i][a][:alen], name) {
					matched = true
					break
				}
			}
		}
		if !matched {
			continue
		}
		ip := sw.peers.ip[i]
		dup := false
		for k in 0 ..< count {
			if out_ips[k] == ip {
				dup = true
				break
			}
		}
		if !dup && count < len(out_ips) {
			out_ips[count] = ip
			count += 1
		}
	}
	return count
}

// Resolves a DNS query name against active container names, short IDs, and --network-alias
// entries on the same named network. Refreshes the peer table once on miss if peers_dir changed.
// Zero heap allocations.
@(private)
switch_resolve_dns_ipv4 :: proc(sw: ^Peer_Switch, qname: string, out_ips: [][4]u8) -> int {
	if !sw.enabled || len(out_ips) == 0 {
		return 0
	}
	h := qname
	if len(h) > 0 && h[len(h) - 1] == '.' {
		h = h[:len(h) - 1]
	}
	if len(h) == 0 {
		return 0
	}
	n := switch_match_peers_for_dns(sw, h, out_ips)
	if n > 0 {
		return n
	}
	switch_refresh_if_changed(sw)
	return switch_match_peers_for_dns(sw, h, out_ips)
}
