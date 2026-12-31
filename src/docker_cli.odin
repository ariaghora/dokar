package dokar

import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "core:slice"

import "oci"

DOKAR_VERSION :: "0.2.0"
DOKAR_API_VERSION :: "1.44"
DOKAR_MIN_API_VERSION :: "1.24"

PS_CLI_Options :: struct {
	all:       bool,
	quiet:     bool,
	no_trunc:  bool,
	has_last:  bool,
	last_n:    int,
	format:    string,
	filters:   [dynamic]Filter_KV,
	show_help: bool,
	err_msg:   string,
}

Stop_CLI_Options :: struct {
	timeout_seconds: int,
	targets:         [dynamic]string,
	show_help:       bool,
	err_msg:         string,
}

Kill_CLI_Options :: struct {
	sig:       posix.Signal,
	targets:   [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Inspect_Mode :: enum {
	Auto,
	Container_Only,
	Image_Only,
	Volume_Only,
	Network_Only,
}

Inspect_CLI_Options :: struct {
	mode:      Inspect_Mode,
	format:    string,
	targets:   [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Signal_Target_Outcome :: struct {
	target:  string,
	ok:      bool,
	err_msg: string,
}

Logs_CLI_Options :: struct {
	follow:     bool,
	timestamps: bool,
	tail_all:   bool,
	strip_ansi: bool,
	tail_lines: int,
	has_since:  bool,
	since_raw:  string,
	has_until:  bool,
	until_raw:  string,
	target:     string,
	show_help:  bool,
	err_msg:    string,
}

Wait_CLI_Options :: struct {
	targets:   [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Rm_CLI_Options :: struct {
	force:     bool,
	targets:   [dynamic]string,
	show_help: bool,
	err_msg:   string,
}

Info_CLI_Options :: struct {
	format:    string,
	show_help: bool,
	err_msg:   string,
}

Version_CLI_Options :: struct {
	format:    string,
	show_help: bool,
	err_msg:   string,
}

Port_CLI_Options :: struct {
	target:       string,
	private_port: string,
	show_help:    bool,
	err_msg:      string,
}

Parsed_Port_Mapping :: struct {
	bind_ip:       string,
	host_port:     u16,
	has_host_port: bool,
	guest_port:    u16,
	proto:         string, // "tcp" or "udp"
}

Wait_Target_Outcome :: struct {
	target:    string,
	exit_code: int,
	ok:        bool,
	err_msg:   string,
}

destroy_stop_cli_options :: proc(opts: ^Stop_CLI_Options) {
	delete(opts.targets)
	opts.targets = nil
}

destroy_ps_cli_options :: proc(opts: ^PS_CLI_Options) {
	delete(opts.filters)
	opts.filters = nil
}

destroy_kill_cli_options :: proc(opts: ^Kill_CLI_Options) {
	delete(opts.targets)
	opts.targets = nil
}

destroy_inspect_cli_options :: proc(opts: ^Inspect_CLI_Options) {
	delete(opts.targets)
	opts.targets = nil
}

destroy_signal_outcomes :: proc(outcomes: []Signal_Target_Outcome, allocator := context.allocator) {
	for o in outcomes do delete(o.err_msg, allocator)
	delete(outcomes, allocator)
}

destroy_wait_cli_options :: proc(opts: ^Wait_CLI_Options) {
	delete(opts.targets)
	opts.targets = nil
}

destroy_rm_cli_options :: proc(opts: ^Rm_CLI_Options) {
	delete(opts.targets)
	opts.targets = nil
}

destroy_wait_outcomes :: proc(outcomes: []Wait_Target_Outcome, allocator := context.allocator) {
	for o in outcomes do delete(o.err_msg, allocator)
	delete(outcomes, allocator)
}

parse_logs_args :: proc(args: []string) -> (opts: Logs_CLI_Options, ok: bool) {
	opts.tail_all = true
	now_ns := time.to_unix_nanoseconds(time.now())
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-f", "--follow":
				if has_eq {
					opts.err_msg = arg
					return opts, false
				}
				opts.follow = true
			case "-t", "--timestamps":
				if has_eq {
					opts.err_msg = arg
					return opts, false
				}
				opts.timestamps = true
			case "-ft", "-tf":
				if has_eq {
					opts.err_msg = arg
					return opts, false
				}
				opts.follow = true
				opts.timestamps = true
			case "--strip-ansi":
				if has_eq {
					opts.err_msg = arg
					return opts, false
				}
				opts.strip_ansi = true
			case "--since":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--since requires a timestamp or relative duration"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if _, tok := parse_log_timestamp_spec(val, now_ns); !tok {
					opts.err_msg = "invalid --since value (expected RFC3339 timestamp, Unix seconds, or duration like 10m)"
					return opts, false
				}
				opts.has_since = true
				opts.since_raw = val
			case "--until":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--until requires a timestamp or relative duration"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if _, tok := parse_log_timestamp_spec(val, now_ns); !tok {
					opts.err_msg = "invalid --until value (expected RFC3339 timestamp, Unix seconds, or duration like 10m)"
					return opts, false
				}
				opts.has_until = true
				opts.until_raw = val
			case "--tail", "-n":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--tail (-n) requires a non-negative integer or 'all'"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				if val == "all" {
					opts.tail_all = true
					opts.tail_lines = 0
				} else {
					n, nok := strconv.parse_int(val)
					if !nok || n < 0 {
						opts.err_msg = "invalid --tail value (expected integer >= 0 or 'all')"
						return opts, false
					}
					opts.tail_all = false
					opts.tail_lines = n
				}
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		if len(opts.target) > 0 {
			opts.err_msg = "logs accepts exactly 1 container name or ID"
			return opts, false
		}
		opts.target = arg
	}
	if len(opts.target) == 0 {
		opts.err_msg = "logs requires a container name or ID"
		return opts, false
	}
	return opts, true
}

parse_wait_args :: proc(args: []string, allocator := context.allocator) -> (opts: Wait_CLI_Options, ok: bool) {
	opts.targets = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		if arg == "-h" || arg == "--help" {
			destroy_wait_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			destroy_wait_cli_options(&opts)
			opts.err_msg = arg
			return opts, false
		}
		append(&opts.targets, arg)
	}
	if len(opts.targets) == 0 {
		destroy_wait_cli_options(&opts)
		opts.err_msg = "wait requires at least 1 container name or ID"
		return opts, false
	}
	return opts, true
}

parse_rm_args :: proc(args: []string, allocator := context.allocator) -> (opts: Rm_CLI_Options, ok: bool) {
	opts.targets = make([dynamic]string, 0, len(args), allocator)
	for arg in args {
		if arg == "-h" || arg == "--help" {
			destroy_rm_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			switch arg {
			case "-f", "--force":
				opts.force = true
			case:
				destroy_rm_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.targets, arg)
	}
	if len(opts.targets) == 0 {
		destroy_rm_cli_options(&opts)
		opts.err_msg = "rm requires at least 1 container name or ID"
		return opts, false
	}
	return opts, true
}

parse_info_args :: proc(args: []string) -> (opts: Info_CLI_Options, ok: bool) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-f", "--format":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--format (-f) requires a format string"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.format = val
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		opts.err_msg = "info accepts no positional arguments"
		return opts, false
	}
	return opts, true
}

parse_version_args :: proc(args: []string) -> (opts: Version_CLI_Options, ok: bool) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-f", "--format":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						opts.err_msg = "--format (-f) requires a format string"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.format = val
			case:
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		opts.err_msg = "version accepts no positional arguments"
		return opts, false
	}
	return opts, true
}

parse_port_args :: proc(args: []string) -> (opts: Port_CLI_Options, ok: bool) {
	positional := 0
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			opts.err_msg = arg
			return opts, false
		}
		if positional == 0 {
			opts.target = arg
		} else if positional == 1 {
			opts.private_port = arg
		} else {
			opts.err_msg = "port accepts at most 2 arguments: <container> [private_port[/proto]]"
			return opts, false
		}
		positional += 1
	}
	if positional == 0 {
		opts.err_msg = "port requires at least 1 argument: <container> [private_port[/proto]]"
		return opts, false
	}
	return opts, true
}

@(private)
normalize_port_proto :: proc(raw: string) -> (proto: string, ok: bool) {
	if len(raw) == 0 {
		return "tcp", true
	}
	if strings.equal_fold(raw, "tcp") {
		return "tcp", true
	}
	if strings.equal_fold(raw, "udp") {
		return "udp", true
	}
	return "", false
}

// Parses `<port>[/<proto>]` for `dokar port <container> [private_port[/proto]]`.
parse_port_query :: proc(spec: string) -> (port: u16, proto: string, ok: bool) {
	if len(spec) == 0 {
		return 0, "", false
	}
	port_s := spec
	proto_s := ""
	if slash := strings.index_byte(spec, '/'); slash >= 0 {
		if strings.index_byte(spec[slash + 1:], '/') >= 0 {
			return 0, "", false
		}
		port_s = spec[:slash]
		proto_s = spec[slash + 1:]
		if len(proto_s) == 0 {
			return 0, "", false
		}
	}
	p, pok := parse_port_u16(port_s, false)
	if !pok {
		return 0, "", false
	}
	pr, prok := normalize_port_proto(proto_s)
	if !prok {
		return 0, "", false
	}
	return p, pr, true
}

// Parses a Docker `ps --filter publish=` / `expose=` specification:
// `<port>[/<proto>]` or `<start>-<end>[/<proto>]` (default proto: tcp, colons disallowed).
parse_port_filter_spec :: proc(raw: string) -> (start_port: u16, end_port: u16, proto: string, ok: bool) {
	if len(raw) == 0 || strings.index_byte(raw, ':') >= 0 {
		return 0, 0, "", false
	}
	port_part := raw
	proto_part := ""
	if slash := strings.index_byte(raw, '/'); slash >= 0 {
		if strings.index_byte(raw[slash + 1:], '/') >= 0 {
			return 0, 0, "", false
		}
		port_part = raw[:slash]
		proto_part = raw[slash + 1:]
		if len(proto_part) == 0 {
			return 0, 0, "", false
		}
	}
	pr, prok := normalize_port_proto(proto_part)
	if !prok {
		return 0, 0, "", false
	}
	if dash := strings.index_byte(port_part, '-'); dash >= 0 {
		if strings.index_byte(port_part[dash + 1:], '-') >= 0 {
			return 0, 0, "", false
		}
		p1, ok1 := parse_port_u16(port_part[:dash], false)
		p2, ok2 := parse_port_u16(port_part[dash + 1:], false)
		if !ok1 || !ok2 || p1 > p2 {
			return 0, 0, "", false
		}
		return p1, p2, pr, true
	}
	p, pok := parse_port_u16(port_part, false)
	if !pok {
		return 0, 0, "", false
	}
	return p, p, pr, true
}

// Parses a Container_Record.ports entry such as "0.0.0.0:8080->80/tcp",
// "127.0.0.1:9000->53/udp", ":8080->80/tcp", "8080->80", "0.0.0.0:8080:80/tcp", or "80/tcp".
parse_container_port_entry :: proc(raw: string) -> (m: Parsed_Port_Mapping, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return {}, false
	}
	if arrow := strings.index(s, "->"); arrow >= 0 {
		left := s[:arrow]
		right := s[arrow + 2:]
		gp, pr, gok := parse_port_query(right)
		if !gok {
			return {}, false
		}
		bind_ip := "0.0.0.0"
		host_s := left
		if colon := strings.last_index_byte(left, ':'); colon >= 0 {
			ip_part := left[:colon]
			if len(ip_part) > 0 {
				bind_ip = ip_part
			}
			host_s = left[colon + 1:]
		}
		hp, hok := parse_port_u16(host_s, false)
		if !hok {
			return {}, false
		}
		return Parsed_Port_Mapping{
			bind_ip       = bind_ip,
			host_port     = hp,
			has_host_port = true,
			guest_port    = gp,
			proto         = pr,
		}, true
	}
	// Fallback: "ip:host:guest[/proto]" or "host:guest[/proto]"
	if colon := strings.last_index_byte(s, ':'); colon >= 0 {
		gp, pr, gok := parse_port_query(s[colon + 1:])
		if !gok {
			return {}, false
		}
		left := s[:colon]
		bind_ip := "0.0.0.0"
		host_s := left
		if ip_colon := strings.last_index_byte(left, ':'); ip_colon >= 0 {
			ip_part := left[:ip_colon]
			if len(ip_part) > 0 {
				bind_ip = ip_part
			}
			host_s = left[ip_colon + 1:]
		}
		hp, hok := parse_port_u16(host_s, false)
		if !hok {
			return {}, false
		}
		return Parsed_Port_Mapping{
			bind_ip       = bind_ip,
			host_port     = hp,
			has_host_port = true,
			guest_port    = gp,
			proto         = pr,
		}, true
	}
	// Exposed-only entry: "80/tcp" or "80"
	gp, pr, gok := parse_port_query(s)
	if !gok {
		return {}, false
	}
	return Parsed_Port_Mapping{
		bind_ip       = "0.0.0.0",
		has_host_port = false,
		guest_port    = gp,
		proto         = pr,
	}, true
}

format_container_ports_in_dir :: proc(
	containers_dir: string,
	target: string,
	private_port: string = "",
	alive_fn: PID_Alive_Fn = is_pid_alive,
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	recs := list_all_containers_with(containers_dir, alive_fn, allocator)
	defer destroy_container_records(recs, allocator)

	idx, status := resolve_container_target(recs, target)
	if status != .Found {
		if status == .Ambiguous {
			return "", fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator), false
		}
		return "", fmt.aprintf("No such container: %s", target, allocator = allocator), false
	}

	rec := recs[idx]
	if container_effective_status(rec) != "running" {
		return "", fmt.aprintf("container '%s' is not running", target, allocator = allocator), false
	}

	sb := strings.builder_make(allocator)
	if len(private_port) == 0 {
		for entry in rec.ports {
			if m, mok := parse_container_port_entry(entry); mok && m.has_host_port {
				fmt.sbprintf(&sb, "%d/%s -> %s:%d\n", m.guest_port, m.proto, m.bind_ip, m.host_port)
			}
		}
		return strings.to_string(sb), "", true
	}

	q_port, q_proto, qok := parse_port_query(private_port)
	if !qok {
		strings.builder_destroy(&sb)
		return "", fmt.aprintf("invalid port specification '%s' (expected <port>[/tcp|/udp])", private_port, allocator = allocator), false
	}

	matched := 0
	for entry in rec.ports {
		if m, mok := parse_container_port_entry(entry); mok && m.has_host_port {
			if m.guest_port == q_port && m.proto == q_proto {
				fmt.sbprintf(&sb, "%s:%d\n", m.bind_ip, m.host_port)
				matched += 1
			}
		}
	}
	if matched == 0 {
		strings.builder_destroy(&sb)
		return "", fmt.aprintf("No public port '%d/%s' published for %s", q_port, q_proto, target, allocator = allocator), false
	}
	return strings.to_string(sb), "", true
}

slice_tail_lines :: proc(data: []u8, n: int) -> []u8 {
	if n <= 0 || len(data) == 0 {
		return data[len(data):]
	}
	end := len(data)
	if data[end - 1] == '\n' {
		end -= 1
	}
	lines := 0
	for i := end - 1; i >= 0; i -= 1 {
		if data[i] == '\n' {
			lines += 1
			if lines == n {
				return data[i + 1:]
			}
		}
	}
	return data
}

@(private)
days_from_civil :: proc(y_in: i64, m: i64, d: i64) -> i64 {
	// Howard Hinnant's civil-to-days algorithm (inverse of civil-from-days).
	y := y_in - (1 if m <= 2 else 0)
	era := (y if y >= 0 else y - 399) / 400
	yoe := y - era * 400
	mp := m + (-3 if m > 2 else 9)
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

@(private)
is_leap_year :: proc(y: i64) -> bool {
	return (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

@(private)
days_in_month :: proc(y: i64, m: i64) -> i64 {
	switch m {
	case 1, 3, 5, 7, 8, 10, 12:
		return 31
	case 4, 6, 9, 11:
		return 30
	case 2:
		return 29 if is_leap_year(y) else 28
	}
	return 0
}

@(private)
parse_fixed_digits :: proc(s: string) -> (val: i64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	acc: i64 = 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		acc = acc * 10 + i64(ch - '0')
	}
	return acc, true
}

// Parses an RFC3339 / RFC3339Nano / ISO-8601 date or timestamp into UTC Unix nanoseconds.
// Accepts YYYY-MM-DD, YYYY-MM-DDTHH:MM:SS[.frac][Z|±HH:MM].
parse_rfc3339_to_unix_ns :: proc(s: string) -> (unix_ns: i64, ok: bool) {
	if len(s) < 10 {
		return 0, false
	}
	if s[4] != '-' || s[7] != '-' {
		return 0, false
	}
	y, yok := parse_fixed_digits(s[0:4])
	mo, mook := parse_fixed_digits(s[5:7])
	d, dok := parse_fixed_digits(s[8:10])
	if !yok || !mook || !dok || mo < 1 || mo > 12 {
		return 0, false
	}
	dim := days_in_month(y, mo)
	if d < 1 || d > dim {
		return 0, false
	}

	hh: i64 = 0
	mm: i64 = 0
	ss: i64 = 0
	nsec: i64 = 0
	tz_offset_sec: i64 = 0

	if len(s) > 10 {
		if len(s) < 19 || (s[10] != 'T' && s[10] != 't' && s[10] != ' ') || s[13] != ':' || s[16] != ':' {
			return 0, false
		}
		hh_v, hok := parse_fixed_digits(s[11:13])
		mm_v, mok := parse_fixed_digits(s[14:16])
		ss_v, sok := parse_fixed_digits(s[17:19])
		if !hok || !mok || !sok || hh_v > 23 || mm_v > 59 || ss_v > 59 {
			return 0, false
		}
		hh, mm, ss = hh_v, mm_v, ss_v

		pos := 19
		if pos < len(s) && s[pos] == '.' {
			pos += 1
			frac_start := pos
			for pos < len(s) && s[pos] >= '0' && s[pos] <= '9' {
				pos += 1
			}
			if pos == frac_start {
				return 0, false
			}
			digits := s[frac_start:pos]
			scale: i64 = 100_000_000
			for i := 0; i < len(digits) && scale > 0; i += 1 {
				nsec += i64(digits[i] - '0') * scale
				scale /= 10
			}
		}
		if pos < len(s) {
			if s[pos] == 'Z' || s[pos] == 'z' {
				pos += 1
				if pos != len(s) {
					return 0, false
				}
			} else if s[pos] == '+' || s[pos] == '-' {
				sign: i64 = 1 if s[pos] == '+' else -1
				rem := s[pos + 1:]
				if len(rem) != 5 || rem[2] != ':' {
					return 0, false
				}
				tzh, tzhok := parse_fixed_digits(rem[0:2])
				tzm, tzmok := parse_fixed_digits(rem[3:5])
				if !tzhok || !tzmok || tzh > 23 || tzm > 59 {
					return 0, false
				}
				tz_offset_sec = sign * (tzh * 3600 + tzm * 60)
			} else {
				return 0, false
			}
		}
	}

	days := days_from_civil(y, mo, d)
	total_sec := days * 86400 + hh * 3600 + mm * 60 + ss - tz_offset_sec
	return total_sec * 1_000_000_000 + nsec, true
}

// Parses Go-style relative durations with explicit unit suffixes (e.g. "42s", "10m", "1h30m", "500ms").
// Bare numbers without a unit are intentionally rejected so Unix timestamps parse unambiguously.
parse_log_relative_duration_ns :: proc(s: string) -> (dur_ns: i64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	has_unit := false
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch >= 0x80 {
			has_unit = true
			break
		}
	}
	if !has_unit {
		return 0, false
	}
	return parse_healthcheck_duration_ns(s)
}

// Parses a Docker `logs --since` / `--until` argument into UTC Unix nanoseconds:
//   - Unix epoch seconds (integer or decimal fractional seconds, e.g. "1700000000", "1700000000.5", "0")
//   - RFC3339 / RFC3339Nano / ISO-8601 date-time
//   - Go-style relative duration (e.g. "10m", "1h30m", "42s") subtracted from `now_ns`.
parse_log_timestamp_spec :: proc(raw: string, now_ns: i64) -> (unix_ns: i64, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return 0, false
	}
	// 1. Check pure Unix epoch seconds (digits, optional single '.').
	all_num := true
	dot_idx := -1
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch == '.' {
			if dot_idx >= 0 {
				all_num = false
				break
			}
			dot_idx = i
		} else if ch < '0' || ch > '9' {
			all_num = false
			break
		}
	}
	if all_num {
		sec_s := s if dot_idx < 0 else s[:dot_idx]
		if len(sec_s) == 0 {
			return 0, false
		}
		sec, sok := parse_fixed_digits(sec_s)
		if !sok {
			return 0, false
		}
		nsec: i64 = 0
		if dot_idx >= 0 {
			frac := s[dot_idx + 1:]
			if len(frac) == 0 {
				return 0, false
			}
			scale: i64 = 100_000_000
			for i := 0; i < len(frac) && scale > 0; i += 1 {
				nsec += i64(frac[i] - '0') * scale
				scale /= 10
			}
		}
		return sec * 1_000_000_000 + nsec, true
	}
	// 2. RFC3339 / ISO-8601 timestamp.
	if len(s) >= 10 && s[4] == '-' && s[7] == '-' {
		return parse_rfc3339_to_unix_ns(s)
	}
	// 3. Relative Go-style duration (relative to current host time).
	dur_ns, dok := parse_log_relative_duration_ns(s)
	if !dok {
		return 0, false
	}
	return now_ns - dur_ns, true
}

// Parses a leading "<RFC3339Nano> " prefix from a single log line if present.
// Plain untimestamped legacy lines return has_ts=false and payload=line unchanged.
split_timestamped_log_line :: proc(line: []u8) -> (ts_ns: i64, ts_prefix: string, payload: []u8, has_ts: bool) {
	if len(line) < 21 || line[4] != '-' || line[7] != '-' || (line[10] != 'T' && line[10] != 't') {
		return 0, "", line, false
	}
	max_scan := min(len(line), 40)
	sp := -1
	for i := 19; i < max_scan; i += 1 {
		if line[i] == ' ' {
			sp = i
			break
		}
	}
	if sp < 20 {
		return 0, "", line, false
	}
	prefix := string(line[:sp])
	parsed_ns, ok := parse_rfc3339_to_unix_ns(prefix)
	if !ok {
		return 0, "", line, false
	}
	return parsed_ns, prefix, line[sp + 1:], true
}

@(private)
file_mtime_unix_ns :: proc(path: string, allocator := context.allocator) -> (unix_ns: i64, ok: bool) {
	if len(path) == 0 {
		return 0, false
	}
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	st: posix.stat_t
	if posix.stat(cpath, &st) != .OK {
		return 0, false
	}
	return i64(st.st_mtim.tv_sec) * 1_000_000_000 + i64(st.st_mtim.tv_nsec), true
}

// Filters and formats container log bytes for `-t`/`--timestamps`, `--since`, `--until`, and `--tail`.
// Handles both timestamped companion/inline lines and legacy untimestamped plain console.log files cleanly.
filter_and_format_log_bytes :: proc(
	raw: []u8,
	show_timestamps: bool,
	has_since: bool,
	since_ns: i64,
	has_until: bool,
	until_ns: i64,
	tail_all: bool,
	tail_lines: int,
	fallback_ts_ns: i64 = 0,
	allocator := context.allocator,
) -> []u8 {
	if len(raw) == 0 {
		return nil
	}

	Parsed_Line :: struct {
		has_ts:    bool,
		ts_prefix: string,
		ts_ns:     i64,
		payload:   []u8,
	}

	kept := make([dynamic]Parsed_Line, 0, 32, allocator)
	defer delete(kept)

	pos := 0
	for pos < len(raw) {
		end := pos
		for end < len(raw) && raw[end] != '\n' {
			end += 1
		}
		if end < len(raw) {
			end += 1
		}
		line := raw[pos:end]
		pos = end

		ts_ns, ts_prefix, payload, has_ts := split_timestamped_log_line(line)
		eff_ts := ts_ns if has_ts else fallback_ts_ns
		if has_since && eff_ts < since_ns {
			continue
		}
		if has_until && eff_ts > until_ns {
			continue
		}
		append(&kept, Parsed_Line{
			has_ts    = has_ts,
			ts_prefix = ts_prefix,
			ts_ns     = eff_ts,
			payload   = payload,
		})
	}

	start_idx := 0
	if !tail_all {
		if tail_lines <= 0 {
			return nil
		}
		if len(kept) > tail_lines {
			start_idx = len(kept) - tail_lines
		}
	}

	fallback_prefix := ""
	if show_timestamps && fallback_ts_ns > 0 {
		fallback_prefix = format_unix_ns_rfc3339(fallback_ts_ns, allocator)
	}
	defer delete(fallback_prefix, allocator)

	out := make([dynamic]u8, 0, len(raw), allocator)
	for item in kept[start_idx:] {
		if show_timestamps {
			if item.has_ts {
				append(&out, ..transmute([]u8)item.ts_prefix)
				append(&out, ' ')
			} else if len(fallback_prefix) > 0 {
				append(&out, ..transmute([]u8)fallback_prefix)
				append(&out, ' ')
			}
		}
		append(&out, ..item.payload)
	}
	return out[:]
}

// Strips ANSI CSI/OSC/ESC sequences and dangerous C0/C1/BiDi override control characters
// while preserving '\n', '\r', and '\t'.
sanitize_log_bytes_strip_ansi :: proc(data: []u8, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(data), allocator)
	i := 0
	for i < len(data) {
		b := data[i]
		// ESC sequences
		if b == 0x1b {
			if i + 1 >= len(data) {
				i += 1
				continue
			}
			next := data[i + 1]
			if next == '[' {
				// CSI: ESC [ <param/intermediate>* <final 0x40..0x7E>
				i += 2
				for i < len(data) && !(data[i] >= 0x40 && data[i] <= 0x7e) {
					i += 1
				}
				if i < len(data) {
					i += 1
				}
				continue
			}
			if next == ']' || next == 'P' || next == 'X' || next == '^' || next == '_' {
				// OSC / DCS / SOS / PM / APC: terminated by BEL (0x07) or ST (ESC \)
				i += 2
				for i < len(data) {
					if data[i] == 0x07 {
						i += 1
						break
					}
					if data[i] == 0x1b && i + 1 < len(data) && data[i + 1] == '\\' {
						i += 2
						break
					}
					i += 1
				}
				continue
			}
			// Other 2-byte ESC sequence (e.g. ESC c, ESC ( B)
			i += 2
			if (next == '(' || next == ')' || next == '*' || next == '+') && i < len(data) {
				i += 1
			}
			continue
		}
		// 8-bit CSI (0x9B)
		if b == 0x9b {
			i += 1
			for i < len(data) && !(data[i] >= 0x40 && data[i] <= 0x7e) {
				i += 1
			}
			if i < len(data) {
				i += 1
			}
			continue
		}
		// UTF-8 C1 control block U+0080..U+009F (0xC2 0x80..0x9F)
		if b == 0xc2 && i + 1 < len(data) && data[i + 1] >= 0x80 && data[i + 1] <= 0x9f {
			i += 2
			continue
		}
		// UTF-8 BiDi override & isolate controls:
		// U+202A..U+202E (0xE2 0x80 0xAA..0xAE) and U+2066..U+2069 (0xE2 0x81 0xA6..0xA9)
		if b == 0xe2 && i + 2 < len(data) {
			if (data[i + 1] == 0x80 && data[i + 2] >= 0xaa && data[i + 2] <= 0xae) ||
			   (data[i + 1] == 0x81 && data[i + 2] >= 0xa6 && data[i + 2] <= 0xa9) {
				i += 3
				continue
			}
		}
		// Non-tab/newline/CR C0 control chars and DEL
		if (b < 0x20 && b != '\n' && b != '\r' && b != '\t') || b == 0x7f {
			i += 1
			continue
		}
		append(&out, b)
		i += 1
	}
	return out[:]
}

read_container_logs_in_dir_with_opts :: proc(
	containers_dir: string,
	opts: Logs_CLI_Options,
	now_ns: i64 = -1,
	allocator := context.allocator,
) -> (content: []u8, err_msg: string, ok: bool) {
	recs := list_all_containers(containers_dir, allocator)
	defer destroy_container_records(recs, allocator)

	idx, status := resolve_container_target(recs, opts.target)
	if status != .Found {
		if status == .Ambiguous {
			return nil, fmt.aprintf("multiple containers match prefix '%s'", opts.target, allocator = allocator), false
		}
		return nil, fmt.aprintf("No such container: %s", opts.target, allocator = allocator), false
	}

	rec := recs[idx]
	if len(rec.log_path) == 0 || !os.is_file(rec.log_path) {
		return nil, fmt.aprintf("no log file recorded for container '%s'", opts.target, allocator = allocator), false
	}

	need_ts_processing := opts.timestamps || opts.has_since || opts.has_until
	if !need_ts_processing {
		raw, rerr := os.read_entire_file(rec.log_path, allocator)
		if rerr != nil {
			return nil, fmt.aprintf("failed to read log file '%s': %v", rec.log_path, rerr, allocator = allocator), false
		}
		if opts.tail_all {
			if opts.strip_ansi {
				clean := sanitize_log_bytes_strip_ansi(raw, allocator)
				delete(raw, allocator)
				return clean, "", true
			}
			return raw, "", true
		}
		sliced := slice_tail_lines(raw, opts.tail_lines)
		out: []u8
		if opts.strip_ansi {
			out = sanitize_log_bytes_strip_ansi(sliced, allocator)
		} else {
			out = make([]u8, len(sliced), allocator)
			copy(out, sliced)
		}
		delete(raw, allocator)
		return out, "", true
	}

	eff_now := now_ns if now_ns >= 0 else time.to_unix_nanoseconds(time.now())
	since_ns: i64 = 0
	if opts.has_since {
		s, sok := parse_log_timestamp_spec(opts.since_raw, eff_now)
		if !sok {
			return nil, fmt.aprintf("invalid --since value '%s'", opts.since_raw, allocator = allocator), false
		}
		since_ns = s
	}
	until_ns: i64 = 0
	if opts.has_until {
		u, uok := parse_log_timestamp_spec(opts.until_raw, eff_now)
		if !uok {
			return nil, fmt.aprintf("invalid --until value '%s'", opts.until_raw, allocator = allocator), false
		}
		until_ns = u
	}

	ts_path := container_log_ts_path(rec.log_path, allocator)
	defer delete(ts_path, allocator)
	read_path := ts_path if (len(ts_path) > 0 && os.is_file(ts_path)) else rec.log_path

	raw, rerr := os.read_entire_file(read_path, allocator)
	if rerr != nil {
		return nil, fmt.aprintf("failed to read log file '%s': %v", read_path, rerr, allocator = allocator), false
	}
	defer delete(raw, allocator)

	fallback_ts_ns: i64 = 0
	if mtime_ns, mok := file_mtime_unix_ns(read_path, allocator); mok {
		fallback_ts_ns = mtime_ns
	} else if rec.created_unix > 0 {
		fallback_ts_ns = rec.created_unix * 1_000_000_000
	}

	formatted := filter_and_format_log_bytes(
		raw,
		opts.timestamps,
		opts.has_since,
		since_ns,
		opts.has_until,
		until_ns,
		opts.tail_all,
		opts.tail_lines,
		fallback_ts_ns,
		allocator,
	)
	if opts.strip_ansi {
		clean := sanitize_log_bytes_strip_ansi(formatted, allocator)
		delete(formatted, allocator)
		return clean, "", true
	}
	return formatted, "", true
}

read_container_logs_in_dir :: proc(
	containers_dir: string,
	target: string,
	tail_all: bool,
	tail_lines: int,
	allocator := context.allocator,
) -> (content: []u8, err_msg: string, ok: bool) {
	opts := Logs_CLI_Options{
		target     = target,
		tail_all   = tail_all,
		tail_lines = tail_lines,
	}
	return read_container_logs_in_dir_with_opts(containers_dir, opts, -1, allocator)
}

wait_containers_in_dir :: proc(
	containers_dir: string,
	targets: []string,
	allocator := context.allocator,
) -> (outcomes: []Wait_Target_Outcome, exit_code: int) {
	recs := list_all_containers(containers_dir, allocator)
	defer destroy_container_records(recs, allocator)

	out := make([]Wait_Target_Outcome, len(targets), allocator)
	had_error := false

	for target, i in targets {
		idx, status := resolve_container_target(recs, target)
		if status != .Found {
			msg: string
			if status == .Ambiguous {
				msg = fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator)
			} else {
				msg = fmt.aprintf("No such container: %s", target, allocator = allocator)
			}
			out[i] = Wait_Target_Outcome{target = target, ok = false, err_msg = msg}
			had_error = true
			continue
		}

		rec := recs[idx]
		if rec.status == "exited" {
			out[i] = Wait_Target_Outcome{target = target, exit_code = rec.exit_code, ok = true}
			continue
		}

		fname := fmt.aprintf("%s.json", rec.id, allocator = allocator)
		fpath := join_dir_file(containers_dir, fname, allocator)
		delete(fname, allocator)
		defer delete(fpath, allocator)

		for is_pid_alive(rec.pid) {
			if latest, lok := load_container_record(fpath, allocator); lok {
				is_exited := latest.status == "exited"
				destroy_container_record(&latest, allocator)
				if is_exited {
					break
				}
			}
			time.sleep(25 * time.Millisecond)
		}

		// Allow brief flush window for child to atomically update state file to "exited".
		final_code := 0
		for _ in 0 ..< 25 {
			if !os.is_file(fpath) {
				break
			}
			if latest, lok := load_container_record(fpath, allocator); lok {
				is_exited := latest.status == "exited"
				code := latest.exit_code
				destroy_container_record(&latest, allocator)
				if is_exited {
					final_code = code
					break
				}
			}
			time.sleep(10 * time.Millisecond)
		}

		out[i] = Wait_Target_Outcome{target = target, exit_code = final_code, ok = true}
	}

	return out, 1 if had_error else 0
}

rm_containers_in_dir :: proc(
	containers_dir: string,
	targets: []string,
	force: bool,
	allocator := context.allocator,
	verify_pid_fn: PID_Verify_Fn = verify_container_pid_for_signal,
) -> (outcomes: []Signal_Target_Outcome, exit_code: int) {
	recs := list_all_containers(containers_dir, allocator)
	defer destroy_container_records(recs, allocator)

	out := make([]Signal_Target_Outcome, len(targets), allocator)
	had_error := false

	for target, i in targets {
		idx, status := resolve_container_target(recs, target)
		if status != .Found {
			msg: string
			if status == .Ambiguous {
				msg = fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator)
			} else {
				msg = fmt.aprintf("No such container: %s", target, allocator = allocator)
			}
			out[i] = Signal_Target_Outcome{target = target, ok = false, err_msg = msg}
			had_error = true
			continue
		}

		rec := recs[idx]
		running := rec.status != "exited" && is_pid_alive(rec.pid)
		if running {
			if !force {
				out[i] = Signal_Target_Outcome{
					target  = target,
					ok      = false,
					err_msg = fmt.aprintf("cannot remove running container '%s': stop the container before attempting removal or force remove with -f", target, allocator = allocator),
				}
				had_error = true
				continue
			}
			verifier: PID_Verify_Fn = verify_pid_fn if verify_pid_fn != nil else PID_Verify_Fn(verify_container_pid_for_signal)
			if verifier(rec) {
				rc := posix.kill(posix.pid_t(rec.pid), .SIGTERM)
				if rc == .OK {
					if !wait_for_pid_exit(rec.pid, 2000, 25) {
						if verifier(rec) {
							_ = posix.kill(posix.pid_t(rec.pid), .SIGKILL)
							_ = wait_for_pid_exit(rec.pid, 500, 10)
						}
					}
				}
			}
		}

		remove_container_state_file(containers_dir, rec.id, allocator)
		cleanup_container_storage(containers_dir, rec, allocator)
		out[i] = Signal_Target_Outcome{target = target, ok = true}
	}

	return out, 1 if had_error else 0
}

parse_ps_args :: proc(args: []string, allocator := context.allocator) -> (opts: PS_CLI_Options, ok: bool) {
	opts.filters.allocator = allocator
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_ps_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		switch arg {
		case "-a", "--all":
			opts.all = true
			continue
		case "-q", "--quiet":
			opts.quiet = true
			continue
		case "-aq", "-qa":
			opts.all = true
			opts.quiet = true
			continue
		case "--no-trunc":
			opts.no_trunc = true
			continue
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-n", "--last":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "--last (-n) requires a non-negative integer"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				n, nok := strconv.parse_int(val)
				if !nok || n < 0 {
					destroy_ps_cli_options(&opts)
					opts.err_msg = "invalid --last (-n) value (expected integer >= 0)"
					return opts, false
				}
				opts.has_last = true
				opts.last_n = n
			case "--format":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "--format requires a format string"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.format = val
			case "-f", "--filter":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "--filter (-f) requires a key=value filter"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				kv, kv_ok := parse_filter_kv(val)
				if !kv_ok {
					destroy_ps_cli_options(&opts)
					opts.err_msg = "invalid --filter value (expected key=value)"
					return opts, false
				}
				switch kv.key {
				case "id", "ancestor", "volume", "network", "label":
					// accepted
				case "name":
					_, rx_ok := regex_search(kv.val, "", allocator)
					if !rx_ok {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "invalid regex pattern in name filter"
						return opts, false
					}
				case "status":
					if kv.val != "created" && kv.val != "running" && kv.val != "exited" {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "invalid status filter (expected created, running, or exited)"
						return opts, false
					}
				case "exited":
					_, eok := strconv.parse_int(kv.val)
					if !eok {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "invalid exited filter (expected integer exit code)"
						return opts, false
					}
				case "health":
					if kv.val != "starting" && kv.val != "healthy" && kv.val != "unhealthy" && kv.val != "none" {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "invalid health filter (expected starting, healthy, unhealthy, or none)"
						return opts, false
					}
				case "publish", "expose":
					if _, _, _, pok := parse_port_filter_spec(kv.val); !pok {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "invalid publish/expose filter (expected <port[-end]>[/tcp|/udp])"
						return opts, false
					}
				case "before", "since":
					if len(kv.val) == 0 {
						destroy_ps_cli_options(&opts)
						opts.err_msg = "ps filter value cannot be empty"
						return opts, false
					}
				case:
					destroy_ps_cli_options(&opts)
					opts.err_msg = "unsupported ps filter key (supported: id, name, status, ancestor, exited, volume, network, label, health, publish, expose, before, since)"
					return opts, false
				}
				append(&opts.filters, kv)
			case:
				destroy_ps_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		destroy_ps_cli_options(&opts)
		opts.err_msg = arg
		return opts, false
	}
	return opts, true
}

parse_stop_args :: proc(args: []string, allocator := context.allocator) -> (opts: Stop_CLI_Options, ok: bool) {
	opts.timeout_seconds = 10
	opts.targets = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_stop_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-t", "--time", "--timeout":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_stop_cli_options(&opts)
						opts.err_msg = "--time (-t) requires seconds (integer >= 0)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				secs, sok := strconv.parse_int(val)
				if !sok || secs < 0 {
					destroy_stop_cli_options(&opts)
					opts.err_msg = "invalid --time value (expected integer >= 0)"
					return opts, false
				}
				opts.timeout_seconds = secs
			case:
				destroy_stop_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.targets, arg)
	}
	if len(opts.targets) == 0 {
		destroy_stop_cli_options(&opts)
		opts.err_msg = "stop requires at least 1 container name or ID"
		return opts, false
	}
	return opts, true
}

parse_signal_spec :: proc(s: string) -> (posix.Signal, bool) {
	if len(s) == 0 {
		return .NONE, false
	}
	up := strings.to_upper(s, context.temp_allocator)
	switch up {
	case "KILL", "SIGKILL", "9":
		return .SIGKILL, true
	case "TERM", "SIGTERM", "15":
		return .SIGTERM, true
	case "INT", "SIGINT", "2":
		return .SIGINT, true
	case "HUP", "SIGHUP", "1":
		return .SIGHUP, true
	}
	return .NONE, false
}

parse_kill_args :: proc(args: []string, allocator := context.allocator) -> (opts: Kill_CLI_Options, ok: bool) {
	opts.sig = .SIGKILL
	opts.targets = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_kill_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "-s", "--signal":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_kill_cli_options(&opts)
						opts.err_msg = "--signal (-s) requires a signal (KILL, TERM, INT, HUP, or number)"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				sig, sok := parse_signal_spec(val)
				if !sok {
					destroy_kill_cli_options(&opts)
					opts.err_msg = "unsupported --signal value (supported: KILL/9, TERM/15, INT/2, HUP/1)"
					return opts, false
				}
				opts.sig = sig
			case:
				destroy_kill_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.targets, arg)
	}
	if len(opts.targets) == 0 {
		destroy_kill_cli_options(&opts)
		opts.err_msg = "kill requires at least 1 container name or ID"
		return opts, false
	}
	return opts, true
}

parse_inspect_args :: proc(
	args: []string,
	default_mode := Inspect_Mode.Auto,
	allocator := context.allocator,
) -> (opts: Inspect_CLI_Options, ok: bool) {
	opts.mode = default_mode
	opts.targets = make([dynamic]string, 0, len(args), allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			destroy_inspect_cli_options(&opts)
			opts.show_help = true
			return opts, true
		}
		if strings.has_prefix(arg, "-") {
			flag, inline_val, has_eq := split_flag_eq(arg)
			switch flag {
			case "--type":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_inspect_cli_options(&opts)
						opts.err_msg = "--type requires 'container', 'image', 'volume', or 'network'"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				switch val {
				case "container":
					opts.mode = .Container_Only
				case "image":
					opts.mode = .Image_Only
				case "volume":
					opts.mode = .Volume_Only
				case "network":
					opts.mode = .Network_Only
				case:
					destroy_inspect_cli_options(&opts)
					opts.err_msg = "invalid --type value (expected 'container', 'image', 'volume', or 'network')"
					return opts, false
				}
			case "-f", "--format":
				val := inline_val
				if !has_eq {
					if i + 1 >= len(args) {
						destroy_inspect_cli_options(&opts)
						opts.err_msg = "--format (-f) requires a format string"
						return opts, false
					}
					i += 1
					val = args[i]
				}
				opts.format = val
			case:
				destroy_inspect_cli_options(&opts)
				opts.err_msg = arg
				return opts, false
			}
			continue
		}
		append(&opts.targets, arg)
	}
	if len(opts.targets) == 0 {
		destroy_inspect_cli_options(&opts)
		opts.err_msg = "inspect requires at least 1 container or image target"
		return opts, false
	}
	return opts, true
}

@(private)
format_relative_span :: proc(elapsed: i64, allocator := context.allocator) -> string {
	secs := max(elapsed, 0)
	if secs < 1 {
		return strings.clone("Less than a second", allocator)
	}
	if secs == 1 {
		return strings.clone("1 second", allocator)
	}
	if secs < 60 {
		return fmt.aprintf("%d seconds", secs, allocator = allocator)
	}
	mins := secs / 60
	if mins == 1 {
		return strings.clone("About a minute", allocator)
	}
	if mins < 60 {
		return fmt.aprintf("%d minutes", mins, allocator = allocator)
	}
	hours := mins / 60
	if hours == 1 {
		return strings.clone("About an hour", allocator)
	}
	if hours < 24 {
		return fmt.aprintf("%d hours", hours, allocator = allocator)
	}
	days := hours / 24
	if days == 1 {
		return strings.clone("1 day", allocator)
	}
	return fmt.aprintf("%d days", days, allocator = allocator)
}

@(private)
format_quoted_command :: proc(cmd: string, no_trunc: bool, allocator := context.allocator) -> string {
	if no_trunc || len(cmd) <= 20 {
		return fmt.aprintf(`"%s"`, cmd, allocator = allocator)
	}
	return fmt.aprintf(`"%s..."`, cmd[:17], allocator = allocator)
}

@(private)
container_effective_status :: proc(rec: Container_Record) -> string {
	if rec.status == "exited" {
		return "exited"
	}
	if rec.status == "created" {
		return "created"
	}
	return "running"
}

ps_should_include_all :: proc(opts: PS_CLI_Options) -> bool {
	if opts.all || opts.has_last {
		return true
	}
	for f in opts.filters {
		if f.key == "exited" {
			return true
		}
		if f.key == "status" && (f.val == "exited" || f.val == "created") {
			return true
		}
	}
	return false
}

@(private)
ps_has_anchor_filter :: proc(opts: PS_CLI_Options) -> bool {
	for f in opts.filters {
		if f.key == "before" || f.key == "since" {
			return true
		}
	}
	return false
}

@(private)
container_created_before :: proc(a, b: Container_Record) -> bool {
	return a.id != b.id && (a.created_unix < b.created_unix || (a.created_unix == b.created_unix && a.id < b.id))
}

@(private)
container_created_since :: proc(a, b: Container_Record) -> bool {
	return a.id != b.id && (a.created_unix > b.created_unix || (a.created_unix == b.created_unix && a.id > b.id))
}

@(private)
split_normalized_image_ref :: proc(raw: string) -> (repo: string, tag: string, has_tag: bool) {
	s := raw
	if strings.has_prefix(s, "docker.io/") {
		s = s[len("docker.io/"):]
	}
	if strings.has_prefix(s, "library/") {
		s = s[len("library/"):]
	}
	if at := strings.index_byte(s, '@'); at >= 0 {
		s = s[:at]
	}
	last_slash := strings.last_index_byte(s, '/')
	last_colon := strings.last_index_byte(s, ':')
	if last_colon > last_slash {
		return s[:last_colon], s[last_colon + 1:], true
	}
	return s, "", false
}

@(private)
container_matches_ancestor :: proc(image: string, filter: string) -> bool {
	if len(filter) == 0 {
		return true
	}
	if image == filter {
		return true
	}
	if strings.has_prefix(filter, "sha256:") && strings.has_prefix(image, filter) {
		return true
	}
	img_repo, img_tag, img_has_tag := split_normalized_image_ref(image)
	flt_repo, flt_tag, flt_has_tag := split_normalized_image_ref(filter)
	if img_repo != flt_repo {
		return false
	}
	if !flt_has_tag {
		return true
	}
	eff_img_tag := img_tag if img_has_tag else "latest"
	return eff_img_tag == flt_tag
}

@(private)
container_matches_filter_kv :: proc(rec: Container_Record, kv: Filter_KV, allocator := context.allocator) -> bool {
	switch kv.key {
	case "id":
		return strings.contains(rec.id, kv.val)
	case "name":
		if m, ok := regex_search(kv.val, rec.name, allocator); ok && m {
			return true
		}
		slash_name := fmt.aprintf("/%s", rec.name, allocator = allocator)
		defer delete(slash_name, allocator)
		if m, ok := regex_search(kv.val, slash_name, allocator); ok && m {
			return true
		}
		return false
	case "status":
		return container_effective_status(rec) == kv.val
	case "ancestor":
		return container_matches_ancestor(rec.image, kv.val)
	case "exited":
		code, ok := strconv.parse_int(kv.val)
		return ok && container_effective_status(rec) == "exited" && rec.exit_code == code
	case "volume":
		for m in rec.mounts {
			switch m.kind {
			case .Volume:
				if m.volume_name == kv.val || m.host_path == kv.val || m.guest_path == kv.val {
					return true
				}
			case .Bind, .Docker_Sock:
				if m.host_path == kv.val || m.guest_path == kv.val {
					return true
				}
			}
		}
		return false
	case "network":
		eff_net := rec.network_mode if len(rec.network_mode) > 0 else "default"
		if eff_net == kv.val {
			return true
		}
		if kv.val == "bridge" && is_default_bridge_mode(rec.network_mode) {
			return true
		}
		if len(rec.network_id) > 0 && (rec.network_id == kv.val || strings.has_prefix(rec.network_id, kv.val)) {
			return true
		}
		return false
	case "label":
		if eq := strings.index_byte(kv.val, '='); eq >= 0 {
			lkey := kv.val[:eq]
			lval := kv.val[eq + 1:]
			for l in rec.labels {
				if l.key == lkey && l.value == lval {
					return true
				}
			}
			return false
		}
		for l in rec.labels {
			if l.key == kv.val {
				return true
			}
		}
		return false
	case "health":
		if kv.val == "none" {
			return len(rec.health.status) == 0
		}
		return rec.health.status == kv.val
	case "publish":
		start_p, end_p, want_proto, pok := parse_port_filter_spec(kv.val)
		if !pok {
			return false
		}
		src := rec.ports if len(rec.ports) > 0 else rec.port_specs
		for entry in src {
			if m, mok := parse_container_port_entry(entry); mok && m.has_host_port {
				if m.proto == want_proto && m.host_port >= start_p && m.host_port <= end_p {
					return true
				}
			}
		}
		return false
	case "expose":
		start_p, end_p, want_proto, pok := parse_port_filter_spec(kv.val)
		if !pok {
			return false
		}
		src := rec.ports if len(rec.ports) > 0 else rec.port_specs
		for entry in src {
			if m, mok := parse_container_port_entry(entry); mok {
				if m.proto == want_proto && m.guest_port >= start_p && m.guest_port <= end_p {
					return true
				}
			}
		}
		return false
	}
	return false
}

container_matches_filters :: proc(rec: Container_Record, filters: []Filter_KV, allocator := context.allocator) -> bool {
	if len(filters) == 0 {
		return true
	}
	keys := [10]string{"id", "name", "status", "ancestor", "exited", "volume", "network", "health", "publish", "expose"}
	for k in keys {
		present := false
		matched := false
		for f in filters {
			if f.key != k {
				continue
			}
			present = true
			if !matched && container_matches_filter_kv(rec, f, allocator) {
				matched = true
			}
		}
		if present && !matched {
			return false
		}
	}
	// Per Docker CLI semantics, multiple `label` filters are ANDed together.
	for f in filters {
		if f.key == "label" && !container_matches_filter_kv(rec, f, allocator) {
			return false
		}
	}
	return true
}

// Evaluates all `ps` filters (including before=/since= anchors and -n/--last limiting)
// over a slice of candidate Container_Records. Returns shallow references into `recs`.
filter_ps_records :: proc(
	recs: []Container_Record,
	opts: PS_CLI_Options,
	enforce_live_filter: bool = false,
	allocator := context.allocator,
) -> (matched: []Container_Record, err_msg: string, ok: bool) {
	before_anchors := make([dynamic]Container_Record, 0, 2, allocator)
	defer delete(before_anchors)
	since_anchors := make([dynamic]Container_Record, 0, 2, allocator)
	defer delete(since_anchors)

	for f in opts.filters {
		if f.key == "before" {
			idx, st := resolve_container_target(recs, f.val)
			if st != .Found {
				if st == .Ambiguous {
					return nil, fmt.aprintf("multiple containers match prefix '%s'", f.val, allocator = allocator), false
				}
				return nil, fmt.aprintf("No such container: %s", f.val, allocator = allocator), false
			}
			append(&before_anchors, recs[idx])
		} else if f.key == "since" {
			idx, st := resolve_container_target(recs, f.val)
			if st != .Found {
				if st == .Ambiguous {
					return nil, fmt.aprintf("multiple containers match prefix '%s'", f.val, allocator = allocator), false
				}
				return nil, fmt.aprintf("No such container: %s", f.val, allocator = allocator), false
			}
			append(&since_anchors, recs[idx])
		}
	}

	kept := make([dynamic]Container_Record, 0, len(recs), allocator)
	include_all := ps_should_include_all(opts)
	for r in recs {
		if enforce_live_filter && !include_all && container_effective_status(r) != "running" {
			continue
		}
		if len(before_anchors) > 0 {
			b_ok := false
			for a in before_anchors {
				if container_created_before(r, a) {
					b_ok = true
					break
				}
			}
			if !b_ok do continue
		}
		if len(since_anchors) > 0 {
			s_ok := false
			for a in since_anchors {
				if container_created_since(r, a) {
					s_ok = true
					break
				}
			}
			if !s_ok do continue
		}
		if !container_matches_filters(r, opts.filters[:], allocator) {
			continue
		}
		append(&kept, r)
	}

	if opts.has_last {
		slice.sort_by(kept[:], proc(a, b: Container_Record) -> bool {
			if a.created_unix != b.created_unix {
				return a.created_unix > b.created_unix
			}
			return a.id > b.id
		})
		if len(kept) > opts.last_n {
			resize(&kept, opts.last_n)
		}
	}
	return kept[:], "", true
}

list_ps_containers_checked :: proc(
	containers_dir: string,
	opts: PS_CLI_Options,
	allocator := context.allocator,
) -> (recs: []Container_Record, err_msg: string, ok: bool) {
	need_all := ps_should_include_all(opts) || ps_has_anchor_filter(opts)
	raw := list_all_containers(containers_dir, allocator) if need_all else list_live_containers(containers_dir, allocator)
	if len(opts.filters) == 0 && !opts.has_last {
		return raw, "", true
	}
	kept, emsg, fok := filter_ps_records(raw, opts, need_all && !ps_should_include_all(opts), allocator)
	if !fok {
		destroy_container_records(raw, allocator)
		return nil, emsg, false
	}
	// Destroy any unkept records from `raw` while preserving ownership of kept records.
	for &r in raw {
		is_kept := false
		for kr in kept {
			if kr.id == r.id {
				is_kept = true
				break
			}
		}
		if !is_kept {
			destroy_container_record(&r, allocator)
		}
	}
	delete(raw, allocator)
	return kept, "", true
}

list_ps_containers :: proc(
	containers_dir: string,
	opts: PS_CLI_Options,
	allocator := context.allocator,
) -> []Container_Record {
	recs, emsg, ok := list_ps_containers_checked(containers_dir, opts, allocator)
	if !ok {
		delete(emsg, allocator)
		return nil
	}
	return recs
}

@(private)
ps_table_headers :: proc(alloc: mem.Allocator) -> map[string]string {
	m := make(map[string]string, 16, alloc)
	m["ID"] = "CONTAINER ID"
	m["Image"] = "IMAGE"
	m["Command"] = "COMMAND"
	m["CreatedAt"] = "CREATED AT"
	m["RunningFor"] = "CREATED"
	m["Status"] = "STATUS"
	m["State"] = "STATE"
	m["Ports"] = "PORTS"
	m["Names"] = "NAMES"
	m["Networks"] = "NETWORKS"
	m["Mounts"] = "MOUNTS"
	m["Size"] = "SIZE"
	m["Labels"] = "LABELS"
	m["Label"] = "LABEL"
	m["LocalVolumes"] = "LOCAL VOLUMES"
	m["Platform"] = "PLATFORM"
	m["Architecture"] = "ARCHITECTURE"
	return m
}

@(private)
format_running_status_with_health :: proc(
	span: string,
	health_status: string,
	allocator := context.allocator,
) -> string {
	switch health_status {
	case "starting":
		return fmt.aprintf("Up %s (health: starting)", span, allocator = allocator)
	case "healthy":
		return fmt.aprintf("Up %s (healthy)", span, allocator = allocator)
	case "unhealthy":
		return fmt.aprintf("Up %s (unhealthy)", span, allocator = allocator)
	}
	return fmt.aprintf("Up %s", span, allocator = allocator)
}

@(private)
build_ps_row_json :: proc(
	r: Container_Record,
	no_trunc: bool,
	now_unix: i64,
	alloc: mem.Allocator,
) -> json.Value {
	eff_state := container_effective_status(r)
	elapsed := now_unix - r.created_unix
	span := format_relative_span(elapsed, alloc)
	running_for := fmt.aprintf("%s ago", span, allocator = alloc)
	created_at := format_unix_rfc3339(r.created_unix, alloc)

	status_s: string
	ports_s: string
	if eff_state == "exited" {
		fin := r.finished_unix if r.finished_unix > 0 else r.created_unix
		fin_span := format_relative_span(now_unix - fin, alloc)
		status_s = fmt.aprintf("Exited (%d) %s ago", r.exit_code, fin_span, allocator = alloc)
		ports_s = ""
	} else if eff_state == "created" {
		status_s = "Created"
		ports_s = ""
	} else {
		status_s = format_running_status_with_health(span, r.health.status, alloc)
		ports_s = strings.join(r.ports, ", ", alloc) if len(r.ports) > 0 else ""
	}

	cmd_s := format_quoted_command(r.command, no_trunc, alloc)
	net_s := r.network_mode if len(r.network_mode) > 0 else "default"

	mounts_sb := strings.builder_make(alloc)
	local_vols := 0
	for m, mi in r.mounts {
		if mi > 0 do strings.write_byte(&mounts_sb, ',')
		switch m.kind {
		case .Volume:
			local_vols += 1
			strings.write_string(&mounts_sb, m.volume_name if len(m.volume_name) > 0 else m.host_path)
		case .Bind, .Docker_Sock:
			strings.write_string(&mounts_sb, m.host_path)
		}
	}
	mounts_s := strings.to_string(mounts_sb)
	local_vols_s := fmt.aprintf("%d", local_vols, allocator = alloc)

	obj := make(json.Object, 16, alloc)
	obj["ID"] = json.String(r.id)
	obj["Image"] = json.String(r.image)
	obj["Command"] = json.String(cmd_s)
	obj["CreatedAt"] = json.String(created_at)
	obj["RunningFor"] = json.String(running_for)
	obj["Status"] = json.String(status_s)
	obj["State"] = json.String(eff_state)
	obj["Ports"] = json.String(ports_s)
	obj["Names"] = json.String(r.name)
	obj["Networks"] = json.String(net_s)
	obj["Mounts"] = json.String(mounts_s)
	obj["Size"] = json.String("0B")
	labels_sb := strings.builder_make(alloc)
	for l, li in r.labels {
		if li > 0 do strings.write_byte(&labels_sb, ',')
		strings.write_string(&labels_sb, l.key)
		strings.write_byte(&labels_sb, '=')
		strings.write_string(&labels_sb, l.value)
	}
	obj["Labels"] = json.String(strings.to_string(labels_sb))
	obj["LocalVolumes"] = json.String(local_vols_s)
	eff_plat, _, eff_arch := container_effective_platform(r)
	obj["Platform"] = json.String(eff_plat)
	obj["Architecture"] = json.String(eff_arch)
	return obj
}

format_ps_output_checked :: proc(
	recs: []Container_Record,
	opts: PS_CLI_Options,
	now_unix: i64,
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	filtered, ferr, fok := filter_ps_records(recs, opts, false, allocator)
	if !fok {
		return "", ferr, false
	}
	defer delete(filtered, allocator)

	if len(opts.format) > 0 {
		tmpl, perr, pok := template_parse(opts.format, allocator)
		if !pok {
			return "", perr, false
		}
		defer template_destroy(&tmpl)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)

		headers := ps_table_headers(a)
		items := make([]json.Value, len(filtered), a)
		label_maps := make([]map[string]string, len(filtered), a)
		for r, i in filtered {
			items[i] = build_ps_row_json(r, opts.no_trunc, now_unix, a)
			if len(r.labels) > 0 {
				lm := make(map[string]string, len(r.labels), a)
				for l in r.labels {
					lm[l.key] = l.value
				}
				label_maps[i] = lm
			}
		}
		return template_render_items(&tmpl, items, headers, true, allocator, label_maps)
	}

	sb := strings.builder_make(allocator)

	if opts.quiet {
		for r in filtered {
			strings.write_string(&sb, r.id)
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb), "", true
	}

	Row :: struct {
		id:      string,
		image:   string,
		command: string,
		created: string,
		status:  string,
		ports:   string,
		name:    string,
	}

	rows := make([dynamic]Row, 0, len(filtered), allocator)
	defer {
		for r in rows {
			delete(r.command, allocator)
			delete(r.created, allocator)
			delete(r.status, allocator)
			delete(r.ports, allocator)
		}
		delete(rows)
	}

	w_id := len("CONTAINER ID")
	w_img := len("IMAGE")
	w_cmd := len("COMMAND")
	w_crt := len("CREATED")
	w_st := len("STATUS")
	w_prt := len("PORTS")

	for r in filtered {
		elapsed := now_unix - r.created_unix
		span := format_relative_span(elapsed, allocator)
		created := fmt.aprintf("%s ago", span, allocator = allocator)
		status: string
		ports_s: string
		eff_st := container_effective_status(r)
		if eff_st == "exited" {
			fin := r.finished_unix if r.finished_unix > 0 else r.created_unix
			fin_span := format_relative_span(now_unix - fin, allocator)
			status = fmt.aprintf("Exited (%d) %s ago", r.exit_code, fin_span, allocator = allocator)
			delete(fin_span, allocator)
			ports_s = strings.clone("", allocator)
		} else if eff_st == "created" {
			status = strings.clone("Created", allocator)
			ports_s = strings.clone("", allocator)
		} else {
			status = format_running_status_with_health(span, r.health.status, allocator)
			ports_s = strings.join(r.ports, ", ", allocator) if len(r.ports) > 0 else strings.clone("", allocator)
		}
		delete(span, allocator)

		cmd_s := format_quoted_command(r.command, opts.no_trunc, allocator)

		append(&rows, Row{
			id      = r.id,
			image   = r.image,
			command = cmd_s,
			created = created,
			status  = status,
			ports   = ports_s,
			name    = r.name,
		})
		if len(r.id) > w_id do w_id = len(r.id)
		if len(r.image) > w_img do w_img = len(r.image)
		if len(cmd_s) > w_cmd do w_cmd = len(cmd_s)
		if len(created) > w_crt do w_crt = len(created)
		if len(status) > w_st do w_st = len(status)
		if len(ports_s) > w_prt do w_prt = len(ports_s)
	}

	write_padded_col(&sb, "CONTAINER ID", w_id + 3)
	write_padded_col(&sb, "IMAGE", w_img + 3)
	write_padded_col(&sb, "COMMAND", w_cmd + 3)
	write_padded_col(&sb, "CREATED", w_crt + 3)
	write_padded_col(&sb, "STATUS", w_st + 3)
	write_padded_col(&sb, "PORTS", w_prt + 3)
	strings.write_string(&sb, "NAMES\n")

	for r in rows {
		write_padded_col(&sb, r.id, w_id + 3)
		write_padded_col(&sb, r.image, w_img + 3)
		write_padded_col(&sb, r.command, w_cmd + 3)
		write_padded_col(&sb, r.created, w_crt + 3)
		write_padded_col(&sb, r.status, w_st + 3)
		write_padded_col(&sb, r.ports, w_prt + 3)
		strings.write_string(&sb, r.name)
		strings.write_byte(&sb, '\n')
	}

	return strings.to_string(sb), "", true
}

format_ps_output :: proc(
	recs: []Container_Record,
	opts: PS_CLI_Options,
	now_unix: i64,
	allocator := context.allocator,
) -> string {
	out, err_msg, ok := format_ps_output_checked(recs, opts, now_unix, allocator)
	if !ok {
		delete(err_msg, allocator)
		return strings.clone("", allocator)
	}
	return out
}

@(private)
remove_container_state_file :: proc(containers_dir: string, id: string, allocator := context.allocator) {
	if !is_valid_container_id(id) {
		return
	}
	fname := fmt.aprintf("%s.json", id, allocator = allocator)
	defer delete(fname, allocator)
	fpath := join_dir_file(containers_dir, fname, allocator)
	defer delete(fpath, allocator)
	_ = os.remove(fpath)
}

@(private)
wait_for_pid_exit :: proc(pid: i32, max_wait_ms: i64, poll_ms: i64) -> bool {
	if !is_pid_alive(pid) {
		return true
	}
	if max_wait_ms <= 0 {
		return !is_pid_alive(pid)
	}
	start := time.tick_now()
	for {
		time.sleep(time.Duration(poll_ms) * time.Millisecond)
		if !is_pid_alive(pid) {
			return true
		}
		elapsed_ms := time.duration_nanoseconds(time.tick_since(start)) / 1_000_000
		if elapsed_ms >= max_wait_ms {
			return false
		}
	}
}

stop_containers_in_dir :: proc(
	containers_dir: string,
	targets: []string,
	timeout_seconds: int,
	allocator := context.allocator,
	verify_pid_fn: PID_Verify_Fn = verify_container_pid_for_signal,
) -> (outcomes: []Signal_Target_Outcome, exit_code: int) {
	recs := list_all_containers(containers_dir, allocator)
	defer destroy_container_records(recs, allocator)

	out := make([]Signal_Target_Outcome, len(targets), allocator)
	had_error := false

	for target, i in targets {
		idx, status := resolve_container_target(recs, target)
		if status != .Found {
			msg: string
			if status == .Ambiguous {
				msg = fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator)
			} else {
				msg = fmt.aprintf("No such container: %s", target, allocator = allocator)
			}
			out[i] = Signal_Target_Outcome{target = target, ok = false, err_msg = msg}
			had_error = true
			continue
		}

		rec := recs[idx]
		if rec.status == "exited" {
			if !rec.auto_rm && !rec.manually_stopped {
				_ = mark_container_manually_stopped(containers_dir, rec.id, true, allocator)
			}
			out[i] = Signal_Target_Outcome{target = target, ok = true}
			continue
		}
		if !rec.auto_rm {
			_ = mark_container_manually_stopped(containers_dir, rec.id, true, allocator)
		}

		verifier: PID_Verify_Fn = verify_pid_fn if verify_pid_fn != nil else PID_Verify_Fn(verify_container_pid_for_signal)
		if !verifier(rec) {
			out[i] = Signal_Target_Outcome{
				target  = target,
				ok      = false,
				err_msg = fmt.aprintf("refusing to signal container '%s' (pid %d): process identity mismatch (possible PID reuse)", target, rec.pid, allocator = allocator),
			}
			had_error = true
			continue
		}

		escalated_kill := false
		rc := posix.kill(posix.pid_t(rec.pid), .SIGTERM)
		if rc != .OK {
			err := posix.errno()
			if err != .ESRCH {
				out[i] = Signal_Target_Outcome{
					target  = target,
					ok      = false,
					err_msg = fmt.aprintf("failed to signal container '%s' (pid %d): %v", target, rec.pid, err, allocator = allocator),
				}
				had_error = true
				continue
			}
		} else {
			exited := wait_for_pid_exit(rec.pid, i64(timeout_seconds) * 1000, 25)
			if !exited {
				escalated_kill = true
				if verifier(rec) {
					_ = posix.kill(posix.pid_t(rec.pid), .SIGKILL)
					_ = wait_for_pid_exit(rec.pid, 500, 10)
				}
			}
		}

		if !rec.auto_rm {
			fname := fmt.aprintf("%s.json", rec.id, allocator = allocator)
			fpath := join_dir_file(containers_dir, fname, allocator)
			delete(fname, allocator)
			already_exited := false
			if latest, lok := load_container_record(fpath, allocator); lok {
				already_exited = latest.status == "exited"
				destroy_container_record(&latest, allocator)
			}
			delete(fpath, allocator)
			if !already_exited {
				sig_code := 137 if escalated_kill else 143
				_ = mark_container_exited(containers_dir, rec.id, sig_code, time.to_unix_seconds(time.now()), allocator)
			}
		} else {
			remove_container_state_file(containers_dir, rec.id, allocator)
			cleanup_container_storage(containers_dir, rec, allocator)
		}
		if len(rec.exec_sock_path) > 0 {
			_ = os.remove(rec.exec_sock_path)
		} else {
			sp := exec_sock_path_from_containers_dir(containers_dir, rec.id, allocator)
			_ = os.remove(sp)
			delete(sp, allocator)
		}
		out[i] = Signal_Target_Outcome{target = target, ok = true}
	}

	return out, 1 if had_error else 0
}

kill_containers_in_dir :: proc(
	containers_dir: string,
	targets: []string,
	sig: posix.Signal,
	allocator := context.allocator,
	verify_pid_fn: PID_Verify_Fn = verify_container_pid_for_signal,
) -> (outcomes: []Signal_Target_Outcome, exit_code: int) {
	recs := list_live_containers(containers_dir, allocator)
	defer destroy_container_records(recs, allocator)

	out := make([]Signal_Target_Outcome, len(targets), allocator)
	had_error := false

	for target, i in targets {
		idx, status := resolve_container_target(recs, target)
		if status != .Found {
			msg: string
			if status == .Ambiguous {
				msg = fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator)
			} else {
				msg = fmt.aprintf("No such container: %s", target, allocator = allocator)
			}
			out[i] = Signal_Target_Outcome{target = target, ok = false, err_msg = msg}
			had_error = true
			continue
		}

		rec := recs[idx]
		if !rec.auto_rm {
			_ = mark_container_manually_stopped(containers_dir, rec.id, true, allocator)
		}
		verifier: PID_Verify_Fn = verify_pid_fn if verify_pid_fn != nil else PID_Verify_Fn(verify_container_pid_for_signal)
		if !verifier(rec) {
			out[i] = Signal_Target_Outcome{
				target  = target,
				ok      = false,
				err_msg = fmt.aprintf("refusing to kill container '%s' (pid %d): process identity mismatch (possible PID reuse)", target, rec.pid, allocator = allocator),
			}
			had_error = true
			continue
		}
		rc := posix.kill(posix.pid_t(rec.pid), sig)
		if rc != .OK {
			err := posix.errno()
			if err != .ESRCH {
				out[i] = Signal_Target_Outcome{
					target  = target,
					ok      = false,
					err_msg = fmt.aprintf("failed to kill container '%s' (pid %d): %v", target, rec.pid, err, allocator = allocator),
				}
				had_error = true
				continue
			}
		}

		if wait_for_pid_exit(rec.pid, 250, 10) {
			if !rec.auto_rm {
				_ = mark_container_exited(containers_dir, rec.id, 128 + int(sig), time.to_unix_seconds(time.now()), allocator)
			} else {
				remove_container_state_file(containers_dir, rec.id, allocator)
				cleanup_container_storage(containers_dir, rec, allocator)
			}
			if len(rec.exec_sock_path) > 0 {
				_ = os.remove(rec.exec_sock_path)
			} else {
				sp := exec_sock_path_from_containers_dir(containers_dir, rec.id, allocator)
				_ = os.remove(sp)
				delete(sp, allocator)
			}
		}
		out[i] = Signal_Target_Outcome{target = target, ok = true}
	}

	return out, 1 if had_error else 0
}

// Converts Unix epoch seconds to RFC3339 UTC timestamp ("YYYY-MM-DDTHH:MM:SSZ").
@(private)
format_unix_rfc3339 :: proc(epoch: i64, allocator := context.allocator) -> string {
	secs_per_day :: i64(86400)
	z := epoch / secs_per_day
	rem := epoch % secs_per_day
	if rem < 0 {
		rem += secs_per_day
		z -= 1
	}
	// Howard Hinnant's civil-from-days algorithm.
	z += 719468
	era := (z if z >= 0 else z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + (3 if mp < 10 else -9)
	if m <= 2 {
		y += 1
	}
	hh := rem / 3600
	mm := (rem % 3600) / 60
	ss := rem % 60
	return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, hh, mm, ss, allocator = allocator)
}

@(private)
write_json_string_array :: proc(sb: ^strings.Builder, items: []string) {
	strings.write_byte(sb, '[')
	for item, i in items {
		if i > 0 {
			strings.write_string(sb, ", ")
		}
		write_json_escaped_string(sb, item)
	}
	strings.write_byte(sb, ']')
}

@(private)
append_container_inspect_json :: proc(sb: ^strings.Builder, rec: Container_Record, allocator := context.allocator) {
	created_iso := format_unix_rfc3339(rec.created_unix, allocator)
	defer delete(created_iso, allocator)

	cmd_parts: []string
	owns_cmd_parts := false
	if len(rec.argv) > 0 {
		cmd_parts = rec.argv
	} else {
		cmd_parts = strings.fields(rec.command, allocator)
		owns_cmd_parts = true
	}
	defer if owns_cmd_parts do delete(cmd_parts, allocator)

	name_with_slash := fmt.aprintf("/%s", rec.name, allocator = allocator)
	defer delete(name_with_slash, allocator)

	eff_status := container_effective_status(rec)
	is_running := eff_status == "running"
	eff_vcpus := rec.vcpus if rec.vcpus > 0 else 1
	finished_iso := format_unix_rfc3339(rec.finished_unix, allocator) if (!is_running && rec.finished_unix > 0) else strings.clone("0001-01-01T00:00:00Z", allocator)
	defer delete(finished_iso, allocator)

	eff_plat, _, eff_arch := container_effective_platform(rec)
	strings.write_string(sb, "  {\n")
	strings.write_string(sb, `    "Id": `)
	write_json_escaped_string(sb, rec.id)
	strings.write_string(sb, ",\n    \"Name\": ")
	write_json_escaped_string(sb, name_with_slash)
	strings.write_string(sb, ",\n    \"Platform\": ")
	write_json_escaped_string(sb, eff_plat)
	strings.write_string(sb, ",\n    \"Architecture\": ")
	write_json_escaped_string(sb, eff_arch)
	strings.write_string(sb, ",\n    \"Created\": ")
	write_json_escaped_string(sb, created_iso)
	fmt.sbprintf(sb, ",\n    \"RestartCount\": %d", rec.restart_count)
	strings.write_string(sb, ",\n    \"State\": {\n")
	fmt.sbprintf(sb, "      \"Status\": \"%s\",\n", eff_status)
	fmt.sbprintf(sb, "      \"Running\": %s,\n", "true" if is_running else "false")
	fmt.sbprintf(sb, "      \"Pid\": %d,\n", rec.pid if is_running else 0)
	fmt.sbprintf(sb, "      \"ExitCode\": %d,\n", rec.exit_code)
	strings.write_string(sb, `      "FinishedAt": `)
	write_json_escaped_string(sb, finished_iso)
	if len(rec.health.status) > 0 {
		strings.write_string(sb, ",\n      \"Health\": {\n        \"Status\": ")
		write_json_escaped_string(sb, rec.health.status)
		fmt.sbprintf(sb, ",\n        \"FailingStreak\": %d,\n        \"Log\": [", rec.health.failing_streak)
		if len(rec.health.log) > 0 {
			strings.write_byte(sb, '\n')
			for entry, li in rec.health.log {
				if li > 0 {
					strings.write_string(sb, ",\n")
				}
				strings.write_string(sb, "          {\n            \"Start\": ")
				write_json_escaped_string(sb, entry.start)
				strings.write_string(sb, ",\n            \"End\": ")
				write_json_escaped_string(sb, entry.end)
				fmt.sbprintf(sb, ",\n            \"ExitCode\": %d,\n            \"Output\": ", entry.exit_code)
				write_json_escaped_string(sb, entry.output)
				strings.write_string(sb, "\n          }")
			}
			strings.write_string(sb, "\n        ]\n")
		} else {
			strings.write_string(sb, "]\n")
		}
		strings.write_string(sb, "      }")
	}
	strings.write_string(sb, "\n")
	strings.write_string(sb, "    },\n")
	strings.write_string(sb, `    "Image": `)
	write_json_escaped_string(sb, rec.image)
	strings.write_string(sb, ",\n    \"Config\": {\n")
	strings.write_string(sb, `      "Cmd": `)
	write_json_string_array(sb, cmd_parts)
	strings.write_string(sb, ",\n      \"Env\": ")
	write_json_string_array(sb, rec.env)
	strings.write_string(sb, ",\n      \"WorkingDir\": ")
	write_json_escaped_string(sb, rec.workdir)
	strings.write_string(sb, ",\n      \"Hostname\": ")
	write_json_escaped_string(sb, rec.hostname)
	strings.write_string(sb, ",\n      \"User\": ")
	write_json_escaped_string(sb, rec.user)
	strings.write_string(sb, ",\n      \"Image\": ")
	write_json_escaped_string(sb, rec.image)
	if len(rec.labels) == 0 {
		strings.write_string(sb, ",\n      \"Labels\": {}")
	} else {
		strings.write_string(sb, ",\n      \"Labels\": {\n")
		for l, li in rec.labels {
			if li > 0 {
				strings.write_string(sb, ",\n")
			}
			strings.write_string(sb, "        ")
			write_json_escaped_string(sb, l.key)
			strings.write_string(sb, ": ")
			write_json_escaped_string(sb, l.value)
		}
		strings.write_string(sb, "\n      }")
	}
	if healthcheck_has_config(rec.healthcheck) {
		strings.write_string(sb, ",\n      \"Healthcheck\": {\n        \"Test\": ")
		if len(rec.healthcheck.test) > 0 {
			write_json_string_array(sb, rec.healthcheck.test)
		} else if rec.healthcheck.disabled {
			none_arr := [1]string{"NONE"}
			write_json_string_array(sb, none_arr[:])
		} else {
			write_json_string_array(sb, nil)
		}
		if rec.healthcheck.interval_ns > 0 {
			fmt.sbprintf(sb, ",\n        \"Interval\": %d", rec.healthcheck.interval_ns)
		}
		if rec.healthcheck.timeout_ns > 0 {
			fmt.sbprintf(sb, ",\n        \"Timeout\": %d", rec.healthcheck.timeout_ns)
		}
		if rec.healthcheck.start_period_ns > 0 {
			fmt.sbprintf(sb, ",\n        \"StartPeriod\": %d", rec.healthcheck.start_period_ns)
		}
		if rec.healthcheck.start_interval_ns > 0 {
			fmt.sbprintf(sb, ",\n        \"StartInterval\": %d", rec.healthcheck.start_interval_ns)
		}
		if rec.healthcheck.retries > 0 {
			fmt.sbprintf(sb, ",\n        \"Retries\": %d", rec.healthcheck.retries)
		}
		strings.write_string(sb, "\n      }")
	}
	strings.write_string(sb, "\n    },\n")
	strings.write_string(sb, "    \"HostConfig\": {\n")
	fmt.sbprintf(sb, "      \"Memory\": %d,\n", rec.mem_mib * 1024 * 1024)
	fmt.sbprintf(sb, "      \"NanoCpus\": %d,\n", u64(eff_vcpus) * 1_000_000_000)
	fmt.sbprintf(sb, "      \"ReadonlyRootfs\": %s,\n", "true" if rec.read_only else "false")
	strings.write_string(sb, `      "NetworkMode": `)
	write_json_escaped_string(sb, rec.network_mode)
	strings.write_string(sb, ",\n      \"PortBindings\": ")
	write_json_string_array(sb, rec.ports)
	strings.write_string(sb, ",\n      \"RestartPolicy\": {\n")
	strings.write_string(sb, "        \"Name\": ")
	write_json_escaped_string(sb, restart_policy_name(rec.restart_policy.kind))
	fmt.sbprintf(sb, ",\n        \"MaximumRetryCount\": %d\n", rec.restart_policy.max_retry_count)
	strings.write_string(sb, "      },\n      \"ExtraHosts\": ")
	write_json_string_array(sb, rec.extra_hosts)
	strings.write_string(sb, ",\n      \"Dns\": ")
	write_json_string_array(sb, rec.dns_servers)
	strings.write_string(sb, ",\n      \"CapAdd\": ")
	write_json_string_array(sb, rec.cap_add)
	strings.write_string(sb, ",\n      \"CapDrop\": ")
	write_json_string_array(sb, rec.cap_drop)
	if len(rec.tmpfs_specs) == 0 {
		strings.write_string(sb, ",\n      \"Tmpfs\": {}\n    },\n")
	} else {
		strings.write_string(sb, ",\n      \"Tmpfs\": {\n")
		for ts, ti in rec.tmpfs_specs {
			if ti > 0 {
				strings.write_string(sb, ",\n")
			}
			tpath := ts
			topts := ""
			if cidx := strings.index_byte(ts, ':'); cidx >= 0 {
				tpath = ts[:cidx]
				topts = ts[cidx + 1:]
			}
			strings.write_string(sb, "        ")
			write_json_escaped_string(sb, tpath)
			strings.write_string(sb, ": ")
			write_json_escaped_string(sb, topts)
		}
		strings.write_string(sb, "\n      }\n    },\n")
	}
	if len(rec.mounts) == 0 {
		strings.write_string(sb, "    \"Mounts\": [],\n")
	} else {
		strings.write_string(sb, "    \"Mounts\": [\n")
		for m, i in rec.mounts {
			if i > 0 {
				strings.write_string(sb, ",\n")
			}
			strings.write_string(sb, "      {\n")
			switch m.kind {
			case .Volume:
				strings.write_string(sb, "        \"Type\": \"volume\",\n")
				strings.write_string(sb, `        "Name": `)
				write_json_escaped_string(sb, m.volume_name)
				strings.write_string(sb, ",\n")
			case .Bind, .Docker_Sock:
				strings.write_string(sb, "        \"Type\": \"bind\",\n")
			}
			strings.write_string(sb, `        "Source": `)
			write_json_escaped_string(sb, m.host_path)
			strings.write_string(sb, ",\n        \"Destination\": ")
			write_json_escaped_string(sb, m.guest_path)
			if m.kind == .Volume {
				strings.write_string(sb, ",\n        \"Driver\": \"local\"")
			}
			fmt.sbprintf(sb, ",\n        \"Mode\": \"%s\",\n", "ro" if m.read_only else "rw")
			fmt.sbprintf(sb, "        \"RW\": %s\n", "false" if m.read_only else "true")
			strings.write_string(sb, "      }")
		}
		strings.write_string(sb, "\n    ],\n")
	}
	net_name := rec.network_mode if len(rec.network_mode) > 0 else "default"
	ip_addr := ""
	gateway := ""
	mac_addr := ""
	if is_running && net_name != "none" {
		ip_addr = rec.network_ip if len(rec.network_ip) > 0 else "10.0.2.15"
		gateway = rec.network_gateway if len(rec.network_gateway) > 0 else "10.0.2.2"
		mac_addr = rec.network_mac if len(rec.network_mac) > 0 else "52:54:00:12:34:56"
	}
	net_id := rec.network_id
	if len(net_id) == 0 {
		if net_name == "none" {
			net_id = BUILTIN_NONE_NETWORK_ID
		} else if is_default_bridge_mode(net_name) {
			net_id = BUILTIN_BRIDGE_NETWORK_ID
		}
	}
	strings.write_string(sb, "    \"NetworkSettings\": {\n")
	strings.write_string(sb, `      "IPAddress": `)
	write_json_escaped_string(sb, ip_addr)
	strings.write_string(sb, ",\n      \"Gateway\": ")
	write_json_escaped_string(sb, gateway)
	strings.write_string(sb, ",\n      \"MacAddress\": ")
	write_json_escaped_string(sb, mac_addr)
	strings.write_string(sb, ",\n      \"Networks\": {\n")
	strings.write_string(sb, "        ")
	write_json_escaped_string(sb, net_name)
	strings.write_string(sb, ": {\n")
	strings.write_string(sb, `          "NetworkID": `)
	write_json_escaped_string(sb, net_id)
	strings.write_string(sb, ",\n          \"IPAddress\": ")
	write_json_escaped_string(sb, ip_addr)
	strings.write_string(sb, ",\n          \"Gateway\": ")
	write_json_escaped_string(sb, gateway)
	strings.write_string(sb, ",\n          \"MacAddress\": ")
	write_json_escaped_string(sb, mac_addr)
	strings.write_string(sb, ",\n          \"Aliases\": ")
	write_json_string_array(sb, rec.network_aliases)
	strings.write_string(sb, "\n        }\n")
	strings.write_string(sb, "      }\n")
	strings.write_string(sb, "    }\n")
	strings.write_string(sb, "  }")
}

@(private)
append_image_inspect_json :: proc(
	sb: ^strings.Builder,
	img: oci.Pulled_Image,
	repo_tags: []string,
) {
	arch := img.resolved_arch if len(img.resolved_arch) > 0 else (img.config.architecture if len(img.config.architecture) > 0 else "arm64")
	os_name := img.resolved_os if len(img.resolved_os) > 0 else (img.config.os if len(img.config.os) > 0 else "linux")
	layers := img.config.diff_ids if len(img.config.diff_ids) > 0 else img.layer_digests

	strings.write_string(sb, "  {\n")
	strings.write_string(sb, `    "Id": `)
	write_json_escaped_string(sb, img.manifest_digest)
	strings.write_string(sb, ",\n    \"RepoTags\": ")
	write_json_string_array(sb, repo_tags)
	strings.write_string(sb, ",\n    \"Architecture\": ")
	write_json_escaped_string(sb, arch)
	strings.write_string(sb, ",\n    \"Os\": ")
	write_json_escaped_string(sb, os_name)
	fmt.sbprintf(sb, ",\n    \"Size\": %d,\n", img.total_size)
	strings.write_string(sb, "    \"Config\": {\n")
	strings.write_string(sb, `      "Entrypoint": `)
	write_json_string_array(sb, img.config.entrypoint)
	strings.write_string(sb, ",\n      \"Cmd\": ")
	write_json_string_array(sb, img.config.cmd)
	strings.write_string(sb, ",\n      \"Env\": ")
	write_json_string_array(sb, img.config.env)
	strings.write_string(sb, ",\n      \"WorkingDir\": ")
	write_json_escaped_string(sb, img.config.working_dir)
	strings.write_string(sb, ",\n      \"User\": ")
	write_json_escaped_string(sb, img.config.user)
	strings.write_string(sb, "\n    },\n")
	strings.write_string(sb, "    \"RootFS\": {\n")
	strings.write_string(sb, "      \"Type\": \"layers\",\n")
	strings.write_string(sb, `      "Layers": `)
	write_json_string_array(sb, layers)
	strings.write_string(sb, "\n    }\n")
	strings.write_string(sb, "  }")
}

@(private)
find_oci_image_for_inspect :: proc(
	store: ^oci.Store,
	summaries: []oci.Image_Summary,
	query: string,
	allocator := context.allocator,
) -> (img: oci.Pulled_Image, repo_tags: []string, found: bool, ambiguous: bool) {
	// 1. Direct canonical/parsed reference lookup.
	if looked, lerr := oci.lookup_image(store, query, allocator); lerr == .None {
		tags := collect_repo_tags_for_manifest(summaries, looked.manifest_digest, allocator)
		return looked, tags, true, false
	}

	// 2. Match against manifest_digest or config_digest (full sha256:... or hex prefix).
	q_hex := query
	if _, h, ok := oci.split_digest(query); ok {
		q_hex = h
	}

	matched_ref := ""
	matched_manifest := ""
	distinct_manifests := 0

	for s in summaries {
		hit := false
		if s.manifest_digest == query || s.config_digest == query {
			hit = true
		} else if len(q_hex) >= 3 {
			if _, mh, ok := oci.split_digest(s.manifest_digest); ok && strings.has_prefix(mh, q_hex) {
				hit = true
			} else if _, ch, ok := oci.split_digest(s.config_digest); ok && strings.has_prefix(ch, q_hex) {
				hit = true
			}
		}
		if hit {
			if distinct_manifests == 0 {
				matched_ref = s.canonical_ref
				matched_manifest = s.manifest_digest
				distinct_manifests = 1
			} else if s.manifest_digest != matched_manifest {
				distinct_manifests += 1
			}
		}
	}

	if distinct_manifests > 1 {
		return {}, nil, false, true
	}
	if distinct_manifests == 1 {
		if looked, lerr := oci.lookup_image(store, matched_ref, allocator); lerr == .None {
			tags := collect_repo_tags_for_manifest(summaries, looked.manifest_digest, allocator)
			return looked, tags, true, false
		}
	}
	return {}, nil, false, false
}

@(private)
collect_repo_tags_for_manifest :: proc(
	summaries: []oci.Image_Summary,
	manifest_digest: string,
	allocator := context.allocator,
) -> []string {
	tags := make([dynamic]string, 0, 2, allocator)
	for s in summaries {
		if s.manifest_digest != manifest_digest {
			continue
		}
		repo := s.display_name if len(s.display_name) > 0 else s.repository
		if len(s.tag) > 0 {
			append(&tags, fmt.aprintf("%s:%s", repo, s.tag, allocator = allocator))
		} else {
			append(&tags, strings.clone(repo, allocator))
		}
	}
	return tags[:]
}

build_inspect_json :: proc(
	env: Env_Paths,
	targets: []string,
	mode := Inspect_Mode.Auto,
	allocator := context.allocator,
) -> (json_out: string, errors: []string, exit_code: int) {
	cdir := resolve_containers_dir(env, allocator)
	defer delete(cdir, allocator)

	vdir := resolve_volumes_dir(env, allocator)
	defer delete(vdir, allocator)

	ndir := resolve_networks_dir(env, allocator)
	defer delete(ndir, allocator)

	live: []Container_Record
	if mode == .Auto || mode == .Container_Only || mode == .Network_Only {
		live = list_all_containers(cdir, allocator)
	}
	defer destroy_container_records(live, allocator)

	running_for_net := make([dynamic]Container_Record, 0, len(live), allocator)
	defer delete(running_for_net)
	for c in live {
		if container_effective_status(c) == "running" {
			append(&running_for_net, c)
		}
	}

	// Lazily open OCI store only if index.dat exists and we may inspect images.
	store: oci.Store
	store_open_ok := false
	summaries: []oci.Image_Summary
	if mode == .Auto || mode == .Image_Only {
		store_dir := resolve_oci_store_dir(env, allocator)
		defer delete(store_dir, allocator)
		idx_path := join_dir_file(store_dir, "index.dat", allocator)
		has_idx := os.is_file(idx_path)
		delete(idx_path, allocator)
		if has_idx {
			if s, serr := oci.store_open(store_dir, allocator); serr == .None {
				store = s
				store_open_ok = true
				summaries = oci.list_images(&store, allocator)
			}
		}
	}
	defer {
		oci.image_summaries_destroy(summaries, allocator)
		if store_open_ok {
			oci.store_close(&store)
		}
	}

	sb := strings.builder_make(allocator)
	err_list := make([dynamic]string, 0, 0, allocator)
	emitted := 0

	strings.write_string(&sb, "[\n")
	for target in targets {
		resolved := false

		if mode == .Auto || mode == .Container_Only {
			idx, st := resolve_container_target(live, target)
			if st == .Found {
				if emitted > 0 {
					strings.write_string(&sb, ",\n")
				}
				append_container_inspect_json(&sb, live[idx], allocator)
				emitted += 1
				resolved = true
			} else if st == .Ambiguous {
				append(&err_list, fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator))
				resolved = true
			}
		}

		if !resolved && (mode == .Auto || mode == .Image_Only) && store_open_ok {
			img, tags, found, ambig := find_oci_image_for_inspect(&store, summaries, target, allocator)
			if found {
				defer oci.pulled_image_destroy(&img, allocator)
				defer {
					for tg in tags do delete(tg, allocator)
					delete(tags, allocator)
				}
				if emitted > 0 {
					strings.write_string(&sb, ",\n")
				}
				append_image_inspect_json(&sb, img, tags)
				emitted += 1
				resolved = true
			} else if ambig {
				append(&err_list, fmt.aprintf("multiple images match prefix '%s'", target, allocator = allocator))
				resolved = true
			}
		}

		if !resolved && (mode == .Auto || mode == .Volume_Only) {
			vrec, vok := load_volume_record(vdir, target, allocator)
			if vok {
				defer destroy_volume_record(&vrec, allocator)
				if emitted > 0 {
					strings.write_string(&sb, ",\n")
				}
				append_volume_inspect_json(&sb, vrec)
				emitted += 1
				resolved = true
			}
		}

		if !resolved && (mode == .Auto || mode == .Network_Only) {
			nrec, nst := resolve_network_in_dir(ndir, target, allocator)
			if nst == .Found {
				defer destroy_network_record(&nrec, allocator)
				pdir := network_peers_dir(ndir, nrec.name, allocator) if !nrec.builtin else ""
				defer if len(pdir) > 0 do delete(pdir, allocator)
				if emitted > 0 {
					strings.write_string(&sb, ",\n")
				}
				append_network_inspect_json(&sb, nrec, running_for_net[:], pdir, allocator)
				emitted += 1
				resolved = true
			} else if nst == .Ambiguous {
				append(&err_list, fmt.aprintf("multiple networks match prefix '%s'", target, allocator = allocator))
				resolved = true
			}
		}

		if !resolved {
			append(&err_list, fmt.aprintf("No such object: %s", target, allocator = allocator))
		}
	}

	if emitted > 0 {
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "]\n")

	return strings.to_string(sb), err_list[:], 1 if len(err_list) > 0 else 0
}

build_inspect_output :: proc(
	env: Env_Paths,
	targets: []string,
	mode := Inspect_Mode.Auto,
	format_str := "",
	allocator := context.allocator,
) -> (out: string, errors: []string, exit_code: int) {
	if len(format_str) == 0 {
		return build_inspect_json(env, targets, mode, allocator)
	}

	tmpl, perr, pok := template_parse(format_str, allocator)
	if !pok {
		err_list := make([dynamic]string, 0, 1, allocator)
		append(&err_list, perr)
		return strings.clone("", allocator), err_list[:], 1
	}
	defer template_destroy(&tmpl)

	if verr, vok := template_validate(&tmpl, nil, false, allocator); !vok {
		err_list := make([dynamic]string, 0, 1, allocator)
		append(&err_list, verr)
		return strings.clone("", allocator), err_list[:], 1
	}

	cdir := resolve_containers_dir(env, allocator)
	defer delete(cdir, allocator)

	vdir := resolve_volumes_dir(env, allocator)
	defer delete(vdir, allocator)

	ndir := resolve_networks_dir(env, allocator)
	defer delete(ndir, allocator)

	live: []Container_Record
	if mode == .Auto || mode == .Container_Only || mode == .Network_Only {
		live = list_all_containers(cdir, allocator)
	}
	defer destroy_container_records(live, allocator)

	running_for_net := make([dynamic]Container_Record, 0, len(live), allocator)
	defer delete(running_for_net)
	for c in live {
		if container_effective_status(c) == "running" {
			append(&running_for_net, c)
		}
	}

	store: oci.Store
	store_open_ok := false
	summaries: []oci.Image_Summary
	if mode == .Auto || mode == .Image_Only {
		store_dir := resolve_oci_store_dir(env, allocator)
		defer delete(store_dir, allocator)
		idx_path := join_dir_file(store_dir, "index.dat", allocator)
		has_idx := os.is_file(idx_path)
		delete(idx_path, allocator)
		if has_idx {
			if s, serr := oci.store_open(store_dir, allocator); serr == .None {
				store = s
				store_open_ok = true
				summaries = oci.list_images(&store, allocator)
			}
		}
	}
	defer {
		oci.image_summaries_destroy(summaries, allocator)
		if store_open_ok {
			oci.store_close(&store)
		}
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	items := make([dynamic]json.Value, 0, len(targets), a)
	err_list := make([dynamic]string, 0, 0, allocator)

	for target in targets {
		resolved := false
		obj_sb := strings.builder_make(a)

		if mode == .Auto || mode == .Container_Only {
			idx, st := resolve_container_target(live, target)
			if st == .Found {
				append_container_inspect_json(&obj_sb, live[idx], a)
				resolved = true
			} else if st == .Ambiguous {
				append(&err_list, fmt.aprintf("multiple containers match prefix '%s'", target, allocator = allocator))
				resolved = true
			}
		}

		if !resolved && (mode == .Auto || mode == .Image_Only) && store_open_ok {
			img, tags, found, ambig := find_oci_image_for_inspect(&store, summaries, target, allocator)
			if found {
				defer oci.pulled_image_destroy(&img, allocator)
				defer {
					for tg in tags do delete(tg, allocator)
					delete(tags, allocator)
				}
				append_image_inspect_json(&obj_sb, img, tags)
				resolved = true
			} else if ambig {
				append(&err_list, fmt.aprintf("multiple images match prefix '%s'", target, allocator = allocator))
				resolved = true
			}
		}

		if !resolved && (mode == .Auto || mode == .Volume_Only) {
			vrec, vok := load_volume_record(vdir, target, allocator)
			if vok {
				defer destroy_volume_record(&vrec, allocator)
				append_volume_inspect_json(&obj_sb, vrec)
				resolved = true
			}
		}

		if !resolved && (mode == .Auto || mode == .Network_Only) {
			nrec, nst := resolve_network_in_dir(ndir, target, allocator)
			if nst == .Found {
				defer destroy_network_record(&nrec, allocator)
				pdir := network_peers_dir(ndir, nrec.name, allocator) if !nrec.builtin else ""
				defer if len(pdir) > 0 do delete(pdir, allocator)
				append_network_inspect_json(&obj_sb, nrec, running_for_net[:], pdir, a)
				resolved = true
			} else if nst == .Ambiguous {
				append(&err_list, fmt.aprintf("multiple networks match prefix '%s'", target, allocator = allocator))
				resolved = true
			}
		}

		if !resolved {
			append(&err_list, fmt.aprintf("No such object: %s", target, allocator = allocator))
			continue
		}

		if strings.builder_len(obj_sb) > 0 {
			parsed, jerr := json.parse(transmute([]u8)strings.to_string(obj_sb), parse_integers = true, allocator = a)
			if jerr != .None {
				append(&err_list, fmt.aprintf("internal error: failed to parse inspect JSON for '%s'", target, allocator = allocator))
				continue
			}
			append(&items, parsed)
		}
	}

	if len(items) == 0 {
		if tmpl.mode == .Table && len(err_list) == 0 {
			rendered, rerr, rok := template_render_items(&tmpl, nil, nil, false, allocator)
			if !rok {
				append(&err_list, rerr)
				return strings.clone("", allocator), err_list[:], 1
			}
			return rendered, err_list[:], 0
		}
		return strings.clone("", allocator), err_list[:], 1 if len(err_list) > 0 else 0
	}

	rendered, rerr, rok := template_render_items(&tmpl, items[:], nil, false, allocator)
	if !rok {
		append(&err_list, rerr)
		return strings.clone("", allocator), err_list[:], 1
	}
	return rendered, err_list[:], 1 if len(err_list) > 0 else 0
}

format_version_output :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf(
		"dokar version %s\n OS/Arch (Host):  darwin/arm64\n OS/Arch (Guest): linux/arm64\n Backend:         Apple Hypervisor.framework (daemonless)\n",
		DOKAR_VERSION,
		allocator = allocator,
	)
}

@(private)
build_version_json_value :: proc(arena_alloc: mem.Allocator) -> json.Value {
	client_plat := make(json.Object, 1, arena_alloc)
	client_plat["Name"] = json.String("dokar")

	client_obj := make(json.Object, 6, arena_alloc)
	client_obj["Version"] = json.String(DOKAR_VERSION)
	client_obj["ApiVersion"] = json.String(DOKAR_API_VERSION)
	client_obj["Os"] = json.String("darwin")
	client_obj["Arch"] = json.String("arm64")
	client_obj["Platform"] = client_plat

	server_plat := make(json.Object, 1, arena_alloc)
	server_plat["Name"] = json.String("Apple Hypervisor.framework (daemonless)")

	server_obj := make(json.Object, 8, arena_alloc)
	server_obj["Version"] = json.String(DOKAR_VERSION)
	server_obj["ApiVersion"] = json.String(DOKAR_API_VERSION)
	server_obj["MinAPIVersion"] = json.String(DOKAR_MIN_API_VERSION)
	server_obj["Os"] = json.String("linux")
	server_obj["Arch"] = json.String("arm64")
	server_obj["KernelVersion"] = json.String("linux-arm64")
	server_obj["Platform"] = server_plat

	root := make(json.Object, 2, arena_alloc)
	root["Client"] = client_obj
	root["Server"] = server_obj
	return root
}

format_version_output_checked :: proc(
	format_str := "",
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	if len(format_str) == 0 {
		return format_version_output(allocator), "", true
	}
	tmpl, perr, pok := template_parse(format_str, allocator)
	if !pok {
		return "", perr, false
	}
	defer template_destroy(&tmpl)

	if verr, vok := template_validate(&tmpl, nil, false, allocator); !vok {
		return "", verr, false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	ver_val := build_version_json_value(a)
	items := [1]json.Value{ver_val}
	return template_render_items(&tmpl, items[:], nil, false, allocator)
}

format_info_output :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)

	cdir := resolve_containers_dir(env, allocator)
	defer delete(cdir, allocator)
	live := list_live_containers(cdir, allocator)
	n_containers := len(live)
	destroy_container_records(live, allocator)

	n_images := 0
	store_dir := resolve_oci_store_dir(env, allocator)
	defer delete(store_dir, allocator)
	idx_path := join_dir_file(store_dir, "index.dat", allocator)
	has_idx := os.is_file(idx_path)
	delete(idx_path, allocator)
	if has_idx {
		if s, serr := oci.store_open(store_dir, allocator); serr == .None {
			defer oci.store_close(&s)
			summaries := oci.list_images(&s, allocator)
			n_images = len(summaries)
			oci.image_summaries_destroy(summaries, allocator)
		}
	}

	return fmt.aprintf(
		"Client / Runtime:    dokar %s\n"+
		" Containers Running: %d\n"+
		" Images:             %d\n"+
		" Daemonless:         true (0 MB idle)\n"+
		" Storage Root:       %s\n"+
		" Default Rootfs Mode: Ephemeral APFS CoW\n"+
		" OS/Arch:            darwin/arm64 -> linux/arm64\n"+
		" Backend:            Apple Hypervisor.framework\n",
		DOKAR_VERSION,
		n_containers,
		n_images,
		data_dir,
		allocator = allocator,
	)
}

@(private = "file")
detect_host_name :: proc(allocator := context.allocator) -> string {
	buf: [256]u8
	if posix.gethostname(&buf[0], len(buf)) == .OK {
		n := 0
		for n < len(buf) && buf[n] != 0 {
			n += 1
		}
		if n > 0 {
			return strings.clone(string(buf[:n]), allocator)
		}
	}
	return strings.clone("dokar", allocator)
}

@(private)
build_info_json_value :: proc(
	env: Env_Paths,
	arena_alloc: mem.Allocator,
	work_alloc := context.allocator,
) -> json.Value {
	data_dir := resolve_data_dir_from_env(env, arena_alloc)

	cdir := resolve_containers_dir(env, work_alloc)
	defer delete(cdir, work_alloc)
	all_c := list_all_containers(cdir, work_alloc)
	n_running := 0
	n_paused := 0
	n_stopped := 0
	for c in all_c {
		st := container_effective_status(c)
		if st == "running" {
			n_running += 1
		} else if st == "paused" {
			n_paused += 1
		} else {
			n_stopped += 1
		}
	}
	n_total := len(all_c)
	destroy_container_records(all_c, work_alloc)

	n_images := 0
	store_dir := resolve_oci_store_dir(env, work_alloc)
	defer delete(store_dir, work_alloc)
	idx_path := join_dir_file(store_dir, "index.dat", work_alloc)
	has_idx := os.is_file(idx_path)
	delete(idx_path, work_alloc)
	if has_idx {
		if s, serr := oci.store_open(store_dir, work_alloc); serr == .None {
			defer oci.store_close(&s)
			summaries := oci.list_images(&s, work_alloc)
			n_images = len(summaries)
			oci.image_summaries_destroy(summaries, work_alloc)
		}
	}

	ncpu := detect_host_logical_cpus()
	if ncpu <= 0 {
		ncpu = int(resolve_default_run_cpus())
	}
	mem_total := i64(detect_host_ram_bytes())
	host_name := detect_host_name(arena_alloc)

	obj := make(json.Object, 24, arena_alloc)
	obj["ID"] = json.String("dokar-local")
	obj["Name"] = json.String(host_name)
	obj["ServerVersion"] = json.String(DOKAR_VERSION)
	obj["OperatingSystem"] = json.String("dokar microVM")
	obj["OSType"] = json.String("linux")
	obj["Architecture"] = json.String("aarch64")
	obj["KernelVersion"] = json.String("linux-arm64")
	obj["NCPU"] = json.Integer(i64(ncpu))
	obj["MemTotal"] = json.Integer(mem_total)
	obj["Containers"] = json.Integer(i64(n_total))
	obj["ContainersRunning"] = json.Integer(i64(n_running))
	obj["ContainersPaused"] = json.Integer(i64(n_paused))
	obj["ContainersStopped"] = json.Integer(i64(n_stopped))
	obj["Images"] = json.Integer(i64(n_images))
	obj["Driver"] = json.String("apfs-clonefile")
	obj["DockerRootDir"] = json.String(data_dir)
	obj["DefaultRuntime"] = json.String("dokar")
	obj["IndexServerAddress"] = json.String("https://index.docker.io/v1/")
	obj["Debug"] = json.Boolean(false)
	obj["ExperimentalBuild"] = json.Boolean(false)
	return obj
}

format_info_output_checked :: proc(
	env: Env_Paths,
	format_str := "",
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	if len(format_str) == 0 {
		return format_info_output(env, allocator), "", true
	}

	tmpl, perr, pok := template_parse(format_str, allocator)
	if !pok {
		return "", perr, false
	}
	defer template_destroy(&tmpl)

	if verr, vok := template_validate(&tmpl, nil, false, allocator); !vok {
		return "", verr, false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	info_val := build_info_json_value(env, a, allocator)
	items := [1]json.Value{info_val}
	return template_render_items(&tmpl, items[:], nil, false, allocator)
}

// =============================================================================
// CLI Subcommand Entrypoints
// =============================================================================

cmd_ps :: proc(args: []string) -> int {
	opts, ok := parse_ps_args(args, context.allocator)
	defer destroy_ps_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown ps option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("ps [-a|--all] [-n|--last <N>] [-q|--quiet] [--no-trunc] [-f|--filter <key=value>] [--format <template>]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("ps [-a|--all] [-n|--last <N>] [-q|--quiet] [--no-trunc] [-f|--filter <key=value>] [--format <template>]", "List running containers (daemonless).")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	recs, lerr, lok := list_ps_containers_checked(cdir, opts, context.allocator)
	if !lok {
		defer delete(lerr)
		fmt.eprintf("error: %s\n", lerr)
		return 1
	}
	defer destroy_container_records(recs, context.allocator)

	render_opts := opts
	render_opts.filters = nil
	render_opts.has_last = false
	render_opts.last_n = 0
	out, err_msg, fok := format_ps_output_checked(recs, render_opts, time.to_unix_seconds(time.now()), context.allocator)
	if !fok {
		defer delete(err_msg)
		fmt.eprintf("error: %s\n", err_msg)
		return 1
	}
	defer delete(out)
	fmt.print(out)
	return 0
}

cmd_stop :: proc(args: []string) -> int {
	opts, ok := parse_stop_args(args, context.allocator)
	defer destroy_stop_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown stop option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("stop [-t|--time <seconds>] <container...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("stop [-t|--time <seconds>] <container...>", "Stop one or more running containers (SIGTERM, then SIGKILL after timeout).")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	outcomes, code := stop_containers_in_dir(cdir, opts.targets[:], opts.timeout_seconds, context.allocator)
	defer destroy_signal_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if o.ok {
			fmt.println(o.target)
		} else {
			fmt.eprintf("error: %s\n", o.err_msg)
		}
	}
	return code
}

cmd_kill :: proc(args: []string) -> int {
	opts, ok := parse_kill_args(args, context.allocator)
	defer destroy_kill_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown kill option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("kill [-s|--signal <sig>] <container...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("kill [-s|--signal <sig>] <container...>", "Send a signal (default SIGKILL) to one or more running containers.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	outcomes, code := kill_containers_in_dir(cdir, opts.targets[:], opts.sig, context.allocator)
	defer destroy_signal_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if o.ok {
			fmt.println(o.target)
		} else {
			fmt.eprintf("error: %s\n", o.err_msg)
		}
	}
	return code
}

cmd_inspect :: proc(args: []string, default_mode := Inspect_Mode.Auto) -> int {
	opts, ok := parse_inspect_args(args, default_mode, context.allocator)
	defer destroy_inspect_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown inspect option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("inspect [--type <container|image|volume|network>] [-f|--format <template>] <target...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("inspect [--type <container|image|volume|network>] [-f|--format <template>] <target...>", "Return low-level JSON information on containers, cached OCI images, volumes, or networks.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	out_str, errs, code := build_inspect_output(env, opts.targets[:], opts.mode, opts.format, context.allocator)
	defer {
		delete(out_str)
		for e in errs do delete(e)
		delete(errs)
	}

	fmt.print(out_str)
	for e in errs {
		fmt.eprintf("Error: %s\n", e)
	}
	return code
}

@(private)
g_logs_follow_stop: bool

@(private)
on_logs_follow_signal :: proc "c" (_: posix.Signal) {
	sync.atomic_store(&g_logs_follow_stop, true)
}

cmd_logs :: proc(args: []string) -> int {
	opts, ok := parse_logs_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown logs option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("logs [-f|--follow] [-t|--timestamps] [--since <time|dur>] [--until <time|dur>] [--tail <N|all>] [-n <N>] <container>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("logs [-f|--follow] [-t|--timestamps] [--since <time|dur>] [--until <time|dur>] [--tail <N|all>] [-n <N>] <container>", "Fetch or stream logs of a detached container.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	if !opts.follow {
		data, emsg, rok := read_container_logs_in_dir_with_opts(cdir, opts, -1, context.allocator)
		defer delete(data)
		defer delete(emsg)
		if !rok {
			fmt.eprintf("error: %s\n", emsg)
			return 1
		}
		if len(data) > 0 {
			_, _ = os.write(os.stdout, data)
		}
		return 0
	}

	// Follow mode: stream existing tail + newly appended bytes until container exits or SIGINT/SIGTERM.
	recs := list_all_containers(cdir, context.allocator)
	defer destroy_container_records(recs, context.allocator)

	idx, status := resolve_container_target(recs, opts.target)
	if status != .Found {
		if status == .Ambiguous {
			fmt.eprintf("error: multiple containers match prefix '%s'\n", opts.target)
		} else {
			fmt.eprintf("error: No such container: %s\n", opts.target)
		}
		return 1
	}

	rec := recs[idx]
	if len(rec.log_path) == 0 || !os.is_file(rec.log_path) {
		fmt.eprintf("error: no log file recorded for container '%s'\n", opts.target)
		return 1
	}

	need_ts_processing := opts.timestamps || opts.has_since || opts.has_until
	eff_now := time.to_unix_nanoseconds(time.now())
	since_ns: i64 = 0
	if opts.has_since {
		s, sok := parse_log_timestamp_spec(opts.since_raw, eff_now)
		if !sok {
			fmt.eprintf("error: invalid --since value '%s'\n", opts.since_raw)
			return 1
		}
		since_ns = s
	}
	until_ns: i64 = 0
	if opts.has_until {
		u, uok := parse_log_timestamp_spec(opts.until_raw, eff_now)
		if !uok {
			fmt.eprintf("error: invalid --until value '%s'\n", opts.until_raw)
			return 1
		}
		until_ns = u
	}

	ts_path := container_log_ts_path(rec.log_path, context.allocator)
	defer delete(ts_path)
	follow_path := ts_path if (need_ts_processing && len(ts_path) > 0 && os.is_file(ts_path)) else rec.log_path

	f, ferr := os.open(follow_path, {.Read})
	if ferr != nil {
		fmt.eprintf("error: failed to open log file '%s': %v\n", follow_path, ferr)
		return 1
	}
	defer os.close(f)

	init_data, ierr := os.read_entire_file(follow_path, context.allocator)
	if ierr != nil {
		fmt.eprintf("error: failed to read log file '%s': %v\n", follow_path, ierr)
		return 1
	}
	offset := i64(len(init_data))
	if need_ts_processing {
		fallback_ts_ns: i64 = 0
		if mtime_ns, mok := file_mtime_unix_ns(follow_path, context.allocator); mok {
			fallback_ts_ns = mtime_ns
		} else if rec.created_unix > 0 {
			fallback_ts_ns = rec.created_unix * 1_000_000_000
		}
		filtered := filter_and_format_log_bytes(
			init_data, opts.timestamps, opts.has_since, since_ns, opts.has_until, until_ns,
			opts.tail_all, opts.tail_lines, fallback_ts_ns, context.allocator,
		)
		if len(filtered) > 0 {
			if opts.strip_ansi {
				clean := sanitize_log_bytes_strip_ansi(filtered, context.allocator)
				if len(clean) > 0 do _, _ = os.write(os.stdout, clean)
				delete(clean)
			} else {
				_, _ = os.write(os.stdout, filtered)
			}
		}
		delete(filtered)
	} else {
		to_write := init_data if opts.tail_all else slice_tail_lines(init_data, opts.tail_lines)
		if len(to_write) > 0 {
			if opts.strip_ansi {
				clean := sanitize_log_bytes_strip_ansi(to_write, context.allocator)
				if len(clean) > 0 do _, _ = os.write(os.stdout, clean)
				delete(clean)
			} else {
				_, _ = os.write(os.stdout, to_write)
			}
		}
	}
	delete(init_data)

	if rec.status == "exited" || !is_pid_alive(rec.pid) {
		return 0
	}
	if opts.has_until && time.to_unix_nanoseconds(time.now()) > until_ns {
		return 0
	}

	_, _ = os.seek(f, offset, io.Seek_From.Start)

	sync.atomic_store(&g_logs_follow_stop, false)
	posix.signal(.SIGINT, on_logs_follow_signal)
	posix.signal(.SIGTERM, on_logs_follow_signal)
	defer {
		posix.signal(.SIGINT, cast(proc "c" (posix.Signal))posix.SIG_DFL)
		posix.signal(.SIGTERM, cast(proc "c" (posix.Signal))posix.SIG_DFL)
	}

	fname := fmt.aprintf("%s.json", rec.id)
	fpath := join_dir_file(cdir, fname)
	delete(fname)
	defer delete(fpath)

	buf: [4096]u8
	pending := make([dynamic]u8, 0, 512, context.allocator)
	defer delete(pending)

	emit_stream_line :: proc(line: []u8, show_ts: bool, strip_ansi: bool, has_since: bool, since_ns: i64, has_until: bool, until_ns: i64) {
		if len(line) == 0 {
			return
		}
		now_stream_ns := time.to_unix_nanoseconds(time.now())
		out := filter_and_format_log_bytes(line, show_ts, has_since, since_ns, has_until, until_ns, true, 0, now_stream_ns, context.allocator)
		if len(out) > 0 {
			if strip_ansi {
				clean := sanitize_log_bytes_strip_ansi(out, context.allocator)
				if len(clean) > 0 do _, _ = os.write(os.stdout, clean)
				delete(clean)
			} else {
				_, _ = os.write(os.stdout, out)
			}
		}
		delete(out)
	}

	drain_log :: proc(
		f: ^os.File,
		buf: []u8,
		pending: ^[dynamic]u8,
		need_ts: bool,
		show_ts: bool,
		strip_ansi: bool,
		has_since: bool,
		since_ns: i64,
		has_until: bool,
		until_ns: i64,
	) {
		for {
			n, rerr := os.read(f, buf)
			if n > 0 {
				if !need_ts {
					if strip_ansi {
						clean := sanitize_log_bytes_strip_ansi(buf[:n], context.allocator)
						if len(clean) > 0 do _, _ = os.write(os.stdout, clean)
						delete(clean)
					} else {
						_, _ = os.write(os.stdout, buf[:n])
					}
				} else {
					append(pending, ..buf[:n])
					start := 0
					for i := 0; i < len(pending); i += 1 {
						if pending[i] == '\n' {
							emit_stream_line(pending[start:i + 1], show_ts, strip_ansi, has_since, since_ns, has_until, until_ns)
							start = i + 1
						}
					}
					if start > 0 {
						rem := len(pending) - start
						if rem > 0 {
							copy(pending[:rem], pending[start:])
						}
						resize(pending, rem)
					}
				}
			}
			if n <= 0 || rerr != nil {
				break
			}
		}
	}

	for !sync.atomic_load(&g_logs_follow_stop) {
		drain_log(f, buf[:], &pending, need_ts_processing, opts.timestamps, opts.strip_ansi, opts.has_since, since_ns, opts.has_until, until_ns)
		if opts.has_until && time.to_unix_nanoseconds(time.now()) > until_ns {
			break
		}
		done := !is_pid_alive(rec.pid)
		if !done {
			if latest, lok := load_container_record(fpath, context.allocator); lok {
				done = latest.status == "exited"
				destroy_container_record(&latest, context.allocator)
			}
		}
		if done {
			drain_log(f, buf[:], &pending, need_ts_processing, opts.timestamps, opts.strip_ansi, opts.has_since, since_ns, opts.has_until, until_ns)
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	if need_ts_processing && len(pending) > 0 {
		emit_stream_line(pending[:], opts.timestamps, opts.strip_ansi, opts.has_since, since_ns, opts.has_until, until_ns)
	}
	return 0
}

cmd_wait :: proc(args: []string) -> int {
	opts, ok := parse_wait_args(args, context.allocator)
	defer destroy_wait_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown wait option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("wait <container...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("wait <container...>", "Block until one or more containers stop, then print their exit codes.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	outcomes, code := wait_containers_in_dir(cdir, opts.targets[:], context.allocator)
	defer destroy_wait_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if o.ok {
			fmt.println(o.exit_code)
		} else {
			fmt.eprintf("error: %s\n", o.err_msg)
		}
	}
	return code
}

cmd_rm :: proc(args: []string) -> int {
	opts, ok := parse_rm_args(args, context.allocator)
	defer destroy_rm_cli_options(&opts)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown rm option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("rm [-f|--force] <container...>")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("rm [-f|--force] <container...>", "Remove one or more stopped containers (use -f to force-remove running containers).")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)

	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	outcomes, code := rm_containers_in_dir(cdir, opts.targets[:], opts.force, context.allocator)
	defer destroy_signal_outcomes(outcomes, context.allocator)

	for o in outcomes {
		if o.ok {
			fmt.println(o.target)
		} else {
			fmt.eprintf("error: %s\n", o.err_msg)
		}
	}
	return code
}

cmd_port :: proc(args: []string) -> int {
	opts, ok := parse_port_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown port option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("port <container> [private_port[/proto]]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("port <container> [private_port[/proto]]", "List port mappings or a specific mapping for a running container.")
		return 0
	}

	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	cdir := resolve_containers_dir(env, context.allocator)
	defer delete(cdir)

	out, emsg, pok := format_container_ports_in_dir(cdir, opts.target, opts.private_port, is_pid_alive, context.allocator)
	defer delete(out)
	defer delete(emsg)
	if !pok {
		fmt.eprintf("error: %s\n", emsg)
		return 1
	}
	fmt.print(out)
	return 0
}

CONTAINER_USAGE_TEMPLATE :: `Usage: {PROG} container <ls|ps|start|restart|exec|cp|logs|port|wait|rm|stop|kill|stats|inspect|prune> [options]
  {PROG} container ls [-a|--all] [-n|--last <N>] [-q|--quiet] [--no-trunc] [-f|--filter <k=v>] [--format <tpl>]
  {PROG} container ps [-a|--all] [-n|--last <N>] [-q|--quiet] [--no-trunc] [-f|--filter <k=v>] [--format <tpl>]
  {PROG} container start [-a|--attach] [-i|--interactive] <container...>
  {PROG} container restart [-t|--time <seconds>] <container...>
  {PROG} container exec [options] <container> <command> [args...]
  {PROG} container cp [-a|--archive] [-L|--follow-link] [-q|--quiet] <CONTAINER:SRC|SRC|-> <DEST|-|CONTAINER:DEST>
  {PROG} container logs [-f|--follow] [-t|--timestamps] [--since <time|dur>] [--until <time|dur>] [--tail <N|all>] <container>
  {PROG} container port <container> [private_port[/proto]]
  {PROG} container wait <container...>
  {PROG} container rm [-f|--force] <container...>
  {PROG} container stop [-t|--time <seconds>] <container...>
  {PROG} container kill [-s|--signal <sig>] <container...>
  {PROG} container stats [-a|--all] [--no-stream] [--no-trunc] [--format <tpl>] [container...]
  {PROG} container inspect [-f|--format <tpl>] <container...>
  {PROG} container prune [-f|--force]`

format_container_usage :: proc(
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	return format_templated_usage(CONTAINER_USAGE_TEMPLATE, prog, include_shim_notice, allocator)
}

cmd_container :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		out := format_container_usage(cli_prog_name(), true, context.allocator)
		defer delete(out)
		fmt.print(out)
		return 0
	}
	switch args[0] {
	case "ls", "list", "ps":
		return cmd_ps(args[1:])
	case "start":
		return cmd_start(args[1:])
	case "restart":
		return cmd_restart(args[1:])
	case "exec":
		return cmd_exec(args[1:])
	case "cp":
		return cmd_cp(args[1:])
	case "logs":
		return cmd_logs(args[1:])
	case "port":
		return cmd_port(args[1:])
	case "wait":
		return cmd_wait(args[1:])
	case "rm", "remove":
		return cmd_rm(args[1:])
	case "stop":
		return cmd_stop(args[1:])
	case "kill":
		return cmd_kill(args[1:])
	case "stats":
		return cmd_stats(args[1:])
	case "inspect":
		return cmd_inspect(args[1:], .Container_Only)
	case "prune":
		return cmd_container_prune(args[1:])
	case:
		fmt.eprintf("error: unknown container subcommand '%s' (supported: ls, ps, start, restart, exec, cp, logs, port, wait, rm, stop, kill, stats, inspect, prune)\n", args[0])
		return 2
	}
}

cmd_version :: proc(args: []string) -> int {
	opts, ok := parse_version_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown version option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("version [-f|--format TEMPLATE]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("version [-f|--format TEMPLATE]", "Show the dokar client and runtime version information.")
		return 0
	}
	out, emsg, fok := format_version_output_checked(opts.format, context.allocator)
	defer delete(out)
	defer delete(emsg)
	if !fok {
		fmt.eprintf("error: %s\n", emsg)
		return 1
	}
	fmt.print(out)
	return 0
}

cmd_info :: proc(args: []string) -> int {
	opts, ok := parse_info_args(args)
	if !ok {
		if strings.has_prefix(opts.err_msg, "-") && !strings.contains(opts.err_msg, " ") {
			fmt.eprintf("error: unknown info option '%s'\n", opts.err_msg)
		} else {
			fmt.eprintf("error: %s\n", opts.err_msg)
		}
		print_subcommand_usage_err("info [-f|--format TEMPLATE]")
		return 2
	}
	if opts.show_help {
		print_subcommand_help("info [-f|--format TEMPLATE]", "Display system-wide information.")
		return 0
	}
	env := read_env_paths(context.allocator)
	defer destroy_env_paths(env, context.allocator)
	out, emsg, fok := format_info_output_checked(env, opts.format, context.allocator)
	defer delete(out)
	defer delete(emsg)
	if !fok {
		fmt.eprintf("error: %s\n", emsg)
		return 1
	}
	fmt.print(out)
	return 0
}
