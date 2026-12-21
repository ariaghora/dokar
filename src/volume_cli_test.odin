package dokar

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "vmm"

@(test)
test_volume_name_validation :: proc(t: ^testing.T) {
	valid := [?]string{
		"a",
		"0",
		"pgdata",
		"my_vol-1.2",
		"AppData.2026_v1",
	}
	for v in valid {
		testing.expectf(t, is_valid_volume_name(v), "expected valid volume name: %q", v)
	}

	invalid := [?]string{
		"",
		".",
		"..",
		"./foo",
		"../foo",
		"/foo",
		"~/foo",
		"-leading-dash",
		"_leading-under",
		".leading-dot",
		"has/slash",
		"has space",
		"bad$char",
		"colon:name",
	}
	for bad in invalid {
		testing.expectf(t, !is_valid_volume_name(bad), "expected invalid volume name: %q", bad)
	}
}

@(test)
test_volume_crud_ls_inspect_rm_and_prune :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_volume_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(base)
	_ = os.remove_all(base)
	testing.expect(t, os.make_directory_all(base) == nil, "create temp base")
	defer _ = os.remove_all(base)

	vdir := fmt.aprintf("%s/volumes", base)
	defer delete(vdir)
	cdir := fmt.aprintf("%s/run/containers", base)
	defer delete(cdir)

	// 1. Create two named volumes (idempotent) + write data into one.
	mp1, e1, ok1 := ensure_named_volume(vdir, "alpha")
	defer delete(mp1)
	defer delete(e1)
	testing.expectf(t, ok1, "create alpha failed: %s", e1)
	testing.expect(t, strings.has_suffix(mp1, "/volumes/alpha/_data"), "mountpoint ends with /volumes/alpha/_data")
	testing.expect(t, os.is_dir(mp1), "alpha _data directory exists")

	// Idempotent second create succeeds with same mountpoint.
	mp1_again, e1b, ok1b := ensure_named_volume(vdir, "alpha")
	defer delete(mp1_again)
	defer delete(e1b)
	testing.expect(t, ok1b, "idempotent second create succeeds")
	testing.expect_value(t, mp1_again, mp1)

	mp2, e2, ok2 := ensure_named_volume(vdir, "beta-1")
	defer delete(mp2)
	defer delete(e2)
	testing.expectf(t, ok2, "create beta-1 failed: %s", e2)

	payload_path := fmt.aprintf("%s/data.bin", mp2)
	defer delete(payload_path)
	testing.expect(t, os.write_entire_file(payload_path, transmute([]u8)string("0123456789abcdef")) == nil, "write data.bin")

	// 2. List volumes (sorted, default table & quiet).
	vols := list_volumes_in_dir(vdir)
	defer destroy_volume_records(vols)
	testing.expect_value(t, len(vols), 2)
	if len(vols) == 2 {
		testing.expect_value(t, vols[0].name, "alpha")
		testing.expect_value(t, vols[1].name, "beta-1")
	}

	tbl := format_volume_ls_output(vols, false)
	defer delete(tbl)
	testing.expect(t, strings.contains(tbl, "DRIVER"), "ls table header")
	testing.expect(t, strings.contains(tbl, "alpha"), "ls table contains alpha")
	testing.expect(t, strings.contains(tbl, "beta-1"), "ls table contains beta-1")

	quiet := format_volume_ls_output(vols, true)
	defer delete(quiet)
	testing.expect_value(t, quiet, "alpha\nbeta-1\n")

	// 3. Inspect volume JSON array (valid JSON with Name, Driver, Mountpoint, CreatedAt).
	insp_json, insp_errs, insp_code := inspect_volumes_in_dir(vdir, []string{"alpha", "missing_vol"})
	defer {
		delete(insp_json)
		for err in insp_errs do delete(err)
		delete(insp_errs)
	}
	testing.expect_value(t, insp_code, 1)
	testing.expect_value(t, len(insp_errs), 1)

	jval, jerr := json.parse(transmute([]u8)insp_json)
	testing.expect_value(t, jerr, json.Error.None)
	defer json.destroy_value(jval)
	if arr, is_arr := jval.(json.Array); is_arr {
		testing.expect_value(t, len(arr), 1)
		if len(arr) == 1 {
			if obj, is_obj := arr[0].(json.Object); is_obj {
				n := json_obj_string(obj, "Name")
				d := json_obj_string(obj, "Driver")
				m := json_obj_string(obj, "Mountpoint")
				c := json_obj_string(obj, "CreatedAt")
				defer { delete(n); delete(d); delete(m); delete(c) }
				testing.expect_value(t, n, "alpha")
				testing.expect_value(t, d, "local")
				testing.expect_value(t, m, mp1)
				testing.expect(t, len(c) >= 20 && strings.has_suffix(c, "Z"), "CreatedAt is RFC3339 UTC")
			}
		}
	}

	// 4. Register a running container mounting 'alpha'; rm without -f must fail, prune must keep 'alpha' and delete 'beta-1'.
	running_mounts := []vmm.Bind_Mount{
		{
			kind        = .Volume,
			volume_name = "alpha",
			host_path   = mp1,
			guest_path  = "/data",
			read_only   = false,
		},
	}
	rec := Container_Record{
		id           = "aabbccddeeff",
		name         = "db-live",
		pid          = 4242,
		image        = "alpine",
		command      = "sleep 60",
		created_unix = 1700000000,
		mem_mib      = 128,
		vcpus        = 1,
		mounts       = running_mounts,
		network_mode = "user",
		status       = "running",
	}
	spath, sok := save_container_record(cdir, rec)
	defer delete(spath)
	testing.expect(t, sok, "save running container record")

	// Mock alive function treating PID 4242 as alive.
	alive_4242 :: proc(pid: i32) -> bool { return pid == 4242 }

	rm_out1, rm_code1 := remove_volumes_in_dir(vdir, cdir, []string{"alpha"}, false, alive_4242)
	defer destroy_volume_rm_outcomes(rm_out1)
	testing.expect_value(t, rm_code1, 1)
	testing.expect(t, len(rm_out1) == 1 && !rm_out1[0].removed && strings.contains(rm_out1[0].err_msg, "in use"), "refuse rm of in-use volume")
	testing.expect(t, os.is_dir(mp1), "alpha still exists after refused rm")

	// Prune removes unreferenced 'beta-1' (reporting reclaimed bytes) and preserves 'alpha'.
	prune_res, prune_code := prune_volumes_in_dir(vdir, cdir, alive_4242)
	defer destroy_volume_prune_result(&prune_res)
	testing.expect_value(t, prune_code, 0)
	testing.expect_value(t, len(prune_res.deleted), 1)
	if len(prune_res.deleted) == 1 {
		testing.expect_value(t, prune_res.deleted[0], "beta-1")
	}
	testing.expect(t, prune_res.bytes_reclaimed >= 16, "reclaimed bytes includes beta-1 data.bin")
	testing.expect(t, !os.is_dir(mp2), "beta-1 removed by prune")
	testing.expect(t, os.is_dir(mp1), "alpha preserved by prune")

	// Force-remove 'alpha' even while mounted.
	rm_out2, rm_code2 := remove_volumes_in_dir(vdir, cdir, []string{"alpha"}, true, alive_4242)
	defer destroy_volume_rm_outcomes(rm_out2)
	testing.expect_value(t, rm_code2, 0)
	testing.expect(t, len(rm_out2) == 1 && rm_out2[0].removed, "rm -f removes in-use volume")
	testing.expect(t, !os.is_dir(mp1), "alpha removed after rm -f")

	// Removing nonexistent volume: without -f fails (exit 1), with -f skips cleanly (exit 0).
	rm_miss, rm_miss_code := remove_volumes_in_dir(vdir, cdir, []string{"nope"}, false, alive_4242)
	defer destroy_volume_rm_outcomes(rm_miss)
	testing.expect_value(t, rm_miss_code, 1)

	rm_miss_f, rm_miss_f_code := remove_volumes_in_dir(vdir, cdir, []string{"nope"}, true, alive_4242)
	defer destroy_volume_rm_outcomes(rm_miss_f)
	testing.expect_value(t, rm_miss_f_code, 0)
}

@(test)
test_validate_and_canonicalize_named_anonymous_and_single_file_mounts :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar_vol_canon_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer delete(base)
	_ = os.remove_all(base)
	testing.expect(t, os.make_directory_all(base) == nil, "create temp base")
	defer _ = os.remove_all(base)

	vdir := fmt.aprintf("%s/volumes", base)
	defer delete(vdir)

	conf_file := fmt.aprintf("%s/nginx.conf", base)
	defer delete(conf_file)
	testing.expect(t, os.write_entire_file(conf_file, transmute([]u8)string("events {}\n")) == nil, "write nginx.conf")

	m_vol, _, ok_v := parse_volume_spec("pgdata:/var/lib/postgresql/data", base)
	defer destroy_bind_mount(&m_vol)
	testing.expect(t, ok_v, "parse named volume")

	m_anon, _, ok_a := parse_volume_spec("/tmp/scratch", base)
	defer destroy_bind_mount(&m_anon)
	testing.expect(t, ok_a, "parse anonymous volume")

	m_file, _, ok_f := parse_volume_spec("./nginx.conf:/etc/nginx/nginx.conf:ro", base)
	defer destroy_bind_mount(&m_file)
	testing.expect(t, ok_f, "parse single-file bind mount")

	raw_mounts := []vmm.Bind_Mount{m_vol, m_anon, m_file}
	canon, err, ok := validate_and_canonicalize_bind_mounts(raw_mounts, context.allocator, vdir, true)
	defer {
		destroy_bind_mounts(canon)
		delete(canon)
		delete(err)
	}
	testing.expectf(t, ok, "validate_and_canonicalize_bind_mounts failed: %s", err)
	testing.expect_value(t, len(canon), 3)
	if len(canon) == 3 {
		testing.expect_value(t, canon[0].kind, vmm.Mount_Kind.Volume)
		testing.expect_value(t, canon[0].volume_name, "pgdata")
		testing.expect(t, os.is_dir(canon[0].host_path), "named volume _data created on demand")
		testing.expect_value(t, canon[0].is_file, false)

		testing.expect_value(t, canon[1].kind, vmm.Mount_Kind.Volume)
		testing.expect_value(t, canon[1].is_anonymous, true)
		testing.expect_value(t, len(canon[1].volume_name), 64)
		testing.expect(t, os.is_dir(canon[1].host_path), "anonymous volume _data created on demand")

		testing.expect_value(t, canon[2].kind, vmm.Mount_Kind.Bind)
		testing.expect_value(t, canon[2].is_file, true)
		testing.expect_value(t, canon[2].read_only, true)
		testing.expect(t, strings.has_suffix(canon[2].host_path, "/nginx.conf"), "canonical single-file path")
	}

	// Verify container record JSON roundtrip preserves volume type/name and single-file flag.
	cdir := fmt.aprintf("%s/containers", base)
	defer delete(cdir)
	rec := Container_Record{
		id           = "112233445566",
		name         = "app-vol",
		pid          = 9999,
		image        = "alpine",
		command      = "sh",
		created_unix = 1700000001,
		mem_mib      = 128,
		vcpus        = 1,
		mounts       = canon,
		network_mode = "user",
		status       = "running",
	}
	sp, sok := save_container_record(cdir, rec)
	defer delete(sp)
	testing.expect(t, sok, "save container record with volumes & file mounts")

	loaded, lok := load_container_record(sp)
	defer destroy_container_record(&loaded)
	testing.expect(t, lok, "load container record")
	testing.expect_value(t, len(loaded.mounts), 3)
	if len(loaded.mounts) == 3 {
		testing.expect_value(t, loaded.mounts[0].kind, vmm.Mount_Kind.Volume)
		testing.expect_value(t, loaded.mounts[0].volume_name, "pgdata")
		testing.expect_value(t, loaded.mounts[2].kind, vmm.Mount_Kind.Bind)
		testing.expect_value(t, loaded.mounts[2].is_file, true)
		testing.expect_value(t, loaded.mounts[2].read_only, true)
	}
}
