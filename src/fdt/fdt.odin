package fdt

import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:strings"

FDT_MAGIC             :: u32(0xD00DFEED)
FDT_VERSION           :: u32(17)
FDT_LAST_COMP_VERSION :: u32(16)

FDT_BEGIN_NODE :: u32(0x00000001)
FDT_END_NODE   :: u32(0x00000002)
FDT_PROP       :: u32(0x00000003)
FDT_NOP        :: u32(0x00000004)
FDT_END        :: u32(0x00000009)

HEADER_SIZE    :: 40
MEM_RSVMAP_LEN :: 16 // Single terminating (0, 0) u64be pair

GIC_RDIST_PER_CPU_SIZE :: u64(0x20000) // Two 64 KiB frames per vCPU per ARM GICv3 spec
MPIDR_AFFINITY_MASK    :: u64(0x0000_00FF_00FF_FFFF)

GIC_SPI :: u32(0)
GIC_PPI :: u32(1)

IRQ_TYPE_EDGE_RISING :: u32(1)
IRQ_TYPE_LEVEL_HIGH  :: u32(4)
IRQ_TYPE_LEVEL_LOW   :: u32(8)

Builder :: struct {
	struct_buf:  [dynamic]u8,
	strings_buf: [dynamic]u8,
	string_offs: map[string]u32,
	depth:       int,
	allocator:   mem.Allocator,
}

Virtio_FDT_Device :: struct {
	base:    u64,
	size:    u64,
	spi_irq: u32,
}

Virt_Config :: struct {
	ram_base:       u64,
	ram_size:       u64,
	num_cpus:       u32,
	vcpu_count:     u32,
	cpu_mpidrs:     []u64,
	cmdline:        string,
	initrd_start:   u64,
	initrd_end:     u64,
	gic_dist_base:  u64,
	gic_dist_size:  u64,
	gic_rdist_base: u64,
	gic_rdist_size: u64,
	uart_base:      u64,
	uart_size:      u64,
	uart_spi_irq:   u32, // SPI index (INTID - 32), e.g., 1 for INTID 33
	uart1_base:     u64,
	uart1_size:     u64,
	uart1_spi_irq:  u32,
	uart2_base:     u64,
	uart2_size:     u64,
	uart2_spi_irq:  u32,
	stdout_uart:    u8,  // 0 = uart0 (default), 1 = uart1
	vtimer_ppi:     u32, // PPI index (INTID - 16), e.g., 11 for INTID 27
	ptimer_ppi:     u32, // PPI index (INTID - 16), e.g., 14 for INTID 30
	virtio_devices: []Virtio_FDT_Device,
	rng_seed:       []u8, // Optional bootloader entropy seed for /chosen/rng-seed (avoids CRNG boot stall)
}

builder_init :: proc(b: ^Builder, allocator := context.allocator) {
	b.allocator = allocator
	b.struct_buf = make([dynamic]u8, 0, 2048, allocator)
	b.strings_buf = make([dynamic]u8, 0, 512, allocator)
	b.string_offs = make(map[string]u32, 32, allocator)
	b.depth = 0
}

builder_destroy :: proc(b: ^Builder) {
	delete(b.struct_buf)
	delete(b.strings_buf)
	for k in b.string_offs {
		delete(k, b.allocator)
	}
	delete(b.string_offs)
}

@(private)
append_u32be :: proc(buf: ^[dynamic]u8, v: u32) {
	bytes: [4]u8
	endian.put_u32(bytes[:], .Big, v)
	append(buf, ..bytes[:])
}

@(private)
append_u64be :: proc(buf: ^[dynamic]u8, v: u64) {
	bytes: [8]u8
	endian.put_u64(bytes[:], .Big, v)
	append(buf, ..bytes[:])
}

@(private)
pad_to_4 :: proc(buf: ^[dynamic]u8) {
	rem := len(buf) & 3
	if rem != 0 {
		for _ in 0 ..< (4 - rem) {
			append(buf, 0)
		}
	}
}

@(private)
intern_string :: proc(b: ^Builder, s: string) -> u32 {
	if off, ok := b.string_offs[s]; ok {
		return off
	}
	off := u32(len(b.strings_buf))
	append(&b.strings_buf, ..transmute([]u8)s)
	append(&b.strings_buf, 0)
	key := strings.clone(s, b.allocator)
	b.string_offs[key] = off
	return off
}

begin_node :: proc(b: ^Builder, name: string) {
	append_u32be(&b.struct_buf, FDT_BEGIN_NODE)
	append(&b.struct_buf, ..transmute([]u8)name)
	append(&b.struct_buf, 0)
	pad_to_4(&b.struct_buf)
	b.depth += 1
}

end_node :: proc(b: ^Builder) {
	assert(b.depth > 0, "fdt: end_node without matching begin_node")
	append_u32be(&b.struct_buf, FDT_END_NODE)
	b.depth -= 1
}

prop_bytes :: proc(b: ^Builder, name: string, data: []u8) {
	nameoff := intern_string(b, name)
	append_u32be(&b.struct_buf, FDT_PROP)
	append_u32be(&b.struct_buf, u32(len(data)))
	append_u32be(&b.struct_buf, nameoff)
	append(&b.struct_buf, ..data)
	pad_to_4(&b.struct_buf)
}

prop_empty :: proc(b: ^Builder, name: string) {
	prop_bytes(b, name, nil)
}

prop_u32 :: proc(b: ^Builder, name: string, v: u32) {
	bytes: [4]u8
	endian.put_u32(bytes[:], .Big, v)
	prop_bytes(b, name, bytes[:])
}

prop_u64 :: proc(b: ^Builder, name: string, v: u64) {
	bytes: [8]u8
	endian.put_u64(bytes[:], .Big, v)
	prop_bytes(b, name, bytes[:])
}

prop_u32_array :: proc(b: ^Builder, name: string, vals: []u32) {
	nameoff := intern_string(b, name)
	append_u32be(&b.struct_buf, FDT_PROP)
	append_u32be(&b.struct_buf, u32(len(vals) * 4))
	append_u32be(&b.struct_buf, nameoff)
	for v in vals {
		append_u32be(&b.struct_buf, v)
	}
	pad_to_4(&b.struct_buf)
}

prop_u64_array :: proc(b: ^Builder, name: string, vals: []u64) {
	nameoff := intern_string(b, name)
	append_u32be(&b.struct_buf, FDT_PROP)
	append_u32be(&b.struct_buf, u32(len(vals) * 8))
	append_u32be(&b.struct_buf, nameoff)
	for v in vals {
		append_u64be(&b.struct_buf, v)
	}
	pad_to_4(&b.struct_buf)
}

prop_string :: proc(b: ^Builder, name: string, val: string) {
	nameoff := intern_string(b, name)
	append_u32be(&b.struct_buf, FDT_PROP)
	append_u32be(&b.struct_buf, u32(len(val) + 1))
	append_u32be(&b.struct_buf, nameoff)
	append(&b.struct_buf, ..transmute([]u8)val)
	append(&b.struct_buf, 0)
	pad_to_4(&b.struct_buf)
}

prop_stringlist :: proc(b: ^Builder, name: string, vals: []string) {
	total_len := 0
	for v in vals {
		total_len += len(v) + 1
	}
	nameoff := intern_string(b, name)
	append_u32be(&b.struct_buf, FDT_PROP)
	append_u32be(&b.struct_buf, u32(total_len))
	append_u32be(&b.struct_buf, nameoff)
	for v in vals {
		append(&b.struct_buf, ..transmute([]u8)v)
		append(&b.struct_buf, 0)
	}
	pad_to_4(&b.struct_buf)
}

finish :: proc(b: ^Builder, allocator := context.allocator) -> ([]u8, bool) {
	if b.depth != 0 {
		return nil, false
	}

	append_u32be(&b.struct_buf, FDT_END)

	off_mem_rsvmap := u32(HEADER_SIZE)
	off_dt_struct := u32(HEADER_SIZE + MEM_RSVMAP_LEN)
	size_dt_struct := u32(len(b.struct_buf))
	off_dt_strings := off_dt_struct + size_dt_struct
	size_dt_strings := u32(len(b.strings_buf))

	raw_total := off_dt_strings + size_dt_strings
	totalsize := (raw_total + 7) & ~u32(7) // 8-byte align DTB total size

	out := make([]u8, int(totalsize), allocator)

	// Write 40-byte big-endian FDT header
	endian.put_u32(out[0:4], .Big, FDT_MAGIC)
	endian.put_u32(out[4:8], .Big, totalsize)
	endian.put_u32(out[8:12], .Big, off_dt_struct)
	endian.put_u32(out[12:16], .Big, off_dt_strings)
	endian.put_u32(out[16:20], .Big, off_mem_rsvmap)
	endian.put_u32(out[20:24], .Big, FDT_VERSION)
	endian.put_u32(out[24:28], .Big, FDT_LAST_COMP_VERSION)
	endian.put_u32(out[28:32], .Big, 0) // boot_cpuid_phys
	endian.put_u32(out[32:36], .Big, size_dt_strings)
	endian.put_u32(out[36:40], .Big, size_dt_struct)

	// Bytes 40..56 are zero-initialized -> terminating mem_rsvmap entry (0, 0).
	copy(out[off_dt_struct:], b.struct_buf[:])
	copy(out[off_dt_strings:], b.strings_buf[:])

	return out, true
}

// Builds a complete ARM64 Linux-compatible Flattened Device Tree for dokar.
build_virt_dtb :: proc(cfg: Virt_Config, allocator := context.allocator) -> ([]u8, bool) {
	PHANDLE_GIC   :: u32(1)
	PHANDLE_CLOCK :: u32(2)

	b: Builder
	builder_init(&b, allocator)

	name_buf: [64]u8

	// Root node "/"
	begin_node(&b, "")
	prop_string(&b, "compatible", "linux,dummy-virt")
	prop_u32(&b, "#address-cells", 2)
	prop_u32(&b, "#size-cells", 2)
	prop_u32(&b, "interrupt-parent", PHANDLE_GIC)

	// /chosen
	stdout_base := cfg.uart_base
	if cfg.stdout_uart == 1 && cfg.uart1_size > 0 {
		stdout_base = cfg.uart1_base
	}
	uart_node_name := fmt.bprintf(name_buf[:], "pl011@%x", stdout_base)
	stdout_buf: [80]u8
	stdout_path := fmt.bprintf(stdout_buf[:], "/%s", uart_node_name)

	begin_node(&b, "chosen")
	if len(cfg.cmdline) > 0 {
		prop_string(&b, "bootargs", cfg.cmdline)
	}
	prop_string(&b, "stdout-path", stdout_path)
	if cfg.initrd_end > cfg.initrd_start {
		prop_u64(&b, "linux,initrd-start", cfg.initrd_start)
		prop_u64(&b, "linux,initrd-end", cfg.initrd_end)
	}
	if len(cfg.rng_seed) > 0 {
		prop_bytes(&b, "rng-seed", cfg.rng_seed)
	}
	end_node(&b)

	// /aliases — deterministic ttyAMA0 / ttyAMA1 numbering
	begin_node(&b, "aliases")
	serial0_buf: [64]u8
	prop_string(&b, "serial0", fmt.bprintf(serial0_buf[:], "/pl011@%x", cfg.uart_base))
	if cfg.uart1_size > 0 {
		serial1_buf: [64]u8
		prop_string(&b, "serial1", fmt.bprintf(serial1_buf[:], "/pl011@%x", cfg.uart1_base))
	}
	if cfg.uart2_size > 0 {
		serial2_buf: [64]u8
		prop_string(&b, "serial2", fmt.bprintf(serial2_buf[:], "/pl011@%x", cfg.uart2_base))
	}
	end_node(&b)

	// /memory@<ram_base>
	mem_name := fmt.bprintf(name_buf[:], "memory@%x", cfg.ram_base)
	begin_node(&b, mem_name)
	prop_string(&b, "device_type", "memory")
	prop_u64_array(&b, "reg", []u64{cfg.ram_base, cfg.ram_size})
	end_node(&b)

	// /cpus
	num_cpus := cfg.vcpu_count
	if num_cpus == 0 {
		num_cpus = cfg.num_cpus
	}
	if num_cpus == 0 && len(cfg.cpu_mpidrs) > 0 {
		num_cpus = u32(len(cfg.cpu_mpidrs))
	}
	if num_cpus == 0 {
		num_cpus = 1
	}
	use_64bit_mpidr := false
	for i in u32(0) ..< num_cpus {
		mpidr := u64(i)
		if int(i) < len(cfg.cpu_mpidrs) {
			mpidr = cfg.cpu_mpidrs[i] & MPIDR_AFFINITY_MASK
		}
		if mpidr > 0xFFFF_FFFF {
			use_64bit_mpidr = true
			break
		}
	}

	begin_node(&b, "cpus")
	prop_u32(&b, "#address-cells", 2 if use_64bit_mpidr else 1)
	prop_u32(&b, "#size-cells", 0)
	for i in u32(0) ..< num_cpus {
		mpidr := u64(i)
		if int(i) < len(cfg.cpu_mpidrs) {
			mpidr = cfg.cpu_mpidrs[i] & MPIDR_AFFINITY_MASK
		}
		cpu_name := fmt.bprintf(name_buf[:], "cpu@%d", i)
		begin_node(&b, cpu_name)
		prop_string(&b, "device_type", "cpu")
		prop_string(&b, "compatible", "arm,arm-v8")
		if use_64bit_mpidr {
			prop_u64(&b, "reg", mpidr)
		} else {
			prop_u32(&b, "reg", u32(mpidr))
		}
		prop_string(&b, "enable-method", "psci")
		end_node(&b)
	}
	end_node(&b)

	// /psci
	begin_node(&b, "psci")
	prop_stringlist(&b, "compatible", []string{"arm,psci-1.0", "arm,psci-0.2"})
	prop_string(&b, "method", "hvc")
	end_node(&b)

	// /intc@<gic_dist_base> (ARM GICv3)
	gic_name := fmt.bprintf(name_buf[:], "intc@%x", cfg.gic_dist_base)
	begin_node(&b, gic_name)
	prop_string(&b, "compatible", "arm,gic-v3")
	prop_u32(&b, "#interrupt-cells", 3)
	prop_u32(&b, "#address-cells", 2)
	prop_u32(&b, "#size-cells", 2)
	prop_empty(&b, "interrupt-controller")
	prop_u32(&b, "phandle", PHANDLE_GIC)
	min_rdist_size := u64(num_cpus) * GIC_RDIST_PER_CPU_SIZE
	gic_rdist_size := max(cfg.gic_rdist_size, min_rdist_size)
	prop_u64_array(&b, "reg", []u64{
		cfg.gic_dist_base, cfg.gic_dist_size,
		cfg.gic_rdist_base, gic_rdist_size,
	})
	end_node(&b)

	// /timer (ARMv8 Architectural Timer)
	// 4 interrupts in standard order: sec-phys, nonsec-phys, virt, hyp
	begin_node(&b, "timer")
	prop_string(&b, "compatible", "arm,armv8-timer")
	prop_empty(&b, "always-on")
	prop_u32_array(&b, "interrupts", []u32{
		GIC_PPI, 13, IRQ_TYPE_LEVEL_LOW,             // Secure EL1 physical timer (INTID 29)
		GIC_PPI, cfg.ptimer_ppi, IRQ_TYPE_LEVEL_LOW, // Non-secure EL1 physical timer (INTID 30)
		GIC_PPI, cfg.vtimer_ppi, IRQ_TYPE_LEVEL_LOW, // Virtual timer (INTID 27)
		GIC_PPI, 10, IRQ_TYPE_LEVEL_LOW,             // Hypervisor timer (INTID 26)
	})
	end_node(&b)

	// /apb-pclk (24MHz fixed clock for PL011 AMBA PrimeCell)
	begin_node(&b, "apb-pclk")
	prop_string(&b, "compatible", "fixed-clock")
	prop_u32(&b, "#clock-cells", 0)
	prop_u32(&b, "clock-frequency", 24_000_000)
	prop_string(&b, "clock-output-names", "clk24mhz")
	prop_u32(&b, "phandle", PHANDLE_CLOCK)
	end_node(&b)

	// /pl011@<uart_base>
	uart_name := fmt.bprintf(name_buf[:], "pl011@%x", cfg.uart_base)
	begin_node(&b, uart_name)
	prop_stringlist(&b, "compatible", []string{"arm,pl011", "arm,primecell"})
	prop_u64_array(&b, "reg", []u64{cfg.uart_base, cfg.uart_size})
	prop_u32_array(&b, "interrupts", []u32{GIC_SPI, cfg.uart_spi_irq, IRQ_TYPE_LEVEL_HIGH})
	prop_u32_array(&b, "clocks", []u32{PHANDLE_CLOCK, PHANDLE_CLOCK})
	prop_stringlist(&b, "clock-names", []string{"uartclk", "apb_pclk"})
	end_node(&b)

	// Optional secondary PL011 (/pl011@<uart1_base>) for control / kmsg separation
	if cfg.uart1_size > 0 {
		uart1_name := fmt.bprintf(name_buf[:], "pl011@%x", cfg.uart1_base)
		begin_node(&b, uart1_name)
		prop_stringlist(&b, "compatible", []string{"arm,pl011", "arm,primecell"})
		prop_u64_array(&b, "reg", []u64{cfg.uart1_base, cfg.uart1_size})
		prop_u32_array(&b, "interrupts", []u32{GIC_SPI, cfg.uart1_spi_irq, IRQ_TYPE_LEVEL_HIGH})
		prop_u32_array(&b, "clocks", []u32{PHANDLE_CLOCK, PHANDLE_CLOCK})
		prop_stringlist(&b, "clock-names", []string{"uartclk", "apb_pclk"})
		end_node(&b)
	}

	// Optional tertiary PL011 (/pl011@<uart2_base>) for dokar exec binary control channel
	if cfg.uart2_size > 0 {
		uart2_name := fmt.bprintf(name_buf[:], "pl011@%x", cfg.uart2_base)
		begin_node(&b, uart2_name)
		prop_stringlist(&b, "compatible", []string{"arm,pl011", "arm,primecell"})
		prop_u64_array(&b, "reg", []u64{cfg.uart2_base, cfg.uart2_size})
		prop_u32_array(&b, "interrupts", []u32{GIC_SPI, cfg.uart2_spi_irq, IRQ_TYPE_LEVEL_HIGH})
		prop_u32_array(&b, "clocks", []u32{PHANDLE_CLOCK, PHANDLE_CLOCK})
		prop_stringlist(&b, "clock-names", []string{"uartclk", "apb_pclk"})
		end_node(&b)
	}

	// /virtio_mmio@<base> nodes driven by MMIO_Bus registration
	for dev in cfg.virtio_devices {
		vname := fmt.bprintf(name_buf[:], "virtio_mmio@%x", dev.base)
		begin_node(&b, vname)
		prop_string(&b, "compatible", "virtio,mmio")
		prop_u64_array(&b, "reg", []u64{dev.base, dev.size})
		prop_u32_array(&b, "interrupts", []u32{GIC_SPI, dev.spi_irq, IRQ_TYPE_LEVEL_HIGH})
		prop_empty(&b, "dma-coherent")
		end_node(&b)
	}

	end_node(&b) // end root "/"

	return finish(&b, allocator)
}
