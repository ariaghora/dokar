package hv

import "core:c"

foreign import hypervisor "system:Hypervisor.framework"
foreign import libsystem "system:System.framework"

// Match <arm64/hv/hv_kern_types.h>
Return :: enum u32 {
	Success             = 0,
	Error               = 0xfae94001,
	Busy                = 0xfae94002,
	Bad_Argument        = 0xfae94003,
	Illegal_Guest_State = 0xfae94004,
	No_Resources        = 0xfae94005,
	No_Device           = 0xfae94006,
	Denied              = 0xfae94007,
	Exists              = 0xfae94008,
	Unsupported         = 0xfae9400f,
}

IPA :: distinct u64
VCPU :: distinct u64
VM_Config :: distinct rawptr
VCPU_Config :: distinct rawptr
GIC_Config :: distinct rawptr
GIC_State :: distinct rawptr

Memory_Flags :: distinct u64
MEMORY_READ  :: Memory_Flags(1 << 0)
MEMORY_WRITE :: Memory_Flags(1 << 1)
MEMORY_EXEC  :: Memory_Flags(1 << 2)
MEMORY_RWX   :: MEMORY_READ | MEMORY_WRITE | MEMORY_EXEC

Allocate_Flags :: distinct u64
ALLOCATE_DEFAULT :: Allocate_Flags(0)

// Match <Hypervisor/hv_vcpu_types.h>
Exit_Reason :: enum u32 {
	Canceled         = 0,
	Exception        = 1,
	VTimer_Activated = 2,
	Unknown          = 3,
}

VCPU_Exit_Exception :: struct {
	syndrome:         u64,
	virtual_address:  u64,
	physical_address: IPA,
}

VCPU_Exit :: struct {
	reason:    Exit_Reason,
	exception: VCPU_Exit_Exception,
}

Reg :: enum u32 {
	X0   = 0,
	X1   = 1,
	X2   = 2,
	X3   = 3,
	X4   = 4,
	X5   = 5,
	X6   = 6,
	X7   = 7,
	X8   = 8,
	X9   = 9,
	X10  = 10,
	X11  = 11,
	X12  = 12,
	X13  = 13,
	X14  = 14,
	X15  = 15,
	X16  = 16,
	X17  = 17,
	X18  = 18,
	X19  = 19,
	X20  = 20,
	X21  = 21,
	X22  = 22,
	X23  = 23,
	X24  = 24,
	X25  = 25,
	X26  = 26,
	X27  = 27,
	X28  = 28,
	X29  = 29,
	FP   = 29,
	X30  = 30,
	LR   = 30,
	PC   = 31,
	FPCR = 32,
	FPSR = 33,
	CPSR = 34,
}

// Match <Hypervisor/hv_vcpu_types.h>: typedef __attribute__((ext_vector_type(16))) uint8_t hv_simd_fp_uchar16_t;
Simd_FP_UChar16 :: #simd[16]u8

Simd_FP_Reg :: enum u32 {
	Q0  = 0,
	Q1  = 1,
	Q2  = 2,
	Q3  = 3,
	Q4  = 4,
	Q5  = 5,
	Q6  = 6,
	Q7  = 7,
	Q8  = 8,
	Q9  = 9,
	Q10 = 10,
	Q11 = 11,
	Q12 = 12,
	Q13 = 13,
	Q14 = 14,
	Q15 = 15,
	Q16 = 16,
	Q17 = 17,
	Q18 = 18,
	Q19 = 19,
	Q20 = 20,
	Q21 = 21,
	Q22 = 22,
	Q23 = 23,
	Q24 = 24,
	Q25 = 25,
	Q26 = 26,
	Q27 = 27,
	Q28 = 28,
	Q29 = 29,
	Q30 = 30,
	Q31 = 31,
}

Sys_Reg :: enum u16 {
	DBGBVR0_EL1      = 0x8004,
	DBGBCR0_EL1      = 0x8005,
	DBGWVR0_EL1      = 0x8006,
	DBGWCR0_EL1      = 0x8007,
	MDCCINT_EL1      = 0x8010,
	MDSCR_EL1        = 0x8012,
	MIDR_EL1         = 0xc000,
	MPIDR_EL1        = 0xc005,
	ID_AA64PFR0_EL1  = 0xc020,
	ID_AA64PFR1_EL1  = 0xc021,
	ID_AA64DFR0_EL1  = 0xc028,
	ID_AA64DFR1_EL1  = 0xc029,
	ID_AA64ISAR0_EL1 = 0xc030,
	ID_AA64ISAR1_EL1 = 0xc031,
	ID_AA64MMFR0_EL1 = 0xc038,
	ID_AA64MMFR1_EL1 = 0xc039,
	ID_AA64MMFR2_EL1 = 0xc03a,
	SCTLR_EL1        = 0xc080,
	ACTLR_EL1        = 0xc081,
	CPACR_EL1        = 0xc082,
	TTBR0_EL1        = 0xc100,
	TTBR1_EL1        = 0xc101,
	TCR_EL1          = 0xc102,
	APIAKEYLO_EL1    = 0xc108,
	APIAKEYHI_EL1    = 0xc109,
	APIBKEYLO_EL1    = 0xc10a,
	APIBKEYHI_EL1    = 0xc10b,
	APDAKEYLO_EL1    = 0xc110,
	APDAKEYHI_EL1    = 0xc111,
	APDBKEYLO_EL1    = 0xc112,
	APDBKEYHI_EL1    = 0xc113,
	APGAKEYLO_EL1    = 0xc118,
	APGAKEYHI_EL1    = 0xc119,
	SPSR_EL1         = 0xc200,
	ELR_EL1          = 0xc201,
	SP_EL0           = 0xc208,
	AFSR0_EL1        = 0xc288,
	AFSR1_EL1        = 0xc289,
	ESR_EL1          = 0xc290,
	FAR_EL1          = 0xc300,
	PAR_EL1          = 0xc3a0,
	MAIR_EL1         = 0xc510,
	AMAIR_EL1        = 0xc518,
	VBAR_EL1         = 0xc600,
	CONTEXTIDR_EL1   = 0xc681,
	TPIDR_EL1        = 0xc684,
	CNTKCTL_EL1      = 0xc708,
	CSSELR_EL1       = 0xd000,
	TPIDR_EL0        = 0xde82,
	TPIDRRO_EL0      = 0xde83,
	CNTP_TVAL_EL0    = 0xdf10,
	CNTP_CTL_EL0     = 0xdf11,
	CNTP_CVAL_EL0    = 0xdf12,
	CNTV_CTL_EL0     = 0xdf19,
	CNTV_CVAL_EL0    = 0xdf1a,
	SP_EL1           = 0xe208,
}

Interrupt_Type :: enum u32 {
	IRQ = 0,
	FIQ = 1,
}

// Match <Hypervisor/hv_gic_types.h>
GIC_IntID :: enum u16 {
	Performance_Monitor = 23,
	Maintenance         = 25,
	EL2_Physical_Timer  = 26,
	EL1_Virtual_Timer   = 27,
	EL1_Physical_Timer  = 30,
}

// Match <Hypervisor/hv_gic_types.h> hv_gic_icc_reg_t.
GIC_ICC_Reg :: enum u16 {
	PMR_EL1     = 0xc230,
	BPR0_EL1    = 0xc643,
	AP0R0_EL1   = 0xc644,
	AP1R0_EL1   = 0xc648,
	RPR_EL1     = 0xc65b,
	BPR1_EL1    = 0xc663,
	CTLR_EL1    = 0xc664,
	SRE_EL1     = 0xc665,
	IGRPEN0_EL1 = 0xc666,
	IGRPEN1_EL1 = 0xc667,
	SRE_EL2     = 0xe64d,
}

@(default_calling_convention = "c")
foreign libsystem {
	os_release :: proc(object: rawptr) ---
}

@(default_calling_convention = "c")
foreign hypervisor {
	// VM lifecycle & memory (<Hypervisor/hv_vm.h>, <Hypervisor/hv_vm_config.h>, <Hypervisor/hv_vm_allocate.h>)
	hv_vm_get_max_vcpu_count :: proc(max_vcpu_count: ^u32) -> Return ---
	hv_vm_config_create :: proc() -> VM_Config ---
	hv_vm_config_get_max_ipa_size :: proc(ipa_bit_length: ^u32) -> Return ---
	hv_vm_config_get_default_ipa_size :: proc(ipa_bit_length: ^u32) -> Return ---
	hv_vm_config_set_ipa_size :: proc(config: VM_Config, ipa_bit_length: u32) -> Return ---
	hv_vm_create :: proc(config: VM_Config) -> Return ---
	hv_vm_destroy :: proc() -> Return ---
	hv_vm_allocate :: proc(uvap: ^rawptr, size: c.size_t, flags: Allocate_Flags) -> Return ---
	hv_vm_deallocate :: proc(uva: rawptr, size: c.size_t) -> Return ---
	hv_vm_map :: proc(addr: rawptr, ipa: IPA, size: c.size_t, flags: Memory_Flags) -> Return ---
	hv_vm_unmap :: proc(ipa: IPA, size: c.size_t) -> Return ---
	hv_vm_protect :: proc(ipa: IPA, size: c.size_t, flags: Memory_Flags) -> Return ---

	// vCPU lifecycle & execution (<Hypervisor/hv_vcpu.h>, <Hypervisor/hv_vcpu_config.h>)
	hv_vcpu_config_create :: proc() -> VCPU_Config ---
	hv_vcpu_create :: proc(vcpu: ^VCPU, exit: ^^VCPU_Exit, config: VCPU_Config) -> Return ---
	hv_vcpu_destroy :: proc(vcpu: VCPU) -> Return ---
	hv_vcpu_get_reg :: proc(vcpu: VCPU, reg: Reg, value: ^u64) -> Return ---
	hv_vcpu_set_reg :: proc(vcpu: VCPU, reg: Reg, value: u64) -> Return ---
	hv_vcpu_get_simd_fp_reg :: proc(vcpu: VCPU, reg: Simd_FP_Reg, value: ^Simd_FP_UChar16) -> Return ---
	hv_vcpu_set_simd_fp_reg :: proc(vcpu: VCPU, reg: Simd_FP_Reg, value: Simd_FP_UChar16) -> Return ---
	hv_vcpu_get_sys_reg :: proc(vcpu: VCPU, reg: Sys_Reg, value: ^u64) -> Return ---
	hv_vcpu_set_sys_reg :: proc(vcpu: VCPU, reg: Sys_Reg, value: u64) -> Return ---
	hv_vcpu_get_pending_interrupt :: proc(vcpu: VCPU, type: Interrupt_Type, pending: ^bool) -> Return ---
	hv_vcpu_set_pending_interrupt :: proc(vcpu: VCPU, type: Interrupt_Type, pending: bool) -> Return ---
	hv_vcpu_run :: proc(vcpu: VCPU) -> Return ---
	hv_vcpus_exit :: proc(vcpus: ^VCPU, vcpu_count: u32) -> Return ---
	hv_vcpu_get_exec_time :: proc(vcpu: VCPU, time: ^u64) -> Return ---
	hv_vcpu_get_vtimer_mask :: proc(vcpu: VCPU, vtimer_is_masked: ^bool) -> Return ---
	hv_vcpu_set_vtimer_mask :: proc(vcpu: VCPU, vtimer_is_masked: bool) -> Return ---
	hv_vcpu_get_vtimer_offset :: proc(vcpu: VCPU, vtimer_offset: ^u64) -> Return ---
	hv_vcpu_set_vtimer_offset :: proc(vcpu: VCPU, vtimer_offset: u64) -> Return ---

	// In-kernel GICv3 (<Hypervisor/hv_gic.h>, <Hypervisor/hv_gic_config.h>, <Hypervisor/hv_gic_parameters.h>)
	hv_gic_config_create :: proc() -> GIC_Config ---
	hv_gic_config_set_distributor_base :: proc(config: GIC_Config, distributor_base_address: IPA) -> Return ---
	hv_gic_config_set_redistributor_base :: proc(config: GIC_Config, redistributor_base_address: IPA) -> Return ---
	hv_gic_create :: proc(gic_config: GIC_Config) -> Return ---
	hv_gic_set_spi :: proc(intid: u32, level: bool) -> Return ---
	hv_gic_get_redistributor_base :: proc(vcpu: VCPU, redistributor_base_address: ^IPA) -> Return ---
	hv_gic_get_distributor_size :: proc(distributor_size: ^c.size_t) -> Return ---
	hv_gic_get_distributor_base_alignment :: proc(distributor_base_alignment: ^c.size_t) -> Return ---
	hv_gic_get_redistributor_region_size :: proc(redistributor_region_size: ^c.size_t) -> Return ---
	hv_gic_get_redistributor_size :: proc(redistributor_size: ^c.size_t) -> Return ---
	hv_gic_get_redistributor_base_alignment :: proc(redistributor_base_alignment: ^c.size_t) -> Return ---
	hv_gic_get_spi_interrupt_range :: proc(spi_intid_base: ^u32, spi_intid_count: ^u32) -> Return ---
	hv_gic_get_intid :: proc(interrupt: GIC_IntID, intid: ^u32) -> Return ---

	// GICv3 state save/restore & ICC CPU registers (<Hypervisor/hv_gic_state.h>, <Hypervisor/hv_gic.h>)
	hv_gic_state_create :: proc() -> GIC_State ---
	hv_gic_state_get_size :: proc(state: GIC_State, gic_state_size: ^c.size_t) -> Return ---
	hv_gic_state_get_data :: proc(state: GIC_State, gic_state_data: rawptr) -> Return ---
	hv_gic_set_state :: proc(gic_state_data: rawptr, gic_state_size: c.size_t) -> Return ---
	hv_gic_reset :: proc() -> Return ---
	hv_gic_get_icc_reg :: proc(vcpu: VCPU, reg: GIC_ICC_Reg, value: ^u64) -> Return ---
	hv_gic_set_icc_reg :: proc(vcpu: VCPU, reg: GIC_ICC_Reg, value: u64) -> Return ---
}

return_string :: proc(r: Return) -> string {
	switch r {
	case .Success:             return "HV_SUCCESS"
	case .Error:               return "HV_ERROR"
	case .Busy:                return "HV_BUSY"
	case .Bad_Argument:        return "HV_BAD_ARGUMENT"
	case .Illegal_Guest_State: return "HV_ILLEGAL_GUEST_STATE"
	case .No_Resources:        return "HV_NO_RESOURCES"
	case .No_Device:           return "HV_NO_DEVICE"
	case .Denied:              return "HV_DENIED"
	case .Exists:              return "HV_EXISTS"
	case .Unsupported:         return "HV_UNSUPPORTED"
	}
	return "HV_UNKNOWN"
}
