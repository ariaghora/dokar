package docker_api

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "../device"
import "../oci"
import "../vmm"

@(private = "file")
always_alive :: proc(pid: i32) -> bool {
	return pid > 0 && pid != 999999
}

@(private = "file")
split_http_response :: proc(raw: []u8) -> (status_line: string, headers: string, body: string, ok: bool) {
	s := string(raw)
	sep := strings.index(s, "\r\n\r\n")
	if sep < 0 do return "", "", "", false
	head := s[:sep]
	body = s[sep + 4:]
	nl := strings.index(head, "\r\n")
	if nl < 0 {
		return head, "", body, true
	}
	return head[:nl], head[nl + 2:], body, true
}

@(test)
test_http_parsing_version_prefix_and_framing :: proc(t: ^testing.T) {
	// Version prefix stripping
	s1, v1 := strip_api_version_prefix("/v1.44/containers/json")
	testing.expect_value(t, s1, "/containers/json")
	testing.expect_value(t, v1, "v1.44")

	s2, v2 := strip_api_version_prefix("/v1.24/_ping")
	testing.expect_value(t, s2, "/_ping")
	testing.expect_value(t, v2, "v1.24")

	s3, v3 := strip_api_version_prefix("/v1.50/version")
	testing.expect_value(t, s3, "/version")
	testing.expect_value(t, v3, "v1.50")

	s4, v4 := strip_api_version_prefix("/_ping")
	testing.expect_value(t, s4, "/_ping")
	testing.expect_value(t, v4, "")

	s5, v5 := strip_api_version_prefix("/v1.23/_ping")
	testing.expect_value(t, s5, "/v1.23/_ping")
	testing.expect_value(t, v5, "")

	// Incremental partial request -> Need_More -> Ready
	partial := "GET /v1.44/containers/json?all=1&filters=%7B%22label%22%3A%5B%22app%3Dweb%22%5D%7D HTTP/1.1\r\nHost: localhost\r\n"
	_, _, st_part := parse_http_request(transmute([]u8)partial)
	testing.expect_value(t, st_part, HTTP_Parse_Status.Need_More)

	full := strings.concatenate({partial, "\r\n"})
	defer delete(full)
	req, cons, st := parse_http_request(transmute([]u8)full)
	defer destroy_http_request(&req)
	testing.expect_value(t, st, HTTP_Parse_Status.Ready)
	testing.expect_value(t, cons, len(full))
	testing.expect_value(t, req.method, "GET")
	testing.expect_value(t, req.path, "/containers/json")
	testing.expect_value(t, req.version_prefix, "v1.44")
	testing.expect_value(t, req.keep_alive, true)

	qparams := parse_query_params(req.query)
	defer destroy_query_params(qparams)
	testing.expect(t, query_bool(qparams, "all"), "all=1")
	fraw, has_f := query_get(qparams, "filters")
	testing.expect(t, has_f, "has filters")
	testing.expect_value(t, fraw, `{"label":["app=web"]}`)

	// Chunked request body + Connection: close
	chunked_req := "POST /v1.44/containers/create HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
	creq, ccons, cst := parse_http_request(transmute([]u8)chunked_req)
	defer destroy_http_request(&creq)
	testing.expect_value(t, cst, HTTP_Parse_Status.Ready)
	testing.expect_value(t, ccons, len(chunked_req))
	testing.expect_value(t, string(creq.body), "hello")
	testing.expect_value(t, creq.keep_alive, false)

	// Pipelined HTTP/1.1 keep-alive requests in one buffer
	pipelined := "GET /_ping HTTP/1.1\r\nHost: localhost\r\n\r\nHEAD /_ping HTTP/1.1\r\nHost: localhost\r\n\r\n"
	r1, c1, st1 := parse_http_request(transmute([]u8)pipelined)
	defer destroy_http_request(&r1)
	testing.expect_value(t, st1, HTTP_Parse_Status.Ready)
	testing.expect_value(t, r1.method, "GET")
	r2, c2, st2 := parse_http_request(transmute([]u8)pipelined[c1:])
	defer destroy_http_request(&r2)
	testing.expect_value(t, st2, HTTP_Parse_Status.Ready)
	testing.expect_value(t, r2.method, "HEAD")
	testing.expect_value(t, c1 + c2, len(pipelined))
}

@(private = "file")
setup_fixture_home :: proc(t: ^testing.T) -> string {
	root := fmt.aprintf("/tmp/dokar_api_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	cdir := fmt.aprintf("%s/run/containers", root)
	ndir := fmt.aprintf("%s/networks/appnet", root)
	pdir := fmt.aprintf("%s/networks/appnet/peers", root)
	oci_dir := fmt.aprintf("%s/oci", root)
	defer {
		delete(cdir)
		delete(ndir)
		delete(pdir)
		delete(oci_dir)
	}
	_ = os.make_directory_all(cdir)
	_ = os.make_directory_all(pdir)

	// Running labeled container on custom network "appnet"
	c1_json := `{
  "id": "aabbcc112233",
  "name": "web-app",
  "pid": 4242,
  "image": "nginx:alpine",
  "command": "nginx -g daemon off;",
  "created_unix": 1700000100,
  "finished_unix": 0,
  "mem_mib": 256,
  "vcpus": 2,
  "ports": ["127.0.0.1:8080->80/tcp"],
  "mounts": [{"type": "bind", "source": "/tmp/html", "destination": "/usr/share/nginx/html", "read_only": true}],
  "network_mode": "appnet",
  "read_only": false,
  "status": "running",
  "exit_code": 0,
  "argv": ["nginx", "-g", "daemon off;"],
  "env": ["ENV=prod"],
  "workdir": "/app",
  "hostname": "web-app",
  "user": "1000:1000",
  "network_id": "net000000001",
  "network_ip": "172.20.1.2",
  "network_gateway": "172.20.1.1",
  "network_mac": "02:42:ac:14:01:02",
  "network_aliases": ["web", "frontend"],
  "labels": {"traefik.enable": "true", "traefik.http.routers.web.rule": "Host(` + "`web.localhost`" + `)", "tier": "frontend"}
}`
	c1_path := fmt.aprintf("%s/aabbcc112233.json", cdir)
	defer delete(c1_path)
	_ = os.write_entire_file(c1_path, transmute([]u8)c1_json)

	// Exited container on default bridge
	c2_json := `{
  "id": "ddeeff445566",
  "name": "batch-job",
  "pid": 0,
  "image": "alpine:3.21",
  "command": "echo done",
  "created_unix": 1700000050,
  "finished_unix": 1700000060,
  "mem_mib": 128,
  "vcpus": 1,
  "ports": [],
  "mounts": [],
  "network_mode": "user",
  "status": "exited",
  "exit_code": 0,
  "labels": {"tier": "batch"}
}`
	c2_path := fmt.aprintf("%s/ddeeff445566.json", cdir)
	defer delete(c2_path)
	_ = os.write_entire_file(c2_path, transmute([]u8)c2_json)

	// Custom network metadata + peer file
	net_json := `{
  "id": "net000000001",
  "name": "appnet",
  "driver": "bridge",
  "subnet": "172.20.1.0/24",
  "gateway": "172.20.1.1",
  "created_unix": 1700000000,
  "created_at": "2023-11-14T22:13:20Z",
  "labels": {"com.docker.compose.project": "demo"}
}`
	net_path := fmt.aprintf("%s/meta.json", ndir)
	defer delete(net_path)
	_ = os.write_entire_file(net_path, transmute([]u8)net_json)

	peer_txt := "id=aabbcc112233\nname=web-app\nip=172.20.1.9\nmac=02:42:ac:14:01:09\npid=4242\naliases=web,frontend\n"
	peer_path := fmt.aprintf("%s/aabbcc112233.peer", pdir)
	defer delete(peer_path)
	_ = os.write_entire_file(peer_path, transmute([]u8)peer_txt)

	// OCI image store with one labeled image
	store, serr := oci.store_open(oci_dir)
	testing.expect_value(t, serr, oci.OCI_Error.None)
	if serr == .None {
		defer oci.store_close(&store)
		blob := []u8{'t', 'e', 's', 't', '-', 'l', 'a', 'y', 'e', 'r'}
		ldig, lsz, berr := oci.store_put_blob(&store, blob)
		testing.expect_value(t, berr, oci.OCI_Error.None)
		defer delete(ldig)
		icfg := oci.Image_Config{
			os           = "linux",
			architecture = "arm64",
			labels       = []oci.Config_KV{{key = "org.opencontainers.image.title", value = "demo"}},
		}
		md, cd, cerr := oci.store_commit_local_image(
			&store,
			[]string{"demo/app:v1"},
			icfg,
			[]string{ldig},
			[]i64{lsz},
			nil,
			1700000000,
		)
		testing.expect_value(t, cerr, oci.OCI_Error.None)
		delete(md)
		delete(cd)
	}

	return root
}

@(private = "file")
exec_raw_req :: proc(t: ^testing.T, cfg: Config, raw_http: string) -> (status_line, headers, body: string, raw_buf: []u8) {
	req, _, st := parse_http_request(transmute([]u8)raw_http)
	defer destroy_http_request(&req)
	testing.expect_value(t, st, HTTP_Parse_Status.Ready)
	resp, is_ev, eopts := handle_request(cfg, req)
	testing.expect(t, !is_ev, "expected non-events response")
	destroy_events_options(&eopts)
	sl, h, b, ok := split_http_response(resp)
	testing.expect(t, ok, "valid HTTP response framing")
	return sl, h, b, resp
}

@(test)
test_endpoints_ping_version_info_images_and_readonly :: proc(t: ^testing.T) {
	root := setup_fixture_home(t)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}

	cfg := Config{
		dokar_home     = root,
		read_only      = true,
		server_version = "0.2.0",
		alive_fn       = always_alive,
	}

	// GET /_ping
	{
		sl, hdrs, body, raw := exec_raw_req(t, cfg, "GET /_ping HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		testing.expect(t, strings.contains(hdrs, "Api-Version: 1.44"), "Api-Version header")
		testing.expect(t, strings.contains(hdrs, "Server: dokar"), "Server header")
		testing.expect_value(t, body, "OK")
	}

	// HEAD /v1.44/_ping
	{
		sl, hdrs, body, raw := exec_raw_req(t, cfg, "HEAD /v1.44/_ping HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		testing.expect(t, strings.contains(hdrs, "Content-Length: 2"), "HEAD preserves Content-Length")
		testing.expect_value(t, body, "")
	}

	// GET /v1.44/version
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/version HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		obj := v.(json.Object)
		testing.expect_value(t, obj["ApiVersion"].(json.String), "1.44")
		testing.expect_value(t, obj["MinAPIVersion"].(json.String), "1.24")
		testing.expect_value(t, obj["Os"].(json.String), "linux")
		testing.expect_value(t, obj["Arch"].(json.String), "arm64")
		testing.expect_value(t, obj["Version"].(json.String), "0.2.0")
	}

	// GET /info
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /info HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body, parse_integers = true)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		obj := v.(json.Object)
		testing.expect_value(t, obj["Containers"].(json.Integer), 2)
		testing.expect_value(t, obj["ContainersRunning"].(json.Integer), 1)
		testing.expect_value(t, obj["ContainersStopped"].(json.Integer), 1)
		testing.expect_value(t, obj["Images"].(json.Integer), 1)
		testing.expect_value(t, obj["OSType"].(json.String), "linux")
		testing.expect_value(t, obj["Architecture"].(json.String), "aarch64")
	}

	// GET /v1.44/images/json
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/images/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		arr := v.(json.Array)
		testing.expect_value(t, len(arr), 1)
		if len(arr) == 1 {
			img := arr[0].(json.Object)
			tags := img["RepoTags"].(json.Array)
			testing.expect_value(t, tags[0].(json.String), "demo/app:v1")
			labels := img["Labels"].(json.Object)
			testing.expect_value(t, labels["org.opencontainers.image.title"].(json.String), "demo")
		}
	}

	// Mutating methods under read_only=true -> 403 Forbidden
	for method in ([3]string{"POST", "PUT", "DELETE"}) {
		raw_req := fmt.aprintf("%s /v1.44/containers/create HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n{}", method)
		defer delete(raw_req)
		sl, _, body, raw := exec_raw_req(t, cfg, raw_req)
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 403 Forbidden")
		testing.expect(t, strings.contains(body, "Docker socket is mounted read-only"), "403 message")
	}

	// Mutating methods under read_only=false -> 501 Not Implemented
	rw_cfg := cfg
	rw_cfg.read_only = false
	{
		sl, _, body, raw := exec_raw_req(t, rw_cfg, "POST /v1.44/containers/aabbcc112233/stop HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 501 Not Implemented")
		testing.expect(t, strings.contains(body, "read-only"), "501 JSON message")
	}
}

@(test)
test_endpoints_containers_and_networks_filters :: proc(t: ^testing.T) {
	root := setup_fixture_home(t)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}

	cfg := Config{
		dokar_home     = root,
		read_only      = true,
		server_version = "0.2.0",
		alive_fn       = always_alive,
	}

	// Default /containers/json returns running only (1 container) with peer IP override (172.20.1.9)
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		arr := v.(json.Array)
		testing.expect_value(t, len(arr), 1)
		if len(arr) == 1 {
			c0 := arr[0].(json.Object)
			testing.expect_value(t, c0["Id"].(json.String), "aabbcc112233")
			testing.expect_value(t, c0["Names"].(json.Array)[0].(json.String), "/web-app")
			testing.expect_value(t, c0["State"].(json.String), "running")
			labels := c0["Labels"].(json.Object)
			testing.expect_value(t, labels["traefik.enable"].(json.String), "true")
			ns := c0["NetworkSettings"].(json.Object)["Networks"].(json.Object)["appnet"].(json.Object)
			testing.expect_value(t, ns["IPAddress"].(json.String), "172.20.1.9")
			testing.expect_value(t, ns["MacAddress"].(json.String), "02:42:ac:14:01:09")
			testing.expect_value(t, ns["Gateway"].(json.String), "172.20.1.1")
		}
	}

	// all=true returns both running and exited
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /containers/json?all=true HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		testing.expect_value(t, len(v.(json.Array)), 2)
	}

	// filters={"label":["traefik.enable=true","tier"],"network":["appnet"]}
	{
		req_s := "GET /v1.44/containers/json?all=1&filters=%7B%22label%22%3A%5B%22traefik.enable%3Dtrue%22%2C%22tier%22%5D%2C%22network%22%3A%5B%22appnet%22%5D%7D HTTP/1.1\r\nHost: localhost\r\n\r\n"
		sl, _, body, raw := exec_raw_req(t, cfg, req_s)
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		testing.expect_value(t, len(v.(json.Array)), 1)
	}

	// Legacy map-of-bool filter format: filters={"status":{"exited":true}}
	{
		req_s := "GET /v1.44/containers/json?filters=%7B%22status%22%3A%7B%22exited%22%3Atrue%7D%7D HTTP/1.1\r\nHost: localhost\r\n\r\n"
		sl, _, body, raw := exec_raw_req(t, cfg, req_s)
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		arr := v.(json.Array)
		testing.expect_value(t, len(arr), 1)
		testing.expect_value(t, arr[0].(json.Object)["Id"].(json.String), "ddeeff445566")
	}

	// GET /containers/{id}/json by prefix and by name
	for target in ([3]string{"aabbcc112233", "aabbcc", "web-app"}) {
		req_s := fmt.aprintf("GET /v1.44/containers/%s/json HTTP/1.1\r\nHost: localhost\r\n\r\n", target)
		defer delete(req_s)
		sl, _, body, raw := exec_raw_req(t, cfg, req_s)
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body, parse_integers = true)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		obj := v.(json.Object)
		testing.expect_value(t, obj["Name"].(json.String), "/web-app")
		st_obj := obj["State"].(json.Object)
		testing.expect_value(t, st_obj["Running"].(json.Boolean), true)
		testing.expect_value(t, st_obj["Pid"].(json.Integer), 0)
		cfg_obj := obj["Config"].(json.Object)
		testing.expect_value(t, cfg_obj["Labels"].(json.Object)["tier"].(json.String), "frontend")
		_, has_exposed := cfg_obj["ExposedPorts"].(json.Object)["80/tcp"]
		testing.expect(t, has_exposed, "ExposedPorts includes 80/tcp")
		ns := obj["NetworkSettings"].(json.Object)
		testing.expect_value(t, ns["IPAddress"].(json.String), "172.20.1.9")
		net_ep := ns["Networks"].(json.Object)["appnet"].(json.Object)
		testing.expect_value(t, net_ep["NetworkID"].(json.String), "net000000001")
		testing.expect_value(t, net_ep["IPAddress"].(json.String), "172.20.1.9")
	}

	// 404 on unknown container
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/does-not-exist/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 404 Not Found")
		testing.expect(t, strings.contains(body, "No such container"), "404 message")
	}

	// GET /networks and GET /networks/appnet
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/networks HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		testing.expect_value(t, len(v.(json.Array)), 3) // bridge, none, appnet
	}
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/networks/appnet HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		obj := v.(json.Object)
		testing.expect_value(t, obj["Id"].(json.String), "net000000001")
		testing.expect_value(t, obj["Labels"].(json.Object)["com.docker.compose.project"].(json.String), "demo")
		conts := obj["Containers"].(json.Object)
		c_ep := conts["aabbcc112233"].(json.Object)
		testing.expect_value(t, c_ep["IPv4Address"].(json.String), "172.20.1.9/24")
	}
}

@(test)
test_events_diff_and_concurrent_bridge_streaming :: proc(t: ^testing.T) {
	// 1. Pure diff_container_snaps test
	prev := []Container_Snap{
		{id = "c1", name = "alpha", image = "alpine", status = "running", labels = []Label_KV{{key = "app", value = "web"}}},
		{id = "c2", name = "beta", image = "nginx", status = "exited"},
	}
	curr := []Container_Snap{
		{id = "c1", name = "alpha", image = "alpine", status = "exited", exit_code = 137, labels = []Label_KV{{key = "app", value = "web"}}},
		{id = "c3", name = "gamma", image = "caddy", status = "running", labels = []Label_KV{{key = "app", value = "proxy"}}},
	}
	evs := diff_container_snaps(prev, curr, 1700000500, 1700000500_000_000_000)
	defer destroy_docker_events(evs)
	// Expect: start(c3), die(c1), stop(c1), destroy(c2)
	testing.expect_value(t, len(evs), 4)
	has_action :: proc(list: []Docker_Event, id, act: string) -> bool {
		for e in list {
			if e.id == id && e.action == act do return true
		}
		return false
	}
	testing.expect(t, has_action(evs, "c3", "start"), "start event for c3")
	testing.expect(t, has_action(evs, "c1", "die"), "die event for c1")
	testing.expect(t, has_action(evs, "c1", "stop"), "stop event for c1")
	testing.expect(t, has_action(evs, "c2", "destroy"), "destroy event for c2")

	// Verify JSON format of event
	ev_json := marshal_event_json(evs[0])
	defer delete(ev_json)
	v, jerr := json.parse(transmute([]u8)ev_json)
	testing.expect_value(t, jerr, json.Error.None)
	defer json.destroy_value(v)
	eobj := v.(json.Object)
	testing.expect_value(t, eobj["Type"].(json.String), "container")
	testing.expect_value(t, eobj["Actor"].(json.Object)["Attributes"].(json.Object)["name"].(json.String), evs[0].name)

	// 2. Live concurrent bridge test: conn 1 streams /events while conn 2 queries /_ping + /containers/json
	root := fmt.aprintf("/tmp/dokar_events_bridge_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	cdir := fmt.aprintf("%s/run/containers", root)
	defer delete(cdir)
	_ = os.make_directory_all(cdir)

	Capture :: struct {
		mu:   sync.Mutex,
		out1: [dynamic]u8,
		out2: [dynamic]u8,
	}
	cap := Capture{
		out1 = make([dynamic]u8, 0, 1024),
		out2 = make([dynamic]u8, 0, 1024),
	}
	defer {
		delete(cap.out1)
		delete(cap.out2)
	}

	mock_send :: proc(
		ctx: rawptr,
		msg_type: vmm.Exec_Msg_Type,
		conn_id: u32,
		payload: []u8,
		cancel_fn: vmm.Docker_Sock_Cancel_Fn = nil,
		cancel_ctx: rawptr = nil,
	) -> bool {
		c := (^Capture)(ctx)
		sync.mutex_lock(&c.mu)
		defer sync.mutex_unlock(&c.mu)
		if msg_type == .Docker_Data && len(payload) > 0 {
			if conn_id == 1 {
				append(&c.out1, ..payload)
			} else if conn_id == 2 {
				append(&c.out2, ..payload)
			}
		}
		return true
	}

	srv: Server
	server_init(&srv, Config{
		dokar_home     = root,
		read_only      = true,
		alive_fn       = always_alive,
		events_poll_ms = 40,
	})
	defer server_destroy(&srv)
	h := server_handler(&srv)

	// Open conn 1 -> /v1.44/events
	h.on_frame(h.ctx, .Docker_Open, 1, nil, mock_send, &cap)
	ev_req := "GET /v1.44/events HTTP/1.1\r\nHost: localhost\r\n\r\n"
	h.on_frame(h.ctx, .Docker_Data, 1, transmute([]u8)ev_req, mock_send, &cap)
	time.sleep(60 * time.Millisecond)

	// Simultaneously open conn 2 -> keep-alive /_ping + /containers/json
	h.on_frame(h.ctx, .Docker_Open, 2, nil, mock_send, &cap)
	c2_req := "GET /_ping HTTP/1.1\r\nHost: localhost\r\n\r\nGET /v1.44/containers/json HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
	h.on_frame(h.ctx, .Docker_Data, 2, transmute([]u8)c2_req, mock_send, &cap)
	h.on_frame(h.ctx, .Docker_EOF, 2, nil, mock_send, &cap)

	// Write a new running container file to trigger a live "start" event on conn 1
	cfile := fmt.aprintf("%s/live00112233.json", cdir)
	defer delete(cfile)
	_ = os.write_entire_file(cfile, transmute([]u8)string(`{"id":"live00112233","name":"livebox","pid":5555,"image":"alpine","status":"running","created_unix":1700000900,"labels":{"role":"worker"}}`))
	time.sleep(100 * time.Millisecond)

	// Remove the container file to trigger "die" + "destroy"
	_ = os.remove(cfile)
	time.sleep(100 * time.Millisecond)

	// Close conn 1 cleanly
	h.on_frame(h.ctx, .Docker_Close, 1, nil, mock_send, &cap)
	h.on_close(h.ctx)

	sync.mutex_lock(&cap.mu)
	out1_s := string(cap.out1[:])
	out2_s := string(cap.out2[:])
	sync.mutex_unlock(&cap.mu)

	testing.expect(t, strings.contains(out1_s, "Transfer-Encoding: chunked"), "events uses chunked transfer encoding")
	testing.expect(t, strings.contains(out1_s, `"Action":"start"`), "events emitted start")
	testing.expect(t, strings.contains(out1_s, `"role":"worker"`), "events includes container labels")
	testing.expect(t, strings.contains(out1_s, `"Action":"die"`), "events emitted die")
	testing.expect(t, strings.contains(out1_s, `"Action":"destroy"`), "events emitted destroy")
	testing.expect(t, strings.contains(out2_s, "\r\n\r\nOK"), "concurrent conn 2 received /_ping OK")
	testing.expect(t, strings.contains(out2_s, "HTTP/1.1 200 OK"), "concurrent conn 2 received /containers/json")
}

@(test)
test_container_health_state_filter_status_and_events :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/dokar_health_api_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	cdir := fmt.aprintf("%s/run/containers", root)
	defer delete(cdir)
	_ = os.make_directory_all(cdir)

	write_rec :: proc(dir, fname, content: string) {
		p := fmt.aprintf("%s/%s", dir, fname)
		defer delete(p)
		_ = os.write_entire_file(p, transmute([]u8)content)
	}

	write_rec(cdir, "111111111111.json", `{
  "id": "111111111111",
  "name": "svc-starting",
  "pid": 1001,
  "image": "alpine:3.21",
  "status": "running",
  "created_unix": 1700000400,
  "health": {
    "status": "starting",
    "failing_streak": 0,
    "log": []
  }
}`)

	write_rec(cdir, "222222222222.json", `{
  "id": "222222222222",
  "name": "svc-healthy",
  "pid": 1002,
  "image": "alpine:3.21",
  "status": "running",
  "created_unix": 1700000300,
  "labels": {"traefik.enable": "true"},
  "health": {
    "status": "healthy",
    "failing_streak": 0,
    "log": [
      {"start": "2026-01-01T00:00:00Z", "end": "2026-01-01T00:00:01Z", "exit_code": 0, "output": "ok\n"}
    ]
  }
}`)

	write_rec(cdir, "333333333333.json", `{
  "id": "333333333333",
  "name": "svc-unhealthy",
  "pid": 1003,
  "image": "alpine:3.21",
  "status": "running",
  "created_unix": 1700000200,
  "health": {
    "status": "unhealthy",
    "failing_streak": 3,
    "log": [
      {"start": "2026-01-01T00:00:05Z", "end": "2026-01-01T00:00:06Z", "exit_code": 1, "output": "probe failed\n"}
    ]
  }
}`)

	write_rec(cdir, "444444444444.json", `{
  "id": "444444444444",
  "name": "svc-none",
  "pid": 1004,
  "image": "alpine:3.21",
  "status": "running",
  "created_unix": 1700000100
}`)

	cfg := Config{
		dokar_home     = root,
		read_only      = true,
		server_version = "0.2.0",
		alive_fn       = always_alive,
	}

	// 1. GET /containers/json appends health suffixes to Status
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		arr := v.(json.Array)
		testing.expect_value(t, len(arr), 4)
		for elem in arr {
			obj := elem.(json.Object)
			id := obj["Id"].(json.String)
			st := obj["Status"].(json.String)
			switch id {
			case "111111111111":
				testing.expect(t, strings.has_suffix(st, "(health: starting)"), "starting suffix")
			case "222222222222":
				testing.expect(t, strings.has_suffix(st, "(healthy)"), "healthy suffix")
			case "333333333333":
				testing.expect(t, strings.has_suffix(st, "(unhealthy)"), "unhealthy suffix")
			case "444444444444":
				testing.expect(t, !strings.contains(st, "("), "no health suffix for none")
			}
		}
	}

	// 2. GET /containers/json?filters={"health":[...]} for starting, healthy, unhealthy, none
	health_cases := [4][2]string{
		{"starting", "111111111111"},
		{"healthy", "222222222222"},
		{"unhealthy", "333333333333"},
		{"none", "444444444444"},
	}
	for hc in health_cases {
		req_s := fmt.aprintf("GET /v1.44/containers/json?filters=%%7B%%22health%%22%%3A%%5B%%22%s%%22%%5D%%7D HTTP/1.1\r\nHost: localhost\r\n\r\n", hc[0])
		defer delete(req_s)
		sl, _, body, raw := exec_raw_req(t, cfg, req_s)
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		arr := v.(json.Array)
		testing.expect_value(t, len(arr), 1)
		if len(arr) == 1 {
			testing.expect_value(t, arr[0].(json.Object)["Id"].(json.String), hc[1])
		}
	}

	// 3. GET /containers/{id}/json includes State.Health with Status, FailingStreak, Log
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/svc-healthy/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body, parse_integers = true)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		st_obj := v.(json.Object)["State"].(json.Object)
		h_val, has_h := st_obj["Health"]
		testing.expect(t, has_h, "State.Health present")
		h_obj := h_val.(json.Object)
		testing.expect_value(t, h_obj["Status"].(json.String), "healthy")
		testing.expect_value(t, h_obj["FailingStreak"].(json.Integer), 0)
		logs := h_obj["Log"].(json.Array)
		testing.expect_value(t, len(logs), 1)
		if len(logs) == 1 {
			e0 := logs[0].(json.Object)
			testing.expect_value(t, e0["Start"].(json.String), "2026-01-01T00:00:00Z")
			testing.expect_value(t, e0["End"].(json.String), "2026-01-01T00:00:01Z")
			testing.expect_value(t, e0["ExitCode"].(json.Integer), 0)
			testing.expect_value(t, e0["Output"].(json.String), "ok\n")
		}
	}
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/svc-unhealthy/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body, parse_integers = true)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		h_obj := v.(json.Object)["State"].(json.Object)["Health"].(json.Object)
		testing.expect_value(t, h_obj["Status"].(json.String), "unhealthy")
		testing.expect_value(t, h_obj["FailingStreak"].(json.Integer), 3)
		e0 := h_obj["Log"].(json.Array)[0].(json.Object)
		testing.expect_value(t, e0["ExitCode"].(json.Integer), 1)
		testing.expect_value(t, e0["Output"].(json.String), "probe failed\n")
	}
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/svc-none/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		_, has_h := v.(json.Object)["State"].(json.Object)["Health"]
		testing.expect(t, !has_h, "State.Health omitted when inactive")
	}

	// 4. diff_container_snaps emits health_status: healthy / health_status: unhealthy on transitions
	prev := []Container_Snap{
		{id = "h1", name = "api", image = "alpine", status = "running", health_status = "starting", labels = []Label_KV{{key = "svc", value = "api"}}},
		{id = "h2", name = "db", image = "postgres", status = "running", health_status = "healthy"},
		{id = "h3", name = "noop", image = "alpine", status = "running", health_status = "healthy"},
	}
	curr := []Container_Snap{
		{id = "h1", name = "api", image = "alpine", status = "running", health_status = "healthy", labels = []Label_KV{{key = "svc", value = "api"}}},
		{id = "h2", name = "db", image = "postgres", status = "running", health_status = "unhealthy"},
		{id = "h3", name = "noop", image = "alpine", status = "running", health_status = "healthy"},
	}
	evs := diff_container_snaps(prev, curr, 1700000800, 1700000800_000_000_000)
	defer destroy_docker_events(evs)
	testing.expect_value(t, len(evs), 2)
	if len(evs) == 2 {
		testing.expect_value(t, evs[0].id, "h1")
		testing.expect_value(t, evs[0].action, "health_status: healthy")
		testing.expect_value(t, evs[1].id, "h2")
		testing.expect_value(t, evs[1].action, "health_status: unhealthy")

		ev_js := marshal_event_json(evs[0])
		defer delete(ev_js)
		v, jerr := json.parse(transmute([]u8)ev_js)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		eobj := v.(json.Object)
		testing.expect_value(t, eobj["Action"].(json.String), "health_status: healthy")
		testing.expect_value(t, eobj["status"].(json.String), "health_status: healthy")
		testing.expect_value(t, eobj["Actor"].(json.Object)["Attributes"].(json.Object)["svc"].(json.String), "api")

		// Verify event filter matching both "health_status" and exact "health_status: healthy"
		fs_prefix, ok1 := parse_filters_json(`{"event":["health_status"]}`)
		defer destroy_filter_set(&fs_prefix)
		testing.expect(t, ok1, "parse prefix health_status filter")
		testing.expect(t, event_matches_filters(evs[0], fs_prefix), "matches health_status prefix")
		testing.expect(t, event_matches_filters(evs[1], fs_prefix), "matches health_status prefix for unhealthy")

		fs_exact, ok2 := parse_filters_json(`{"event":["health_status: healthy"]}`)
		defer destroy_filter_set(&fs_exact)
		testing.expect(t, ok2, "parse exact health_status filter")
		testing.expect(t, event_matches_filters(evs[0], fs_exact), "matches exact healthy")
		testing.expect(t, !event_matches_filters(evs[1], fs_exact), "does not match unhealthy")
	}
}

@(test)
test_security_http_smuggling_and_chunked_meta_caps :: proc(t: ^testing.T) {
	// 1. Reject Content-Length + Transfer-Encoding smuggling
	{
		raw := "POST /v1.44/containers/create HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
		_, _, st := parse_http_request(transmute([]u8)raw)
		testing.expect_value(t, st, HTTP_Parse_Status.Bad_Request)
	}

	// 2. Reject duplicate conflicting Content-Length headers
	{
		raw := "POST /_ping HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\n1234567890"
		_, _, st := parse_http_request(transmute([]u8)raw)
		testing.expect_value(t, st, HTTP_Parse_Status.Bad_Request)
	}

	// 3. Accept identical duplicate Content-Length headers
	{
		raw := "POST /_ping HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello"
		req, cons, st := parse_http_request(transmute([]u8)raw)
		defer destroy_http_request(&req)
		testing.expect_value(t, st, HTTP_Parse_Status.Ready)
		testing.expect_value(t, cons, len(raw))
		testing.expect_value(t, string(req.body), "hello")
	}

	// 4. Reject non-strict Content-Length values (+N, -N, comma, hex, empty, trailing junk)
	bad_cls := [6]string{"+5", "-5", "5, 5", "0x5", "", "5abc"}
	for cl in bad_cls {
		raw := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\nContent-Length: %s\r\n\r\nhello", cl)
		defer delete(raw)
		_, _, st := parse_http_request(transmute([]u8)raw)
		testing.expect_value(t, st, HTTP_Parse_Status.Bad_Request)
	}

	// 5. Reject whitespace before colon in header name
	{
		raw := "POST /_ping HTTP/1.1\r\nHost: localhost\r\nContent-Length : 5\r\n\r\nhello"
		_, _, st := parse_http_request(transmute([]u8)raw)
		testing.expect_value(t, st, HTTP_Parse_Status.Bad_Request)
	}

	// 6. Reject multi-encoding / non-chunked / duplicate Transfer-Encoding headers
	bad_tes := [5]string{
		"Transfer-Encoding: gzip, chunked\r\n",
		"Transfer-Encoding: chunked, chunked\r\n",
		"Transfer-Encoding: identity\r\n",
		"Transfer-Encoding: xchunked\r\n",
		"Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n",
	}
	for te in bad_tes {
		raw := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\n%s\r\n0\r\n\r\n", te)
		defer delete(raw)
		_, _, st := parse_http_request(transmute([]u8)raw)
		testing.expect_value(t, st, HTTP_Parse_Status.Bad_Request)
	}

	// 7. Accept exact case-insensitive trimmed Transfer-Encoding: chunked
	{
		raw := "POST /_ping HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding:   ChUnKeD  \r\n\r\n3\r\nabc\r\n0\r\n\r\n"
		req, _, st := parse_http_request(transmute([]u8)raw)
		defer destroy_http_request(&req)
		testing.expect_value(t, st, HTTP_Parse_Status.Ready)
		testing.expect_value(t, string(req.body), "abc")
	}

	// 8. Reject non-strict chunk size hex (+5, -1, 0x5)
	for csz in ([3]string{"+5", "-1", "0x5"}) {
		raw := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n%s\r\nhello\r\n0\r\n\r\n", csz)
		defer delete(raw)
		_, _, st := parse_http_request(transmute([]u8)raw)
		testing.expect_value(t, st, HTTP_Parse_Status.Bad_Request)
	}

	// 9. Reject chunk size line exceeding HTTP_MAX_CHUNK_META_BYTES (with and without CRLF)
	{
		ext := strings.repeat("a", HTTP_MAX_CHUNK_META_BYTES + 32)
		defer delete(ext)
		raw_unterm := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n1;%s", ext)
		defer delete(raw_unterm)
		_, _, st1 := parse_http_request(transmute([]u8)raw_unterm)
		testing.expect_value(t, st1, HTTP_Parse_Status.Bad_Request)

		raw_term := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n1;%s\r\nx\r\n0\r\n\r\n", ext)
		defer delete(raw_term)
		_, _, st2 := parse_http_request(transmute([]u8)raw_term)
		testing.expect_value(t, st2, HTTP_Parse_Status.Bad_Request)
	}

	// 10. Reject chunked trailer bytes exceeding HTTP_MAX_CHUNK_META_BYTES (with and without CRLF)
	{
		tr := strings.repeat("b", HTTP_MAX_CHUNK_META_BYTES + 32)
		defer delete(tr)
		raw_unterm := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-Big: %s", tr)
		defer delete(raw_unterm)
		_, _, st1 := parse_http_request(transmute([]u8)raw_unterm)
		testing.expect_value(t, st1, HTTP_Parse_Status.Bad_Request)

		raw_term := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-Big: %s\r\n\r\n", tr)
		defer delete(raw_term)
		_, _, st2 := parse_http_request(transmute([]u8)raw_term)
		testing.expect_value(t, st2, HTTP_Parse_Status.Bad_Request)
	}
}

@(test)
test_security_filters_json_size_and_depth_limits :: proc(t: ^testing.T) {
	// 1. Oversized filters JSON (> FILTERS_MAX_BYTES) rejected
	{
		pad := strings.repeat("x", FILTERS_MAX_BYTES)
		defer delete(pad)
		oversized := fmt.aprintf(`{"label":["%s"]}`, pad)
		defer delete(oversized)
		fs, ok := parse_filters_json(oversized)
		defer destroy_filter_set(&fs)
		testing.expect(t, !ok, "oversized filters JSON rejected")
	}

	// 2. Deeply nested JSON (> FILTERS_MAX_DEPTH = 8) rejected before json.parse
	{
		deep_arr := "[[[[[[[[[1]]]]]]]]]"
		fs1, ok1 := parse_filters_json(deep_arr)
		defer destroy_filter_set(&fs1)
		testing.expect(t, !ok1, "deeply nested array rejected")

		deep_obj := `{"a":{"b":{"c":{"d":{"e":{"f":{"g":{"h":{"i":1}}}}}}}}}`
		fs2, ok2 := parse_filters_json(deep_obj)
		defer destroy_filter_set(&fs2)
		testing.expect(t, !ok2, "deeply nested object rejected")
	}

	// 3. Braces/brackets inside JSON string values do not trip depth check
	{
		quoted := `{"label":["rule=Host({{{{{{{{{{[[[[[[[[[\"\"]"]}`
		fs, ok := parse_filters_json(quoted)
		defer destroy_filter_set(&fs)
		testing.expect(t, ok, "braces inside string literal accepted")
		testing.expect_value(t, len(fs.entries), 1)
	}

	// 4. End-to-end HTTP 400 on /containers/json and /events with deep filters
	root := setup_fixture_home(t)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	cfg := Config{dokar_home = root, read_only = true, alive_fn = always_alive}
	{
		sl, _, _, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/json?filters=%5B%5B%5B%5B%5B%5B%5B%5B%5B1%5D%5D%5D%5D%5D%5D%5D%5D%5D HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 400 Bad Request")
	}
	{
		sl, _, _, raw := exec_raw_req(t, cfg, "GET /v1.44/events?filters=%5B%5B%5B%5B%5B%5B%5B%5B%5B1%5D%5D%5D%5D%5D%5D%5D%5D%5D HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 400 Bad Request")
	}
}

@(test)
test_security_redaction_preserves_discovery_metadata :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/dokar_redact_test_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	cdir := fmt.aprintf("%s/run/containers", root)
	defer delete(cdir)
	_ = os.make_directory_all(cdir)

	c_json := `{
  "id": "feedface1234",
  "name": "secret-api",
  "pid": 9876,
  "image": "myapp:latest",
  "command": "server --port 8080",
  "created_unix": 1700000200,
  "ports": ["127.0.0.1:8080->80/tcp"],
  "mounts": [
    {"type": "bind", "source": "/Users/alice/secrets", "destination": "/app/config", "read_only": true},
    {"type": "volume", "name": "pgdata", "source": "/Users/alice/.local/share/dokar/volumes/pgdata", "destination": "/var/lib/postgresql/data", "read_only": false}
  ],
  "network_mode": "bridge",
  "status": "running",
  "env": ["DB_PASSWORD=supersecret", "API_KEY=tok_123"],
  "network_ip": "10.0.2.15",
  "network_gateway": "10.0.2.2",
  "network_mac": "52:54:00:12:34:56",
  "labels": {"traefik.enable": "true", "traefik.http.routers.api.rule": "Host(` + "`api.localhost`" + `)"},
  "health": {"status": "healthy", "failing_streak": 0, "log": []}
}`
	c_path := fmt.aprintf("%s/feedface1234.json", cdir)
	defer delete(c_path)
	_ = os.write_entire_file(c_path, transmute([]u8)c_json)

	// Default config: expose_sensitive == false (redacted by default)
	cfg := Config{dokar_home = root, read_only = true, alive_fn = always_alive}

	// 1. Inspect response redacts Env, Mounts[].Source, and State.Pid while keeping Traefik/discovery metadata
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/feedface1234/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		testing.expect(t, !strings.contains(body, "supersecret"), "Env secret must not appear in inspect JSON")
		testing.expect(t, !strings.contains(body, "tok_123"), "API_KEY must not appear in inspect JSON")
		testing.expect(t, !strings.contains(body, "/Users/alice"), "Host mount paths must not appear in inspect JSON")

		v, jerr := json.parse(transmute([]u8)body, parse_integers = true)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		obj := v.(json.Object)
		testing.expect_value(t, obj["Name"].(json.String), "/secret-api")
		testing.expect_value(t, obj["State"].(json.Object)["Pid"].(json.Integer), 0)
		testing.expect_value(t, obj["State"].(json.Object)["Health"].(json.Object)["Status"].(json.String), "healthy")
		cfg_obj := obj["Config"].(json.Object)
		testing.expect_value(t, len(cfg_obj["Env"].(json.Array)), 0)
		testing.expect_value(t, cfg_obj["Labels"].(json.Object)["traefik.enable"].(json.String), "true")
		testing.expect_value(t, obj["NetworkSettings"].(json.Object)["IPAddress"].(json.String), "10.0.2.15")
		_, has_port := obj["HostConfig"].(json.Object)["PortBindings"].(json.Object)["80/tcp"]
		testing.expect(t, has_port, "PortBindings preserved")

		mounts := obj["Mounts"].(json.Array)
		testing.expect_value(t, len(mounts), 2)
		m0 := mounts[0].(json.Object)
		testing.expect_value(t, m0["Type"].(json.String), "bind")
		testing.expect_value(t, m0["Source"].(json.String), "")
		testing.expect_value(t, m0["Destination"].(json.String), "/app/config")
		testing.expect_value(t, m0["Mode"].(json.String), "ro")
		testing.expect_value(t, m0["RW"].(json.Boolean), false)
		testing.expect_value(t, m0["Propagation"].(json.String), "rprivate")

		m1 := mounts[1].(json.Object)
		testing.expect_value(t, m1["Type"].(json.String), "volume")
		testing.expect_value(t, m1["Name"].(json.String), "pgdata")
		testing.expect_value(t, m1["Source"].(json.String), "")
		testing.expect_value(t, m1["Destination"].(json.String), "/var/lib/postgresql/data")
		testing.expect_value(t, m1["Mode"].(json.String), "rw")
		testing.expect_value(t, m1["RW"].(json.Boolean), true)
	}

	// 2. List response also redacts Mounts[].Source while keeping Labels, Ports, NetworkSettings, Health Status
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		testing.expect(t, !strings.contains(body, "/Users/alice"), "Host mount paths must not appear in list JSON")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		c0 := v.(json.Array)[0].(json.Object)
		testing.expect_value(t, c0["Labels"].(json.Object)["traefik.enable"].(json.String), "true")
		testing.expect(t, strings.contains(c0["Status"].(json.String), "(healthy)"), "health status preserved")
		testing.expect_value(t, c0["Mounts"].(json.Array)[0].(json.Object)["Source"].(json.String), "")
		testing.expect_value(t, c0["Mounts"].(json.Array)[0].(json.Object)["Destination"].(json.String), "/app/config")
	}
}

@(test)
test_security_bridge_buffer_cap_events_data_dup_open_and_cancel :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/dokar_bridge_sec_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	cdir := fmt.aprintf("%s/run/containers", root)
	defer delete(cdir)
	_ = os.make_directory_all(cdir)

	// Part 1: Duplicate conn_id, per-connection buffer cap, and rejecting .Docker_Data during /events
	{
		Rec :: struct {
			mu:       sync.Mutex,
			data_10:  [dynamic]u8,
			data_30:  [dynamic]u8,
			closed_20: bool,
			closed_30: bool,
		}
		rec := Rec{
			data_10 = make([dynamic]u8, 0, 256),
			data_30 = make([dynamic]u8, 0, 256),
		}
		defer {
			delete(rec.data_10)
			delete(rec.data_30)
		}
		rec_send :: proc(
			ctx: rawptr,
			msg_type: vmm.Exec_Msg_Type,
			conn_id: u32,
			payload: []u8,
			cancel_fn: vmm.Docker_Sock_Cancel_Fn = nil,
			cancel_ctx: rawptr = nil,
		) -> bool {
			r := (^Rec)(ctx)
			sync.mutex_lock(&r.mu)
			defer sync.mutex_unlock(&r.mu)
			if msg_type == .Docker_Data {
				if conn_id == 10 do append(&r.data_10, ..payload)
				if conn_id == 30 do append(&r.data_30, ..payload)
			} else if msg_type == .Docker_Close {
				if conn_id == 20 do r.closed_20 = true
				if conn_id == 30 do r.closed_30 = true
			}
			return true
		}

		srv: Server
		server_init(&srv, Config{dokar_home = root, read_only = true, alive_fn = always_alive, events_poll_ms = 30})
		defer server_destroy(&srv)
		h := server_handler(&srv)

		// (a) Duplicate active conn_id on .Docker_Open must be rejected without creating a second slot
		h.on_frame(h.ctx, .Docker_Open, 10, nil, rec_send, &rec)
		h.on_frame(h.ctx, .Docker_Open, 10, nil, rec_send, &rec)
		active_10 := 0
		sync.mutex_lock(&srv.mu)
		for i in 0 ..< MAX_CONNS {
			if srv.conns[i] != nil && srv.conns[i].conn_id == 10 {
				active_10 += 1
			}
		}
		sync.mutex_unlock(&srv.mu)
		testing.expect_value(t, active_10, 1)
		ping_req := "GET /_ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
		h.on_frame(h.ctx, .Docker_Data, 10, transmute([]u8)ping_req, rec_send, &rec)

		// (b) Per-connection buffer cap on len(c.in_buf) + len(local) closes conn_id 20 cleanly
		h.on_frame(h.ctx, .Docker_Open, 20, nil, rec_send, &rec)
		// Send a valid header declaring 4 MiB body, then push > CONN_MAX_BUFFERED_BYTES in chunks
		hdr_20 := fmt.aprintf("POST /_ping HTTP/1.1\r\nHost: localhost\r\nContent-Length: %d\r\n\r\n", HTTP_MAX_BODY_BYTES)
		defer delete(hdr_20)
		h.on_frame(h.ctx, .Docker_Data, 20, transmute([]u8)hdr_20, rec_send, &rec)
		chunk := make([]u8, 256 * 1024)
		defer delete(chunk)
		for i in 0 ..< 18 { // 4.5 MiB > CONN_MAX_BUFFERED_BYTES (4 MiB + 64 KiB)
			_ = i
			h.on_frame(h.ctx, .Docker_Data, 20, chunk, rec_send, &rec)
		}

		// (c) Reject incoming .Docker_Data while streaming /events on conn_id 30
		h.on_frame(h.ctx, .Docker_Open, 30, nil, rec_send, &rec)
		ev_req := "GET /v1.44/events HTTP/1.1\r\nHost: localhost\r\n\r\n"
		h.on_frame(h.ctx, .Docker_Data, 30, transmute([]u8)ev_req, rec_send, &rec)
		for i := 0; i < 100; i += 1 {
			sync.mutex_lock(&rec.mu)
			has_hdr := strings.contains(string(rec.data_30[:]), "Transfer-Encoding: chunked")
			sync.mutex_unlock(&rec.mu)
			if has_hdr do break
			time.sleep(5 * time.Millisecond)
		}
		h.on_frame(h.ctx, .Docker_Data, 30, transmute([]u8)string("unexpected-data-while-streaming"), rec_send, &rec)

		// Wait for conn 10, 20, 30 to complete
		for i := 0; i < 100; i += 1 {
			sync.mutex_lock(&rec.mu)
			done_all := strings.contains(string(rec.data_10[:]), "\r\n\r\nOK") && rec.closed_20 && rec.closed_30
			sync.mutex_unlock(&rec.mu)
			if done_all do break
			time.sleep(10 * time.Millisecond)
		}

		sync.mutex_lock(&rec.mu)
		got_10 := strings.contains(string(rec.data_10[:]), "\r\n\r\nOK")
		got_20_close := rec.closed_20
		got_30_close := rec.closed_30
		sync.mutex_unlock(&rec.mu)
		testing.expect(t, got_10, "conn 10 still served /_ping after duplicate open rejection")
		testing.expect(t, got_20_close, "conn 20 closed on exceeding per-connection buffer cap")
		testing.expect(t, got_30_close, "conn 30 closed when .Docker_Data arrived during /events streaming")
	}

	// Part 2: Stalled UART2 RX cancellation via real vmm.Exec_Bridge (must not deadlock server_close)
	{
		uart2: device.PL011
		uart_mu: sync.Mutex
		wake_req := false
		guest_ready := false // intentionally false so UART2 RX never drains!
		bridge: vmm.Exec_Bridge
		device.pl011_init(&uart2, vmm.exec_uart_on_tx, &bridge)

		srv: Server
		server_init(&srv, Config{dokar_home = root, read_only = true, alive_fn = always_alive})
		defer server_destroy(&srv)
		h := server_handler(&srv)

		ok_start := vmm.exec_bridge_start(&bridge, "", &uart2, &uart_mu, 0, &wake_req, &guest_ready, false, h)
		testing.expect(t, ok_start, "exec_bridge_start docker-only bridge succeeds")
		defer vmm.exec_bridge_stop(&bridge)

		// Saturate bridge.docker_rx_buf to trigger backpressure wait in exec_bridge_docker_send
		sync.mutex_lock(&bridge.docker_rx_mu)
		resize(&bridge.docker_rx_buf, vmm.DOCKER_BRIDGE_MAX_QUEUED + vmm.EXEC_RX_RING_CAP + 64)
		bridge.docker_rx_off = 0
		sync.mutex_unlock(&bridge.docker_rx_mu)

		h.on_frame(h.ctx, .Docker_Open, 40, nil, vmm.exec_bridge_docker_send, &bridge)
		req40 := "GET /_ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
		h.on_frame(h.ctx, .Docker_Data, 40, transmute([]u8)req40, vmm.exec_bridge_docker_send, &bridge)
		time.sleep(25 * time.Millisecond)

		// Close server while bridge is still running and UART2 RX is completely stalled.
		// Without cancellation support in exec_bridge_docker_send, server_close would deadlock forever.
		Close_Job :: struct {
			srv:  ^Server,
			done: bool,
		}
		job := Close_Job{srv = &srv}
		th := thread.create(proc(th: ^thread.Thread) {
			j := (^Close_Job)(th.data)
			server_close(j.srv)
			sync.atomic_store(&j.done, true)
		})
		th.data = &job
		thread.start(th)

		start_t := time.tick_now()
		for !sync.atomic_load(&job.done) && time.duration_milliseconds(time.tick_since(start_t)) < 1500 {
			time.sleep(5 * time.Millisecond)
		}
		testing.expect(t, sync.atomic_load(&job.done), "server_close must not deadlock on stalled UART2 RX")
		thread.join(th)
		thread.destroy(th)
	}
}

@(test)
test_container_inspect_reports_amd64_platform_and_architecture :: proc(t: ^testing.T) {
	home := fmt.aprintf("/tmp/dokar_amd64_api_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(home)
		delete(home)
	}
	cdir := fmt.aprintf("%s/run/containers", home); defer delete(cdir)
	_ = os.make_directory_all(cdir)

	amd64_json := `{"id":"aaaa11112222","name":"amd64-box","pid":4242,"image":"alpine:3.21","command":"uname -m","created_unix":1700000000,"mem_mib":256,"vcpus":2,"ports":[],"mounts":[],"network_mode":"user","status":"running","platform":"linux/amd64","architecture":"amd64"}`
	leg_json := `{"id":"bbbb33334444","name":"arm64-legacy","pid":4242,"image":"alpine:3.21","command":"uname -m","created_unix":1700000000,"mem_mib":256,"vcpus":2,"ports":[],"mounts":[],"network_mode":"user","status":"running"}`
	p1 := fmt.aprintf("%s/aaaa11112222.json", cdir); defer delete(p1)
	p2 := fmt.aprintf("%s/bbbb33334444.json", cdir); defer delete(p2)
	testing.expect(t, os.write_entire_file(p1, transmute([]u8)amd64_json) == nil, "write amd64 state")
	testing.expect(t, os.write_entire_file(p2, transmute([]u8)leg_json) == nil, "write legacy state")

	cfg := Config{
		dokar_home     = home,
		containers_dir = cdir,
		alive_fn       = proc(pid: i32) -> bool { return pid == 4242 },
	}

	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/amd64-box/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		obj := v.(json.Object)
		testing.expect_value(t, obj["Platform"].(json.String), "linux/amd64")
		testing.expect_value(t, obj["Architecture"].(json.String), "amd64")
	}
	{
		sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/arm64-legacy/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
		defer delete(raw)
		testing.expect_value(t, sl, "HTTP/1.1 200 OK")
		v, jerr := json.parse(transmute([]u8)body)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(v)
		obj := v.(json.Object)
		testing.expect_value(t, obj["Platform"].(json.String), "linux/arm64")
		testing.expect_value(t, obj["Architecture"].(json.String), "arm64")
	}
}

@(test)
test_container_inspect_exposes_hostconfig_cap_add_and_cap_drop :: proc(t: ^testing.T) {
	home := fmt.aprintf("/tmp/dokar_caps_api_%d_%d", os.get_pid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(home)
		delete(home)
	}
	cdir := fmt.aprintf("%s/run/containers", home); defer delete(cdir)
	_ = os.make_directory_all(cdir)

	rec_json := `{"id":"cccc11112222","name":"cap-box","pid":4242,"image":"alpine:3.21","command":"sh","created_unix":1700000000,"mem_mib":256,"vcpus":2,"ports":[],"mounts":[],"network_mode":"user","status":"running","cap_add":["SYS_ADMIN"],"cap_drop":["ALL"]}`
	p1 := fmt.aprintf("%s/cccc11112222.json", cdir); defer delete(p1)
	testing.expect(t, os.write_entire_file(p1, transmute([]u8)rec_json) == nil, "write cap state")

	cfg := Config{
		dokar_home     = home,
		containers_dir = cdir,
		alive_fn       = proc(pid: i32) -> bool { return pid == 4242 },
	}

	sl, _, body, raw := exec_raw_req(t, cfg, "GET /v1.44/containers/cap-box/json HTTP/1.1\r\nHost: localhost\r\n\r\n")
	defer delete(raw)
	testing.expect_value(t, sl, "HTTP/1.1 200 OK")
	v, jerr := json.parse(transmute([]u8)body)
	testing.expect_value(t, jerr, json.Error.None)
	defer json.destroy_value(v)
	hc := v.(json.Object)["HostConfig"].(json.Object)
	ca := hc["CapAdd"].(json.Array)
	cd := hc["CapDrop"].(json.Array)
	testing.expect_value(t, len(ca), 1)
	testing.expect_value(t, len(cd), 1)
	testing.expect_value(t, ca[0].(json.String), "SYS_ADMIN")
	testing.expect_value(t, cd[0].(json.String), "ALL")
}
