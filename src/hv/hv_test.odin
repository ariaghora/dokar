package hv

import "core:testing"

@(test)
test_hv_abi_layout :: proc(t: ^testing.T) {
	// Verify C ABI struct sizes and offsets match Apple SDK <Hypervisor/hv_vcpu_types.h>.
	testing.expect_value(t, size_of(Return), 4)
	testing.expect_value(t, size_of(Exit_Reason), 4)
	testing.expect_value(t, size_of(VCPU_Exit_Exception), 24)
	testing.expect_value(t, size_of(VCPU_Exit), 32)
	testing.expect_value(t, offset_of(VCPU_Exit, reason), 0)
	testing.expect_value(t, offset_of(VCPU_Exit, exception), 8)
	testing.expect_value(t, size_of(Reg), 4)
	testing.expect_value(t, size_of(Sys_Reg), 2)
	testing.expect_value(t, size_of(GIC_IntID), 2)
	testing.expect_value(t, u32(Reg.PC), 31)
	testing.expect_value(t, u32(Reg.CPSR), 34)
	testing.expect_value(t, u16(Sys_Reg.MPIDR_EL1), 0xc005)
	testing.expect_value(t, u16(GIC_IntID.EL1_Virtual_Timer), 27)
	testing.expect_value(t, u16(GIC_IntID.EL1_Physical_Timer), 30)
}

@(test)
test_hv_snapshot_abi_constants :: proc(t: ^testing.T) {
	// Verify SIMD/FP types & enum values match <Hypervisor/hv_vcpu_types.h>.
	testing.expect_value(t, size_of(Simd_FP_Reg), 4)
	testing.expect_value(t, size_of(Simd_FP_UChar16), 16)
	testing.expect_value(t, align_of(Simd_FP_UChar16), 16)
	testing.expect_value(t, u32(Simd_FP_Reg.Q0), 0)
	testing.expect_value(t, u32(Simd_FP_Reg.Q31), 31)
	testing.expect_value(t, size_of(GIC_State), size_of(rawptr))
	testing.expect_value(t, size_of(GIC_ICC_Reg), 2)

	// Verify snapshot Sys_Reg values against macOS SDK <Hypervisor/hv_vcpu_types.h>.
	testing.expect_value(t, u16(Sys_Reg.MDCCINT_EL1), 0x8010)
	testing.expect_value(t, u16(Sys_Reg.MDSCR_EL1), 0x8012)
	testing.expect_value(t, u16(Sys_Reg.APIAKEYLO_EL1), 0xc108)
	testing.expect_value(t, u16(Sys_Reg.APGAKEYHI_EL1), 0xc119)
	testing.expect_value(t, u16(Sys_Reg.AFSR0_EL1), 0xc288)
	testing.expect_value(t, u16(Sys_Reg.AFSR1_EL1), 0xc289)
	testing.expect_value(t, u16(Sys_Reg.PAR_EL1), 0xc3a0)
	testing.expect_value(t, u16(Sys_Reg.AMAIR_EL1), 0xc518)
	testing.expect_value(t, u16(Sys_Reg.CONTEXTIDR_EL1), 0xc681)
	testing.expect_value(t, u16(Sys_Reg.CSSELR_EL1), 0xd000)

	// Verify GICv3 ICC CPU register encodings against <Hypervisor/hv_gic_types.h>.
	testing.expect_value(t, u16(GIC_ICC_Reg.PMR_EL1), 0xc230)
	testing.expect_value(t, u16(GIC_ICC_Reg.BPR0_EL1), 0xc643)
	testing.expect_value(t, u16(GIC_ICC_Reg.AP0R0_EL1), 0xc644)
	testing.expect_value(t, u16(GIC_ICC_Reg.AP1R0_EL1), 0xc648)
	testing.expect_value(t, u16(GIC_ICC_Reg.RPR_EL1), 0xc65b)
	testing.expect_value(t, u16(GIC_ICC_Reg.BPR1_EL1), 0xc663)
	testing.expect_value(t, u16(GIC_ICC_Reg.CTLR_EL1), 0xc664)
	testing.expect_value(t, u16(GIC_ICC_Reg.SRE_EL1), 0xc665)
	testing.expect_value(t, u16(GIC_ICC_Reg.IGRPEN0_EL1), 0xc666)
	testing.expect_value(t, u16(GIC_ICC_Reg.IGRPEN1_EL1), 0xc667)
	testing.expect_value(t, u16(GIC_ICC_Reg.SRE_EL2), 0xe64d)
}
