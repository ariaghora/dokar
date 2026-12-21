package guest

MAX_CFG_BYTES   :: 32768
MAX_ARGS        :: 256
MAX_ENVS        :: 256
MAX_BIND_MOUNTS :: 8

Bind_Mount :: struct {
	tag:        cstring,
	guest_path: cstring,
	read_only:  bool,
	is_file:    bool,
}

Run_Config :: struct {
	raw:         [MAX_CFG_BYTES]u8,
	raw_len:     int,
	root_dev:    cstring,
	read_only:   bool,
	use_overlay: bool,
	enable_net:  bool,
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
	envc:        int,
	envs:        [MAX_ENVS]cstring,
	mount_count: int,
	mounts:      [MAX_BIND_MOUNTS]Bind_Mount,
	argc:        int,
	argv:        [MAX_ARGS + 1]cstring,
}

parse_run_config :: proc "contextless" (path: cstring, cfg: ^Run_Config) -> bool {
	cfg^ = {}
	cfg.root_dev = "/dev/vda"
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
			break
		}
		if n == 0 {
			break
		}
		total += n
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
		} else if has_prefix(rec, "NET=") {
			cfg.enable_net = (rlen > 4 && rec[4] == '1')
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
						m.is_file = (len(mode_slice) == 7 && has_prefix(mode_slice[2:], ",file"))
						m.guest_path = cstring(&cfg.raw[c2_abs + 1])
					}
				}
			}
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
