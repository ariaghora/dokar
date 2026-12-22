package guest

// Pure freestanding no-CRT Linux ARM64 Unix socket proxy for in-VM /var/run/docker.sock.
// Zero heap allocations; flat #soa connection table + static ring buffers in BSS.
// Activated strictly when /dokar.cfg specifies DOCKER_SOCK=<guest_path>.

DOCKER_SOCK_MAX_CONNS :: 16
DOCKER_SOCK_OUT_CAP   :: 65536 // Power-of-2 ring per concurrent Docker API client

Docker_Sock_Conn :: struct {
	active:     bool,
	conn_id:    u32,
	fd:         i32,
	guest_eof:  bool,
	host_eof:   bool,
	host_close: bool,
	out_head:   int,
	out_len:    int,
}

Docker_Sock_Table :: struct {
	listen_fd:    i32,
	next_conn_id: u32,
	slots:        #soa[DOCKER_SOCK_MAX_CONNS]Docker_Sock_Conn,
}

g_docker_sock_table: Docker_Sock_Table
g_docker_sock_out_bufs: [DOCKER_SOCK_MAX_CONNS][DOCKER_SOCK_OUT_CAP]u8

docker_sock_table_init :: proc "contextless" (tbl: ^Docker_Sock_Table) {
	tbl.listen_fd = -1
	tbl.next_conn_id = 1
	for i := 0; i < DOCKER_SOCK_MAX_CONNS; i += 1 {
		tbl.slots[i] = Docker_Sock_Conn{fd = -1}
	}
}

docker_sock_find_by_id :: proc "contextless" (tbl: ^Docker_Sock_Table, conn_id: u32) -> int {
	if conn_id == 0 {
		return -1
	}
	for i := 0; i < DOCKER_SOCK_MAX_CONNS; i += 1 {
		if tbl.slots[i].active && tbl.slots[i].conn_id == conn_id {
			return i
		}
	}
	return -1
}

docker_sock_find_free :: proc "contextless" (tbl: ^Docker_Sock_Table) -> int {
	for i := 0; i < DOCKER_SOCK_MAX_CONNS; i += 1 {
		if !tbl.slots[i].active {
			return i
		}
	}
	return -1
}

docker_sock_close_slot :: proc "contextless" (tbl: ^Docker_Sock_Table, idx: int) {
	if tbl.slots[idx].fd >= 0 {
		_ = sys_close(tbl.slots[idx].fd)
	}
	tbl.slots[idx] = Docker_Sock_Conn{fd = -1}
}

docker_sock_close_all :: proc "contextless" (tbl: ^Docker_Sock_Table) {
	if tbl.listen_fd >= 0 {
		_ = sys_close(tbl.listen_fd)
		tbl.listen_fd = -1
	}
	for i := 0; i < DOCKER_SOCK_MAX_CONNS; i += 1 {
		if tbl.slots[i].active {
			docker_sock_close_slot(tbl, i)
		}
	}
}

// Creates parent directories, unlinks any stale socket, binds & listens on AF_UNIX SOCK_STREAM
// at `path` (chmod 0666 so non-root container processes like Traefik can connect).
docker_sock_setup :: proc "contextless" (tbl: ^Docker_Sock_Table, path: cstring) -> bool {
	if path == nil {
		return false
	}
	pb := cstr_bytes(path)
	if len(pb) == 0 || pb[0] != '/' || len(pb) >= 108 {
		return false
	}

	// Ensure parent directories exist (e.g. /var/run).
	dir_buf: [128]u8
	copy_bytes(dir_buf[:], pb)
	dir_buf[len(pb)] = 0
	last_slash := -1
	for i := len(pb) - 1; i > 0; i -= 1 {
		if dir_buf[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash > 0 {
		for i := 1; i <= last_slash; i += 1 {
			if dir_buf[i] == '/' && dir_buf[i - 1] != '/' {
				dir_buf[i] = 0
				_ = sys_mkdir(cstring(&dir_buf[0]), 0o755)
				dir_buf[i] = '/'
			}
		}
	}

	_ = sys_unlink(path)

	lfd := sys_socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0)
	if lfd < 0 {
		return false
	}

	addr: Sockaddr_Un
	addr.sun_family = AF_UNIX
	copy_bytes(addr.sun_path[:], pb)
	addr.sun_path[len(pb)] = 0
	addr_len := u32(2 + len(pb) + 1)

	if sys_bind(lfd, &addr, addr_len) != 0 {
		_ = sys_close(lfd)
		return false
	}
	_ = sys_chmod(path, 0o666)
	if sys_listen(lfd, 32) != 0 {
		_ = sys_close(lfd)
		_ = sys_unlink(path)
		return false
	}

	tbl.listen_fd = lfd
	return true
}

docker_sock_accept :: proc "contextless" (tbl: ^Docker_Sock_Table, exec_fd: i32) {
	if tbl.listen_fd < 0 || exec_fd < 0 {
		return
	}
	for {
		slot := docker_sock_find_free(tbl)
		if slot < 0 {
			break
		}
		cfd := sys_accept4(tbl.listen_fd, nil, nil, SOCK_NONBLOCK | SOCK_CLOEXEC)
		if cfd < 0 {
			break
		}
		cid := tbl.next_conn_id
		tbl.next_conn_id += 1
		if tbl.next_conn_id == 0 {
			tbl.next_conn_id = 1
		}
		tbl.slots[slot] = Docker_Sock_Conn{
			active  = true,
			conn_id = cid,
			fd      = cfd,
		}
		exec_send_frame(exec_fd, cid, EXEC_MSG_DOCKER_OPEN, nil)
	}
}

docker_sock_flush_out :: proc "contextless" (tbl: ^Docker_Sock_Table, idx: int, exec_fd: i32) {
	if !tbl.slots[idx].active || tbl.slots[idx].fd < 0 {
		return
	}
	for tbl.slots[idx].out_len > 0 {
		head := tbl.slots[idx].out_head
		contig := tbl.slots[idx].out_len
		if contig > DOCKER_SOCK_OUT_CAP - head {
			contig = DOCKER_SOCK_OUT_CAP - head
		}
		wn := sys_write(tbl.slots[idx].fd, &g_docker_sock_out_bufs[idx][head], contig)
		if wn > 0 {
			tbl.slots[idx].out_head = (head + wn) & (DOCKER_SOCK_OUT_CAP - 1)
			tbl.slots[idx].out_len -= wn
			if tbl.slots[idx].out_len == 0 {
				tbl.slots[idx].out_head = 0
			}
			continue
		}
		if wn < 0 && -wn == EINTR {
			continue
		}
		if wn < 0 && -wn == EAGAIN {
			return
		}
		// Client disconnected (EPIPE/ECONNRESET).
		cid := tbl.slots[idx].conn_id
		docker_sock_close_slot(tbl, idx)
		exec_send_frame(exec_fd, cid, EXEC_MSG_DOCKER_CLOSE, nil)
		return
	}
	if tbl.slots[idx].out_len == 0 {
		if tbl.slots[idx].host_close {
			docker_sock_close_slot(tbl, idx)
		} else if tbl.slots[idx].host_eof {
			_ = sys_shutdown(tbl.slots[idx].fd, SHUT_WR)
			if tbl.slots[idx].guest_eof {
				docker_sock_close_slot(tbl, idx)
			}
		}
	}
}

docker_sock_queue_out :: proc "contextless" (tbl: ^Docker_Sock_Table, idx: int, data: []u8, exec_fd: i32) {
	if !tbl.slots[idx].active || tbl.slots[idx].fd < 0 || len(data) == 0 {
		return
	}
	off := 0
	if tbl.slots[idx].out_len == 0 {
		for off < len(data) {
			wn := sys_write(tbl.slots[idx].fd, &data[off], len(data) - off)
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
			cid := tbl.slots[idx].conn_id
			docker_sock_close_slot(tbl, idx)
			exec_send_frame(exec_fd, cid, EXEC_MSG_DOCKER_CLOSE, nil)
			return
		}
	}
	if off >= len(data) {
		return
	}
	rem := data[off:]
	if len(rem) > DOCKER_SOCK_OUT_CAP - tbl.slots[idx].out_len {
		// Slow/wedged client overflowed outbound ring: close cleanly.
		cid := tbl.slots[idx].conn_id
		docker_sock_close_slot(tbl, idx)
		exec_send_frame(exec_fd, cid, EXEC_MSG_DOCKER_CLOSE, nil)
		return
	}
	mask := DOCKER_SOCK_OUT_CAP - 1
	tail := (tbl.slots[idx].out_head + tbl.slots[idx].out_len) & mask
	first := len(rem)
	if first > DOCKER_SOCK_OUT_CAP - tail {
		first = DOCKER_SOCK_OUT_CAP - tail
	}
	copy_bytes(g_docker_sock_out_bufs[idx][tail : tail + first], rem[:first])
	if first < len(rem) {
		copy_bytes(g_docker_sock_out_bufs[idx][0 : len(rem) - first], rem[first:])
	}
	tbl.slots[idx].out_len += len(rem)
}

docker_sock_handle_frame :: proc "contextless" (
	tbl: ^Docker_Sock_Table,
	exec_fd: i32,
	conn_id: u32,
	msg_type: u8,
	pl: []u8,
) {
	idx := docker_sock_find_by_id(tbl, conn_id)
	if idx < 0 {
		return
	}
	switch msg_type {
	case EXEC_MSG_DOCKER_DATA:
		if len(pl) > 0 {
			docker_sock_queue_out(tbl, idx, pl, exec_fd)
		}
	case EXEC_MSG_DOCKER_EOF:
		tbl.slots[idx].host_eof = true
		if tbl.slots[idx].out_len == 0 {
			_ = sys_shutdown(tbl.slots[idx].fd, SHUT_WR)
			if tbl.slots[idx].guest_eof {
				docker_sock_close_slot(tbl, idx)
			}
		}
	case EXEC_MSG_DOCKER_CLOSE:
		tbl.slots[idx].host_close = true
		if tbl.slots[idx].out_len == 0 {
			docker_sock_close_slot(tbl, idx)
		}
	}
}
