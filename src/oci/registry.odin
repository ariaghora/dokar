package oci

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

MEDIA_TYPE_OCI_INDEX            :: "application/vnd.oci.image.index.v1+json"
MEDIA_TYPE_DOCKER_MANIFEST_LIST :: "application/vnd.docker.distribution.manifest.list.v2+json"
MEDIA_TYPE_OCI_MANIFEST         :: "application/vnd.oci.image.manifest.v1+json"
MEDIA_TYPE_DOCKER_MANIFEST_V2   :: "application/vnd.docker.distribution.manifest.v2+json"
MEDIA_TYPE_OCI_CONFIG           :: "application/vnd.oci.image.config.v1+json"
MEDIA_TYPE_DOCKER_CONFIG        :: "application/vnd.docker.container.image.v1+json"
MEDIA_TYPE_OCI_LAYER_TAR        :: "application/vnd.oci.image.layer.v1.tar"
MEDIA_TYPE_OCI_LAYER_GZIP       :: "application/vnd.oci.image.layer.v1.tar+gzip"
MEDIA_TYPE_OCI_LAYER_ZSTD       :: "application/vnd.oci.image.layer.v1.tar+zstd"

ACCEPT_MANIFEST_HEADER :: MEDIA_TYPE_OCI_INDEX + ", " +
	MEDIA_TYPE_DOCKER_MANIFEST_LIST + ", " +
	MEDIA_TYPE_OCI_MANIFEST + ", " +
	MEDIA_TYPE_DOCKER_MANIFEST_V2

ACCEPT_SINGLE_MANIFEST_HEADER :: MEDIA_TYPE_OCI_MANIFEST + ", " + MEDIA_TYPE_DOCKER_MANIFEST_V2

Auth_Challenge_Kind :: enum u8 {
	Unknown,
	Bearer,
	Basic,
}

Auth_Challenge :: struct {
	kind:    Auth_Challenge_Kind,
	realm:   string,
	service: string,
	scope:   string,
}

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

Config_KV :: struct {
	key:   string,
	value: string,
}

History_Entry :: struct {
	created:     string,
	created_by:  string,
	empty_layer: bool,
}

Healthcheck_Config :: struct {
	test:           []string, // e.g. ["CMD-SHELL", "..."], ["CMD", ...], or ["NONE"]
	interval:       i64,      // nanoseconds
	timeout:        i64,      // nanoseconds
	start_period:   i64,      // nanoseconds
	start_interval: i64,      // nanoseconds
	retries:        int,
}

Image_Config :: struct {
	architecture:    string,
	os:              string,
	entrypoint:      []string,
	cmd:             []string,
	env:             []string,
	working_dir:     string,
	user:            string,
	exposed_ports:   []string,
	labels:          []Config_KV,
	volumes:         []string,
	diff_ids:        []string,
	healthcheck:     Healthcheck_Config,
	has_healthcheck: bool,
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

// Parses either a `Bearer realm=...,service=...,scope=...` or `Basic [realm=...]` WWW-Authenticate header.
parse_www_authenticate :: proc(header: string, allocator := context.allocator) -> (ch: Auth_Challenge, ok: bool) {
	if bch, bok := parse_www_authenticate_bearer(header, allocator); bok {
		return Auth_Challenge{
			kind    = .Bearer,
			realm   = bch.realm,
			service = bch.service,
			scope   = bch.scope,
		}, true
	}

	s := strings.trim_space(header)
	if len(s) >= 5 && strings.equal_fold(s[:5], "Basic") && (len(s) == 5 || s[5] == ' ' || s[5] == '\t') {
		realm_s := ""
		rest := strings.trim_space(s[5:])
		if idx := strings.index(rest, "realm="); idx >= 0 {
			val_part := strings.trim_space(rest[idx + len("realm="):])
			if len(val_part) > 0 && val_part[0] == '"' {
				val_part = val_part[1:]
				if q := strings.index_byte(val_part, '"'); q >= 0 {
					realm_s = val_part[:q]
				} else {
					realm_s = val_part
				}
			} else if c := strings.index_any(val_part, ", \t"); c >= 0 {
				realm_s = val_part[:c]
			} else {
				realm_s = val_part
			}
		}
		return Auth_Challenge{
			kind  = .Basic,
			realm = strings.clone(realm_s, allocator),
		}, true
	}

	return {}, false
}

auth_challenge_destroy :: proc(ch: ^Auth_Challenge, allocator := context.allocator) {
	delete(ch.realm, allocator)
	delete(ch.service, allocator)
	delete(ch.scope, allocator)
	ch^ = {}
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
	account := "",
	identity_token := "",
	insecure_http := false,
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
	realm_orig, realm_ok := parse_url_origin(ch.realm, a)
	if !realm_ok {
		return "", .Auth_Challenge_Malformed
	}
	// Refuse https -> http downgrade on WWW-Authenticate realm URLs.
	if !insecure_http && realm_orig.scheme != "https" {
		return "", .Auth_Challenge_Malformed
	}

	// If we have an OAuth2 refresh/identity token and no Basic username:password,
	// exchange it via POST form (Docker Registry Token Auth v2 OAuth2 flow).
	if len(basic_auth) == 0 && len(identity_token) > 0 {
		fb: strings.Builder
		strings.builder_init_len_cap(&fb, 0, 128 + len(identity_token), a)
		strings.write_string(&fb, "grant_type=refresh_token&client_id=dokar&refresh_token=")
		strings.write_string(&fb, url_query_encode(identity_token, a))
		if len(ch.service) > 0 {
			strings.write_string(&fb, "&service=")
			strings.write_string(&fb, url_query_encode(ch.service, a))
		}
		if len(ch.scope) > 0 {
			strings.write_string(&fb, "&scope=")
			strings.write_string(&fb, url_query_encode(ch.scope, a))
		}
		form_str := strings.to_string(fb)
		defer if len(form_str) > 0 {
			mem.zero_explicit(raw_data(form_str), len(form_str))
		}
		post_hdrs := [1]HTTP_Header{{name = "Content-Type", value = "application/x-www-form-urlencoded"}}
		presp, pherr := client.request(client.user_data, HTTP_Request{
			method                   = "POST",
			url                      = ch.realm,
			headers                  = post_hdrs[:],
			body                     = transmute([]u8)form_str,
			timeout_seconds          = timeout_seconds,
			cancel_flag              = cancel_flag,
			insecure_http            = insecure_http,
			forbid_cross_origin_body = true,
		}, a)
		if pherr == .None && presp.status_code == 200 {
			defer if len(presp.body) > 0 {
				mem.zero_explicit(raw_data(presp.body[:]), len(presp.body))
			}
			parsed: Token_Response_JSON
			if json.unmarshal(presp.body[:], &parsed, .JSON, a) == nil {
				tok := parsed.token if len(parsed.token) > 0 else parsed.access_token
				if len(tok) > 0 {
					return strings.clone(tok, allocator), .None
				}
			}
		}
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
		has_query = true
		strings.write_string(&ub, "scope=")
		strings.write_string(&ub, url_query_encode(ch.scope, a))
	}
	if len(account) > 0 {
		strings.write_byte(&ub, '&' if has_query else '?')
		strings.write_string(&ub, "account=")
		strings.write_string(&ub, url_query_encode(account, a))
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
		insecure_http   = insecure_http,
	}, a)
	if herr != .None {
		return "", .HTTP_Failed
	}
	defer if len(resp.body) > 0 {
		mem.zero_explicit(raw_data(resp.body[:]), len(resp.body))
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

UNSUPPORTED_PLATFORM_ERR_MSG :: "unsupported platform (dokar supports linux/arm64 and linux/amd64)"

// Normalizes user-supplied --platform values to canonical ("linux", "arm64") or ("linux", "amd64").
// Accepts linux/arm64, linux/arm64/v8, arm64, aarch64, linux/aarch64,
// linux/amd64, amd64, x86_64, linux/x86_64 (case-insensitive ASCII, zero heap allocations).
normalize_platform :: proc(raw: string) -> (os_str: string, arch_str: string, ok: bool) {
	if len(raw) == 0 || len(raw) > 32 {
		return "", "", false
	}
	buf: [32]u8
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c >= 'A' && c <= 'Z' {
			buf[i] = c + ('a' - 'A')
		} else {
			buf[i] = c
		}
	}
	s := string(buf[:len(raw)])
	switch s {
	case "linux/arm64", "linux/arm64/v8", "arm64", "aarch64", "linux/aarch64":
		return "linux", "arm64", true
	case "linux/amd64", "amd64", "x86_64", "linux/x86_64":
		return "linux", "amd64", true
	}
	return "", "", false
}

// Returns canonical "os/arch" string without heap allocation for supported platforms.
canonical_platform :: proc(os_str: string, arch_str: string) -> string {
	if os_str == "linux" && arch_str == "arm64" {
		return "linux/arm64"
	}
	if os_str == "linux" && arch_str == "amd64" {
		return "linux/amd64"
	}
	return ""
}

// Normalizes (os, architecture) from an OCI Image_Config blob.
// Empty os defaults to "linux" and empty architecture defaults to "arm64" for legacy configs.
// Returns supported=false for any non-linux OS or architecture outside arm64/amd64.
resolve_config_platform :: proc(raw_os: string, raw_arch: string) -> (norm_os: string, norm_arch: string, supported: bool) {
	eff_os := "linux"
	if len(raw_os) > 0 {
		if strings.equal_fold(raw_os, "linux") {
			eff_os = "linux"
		} else {
			return "", "", false
		}
	}
	eff_arch := "arm64"
	if len(raw_arch) > 0 {
		if strings.equal_fold(raw_arch, "arm64") || strings.equal_fold(raw_arch, "aarch64") {
			eff_arch = "arm64"
		} else if strings.equal_fold(raw_arch, "amd64") || strings.equal_fold(raw_arch, "x86_64") {
			eff_arch = "amd64"
		} else {
			return "", "", false
		}
	}
	return eff_os, eff_arch, true
}

@(private)
canonical_descriptor_arch :: proc(arch: string) -> string {
	if strings.equal_fold(arch, "arm64") || strings.equal_fold(arch, "aarch64") {
		return "arm64"
	}
	if strings.equal_fold(arch, "amd64") || strings.equal_fold(arch, "x86_64") {
		return "amd64"
	}
	return arch
}

select_platform_descriptor :: proc(
	descriptors: []Descriptor,
	target_os := "linux",
	target_arch := "arm64",
) -> (
	desc: Descriptor,
	ok: bool,
) {
	want_arch := canonical_descriptor_arch(target_arch)
	best_idx := -1
	best_score := -1

	for d, i in descriptors {
		if !strings.equal_fold(d.platform.os, target_os) ||
			canonical_descriptor_arch(d.platform.architecture) != want_arch {
			continue
		}
		if !is_valid_digest(d.digest) {
			continue
		}
		// For arm64: prefer v8, then empty variant, then other variants.
		// For amd64 (and other arches): prefer baseline empty variant.
		score := 1
		if want_arch == "arm64" {
			if d.platform.variant == "v8" {
				score = 3
			} else if len(d.platform.variant) == 0 {
				score = 2
			}
		} else if len(d.platform.variant) == 0 {
			score = 3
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
JSON_Healthcheck_Config :: struct {
	test:           []string `json:"Test"`,
	interval:       i64      `json:"Interval"`,
	timeout:        i64      `json:"Timeout"`,
	start_period:   i64      `json:"StartPeriod"`,
	start_interval: i64      `json:"StartInterval"`,
	retries:        int      `json:"Retries"`,
}

@(private)
JSON_Container_Config :: struct {
	entrypoint:    []string                 `json:"Entrypoint"`,
	cmd:           []string                 `json:"Cmd"`,
	env:           []string                 `json:"Env"`,
	working_dir:   string                   `json:"WorkingDir"`,
	user:          string                   `json:"User"`,
	exposed_ports: map[string]json.Value    `json:"ExposedPorts"`,
	labels:        map[string]string        `json:"Labels"`,
	volumes:       map[string]json.Value    `json:"Volumes"`,
	healthcheck:   JSON_Healthcheck_Config  `json:"Healthcheck"`,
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

	// Reject NUL bytes in security-sensitive OCI image config fields at ingress.
	if strings.index_byte(raw.config.working_dir, 0) >= 0 ||
	   strings.index_byte(raw.config.user, 0) >= 0 {
		return {}, .Invalid_JSON
	}
	for e in raw.config.env {
		if strings.index_byte(e, 0) >= 0 {
			return {}, .Invalid_JSON
		}
	}
	for ep in raw.config.entrypoint {
		if strings.index_byte(ep, 0) >= 0 {
			return {}, .Invalid_JSON
		}
	}
	for cmd in raw.config.cmd {
		if strings.index_byte(cmd, 0) >= 0 {
			return {}, .Invalid_JSON
		}
	}

	exposed_ports: []string
	if len(raw.config.exposed_ports) > 0 {
		keys := make([dynamic]string, 0, len(raw.config.exposed_ports), a)
		for k in raw.config.exposed_ports {
			append(&keys, k)
		}
		slice.sort(keys[:])
		exposed_ports = clone_string_slice(keys[:], allocator)
	}

	volumes: []string
	if len(raw.config.volumes) > 0 {
		keys := make([dynamic]string, 0, len(raw.config.volumes), a)
		for k in raw.config.volumes {
			append(&keys, k)
		}
		slice.sort(keys[:])
		volumes = clone_string_slice(keys[:], allocator)
	}

	labels: []Config_KV
	if len(raw.config.labels) > 0 {
		keys := make([dynamic]string, 0, len(raw.config.labels), a)
		for k in raw.config.labels {
			append(&keys, k)
		}
		slice.sort(keys[:])
		labels = make([]Config_KV, len(keys), allocator)
		for k, i in keys {
			labels[i] = Config_KV{
				key   = strings.clone(k, allocator),
				value = strings.clone(raw.config.labels[k], allocator),
			}
		}
	}

	hc: Healthcheck_Config
	has_hc := false
	if len(raw.config.healthcheck.test) > 0 {
		has_hc = true
		hc = Healthcheck_Config{
			test           = clone_string_slice(raw.config.healthcheck.test, allocator),
			interval       = raw.config.healthcheck.interval,
			timeout        = raw.config.healthcheck.timeout,
			start_period   = raw.config.healthcheck.start_period,
			start_interval = raw.config.healthcheck.start_interval,
			retries        = raw.config.healthcheck.retries,
		}
	}

	return Image_Config{
		architecture    = strings.clone(raw.architecture, allocator),
		os              = strings.clone(raw.os, allocator),
		entrypoint      = clone_string_slice(raw.config.entrypoint, allocator),
		cmd             = clone_string_slice(raw.config.cmd, allocator),
		env             = clone_string_slice(raw.config.env, allocator),
		working_dir     = strings.clone(raw.config.working_dir, allocator),
		user            = strings.clone(raw.config.user, allocator),
		exposed_ports   = exposed_ports,
		labels          = labels,
		volumes         = volumes,
		diff_ids        = clone_string_slice(raw.rootfs.diff_ids, allocator),
		healthcheck     = hc,
		has_healthcheck = has_hc,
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
	for s in cfg.exposed_ports do delete(s, allocator)
	delete(cfg.exposed_ports, allocator)
	for kv in cfg.labels {
		delete(kv.key, allocator)
		delete(kv.value, allocator)
	}
	delete(cfg.labels, allocator)
	for s in cfg.volumes do delete(s, allocator)
	delete(cfg.volumes, allocator)
	for s in cfg.diff_ids do delete(s, allocator)
	delete(cfg.diff_ids, allocator)
	for s in cfg.healthcheck.test do delete(s, allocator)
	delete(cfg.healthcheck.test, allocator)
	cfg^ = {}
}

@(private = "file")
write_json_string :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\b': strings.write_string(sb, `\b`)
		case '\f': strings.write_string(sb, `\f`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			if c < 0x20 {
				fmt.sbprintf(sb, "\\u%04x", c)
			} else {
				strings.write_byte(sb, c)
			}
		}
	}
	strings.write_byte(sb, '"')
}

@(private = "file")
write_json_str_array :: proc(sb: ^strings.Builder, items: []string) {
	strings.write_byte(sb, '[')
	for item, i in items {
		if i > 0 {
			strings.write_byte(sb, ',')
		}
		write_json_string(sb, item)
	}
	strings.write_byte(sb, ']')
}

// Serializes an Image_Config to deterministic OCI v1 Image Config JSON bytes.
marshal_image_config_json :: proc(
	cfg: Image_Config,
	created_rfc3339: string,
	history: []History_Entry = nil,
	allocator := context.allocator,
) -> []u8 {
	sb := strings.builder_make(allocator)
	arch := cfg.architecture if len(cfg.architecture) > 0 else "arm64"
	os_name := cfg.os if len(cfg.os) > 0 else "linux"

	strings.write_string(&sb, `{"architecture":`)
	write_json_string(&sb, arch)
	strings.write_string(&sb, `,"os":`)
	write_json_string(&sb, os_name)
	if len(created_rfc3339) > 0 {
		strings.write_string(&sb, `,"created":`)
		write_json_string(&sb, created_rfc3339)
	}

	strings.write_string(&sb, `,"config":{`)
	need_comma := false
	if len(cfg.user) > 0 {
		strings.write_string(&sb, `"User":`)
		write_json_string(&sb, cfg.user)
		need_comma = true
	}
	if len(cfg.exposed_ports) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"ExposedPorts":{`)
		for p, i in cfg.exposed_ports {
			if i > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, p)
			strings.write_string(&sb, `:{}`)
		}
		strings.write_byte(&sb, '}')
		need_comma = true
	}
	if len(cfg.env) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"Env":`)
		write_json_str_array(&sb, cfg.env)
		need_comma = true
	}
	if len(cfg.entrypoint) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"Entrypoint":`)
		write_json_str_array(&sb, cfg.entrypoint)
		need_comma = true
	}
	if len(cfg.cmd) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"Cmd":`)
		write_json_str_array(&sb, cfg.cmd)
		need_comma = true
	}
	if len(cfg.volumes) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"Volumes":{`)
		for v, i in cfg.volumes {
			if i > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, v)
			strings.write_string(&sb, `:{}`)
		}
		strings.write_byte(&sb, '}')
		need_comma = true
	}
	if len(cfg.working_dir) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"WorkingDir":`)
		write_json_string(&sb, cfg.working_dir)
		need_comma = true
	}
	if len(cfg.labels) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"Labels":{`)
		for kv, i in cfg.labels {
			if i > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, kv.key)
			strings.write_byte(&sb, ':')
			write_json_string(&sb, kv.value)
		}
		strings.write_byte(&sb, '}')
		need_comma = true
	}
	if cfg.has_healthcheck && len(cfg.healthcheck.test) > 0 {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"Healthcheck":{"Test":`)
		write_json_str_array(&sb, cfg.healthcheck.test)
		if cfg.healthcheck.interval > 0 {
			fmt.sbprintf(&sb, `,"Interval":%d`, cfg.healthcheck.interval)
		}
		if cfg.healthcheck.timeout > 0 {
			fmt.sbprintf(&sb, `,"Timeout":%d`, cfg.healthcheck.timeout)
		}
		if cfg.healthcheck.start_period > 0 {
			fmt.sbprintf(&sb, `,"StartPeriod":%d`, cfg.healthcheck.start_period)
		}
		if cfg.healthcheck.start_interval > 0 {
			fmt.sbprintf(&sb, `,"StartInterval":%d`, cfg.healthcheck.start_interval)
		}
		if cfg.healthcheck.retries > 0 {
			fmt.sbprintf(&sb, `,"Retries":%d`, cfg.healthcheck.retries)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `},"rootfs":{"type":"layers","diff_ids":`)
	write_json_str_array(&sb, cfg.diff_ids)
	strings.write_byte(&sb, '}')

	if len(history) > 0 {
		strings.write_string(&sb, `,"history":[`)
		for h, i in history {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_byte(&sb, '{')
			hc := false
			if len(h.created) > 0 {
				strings.write_string(&sb, `"created":`)
				write_json_string(&sb, h.created)
				hc = true
			}
			if len(h.created_by) > 0 {
				if hc do strings.write_byte(&sb, ',')
				strings.write_string(&sb, `"created_by":`)
				write_json_string(&sb, h.created_by)
				hc = true
			}
			if h.empty_layer {
				if hc do strings.write_byte(&sb, ',')
				strings.write_string(&sb, `"empty_layer":true`)
			}
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ']')
	}

	strings.write_byte(&sb, '}')
	return transmute([]u8)strings.to_string(sb)
}

// Serializes an OCI v1 Image Manifest JSON document.
marshal_image_manifest_json :: proc(
	config_digest: string,
	config_size: i64,
	layers: []Descriptor,
	allocator := context.allocator,
) -> []u8 {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"schemaVersion":2,"mediaType":`)
	write_json_string(&sb, MEDIA_TYPE_OCI_MANIFEST)
	strings.write_string(&sb, `,"config":{"mediaType":`)
	write_json_string(&sb, MEDIA_TYPE_OCI_CONFIG)
	strings.write_string(&sb, `,"digest":`)
	write_json_string(&sb, config_digest)
	fmt.sbprintf(&sb, `,"size":%d`, config_size)
	strings.write_string(&sb, `},"layers":[`)
	for l, i in layers {
		if i > 0 do strings.write_byte(&sb, ',')
		mt := l.media_type if len(l.media_type) > 0 else MEDIA_TYPE_OCI_LAYER_GZIP
		strings.write_string(&sb, `{"mediaType":`)
		write_json_string(&sb, mt)
		strings.write_string(&sb, `,"digest":`)
		write_json_string(&sb, l.digest)
		fmt.sbprintf(&sb, `,"size":%d`, l.size)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `]}`)
	return transmute([]u8)strings.to_string(sb)
}
