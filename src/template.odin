package dokar

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// =============================================================================
// Filter Key=Value Parsing, Glob Matching, and Linear-Time Regex Matching
// =============================================================================

Filter_KV :: struct {
	key: string,
	val: string,
}

parse_filter_kv :: proc(raw: string) -> (kv: Filter_KV, ok: bool) {
	eq := strings.index_byte(raw, '=')
	if eq <= 0 {
		return {}, false
	}
	return Filter_KV{
		key = raw[:eq],
		val = raw[eq + 1:],
	}, true
}

// Matches a single non-'*' glob unit at pat[pi] against byte ch.
@(private = "file")
glob_match_unit :: proc(pat: string, pi: int, ch: u8) -> (next_pi: int, matched: bool) {
	c := pat[pi]
	switch c {
	case '?':
		return pi + 1, true
	case '[':
		end := pi + 1
		neg := false
		if end < len(pat) && (pat[end] == '^' || pat[end] == '!') {
			neg = true
			end += 1
		}
		if end < len(pat) && pat[end] == ']' {
			end += 1
		}
		for end < len(pat) && pat[end] != ']' {
			end += 1
		}
		if end >= len(pat) {
			return pi + 1, ch == '['
		}
		hit := false
		k := pi + 1 + (1 if neg else 0)
		for k < end {
			if k + 2 < end && pat[k + 1] == '-' {
				if ch >= pat[k] && ch <= pat[k + 2] {
					hit = true
				}
				k += 3
			} else {
				if ch == pat[k] {
					hit = true
				}
				k += 1
			}
		}
		if neg {
			hit = !hit
		}
		return end + 1, hit
	case '\\':
		lit_idx := pi + 1 if pi + 1 < len(pat) else pi
		return lit_idx + 1, ch == pat[lit_idx]
	case:
		return pi + 1, ch == c
	}
}

// Iterative two-pointer wildcard glob matcher supporting '*', '?', '[abc]' / '[a-z]' / '[^abc]' / '[!abc]', and '\' escapes.
// O(len(pattern) * len(text)) worst-case time, zero heap allocations, no recursion.
glob_match :: proc(pattern: string, text: string) -> bool {
	pi := 0
	ti := 0
	star_pi := -1
	star_ti := -1

	for ti < len(text) {
		if pi < len(pattern) {
			if pattern[pi] == '*' {
				for pi < len(pattern) && pattern[pi] == '*' {
					pi += 1
				}
				star_pi = pi
				star_ti = ti
				continue
			}
			next_pi, hit := glob_match_unit(pattern, pi, text[ti])
			if hit {
				pi = next_pi
				ti += 1
				continue
			}
		}
		if star_pi >= 0 {
			star_ti += 1
			ti = star_ti
			pi = star_pi
			continue
		}
		return false
	}

	for pi < len(pattern) && pattern[pi] == '*' {
		pi += 1
	}
	return pi == len(pattern)
}

// =============================================================================
// Lightweight Linear-Time Thompson NFA Regex Engine (for ps -f name=<regex>)
// Supports: ^, $, ., *, +, ?, {n,m}, [...], [^...], (...), (?:...), |, \d\w\s\.
// =============================================================================

MAX_RX_INSTS :: 4096
MAX_RX_DEPTH :: 32

@(private = "file")
Rx_Inst_Kind :: enum {
	Char,
	Any,
	Class,
	Anchor_Start,
	Anchor_End,
	Split,
	Jump,
	Match,
}

@(private = "file")
Rx_Inst :: struct {
	kind: Rx_Inst_Kind,
	ch:   u8,
	bits: [4]u64,
	out1: int,
	out2: int,
}

@(private = "file")
Rx_Patch :: struct {
	inst: int,
	slot: u8, // 1 = out1, 2 = out2
}

@(private = "file")
Rx_Sub :: struct {
	start: int,
	outs:  [dynamic]Rx_Patch,
}

@(private = "file")
Rx_Parser :: struct {
	pat:   string,
	pos:   int,
	prog:  [dynamic]Rx_Inst,
	alloc: mem.Allocator,
	depth: int,
	err:   bool,
}

@(private = "file")
rx_bitset_set :: proc(bits: ^[4]u64, b: u8) {
	bits[b >> 6] |= u64(1) << (b & 63)
}

@(private = "file")
rx_bitset_has :: proc(bits: [4]u64, b: u8) -> bool {
	return (bits[b >> 6] & (u64(1) << (b & 63))) != 0
}

@(private = "file")
rx_bitset_invert :: proc(bits: ^[4]u64) {
	for i in 0 ..< 4 {
		bits[i] = ~bits[i]
	}
}

@(private = "file")
rx_bitset_add_escape :: proc(bits: ^[4]u64, esc: u8) {
	switch esc {
	case 'd':
		for b := u8('0'); b <= '9'; b += 1 do rx_bitset_set(bits, b)
	case 'D':
		for b in 0 ..< 256 {
			if !(b >= '0' && b <= '9') do rx_bitset_set(bits, u8(b))
		}
	case 'w':
		for b := u8('a'); b <= 'z'; b += 1 do rx_bitset_set(bits, b)
		for b := u8('A'); b <= 'Z'; b += 1 do rx_bitset_set(bits, b)
		for b := u8('0'); b <= '9'; b += 1 do rx_bitset_set(bits, b)
		rx_bitset_set(bits, '_')
	case 'W':
		for b in 0 ..< 256 {
			is_w := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
			if !is_w do rx_bitset_set(bits, u8(b))
		}
	case 's':
		rx_bitset_set(bits, ' ')
		rx_bitset_set(bits, '\t')
		rx_bitset_set(bits, '\n')
		rx_bitset_set(bits, '\r')
		rx_bitset_set(bits, '\f')
		rx_bitset_set(bits, '\v')
	case 'S':
		for b in 0 ..< 256 {
			is_s := b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f' || b == '\v'
			if !is_s do rx_bitset_set(bits, u8(b))
		}
	case 't':
		rx_bitset_set(bits, '\t')
	case 'n':
		rx_bitset_set(bits, '\n')
	case 'r':
		rx_bitset_set(bits, '\r')
	case:
		rx_bitset_set(bits, esc)
	}
}

@(private = "file")
rx_emit :: proc(p: ^Rx_Parser, inst: Rx_Inst) -> int {
	if p.err || len(p.prog) >= MAX_RX_INSTS {
		p.err = true
		return 0
	}
	idx := len(p.prog)
	append(&p.prog, inst)
	return idx
}

@(private = "file")
rx_patch :: proc(p: ^Rx_Parser, outs: []Rx_Patch, target: int) {
	if p.err {
		return
	}
	for pt in outs {
		if pt.inst < 0 || pt.inst >= len(p.prog) {
			continue
		}
		if pt.slot == 1 {
			p.prog[pt.inst].out1 = target
		} else {
			p.prog[pt.inst].out2 = target
		}
	}
}

@(private = "file")
rx_make_outs :: proc(p: ^Rx_Parser, initial: ..Rx_Patch) -> [dynamic]Rx_Patch {
	d := make([dynamic]Rx_Patch, 0, max(len(initial), 2), p.alloc)
	for x in initial {
		append(&d, x)
	}
	return d
}

@(private = "file")
rx_clone_sub :: proc(p: ^Rx_Parser, start_idx: int, end_idx: int) -> Rx_Sub {
	base := len(p.prog)
	count := end_idx - start_idx
	if p.err || count < 0 || base + count > MAX_RX_INSTS {
		p.err = true
		return {}
	}
	outs := make([dynamic]Rx_Patch, 0, 4, p.alloc)
	for i := 0; i < count; i += 1 {
		inst := p.prog[start_idx + i]
		if inst.out1 >= start_idx && inst.out1 < end_idx {
			inst.out1 = base + (inst.out1 - start_idx)
		} else if inst.out1 == -1 {
			append(&outs, Rx_Patch{inst = base + i, slot = 1})
		}
		if inst.kind == .Split {
			if inst.out2 >= start_idx && inst.out2 < end_idx {
				inst.out2 = base + (inst.out2 - start_idx)
			} else if inst.out2 == -1 {
				append(&outs, Rx_Patch{inst = base + i, slot = 2})
			}
		}
		append(&p.prog, inst)
	}
	return Rx_Sub{start = base, outs = outs}
}

@(private = "file")
rx_parse_alt :: proc(p: ^Rx_Parser) -> Rx_Sub {
	left := rx_parse_concat(p)
	if p.err do return left
	for p.pos < len(p.pat) && p.pat[p.pos] == '|' {
		p.pos += 1
		right := rx_parse_concat(p)
		if p.err do return left
		sp := rx_emit(p, Rx_Inst{kind = .Split, out1 = left.start, out2 = right.start})
		combined := make([dynamic]Rx_Patch, 0, len(left.outs) + len(right.outs), p.alloc)
		for o in left.outs do append(&combined, o)
		for o in right.outs do append(&combined, o)
		left = Rx_Sub{start = sp, outs = combined}
	}
	return left
}

@(private = "file")
rx_parse_concat :: proc(p: ^Rx_Parser) -> Rx_Sub {
	has_first := false
	acc: Rx_Sub
	for p.pos < len(p.pat) {
		c := p.pat[p.pos]
		if c == '|' || c == ')' {
			break
		}
		item := rx_parse_quantified(p)
		if p.err do return acc
		if !has_first {
			acc = item
			has_first = true
		} else {
			rx_patch(p, acc.outs[:], item.start)
			acc.outs = item.outs
		}
	}
	if !has_first {
		nop := rx_emit(p, Rx_Inst{kind = .Jump, out1 = -1})
		return Rx_Sub{start = nop, outs = rx_make_outs(p, Rx_Patch{inst = nop, slot = 1})}
	}
	return acc
}

@(private = "file")
rx_parse_quantified :: proc(p: ^Rx_Parser) -> Rx_Sub {
	atom_start_pc := len(p.prog)
	sub := rx_parse_atom(p)
	if p.err do return sub
	atom_end_pc := len(p.prog)

	for p.pos < len(p.pat) {
		c := p.pat[p.pos]
		switch c {
		case '*':
			p.pos += 1
			if p.pos < len(p.pat) && p.pat[p.pos] == '?' do p.pos += 1
			sp := rx_emit(p, Rx_Inst{kind = .Split, out1 = sub.start, out2 = -1})
			rx_patch(p, sub.outs[:], sp)
			sub = Rx_Sub{start = sp, outs = rx_make_outs(p, Rx_Patch{inst = sp, slot = 2})}
		case '+':
			p.pos += 1
			if p.pos < len(p.pat) && p.pat[p.pos] == '?' do p.pos += 1
			sp := rx_emit(p, Rx_Inst{kind = .Split, out1 = sub.start, out2 = -1})
			rx_patch(p, sub.outs[:], sp)
			sub = Rx_Sub{start = sub.start, outs = rx_make_outs(p, Rx_Patch{inst = sp, slot = 2})}
		case '?':
			p.pos += 1
			if p.pos < len(p.pat) && p.pat[p.pos] == '?' do p.pos += 1
			sp := rx_emit(p, Rx_Inst{kind = .Split, out1 = sub.start, out2 = -1})
			outs := make([dynamic]Rx_Patch, 0, len(sub.outs) + 1, p.alloc)
			for o in sub.outs do append(&outs, o)
			append(&outs, Rx_Patch{inst = sp, slot = 2})
			sub = Rx_Sub{start = sp, outs = outs}
		case '{':
			save_pos := p.pos
			min_rep, max_rep, has_max, rok := rx_try_parse_brace_quant(p)
			if !rok {
				p.pos = save_pos
				return sub
			}
			if p.pos < len(p.pat) && p.pat[p.pos] == '?' do p.pos += 1
			if min_rep > 64 || (has_max && max_rep > 64) {
				p.err = true
				return sub
			}
			first_used := false
			result: Rx_Sub
			if min_rep == 0 {
				nop := rx_emit(p, Rx_Inst{kind = .Jump, out1 = -1})
				result = Rx_Sub{start = nop, outs = rx_make_outs(p, Rx_Patch{inst = nop, slot = 1})}
			} else {
				result = sub
				first_used = true
				for _ in 1 ..< min_rep {
					cp := rx_clone_sub(p, atom_start_pc, atom_end_pc)
					if p.err do return sub
					rx_patch(p, result.outs[:], cp.start)
					result.outs = cp.outs
				}
			}
			if !has_max {
				cp := rx_clone_sub(p, atom_start_pc, atom_end_pc)
				if p.err do return sub
				sp := rx_emit(p, Rx_Inst{kind = .Split, out1 = cp.start, out2 = -1})
				if p.err do return sub
				rx_patch(p, cp.outs[:], sp)
				rx_patch(p, result.outs[:], sp)
				result.outs = rx_make_outs(p, Rx_Patch{inst = sp, slot = 2})
			} else if max_rep > min_rep {
				for _ in min_rep ..< max_rep {
					cp := sub if !first_used else rx_clone_sub(p, atom_start_pc, atom_end_pc)
					if p.err do return sub
					first_used = true
					sp := rx_emit(p, Rx_Inst{kind = .Split, out1 = cp.start, out2 = -1})
					if p.err do return sub
					rx_patch(p, result.outs[:], sp)
					outs := make([dynamic]Rx_Patch, 0, len(cp.outs) + 1, p.alloc)
					for o in cp.outs do append(&outs, o)
					append(&outs, Rx_Patch{inst = sp, slot = 2})
					result.outs = outs
				}
			}
			sub = result
			atom_start_pc = len(p.prog)
			atom_end_pc = len(p.prog)
		case:
			return sub
		}
	}
	return sub
}

@(private = "file")
rx_try_parse_brace_quant :: proc(p: ^Rx_Parser) -> (min_r: int, max_r: int, has_max: bool, ok: bool) {
	if p.pos >= len(p.pat) || p.pat[p.pos] != '{' do return 0, 0, false, false
	p.pos += 1
	n1_start := p.pos
	for p.pos < len(p.pat) && p.pat[p.pos] >= '0' && p.pat[p.pos] <= '9' {
		p.pos += 1
	}
	if p.pos == n1_start do return 0, 0, false, false
	v1, v1ok := strconv.parse_int(p.pat[n1_start:p.pos])
	if !v1ok || v1 < 0 do return 0, 0, false, false
	if p.pos < len(p.pat) && p.pat[p.pos] == '}' {
		p.pos += 1
		return v1, v1, true, true
	}
	if p.pos >= len(p.pat) || p.pat[p.pos] != ',' do return 0, 0, false, false
	p.pos += 1
	if p.pos < len(p.pat) && p.pat[p.pos] == '}' {
		p.pos += 1
		return v1, 0, false, true
	}
	n2_start := p.pos
	for p.pos < len(p.pat) && p.pat[p.pos] >= '0' && p.pat[p.pos] <= '9' {
		p.pos += 1
	}
	if p.pos == n2_start || p.pos >= len(p.pat) || p.pat[p.pos] != '}' do return 0, 0, false, false
	v2, v2ok := strconv.parse_int(p.pat[n2_start:p.pos])
	if !v2ok || v2 < v1 do return 0, 0, false, false
	p.pos += 1
	return v1, v2, true, true
}

@(private = "file")
rx_parse_atom :: proc(p: ^Rx_Parser) -> Rx_Sub {
	c := p.pat[p.pos]
	switch c {
	case '(':
		p.depth += 1
		if p.depth > MAX_RX_DEPTH {
			p.depth -= 1
			p.err = true
			return {}
		}
		defer p.depth -= 1
		p.pos += 1
		if p.pos + 1 < len(p.pat) && p.pat[p.pos] == '?' && p.pat[p.pos + 1] == ':' {
			p.pos += 2
		}
		sub := rx_parse_alt(p)
		if p.err do return sub
		if p.pos >= len(p.pat) || p.pat[p.pos] != ')' {
			p.err = true
			return sub
		}
		p.pos += 1
		return sub
	case '.':
		p.pos += 1
		id := rx_emit(p, Rx_Inst{kind = .Any, out1 = -1})
		return Rx_Sub{start = id, outs = rx_make_outs(p, Rx_Patch{inst = id, slot = 1})}
	case '^':
		p.pos += 1
		id := rx_emit(p, Rx_Inst{kind = .Anchor_Start, out1 = -1})
		return Rx_Sub{start = id, outs = rx_make_outs(p, Rx_Patch{inst = id, slot = 1})}
	case '$':
		p.pos += 1
		id := rx_emit(p, Rx_Inst{kind = .Anchor_End, out1 = -1})
		return Rx_Sub{start = id, outs = rx_make_outs(p, Rx_Patch{inst = id, slot = 1})}
	case '[':
		return rx_parse_class(p)
	case '\\':
		p.pos += 1
		if p.pos >= len(p.pat) {
			p.err = true
			return {}
		}
		esc := p.pat[p.pos]
		p.pos += 1
		if esc == 'd' || esc == 'D' || esc == 'w' || esc == 'W' || esc == 's' || esc == 'S' {
			bits: [4]u64
			rx_bitset_add_escape(&bits, esc)
			id := rx_emit(p, Rx_Inst{kind = .Class, bits = bits, out1 = -1})
			return Rx_Sub{start = id, outs = rx_make_outs(p, Rx_Patch{inst = id, slot = 1})}
		}
		ch := esc
		if esc == 't' do ch = '\t'
		else if esc == 'n' do ch = '\n'
		else if esc == 'r' do ch = '\r'
		id := rx_emit(p, Rx_Inst{kind = .Char, ch = ch, out1 = -1})
		return Rx_Sub{start = id, outs = rx_make_outs(p, Rx_Patch{inst = id, slot = 1})}
	case '*', '+', '?':
		p.err = true
		return {}
	case:
		p.pos += 1
		id := rx_emit(p, Rx_Inst{kind = .Char, ch = c, out1 = -1})
		return Rx_Sub{start = id, outs = rx_make_outs(p, Rx_Patch{inst = id, slot = 1})}
	}
}

@(private = "file")
rx_parse_class :: proc(p: ^Rx_Parser) -> Rx_Sub {
	p.pos += 1
	neg := false
	if p.pos < len(p.pat) && p.pat[p.pos] == '^' {
		neg = true
		p.pos += 1
	}
	bits: [4]u64
	first := true
	for p.pos < len(p.pat) {
		if p.pat[p.pos] == ']' && !first {
			p.pos += 1
			if neg {
				rx_bitset_invert(&bits)
			}
			id := rx_emit(p, Rx_Inst{kind = .Class, bits = bits, out1 = -1})
			return Rx_Sub{start = id, outs = rx_make_outs(p, Rx_Patch{inst = id, slot = 1})}
		}
		first = false
		if p.pat[p.pos] == '\\' && p.pos + 1 < len(p.pat) {
			p.pos += 1
			esc := p.pat[p.pos]
			p.pos += 1
			rx_bitset_add_escape(&bits, esc)
			continue
		}
		lo := p.pat[p.pos]
		p.pos += 1
		if p.pos + 1 < len(p.pat) && p.pat[p.pos] == '-' && p.pat[p.pos + 1] != ']' {
			p.pos += 1
			hi := p.pat[p.pos]
			p.pos += 1
			if hi < lo {
				p.err = true
				return {}
			}
			for b := int(lo); b <= int(hi); b += 1 {
				rx_bitset_set(&bits, u8(b))
			}
		} else {
			rx_bitset_set(&bits, lo)
		}
	}
	p.err = true
	return {}
}

// Unanchored regex search: returns (true, true) if pattern matches any substring of text,
// (false, true) if no match, or (false, false) if pattern is invalid regex syntax.
regex_search :: proc(pattern: string, text: string, allocator := context.allocator) -> (matched: bool, ok: bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	p := Rx_Parser{
		pat   = pattern,
		pos   = 0,
		prog  = make([dynamic]Rx_Inst, 0, max(len(pattern) * 2, 16), a),
		alloc = a,
	}
	root := rx_parse_alt(&p)
	if p.err || p.pos != len(p.pat) {
		return false, false
	}
	m_id := rx_emit(&p, Rx_Inst{kind = .Match})
	if p.err {
		return false, false
	}
	rx_patch(&p, root.outs[:], m_id)

	n_inst := len(p.prog)
	visited := make([]int, n_inst, a)
	curr := make([dynamic]int, 0, n_inst, a)
	next := make([dynamic]int, 0, n_inst, a)
	gen := 0

	add_state :: proc(prog: []Rx_Inst, list: ^[dynamic]int, visited: []int, gen: int, pc: int, pos: int, text_len: int) {
		if pc < 0 || pc >= len(prog) || visited[pc] == gen {
			return
		}
		visited[pc] = gen
		inst := prog[pc]
		#partial switch inst.kind {
		case .Jump:
			add_state(prog, list, visited, gen, inst.out1, pos, text_len)
		case .Split:
			add_state(prog, list, visited, gen, inst.out1, pos, text_len)
			add_state(prog, list, visited, gen, inst.out2, pos, text_len)
		case .Anchor_Start:
			if pos == 0 {
				add_state(prog, list, visited, gen, inst.out1, pos, text_len)
			}
		case .Anchor_End:
			if pos == text_len {
				add_state(prog, list, visited, gen, inst.out1, pos, text_len)
			}
		case:
			append(list, pc)
		}
	}

	for pos := 0; pos <= len(text); pos += 1 {
		gen += 1
		if pos == 0 {
			add_state(p.prog[:], &curr, visited, gen, root.start, pos, len(text))
		} else {
			for pc in curr {
				visited[pc] = gen
			}
			add_state(p.prog[:], &curr, visited, gen, root.start, pos, len(text))
		}

		for pc in curr {
			if p.prog[pc].kind == .Match {
				return true, true
			}
		}
		if pos == len(text) {
			break
		}

		ch := text[pos]
		clear(&next)
		gen += 1
		for pc in curr {
			inst := p.prog[pc]
			#partial switch inst.kind {
			case .Char:
				if inst.ch == ch {
					add_state(p.prog[:], &next, visited, gen, inst.out1, pos + 1, len(text))
				}
			case .Any:
				if ch != '\n' {
					add_state(p.prog[:], &next, visited, gen, inst.out1, pos + 1, len(text))
				}
			case .Class:
				if rx_bitset_has(inst.bits, ch) {
					add_state(p.prog[:], &next, visited, gen, inst.out1, pos + 1, len(text))
				}
			}
		}
		curr, next = next, curr
	}
	return false, true
}

// =============================================================================
// Compact Deterministic JSON Marshaling
// =============================================================================

write_compact_json :: proc(sb: ^strings.Builder, val: json.Value, allocator := context.allocator) {
	switch v in val {
	case json.Null:
		strings.write_string(sb, "null")
	case json.Boolean:
		strings.write_string(sb, "true" if v else "false")
	case json.Integer:
		fmt.sbprintf(sb, "%d", v)
	case json.Float:
		fmt.sbprintf(sb, "%g", v)
	case json.String:
		write_json_escaped_string(sb, v)
	case json.Array:
		strings.write_byte(sb, '[')
		for elem, i in v {
			if i > 0 do strings.write_byte(sb, ',')
			write_compact_json(sb, elem, allocator)
		}
		strings.write_byte(sb, ']')
	case json.Object:
		keys := make([]string, len(v), allocator)
		defer delete(keys, allocator)
		idx := 0
		for k in v {
			keys[idx] = k
			idx += 1
		}
		slice.sort(keys)
		strings.write_byte(sb, '{')
		for k, i in keys {
			if i > 0 do strings.write_byte(sb, ',')
			write_json_escaped_string(sb, k)
			strings.write_byte(sb, ':')
			write_compact_json(sb, v[k], allocator)
		}
		strings.write_byte(sb, '}')
	}
}

marshal_compact_json :: proc(val: json.Value, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	write_compact_json(&sb, val, allocator)
	return strings.to_string(sb)
}

// =============================================================================
// Reusable Go-Template Engine (text/template subset + Docker CLI extensions)
// =============================================================================

Template_Mode :: enum {
	Normal,
	Raw_JSON,
	Table,
}

@(private = "file")
Tmpl_Expr_Kind :: enum {
	Dot,
	Field,
	Root,
	Var,
	Ident,
	String,
	Int,
	Float,
	Bool,
	Nil,
	Paren,
}

@(private = "file")
Tmpl_Expr :: struct {
	kind:      Tmpl_Expr_Kind,
	text:      string,
	fields:    []string,
	int_val:   i64,
	float_val: f64,
	bool_val:  bool,
	pipeline:  ^Tmpl_Pipeline,
}

@(private = "file")
Tmpl_Command :: struct {
	args: []Tmpl_Expr,
}

@(private = "file")
Tmpl_Pipeline :: struct {
	decl_vars: []string,
	cmds:      []Tmpl_Command,
}

@(private = "file")
Tmpl_Node_Kind :: enum {
	Text,
	Action,
	If,
	Range,
	With,
}

@(private = "file")
Tmpl_Node :: struct {
	kind:      Tmpl_Node_Kind,
	text:      string,
	pipeline:  ^Tmpl_Pipeline,
	then_body: []Tmpl_Node,
	else_body: []Tmpl_Node,
}

Template :: struct {
	mode:  Template_Mode,
	root:  []Tmpl_Node,
	arena: mem.Dynamic_Arena,
}

template_destroy :: proc(tmpl: ^Template) {
	mem.dynamic_arena_destroy(&tmpl.arena)
	tmpl^ = {}
}

// =============================================================================
// Template Lexing & Parsing
// =============================================================================

@(private = "file")
Tmpl_Segment_Kind :: enum {
	Text,
	Action,
	Comment,
}

@(private = "file")
Tmpl_Segment :: struct {
	kind:       Tmpl_Segment_Kind,
	text:       string,
	trim_left:  bool,
	trim_right: bool,
}

@(private = "file")
is_ascii_space :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

@(private = "file")
is_ident_start :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_'
}

@(private = "file")
is_ident_char :: proc(b: u8) -> bool {
	return is_ident_start(b) || (b >= '0' && b <= '9')
}

// Unescapes literal \t and \n sequences in raw text segments outside {{...}} (Docker CLI convention).
@(private = "file")
unescape_format_text :: proc(s: string, alloc: mem.Allocator) -> string {
	if strings.index_byte(s, '\\') < 0 {
		return strings.clone(s, alloc)
	}
	sb := strings.builder_make(alloc)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			switch s[i + 1] {
			case 't':
				strings.write_byte(&sb, '\t')
				i += 1
				continue
			case 'n':
				strings.write_byte(&sb, '\n')
				i += 1
				continue
			}
		}
		strings.write_byte(&sb, s[i])
	}
	return strings.to_string(sb)
}

@(private = "file")
split_template_segments :: proc(src: string, alloc: mem.Allocator) -> (segs: []Tmpl_Segment, err_msg: string, ok: bool) {
	out := make([dynamic]Tmpl_Segment, 0, 16, alloc)
	i := 0
	text_start := 0

	for i < len(src) {
		if i + 1 < len(src) && src[i] == '{' && src[i + 1] == '{' {
			if i > text_start {
				append(&out, Tmpl_Segment{
					kind = .Text,
					text = unescape_format_text(src[text_start:i], alloc),
				})
			}
			j := i + 2
			trim_left := false
			if j + 1 < len(src) && src[j] == '-' && is_ascii_space(src[j + 1]) {
				trim_left = true
				j += 1
			}
			body_start := j
			found_end := false
			in_dq := false
			in_bq := false
			in_comment := false

			for j < len(src) {
				if in_comment {
					if j + 1 < len(src) && src[j] == '*' && src[j + 1] == '/' {
						in_comment = false
						j += 2
						continue
					}
					j += 1
					continue
				}
				if in_dq {
					if src[j] == '\\' && j + 1 < len(src) {
						j += 2
						continue
					}
					if src[j] == '"' {
						in_dq = false
					}
					j += 1
					continue
				}
				if in_bq {
					if src[j] == '`' {
						in_bq = false
					}
					j += 1
					continue
				}
				if j + 1 < len(src) && src[j] == '/' && src[j + 1] == '*' {
					in_comment = true
					j += 2
					continue
				}
				if src[j] == '"' {
					in_dq = true
					j += 1
					continue
				}
				if src[j] == '`' {
					in_bq = true
					j += 1
					continue
				}
				if j + 1 < len(src) && src[j] == '}' && src[j + 1] == '}' {
					found_end = true
					break
				}
				j += 1
			}

			if !found_end {
				return nil, "unclosed template action '{{' (missing '}}')", false
			}

			body_end := j
			trim_right := false
			if body_end - body_start >= 2 && src[body_end - 1] == '-' && is_ascii_space(src[body_end - 2]) {
				trim_right = true
				body_end -= 1
			}

			body := strings.trim_space(src[body_start:body_end])
			is_comment := strings.has_prefix(body, "/*") && strings.has_suffix(body, "*/") && len(body) >= 4
			append(&out, Tmpl_Segment{
				kind       = .Comment if is_comment else .Action,
				text       = body,
				trim_left  = trim_left,
				trim_right = trim_right,
			})

			i = j + 2
			text_start = i
			continue
		}
		i += 1
	}

	if text_start < len(src) {
		append(&out, Tmpl_Segment{
			kind = .Text,
			text = unescape_format_text(src[text_start:], alloc),
		})
	}

	for idx := 0; idx < len(out); idx += 1 {
		if out[idx].kind == .Text {
			continue
		}
		if out[idx].trim_left && idx > 0 && out[idx - 1].kind == .Text {
			out[idx - 1].text = strings.trim_right_space(out[idx - 1].text)
		}
		if out[idx].trim_right && idx + 1 < len(out) && out[idx + 1].kind == .Text {
			out[idx + 1].text = strings.trim_left_space(out[idx + 1].text)
		}
	}

	return out[:], "", true
}

@(private = "file")
Act_Tok_Kind :: enum {
	EOF,
	Pipe,
	LParen,
	RParen,
	Assign,
	Comma,
	Dot,
	Field,
	Root,
	Var,
	Ident,
	String,
	Int,
	Float,
	Bool,
	Nil,
}

@(private = "file")
Act_Token :: struct {
	kind:      Act_Tok_Kind,
	text:      string,
	fields:    []string,
	int_val:   i64,
	float_val: f64,
	bool_val:  bool,
	had_space: bool,
}

@(private = "file")
tokenize_action :: proc(src: string, alloc: mem.Allocator) -> (toks: []Act_Token, err_msg: string, ok: bool) {
	out := make([dynamic]Act_Token, 0, 8, alloc)
	i := 0
	for i < len(src) {
		had_space := false
		for i < len(src) && is_ascii_space(src[i]) {
			had_space = true
			i += 1
		}
		if i >= len(src) {
			break
		}
		c := src[i]
		switch c {
		case '|':
			append(&out, Act_Token{kind = .Pipe, text = "|", had_space = had_space})
			i += 1
		case '(':
			append(&out, Act_Token{kind = .LParen, text = "(", had_space = had_space})
			i += 1
		case ')':
			append(&out, Act_Token{kind = .RParen, text = ")", had_space = had_space})
			i += 1
		case ',':
			append(&out, Act_Token{kind = .Comma, text = ",", had_space = had_space})
			i += 1
		case ':':
			if i + 1 < len(src) && src[i + 1] == '=' {
				append(&out, Act_Token{kind = .Assign, text = ":=", had_space = had_space})
				i += 2
			} else {
				return nil, fmt.aprintf("unexpected character ':' in template action", allocator = alloc), false
			}
		case '"':
			i += 1
			sb := strings.builder_make(alloc)
			closed := false
			for i < len(src) {
				if src[i] == '\\' && i + 1 < len(src) {
					i += 1
					switch src[i] {
					case 'n':
						strings.write_byte(&sb, '\n')
					case 't':
						strings.write_byte(&sb, '\t')
					case 'r':
						strings.write_byte(&sb, '\r')
					case '"':
						strings.write_byte(&sb, '"')
					case '\\':
						strings.write_byte(&sb, '\\')
					case:
						strings.write_byte(&sb, src[i])
					}
					i += 1
					continue
				}
				if src[i] == '"' {
					i += 1
					closed = true
					break
				}
				strings.write_byte(&sb, src[i])
				i += 1
			}
			if !closed {
				return nil, "unterminated string literal in template", false
			}
			append(&out, Act_Token{kind = .String, text = strings.to_string(sb), had_space = had_space})
		case '`':
			i += 1
			start := i
			for i < len(src) && src[i] != '`' {
				i += 1
			}
			if i >= len(src) {
				return nil, "unterminated raw string literal in template", false
			}
			append(&out, Act_Token{kind = .String, text = strings.clone(src[start:i], alloc), had_space = had_space})
			i += 1
		case '.':
			if i + 1 < len(src) && is_ident_start(src[i + 1]) {
				fields := make([dynamic]string, 0, 4, alloc)
				for i < len(src) && src[i] == '.' {
					i += 1
					fstart := i
					if i >= len(src) || !is_ident_start(src[i]) {
						return nil, "invalid field name after '.' in template", false
					}
					for i < len(src) && is_ident_char(src[i]) {
						i += 1
					}
					append(&fields, strings.clone(src[fstart:i], alloc))
				}
				append(&out, Act_Token{kind = .Field, fields = fields[:], had_space = had_space})
			} else if i + 1 < len(src) && (src[i + 1] >= '0' && src[i + 1] <= '9') {
				return nil, "invalid numeric literal starting with '.' in template", false
			} else {
				append(&out, Act_Token{kind = .Dot, text = ".", had_space = had_space})
				i += 1
			}
		case '$':
			i += 1
			if i >= len(src) || !is_ident_start(src[i]) {
				fields := make([dynamic]string, 0, 2, alloc)
				for i < len(src) && src[i] == '.' {
					i += 1
					fstart := i
					if i >= len(src) || !is_ident_start(src[i]) {
						return nil, "invalid field name after '$' in template", false
					}
					for i < len(src) && is_ident_char(src[i]) {
						i += 1
					}
					append(&fields, strings.clone(src[fstart:i], alloc))
				}
				append(&out, Act_Token{kind = .Root, text = "$", fields = fields[:], had_space = had_space})
			} else {
				vstart := i
				for i < len(src) && is_ident_char(src[i]) {
					i += 1
				}
				vname := strings.clone(src[vstart:i], alloc)
				fields := make([dynamic]string, 0, 2, alloc)
				for i < len(src) && src[i] == '.' {
					i += 1
					fstart := i
					if i >= len(src) || !is_ident_start(src[i]) {
						return nil, "invalid field name after '$' variable in template", false
					}
					for i < len(src) && is_ident_char(src[i]) {
						i += 1
					}
					append(&fields, strings.clone(src[fstart:i], alloc))
				}
				append(&out, Act_Token{kind = .Var, text = vname, fields = fields[:], had_space = had_space})
			}
		case:
			if (c >= '0' && c <= '9') || (c == '-' && i + 1 < len(src) && src[i + 1] >= '0' && src[i + 1] <= '9') {
				nstart := i
				if c == '-' do i += 1
				is_float := false
				for i < len(src) && src[i] >= '0' && src[i] <= '9' {
					i += 1
				}
				if i + 1 < len(src) && src[i] == '.' && src[i + 1] >= '0' && src[i + 1] <= '9' {
					is_float = true
					i += 1
					for i < len(src) && src[i] >= '0' && src[i] <= '9' {
						i += 1
					}
				}
				num_s := src[nstart:i]
				if is_float {
					fv, fok := strconv.parse_f64(num_s)
					if !fok {
						return nil, fmt.aprintf("invalid float literal '%s' in template", num_s, allocator = alloc), false
					}
					append(&out, Act_Token{kind = .Float, text = num_s, float_val = fv, had_space = had_space})
				} else {
					iv, iok := strconv.parse_i64(num_s)
					if !iok {
						return nil, fmt.aprintf("invalid integer literal '%s' in template", num_s, allocator = alloc), false
					}
					append(&out, Act_Token{kind = .Int, text = num_s, int_val = iv, had_space = had_space})
				}
			} else if is_ident_start(c) {
				istart := i
				for i < len(src) && is_ident_char(src[i]) {
					i += 1
				}
				word := src[istart:i]
				if word == "true" {
					append(&out, Act_Token{kind = .Bool, text = word, bool_val = true, had_space = had_space})
				} else if word == "false" {
					append(&out, Act_Token{kind = .Bool, text = word, bool_val = false, had_space = had_space})
				} else if word == "nil" {
					append(&out, Act_Token{kind = .Nil, text = word, had_space = had_space})
				} else {
					append(&out, Act_Token{kind = .Ident, text = strings.clone(word, alloc), had_space = had_space})
				}
			} else {
				return nil, fmt.aprintf("unexpected character '%c' in template", c, allocator = alloc), false
			}
		}
	}
	append(&out, Act_Token{kind = .EOF})
	return out[:], "", true
}

@(private = "file")
Act_Parser :: struct {
	toks:  []Act_Token,
	pos:   int,
	alloc: mem.Allocator,
}

@(private = "file")
act_peek :: proc(p: ^Act_Parser) -> Act_Token {
	if p.pos >= len(p.toks) {
		return Act_Token{kind = .EOF}
	}
	return p.toks[p.pos]
}

@(private = "file")
act_parse_pipeline :: proc(p: ^Act_Parser, allow_decl: bool) -> (pipe: ^Tmpl_Pipeline, err_msg: string, ok: bool) {
	decl_vars := make([dynamic]string, 0, 2, p.alloc)

	if allow_decl && p.pos < len(p.toks) && p.toks[p.pos].kind == .Var && len(p.toks[p.pos].fields) == 0 {
		if p.pos + 1 < len(p.toks) && p.toks[p.pos + 1].kind == .Assign {
			append(&decl_vars, p.toks[p.pos].text)
			p.pos += 2
		} else if p.pos + 3 < len(p.toks) &&
			p.toks[p.pos + 1].kind == .Comma &&
			p.toks[p.pos + 2].kind == .Var &&
			len(p.toks[p.pos + 2].fields) == 0 &&
			p.toks[p.pos + 3].kind == .Assign {
			append(&decl_vars, p.toks[p.pos].text)
			append(&decl_vars, p.toks[p.pos + 2].text)
			p.pos += 4
		}
	}

	cmds := make([dynamic]Tmpl_Command, 0, 2, p.alloc)
	for {
		cmd, cerr, cok := act_parse_command(p)
		if !cok {
			return nil, cerr, false
		}
		append(&cmds, cmd)
		if act_peek(p).kind == .Pipe {
			p.pos += 1
			if act_peek(p).kind == .EOF || act_peek(p).kind == .RParen {
				return nil, "unexpected end of pipeline after '|'", false
			}
			continue
		}
		break
	}

	res := new(Tmpl_Pipeline, p.alloc)
	res.decl_vars = decl_vars[:]
	res.cmds = cmds[:]
	return res, "", true
}

@(private = "file")
act_parse_command :: proc(p: ^Act_Parser) -> (cmd: Tmpl_Command, err_msg: string, ok: bool) {
	args := make([dynamic]Tmpl_Expr, 0, 4, p.alloc)
	for {
		t := act_peek(p)
		if t.kind == .EOF || t.kind == .Pipe || t.kind == .RParen {
			break
		}
		expr, eerr, eok := act_parse_primary(p)
		if !eok {
			return {}, eerr, false
		}
		append(&args, expr)
	}
	if len(args) == 0 {
		return {}, "empty command in template pipeline", false
	}
	is_method_call := (args[0].kind == .Field || args[0].kind == .Root || args[0].kind == .Var) &&
		len(args[0].fields) > 0 && args[0].fields[len(args[0].fields) - 1] == "Label"
	if len(args) > 1 && args[0].kind != .Ident && !is_method_call {
		return {}, "unexpected extra argument after non-function expression in template", false
	}
	return Tmpl_Command{args = args[:]}, "", true
}

@(private = "file")
act_parse_primary :: proc(p: ^Act_Parser) -> (expr: Tmpl_Expr, err_msg: string, ok: bool) {
	t := act_peek(p)
	p.pos += 1
	switch t.kind {
	case .Dot:
		return Tmpl_Expr{kind = .Dot}, "", true
	case .Field:
		return Tmpl_Expr{kind = .Field, fields = t.fields}, "", true
	case .Root:
		return Tmpl_Expr{kind = .Root, fields = t.fields}, "", true
	case .Var:
		return Tmpl_Expr{kind = .Var, text = t.text, fields = t.fields}, "", true
	case .Ident:
		return Tmpl_Expr{kind = .Ident, text = t.text}, "", true
	case .String:
		return Tmpl_Expr{kind = .String, text = t.text}, "", true
	case .Int:
		return Tmpl_Expr{kind = .Int, int_val = t.int_val}, "", true
	case .Float:
		return Tmpl_Expr{kind = .Float, float_val = t.float_val}, "", true
	case .Bool:
		return Tmpl_Expr{kind = .Bool, bool_val = t.bool_val}, "", true
	case .Nil:
		return Tmpl_Expr{kind = .Nil}, "", true
	case .LParen:
		sub, serr, sok := act_parse_pipeline(p, false)
		if !sok {
			return {}, serr, false
		}
		if act_peek(p).kind != .RParen {
			return {}, "unclosed '(' in template expression", false
		}
		p.pos += 1
		fields: []string
		if act_peek(p).kind == .Field && !act_peek(p).had_space {
			fields = act_peek(p).fields
			p.pos += 1
		}
		return Tmpl_Expr{kind = .Paren, pipeline = sub, fields = fields}, "", true
	case .EOF, .Pipe, .RParen, .Assign, .Comma:
		return {}, fmt.aprintf("unexpected token '%s' in template", t.text, allocator = p.alloc), false
	}
	return {}, "unexpected token in template", false
}

@(private = "file")
Block_Stop :: enum {
	EOF,
	Else,
	End,
}

@(private = "file")
parse_node_list :: proc(
	segs: []Tmpl_Segment,
	idx: ^int,
	in_block: bool,
	alloc: mem.Allocator,
) -> (
	nodes: []Tmpl_Node,
	stop: Block_Stop,
	else_if_toks: []Act_Token,
	err_msg: string,
	ok: bool,
) {
	out := make([dynamic]Tmpl_Node, 0, 8, alloc)

	for idx^ < len(segs) {
		seg := segs[idx^]
		idx^ += 1

		switch seg.kind {
		case .Comment:
			continue
		case .Text:
			if len(seg.text) > 0 {
				append(&out, Tmpl_Node{kind = .Text, text = seg.text})
			}
		case .Action:
			if len(seg.text) == 0 {
				return nil, .EOF, nil, "empty template action '{{}}'", false
			}
			toks, terr, tok_ok := tokenize_action(seg.text, alloc)
			if !tok_ok {
				return nil, .EOF, nil, terr, false
			}
			if len(toks) == 0 || toks[0].kind == .EOF {
				return nil, .EOF, nil, "empty template action '{{}}'", false
			}

			if toks[0].kind == .Ident {
				kw := toks[0].text
				switch kw {
				case "end":
					if len(toks) > 2 {
						return nil, .EOF, nil, "unexpected tokens after 'end'", false
					}
					if !in_block {
						return nil, .EOF, nil, "unexpected {{end}} without matching block", false
					}
					return out[:], .End, nil, "", true
				case "else":
					if !in_block {
						return nil, .EOF, nil, "unexpected {{else}} without matching block", false
					}
					if len(toks) > 2 && toks[1].kind == .Ident && toks[1].text == "if" {
						return out[:], .Else, toks[2:], "", true
					}
					if len(toks) > 2 {
						return nil, .EOF, nil, "unexpected tokens after 'else'", false
					}
					return out[:], .Else, nil, "", true
				case "if":
					node, nerr, nok := parse_if_node(segs, idx, toks[1:], alloc)
					if !nok {
						return nil, .EOF, nil, nerr, false
					}
					append(&out, node)
					continue
				case "range":
					ap := Act_Parser{toks = toks[1:], pos = 0, alloc = alloc}
					pipe, perr, pok := act_parse_pipeline(&ap, true)
					if !pok {
						return nil, .EOF, nil, perr, false
					}
					if act_peek(&ap).kind != .EOF {
						return nil, .EOF, nil, "unexpected trailing token in {{range}} action", false
					}
					body, bstop, eif, berr, bok := parse_node_list(segs, idx, true, alloc)
					if !bok {
						return nil, .EOF, nil, berr, false
					}
					if bstop == .EOF {
						return nil, .EOF, nil, "unclosed {{range}} block (missing {{end}})", false
					}
					ebody: []Tmpl_Node
					if bstop == .Else {
						if len(eif) > 0 {
							return nil, .EOF, nil, "{{else if}} is not valid inside {{range}}", false
						}
						eb, estop, _, eerr, eok := parse_node_list(segs, idx, true, alloc)
						if !eok {
							return nil, .EOF, nil, eerr, false
						}
						if estop != .End {
							return nil, .EOF, nil, "unclosed {{range}} ... {{else}} block (missing {{end}})", false
						}
						ebody = eb
					}
					append(&out, Tmpl_Node{
						kind      = .Range,
						pipeline  = pipe,
						then_body = body,
						else_body = ebody,
					})
					continue
				case "with":
					ap := Act_Parser{toks = toks[1:], pos = 0, alloc = alloc}
					pipe, perr, pok := act_parse_pipeline(&ap, false)
					if !pok {
						return nil, .EOF, nil, perr, false
					}
					if act_peek(&ap).kind != .EOF {
						return nil, .EOF, nil, "unexpected trailing token in {{with}} action", false
					}
					body, bstop, eif, berr, bok := parse_node_list(segs, idx, true, alloc)
					if !bok {
						return nil, .EOF, nil, berr, false
					}
					if bstop == .EOF {
						return nil, .EOF, nil, "unclosed {{with}} block (missing {{end}})", false
					}
					ebody: []Tmpl_Node
					if bstop == .Else {
						if len(eif) > 0 {
							return nil, .EOF, nil, "{{else if}} is not valid inside {{with}}", false
						}
						eb, estop, _, eerr, eok := parse_node_list(segs, idx, true, alloc)
						if !eok {
							return nil, .EOF, nil, eerr, false
						}
						if estop != .End {
							return nil, .EOF, nil, "unclosed {{with}} ... {{else}} block (missing {{end}})", false
						}
						ebody = eb
					}
					append(&out, Tmpl_Node{
						kind      = .With,
						pipeline  = pipe,
						then_body = body,
						else_body = ebody,
					})
					continue
				}
			}

			ap := Act_Parser{toks = toks, pos = 0, alloc = alloc}
			pipe, perr, pok := act_parse_pipeline(&ap, false)
			if !pok {
				return nil, .EOF, nil, perr, false
			}
			if act_peek(&ap).kind != .EOF {
				return nil, .EOF, nil, "unexpected trailing token in template action", false
			}
			append(&out, Tmpl_Node{kind = .Action, pipeline = pipe})
		}
	}

	return out[:], .EOF, nil, "", true
}

@(private = "file")
parse_if_node :: proc(
	segs: []Tmpl_Segment,
	idx: ^int,
	cond_toks: []Act_Token,
	alloc: mem.Allocator,
) -> (node: Tmpl_Node, err_msg: string, ok: bool) {
	ap := Act_Parser{toks = cond_toks, pos = 0, alloc = alloc}
	pipe, perr, pok := act_parse_pipeline(&ap, false)
	if !pok {
		return {}, perr, false
	}
	if act_peek(&ap).kind != .EOF {
		return {}, "unexpected trailing token in {{if}} condition", false
	}

	then_body, stop, eif_toks, berr, bok := parse_node_list(segs, idx, true, alloc)
	if !bok {
		return {}, berr, false
	}
	if stop == .EOF {
		return {}, "unclosed {{if}} block (missing {{end}})", false
	}

	else_body: []Tmpl_Node
	if stop == .Else {
		if len(eif_toks) > 0 {
			nested, nerr, nok := parse_if_node(segs, idx, eif_toks, alloc)
			if !nok {
				return {}, nerr, false
			}
			eb := make([]Tmpl_Node, 1, alloc)
			eb[0] = nested
			else_body = eb
		} else {
			eb, estop, _, eerr, eok := parse_node_list(segs, idx, true, alloc)
			if !eok {
				return {}, eerr, false
			}
			if estop != .End {
				return {}, "unclosed {{if}} ... {{else}} block (missing {{end}})", false
			}
			else_body = eb
		}
	}

	return Tmpl_Node{
		kind      = .If,
		pipeline  = pipe,
		then_body = then_body,
		else_body = else_body,
	}, "", true
}

// Parses a Docker/Go --format string (supporting "json", "table <tpl>", and arbitrary Go templates).
template_parse :: proc(raw_format: string, allocator := context.allocator) -> (tmpl: Template, err_msg: string, ok: bool) {
	trimmed := strings.trim_space(raw_format)
	if trimmed == "json" {
		tmpl.mode = .Raw_JSON
		return tmpl, "", true
	}

	src := raw_format
	mode := Template_Mode.Normal

	if strings.has_prefix(src, "table ") || strings.has_prefix(src, "table\t") || strings.has_prefix(src, "table\\t") {
		mode = .Table
		rest := src[len("table"):]
		for len(rest) > 0 {
			if rest[0] == ' ' || rest[0] == '\t' {
				rest = rest[1:]
			} else if strings.has_prefix(rest, "\\t") {
				rest = rest[2:]
			} else {
				break
			}
		}
		if len(rest) == 0 {
			return {}, strings.clone("empty template after 'table' prefix", allocator), false
		}
		src = rest
	}

	mem.dynamic_arena_init(&tmpl.arena, allocator)
	a := mem.dynamic_arena_allocator(&tmpl.arena)

	segs, serr, sok := split_template_segments(src, a)
	if !sok {
		msg := strings.clone(serr, allocator)
		mem.dynamic_arena_destroy(&tmpl.arena)
		return {}, msg, false
	}

	idx := 0
	nodes, stop, _, perr, pok := parse_node_list(segs, &idx, false, a)
	if !pok {
		msg := strings.clone(perr, allocator)
		mem.dynamic_arena_destroy(&tmpl.arena)
		return {}, msg, false
	}
	if stop != .EOF {
		mem.dynamic_arena_destroy(&tmpl.arena)
		return {}, strings.clone("unexpected block terminator in template", allocator), false
	}

	tmpl.mode = mode
	tmpl.root = nodes
	return tmpl, "", true
}

// =============================================================================
// Static Template AST Validation (catches bad functions & invalid fields even on 0 rows)
// =============================================================================

@(private = "file")
is_builtin_template_func :: proc(name: string) -> bool {
	switch name {
	case "json", "join", "lower", "upper", "title", "split", "println", "print", "printf",
	     "index", "len", "not", "and", "or", "eq", "ne", "lt", "le", "gt", "ge", "truncate":
		return true
	}
	return false
}

@(private = "file")
validate_pipeline :: proc(
	pipe: ^Tmpl_Pipeline,
	known_fields: map[string]string,
	check_dot_fields: bool,
	alloc: mem.Allocator,
) -> (err_msg: string, ok: bool) {
	if pipe == nil do return "", true
	for cmd, ci in pipe.cmds {
		if len(cmd.args) == 0 {
			return strings.clone("empty command in template pipeline", alloc), false
		}
		is_method_call := (cmd.args[0].kind == .Field || cmd.args[0].kind == .Root || cmd.args[0].kind == .Var) &&
			len(cmd.args[0].fields) > 0 && cmd.args[0].fields[len(cmd.args[0].fields) - 1] == "Label"
		if ci > 0 && cmd.args[0].kind != .Ident && !is_method_call {
			return strings.clone("cannot pipe value into non-function expression", alloc), false
		}
		for arg, ai in cmd.args {
			#partial switch arg.kind {
			case .Ident:
				if ai == 0 {
					if !is_builtin_template_func(arg.text) {
						return fmt.aprintf("unknown template function '%s'", arg.text, allocator = alloc), false
					}
				} else {
					if !is_builtin_template_func(arg.text) {
						return fmt.aprintf("unknown template function or identifier '%s'", arg.text, allocator = alloc), false
					}
				}
			case .Field:
				if check_dot_fields && known_fields != nil && len(arg.fields) > 0 {
					if ai == 0 && arg.fields[0] == "Label" && (len(cmd.args) == 2 || ci > 0) {
						continue
					}
					if _, exists := known_fields[arg.fields[0]]; !exists {
						return fmt.aprintf("unknown field '.%s'", arg.fields[0], allocator = alloc), false
					}
				}
			case .Paren:
				if err, pok := validate_pipeline(arg.pipeline, known_fields, check_dot_fields, alloc); !pok {
					return err, false
				}
			}
		}
	}
	return "", true
}

@(private = "file")
validate_nodes :: proc(
	nodes: []Tmpl_Node,
	known_fields: map[string]string,
	check_dot_fields: bool,
	alloc: mem.Allocator,
) -> (err_msg: string, ok: bool) {
	for n in nodes {
		switch n.kind {
		case .Text:
			continue
		case .Action:
			if err, pok := validate_pipeline(n.pipeline, known_fields, check_dot_fields, alloc); !pok {
				return err, false
			}
		case .If:
			if err, pok := validate_pipeline(n.pipeline, known_fields, check_dot_fields, alloc); !pok {
				return err, false
			}
			if err, tok := validate_nodes(n.then_body, known_fields, check_dot_fields, alloc); !tok {
				return err, false
			}
			if err, eok := validate_nodes(n.else_body, known_fields, check_dot_fields, alloc); !eok {
				return err, false
			}
		case .Range, .With:
			if err, pok := validate_pipeline(n.pipeline, known_fields, check_dot_fields, alloc); !pok {
				return err, false
			}
			if err, tok := validate_nodes(n.then_body, known_fields, false, alloc); !tok {
				return err, false
			}
			if err, eok := validate_nodes(n.else_body, known_fields, check_dot_fields, alloc); !eok {
				return err, false
			}
		}
	}
	return "", true
}

template_validate :: proc(
	tmpl: ^Template,
	known_fields: map[string]string = nil,
	strict_fields := false,
	allocator := context.allocator,
) -> (err_msg: string, ok: bool) {
	if tmpl.mode == .Raw_JSON {
		return "", true
	}
	return validate_nodes(tmpl.root, known_fields, strict_fields, allocator)
}

// =============================================================================
// Template Evaluation Engine
// =============================================================================

@(private = "file")
Tmpl_Eval_Ctx :: struct {
	root:           json.Value,
	vars:           map[string]json.Value,
	alloc:          mem.Allocator,
	header_mode:    bool,
	headers:        map[string]string,
	strict_headers: bool,
	labels_map:     map[string]string,
}

@(private = "file")
tmpl_is_truthy :: proc(val: json.Value) -> bool {
	switch v in val {
	case json.Null:
		return false
	case json.Boolean:
		return v
	case json.Integer:
		return v != 0
	case json.Float:
		return v != 0
	case json.String:
		return len(v) > 0
	case json.Array:
		return len(v) > 0
	case json.Object:
		return len(v) > 0
	}
	return false
}

@(private = "file")
tmpl_write_value :: proc(sb: ^strings.Builder, val: json.Value, alloc: mem.Allocator) {
	switch v in val {
	case json.Null:
		// Empty output for null (use {{json .Field}} for explicit "null").
	case json.Boolean:
		strings.write_string(sb, "true" if v else "false")
	case json.Integer:
		fmt.sbprintf(sb, "%d", v)
	case json.Float:
		fmt.sbprintf(sb, "%g", v)
	case json.String:
		strings.write_string(sb, v)
	case json.Array:
		strings.write_byte(sb, '[')
		for elem, i in v {
			if i > 0 do strings.write_byte(sb, ' ')
			tmpl_write_value(sb, elem, alloc)
		}
		strings.write_byte(sb, ']')
	case json.Object:
		keys := make([]string, len(v), alloc)
		idx := 0
		for k in v {
			keys[idx] = k
			idx += 1
		}
		slice.sort(keys)
		strings.write_string(sb, "map[")
		for k, i in keys {
			if i > 0 do strings.write_byte(sb, ' ')
			strings.write_string(sb, k)
			strings.write_byte(sb, ':')
			tmpl_write_value(sb, v[k], alloc)
		}
		strings.write_byte(sb, ']')
	}
}

@(private = "file")
tmpl_value_to_string :: proc(val: json.Value, alloc: mem.Allocator) -> string {
	if s, is_s := val.(json.String); is_s {
		return s
	}
	sb := strings.builder_make(alloc)
	tmpl_write_value(&sb, val, alloc)
	return strings.to_string(sb)
}

@(private = "file")
tmpl_title_case :: proc(s: string, alloc: mem.Allocator) -> string {
	sb := strings.builder_make(alloc)
	prev_sep := true
	for r in s {
		if prev_sep && unicode.is_letter(r) {
			strings.write_rune(&sb, unicode.to_upper(r))
			prev_sep = false
		} else {
			strings.write_rune(&sb, r)
			is_word := unicode.is_letter(r) || unicode.is_digit(r) || r == '_'
			prev_sep = !is_word
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
tmpl_eval_field_chain :: proc(
	ctx: ^Tmpl_Eval_Ctx,
	base: json.Value,
	fields: []string,
) -> (val: json.Value, err_msg: string, ok: bool) {
	if ctx.header_mode {
		if len(fields) == 1 && ctx.headers != nil {
			if h, found := ctx.headers[fields[0]]; found {
				return json.String(h), "", true
			}
		}
		if ctx.strict_headers {
			joined := strings.join(fields, ".", ctx.alloc)
			return nil, fmt.aprintf("unknown field '.%s'", joined, allocator = ctx.alloc), false
		}
		joined := strings.join(fields, ".", ctx.alloc)
		return json.String(strings.to_upper(joined, ctx.alloc)), "", true
	}

	cur := base
	for f in fields {
		obj, is_obj := cur.(json.Object)
		if !is_obj {
			return nil, fmt.aprintf("cannot evaluate field '.%s' on non-object value", f, allocator = ctx.alloc), false
		}
		next, exists := obj[f]
		if !exists {
			return nil, fmt.aprintf("field '.%s' not found", f, allocator = ctx.alloc), false
		}
		cur = next
	}
	return cur, "", true
}

@(private = "file")
tmpl_values_equal :: proc(a, b: json.Value, alloc: mem.Allocator) -> bool {
	switch va in a {
	case json.Null:
		_, ok := b.(json.Null)
		return ok
	case json.Boolean:
		vb, ok := b.(json.Boolean)
		return ok && va == vb
	case json.Integer:
		#partial switch vb in b {
		case json.Integer:
			return va == vb
		case json.Float:
			return f64(va) == vb
		}
		return false
	case json.Float:
		#partial switch vb in b {
		case json.Float:
			return va == vb
		case json.Integer:
			return va == f64(vb)
		}
		return false
	case json.String:
		vb, ok := b.(json.String)
		return ok && va == vb
	case json.Array, json.Object:
		sa := marshal_compact_json(a, alloc)
		sb := marshal_compact_json(b, alloc)
		return sa == sb
	}
	return false
}

@(private = "file")
tmpl_compare_values :: proc(a, b: json.Value, alloc: mem.Allocator) -> (cmp: int, err_msg: string, ok: bool) {
	if sa, a_is_s := a.(json.String); a_is_s {
		if sb, b_is_s := b.(json.String); b_is_s {
			if sa < sb do return -1, "", true
			if sa > sb do return 1, "", true
			return 0, "", true
		}
	}
	to_num :: proc(v: json.Value) -> (f64, bool) {
		#partial switch x in v {
		case json.Integer:
			return f64(x), true
		case json.Float:
			return x, true
		}
		return 0, false
	}
	na, aok := to_num(a)
	nb, bok := to_num(b)
	if aok && bok {
		if na < nb do return -1, "", true
		if na > nb do return 1, "", true
		return 0, "", true
	}
	return 0, strings.clone("incompatible types for comparison", alloc), false
}

@(private = "file")
tmpl_call_func :: proc(
	ctx: ^Tmpl_Eval_Ctx,
	name: string,
	args: []json.Value,
) -> (val: json.Value, err_msg: string, ok: bool) {
	a := ctx.alloc
	switch name {
	case "json":
		if len(args) != 1 {
			return nil, fmt.aprintf("wrong number of args for json: want 1 got %d", len(args), allocator = a), false
		}
		if ctx.header_mode {
			return json.String(strings.to_upper(tmpl_value_to_string(args[0], a), a)), "", true
		}
		return json.String(marshal_compact_json(args[0], a)), "", true

	case "join":
		if len(args) != 2 {
			return nil, fmt.aprintf("wrong number of args for join: want 2 got %d", len(args), allocator = a), false
		}
		if ctx.header_mode {
			return json.String(strings.to_upper(tmpl_value_to_string(args[0], a), a)), "", true
		}
		sep := tmpl_value_to_string(args[1], a)
		if _, is_null := args[0].(json.Null); is_null {
			return json.String(""), "", true
		}
		arr, is_arr := args[0].(json.Array)
		if !is_arr {
			return nil, strings.clone("join expects an array as first argument", a), false
		}
		sb := strings.builder_make(a)
		for elem, i in arr {
			if i > 0 do strings.write_string(&sb, sep)
			tmpl_write_value(&sb, elem, a)
		}
		return json.String(strings.to_string(sb)), "", true

	case "lower":
		if len(args) != 1 {
			return nil, fmt.aprintf("wrong number of args for lower: want 1 got %d", len(args), allocator = a), false
		}
		s := tmpl_value_to_string(args[0], a)
		if ctx.header_mode {
			return json.String(strings.to_upper(s, a)), "", true
		}
		return json.String(strings.to_lower(s, a)), "", true

	case "upper":
		if len(args) != 1 {
			return nil, fmt.aprintf("wrong number of args for upper: want 1 got %d", len(args), allocator = a), false
		}
		s := tmpl_value_to_string(args[0], a)
		return json.String(strings.to_upper(s, a)), "", true

	case "title":
		if len(args) != 1 {
			return nil, fmt.aprintf("wrong number of args for title: want 1 got %d", len(args), allocator = a), false
		}
		s := tmpl_value_to_string(args[0], a)
		if ctx.header_mode {
			return json.String(strings.to_upper(s, a)), "", true
		}
		return json.String(tmpl_title_case(s, a)), "", true

	case "split":
		if len(args) != 2 {
			return nil, fmt.aprintf("wrong number of args for split: want 2 got %d", len(args), allocator = a), false
		}
		s := tmpl_value_to_string(args[0], a)
		if ctx.header_mode {
			arr := make(json.Array, 1, a)
			arr[0] = json.String(strings.to_upper(s, a))
			return arr, "", true
		}
		sep := tmpl_value_to_string(args[1], a)
		parts := strings.split(s, sep, a)
		arr := make(json.Array, len(parts), a)
		for p, i in parts {
			arr[i] = json.String(p)
		}
		return arr, "", true

	case "println":
		sb := strings.builder_make(a)
		for arg, i in args {
			if i > 0 do strings.write_byte(&sb, ' ')
			tmpl_write_value(&sb, arg, a)
		}
		strings.write_byte(&sb, '\n')
		return json.String(strings.to_string(sb)), "", true

	case "print":
		sb := strings.builder_make(a)
		for arg, i in args {
			if i > 0 {
				_, prev_s := args[i - 1].(json.String)
				_, cur_s := arg.(json.String)
				if !prev_s && !cur_s {
					strings.write_byte(&sb, ' ')
				}
			}
			tmpl_write_value(&sb, arg, a)
		}
		return json.String(strings.to_string(sb)), "", true

	case "printf":
		if len(args) < 1 {
			return nil, strings.clone("wrong number of args for printf: want at least 1", a), false
		}
		fmt_s := tmpl_value_to_string(args[0], a)
		if ctx.header_mode {
			if len(args) > 1 {
				return json.String(strings.to_upper(tmpl_value_to_string(args[1], a), a)), "", true
			}
			return json.String(strings.to_upper(fmt_s, a)), "", true
		}
		sb := strings.builder_make(a)
		ai := 1
		for i := 0; i < len(fmt_s); i += 1 {
			if fmt_s[i] == '%' && i + 1 < len(fmt_s) {
				i += 1
				if fmt_s[i] == '%' {
					strings.write_byte(&sb, '%')
					continue
				}
				if ai >= len(args) {
					return nil, strings.clone("printf: not enough arguments for format string", a), false
				}
				arg := args[ai]
				ai += 1
				switch fmt_s[i] {
				case 's', 'v':
					tmpl_write_value(&sb, arg, a)
				case 'q':
					write_json_escaped_string(&sb, tmpl_value_to_string(arg, a))
				case 'd':
					if iv, ok_i := arg.(json.Integer); ok_i {
						fmt.sbprintf(&sb, "%d", iv)
					} else {
						tmpl_write_value(&sb, arg, a)
					}
				case 't':
					strings.write_string(&sb, "true" if tmpl_is_truthy(arg) else "false")
				case:
					tmpl_write_value(&sb, arg, a)
				}
				continue
			}
			strings.write_byte(&sb, fmt_s[i])
		}
		return json.String(strings.to_string(sb)), "", true

	case "index":
		if len(args) < 2 {
			return nil, fmt.aprintf("wrong number of args for index: want at least 2 got %d", len(args), allocator = a), false
		}
		if ctx.header_mode {
			if arr, is_arr := args[0].(json.Array); is_arr && len(arr) > 0 {
				return json.String(strings.to_upper(tmpl_value_to_string(arr[0], a), a)), "", true
			}
			return json.String(strings.to_upper(tmpl_value_to_string(args[0], a), a)), "", true
		}
		cur := args[0]
		for k in args[1:] {
			#partial switch c in cur {
			case json.Array:
				idx, is_int := k.(json.Integer)
				if !is_int {
					return nil, strings.clone("index on array requires integer index", a), false
				}
				if idx < 0 || int(idx) >= len(c) {
					return nil, fmt.aprintf("index out of range: %d (len %d)", idx, len(c), allocator = a), false
				}
				cur = c[int(idx)]
			case json.Object:
				ks, is_str := k.(json.String)
				if !is_str {
					return nil, strings.clone("index on object requires string key", a), false
				}
				if v, exists := c[ks]; exists {
					cur = v
				} else {
					cur = nil
				}
			case:
				return nil, strings.clone("cannot index non-array/non-object value", a), false
			}
		}
		return cur, "", true

	case "len":
		if len(args) != 1 {
			return nil, fmt.aprintf("wrong number of args for len: want 1 got %d", len(args), allocator = a), false
		}
		switch v in args[0] {
		case json.Null:
			return json.Integer(0), "", true
		case json.String:
			return json.Integer(len(v)), "", true
		case json.Array:
			return json.Integer(len(v)), "", true
		case json.Object:
			return json.Integer(len(v)), "", true
		case json.Boolean, json.Integer, json.Float:
			return nil, strings.clone("len of unsupported type", a), false
		}
		return json.Integer(0), "", true

	case "not":
		if len(args) != 1 {
			return nil, fmt.aprintf("wrong number of args for not: want 1 got %d", len(args), allocator = a), false
		}
		return json.Boolean(!tmpl_is_truthy(args[0])), "", true

	case "and":
		if len(args) < 1 {
			return nil, strings.clone("wrong number of args for and: want at least 1", a), false
		}
		last := args[0]
		for arg in args {
			last = arg
			if !tmpl_is_truthy(arg) {
				return arg, "", true
			}
		}
		return last, "", true

	case "or":
		if len(args) < 1 {
			return nil, strings.clone("wrong number of args for or: want at least 1", a), false
		}
		last := args[0]
		for arg in args {
			last = arg
			if tmpl_is_truthy(arg) {
				return arg, "", true
			}
		}
		return last, "", true

	case "eq":
		if len(args) < 2 {
			return nil, strings.clone("wrong number of args for eq: want at least 2", a), false
		}
		for arg in args[1:] {
			if tmpl_values_equal(args[0], arg, a) {
				return json.Boolean(true), "", true
			}
		}
		return json.Boolean(false), "", true

	case "ne":
		if len(args) != 2 {
			return nil, strings.clone("wrong number of args for ne: want 2", a), false
		}
		return json.Boolean(!tmpl_values_equal(args[0], args[1], a)), "", true

	case "lt", "le", "gt", "ge":
		if len(args) != 2 {
			return nil, fmt.aprintf("wrong number of args for %s: want 2", name, allocator = a), false
		}
		cmp, cerr, cok := tmpl_compare_values(args[0], args[1], a)
		if !cok {
			return nil, cerr, false
		}
		switch name {
		case "lt":
			return json.Boolean(cmp < 0), "", true
		case "le":
			return json.Boolean(cmp <= 0), "", true
		case "gt":
			return json.Boolean(cmp > 0), "", true
		case "ge":
			return json.Boolean(cmp >= 0), "", true
		}

	case "truncate":
		if len(args) != 2 {
			return nil, strings.clone("wrong number of args for truncate: want 2", a), false
		}
		s := tmpl_value_to_string(args[0], a)
		if ctx.header_mode {
			return json.String(strings.to_upper(s, a)), "", true
		}
		n, is_int := args[1].(json.Integer)
		if !is_int || n < 0 {
			return nil, strings.clone("truncate expects non-negative integer length", a), false
		}
		if int(n) >= utf8.rune_count_in_string(s) {
			return json.String(s), "", true
		}
		sb := strings.builder_make(a)
		count := 0
		for r in s {
			if count >= int(n) do break
			strings.write_rune(&sb, r)
			count += 1
		}
		return json.String(strings.to_string(sb)), "", true
	}

	return nil, fmt.aprintf("unknown template function '%s'", name, allocator = a), false
}

@(private = "file")
tmpl_eval_expr :: proc(
	ctx: ^Tmpl_Eval_Ctx,
	expr: Tmpl_Expr,
	dot: json.Value,
) -> (val: json.Value, err_msg: string, ok: bool) {
	switch expr.kind {
	case .Dot:
		return dot, "", true
	case .Root:
		if len(expr.fields) == 0 {
			return ctx.root, "", true
		}
		return tmpl_eval_field_chain(ctx, ctx.root, expr.fields)
	case .Field:
		return tmpl_eval_field_chain(ctx, dot, expr.fields)
	case .Var:
		v, exists := ctx.vars[expr.text]
		if !exists {
			return nil, fmt.aprintf("undefined template variable '$%s'", expr.text, allocator = ctx.alloc), false
		}
		if len(expr.fields) == 0 {
			return v, "", true
		}
		return tmpl_eval_field_chain(ctx, v, expr.fields)
	case .Ident:
		return tmpl_call_func(ctx, expr.text, nil)
	case .String:
		return json.String(expr.text), "", true
	case .Int:
		return json.Integer(expr.int_val), "", true
	case .Float:
		return json.Float(expr.float_val), "", true
	case .Bool:
		return json.Boolean(expr.bool_val), "", true
	case .Nil:
		return nil, "", true
	case .Paren:
		v, perr, pok := tmpl_eval_pipeline(ctx, expr.pipeline, dot)
		if !pok {
			return nil, perr, false
		}
		if len(expr.fields) == 0 {
			return v, "", true
		}
		return tmpl_eval_field_chain(ctx, v, expr.fields)
	}
	return nil, "invalid template expression", false
}

@(private = "file")
tmpl_eval_label_method :: proc(
	ctx: ^Tmpl_Eval_Ctx,
	target_expr: Tmpl_Expr,
	args: []json.Value,
	dot: json.Value,
) -> (val: json.Value, err_msg: string, ok: bool) {
	a := ctx.alloc
	if len(args) != 1 {
		return nil, fmt.aprintf("wrong number of args for Label: want 1 got %d", len(args), allocator = a), false
	}
	key := tmpl_value_to_string(args[0], a)
	if ctx.header_mode {
		if len(key) == 0 {
			return json.String("LABEL"), "", true
		}
		return json.String(strings.to_upper(key, a)), "", true
	}

	// Direct root `.Label "k"` uses the side-channel labels_map when provided (avoids comma ambiguity and keeps {{json .}} clean).
	if target_expr.kind == .Field && len(target_expr.fields) == 1 && ctx.labels_map != nil {
		if v, exists := ctx.labels_map[key]; exists {
			return json.String(v), "", true
		}
		return json.String(""), "", true
	}

	// Fallback: resolve receiver object and look up in its `Labels` object or comma-separated `Labels` string.
	recv: json.Value = dot
	if target_expr.kind == .Root {
		recv = ctx.root
	} else if target_expr.kind == .Var {
		v, exists := ctx.vars[target_expr.text]
		if !exists {
			return nil, fmt.aprintf("undefined template variable '$%s'", target_expr.text, allocator = a), false
		}
		recv = v
	}
	if len(target_expr.fields) > 1 {
		sub, serr, sok := tmpl_eval_field_chain(ctx, recv, target_expr.fields[:len(target_expr.fields) - 1])
		if !sok {
			return nil, serr, false
		}
		recv = sub
	}
	if obj, is_obj := recv.(json.Object); is_obj {
		if lval, has_l := obj["Labels"]; has_l {
			if lobj, is_lobj := lval.(json.Object); is_lobj {
				if v, exists := lobj[key]; exists {
					return json.String(tmpl_value_to_string(v, a)), "", true
				}
				return json.String(""), "", true
			}
			if lstr, is_lstr := lval.(json.String); is_lstr && len(lstr) > 0 {
				for part in strings.split(lstr, ",", a) {
					if eq := strings.index_byte(part, '='); eq >= 0 && part[:eq] == key {
						return json.String(part[eq + 1:]), "", true
					}
				}
			}
		}
	}
	return json.String(""), "", true
}

@(private = "file")
tmpl_eval_pipeline :: proc(
	ctx: ^Tmpl_Eval_Ctx,
	pipe: ^Tmpl_Pipeline,
	dot: json.Value,
) -> (val: json.Value, err_msg: string, ok: bool) {
	if pipe == nil || len(pipe.cmds) == 0 {
		return nil, "", true
	}
	cur: json.Value
	has_pipe_val := false

	for cmd in pipe.cmds {
		if len(cmd.args) == 0 {
			return nil, "empty command in pipeline", false
		}
		if cmd.args[0].kind == .Ident {
			fname := cmd.args[0].text
			extra := 1 if has_pipe_val else 0
			eval_args := make([]json.Value, len(cmd.args) - 1 + extra, ctx.alloc)
			for i := 1; i < len(cmd.args); i += 1 {
				av, aerr, aok := tmpl_eval_expr(ctx, cmd.args[i], dot)
				if !aok {
					return nil, aerr, false
				}
				eval_args[i - 1] = av
			}
			if has_pipe_val {
				eval_args[len(eval_args) - 1] = cur
			}
			res, ferr, fok := tmpl_call_func(ctx, fname, eval_args)
			if !fok {
				return nil, ferr, false
			}
			cur = res
			has_pipe_val = true
		} else if (cmd.args[0].kind == .Field || cmd.args[0].kind == .Root || cmd.args[0].kind == .Var) &&
			len(cmd.args[0].fields) > 0 && cmd.args[0].fields[len(cmd.args[0].fields) - 1] == "Label" &&
			(len(cmd.args) > 1 || has_pipe_val) {
			extra := 1 if has_pipe_val else 0
			eval_args := make([]json.Value, len(cmd.args) - 1 + extra, ctx.alloc)
			for i := 1; i < len(cmd.args); i += 1 {
				av, aerr, aok := tmpl_eval_expr(ctx, cmd.args[i], dot)
				if !aok {
					return nil, aerr, false
				}
				eval_args[i - 1] = av
			}
			if has_pipe_val {
				eval_args[len(eval_args) - 1] = cur
			}
			res, ferr, fok := tmpl_eval_label_method(ctx, cmd.args[0], eval_args, dot)
			if !fok {
				return nil, ferr, false
			}
			cur = res
			has_pipe_val = true
		} else {
			if has_pipe_val {
				return nil, "cannot pipe value into non-function expression", false
			}
			v, verr, vok := tmpl_eval_expr(ctx, cmd.args[0], dot)
			if !vok {
				return nil, verr, false
			}
			cur = v
			has_pipe_val = true
		}
	}
	return cur, "", true
}

@(private = "file")
tmpl_eval_nodes :: proc(
	ctx: ^Tmpl_Eval_Ctx,
	nodes: []Tmpl_Node,
	dot: json.Value,
	sb: ^strings.Builder,
) -> (err_msg: string, ok: bool) {
	for n in nodes {
		switch n.kind {
		case .Text:
			strings.write_string(sb, n.text)

		case .Action:
			val, err, vok := tmpl_eval_pipeline(ctx, n.pipeline, dot)
			if !vok {
				return err, false
			}
			tmpl_write_value(sb, val, ctx.alloc)

		case .If:
			if ctx.header_mode {
				if err, tok := tmpl_eval_nodes(ctx, n.then_body, dot, sb); !tok {
					return err, false
				}
				continue
			}
			cond, err, cok := tmpl_eval_pipeline(ctx, n.pipeline, dot)
			if !cok {
				return err, false
			}
			if tmpl_is_truthy(cond) {
				if err2, tok := tmpl_eval_nodes(ctx, n.then_body, dot, sb); !tok {
					return err2, false
				}
			} else if len(n.else_body) > 0 {
				if err2, eok := tmpl_eval_nodes(ctx, n.else_body, dot, sb); !eok {
					return err2, false
				}
			}

		case .With:
			if ctx.header_mode {
				if err, tok := tmpl_eval_nodes(ctx, n.then_body, dot, sb); !tok {
					return err, false
				}
				continue
			}
			val, err, vok := tmpl_eval_pipeline(ctx, n.pipeline, dot)
			if !vok {
				return err, false
			}
			if tmpl_is_truthy(val) {
				if err2, tok := tmpl_eval_nodes(ctx, n.then_body, val, sb); !tok {
					return err2, false
				}
			} else if len(n.else_body) > 0 {
				if err2, eok := tmpl_eval_nodes(ctx, n.else_body, dot, sb); !eok {
					return err2, false
				}
			}

		case .Range:
			if ctx.header_mode {
				val, err, vok := tmpl_eval_pipeline(ctx, n.pipeline, dot)
				if !vok {
					return err, false
				}
				tmpl_write_value(sb, val, ctx.alloc)
				continue
			}
			coll, err, cok := tmpl_eval_pipeline(ctx, n.pipeline, dot)
			if !cok {
				return err, false
			}
			decl := n.pipeline.decl_vars if n.pipeline != nil else nil

			switch c in coll {
			case json.Null:
				if len(n.else_body) > 0 {
					if err2, eok := tmpl_eval_nodes(ctx, n.else_body, dot, sb); !eok {
						return err2, false
					}
				}
			case json.Array:
				if len(c) == 0 {
					if len(n.else_body) > 0 {
						if err2, eok := tmpl_eval_nodes(ctx, n.else_body, dot, sb); !eok {
							return err2, false
						}
					}
					continue
				}
				for elem, idx in c {
					if len(decl) == 1 {
						ctx.vars[decl[0]] = elem
					} else if len(decl) == 2 {
						ctx.vars[decl[0]] = json.Integer(idx)
						ctx.vars[decl[1]] = elem
					}
					if err2, bok := tmpl_eval_nodes(ctx, n.then_body, elem, sb); !bok {
						return err2, false
					}
				}
			case json.Object:
				if len(c) == 0 {
					if len(n.else_body) > 0 {
						if err2, eok := tmpl_eval_nodes(ctx, n.else_body, dot, sb); !eok {
							return err2, false
						}
					}
					continue
				}
				keys := make([]string, len(c), ctx.alloc)
				ki := 0
				for k in c {
					keys[ki] = k
					ki += 1
				}
				slice.sort(keys)
				for k in keys {
					v := c[k]
					if len(decl) == 1 {
						ctx.vars[decl[0]] = v
					} else if len(decl) == 2 {
						ctx.vars[decl[0]] = json.String(k)
						ctx.vars[decl[1]] = v
					}
					if err2, bok := tmpl_eval_nodes(ctx, n.then_body, v, sb); !bok {
						return err2, false
					}
				}
			case json.Boolean, json.Integer, json.Float, json.String:
				return strings.clone("cannot range over non-collection value", ctx.alloc), false
			}
		}
	}
	return "", true
}

template_exec :: proc(
	tmpl: ^Template,
	data: json.Value,
	allocator := context.allocator,
) -> (out: string, err_msg: string, ok: bool) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	sa := mem.dynamic_arena_allocator(&scratch)

	if tmpl.mode == .Raw_JSON {
		sb := strings.builder_make(allocator)
		write_compact_json(&sb, data, sa)
		return strings.to_string(sb), "", true
	}

	ctx := Tmpl_Eval_Ctx{
		root  = data,
		vars  = make(map[string]json.Value, 8, sa),
		alloc = sa,
	}

	sb := strings.builder_make(allocator)
	err, eok := tmpl_eval_nodes(&ctx, tmpl.root, data, &sb)
	if !eok {
		msg := strings.clone(err, allocator)
		strings.builder_destroy(&sb)
		return "", msg, false
	}
	return strings.to_string(sb), "", true
}

@(private = "file")
template_exec_header :: proc(
	tmpl: ^Template,
	headers: map[string]string,
	strict_headers: bool,
	alloc: mem.Allocator,
) -> (header_line: string, err_msg: string, ok: bool) {
	ctx := Tmpl_Eval_Ctx{
		vars           = make(map[string]json.Value, 4, alloc),
		alloc          = alloc,
		header_mode    = true,
		headers        = headers,
		strict_headers = strict_headers,
	}
	sb := strings.builder_make(alloc)
	err, eok := tmpl_eval_nodes(&ctx, tmpl.root, nil, &sb)
	if !eok {
		return "", err, false
	}
	return strings.to_string(sb), "", true
}

// Renders a slice of items using a parsed Template across Normal, Raw_JSON, and Table modes.
// For Table mode, emits aligned uppercase headers with 3-space column gaps even when len(items) == 0.
template_render_items :: proc(
	tmpl: ^Template,
	items: []json.Value,
	headers: map[string]string = nil,
	strict_headers := false,
	allocator := context.allocator,
	label_maps: []map[string]string = nil,
) -> (out: string, err_msg: string, ok: bool) {
	if err, vok := template_validate(tmpl, headers, strict_headers, allocator); !vok {
		return "", err, false
	}

	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	sa := mem.dynamic_arena_allocator(&scratch)

	switch tmpl.mode {
	case .Raw_JSON:
		sb := strings.builder_make(allocator)
		for item in items {
			write_compact_json(&sb, item, sa)
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb), "", true

	case .Normal:
		sb := strings.builder_make(allocator)
		for item, idx in items {
			row_sb := strings.builder_make(sa)
			ctx := Tmpl_Eval_Ctx{
				root       = item,
				vars       = make(map[string]json.Value, 8, sa),
				alloc      = sa,
				labels_map = label_maps[idx] if idx < len(label_maps) else nil,
			}
			err, eok := tmpl_eval_nodes(&ctx, tmpl.root, item, &row_sb)
			if !eok {
				msg := strings.clone(err, allocator)
				strings.builder_destroy(&sb)
				return "", msg, false
			}
			rendered := strings.to_string(row_sb)
			strings.write_string(&sb, rendered)
			if len(rendered) == 0 || rendered[len(rendered) - 1] != '\n' {
				strings.write_byte(&sb, '\n')
			}
		}
		return strings.to_string(sb), "", true

	case .Table:
		hdr_line, herr, hok := template_exec_header(tmpl, headers, strict_headers, sa)
		if !hok {
			return "", strings.clone(herr, allocator), false
		}

		rows := make([dynamic][]string, 0, len(items) + 1, sa)
		hdr_cells := strings.split(hdr_line, "\t", sa)
		append(&rows, hdr_cells)

		for item, idx in items {
			row_sb := strings.builder_make(sa)
			ctx := Tmpl_Eval_Ctx{
				root       = item,
				vars       = make(map[string]json.Value, 8, sa),
				alloc      = sa,
				labels_map = label_maps[idx] if idx < len(label_maps) else nil,
			}
			err, eok := tmpl_eval_nodes(&ctx, tmpl.root, item, &row_sb)
			if !eok {
				return "", strings.clone(err, allocator), false
			}
			line := strings.trim_right(strings.to_string(row_sb), "\r\n")
			append(&rows, strings.split(line, "\t", sa))
		}

		max_cols := 0
		for r in rows {
			if len(r) > max_cols do max_cols = len(r)
		}
		widths := make([]int, max_cols, sa)
		for r in rows {
			for cell, ci in r {
				w := utf8.rune_count_in_string(cell)
				if w > widths[ci] do widths[ci] = w
			}
		}

		sb := strings.builder_make(allocator)
		gap :: 3
		for r in rows {
			for cell, ci in r {
				strings.write_string(&sb, cell)
				if ci + 1 < len(r) {
					pad := (widths[ci] + gap) - utf8.rune_count_in_string(cell)
					for _ in 0 ..< pad {
						strings.write_byte(&sb, ' ')
					}
				}
			}
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb), "", true
	}

	return "", "", true
}
