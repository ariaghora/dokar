package guest

// Binary Exec Protocol over /dev/ttyAMA2 (matches src/vmm/exec_proto.odin).

EXEC_MAGIC_0     :: u8('D')
EXEC_MAGIC_1     :: u8('E')
EXEC_HEADER_SIZE :: 8
EXEC_MAX_PAYLOAD :: 65536

EXEC_MSG_START     :: u8(1)
EXEC_MSG_STDIN     :: u8(2)
EXEC_MSG_STDIN_EOF :: u8(3)
EXEC_MSG_STDOUT    :: u8(4)
EXEC_MSG_STDERR    :: u8(5)
EXEC_MSG_WINCH     :: u8(6)
EXEC_MSG_SIGNAL    :: u8(7)
EXEC_MSG_EXIT      :: u8(8)
EXEC_MSG_ERROR     :: u8(9)

EXEC_FLAG_TTY        :: u8(1 << 0)
EXEC_FLAG_STDIN_OPEN :: u8(1 << 1)
EXEC_FLAG_HAS_UID    :: u8(1 << 2)
EXEC_FLAG_HAS_GID    :: u8(1 << 3)
EXEC_FLAG_DETACH     :: u8(1 << 4)
EXEC_FLAG_HAS_USER_SPEC :: u8(1 << 5)

Exec_Rx_Parser :: struct {
	hdr:         [EXEC_HEADER_SIZE]u8,
	hdr_pos:     int,
	msg_type:    u8,
	payload_len: u32,
	payload_pos: int,
	payload:     [EXEC_MAX_PAYLOAD + 1]u8,
}

Exec_Session :: struct {
	active:       bool,
	pid:          i32,
	in_fd:        i32,
	out_fd:       i32,
	err_fd:       i32,
	use_tty:      bool,
	child_exited: bool,
	exit_code:    i32,
}

g_exec_str_arena: [EXEC_MAX_PAYLOAD + 1024]u8

exec_get_u16le :: proc "contextless" (p: []u8) -> u16 {
	return u16(p[0]) | (u16(p[1]) << 8)
}

exec_get_u32le :: proc "contextless" (p: []u8) -> u32 {
	return u32(p[0]) | (u32(p[1]) << 8) | (u32(p[2]) << 16) | (u32(p[3]) << 24)
}

exec_put_u32le :: proc "contextless" (p: []u8, v: u32) {
	p[0] = u8(v & 0xFF)
	p[1] = u8((v >> 8) & 0xFF)
	p[2] = u8((v >> 16) & 0xFF)
	p[3] = u8((v >> 24) & 0xFF)
}

exec_send_frame :: proc "contextless" (fd: i32, msg_type: u8, payload: []u8) {
	if fd < 0 || len(payload) > EXEC_MAX_PAYLOAD {
		return
	}
	hdr: [EXEC_HEADER_SIZE]u8
	hdr[0] = EXEC_MAGIC_0
	hdr[1] = EXEC_MAGIC_1
	hdr[2] = msg_type
	hdr[3] = 0
	exec_put_u32le(hdr[4:], u32(len(payload)))
	write_all(fd, hdr[:])
	if len(payload) > 0 {
		write_all(fd, payload)
	}
}

exec_send_exit :: proc "contextless" (fd: i32, exit_code: i32) {
	body: [4]u8
	exec_put_u32le(body[:], u32(exit_code))
	exec_send_frame(fd, EXEC_MSG_EXIT, body[:])
}

exec_send_error :: proc "contextless" (fd: i32, msg: string) {
	if len(msg) == 0 {
		return
	}
	n := len(msg)
	if n > EXEC_MAX_PAYLOAD {
		n = EXEC_MAX_PAYLOAD
	}
	exec_send_frame(fd, EXEC_MSG_ERROR, ([^]u8)(raw_data(msg))[:n])
}

exec_session_close_fds :: proc "contextless" (es: ^Exec_Session) {
	if es.in_fd >= 0 {
		old_in := es.in_fd
		es.in_fd = -1
		if old_in != es.out_fd {
			_ = sys_close(old_in)
		}
	}
	if es.out_fd >= 0 {
		_ = sys_close(es.out_fd)
		es.out_fd = -1
	}
	if es.err_fd >= 0 {
		_ = sys_close(es.err_fd)
		es.err_fd = -1
	}
}

exec_session_maybe_finish :: proc "contextless" (es: ^Exec_Session, exec_fd: i32) {
	if !es.active {
		return
	}
	if es.child_exited && es.out_fd < 0 && es.err_fd < 0 {
		exec_session_close_fds(es)
		exec_send_exit(exec_fd, es.exit_code)
		es.active = false
		es.pid = -1
		es.child_exited = false
		es.exit_code = 0
		es.use_tty = false
	}
}

exec_handle_start :: proc "contextless" (
	es: ^Exec_Session,
	exec_fd: i32,
	base_cfg: ^Run_Config,
	pl: []u8,
	app_fd: i32,
	ctrl_fd: i32,
	in_pipe_w: i32,
	sig_pipe_r: i32,
	sig_pipe_w: i32,
) {
	if es.active {
		exec_send_error(exec_fd, "an exec session is already active")
		exec_send_exit(exec_fd, 125)
		return
	}
	if len(pl) < 14 {
		exec_send_error(exec_fd, "malformed exec start payload")
		exec_send_exit(exec_fd, 125)
		return
	}

	flags := pl[0]
	rows := exec_get_u16le(pl[2:])
	cols := exec_get_u16le(pl[4:])
	uid := exec_get_u32le(pl[6:])
	gid := exec_get_u32le(pl[10:])
	pos := 14

	use_tty := (flags & EXEC_FLAG_TTY) != 0
	stdin_open := (flags & EXEC_FLAG_STDIN_OPEN) != 0
	has_uid := (flags & EXEC_FLAG_HAS_UID) != 0
	has_gid := (flags & EXEC_FLAG_HAS_GID) != 0
	detach := (flags & EXEC_FLAG_DETACH) != 0
	has_user_spec := (flags & EXEC_FLAG_HAS_USER_SPEC) != 0

	if pos + 2 > len(pl) {
		exec_send_exit(exec_fd, 125)
		return
	}
	wd_len := int(exec_get_u16le(pl[pos:]))
	pos += 2
	if pos + wd_len > len(pl) {
		exec_send_exit(exec_fd, 125)
		return
	}

	arena_pos := 0
	workdir: cstring = nil
	if wd_len > 0 {
		if arena_pos + wd_len + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, 125)
			return
		}
		copy_bytes(g_exec_str_arena[arena_pos:], pl[pos : pos + wd_len])
		g_exec_str_arena[arena_pos + wd_len] = 0
		workdir = cstring(&g_exec_str_arena[arena_pos])
		arena_pos += wd_len + 1
	}
	pos += wd_len

	if pos + 2 > len(pl) {
		exec_send_exit(exec_fd, 125)
		return
	}
	argc := int(exec_get_u16le(pl[pos:]))
	pos += 2
	if argc == 0 || argc > MAX_ARGS {
		exec_send_exit(exec_fd, 125)
		return
	}

	argv: [MAX_ARGS + 1]cstring
	for i := 0; i < argc; i += 1 {
		if pos + 2 > len(pl) {
			exec_send_exit(exec_fd, 125)
			return
		}
		alen := int(exec_get_u16le(pl[pos:]))
		pos += 2
		if pos + alen > len(pl) || arena_pos + alen + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, 125)
			return
		}
		copy_bytes(g_exec_str_arena[arena_pos:], pl[pos : pos + alen])
		g_exec_str_arena[arena_pos + alen] = 0
		argv[i] = cstring(&g_exec_str_arena[arena_pos])
		arena_pos += alen + 1
		pos += alen
	}
	argv[argc] = nil

	if pos + 2 > len(pl) {
		exec_send_exit(exec_fd, 125)
		return
	}
	envc := int(exec_get_u16le(pl[pos:]))
	pos += 2
	if envc > MAX_ENVS {
		exec_send_exit(exec_fd, 125)
		return
	}

	envs: [MAX_ENVS]cstring
	for i := 0; i < envc; i += 1 {
		if pos + 2 > len(pl) {
			exec_send_exit(exec_fd, 125)
			return
		}
		elen := int(exec_get_u16le(pl[pos:]))
		pos += 2
		if pos + elen > len(pl) || arena_pos + elen + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, 125)
			return
		}
		copy_bytes(g_exec_str_arena[arena_pos:], pl[pos : pos + elen])
		g_exec_str_arena[arena_pos + elen] = 0
		envs[i] = cstring(&g_exec_str_arena[arena_pos])
		arena_pos += elen + 1
		pos += elen
	}

	user_spec: cstring = nil
	if has_user_spec {
		if pos + 2 > len(pl) {
			exec_send_exit(exec_fd, 125)
			return
		}
		ulen := int(exec_get_u16le(pl[pos:]))
		pos += 2
		if pos + ulen > len(pl) || arena_pos + ulen + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, 125)
			return
		}
		copy_bytes(g_exec_str_arena[arena_pos:], pl[pos : pos + ulen])
		g_exec_str_arena[arena_pos + ulen] = 0
		user_spec = cstring(&g_exec_str_arena[arena_pos])
		arena_pos += ulen + 1
		pos += ulen
	}

	exec_user: Resolved_User
	if user_spec != nil && cstr_len(user_spec) > 0 {
		uerr_buf: [256]u8
		uerr_len, uok := resolve_user_spec(cstr_bytes(user_spec), &exec_user, uerr_buf[:])
		if !uok {
			exec_send_error(exec_fd, string(uerr_buf[:uerr_len]))
			exec_send_exit(exec_fd, 125)
			return
		}
		has_uid = exec_user.has_uid
		uid = exec_user.uid
		has_gid = exec_user.has_gid
		gid = exec_user.gid
	}

	pty_master: i32 = -1
	slave_path: [64]u8
	p_in := [2]i32{-1, -1}
	p_out := [2]i32{-1, -1}
	p_err := [2]i32{-1, -1}
	p_status := [2]i32{-1, -1}

	if detach {
		if sys_pipe(&p_status, O_CLOEXEC) != 0 {
			exec_send_error(exec_fd, "pipe failed for exec")
			exec_send_exit(exec_fd, 125)
			return
		}
	}

	if !detach && use_tty {
		pty_master = sys_open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC)
		if pty_master < 0 {
			pty_master = sys_open("/dev/pts/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC)
		}
		if pty_master < 0 {
			if p_status[0] >= 0 { _ = sys_close(p_status[0]) }
			if p_status[1] >= 0 { _ = sys_close(p_status[1]) }
			exec_send_error(exec_fd, "failed to open /dev/ptmx")
			exec_send_exit(exec_fd, 125)
			return
		}
		unlock: i32 = 0
		ptn: u32 = 0
		if sys_ioctl(pty_master, TIOCSPTLCK, uintptr(&unlock)) != 0 ||
		   sys_ioctl(pty_master, TIOCGPTN, uintptr(&ptn)) != 0 {
			_ = sys_close(pty_master)
			if p_status[0] >= 0 { _ = sys_close(p_status[0]) }
			if p_status[1] >= 0 { _ = sys_close(p_status[1]) }
			exec_send_error(exec_fd, "failed to allocate guest pty")
			exec_send_exit(exec_fd, 125)
			return
		}
		slen := append_str(slave_path[:len(slave_path) - 1], 0, "/dev/pts/")
		slen = append_u64(slave_path[:len(slave_path) - 1], slen, u64(ptn))
		slave_path[slen] = 0
		if rows > 0 && cols > 0 {
			ws := Winsize{ws_row = rows, ws_col = cols}
			_ = sys_ioctl(pty_master, TIOCSWINSZ, uintptr(&ws))
		}
	} else if !detach {
		if sys_pipe(&p_in) != 0 || sys_pipe(&p_out) != 0 || sys_pipe(&p_err) != 0 {
			if p_in[0] >= 0 { _ = sys_close(p_in[0]); _ = sys_close(p_in[1]) }
			if p_out[0] >= 0 { _ = sys_close(p_out[0]); _ = sys_close(p_out[1]) }
			if p_err[0] >= 0 { _ = sys_close(p_err[0]); _ = sys_close(p_err[1]) }
			if p_status[0] >= 0 { _ = sys_close(p_status[0]); _ = sys_close(p_status[1]) }
			exec_send_error(exec_fd, "pipe failed for exec")
			exec_send_exit(exec_fd, 125)
			return
		}
	}

	pid := sys_fork()
	if pid < 0 {
		if pty_master >= 0 { _ = sys_close(pty_master) }
		if p_in[0] >= 0 { _ = sys_close(p_in[0]); _ = sys_close(p_in[1]) }
		if p_out[0] >= 0 { _ = sys_close(p_out[0]); _ = sys_close(p_out[1]) }
		if p_err[0] >= 0 { _ = sys_close(p_err[0]); _ = sys_close(p_err[1]) }
		if p_status[0] >= 0 { _ = sys_close(p_status[0]); _ = sys_close(p_status[1]) }
		exec_send_error(exec_fd, "fork failed for exec")
		exec_send_exit(exec_fd, 125)
		return
	}

	if pid == 0 {
		sys_signal_default(SIGCHLD)
		sys_signal_default(SIGPIPE)
		if p_status[0] >= 0 { _ = sys_close(p_status[0]) }
		if app_fd >= 0 { _ = sys_close(app_fd) }
		if ctrl_fd >= 0 { _ = sys_close(ctrl_fd) }
		if exec_fd >= 0 { _ = sys_close(exec_fd) }
		if in_pipe_w >= 0 { _ = sys_close(in_pipe_w) }
		if sig_pipe_r >= 0 { _ = sys_close(sig_pipe_r) }
		if sig_pipe_w >= 0 { _ = sys_close(sig_pipe_w) }

		if detach {
			_ = sys_setsid()
			null_fd := sys_open("/dev/null", O_RDWR)
			if null_fd >= 0 {
				_ = sys_dup2(null_fd, STDIN_FILENO)
				_ = sys_dup2(null_fd, STDOUT_FILENO)
				_ = sys_dup2(null_fd, STDERR_FILENO)
				if null_fd > 2 {
					_ = sys_close(null_fd)
				}
			}
		} else if use_tty {
			_ = sys_setsid()
			slave := sys_open(cstring(&slave_path[0]), O_RDWR)
			if slave < 0 {
				if p_status[1] >= 0 {
					code := u8(125)
					_ = sys_write(p_status[1], &code, 1)
				}
				sys_exit(125)
			}
			_ = sys_ioctl(slave, TIOCSCTTY, 0)
			_ = sys_dup2(slave, STDIN_FILENO)
			_ = sys_dup2(slave, STDOUT_FILENO)
			_ = sys_dup2(slave, STDERR_FILENO)
			if slave > 2 {
				_ = sys_close(slave)
			}
			if pty_master >= 0 {
				_ = sys_close(pty_master)
			}
		} else {
			_ = sys_setpgid(0, 0)
			_ = sys_dup2(p_in[0], STDIN_FILENO)
			_ = sys_dup2(p_out[1], STDOUT_FILENO)
			_ = sys_dup2(p_err[1], STDERR_FILENO)
			_ = sys_close(p_in[0]); _ = sys_close(p_in[1])
			_ = sys_close(p_out[0]); _ = sys_close(p_out[1])
			_ = sys_close(p_err[0]); _ = sys_close(p_err[1])
		}

		if exec_user.has_home {
			hkey := "HOME"
			env_set_kv(&g_env, ([^]u8)(raw_data(hkey))[:len(hkey)], exec_user.home_buf[:exec_user.home_len])
		}
		if exec_user.has_uname {
			ukey := "USER"
			env_set_kv(&g_env, ([^]u8)(raw_data(ukey))[:len(ukey)], exec_user.uname_buf[:exec_user.uname_len])
		}

		for i := 0; i < envc; i += 1 {
			env_set_entry_cstr(&g_env, envs[i])
		}

		eff_has_uid := has_uid || base_cfg.has_uid
		eff_uid := has_uid ? uid : base_cfg.uid
		eff_has_gid := has_gid || base_cfg.has_gid
		eff_gid := has_gid ? gid : base_cfg.gid

		if eff_has_uid || eff_has_gid {
			if r := sys_setgroups(0, nil); r != 0 {
				write_child_err("setgroups failed", nil, -r)
				if p_status[1] >= 0 {
					code := u8(125)
					_ = sys_write(p_status[1], &code, 1)
				}
				sys_exit(125)
			}
		}
		if eff_has_gid {
			if r := sys_setgid(eff_gid); r != 0 {
				write_child_err("setgid failed", nil, -r)
				if p_status[1] >= 0 {
					code := u8(125)
					_ = sys_write(p_status[1], &code, 1)
				}
				sys_exit(125)
			}
		}
		if eff_has_uid {
			if r := sys_setuid(eff_uid); r != 0 {
				write_child_err("setuid failed", nil, -r)
				if p_status[1] >= 0 {
					code := u8(125)
					_ = sys_write(p_status[1], &code, 1)
				}
				sys_exit(125)
			}
		}

		eff_wd := (workdir != nil && cstr_len(workdir) > 0) ? workdir : base_cfg.workdir
		if eff_wd != nil && cstr_len(eff_wd) > 0 {
			if r := sys_chdir(eff_wd); r != 0 {
				write_child_err("chdir failed for", eff_wd, -r)
				if p_status[1] >= 0 {
					code := u8(125)
					_ = sys_write(p_status[1], &code, 1)
				}
				sys_exit(125)
			}
		}

		err := execvp_with_env(argv[0], &argv[0], &g_env)
		write_child_err("exec failed for", argv[0], err)
		code := u8(126)
		if err == ENOENT {
			code = 127
		}
		if p_status[1] >= 0 {
			_ = sys_write(p_status[1], &code, 1)
		}
		sys_exit(i32(code))
	}

	if detach {
		_ = sys_close(p_status[1])
		err_code: u8 = 0
		sr := sys_read(p_status[0], &err_code, 1)
		_ = sys_close(p_status[0])
		if sr == 1 && err_code != 0 {
			exec_send_exit(exec_fd, i32(err_code))
		} else {
			exec_send_exit(exec_fd, 0)
		}
		return
	}

	es.active = true
	es.pid = pid
	es.use_tty = use_tty
	es.child_exited = false
	es.exit_code = 0
	if use_tty {
		_ = sys_fcntl(pty_master, F_SETFL, uintptr(O_NONBLOCK))
		es.in_fd = pty_master
		es.out_fd = pty_master
		es.err_fd = -1
	} else {
		_ = sys_close(p_in[0])
		_ = sys_close(p_out[1])
		_ = sys_close(p_err[1])
		_ = sys_fcntl(p_out[0], F_SETFL, uintptr(O_NONBLOCK))
		_ = sys_fcntl(p_err[0], F_SETFL, uintptr(O_NONBLOCK))
		if stdin_open {
			es.in_fd = p_in[1]
		} else {
			_ = sys_close(p_in[1])
			es.in_fd = -1
		}
		es.out_fd = p_out[0]
		es.err_fd = p_err[0]
	}
}

exec_dispatch_frame :: proc "contextless" (
	es: ^Exec_Session,
	exec_fd: i32,
	base_cfg: ^Run_Config,
	msg_type: u8,
	pl: []u8,
	app_fd: i32,
	ctrl_fd: i32,
	in_pipe_w: i32,
	sig_pipe_r: i32,
	sig_pipe_w: i32,
) {
	switch msg_type {
	case EXEC_MSG_START:
		exec_handle_start(es, exec_fd, base_cfg, pl, app_fd, ctrl_fd, in_pipe_w, sig_pipe_r, sig_pipe_w)
	case EXEC_MSG_STDIN:
		if es.active && es.in_fd >= 0 && len(pl) > 0 {
			off := 0
			for off < len(pl) {
				wn := sys_write(es.in_fd, &pl[off], len(pl) - off)
				if wn > 0 {
					off += wn
					continue
				}
				if wn < 0 && -wn == EINTR {
					continue
				}
				if wn < 0 && -wn == EAGAIN {
					wp := Pollfd{fd = es.in_fd, events = POLLOUT}
					_ = sys_poll(&wp, 1, 50)
					continue
				}
				if !es.use_tty {
					_ = sys_close(es.in_fd)
					es.in_fd = -1
				}
				break
			}
		}
	case EXEC_MSG_STDIN_EOF:
		if es.active && es.in_fd >= 0 && !es.use_tty {
			_ = sys_close(es.in_fd)
			es.in_fd = -1
		}
	case EXEC_MSG_WINCH:
		if es.active && es.use_tty && es.out_fd >= 0 && len(pl) == 4 {
			ws := Winsize{
				ws_row = exec_get_u16le(pl[0:]),
				ws_col = exec_get_u16le(pl[2:]),
			}
			if ws.ws_row > 0 && ws.ws_col > 0 {
				_ = sys_ioctl(es.out_fd, TIOCSWINSZ, uintptr(&ws))
			}
		}
	case EXEC_MSG_SIGNAL:
		if es.active && es.pid > 0 && !es.child_exited && len(pl) == 4 {
			signo := i32(exec_get_u32le(pl))
			if signo > 0 && signo < 64 {
				_ = sys_kill(-es.pid, signo)
			}
		}
	}
}

exec_feed_bytes :: proc "contextless" (
	rx: ^Exec_Rx_Parser,
	es: ^Exec_Session,
	exec_fd: i32,
	base_cfg: ^Run_Config,
	data: []u8,
	app_fd: i32,
	ctrl_fd: i32,
	in_pipe_w: i32,
	sig_pipe_r: i32,
	sig_pipe_w: i32,
) {
	for i := 0; i < len(data); i += 1 {
		ch := data[i]
		if rx.hdr_pos < EXEC_HEADER_SIZE {
			if rx.hdr_pos == 0 && ch != EXEC_MAGIC_0 {
				continue
			}
			if rx.hdr_pos == 1 && ch != EXEC_MAGIC_1 {
				rx.hdr_pos = (ch == EXEC_MAGIC_0) ? 1 : 0
				rx.hdr[0] = EXEC_MAGIC_0
				continue
			}
			rx.hdr[rx.hdr_pos] = ch
			rx.hdr_pos += 1
			if rx.hdr_pos == EXEC_HEADER_SIZE {
				rx.msg_type = rx.hdr[2]
				rx.payload_len = exec_get_u32le(rx.hdr[4:])
				rx.payload_pos = 0
				if rx.payload_len > EXEC_MAX_PAYLOAD {
					rx.hdr_pos = 0
				} else if rx.payload_len == 0 {
					rx.hdr_pos = 0
					exec_dispatch_frame(
						es, exec_fd, base_cfg, rx.msg_type, nil,
						app_fd, ctrl_fd, in_pipe_w, sig_pipe_r, sig_pipe_w,
					)
				}
			}
		} else {
			rx.payload[rx.payload_pos] = ch
			rx.payload_pos += 1
			if rx.payload_pos == int(rx.payload_len) {
				mt := rx.msg_type
				pl_len := int(rx.payload_len)
				rx.hdr_pos = 0
				rx.payload_pos = 0
				exec_dispatch_frame(
					es, exec_fd, base_cfg, mt, rx.payload[:pl_len],
					app_fd, ctrl_fd, in_pipe_w, sig_pipe_r, sig_pipe_w,
				)
			}
		}
	}
}
