package vmm

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "../cpio"
import "../device"
import "../fdt"
import "../hv"
import "../loader"
import "../net"
import "../snapshot"
import "../virtio"
import "../vz"

foreign import libsystem_rng "system:System"

@(default_calling_convention = "c")
foreign libsystem_rng {
	arc4random_buf :: proc(buf: rawptr, nbytes: c.size_t) ---
}

// Guest Physical Address (IPA) layout — stays comfortably below 4 GiB.
GIC_DIST_BASE    :: u64(0x0800_0000)
UART0_BASE       :: u64(0x0900_0000)
UART0_SIZE       :: u64(0x0000_1000)
UART0_SPI_IRQ    :: u32(1)  // GIC SPI 1 -> INTID 33 (32 + 1)
UART1_BASE       :: u64(0x0901_0000)
UART1_SIZE       :: u64(0x0000_1000)
UART1_SPI_IRQ    :: u32(2)  // GIC SPI 2 -> INTID 34 (32 + 2)
GUEST_CTRL_BASE  :: u64(0x0902_0000)
GUEST_CTRL_SIZE  :: u64(0x0000_1000)
UART2_BASE       :: u64(0x0903_0000)
UART2_SIZE       :: u64(0x0000_1000)
UART2_SPI_IRQ    :: u32(3)  // GIC SPI 3 -> INTID 35 (32 + 3)
VIRTIO_MMIO_BASE :: u64(0x0910_0000)
VIRTIO_MMIO_SIZE :: u64(0x0000_1000)
VIRTIO_SPI_BASE  :: u32(16) // GIC SPI 16 -> INTID 48 (32 + 16)
MAX_BIND_MOUNTS      :: 8
MAX_EXTRA_HOSTS      :: net.MAX_EXTRA_HOSTS
MAX_TMPFS_MOUNTS     :: 16

TMPFS_FLAG_RDONLY :: u32(1 << 0)
TMPFS_FLAG_NOSUID :: u32(1 << 1)
TMPFS_FLAG_NODEV  :: u32(1 << 2)
TMPFS_FLAG_NOEXEC :: u32(1 << 3)
VIRTIO_BLK_SLOT      :: u8(0)
VIRTIO_NET_SLOT      :: u8(1)
VIRTIO_FS_SLOT_BASE  :: u8(2)
VIRTIO_BALLOON_SLOT  :: u8(VIRTIO_FS_SLOT_BASE + MAX_BIND_MOUNTS) // slot 10
VIRTIO_BLK1_SLOT     :: u8(VIRTIO_BALLOON_SLOT + 1)                // slot 11 (first extra virtio-blk -> /dev/vdb)
MAX_EXTRA_BLK_DISKS  :: 16                                         // slots 11..26 (up to 15 RO overlay lower deltas + 1 RW upper)
MAX_OVERLAY_LOWER_DISKS :: MAX_EXTRA_BLK_DISKS - 1
VIRTIO_NET_MMIO_BASE :: VIRTIO_MMIO_BASE + VIRTIO_MMIO_SIZE // 0x0910_1000
VIRTIO_NET_SPI_IRQ   :: VIRTIO_SPI_BASE + 1                 // GIC SPI 17 -> INTID 49
VIRTIO_BALLOON_MMIO_BASE :: VIRTIO_MMIO_BASE + u64(VIRTIO_BALLOON_SLOT) * VIRTIO_MMIO_SIZE // 0x0910_A000
VIRTIO_BALLOON_SPI_IRQ   :: VIRTIO_SPI_BASE + u32(VIRTIO_BALLOON_SLOT)                     // GIC SPI 26 -> INTID 58
VIRTIO_BLK1_MMIO_BASE    :: VIRTIO_MMIO_BASE + u64(VIRTIO_BLK1_SLOT) * VIRTIO_MMIO_SIZE    // 0x0910_B000
VIRTIO_BLK1_SPI_IRQ      :: VIRTIO_SPI_BASE + u32(VIRTIO_BLK1_SLOT)                        // GIC SPI 27 -> INTID 59
GIC_RDIST_BASE   :: u64(0x0A00_0000)
RAM_BASE         :: u64(0x4000_0000)

PAGE_SIZE         :: u64(16 * 1024) // Apple Silicon 16 KiB host/guest page granule
DTB_SLOT_SIZE     :: u64(2 * 1024 * 1024)
MAX_GUEST_MEM_MIB :: u64(256 * 1024) // 256 GiB upper bound
MAX_RUN_CFG_BYTES :: 65536           // Must match guest.MAX_CFG_BYTES (64 KiB)

// ARM64 PSTATE / CPSR initial value: EL1h (0b0101) with D, A, I, F masked (0x3C0)
ARM64_CPSR_EL1H_DAIF :: u64(0x3C5)

// ARM64 Exception Classes (ESR_EL2.EC, bits [31:26])
EC_WFI_WFE    :: u64(0x01)
EC_HVC64      :: u64(0x16)
EC_SMC64      :: u64(0x17)
EC_SYSREG     :: u64(0x18)
EC_INST_ABORT :: u64(0x20)
EC_DATA_ABORT :: u64(0x24)

// SMCCC / PSCI function IDs
SMCCC_VERSION        :: u32(0x8000_0000)
SMCCC_ARCH_FEATURES  :: u32(0x8000_0001)
PSCI_VERSION         :: u32(0x8400_0000)
PSCI_CPU_SUSPEND_32  :: u32(0x8400_0001)
PSCI_CPU_OFF         :: u32(0x8400_0002)
PSCI_CPU_ON_32       :: u32(0x8400_0003)
PSCI_AFFINITY_INFO32 :: u32(0x8400_0004)
PSCI_MIGRATE_INFO    :: u32(0x8400_0006)
PSCI_SYSTEM_OFF      :: u32(0x8400_0008)
PSCI_SYSTEM_RESET    :: u32(0x8400_0009)
PSCI_FEATURES        :: u32(0x8400_000A)
PSCI_SYSTEM_RESET2_32:: u32(0x8400_0012)
PSCI_CPU_SUSPEND_64  :: u32(0xC400_0001)
PSCI_CPU_ON_64       :: u32(0xC400_0003)
PSCI_AFFINITY_INFO64 :: u32(0xC400_0004)
PSCI_SYSTEM_RESET2_64:: u32(0xC400_0012)

PSCI_SUCCESS            :: u64(0)
PSCI_NOT_SUPPORTED      :: u64(0xFFFF_FFFF_FFFF_FFFF) // -1
PSCI_INVALID_PARAMETERS :: u64(0xFFFF_FFFF_FFFF_FFFE) // -2
PSCI_ALREADY_ON         :: u64(0xFFFF_FFFF_FFFF_FFFC) // -4

Port_Proto :: net.Port_Proto

Port_Forward :: struct {
	bind_ip:     [4]u8,      // Used when has_bind_ip is true; otherwise defaults to 0.0.0.0
	has_bind_ip: bool,
	host_port:   u16,        // 0 = ephemeral OS-assigned host port
	guest_port:  u16,
	proto:       Port_Proto, // .TCP (default) or .UDP
}

Ports_Bound_Fn :: #type proc(user_data: rawptr, bound_ports: []Port_Forward)
Serial_Write_Fn :: #type proc(user_data: rawptr, data: []u8)

port_forward_bind_ip :: proc(pf: Port_Forward) -> [4]u8 {
	if pf.has_bind_ip {
		return pf.bind_ip
	}
	return {0, 0, 0, 0}
}

Mount_Kind :: enum {
	Bind,
	Volume,
	Docker_Sock,
}

Bind_Mount :: struct {
	kind:         Mount_Kind,
	volume_name:  string,
	host_path:    string,
	guest_path:   string,
	read_only:    bool,
	is_file:      bool,
	cache_mode:   bool, // Enables aggressive FUSE entry/attr/page caching & skips ugid xattr (build cache mounts)
	is_anonymous: bool,
}

Extra_Host :: struct {
	hostname: string,
	ip:       [4]u8,
}

Tmpfs_Mount :: struct {
	guest_path: string,
	raw_opts:   string, // canonical option list for state/inspect (e.g. "rw,size=16m")
	data_opts:  string, // kernel tmpfs data options only (e.g. "size=16m,mode=1777")
	read_only:  bool,
	noexec:     bool,
	nosuid:     bool,
	nodev:      bool,
}

Boot_Config :: struct {
	kernel_path:    string,
	initrd_path:    string,
	rootfs_path:    string,
	extra_lower_paths: []string, // Optional RO ext2 delta disks (oldest->newest, each with /upper) attached as /dev/vdb.. before upper
	upper_rootfs_path: string,   // Optional RW ext2 upperdir disk for OverlayFS; forces rootfs_path (/dev/vda) RO
	cmdline:        string,
	mem_mib:        u64,
	vcpu_count:     u32,
	init_marker:    string,
	quiet_serial:   bool,
	run_mode:       bool,
	read_only:      bool,
	use_overlay:    bool,
	enable_net:     bool,
	use_rosetta:    bool, // Execute via macOS Virtualization.framework + official Apple Rosetta 2 lane
	disable_balloon: bool,
	net_config:     net.Stack_Config,
	port_forwards:  []Port_Forward,
	mounts:         []Bind_Mount,
	extra_hosts:    []Extra_Host,
	tmpfs_mounts:   []Tmpfs_Mount,
	cap_drop_mask:     u64,
	has_cap_drop_mask: bool,
	console_log_path: string, // Optional host log file path to tee foreground serial output
	console_ts_log_path: string, // Optional companion timestamped log file path (defaults to console_log_path + ".ts")
	no_tty:         bool,
	verbose_boot:   bool,
	workdir:        string,
	hostname:       string,
	entrypoint:     string,
	has_entrypoint: bool,
	user_spec:      string,
	uid:            u32,
	has_uid:        bool,
	gid:            u32,
	has_gid:        bool,
	envs:           []string,
	command:        []string,
	exec_sock_path: string,
	stats_path:     string,
	enable_uart2:   bool,
	on_ports_bound:      Ports_Bound_Fn,
	on_ports_bound_data: rawptr,
	disable_stdin:       bool,
	serial_write_fn:     Serial_Write_Fn,
	serial_write_data:   rawptr,
	docker_sock_handler: Docker_Sock_Handler,

	// Snapshot capture-on-ready configuration (used by `dokar snapshot create <image> <name>`).
	snapshot_on_ready:   bool,
	snapshot_idle_mode:  bool,
	snapshot_dir:        string,
	snapshot_name:       string,
	snapshot_info:       snapshot.Snapshot_Info,
}

Stop_Reason :: enum {
	None,
	System_Off,
	System_Reset,
	CPU_Off,
	Canceled,
	Snapshot_Captured,
	Error,
}

Exit_Stats :: struct {
	mmio_reads:  u64,
	mmio_writes: u64,
	hvc_calls:   u64,
	smc_calls:   u64,
	sysreg_traps:u64,
	wfi_traps:   u64,
	vtimer_exits:u64,
	serial_bytes:u64,
}

Timings :: struct {
	vm_setup:           time.Duration,
	image_load:         time.Duration,
	restore_load_mmap:  time.Duration,
	restore_hv_gic:     time.Duration,
	restore_vcpu_dev:   time.Duration,
	vcpu_to_serial:     time.Duration,
	has_first_serial:   bool,
	vcpu_to_init:       time.Duration,
	has_init_marker:    bool,
	vcpu_to_exit:       time.Duration,
	total_wall:         time.Duration,
}

Boot_Result :: struct {
	stop_reason:   Stop_Reason,
	timings:       Timings,
	stats:         Exit_Stats,
	blk_stats:     virtio.Blk_Stats,
	net_stats:     virtio.Net_Stats,
	fs_stats:      virtio.FS_Stats,
	balloon_stats: virtio.Balloon_Stats,
	kernel_size:   int,
	initrd_size:   int,
	dtb_size:      int,
	exit_code:     int,
	has_exit_code: bool,
	snapshot_nonzero_pages: u64,
	snapshot_disk_bytes:    u64,
	err_msg:       string,
}

@(private)
Serial_Tracker :: struct {
	vcpu_start:       time.Tick,
	first_serial:     time.Tick,
	has_first_serial: bool,
	init_marker_tick: time.Tick,
	has_init_marker:  bool,
	marker:           string,
	quiet:            bool,
	flush_immediate:  bool,
	write_fn:         Serial_Write_Fn,
	write_data:       rawptr,
	has_tee_fd:       bool,
	tee_fd:           posix.FD,
	ts_writer:        ^Log_Timestamp_Writer,
	total_bytes:      u64,
	tx_buf:           [256]u8,
	tx_len:           int,
	line_buf:         [256]u8,
	line_len:         int,
}

@(private)
Ctrl_Tracker :: struct {
	verbose_boot:    bool,
	exit_code:       int,
	has_exit_code:   bool,
	guest_ready:     ^bool,
	snap_ready_flag: ^bool,
	uart:            ^device.PL011,
	clock_fn:        proc() -> (sec: i64, nsec: i64),
	line_buf:        [256]u8,
	line_len:        int,
	tx_buf:          [256]u8,
	tx_len:          int,
}

@(private)
ctrl_append_u64_dec :: proc(dst: []u8, pos: int, v: u64) -> int {
	p := pos
	if v == 0 {
		if p < len(dst) {
			dst[p] = '0'
			p += 1
		}
		return p
	}
	tmp: [24]u8
	n := 0
	val := v
	for val > 0 {
		tmp[n] = u8('0' + (val % 10))
		n += 1
		val /= 10
	}
	for i := 0; i < n && p < len(dst); i += 1 {
		dst[p] = tmp[n - 1 - i]
		p += 1
	}
	return p
}

@(private)
format_ctrl_time_reply :: proc(dst: []u8, sec, nsec: i64) -> []u8 {
	prefix :: "DOKAR_TIME:"
	if sec <= 0 || nsec < 0 || nsec >= 1_000_000_000 || len(dst) < len(prefix) + 32 {
		return nil
	}
	p := copy(dst, prefix)
	p = ctrl_append_u64_dec(dst, p, u64(sec))
	if p >= len(dst) do return nil
	dst[p] = ':'
	p += 1
	p = ctrl_append_u64_dec(dst, p, u64(nsec))
	if p >= len(dst) do return nil
	dst[p] = '\n'
	p += 1
	return dst[:p]
}

@(private)
parse_ctrl_time_reply :: proc(line: string) -> (sec, nsec: i64, ok: bool) {
	s := strings.trim_right(line, "\r\n")
	prefix :: "DOKAR_TIME:"
	if !strings.has_prefix(s, prefix) {
		return 0, 0, false
	}
	rest := s[len(prefix):]
	colon := strings.index_byte(rest, ':')
	if colon <= 0 || colon + 1 >= len(rest) {
		return 0, 0, false
	}
	sec_val, ok_sec := strconv.parse_i64(rest[:colon])
	nsec_val, ok_nsec := strconv.parse_i64(rest[colon + 1:])
	if !ok_sec || !ok_nsec || sec_val <= 0 || nsec_val < 0 || nsec_val >= 1_000_000_000 {
		return 0, 0, false
	}
	return sec_val, nsec_val, true
}

@(private)
ctrl_flush :: proc(ct: ^Ctrl_Tracker) {
	if ct.tx_len > 0 {
		if ct.verbose_boot {
			os.write(os.stderr, ct.tx_buf[:ct.tx_len])
		}
		ct.tx_len = 0
	}
}

@(private)
ctrl_on_tx :: proc(ctx: rawptr, ch: u8) {
	ct := (^Ctrl_Tracker)(ctx)
	if ch == '\n' || ch == '\r' {
		line := string(ct.line_buf[:ct.line_len])
		if line == "DOKAR_TIME_REQ" {
			if ct.uart != nil {
				clock_fn := ct.clock_fn if ct.clock_fn != nil else host_wall_clock_utc
				sec, nsec := clock_fn()
				if sec > 0 && nsec >= 0 && nsec < 1_000_000_000 {
					// Sample and reply inline inside the UART1 MMIO write exit handler while
					// uart_mu is already held (zero heap alloc, zero cross-thread wakeup latency).
					reply_buf: [64]u8
					reply := format_ctrl_time_reply(reply_buf[:], sec, nsec)
					if len(reply) > 0 && device.pl011_rx_space(ct.uart) >= len(reply) {
						_ = device.pl011_push_rx_slice(ct.uart, reply)
					}
				}
			}
			ct.line_len = 0
			return
		}
		if line == "DOKAR_READY" {
			if ct.guest_ready != nil {
				sync.atomic_store(ct.guest_ready, true)
			}
			ct.line_len = 0
			return
		}
		if line == "DOKAR_SNAP_READY" {
			if ct.snap_ready_flag != nil {
				sync.atomic_store(ct.snap_ready_flag, true)
			}
			ct.line_len = 0
			return
		}
		if strings.has_prefix(line, "DOKAR_EXIT:") {
			if code, ok := strconv.parse_int(line[len("DOKAR_EXIT:"):]); ok {
				ct.exit_code = code & 0xFF
				ct.has_exit_code = true
			}
			ct.line_len = 0
			return
		}
		ct.line_len = 0
	} else if ct.line_len < len(ct.line_buf) {
		ct.line_buf[ct.line_len] = ch
		ct.line_len += 1
	}

	if ct.verbose_boot {
		ct.tx_buf[ct.tx_len] = ch
		ct.tx_len += 1
		if ch == '\n' || ct.tx_len >= len(ct.tx_buf) {
			ctrl_flush(ct)
		}
	}
}

@(private)
write_all_fd :: proc(fd: posix.FD, data: []u8) {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, &data[off], c.size_t(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break
		}
		off += int(n)
	}
}

@(private)
serial_flush :: proc(st: ^Serial_Tracker) {
	if st.tx_len > 0 {
		chunk := st.tx_buf[:st.tx_len]
		if st.write_fn != nil {
			st.write_fn(st.write_data, chunk)
		} else if !st.quiet {
			os.write(os.stdout, chunk)
		}
		if st.has_tee_fd && st.tee_fd >= 0 {
			write_all_fd(st.tee_fd, chunk)
		}
		if st.ts_writer != nil {
			log_ts_writer_write(st.ts_writer, chunk)
		}
		st.tx_len = 0
	}
}

@(private)
serial_on_tx :: proc(ctx: rawptr, ch: u8) {
	st := (^Serial_Tracker)(ctx)
	now := time.tick_now()
	if !st.has_first_serial {
		st.first_serial = now
		st.has_first_serial = true
	}
	st.total_bytes += 1

	// Track current line for init marker detection only (control markers like
	// DOKAR_SNAP_READY are accepted strictly on UART1 ctrl_fd, never app stdout).
	if !st.has_init_marker && len(st.marker) > 0 {
		if ch == '\n' || ch == '\r' {
			st.line_len = 0
		} else if st.line_len < len(st.line_buf) {
			st.line_buf[st.line_len] = ch
			st.line_len += 1
			if !st.has_init_marker && len(st.marker) > 0 && st.line_len >= len(st.marker) {
				if strings.contains(string(st.line_buf[:st.line_len]), st.marker) {
					st.init_marker_tick = now
					st.has_init_marker = true
				}
			}
		}
	}

	st.tx_buf[st.tx_len] = ch
	st.tx_len += 1
	if st.flush_immediate || ch == '\n' || st.tx_len >= len(st.tx_buf) {
		serial_flush(st)
	}
}

@(private)
UART_IRQ_Ctx :: struct {
	intid: u32,
}

@(private)
uart_on_irq :: proc(ctx: rawptr, level: bool) {
	ic := (^UART_IRQ_Ctx)(ctx)
	_ = hv.hv_gic_set_spi(ic.intid, level)
}

@(private)
Balloon_HV_Reclaim_Ctx :: struct {
	ram_ptr:             rawptr,
	ram_base:            u64,
	ram_size:            u64,
	reclaim_in_progress: i32,
	reclaim_seq:         u64,
}

// Reclaims an aligned 16 KiB guest RAM range back to macOS physical RAM.
// On Apple Silicon Hypervisor.framework, Stage-2 EPT mappings keep guest-faulted
// physical pages resident across madvise() alone; temporarily clearing Stage-2
// permissions via hv_vm_protect(ipa, len, 0), calling madvise(MADV_DONTNEED +
// MADV_FREE), and unconditionally restoring MEMORY_RWX drops both host RSS and
// phys_footprint immediately without splitting the host VMA.
@(private)
vmm_balloon_hv_reclaim :: proc(ctx: rawptr, ptr: rawptr, length: u64) -> bool {
	c_ctx := (^Balloon_HV_Reclaim_Ctx)(ctx)
	if c_ctx == nil || c_ctx.ram_ptr == nil || ptr == nil || length == 0 {
		return false
	}
	base_u := uintptr(c_ctx.ram_ptr)
	ptr_u := uintptr(ptr)
	if ptr_u < base_u {
		return false
	}
	off := u64(ptr_u - base_u)
	if length > c_ctx.ram_size || off > c_ctx.ram_size - length {
		return false
	}
	ipa := hv.IPA(c_ctx.ram_base + off)
	_ = sync.atomic_add(&c_ctx.reclaim_in_progress, 1)
	_ = sync.atomic_add(&c_ctx.reclaim_seq, 1)
	prot_ok := hv.hv_vm_protect(ipa, c.size_t(length), hv.Memory_Flags(0)) == .Success
	madv_ok := virtio.balloon_madvise_reclaim(ptr, length)
	if prot_ok {
		_ = hv.hv_vm_protect(ipa, c.size_t(length), hv.MEMORY_RWX)
	}
	_ = sync.atomic_add(&c_ctx.reclaim_seq, 1)
	_ = sync.atomic_sub(&c_ctx.reclaim_in_progress, 1)
	return prot_ok && madv_ok
}

@(private)
sign_extend :: proc(val: u64, access_bytes: u64, is_64bit: bool) -> u64 {
	res: u64 = val
	switch access_bytes {
	case 1:
		res = u64(i64(i8(val & 0xFF)))
	case 2:
		res = u64(i64(i16(val & 0xFFFF)))
	case 4:
		res = u64(i64(i32(val & 0xFFFF_FFFF)))
	case 8:
		res = val
	}
	if !is_64bit {
		res &= 0xFFFF_FFFF
	}
	return res
}

@(private)
host_wall_clock_utc :: proc() -> (sec: i64, nsec: i64) {
	now := time.now()
	if now._nsec <= 0 {
		return 0, 0
	}
	return now._nsec / 1_000_000_000, now._nsec % 1_000_000_000
}

@(private)
build_run_cfg_payload :: proc(
	cfg: Boot_Config,
	is_tty: bool,
	rows, cols: int,
	allocator := context.allocator,
	wall_sec: i64 = -1,
	wall_nsec: i64 = 0,
) -> (payload: []u8, ok: bool) {
	has_nul :: proc(s: string) -> bool {
		for b in transmute([]u8)s {
			if b == 0 {
				return true
			}
		}
		return false
	}

	buf := make([dynamic]u8, 0, 1024, allocator)
	ok = false
	defer if !ok {
		delete(buf)
	}
	valid := true
	append_rec := proc(buf: ^[dynamic]u8, s: string) {
		append(buf, ..transmute([]u8)s)
		append(buf, 0)
	}
	append_kv := proc(buf: ^[dynamic]u8, prefix, val: string, valid: ^bool) {
		if has_nul(val) {
			valid^ = false
			return
		}
		append(buf, ..transmute([]u8)prefix)
		append(buf, ..transmute([]u8)val)
		append(buf, 0)
	}
	has_upper := len(cfg.upper_rootfs_path) > 0
	use_overlay := (cfg.use_overlay || has_upper) && !cfg.read_only
	append_rec(&buf, "MODE=run")
	append_rec(&buf, "ROOT=/dev/vda")
	append_rec(&buf, cfg.read_only ? "RO=1" : "RO=0")
	append_rec(&buf, use_overlay ? "OVERLAY=1" : "OVERLAY=0")
	if has_upper {
		n_lowers := min(len(cfg.extra_lower_paths), MAX_OVERLAY_LOWER_DISKS)
		dev_buf: [32]u8
		for k in 0 ..< n_lowers {
			dev_letter := u8('b') + u8(k)
			append_rec(&buf, fmt.bprintf(dev_buf[:], "OVERLAY_LOWER_DEV=/dev/vd%c", rune(dev_letter)))
		}
		upper_letter := u8('b') + u8(n_lowers)
		append_rec(&buf, fmt.bprintf(dev_buf[:], "OVERLAY_UPPER_DEV=/dev/vd%c", rune(upper_letter)))
	}
	append_rec(&buf, cfg.enable_net ? "NET=1" : "NET=0")
	if cfg.use_rosetta {
		append_rec(&buf, "CONSOLE=hvc")
		append_rec(&buf, "ROSETTA_TAG=" + vz.ROSETTA_TAG)
	}
	if cfg.snapshot_idle_mode {
		append_rec(&buf, "SNAP_IDLE=1")
	}
	tmp: [48]u8
	eff_sec, eff_nsec := wall_sec, wall_nsec
	if eff_sec < 0 {
		eff_sec, eff_nsec = host_wall_clock_utc()
	}
	if eff_nsec < 0 || eff_nsec >= 1_000_000_000 {
		eff_nsec = 0
	}
	if eff_sec > 0 {
		append_rec(&buf, fmt.bprintf(tmp[:], "TIME_SEC=%d", eff_sec))
		append_rec(&buf, fmt.bprintf(tmp[:], "TIME_NSEC=%d", eff_nsec))
	}
	if cfg.enable_net {
		if cfg.net_config.guest_ip != {} {
			ip := cfg.net_config.guest_ip
			append_rec(&buf, fmt.bprintf(tmp[:], "NET_IP=%d.%d.%d.%d", ip[0], ip[1], ip[2], ip[3]))
		}
		if cfg.net_config.netmask != {} {
			nm := cfg.net_config.netmask
			append_rec(&buf, fmt.bprintf(tmp[:], "NET_MASK=%d.%d.%d.%d", nm[0], nm[1], nm[2], nm[3]))
		}
		if cfg.net_config.gateway_ip != {} {
			gw := cfg.net_config.gateway_ip
			append_rec(&buf, fmt.bprintf(tmp[:], "NET_GW=%d.%d.%d.%d", gw[0], gw[1], gw[2], gw[3]))
		}
		if cfg.net_config.dns_ip != {} {
			dns := cfg.net_config.dns_ip
			append_rec(&buf, fmt.bprintf(tmp[:], "NET_DNS=%d.%d.%d.%d", dns[0], dns[1], dns[2], dns[3]))
		}
	}
	append_rec(&buf, is_tty ? "TTY=1" : "TTY=0")
	append_rec(&buf, fmt.bprintf(tmp[:], "ROWS=%d", rows))
	append_rec(&buf, fmt.bprintf(tmp[:], "COLS=%d", cols))
	if len(cfg.workdir) > 0 {
		append_kv(&buf, "WORKDIR=", cfg.workdir, &valid)
	}
	if len(cfg.hostname) > 0 {
		append_kv(&buf, "HOSTNAME=", cfg.hostname, &valid)
	}
	if len(cfg.user_spec) > 0 {
		append_kv(&buf, "USER=", cfg.user_spec, &valid)
	} else {
		if cfg.has_uid {
			append_rec(&buf, fmt.bprintf(tmp[:], "UID=%d", cfg.uid))
		}
		if cfg.has_gid {
			append_rec(&buf, fmt.bprintf(tmp[:], "GID=%d", cfg.gid))
		}
	}
	if cfg.has_cap_drop_mask {
		append_rec(&buf, fmt.bprintf(tmp[:], "CAP_DROP_MASK=%016x", cfg.cap_drop_mask))
	}
	for env_kv in cfg.envs {
		append_kv(&buf, "ENV=", env_kv, &valid)
	}
	fs_idx := 0
	for m in cfg.mounts {
		switch m.kind {
		case .Docker_Sock:
			if len(m.guest_path) > 0 {
				append_kv(&buf, "DOCKER_SOCK=", m.guest_path, &valid)
			}
			continue
		case .Bind, .Volume:
		}
		if has_nul(m.guest_path) {
			valid = false
			break
		}
		if fs_idx >= MAX_BIND_MOUNTS {
			break
		}
		tag_buf: [16]u8
		tag := virtio_fs_tag(tag_buf[:], fs_idx)
		fs_idx += 1
		mode := "ro" if m.read_only else "rw"
		append(&buf, ..transmute([]u8)string("MOUNT="))
		append(&buf, ..transmute([]u8)tag)
		append(&buf, ':')
		append(&buf, ..transmute([]u8)mode)
		if m.is_file {
			append(&buf, ..transmute([]u8)string(",file"))
		} else if m.kind == .Volume {
			append(&buf, ..transmute([]u8)string(",vol"))
		}
		append(&buf, ':')
		append(&buf, ..transmute([]u8)m.guest_path)
		append(&buf, 0)
	}
	for eh, i in cfg.extra_hosts {
		if i >= MAX_EXTRA_HOSTS || len(eh.hostname) == 0 {
			break
		}
		if has_nul(eh.hostname) {
			valid = false
			break
		}
		ip_buf: [24]u8
		ip_str := fmt.bprintf(ip_buf[:], "%d.%d.%d.%d", eh.ip[0], eh.ip[1], eh.ip[2], eh.ip[3])
		append(&buf, ..transmute([]u8)string("HOST="))
		append(&buf, ..transmute([]u8)eh.hostname)
		append(&buf, ':')
		append(&buf, ..transmute([]u8)ip_str)
		append(&buf, 0)
	}
	for tm, i in cfg.tmpfs_mounts {
		if i >= MAX_TMPFS_MOUNTS || len(tm.guest_path) == 0 {
			break
		}
		if has_nul(tm.data_opts) || has_nul(tm.guest_path) {
			valid = false
			break
		}
		flags: u32 = 0
		if tm.read_only do flags |= TMPFS_FLAG_RDONLY
		if tm.nosuid do flags |= TMPFS_FLAG_NOSUID
		if tm.nodev do flags |= TMPFS_FLAG_NODEV
		if tm.noexec do flags |= TMPFS_FLAG_NOEXEC
		fbuf: [16]u8
		fstr := fmt.bprintf(fbuf[:], "%d", flags)
		append(&buf, ..transmute([]u8)string("TMPFS="))
		append(&buf, ..transmute([]u8)fstr)
		append(&buf, ':')
		if len(tm.data_opts) > 0 {
			append(&buf, ..transmute([]u8)tm.data_opts)
		}
		append(&buf, ':')
		append(&buf, ..transmute([]u8)tm.guest_path)
		append(&buf, 0)
	}
	if cfg.has_entrypoint && len(cfg.entrypoint) > 0 {
		append_kv(&buf, "ARG=", cfg.entrypoint, &valid)
	}
	for arg in cfg.command {
		append_kv(&buf, "ARG=", arg, &valid)
	}
	if !valid || len(buf) > MAX_RUN_CFG_BYTES - 1 {
		return nil, false
	}
	ok = true
	return buf[:], true
}

virtio_fs_mmio_base :: proc(fs_idx: int) -> u64 {
	return VIRTIO_MMIO_BASE + u64(int(VIRTIO_FS_SLOT_BASE) + fs_idx) * VIRTIO_MMIO_SIZE
}

virtio_fs_spi_irq :: proc(fs_idx: int) -> u32 {
	return VIRTIO_SPI_BASE + u32(int(VIRTIO_FS_SLOT_BASE) + fs_idx)
}

virtio_fs_tag :: proc(buf: []u8, fs_idx: int) -> string {
	return fmt.bprintf(buf, "dokar%d", fs_idx)
}

@(private)
raise_nofile_rlimit :: proc() {
	rl: posix.rlimit
	if posix.getrlimit(.NOFILE, &rl) != .OK {
		return
	}
	targets := [?]posix.rlim_t{92160, 65536, 32768, 24576, 16384, 10240, 8192, 4096}
	for target in targets {
		cand := target
		if rl.rlim_max != posix.RLIM_INFINITY && cand > rl.rlim_max {
			cand = rl.rlim_max
		}
		if cand <= rl.rlim_cur {
			return
		}
		nrl := posix.rlimit{rlim_cur = cand, rlim_max = rl.rlim_max}
		if posix.setrlimit(.NOFILE, &nrl) == .OK {
			return
		}
	}
}

@(private)
setup_mmio_bus :: proc(bus: ^device.MMIO_Bus, run_mode, has_blk, has_net: bool, fs_count: int = 0, has_exec: bool = false, has_balloon: bool = false, has_blk1: bool = false, extra_blk_count: int = 0) {
	device.mmio_bus_init(bus)
	_ = device.mmio_bus_register(bus, UART0_BASE, UART0_SIZE, .PL011, 0, UART0_SPI_IRQ)
	_ = device.mmio_bus_register(bus, GUEST_CTRL_BASE, GUEST_CTRL_SIZE, .Guest_Control, 0, 0)
	if run_mode {
		_ = device.mmio_bus_register(bus, UART1_BASE, UART1_SIZE, .PL011, 1, UART1_SPI_IRQ)
		if has_exec {
			_ = device.mmio_bus_register(bus, UART2_BASE, UART2_SIZE, .PL011, 2, UART2_SPI_IRQ)
		}
	}
	if has_blk {
		_ = device.mmio_bus_register(bus, VIRTIO_MMIO_BASE, VIRTIO_MMIO_SIZE, .Virtio_MMIO, VIRTIO_BLK_SLOT, VIRTIO_SPI_BASE)
	}
	if has_net {
		_ = device.mmio_bus_register(bus, VIRTIO_NET_MMIO_BASE, VIRTIO_MMIO_SIZE, .Virtio_MMIO, VIRTIO_NET_SLOT, VIRTIO_NET_SPI_IRQ)
	}
	for i in 0 ..< fs_count {
		if i >= MAX_BIND_MOUNTS {
			break
		}
		_ = device.mmio_bus_register(
			bus,
			virtio_fs_mmio_base(i),
			VIRTIO_MMIO_SIZE,
			.Virtio_MMIO,
			VIRTIO_FS_SLOT_BASE + u8(i),
			virtio_fs_spi_irq(i),
		)
	}
	if has_balloon {
		_ = device.mmio_bus_register(
			bus,
			VIRTIO_BALLOON_MMIO_BASE,
			VIRTIO_MMIO_SIZE,
			.Virtio_MMIO,
			VIRTIO_BALLOON_SLOT,
			VIRTIO_BALLOON_SPI_IRQ,
		)
	}
	total_extra_blk := extra_blk_count
	if total_extra_blk == 0 && has_blk1 {
		total_extra_blk = 1
	}
	for bi in 0 ..< min(total_extra_blk, MAX_EXTRA_BLK_DISKS) {
		_ = device.mmio_bus_register(
			bus,
			VIRTIO_BLK1_MMIO_BASE + u64(bi) * VIRTIO_MMIO_SIZE,
			VIRTIO_MMIO_SIZE,
			.Virtio_MMIO,
			VIRTIO_BLK1_SLOT + u8(bi),
			VIRTIO_BLK1_SPI_IRQ + u32(bi),
		)
	}
}

@(private)
collect_virtio_fdt_devices :: proc(bus: ^device.MMIO_Bus, out: []fdt.Virtio_FDT_Device) -> int {
	cnt := 0
	for i in u32(0) ..< bus.count {
		if bus.regions.kind[i] == .Virtio_MMIO && cnt < len(out) {
			out[cnt] = fdt.Virtio_FDT_Device{
				base    = bus.regions.base[i],
				size    = bus.regions.end[i] - bus.regions.base[i],
				spi_irq = bus.regions.irq_spi[i],
			}
			cnt += 1
		}
	}
	return cnt
}

@(private)
run_vcpu_loop :: proc(rt: ^VM_Runtime, v: ^VCPU_State) -> Stop_Reason {
	vcpu := v.vcpu
	exit_info := v.exit_info
	multi := rt.multi_vcpu
	is_primary := v.vcpu_idx == 0
	err_buf: [256]u8
	vtimer_masked_pending := false
	last_reclaim_fault_pc: u64 = 0
	last_reclaim_fault_ipa: u64 = 0
	last_reclaim_fault_seq: u64 = 0
	reclaim_fault_retries: int = 0

	run_loop: for {
		if sync.atomic_load(&rt.smp.shutdown) {
			return rt.smp.stop_reason if rt.smp.stop_reason != .None else .Canceled
		}
		if !is_primary && sync.atomic_load(&rt.smp.pause_requested) {
			smp_secondary_park_for_pause(rt, v, true)
			continue run_loop
		}
		if is_primary {
			if rt.snap_on_ready && sync.atomic_exchange(&rt.snap_ready_pending, false) {
				nz, disk, emsg, ok := vmm_capture_live_snapshot(rt, rt.snap_dir, rt.snap_name, &rt.snap_info)
				if !ok {
					smp_request_shutdown(rt, 0, .Error, emsg)
					return .Error
				}
				rt.snap_nonzero_pages = nz
				rt.snap_disk_bytes = disk
				smp_request_shutdown(rt, 0, .Snapshot_Captured, "")
				return .Snapshot_Captured
			}
			if sync.atomic_exchange(&rt.live_snap_pending, false) {
				vmm_service_live_snapshot_request(rt)
			}
		}
		if vtimer_masked_pending {
			ctl: u64
			if hv.hv_vcpu_get_sys_reg(vcpu, .CNTV_CTL_EL0, &ctl) != .Success ||
				(ctl & 1) == 0 || (ctl & 2) != 0 || (ctl & 4) == 0 {
				_ = hv.hv_vcpu_set_vtimer_mask(vcpu, false)
				vtimer_masked_pending = false
			}
		}

		if r := hv.hv_vcpu_run(vcpu); r != .Success {
			msg := fmt.bprintf(err_buf[:], "vCPU %d hv_vcpu_run failed: %s (0x%x)", v.vcpu_idx, hv.return_string(r), u32(r))
			smp_request_shutdown(rt, v.vcpu_idx, .Error, msg)
			return .Error
		}

		switch exit_info.reason {
		case .Canceled:
			if sync.atomic_load(&rt.smp.shutdown) {
				return rt.smp.stop_reason if rt.smp.stop_reason != .None else .Canceled
			}
			if !is_primary && sync.atomic_load(&rt.smp.pause_requested) {
				smp_secondary_park_for_pause(rt, v, true)
				continue run_loop
			}
			if is_primary {
				_ = sync.atomic_exchange(rt.wake_requested, false)
			}
			// On Apple Silicon Hypervisor.framework, HV_EXIT_REASON_CANCELED is returned
			// whenever host pump threads call hv_vcpus_exit() (net_pump, stdin_pump,
			// exec_bridge, snapshot IPC) or a host signal interrupts hv_vcpu_run().
			// Overlapping wake calls can consume wake_requested once while a second
			// latched hv_vcpus_exit() triggers another .Canceled; never terminate the VM
			// unless rt.smp.shutdown was explicitly requested.
			continue run_loop

		case .VTimer_Activated:
			v.stats.vtimer_exits += 1
			// Per <Hypervisor/hv_vcpu.h>, Hypervisor.framework automatically masks
			// vtimer on HV_EXIT_REASON_VTIMER_ACTIVATED. Only unmask once CNTV_CTL_EL0
			// is no longer asserting (ENABLE=0, IMASK=1, or ISTATUS=0) to avoid an exit storm.
			ctl: u64
			if hv.hv_vcpu_get_sys_reg(vcpu, .CNTV_CTL_EL0, &ctl) == .Success &&
				(ctl & 1) != 0 && (ctl & 2) == 0 && (ctl & 4) != 0 {
				vtimer_masked_pending = true
			} else {
				_ = hv.hv_vcpu_set_vtimer_mask(vcpu, false)
				vtimer_masked_pending = false
			}

		case .Exception:
			esr := exit_info.exception.syndrome
			ec := (esr >> 26) & 0x3F
			iss := esr & 0x01FF_FFFF

			switch ec {
			case EC_INST_ABORT:
				ipa := u64(exit_info.exception.physical_address)
				pc: u64
				_ = hv.hv_vcpu_get_reg(vcpu, .PC, &pc)
				if rt.has_balloon && rt.balloon_reclaim_ctx != nil &&
				   ipa >= RAM_BASE && ipa < RAM_BASE + rt.guest_mem.size {
					bctx := rt.balloon_reclaim_ctx
					in_prog := sync.atomic_load(&bctx.reclaim_in_progress) > 0
					seq := sync.atomic_load(&bctx.reclaim_seq)
					if in_prog {
						for sync.atomic_load(&bctx.reclaim_in_progress) > 0 && !sync.atomic_load(&rt.smp.shutdown) {
							time.sleep(50 * time.Microsecond)
						}
						continue run_loop
					}
					if seq > 0 && !(pc == last_reclaim_fault_pc && ipa == last_reclaim_fault_ipa && seq == last_reclaim_fault_seq && reclaim_fault_retries >= 2) {
						if pc == last_reclaim_fault_pc && ipa == last_reclaim_fault_ipa && seq == last_reclaim_fault_seq {
							reclaim_fault_retries += 1
						} else {
							last_reclaim_fault_pc = pc
							last_reclaim_fault_ipa = ipa
							last_reclaim_fault_seq = seq
							reclaim_fault_retries = 1
						}
						continue run_loop
					}
				}
				msg := fmt.bprintf(err_buf[:], "vCPU %d instruction abort at PC=0x%x IPA=0x%x ESR=0x%x", v.vcpu_idx, pc, ipa, esr)
				smp_request_shutdown(rt, v.vcpu_idx, .Error, msg)
				return .Error

			case EC_DATA_ABORT:
				isv := (iss >> 24) & 1
				sas := (iss >> 22) & 3
				sse := (iss >> 21) & 1
				srt := u32((iss >> 16) & 0x1F)
				sf := (iss >> 15) & 1
				wnr := (iss >> 6) & 1
				access_bytes := u64(1) << sas
				ipa := u64(exit_info.exception.physical_address)

				// Tolerate transient Stage-2 faults inside guest RAM during an active
				// SMP virtio-balloon hv_vm_protect(0)/madvise/MEMORY_RWX reclaim window.
				if rt.has_balloon && rt.balloon_reclaim_ctx != nil &&
				   ipa >= RAM_BASE && ipa < RAM_BASE + rt.guest_mem.size {
					bctx := rt.balloon_reclaim_ctx
					in_prog := sync.atomic_load(&bctx.reclaim_in_progress) > 0
					seq := sync.atomic_load(&bctx.reclaim_seq)
					if in_prog {
						for sync.atomic_load(&bctx.reclaim_in_progress) > 0 && !sync.atomic_load(&rt.smp.shutdown) {
							time.sleep(50 * time.Microsecond)
						}
						continue run_loop
					}
					if seq > 0 {
						pc: u64
						_ = hv.hv_vcpu_get_reg(vcpu, .PC, &pc)
						if !(pc == last_reclaim_fault_pc && ipa == last_reclaim_fault_ipa && seq == last_reclaim_fault_seq && reclaim_fault_retries >= 2) {
							if pc == last_reclaim_fault_pc && ipa == last_reclaim_fault_ipa && seq == last_reclaim_fault_seq {
								reclaim_fault_retries += 1
							} else {
								last_reclaim_fault_pc = pc
								last_reclaim_fault_ipa = ipa
								last_reclaim_fault_seq = seq
								reclaim_fault_retries = 1
							}
							continue run_loop
						}
					}
				}

				if isv == 0 {
					pc: u64
					_ = hv.hv_vcpu_get_reg(vcpu, .PC, &pc)
					msg := fmt.bprintf(err_buf[:], "vCPU %d data abort without ISV at PC=0x%x IPA=0x%x ESR=0x%x", v.vcpu_idx, pc, ipa, esr)
					smp_request_shutdown(rt, v.vcpu_idx, .Error, msg)
					return .Error
				}

				if wnr != 0 {
					v.stats.mmio_writes += 1
					val: u64 = 0
					if srt != 31 {
						_ = hv.hv_vcpu_get_reg(vcpu, hv.Reg(srt), &val)
					}
					switch access_bytes {
					case 1: val &= 0xFF
					case 2: val &= 0xFFFF
					case 4: val &= 0xFFFF_FFFF
					}
					if kind, slot, off, found := device.mmio_bus_lookup(rt.mmio_bus, ipa); found {
						switch kind {
						case .PL011:
							sync.mutex_lock(rt.uart_mu)
							device.pl011_write(&rt.uarts[slot], off, val)
							sync.mutex_unlock(rt.uart_mu)
						case .Virtio_MMIO:
							switch slot {
							case VIRTIO_BLK_SLOT:
								if rt.has_blk {
									if multi { sync.mutex_lock(&rt.blk_mu) }
									if q_idx, kicked := virtio.mmio_write(&rt.blk_dev.transport, off, val, access_bytes); kicked && q_idx == 0 {
										virtio.blk_process_queue(rt.blk_dev, rt.guest_mem)
									}
									if multi { sync.mutex_unlock(&rt.blk_mu) }
								}
							case VIRTIO_NET_SLOT:
								if rt.has_net {
									sync.mutex_lock(rt.net_mu)
									q_idx, kicked := virtio.mmio_write(&rt.net_dev.transport, off, val, access_bytes)
									if kicked {
										virtio.net_handle_kick(rt.net_dev, q_idx, rt.guest_mem)
									}
									sync.mutex_unlock(rt.net_mu)
									if kicked {
										net_pump_wake(rt.net_pump)
									}
								}
							case VIRTIO_BALLOON_SLOT:
								if rt.has_balloon && rt.balloon_dev != nil {
									sync.mutex_lock(rt.balloon_mu)
									virtio.balloon_mmio_write(rt.balloon_dev, off, val, access_bytes, rt.guest_mem)
									sync.mutex_unlock(rt.balloon_mu)
								}
							case:
								// virtio-fs: QueueNotify bypasses irq_mu for parallel multi-queue I/O.
								if slot >= VIRTIO_FS_SLOT_BASE && slot < VIRTIO_FS_SLOT_BASE + MAX_BIND_MOUNTS {
									fs_idx := int(slot - VIRTIO_FS_SLOT_BASE)
									if fs_idx < rt.mount_count && rt.fs_devs[fs_idx] != nil {
										virtio.fs_mmio_write(rt.fs_devs[fs_idx], off, val, access_bytes, rt.guest_mem)
									}
								} else if slot >= VIRTIO_BLK1_SLOT && slot < VIRTIO_BLK1_SLOT + u8(MAX_EXTRA_BLK_DISKS) {
									bi := int(slot - VIRTIO_BLK1_SLOT)
									if bi < rt.extra_blk_count && rt.extra_blk_devs != nil {
										if multi { sync.mutex_lock(&rt.extra_blk_mus[bi]) }
										bdev := &rt.extra_blk_devs[bi]
										if q_idx, kicked := virtio.mmio_write(&bdev.transport, off, val, access_bytes); kicked && q_idx == 0 {
											virtio.blk_process_queue(bdev, rt.guest_mem)
										}
										if multi { sync.mutex_unlock(&rt.extra_blk_mus[bi]) }
									}
								}
							}
						case .Guest_Control:
							if multi { sync.mutex_lock(&rt.ctrl_mu) }
							device.guest_ctrl_write(rt.guest_ctrl, off, val)
							if multi { sync.mutex_unlock(&rt.ctrl_mu) }
						case .None:
						}
					}
				} else {
					v.stats.mmio_reads += 1
					val: u64 = 0
					if kind, slot, off, found := device.mmio_bus_lookup(rt.mmio_bus, ipa); found {
						switch kind {
						case .PL011:
							sync.mutex_lock(rt.uart_mu)
							val = device.pl011_read(&rt.uarts[slot], off)
							sync.mutex_unlock(rt.uart_mu)
						case .Virtio_MMIO:
							switch slot {
							case VIRTIO_BLK_SLOT:
								if rt.has_blk {
									if multi { sync.mutex_lock(&rt.blk_mu) }
									val = virtio.mmio_read(&rt.blk_dev.transport, off, access_bytes)
									if multi { sync.mutex_unlock(&rt.blk_mu) }
								}
							case VIRTIO_NET_SLOT:
								if rt.has_net {
									sync.mutex_lock(rt.net_mu)
									val = virtio.mmio_read(&rt.net_dev.transport, off, access_bytes)
									sync.mutex_unlock(rt.net_mu)
								}
							case VIRTIO_BALLOON_SLOT:
								if rt.has_balloon && rt.balloon_dev != nil {
									sync.mutex_lock(rt.balloon_mu)
									val = virtio.mmio_read(&rt.balloon_dev.transport, off, access_bytes)
									sync.mutex_unlock(rt.balloon_mu)
								}
							case:
								// virtio-fs: fine-grained irq_mu read inside FS_Device.
								if slot >= VIRTIO_FS_SLOT_BASE && slot < VIRTIO_FS_SLOT_BASE + MAX_BIND_MOUNTS {
									fs_idx := int(slot - VIRTIO_FS_SLOT_BASE)
									if fs_idx < rt.mount_count && rt.fs_devs[fs_idx] != nil {
										val = virtio.fs_mmio_read(rt.fs_devs[fs_idx], off, access_bytes)
									}
								} else if slot >= VIRTIO_BLK1_SLOT && slot < VIRTIO_BLK1_SLOT + u8(MAX_EXTRA_BLK_DISKS) {
									bi := int(slot - VIRTIO_BLK1_SLOT)
									if bi < rt.extra_blk_count && rt.extra_blk_devs != nil {
										if multi { sync.mutex_lock(&rt.extra_blk_mus[bi]) }
										val = virtio.mmio_read(&rt.extra_blk_devs[bi].transport, off, access_bytes)
										if multi { sync.mutex_unlock(&rt.extra_blk_mus[bi]) }
									}
								}
							}
						case .Guest_Control:
							if multi { sync.mutex_lock(&rt.ctrl_mu) }
							val = device.guest_ctrl_read(rt.guest_ctrl, off)
							if multi { sync.mutex_unlock(&rt.ctrl_mu) }
						case .None:
						}
					}
					if sse != 0 {
						val = sign_extend(val, access_bytes, sf != 0)
					} else if sf == 0 {
						val &= 0xFFFF_FFFF
					}
					if srt != 31 {
						_ = hv.hv_vcpu_set_reg(vcpu, hv.Reg(srt), val)
					}
				}
				advance_pc(vcpu)

			case EC_HVC64, EC_SMC64:
				x0, x1, x2, x3: u64
				_ = hv.hv_vcpu_get_reg(vcpu, .X0, &x0)
				_ = hv.hv_vcpu_get_reg(vcpu, .X1, &x1)
				fn_id := u32(x0)
				if fn_id == PSCI_CPU_ON_64 || fn_id == PSCI_CPU_ON_32 {
					_ = hv.hv_vcpu_get_reg(vcpu, .X2, &x2)
					_ = hv.hv_vcpu_get_reg(vcpu, .X3, &x3)
				}
				if ec == EC_HVC64 {
					v.stats.hvc_calls += 1
				} else {
					v.stats.smc_calls += 1
				}
				psci_ret, stop := handle_psci_smp(&rt.smp, v.vcpu_idx, fn_id, x1, x2, x3)
				_ = hv.hv_vcpu_set_reg(vcpu, .X0, psci_ret)
				// ARMv8 spec: HVC already advances PC; trapped SMC does not.
				if ec == EC_SMC64 {
					advance_pc(vcpu)
				}
				if stop == .CPU_Off {
					if is_primary {
						smp_request_shutdown(rt, v.vcpu_idx, .CPU_Off, "")
					}
					return .CPU_Off
				}
				if stop != .None {
					smp_request_shutdown(rt, v.vcpu_idx, stop, "")
					return stop
				}

			case EC_SYSREG:
				v.stats.sysreg_traps += 1
				direction := iss & 1 // 1 = MRS (read), 0 = MSR (write)
				rt_reg := u32((iss >> 5) & 0x1F)
				if direction == 1 && rt_reg != 31 {
					_ = hv.hv_vcpu_set_reg(vcpu, hv.Reg(rt_reg), 0)
				}
				advance_pc(vcpu)

			case EC_WFI_WFE:
				v.stats.wfi_traps += 1
				is_wfe := (iss & 1) != 0
				if !is_wfe && rt.run_mode && !sync.atomic_load(rt.wake_requested) {
					time.sleep(1 * time.Millisecond)
				}
				advance_pc(vcpu)

			case:
				pc: u64
				_ = hv.hv_vcpu_get_reg(vcpu, .PC, &pc)
				msg := fmt.bprintf(err_buf[:], "vCPU %d unhandled guest exception EC=0x%x ESR=0x%x PC=0x%x IPA=0x%x", v.vcpu_idx, ec, esr, pc, u64(exit_info.exception.physical_address))
				smp_request_shutdown(rt, v.vcpu_idx, .Error, msg)
				return .Error
			}

		case .Unknown:
			msg := fmt.bprintf(err_buf[:], "vCPU %d hv_vcpu_run exited with HV_EXIT_REASON_UNKNOWN", v.vcpu_idx)
			smp_request_shutdown(rt, v.vcpu_idx, .Error, msg)
			return .Error
		}
	}
}

boot :: proc(cfg: Boot_Config) -> (res: Boot_Result) {
	if cfg.use_rosetta {
		return vz_boot_and_run(cfg)
	}

	t_total_start := time.tick_now()

	mem_mib := cfg.mem_mib
	if mem_mib < 32 || mem_mib > MAX_GUEST_MEM_MIB {
		res.stop_reason = .Error
		res.err_msg = "guest memory must be between 32 MiB and 262144 MiB"
		return
	}
	vcpu_count := cfg.vcpu_count
	if vcpu_count == 0 {
		vcpu_count = 1
	}
	if vcpu_count > MAX_VCPUS {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("requested %d vCPUs exceeds maximum (%d)", vcpu_count, MAX_VCPUS)
		return
	}
	max_host_vcpus: u32 = 0
	if r := hv.hv_vm_get_max_vcpu_count(&max_host_vcpus); r == .Success && max_host_vcpus > 0 && vcpu_count > max_host_vcpus {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("requested %d vCPUs exceeds host Hypervisor.framework limit (%d)", vcpu_count, max_host_vcpus)
		return
	}
	mount_count := 0
	has_docker_sock_mount := false
	for m in cfg.mounts {
		switch m.kind {
		case .Docker_Sock:
			has_docker_sock_mount = true
		case .Bind, .Volume:
			mount_count += 1
		}
	}
	if mount_count > MAX_BIND_MOUNTS {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("too many bind mounts (%d, maximum is %d)", mount_count, MAX_BIND_MOUNTS)
		return
	}
	ram_size := loader.align_up(mem_mib * 1024 * 1024, PAGE_SIZE)

	// =========================================================================
	// Phase 1: VM, Guest RAM, In-Kernel GICv3, and vCPU Creation
	// =========================================================================
	t_setup_start := time.tick_now()

	vm_cfg := hv.hv_vm_config_create()
	defer if vm_cfg != nil { hv.os_release(rawptr(vm_cfg)) }

	if r := hv.hv_vm_create(vm_cfg); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_vm_create failed: %s (0x%x) — is binary codesigned with com.apple.security.hypervisor?", hv.return_string(r), u32(r))
		return
	}
	defer hv.hv_vm_destroy()

	// Allocate guest RAM via anonymous MAP_PRIVATE mmap (16 KiB page-aligned on
	// Apple Silicon) rather than hv_vm_allocate: XNU ignores madvise() on
	// hv_vm_allocate objects, whereas mmap-backed hv_vm_map memory immediately
	// reclaims host phys_footprint on virtio-balloon madvise(MADV_DONTNEED / MADV_FREE_REUSABLE).
	ram_ptr := posix.mmap(nil, c.size_t(ram_size), {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS}, -1, 0)
	if ram_ptr == nil || ram_ptr == posix.MAP_FAILED {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("mmap(%d bytes) for guest RAM failed (errno=%d)", ram_size, posix.errno())
		return
	}
	defer _ = posix.munmap(ram_ptr, c.size_t(ram_size))

	if r := hv.hv_vm_map(ram_ptr, hv.IPA(RAM_BASE), c.size_t(ram_size), hv.MEMORY_RWX); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_vm_map failed: %s", hv.return_string(r))
		return
	}
	defer hv.hv_vm_unmap(hv.IPA(RAM_BASE), c.size_t(ram_size))

	// Query host GICv3 geometry and instantiate Apple's in-kernel GICv3 BEFORE hv_vcpu_create.
	dist_size, dist_align, rdist_reg_size, rdist_size, rdist_align: c.size_t
	spi_base, spi_count, vtimer_intid, ptimer_intid: u32
	if r := hv.hv_gic_get_distributor_size(&dist_size); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_get_distributor_size failed: %s", hv.return_string(r))
		return
	}
	_ = hv.hv_gic_get_distributor_base_alignment(&dist_align)
	_ = hv.hv_gic_get_redistributor_region_size(&rdist_reg_size)
	_ = hv.hv_gic_get_redistributor_size(&rdist_size)
	_ = hv.hv_gic_get_redistributor_base_alignment(&rdist_align)
	_ = hv.hv_gic_get_spi_interrupt_range(&spi_base, &spi_count)
	_ = hv.hv_gic_get_intid(.EL1_Virtual_Timer, &vtimer_intid)
	_ = hv.hv_gic_get_intid(.EL1_Physical_Timer, &ptimer_intid)

	gic_dist_base := loader.align_up(GIC_DIST_BASE, u64(max(dist_align, 1)))
	gic_rdist_base := loader.align_up(GIC_RDIST_BASE, u64(max(rdist_align, 1)))
	if rdist_size > 0 && c.size_t(vcpu_count) * rdist_size > rdist_reg_size {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("GICv3 redistributor region (%d bytes) too small for %d vCPUs (%d bytes each)", rdist_reg_size, vcpu_count, rdist_size)
		return
	}
	if gic_rdist_base + u64(rdist_reg_size) > RAM_BASE {
		res.stop_reason = .Error
		res.err_msg = "GICv3 redistributor region overlaps guest RAM"
		return
	}
	uart_intid := spi_base + UART0_SPI_IRQ
	uart1_intid := spi_base + UART1_SPI_IRQ
	uart2_intid := spi_base + UART2_SPI_IRQ
	blk_intid := spi_base + VIRTIO_SPI_BASE
	net_intid := spi_base + VIRTIO_NET_SPI_IRQ
	balloon_intid := spi_base + VIRTIO_BALLOON_SPI_IRQ
	has_balloon := cfg.run_mode && !cfg.disable_balloon
	has_blk1_early := len(cfg.rootfs_path) > 0 && len(cfg.upper_rootfs_path) > 0
	n_extra_lowers := min(len(cfg.extra_lower_paths), MAX_OVERLAY_LOWER_DISKS) if has_blk1_early else 0
	extra_blk_count_early := (n_extra_lowers + 1) if has_blk1_early else 0
	max_spi_irq := VIRTIO_NET_SPI_IRQ
	if mount_count > 0 {
		max_spi_irq = virtio_fs_spi_irq(mount_count - 1)
	}
	if has_balloon && VIRTIO_BALLOON_SPI_IRQ > max_spi_irq {
		max_spi_irq = VIRTIO_BALLOON_SPI_IRQ
	}
	if extra_blk_count_early > 0 {
		last_blk_spi := VIRTIO_BLK1_SPI_IRQ + u32(extra_blk_count_early - 1)
		if last_blk_spi > max_spi_irq do max_spi_irq = last_blk_spi
	}
	if spi_base + max_spi_irq >= spi_base + spi_count {
		res.stop_reason = .Error
		res.err_msg = "device SPI interrupts outside GIC supported SPI range"
		return
	}

	gic_cfg := hv.hv_gic_config_create()
	if gic_cfg == nil {
		res.stop_reason = .Error
		res.err_msg = "hv_gic_config_create returned nil"
		return
	}
	defer hv.os_release(rawptr(gic_cfg))

	if r := hv.hv_gic_config_set_distributor_base(gic_cfg, hv.IPA(gic_dist_base)); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_config_set_distributor_base failed: %s", hv.return_string(r))
		return
	}
	if r := hv.hv_gic_config_set_redistributor_base(gic_cfg, hv.IPA(gic_rdist_base)); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_config_set_redistributor_base failed: %s", hv.return_string(r))
		return
	}
	if r := hv.hv_gic_create(gic_cfg); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_gic_create failed: %s", hv.return_string(r))
		return
	}

	vcpu_cfg := hv.hv_vcpu_config_create()
	defer if vcpu_cfg != nil { hv.os_release(rawptr(vcpu_cfg)) }

	vcpu: hv.VCPU
	exit_info: ^hv.VCPU_Exit
	if r := hv.hv_vcpu_create(&vcpu, &exit_info, vcpu_cfg); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_vcpu_create failed: %s", hv.return_string(r))
		return
	}
	defer hv.hv_vcpu_destroy(vcpu)

	mpidr0, mpidr0_aff, rdist0, mr0 := smp_configure_mpidr(vcpu, 0)
	if mr0 != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("vCPU 0 MPIDR_EL1/GIC setup failed: %s", hv.return_string(mr0))
		return
	}

	rt := new(VM_Runtime)
	defer free(rt)
	smp_init(&rt.smp, vcpu_count)
	rt.multi_vcpu = vcpu_count > 1
	rt.run_mode = cfg.run_mode
	_ = hv.hv_vcpu_get_vtimer_offset(vcpu, &rt.smp.vtimer_offset)

	rt.smp.vcpus[0].vcpu = vcpu
	rt.smp.vcpus[0].exit_info = exit_info
	rt.smp.vcpus[0].has_handle = true
	rt.smp.vcpus[0].init_ok = true
	rt.smp.vcpus[0].mpidr_el1 = mpidr0
	rt.smp.vcpus[0].mpidr_aff = mpidr0_aff
	rt.smp.vcpus[0].rdist_base = rdist0
	rt.smp.vcpus[0].rt = rt

	// Per Apple hv_gic.h, all vCPUs must be created and have their MPIDR_EL1 set
	// before any vCPU runs (topology is final once running).
	defer smp_shutdown_and_join(rt)
	if vcpu_count > 1 && !smp_spawn_secondaries(rt) {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("%s", string(rt.smp.err_buf[:rt.smp.err_len])) if rt.smp.err_len > 0 else "failed to initialize secondary vCPUs"
		return
	}

	res.timings.vm_setup = time.tick_since(t_setup_start)

	use_tty := cfg.run_mode && !cfg.no_tty && is_stdin_tty()
	term_rows, term_cols := 24, 80
	if use_tty {
		term_rows, term_cols = get_terminal_size()
	}

	// =========================================================================
	// Flat #soa MMIO Bus Registration & Device Setup
	// =========================================================================
	has_blk := len(cfg.rootfs_path) > 0
	has_blk1 := has_blk && len(cfg.upper_rootfs_path) > 0
	blk_dev: virtio.Blk_Device
	blk_irq_ctx := UART_IRQ_Ctx{intid = blk_intid}
	if has_blk {
		blk_read_only := cfg.read_only || cfg.use_overlay || has_blk1
		if !virtio.blk_open(&blk_dev, cfg.rootfs_path, blk_read_only, uart_on_irq, &blk_irq_ctx) {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("failed to open rootfs block image '%s'", cfg.rootfs_path)
			return
		}
	}
	defer if has_blk { virtio.blk_destroy(&blk_dev) }

	extra_blk_devs := new([MAX_EXTRA_BLK_DISKS]virtio.Blk_Device)
	extra_blk_irq_ctxs: [MAX_EXTRA_BLK_DISKS]UART_IRQ_Ctx
	extra_blk_count := 0
	defer {
		for bi in 0 ..< extra_blk_count {
			virtio.blk_destroy(&extra_blk_devs[bi])
		}
		free(extra_blk_devs)
	}
	if has_blk1 {
		for k in 0 ..< n_extra_lowers {
			bi := extra_blk_count
			extra_blk_irq_ctxs[bi] = UART_IRQ_Ctx{intid = spi_base + VIRTIO_BLK1_SPI_IRQ + u32(bi)}
			if !virtio.blk_open(&extra_blk_devs[bi], cfg.extra_lower_paths[k], true, uart_on_irq, &extra_blk_irq_ctxs[bi]) {
				res.stop_reason = .Error
				res.err_msg = fmt.tprintf("failed to open overlay lower delta block image '%s'", cfg.extra_lower_paths[k])
				return
			}
			extra_blk_count += 1
		}
		upper_bi := extra_blk_count
		extra_blk_irq_ctxs[upper_bi] = UART_IRQ_Ctx{intid = spi_base + VIRTIO_BLK1_SPI_IRQ + u32(upper_bi)}
		// Ephemeral build upperdir disk is read back immediately from macOS unified buffer cache
		// after VM exit; disabling NVMe fsync barriers eliminates dpkg/apk/npm/uv flush stalls.
		if !virtio.blk_open(&extra_blk_devs[upper_bi], cfg.upper_rootfs_path, false, uart_on_irq, &extra_blk_irq_ctxs[upper_bi], no_fsync = true) {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("failed to open overlay upper block image '%s'", cfg.upper_rootfs_path)
			return
		}
		extra_blk_count += 1
	}

	has_net := cfg.enable_net
	net_stack: ^net.Stack = nil
	net_dev: virtio.Net_Device
	net_irq_ctx := UART_IRQ_Ctx{intid = net_intid}
	defer if net_stack != nil {
		net.stack_destroy(net_stack)
		free(net_stack)
	}
	if has_net {
		net_stack = new(net.Stack)
		net.stack_init(net_stack, cfg.net_config)
		if cfg.net_config.switch_cfg.enabled && !net_stack.peer_switch.enabled {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("failed to initialize container peer switch in '%s'", cfg.net_config.switch_cfg.peers_dir)
			return
		}
		for eh in cfg.extra_hosts {
			if len(eh.hostname) > 0 {
				_ = net.stack_add_extra_host(net_stack, eh.hostname, eh.ip)
			}
		}
		for pf, i in cfg.port_forwards {
			bind_ip := port_forward_bind_ip(pf)
			actual_port, pf_ok := net.stack_add_port_forward(net_stack, pf.host_port, pf.guest_port, bind_ip, pf.proto)
			if !pf_ok {
				proto_s := "udp" if pf.proto == .UDP else "tcp"
				res.stop_reason = .Error
				res.err_msg = fmt.tprintf(
					"failed to bind host %d.%d.%d.%d:%d/%s -> guest %d (address in use or permission denied)",
					bind_ip[0], bind_ip[1], bind_ip[2], bind_ip[3], pf.host_port, proto_s, pf.guest_port,
				)
				return
			}
			cfg.port_forwards[i].bind_ip = bind_ip
			cfg.port_forwards[i].has_bind_ip = true
			cfg.port_forwards[i].host_port = actual_port
		}
		virtio.net_init(&net_dev, net_stack, net_stack.guest_mac, virtio.NET_DEFAULT_MTU, uart_on_irq, &net_irq_ctx)
	}

	fs_devs: [MAX_BIND_MOUNTS]^virtio.FS_Device
	fs_irq_ctxs: [MAX_BIND_MOUNTS]UART_IRQ_Ctx
	defer {
		for i in 0 ..< MAX_BIND_MOUNTS {
			if fs_devs[i] != nil {
				virtio.fs_destroy(fs_devs[i])
				free(fs_devs[i])
				fs_devs[i] = nil
			}
		}
	}
	if mount_count > 0 {
		raise_nofile_rlimit()
	}
	fs_slot := 0
	for m in cfg.mounts {
		switch m.kind {
		case .Docker_Sock:
			continue
		case .Bind, .Volume:
		}
		i := fs_slot
		fs_slot += 1
		fs_irq_ctxs[i] = UART_IRQ_Ctx{intid = spi_base + virtio_fs_spi_irq(i)}
		tag_buf: [16]u8
		tag := virtio_fs_tag(tag_buf[:], i)
		dev := new(virtio.FS_Device)
		init_ok: bool
		if m.is_file {
			init_ok = virtio.fs_init_file(dev, m.host_path, tag, m.read_only, uart_on_irq, &fs_irq_ctxs[i])
		} else {
			fs_req_queues := int(clamp(vcpu_count, 1, u32(virtio.FS_MAX_REQ_QUEUES)))
			init_ok = virtio.fs_init(dev, m.host_path, tag, m.read_only, uart_on_irq, &fs_irq_ctxs[i], num_req_queues = fs_req_queues)
		}
		if !init_ok {
			free(dev)
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("failed to initialize virtio-fs bind mount '%s' -> '%s'", m.host_path, m.guest_path)
			return
		}
		dev.cache_mode = m.cache_mode
		fs_devs[i] = dev
	}

	balloon_dev: virtio.Balloon_Device
	balloon_irq_ctx := UART_IRQ_Ctx{intid = balloon_intid}
	balloon_reclaim_ctx := Balloon_HV_Reclaim_Ctx{ram_ptr = ram_ptr, ram_base = RAM_BASE, ram_size = ram_size}
	if has_balloon {
		virtio.balloon_init(&balloon_dev, ram_size, uart_on_irq, &balloon_irq_ctx)
		balloon_dev.reclaim_fn = vmm_balloon_hv_reclaim
		balloon_dev.reclaim_ctx = &balloon_reclaim_ctx
	}
	defer if has_balloon { virtio.balloon_destroy(&balloon_dev) }

	has_exec := cfg.run_mode && len(cfg.exec_sock_path) > 0
	has_docker_sock := cfg.run_mode && (has_docker_sock_mount || cfg.docker_sock_handler.on_frame != nil)
	has_uart2 := has_exec || has_docker_sock || (cfg.run_mode && (cfg.enable_uart2 || cfg.snapshot_on_ready))
	mmio_bus: device.MMIO_Bus
	setup_mmio_bus(&mmio_bus, cfg.run_mode, has_blk, has_net, mount_count, has_uart2, has_balloon, has_blk1, extra_blk_count)

	// =========================================================================
	// Phase 2: Kernel, Initrd, and Arena-Built FDT Loading
	// =========================================================================
	t_load_start := time.tick_now()
	guest_ram := ([^]u8)(ram_ptr)[:ram_size]

	raw_kernel, k_err := os.read_entire_file(cfg.kernel_path, context.allocator)
	if k_err != nil {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("failed to read kernel '%s': %v", cfg.kernel_path, k_err)
		return
	}
	defer delete(raw_kernel)

	kernel_img, hdr, kernel_owned, img_err := loader.prepare_kernel_image(raw_kernel, context.allocator)
	if img_err != .None {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("invalid ARM64 kernel image '%s': %v", cfg.kernel_path, img_err)
		return
	}
	defer if kernel_owned { delete(kernel_img) }

	kernel_off := hdr.text_offset
	kernel_gpa := RAM_BASE + kernel_off
	effective_ksize := loader.effective_image_size(hdr, len(kernel_img))
	fdt_off := ram_size - DTB_SLOT_SIZE
	fdt_gpa := RAM_BASE + fdt_off

	if kernel_off > fdt_off || effective_ksize > fdt_off - kernel_off {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("guest RAM (%d MiB) too small for kernel image (%d MiB effective)", mem_mib, (effective_ksize + 1024*1024 - 1) / (1024*1024))
		return
	}
	kernel_end := kernel_off + effective_ksize
	copy(guest_ram[kernel_off:], kernel_img)
	res.kernel_size = len(kernel_img)

	initrd_start: u64 = 0
	initrd_end: u64 = 0
	if len(cfg.initrd_path) > 0 {
		initrd_bytes, i_err := os.read_entire_file(cfg.initrd_path, context.allocator)
		if i_err != nil {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("failed to read initrd '%s': %v", cfg.initrd_path, i_err)
			return
		}
		defer delete(initrd_bytes)

		initrd_off := loader.align_up(kernel_end, 0x20_0000)
		if initrd_off < kernel_end || initrd_off > fdt_off || u64(len(initrd_bytes)) > fdt_off - initrd_off {
			res.stop_reason = .Error
			res.err_msg = fmt.tprintf("guest RAM (%d MiB) too small for kernel + initrd", mem_mib)
			return
		}
		copy(guest_ram[initrd_off:], initrd_bytes)
		initrd_start = RAM_BASE + initrd_off
		initrd_end = initrd_start + u64(len(initrd_bytes))
		res.initrd_size = len(initrd_bytes)

		// In run mode, concatenate an in-RAM CPIO archive containing /dokar.cfg.
		if cfg.run_mode {
			cfg_payload, cfg_ok := build_run_cfg_payload(cfg, use_tty, term_rows, term_cols, context.allocator)
			if !cfg_ok {
				res.stop_reason = .Error
				res.err_msg = "invalid run config payload (embedded NUL byte or exceeds 64 KiB limit)"
				return
			}
			defer delete(cfg_payload)
			cfg_cpio := cpio.pack_single_file("dokar.cfg", cfg_payload, 0o600, context.allocator)
			defer delete(cfg_cpio)

			initrd_end_off := initrd_end - RAM_BASE
			aligned_end := loader.align_up(initrd_end_off, 4)
			if aligned_end < initrd_end_off || aligned_end > fdt_off || u64(len(cfg_cpio)) > fdt_off - aligned_end {
				res.stop_reason = .Error
				res.err_msg = "guest RAM too small for run config initrd overlay"
				return
			}
			copy(guest_ram[aligned_end:], cfg_cpio)
			initrd_end = RAM_BASE + aligned_end + u64(len(cfg_cpio))
		}
	}

	// Build FDT in a small stack-backed arena (zero heap churn).
	virtio_fdt_buf: [device.MAX_MMIO_REGIONS]fdt.Virtio_FDT_Device
	virtio_fdt_cnt := collect_virtio_fdt_devices(&mmio_bus, virtio_fdt_buf[:])

	fdt_arena_buf: [64 * 1024]u8
	fdt_arena: mem.Arena
	mem.arena_init(&fdt_arena, fdt_arena_buf[:])
	fdt_alloc := mem.arena_allocator(&fdt_arena)

	cpu_mpidrs: [MAX_VCPUS]u64
	for i in u32(0) ..< vcpu_count {
		cpu_mpidrs[i] = rt.smp.vcpus[i].mpidr_aff
	}

	// Seed guest Linux CRNG via /chosen/rng-seed so early getrandom() calls
	// (python3, node, openssl, apt, apk) never block 4-5s in try_to_generate_entropy().
	rng_seed: [64]u8
	arc4random_buf(&rng_seed[0], len(rng_seed))

	dtb, dtb_ok := fdt.build_virt_dtb(fdt.Virt_Config{
		ram_base       = RAM_BASE,
		ram_size       = ram_size,
		vcpu_count     = vcpu_count,
		cpu_mpidrs     = cpu_mpidrs[:vcpu_count],
		cmdline        = cfg.cmdline,
		initrd_start   = initrd_start,
		initrd_end     = initrd_end,
		gic_dist_base  = gic_dist_base,
		gic_dist_size  = u64(dist_size),
		gic_rdist_base = gic_rdist_base,
		gic_rdist_size = u64(rdist_reg_size),
		uart_base      = UART0_BASE,
		uart_size      = UART0_SIZE,
		uart_spi_irq   = UART0_SPI_IRQ,
		uart1_base     = UART1_BASE if cfg.run_mode else 0,
		uart1_size     = UART1_SIZE if cfg.run_mode else 0,
		uart1_spi_irq  = UART1_SPI_IRQ,
		uart2_base     = UART2_BASE if has_uart2 else 0,
		uart2_size     = UART2_SIZE if has_uart2 else 0,
		uart2_spi_irq  = UART2_SPI_IRQ,
		stdout_uart    = 1 if cfg.run_mode else 0,
		vtimer_ppi     = vtimer_intid - 16,
		ptimer_ppi     = ptimer_intid - 16,
		virtio_devices = virtio_fdt_buf[:virtio_fdt_cnt],
		rng_seed       = rng_seed[:],
	}, fdt_alloc)
	if !dtb_ok || u64(len(dtb)) > DTB_SLOT_SIZE {
		res.stop_reason = .Error
		res.err_msg = "failed to build guest FDT"
		return
	}
	copy(guest_ram[fdt_off:], dtb)
	res.dtb_size = len(dtb)

	// Initialize vCPU registers per Linux ARM64 boot protocol:
	//   x0 = FDT physical address, x1..x3 = 0, PC = kernel entry, CPSR = EL1h + DAIF masked.
	if r := hv.hv_vcpu_set_reg(vcpu, .CPSR, ARM64_CPSR_EL1H_DAIF); r != .Success {
		res.stop_reason = .Error
		res.err_msg = fmt.tprintf("hv_vcpu_set_reg(CPSR) failed: %s", hv.return_string(r))
		return
	}
	_ = hv.hv_vcpu_set_reg(vcpu, .PC, kernel_gpa)
	_ = hv.hv_vcpu_set_reg(vcpu, .X0, fdt_gpa)
	_ = hv.hv_vcpu_set_reg(vcpu, .X1, 0)
	_ = hv.hv_vcpu_set_reg(vcpu, .X2, 0)
	_ = hv.hv_vcpu_set_reg(vcpu, .X3, 0)

	res.timings.image_load = time.tick_since(t_load_start)

	// =========================================================================
	// Phase 3: Virtual Devices, Raw TTY, Stdin Pump & vCPU Execution Loop
	// =========================================================================
	tee_fd := posix.FD(-1)
	has_tee_fd := false
	if len(cfg.console_log_path) > 0 {
		if slash := strings.last_index_byte(cfg.console_log_path, '/'); slash > 0 {
			_ = ensure_dir_all(cfg.console_log_path[:slash])
		}
		cpath := strings.clone_to_cstring(cfg.console_log_path)
		fd := posix.open(cpath, {.WRONLY, .CREAT, .APPEND, .CLOEXEC}, {.IRUSR, .IWUSR})
		delete(cpath)
		if fd >= 0 {
			tee_fd = fd
			has_tee_fd = true
		}
	}
	defer if has_tee_fd && tee_fd >= 0 {
		posix.close(tee_fd)
	}

	ts_writer: Log_Timestamp_Writer
	eff_ts_path := cfg.console_ts_log_path
	owns_ts_path := false
	if len(eff_ts_path) == 0 && len(cfg.console_log_path) > 0 {
		eff_ts_path = fmt.aprintf("%s.ts", cfg.console_log_path)
		owns_ts_path = true
	}
	if len(eff_ts_path) > 0 {
		if slash := strings.last_index_byte(eff_ts_path, '/'); slash > 0 {
			_ = ensure_dir_all(eff_ts_path[:slash])
		}
		_ = log_ts_writer_open(&ts_writer, eff_ts_path)
	}
	if owns_ts_path do delete(eff_ts_path)
	defer log_ts_writer_close(&ts_writer)

	serial_tracker := Serial_Tracker{
		marker          = cfg.init_marker,
		quiet           = cfg.quiet_serial,
		flush_immediate = cfg.run_mode,
		write_fn        = cfg.serial_write_fn,
		write_data      = cfg.serial_write_data,
		has_tee_fd      = has_tee_fd,
		tee_fd          = tee_fd,
		ts_writer       = &ts_writer if ts_writer.active else nil,
	}
	guest_ready := false
	ctrl_tracker := Ctrl_Tracker{
		verbose_boot    = cfg.verbose_boot,
		guest_ready     = &guest_ready,
		snap_ready_flag = &rt.snap_ready_pending if cfg.snapshot_on_ready else nil,
	}

	uart_irq_ctxs := [3]UART_IRQ_Ctx{
		{intid = uart_intid},
		{intid = uart1_intid},
		{intid = uart2_intid},
	}
	uarts: [3]device.PL011
	exec_bridge: Exec_Bridge
	ctrl_tracker.uart = &uarts[1]
	device.pl011_init(&uarts[0], serial_on_tx, &serial_tracker, uart_on_irq, &uart_irq_ctxs[0])
	device.pl011_init(&uarts[1], ctrl_on_tx, &ctrl_tracker, uart_on_irq, &uart_irq_ctxs[1])
	device.pl011_init(&uarts[2], exec_uart_on_tx, &exec_bridge, uart_on_irq, &uart_irq_ctxs[2])

	guest_ctrl: device.Guest_Control
	device.guest_ctrl_init(&guest_ctrl)

	guest_mem := virtio.Guest_Mem{
		ptr      = ([^]u8)(ram_ptr),
		gpa_base = RAM_BASE,
		size     = ram_size,
	}

	uart_mu: sync.Mutex
	net_mu: sync.Mutex
	balloon_mu: sync.Mutex
	wake_requested := false

	term_guard: Term_Guard
	if use_tty {
		_ = term_enter_raw(&term_guard)
	}
	defer term_restore(&term_guard)

	stdin_pump: Stdin_Pump
	if cfg.run_mode && !cfg.disable_stdin {
		_ = stdin_pump_start(&stdin_pump, &uarts[0], &uarts[1], &uart_mu, vcpu, &wake_requested, &guest_ready, use_tty)
	}
	defer stdin_pump_stop(&stdin_pump)

	net_pump: Net_Pump
	if has_net {
		_ = net_pump_start(&net_pump, &net_dev, guest_mem, &net_mu, vcpu, &wake_requested)
	}
	defer net_pump_stop(&net_pump)

	balloon_pump: Balloon_Pump
	if has_balloon {
		_ = balloon_pump_start(&balloon_pump, &balloon_dev, guest_mem, &balloon_mu, vcpu, &wake_requested)
	}
	defer balloon_pump_stop(&balloon_pump)

	stats_pub: Stats_Publisher
	if len(cfg.stats_path) > 0 {
		_ = stats_publisher_start(&stats_pub, cfg.stats_path, has_blk, &blk_dev, extra_blk_count, extra_blk_devs, has_net, &net_dev)
	}
	defer stats_publisher_stop(&stats_pub)

	if has_exec || has_docker_sock {
		if exec_bridge_start(&exec_bridge, cfg.exec_sock_path, &uarts[2], &uart_mu, vcpu, &wake_requested, &guest_ready, true, cfg.docker_sock_handler) {
			exec_bridge.on_snapshot_req = vmm_handle_snapshot_ipc
			exec_bridge.snapshot_ctx = rt
		}
	}
	defer exec_bridge_stop(&exec_bridge)

	if cfg.on_ports_bound != nil {
		cfg.on_ports_bound(cfg.on_ports_bound_data, cfg.port_forwards)
	}

	rt.mmio_bus = &mmio_bus
	rt.guest_mem = guest_mem
	rt.uarts = &uarts
	rt.uart_mu = &uart_mu
	rt.serial_tracker = &serial_tracker
	rt.ctrl_tracker = &ctrl_tracker
	rt.guest_ctrl = &guest_ctrl
	rt.has_blk = has_blk
	rt.blk_dev = &blk_dev
	rt.extra_blk_count = extra_blk_count
	rt.extra_blk_devs = extra_blk_devs
	rt.has_net = has_net
	rt.net_dev = &net_dev
	rt.net_mu = &net_mu
	rt.net_pump = &net_pump
	rt.has_balloon = has_balloon
	rt.balloon_dev = &balloon_dev
	rt.balloon_mu = &balloon_mu
	rt.balloon_reclaim_ctx = &balloon_reclaim_ctx if has_balloon else nil
	rt.mount_count = mount_count
	rt.fs_devs = &fs_devs
	rt.wake_requested = &wake_requested
	rt.ram_slice = guest_ram
	rt.rootfs_path = cfg.rootfs_path
	rt.blk_read_only = cfg.read_only
	rt.blk_use_overlay = cfg.use_overlay
	rt.gic_dist_base = gic_dist_base
	rt.gic_rdist_base = gic_rdist_base
	rt.dtb_gpa = fdt_gpa
	rt.has_uart2 = has_uart2
	rt.snap_on_ready = cfg.snapshot_on_ready
	rt.snap_idle_mode = cfg.snapshot_idle_mode
	rt.snap_dir = cfg.snapshot_dir
	rt.snap_name = cfg.snapshot_name
	rt.snap_info = cfg.snapshot_info

	t_vcpu_start := time.tick_now()
	serial_tracker.vcpu_start = t_vcpu_start

	primary_stop := run_vcpu_loop(rt, &rt.smp.vcpus[0])
	smp_shutdown_and_join(rt)

	res.snapshot_nonzero_pages = rt.snap_nonzero_pages
	res.snapshot_disk_bytes = rt.snap_disk_bytes
	res.stop_reason = rt.smp.stop_reason if rt.smp.stop_reason != .None else primary_stop
	if rt.smp.err_len > 0 {
		res.err_msg = fmt.tprintf("%s", string(rt.smp.err_buf[:rt.smp.err_len]))
	}
	res.stats = smp_aggregate_stats(&rt.smp)

	sync.mutex_lock(&uart_mu)
	serial_flush(&serial_tracker)
	ctrl_flush(&ctrl_tracker)
	sync.mutex_unlock(&uart_mu)

	if has_blk {
		res.blk_stats = blk_dev.stats
	}
	if has_net {
		sync.mutex_lock(&net_mu)
		res.net_stats = net_dev.stats
		sync.mutex_unlock(&net_mu)
	}
	if has_balloon {
		sync.mutex_lock(&balloon_mu)
		res.balloon_stats = balloon_dev.stats
		sync.mutex_unlock(&balloon_mu)
	}
	for i in 0 ..< mount_count {
		if fs_devs[i] != nil {
			st := fs_devs[i].stats
			res.fs_stats.kicks += st.kicks
			res.fs_stats.requests += st.requests
			res.fs_stats.hiprio_ops += st.hiprio_ops
			res.fs_stats.bytes_read += st.bytes_read
			res.fs_stats.bytes_writ += st.bytes_writ
			res.fs_stats.errors += st.errors
			res.fs_stats.irqs += st.irqs
		}
	}
	if ctrl_tracker.has_exit_code {
		res.exit_code = ctrl_tracker.exit_code
		res.has_exit_code = true
	} else if guest_ctrl.has_exit_code {
		res.exit_code = int(guest_ctrl.exit_code)
		res.has_exit_code = true
	}

	t_exit := time.tick_now()
	res.stats.serial_bytes = serial_tracker.total_bytes
	res.timings.vcpu_to_exit = time.tick_diff(t_vcpu_start, t_exit)
	res.timings.has_first_serial = serial_tracker.has_first_serial
	if serial_tracker.has_first_serial {
		res.timings.vcpu_to_serial = time.tick_diff(t_vcpu_start, serial_tracker.first_serial)
	}
	res.timings.has_init_marker = serial_tracker.has_init_marker
	if serial_tracker.has_init_marker {
		res.timings.vcpu_to_init = time.tick_diff(t_vcpu_start, serial_tracker.init_marker_tick)
	}
	res.timings.total_wall = time.tick_diff(t_total_start, t_exit)
	return
}

@(private)
advance_pc :: proc(vcpu: hv.VCPU) {
	pc: u64
	_ = hv.hv_vcpu_get_reg(vcpu, .PC, &pc)
	_ = hv.hv_vcpu_set_reg(vcpu, .PC, pc + 4)
}
