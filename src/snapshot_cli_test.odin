package dokar

import "core:strings"
import "core:testing"

import "snapshot"

@(test)
test_parse_snapshot_create_args_variants :: proc(t: ^testing.T) {
	opts, ok := parse_snapshot_create_args([]string{"alpine", "warm-alpine"})
	testing.expect(t, ok, "basic image snapshot create should parse")
	testing.expect_value(t, opts.target, "alpine")
	testing.expect_value(t, opts.snapshot_name, "warm-alpine")
	testing.expect_value(t, opts.cpus, resolve_default_run_cpus())
	testing.expect_value(t, opts.mem_mib, resolve_default_run_mem_mib())
	testing.expect_value(t, opts.enable_net, true)
	testing.expect_value(t, opts.force, false)

	opts2, ok2 := parse_snapshot_create_args([]string{"--cpus", "2", "-m", "256m", "--network=none", "--force", "web-1", "snap_v1.2"})
	testing.expect(t, ok2, "flagged snapshot create should parse")
	testing.expect_value(t, opts2.cpus, u32(2))
	testing.expect_value(t, opts2.mem_mib, u64(256))
	testing.expect_value(t, opts2.enable_net, false)
	testing.expect_value(t, opts2.force, true)
	testing.expect_value(t, opts2.target, "web-1")
	testing.expect_value(t, opts2.snapshot_name, "snap_v1.2")

	opts3, ok3 := parse_snapshot_create_args([]string{"--cpus", "1", "-m", "128", "alpine", "small-snap"})
	testing.expect(t, ok3, "explicit small snapshot resources should parse")
	testing.expect_value(t, opts3.cpus, u32(1))
	testing.expect_value(t, opts3.mem_mib, u64(128))

	opts_amd64, ok_amd64 := parse_snapshot_create_args([]string{"--platform", "linux/amd64", "alpine", "amd64-snap"})
	testing.expect(t, ok_amd64, "--platform linux/amd64 parses so cmd_snapshot_create can return clear Rosetta error")
	testing.expect_value(t, opts_amd64.platform, "linux/amd64")
	testing.expect_value(t, opts_amd64.target_arch, "amd64")
	testing.expect_value(t, opts_amd64.platform_explicit, true)

	opts_arm64, ok_arm64 := parse_snapshot_create_args([]string{"--platform=arm64", "alpine", "arm64-snap"})
	testing.expect(t, ok_arm64, "--platform=arm64 parses")
	testing.expect_value(t, opts_arm64.platform, "linux/arm64")
	testing.expect_value(t, opts_arm64.target_arch, "arm64")

	_, bad_plat := parse_snapshot_create_args([]string{"--platform", "windows/amd64", "alpine", "bad-snap"})
	testing.expect(t, !bad_plat, "unsupported platform must be rejected")

	// Invalid snapshot name (path traversal) must fail.
	_, bad_name := parse_snapshot_create_args([]string{"alpine", "../escape"})
	testing.expect(t, !bad_name, "invalid snapshot name must be rejected")

	// Missing snapshot name must fail.
	_, missing_name := parse_snapshot_create_args([]string{"alpine"})
	testing.expect(t, !missing_name, "missing snapshot name must be rejected")
}

@(test)
test_parse_snapshot_ls_and_rm_args :: proc(t: ^testing.T) {
	ls_opts, ls_ok := parse_snapshot_ls_args([]string{"-q"})
	testing.expect(t, ls_ok)
	testing.expect_value(t, ls_opts.quiet, true)

	_, ls_bad := parse_snapshot_ls_args([]string{"--unknown"})
	testing.expect(t, !ls_bad)

	rm_opts, rm_ok := parse_snapshot_rm_args([]string{"snap1", "snap2"})
	testing.expect(t, rm_ok)
	testing.expect_value(t, len(rm_opts.names), 2)
	testing.expect_value(t, rm_opts.names[0], "snap1")
	testing.expect_value(t, rm_opts.names[1], "snap2")

	_, rm_empty := parse_snapshot_rm_args([]string{})
	testing.expect(t, !rm_empty)
}

@(test)
test_parse_run_from_snapshot_options :: proc(t: ^testing.T) {
	opts, ok := parse_run_args([]string{"--rm", "--from-snapshot", "warm-alpine", "--verbose-boot", "echo", "hello"})
	defer destroy_run_cli_options(&opts)
	testing.expect(t, ok, "run --from-snapshot with command should parse")
	testing.expect_value(t, opts.has_from_snapshot, true)
	testing.expect_value(t, opts.from_snapshot, "warm-alpine")
	testing.expect_value(t, opts.has_image_ref, false)
	testing.expect_value(t, opts.auto_rm, true)
	testing.expect_value(t, opts.verbose_boot, true)
	testing.expect_value(t, len(opts.command), 2)
	testing.expect_value(t, opts.command[0], "echo")
	testing.expect_value(t, opts.command[1], "hello")

	// Reject --from-snapshot combined with host bind mounts or --persist.
	bad_mount, ok_m := parse_run_args([]string{"--from-snapshot", "warm-alpine", "-v", "/tmp:/mnt", "ls"})
	defer destroy_run_cli_options(&bad_mount)
	testing.expect(t, !ok_m, "--from-snapshot with -v bind mount must be rejected")

	bad_persist, ok_p := parse_run_args([]string{"--from-snapshot=warm-alpine", "--persist", "ls"})
	defer destroy_run_cli_options(&bad_persist)
	testing.expect(t, !ok_p, "--from-snapshot with --persist must be rejected")

	bad_name, ok_n := parse_run_args([]string{"--from-snapshot", "../evil", "ls"})
	defer destroy_run_cli_options(&bad_name)
	testing.expect(t, !ok_n, "--from-snapshot with invalid key must be rejected")
}

@(test)
test_format_snapshots_table_and_quiet :: proc(t: ^testing.T) {
	entries := []snapshot.Snapshot_List_Entry{
		{
			info = snapshot.Snapshot_Info{
				name         = "warm-alpine",
				source       = "alpine:3.21",
				mem_mib      = 128,
				vcpus        = 2,
				created_unix = 1000,
			},
			disk_bytes = 24 * 1024 * 1024,
		},
	}

	table := format_snapshots_table(entries, false, 1120)
	defer delete(table)
	testing.expect(t, strings.contains(table, "NAME"), "table should contain NAME header")
	testing.expect(t, strings.contains(table, "SOURCE"), "table should contain SOURCE header")
	testing.expect(t, strings.contains(table, "warm-alpine"), "table should contain snapshot name")
	testing.expect(t, strings.contains(table, "alpine:3.21"), "table should contain source")
	testing.expect(t, strings.contains(table, "128 MiB"), "table should contain memory size")
	testing.expect(t, strings.contains(table, "2 minutes ago"), "table should contain relative age")

	quiet := format_snapshots_table(entries, true, 1120)
	defer delete(quiet)
	testing.expect_value(t, quiet, "warm-alpine\n")
}
