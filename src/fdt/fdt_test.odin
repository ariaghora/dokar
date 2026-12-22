package fdt

import "core:encoding/endian"
import "core:mem"
import "core:testing"

@(private)
read_u32be :: proc(data: []u8, off: int) -> u32 {
	v, _ := endian.get_u32(data[off:off + 4], .Big)
	return v
}

@(private)
read_u64be :: proc(data: []u8, off: int) -> u64 {
	v, _ := endian.get_u64(data[off:off + 8], .Big)
	return v
}

@(private)
cstr_at :: proc(data: []u8, off: int) -> string {
	end := off
	for end < len(data) && data[end] != 0 {
		end += 1
	}
	return string(data[off:end])
}

@(test)
test_fdt_virt_dtb_structure_and_properties :: proc(t: ^testing.T) {
	arena_buf := make([]u8, 64 * 1024)
	defer delete(arena_buf)
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf)
	alloc := mem.arena_allocator(&arena)

	cfg := Virt_Config{
		ram_base       = 0x4000_0000,
		ram_size       = 128 * 1024 * 1024,
		num_cpus       = 1,
		cmdline        = "console=ttyAMA0 earlycon=pl011,0x09000000",
		initrd_start   = 0x4400_0000,
		initrd_end     = 0x4401_0000,
		gic_dist_base  = 0x0800_0000,
		gic_dist_size  = 0x0001_0000,
		gic_rdist_base = 0x0A00_0000,
		gic_rdist_size = 0x0200_0000,
		uart_base      = 0x0900_0000,
		uart_size      = 0x0000_1000,
		uart_spi_irq   = 1,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
	}

	dtb, ok := build_virt_dtb(cfg, alloc)
	testing.expect(t, ok, "build_virt_dtb should succeed")
	testing.expect(t, len(dtb) >= HEADER_SIZE + MEM_RSVMAP_LEN, "DTB must exceed header+rsvmap size")
	testing.expect_value(t, len(dtb) % 8, 0)

	// Validate header fields
	testing.expect_value(t, read_u32be(dtb, 0), FDT_MAGIC)
	testing.expect_value(t, read_u32be(dtb, 4), u32(len(dtb)))
	off_struct := int(read_u32be(dtb, 8))
	off_strings := int(read_u32be(dtb, 12))
	off_rsvmap := int(read_u32be(dtb, 16))
	testing.expect_value(t, off_rsvmap, HEADER_SIZE)
	testing.expect_value(t, off_struct, HEADER_SIZE + MEM_RSVMAP_LEN)
	testing.expect_value(t, read_u32be(dtb, 20), FDT_VERSION)
	testing.expect_value(t, read_u32be(dtb, 24), FDT_LAST_COMP_VERSION)
	size_strings := int(read_u32be(dtb, 32))
	size_struct := int(read_u32be(dtb, 36))
	testing.expect_value(t, off_struct + size_struct, off_strings)
	testing.expect(t, off_strings + size_strings <= len(dtb), "strings block within totalsize")

	// Check empty mem_rsvmap terminator
	testing.expect_value(t, read_u64be(dtb, off_rsvmap), u64(0))
	testing.expect_value(t, read_u64be(dtb, off_rsvmap + 8), u64(0))

	// Walk structure block and verify key nodes and properties
	pos := off_struct
	end_struct := off_struct + size_struct
	depth := 0
	seen_end := false
	current_node := ""
	found_bootargs := false
	found_rng_seed := false
	found_initrd_start := false
	found_gic := false
	found_pl011 := false
	found_psci := false
	found_timer := false
	found_memory := false

	for pos < end_struct {
		testing.expect_value(t, pos % 4, 0)
		token := read_u32be(dtb, pos)
		pos += 4
		switch token {
		case FDT_BEGIN_NODE:
			name := cstr_at(dtb, pos)
			pos += len(name) + 1
			pos = (pos + 3) & ~int(3)
			depth += 1
			current_node = name
			if name == "intc@8000000" { found_gic = true }
			if name == "pl011@9000000" { found_pl011 = true }
			if name == "psci" { found_psci = true }
			if name == "timer" { found_timer = true }
			if name == "memory@40000000" { found_memory = true }
		case FDT_END_NODE:
			depth -= 1
			testing.expect(t, depth >= 0, "depth must never go negative")
		case FDT_PROP:
			prop_len := int(read_u32be(dtb, pos))
			name_off := int(read_u32be(dtb, pos + 4))
			pos += 8
			testing.expect(t, name_off < size_strings, "nameoff within strings block")
			prop_name := cstr_at(dtb, off_strings + name_off)
			val_slice := dtb[pos:pos + prop_len]
			pos += prop_len
			pos = (pos + 3) & ~int(3)

			if current_node == "chosen" && prop_name == "bootargs" {
				testing.expect_value(t, cstr_at(val_slice, 0), cfg.cmdline)
				found_bootargs = true
			}
			if current_node == "chosen" && prop_name == "rng-seed" {
				testing.expect_value(t, prop_len, len(cfg.rng_seed))
				found_rng_seed = true
			}
			if current_node == "chosen" && prop_name == "linux,initrd-start" {
				testing.expect_value(t, prop_len, 8)
				testing.expect_value(t, read_u64be(val_slice, 0), cfg.initrd_start)
				found_initrd_start = true
			}
			if current_node == "memory@40000000" && prop_name == "reg" {
				testing.expect_value(t, prop_len, 16)
				testing.expect_value(t, read_u64be(val_slice, 0), cfg.ram_base)
				testing.expect_value(t, read_u64be(val_slice, 8), cfg.ram_size)
			}
			if current_node == "intc@8000000" && prop_name == "reg" {
				testing.expect_value(t, prop_len, 32)
				testing.expect_value(t, read_u64be(val_slice, 0), cfg.gic_dist_base)
				testing.expect_value(t, read_u64be(val_slice, 8), cfg.gic_dist_size)
				testing.expect_value(t, read_u64be(val_slice, 16), cfg.gic_rdist_base)
				testing.expect_value(t, read_u64be(val_slice, 24), cfg.gic_rdist_size)
			}
		case FDT_NOP:
			// valid
		case FDT_END:
			seen_end = true
			testing.expect_value(t, depth, 0)
		case:
			testing.fail_now(t, "unexpected FDT token")
		}
	}

	testing.expect(t, seen_end, "must terminate with FDT_END")
	testing.expect(t, found_bootargs, "missing /chosen bootargs")
	testing.expect(t, found_initrd_start, "missing /chosen linux,initrd-start")
	testing.expect(t, !found_rng_seed || len(cfg.rng_seed) > 0, "rng-seed only present when configured")
	testing.expect(t, found_gic, "missing /intc GICv3 node")
	testing.expect(t, found_pl011, "missing /pl011 node")
	testing.expect(t, found_psci, "missing /psci node")
	testing.expect(t, found_timer, "missing /timer node")
	testing.expect(t, found_memory, "missing /memory node")
}

@(test)
test_fdt_emits_chosen_rng_seed :: proc(t: ^testing.T) {
	arena_buf := make([]u8, 64 * 1024)
	defer delete(arena_buf)
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf)
	alloc := mem.arena_allocator(&arena)

	seed := [32]u8{
		0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF,
		0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10,
		0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
		0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x42,
	}
	cfg := Virt_Config{
		ram_base       = 0x4000_0000,
		ram_size       = 0x1000_0000,
		num_cpus       = 1,
		cmdline        = "rdinit=/init",
		gic_dist_base  = 0x0800_0000,
		gic_dist_size  = 0x10000,
		gic_rdist_base = 0x0A00_0000,
		gic_rdist_size = 0x20000,
		uart_base      = 0x0900_0000,
		uart_size      = 0x1000,
		uart_spi_irq   = 1,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
		rng_seed       = seed[:],
	}
	dtb, ok := build_virt_dtb(cfg, alloc)
	testing.expect(t, ok, "build_virt_dtb with rng_seed should succeed")

	off_struct := int(read_u32be(dtb, 8))
	off_strings := int(read_u32be(dtb, 12))
	size_struct := int(read_u32be(dtb, 36))
	pos := off_struct
	current_node := ""
	matched := false
	for pos < off_struct + size_struct {
		token := read_u32be(dtb, pos)
		pos += 4
		switch token {
		case FDT_BEGIN_NODE:
			name := cstr_at(dtb, pos)
			pos = (pos + len(name) + 1 + 3) & ~int(3)
			current_node = name
		case FDT_PROP:
			prop_len := int(read_u32be(dtb, pos))
			name_off := int(read_u32be(dtb, pos + 4))
			pos += 8
			prop_name := cstr_at(dtb, off_strings + name_off)
			val := dtb[pos : pos + prop_len]
			pos = (pos + prop_len + 3) & ~int(3)
			if current_node == "chosen" && prop_name == "rng-seed" && prop_len == len(seed) {
				same := true
				for i in 0 ..< len(seed) {
					if val[i] != seed[i] {
						same = false
						break
					}
				}
				matched = same
			}
		}
	}
	testing.expect(t, matched, "/chosen/rng-seed must match configured seed bytes")
}

@(test)
test_fdt_string_deduplication_and_unbalanced_error :: proc(t: ^testing.T) {
	b: Builder
	builder_init(&b)
	defer builder_destroy(&b)

	begin_node(&b, "")
	prop_string(&b, "compatible", "a")
	begin_node(&b, "child")
	prop_string(&b, "compatible", "b")
	// Intentionally leave child open and verify finish rejects unbalanced tree.
	_, ok_unbalanced := finish(&b)
	testing.expect(t, !ok_unbalanced, "finish must fail when nodes are unclosed")

	// Close both nodes and check "compatible" only appears once in strings_buf.
	end_node(&b)
	end_node(&b)
	testing.expect_value(t, len(b.strings_buf), len("compatible") + 1)
}

@(test)
test_fdt_emits_virtio_mmio_and_secondary_pl011_nodes :: proc(t: ^testing.T) {
	arena_buf := make([]u8, 64 * 1024)
	defer delete(arena_buf)
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf)
	alloc := mem.arena_allocator(&arena)

	vdevs := [2]Virtio_FDT_Device{
		{base = 0x0910_0000, size = 0x1000, spi_irq = 16},
		{base = 0x0910_1000, size = 0x1000, spi_irq = 17},
	}

	cfg := Virt_Config{
		ram_base       = 0x4000_0000,
		ram_size       = 128 * 1024 * 1024,
		num_cpus       = 1,
		cmdline        = "console=ttyAMA1 quiet",
		gic_dist_base  = 0x0800_0000,
		gic_dist_size  = 0x0001_0000,
		gic_rdist_base = 0x0A00_0000,
		gic_rdist_size = 0x0200_0000,
		uart_base      = 0x0900_0000,
		uart_size      = 0x1000,
		uart_spi_irq   = 1,
		uart1_base     = 0x0901_0000,
		uart1_size     = 0x1000,
		uart1_spi_irq  = 2,
		stdout_uart    = 1,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
		virtio_devices = vdevs[:],
	}

	dtb, ok := build_virt_dtb(cfg, alloc)
	testing.expect(t, ok, "build_virt_dtb with virtio + uart1 should succeed")

	off_struct := int(read_u32be(dtb, 8))
	off_strings := int(read_u32be(dtb, 12))
	size_struct := int(read_u32be(dtb, 36))

	pos := off_struct
	end_struct := off_struct + size_struct
	current_node := ""
	found_uart1 := false
	found_v0 := false
	found_v1 := false
	found_stdout_uart1 := false
	found_v0_irq := false
	found_v0_compat := false

	for pos < end_struct {
		token := read_u32be(dtb, pos)
		pos += 4
		switch token {
		case FDT_BEGIN_NODE:
			name := cstr_at(dtb, pos)
			pos = (pos + len(name) + 1 + 3) & ~int(3)
			current_node = name
			if name == "pl011@9010000" { found_uart1 = true }
			if name == "virtio_mmio@9100000" { found_v0 = true }
			if name == "virtio_mmio@9101000" { found_v1 = true }
		case FDT_END_NODE:
		case FDT_PROP:
			prop_len := int(read_u32be(dtb, pos))
			name_off := int(read_u32be(dtb, pos + 4))
			pos += 8
			prop_name := cstr_at(dtb, off_strings + name_off)
			val_slice := dtb[pos : pos + prop_len]
			pos = (pos + prop_len + 3) & ~int(3)

			if current_node == "chosen" && prop_name == "stdout-path" {
				testing.expect_value(t, cstr_at(val_slice, 0), "/pl011@9010000")
				found_stdout_uart1 = true
			}
			if current_node == "virtio_mmio@9100000" && prop_name == "compatible" {
				testing.expect_value(t, cstr_at(val_slice, 0), "virtio,mmio")
				found_v0_compat = true
			}
			if current_node == "virtio_mmio@9100000" && prop_name == "interrupts" {
				testing.expect_value(t, prop_len, 12)
				testing.expect_value(t, read_u32be(val_slice, 0), GIC_SPI)
				testing.expect_value(t, read_u32be(val_slice, 4), u32(16))
				testing.expect_value(t, read_u32be(val_slice, 8), IRQ_TYPE_LEVEL_HIGH)
				found_v0_irq = true
			}
		case FDT_END:
			pos = end_struct
		}
	}

	testing.expect(t, found_uart1, "secondary PL011 node emitted")
	testing.expect(t, found_stdout_uart1, "chosen stdout-path points to uart1")
	testing.expect(t, found_v0 && found_v1, "both virtio_mmio nodes emitted")
	testing.expect(t, found_v0_compat, "virtio_mmio compatible property emitted")
	testing.expect(t, found_v0_irq, "virtio_mmio GIC SPI interrupt property emitted")
}

@(test)
test_fdt_multi_vcpu_mpidr_and_gic_rdist_bounds :: proc(t: ^testing.T) {
	arena_buf := make([]u8, 64 * 1024)
	defer delete(arena_buf)
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf)
	alloc := mem.arena_allocator(&arena)

	mpidrs := [?]u64{0x0, 0x1, 0x100, 0x101}
	cfg := Virt_Config{
		ram_base       = 0x4000_0000,
		ram_size       = 128 * 1024 * 1024,
		vcpu_count     = 4,
		cpu_mpidrs     = mpidrs[:],
		gic_dist_base  = 0x0800_0000,
		gic_dist_size  = 0x0001_0000,
		gic_rdist_base = 0x0A00_0000,
		gic_rdist_size = 0x0002_0000, // deliberately 1-CPU size; builder must cover all 4 vCPUs (0x80000)
		uart_base      = 0x0900_0000,
		uart_size      = 0x0000_1000,
		uart_spi_irq   = 1,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
	}

	dtb, ok := build_virt_dtb(cfg, alloc)
	testing.expect(t, ok, "build_virt_dtb for 4 vCPUs should succeed")

	off_struct := int(read_u32be(dtb, 8))
	off_strings := int(read_u32be(dtb, 12))
	size_struct := int(read_u32be(dtb, 36))

	pos := off_struct
	end_struct := off_struct + size_struct
	current_node := ""
	seen_cpu: [4]bool
	seen_psci: [4]bool
	seen_reg: [4]u64
	gic_rdist_size_seen: u64 = 0

	for pos < end_struct {
		token := read_u32be(dtb, pos)
		pos += 4
		switch token {
		case FDT_BEGIN_NODE:
			name := cstr_at(dtb, pos)
			pos = (pos + len(name) + 1 + 3) & ~int(3)
			current_node = name
			switch name {
			case "cpu@0": seen_cpu[0] = true
			case "cpu@1": seen_cpu[1] = true
			case "cpu@2": seen_cpu[2] = true
			case "cpu@3": seen_cpu[3] = true
			}
		case FDT_END_NODE:
		case FDT_PROP:
			prop_len := int(read_u32be(dtb, pos))
			name_off := int(read_u32be(dtb, pos + 4))
			pos += 8
			prop_name := cstr_at(dtb, off_strings + name_off)
			val_slice := dtb[pos : pos + prop_len]
			pos = (pos + prop_len + 3) & ~int(3)

			cpu_idx := -1
			switch current_node {
			case "cpu@0": cpu_idx = 0
			case "cpu@1": cpu_idx = 1
			case "cpu@2": cpu_idx = 2
			case "cpu@3": cpu_idx = 3
			}
			if cpu_idx >= 0 {
				if prop_name == "enable-method" && cstr_at(val_slice, 0) == "psci" {
					seen_psci[cpu_idx] = true
				}
				if prop_name == "reg" {
					if prop_len == 4 {
						seen_reg[cpu_idx] = u64(read_u32be(val_slice, 0))
					} else if prop_len == 8 {
						seen_reg[cpu_idx] = read_u64be(val_slice, 0)
					}
				}
			}
			if current_node == "intc@8000000" && prop_name == "reg" && prop_len == 32 {
				gic_rdist_size_seen = read_u64be(val_slice, 24)
			}
		case FDT_END:
			pos = end_struct
		}
	}

	for i in 0 ..< 4 {
		testing.expect(t, seen_cpu[i], "must emit /cpus/cpu@i node")
		testing.expect(t, seen_psci[i], "each cpu node must have enable-method=psci")
		testing.expect_value(t, seen_reg[i], mpidrs[i])
	}
	testing.expect(t, gic_rdist_size_seen >= 4 * 0x20000, "GICv3 redistributor reg size must cover all 4 vCPUs")

	// Verify fallback when cpu_mpidrs is omitted: sequential 0..3
	mem.arena_free_all(&arena)
	cfg_seq := cfg
	cfg_seq.cpu_mpidrs = nil
	dtb2, ok2 := build_virt_dtb(cfg_seq, alloc)
	testing.expect(t, ok2, "build_virt_dtb with sequential fallback should succeed")

	off_struct2 := int(read_u32be(dtb2, 8))
	off_strings2 := int(read_u32be(dtb2, 12))
	size_struct2 := int(read_u32be(dtb2, 36))
	pos = off_struct2
	end_struct2 := off_struct2 + size_struct2
	current_node = ""
	seq_regs: [4]u64
	seq_count := 0
	for pos < end_struct2 {
		token := read_u32be(dtb2, pos)
		pos += 4
		switch token {
		case FDT_BEGIN_NODE:
			name := cstr_at(dtb2, pos)
			pos = (pos + len(name) + 1 + 3) & ~int(3)
			current_node = name
		case FDT_END_NODE:
		case FDT_PROP:
			prop_len := int(read_u32be(dtb2, pos))
			name_off := int(read_u32be(dtb2, pos + 4))
			pos += 8
			prop_name := cstr_at(dtb2, off_strings2 + name_off)
			val_slice := dtb2[pos : pos + prop_len]
			pos = (pos + prop_len + 3) & ~int(3)
			if prop_name == "reg" && prop_len == 4 {
				switch current_node {
				case "cpu@0": seq_regs[0] = u64(read_u32be(val_slice, 0)); seq_count += 1
				case "cpu@1": seq_regs[1] = u64(read_u32be(val_slice, 0)); seq_count += 1
				case "cpu@2": seq_regs[2] = u64(read_u32be(val_slice, 0)); seq_count += 1
				case "cpu@3": seq_regs[3] = u64(read_u32be(val_slice, 0)); seq_count += 1
				}
			}
		case FDT_END:
			pos = end_struct2
		}
	}
	testing.expect_value(t, seq_count, 4)
	for i in 0 ..< 4 {
		testing.expect_value(t, seq_regs[i], u64(i))
	}
}
