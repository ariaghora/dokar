package vz

import "core:c"
import "core:strings"

// Pure-Odin bindings for dokar's thin Virtualization.framework Objective-C bridge
// (src/vz/vz_bridge.m) used exclusively for the official Apple Rosetta 2 linux/amd64 lane.

ROSETTA_TAG          :: "dokar-rosetta"
ROSETTA_CACHE_SOCKET :: "rosetta"

Rosetta_Availability :: enum c.int {
	Not_Supported = 0,
	Not_Installed = 1,
	Installed     = 2,
}

Stop_Kind :: enum c.int {
	None  = 0,
	Guest = 1,
	Error = 2,
	Host  = 3,
}

VM_State :: enum c.int {
	Stopped  = 0,
	Running  = 1,
	Paused   = 2,
	Error    = 3,
	Starting = 4,
	Pausing  = 5,
	Resuming = 6,
	Stopping = 7,
}

Limits :: struct {
	min_cpus:         u32,
	max_cpus:         u32,
	min_memory_bytes: u64,
	max_memory_bytes: u64,
	supported:        bool,
}

Disk_Config :: struct {
	path:      cstring,
	read_only: bool,
	no_fsync:  bool,
}

Serial_Config :: struct {
	read_fd:  c.int,
	write_fd: c.int,
}

Share_Config :: struct {
	tag:       cstring,
	host_dir:  cstring,
	read_only: bool,
}

VM_Config :: struct {
	kernel_path:          cstring,
	initrd_path:          cstring,
	cmdline:              cstring,
	memory_bytes:         u64,
	vcpu_count:           u32,

	disks:                [^]Disk_Config,
	disk_count:           c.size_t,

	serials:              [^]Serial_Config,
	serial_count:         c.size_t,

	net_fd:               c.int,
	net_mac:              [6]u8,
	net_mtu:              u32,

	shares:               [^]Share_Config,
	share_count:          c.size_t,

	enable_rosetta:       bool,
	rosetta_tag:          cstring,
	rosetta_cache_socket: cstring,

	enable_balloon:       bool,
	enable_entropy:       bool,

	stop_event_fd:        c.int,
}

VM_Handle :: distinct rawptr

foreign import vz_frameworks {
	"system:Virtualization.framework",
	"system:Foundation.framework",
}

@(default_calling_convention = "c")
foreign vz_frameworks {
	vz_rosetta_availability :: proc() -> Rosetta_Availability ---
	vz_is_supported         :: proc() -> bool ---
	vz_get_limits           :: proc(out_limits: ^Limits) ---

	vz_validate_config      :: proc(cfg: ^VM_Config, err_buf: [^]u8, err_cap: c.size_t) -> bool ---
	vz_vm_create            :: proc(cfg: ^VM_Config, err_buf: [^]u8, err_cap: c.size_t) -> VM_Handle ---
	vz_vm_start             :: proc(vm: VM_Handle, err_buf: [^]u8, err_cap: c.size_t) -> bool ---
	vz_vm_request_stop      :: proc(vm: VM_Handle, err_buf: [^]u8, err_cap: c.size_t) -> bool ---
	vz_vm_stop              :: proc(vm: VM_Handle, timeout_ms: u32, err_buf: [^]u8, err_cap: c.size_t) -> bool ---
	vz_vm_state             :: proc(vm: VM_Handle) -> VM_State ---
	vz_vm_stop_info         :: proc(vm: VM_Handle, err_buf: [^]u8, err_cap: c.size_t) -> Stop_Kind ---
	vz_vm_destroy           :: proc(vm: VM_Handle) ---
}

@(private)
c_err_string :: proc(buf: []u8) -> string {
	if len(buf) == 0 {
		return ""
	}
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n += 1
	}
	return string(buf[:n])
}

rosetta_availability :: proc() -> Rosetta_Availability {
	return vz_rosetta_availability()
}

rosetta_error_message :: proc(avail: Rosetta_Availability) -> string {
	switch avail {
	case .Installed:
		return ""
	case .Not_Installed:
		return "Apple Rosetta 2 for Linux is not installed on this Mac; run `softwareupdate --install-rosetta --agree-to-license` and try again"
	case .Not_Supported:
		return "Apple Rosetta 2 for Linux is not supported on this host (requires Apple Silicon macOS 13+)"
	}
	return "Apple Rosetta 2 for Linux is unavailable on this host"
}

is_supported :: proc() -> bool {
	return vz_is_supported()
}

limits :: proc() -> Limits {
	lim: Limits
	vz_get_limits(&lim)
	return lim
}

validate_config :: proc(cfg: ^VM_Config, err_buf: []u8) -> (ok: bool, err_msg: string) {
	ptr := raw_data(err_buf) if len(err_buf) > 0 else nil
	ok = vz_validate_config(cfg, ptr, c.size_t(len(err_buf)))
	if !ok {
		err_msg = strings.trim_space(c_err_string(err_buf))
	}
	return ok, err_msg
}

vm_create :: proc(cfg: ^VM_Config, err_buf: []u8) -> (vm: VM_Handle, err_msg: string) {
	ptr := raw_data(err_buf) if len(err_buf) > 0 else nil
	vm = vz_vm_create(cfg, ptr, c.size_t(len(err_buf)))
	if vm == nil {
		err_msg = strings.trim_space(c_err_string(err_buf))
	}
	return vm, err_msg
}

vm_start :: proc(vm: VM_Handle, err_buf: []u8) -> (ok: bool, err_msg: string) {
	ptr := raw_data(err_buf) if len(err_buf) > 0 else nil
	ok = vz_vm_start(vm, ptr, c.size_t(len(err_buf)))
	if !ok {
		err_msg = strings.trim_space(c_err_string(err_buf))
	}
	return ok, err_msg
}

vm_request_stop :: proc(vm: VM_Handle, err_buf: []u8) -> (ok: bool, err_msg: string) {
	ptr := raw_data(err_buf) if len(err_buf) > 0 else nil
	ok = vz_vm_request_stop(vm, ptr, c.size_t(len(err_buf)))
	if !ok {
		err_msg = strings.trim_space(c_err_string(err_buf))
	}
	return ok, err_msg
}

vm_stop :: proc(vm: VM_Handle, timeout_ms: u32, err_buf: []u8) -> (ok: bool, err_msg: string) {
	ptr := raw_data(err_buf) if len(err_buf) > 0 else nil
	ok = vz_vm_stop(vm, timeout_ms, ptr, c.size_t(len(err_buf)))
	if !ok {
		err_msg = strings.trim_space(c_err_string(err_buf))
	}
	return ok, err_msg
}

vm_state :: proc(vm: VM_Handle) -> VM_State {
	return vz_vm_state(vm)
}

vm_stop_info :: proc(vm: VM_Handle, err_buf: []u8) -> (kind: Stop_Kind, err_msg: string) {
	ptr := raw_data(err_buf) if len(err_buf) > 0 else nil
	kind = vz_vm_stop_info(vm, ptr, c.size_t(len(err_buf)))
	err_msg = strings.trim_space(c_err_string(err_buf))
	return kind, err_msg
}

vm_destroy :: proc(vm: VM_Handle) {
	vz_vm_destroy(vm)
}
