package dokar

import "core:mem"
import "core:strings"
import "core:testing"

import "vmm"

@(test)
test_parse_tag_args :: proc(t: ^testing.T) {
	o1, ok1 := parse_tag_args([]string{"alpine:3.21", "myrepo/alpine:custom"})
	testing.expect(t, ok1, "valid tag args should parse")
	testing.expect_value(t, o1.source_ref, "alpine:3.21")
	testing.expect_value(t, o1.target_ref, "myrepo/alpine:custom")

	oh, okh := parse_tag_args([]string{"--help"})
	testing.expect(t, okh && oh.show_help, "--help should succeed")

	_, ok_one := parse_tag_args([]string{"alpine"})
	testing.expect(t, !ok_one, "1 arg should fail")

	_, ok_three := parse_tag_args([]string{"a", "b", "c"})
	testing.expect(t, !ok_three, "3 args should fail")

	_, ok_flag := parse_tag_args([]string{"--bogus", "a", "b"})
	testing.expect(t, !ok_flag, "unknown flag should fail")
}

@(test)
test_parse_build_args_standard_and_compose_flags :: proc(t: ^testing.T) {
	fake_env :: proc(key: string, allocator: mem.Allocator) -> (string, bool) {
		if key == "HOST_TOKEN" {
			return strings.clone("secret-42", allocator), true
		}
		return "", false
	}

	args := []string{
		"-t", "myapp:latest",
		"--tag=myapp:v1.0",
		"-f", "Dockerfile.prod",
		"--build-arg", "VER=2.0",
		"--build-arg=MODE=release",
		"--build-arg", "HOST_TOKEN",
		"--build-arg", "UNSET_HOST_VAR",
		"--target", "runtime",
		"--no-cache",
		"--pull",
		"--platform=linux/arm64",
		"--progress=plain",
		"--cpus", "2",
		"-m", "512m",
		".",
	}

	opts, ok := parse_build_args_with_env(args, fake_env, context.allocator)
	defer destroy_build_cli_options(&opts)
	testing.expectf(t, ok, "parse_build_args failed: %s", opts.err_msg)
	testing.expect_value(t, opts.context_path, ".")
	testing.expect_value(t, opts.dockerfile_path, "Dockerfile.prod")
	testing.expect_value(t, len(opts.tags), 2)
	testing.expect_value(t, opts.tags[0], "myapp:latest")
	testing.expect_value(t, opts.tags[1], "myapp:v1.0")
	testing.expect_value(t, len(opts.build_args), 3)
	testing.expect_value(t, opts.build_args[0].key, "VER")
	testing.expect_value(t, opts.build_args[0].value, "2.0")
	testing.expect_value(t, opts.build_args[1].key, "MODE")
	testing.expect_value(t, opts.build_args[1].value, "release")
	testing.expect_value(t, opts.build_args[2].key, "HOST_TOKEN")
	testing.expect_value(t, opts.build_args[2].value, "secret-42")
	testing.expect_value(t, opts.target, "runtime")
	testing.expect(t, opts.no_cache, "no_cache should be true")
	testing.expect(t, opts.pull_always, "pull_always should be true")
	testing.expect_value(t, opts.platform, "linux/arm64")
	testing.expect(t, opts.has_progress_mode && opts.progress_mode == .Plain, "progress should be plain")
	testing.expect_value(t, opts.cpus, u32(2))
	testing.expect_value(t, opts.mem_mib, u64(512))

	// Stdin Dockerfile and quiet flag.
	opts2, ok2 := parse_build_args_with_env([]string{"-f", "-", "-q", "/tmp/ctx"}, fake_env, context.allocator)
	defer destroy_build_cli_options(&opts2)
	testing.expect(t, ok2, "-f - -q should parse")
	testing.expect_value(t, opts2.dockerfile_path, "-")
	testing.expect(t, opts2.quiet, "quiet should be true")
	testing.expect_value(t, opts2.context_path, "/tmp/ctx")

	// Help flag.
	optsh, okh := parse_build_args_with_env([]string{"--help"}, fake_env, context.allocator)
	defer destroy_build_cli_options(&optsh)
	testing.expect(t, okh && optsh.show_help, "--help should succeed")

	// Error cases.
	o_noctx, ok_noctx := parse_build_args_with_env([]string{"-t", "foo:1"}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_noctx)
	testing.expect(t, !ok_noctx, "missing context path should fail")

	o_badplat, ok_badplat := parse_build_args_with_env([]string{"--platform", "linux/amd64", "."}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_badplat)
	testing.expect(t, !ok_badplat, "amd64 platform should be rejected")

	o_badprog, ok_badprog := parse_build_args_with_env([]string{"--progress", "rainbow", "."}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_badprog)
	testing.expect(t, !ok_badprog, "invalid progress mode should be rejected")

	o_badtag, ok_badtag := parse_build_args_with_env([]string{"-t", "INVALID_UPPERCASE:1", "."}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_badtag)
	testing.expect(t, !ok_badtag, "invalid OCI tag should be rejected")

	// Verify default build RAM is >= 1024 MiB (DEFAULT_BUILD_MEM_MIB).
	o_def, ok_def := parse_build_args_with_env([]string{"."}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_def)
	testing.expect(t, ok_def, "default args should parse")
	testing.expect_value(t, o_def.mem_mib, DEFAULT_BUILD_MEM_MIB)
	testing.expect(t, o_def.mem_mib >= 1024, "default build memory should be at least 1024 MiB")
}

@(test)
test_evaluate_build_boot_result_rejects_missing_exit_code :: proc(t: ^testing.T) {
	// Normal clean exit with DOKAR_EXIT=0.
	r_ok := evaluate_build_boot_result(vmm.Boot_Result{
		stop_reason   = .System_Off,
		exit_code     = 0,
		has_exit_code = true,
	})
	defer delete(r_ok.err_msg)
	testing.expect(t, r_ok.ok && r_ok.exit_code == 0, "System_Off with has_exit_code=true should succeed")

	// Non-zero exit code reported cleanly.
	r_nz := evaluate_build_boot_result(vmm.Boot_Result{
		stop_reason   = .System_Off,
		exit_code     = 127,
		has_exit_code = true,
	})
	defer delete(r_nz.err_msg)
	testing.expect(t, r_nz.ok && r_nz.exit_code == 127, "clean non-zero exit should propagate exit_code")

	// Canceled without DOKAR_EXIT (the mid-download bug) MUST fail loudly, never exit 0!
	r_cancel := evaluate_build_boot_result(vmm.Boot_Result{
		stop_reason   = .Canceled,
		exit_code     = 0,
		has_exit_code = false,
	})
	defer delete(r_cancel.err_msg)
	testing.expect(t, !r_cancel.ok && r_cancel.exit_code != 0, "Canceled without exit code must fail")
	testing.expect(t, strings.contains(r_cancel.err_msg, "Canceled"), "error should mention stop_reason")

	// System_Reset without DOKAR_EXIT (kernel panic) MUST fail loudly!
	r_panic := evaluate_build_boot_result(vmm.Boot_Result{
		stop_reason   = .System_Reset,
		exit_code     = 0,
		has_exit_code = false,
	})
	defer delete(r_panic.err_msg)
	testing.expect(t, !r_panic.ok, "System_Reset without exit code must fail")

	// Explicit VMM Error MUST fail loudly!
	r_err := evaluate_build_boot_result(vmm.Boot_Result{
		stop_reason = .Error,
		err_msg     = "vCPU fault",
	})
	defer delete(r_err.err_msg)
	testing.expect(t, !r_err.ok && strings.contains(r_err.err_msg, "vCPU fault"), "Error should propagate err_msg")
}
