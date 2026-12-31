package guest

// Binary Exec Protocol over /dev/ttyAMA2 or /dev/hvc2 (matches src/vmm/exec_proto.odin).

EXEC_MAGIC_0       :: u8('D')
EXEC_MAGIC_1       :: u8('E')
EXEC_HEADER_SIZE   :: 12
EXEC_MAX_PAYLOAD   :: 65536
EXEC_MAX_SESSIONS  :: 16
EXEC_MAX_DETACHED  :: 32
EXEC_STDIN_BUF_CAP :: 8192

EXEC_MSG_START     :: u8(1)
EXEC_MSG_STDIN     :: u8(2)
EXEC_MSG_STDIN_EOF :: u8(3)
EXEC_MSG_STDOUT    :: u8(4)
EXEC_MSG_STDERR    :: u8(5)
EXEC_MSG_WINCH     :: u8(6)
EXEC_MSG_SIGNAL    :: u8(7)
EXEC_MSG_EXIT      :: u8(8)
EXEC_MSG_ERROR     :: u8(9)
EXEC_MSG_SET_TIME  :: u8(10)
EXEC_MSG_DOCKER_OPEN  :: u8(11)
EXEC_MSG_DOCKER_DATA  :: u8(12)
EXEC_MSG_DOCKER_EOF   :: u8(13)
EXEC_MSG_DOCKER_CLOSE :: u8(14)
EXEC_MSG_PIDS_REQ     :: u8(15)
EXEC_MSG_PIDS_RESP    :: u8(16)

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
	flags:       u8,
	session_id:  u32,
	payload_len: u32,
	payload_pos: int,
	payload:     [EXEC_MAX_PAYLOAD + 1]u8,
}

Exec_Session :: struct {
	active:         bool,
	session_id:     u32,
	pid:            i32,
	in_fd:          i32,
	out_fd:         i32,
	err_fd:         i32,
	use_tty:        bool,
	child_exited:   bool,
	exit_code:      i32,
	in_buf_head:    int,
	in_buf_len:     int,
	in_eof_pending: bool,
}

Exec_Session_Table :: struct {
	slots:         #soa[EXEC_MAX_SESSIONS]Exec_Session,
	detached_pids: [EXEC_MAX_DETACHED]i32,
}

g_exec_str_arena: [EXEC_MAX_PAYLOAD + 1024]u8
g_exec_stdin_bufs: [EXEC_MAX_SESSIONS][EXEC_STDIN_BUF_CAP]u8

exec_get_u16le :: proc "contextless" (p: []u8) -> u16 {
	return u16(p[0]) | (u16(p[1]) << 8)
}

exec_get_u32le :: proc "contextless" (p: []u8) -> u32 {
	return u32(p[0]) | (u32(p[1]) << 8) | (u32(p[2]) << 16) | (u32(p[3]) << 24)
}

exec_get_u64le :: proc "contextless" (p: []u8) -> u64 {
	lo := u64(exec_get_u32le(p[0:4]))
	hi := u64(exec_get_u32le(p[4:8]))
	return lo | (hi << 32)
}

exec_put_u32le :: proc "contextless" (p: []u8, v: u32) {
	p[0] = u8(v & 0xFF)
	p[1] = u8((v >> 8) & 0xFF)
	p[2] = u8((v >> 16) & 0xFF)
	p[3] = u8((v >> 24) & 0xFF)
}

exec_put_u64le :: proc "contextless" (p: []u8, v: u64) {
	exec_put_u32le(p[0:4], u32(v & 0xFFFF_FFFF))
	exec_put_u32le(p[4:8], u32(v >> 32))
}

exec_write_all_uart :: proc "contextless" (fd: i32, data: []u8) {
	off := 0
	for off < len(data) {
		n := sys_write(fd, &data[off], len(data) - off)
		if n > 0 {
			off += n
			continue
		}
		if n < 0 {
			if -n == EINTR {
				continue
			}
			if -n == EAGAIN {
				wp := Pollfd{fd = fd, events = POLLOUT}
				pr := sys_poll(&wp, 1, 50)
				if pr > 0 && (wp.revents & (POLLERR | POLLHUP)) != 0 && (wp.revents & POLLOUT) == 0 {
					break
				}
				continue
			}
		}
		break
	}
}

exec_send_frame :: proc "contextless" (fd: i32, session_id: u32, msg_type: u8, payload: []u8) {
	if fd < 0 || len(payload) > EXEC_MAX_PAYLOAD {
		return
	}
	hdr: [EXEC_HEADER_SIZE]u8
	hdr[0] = EXEC_MAGIC_0
	hdr[1] = EXEC_MAGIC_1
	hdr[2] = msg_type
	hdr[3] = 0
	exec_put_u32le(hdr[4:8], session_id)
	exec_put_u32le(hdr[8:12], u32(len(payload)))
	exec_write_all_uart(fd, hdr[:])
	if len(payload) > 0 {
		exec_write_all_uart(fd, payload)
	}
}

exec_send_exit :: proc "contextless" (fd: i32, session_id: u32, exit_code: i32) {
	body: [4]u8
	exec_put_u32le(body[:], u32(exit_code))
	exec_send_frame(fd, session_id, EXEC_MSG_EXIT, body[:])
}

exec_send_error :: proc "contextless" (fd: i32, session_id: u32, msg: string) {
	if len(msg) == 0 {
		return
	}
	n := len(msg)
	if n > EXEC_MAX_PAYLOAD {
		n = EXEC_MAX_PAYLOAD
	}
	exec_send_frame(fd, session_id, EXEC_MSG_ERROR, ([^]u8)(raw_data(msg))[:n])
}

exec_table_init :: proc "contextless" (tbl: ^Exec_Session_Table) {
	for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
		tbl.slots[i] = Exec_Session{
			pid    = -1,
			in_fd  = -1,
			out_fd = -1,
			err_fd = -1,
		}
	}
	for i := 0; i < EXEC_MAX_DETACHED; i += 1 {
		tbl.detached_pids[i] = -1
	}
}

exec_table_find_free_detached :: proc "contextless" (tbl: ^Exec_Session_Table) -> int {
	for i := 0; i < EXEC_MAX_DETACHED; i += 1 {
		if tbl.detached_pids[i] <= 0 {
			return i
		}
	}
	// Reclaim any detached slot whose process already vanished before reap loop ran.
	for i := 0; i < EXEC_MAX_DETACHED; i += 1 {
		p := tbl.detached_pids[i]
		if p > 0 && sys_kill(p, 0) == -ESRCH {
			tbl.detached_pids[i] = -1
			return i
		}
	}
	return -1
}

exec_table_reap_detached_pid :: proc "contextless" (tbl: ^Exec_Session_Table, pid: i32) {
	for i := 0; i < EXEC_MAX_DETACHED; i += 1 {
		if tbl.detached_pids[i] == pid {
			tbl.detached_pids[i] = -1
		}
	}
}

exec_table_find_by_id :: proc "contextless" (tbl: ^Exec_Session_Table, session_id: u32) -> int {
	if session_id == 0 {
		return -1
	}
	for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
		if tbl.slots[i].active && tbl.slots[i].session_id == session_id {
			return i
		}
	}
	return -1
}

exec_table_find_free :: proc "contextless" (tbl: ^Exec_Session_Table) -> int {
	for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
		if !tbl.slots[i].active {
			return i
		}
	}
	return -1
}

exec_table_find_by_pid :: proc "contextless" (tbl: ^Exec_Session_Table, pid: i32) -> int {
	if pid <= 0 {
		return -1
	}
	for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
		if tbl.slots[i].active && tbl.slots[i].pid == pid {
			return i
		}
	}
	return -1
}

exec_session_close_in_fd :: proc "contextless" (tbl: ^Exec_Session_Table, idx: int) {
	if tbl.slots[idx].in_fd >= 0 && !tbl.slots[idx].use_tty {
		_ = sys_close(tbl.slots[idx].in_fd)
		tbl.slots[idx].in_fd = -1
	}
	tbl.slots[idx].in_buf_head = 0
	tbl.slots[idx].in_buf_len = 0
	tbl.slots[idx].in_eof_pending = false
}

exec_session_close_fds :: proc "contextless" (tbl: ^Exec_Session_Table, idx: int) {
	if tbl.slots[idx].in_fd >= 0 {
		old_in := tbl.slots[idx].in_fd
		tbl.slots[idx].in_fd = -1
		if old_in != tbl.slots[idx].out_fd {
			_ = sys_close(old_in)
		}
	}
	if tbl.slots[idx].out_fd >= 0 {
		_ = sys_close(tbl.slots[idx].out_fd)
		tbl.slots[idx].out_fd = -1
	}
	if tbl.slots[idx].err_fd >= 0 {
		_ = sys_close(tbl.slots[idx].err_fd)
		tbl.slots[idx].err_fd = -1
	}
	tbl.slots[idx].in_buf_head = 0
	tbl.slots[idx].in_buf_len = 0
	tbl.slots[idx].in_eof_pending = false
}

exec_session_flush_stdin :: proc "contextless" (tbl: ^Exec_Session_Table, idx: int) {
	if !tbl.slots[idx].active || tbl.slots[idx].in_fd < 0 {
		return
	}
	for tbl.slots[idx].in_buf_len > 0 {
		head := tbl.slots[idx].in_buf_head
		contig := tbl.slots[idx].in_buf_len
		if contig > EXEC_STDIN_BUF_CAP - head {
			contig = EXEC_STDIN_BUF_CAP - head
		}
		wn := sys_write(tbl.slots[idx].in_fd, &g_exec_stdin_bufs[idx][head], contig)
		if wn > 0 {
			tbl.slots[idx].in_buf_head = (head + wn) & (EXEC_STDIN_BUF_CAP - 1)
			tbl.slots[idx].in_buf_len -= wn
			if tbl.slots[idx].in_buf_len == 0 {
				tbl.slots[idx].in_buf_head = 0
			}
			continue
		}
		if wn < 0 && -wn == EINTR {
			continue
		}
		if wn < 0 && -wn == EAGAIN {
			return
		}
		// Pipe broken / EPIPE / EIO.
		exec_session_close_in_fd(tbl, idx)
		return
	}
	if tbl.slots[idx].in_buf_len == 0 && tbl.slots[idx].in_eof_pending {
		exec_session_close_in_fd(tbl, idx)
	}
}

exec_session_queue_stdin :: proc "contextless" (tbl: ^Exec_Session_Table, idx: int, data: []u8) {
	if !tbl.slots[idx].active || tbl.slots[idx].in_fd < 0 || len(data) == 0 {
		return
	}
	off := 0
	// Fast path: write directly if no buffered bytes are pending.
	if tbl.slots[idx].in_buf_len == 0 {
		for off < len(data) {
			wn := sys_write(tbl.slots[idx].in_fd, &data[off], len(data) - off)
			if wn > 0 {
				off += wn
				continue
			}
			if wn < 0 && -wn == EINTR {
				continue
			}
			if wn < 0 && -wn == EAGAIN {
				break
			}
			exec_session_close_in_fd(tbl, idx)
			return
		}
	}
	if off >= len(data) {
		return
	}
	// Buffer any remainder in the per-session ring for non-blocking POLLOUT flush.
	rem := data[off:]
	free_space := EXEC_STDIN_BUF_CAP - tbl.slots[idx].in_buf_len
	take := len(rem)
	if take > free_space {
		take = free_space
	}
	if take > 0 {
		tail := (tbl.slots[idx].in_buf_head + tbl.slots[idx].in_buf_len) & (EXEC_STDIN_BUF_CAP - 1)
		first := EXEC_STDIN_BUF_CAP - tail
		if first > take {
			first = take
		}
		copy_bytes(g_exec_stdin_bufs[idx][tail : tail + first], rem[:first])
		if first < take {
			copy_bytes(g_exec_stdin_bufs[idx][0 : take - first], rem[first:take])
		}
		tbl.slots[idx].in_buf_len += take
	}
}

exec_table_maybe_finish :: proc "contextless" (tbl: ^Exec_Session_Table, exec_fd: i32) {
	for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
		if !tbl.slots[i].active {
			continue
		}
		if tbl.slots[i].child_exited && tbl.slots[i].out_fd < 0 && tbl.slots[i].err_fd < 0 {
			sid := tbl.slots[i].session_id
			ec := tbl.slots[i].exit_code
			exec_session_close_fds(tbl, i)
			exec_send_exit(exec_fd, sid, ec)
			tbl.slots[i] = Exec_Session{
				pid    = -1,
				in_fd  = -1,
				out_fd = -1,
				err_fd = -1,
			}
		}
	}
}

exec_table_kill_all :: proc "contextless" (tbl: ^Exec_Session_Table) {
	for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
		if !tbl.slots[i].active {
			continue
		}
		if tbl.slots[i].pid > 0 && !tbl.slots[i].child_exited {
			_ = sys_kill(-tbl.slots[i].pid, SIGKILL)
		}
		exec_session_close_fds(tbl, i)
		tbl.slots[i].active = false
		tbl.slots[i].pid = -1
	}
	for i := 0; i < EXEC_MAX_DETACHED; i += 1 {
		if tbl.detached_pids[i] > 0 {
			_ = sys_kill(-tbl.detached_pids[i], SIGKILL)
			_ = sys_kill(tbl.detached_pids[i], SIGKILL)
			tbl.detached_pids[i] = -1
		}
	}
}

exec_handle_start :: proc "contextless" (
	tbl: ^Exec_Session_Table,
	exec_fd: i32,
	session_id: u32,
	base_cfg: ^Run_Config,
	pl: []u8,
	app_fd: i32,
	ctrl_fd: i32,
	in_pipe_w: i32,
	sig_pipe_r: i32,
	sig_pipe_w: i32,
) {
	if session_id == 0 || exec_table_find_by_id(tbl, session_id) >= 0 {
		exec_send_error(exec_fd, session_id, "duplicate or invalid exec session id")
		exec_send_exit(exec_fd, session_id, 125)
		return
	}
	if len(pl) < 14 {
		exec_send_error(exec_fd, session_id, "malformed exec start payload")
		exec_send_exit(exec_fd, session_id, 125)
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

	slot_idx := -1
	det_slot_idx := -1
	if !detach {
		slot_idx = exec_table_find_free(tbl)
		if slot_idx < 0 {
			exec_send_error(exec_fd, session_id, "maximum concurrent exec sessions reached")
			exec_send_exit(exec_fd, session_id, 125)
			return
		}
	} else {
		det_slot_idx = exec_table_find_free_detached(tbl)
		if det_slot_idx < 0 {
			exec_send_error(exec_fd, session_id, "maximum concurrent detached exec processes reached")
			exec_send_exit(exec_fd, session_id, 125)
			return
		}
	}

	if pos + 2 > len(pl) {
		exec_send_exit(exec_fd, session_id, 125)
		return
	}
	wd_len := int(exec_get_u16le(pl[pos:]))
	pos += 2
	if pos + wd_len > len(pl) {
		exec_send_exit(exec_fd, session_id, 125)
		return
	}

	arena_pos := 0
	workdir: cstring = nil
	if wd_len > 0 {
		if arena_pos + wd_len + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, session_id, 125)
			return
		}
		copy_bytes(g_exec_str_arena[arena_pos:], pl[pos : pos + wd_len])
		g_exec_str_arena[arena_pos + wd_len] = 0
		workdir = cstring(&g_exec_str_arena[arena_pos])
		arena_pos += wd_len + 1
	}
	pos += wd_len

	if pos + 2 > len(pl) {
		exec_send_exit(exec_fd, session_id, 125)
		return
	}
	argc := int(exec_get_u16le(pl[pos:]))
	pos += 2
	if argc == 0 || argc > MAX_ARGS {
		exec_send_exit(exec_fd, session_id, 125)
		return
	}

	argv: [MAX_ARGS + 1]cstring
	for i := 0; i < argc; i += 1 {
		if pos + 2 > len(pl) {
			exec_send_exit(exec_fd, session_id, 125)
			return
		}
		alen := int(exec_get_u16le(pl[pos:]))
		pos += 2
		if pos + alen > len(pl) || arena_pos + alen + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, session_id, 125)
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
		exec_send_exit(exec_fd, session_id, 125)
		return
	}
	envc := int(exec_get_u16le(pl[pos:]))
	pos += 2
	if envc > MAX_ENVS {
		exec_send_exit(exec_fd, session_id, 125)
		return
	}

	envs: [MAX_ENVS]cstring
	for i := 0; i < envc; i += 1 {
		if pos + 2 > len(pl) {
			exec_send_exit(exec_fd, session_id, 125)
			return
		}
		elen := int(exec_get_u16le(pl[pos:]))
		pos += 2
		if pos + elen > len(pl) || arena_pos + elen + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, session_id, 125)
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
			exec_send_exit(exec_fd, session_id, 125)
			return
		}
		ulen := int(exec_get_u16le(pl[pos:]))
		pos += 2
		if pos + ulen > len(pl) || arena_pos + ulen + 1 > len(g_exec_str_arena) {
			exec_send_exit(exec_fd, session_id, 125)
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
			exec_send_error(exec_fd, session_id, string(uerr_buf[:uerr_len]))
			exec_send_exit(exec_fd, session_id, 125)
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
			exec_send_error(exec_fd, session_id, "pipe failed for exec")
			exec_send_exit(exec_fd, session_id, 125)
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
			exec_send_error(exec_fd, session_id, "failed to open /dev/ptmx")
			exec_send_exit(exec_fd, session_id, 125)
			return
		}
		unlock: i32 = 0
		ptn: u32 = 0
		if sys_ioctl(pty_master, TIOCSPTLCK, uintptr(&unlock)) != 0 ||
		   sys_ioctl(pty_master, TIOCGPTN, uintptr(&ptn)) != 0 {
			_ = sys_close(pty_master)
			if p_status[0] >= 0 { _ = sys_close(p_status[0]) }
			if p_status[1] >= 0 { _ = sys_close(p_status[1]) }
			exec_send_error(exec_fd, session_id, "failed to allocate guest pty")
			exec_send_exit(exec_fd, session_id, 125)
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
		if sys_pipe(&p_in, O_CLOEXEC) != 0 || sys_pipe(&p_out, O_CLOEXEC) != 0 || sys_pipe(&p_err, O_CLOEXEC) != 0 {
			if p_in[0] >= 0 { _ = sys_close(p_in[0]); _ = sys_close(p_in[1]) }
			if p_out[0] >= 0 { _ = sys_close(p_out[0]); _ = sys_close(p_out[1]) }
			if p_err[0] >= 0 { _ = sys_close(p_err[0]); _ = sys_close(p_err[1]) }
			if p_status[0] >= 0 { _ = sys_close(p_status[0]); _ = sys_close(p_status[1]) }
			exec_send_error(exec_fd, session_id, "pipe failed for exec")
			exec_send_exit(exec_fd, session_id, 125)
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
		exec_send_error(exec_fd, session_id, "fork failed for exec")
		exec_send_exit(exec_fd, session_id, 125)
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
		if g_initramfs_root_fd >= 0 {
			_ = sys_close(g_initramfs_root_fd)
			g_initramfs_root_fd = -1
		}
		docker_sock_close_all(&g_docker_sock_table)
		// Explicitly close all FDs belonging to other concurrent exec sessions.
		for i := 0; i < EXEC_MAX_SESSIONS; i += 1 {
			if tbl.slots[i].active {
				exec_session_close_fds(tbl, i)
			}
		}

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
		if eff_has_uid && !eff_has_gid {
			p_gid: u32 = 0
			_ = lookup_passwd_by_uid("/etc/passwd", eff_uid, &p_gid, nil, nil, nil, nil)
			eff_gid = p_gid
			eff_has_gid = true
		}

		// Drop configured Linux bounding & ambient capabilities while still UID 0
		// (holding CAP_SETPCAP), before setgroups/setgid/setuid.
		cap_drop_mask := effective_cap_drop_mask(base_cfg)
		drop_container_bounding_capabilities(cap_drop_mask)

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
		// Drop effective, permitted, and inheritable capabilities after UID/GID switch
		// so --cap-drop ALL combined with --user still allows setgroups/setgid/setuid.
		drop_container_process_capabilities(cap_drop_mask)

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
			exec_send_exit(exec_fd, session_id, i32(err_code))
		} else {
			if det_slot_idx >= 0 {
				tbl.detached_pids[det_slot_idx] = pid
			}
			exec_send_exit(exec_fd, session_id, 0)
		}
		return
	}

	tbl.slots[slot_idx] = Exec_Session{
		active       = true,
		session_id   = session_id,
		pid          = pid,
		use_tty      = use_tty,
		child_exited = false,
		exit_code    = 0,
		in_fd        = -1,
		out_fd       = -1,
		err_fd       = -1,
	}
	if use_tty {
		_ = sys_fcntl(pty_master, F_SETFL, uintptr(O_NONBLOCK))
		tbl.slots[slot_idx].in_fd = pty_master
		tbl.slots[slot_idx].out_fd = pty_master
		tbl.slots[slot_idx].err_fd = -1
	} else {
		_ = sys_close(p_in[0])
		_ = sys_close(p_out[1])
		_ = sys_close(p_err[1])
		_ = sys_fcntl(p_out[0], F_SETFL, uintptr(O_NONBLOCK))
		_ = sys_fcntl(p_err[0], F_SETFL, uintptr(O_NONBLOCK))
		if stdin_open {
			_ = sys_fcntl(p_in[1], F_SETFL, uintptr(O_NONBLOCK))
			tbl.slots[slot_idx].in_fd = p_in[1]
		} else {
			_ = sys_close(p_in[1])
			tbl.slots[slot_idx].in_fd = -1
		}
		tbl.slots[slot_idx].out_fd = p_out[0]
		tbl.slots[slot_idx].err_fd = p_err[0]
	}
}

exec_is_all_digits :: proc "contextless" (s: []u8) -> bool {
	if len(s) == 0 {
		return false
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// Inspects /proc/<pid>/stat to exclude Linux kernel threads (PF_KTHREAD = 0x00200000)
// and already-vanished processes so container PIDS matches userspace tasks only.
exec_proc_should_skip_pid :: proc "contextless" (pid_bytes: []u8) -> bool {
	PF_KTHREAD :: u64(0x0020_0000)

	path_buf: [64]u8
	p := append_str(path_buf[:], 0, "/proc/")
	p = append_bytes(path_buf[:], p, pid_bytes)
	p = append_str(path_buf[:], p, "/stat")
	if p >= len(path_buf) {
		return false
	}
	path_buf[p] = 0

	fd := sys_open(cstring(&path_buf[0]), O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return (-fd == ENOENT || -fd == ESRCH)
	}
	stat_buf: [256]u8
	n := sys_read(fd, &stat_buf[0], len(stat_buf))
	_ = sys_close(fd)
	if n <= 0 {
		return false
	}

	// Find the last ')' terminating the (comm) field, then read field 9 (flags) = 7th token after ')'.
	rparen := -1
	for i := n - 1; i >= 0; i -= 1 {
		if stat_buf[i] == ')' {
			rparen = i
			break
		}
	}
	if rparen < 0 {
		return false
	}
	pos := rparen + 1
	field_idx := 0
	for pos < n {
		for pos < n && (stat_buf[pos] == ' ' || stat_buf[pos] == '\t') {
			pos += 1
		}
		if pos >= n do break
		start := pos
		for pos < n && stat_buf[pos] != ' ' && stat_buf[pos] != '\t' && stat_buf[pos] != '\n' {
			pos += 1
		}
		// Fields after ')': 0=state, 1=ppid, 2=pgrp, 3=session, 4=tty_nr, 5=tpgid, 6=flags.
		if field_idx == 6 {
			flags: u64 = 0
			valid := pos > start
			for j := start; j < pos; j += 1 {
				c := stat_buf[j]
				if c < '0' || c > '9' {
					valid = false
					break
				}
				flags = flags * 10 + u64(c - '0')
			}
			if valid && (flags & PF_KTHREAD) != 0 {
				return true
			}
			return false
		}
		field_idx += 1
	}
	return false
}

exec_count_pid_tasks :: proc "contextless" (pid_bytes: []u8) -> u64 {
	path_buf: [64]u8
	p := append_str(path_buf[:], 0, "/proc/")
	p = append_bytes(path_buf[:], p, pid_bytes)
	p = append_str(path_buf[:], p, "/task")
	if p >= len(path_buf) {
		return 1
	}
	path_buf[p] = 0

	fd := sys_open(cstring(&path_buf[0]), O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		if -fd == ENOENT || -fd == ESRCH {
			return 0
		}
		return 1
	}
	defer _ = sys_close(fd)

	tbuf: [1024]u8
	tasks: u64 = 0
	for {
		n := sys_getdents64(fd, &tbuf[0], len(tbuf))
		if n < 0 {
			return tasks if tasks > 0 else 1
		}
		if n == 0 {
			break
		}
		pos := 0
		for pos + 19 <= n {
			reclen := int(u16(tbuf[pos + 16]) | (u16(tbuf[pos + 17]) << 8))
			if reclen <= 0 || pos + reclen > n {
				break
			}
			nb := cstr_bytes(cstring(&tbuf[pos + 19]))
			if exec_is_all_digits(nb) {
				tasks += 1
			}
			pos += reclen
		}
	}
	return tasks
}

// Counts container userspace tasks in /proc/<pid>/task (excluding PID 1 /init and kernel threads)
// using fixed stack buffers and zero heap allocations.
exec_count_container_pids :: proc "contextless" () -> u64 {
	fd := sys_open("/proc", O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return 0
	}
	defer _ = sys_close(fd)

	dbuf: [2048]u8
	total: u64 = 0
	for {
		n := sys_getdents64(fd, &dbuf[0], len(dbuf))
		if n <= 0 {
			break
		}
		pos := 0
		for pos + 19 <= n {
			reclen := int(u16(dbuf[pos + 16]) | (u16(dbuf[pos + 17]) << 8))
			if reclen <= 0 || pos + reclen > n {
				break
			}
			nb := cstr_bytes(cstring(&dbuf[pos + 19]))
			if exec_is_all_digits(nb) && !(len(nb) == 1 && nb[0] == '1') {
				if !exec_proc_should_skip_pid(nb) {
					total += exec_count_pid_tasks(nb)
				}
			}
			pos += reclen
		}
	}
	return total
}

exec_handle_pids_req :: proc "contextless" (exec_fd: i32, session_id: u32) {
	count := exec_count_container_pids()
	body: [8]u8
	exec_put_u64le(body[:], count)
	exec_send_frame(exec_fd, session_id, EXEC_MSG_PIDS_RESP, body[:])
}

exec_dispatch_frame :: proc "contextless" (
	tbl: ^Exec_Session_Table,
	exec_fd: i32,
	session_id: u32,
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
		exec_handle_start(tbl, exec_fd, session_id, base_cfg, pl, app_fd, ctrl_fd, in_pipe_w, sig_pipe_r, sig_pipe_w)
	case EXEC_MSG_STDIN:
		idx := exec_table_find_by_id(tbl, session_id)
		if idx >= 0 && len(pl) > 0 {
			exec_session_queue_stdin(tbl, idx, pl)
		}
	case EXEC_MSG_STDIN_EOF:
		idx := exec_table_find_by_id(tbl, session_id)
		if idx >= 0 && tbl.slots[idx].in_fd >= 0 && !tbl.slots[idx].use_tty {
			if tbl.slots[idx].in_buf_len == 0 {
				exec_session_close_in_fd(tbl, idx)
			} else {
				tbl.slots[idx].in_eof_pending = true
			}
		}
	case EXEC_MSG_WINCH:
		idx := exec_table_find_by_id(tbl, session_id)
		if idx >= 0 && tbl.slots[idx].use_tty && tbl.slots[idx].out_fd >= 0 && len(pl) == 4 {
			ws := Winsize{
				ws_row = exec_get_u16le(pl[0:]),
				ws_col = exec_get_u16le(pl[2:]),
			}
			if ws.ws_row > 0 && ws.ws_col > 0 {
				_ = sys_ioctl(tbl.slots[idx].out_fd, TIOCSWINSZ, uintptr(&ws))
			}
		}
	case EXEC_MSG_SIGNAL:
		idx := exec_table_find_by_id(tbl, session_id)
		if idx >= 0 && tbl.slots[idx].pid > 0 && !tbl.slots[idx].child_exited && len(pl) == 4 {
			signo := i32(exec_get_u32le(pl))
			if signo > 0 && signo < 64 {
				_ = sys_kill(-tbl.slots[idx].pid, signo)
			}
		}
	case EXEC_MSG_SET_TIME:
		if len(pl) == 16 {
			sec := i64(exec_get_u64le(pl[0:8]))
			nsec := i64(exec_get_u64le(pl[8:16]))
			if sec > 0 && nsec >= 0 && nsec < 1_000_000_000 {
				ts := Timespec{tv_sec = sec, tv_nsec = nsec}
				_ = sys_clock_settime(CLOCK_REALTIME, &ts)
			}
		}
	case EXEC_MSG_DOCKER_DATA, EXEC_MSG_DOCKER_EOF, EXEC_MSG_DOCKER_CLOSE:
		docker_sock_handle_frame(&g_docker_sock_table, exec_fd, session_id, msg_type, pl)
	case EXEC_MSG_PIDS_REQ:
		exec_handle_pids_req(exec_fd, session_id)
	}
}

exec_feed_bytes :: proc "contextless" (
	rx: ^Exec_Rx_Parser,
	tbl: ^Exec_Session_Table,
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
				rx.flags = rx.hdr[3]
				rx.session_id = exec_get_u32le(rx.hdr[4:8])
				rx.payload_len = exec_get_u32le(rx.hdr[8:12])
				rx.payload_pos = 0
				if rx.payload_len > EXEC_MAX_PAYLOAD {
					rx.hdr_pos = 0
				} else if rx.payload_len == 0 {
					rx.hdr_pos = 0
					exec_dispatch_frame(
						tbl, exec_fd, rx.session_id, base_cfg, rx.msg_type, nil,
						app_fd, ctrl_fd, in_pipe_w, sig_pipe_r, sig_pipe_w,
					)
				}
			}
		} else {
			rx.payload[rx.payload_pos] = ch
			rx.payload_pos += 1
			if rx.payload_pos == int(rx.payload_len) {
				mt := rx.msg_type
				sid := rx.session_id
				pl_len := int(rx.payload_len)
				rx.hdr_pos = 0
				rx.payload_pos = 0
				exec_dispatch_frame(
					tbl, exec_fd, sid, base_cfg, mt, rx.payload[:pl_len],
					app_fd, ctrl_fd, in_pipe_w, sig_pipe_r, sig_pipe_w,
				)
			}
		}
	}
}
