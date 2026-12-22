package oci

import "base:runtime"
import "core:c"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

// Native Apple macOS SDK libcurl — zero Homebrew or third-party dependencies.
foreign import libcurl "system:curl"

@(private)
CURLcode :: distinct c.int
@(private)
CURLoption :: distinct c.int
@(private)
CURLINFO :: distinct c.int

@(private)
CURLE_OK :: CURLcode(0)
@(private)
CURL_GLOBAL_DEFAULT :: c.long(3)

// Verified against macOS SDK <curl/curl.h> (libcurl 8.7.1).
@(private)
CURLOPTTYPE_LONG          :: 0
@(private)
CURLOPTTYPE_OBJECTPOINT   :: 10000
@(private)
CURLOPTTYPE_FUNCTIONPOINT :: 20000
@(private)
CURLOPTTYPE_OFF_T         :: 30000

@(private)
CURL_READFUNC_ABORT       :: c.size_t(0x10000000)

@(private)
CURLOPT_WRITEDATA      :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 1)
@(private)
CURLOPT_URL            :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 2)
@(private)
CURLOPT_READDATA       :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 9)
@(private)
CURLOPT_WRITEFUNCTION  :: CURLoption(CURLOPTTYPE_FUNCTIONPOINT + 11)
@(private)
CURLOPT_READFUNCTION   :: CURLoption(CURLOPTTYPE_FUNCTIONPOINT + 12)
@(private)
CURLOPT_TIMEOUT        :: CURLoption(CURLOPTTYPE_LONG + 13)
@(private)
CURLOPT_POSTFIELDS     :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 15)
@(private)
CURLOPT_USERAGENT      :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 18)
@(private)
CURLOPT_HTTPHEADER     :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 23)
@(private)
CURLOPT_HEADERDATA     :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 29)
@(private)
CURLOPT_CUSTOMREQUEST  :: CURLoption(CURLOPTTYPE_OBJECTPOINT + 36)
@(private)
CURLOPT_NOPROGRESS     :: CURLoption(CURLOPTTYPE_LONG + 43)
@(private)
CURLOPT_NOBODY         :: CURLoption(CURLOPTTYPE_LONG + 44)
@(private)
CURLOPT_UPLOAD         :: CURLoption(CURLOPTTYPE_LONG + 46)
@(private)
CURLOPT_POST           :: CURLoption(CURLOPTTYPE_LONG + 47)
@(private)
CURLOPT_FOLLOWLOCATION :: CURLoption(CURLOPTTYPE_LONG + 52)
@(private)
CURLOPT_CONNECTTIMEOUT :: CURLoption(CURLOPTTYPE_LONG + 78)
@(private)
CURLOPT_HEADERFUNCTION :: CURLoption(CURLOPTTYPE_FUNCTIONPOINT + 79)
@(private)
CURLOPT_NOSIGNAL       :: CURLoption(CURLOPTTYPE_LONG + 99)
@(private)
CURLOPT_INFILESIZE_LARGE    :: CURLoption(CURLOPTTYPE_OFF_T + 115)
@(private)
CURLOPT_POSTFIELDSIZE_LARGE :: CURLoption(CURLOPTTYPE_OFF_T + 120)

@(private)
CURLINFO_LONG          :: 0x200000
@(private)
CURLINFO_RESPONSE_CODE :: CURLINFO(CURLINFO_LONG + 2)

@(default_calling_convention = "c")
foreign libcurl {
	curl_global_init   :: proc(flags: c.long) -> CURLcode ---
	curl_easy_init     :: proc() -> rawptr ---
	curl_easy_reset    :: proc(handle: rawptr) ---
	curl_easy_cleanup  :: proc(handle: rawptr) ---
	curl_easy_setopt   :: proc(handle: rawptr, option: CURLoption, #c_vararg args: ..any) -> CURLcode ---
	curl_easy_perform  :: proc(handle: rawptr) -> CURLcode ---
	curl_easy_getinfo  :: proc(handle: rawptr, info: CURLINFO, #c_vararg args: ..any) -> CURLcode ---
	curl_slist_append  :: proc(list: rawptr, str: cstring) -> rawptr ---
	curl_slist_free_all :: proc(list: rawptr) ---
}

@(private)
curl_init_once: sync.Once

@(private)
ensure_curl_global_init :: proc() {
	sync.once_do(&curl_init_once, proc() {
		_ = curl_global_init(CURL_GLOBAL_DEFAULT)
	})
}

HTTP_Error :: enum {
	None,
	Init_Failed,
	Invalid_URL,
	Connection_Failed,
	Too_Many_Redirects,
	File_Open_Failed,
	File_Write_Failed,
	Transfer_Failed,
}

HTTP_Header :: struct {
	name:  string,
	value: string,
}

HTTP_Progress_Proc :: #type proc(user_data: rawptr, downloaded: u64, total: u64)

HTTP_Request :: struct {
	method:            string,
	url:               string,
	headers:           []HTTP_Header,
	body:              []u8,
	upload_file_path:  string,
	upload_size:       u64,
	timeout_seconds:   i64,
	max_redirects:     int,
	progress_cb:       HTTP_Progress_Proc,
	progress_userdata: rawptr,
	expected_size:     u64,
	cancel_flag:       ^bool,
}

HTTP_Response :: struct {
	status_code: int,
	headers:     [dynamic]HTTP_Header,
	body:        [dynamic]u8,
	final_url:   string,
}

HTTP_Download_Result :: struct {
	status_code:   int,
	headers:       [dynamic]HTTP_Header,
	bytes_written: u64,
	sha256_hex:    string,
	final_url:     string,
}

HTTP_Request_Proc :: #type proc(
	user_data: rawptr,
	req: HTTP_Request,
	allocator := context.allocator,
) -> (
	resp: HTTP_Response,
	err: HTTP_Error,
)

HTTP_Download_Proc :: #type proc(
	user_data: rawptr,
	req: HTTP_Request,
	dest_path: string,
	allocator := context.allocator,
) -> (
	res: HTTP_Download_Result,
	err: HTTP_Error,
)

HTTP_Client :: struct {
	user_data:        rawptr,
	request:          HTTP_Request_Proc,
	download_to_file: HTTP_Download_Proc,
}

http_response_destroy :: proc(resp: ^HTTP_Response, allocator := context.allocator) {
	for h in resp.headers {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	delete(resp.headers)
	delete(resp.body)
	delete(resp.final_url, allocator)
	resp^ = {}
}

http_download_result_destroy :: proc(res: ^HTTP_Download_Result, allocator := context.allocator) {
	for h in res.headers {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	delete(res.headers)
	delete(res.sha256_hex, allocator)
	delete(res.final_url, allocator)
	res^ = {}
}

http_header_get :: proc(headers: []HTTP_Header, name: string) -> (value: string, found: bool) {
	for h in headers {
		if strings.equal_fold(h.name, name) {
			return h.value, true
		}
	}
	return "", false
}

// =============================================================================
// URL Origin Parsing & Redirect Resolution (RFC 6454 Cross-Origin Detection)
// =============================================================================

@(private)
URL_Origin :: struct {
	scheme:    string, // lowercase "http" or "https"
	authority: string, // raw authority as in URL (host[:port])
	host:      string, // lowercase host
	port:      u16,    // effective port (80 for http, 443 for https if omitted)
}

@(private)
parse_url_origin :: proc(url: string, allocator := context.allocator) -> (origin: URL_Origin, ok: bool) {
	sep := strings.index(url, "://")
	if sep <= 0 {
		return {}, false
	}
	scheme_raw := url[:sep]
	rest := url[sep + 3:]
	if len(rest) == 0 {
		return {}, false
	}

	slash := strings.index_any(rest, "/?#")
	authority := rest[:slash] if slash >= 0 else rest
	if len(authority) == 0 {
		return {}, false
	}

	// Strip optional userinfo@
	hostport := authority
	if at := strings.last_index_byte(authority, '@'); at >= 0 {
		hostport = authority[at + 1:]
	}

	scheme := strings.to_lower(scheme_raw, allocator)
	default_port := u16(80)
	if scheme == "https" {
		default_port = 443
	} else if scheme != "http" {
		delete(scheme, allocator)
		return {}, false
	}

	host_slice := hostport
	port := default_port
	if len(hostport) > 0 && hostport[0] == '[' {
		close_idx := strings.index_byte(hostport, ']')
		if close_idx < 0 {
			delete(scheme, allocator)
			return {}, false
		}
		host_slice = hostport[:close_idx + 1]
		if close_idx + 1 < len(hostport) && hostport[close_idx + 1] == ':' {
			p, pok := strconv.parse_u64_of_base(hostport[close_idx + 2:], 10)
			if !pok || p == 0 || p > 65535 {
				delete(scheme, allocator)
				return {}, false
			}
			port = u16(p)
		}
	} else if colon := strings.last_index_byte(hostport, ':'); colon >= 0 {
		host_slice = hostport[:colon]
		p, pok := strconv.parse_u64_of_base(hostport[colon + 1:], 10)
		if !pok || p == 0 || p > 65535 {
			delete(scheme, allocator)
			return {}, false
		}
		port = u16(p)
	}

	return URL_Origin{
		scheme    = scheme,
		authority = strings.clone(authority, allocator),
		host      = strings.to_lower(host_slice, allocator),
		port      = port,
	}, true
}

@(private)
url_origin_destroy :: proc(o: ^URL_Origin, allocator := context.allocator) {
	delete(o.scheme, allocator)
	delete(o.authority, allocator)
	delete(o.host, allocator)
	o^ = {}
}

@(private)
origins_equal :: proc(a, b: URL_Origin) -> bool {
	return a.scheme == b.scheme && a.host == b.host && a.port == b.port
}

@(private)
resolve_redirect_url :: proc(base_url, location: string, allocator := context.allocator) -> (resolved: string, ok: bool) {
	loc := strings.trim_space(location)
	if len(loc) == 0 {
		return "", false
	}
	if strings.has_prefix(loc, "http://") || strings.has_prefix(loc, "https://") {
		return strings.clone(loc, allocator), true
	}

	base_origin, ook := parse_url_origin(base_url, allocator)
	if !ook {
		return "", false
	}
	defer url_origin_destroy(&base_origin, allocator)

	if strings.has_prefix(loc, "//") {
		return fmt.aprintf("%s:%s", base_origin.scheme, loc, allocator = allocator), true
	}
	if strings.has_prefix(loc, "/") {
		return fmt.aprintf("%s://%s%s", base_origin.scheme, base_origin.authority, loc, allocator = allocator), true
	}

	// Relative path against base directory.
	sep := strings.index(base_url, "://")
	after_auth := base_url[sep + 3:]
	path_start := strings.index_byte(after_auth, '/')
	if path_start < 0 {
		return fmt.aprintf("%s://%s/%s", base_origin.scheme, base_origin.authority, loc, allocator = allocator), true
	}
	base_path := after_auth[path_start:]
	if q := strings.index_byte(base_path, '?'); q >= 0 {
		base_path = base_path[:q]
	}
	last_slash := strings.last_index_byte(base_path, '/')
	dir := base_path[:last_slash + 1] if last_slash >= 0 else "/"
	return fmt.aprintf("%s://%s%s%s", base_origin.scheme, base_origin.authority, dir, loc, allocator = allocator), true
}

@(private)
is_redirect_status :: proc(code: int) -> bool {
	return code == 301 || code == 302 || code == 303 || code == 307 || code == 308
}

// =============================================================================
// libcurl Callbacks & Single-Hop Execution
// =============================================================================

@(private)
Header_Capture :: struct {
	ctx:            runtime.Context,
	allocator:      mem.Allocator,
	headers:        ^[dynamic]HTTP_Header,
	status_code:    int,
	content_length: u64,
}

@(private)
clear_captured_headers :: proc(headers: ^[dynamic]HTTP_Header, allocator: mem.Allocator) {
	for h in headers^ {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	clear(headers)
}

@(private)
curl_header_cb :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := size * nmemb
	if total == 0 || userdata == nil || ptr == nil {
		return total
	}
	cap := (^Header_Capture)(userdata)
	context = cap.ctx

	line := string(([^]u8)(ptr)[:int(total)])
	trimmed := strings.trim_right(line, "\r\n")
	if len(trimmed) == 0 {
		return total
	}

	// Status line, e.g. "HTTP/1.1 200 OK" or "HTTP/2 302"
	if strings.has_prefix(trimmed, "HTTP/") {
		// Reset headers from any prior interim response (e.g. 100 Continue).
		clear_captured_headers(cap.headers, cap.allocator)
		cap.content_length = 0
		sp := strings.index_byte(trimmed, ' ')
		if sp > 0 && sp + 1 < len(trimmed) {
			rest := strings.trim_left(trimmed[sp + 1:], " ")
			sp2 := strings.index_byte(rest, ' ')
			code_str := rest[:sp2] if sp2 > 0 else rest
			if code, ok := strconv.parse_int(code_str, 10); ok {
				cap.status_code = code
			}
		}
		return total
	}

	colon := strings.index_byte(trimmed, ':')
	if colon > 0 {
		k := strings.trim_space(trimmed[:colon])
		v := strings.trim_space(trimmed[colon + 1:])
		if strings.equal_fold(k, "Content-Length") {
			if cl, cl_ok := strconv.parse_u64(v, 10); cl_ok {
				cap.content_length = cl
			}
		}
		append(cap.headers, HTTP_Header{
			name  = strings.clone(k, cap.allocator),
			value = strings.clone(v, cap.allocator),
		})
	}
	return total
}

@(private)
Memory_Write_State :: struct {
	ctx:       runtime.Context,
	body:      ^[dynamic]u8,
	hdr_cap:   ^Header_Capture,
}

@(private)
curl_memory_write_cb :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := size * nmemb
	if total == 0 || userdata == nil || ptr == nil {
		return total
	}
	st := (^Memory_Write_State)(userdata)
	context = st.ctx

	// Discard redirect bodies so they aren't mixed in.
	if st.hdr_cap != nil && is_redirect_status(st.hdr_cap.status_code) {
		return total
	}
	bytes := ([^]u8)(ptr)[:int(total)]
	append(st.body, ..bytes)
	return total
}

@(private)
Memory_Read_State :: struct {
	ctx:               runtime.Context,
	data:              []u8,
	offset:            int,
	cancelled:         bool,
	progress_cb:       HTTP_Progress_Proc,
	progress_userdata: rawptr,
	cancel_flag:       ^bool,
}

// Zero-allocation streaming read callback for in-memory PUT/PATCH/POST payloads.
@(private)
curl_mem_read_cb :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	max_bytes := int(size * nmemb)
	if max_bytes <= 0 || userdata == nil || ptr == nil {
		return 0
	}
	st := (^Memory_Read_State)(userdata)
	context = st.ctx

	if st.cancel_flag != nil && sync.atomic_load(st.cancel_flag) {
		st.cancelled = true
		return CURL_READFUNC_ABORT
	}

	rem := len(st.data) - st.offset
	if rem <= 0 {
		return 0
	}
	n := min(max_bytes, rem)
	mem.copy(ptr, raw_data(st.data[st.offset:]), n)
	st.offset += n
	if st.progress_cb != nil {
		st.progress_cb(st.progress_userdata, u64(st.offset), u64(len(st.data)))
	}
	return c.size_t(n)
}

@(private)
File_Read_State :: struct {
	ctx:               runtime.Context,
	file:              ^os.File,
	bytes_read:        u64,
	total_size:        u64,
	read_err:          bool,
	cancelled:         bool,
	progress_cb:       HTTP_Progress_Proc,
	progress_userdata: rawptr,
	cancel_flag:       ^bool,
}

// Zero-allocation streaming read callback for uploading blob files directly from disk.
@(private)
curl_file_read_cb :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	max_bytes := int(size * nmemb)
	if max_bytes <= 0 || userdata == nil || ptr == nil {
		return 0
	}
	st := (^File_Read_State)(userdata)
	context = st.ctx

	if st.cancel_flag != nil && sync.atomic_load(st.cancel_flag) {
		st.cancelled = true
		return CURL_READFUNC_ABORT
	}

	dst := ([^]u8)(ptr)[:max_bytes]
	n, rerr := os.read(st.file, dst)
	if n > 0 {
		st.bytes_read += u64(n)
		if st.progress_cb != nil {
			st.progress_cb(st.progress_userdata, st.bytes_read, st.total_size)
		}
		return c.size_t(n)
	}
	if rerr != nil && rerr != .EOF {
		st.read_err = true
		return CURL_READFUNC_ABORT
	}
	return 0
}

@(private)
File_Write_State :: struct {
	ctx:               runtime.Context,
	dest_path:         string,
	file:              ^os.File,
	file_opened:       bool,
	open_err:          bool,
	write_err:         bool,
	cancelled:         bool,
	bytes_written:     u64,
	hash_ctx:          hash.Context,
	hdr_cap:           ^Header_Capture,
	progress_cb:       HTTP_Progress_Proc,
	progress_userdata: rawptr,
	expected_size:     u64,
	cancel_flag:       ^bool,
}

@(private)
curl_file_write_cb :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := size * nmemb
	if total == 0 || userdata == nil || ptr == nil {
		return total
	}
	st := (^File_Write_State)(userdata)
	context = st.ctx

	if st.cancel_flag != nil && sync.atomic_load(st.cancel_flag) {
		st.cancelled = true
		return 0
	}

	// Only write and hash successful 2xx bodies! Discard 3xx redirect / 4xx / 5xx bodies.
	code := st.hdr_cap.status_code if st.hdr_cap != nil else 200
	if code < 200 || code >= 300 {
		return total
	}

	if !st.file_opened {
		f, err := os.open(st.dest_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC, os.Permissions_Default_File)
		if err != nil {
			st.open_err = true
			return 0
		}
		st.file = f
		st.file_opened = true
	}

	data := ([^]u8)(ptr)[:int(total)]
	written := 0
	for written < len(data) {
		n, werr := os.write(st.file, data[written:])
		if werr != nil || n <= 0 {
			st.write_err = true
			return 0
		}
		written += n
	}

	hash.update(&st.hash_ctx, data)
	st.bytes_written += u64(len(data))
	if st.progress_cb != nil {
		total := st.hdr_cap.content_length if (st.hdr_cap != nil && st.hdr_cap.content_length > 0) else st.expected_size
		st.progress_cb(st.progress_userdata, st.bytes_written, total)
	}
	return total
}

@(private)
build_curl_slist :: proc(headers: []HTTP_Header, strip_auth: bool, disable_expect: bool, allocator: mem.Allocator) -> rawptr {
	slist: rawptr = nil
	has_expect := false
	for h in headers {
		if strip_auth && strings.equal_fold(h.name, "Authorization") {
			continue
		}
		if strings.equal_fold(h.name, "Expect") {
			has_expect = true
		}
		line := fmt.aprintf("%s: %s", h.name, h.value, allocator = allocator)
		defer delete(line, allocator)
		cline := strings.clone_to_cstring(line, allocator)
		defer delete(cline, allocator)
		slist = curl_slist_append(slist, cline)
	}
	if disable_expect && !has_expect {
		slist = curl_slist_append(slist, cstring("Expect:"))
	}
	return slist
}

@(private)
curl_http_request :: proc(
	user_data: rawptr,
	req: HTTP_Request,
	allocator := context.allocator,
) -> (
	resp: HTTP_Response,
	err: HTTP_Error,
) {
	ensure_curl_global_init()

	if len(req.url) == 0 {
		return {}, .Invalid_URL
	}

	max_redirs := req.max_redirects
	if max_redirs == 0 {
		max_redirs = 10
	} else if max_redirs < 0 {
		max_redirs = 0
	}

	timeout := req.timeout_seconds
	if timeout <= 0 {
		timeout = 60
	}

	cur_url := strings.clone(req.url, allocator)
	defer delete(cur_url, allocator)

	strip_auth := false
	method := req.method if len(req.method) > 0 else "GET"

	sess := (^Curl_Worker_Session)(user_data)
	curl: rawptr = nil
	owns_handle := false
	if sess != nil {
		if sess.handle == nil {
			sess.handle = curl_easy_init()
		}
		curl = sess.handle
	} else {
		curl = curl_easy_init()
		owns_handle = true
	}
	if curl == nil {
		return {}, .Init_Failed
	}
	defer if owns_handle {
		curl_easy_cleanup(curl)
	}

	for hop := 0; hop <= max_redirs; hop += 1 {
		if req.cancel_flag != nil && sync.atomic_load(req.cancel_flag) {
			return {}, .Transfer_Failed
		}
		curl_easy_reset(curl)

		headers := make([dynamic]HTTP_Header, 0, 16, allocator)
		body := make([dynamic]u8, 0, 4096, allocator)

		hdr_cap := Header_Capture{
			ctx       = context,
			allocator = allocator,
			headers   = &headers,
		}
		write_st := Memory_Write_State{
			ctx     = context,
			body    = &body,
			hdr_cap = &hdr_cap,
		}

		has_upload_body := len(req.upload_file_path) > 0 || len(req.body) > 0
		is_write_method := method == "POST" || method == "PUT" || method == "PATCH"
		url_cstr := strings.clone_to_cstring(cur_url, allocator)
		slist := build_curl_slist(req.headers, strip_auth, is_write_method || has_upload_body, allocator)

		_ = curl_easy_setopt(curl, CURLOPT_URL, url_cstr)
		_ = curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, c.long(0))
		_ = curl_easy_setopt(curl, CURLOPT_NOSIGNAL, c.long(1))
		_ = curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, c.long(15))
		_ = curl_easy_setopt(curl, CURLOPT_TIMEOUT, c.long(timeout))
		_ = curl_easy_setopt(curl, CURLOPT_USERAGENT, cstring("dokar/0.2"))
		_ = curl_easy_setopt(curl, CURLOPT_NOPROGRESS, c.long(1))
		_ = curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, rawptr(curl_header_cb))
		_ = curl_easy_setopt(curl, CURLOPT_HEADERDATA, rawptr(&hdr_cap))
		_ = curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, rawptr(curl_memory_write_cb))
		_ = curl_easy_setopt(curl, CURLOPT_WRITEDATA, rawptr(&write_st))

		if slist != nil {
			_ = curl_easy_setopt(curl, CURLOPT_HTTPHEADER, slist)
		}

		method_cstr: cstring = nil
		mem_read_st: Memory_Read_State
		file_read_st: File_Read_State
		upload_file_opened := false

		if method == "HEAD" {
			_ = curl_easy_setopt(curl, CURLOPT_NOBODY, c.long(1))
		} else if len(req.upload_file_path) > 0 {
			uf, uerr := os.open(req.upload_file_path, os.O_RDONLY)
			if uerr != nil {
				if slist != nil do curl_slist_free_all(slist)
				delete(url_cstr, allocator)
				clear_captured_headers(&headers, allocator)
				delete(headers)
				delete(body)
				return {}, .File_Open_Failed
			}
			upload_file_opened = true
			up_sz := req.upload_size
			if up_sz == 0 {
				if fi, serr := os.stat(req.upload_file_path, allocator); serr == nil {
					if fi.size > 0 do up_sz = u64(fi.size)
					os.file_info_delete(fi, allocator)
				}
			}
			file_read_st = File_Read_State{
				ctx               = context,
				file              = uf,
				total_size        = up_sz,
				progress_cb       = req.progress_cb,
				progress_userdata = req.progress_userdata,
				cancel_flag       = req.cancel_flag,
			}
			_ = curl_easy_setopt(curl, CURLOPT_UPLOAD, c.long(1))
			_ = curl_easy_setopt(curl, CURLOPT_INFILESIZE_LARGE, c.int64_t(up_sz))
			_ = curl_easy_setopt(curl, CURLOPT_READFUNCTION, rawptr(curl_file_read_cb))
			_ = curl_easy_setopt(curl, CURLOPT_READDATA, rawptr(&file_read_st))
			if method != "PUT" {
				method_cstr = strings.clone_to_cstring(method, allocator)
				_ = curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method_cstr)
			}
		} else if len(req.body) > 0 {
			mem_read_st = Memory_Read_State{
				ctx               = context,
				data              = req.body,
				progress_cb       = req.progress_cb,
				progress_userdata = req.progress_userdata,
				cancel_flag       = req.cancel_flag,
			}
			_ = curl_easy_setopt(curl, CURLOPT_UPLOAD, c.long(1))
			_ = curl_easy_setopt(curl, CURLOPT_INFILESIZE_LARGE, c.int64_t(len(req.body)))
			_ = curl_easy_setopt(curl, CURLOPT_READFUNCTION, rawptr(curl_mem_read_cb))
			_ = curl_easy_setopt(curl, CURLOPT_READDATA, rawptr(&mem_read_st))
			if method != "PUT" {
				method_cstr = strings.clone_to_cstring(method, allocator)
				_ = curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method_cstr)
			}
		} else if method == "POST" {
			_ = curl_easy_setopt(curl, CURLOPT_POST, c.long(1))
			_ = curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, c.int64_t(0))
			_ = curl_easy_setopt(curl, CURLOPT_POSTFIELDS, cstring(""))
		} else if method == "PUT" || method == "PATCH" {
			mem_read_st = Memory_Read_State{ctx = context}
			_ = curl_easy_setopt(curl, CURLOPT_UPLOAD, c.long(1))
			_ = curl_easy_setopt(curl, CURLOPT_INFILESIZE_LARGE, c.int64_t(0))
			_ = curl_easy_setopt(curl, CURLOPT_READFUNCTION, rawptr(curl_mem_read_cb))
			_ = curl_easy_setopt(curl, CURLOPT_READDATA, rawptr(&mem_read_st))
			if method != "PUT" {
				method_cstr = strings.clone_to_cstring(method, allocator)
				_ = curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method_cstr)
			}
		} else if method != "GET" {
			method_cstr = strings.clone_to_cstring(method, allocator)
			_ = curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method_cstr)
		}

		rc := curl_easy_perform(curl)
		status_long: c.long = 0
		if rc == CURLE_OK {
			_ = curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status_long)
		}
		curl_easy_reset(curl)

		if upload_file_opened && file_read_st.file != nil {
			_ = os.close(file_read_st.file)
			file_read_st.file = nil
		}
		if method_cstr != nil {
			delete(method_cstr, allocator)
		}
		if slist != nil {
			curl_slist_free_all(slist)
		}
		delete(url_cstr, allocator)

		if file_read_st.cancelled || mem_read_st.cancelled || file_read_st.read_err || rc != CURLE_OK {
			clear_captured_headers(&headers, allocator)
			delete(headers)
			delete(body)
			return {}, .Transfer_Failed if (file_read_st.cancelled || mem_read_st.cancelled || file_read_st.read_err) else .Connection_Failed
		}

		status := int(status_long)
		if status == 0 {
			status = hdr_cap.status_code
		}

		if is_redirect_status(status) && hop < max_redirs {
			loc, has_loc := http_header_get(headers[:], "Location")
			if has_loc {
				next_url, rok := resolve_redirect_url(cur_url, loc, allocator)
				if !rok {
					clear_captured_headers(&headers, allocator)
					delete(headers)
					delete(body)
					return {}, .Invalid_URL
				}

				old_orig, ok1 := parse_url_origin(cur_url, allocator)
				new_orig, ok2 := parse_url_origin(next_url, allocator)
				if !ok1 || !ok2 || !origins_equal(old_orig, new_orig) {
					strip_auth = true
				}
				if ok1 do url_origin_destroy(&old_orig, allocator)
				if ok2 do url_origin_destroy(&new_orig, allocator)

				clear_captured_headers(&headers, allocator)
				delete(headers)
				delete(body)
				delete(cur_url, allocator)
				cur_url = next_url
				if status == 303 && method != "HEAD" {
					method = "GET"
				}
				continue
			}
		} else if is_redirect_status(status) && hop == max_redirs {
			clear_captured_headers(&headers, allocator)
			delete(headers)
			delete(body)
			return {}, .Too_Many_Redirects
		}

		return HTTP_Response{
			status_code = status,
			headers     = headers,
			body        = body,
			final_url   = strings.clone(cur_url, allocator),
		}, .None
	}

	return {}, .Too_Many_Redirects
}

@(private)
curl_http_download_to_file :: proc(
	user_data: rawptr,
	req: HTTP_Request,
	dest_path: string,
	allocator := context.allocator,
) -> (
	res: HTTP_Download_Result,
	err: HTTP_Error,
) {
	ensure_curl_global_init()

	if len(req.url) == 0 {
		return {}, .Invalid_URL
	}

	max_redirs := req.max_redirects
	if max_redirs == 0 {
		max_redirs = 10
	} else if max_redirs < 0 {
		max_redirs = 0
	}

	timeout := req.timeout_seconds
	if timeout <= 0 {
		timeout = 300
	}

	cur_url := strings.clone(req.url, allocator)
	defer delete(cur_url, allocator)

	strip_auth := false

	sess := (^Curl_Worker_Session)(user_data)
	curl: rawptr = nil
	owns_handle := false
	if sess != nil {
		if sess.handle == nil {
			sess.handle = curl_easy_init()
		}
		curl = sess.handle
	} else {
		curl = curl_easy_init()
		owns_handle = true
	}
	if curl == nil {
		return {}, .Init_Failed
	}
	defer if owns_handle {
		curl_easy_cleanup(curl)
	}

	for hop := 0; hop <= max_redirs; hop += 1 {
		if req.cancel_flag != nil && sync.atomic_load(req.cancel_flag) {
			return {}, .Transfer_Failed
		}
		curl_easy_reset(curl)

		headers := make([dynamic]HTTP_Header, 0, 16, allocator)
		hdr_cap := Header_Capture{
			ctx       = context,
			allocator = allocator,
			headers   = &headers,
		}

		file_st := File_Write_State{
			ctx               = context,
			dest_path         = dest_path,
			hdr_cap           = &hdr_cap,
			progress_cb       = req.progress_cb,
			progress_userdata = req.progress_userdata,
			expected_size     = req.expected_size,
			cancel_flag       = req.cancel_flag,
		}
		hash.init(&file_st.hash_ctx, .SHA256)

		url_cstr := strings.clone_to_cstring(cur_url, allocator)
		slist := build_curl_slist(req.headers, strip_auth, false, allocator)

		_ = curl_easy_setopt(curl, CURLOPT_URL, url_cstr)
		_ = curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, c.long(0))
		_ = curl_easy_setopt(curl, CURLOPT_NOSIGNAL, c.long(1))
		_ = curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, c.long(15))
		_ = curl_easy_setopt(curl, CURLOPT_TIMEOUT, c.long(timeout))
		_ = curl_easy_setopt(curl, CURLOPT_USERAGENT, cstring("dokar/0.2"))
		_ = curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, rawptr(curl_header_cb))
		_ = curl_easy_setopt(curl, CURLOPT_HEADERDATA, rawptr(&hdr_cap))
		_ = curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, rawptr(curl_file_write_cb))
		_ = curl_easy_setopt(curl, CURLOPT_WRITEDATA, rawptr(&file_st))

		if slist != nil {
			_ = curl_easy_setopt(curl, CURLOPT_HTTPHEADER, slist)
		}

		rc := curl_easy_perform(curl)
		status_long: c.long = 0
		if rc == CURLE_OK {
			_ = curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status_long)
		}
		curl_easy_reset(curl)

		if file_st.file_opened && file_st.file != nil {
			_ = os.close(file_st.file)
			file_st.file = nil
		}

		if slist != nil {
			curl_slist_free_all(slist)
		}
		delete(url_cstr, allocator)

		if file_st.open_err {
			clear_captured_headers(&headers, allocator)
			delete(headers)
			return {}, .File_Open_Failed
		}
		if file_st.write_err {
			_ = os.remove(dest_path)
			clear_captured_headers(&headers, allocator)
			delete(headers)
			return {}, .File_Write_Failed
		}
		if file_st.cancelled || rc != CURLE_OK {
			if file_st.file_opened {
				_ = os.remove(dest_path)
			}
			clear_captured_headers(&headers, allocator)
			delete(headers)
			return {}, .Transfer_Failed
		}

		status := int(status_long)
		if status == 0 {
			status = hdr_cap.status_code
		}

		if is_redirect_status(status) && hop < max_redirs {
			loc, has_loc := http_header_get(headers[:], "Location")
			if has_loc {
				next_url, rok := resolve_redirect_url(cur_url, loc, allocator)
				if !rok {
					clear_captured_headers(&headers, allocator)
					delete(headers)
					return {}, .Invalid_URL
				}

				old_orig, ok1 := parse_url_origin(cur_url, allocator)
				new_orig, ok2 := parse_url_origin(next_url, allocator)
				if !ok1 || !ok2 || !origins_equal(old_orig, new_orig) {
					strip_auth = true
				}
				if ok1 do url_origin_destroy(&old_orig, allocator)
				if ok2 do url_origin_destroy(&new_orig, allocator)

				clear_captured_headers(&headers, allocator)
				delete(headers)
				delete(cur_url, allocator)
				cur_url = next_url
				continue
			}
		} else if is_redirect_status(status) && hop == max_redirs {
			clear_captured_headers(&headers, allocator)
			delete(headers)
			return {}, .Too_Many_Redirects
		}

		sha_hex := ""
		if status >= 200 && status < 300 {
			// Handle 0-byte 200 OK blobs cleanly by creating the empty destination file.
			if !file_st.file_opened {
				f, ferr := os.open(dest_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC, os.Permissions_Default_File)
				if ferr != nil {
					clear_captured_headers(&headers, allocator)
					delete(headers)
					return {}, .File_Open_Failed
				}
				_ = os.close(f)
			}
			digest_raw: [32]u8
			hash.final(&file_st.hash_ctx, digest_raw[:])
			hex_buf := hex.encode(digest_raw[:], allocator)
			sha_hex = string(hex_buf)
		}

		return HTTP_Download_Result{
			status_code   = status,
			headers       = headers,
			bytes_written = file_st.bytes_written,
			sha256_hex    = sha_hex,
			final_url     = strings.clone(cur_url, allocator),
		}, .None
	}

	return {}, .Too_Many_Redirects
}

// Reusable per-worker libcurl easy handle preserving TLS/HTTP2 keep-alive connections
// across multiple requests/downloads on the same worker thread.
Curl_Worker_Session :: struct {
	handle: rawptr,
}

curl_worker_session_init :: proc() -> Curl_Worker_Session {
	ensure_curl_global_init()
	return Curl_Worker_Session{
		handle = curl_easy_init(),
	}
}

curl_worker_session_destroy :: proc(sess: ^Curl_Worker_Session) {
	if sess != nil && sess.handle != nil {
		curl_easy_cleanup(sess.handle)
		sess.handle = nil
	}
}

curl_worker_http_client :: proc(sess: ^Curl_Worker_Session) -> HTTP_Client {
	return HTTP_Client{
		user_data        = sess,
		request          = curl_http_request,
		download_to_file = curl_http_download_to_file,
	}
}

@(private)
is_default_curl_client :: proc(client: HTTP_Client) -> bool {
	return client.user_data == nil &&
		client.request == curl_http_request &&
		client.download_to_file == curl_http_download_to_file
}

default_http_client :: proc() -> HTTP_Client {
	return HTTP_Client{
		user_data        = nil,
		request          = curl_http_request,
		download_to_file = curl_http_download_to_file,
	}
}
