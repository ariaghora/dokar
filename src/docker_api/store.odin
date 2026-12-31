package docker_api

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

import "../oci"

when ODIN_OS == .Darwin {
	foreign import libsystem_dapi "system:System.framework"

	@(private = "file")
	PROC_PIDT_SHORTBSDINFO :: c.int(13)
	@(private = "file")
	DARWIN_SZOMB :: u32(5)
	@(private = "file")
	DARWIN_PROC_FLAG_INEXIT :: u32(4)

	@(private = "file")
	Proc_BSD_Short_Info :: struct {
		pbsi_pid:    u32,
		pbsi_ppid:   u32,
		pbsi_pgid:   u32,
		pbsi_status: u32,
		pbsi_comm:   [16]u8,
		pbsi_flags:  u32,
		pbsi_uid:    u32,
		pbsi_gid:    u32,
		pbsi_ruid:   u32,
		pbsi_rgid:   u32,
		pbsi_svuid:  u32,
		pbsi_svgid:  u32,
		pbsi_rfu:    u32,
	}

	@(default_calling_convention = "c")
	foreign libsystem_dapi {
		proc_pidinfo :: proc(pid: c.int, flavor: c.int, arg: u64, buffer: rawptr, buffersize: c.int) -> c.int ---
	}
}

BUILTIN_BRIDGE_NETWORK_ID :: "000000000001"
BUILTIN_NONE_NETWORK_ID   :: "000000000002"
BUILTIN_BRIDGE_SUBNET     :: "10.0.2.0/24"
BUILTIN_BRIDGE_GATEWAY    :: "10.0.2.2"
BUILTIN_BRIDGE_IP         :: "10.0.2.15"
BUILTIN_BRIDGE_MAC        :: "52:54:00:12:34:56"

PID_Alive_Fn :: #type proc(pid: i32) -> bool

Config :: struct {
	dokar_home:     string,
	containers_dir: string, // optional override; default <dokar_home>/run/containers
	networks_dir:   string, // optional override; default <dokar_home>/networks
	oci_dir:        string, // optional override; default <dokar_home>/oci
	read_only:      bool,
	server_version: string, // default "0.2.0"
	kernel_version: string, // default "linux-arm64"
	alive_fn:       PID_Alive_Fn,
	events_poll_ms: int,    // default 300
	expose_sensitive: bool, // default false: redact cross-container Config.Env, host Mounts[].Source, and host State.Pid
}

Label_KV :: struct {
	key:   string,
	value: string,
}

Mount_Info :: struct {
	kind:        string, // "bind", "volume", "docker_sock"
	name:        string,
	source:      string,
	destination: string,
	read_only:   bool,
}

Port_Binding :: struct {
	host_ip:        string,
	host_port:      u16,
	container_port: u16,
	proto:          string, // "tcp" or "udp"
}

Health_Log_Entry :: struct {
	start:     string,
	end:       string,
	exit_code: int,
	output:    string,
}

Health_State :: struct {
	status:         string, // "", "starting", "healthy", "unhealthy"
	failing_streak: int,
	log:            []Health_Log_Entry,
}

Container_Info :: struct {
	id:                  string,
	name:                string,
	pid:                 i32,
	image:               string,
	command:             string,
	created_unix:        i64,
	finished_unix:       i64,
	mem_mib:             u64,
	vcpus:               u32,
	ports:               []string,
	mounts:              []Mount_Info,
	network_mode:        string,
	read_only:           bool,
	status:              string, // effective status: "running", "exited", "created"
	exit_code:           int,
	argv:                []string,
	entrypoint:          string,
	has_entrypoint:      bool,
	env:                 []string,
	workdir:             string,
	hostname:            string,
	user:                string,
	tty:                 bool,
	interactive:         bool,
	restart_policy:      string,
	restart_max_retries: int,
	restart_count:       int,
	extra_hosts:         []string,
	cap_add:             []string,
	cap_drop:            []string,
	platform:            string,
	architecture:        string,
	network_id:          string,
	network_ip:          string,
	network_gateway:     string,
	network_mac:         string,
	network_aliases:     []string,
	labels:              []Label_KV,
	health:              Health_State,
}

Peer_Info :: struct {
	id:      string,
	name:    string,
	ip:      string,
	mac:     string,
	aliases: []string,
	pid:     i32,
}

Network_Info :: struct {
	id:         string,
	name:       string,
	driver:     string,
	subnet:     string,
	gateway:    string,
	created_at: string,
	builtin:    bool,
	labels:     []Label_KV,
}

Image_Info :: struct {
	id:           string,
	repo_tags:    []string,
	repo_digests: []string,
	created:      i64,
	size:         i64,
	labels:       []Label_KV,
}

default_pid_alive :: proc(pid: i32) -> bool {
	if pid <= 0 {
		return false
	}
	rc := posix.kill(posix.pid_t(pid), .NONE)
	if rc != .OK {
		err := posix.errno()
		return err == .EPERM
	}
	when ODIN_OS == .Darwin {
		info: Proc_BSD_Short_Info
		n := proc_pidinfo(c.int(pid), PROC_PIDT_SHORTBSDINFO, 0, &info, c.int(size_of(info)))
		if n <= 0 {
			return posix.errno() == .EPERM
		}
		if info.pbsi_status == DARWIN_SZOMB || (info.pbsi_flags & DARWIN_PROC_FLAG_INEXIT) != 0 {
			return false
		}
	}
	return true
}

@(private)
join_path :: proc(dir, file: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_right(dir, "/")
	if len(trimmed) == 0 {
		return strings.clone(file, allocator)
	}
	return fmt.aprintf("%s/%s", trimmed, file, allocator = allocator)
}

resolve_containers_dir :: proc(cfg: Config, allocator := context.allocator) -> string {
	if len(cfg.containers_dir) > 0 {
		return strings.clone(cfg.containers_dir, allocator)
	}
	run_dir := join_path(cfg.dokar_home, "run", allocator)
	defer delete(run_dir, allocator)
	return join_path(run_dir, "containers", allocator)
}

resolve_networks_dir :: proc(cfg: Config, allocator := context.allocator) -> string {
	if len(cfg.networks_dir) > 0 {
		return strings.clone(cfg.networks_dir, allocator)
	}
	return join_path(cfg.dokar_home, "networks", allocator)
}

resolve_oci_dir :: proc(cfg: Config, allocator := context.allocator) -> string {
	if len(cfg.oci_dir) > 0 {
		return strings.clone(cfg.oci_dir, allocator)
	}
	return join_path(cfg.dokar_home, "oci", allocator)
}

destroy_labels :: proc(labels: []Label_KV, allocator := context.allocator) {
	for l in labels {
		delete(l.key, allocator)
		delete(l.value, allocator)
	}
	delete(labels, allocator)
}

destroy_health_state :: proc(h: ^Health_State, allocator := context.allocator) {
	delete(h.status, allocator)
	for e in h.log {
		delete(e.start, allocator)
		delete(e.end, allocator)
		delete(e.output, allocator)
	}
	delete(h.log, allocator)
	h^ = {}
}

destroy_container_info :: proc(c: ^Container_Info, allocator := context.allocator) {
	delete(c.id, allocator)
	delete(c.name, allocator)
	delete(c.image, allocator)
	delete(c.command, allocator)
	for p in c.ports do delete(p, allocator)
	delete(c.ports, allocator)
	for m in c.mounts {
		delete(m.kind, allocator)
		delete(m.name, allocator)
		delete(m.source, allocator)
		delete(m.destination, allocator)
	}
	delete(c.mounts, allocator)
	delete(c.network_mode, allocator)
	delete(c.status, allocator)
	for a in c.argv do delete(a, allocator)
	delete(c.argv, allocator)
	delete(c.entrypoint, allocator)
	for e in c.env do delete(e, allocator)
	delete(c.env, allocator)
	delete(c.workdir, allocator)
	delete(c.hostname, allocator)
	delete(c.user, allocator)
	delete(c.restart_policy, allocator)
	for eh in c.extra_hosts do delete(eh, allocator)
	delete(c.extra_hosts, allocator)
	for ca in c.cap_add do delete(ca, allocator)
	delete(c.cap_add, allocator)
	for cd in c.cap_drop do delete(cd, allocator)
	delete(c.cap_drop, allocator)
	delete(c.platform, allocator)
	delete(c.architecture, allocator)
	delete(c.network_id, allocator)
	delete(c.network_ip, allocator)
	delete(c.network_gateway, allocator)
	delete(c.network_mac, allocator)
	for na in c.network_aliases do delete(na, allocator)
	delete(c.network_aliases, allocator)
	destroy_labels(c.labels, allocator)
	destroy_health_state(&c.health, allocator)
	c^ = {}
}

destroy_container_infos :: proc(list: []Container_Info, allocator := context.allocator) {
	for &c in list {
		destroy_container_info(&c, allocator)
	}
	delete(list, allocator)
}

destroy_peer_infos :: proc(list: []Peer_Info, allocator := context.allocator) {
	for p in list {
		delete(p.id, allocator)
		delete(p.name, allocator)
		delete(p.ip, allocator)
		delete(p.mac, allocator)
		for a in p.aliases do delete(a, allocator)
		delete(p.aliases, allocator)
	}
	delete(list, allocator)
}

destroy_network_info :: proc(n: ^Network_Info, allocator := context.allocator) {
	delete(n.id, allocator)
	delete(n.name, allocator)
	delete(n.driver, allocator)
	delete(n.subnet, allocator)
	delete(n.gateway, allocator)
	delete(n.created_at, allocator)
	destroy_labels(n.labels, allocator)
	n^ = {}
}

destroy_network_infos :: proc(list: []Network_Info, allocator := context.allocator) {
	for &n in list {
		destroy_network_info(&n, allocator)
	}
	delete(list, allocator)
}

destroy_image_infos :: proc(list: []Image_Info, allocator := context.allocator) {
	for img in list {
		delete(img.id, allocator)
		for rt in img.repo_tags do delete(rt, allocator)
		delete(img.repo_tags, allocator)
		for rd in img.repo_digests do delete(rd, allocator)
		delete(img.repo_digests, allocator)
		destroy_labels(img.labels, allocator)
	}
	delete(list, allocator)
}

@(private)
jstr :: proc(obj: json.Object, key: string, allocator: mem.Allocator) -> string {
	if v, ok := obj[key]; ok {
		if s, is_s := v.(json.String); is_s {
			return strings.clone(s, allocator)
		}
	}
	return ""
}

@(private)
ji64 :: proc(obj: json.Object, key: string) -> i64 {
	if v, ok := obj[key]; ok {
		#partial switch x in v {
		case json.Integer: return i64(x)
		case json.Float:   return i64(x)
		}
	}
	return 0
}

@(private)
jbool :: proc(obj: json.Object, key: string) -> bool {
	if v, ok := obj[key]; ok {
		if b, is_b := v.(json.Boolean); is_b {
			return b
		}
	}
	return false
}

@(private)
jstr_array :: proc(obj: json.Object, key: string, allocator: mem.Allocator) -> []string {
	v, ok := obj[key]
	if !ok do return nil
	arr, is_arr := v.(json.Array)
	if !is_arr || len(arr) == 0 do return nil
	out := make([dynamic]string, 0, len(arr), allocator)
	for elem in arr {
		if s, is_s := elem.(json.String); is_s {
			append(&out, strings.clone(s, allocator))
		}
	}
	return out[:]
}

@(private)
jlabels :: proc(obj: json.Object, key: string, allocator: mem.Allocator) -> []Label_KV {
	v, ok := obj[key]
	if !ok do return nil
	lobj, is_obj := v.(json.Object)
	if !is_obj || len(lobj) == 0 do return nil
	out := make([dynamic]Label_KV, 0, len(lobj), allocator)
	for k, lv in lobj {
		if vs, is_s := lv.(json.String); is_s {
			append(&out, Label_KV{
				key   = strings.clone(k, allocator),
				value = strings.clone(vs, allocator),
			})
		}
	}
	slice.sort_by(out[:], proc(a, b: Label_KV) -> bool {
		return a.key < b.key
	})
	return out[:]
}

is_default_bridge_mode :: proc(mode: string) -> bool {
	return len(mode) == 0 || mode == "bridge" || mode == "default" || mode == "user"
}

docker_network_name :: proc(network_mode: string) -> string {
	if is_default_bridge_mode(network_mode) {
		return "bridge"
	}
	return network_mode
}

@(private)
load_container_file :: proc(
	path: string,
	alive_fn: PID_Alive_Fn,
	allocator: mem.Allocator,
) -> (c: Container_Info, ok: bool) {
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return {}, false
	}
	defer delete(data, allocator)

	val, jerr := json.parse(data, allocator = allocator)
	if jerr != .None {
		return {}, false
	}
	defer json.destroy_value(val, allocator)

	obj, is_obj := val.(json.Object)
	if !is_obj {
		return {}, false
	}

	c.id = jstr(obj, "id", allocator)
	if len(c.id) == 0 {
		destroy_container_info(&c, allocator)
		return {}, false
	}
	c.name = jstr(obj, "name", allocator)
	c.pid = i32(ji64(obj, "pid"))
	c.image = jstr(obj, "image", allocator)
	c.command = jstr(obj, "command", allocator)
	c.created_unix = ji64(obj, "created_unix")
	c.finished_unix = ji64(obj, "finished_unix")
	c.mem_mib = u64(max(ji64(obj, "mem_mib"), 0))
	vc := ji64(obj, "vcpus")
	c.vcpus = u32(vc) if vc > 0 else 1
	c.ports = jstr_array(obj, "ports", allocator)
	c.network_mode = jstr(obj, "network_mode", allocator)
	c.read_only = jbool(obj, "read_only")
	c.exit_code = int(ji64(obj, "exit_code"))
	c.argv = jstr_array(obj, "argv", allocator)
	c.entrypoint = jstr(obj, "entrypoint", allocator)
	c.has_entrypoint = jbool(obj, "has_entrypoint")
	c.env = jstr_array(obj, "env", allocator)
	c.workdir = jstr(obj, "workdir", allocator)
	c.hostname = jstr(obj, "hostname", allocator)
	c.user = jstr(obj, "user", allocator)
	c.tty = jbool(obj, "tty")
	c.interactive = jbool(obj, "interactive")
	c.restart_policy = jstr(obj, "restart_policy", allocator)
	if len(c.restart_policy) == 0 {
		delete(c.restart_policy, allocator)
		c.restart_policy = strings.clone("no", allocator)
	}
	c.restart_max_retries = int(max(ji64(obj, "restart_max_retries"), 0))
	c.restart_count = int(max(ji64(obj, "restart_count"), 0))
	c.extra_hosts = jstr_array(obj, "extra_hosts", allocator)
	c.cap_add = jstr_array(obj, "cap_add", allocator)
	c.cap_drop = jstr_array(obj, "cap_drop", allocator)
	plat_raw := jstr(obj, "platform", allocator)
	if len(plat_raw) == 0 {
		delete(plat_raw, allocator)
		plat_raw = jstr(obj, "architecture", allocator)
	}
	if len(plat_raw) > 0 {
		if norm_os, norm_arch, pok := oci.normalize_platform(plat_raw); pok {
			c.platform = strings.clone(oci.canonical_platform(norm_os, norm_arch), allocator)
			c.architecture = strings.clone(norm_arch, allocator)
		} else {
			c.platform = strings.clone("linux/arm64", allocator)
			c.architecture = strings.clone("arm64", allocator)
		}
	} else {
		c.platform = strings.clone("linux/arm64", allocator)
		c.architecture = strings.clone("arm64", allocator)
	}
	delete(plat_raw, allocator)
	c.network_id = jstr(obj, "network_id", allocator)
	c.network_ip = jstr(obj, "network_ip", allocator)
	c.network_gateway = jstr(obj, "network_gateway", allocator)
	c.network_mac = jstr(obj, "network_mac", allocator)
	c.network_aliases = jstr_array(obj, "network_aliases", allocator)
	c.labels = jlabels(obj, "labels", allocator)

	if mv, has_m := obj["mounts"]; has_m {
		if marr, is_arr := mv.(json.Array); is_arr && len(marr) > 0 {
			mlist := make([dynamic]Mount_Info, 0, len(marr), allocator)
			for elem in marr {
				if mobj, is_mobj := elem.(json.Object); is_mobj {
					mt := jstr(mobj, "type", allocator)
					if len(mt) == 0 {
						delete(mt, allocator)
						mt = strings.clone("bind", allocator)
					}
					append(&mlist, Mount_Info{
						kind        = mt,
						name        = jstr(mobj, "name", allocator),
						source      = jstr(mobj, "source", allocator),
						destination = jstr(mobj, "destination", allocator),
						read_only   = jbool(mobj, "read_only"),
					})
				}
			}
			c.mounts = mlist[:]
		}
	}

	if hv, has_h := obj["health"]; has_h {
		if hobj, is_hobj := hv.(json.Object); is_hobj {
			hst := jstr(hobj, "status", allocator)
			if len(hst) > 0 {
				c.health.status = hst
				c.health.failing_streak = int(max(ji64(hobj, "failing_streak"), 0))
				if lv, has_l := hobj["log"]; has_l {
					if larr, is_larr := lv.(json.Array); is_larr && len(larr) > 0 {
						entries := make([dynamic]Health_Log_Entry, 0, len(larr), allocator)
						for elem in larr {
							if eobj, is_eobj := elem.(json.Object); is_eobj {
								append(&entries, Health_Log_Entry{
									start     = jstr(eobj, "start", allocator),
									end       = jstr(eobj, "end", allocator),
									exit_code = int(ji64(eobj, "exit_code")),
									output    = jstr(eobj, "output", allocator),
								})
							}
						}
						c.health.log = entries[:]
					}
				}
			} else {
				delete(hst, allocator)
			}
		}
	}

	raw_st := jstr(obj, "status", allocator)
	defer delete(raw_st, allocator)
	eff_alive: PID_Alive_Fn = alive_fn if alive_fn != nil else PID_Alive_Fn(default_pid_alive)
	if raw_st == "exited" {
		c.status = strings.clone("exited", allocator)
		c.pid = 0
	} else if raw_st == "created" {
		c.status = strings.clone("created", allocator)
		c.pid = 0
	} else if c.pid > 0 && eff_alive(c.pid) {
		c.status = strings.clone("running", allocator)
	} else {
		c.status = strings.clone("exited", allocator)
		c.pid = 0
	}
	return c, true
}

// Reads containers from <dokar_home>/run/containers/*.json (read-only, never mutates disk).
read_containers :: proc(
	cfg: Config,
	include_exited: bool,
	allocator := context.allocator,
) -> []Container_Info {
	cdir := resolve_containers_dir(cfg, allocator)
	defer delete(cdir, allocator)
	if len(cdir) == 0 || !os.is_dir(cdir) {
		return nil
	}
	entries, derr := os.read_all_directory_by_path(cdir, allocator)
	if derr != nil {
		return nil
	}
	defer os.file_info_slice_delete(entries, allocator)

	out := make([dynamic]Container_Info, 0, len(entries), allocator)
	for fi in entries {
		if fi.type == .Directory || strings.has_prefix(fi.name, ".tmp-") || !strings.has_suffix(fi.name, ".json") {
			continue
		}
		fpath := join_path(cdir, fi.name, allocator)
		rec, lok := load_container_file(fpath, cfg.alive_fn, allocator)
		delete(fpath, allocator)
		if !lok {
			continue
		}
		if !include_exited && rec.status != "running" {
			destroy_container_info(&rec, allocator)
			continue
		}
		append(&out, rec)
	}

	slice.sort_by(out[:], proc(a, b: Container_Info) -> bool {
		if a.created_unix != b.created_unix {
			return a.created_unix > b.created_unix
		}
		return a.id > b.id
	})
	return out[:]
}

@(private)
load_network_file :: proc(mpath: string, fallback_name: string, allocator: mem.Allocator) -> (rec: Network_Info, ok: bool) {
	data, rerr := os.read_entire_file(mpath, allocator)
	if rerr != nil do return {}, false
	defer delete(data, allocator)

	val, jerr := json.parse(data, allocator = allocator)
	if jerr != .None do return {}, false
	defer json.destroy_value(val, allocator)

	obj, is_obj := val.(json.Object)
	if !is_obj do return {}, false

	rec.id = jstr(obj, "id", allocator)
	rec.name = jstr(obj, "name", allocator)
	if len(rec.name) == 0 {
		delete(rec.name, allocator)
		rec.name = strings.clone(fallback_name, allocator)
	}
	rec.driver = jstr(obj, "driver", allocator)
	if len(rec.driver) == 0 {
		delete(rec.driver, allocator)
		rec.driver = strings.clone("bridge", allocator)
	}
	rec.subnet = jstr(obj, "subnet", allocator)
	rec.gateway = jstr(obj, "gateway", allocator)
	rec.created_at = jstr(obj, "created_at", allocator)
	if len(rec.created_at) == 0 {
		delete(rec.created_at, allocator)
		cu := ji64(obj, "created_unix")
		rec.created_at = format_unix_rfc3339(cu, allocator) if cu > 0 else strings.clone("0001-01-01T00:00:00Z", allocator)
	}
	rec.labels = jlabels(obj, "labels", allocator)
	if len(rec.id) == 0 || len(rec.name) == 0 {
		destroy_network_info(&rec, allocator)
		return {}, false
	}
	return rec, true
}

read_networks :: proc(cfg: Config, allocator := context.allocator) -> []Network_Info {
	out := make([dynamic]Network_Info, 0, 8, allocator)
	append(&out, Network_Info{
		id         = strings.clone(BUILTIN_BRIDGE_NETWORK_ID, allocator),
		name       = strings.clone("bridge", allocator),
		driver     = strings.clone("bridge", allocator),
		subnet     = strings.clone(BUILTIN_BRIDGE_SUBNET, allocator),
		gateway    = strings.clone(BUILTIN_BRIDGE_GATEWAY, allocator),
		created_at = strings.clone("0001-01-01T00:00:00Z", allocator),
		builtin    = true,
	})
	append(&out, Network_Info{
		id         = strings.clone(BUILTIN_NONE_NETWORK_ID, allocator),
		name       = strings.clone("none", allocator),
		driver     = strings.clone("null", allocator),
		created_at = strings.clone("0001-01-01T00:00:00Z", allocator),
		builtin    = true,
	})

	ndir := resolve_networks_dir(cfg, allocator)
	defer delete(ndir, allocator)
	if len(ndir) == 0 || !os.is_dir(ndir) {
		return out[:]
	}
	entries, derr := os.read_all_directory_by_path(ndir, allocator)
	if derr != nil {
		return out[:]
	}
	defer os.file_info_slice_delete(entries, allocator)

	user_nets := make([dynamic]Network_Info, 0, len(entries), allocator)
	defer delete(user_nets)

	for fi in entries {
		if strings.has_prefix(fi.name, ".") {
			continue
		}
		if fi.type == .Directory {
			sub := join_path(ndir, fi.name, allocator)
			mpath := join_path(sub, "meta.json", allocator)
			delete(sub, allocator)
			if os.is_file(mpath) {
				if rec, ok := load_network_file(mpath, fi.name, allocator); ok {
					append(&user_nets, rec)
				}
			}
			delete(mpath, allocator)
		} else if strings.has_suffix(fi.name, ".json") {
			mpath := join_path(ndir, fi.name, allocator)
			base := fi.name[:len(fi.name) - 5]
			if rec, ok := load_network_file(mpath, base, allocator); ok {
				append(&user_nets, rec)
			}
			delete(mpath, allocator)
		}
	}

	slice.sort_by(user_nets[:], proc(a, b: Network_Info) -> bool {
		return a.name < b.name
	})
	for r in user_nets {
		append(&out, r)
	}
	return out[:]
}

read_network_peers :: proc(
	cfg: Config,
	net_name: string,
	allocator := context.allocator,
) -> []Peer_Info {
	if len(net_name) == 0 || net_name == "bridge" || net_name == "none" {
		return nil
	}
	ndir := resolve_networks_dir(cfg, allocator)
	defer delete(ndir, allocator)
	net_dir := join_path(ndir, net_name, allocator)
	defer delete(net_dir, allocator)
	pdir := join_path(net_dir, "peers", allocator)
	defer delete(pdir, allocator)
	if !os.is_dir(pdir) {
		return nil
	}
	entries, derr := os.read_all_directory_by_path(pdir, allocator)
	if derr != nil {
		return nil
	}
	defer os.file_info_slice_delete(entries, allocator)

	eff_alive: PID_Alive_Fn = cfg.alive_fn if cfg.alive_fn != nil else PID_Alive_Fn(default_pid_alive)
	out := make([dynamic]Peer_Info, 0, len(entries), allocator)
	for fi in entries {
		if fi.type == .Directory || !strings.has_suffix(fi.name, ".peer") || strings.has_prefix(fi.name, ".tmp-") {
			continue
		}
		fpath := join_path(pdir, fi.name, allocator)
		data, rerr := os.read_entire_file(fpath, allocator)
		delete(fpath, allocator)
		if rerr != nil {
			continue
		}
		p := Peer_Info{}
		aliases := make([dynamic]string, 0, 2, allocator)
		lines := strings.split_lines(string(data), allocator)
		for line in lines {
			tr := strings.trim_space(line)
			if strings.has_prefix(tr, "id=") {
				delete(p.id, allocator)
				p.id = strings.clone(tr[3:], allocator)
			} else if strings.has_prefix(tr, "name=") {
				delete(p.name, allocator)
				p.name = strings.clone(tr[5:], allocator)
			} else if strings.has_prefix(tr, "ip=") {
				delete(p.ip, allocator)
				p.ip = strings.clone(tr[3:], allocator)
			} else if strings.has_prefix(tr, "mac=") {
				delete(p.mac, allocator)
				p.mac = strings.clone(tr[4:], allocator)
			} else if strings.has_prefix(tr, "pid=") {
				if pv, pok := strconv.parse_int(tr[4:]); pok {
					p.pid = i32(pv)
				}
			} else if strings.has_prefix(tr, "aliases=") {
				araw := tr[8:]
				if len(araw) > 0 {
					parts := strings.split(araw, ",", allocator)
					for a in parts {
						at := strings.trim_space(a)
						if len(at) > 0 {
							append(&aliases, strings.clone(at, allocator))
						}
					}
					delete(parts, allocator)
				}
			}
		}
		delete(lines, allocator)
		delete(data, allocator)
		p.aliases = aliases[:]

		if len(p.id) == 0 || (p.pid > 0 && !eff_alive(p.pid)) {
			delete(p.id, allocator)
			delete(p.name, allocator)
			delete(p.ip, allocator)
			delete(p.mac, allocator)
			for a in p.aliases do delete(a, allocator)
			delete(p.aliases, allocator)
			continue
		}
		append(&out, p)
	}
	return out[:]
}

// Reads images from the OCI store under <dokar_home>/oci without ever creating directories.
read_images :: proc(cfg: Config, allocator := context.allocator) -> []Image_Info {
	oci_dir := resolve_oci_dir(cfg, allocator)
	defer delete(oci_dir, allocator)
	idx_path := join_path(oci_dir, "index.dat", allocator)
	has_idx := os.is_file(idx_path)
	delete(idx_path, allocator)
	if !has_idx {
		return nil
	}

	store, serr := oci.store_open(oci_dir, allocator)
	if serr != .None {
		return nil
	}
	defer oci.store_close(&store)

	summaries := oci.list_images(&store, allocator)
	defer oci.image_summaries_destroy(summaries, allocator)
	if len(summaries) == 0 {
		return nil
	}

	out := make([dynamic]Image_Info, 0, len(summaries), allocator)
	for s in summaries {
		img_id := s.config_digest if len(s.config_digest) > 0 else s.manifest_digest
		tags := make([]string, 1, allocator)
		if len(s.display_name) > 0 && len(s.tag) > 0 && s.display_name != "<none>" && s.tag != "<none>" {
			tags[0] = fmt.aprintf("%s:%s", s.display_name, s.tag, allocator = allocator)
		} else if len(s.display_name) > 0 && s.display_name != "<none>" {
			tags[0] = strings.clone(s.display_name, allocator)
		} else {
			tags[0] = strings.clone("<none>:<none>", allocator)
		}

		digests: []string
		if len(s.repository) > 0 && len(s.manifest_digest) > 0 {
			digests = make([]string, 1, allocator)
			digests[0] = fmt.aprintf("%s@%s", s.repository, s.manifest_digest, allocator = allocator)
		}

		labels: []Label_KV
		if len(s.config_digest) > 0 {
			if bpath, bok := oci.store_blob_path(&store, s.config_digest, allocator); bok {
				if raw, rerr := os.read_entire_file(bpath, allocator); rerr == nil {
					if icfg, perr := oci.parse_image_config(raw, allocator); perr == .None {
						if len(icfg.labels) > 0 {
							ll := make([]Label_KV, len(icfg.labels), allocator)
							for l, i in icfg.labels {
								ll[i] = Label_KV{
									key   = strings.clone(l.key, allocator),
									value = strings.clone(l.value, allocator),
								}
							}
							slice.sort_by(ll, proc(a, b: Label_KV) -> bool {
								return a.key < b.key
							})
							labels = ll
						}
						oci.image_config_destroy(&icfg, allocator)
					}
					delete(raw, allocator)
				}
				delete(bpath, allocator)
			}
		}

		append(&out, Image_Info{
			id           = strings.clone(img_id, allocator),
			repo_tags    = tags,
			repo_digests = digests,
			created      = s.pulled_at,
			size         = i64(s.total_size),
			labels       = labels,
		})
	}
	return out[:]
}

// Parses a dokar state port string like "127.0.0.1:8080->80/tcp" into a Port_Binding.
parse_port_binding :: proc(spec: string) -> (pb: Port_Binding, ok: bool) {
	arrow := strings.index(spec, "->")
	if arrow <= 0 {
		return {}, false
	}
	left := spec[:arrow]
	right := spec[arrow + 2:]

	proto := "tcp"
	cport_str := right
	if slash := strings.index_byte(right, '/'); slash >= 0 {
		cport_str = right[:slash]
		proto = right[slash + 1:]
	}
	cp, cpok := strconv.parse_u64(cport_str)
	if !cpok || cp == 0 || cp > 65535 {
		return {}, false
	}

	host_ip := "127.0.0.1"
	hport_str := left
	if colon := strings.last_index_byte(left, ':'); colon >= 0 {
		host_ip = left[:colon]
		hport_str = left[colon + 1:]
	}
	hp, hpok := strconv.parse_u64(hport_str)
	if !hpok || hp > 65535 {
		return {}, false
	}

	return Port_Binding{
		host_ip        = host_ip,
		host_port      = u16(hp),
		container_port = u16(cp),
		proto          = proto,
	}, true
}

parse_cidr_prefix_len :: proc(subnet: string) -> int {
	if slash := strings.index_byte(subnet, '/'); slash >= 0 {
		if p, ok := strconv.parse_int(subnet[slash + 1:]); ok && p >= 0 && p <= 32 {
			return p
		}
	}
	return 24
}

format_unix_rfc3339 :: proc(epoch: i64, allocator := context.allocator) -> string {
	secs_per_day :: i64(86400)
	z := epoch / secs_per_day
	rem := epoch % secs_per_day
	if rem < 0 {
		rem += secs_per_day
		z -= 1
	}
	z += 719468
	era := (z if z >= 0 else z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + (3 if mp < 10 else -9)
	if m <= 2 {
		y += 1
	}
	hh := rem / 3600
	mm := (rem % 3600) / 60
	ss := rem % 60
	return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, hh, mm, ss, allocator = allocator)
}
