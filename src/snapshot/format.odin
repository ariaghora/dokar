package snapshot

import "core:crypto/sha2"
import "core:encoding/endian"

SNAPSHOT_MAGIC      :: [8]u8{'D', 'O', 'K', 'A', 'R', 'S', 'N', 'P'}
SNAPSHOT_VERSION    :: u32(1)
MAX_SNAPSHOT_VCPUS  :: 16
NUM_GP_REGS         :: 35
NUM_SIMD_REGS       :: 32
MAX_SYS_REGS        :: 64
MAX_ICC_REGS        :: 16
MAX_GIC_STATE_SIZE  :: 2 * 1024 * 1024

SNAPSHOT_HEADER_WIRE_SIZE :: 120
VCPU_SNAPSHOT_WIRE_SIZE   :: 16 + NUM_GP_REGS * 8 + NUM_SIMD_REGS * 16 + 8 + MAX_SYS_REGS * 16 + MAX_ICC_REGS * 16
DEVICE_META_WIRE_SIZE     :: 128

Snapshot_Error :: enum {
	None,
	Invalid_Argument,
	IO_Error,
	HV_Error,
	Invalid_Magic,
	Unsupported_Version,
	Checksum_Mismatch,
	Corrupt_Header,
	Truncated,
	Mmap_Failed,
	GIC_Unavailable,
}

Sys_Reg_Entry :: struct {
	id:    u16,
	_pad:  [6]u8,
	value: u64,
}

VCPU_Snapshot :: struct {
	vcpu_idx:      u32,
	online:        u8,
	vtimer_masked: u8,
	pending_irq:   u8,
	pending_fiq:   u8,
	vtimer_offset: u64,
	gp_regs:       [NUM_GP_REGS]u64,
	simd_regs:     [NUM_SIMD_REGS][16]u8,
	sys_reg_count: u32,
	icc_reg_count: u32,
	sys_regs:      [MAX_SYS_REGS]Sys_Reg_Entry,
	icc_regs:      [MAX_ICC_REGS]Sys_Reg_Entry,
}

Device_Snapshot_Meta :: struct {
	ram_base:                u64,
	dtb_gpa:                 u64,
	guest_ctrl_base:         u64,
	uart0_base:              u64,
	uart1_base:              u64,
	virtio_blk_base:         u64,
	virtio_blk_queue_desc:   u64,
	virtio_blk_queue_driver: u64,
	virtio_blk_queue_device: u64,
	virtio_blk_last_avail:   u16,
	virtio_blk_queue_num:    u16,
	virtio_blk_status:       u32,
	virtio_blk_features:     u64,
	uart0_imsc:              u32,
	uart0_cr:                u32,
	uart1_imsc:              u32,
	uart1_cr:                u32,
	snapshot_trigger_gpa:    u64,
	flags:                   u64,
}

Snapshot_Header :: struct {
	magic:            [8]u8,
	version:          u32,
	header_size:      u32,
	page_size:        u32,
	vcpu_count:       u32,
	ram_size:         u64,
	nonzero_pages:    u64,
	gic_state_size:   u32,
	device_meta_size: u32,
	payload_size:     u64,
	payload_checksum: [32]u8,
	header_checksum:  [32]u8,
}

Snapshot_Meta :: struct {
	header:      Snapshot_Header,
	vcpus:       [MAX_SNAPSHOT_VCPUS]VCPU_Snapshot,
	device_meta: Device_Snapshot_Meta,
	gic_state:   []u8,
}

@(private)
HEX_DIGITS :: "0123456789abcdef"

// Zero-allocation deterministic SHA-256 hex cache key for a VM snapshot.
compute_snapshot_key :: proc(kernel_hash, rootfs_digest: string, mem_mib: u64, vcpu_count: u32) -> [64]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)

	domain := "dokar-snap-v1\x00"
	sha2.update(&ctx, transmute([]u8)domain)

	len_buf: [8]u8
	endian.put_u64(len_buf[:], .Little, u64(len(kernel_hash)))
	sha2.update(&ctx, len_buf[:])
	sha2.update(&ctx, transmute([]u8)kernel_hash)

	endian.put_u64(len_buf[:], .Little, u64(len(rootfs_digest)))
	sha2.update(&ctx, len_buf[:])
	sha2.update(&ctx, transmute([]u8)rootfs_digest)

	endian.put_u64(len_buf[:], .Little, mem_mib)
	sha2.update(&ctx, len_buf[:])

	vcpu_buf: [4]u8
	endian.put_u32(vcpu_buf[:], .Little, vcpu_count)
	sha2.update(&ctx, vcpu_buf[:])

	digest: [32]u8
	sha2.final(&ctx, digest[:])

	out: [64]u8
	hex := HEX_DIGITS
	for b, i in digest {
		out[i * 2] = hex[b >> 4]
		out[i * 2 + 1] = hex[b & 0x0F]
	}
	return out
}

@(private)
sha256_bytes :: proc(data: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	return digest
}

@(private)
write_vcpu_wire :: proc(dst: []u8, v: ^VCPU_Snapshot) {
	off := 0
	endian.put_u32(dst[off : off + 4], .Little, v.vcpu_idx)
	dst[off + 4] = v.online
	dst[off + 5] = v.vtimer_masked
	dst[off + 6] = v.pending_irq
	dst[off + 7] = v.pending_fiq
	endian.put_u64(dst[off + 8 : off + 16], .Little, v.vtimer_offset)
	off += 16

	for r in 0 ..< NUM_GP_REGS {
		endian.put_u64(dst[off : off + 8], .Little, v.gp_regs[r])
		off += 8
	}
	for q in 0 ..< NUM_SIMD_REGS {
		copy(dst[off : off + 16], v.simd_regs[q][:])
		off += 16
	}
	endian.put_u32(dst[off : off + 4], .Little, v.sys_reg_count)
	endian.put_u32(dst[off + 4 : off + 8], .Little, v.icc_reg_count)
	off += 8

	for i in 0 ..< MAX_SYS_REGS {
		endian.put_u16(dst[off : off + 2], .Little, v.sys_regs[i].id)
		for p in 2 ..< 8 {
			dst[off + p] = 0
		}
		endian.put_u64(dst[off + 8 : off + 16], .Little, v.sys_regs[i].value)
		off += 16
	}
	for i in 0 ..< MAX_ICC_REGS {
		endian.put_u16(dst[off : off + 2], .Little, v.icc_regs[i].id)
		for p in 2 ..< 8 {
			dst[off + p] = 0
		}
		endian.put_u64(dst[off + 8 : off + 16], .Little, v.icc_regs[i].value)
		off += 16
	}
}

@(private)
read_vcpu_wire :: proc(src: []u8, v: ^VCPU_Snapshot) -> Snapshot_Error {
	v^ = {}
	off := 0
	v.vcpu_idx, _ = endian.get_u32(src[off : off + 4], .Little)
	v.online = src[off + 4]
	v.vtimer_masked = src[off + 5]
	v.pending_irq = src[off + 6]
	v.pending_fiq = src[off + 7]
	v.vtimer_offset, _ = endian.get_u64(src[off + 8 : off + 16], .Little)
	off += 16

	for r in 0 ..< NUM_GP_REGS {
		v.gp_regs[r], _ = endian.get_u64(src[off : off + 8], .Little)
		off += 8
	}
	for q in 0 ..< NUM_SIMD_REGS {
		copy(v.simd_regs[q][:], src[off : off + 16])
		off += 16
	}
	v.sys_reg_count, _ = endian.get_u32(src[off : off + 4], .Little)
	v.icc_reg_count, _ = endian.get_u32(src[off + 4 : off + 8], .Little)
	off += 8
	if v.sys_reg_count > MAX_SYS_REGS || v.icc_reg_count > MAX_ICC_REGS {
		return .Corrupt_Header
	}

	for i in 0 ..< MAX_SYS_REGS {
		v.sys_regs[i].id, _ = endian.get_u16(src[off : off + 2], .Little)
		v.sys_regs[i].value, _ = endian.get_u64(src[off + 8 : off + 16], .Little)
		off += 16
	}
	for i in 0 ..< MAX_ICC_REGS {
		v.icc_regs[i].id, _ = endian.get_u16(src[off : off + 2], .Little)
		v.icc_regs[i].value, _ = endian.get_u64(src[off + 8 : off + 16], .Little)
		off += 16
	}
	return .None
}

@(private)
write_device_meta_wire :: proc(dst: []u8, d: ^Device_Snapshot_Meta) {
	endian.put_u64(dst[0:8], .Little, d.ram_base)
	endian.put_u64(dst[8:16], .Little, d.dtb_gpa)
	endian.put_u64(dst[16:24], .Little, d.guest_ctrl_base)
	endian.put_u64(dst[24:32], .Little, d.uart0_base)
	endian.put_u64(dst[32:40], .Little, d.uart1_base)
	endian.put_u64(dst[40:48], .Little, d.virtio_blk_base)
	endian.put_u64(dst[48:56], .Little, d.virtio_blk_queue_desc)
	endian.put_u64(dst[56:64], .Little, d.virtio_blk_queue_driver)
	endian.put_u64(dst[64:72], .Little, d.virtio_blk_queue_device)
	endian.put_u16(dst[72:74], .Little, d.virtio_blk_last_avail)
	endian.put_u16(dst[74:76], .Little, d.virtio_blk_queue_num)
	endian.put_u32(dst[76:80], .Little, d.virtio_blk_status)
	endian.put_u64(dst[80:88], .Little, d.virtio_blk_features)
	endian.put_u32(dst[88:92], .Little, d.uart0_imsc)
	endian.put_u32(dst[92:96], .Little, d.uart0_cr)
	endian.put_u32(dst[96:100], .Little, d.uart1_imsc)
	endian.put_u32(dst[100:104], .Little, d.uart1_cr)
	endian.put_u64(dst[104:112], .Little, d.snapshot_trigger_gpa)
	endian.put_u64(dst[112:120], .Little, d.flags)
	endian.put_u64(dst[120:128], .Little, 0)
}

@(private)
read_device_meta_wire :: proc(src: []u8, d: ^Device_Snapshot_Meta) {
	d^ = {}
	d.ram_base, _ = endian.get_u64(src[0:8], .Little)
	d.dtb_gpa, _ = endian.get_u64(src[8:16], .Little)
	d.guest_ctrl_base, _ = endian.get_u64(src[16:24], .Little)
	d.uart0_base, _ = endian.get_u64(src[24:32], .Little)
	d.uart1_base, _ = endian.get_u64(src[32:40], .Little)
	d.virtio_blk_base, _ = endian.get_u64(src[40:48], .Little)
	d.virtio_blk_queue_desc, _ = endian.get_u64(src[48:56], .Little)
	d.virtio_blk_queue_driver, _ = endian.get_u64(src[56:64], .Little)
	d.virtio_blk_queue_device, _ = endian.get_u64(src[64:72], .Little)
	d.virtio_blk_last_avail, _ = endian.get_u16(src[72:74], .Little)
	d.virtio_blk_queue_num, _ = endian.get_u16(src[74:76], .Little)
	d.virtio_blk_status, _ = endian.get_u32(src[76:80], .Little)
	d.virtio_blk_features, _ = endian.get_u64(src[80:88], .Little)
	d.uart0_imsc, _ = endian.get_u32(src[88:92], .Little)
	d.uart0_cr, _ = endian.get_u32(src[92:96], .Little)
	d.uart1_imsc, _ = endian.get_u32(src[96:100], .Little)
	d.uart1_cr, _ = endian.get_u32(src[100:104], .Little)
	d.snapshot_trigger_gpa, _ = endian.get_u64(src[104:112], .Little)
	d.flags, _ = endian.get_u64(src[112:120], .Little)
}

// Serializes Snapshot_Meta into a self-verifying little-endian binary blob.
encode_snapshot_meta :: proc(meta: ^Snapshot_Meta, allocator := context.allocator) -> ([]u8, Snapshot_Error) {
	if meta == nil {
		return nil, .Invalid_Argument
	}
	vcpu_count := meta.header.vcpu_count
	if vcpu_count == 0 || vcpu_count > MAX_SNAPSHOT_VCPUS {
		return nil, .Invalid_Argument
	}
	if len(meta.gic_state) > MAX_GIC_STATE_SIZE {
		return nil, .Invalid_Argument
	}
	for i in u32(0) ..< vcpu_count {
		if meta.vcpus[i].sys_reg_count > MAX_SYS_REGS || meta.vcpus[i].icc_reg_count > MAX_ICC_REGS {
			return nil, .Invalid_Argument
		}
	}

	payload_size := u64(vcpu_count) * u64(VCPU_SNAPSHOT_WIRE_SIZE) + u64(DEVICE_META_WIRE_SIZE) + u64(len(meta.gic_state))
	total_size := SNAPSHOT_HEADER_WIRE_SIZE + int(payload_size)
	buf := make([]u8, total_size, allocator)

	pos := SNAPSHOT_HEADER_WIRE_SIZE
	for i in u32(0) ..< vcpu_count {
		write_vcpu_wire(buf[pos : pos + VCPU_SNAPSHOT_WIRE_SIZE], &meta.vcpus[i])
		pos += VCPU_SNAPSHOT_WIRE_SIZE
	}
	write_device_meta_wire(buf[pos : pos + DEVICE_META_WIRE_SIZE], &meta.device_meta)
	pos += DEVICE_META_WIRE_SIZE
	if len(meta.gic_state) > 0 {
		copy(buf[pos : pos + len(meta.gic_state)], meta.gic_state)
		pos += len(meta.gic_state)
	}

	payload_hash := sha256_bytes(buf[SNAPSHOT_HEADER_WIRE_SIZE:total_size])

	hdr := &meta.header
	hdr.magic = SNAPSHOT_MAGIC
	hdr.version = SNAPSHOT_VERSION
	hdr.header_size = SNAPSHOT_HEADER_WIRE_SIZE
	if hdr.page_size == 0 {
		hdr.page_size = PAGE_SIZE
	}
	hdr.gic_state_size = u32(len(meta.gic_state))
	hdr.device_meta_size = DEVICE_META_WIRE_SIZE
	hdr.payload_size = payload_size
	hdr.payload_checksum = payload_hash

	copy(buf[0:8], hdr.magic[:])
	endian.put_u32(buf[8:12], .Little, hdr.version)
	endian.put_u32(buf[12:16], .Little, hdr.header_size)
	endian.put_u32(buf[16:20], .Little, hdr.page_size)
	endian.put_u32(buf[20:24], .Little, hdr.vcpu_count)
	endian.put_u64(buf[24:32], .Little, hdr.ram_size)
	endian.put_u64(buf[32:40], .Little, hdr.nonzero_pages)
	endian.put_u32(buf[40:44], .Little, hdr.gic_state_size)
	endian.put_u32(buf[44:48], .Little, hdr.device_meta_size)
	endian.put_u64(buf[48:56], .Little, hdr.payload_size)
	copy(buf[56:88], hdr.payload_checksum[:])

	hdr.header_checksum = sha256_bytes(buf[0:88])
	copy(buf[88:120], hdr.header_checksum[:])

	return buf, .None
}

// Validates magic, version, header/payload SHA-256 checksums, and decodes Snapshot_Meta.
decode_snapshot_meta :: proc(data: []u8, out: ^Snapshot_Meta, allocator := context.allocator) -> Snapshot_Error {
	if out == nil {
		return .Invalid_Argument
	}
	snapshot_meta_destroy(out, allocator)
	out^ = {}

	if len(data) < SNAPSHOT_HEADER_WIRE_SIZE {
		return .Truncated
	}

	hdr: Snapshot_Header
	copy(hdr.magic[:], data[0:8])
	if hdr.magic != SNAPSHOT_MAGIC {
		return .Invalid_Magic
	}
	hdr.version, _ = endian.get_u32(data[8:12], .Little)
	if hdr.version != SNAPSHOT_VERSION {
		return .Unsupported_Version
	}
	copy(hdr.header_checksum[:], data[88:120])
	expected_hdr_hash := sha256_bytes(data[0:88])
	if hdr.header_checksum != expected_hdr_hash {
		return .Checksum_Mismatch
	}

	hdr.header_size, _ = endian.get_u32(data[12:16], .Little)
	hdr.page_size, _ = endian.get_u32(data[16:20], .Little)
	hdr.vcpu_count, _ = endian.get_u32(data[20:24], .Little)
	hdr.ram_size, _ = endian.get_u64(data[24:32], .Little)
	hdr.nonzero_pages, _ = endian.get_u64(data[32:40], .Little)
	hdr.gic_state_size, _ = endian.get_u32(data[40:44], .Little)
	hdr.device_meta_size, _ = endian.get_u32(data[44:48], .Little)
	hdr.payload_size, _ = endian.get_u64(data[48:56], .Little)
	copy(hdr.payload_checksum[:], data[56:88])

	if hdr.header_size != SNAPSHOT_HEADER_WIRE_SIZE ||
	   hdr.page_size != PAGE_SIZE ||
	   hdr.vcpu_count == 0 ||
	   hdr.vcpu_count > MAX_SNAPSHOT_VCPUS ||
	   hdr.gic_state_size > MAX_GIC_STATE_SIZE ||
	   hdr.device_meta_size != DEVICE_META_WIRE_SIZE {
		return .Corrupt_Header
	}

	expected_payload_size := u64(hdr.vcpu_count) * u64(VCPU_SNAPSHOT_WIRE_SIZE) + u64(DEVICE_META_WIRE_SIZE) + u64(hdr.gic_state_size)
	if hdr.payload_size != expected_payload_size {
		return .Corrupt_Header
	}

	avail_payload := len(data) - SNAPSHOT_HEADER_WIRE_SIZE
	if u64(avail_payload) < hdr.payload_size {
		return .Truncated
	}
	if u64(avail_payload) != hdr.payload_size {
		return .Corrupt_Header
	}

	payload := data[SNAPSHOT_HEADER_WIRE_SIZE:]
	if sha256_bytes(payload) != hdr.payload_checksum {
		return .Checksum_Mismatch
	}

	out.header = hdr
	pos := 0
	for i in u32(0) ..< hdr.vcpu_count {
		if err := read_vcpu_wire(payload[pos : pos + VCPU_SNAPSHOT_WIRE_SIZE], &out.vcpus[i]); err != .None {
			out^ = {}
			return err
		}
		pos += VCPU_SNAPSHOT_WIRE_SIZE
	}
	read_device_meta_wire(payload[pos : pos + DEVICE_META_WIRE_SIZE], &out.device_meta)
	pos += DEVICE_META_WIRE_SIZE

	if hdr.gic_state_size > 0 {
		out.gic_state = make([]u8, int(hdr.gic_state_size), allocator)
		copy(out.gic_state, payload[pos : pos + int(hdr.gic_state_size)])
	}
	return .None
}

snapshot_meta_destroy :: proc(meta: ^Snapshot_Meta, allocator := context.allocator) {
	delete(meta.gic_state, allocator)
	meta.gic_state = nil
}
