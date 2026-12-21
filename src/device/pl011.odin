package device

// ARM PrimeCell UART (PL011) register offsets (ARM DDI 0183G)
PL011_DR        :: u64(0x000)
PL011_RSR       :: u64(0x004)
PL011_FR        :: u64(0x018)
PL011_ILPR      :: u64(0x020)
PL011_IBRD      :: u64(0x024)
PL011_FBRD      :: u64(0x028)
PL011_LCR_H     :: u64(0x02C)
PL011_CR        :: u64(0x030)
PL011_IFLS      :: u64(0x034)
PL011_IMSC      :: u64(0x038)
PL011_RIS       :: u64(0x03C)
PL011_MIS       :: u64(0x040)
PL011_ICR       :: u64(0x044)
PL011_DMACR     :: u64(0x048)
PL011_PERIPHID0 :: u64(0xFE0)
PL011_PERIPHID1 :: u64(0xFE4)
PL011_PERIPHID2 :: u64(0xFE8)
PL011_PERIPHID3 :: u64(0xFEC)
PL011_PCELLID0  :: u64(0xFF0)
PL011_PCELLID1  :: u64(0xFF4)
PL011_PCELLID2  :: u64(0xFF8)
PL011_PCELLID3  :: u64(0xFFC)

// Flag Register (UARTFR) bits
PL011_FR_RXFE :: u32(1 << 4) // Receive FIFO empty
PL011_FR_TXFF :: u32(1 << 5) // Transmit FIFO full
PL011_FR_RXFF :: u32(1 << 6) // Receive FIFO full
PL011_FR_TXFE :: u32(1 << 7) // Transmit FIFO empty

// Interrupt bits (IMSC / RIS / MIS / ICR)
PL011_INT_RX :: u32(1 << 4)
PL011_INT_TX :: u32(1 << 5)
PL011_INT_RT :: u32(1 << 6)

PL011_RX_FIFO_CAP :: 4096 // Power-of-2 ring buffer for batched interactive/piped RX

PL011 :: struct {
	rsr:       u32,
	ilpr:      u32,
	ibrd:      u32,
	fbrd:      u32,
	lcr_h:     u32,
	cr:        u32,
	ifls:      u32,
	imsc:      u32,
	ris:       u32,
	dmacr:     u32,

	rx_fifo:   [PL011_RX_FIFO_CAP]u8,
	rx_head:   int,
	rx_tail:   int,
	rx_count:  int,

	irq_level: bool,

	on_tx:     proc(ctx: rawptr, ch: u8),
	tx_ctx:    rawptr,
	on_irq:    proc(ctx: rawptr, level: bool),
	irq_ctx:   rawptr,
}

pl011_init :: proc(
	u: ^PL011,
	on_tx: proc(ctx: rawptr, ch: u8) = nil,
	tx_ctx: rawptr = nil,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
) {
	u^ = PL011{
		cr      = 0x0300, // TXE | RXE enabled at reset
		ifls    = 0x0012, // 1/2 full FIFO thresholds
		on_tx   = on_tx,
		tx_ctx  = tx_ctx,
		on_irq  = on_irq,
		irq_ctx = irq_ctx,
	}
}

@(private)
pl011_update_irq :: proc(u: ^PL011) {
	level := (u.ris & u.imsc) != 0
	if level != u.irq_level {
		u.irq_level = level
		if u.on_irq != nil {
			u.on_irq(u.irq_ctx, level)
		}
	}
}

pl011_rx_space :: proc(u: ^PL011) -> int {
	return PL011_RX_FIFO_CAP - u.rx_count
}

pl011_push_rx :: proc(u: ^PL011, ch: u8) -> bool {
	if u.rx_count >= PL011_RX_FIFO_CAP {
		return false
	}
	u.rx_fifo[u.rx_tail] = ch
	u.rx_tail = (u.rx_tail + 1) & (PL011_RX_FIFO_CAP - 1)
	u.rx_count += 1
	u.ris |= PL011_INT_RX | PL011_INT_RT
	pl011_update_irq(u)
	return true
}

// Batched RX enqueue: writes as many bytes as fit and updates the IRQ line once.
pl011_push_rx_slice :: proc(u: ^PL011, data: []u8) -> int {
	avail := PL011_RX_FIFO_CAP - u.rx_count
	n := min(len(data), avail)
	if n <= 0 {
		return 0
	}
	for i in 0 ..< n {
		u.rx_fifo[u.rx_tail] = data[i]
		u.rx_tail = (u.rx_tail + 1) & (PL011_RX_FIFO_CAP - 1)
	}
	u.rx_count += n
	u.ris |= PL011_INT_RX | PL011_INT_RT
	pl011_update_irq(u)
	return n
}

pl011_read :: proc(u: ^PL011, offset: u64) -> u64 {
	switch offset {
	case PL011_DR:
		val: u32 = 0
		if u.rx_count > 0 {
			val = u32(u.rx_fifo[u.rx_head])
			u.rx_head = (u.rx_head + 1) & (PL011_RX_FIFO_CAP - 1)
			u.rx_count -= 1
			if u.rx_count == 0 {
				u.ris &= ~(PL011_INT_RX | PL011_INT_RT)
				pl011_update_irq(u)
			}
		}
		return u64(val)
	case PL011_RSR:
		return u64(u.rsr)
	case PL011_FR:
		fr := PL011_FR_TXFE // TX FIFO is always immediately drained
		if u.rx_count == 0 {
			fr |= PL011_FR_RXFE
		} else if u.rx_count >= PL011_RX_FIFO_CAP {
			fr |= PL011_FR_RXFF
		}
		return u64(fr)
	case PL011_ILPR:
		return u64(u.ilpr)
	case PL011_IBRD:
		return u64(u.ibrd)
	case PL011_FBRD:
		return u64(u.fbrd)
	case PL011_LCR_H:
		return u64(u.lcr_h)
	case PL011_CR:
		return u64(u.cr)
	case PL011_IFLS:
		return u64(u.ifls)
	case PL011_IMSC:
		return u64(u.imsc)
	case PL011_RIS:
		return u64(u.ris)
	case PL011_MIS:
		return u64(u.ris & u.imsc)
	case PL011_DMACR:
		return u64(u.dmacr)
	// AMBA PrimeCell PL011 r1p4 identification registers (required by Linux amba-pl011)
	case PL011_PERIPHID0: return 0x11
	case PL011_PERIPHID1: return 0x10
	case PL011_PERIPHID2: return 0x14
	case PL011_PERIPHID3: return 0x00
	case PL011_PCELLID0:  return 0x0D
	case PL011_PCELLID1:  return 0xF0
	case PL011_PCELLID2:  return 0x05
	case PL011_PCELLID3:  return 0xB1
	}
	return 0
}

pl011_write :: proc(u: ^PL011, offset: u64, value: u64) {
	v := u32(value)
	switch offset {
	case PL011_DR:
		if u.on_tx != nil {
			u.on_tx(u.tx_ctx, u8(v & 0xFF))
		}
		u.ris |= PL011_INT_TX
		pl011_update_irq(u)
	case PL011_RSR:
		// Writing any value to UARTECR clears receive errors.
		u.rsr = 0
	case PL011_ILPR:
		u.ilpr = v & 0xFF
	case PL011_IBRD:
		u.ibrd = v & 0xFFFF
	case PL011_FBRD:
		u.fbrd = v & 0x3F
	case PL011_LCR_H:
		u.lcr_h = v & 0xFF
	case PL011_CR:
		u.cr = v & 0xFFFF
	case PL011_IFLS:
		u.ifls = v & 0x3F
	case PL011_IMSC:
		prev := u.imsc
		u.imsc = v & 0x7FF
		// TX FIFO is always empty, so enabling TXIM triggers TXIS readiness.
		if (u.imsc & PL011_INT_TX) != 0 && (prev & PL011_INT_TX) == 0 {
			u.ris |= PL011_INT_TX
		}
		pl011_update_irq(u)
	case PL011_ICR:
		u.ris &= ~(v & 0x7FF)
		// Keep RX/RT asserted if unread bytes remain in the RX FIFO.
		if u.rx_count > 0 {
			u.ris |= PL011_INT_RX | PL011_INT_RT
		}
		pl011_update_irq(u)
	case PL011_DMACR:
		u.dmacr = v & 0x07
	}
}
