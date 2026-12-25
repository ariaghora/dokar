package snapshot

import "core:c"
import "core:simd"
import "../hv"

when ODIN_OS == .Darwin {
	foreign import libsystem_snap_time "system:System.framework"

	@(default_calling_convention = "c")
	foreign libsystem_snap_time {
		mach_absolute_time :: proc() -> u64 ---
	}
}

host_timer_counter :: proc() -> u64 {
	when ODIN_OS == .Darwin {
		return mach_absolute_time()
	} else {
		return 0
	}
}

// Core EL1/EL0 architectural registers required to freeze and resume an ARM64 Linux guest.
SNAPSHOT_CORE_SYS_REGS := [?]hv.Sys_Reg{
	.SCTLR_EL1,
	.TTBR0_EL1,
	.TTBR1_EL1,
	.TCR_EL1,
	.MAIR_EL1,
	.VBAR_EL1,
	.ELR_EL1,
	.SPSR_EL1,
	.SP_EL0,
	.SP_EL1,
	.TPIDR_EL0,
	.TPIDR_EL1,
	.TPIDRRO_EL0,
	.CPACR_EL1,
	.CONTEXTIDR_EL1,
	.CNTKCTL_EL1,
	.CNTV_CTL_EL0,
	.CNTV_CVAL_EL0,
	.MDSCR_EL1,
	.PAR_EL1,
	.ESR_EL1,
	.FAR_EL1,
	.AFSR0_EL1,
	.AFSR1_EL1,
	.AMAIR_EL1,
	.CSSELR_EL1,
	.MPIDR_EL1,
}

// Feature-dependent / optional system registers (PAC keys, physical timer, ACTLR, debug).
SNAPSHOT_OPTIONAL_SYS_REGS := [?]hv.Sys_Reg{
	.ACTLR_EL1,
	.MDCCINT_EL1,
	.APIAKEYLO_EL1,
	.APIAKEYHI_EL1,
	.APIBKEYLO_EL1,
	.APIBKEYHI_EL1,
	.APDAKEYLO_EL1,
	.APDAKEYHI_EL1,
	.APDBKEYLO_EL1,
	.APDBKEYHI_EL1,
	.APGAKEYLO_EL1,
	.APGAKEYHI_EL1,
	.CNTP_CTL_EL0,
	.CNTP_CVAL_EL0,
}

// Per-vCPU GICv3 ICC CPU interface registers (not included in hv_gic_state_get_data).
SNAPSHOT_ICC_REGS := [?]hv.GIC_ICC_Reg{
	.SRE_EL1,
	.CTLR_EL1,
	.PMR_EL1,
	.BPR0_EL1,
	.BPR1_EL1,
	.AP0R0_EL1,
	.AP1R0_EL1,
	.IGRPEN0_EL1,
	.IGRPEN1_EL1,
}

@(private)
is_core_sys_reg :: proc(id: u16) -> bool {
	for reg in SNAPSHOT_CORE_SYS_REGS {
		if u16(reg) == id {
			return true
		}
	}
	return false
}

is_allowed_sys_reg :: proc(id: u16) -> bool {
	if is_core_sys_reg(id) {
		return true
	}
	for reg in SNAPSHOT_OPTIONAL_SYS_REGS {
		if u16(reg) == id {
			return true
		}
	}
	return false
}

is_allowed_icc_reg :: proc(id: u16) -> bool {
	for reg in SNAPSHOT_ICC_REGS {
		if u16(reg) == id {
			return true
		}
	}
	return false
}

// Captures complete architectural state of one vCPU (must be called on owning thread).
// Zero heap allocations.
capture_vcpu_state :: proc(vcpu: hv.VCPU, out: ^VCPU_Snapshot, vcpu_idx: u32 = 0, online: bool = true) -> Snapshot_Error {
	if out == nil {
		return .Invalid_Argument
	}
	out^ = {}
	out.vcpu_idx = vcpu_idx
	out.online = 1 if online else 0

	for r in u32(0) ..< NUM_GP_REGS {
		val: u64
		if hv.hv_vcpu_get_reg(vcpu, hv.Reg(r), &val) != .Success {
			return .HV_Error
		}
		out.gp_regs[r] = val
	}

	for q in u32(0) ..< NUM_SIMD_REGS {
		val: hv.Simd_FP_UChar16
		if hv.hv_vcpu_get_simd_fp_reg(vcpu, hv.Simd_FP_Reg(q), &val) != .Success {
			return .HV_Error
		}
		out.simd_regs[q] = simd.to_array(val)
	}

	scount := u32(0)
	for reg in SNAPSHOT_CORE_SYS_REGS {
		val: u64
		if hv.hv_vcpu_get_sys_reg(vcpu, reg, &val) != .Success {
			return .HV_Error
		}
		if scount < MAX_SYS_REGS {
			out.sys_regs[scount] = Sys_Reg_Entry{id = u16(reg), value = val}
			scount += 1
		}
	}
	for reg in SNAPSHOT_OPTIONAL_SYS_REGS {
		val: u64
		if hv.hv_vcpu_get_sys_reg(vcpu, reg, &val) == .Success && scount < MAX_SYS_REGS {
			out.sys_regs[scount] = Sys_Reg_Entry{id = u16(reg), value = val}
			scount += 1
		}
	}
	out.sys_reg_count = scount

	icount := u32(0)
	for reg in SNAPSHOT_ICC_REGS {
		val: u64
		if hv.hv_gic_get_icc_reg(vcpu, reg, &val) == .Success && icount < MAX_ICC_REGS {
			out.icc_regs[icount] = Sys_Reg_Entry{id = u16(reg), value = val}
			icount += 1
		}
	}
	out.icc_reg_count = icount

	if hv.hv_vcpu_get_vtimer_offset(vcpu, &out.vtimer_offset) != .Success {
		return .HV_Error
	}
	vtimer_masked: bool
	if hv.hv_vcpu_get_vtimer_mask(vcpu, &vtimer_masked) != .Success {
		return .HV_Error
	}
	out.vtimer_masked = 1 if vtimer_masked else 0

	pirq: bool
	if hv.hv_vcpu_get_pending_interrupt(vcpu, .IRQ, &pirq) == .Success {
		out.pending_irq = 1 if pirq else 0
	}
	pfiq: bool
	if hv.hv_vcpu_get_pending_interrupt(vcpu, .FIQ, &pfiq) == .Success {
		out.pending_fiq = 1 if pfiq else 0
	}

	return .None
}

// Restores complete architectural state of one vCPU (must be called on owning thread).
// Zero heap allocations.
restore_vcpu_state :: proc(vcpu: hv.VCPU, snap: ^VCPU_Snapshot, vtimer_delta: u64 = 0) -> Snapshot_Error {
	if snap == nil || snap.sys_reg_count > MAX_SYS_REGS || snap.icc_reg_count > MAX_ICC_REGS {
		return .Invalid_Argument
	}
	// Strictly allowlist system and ICC register IDs before writing any register.
	for i in u32(0) ..< snap.sys_reg_count {
		if !is_allowed_sys_reg(snap.sys_regs[i].id) {
			return .Corrupt_Header
		}
	}
	for i in u32(0) ..< snap.icc_reg_count {
		if !is_allowed_icc_reg(snap.icc_regs[i].id) {
			return .Corrupt_Header
		}
	}

	for i in u32(0) ..< snap.sys_reg_count {
		entry := snap.sys_regs[i]
		reg := hv.Sys_Reg(entry.id)
		ret := hv.hv_vcpu_set_sys_reg(vcpu, reg, entry.value)
		if ret != .Success {
			if reg == .MPIDR_EL1 {
				cur: u64
				if hv.hv_vcpu_get_sys_reg(vcpu, .MPIDR_EL1, &cur) == .Success && cur == entry.value {
					continue
				}
			}
			if is_core_sys_reg(entry.id) {
				return .HV_Error
			}
		}
	}

	for r in u32(0) ..< NUM_GP_REGS {
		if hv.hv_vcpu_set_reg(vcpu, hv.Reg(r), snap.gp_regs[r]) != .Success {
			return .HV_Error
		}
	}

	for q in u32(0) ..< NUM_SIMD_REGS {
		vec := simd.from_array(snap.simd_regs[q])
		if hv.hv_vcpu_set_simd_fp_reg(vcpu, hv.Simd_FP_Reg(q), vec) != .Success {
			return .HV_Error
		}
	}

	for i in u32(0) ..< snap.icc_reg_count {
		entry := snap.icc_regs[i]
		reg := hv.GIC_ICC_Reg(entry.id)
		ret := hv.hv_gic_set_icc_reg(vcpu, reg, entry.value)
		if ret != .Success {
			cur: u64
			if hv.hv_gic_get_icc_reg(vcpu, reg, &cur) == .Success && cur == entry.value {
				continue
			}
			return .HV_Error
		}
	}

	if hv.hv_vcpu_set_vtimer_offset(vcpu, snap.vtimer_offset + vtimer_delta) != .Success {
		return .HV_Error
	}
	if hv.hv_vcpu_set_vtimer_mask(vcpu, snap.vtimer_masked != 0) != .Success {
		return .HV_Error
	}

	if snap.pending_irq != 0 {
		ret := hv.hv_vcpu_set_pending_interrupt(vcpu, .IRQ, true)
		if ret != .Success && ret != .Unsupported {
			return .HV_Error
		}
	}
	if snap.pending_fiq != 0 {
		ret := hv.hv_vcpu_set_pending_interrupt(vcpu, .FIQ, true)
		if ret != .Success && ret != .Unsupported {
			return .HV_Error
		}
	}

	return .None
}

// Captures the serialized in-kernel GICv3 distributor/redistributor state blob.
// The VM must be in a stopped state when called.
capture_gic_state :: proc(allocator := context.allocator) -> (data: []u8, err: Snapshot_Error) {
	state := hv.hv_gic_state_create()
	if state == nil {
		return nil, .GIC_Unavailable
	}
	defer hv.os_release(rawptr(state))

	sz: c.size_t
	if hv.hv_gic_state_get_size(state, &sz) != .Success || sz == 0 || sz > MAX_GIC_STATE_SIZE {
		return nil, .HV_Error
	}

	buf := make([]u8, int(sz), allocator)
	if hv.hv_gic_state_get_data(state, raw_data(buf)) != .Success {
		delete(buf, allocator)
		return nil, .HV_Error
	}
	return buf, .None
}

// Restores a serialized GICv3 state blob after hv_gic_create() and vCPU creation,
// before any vCPU is run.
restore_gic_state :: proc(data: []u8) -> Snapshot_Error {
	if len(data) == 0 {
		return .Invalid_Argument
	}
	if hv.hv_gic_set_state(raw_data(data), c.size_t(len(data))) != .Success {
		return .HV_Error
	}
	return .None
}
