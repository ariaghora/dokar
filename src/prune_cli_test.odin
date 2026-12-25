package dokar

import "core:encoding/json"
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
	{
		// Backdate orphan_blob past GC_ORPHAN_BLOB_GRACE_SECONDS so it is eligible for GC sweep.
		aged_sec := posix.time_t(time.to_unix_seconds(time.now()) - oci.GC_ORPHAN_BLOB_GRACE_SECONDS - 60)
		times := [2]posix.timespec{
			{tv_sec = aged_sec, tv_nsec = 0},
			{tv_sec = aged_sec, tv_nsec = 0},
		}
		c_orphan := strings.clone_to_cstring(orphan_blob)
		defer delete(c_orphan)
		testing.expect(t, posix.utimensat(posix.AT_FDCWD, c_orphan, &times, {}) == .OK, "backdate orphan blob mtime")
	}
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

@(test)
test_system_df_args_size_format_and_dispatch :: proc(t: ^testing.T) {
	// Argument parsing
	d0, dok0 := parse_system_df_args([]string{})
	testing.expect(t, dok0 && !d0.verbose && len(d0.format) == 0 && !d0.show_help, "system df defaults")

	d1, dok1 := parse_system_df_args([]string{"-v"})
	testing.expect(t, dok1 && d1.verbose, "system df -v")

	d2, dok2 := parse_system_df_args([]string{"--verbose", "--format", "{{json .}}"})
	testing.expect(t, dok2 && d2.verbose && d2.format == "{{json .}}", "system df --verbose --format <tpl>")

	d3, dok3 := parse_system_df_args([]string{"--format={{.Type}}"})
	testing.expect(t, dok3 && d3.format == "{{.Type}}", "system df --format=<tpl>")

	d4, dok4 := parse_system_df_args([]string{"-h"})
	testing.expect(t, dok4 && d4.show_help, "system df -h")

	d5, dok5 := parse_system_df_args([]string{"--help"})
	testing.expect(t, dok5 && d5.show_help, "system df --help")

	_, bad_missing := parse_system_df_args([]string{"--format"})
	testing.expect(t, !bad_missing, "system df --format without value rejected")

	_, bad_flag := parse_system_df_args([]string{"--bogus"})
	testing.expect(t, !bad_flag, "system df unknown flag rejected")

	_, bad_pos := parse_system_df_args([]string{"extra"})
	testing.expect(t, !bad_pos, "system df unexpected positional arg rejected")

	// Human size formatting
	check_sz :: proc(t: ^testing.T, bytes: u64, expected: string) {
		s := format_df_size(bytes)
		defer delete(s)
		testing.expect_value(t, s, expected)
	}
	check_sz(t, 0, "0B")
	check_sz(t, 512, "512B")
	check_sz(t, 4096, "4.1KB")
	check_sz(t, 999_999, "1MB")
	check_sz(t, 12_400_000, "12.4MB")
	check_sz(t, 512_000_000, "512MB")
	check_sz(t, 1_230_000_000, "1.23GB")
	check_sz(t, 2_500_000_000_000, "2.5TB")

	// Reclaimable formatting
	check_rec :: proc(t: ^testing.T, rec: u64, tot: u64, expected: string) {
		s := format_df_reclaimable(rec, tot)
		defer delete(s)
		testing.expect_value(t, s, expected)
	}
	check_rec(t, 0, 0, "0B")
	check_rec(t, 0, 1000, "0B (0%)")
	check_rec(t, 512_000_000, 1_024_000_000, "512MB (50%)")
	check_rec(t, 4096, 4096, "4.1KB (100%)")

	// cmd_system dispatch
	testing.expect_value(t, cmd_system([]string{"--help"}), 0)
	testing.expect_value(t, cmd_system([]string{"df", "--help"}), 0)
	testing.expect_value(t, cmd_system([]string{"df", "-h"}), 0)
	testing.expect_value(t, cmd_system([]string{"df", "--bogus"}), 2)
	testing.expect_value(t, cmd_system([]string{"unknown-subcmd"}), 2)
}

@(test)
test_system_df_empty_home_is_read_only_and_zeroed :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_df_empty_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}

	// Nonexistent $DOKAR_HOME produces clean zeroed report without creating directories.
	r0 := collect_system_df_in_dir(base)
	defer destroy_system_df_report(&r0)
	testing.expect(t, !os.exists(base), "system df must not create nonexistent DOKAR_HOME")
	testing.expect_value(t, r0.images_summary.total_count, 0)
	testing.expect_value(t, r0.images_summary.size_bytes, u64(0))
	testing.expect_value(t, r0.containers_summary.total_count, 0)
	testing.expect_value(t, r0.containers_summary.size_bytes, u64(0))
	testing.expect_value(t, r0.volumes_summary.total_count, 0)
	testing.expect_value(t, r0.volumes_summary.size_bytes, u64(0))
	testing.expect_value(t, r0.build_cache_summary.total_count, 0)
	testing.expect_value(t, r0.build_cache_summary.size_bytes, u64(0))

	// Empty existing $DOKAR_HOME stays untouched.
	testing.expect(t, os.make_directory_all(base) == nil, "mkdir empty base")
	r1 := collect_system_df_in_dir(base)
	defer destroy_system_df_report(&r1)
	entries, derr := os.read_all_directory_by_path(base, context.allocator)
	testing.expect(t, derr == nil, "read empty base")
	defer os.file_info_slice_delete(entries, context.allocator)
	testing.expect_value(t, len(entries), 0)

	// Default summary table
	tbl, terr, tok := format_system_df_output_checked(r1, System_DF_CLI_Options{}, 1700003600)
	testing.expect(t, tok && len(terr) == 0, "default summary table ok")
	defer delete(tbl)
	testing.expect(t, strings.contains(tbl, "TYPE"), "header TYPE")
	testing.expect(t, strings.contains(tbl, "TOTAL"), "header TOTAL")
	testing.expect(t, strings.contains(tbl, "ACTIVE"), "header ACTIVE")
	testing.expect(t, strings.contains(tbl, "SIZE"), "header SIZE")
	testing.expect(t, strings.contains(tbl, "RECLAIMABLE"), "header RECLAIMABLE")
	testing.expect(t, strings.contains(tbl, "Images"), "row Images")
	testing.expect(t, strings.contains(tbl, "Containers"), "row Containers")
	testing.expect(t, strings.contains(tbl, "Local Volumes"), "row Local Volumes")
	testing.expect(t, strings.contains(tbl, "Build Cache"), "row Build Cache")

	// Verbose empty output
	vout, verr, vok := format_system_df_output_checked(r1, System_DF_CLI_Options{verbose = true}, 1700003600)
	testing.expect(t, vok && len(verr) == 0, "verbose empty ok")
	defer delete(vout)
	testing.expect(t, strings.contains(vout, "Images space usage:"), "verbose images heading")
	testing.expect(t, strings.contains(vout, "Containers space usage:"), "verbose containers heading")
	testing.expect(t, strings.contains(vout, "Local Volumes space usage:"), "verbose volumes heading")
	testing.expect(t, strings.contains(vout, "Build cache usage: 0B"), "verbose build cache heading")

	// Invalid template field rejected
	_, bad_err, bad_ok := format_system_df_output_checked(r1, System_DF_CLI_Options{format = "{{.BogusField}}"}, 1700003600)
	testing.expect(t, !bad_ok, "invalid template field rejected")
	delete(bad_err)
}

@(test)
test_system_df_populated_sparse_hardlink_verbose_and_templates :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_df_pop_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	env := Env_Paths{dokar_home = base}
	cdir := resolve_containers_dir(env)
	ldir := resolve_logs_dir(env)
	vdir := resolve_volumes_dir(env)
	sdir := resolve_oci_store_dir(env)
	sroot := resolve_container_storage_root(env)
	bdir := resolve_build_cache_dir(env)
	defer {
		delete(cdir)
		delete(ldir)
		delete(vdir)
		delete(sdir)
		delete(sroot)
		delete(bdir)
	}
	testing.expect(t, os.make_directory_all(ldir) == nil, "mkdir logs")

	// 1. Populate OCI store: 2 images sharing a common layer blob + unique rootfs images (one sparse 32 MiB!) + orphan blob.
	store, serr := oci.store_open(sdir)
	testing.expect_value(t, serr, oci.OCI_Error.None)
	testing.expect(t, os.make_directory_all(store.rootfs_dir) == nil, "mkdir rootfs")

	hex_used := "1111111111111111111111111111111111111111111111111111111111111111"
	hex_free := "2222222222222222222222222222222222222222222222222222222222222222"
	hex_shared := "3333333333333333333333333333333333333333333333333333333333333333"
	hex_orphan := "4444444444444444444444444444444444444444444444444444444444444444"

	used_rootfs := fmt.aprintf("%s/%s.img", store.rootfs_dir, hex_used)
	free_rootfs := fmt.aprintf("%s/%s.img", store.rootfs_dir, hex_free)
	shared_blob := fmt.aprintf("%s/%s", store.blobs_dir, hex_shared)
	orphan_blob := fmt.aprintf("%s/%s", store.blobs_dir, hex_orphan)
	defer { delete(used_rootfs); delete(free_rootfs); delete(shared_blob); delete(orphan_blob) }

	// Create a 32 MiB sparse file for used_rootfs with only 4 KiB written so we verify st_blocks * 512!
	{
		c_sparse := strings.clone_to_cstring(used_rootfs)
		defer delete(c_sparse)
		fd := posix.open(c_sparse, {.RDWR, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
		testing.expect(t, fd >= 0, "open sparse rootfs")
		if fd >= 0 {
			buf: [4096]u8
			for bi in 0 ..< len(buf) do buf[bi] = 'A'
			_ = posix.write(fd, &buf[0], len(buf))
			testing.expect(t, posix.ftruncate(fd, 32 * 1024 * 1024) == .OK, "ftruncate sparse 32 MiB")
			posix.close(fd)
		}
	}

	payload_16k := make([]u8, 16 * 1024)
	defer delete(payload_16k)
	for i in 0 ..< len(payload_16k) do payload_16k[i] = u8((i * 7 + 3) & 0xFF)

	testing.expect(t, os.write_entire_file(free_rootfs, payload_16k) == nil, "write free_rootfs")
	testing.expect(t, os.write_entire_file(shared_blob, payload_16k) == nil, "write shared_blob")
	testing.expect(t, os.write_entire_file(orphan_blob, payload_16k) == nil, "write orphan_blob")

	shared_dig := fmt.aprintf("sha256:%s", hex_shared)
	defer delete(shared_dig)
	append(&store.index.layer_digests, strings.clone(shared_dig, store.allocator))
	append(&store.index.layer_digests, strings.clone(shared_dig, store.allocator))

	append_soa(&store.index.entries, oci.Image_Index_Entry{
		canonical_ref   = strings.clone("registry-1.docker.io/library/alpine:3.21", store.allocator),
		registry        = strings.clone(oci.DEFAULT_REGISTRY, store.allocator),
		repository      = strings.clone("library/alpine", store.allocator),
		tag             = strings.clone("3.21", store.allocator),
		manifest_digest = strings.clone(fmt.tprintf("sha256:%s", hex_used), store.allocator),
		config_digest   = strings.clone(fmt.tprintf("sha256:%s", hex_used), store.allocator),
		total_size      = 16 * 1024,
		pulled_at       = 1700000100,
		layer_start     = 0,
		layer_count     = 1,
	})
	append_soa(&store.index.entries, oci.Image_Index_Entry{
		canonical_ref   = strings.clone("registry-1.docker.io/library/unused:1.0", store.allocator),
		registry        = strings.clone(oci.DEFAULT_REGISTRY, store.allocator),
		repository      = strings.clone("library/unused", store.allocator),
		tag             = strings.clone("1.0", store.allocator),
		manifest_digest = strings.clone(fmt.tprintf("sha256:%s", hex_free), store.allocator),
		config_digest   = strings.clone(fmt.tprintf("sha256:%s", hex_free), store.allocator),
		total_size      = 16 * 1024,
		pulled_at       = 1700000050,
		layer_start     = 1,
		layer_count     = 1,
	})
	testing.expect_value(t, oci.store_save_index(&store), oci.OCI_Error.None)
	oci.store_close(&store)

	// 2. Populate volumes: vol_live (mounted) and vol_unused (unmounted).
	v_live_mp, _, vok1 := ensure_named_volume(vdir, "vol_live")
	v_free_mp, _, vok2 := ensure_named_volume(vdir, "vol_unused")
	defer { delete(v_live_mp); delete(v_free_mp) }
	testing.expect(t, vok1 && vok2, "create volumes")
	v_live_f := fmt.aprintf("%s/db.dat", v_live_mp)
	v_free_f := fmt.aprintf("%s/stale.dat", v_free_mp)
	defer { delete(v_live_f); delete(v_free_f) }
	testing.expect(t, os.write_entire_file(v_live_f, payload_16k) == nil, "write vol_live data")
	testing.expect(t, os.write_entire_file(v_free_f, payload_16k) == nil, "write vol_unused data")

	// 3. Populate containers: 1 running + 1 stopped (with a hardlink to verify inode dedup!).
	live_sdir := container_storage_dir(sroot, "1111aaaa0001")
	live_rpath := container_rootfs_path(sroot, "1111aaaa0001")
	dead_sdir := container_storage_dir(sroot, "2222bbbb0002")
	dead_rpath := container_rootfs_path(sroot, "2222bbbb0002")
	dead_link := fmt.aprintf("%s/rootfs_hardlink.img", dead_sdir)
	dead_log := container_log_path(ldir, "2222bbbb0002")
	defer {
		delete(live_sdir); delete(live_rpath)
		delete(dead_sdir); delete(dead_rpath); delete(dead_link); delete(dead_log)
	}
	testing.expect(t, os.make_directory_all(live_sdir) == nil, "mkdir live_sdir")
	testing.expect(t, os.make_directory_all(dead_sdir) == nil, "mkdir dead_sdir")
	testing.expect(t, os.write_entire_file(live_rpath, payload_16k) == nil, "write live rootfs")
	testing.expect(t, os.write_entire_file(dead_rpath, payload_16k) == nil, "write dead rootfs")
	{
		c_src := strings.clone_to_cstring(dead_rpath)
		c_dst := strings.clone_to_cstring(dead_link)
		defer { delete(c_src); delete(c_dst) }
		testing.expect(t, posix.link(c_src, c_dst) == .OK, "create hardlink in stopped container dir")
	}
	testing.expect(t, os.write_entire_file(dead_log, transmute([]u8)string("done\n")) == nil, "write dead log")

	live_mounts := []vmm.Bind_Mount{
		{kind = .Volume, volume_name = "vol_live", host_path = v_live_mp, guest_path = "/data"},
	}
	p_live, ok_live := save_container_record(cdir, Container_Record{
		id               = "1111aaaa0001",
		name             = "live-svc",
		pid              = 50011,
		image            = "alpine:3.21",
		command          = "sleep 60",
		created_unix     = 1700001000,
		mem_mib          = 128,
		vcpus            = 1,
		mounts           = live_mounts,
		network_mode     = "user",
		status           = "running",
		rootfs_path      = live_rpath,
		rootfs_owned     = true,
		base_rootfs_path = used_rootfs,
	})
	defer delete(p_live)
	testing.expect(t, ok_live, "save live container")

	p_dead, ok_dead := save_container_record(cdir, Container_Record{
		id            = "2222bbbb0002",
		name          = "stopped-job",
		pid           = 0,
		image         = "busybox:1.37",
		command       = "echo done",
		created_unix  = 1700000500,
		finished_unix = 1700000600,
		mem_mib       = 128,
		vcpus         = 1,
		network_mode  = "user",
		status        = "exited",
		exit_code     = 0,
		log_path      = dead_log,
		rootfs_path   = dead_rpath,
		rootfs_owned  = true,
	})
	defer delete(p_dead)
	testing.expect(t, ok_dead, "save dead container")

	// 4. Populate build-cache: 2 step entries + 1 persistent mount directory.
	mounts_dir := fmt.aprintf("%s/mounts/cache-id-1", bdir)
	bc_e1 := fmt.aprintf("%s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json", bdir)
	bc_e2 := fmt.aprintf("%s/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.json", bdir)
	bc_mf := fmt.aprintf("%s/pkg.bin", mounts_dir)
	defer { delete(mounts_dir); delete(bc_e1); delete(bc_e2); delete(bc_mf) }
	testing.expect(t, os.make_directory_all(mounts_dir) == nil, "mkdir build-cache mount")
	testing.expect(t, os.write_entire_file(bc_e1, transmute([]u8)string(`{"has_layer":true}`)) == nil, "write bc_e1")
	testing.expect(t, os.write_entire_file(bc_e2, transmute([]u8)string(`{"has_layer":false}`)) == nil, "write bc_e2")
	testing.expect(t, os.write_entire_file(bc_mf, payload_16k) == nil, "write bc_mf")

	alive_50011 :: proc(pid: i32) -> bool { return pid == 50011 }
	now_unix :: i64(1700003600)

	rep := collect_system_df_in_dir(base, alive_50011)
	defer destroy_system_df_report(&rep)

	// Verify Images summary & sparse accuracy + shared/unique breakdown
	testing.expect_value(t, rep.images_summary.total_count, 2)
	testing.expect_value(t, rep.images_summary.active_count, 1)
	testing.expect(t, rep.images_summary.size_bytes > 0, "images size > 0")
	testing.expect(t, rep.images_summary.size_bytes < 1024 * 1024, "sparse 32 MiB rootfs must report < 1 MiB allocated")
	testing.expect(t, rep.images_summary.reclaimable_bytes >= 32 * 1024, "reclaimable covers free_rootfs + orphan_blob")
	testing.expect(t, rep.images_summary.reclaimable_bytes < rep.images_summary.size_bytes, "active image & shared blob not reclaimable")
	testing.expect_value(t, len(rep.images), 2)
	if len(rep.images) == 2 {
		// Sorted newest first: alpine:3.21 (pulled_at 1700000100) then unused:1.0 (1700000050)
		testing.expect_value(t, rep.images[0].repository, "alpine")
		testing.expect_value(t, rep.images[0].tag, "3.21")
		testing.expect_value(t, rep.images[0].container_count, 1)
		testing.expect(t, rep.images[0].shared_bytes >= 16 * 1024, "shared_blob counted in shared_bytes")
		testing.expect(t, rep.images[0].unique_bytes > 0 && rep.images[0].unique_bytes < 1024 * 1024, "sparse used_rootfs in unique_bytes")
		testing.expect_value(t, rep.images[1].repository, "unused")
		testing.expect_value(t, rep.images[1].container_count, 0)
		testing.expect(t, rep.images[1].shared_bytes >= 16 * 1024, "unused shares shared_blob")
		testing.expect(t, rep.images[1].unique_bytes >= 16 * 1024, "unused owns free_rootfs")
	}

	// Verify Containers summary & hardlink dedup
	testing.expect_value(t, rep.containers_summary.total_count, 2)
	testing.expect_value(t, rep.containers_summary.active_count, 1)
	testing.expect(t, rep.containers_summary.reclaimable_bytes > 0, "stopped container reclaimable")
	testing.expect(t, rep.containers_summary.reclaimable_bytes < rep.containers_summary.size_bytes, "running container not reclaimable")
	// dead_rpath (16 KiB) + hardlink to same inode must NOT double-count to >= 32 KiB for rootfs!
	for c in rep.containers {
		if c.id == "2222bbbb0002" {
			testing.expect(t, c.size_bytes < 32 * 1024, "hardlink in stopped container must be deduplicated")
		}
	}

	// Verify Local Volumes summary
	testing.expect_value(t, rep.volumes_summary.total_count, 2)
	testing.expect_value(t, rep.volumes_summary.active_count, 1)
	testing.expect(t, rep.volumes_summary.size_bytes >= 32 * 1024, "both volumes counted")
	testing.expect(t, rep.volumes_summary.reclaimable_bytes >= 16 * 1024, "vol_unused reclaimable")
	testing.expect(t, rep.volumes_summary.reclaimable_bytes < rep.volumes_summary.size_bytes, "vol_live protected")

	// Verify Build Cache summary (100% reclaimable when idle)
	testing.expect_value(t, rep.build_cache_summary.total_count, 3)
	testing.expect_value(t, rep.build_cache_summary.active_count, 0)
	testing.expect(t, rep.build_cache_summary.size_bytes >= 16 * 1024, "build-cache size includes mount & metadata")
	testing.expect_value(t, rep.build_cache_summary.reclaimable_bytes, rep.build_cache_summary.size_bytes)

	// Verify -v / --verbose output layout
	vout, verr, vok := format_system_df_output_checked(rep, System_DF_CLI_Options{verbose = true}, now_unix)
	testing.expect(t, vok && len(verr) == 0, "verbose output ok")
	defer delete(vout)
	testing.expect(t, strings.contains(vout, "REPOSITORY"), "verbose images header")
	testing.expect(t, strings.contains(vout, "alpine"), "verbose alpine row")
	testing.expect(t, strings.contains(vout, "unused"), "verbose unused row")
	testing.expect(t, strings.contains(vout, "CONTAINER ID"), "verbose containers header")
	testing.expect(t, strings.contains(vout, "live-svc"), "verbose live-svc row")
	testing.expect(t, strings.contains(vout, "stopped-job"), "verbose stopped-job row")
	testing.expect(t, strings.contains(vout, "VOLUME NAME"), "verbose volumes header")
	testing.expect(t, strings.contains(vout, "vol_live"), "verbose vol_live row")
	testing.expect(t, strings.contains(vout, "vol_unused"), "verbose vol_unused row")
	testing.expect(t, strings.contains(vout, "CACHE ID"), "verbose build cache header")
	testing.expect(t, strings.contains(vout, "exec.cachemount"), "verbose cache mount row")
	testing.expect(t, strings.contains(vout, "regular"), "verbose regular cache row")

	// Verify --format Go template
	tout, terr, tok := format_system_df_output_checked(
		rep,
		System_DF_CLI_Options{format = "{{.Type}}:{{.TotalCount}}/{{.Active}}"},
		now_unix,
	)
	testing.expect(t, tok && len(terr) == 0, "go template format ok")
	defer delete(tout)
	testing.expect_value(t, tout, "Images:2/1\nContainers:2/1\nLocal Volumes:2/1\nBuild Cache:3/0\n")

	// Verify --format table template
	tbl_out, tbl_err, tbl_ok := format_system_df_output_checked(
		rep,
		System_DF_CLI_Options{format = "table {{.Type}}\t{{.TotalCount}}\t{{.Active}}\t{{.Size}}\t{{.Reclaimable}}"},
		now_unix,
	)
	testing.expect(t, tbl_ok && len(tbl_err) == 0, "table format ok")
	defer delete(tbl_out)
	testing.expect(t, strings.has_prefix(tbl_out, "TYPE"), "table format starts with TYPE header")
	testing.expect(t, strings.contains(tbl_out, "100%)"), "build cache shows 100% reclaimable")

	// Verify --format '{{json .}}' emits 4 valid JSON lines with all 5 Docker CLI fields
	jout, jerr, jok := format_system_df_output_checked(
		rep,
		System_DF_CLI_Options{format = "{{json .}}"},
		now_unix,
	)
	testing.expect(t, jok && len(jerr) == 0, "json template format ok")
	defer delete(jout)
	jlines := strings.split(strings.trim_right(jout, "\n"), "\n")
	defer delete(jlines)
	testing.expect_value(t, len(jlines), 4)
	expected_types := [4]string{"Images", "Containers", "Local Volumes", "Build Cache"}
	for line, idx in jlines {
		val, perr := json.parse(transmute([]u8)line)
		testing.expectf(t, perr == .None, "json line %d parse failed: %v", idx, perr)
		if perr == .None {
			defer json.destroy_value(val)
			obj, is_obj := val.(json.Object)
			testing.expect(t, is_obj, "json line is object")
			if is_obj {
				testing.expect_value(t, obj["Type"].(json.String), expected_types[idx])
				_, has_tc := obj["TotalCount"]
				_, has_ac := obj["Active"]
				_, has_sz := obj["Size"]
				_, has_rc := obj["Reclaimable"]
				testing.expect(t, has_tc && has_ac && has_sz && has_rc, "all 5 Docker df JSON keys present")
			}
		}
	}
}
