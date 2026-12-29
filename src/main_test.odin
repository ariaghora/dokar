package dokar

import "core:strings"
import "core:testing"

import "oci"
import "vmm"

@(private)
exists_none :: proc(path: string) -> bool {
	return false
}

@(private)
exists_all :: proc(path: string) -> bool {
	return true
}

@(private)
exists_only_local_cache :: proc(path: string) -> bool {
	return path == ".cache/Image" || path == ".cache/initramfs.cpio"
}

@(test)
test_resolve_data_dir_precedence :: proc(t: ^testing.T) {
	// DOKAR_HOME takes precedence over XDG_DATA_HOME and HOME.
	d1 := resolve_data_dir_from_env(Env_Paths{
		dokar_home    = "/opt/dokar-data/",
		xdg_data_home = "/xdg/data",
		home          = "/Users/alice",
	})
	defer delete(d1)
	testing.expect_value(t, d1, "/opt/dokar-data")

	// XDG_DATA_HOME/dokar takes precedence over HOME when DOKAR_HOME is empty.
	d2 := resolve_data_dir_from_env(Env_Paths{
		dokar_home    = "",
		xdg_data_home = "/xdg/data/",
		home          = "/Users/alice",
	})
	defer delete(d2)
	testing.expect_value(t, d2, "/xdg/data/dokar")

	// HOME/.local/share/dokar is used when DOKAR_HOME and XDG_DATA_HOME are empty.
	d3 := resolve_data_dir_from_env(Env_Paths{
		dokar_home    = "",
		xdg_data_home = "",
		home          = "/Users/alice/",
	})
	defer delete(d3)
	testing.expect_value(t, d3, "/Users/alice/.local/share/dokar")

	// Falls back to .cache if all env vars are empty.
	d4 := resolve_data_dir_from_env(Env_Paths{})
	defer delete(d4)
	testing.expect_value(t, d4, ".cache")
}

@(test)
test_resolve_asset_prefers_data_dir_over_local_cache :: proc(t: ^testing.T) {
	// Even when both data dir and .cache exist, data dir wins.
	k1 := resolve_asset_path_with(
		"", false, DEFAULT_KERNEL_NAME,
		Env_Paths{dokar_home = "/custom/dokar", xdg_data_home = "/xdg", home = "/Users/alice"},
		exists_all,
	)
	defer delete(k1)
	testing.expect_value(t, k1, "/custom/dokar/Image")

	i1 := resolve_asset_path_with(
		"", false, DEFAULT_INITRD_NAME,
		Env_Paths{xdg_data_home = "/xdg", home = "/Users/alice"},
		exists_all,
	)
	defer delete(i1)
	testing.expect_value(t, i1, "/xdg/dokar/initramfs.cpio")

	k2 := resolve_asset_path_with(
		"", false, DEFAULT_KERNEL_NAME,
		Env_Paths{home = "/Users/alice"},
		exists_all,
	)
	defer delete(k2)
	testing.expect_value(t, k2, "/Users/alice/.local/share/dokar/Image")
}

@(test)
test_resolve_asset_falls_back_to_local_cache :: proc(t: ^testing.T) {
	env := Env_Paths{
		dokar_home = "/nonexistent/dokar",
		home       = "/Users/alice",
	}

	k := resolve_asset_path_with("", false, DEFAULT_KERNEL_NAME, env, exists_only_local_cache)
	defer delete(k)
	testing.expect_value(t, k, ".cache/Image")

	i := resolve_asset_path_with("", false, DEFAULT_INITRD_NAME, env, exists_only_local_cache)
	defer delete(i)
	testing.expect_value(t, i, ".cache/initramfs.cpio")
}

@(test)
test_resolve_asset_returns_default_path_when_neither_exists :: proc(t: ^testing.T) {
	env := Env_Paths{
		home = "/Users/alice",
	}

	k := resolve_asset_path_with("", false, DEFAULT_KERNEL_NAME, env, exists_none)
	defer delete(k)
	testing.expect_value(t, k, "/Users/alice/.local/share/dokar/Image")

	i := resolve_asset_path_with("", false, DEFAULT_INITRD_NAME, env, exists_none)
	defer delete(i)
	testing.expect_value(t, i, "/Users/alice/.local/share/dokar/initramfs.cpio")
}

@(test)
test_resolve_asset_explicit_flag_takes_precedence :: proc(t: ^testing.T) {
	env := Env_Paths{
		dokar_home    = "/custom/dokar",
		xdg_data_home = "/xdg",
		home          = "/Users/alice",
	}

	// Explicit --kernel overrides everything even if the path does not exist yet.
	k := resolve_asset_path_with("/tmp/my-Image", true, DEFAULT_KERNEL_NAME, env, exists_none)
	defer delete(k)
	testing.expect_value(t, k, "/tmp/my-Image")

	// Explicit --initrd overrides everything.
	i := resolve_asset_path_with("/tmp/my-initrd.cpio", true, DEFAULT_INITRD_NAME, env, exists_all)
	defer delete(i)
	testing.expect_value(t, i, "/tmp/my-initrd.cpio")

	// Explicit empty --initrd "" stays empty (allows booting without an initrd).
	empty_initrd := resolve_asset_path_with("", true, DEFAULT_INITRD_NAME, env, exists_all)
	defer delete(empty_initrd)
	testing.expect_value(t, empty_initrd, "")
}

@(private)
exists_only_bundled_guest :: proc(path: string) -> bool {
	return path == "/Users/alice/Applications/Dokar.app/Contents/Resources/guest/Image" ||
		path == "/Users/alice/Applications/Dokar.app/Contents/Resources/guest/initramfs.cpio"
}

@(private)
exists_data_dir_and_bundled :: proc(path: string) -> bool {
	return path == "/tmp/clean-dokar/Image" || exists_only_bundled_guest(path)
}

@(test)
test_resolve_asset_falls_back_to_bundled_guest_dir :: proc(t: ^testing.T) {
	// Derive ../Resources/guest from bundled CLI canonical path.
	b1 := bundled_guest_dir_from_exe_path("/Users/alice/Applications/Dokar.app/Contents/Helpers/dokar")
	defer delete(b1)
	testing.expect_value(t, b1, "/Users/alice/Applications/Dokar.app/Contents/Resources/guest")

	b_empty := bundled_guest_dir_from_exe_path("dokar")
	defer delete(b_empty)
	testing.expect_value(t, b_empty, "")

	// On a clean DOKAR_HOME with no local files, bundled guest runtime assets are used for Image and initramfs.cpio.
	env := Env_Paths{
		dokar_home        = "/tmp/clean-dokar",
		bundled_guest_dir = b1,
	}

	k := resolve_asset_path_with("", false, DEFAULT_KERNEL_NAME, env, exists_only_bundled_guest)
	defer delete(k)
	testing.expect_value(t, k, "/Users/alice/Applications/Dokar.app/Contents/Resources/guest/Image")

	i := resolve_asset_path_with("", false, DEFAULT_INITRD_NAME, env, exists_only_bundled_guest)
	defer delete(i)
	testing.expect_value(t, i, "/Users/alice/Applications/Dokar.app/Contents/Resources/guest/initramfs.cpio")

	// Lean bundle does not include alpine.img; resolution falls back to $DOKAR_HOME so OCI pull takes over.
	r := resolve_asset_path_with("", false, DEFAULT_ROOTFS_NAME, env, exists_only_bundled_guest)
	defer delete(r)
	testing.expect_value(t, r, "/tmp/clean-dokar/alpine.img")

	// $DOKAR_HOME still takes precedence over bundled guest assets when an asset exists there.
	k_override := resolve_asset_path_with("", false, DEFAULT_KERNEL_NAME, env, exists_data_dir_and_bundled)
	defer delete(k_override)
	testing.expect_value(t, k_override, "/tmp/clean-dokar/Image")

	// Real canonical executable path resolution returns a non-empty path without leaking.
	exe := resolve_canonical_executable_path()
	defer delete(exe)
	when ODIN_OS == .Darwin {
		testing.expect(t, len(exe) > 0 && exe[0] == '/', "canonical executable path should be absolute on macOS")
	}
}

@(private)
exists_stale_home_and_bundled :: proc(path: string) -> bool {
	return path == "/Users/alice/.local/share/dokar/initramfs.cpio" ||
		path == "/Users/alice/.local/share/dokar/Image" ||
		path == "/Users/alice/.local/share/dokar/alpine.img" ||
		path == "/xdg/dokar/initramfs.cpio" ||
		exists_only_bundled_guest(path)
}

@(test)
test_resolve_asset_bundled_beats_implicit_home_and_xdg_data_dir :: proc(t: ^testing.T) {
	bundled := "/Users/alice/Applications/Dokar.app/Contents/Resources/guest"

	// Implicit $HOME/.local/share/dokar with stale guest assets must NOT shadow Dokar.app bundled assets.
	env_home := Env_Paths{
		home              = "/Users/alice",
		bundled_guest_dir = bundled,
	}
	initrd_home := resolve_asset_path_with("", false, DEFAULT_INITRD_NAME, env_home, exists_stale_home_and_bundled)
	defer delete(initrd_home)
	testing.expect_value(t, initrd_home, "/Users/alice/Applications/Dokar.app/Contents/Resources/guest/initramfs.cpio")

	kernel_home := resolve_asset_path_with("", false, DEFAULT_KERNEL_NAME, env_home, exists_stale_home_and_bundled)
	defer delete(kernel_home)
	testing.expect_value(t, kernel_home, "/Users/alice/Applications/Dokar.app/Contents/Resources/guest/Image")

	// Optional asset absent from lean bundle still resolves from implicit $HOME/.local/share/dokar.
	rootfs_home := resolve_asset_path_with("", false, DEFAULT_ROOTFS_NAME, env_home, exists_stale_home_and_bundled)
	defer delete(rootfs_home)
	testing.expect_value(t, rootfs_home, "/Users/alice/.local/share/dokar/alpine.img")

	// Implicit $XDG_DATA_HOME/dokar also yields to bundled guest assets.
	env_xdg := Env_Paths{
		xdg_data_home     = "/xdg",
		home              = "/Users/alice",
		bundled_guest_dir = bundled,
	}
	initrd_xdg := resolve_asset_path_with("", false, DEFAULT_INITRD_NAME, env_xdg, exists_stale_home_and_bundled)
	defer delete(initrd_xdg)
	testing.expect_value(t, initrd_xdg, "/Users/alice/Applications/Dokar.app/Contents/Resources/guest/initramfs.cpio")

	// Explicit --initrd flag still overrides everything.
	explicit_initrd := resolve_asset_path_with("/tmp/custom.cpio", true, DEFAULT_INITRD_NAME, env_home, exists_stale_home_and_bundled)
	defer delete(explicit_initrd)
	testing.expect_value(t, explicit_initrd, "/tmp/custom.cpio")
}

@(test)
test_parse_run_args_supports_dokar_and_docker_dropin_flags :: proc(t: ^testing.T) {
	args1 := []string{"--rootfs", "/tmp/a.img", "--mem", "256", "--ro", "--no-tty", "--verbose-boot", "--", "sh", "-c", "exit 42"}
	o1, ok1 := parse_run_args(args1)
	testing.expect(t, ok1, "parse standard dokar run args")
	testing.expect_value(t, o1.has_explicit_rootfs, true)
	testing.expect_value(t, o1.explicit_rootfs, "/tmp/a.img")
	testing.expect_value(t, o1.mem_mib, u64(256))
	testing.expect_value(t, o1.read_only, true)
	testing.expect_value(t, o1.no_tty, true)
	testing.expect_value(t, o1.verbose_boot, true)
	testing.expect_value(t, len(o1.command), 3)
	testing.expect_value(t, o1.command[0], "sh")
	testing.expect_value(t, o1.command[1], "-c")
	testing.expect_value(t, o1.command[2], "exit 42")

	args2 := []string{"-it", "--rm", "-m", "1g", "--read-only", "--", "echo", "hello"}
	o2, ok2 := parse_run_args(args2)
	testing.expect(t, ok2, "parse docker-compatible run args")
	testing.expect_value(t, o2.mem_mib, u64(1024))
	testing.expect_value(t, o2.read_only, true)
	testing.expect_value(t, len(o2.command), 2)
	testing.expect_value(t, o2.command[0], "echo")
	testing.expect_value(t, o2.command[1], "hello")

	_, ok_bad_flag := parse_run_args([]string{"--bogus-flag"})
	testing.expect(t, !ok_bad_flag, "unknown flag must fail")
	_, ok_bad_mem := parse_run_args([]string{"--mem", "16"})
	testing.expect(t, !ok_bad_mem, "mem < 32 MiB must fail")
	_, ok_missing_val := parse_run_args([]string{"--rootfs"})
	testing.expect(t, !ok_missing_val, "--rootfs without value must fail")
}

@(test)
test_parse_run_args_resolves_docker_positional_image_and_rootfs :: proc(t: ^testing.T) {
	// Docker-style positional alpine image with command.
	o1, ok1 := parse_run_args([]string{"--rm", "alpine", "true"})
	testing.expect(t, ok1, "parse dokar run --rm alpine true")
	testing.expect_value(t, o1.has_explicit_rootfs, false)
	testing.expect_value(t, len(o1.command), 1)
	testing.expect_value(t, o1.command[0], "true")

	// Docker-style tagged alpine image with explicit shell command.
	o2, ok2 := parse_run_args([]string{"--rm", "-it", "alpine:latest", "/bin/sh"})
	testing.expect(t, ok2, "parse dokar run --rm -it alpine:latest /bin/sh")
	testing.expect_value(t, o2.has_explicit_rootfs, false)
	testing.expect_value(t, len(o2.command), 1)
	testing.expect_value(t, o2.command[0], "/bin/sh")

	// Docker-style interactive alpine with no trailing command -> empty command (default /bin/sh).
	o3, ok3 := parse_run_args([]string{"--rm", "-it", "alpine"})
	testing.expect(t, ok3, "parse dokar run --rm -it alpine")
	testing.expect_value(t, o3.has_explicit_rootfs, false)
	testing.expect_value(t, len(o3.command), 0)

	// Canonical library/ and docker.io/library/ alpine refs resolve identically.
	alpine_refs := [?]string{
		"library/alpine",
		"library/alpine:latest",
		"docker.io/library/alpine",
		"docker.io/library/alpine:latest",
	}
	for ref in alpine_refs {
		o, ok := parse_run_args([]string{"--rm", ref, "echo", "hi"})
		testing.expect(t, ok, "canonical alpine ref must parse")
		testing.expect_value(t, o.has_explicit_rootfs, false)
		testing.expect_value(t, len(o.command), 2)
		testing.expect_value(t, o.command[0], "echo")
		testing.expect_value(t, o.command[1], "hi")
	}

	// Positional rootfs image path (.img / .ext2 / .ext4) sets explicit_rootfs.
	o4, ok4 := parse_run_args([]string{"--rm", "/tmp/custom.img", "echo", "hi"})
	testing.expect(t, ok4, "parse positional .img rootfs path")
	testing.expect_value(t, o4.has_explicit_rootfs, true)
	testing.expect_value(t, o4.explicit_rootfs, "/tmp/custom.img")
	testing.expect_value(t, len(o4.command), 2)
	testing.expect_value(t, o4.command[0], "echo")
	testing.expect_value(t, o4.command[1], "hi")

	o4b, ok4b := parse_run_args([]string{"/tmp/root.ext4"})
	testing.expect(t, ok4b, "parse positional .ext4 rootfs with default shell")
	testing.expect_value(t, o4b.has_explicit_rootfs, true)
	testing.expect_value(t, o4b.explicit_rootfs, "/tmp/root.ext4")
	testing.expect_value(t, len(o4b.command), 0)

	// Everything after `--` is strictly command, never treated as an image name.
	o5, ok5 := parse_run_args([]string{"--", "alpine", "true"})
	testing.expect(t, ok5, "parse dokar run -- alpine true")
	testing.expect_value(t, o5.has_explicit_rootfs, false)
	testing.expect_value(t, len(o5.command), 2)
	testing.expect_value(t, o5.command[0], "alpine")
	testing.expect_value(t, o5.command[1], "true")

	// When --rootfs was already given, positional `alpine` is treated as command.
	o6, ok6 := parse_run_args([]string{"--rootfs", "/tmp/base.img", "alpine", "true"})
	testing.expect(t, ok6, "parse --rootfs followed by positional command")
	testing.expect_value(t, o6.has_explicit_rootfs, true)
	testing.expect_value(t, o6.explicit_rootfs, "/tmp/base.img")
	testing.expect_value(t, len(o6.command), 2)
	testing.expect_value(t, o6.command[0], "alpine")
	testing.expect_value(t, o6.command[1], "true")
}

@(private)
mock_lookup_env :: proc(key: string, allocator := context.allocator) -> (string, bool) {
	switch key {
	case "INHERITED":
		return strings.clone("ok", allocator), true
	case "EMPTY_HOST":
		return strings.clone("", allocator), true
	}
	return "", false
}

@(test)
test_parse_run_args_docker_runtime_flags :: proc(t: ^testing.T) {
	args := []string{
		"-e", "FOO=bar",
		"--env", "BAZ=qux=1",
		"-e", "INHERITED",
		"-e", "EMPTY_HOST",
		"-e", "UNSET_VAR",
		"--env=INLINE=yes",
		"-w", "/tmp",
		"--entrypoint", "/bin/echo",
		"--hostname", "mybox",
		"-u", "1000:1000",
		"--persist",
		"--init",
		"--platform", "linux/arm64",
		"alpine",
		"hello-ep",
	}
	o, ok := parse_run_args_with_env(args, mock_lookup_env)
	defer destroy_run_cli_options(&o)
	testing.expect(t, ok, "parse all drop-in docker runtime flags")
	testing.expect_value(t, len(o.envs), 5)
	if len(o.envs) == 5 {
		testing.expect_value(t, o.envs[0], "FOO=bar")
		testing.expect_value(t, o.envs[1], "BAZ=qux=1")
		testing.expect_value(t, o.envs[2], "INHERITED=ok")
		testing.expect_value(t, o.envs[3], "EMPTY_HOST=")
		testing.expect_value(t, o.envs[4], "INLINE=yes")
	}
	testing.expect_value(t, o.workdir, "/tmp")
	testing.expect_value(t, o.has_entrypoint, true)
	testing.expect_value(t, o.entrypoint, "/bin/echo")
	testing.expect_value(t, o.hostname, "mybox")
	testing.expect_value(t, o.has_uid, true)
	testing.expect_value(t, o.uid, u32(1000))
	testing.expect_value(t, o.has_gid, true)
	testing.expect_value(t, o.gid, u32(1000))
	testing.expect_value(t, o.persist, true)
	testing.expect_value(t, o.read_only, false)
	testing.expect_value(t, len(o.command), 1)
	testing.expect_value(t, o.command[0], "hello-ep")

	// Numeric uid only (no :gid), --entrypoint="" clears entrypoint, = syntax for flags.
	o2, ok2 := parse_run_args_with_env(
		[]string{"--workdir=/var/tmp", "--hostname=box2", "--user=500", "--entrypoint=", "--platform=linux/arm64/v8", "alpine", "id"},
		mock_lookup_env,
	)
	defer destroy_run_cli_options(&o2)
	testing.expect(t, ok2, "parse =value docker flags and empty entrypoint")
	testing.expect_value(t, o2.workdir, "/var/tmp")
	testing.expect_value(t, o2.hostname, "box2")
	testing.expect_value(t, o2.has_uid, true)
	testing.expect_value(t, o2.uid, u32(500))
	testing.expect_value(t, o2.has_gid, false)
	testing.expect_value(t, o2.has_entrypoint, true)
	testing.expect_value(t, o2.entrypoint, "")
	testing.expect_value(t, len(o2.command), 1)
	testing.expect_value(t, o2.command[0], "id")

	// Named and mixed -u/--user specs (nobody, nobody:nogroup, root, nobody:1000, 1000:nogroup).
	user_cases := [?]struct {
		raw:       string,
		has_uid:   bool,
		uid:       u32,
		has_gid:   bool,
		gid:       u32,
		has_group: bool,
		group:     string,
	}{
		{"nobody", false, 0, false, 0, false, ""},
		{"nobody:nogroup", false, 0, false, 0, true, "nogroup"},
		{"root", false, 0, false, 0, false, ""},
		{"1000", true, 1000, false, 0, false, ""},
		{"1000:1000", true, 1000, true, 1000, true, "1000"},
		{"nobody:1000", false, 0, true, 1000, true, "1000"},
		{"1000:nogroup", true, 1000, false, 0, true, "nogroup"},
		{"app-user_1.0:staff-group", false, 0, false, 0, true, "staff-group"},
	}
	for tc in user_cases {
		sp, sok := parse_user_spec_full(tc.raw)
		testing.expectf(t, sok, "parse_user_spec_full(%q) should succeed", tc.raw)
		testing.expect_value(t, sp.raw, tc.raw)
		testing.expect_value(t, sp.has_uid, tc.has_uid)
		testing.expect_value(t, sp.uid, tc.uid)
		testing.expect_value(t, sp.has_gid, tc.has_gid)
		testing.expect_value(t, sp.gid, tc.gid)
		testing.expect_value(t, sp.has_group, tc.has_group)
		testing.expect_value(t, sp.group, tc.group)
	}

	// Valid linux/amd64 platform flags and aliases must normalize cleanly.
	for raw_plat in ([?]string{"linux/amd64", "amd64", "x86_64", "LINUX/X86_64"}) {
		po, pok := parse_run_args_with_env([]string{"--platform", raw_plat, "alpine", "uname", "-m"}, mock_lookup_env)
		defer destroy_run_cli_options(&po)
		testing.expectf(t, pok, "platform '%s' should parse", raw_plat)
		testing.expect_value(t, po.platform, "linux/amd64")
		testing.expect_value(t, po.target_os, "linux")
		testing.expect_value(t, po.target_arch, "amd64")
		testing.expect_value(t, po.platform_explicit, true)
	}

	// Validation failures must fail cleanly and leak zero env allocations.
	bad_cases := [?][]string{
		{"--platform", "windows/amd64", "alpine", "true"},
		{"--platform", "linux/386", "alpine", "true"},
		{"-e", "A=1", "--persist", "--read-only", "alpine", "true"},
		{"-e", "", "alpine", "true"},
		{"-e", "=val", "alpine", "true"},
		{"-u", "", "alpine", "true"},
		{"-u", "-1", "alpine", "true"},
		{"-u", "bad user", "alpine", "true"},
		{"-u", "bad/name", "alpine", "true"},
		{"-u", "99999999999999", "alpine", "true"},
		{"-u", "1000:", "alpine", "true"},
		{"-u", ":1000", "alpine", "true"},
		{"-u", "1:2:3", "alpine", "true"},
		{"-w"},
		{"--hostname"},
		{"--entrypoint"},
		{"-u"},
		{"--platform"},
	}
	for bad in bad_cases {
		bo, bok := parse_run_args_with_env(bad, mock_lookup_env)
		defer destroy_run_cli_options(&bo)
		testing.expect(t, !bok, "invalid docker flag combination must fail")
	}
}

@(test)
test_resolve_ephemeral_run_dir_never_writes_into_repo :: proc(t: ^testing.T) {
	r1 := resolve_ephemeral_run_dir(Env_Paths{
		dokar_home = "/opt/dokar/",
		home       = "/Users/alice",
	})
	defer delete(r1)
	testing.expect_value(t, r1, "/opt/dokar/run")

	r2 := resolve_ephemeral_run_dir(Env_Paths{
		xdg_data_home = "/xdg/data/",
		home          = "/Users/alice",
	})
	defer delete(r2)
	testing.expect_value(t, r2, "/xdg/data/dokar/run")

	r3 := resolve_ephemeral_run_dir(Env_Paths{
		home = "/Users/alice",
	})
	defer delete(r3)
	testing.expect_value(t, r3, "/Users/alice/.local/share/dokar/run")

	r4 := resolve_ephemeral_run_dir(Env_Paths{})
	defer delete(r4)
	testing.expect_value(t, r4, "/tmp/dokar-run")
}

@(test)
test_parse_run_args_network_and_publish_flags :: proc(t: ^testing.T) {
	// Default: networking enabled, no port forwards.
	o_def, ok_def := parse_run_args_with_env([]string{"--rm", "alpine", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_def)
	testing.expect(t, ok_def, "default run args must parse")
	testing.expect_value(t, o_def.enable_net, true)
	testing.expect_value(t, len(o_def.port_forwards), 0)

	// Repeatable -p / --publish and explicit --network modes.
	o_pf, ok_pf := parse_run_args_with_env([]string{
		"-p", "8080:80",
		"--publish", "127.0.0.1:9090:8080",
		"-p=10080:80/tcp",
		"--publish=localhost:11080:3000",
		"-p", "80",
		"-p", "0:8080",
		"-p", "0.0.0.0:5353:5353/udp",
		"-p", "53/udp",
		"--network", "user",
		"alpine", "sh",
	}, mock_lookup_env)
	defer destroy_run_cli_options(&o_pf)
	testing.expect(t, ok_pf, "publish and network=user flags must parse")
	testing.expect_value(t, o_pf.enable_net, true)
	testing.expect_value(t, len(o_pf.port_forwards), 8)
	if len(o_pf.port_forwards) == 8 {
		testing.expect_value(t, o_pf.port_forwards[0].host_port, u16(8080))
		testing.expect_value(t, o_pf.port_forwards[0].guest_port, u16(80))
		testing.expect_value(t, o_pf.port_forwards[0].proto, vmm.Port_Proto.TCP)
		testing.expect_value(t, vmm.port_forward_bind_ip(o_pf.port_forwards[0]), [4]u8{0, 0, 0, 0})
		testing.expect_value(t, vmm.port_forward_bind_ip(o_pf.port_forwards[1]), [4]u8{127, 0, 0, 1})
		testing.expect_value(t, o_pf.port_forwards[1].host_port, u16(9090))
		testing.expect_value(t, o_pf.port_forwards[1].guest_port, u16(8080))
		testing.expect_value(t, o_pf.port_forwards[2].host_port, u16(10080))
		testing.expect_value(t, o_pf.port_forwards[2].guest_port, u16(80))
		testing.expect_value(t, o_pf.port_forwards[3].host_port, u16(11080))
		testing.expect_value(t, o_pf.port_forwards[3].guest_port, u16(3000))
		testing.expect_value(t, o_pf.port_forwards[4].host_port, u16(0))
		testing.expect_value(t, o_pf.port_forwards[4].guest_port, u16(80))
		testing.expect_value(t, o_pf.port_forwards[5].host_port, u16(0))
		testing.expect_value(t, o_pf.port_forwards[5].guest_port, u16(8080))
		testing.expect_value(t, vmm.port_forward_bind_ip(o_pf.port_forwards[6]), [4]u8{0, 0, 0, 0})
		testing.expect_value(t, o_pf.port_forwards[6].host_port, u16(5353))
		testing.expect_value(t, o_pf.port_forwards[6].guest_port, u16(5353))
		testing.expect_value(t, o_pf.port_forwards[6].proto, vmm.Port_Proto.UDP)
		testing.expect_value(t, o_pf.port_forwards[7].host_port, u16(0))
		testing.expect_value(t, o_pf.port_forwards[7].guest_port, u16(53))
		testing.expect_value(t, o_pf.port_forwards[7].proto, vmm.Port_Proto.UDP)
	}

	// --network=bridge, --net=default, --network=none, --net none.
	for mode in ([?]string{"bridge", "default"}) {
		om, okm := parse_run_args_with_env([]string{"--net", mode, "alpine", "true"}, mock_lookup_env)
		defer destroy_run_cli_options(&om)
		testing.expect(t, okm && om.enable_net, "bridge/default must enable networking")
	}

	o_none1, ok_none1 := parse_run_args_with_env([]string{"--network=none", "alpine", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_none1)
	testing.expect(t, ok_none1 && !o_none1.enable_net, "--network=none disables networking")

	o_none2, ok_none2 := parse_run_args_with_env([]string{"--net", "none", "alpine", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_none2)
	testing.expect(t, ok_none2 && !o_none2.enable_net, "--net none disables networking")

	// Invalid combinations and malformed port specs must fail cleanly with zero leaks.
	bad_cases := [?][]string{
		{"-p", "8080:80", "--network=none", "alpine", "true"},
		{"--network=none", "-p", "8080:80", "alpine", "true"},
		{"--network", "host", "alpine", "true"},
		{"--network"},
		{"-p"},
		{"-p", "0", "alpine", "true"},
		{"-p", "8080:0", "alpine", "true"},
		{"-p", "70000:80", "alpine", "true"},
		{"-p", "abc:80", "alpine", "true"},
		{"-p", "8080:80/sctp", "alpine", "true"},
		{"-p", "999.0.0.1:8080:80", "alpine", "true"},
		{"-p", "notanip:8080:80", "alpine", "true"},
		{"-p", "1:2:3:4", "alpine", "true"},
	}
	for bad in bad_cases {
		bo, bok := parse_run_args_with_env(bad, mock_lookup_env)
		defer destroy_run_cli_options(&bo)
		testing.expect(t, !bok, "invalid network/publish spec must fail")
	}
}

@(test)
test_parse_port_forward_specs :: proc(t: ^testing.T) {
	Valid_Case :: struct {
		spec:       string,
		bind_ip:    [4]u8,
		host_port:  u16,
		guest_port: u16,
		proto:      vmm.Port_Proto,
	}
	valid := [?]Valid_Case{
		{"80", {0, 0, 0, 0}, 0, 80, .TCP},
		{"80/tcp", {0, 0, 0, 0}, 0, 80, .TCP},
		{"80/udp", {0, 0, 0, 0}, 0, 80, .UDP},
		{"0:80", {0, 0, 0, 0}, 0, 80, .TCP},
		{":80", {0, 0, 0, 0}, 0, 80, .TCP},
		{"8080:80", {0, 0, 0, 0}, 8080, 80, .TCP},
		{"5353:5353/udp", {0, 0, 0, 0}, 5353, 5353, .UDP},
		{"127.0.0.1:8080:80", {127, 0, 0, 1}, 8080, 80, .TCP},
		{"localhost:8080:80", {127, 0, 0, 1}, 8080, 80, .TCP},
		{"0.0.0.0:8080:80", {0, 0, 0, 0}, 8080, 80, .TCP},
		{"0.0.0.0:0:80", {0, 0, 0, 0}, 0, 80, .TCP},
		{"0.0.0.0::80/udp", {0, 0, 0, 0}, 0, 80, .UDP},
		{"127.0.0.1:5353:5353/udp", {127, 0, 0, 1}, 5353, 5353, .UDP},
		{"192.168.1.25:8443:443/tcp", {192, 168, 1, 25}, 8443, 443, .TCP},
	}
	for tc in valid {
		pf, ok := parse_port_forward(tc.spec)
		testing.expectf(t, ok, "spec '%s' must parse", tc.spec)
		if ok {
			testing.expect_value(t, vmm.port_forward_bind_ip(pf), tc.bind_ip)
			testing.expect_value(t, pf.host_port, tc.host_port)
			testing.expect_value(t, pf.guest_port, tc.guest_port)
			testing.expect_value(t, pf.proto, tc.proto)
		}
	}

	invalid := [?]string{
		"",
		"0",
		"0/tcp",
		"0/udp",
		"0:0",
		"8080:0",
		"8080:",
		":",
		":8080:80",
		"127.0.0.1:8080:0",
		"127.0.0.1:8080:",
		"70000:80",
		"80:70000",
		"abc:80",
		"80:abc",
		"+80:80",
		"-1:80",
		"8080:80/",
		"8080:80/sctp",
		"8080:80/tcp/udp",
		"999.0.0.1:8080:80",
		"1.2.3:8080:80",
		"1.2.3.4.5:8080:80",
		"notanip:8080:80",
		"1:2:3:4",
	}
	for spec in invalid {
		_, ok := parse_port_forward(spec)
		testing.expectf(t, !ok, "invalid spec '%s' must be rejected", spec)
	}
}

@(test)
test_host_aware_default_run_resources :: proc(t: ^testing.T) {
	// Deterministic vCPU clamping: clamp(host_cpus, 1, 8), fallback 4 on <= 0.
	testing.expect_value(t, compute_default_run_cpus(-1), u32(4))
	testing.expect_value(t, compute_default_run_cpus(0), u32(4))
	testing.expect_value(t, compute_default_run_cpus(1), u32(1))
	testing.expect_value(t, compute_default_run_cpus(4), u32(4))
	testing.expect_value(t, compute_default_run_cpus(8), u32(8))
	testing.expect_value(t, compute_default_run_cpus(10), u32(8))
	testing.expect_value(t, compute_default_run_cpus(16), u32(8))
	testing.expect_value(t, compute_default_run_cpus(32), u32(8))

	// Deterministic RAM clamping: clamp(host_ram_mib / 4, 2048, 4096), fallback 2048 on 0.
	GiB :: u64(1024 * 1024 * 1024)
	testing.expect_value(t, compute_default_run_mem_mib(0), u64(2048))
	testing.expect_value(t, compute_default_run_mem_mib(4 * GiB), u64(2048))
	testing.expect_value(t, compute_default_run_mem_mib(8 * GiB), u64(2048))
	testing.expect_value(t, compute_default_run_mem_mib(12 * GiB), u64(3072))
	testing.expect_value(t, compute_default_run_mem_mib(16 * GiB), u64(4096))
	testing.expect_value(t, compute_default_run_mem_mib(24 * GiB), u64(4096))
	testing.expect_value(t, compute_default_run_mem_mib(64 * GiB), u64(4096))

	// Live host detection stays within valid bounds.
	live_cpus := resolve_default_run_cpus()
	live_mem := resolve_default_run_mem_mib()
	testing.expect(t, live_cpus >= 1 && live_cpus <= 8, "resolved default vCPUs must be in 1..8")
	testing.expect(t, live_mem >= 2048 && live_mem <= 4096, "resolved default RAM must be in 2048..4096 MiB")

	// Both run and boot inherit host-aware defaults and honor explicit small overrides.
	run_def, ok_rdef := parse_run_args([]string{"alpine", "true"})
	defer destroy_run_cli_options(&run_def)
	testing.expect(t, ok_rdef, "default run args should parse")
	testing.expect_value(t, run_def.cpus, live_cpus)
	testing.expect_value(t, run_def.mem_mib, live_mem)

	run_small, ok_rsmall := parse_run_args([]string{"--cpus", "1", "--mem", "128", "alpine", "true"})
	defer destroy_run_cli_options(&run_small)
	testing.expect(t, ok_rsmall, "explicit small run args should parse")
	testing.expect_value(t, run_small.cpus, u32(1))
	testing.expect_value(t, run_small.mem_mib, u64(128))

	boot_def, ok_bdef := parse_boot_args([]string{})
	testing.expect(t, ok_bdef, "default boot args should parse")
	testing.expect_value(t, boot_def.vcpu_count, live_cpus)
	testing.expect_value(t, boot_def.mem_mib, live_mem)

	boot_small, ok_bsmall := parse_boot_args([]string{"--cpus", "1", "--mem", "128"})
	testing.expect(t, ok_bsmall, "explicit small boot args should parse")
	testing.expect_value(t, boot_small.vcpu_count, u32(1))
	testing.expect_value(t, boot_small.mem_mib, u64(128))
}

@(test)
test_parse_run_args_port_ranges_publish_all_and_dns :: proc(t: ^testing.T) {
	// 1. Port ranges: explicit, IP+UDP, ephemeral, and shifted ranges.
	o_rng, ok_rng := parse_run_args_with_env([]string{
		"-p", "8000-8002:8000-8002",
		"-p", "127.0.0.1:9000-9001:8100-8101/udp",
		"--publish", "7000-7001",
		"-p", ":6000-6001/udp",
		"alpine", "true",
	}, mock_lookup_env)
	defer destroy_run_cli_options(&o_rng)
	testing.expect(t, ok_rng, "valid port ranges must parse")
	testing.expect_value(t, len(o_rng.port_forwards), 9)
	if len(o_rng.port_forwards) == 9 {
		// 8000-8002:8000-8002/tcp
		for k in 0 ..< 3 {
			testing.expect_value(t, o_rng.port_forwards[k].host_port, u16(8000 + k))
			testing.expect_value(t, o_rng.port_forwards[k].guest_port, u16(8000 + k))
			testing.expect_value(t, o_rng.port_forwards[k].proto, vmm.Port_Proto.TCP)
		}
		// 127.0.0.1:9000-9001:8100-8101/udp
		testing.expect_value(t, vmm.port_forward_bind_ip(o_rng.port_forwards[3]), [4]u8{127, 0, 0, 1})
		testing.expect_value(t, o_rng.port_forwards[3].host_port, u16(9000))
		testing.expect_value(t, o_rng.port_forwards[3].guest_port, u16(8100))
		testing.expect_value(t, o_rng.port_forwards[3].proto, vmm.Port_Proto.UDP)
		testing.expect_value(t, o_rng.port_forwards[4].host_port, u16(9001))
		testing.expect_value(t, o_rng.port_forwards[4].guest_port, u16(8101))
		testing.expect_value(t, o_rng.port_forwards[4].proto, vmm.Port_Proto.UDP)
		// Ephemeral 7000-7001/tcp
		testing.expect_value(t, o_rng.port_forwards[5].host_port, u16(0))
		testing.expect_value(t, o_rng.port_forwards[5].guest_port, u16(7000))
		testing.expect_value(t, o_rng.port_forwards[6].host_port, u16(0))
		testing.expect_value(t, o_rng.port_forwards[6].guest_port, u16(7001))
		// Ephemeral :6000-6001/udp
		testing.expect_value(t, o_rng.port_forwards[7].host_port, u16(0))
		testing.expect_value(t, o_rng.port_forwards[7].guest_port, u16(6000))
		testing.expect_value(t, o_rng.port_forwards[7].proto, vmm.Port_Proto.UDP)
		testing.expect_value(t, o_rng.port_forwards[8].host_port, u16(0))
		testing.expect_value(t, o_rng.port_forwards[8].guest_port, u16(6001))
		testing.expect_value(t, o_rng.port_forwards[8].proto, vmm.Port_Proto.UDP)
	}

	// Invalid port ranges & MAX_PORT_FORWARDS overflow must fail cleanly.
	bad_ranges := [?][]string{
		{"-p", "8005-8000:8005-8000", "alpine", "true"},
		{"-p", "8005-8000", "alpine", "true"},
		{"-p", "8000-8005:8000-8003", "alpine", "true"},
		{"-p", "8000:8000-8002", "alpine", "true"},
		{"-p", "8000-8002:8000", "alpine", "true"},
		{"-p", "0-2:8000-8002", "alpine", "true"},
		{"-p", "8000-8040:8000-8040", "alpine", "true"}, // 41 > MAX_PORT_FORWARDS (32)
		{"-p", "8000-8019:8000-8019", "-p", "9000-9019:9000-9019", "alpine", "true"}, // 40 > 32
	}
	for bad in bad_ranges {
		bo, bok := parse_run_args_with_env(bad, mock_lookup_env)
		defer destroy_run_cli_options(&bo)
		testing.expect(t, !bok, "invalid/oversized port range must fail")
	}

	// 2. -P / --publish-all flag forms + combined short flags + OCI ExposedPorts merging.
	o_pa1, ok_pa1 := parse_run_args_with_env([]string{"-P", "nginx", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_pa1)
	testing.expect(t, ok_pa1 && o_pa1.publish_all, "-P sets publish_all")

	o_pa2, ok_pa2 := parse_run_args_with_env([]string{"--publish-all=true", "nginx", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_pa2)
	testing.expect(t, ok_pa2 && o_pa2.publish_all, "--publish-all=true sets publish_all")

	o_pa3, ok_pa3 := parse_run_args_with_env([]string{"-dP", "nginx", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_pa3)
	testing.expect(t, ok_pa3 && o_pa3.detach && o_pa3.publish_all, "-dP sets detach + publish_all")

	o_pa_bad, ok_pa_bad := parse_run_args_with_env([]string{"-P", "--network=none", "nginx", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_pa_bad)
	testing.expect(t, !ok_pa_bad, "-P with --network=none must fail")

	// Merge ExposedPorts with an explicit -p override (explicit 8080:80 kept, 443/tcp & 53/udp added as ephemeral).
	pfs := make([dynamic]vmm.Port_Forward, 0, 8, context.allocator)
	defer delete(pfs)
	_, ok_exp := parse_port_forward_spec("8080:80/tcp", &pfs)
	testing.expect(t, ok_exp, "seed explicit -p 8080:80/tcp")
	_, ok_merge := merge_exposed_ports_for_publish_all(&pfs, []string{"80/tcp", "443/tcp", "53/udp", "8080"})
	testing.expect(t, ok_merge, "merge ExposedPorts succeeds")
	testing.expect_value(t, len(pfs), 4)
	if len(pfs) == 4 {
		testing.expect_value(t, pfs[0].host_port, u16(8080))
		testing.expect_value(t, pfs[0].guest_port, u16(80))
		testing.expect_value(t, pfs[1].host_port, u16(0))
		testing.expect_value(t, pfs[1].guest_port, u16(443))
		testing.expect_value(t, pfs[1].proto, vmm.Port_Proto.TCP)
		testing.expect_value(t, pfs[2].host_port, u16(0))
		testing.expect_value(t, pfs[2].guest_port, u16(53))
		testing.expect_value(t, pfs[2].proto, vmm.Port_Proto.UDP)
		testing.expect_value(t, pfs[3].host_port, u16(0))
		testing.expect_value(t, pfs[3].guest_port, u16(8080))
		testing.expect_value(t, pfs[3].proto, vmm.Port_Proto.TCP)
	}

	// 3. --dns repeatable IPv4 parsing, validation, MAX_UPSTREAM_DNS cap, and net.Stack_Config wiring.
	o_dns, ok_dns := parse_run_args_with_env([]string{
		"--dns", "1.1.1.1",
		"--dns=8.8.8.8",
		"--dns", "9.9.9.9",
		"alpine", "true",
	}, mock_lookup_env)
	defer destroy_run_cli_options(&o_dns)
	testing.expect(t, ok_dns, "repeatable --dns must parse")
	testing.expect_value(t, len(o_dns.dns_servers), 3)
	if len(o_dns.dns_servers) == 3 {
		testing.expect_value(t, o_dns.dns_servers[0], [4]u8{1, 1, 1, 1})
		testing.expect_value(t, o_dns.dns_servers[1], [4]u8{8, 8, 8, 8})
		testing.expect_value(t, o_dns.dns_servers[2], [4]u8{9, 9, 9, 9})
	}

	ep := Network_Endpoint{
		network_name = "user",
		gateway_ip   = {10, 0, 2, 2},
		guest_ip     = {10, 0, 2, 15},
		dns_ip       = {10, 0, 2, 3},
		netmask      = {255, 255, 255, 0},
	}
	ncfg := build_vmm_net_config(ep, "abc123456789", "test-dns", nil, 1, o_dns.dns_servers[:])
	testing.expect_value(t, ncfg.upstream_dns_server_count, 3)
	testing.expect_value(t, ncfg.upstream_dns_ip, [4]u8{1, 1, 1, 1})
	testing.expect_value(t, ncfg.upstream_dns_servers[1], [4]u8{8, 8, 8, 8})
	testing.expect_value(t, ncfg.upstream_dns_servers[2], [4]u8{9, 9, 9, 9})

	// Container_Record JSON persistence roundtrip for dns_servers + inspect HostConfig.Dns.
	rec := Container_Record{
		id           = "deadbeef1234",
		name         = "dns-roundtrip",
		status       = "running",
		network_mode = "user",
		dns_servers  = []string{"1.1.1.1", "8.8.8.8"},
	}
	js := marshal_container_record_json(rec, context.allocator)
	defer delete(js)
	testing.expect(t, strings.contains(js, `"dns_servers": ["1.1.1.1", "8.8.8.8"]`), "state JSON persists dns_servers")

	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	append_container_inspect_json(&sb, rec, context.allocator)
	testing.expect(t, strings.contains(strings.to_string(sb), `"Dns": ["1.1.1.1", "8.8.8.8"]`), "inspect JSON exposes HostConfig.Dns")

	// Invalid --dns inputs and > MAX_UPSTREAM_DNS (9 servers) must fail cleanly.
	bad_dns_cases := [?][]string{
		{"--dns"},
		{"--dns", "0.0.0.0", "alpine", "true"},
		{"--dns", "localhost", "alpine", "true"},
		{"--dns", "::1", "alpine", "true"},
		{"--dns", "999.1.1.1", "alpine", "true"},
		{"--dns", "1.1.1.1", "--dns", "1.0.0.1", "--dns", "8.8.8.8", "--dns", "8.8.4.4", "--dns", "9.9.9.9", "--dns", "4.2.2.1", "--dns", "4.2.2.2", "--dns", "4.2.2.3", "--dns", "4.2.2.4", "alpine", "true"},
	}
	for bad in bad_dns_cases {
		bo, bok := parse_run_args_with_env(bad, mock_lookup_env)
		defer destroy_run_cli_options(&bo)
		testing.expect(t, !bok, "invalid or excessive --dns must fail")
	}
}

@(test)
test_cli_prog_name_resolution_and_shim_detection :: proc(t: ^testing.T) {
	defer set_cli_prog_name_thread_override("")

	// Plain names, paths, trailing slashes, empty, and custom aliases.
	Case :: struct {
		argv0:   string,
		prog:    string,
		is_shim: bool,
	}
	cases := [?]Case{
		{argv0 = "dokar", prog = "dokar", is_shim = false},
		{argv0 = "./dokar", prog = "dokar", is_shim = false},
		{argv0 = "/usr/local/bin/dokar", prog = "dokar", is_shim = false},
		{argv0 = "/Users/alice/.local/bin/dokar/", prog = "dokar", is_shim = false},
		{argv0 = "", prog = "dokar", is_shim = false},
		{argv0 = "/", prog = "dokar", is_shim = false},
		{argv0 = "///", prog = "dokar", is_shim = false},
		{argv0 = "docker", prog = "docker", is_shim = true},
		{argv0 = "./docker", prog = "docker", is_shim = true},
		{argv0 = "/Users/alice/.local/bin/docker", prog = "docker", is_shim = true},
		{argv0 = "/Users/alice/.local/bin/docker///", prog = "docker", is_shim = true},
		{argv0 = "my-docker", prog = "my-docker", is_shim = true},
		{argv0 = "/opt/bin/dkr", prog = "dkr", is_shim = true},
	}

	for tc in cases {
		got := resolve_cli_prog_name(tc.argv0)
		testing.expectf(t, got == tc.prog, "resolve_cli_prog_name(%q): expected %q, got %q", tc.argv0, tc.prog, got)
		testing.expectf(t, is_cli_shim_name(got) == tc.is_shim, "is_cli_shim_name(%q): expected %v", got, tc.is_shim)

		set_cli_prog_name_thread_override(tc.argv0)
		if len(tc.argv0) == 0 {
			testing.expect_value(t, cli_prog_name(), DEFAULT_CLI_PROG_NAME)
		} else {
			testing.expect_value(t, cli_prog_name(), tc.prog)
		}
	}

	testing.expect(t, !is_cli_shim_name(""), "empty prog name is not a shim")
}

@(test)
test_top_level_usage_hybrid_formatting_and_conditional_shim_notice :: proc(t: ^testing.T) {
	defer set_cli_prog_name_thread_override("")

	// 1. Invoked as "dokar": zero shim notice, dokar commands & examples, Dokar header.
	dokar_help := format_top_level_usage("dokar", true, context.allocator)
	defer delete(dokar_help)
	testing.expect(t, strings.contains(dokar_help, "dokar - minimal Apple Silicon microVM runtime in Odin"), "dokar header intact")
	testing.expect(t, !strings.contains(dokar_help, "\xe2\x80\x94"), "no em dash in top-level help")
	testing.expect(t, !strings.contains(dokar_help, "convenience CLI shim"), "dokar help emits zero shim notice")
	testing.expect(t, !strings.contains(dokar_help, "Note: '"), "dokar help emits no Note line")
	testing.expect(t, strings.contains(dokar_help, "  dokar run [options]"), "dokar usage uses dokar")
	testing.expect(t, strings.contains(dokar_help, "  dokar compose [options]"), "dokar compose line uses dokar")
	testing.expect(t, strings.contains(dokar_help, "  dokar ps && dokar logs -f bg-web && dokar wait bg-web && dokar rm bg-web"), "dokar chained example uses dokar")
	testing.expect(t, strings.contains(dokar_help, "DOKAR_HOME"), "DOKAR_HOME env preserved")
	testing.expect(t, strings.contains(dokar_help, "~/.local/share/dokar"), "dokar data path preserved")

	// 2. Invoked as "docker": Dokar identity header retained, single shim note present, all usage/examples use docker.
	docker_help := format_top_level_usage("docker", true, context.allocator)
	defer delete(docker_help)
	testing.expect(t, strings.contains(docker_help, "dokar - minimal Apple Silicon microVM runtime in Odin"), "docker help retains dokar identity header")
	testing.expect(t, strings.contains(docker_help, "Note: 'docker' is a convenience CLI shim for dokar (daemonless)."), "docker help includes shim notice")
	testing.expect(t, strings.contains(docker_help, "  docker run [options]"), "docker usage uses docker")
	testing.expect(t, strings.contains(docker_help, "  docker build [options]"), "docker build usage uses docker")
	testing.expect(t, strings.contains(docker_help, "  docker compose [options]"), "docker compose usage uses docker")
	testing.expect(t, strings.contains(docker_help, "  docker --help"), "docker --help line uses docker")
	testing.expect(t, strings.contains(docker_help, "  docker ps && docker logs -f bg-web && docker wait bg-web && docker rm bg-web"), "docker chained example uses docker")
	testing.expect(t, strings.contains(docker_help, "  docker snapshot create alpine warm-alpine && docker run --rm --from-snapshot warm-alpine echo hi"), "docker snapshot example uses docker")
	testing.expect(t, !strings.contains(docker_help, "  dokar "), "no leftover '  dokar ' lines in docker usage/examples")
	testing.expect(t, strings.contains(docker_help, "DOKAR_HOME"), "DOKAR_HOME env preserved in docker help")
	testing.expect(t, strings.contains(docker_help, "~/.local/share/dokar"), "dokar data path preserved in docker help")

	// 3. Error-path top-level usage (include_shim_notice = false) uses docker without shim disclaimer.
	docker_err_usage := format_top_level_usage("docker", false, context.allocator)
	defer delete(docker_err_usage)
	testing.expect(t, strings.contains(docker_err_usage, "  docker run [options]"), "error usage uses docker")
	testing.expect(t, !strings.contains(docker_err_usage, "convenience CLI shim"), "error usage omits shim notice")

	// 4. Custom alias works dynamically.
	custom_help := format_top_level_usage("dkr", true, context.allocator)
	defer delete(custom_help)
	testing.expect(t, strings.contains(custom_help, "Note: 'dkr' is a convenience CLI shim for dokar (daemonless)."), "custom alias notice matches argv[0]")
	testing.expect(t, strings.contains(custom_help, "  dkr run [options]"), "custom alias usage uses dkr")
}

@(test)
test_subcommand_help_errors_hints_and_clean_normal_output :: proc(t: ^testing.T) {
	defer set_cli_prog_name_thread_override("")

	// Representative subcommand help renderers across both "dokar" and "docker".
	Sub_Check :: struct {
		name:      string,
		dokar_has: string,
		docker_has: string,
		render:    proc(prog: string, include_notice: bool, allocator := context.allocator) -> string,
	}
	checks := [?]Sub_Check{
		{"compose", "Usage: dokar compose ", "Usage: docker compose ", format_compose_usage},
		{"compose up", "Usage: dokar compose up ", "Usage: docker compose up ", format_compose_up_usage},
		{"compose config", "Usage: dokar compose config ", "Usage: docker compose config ", format_compose_config_usage},
		{"compose pull", "Usage: dokar compose pull ", "Usage: docker compose pull ", format_compose_pull_usage},
		{"compose version", "Usage: dokar compose version ", "Usage: docker compose version ", format_compose_version_usage},
		{"compose run", "Usage: dokar compose run ", "Usage: docker compose run ", format_compose_run_usage},
		{"build", "Usage: dokar build ", "Usage: docker build ", format_build_usage},
		{"cp", "  dokar cp [OPTIONS]", "  docker cp [OPTIONS]", format_cp_usage},
		{"stats", "Usage: dokar stats ", "Usage: docker stats ", format_stats_usage},
		{"system df", "Usage: dokar system df ", "Usage: docker system df ", format_system_df_usage},
		{"network", "Usage: dokar network ", "Usage: docker network ", format_network_usage},
		{"volume", "Usage: dokar volume ", "Usage: docker volume ", format_volume_usage},
		{"snapshot", "  dokar snapshot create ", "  docker snapshot create ", format_snapshot_usage},
		{"container", "Usage: dokar container ", "Usage: docker container ", format_container_usage},
		{"image", "Usage: dokar image ", "Usage: docker image ", format_image_usage},
		{"builder", "Usage: dokar builder ", "Usage: docker builder ", format_builder_usage},
		{"system", "Usage: dokar system ", "Usage: docker system ", format_system_usage},
	}

	for c in checks {
		out_dokar := c.render("dokar", true, context.allocator)
		defer delete(out_dokar)
		testing.expectf(t, strings.contains(out_dokar, c.dokar_has), "%s (dokar) missing %q", c.name, c.dokar_has)
		testing.expectf(t, !strings.contains(out_dokar, "convenience CLI shim"), "%s (dokar) must not emit shim notice", c.name)

		out_docker := c.render("docker", true, context.allocator)
		defer delete(out_docker)
		testing.expectf(t, strings.contains(out_docker, c.docker_has), "%s (docker) missing %q", c.name, c.docker_has)
		testing.expectf(t, strings.contains(out_docker, "Note: 'docker' is a convenience CLI shim for dokar (daemonless)."), "%s (docker) help must emit shim notice", c.name)

		out_docker_err := c.render("docker", false, context.allocator)
		defer delete(out_docker_err)
		testing.expectf(t, strings.contains(out_docker_err, c.docker_has), "%s (docker err) missing %q", c.name, c.docker_has)
		testing.expectf(t, !strings.contains(out_docker_err, "convenience CLI shim"), "%s (docker err) must not emit shim notice", c.name)
	}

	// Standard single-command help & error-line helpers (ps, exec, etc.).
	ps_dokar := format_subcommand_help("ps [-a|--all]", "List running containers (daemonless).", "dokar", context.allocator)
	defer delete(ps_dokar)
	testing.expect(t, strings.contains(ps_dokar, "Usage: dokar ps [-a|--all]"), "ps help uses dokar")
	testing.expect(t, !strings.contains(ps_dokar, "convenience CLI shim"), "ps help under dokar has no shim notice")

	ps_docker := format_subcommand_help("ps [-a|--all]", "List running containers (daemonless).", "docker", context.allocator)
	defer delete(ps_docker)
	testing.expect(t, strings.contains(ps_docker, "Usage: docker ps [-a|--all]"), "ps help uses docker")
	testing.expect(t, strings.contains(ps_docker, "Note: 'docker' is a convenience CLI shim for dokar (daemonless)."), "ps help under docker has shim notice")

	exec_err_line := format_subcommand_usage_line("exec [options] <container> <cmd>", "docker", context.allocator)
	defer delete(exec_err_line)
	testing.expect_value(t, exec_err_line, "Usage: docker exec [options] <container> <cmd>")

	// Dynamic argv[0] in cp argument error and OCI actionable hints.
	set_cli_prog_name_thread_override("/Users/alice/.local/bin/docker")
	cp_opts, cp_ok := parse_cp_args([]string{"only-one-arg"}, context.allocator)
	defer destroy_cp_cli_options(&cp_opts, context.allocator)
	testing.expect(t, !cp_ok, "cp with 1 arg fails")
	testing.expect(t, strings.contains(cp_opts.err_msg, `"docker cp" requires exactly 2 arguments`), "cp error uses resolved docker prog name")

	auth_hint := oci_actionable_hint(.Unauthorized, "alpine:latest", context.allocator)
	defer delete(auth_hint)
	testing.expect(t, strings.contains(auth_hint, "'docker login'"), "auth hint uses docker login")

	pull_hint := oci_actionable_hint(.Image_Not_Cached, "alpine:3.21", context.allocator)
	defer delete(pull_hint)
	testing.expect(t, strings.contains(pull_hint, "'docker pull alpine:3.21'"), "pull hint uses docker pull")

	plat_hint := oci_actionable_hint(.No_Matching_Platform, "foo:amd64", context.allocator)
	defer delete(plat_hint)
	testing.expect(t, strings.contains(plat_hint, "dokar runs native Apple Silicon"), "platform hint retains dokar runtime identity")

	// Normal non-help command outputs MUST stay 100% clean (zero shim notice) and keep dokar identity even under "docker".
	ver_out := format_version_output(context.allocator)
	defer delete(ver_out)
	testing.expect(t, strings.has_prefix(ver_out, "dokar version "), "version output keeps dokar identity")
	testing.expect(t, strings.contains(ver_out, "Apple Hypervisor.framework (daemonless)"), "version keeps daemonless backend identity")
	testing.expect(t, !strings.contains(ver_out, "convenience CLI shim"), "version output emits zero shim notice")
	testing.expect(t, !strings.contains(ver_out, "Note:"), "version output has no Note line")

	info_out := format_info_output(Env_Paths{dokar_home = "/tmp/dokar-test-nonexistent-info"}, context.allocator)
	defer delete(info_out)
	testing.expect(t, strings.contains(info_out, "Client / Runtime:    dokar "), "info output keeps dokar identity")
	testing.expect(t, strings.contains(info_out, "Daemonless:         true (0 MB idle)"), "info keeps daemonless status")
	testing.expect(t, strings.contains(info_out, "Backend:            Apple Hypervisor.framework"), "info keeps backend identity")
	testing.expect(t, !strings.contains(info_out, "convenience CLI shim"), "info output emits zero shim notice")

	cver_out := format_compose_version_output(Compose_Version_Options{}, context.allocator)
	defer delete(cver_out)
	testing.expect(t, strings.has_prefix(cver_out, "Dokar Compose version v"), "compose version keeps Dokar Compose identity")
	testing.expect(t, !strings.contains(cver_out, "convenience CLI shim"), "compose version emits zero shim notice")

	// system df help keeps dokar runtime description while adapting Usage to docker.
	df_docker := format_system_df_usage("docker", true, context.allocator)
	defer delete(df_docker)
	testing.expect(t, strings.contains(df_docker, "Usage: docker system df "), "system df usage uses docker")
	testing.expect(t, strings.contains(df_docker, "Show dokar disk usage"), "system df description keeps dokar identity")
}

@(test)
test_parse_run_args_no_host_gateway_flag :: proc(t: ^testing.T) {
	mock_lookup_env :: proc(_: string, _ := context.allocator) -> (string, bool) {
		return "", false
	}

	o_def, ok_def := parse_run_args_with_env([]string{"alpine", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_def)
	testing.expect(t, ok_def, "default run args parse")
	testing.expect(t, !o_def.no_host_gateway, "host gateway enabled by default on dokar run")

	o_blk, ok_blk := parse_run_args_with_env([]string{"--no-host-gateway", "alpine", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_blk)
	testing.expect(t, ok_blk, "--no-host-gateway parses cleanly")
	testing.expect(t, o_blk.no_host_gateway, "--no-host-gateway enables block_host_loopback")

	o_bad, ok_bad := parse_run_args_with_env([]string{"--no-host-gateway=yes", "alpine", "true"}, mock_lookup_env)
	defer destroy_run_cli_options(&o_bad)
	testing.expect(t, !ok_bad, "--no-host-gateway rejects unexpected =value")
}
