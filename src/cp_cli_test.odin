package dokar

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import "ext2"

@(private = "file")
cp_test_make_dir :: proc(t: ^testing.T, label: string) -> string {
	dir := fmt.aprintf("/tmp/dokar-cp-test-%s-%d", label, int(posix.getpid()))
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil, "create temp test dir")
	return dir
}

@(private = "file")
cp_test_write_file :: proc(t: ^testing.T, path: string, data: []u8, mode: u16 = 0o644) {
	testing.expect(t, os.write_entire_file(path, data) == nil, "write test file")
	cpath := strings.clone_to_cstring(path)
	defer delete(cpath)
	_ = posix.chmod(cpath, transmute(posix.mode_t)(mode & 0o7777))
}

@(private = "file")
cp_test_create_base_ext2 :: proc(t: ^testing.T, img_path: string) {
	tree: ext2.VFS_Tree
	ext2.vfs_init(&tree, context.allocator)
	defer ext2.vfs_destroy(&tree)

	ext2.vfs_set_dir(&tree, []string{"etc"}, 0o755, 0, 0, 1700000000)
	ext2.vfs_set_file(&tree, []string{"etc", "hosts"}, transmute([]u8)string("127.0.0.1 localhost\n"), 0o644, 0, 0, 1700000000)
	ext2.vfs_set_dir(&tree, []string{"app"}, 0o755, 0, 0, 1700000000)
	ext2.vfs_set_dir(&tree, []string{"app", "nested"}, 0o750, 0, 0, 1700000000)
	ext2.vfs_set_dir(&tree, []string{"app", "empty_dir"}, 0o755, 0, 0, 1700000000)
	ext2.vfs_set_file(&tree, []string{"app", "hello.txt"}, transmute([]u8)string("hello from stopped container\n"), 0o644, 1000, 1000, 1700000001)
	ext2.vfs_set_file(&tree, []string{"app", "run.sh"}, transmute([]u8)string("#!/bin/sh\necho ok\n"), 0o755, 0, 0, 1700000002)
	ext2.vfs_set_file(&tree, []string{"app", "nested", "secret.key"}, transmute([]u8)string("top-secret"), 0o600, 0, 0, 1700000003)
	ext2.vfs_set_symlink(&tree, []string{"app", "link_file"}, "hello.txt", 0, 0, 1700000004)
	ext2.vfs_set_symlink(&tree, []string{"app", "link_dir"}, "nested", 0, 0, 1700000005)
	ext2.vfs_set_symlink(&tree, []string{"app", "dangling"}, "does-not-exist", 0, 0, 1700000006)
	ext2.vfs_set_dir(&tree, []string{"tmp"}, 0o1777, 0, 0, 1700000000)
	ext2.vfs_set_dir(&tree, []string{"usr", "bin"}, 0o755, 0, 0, 1700000000)
	ext2.vfs_set_symlink(&tree, []string{"bin"}, "usr/bin", 0, 0, 1700000000)

	_, ok := ext2.vfs_build_ext2_to_file(&tree, img_path, ext2.OCI_Build_Options{
		min_size_mib             = 4,
		headroom_percent         = 25,
		skip_default_mountpoints = true,
	}, context.allocator)
	testing.expect(t, ok, "build base ext2 image")
}

@(test)
test_cp_parse_args_and_endpoint_validation :: proc(t: ^testing.T) {
	// 1. Container -> host with short flag cluster
	{
		opts, ok := parse_cp_args([]string{"-aLq", "web:/etc/hosts", "/tmp/hosts"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse container->host with -aLq")
		testing.expect_value(t, opts.archive, true)
		testing.expect_value(t, opts.follow_link, true)
		testing.expect_value(t, opts.quiet, true)
		testing.expect_value(t, opts.direction, Cp_Direction.From_Container)
		testing.expect_value(t, opts.container, "web")
		testing.expect_value(t, opts.container_path, "/etc/hosts")
		testing.expect_value(t, opts.host_path, "/tmp/hosts")
	}

	// 2. Host -> container with long flags
	{
		opts, ok := parse_cp_args([]string{"--archive", "--follow-link", "--quiet", "./local.txt", "mybox:/app/"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse host->container with long flags")
		testing.expect_value(t, opts.archive, true)
		testing.expect_value(t, opts.follow_link, true)
		testing.expect_value(t, opts.quiet, true)
		testing.expect_value(t, opts.direction, Cp_Direction.To_Container)
		testing.expect_value(t, opts.container, "mybox")
		testing.expect_value(t, opts.container_path, "/app/")
		testing.expect_value(t, opts.host_path, "./local.txt")
	}

	// 3. '-' stdout and stdin tar streaming
	{
		opts, ok := parse_cp_args([]string{"mybox:/app", "-"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse container->stdout '-'")
		testing.expect_value(t, opts.direction, Cp_Direction.From_Container)
		testing.expect_value(t, opts.host_path, "-")
	}
	{
		opts, ok := parse_cp_args([]string{"-", "mybox:/app"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse stdin '-' -> container")
		testing.expect_value(t, opts.direction, Cp_Direction.To_Container)
		testing.expect_value(t, opts.host_path, "-")
	}

	// 4. Local host path containing ':' (absolute or ./ prefix or subdir/) is NOT treated as container
	{
		opts, ok := parse_cp_args([]string{"/tmp/foo:bar.txt", "c1:/tmp/"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "absolute host path with colon")
		testing.expect_value(t, opts.direction, Cp_Direction.To_Container)
		testing.expect_value(t, opts.host_path, "/tmp/foo:bar.txt")
		testing.expect_value(t, opts.container, "c1")
	}
	{
		opts, ok := parse_cp_args([]string{"./a:b", "c1:/tmp/"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "relative ./ host path with colon")
		testing.expect_value(t, opts.direction, Cp_Direction.To_Container)
	}
	{
		opts, ok := parse_cp_args([]string{"dir/a:b", "c1:/tmp/"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "subdir host path with colon")
		testing.expect_value(t, opts.direction, Cp_Direction.To_Container)
	}

	// 5. Empty container path after ':' defaults to "."
	{
		opts, ok := parse_cp_args([]string{"c1:", "/tmp/out"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "empty container path after colon")
		testing.expect_value(t, opts.container, "c1")
		testing.expect_value(t, opts.container_path, ".")
	}

	// 6. Help flag
	{
		opts, ok := parse_cp_args([]string{"--help"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "--help succeeds")
		testing.expect_value(t, opts.show_help, true)
	}

	// 7. Error cases: neither container, both containers, wrong arg count, unknown flag
	{
		opts, ok := parse_cp_args([]string{"/tmp/a", "/tmp/b"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, !ok, "neither endpoint is container")
		testing.expect(t, strings.contains(opts.err_msg, "at least one container"), "expected Docker message")
		testing.expect(t, opts.err_exit_code != 0, "non-zero exit code")
	}
	{
		opts, ok := parse_cp_args([]string{"c1:/a", "c2:/b"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, !ok, "both endpoints are containers")
		testing.expect(t, strings.contains(opts.err_msg, "copying between containers is not supported"), "expected Docker message")
		testing.expect(t, opts.err_exit_code != 0, "non-zero exit code")
	}
	{
		opts, ok := parse_cp_args([]string{"c1:/a"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, !ok, "missing destination arg")
	}
	{
		opts, ok := parse_cp_args([]string{"c1:/a", "/tmp/b", "extra"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, !ok, "too many positional args")
	}
	{
		opts, ok := parse_cp_args([]string{"--bogus", "c1:/a", "/tmp/b"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, !ok, "unknown flag rejected")
		testing.expect(t, opts.err_exit_code != 0, "non-zero exit code")
	}
}

@(test)
test_cp_docker_path_resolution_rules :: proc(t: ^testing.T) {
	// Relative container path resolution with WORKDIR
	{
		p1 := resolve_container_cp_path("data/file.txt", "/app")
		defer delete(p1)
		testing.expect_value(t, p1, "/app/data/file.txt")

		p2 := resolve_container_cp_path(".", "/app")
		defer delete(p2)
		testing.expect_value(t, p2, "/app/.")

		p3 := resolve_container_cp_path("etc/hosts", "")
		defer delete(p3)
		testing.expect_value(t, p3, "/etc/hosts")

		p4 := resolve_container_cp_path("/var/log/", "/app")
		defer delete(p4)
		testing.expect_value(t, p4, "/var/log/")
	}

	// 1. Single file -> existing dir: preserves src basename
	{
		p, ok := plan_cp_operation("/src/a.txt", "/dst", .File, .Dir, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "file -> existing dir")
		testing.expect_value(t, p.src_is_dir, false)
		testing.expect_value(t, p.extract_base_dir, "/dst")
		testing.expect_value(t, p.rebase_name, "a.txt")
	}

	// 2. Single file -> new file path (parent exists): renames to dst basename
	{
		p, ok := plan_cp_operation("/src/a.txt", "/dst/renamed.txt", .File, .Missing, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "file -> new path")
		testing.expect_value(t, p.extract_base_dir, "/dst")
		testing.expect_value(t, p.rebase_name, "renamed.txt")
	}

	// 3. Single file -> existing file: overwrites dst
	{
		p, ok := plan_cp_operation("/src/a.txt", "/dst/existing.txt", .File, .File, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "file -> existing file")
		testing.expect_value(t, p.extract_base_dir, "/dst")
		testing.expect_value(t, p.rebase_name, "existing.txt")
	}

	// 4. Single file -> missing dir with trailing '/': ERROR
	{
		p, ok := plan_cp_operation("/src/a.txt", "/dst/nodir/", .File, .Missing, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, !ok, "file -> missing dir ending with / must fail")
	}

	// 5. Single file -> existing file with trailing '/': ERROR
	{
		p, ok := plan_cp_operation("/src/a.txt", "/dst/f.txt/", .File, .File, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, !ok, "file -> existing file ending with / must fail")
	}

	// 6. Single file with trailing '/' on src: ERROR
	{
		p, ok := plan_cp_operation("/src/a.txt/", "/dst", .File, .Dir, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, !ok, "file src ending with / must fail")
	}

	// 7. Dir -> existing dir (no /.): copies directory itself into dst/src
	{
		p, ok := plan_cp_operation("/src/mydir", "/dst", .Dir, .Dir, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "dir -> existing dir")
		testing.expect_value(t, p.src_is_dir, true)
		testing.expect_value(t, p.copy_contents_only, false)
		testing.expect_value(t, p.create_dst_dir, false)
		testing.expect_value(t, p.extract_base_dir, "/dst")
		testing.expect_value(t, p.rebase_name, "mydir")
	}

	// 8. Dir/. -> existing dir: copies contents directly into dst
	{
		p, ok := plan_cp_operation("/src/mydir/.", "/dst", .Dir, .Dir, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "dir/. -> existing dir")
		testing.expect_value(t, p.src_is_dir, true)
		testing.expect_value(t, p.copy_contents_only, true)
		testing.expect_value(t, p.extract_base_dir, "/dst")
		testing.expect_value(t, p.rebase_name, "")
	}

	// 9. Dir -> missing dst (parent exists): creates dst and copies contents into it
	{
		p, ok := plan_cp_operation("/src/mydir", "/dst/newdir", .Dir, .Missing, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "dir -> newdir")
		testing.expect_value(t, p.create_dst_dir, true)
		testing.expect_value(t, p.copy_contents_only, true)
		testing.expect_value(t, p.extract_base_dir, "/dst/newdir")
		testing.expect_value(t, p.rebase_name, "")
	}

	// 10. Dir -> existing file: ERROR
	{
		p, ok := plan_cp_operation("/src/mydir", "/dst/file.txt", .Dir, .File, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, !ok, "dir -> existing file must fail")
	}

	// 11. Symlink without -L vs with -L vs dangling
	{
		p, ok := plan_cp_operation("/src/l", "/dst", .Symlink_Dir, .Dir, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "symlink_dir without -L copies link itself")
		testing.expect_value(t, p.follow_src_symlink, false)
		testing.expect_value(t, p.src_is_dir, false)
	}
	{
		p, ok := plan_cp_operation("/src/l", "/dst", .Symlink_Dir, .Dir, .Dir, true)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "symlink_dir with -L follows to dir")
		testing.expect_value(t, p.follow_src_symlink, true)
		testing.expect_value(t, p.src_is_dir, true)
		testing.expect_value(t, p.rebase_name, "l")
	}
	{
		p, ok := plan_cp_operation("/src/bad", "/dst", .Symlink_Dangling, .Dir, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "dangling symlink without -L copies link itself")
		testing.expect_value(t, p.follow_src_symlink, false)
	}
	{
		p, ok := plan_cp_operation("/src/bad", "/dst", .Symlink_Dangling, .Dir, .Dir, true)
		defer destroy_cp_plan(&p)
		testing.expect(t, !ok, "dangling symlink with -L must fail")
	}

	// 12. '-' stdin tar -> dir vs file
	{
		p, ok := plan_cp_operation("-", "/app", .Stdio, .Dir, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "stdin -> existing dir")
		testing.expect_value(t, p.extract_base_dir, "/app")
	}
	{
		p, ok := plan_cp_operation("-", "/app/file", .Stdio, .File, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, !ok, "stdin -> non-dir must fail")
	}

	// 13. Container -> '-' stdout tar
	{
		p, ok := plan_cp_operation("/app/.", "-", .Dir, .Stdio, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "dir/. -> stdout")
		testing.expect_value(t, p.copy_contents_only, true)
		testing.expect_value(t, p.rebase_name, "")
	}
	{
		p, ok := plan_cp_operation("/app", "-", .Dir, .Stdio, .Dir, false)
		defer destroy_cp_plan(&p)
		testing.expect(t, ok, "dir -> stdout")
		testing.expect_value(t, p.copy_contents_only, false)
		testing.expect_value(t, p.rebase_name, "app")
	}
}

@(test)
test_cp_stopped_container_ext2_roundtrip :: proc(t: ^testing.T) {
	base := cp_test_make_dir(t, "stopped-roundtrip")
	defer delete(base)
	defer _ = os.remove_all(base)

	cdir := join_dir_file(base, "containers")
	defer delete(cdir)
	testing.expect(t, os.make_directory_all(cdir) == nil, "mkdir containers")

	img_path := join_dir_file(base, "rootfs.img")
	defer delete(img_path)
	cp_test_create_base_ext2(t, img_path)

	rec := Container_Record{
		id           = "aabbcc112233",
		name         = "stopped-box",
		pid          = -1,
		status       = "exited",
		workdir      = "/app",
		rootfs_path  = img_path,
		rootfs_owned = true,
	}
	sp, sok := save_container_record(cdir, rec)
	defer delete(sp)
	testing.expect(t, sok, "save stopped container record")

	// 1. Copy single file from stopped container (using relative path against WORKDIR) -> host rename
	out_hello := join_dir_file(base, "hello_copy.txt")
	defer delete(out_hello)
	{
		opts, ok := parse_cp_args([]string{"stopped-box:hello.txt", out_hello})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts), 0)
		data, rerr := os.read_entire_file(out_hello, context.allocator)
		defer delete(data)
		testing.expect(t, rerr == nil, "read extracted hello")
		testing.expect_value(t, string(data), "hello from stopped container\n")
	}

	// 2. Copy directory from stopped container -> new host dir (verifying nested dirs, empty dir, modes, symlinks)
	out_app := join_dir_file(base, "app_dump")
	defer delete(out_app)
	{
		opts, ok := parse_cp_args([]string{"stopped-box:/app", out_app})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts), 0)

		empty_sub := join_dir_file(out_app, "empty_dir")
		defer delete(empty_sub)
		testing.expect(t, os.is_dir(empty_sub), "empty_dir preserved")

		run_sh := join_dir_file(out_app, "run.sh")
		defer delete(run_sh)
		c_run := strings.clone_to_cstring(run_sh)
		defer delete(c_run)
		st: posix.stat_t
		testing.expect(t, posix.lstat(c_run, &st) == .OK, "stat run.sh")
		testing.expect_value(t, u16(transmute(u16)st.st_mode) & 0o777, u16(0o755))

		secret := join_dir_file(out_app, "nested/secret.key")
		defer delete(secret)
		c_sec := strings.clone_to_cstring(secret)
		defer delete(c_sec)
		testing.expect(t, posix.lstat(c_sec, &st) == .OK, "stat secret.key")
		testing.expect_value(t, u16(transmute(u16)st.st_mode) & 0o777, u16(0o600))

		link_f := join_dir_file(out_app, "link_file")
		defer delete(link_f)
		c_lf := strings.clone_to_cstring(link_f)
		defer delete(c_lf)
		testing.expect(t, posix.lstat(c_lf, &st) == .OK && posix.S_ISLNK(st.st_mode), "link_file is symlink")
		lbuf: [256]u8
		ln := posix.readlink(c_lf, &lbuf[0], len(lbuf))
		testing.expect(t, ln > 0 && string(lbuf[:int(ln)]) == "hello.txt", "symlink target preserved")
	}

	// 3. Copy with -L follows top-level symlink to file
	out_followed := join_dir_file(base, "followed.txt")
	defer delete(out_followed)
	{
		opts, ok := parse_cp_args([]string{"-L", "stopped-box:/app/link_file", out_followed})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse -L")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts), 0)

		c_fl := strings.clone_to_cstring(out_followed)
		defer delete(c_fl)
		st: posix.stat_t
		testing.expect(t, posix.lstat(c_fl, &st) == .OK && posix.S_ISREG(st.st_mode), "-L copied regular file, not symlink")
		data, rerr := os.read_entire_file(out_followed, context.allocator)
		defer delete(data)
		testing.expect(t, rerr == nil && string(data) == "hello from stopped container\n", "followed content matches")
	}

	// 4. Copy binary payload (> 128 KiB spanning indirect ext2 blocks) + nested dir + symlink host -> stopped container -> host
	host_src_dir := join_dir_file(base, "host_payload")
	defer delete(host_src_dir)
	host_nested := join_dir_file(host_src_dir, "sub/deep")
	defer delete(host_nested)
	host_empty := join_dir_file(host_src_dir, "empty_sub")
	defer delete(host_empty)
	testing.expect(t, os.make_directory_all(host_nested) == nil, "mkdir host_nested")
	testing.expect(t, os.make_directory_all(host_empty) == nil, "mkdir host_empty")

	bin_len := 180 * 1024 + 137 // > 12 direct blocks (48 KiB), exercises single-indirect blocks
	bin_data := make([]u8, bin_len)
	defer delete(bin_data)
	for i in 0 ..< bin_len {
		bin_data[i] = u8((i * 131 + 17) & 0xFF)
	}
	host_bin := join_dir_file(host_nested, "blob.bin")
	defer delete(host_bin)
	cp_test_write_file(t, host_bin, bin_data, 0o751)

	host_sym := join_dir_file(host_src_dir, "rel_sym")
	defer delete(host_sym)
	c_hsym := strings.clone_to_cstring(host_sym)
	defer delete(c_hsym)
	testing.expect(t, posix.symlink("sub/deep/blob.bin", c_hsym) == .OK, "create host symlink")

	// Inject host_payload into stopped container's existing /app -> creates /app/host_payload/...
	{
		opts, ok := parse_cp_args([]string{host_src_dir, "stopped-box:/app"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse host->stopped dir")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts), 0)
	}

	// Also verify copying through usr-merged symlink /bin -> usr/bin preserves symlink!
	tool_file := join_dir_file(base, "mytool")
	defer delete(tool_file)
	cp_test_write_file(t, tool_file, transmute([]u8)string("#!/bin/sh\necho tool\n"), 0o755)
	{
		opts, ok := parse_cp_args([]string{tool_file, "stopped-box:/bin/"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse host->stopped /bin/")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts), 0)
	}

	// Read back from stopped container's ext2 directly and verify existing files + new binary + modes + symlinks!
	{
		tree, tok := ext2.read_ext2_file_to_vfs(img_path, context.allocator)
		testing.expect(t, tok, "re-read updated ext2")
		defer ext2.vfs_destroy(&tree)

		// Existing file still intact
		hid, hfound := ext2.vfs_lookup_parts(&tree, []string{"etc", "hosts"}, false)
		testing.expect(t, hfound && string(tree.nodes[hid].data) == "127.0.0.1 localhost\n", "existing /etc/hosts intact")

		// New binary file intact with exact mode & uid=0 (without -a)
		bid, bfound := ext2.vfs_lookup_parts(&tree, []string{"app", "host_payload", "sub", "deep", "blob.bin"}, false)
		testing.expect(t, bfound, "blob.bin exists in ext2")
		if bfound {
			testing.expect_value(t, len(tree.nodes[bid].data), bin_len)
			testing.expect(t, string(tree.nodes[bid].data) == string(bin_data), "binary payload exact byte match")
			testing.expect_value(t, tree.nodes[bid].mode & 0o777, u16(0o751))
			testing.expect_value(t, tree.nodes[bid].uid, u16(0))
			testing.expect_value(t, tree.nodes[bid].gid, u16(0))
		}

		// Empty dir & symlink preserved
		eid, efound := ext2.vfs_lookup_parts(&tree, []string{"app", "host_payload", "empty_sub"}, false)
		testing.expect(t, efound && tree.nodes[eid].kind == .Dir, "empty_sub preserved in ext2")

		sid, sfound := ext2.vfs_lookup_parts(&tree, []string{"app", "host_payload", "rel_sym"}, false)
		testing.expect(t, sfound && tree.nodes[sid].kind == .Symlink && tree.nodes[sid].target == "sub/deep/blob.bin", "symlink preserved in ext2")

		// /bin stayed a symlink and /usr/bin/mytool was created
		bin_id, bin_found := ext2.vfs_lookup_parts(&tree, []string{"bin"}, false)
		testing.expect(t, bin_found && tree.nodes[bin_id].kind == .Symlink, "/bin symlink preserved")
		tid, tfound := ext2.vfs_lookup_parts(&tree, []string{"usr", "bin", "mytool"}, false)
		testing.expect(t, tfound && tree.nodes[tid].kind == .File && (tree.nodes[tid].mode & 0o777) == 0o755, "/usr/bin/mytool created via /bin symlink")
	}

	// 5. Copy dir/. contents directly into existing host dir (must NOT create extra subdir)
	existing_host := join_dir_file(base, "existing_host")
	defer delete(existing_host)
	testing.expect(t, os.make_directory_all(existing_host) == nil, "mkdir existing_host")
	{
		opts, ok := parse_cp_args([]string{"stopped-box:/app/host_payload/.", existing_host})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse dir/. -> existing_host")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts), 0)

		got_bin := join_dir_file(existing_host, "sub/deep/blob.bin")
		defer delete(got_bin)
		got_bytes, rerr := os.read_entire_file(got_bin, context.allocator)
		defer delete(got_bytes)
		testing.expect(t, rerr == nil && len(got_bytes) == bin_len && string(got_bytes) == string(bin_data), "dir/. roundtrip binary match")
	}
}

@(test)
test_cp_stopped_container_stdio_tar_piping_and_errors :: proc(t: ^testing.T) {
	base := cp_test_make_dir(t, "stopped-tar-errors")
	defer delete(base)
	defer _ = os.remove_all(base)

	cdir := join_dir_file(base, "containers")
	defer delete(cdir)
	testing.expect(t, os.make_directory_all(cdir) == nil, "mkdir containers")

	img_src := join_dir_file(base, "src.img")
	defer delete(img_src)
	img_dst := join_dir_file(base, "dst.img")
	defer delete(img_dst)
	cp_test_create_base_ext2(t, img_src)
	cp_test_create_base_ext2(t, img_dst)

	p1, ok1 := save_container_record(cdir, Container_Record{
		id           = "111122223333",
		name         = "src-box",
		pid          = -1,
		status       = "exited",
		rootfs_path  = img_src,
		rootfs_owned = true,
	})
	defer delete(p1)
	testing.expect(t, ok1, "save src-box")

	p2, ok2 := save_container_record(cdir, Container_Record{
		id           = "444455556666",
		name         = "dst-box",
		pid          = -1,
		status       = "exited",
		rootfs_path  = img_dst,
		rootfs_owned = true,
	})
	defer delete(p2)
	testing.expect(t, ok2, "save dst-box")

	// Stream `src-box:/app -> -` to a tar file, then pipe `- -> dst-box:/tmp` with -a!
	tar_file := join_dir_file(base, "stream.tar")
	defer delete(tar_file)
	{
		ctar := strings.clone_to_cstring(tar_file)
		defer delete(ctar)
		wfd := posix.open(ctar, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, {.IRUSR, .IWUSR})
		testing.expect(t, wfd >= 0, "open tar output fd")
		defer posix.close(wfd)

		opts, ok := parse_cp_args([]string{"src-box:/app", "-"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse src->-")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts, posix.STDIN_FILENO, wfd, posix.STDERR_FILENO), 0)
	}

	{
		ctar := strings.clone_to_cstring(tar_file)
		defer delete(ctar)
		rfd := posix.open(ctar, {.CLOEXEC})
		testing.expect(t, rfd >= 0, "open tar input fd")
		defer posix.close(rfd)

		opts, ok := parse_cp_args([]string{"-a", "-", "dst-box:/tmp"})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, ok, "parse -a - -> dst")
		testing.expect_value(t, execute_cp_in_dir(cdir, opts, rfd, posix.STDOUT_FILENO, posix.STDERR_FILENO), 0)
	}

	// Verify dst-box now has /tmp/app/hello.txt with preserved uid=1000, gid=1000 (-a) and symlink!
	{
		tree, tok := ext2.read_ext2_file_to_vfs(img_dst, context.allocator)
		testing.expect(t, tok, "read dst-box ext2")
		defer ext2.vfs_destroy(&tree)

		nid, found := ext2.vfs_lookup_parts(&tree, []string{"tmp", "app", "hello.txt"}, false)
		testing.expect(t, found, "/tmp/app/hello.txt extracted via tar piping")
		if found {
			testing.expect_value(t, string(tree.nodes[nid].data), "hello from stopped container\n")
			testing.expect_value(t, tree.nodes[nid].uid, u16(1000))
			testing.expect_value(t, tree.nodes[nid].gid, u16(1000))
		}
		sid, sfound := ext2.vfs_lookup_parts(&tree, []string{"tmp", "app", "link_file"}, false)
		testing.expect(t, sfound && tree.nodes[sid].kind == .Symlink && tree.nodes[sid].target == "hello.txt", "symlink preserved across tar pipe")
	}

	// Error cases on stopped containers:
	// A. Overlay-only stopped container
	p_ov, _ := save_container_record(cdir, Container_Record{
		id           = "777788889999",
		name         = "overlay-box",
		pid          = -1,
		status       = "exited",
		rootfs_path  = img_src,
		use_overlay  = true,
	})
	defer delete(p_ov)
	{
		opts, _ := parse_cp_args([]string{"overlay-box:/etc/hosts", base})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, execute_cp_in_dir(cdir, opts) != 0, "overlay-only stopped container rejected")
	}

	// B. Missing rootfs file
	p_miss, _ := save_container_record(cdir, Container_Record{
		id           = "aaaa00001111",
		name         = "missing-rootfs-box",
		pid          = -1,
		status       = "exited",
		rootfs_path  = "/tmp/nonexistent-dokar-rootfs-99999.img",
		rootfs_owned = true,
	})
	defer delete(p_miss)
	{
		opts, _ := parse_cp_args([]string{"missing-rootfs-box:/etc/hosts", base})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, execute_cp_in_dir(cdir, opts) != 0, "missing rootfs file rejected")
	}

	// C. Read-only container: rejects write, allows read!
	p_ro, _ := save_container_record(cdir, Container_Record{
		id           = "bbbb00002222",
		name         = "ro-box",
		pid          = -1,
		status       = "exited",
		rootfs_path  = img_src,
		rootfs_owned = false,
		read_only    = true,
	})
	defer delete(p_ro)
	{
		ro_out := join_dir_file(base, "ro_hosts.txt")
		defer delete(ro_out)
		opts_r, _ := parse_cp_args([]string{"ro-box:/etc/hosts", ro_out})
		defer destroy_cp_cli_options(&opts_r)
		testing.expect_value(t, execute_cp_in_dir(cdir, opts_r), 0)

		opts_w, _ := parse_cp_args([]string{ro_out, "ro-box:/tmp/"})
		defer destroy_cp_cli_options(&opts_w)
		testing.expect(t, execute_cp_in_dir(cdir, opts_w) != 0, "write to read-only container rejected")
	}

	// D. Unknown container
	{
		opts, _ := parse_cp_args([]string{"no-such-box:/etc/hosts", base})
		defer destroy_cp_cli_options(&opts)
		testing.expect(t, execute_cp_in_dir(cdir, opts) != 0, "unknown container rejected")
	}
}

@(test)
test_cp_streaming_tar_parser_chunked_and_pax_long_paths :: proc(t: ^testing.T) {
	// Build a tar with a PAX >100-char path, symlink, empty dir, and multi-block file,
	// then feed it into Tar_Stream_Parser in adversarial 13-byte chunks!
	w: ext2.Tar_Writer
	ext2.tar_writer_init(&w, context.allocator)
	defer ext2.tar_writer_destroy(&w)

	long_dir := "very_long_directory_name_segment_one/very_long_directory_name_segment_two/very_long_directory_name_segment_three"
	long_file := fmt.aprintf("%s/payload_with_a_very_long_filename_exceeding_ustar_100_bytes.bin", long_dir)
	defer delete(long_file)

	payload := make([]u8, 4099)
	defer delete(payload)
	for i in 0 ..< len(payload) {
		payload[i] = u8((i * 37 + 9) & 0xFF)
	}

	ext2.tar_writer_add_dir(&w, long_dir, 0o750, 0, 0, 1700000100)
	ext2.tar_writer_begin_file(&w, long_file, u64(len(payload)), 0o640, 1000, 1000, 1700000101)
	ext2.tar_writer_write_file_chunk(&w, payload[:1000])
	ext2.tar_writer_write_file_chunk(&w, payload[1000:])
	ext2.tar_writer_end_file(&w, u64(len(payload)))
	ext2.tar_writer_add_symlink(&w, "my_link", long_file, 0, 0, 1700000102)

	tar_bytes := ext2.tar_writer_finish(&w)
	defer delete(tar_bytes)

	Capture :: struct {
		dirs:      int,
		files:     int,
		symlinks:  int,
		last_path: string,
		last_link: string,
		got_data:  [dynamic]u8,
	}
	cap := Capture{got_data = make([dynamic]u8, 0, len(payload))}
	defer {
		delete(cap.last_path)
		delete(cap.last_link)
		delete(cap.got_data)
	}

	p: ext2.Tar_Stream_Parser
	ext2.tar_stream_init(&p, ext2.Tar_Stream_Callbacks{
		ctx = &cap,
		on_dir = proc(ctx: rawptr, path: string, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool {
			c := (^Capture)(ctx)
			c.dirs += 1
			return true
		},
		on_symlink = proc(ctx: rawptr, path: string, target: string, uid: u16, gid: u16, mtime: u32) -> bool {
			c := (^Capture)(ctx)
			c.symlinks += 1
			delete(c.last_link)
			c.last_link = strings.clone(target)
			return true
		},
		on_file_begin = proc(ctx: rawptr, path: string, size: u64, mode: u16, uid: u16, gid: u16, mtime: u32) -> bool {
			c := (^Capture)(ctx)
			c.files += 1
			delete(c.last_path)
			c.last_path = strings.clone(path)
			return true
		},
		on_file_chunk = proc(ctx: rawptr, data: []u8) -> bool {
			c := (^Capture)(ctx)
			append(&c.got_data, ..data)
			return true
		},
	}, context.allocator)
	defer ext2.tar_stream_destroy(&p)

	for pos := 0; pos < len(tar_bytes); pos += 13 {
		end := min(pos + 13, len(tar_bytes))
		testing.expect(t, ext2.tar_stream_feed(&p, tar_bytes[pos:end]), "feed 13-byte chunk")
	}
	testing.expect(t, ext2.tar_stream_finish(&p), "finish tar stream")
	testing.expect_value(t, cap.dirs, 1)
	testing.expect_value(t, cap.files, 1)
	testing.expect_value(t, cap.symlinks, 1)
	testing.expect_value(t, cap.last_path, long_file)
	testing.expect_value(t, cap.last_link, long_file)
	testing.expect_value(t, len(cap.got_data), len(payload))
	testing.expect(t, string(cap.got_data[:]) == string(payload), "streamed binary payload exact match")
}

@(private = "file")
cp_test_feed_tar_to_extractor :: proc(ex: ^Cp_Host_Tar_Extractor, tar_bytes: []u8) -> bool {
	p: ext2.Tar_Stream_Parser
	ext2.tar_stream_init(&p, ext2.Tar_Stream_Callbacks{
		ctx           = ex,
		on_dir        = cp_host_ex_on_dir,
		on_symlink    = cp_host_ex_on_symlink,
		on_hardlink   = cp_host_ex_on_hardlink,
		on_file_begin = cp_host_ex_on_file_begin,
		on_file_chunk = cp_host_ex_on_file_chunk,
		on_file_end   = cp_host_ex_on_file_end,
	}, context.allocator)
	defer ext2.tar_stream_destroy(&p)
	if !ext2.tar_stream_feed(&p, tar_bytes) {
		return false
	}
	return ext2.tar_stream_finish(&p)
}

@(test)
test_cp_security_tar_extractor_confinement_and_apfs_case_collision :: proc(t: ^testing.T) {
	base := cp_test_make_dir(t, "sec-tar-confinement")
	defer delete(base)
	defer _ = os.remove_all(base)

	outside := join_dir_file(base, "outside")
	defer delete(outside)
	testing.expect(t, os.make_directory_all(outside) == nil, "mkdir outside")

	pwned := join_dir_file(outside, "pwned.txt")
	defer delete(pwned)

	// 1. Symlink + same-case child escape (`a -> outside`, `a/pwned.txt`)
	{
		dst := join_dir_file(base, "dst_same_case")
		defer delete(dst)
		testing.expect(t, os.make_directory_all(dst) == nil, "mkdir dst_same_case")

		w: ext2.Tar_Writer
		ext2.tar_writer_init(&w, context.allocator)
		defer ext2.tar_writer_destroy(&w)
		ext2.tar_writer_add_symlink(&w, "a", outside, 0, 0, 1700000000)
		ext2.tar_writer_add_file(&w, "a/pwned.txt", transmute([]u8)string("escape"), 0o644, 0, 0, 1700000000)
		tar_bytes := ext2.tar_writer_finish(&w)
		defer delete(tar_bytes)

		ex: Cp_Host_Tar_Extractor
		testing.expect(t, cp_host_extractor_init(&ex, dst, "", false, false, context.allocator), "init extractor")
		defer cp_host_extractor_destroy(&ex)
		ok := cp_test_feed_tar_to_extractor(&ex, tar_bytes)
		cp_host_extractor_finish(&ex)
		testing.expect(t, !ok, "symlink traversal must be rejected")
		testing.expect(t, !os.exists(pwned), "file must not be written outside root_fd")
	}

	// 2. macOS case-insensitive APFS case-collision escape (`a -> outside`, `A/pwned.txt`)
	{
		dst := join_dir_file(base, "dst_case_collision")
		defer delete(dst)
		testing.expect(t, os.make_directory_all(dst) == nil, "mkdir dst_case_collision")

		w: ext2.Tar_Writer
		ext2.tar_writer_init(&w, context.allocator)
		defer ext2.tar_writer_destroy(&w)
		ext2.tar_writer_add_symlink(&w, "a", outside, 0, 0, 1700000000)
		ext2.tar_writer_add_dir(&w, "A", 0o755, 0, 0, 1700000000)
		ext2.tar_writer_add_file(&w, "A/pwned.txt", transmute([]u8)string("apfs-escape"), 0o644, 0, 0, 1700000000)
		tar_bytes := ext2.tar_writer_finish(&w)
		defer delete(tar_bytes)

		ex: Cp_Host_Tar_Extractor
		testing.expect(t, cp_host_extractor_init(&ex, dst, "", false, false, context.allocator), "init extractor")
		defer cp_host_extractor_destroy(&ex)
		ok := cp_test_feed_tar_to_extractor(&ex, tar_bytes)
		cp_host_extractor_finish(&ex)
		// On case-insensitive APFS this fails with ELOOP; on case-sensitive FS `A` is a real dir inside dst.
		// Either way, `outside/pwned.txt` MUST NEVER be written!
		testing.expect(t, !os.exists(pwned), "APFS case-collision must never write outside root_fd")
		// On macOS default APFS (case-insensitive), verify it was actively rejected rather than creating a dir.
		a_upper := join_dir_file(dst, "A")
		defer delete(a_upper)
		c_upper := strings.clone_to_cstring(a_upper)
		defer delete(c_upper)
		st: posix.stat_t
		if posix.lstat(c_upper, &st) == .OK && posix.S_ISLNK(st.st_mode) {
			testing.expect(t, !ok, "case-insensitive APFS symlink collision must be rejected")
		}
	}

	// 3. Pre-existing host symlink inside destination must not be traversed
	{
		dst := join_dir_file(base, "dst_preexisting")
		defer delete(dst)
		testing.expect(t, os.make_directory_all(dst) == nil, "mkdir dst_preexisting")
		pre_link := join_dir_file(dst, "pre")
		defer delete(pre_link)
		c_pre := strings.clone_to_cstring(pre_link)
		defer delete(c_pre)
		c_out := strings.clone_to_cstring(outside)
		defer delete(c_out)
		testing.expect(t, posix.symlink(c_out, c_pre) == .OK, "create preexisting symlink")

		w: ext2.Tar_Writer
		ext2.tar_writer_init(&w, context.allocator)
		defer ext2.tar_writer_destroy(&w)
		ext2.tar_writer_add_file(&w, "pre/pwned.txt", transmute([]u8)string("pre-escape"), 0o644, 0, 0, 1700000000)
		tar_bytes := ext2.tar_writer_finish(&w)
		defer delete(tar_bytes)

		ex: Cp_Host_Tar_Extractor
		testing.expect(t, cp_host_extractor_init(&ex, dst, "", false, false, context.allocator), "init extractor")
		defer cp_host_extractor_destroy(&ex)
		ok := cp_test_feed_tar_to_extractor(&ex, tar_bytes)
		cp_host_extractor_finish(&ex)
		testing.expect(t, !ok, "preexisting symlink traversal must be rejected")
		testing.expect(t, !os.exists(pwned), "file must not escape via preexisting symlink")
	}

	// 4. Component & path parser rejects '/', '\x00', '.', '..', leading '/', and interior '.'
	{
		testing.expect(t, !cp_is_valid_component(""), "empty component rejected")
		testing.expect(t, !cp_is_valid_component("."), "dot rejected")
		testing.expect(t, !cp_is_valid_component(".."), "dotdot rejected")
		testing.expect(t, !cp_is_valid_component("a/b"), "slash in component rejected")
		testing.expect(t, !cp_is_valid_component("a\x00b"), "NUL in component rejected")
		testing.expect(t, cp_is_valid_component("normal_file.txt"), "normal component accepted")

		parts := make([dynamic]string, 0, 8)
		defer delete(parts)
		testing.expect(t, !cp_parse_tar_rel_components("../escape", &parts), "leading .. rejected")
		testing.expect(t, !cp_parse_tar_rel_components("a/../b", &parts), "interior .. rejected")
		testing.expect(t, !cp_parse_tar_rel_components("a/./b", &parts), "interior . rejected")
		testing.expect(t, !cp_parse_tar_rel_components("/etc/passwd", &parts), "absolute path rejected")
		testing.expect(t, !cp_parse_tar_rel_components("a/b\x00c", &parts), "NUL in tar path rejected")
		testing.expect(t, cp_parse_tar_rel_components("./sub/file.txt", &parts) && len(parts) == 2, "leading ./ accepted")
		testing.expect(t, cp_parse_tar_rel_components(".", &parts) && len(parts) == 0, "root dot accepted")
		testing.expect(t, cp_parse_tar_rel_components("./", &parts) && len(parts) == 0, "root ./ accepted")
	}
}

@(test)
test_cp_security_hardlink_single_rebase_mode_strip_and_argv :: proc(t: ^testing.T) {
	base := cp_test_make_dir(t, "sec-hl-mode-argv")
	defer delete(base)
	defer _ = os.remove_all(base)

	outside_file := join_dir_file(base, "secret.txt")
	defer delete(outside_file)
	cp_test_write_file(t, outside_file, transmute([]u8)string("secret"), 0o600)

	dst := join_dir_file(base, "dst")
	defer delete(dst)
	testing.expect(t, os.make_directory_all(dst) == nil, "mkdir dst")

	// 1. Hardlink to symlink and traversal hardlink rejected; valid regular-file hardlink succeeds; SUID/SGID/sticky stripped
	{
		ex: Cp_Host_Tar_Extractor
		testing.expect(t, cp_host_extractor_init(&ex, dst, "", false, false, context.allocator), "init extractor")
		defer cp_host_extractor_destroy(&ex)

		testing.expect(t, cp_host_ex_on_symlink(&ex, "sym_secret", outside_file, 0, 0, 1700000000), "create symlink")
		testing.expect(t, !cp_host_ex_on_hardlink(&ex, "steal_sym", "sym_secret"), "hardlink to symlink must be rejected")
		testing.expect(t, !cp_host_ex_on_hardlink(&ex, "steal_rel", "../secret.txt"), "hardlink traversal must be rejected")

		// Extract SUID+SGID+sticky file & dir, plus valid hardlink
		testing.expect(t, cp_host_ex_on_dir(&ex, "suid_dir", 0o3755, 0, 0, 1700000000), "create dir with special bits")
		testing.expect(t, cp_host_ex_on_file_begin(&ex, "suid_dir/tool", 4, 0o6755, 0, 0, 1700000000), "begin suid file")
		testing.expect(t, cp_host_ex_on_file_chunk(&ex, transmute([]u8)string("data")), "write file chunk")
		testing.expect(t, cp_host_ex_on_file_end(&ex), "end file")
		testing.expect(t, cp_host_ex_on_hardlink(&ex, "suid_dir/tool_hl", "suid_dir/tool"), "valid hardlink succeeds")
		cp_host_extractor_finish(&ex)

		dir_path := join_dir_file(dst, "suid_dir")
		defer delete(dir_path)
		c_dir := strings.clone_to_cstring(dir_path)
		defer delete(c_dir)
		dst_st: posix.stat_t
		testing.expect(t, posix.lstat(c_dir, &dst_st) == .OK, "lstat suid_dir")
		testing.expect_value(t, u16(transmute(u16)dst_st.st_mode) & 0o7777, u16(0o0755))

		f1 := join_dir_file(dst, "suid_dir/tool")
		defer delete(f1)
		f2 := join_dir_file(dst, "suid_dir/tool_hl")
		defer delete(f2)
		cf1 := strings.clone_to_cstring(f1)
		defer delete(cf1)
		cf2 := strings.clone_to_cstring(f2)
		defer delete(cf2)
		st1, st2: posix.stat_t
		testing.expect(t, posix.lstat(cf1, &st1) == .OK && posix.lstat(cf2, &st2) == .OK, "lstat hardlinked files")
		testing.expect_value(t, u16(transmute(u16)st1.st_mode) & 0o7777, u16(0o0755))
		testing.expect_value(t, st1.st_ino, st2.st_ino)
	}

	// 2. single_rebase forbids cp_host_ex_on_dir and cp_host_ex_on_hardlink
	{
		ex: Cp_Host_Tar_Extractor
		testing.expect(t, cp_host_extractor_init(&ex, dst, "only_file.txt", false, false, context.allocator), "init single_rebase extractor")
		defer cp_host_extractor_destroy(&ex)
		testing.expect(t, !cp_host_ex_on_dir(&ex, "injected_dir", 0o755, 0, 0, 1700000000), "dir forbidden under single_rebase")
		testing.expect(t, !cp_host_ex_on_hardlink(&ex, "only_file.txt", "suid_dir/tool"), "hardlink forbidden under single_rebase")
	}

	// 3. M-6: cp_build_running_from_argv always uses `--` option terminators
	{
		argv_buf: [6]string
		p1, ok1 := plan_cp_operation("/app/-weird-dir/.", "/tmp/dst", .Dir, .Dir, .Dir, false)
		defer destroy_cp_plan(&p1)
		testing.expect(t, ok1, "plan dir")
		argv1, _ := cp_build_running_from_argv(p1, false, &argv_buf)
		testing.expect(t, strings.contains(argv1[2], `cd -- "$1"`), "cd uses -- terminator")

		p2, ok2 := plan_cp_operation("/app/--checkpoint-action=exec=sh", "/tmp/dst", .File, .Dir, .Dir, false)
		defer destroy_cp_plan(&p2)
		testing.expect(t, ok2, "plan dash file")
		argv2, _ := cp_build_running_from_argv(p2, false, &argv_buf)
		testing.expect(t, strings.contains(argv2[2], `tar -cf - -C "$1" -- "$2"`), "tar uses -- terminator")

		p3, ok3 := plan_cp_operation("/app/-link", "-", .Symlink_File, .Stdio, .Dir, true)
		defer destroy_cp_plan(&p3)
		testing.expect(t, ok3, "plan -L dash symlink to stdout")
		argv3, _ := cp_build_running_from_argv(p3, true, &argv_buf)
		testing.expect(t, strings.contains(argv3[2], `tar -chf - -C "$1" -- "$2"`), "tar -chf uses -- terminator")
	}
}

@(test)
test_cp_security_stopped_vfs_extraction_confinement_and_mode_strip :: proc(t: ^testing.T) {
	base := cp_test_make_dir(t, "sec-vfs-extract")
	defer delete(base)
	defer _ = os.remove_all(base)

	outside := join_dir_file(base, "outside")
	defer delete(outside)
	testing.expect(t, os.make_directory_all(outside) == nil, "mkdir outside")
	pwned := join_dir_file(outside, "pwned.txt")
	defer delete(pwned)

	dst := join_dir_file(base, "dst")
	defer delete(dst)
	testing.expect(t, os.make_directory_all(dst) == nil, "mkdir dst")

	cdst := strings.clone_to_cstring(dst)
	defer delete(cdst)
	root_fd := posix.open(cdst, {.DIRECTORY, .CLOEXEC})
	testing.expect(t, root_fd >= 0, "open root_fd")
	defer posix.close(root_fd)

	// 1. Directly crafted VFS with malicious child names ('/', '..') and APFS case-collision symlink+dir
	tree: ext2.VFS_Tree
	ext2.vfs_init(&tree, context.allocator)
	defer ext2.vfs_destroy(&tree)

	ext2.vfs_set_file(&tree, []string{"suid.bin"}, transmute([]u8)string("bin"), 0o6755, 0, 0, 1700000000)
	ext2.vfs_set_dir(&tree, []string{"sticky_dir"}, 0o1777, 0, 0, 1700000000)
	ext2.vfs_set_symlink(&tree, []string{"a"}, outside, 0, 0, 1700000000)
	ext2.vfs_set_file(&tree, []string{"A", "pwned.txt"}, transmute([]u8)string("vfs-escape"), 0o644, 0, 0, 1700000000)

	emitted := make(map[u32]string, 8)
	defer {
		for _, v in emitted do delete(v)
		delete(emitted)
	}
	deferred := make([dynamic]Cp_Deferred_Host_Dir, 0, 8)
	defer {
		for d in deferred do delete(d.path)
		delete(deferred)
	}

	// Extract SUID file & sticky dir -> special bits must be stripped
	suid_id, sok := ext2.vfs_lookup_parts(&tree, []string{"suid.bin"}, false)
	testing.expect(t, sok, "lookup suid.bin")
	testing.expect(t, cp_vfs_extract_node_recursive_to_host(&tree, suid_id, root_fd, root_fd, "suid.bin", "suid.bin", false, &emitted, &deferred, context.allocator), "extract suid.bin")

	sdir_id, sdok := ext2.vfs_lookup_parts(&tree, []string{"sticky_dir"}, false)
	testing.expect(t, sdok, "lookup sticky_dir")
	testing.expect(t, cp_vfs_extract_node_recursive_to_host(&tree, sdir_id, root_fd, root_fd, "sticky_dir", "sticky_dir", false, &emitted, &deferred, context.allocator), "extract sticky_dir")
	cp_apply_deferred_host_dirs(root_fd, deferred[:], false, context.allocator)

	st: posix.stat_t
	testing.expect(t, posix.fstatat(root_fd, "suid.bin", &st, {.SYMLINK_NOFOLLOW}) == .OK, "stat suid.bin")
	testing.expect_value(t, u16(transmute(u16)st.st_mode) & 0o7777, u16(0o0755))
	testing.expect(t, posix.fstatat(root_fd, "sticky_dir", &st, {.SYMLINK_NOFOLLOW}) == .OK, "stat sticky_dir")
	testing.expect_value(t, u16(transmute(u16)st.st_mode) & 0o7777, u16(0o0777))

	// Reject invalid component names containing '/', '..', '\x00'
	testing.expect(t, !cp_vfs_extract_node_recursive_to_host(&tree, suid_id, root_fd, root_fd, "../escape", "../escape", false, &emitted, &deferred, context.allocator), "reject .. component")
	testing.expect(t, !cp_vfs_extract_node_recursive_to_host(&tree, suid_id, root_fd, root_fd, "bad/name", "bad/name", false, &emitted, &deferred, context.allocator), "reject / component")
	testing.expect(t, !cp_vfs_extract_node_recursive_to_host(&tree, suid_id, root_fd, root_fd, "bad\x00name", "bad\x00name", false, &emitted, &deferred, context.allocator), "reject NUL component")

	// APFS case-collision: extract symlink `a -> outside`, then dir `A` -> must never write outside
	a_id, aok := ext2.vfs_lookup_parts(&tree, []string{"a"}, false)
	A_id, Aok := ext2.vfs_lookup_parts(&tree, []string{"A"}, false)
	testing.expect(t, aok && Aok, "lookup a and A")
	testing.expect(t, cp_vfs_extract_node_recursive_to_host(&tree, a_id, root_fd, root_fd, "a", "a", false, &emitted, &deferred, context.allocator), "extract symlink a")
	_ = cp_vfs_extract_node_recursive_to_host(&tree, A_id, root_fd, root_fd, "A", "A", false, &emitted, &deferred, context.allocator)
	testing.expect(t, !os.exists(pwned), "VFS APFS case-collision must never write outside root_fd")
}
