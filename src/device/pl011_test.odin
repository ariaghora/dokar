package device

import "core:testing"

@(private)
Test_Sink :: struct {
	tx_bytes:    [dynamic]u8,
	irq_changes: [dynamic]bool,
}

@(private)
sink_on_tx :: proc(ctx: rawptr, ch: u8) {
	s := (^Test_Sink)(ctx)
	append(&s.tx_bytes, ch)
}

@(private)
sink_on_irq :: proc(ctx: rawptr, level: bool) {
	s := (^Test_Sink)(ctx)
	append(&s.irq_changes, level)
}

@(test)
test_pl011_ids_and_reset_flags :: proc(t: ^testing.T) {
	u: PL011
	pl011_init(&u)

	// Flag register: TXFE | RXFE at reset
	testing.expect_value(t, pl011_read(&u, PL011_FR), u64(PL011_FR_TXFE | PL011_FR_RXFE))
	testing.expect_value(t, pl011_read(&u, PL011_CR), u64(0x0300))

	// AMBA PrimeCell IDs
	testing.expect_value(t, pl011_read(&u, PL011_PERIPHID0), u64(0x11))
	testing.expect_value(t, pl011_read(&u, PL011_PERIPHID1), u64(0x10))
	testing.expect_value(t, pl011_read(&u, PL011_PERIPHID2), u64(0x14))
	testing.expect_value(t, pl011_read(&u, PL011_PERIPHID3), u64(0x00))
	testing.expect_value(t, pl011_read(&u, PL011_PCELLID0), u64(0x0D))
	testing.expect_value(t, pl011_read(&u, PL011_PCELLID1), u64(0xF0))
	testing.expect_value(t, pl011_read(&u, PL011_PCELLID2), u64(0x05))
	testing.expect_value(t, pl011_read(&u, PL011_PCELLID3), u64(0xB1))
}

@(test)
test_pl011_tx_rx_and_irq_transitions :: proc(t: ^testing.T) {
	sink: Test_Sink
	defer delete(sink.tx_bytes)
	defer delete(sink.irq_changes)

	u: PL011
	pl011_init(&u, sink_on_tx, &sink, sink_on_irq, &sink)

	// Write "Hi" with TX interrupt masked -> bytes emitted, no IRQ edge.
	pl011_write(&u, PL011_DR, 'H')
	pl011_write(&u, PL011_DR, 'i')
	testing.expect_value(t, string(sink.tx_bytes[:]), "Hi")
	testing.expect_value(t, len(sink.irq_changes), 0)
	testing.expect_value(t, pl011_read(&u, PL011_RIS), u64(PL011_INT_TX))
	testing.expect_value(t, pl011_read(&u, PL011_MIS), u64(0))

	// Unmask TX interrupt -> IRQ asserts once.
	pl011_write(&u, PL011_IMSC, u64(PL011_INT_TX))
	testing.expect_value(t, len(sink.irq_changes), 1)
	testing.expect_value(t, sink.irq_changes[0], true)
	testing.expect_value(t, pl011_read(&u, PL011_MIS), u64(PL011_INT_TX))

	// Clear TX interrupt via ICR -> IRQ deasserts.
	pl011_write(&u, PL011_ICR, u64(PL011_INT_TX))
	testing.expect_value(t, len(sink.irq_changes), 2)
	testing.expect_value(t, sink.irq_changes[1], false)

	// Enable RX interrupt and inject two bytes.
	pl011_write(&u, PL011_IMSC, u64(PL011_INT_RX))
	testing.expect(t, pl011_push_rx(&u, 'A'), "push A")
	testing.expect(t, pl011_push_rx(&u, 'B'), "push B")
	testing.expect_value(t, len(sink.irq_changes), 3)
	testing.expect_value(t, sink.irq_changes[2], true)
	testing.expect_value(t, pl011_read(&u, PL011_FR) & u64(PL011_FR_RXFE), u64(0))

	// Read both bytes; IRQ deasserts only after FIFO empties.
	testing.expect_value(t, pl011_read(&u, PL011_DR), u64('A'))
	testing.expect_value(t, u.irq_level, true)
	testing.expect_value(t, pl011_read(&u, PL011_DR), u64('B'))
	testing.expect_value(t, u.irq_level, false)
	testing.expect_value(t, len(sink.irq_changes), 4)
	testing.expect_value(t, pl011_read(&u, PL011_FR) & u64(PL011_FR_RXFE), u64(PL011_FR_RXFE))
}

@(test)
test_pl011_batched_rx_slice_and_icr_preserves_pending_rx :: proc(t: ^testing.T) {
	sink: Test_Sink
	defer delete(sink.tx_bytes)
	defer delete(sink.irq_changes)

	u: PL011
	pl011_init(&u, sink_on_tx, &sink, sink_on_irq, &sink)
	pl011_write(&u, PL011_IMSC, u64(PL011_INT_RX | PL011_INT_RT))

	msg := "hello\n"
	pushed := pl011_push_rx_slice(&u, transmute([]u8)msg)
	testing.expect_value(t, pushed, len(msg))
	// Single coalesced IRQ assertion for the entire slice.
	testing.expect_value(t, len(sink.irq_changes), 1)
	testing.expect_value(t, sink.irq_changes[0], true)
	testing.expect_value(t, pl011_read(&u, PL011_MIS), u64(PL011_INT_RX | PL011_INT_RT))

	// Clearing ICR while bytes remain must keep IRQ asserted.
	pl011_write(&u, PL011_ICR, u64(PL011_INT_RX | PL011_INT_RT))
	testing.expect_value(t, u.irq_level, true)

	// Drain all bytes and confirm exact order + final IRQ deassertion.
	for i in 0 ..< len(msg) {
		testing.expect_value(t, pl011_read(&u, PL011_DR), u64(msg[i]))
	}
	testing.expect_value(t, u.irq_level, false)
	testing.expect_value(t, pl011_rx_space(&u), PL011_RX_FIFO_CAP)
}
