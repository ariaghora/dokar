package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "oci"
import "vmm"

@(test)
test_parse_prune_cli_args :: proc(t: ^testing.T) {
	c1, cok1 := parse_container_prune_args([]string{})
	testing.expect(t, cok1 && !c1.force && !c1.show_help, "container prune defaults")
	c2, cok2 := parse_container_prune_args([]string{"-f"})
	testing.expect(t, cok2 && c2.force, "container prune -f")
	_, cbad := parse_container_prune_args([]string{"--bogus"})
	testing.expect(t, !cbad, "container prune rejects unknown flag")

	i1, iok1 := parse_image_prune_args([]string{"-af"})
	testing.expect(t, iok1 && i1.all && i1.force, "image prune -af")
	i2, iok2 := parse_image_prune_args([]string{"--all", "--force"})
	testing.expect(t, iok2 && i2.all && i2.force, "image prune --all --force")
	_, ibad := parse_image_prune_args([]string{"--volumes"})
	testing.expect(t, !ibad, "image prune rejects --volumes")

	s1, sok1 := parse_system_prune_args([]string{"-a", "--volumes", "-f"})
	testing.expect(t, sok1 && s1.all && s1.volumes && s1.force, "system prune -a --volumes -f")
	s2, sok2 := parse_system_prune_args([]string{"-fa"})
	testing.expect(t, sok2 && s2.all && s2.force && !s2.volumes, "system prune -fa")
	_, sbad := parse_system_prune_args([]string{"--unknown"})
	testing.expect(t, !sbad, "system prune rejects unknown flag")

	b1, bok1 := parse_builder_prune_args([]string{})
	testing.expect(t, bok1 && !b1.all && !b1.force && !b1.show_help, "builder prune defaults")
	b2, bok2 := parse_builder_prune_args([]string{"-af"})
	testing.expect(t, bok2 && b2.all && b2.force, "builder prune -af")
	b3, bok3 := parse_builder_prune_args([]string{"--all", "--force"})
	testing.expect(t, bok3 && b3.all && b3.force, "builder prune --all --force")
	_, bbad := parse_builder_prune_args([]string{"--volumes"})
	testing.expect(t, !bbad, "builder prune rejects unknown flag")
}

@(test)
test_container_image_and_system_prune_protects_running_resources :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_prune_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	env := Env_Paths{dokar_home = base}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	ldir := resolve_logs_dir(env)
	defer delete(ldir)
	vdir := resolve_volumes_dir(env)
	defer delete(vdir)
	sdir := resolve_oci_store_dir(env)
	defer delete(sdir)
	sroot := resolve_container_storage_root(env)
	defer delete(sroot)

	_ = os.make_directory_all(ldir)

	// Create two named volumes: one used by running container, one only by stopped container.
	v_live_mp, _, vok1 := ensure_named_volume(vdir, "vol_live")
	defer delete(v_live_mp)
	testing.expect(t, vok1, "create vol_live")
	v_dead_mp, _, vok2 := ensure_named_volume(vdir, "vol_dead")
	defer delete(v_dead_mp)
	testing.expect(t, vok2, "create vol_dead")
	dead_vol_file := fmt.aprintf("%s/payload.bin", v_dead_mp)
	defer delete(dead_vol_file)
	testing.expect(t, os.write_entire_file(dead_vol_file, transmute([]u8)string("0123456789abcdef0123456789abcdef")) == nil, "write vol_dead payload")

	// Create running container (PID 50001) and stopped container (exited) with owned CoW rootfs.img.
	live_mounts := []vmm.Bind_Mount{
		{kind = .Volume, volume_name = "vol_live", host_path = v_live_mp, guest_path = "/data"},
	}
	dead_mounts := []vmm.Bind_Mount{
		{kind = .Volume, volume_name = "vol_dead", host_path = v_dead_mp, guest_path = "/data"},
	}

	live_rpath := container_rootfs_path(sroot, "1111aaaa0001")
	defer delete(live_rpath)
	live_sdir := container_storage_dir(sroot, "1111aaaa0001")
	defer delete(live_sdir)
	_ = os.make_directory_all(live_sdir)
	_ = os.write_entire_file(live_rpath, transmute([]u8)string("live-cow-rootfs-bytes"))

	dead_rpath := container_rootfs_path(sroot, "2222bbbb0002")
	defer delete(dead_rpath)
	dead_sdir := container_storage_dir(sroot, "2222bbbb0002")
	defer delete(dead_sdir)
	_ = os.make_directory_all(dead_sdir)
	_ = os.write_entire_file(dead_rpath, transmute([]u8)string("stopped-cow-rootfs-payload-bytes-1234567890"))

	dead_log := container_log_path(ldir, "2222bbbb0002")
	defer delete(dead_log)
	_ = os.write_entire_file(dead_log, transmute([]u8)string("log line 1\nlog line 2\n"))

	rec_live := Container_Record{
		id           = "1111aaaa0001",
		name         = "live-svc",
		pid          = 50001,
		image        = "alpine:3.21",
		command      = "sleep 60",
		created_unix = 1700000001,
		mem_mib      = 128,
		vcpus        = 1,
		mounts       = live_mounts,
		network_mode = "user",
		status       = "running",
		rootfs_path  = live_rpath,
		rootfs_owned = true,
	}
	p_live, ok_live := save_container_record(cdir, rec_live)
	defer delete(p_live)
	testing.expect(t, ok_live, "save live container")

	rec_dead := Container_Record{
		id            = "2222bbbb0002",
		name          = "stopped-job",
		pid           = 0,
		image         = "busybox:1.37",
		command       = "echo done",
		created_unix  = 1700000000,
		finished_unix = 1700000002,
		mem_mib       = 128,
		vcpus         = 1,
		mounts        = dead_mounts,
		network_mode  = "user",
		status        = "exited",
		exit_code     = 0,
		log_path      = dead_log,
		rootfs_path   = dead_rpath,
		rootfs_owned  = true,
	}
	p_dead, ok_dead := save_container_record(cdir, rec_dead)
	defer delete(p_dead)
	testing.expect(t, ok_dead, "save stopped container")

	// Populate OCI store with an orphaned blob, an orphaned rootfs.img, and a stale .part file.
	store, serr := oci.store_open(sdir)
	testing.expect_value(t, serr, oci.OCI_Error.None)
	_ = os.make_directory_all(store.rootfs_dir)
	orphan_blob := fmt.aprintf("%s/deadbeef00000000000000000000000000000000000000000000000000000000", store.blobs_dir)
	defer delete(orphan_blob)
	orphan_rootfs := fmt.aprintf("%s/feedface00000000000000000000000000000000000000000000000000000000.img", store.rootfs_dir)
	defer delete(orphan_rootfs)
	stale_part := fmt.aprintf("%s/download-123.part", store.tmp_dir)
	defer delete(stale_part)
	testing.expect(t, os.write_entire_file(orphan_blob, transmute([]u8)string("orphan-blob-data-0123456789")) == nil, "write orphan blob")
	testing.expect(t, os.write_entire_file(orphan_rootfs, transmute([]u8)string("orphan-rootfs-ext2-data-0123456789")) == nil, "write orphan rootfs")
	testing.expect(t, os.write_entire_file(stale_part, transmute([]u8)string("partial-temp")) == nil, "write stale part")
	oci.store_close(&store)

	alive_50001 :: proc(pid: i32) -> bool { return pid == 50001 }

	// Run system prune (--all --volumes):
	// 1. Removes stopped-job (state + log + CoW rootfs.img), leaves live-svc untouched!
	// 2. Removes vol_dead (no longer referenced once stopped-job is gone), preserves vol_live!
	// 3. Sweeps orphan blob, orphan rootfs.img, and stale .part!
	sys_res, sys_code := prune_system_in_dir(cdir, vdir, sdir, true, true, alive_50001)
	defer destroy_system_prune_result(&sys_res)
	testing.expect_value(t, sys_code, 0)
	testing.expect_value(t, len(sys_res.containers.deleted), 1)
	if len(sys_res.containers.deleted) == 1 {
		testing.expect_value(t, sys_res.containers.deleted[0], "2222bbbb0002")
	}
	testing.expect(t, sys_res.containers.bytes_reclaimed > 0, "container prune reports reclaimed space")
	testing.expect(t, !os.is_file(p_dead), "stopped container json removed")
	testing.expect(t, !os.is_file(dead_log), "stopped container log removed")
	testing.expect(t, !os.is_file(dead_rpath), "stopped container owned rootfs removed")
	testing.expect(t, os.is_file(p_live), "running container json preserved")
	testing.expect(t, os.is_file(live_rpath), "running container rootfs preserved")

	testing.expect_value(t, len(sys_res.volumes.deleted), 1)
	if len(sys_res.volumes.deleted) == 1 {
		testing.expect_value(t, sys_res.volumes.deleted[0], "vol_dead")
	}
	testing.expect(t, !os.is_dir(v_dead_mp), "unreferenced vol_dead pruned")
	testing.expect(t, os.is_dir(v_live_mp), "in-use vol_live preserved")

	testing.expect_value(t, sys_res.images.blobs_removed, 1)
	testing.expect_value(t, sys_res.images.rootfs_removed, 1)
	testing.expect_value(t, sys_res.images.tmp_removed, 1)
	testing.expect(t, !os.is_file(orphan_blob), "orphan blob swept")
	testing.expect(t, !os.is_file(orphan_rootfs), "orphan rootfs cache swept")
	testing.expect(t, !os.is_file(stale_part), "stale .part temp swept")
	testing.expect(t, sys_res.total_bytes_reclaimed >= 100, "combined reclaimed bytes > 0")
}

@(test)
test_image_prune_all_protects_container_referenced_images :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_img_prune_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	env := Env_Paths{dokar_home = base}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	sdir := resolve_oci_store_dir(env)
	defer delete(sdir)

	// Open store and insert two synthetic indexed images: alpine:3.21 (in use) and unused:1.0 (unreferenced).
	store, serr := oci.store_open(sdir)
	testing.expect_value(t, serr, oci.OCI_Error.None)
	_ = os.make_directory_all(store.rootfs_dir)

	hex_used := "1111111111111111111111111111111111111111111111111111111111111111"
	hex_free := "2222222222222222222222222222222222222222222222222222222222222222"
	used_rootfs := fmt.aprintf("%s/%s.img", store.rootfs_dir, hex_used)
	defer delete(used_rootfs)
	free_rootfs := fmt.aprintf("%s/%s.img", store.rootfs_dir, hex_free)
	defer delete(free_rootfs)
	free_blob := fmt.aprintf("%s/%s", store.blobs_dir, hex_free)
	defer delete(free_blob)
	testing.expect(t, os.write_entire_file(used_rootfs, transmute([]u8)string("used-rootfs-bytes")) == nil, "write used rootfs")
	testing.expect(t, os.write_entire_file(free_rootfs, transmute([]u8)string("free-rootfs-bytes-123456")) == nil, "write free rootfs")
	testing.expect(t, os.write_entire_file(free_blob, transmute([]u8)string("free-manifest-blob")) == nil, "write free blob")

	append_soa(&store.index.entries, oci.Image_Index_Entry{
		canonical_ref   = strings.clone("registry-1.docker.io/library/alpine:3.21", store.allocator),
		registry        = strings.clone(oci.DEFAULT_REGISTRY, store.allocator),
		repository      = strings.clone("library/alpine", store.allocator),
		tag             = strings.clone("3.21", store.allocator),
		manifest_digest = strings.clone(fmt.tprintf("sha256:%s", hex_used), store.allocator),
		config_digest   = strings.clone(fmt.tprintf("sha256:%s", hex_used), store.allocator),
		total_size      = 128,
		pulled_at       = 1700000000,
	})
	append_soa(&store.index.entries, oci.Image_Index_Entry{
		canonical_ref   = strings.clone("registry-1.docker.io/library/unused:1.0", store.allocator),
		registry        = strings.clone(oci.DEFAULT_REGISTRY, store.allocator),
		repository      = strings.clone("library/unused", store.allocator),
		tag             = strings.clone("1.0", store.allocator),
		manifest_digest = strings.clone(fmt.tprintf("sha256:%s", hex_free), store.allocator),
		config_digest   = strings.clone(fmt.tprintf("sha256:%s", hex_free), store.allocator),
		total_size      = 256,
		pulled_at       = 1700000001,
	})
	testing.expect_value(t, oci.store_save_index(&store), oci.OCI_Error.None)
	oci.store_close(&store)

	// Register a running container referencing alpine:3.21.
	rec := Container_Record{
		id               = "3333cccc0003",
		name             = "alpine-live",
		pid              = 50002,
		image            = "alpine:3.21",
		command          = "sleep 60",
		created_unix     = 1700000002,
		mem_mib          = 128,
		vcpus            = 1,
		network_mode     = "user",
		status           = "running",
		base_rootfs_path = used_rootfs,
	}
	p_rec, ok_rec := save_container_record(cdir, rec)
	defer delete(p_rec)
	testing.expect(t, ok_rec, "save alpine-live container")

	alive_50002 :: proc(pid: i32) -> bool { return pid == 50002 }

	// Without -a: tagged images are preserved.
	r_dangling, code1 := prune_images_in_dir(sdir, cdir, false, alive_50002)
	defer destroy_image_prune_result(&r_dangling)
	testing.expect_value(t, code1, 0)
	testing.expect_value(t, len(r_dangling.deleted), 0)
	testing.expect(t, os.is_file(free_rootfs), "tagged unused image preserved without -a")
	testing.expect(t, os.is_file(used_rootfs), "referenced image preserved without -a")

	// With -a: unused:1.0 is deleted (along with its rootfs & blob), alpine:3.21 is protected!
	r_all, code2 := prune_images_in_dir(sdir, cdir, true, alive_50002)
	defer destroy_image_prune_result(&r_all)
	testing.expect_value(t, code2, 0)
	testing.expect(t, len(r_all.deleted) >= 1, "unused:1.0 listed in deleted images")
	testing.expect(t, !os.is_file(free_rootfs), "unused:1.0 rootfs cache removed with -a")
	testing.expect(t, !os.is_file(free_blob), "unused:1.0 blob removed with -a")
	testing.expect(t, os.is_file(used_rootfs), "alpine:3.21 rootfs cache protected while referenced by container")
	testing.expect(t, r_all.bytes_reclaimed > 0, "image prune -a reports reclaimed bytes")

	s2, serr2 := oci.store_open(sdir)
	testing.expect_value(t, serr2, oci.OCI_Error.None)
	defer oci.store_close(&s2)
	testing.expect_value(t, len(s2.index.entries), 1)
	if len(s2.index.entries) == 1 {
		testing.expect_value(t, s2.index.entries[0].canonical_ref, "registry-1.docker.io/library/alpine:3.21")
	}
}

@(test)
test_builder_prune_and_system_prune_build_cache_cleanup :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_builder_prune_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	env := Env_Paths{dokar_home = base}
	cdir := resolve_containers_dir(env)
	vdir := resolve_volumes_dir(env)
	sdir := resolve_oci_store_dir(env)
	bdir := resolve_build_cache_dir(env)
	defer { delete(cdir); delete(vdir); delete(sdir); delete(bdir) }

	mounts_dir := fmt.aprintf("%s/mounts/cache-id-1/sub", bdir)
	defer delete(mounts_dir)
	testing.expect(t, os.make_directory_all(mounts_dir) == nil, "create build-cache mounts dir")

	entry1 := fmt.aprintf("%s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json", bdir)
	entry2 := fmt.aprintf("%s/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.json", bdir)
	stale_tmp := fmt.aprintf("%s/.tmp-cccc-99999-1.json", bdir)
	mount_file := fmt.aprintf("%s/pkg.bin", mounts_dir)
	defer { delete(entry1); delete(entry2); delete(stale_tmp); delete(mount_file) }

	e1_data := `{"has_layer":true,"layer_digest":"sha256:1111","diff_id":"sha256:2222","layer_size":100}`
	e2_data := `{"has_layer":false,"layer_digest":"","diff_id":"","layer_size":0}`
	tmp_data := `{"partial":`
	mount_data := "cached-package-download-payload-0123456789abcdef"

	testing.expect(t, os.write_entire_file(entry1, transmute([]u8)e1_data) == nil, "write entry1")
	testing.expect(t, os.write_entire_file(entry2, transmute([]u8)e2_data) == nil, "write entry2")
	testing.expect(t, os.write_entire_file(stale_tmp, transmute([]u8)tmp_data) == nil, "write stale tmp")
	testing.expect(t, os.write_entire_file(mount_file, transmute([]u8)mount_data) == nil, "write mount file")

	// 1. Default `dokar builder prune` (without -a): removes step .json metadata & stale tmp,
	//    preserves persistent RUN --mount=type=cache directories!
	r1, code1 := prune_build_cache_in_dir(bdir, false)
	testing.expect_value(t, code1, 0)
	testing.expect_value(t, r1.entries_removed, 2)
	testing.expect_value(t, r1.mounts_removed, 0)
	testing.expect_value(t, r1.bytes_reclaimed, u64(len(e1_data) + len(e2_data) + len(tmp_data)))
	testing.expect(t, !os.is_file(entry1), "entry1 removed")
	testing.expect(t, !os.is_file(entry2), "entry2 removed")
	testing.expect(t, !os.is_file(stale_tmp), "stale .tmp json removed")
	testing.expect(t, os.is_file(mount_file), "cache mount preserved without -a")

	// 2. `dokar builder prune -a`: removes both step .json entries AND mounts/* directories!
	testing.expect(t, os.write_entire_file(entry1, transmute([]u8)e1_data) == nil, "rewrite entry1")
	r2, code2 := prune_build_cache_in_dir(bdir, true)
	testing.expect_value(t, code2, 0)
	testing.expect_value(t, r2.entries_removed, 1)
	testing.expect_value(t, r2.mounts_removed, 1)
	testing.expect_value(t, r2.bytes_reclaimed, u64(len(e1_data) + len(mount_data)))
	testing.expect(t, !os.is_file(entry1), "entry1 removed with -a")
	testing.expect(t, !os.is_file(mount_file), "cache mount removed with -a")

	// 3. `dokar system prune` (and `-a`) reclaims build-cache and includes bytes in total_bytes_reclaimed!
	testing.expect(t, os.make_directory_all(mounts_dir) == nil, "recreate mounts dir")
	testing.expect(t, os.write_entire_file(entry1, transmute([]u8)e1_data) == nil, "write entry1 for system prune")
	testing.expect(t, os.write_entire_file(mount_file, transmute([]u8)mount_data) == nil, "write mount file for system prune")

	sys1, scode1 := prune_system_in_dir(cdir, vdir, sdir, false, false, is_pid_alive, context.allocator, bdir)
	defer destroy_system_prune_result(&sys1)
	testing.expect_value(t, scode1, 0)
	testing.expect_value(t, sys1.build_cache.entries_removed, 1)
	testing.expect_value(t, sys1.build_cache.mounts_removed, 0)
	testing.expect_value(t, sys1.build_cache.bytes_reclaimed, u64(len(e1_data)))
	testing.expect_value(t, sys1.total_bytes_reclaimed, u64(len(e1_data)))
	testing.expect(t, os.is_file(mount_file), "system prune without -a preserves cache mounts")

	testing.expect(t, os.write_entire_file(entry2, transmute([]u8)e2_data) == nil, "write entry2 for system prune -a")
	sys2, scode2 := prune_system_in_dir(cdir, vdir, sdir, true, false, is_pid_alive, context.allocator, bdir)
	defer destroy_system_prune_result(&sys2)
	testing.expect_value(t, scode2, 0)
	testing.expect_value(t, sys2.build_cache.entries_removed, 1)
	testing.expect_value(t, sys2.build_cache.mounts_removed, 1)
	testing.expect_value(t, sys2.build_cache.bytes_reclaimed, u64(len(e2_data) + len(mount_data)))
	testing.expect_value(t, sys2.total_bytes_reclaimed, u64(len(e2_data) + len(mount_data)))
	testing.expect(t, !os.is_file(mount_file), "system prune -a removes cache mounts")
}
