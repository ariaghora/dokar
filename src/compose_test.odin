package dokar

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// =============================================================================
// Compose YAML Parser, Interpolation, Model, Topo Sort & CLI Unit Tests
// =============================================================================

@(test)
test_compose_yaml_parser_constructs :: proc(t: ^testing.T) {
	src := `---
x-defaults: &def
  restart: unless-stopped
  user: "1000:1000"

name: demo-stack # inline comment
services:
  web:
    <<: *def
    user: "2000:2000" # explicit key overrides merge
    image: alpine:3.21
    url: http://rustfs:9000/bucket#frag
    ports:
    - "8080:80"
    - 9090:90
    volumes:
      - type: bind
        source: ./conf.yml
        target: /etc/app/conf.yml
        read_only: true
    entrypoint:
      [
        "/bin/sh",
        "-c",
        'echo ''quoted'' && exec "$@"',
      ]
    meta: { env: "prod", flags: [1, 2, ], }
    script: |-
      line1
      line2
    folded: >-
      hello
      world
`
	root, err, ok := yaml_parse(src, context.allocator)
	defer yaml_node_destroy(&root, context.allocator)
	defer delete(err)
	testing.expectf(t, ok, "yaml_parse failed: %s", err)
	if !ok do return

	name_n, has_name := yaml_map_get(&root, "name")
	testing.expect(t, has_name && name_n.kind == .Scalar && name_n.scalar == "demo-stack", "name parsed without inline comment")

	svcs, has_svcs := yaml_map_get(&root, "services")
	testing.expect(t, has_svcs && svcs.kind == .Mapping, "services is mapping")
	web, has_web := yaml_map_get(svcs, "web")
	testing.expect(t, has_web && web.kind == .Mapping, "web is mapping")

	// Merge key & explicit override
	restart_n, has_r := yaml_map_get(web, "restart")
	testing.expect(t, has_r && restart_n.scalar == "unless-stopped", "anchor merge brought restart")
	user_n, has_u := yaml_map_get(web, "user")
	testing.expect(t, has_u && user_n.scalar == "2000:2000", "explicit key overrode merged user")

	// URL with colon and '#' without preceding space
	url_n, has_url := yaml_map_get(web, "url")
	testing.expect(t, has_url && url_n.scalar == "http://rustfs:9000/bucket#frag", "URL preserved '#' and ':'")

	// Zero-indent sequence under mapping key
	ports_n, has_p := yaml_map_get(web, "ports")
	testing.expect(t, has_p && ports_n.kind == .Sequence && len(ports_n.items) == 2, "ports seq len 2")
	testing.expect_value(t, ports_n.items[0].scalar, "8080:80")
	testing.expect_value(t, ports_n.items[1].scalar, "9090:90")

	// Sequence of mappings
	vols_n, has_v := yaml_map_get(web, "volumes")
	testing.expect(t, has_v && vols_n.kind == .Sequence && len(vols_n.items) == 1, "volumes seq len 1")
	testing.expect(t, vols_n.items[0].kind == .Mapping, "volume item is mapping")
	vtype, _ := yaml_map_get(&vols_n.items[0], "type")
	testing.expect_value(t, vtype.scalar, "bind")
	vro, _ := yaml_map_get(&vols_n.items[0], "read_only")
	ro_b, ro_ok := yaml_node_as_bool(vro^)
	testing.expect(t, ro_ok && ro_b, "read_only true")

	// Multi-line flow sequence with trailing comma & single-quote escaping
	ep_n, has_ep := yaml_map_get(web, "entrypoint")
	testing.expect(t, has_ep && ep_n.kind == .Sequence && len(ep_n.items) == 3, "multiline flow seq len 3")
	testing.expect_value(t, ep_n.items[0].scalar, "/bin/sh")
	testing.expect_value(t, ep_n.items[2].scalar, `echo 'quoted' && exec "$@"`)

	// Flow mapping with nested flow sequence and trailing commas
	meta_n, has_m := yaml_map_get(web, "meta")
	testing.expect(t, has_m && meta_n.kind == .Mapping, "flow map parsed")
	flags_n, has_fl := yaml_map_get(meta_n, "flags")
	testing.expect(t, has_fl && flags_n.kind == .Sequence && len(flags_n.items) == 2, "nested flow seq len 2")

	// Block scalars
	scr_n, has_scr := yaml_map_get(web, "script")
	testing.expect(t, has_scr && scr_n.scalar == "line1\nline2", "literal strip block scalar")
	fld_n, has_fld := yaml_map_get(web, "folded")
	testing.expect(t, has_fld && fld_n.scalar == "hello world", "folded strip block scalar")

	// Error cases
	bad_root, bad_err, bad_ok := yaml_parse("a: \"unterminated\n", context.allocator)
	defer yaml_node_destroy(&bad_root, context.allocator)
	defer delete(bad_err)
	testing.expect(t, !bad_ok && len(bad_err) > 0, "unterminated double quote rejected")

	bad_alias, alias_err, alias_ok := yaml_parse("a: *nonexistent\n", context.allocator)
	defer yaml_node_destroy(&bad_alias, context.allocator)
	defer delete(alias_err)
	testing.expect(t, !alias_ok && strings.contains(alias_err, "nonexistent"), "unknown alias rejected")
}

@(test)
test_compose_dotenv_and_interpolation :: proc(t: ^testing.T) {
	dotenv := make(map[string]string, 8, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)

	env_src := `
# Comment line
PORT=8080
export HOST="127.0.0.1"
EMPTY=
SINGLE='hello world'
INLINE=val123 # trailing comment
`
	perr, pok := parse_compose_dotenv(env_src, &dotenv, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "dotenv parse failed: %s", perr)
	testing.expect_value(t, dotenv["PORT"], "8080")
	testing.expect_value(t, dotenv["HOST"], "127.0.0.1")
	testing.expect_value(t, dotenv["EMPTY"], "")
	testing.expect_value(t, dotenv["SINGLE"], "hello world")
	testing.expect_value(t, dotenv["INLINE"], "val123")

	mock_host :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		if key == "PORT" {
			return strings.clone("9000", allocator), true // overrides .env!
		}
		return "", false
	}

	// Host env overrides .env, $VAR, ${VAR}, :- vs -, :+ vs +, nested default, $$ escape, literal $@
	r1, e1, ok1 := interpolate_compose_string(
		`${HOST}:${PORT} $SINGLE ${EMPTY:-def1} [${EMPTY-def2}] ${UNSET:-${HOST}} $$100 "$@" ${HOST:+yes}`,
		dotenv,
		mock_host,
		context.allocator,
	)
	defer delete(r1)
	defer delete(e1)
	testing.expectf(t, ok1, "interpolation failed: %s", e1)
	testing.expect_value(t, r1, `127.0.0.1:9000 hello world def1 [] 127.0.0.1 $100 "$@" yes`)

	// ${VAR:?err} errors on empty or unset
	r2, e2, ok2 := interpolate_compose_string("${EMPTY:?must not be empty}", dotenv, nil, context.allocator)
	defer delete(r2)
	defer delete(e2)
	testing.expect(t, !ok2 && strings.contains(e2, "must not be empty"), ":? rejects empty var")

	// ${VAR?err} accepts set-but-empty var, rejects unset
	r3, e3, ok3 := interpolate_compose_string("${EMPTY?must be set}", dotenv, nil, context.allocator)
	defer delete(r3)
	defer delete(e3)
	testing.expect(t, ok3 && r3 == "", "? accepts set-but-empty var")

	r4, e4, ok4 := interpolate_compose_string("${MISSING_VAR?required now}", dotenv, nil, context.allocator)
	defer delete(r4)
	defer delete(e4)
	testing.expect(t, !ok4 && strings.contains(e4, "required now"), "? rejects unset var")
}

@(test)
test_compose_ports_volumes_and_memory :: proc(t: ^testing.T) {
	// Short port syntax
	p1, e1, ok1 := parse_compose_short_port("8080:80", context.allocator)
	defer { delete(p1.host_ip); delete(p1.published); delete(p1.protocol); delete(e1) }
	testing.expect(t, ok1, "8080:80 ok")
	f1 := format_compose_port_spec(p1, context.allocator)
	defer delete(f1)
	testing.expect_value(t, f1, "8080:80")

	p2, e2, ok2 := parse_compose_short_port("0.0.0.0:5353:53/udp", context.allocator)
	defer { delete(p2.host_ip); delete(p2.published); delete(p2.protocol); delete(e2) }
	testing.expect(t, ok2, "0.0.0.0:5353:53/udp ok")
	f2 := format_compose_port_spec(p2, context.allocator)
	defer delete(f2)
	testing.expect_value(t, f2, "0.0.0.0:5353:53/udp")

	p3, e3, ok3 := parse_compose_short_port("127.0.0.1::8000", context.allocator)
	defer { delete(p3.host_ip); delete(p3.published); delete(p3.protocol); delete(e3) }
	testing.expect(t, ok3, "127.0.0.1::8000 ok")
	f3 := format_compose_port_spec(p3, context.allocator)
	defer delete(f3)
	testing.expect_value(t, f3, "127.0.0.1:0:8000")

	// Memory normalization
	m1, mok1 := normalize_compose_memory("256m", context.allocator)
	defer delete(m1)
	testing.expect(t, mok1 && m1 == "256m", "256m -> 256m")

	m2, mok2 := normalize_compose_memory("1.5g", context.allocator)
	defer delete(m2)
	testing.expect(t, mok2 && m2 == "1536m", "1.5g -> 1536m")

	m3, mok3 := normalize_compose_memory("268435456", context.allocator)
	defer delete(m3)
	testing.expect(t, mok3 && m3 == "256m", "256 MiB in bytes -> 256m")

	// Long & short syntax ports and volumes in a Compose doc
	yaml_src := `
name: storage-test
services:
  app:
    image: alpine:3.21
    ports:
      - "8080:80"
      - target: 8443
        published: 9443
        host_ip: 127.0.0.1
        protocol: tcp
      - target: 53
        protocol: udp
    volumes:
      - ./src:/workspace:ro
      - ./config.ini:/etc/app/config.ini:ro
      - data:/var/lib/data
      - extvol:/ext
      - /anon/cache
      - type: bind
        source: ../shared
        target: /shared
        read_only: true
      - type: volume
        source: custom
        target: /custom
      - type: tmpfs
        target: /run/fast
        tmpfs:
          size: 64m
volumes:
  data:
  custom:
    name: explicit_custom_vol
  extvol:
    external: true
`
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)

	proj, perr, pok := parse_compose_documents(
		[]string{yaml_src},
		[]string{"/tmp/proj/sub"},
		[]string{"/tmp/proj/sub/compose.yml"},
		"",
		"/tmp/proj/sub",
		dotenv,
		nil,
		context.allocator,
	)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "parse failed: %s", perr)
	if !pok do return

	svc := &proj.services[0]
	testing.expect_value(t, len(svc.ports), 3)
	ps1 := format_compose_port_spec(svc.ports[1], context.allocator)
	defer delete(ps1)
	testing.expect_value(t, ps1, "127.0.0.1:9443:8443")
	ps2 := format_compose_port_spec(svc.ports[2], context.allocator)
	defer delete(ps2)
	testing.expect_value(t, ps2, "53/udp")

	// 7 volumes + 1 tmpfs extracted from long-syntax volume
	testing.expect_value(t, len(svc.volumes), 7)
	testing.expect_value(t, svc.volumes[0].source, "/tmp/proj/sub/src")
	testing.expect_value(t, svc.volumes[0].target, "/workspace")
	testing.expect(t, svc.volumes[0].read_only, "bind ro")
	testing.expect_value(t, svc.volumes[1].source, "/tmp/proj/sub/config.ini")
	testing.expect_value(t, svc.volumes[2].source, "storage-test_data")
	testing.expect_value(t, svc.volumes[3].source, "extvol")
	testing.expect(t, svc.volumes[4].is_anonymous && svc.volumes[4].target == "/anon/cache", "anonymous volume")
	testing.expect_value(t, svc.volumes[5].source, "/tmp/proj/shared")
	testing.expect_value(t, svc.volumes[6].source, "explicit_custom_vol")
	testing.expect_value(t, len(svc.tmpfs), 1)
	testing.expect_value(t, svc.tmpfs[0], "/run/fast:size=64m")
}

@(test)
test_compose_depends_on_toposort_and_cycles :: proc(t: ^testing.T) {
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)

	dag_yaml := `
services:
  app:
    image: alpine
    depends_on:
      - api
      - worker
  api:
    image: alpine
    depends_on:
      db:
        condition: service_healthy
      cache:
        condition: service_started
  worker:
    image: alpine
    depends_on:
      - db
  db:
    image: alpine
  cache:
    image: alpine
  admin:
    image: alpine
    profiles:
      - tools
`
	proj, perr, pok := parse_compose_documents([]string{dag_yaml}, []string{"/tmp"}, []string{"/tmp/compose.yml"}, "dag", "/tmp", dotenv, nil, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "dag parse failed: %s", perr)
	if !pok do return

	// Default startup order excludes profiled `admin` and places db/cache before api/worker before app
	order, oerr, ook := compose_resolve_service_order(&proj, nil, nil, false, context.allocator)
	defer delete(order)
	defer delete(oerr)
	testing.expectf(t, ook, "topo sort failed: %s", oerr)
	testing.expect_value(t, len(order), 5)
	pos := make(map[string]int, 8, context.allocator)
	defer delete(pos)
	for svc_idx, rank in order {
		pos[proj.services[svc_idx].name] = rank
	}
	testing.expect(t, pos["db"] < pos["api"], "db before api")
	testing.expect(t, pos["cache"] < pos["api"], "cache before api")
	testing.expect(t, pos["db"] < pos["worker"], "db before worker")
	testing.expect(t, pos["api"] < pos["app"], "api before app")
	testing.expect(t, pos["worker"] < pos["app"], "worker before app")
	_, has_admin := pos["admin"]
	testing.expect(t, !has_admin, "profiled service excluded by default")

	// Subgraph selection with and without --no-deps
	sub_order, sub_err, sub_ok := compose_resolve_service_order(&proj, []string{"api"}, nil, false, context.allocator)
	defer delete(sub_order)
	defer delete(sub_err)
	testing.expect(t, sub_ok && len(sub_order) == 3, "api + db + cache")

	nodeps_order, nd_err, nd_ok := compose_resolve_service_order(&proj, []string{"api"}, nil, true, context.allocator)
	defer delete(nodeps_order)
	defer delete(nd_err)
	testing.expect(t, nd_ok && len(nodeps_order) == 1 && proj.services[nodeps_order[0]].name == "api", "--no-deps returns only api")

	// Active profile includes `admin`
	prof_order, pr_err, pr_ok := compose_resolve_service_order(&proj, nil, []string{"tools"}, false, context.allocator)
	defer delete(prof_order)
	defer delete(pr_err)
	testing.expect(t, pr_ok && len(prof_order) == 6, "tools profile includes admin")

	// Cycle detection: a -> b -> c -> a
	cycle_yaml := `
services:
  a:
    image: alpine
    depends_on: [b]
  b:
    image: alpine
    depends_on: [c]
  c:
    image: alpine
    depends_on: [a]
`
	cproj, cerr, cok := parse_compose_documents([]string{cycle_yaml}, []string{"/tmp"}, []string{"/tmp/compose.yml"}, "cyc", "/tmp", dotenv, nil, context.allocator)
	defer destroy_compose_project(&cproj, context.allocator)
	defer delete(cerr)
	testing.expect(t, cok, "cycle YAML parses")
	cyc_ord, cyc_err, cyc_ok := compose_resolve_service_order(&cproj, nil, nil, false, context.allocator)
	defer delete(cyc_ord)
	defer delete(cyc_err)
	testing.expect(t, !cyc_ok && strings.contains(cyc_err, "cycle"), "cycle detected cleanly")

	// Undefined dependency
	undef_yaml := `
services:
  a:
    image: alpine
    depends_on: [ghost]
`
	uproj, uerr, uok := parse_compose_documents([]string{undef_yaml}, []string{"/tmp"}, []string{"/tmp/compose.yml"}, "und", "/tmp", dotenv, nil, context.allocator)
	defer destroy_compose_project(&uproj, context.allocator)
	defer delete(uerr)
	testing.expect(t, uok, "undef YAML parses")
	und_ord, und_err, und_ok := compose_resolve_service_order(&uproj, nil, nil, false, context.allocator)
	defer delete(und_ord)
	defer delete(und_err)
	testing.expect(t, !und_ok && strings.contains(und_err, "ghost"), "undefined dependency detected")
}

@(test)
test_compose_to_run_and_build_argv_translation :: proc(t: ^testing.T) {
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)

	yaml_src := `
name: myapp
services:
  api:
    image: myapp/api:v1
    build:
      context: ./api
      dockerfile: Dockerfile.prod
      target: release
      args:
        GO_VERSION: "1.24"
    container_name: custom-api
    entrypoint: ["/bin/sh", "-c"]
    command: "echo hi && sleep 10"
    working_dir: /srv
    user: "1000:1000"
    hostname: api-box
    restart: unless-stopped
    stdin_open: true
    tty: true
    read_only: true
    init: true
    cpus: 2
    deploy:
      resources:
        limits:
          memory: 512M
    env_file:
      - ./api.env
    environment:
      APP_ENV: prod
      INHERITED_VAR:
    ports:
      - "8080:80"
    volumes:
      - ./data:/data:ro
    tmpfs:
      - /tmp:size=64m
    extra_hosts:
      - "host.local:127.0.0.1"
      - "db.local=10.0.0.5"
    networks:
      appnet:
        aliases:
          - api-v1
networks:
  appnet:
`
	proj, perr, pok := parse_compose_documents([]string{yaml_src}, []string{"/work"}, []string{"/work/compose.yml"}, "", "/work", dotenv, nil, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "parse failed: %s", perr)
	if !pok do return

	svc := &proj.services[0]
	argv, rerr, rok := build_service_run_args(&proj, svc, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&argv, context.allocator)
	defer delete(rerr)
	testing.expectf(t, rok, "build_service_run_args failed: %s", rerr)

	has_pair :: proc(args: []string, k, v: string) -> bool {
		for i := 0; i + 1 < len(args); i += 1 {
			if args[i] == k && args[i + 1] == v {
				return true
			}
		}
		return false
	}
	has_flag :: proc(args: []string, f: string) -> bool {
		for a in args {
			if a == f do return true
		}
		return false
	}

	testing.expect(t, has_flag(argv[:], "-d"), "has -d")
	testing.expect(t, has_pair(argv[:], "--name", "custom-api"), "has --name custom-api")
	testing.expect(t, has_pair(argv[:], "--cpus", "2"), "has --cpus 2")
	testing.expect(t, has_pair(argv[:], "--memory", "512m"), "has --memory 512m")
	testing.expect(t, has_pair(argv[:], "--hostname", "api-box"), "has --hostname")
	testing.expect(t, has_pair(argv[:], "-w", "/srv"), "has -w /srv")
	testing.expect(t, has_pair(argv[:], "-u", "1000:1000"), "has -u 1000:1000")
	testing.expect(t, has_flag(argv[:], "--read-only"), "has --read-only")
	testing.expect(t, has_flag(argv[:], "--init"), "has --init")
	testing.expect(t, has_flag(argv[:], "-i"), "has -i")
	testing.expect(t, has_flag(argv[:], "-t"), "has -t")
	testing.expect(t, has_pair(argv[:], "--restart", "unless-stopped"), "has --restart")
	testing.expect(t, has_pair(argv[:], "--add-host", "host.local:127.0.0.1"), "has --add-host 1")
	testing.expect(t, has_pair(argv[:], "--add-host", "db.local:10.0.0.5"), "has --add-host 2 normalized")
	testing.expect(t, has_pair(argv[:], "--tmpfs", "/tmp:size=64m"), "has --tmpfs")
	testing.expect(t, has_pair(argv[:], "--env-file", "/work/api.env"), "has --env-file resolved")
	testing.expect(t, has_pair(argv[:], "-e", "APP_ENV=prod"), "has -e APP_ENV=prod")
	testing.expect(t, has_pair(argv[:], "-e", "INHERITED_VAR"), "has -e INHERITED_VAR")
	testing.expect(t, has_pair(argv[:], "-l", "com.docker.compose.project=myapp"), "has compose project label")
	testing.expect(t, has_pair(argv[:], "-l", "com.docker.compose.service=api"), "has compose service label")
	testing.expect(t, has_pair(argv[:], "-l", "com.docker.compose.container-number=1"), "has compose container-number label")
	testing.expect(t, has_pair(argv[:], "-l", "com.docker.compose.oneoff=False"), "has compose oneoff label")
	testing.expect(t, has_pair(argv[:], "-p", "8080:80"), "has -p 8080:80")
	testing.expect(t, has_pair(argv[:], "-v", "/work/data:/data:ro"), "has -v resolved")
	testing.expect(t, has_pair(argv[:], "--network", "myapp_appnet"), "has --network myapp_appnet")
	testing.expect(t, has_pair(argv[:], "--network-alias", "api"), "has service name --network-alias")
	testing.expect(t, has_pair(argv[:], "--network-alias", "api-v1"), "has explicit --network-alias")
	testing.expect(t, has_pair(argv[:], "--entrypoint", "/bin/sh"), "has --entrypoint /bin/sh")

	// Verify image & extra entrypoint arg "-c" + split command follow
	n := len(argv)
	testing.expect(t, n >= 8, "trailing args present")
	testing.expect_value(t, argv[n - 8], "--image=myapp/api:v1")
	testing.expect_value(t, argv[n - 7], "--")
	testing.expect_value(t, argv[n - 6], "-c")
	testing.expect_value(t, argv[n - 5], "echo")
	testing.expect_value(t, argv[n - 4], "hi")
	testing.expect_value(t, argv[n - 3], "&&")
	testing.expect_value(t, argv[n - 2], "sleep")
	testing.expect_value(t, argv[n - 1], "10")

	// Verify build args translation
	bargs, berr, bok := build_service_build_args(&proj, svc, true, []string{"EXTRA=1"}, context.allocator)
	defer destroy_compose_string_list(&bargs, context.allocator)
	defer delete(berr)
	testing.expectf(t, bok, "build_service_build_args failed: %s", berr)
	testing.expect(t, has_pair(bargs[:], "-t", "myapp/api:v1"), "build -t")
	testing.expect(t, has_pair(bargs[:], "-f", "/work/api/Dockerfile.prod"), "build -f resolved against context")
	testing.expect(t, has_pair(bargs[:], "--target", "release"), "build --target")
	testing.expect(t, has_flag(bargs[:], "--no-cache"), "build --no-cache")
	testing.expect(t, has_pair(bargs[:], "--build-arg", "GO_VERSION=1.24"), "build --build-arg from yaml")
	testing.expect(t, has_pair(bargs[:], "--build-arg", "EXTRA=1"), "build --build-arg from cli")
	testing.expect_value(t, bargs[len(bargs) - 1], "/work/api")
}

@(test)
test_compose_multifile_discovery_state_and_config :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar-compose-test-%d", os.get_pid(), allocator = context.allocator)
	defer delete(tmp_dir)
	_ = os.remove_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)
	testing.expect(t, os.make_directory_all(tmp_dir) == nil, "mkdir tmp")

	env_path := join_dir_file(tmp_dir, ".env", context.allocator)
	defer delete(env_path)
	testing.expect(t, os.write_entire_file(env_path, transmute([]u8)string("WEB_PORT=8888\n")) == nil, "write .env")

	base_path := join_dir_file(tmp_dir, "compose.yml", context.allocator)
	defer delete(base_path)
	base_yaml := `
services:
  web:
    image: alpine:3.21
    ports:
      - "${WEB_PORT:-8080}:80"
    environment:
      MODE: base
`
	testing.expect(t, os.write_entire_file(base_path, transmute([]u8)base_yaml) == nil, "write compose.yml")

	// Auto-discovery picks compose.yml and loads .env
	proj1, err1, ok1 := load_compose_project(nil, nil, "", "", tmp_dir, nil, context.allocator)
	defer destroy_compose_project(&proj1, context.allocator)
	defer delete(err1)
	testing.expectf(t, ok1, "load_compose_project failed: %s", err1)
	if !ok1 do return
	testing.expect_value(t, len(proj1.services), 1)
	testing.expect_value(t, proj1.services[0].ports[0].published, "8888")
	testing.expect(t, proj1.uses_default_network, "uses default project network")

	// Multi-file merge
	over_path := join_dir_file(tmp_dir, "override.yml", context.allocator)
	defer delete(over_path)
	over_yaml := `
services:
  web:
    environment:
      MODE: override
      DEBUG: "1"
  worker:
    image: alpine:3.21
    depends_on: [web]
`
	testing.expect(t, os.write_entire_file(over_path, transmute([]u8)over_yaml) == nil, "write override.yml")
	proj2, err2, ok2 := load_compose_project([]string{base_path, over_path}, nil, "My_Stack!", "", tmp_dir, nil, context.allocator)
	defer destroy_compose_project(&proj2, context.allocator)
	defer delete(err2)
	testing.expectf(t, ok2, "multi-file load failed: %s", err2)
	if !ok2 do return
	testing.expect_value(t, proj2.name, "my_stack")
	testing.expect_value(t, len(proj2.services), 2)
	testing.expect_value(t, proj2.services[0].environment[0].value, "override")
	testing.expect_value(t, proj2.services[0].environment[1].key, "DEBUG")

	// Config YAML render re-parses cleanly
	rendered := render_compose_config_yaml(&proj2, context.allocator)
	defer delete(rendered)
	reparsed, rerr, rok := yaml_parse(rendered, context.allocator)
	defer yaml_node_destroy(&reparsed, context.allocator)
	defer delete(rerr)
	testing.expectf(t, rok, "rendered config YAML failed to re-parse: %s", rerr)

	// Project metadata roundtrip under $DOKAR_HOME/compose/<project>/project.json
	compose_dir := join_dir_file(tmp_dir, "compose-state", context.allocator)
	defer delete(compose_dir)
	st := Compose_Project_State{
		name          = "my_stack",
		project_dir   = tmp_dir,
		compose_files = []string{base_path, over_path},
		updated_unix  = 1700000000,
		networks      = []Compose_Tracked_Resource{{key = "default", name = "my_stack_default", external = false}},
		volumes       = []Compose_Tracked_Resource{{key = "db", name = "my_stack_db", external = false}},
		services      = []Compose_Tracked_Service{{
			service        = "web",
			container_name = "my_stack-web-1",
			container_id   = "abcdef012345",
			image          = "alpine:3.21",
			labels         = []string{"com.docker.compose.project=my_stack"},
		}},
	}
	serr, sok := save_compose_project_state(compose_dir, st, context.allocator)
	defer delete(serr)
	testing.expectf(t, sok, "save state failed: %s", serr)

	loaded, lok := load_compose_project_state(compose_dir, "my_stack", context.allocator)
	defer destroy_compose_project_state(&loaded, context.allocator)
	testing.expect(t, lok, "load state succeeded")
	testing.expect_value(t, loaded.name, "my_stack")
	testing.expect_value(t, len(loaded.services), 1)
	testing.expect_value(t, loaded.services[0].container_id, "abcdef012345")
	testing.expect_value(t, len(loaded.networks), 1)
	testing.expect_value(t, loaded.networks[0].name, "my_stack_default")

	listed := list_compose_project_states(compose_dir, context.allocator)
	defer destroy_compose_project_states(listed, context.allocator)
	testing.expect_value(t, len(listed), 1)

	delete_compose_project_state(compose_dir, "my_stack", context.allocator)
	loaded2, lok2 := load_compose_project_state(compose_dir, "my_stack", context.allocator)
	defer destroy_compose_project_state(&loaded2, context.allocator)
	testing.expect(t, !lok2, "deleted state no longer loads")
}

@(test)
test_compose_cli_option_parsing :: proc(t: ^testing.T) {
	g, gok := parse_compose_global_args([]string{
		"-f", "a.yml", "--file=b.yml", "-p", "demo", "--env-file", ".env.dev", "--profile", "tools",
		"up", "-d", "--build", "--force-recreate", "--no-deps", "web",
	}, context.allocator)
	defer destroy_compose_global_options(&g)
	testing.expect(t, gok, "global args parsed")
	testing.expect_value(t, len(g.files), 2)
	testing.expect_value(t, g.project_name, "demo")
	testing.expect_value(t, len(g.env_files), 1)
	testing.expect_value(t, len(g.profiles), 1)
	testing.expect_value(t, g.subcommand, "up")

	up, uok := parse_compose_up_args(g.sub_args, context.allocator)
	defer delete(up.services)
	testing.expect(t, uok && up.detach && up.build && up.force_recreate && up.no_deps, "up flags parsed")
	testing.expect_value(t, len(up.services), 1)
	testing.expect_value(t, up.services[0], "web")

	ex, eok := parse_compose_exec_args([]string{"-T", "-u", "nobody", "-w", "/tmp", "-e", "A=1", "web", "sh", "-c", "id"}, context.allocator)
	defer { delete(ex.envs); delete(ex.env_files) }
	testing.expect(t, eok && ex.no_tty && ex.user == "nobody" && ex.workdir == "/tmp" && ex.service == "web", "exec flags parsed")
	testing.expect_value(t, len(ex.command), 3)

	lg, lok := parse_compose_logs_args([]string{"-f", "--tail", "25", "--no-color", "web", "db"}, context.allocator)
	defer delete(lg.services)
	testing.expect(t, lok && lg.follow && !lg.tail_all && lg.tail_lines == 25 && lg.no_color && len(lg.services) == 2, "logs flags parsed")
}

@(test)
test_compose_alabs_style_stack_parse :: proc(t: ^testing.T) {
	dotenv := make(map[string]string, 4, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)
	upsert_string_map(&dotenv, "PROXY_SERVICE_TOKEN", "secret-tok", context.allocator)

	alabs_excerpt := `
name: "${COMPOSE_PROJECT_NAME:-alabs}"

services:
  postgres:
    container_name: postgres
    build:
      context: ./database
      dockerfile: Dockerfile
    volumes:
      - db-data:/var/lib/postgresql/data
      - ./init_database.sql:/docker-entrypoint-initdb.d/init_database.sql
    ports:
      - "${POSTGRES_PORT:-5432}:5432"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER:-postgres}"]
      interval: 5s
      timeout: 5s
      retries: 5
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-postgres}
      DEFAULT_ORG_NAME: ${DEFAULT_ORG_NAME:-EAGLYS株式会社}
    networks:
      - alabs-net

  rustfs:
    image: rustfs/rustfs:${RUSTFS_VERSION:-latest}
    restart: always
    container_name: rustfs
    volumes:
      - rustfs-data:/data
    healthcheck:
      test:
        [
          "CMD-SHELL",
          "curl -f http://localhost:9000/health || exit 1",
        ]
      interval: 10s
      retries: 5
    networks:
      - alabs-net

  backend:
    restart: always
    container_name: backend
    ports:
      - "${BACKEND_PORT:-8000}:8000"
    build:
      context: ./backend
      dockerfile: ${BACKEND_DOCKERFILE:-dockerfile}
      target: ${BACKEND_TARGET:-production}
    command: ${BACKEND_COMMAND:-}
    depends_on:
      postgres:
        condition: service_healthy
      rustfs:
        condition: service_healthy
    networks:
      - alabs-net
    labels:
      - "traefik.http.routers.backend.rule=${BACKEND_TRAEFIK_RULE:-Host(api.localhost)}"

  proxy_server:
    restart: always
    container_name: proxy_server
    build:
      context: ./proxy_server
      dockerfile: Dockerfile
    environment:
      BILLING_API_BASE_URL: ${BILLING_API_BASE_URL:-http://backend:8000/console/api}
      BILLING_SERVICE_TOKEN: ${PROXY_SERVICE_TOKEN:?PROXY_SERVICE_TOKEN is required}
    depends_on:
      backend:
        condition: service_healthy
    networks:
      - alabs-net

volumes:
  db-data:
    driver: local
  rustfs-data:

networks:
  alabs-net:
    name: alabs-net
    driver: bridge
`
	proj, perr, pok := parse_compose_documents([]string{alabs_excerpt}, []string{"/repo/alabs"}, []string{"/repo/alabs/docker-compose.yml"}, "", "/repo/alabs", dotenv, nil, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "alabs-style stack parse failed: %s", perr)
	if !pok do return

	testing.expect_value(t, proj.name, "alabs")
	testing.expect_value(t, len(proj.services), 4)
	testing.expect_value(t, proj.networks[0].resolved_name, "alabs-net")

	order, oerr, ook := compose_resolve_service_order(&proj, nil, nil, false, context.allocator)
	defer delete(order)
	defer delete(oerr)
	testing.expectf(t, ook, "alabs topo sort failed: %s", oerr)
	testing.expect_value(t, len(order), 4)
	// postgres & rustfs first, then backend, then proxy_server
	testing.expect_value(t, proj.services[order[2]].name, "backend")
	testing.expect_value(t, proj.services[order[3]].name, "proxy_server")
	// Empty `${BACKEND_COMMAND:-}` must NOT override image command
	testing.expect(t, !proj.services[order[2]].has_command, "empty interpolated command is unset")
}

@(test)
test_compose_docker_sock_volumes_short_long_argv_and_config :: proc(t: ^testing.T) {
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)

	yaml_src := `
name: proxy-stack
services:
  traefik:
    image: traefik:v3.0
    container_name: traefik
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./traefik.yml:/etc/traefik/traefik.yml:ro
  caddy:
    image: caddy:2
    volumes:
      - /run/docker.sock:/var/run/docker.sock
  long_ro:
    image: alpine:3.21
    volumes:
      - type: bind
        source: /var/run/docker.sock
        target: /var/run/docker.sock
        read_only: true
  long_rw:
    image: alpine:3.21
    volumes:
      - type: bind
        source: /run/docker.sock
        target: /run/docker.sock
`
	proj, perr, pok := parse_compose_documents(
		[]string{yaml_src},
		[]string{"/work/proxy"},
		[]string{"/work/proxy/docker-compose.yml"},
		"",
		"/work/proxy",
		dotenv,
		nil,
		context.allocator,
	)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "parse failed: %s", perr)
	if !pok do return

	// Docker socket mounts must NEVER be classified as named/anonymous project volumes.
	testing.expect_value(t, len(proj.volumes), 0)

	has_pair :: proc(args: []string, k, v: string) -> bool {
		for i := 0; i + 1 < len(args); i += 1 {
			if args[i] == k && args[i + 1] == v {
				return true
			}
		}
		return false
	}

	// 1. Short syntax: /var/run/docker.sock:/var/run/docker.sock:ro
	traefik := &proj.services[0]
	testing.expect_value(t, len(traefik.volumes), 2)
	testing.expect_value(t, traefik.volumes[0].mount_type, Compose_Mount_Type.Bind)
	testing.expect_value(t, traefik.volumes[0].source, "/var/run/docker.sock")
	testing.expect_value(t, traefik.volumes[0].target, "/var/run/docker.sock")
	testing.expect_value(t, traefik.volumes[0].volume_key, "")
	testing.expect(t, traefik.volumes[0].read_only, "short ro docker.sock is read_only")
	testing.expect(t, !traefik.volumes[0].is_anonymous, "short ro docker.sock is not anonymous")

	t_argv, terr, tok := build_service_run_args(&proj, traefik, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&t_argv, context.allocator)
	defer delete(terr)
	testing.expectf(t, tok, "traefik build_service_run_args failed: %s", terr)
	testing.expect(t, has_pair(t_argv[:], "-v", "/var/run/docker.sock:/var/run/docker.sock:ro"), "traefik emits -v /var/run/docker.sock:/var/run/docker.sock:ro")
	testing.expect(t, has_pair(t_argv[:], "-v", "/work/proxy/traefik.yml:/etc/traefik/traefik.yml:ro"), "traefik preserves regular bind mount")

	// 2. Short syntax: /run/docker.sock:/var/run/docker.sock (rw)
	caddy := &proj.services[1]
	testing.expect_value(t, len(caddy.volumes), 1)
	testing.expect_value(t, caddy.volumes[0].mount_type, Compose_Mount_Type.Bind)
	testing.expect_value(t, caddy.volumes[0].source, "/run/docker.sock")
	testing.expect_value(t, caddy.volumes[0].target, "/var/run/docker.sock")
	testing.expect(t, !caddy.volumes[0].read_only, "short rw /run/docker.sock is rw")

	c_argv, cerr, cok := build_service_run_args(&proj, caddy, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&c_argv, context.allocator)
	defer delete(cerr)
	testing.expectf(t, cok, "caddy build_service_run_args failed: %s", cerr)
	testing.expect(t, has_pair(c_argv[:], "-v", "/run/docker.sock:/var/run/docker.sock"), "caddy emits -v /run/docker.sock:/var/run/docker.sock")

	// 3. Long syntax: type: bind, source: /var/run/docker.sock, read_only: true
	long_ro := &proj.services[2]
	testing.expect_value(t, len(long_ro.volumes), 1)
	testing.expect_value(t, long_ro.volumes[0].mount_type, Compose_Mount_Type.Bind)
	testing.expect_value(t, long_ro.volumes[0].source, "/var/run/docker.sock")
	testing.expect_value(t, long_ro.volumes[0].target, "/var/run/docker.sock")
	testing.expect(t, long_ro.volumes[0].read_only, "long ro docker.sock is read_only")

	lro_argv, lro_err, lro_ok := build_service_run_args(&proj, long_ro, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&lro_argv, context.allocator)
	defer delete(lro_err)
	testing.expectf(t, lro_ok, "long_ro build_service_run_args failed: %s", lro_err)
	testing.expect(t, has_pair(lro_argv[:], "-v", "/var/run/docker.sock:/var/run/docker.sock:ro"), "long_ro emits -v /var/run/docker.sock:/var/run/docker.sock:ro")

	// 4. Long syntax: type: bind, source: /run/docker.sock (rw)
	long_rw := &proj.services[3]
	testing.expect_value(t, len(long_rw.volumes), 1)
	testing.expect_value(t, long_rw.volumes[0].mount_type, Compose_Mount_Type.Bind)
	testing.expect_value(t, long_rw.volumes[0].source, "/run/docker.sock")
	testing.expect_value(t, long_rw.volumes[0].target, "/run/docker.sock")
	testing.expect(t, !long_rw.volumes[0].read_only, "long rw /run/docker.sock is rw")

	lrw_argv, lrw_err, lrw_ok := build_service_run_args(&proj, long_rw, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&lrw_argv, context.allocator)
	defer delete(lrw_err)
	testing.expectf(t, lrw_ok, "long_rw build_service_run_args failed: %s", lrw_err)
	testing.expect(t, has_pair(lrw_argv[:], "-v", "/run/docker.sock:/run/docker.sock"), "long_rw emits -v /run/docker.sock:/run/docker.sock")

	// 5. Render `dokar compose config` YAML and ensure it renders type: bind + source and re-parses cleanly.
	rendered := render_compose_config_yaml(&proj, context.allocator)
	defer delete(rendered)
	testing.expect(t, strings.contains(rendered, "type: bind\n        source: \"/var/run/docker.sock\"\n        target: \"/var/run/docker.sock\"\n        read_only: true"), "config renders docker.sock as bind mount")
	testing.expect(t, strings.contains(rendered, "type: bind\n        source: \"/run/docker.sock\"\n        target: \"/var/run/docker.sock\""), "config renders /run/docker.sock as bind mount")
	reparsed, rerr, rok := yaml_parse(rendered, context.allocator)
	defer yaml_node_destroy(&reparsed, context.allocator)
	defer delete(rerr)
	testing.expectf(t, rok, "rendered config YAML failed to re-parse: %s", rerr)
}

@(test)
test_compose_find_failed_dependency :: proc(t: ^testing.T) {
	svc_independent := Compose_Service{name = "postgres"}
	dep0, found0 := compose_find_failed_dependency(&svc_independent, []string{"traefik"})
	testing.expect(t, !found0 && dep0 == "", "independent service must not be skipped when unrelated service fails")

	deps := make([dynamic]Compose_Depends_On, 0, 2)
	defer delete(deps)
	append(&deps, Compose_Depends_On{service = "postgres", condition = "service_healthy"})
	append(&deps, Compose_Depends_On{service = "meilisearch", condition = "service_started"})
	svc_backend := Compose_Service{
		name       = "backend",
		depends_on = deps,
	}
	dep1, found1 := compose_find_failed_dependency(&svc_backend, []string{"traefik", "rustfs"})
	testing.expect(t, !found1 && dep1 == "", "service whose own dependencies succeeded must not be skipped")

	dep2, found2 := compose_find_failed_dependency(&svc_backend, []string{"traefik", "postgres"})
	testing.expect(t, found2 && dep2 == "postgres", "service depending on a failed service must be skipped")
}

@(private = "file")
Compose_Parallel_Mock_Ctx :: struct {
	in_flight:      i64,
	max_in_flight:  i64,
	barrier_target: i64,
	fail_service:   string,
	calls:          i64,
}

@(private = "file")
compose_parallel_mock_exec :: proc(
	user_data: rawptr,
	job_idx: int,
	job: ^Compose_Build_Job,
	on_output: Compose_Build_Line_Fn,
	on_output_ud: rawptr,
	stop_flag: ^bool,
) -> int {
	_ = stop_flag
	m := (^Compose_Parallel_Mock_Ctx)(user_data)
	sync.atomic_add(&m.calls, 1)

	cur := sync.atomic_add(&m.in_flight, 1) + 1
	defer sync.atomic_sub(&m.in_flight, 1)
	for {
		prev := sync.atomic_load(&m.max_in_flight)
		if cur <= prev do break
		if _, ok := sync.atomic_compare_exchange_weak(&m.max_in_flight, prev, cur); ok do break
	}

	if on_output != nil {
		step_line := fmt.aprintf("[%s 1/2] RUN build-%s\n", job.service_name, job.service_name, allocator = context.temp_allocator)
		on_output(on_output_ud, job_idx, transmute([]u8)step_line)
		// Send split partial chunks to verify zero mid-line interleaving!
		p1 := fmt.aprintf("part1-%s-", job.service_name, allocator = context.temp_allocator)
		p2 := fmt.aprintf("part2-%s\n", job.service_name, allocator = context.temp_allocator)
		on_output(on_output_ud, job_idx, transmute([]u8)p1)
		if m.barrier_target > 1 {
			deadline := time.tick_now()
			for sync.atomic_load(&m.max_in_flight) < m.barrier_target {
				if time.tick_since(deadline) > 2 * time.Second {
					break
				}
				time.sleep(2 * time.Millisecond)
			}
		}
		on_output(on_output_ud, job_idx, transmute([]u8)p2)
	}

	if len(m.fail_service) > 0 && job.service_name == m.fail_service {
		return 1
	}
	return 0
}

@(private = "file")
Compose_Progress_Sink :: struct {
	mu:     sync.Mutex,
	buf:    [dynamic]u8,
	now_ns: i64,
}

@(private = "file")
compose_sink_write :: proc(ud: rawptr, data: []u8) {
	s := (^Compose_Progress_Sink)(ud)
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	append(&s.buf, ..data)
}

@(private = "file")
compose_sink_clock :: proc(ud: rawptr) -> i64 {
	s := (^Compose_Progress_Sink)(ud)
	return sync.atomic_load(&s.now_ns)
}

@(test)
test_compose_parallel_build_concurrency_dedup_fault_isolation_and_output :: proc(t: ^testing.T) {
	// 1. CLI flag parsing (--parallel, --no-parallel, --progress) & COMPOSE_PARALLEL_LIMIT.
	bopts1, ok1 := parse_compose_build_args([]string{"--no-parallel", "--progress=plain", "api"})
	defer { delete(bopts1.build_args); delete(bopts1.services) }
	testing.expect(t, ok1 && bopts1.no_parallel && bopts1.has_progress_mode && bopts1.progress_mode == .Plain, "parse --no-parallel and --progress=plain")

	bopts2, ok2 := parse_compose_build_args([]string{"--parallel", "--no-cache"})
	defer { delete(bopts2.build_args); delete(bopts2.services) }
	testing.expect(t, ok2 && !bopts2.no_parallel && bopts2.no_cache, "parse --parallel and --no-cache")

	limit_env :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		if key == "COMPOSE_PARALLEL_LIMIT" {
			return strings.clone("3", allocator), true
		}
		return "", false
	}
	nil_env :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		return "", false
	}
	testing.expect_value(t, resolve_compose_build_concurrency(5, true, limit_env, 10), 3)
	testing.expect_value(t, resolve_compose_build_concurrency(2, true, limit_env, 10), 2)
	testing.expect_value(t, resolve_compose_build_concurrency(5, false, limit_env, 10), 1)
	testing.expect_value(t, resolve_compose_build_concurrency(6, true, nil_env, 10), 6)
	testing.expect_value(t, resolve_compose_build_concurrency(10, true, nil_env, 10), 8)
	testing.expect_value(t, resolve_compose_build_concurrency(6, true, nil_env, 4), 4)

	// 2. Plan deduplication: web + worker share image `shared-app:latest`, api + metrics have distinct images,
	//    db has no build section.
	yaml_src := `
services:
  db:
    image: postgres:16
  web:
    image: shared-app:latest
    build: ./web
  worker:
    image: shared-app:latest
    build: ./web
  api:
    build: ./api
  metrics:
    build: ./metrics
  dependent:
    image: alpine:3.21
    depends_on:
      - api
`
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)
	proj, perr, pok := parse_compose_documents(
		[]string{yaml_src},
		[]string{"/work"},
		[]string{"/work/compose.yml"},
		"parproj",
		"/work",
		dotenv,
		nil,
		context.allocator,
	)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "parse_compose_documents failed: %s", perr)

	order, oerr, ook := compose_resolve_service_order(&proj, nil, nil, false, context.allocator)
	defer delete(order)
	defer delete(oerr)
	testing.expectf(t, ook, "resolve service order failed: %s", oerr)

	jobs := plan_compose_build_jobs(&proj, order[:], false, nil, nil, context.allocator)
	defer destroy_compose_build_jobs(&jobs, context.allocator)
	// 4 services have `build:`, but web+worker share `shared-app:latest` -> 3 deduplicated build jobs!
	testing.expect_value(t, len(jobs), 3)
	found_dedup := false
	for j in jobs {
		if j.image_name == "shared-app:latest" {
			testing.expect_value(t, len(j.dup_service_idxs), 1)
			found_dedup = true
		}
	}
	testing.expect(t, found_dedup, "identical target image must be deduplicated into 1 build job")

	// 3. Parallel execution with barrier=3 + fault isolation (api fails while web & metrics finish cleanly)
	//    and plain non-TTY output formatting without mid-line interleaving.
	sink := Compose_Progress_Sink{
		buf    = make([dynamic]u8, 0, 4096),
		now_ns = 1_000_000_000,
	}
	defer delete(sink.buf)

	prog: Compose_Build_Progress
	compose_build_progress_init(&prog, jobs[:], false, false, 80, context.allocator)
	defer compose_build_progress_destroy(&prog, context.allocator)
	prog.write_fn = compose_sink_write
	prog.write_userdata = &sink
	prog.clock_fn = compose_sink_clock
	prog.clock_userdata = &sink

	mock := Compose_Parallel_Mock_Ctx{
		barrier_target = 3,
		fail_service   = "api",
	}
	bres := compose_run_parallel_builds(&proj, jobs[:], true, compose_parallel_mock_exec, &mock, &prog, nil, limit_env, context.allocator)
	defer destroy_compose_parallel_build_result(&bres, context.allocator)

	testing.expect_value(t, bres.effective_workers, 3)
	testing.expect(t, sync.atomic_load(&mock.max_in_flight) >= 3, "all 3 independent compose build jobs must run concurrently")
	testing.expect_value(t, sync.atomic_load(&mock.calls), i64(3))
	testing.expect(t, bres.any_failed, "failed api build must mark any_failed=true")
	testing.expect_value(t, len(bres.failed_services), 1)
	testing.expect_value(t, bres.failed_services[0], "api")

	// Verify fault isolation for compose up: dependent on api is skipped, while independent services are NOT skipped!
	dep_svc, has_dep := compose_find_service(&proj, "dependent")
	testing.expect(t, has_dep, "dependent service exists")
	fdep, ffound := compose_find_failed_dependency(dep_svc, bres.failed_services[:])
	testing.expect(t, ffound && fdep == "api", "service depending on failed build is skipped")
	metrics_svc, _ := compose_find_service(&proj, "metrics")
	_, mfailed := compose_find_failed_dependency(metrics_svc, bres.failed_services[:])
	testing.expect(t, !mfailed, "independent service is not skipped when sibling build fails")

	// Verify serialized clean output lines with zero mid-line interleaving.
	out := string(sink.buf[:])
	testing.expect(t, strings.contains(out, "[web] part1-web-part2-web\n") || strings.contains(out, "[worker] part1-worker-part2-worker\n"), "shared image line intact")
	testing.expect(t, strings.contains(out, "[api] part1-api-part2-api\n"), "api line intact")
	testing.expect(t, strings.contains(out, "[metrics] part1-metrics-part2-metrics\n"), "metrics line intact")
	testing.expect(t, strings.contains(out, "[api] FAILED building"), "api failure reported")
}

@(test)
test_compose_config_profiles_filtering_and_listing :: proc(t: ^testing.T) {
	// 1. CLI option parsing & help text for compose config (--profiles)
	cfg_p, ok_p := parse_compose_config_args([]string{"--profiles"})
	testing.expect(t, ok_p && cfg_p.profiles_only && !cfg_p.services_only && !cfg_p.volumes_only, "parse --profiles")
	cfg_s, ok_s := parse_compose_config_args([]string{"--services"})
	testing.expect(t, ok_s && cfg_s.services_only, "parse --services")
	cfg_h, ok_h := parse_compose_config_args([]string{"--help"})
	testing.expect(t, ok_h && cfg_h.show_help, "parse --help")
	_, ok_bad := parse_compose_config_args([]string{"--bogus"})
	testing.expect(t, !ok_bad, "reject unknown config flag")
	testing.expect(t, strings.contains(compose_config_usage_text(), "--profiles"), "config usage documents --profiles")

	// 2. Compose project with unprofiled and profiled services
	yaml_src := `
services:
  postgres:
    image: postgres:16
  backend:
    image: alpine:3.21
    depends_on:
      - postgres
  backend-test:
    image: alpine:3.21
    profiles:
      - test
  debug-tools:
    image: alpine:3.21
    profiles:
      - debug
      - tools
  ci-runner:
    image: alpine:3.21
    profiles:
      - test
      - ci
`
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)
	proj, perr, pok := parse_compose_documents(
		[]string{yaml_src},
		[]string{"/work"},
		[]string{"/work/compose.yml"},
		"profproj",
		"/work",
		dotenv,
		nil,
		context.allocator,
	)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "parse_compose_documents failed: %s", perr)

	// --profiles lists all unique defined profiles sorted alphabetically
	defined_profiles := compose_collect_defined_profiles(&proj, context.allocator)
	defer destroy_compose_string_list(&defined_profiles, context.allocator)
	testing.expect_value(t, len(defined_profiles), 4)
	testing.expect_value(t, defined_profiles[0], "ci")
	testing.expect_value(t, defined_profiles[1], "debug")
	testing.expect_value(t, defined_profiles[2], "test")
	testing.expect_value(t, defined_profiles[3], "tools")

	// No --profile: only unprofiled services included
	svcs_none := compose_list_services_for_profiles(&proj, nil, context.allocator)
	defer destroy_compose_string_list(&svcs_none, context.allocator)
	testing.expect_value(t, len(svcs_none), 2)
	testing.expect_value(t, svcs_none[0], "postgres")
	testing.expect_value(t, svcs_none[1], "backend")

	yaml_none := render_compose_config_yaml_for_profiles(&proj, nil, context.allocator)
	defer delete(yaml_none)
	testing.expect(t, strings.contains(yaml_none, "  postgres:\n"), "default config includes postgres")
	testing.expect(t, strings.contains(yaml_none, "  backend:\n"), "default config includes backend")
	testing.expect(t, !strings.contains(yaml_none, "  backend-test:\n"), "default config excludes backend-test")
	testing.expect(t, !strings.contains(yaml_none, "  debug-tools:\n"), "default config excludes debug-tools")
	testing.expect(t, !strings.contains(yaml_none, "  ci-runner:\n"), "default config excludes ci-runner")
	parsed_none, rerr_none, rok_none := yaml_parse(yaml_none, context.allocator)
	defer yaml_node_destroy(&parsed_none, context.allocator)
	defer delete(rerr_none)
	testing.expectf(t, rok_none, "yaml_none re-parse failed: %s", rerr_none)

	// --profile test: includes unprofiled + test services
	svcs_test := compose_list_services_for_profiles(&proj, []string{"test"}, context.allocator)
	defer destroy_compose_string_list(&svcs_test, context.allocator)
	testing.expect_value(t, len(svcs_test), 4)
	testing.expect_value(t, svcs_test[2], "backend-test")
	testing.expect_value(t, svcs_test[3], "ci-runner")

	yaml_test := render_compose_config_yaml_for_profiles(&proj, []string{"test"}, context.allocator)
	defer delete(yaml_test)
	testing.expect(t, strings.contains(yaml_test, "  backend-test:\n"), "--profile test includes backend-test")
	testing.expect(t, strings.contains(yaml_test, "  ci-runner:\n"), "--profile test includes ci-runner")
	testing.expect(t, !strings.contains(yaml_test, "  debug-tools:\n"), "--profile test excludes debug-tools")
	parsed_test, rerr_test, rok_test := yaml_parse(yaml_test, context.allocator)
	defer yaml_node_destroy(&parsed_test, context.allocator)
	defer delete(rerr_test)
	testing.expectf(t, rok_test, "yaml_test re-parse failed: %s", rerr_test)

	// --profile nonexistent: excludes all profiled services
	svcs_nonex := compose_list_services_for_profiles(&proj, []string{"nonexistent"}, context.allocator)
	defer destroy_compose_string_list(&svcs_nonex, context.allocator)
	testing.expect_value(t, len(svcs_nonex), 2)
	yaml_nonex := render_compose_config_yaml_for_profiles(&proj, []string{"nonexistent"}, context.allocator)
	defer delete(yaml_nonex)
	testing.expect(t, !strings.contains(yaml_nonex, "  backend-test:\n"), "--profile nonexistent excludes backend-test")

	// COMPOSE_PROFILES env var + wildcard '*'
	env_profiles_lookup :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		if key == "COMPOSE_PROFILES" {
			return strings.clone("test, debug", allocator), true
		}
		return "", false
	}
	active_from_env := collect_active_profiles_with_lookup(nil, env_profiles_lookup, "", context.allocator)
	defer destroy_compose_string_list(&active_from_env, context.allocator)
	svcs_env := compose_list_services_for_profiles(&proj, active_from_env[:], context.allocator)
	defer destroy_compose_string_list(&svcs_env, context.allocator)
	testing.expect_value(t, len(svcs_env), 5)

	svcs_wild := compose_list_services_for_profiles(&proj, []string{"*"}, context.allocator)
	defer destroy_compose_string_list(&svcs_wild, context.allocator)
	testing.expect_value(t, len(svcs_wild), 5)

	// 3. All-profiled project with 0 matching services still renders valid YAML (`services: {}`)
	only_profiled_yaml := `
services:
  only-test:
    image: alpine:3.21
    profiles: [test]
`
	proj_only, err_only, ok_only := parse_compose_documents(
		[]string{only_profiled_yaml},
		[]string{"/work"},
		[]string{"/work/compose.yml"},
		"onlyprof",
		"/work",
		dotenv,
		nil,
		context.allocator,
	)
	defer destroy_compose_project(&proj_only, context.allocator)
	defer delete(err_only)
	testing.expectf(t, ok_only, "parse only_profiled_yaml failed: %s", err_only)

	svcs_zero := compose_list_services_for_profiles(&proj_only, nil, context.allocator)
	defer destroy_compose_string_list(&svcs_zero, context.allocator)
	testing.expect_value(t, len(svcs_zero), 0)

	yaml_zero := render_compose_config_yaml_for_profiles(&proj_only, nil, context.allocator)
	defer delete(yaml_zero)
	testing.expect(t, strings.contains(yaml_zero, "services: {}\n"), "0 matching services renders valid empty mapping")
	testing.expect(t, !strings.contains(yaml_zero, "only-test"), "0 matching services omits profiled service")
	parsed_zero, rerr_zero, rok_zero := yaml_parse(yaml_zero, context.allocator)
	defer yaml_node_destroy(&parsed_zero, context.allocator)
	defer delete(rerr_zero)
	testing.expectf(t, rok_zero, "yaml_zero re-parse failed: %s", rerr_zero)
}

@(private = "file")
Compose_Up_Wait_Updater_Ctx :: struct {
	containers_dir: string,
	container_id:   string,
	next_status:    string,
	delay_ms:       int,
}

@(private = "file")
compose_up_wait_updater_proc :: proc(th: ^thread.Thread) {
	ctx := (^Compose_Up_Wait_Updater_Ctx)(th.data)
	time.sleep(time.Duration(ctx.delay_ms) * time.Millisecond)
	_ = update_container_health(ctx.containers_dir, ctx.container_id, Health_State{status = ctx.next_status})
}

@(private = "file")
compose_up_wait_always_alive :: proc(pid: i32) -> bool {
	return pid > 0
}

@(test)
test_compose_up_wait_options_help_and_readiness_states :: proc(t: ^testing.T) {
	// 1. Option parsing: --wait implies detach; --wait-timeout space & '=' forms + validation
	up_w, ok_w := parse_compose_up_args([]string{"--wait", "web"}, context.allocator)
	defer delete(up_w.services)
	testing.expect(t, ok_w && up_w.wait && up_w.detach && !up_w.has_wait_timeout, "--wait sets wait=true and implies detach=true")
	testing.expect_value(t, len(up_w.services), 1)

	up_wt1, ok_wt1 := parse_compose_up_args([]string{"--wait", "--wait-timeout", "30"}, context.allocator)
	defer delete(up_wt1.services)
	testing.expect(t, ok_wt1 && up_wt1.wait && up_wt1.detach && up_wt1.has_wait_timeout && up_wt1.wait_timeout_seconds == 30, "--wait-timeout 30 parsed")

	up_wt2, ok_wt2 := parse_compose_up_args([]string{"--wait", "--wait-timeout=45"}, context.allocator)
	defer delete(up_wt2.services)
	testing.expect(t, ok_wt2 && up_wt2.wait && up_wt2.has_wait_timeout && up_wt2.wait_timeout_seconds == 45, "--wait-timeout=45 parsed")

	up_wt0, ok_wt0 := parse_compose_up_args([]string{"--wait", "--wait-timeout=0"}, context.allocator)
	defer delete(up_wt0.services)
	testing.expect(t, ok_wt0 && up_wt0.has_wait_timeout && up_wt0.wait_timeout_seconds == 0, "--wait-timeout=0 accepted")

	_, ok_neg := parse_compose_up_args([]string{"--wait", "--wait-timeout", "-1"}, context.allocator)
	testing.expect(t, !ok_neg, "negative --wait-timeout rejected")
	_, ok_nan := parse_compose_up_args([]string{"--wait", "--wait-timeout=abc"}, context.allocator)
	testing.expect(t, !ok_nan, "non-integer --wait-timeout rejected")
	_, ok_miss := parse_compose_up_args([]string{"--wait", "--wait-timeout"}, context.allocator)
	testing.expect(t, !ok_miss, "missing --wait-timeout value rejected")

	// 2. Help text documents --wait and --wait-timeout
	usage := compose_up_usage_text()
	testing.expect(t, strings.contains(usage, "--wait"), "compose up usage lists --wait")
	testing.expect(t, strings.contains(usage, "--wait-timeout"), "compose up usage lists --wait-timeout")

	// 3. Readiness state checks in isolated container state dir
	tmp_dir := fmt.aprintf("/tmp/dokar-compose-wait-test-%d", os.get_pid(), allocator = context.allocator)
	defer delete(tmp_dir)
	_ = os.remove_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)
	cdir := join_dir_file(tmp_dir, "containers", context.allocator)
	defer delete(cdir)
	testing.expect(t, os.make_directory_all(cdir) == nil, "mkdir cdir")

	hc_cmd := [?]string{"CMD-SHELL", "true"}
	rec_db := Container_Record{
		id = "adb000000001", name = "wproj-db-1", pid = i32(posix.getpid()),
		image = "postgres:16", command = "postgres", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "running",
		healthcheck = Healthcheck_Config{test = hc_cmd[:]},
		health      = Health_State{status = "starting"},
	}
	rec_web := Container_Record{
		id = "aeb000000001", name = "wproj-web-1", pid = i32(posix.getpid()),
		image = "alpine:3.21", command = "sleep 60", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "running",
	}
	rec_disabled_hc := Container_Record{
		id = "ad1500000001", name = "wproj-disabled-1", pid = i32(posix.getpid()),
		image = "alpine:3.21", command = "sleep 60", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "running",
		healthcheck = Healthcheck_Config{disabled = true},
	}
	rec_oneshot_ok := Container_Record{
		id = "a0ae00000001", name = "wproj-migrate-1", pid = 0,
		image = "alpine:3.21", command = "true", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "exited", exit_code = 0,
	}
	for rec in ([]Container_Record{rec_db, rec_web, rec_disabled_hc, rec_oneshot_ok}) {
		p, sok := save_container_record(cdir, rec)
		delete(p)
		testing.expect(t, sok, "save container record")
	}

	targets_ok := []Compose_Wait_Target{
		{service = "db", container_name = "wproj-db-1"},
		{service = "web", container_name = "wproj-web-1"},
		{service = "disabled", container_name = "wproj-disabled-1"},
		{service = "migrate", container_name = "wproj-migrate-1"},
	}

	// 3a. Timeout when healthchecked service stays starting
	w_to := compose_wait_for_services_ready_in_dir(cdir, targets_ok, 45 * time.Millisecond, compose_up_wait_always_alive, nil, 10 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_to)
	testing.expect_value(t, w_to.status, Compose_Dep_Wait_Status.Timeout)
	testing.expect(t, strings.contains(w_to.err_msg, "db"), "timeout error names pending service")

	// 3b. Transition starting -> healthy makes whole stack Ready
	uctx := Compose_Up_Wait_Updater_Ctx{containers_dir = cdir, container_id = "adb000000001", next_status = "healthy", delay_ms = 35}
	uth := thread.create(compose_up_wait_updater_proc)
	uth.data = &uctx
	thread.start(uth)
	w_ready := compose_wait_for_services_ready_in_dir(cdir, targets_ok, 2 * time.Second, compose_up_wait_always_alive, nil, 10 * time.Millisecond, false)
	thread.join(uth)
	thread.destroy(uth)
	defer destroy_compose_dep_wait_result(&w_ready)
	testing.expect_value(t, w_ready.status, Compose_Dep_Wait_Status.Ready)

	// 3c. Unhealthy service fails immediately with .Unhealthy
	_ = update_container_health(cdir, "adb000000001", Health_State{status = "unhealthy"})
	w_unh := compose_wait_for_services_ready_in_dir(cdir, targets_ok, 2 * time.Second, compose_up_wait_always_alive, nil, 10 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_unh)
	testing.expect_value(t, w_unh.status, Compose_Dep_Wait_Status.Unhealthy)

	// 3d. Healthchecked service exiting unexpectedly fails with .Exited
	_ = mark_container_exited(cdir, "adb000000001", 0, time.to_unix_seconds(time.now()))
	w_hc_exit := compose_wait_for_services_ready_in_dir(cdir, []Compose_Wait_Target{{service = "db", container_name = "wproj-db-1"}}, 2 * time.Second, compose_up_wait_always_alive, nil, 10 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_hc_exit)
	testing.expect_value(t, w_hc_exit.status, Compose_Dep_Wait_Status.Exited)

	// 3e. Non-healthchecked service exiting with non-zero code fails with .Failed_Exit
	rec_fail := Container_Record{
		id = "afa110000001", name = "wproj-fail-1", pid = 0,
		image = "alpine:3.21", command = "false", created_unix = time.to_unix_seconds(time.now()),
		mem_mib = 128, vcpus = 1, status = "exited", exit_code = 2,
	}
	pf, sok_f := save_container_record(cdir, rec_fail)
	delete(pf)
	testing.expect(t, sok_f, "save failed oneshot record")
	w_fail := compose_wait_for_services_ready_in_dir(cdir, []Compose_Wait_Target{{service = "fail", container_name = "wproj-fail-1"}}, 2 * time.Second, compose_up_wait_always_alive, nil, 10 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_fail)
	testing.expect_value(t, w_fail.status, Compose_Dep_Wait_Status.Failed_Exit)
	testing.expect_value(t, w_fail.exit_code, 2)

	// 3f. Interruptible via stop_flag
	stop_now := true
	w_int := compose_wait_for_services_ready_in_dir(cdir, []Compose_Wait_Target{{service = "web", container_name = "wproj-web-1"}}, 2 * time.Second, compose_up_wait_always_alive, &stop_now, 10 * time.Millisecond, false)
	defer destroy_compose_dep_wait_result(&w_int)
	testing.expect_value(t, w_int.status, Compose_Dep_Wait_Status.Interrupted)
}

@(test)
test_compose_version_options_and_output :: proc(t: ^testing.T) {
	// Global args routing for `dokar compose version ...`
	g, gok := parse_compose_global_args([]string{"version", "--short"}, context.allocator)
	defer destroy_compose_global_options(&g)
	testing.expect(t, gok && g.subcommand == "version" && len(g.sub_args) == 1 && g.sub_args[0] == "--short", "global args route compose version")

	// Default pretty output
	v_def, ok_def := parse_compose_version_args(nil)
	testing.expect(t, ok_def && !v_def.short && !v_def.show_help && v_def.format == "", "default compose version parse")
	out_def := format_compose_version_output(v_def, context.allocator)
	defer delete(out_def)
	expected_def := fmt.tprintf("Dokar Compose version v%s\n", DOKAR_VERSION)
	testing.expect_value(t, out_def, expected_def)

	// --short output
	v_short, ok_short := parse_compose_version_args([]string{"--short"})
	testing.expect(t, ok_short && v_short.short, "parse --short")
	out_short := format_compose_version_output(v_short, context.allocator)
	defer delete(out_short)
	expected_short := fmt.tprintf("%s\n", DOKAR_VERSION)
	testing.expect_value(t, out_short, expected_short)

	// -f json and --format=json output
	v_json1, ok_json1 := parse_compose_version_args([]string{"-f", "json"})
	testing.expect(t, ok_json1 && v_json1.format == "json", "parse -f json")
	out_json := format_compose_version_output(v_json1, context.allocator)
	defer delete(out_json)
	expected_json := fmt.tprintf("{{\"version\":\"v%s\"}}\n", DOKAR_VERSION)
	testing.expect_value(t, out_json, expected_json)

	v_json2, ok_json2 := parse_compose_version_args([]string{"--format=json"})
	testing.expect(t, ok_json2 && v_json2.format == "json", "parse --format=json")

	// --format pretty
	v_pretty, ok_pretty := parse_compose_version_args([]string{"--format", "pretty"})
	testing.expect(t, ok_pretty && v_pretty.format == "pretty", "parse --format pretty")
	out_pretty := format_compose_version_output(v_pretty, context.allocator)
	defer delete(out_pretty)
	testing.expect_value(t, out_pretty, expected_def)

	// --help / -h
	v_h1, ok_h1 := parse_compose_version_args([]string{"--help"})
	testing.expect(t, ok_h1 && v_h1.show_help, "parse --help")
	v_h2, ok_h2 := parse_compose_version_args([]string{"-h"})
	testing.expect(t, ok_h2 && v_h2.show_help, "parse -h")

	// Error cases
	_, bad_fmt := parse_compose_version_args([]string{"--format", "xml"})
	testing.expect(t, !bad_fmt, "reject unsupported format")
	_, missing_fmt := parse_compose_version_args([]string{"-f"})
	testing.expect(t, !missing_fmt, "reject missing -f value")
	_, bad_flag := parse_compose_version_args([]string{"--bogus"})
	testing.expect(t, !bad_flag, "reject unknown compose version flag")
}

@(test)
test_compose_run_flag_parsing_and_argv_translation :: proc(t: ^testing.T) {
	has_token :: proc(list: []string, tok: string) -> bool {
		for a in list {
			if a == tok do return true
		}
		return false
	}
	has_pair :: proc(list: []string, k, v: string) -> bool {
		for i := 0; i + 1 < len(list); i += 1 {
			if list[i] == k && list[i + 1] == v do return true
		}
		return false
	}

	// 1. Global --profile test + full compose run flag parsing & command passthrough
	g, gok := parse_compose_global_args([]string{
		"--profile", "test", "run",
		"--rm", "--build", "--service-ports", "--use-aliases", "--no-deps",
		"-T", "-i", "-t", "-e", "MODE=ci", "--env=DEBUG=1",
		"-v", "/tmp/cache:/cache:ro", "-w", "/tests", "-u", "1000:1000",
		"--entrypoint", "/bin/sh", "-p", "9090:8080",
		"--name", "custom-test-run", "-l", "run.id=42",
		"--quiet-pull", "--remove-orphans", "--pull", "always",
		"backend-test", "pytest", "-v", "--tb=short", "--help",
	}, context.allocator)
	defer destroy_compose_global_options(&g)
	testing.expect(t, gok && g.subcommand == "run" && len(g.profiles) == 1 && g.profiles[0] == "test", "global compose run routing")

	ro, rok := parse_compose_run_args(g.sub_args, context.allocator)
	defer destroy_compose_run_options(&ro)
	testing.expectf(t, rok, "parse_compose_run_args failed: %s", ro.err_msg)
	testing.expect(t, ro.rm && ro.build && ro.service_ports && ro.use_aliases && ro.no_deps, "boolean compose run flags")
	testing.expect(t, ro.no_tty && ro.interactive && ro.tty && ro.quiet_pull && ro.remove_orphans, "tty/pull/orphan flags")
	testing.expect_value(t, ro.pull_policy, "always")
	testing.expect_value(t, ro.workdir, "/tests")
	testing.expect_value(t, ro.user, "1000:1000")
	testing.expect(t, ro.has_entrypoint && ro.entrypoint == "/bin/sh", "entrypoint parsed")
	testing.expect_value(t, ro.name, "custom-test-run")
	testing.expect_value(t, len(ro.envs), 2)
	testing.expect_value(t, ro.envs[0], "MODE=ci")
	testing.expect_value(t, ro.envs[1], "DEBUG=1")
	testing.expect_value(t, len(ro.volumes), 1)
	testing.expect_value(t, ro.volumes[0], "/tmp/cache:/cache:ro")
	testing.expect_value(t, len(ro.ports), 1)
	testing.expect_value(t, ro.ports[0], "9090:8080")
	testing.expect_value(t, len(ro.labels), 1)
	testing.expect_value(t, ro.labels[0], "run.id=42")
	testing.expect_value(t, ro.service, "backend-test")
	testing.expect_value(t, len(ro.command), 4)
	testing.expect_value(t, ro.command[0], "pytest")
	testing.expect_value(t, ro.command[3], "--help")

	// Help, empty --entrypoint="", --pull build, combined -it, optional command, error cases
	rh, rh_ok := parse_compose_run_args([]string{"--help"}, context.allocator)
	defer destroy_compose_run_options(&rh)
	testing.expect(t, rh_ok && rh.show_help, "compose run --help")

	re, re_ok := parse_compose_run_args([]string{"-it", "--entrypoint=", "--pull=build", "backend-test"}, context.allocator)
	defer destroy_compose_run_options(&re)
	testing.expect(t, re_ok && re.interactive && re.tty && re.has_entrypoint && re.entrypoint == "" && re.build && re.service == "backend-test" && len(re.command) == 0, "combined flags, empty entrypoint, --pull=build, optional command")

	rmiss, rmiss_ok := parse_compose_run_args([]string{"--rm"}, context.allocator)
	defer destroy_compose_run_options(&rmiss)
	testing.expect(t, !rmiss_ok, "missing service rejected")

	rbad, rbad_ok := parse_compose_run_args([]string{"--unknown-flag", "backend-test"}, context.allocator)
	defer destroy_compose_run_options(&rbad)
	testing.expect(t, !rbad_ok, "unknown flag rejected")

	rbadp, rbadp_ok := parse_compose_run_args([]string{"--pull", "bogus", "backend-test"}, context.allocator)
	defer destroy_compose_run_options(&rbadp)
	testing.expect(t, !rbadp_ok, "invalid --pull policy rejected")

	// 2. Compose project with profiled test service, ports, restart, network aliases, and depends_on
	yaml_src := `
services:
  db:
    image: postgres:16
    networks:
      - app-net
  backend-test:
    image: alpine:3.21
    container_name: fixed-backend-test
    profiles: [test]
    working_dir: /app
    user: root
    restart: always
    environment:
      MODE: dev
      KEEP: yes
    ports:
      - "8000:8000"
    volumes:
      - ./src:/app/src
    labels:
      svc.role: tester
    networks:
      app-net:
        aliases:
          - test-runner
    depends_on:
      - db
    command: ["echo", "default-cmd"]
networks:
  app-net: {}
`
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)
	proj, perr, pok := parse_compose_documents(
		[]string{yaml_src},
		[]string{"/work"},
		[]string{"/work/compose.yml"},
		"demo",
		"/work",
		dotenv,
		nil,
		context.allocator,
	)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "parse_compose_documents failed: %s", perr)

	// Profiled service targeting works with and without --profile test, honoring --no-deps
	ord_with_prof, oerr1, ook1 := compose_resolve_service_order(&proj, []string{"backend-test"}, []string{"test"}, false, context.allocator)
	defer delete(ord_with_prof)
	defer delete(oerr1)
	testing.expect(t, ook1 && len(ord_with_prof) == 2 && proj.services[ord_with_prof[0]].name == "db" && proj.services[ord_with_prof[1]].name == "backend-test", "profiled target resolves deps in order")

	ord_no_prof, oerr2, ook2 := compose_resolve_service_order(&proj, []string{"backend-test"}, nil, false, context.allocator)
	defer delete(ord_no_prof)
	defer delete(oerr2)
	testing.expect(t, ook2 && len(ord_no_prof) == 2 && proj.services[ord_no_prof[1]].name == "backend-test", "explicit profiled target works without --profile")

	ord_nodeps, oerr3, ook3 := compose_resolve_service_order(&proj, []string{"backend-test"}, nil, true, context.allocator)
	defer delete(ord_nodeps)
	defer delete(oerr3)
	testing.expect(t, ook3 && len(ord_nodeps) == 1 && proj.services[ord_nodeps[0]].name == "backend-test", "--no-deps excludes db")

	svc, has_svc := compose_find_service(&proj, "backend-test")
	testing.expect(t, has_svc, "backend-test exists")

	// Default one-off name uses <project>-<service>-run-<12hex>, ignoring service container_name
	def_name := compose_oneoff_container_name(&proj, svc, "", context.allocator)
	defer delete(def_name)
	testing.expect(t, strings.has_prefix(def_name, "demo-backend-test-run-"), "default one-off name prefix")
	testing.expect_value(t, len(def_name), len("demo-backend-test-run-") + 12)

	cust_name := compose_oneoff_container_name(&proj, svc, "my-run", context.allocator)
	defer delete(cust_name)
	testing.expect_value(t, cust_name, "my-run")

	// 3a. Default compose run (no --service-ports, no --use-aliases, non-TTY stdio, default command)
	opt_def, ok_d := parse_compose_run_args([]string{"--rm", "backend-test"}, context.allocator)
	defer destroy_compose_run_options(&opt_def)
	testing.expect(t, ok_d, "parse default compose run")
	argv_def, aerr1, aok1 := build_service_oneoff_run_args(&proj, svc, &opt_def, def_name, false, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&argv_def, context.allocator)
	defer delete(aerr1)
	testing.expectf(t, aok1, "build default oneoff argv failed: %s", aerr1)
	testing.expect(t, has_token(argv_def[:], "--rm"), "passes --rm")
	testing.expect(t, !has_token(argv_def[:], "-d"), "foreground omits -d")
	testing.expect(t, has_token(argv_def[:], "-i") && has_token(argv_def[:], "--no-tty") && !has_token(argv_def[:], "-t"), "non-TTY stdio auto-disables TTY")
	testing.expect(t, !has_token(argv_def[:], "-p"), "service ports omitted without --service-ports")
	testing.expect(t, has_pair(argv_def[:], "--network", "demo_app-net"), "attached to service network")
	testing.expect(t, !has_token(argv_def[:], "--network-alias"), "aliases omitted without --use-aliases")
	testing.expect(t, !has_token(argv_def[:], "--restart"), "one-off container omits restart policy")
	testing.expect(t, has_pair(argv_def[:], "-l", "com.docker.compose.project=demo"), "compose project label")
	testing.expect(t, has_pair(argv_def[:], "-l", "com.docker.compose.service=backend-test"), "compose service label")
	testing.expect(t, has_pair(argv_def[:], "-l", "com.docker.compose.oneoff=True"), "compose oneoff=True label")
	testing.expect(t, has_pair(argv_def[:], "-e", "MODE=dev"), "keeps service env")
	testing.expect(t, has_pair(argv_def[:], "-w", "/app"), "keeps service workdir")
	testing.expect(t, has_pair(argv_def[:], "-u", "root"), "keeps service user")
	testing.expect(t, has_pair(argv_def[:], "--", "echo"), "uses service default command when none passed")

	// 3b. TTY enabled when stdio is TTY and -T not set
	argv_tty, aerr_tty, aok_tty := build_service_oneoff_run_args(&proj, svc, &opt_def, def_name, true, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&argv_tty, context.allocator)
	defer delete(aerr_tty)
	testing.expect(t, aok_tty && has_token(argv_tty[:], "-t") && !has_token(argv_tty[:], "--no-tty"), "TTY stdio allocates -t")

	// 3c. Full overrides: --service-ports, --use-aliases, -T (even on TTY), -e override, -v append, -w, -u, -p, -l, --entrypoint, command override
	argv_ov, aerr2, aok2 := build_service_oneoff_run_args(&proj, svc, &ro, ro.name, true, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&argv_ov, context.allocator)
	defer delete(aerr2)
	testing.expectf(t, aok2, "build overridden oneoff argv failed: %s", aerr2)
	testing.expect(t, has_pair(argv_ov[:], "--name", "custom-test-run"), "custom --name applied")
	testing.expect(t, has_token(argv_ov[:], "--no-tty") && !has_token(argv_ov[:], "-t"), "-T disables TTY even when stdio is TTY")
	testing.expect(t, has_pair(argv_ov[:], "-p", "8000:8000"), "--service-ports publishes service ports")
	testing.expect(t, has_pair(argv_ov[:], "-p", "9090:8080"), "CLI -p published")
	testing.expect(t, has_pair(argv_ov[:], "--network-alias", "backend-test"), "--use-aliases registers service alias")
	testing.expect(t, has_pair(argv_ov[:], "--network-alias", "test-runner"), "--use-aliases registers custom alias")
	testing.expect(t, has_pair(argv_ov[:], "-e", "MODE=ci") && !has_pair(argv_ov[:], "-e", "MODE=dev"), "CLI -e overrides service env")
	testing.expect(t, has_pair(argv_ov[:], "-e", "KEEP=yes") && has_pair(argv_ov[:], "-e", "DEBUG=1"), "unmodified service env kept + CLI env added")
	testing.expect(t, has_pair(argv_ov[:], "-v", "/work/src:/app/src") && has_pair(argv_ov[:], "-v", "/tmp/cache:/cache:ro"), "CLI -v appends to service mounts")
	testing.expect(t, has_pair(argv_ov[:], "-w", "/tests") && !has_pair(argv_ov[:], "-w", "/app"), "CLI -w overrides workdir")
	testing.expect(t, has_pair(argv_ov[:], "-u", "1000:1000") && !has_pair(argv_ov[:], "-u", "root"), "CLI -u overrides user")
	testing.expect(t, has_pair(argv_ov[:], "-l", "run.id=42") && has_pair(argv_ov[:], "-l", "svc.role=tester"), "CLI -l appended to service labels")
	testing.expect(t, has_pair(argv_ov[:], "--pull", "always") && has_pair(argv_ov[:], "--progress", "quiet"), "--pull and --quiet-pull forwarded")
	testing.expect(t, has_pair(argv_ov[:], "--entrypoint", "/bin/sh"), "--entrypoint override applied")
	testing.expect(t, has_pair(argv_ov[:], "--", "pytest") && !has_token(argv_ov[:], "default-cmd"), "CLI command overrides service command")

	// 3d. --entrypoint override without CLI command clears service default command
	opt_ep, ok_ep := parse_compose_run_args([]string{"--entrypoint", "/bin/ash", "backend-test"}, context.allocator)
	defer destroy_compose_run_options(&opt_ep)
	testing.expect(t, ok_ep, "parse --entrypoint only")
	argv_ep, aerr3, aok3 := build_service_oneoff_run_args(&proj, svc, &opt_ep, def_name, false, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer destroy_compose_string_list(&argv_ep, context.allocator)
	defer delete(aerr3)
	testing.expect(t, aok3 && has_pair(argv_ep[:], "--entrypoint", "/bin/ash") && !has_token(argv_ep[:], "default-cmd"), "--entrypoint without CLI cmd clears service cmd")
}

@(test)
test_compose_config_yaml_name_scalar_quoting :: proc(t: ^testing.T) {
	// 1. Direct checks for yaml_scalar_needs_quoting
	plain_names := []string{
		"alabs-local",
		"demo_1",
		"my-project",
		"app123",
		"v1.2.3",
	}
	for name in plain_names {
		testing.expectf(t, !yaml_scalar_needs_quoting(name), "expected plain scalar without quotes: %q", name)
	}

	quoted_names := []string{
		"",
		"my project",
		" lead",
		"trail ",
		"a\tb",
		"a\nb",
		"-proj",
		"-",
		"foo:bar",
		"foo#bar",
		"{a}",
		"[a]",
		"a,b",
		"&anchor",
		"*alias",
		"?key",
		"|block",
		">fold",
		"!tag",
		"%dir",
		"@at",
		"`tick",
		"a\"b",
		"a'b",
		"a\\b",
		"true",
		"True",
		"FALSE",
		"yes",
		"No",
		"on",
		"OFF",
		"y",
		"n",
		"null",
		"Null",
		"~",
		".inf",
		"+.inf",
		"-.inf",
		".NaN",
		"---",
		"...",
		"0",
		"123",
		"+42",
		"3.14",
		".5",
		"1e5",
		"1.2e-3",
		"0x1f",
		"0o755",
		"0b101",
		"1_000",
	}
	for name in quoted_names {
		testing.expectf(t, yaml_scalar_needs_quoting(name), "expected scalar to require quotes: %q", name)
	}

	// 2. End-to-end compose config YAML rendering for plain project names
	for name in plain_names {
		proj := Compose_Project{name = name}
		rendered := render_compose_config_yaml(&proj, context.allocator)
		defer delete(rendered)

		expected_prefix := fmt.aprintf("name: %s\n", name, allocator = context.allocator)
		defer delete(expected_prefix)
		testing.expectf(t, strings.has_prefix(rendered, expected_prefix), "plain name %q rendered as: %q", name, rendered)

		reparsed, rerr, rok := yaml_parse(rendered, context.allocator)
		defer yaml_node_destroy(&reparsed, context.allocator)
		defer delete(rerr)
		testing.expectf(t, rok, "plain rendered YAML for %q failed to parse: %s", name, rerr)
		name_n, has_name := yaml_map_get(&reparsed, "name")
		testing.expectf(t, has_name && name_n.kind == .Scalar && name_n.scalar == name, "reparsed plain name mismatch for %q", name)
	}

	// 3. End-to-end compose config YAML rendering for special/reserved names (must remain quoted)
	special_cases := []struct {
		name:     string,
		expected: string,
	}{
		{name = "my project", expected = "name: \"my project\"\n"},
		{name = "foo:bar", expected = "name: \"foo:bar\"\n"},
		{name = "true", expected = "name: \"true\"\n"},
		{name = "null", expected = "name: \"null\"\n"},
		{name = "123", expected = "name: \"123\"\n"},
		{name = "", expected = "name: \"\"\n"},
		{name = "-leading", expected = "name: \"-leading\"\n"},
	}
	for tc in special_cases {
		proj := Compose_Project{name = tc.name}
		rendered := render_compose_config_yaml(&proj, context.allocator)
		defer delete(rendered)

		testing.expectf(t, strings.has_prefix(rendered, tc.expected), "special name %q expected prefix %q, got %q", tc.name, tc.expected, rendered)

		reparsed, rerr, rok := yaml_parse(rendered, context.allocator)
		defer yaml_node_destroy(&reparsed, context.allocator)
		defer delete(rerr)
		testing.expectf(t, rok, "quoted rendered YAML for %q failed to parse: %s", tc.name, rerr)
		name_n, has_name := yaml_map_get(&reparsed, "name")
		testing.expectf(t, has_name && name_n.kind == .Scalar && name_n.scalar == tc.name, "reparsed quoted name mismatch for %q", tc.name)
	}
}

@(test)
test_compose_dotenv_profiles_and_precedence :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar-compose-dotenv-profiles-test-%d", os.get_pid(), allocator = context.allocator)
	defer delete(tmp_dir)
	_ = os.remove_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)
	testing.expect(t, os.make_directory_all(tmp_dir) == nil, "mkdir tmp")

	compose_yaml := `
services:
  postgres:
    image: postgres:16
  backend:
    image: alpine:3.21
  traefik:
    image: traefik:v3
    profiles:
      - traefik
  debugger:
    image: alpine:3.21
    profiles:
      - debug
  runner:
    image: alpine:3.21
    profiles:
      - test
`
	compose_path := join_dir_file(tmp_dir, "compose.yml", context.allocator)
	defer delete(compose_path)
	testing.expect(t, os.write_entire_file(compose_path, transmute([]u8)compose_yaml) == nil, "write compose.yml")

	dotenv_path := join_dir_file(tmp_dir, ".env", context.allocator)
	defer delete(dotenv_path)
	testing.expect(
		t,
		os.write_entire_file(dotenv_path, transmute([]u8)string("COMPOSE_PROJECT_NAME=alabs-local\nCOMPOSE_PROFILES=traefik\n")) == nil,
		"write .env",
	)

	multi_env_path := join_dir_file(tmp_dir, "multi.env", context.allocator)
	defer delete(multi_env_path)
	testing.expect(
		t,
		os.write_entire_file(multi_env_path, transmute([]u8)string("COMPOSE_PROJECT_NAME=alabs-local\nCOMPOSE_PROFILES=traefik, debug\n")) == nil,
		"write multi.env",
	)

	no_env_lookup :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		return "", false
	}
	host_test_lookup :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		if key == "COMPOSE_PROFILES" {
			return strings.clone("test", allocator), true
		}
		return "", false
	}
	host_empty_lookup :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		if key == "COMPOSE_PROFILES" {
			return strings.clone("", allocator), true
		}
		return "", false
	}

	run_cfg :: proc(
		args: []string,
		cwd: string,
		lookup: proc(key: string, allocator := context.allocator) -> (string, bool),
	) -> (
		code: int,
		stdout_s: string,
		stderr_s: string,
	) {
		gopts, gok := parse_compose_global_args(args, context.allocator)
		defer destroy_compose_global_options(&gopts)
		if !gok {
			return -1, "", ""
		}
		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)
		c := run_compose_config_with_lookup(gopts, cwd, lookup, &out_b, &err_b, context.allocator)
		return c, strings.clone(strings.to_string(out_b), context.allocator), strings.clone(strings.to_string(err_b), context.allocator)
	}

	// 1. Single profile from .env applies to `compose config --services` and `compose config`
	code1, out1, err1 := run_cfg([]string{"config", "--services"}, tmp_dir, no_env_lookup)
	defer delete(out1)
	defer delete(err1)
	testing.expect_value(t, code1, 0)
	testing.expect_value(t, err1, "")
	testing.expect_value(t, out1, "postgres\nbackend\ntraefik\n")

	code1y, out1y, err1y := run_cfg([]string{"config"}, tmp_dir, no_env_lookup)
	defer delete(out1y)
	defer delete(err1y)
	testing.expect_value(t, code1y, 0)
	testing.expect_value(t, err1y, "")
	testing.expect(t, strings.contains(out1y, "name: alabs-local\n"), ".env COMPOSE_PROJECT_NAME applied")
	testing.expect(t, strings.contains(out1y, "  traefik:\n"), ".env COMPOSE_PROFILES includes traefik in YAML")
	testing.expect(t, !strings.contains(out1y, "  debugger:\n"), ".env COMPOSE_PROFILES omits debugger in YAML")

	// 2. Comma-separated profiles from --env-file apply to `compose config --services`
	code2, out2, err2 := run_cfg([]string{"--env-file", "multi.env", "config", "--services"}, tmp_dir, no_env_lookup)
	defer delete(out2)
	defer delete(err2)
	testing.expect_value(t, code2, 0)
	testing.expect_value(t, err2, "")
	testing.expect_value(t, out2, "postgres\nbackend\ntraefik\ndebugger\n")

	// 3. Host COMPOSE_PROFILES overrides .env COMPOSE_PROFILES
	code3, out3, err3 := run_cfg([]string{"config", "--services"}, tmp_dir, host_test_lookup)
	defer delete(out3)
	defer delete(err3)
	testing.expect_value(t, code3, 0)
	testing.expect_value(t, err3, "")
	testing.expect_value(t, out3, "postgres\nbackend\nrunner\n")

	// 4. Explicitly empty host COMPOSE_PROFILES="" overrides .env COMPOSE_PROFILES
	code4, out4, err4 := run_cfg([]string{"config", "--services"}, tmp_dir, host_empty_lookup)
	defer delete(out4)
	defer delete(err4)
	testing.expect_value(t, code4, 0)
	testing.expect_value(t, err4, "")
	testing.expect_value(t, out4, "postgres\nbackend\n")

	// 5. CLI --profile combines additively with .env COMPOSE_PROFILES
	code5, out5, err5 := run_cfg([]string{"--profile", "debug", "config", "--services"}, tmp_dir, no_env_lookup)
	defer delete(out5)
	defer delete(err5)
	testing.expect_value(t, code5, 0)
	testing.expect_value(t, err5, "")
	testing.expect_value(t, out5, "postgres\nbackend\ntraefik\ndebugger\n")

	// 6. CLI --profile combines additively with host COMPOSE_PROFILES (still overriding .env)
	code6, out6, err6 := run_cfg([]string{"--profile", "debug", "config", "--services"}, tmp_dir, host_test_lookup)
	defer delete(out6)
	defer delete(err6)
	testing.expect_value(t, code6, 0)
	testing.expect_value(t, err6, "")
	testing.expect_value(t, out6, "postgres\nbackend\ndebugger\nrunner\n")
}

@(test)
test_compose_config_invalid_flag_exit_and_stderr :: proc(t: ^testing.T) {
	no_env_lookup :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		return "", false
	}

	Invalid_Case :: struct {
		args:         []string,
		expected_opt: string,
	}
	cases := []Invalid_Case{
		{args = []string{"config", "--bogus"}, expected_opt = "--bogus"},
		{args = []string{"config", "--bogus=1"}, expected_opt = "--bogus=1"},
		{args = []string{"config", "--services", "--bogus"}, expected_opt = "--bogus"},
		{args = []string{"config", "--bogus", "--help"}, expected_opt = "--bogus"},
		{args = []string{"config", "--format", "xml"}, expected_opt = "--format must be 'yaml' or 'json'"},
		{args = []string{"config", "--format=toml"}, expected_opt = "--format must be 'yaml' or 'json'"},
		{args = []string{"config", "--format"}, expected_opt = "--format requires 'yaml' or 'json'"},
		{args = []string{"config", "--services=true"}, expected_opt = "--services=true"},
		{args = []string{"-p", "demo", "--profile", "test", "config", "--format", "xml"}, expected_opt = "--format must be 'yaml' or 'json'"},
	}
	for tc in cases {
		gopts, gok := parse_compose_global_args(tc.args, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "global args parse")
		testing.expect_value(t, gopts.subcommand, "config")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, ".", no_env_lookup, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 2)
		testing.expect_value(t, strings.to_string(out_b), "")

		expected_err := fmt.aprintf("error: invalid compose config option '%s'\n", tc.expected_opt, allocator = context.allocator)
		defer delete(expected_err)
		err_s := strings.to_string(err_b)
		testing.expectf(t, strings.contains(err_s, expected_err), "stderr should contain %q, got %q", expected_err, err_s)
		testing.expectf(t, strings.contains(err_s, "Usage: dokar compose config"), "stderr should contain usage, got %q", err_s)
	}

	// -h / --help keeps usage on stdout with exit 0 and empty stderr
	for help_flag in ([]string{"-h", "--help"}) {
		gopts, gok := parse_compose_global_args([]string{"config", help_flag}, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "global help args parse")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, ".", no_env_lookup, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 0)
		testing.expect(t, strings.contains(strings.to_string(out_b), "Usage: dokar compose config"), "help usage written to stdout")
		testing.expect_value(t, strings.to_string(err_b), "")
	}

	// Unknown global flag before config is also rejected
	g_bad, g_bad_ok := parse_compose_global_args([]string{"--format", "json", "config"}, context.allocator)
	defer destroy_compose_global_options(&g_bad)
	testing.expect(t, !g_bad_ok, "unknown global compose flag rejected")
	testing.expect_value(t, g_bad.err_msg, "--format")
}

@(test)
test_compose_build_and_exec_invalid_first_flag_no_double_free :: proc(t: ^testing.T) {
	// Regression test for exit 134 malloc double-free when an unknown first flag is passed
	// to `dokar compose build` (and the same pattern in `dokar compose exec`).
	bad_build_cases := [?][]string{
		{"--bogus"},
		{"--foo"},
		{"-z"},
		{"--unknown"},
		{"--no-cache", "--bogus"},
		{"--progress"},
		{"--progress=json"},
		{"--build-arg"},
	}
	for args in bad_build_cases {
		opts, ok := parse_compose_build_args(args, context.allocator)
		defer {
			delete(opts.build_args)
			delete(opts.services)
		}
		testing.expect(t, !ok, "invalid compose build args must return ok=false")
		testing.expect(t, opts.build_args == nil && opts.services == nil, "failed parse must nil freed arrays to prevent double-free")
	}

	bad_exec_cases := [?][]string{
		{"--bogus", "svc", "sh"},
		{"-z"},
		{"--user"},
		{"svc"},
	}
	for args in bad_exec_cases {
		opts, ok := parse_compose_exec_args(args, context.allocator)
		defer {
			delete(opts.envs)
			delete(opts.env_files)
		}
		testing.expect(t, !ok, "invalid compose exec args must return ok=false")
		testing.expect(t, opts.envs == nil && opts.env_files == nil, "failed exec parse must nil freed arrays to prevent double-free")
	}
}

@(test)
test_compose_sibling_arg_parsers_unknown_first_flag_teardown :: proc(t: ^testing.T) {
	// Exercise unknown first flags and valid-then-unknown flags across all sibling compose arg parsers
	// to guarantee zero double-frees and zero leaks under Odin's tracking allocator.
	unknown_cases := [?][]string{
		{"--bogus"},
		{"-z"},
		{"--unknown=1"},
	}

	for args in unknown_cases {
		g, gok := parse_compose_global_args(args, context.allocator)
		defer destroy_compose_global_options(&g)
		testing.expect(t, !gok, "global unknown first flag rejected")

		u, uok := parse_compose_up_args(args, context.allocator)
		defer delete(u.services)
		testing.expect(t, !uok && u.services == nil, "up unknown first flag rejected cleanly")

		d, dok := parse_compose_down_args(args)
		testing.expect(t, !dok && len(d.err_msg) > 0, "down unknown first flag rejected cleanly")

		p, pok := parse_compose_ps_args(args, context.allocator)
		defer delete(p.services)
		testing.expect(t, !pok && p.services == nil, "ps unknown first flag rejected cleanly")

		l, lok := parse_compose_logs_args(args, context.allocator)
		defer delete(l.services)
		testing.expect(t, !lok && l.services == nil, "logs unknown first flag rejected cleanly")

		lc, lcok := parse_compose_lifecycle_args(args, true, true, context.allocator)
		defer delete(lc.services)
		testing.expect(t, !lcok && lc.services == nil, "lifecycle unknown first flag rejected cleanly")

		r, rok := parse_compose_run_args(args, context.allocator)
		defer destroy_compose_run_options(&r)
		testing.expect(t, !rok && r.envs == nil && r.volumes == nil && r.ports == nil && r.labels == nil, "run unknown first flag rejected cleanly")

		pl, plok := parse_compose_pull_args(args, context.allocator)
		defer destroy_compose_pull_options(&pl)
		testing.expect(t, !plok && pl.services == nil, "pull unknown first flag rejected cleanly")

		cfg, cfgok := parse_compose_config_args(args)
		testing.expect(t, !cfgok && len(cfg.err_msg) > 0, "config unknown first flag rejected cleanly")

		ver, verok := parse_compose_version_args(args)
		testing.expect(t, !verok && len(ver.err_msg) > 0, "version unknown first flag rejected cleanly")
	}

	// Valid flag followed by unknown flag (also exercises populated slices before failure)
	{
		u, uok := parse_compose_up_args([]string{"-d", "web", "--bogus"}, context.allocator)
		defer delete(u.services)
		testing.expect(t, !uok && u.services == nil, "up valid-then-unknown tears down cleanly")

		r, rok := parse_compose_run_args([]string{"-e", "A=1", "-v", "/a:/b", "-p", "80:80", "-l", "k=v", "--bogus", "web"}, context.allocator)
		defer destroy_compose_run_options(&r)
		testing.expect(t, !rok && r.envs == nil && r.volumes == nil && r.ports == nil && r.labels == nil, "run valid-then-unknown tears down cleanly")

		pl, plok := parse_compose_pull_args([]string{"-q", "web", "--bogus"}, context.allocator)
		defer destroy_compose_pull_options(&pl)
		testing.expect(t, !plok && pl.services == nil, "pull valid-then-unknown tears down cleanly")

		b, bok := parse_compose_build_args([]string{"--no-cache", "--build-arg", "A=1", "web", "--bogus"}, context.allocator)
		defer {
			delete(b.build_args)
			delete(b.services)
		}
		testing.expect(t, !bok && b.build_args == nil && b.services == nil, "build valid-then-unknown tears down cleanly")

		ex, eok := parse_compose_exec_args([]string{"-e", "A=1", "--env-file", ".env", "--bogus", "web", "sh"}, context.allocator)
		defer {
			delete(ex.envs)
			delete(ex.env_files)
		}
		testing.expect(t, !eok && ex.envs == nil && ex.env_files == nil, "exec valid-then-unknown tears down cleanly")
	}
}

@(test)
test_compose_config_format_json_and_yaml_with_profiles :: proc(t: ^testing.T) {
	tmp_dir := fmt.aprintf("/tmp/dokar-compose-config-json-test-%d", os.get_pid(), allocator = context.allocator)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	_ = os.remove_all(tmp_dir)
	testing.expect(t, os.make_directory_all(tmp_dir) == nil, "mkdir tmp_dir")

	yaml_src := `name: jsondemo
services:
  web:
    image: nginx:1.27-alpine
    build:
      context: ./web
      dockerfile: Dockerfile.prod
      target: runtime
      args:
        APP_ENV: prod
        EMPTY_ARG:
    entrypoint: ["/bin/sh", "-c"]
    command: ["nginx -g 'daemon off;'"]
    working_dir: /srv/app
    user: "1000:1000"
    hostname: web-host
    restart: unless-stopped
    environment:
      PORT: "8080"
      PASSTHROUGH:
    ports:
      - "127.0.0.1:8080:80/tcp"
    volumes:
      - data_vol:/var/lib/data
      - ./html:/usr/share/nginx/html:ro
    tmpfs:
      - /tmp
    extra_hosts:
      - "api.internal:10.0.0.2"
    depends_on:
      db:
        condition: service_healthy
    labels:
      com.example.role: "frontend"
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://localhost/"]
      interval: 10s
      timeout: 3s
      retries: 3
      start_period: 5s
    networks:
      appnet:
        aliases:
          - web.local
  db:
    image: postgres:16-alpine
    volumes:
      - data_vol:/var/lib/postgresql/data
    networks:
      - appnet
  debug:
    image: alpine:3.21
    profiles:
      - debug
    command: ["sleep", "3600"]
networks:
  appnet: {}
volumes:
  data_vol: {}
`
	compose_path := join_dir_file(tmp_dir, "compose.yaml", context.allocator)
	defer delete(compose_path)
	testing.expect(t, os.write_entire_file(compose_path, transmute([]u8)yaml_src) == nil, "write compose.yaml")

	no_env :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		return "", false
	}

	// 1. Default profile (no debug): --format json emits valid JSON with web+db and excludes debug.
	{
		gopts, gok := parse_compose_global_args([]string{"config", "--format", "json"}, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "parse global args for config --format json")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, tmp_dir, no_env, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 0)
		testing.expect_value(t, strings.to_string(err_b), "")

		raw_json := strings.to_string(out_b)
		val, jerr := json.parse(transmute([]u8)raw_json, parse_integers = true, allocator = context.allocator)
		testing.expectf(t, jerr == .None, "config --format json must emit valid JSON, err=%v, output:\n%s", jerr, raw_json)
		defer json.destroy_value(val, context.allocator)

		root, is_obj := val.(json.Object)
		testing.expect(t, is_obj, "JSON root must be an object")
		testing.expect_value(t, root["name"].(json.String), "jsondemo")

		services := root["services"].(json.Object)
		_, has_web := services["web"]
		_, has_db := services["db"]
		_, has_debug := services["debug"]
		testing.expect(t, has_web, "web service present in JSON")
		testing.expect(t, has_db, "db service present in JSON")
		testing.expect(t, !has_debug, "profiled debug service excluded when profile inactive")

		web := services["web"].(json.Object)
		testing.expect_value(t, web["image"].(json.String), "nginx:1.27-alpine")
		testing.expect_value(t, web["working_dir"].(json.String), "/srv/app")
		testing.expect_value(t, web["user"].(json.String), "1000:1000")
		testing.expect_value(t, web["hostname"].(json.String), "web-host")
		testing.expect_value(t, web["restart"].(json.String), "unless-stopped")

		build_obj := web["build"].(json.Object)
		testing.expect_value(t, build_obj["dockerfile"].(json.String), "Dockerfile.prod")
		testing.expect_value(t, build_obj["target"].(json.String), "runtime")
		bargs := build_obj["args"].(json.Object)
		testing.expect_value(t, bargs["APP_ENV"].(json.String), "prod")
		_, empty_arg_null := bargs["EMPTY_ARG"].(json.Null)
		testing.expect(t, empty_arg_null, "unset build arg rendered as null")

		ep := web["entrypoint"].(json.Array)
		testing.expect_value(t, len(ep), 2)
		cmd := web["command"].(json.Array)
		testing.expect_value(t, len(cmd), 1)

		env_obj := web["environment"].(json.Object)
		testing.expect_value(t, env_obj["PORT"].(json.String), "8080")
		_, pass_null := env_obj["PASSTHROUGH"].(json.Null)
		testing.expect(t, pass_null, "unset environment var rendered as null")

		ports := web["ports"].(json.Array)
		testing.expect_value(t, len(ports), 1)
		p0 := ports[0].(json.Object)
		testing.expect_value(t, p0["host_ip"].(json.String), "127.0.0.1")
		testing.expect_value(t, p0["published"].(json.String), "8080")
		testing.expect_value(t, p0["target"].(json.Integer), 80)
		testing.expect_value(t, p0["protocol"].(json.String), "tcp")

		vols := web["volumes"].(json.Array)
		testing.expect_value(t, len(vols), 2)
		testing.expect_value(t, vols[0].(json.Object)["type"].(json.String), "volume")
		testing.expect_value(t, vols[1].(json.Object)["type"].(json.String), "bind")
		testing.expect_value(t, vols[1].(json.Object)["read_only"].(json.Boolean), true)

		testing.expect_value(t, len(web["tmpfs"].(json.Array)), 1)
		testing.expect_value(t, len(web["extra_hosts"].(json.Array)), 1)

		deps := web["depends_on"].(json.Object)
		db_dep := deps["db"].(json.Object)
		testing.expect_value(t, db_dep["condition"].(json.String), "service_healthy")

		labels := web["labels"].(json.Object)
		testing.expect_value(t, labels["com.example.role"].(json.String), "frontend")

		hc := web["healthcheck"].(json.Object)
		testing.expect_value(t, hc["interval"].(json.String), "10s")
		testing.expect_value(t, hc["timeout"].(json.String), "3s")
		testing.expect_value(t, hc["retries"].(json.Integer), 3)
		testing.expect_value(t, hc["start_period"].(json.String), "5s")

		top_nets := root["networks"].(json.Object)
		_, has_appnet := top_nets["appnet"]
		testing.expect(t, has_appnet, "top-level networks contains appnet")
		top_vols := root["volumes"].(json.Object)
		_, has_datavol := top_vols["data_vol"]
		testing.expect(t, has_datavol, "top-level volumes contains data_vol")
	}

	// 2. With --profile debug and --format=json: debug service is included with profiles array.
	{
		gopts, gok := parse_compose_global_args([]string{"--profile", "debug", "config", "--format=json"}, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "parse global args for --profile debug config --format=json")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, tmp_dir, no_env, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 0)
		testing.expect_value(t, strings.to_string(err_b), "")

		val, jerr := json.parse(transmute([]u8)strings.to_string(out_b), allocator = context.allocator)
		testing.expectf(t, jerr == .None, "profiled JSON parse err=%v", jerr)
		defer json.destroy_value(val, context.allocator)

		services := val.(json.Object)["services"].(json.Object)
		dbg, has_debug := services["debug"]
		testing.expect(t, has_debug, "debug service included when --profile debug active")
		dbg_profiles := dbg.(json.Object)["profiles"].(json.Array)
		testing.expect_value(t, len(dbg_profiles), 1)
		testing.expect_value(t, dbg_profiles[0].(json.String), "debug")
	}

	// 3. Explicit --format yaml outputs YAML.
	{
		gopts, gok := parse_compose_global_args([]string{"config", "--format", "yaml"}, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "parse global args for config --format yaml")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, tmp_dir, no_env, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 0)
		testing.expect_value(t, strings.to_string(err_b), "")
		testing.expect(t, strings.has_prefix(strings.to_string(out_b), "name: jsondemo\n"), "explicit --format yaml emits YAML")
	}
}

@(test)
test_compose_pull_args_planning_dedup_profiles_and_parallel :: proc(t: ^testing.T) {
	// 1. CLI option parsing
	{
		p1, ok1 := parse_compose_pull_args([]string{}, context.allocator)
		defer destroy_compose_pull_options(&p1)
		testing.expect(t, ok1 && p1.policy == "always" && !p1.quiet && !p1.ignore_pull_failures && !p1.include_deps, "default pull options")

		p2, ok2 := parse_compose_pull_args([]string{"-q", "--ignore-pull-failures", "--include-deps", "--policy", "missing", "web", "db"}, context.allocator)
		defer destroy_compose_pull_options(&p2)
		testing.expect(t, ok2 && p2.quiet && p2.ignore_pull_failures && p2.include_deps && p2.policy == "missing", "all pull flags parsed")
		testing.expect_value(t, len(p2.services), 2)
		testing.expect_value(t, p2.services[0], "web")
		testing.expect_value(t, p2.services[1], "db")

		p3, ok3 := parse_compose_pull_args([]string{"--policy=always", "--quiet=true"}, context.allocator)
		defer destroy_compose_pull_options(&p3)
		testing.expect(t, ok3 && p3.policy == "always" && p3.quiet, "inline= pull flags parsed")

		ph, okh := parse_compose_pull_args([]string{"-h"}, context.allocator)
		defer destroy_compose_pull_options(&ph)
		testing.expect(t, okh && ph.show_help && ph.services == nil, "help flag returns show_help with nil services")

		for bad in ([?][]string{{"--policy", "never"}, {"--policy"}, {"--policy=bad"}, {"--quiet=nope"}, {"--bogus"}}) {
			pb, okb := parse_compose_pull_args(bad, context.allocator)
			defer destroy_compose_pull_options(&pb)
			testing.expect(t, !okb && pb.services == nil, "invalid pull args rejected with nil services")
		}
	}

	// 2. Target-image resolution, build-only skipping, canonical deduplication, profiles, --include-deps, and --policy missing
	tmp_dir := fmt.aprintf("/tmp/dokar-compose-pull-plan-test-%d", os.get_pid(), allocator = context.allocator)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir)
	}
	_ = os.remove_all(tmp_dir)
	testing.expect(t, os.make_directory_all(tmp_dir) == nil, "mkdir tmp_dir")

	compose_yaml := `name: pulldemo
services:
  web:
    image: alpine:3.21
    depends_on:
      - cache
  worker:
    image: docker.io/library/alpine:3.21
  builder:
    build: ./app
  localonly:
    image: custom/local:dev
    pull_policy: never
  cache:
    image: redis:7-alpine
    profiles:
      - extras
  metrics:
    image: prom/prometheus:v2.50.0
    profiles:
      - extras
`
	compose_path := join_dir_file(tmp_dir, "compose.yaml", context.allocator)
	defer delete(compose_path)
	testing.expect(t, os.write_entire_file(compose_path, transmute([]u8)compose_yaml) == nil, "write compose.yaml")
	dotenv_path := join_dir_file(tmp_dir, ".env", context.allocator)
	defer delete(dotenv_path)
	testing.expect(t, os.write_entire_file(dotenv_path, transmute([]u8)string("COMPOSE_PROFILES=extras\n")) == nil, "write .env")

	no_env :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		return "", false
	}

	proj, perr, pok := load_compose_project(nil, nil, "", "", tmp_dir, no_env, context.allocator)
	defer destroy_compose_project(&proj, context.allocator)
	defer delete(perr)
	testing.expectf(t, pok, "load_compose_project failed: %s", perr)

	// 2a. No active profiles, no --include-deps: only web+worker match -> 1 deduplicated job (alpine:3.21); builder & localonly skipped.
	{
		order, oerr, ook := compose_resolve_service_order(&proj, nil, nil, true, context.allocator)
		defer delete(order)
		defer delete(oerr)
		testing.expectf(t, ook, "resolve order: %s", oerr)

		jobs := plan_compose_pull_jobs(&proj, order, "always", nil, nil, context.allocator)
		defer destroy_compose_pull_jobs(&jobs, context.allocator)
		testing.expect_value(t, len(jobs), 1)
		testing.expect_value(t, jobs[0].image_ref, "alpine:3.21")
		testing.expect_value(t, jobs[0].service_name, "web")
		testing.expect_value(t, len(jobs[0].dup_service_idxs), 1)
		testing.expect_value(t, proj.services[jobs[0].dup_service_idxs[0]].name, "worker")
	}

	// 2b. Active profiles from .env COMPOSE_PROFILES=extras: alpine:3.21 (dedup web+worker), redis:7-alpine, prom/prometheus:v2.50.0.
	{
		profiles := collect_active_profiles_with_lookup(nil, no_env, proj.dotenv_compose_profiles, context.allocator)
		defer destroy_compose_string_list(&profiles, context.allocator)
		order, oerr, ook := compose_resolve_service_order(&proj, nil, profiles[:], true, context.allocator)
		defer delete(order)
		defer delete(oerr)
		testing.expectf(t, ook, "resolve profiled order: %s", oerr)

		jobs := plan_compose_pull_jobs(&proj, order, "always", nil, nil, context.allocator)
		defer destroy_compose_pull_jobs(&jobs, context.allocator)
		testing.expect_value(t, len(jobs), 3)

		// 2c. --policy missing skips images already present locally
		exists_alpine :: proc(_: rawptr, img: string) -> bool {
			return img == "alpine:3.21" || img == "docker.io/library/alpine:3.21"
		}
		missing_jobs := plan_compose_pull_jobs(&proj, order, "missing", exists_alpine, nil, context.allocator)
		defer destroy_compose_pull_jobs(&missing_jobs, context.allocator)
		testing.expect_value(t, len(missing_jobs), 2)
		testing.expect_value(t, missing_jobs[0].image_ref, "redis:7-alpine")
		testing.expect_value(t, missing_jobs[1].image_ref, "prom/prometheus:v2.50.0")

		// 3. Parallel pull execution with fault isolation
		Mock_Pull_Ctx :: struct {
			mu:         sync.Mutex,
			active:     int,
			max_active: int,
			called:     int,
		}
		mock_exec :: proc(
			ud: rawptr,
			job_idx: int,
			job: ^Compose_Pull_Job,
			stop_flag: ^bool,
			allocator: mem.Allocator,
		) -> (int, string) {
			_ = job_idx
			_ = stop_flag
			ctx := (^Mock_Pull_Ctx)(ud)
			sync.mutex_lock(&ctx.mu)
			ctx.active += 1
			ctx.called += 1
			if ctx.active > ctx.max_active {
				ctx.max_active = ctx.active
			}
			sync.mutex_unlock(&ctx.mu)

			time.sleep(15 * time.Millisecond)

			sync.mutex_lock(&ctx.mu)
			ctx.active -= 1
			sync.mutex_unlock(&ctx.mu)

			if strings.has_suffix(job.canonical_key, "/library/alpine:3.21") {
				return 1, strings.clone("registry unavailable", allocator)
			}
			return 0, ""
		}
		mock_ctx := Mock_Pull_Ctx{}
		pres := compose_run_parallel_pulls(&proj, jobs[:], mock_exec, &mock_ctx, true, true, nil, no_env, context.allocator)
		defer destroy_compose_parallel_pull_result(&pres, context.allocator)

		testing.expect_value(t, mock_ctx.called, 3)
		testing.expect(t, pres.effective_workers >= 2, "distinct pull jobs run with bounded worker pool >= 2")
		testing.expect(t, pres.any_failed, "failed pull recorded")
		testing.expect_value(t, len(pres.failed_images), 1)
		testing.expect(t, pres.failed_images[0] == "alpine:3.21" || pres.failed_images[0] == "docker.io/library/alpine:3.21", "failed image is the deduplicated alpine ref")
		// Both web and duplicate worker should be attributed to the failed deduplicated image
		testing.expect_value(t, len(pres.failed_services), 2)
		// Independent jobs must still succeed (fault isolation)
		passed_count := 0
		failed_count := 0
		for c in pres.exit_codes {
			if c == 0 do passed_count += 1
			else do failed_count += 1
		}
		testing.expect_value(t, failed_count, 1)
		testing.expect_value(t, passed_count, 2)
	}

	// 2d. Explicit service "web" with --include-deps=false vs --include-deps=true
	{
		order_nodeps, e1, ok1 := compose_resolve_service_order(&proj, []string{"web"}, nil, true, context.allocator)
		defer delete(order_nodeps)
		defer delete(e1)
		testing.expect(t, ok1, "web without deps")
		jobs_nodeps := plan_compose_pull_jobs(&proj, order_nodeps, "always", nil, nil, context.allocator)
		defer destroy_compose_pull_jobs(&jobs_nodeps, context.allocator)
		testing.expect_value(t, len(jobs_nodeps), 1)
		testing.expect_value(t, jobs_nodeps[0].image_ref, "alpine:3.21")

		order_deps, e2, ok2 := compose_resolve_service_order(&proj, []string{"web"}, nil, false, context.allocator)
		defer delete(order_deps)
		defer delete(e2)
		testing.expect(t, ok2, "web with --include-deps")
		jobs_deps := plan_compose_pull_jobs(&proj, order_deps, "always", nil, nil, context.allocator)
		defer destroy_compose_pull_jobs(&jobs_deps, context.allocator)
		testing.expect_value(t, len(jobs_deps), 2)
		testing.expect_value(t, jobs_deps[0].image_ref, "redis:7-alpine")
		testing.expect_value(t, jobs_deps[1].image_ref, "alpine:3.21")
	}
}

@(test)
test_compose_config_argv0_shim_help_error_and_clean_normal_output :: proc(t: ^testing.T) {
	defer set_cli_prog_name_thread_override("")

	no_env_lookup :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		return "", false
	}

	// 1. Under "docker" shim: invalid flag writes Usage: docker compose config to stderr WITHOUT shim notice.
	set_cli_prog_name_thread_override("/Users/alice/.local/bin/docker")
	{
		gopts, gok := parse_compose_global_args([]string{"config", "--bogus"}, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "parse global args")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, ".", no_env_lookup, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 2)
		testing.expect_value(t, strings.to_string(out_b), "")
		err_s := strings.to_string(err_b)
		testing.expect(t, strings.contains(err_s, "Usage: docker compose config"), "stderr usage uses docker")
		testing.expect(t, !strings.contains(err_s, "convenience CLI shim"), "stderr error omits shim notice")
	}

	// 2. Under "docker" shim: --help writes Usage: docker compose config AND shim notice to stdout.
	{
		gopts, gok := parse_compose_global_args([]string{"config", "--help"}, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "parse global args")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, ".", no_env_lookup, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 0)
		testing.expect_value(t, strings.to_string(err_b), "")
		out_s := strings.to_string(out_b)
		testing.expect(t, strings.contains(out_s, "Usage: docker compose config"), "stdout help uses docker")
		testing.expect(t, strings.contains(out_s, "Note: 'docker' is a convenience CLI shim for dokar (daemonless)."), "stdout help includes shim notice")
	}

	// 3. Under "docker" shim: normal compose config --services execution emits ZERO shim notice.
	{
		tmp_file := "/tmp/dokar_test_compose_shim_clean.yml"
		yaml := "services:\n  api:\n    image: alpine:3.21\n"
		werr := os.write_entire_file(tmp_file, transmute([]u8)yaml)
		testing.expect(t, werr == nil, "write temp compose file")
		defer _ = os.remove(tmp_file)

		gopts, gok := parse_compose_global_args([]string{"-f", tmp_file, "config", "--services"}, context.allocator)
		defer destroy_compose_global_options(&gopts)
		testing.expect(t, gok, "parse global args")

		out_b := strings.builder_make(context.allocator)
		err_b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out_b)
		defer strings.builder_destroy(&err_b)

		code := run_compose_config_with_lookup(gopts, "/tmp", no_env_lookup, &out_b, &err_b, context.allocator)
		testing.expect_value(t, code, 0)
		testing.expect_value(t, strings.to_string(err_b), "")
		testing.expect_value(t, strings.to_string(out_b), "api\n")
	}
}

@(test)
test_compose_platform_amd64_normalization_and_forwarding :: proc(t: ^testing.T) {
	dotenv := make(map[string]string, 2, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)
	yaml := `
services:
  web:
    image: myapp:amd64
    build:
      context: .
    platform: linux/amd64
  worker:
    image: alpine:3.21
    platform: x86_64
`
	proj, perr, pok := parse_compose_documents([]string{yaml}, []string{"/tmp/proj"}, []string{"/tmp/proj/compose.yml"}, "demo", "/tmp/proj", dotenv, nil, context.allocator)
	defer delete(perr)
	defer destroy_compose_project(&proj)
	testing.expectf(t, pok, "compose yaml with linux/amd64 and x86_64 alias must parse: %s", perr)
	testing.expect_value(t, len(proj.services), 2)
	testing.expect_value(t, proj.services[0].platform, "linux/amd64")
	testing.expect_value(t, proj.services[1].platform, "linux/amd64")

	// Verify build_service_build_args forwards --platform linux/amd64.
	bargv, berr, bok := build_service_build_args(&proj, &proj.services[0], false, nil)
	defer delete(berr)
	defer destroy_compose_string_list(&bargv)
	testing.expectf(t, bok, "build_service_build_args failed: %s", berr)
	found_build_plat := false
	for i := 0; i + 1 < len(bargv); i += 1 {
		if bargv[i] == "--platform" && bargv[i + 1] == "linux/amd64" {
			found_build_plat = true
			break
		}
	}
	testing.expect(t, found_build_plat, "compose build argv must forward --platform linux/amd64")

	// Verify build_service_run_args forwards --platform linux/amd64.
	rargv, rerr, rok := build_service_run_args(&proj, &proj.services[1], COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer delete(rerr)
	defer destroy_compose_string_list(&rargv)
	testing.expectf(t, rok, "build_service_run_args failed: %s", rerr)
	found_run_plat := false
	for i := 0; i + 1 < len(rargv); i += 1 {
		if rargv[i] == "--platform" && rargv[i + 1] == "linux/amd64" {
			found_run_plat = true
			break
		}
	}
	testing.expect(t, found_run_plat, "compose run argv must forward --platform linux/amd64")

	// Verify build_service_oneoff_run_args forwards --platform linux/amd64.
	ropts, ropts_ok := parse_compose_run_args([]string{"--rm", "worker"}, context.allocator)
	defer destroy_compose_run_options(&ropts)
	testing.expect(t, ropts_ok, "parse compose run args")
	oargv, oerr, ook := build_service_oneoff_run_args(&proj, &proj.services[1], &ropts, "demo-worker-run-1", false, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer delete(oerr)
	defer destroy_compose_string_list(&oargv)
	testing.expectf(t, ook, "build_service_oneoff_run_args failed: %s", oerr)
	found_oneoff_plat := false
	for i := 0; i + 1 < len(oargv); i += 1 {
		if oargv[i] == "--platform" && oargv[i + 1] == "linux/amd64" {
			found_oneoff_plat = true
			break
		}
	}
	testing.expect(t, found_oneoff_plat, "compose one-off run argv must forward --platform linux/amd64")

	// Verify plan_compose_pull_jobs preserves normalized linux/amd64 platform.
	order := []int{0, 1}
	pjobs := plan_compose_pull_jobs(&proj, order, "always", nil, nil)
	defer destroy_compose_pull_jobs(&pjobs)
	testing.expect_value(t, len(pjobs), 2)
	if len(pjobs) == 2 {
		testing.expect_value(t, pjobs[0].platform, "linux/amd64")
		testing.expect_value(t, pjobs[1].platform, "linux/amd64")
	}

	// Unsupported platform must be rejected cleanly.
	bad_yaml := `
services:
  bad:
    image: alpine
    platform: windows/amd64
`
	bad_proj, bad_err, bad_ok := parse_compose_documents([]string{bad_yaml}, []string{"/tmp/proj"}, []string{"/tmp/proj/compose.yml"}, "demo", "/tmp/proj", dotenv, nil, context.allocator)
	defer delete(bad_err)
	defer destroy_compose_project(&bad_proj)
	testing.expect(t, !bad_ok, "unsupported compose service platform must be rejected")
}

@(test)
test_compose_cap_add_and_cap_drop_parse_config_and_argv :: proc(t: ^testing.T) {
	dotenv := make(map[string]string, 0, context.allocator)
	defer destroy_string_map(&dotenv, context.allocator)

	yaml_src := `
services:
  sandbox:
    image: alpine:3.21
    cap_drop:
      - all
    cap_add:
      - SYS_ADMIN
      - cap_net_bind_service
`
	proj, perr, pok := parse_compose_documents([]string{yaml_src}, []string{"/tmp/capproj"}, []string{"/tmp/capproj/compose.yml"}, "capproj", "/tmp/capproj", dotenv, nil, context.allocator)
	defer delete(perr)
	defer destroy_compose_project(&proj)
	testing.expectf(t, pok, "compose parse with cap_add/cap_drop failed: %s", perr)
	if !pok do return

	svc := &proj.services[0]
	testing.expect_value(t, len(svc.cap_add), 2)
	testing.expect_value(t, len(svc.cap_drop), 1)
	if len(svc.cap_add) == 2 {
		testing.expect_value(t, svc.cap_add[0], "SYS_ADMIN")
		testing.expect_value(t, svc.cap_add[1], "NET_BIND_SERVICE")
	}
	if len(svc.cap_drop) == 1 {
		testing.expect_value(t, svc.cap_drop[0], "ALL")
	}

	has_pair :: proc(args: []string, k, v: string) -> bool {
		for i := 0; i + 1 < len(args); i += 1 {
			if args[i] == k && args[i + 1] == v do return true
		}
		return false
	}

	// Verify compose up argv forwarding.
	argv, rerr, rok := build_service_run_args(&proj, svc, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer delete(rerr)
	defer destroy_compose_string_list(&argv)
	testing.expectf(t, rok, "build_service_run_args failed: %s", rerr)
	testing.expect(t, has_pair(argv[:], "--cap-add", "SYS_ADMIN"), "run argv forwards --cap-add SYS_ADMIN")
	testing.expect(t, has_pair(argv[:], "--cap-add", "NET_BIND_SERVICE"), "run argv forwards --cap-add NET_BIND_SERVICE")
	testing.expect(t, has_pair(argv[:], "--cap-drop", "ALL"), "run argv forwards --cap-drop ALL")

	// Verify compose run (one-off) argv forwarding.
	ropts, ropts_ok := parse_compose_run_args([]string{"--rm", "sandbox"}, context.allocator)
	defer destroy_compose_run_options(&ropts)
	testing.expect(t, ropts_ok, "parse compose run args")
	oargv, oerr, ook := build_service_oneoff_run_args(&proj, svc, &ropts, "capproj-sandbox-run-1", false, COMPOSE_FULL_CAPABILITIES, nil, context.allocator)
	defer delete(oerr)
	defer destroy_compose_string_list(&oargv)
	testing.expectf(t, ook, "build_service_oneoff_run_args failed: %s", oerr)
	testing.expect(t, has_pair(oargv[:], "--cap-add", "SYS_ADMIN"), "one-off argv forwards --cap-add SYS_ADMIN")
	testing.expect(t, has_pair(oargv[:], "--cap-add", "NET_BIND_SERVICE"), "one-off argv forwards --cap-add NET_BIND_SERVICE")
	testing.expect(t, has_pair(oargv[:], "--cap-drop", "ALL"), "one-off argv forwards --cap-drop ALL")

	// Verify compose config YAML & JSON serialization.
	yaml_cfg := render_compose_config_yaml(&proj, context.allocator)
	defer delete(yaml_cfg)
	testing.expect(t, strings.contains(yaml_cfg, "cap_add:"), "compose config yaml contains cap_add")
	testing.expect(t, strings.contains(yaml_cfg, "SYS_ADMIN"), "compose config yaml contains SYS_ADMIN")
	testing.expect(t, strings.contains(yaml_cfg, "cap_drop:"), "compose config yaml contains cap_drop")

	json_cfg := render_compose_config_json(&proj, context.allocator)
	defer delete(json_cfg)
	testing.expect(t, strings.contains(json_cfg, `"cap_add"`), "compose config json contains cap_add")
	testing.expect(t, strings.contains(json_cfg, `"NET_BIND_SERVICE"`), "compose config json contains NET_BIND_SERVICE")
	testing.expect(t, strings.contains(json_cfg, `"cap_drop"`), "compose config json contains cap_drop")

	// Invalid capability name must fail compose parsing cleanly.
	bad_yaml := `
services:
  bad:
    image: alpine
    cap_add:
      - NOT_A_CAPABILITY
`
	bad_proj, bad_err, bad_ok := parse_compose_documents([]string{bad_yaml}, []string{"/tmp/capproj"}, []string{"/tmp/capproj/compose.yml"}, "capproj", "/tmp/capproj", dotenv, nil, context.allocator)
	defer delete(bad_err)
	defer destroy_compose_project(&bad_proj)
	testing.expect(t, !bad_ok && strings.contains(bad_err, "NOT_A_CAPABILITY"), "invalid compose cap_add rejected")
}
