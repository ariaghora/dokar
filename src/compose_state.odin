package dokar

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"

// =============================================================================
// Daemonless Compose Project Metadata ($DOKAR_HOME/compose/<project>/project.json)
// =============================================================================

Compose_Tracked_Service :: struct {
	service:        string,
	container_name: string,
	container_id:   string,
	image:          string,
	labels:         []string,
}

Compose_Tracked_Resource :: struct {
	key:      string,
	name:     string,
	external: bool,
}

Compose_Project_State :: struct {
	name:          string,
	project_dir:   string,
	compose_files: []string,
	updated_unix:  i64,
	networks:      []Compose_Tracked_Resource,
	volumes:       []Compose_Tracked_Resource,
	services:      []Compose_Tracked_Service,
}

destroy_compose_tracked_service :: proc(s: ^Compose_Tracked_Service, allocator := context.allocator) {
	delete(s.service, allocator)
	delete(s.container_name, allocator)
	delete(s.container_id, allocator)
	delete(s.image, allocator)
	for l in s.labels do delete(l, allocator)
	delete(s.labels, allocator)
	s^ = {}
}

destroy_compose_project_state :: proc(st: ^Compose_Project_State, allocator := context.allocator) {
	delete(st.name, allocator)
	delete(st.project_dir, allocator)
	for f in st.compose_files do delete(f, allocator)
	delete(st.compose_files, allocator)
	for n in st.networks {
		delete(n.key, allocator)
		delete(n.name, allocator)
	}
	delete(st.networks, allocator)
	for v in st.volumes {
		delete(v.key, allocator)
		delete(v.name, allocator)
	}
	delete(st.volumes, allocator)
	for &s in st.services {
		destroy_compose_tracked_service(&s, allocator)
	}
	delete(st.services, allocator)
	st^ = {}
}

destroy_compose_project_states :: proc(states: []Compose_Project_State, allocator := context.allocator) {
	for &st in states {
		destroy_compose_project_state(&st, allocator)
	}
	delete(states, allocator)
}

// Strictly validates Compose project names: ^[a-z0-9][a-z0-9_-]*$
is_valid_compose_project_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 {
		return false
	}
	first := name[0]
	if !((first >= 'a' && first <= 'z') || (first >= '0' && first <= '9')) {
		return false
	}
	for i := 1; i < len(name); i += 1 {
		ch := name[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-') {
			return false
		}
	}
	return true
}

// Returns <data_dir>/compose without creating directories.
resolve_compose_dir :: proc(env: Env_Paths, allocator := context.allocator) -> string {
	data_dir := resolve_data_dir_from_env(env, allocator)
	defer delete(data_dir, allocator)
	return join_dir_file(data_dir, "compose", allocator)
}

compose_project_dir_path :: proc(compose_dir, project_name: string, allocator := context.allocator) -> string {
	return join_dir_file(compose_dir, project_name, allocator)
}

compose_project_state_path :: proc(compose_dir, project_name: string, allocator := context.allocator) -> string {
	pdir := compose_project_dir_path(compose_dir, project_name, allocator)
	defer delete(pdir, allocator)
	return join_dir_file(pdir, "project.json", allocator)
}

marshal_compose_project_state_json :: proc(st: Compose_Project_State, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "{\n  \"name\": ")
	write_json_escaped_string(&sb, st.name)
	strings.write_string(&sb, ",\n  \"project_dir\": ")
	write_json_escaped_string(&sb, st.project_dir)
	strings.write_string(&sb, ",\n  \"compose_files\": [")
	for f, i in st.compose_files {
		if i > 0 do strings.write_string(&sb, ", ")
		write_json_escaped_string(&sb, f)
	}
	fmt.sbprintf(&sb, "],\n  \"updated_unix\": %d,\n  \"networks\": [", st.updated_unix)
	for n, i in st.networks {
		if i > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, "{\"key\": ")
		write_json_escaped_string(&sb, n.key)
		strings.write_string(&sb, ", \"name\": ")
		write_json_escaped_string(&sb, n.name)
		fmt.sbprintf(&sb, ", \"external\": %s}", "true" if n.external else "false")
	}
	strings.write_string(&sb, "],\n  \"volumes\": [")
	for v, i in st.volumes {
		if i > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, "{\"key\": ")
		write_json_escaped_string(&sb, v.key)
		strings.write_string(&sb, ", \"name\": ")
		write_json_escaped_string(&sb, v.name)
		fmt.sbprintf(&sb, ", \"external\": %s}", "true" if v.external else "false")
	}
	strings.write_string(&sb, "],\n  \"services\": [\n")
	for s, i in st.services {
		if i > 0 do strings.write_string(&sb, ",\n")
		strings.write_string(&sb, "    {\"service\": ")
		write_json_escaped_string(&sb, s.service)
		strings.write_string(&sb, ", \"container_name\": ")
		write_json_escaped_string(&sb, s.container_name)
		strings.write_string(&sb, ", \"container_id\": ")
		write_json_escaped_string(&sb, s.container_id)
		strings.write_string(&sb, ", \"image\": ")
		write_json_escaped_string(&sb, s.image)
		strings.write_string(&sb, ", \"labels\": [")
		for l, j in s.labels {
			if j > 0 do strings.write_string(&sb, ", ")
			write_json_escaped_string(&sb, l)
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, "\n  ]\n}\n")
	return strings.to_string(sb)
}

@(private = "file")
json_obj_string :: proc(obj: json.Object, key: string, allocator := context.allocator) -> string {
	if v, ok := obj[key]; ok {
		if s, sok := v.(json.String); sok {
			return strings.clone(s, allocator)
		}
	}
	return strings.clone("", allocator)
}

@(private = "file")
json_obj_bool :: proc(obj: json.Object, key: string) -> bool {
	if v, ok := obj[key]; ok {
		if b, bok := v.(json.Boolean); bok {
			return b
		}
	}
	return false
}

@(private = "file")
json_obj_i64 :: proc(obj: json.Object, key: string) -> i64 {
	if v, ok := obj[key]; ok {
		if n, nok := v.(json.Integer); nok {
			return n
		}
		if f, fok := v.(json.Float); fok {
			return i64(f)
		}
	}
	return 0
}

unmarshal_compose_project_state_json :: proc(
	raw: []u8,
	allocator := context.allocator,
) -> (
	st: Compose_Project_State,
	ok: bool,
) {
	parsed, perr := json.parse(raw, allocator = allocator)
	if perr != .None {
		return {}, false
	}
	defer json.destroy_value(parsed, allocator)

	root, is_obj := parsed.(json.Object)
	if !is_obj {
		return {}, false
	}

	st.name = json_obj_string(root, "name", allocator)
	st.project_dir = json_obj_string(root, "project_dir", allocator)
	st.updated_unix = json_obj_i64(root, "updated_unix")

	if cf_val, has_cf := root["compose_files"]; has_cf {
		if arr, is_arr := cf_val.(json.Array); is_arr && len(arr) > 0 {
			list := make([dynamic]string, 0, len(arr), allocator)
			for item in arr {
				if s, sok := item.(json.String); sok {
					append(&list, strings.clone(s, allocator))
				}
			}
			st.compose_files = list[:]
		}
	}

	if nets_val, has_n := root["networks"]; has_n {
		if arr, is_arr := nets_val.(json.Array); is_arr && len(arr) > 0 {
			list := make([dynamic]Compose_Tracked_Resource, 0, len(arr), allocator)
			for item in arr {
				if obj, ook := item.(json.Object); ook {
					append(&list, Compose_Tracked_Resource{
						key      = json_obj_string(obj, "key", allocator),
						name     = json_obj_string(obj, "name", allocator),
						external = json_obj_bool(obj, "external"),
					})
				}
			}
			st.networks = list[:]
		}
	}

	if vols_val, has_v := root["volumes"]; has_v {
		if arr, is_arr := vols_val.(json.Array); is_arr && len(arr) > 0 {
			list := make([dynamic]Compose_Tracked_Resource, 0, len(arr), allocator)
			for item in arr {
				if obj, ook := item.(json.Object); ook {
					append(&list, Compose_Tracked_Resource{
						key      = json_obj_string(obj, "key", allocator),
						name     = json_obj_string(obj, "name", allocator),
						external = json_obj_bool(obj, "external"),
					})
				}
			}
			st.volumes = list[:]
		}
	}

	if svcs_val, has_s := root["services"]; has_s {
		if arr, is_arr := svcs_val.(json.Array); is_arr && len(arr) > 0 {
			list := make([dynamic]Compose_Tracked_Service, 0, len(arr), allocator)
			for item in arr {
				if obj, ook := item.(json.Object); ook {
					labels: []string = nil
					if lv, has_l := obj["labels"]; has_l {
						if larr, lok := lv.(json.Array); lok && len(larr) > 0 {
							llist := make([dynamic]string, 0, len(larr), allocator)
							for li in larr {
								if ls, lsok := li.(json.String); lsok {
									append(&llist, strings.clone(ls, allocator))
								}
							}
							labels = llist[:]
						}
					}
					append(&list, Compose_Tracked_Service{
						service        = json_obj_string(obj, "service", allocator),
						container_name = json_obj_string(obj, "container_name", allocator),
						container_id   = json_obj_string(obj, "container_id", allocator),
						image          = json_obj_string(obj, "image", allocator),
						labels         = labels,
					})
				}
			}
			st.services = list[:]
		}
	}

	if !is_valid_compose_project_name(st.name) {
		destroy_compose_project_state(&st, allocator)
		return {}, false
	}
	return st, true
}

save_compose_project_state :: proc(
	compose_dir: string,
	st: Compose_Project_State,
	allocator := context.allocator,
) -> (err_msg: string, ok: bool) {
	if !is_valid_compose_project_name(st.name) {
		return fmt.aprintf("invalid compose project name '%s' (expected ^[a-z0-9][a-z0-9_-]*$)", st.name, allocator = allocator), false
	}
	if !ensure_private_dir(compose_dir, allocator) {
		return fmt.aprintf("failed to create compose root dir '%s'", compose_dir, allocator = allocator), false
	}
	pdir := compose_project_dir_path(compose_dir, st.name, allocator)
	defer delete(pdir, allocator)
	if !ensure_private_dir(pdir, allocator) {
		return fmt.aprintf("failed to create compose metadata dir '%s'", pdir, allocator = allocator), false
	}

	to_write := st
	if to_write.updated_unix == 0 {
		to_write.updated_unix = time.now()._nsec / 1_000_000_000
	}
	payload := marshal_compose_project_state_json(to_write, allocator)
	defer delete(payload, allocator)

	target := compose_project_state_path(compose_dir, st.name, allocator)
	defer delete(target, allocator)
	tmp_name := fmt.aprintf(".tmp-project-%d.json", posix.getpid(), allocator = allocator)
	defer delete(tmp_name, allocator)
	tmp_path := join_dir_file(pdir, tmp_name, allocator)
	defer delete(tmp_path, allocator)

	if !write_private_file_atomic(tmp_path, target, transmute([]u8)payload, allocator) {
		return fmt.aprintf("failed to write compose metadata '%s'", target, allocator = allocator), false
	}
	return "", true
}

load_compose_project_state :: proc(
	compose_dir: string,
	project_name: string,
	allocator := context.allocator,
) -> (st: Compose_Project_State, ok: bool) {
	if !is_valid_compose_project_name(project_name) {
		return {}, false
	}
	path := compose_project_state_path(compose_dir, project_name, allocator)
	defer delete(path, allocator)
	if !os.is_file(path) {
		return {}, false
	}
	raw, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return {}, false
	}
	defer delete(raw, allocator)
	loaded, lok := unmarshal_compose_project_state_json(raw, allocator)
	if !lok {
		return {}, false
	}
	if loaded.name != project_name {
		destroy_compose_project_state(&loaded, allocator)
		return {}, false
	}
	return loaded, true
}

delete_compose_project_state :: proc(
	compose_dir: string,
	project_name: string,
	allocator := context.allocator,
) {
	if len(compose_dir) == 0 || !is_valid_compose_project_name(project_name) {
		return
	}
	real_root, rok := canonicalize_state_dir(compose_dir, allocator)
	if !rok {
		return
	}
	defer delete(real_root, allocator)
	pdir := compose_project_dir_path(compose_dir, project_name, allocator)
	defer delete(pdir, allocator)
	safe_remove_dir_tree_under_root(pdir, real_root, 0, allocator)
}

list_compose_project_states :: proc(
	compose_dir: string,
	allocator := context.allocator,
) -> []Compose_Project_State {
	if len(compose_dir) == 0 || !os.is_dir(compose_dir) {
		return nil
	}
	entries, derr := os.read_all_directory_by_path(compose_dir, allocator)
	if derr != nil {
		return nil
	}
	defer os.file_info_slice_delete(entries, allocator)

	out := make([dynamic]Compose_Project_State, 0, len(entries), allocator)
	for fi in entries {
		if fi.type != .Directory || strings.has_prefix(fi.name, ".") || !is_valid_compose_project_name(fi.name) {
			continue
		}
		if st, ok := load_compose_project_state(compose_dir, fi.name, allocator); ok {
			append(&out, st)
		}
	}
	slice.sort_by(out[:], proc(a, b: Compose_Project_State) -> bool {
		return a.name < b.name
	})
	return out[:]
}
