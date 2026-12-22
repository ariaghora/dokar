package dokar

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "oci"
import "vmm"

// =============================================================================
// Runtime HEALTHCHECK Configuration, Pure State Machine, and Daemonless Runner
// =============================================================================

HEALTHCHECK_DEFAULT_INTERVAL_NS       :: i64(30) * 1_000_000_000
HEALTHCHECK_DEFAULT_TIMEOUT_NS        :: i64(30) * 1_000_000_000
HEALTHCHECK_DEFAULT_START_PERIOD_NS   :: i64(0)
HEALTHCHECK_DEFAULT_START_INTERVAL_NS :: i64(5) * 1_000_000_000
HEALTHCHECK_DEFAULT_RETRIES           :: 3
HEALTHCHECK_MAX_LOG_ENTRIES           :: 5
HEALTHCHECK_MAX_OUTPUT_BYTES          :: 4096

Healthcheck_Config :: struct {
	test:              []string, // e.g. ["CMD-SHELL", "..."], ["CMD", ...], or ["NONE"]
	interval_ns:       i64,      // nanoseconds; 0 = default (30s)
	timeout_ns:        i64,      // nanoseconds; 0 = default (30s)
	start_period_ns:   i64,      // nanoseconds; 0 = none
	start_interval_ns: i64,      // nanoseconds; 0 = fallback to interval in state machine
	retries:           int,      // consecutive failures; 0 = default (3)
	disabled:          bool,     // true when --no-healthcheck or test == ["NONE"]
}

Healthcheck_CLI_Flags :: struct {
	cmd:                string,
	has_cmd:            bool,
	exec_test:          [dynamic]string, // Optional direct exec/JSON test override (--health-test-json)
	has_exec_test:      bool,
	interval_ns:        i64,
	has_interval:       bool,
	timeout_ns:         i64,
	has_timeout:        bool,
	start_period_ns:    i64,
	has_start_period:   bool,
	start_interval_ns:  i64,
	has_start_interval: bool,
	retries:            int,
	has_retries:        bool,
	no_healthcheck:     bool,
}

Health_Log_Entry :: struct {
	start:     string, // RFC3339 UTC timestamp
	end:       string, // RFC3339 UTC timestamp
	exit_code: int,
	output:    string, // capped to HEALTHCHECK_MAX_OUTPUT_BYTES
}

Health_State :: struct {
	status:         string, // "", "starting", "healthy", "unhealthy"
	failing_streak: int,
	log:            []Health_Log_Entry, // chronological, capped to last 5 entries
}

Health_Status :: enum {
	None,
	Starting,
	Healthy,
	Unhealthy,
}

Health_Probe_Result :: struct {
	start_unix_ns: i64,
	end_unix_ns:   i64,
	exit_code:     int,
	output:        string,
	timed_out:     bool,
}

// Pure, deterministic healthcheck state machine (unit-testable with fake clock/probes).
Health_Machine :: struct {
	cfg:            Healthcheck_Config,
	status:         Health_Status,
	failing_streak: int,
	ever_healthy:   bool,
	log:            [dynamic]Health_Log_Entry,
}

destroy_healthcheck_config :: proc(cfg: ^Healthcheck_Config, allocator := context.allocator) {
	for s in cfg.test do delete(s, allocator)
	delete(cfg.test, allocator)
	cfg^ = {}
}

clone_healthcheck_config :: proc(src: Healthcheck_Config, allocator := context.allocator) -> Healthcheck_Config {
	dst := Healthcheck_Config{
		interval_ns       = src.interval_ns,
		timeout_ns        = src.timeout_ns,
		start_period_ns   = src.start_period_ns,
		start_interval_ns = src.start_interval_ns,
		retries           = src.retries,
		disabled          = src.disabled,
	}
	if len(src.test) > 0 {
		t := make([]string, len(src.test), allocator)
		for s, i in src.test {
			t[i] = strings.clone(s, allocator)
		}
		dst.test = t
	}
	return dst
}

destroy_healthcheck_cli_flags :: proc(f: ^Healthcheck_CLI_Flags, allocator := context.allocator) {
	for s in f.exec_test do delete(s, allocator)
	delete(f.exec_test)
	f^ = {}
}

destroy_health_log_entry :: proc(e: ^Health_Log_Entry, allocator := context.allocator) {
	delete(e.start, allocator)
	delete(e.end, allocator)
	delete(e.output, allocator)
	e^ = {}
}

destroy_health_state :: proc(st: ^Health_State, allocator := context.allocator) {
	delete(st.status, allocator)
	for &e in st.log {
		destroy_health_log_entry(&e, allocator)
	}
	delete(st.log, allocator)
	st^ = {}
}

clone_health_state :: proc(src: Health_State, allocator := context.allocator) -> Health_State {
	dst := Health_State{
		status         = strings.clone(src.status, allocator) if len(src.status) > 0 else "",
		failing_streak = src.failing_streak,
	}
	if len(src.log) > 0 {
		entries := make([]Health_Log_Entry, len(src.log), allocator)
		for e, i in src.log {
			entries[i] = Health_Log_Entry{
				start     = strings.clone(e.start, allocator),
				end       = strings.clone(e.end, allocator),
				exit_code = e.exit_code,
				output    = strings.clone(e.output, allocator),
			}
		}
		dst.log = entries
	}
	return dst
}

health_status_string :: proc(st: Health_Status) -> string {
	switch st {
	case .None:      return ""
	case .Starting:  return "starting"
	case .Healthy:   return "healthy"
	case .Unhealthy: return "unhealthy"
	}
	return ""
}

healthcheck_is_active :: proc(cfg: Healthcheck_Config) -> bool {
	if cfg.disabled || len(cfg.test) == 0 {
		return false
	}
	if cfg.test[0] == "NONE" {
		return false
	}
	return true
}

healthcheck_has_config :: proc(cfg: Healthcheck_Config) -> bool {
	return cfg.disabled || len(cfg.test) > 0
}

healthcheck_effective_interval_ns :: proc(cfg: Healthcheck_Config) -> i64 {
	return cfg.interval_ns if cfg.interval_ns > 0 else HEALTHCHECK_DEFAULT_INTERVAL_NS
}

healthcheck_effective_timeout_ns :: proc(cfg: Healthcheck_Config) -> i64 {
	return cfg.timeout_ns if cfg.timeout_ns > 0 else HEALTHCHECK_DEFAULT_TIMEOUT_NS
}

healthcheck_effective_retries :: proc(cfg: Healthcheck_Config) -> int {
	return cfg.retries if cfg.retries > 0 else HEALTHCHECK_DEFAULT_RETRIES
}

// Parses a non-negative Go/Docker duration string (e.g. "0s", "0", "500ms", "2s", "1m30s", "1h", "1.5s")
// into nanoseconds. Rejects empty, negative, or malformed durations.
parse_healthcheck_duration_ns :: proc(s: string) -> (ns: i64, ok: bool) {
	if len(s) == 0 || s[0] == '-' || s[0] == '+' {
		return 0, false
	}
	if s == "0" {
		return 0, true
	}

	i := 0
	n := len(s)
	total: u128 = 0
	max_ns := u128(max(i64))

	for i < n {
		whole: u128 = 0
		frac: u128 = 0
		frac_scale: u128 = 1
		has_digits := false

		for i < n && s[i] >= '0' && s[i] <= '9' {
			has_digits = true
			whole = whole * 10 + u128(s[i] - '0')
			if whole > max_ns {
				return 0, false
			}
			i += 1
		}
		if i < n && s[i] == '.' {
			i += 1
			for i < n && s[i] >= '0' && s[i] <= '9' {
				has_digits = true
				if frac_scale < 1_000_000_000 {
					frac = frac * 10 + u128(s[i] - '0')
					frac_scale *= 10
				}
				i += 1
			}
		}
		if !has_digits || i >= n {
			return 0, false
		}

		unit_start := i
		for i < n && !(s[i] >= '0' && s[i] <= '9') && s[i] != '.' {
			i += 1
		}
		unit := s[unit_start:i]
		unit_ns: u128 = 0
		switch unit {
		case "ns":
			unit_ns = 1
		case "us", "µs", "μs":
			unit_ns = 1_000
		case "ms":
			unit_ns = 1_000_000
		case "s":
			unit_ns = 1_000_000_000
		case "m":
			unit_ns = 60_000_000_000
		case "h":
			unit_ns = 3_600_000_000_000
		case:
			return 0, false
		}

		part := whole * unit_ns + (frac * unit_ns) / frac_scale
		if part > max_ns || total > max_ns - part {
			return 0, false
		}
		total += part
	}

	return i64(total), true
}

// Parses a JSON string array for --health-test-json (e.g. ["CMD", "test", "-f", "/tmp/ready"]).
parse_health_test_json :: proc(
	raw: string,
	allocator := context.allocator,
) -> (
	items: [dynamic]string,
	err_msg: string,
	ok: bool,
) {
	if len(raw) == 0 {
		return nil, "invalid --health-test-json: expected non-empty JSON string array", false
	}
	val, jerr := json.parse(transmute([]u8)raw, allocator = allocator)
	if jerr != .None {
		return nil, "invalid --health-test-json: malformed JSON", false
	}
	defer json.destroy_value(val, allocator)

	arr, is_arr := val.(json.Array)
	if !is_arr || len(arr) == 0 {
		return nil, "invalid --health-test-json: expected non-empty JSON string array", false
	}

	out := make([dynamic]string, 0, len(arr), allocator)
	for elem in arr {
		s, is_s := elem.(json.String)
		if !is_s {
			for prev in out do delete(prev, allocator)
			delete(out)
			return nil, "invalid --health-test-json: every element must be a JSON string", false
		}
		append(&out, strings.clone(s, allocator))
	}

	verb := out[0]
	if verb == "NONE" {
		if len(out) != 1 {
			for prev in out do delete(prev, allocator)
			delete(out)
			return nil, "invalid --health-test-json: NONE takes no additional arguments", false
		}
		return out, "", true
	}
	if verb != "CMD" && verb != "CMD-SHELL" {
		for prev in out do delete(prev, allocator)
		delete(out)
		return nil, "invalid --health-test-json: first element must be CMD, CMD-SHELL, or NONE", false
	}
	if len(out) < 2 || len(out[1]) == 0 {
		for prev in out do delete(prev, allocator)
		delete(out)
		return nil, "invalid --health-test-json: CMD/CMD-SHELL requires at least one command argument", false
	}
	return out, "", true
}

healthcheck_cli_has_any_health_flag :: proc(f: Healthcheck_CLI_Flags) -> bool {
	return f.has_cmd || f.has_exec_test || f.has_interval || f.has_timeout || f.has_start_period || f.has_start_interval || f.has_retries
}

// Merges optional OCI image HEALTHCHECK with CLI --health-* / --no-healthcheck overrides
// matching Docker Engine semantics.
resolve_effective_healthcheck :: proc(
	has_img_hc: bool,
	img_hc: oci.Healthcheck_Config,
	cli: Healthcheck_CLI_Flags,
	allocator := context.allocator,
) -> Healthcheck_Config {
	if cli.no_healthcheck {
		t := make([]string, 1, allocator)
		t[0] = strings.clone("NONE", allocator)
		return Healthcheck_Config{
			test     = t,
			disabled = true,
		}
	}

	img_disabled := has_img_hc && len(img_hc.test) > 0 && img_hc.test[0] == "NONE"

	test: []string
	if cli.has_exec_test {
		if len(cli.exec_test) == 1 && cli.exec_test[0] == "NONE" {
			t := make([]string, 1, allocator)
			t[0] = strings.clone("NONE", allocator)
			return Healthcheck_Config{
				test     = t,
				disabled = true,
			}
		}
		if len(cli.exec_test) > 0 {
			t := make([]string, len(cli.exec_test), allocator)
			for s, i in cli.exec_test {
				t[i] = strings.clone(s, allocator)
			}
			test = t
		}
	} else if cli.has_cmd {
		t := make([]string, 2, allocator)
		t[0] = strings.clone("CMD-SHELL", allocator)
		t[1] = strings.clone(cli.cmd, allocator)
		test = t
	} else if has_img_hc && !img_disabled && len(img_hc.test) > 0 {
		t := make([]string, len(img_hc.test), allocator)
		for s, i in img_hc.test {
			t[i] = strings.clone(s, allocator)
		}
		test = t
	} else if img_disabled {
		t := make([]string, 1, allocator)
		t[0] = strings.clone("NONE", allocator)
		return Healthcheck_Config{
			test     = t,
			disabled = true,
		}
	} else {
		return Healthcheck_Config{}
	}

	use_img_defaults := has_img_hc && !img_disabled

	interval_ns := img_hc.interval if use_img_defaults else i64(0)
	if cli.has_interval {
		interval_ns = cli.interval_ns
	}
	timeout_ns := img_hc.timeout if use_img_defaults else i64(0)
	if cli.has_timeout {
		timeout_ns = cli.timeout_ns
	}
	start_period_ns := img_hc.start_period if use_img_defaults else i64(0)
	if cli.has_start_period {
		start_period_ns = cli.start_period_ns
	}
	start_interval_ns := img_hc.start_interval if use_img_defaults else i64(0)
	if cli.has_start_interval {
		start_interval_ns = cli.start_interval_ns
	} else if start_period_ns > 0 && start_interval_ns == 0 {
		// Default start_interval is 5s (capped to effective interval so short intervals aren't slowed down).
		eff_interval := interval_ns if interval_ns > 0 else HEALTHCHECK_DEFAULT_INTERVAL_NS
		start_interval_ns = min(HEALTHCHECK_DEFAULT_START_INTERVAL_NS, eff_interval)
	}
	retries := img_hc.retries if use_img_defaults else 0
	if cli.has_retries {
		retries = cli.retries
	}

	return Healthcheck_Config{
		test              = test,
		interval_ns       = interval_ns,
		timeout_ns        = timeout_ns,
		start_period_ns   = start_period_ns,
		start_interval_ns = start_interval_ns,
		retries           = retries,
		disabled          = false,
	}
}

// Converts Healthcheck_Config.test into guest exec argv.
// Returns non-owning slices pointing into cfg.test (or static "/bin/sh", "-c").
healthcheck_build_probe_argv :: proc(
	cfg: Healthcheck_Config,
	shell_buf: ^[3]string,
) -> (
	argv: []string,
	ok: bool,
) {
	if !healthcheck_is_active(cfg) || len(cfg.test) < 2 {
		return nil, false
	}
	switch cfg.test[0] {
	case "CMD-SHELL":
		if len(cfg.test[1]) == 0 {
			return nil, false
		}
		shell_buf[0] = "/bin/sh"
		shell_buf[1] = "-c"
		shell_buf[2] = cfg.test[1]
		return shell_buf[:], true
	case "CMD":
		if len(cfg.test[1]) == 0 {
			return nil, false
		}
		return cfg.test[1:], true
	}
	return nil, false
}

// Formats Unix epoch nanoseconds as RFC3339 UTC timestamp ("YYYY-MM-DDTHH:MM:SS[.nnnnnnnnn]Z").
format_unix_ns_rfc3339 :: proc(unix_ns: i64, allocator := context.allocator) -> string {
	sec := unix_ns / 1_000_000_000
	nsec := unix_ns % 1_000_000_000
	if nsec < 0 {
		nsec += 1_000_000_000
		sec -= 1
	}
	base := format_unix_rfc3339(sec, allocator)
	if nsec == 0 {
		return base
	}
	defer delete(base, allocator)
	prefix := base[:len(base) - 1]
	frac_buf: [10]u8
	frac_s := fmt.bprintf(frac_buf[:], "%09d", nsec)
	end := len(frac_s)
	for end > 1 && frac_s[end - 1] == '0' {
		end -= 1
	}
	return fmt.aprintf("%s.%sZ", prefix, frac_s[:end], allocator = allocator)
}

// =============================================================================
// Pure Healthcheck State Machine
// =============================================================================

health_machine_init :: proc(
	m: ^Health_Machine,
	cfg: Healthcheck_Config,
	allocator := context.allocator,
) {
	m^ = Health_Machine{
		cfg    = cfg,
		status = .Starting if healthcheck_is_active(cfg) else .None,
		log    = make([dynamic]Health_Log_Entry, 0, HEALTHCHECK_MAX_LOG_ENTRIES + 1, allocator),
	}
}

health_machine_destroy :: proc(m: ^Health_Machine, allocator := context.allocator) {
	for &e in m.log {
		destroy_health_log_entry(&e, allocator)
	}
	delete(m.log)
	m^ = {}
}

health_machine_in_start_period :: proc(m: ^Health_Machine, elapsed_since_start_ns: i64) -> bool {
	if m.ever_healthy || m.cfg.start_period_ns <= 0 {
		return false
	}
	return elapsed_since_start_ns < m.cfg.start_period_ns
}

health_machine_next_delay_ns :: proc(m: ^Health_Machine, elapsed_since_start_ns: i64) -> i64 {
	if health_machine_in_start_period(m, elapsed_since_start_ns) {
		if m.cfg.start_interval_ns > 0 {
			return m.cfg.start_interval_ns
		}
		return healthcheck_effective_interval_ns(m.cfg)
	}
	return healthcheck_effective_interval_ns(m.cfg)
}

@(private)
truncate_health_output :: proc(raw: string, timed_out: bool, allocator := context.allocator) -> string {
	timeout_note :: "Health check exceeded timeout"
	if !timed_out {
		n := min(len(raw), HEALTHCHECK_MAX_OUTPUT_BYTES)
		return strings.clone(raw[:n], allocator)
	}
	if len(raw) == 0 {
		return strings.clone(timeout_note, allocator)
	}
	combined := fmt.aprintf("%s\n%s", raw, timeout_note, allocator = allocator)
	if len(combined) <= HEALTHCHECK_MAX_OUTPUT_BYTES {
		return combined
	}
	trimmed := strings.clone(combined[:HEALTHCHECK_MAX_OUTPUT_BYTES], allocator)
	delete(combined, allocator)
	return trimmed
}

health_machine_apply_probe :: proc(
	m: ^Health_Machine,
	res: Health_Probe_Result,
	elapsed_since_start_ns: i64,
	allocator := context.allocator,
) {
	if m.status == .None {
		return
	}

	eff_exit := -1 if res.timed_out else res.exit_code
	entry := Health_Log_Entry{
		start     = format_unix_ns_rfc3339(res.start_unix_ns, allocator),
		end       = format_unix_ns_rfc3339(res.end_unix_ns, allocator),
		exit_code = eff_exit,
		output    = truncate_health_output(res.output, res.timed_out, allocator),
	}

	append(&m.log, entry)
	for len(m.log) > HEALTHCHECK_MAX_LOG_ENTRIES {
		oldest := m.log[0]
		destroy_health_log_entry(&oldest, allocator)
		ordered_remove(&m.log, 0)
	}

	// Exit code 2 is reserved by Docker spec: record log entry, perform no state transition.
	if !res.timed_out && res.exit_code == 2 {
		return
	}

	if !res.timed_out && res.exit_code == 0 {
		m.status = .Healthy
		m.failing_streak = 0
		m.ever_healthy = true
		return
	}

	// Failed probe (non-zero exit code other than 2, or timeout).
	if health_machine_in_start_period(m, elapsed_since_start_ns) {
		// Failures during start_period do not count toward unhealthy retries.
		return
	}

	m.failing_streak += 1
	retries := healthcheck_effective_retries(m.cfg)
	if m.failing_streak >= retries {
		m.status = .Unhealthy
	}
}

health_machine_snapshot_state :: proc(
	m: ^Health_Machine,
	allocator := context.allocator,
) -> Health_State {
	st := Health_State{
		status         = strings.clone(health_status_string(m.status), allocator) if m.status != .None else "",
		failing_streak = m.failing_streak,
	}
	if len(m.log) > 0 {
		entries := make([]Health_Log_Entry, len(m.log), allocator)
		for e, i in m.log {
			entries[i] = Health_Log_Entry{
				start     = strings.clone(e.start, allocator),
				end       = strings.clone(e.end, allocator),
				exit_code = e.exit_code,
				output    = strings.clone(e.output, allocator),
			}
		}
		st.log = entries
	}
	return st
}

// =============================================================================
// In-Process Daemonless Exec-Socket Healthcheck Runner
// =============================================================================

Healthcheck_Runner_Config :: struct {
	healthcheck:    Healthcheck_Config,
	containers_dir: string,
	container_id:   string,
	exec_sock_path: string,
	workdir:        string,
	user_spec:      string,
	uid:            u32,
	has_uid:        bool,
	gid:            u32,
	has_gid:        bool,
	envs:           []string,
}

Healthcheck_Runner :: struct {
	cfg:            Healthcheck_Config,
	containers_dir: string,
	container_id:   string,
	exec_sock_path: string,
	workdir:        string,
	user_spec:      string,
	uid:            u32,
	has_uid:        bool,
	gid:            u32,
	has_gid:        bool,
	envs:           []string,

	wake_pipe:      [2]posix.FD,
	stop:           bool,
	started:        bool,
	th:             ^thread.Thread,
}

@(private = "file")
hc_set_fd_nonblock :: proc(fd: posix.FD) {
	fl := posix.fcntl(fd, .GETFL)
	if fl >= 0 {
		_ = posix.fcntl(fd, .SETFL, fl | posix.O_NONBLOCK)
	}
}

@(private = "file")
hc_sleep_interruptible :: proc(wake_read_fd: posix.FD, stop: ^bool, duration_ns: i64) -> bool {
	if duration_ns <= 0 {
		return !sync.atomic_load(stop)
	}
	start := time.tick_now()
	for !sync.atomic_load(stop) {
		elapsed_ns := i64(time.duration_nanoseconds(time.tick_since(start)))
		if elapsed_ns >= duration_ns {
			return true
		}
		rem_ns := duration_ns - elapsed_ns
		rem_ms := int((rem_ns + 999_999) / 1_000_000)
		if rem_ms < 1 {
			rem_ms = 1
		}
		if rem_ms > 1000 {
			rem_ms = 1000
		}
		pfd := posix.pollfd{fd = wake_read_fd, events = {.IN}}
		pr := posix.poll(&pfd, 1, c.int(rem_ms))
		if pr > 0 && (.IN in pfd.revents) {
			drain: [16]u8
			_ = posix.read(wake_read_fd, &drain[0], len(drain))
			if sync.atomic_load(stop) {
				return false
			}
		}
	}
	return false
}

@(private = "file")
hc_connect_exec_socket :: proc(sock_path: string) -> (fd: posix.FD, ok: bool) {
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

	sfd := posix.socket(.UNIX, .STREAM)
	if sfd < 0 {
		return -1, false
	}
	if posix.connect(sfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		posix.close(sfd)
		return -1, false
	}
	return sfd, true
}

@(private = "file")
hc_write_all_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, &data[off], c.size_t(rem))
		if n > 0 {
			off += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		return false
	}
	return true
}

@(private = "file")
hc_send_sigkill :: proc(sfd: posix.FD) {
	buf := make([dynamic]u8, 0, vmm.EXEC_HEADER_SIZE + 4)
	defer delete(buf)
	if vmm.exec_encode_signal(&buf, u32(posix.Signal.SIGKILL)) {
		_ = hc_write_all_fd(sfd, buf[:])
	}
}

@(private = "file")
hc_append_capped :: proc(dst: []u8, dst_len: ^int, src: []u8) {
	if len(src) == 0 || dst_len^ >= len(dst) {
		return
	}
	take := min(len(src), len(dst) - dst_len^)
	copy(dst[dst_len^ : dst_len^ + take], src[:take])
	dst_len^ += take
}

@(private = "file")
hc_run_single_probe :: proc(
	r: ^Healthcheck_Runner,
	argv: []string,
	timeout_ns: i64,
	out_buf: []u8,
) -> (
	res: Health_Probe_Result,
	aborted: bool,
) {
	res.start_unix_ns = time.now()._nsec
	probe_tick := time.tick_now()

	// Wait until exec_sock_path is accepting connections (or stop/timeout).
	sfd := posix.FD(-1)
	for !sync.atomic_load(&r.stop) {
		fd, cok := hc_connect_exec_socket(r.exec_sock_path)
		if cok {
			sfd = fd
			break
		}
		elapsed := i64(time.duration_nanoseconds(time.tick_since(probe_tick)))
		if elapsed >= timeout_ns {
			res.end_unix_ns = time.now()._nsec
			res.timed_out = true
			res.exit_code = -1
			return res, false
		}
		if !hc_sleep_interruptible(r.wake_pipe[0], &r.stop, min(i64(25_000_000), timeout_ns - elapsed)) {
			return {}, true
		}
	}
	if sync.atomic_load(&r.stop) || sfd < 0 {
		if sfd >= 0 {
			posix.close(sfd)
		}
		return {}, true
	}
	defer posix.close(sfd)

	envs_slice := r.envs
	if len(envs_slice) > 256 {
		envs_slice = envs_slice[:256]
	}

	start_pl := make([dynamic]u8, 0, 512)
	defer delete(start_pl)
	start_req := vmm.Exec_Start_Request{
		use_tty    = false,
		stdin_open = false,
		has_uid    = r.has_uid,
		has_gid    = r.has_gid,
		detach     = false,
		rows       = 24,
		cols       = 80,
		uid        = r.uid,
		gid        = r.gid,
		user_spec  = r.user_spec,
		workdir    = r.workdir,
		argv       = argv,
		envs       = envs_slice,
	}
	if !vmm.exec_encode_start_payload(&start_pl, start_req) {
		res.end_unix_ns = time.now()._nsec
		res.exit_code = -1
		res.output = "healthcheck request exceeds exec protocol limits"
		return res, false
	}

	tx_frame := make([dynamic]u8, 0, len(start_pl) + vmm.EXEC_HEADER_SIZE)
	defer delete(tx_frame)
	if !vmm.exec_encode_frame(&tx_frame, .Start, start_pl[:]) {
		res.end_unix_ns = time.now()._nsec
		res.exit_code = -1
		res.output = "failed to encode healthcheck exec frame"
		return res, false
	}
	if !hc_write_all_fd(sfd, tx_frame[:]) {
		if sync.atomic_load(&r.stop) {
			return {}, true
		}
		res.end_unix_ns = time.now()._nsec
		res.exit_code = -1
		res.output = "failed to send healthcheck probe over exec socket"
		return res, false
	}

	parser: vmm.Exec_Frame_Parser
	vmm.exec_parser_init(&parser)
	defer vmm.exec_parser_destroy(&parser)

	out_len := 0
	sock_buf: [4096]u8

	for !sync.atomic_load(&r.stop) {
		elapsed := i64(time.duration_nanoseconds(time.tick_since(probe_tick)))
		if elapsed >= timeout_ns {
			hc_send_sigkill(sfd)
			res.end_unix_ns = time.now()._nsec
			res.timed_out = true
			res.exit_code = -1
			res.output = string(out_buf[:out_len])
			return res, false
		}
		rem_ms := int((timeout_ns - elapsed + 999_999) / 1_000_000)
		if rem_ms < 1 {
			rem_ms = 1
		}
		if rem_ms > 500 {
			rem_ms = 500
		}

		pfds := [2]posix.pollfd{
			{fd = sfd, events = {.IN}},
			{fd = r.wake_pipe[0], events = {.IN}},
		}
		pr := posix.poll(&pfds[0], 2, c.int(rem_ms))
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if (.IN in pfds[1].revents) {
			drain: [16]u8
			_ = posix.read(r.wake_pipe[0], &drain[0], len(drain))
			if sync.atomic_load(&r.stop) {
				hc_send_sigkill(sfd)
				return {}, true
			}
		}
		if (.IN in pfds[0].revents) || (.HUP in pfds[0].revents) || (.ERR in pfds[0].revents) {
			nr := posix.read(sfd, &sock_buf[0], len(sock_buf))
			if nr < 0 {
				if posix.errno() == .EINTR || posix.errno() == .EAGAIN {
					continue
				}
				if sync.atomic_load(&r.stop) {
					return {}, true
				}
				res.end_unix_ns = time.now()._nsec
				res.exit_code = -1
				res.output = string(out_buf[:out_len])
				return res, false
			}
			if nr == 0 {
				if sync.atomic_load(&r.stop) {
					return {}, true
				}
				res.end_unix_ns = time.now()._nsec
				res.exit_code = -1
				res.output = string(out_buf[:out_len])
				return res, false
			}
			for pos := 0; pos < int(nr); {
				cons, frame, st := vmm.exec_parser_feed(&parser, sock_buf[pos:int(nr)])
				if cons <= 0 || st == .Protocol_Error {
					res.end_unix_ns = time.now()._nsec
					res.exit_code = -1
					res.output = string(out_buf[:out_len])
					return res, false
				}
				pos += cons
				if st != .Frame_Ready {
					continue
				}
				#partial switch frame.msg_type {
				case .Stdout, .Stderr, .Error:
					hc_append_capped(out_buf, &out_len, frame.payload)
				case .Exit:
					ec, eok := vmm.exec_decode_exit(frame.payload)
					res.end_unix_ns = time.now()._nsec
					res.exit_code = int(ec) if eok else -1
					res.output = string(out_buf[:out_len])
					return res, false
				}
			}
		}
	}

	if sync.atomic_load(&r.stop) {
		hc_send_sigkill(sfd)
		return {}, true
	}
	res.end_unix_ns = time.now()._nsec
	res.exit_code = -1
	res.output = string(out_buf[:out_len])
	return res, false
}

@(private = "file")
healthcheck_runner_proc :: proc(t: ^thread.Thread) {
	r := (^Healthcheck_Runner)(t.data)
	if r == nil {
		return
	}

	shell_buf: [3]string
	probe_argv, argv_ok := healthcheck_build_probe_argv(r.cfg, &shell_buf)
	if !argv_ok {
		return
	}

	machine: Health_Machine
	health_machine_init(&machine, r.cfg, context.allocator)
	defer health_machine_destroy(&machine, context.allocator)

	out_buf := make([]u8, HEALTHCHECK_MAX_OUTPUT_BYTES)
	defer delete(out_buf)

	start_tick := time.tick_now()
	timeout_ns := healthcheck_effective_timeout_ns(r.cfg)

	for !sync.atomic_load(&r.stop) {
		elapsed_ns := i64(time.duration_nanoseconds(time.tick_since(start_tick)))
		delay_ns := health_machine_next_delay_ns(&machine, elapsed_ns)
		if !hc_sleep_interruptible(r.wake_pipe[0], &r.stop, delay_ns) {
			break
		}
		if sync.atomic_load(&r.stop) {
			break
		}

		res, aborted := hc_run_single_probe(r, probe_argv, timeout_ns, out_buf)
		if aborted || sync.atomic_load(&r.stop) {
			break
		}

		after_ns := i64(time.duration_nanoseconds(time.tick_since(start_tick)))
		health_machine_apply_probe(&machine, res, after_ns, context.allocator)

		snap := health_machine_snapshot_state(&machine, context.allocator)
		_ = update_container_health(r.containers_dir, r.container_id, snap, context.allocator)
		destroy_health_state(&snap, context.allocator)
	}
}

healthcheck_runner_start :: proc(r: ^Healthcheck_Runner, cfg: Healthcheck_Runner_Config) -> bool {
	r^ = Healthcheck_Runner{wake_pipe = {-1, -1}}
	if !healthcheck_is_active(cfg.healthcheck) || len(cfg.exec_sock_path) == 0 || len(cfg.container_id) == 0 {
		return false
	}
	if posix.pipe(&r.wake_pipe) != .OK {
		r.wake_pipe = {-1, -1}
		return false
	}
	hc_set_fd_nonblock(r.wake_pipe[0])
	hc_set_fd_nonblock(r.wake_pipe[1])

	r.cfg = clone_healthcheck_config(cfg.healthcheck)
	r.containers_dir = strings.clone(cfg.containers_dir)
	r.container_id = strings.clone(cfg.container_id)
	r.exec_sock_path = strings.clone(cfg.exec_sock_path)
	r.workdir = strings.clone(cfg.workdir) if len(cfg.workdir) > 0 else ""
	r.user_spec = strings.clone(cfg.user_spec) if len(cfg.user_spec) > 0 else ""
	r.uid = cfg.uid
	r.has_uid = cfg.has_uid
	r.gid = cfg.gid
	r.has_gid = cfg.has_gid
	if len(cfg.envs) > 0 {
		envs := make([]string, len(cfg.envs))
		for e, i in cfg.envs {
			envs[i] = strings.clone(e)
		}
		r.envs = envs
	}

	r.th = thread.create(healthcheck_runner_proc)
	if r.th == nil {
		healthcheck_runner_cleanup_fields(r)
		return false
	}
	r.th.data = r
	r.started = true
	thread.start(r.th)
	return true
}

@(private = "file")
healthcheck_runner_cleanup_fields :: proc(r: ^Healthcheck_Runner) {
	if r.wake_pipe[0] >= 0 {
		posix.close(r.wake_pipe[0])
		r.wake_pipe[0] = -1
	}
	if r.wake_pipe[1] >= 0 {
		posix.close(r.wake_pipe[1])
		r.wake_pipe[1] = -1
	}
	destroy_healthcheck_config(&r.cfg)
	delete(r.containers_dir)
	delete(r.container_id)
	delete(r.exec_sock_path)
	delete(r.workdir)
	delete(r.user_spec)
	for e in r.envs do delete(e)
	delete(r.envs)
	r^ = Healthcheck_Runner{wake_pipe = {-1, -1}}
}

healthcheck_runner_stop :: proc(r: ^Healthcheck_Runner) {
	if !r.started {
		return
	}
	sync.atomic_store(&r.stop, true)
	if r.wake_pipe[1] >= 0 {
		b: u8 = 'S'
		_ = posix.write(r.wake_pipe[1], &b, 1)
	}
	if r.th != nil {
		thread.join(r.th)
		thread.destroy(r.th)
		r.th = nil
	}
	r.started = false
	healthcheck_runner_cleanup_fields(r)
}
