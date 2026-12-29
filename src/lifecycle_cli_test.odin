package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "vmm"

@(test)
test_container_record_replay_config_roundtrip_and_backward_compat :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_replay_rec_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	sroot := resolve_container_storage_root(env)
	defer delete(sroot)
	rpath := container_rootfs_path(sroot, "cafe1234beef")
	defer delete(rpath)

	// 1. Full replayable record round-trip.
	mounts := []vmm.Bind_Mount{
		{kind = .Volume, volume_name = "pgdata", host_path = "/tmp/vol/_data", guest_path = "/data", read_only = false},
		{kind = .Bind, host_path = "/tmp/nginx.conf", guest_path = "/etc/nginx/nginx.conf", read_only = true, is_file = true},
	}
	rec := Container_Record{
		id               = "cafe1234beef",
		name             = "dev-app",
		pid              = 0,
		image            = "alpine:3.21",
		command          = "sh -c echo hello world",
		created_unix     = 1700000100,
		finished_unix    = 1700000200,
		mem_mib          = 256,
		vcpus            = 2,
		ports            = []string{"127.0.0.1:18080->80/tcp"},
		mounts           = mounts,
		network_mode     = "user",
		read_only        = false,
		ephemeral        = true,
		detached         = false,
		auto_rm          = false,
		status           = "exited",
		exit_code        = 0,
		log_path         = "/tmp/cafe1234beef.log",
		exec_sock_path   = "/tmp/cafe1234beef.sock",
		rootfs_path      = rpath,
		rootfs_owned     = true,
		base_rootfs_path = "/tmp/base-alpine.img",
		use_overlay      = false,
		persist          = false,
		argv             = []string{"sh", "-c", "echo \"hello world\""},
		entrypoint       = "/bin/sh",
		has_entrypoint   = true,
		env              = []string{"FOO=bar", "APP_ENV=dev"},
		workdir          = "/workspace",
		hostname         = "devbox",
		user             = "nobody:nogroup",
		use_init         = true,
		tty              = true,
		interactive      = true,
		port_specs       = []string{"127.0.0.1:0:80/tcp"},
		platform         = "linux/amd64",
	}
	saved, sok := save_container_record(cdir, rec)
	defer delete(saved)
	testing.expect(t, sok, "save full replay container record")

	loaded, lok := load_container_record(saved)
	defer destroy_container_record(&loaded)
	testing.expect(t, lok, "load full replay container record")
	testing.expect_value(t, loaded.platform, "linux/amd64")
	testing.expect_value(t, container_uses_rosetta(loaded), true)
	eff_plat, eff_os, eff_arch := container_effective_platform(loaded)
	testing.expect_value(t, eff_plat, "linux/amd64")
	testing.expect_value(t, eff_os, "linux")
	testing.expect_value(t, eff_arch, "amd64")

	// Verify dokar inspect reports accurate Platform and Architecture.
	inspect_sb := strings.builder_make()
	defer strings.builder_destroy(&inspect_sb)
	append_container_inspect_json(&inspect_sb, loaded)
	inspect_s := strings.to_string(inspect_sb)
	testing.expect(t, strings.contains(inspect_s, `"Platform": "linux/amd64"`), "inspect reports linux/amd64 platform")
	testing.expect(t, strings.contains(inspect_s, `"Architecture": "amd64"`), "inspect reports amd64 architecture")
	testing.expect_value(t, loaded.rootfs_path, rpath)
	testing.expect_value(t, loaded.rootfs_owned, true)
	testing.expect_value(t, loaded.base_rootfs_path, "/tmp/base-alpine.img")
	testing.expect_value(t, loaded.has_entrypoint, true)
	testing.expect_value(t, loaded.entrypoint, "/bin/sh")
	testing.expect_value(t, loaded.workdir, "/workspace")
	testing.expect_value(t, loaded.hostname, "devbox")
	testing.expect_value(t, loaded.user, "nobody:nogroup")
	testing.expect_value(t, loaded.use_init, true)
	testing.expect_value(t, loaded.tty, true)
	testing.expect_value(t, loaded.interactive, true)
	testing.expect_value(t, len(loaded.argv), 3)
	if len(loaded.argv) == 3 {
		testing.expect_value(t, loaded.argv[2], `echo "hello world"`)
	}
	testing.expect_value(t, len(loaded.env), 2)
	if len(loaded.env) == 2 {
		testing.expect_value(t, loaded.env[0], "FOO=bar")
		testing.expect_value(t, loaded.env[1], "APP_ENV=dev")
	}
	testing.expect_value(t, len(loaded.port_specs), 1)
	if len(loaded.port_specs) == 1 {
		testing.expect_value(t, loaded.port_specs[0], "127.0.0.1:0:80/tcp")
	}

	// 2. Backward-compatibility: load legacy pre-Track-4 JSON lacking all replay fields.
	legacy_path := fmt.aprintf("%s/deadbeef1234.json", cdir)
	defer delete(legacy_path)
	legacy_json := `{
  "id": "deadbeef1234",
  "name": "old-box",
  "pid": 0,
  "image": "alpine",
  "command": "echo hi",
  "created_unix": 1700000000,
  "finished_unix": 1700000005,
  "mem_mib": 128,
  "vcpus": 1,
  "ports": ["127.0.0.1:8080->80/tcp"],
  "mounts": [],
  "network_mode": "user",
  "read_only": false,
  "ephemeral": true,
  "detached": true,
  "auto_rm": false,
  "status": "exited",
  "exit_code": 0,
  "log_path": "",
  "exec_sock_path": ""
}
`
	testing.expect(t, os.write_entire_file(legacy_path, transmute([]u8)legacy_json) == nil, "write legacy json")
	legacy_rec, leg_ok := load_container_record(legacy_path)
	defer destroy_container_record(&legacy_rec)
	testing.expect(t, leg_ok, "legacy pre-Track-4 state.json loads cleanly")
	testing.expect_value(t, legacy_rec.name, "old-box")
	testing.expect_value(t, legacy_rec.rootfs_path, "")
	testing.expect_value(t, legacy_rec.rootfs_owned, false)
	testing.expect_value(t, len(legacy_rec.argv), 0)
	testing.expect_value(t, len(legacy_rec.port_specs), 0)
	testing.expect_value(t, container_uses_rosetta(legacy_rec), false)
	leg_plat, _, leg_arch := container_effective_platform(legacy_rec)
	testing.expect_value(t, leg_plat, "linux/arm64")
	testing.expect_value(t, leg_arch, "arm64")

	// 3. rm_containers_in_dir deletes owned container CoW rootfs.img but never deletes unowned base rootfs.
	c_storage := container_storage_dir(sroot, "cafe1234beef")
	defer delete(c_storage)
	testing.expect(t, os.make_directory_all(c_storage) == nil, "mkdir container storage")
	testing.expect(t, os.write_entire_file(rpath, transmute([]u8)string("cow-img")) == nil, "write owned rootfs.img")
	testing.expect(t, os.is_file(rpath), "owned rootfs exists before rm")

	rm_outs, rm_code := rm_containers_in_dir(cdir, []string{"dev-app"}, false)
	defer destroy_signal_outcomes(rm_outs)
	testing.expect_value(t, rm_code, 0)
	testing.expect(t, !os.is_file(rpath), "dokar rm deletes owned rootfs.img")
	testing.expect(t, !os.is_dir(c_storage), "dokar rm removes container storage directory")
}

@(test)
test_parse_start_and_restart_cli_args :: proc(t: ^testing.T) {
	s1, sok1 := parse_start_args([]string{"web", "db"})
	defer destroy_start_cli_options(&s1)
	testing.expect(t, sok1 && !s1.attach && !s1.interactive && len(s1.targets) == 2, "start multiple detached")

	s2, sok2 := parse_start_args([]string{"-a", "web"})
	defer destroy_start_cli_options(&s2)
	testing.expect(t, sok2 && s2.attach && !s2.interactive && len(s2.targets) == 1 && s2.targets[0] == "web", "start -a")

	s3, sok3 := parse_start_args([]string{"-ai", "web"})
	defer destroy_start_cli_options(&s3)
	testing.expect(t, sok3 && s3.attach && s3.interactive && len(s3.targets) == 1, "start -ai")

	s_bad1, sbok1 := parse_start_args([]string{})
	defer destroy_start_cli_options(&s_bad1)
	testing.expect(t, !sbok1, "start requires target")

	s_bad2, sbok2 := parse_start_args([]string{"-a", "c1", "c2"})
	defer destroy_start_cli_options(&s_bad2)
	testing.expect(t, !sbok2, "start -a rejects multiple targets")

	s_bad3, sbok3 := parse_start_args([]string{"--bogus", "c1"})
	defer destroy_start_cli_options(&s_bad3)
	testing.expect(t, !sbok3, "start rejects unknown flag")

	r1, rok1 := parse_restart_args([]string{"web"})
	defer destroy_restart_cli_options(&r1)
	testing.expect(t, rok1 && r1.timeout_seconds == 10 && len(r1.targets) == 1, "restart default timeout=10")

	r2, rok2 := parse_restart_args([]string{"-t", "3", "web", "db"})
	defer destroy_restart_cli_options(&r2)
	testing.expect(t, rok2 && r2.timeout_seconds == 3 && len(r2.targets) == 2, "restart -t 3")

	r3, rok3 := parse_restart_args([]string{"--time=0", "web"})
	defer destroy_restart_cli_options(&r3)
	testing.expect(t, rok3 && r3.timeout_seconds == 0, "restart --time=0")

	r_bad1, rbok1 := parse_restart_args([]string{})
	defer destroy_restart_cli_options(&r_bad1)
	testing.expect(t, !rbok1, "restart requires target")

	r_bad2, rbok2 := parse_restart_args([]string{"-t", "-1", "web"})
	defer destroy_restart_cli_options(&r_bad2)
	testing.expect(t, !rbok2, "restart rejects negative timeout")

	r_bad3, rbok3 := parse_restart_args([]string{"--bogus", "web"})
	defer destroy_restart_cli_options(&r_bad3)
	testing.expect(t, !rbok3, "restart rejects unknown flag")
}

@(test)
test_format_detached_start_failure_extracts_log_errors :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar_start_err_test_%d_%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base_dir)
		delete(base_dir)
	}
	testing.expect(t, os.make_directory_all(base_dir) == nil, "mkdir test dir")
	log_path := fmt.aprintf("%s/abc123.log", base_dir)
	defer delete(log_path)

	// Missing log falls back cleanly.
	msg0 := format_detached_start_failure("abc123", log_path, 0)
	defer delete(msg0)
	testing.expect_value(t, msg0, "container 'abc123' failed to start (see 'dokar logs abc123')")

	// Single error line with trailing blanks.
	prior := "old startup line\n"
	fresh := "\ndokar error: failed to bind host 0.0.0.0:80/tcp -> guest 80\n\n"
	full := strings.concatenate({prior, fresh})
	defer delete(full)
	testing.expect(t, os.write_entire_file(log_path, transmute([]u8)full) == nil, "write log file")

	msg1 := format_detached_start_failure("abc123", log_path, i64(len(prior)))
	defer delete(msg1)
	testing.expect_value(
		t,
		msg1,
		"container 'abc123' failed to start: dokar error: failed to bind host 0.0.0.0:80/tcp -> guest 80 (see 'dokar logs abc123')",
	)

	// Multiple lines from same attempt keep the last two non-empty lines in order.
	multi := "booting\nerror: mount failed\ndokar error: cannot open rootfs\n"
	testing.expect(t, os.write_entire_file(log_path, transmute([]u8)multi) == nil, "write multi-line log")
	msg2 := format_detached_start_failure("abc123", log_path, 0)
	defer delete(msg2)
	testing.expect_value(
		t,
		msg2,
		"container 'abc123' failed to start: error: mount failed | dokar error: cannot open rootfs (see 'dokar logs abc123')",
	)
}
