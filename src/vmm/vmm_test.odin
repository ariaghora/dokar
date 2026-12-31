package vmm

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../device"
import "../fdt"
import "../net"
import "../virtio"

@(private)
split_nul_records :: proc(payload: []u8, allocator := context.allocator) -> [dynamic]string {
	recs := make([dynamic]string, 0, 16, allocator)
	start := 0
	for i := 0; i < len(payload); i += 1 {
		if payload[i] == 0 {
			append(&recs, string(payload[start:i]))
			start = i + 1
		}
	}
	return recs
}

@(private)
fail_clone_exdev :: proc "c" (src: cstring, dst: cstring, flags: u32) -> c.int {
	return -1
}

@(test)
test_build_run_cfg_payload_encodes_docker_runtime_fields :: proc(t: ^testing.T) {
	envs := [?]string{"FOO=bar", "INHERITED=ok"}
	cmd := [?]string{"hello-ep"}
	cfg := Boot_Config{
		read_only      = false,
		use_overlay    = true,
		enable_net     = true,
		workdir        = "/tmp",
		hostname       = "mybox",
		entrypoint     = "/bin/echo",
		has_entrypoint = true,
		uid            = 1000,
		has_uid        = true,
		gid            = 1000,
		has_gid        = true,
		envs           = envs[:],
		command        = cmd[:],
	}

	payload, ok1 := build_run_cfg_payload(cfg, false, 24, 80, context.allocator, 1_766_367_844, 123_456_789)
	testing.expect(t, ok1, "build_run_cfg_payload succeeds")
	defer delete(payload)

	recs := split_nul_records(payload)
	defer delete(recs)

	expected := [?]string{
		"MODE=run",
		"ROOT=/dev/vda",
		"RO=0",
		"OVERLAY=1",
		"NET=1",
		"TIME_SEC=1766367844",
		"TIME_NSEC=123456789",
		"TTY=0",
		"ROWS=24",
		"COLS=80",
		"WORKDIR=/tmp",
		"HOSTNAME=mybox",
		"UID=1000",
		"GID=1000",
		"ENV=FOO=bar",
		"ENV=INHERITED=ok",
		"ARG=/bin/echo",
		"ARG=hello-ep",
	}
	testing.expect_value(t, len(recs), len(expected))
	if len(recs) == len(expected) {
		for exp, i in expected {
			testing.expect_value(t, recs[i], exp)
		}
	}

	// Empty --entrypoint "" clears entrypoint; strict read_only disables overlay; enable_net=false emits NET=0.
	cmd2 := [?]string{"echo", "hi"}
	cfg2 := Boot_Config{
		read_only      = true,
		use_overlay    = true,
		enable_net     = false,
		entrypoint     = "",
		has_entrypoint = true,
		command        = cmd2[:],
	}
	payload2, ok2 := build_run_cfg_payload(cfg2, true, 40, 120, context.allocator, 0, 0)
	testing.expect(t, ok2, "build_run_cfg_payload2 succeeds")
	defer delete(payload2)

	recs2 := split_nul_records(payload2)
	defer delete(recs2)

	expected2 := [?]string{
		"MODE=run",
		"ROOT=/dev/vda",
		"RO=1",
		"OVERLAY=0",
		"NET=0",
		"TTY=1",
		"ROWS=40",
		"COLS=120",
		"ARG=echo",
		"ARG=hi",
	}
	testing.expect_value(t, len(recs2), len(expected2))
	if len(recs2) == len(expected2) {
		for exp, i in expected2 {
			testing.expect_value(t, recs2[i], exp)
		}
	}
}

@(test)
test_ephemeral_clone_isolates_writes_and_cleans_up :: proc(t: ^testing.T) {
	tag := fmt.aprintf("dokar-test-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(tag)
	base_dir := fmt.aprintf("/tmp/%s", tag)
	defer delete(base_dir)
	run_dir := fmt.aprintf("%s/run", base_dir)
	defer delete(run_dir)
	src_path := fmt.aprintf("%s/base.img", base_dir)
	defer delete(src_path)

	_ = os.make_directory(base_dir)
	defer {
		_ = os.remove(src_path)
		_ = os.remove(run_dir)
		_ = os.remove(base_dir)
	}

	orig := "BASE_ROOTFS_BYTES_0123456789"
	w_err := os.write_entire_file(src_path, transmute([]u8)orig)
	testing.expect(t, w_err == nil, "write temp base image")

	ephem, ok := ephemeral_prepare_with(src_path, run_dir, clonefile, false)
	testing.expect(t, ok, "ephemeral_prepare_with succeeds")
	testing.expect_value(t, ephem.is_clone, true)
	testing.expect_value(t, ephem.use_overlay, false)
	testing.expect(t, ephem.path != src_path, "clone path must differ from base path")
	testing.expect(t, os.is_file(ephem.path), "clone file must exist")

	clone_path_copy := strings.clone(ephem.path)
	defer delete(clone_path_copy)

	// Verify clone initially contains exact base bytes.
	clone_before, rb_err := os.read_entire_file(ephem.path, context.allocator)
	testing.expect(t, rb_err == nil, "read initial clone bytes")
	defer delete(clone_before)
	testing.expect_value(t, string(clone_before), orig)

	// Mutating clone must not modify the base image.
	mutated := "MUTATED_EPHEMERAL_BYTES_XXXX"
	mw_err := os.write_entire_file(ephem.path, transmute([]u8)mutated)
	testing.expect(t, mw_err == nil, "mutate ephemeral clone")

	src_after, r_err := os.read_entire_file(src_path, context.allocator)
	testing.expect(t, r_err == nil, "read base image after clone mutation")
	defer delete(src_after)
	testing.expect_value(t, string(src_after), orig)

	// Cleanup must delete the ephemeral clone while leaving base untouched.
	ephemeral_cleanup(&ephem)
	testing.expect(t, !os.is_file(clone_path_copy), "cleanup must delete ephemeral clone")
	testing.expect(t, os.is_file(src_path), "cleanup must not delete base image")
}

@(test)
test_ephemeral_fallback_to_overlay_when_clone_fails :: proc(t: ^testing.T) {
	tag := fmt.aprintf("dokar-fallback-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(tag)
	src_path := fmt.aprintf("/tmp/%s.img", tag)
	defer delete(src_path)

	orig := "IMMUTABLE_BASE"
	w_err := os.write_entire_file(src_path, transmute([]u8)orig)
	testing.expect(t, w_err == nil, "write temp base image")
	defer _ = os.remove(src_path)

	ephem, ok := ephemeral_prepare_with(src_path, "/tmp", fail_clone_exdev, false)
	testing.expect(t, ok, "fallback must succeed")
	testing.expect_value(t, ephem.is_clone, false)
	testing.expect_value(t, ephem.use_overlay, true)
	testing.expect_value(t, ephem.path, src_path)

	ephemeral_cleanup(&ephem)
	testing.expect(t, os.is_file(src_path), "cleanup of overlay fallback must never delete base image")
}

@(test)
test_persistent_cow_clone_survives_cleanup_and_isolates_base :: proc(t: ^testing.T) {
	tag := fmt.aprintf("dokar-persist-cow-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(tag)
	src_path := fmt.aprintf("/tmp/%s-base.img", tag)
	defer delete(src_path)
	dst_dir := fmt.aprintf("/tmp/%s-container", tag)
	defer delete(dst_dir)
	dst_path := fmt.aprintf("%s/rootfs.img", dst_dir)
	defer delete(dst_path)

	orig := "IMMUTABLE_BASE_ROOTFS"
	testing.expect(t, os.write_entire_file(src_path, transmute([]u8)orig) == nil, "write base image")
	defer _ = os.remove(src_path)
	defer _ = os.remove_all(dst_dir)

	ephem, ok := clone_rootfs_to_path_with(src_path, dst_path, clonefile)
	testing.expect(t, ok, "clone_rootfs_to_path_with succeeds")
	testing.expect_value(t, ephem.is_clone, true)
	testing.expect_value(t, ephem.persistent, true)
	testing.expect_value(t, ephem.use_overlay, false)
	testing.expect_value(t, ephem.path, dst_path)
	testing.expect(t, os.is_file(dst_path), "cloned rootfs exists")

	// Mutate clone and verify base image stays immutable.
	mutated := "CONTAINER_WRITE_12345"
	testing.expect(t, os.write_entire_file(dst_path, transmute([]u8)mutated) == nil, "mutate clone")
	base_after, berr := os.read_entire_file(src_path, context.allocator)
	testing.expect(t, berr == nil && string(base_after) == orig, "base image stays immutable")
	delete(base_after)

	// ephemeral_cleanup must NOT delete persistent CoW rootfs.
	ephemeral_cleanup(&ephem)
	testing.expect(t, os.is_file(dst_path), "persistent CoW rootfs survives cleanup")

	// Overlay fallback path still works cleanly when clonefile fails.
	fb, fb_ok := clone_rootfs_to_path_with(src_path, dst_path, nil)
	testing.expect(t, fb_ok && !fb.is_clone && fb.use_overlay && fb.path == src_path, "overlay fallback works")
	ephemeral_cleanup(&fb)
	testing.expect(t, os.is_file(src_path), "base image intact after overlay fallback cleanup")
}

@(test)
test_mmio_bus_and_fdt_virtio_net_slot_layout :: proc(t: ^testing.T) {
	// Case 1: networking enabled -> both virtio-blk (slot 0) and virtio-net (slot 1) registered & emitted in FDT.
	bus_with_net: device.MMIO_Bus
	setup_mmio_bus(&bus_with_net, true, true, true)

	k0, s0, off0, ok0 := device.mmio_bus_lookup(&bus_with_net, VIRTIO_MMIO_BASE + 0x10)
	testing.expect(t, ok0 && k0 == .Virtio_MMIO && s0 == VIRTIO_BLK_SLOT && off0 == 0x10, "slot 0 maps to virtio-blk")

	k1, s1, off1, ok1 := device.mmio_bus_lookup(&bus_with_net, VIRTIO_NET_MMIO_BASE + 0x100)
	testing.expect(t, ok1 && k1 == .Virtio_MMIO && s1 == VIRTIO_NET_SLOT && off1 == 0x100, "slot 1 maps to virtio-net")

	vdevs: [device.MAX_MMIO_REGIONS]fdt.Virtio_FDT_Device
	cnt := collect_virtio_fdt_devices(&bus_with_net, vdevs[:])
	testing.expect_value(t, cnt, 2)
	if cnt == 2 {
		testing.expect_value(t, vdevs[0].base, VIRTIO_MMIO_BASE)
		testing.expect_value(t, vdevs[0].spi_irq, VIRTIO_SPI_BASE)
		testing.expect_value(t, vdevs[1].base, VIRTIO_NET_MMIO_BASE)
		testing.expect_value(t, vdevs[1].spi_irq, VIRTIO_NET_SPI_IRQ)
	}

	arena_buf: [64 * 1024]u8
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf[:])
	fdt_alloc := mem.arena_allocator(&arena)

	dtb, dtb_ok := fdt.build_virt_dtb(fdt.Virt_Config{
		ram_base       = RAM_BASE,
		ram_size       = 128 * 1024 * 1024,
		num_cpus       = 1,
		gic_dist_base  = GIC_DIST_BASE,
		gic_dist_size  = 0x10000,
		gic_rdist_base = GIC_RDIST_BASE,
		gic_rdist_size = 0x20000,
		uart_base      = UART0_BASE,
		uart_size      = UART0_SIZE,
		uart_spi_irq   = UART0_SPI_IRQ,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
		virtio_devices = vdevs[:cnt],
	}, fdt_alloc)
	testing.expect(t, dtb_ok, "build DTB with virtio-blk + virtio-net")
	testing.expect(t, strings.contains(string(dtb), "virtio_mmio@9100000"), "DTB contains virtio-blk node")
	testing.expect(t, strings.contains(string(dtb), "virtio_mmio@9101000"), "DTB contains virtio-net node")

	// Case 2: --network=none -> only slot 0 (virtio-blk) registered, slot 1 absent from bus & FDT.
	bus_no_net: device.MMIO_Bus
	setup_mmio_bus(&bus_no_net, true, true, false)

	_, _, _, ok_net_absent := device.mmio_bus_lookup(&bus_no_net, VIRTIO_NET_MMIO_BASE)
	testing.expect(t, !ok_net_absent, "slot 1 must be absent when networking is disabled")

	cnt2 := collect_virtio_fdt_devices(&bus_no_net, vdevs[:])
	testing.expect_value(t, cnt2, 1)

	mem.arena_free_all(&arena)
	dtb2, dtb2_ok := fdt.build_virt_dtb(fdt.Virt_Config{
		ram_base       = RAM_BASE,
		ram_size       = 128 * 1024 * 1024,
		num_cpus       = 1,
		gic_dist_base  = GIC_DIST_BASE,
		gic_dist_size  = 0x10000,
		gic_rdist_base = GIC_RDIST_BASE,
		gic_rdist_size = 0x20000,
		uart_base      = UART0_BASE,
		uart_size      = UART0_SIZE,
		uart_spi_irq   = UART0_SPI_IRQ,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
		virtio_devices = vdevs[:cnt2],
	}, fdt_alloc)
	testing.expect(t, dtb2_ok, "build DTB without virtio-net")
	testing.expect(t, strings.contains(string(dtb2), "virtio_mmio@9100000"), "DTB still contains virtio-blk node")
	testing.expect(t, !strings.contains(string(dtb2), "virtio_mmio@9101000"), "DTB must omit virtio-net node when disabled")
}

@(test)
test_build_run_cfg_payload_encodes_bind_mounts :: proc(t: ^testing.T) {
	mounts := [?]Bind_Mount{
		{host_path = "/tmp/src", guest_path = "/workspace", read_only = true},
		{host_path = "/tmp/out", guest_path = "/data/dir:with:colon and space", read_only = false},
		{host_path = "/tmp/nginx.conf", guest_path = "/etc/nginx/nginx.conf", read_only = true, is_file = true},
		{host_path = "/tmp/app.cfg", guest_path = "/app/app.cfg", read_only = false, is_file = true},
		{kind = .Volume, volume_name = "pgdata", host_path = "/tmp/pgdata/_data", guest_path = "/var/lib/postgresql/data", read_only = false},
	}
	cmd := [?]string{"ls", "/workspace"}
	cfg := Boot_Config{
		enable_net = true,
		mounts     = mounts[:],
		command    = cmd[:],
	}

	payload, ok := build_run_cfg_payload(cfg, false, 24, 80)
	testing.expect(t, ok, "build_run_cfg_payload bind mounts succeeds")
	defer delete(payload)

	recs := split_nul_records(payload)
	defer delete(recs)

	found0 := false
	found1 := false
	found2 := false
	found3 := false
	found4 := false
	for r in recs {
		if r == "MOUNT=dokar0:ro:/workspace" {
			found0 = true
		}
		if r == "MOUNT=dokar1:rw:/data/dir:with:colon and space" {
			found1 = true
		}
		if r == "MOUNT=dokar2:ro,file:/etc/nginx/nginx.conf" {
			found2 = true
		}
		if r == "MOUNT=dokar3:rw,file:/app/app.cfg" {
			found3 = true
		}
		if r == "MOUNT=dokar4:rw,vol:/var/lib/postgresql/data" {
			found4 = true
		}
	}
	testing.expect(t, found0, "payload must contain MOUNT=dokar0:ro:/workspace")
	testing.expect(t, found1, "payload must contain MOUNT=dokar1:rw:/data/dir:with:colon and space")
	testing.expect(t, found2, "payload must contain MOUNT=dokar2:ro,file:/etc/nginx/nginx.conf")
	testing.expect(t, found3, "payload must contain MOUNT=dokar3:rw,file:/app/app.cfg")
	testing.expect(t, found4, "payload must contain MOUNT=dokar4:rw,vol:/var/lib/postgresql/data")
}

@(test)
test_mmio_bus_and_fdt_virtio_fs_multi_mount_layout :: proc(t: ^testing.T) {
	bus: device.MMIO_Bus
	setup_mmio_bus(&bus, true, true, true, MAX_BIND_MOUNTS)

	// Verify blk (slot 0), net (slot 1), and all MAX_BIND_MOUNTS virtio-fs slots (2..9)
	k0, s0, _, ok0 := device.mmio_bus_lookup(&bus, VIRTIO_MMIO_BASE)
	testing.expect(t, ok0 && k0 == .Virtio_MMIO && s0 == VIRTIO_BLK_SLOT, "slot 0 is virtio-blk")

	k1, s1, _, ok1 := device.mmio_bus_lookup(&bus, VIRTIO_NET_MMIO_BASE)
	testing.expect(t, ok1 && k1 == .Virtio_MMIO && s1 == VIRTIO_NET_SLOT, "slot 1 is virtio-net")

	for i in 0 ..< MAX_BIND_MOUNTS {
		base := virtio_fs_mmio_base(i)
		expected_base := VIRTIO_MMIO_BASE + u64(2 + i) * VIRTIO_MMIO_SIZE
		testing.expect_value(t, base, expected_base)
		testing.expect_value(t, virtio_fs_spi_irq(i), VIRTIO_SPI_BASE + u32(2 + i))

		tag_buf: [16]u8
		expected_tag := fmt.tprintf("dokar%d", i)
		testing.expect_value(t, virtio_fs_tag(tag_buf[:], i), expected_tag)

		kf, sf, offf, okf := device.mmio_bus_lookup(&bus, base + 0x100)
		testing.expect(t, okf, "virtio-fs slot must be registered on MMIO bus")
		testing.expect_value(t, kf, device.MMIO_Kind.Virtio_MMIO)
		testing.expect_value(t, sf, VIRTIO_FS_SLOT_BASE + u8(i))
		testing.expect_value(t, offf, u64(0x100))
	}

	vdevs: [device.MAX_MMIO_REGIONS]fdt.Virtio_FDT_Device
	cnt := collect_virtio_fdt_devices(&bus, vdevs[:])
	testing.expect_value(t, cnt, MAX_BIND_MOUNTS + 2)

	// Verify strictly unique bases and SPI IRQs across all virtio devices
	for i in 0 ..< cnt {
		for j in i + 1 ..< cnt {
			testing.expect(t, vdevs[i].base != vdevs[j].base, "virtio MMIO bases must not collide")
			testing.expect(t, vdevs[i].spi_irq != vdevs[j].spi_irq, "virtio SPI IRQs must not collide")
		}
	}

	arena_buf: [64 * 1024]u8
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf[:])
	fdt_alloc := mem.arena_allocator(&arena)

	dtb, dtb_ok := fdt.build_virt_dtb(fdt.Virt_Config{
		ram_base       = RAM_BASE,
		ram_size       = 128 * 1024 * 1024,
		num_cpus       = 1,
		gic_dist_base  = GIC_DIST_BASE,
		gic_dist_size  = 0x10000,
		gic_rdist_base = GIC_RDIST_BASE,
		gic_rdist_size = 0x20000,
		uart_base      = UART0_BASE,
		uart_size      = UART0_SIZE,
		uart_spi_irq   = UART0_SPI_IRQ,
		uart1_base     = UART1_BASE,
		uart1_size     = UART1_SIZE,
		uart1_spi_irq  = UART1_SPI_IRQ,
		stdout_uart    = 1,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
		virtio_devices = vdevs[:cnt],
	}, fdt_alloc)
	testing.expect(t, dtb_ok, "build DTB with blk + net + 8 virtio-fs devices")
	testing.expect(t, strings.contains(string(dtb), "virtio_mmio@9100000"), "DTB has blk node")
	testing.expect(t, strings.contains(string(dtb), "virtio_mmio@9101000"), "DTB has net node")
	for i in 0 ..< MAX_BIND_MOUNTS {
		node_buf: [32]u8
		node := fmt.bprintf(node_buf[:], "virtio_mmio@%x", virtio_fs_mmio_base(i))
		testing.expect(t, strings.contains(string(dtb), node), "DTB must contain every virtio-fs node")
	}

	// With 0 mounts, only blk + net appear
	bus0: device.MMIO_Bus
	setup_mmio_bus(&bus0, true, true, true, 0)
	testing.expect_value(t, collect_virtio_fdt_devices(&bus0, vdevs[:]), 2)
}

@(test)
test_vcpu_state_cache_line_alignment :: proc(t: ^testing.T) {
	testing.expect_value(t, align_of(VCPU_State), 64)
	testing.expect_value(t, size_of(VCPU_State) % 64, 0)

	smp := new(SMP_State)
	defer free(smp)
	p0 := uintptr(&smp.vcpus[0])
	p1 := uintptr(&smp.vcpus[1])
	testing.expect_value(t, p0 % 64, uintptr(0))
	testing.expect_value(t, p1 % 64, uintptr(0))
	testing.expect(t, p1 - p0 >= 64, "adjacent VCPU_State slots must not share a cache line")
}

@(test)
test_psci_smp_state_machine :: proc(t: ^testing.T) {
	smp := new(SMP_State)
	defer free(smp)
	smp_init(smp, 4)

	// Advertised PSCI_FEATURES
	supported_fns := [?]u32{
		PSCI_CPU_ON_64,
		PSCI_CPU_ON_32,
		PSCI_CPU_OFF,
		PSCI_AFFINITY_INFO64,
		PSCI_AFFINITY_INFO32,
		PSCI_CPU_SUSPEND_64,
		PSCI_CPU_SUSPEND_32,
		PSCI_SYSTEM_OFF,
		PSCI_SYSTEM_RESET,
	}
	for fn in supported_fns {
		ret, stop := handle_psci_smp(smp, 0, PSCI_FEATURES, u64(fn), 0, 0)
		testing.expect_value(t, ret, PSCI_SUCCESS)
		testing.expect_value(t, stop, Stop_Reason.None)
	}
	ret_unk, _ := handle_psci_smp(smp, 0, PSCI_FEATURES, 0x8400_9999, 0, 0)
	testing.expect_value(t, ret_unk, PSCI_NOT_SUPPORTED)

	// Initial affinity states: CPU 0 ON (0), CPUs 1..3 OFF (1), invalid -> INVALID_PARAMETERS
	r0, _ := handle_psci_smp(smp, 0, PSCI_AFFINITY_INFO64, 0, 0, 0)
	testing.expect_value(t, r0, u64(0))
	for i in u64(1) ..< 4 {
		ri, _ := handle_psci_smp(smp, 0, PSCI_AFFINITY_INFO64, i, 0, 0)
		testing.expect_value(t, ri, u64(1))
	}
	r_bad, _ := handle_psci_smp(smp, 0, PSCI_AFFINITY_INFO64, 0x99, 0, 0)
	testing.expect_value(t, r_bad, PSCI_INVALID_PARAMETERS)

	// CPU_ON error paths
	r_inv, _ := handle_psci_smp(smp, 0, PSCI_CPU_ON_64, 0x99, 0x4020_0000, 0)
	testing.expect_value(t, r_inv, PSCI_INVALID_PARAMETERS)
	r_alr, _ := handle_psci_smp(smp, 0, PSCI_CPU_ON_64, 0, 0x4020_0000, 0)
	testing.expect_value(t, r_alr, PSCI_ALREADY_ON)

	// CPU_ON valid secondary vCPU 2
	r_on, stop_on := handle_psci_smp(smp, 0, PSCI_CPU_ON_64, 2, 0x4020_1000, 0xCAFE_BABE)
	testing.expect_value(t, r_on, PSCI_SUCCESS)
	testing.expect_value(t, stop_on, Stop_Reason.None)
	testing.expect_value(t, smp.vcpus[2].state, VCPU_Run_State.Starting)
	testing.expect_value(t, smp.vcpus[2].entry_pc, u64(0x4020_1000))
	testing.expect_value(t, smp.vcpus[2].context_id, u64(0xCAFE_BABE))

	// Duplicate CPU_ON while Starting -> ALREADY_ON
	r_dup, _ := handle_psci_smp(smp, 0, PSCI_CPU_ON_64, 2, 0x4020_1000, 0)
	testing.expect_value(t, r_dup, PSCI_ALREADY_ON)

	// CPU_OFF from vCPU 2 -> transitions back to Off, AFFINITY_INFO reports 1 (OFF)
	smp.vcpus[2].state = .On
	r_aff_on, _ := handle_psci_smp(smp, 0, PSCI_AFFINITY_INFO64, 2, 0, 0)
	testing.expect_value(t, r_aff_on, u64(0))

	r_off, stop_off := handle_psci_smp(smp, 2, PSCI_CPU_OFF, 0, 0, 0)
	testing.expect_value(t, r_off, PSCI_SUCCESS)
	testing.expect_value(t, stop_off, Stop_Reason.CPU_Off)
	testing.expect_value(t, smp.vcpus[2].state, VCPU_Run_State.Off)

	r_aff_off, _ := handle_psci_smp(smp, 0, PSCI_AFFINITY_INFO32, 2, 0, 0)
	testing.expect_value(t, r_aff_off, u64(1))

	// Re-on CPU 2 via PSCI_CPU_ON_32
	r_reon, _ := handle_psci_smp(smp, 0, PSCI_CPU_ON_32, 2, 0x4030_0000, 0x1234)
	testing.expect_value(t, r_reon, PSCI_SUCCESS)
	testing.expect_value(t, smp.vcpus[2].entry_pc, u64(0x4030_0000))
	testing.expect_value(t, smp.vcpus[2].context_id, u64(0x1234))

	// SYSTEM_OFF and SYSTEM_RESET
	r_soff, stop_soff := handle_psci_smp(smp, 1, PSCI_SYSTEM_OFF, 0, 0, 0)
	testing.expect_value(t, r_soff, PSCI_SUCCESS)
	testing.expect_value(t, stop_soff, Stop_Reason.System_Off)

	r_srst, stop_srst := handle_psci_smp(smp, 1, PSCI_SYSTEM_RESET, 0, 0, 0)
	testing.expect_value(t, r_srst, PSCI_SUCCESS)
	testing.expect_value(t, stop_srst, Stop_Reason.System_Reset)

	// Non-contiguous cluster MPIDRs (Aff1=1 -> 0x100, 0x101)
	smp_init(smp, 4)
	smp.vcpus[2].mpidr_aff = 0x100
	smp.vcpus[3].mpidr_aff = 0x101
	r_miss, _ := handle_psci_smp(smp, 0, PSCI_CPU_ON_64, 2, 0x4040_0000, 0)
	testing.expect_value(t, r_miss, PSCI_INVALID_PARAMETERS)
	r_hit, _ := handle_psci_smp(smp, 0, PSCI_CPU_ON_64, 0x100, 0x4040_0000, 0x99)
	testing.expect_value(t, r_hit, PSCI_SUCCESS)
	testing.expect_value(t, smp.vcpus[2].state, VCPU_Run_State.Starting)
	testing.expect_value(t, smp.vcpus[2].entry_pc, u64(0x4040_0000))
	testing.expect_value(t, smp.vcpus[2].context_id, u64(0x99))

	// Per-vCPU Exit_Stats aggregation across all vCPUs
	smp.vcpus[0].stats = Exit_Stats{mmio_reads = 10, mmio_writes = 20, hvc_calls = 3, vtimer_exits = 1}
	smp.vcpus[1].stats = Exit_Stats{mmio_reads = 5, mmio_writes = 7, hvc_calls = 1, wfi_traps = 2}
	smp.vcpus[2].stats = Exit_Stats{mmio_reads = 8, mmio_writes = 4, smc_calls = 2, sysreg_traps = 3}
	smp.vcpus[3].stats = Exit_Stats{mmio_reads = 1, mmio_writes = 2, vtimer_exits = 4}
	agg := smp_aggregate_stats(smp)
	testing.expect_value(t, agg.mmio_reads, u64(24))
	testing.expect_value(t, agg.mmio_writes, u64(33))
	testing.expect_value(t, agg.hvc_calls, u64(4))
	testing.expect_value(t, agg.smc_calls, u64(2))
	testing.expect_value(t, agg.sysreg_traps, u64(3))
	testing.expect_value(t, agg.wfi_traps, u64(2))
	testing.expect_value(t, agg.vtimer_exits, u64(5))
}

@(test)
test_build_run_cfg_payload_emits_named_user_spec :: proc(t: ^testing.T) {
	cfg := Boot_Config{
		user_spec = "nobody:nogroup",
		command   = {"id"},
	}
	payload, ok := build_run_cfg_payload(cfg, false, 24, 80)
	testing.expect(t, ok, "build_run_cfg_payload named user succeeds")
	defer delete(payload)
	s := string(payload)
	testing.expect(t, strings.contains(s, "USER=nobody:nogroup\x00"), "USER= record emitted for named user spec")
	testing.expect(t, !strings.contains(s, "UID="), "UID= omitted when USER= is emitted")
	testing.expect(t, !strings.contains(s, "GID="), "GID= omitted when USER= is emitted")
}

@(test)
test_build_run_cfg_payload_emits_extra_hosts_and_tmpfs :: proc(t: ^testing.T) {
	hosts := [?]Extra_Host{
		{hostname = "api.local", ip = {10, 0, 2, 2}},
		{hostname = "db.internal", ip = {192, 168, 1, 10}},
	}
	tmpfs := [?]Tmpfs_Mount{
		{guest_path = "/run", raw_opts = "rw,size=16m", data_opts = "size=16m"},
		{guest_path = "/cache", raw_opts = "ro,noexec,nosuid,nodev,mode=1777", data_opts = "mode=1777", read_only = true, noexec = true, nosuid = true, nodev = true},
		{guest_path = "/scratch"},
	}
	cfg := Boot_Config{
		extra_hosts  = hosts[:],
		tmpfs_mounts = tmpfs[:],
		command      = {"/bin/true"},
	}

	payload, ok := build_run_cfg_payload(cfg, false, 24, 80)
	testing.expect(t, ok, "build_run_cfg_payload extra hosts/tmpfs succeeds")
	defer delete(payload)

	recs := split_nul_records(payload)
	defer delete(recs)

	has_rec :: proc(recs: []string, target: string) -> bool {
		for r in recs {
			if r == target {
				return true
			}
		}
		return false
	}

	testing.expect(t, has_rec(recs[:], "HOST=api.local:10.0.2.2"), "HOST= record for api.local")
	testing.expect(t, has_rec(recs[:], "HOST=db.internal:192.168.1.10"), "HOST= record for db.internal")
	testing.expect(t, has_rec(recs[:], "TMPFS=0:size=16m:/run"), "TMPFS= record for /run")
	testing.expect(t, has_rec(recs[:], "TMPFS=15:mode=1777:/cache"), "TMPFS= record for /cache with all flags")
	testing.expect(t, has_rec(recs[:], "TMPFS=0::/scratch"), "TMPFS= record for bare /scratch")
}

@(test)
test_serial_tracker_tees_foreground_output_to_console_log :: proc(t: ^testing.T) {
	tag := fmt.aprintf("dokar-tee-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(tag)
	log_path := fmt.aprintf("/tmp/%s.log", tag)
	defer delete(log_path)
	defer _ = os.remove(log_path)

	cpath := strings.clone_to_cstring(log_path)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .APPEND, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	delete(cpath)
	testing.expect(t, fd >= 0, "open temp console log fd")
	if fd < 0 {
		return
	}

	st := Serial_Tracker{
		quiet           = true, // do not pollute test runner stdout
		flush_immediate = true,
		has_tee_fd      = true,
		tee_fd          = fd,
	}
	msg := "hello foreground\r\nline two\n"
	for ch in transmute([]u8)msg {
		serial_on_tx(&st, ch)
	}
	serial_flush(&st)
	posix.close(fd)

	data, rerr := os.read_entire_file(log_path, context.allocator)
	testing.expect(t, rerr == nil, "read teed console log")
	defer delete(data)
	testing.expect_value(t, string(data), msg)
}

@(test)
test_build_run_cfg_payload_encodes_custom_network_ip_and_dns :: proc(t: ^testing.T) {
	cmd := [?]string{"ip", "addr"}
	cfg := Boot_Config{
		enable_net = true,
		net_config = net.Stack_Config{
			guest_ip   = {172, 20, 0, 5},
			netmask    = {255, 255, 255, 0},
			gateway_ip = {172, 20, 0, 1},
			dns_ip     = {172, 20, 0, 1},
		},
		command = cmd[:],
	}
	payload, ok := build_run_cfg_payload(cfg, false, 24, 80, context.allocator, 1_766_367_844, 500)
	testing.expect(t, ok, "build_run_cfg_payload custom net succeeds")
	defer delete(payload)

	recs := split_nul_records(payload)
	defer delete(recs)

	expected := [?]string{
		"MODE=run",
		"ROOT=/dev/vda",
		"RO=0",
		"OVERLAY=0",
		"NET=1",
		"TIME_SEC=1766367844",
		"TIME_NSEC=500",
		"NET_IP=172.20.0.5",
		"NET_MASK=255.255.255.0",
		"NET_GW=172.20.0.1",
		"NET_DNS=172.20.0.1",
		"TTY=0",
		"ROWS=24",
		"COLS=80",
		"ARG=ip",
		"ARG=addr",
	}
	testing.expect_value(t, len(recs), len(expected))
	if len(recs) == len(expected) {
		for exp, i in expected {
			testing.expect_value(t, recs[i], exp)
		}
	}
}

@(test)
test_build_run_cfg_payload_wall_clock_seeding_and_64bit_range :: proc(t: ^testing.T) {
	cfg := Boot_Config{command = {"/bin/date"}}

	// Default path uses current host UTC wall-clock time via time.now().
	before_sec := time.to_unix_seconds(time.now())
	payload, ok := build_run_cfg_payload(cfg, false, 24, 80)
	testing.expect(t, ok, "build_run_cfg_payload wall clock succeeds")
	defer delete(payload)
	after_sec := time.to_unix_seconds(time.now())

	recs := split_nul_records(payload)
	defer delete(recs)

	got_sec: i64 = -1
	got_nsec: i64 = -1
	for r in recs {
		if strings.has_prefix(r, "TIME_SEC=") {
			if v, ok := strconv.parse_i64(r[len("TIME_SEC="):]); ok {
				got_sec = v
			}
		} else if strings.has_prefix(r, "TIME_NSEC=") {
			if v, ok := strconv.parse_i64(r[len("TIME_NSEC="):]); ok {
				got_nsec = v
			}
		}
	}
	testing.expect(t, got_sec >= before_sec && got_sec <= after_sec, "default TIME_SEC matches host UTC")
	testing.expect(t, got_nsec >= 0 && got_nsec < 1_000_000_000, "default TIME_NSEC is within [0, 1e9)")

	// 64-bit post-2038 timestamp (year 2100 = 4_102_444_800 > max(i32)) & invalid nsec clamping.
	p64, ok64 := build_run_cfg_payload(cfg, false, 24, 80, context.allocator, 4_102_444_800, 1_500_000_000)
	testing.expect(t, ok64, "build_run_cfg_payload 64-bit time succeeds")
	defer delete(p64)
	recs64 := split_nul_records(p64)
	defer delete(recs64)
	has_sec64 := false
	has_nsec0 := false
	for r in recs64 {
		if r == "TIME_SEC=4102444800" do has_sec64 = true
		if r == "TIME_NSEC=0" do has_nsec0 = true
	}
	testing.expect(t, has_sec64, "64-bit post-2038 TIME_SEC serializes without 32-bit overflow")
	testing.expect(t, has_nsec0, "out-of-range wall_nsec clamps to 0")
}

@(test)
test_stdin_pump_dev_null_and_closed_fd_do_not_spin :: proc(t: ^testing.T) {
	// Regression test for macOS (Darwin/XNU) poll(2) returning POLLNVAL on /dev/null
	// and closed fds: stdin_pump_proc must treat POLLNVAL/POLLERR as EOF, deliver 'E'
	// to uart1, and stop polling stdin rather than spinning at 100% CPU.
	{
		null_fd := posix.open("/dev/null", {})
		testing.expect(t, null_fd >= 0, "open /dev/null")
		defer if null_fd >= 0 { posix.close(null_fd) }

		uart0, uart1: device.PL011
		device.pl011_init(&uart0)
		device.pl011_init(&uart1)
		uart_mu: sync.Mutex
		wake_req := false
		guest_ready := true

		pump: Stdin_Pump
		ok := stdin_pump_start(&pump, &uart0, &uart1, &uart_mu, 0, &wake_req, &guest_ready, false, null_fd, false, false)
		testing.expect(t, ok, "stdin_pump_start(/dev/null)")
		if ok {
			time.sleep(40 * time.Millisecond)
			iters := sync.atomic_load(&pump.poll_iters)
			stdin_pump_stop(&pump)

			testing.expect(t, iters <= 4, "stdin_pump must not spin on /dev/null POLLNVAL")
			testing.expect_value(t, uart1.rx_count, 1)
			if uart1.rx_count == 1 {
				testing.expect_value(t, u8(device.pl011_read(&uart1, device.PL011_DR)), u8('E'))
			}
		}
	}

	// Closed/invalid fd also produces POLLNVAL on macOS and must not spin.
	// Use a high unused fd number so posix.pipe() inside stdin_pump_start cannot reuse it.
	{
		closed_fd := posix.FD(99999)

		uart0, uart1: device.PL011
		device.pl011_init(&uart0)
		device.pl011_init(&uart1)
		uart_mu: sync.Mutex
		wake_req := false
		guest_ready := true

		pump: Stdin_Pump
		ok := stdin_pump_start(&pump, &uart0, &uart1, &uart_mu, 0, &wake_req, &guest_ready, false, closed_fd, false, false)
		testing.expect(t, ok, "stdin_pump_start(closed fd)")
		if ok {
			time.sleep(40 * time.Millisecond)
			iters := sync.atomic_load(&pump.poll_iters)
			stdin_pump_stop(&pump)

			testing.expect(t, iters <= 4, "stdin_pump must not spin on closed fd POLLNVAL")
			testing.expect_value(t, uart1.rx_count, 1)
			if uart1.rx_count == 1 {
				testing.expect_value(t, u8(device.pl011_read(&uart1, device.PL011_DR)), u8('E'))
			}
		}
	}

	// Pipe stdin still forwards bytes and delivers 'E' on writer EOF without spinning.
	{
		pfd: [2]posix.FD
		testing.expect(t, posix.pipe(&pfd) == .OK, "create stdin pipe")
		defer posix.close(pfd[0])

		uart0, uart1: device.PL011
		device.pl011_init(&uart0)
		device.pl011_init(&uart1)
		uart_mu: sync.Mutex
		wake_req := false
		guest_ready := true

		pump: Stdin_Pump
		ok := stdin_pump_start(&pump, &uart0, &uart1, &uart_mu, 0, &wake_req, &guest_ready, false, pfd[0], false, false)
		testing.expect(t, ok, "stdin_pump_start(pipe)")
		msg := "hi"
		_ = posix.write(pfd[1], raw_data(transmute([]u8)msg), len(msg))
		posix.close(pfd[1])
		if ok {
			time.sleep(40 * time.Millisecond)
			iters := sync.atomic_load(&pump.poll_iters)
			stdin_pump_stop(&pump)

			testing.expect(t, iters <= 6, "pipe stdin_pump must sleep cleanly after EOF")
			testing.expect_value(t, uart0.rx_count, 2)
			testing.expect_value(t, uart1.rx_count, 1)
			if uart0.rx_count == 2 {
				testing.expect_value(t, u8(device.pl011_read(&uart0, device.PL011_DR)), u8('h'))
				testing.expect_value(t, u8(device.pl011_read(&uart0, device.PL011_DR)), u8('i'))
			}
			if uart1.rx_count == 1 {
				testing.expect_value(t, u8(device.pl011_read(&uart1, device.PL011_DR)), u8('E'))
			}
		}
	}
}

@(test)
test_mmio_bus_and_fdt_virtio_balloon_slot_layout :: proc(t: ^testing.T) {
	bus: device.MMIO_Bus
	setup_mmio_bus(&bus, true, true, true, MAX_BIND_MOUNTS, true, true)

	// 4 non-virtio (UART0, GUEST_CTRL, UART1, UART2) + blk + net + 8 virtio-fs + balloon = 15 <= MAX_MMIO_REGIONS (16)
	testing.expect_value(t, bus.count, u32(15))

	k, slot, off, ok := device.mmio_bus_lookup(&bus, VIRTIO_BALLOON_MMIO_BASE + 0x100)
	testing.expect(t, ok, "virtio-balloon must be registered on MMIO bus")
	testing.expect_value(t, k, device.MMIO_Kind.Virtio_MMIO)
	testing.expect_value(t, slot, VIRTIO_BALLOON_SLOT)
	testing.expect_value(t, off, u64(0x100))

	vdevs: [device.MAX_MMIO_REGIONS]fdt.Virtio_FDT_Device
	cnt := collect_virtio_fdt_devices(&bus, vdevs[:])
	testing.expect_value(t, cnt, MAX_BIND_MOUNTS + 3)

	found_balloon := false
	for i in 0 ..< cnt {
		if vdevs[i].base == VIRTIO_BALLOON_MMIO_BASE {
			testing.expect_value(t, vdevs[i].spi_irq, VIRTIO_BALLOON_SPI_IRQ)
			found_balloon = true
		}
		for j in i + 1 ..< cnt {
			testing.expect(t, vdevs[i].base != vdevs[j].base, "virtio MMIO bases must not collide")
			testing.expect(t, vdevs[i].spi_irq != vdevs[j].spi_irq, "virtio SPI IRQs must not collide")
		}
	}
	testing.expect(t, found_balloon, "virtio-balloon FDT entry must be emitted")

	arena_buf: [64 * 1024]u8
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf[:])
	fdt_alloc := mem.arena_allocator(&arena)

	dtb, dtb_ok := fdt.build_virt_dtb(fdt.Virt_Config{
		ram_base       = RAM_BASE,
		ram_size       = 128 * 1024 * 1024,
		num_cpus       = 1,
		gic_dist_base  = GIC_DIST_BASE,
		gic_dist_size  = 0x10000,
		gic_rdist_base = GIC_RDIST_BASE,
		gic_rdist_size = 0x20000,
		uart_base      = UART0_BASE,
		uart_size      = UART0_SIZE,
		uart_spi_irq   = UART0_SPI_IRQ,
		vtimer_ppi     = 11,
		ptimer_ppi     = 14,
		virtio_devices = vdevs[:cnt],
	}, fdt_alloc)
	testing.expect(t, dtb_ok, "build DTB with virtio-balloon + max bind mounts")
	testing.expect(t, strings.contains(string(dtb), "virtio_mmio@910a000"), "DTB contains virtio-balloon node")
}

@(test)
test_balloon_pump_idle_no_spin_and_clean_stop :: proc(t: ^testing.T) {
	b: virtio.Balloon_Device
	virtio.balloon_init(&b, 64 * 1024 * 1024)
	defer virtio.balloon_destroy(&b)

	mu: sync.Mutex
	wake_req := false
	pump: Balloon_Pump
	ok := balloon_pump_start(&pump, &b, virtio.Guest_Mem{}, &mu, 0, &wake_req, false, 30)
	testing.expect(t, ok, "balloon_pump_start succeeds")
	if ok {
		time.sleep(80 * time.Millisecond)
		iters := sync.atomic_load(&pump.poll_iters)
		balloon_pump_stop(&pump)
		testing.expect(t, iters >= 1 && iters <= 5, "balloon_pump sleeps cleanly without spinning")
		testing.expect_value(t, wake_req, false)
		testing.expect_value(t, b.stats.stats_requests, u64(0))
	}
}

@(test)
test_mmio_bus_fdt_and_cfg_for_dual_blk_overlay_upper :: proc(t: ^testing.T) {
	bus: device.MMIO_Bus
	setup_mmio_bus(&bus, true, true, true, MAX_BIND_MOUNTS, true, true, true)

	k0, s0, _, ok0 := device.mmio_bus_lookup(&bus, VIRTIO_MMIO_BASE)
	testing.expect(t, ok0 && k0 == .Virtio_MMIO && s0 == VIRTIO_BLK_SLOT, "slot 0 maps to virtio-blk0 (/dev/vda)")

	k1, s1, off1, ok1 := device.mmio_bus_lookup(&bus, VIRTIO_BLK1_MMIO_BASE + 0x50)
	testing.expect(t, ok1 && k1 == .Virtio_MMIO && s1 == VIRTIO_BLK1_SLOT && off1 == 0x50, "slot 11 maps to virtio-blk1 (/dev/vdb)")

	vdevs: [device.MAX_MMIO_REGIONS]fdt.Virtio_FDT_Device
	cnt := collect_virtio_fdt_devices(&bus, vdevs[:])
	testing.expect_value(t, cnt, MAX_BIND_MOUNTS + 4)

	// Ensure blk0 is emitted BEFORE blk1 in FDT order so Linux enumerates /dev/vda then /dev/vdb.
	idx_blk0 := -1
	idx_blk1 := -1
	for i in 0 ..< cnt {
		if vdevs[i].base == VIRTIO_MMIO_BASE do idx_blk0 = i
		if vdevs[i].base == VIRTIO_BLK1_MMIO_BASE {
			idx_blk1 = i
			testing.expect_value(t, vdevs[i].spi_irq, VIRTIO_BLK1_SPI_IRQ)
		}
	}
	testing.expect(t, idx_blk0 >= 0 && idx_blk1 > idx_blk0, "blk0 must precede blk1 in FDT device order")

	payload, ok := build_run_cfg_payload(Boot_Config{
		rootfs_path       = "/tmp/base.img",
		upper_rootfs_path = "/tmp/upper.img",
		command           = {"/bin/sh", "-c", "echo hi"},
	}, false, 24, 80, context.allocator, 1_766_367_844, 0)
	testing.expect(t, ok, "build_run_cfg_payload dual blk succeeds")
	defer delete(payload)

	recs := split_nul_records(payload)
	defer delete(recs)
	found_overlay := false
	found_upper_dev := false
	for r in recs {
		if r == "OVERLAY=1" do found_overlay = true
		if r == "OVERLAY_UPPER_DEV=/dev/vdb" do found_upper_dev = true
	}
	testing.expect(t, found_overlay, "upper_rootfs_path forces OVERLAY=1")
	testing.expect(t, found_upper_dev, "upper_rootfs_path emits OVERLAY_UPPER_DEV=/dev/vdb")
}

@(test)
test_stats_snapshot_codec_and_publisher_lifecycle :: proc(t: ^testing.T) {
	orig := Stats_Snapshot{
		pid             = 4242,
		net_rx_bytes    = 123_456,
		net_tx_bytes    = 654_321,
		blk_read_bytes  = 8_388_608,
		blk_write_bytes = 2_097_152,
		updated_unix_ns = 1_766_367_844_123_456_789,
	}
	buf: [STATS_SNAPSHOT_SIZE]u8
	stats_snapshot_encode(orig, &buf)
	decoded, ok := stats_snapshot_decode(buf[:])
	testing.expect(t, ok, "valid snapshot decodes cleanly")
	testing.expect_value(t, decoded, orig)

	// Corrupt a payload byte -> checksum must reject.
	buf[20] ~= 0xFF
	_, bad_ok := stats_snapshot_decode(buf[:])
	testing.expect(t, !bad_ok, "corrupt checksum is rejected")

	// Test live Stats_Publisher background cadence, idle zero-write behavior, and exit cleanup.
	tmp_dir := fmt.aprintf("/tmp/dokar-test-statspub-%d", posix.getpid())
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	stats_path := fmt.aprintf("%s/abc123def456.stats", tmp_dir)
	defer delete(stats_path)

	blk0: virtio.Blk_Device
	extra_blks := new([MAX_EXTRA_BLK_DISKS]virtio.Blk_Device)
	defer free(extra_blks)
	net0: virtio.Net_Device
	sync.atomic_store_explicit(&blk0.stats.bytes_read, 4096, .Relaxed)
	sync.atomic_store_explicit(&extra_blks[0].stats.bytes_written, 8192, .Relaxed)
	sync.atomic_store_explicit(&net0.stats.rx_bytes, 1500, .Relaxed)
	sync.atomic_store_explicit(&net0.stats.tx_bytes, 500, .Relaxed)

	pub: Stats_Publisher
	started := stats_publisher_start(&pub, stats_path, true, &blk0, 1, extra_blks, true, &net0, false, 15)
	testing.expect(t, started, "stats_publisher_start succeeds")

	time.sleep(60 * time.Millisecond)
	snap1, ok1 := stats_snapshot_read_file(stats_path)
	testing.expect(t, ok1, "initial snapshot file written")
	testing.expect_value(t, snap1.blk_read_bytes, u64(4096))
	testing.expect_value(t, snap1.blk_write_bytes, u64(8192))
	testing.expect_value(t, snap1.net_rx_bytes, u64(1500))
	testing.expect_value(t, snap1.net_tx_bytes, u64(500))
	pub_count_idle := sync.atomic_load_explicit(&pub.publish_count, .Relaxed)
	testing.expect_value(t, pub_count_idle, u64(1))

	// Mutate counters -> publisher writes updated snapshot.
	sync.atomic_add_explicit(&blk0.stats.bytes_read, 16384, .Relaxed)
	sync.atomic_add_explicit(&net0.stats.tx_bytes, 2500, .Relaxed)
	time.sleep(45 * time.Millisecond)
	snap2, ok2 := stats_snapshot_read_file(stats_path)
	testing.expect(t, ok2, "updated snapshot file readable")
	testing.expect_value(t, snap2.blk_read_bytes, u64(20480))
	testing.expect_value(t, snap2.net_tx_bytes, u64(3000))

	stats_publisher_stop(&pub)
	testing.expect(t, !os.is_file(stats_path), "stats_publisher_stop removes stats file on exit")
}

@(test)
test_log_timestamp_writer_and_serial_tracker_companion_ts :: proc(t: ^testing.T) {
	tag := fmt.aprintf("dokar-tslog-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(tag)
	raw_path := fmt.aprintf("/tmp/%s.log", tag)
	defer delete(raw_path)
	defer _ = os.remove(raw_path)
	ts_path := fmt.aprintf("%s.ts", raw_path)
	defer delete(ts_path)
	defer _ = os.remove(ts_path)

	// Verify format_rfc3339_nano_buf exact formatting (2026-01-02T03:04:05.000000007Z).
	ts_ns := i64(1_767_323_045) * 1_000_000_000 + 7
	buf: [32]u8
	n := format_rfc3339_nano_buf(buf[:], ts_ns)
	testing.expect_value(t, n, 30)
	testing.expect_value(t, string(buf[:n]), "2026-01-02T03:04:05.000000007Z")

	// Verify multi-chunk partial lines get exactly one timestamp prefix per line.
	w: Log_Timestamp_Writer
	testing.expect(t, log_ts_writer_open(&w, ts_path), "open companion ts writer")
	c1 := "hello "
	c2 := "world\nsecond line\npart"
	c3 := "ial end\n"
	log_ts_writer_write(&w, transmute([]u8)c1, ts_ns)
	log_ts_writer_write(&w, transmute([]u8)c2, ts_ns + 1_000_000_000)
	log_ts_writer_write(&w, transmute([]u8)c3, ts_ns + 2_000_000_000)
	log_ts_writer_close(&w)

	data, rerr := os.read_entire_file(ts_path, context.allocator)
	testing.expect(t, rerr == nil, "read ts companion log")
	defer delete(data)
	expected :=
		"2026-01-02T03:04:05.000000007Z hello world\n" +
		"2026-01-02T03:04:06.000000007Z second line\n" +
		"2026-01-02T03:04:06.000000007Z partial end\n"
	testing.expect_value(t, string(data), expected)
}

@(test)
test_ctrl_uart1_time_req_reply_and_parsing :: proc(t: ^testing.T) {
	// 1. Format + parse round-trip including post-2038 64-bit timestamps and boundary nsec values.
	{
		buf: [64]u8
		r1 := format_ctrl_time_reply(buf[:], 4_102_444_800, 987_654_321)
		testing.expect_value(t, string(r1), "DOKAR_TIME:4102444800:987654321\n")
		s1, ns1, ok1 := parse_ctrl_time_reply(string(r1))
		testing.expect(t, ok1, "parse valid DOKAR_TIME line")
		testing.expect_value(t, s1, i64(4_102_444_800))
		testing.expect_value(t, ns1, i64(987_654_321))

		r2 := format_ctrl_time_reply(buf[:], 1_766_462_989, 0)
		testing.expect_value(t, string(r2), "DOKAR_TIME:1766462989:0\n")
		s2, ns2, ok2 := parse_ctrl_time_reply("DOKAR_TIME:1766462989:0\r\n")
		testing.expect(t, ok2 && s2 == 1_766_462_989 && ns2 == 0, "parse nsec=0 with CRLF")

		// Reject malformed / out-of-range lines.
		_, _, bad1 := parse_ctrl_time_reply("WRONG:1766462989:123")
		_, _, bad2 := parse_ctrl_time_reply("DOKAR_TIME:1766462989")
		_, _, bad3 := parse_ctrl_time_reply("DOKAR_TIME:0:123")
		_, _, bad4 := parse_ctrl_time_reply("DOKAR_TIME:1766462989:1000000000")
		_, _, bad5 := parse_ctrl_time_reply("DOKAR_TIME:abc:123")
		testing.expect(t, !bad1 && !bad2 && !bad3 && !bad4 && !bad5, "invalid DOKAR_TIME replies rejected")

		testing.expect_value(t, len(format_ctrl_time_reply(buf[:], 0, 10)), 0)
		testing.expect_value(t, len(format_ctrl_time_reply(buf[:], 100, 1_000_000_000)), 0)
	}

	// 2. Inline UART1 MMIO TX -> RX FIFO reply + IRQ assertion without disrupting DOKAR_READY / DOKAR_EXIT.
	{
		fixed_clock :: proc() -> (sec: i64, nsec: i64) {
			return 1_766_462_989, 543_210_987
		}
		irq_raised := false
		on_irq :: proc(ctx: rawptr, level: bool) {
			if level {
				(^bool)(ctx)^ = true
			}
		}

		guest_ready := false
		uart1: device.PL011
		ct := Ctrl_Tracker{
			guest_ready = &guest_ready,
			uart        = &uart1,
			clock_fn    = fixed_clock,
		}
		device.pl011_init(&uart1, ctrl_on_tx, &ct, on_irq, &irq_raised)
		// Enable RXIM/RTIM like Linux amba-pl011 driver on open(/dev/ttyAMA1).
		device.pl011_write(&uart1, device.PL011_IMSC, u64(device.PL011_INT_RX | device.PL011_INT_RT))
		irq_raised = false

		req := "\nDOKAR_TIME_REQ\n"
		for i in 0 ..< len(req) {
			device.pl011_write(&uart1, device.PL011_DR, u64(req[i]))
		}
		testing.expect(t, irq_raised, "UART1 RX IRQ asserted inline on DOKAR_TIME_REQ")
		testing.expect(t, uart1.rx_count > 0, "UART1 RX FIFO contains DOKAR_TIME reply")

		rx_buf: [64]u8
		rx_len := 0
		for (device.pl011_read(&uart1, device.PL011_FR) & u64(device.PL011_FR_RXFE)) == 0 && rx_len < len(rx_buf) {
			rx_buf[rx_len] = u8(device.pl011_read(&uart1, device.PL011_DR) & 0xFF)
			rx_len += 1
		}
		testing.expect_value(t, string(rx_buf[:rx_len]), "DOKAR_TIME:1766462989:543210987\n")

		// Subsequent DOKAR_READY and DOKAR_EXIT lines still parse cleanly.
		ready_and_exit := "DOKAR_READY\nDOKAR_EXIT:42\n"
		for i in 0 ..< len(ready_and_exit) {
			device.pl011_write(&uart1, device.PL011_DR, u64(ready_and_exit[i]))
		}
		testing.expect(t, guest_ready, "DOKAR_READY still handled after DOKAR_TIME_REQ")
		testing.expect(t, ct.has_exit_code && ct.exit_code == 42, "DOKAR_EXIT still handled after DOKAR_TIME_REQ")

		// FIFO guard: if RX FIFO lacks room for full reply, do not write partial bytes.
		fill := make([]u8, device.PL011_RX_FIFO_CAP - 8)
		defer delete(fill)
		_ = device.pl011_push_rx_slice(&uart1, fill)
		before := uart1.rx_count
		for i in 0 ..< len(req) {
			device.pl011_write(&uart1, device.PL011_DR, u64(req[i]))
		}
		testing.expect_value(t, uart1.rx_count, before)
	}
}

@(test)
test_build_run_cfg_payload_emits_cap_drop_mask :: proc(t: ^testing.T) {
	has_rec :: proc(recs: []string, target: string) -> bool {
		for r in recs {
			if r == target do return true
		}
		return false
	}

	// Default (has_cap_drop_mask = false): CAP_DROP_MASK= is omitted.
	cfg_default := Boot_Config{command = {"/bin/true"}}
	pl_def, ok_def := build_run_cfg_payload(cfg_default, false, 24, 80)
	testing.expect(t, ok_def, "default payload builds")
	defer delete(pl_def)
	testing.expect(t, !strings.contains(string(pl_def), "CAP_DROP_MASK="), "CAP_DROP_MASK omitted when has_cap_drop_mask is false")

	// Custom mask (--cap-add SYS_ADMIN removes bit 21 from default drop mask).
	cfg_custom := Boot_Config{
		cap_drop_mask     = 0x000000c70a4f0000,
		has_cap_drop_mask = true,
		command           = {"/bin/true"},
	}
	pl_cust, ok_cust := build_run_cfg_payload(cfg_custom, false, 24, 80)
	testing.expect(t, ok_cust, "custom cap mask payload builds")
	defer delete(pl_cust)
	recs_cust := split_nul_records(pl_cust)
	defer delete(recs_cust)
	testing.expect(t, has_rec(recs_cust[:], "CAP_DROP_MASK=000000c70a4f0000"), "CAP_DROP_MASK= emits 16-digit lowercase hex")

	// Zero mask (--cap-add ALL).
	cfg_zero := Boot_Config{
		cap_drop_mask     = 0,
		has_cap_drop_mask = true,
		command           = {"/bin/true"},
	}
	pl_zero, ok_zero := build_run_cfg_payload(cfg_zero, false, 24, 80)
	testing.expect(t, ok_zero, "zero cap mask payload builds")
	defer delete(pl_zero)
	recs_zero := split_nul_records(pl_zero)
	defer delete(recs_zero)
	testing.expect(t, has_rec(recs_zero[:], "CAP_DROP_MASK=0000000000000000"), "CAP_DROP_MASK=0000000000000000 emitted for --cap-add ALL")
}
