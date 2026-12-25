package oci

import "core:fmt"
import "core:strconv"
import "core:strings"

DEFAULT_REGISTRY :: "registry-1.docker.io"
DEFAULT_LIBRARY  :: "library"
DEFAULT_TAG      :: "latest"

Ref_Error :: enum {
	None,
	Empty,
	Invalid_Whitespace,
	Invalid_Registry,
	Invalid_Repository,
	Uppercase_Repository,
	Invalid_Tag,
	Invalid_Digest,
}

Image_Ref :: struct {
	registry:   string,
	repository: string,
	tag:        string,
	digest:     string,
	canonical:  string,
}

@(private)
is_lower_hex :: proc(b: u8) -> bool {
	return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')
}

@(private)
is_lower_alnum :: proc(b: u8) -> bool {
	return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z')
}

@(private)
is_tag_char :: proc(b: u8) -> bool {
	return (b >= '0' && b <= '9') ||
		(b >= 'a' && b <= 'z') ||
		(b >= 'A' && b <= 'Z') ||
		b == '_' || b == '.' || b == '-'
}

split_digest :: proc(d: string) -> (algo: string, hex_str: string, ok: bool) {
	colon := strings.index_byte(d, ':')
	if colon <= 0 || colon + 1 >= len(d) {
		return "", "", false
	}
	algo = d[:colon]
	hex_str = d[colon + 1:]

	// Only sha256 is verified and stored across the OCI runtime; reject unsupported
	// digest algorithms (including sha512:) consistently at parse time.
	if algo != "sha256" || len(hex_str) != 64 {
		return "", "", false
	}
	for i := 0; i < len(hex_str); i += 1 {
		if !is_lower_hex(hex_str[i]) {
			return "", "", false
		}
	}
	return algo, hex_str, true
}

is_valid_digest :: proc(d: string) -> bool {
	_, _, ok := split_digest(d)
	return ok
}

@(private)
validate_tag :: proc(tag: string) -> bool {
	if len(tag) == 0 || len(tag) > 128 {
		return false
	}
	if tag[0] == '.' || tag[0] == '-' {
		return false
	}
	for i := 0; i < len(tag); i += 1 {
		if !is_tag_char(tag[i]) {
			return false
		}
	}
	return true
}

@(private)
validate_registry :: proc(reg: string) -> bool {
	if len(reg) == 0 {
		return false
	}

	host := reg
	port_str := ""

	if reg[0] == '[' {
		// IPv6 literal, e.g. [::1] or [::1]:5000
		close_idx := strings.index_byte(reg, ']')
		if close_idx <= 1 {
			return false
		}
		host = reg[1:close_idx]
		rest := reg[close_idx + 1:]
		if len(rest) > 0 {
			if rest[0] != ':' || len(rest) == 1 {
				return false
			}
			port_str = rest[1:]
		}
		for i := 0; i < len(host); i += 1 {
			c := host[i]
			if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') || c == ':') {
				return false
			}
		}
	} else {
		colon := strings.last_index_byte(reg, ':')
		if colon >= 0 {
			host = reg[:colon]
			port_str = reg[colon + 1:]
			if len(port_str) == 0 {
				return false
			}
		}
		if len(host) == 0 {
			return false
		}
		// Reject extra colons in non-IPv6 hostname.
		if strings.index_byte(host, ':') >= 0 {
			return false
		}
		// Validate DNS labels.
		if host[0] == '.' || host[len(host) - 1] == '.' || host[0] == '-' || host[len(host) - 1] == '-' {
			return false
		}
		prev_dot := false
		for i := 0; i < len(host); i += 1 {
			c := host[i]
			if c == '.' {
				if prev_dot {
					return false
				}
				prev_dot = true
				continue
			}
			prev_dot = false
			valid := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-'
			if !valid {
				return false
			}
		}
	}

	if len(port_str) > 0 {
		for i := 0; i < len(port_str); i += 1 {
			if port_str[i] < '0' || port_str[i] > '9' {
				return false
			}
		}
		port_val, ok := strconv.parse_u64_of_base(port_str, 10)
		if !ok || port_val == 0 || port_val > 65535 {
			return false
		}
	}

	return true
}

@(private)
validate_repository :: proc(repo: string) -> Ref_Error {
	if len(repo) == 0 || len(repo) > 255 {
		return .Invalid_Repository
	}
	if repo[0] == '/' || repo[len(repo) - 1] == '/' {
		return .Invalid_Repository
	}

	// Check uppercase first for clear diagnostics.
	for i := 0; i < len(repo); i += 1 {
		if repo[i] >= 'A' && repo[i] <= 'Z' {
			return .Uppercase_Repository
		}
	}

	// Validate each slash-separated path component per OCI distribution spec:
	// [a-z0-9]+((\.|_|__|-+)[a-z0-9]+)*
	start := 0
	for start <= len(repo) {
		rel := strings.index_byte(repo[start:], '/')
		end := len(repo) if rel < 0 else start + rel
		seg := repo[start:end]
		if len(seg) == 0 {
			return .Invalid_Repository
		}
		if !is_lower_alnum(seg[0]) || !is_lower_alnum(seg[len(seg) - 1]) {
			return .Invalid_Repository
		}
		i := 0
		for i < len(seg) {
			c := seg[i]
			if is_lower_alnum(c) {
				i += 1
				continue
			}
			if c == '.' {
				if i + 1 >= len(seg) || !is_lower_alnum(seg[i + 1]) {
					return .Invalid_Repository
				}
				i += 1
				continue
			}
			if c == '_' {
				// Allow single '_' or double '__' followed by alnum.
				if i + 1 < len(seg) && seg[i + 1] == '_' {
					if i + 2 >= len(seg) || !is_lower_alnum(seg[i + 2]) {
						return .Invalid_Repository
					}
					i += 2
				} else {
					if i + 1 >= len(seg) || !is_lower_alnum(seg[i + 1]) {
						return .Invalid_Repository
					}
					i += 1
				}
				continue
			}
			if c == '-' {
				for i < len(seg) && seg[i] == '-' {
					i += 1
				}
				if i >= len(seg) || !is_lower_alnum(seg[i]) {
					return .Invalid_Repository
				}
				continue
			}
			return .Invalid_Repository
		}

		if rel < 0 {
			break
		}
		start = end + 1
	}

	return .None
}

// Unified registry host normalization used across both image references (ref.odin)
// and Docker auth/login configuration (auth.odin):
// - case-insensitive http:// / https:// scheme stripping (when allow_scheme_and_path is true)
// - rejects unknown schemes, embedded userinfo@, backslashes, and control characters
// - strips default :443 (https/default) and :80 (http) ports (including IPv6 literals)
// - lowercases host and maps Docker Hub aliases to DEFAULT_REGISTRY
@(private)
canonicalize_registry_host :: proc(
	raw: string,
	scheme_hint := "https",
	allow_scheme_and_path := false,
	allocator := context.allocator,
) -> (
	norm: string,
	eff_scheme: string,
	ok: bool,
) {
	s := strings.trim_space(raw) if allow_scheme_and_path else raw
	if len(s) == 0 {
		return "", "", false
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] <= 0x20 || s[i] == 0x7f {
			return "", "", false
		}
	}

	eff_scheme = "http" if strings.equal_fold(scheme_hint, "http") else "https"
	if allow_scheme_and_path {
		if sep := strings.index(s, "://"); sep >= 0 {
			scheme_raw := s[:sep]
			if strings.equal_fold(scheme_raw, "https") {
				eff_scheme = "https"
			} else if strings.equal_fold(scheme_raw, "http") {
				eff_scheme = "http"
			} else {
				return "", "", false
			}
			s = s[sep + 3:]
		}
		if cut := strings.index_any(s, "/?#"); cut >= 0 {
			s = s[:cut]
		}
	}

	// Reject userinfo (user:pass@host) and backslashes.
	if len(s) == 0 || strings.index_any(s, "@\\") >= 0 {
		return "", "", false
	}
	if !validate_registry(s) {
		return "", "", false
	}

	lower := strings.to_lower(s, allocator)
	host_slice := lower
	if eff_scheme == "http" && strings.has_suffix(host_slice, ":80") {
		host_slice = host_slice[:len(host_slice) - 3]
	} else if eff_scheme != "http" && strings.has_suffix(host_slice, ":443") {
		host_slice = host_slice[:len(host_slice) - 4]
	}

	if host_slice == "docker.io" ||
		host_slice == "index.docker.io" ||
		host_slice == "registry-1.docker.io" ||
		host_slice == "registry.hub.docker.com" {
		delete(lower, allocator)
		return strings.clone(DEFAULT_REGISTRY, allocator), eff_scheme, true
	}

	if len(host_slice) != len(lower) {
		trimmed := strings.clone(host_slice, allocator)
		delete(lower, allocator)
		return trimmed, eff_scheme, true
	}
	return lower, eff_scheme, true
}

@(private)
normalize_registry_host :: proc(raw_reg: string) -> string {
	if norm, _, ok := canonicalize_registry_host(raw_reg, "https", false, context.temp_allocator); ok {
		return norm
	}
	return raw_reg
}

parse_image_ref :: proc(raw: string, allocator := context.allocator) -> (ref: Image_Ref, err: Ref_Error) {
	if len(raw) == 0 {
		return {}, .Empty
	}

	// Reject any whitespace or ASCII control characters.
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c <= 0x20 || c == 0x7f {
			return {}, .Invalid_Whitespace
		}
	}

	// 1. Split optional @digest.
	name_and_tag := raw
	digest_part := ""
	at_idx := strings.index_byte(raw, '@')
	if at_idx >= 0 {
		// Reject multiple '@' signs.
		if strings.index_byte(raw[at_idx + 1:], '@') >= 0 {
			return {}, .Invalid_Digest
		}
		name_and_tag = raw[:at_idx]
		digest_part = raw[at_idx + 1:]
		if !is_valid_digest(digest_part) {
			return {}, .Invalid_Digest
		}
	}

	if len(name_and_tag) == 0 {
		return {}, .Invalid_Repository
	}

	// 2. Split optional :tag (only after the last '/' so registry:port is preserved).
	last_slash := strings.last_index_byte(name_and_tag, '/')
	tail := name_and_tag[last_slash + 1:] if last_slash >= 0 else name_and_tag
	name_part := name_and_tag
	tag_part := ""

	colon_in_tail := strings.index_byte(tail, ':')
	if colon_in_tail >= 0 {
		colon_abs := (last_slash + 1 + colon_in_tail) if last_slash >= 0 else colon_in_tail
		name_part = name_and_tag[:colon_abs]
		tag_part = name_and_tag[colon_abs + 1:]
		if !validate_tag(tag_part) {
			return {}, .Invalid_Tag
		}
	} else if len(digest_part) == 0 {
		tag_part = DEFAULT_TAG
	}

	if len(name_part) == 0 {
		return {}, .Invalid_Repository
	}

	// 3. Split optional explicit registry from repository.
	reg_part := DEFAULT_REGISTRY
	owned_reg_part := false
	defer if owned_reg_part do delete(reg_part, allocator)
	repo_part := name_part

	first_slash := strings.index_byte(name_part, '/')
	if first_slash == 0 {
		return {}, .Invalid_Repository
	}
	if first_slash > 0 {
		first_seg := name_part[:first_slash]
		rest_seg := name_part[first_slash + 1:]
		looks_like_registry := strings.index_byte(first_seg, '.') >= 0 ||
			strings.index_byte(first_seg, ':') >= 0 ||
			strings.equal_fold(first_seg, "localhost")
		if looks_like_registry {
			norm_reg, _, rok := canonicalize_registry_host(first_seg, "https", false, allocator)
			if !rok {
				return {}, .Invalid_Registry
			}
			reg_part = norm_reg
			owned_reg_part = true
			repo_part = rest_seg
		}
	}

	if repo_err := validate_repository(repo_part); repo_err != .None {
		return {}, repo_err
	}

	// 4. Docker Hub official images without namespace get "library/" prefix.
	final_repo: string
	if reg_part == DEFAULT_REGISTRY && strings.index_byte(repo_part, '/') < 0 {
		final_repo = fmt.aprintf("%s/%s", DEFAULT_LIBRARY, repo_part, allocator = allocator)
	} else {
		final_repo = strings.clone(repo_part, allocator)
	}

	final_reg: string
	if owned_reg_part {
		final_reg = reg_part
		owned_reg_part = false
	} else {
		final_reg = strings.clone(reg_part, allocator)
	}
	final_tag := strings.clone(tag_part, allocator)
	final_dig := strings.clone(digest_part, allocator)

	canonical: string
	if len(final_tag) > 0 && len(final_dig) > 0 {
		canonical = fmt.aprintf("%s/%s:%s@%s", final_reg, final_repo, final_tag, final_dig, allocator = allocator)
	} else if len(final_dig) > 0 {
		canonical = fmt.aprintf("%s/%s@%s", final_reg, final_repo, final_dig, allocator = allocator)
	} else {
		canonical = fmt.aprintf("%s/%s:%s", final_reg, final_repo, final_tag, allocator = allocator)
	}

	return Image_Ref{
		registry   = final_reg,
		repository = final_repo,
		tag        = final_tag,
		digest     = final_dig,
		canonical  = canonical,
	}, .None
}

destroy_image_ref :: proc(ref: ^Image_Ref, allocator := context.allocator) {
	delete(ref.registry, allocator)
	delete(ref.repository, allocator)
	delete(ref.tag, allocator)
	delete(ref.digest, allocator)
	delete(ref.canonical, allocator)
	ref^ = {}
}

image_ref_clone :: proc(ref: Image_Ref, allocator := context.allocator) -> Image_Ref {
	return Image_Ref{
		registry   = strings.clone(ref.registry, allocator),
		repository = strings.clone(ref.repository, allocator),
		tag        = strings.clone(ref.tag, allocator),
		digest     = strings.clone(ref.digest, allocator),
		canonical  = strings.clone(ref.canonical, allocator),
	}
}

image_ref_manifest_reference :: proc(ref: Image_Ref) -> string {
	if len(ref.digest) > 0 {
		return ref.digest
	}
	return ref.tag
}

image_ref_display_name :: proc(ref: Image_Ref, allocator := context.allocator) -> string {
	if len(ref.registry) == 0 {
		return strings.clone(ref.repository, allocator)
	}
	if ref.registry == DEFAULT_REGISTRY {
		if strings.has_prefix(ref.repository, "library/") {
			return strings.clone(ref.repository[len("library/"):], allocator)
		}
		return strings.clone(ref.repository, allocator)
	}
	return fmt.aprintf("%s/%s", ref.registry, ref.repository, allocator = allocator)
}

ref_error_string :: proc(err: Ref_Error) -> string {
	switch err {
	case .None:                 return "no error"
	case .Empty:                return "image reference is empty"
	case .Invalid_Whitespace:   return "image reference contains whitespace or control characters"
	case .Invalid_Registry:     return "invalid registry host or port"
	case .Invalid_Repository:   return "invalid repository name"
	case .Uppercase_Repository: return "repository name must be lowercase"
	case .Invalid_Tag:          return "invalid image tag"
	case .Invalid_Digest:       return "invalid digest (expected sha256:<64-hex>)"
	}
	return "unknown reference error"
}
