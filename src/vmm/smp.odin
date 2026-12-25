package vmm

import "core:fmt"
import "core:sync"
import "core:thread"

import "../device"
import "../hv"
import "../snapshot"
import "../virtio"

MAX_VCPUS           :: 16
MPIDR_AFFINITY_MASK :: u64(0x0000_00FF_00FF_FFFF)

PSCI_AFFINITY_ON  :: u64(0)
PSCI_AFFINITY_OFF :: u64(1)

VCPU_Run_State :: enum u32 {
	Off      = 0,
	Starting = 1,
	On       = 2,
	Stopped  = 3,
}

VCPU_Reset_SysRegs :: struct {
	sctlr_el1: u64,
	cpacr_el1: u64,
}

// Cache-line-isolated per-vCPU state (#align(64)) so concurrent Apple Silicon
// vCPU threads never false-share exit counters, handles, or sync primitives.
VCPU_State :: struct #align(64) {
	vcpu_idx:    u32,
	state:       VCPU_Run_State,
	vcpu:        hv.VCPU,
	exit_info:   ^hv.VCPU_Exit,
	has_handle:  bool,
	init_ok:     bool,
	mpidr_el1:   u64,
	mpidr_aff:   u64,
	rdist_base:  hv.IPA,
	entry_pc:    u64,
	context_id:  u64,
	reset_regs:  VCPU_Reset_SysRegs,
	stats:       Exit_Stats,
	ctrl_mu:     sync.Mutex,
	ctrl_cond:   sync.Cond,
	th:          ^thread.Thread,
	rt:          ^VM_Runtime,
}

SMP_State :: struct {
	vcpu_count:    u32,
	vtimer_offset: u64,
	shutdown:      bool,
	joined:        bool,
	stop_mu:       sync.Mutex,
	stop_reason:   Stop_Reason,
	err_buf:       [256]u8,
	err_len:       int,
	ready_mu:      sync.Mutex,
	ready_cond:    sync.Cond,
	ready_count:   u32,
	vcpus:         [MAX_VCPUS]VCPU_State,

	// Pause-for-snapshot barrier (primary pauses all secondaries & captures each on its owning thread).
	pause_requested: bool,
	pause_mu:        sync.Mutex,
	pause_cond:      sync.Cond,
	paused_count:    u32,
	pause_meta:      ^snapshot.Snapshot_Meta,
	pause_err:       snapshot.Snapshot_Error,

	// Restore barrier (secondaries create hv_vcpu, wait for primary GIC restore, restore own vCPU, then release).
	restore_mode:         bool,
	restore_meta:         ^snapshot.Snapshot_Meta,
	restore_vtimer_delta: u64,
	restore_mu:           sync.Mutex,
	restore_cond:         sync.Cond,
	restore_phase:        u32,
	restored_count:       u32,
	restore_failed:       bool,
}

VM_Runtime :: struct {
	smp:            SMP_State,
	multi_vcpu:     bool,
	run_mode:       bool,

	mmio_bus:       ^device.MMIO_Bus,
	guest_mem:      virtio.Guest_Mem,

	uarts:          ^[3]device.PL011,
	uart_mu:        ^sync.Mutex,
	serial_tracker: ^Serial_Tracker,
	ctrl_tracker:   ^Ctrl_Tracker,

	guest_ctrl:     ^device.Guest_Control,
	ctrl_mu:        sync.Mutex,

	has_blk:        bool,
	blk_dev:        ^virtio.Blk_Device,
	blk_mu:         sync.Mutex,

	extra_blk_count: int,
	extra_blk_devs:  ^[MAX_EXTRA_BLK_DISKS]virtio.Blk_Device,
	extra_blk_mus:   [MAX_EXTRA_BLK_DISKS]sync.Mutex,

	has_net:        bool,
	net_dev:        ^virtio.Net_Device,
	net_mu:         ^sync.Mutex,
	net_pump:       ^Net_Pump,

	has_balloon:         bool,
	balloon_dev:         ^virtio.Balloon_Device,
	balloon_mu:          ^sync.Mutex,
	balloon_reclaim_ctx: ^Balloon_HV_Reclaim_Ctx,

	mount_count:    int,
	fs_devs:        ^[MAX_BIND_MOUNTS]^virtio.FS_Device,

	wake_requested: ^bool,

	// Snapshot runtime state
	ram_slice:          []u8,
	rootfs_path:        string,
	blk_read_only:      bool,
	blk_use_overlay:    bool,
	gic_dist_base:      u64,
	gic_rdist_base:     u64,
	dtb_gpa:            u64,
	has_uart2:          bool,

	snap_on_ready:      bool,
	snap_idle_mode:     bool,
	snap_ready_pending: bool,
	snap_dir:           string,
	snap_name:          string,
	snap_info:          snapshot.Snapshot_Info,
	snap_nonzero_pages: u64,
	snap_disk_bytes:    u64,

	live_snap_mu:       sync.Mutex,
	live_snap_cond:     sync.Cond,
	live_snap_pending:  bool,
	live_snap_done:     bool,
	live_snap_req:      Snapshot_IPC_Request,
	live_snap_res:      Snapshot_IPC_Result,
}

smp_init :: proc(s: ^SMP_State, vcpu_count: u32) {
	s^ = {}
	cnt := vcpu_count
	if cnt == 0 {
		cnt = 1
	}
	if cnt > MAX_VCPUS {
		cnt = MAX_VCPUS
	}
	s.vcpu_count = cnt
	for i in u32(0) ..< cnt {
		s.vcpus[i].vcpu_idx = i
		s.vcpus[i].mpidr_aff = u64(i)
		s.vcpus[i].mpidr_el1 = 0x8000_0000 | u64(i)
		s.vcpus[i].state = .On if i == 0 else .Off
	}
}

@(private)
smp_find_by_mpidr :: proc(smp: ^SMP_State, target_aff: u64) -> (idx: u32, ok: bool) {
	for i in u32(0) ..< smp.vcpu_count {
		if smp.vcpus[i].mpidr_aff == target_aff {
			return i, true
		}
	}
	return 0, false
}

handle_psci_smp :: proc(
	smp: ^SMP_State,
	caller_idx: u32,
	func_id: u32,
	x1, x2, x3: u64,
) -> (ret: u64, stop: Stop_Reason) {
	switch func_id {
	case SMCCC_VERSION:
		return 0x0001_0001, .None // SMCCC v1.1
	case SMCCC_ARCH_FEATURES:
		if u32(x1) == SMCCC_VERSION {
			return PSCI_SUCCESS, .None
		}
		return PSCI_NOT_SUPPORTED, .None
	case PSCI_VERSION:
		return 0x0001_0000, .None // PSCI v1.0
	case PSCI_FEATURES:
		switch u32(x1) {
		case PSCI_VERSION,
		     PSCI_FEATURES,
		     PSCI_CPU_SUSPEND_32,
		     PSCI_CPU_SUSPEND_64,
		     PSCI_CPU_OFF,
		     PSCI_CPU_ON_32,
		     PSCI_CPU_ON_64,
		     PSCI_AFFINITY_INFO32,
		     PSCI_AFFINITY_INFO64,
		     PSCI_MIGRATE_INFO,
		     PSCI_SYSTEM_OFF,
		     PSCI_SYSTEM_RESET,
		     PSCI_SYSTEM_RESET2_32,
		     PSCI_SYSTEM_RESET2_64:
			return PSCI_SUCCESS, .None
		}
		return PSCI_NOT_SUPPORTED, .None
	case PSCI_MIGRATE_INFO:
		return 2, .None // Trusted OS not present
	case PSCI_AFFINITY_INFO32, PSCI_AFFINITY_INFO64:
		target := (x1 & 0xFFFF_FFFF) if func_id == PSCI_AFFINITY_INFO32 else x1
		if (target & ~MPIDR_AFFINITY_MASK) != 0 {
			return PSCI_INVALID_PARAMETERS, .None
		}
		idx, found := smp_find_by_mpidr(smp, target)
		if !found {
			return PSCI_INVALID_PARAMETERS, .None
		}
		st := sync.atomic_load(&smp.vcpus[idx].state)
		if st == .On || st == .Starting {
			return PSCI_AFFINITY_ON, .None
		}
		return PSCI_AFFINITY_OFF, .None
	case PSCI_CPU_ON_32, PSCI_CPU_ON_64:
		target := (x1 & 0xFFFF_FFFF) if func_id == PSCI_CPU_ON_32 else x1
		entry_pc := (x2 & 0xFFFF_FFFF) if func_id == PSCI_CPU_ON_32 else x2
		ctx_id := (x3 & 0xFFFF_FFFF) if func_id == PSCI_CPU_ON_32 else x3
		if (target & ~MPIDR_AFFINITY_MASK) != 0 {
			return PSCI_INVALID_PARAMETERS, .None
		}
		idx, found := smp_find_by_mpidr(smp, target)
		if !found {
			return PSCI_INVALID_PARAMETERS, .None
		}
		v := &smp.vcpus[idx]
		sync.mutex_lock(&v.ctrl_mu)
		cur := sync.atomic_load(&v.state)
		if cur == .On || cur == .Starting {
			sync.mutex_unlock(&v.ctrl_mu)
			return PSCI_ALREADY_ON, .None
		}
		if cur == .Stopped {
			sync.mutex_unlock(&v.ctrl_mu)
			return PSCI_INVALID_PARAMETERS, .None
		}
		v.entry_pc = entry_pc
		v.context_id = ctx_id
		sync.atomic_store(&v.state, .Starting)
		sync.cond_signal(&v.ctrl_cond)
		sync.mutex_unlock(&v.ctrl_mu)
		return PSCI_SUCCESS, .None
	case PSCI_CPU_OFF:
		if caller_idx < smp.vcpu_count {
			v := &smp.vcpus[caller_idx]
			sync.mutex_lock(&v.ctrl_mu)
			sync.atomic_store(&v.state, .Off)
			sync.mutex_unlock(&v.ctrl_mu)
		}
		return PSCI_SUCCESS, .CPU_Off
	case PSCI_SYSTEM_OFF:
		return PSCI_SUCCESS, .System_Off
	case PSCI_SYSTEM_RESET, PSCI_SYSTEM_RESET2_32, PSCI_SYSTEM_RESET2_64:
		return PSCI_SUCCESS, .System_Reset
	case PSCI_CPU_SUSPEND_32, PSCI_CPU_SUSPEND_64:
		return PSCI_SUCCESS, .None
	}
	return PSCI_NOT_SUPPORTED, .None
}

@(private)
smp_record_stop :: proc(smp: ^SMP_State, reason: Stop_Reason, err_msg: string) {
	sync.mutex_lock(&smp.stop_mu)
	if smp.stop_reason == .None && reason != .None {
		smp.stop_reason = reason
		if len(err_msg) > 0 {
			n := min(len(err_msg), len(smp.err_buf))
			copy(smp.err_buf[:n], transmute([]u8)err_msg[:n])
			smp.err_len = n
		}
	}
	sync.mutex_unlock(&smp.stop_mu)
}

@(private)
smp_request_shutdown :: proc(rt: ^VM_Runtime, caller_idx: u32, reason: Stop_Reason, err_msg: string) {
	smp := &rt.smp
	smp_record_stop(smp, reason, err_msg)
	sync.atomic_store(&smp.shutdown, true)

	for i in u32(0) ..< smp.vcpu_count {
		if i == caller_idx {
			continue
		}
		v := &smp.vcpus[i]
		sync.mutex_lock(&v.ctrl_mu)
		if v.has_handle {
			h := v.vcpu
			_ = hv.hv_vcpus_exit(&h, 1)
		}
		sync.cond_signal(&v.ctrl_cond)
		sync.mutex_unlock(&v.ctrl_mu)
	}

	sync.mutex_lock(&smp.pause_mu)
	sync.cond_broadcast(&smp.pause_cond)
	sync.mutex_unlock(&smp.pause_mu)

	sync.mutex_lock(&smp.restore_mu)
	sync.cond_broadcast(&smp.restore_cond)
	sync.mutex_unlock(&smp.restore_mu)

	sync.mutex_lock(&rt.live_snap_mu)
	sync.cond_broadcast(&rt.live_snap_cond)
	sync.mutex_unlock(&rt.live_snap_mu)
}

@(private)
smp_configure_mpidr :: proc(vcpu: hv.VCPU, vcpu_idx: u32) -> (mpidr_el1: u64, mpidr_aff: u64, rdist_base: hv.IPA, r: hv.Return) {
	mpidr: u64 = 0x8000_0000
	if gr := hv.hv_vcpu_get_sys_reg(vcpu, .MPIDR_EL1, &mpidr); gr == .Success {
		mpidr &= ~MPIDR_AFFINITY_MASK
	}
	mpidr |= u64(vcpu_idx)
	if sr := hv.hv_vcpu_set_sys_reg(vcpu, .MPIDR_EL1, mpidr); sr != .Success {
		return 0, 0, 0, sr
	}
	actual := mpidr
	_ = hv.hv_vcpu_get_sys_reg(vcpu, .MPIDR_EL1, &actual)
	if rr := hv.hv_gic_get_redistributor_base(vcpu, &rdist_base); rr != .Success {
		return actual, actual & MPIDR_AFFINITY_MASK, 0, rr
	}
	return actual, actual & MPIDR_AFFINITY_MASK, rdist_base, .Success
}

@(private)
smp_reset_secondary_vcpu_state :: proc(v: ^VCPU_State, entry_pc: u64, ctx_id: u64, vtimer_offset: u64) {
	vcpu := v.vcpu
	_ = hv.hv_vcpu_set_reg(vcpu, .CPSR, ARM64_CPSR_EL1H_DAIF)
	_ = hv.hv_vcpu_set_reg(vcpu, .PC, entry_pc)
	_ = hv.hv_vcpu_set_reg(vcpu, .X0, ctx_id)
	for r in u32(1) ..= u32(30) {
		_ = hv.hv_vcpu_set_reg(vcpu, hv.Reg(r), 0)
	}
	_ = hv.hv_vcpu_set_reg(vcpu, .FPCR, 0)
	_ = hv.hv_vcpu_set_reg(vcpu, .FPSR, 0)

	// Clear MMU (M=0), caches (C=2, I=12), endianness (E0E=24, EE=25) while keeping RES1 bits.
	sctlr := v.reset_regs.sctlr_el1 & ~u64((1 << 0) | (1 << 2) | (1 << 12) | (1 << 24) | (1 << 25))
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .SCTLR_EL1, sctlr)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .CPACR_EL1, v.reset_regs.cpacr_el1)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .TTBR0_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .TTBR1_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .TCR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .MAIR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .VBAR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .TPIDR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .TPIDR_EL0, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .TPIDRRO_EL0, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .ELR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .SPSR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .ESR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .FAR_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .SP_EL0, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .SP_EL1, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .CNTV_CTL_EL0, 0)
	_ = hv.hv_vcpu_set_sys_reg(vcpu, .CNTP_CTL_EL0, 0)
	_ = hv.hv_vcpu_set_vtimer_offset(vcpu, vtimer_offset)
	_ = hv.hv_vcpu_set_vtimer_mask(vcpu, false)
}

@(private)
smp_secondary_thread_proc :: proc(t: ^thread.Thread) {
	v := (^VCPU_State)(t.data)
	rt := v.rt
	smp := &rt.smp

	vcpu_cfg := hv.hv_vcpu_config_create()
	defer if vcpu_cfg != nil { hv.os_release(rawptr(vcpu_cfg)) }

	vcpu: hv.VCPU
	exit_info: ^hv.VCPU_Exit
	if r := hv.hv_vcpu_create(&vcpu, &exit_info, vcpu_cfg); r != .Success {
		err_tmp: [128]u8
		smp_record_stop(smp, .Error, fmt.bprintf(err_tmp[:], "secondary vCPU %d hv_vcpu_create failed: %s", v.vcpu_idx, hv.return_string(r)))
		sync.mutex_lock(&smp.ready_mu)
		smp.ready_count += 1
		sync.cond_signal(&smp.ready_cond)
		sync.mutex_unlock(&smp.ready_mu)
		return
	}

	// Guarantee vCPU is destroyed on its owning thread before returning.
	defer {
		sync.mutex_lock(&v.ctrl_mu)
		v.has_handle = false
		sync.atomic_store(&v.state, .Stopped)
		sync.mutex_unlock(&v.ctrl_mu)
		_ = hv.hv_vcpu_destroy(vcpu)
	}

	mpidr_el1, mpidr_aff, rdist_base, mr := smp_configure_mpidr(vcpu, v.vcpu_idx)
	if mr != .Success {
		err_tmp: [128]u8
		smp_record_stop(smp, .Error, fmt.bprintf(err_tmp[:], "secondary vCPU %d MPIDR/GIC setup failed: %s", v.vcpu_idx, hv.return_string(mr)))
		sync.mutex_lock(&smp.ready_mu)
		smp.ready_count += 1
		sync.cond_signal(&smp.ready_cond)
		sync.mutex_unlock(&smp.ready_mu)
		return
	}

	_ = hv.hv_vcpu_set_vtimer_offset(vcpu, smp.vtimer_offset)
	_ = hv.hv_vcpu_get_sys_reg(vcpu, .SCTLR_EL1, &v.reset_regs.sctlr_el1)
	_ = hv.hv_vcpu_get_sys_reg(vcpu, .CPACR_EL1, &v.reset_regs.cpacr_el1)

	sync.mutex_lock(&v.ctrl_mu)
	v.vcpu = vcpu
	v.exit_info = exit_info
	v.mpidr_el1 = mpidr_el1
	v.mpidr_aff = mpidr_aff
	v.rdist_base = rdist_base
	v.has_handle = true
	v.init_ok = true
	sync.mutex_unlock(&v.ctrl_mu)

	sync.mutex_lock(&smp.ready_mu)
	smp.ready_count += 1
	sync.cond_signal(&smp.ready_cond)
	sync.mutex_unlock(&smp.ready_mu)

	if smp.restore_mode {
		sync.mutex_lock(&smp.restore_mu)
		for !sync.atomic_load(&smp.shutdown) && smp.restore_phase < 1 {
			sync.cond_wait(&smp.restore_cond, &smp.restore_mu)
		}
		if sync.atomic_load(&smp.shutdown) {
			sync.mutex_unlock(&smp.restore_mu)
			return
		}
		meta := smp.restore_meta
		vtimer_delta := smp.restore_vtimer_delta
		sync.mutex_unlock(&smp.restore_mu)

		snap_v := &meta.vcpus[v.vcpu_idx]
		restore_ok := true
		if snap_v.online != 0 {
			if err := snapshot.restore_vcpu_state(vcpu, snap_v, vtimer_delta); err != .None {
				err_tmp: [128]u8
				smp_record_stop(smp, .Error, fmt.bprintf(err_tmp[:], "secondary vCPU %d snapshot restore failed: %v", v.vcpu_idx, err))
				restore_ok = false
			} else {
				sync.atomic_store(&v.state, .On)
			}
		} else {
			_ = hv.hv_vcpu_set_vtimer_offset(vcpu, meta.vcpus[0].vtimer_offset + vtimer_delta)
			sync.atomic_store(&v.state, .Off)
		}

		sync.mutex_lock(&smp.restore_mu)
		if !restore_ok {
			smp.restore_failed = true
		}
		smp.restored_count += 1
		sync.cond_broadcast(&smp.restore_cond)
		for !sync.atomic_load(&smp.shutdown) && smp.restore_phase < 2 {
			sync.cond_wait(&smp.restore_cond, &smp.restore_mu)
		}
		sync.mutex_unlock(&smp.restore_mu)

		if !restore_ok || sync.atomic_load(&smp.shutdown) {
			return
		}

		if sync.atomic_load(&v.state) == .On {
			stop := run_vcpu_loop(rt, v)
			if stop != .CPU_Off || sync.atomic_load(&smp.shutdown) {
				return
			}
		}
	}

	// Park until PSCI_CPU_ON transitions state to .Starting, or VM shuts down.
	for {
		sync.mutex_lock(&v.ctrl_mu)
		for !sync.atomic_load(&smp.shutdown) &&
		    !sync.atomic_load(&smp.pause_requested) &&
		    sync.atomic_load(&v.state) != .Starting {
			sync.cond_wait(&v.ctrl_cond, &v.ctrl_mu)
		}
		if sync.atomic_load(&smp.pause_requested) && !sync.atomic_load(&smp.shutdown) {
			sync.mutex_unlock(&v.ctrl_mu)
			smp_secondary_park_for_pause(rt, v, false)
			continue
		}
		if sync.atomic_load(&smp.shutdown) {
			sync.mutex_unlock(&v.ctrl_mu)
			return
		}
		entry_pc := v.entry_pc
		ctx_id := v.context_id
		sync.atomic_store(&v.state, .On)
		sync.mutex_unlock(&v.ctrl_mu)

		smp_reset_secondary_vcpu_state(v, entry_pc, ctx_id, smp.vtimer_offset)

		stop := run_vcpu_loop(rt, v)
		if stop == .CPU_Off && !sync.atomic_load(&smp.shutdown) {
			continue
		}
		return
	}
}

@(private)
smp_spawn_secondaries :: proc(rt: ^VM_Runtime) -> bool {
	smp := &rt.smp
	if smp.vcpu_count <= 1 {
		return true
	}

	expected := smp.vcpu_count - 1
	for i in u32(1) ..< smp.vcpu_count {
		v := &smp.vcpus[i]
		v.rt = rt
		th := thread.create(smp_secondary_thread_proc)
		if th == nil {
			smp_record_stop(smp, .Error, "failed to create secondary vCPU thread")
			smp_shutdown_and_join(rt)
			return false
		}
		th.data = v
		v.th = th
		thread.start(th)
	}

	sync.mutex_lock(&smp.ready_mu)
	for smp.ready_count < expected {
		sync.cond_wait(&smp.ready_cond, &smp.ready_mu)
	}
	sync.mutex_unlock(&smp.ready_mu)

	for i in u32(1) ..< smp.vcpu_count {
		if !smp.vcpus[i].init_ok {
			smp_shutdown_and_join(rt)
			return false
		}
	}
	return true
}

@(private)
smp_shutdown_and_join :: proc(rt: ^VM_Runtime) {
	smp := &rt.smp
	if smp.joined {
		return
	}
	smp.joined = true
	smp_request_shutdown(rt, 0, .None, "")

	for i in u32(1) ..< smp.vcpu_count {
		if smp.vcpus[i].th != nil {
			thread.join(smp.vcpus[i].th)
			thread.destroy(smp.vcpus[i].th)
			smp.vcpus[i].th = nil
		}
	}
}

@(private)
smp_aggregate_stats :: proc(smp: ^SMP_State) -> Exit_Stats {
	total: Exit_Stats
	for i in u32(0) ..< smp.vcpu_count {
		st := smp.vcpus[i].stats
		total.mmio_reads += st.mmio_reads
		total.mmio_writes += st.mmio_writes
		total.hvc_calls += st.hvc_calls
		total.smc_calls += st.smc_calls
		total.sysreg_traps += st.sysreg_traps
		total.wfi_traps += st.wfi_traps
		total.vtimer_exits += st.vtimer_exits
		total.serial_bytes += st.serial_bytes
	}
	return total
}

@(private)
smp_secondary_park_for_pause :: proc(rt: ^VM_Runtime, v: ^VCPU_State, is_online: bool) {
	smp := &rt.smp
	cerr := snapshot.Snapshot_Error.None
	if smp.pause_meta != nil {
		cerr = snapshot.capture_vcpu_state(v.vcpu, &smp.pause_meta.vcpus[v.vcpu_idx], v.vcpu_idx, is_online)
	}
	sync.mutex_lock(&smp.pause_mu)
	if cerr != .None && smp.pause_err == .None {
		smp.pause_err = cerr
	}
	smp.paused_count += 1
	sync.cond_broadcast(&smp.pause_cond)
	for sync.atomic_load(&smp.pause_requested) && !sync.atomic_load(&smp.shutdown) {
		sync.cond_wait(&smp.pause_cond, &smp.pause_mu)
	}
	sync.mutex_unlock(&smp.pause_mu)
}

@(private)
smp_pause_and_capture_secondaries :: proc(rt: ^VM_Runtime, meta: ^snapshot.Snapshot_Meta) -> snapshot.Snapshot_Error {
	smp := &rt.smp
	if smp.vcpu_count <= 1 {
		return .None
	}

	sync.mutex_lock(&smp.pause_mu)
	smp.paused_count = 0
	smp.pause_meta = meta
	smp.pause_err = .None
	sync.atomic_store(&smp.pause_requested, true)
	sync.mutex_unlock(&smp.pause_mu)

	for i in u32(1) ..< smp.vcpu_count {
		v := &smp.vcpus[i]
		sync.mutex_lock(&v.ctrl_mu)
		if v.has_handle {
			h := v.vcpu
			_ = hv.hv_vcpus_exit(&h, 1)
		}
		sync.cond_signal(&v.ctrl_cond)
		sync.mutex_unlock(&v.ctrl_mu)
	}

	expected := smp.vcpu_count - 1
	sync.mutex_lock(&smp.pause_mu)
	for smp.paused_count < expected && !sync.atomic_load(&smp.shutdown) {
		sync.cond_wait(&smp.pause_cond, &smp.pause_mu)
	}
	err := smp.pause_err
	sync.mutex_unlock(&smp.pause_mu)
	return err
}

@(private)
smp_resume_secondaries :: proc(rt: ^VM_Runtime) {
	smp := &rt.smp
	if smp.vcpu_count <= 1 {
		return
	}
	sync.mutex_lock(&smp.pause_mu)
	sync.atomic_store(&smp.pause_requested, false)
	smp.pause_meta = nil
	sync.cond_broadcast(&smp.pause_cond)
	sync.mutex_unlock(&smp.pause_mu)
}

@(private)
smp_spawn_secondaries_for_restore :: proc(rt: ^VM_Runtime, meta: ^snapshot.Snapshot_Meta, vtimer_delta: u64) -> bool {
	smp := &rt.smp
	smp.restore_mode = true
	smp.restore_meta = meta
	smp.restore_vtimer_delta = vtimer_delta
	smp.restore_phase = 0
	smp.restored_count = 0
	smp.restore_failed = false
	return smp_spawn_secondaries(rt)
}

@(private)
smp_restore_secondaries_regs :: proc(rt: ^VM_Runtime) -> bool {
	smp := &rt.smp
	if smp.vcpu_count <= 1 {
		return true
	}
	expected := smp.vcpu_count - 1
	sync.mutex_lock(&smp.restore_mu)
	smp.restore_phase = 1
	sync.cond_broadcast(&smp.restore_cond)
	for smp.restored_count < expected && !sync.atomic_load(&smp.shutdown) {
		sync.cond_wait(&smp.restore_cond, &smp.restore_mu)
	}
	ok := !smp.restore_failed
	sync.mutex_unlock(&smp.restore_mu)
	return ok
}

@(private)
smp_release_restored_secondaries :: proc(rt: ^VM_Runtime) {
	smp := &rt.smp
	if smp.vcpu_count <= 1 {
		return
	}
	sync.mutex_lock(&smp.restore_mu)
	smp.restore_phase = 2
	sync.cond_broadcast(&smp.restore_cond)
	sync.mutex_unlock(&smp.restore_mu)
}
