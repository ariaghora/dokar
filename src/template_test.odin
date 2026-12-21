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

// =============================================================================
// 1. Go-Template Engine Unit Tests
// =============================================================================

@(test)
test_template_engine_expressions_pipelines_control_flow_and_helpers :: proc(t: ^testing.T) {
	sample_json := `{
		"Id": "abc123def456",
		"Name": "web-server",
		"Count": 3,
		"Negative": -5,
		"Active": true,
		"Empty": "",
		"NullVal": null,
		"Image": "alpine:3.21",
		"Tags": ["prod", "edge", "arm64"],
		"EmptyArr": [],
		"Meta": {"env": "production", "region": "us-west"},
		"Mounts": [
			{"Source": "/host/a", "Destination": "/app"},
			{"Source": "/host/b", "Destination": "/data"}
		],
		"State": {"Running": true, "ExitCode": 0, "Status": "running"}
	}`
	data, jerr := json.parse(transmute([]u8)sample_json, parse_integers = true)
	testing.expectf(t, jerr == .None, "parse sample_json: %v", jerr)
	if jerr != .None do return
	defer json.destroy_value(data)

	run_tpl :: proc(t: ^testing.T, fmt_s: string, data: json.Value, expected: string, label: string) {
		tmpl, perr, pok := template_parse(fmt_s)
		testing.expectf(t, pok, "%s parse failed: %s", label, perr)
		if !pok {
			delete(perr)
			return
		}
		defer template_destroy(&tmpl)

		out, eerr, eok := template_exec(&tmpl, data)
		testing.expectf(t, eok, "%s exec failed: %s", label, eerr)
		if !eok {
			delete(eerr)
			return
		}
		defer delete(out)
		testing.expect_value(t, out, expected)
	}

	// Dot paths & literals
	run_tpl(t, `{{.Id}} {{.State.Running}} {{.State.ExitCode}} {{.Negative}}`, data, "abc123def456 true 0 -5", "dot paths + int/bool")
	run_tpl(t, `{{.Name}}\t{{.Image}}\n`, data, "web-server\talpine:3.21\n", "unescape \\t and \\n in text")

	// Helpers: json, join, lower, upper, title, split, println, index
	run_tpl(t, `{{json .State}}`, data, `{"ExitCode":0,"Running":true,"Status":"running"}`, "json helper on object")
	run_tpl(t, `{{json .Tags}}`, data, `["prod","edge","arm64"]`, "json helper on array")
	run_tpl(t, `{{json .NullVal}}`, data, `null`, "json helper on null")
	run_tpl(t, `{{join .Tags ","}}`, data, "prod,edge,arm64", "join helper")
	run_tpl(t, `{{join .Tags "\n"}}`, data, "prod\nedge\narm64", "join with \\n string literal")
	run_tpl(t, `{{upper .Name}}`, data, "WEB-SERVER", "upper helper")
	run_tpl(t, `{{lower "HeLLo"}}`, data, "hello", "lower helper")
	run_tpl(t, `{{title "hello world-box"}}`, data, "Hello World-Box", "title helper")
	run_tpl(t, `{{index (split .Image ":") 0}}`, data, "alpine", "split + parens + index 0")
	run_tpl(t, `{{index (split .Image ":") 1}}`, data, "3.21", "split + parens + index 1")
	run_tpl(t, `{{index .Meta "region"}}`, data, "us-west", "index object key")
	run_tpl(t, `{{(index .Mounts 1).Destination}}`, data, "/data", "chained field after parens")
	run_tpl(t, `{{println .Name .Count}}`, data, "web-server 3\n", "println helper")
	run_tpl(t, `{{printf "%s=%d" .Name .Count}}`, data, "web-server=3", "printf helper")
	run_tpl(t, `{{truncate .Id 6}}`, data, "abc123", "truncate helper")

	// Pipelines
	run_tpl(t, `{{.Name | upper}}`, data, "WEB-SERVER", "single pipe")
	run_tpl(t, `{{.Name | upper | lower | title}}`, data, "Web-Server", "multi-stage pipe")
	run_tpl(t, `{{.Tags | json}}`, data, `["prod","edge","arm64"]`, "pipe into json")

	// Whitespace trimming {{- and -}}
	run_tpl(t, `  {{- .Name -}}  :  {{- .Count -}}  `, data, "web-server:3", "whitespace trim")
	run_tpl(t, `a {{- /* comment ignored */ -}} b`, data, "ab", "comment with trim")
	run_tpl(t, `{{-1}}`, data, "-1", "negative literal without space is not trim-left")

	// Control flow: if / else if / else / end
	run_tpl(t, `{{if .State.Running}}UP{{else}}DOWN{{end}}`, data, "UP", "if true branch")
	run_tpl(t, `{{if .Empty}}yes{{else}}no{{end}}`, data, "no", "if false branch")
	run_tpl(t, `{{if eq .State.Status "exited"}}dead{{else if eq .State.Status "running"}}alive{{else}}other{{end}}`, data, "alive", "else if branch")
	run_tpl(t, `{{if and .Active (gt .Count 2)}}ok{{end}}`, data, "ok", "and + gt")
	run_tpl(t, `{{if not .Empty}}nonempty{{end}}`, data, "nonempty", "not helper")

	// Control flow: range & with
	run_tpl(t, `{{range .Tags}}{{.}};{{end}}`, data, "prod;edge;arm64;", "range array")
	run_tpl(t, `{{range $i, $v := .Tags}}{{$i}}={{$v}} {{end}}`, data, "0=prod 1=edge 2=arm64 ", "range index,val vars")
	run_tpl(t, `{{range $k, $v := .Meta}}{{$k}}:{{$v}},{{end}}`, data, "env:production,region:us-west,", "range object sorted keys")
	run_tpl(t, `{{range .EmptyArr}}x{{else}}none{{end}}`, data, "none", "range empty else")
	run_tpl(t, `{{range .Tags}}{{$.Name}}/{{.}} {{end}}`, data, "web-server/prod web-server/edge web-server/arm64 ", "root $ inside range")
	run_tpl(t, `{{with .State}}{{.Status}}{{end}}`, data, "running", "with block")

	// Raw JSON shorthand
	run_tpl(t, `json`, data, marshal_compact_json(data, context.temp_allocator), "raw json shorthand")
	free_all(context.temp_allocator)

	// Parse errors
	bad_parse := [?]string{
		`{{.Id`,
		`{{}}`,
		`{{end}}`,
		`{{else}}`,
		`{{if .Active}}yes`,
		`{{range .Tags}}{{.}}`,
		`{{join .Tags "unterminated}}`,
		`{{(split .Image ":"}}`,
		`table   `,
	}
	for bp in bad_parse {
		tmpl, perr, pok := template_parse(bp)
		testing.expectf(t, !pok, "expected parse error for %q", bp)
		if pok {
			template_destroy(&tmpl)
		} else {
			testing.expect(t, len(perr) > 0, "parse error message non-empty")
			delete(perr)
		}
	}

	// Evaluation / validation errors
	bad_eval := [?]string{
		`{{.NoSuchField}}`,
		`{{.State.NoSuchNested}}`,
		`{{.Name.SubField}}`,
		`{{noSuchFunc .Name}}`,
		`{{upper}}`,
		`{{split .Image}}`,
		`{{index .Tags 99}}`,
		`{{index .Name 0}}`,
		`{{.Name | .Id}}`,
	}
	for be in bad_eval {
		tmpl, perr, pok := template_parse(be)
		if !pok {
			delete(perr)
			continue
		}
		defer template_destroy(&tmpl)
		out, eerr, eok := template_exec(&tmpl, data)
		testing.expectf(t, !eok, "expected eval error for %q (got %q)", be, out)
		if eok {
			delete(out)
		} else {
			testing.expect(t, len(eerr) > 0, "eval error message non-empty")
			delete(eerr)
		}
	}
}

// =============================================================================
// 2. Glob & Regex Matcher Unit Tests
// =============================================================================

@(test)
test_glob_and_regex_matchers :: proc(t: ^testing.T) {
	// Glob
	testing.expect(t, glob_match("alpine:3.*", "alpine:3.21"), "glob alpine:3.*")
	testing.expect(t, !glob_match("alpine:3.*", "alpine:latest"), "glob alpine:3.* mismatch")
	testing.expect(t, glob_match("demo/*", "demo/svc"), "glob demo/*")
	testing.expect(t, glob_match("*svc*", "127.0.0.1:5000/demo/svc:v1"), "glob *svc*")
	testing.expect(t, glob_match("v?", "v1"), "glob v?")
	testing.expect(t, !glob_match("v?", "v10"), "glob v? mismatch")
	testing.expect(t, glob_match("app-[0-9]", "app-7"), "glob char range")
	testing.expect(t, !glob_match("app-[0-9]", "app-a"), "glob char range mismatch")

	// Regex
	m1, ok1 := regex_search("web", "my-web-01")
	testing.expect(t, ok1 && m1, "regex substring")
	m2, ok2 := regex_search("^web-[0-9]+$", "web-42")
	testing.expect(t, ok2 && m2, "regex anchored digits")
	m3, ok3 := regex_search("^web-[0-9]+$", "my-web-42")
	testing.expect(t, ok3 && !m3, "regex anchor rejects prefix")
	m4, ok4 := regex_search("^(api|web)$", "api")
	testing.expect(t, ok4 && m4, "regex alternation")
	m5, ok5 := regex_search("^(api|web)$", "worker")
	testing.expect(t, ok5 && !m5, "regex alternation mismatch")
	m6, ok6 := regex_search(`^/web-\d{2}$`, "/web-09")
	testing.expect(t, ok6 && m6, "regex \\d{2}")

	// Invalid regexes
	_, bad1 := regex_search("[unclosed", "abc")
	testing.expect(t, !bad1, "invalid regex [unclosed")
	_, bad2 := regex_search("(unclosed", "abc")
	testing.expect(t, !bad2, "invalid regex (unclosed")
	_, bad3 := regex_search("*leading", "abc")
	testing.expect(t, !bad3, "invalid regex *leading")
}

// =============================================================================
// 3. dokar ps --format & -f/--filter Unit Tests
// =============================================================================

@(test)
test_ps_cli_args_format_and_filters :: proc(t: ^testing.T) {
	// Parse valid ps args with repeatable -f / --filter and --format
	opts, ok := parse_ps_args([]string{
		"-f", "status=running",
		"--filter=status=exited",
		"-f", "name=^web",
		"--format", `table {{.ID}}\t{{.Image}}\t{{.Status}}`,
	})
	defer destroy_ps_cli_options(&opts)
	testing.expect(t, ok, "parse ps args with repeatable filters and --format")
	testing.expect_value(t, len(opts.filters), 3)
	testing.expect(t, ps_should_include_all(opts), "status=exited implies include_all even without -a")

	opts_ex, ok_ex := parse_ps_args([]string{"-f", "exited=137"})
	defer destroy_ps_cli_options(&opts_ex)
	testing.expect(t, ok_ex, "parse ps -f exited=137")
	testing.expect(t, ps_should_include_all(opts_ex), "exited=<code> implies include_all even without -a")

	opts_run, ok_run := parse_ps_args([]string{"-f", "status=running"})
	defer destroy_ps_cli_options(&opts_run)
	testing.expect(t, ok_run, "parse ps -f status=running")
	testing.expect(t, !ps_should_include_all(opts_run), "status=running alone does not force include_all")

	// Reject invalid ps args
	bad_ps := [?][]string{
		{"--format"},
		{"-f"},
		{"-f", "noequals"},
		{"-f", "status=paused"},
		{"-f", "exited=notanint"},
		{"-f", "name=[bad"},
		{"-f", "unknown=val"},
	}
	for bargs in bad_ps {
		bo, bok := parse_ps_args(bargs)
		defer destroy_ps_cli_options(&bo)
		testing.expectf(t, !bok, "expected parse_ps_args failure for %v", bargs)
	}

	now_unix := i64(1700000100)
	mounts_web := []vmm.Bind_Mount{
		{kind = .Volume, volume_name = "pgdata", host_path = "/var/dokar/volumes/pgdata/_data", guest_path = "/var/lib/pg"},
		{kind = .Bind, host_path = "/tmp/site", guest_path = "/srv/www", read_only = true},
	}
	recs := []Container_Record{
		{
			id           = "1111aaaa0001",
			name         = "web-1",
			pid          = i32(posix.getpid()),
			image        = "alpine:3.21",
			command      = "/bin/httpd -f -p 8080 --verbose",
			created_unix = now_unix - 120,
			ports        = []string{"127.0.0.1:8080->8080/tcp"},
			mounts       = mounts_web,
			network_mode = "user",
			status       = "running",
		},
		{
			id            = "2222bbbb0002",
			name          = "api-job",
			pid           = 0,
			image         = "docker.io/library/alpine:3.20",
			command       = "sh -c exit 7",
			created_unix  = now_unix - 300,
			finished_unix = now_unix - 10,
			network_mode  = "none",
			status        = "exited",
			exit_code     = 7,
		},
		{
			id            = "3333cccc0003",
			name          = "worker-0",
			pid           = 0,
			image         = "busybox:1.37",
			command       = "echo ok",
			created_unix  = now_unix - 600,
			finished_unix = now_unix - 50,
			network_mode  = "user",
			status        = "exited",
			exit_code     = 0,
		},
	}

	// Verify all 14 ps fields via Go template
	all_fields_fmt := `{{.ID}}|{{.Image}}|{{.Command}}|{{.CreatedAt}}|{{.RunningFor}}|{{.Status}}|{{.State}}|{{.Ports}}|{{.Names}}|{{.Networks}}|{{.Mounts}}|{{.Size}}|{{.Labels}}|{{.LocalVolumes}}`
	f_opts, fok := parse_ps_args([]string{"-f", "id=1111", "--format", all_fields_fmt})
	defer destroy_ps_cli_options(&f_opts)
	testing.expect(t, fok, "parse ps all-fields format")
	out_all, err_all, ok_all := format_ps_output_checked(recs, f_opts, now_unix)
	testing.expectf(t, ok_all, "format ps all fields failed: %s", err_all)
	defer delete(out_all)
	defer delete(err_all)
	testing.expect(t, strings.contains(out_all, "1111aaaa0001|alpine:3.21|"), "ps .ID and .Image")
	testing.expect(t, strings.contains(out_all, "|running|127.0.0.1:8080->8080/tcp|web-1|user|pgdata,/tmp/site|0B||1\n"), "ps .State/.Ports/.Names/.Networks/.Mounts/.Size/.Labels/.LocalVolumes")

	// --format json: compact JSON, one object per line
	j_opts, jok := parse_ps_args([]string{"--format=json"})
	defer destroy_ps_cli_options(&j_opts)
	testing.expect(t, jok, "parse ps --format=json")
	out_json, err_json, ok_json := format_ps_output_checked(recs, j_opts, now_unix)
	testing.expectf(t, ok_json, "ps --format=json failed: %s", err_json)
	defer delete(out_json)
	defer delete(err_json)
	jlines := strings.split(strings.trim_space(out_json), "\n")
	defer delete(jlines)
	testing.expect_value(t, len(jlines), 3)
	for jl in jlines {
		pv, jerr := json.parse(transmute([]u8)jl)
		testing.expectf(t, jerr == .None, "each ps json line must be valid JSON: %v (%s)", jerr, jl)
		if jerr == .None {
			json.destroy_value(pv)
		}
	}

	// --format 'table ...' with rows AND with 0 matching rows (still prints aligned uppercase headers!)
	t_opts, tok := parse_ps_args([]string{"--format", `table {{.ID}}\t{{.Image}}\t{{.Status}}\t{{.LocalVolumes}}`})
	defer destroy_ps_cli_options(&t_opts)
	testing.expect(t, tok, "parse ps table format")
	out_tbl, err_tbl, ok_tbl := format_ps_output_checked(recs, t_opts, now_unix)
	testing.expectf(t, ok_tbl, "ps table failed: %s", err_tbl)
	defer delete(out_tbl)
	defer delete(err_tbl)
	tlines := strings.split(strings.trim_space(out_tbl), "\n")
	defer delete(tlines)
	testing.expect_value(t, len(tlines), 4) // 1 header + 3 rows
	testing.expect(t, strings.has_prefix(tlines[0], "CONTAINER ID   "), "table header starts with CONTAINER ID")
	testing.expect(t, strings.contains(tlines[0], "IMAGE") && strings.contains(tlines[0], "STATUS") && strings.contains(tlines[0], "LOCAL VOLUMES"), "table uppercase headers")

	t0_opts, t0ok := parse_ps_args([]string{"-f", "name=^no-match$", "--format", `table {{.ID}}\t{{.Image}}\t{{.Status}}`})
	defer destroy_ps_cli_options(&t0_opts)
	testing.expect(t, t0ok, "parse ps 0-row table format")
	out_t0, err_t0, ok_t0 := format_ps_output_checked(recs, t0_opts, now_unix)
	testing.expectf(t, ok_t0, "ps 0-row table failed: %s", err_t0)
	defer delete(out_t0)
	defer delete(err_t0)
	testing.expect_value(t, out_t0, "CONTAINER ID   IMAGE   STATUS\n")

	// Invalid field fails even with 0 rows!
	badf_opts, badf_ok := parse_ps_args([]string{"--format", `{{.BogusField}}`})
	defer destroy_ps_cli_options(&badf_opts)
	testing.expect(t, badf_ok, "parse ps bad field format")
	out_bf, err_bf, ok_bf := format_ps_output_checked(nil, badf_opts, now_unix)
	testing.expect(t, !ok_bf, "invalid ps field must fail even with 0 rows")
	delete(out_bf)
	delete(err_bf)

	// Filter semantics: OR within same key, AND across keys
	check_ps_filter :: proc(t: ^testing.T, recs: []Container_Record, args: []string, now_unix: i64, expected: string, label: string) {
		full_args := make([dynamic]string, 0, len(args) + 2)
		defer delete(full_args)
		for a in args do append(&full_args, a)
		append(&full_args, "--format")
		append(&full_args, "{{.Names}}")
		po, pok := parse_ps_args(full_args[:])
		defer destroy_ps_cli_options(&po)
		testing.expectf(t, pok, "%s parse failed: %s", label, po.err_msg)
		if !pok do return
		out, emsg, fok := format_ps_output_checked(recs, po, now_unix)
		defer delete(out)
		defer delete(emsg)
		testing.expectf(t, fok, "%s format failed: %s", label, emsg)
		testing.expect_value(t, out, expected)
	}

	check_ps_filter(t, recs, []string{"-f", "ancestor=alpine"}, now_unix, "web-1\napi-job\n", "ancestor=alpine matches any tag")
	check_ps_filter(t, recs, []string{"-f", "ancestor=alpine:3.21"}, now_unix, "web-1\n", "ancestor=alpine:3.21 exact tag")
	check_ps_filter(t, recs, []string{"-f", "exited=0"}, now_unix, "worker-0\n", "exited=0 excludes running container")
	check_ps_filter(t, recs, []string{"-f", "exited=0", "-f", "exited=7"}, now_unix, "api-job\nworker-0\n", "same-key OR on exited=")
	check_ps_filter(t, recs, []string{"-f", "ancestor=alpine", "-f", "network=user"}, now_unix, "web-1\n", "cross-key AND ancestor + network")
	check_ps_filter(t, recs, []string{"-f", "volume=pgdata"}, now_unix, "web-1\n", "volume= named volume")
	check_ps_filter(t, recs, []string{"-f", "volume=/srv/www"}, now_unix, "web-1\n", "volume= guest destination")
	check_ps_filter(t, recs, []string{"-f", "name=^/web-[0-9]+$"}, now_unix, "web-1\n", "name= leading-slash regex")
	check_ps_filter(t, recs, []string{"-f", "name=web", "-f", "name=worker"}, now_unix, "web-1\nworker-0\n", "same-key OR on name=")

	// End-to-end list_ps_containers with temp dir: -f status=exited / -f exited=7 include exited WITHOUT -a!
	tmp_dir := fmt.aprintf("/tmp/dokar_ps_filter_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	for r in recs {
		p, sok := save_container_record(tmp_dir, r)
		delete(p)
		testing.expect(t, sok, "save container record for list_ps_containers")
	}

	opts_default, _ := parse_ps_args([]string{})
	defer destroy_ps_cli_options(&opts_default)
	live_only := list_ps_containers(tmp_dir, opts_default)
	defer destroy_container_records(live_only)
	testing.expect_value(t, len(live_only), 1)

	opts_exited_st, _ := parse_ps_args([]string{"-f", "status=exited"})
	defer destroy_ps_cli_options(&opts_exited_st)
	exited_st := list_ps_containers(tmp_dir, opts_exited_st)
	defer destroy_container_records(exited_st)
	testing.expect_value(t, len(exited_st), 2)

	opts_exited_code, _ := parse_ps_args([]string{"-f", "exited=7"})
	defer destroy_ps_cli_options(&opts_exited_code)
	exited_7 := list_ps_containers(tmp_dir, opts_exited_code)
	defer destroy_container_records(exited_7)
	testing.expect_value(t, len(exited_7), 1)
	if len(exited_7) == 1 {
		testing.expect_value(t, exited_7[0].name, "api-job")
	}
}

// =============================================================================
// 4. dokar inspect -f/--format & NetworkSettings Unit Tests
// =============================================================================

@(test)
test_inspect_format_and_network_settings :: proc(t: ^testing.T) {
	// CLI parsing for -f / --format on inspect
	io1, iok1 := parse_inspect_args([]string{"-f", "{{.State.Running}}", "web"})
	defer destroy_inspect_cli_options(&io1)
	testing.expect(t, iok1 && io1.format == "{{.State.Running}}" && len(io1.targets) == 1, "parse inspect -f")

	io2, iok2 := parse_inspect_args([]string{"--format=json", "c1", "c2"})
	defer destroy_inspect_cli_options(&io2)
	testing.expect(t, iok2 && io2.format == "json" && len(io2.targets) == 2, "parse inspect --format=json")

	io_bad, iok_bad := parse_inspect_args([]string{"-f"})
	defer destroy_inspect_cli_options(&io_bad)
	testing.expect(t, !iok_bad, "inspect -f without value fails")

	// Set up temp env with running container, exited container, --network=none container, and volume
	base_dir := fmt.aprintf("/tmp/dokar_inspect_fmt_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		os.remove_all(base_dir)
		delete(base_dir)
	}
	env := Env_Paths{dokar_home = base_dir}
	cdir := resolve_containers_dir(env)
	defer delete(cdir)
	vdir := resolve_volumes_dir(env)
	defer delete(vdir)

	now_unix := time.to_unix_seconds(time.now())
	rec_run := Container_Record{
		id           = "aaaa00001111",
		name         = "live-net",
		pid          = i32(posix.getpid()),
		image        = "alpine:3.21",
		command      = "/bin/sh -c sleep 30",
		argv         = []string{"/bin/sh", "-c", "sleep 30"},
		env          = []string{"APP=demo", "PORT=8080"},
		created_unix = now_unix - 15,
		mem_mib      = 128,
		vcpus        = 2,
		network_mode = "user",
		status       = "running",
	}
	p1, s1 := save_container_record(cdir, rec_run)
	delete(p1)
	testing.expect(t, s1, "save live-net")

	rec_none := Container_Record{
		id           = "bbbb00002222",
		name         = "isolated-net",
		pid          = i32(posix.getpid()),
		image        = "alpine:3.21",
		command      = "true",
		created_unix = now_unix - 10,
		mem_mib      = 128,
		vcpus        = 1,
		network_mode = "none",
		status       = "running",
	}
	p2, s2 := save_container_record(cdir, rec_none)
	delete(p2)
	testing.expect(t, s2, "save isolated-net")

	rec_exited := Container_Record{
		id            = "cccc00003333",
		name          = "done-net",
		pid           = 0,
		image         = "busybox:1.37",
		command       = "exit 42",
		created_unix  = now_unix - 60,
		finished_unix = now_unix - 2,
		mem_mib       = 128,
		vcpus         = 1,
		network_mode  = "user",
		status        = "exited",
		exit_code     = 42,
	}
	p3, s3 := save_container_record(cdir, rec_exited)
	delete(p3)
	testing.expect(t, s3, "save done-net")

	vmp, verr, vok := ensure_named_volume(vdir, "appdata")
	defer delete(vmp)
	defer delete(verr)
	testing.expect(t, vok, "create volume appdata")

	// Nested dot paths including NetworkSettings.IPAddress / Gateway
	out1, errs1, code1 := build_inspect_output(
		env,
		[]string{"live-net", "isolated-net", "done-net"},
		.Container_Only,
		`{{.Name}}|{{.State.Running}}|{{.State.Status}}|{{.State.ExitCode}}|{{.Config.Image}}|{{join .Config.Env ","}}|{{.NetworkSettings.IPAddress}}|{{.NetworkSettings.Gateway}}`,
	)
	defer {
		delete(out1)
		for e in errs1 do delete(e)
		delete(errs1)
	}
	testing.expect_value(t, code1, 0)
	testing.expect_value(t, len(errs1), 0)
	lines1 := strings.split(strings.trim_space(out1), "\n")
	defer delete(lines1)
	testing.expect_value(t, len(lines1), 3)
	if len(lines1) == 3 {
		testing.expect_value(t, lines1[0], "/live-net|true|running|0|alpine:3.21|APP=demo,PORT=8080|10.0.2.15|10.0.2.2")
		testing.expect_value(t, lines1[1], "/isolated-net|true|running|0|alpine:3.21|||")
		testing.expect_value(t, lines1[2], "/done-net|false|exited|42|busybox:1.37|||")
	}

	// NetworkSettings.Networks nested lookup + {{json .NetworkSettings}}
	out_net, errs_net, code_net := build_inspect_output(
		env,
		[]string{"live-net"},
		.Container_Only,
		`{{(index .NetworkSettings.Networks "user").IPAddress}} {{json .State.Running}}`,
	)
	defer {
		delete(out_net)
		for e in errs_net do delete(e)
		delete(errs_net)
	}
	testing.expect_value(t, code_net, 0)
	testing.expect_value(t, out_net, "10.0.2.15 true\n")

	// --format json emits 1 compact JSON object per line
	out_j, errs_j, code_j := build_inspect_output(env, []string{"live-net", "appdata"}, .Auto, "json")
	defer {
		delete(out_j)
		for e in errs_j do delete(e)
		delete(errs_j)
	}
	testing.expect_value(t, code_j, 0)
	jlines := strings.split(strings.trim_space(out_j), "\n")
	defer delete(jlines)
	testing.expect_value(t, len(jlines), 2)
	for jl in jlines {
		pv, jerr := json.parse(transmute([]u8)jl)
		testing.expectf(t, jerr == .None, "inspect --format json line valid: %v", jerr)
		if jerr == .None do json.destroy_value(pv)
	}

	// Table format on inspect
	out_tbl, errs_tbl, code_tbl := build_inspect_output(
		env,
		[]string{"live-net", "done-net"},
		.Container_Only,
		`table {{.Id}}\t{{.Name}}\t{{.State.Status}}`,
	)
	defer {
		delete(out_tbl)
		for e in errs_tbl do delete(e)
		delete(errs_tbl)
	}
	testing.expect_value(t, code_tbl, 0)
	tlines := strings.split(strings.trim_space(out_tbl), "\n")
	defer delete(tlines)
	testing.expect_value(t, len(tlines), 3)
	testing.expect(t, strings.contains(tlines[0], "ID") && strings.contains(tlines[0], "NAME") && strings.contains(tlines[0], "STATE.STATUS"), "inspect table uppercase headers")

	// Volume inspect with -f
	out_vol, errs_vol, code_vol := build_inspect_output(env, []string{"appdata"}, .Volume_Only, `{{.Name}}={{.Mountpoint}}`)
	defer {
		delete(out_vol)
		for e in errs_vol do delete(e)
		delete(errs_vol)
	}
	testing.expect_value(t, code_vol, 0)
	testing.expect(t, strings.has_prefix(out_vol, "appdata="), "volume inspect format")

	// Malformed template and invalid field return non-zero exit code
	out_bad1, errs_bad1, code_bad1 := build_inspect_output(env, []string{"live-net"}, .Container_Only, `{{.Id`)
	defer {
		delete(out_bad1)
		for e in errs_bad1 do delete(e)
		delete(errs_bad1)
	}
	testing.expect(t, code_bad1 != 0 && len(errs_bad1) > 0, "malformed inspect template returns non-zero")

	out_bad2, errs_bad2, code_bad2 := build_inspect_output(env, []string{"live-net"}, .Container_Only, `{{.NoSuchField}}`)
	defer {
		delete(out_bad2)
		for e in errs_bad2 do delete(e)
		delete(errs_bad2)
	}
	testing.expect(t, code_bad2 != 0 && len(errs_bad2) > 0, "invalid inspect field returns non-zero")
}

// =============================================================================
// 5. dokar images --format & -f/--filter Unit Tests
// =============================================================================

@(test)
test_images_cli_args_format_and_filters :: proc(t: ^testing.T) {
	// Parse valid images args with repeatable filters + --format
	opts, ok := parse_images_args([]string{
		"-f", "reference=alpine:*",
		"--filter=reference=busybox:*",
		"-f", "dangling=false",
		"--format", `table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}`,
	})
	defer destroy_images_cli_options(&opts)
	testing.expect(t, ok, "parse images args with filters + format")
	testing.expect_value(t, len(opts.filters), 3)

	// Reject invalid images args
	bad_img := [?][]string{
		{"--format"},
		{"-f"},
		{"-f", "missingeq"},
		{"-f", "dangling=maybe"},
		{"-f", "reference="},
		{"-f", "bogus=1"},
	}
	for bargs in bad_img {
		bo, bok := parse_images_args(bargs)
		defer destroy_images_cli_options(&bo)
		testing.expectf(t, !bok, "expected parse_images_args failure for %v", bargs)
	}

	now_unix := i64(1700001000)
	summaries := []oci.Image_Summary{
		{
			canonical_ref   = "docker.io/library/alpine:3.20",
			display_name    = "alpine",
			registry        = "registry-1.docker.io",
			repository      = "library/alpine",
			tag             = "3.20",
			manifest_digest = "sha256:aaaa1111222233334444555566667777888899990000aaaabbbbccccddddeeee",
			config_digest   = "sha256:1111111111111111111111111111111111111111111111111111111111111111",
			total_size      = 3_500_000,
			pulled_at       = now_unix - 600,
		},
		{
			canonical_ref   = "docker.io/library/alpine:3.21",
			display_name    = "alpine",
			registry        = "registry-1.docker.io",
			repository      = "library/alpine",
			tag             = "3.21",
			manifest_digest = "sha256:bbbb1111222233334444555566667777888899990000aaaabbbbccccddddeeee",
			config_digest   = "sha256:2222222222222222222222222222222222222222222222222222222222222222",
			total_size      = 4_200_000,
			pulled_at       = now_unix - 300,
		},
		{
			canonical_ref   = "127.0.0.1:5000/demo/svc:v1",
			display_name    = "127.0.0.1:5000/demo/svc",
			registry        = "127.0.0.1:5000",
			repository      = "demo/svc",
			tag             = "v1",
			manifest_digest = "sha256:cccc1111222233334444555566667777888899990000aaaabbbbccccddddeeee",
			config_digest   = "sha256:3333333333333333333333333333333333333333333333333333333333333333",
			total_size      = 12_500_000,
			pulled_at       = now_unix - 60,
		},
		{
			canonical_ref   = "docker.io/library/orphan@sha256:dddd1111222233334444555566667777888899990000aaaabbbbccccddddeeee",
			display_name    = "<none>",
			registry        = "registry-1.docker.io",
			repository      = "<none>",
			tag             = "",
			manifest_digest = "sha256:dddd1111222233334444555566667777888899990000aaaabbbbccccddddeeee",
			config_digest   = "sha256:4444444444444444444444444444444444444444444444444444444444444444",
			total_size      = 1_000_000,
			pulled_at       = now_unix - 900,
		},
	}

	// All 8 image fields
	all_f := `{{.ID}}|{{.Repository}}|{{.Tag}}|{{.Digest}}|{{.CreatedAt}}|{{.CreatedSince}}|{{.Size}}|{{.VirtualSize}}`
	io_all, iok_all := parse_images_args([]string{"-f", "reference=alpine:3.21", "--format", all_f})
	defer destroy_images_cli_options(&io_all)
	testing.expect(t, iok_all, "parse images all-fields")
	out_all, err_all, ok_all := format_images_output_checked(summaries, io_all, now_unix)
	testing.expectf(t, ok_all, "images all-fields failed: %s", err_all)
	defer delete(out_all)
	defer delete(err_all)
	testing.expect(t, strings.has_prefix(out_all, "bbbb11112222|alpine|3.21|sha256:bbbb11112222"), "images ID/Repo/Tag/Digest")
	testing.expect(t, strings.contains(out_all, "|5 minutes ago|4.20MB|4.20MB\n"), "images CreatedSince/Size/VirtualSize")

	// --format json emits compact JSON per line
	io_j, _ := parse_images_args([]string{"-f", "dangling=false", "--format=json"})
	defer destroy_images_cli_options(&io_j)
	out_j, err_j, ok_j := format_images_output_checked(summaries, io_j, now_unix)
	testing.expectf(t, ok_j, "images --format=json failed: %s", err_j)
	defer delete(out_j)
	defer delete(err_j)
	jlines := strings.split(strings.trim_space(out_j), "\n")
	defer delete(jlines)
	testing.expect_value(t, len(jlines), 3)
	for jl in jlines {
		pv, jerr := json.parse(transmute([]u8)jl)
		testing.expectf(t, jerr == .None, "images json line valid: %v", jerr)
		if jerr == .None do json.destroy_value(pv)
	}

	// Table format with rows and 0 matching rows
	io_t0, _ := parse_images_args([]string{"-f", "reference=nonexistent:*", "--format", `table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.CreatedSince}}\t{{.VirtualSize}}`})
	defer destroy_images_cli_options(&io_t0)
	out_t0, err_t0, ok_t0 := format_images_output_checked(summaries, io_t0, now_unix)
	testing.expectf(t, ok_t0, "images 0-row table failed: %s", err_t0)
	defer delete(out_t0)
	defer delete(err_t0)
	testing.expect_value(t, out_t0, "IMAGE ID   REPOSITORY   TAG   CREATED   VIRTUAL SIZE\n")

	// Filter semantics: reference glob/prefix, dangling, before, since, OR within key, AND across keys
	check_img_filter :: proc(t: ^testing.T, sums: []oci.Image_Summary, args: []string, now_unix: i64, expected: string, label: string) {
		full := make([dynamic]string, 0, len(args) + 2)
		defer delete(full)
		for a in args do append(&full, a)
		append(&full, "--format")
		append(&full, "{{.Repository}}:{{.Tag}}")
		io, iok := parse_images_args(full[:])
		defer destroy_images_cli_options(&io)
		testing.expectf(t, iok, "%s parse failed: %s", label, io.err_msg)
		if !iok do return
		out, emsg, fok := format_images_output_checked(sums, io, now_unix)
		defer delete(out)
		defer delete(emsg)
		testing.expectf(t, fok, "%s format failed: %s", label, emsg)
		testing.expect_value(t, out, expected)
	}

	check_img_filter(t, summaries, []string{"-f", "reference=alpine:3.*"}, now_unix, "alpine:3.20\nalpine:3.21\n", "reference glob alpine:3.*")
	check_img_filter(t, summaries, []string{"-f", "reference=demo/*"}, now_unix, "127.0.0.1:5000/demo/svc:v1\n", "reference glob demo/*")
	check_img_filter(t, summaries, []string{"-f", "reference=alpine:3.20", "-f", "reference=*:v1"}, now_unix, "alpine:3.20\n127.0.0.1:5000/demo/svc:v1\n", "same-key OR reference")
	check_img_filter(t, summaries, []string{"-f", "dangling=true"}, now_unix, "<none>:<none>\n", "dangling=true")
	check_img_filter(t, summaries, []string{"-f", "before=alpine:3.21"}, now_unix, "alpine:3.20\n<none>:<none>\n", "before=alpine:3.21")
	check_img_filter(t, summaries, []string{"-f", "before=alpine:3.21", "-f", "dangling=false"}, now_unix, "alpine:3.20\n", "AND before + dangling=false")
	check_img_filter(t, summaries, []string{"-f", "since=alpine:3.20"}, now_unix, "alpine:3.21\n127.0.0.1:5000/demo/svc:v1\n", "since=alpine:3.20")
	check_img_filter(t, summaries, []string{"-f", "since=aaaa11112222", "-f", "before=cccc11112222"}, now_unix, "alpine:3.21\n", "since + before by short ID")

	// Missing before/since anchor returns clean error
	io_miss, _ := parse_images_args([]string{"-f", "before=nope:latest"})
	defer destroy_images_cli_options(&io_miss)
	out_miss, err_miss, ok_miss := format_images_output_checked(summaries, io_miss, now_unix)
	testing.expect(t, !ok_miss && strings.contains(err_miss, "No such image"), "missing before anchor fails cleanly")
	delete(out_miss)
	delete(err_miss)

	// Invalid template field fails cleanly even with 0 summaries
	io_badf, _ := parse_images_args([]string{"--format", "{{.NoSuchField}}"})
	defer destroy_images_cli_options(&io_badf)
	out_bf, err_bf, ok_bf := format_images_output_checked(nil, io_badf, now_unix)
	testing.expect(t, !ok_bf && len(err_bf) > 0, "invalid images field fails cleanly")
	delete(out_bf)
	delete(err_bf)
}
