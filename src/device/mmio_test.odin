package device

import "core:testing"

@(test)
test_mmio_bus_registers_dispatches_and_rejects_overlap :: proc(t: ^testing.T) {
	bus: MMIO_Bus
	mmio_bus_init(&bus)

	testing.expect(t, mmio_bus_register(&bus, 0x0900_0000, 0x1000, .PL011, 0, 1), "register PL011 slot 0")
	testing.expect(t, mmio_bus_register(&bus, 0x0901_0000, 0x1000, .PL011, 1, 2), "register PL011 slot 1")
	testing.expect(t, mmio_bus_register(&bus, 0x0910_0000, 0x1000, .Virtio_MMIO, 0, 16), "register virtio-blk")
	testing.expect(t, mmio_bus_register(&bus, 0x0902_0000, 0x1000, .Guest_Control, 0, 0), "register guest control")
	testing.expect_value(t, bus.count, u32(4))

	// Exact boundary dispatch: first byte, middle byte, last byte, and one past end.
	k, slot, off, ok := mmio_bus_lookup(&bus, 0x0900_0000)
	testing.expect(t, ok, "lookup PL011 base")
	testing.expect_value(t, k, MMIO_Kind.PL011)
	testing.expect_value(t, slot, u8(0))
	testing.expect_value(t, off, u64(0))

	k, slot, off, ok = mmio_bus_lookup(&bus, 0x0910_0050)
	testing.expect(t, ok, "lookup virtio QueueNotify")
	testing.expect_value(t, k, MMIO_Kind.Virtio_MMIO)
	testing.expect_value(t, slot, u8(0))
	testing.expect_value(t, off, u64(0x50))

	k, slot, off, ok = mmio_bus_lookup(&bus, 0x0901_0FFF)
	testing.expect(t, ok, "lookup last byte of PL011 slot 1")
	testing.expect_value(t, k, MMIO_Kind.PL011)
	testing.expect_value(t, slot, u8(1))
	testing.expect_value(t, off, u64(0x0FFF))

	// One byte past end must miss.
	_, _, _, ok = mmio_bus_lookup(&bus, 0x0901_1000)
	testing.expect(t, !ok, "lookup one past end must miss")

	// Overlap, zero-size, overflow, and .None kind must be rejected without mutating count.
	testing.expect(t, !mmio_bus_register(&bus, 0x0900_0800, 0x1000, .Virtio_MMIO, 1, 17), "reject partial overlap")
	testing.expect(t, !mmio_bus_register(&bus, 0x0900_0000, 0x1000, .Virtio_MMIO, 1, 17), "reject exact overlap")
	testing.expect(t, !mmio_bus_register(&bus, 0x0920_0000, 0, .Virtio_MMIO, 1, 17), "reject zero size")
	testing.expect(t, !mmio_bus_register(&bus, 0xFFFF_FFFF_FFFF_F800, 0x1000, .Virtio_MMIO, 1, 17), "reject u64 overflow")
	testing.expect(t, !mmio_bus_register(&bus, 0x0920_0000, 0x1000, .None, 0, 0), "reject None kind")
	testing.expect_value(t, bus.count, u32(4))
}

@(test)
test_mmio_bus_enforces_fixed_capacity :: proc(t: ^testing.T) {
	bus: MMIO_Bus
	mmio_bus_init(&bus)

	for i in 0 ..< MAX_MMIO_REGIONS {
		base := u64(0x1000_0000) + u64(i) * 0x1000
		testing.expect(t, mmio_bus_register(&bus, base, 0x1000, .Virtio_MMIO, u8(i), u32(16 + i)), "register up to capacity")
	}
	testing.expect(t, !mmio_bus_register(&bus, 0x2000_0000, 0x1000, .Virtio_MMIO, 0, 99), "reject beyond MAX_MMIO_REGIONS")
	testing.expect_value(t, bus.count, u32(MAX_MMIO_REGIONS))
}

@(test)
test_guest_control_records_exit_code :: proc(t: ^testing.T) {
	gc: Guest_Control
	guest_ctrl_init(&gc)

	testing.expect_value(t, guest_ctrl_read(&gc, GUEST_CTRL_REG_MAGIC), u64(GUEST_CTRL_MAGIC))
	testing.expect_value(t, guest_ctrl_read(&gc, GUEST_CTRL_REG_FLAGS), u64(0))
	testing.expect_value(t, gc.has_exit_code, false)

	guest_ctrl_write(&gc, GUEST_CTRL_REG_EXIT_CODE, 42)
	testing.expect_value(t, gc.has_exit_code, true)
	testing.expect_value(t, gc.exit_code, u32(42))
	testing.expect_value(t, guest_ctrl_read(&gc, GUEST_CTRL_REG_EXIT_CODE), u64(42))
	testing.expect_value(t, guest_ctrl_read(&gc, GUEST_CTRL_REG_FLAGS), u64(1))
}
