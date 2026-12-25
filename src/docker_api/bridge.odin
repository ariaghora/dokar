package docker_api

import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../vmm"

MAX_CONNS :: 16
CONN_MAX_BUFFERED_BYTES :: HTTP_MAX_HEADER_BYTES + HTTP_MAX_BODY_BYTES

@(private)
Conn :: struct {
	srv:      ^Server,
	conn_id:  u32,
	send_fn:  vmm.Docker_Sock_Send_Fn,
	send_ctx: rawptr,

	mu:               sync.Mutex,
	cond:             sync.Cond,
	in_buf:           [dynamic]u8,
	local_len:        int,
	streaming_events: bool,
	in_eof:           bool,
	closed:           bool,
	done:             bool,
	th:               ^thread.Thread,
}

Server :: struct {
	cfg:       Config,
	allocator: mem.Allocator,
	mu:        sync.Mutex,
	conns:     [MAX_CONNS]^Conn,
	stopping:  bool,
}

server_init :: proc(s: ^Server, cfg: Config, allocator := context.allocator) {
	s^ = Server{
		cfg = Config{
			dokar_home     = strings.clone(cfg.dokar_home, allocator),
			containers_dir = strings.clone(cfg.containers_dir, allocator) if len(cfg.containers_dir) > 0 else "",
			networks_dir   = strings.clone(cfg.networks_dir, allocator) if len(cfg.networks_dir) > 0 else "",
			oci_dir        = strings.clone(cfg.oci_dir, allocator) if len(cfg.oci_dir) > 0 else "",
			read_only      = cfg.read_only,
			server_version = strings.clone(cfg.server_version, allocator) if len(cfg.server_version) > 0 else strings.clone("0.2.0", allocator),
			kernel_version = strings.clone(cfg.kernel_version, allocator) if len(cfg.kernel_version) > 0 else strings.clone("linux-arm64", allocator),
			alive_fn       = cfg.alive_fn,
			events_poll_ms = cfg.events_poll_ms if cfg.events_poll_ms > 0 else 300,
			expose_sensitive = cfg.expose_sensitive,
		},
		allocator = allocator,
	}
}

server_destroy :: proc(s: ^Server) {
	server_close(s)
	a := s.allocator
	delete(s.cfg.dokar_home, a)
	delete(s.cfg.containers_dir, a)
	delete(s.cfg.networks_dir, a)
	delete(s.cfg.oci_dir, a)
	delete(s.cfg.server_version, a)
	delete(s.cfg.kernel_version, a)
	s^ = {}
}

@(private)
reap_finished_conns_locked :: proc(s: ^Server) {
	for i in 0 ..< MAX_CONNS {
		c := s.conns[i]
		if c == nil do continue
		if sync.atomic_load(&c.done) {
			if c.th != nil {
				thread.join(c.th)
				thread.destroy(c.th)
				c.th = nil
			}
			delete(c.in_buf)
			free(c, s.allocator)
			s.conns[i] = nil
		}
	}
}

// Stops and joins all active guest socket worker threads (called when VMM Exec_Bridge stops).
// Safe to reuse the Server across `--restart` attempts once all threads have joined.
server_close :: proc(s: ^Server) {
	if s == nil do return
	sync.atomic_store(&s.stopping, true)

	sync.mutex_lock(&s.mu)
	for i in 0 ..< MAX_CONNS {
		c := s.conns[i]
		if c == nil do continue
		sync.mutex_lock(&c.mu)
		c.closed = true
		sync.cond_broadcast(&c.cond)
		sync.mutex_unlock(&c.mu)
	}
	to_join: [MAX_CONNS]^Conn
	for i in 0 ..< MAX_CONNS {
		to_join[i] = s.conns[i]
		s.conns[i] = nil
	}
	sync.mutex_unlock(&s.mu)

	for i in 0 ..< MAX_CONNS {
		c := to_join[i]
		if c == nil do continue
		if c.th != nil {
			thread.join(c.th)
			thread.destroy(c.th)
			c.th = nil
		}
		delete(c.in_buf)
		free(c, s.allocator)
	}

	sync.atomic_store(&s.stopping, false)
}

server_handler :: proc(s: ^Server) -> vmm.Docker_Sock_Handler {
	return vmm.Docker_Sock_Handler{
		ctx      = s,
		on_frame = server_on_frame,
		on_close = server_on_close,
	}
}

@(private)
server_on_close :: proc(ctx: rawptr) {
	s := (^Server)(ctx)
	server_close(s)
}

@(private)
conn_is_stopped :: proc(c: ^Conn) -> bool {
	if sync.atomic_load(&c.srv.stopping) {
		return true
	}
	sync.mutex_lock(&c.mu)
	closed := c.closed
	sync.mutex_unlock(&c.mu)
	return closed
}

@(private)
conn_send_cancelled :: proc(ctx: rawptr) -> bool {
	c := (^Conn)(ctx)
	return conn_is_stopped(c)
}

@(private)
Close_Cancel_Ctx :: struct {
	srv:        ^Server,
	start:      time.Tick,
	timeout_ms: i64,
}

@(private)
close_send_cancelled :: proc(ctx: rawptr) -> bool {
	cc := (^Close_Cancel_Ctx)(ctx)
	if cc.srv != nil && sync.atomic_load(&cc.srv.stopping) {
		return true
	}
	return i64(time.duration_milliseconds(time.tick_since(cc.start))) >= cc.timeout_ms
}

@(private)
stream_events :: proc(c: ^Conn, opts: Events_Options, allocator: mem.Allocator) -> bool {
	if opts.is_head {
		hdrs := build_chunked_headers(200, "application/json", opts.keep_alive, allocator)
		defer delete(hdrs, allocator)
		return c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, hdrs, conn_send_cancelled, c)
	}

	hdrs := build_chunked_headers(200, "application/json", false, allocator)
	defer delete(hdrs, allocator)
	if !c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, hdrs, conn_send_cancelled, c) {
		return false
	}

	prev := capture_container_snaps(c.srv.cfg, allocator)
	defer destroy_container_snaps(prev, allocator)

	if opts.has_since {
		for snap in prev {
			if snap.created_unix >= opts.since {
				ev := Docker_Event{
					action    = "start",
					id        = snap.id,
					name      = snap.name,
					image     = snap.image,
					labels    = snap.labels,
					time_sec  = snap.created_unix,
					time_nano = snap.created_unix * 1_000_000_000,
				}
				if event_matches_filters(ev, opts.filters) {
					js := marshal_event_json(ev, allocator)
					line := strings.concatenate({js, "\n"}, allocator)
					chunk := build_chunk_frame(transmute([]u8)line, allocator)
					ok := c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, chunk, conn_send_cancelled, c)
					delete(chunk, allocator)
					delete(line, allocator)
					delete(js, allocator)
					if !ok do return false
				}
			}
			if snap.status == "exited" && snap.finished_unix >= opts.since {
				ev := Docker_Event{
					action        = "die",
					id            = snap.id,
					name          = snap.name,
					image         = snap.image,
					exit_code     = snap.exit_code,
					has_exit_code = true,
					labels        = snap.labels,
					time_sec      = snap.finished_unix,
					time_nano     = snap.finished_unix * 1_000_000_000,
				}
				if event_matches_filters(ev, opts.filters) {
					js := marshal_event_json(ev, allocator)
					line := strings.concatenate({js, "\n"}, allocator)
					chunk := build_chunk_frame(transmute([]u8)line, allocator)
					ok := c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, chunk, conn_send_cancelled, c)
					delete(chunk, allocator)
					delete(line, allocator)
					delete(js, allocator)
					if !ok do return false
				}
			}
		}
	}

	poll_ms := c.srv.cfg.events_poll_ms if c.srv.cfg.events_poll_ms > 0 else 300
	for !conn_is_stopped(c) {
		now_t := time.now()
		now_sec := time.to_unix_seconds(now_t)
		if opts.has_until && now_sec >= opts.until {
			term := build_chunk_frame(nil, allocator)
			_ = c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, term, conn_send_cancelled, c)
			delete(term, allocator)
			return true
		}

		slept := 0
		for slept < poll_ms && !conn_is_stopped(c) {
			step := min(30, poll_ms - slept)
			time.sleep(time.Duration(step) * time.Millisecond)
			slept += step
		}
		if conn_is_stopped(c) {
			break
		}

		curr := capture_container_snaps(c.srv.cfg, allocator)
		now_after := time.now()
		sec := time.to_unix_seconds(now_after)
		nano := time.to_unix_nanoseconds(now_after)
		evs := diff_container_snaps(prev, curr, sec, nano, allocator)

		destroy_container_snaps(prev, allocator)
		prev = curr

		for ev in evs {
			if !event_matches_filters(ev, opts.filters) {
				continue
			}
			js := marshal_event_json(ev, allocator)
			line := strings.concatenate({js, "\n"}, allocator)
			chunk := build_chunk_frame(transmute([]u8)line, allocator)
			ok := c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, chunk, conn_send_cancelled, c)
			delete(chunk, allocator)
			delete(line, allocator)
			delete(js, allocator)
			if !ok {
				destroy_docker_events(evs, allocator)
				return false
			}
		}
		destroy_docker_events(evs, allocator)
	}
	return false
}

@(private)
conn_worker_proc :: proc(t: ^thread.Thread) {
	c := (^Conn)(t.data)
	a := c.srv.allocator
	defer sync.atomic_store(&c.done, true)

	local := make([dynamic]u8, 0, 1024, a)
	defer delete(local)

	for {
		eof := false
		closed := false
		sync.mutex_lock(&c.mu)
		for len(c.in_buf) == 0 && !c.in_eof && !c.closed && !sync.atomic_load(&c.srv.stopping) {
			sync.cond_wait(&c.cond, &c.mu)
		}
		if len(c.in_buf) > 0 {
			if len(local) + len(c.in_buf) > CONN_MAX_BUFFERED_BYTES {
				c.closed = true
				clear(&c.in_buf)
			} else {
				append(&local, ..c.in_buf[:])
				clear(&c.in_buf)
				c.local_len = len(local)
			}
		}
		eof = c.in_eof
		closed = c.closed || sync.atomic_load(&c.srv.stopping)
		sync.mutex_unlock(&c.mu)

		if closed {
			break
		}

		should_close := false
		for len(local) > 0 {
			req, consumed, st := parse_http_request(local[:], a)
			if st == .Need_More {
				break
			}
			if st == .Bad_Request {
				resp := json_error_response(400, "bad HTTP request", false, false, a)
				_ = c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, resp, conn_send_cancelled, c)
				delete(resp, a)
				should_close = true
				break
			}
			rem := len(local) - consumed
			if rem > 0 {
				copy(local[:rem], local[consumed:])
			}
			resize(&local, rem)
			sync.mutex_lock(&c.mu)
			c.local_len = rem
			sync.mutex_unlock(&c.mu)

			keep_alive := req.keep_alive
			resp, is_events, eopts := handle_request(c.srv.cfg, req, a)
			destroy_http_request(&req, a)

			if is_events {
				is_head := eopts.is_head
				if !is_head {
					sync.mutex_lock(&c.mu)
					if len(c.in_buf) > 0 || len(local) > 0 {
						c.closed = true
						clear(&c.in_buf)
					} else {
						c.streaming_events = true
					}
					sync.mutex_unlock(&c.mu)
					if conn_is_stopped(c) {
						destroy_events_options(&eopts, a)
						should_close = true
						break
					}
				}
				ok := stream_events(c, eopts, a)
				destroy_events_options(&eopts, a)
				if !ok || !is_head || !keep_alive {
					should_close = true
					break
				}
				continue
			}

			ok := c.send_fn(c.send_ctx, .Docker_Data, c.conn_id, resp, conn_send_cancelled, c)
			delete(resp, a)
			if !ok || !keep_alive {
				should_close = true
				break
			}
		}

		if should_close || (eof && len(local) == 0) {
			break
		}
		if eof && len(local) > 0 {
			break
		}
	}

	if !sync.atomic_load(&c.srv.stopping) {
		cc := Close_Cancel_Ctx{srv = c.srv, start = time.tick_now(), timeout_ms = 50}
		_ = c.send_fn(c.send_ctx, .Docker_Close, c.conn_id, nil, close_send_cancelled, &cc)
	}
}

@(private)
server_on_frame :: proc(
	ctx: rawptr,
	msg_type: vmm.Exec_Msg_Type,
	conn_id: u32,
	payload: []u8,
	send_fn: vmm.Docker_Sock_Send_Fn,
	send_ctx: rawptr,
) {
	s := (^Server)(ctx)
	if s == nil || sync.atomic_load(&s.stopping) || conn_id == 0 {
		return
	}

	sync.mutex_lock(&s.mu)
	reap_finished_conns_locked(s)

	#partial switch msg_type {
	case .Docker_Open:
		duplicate := false
		free_slot := -1
		for i in 0 ..< MAX_CONNS {
			if s.conns[i] != nil {
				if s.conns[i].conn_id == conn_id {
					duplicate = true
					break
				}
			} else if free_slot < 0 {
				free_slot = i
			}
		}
		if duplicate {
			sync.mutex_unlock(&s.mu)
			return
		}
		if free_slot < 0 {
			sync.mutex_unlock(&s.mu)
			cc := Close_Cancel_Ctx{srv = s, start = time.tick_now(), timeout_ms = 2}
			_ = send_fn(send_ctx, .Docker_Close, conn_id, nil, close_send_cancelled, &cc)
			return
		}
		c := new(Conn, s.allocator)
		c.srv = s
		c.conn_id = conn_id
		c.send_fn = send_fn
		c.send_ctx = send_ctx
		c.in_buf = make([dynamic]u8, 0, 512, s.allocator)
		th := thread.create(conn_worker_proc)
		if th == nil {
			delete(c.in_buf)
			free(c, s.allocator)
			sync.mutex_unlock(&s.mu)
			cc := Close_Cancel_Ctx{srv = s, start = time.tick_now(), timeout_ms = 2}
			_ = send_fn(send_ctx, .Docker_Close, conn_id, nil, close_send_cancelled, &cc)
			return
		}
		th.data = c
		c.th = th
		s.conns[free_slot] = c
		sync.mutex_unlock(&s.mu)
		thread.start(th)
		return

	case .Docker_Data:
		for i in 0 ..< MAX_CONNS {
			c := s.conns[i]
			if c != nil && c.conn_id == conn_id {
				sync.mutex_lock(&c.mu)
				if !c.closed {
					if c.streaming_events || len(c.in_buf) + c.local_len + len(payload) > CONN_MAX_BUFFERED_BYTES {
						c.closed = true
						clear(&c.in_buf)
						sync.cond_signal(&c.cond)
					} else if len(payload) > 0 {
						append(&c.in_buf, ..payload)
						sync.cond_signal(&c.cond)
					}
				}
				sync.mutex_unlock(&c.mu)
				break
			}
		}

	case .Docker_EOF:
		for i in 0 ..< MAX_CONNS {
			c := s.conns[i]
			if c != nil && c.conn_id == conn_id {
				sync.mutex_lock(&c.mu)
				c.in_eof = true
				sync.cond_signal(&c.cond)
				sync.mutex_unlock(&c.mu)
				break
			}
		}

	case .Docker_Close:
		for i in 0 ..< MAX_CONNS {
			c := s.conns[i]
			if c != nil && c.conn_id == conn_id {
				sync.mutex_lock(&c.mu)
				c.closed = true
				sync.cond_signal(&c.cond)
				sync.mutex_unlock(&c.mu)
				break
			}
		}
	}

	sync.mutex_unlock(&s.mu)
}
