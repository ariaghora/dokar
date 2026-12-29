package vz

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
make_test_temp_file :: proc(name: string, content: []u8, allocator := context.allocator) -> (path: string, ok: bool) {
	path = fmt.aprintf("/tmp/dokar-vz-test-%d-%s", posix.getpid(), name, allocator = allocator)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	defer delete(cpath, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		delete(path, allocator)
		return "", false
	}
	defer posix.close(fd)
	if len(content) > 0 {
		w := posix.write(fd, raw_data(content), c.size_t(len(content)))
		if int(w) != len(content) {
			_ = os.remove(path)
			delete(path, allocator)
			return "", false
		}
	}
	return path, true
}

@(test)
test_rosetta_availability_and_actionable_error_messages :: proc(t: ^testing.T) {
	avail := rosetta_availability()
	valid_enum := avail == .Not_Supported || avail == .Not_Installed || avail == .Installed
	testing.expect(t, valid_enum, "rosetta_availability() must return a valid Rosetta_Availability enum")

	testing.expect_value(t, rosetta_error_message(.Installed), "")

	not_inst_msg := rosetta_error_message(.Not_Installed)
	testing.expect(
		t,
		strings.contains(not_inst_msg, "softwareupdate --install-rosetta --agree-to-license"),
		"Not_Installed error must instruct user to run softwareupdate --install-rosetta --agree-to-license",
	)

	not_supp_msg := rosetta_error_message(.Not_Supported)
	testing.expect(
		t,
		strings.contains(not_supp_msg, "Apple Silicon"),
		"Not_Supported error must explain Apple Silicon macOS requirement",
	)
}

@(test)
test_vz_limits_and_support_probe :: proc(t: ^testing.T) {
	lim := limits()
	testing.expect_value(t, lim.supported, is_supported())
	if lim.supported {
		testing.expect(t, lim.min_cpus >= 1, "min_cpus must be >= 1")
		testing.expect(t, lim.max_cpus >= lim.min_cpus, "max_cpus must be >= min_cpus")
		testing.expect(t, lim.min_memory_bytes >= 1024 * 1024, "min_memory_bytes must be >= 1 MiB")
		testing.expect(t, lim.max_memory_bytes >= lim.min_memory_bytes, "max_memory_bytes must be >= min_memory_bytes")
	}
}

@(test)
test_vz_validate_config_rejects_invalid_and_accepts_complete_configuration :: proc(t: ^testing.T) {
	err_buf: [512]u8

	// 1. Invalid configs must fail validation with descriptive errors.
	bad_empty := VM_Config{
		memory_bytes = 512 * 1024 * 1024,
		vcpu_count   = 1,
		net_fd       = -1,
		stop_event_fd = -1,
	}
	ok, emsg := validate_config(&bad_empty, err_buf[:])
	testing.expect(t, !ok, "empty kernel_path must fail validation")
	testing.expect(t, len(emsg) > 0, "failed validation must populate err_msg")

	bad_cpus := VM_Config{
		kernel_path   = "/tmp/nonexistent-kernel",
		memory_bytes  = 512 * 1024 * 1024,
		vcpu_count    = 0,
		net_fd        = -1,
		stop_event_fd = -1,
	}
	ok, emsg = validate_config(&bad_cpus, err_buf[:])
	testing.expect(t, !ok, "zero vcpu_count must fail validation")
	testing.expect(t, len(emsg) > 0, "zero vcpu_count must populate err_msg")

	bad_mem := VM_Config{
		kernel_path   = "/tmp/nonexistent-kernel",
		memory_bytes  = 1024, // far below VZ minimumAllowedMemorySize
		vcpu_count    = 1,
		net_fd        = -1,
		stop_event_fd = -1,
	}
	ok, emsg = validate_config(&bad_mem, err_buf[:])
	testing.expect(t, !ok, "tiny memory_bytes must fail validation")
	testing.expect(t, len(emsg) > 0, "tiny memory_bytes must populate err_msg")

	if !is_supported() {
		return
	}

	// 2. Construct a complete valid VZ configuration with kernel, initrd, disk,
	//    3 serial ports, connected AF_UNIX SOCK_DGRAM net fd, VirtIO-FS mount,
	//    Rosetta share (when installed), balloon, and entropy.
	dummy_kern: [64]u8
	kern_path, k_ok := make_test_temp_file("kernel.img", dummy_kern[:])
	testing.expect(t, k_ok, "create dummy kernel file")
	defer {
		_ = os.remove(kern_path)
		delete(kern_path)
	}

	initrd_path, i_ok := make_test_temp_file("initrd.cpio", dummy_kern[:])
	testing.expect(t, i_ok, "create dummy initrd file")
	defer {
		_ = os.remove(initrd_path)
		delete(initrd_path)
	}

	disk_data: [4096]u8
	disk_path, d_ok := make_test_temp_file("rootfs.img", disk_data[:])
	testing.expect(t, d_ok, "create dummy 4 KiB disk image")
	defer {
		_ = os.remove(disk_path)
		delete(disk_path)
	}

	share_dir := fmt.aprintf("/tmp/dokar-vz-test-share-%d", posix.getpid())
	cshare_dir := strings.clone_to_cstring(share_dir)
	_ = posix.mkdir(cshare_dir, {.IRUSR, .IWUSR, .IXUSR})
	defer {
		_ = posix.unlinkat(posix.AT_FDCWD, cshare_dir, {.REMOVEDIR})
		delete(cshare_dir)
		delete(share_dir)
	}

	pipes_h2g: [3][2]posix.FD
	pipes_g2h: [3][2]posix.FD
	serials: [3]Serial_Config
	for idx in 0 ..< 3 {
		testing.expect(t, posix.pipe(&pipes_h2g[idx]) == .OK, "create h2g pipe")
		testing.expect(t, posix.pipe(&pipes_g2h[idx]) == .OK, "create g2h pipe")
		serials[idx] = Serial_Config{
			read_fd  = c.int(pipes_h2g[idx][0]),
			write_fd = c.int(pipes_g2h[idx][1]),
		}
	}
	defer {
		for idx in 0 ..< 3 {
			posix.close(pipes_h2g[idx][0])
			posix.close(pipes_h2g[idx][1])
			posix.close(pipes_g2h[idx][0])
			posix.close(pipes_g2h[idx][1])
		}
	}

	net_fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .DGRAM, posix.Protocol(0), &net_fds) == .OK, "create AF_UNIX SOCK_DGRAM socketpair")
	defer {
		posix.close(net_fds[0])
		posix.close(net_fds[1])
	}

	ckern := strings.clone_to_cstring(kern_path)
	cinitrd := strings.clone_to_cstring(initrd_path)
	cdisk := strings.clone_to_cstring(disk_path)
	defer {
		delete(ckern)
		delete(cinitrd)
		delete(cdisk)
	}

	disks := [1]Disk_Config{{path = cdisk, read_only = false, no_fsync = true}}
	shares := [1]Share_Config{{tag = "dokar0", host_dir = cshare_dir, read_only = true}}
	lim := limits()
	mem_bytes := max(u64(256 * 1024 * 1024), lim.min_memory_bytes)

	good_cfg := VM_Config{
		kernel_path          = ckern,
		initrd_path          = cinitrd,
		cmdline              = "console=hvc1 rdinit=/init panic=-1 quiet",
		memory_bytes         = mem_bytes,
		vcpu_count           = max(u32(1), lim.min_cpus),
		disks                = &disks[0],
		disk_count           = 1,
		serials              = &serials[0],
		serial_count         = 3,
		net_fd               = c.int(net_fds[0]),
		net_mac              = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56},
		net_mtu              = 1500,
		shares               = &shares[0],
		share_count          = 1,
		enable_rosetta       = rosetta_availability() == .Installed,
		rosetta_tag          = ROSETTA_TAG,
		rosetta_cache_socket = ROSETTA_CACHE_SOCKET,
		enable_balloon       = true,
		enable_entropy       = true,
		stop_event_fd        = -1,
	}

	ok, emsg = validate_config(&good_cfg, err_buf[:])
	// When executed via unsigned `odin test src/vz`, Virtualization.framework rejects
	// validateWithError: strictly for missing com.apple.security.virtualization entitlement.
	// When codesigned with packaging/entitlements.plist, ok must be true.
	testing.expectf(
		t,
		ok || strings.contains(emsg, "com.apple.security.virtualization"),
		"complete VZ config should validate cleanly (or report missing entitlement when unsigned), got error: %s",
		emsg,
	)
}
