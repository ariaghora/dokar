package device

// Maximum number of MMIO device regions in a VM.
// Fits the entire #soa table comfortably inside L1 cache (< 512 bytes).
MAX_MMIO_REGIONS :: 20

MMIO_Kind :: enum u8 {
	None = 0,
	PL011,
	Virtio_MMIO,
	Guest_Control,
}

MMIO_Region :: struct {
	base:    u64,
	end:     u64,
	kind:    MMIO_Kind,
	slot:    u8,
	irq_spi: u32,
}

// Flat #soa MMIO dispatch table.
// Zero heap allocations, zero virtual dispatch, single source of truth for both
// vCPU MMIO exits and FDT node emission.
MMIO_Bus :: struct {
	regions: #soa[MAX_MMIO_REGIONS]MMIO_Region,
	count:   u32,
}

mmio_bus_init :: proc(bus: ^MMIO_Bus) {
	bus^ = MMIO_Bus{}
}

mmio_bus_register :: proc(
	bus: ^MMIO_Bus,
	base: u64,
	size: u64,
	kind: MMIO_Kind,
	slot: u8,
	irq_spi: u32 = 0,
) -> bool {
	if size == 0 || kind == .None || bus.count >= MAX_MMIO_REGIONS {
		return false
	}
	end := base + size
	if end < base {
		// Overflow check
		return false
	}
	// Reject overlapping MMIO regions.
	for i in u32(0) ..< bus.count {
		if base < bus.regions.end[i] && end > bus.regions.base[i] {
			return false
		}
	}
	idx := bus.count
	bus.regions[idx] = MMIO_Region{
		base    = base,
		end     = end,
		kind    = kind,
		slot    = slot,
		irq_spi = irq_spi,
	}
	bus.count += 1
	return true
}

@(optimization_mode = "favor_size")
mmio_bus_lookup :: proc(bus: ^MMIO_Bus, ipa: u64) -> (kind: MMIO_Kind, slot: u8, offset: u64, found: bool) {
	n := bus.count
	for i in u32(0) ..< n {
		b := bus.regions.base[i]
		if ipa >= b && ipa < bus.regions.end[i] {
			return bus.regions.kind[i], bus.regions.slot[i], ipa - b, true
		}
	}
	return .None, 0, 0, false
}

// Minimal MMIO Guest Control register block for exit-code / status reporting.
GUEST_CTRL_MAGIC         :: u32(0x444F_4B52) // "DOKR"
GUEST_CTRL_REG_MAGIC     :: u64(0x00)
GUEST_CTRL_REG_EXIT_CODE :: u64(0x04)
GUEST_CTRL_REG_FLAGS     :: u64(0x08)

Guest_Control :: struct {
	exit_code:     u32,
	has_exit_code: bool,
}

guest_ctrl_init :: proc(gc: ^Guest_Control) {
	gc^ = Guest_Control{}
}

guest_ctrl_read :: proc(gc: ^Guest_Control, offset: u64) -> u64 {
	switch offset {
	case GUEST_CTRL_REG_MAGIC:
		return u64(GUEST_CTRL_MAGIC)
	case GUEST_CTRL_REG_EXIT_CODE:
		return u64(gc.exit_code)
	case GUEST_CTRL_REG_FLAGS:
		return gc.has_exit_code ? 1 : 0
	}
	return 0
}

guest_ctrl_write :: proc(gc: ^Guest_Control, offset: u64, value: u64) {
	switch offset {
	case GUEST_CTRL_REG_EXIT_CODE:
		gc.exit_code = u32(value & 0xFF)
		gc.has_exit_code = true
	}
}
