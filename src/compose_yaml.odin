package dokar

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

// =============================================================================
// Pure Odin YAML Parser & Compose Variable Interpolation
// =============================================================================

YAML_MAX_DEPTH                 :: 64
YAML_MAX_NODES                 :: 50_000
YAML_MAX_EXPANDED_STRING_BYTES :: 4 * 1024 * 1024 // 4 MiB

Yaml_Kind :: enum {
	Null,
	Scalar,
	Sequence,
	Mapping,
}

Yaml_Map_Entry :: struct {
	key:   string,
	value: Yaml_Node,
}

Yaml_Node :: struct {
	kind:    Yaml_Kind,
	scalar:  string,
	quoted:  bool,
	items:   [dynamic]Yaml_Node,
	entries: [dynamic]Yaml_Map_Entry,
}

yaml_node_destroy :: proc(node: ^Yaml_Node, allocator := context.allocator) {
	if node == nil {
		return
	}
	switch node.kind {
	case .Null:
	case .Scalar:
		delete(node.scalar, allocator)
	case .Sequence:
		for &item in node.items {
			yaml_node_destroy(&item, allocator)
		}
		delete(node.items)
	case .Mapping:
		for &entry in node.entries {
			delete(entry.key, allocator)
			yaml_node_destroy(&entry.value, allocator)
		}
		delete(node.entries)
	}
	node^ = {}
}

yaml_node_clone :: proc(node: Yaml_Node, allocator := context.allocator) -> Yaml_Node {
	switch node.kind {
	case .Null:
		return Yaml_Node{kind = .Null}
	case .Scalar:
		return Yaml_Node{
			kind   = .Scalar,
			scalar = strings.clone(node.scalar, allocator),
			quoted = node.quoted,
		}
	case .Sequence:
		out := Yaml_Node{
			kind  = .Sequence,
			items = make([dynamic]Yaml_Node, 0, len(node.items), allocator),
		}
		for item in node.items {
			append(&out.items, yaml_node_clone(item, allocator))
		}
		return out
	case .Mapping:
		out := Yaml_Node{
			kind    = .Mapping,
			entries = make([dynamic]Yaml_Map_Entry, 0, len(node.entries), allocator),
		}
		for entry in node.entries {
			append(&out.entries, Yaml_Map_Entry{
				key   = strings.clone(entry.key, allocator),
				value = yaml_node_clone(entry.value, allocator),
			})
		}
		return out
	}
	return Yaml_Node{kind = .Null}
}

yaml_map_get :: proc(node: ^Yaml_Node, key: string) -> (^Yaml_Node, bool) {
	if node == nil || node.kind != .Mapping {
		return nil, false
	}
	for &entry in node.entries {
		if entry.key == key {
			return &entry.value, true
		}
	}
	return nil, false
}

yaml_node_is_null :: proc(node: Yaml_Node) -> bool {
	if node.kind == .Null {
		return true
	}
	if node.kind == .Scalar && !node.quoted {
		switch node.scalar {
		case "", "~", "null", "Null", "NULL":
			return true
		}
	}
	return false
}

yaml_node_as_bool :: proc(node: Yaml_Node) -> (val: bool, ok: bool) {
	if node.kind != .Scalar {
		return false, false
	}
	switch node.scalar {
	case "true", "True", "TRUE", "yes", "Yes", "YES", "on", "On", "ON":
		return true, true
	case "false", "False", "FALSE", "no", "No", "NO", "off", "Off", "OFF":
		return false, true
	}
	return false, false
}

@(private = "file")
Yaml_Line :: struct {
	raw:     string,
	indent:  int,
	content: string,
	line_no: int,
	empty:   bool,
}

@(private = "file")
Yaml_Parser :: struct {
	lines:          []Yaml_Line,
	pos:            int,
	anchors:        map[string]Yaml_Node,
	allocator:      mem.Allocator,
	err_msg:        string,
	failed:         bool,
	depth:          int,
	node_count:     int,
	expanded_bytes: int,
}

@(private = "file")
yaml_set_err :: proc(p: ^Yaml_Parser, line_no: int, msg: string) {
	if p.failed {
		return
	}
	p.failed = true
	p.err_msg = fmt.aprintf("YAML parse error at line %d: %s", line_no, msg, allocator = p.allocator)
}

@(private = "file")
yaml_set_errf :: proc(p: ^Yaml_Parser, line_no: int, format: string, args: ..any) {
	if p.failed {
		return
	}
	p.failed = true
	inner := fmt.aprintf(format, ..args, allocator = p.allocator)
	defer delete(inner, p.allocator)
	p.err_msg = fmt.aprintf("YAML parse error at line %d: %s", line_no, inner, allocator = p.allocator)
}

@(private = "file")
yaml_account_node :: proc(p: ^Yaml_Parser, line_no: int) -> bool {
	if p.failed {
		return false
	}
	p.node_count += 1
	if p.node_count > YAML_MAX_NODES {
		yaml_set_errf(p, line_no, "YAML document exceeds maximum node limit (%d)", YAML_MAX_NODES)
		return false
	}
	return true
}

@(private = "file")
yaml_account_bytes :: proc(p: ^Yaml_Parser, line_no: int, n: int) -> bool {
	if p.failed {
		return false
	}
	if n > YAML_MAX_EXPANDED_STRING_BYTES || p.expanded_bytes > YAML_MAX_EXPANDED_STRING_BYTES - n {
		yaml_set_errf(p, line_no, "YAML document exceeds maximum expanded string limit (%d bytes)", YAML_MAX_EXPANDED_STRING_BYTES)
		return false
	}
	p.expanded_bytes += n
	return true
}

@(private = "file")
yaml_enter_depth :: proc(p: ^Yaml_Parser, line_no: int) -> bool {
	if p.failed {
		return false
	}
	p.depth += 1
	if p.depth > YAML_MAX_DEPTH {
		p.depth -= 1
		yaml_set_errf(p, line_no, "YAML nesting exceeds maximum depth (%d)", YAML_MAX_DEPTH)
		return false
	}
	return true
}

@(private = "file")
yaml_leave_depth :: proc(p: ^Yaml_Parser) {
	p.depth -= 1
}

@(private = "file")
yaml_node_clone_bounded :: proc(p: ^Yaml_Parser, node: Yaml_Node, line_no: int) -> Yaml_Node {
	if !yaml_account_node(p, line_no) {
		return Yaml_Node{kind = .Null}
	}
	switch node.kind {
	case .Null:
		return Yaml_Node{kind = .Null}
	case .Scalar:
		if !yaml_account_bytes(p, line_no, len(node.scalar)) {
			return Yaml_Node{kind = .Null}
		}
		return Yaml_Node{
			kind   = .Scalar,
			scalar = strings.clone(node.scalar, p.allocator),
			quoted = node.quoted,
		}
	case .Sequence:
		if !yaml_enter_depth(p, line_no) {
			return Yaml_Node{kind = .Null}
		}
		defer yaml_leave_depth(p)
		out := Yaml_Node{
			kind  = .Sequence,
			items = make([dynamic]Yaml_Node, 0, len(node.items), p.allocator),
		}
		for item in node.items {
			cloned := yaml_node_clone_bounded(p, item, line_no)
			if p.failed {
				yaml_node_destroy(&cloned, p.allocator)
				yaml_node_destroy(&out, p.allocator)
				return Yaml_Node{kind = .Null}
			}
			append(&out.items, cloned)
		}
		return out
	case .Mapping:
		if !yaml_enter_depth(p, line_no) {
			return Yaml_Node{kind = .Null}
		}
		defer yaml_leave_depth(p)
		out := Yaml_Node{
			kind    = .Mapping,
			entries = make([dynamic]Yaml_Map_Entry, 0, len(node.entries), p.allocator),
		}
		for entry in node.entries {
			if !yaml_account_bytes(p, line_no, len(entry.key)) {
				yaml_node_destroy(&out, p.allocator)
				return Yaml_Node{kind = .Null}
			}
			cloned_val := yaml_node_clone_bounded(p, entry.value, line_no)
			if p.failed {
				yaml_node_destroy(&cloned_val, p.allocator)
				yaml_node_destroy(&out, p.allocator)
				return Yaml_Node{kind = .Null}
			}
			append(&out.entries, Yaml_Map_Entry{
				key   = strings.clone(entry.key, p.allocator),
				value = cloned_val,
			})
		}
		return out
	}
	return Yaml_Node{kind = .Null}
}

@(private = "file")
yaml_strip_inline_comment :: proc(s: string) -> string {
	in_single := false
	in_double := false
	escaped := false
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if in_double {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				in_double = false
			}
			continue
		}
		if in_single {
			if ch == '\'' {
				if i + 1 < len(s) && s[i + 1] == '\'' {
					i += 1
				} else {
					in_single = false
				}
			}
			continue
		}
		if ch == '"' {
			in_double = true
			continue
		}
		if ch == '\'' {
			in_single = true
			continue
		}
		if ch == '#' && (i == 0 || s[i - 1] == ' ' || s[i - 1] == '\t') {
			return strings.trim_right(s[:i], " \t")
		}
	}
	return strings.trim_right(s, " \t")
}

@(private = "file")
yaml_preprocess_lines :: proc(input: string, allocator := context.allocator) -> []Yaml_Line {
	lines := make([dynamic]Yaml_Line, 0, 64, allocator)
	rem := input
	line_no := 0
	for {
		line_no += 1
		nl := strings.index_byte(rem, '\n')
		raw := rem if nl < 0 else rem[:nl]
		if len(raw) > 0 && raw[len(raw) - 1] == '\r' {
			raw = raw[:len(raw) - 1]
		}
		indent := 0
		for indent < len(raw) && raw[indent] == ' ' {
			indent += 1
		}
		rest := raw[indent:]
		trimmed := strings.trim_space(rest)
		is_empty := len(trimmed) == 0 || trimmed[0] == '#'
		if !is_empty && indent == 0 && (trimmed == "---" || trimmed == "...") {
			is_empty = true
		}
		append(&lines, Yaml_Line{
			raw     = raw,
			indent  = indent,
			content = rest,
			line_no = line_no,
			empty   = is_empty,
		})
		if nl < 0 {
			break
		}
		rem = rem[nl + 1:]
	}
	return lines[:]
}

@(private = "file")
yaml_skip_empty :: proc(p: ^Yaml_Parser) {
	for p.pos < len(p.lines) && p.lines[p.pos].empty {
		p.pos += 1
	}
}

@(private = "file")
yaml_is_seq_prefix :: proc(s: string) -> bool {
	return s == "-" || (len(s) >= 2 && s[0] == '-' && (s[1] == ' ' || s[1] == '\t'))
}

@(private = "file")
yaml_unescape_double_quoted :: proc(inner: string, allocator := context.allocator) -> (out: string, ok: bool) {
	sb := strings.builder_make(allocator)
	for i := 0; i < len(inner); i += 1 {
		ch := inner[i]
		if ch == 0 {
			strings.builder_destroy(&sb)
			return "", false
		}
		if ch == '\\' && i + 1 < len(inner) {
			i += 1
			esc := inner[i]
			switch esc {
			case 'n':
				strings.write_byte(&sb, '\n')
			case 'r':
				strings.write_byte(&sb, '\r')
			case 't':
				strings.write_byte(&sb, '\t')
			case '"':
				strings.write_byte(&sb, '"')
			case '\\':
				strings.write_byte(&sb, '\\')
			case '/':
				strings.write_byte(&sb, '/')
			case '0':
				strings.builder_destroy(&sb)
				return "", false
			case 'u':
				if i + 4 < len(inner) {
					hex_str := inner[i + 1 : i + 5]
					if v, vok := strconv.parse_u64(hex_str, 16); vok {
						if v == 0 {
							strings.builder_destroy(&sb)
							return "", false
						}
						strings.write_rune(&sb, rune(v))
						i += 4
						continue
					}
				}
				strings.write_byte(&sb, '\\')
				strings.write_byte(&sb, 'u')
			case:
				strings.write_byte(&sb, esc)
			}
		} else {
			strings.write_byte(&sb, ch)
		}
	}
	return strings.to_string(sb), true
}

@(private = "file")
yaml_unescape_single_quoted :: proc(inner: string, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	for i := 0; i < len(inner); i += 1 {
		ch := inner[i]
		if ch == '\'' && i + 1 < len(inner) && inner[i + 1] == '\'' {
			strings.write_byte(&sb, '\'')
			i += 1
		} else {
			strings.write_byte(&sb, ch)
		}
	}
	return strings.to_string(sb)
}

// Finds the unquoted mapping ':' separator (must be followed by space, tab, or end of string).
// Returns the byte index of ':', or -1 if this line is not a mapping entry.
@(private = "file")
yaml_find_mapping_colon :: proc(s: string) -> int {
	if len(s) == 0 {
		return -1
	}
	if s[0] == '"' {
		escaped := false
		for i := 1; i < len(s); i += 1 {
			if escaped {
				escaped = false
				continue
			}
			if s[i] == '\\' {
				escaped = true
				continue
			}
			if s[i] == '"' {
				j := i + 1
				for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
					j += 1
				}
				if j < len(s) && s[j] == ':' && (j + 1 == len(s) || s[j + 1] == ' ' || s[j + 1] == '\t') {
					return j
				}
				return -1
			}
		}
		return -1
	}
	if s[0] == '\'' {
		for i := 1; i < len(s); i += 1 {
			if s[i] == '\'' {
				if i + 1 < len(s) && s[i + 1] == '\'' {
					i += 1
					continue
				}
				j := i + 1
				for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
					j += 1
				}
				if j < len(s) && s[j] == ':' && (j + 1 == len(s) || s[j + 1] == ' ' || s[j + 1] == '\t') {
					return j
				}
				return -1
			}
		}
		return -1
	}
	if s[0] == '[' || s[0] == '{' || s[0] == '*' || s[0] == '&' {
		return -1
	}
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch == '#' && (i == 0 || s[i - 1] == ' ' || s[i - 1] == '\t') {
			return -1
		}
		if ch == ':' && (i + 1 == len(s) || s[i + 1] == ' ' || s[i + 1] == '\t') {
			return i
		}
	}
	return -1
}

@(private = "file")
yaml_parse_key_token :: proc(raw_key: string, line_no: int, p: ^Yaml_Parser) -> (key: string, ok: bool) {
	k := strings.trim_space(raw_key)
	if len(k) == 0 {
		yaml_set_err(p, line_no, "empty mapping key")
		return "", false
	}
	if k[0] == '"' {
		if len(k) < 2 || k[len(k) - 1] != '"' {
			yaml_set_err(p, line_no, "unterminated double-quoted mapping key")
			return "", false
		}
		unesc, uok := yaml_unescape_double_quoted(k[1 : len(k) - 1], p.allocator)
		if !uok {
			yaml_set_err(p, line_no, "NUL byte is not allowed in double-quoted mapping key")
			return "", false
		}
		if !yaml_account_bytes(p, line_no, len(unesc)) {
			delete(unesc, p.allocator)
			return "", false
		}
		return unesc, true
	}
	if k[0] == '\'' {
		if len(k) < 2 || k[len(k) - 1] != '\'' {
			yaml_set_err(p, line_no, "unterminated single-quoted mapping key")
			return "", false
		}
		unesc := yaml_unescape_single_quoted(k[1 : len(k) - 1], p.allocator)
		if !yaml_account_bytes(p, line_no, len(unesc)) {
			delete(unesc, p.allocator)
			return "", false
		}
		return unesc, true
	}
	if !yaml_account_bytes(p, line_no, len(k)) {
		return "", false
	}
	return strings.clone(k, p.allocator), true
}

@(private = "file")
yaml_extract_anchor :: proc(s: string) -> (anchor: string, rest: string, has_anchor: bool) {
	t := strings.trim_left(s, " \t")
	if len(t) < 2 || t[0] != '&' {
		return "", t, false
	}
	end := 1
	for end < len(t) && t[end] != ' ' && t[end] != '\t' {
		end += 1
	}
	if end == 1 {
		return "", t, false
	}
	return t[1:end], strings.trim_left(t[end:], " \t"), true
}

@(private = "file")
yaml_store_anchor :: proc(p: ^Yaml_Parser, name: string, node: Yaml_Node, line_no: int) {
	if len(name) == 0 {
		return
	}
	cloned := yaml_node_clone_bounded(p, node, line_no)
	if p.failed {
		yaml_node_destroy(&cloned, p.allocator)
		return
	}
	if existing, found := &p.anchors[name]; found {
		yaml_node_destroy(existing, p.allocator)
		existing^ = cloned
		return
	}
	p.anchors[strings.clone(name, p.allocator)] = cloned
}

@(private = "file")
yaml_parse_scalar_token :: proc(p: ^Yaml_Parser, raw: string, line_no: int) -> Yaml_Node {
	s := yaml_strip_inline_comment(strings.trim_left(raw, " \t"))
	if len(s) == 0 {
		return Yaml_Node{kind = .Null}
	}
	if s[0] == '*' {
		alias_name := strings.trim_space(s[1:])
		if anchored, ok := p.anchors[alias_name]; ok {
			return yaml_node_clone_bounded(p, anchored, line_no)
		}
		yaml_set_errf(p, line_no, "unknown YAML alias '*%s'", alias_name)
		return Yaml_Node{kind = .Null}
	}
	if s[0] == '"' {
		if len(s) < 2 || s[len(s) - 1] != '"' {
			yaml_set_err(p, line_no, "unterminated double-quoted string")
			return Yaml_Node{kind = .Null}
		}
		if !yaml_account_node(p, line_no) {
			return Yaml_Node{kind = .Null}
		}
		unesc, uok := yaml_unescape_double_quoted(s[1 : len(s) - 1], p.allocator)
		if !uok {
			yaml_set_err(p, line_no, "NUL byte is not allowed in double-quoted string")
			return Yaml_Node{kind = .Null}
		}
		if !yaml_account_bytes(p, line_no, len(unesc)) {
			delete(unesc, p.allocator)
			return Yaml_Node{kind = .Null}
		}
		return Yaml_Node{
			kind   = .Scalar,
			scalar = unesc,
			quoted = true,
		}
	}
	if s[0] == '\'' {
		if len(s) < 2 || s[len(s) - 1] != '\'' {
			yaml_set_err(p, line_no, "unterminated single-quoted string")
			return Yaml_Node{kind = .Null}
		}
		if !yaml_account_node(p, line_no) {
			return Yaml_Node{kind = .Null}
		}
		unesc := yaml_unescape_single_quoted(s[1 : len(s) - 1], p.allocator)
		if !yaml_account_bytes(p, line_no, len(unesc)) {
			delete(unesc, p.allocator)
			return Yaml_Node{kind = .Null}
		}
		return Yaml_Node{
			kind   = .Scalar,
			scalar = unesc,
			quoted = true,
		}
	}
	if s == "~" || s == "null" || s == "Null" || s == "NULL" {
		return Yaml_Node{kind = .Null}
	}
	if !yaml_account_node(p, line_no) {
		return Yaml_Node{kind = .Null}
	}
	if !yaml_account_bytes(p, line_no, len(s)) {
		return Yaml_Node{kind = .Null}
	}
	return Yaml_Node{
		kind   = .Scalar,
		scalar = strings.clone(s, p.allocator),
		quoted = false,
	}
}

@(private = "file")
yaml_is_block_scalar_header :: proc(s: string) -> (folded: bool, chomp: u8, explicit_indent: int, ok: bool) {
	t := yaml_strip_inline_comment(strings.trim_space(s))
	if len(t) == 0 {
		return false, 0, 0, false
	}
	if t[0] != '|' && t[0] != '>' {
		return false, 0, 0, false
	}
	folded = t[0] == '>'
	chomp = 0
	explicit_indent = 0
	for i := 1; i < len(t); i += 1 {
		ch := t[i]
		if (ch == '-' || ch == '+') && chomp == 0 {
			chomp = ch
		} else if ch >= '1' && ch <= '9' && explicit_indent == 0 {
			explicit_indent = int(ch - '0')
		} else {
			return false, 0, 0, false
		}
	}
	return folded, chomp, explicit_indent, true
}

@(private = "file")
yaml_parse_block_scalar :: proc(
	p: ^Yaml_Parser,
	parent_indent: int,
	folded: bool,
	chomp: u8,
	explicit_indent: int,
) -> Yaml_Node {
	collected := make([dynamic]string, 0, 16, p.allocator)
	defer delete(collected)

	base_indent := -1
	if explicit_indent > 0 {
		base_indent = parent_indent + explicit_indent
	}

	for p.pos < len(p.lines) {
		line := p.lines[p.pos]
		raw := line.raw
		spaces := 0
		for spaces < len(raw) && raw[spaces] == ' ' {
			spaces += 1
		}
		all_ws := spaces == len(raw)
		if !all_ws {
			if base_indent < 0 {
				if spaces <= parent_indent {
					break
				}
				base_indent = spaces
			} else if spaces < base_indent {
				break
			}
			append(&collected, raw[base_indent:])
		} else {
			if base_indent >= 0 && len(raw) > base_indent {
				append(&collected, raw[base_indent:])
			} else {
				append(&collected, "")
			}
		}
		p.pos += 1
	}

	trailing_empty := 0
	for len(collected) > 0 && len(collected[len(collected) - 1]) == 0 {
		trailing_empty += 1
		pop(&collected)
	}

	sb := strings.builder_make(p.allocator)
	if !folded {
		for l, idx in collected {
			if idx > 0 {
				strings.write_byte(&sb, '\n')
			}
			strings.write_string(&sb, l)
		}
	} else {
		for l, idx in collected {
			if idx > 0 {
				prev := collected[idx - 1]
				if len(prev) == 0 || len(l) == 0 {
					strings.write_byte(&sb, '\n')
				} else {
					strings.write_byte(&sb, ' ')
				}
			}
			strings.write_string(&sb, l)
		}
	}

	if len(collected) > 0 {
		if chomp == '+' {
			for _ in 0 ..< trailing_empty + 1 {
				strings.write_byte(&sb, '\n')
			}
		} else if chomp == 0 {
			strings.write_byte(&sb, '\n')
		}
	} else if chomp == '+' {
		for _ in 0 ..< trailing_empty {
			strings.write_byte(&sb, '\n')
		}
	}

	line_no := p.lines[p.pos - 1].line_no if p.pos > 0 && p.pos <= len(p.lines) else 1
	if !yaml_account_node(p, line_no) {
		strings.builder_destroy(&sb)
		return Yaml_Node{kind = .Null}
	}
	res_str := strings.to_string(sb)
	if !yaml_account_bytes(p, line_no, len(res_str)) {
		delete(res_str, p.allocator)
		return Yaml_Node{kind = .Null}
	}

	return Yaml_Node{
		kind   = .Scalar,
		scalar = res_str,
		quoted = true,
	}
}

// Flow cursor spanning multiple YAML lines for [...] and {...}.
@(private = "file")
Yaml_Flow_Cursor :: struct {
	p:       ^Yaml_Parser,
	text:    string,
	offset:  int,
	line_no: int,
}

@(private = "file")
yaml_flow_collect_balanced :: proc(p: ^Yaml_Parser, first_slice: string, start_line_no: int) -> (buf: string, ok: bool) {
	sb := strings.builder_make(p.allocator)
	depth := 0
	in_single := false
	in_double := false
	escaped := false
	overflow := false

	scan_chunk :: proc(
		sb: ^strings.Builder,
		chunk: string,
		depth: ^int,
		in_single: ^bool,
		in_double: ^bool,
		escaped: ^bool,
		overflow: ^bool,
	) -> bool {
		for i := 0; i < len(chunk); i += 1 {
			if strings.builder_len(sb^) >= YAML_MAX_EXPANDED_STRING_BYTES {
				overflow^ = true
				return true
			}
			ch := chunk[i]
			if in_double^ {
				strings.write_byte(sb, ch)
				if escaped^ {
					escaped^ = false
				} else if ch == '\\' {
					escaped^ = true
				} else if ch == '"' {
					in_double^ = false
				}
				continue
			}
			if in_single^ {
				strings.write_byte(sb, ch)
				if ch == '\'' {
					if i + 1 < len(chunk) && chunk[i + 1] == '\'' {
						strings.write_byte(sb, '\'')
						i += 1
					} else {
						in_single^ = false
					}
				}
				continue
			}
			if ch == '#' && (i == 0 || chunk[i - 1] == ' ' || chunk[i - 1] == '\t') {
				break
			}
			if ch == '"' {
				in_double^ = true
				strings.write_byte(sb, ch)
				continue
			}
			if ch == '\'' {
				in_single^ = true
				strings.write_byte(sb, ch)
				continue
			}
			if ch == '[' || ch == '{' {
				depth^ += 1
				if depth^ > YAML_MAX_DEPTH {
					overflow^ = true
					return true
				}
			} else if ch == ']' || ch == '}' {
				depth^ -= 1
			}
			strings.write_byte(sb, ch)
			if depth^ <= 0 {
				return true
			}
		}
		return depth^ <= 0
	}

	done := scan_chunk(&sb, first_slice, &depth, &in_single, &in_double, &escaped, &overflow)
	if overflow {
		strings.builder_destroy(&sb)
		if depth > YAML_MAX_DEPTH {
			yaml_set_errf(p, start_line_no, "YAML flow collection exceeds maximum depth (%d)", YAML_MAX_DEPTH)
		} else {
			yaml_set_errf(p, start_line_no, "YAML flow collection exceeds maximum size (%d bytes)", YAML_MAX_EXPANDED_STRING_BYTES)
		}
		return "", false
	}
	for !done {
		if p.pos >= len(p.lines) {
			strings.builder_destroy(&sb)
			yaml_set_err(p, start_line_no, "unterminated flow collection ('[' or '{')")
			return "", false
		}
		strings.write_byte(&sb, ' ')
		line := p.lines[p.pos]
		p.pos += 1
		if line.empty {
			continue
		}
		done = scan_chunk(&sb, line.content, &depth, &in_single, &in_double, &escaped, &overflow)
		if overflow {
			strings.builder_destroy(&sb)
			if depth > YAML_MAX_DEPTH {
				yaml_set_errf(p, start_line_no, "YAML flow collection exceeds maximum depth (%d)", YAML_MAX_DEPTH)
			} else {
				yaml_set_errf(p, start_line_no, "YAML flow collection exceeds maximum size (%d bytes)", YAML_MAX_EXPANDED_STRING_BYTES)
			}
			return "", false
		}
	}
	return strings.to_string(sb), true
}

@(private = "file")
yaml_flow_skip_ws :: proc(c: ^Yaml_Flow_Cursor) {
	for c.offset < len(c.text) {
		ch := c.text[c.offset]
		if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
			c.offset += 1
		} else {
			break
		}
	}
}

@(private = "file")
yaml_flow_parse_value :: proc(c: ^Yaml_Flow_Cursor) -> Yaml_Node {
	yaml_flow_skip_ws(c)
	if c.offset >= len(c.text) {
		return Yaml_Node{kind = .Null}
	}
	ch := c.text[c.offset]
	if ch == '[' {
		return yaml_flow_parse_seq(c)
	}
	if ch == '{' {
		return yaml_flow_parse_map(c)
	}
	if ch == '"' {
		start := c.offset + 1
		c.offset += 1
		escaped := false
		for c.offset < len(c.text) {
			b := c.text[c.offset]
			if escaped {
				escaped = false
				c.offset += 1
				continue
			}
			if b == '\\' {
				escaped = true
				c.offset += 1
				continue
			}
			if b == '"' {
				inner := c.text[start:c.offset]
				c.offset += 1
				if !yaml_account_node(c.p, c.line_no) {
					return Yaml_Node{kind = .Null}
				}
				unesc, uok := yaml_unescape_double_quoted(inner, c.p.allocator)
				if !uok {
					yaml_set_err(c.p, c.line_no, "NUL byte is not allowed in double-quoted string")
					return Yaml_Node{kind = .Null}
				}
				if !yaml_account_bytes(c.p, c.line_no, len(unesc)) {
					delete(unesc, c.p.allocator)
					return Yaml_Node{kind = .Null}
				}
				return Yaml_Node{
					kind   = .Scalar,
					scalar = unesc,
					quoted = true,
				}
			}
			c.offset += 1
		}
		yaml_set_err(c.p, c.line_no, "unterminated double-quoted string in flow collection")
		return Yaml_Node{kind = .Null}
	}
	if ch == '\'' {
		start := c.offset + 1
		c.offset += 1
		for c.offset < len(c.text) {
			if c.text[c.offset] == '\'' {
				if c.offset + 1 < len(c.text) && c.text[c.offset + 1] == '\'' {
					c.offset += 2
					continue
				}
				inner := c.text[start:c.offset]
				c.offset += 1
				if !yaml_account_node(c.p, c.line_no) {
					return Yaml_Node{kind = .Null}
				}
				unesc := yaml_unescape_single_quoted(inner, c.p.allocator)
				if !yaml_account_bytes(c.p, c.line_no, len(unesc)) {
					delete(unesc, c.p.allocator)
					return Yaml_Node{kind = .Null}
				}
				return Yaml_Node{
					kind   = .Scalar,
					scalar = unesc,
					quoted = true,
				}
			}
			c.offset += 1
		}
		yaml_set_err(c.p, c.line_no, "unterminated single-quoted string in flow collection")
		return Yaml_Node{kind = .Null}
	}
	start := c.offset
	for c.offset < len(c.text) {
		b := c.text[c.offset]
		if b == ',' || b == ']' || b == '}' {
			break
		}
		c.offset += 1
	}
	token := strings.trim_space(c.text[start:c.offset])
	return yaml_parse_scalar_token(c.p, token, c.line_no)
}

@(private = "file")
yaml_flow_parse_seq :: proc(c: ^Yaml_Flow_Cursor) -> Yaml_Node {
	if !yaml_account_node(c.p, c.line_no) || !yaml_enter_depth(c.p, c.line_no) {
		return Yaml_Node{kind = .Null}
	}
	defer yaml_leave_depth(c.p)
	c.offset += 1 // consume '['
	node := Yaml_Node{
		kind  = .Sequence,
		items = make([dynamic]Yaml_Node, 0, 4, c.p.allocator),
	}
	for {
		yaml_flow_skip_ws(c)
		if c.offset >= len(c.text) {
			yaml_node_destroy(&node, c.p.allocator)
			yaml_set_err(c.p, c.line_no, "unterminated flow sequence ']'")
			return Yaml_Node{kind = .Null}
		}
		if c.text[c.offset] == ']' {
			c.offset += 1
			return node
		}
		item := yaml_flow_parse_value(c)
		if c.p.failed {
			yaml_node_destroy(&item, c.p.allocator)
			yaml_node_destroy(&node, c.p.allocator)
			return Yaml_Node{kind = .Null}
		}
		append(&node.items, item)
		yaml_flow_skip_ws(c)
		if c.offset < len(c.text) && c.text[c.offset] == ',' {
			c.offset += 1
			continue
		}
		if c.offset < len(c.text) && c.text[c.offset] == ']' {
			c.offset += 1
			return node
		}
		yaml_node_destroy(&node, c.p.allocator)
		yaml_set_err(c.p, c.line_no, "expected ',' or ']' in flow sequence")
		return Yaml_Node{kind = .Null}
	}
}

@(private = "file")
yaml_flow_parse_map_key :: proc(c: ^Yaml_Flow_Cursor) -> (key: string, ok: bool) {
	yaml_flow_skip_ws(c)
	if c.offset >= len(c.text) {
		return "", false
	}
	ch := c.text[c.offset]
	if ch == '"' || ch == '\'' {
		val := yaml_flow_parse_value(c)
		if c.p.failed {
			yaml_node_destroy(&val, c.p.allocator)
			return "", false
		}
		k := val.scalar
		val.scalar = ""
		yaml_node_destroy(&val, c.p.allocator)
		return k, true
	}
	start := c.offset
	for c.offset < len(c.text) {
		b := c.text[c.offset]
		if b == ':' || b == '}' || b == ',' {
			break
		}
		c.offset += 1
	}
	raw := strings.trim_space(c.text[start:c.offset])
	if len(raw) == 0 {
		yaml_set_err(c.p, c.line_no, "empty key in flow mapping")
		return "", false
	}
	if !yaml_account_bytes(c.p, c.line_no, len(raw)) {
		return "", false
	}
	return strings.clone(raw, c.p.allocator), true
}

@(private = "file")
yaml_flow_parse_map :: proc(c: ^Yaml_Flow_Cursor) -> Yaml_Node {
	if !yaml_account_node(c.p, c.line_no) || !yaml_enter_depth(c.p, c.line_no) {
		return Yaml_Node{kind = .Null}
	}
	defer yaml_leave_depth(c.p)
	c.offset += 1 // consume '{'
	node := Yaml_Node{
		kind    = .Mapping,
		entries = make([dynamic]Yaml_Map_Entry, 0, 4, c.p.allocator),
	}
	for {
		yaml_flow_skip_ws(c)
		if c.offset >= len(c.text) {
			yaml_node_destroy(&node, c.p.allocator)
			yaml_set_err(c.p, c.line_no, "unterminated flow mapping '}'")
			return Yaml_Node{kind = .Null}
		}
		if c.text[c.offset] == '}' {
			c.offset += 1
			return node
		}
		key, kok := yaml_flow_parse_map_key(c)
		if !kok {
			yaml_node_destroy(&node, c.p.allocator)
			return Yaml_Node{kind = .Null}
		}
		yaml_flow_skip_ws(c)
		val := Yaml_Node{kind = .Null}
		if c.offset < len(c.text) && c.text[c.offset] == ':' {
			c.offset += 1
			yaml_flow_skip_ws(c)
			if c.offset < len(c.text) && c.text[c.offset] != ',' && c.text[c.offset] != '}' {
				val = yaml_flow_parse_value(c)
			}
		}
		if c.p.failed {
			delete(key, c.p.allocator)
			yaml_node_destroy(&val, c.p.allocator)
			yaml_node_destroy(&node, c.p.allocator)
			return Yaml_Node{kind = .Null}
		}
		append(&node.entries, Yaml_Map_Entry{key = key, value = val})
		yaml_flow_skip_ws(c)
		if c.offset < len(c.text) && c.text[c.offset] == ',' {
			c.offset += 1
			continue
		}
		if c.offset < len(c.text) && c.text[c.offset] == '}' {
			c.offset += 1
			return node
		}
		yaml_node_destroy(&node, c.p.allocator)
		yaml_set_err(c.p, c.line_no, "expected ',' or '}' in flow mapping")
		return Yaml_Node{kind = .Null}
	}
}

@(private = "file")
yaml_parse_flow_from_text :: proc(p: ^Yaml_Parser, first_slice: string, line_no: int) -> Yaml_Node {
	collected, ok := yaml_flow_collect_balanced(p, first_slice, line_no)
	if !ok {
		return Yaml_Node{kind = .Null}
	}
	defer delete(collected, p.allocator)

	cur := Yaml_Flow_Cursor{
		p       = p,
		text    = collected,
		offset  = 0,
		line_no = line_no,
	}
	return yaml_flow_parse_value(&cur)
}

@(private = "file")
yaml_map_upsert :: proc(m: ^Yaml_Node, key: string, val: Yaml_Node, allocator := context.allocator) {
	for &entry in m.entries {
		if entry.key == key {
			yaml_node_destroy(&entry.value, allocator)
			delete(key, allocator)
			entry.value = val
			return
		}
	}
	append(&m.entries, Yaml_Map_Entry{key = key, value = val})
}

@(private = "file")
yaml_map_merge_from :: proc(p: ^Yaml_Parser, dst: ^Yaml_Node, src: Yaml_Node, line_no: int) {
	if p.failed {
		return
	}
	if src.kind == .Mapping {
		for entry in src.entries {
			if _, exists := yaml_map_get(dst, entry.key); !exists {
				if !yaml_account_bytes(p, line_no, len(entry.key)) {
					return
				}
				cloned_val := yaml_node_clone_bounded(p, entry.value, line_no)
				if p.failed {
					yaml_node_destroy(&cloned_val, p.allocator)
					return
				}
				append(&dst.entries, Yaml_Map_Entry{
					key   = strings.clone(entry.key, p.allocator),
					value = cloned_val,
				})
			}
		}
	} else if src.kind == .Sequence {
		for item in src.items {
			if item.kind == .Mapping {
				yaml_map_merge_from(p, dst, item, line_no)
				if p.failed {
					return
				}
			}
		}
	}
}

@(private = "file")
yaml_parse_inline_or_nested_value :: proc(
	p: ^Yaml_Parser,
	val_raw: string,
	parent_indent: int,
	line_no: int,
) -> Yaml_Node {
	anchor, after_anchor, has_anchor := yaml_extract_anchor(val_raw)
	trimmed := yaml_strip_inline_comment(strings.trim_left(after_anchor, " \t"))

	res: Yaml_Node
	if len(trimmed) == 0 {
		yaml_skip_empty(p)
		if p.pos < len(p.lines) {
			next_line := p.lines[p.pos]
			if next_line.indent > parent_indent {
				res = yaml_parse_block(p, next_line.indent)
			} else if next_line.indent == parent_indent && yaml_is_seq_prefix(next_line.content) {
				res = yaml_parse_sequence(p, next_line.indent)
			} else {
				res = Yaml_Node{kind = .Null}
			}
		} else {
			res = Yaml_Node{kind = .Null}
		}
	} else if folded, chomp, exp_ind, is_blk := yaml_is_block_scalar_header(after_anchor); is_blk {
		res = yaml_parse_block_scalar(p, parent_indent, folded, chomp, exp_ind)
	} else if trimmed[0] == '[' || trimmed[0] == '{' {
		res = yaml_parse_flow_from_text(p, after_anchor, line_no)
	} else {
		res = yaml_parse_scalar_token(p, after_anchor, line_no)
	}

	if has_anchor && !p.failed {
		yaml_store_anchor(p, anchor, res, line_no)
	}
	return res
}

@(private = "file")
yaml_parse_sequence :: proc(p: ^Yaml_Parser, seq_indent: int) -> Yaml_Node {
	start_line_no := p.lines[p.pos].line_no if p.pos < len(p.lines) else 1
	if !yaml_account_node(p, start_line_no) || !yaml_enter_depth(p, start_line_no) {
		return Yaml_Node{kind = .Null}
	}
	defer yaml_leave_depth(p)
	node := Yaml_Node{
		kind  = .Sequence,
		items = make([dynamic]Yaml_Node, 0, 4, p.allocator),
	}

	for !p.failed {
		yaml_skip_empty(p)
		if p.pos >= len(p.lines) {
			break
		}
		line := p.lines[p.pos]
		if line.indent < seq_indent {
			break
		}
		if line.indent > seq_indent {
			yaml_node_destroy(&node, p.allocator)
			yaml_set_err(p, line.line_no, "unexpected indentation inside sequence")
			return Yaml_Node{kind = .Null}
		}
		if !yaml_is_seq_prefix(line.content) {
			break
		}

		p.pos += 1
		after_dash := line.content[1:]
		lead_spaces := 0
		for lead_spaces < len(after_dash) && (after_dash[lead_spaces] == ' ' || after_dash[lead_spaces] == '\t') {
			lead_spaces += 1
		}
		item_rest := after_dash[lead_spaces:]
		item_col := line.indent + 1 + lead_spaces
		item_trimmed := yaml_strip_inline_comment(item_rest)

		item: Yaml_Node
		if len(item_trimmed) == 0 {
			yaml_skip_empty(p)
			if p.pos < len(p.lines) && p.lines[p.pos].indent > seq_indent {
				item = yaml_parse_block(p, p.lines[p.pos].indent)
			} else {
				item = Yaml_Node{kind = .Null}
			}
		} else if yaml_is_seq_prefix(item_rest) {
			nested := Yaml_Node{
				kind  = .Sequence,
				items = make([dynamic]Yaml_Node, 0, 2, p.allocator),
			}
			inner_after := strings.trim_left(item_rest[1:], " \t")
			append(&nested.items, yaml_parse_inline_or_nested_value(p, inner_after, item_col, line.line_no))
			for !p.failed {
				yaml_skip_empty(p)
				if p.pos < len(p.lines) && p.lines[p.pos].indent == item_col && yaml_is_seq_prefix(p.lines[p.pos].content) {
					sub := yaml_parse_sequence(p, item_col)
					for sub_item in sub.items {
						append(&nested.items, sub_item)
					}
					delete(sub.items)
					break
				}
				break
			}
			item = nested
		} else if colon := yaml_find_mapping_colon(item_rest); colon >= 0 {
			item = yaml_parse_mapping_with_first(p, item_col, item_rest, colon, line.line_no)
		} else {
			item = yaml_parse_inline_or_nested_value(p, item_rest, seq_indent, line.line_no)
		}

		if p.failed {
			yaml_node_destroy(&item, p.allocator)
			yaml_node_destroy(&node, p.allocator)
			return Yaml_Node{kind = .Null}
		}
		append(&node.items, item)
	}
	return node
}

@(private = "file")
yaml_parse_mapping_with_first :: proc(
	p: ^Yaml_Parser,
	map_indent: int,
	first_content: string,
	first_colon: int,
	first_line_no: int,
) -> Yaml_Node {
	if !yaml_account_node(p, first_line_no) || !yaml_enter_depth(p, first_line_no) {
		return Yaml_Node{kind = .Null}
	}
	defer yaml_leave_depth(p)
	node := Yaml_Node{
		kind    = .Mapping,
		entries = make([dynamic]Yaml_Map_Entry, 0, 8, p.allocator),
	}
	merges := make([dynamic]Yaml_Node, 0, 2, p.allocator)
	defer {
		for &m in merges {
			yaml_node_destroy(&m, p.allocator)
		}
		delete(merges)
	}

	first_key, fok := yaml_parse_key_token(first_content[:first_colon], first_line_no, p)
	if !fok {
		yaml_node_destroy(&node, p.allocator)
		return Yaml_Node{kind = .Null}
	}
	first_val_raw := first_content[first_colon + 1:]
	first_val := yaml_parse_inline_or_nested_value(p, first_val_raw, map_indent, first_line_no)
	if p.failed {
		delete(first_key, p.allocator)
		yaml_node_destroy(&first_val, p.allocator)
		yaml_node_destroy(&node, p.allocator)
		return Yaml_Node{kind = .Null}
	}
	if first_key == "<<" {
		delete(first_key, p.allocator)
		append(&merges, first_val)
	} else {
		yaml_map_upsert(&node, first_key, first_val, p.allocator)
	}

	for !p.failed {
		yaml_skip_empty(p)
		if p.pos >= len(p.lines) {
			break
		}
		line := p.lines[p.pos]
		if line.indent < map_indent {
			break
		}
		if line.indent > map_indent {
			yaml_node_destroy(&node, p.allocator)
			yaml_set_err(p, line.line_no, "unexpected indentation inside mapping")
			return Yaml_Node{kind = .Null}
		}
		if yaml_is_seq_prefix(line.content) {
			break
		}
		colon := yaml_find_mapping_colon(line.content)
		if colon < 0 {
			yaml_node_destroy(&node, p.allocator)
			yaml_set_errf(p, line.line_no, "expected 'key: value' mapping entry, got '%s'", line.content)
			return Yaml_Node{kind = .Null}
		}
		p.pos += 1
		key, kok := yaml_parse_key_token(line.content[:colon], line.line_no, p)
		if !kok {
			yaml_node_destroy(&node, p.allocator)
			return Yaml_Node{kind = .Null}
		}
		val_raw := line.content[colon + 1:]
		val := yaml_parse_inline_or_nested_value(p, val_raw, map_indent, line.line_no)
		if p.failed {
			delete(key, p.allocator)
			yaml_node_destroy(&val, p.allocator)
			yaml_node_destroy(&node, p.allocator)
			return Yaml_Node{kind = .Null}
		}
		if key == "<<" {
			delete(key, p.allocator)
			append(&merges, val)
		} else {
			yaml_map_upsert(&node, key, val, p.allocator)
		}
	}

	for m in merges {
		yaml_map_merge_from(p, &node, m, first_line_no)
		if p.failed {
			yaml_node_destroy(&node, p.allocator)
			return Yaml_Node{kind = .Null}
		}
	}
	return node
}

@(private = "file")
yaml_parse_block :: proc(p: ^Yaml_Parser, expected_indent: int) -> Yaml_Node {
	yaml_skip_empty(p)
	if p.pos >= len(p.lines) {
		return Yaml_Node{kind = .Null}
	}
	line := p.lines[p.pos]
	if line.indent < expected_indent {
		return Yaml_Node{kind = .Null}
	}
	if yaml_is_seq_prefix(line.content) {
		return yaml_parse_sequence(p, line.indent)
	}
	trimmed := yaml_strip_inline_comment(line.content)
	if len(trimmed) > 0 && (trimmed[0] == '[' || trimmed[0] == '{') {
		p.pos += 1
		return yaml_parse_flow_from_text(p, line.content, line.line_no)
	}
	if colon := yaml_find_mapping_colon(line.content); colon >= 0 {
		p.pos += 1
		return yaml_parse_mapping_with_first(p, line.indent, line.content, colon, line.line_no)
	}
	p.pos += 1
	return yaml_parse_inline_or_nested_value(p, line.content, line.indent, line.line_no)
}

yaml_parse :: proc(
	input: string,
	allocator := context.allocator,
) -> (
	root: Yaml_Node,
	err_msg: string,
	ok: bool,
) {
	if strings.index_byte(input, 0) >= 0 {
		return Yaml_Node{kind = .Null}, strings.clone("YAML parse error: NUL byte is not allowed", allocator), false
	}
	lines := yaml_preprocess_lines(input, allocator)
	defer delete(lines, allocator)

	p := Yaml_Parser{
		lines     = lines,
		pos       = 0,
		anchors   = make(map[string]Yaml_Node, 8, allocator),
		allocator = allocator,
	}
	defer {
		for k, &v in p.anchors {
			delete(k, allocator)
			yaml_node_destroy(&v, allocator)
		}
		delete(p.anchors)
	}

	yaml_skip_empty(&p)
	if p.pos >= len(p.lines) {
		return Yaml_Node{kind = .Null}, "", true
	}

	root = yaml_parse_block(&p, p.lines[p.pos].indent)
	if p.failed {
		yaml_node_destroy(&root, allocator)
		return Yaml_Node{kind = .Null}, p.err_msg, false
	}
	return root, "", true
}

// =============================================================================
// Compose .env File Loader & Variable Interpolation
// =============================================================================

destroy_string_map :: proc(m: ^map[string]string, allocator := context.allocator) {
	if m == nil {
		return
	}
	for k, v in m^ {
		delete(k, allocator)
		delete(v, allocator)
	}
	delete(m^)
	m^ = nil
}

upsert_string_map :: proc(m: ^map[string]string, key: string, val: string, allocator := context.allocator) {
	if existing, ok := &m[key]; ok {
		delete(existing^, allocator)
		existing^ = strings.clone(val, allocator)
		return
	}
	m[strings.clone(key, allocator)] = strings.clone(val, allocator)
}

// Parses a Compose `.env` file into `out` (strips optional `export `, handles quoted values & comments).
parse_compose_dotenv :: proc(
	contents: string,
	out: ^map[string]string,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	rem := contents
	line_no := 0
	for {
		line_no += 1
		nl := strings.index_byte(rem, '\n')
		line := rem if nl < 0 else rem[:nl]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		if strings.index_byte(line, 0) >= 0 {
			return fmt.aprintf("invalid .env line %d: NUL byte is not allowed", line_no, allocator = allocator), false
		}

		trimmed := strings.trim_space(line)
		if len(trimmed) > 0 && trimmed[0] != '#' {
			work := trimmed
			if strings.has_prefix(work, "export ") || strings.has_prefix(work, "export\t") {
				work = strings.trim_left(work[6:], " \t")
			}
			if eq := strings.index_byte(work, '='); eq >= 0 {
				key := strings.trim_space(work[:eq])
				if len(key) == 0 {
					return fmt.aprintf("invalid .env line %d: empty variable name", line_no, allocator = allocator), false
				}
				val_raw := strings.trim_left(work[eq + 1:], " \t")
				val: string
				owns_val := false
				if len(val_raw) >= 2 && val_raw[0] == '"' {
					end_q := -1
					escaped := false
					for i := 1; i < len(val_raw); i += 1 {
						if escaped {
							escaped = false
							continue
						}
						if val_raw[i] == '\\' {
							escaped = true
							continue
						}
						if val_raw[i] == '"' {
							end_q = i
							break
						}
					}
					if end_q > 0 {
						unesc, uok := yaml_unescape_double_quoted(val_raw[1:end_q], allocator)
						if !uok {
							return fmt.aprintf("invalid .env line %d: NUL byte is not allowed", line_no, allocator = allocator), false
						}
						val = unesc
						owns_val = true
					} else {
						val = val_raw
					}
				} else if len(val_raw) >= 2 && val_raw[0] == '\'' {
					if end_q := strings.index_byte(val_raw[1:], '\''); end_q >= 0 {
						val = val_raw[1 : 1 + end_q]
					} else {
						val = val_raw
					}
				} else {
					val = yaml_strip_inline_comment(val_raw)
				}
				upsert_string_map(out, key, val, allocator)
				if owns_val {
					delete(val, allocator)
				}
			}
		}

		if nl < 0 {
			break
		}
		rem = rem[nl + 1:]
	}
	return "", true
}

load_compose_dotenv_file :: proc(
	path: string,
	out: ^map[string]string,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return fmt.aprintf("failed to read env file '%s': %v", path, rerr, allocator = allocator), false
	}
	defer delete(data, allocator)
	perr, pok := parse_compose_dotenv(string(data), out, allocator)
	if !pok {
		full := fmt.aprintf("failed to parse env file '%s': %s", path, perr, allocator = allocator)
		delete(perr, allocator)
		return full, false
	}
	return "", true
}

@(private = "file")
is_env_var_start :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_'
}

@(private = "file")
is_env_var_char :: proc(b: u8) -> bool {
	return is_env_var_start(b) || (b >= '0' && b <= '9')
}

@(private = "file")
lookup_compose_var :: proc(
	name: string,
	dotenv: map[string]string,
	host_lookup: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (val: string, found: bool, owned: bool) {
	// Process environment takes precedence over .env file (Docker Compose standard).
	if host_lookup != nil {
		if hv, hok := host_lookup(name, allocator); hok {
			return hv, true, true
		}
	}
	if dv, dok := dotenv[name]; dok {
		return dv, true, false
	}
	return "", false, false
}

// Finds the matching '}' for a '${...}' expression starting at index of '{' + 1, supporting nested '${...}'.
@(private = "file")
find_matching_brace :: proc(s: string, start: int) -> int {
	depth := 1
	for i := start; i < len(s); i += 1 {
		if s[i] == '$' && i + 1 < len(s) && s[i + 1] == '$' {
			i += 1
			continue
		}
		if s[i] == '$' && i + 1 < len(s) && s[i + 1] == '{' {
			depth += 1
			i += 1
			continue
		}
		if s[i] == '}' {
			depth -= 1
			if depth == 0 {
				return i
			}
		}
	}
	return -1
}

// Interpolates Docker Compose variable expressions:
//   $$              -> literal '$'
//   $VAR            -> value or ""
//   ${VAR}          -> value or ""
//   ${VAR:-default} -> value if set & non-empty, else default
//   ${VAR-default}  -> value if set, else default
//   ${VAR:?err}     -> value if set & non-empty, else error
//   ${VAR?err}      -> value if set, else error
//   ${VAR:+alt}     -> alt if set & non-empty, else ""
//   ${VAR+alt}      -> alt if set, else ""
interpolate_compose_string :: proc(
	input: string,
	dotenv: map[string]string,
	host_lookup: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (
	out: string,
	err_msg: string,
	ok: bool,
) {
	total_bytes := 0
	return interpolate_compose_string_impl(input, dotenv, host_lookup, 0, &total_bytes, allocator)
}

@(private = "file")
interpolate_compose_string_impl :: proc(
	input: string,
	dotenv: map[string]string,
	host_lookup: Env_Lookup_Fn,
	depth: int,
	total_bytes: ^int,
	allocator := context.allocator,
) -> (
	out: string,
	err_msg: string,
	ok: bool,
) {
	if depth > YAML_MAX_DEPTH {
		return "", fmt.aprintf("variable interpolation exceeds maximum depth (%d)", YAML_MAX_DEPTH, allocator = allocator), false
	}
	if strings.index_byte(input, 0) >= 0 {
		return "", strings.clone("NUL byte is not allowed in compose string", allocator), false
	}
	if strings.index_byte(input, '$') < 0 {
		if len(input) > YAML_MAX_EXPANDED_STRING_BYTES || total_bytes^ > YAML_MAX_EXPANDED_STRING_BYTES - len(input) {
			return "", fmt.aprintf("interpolated compose strings exceed maximum size (%d bytes)", YAML_MAX_EXPANDED_STRING_BYTES, allocator = allocator), false
		}
		total_bytes^ += len(input)
		return strings.clone(input, allocator), "", true
	}

	append_checked :: proc(sb: ^strings.Builder, s: string, total_bytes: ^int, allocator: mem.Allocator) -> (err: string, ok: bool) {
		if strings.index_byte(s, 0) >= 0 {
			return strings.clone("NUL byte is not allowed in interpolated compose value", allocator), false
		}
		if len(s) > YAML_MAX_EXPANDED_STRING_BYTES ||
		   strings.builder_len(sb^) > YAML_MAX_EXPANDED_STRING_BYTES - len(s) ||
		   total_bytes^ > YAML_MAX_EXPANDED_STRING_BYTES - len(s) {
			return fmt.aprintf("interpolated compose string exceeds maximum size (%d bytes)", YAML_MAX_EXPANDED_STRING_BYTES, allocator = allocator), false
		}
		strings.write_string(sb, s)
		total_bytes^ += len(s)
		return "", true
	}

	append_byte_checked :: proc(sb: ^strings.Builder, b: u8, total_bytes: ^int, allocator: mem.Allocator) -> (err: string, ok: bool) {
		if b == 0 {
			return strings.clone("NUL byte is not allowed in interpolated compose value", allocator), false
		}
		if strings.builder_len(sb^) >= YAML_MAX_EXPANDED_STRING_BYTES || total_bytes^ >= YAML_MAX_EXPANDED_STRING_BYTES {
			return fmt.aprintf("interpolated compose string exceeds maximum size (%d bytes)", YAML_MAX_EXPANDED_STRING_BYTES, allocator = allocator), false
		}
		strings.write_byte(sb, b)
		total_bytes^ += 1
		return "", true
	}

	sb := strings.builder_make(allocator)
	i := 0
	for i < len(input) {
		if input[i] != '$' {
			if aerr, aok := append_byte_checked(&sb, input[i], total_bytes, allocator); !aok {
				strings.builder_destroy(&sb)
				return "", aerr, false
			}
			i += 1
			continue
		}
		if i + 1 >= len(input) {
			if aerr, aok := append_byte_checked(&sb, '$', total_bytes, allocator); !aok {
				strings.builder_destroy(&sb)
				return "", aerr, false
			}
			i += 1
			continue
		}
		next := input[i + 1]
		if next == '$' {
			if aerr, aok := append_byte_checked(&sb, '$', total_bytes, allocator); !aok {
				strings.builder_destroy(&sb)
				return "", aerr, false
			}
			i += 2
			continue
		}
		if next == '{' {
			close_idx := find_matching_brace(input, i + 2)
			if close_idx < 0 {
				strings.builder_destroy(&sb)
				return "", fmt.aprintf("unterminated variable interpolation in '%s'", input, allocator = allocator), false
			}
			expr := input[i + 2 : close_idx]
			if len(expr) == 0 || !is_env_var_start(expr[0]) {
				strings.builder_destroy(&sb)
				return "", fmt.aprintf("invalid variable interpolation '${%s}'", expr, allocator = allocator), false
			}
			name_end := 1
			for name_end < len(expr) && is_env_var_char(expr[name_end]) {
				name_end += 1
			}
			var_name := expr[:name_end]
			op_rest := expr[name_end:]

			val, found, owned := lookup_compose_var(var_name, dotenv, host_lookup, allocator)
			defer if owned do delete(val, allocator)

			if len(op_rest) == 0 {
				if found {
					if aerr, aok := append_checked(&sb, val, total_bytes, allocator); !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
				}
			} else if strings.has_prefix(op_rest, ":-") {
				if found && len(val) > 0 {
					if aerr, aok := append_checked(&sb, val, total_bytes, allocator); !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
				} else {
					sub_bytes := 0
					def_val, derr, dok := interpolate_compose_string_impl(op_rest[2:], dotenv, host_lookup, depth + 1, &sub_bytes, allocator)
					if !dok {
						strings.builder_destroy(&sb)
						return "", derr, false
					}
					aerr, aok := append_checked(&sb, def_val, total_bytes, allocator)
					delete(def_val, allocator)
					if !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
				}
			} else if strings.has_prefix(op_rest, "-") {
				if found {
					if aerr, aok := append_checked(&sb, val, total_bytes, allocator); !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
				} else {
					sub_bytes := 0
					def_val, derr, dok := interpolate_compose_string_impl(op_rest[1:], dotenv, host_lookup, depth + 1, &sub_bytes, allocator)
					if !dok {
						strings.builder_destroy(&sb)
						return "", derr, false
					}
					aerr, aok := append_checked(&sb, def_val, total_bytes, allocator)
					delete(def_val, allocator)
					if !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
				}
			} else if strings.has_prefix(op_rest, ":?") {
				if found && len(val) > 0 {
					if aerr, aok := append_checked(&sb, val, total_bytes, allocator); !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
				} else {
					custom := op_rest[2:]
					strings.builder_destroy(&sb)
					if len(custom) > 0 {
						return "", fmt.aprintf("required variable %s is missing or empty: %s", var_name, custom, allocator = allocator), false
					}
					return "", fmt.aprintf("required variable %s is missing or empty", var_name, allocator = allocator), false
				}
			} else if strings.has_prefix(op_rest, "?") {
				if found {
					if aerr, aok := append_checked(&sb, val, total_bytes, allocator); !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
				} else {
					custom := op_rest[1:]
					strings.builder_destroy(&sb)
					if len(custom) > 0 {
						return "", fmt.aprintf("required variable %s is not set: %s", var_name, custom, allocator = allocator), false
					}
					return "", fmt.aprintf("required variable %s is not set", var_name, allocator = allocator), false
				}
			} else if strings.has_prefix(op_rest, ":+") {
				if found && len(val) > 0 {
					sub_bytes := 0
					alt_val, aerr, aok := interpolate_compose_string_impl(op_rest[2:], dotenv, host_lookup, depth + 1, &sub_bytes, allocator)
					if !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
					cerr, cok := append_checked(&sb, alt_val, total_bytes, allocator)
					delete(alt_val, allocator)
					if !cok {
						strings.builder_destroy(&sb)
						return "", cerr, false
					}
				}
			} else if strings.has_prefix(op_rest, "+") {
				if found {
					sub_bytes := 0
					alt_val, aerr, aok := interpolate_compose_string_impl(op_rest[1:], dotenv, host_lookup, depth + 1, &sub_bytes, allocator)
					if !aok {
						strings.builder_destroy(&sb)
						return "", aerr, false
					}
					cerr, cok := append_checked(&sb, alt_val, total_bytes, allocator)
					delete(alt_val, allocator)
					if !cok {
						strings.builder_destroy(&sb)
						return "", cerr, false
					}
				}
			} else {
				strings.builder_destroy(&sb)
				return "", fmt.aprintf("unsupported variable interpolation operator in '${%s}'", expr, allocator = allocator), false
			}
			i = close_idx + 1
			continue
		}
		if is_env_var_start(next) {
			name_end := i + 2
			for name_end < len(input) && is_env_var_char(input[name_end]) {
				name_end += 1
			}
			var_name := input[i + 1 : name_end]
			val, found, owned := lookup_compose_var(var_name, dotenv, host_lookup, allocator)
			if found {
				aerr, aok := append_checked(&sb, val, total_bytes, allocator)
				if owned {
					delete(val, allocator)
				}
				if !aok {
					strings.builder_destroy(&sb)
					return "", aerr, false
				}
			} else if owned {
				delete(val, allocator)
			}
			i = name_end
			continue
		}
		// Bare '$' followed by non-identifier character (e.g. "$@" in shell command) -> keep literal.
		if aerr, aok := append_byte_checked(&sb, '$', total_bytes, allocator); !aok {
			strings.builder_destroy(&sb)
			return "", aerr, false
		}
		i += 1
	}

	return strings.to_string(sb), "", true
}

// Recursively interpolates all scalar values and mapping keys in a parsed YAML tree.
yaml_interpolate_node :: proc(
	node: ^Yaml_Node,
	dotenv: map[string]string,
	host_lookup: Env_Lookup_Fn,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	total_bytes := 0
	return yaml_interpolate_node_impl(node, dotenv, host_lookup, 0, &total_bytes, allocator)
}

@(private = "file")
yaml_interpolate_node_impl :: proc(
	node: ^Yaml_Node,
	dotenv: map[string]string,
	host_lookup: Env_Lookup_Fn,
	depth: int,
	total_bytes: ^int,
	allocator := context.allocator,
) -> (
	err_msg: string,
	ok: bool,
) {
	if node == nil {
		return "", true
	}
	if depth > YAML_MAX_DEPTH {
		return fmt.aprintf("YAML interpolation exceeds maximum depth (%d)", YAML_MAX_DEPTH, allocator = allocator), false
	}
	switch node.kind {
	case .Null:
		return "", true
	case .Scalar:
		interp, err, iok := interpolate_compose_string_impl(node.scalar, dotenv, host_lookup, 0, total_bytes, allocator)
		if !iok {
			return err, false
		}
		delete(node.scalar, allocator)
		node.scalar = interp
		return "", true
	case .Sequence:
		for &item in node.items {
			if err, iok := yaml_interpolate_node_impl(&item, dotenv, host_lookup, depth + 1, total_bytes, allocator); !iok {
				return err, false
			}
		}
		return "", true
	case .Mapping:
		for &entry in node.entries {
			interp_k, kerr, kok := interpolate_compose_string_impl(entry.key, dotenv, host_lookup, 0, total_bytes, allocator)
			if !kok {
				return kerr, false
			}
			delete(entry.key, allocator)
			entry.key = interp_k
			if err, vok := yaml_interpolate_node_impl(&entry.value, dotenv, host_lookup, depth + 1, total_bytes, allocator); !vok {
				return err, false
			}
		}
		return "", true
	}
	return "", true
}
