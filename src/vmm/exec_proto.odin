package vmm

import "core:encoding/endian"
import "core:mem"
import "core:strings"

EXEC_MAGIC_0      :: u8('D')
EXEC_MAGIC_1      :: u8('E')
EXEC_HEADER_SIZE  :: 12
EXEC_MAX_PAYLOAD  :: 65536
EXEC_MAX_SESSIONS :: 16
EXEC_SET_TIME_PAYLOAD_SIZE :: 16
EXEC_SET_TIME_FRAME_SIZE   :: EXEC_HEADER_SIZE + EXEC_SET_TIME_PAYLOAD_SIZE
EXEC_PIDS_RESP_PAYLOAD_SIZE :: 8
EXEC_PIDS_RESP_FRAME_SIZE   :: EXEC_HEADER_SIZE + EXEC_PIDS_RESP_PAYLOAD_SIZE

EXEC_FLAG_TTY        :: u8(1 << 0)
EXEC_FLAG_STDIN_OPEN :: u8(1 << 1)
EXEC_FLAG_HAS_UID    :: u8(1 << 2)
EXEC_FLAG_HAS_GID    :: u8(1 << 3)
EXEC_FLAG_DETACH     :: u8(1 << 4)
EXEC_FLAG_HAS_USER_SPEC :: u8(1 << 5)

Exec_Msg_Type :: enum u8 {
	None            = 0,
	Start           = 1,
	Stdin           = 2,
	Stdin_EOF       = 3,
	Stdout          = 4,
	Stderr          = 5,
	Winch           = 6,
	Signal          = 7,
	Exit            = 8,
	Error           = 9,
	Set_Time        = 10,
	Docker_Open     = 11,
	Docker_Data     = 12,
	Docker_EOF      = 13,
	Docker_Close    = 14,
	Pids_Req        = 15,
	Pids_Resp       = 16,
	Snapshot_Create = 0x80,
	Snapshot_Result = 0x81,
}


Exec_Start_Request :: struct {
	use_tty:    bool,
	stdin_open: bool,
	has_uid:    bool,
	has_gid:    bool,
	detach:     bool,
	rows:       u16,
	cols:       u16,
	uid:        u32,
	gid:        u32,
	user_spec:  string,
	workdir:    string,
	argv:       []string,
	envs:       []string,
}

Exec_Frame :: struct {
	msg_type:   Exec_Msg_Type,
	flags:      u8,
	session_id: u32,
	payload:    []u8,
}

Exec_Parse_Result :: enum {
	Need_More,
	Frame_Ready,
	Protocol_Error,
}

Exec_Frame_Parser :: struct {
	hdr:         [EXEC_HEADER_SIZE]u8,
	hdr_pos:     int,
	msg_type:    Exec_Msg_Type,
	flags:       u8,
	session_id:  u32,
	payload_len: u32,
	payload_buf: [dynamic]u8,
	allocator:   mem.Allocator,
}

// Zero-allocation fixed-capacity frame parser for hot-path bridge multiplexing.
Exec_Fixed_Parser :: struct {
	hdr:         [EXEC_HEADER_SIZE]u8,
	hdr_pos:     int,
	msg_type:    Exec_Msg_Type,
	flags:       u8,
	session_id:  u32,
	payload_len: u32,
	payload_pos: int,
	payload_buf: [EXEC_MAX_PAYLOAD]u8,
}

exec_start_request_destroy :: proc(req: ^Exec_Start_Request, allocator := context.allocator) {
	delete(req.user_spec, allocator)
	delete(req.workdir, allocator)
	for a in req.argv do delete(a, allocator)
	delete(req.argv, allocator)
	for e in req.envs do delete(e, allocator)
	delete(req.envs, allocator)
	req^ = {}
}

exec_parser_init :: proc(p: ^Exec_Frame_Parser, allocator := context.allocator) {
	p^ = Exec_Frame_Parser{payload_buf = make([dynamic]u8, 0, 256, allocator), allocator = allocator}
}

exec_parser_destroy :: proc(p: ^Exec_Frame_Parser) {
	delete(p.payload_buf)
	p^ = {}
}

exec_parser_reset :: proc(p: ^Exec_Frame_Parser) {
	p.hdr_pos = 0
	p.msg_type = .None
	p.flags = 0
	p.session_id = 0
	p.payload_len = 0
	clear(&p.payload_buf)
}

exec_fixed_parser_reset :: proc(p: ^Exec_Fixed_Parser) {
	p.hdr_pos = 0
	p.msg_type = .None
	p.flags = 0
	p.session_id = 0
	p.payload_len = 0
	p.payload_pos = 0
}

@(private)
exec_append_u16le :: proc(buf: ^[dynamic]u8, v: u16) {
	b: [2]u8
	endian.put_u16(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private)
exec_append_u32le :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private)
exec_read_u16le :: proc(src: []u8, pos: ^int) -> (u16, bool) {
	if pos^ + 2 > len(src) {
		return 0, false
	}
	v, _ := endian.get_u16(src[pos^ : pos^ + 2], .Little)
	pos^ += 2
	return v, true
}

@(private)
exec_read_u32le :: proc(src: []u8, pos: ^int) -> (u32, bool) {
	if pos^ + 4 > len(src) {
		return 0, false
	}
	v, _ := endian.get_u32(src[pos^ : pos^ + 4], .Little)
	pos^ += 4
	return v, true
}

exec_encode_header :: proc(
	hdr: ^[EXEC_HEADER_SIZE]u8,
	msg_type: Exec_Msg_Type,
	payload_len: int,
	session_id: u32 = 0,
	flags: u8 = 0,
) -> bool {
	if msg_type == .None || payload_len < 0 || payload_len > EXEC_MAX_PAYLOAD {
		return false
	}
	hdr[0] = EXEC_MAGIC_0
	hdr[1] = EXEC_MAGIC_1
	hdr[2] = u8(msg_type)
	hdr[3] = flags
	endian.put_u32(hdr[4:8], .Little, session_id)
	endian.put_u32(hdr[8:12], .Little, u32(payload_len))
	return true
}

exec_encode_frame_into :: proc(
	dst: []u8,
	msg_type: Exec_Msg_Type,
	payload: []u8,
	session_id: u32 = 0,
	flags: u8 = 0,
) -> (written: int, ok: bool) {
	total := EXEC_HEADER_SIZE + len(payload)
	if total > len(dst) {
		return 0, false
	}
	hdr: [EXEC_HEADER_SIZE]u8
	if !exec_encode_header(&hdr, msg_type, len(payload), session_id, flags) {
		return 0, false
	}
	copy(dst[0:EXEC_HEADER_SIZE], hdr[:])
	if len(payload) > 0 {
		copy(dst[EXEC_HEADER_SIZE:total], payload)
	}
	return total, true
}

exec_encode_frame :: proc(buf: ^[dynamic]u8, msg_type: Exec_Msg_Type, payload: []u8, flags: u8 = 0, session_id: u32 = 0) -> bool {
	if msg_type == .None || len(payload) > EXEC_MAX_PAYLOAD {
		return false
	}
	hdr: [EXEC_HEADER_SIZE]u8
	hdr[0] = EXEC_MAGIC_0
	hdr[1] = EXEC_MAGIC_1
	hdr[2] = u8(msg_type)
	hdr[3] = flags
	endian.put_u32(hdr[4:8], .Little, session_id)
	endian.put_u32(hdr[8:12], .Little, u32(len(payload)))
	append(buf, ..hdr[:])
	if len(payload) > 0 {
		append(buf, ..payload)
	}
	return true
}

exec_encode_start_payload :: proc(buf: ^[dynamic]u8, req: Exec_Start_Request) -> bool {
	if len(req.argv) == 0 || len(req.argv) > 256 || len(req.envs) > 256 || len(req.workdir) > 0xFFFF || len(req.user_spec) > 0xFFFF {
		return false
	}
	start_len := len(buf)
	flags: u8 = 0
	if req.use_tty    do flags |= EXEC_FLAG_TTY
	if req.stdin_open do flags |= EXEC_FLAG_STDIN_OPEN
	if req.has_uid    do flags |= EXEC_FLAG_HAS_UID
	if req.has_gid    do flags |= EXEC_FLAG_HAS_GID
	if req.detach     do flags |= EXEC_FLAG_DETACH
	if len(req.user_spec) > 0 do flags |= EXEC_FLAG_HAS_USER_SPEC

	append(buf, flags, 0)
	exec_append_u16le(buf, req.rows)
	exec_append_u16le(buf, req.cols)
	exec_append_u32le(buf, req.uid)
	exec_append_u32le(buf, req.gid)

	exec_append_u16le(buf, u16(len(req.workdir)))
	if len(req.workdir) > 0 {
		append(buf, ..transmute([]u8)req.workdir)
	}

	exec_append_u16le(buf, u16(len(req.argv)))
	for a in req.argv {
		if len(a) > 0xFFFF {
			resize(buf, start_len)
			return false
		}
		exec_append_u16le(buf, u16(len(a)))
		if len(a) > 0 {
			append(buf, ..transmute([]u8)a)
		}
	}

	exec_append_u16le(buf, u16(len(req.envs)))
	for e in req.envs {
		if len(e) > 0xFFFF {
			resize(buf, start_len)
			return false
		}
		exec_append_u16le(buf, u16(len(e)))
		if len(e) > 0 {
			append(buf, ..transmute([]u8)e)
		}
	}
	if len(req.user_spec) > 0 {
		exec_append_u16le(buf, u16(len(req.user_spec)))
		append(buf, ..transmute([]u8)req.user_spec)
	}

	if len(buf) - start_len > EXEC_MAX_PAYLOAD {
		resize(buf, start_len)
		return false
	}
	return true
}

exec_decode_start_payload :: proc(payload: []u8, allocator := context.allocator) -> (req: Exec_Start_Request, ok: bool) {
	if len(payload) < 14 {
		return {}, false
	}
	pos := 0
	flags := payload[0]
	pos = 2
	rows, ok_r := exec_read_u16le(payload, &pos)
	cols, ok_c := exec_read_u16le(payload, &pos)
	uid, ok_u := exec_read_u32le(payload, &pos)
	gid, ok_g := exec_read_u32le(payload, &pos)
	if !ok_r || !ok_c || !ok_u || !ok_g {
		return {}, false
	}

	wd_len, ok_wdl := exec_read_u16le(payload, &pos)
	if !ok_wdl || pos + int(wd_len) > len(payload) {
		return {}, false
	}
	wd_raw := string(payload[pos : pos + int(wd_len)])
	pos += int(wd_len)

	argc, ok_argc := exec_read_u16le(payload, &pos)
	if !ok_argc || argc == 0 || argc > 256 {
		return {}, false
	}

	argv := make([]string, int(argc), allocator)
	parsed_argv := 0
	for i in 0 ..< int(argc) {
		alen, ok_al := exec_read_u16le(payload, &pos)
		if !ok_al || pos + int(alen) > len(payload) {
			for j in 0 ..< parsed_argv do delete(argv[j], allocator)
			delete(argv, allocator)
			return {}, false
		}
		argv[i] = strings.clone(string(payload[pos : pos + int(alen)]), allocator)
		pos += int(alen)
		parsed_argv += 1
	}

	envc, ok_envc := exec_read_u16le(payload, &pos)
	if !ok_envc || envc > 256 {
		for a in argv do delete(a, allocator)
		delete(argv, allocator)
		return {}, false
	}

	envs := make([]string, int(envc), allocator)
	parsed_envs := 0
	for i in 0 ..< int(envc) {
		elen, ok_el := exec_read_u16le(payload, &pos)
		if !ok_el || pos + int(elen) > len(payload) {
			for j in 0 ..< parsed_envs do delete(envs[j], allocator)
			delete(envs, allocator)
			for a in argv do delete(a, allocator)
			delete(argv, allocator)
			return {}, false
		}
		envs[i] = strings.clone(string(payload[pos : pos + int(elen)]), allocator)
		pos += int(elen)
		parsed_envs += 1
	}

	user_spec := ""
	if (flags & EXEC_FLAG_HAS_USER_SPEC) != 0 {
		ulen, ok_ul := exec_read_u16le(payload, &pos)
		if !ok_ul || pos + int(ulen) > len(payload) {
			for e in envs do delete(e, allocator)
			delete(envs, allocator)
			for a in argv do delete(a, allocator)
			delete(argv, allocator)
			return {}, false
		}
		if ulen > 0 {
			user_spec = strings.clone(string(payload[pos : pos + int(ulen)]), allocator)
		}
		pos += int(ulen)
	}

	req = Exec_Start_Request{
		use_tty    = (flags & EXEC_FLAG_TTY) != 0,
		stdin_open = (flags & EXEC_FLAG_STDIN_OPEN) != 0,
		has_uid    = (flags & EXEC_FLAG_HAS_UID) != 0,
		has_gid    = (flags & EXEC_FLAG_HAS_GID) != 0,
		detach     = (flags & EXEC_FLAG_DETACH) != 0,
		rows       = rows,
		cols       = cols,
		uid        = uid,
		gid        = gid,
		user_spec  = user_spec,
		workdir    = strings.clone(wd_raw, allocator) if len(wd_raw) > 0 else "",
		argv       = argv,
		envs       = envs,
	}
	return req, true
}

exec_encode_winch :: proc(buf: ^[dynamic]u8, rows, cols: u16, session_id: u32 = 0) -> bool {
	payload: [4]u8
	endian.put_u16(payload[0:2], .Little, rows)
	endian.put_u16(payload[2:4], .Little, cols)
	return exec_encode_frame(buf, .Winch, payload[:], 0, session_id)
}

exec_decode_winch :: proc(payload: []u8) -> (rows, cols: u16, ok: bool) {
	if len(payload) != 4 {
		return 0, 0, false
	}
	r, _ := endian.get_u16(payload[0:2], .Little)
	c, _ := endian.get_u16(payload[2:4], .Little)
	return r, c, true
}

exec_encode_signal :: proc(buf: ^[dynamic]u8, signo: u32, session_id: u32 = 0) -> bool {
	payload: [4]u8
	endian.put_u32(payload[0:4], .Little, signo)
	return exec_encode_frame(buf, .Signal, payload[:], 0, session_id)
}

exec_decode_signal :: proc(payload: []u8) -> (signo: u32, ok: bool) {
	if len(payload) != 4 {
		return 0, false
	}
	v, _ := endian.get_u32(payload[0:4], .Little)
	return v, true
}

exec_encode_exit :: proc(buf: ^[dynamic]u8, exit_code: i32, session_id: u32 = 0) -> bool {
	payload: [4]u8
	endian.put_u32(payload[0:4], .Little, u32(exit_code))
	return exec_encode_frame(buf, .Exit, payload[:], 0, session_id)
}

exec_decode_exit :: proc(payload: []u8) -> (exit_code: i32, ok: bool) {
	if len(payload) != 4 {
		return 0, false
	}
	v, _ := endian.get_u32(payload[0:4], .Little)
	return i32(v), true
}

exec_encode_set_time_frame_fixed :: proc(dst: ^[EXEC_SET_TIME_FRAME_SIZE]u8, sec, nsec: i64, session_id: u32 = 0) {
	dst[0] = EXEC_MAGIC_0
	dst[1] = EXEC_MAGIC_1
	dst[2] = u8(Exec_Msg_Type.Set_Time)
	dst[3] = 0
	endian.put_u32(dst[4:8], .Little, session_id)
	endian.put_u32(dst[8:12], .Little, EXEC_SET_TIME_PAYLOAD_SIZE)
	endian.put_u64(dst[12:20], .Little, u64(sec))
	endian.put_u64(dst[20:28], .Little, u64(nsec))
}

exec_encode_set_time :: proc(buf: ^[dynamic]u8, sec, nsec: i64, session_id: u32 = 0) -> bool {
	payload: [EXEC_SET_TIME_PAYLOAD_SIZE]u8
	endian.put_u64(payload[0:8], .Little, u64(sec))
	endian.put_u64(payload[8:16], .Little, u64(nsec))
	return exec_encode_frame(buf, .Set_Time, payload[:], 0, session_id)
}

exec_decode_set_time :: proc(payload: []u8) -> (sec, nsec: i64, ok: bool) {
	if len(payload) != EXEC_SET_TIME_PAYLOAD_SIZE {
		return 0, 0, false
	}
	s, _ := endian.get_u64(payload[0:8], .Little)
	ns, _ := endian.get_u64(payload[8:16], .Little)
	si := i64(s)
	nsi := i64(ns)
	if si <= 0 || nsi < 0 || nsi >= 1_000_000_000 {
		return 0, 0, false
	}
	return si, nsi, true
}

exec_encode_pids_req :: proc(buf: ^[dynamic]u8, session_id: u32 = 0) -> bool {
	return exec_encode_frame(buf, .Pids_Req, nil, 0, session_id)
}

exec_encode_pids_resp :: proc(buf: ^[dynamic]u8, pids: u64, session_id: u32 = 0) -> bool {
	payload: [EXEC_PIDS_RESP_PAYLOAD_SIZE]u8
	endian.put_u64(payload[0:8], .Little, pids)
	return exec_encode_frame(buf, .Pids_Resp, payload[:], 0, session_id)
}

exec_decode_pids_resp :: proc(payload: []u8) -> (pids: u64, ok: bool) {
	if len(payload) != EXEC_PIDS_RESP_PAYLOAD_SIZE {
		return 0, false
	}
	v, _ := endian.get_u64(payload[0:8], .Little)
	return v, true
}

exec_parser_feed :: proc(p: ^Exec_Frame_Parser, data: []u8) -> (consumed: int, frame: Exec_Frame, status: Exec_Parse_Result) {
	if len(data) == 0 {
		return 0, {}, .Need_More
	}
	pos := 0
	if p.hdr_pos < EXEC_HEADER_SIZE {
		need := EXEC_HEADER_SIZE - p.hdr_pos
		take := min(need, len(data) - pos)
		copy(p.hdr[p.hdr_pos : p.hdr_pos + take], data[pos : pos + take])
		p.hdr_pos += take
		pos += take
		if p.hdr_pos < EXEC_HEADER_SIZE {
			return pos, {}, .Need_More
		}
		if p.hdr[0] != EXEC_MAGIC_0 || p.hdr[1] != EXEC_MAGIC_1 {
			exec_parser_reset(p)
			return pos, {}, .Protocol_Error
		}
		mtype := Exec_Msg_Type(p.hdr[2])
		valid_mtype := (u8(mtype) >= u8(Exec_Msg_Type.Start) && u8(mtype) <= u8(Exec_Msg_Type.Pids_Resp)) ||
			mtype == .Snapshot_Create || mtype == .Snapshot_Result
		if !valid_mtype {
			exec_parser_reset(p)
			return pos, {}, .Protocol_Error
		}
		sid, _ := endian.get_u32(p.hdr[4:8], .Little)
		plen, _ := endian.get_u32(p.hdr[8:12], .Little)
		if plen > EXEC_MAX_PAYLOAD {
			exec_parser_reset(p)
			return pos, {}, .Protocol_Error
		}
		p.msg_type = mtype
		p.flags = p.hdr[3]
		p.session_id = sid
		p.payload_len = plen
		clear(&p.payload_buf)
		if plen == 0 {
			f := Exec_Frame{msg_type = p.msg_type, flags = p.flags, session_id = p.session_id, payload = nil}
			p.hdr_pos = 0
			return pos, f, .Frame_Ready
		}
	}

	rem := int(p.payload_len) - len(p.payload_buf)
	if rem > 0 && pos < len(data) {
		take := min(rem, len(data) - pos)
		append(&p.payload_buf, ..data[pos : pos + take])
		pos += take
	}
	if len(p.payload_buf) == int(p.payload_len) {
		f := Exec_Frame{
			msg_type   = p.msg_type,
			flags      = p.flags,
			session_id = p.session_id,
			payload    = p.payload_buf[:],
		}
		p.hdr_pos = 0
		return pos, f, .Frame_Ready
	}
	return pos, {}, .Need_More
}

exec_fixed_parser_feed :: proc(p: ^Exec_Fixed_Parser, data: []u8) -> (consumed: int, frame: Exec_Frame, status: Exec_Parse_Result) {
	if len(data) == 0 {
		return 0, {}, .Need_More
	}
	pos := 0
	if p.hdr_pos < EXEC_HEADER_SIZE {
		need := EXEC_HEADER_SIZE - p.hdr_pos
		take := min(need, len(data) - pos)
		copy(p.hdr[p.hdr_pos : p.hdr_pos + take], data[pos : pos + take])
		p.hdr_pos += take
		pos += take
		if p.hdr_pos < EXEC_HEADER_SIZE {
			return pos, {}, .Need_More
		}
		if p.hdr[0] != EXEC_MAGIC_0 || p.hdr[1] != EXEC_MAGIC_1 {
			exec_fixed_parser_reset(p)
			return pos, {}, .Protocol_Error
		}
		mtype := Exec_Msg_Type(p.hdr[2])
		valid_mtype := (u8(mtype) >= u8(Exec_Msg_Type.Start) && u8(mtype) <= u8(Exec_Msg_Type.Pids_Resp)) ||
			mtype == .Snapshot_Create || mtype == .Snapshot_Result
		if !valid_mtype {
			exec_fixed_parser_reset(p)
			return pos, {}, .Protocol_Error
		}
		sid, _ := endian.get_u32(p.hdr[4:8], .Little)
		plen, _ := endian.get_u32(p.hdr[8:12], .Little)
		if plen > EXEC_MAX_PAYLOAD {
			exec_fixed_parser_reset(p)
			return pos, {}, .Protocol_Error
		}
		p.msg_type = mtype
		p.flags = p.hdr[3]
		p.session_id = sid
		p.payload_len = plen
		p.payload_pos = 0
		if plen == 0 {
			f := Exec_Frame{msg_type = p.msg_type, flags = p.flags, session_id = p.session_id, payload = nil}
			p.hdr_pos = 0
			return pos, f, .Frame_Ready
		}
	}

	rem := int(p.payload_len) - p.payload_pos
	if rem > 0 && pos < len(data) {
		take := min(rem, len(data) - pos)
		copy(p.payload_buf[p.payload_pos : p.payload_pos + take], data[pos : pos + take])
		p.payload_pos += take
		pos += take
	}
	if p.payload_pos == int(p.payload_len) {
		f := Exec_Frame{
			msg_type   = p.msg_type,
			flags      = p.flags,
			session_id = p.session_id,
			payload    = p.payload_buf[:p.payload_pos],
		}
		p.hdr_pos = 0
		p.payload_pos = 0
		return pos, f, .Frame_Ready
	}
	return pos, {}, .Need_More
}

Snapshot_IPC_Request :: struct {
	snapshots_dir: string,
	snapshot_name: string,
	source:        string,
	image:         string,
}

Snapshot_IPC_Result :: struct {
	ok:            bool,
	nonzero_pages: u64,
	disk_bytes:    u64,
	err_msg:       string,
}

destroy_snapshot_ipc_request :: proc(req: ^Snapshot_IPC_Request, allocator := context.allocator) {
	delete(req.snapshots_dir, allocator)
	delete(req.snapshot_name, allocator)
	delete(req.source, allocator)
	delete(req.image, allocator)
	req^ = {}
}

destroy_snapshot_ipc_result :: proc(res: ^Snapshot_IPC_Result, allocator := context.allocator) {
	delete(res.err_msg, allocator)
	res^ = {}
}

exec_encode_snapshot_req_payload :: proc(buf: ^[dynamic]u8, req: Snapshot_IPC_Request) -> bool {
	if len(req.snapshots_dir) == 0 || len(req.snapshot_name) == 0 ||
	   len(req.snapshots_dir) > 0xFFFF || len(req.snapshot_name) > 0xFFFF ||
	   len(req.source) > 0xFFFF || len(req.image) > 0xFFFF {
		return false
	}
	start_len := len(buf)
	fields := [4]string{req.snapshots_dir, req.snapshot_name, req.source, req.image}
	for f in fields {
		exec_append_u16le(buf, u16(len(f)))
		if len(f) > 0 {
			append(buf, ..transmute([]u8)f)
		}
	}
	if len(buf) - start_len > EXEC_MAX_PAYLOAD {
		resize(buf, start_len)
		return false
	}
	return true
}

exec_decode_snapshot_req_payload :: proc(payload: []u8, allocator := context.allocator) -> (req: Snapshot_IPC_Request, ok: bool) {
	pos := 0
	read_str := proc(src: []u8, pos: ^int, allocator: mem.Allocator) -> (string, bool) {
		n, nok := exec_read_u16le(src, pos)
		if !nok || pos^ + int(n) > len(src) {
			return "", false
		}
		s := strings.clone(string(src[pos^ : pos^ + int(n)]), allocator) if n > 0 else ""
		pos^ += int(n)
		return s, true
	}
	ok1, ok2, ok3, ok4: bool
	req.snapshots_dir, ok1 = read_str(payload, &pos, allocator)
	req.snapshot_name, ok2 = read_str(payload, &pos, allocator)
	req.source, ok3 = read_str(payload, &pos, allocator)
	req.image, ok4 = read_str(payload, &pos, allocator)
	if !ok1 || !ok2 || !ok3 || !ok4 || len(req.snapshots_dir) == 0 || len(req.snapshot_name) == 0 {
		destroy_snapshot_ipc_request(&req, allocator)
		return {}, false
	}
	return req, true
}

exec_encode_snapshot_res_payload :: proc(buf: ^[dynamic]u8, res: Snapshot_IPC_Result) -> bool {
	if len(res.err_msg) > 0xFFFF {
		return false
	}
	append(buf, u8(1) if res.ok else u8(0))
	b8: [8]u8
	endian.put_u64(b8[:], .Little, res.nonzero_pages)
	append(buf, ..b8[:])
	endian.put_u64(b8[:], .Little, res.disk_bytes)
	append(buf, ..b8[:])
	exec_append_u16le(buf, u16(len(res.err_msg)))
	if len(res.err_msg) > 0 {
		append(buf, ..transmute([]u8)res.err_msg)
	}
	return true
}

exec_decode_snapshot_res_payload :: proc(payload: []u8, allocator := context.allocator) -> (res: Snapshot_IPC_Result, ok: bool) {
	if len(payload) < 19 {
		return {}, false
	}
	res.ok = payload[0] != 0
	res.nonzero_pages, _ = endian.get_u64(payload[1:9], .Little)
	res.disk_bytes, _ = endian.get_u64(payload[9:17], .Little)
	pos := 17
	elen, eok := exec_read_u16le(payload, &pos)
	if !eok || pos + int(elen) > len(payload) {
		return {}, false
	}
	if elen > 0 {
		res.err_msg = strings.clone(string(payload[pos : pos + int(elen)]), allocator)
	}
	return res, true
}
