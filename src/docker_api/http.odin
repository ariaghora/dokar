package docker_api

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

DOCKER_API_VERSION     :: "1.44"
DOCKER_MIN_API_VERSION :: "1.24"
DOCKER_MAX_API_VERSION :: "1.50"
HTTP_MAX_HEADER_BYTES  :: 64 * 1024
HTTP_MAX_BODY_BYTES    :: 4 * 1024 * 1024
HTTP_MAX_CHUNK_META_BYTES :: 16 * 1024

HTTP_Parse_Status :: enum {
	Need_More,
	Ready,
	Bad_Request,
}

Header_KV :: struct {
	name:  string,
	value: string,
}

Query_KV :: struct {
	key:   string,
	value: string,
}

HTTP_Request :: struct {
	method:         string,
	raw_target:     string,
	path:           string, // normalized path with optional /v1.XX prefix stripped
	version_prefix: string, // e.g. "v1.44" when present
	query:          string,
	proto:          string,
	headers:        []Header_KV,
	content_length: int,
	keep_alive:     bool,
	body:           []u8,
}

destroy_http_request :: proc(req: ^HTTP_Request, allocator := context.allocator) {
	delete(req.method, allocator)
	delete(req.raw_target, allocator)
	delete(req.path, allocator)
	delete(req.version_prefix, allocator)
	delete(req.query, allocator)
	delete(req.proto, allocator)
	for h in req.headers {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	delete(req.headers, allocator)
	delete(req.body, allocator)
	req^ = {}
}

destroy_query_params :: proc(params: []Query_KV, allocator := context.allocator) {
	for p in params {
		delete(p.key, allocator)
		delete(p.value, allocator)
	}
	delete(params, allocator)
}

// Strips an optional Docker Engine API version prefix (/v1.24 .. /v1.50) from a request path.
// Examples:
//   "/v1.44/containers/json" -> ("/containers/json", "v1.44")
//   "/v1.44/_ping"           -> ("/_ping", "v1.44")
//   "/_ping"                 -> ("/_ping", "")
strip_api_version_prefix :: proc(path: string) -> (stripped: string, ver: string) {
	if len(path) < 6 || path[0] != '/' || path[1] != 'v' {
		return path, ""
	}
	rest := path[2:]
	slash := strings.index_byte(rest, '/')
	seg := rest if slash < 0 else rest[:slash]
	if !strings.has_prefix(seg, "1.") {
		return path, ""
	}
	minor_str := seg[2:]
	if len(minor_str) == 0 || len(minor_str) > 3 {
		return path, ""
	}
	for i in 0 ..< len(minor_str) {
		if minor_str[i] < '0' || minor_str[i] > '9' {
			return path, ""
		}
	}
	minor, ok := strconv.parse_int(minor_str)
	if !ok || minor < 24 || minor > 50 {
		return path, ""
	}
	ver_str := path[1 : 2 + len(seg)]
	if slash < 0 {
		return "/", ver_str
	}
	return rest[slash:], ver_str
}

@(private)
hex_nibble :: proc(ch: u8) -> (u8, bool) {
	switch ch {
	case '0'..='9':
		return ch - '0', true
	case 'a'..='f':
		return ch - 'a' + 10, true
	case 'A'..='F':
		return ch - 'A' + 10, true
	}
	return 0, false
}

url_decode :: proc(raw: string, plus_as_space := true, allocator := context.allocator) -> string {
	sb := strings.builder_make_len_cap(0, len(raw), allocator)
	i := 0
	for i < len(raw) {
		ch := raw[i]
		if ch == '%' && i + 2 < len(raw) {
			hi, hok := hex_nibble(raw[i + 1])
			lo, lok := hex_nibble(raw[i + 2])
			if hok && lok {
				strings.write_byte(&sb, (hi << 4) | lo)
				i += 3
				continue
			}
		} else if ch == '+' && plus_as_space {
			strings.write_byte(&sb, ' ')
			i += 1
			continue
		}
		strings.write_byte(&sb, ch)
		i += 1
	}
	return strings.to_string(sb)
}

parse_query_params :: proc(query: string, allocator := context.allocator) -> []Query_KV {
	if len(query) == 0 {
		return nil
	}
	out := make([dynamic]Query_KV, 0, 4, allocator)
	rem := query
	for {
		amp := strings.index_byte(rem, '&')
		pair := rem if amp < 0 else rem[:amp]
		if len(pair) > 0 {
			eq := strings.index_byte(pair, '=')
			if eq >= 0 {
				k := url_decode(pair[:eq], true, allocator)
				v := url_decode(pair[eq + 1:], true, allocator)
				append(&out, Query_KV{key = k, value = v})
			} else {
				k := url_decode(pair, true, allocator)
				append(&out, Query_KV{key = k, value = strings.clone("", allocator)})
			}
		}
		if amp < 0 {
			break
		}
		rem = rem[amp + 1:]
	}
	return out[:]
}

query_get :: proc(params: []Query_KV, key: string) -> (val: string, found: bool) {
	for p in params {
		if p.key == key {
			return p.value, true
		}
	}
	return "", false
}

query_bool :: proc(params: []Query_KV, key: string) -> bool {
	v, ok := query_get(params, key)
	if !ok {
		return false
	}
	return v == "1" || strings.equal_fold(v, "true") || strings.equal_fold(v, "yes")
}

@(private)
find_crlfcrlf :: proc(data: []u8) -> int {
	if len(data) < 4 {
		return -1
	}
	for i := 0; i + 3 < len(data); i += 1 {
		if data[i] == '\r' && data[i + 1] == '\n' && data[i + 2] == '\r' && data[i + 3] == '\n' {
			return i
		}
	}
	return -1
}

@(private)
find_crlf :: proc(data: []u8) -> int {
	if len(data) < 2 {
		return -1
	}
	for i := 0; i + 1 < len(data); i += 1 {
		if data[i] == '\r' && data[i + 1] == '\n' {
			return i
		}
	}
	return -1
}

@(private)
parse_strict_decimal_int :: proc(s: string, max_val: int) -> (val: int, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	acc: u64 = 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		acc = acc * 10 + u64(ch - '0')
		if acc > u64(max_val) {
			return 0, false
		}
	}
	return int(acc), true
}

@(private)
parse_strict_hex_u64 :: proc(s: string, max_val: u64) -> (val: u64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	acc: u64 = 0
	for i in 0 ..< len(s) {
		nib, nok := hex_nibble(s[i])
		if !nok {
			return 0, false
		}
		if acc > (max_val - u64(nib)) / 16 {
			return 0, false
		}
		acc = (acc << 4) | u64(nib)
	}
	return acc, true
}

@(private)
parse_chunked_body :: proc(
	src: []u8,
	allocator: mem.Allocator,
) -> (body: []u8, consumed: int, status: HTTP_Parse_Status) {
	out := make([dynamic]u8, 0, 256, allocator)
	pos := 0
	meta_bytes := 0
	for {
		nl := find_crlf(src[pos:])
		if nl < 0 {
			if meta_bytes + (len(src) - pos) > HTTP_MAX_CHUNK_META_BYTES {
				delete(out)
				return nil, 0, .Bad_Request
			}
			delete(out)
			return nil, 0, .Need_More
		}
		if meta_bytes + nl + 2 > HTTP_MAX_CHUNK_META_BYTES {
			delete(out)
			return nil, 0, .Bad_Request
		}
		meta_bytes += nl + 2
		size_line := strings.trim_space(string(src[pos : pos + nl]))
		if semi := strings.index_byte(size_line, ';'); semi >= 0 {
			size_line = strings.trim_space(size_line[:semi])
		}
		chunk_sz, ok := parse_strict_hex_u64(size_line, HTTP_MAX_BODY_BYTES)
		if !ok {
			delete(out)
			return nil, 0, .Bad_Request
		}
		pos += nl + 2
		if chunk_sz == 0 {
			for {
				tnl := find_crlf(src[pos:])
				if tnl < 0 {
					if meta_bytes + (len(src) - pos) > HTTP_MAX_CHUNK_META_BYTES {
						delete(out)
						return nil, 0, .Bad_Request
					}
					delete(out)
					return nil, 0, .Need_More
				}
				if meta_bytes + tnl + 2 > HTTP_MAX_CHUNK_META_BYTES {
					delete(out)
					return nil, 0, .Bad_Request
				}
				meta_bytes += tnl + 2
				pos += tnl + 2
				if tnl == 0 {
					return out[:], pos, .Ready
				}
			}
		}
		if len(out) + int(chunk_sz) > HTTP_MAX_BODY_BYTES {
			delete(out)
			return nil, 0, .Bad_Request
		}
		if pos + int(chunk_sz) + 2 > len(src) {
			delete(out)
			return nil, 0, .Need_More
		}
		append(&out, ..src[pos : pos + int(chunk_sz)])
		pos += int(chunk_sz)
		if src[pos] != '\r' || src[pos + 1] != '\n' {
			delete(out)
			return nil, 0, .Bad_Request
		}
		if meta_bytes + 2 > HTTP_MAX_CHUNK_META_BYTES {
			delete(out)
			return nil, 0, .Bad_Request
		}
		meta_bytes += 2
		pos += 2
	}
}

// Parses one HTTP/1.x request from `buf`. Returns `.Need_More` if incomplete.
parse_http_request :: proc(
	buf: []u8,
	allocator := context.allocator,
) -> (req: HTTP_Request, consumed: int, status: HTTP_Parse_Status) {
	hdr_end := find_crlfcrlf(buf)
	if hdr_end < 0 {
		if len(buf) > HTTP_MAX_HEADER_BYTES {
			return {}, 0, .Bad_Request
		}
		return {}, 0, .Need_More
	}
	if hdr_end > HTTP_MAX_HEADER_BYTES {
		return {}, 0, .Bad_Request
	}

	hdr_str := string(buf[:hdr_end])
	first_crlf := strings.index(hdr_str, "\r\n")
	req_line := hdr_str if first_crlf < 0 else hdr_str[:first_crlf]

	sp1 := strings.index_byte(req_line, ' ')
	if sp1 <= 0 {
		return {}, 0, .Bad_Request
	}
	method := req_line[:sp1]
	rest := req_line[sp1 + 1:]
	sp2 := strings.index_byte(rest, ' ')
	if sp2 <= 0 {
		return {}, 0, .Bad_Request
	}
	raw_target := rest[:sp2]
	proto := rest[sp2 + 1:]
	if !strings.has_prefix(proto, "HTTP/1.") {
		return {}, 0, .Bad_Request
	}

	raw_path := raw_target
	raw_query := ""
	if q := strings.index_byte(raw_target, '?'); q >= 0 {
		raw_path = raw_target[:q]
		raw_query = raw_target[q + 1:]
	}
	if strings.has_prefix(raw_path, "http://") {
		after_scheme := raw_path[len("http://"):]
		if slash := strings.index_byte(after_scheme, '/'); slash >= 0 {
			raw_path = after_scheme[slash:]
		} else {
			raw_path = "/"
		}
	}
	if len(raw_path) == 0 || raw_path[0] != '/' {
		return {}, 0, .Bad_Request
	}

	headers := make([dynamic]Header_KV, 0, 8, allocator)
	content_length := 0
	has_content_length := false
	is_chunked := false
	has_transfer_encoding := false
	conn_hdr := ""

	if first_crlf >= 0 {
		hrem := hdr_str[first_crlf + 2:]
		for len(hrem) > 0 {
			nl := strings.index(hrem, "\r\n")
			line := hrem if nl < 0 else hrem[:nl]
			if len(line) > 0 {
				colon := strings.index_byte(line, ':')
				if colon <= 0 {
					for h in headers {
						delete(h.name, allocator)
						delete(h.value, allocator)
					}
					delete(headers)
					return {}, 0, .Bad_Request
				}
				raw_hname := line[:colon]
				if strings.index_any(raw_hname, " \t") >= 0 {
					for h in headers {
						delete(h.name, allocator)
						delete(h.value, allocator)
					}
					delete(headers)
					return {}, 0, .Bad_Request
				}
				hname := raw_hname
				hval := strings.trim_space(line[colon + 1:])
				append(&headers, Header_KV{
					name  = strings.clone(hname, allocator),
					value = strings.clone(hval, allocator),
				})
				if strings.equal_fold(hname, "Content-Length") {
					cl, ok := parse_strict_decimal_int(hval, HTTP_MAX_BODY_BYTES)
					if !ok || (has_content_length && cl != content_length) {
						for h in headers {
							delete(h.name, allocator)
							delete(h.value, allocator)
						}
						delete(headers)
						return {}, 0, .Bad_Request
					}
					has_content_length = true
					content_length = cl
				} else if strings.equal_fold(hname, "Transfer-Encoding") {
					if has_transfer_encoding || !strings.equal_fold(hval, "chunked") {
						for h in headers {
							delete(h.name, allocator)
							delete(h.value, allocator)
						}
						delete(headers)
						return {}, 0, .Bad_Request
					}
					has_transfer_encoding = true
					is_chunked = true
				} else if strings.equal_fold(hname, "Connection") {
					conn_hdr = hval
				}
			}
			if nl < 0 {
				break
			}
			hrem = hrem[nl + 2:]
		}
	}

	if has_content_length && has_transfer_encoding {
		for h in headers {
			delete(h.name, allocator)
			delete(h.value, allocator)
		}
		delete(headers)
		return {}, 0, .Bad_Request
	}

	body_start := hdr_end + 4
	body: []u8
	total_consumed := body_start

	if is_chunked {
		cb, ccons, cst := parse_chunked_body(buf[body_start:], allocator)
		if cst != .Ready {
			for h in headers {
				delete(h.name, allocator)
				delete(h.value, allocator)
			}
			delete(headers)
			return {}, 0, cst
		}
		body = cb
		total_consumed = body_start + ccons
	} else if content_length > 0 {
		if body_start + content_length > len(buf) {
			for h in headers {
				delete(h.name, allocator)
				delete(h.value, allocator)
			}
			delete(headers)
			return {}, 0, .Need_More
		}
		body = make([]u8, content_length, allocator)
		copy(body, buf[body_start : body_start + content_length])
		total_consumed = body_start + content_length
	}

	keep_alive := proto == "HTTP/1.1"
	if len(conn_hdr) > 0 {
		low := strings.to_lower(conn_hdr, allocator)
		if strings.contains(low, "close") {
			keep_alive = false
		} else if strings.contains(low, "keep-alive") {
			keep_alive = true
		}
		delete(low, allocator)
	}

	stripped, ver := strip_api_version_prefix(raw_path)
	decoded_path := url_decode(stripped, false, allocator)

	req = HTTP_Request{
		method         = strings.clone(method, allocator),
		raw_target     = strings.clone(raw_target, allocator),
		path           = decoded_path,
		version_prefix = strings.clone(ver, allocator),
		query          = strings.clone(raw_query, allocator),
		proto          = strings.clone(proto, allocator),
		headers        = headers[:],
		content_length = len(body),
		keep_alive     = keep_alive,
		body           = body,
	}
	return req, total_consumed, .Ready
}

http_status_text :: proc(code: int) -> string {
	switch code {
	case 200: return "OK"
	case 400: return "Bad Request"
	case 403: return "Forbidden"
	case 404: return "Not Found"
	case 405: return "Method Not Allowed"
	case 500: return "Internal Server Error"
	case 501: return "Not Implemented"
	}
	return "OK"
}

build_http_response :: proc(
	status_code: int,
	content_type: string,
	body: []u8,
	is_head: bool,
	keep_alive: bool,
	extra_headers: []Header_KV = nil,
	allocator := context.allocator,
) -> []u8 {
	sb := strings.builder_make_len_cap(0, 256 + (0 if is_head else len(body)), allocator)
	fmt.sbprintf(&sb, "HTTP/1.1 %d %s\r\n", status_code, http_status_text(status_code))
	strings.write_string(&sb, "Api-Version: " + DOCKER_API_VERSION + "\r\n")
	strings.write_string(&sb, "Docker-Experimental: false\r\n")
	strings.write_string(&sb, "Ostype: linux\r\n")
	strings.write_string(&sb, "Server: dokar\r\n")
	if len(content_type) > 0 {
		fmt.sbprintf(&sb, "Content-Type: %s\r\n", content_type)
	}
	for h in extra_headers {
		fmt.sbprintf(&sb, "%s: %s\r\n", h.name, h.value)
	}
	fmt.sbprintf(&sb, "Content-Length: %d\r\n", len(body))
	if keep_alive {
		strings.write_string(&sb, "Connection: keep-alive\r\n")
	} else {
		strings.write_string(&sb, "Connection: close\r\n")
	}
	strings.write_string(&sb, "\r\n")
	if !is_head && len(body) > 0 {
		strings.write_bytes(&sb, body)
	}
	return sb.buf[:]
}

build_chunked_headers :: proc(
	status_code: int,
	content_type: string,
	keep_alive: bool,
	allocator := context.allocator,
) -> []u8 {
	sb := strings.builder_make_len_cap(0, 256, allocator)
	fmt.sbprintf(&sb, "HTTP/1.1 %d %s\r\n", status_code, http_status_text(status_code))
	strings.write_string(&sb, "Api-Version: " + DOCKER_API_VERSION + "\r\n")
	strings.write_string(&sb, "Docker-Experimental: false\r\n")
	strings.write_string(&sb, "Ostype: linux\r\n")
	strings.write_string(&sb, "Server: dokar\r\n")
	if len(content_type) > 0 {
		fmt.sbprintf(&sb, "Content-Type: %s\r\n", content_type)
	}
	strings.write_string(&sb, "Transfer-Encoding: chunked\r\n")
	if keep_alive {
		strings.write_string(&sb, "Connection: keep-alive\r\n")
	} else {
		strings.write_string(&sb, "Connection: close\r\n")
	}
	strings.write_string(&sb, "\r\n")
	return sb.buf[:]
}

build_chunk_frame :: proc(payload: []u8, allocator := context.allocator) -> []u8 {
	sb := strings.builder_make_len_cap(0, len(payload) + 16, allocator)
	fmt.sbprintf(&sb, "%x\r\n", len(payload))
	if len(payload) > 0 {
		strings.write_bytes(&sb, payload)
	}
	strings.write_string(&sb, "\r\n")
	return sb.buf[:]
}
