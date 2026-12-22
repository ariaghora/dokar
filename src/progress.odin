package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "oci"

PROGRESS_DEFAULT_TTY_INTERVAL_NS  :: i64(75_000_000)  // 75 ms
PROGRESS_DEFAULT_PIPE_INTERVAL_NS :: i64(400_000_000) // 400 ms
PROGRESS_DEFAULT_PIPE_PCT_STEP    :: 10
PROGRESS_DEFAULT_EXTRACT_PCT_STEP :: 25
PROGRESS_MIN_SPEED_ELAPSED_NS     :: i64(50_000_000)  // 50 ms
PROGRESS_BAR_WIDTH                :: 20
PROGRESS_MAX_TRACKED_LAYERS       :: 64

Progress_Write_Proc :: #type proc(user_data: rawptr, data: []u8)
Progress_Clock_Proc :: #type proc(user_data: rawptr) -> i64

Progress_Mode :: enum u8 {
	Auto,
	Plain,
	JSON,
	Quiet,
}

// Flat per-blob progress and throttle state (zero heap allocations).
Layer_Progress_State :: struct {
	start_ns:           i64,
	last_emit_ns:       i64,
	last_emit_pct:      int,
	last_emit_bytes:    u64,
	bytes_done:         u64,
	bytes_total:        u64,
	initialized:        bool,
	active:             bool,
	finished:           bool,
	downloaded_in_pull: bool,
}

// Flat, stack-allocated progress reporter with zero heap allocations on hot paths.
Progress_Reporter :: struct {
	out_file:          ^os.File,
	is_tty:            bool,
	quiet:             bool,
	json_mode:         bool,
	has_open_tty_line: bool,
	wrote_any:         bool,

	// Optional hooks for deterministic offline testing.
	write_fn:       Progress_Write_Proc,
	write_userdata: rawptr,
	clock_fn:       Progress_Clock_Proc,
	clock_userdata: rawptr,

	// Throttle intervals (0 => default constants above).
	tty_interval_ns:   i64,
	pipe_interval_ns:  i64,
	pipe_percent_step: int,
	extract_pipe_step: int,

	// Per-phase / per-blob tracking state.
	phase_start_ns:  i64,
	last_emit_ns:    i64,
	last_emit_pct:   int,
	last_emit_bytes: u64,

	// Per-blob independent throttle & aggregate state for parallel layer downloads.
	config_state:     Layer_Progress_State,
	layers:           [PROGRESS_MAX_TRACKED_LAYERS]Layer_Progress_State,
	layers_total:     int,
	layers_active:    int,
	layers_done:      int,
	pull_dl_start_ns: i64,
	agg_last_emit_ns: i64,
}

parse_progress_mode :: proc(s: string) -> (Progress_Mode, bool) {
	switch s {
	case "", "auto":
		return .Auto, true
	case "plain":
		return .Plain, true
	case "json":
		return .JSON, true
	case "quiet", "none":
		return .Quiet, true
	}
	return .Auto, false
}

// Resolves effective Progress_Mode from explicit CLI flag (when has_explicit) or DOKAR_PROGRESS env var.
resolve_progress_mode :: proc(explicit_mode: Progress_Mode, has_explicit: bool) -> Progress_Mode {
	if has_explicit {
		return explicit_mode
	}
	val, ok := os.lookup_env("DOKAR_PROGRESS", context.allocator)
	if !ok {
		return .Auto
	}
	defer delete(val)
	if mode, pok := parse_progress_mode(val); pok {
		return mode
	}
	return .Auto
}

progress_reporter_init_stdout :: proc(quiet := false, mode := Progress_Mode.Auto) -> Progress_Reporter {
	eff_quiet := quiet || mode == .Quiet
	is_json := !eff_quiet && mode == .JSON
	is_tty := false if (is_json || mode == .Plain) else bool(posix.isatty(posix.STDOUT_FILENO))
	return Progress_Reporter{
		out_file      = os.stdout,
		is_tty        = is_tty,
		quiet         = eff_quiet,
		json_mode     = is_json,
		last_emit_pct = -1,
	}
}

progress_reporter_init_stderr :: proc(quiet := false, mode := Progress_Mode.Auto) -> Progress_Reporter {
	eff_quiet := quiet || mode == .Quiet
	is_json := !eff_quiet && mode == .JSON
	is_tty := false if (is_json || mode == .Plain) else bool(posix.isatty(posix.STDERR_FILENO))
	return Progress_Reporter{
		out_file      = os.stderr,
		is_tty        = is_tty,
		quiet         = eff_quiet,
		json_mode     = is_json,
		last_emit_pct = -1,
	}
}

progress_pull_options :: proc(r: ^Progress_Reporter) -> oci.Pull_Options {
	if r == nil || r.quiet {
		return oci.Pull_Options{}
	}
	return oci.Pull_Options{
		progress_cb       = progress_reporter_callback,
		progress_userdata = r,
	}
}

progress_push_options :: proc(r: ^Progress_Reporter) -> oci.Push_Options {
	if r == nil || r.quiet {
		return oci.Push_Options{}
	}
	return oci.Push_Options{
		progress_cb       = progress_reporter_callback,
		progress_userdata = r,
	}
}

// Zero-allocation short digest view (first 12 hex characters after "sha256:").
format_short_digest :: proc(digest: string) -> string {
	s := digest
	if idx := strings.index_byte(s, ':'); idx >= 0 && idx + 1 < len(s) {
		s = s[idx + 1:]
	}
	return s[:min(12, len(s))]
}

// Computes clamped integer percentage [0..100], or -1 when total == 0.
calc_progress_percent :: proc(done: u64, total: u64) -> int {
	if total == 0 {
		return -1
	}
	if done >= total {
		return 100
	}
	pct := int((u128(done) * 100) / u128(total))
	return clamp(pct, 0, 100)
}

// Formats byte count into a caller-provided stack buffer (e.g. "512 B", "14.2 MB", "1.25 GB").
format_progress_bytes :: proc(buf: []u8, bytes: u64) -> string {
	if bytes < 1000 {
		return fmt.bprintf(buf, "%d B", bytes)
	}
	if bytes < 1_000_000 {
		return fmt.bprintf(buf, "%.1f KB", f64(bytes) / 1000.0)
	}
	if bytes < 1_000_000_000 {
		return fmt.bprintf(buf, "%.1f MB", f64(bytes) / 1_000_000.0)
	}
	return fmt.bprintf(buf, "%.2f GB", f64(bytes) / 1_000_000_000.0)
}

// Formats transfer speed into a caller-provided stack buffer (e.g. "18.4 MB/s").
format_progress_speed :: proc(buf: []u8, bytes_per_sec: f64) -> string {
	if bytes_per_sec <= 0.0 {
		return fmt.bprintf(buf, "0 B/s")
	}
	if bytes_per_sec < 1000.0 {
		return fmt.bprintf(buf, "%.0f B/s", bytes_per_sec)
	}
	if bytes_per_sec < 1_000_000.0 {
		return fmt.bprintf(buf, "%.1f KB/s", bytes_per_sec / 1000.0)
	}
	if bytes_per_sec < 1_000_000_000.0 {
		return fmt.bprintf(buf, "%.1f MB/s", bytes_per_sec / 1_000_000.0)
	}
	return fmt.bprintf(buf, "%.2f GB/s", bytes_per_sec / 1_000_000_000.0)
}

// Formats a compact ASCII progress bar into buf, e.g. "[=====>              ]".
format_progress_bar :: proc(buf: []u8, pct: int, width := PROGRESS_BAR_WIDTH) -> string {
	w := width
	if w < 4 do w = 4
	if w + 2 > len(buf) {
		w = max(len(buf) - 2, 0)
	}
	if w == 0 {
		return ""
	}
	clamped := clamp(pct, 0, 100)
	filled := (clamped * w) / 100

	buf[0] = '['
	for i in 0 ..< w {
		ch: u8 = ' '
		if clamped >= 100 {
			ch = '='
		} else if filled > 0 {
			if i < filled - 1 {
				ch = '='
			} else if i == filled - 1 {
				ch = '>'
			}
		} else if clamped > 0 && i == 0 {
			ch = '>'
		}
		buf[1 + i] = ch
	}
	buf[1 + w] = ']'
	return string(buf[:w + 2])
}

@(private = "file")
reporter_now_ns :: proc(r: ^Progress_Reporter) -> i64 {
	if r.clock_fn != nil {
		return r.clock_fn(r.clock_userdata)
	}
	return time.tick_now()._nsec
}

@(private = "file")
reporter_tty_interval :: proc(r: ^Progress_Reporter) -> i64 {
	return r.tty_interval_ns if r.tty_interval_ns > 0 else PROGRESS_DEFAULT_TTY_INTERVAL_NS
}

@(private = "file")
reporter_pipe_interval :: proc(r: ^Progress_Reporter) -> i64 {
	return r.pipe_interval_ns if r.pipe_interval_ns > 0 else PROGRESS_DEFAULT_PIPE_INTERVAL_NS
}

@(private = "file")
reporter_pipe_step :: proc(r: ^Progress_Reporter) -> int {
	return r.pipe_percent_step if r.pipe_percent_step > 0 else PROGRESS_DEFAULT_PIPE_PCT_STEP
}

@(private = "file")
reporter_extract_step :: proc(r: ^Progress_Reporter) -> int {
	return r.extract_pipe_step if r.extract_pipe_step > 0 else PROGRESS_DEFAULT_EXTRACT_PCT_STEP
}

@(private = "file")
reporter_write_bytes :: proc(r: ^Progress_Reporter, data: []u8) {
	if len(data) == 0 do return
	r.wrote_any = true
	if r.write_fn != nil {
		r.write_fn(r.write_userdata, data)
		return
	}
	if r.out_file != nil {
		_, _ = os.write(r.out_file, data)
	}
}

@(private = "file")
reporter_emit_line :: proc(r: ^Progress_Reporter, line: string) {
	out_buf: [512]u8
	n := 0
	if r.is_tty && r.has_open_tty_line {
		n += copy(out_buf[n:], "\r\x1b[2K")
		r.has_open_tty_line = false
	}
	n += copy(out_buf[n:], line)
	if n < len(out_buf) {
		out_buf[n] = '\n'
		n += 1
	}
	reporter_write_bytes(r, out_buf[:n])
}

@(private = "file")
reporter_emit_inplace :: proc(r: ^Progress_Reporter, line: string) {
	out_buf: [512]u8
	n := 0
	if r.is_tty {
		n += copy(out_buf[n:], "\r\x1b[2K")
		n += copy(out_buf[n:], line)
		r.has_open_tty_line = true
		reporter_write_bytes(r, out_buf[:n])
	} else {
		n += copy(out_buf[n:], line)
		if n < len(out_buf) {
			out_buf[n] = '\n'
			n += 1
		}
		reporter_write_bytes(r, out_buf[:n])
	}
}

// Zero-allocation JSON helpers writing into a caller-owned stack buffer.
@(private = "file")
jbuf_append :: proc(buf: []u8, pos: ^int, s: string) {
	if pos^ >= len(buf) do return
	n := copy(buf[pos^:], s)
	pos^ += n
}

@(private = "file")
jbuf_append_byte :: proc(buf: []u8, pos: ^int, b: u8) {
	if pos^ >= len(buf) do return
	buf[pos^] = b
	pos^ += 1
}

@(private = "file")
jbuf_append_json_str :: proc(buf: []u8, pos: ^int, s: string) {
	jbuf_append_byte(buf, pos, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':
			jbuf_append(buf, pos, `\"`)
		case '\\':
			jbuf_append(buf, pos, `\\`)
		case '\n':
			jbuf_append(buf, pos, `\n`)
		case '\r':
			jbuf_append(buf, pos, `\r`)
		case '\t':
			jbuf_append(buf, pos, `\t`)
		case:
			if c < 0x20 {
				jbuf_append_byte(buf, pos, ' ')
			} else {
				jbuf_append_byte(buf, pos, c)
			}
		}
	}
	jbuf_append_byte(buf, pos, '"')
}

@(private = "file")
jbuf_field_str :: proc(buf: []u8, pos: ^int, key: string, val: string) {
	jbuf_append_byte(buf, pos, ',')
	jbuf_append_json_str(buf, pos, key)
	jbuf_append_byte(buf, pos, ':')
	jbuf_append_json_str(buf, pos, val)
}

@(private = "file")
jbuf_field_u64 :: proc(buf: []u8, pos: ^int, key: string, val: u64) {
	num_buf: [32]u8
	s := fmt.bprintf(num_buf[:], "%d", val)
	jbuf_append_byte(buf, pos, ',')
	jbuf_append_json_str(buf, pos, key)
	jbuf_append_byte(buf, pos, ':')
	jbuf_append(buf, pos, s)
}

@(private = "file")
jbuf_field_int :: proc(buf: []u8, pos: ^int, key: string, val: int) {
	num_buf: [32]u8
	s := fmt.bprintf(num_buf[:], "%d", val)
	jbuf_append_byte(buf, pos, ',')
	jbuf_append_json_str(buf, pos, key)
	jbuf_append_byte(buf, pos, ':')
	jbuf_append(buf, pos, s)
}

@(private = "file")
jbuf_field_bool :: proc(buf: []u8, pos: ^int, key: string, val: bool) {
	jbuf_append_byte(buf, pos, ',')
	jbuf_append_json_str(buf, pos, key)
	jbuf_append_byte(buf, pos, ':')
	jbuf_append(buf, pos, "true" if val else "false")
}

@(private = "file")
reporter_reset_layers :: proc(r: ^Progress_Reporter, total: int) {
	r.config_state = {}
	r.layers = {}
	r.layers_total = total
	r.layers_active = 0
	r.layers_done = 0
	r.pull_dl_start_ns = 0
	r.agg_last_emit_ns = 0
}

@(private = "file")
reporter_blob_state :: proc(r: ^Progress_Reporter, ev: oci.Progress_Event) -> ^Layer_Progress_State {
	if ev.blob_kind == .Config {
		return &r.config_state
	}
	if ev.index >= 0 && ev.index < PROGRESS_MAX_TRACKED_LAYERS {
		return &r.layers[ev.index]
	}
	return nil
}

@(private = "file")
reporter_emit_tty_aggregate :: proc(r: ^Progress_Reporter, now: i64, force: bool) {
	if !force && (now - r.agg_last_emit_ns < reporter_tty_interval(r)) {
		return
	}
	r.agg_last_emit_ns = now

	agg_done: u64 = 0
	agg_total: u64 = 0
	for i in 0 ..< PROGRESS_MAX_TRACKED_LAYERS {
		st := r.layers[i]
		if st.downloaded_in_pull {
			agg_done += st.bytes_done
			agg_total += st.bytes_total
		}
	}

	line_buf: [384]u8
	sz1_buf: [32]u8
	sz2_buf: [32]u8
	spd_buf: [32]u8
	bar_buf: [32]u8

	pct := calc_progress_percent(agg_done, agg_total)
	done_s := format_progress_bytes(sz1_buf[:], agg_done)

	elapsed_ns := now - r.pull_dl_start_ns
	has_speed := r.pull_dl_start_ns > 0 && elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && agg_done > 0
	spd_s := ""
	if has_speed {
		bps := f64(agg_done) / (f64(elapsed_ns) / 1_000_000_000.0)
		spd_s = format_progress_speed(spd_buf[:], bps)
	}

	total_cnt := max(r.layers_total, r.layers_active + r.layers_done)
	line: string
	if pct >= 0 {
		tot_s := format_progress_bytes(sz2_buf[:], agg_total)
		bar := format_progress_bar(bar_buf[:], pct)
		if has_speed {
			line = fmt.bprintf(line_buf[:], "Downloading %d layers (%d/%d)  %s %s / %s  %d%%  %s", r.layers_active, r.layers_done, total_cnt, bar, done_s, tot_s, pct, spd_s)
		} else {
			line = fmt.bprintf(line_buf[:], "Downloading %d layers (%d/%d)  %s %s / %s  %d%%", r.layers_active, r.layers_done, total_cnt, bar, done_s, tot_s, pct)
		}
	} else {
		if has_speed {
			line = fmt.bprintf(line_buf[:], "Downloading %d layers (%d/%d)  %s  %s", r.layers_active, r.layers_done, total_cnt, done_s, spd_s)
		} else {
			line = fmt.bprintf(line_buf[:], "Downloading %d layers (%d/%d)  %s", r.layers_active, r.layers_done, total_cnt, done_s)
		}
	}
	reporter_emit_inplace(r, line)
}

@(private = "file")
reporter_emit_json_event :: proc(r: ^Progress_Reporter, ev: oci.Progress_Event) {
	now := reporter_now_ns(r)
	speed_bps: u64 = 0

	switch ev.phase {
	case .Manifest_Resolved:
		reporter_reset_layers(r, ev.total)
	case .Manifest_Layer:
		if ev.index >= 0 && ev.index < PROGRESS_MAX_TRACKED_LAYERS {
			r.layers[ev.index].bytes_total = ev.bytes_total
		}
		if ev.total > r.layers_total {
			r.layers_total = ev.total
		}
	case .Blob_Cached:
		if st := reporter_blob_state(r, ev); st != nil {
			if ev.blob_kind == .Layer && !st.finished {
				r.layers_done += 1
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			st.bytes_total = ev.bytes_total
		}
	case .Blob_Download_Start:
		if st := reporter_blob_state(r, ev); st != nil {
			if ev.blob_kind == .Layer {
				if !st.active {
					r.layers_active += 1
				}
				if ev.total > r.layers_total {
					r.layers_total = ev.total
				}
				if r.pull_dl_start_ns == 0 {
					r.pull_dl_start_ns = now
				}
			}
			st.initialized = true
			st.active = true
			st.finished = false
			st.downloaded_in_pull = true
			st.start_ns = now
			st.last_emit_ns = now
			st.last_emit_pct = -1
			st.last_emit_bytes = 0
			st.bytes_done = 0
			st.bytes_total = ev.bytes_total
		} else {
			r.phase_start_ns = now
			r.last_emit_ns = now
			r.last_emit_pct = -1
			r.last_emit_bytes = 0
		}
	case .Rootfs_Decompress_Layer:
		r.phase_start_ns = now
		r.last_emit_ns = now
		r.last_emit_pct = -1
		r.last_emit_bytes = 0
	case .Blob_Download_Progress:
		is_end := ev.bytes_total > 0 && ev.bytes_done >= ev.bytes_total
		if st := reporter_blob_state(r, ev); st != nil {
			if !st.initialized {
				st.initialized = true
				st.start_ns = now
				st.last_emit_ns = now
				st.last_emit_pct = -1
				st.last_emit_bytes = 0
			}
			st.bytes_done = ev.bytes_done
			if ev.bytes_total > 0 {
				st.bytes_total = ev.bytes_total
			}
			if !is_end && (now - st.last_emit_ns < reporter_tty_interval(r)) {
				return
			}
			st.last_emit_ns = now
			st.last_emit_bytes = ev.bytes_done
			elapsed_ns := now - st.start_ns
			if elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && ev.bytes_done > 0 {
				speed_bps = u64(f64(ev.bytes_done) / (f64(elapsed_ns) / 1_000_000_000.0))
			}
		} else {
			if !is_end && (now - r.last_emit_ns < reporter_tty_interval(r)) {
				return
			}
			r.last_emit_ns = now
			r.last_emit_bytes = ev.bytes_done
			elapsed_ns := now - r.phase_start_ns
			if elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && ev.bytes_done > 0 {
				speed_bps = u64(f64(ev.bytes_done) / (f64(elapsed_ns) / 1_000_000_000.0))
			}
		}
	case .Blob_Verified:
		if st := reporter_blob_state(r, ev); st != nil {
			if ev.blob_kind == .Layer {
				if st.active && r.layers_active > 0 {
					r.layers_active -= 1
				}
				if !st.finished {
					r.layers_done += 1
				}
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			if ev.bytes_total > 0 {
				st.bytes_total = ev.bytes_total
			}
		}
	case .Rootfs_Extract_Layer:
		if !ev.done {
			if ev.bytes_done == 0 && ev.entries_done == 0 do return
			if now - r.last_emit_ns < reporter_tty_interval(r) do return
			r.last_emit_ns = now
			r.last_emit_bytes = ev.bytes_done
		}
	case .Rootfs_Build_Ext2:
		if !ev.done && ev.entries_done == 0 {
			r.phase_start_ns = now
			r.last_emit_ns = now
			r.last_emit_pct = -1
			r.last_emit_bytes = 0
		} else if !ev.done {
			if now - r.last_emit_ns < reporter_tty_interval(r) do return
			r.last_emit_ns = now
			r.last_emit_bytes = ev.entries_done
		}
	case .Image_Not_Found_Locally, .Pull_Start, .Authenticating, .Manifest_Resolving,
	     .Blob_Verifying, .Rootfs_Write_Start, .Rootfs_Write_Done:
	case .Push_Start:
		reporter_reset_layers(r, ev.total)
	case .Blob_Check, .Manifest_Push_Start, .Manifest_Push_Done:
	case .Blob_Exists:
		if st := reporter_blob_state(r, ev); st != nil {
			if ev.blob_kind == .Layer && !st.finished {
				r.layers_done += 1
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			st.bytes_total = ev.bytes_total
		}
	case .Blob_Upload_Start:
		if st := reporter_blob_state(r, ev); st != nil {
			st.initialized = true
			st.active = true
			st.finished = false
			st.start_ns = now
			st.last_emit_ns = now
			st.last_emit_pct = -1
			st.last_emit_bytes = 0
			st.bytes_done = 0
			st.bytes_total = ev.bytes_total
		} else {
			r.phase_start_ns = now
			r.last_emit_ns = now
			r.last_emit_pct = -1
			r.last_emit_bytes = 0
		}
	case .Blob_Upload_Progress:
		is_end := ev.bytes_total > 0 && ev.bytes_done >= ev.bytes_total
		if st := reporter_blob_state(r, ev); st != nil {
			if !st.initialized {
				st.initialized = true
				st.start_ns = now
				st.last_emit_ns = now
				st.last_emit_pct = -1
				st.last_emit_bytes = 0
			}
			st.bytes_done = ev.bytes_done
			if ev.bytes_total > 0 {
				st.bytes_total = ev.bytes_total
			}
			if !is_end && (now - st.last_emit_ns < reporter_tty_interval(r)) {
				return
			}
			st.last_emit_ns = now
			st.last_emit_bytes = ev.bytes_done
			elapsed_ns := now - st.start_ns
			if elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && ev.bytes_done > 0 {
				speed_bps = u64(f64(ev.bytes_done) / (f64(elapsed_ns) / 1_000_000_000.0))
			}
		}
	case .Blob_Uploaded:
		if st := reporter_blob_state(r, ev); st != nil {
			if ev.blob_kind == .Layer && !st.finished {
				r.layers_done += 1
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			if ev.bytes_total > 0 do st.bytes_total = ev.bytes_total
		}
	}

	buf: [1024]u8
	pos := 0
	jbuf_append(buf[:], &pos, `{"event":`)

	kind_str := "config" if ev.blob_kind == .Config else "layer"

	switch ev.phase {
	case .Image_Not_Found_Locally:
		jbuf_append_json_str(buf[:], &pos, "image_not_found_locally")
		jbuf_field_str(buf[:], &pos, "ref", ev.ref_input)
	case .Pull_Start:
		jbuf_append_json_str(buf[:], &pos, "pull_start")
		jbuf_field_str(buf[:], &pos, "ref", ev.ref_input)
		jbuf_field_str(buf[:], &pos, "canonical_ref", ev.canonical_ref)
		jbuf_field_str(buf[:], &pos, "registry", ev.detail)
	case .Authenticating:
		jbuf_append_json_str(buf[:], &pos, "authenticating")
		jbuf_field_str(buf[:], &pos, "detail", ev.detail)
	case .Manifest_Resolving:
		jbuf_append_json_str(buf[:], &pos, "manifest_resolving")
		jbuf_field_str(buf[:], &pos, "detail", ev.detail)
		if len(ev.digest) > 0 {
			jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		}
	case .Manifest_Resolved:
		jbuf_append_json_str(buf[:], &pos, "manifest_resolved")
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_int(buf[:], &pos, "layers_total", ev.total)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Manifest_Layer:
		jbuf_append_json_str(buf[:], &pos, "manifest_layer")
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
		jbuf_field_bool(buf[:], &pos, "cached", ev.cached)
	case .Blob_Cached:
		jbuf_append_json_str(buf[:], &pos, "blob_cached")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Blob_Download_Start:
		jbuf_append_json_str(buf[:], &pos, "blob_download_start")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Blob_Download_Progress:
		jbuf_append_json_str(buf[:], &pos, "blob_download_progress")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
		jbuf_field_u64(buf[:], &pos, "speed_bps", speed_bps)
	case .Blob_Verifying:
		jbuf_append_json_str(buf[:], &pos, "blob_verifying")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Blob_Verified:
		jbuf_append_json_str(buf[:], &pos, "blob_verified")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Rootfs_Decompress_Layer:
		jbuf_append_json_str(buf[:], &pos, "rootfs_decompress_layer")
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
	case .Rootfs_Extract_Layer:
		jbuf_append_json_str(buf[:], &pos, "rootfs_extract_layer")
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
		jbuf_field_u64(buf[:], &pos, "entries_done", ev.entries_done)
		jbuf_field_bool(buf[:], &pos, "done", ev.done)
	case .Rootfs_Build_Ext2:
		jbuf_append_json_str(buf[:], &pos, "rootfs_build_ext2")
		jbuf_field_u64(buf[:], &pos, "image_size_mib", u64(ev.image_size_mib))
		jbuf_field_u64(buf[:], &pos, "entries_done", ev.entries_done)
		jbuf_field_u64(buf[:], &pos, "entries_total", ev.entries_total)
		jbuf_field_bool(buf[:], &pos, "done", ev.done)
	case .Rootfs_Write_Start:
		jbuf_append_json_str(buf[:], &pos, "rootfs_write_start")
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Rootfs_Write_Done:
		jbuf_append_json_str(buf[:], &pos, "rootfs_write_done")
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Push_Start:
		jbuf_append_json_str(buf[:], &pos, "push_start")
		jbuf_field_str(buf[:], &pos, "ref", ev.ref_input)
		jbuf_field_str(buf[:], &pos, "canonical_ref", ev.canonical_ref)
		jbuf_field_str(buf[:], &pos, "registry", ev.detail)
		jbuf_field_int(buf[:], &pos, "layers_total", ev.total)
	case .Blob_Check:
		jbuf_append_json_str(buf[:], &pos, "blob_check")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Blob_Exists:
		jbuf_append_json_str(buf[:], &pos, "blob_exists")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Blob_Upload_Start:
		jbuf_append_json_str(buf[:], &pos, "blob_upload_start")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Blob_Upload_Progress:
		jbuf_append_json_str(buf[:], &pos, "blob_upload_progress")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
		jbuf_field_u64(buf[:], &pos, "speed_bps", speed_bps)
	case .Blob_Uploaded:
		jbuf_append_json_str(buf[:], &pos, "blob_uploaded")
		jbuf_field_str(buf[:], &pos, "kind", kind_str)
		jbuf_field_int(buf[:], &pos, "index", ev.index)
		jbuf_field_int(buf[:], &pos, "total", ev.total)
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Manifest_Push_Start:
		jbuf_append_json_str(buf[:], &pos, "manifest_push_start")
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	case .Manifest_Push_Done:
		jbuf_append_json_str(buf[:], &pos, "manifest_push_done")
		jbuf_field_str(buf[:], &pos, "digest", ev.digest)
		jbuf_field_u64(buf[:], &pos, "bytes_done", ev.bytes_done)
		jbuf_field_u64(buf[:], &pos, "bytes_total", ev.bytes_total)
	}

	jbuf_append(buf[:], &pos, "}\n")
	reporter_write_bytes(r, buf[:pos])
}

// Emits the terminal pull_complete NDJSON record in JSON mode.
progress_reporter_emit_pull_complete :: proc(
	r: ^Progress_Reporter,
	canonical_ref: string,
	digest: string,
	layers_total: int,
	rootfs_bytes: u64,
	rootfs_cached: bool,
) {
	if r == nil || r.quiet || !r.json_mode do return
	buf: [1024]u8
	pos := 0
	jbuf_append(buf[:], &pos, `{"event":"pull_complete"`)
	jbuf_field_str(buf[:], &pos, "canonical_ref", canonical_ref)
	jbuf_field_str(buf[:], &pos, "digest", digest)
	jbuf_field_int(buf[:], &pos, "layers_total", layers_total)
	jbuf_field_u64(buf[:], &pos, "rootfs_bytes", rootfs_bytes)
	jbuf_field_bool(buf[:], &pos, "rootfs_cached", rootfs_cached)
	jbuf_append(buf[:], &pos, "}\n")
	reporter_write_bytes(r, buf[:pos])
}

// Emits the terminal push_complete NDJSON record in JSON mode.
progress_reporter_emit_push_complete :: proc(
	r: ^Progress_Reporter,
	canonical_ref: string,
	digest: string,
	layers_total: int,
	blobs_uploaded: int,
	blobs_skipped: int,
	bytes_uploaded: u64,
) {
	if r == nil || r.quiet || !r.json_mode do return
	buf: [1024]u8
	pos := 0
	jbuf_append(buf[:], &pos, `{"event":"push_complete"`)
	jbuf_field_str(buf[:], &pos, "canonical_ref", canonical_ref)
	jbuf_field_str(buf[:], &pos, "digest", digest)
	jbuf_field_int(buf[:], &pos, "layers_total", layers_total)
	jbuf_field_int(buf[:], &pos, "blobs_uploaded", blobs_uploaded)
	jbuf_field_int(buf[:], &pos, "blobs_skipped", blobs_skipped)
	jbuf_field_u64(buf[:], &pos, "bytes_uploaded", bytes_uploaded)
	jbuf_append(buf[:], &pos, "}\n")
	reporter_write_bytes(r, buf[:pos])
}

// Ensures any open in-place TTY progress line is cleanly terminated with a newline.
progress_reporter_finish :: proc(r: ^Progress_Reporter) {
	if r == nil || r.quiet do return
	if r.is_tty && r.has_open_tty_line {
		nl := [1]u8{'\n'}
		reporter_write_bytes(r, nl[:])
		r.has_open_tty_line = false
	}
}

progress_reporter_callback :: proc(user_data: rawptr, ev: oci.Progress_Event) {
	if user_data == nil do return
	progress_reporter_on_event((^Progress_Reporter)(user_data), ev)
}

progress_reporter_on_event :: proc(r: ^Progress_Reporter, ev: oci.Progress_Event) {
	if r == nil || r.quiet do return
	if r.json_mode {
		reporter_emit_json_event(r, ev)
		return
	}

	line_buf: [384]u8
	sz1_buf: [32]u8
	sz2_buf: [32]u8
	spd_buf: [32]u8
	bar_buf: [32]u8
	lbl_buf: [64]u8

	switch ev.phase {
	case .Image_Not_Found_Locally:
		line := fmt.bprintf(line_buf[:], "Unable to find image '%s' locally", ev.ref_input)
		reporter_emit_line(r, line)

	case .Pull_Start:
		if len(ev.canonical_ref) > 0 && ev.canonical_ref != ev.ref_input {
			line := fmt.bprintf(line_buf[:], "Pulling %s (%s)...", ev.ref_input, ev.canonical_ref)
			reporter_emit_line(r, line)
		} else {
			target := ev.canonical_ref if len(ev.canonical_ref) > 0 else ev.ref_input
			line := fmt.bprintf(line_buf[:], "Pulling %s...", target)
			reporter_emit_line(r, line)
		}

	case .Authenticating:
		reporter_emit_inplace(r, "Authenticating with registry...")

	case .Manifest_Resolving:
		if len(ev.detail) > 0 && ev.detail != "manifest" {
			line := fmt.bprintf(line_buf[:], "Resolving %s manifest...", ev.detail)
			reporter_emit_inplace(r, line)
		} else {
			reporter_emit_inplace(r, "Resolving manifest...")
		}

	case .Manifest_Resolved:
		reporter_reset_layers(r, ev.total)
		short := format_short_digest(ev.digest)
		layer_word := "layer" if ev.total == 1 else "layers"
		if ev.bytes_total > 0 {
			sz := format_progress_bytes(sz1_buf[:], ev.bytes_total)
			line := fmt.bprintf(line_buf[:], "Manifest %s (%d %s, %s)", short, ev.total, layer_word, sz)
			reporter_emit_line(r, line)
		} else {
			line := fmt.bprintf(line_buf[:], "Manifest %s (%d %s)", short, ev.total, layer_word)
			reporter_emit_line(r, line)
		}

	case .Manifest_Layer:
		if ev.index >= 0 && ev.index < PROGRESS_MAX_TRACKED_LAYERS {
			r.layers[ev.index].bytes_total = ev.bytes_total
		}
		if ev.total > r.layers_total {
			r.layers_total = ev.total
		}
		// Structural metadata events consumed by JSON mode; keep human-readable TTY/pipe output concise.
		return

	case .Blob_Verifying:
		// Structural metadata events consumed by JSON mode; keep human-readable TTY/pipe output concise.
		return

	case .Blob_Cached:
		if ev.blob_kind == .Config {
			return
		}
		if st := reporter_blob_state(r, ev); st != nil {
			if !st.finished {
				r.layers_done += 1
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			st.bytes_total = ev.bytes_total
		}
		if ev.total > r.layers_total {
			r.layers_total = ev.total
		}
		short := format_short_digest(ev.digest)
		sz := format_progress_bytes(sz1_buf[:], ev.bytes_total)
		line := fmt.bprintf(line_buf[:], "Layer %d/%d %s  Already exists (%s)", ev.index + 1, max(ev.total, 1), short, sz)
		reporter_emit_line(r, line)

	case .Blob_Download_Start:
		now := reporter_now_ns(r)
		if st := reporter_blob_state(r, ev); st != nil {
			if ev.blob_kind == .Layer {
				if !st.active {
					r.layers_active += 1
				}
				if ev.total > r.layers_total {
					r.layers_total = ev.total
				}
				if r.pull_dl_start_ns == 0 {
					r.pull_dl_start_ns = now
				}
			}
			st.initialized = true
			st.active = true
			st.finished = false
			st.downloaded_in_pull = true
			st.start_ns = now
			st.last_emit_ns = now
			st.last_emit_pct = -1
			st.last_emit_bytes = 0
			st.bytes_done = 0
			st.bytes_total = ev.bytes_total
		} else {
			r.phase_start_ns = now
			r.last_emit_ns = now
			r.last_emit_pct = -1
			r.last_emit_bytes = 0
		}

		short := format_short_digest(ev.digest)
		if ev.blob_kind == .Config {
			line := fmt.bprintf(line_buf[:], "Config %s  Downloading...", short)
			reporter_emit_inplace(r, line)
			return
		}
		if r.is_tty && r.layers_active > 1 {
			reporter_emit_tty_aggregate(r, now, true)
			return
		}
		if r.is_tty && ev.bytes_total > 0 {
			bar := format_progress_bar(bar_buf[:], 0)
			tot := format_progress_bytes(sz1_buf[:], ev.bytes_total)
			line := fmt.bprintf(line_buf[:], "Layer %d/%d %s  %s 0 B / %s  0%%", ev.index + 1, max(ev.total, 1), short, bar, tot)
			reporter_emit_inplace(r, line)
		} else if ev.bytes_total > 0 {
			tot := format_progress_bytes(sz1_buf[:], ev.bytes_total)
			line := fmt.bprintf(line_buf[:], "Layer %d/%d %s  Downloading (%s)...", ev.index + 1, max(ev.total, 1), short, tot)
			reporter_emit_inplace(r, line)
		} else {
			line := fmt.bprintf(line_buf[:], "Layer %d/%d %s  Downloading...", ev.index + 1, max(ev.total, 1), short)
			reporter_emit_inplace(r, line)
		}

	case .Blob_Download_Progress:
		now := reporter_now_ns(r)
		st := reporter_blob_state(r, ev)
		if st != nil {
			if !st.initialized {
				st.initialized = true
				st.start_ns = now
				st.last_emit_ns = now
				st.last_emit_pct = -1
				st.last_emit_bytes = 0
				st.downloaded_in_pull = true
			}
			st.bytes_done = ev.bytes_done
			if ev.bytes_total > 0 {
				st.bytes_total = ev.bytes_total
			}
		}

		if r.is_tty && ev.blob_kind == .Layer && r.layers_active > 1 {
			reporter_emit_tty_aggregate(r, now, false)
			return
		}

		last_ns := st.last_emit_ns if st != nil else r.last_emit_ns
		last_pct := st.last_emit_pct if st != nil else r.last_emit_pct
		last_bytes := st.last_emit_bytes if st != nil else r.last_emit_bytes
		start_ns := st.start_ns if st != nil else r.phase_start_ns

		pct := calc_progress_percent(ev.bytes_done, ev.bytes_total)
		should_emit := false
		if r.is_tty {
			should_emit = (now - last_ns >= reporter_tty_interval(r)) ||
				(ev.bytes_total > 0 && ev.bytes_done >= ev.bytes_total)
		} else {
			step := reporter_pipe_step(r)
			pct_crossed := pct >= 0 && pct < 100 &&
				((last_pct < 0 && pct >= step) || (last_pct >= 0 && pct >= last_pct + step))
			time_crossed := (now - last_ns >= reporter_pipe_interval(r)) &&
				ev.bytes_done > last_bytes &&
				(pct < 0 || pct < 100)
			should_emit = pct_crossed || time_crossed
		}
		if !should_emit {
			return
		}

		if st != nil {
			st.last_emit_ns = now
			st.last_emit_bytes = ev.bytes_done
			if pct >= 0 {
				st.last_emit_pct = pct
			}
		} else {
			r.last_emit_ns = now
			r.last_emit_bytes = ev.bytes_done
			if pct >= 0 {
				r.last_emit_pct = pct
			}
		}

		short := format_short_digest(ev.digest)
		label := fmt.bprintf(lbl_buf[:], "Config %s", short) if ev.blob_kind == .Config else fmt.bprintf(lbl_buf[:], "Layer %d/%d %s", ev.index + 1, max(ev.total, 1), short)
		done_s := format_progress_bytes(sz1_buf[:], ev.bytes_done)

		elapsed_ns := now - start_ns
		has_speed := elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && ev.bytes_done > 0
		spd_s := ""
		if has_speed {
			bps := f64(ev.bytes_done) / (f64(elapsed_ns) / 1_000_000_000.0)
			spd_s = format_progress_speed(spd_buf[:], bps)
		}

		line: string
		if pct >= 0 {
			tot_s := format_progress_bytes(sz2_buf[:], ev.bytes_total)
			if r.is_tty {
				bar := format_progress_bar(bar_buf[:], pct)
				if has_speed {
					line = fmt.bprintf(line_buf[:], "%s  %s %s / %s  %d%%  %s", label, bar, done_s, tot_s, pct, spd_s)
				} else {
					line = fmt.bprintf(line_buf[:], "%s  %s %s / %s  %d%%", label, bar, done_s, tot_s, pct)
				}
			} else {
				if has_speed {
					line = fmt.bprintf(line_buf[:], "%s  %s / %s  %d%%  %s", label, done_s, tot_s, pct, spd_s)
				} else {
					line = fmt.bprintf(line_buf[:], "%s  %s / %s  %d%%", label, done_s, tot_s, pct)
				}
			}
		} else {
			if has_speed {
				line = fmt.bprintf(line_buf[:], "%s  %s  %s", label, done_s, spd_s)
			} else {
				line = fmt.bprintf(line_buf[:], "%s  %s", label, done_s)
			}
		}
		reporter_emit_inplace(r, line)

	case .Blob_Verified:
		short := format_short_digest(ev.digest)
		sz := format_progress_bytes(sz1_buf[:], ev.bytes_done)
		now := reporter_now_ns(r)
		st := reporter_blob_state(r, ev)
		start_ns := st.start_ns if (st != nil && st.initialized) else r.phase_start_ns
		if st != nil {
			if ev.blob_kind == .Layer {
				if st.active && r.layers_active > 0 {
					r.layers_active -= 1
				}
				if !st.finished {
					r.layers_done += 1
				}
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			if ev.bytes_done > st.bytes_total {
				st.bytes_total = ev.bytes_done
			}
		}
		if ev.blob_kind == .Config {
			line := fmt.bprintf(line_buf[:], "Config %s  %s  SHA-256 verified", short, sz)
			reporter_emit_line(r, line)
			return
		}
		elapsed_ns := now - start_ns
		has_speed := elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && ev.bytes_done > 0
		spd_s := ""
		if has_speed {
			bps := f64(ev.bytes_done) / (f64(elapsed_ns) / 1_000_000_000.0)
			spd_s = format_progress_speed(spd_buf[:], bps)
		}
		line: string
		if r.is_tty {
			bar := format_progress_bar(bar_buf[:], 100)
			if has_speed {
				line = fmt.bprintf(line_buf[:], "Layer %d/%d %s  %s %s  100%%  %s  SHA-256 verified", ev.index + 1, max(ev.total, 1), short, bar, sz, spd_s)
			} else {
				line = fmt.bprintf(line_buf[:], "Layer %d/%d %s  %s %s  100%%  SHA-256 verified", ev.index + 1, max(ev.total, 1), short, bar, sz)
			}
		} else {
			if has_speed {
				line = fmt.bprintf(line_buf[:], "Layer %d/%d %s  %s  100%%  %s  SHA-256 verified", ev.index + 1, max(ev.total, 1), short, sz, spd_s)
			} else {
				line = fmt.bprintf(line_buf[:], "Layer %d/%d %s  %s  100%%  SHA-256 verified", ev.index + 1, max(ev.total, 1), short, sz)
			}
		}
		reporter_emit_line(r, line)
		if r.is_tty && r.layers_active > 1 {
			reporter_emit_tty_aggregate(r, now, true)
		}

	case .Rootfs_Decompress_Layer:
		now := reporter_now_ns(r)
		r.phase_start_ns = now
		r.last_emit_ns = now
		r.last_emit_pct = -1
		r.last_emit_bytes = 0
		short := format_short_digest(ev.digest)
		line := fmt.bprintf(line_buf[:], "Extracting layer %d/%d (%s)...", ev.index + 1, max(ev.total, 1), short)
		reporter_emit_inplace(r, line)

	case .Rootfs_Extract_Layer:
		short := format_short_digest(ev.digest)
		if ev.done {
			line := fmt.bprintf(line_buf[:], "Extracted layer %d/%d (%s)  %d entries", ev.index + 1, max(ev.total, 1), short, ev.entries_done)
			reporter_emit_line(r, line)
			return
		}
		if ev.bytes_done == 0 && ev.entries_done == 0 {
			return
		}
		now := reporter_now_ns(r)
		pct := calc_progress_percent(ev.bytes_done, ev.bytes_total)
		should_emit := false
		if r.is_tty {
			should_emit = (now - r.last_emit_ns >= reporter_tty_interval(r))
		} else {
			step := reporter_extract_step(r)
			pct_crossed := pct >= 0 && pct < 100 &&
				((r.last_emit_pct < 0 && pct >= step) || (r.last_emit_pct >= 0 && pct >= r.last_emit_pct + step))
			time_crossed := (now - r.last_emit_ns >= reporter_pipe_interval(r)) &&
				ev.bytes_done > r.last_emit_bytes &&
				(pct < 0 || pct < 100)
			should_emit = pct_crossed || time_crossed
		}
		if !should_emit {
			return
		}
		r.last_emit_ns = now
		r.last_emit_bytes = ev.bytes_done
		if pct >= 0 {
			r.last_emit_pct = pct
		}
		done_s := format_progress_bytes(sz1_buf[:], ev.bytes_done)
		tot_s := format_progress_bytes(sz2_buf[:], ev.bytes_total)
		line: string
		if pct >= 0 && r.is_tty {
			bar := format_progress_bar(bar_buf[:], pct)
			line = fmt.bprintf(line_buf[:], "Extracting layer %d/%d (%s)  %s %d%%  %d entries (%s / %s)", ev.index + 1, max(ev.total, 1), short, bar, pct, ev.entries_done, done_s, tot_s)
		} else if pct >= 0 {
			line = fmt.bprintf(line_buf[:], "Extracting layer %d/%d (%s)  %d%%  %d entries (%s / %s)", ev.index + 1, max(ev.total, 1), short, pct, ev.entries_done, done_s, tot_s)
		} else {
			line = fmt.bprintf(line_buf[:], "Extracting layer %d/%d (%s)  %d entries", ev.index + 1, max(ev.total, 1), short, ev.entries_done)
		}
		reporter_emit_inplace(r, line)

	case .Rootfs_Build_Ext2:
		if ev.done {
			line := fmt.bprintf(line_buf[:], "Built ext2 rootfs (%d MiB, %d entries)", ev.image_size_mib, ev.entries_total)
			reporter_emit_line(r, line)
			return
		}
		now := reporter_now_ns(r)
		if ev.entries_done == 0 {
			r.phase_start_ns = now
			r.last_emit_ns = now
			r.last_emit_pct = -1
			r.last_emit_bytes = 0
			line := fmt.bprintf(line_buf[:], "Building ext2 rootfs (%d MiB)...", ev.image_size_mib)
			reporter_emit_inplace(r, line)
			return
		}
		pct := calc_progress_percent(ev.entries_done, ev.entries_total)
		should_emit := false
		if r.is_tty {
			should_emit = (now - r.last_emit_ns >= reporter_tty_interval(r))
		} else {
			step := reporter_extract_step(r)
			pct_crossed := pct >= 0 && pct < 100 &&
				((r.last_emit_pct < 0 && pct >= step) || (r.last_emit_pct >= 0 && pct >= r.last_emit_pct + step))
			time_crossed := (now - r.last_emit_ns >= reporter_pipe_interval(r)) &&
				ev.entries_done > r.last_emit_bytes &&
				(pct < 0 || pct < 100)
			should_emit = pct_crossed || time_crossed
		}
		if !should_emit {
			return
		}
		r.last_emit_ns = now
		r.last_emit_bytes = ev.entries_done
		if pct >= 0 {
			r.last_emit_pct = pct
		}
		line: string
		if pct >= 0 && r.is_tty {
			bar := format_progress_bar(bar_buf[:], pct)
			line = fmt.bprintf(line_buf[:], "Building ext2 rootfs (%d MiB)  %s %d%%  (%d/%d entries)", ev.image_size_mib, bar, pct, ev.entries_done, ev.entries_total)
		} else if pct >= 0 {
			line = fmt.bprintf(line_buf[:], "Building ext2 rootfs (%d MiB)  %d%%  (%d/%d entries)", ev.image_size_mib, pct, ev.entries_done, ev.entries_total)
		} else {
			line = fmt.bprintf(line_buf[:], "Building ext2 rootfs (%d MiB)  (%d entries)", ev.image_size_mib, ev.entries_done)
		}
		reporter_emit_inplace(r, line)

	case .Rootfs_Write_Start:
		sz := format_progress_bytes(sz1_buf[:], ev.bytes_total)
		line := fmt.bprintf(line_buf[:], "Writing rootfs cache (%s)...", sz)
		reporter_emit_inplace(r, line)

	case .Rootfs_Write_Done:
		sz := format_progress_bytes(sz1_buf[:], ev.bytes_done)
		line := fmt.bprintf(line_buf[:], "Wrote rootfs cache (%s)", sz)
		reporter_emit_line(r, line)

	case .Push_Start:
		reporter_reset_layers(r, ev.total)
		if len(ev.canonical_ref) > 0 && ev.canonical_ref != ev.ref_input {
			line := fmt.bprintf(line_buf[:], "Pushing %s (%s)...", ev.ref_input, ev.canonical_ref)
			reporter_emit_line(r, line)
		} else {
			target := ev.canonical_ref if len(ev.canonical_ref) > 0 else ev.ref_input
			line := fmt.bprintf(line_buf[:], "Pushing %s...", target)
			reporter_emit_line(r, line)
		}

	case .Blob_Check:
		short := format_short_digest(ev.digest)
		if ev.blob_kind == .Config {
			line := fmt.bprintf(line_buf[:], "Config %s  Checking...", short)
			reporter_emit_inplace(r, line)
		} else {
			line := fmt.bprintf(line_buf[:], "Layer %d/%d %s  Checking...", ev.index + 1, max(ev.total, 1), short)
			reporter_emit_inplace(r, line)
		}

	case .Blob_Exists:
		if st := reporter_blob_state(r, ev); st != nil {
			if ev.blob_kind == .Layer && !st.finished {
				r.layers_done += 1
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			st.bytes_total = ev.bytes_total
		}
		short := format_short_digest(ev.digest)
		sz := format_progress_bytes(sz1_buf[:], ev.bytes_total)
		if ev.blob_kind == .Config {
			line := fmt.bprintf(line_buf[:], "Config %s  Already exists (%s)", short, sz)
			reporter_emit_line(r, line)
		} else {
			line := fmt.bprintf(line_buf[:], "Layer %d/%d %s  Layer already exists (%s)", ev.index + 1, max(ev.total, 1), short, sz)
			reporter_emit_line(r, line)
		}

	case .Blob_Upload_Start:
		now := reporter_now_ns(r)
		if st := reporter_blob_state(r, ev); st != nil {
			st.initialized = true
			st.active = true
			st.finished = false
			st.start_ns = now
			st.last_emit_ns = now
			st.last_emit_pct = -1
			st.last_emit_bytes = 0
			st.bytes_done = 0
			st.bytes_total = ev.bytes_total
		} else {
			r.phase_start_ns = now
			r.last_emit_ns = now
			r.last_emit_pct = -1
			r.last_emit_bytes = 0
		}
		short := format_short_digest(ev.digest)
		label := fmt.bprintf(lbl_buf[:], "Config %s", short) if ev.blob_kind == .Config else fmt.bprintf(lbl_buf[:], "Layer %d/%d %s", ev.index + 1, max(ev.total, 1), short)
		if r.is_tty && ev.bytes_total > 0 {
			bar := format_progress_bar(bar_buf[:], 0)
			tot := format_progress_bytes(sz1_buf[:], ev.bytes_total)
			line := fmt.bprintf(line_buf[:], "%s  %s 0 B / %s  0%%", label, bar, tot)
			reporter_emit_inplace(r, line)
		} else if ev.bytes_total > 0 {
			tot := format_progress_bytes(sz1_buf[:], ev.bytes_total)
			line := fmt.bprintf(line_buf[:], "%s  Pushing (%s)...", label, tot)
			reporter_emit_inplace(r, line)
		} else {
			line := fmt.bprintf(line_buf[:], "%s  Pushing...", label)
			reporter_emit_inplace(r, line)
		}

	case .Blob_Upload_Progress:
		now := reporter_now_ns(r)
		st := reporter_blob_state(r, ev)
		if st != nil {
			if !st.initialized {
				st.initialized = true
				st.start_ns = now
				st.last_emit_ns = now
				st.last_emit_pct = -1
				st.last_emit_bytes = 0
			}
			st.bytes_done = ev.bytes_done
			if ev.bytes_total > 0 do st.bytes_total = ev.bytes_total
		}
		last_ns := st.last_emit_ns if st != nil else r.last_emit_ns
		last_pct := st.last_emit_pct if st != nil else r.last_emit_pct
		last_bytes := st.last_emit_bytes if st != nil else r.last_emit_bytes
		start_ns := st.start_ns if st != nil else r.phase_start_ns

		pct := calc_progress_percent(ev.bytes_done, ev.bytes_total)
		should_emit := false
		if r.is_tty {
			should_emit = (now - last_ns >= reporter_tty_interval(r)) ||
				(ev.bytes_total > 0 && ev.bytes_done >= ev.bytes_total)
		} else {
			step := reporter_pipe_step(r)
			pct_crossed := pct >= 0 && pct < 100 &&
				((last_pct < 0 && pct >= step) || (last_pct >= 0 && pct >= last_pct + step))
			time_crossed := (now - last_ns >= reporter_pipe_interval(r)) &&
				ev.bytes_done > last_bytes &&
				(pct < 0 || pct < 100)
			should_emit = pct_crossed || time_crossed
		}
		if !should_emit {
			return
		}
		if st != nil {
			st.last_emit_ns = now
			st.last_emit_bytes = ev.bytes_done
			if pct >= 0 do st.last_emit_pct = pct
		} else {
			r.last_emit_ns = now
			r.last_emit_bytes = ev.bytes_done
			if pct >= 0 do r.last_emit_pct = pct
		}

		short := format_short_digest(ev.digest)
		label := fmt.bprintf(lbl_buf[:], "Config %s", short) if ev.blob_kind == .Config else fmt.bprintf(lbl_buf[:], "Layer %d/%d %s", ev.index + 1, max(ev.total, 1), short)
		done_s := format_progress_bytes(sz1_buf[:], ev.bytes_done)
		elapsed_ns := now - start_ns
		has_speed := elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && ev.bytes_done > 0
		spd_s := ""
		if has_speed {
			bps := f64(ev.bytes_done) / (f64(elapsed_ns) / 1_000_000_000.0)
			spd_s = format_progress_speed(spd_buf[:], bps)
		}
		line: string
		if pct >= 0 {
			tot_s := format_progress_bytes(sz2_buf[:], ev.bytes_total)
			if r.is_tty {
				bar := format_progress_bar(bar_buf[:], pct)
				if has_speed {
					line = fmt.bprintf(line_buf[:], "%s  %s %s / %s  %d%%  %s", label, bar, done_s, tot_s, pct, spd_s)
				} else {
					line = fmt.bprintf(line_buf[:], "%s  %s %s / %s  %d%%", label, bar, done_s, tot_s, pct)
				}
			} else {
				if has_speed {
					line = fmt.bprintf(line_buf[:], "%s  %s / %s  %d%%  %s", label, done_s, tot_s, pct, spd_s)
				} else {
					line = fmt.bprintf(line_buf[:], "%s  %s / %s  %d%%", label, done_s, tot_s, pct)
				}
			}
		} else {
			if has_speed {
				line = fmt.bprintf(line_buf[:], "%s  %s  %s", label, done_s, spd_s)
			} else {
				line = fmt.bprintf(line_buf[:], "%s  %s", label, done_s)
			}
		}
		reporter_emit_inplace(r, line)

	case .Blob_Uploaded:
		short := format_short_digest(ev.digest)
		sz := format_progress_bytes(sz1_buf[:], ev.bytes_done)
		now := reporter_now_ns(r)
		st := reporter_blob_state(r, ev)
		start_ns := st.start_ns if (st != nil && st.initialized) else r.phase_start_ns
		if st != nil {
			if ev.blob_kind == .Layer && !st.finished {
				r.layers_done += 1
			}
			st.active = false
			st.finished = true
			st.bytes_done = ev.bytes_done
			if ev.bytes_done > st.bytes_total do st.bytes_total = ev.bytes_done
		}
		label := fmt.bprintf(lbl_buf[:], "Config %s", short) if ev.blob_kind == .Config else fmt.bprintf(lbl_buf[:], "Layer %d/%d %s", ev.index + 1, max(ev.total, 1), short)
		elapsed_ns := now - start_ns
		has_speed := elapsed_ns >= PROGRESS_MIN_SPEED_ELAPSED_NS && ev.bytes_done > 0
		spd_s := ""
		if has_speed {
			bps := f64(ev.bytes_done) / (f64(elapsed_ns) / 1_000_000_000.0)
			spd_s = format_progress_speed(spd_buf[:], bps)
		}
		line: string
		if r.is_tty {
			bar := format_progress_bar(bar_buf[:], 100)
			if has_speed {
				line = fmt.bprintf(line_buf[:], "%s  %s %s  100%%  %s  Pushed", label, bar, sz, spd_s)
			} else {
				line = fmt.bprintf(line_buf[:], "%s  %s %s  100%%  Pushed", label, bar, sz)
			}
		} else {
			if has_speed {
				line = fmt.bprintf(line_buf[:], "%s  %s  100%%  %s  Pushed", label, sz, spd_s)
			} else {
				line = fmt.bprintf(line_buf[:], "%s  %s  100%%  Pushed", label, sz)
			}
		}
		reporter_emit_line(r, line)

	case .Manifest_Push_Start:
		short := format_short_digest(ev.digest)
		line := fmt.bprintf(line_buf[:], "Pushing manifest %s...", short)
		reporter_emit_inplace(r, line)

	case .Manifest_Push_Done:
		short := format_short_digest(ev.digest)
		line := fmt.bprintf(line_buf[:], "Pushed manifest %s", short)
		reporter_emit_line(r, line)
	}
}
