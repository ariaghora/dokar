package snapshot

import "core:crypto/sha2"
import "core:encoding/endian"

SNAPSHOT_MAGIC      :: [8]u8{'D', 'O', 'K', 'A', 'R', 'S', 'N', 'P'}
SNAPSHOT_VERSION    :: u32(4)
MAX_SNAPSHOT_VCPUS  :: 16
NUM_GP_REGS         :: 35
NUM_SIMD_REGS       :: 32
MAX_SYS_REGS        :: 64
MAX_ICC_REGS        :: 16
MAX_GIC_STATE_SIZE  :: 2 * 1024 * 1024

PL011_SNAP_RX_CAP      :: 256
MAX_SNAP_VIRTIO_QUEUES :: 4

SNAP_FLAG_RUN_MODE    :: u64(1 << 0)
SNAP_FLAG_IMAGE_IDLE  :: u64(1 << 1)
SNAP_FLAG_HAS_BLK     :: u64(1 << 2)
SNAP_FLAG_BLK_RO      :: u64(1 << 3)
SNAP_FLAG_BLK_OVERLAY :: u64(1 << 4)
SNAP_FLAG_HAS_NET     :: u64(1 << 5)
SNAP_FLAG_HAS_EXEC    :: u64(1 << 6)
SNAP_FLAG_HAS_BALLOON :: u64(1 << 7)

PL011_SNAP_WIRE_SIZE         :: 48 + PL011_SNAP_RX_CAP
VIRTIO_QUEUE_SNAP_WIRE_SIZE  :: 40
VIRTIO_MMIO_SNAP_WIRE_SIZE   :: 56 + MAX_SNAP_VIRTIO_QUEUES * VIRTIO_QUEUE_SNAP_WIRE_SIZE
DEVICE_META_HEADER_WIRE_SIZE :: 160

SNAPSHOT_HEADER_WIRE_SIZE :: 152
VCPU_SNAPSHOT_WIRE_SIZE   :: 16 + NUM_GP_REGS * 8 + NUM_SIMD_REGS * 16 + 8 + MAX_SYS_REGS * 16 + MAX_ICC_REGS * 16
DEVICE_META_WIRE_SIZE     :: DEVICE_META_HEADER_WIRE_SIZE + 3 * PL011_SNAP_WIRE_SIZE + 3 * VIRTIO_MMIO_SNAP_WIRE_SIZE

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

PL011_Snapshot :: struct {
	present:   u8,
	irq_level: u8,
	rx_len:    u16,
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
	rx_buf:    [PL011_SNAP_RX_CAP]u8,
}

Virtio_Queue_Snapshot :: struct {
	max_size:       u16,
	size:           u16,
	ready:          u8,
	desc_gpa:       u64,
	avail_gpa:      u64,
	used_gpa:       u64,
	last_avail_idx: u16,
	last_used_idx:  u16,
}

Virtio_MMIO_Snapshot :: struct {
	present:             u8,
	irq_level:           u8,
	read_only:           u8,
	device_id:           u32,
	device_features:     u64,
	driver_features:     u64,
	device_features_sel: u32,
	driver_features_sel: u32,
	queue_sel:           u32,
	num_queues:          u32,
	status:              u32,
	interrupt_status:    u32,
	config_generation:   u32,
	queues:              [MAX_SNAP_VIRTIO_QUEUES]Virtio_Queue_Snapshot,
}

Device_Snapshot_Meta :: struct {
	ram_base:               u64,
	dtb_gpa:                u64,
	gic_dist_base:          u64,
	gic_rdist_base:         u64,
	guest_ctrl_base:        u64,
	uart0_base:             u64,
	uart1_base:             u64,
	uart2_base:             u64,
	virtio_blk_base:        u64,
	virtio_net_base:        u64,
	host_cnt_capture:       u64,
	blk_image_size:         u64,
	flags:                  u64,
	guest_ctrl_exit:        u32,
	guest_ctrl_has:         u8,
	net_mac:                [6]u8,
	net_mtu:                u16,
	virtio_balloon_base:    u64,
	balloon_target_pages:   u32,
	balloon_actual_pages:   u32,
	balloon_stats_head_idx: u16,
	balloon_has_stats_buf:  u8,
	uarts:                  [3]PL011_Snapshot,
	virtio_blk:             Virtio_MMIO_Snapshot,
	virtio_net:             Virtio_MMIO_Snapshot,
	virtio_balloon:         Virtio_MMIO_Snapshot,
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
	mem_checksum:     [32]u8,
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
	for i in 0 ..< DEVICE_META_HEADER_WIRE_SIZE {
		dst[i] = 0
	}
	endian.put_u64(dst[0:8], .Little, d.ram_base)
	endian.put_u64(dst[8:16], .Little, d.dtb_gpa)
	endian.put_u64(dst[16:24], .Little, d.gic_dist_base)
	endian.put_u64(dst[24:32], .Little, d.gic_rdist_base)
	endian.put_u64(dst[32:40], .Little, d.guest_ctrl_base)
	endian.put_u64(dst[40:48], .Little, d.uart0_base)
	endian.put_u64(dst[48:56], .Little, d.uart1_base)
	endian.put_u64(dst[56:64], .Little, d.uart2_base)
	endian.put_u64(dst[64:72], .Little, d.virtio_blk_base)
	endian.put_u64(dst[72:80], .Little, d.virtio_net_base)
	endian.put_u64(dst[80:88], .Little, d.host_cnt_capture)
	endian.put_u64(dst[88:96], .Little, d.blk_image_size)
	endian.put_u64(dst[96:104], .Little, d.flags)
	endian.put_u32(dst[104:108], .Little, d.guest_ctrl_exit)
	dst[108] = d.guest_ctrl_has
	copy(dst[109:115], d.net_mac[:])
	endian.put_u16(dst[116:118], .Little, d.net_mtu)
	endian.put_u64(dst[120:128], .Little, d.virtio_balloon_base)
	endian.put_u32(dst[128:132], .Little, d.balloon_target_pages)
	endian.put_u32(dst[132:136], .Little, d.balloon_actual_pages)
	endian.put_u16(dst[136:138], .Little, d.balloon_stats_head_idx)
	dst[138] = d.balloon_has_stats_buf

	pos := DEVICE_META_HEADER_WIRE_SIZE
	for i in 0 ..< 3 {
		write_pl011_wire(dst[pos : pos + PL011_SNAP_WIRE_SIZE], &d.uarts[i])
		pos += PL011_SNAP_WIRE_SIZE
	}
	write_virtio_mmio_wire(dst[pos : pos + VIRTIO_MMIO_SNAP_WIRE_SIZE], &d.virtio_blk)
	pos += VIRTIO_MMIO_SNAP_WIRE_SIZE
	write_virtio_mmio_wire(dst[pos : pos + VIRTIO_MMIO_SNAP_WIRE_SIZE], &d.virtio_net)
	pos += VIRTIO_MMIO_SNAP_WIRE_SIZE
	write_virtio_mmio_wire(dst[pos : pos + VIRTIO_MMIO_SNAP_WIRE_SIZE], &d.virtio_balloon)
}

@(private)
read_device_meta_wire :: proc(src: []u8, d: ^Device_Snapshot_Meta) -> Snapshot_Error {
	d^ = {}
	d.ram_base, _ = endian.get_u64(src[0:8], .Little)
	d.dtb_gpa, _ = endian.get_u64(src[8:16], .Little)
	d.gic_dist_base, _ = endian.get_u64(src[16:24], .Little)
	d.gic_rdist_base, _ = endian.get_u64(src[24:32], .Little)
	d.guest_ctrl_base, _ = endian.get_u64(src[32:40], .Little)
	d.uart0_base, _ = endian.get_u64(src[40:48], .Little)
	d.uart1_base, _ = endian.get_u64(src[48:56], .Little)
	d.uart2_base, _ = endian.get_u64(src[56:64], .Little)
	d.virtio_blk_base, _ = endian.get_u64(src[64:72], .Little)
	d.virtio_net_base, _ = endian.get_u64(src[72:80], .Little)
	d.host_cnt_capture, _ = endian.get_u64(src[80:88], .Little)
	d.blk_image_size, _ = endian.get_u64(src[88:96], .Little)
	d.flags, _ = endian.get_u64(src[96:104], .Little)
	d.guest_ctrl_exit, _ = endian.get_u32(src[104:108], .Little)
	d.guest_ctrl_has = src[108]
	copy(d.net_mac[:], src[109:115])
	d.net_mtu, _ = endian.get_u16(src[116:118], .Little)
	d.virtio_balloon_base, _ = endian.get_u64(src[120:128], .Little)
	d.balloon_target_pages, _ = endian.get_u32(src[128:132], .Little)
	d.balloon_actual_pages, _ = endian.get_u32(src[132:136], .Little)
	d.balloon_stats_head_idx, _ = endian.get_u16(src[136:138], .Little)
	d.balloon_has_stats_buf = src[138]

	pos := DEVICE_META_HEADER_WIRE_SIZE
	for i in 0 ..< 3 {
		if err := read_pl011_wire(src[pos : pos + PL011_SNAP_WIRE_SIZE], &d.uarts[i]); err != .None {
			return err
		}
		pos += PL011_SNAP_WIRE_SIZE
	}
	if err := read_virtio_mmio_wire(src[pos : pos + VIRTIO_MMIO_SNAP_WIRE_SIZE], &d.virtio_blk); err != .None {
		return err
	}
	pos += VIRTIO_MMIO_SNAP_WIRE_SIZE
	if err := read_virtio_mmio_wire(src[pos : pos + VIRTIO_MMIO_SNAP_WIRE_SIZE], &d.virtio_net); err != .None {
		return err
	}
	pos += VIRTIO_MMIO_SNAP_WIRE_SIZE
	if err := read_virtio_mmio_wire(src[pos : pos + VIRTIO_MMIO_SNAP_WIRE_SIZE], &d.virtio_balloon); err != .None {
		return err
	}
	return .None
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
	copy(buf[88:120], hdr.mem_checksum[:])

	hdr.header_checksum = sha256_bytes(buf[0:120])
	copy(buf[120:152], hdr.header_checksum[:])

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
	copy(hdr.header_checksum[:], data[120:152])
	expected_hdr_hash := sha256_bytes(data[0:120])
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
	copy(hdr.mem_checksum[:], data[88:120])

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
		if out.vcpus[i].vcpu_idx != i {
			out^ = {}
			return .Corrupt_Header
		}
		for j in u32(0) ..< out.vcpus[i].sys_reg_count {
			if !is_allowed_sys_reg(out.vcpus[i].sys_regs[j].id) {
				out^ = {}
				return .Corrupt_Header
			}
		}
		for j in u32(0) ..< out.vcpus[i].icc_reg_count {
			if !is_allowed_icc_reg(out.vcpus[i].icc_regs[j].id) {
				out^ = {}
				return .Corrupt_Header
			}
		}
		pos += VCPU_SNAPSHOT_WIRE_SIZE
	}
	if out.vcpus[0].online == 0 {
		out^ = {}
		return .Corrupt_Header
	}
	if err := read_device_meta_wire(payload[pos : pos + DEVICE_META_WIRE_SIZE], &out.device_meta); err != .None {
		out^ = {}
		return err
	}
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

@(private)
write_pl011_wire :: proc(dst: []u8, u: ^PL011_Snapshot) {
	for i in 0 ..< PL011_SNAP_WIRE_SIZE {
		dst[i] = 0
	}
	rx_len := min(int(u.rx_len), PL011_SNAP_RX_CAP)
	dst[0] = u.present
	dst[1] = u.irq_level
	endian.put_u16(dst[2:4], .Little, u16(rx_len))
	endian.put_u32(dst[4:8], .Little, u.rsr)
	endian.put_u32(dst[8:12], .Little, u.ilpr)
	endian.put_u32(dst[12:16], .Little, u.ibrd)
	endian.put_u32(dst[16:20], .Little, u.fbrd)
	endian.put_u32(dst[20:24], .Little, u.lcr_h)
	endian.put_u32(dst[24:28], .Little, u.cr)
	endian.put_u32(dst[28:32], .Little, u.ifls)
	endian.put_u32(dst[32:36], .Little, u.imsc)
	endian.put_u32(dst[36:40], .Little, u.ris)
	endian.put_u32(dst[40:44], .Little, u.dmacr)
	if rx_len > 0 {
		copy(dst[48 : 48 + rx_len], u.rx_buf[:rx_len])
	}
}

@(private)
read_pl011_wire :: proc(src: []u8, u: ^PL011_Snapshot) -> Snapshot_Error {
	u^ = {}
	u.present = src[0]
	u.irq_level = src[1]
	u.rx_len, _ = endian.get_u16(src[2:4], .Little)
	if int(u.rx_len) > PL011_SNAP_RX_CAP {
		return .Corrupt_Header
	}
	u.rsr, _ = endian.get_u32(src[4:8], .Little)
	u.ilpr, _ = endian.get_u32(src[8:12], .Little)
	u.ibrd, _ = endian.get_u32(src[12:16], .Little)
	u.fbrd, _ = endian.get_u32(src[16:20], .Little)
	u.lcr_h, _ = endian.get_u32(src[20:24], .Little)
	u.cr, _ = endian.get_u32(src[24:28], .Little)
	u.ifls, _ = endian.get_u32(src[28:32], .Little)
	u.imsc, _ = endian.get_u32(src[32:36], .Little)
	u.ris, _ = endian.get_u32(src[36:40], .Little)
	u.dmacr, _ = endian.get_u32(src[40:44], .Little)
	if u.rx_len > 0 {
		copy(u.rx_buf[:u.rx_len], src[48 : 48 + int(u.rx_len)])
	}
	return .None
}

@(private)
write_virtio_mmio_wire :: proc(dst: []u8, v: ^Virtio_MMIO_Snapshot) {
	for i in 0 ..< VIRTIO_MMIO_SNAP_WIRE_SIZE {
		dst[i] = 0
	}
	dst[0] = v.present
	dst[1] = v.irq_level
	dst[2] = v.read_only
	endian.put_u32(dst[4:8], .Little, v.device_id)
	endian.put_u64(dst[8:16], .Little, v.device_features)
	endian.put_u64(dst[16:24], .Little, v.driver_features)
	endian.put_u32(dst[24:28], .Little, v.device_features_sel)
	endian.put_u32(dst[28:32], .Little, v.driver_features_sel)
	endian.put_u32(dst[32:36], .Little, v.queue_sel)
	endian.put_u32(dst[36:40], .Little, v.num_queues)
	endian.put_u32(dst[40:44], .Little, v.status)
	endian.put_u32(dst[44:48], .Little, v.interrupt_status)
	endian.put_u32(dst[48:52], .Little, v.config_generation)

	off := 56
	for i in 0 ..< MAX_SNAP_VIRTIO_QUEUES {
		q := &v.queues[i]
		endian.put_u16(dst[off : off + 2], .Little, q.max_size)
		endian.put_u16(dst[off + 2 : off + 4], .Little, q.size)
		dst[off + 4] = q.ready
		endian.put_u64(dst[off + 8 : off + 16], .Little, q.desc_gpa)
		endian.put_u64(dst[off + 16 : off + 24], .Little, q.avail_gpa)
		endian.put_u64(dst[off + 24 : off + 32], .Little, q.used_gpa)
		endian.put_u16(dst[off + 32 : off + 34], .Little, q.last_avail_idx)
		endian.put_u16(dst[off + 34 : off + 36], .Little, q.last_used_idx)
		off += VIRTIO_QUEUE_SNAP_WIRE_SIZE
	}
}

@(private)
read_virtio_mmio_wire :: proc(src: []u8, v: ^Virtio_MMIO_Snapshot) -> Snapshot_Error {
	v^ = {}
	v.present = src[0]
	v.irq_level = src[1]
	v.read_only = src[2]
	v.device_id, _ = endian.get_u32(src[4:8], .Little)
	v.device_features, _ = endian.get_u64(src[8:16], .Little)
	v.driver_features, _ = endian.get_u64(src[16:24], .Little)
	v.device_features_sel, _ = endian.get_u32(src[24:28], .Little)
	v.driver_features_sel, _ = endian.get_u32(src[28:32], .Little)
	v.queue_sel, _ = endian.get_u32(src[32:36], .Little)
	v.num_queues, _ = endian.get_u32(src[36:40], .Little)
	if v.num_queues > MAX_SNAP_VIRTIO_QUEUES {
		return .Corrupt_Header
	}
	v.status, _ = endian.get_u32(src[40:44], .Little)
	v.interrupt_status, _ = endian.get_u32(src[44:48], .Little)
	v.config_generation, _ = endian.get_u32(src[48:52], .Little)

	off := 56
	for i in 0 ..< MAX_SNAP_VIRTIO_QUEUES {
		q := &v.queues[i]
		q.max_size, _ = endian.get_u16(src[off : off + 2], .Little)
		q.size, _ = endian.get_u16(src[off + 2 : off + 4], .Little)
		q.ready = src[off + 4]
		q.desc_gpa, _ = endian.get_u64(src[off + 8 : off + 16], .Little)
		q.avail_gpa, _ = endian.get_u64(src[off + 16 : off + 24], .Little)
		q.used_gpa, _ = endian.get_u64(src[off + 24 : off + 32], .Little)
		q.last_avail_idx, _ = endian.get_u16(src[off + 32 : off + 34], .Little)
		q.last_used_idx, _ = endian.get_u16(src[off + 34 : off + 36], .Little)
		off += VIRTIO_QUEUE_SNAP_WIRE_SIZE
	}
	return .None
}
