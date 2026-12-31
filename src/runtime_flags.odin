package dokar

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

import "net"
import "vmm"

// =============================================================================
// Runtime Flags: --restart, --add-host, --tmpfs, and Daemonless Restart Loop
// =============================================================================

Restart_Policy_Kind :: enum {
	No,
	Always,
	On_Failure,
	Unless_Stopped,
}

Restart_Policy :: struct {
	kind:            Restart_Policy_Kind,
	max_retry_count: int, // >0 limits on-failure retries; 0 = unlimited for on-failure
}

RESTART_BACKOFF_INITIAL_MS :: i64(100)
RESTART_BACKOFF_MAX_MS     :: i64(60_000)
RESTART_HEALTHY_RESET_MS   :: i64(10_000)

restart_policy_name :: proc(kind: Restart_Policy_Kind) -> string {
	switch kind {
	case .No:
		return "no"
	case .Always:
		return "always"
	case .On_Failure:
		return "on-failure"
	case .Unless_Stopped:
		return "unless-stopped"
	}
	return "no"
}

parse_restart_policy :: proc(raw: string) -> (policy: Restart_Policy, err_msg: string, ok: bool) {
	if len(raw) == 0 {
		return {}, "invalid --restart policy '' (expected no, always, on-failure[:max-retries], or unless-stopped)", false
	}
	if raw == "no" {
		return Restart_Policy{kind = .No}, "", true
	}
	if raw == "always" {
		return Restart_Policy{kind = .Always}, "", true
	}
	if raw == "unless-stopped" {
		return Restart_Policy{kind = .Unless_Stopped}, "", true
	}
	if raw == "on-failure" {
		return Restart_Policy{kind = .On_Failure, max_retry_count = 0}, "", true
	}
	if strings.has_prefix(raw, "on-failure:") {
		count_str := raw[len("on-failure:"):]
		if len(count_str) == 0 {
			return {}, "invalid --restart policy: missing retry count after 'on-failure:'", false
		}
		for i := 0; i < len(count_str); i += 1 {
			if count_str[i] < '0' || count_str[i] > '9' {
				return {}, "invalid --restart retry count (expected non-negative integer after 'on-failure:')", false
			}
		}
		n, nok := strconv.parse_int(count_str)
		if !nok || n < 0 {
			return {}, "invalid --restart retry count (expected non-negative integer after 'on-failure:')", false
		}
		return Restart_Policy{kind = .On_Failure, max_retry_count = n}, "", true
	}
	return {}, "invalid --restart policy (expected no, always, on-failure[:max-retries], or unless-stopped)", false
}

should_restart_container :: proc(
	policy: Restart_Policy,
	exit_code: int,
	restart_count: int,
	stop_requested: bool,
	manually_stopped: bool,
) -> bool {
	if stop_requested || manually_stopped {
		return false
	}
	switch policy.kind {
	case .No:
		return false
	case .Always:
		return true
	case .Unless_Stopped:
		return !manually_stopped
	case .On_Failure:
		if exit_code == 0 {
			return false
		}
		if policy.max_retry_count > 0 && restart_count >= policy.max_retry_count {
			return false
		}
		return true
	}
	return false
}

next_restart_backoff_ms :: proc(current_ms: i64, run_duration_ms: i64) -> i64 {
	if run_duration_ms >= RESTART_HEALTHY_RESET_MS {
		return RESTART_BACKOFF_INITIAL_MS
	}
	if current_ms <= 0 {
		return RESTART_BACKOFF_INITIAL_MS
	}
	doubled := current_ms * 2
	if doubled > RESTART_BACKOFF_MAX_MS {
		return RESTART_BACKOFF_MAX_MS
	}
	return doubled
}

// =============================================================================
// --add-host <hostname>:<ip|host-gateway>
// =============================================================================

destroy_extra_host :: proc(eh: ^vmm.Extra_Host, allocator := context.allocator) {
	delete(eh.hostname, allocator)
	eh^ = {}
}

destroy_extra_hosts :: proc(hosts: []vmm.Extra_Host, allocator := context.allocator) {
	for &h in hosts {
		destroy_extra_host(&h, allocator)
	}
}

@(private)
is_valid_extra_hostname :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > net.MAX_DNS_DOMAIN_LEN {
		return false
	}
	if host[0] == '.' || host[len(host) - 1] == '.' {
		return false
	}
	label_len := 0
	prev_char := u8(0)
	for i := 0; i < len(host); i += 1 {
		ch := host[i]
		if ch == '.' {
			if label_len == 0 || label_len > 63 || prev_char == '-' {
				return false
			}
			label_len = 0
			prev_char = ch
			continue
		}
		is_alnum := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')
		if !is_alnum && ch != '-' && ch != '_' {
			return false
		}
		if label_len == 0 && ch == '-' {
			return false
		}
		label_len += 1
		if label_len > 63 {
			return false
		}
		prev_char = ch
	}
	if label_len == 0 || prev_char == '-' {
		return false
	}
	return true
}

@(private)
parse_strict_ipv4 :: proc(s: string) -> (ip: [4]u8, ok: bool) {
	if len(s) == 0 {
		return {}, false
	}
	octet := 0
	val: u32 = 0
	digits := 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch >= '0' && ch <= '9' {
			val = val * 10 + u32(ch - '0')
			if val > 255 {
				return {}, false
			}
			digits += 1
		} else if ch == '.' {
			if digits == 0 || octet >= 3 {
				return {}, false
			}
			ip[octet] = u8(val)
			octet += 1
			val = 0
			digits = 0
		} else {
			return {}, false
		}
	}
	if digits == 0 || octet != 3 {
		return {}, false
	}
	ip[3] = u8(val)
	return ip, true
}

parse_add_host_spec :: proc(
	raw: string,
	allocator := context.allocator,
) -> (
	eh: vmm.Extra_Host,
	err_msg: string,
	ok: bool,
) {
	if len(raw) == 0 {
		return {}, strings.clone("--add-host spec cannot be empty (expected <hostname>:<ip|host-gateway>)", allocator), false
	}
	if strings.contains_rune(raw, 0) || strings.contains_rune(raw, '\n') || strings.contains_rune(raw, '\r') {
		return {}, strings.clone("--add-host spec contains invalid control characters", allocator), false
	}

	colon := strings.index_byte(raw, ':')
	if colon < 0 {
		return {}, fmt.aprintf("invalid --add-host '%s': missing ':' separator (expected <hostname>:<ip|host-gateway>)", raw, allocator = allocator), false
	}
	host_raw := raw[:colon]
	ip_raw := raw[colon + 1:]
	if strings.index_byte(ip_raw, ':') >= 0 {
		return {}, fmt.aprintf("invalid --add-host '%s': IPv6 or extra ':' not supported (expected IPv4 or 'host-gateway')", raw, allocator = allocator), false
	}
	if !is_valid_extra_hostname(host_raw) {
		return {}, fmt.aprintf("invalid --add-host hostname '%s' in '%s'", host_raw, raw, allocator = allocator), false
	}
	if len(ip_raw) == 0 {
		return {}, fmt.aprintf("invalid --add-host '%s': IP address cannot be empty", raw, allocator = allocator), false
	}

	ip: [4]u8
	if ip_raw == "host-gateway" {
		ip = net.DEFAULT_GATEWAY_IP
	} else {
		parsed_ip, ip_ok := parse_strict_ipv4(ip_raw)
		if !ip_ok {
			return {}, fmt.aprintf("invalid --add-host IP '%s' in '%s' (expected IPv4 address or 'host-gateway')", ip_raw, raw, allocator = allocator), false
		}
		ip = parsed_ip
	}

	return vmm.Extra_Host{
		hostname = strings.clone(host_raw, allocator),
		ip       = ip,
	}, "", true
}

format_extra_host_spec :: proc(eh: vmm.Extra_Host, allocator := context.allocator) -> string {
	return fmt.aprintf("%s:%d.%d.%d.%d", eh.hostname, eh.ip[0], eh.ip[1], eh.ip[2], eh.ip[3], allocator = allocator)
}

format_extra_hosts_for_state :: proc(hosts: []vmm.Extra_Host, allocator := context.allocator) -> []string {
	if len(hosts) == 0 {
		return nil
	}
	out := make([]string, len(hosts), allocator)
	for h, i in hosts {
		out[i] = format_extra_host_spec(h, allocator)
	}
	return out
}

parse_extra_hosts_from_state :: proc(specs: []string, allocator := context.allocator) -> []vmm.Extra_Host {
	if len(specs) == 0 {
		return nil
	}
	out := make([dynamic]vmm.Extra_Host, 0, len(specs), allocator)
	for s in specs {
		eh, emsg, ok := parse_add_host_spec(s, allocator)
		if !ok {
			delete(emsg, allocator)
			continue
		}
		append(&out, eh)
	}
	return out[:]
}

// =============================================================================
// --tmpfs <path[:options]>
// =============================================================================

destroy_tmpfs_mount :: proc(tm: ^vmm.Tmpfs_Mount, allocator := context.allocator) {
	delete(tm.guest_path, allocator)
	delete(tm.raw_opts, allocator)
	delete(tm.data_opts, allocator)
	tm^ = {}
}

destroy_tmpfs_mounts :: proc(mounts: []vmm.Tmpfs_Mount, allocator := context.allocator) {
	for &m in mounts {
		destroy_tmpfs_mount(&m, allocator)
	}
}

@(private)
validate_tmpfs_size_value :: proc(raw: string) -> (kernel_val: string, ok: bool) {
	if len(raw) == 0 {
		return "", false
	}
	last := raw[len(raw) - 1]
	digits := raw
	has_b_suffix := false
	is_percent := false
	switch last {
	case 'k', 'K', 'm', 'M', 'g', 'G':
		digits = raw[:len(raw) - 1]
	case 'b', 'B':
		digits = raw[:len(raw) - 1]
		has_b_suffix = true
	case '%':
		digits = raw[:len(raw) - 1]
		is_percent = true
	case '0' ..= '9':
		// raw byte count
	case:
		return "", false
	}
	if len(digits) == 0 {
		return "", false
	}
	num: u64 = 0
	for i := 0; i < len(digits); i += 1 {
		ch := digits[i]
		if ch < '0' || ch > '9' {
			return "", false
		}
		if num > (max(u64) - 9) / 10 {
			return "", false
		}
		num = num * 10 + u64(ch - '0')
	}
	if num == 0 {
		return "", false
	}
	if is_percent && num > 100 {
		return "", false
	}
	// Linux tmpfs memparse accepts raw bytes, k/m/g, or %, but not trailing 'b'.
	return digits if has_b_suffix else raw, true
}

@(private)
is_valid_octal_mode :: proc(raw: string) -> bool {
	if len(raw) == 0 || len(raw) > 4 {
		return false
	}
	for i := 0; i < len(raw); i += 1 {
		if raw[i] < '0' || raw[i] > '7' {
			return false
		}
	}
	return true
}

parse_tmpfs_spec :: proc(
	raw: string,
	allocator := context.allocator,
) -> (
	tm: vmm.Tmpfs_Mount,
	err_msg: string,
	ok: bool,
) {
	if len(raw) == 0 {
		return {}, strings.clone("--tmpfs spec cannot be empty (expected <container_path>[:options])", allocator), false
	}
	if strings.contains_rune(raw, 0) || strings.contains_rune(raw, '\n') || strings.contains_rune(raw, '\r') {
		return {}, strings.clone("--tmpfs spec contains invalid control characters", allocator), false
	}

	dest_raw := raw
	opts_raw := ""
	has_opts := false
	if colon := strings.index_byte(raw, ':'); colon >= 0 {
		dest_raw = raw[:colon]
		opts_raw = raw[colon + 1:]
		has_opts = true
		if strings.index_byte(opts_raw, ':') >= 0 {
			return {}, fmt.aprintf("invalid --tmpfs spec '%s': too many ':' segments (expected <container_path>[:options])", raw, allocator = allocator), false
		}
	}

	if len(dest_raw) == 0 || dest_raw[0] != '/' {
		return {}, fmt.aprintf("invalid --tmpfs path '%s': must be an absolute guest path starting with '/'", dest_raw, allocator = allocator), false
	}
	cleaned_dest, cerr := filepath.clean(dest_raw, allocator)
	if cerr != nil {
		return {}, strings.clone("failed to normalize --tmpfs path", allocator), false
	}
	if len(cleaned_dest) == 0 || cleaned_dest == "/" {
		delete(cleaned_dest, allocator)
		return {}, fmt.aprintf("invalid --tmpfs path '%s': destination cannot be root '/'", raw, allocator = allocator), false
	}

	read_only := false
	noexec := false
	nosuid := false
	nodev := false
	size_val := ""
	mode_val := ""

	if has_opts {
		if len(opts_raw) == 0 {
			delete(cleaned_dest, allocator)
			return {}, fmt.aprintf("invalid --tmpfs spec '%s': empty options after ':'", raw, allocator = allocator), false
		}
		has_ro := false
		has_rw := false
		rem := opts_raw
		for {
			comma := strings.index_byte(rem, ',')
			tok := rem if comma < 0 else rem[:comma]
			if len(tok) == 0 {
				delete(cleaned_dest, allocator)
				return {}, fmt.aprintf("invalid --tmpfs spec '%s': empty option in '%s'", raw, opts_raw, allocator = allocator), false
			}
			if eq := strings.index_byte(tok, '='); eq >= 0 {
				key := tok[:eq]
				val := tok[eq + 1:]
				switch key {
				case "size":
					kval, sok := validate_tmpfs_size_value(val)
					if !sok {
						delete(cleaned_dest, allocator)
						return {}, fmt.aprintf("invalid --tmpfs size '%s' in '%s' (expected positive size like 16m, 64k, 1g, bytes, or %%)", val, raw, allocator = allocator), false
					}
					size_val = kval
				case "mode":
					if !is_valid_octal_mode(val) {
						delete(cleaned_dest, allocator)
						return {}, fmt.aprintf("invalid --tmpfs mode '%s' in '%s' (expected 1-4 octal digits, e.g. 1777 or 0755)", val, raw, allocator = allocator), false
					}
					mode_val = val
				case:
					delete(cleaned_dest, allocator)
					return {}, fmt.aprintf("unknown --tmpfs option '%s' in '%s' (supported: rw, ro, noexec, nosuid, nodev, size=..., mode=...)", tok, raw, allocator = allocator), false
				}
			} else {
				switch tok {
				case "rw":
					has_rw = true
				case "ro":
					has_ro = true
				case "noexec":
					noexec = true
				case "exec":
					noexec = false
				case "nosuid":
					nosuid = true
				case "suid":
					nosuid = false
				case "nodev":
					nodev = true
				case "dev":
					nodev = false
				case:
					delete(cleaned_dest, allocator)
					return {}, fmt.aprintf("unknown --tmpfs option '%s' in '%s' (supported: rw, ro, noexec, nosuid, nodev, size=..., mode=...)", tok, raw, allocator = allocator), false
				}
			}
			if comma < 0 {
				break
			}
			rem = rem[comma + 1:]
		}
		if has_ro && has_rw {
			delete(cleaned_dest, allocator)
			return {}, fmt.aprintf("conflicting --tmpfs options 'ro' and 'rw' in '%s'", raw, allocator = allocator), false
		}
		read_only = has_ro
	}

	data_opts := ""
	if len(size_val) > 0 && len(mode_val) > 0 {
		data_opts = fmt.aprintf("size=%s,mode=%s", size_val, mode_val, allocator = allocator)
	} else if len(size_val) > 0 {
		data_opts = fmt.aprintf("size=%s", size_val, allocator = allocator)
	} else if len(mode_val) > 0 {
		data_opts = fmt.aprintf("mode=%s", mode_val, allocator = allocator)
	}

	return vmm.Tmpfs_Mount{
		guest_path = cleaned_dest,
		raw_opts   = strings.clone(opts_raw, allocator) if len(opts_raw) > 0 else "",
		data_opts  = data_opts,
		read_only  = read_only,
		noexec     = noexec,
		nosuid     = nosuid,
		nodev      = nodev,
	}, "", true
}

format_tmpfs_spec :: proc(tm: vmm.Tmpfs_Mount, allocator := context.allocator) -> string {
	if len(tm.raw_opts) > 0 {
		return fmt.aprintf("%s:%s", tm.guest_path, tm.raw_opts, allocator = allocator)
	}
	return strings.clone(tm.guest_path, allocator)
}

format_tmpfs_specs_for_state :: proc(mounts: []vmm.Tmpfs_Mount, allocator := context.allocator) -> []string {
	if len(mounts) == 0 {
		return nil
	}
	out := make([]string, len(mounts), allocator)
	for m, i in mounts {
		out[i] = format_tmpfs_spec(m, allocator)
	}
	return out
}

parse_tmpfs_from_state :: proc(specs: []string, allocator := context.allocator) -> []vmm.Tmpfs_Mount {
	if len(specs) == 0 {
		return nil
	}
	out := make([dynamic]vmm.Tmpfs_Mount, 0, len(specs), allocator)
	for s in specs {
		tm, emsg, ok := parse_tmpfs_spec(s, allocator)
		if !ok {
			delete(emsg, allocator)
			continue
		}
		append(&out, tm)
	}
	return out[:]
}

// =============================================================================
// Linux Capabilities (--cap-add / --cap-drop)
// =============================================================================

LINUX_CAP_COUNT :: u32(41) // Linux 6.12: CAP_CHOWN (0) .. CAP_CHECKPOINT_RESTORE (40)
ALL_VALID_CAPS_MASK :: (u64(1) << LINUX_CAP_COUNT) - 1

// Matches guest/init.odin default dropped capability set (13 privileged caps dropped by default).
DEFAULT_DROPPED_CAPS_MASK :: u64(
	(u64(1) << 16) | // SYS_MODULE
	(u64(1) << 17) | // SYS_RAWIO
	(u64(1) << 18) | // SYS_CHROOT
	(u64(1) << 19) | // SYS_PTRACE
	(u64(1) << 21) | // SYS_ADMIN
	(u64(1) << 22) | // SYS_BOOT
	(u64(1) << 25) | // SYS_TIME
	(u64(1) << 27) | // MKNOD
	(u64(1) << 32) | // MAC_OVERRIDE
	(u64(1) << 33) | // MAC_ADMIN
	(u64(1) << 34) | // SYSLOG
	(u64(1) << 38) | // PERFMON
	(u64(1) << 39),  // BPF
)

@(rodata)
LINUX_CAPABILITY_NAMES := [41]string{
	0  = "CHOWN",
	1  = "DAC_OVERRIDE",
	2  = "DAC_READ_SEARCH",
	3  = "FOWNER",
	4  = "FSETID",
	5  = "KILL",
	6  = "SETGID",
	7  = "SETUID",
	8  = "SETPCAP",
	9  = "LINUX_IMMUTABLE",
	10 = "NET_BIND_SERVICE",
	11 = "NET_BROADCAST",
	12 = "NET_ADMIN",
	13 = "NET_RAW",
	14 = "IPC_LOCK",
	15 = "IPC_OWNER",
	16 = "SYS_MODULE",
	17 = "SYS_RAWIO",
	18 = "SYS_CHROOT",
	19 = "SYS_PTRACE",
	20 = "SYS_PACCT",
	21 = "SYS_ADMIN",
	22 = "SYS_BOOT",
	23 = "SYS_NICE",
	24 = "SYS_RESOURCE",
	25 = "SYS_TIME",
	26 = "SYS_TTY_CONFIG",
	27 = "MKNOD",
	28 = "LEASE",
	29 = "AUDIT_WRITE",
	30 = "AUDIT_CONTROL",
	31 = "SETFCAP",
	32 = "MAC_OVERRIDE",
	33 = "MAC_ADMIN",
	34 = "SYSLOG",
	35 = "WAKE_ALARM",
	36 = "BLOCK_SUSPEND",
	37 = "AUDIT_READ",
	38 = "PERFMON",
	39 = "BPF",
	40 = "CHECKPOINT_RESTORE",
}

// Parses a Linux capability name (0..40) or special keyword "ALL", case-insensitively,
// accepting both "SYS_ADMIN" and "CAP_SYS_ADMIN" forms. Returns canonical uppercase
// Docker CLI name without the "CAP_" prefix (static string slice, zero allocations).
parse_linux_capability :: proc(raw: string) -> (canonical: string, cap_num: u32, is_all: bool, ok: bool) {
	if len(raw) == 0 || len(raw) > 32 {
		return "", 0, false, false
	}
	upper_buf: [32]u8
	for i := 0; i < len(raw); i += 1 {
		ch := raw[i]
		if ch >= 'a' && ch <= 'z' {
			upper_buf[i] = ch - ('a' - 'A')
		} else if (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' {
			upper_buf[i] = ch
		} else {
			return "", 0, false, false
		}
	}
	upper := string(upper_buf[:len(raw)])
	if upper == "ALL" {
		return "ALL", 0, true, true
	}
	if strings.has_prefix(upper, "CAP_") {
		upper = upper[4:]
	}
	if len(upper) == 0 {
		return "", 0, false, false
	}
	for name, idx in LINUX_CAPABILITY_NAMES {
		if name == upper {
			return name, u32(idx), false, true
		}
	}
	return "", 0, false, false
}

// Computes the resolved 64-bit guest capability drop bitmask following Docker CLI precedence:
// - Neither --cap-add nor --cap-drop: DEFAULT_DROPPED_CAPS_MASK (has_custom = false)
// - If cap_drop contains ALL: start with ALL_VALID_CAPS_MASK
// - Apply explicit cap_drop bits (drop_mask |= bit)
// - If cap_add contains ALL: drop_mask = explicit_drop_mask (clear all, re-apply explicit drops)
// - Otherwise: apply explicit cap_add bits (drop_mask &= ~bit)
resolve_cap_drop_mask :: proc(
	cap_add: []string,
	cap_drop: []string,
) -> (
	mask: u64,
	has_custom: bool,
	bad_cap: string,
	ok: bool,
) {
	if len(cap_add) == 0 && len(cap_drop) == 0 {
		return DEFAULT_DROPPED_CAPS_MASK, false, "", true
	}
	drop_all := false
	add_all := false
	explicit_drop_mask: u64 = 0
	explicit_add_mask: u64 = 0

	for c in cap_drop {
		_, num, is_all, cok := parse_linux_capability(c)
		if !cok {
			return 0, false, c, false
		}
		if is_all {
			drop_all = true
		} else {
			explicit_drop_mask |= (u64(1) << num)
		}
	}
	for c in cap_add {
		_, num, is_all, cok := parse_linux_capability(c)
		if !cok {
			return 0, false, c, false
		}
		if is_all {
			add_all = true
		} else {
			explicit_add_mask |= (u64(1) << num)
		}
	}

	drop_mask := DEFAULT_DROPPED_CAPS_MASK
	if drop_all {
		drop_mask = ALL_VALID_CAPS_MASK
	}
	drop_mask |= explicit_drop_mask
	if add_all {
		drop_mask = explicit_drop_mask
	} else {
		drop_mask &= ~explicit_add_mask
	}
	return drop_mask, true, "", true
}

// =============================================================================
// Daemonless Restart Supervision Loop (0 B idle RAM when no containers run)
// =============================================================================

Supervised_Boot_Result :: struct {
	exit_code:         int,
	restart_count:     int,
	last_boot_result:  vmm.Boot_Result,
	stopped_by_signal: bool,
}

run_supervised_boot :: proc(
	base_cfg: vmm.Boot_Config,
	policy: Restart_Policy,
	containers_dir: string,
	container_id: string,
	orig_port_forwards: []vmm.Port_Forward,
	ports_ctx: ^Run_Ports_Bound_Ctx,
	healthcheck := Healthcheck_Config{},
) -> Supervised_Boot_Result {
	is_supervised := policy.kind != .No
	vmm.reset_stop_signal()
	if is_supervised {
		vmm.supervisor_signal_arm()
	}
	defer if is_supervised {
		vmm.supervisor_signal_disarm()
	}

	attempt_pfs := make([]vmm.Port_Forward, len(orig_port_forwards))
	defer delete(attempt_pfs)

	restart_count := 0
	backoff_ms := i64(0)

	for {
		if len(orig_port_forwards) > 0 {
			copy(attempt_pfs, orig_port_forwards)
		}

		attempt_cfg := base_cfg
		attempt_cfg.port_forwards = attempt_pfs
		if restart_count > 0 && ports_ctx != nil {
			// Ready file was already signaled and removed on the first boot attempt.
			ports_ctx.ready_path = ""
		}

		hc_runner: Healthcheck_Runner
		hc_active := healthcheck_is_active(healthcheck)
		if hc_active {
			if restart_count > 0 {
				_ = reset_container_health_starting(containers_dir, container_id, context.allocator)
			}
			_ = healthcheck_runner_start(&hc_runner, Healthcheck_Runner_Config{
				healthcheck    = healthcheck,
				containers_dir = containers_dir,
				container_id   = container_id,
				exec_sock_path = attempt_cfg.exec_sock_path,
				workdir        = attempt_cfg.workdir,
				user_spec      = attempt_cfg.user_spec,
				uid            = attempt_cfg.uid,
				has_uid        = attempt_cfg.has_uid,
				gid            = attempt_cfg.gid,
				has_gid        = attempt_cfg.has_gid,
				envs           = attempt_cfg.envs,
			})
		}

		attempt_start := time.tick_now()
		res := vmm.boot(attempt_cfg)
		run_ms := i64(time.duration_milliseconds(time.tick_since(attempt_start)))

		if hc_active {
			healthcheck_runner_stop(&hc_runner)
		}

		if res.stop_reason == .Error {
			return Supervised_Boot_Result{
				exit_code        = 1,
				restart_count    = restart_count,
				last_boot_result = res,
			}
		}

		exit_code := 1
		if res.has_exit_code {
			exit_code = res.exit_code
		} else if res.stop_reason == .System_Off || res.stop_reason == .CPU_Off {
			exit_code = 0
		}

		sig := vmm.stop_signal_received()
		stop_requested := sig != 0
		manually_stopped := is_container_manually_stopped(containers_dir, container_id, context.allocator)
		if stop_requested && !manually_stopped {
			_ = mark_container_manually_stopped(containers_dir, container_id, true, context.allocator)
			manually_stopped = true
		}

		if !should_restart_container(policy, exit_code, restart_count, stop_requested, manually_stopped) {
			return Supervised_Boot_Result{
				exit_code         = exit_code,
				restart_count     = restart_count,
				last_boot_result  = res,
				stopped_by_signal = stop_requested,
			}
		}

		backoff_ms = next_restart_backoff_ms(backoff_ms, run_ms)
		restart_count += 1
		_ = update_container_restart_count(containers_dir, container_id, restart_count, context.allocator)

		// Interruptible backoff sleep so dokar stop / kill / SIGINT / SIGTERM stop immediately.
		waited_ms := i64(0)
		for waited_ms < backoff_ms {
			step := min(i64(25), backoff_ms - waited_ms)
			time.sleep(time.Duration(step) * time.Millisecond)
			waited_ms += step

			sig_during_wait := vmm.stop_signal_received()
			if sig_during_wait != 0 {
				_ = mark_container_manually_stopped(containers_dir, container_id, true, context.allocator)
				return Supervised_Boot_Result{
					exit_code         = 128 + int(sig_during_wait),
					restart_count     = restart_count,
					last_boot_result  = res,
					stopped_by_signal = true,
				}
			}
			if is_container_manually_stopped(containers_dir, container_id, context.allocator) ||
				!container_state_file_exists(containers_dir, container_id, context.allocator) {
				return Supervised_Boot_Result{
					exit_code         = exit_code,
					restart_count     = restart_count,
					last_boot_result  = res,
					stopped_by_signal = true,
				}
			}
		}
	}
}
