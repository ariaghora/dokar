package oci

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

MEDIA_TYPE_OCI_INDEX            :: "application/vnd.oci.image.index.v1+json"
MEDIA_TYPE_DOCKER_MANIFEST_LIST :: "application/vnd.docker.distribution.manifest.list.v2+json"
MEDIA_TYPE_OCI_MANIFEST         :: "application/vnd.oci.image.manifest.v1+json"
MEDIA_TYPE_DOCKER_MANIFEST_V2   :: "application/vnd.docker.distribution.manifest.v2+json"
MEDIA_TYPE_OCI_CONFIG           :: "application/vnd.oci.image.config.v1+json"
MEDIA_TYPE_DOCKER_CONFIG        :: "application/vnd.docker.container.image.v1+json"

ACCEPT_MANIFEST_HEADER :: MEDIA_TYPE_OCI_INDEX + ", " +
	MEDIA_TYPE_DOCKER_MANIFEST_LIST + ", " +
	MEDIA_TYPE_OCI_MANIFEST + ", " +
	MEDIA_TYPE_DOCKER_MANIFEST_V2

ACCEPT_SINGLE_MANIFEST_HEADER :: MEDIA_TYPE_OCI_MANIFEST + ", " + MEDIA_TYPE_DOCKER_MANIFEST_V2

Bearer_Challenge :: struct {
	realm:   string,
	service: string,
	scope:   string,
}

Platform :: struct {
	os:           string,
	architecture: string,
	variant:      string,
}

Descriptor :: struct {
	media_type: string,
	digest:     string,
	size:       i64,
	platform:   Platform,
}

Image_Manifest :: struct {
	schema_version: int,
	media_type:     string,
	config:         Descriptor,
	layers:         []Descriptor,
}

Image_Config :: struct {
	architecture: string,
	os:           string,
	entrypoint:   []string,
	cmd:          []string,
	env:          []string,
	working_dir:  string,
	user:         string,
	diff_ids:     []string,
}

// =============================================================================
// WWW-Authenticate: Bearer Challenge Parser
// =============================================================================

parse_www_authenticate_bearer :: proc(header: string, allocator := context.allocator) -> (ch: Bearer_Challenge, ok: bool) {
	s := strings.trim_space(header)
	if len(s) < 7 {
		return {}, false
	}
	if !strings.equal_fold(s[:6], "Bearer") || (s[6] != ' ' && s[6] != '\t') {
		return {}, false
	}
	rest := strings.trim_space(s[7:])

	realm_s := ""
	service_s := ""
	scope_s := ""

	i := 0
	for i < len(rest) {
		for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t' || rest[i] == ',') {
			i += 1
		}
		if i >= len(rest) {
			break
		}

		// Parse key up to '='.
		k_start := i
		for i < len(rest) && rest[i] != '=' && rest[i] != ',' {
			i += 1
		}
		if i >= len(rest) || rest[i] != '=' {
			break
		}
		key := strings.trim_space(rest[k_start:i])
		i += 1 // skip '='

		for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t') {
			i += 1
		}
		if i >= len(rest) {
			break
		}

		val := ""
		if rest[i] == '"' {
			i += 1 // skip opening quote
			v_start := i
			for i < len(rest) && rest[i] != '"' {
				if rest[i] == '\\' && i + 1 < len(rest) {
					i += 2
					continue
				}
				i += 1
			}
			val = rest[v_start:i]
			if i < len(rest) && rest[i] == '"' {
				i += 1
			}
		} else {
			v_start := i
			for i < len(rest) && rest[i] != ',' && rest[i] != ' ' && rest[i] != '\t' {
				i += 1
			}
			val = rest[v_start:i]
		}

		if strings.equal_fold(key, "realm") {
			realm_s = val
		} else if strings.equal_fold(key, "service") {
			service_s = val
		} else if strings.equal_fold(key, "scope") {
			scope_s = val
		}
	}

	if len(realm_s) == 0 {
		return {}, false
	}

	return Bearer_Challenge{
		realm   = strings.clone(realm_s, allocator),
		service = strings.clone(service_s, allocator),
		scope   = strings.clone(scope_s, allocator),
	}, true
}

bearer_challenge_destroy :: proc(ch: ^Bearer_Challenge, allocator := context.allocator) {
	delete(ch.realm, allocator)
	delete(ch.service, allocator)
	delete(ch.scope, allocator)
	ch^ = {}
}

// =============================================================================
// Optional ~/.docker/config.json Basic Auth Credentials Lookup
// =============================================================================

@(private)
Docker_Auth_Entry :: struct {
	auth: string `json:"auth"`,
}

@(private)
Docker_Config_JSON :: struct {
	auths: map[string]Docker_Auth_Entry `json:"auths"`,
}

@(private)
registry_key_matches :: proc(entry_key: string, target_registry: string) -> bool {
	k := strings.trim_space(entry_key)
	if strings.has_prefix(k, "https://") {
		k = k[len("https://"):]
	} else if strings.has_prefix(k, "http://") {
		k = k[len("http://"):]
	}
	if slash := strings.index_byte(k, '/'); slash >= 0 {
		k = k[:slash]
	}
	if strings.equal_fold(k, target_registry) {
		return true
	}
	if target_registry == DEFAULT_REGISTRY {
		if strings.equal_fold(k, "index.docker.io") || strings.equal_fold(k, "docker.io") {
			return true
		}
	}
	return false
}

lookup_docker_config_basic_auth :: proc(
	registry: string,
	config_path := "",
	allocator := context.allocator,
) -> (
	auth_value: string,
	found: bool,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	path := config_path
	if len(path) == 0 {
		docker_cfg_dir := os.get_env("DOCKER_CONFIG", a)
		if len(docker_cfg_dir) > 0 {
			path = fmt.aprintf("%s/config.json", strings.trim_right(docker_cfg_dir, "/"), allocator = a)
		} else {
			home := os.get_env("HOME", a)
			if len(home) == 0 {
				return "", false
			}
			path = fmt.aprintf("%s/.docker/config.json", strings.trim_right(home, "/"), allocator = a)
		}
	}

	if !os.is_file(path) {
		return "", false
	}

	raw, rerr := os.read_entire_file(path, a)
	if rerr != nil || len(raw) == 0 {
		return "", false
	}

	parsed: Docker_Config_JSON
	if uerr := json.unmarshal(raw, &parsed, .JSON, a); uerr != nil {
		return "", false
	}

	for key, entry in parsed.auths {
		if len(entry.auth) > 0 && registry_key_matches(key, registry) {
			return fmt.aprintf("Basic %s", entry.auth, allocator = allocator), true
		}
	}

	return "", false
}

// =============================================================================
// Bearer Token Exchange
// =============================================================================

@(private)
url_query_encode :: proc(s: string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(s) + 16, allocator)
	hex_digits := "0123456789ABCDEF"
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		is_unreserved := (c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == '~'
		if is_unreserved {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, hex_digits[c >> 4])
			strings.write_byte(&b, hex_digits[c & 0x0F])
		}
	}
	return strings.to_string(b)
}

@(private)
Token_Response_JSON :: struct {
	token:        string `json:"token"`,
	access_token: string `json:"access_token"`,
}

fetch_bearer_token :: proc(
	client: HTTP_Client,
	ch: Bearer_Challenge,
	basic_auth := "",
	timeout_seconds := i64(30),
	allocator := context.allocator,
	cancel_flag: ^bool = nil,
) -> (
	token: string,
	err: OCI_Error,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	if len(ch.realm) == 0 {
		return "", .Auth_Challenge_Malformed
	}

	ub: strings.Builder
	strings.builder_init_len_cap(&ub, 0, len(ch.realm) + len(ch.service) + len(ch.scope) + 32, a)
	strings.write_string(&ub, ch.realm)

	has_query := strings.index_byte(ch.realm, '?') >= 0
	if len(ch.service) > 0 {
		strings.write_byte(&ub, '&' if has_query else '?')
		has_query = true
		strings.write_string(&ub, "service=")
		strings.write_string(&ub, url_query_encode(ch.service, a))
	}
	if len(ch.scope) > 0 {
		strings.write_byte(&ub, '&' if has_query else '?')
		strings.write_string(&ub, "scope=")
		strings.write_string(&ub, url_query_encode(ch.scope, a))
	}
	token_url := strings.to_string(ub)

	hdrs: [1]HTTP_Header
	hdr_slice: []HTTP_Header = nil
	if len(basic_auth) > 0 {
		hdrs[0] = HTTP_Header{name = "Authorization", value = basic_auth}
		hdr_slice = hdrs[:1]
	}

	resp, herr := client.request(client.user_data, HTTP_Request{
		method          = "GET",
		url             = token_url,
		headers         = hdr_slice,
		timeout_seconds = timeout_seconds,
		cancel_flag     = cancel_flag,
	}, a)
	if herr != .None {
		return "", .HTTP_Failed
	}

	if resp.status_code != 200 {
		return "", .Auth_Failed
	}

	parsed: Token_Response_JSON
	if uerr := json.unmarshal(resp.body[:], &parsed, .JSON, a); uerr != nil {
		return "", .Invalid_JSON
	}

	tok := parsed.token if len(parsed.token) > 0 else parsed.access_token
	if len(tok) == 0 {
		return "", .Auth_Failed
	}
	return strings.clone(tok, allocator), .None
}

// =============================================================================
// Platform Selection & OCI Manifest / Config JSON Parsing
// =============================================================================

select_platform_descriptor :: proc(
	descriptors: []Descriptor,
	target_os := "linux",
	target_arch := "arm64",
) -> (
	desc: Descriptor,
	ok: bool,
) {
	best_idx := -1
	best_score := -1

	for d, i in descriptors {
		if d.platform.os != target_os || d.platform.architecture != target_arch {
			continue
		}
		if !is_valid_digest(d.digest) {
			continue
		}
		// Prefer arm64/v8, then arm64 with empty variant, then any other arm64 match.
		score := 1
		if d.platform.variant == "v8" {
			score = 3
		} else if len(d.platform.variant) == 0 {
			score = 2
		}
		if score > best_score {
			best_score = score
			best_idx = i
		}
	}

	if best_idx < 0 {
		return {}, false
	}
	return descriptors[best_idx], true
}

@(private)
JSON_Platform :: struct {
	os:           string `json:"os"`,
	architecture: string `json:"architecture"`,
	variant:      string `json:"variant"`,
}

@(private)
JSON_Descriptor :: struct {
	media_type: string        `json:"mediaType"`,
	digest:     string        `json:"digest"`,
	size:       i64           `json:"size"`,
	platform:   JSON_Platform `json:"platform"`,
}

@(private)
JSON_Manifest_Or_Index :: struct {
	schema_version: int               `json:"schemaVersion"`,
	media_type:     string            `json:"mediaType"`,
	manifests:      []JSON_Descriptor `json:"manifests"`,
	config:         JSON_Descriptor   `json:"config"`,
	layers:         []JSON_Descriptor `json:"layers"`,
}

@(private)
Parsed_Manifest_Kind :: enum {
	Index,
	Image,
}

@(private)
Parsed_Manifest_Doc :: struct {
	kind:      Parsed_Manifest_Kind,
	manifests: []Descriptor,
	image:     Image_Manifest,
}

@(private)
clone_descriptor :: proc(d: JSON_Descriptor, allocator: mem.Allocator) -> Descriptor {
	return Descriptor{
		media_type = strings.clone(d.media_type, allocator),
		digest     = strings.clone(d.digest, allocator),
		size       = d.size,
		platform   = Platform{
			os           = strings.clone(d.platform.os, allocator),
			architecture = strings.clone(d.platform.architecture, allocator),
			variant      = strings.clone(d.platform.variant, allocator),
		},
	}
}

@(private)
descriptor_destroy :: proc(d: ^Descriptor, allocator: mem.Allocator) {
	delete(d.media_type, allocator)
	delete(d.digest, allocator)
	delete(d.platform.os, allocator)
	delete(d.platform.architecture, allocator)
	delete(d.platform.variant, allocator)
	d^ = {}
}

@(private)
parsed_manifest_doc_destroy :: proc(doc: ^Parsed_Manifest_Doc, allocator: mem.Allocator) {
	for &m in doc.manifests {
		descriptor_destroy(&m, allocator)
	}
	delete(doc.manifests, allocator)
	delete(doc.image.media_type, allocator)
	descriptor_destroy(&doc.image.config, allocator)
	for &l in doc.image.layers {
		descriptor_destroy(&l, allocator)
	}
	delete(doc.image.layers, allocator)
	doc^ = {}
}

@(private)
parse_manifest_or_index :: proc(
	data: []u8,
	content_type := "",
	allocator := context.allocator,
) -> (
	doc: Parsed_Manifest_Doc,
	err: OCI_Error,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	raw: JSON_Manifest_Or_Index
	if uerr := json.unmarshal(data, &raw, .JSON, a); uerr != nil {
		return {}, .Invalid_JSON
	}

	mt := raw.media_type if len(raw.media_type) > 0 else content_type
	// Strip optional "; charset=..." from HTTP Content-Type.
	if semi := strings.index_byte(mt, ';'); semi >= 0 {
		mt = strings.trim_space(mt[:semi])
	}

	is_index := mt == MEDIA_TYPE_OCI_INDEX ||
		mt == MEDIA_TYPE_DOCKER_MANIFEST_LIST ||
		len(raw.manifests) > 0

	if is_index {
		if len(raw.manifests) == 0 {
			return {}, .Invalid_Manifest
		}
		out := make([]Descriptor, len(raw.manifests), allocator)
		for m, i in raw.manifests {
			out[i] = clone_descriptor(m, allocator)
		}
		return Parsed_Manifest_Doc{
			kind      = .Index,
			manifests = out,
		}, .None
	}

	if !is_valid_digest(raw.config.digest) {
		return {}, .Invalid_Manifest
	}
	layers := make([]Descriptor, len(raw.layers), allocator)
	for l, i in raw.layers {
		if !is_valid_digest(l.digest) {
			for j := 0; j < i; j += 1 {
				descriptor_destroy(&layers[j], allocator)
			}
			delete(layers, allocator)
			return {}, .Invalid_Manifest
		}
		layers[i] = clone_descriptor(l, allocator)
	}

	return Parsed_Manifest_Doc{
		kind = .Image,
		image = Image_Manifest{
			schema_version = raw.schema_version,
			media_type     = strings.clone(mt, allocator),
			config         = clone_descriptor(raw.config, allocator),
			layers         = layers,
		},
	}, .None
}

// =============================================================================
// OCI Image Config JSON Parsing
// =============================================================================

@(private)
JSON_Container_Config :: struct {
	entrypoint:  []string `json:"Entrypoint"`,
	cmd:         []string `json:"Cmd"`,
	env:         []string `json:"Env"`,
	working_dir: string   `json:"WorkingDir"`,
	user:        string   `json:"User"`,
}

@(private)
JSON_Rootfs :: struct {
	type:     string   `json:"type"`,
	diff_ids: []string `json:"diff_ids"`,
}

@(private)
JSON_Image_Config :: struct {
	architecture: string                `json:"architecture"`,
	os:           string                `json:"os"`,
	config:       JSON_Container_Config `json:"config"`,
	rootfs:       JSON_Rootfs           `json:"rootfs"`,
}

@(private)
clone_string_slice :: proc(src: []string, allocator: mem.Allocator) -> []string {
	if len(src) == 0 {
		return nil
	}
	dst := make([]string, len(src), allocator)
	for s, i in src {
		dst[i] = strings.clone(s, allocator)
	}
	return dst
}

parse_image_config :: proc(data: []u8, allocator := context.allocator) -> (cfg: Image_Config, err: OCI_Error) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	raw: JSON_Image_Config
	if uerr := json.unmarshal(data, &raw, .JSON, a); uerr != nil {
		return {}, .Invalid_JSON
	}

	return Image_Config{
		architecture = strings.clone(raw.architecture, allocator),
		os           = strings.clone(raw.os, allocator),
		entrypoint   = clone_string_slice(raw.config.entrypoint, allocator),
		cmd          = clone_string_slice(raw.config.cmd, allocator),
		env          = clone_string_slice(raw.config.env, allocator),
		working_dir  = strings.clone(raw.config.working_dir, allocator),
		user         = strings.clone(raw.config.user, allocator),
		diff_ids     = clone_string_slice(raw.rootfs.diff_ids, allocator),
	}, .None
}

image_config_destroy :: proc(cfg: ^Image_Config, allocator := context.allocator) {
	delete(cfg.architecture, allocator)
	delete(cfg.os, allocator)
	for s in cfg.entrypoint do delete(s, allocator)
	delete(cfg.entrypoint, allocator)
	for s in cfg.cmd do delete(s, allocator)
	delete(cfg.cmd, allocator)
	for s in cfg.env do delete(s, allocator)
	delete(cfg.env, allocator)
	delete(cfg.working_dir, allocator)
	delete(cfg.user, allocator)
	for s in cfg.diff_ids do delete(s, allocator)
	delete(cfg.diff_ids, allocator)
	cfg^ = {}
}
