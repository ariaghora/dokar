package guest

MAX_CFG_BYTES    :: 65536
MAX_ARGS         :: 256
MAX_ENVS         :: 256
MAX_BIND_MOUNTS  :: 8
MAX_EXTRA_HOSTS  :: 32
MAX_TMPFS_MOUNTS :: 16
MAX_OVERLAY_LOWER_DEVS :: 15

TMPFS_FLAG_RDONLY :: u32(1 << 0)
TMPFS_FLAG_NOSUID :: u32(1 << 1)
TMPFS_FLAG_NODEV  :: u32(1 << 2)
TMPFS_FLAG_NOEXEC :: u32(1 << 3)

Bind_Mount :: struct {
	tag:        cstring,
	guest_path: cstring,
	file_name:  cstring,
	read_only:  bool,
	is_file:    bool,
	is_volume:  bool,
}

Extra_Host :: struct {
	hostname: cstring,
	ip:       cstring,
}

Tmpfs_Mount :: struct {
	guest_path: cstring,
	options:    cstring,
	flags:      uintptr,
}

Run_Config :: struct {
	raw:         [MAX_CFG_BYTES]u8,
	raw_len:     int,
	root_dev:    cstring,
	overlay_upper_dev: cstring,
	overlay_lower_count: int,
	overlay_lower_devs:  [MAX_OVERLAY_LOWER_DEVS]cstring,
	read_only:   bool,
	use_overlay: bool,
	enable_net:  bool,
	snap_idle:   bool,
	time_sec:    i64,
	time_nsec:   i64,
	has_time:    bool,
	net_ip:      [4]u8,
	net_mask:    [4]u8,
	net_gw:      [4]u8,
	net_dns:     [4]u8,
	is_tty:      bool,
	rows:        int,
	cols:        int,
	workdir:     cstring,
	hostname:    cstring,
	user_spec:   cstring,
	uid:         u32,
	gid:         u32,
	has_uid:     bool,
	has_gid:     bool,
	cap_drop_mask:     u64,
	has_cap_drop_mask: bool,
	envc:        int,
	envs:        [MAX_ENVS]cstring,
	mount_count:      int,
	mounts:           [MAX_BIND_MOUNTS]Bind_Mount,
	extra_host_count: int,
	extra_hosts:      [MAX_EXTRA_HOSTS]Extra_Host,
	tmpfs_count:      int,
	tmpfs_mounts:     [MAX_TMPFS_MOUNTS]Tmpfs_Mount,
	docker_sock:      cstring,
	console_hvc:      bool,
	rosetta_tag:      cstring,
	rosetta_cache:    bool,
	argc:        int,
	argv:        [MAX_ARGS + 1]cstring,
}

@(private)
parse_ipv4_cfg :: proc "contextless" (s: []u8) -> (ip: [4]u8, ok: bool) {
	octet_idx := 0
	val: u32 = 0
	digits := 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= '0' && ch <= '9' {
			val = val * 10 + u32(ch - '0')
			if val > 255 {
				return {}, false
			}
			digits += 1
		} else if ch == '.' {
			if digits == 0 || octet_idx >= 3 {
				return {}, false
			}
			ip[octet_idx] = u8(val)
			octet_idx += 1
			val = 0
			digits = 0
		} else {
			return {}, false
		}
	}
	if digits == 0 || octet_idx != 3 {
		return {}, false
	}
	ip[3] = u8(val)
	return ip, true
}

parse_run_config :: proc "contextless" (path: cstring, cfg: ^Run_Config) -> bool {
	cfg^ = {}
	cfg.root_dev = "/dev/vda"
	cfg.net_ip = {10, 0, 2, 15}
	cfg.net_mask = {255, 255, 255, 0}
	cfg.net_gw = {10, 0, 2, 2}
	cfg.net_dns = {10, 0, 2, 3}
	cfg.rows = 24
	cfg.cols = 80

	fd := sys_open(path, O_RDONLY)
	if fd < 0 {
		return false
	}

	total := 0
	for total < MAX_CFG_BYTES - 1 {
		n := sys_read(fd, &cfg.raw[total], (MAX_CFG_BYTES - 1) - total)
		if n < 0 {
			if -n == EINTR {
				continue
			}
			_ = sys_close(fd)
			return false
		}
		if n == 0 {
			break
		}
		total += n
	}
	// Fail closed if /dokar.cfg exceeded MAX_CFG_BYTES - 1 (truncation would drop trailing entries).
	if total == MAX_CFG_BYTES - 1 {
		probe: [1]u8
		for {
			extra := sys_read(fd, &probe[0], 1)
			if extra < 0 && -extra == EINTR {
				continue
			}
			if extra != 0 {
				_ = sys_close(fd)
				return false
			}
			break
		}
	}
	_ = sys_close(fd)
	cfg.raw[total] = 0
	cfg.raw_len = total

	pos := 0
	for pos < total {
		rec_start := pos
		for pos < total && cfg.raw[pos] != 0 {
			pos += 1
		}
		rlen := pos - rec_start
		pos += 1 // skip NUL terminator
		if rlen == 0 {
			continue
		}
		rec := cfg.raw[rec_start : rec_start + rlen]

		if has_prefix(rec, "ROOT=") {
			if rlen > 5 {
				cfg.root_dev = cstring(&cfg.raw[rec_start + 5])
			}
		} else if has_prefix(rec, "RO=") {
			cfg.read_only = (rlen > 3 && rec[3] == '1')
		} else if has_prefix(rec, "OVERLAY=") {
			cfg.use_overlay = (rlen > 8 && rec[8] == '1')
		} else if has_prefix(rec, "OVERLAY_LOWER_DEV=") {
			if rlen > 18 && cfg.overlay_lower_count < MAX_OVERLAY_LOWER_DEVS {
				cfg.overlay_lower_devs[cfg.overlay_lower_count] = cstring(&cfg.raw[rec_start + 18])
				cfg.overlay_lower_count += 1
			}
		} else if has_prefix(rec, "OVERLAY_UPPER_DEV=") {
			if rlen > 18 {
				cfg.overlay_upper_dev = cstring(&cfg.raw[rec_start + 18])
			}
		} else if has_prefix(rec, "NET=") {
			cfg.enable_net = (rlen > 4 && rec[4] == '1')
		} else if has_prefix(rec, "SNAP_IDLE=") {
			cfg.snap_idle = (rlen > 10 && rec[10] == '1')
		} else if has_prefix(rec, "TIME_SEC=") {
			if v, ok := parse_i64(rec[9:]); ok && v > 0 {
				cfg.time_sec = v
				cfg.has_time = true
			}
		} else if has_prefix(rec, "TIME_NSEC=") {
			if v, ok := parse_i64(rec[10:]); ok && v >= 0 && v < 1_000_000_000 {
				cfg.time_nsec = v
			}
		} else if has_prefix(rec, "NET_IP=") {
			if ip, ok := parse_ipv4_cfg(rec[7:]); ok {
				cfg.net_ip = ip
			}
		} else if has_prefix(rec, "NET_MASK=") {
			if ip, ok := parse_ipv4_cfg(rec[9:]); ok {
				cfg.net_mask = ip
			}
		} else if has_prefix(rec, "NET_GW=") {
			if ip, ok := parse_ipv4_cfg(rec[7:]); ok {
				cfg.net_gw = ip
			}
		} else if has_prefix(rec, "NET_DNS=") {
			if ip, ok := parse_ipv4_cfg(rec[8:]); ok {
				cfg.net_dns = ip
			}
		} else if has_prefix(rec, "TTY=") {
			cfg.is_tty = (rlen > 4 && rec[4] == '1')
		} else if has_prefix(rec, "ROWS=") {
			cfg.rows = parse_int_decimal(rec[5:])
		} else if has_prefix(rec, "COLS=") {
			cfg.cols = parse_int_decimal(rec[5:])
		} else if has_prefix(rec, "WORKDIR=") {
			if rlen > 8 {
				cfg.workdir = cstring(&cfg.raw[rec_start + 8])
			} else {
				cfg.workdir = nil
			}
		} else if has_prefix(rec, "HOSTNAME=") {
			if rlen > 9 {
				cfg.hostname = cstring(&cfg.raw[rec_start + 9])
			} else {
				cfg.hostname = nil
			}
		} else if has_prefix(rec, "USER=") {
			if rlen > 5 {
				cfg.user_spec = cstring(&cfg.raw[rec_start + 5])
			} else {
				cfg.user_spec = nil
			}
		} else if has_prefix(rec, "UID=") {
			if v, ok := parse_u32(rec[4:]); ok {
				cfg.uid = v
				cfg.has_uid = true
			}
		} else if has_prefix(rec, "GID=") {
			if v, ok := parse_u32(rec[4:]); ok {
				cfg.gid = v
				cfg.has_gid = true
			}
		} else if has_prefix(rec, "CAP_DROP_MASK=") {
			if v, ok := parse_u64_hex(rec[14:]); ok {
				cfg.cap_drop_mask = v
				cfg.has_cap_drop_mask = true
			}
		} else if has_prefix(rec, "ENV=") {
			if cfg.envc < MAX_ENVS {
				cfg.envs[cfg.envc] = cstring(&cfg.raw[rec_start + 4])
				cfg.envc += 1
			}
		} else if has_prefix(rec, "MOUNT=") {
			if cfg.mount_count < MAX_BIND_MOUNTS {
				rest := rec[6:]
				c1 := find_byte(rest, ':')
				if c1 > 0 {
					mode_part := rest[c1 + 1:]
					c2 := find_byte(mode_part, ':')
					if c2 > 0 && c2 + 1 < len(mode_part) && mode_part[c2 + 1] == '/' {
						c1_abs := rec_start + 6 + c1
						c2_abs := c1_abs + 1 + c2
						cfg.raw[c1_abs] = 0
						cfg.raw[c2_abs] = 0
						mode_slice := cfg.raw[c1_abs + 1 : c2_abs]
						m := &cfg.mounts[cfg.mount_count]
						cfg.mount_count += 1
						m.tag = cstring(&cfg.raw[rec_start + 6])
						m.read_only = has_prefix(mode_slice, "ro")
						if len(mode_slice) == 7 && has_prefix(mode_slice[2:], ",file") {
							m.is_file = true
						} else if len(mode_slice) > 8 && has_prefix(mode_slice[2:], ",file=") {
							fname := mode_slice[8:]
							valid_fname := len(fname) > 0 && len(fname) < 255 &&
								!(len(fname) == 1 && fname[0] == '.') &&
								!(len(fname) == 2 && fname[0] == '.' && fname[1] == '.') &&
								find_byte(fname, '/') < 0
							if valid_fname {
								m.is_file = true
								m.file_name = cstring(&cfg.raw[c1_abs + 1 + 8])
							} else {
								cfg.mount_count -= 1
								cfg.mounts[cfg.mount_count] = {}
								continue
							}
						} else if len(mode_slice) == 6 && has_prefix(mode_slice[2:], ",vol") {
							m.is_volume = true
						}
						m.guest_path = cstring(&cfg.raw[c2_abs + 1])
					}
				}
			}
		} else if has_prefix(rec, "HOST=") {
			if cfg.extra_host_count < MAX_EXTRA_HOSTS {
				rest := rec[5:]
				colon := find_byte(rest, ':')
				if colon > 0 && colon + 1 < len(rest) {
					colon_abs := rec_start + 5 + colon
					cfg.raw[colon_abs] = 0
					eh := &cfg.extra_hosts[cfg.extra_host_count]
					cfg.extra_host_count += 1
					eh.hostname = cstring(&cfg.raw[rec_start + 5])
					eh.ip = cstring(&cfg.raw[colon_abs + 1])
				}
			}
		} else if has_prefix(rec, "TMPFS=") {
			if cfg.tmpfs_count < MAX_TMPFS_MOUNTS {
				rest := rec[6:]
				c1 := find_byte(rest, ':')
				if c1 > 0 {
					after_flags := rest[c1 + 1:]
					c2 := find_byte(after_flags, ':')
					if c2 >= 0 && c2 + 1 < len(after_flags) && after_flags[c2 + 1] == '/' {
						if raw_flags, fok := parse_u32(rest[:c1]); fok {
							c1_abs := rec_start + 6 + c1
							c2_abs := c1_abs + 1 + c2
							cfg.raw[c1_abs] = 0
							cfg.raw[c2_abs] = 0
							mflags: uintptr = 0
							if (raw_flags & TMPFS_FLAG_RDONLY) != 0 {
								mflags |= MS_RDONLY
							}
							if (raw_flags & TMPFS_FLAG_NOSUID) != 0 {
								mflags |= MS_NOSUID
							}
							if (raw_flags & TMPFS_FLAG_NODEV) != 0 {
								mflags |= MS_NODEV
							}
							if (raw_flags & TMPFS_FLAG_NOEXEC) != 0 {
								mflags |= MS_NOEXEC
							}
							tm := &cfg.tmpfs_mounts[cfg.tmpfs_count]
							cfg.tmpfs_count += 1
							tm.flags = mflags
							if c2 > 0 {
								tm.options = cstring(&cfg.raw[c1_abs + 1])
							}
							tm.guest_path = cstring(&cfg.raw[c2_abs + 1])
						}
					}
				}
			}
		} else if has_prefix(rec, "DOCKER_SOCK=") {
			if rlen > 12 && rec[12] == '/' {
				cfg.docker_sock = cstring(&cfg.raw[rec_start + 12])
			}
		} else if has_prefix(rec, "CONSOLE=") {
			if rlen > 8 && bytes_eq(rec[8:], transmute([]u8)string("hvc")) {
				cfg.console_hvc = true
			}
		} else if has_prefix(rec, "ROSETTA_TAG=") {
			if rlen > 12 {
				cfg.rosetta_tag = cstring(&cfg.raw[rec_start + 12])
			}
		} else if has_prefix(rec, "ROSETTA_CACHE=") {
			cfg.rosetta_cache = (rlen > 14 && rec[14] == '1')
		} else if has_prefix(rec, "ARG=") {
			if cfg.argc < MAX_ARGS {
				cfg.argv[cfg.argc] = cstring(&cfg.raw[rec_start + 4])
				cfg.argc += 1
			}
		}
	}

	if cfg.argc == 0 {
		cfg.argv[0] = "/bin/sh"
		cfg.argc = 1
	}
	cfg.argv[cfg.argc] = nil
	return true
}
