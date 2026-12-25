package dokar

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "vmm"

Exec_CLI_Options :: struct {
	interactive:   bool,
	tty:           bool,
	detach:        bool,
	workdir:       string,
	user_spec:     string,
	uid:           u32,
	has_uid:       bool,
	gid:           u32,
	has_gid:       bool,
	envs:          [dynamic]string,
	env_files:     [dynamic]string,
	container:     string,
	command:       []string,
	show_help:     bool,
	err_msg:       string,
	err_msg_owned: bool,
	err_exit_code: int,
}

Exec_Target_Info :: struct {
	id:             string,
	name:           string,
	pid:            i32,
	exec_sock_path: string,
}

destroy_exec_cli_options :: proc(opts: ^Exec_CLI_Options, allocator := context.allocator) {
	for e in opts.envs do delete(e, allocator)
	delete(opts.envs)
	delete(opts.env_files)
	if opts.err_msg_owned {
		delete(opts.err_msg, allocator)
	}
	opts^ = {}
}

destroy_exec_target_info :: proc(info: ^Exec_Target_Info, allocator := context.allocator) {
	delete(info.id, allocator)
	delete(info.name, allocator)
	delete(info.exec_sock_path, allocator)
	info^ = {}
}

@(private)
is_exec_short_cluster :: proc(arg: string) -> bool {
	if len(arg) < 2 || arg[0] != '-' || arg[1] == '-' {
		return false
	}
	for i := 1; i < len(arg); i += 1 {
		switch arg[i] {
		case 'i', 't', 'd':
		case:
			return false
		}
	}
	return true
}

parse_exec_args_with_env :: proc(
	args: []string,
	lookup_env: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (opts: Exec_CLI_Options, ok: bool) {
	opts.envs = make([dynamic]string, 0, 8, allocator)
	opts.env_files = make([dynamic]string, 0, 4, allocator)

	cli_envs := make([dynamic]string, 0, 8, allocator)
	defer {
		for e in cli_envs do delete(e, allocator)
		delete(cli_envs)
	}

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if arg == "--" {
			i += 1
			break
		}
		if arg == "--interactive" {
			opts.interactive = true
			i += 1
			continue
		}
		if arg == "--tty" {
			opts.tty = true
			i += 1
			continue
		}
		if arg == "--detach" {
			opts.detach = true
			i += 1
			continue
		}
		if is_exec_short_cluster(arg) {
			for k := 1; k < len(arg); k += 1 {
				switch arg[k] {
				case 'i': opts.interactive = true
				case 't': opts.tty = true
				case 'd': opts.detach = true
				}
			}
			i += 1
			continue
		}
		if arg == "-e" || arg == "--env" {
			if i + 1 >= len(args) {
				opts.err_msg = "missing value for -e/--env"
				opts.err_exit_code = 125
				return opts, false
			}
			if !append_env_flag(&cli_envs, args[i + 1], lookup_env, allocator) {
				opts.err_msg = "invalid -e/--env specification"
				opts.err_exit_code = 125
				return opts, false
			}
			i += 2
			continue
		}
		if strings.has_prefix(arg, "--env=") {
			if !append_env_flag(&cli_envs, arg[len("--env="):], lookup_env, allocator) {
				opts.err_msg = "invalid --env specification"
				opts.err_exit_code = 125
				return opts, false
			}
			i += 1
			continue
		}
		if arg == "--env-file" {
			if i + 1 >= len(args) || len(args[i + 1]) == 0 {
				opts.err_msg = "missing path for --env-file"
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.env_files, args[i + 1])
			i += 2
			continue
		}
		if strings.has_prefix(arg, "--env-file=") {
			val := arg[len("--env-file="):]
			if len(val) == 0 {
				opts.err_msg = "missing path for --env-file"
				opts.err_exit_code = 125
				return opts, false
			}
			append(&opts.env_files, val)
			i += 1
			continue
		}
		if arg == "-w" || arg == "--workdir" {
			if i + 1 >= len(args) || len(args[i + 1]) == 0 || strings.index_byte(args[i + 1], 0) >= 0 {
				opts.err_msg = "missing path for -w/--workdir"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.workdir = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "--workdir=") {
			val := arg[len("--workdir="):]
			if len(val) == 0 || strings.index_byte(val, 0) >= 0 {
				opts.err_msg = "missing path for --workdir"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.workdir = val
			i += 1
			continue
		}
		if arg == "-u" || arg == "--user" {
			if i + 1 >= len(args) {
				opts.err_msg = "missing value for -u/--user"
				opts.err_exit_code = 125
				return opts, false
			}
			uspec, uok := parse_user_spec_full(args[i + 1])
			if !uok {
				opts.err_msg = "invalid -u/--user specification (expected <user|uid>[:<group|gid>])"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.user_spec = args[i + 1]
			opts.uid = uspec.uid
			opts.has_uid = uspec.has_uid
			opts.gid = uspec.gid
			opts.has_gid = uspec.has_gid
			i += 2
			continue
		}
		if strings.has_prefix(arg, "--user=") {
			val := arg[len("--user="):]
			uspec, uok := parse_user_spec_full(val)
			if !uok {
				opts.err_msg = "invalid --user specification (expected <user|uid>[:<group|gid>])"
				opts.err_exit_code = 125
				return opts, false
			}
			opts.user_spec = val
			opts.uid = uspec.uid
			opts.has_uid = uspec.has_uid
			opts.gid = uspec.gid
			opts.has_gid = uspec.has_gid
			i += 1
			continue
		}
		if strings.has_prefix(arg, "-") {
			opts.err_msg = fmt.aprintf("unknown exec option '%s'", arg, allocator = allocator)
			opts.err_msg_owned = true
			opts.err_exit_code = 125
			return opts, false
		}
		break
	}

	if i >= len(args) {
		opts.err_msg = "exec requires a container name/ID and a command"
		opts.err_exit_code = 125
		return opts, false
	}
	opts.container = args[i]
	i += 1
	if i < len(args) && args[i] == "--" {
		i += 1
	}
	if i >= len(args) {
		opts.err_msg = "exec requires a command to run inside the container"
		opts.err_exit_code = 125
		return opts, false
	}
	opts.command = args[i:]

	// Merge --env-file entries first, then explicit -e flags on top (Docker precedence).
	for ef in opts.env_files {
		emsg, eok := load_env_file_into(ef, lookup_env, &opts.envs, allocator)
		if !eok {
			opts.err_msg = emsg
			opts.err_msg_owned = true
			opts.err_exit_code = 125
			return opts, false
		}
	}
	for e in cli_envs {
		upsert_env_entry(&opts.envs, e, allocator)
	}

	_ = mem.Kilobyte
	return opts, true
}

parse_exec_args :: proc(args: []string, allocator := context.allocator) -> (opts: Exec_CLI_Options, ok: bool) {
	return parse_exec_args_with_env(args, os.lookup_env, allocator)
}

resolve_exec_target_in_dir :: proc(
	containers_dir: string,
	target: string,
	allocator := context.allocator,
) -> (info: Exec_Target_Info, err_msg: string, exit_code: int, ok: bool) {
	recs := list_all_containers(containers_dir, allocator)
	defer destroy_container_records(recs, allocator)

	idx, status := resolve_container_target(recs, target)
	if status != .Found {
		msg: string
		if status == .Ambiguous {
			msg = fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator)
		} else {
			msg = fmt.aprintf("No such container: %s", target, allocator = allocator)
		}
		return {}, msg, 125, false
	}

	rec := recs[idx]
	if rec.status == "exited" || !is_pid_alive(rec.pid) {
		return {}, fmt.aprintf("Container %s is not running", target, allocator = allocator), 125, false
	}

	sock := strings.clone(rec.exec_sock_path, allocator) if len(rec.exec_sock_path) > 0 else exec_sock_path_from_containers_dir(containers_dir, rec.id, allocator)
	return Exec_Target_Info{
		id             = strings.clone(rec.id, allocator),
		name           = strings.clone(rec.name, allocator),
		pid            = rec.pid,
		exec_sock_path = sock,
	}, "", 0, true
}

@(private)
g_exec_sig_write_fd: posix.FD = -1

@(private)
on_exec_client_signal :: proc "c" (sig: posix.Signal) {
	fd := sync.atomic_load(&g_exec_sig_write_fd)
	if fd >= 0 {
		b := u8(sig)
		_ = posix.write(fd, &b, 1)
	}
}

@(private)
exec_write_all_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, &data[off], c.size_t(rem))
		if n > 0 {
			off += int(n)
			continue
		}
		err := posix.errno()
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN || err == .EWOULDBLOCK {
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			_ = posix.poll(&pfd, 1, 50)
			continue
		}
		return false
	}
	return true
}

@(private)
exec_connect_with_retry :: proc(sock_path: string, container_pid: i32, max_wait_ms: i64 = 3000) -> (fd: posix.FD, ok: bool) {
	addr: posix.sockaddr_un
	if len(sock_path) == 0 || len(sock_path) >= len(addr.sun_path) {
		return -1, false
	}
	addr.sun_family = .UNIX
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(sock_path) {
		addr.sun_path[i] = c.char(sock_path[i])
	}
	addr.sun_path[len(sock_path)] = 0

	start := time.tick_now()
	for {
		sfd := posix.socket(.UNIX, .STREAM)
		if sfd < 0 {
			return -1, false
		}
		if posix.connect(sfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK {
			return sfd, true
		}
		posix.close(sfd)

		if !is_pid_alive(container_pid) {
			return -1, false
		}
		elapsed := time.duration_nanoseconds(time.tick_since(start)) / 1_000_000
		if elapsed >= max_wait_ms {
			return -1, false
		}
		time.sleep(10 * time.Millisecond)
	}
}

run_exec_session :: proc(opts: Exec_CLI_Options, target: Exec_Target_Info) -> int {
	sfd, cok := exec_connect_with_retry(target.exec_sock_path, target.pid)
	if !cok {
		if !is_pid_alive(target.pid) {
			fmt.eprintf("error: Container %s is not running\n", opts.container)
		} else {
			fmt.eprintf("error: failed to connect to exec channel for container '%s' (%s)\n", opts.container, target.exec_sock_path)
		}
		return 125
	}
	defer posix.close(sfd)

	rows, cols := 24, 80
	use_raw_tty := false
	term_guard: vmm.Term_Guard
	if opts.tty && !opts.detach {
		rows, cols = vmm.get_terminal_size()
		if vmm.is_stdin_tty() {
			use_raw_tty = vmm.term_enter_raw(&term_guard)
		}
	}
	defer vmm.term_restore(&term_guard)

	// Build and send EXEC_START frame.
	start_pl := make([dynamic]u8, 0, 512)
	defer delete(start_pl)
	start_req := vmm.Exec_Start_Request{
		use_tty    = opts.tty && !opts.detach,
		stdin_open = opts.interactive && !opts.detach,
		has_uid    = opts.has_uid,
		has_gid    = opts.has_gid,
		detach     = opts.detach,
		rows       = u16(clamp(rows, 1, 65535)),
		cols       = u16(clamp(cols, 1, 65535)),
		uid        = opts.uid,
		gid        = opts.gid,
		user_spec  = opts.user_spec,
		workdir    = opts.workdir,
		argv       = opts.command,
		envs       = opts.envs[:],
	}
	if !vmm.exec_encode_start_payload(&start_pl, start_req) {
		fmt.eprintln("error: exec request exceeds protocol limits")
		return 125
	}

	tx_frame := make([dynamic]u8, 0, len(start_pl) + vmm.EXEC_HEADER_SIZE)
	defer delete(tx_frame)
	if !vmm.exec_encode_frame(&tx_frame, .Start, start_pl[:]) {
		fmt.eprintln("error: failed to encode exec start frame")
		return 125
	}
	if !exec_write_all_fd(sfd, tx_frame[:]) {
		fmt.eprintln("error: failed to send exec start request to container")
		return 125
	}

	// Self-pipe for forwarding SIGWINCH / SIGINT / SIGTERM cleanly without polling.
	sig_pipe := [2]posix.FD{-1, -1}
	has_sig_pipe := posix.pipe(&sig_pipe) == .OK
	if has_sig_pipe {
		for k in 0 ..< 2 {
			fl := posix.fcntl(sig_pipe[k], .GETFL)
			if fl >= 0 do _ = posix.fcntl(sig_pipe[k], .SETFL, fl | posix.O_NONBLOCK)
		}
		sync.atomic_store(&g_exec_sig_write_fd, sig_pipe[1])
		if use_raw_tty {
			posix.signal(posix.Signal(posix.SIGWINCH), on_exec_client_signal)
			posix.signal(.SIGTERM, on_exec_client_signal)
		} else if !opts.detach {
			posix.signal(.SIGINT, on_exec_client_signal)
			posix.signal(.SIGTERM, on_exec_client_signal)
		}
	}
	defer if has_sig_pipe {
		sync.atomic_store(&g_exec_sig_write_fd, -1)
		if use_raw_tty {
			posix.signal(posix.Signal(posix.SIGWINCH), cast(proc "c" (posix.Signal))posix.SIG_DFL)
			posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		} else if !opts.detach {
			posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
			posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		}
		posix.close(sig_pipe[0])
		posix.close(sig_pipe[1])
	}

	parser: vmm.Exec_Frame_Parser
	vmm.exec_parser_init(&parser)
	defer vmm.exec_parser_destroy(&parser)

	stdin_active := opts.interactive && !opts.detach
	sock_buf: [4096]u8
	in_buf: [4096]u8
	sig_count := 0

	for {
		pfds: [3]posix.pollfd
		nfds := 0
		sock_idx := nfds
		pfds[nfds] = posix.pollfd{fd = sfd, events = {.IN}}
		nfds += 1

		stdin_idx := -1
		if stdin_active {
			stdin_idx = nfds
			pfds[nfds] = posix.pollfd{fd = posix.STDIN_FILENO, events = {.IN}}
			nfds += 1
		}

		sig_idx := -1
		if has_sig_pipe {
			sig_idx = nfds
			pfds[nfds] = posix.pollfd{fd = sig_pipe[0], events = {.IN}}
			nfds += 1
		}

		pr := posix.poll(&pfds[0], posix.nfds_t(nfds), -1)
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}

		if sig_idx >= 0 {
			sig_rev := pfds[sig_idx].revents
			if .IN in sig_rev {
				sb: [16]u8
				sn := posix.read(sig_pipe[0], &sb[0], len(sb))
				for k := 0; k < int(sn); k += 1 {
					sig := posix.Signal(sb[k])
					clear(&tx_frame)
					if sig == posix.Signal(posix.SIGWINCH) {
						nr, nc := vmm.get_terminal_size()
						_ = vmm.exec_encode_winch(&tx_frame, u16(clamp(nr, 1, 65535)), u16(clamp(nc, 1, 65535)))
						_ = exec_write_all_fd(sfd, tx_frame[:])
					} else if sig == .SIGINT || sig == .SIGTERM {
						sig_count += 1
						_ = vmm.exec_encode_signal(&tx_frame, u32(sig))
						_ = exec_write_all_fd(sfd, tx_frame[:])
						if sig_count >= 2 {
							return 128 + int(sig)
						}
					}
				}
			} else if (.HUP in sig_rev) || (.ERR in sig_rev) || (.NVAL in sig_rev) {
				has_sig_pipe = false
			}
		}

		if stdin_idx >= 0 {
			srev := pfds[stdin_idx].revents
			if (.IN in srev) || (.HUP in srev) || (.ERR in srev) || (.NVAL in srev) {
				nr := posix.read(posix.STDIN_FILENO, &in_buf[0], len(in_buf))
				if nr > 0 {
					clear(&tx_frame)
					_ = vmm.exec_encode_frame(&tx_frame, .Stdin, in_buf[:nr])
					if !exec_write_all_fd(sfd, tx_frame[:]) {
						stdin_active = false
					}
				} else if nr == 0 {
					stdin_active = false
					clear(&tx_frame)
					_ = vmm.exec_encode_frame(&tx_frame, .Stdin_EOF, nil)
					_ = exec_write_all_fd(sfd, tx_frame[:])
				} else if (.NVAL in srev) || (posix.errno() != .EINTR && posix.errno() != .EAGAIN && posix.errno() != .EWOULDBLOCK) {
					stdin_active = false
					clear(&tx_frame)
					_ = vmm.exec_encode_frame(&tx_frame, .Stdin_EOF, nil)
					_ = exec_write_all_fd(sfd, tx_frame[:])
				}
			}
		}

		if (.IN in pfds[sock_idx].revents) || (.HUP in pfds[sock_idx].revents) || (.ERR in pfds[sock_idx].revents) || (.NVAL in pfds[sock_idx].revents) {
			nr := posix.read(sfd, &sock_buf[0], len(sock_buf))
			if nr < 0 {
				if posix.errno() == .EINTR || posix.errno() == .EAGAIN {
					continue
				}
				if use_raw_tty {
					fmt.eprint("error: lost connection to container exec channel\r\n")
				} else {
					fmt.eprintln("error: lost connection to container exec channel")
				}
				return 137
			}
			if nr == 0 {
				// Container exited mid-exec before sending EXEC_EXIT.
				return 137
			}
			for pos := 0; pos < int(nr); {
				cons, frame, st := vmm.exec_parser_feed(&parser, sock_buf[pos:int(nr)])
				if cons <= 0 || st == .Protocol_Error {
					if use_raw_tty {
						fmt.eprint("error: malformed exec frame from container\r\n")
					} else {
						fmt.eprintln("error: malformed exec frame from container")
					}
					return 125
				}
				pos += cons
				if st != .Frame_Ready {
					continue
				}
				#partial switch frame.msg_type {
				case .Stdout:
					if len(frame.payload) > 0 {
						_, _ = os.write(os.stdout, frame.payload)
					}
				case .Stderr:
					if len(frame.payload) > 0 {
						_, _ = os.write(os.stderr, frame.payload)
					}
				case .Error:
					if len(frame.payload) > 0 {
						if use_raw_tty {
							fmt.eprintf("error: %s\r\n", string(frame.payload))
						} else {
							fmt.eprintf("error: %s\n", string(frame.payload))
						}
					}
				case .Exit:
					ec, eok := vmm.exec_decode_exit(frame.payload)
					return int(ec) if eok else 125
				}
			}
		}
	}

	return 137
}

cmd_exec :: proc(args: []string) -> int {
	opts, ok := parse_exec_args(args, context.allocator)
	defer destroy_exec_cli_options(&opts, context.allocator)
	if !ok {
		fmt.eprintf("error: %s\n", opts.err_msg)
		print_subcommand_usage_err("exec [-i] [-t] [-d] [-e K[=V]] [--env-file <path>] [-w <dir>] [-u <user|uid[:group|gid]>] <container> [--] <command> [args...]")
		return opts.err_exit_code if opts.err_exit_code != 0 else 125
	}
	if opts.show_help {
		print_subcommand_help("exec [-i|--interactive] [-t|--tty] [-d|--detach] [-e K[=V]] [--env-file <path>] [-w <dir>] [-u <user|uid[:group|gid]>] <container> [--] <command> [args...]", "Execute a command in a running container.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	target, emsg, code, found := resolve_exec_target_in_dir(cdir, opts.container, context.allocator)
	defer destroy_exec_target_info(&target, context.allocator)
	defer delete(emsg)
	if !found {
		fmt.eprintf("error: %s\n", emsg)
		return code if code != 0 else 125
	}

	return run_exec_session(opts, target)
}
