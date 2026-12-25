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

// Creates parent directories symlink-safely (openat with O_NOFOLLOW | O_DIRECTORY),
// unlinks any stale socket without following leaf symlinks, and binds & listens on
// AF_UNIX SOCK_STREAM at `path` with mode 0600 owned by owner_uid:owner_gid.
docker_sock_setup :: proc "contextless" (tbl: ^Docker_Sock_Table, path: cstring, owner_uid: u32, owner_gid: u32) -> bool {
	if path == nil {
		return false
	}
	pb := cstr_bytes(path)
	if len(pb) == 0 || pb[0] != '/' || len(pb) >= 108 {
		return false
	}

	root_fd := sys_open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
	if root_fd < 0 {
		return false
	}
	defer _ = sys_close(root_fd)

	// Standard Debian/Ubuntu/Alpine images ship /var/run -> /run. Allow strictly that
	// distro-standard alias if verified inside root_fd, while rejecting arbitrary symlinks.
	eff_path := pb
	rewritten: [128]u8
	if has_prefix(pb, "/var/run/") {
		if vfd := sys_openat(root_fd, "var", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); vfd >= 0 {
			rst: Stat
			if sys_fstatat(vfd, "run", &rst, AT_SYMLINK_NOFOLLOW) == 0 && (rst.st_mode & S_IFMT) == S_IFLNK {
				lbuf: [32]u8
				ln := sys_readlinkat(vfd, "run", &lbuf[0], len(lbuf))
				if ln > 0 {
					lt := lbuf[:ln]
					if bytes_eq(lt, transmute([]u8)string("/run")) || bytes_eq(lt, transmute([]u8)string("../run")) {
						p := append_str(rewritten[:], 0, "/run/")
						p = append_bytes(rewritten[:], p, pb[9:])
						if p < len(rewritten) {
							rewritten[p] = 0
							eff_path = rewritten[:p]
						}
					}
				}
			}
			_ = sys_close(vfd)
		}
	}

	parent_fd, leaf, werr := walk_create_dirs_nofollow(root_fd, eff_path, false)
	if werr != 0 || parent_fd < 0 || len(leaf) == 0 || len(leaf) >= 104 {
		return false
	}
	defer _ = sys_close(parent_fd)

	leaf_buf: [108]u8
	copy_bytes(leaf_buf[:], leaf)
	leaf_buf[len(leaf)] = 0
	leaf_c := cstring(&leaf_buf[0])

	// Only unlink a stale socket entry (never follow or delete arbitrary non-socket files).
	ex_st: Stat
	if sys_fstatat(parent_fd, leaf_c, &ex_st, AT_SYMLINK_NOFOLLOW) == 0 {
		if (ex_st.st_mode & S_IFMT) != S_IFSOCK {
			return false
		}
		_ = sys_unlinkat(parent_fd, leaf_c, 0)
	}

	lfd := sys_socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0)
	if lfd < 0 {
		return false
	}

	// Bind relative to the verified parent_fd directory to eliminate path TOCTOU,
	// and create with umask 0177 so the socket is 0600 from creation (zero 0666 window).
	old_cwd := sys_open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
	if old_cwd < 0 {
		_ = sys_close(lfd)
		return false
	}
	defer {
		_ = sys_fchdir(old_cwd)
		_ = sys_close(old_cwd)
	}
	if sys_fchdir(parent_fd) != 0 {
		_ = sys_close(lfd)
		return false
	}

	addr: Sockaddr_Un
	addr.sun_family = AF_UNIX
	addr.sun_path[0] = '.'
	addr.sun_path[1] = '/'
	copy_bytes(addr.sun_path[2:], leaf)
	addr.sun_path[2 + len(leaf)] = 0
	addr_len := u32(2 + 2 + len(leaf) + 1)

	old_umask := sys_umask(0o177)
	if sys_bind(lfd, &addr, addr_len) != 0 {
		_ = sys_umask(old_umask)
		_ = sys_close(lfd)
		return false
	}
	_ = sys_umask(old_umask)
	_ = sys_fchownat(parent_fd, leaf_c, owner_uid, owner_gid, AT_SYMLINK_NOFOLLOW)
	_ = sys_fchmodat(parent_fd, leaf_c, 0o600, 0)
	if sys_listen(lfd, 32) != 0 {
		_ = sys_close(lfd)
		_ = sys_unlinkat(parent_fd, leaf_c, 0)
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
