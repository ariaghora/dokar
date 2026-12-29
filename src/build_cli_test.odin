package dokar

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "build"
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

	o_amd64, ok_amd64 := parse_build_args_with_env([]string{"--platform", "linux/amd64", "."}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_amd64)
	testing.expect(t, ok_amd64, "linux/amd64 platform should be accepted")
	testing.expect_value(t, o_amd64.platform, "linux/amd64")
	testing.expect_value(t, o_amd64.platform_explicit, true)

	o_x86, ok_x86 := parse_build_args_with_env([]string{"--platform=x86_64", "."}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_x86)
	testing.expect(t, ok_x86 && o_x86.platform == "linux/amd64" && o_x86.platform_explicit, "x86_64 alias should normalize to linux/amd64")

	o_badplat, ok_badplat := parse_build_args_with_env([]string{"--platform", "windows/amd64", "."}, fake_env, context.allocator)
	defer destroy_build_cli_options(&o_badplat)
	testing.expect(t, !ok_badplat, "unsupported platform should be rejected")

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

@(private = "file")
Test_Build_Render_Sink :: struct {
	buf:    [dynamic]u8,
	now_ns: i64,
}

@(private = "file")
test_build_render_write :: proc(ud: rawptr, data: []u8) {
	s := (^Test_Build_Render_Sink)(ud)
	append(&s.buf, ..data)
}

@(private = "file")
test_build_render_clock :: proc(ud: rawptr) -> i64 {
	s := (^Test_Build_Render_Sink)(ud)
	return s.now_ns
}

@(test)
test_build_progress_plain_ansi_and_cr_sanitization :: proc(t: ^testing.T) {
	sink := Test_Build_Render_Sink{
		buf = make([dynamic]u8, 0, 1024),
	}
	defer delete(sink.buf)

	r := Build_Progress_Renderer{
		is_tty         = false,
		term_cols      = 80,
		write_fn       = test_build_render_write,
		write_userdata = &sink,
		clock_fn       = test_build_render_clock,
		clock_userdata = &sink,
	}

	build_progress_cb(&r, build.Build_Progress_Event{
		kind        = .Step_Start,
		stage_name  = "base",
		step_num    = 2,
		step_total  = 5,
		instruction = "RUN apt-get update",
	})
	// Mix ANSI CSI color/cursor codes, OSC title, \r overwrite ticks, and CRLF.
	chunk := "\x1b[32mDownloading\x1b[0m 10%\r\x1b[2KDownloading 50%\r\x1b[1ADownloading 100%\r\n\x1b]0;title\x07clean line\npartial"
	build_progress_cb(&r, build.Build_Progress_Event{
		kind       = .Step_Output,
		stage_name = "base",
		step_num   = 2,
		step_total = 5,
		output     = transmute([]u8)chunk,
	})
	build_progress_cb(&r, build.Build_Progress_Event{
		kind        = .Step_Done,
		stage_name  = "base",
		step_num    = 2,
		step_total  = 5,
		instruction = "RUN apt-get update",
		duration_ms = 1250.0,
	})

	out := string(sink.buf[:])
	testing.expect(t, !strings.contains(out, "\x1b"), "plain mode must strip all ANSI escape sequences")
	testing.expect(t, !strings.contains(out, "Downloading 10%"), "CR overwrite must replace superseded progress ticks")
	testing.expect(t, !strings.contains(out, "Downloading 50%"), "CR overwrite must replace superseded progress ticks")
	testing.expect(t, strings.contains(out, "  | Downloading 100%\n"), "final CR-overwritten line must be emitted")
	testing.expect(t, strings.contains(out, "  | clean line\n"), "OSC title stripped and clean line preserved")
	testing.expect(t, strings.contains(out, "  | partial\n"), "trailing partial line flushed on Step_Done")
	testing.expect(t, strings.contains(out, "[base 2/5] DONE (1.2s)\n") || strings.contains(out, "[base 2/5] DONE (1.3s)\n"), "DONE line formatted cleanly")
}

@(test)
test_build_progress_tty_rolling_viewport_clamp_collapse_and_failure :: proc(t: ^testing.T) {
	sink := Test_Build_Render_Sink{
		buf    = make([dynamic]u8, 0, 4096),
		now_ns = 1_000_000_000,
	}
	defer delete(sink.buf)

	r := Build_Progress_Renderer{
		is_tty             = true,
		term_cols          = 40,
		max_viewport_lines = 4,
		draw_interval_ns   = 50_000_000,
		write_fn           = test_build_render_write,
		write_userdata     = &sink,
		clock_fn           = test_build_render_clock,
		clock_userdata     = &sink,
	}

	// 1. Active RUN step with 6 output lines (viewport cap = 4 -> rolls to last 4) + width clamping.
	build_progress_cb(&r, build.Build_Progress_Event{
		kind        = .Step_Start,
		stage_name  = "app",
		step_num    = 3,
		step_total  = 4,
		instruction = "RUN echo very long command that exceeds forty terminal columns easily",
	})
	testing.expect_value(t, r.viewport_drawn_lines, 1)

	sink.now_ns += 100_000_000
	build_progress_cb(&r, build.Build_Progress_Event{
		kind   = .Step_Output,
		output = transmute([]u8)string("line1\nline2\nline3\nline4\nline5\nline6_very_long_output_exceeding_forty_columns_wide\n"),
	})
	// Viewport should hold 1 header + 4 rolling lines = 5 lines total.
	testing.expect_value(t, r.viewport_drawn_lines, 5)
	// Check the last drawn frame erased previous 1-line header and clamped long line with "...".
	out_mid := string(sink.buf[:])
	testing.expect(t, strings.contains(out_mid, "\x1b[1A\r\x1b[J"), "redraw must move cursor up exact previous viewport line count")
	testing.expect(t, !strings.contains(out_mid, "  | line1\n"), "rolled-off line1 should not appear in 4-line window")
	testing.expect(t, strings.contains(out_mid, "  | line3\n"), "line3 should appear in 4-line window")
	testing.expect(t, strings.contains(out_mid, "...\n"), "overlong lines must clamp with ellipsis to term_cols")

	// 2. Step_Done collapses the 5-line viewport cleanly to 1 DONE summary line.
	clear(&sink.buf)
	build_progress_cb(&r, build.Build_Progress_Event{
		kind        = .Step_Done,
		stage_name  = "app",
		step_num    = 3,
		step_total  = 4,
		instruction = "RUN echo done",
		duration_ms = 245.5,
	})
	out_done := string(sink.buf[:])
	testing.expect_value(t, r.viewport_drawn_lines, 0)
	testing.expect(t, strings.has_prefix(out_done, "\x1b[5A\r\x1b[J"), "Step_Done must erase all 5 viewport lines")
	testing.expect(t, strings.contains(out_done, "[app 3/4] DONE (245.5ms)"), "Step_Done emits single summary line")

	// 3. Step_Failed keeps recent output lines visible and prints FAILED below them.
	clear(&sink.buf)
	sink.now_ns += 100_000_000
	build_progress_cb(&r, build.Build_Progress_Event{
		kind        = .Step_Start,
		stage_name  = "app",
		step_num    = 4,
		step_total  = 4,
		instruction = "RUN failing-cmd",
	})
	sink.now_ns += 100_000_000
	build_progress_cb(&r, build.Build_Progress_Event{
		kind   = .Step_Output,
		output = transmute([]u8)string("fatal: package not found\n"),
	})
	clear(&sink.buf)
	sink.now_ns += 100_000_000
	build_progress_cb(&r, build.Build_Progress_Event{
		kind        = .Step_Failed,
		stage_name  = "app",
		step_num    = 4,
		step_total  = 4,
		instruction = "RUN failing-cmd",
		duration_ms = 320.0,
	})
	out_fail := string(sink.buf[:])
	testing.expect_value(t, r.viewport_drawn_lines, 0)
	testing.expect(t, strings.contains(out_fail, "  | fatal: package not found\n"), "Step_Failed must retain recent output lines")
	testing.expect(t, strings.contains(out_fail, "[app 4/4] FAILED (320.0ms)\n"), "Step_Failed must print FAILED line below output")
}

@(test)
test_build_progress_concurrent_multistage_tty_and_plain :: proc(t: ^testing.T) {
	// 1. Concurrent TTY multi-stage live rolling viewport.
	tty_sink := Test_Build_Render_Sink{
		buf    = make([dynamic]u8, 0, 4096),
		now_ns = 1_000_000_000,
	}
	defer delete(tty_sink.buf)

	rt := Build_Progress_Renderer{
		is_tty             = true,
		term_cols          = 80,
		max_viewport_lines = 6,
		draw_interval_ns   = 50_000_000,
		write_fn           = test_build_render_write,
		write_userdata     = &tty_sink,
		clock_fn           = test_build_render_clock,
		clock_userdata     = &tty_sink,
	}

	build_progress_cb(&rt, build.Build_Progress_Event{
		kind        = .Step_Start,
		stage_name  = "frontend",
		stage_index = 0,
		step_num    = 2,
		step_total  = 3,
		instruction = "RUN npm run build",
	})
	build_progress_cb(&rt, build.Build_Progress_Event{
		kind        = .Step_Start,
		stage_name  = "backend",
		stage_index = 1,
		step_num    = 2,
		step_total  = 3,
		instruction = "RUN cargo build",
	})
	testing.expect_value(t, rt.active_count, 2)
	testing.expect_value(t, rt.viewport_drawn_lines, 2) // 2 active stage headers

	tty_sink.now_ns += 100_000_000
	build_progress_cb(&rt, build.Build_Progress_Event{
		kind        = .Step_Output,
		stage_name  = "frontend",
		stage_index = 0,
		output      = transmute([]u8)string("vite bundle ready\n"),
	})
	tty_sink.now_ns += 100_000_000
	build_progress_cb(&rt, build.Build_Progress_Event{
		kind        = .Step_Output,
		stage_name  = "backend",
		stage_index = 1,
		output      = transmute([]u8)string("Compiling server v0.1\n"),
	})
	testing.expect_value(t, rt.viewport_drawn_lines, 4) // 2 headers + 2 output lines

	// Finish frontend while backend is still running -> frontend freezes cleanly above live backend viewport.
	clear(&tty_sink.buf)
	build_progress_cb(&rt, build.Build_Progress_Event{
		kind        = .Step_Done,
		stage_name  = "frontend",
		stage_index = 0,
		step_num    = 2,
		step_total  = 3,
		instruction = "RUN npm run build",
		duration_ms = 510.0,
	})
	out_fe_done := string(tty_sink.buf[:])
	testing.expect_value(t, rt.active_count, 1)
	testing.expect_value(t, rt.viewport_drawn_lines, 2) // backend header + 1 line still live
	testing.expect(t, strings.contains(out_fe_done, "[frontend 2/3] DONE (510.0ms)"), "completed stage frozen above viewport")
	testing.expect(t, strings.contains(out_fe_done, "[backend 2/3] RUN cargo build"), "sibling stage stays live below")

	// Finish backend -> viewport clears cleanly to 0 lines.
	build_progress_cb(&rt, build.Build_Progress_Event{
		kind        = .Step_Done,
		stage_name  = "backend",
		stage_index = 1,
		step_num    = 2,
		step_total  = 3,
		instruction = "RUN cargo build",
		duration_ms = 920.0,
	})
	testing.expect_value(t, rt.active_count, 0)
	testing.expect_value(t, rt.viewport_drawn_lines, 0)

	// 2. Concurrent plain mode: per-stage line buffers prevent partial-line interleaving!
	plain_sink := Test_Build_Render_Sink{buf = make([dynamic]u8, 0, 2048)}
	defer delete(plain_sink.buf)
	rp := Build_Progress_Renderer{
		is_tty         = false,
		term_cols      = 80,
		write_fn       = test_build_render_write,
		write_userdata = &plain_sink,
		clock_fn       = test_build_render_clock,
		clock_userdata = &plain_sink,
	}
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Start, stage_name = "fe", stage_index = 0, step_num = 1, step_total = 2, instruction = "RUN fe"})
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Start, stage_name = "be", stage_index = 1, step_num = 1, step_total = 2, instruction = "RUN be"})
	// Interleave partial chunks from both stages!
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Output, stage_name = "fe", stage_index = 0, output = transmute([]u8)string("front-")})
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Output, stage_name = "be", stage_index = 1, output = transmute([]u8)string("back-")})
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Output, stage_name = "fe", stage_index = 0, output = transmute([]u8)string("end\n")})
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Output, stage_name = "be", stage_index = 1, output = transmute([]u8)string("end\n")})
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Done, stage_name = "fe", stage_index = 0, step_num = 1, step_total = 2, duration_ms = 10.0})
	build_progress_cb(&rp, build.Build_Progress_Event{kind = .Step_Done, stage_name = "be", stage_index = 1, step_num = 1, step_total = 2, duration_ms = 20.0})

	pout := string(plain_sink.buf[:])
	testing.expect(t, strings.contains(pout, "[fe] | front-end\n"), "fe line assembled intact without mid-line interleaving")
	testing.expect(t, strings.contains(pout, "[be] | back-end\n"), "be line assembled intact without mid-line interleaving")
}

@(test)
test_m2_build_run_subproc_spec_permissions_and_excl :: proc(t: ^testing.T) {
	base_dir := fmt.aprintf("/tmp/dokar-build-cli-sec-%d-%x", os.get_pid(), u64(time.now()._nsec))
	defer {
		_ = os.remove_all(base_dir)
		delete(base_dir)
	}
	testing.expect(t, os.make_directory_all(base_dir) == nil, "mkdir base_dir")

	run_dir, dir_fd, spec_name, spec_path, res_path, ok := prepare_build_run_subproc_dir(base_dir, 42, context.allocator)
	testing.expect(t, ok, "prepare_build_run_subproc_dir succeeds")
	testing.expect(t, dir_fd >= 0, "dir_fd valid")
	defer {
		if dir_fd >= 0 {
			posix.close(dir_fd)
		}
		delete(run_dir)
		delete(spec_name)
		delete(spec_path)
		delete(res_path)
	}

	// 1. Parent directory must have strict 0700 permissions.
	dir_st: posix.stat_t
	testing.expect(t, posix.lstat(strings.clone_to_cstring(run_dir, context.temp_allocator), &dir_st) == .OK, "lstat run_dir")
	testing.expect(t, posix.S_ISDIR(dir_st.st_mode), "run_dir is a directory")
	testing.expect_value(t, u16(transmute(u16)dir_st.st_mode) & 0o7777, u16(0o0700))

	// 2. Spec file must be created with 0600 permissions inside the 0700 dir.
	payload := transmute([]u8)string(`{"env":["SECRET_TOKEN=topsecret"],"argv":["/bin/sh","-c","true"]}`)
	testing.expect(t, write_private_run_spec_file(dir_fd, spec_name, payload), "write_private_run_spec_file succeeds")

	file_st: posix.stat_t
	testing.expect(t, posix.lstat(strings.clone_to_cstring(spec_path, context.temp_allocator), &file_st) == .OK, "lstat spec_path")
	testing.expect(t, posix.S_ISREG(file_st.st_mode), "spec_path is regular file")
	testing.expect_value(t, u16(transmute(u16)file_st.st_mode) & 0o7777, u16(0o0600))

	raw, rerr := os.read_entire_file(spec_path, context.allocator)
	testing.expect(t, rerr == nil, "read back spec file")
	defer delete(raw)
	testing.expect_value(t, string(raw), string(payload))

	// 3. O_CREAT | O_EXCL | O_NOFOLLOW must refuse overwriting existing file or following symlinks.
	testing.expect(t, !write_private_run_spec_file(dir_fd, spec_name, payload), "O_EXCL rejects pre-existing spec file")

	outside_target := fmt.aprintf("%s/outside.json", base_dir); defer delete(outside_target)
	sym_path := fmt.aprintf("%s/evil-spec.json", run_dir); defer delete(sym_path)
	testing.expect(t, posix.symlink(strings.clone_to_cstring(outside_target, context.temp_allocator), strings.clone_to_cstring(sym_path, context.temp_allocator)) == .OK, "create symlink")
	testing.expect(t, !write_private_run_spec_file(dir_fd, "evil-spec.json", payload), "O_EXCL|O_NOFOLLOW rejects symlink target")
	testing.expect(t, !os.exists(outside_target), "symlink target must never be created")

	// 4. Pre-existing directory/symlink at run_dir path must be rejected by prepare_build_run_subproc_dir.
	dup_dir, dup_fd, dup_sn, dup_sp, dup_rp, dup_ok := prepare_build_run_subproc_dir(base_dir, 42, context.allocator)
	testing.expect(t, !dup_ok, "duplicate run_dir must fail closed")
	if dup_fd >= 0 do posix.close(dup_fd)
	delete(dup_dir); delete(dup_sn); delete(dup_sp); delete(dup_rp)
}
