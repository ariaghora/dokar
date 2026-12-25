package ext2

import "core:encoding/endian"
import "core:hash/xxhash"
import "core:math/bits"

@(private)
ZSTD_FRAME_MAGIC          :: u32(0xFD2FB528)
@(private)
ZSTD_SKIPPABLE_MAGIC_MIN  :: u32(0x184D2A50)
@(private)
ZSTD_SKIPPABLE_MAGIC_MAX  :: u32(0x184D2A5F)
@(private)
ZSTD_MAX_BLOCK_SIZE       :: 128 * 1024
@(private)
ZSTD_MAX_WINDOW_SIZE      :: u64(512 * 1024 * 1024)
@(private)
ZSTD_HUFF_MAX_BITS        :: 11
@(private)
ZSTD_FSE_MAX_ACCURACY     :: 9

@(private)
Zstd_FSE_Entry :: struct {
	symbol:   u8,
	num_bits: u8,
	baseline: u16,
}

@(private)
Zstd_FSE_Table :: struct {
	accuracy_log: u8,
	entries:      [1 << ZSTD_FSE_MAX_ACCURACY]Zstd_FSE_Entry,
}

@(private)
Zstd_Huff_Entry :: struct {
	symbol:   u8,
	num_bits: u8,
}

@(private)
Zstd_Huff_Table :: struct {
	max_bits: u8,
	entries:  [1 << ZSTD_HUFF_MAX_BITS]Zstd_Huff_Entry,
}

@(private)
Zstd_LL_Baseline := [36]u32{
	0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
	16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096,
	8192, 16384, 32768, 65536,
}

@(private)
Zstd_LL_Extra_Bits := [36]u8{
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
	13, 14, 15, 16,
}

@(private)
Zstd_ML_Baseline := [53]u32{
	3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
	19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
	35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051,
	4099, 8195, 16387, 32771, 65539,
}

@(private)
Zstd_ML_Extra_Bits := [53]u8{
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
	12, 13, 14, 15, 16,
}

@(private)
Zstd_Predef_LL := [36]i16{
	4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
	-1, -1, -1, -1,
}

@(private)
Zstd_Predef_ML := [53]i16{
	1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
	-1, -1, -1, -1, -1,
}

@(private)
Zstd_Predef_OF := [29]i16{
	1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
}

@(private)
zstd_highest_bit :: proc(v: u32) -> u32 {
	return 31 - bits.count_leading_zeros(v)
}

@(private)
Zstd_Fwd_Bits :: struct {
	data:    []u8,
	bit_pos: int,
}

@(private)
zstd_fwd_read :: proc(r: ^Zstd_Fwd_Bits, n: int) -> (val: u32, ok: bool) {
	if n == 0 {
		return 0, true
	}
	if r.bit_pos + n > len(r.data) * 8 {
		return 0, false
	}
	byte_idx := r.bit_pos >> 3
	bit_off := u32(r.bit_pos & 7)
	raw: u64 = 0
	avail := min(8, len(r.data) - byte_idx)
	for i in 0 ..< avail {
		raw |= u64(r.data[byte_idx + i]) << u32(i * 8)
	}
	r.bit_pos += n
	mask := (u64(1) << u32(n)) - 1
	return u32((raw >> bit_off) & mask), true
}

@(private)
Zstd_Rev_Bits :: struct {
	data:    []u8,
	bit_pos: int, // number of unread bits remaining
}

@(private)
zstd_rev_init :: proc(data: []u8) -> (r: Zstd_Rev_Bits, ok: bool) {
	if len(data) == 0 {
		return r, false
	}
	last := data[len(data) - 1]
	if last == 0 {
		return r, false
	}
	hi := 7 - int(bits.count_leading_zeros(last))
	r.data = data
	r.bit_pos = (len(data) - 1) * 8 + hi
	return r, true
}

@(private)
zstd_rev_read :: proc(r: ^Zstd_Rev_Bits, n: int) -> (val: u32, ok: bool) {
	if n == 0 {
		return 0, true
	}
	if n > 32 || r.bit_pos < n {
		return 0, false
	}
	start_bit := r.bit_pos - n
	byte_idx := start_bit >> 3
	bit_off := u32(start_bit & 7)
	raw: u64 = 0
	avail := min(8, len(r.data) - byte_idx)
	for i in 0 ..< avail {
		raw |= u64(r.data[byte_idx + i]) << u32(i * 8)
	}
	r.bit_pos = start_bit
	mask := (u64(1) << u32(n)) - 1
	return u32((raw >> bit_off) & mask), true
}

@(private)
zstd_rev_peek_huff :: proc(r: ^Zstd_Rev_Bits, max_bits: int) -> u32 {
	if r.bit_pos <= 0 {
		return 0
	}
	take := min(max_bits, r.bit_pos)
	start_bit := r.bit_pos - take
	byte_idx := start_bit >> 3
	bit_off := u32(start_bit & 7)
	raw: u64 = 0
	avail := min(8, len(r.data) - byte_idx)
	for i in 0 ..< avail {
		raw |= u64(r.data[byte_idx + i]) << u32(i * 8)
	}
	mask := (u64(1) << u32(take)) - 1
	v := u32((raw >> bit_off) & mask)
	if take < max_bits {
		v <<= u32(max_bits - take)
	}
	return v
}

@(private)
zstd_build_fse_table :: proc(tbl: ^Zstd_FSE_Table, norm: []i16, accuracy_log: u8) -> bool {
	if accuracy_log > ZSTD_FSE_MAX_ACCURACY {
		return false
	}
	table_size := u32(1) << accuracy_log
	tbl.accuracy_log = accuracy_log

	high_threshold := int(table_size) - 1
	symbol_next: [256]u16

	for s in 0 ..< len(norm) {
		if norm[s] == -1 {
			if high_threshold < 0 {
				return false
			}
			tbl.entries[high_threshold].symbol = u8(s)
			high_threshold -= 1
			symbol_next[s] = 1
		} else if norm[s] > 0 {
			symbol_next[s] = u16(norm[s])
		}
	}

	step := (table_size >> 1) + (table_size >> 3) + 3
	mask := table_size - 1
	pos: u32 = 0

	for s in 0 ..< len(norm) {
		cnt := norm[s]
		if cnt <= 0 {
			continue
		}
		for _ in 0 ..< cnt {
			tbl.entries[pos].symbol = u8(s)
			pos = (pos + step) & mask
			for int(pos) > high_threshold {
				pos = (pos + step) & mask
			}
		}
	}
	if pos != 0 {
		return false
	}

	for i in u32(0) ..< table_size {
		s := tbl.entries[i].symbol
		next_state := u32(symbol_next[s])
		symbol_next[s] += 1
		if next_state == 0 {
			return false
		}
		nb := accuracy_log - u8(zstd_highest_bit(next_state))
		tbl.entries[i].num_bits = nb
		tbl.entries[i].baseline = u16((next_state << nb) - table_size)
	}
	return true
}

@(private)
zstd_build_fse_rle :: proc(tbl: ^Zstd_FSE_Table, sym: u8) {
	tbl.accuracy_log = 0
	tbl.entries[0] = Zstd_FSE_Entry{symbol = sym, num_bits = 0, baseline = 0}
}

@(private)
zstd_read_fse_table :: proc(
	src: []u8,
	tbl: ^Zstd_FSE_Table,
	max_symbol: int,
	max_accuracy_log: u8,
) -> (bytes_read: int, ok: bool) {
	if len(src) == 0 {
		return 0, false
	}
	r := Zstd_Fwd_Bits{data = src, bit_pos = 0}
	acc_raw, ok0 := zstd_fwd_read(&r, 4)
	if !ok0 {
		return 0, false
	}
	acc_log := u8(acc_raw) + 5
	if acc_log > max_accuracy_log {
		return 0, false
	}

	norm: [256]i16
	remaining := int(1 << acc_log) + 1
	threshold := int(1 << acc_log)
	bit_count := int(acc_log) + 1
	symbol := 0
	prev_zero := false

	for remaining > 1 && symbol <= max_symbol {
		if prev_zero {
			for {
				rep, rok := zstd_fwd_read(&r, 2)
				if !rok {
					return 0, false
				}
				symbol += int(rep)
				if rep < 3 {
					break
				}
			}
			if symbol > max_symbol {
				break
			}
		}

		max_val := 2 * threshold - 1 - remaining
		small, sok := zstd_fwd_read(&r, bit_count - 1)
		if !sok {
			return 0, false
		}
		val := int(small)
		if val >= max_val {
			extra, eok := zstd_fwd_read(&r, 1)
			if !eok {
				return 0, false
			}
			val += int(extra) << u32(bit_count - 1)
			if val >= threshold {
				val -= max_val
			}
		}

		prob := val - 1
		norm[symbol] = i16(prob)
		if prob == -1 {
			remaining -= 1
		} else {
			remaining -= prob
		}
		if remaining < 1 {
			return 0, false
		}
		prev_zero = (prob == 0)
		for remaining < threshold {
			bit_count -= 1
			threshold >>= 1
		}
		symbol += 1
	}

	if remaining != 1 {
		return 0, false
	}
	if !zstd_build_fse_table(tbl, norm[:symbol], acc_log) {
		return 0, false
	}
	return (r.bit_pos + 7) / 8, true
}

@(private)
zstd_read_huff_table :: proc(src: []u8, tbl: ^Zstd_Huff_Table) -> (bytes_read: int, ok: bool) {
	if len(src) == 0 {
		return 0, false
	}
	hdr := src[0]
	weights: [256]u8
	num_weights := 0

	if hdr >= 128 {
		num_weights = int(hdr) - 127
		need := 1 + (num_weights + 1) / 2
		if need > len(src) || num_weights > 255 {
			return 0, false
		}
		for i in 0 ..< num_weights {
			b := src[1 + i / 2]
			weights[i] = (b >> 4) if (i & 1) == 0 else (b & 0xF)
		}
		bytes_read = need
	} else {
		comp_size := int(hdr)
		if 1 + comp_size > len(src) {
			return 0, false
		}
		fse_slice := src[1 : 1 + comp_size]
		fse_tbl: Zstd_FSE_Table
		fse_hdr_len, fok := zstd_read_fse_table(fse_slice, &fse_tbl, 12, 6)
		if !fok || fse_hdr_len >= len(fse_slice) {
			return 0, false
		}
		bs, bok := zstd_rev_init(fse_slice[fse_hdr_len:])
		if !bok {
			return 0, false
		}
		acc := int(fse_tbl.accuracy_log)
		st1, ok1 := zstd_rev_read(&bs, acc)
		st2, ok2 := zstd_rev_read(&bs, acc)
		if !ok1 || !ok2 {
			return 0, false
		}
		for {
			if num_weights >= 255 {
				return 0, false
			}
			e1 := fse_tbl.entries[st1]
			weights[num_weights] = e1.symbol
			num_weights += 1
			if bs.bit_pos < int(e1.num_bits) {
				if num_weights >= 255 {
					return 0, false
				}
				weights[num_weights] = fse_tbl.entries[st2].symbol
				num_weights += 1
				break
			}
			b1, _ := zstd_rev_read(&bs, int(e1.num_bits))
			st1 = u32(e1.baseline) + b1

			if num_weights >= 255 {
				return 0, false
			}
			e2 := fse_tbl.entries[st2]
			weights[num_weights] = e2.symbol
			num_weights += 1
			if bs.bit_pos < int(e2.num_bits) {
				if num_weights >= 255 {
					return 0, false
				}
				weights[num_weights] = fse_tbl.entries[st1].symbol
				num_weights += 1
				break
			}
			b2, _ := zstd_rev_read(&bs, int(e2.num_bits))
			st2 = u32(e2.baseline) + b2
		}
		bytes_read = 1 + comp_size
	}

	weight_sum: u32 = 0
	for i in 0 ..< num_weights {
		w := weights[i]
		if w > ZSTD_HUFF_MAX_BITS {
			return 0, false
		}
		if w > 0 {
			weight_sum += u32(1) << (w - 1)
		}
	}
	if weight_sum == 0 {
		return 0, false
	}
	max_bits := u8(zstd_highest_bit(weight_sum) + 1)
	if max_bits == 0 || max_bits > ZSTD_HUFF_MAX_BITS {
		return 0, false
	}
	total_space := u32(1) << max_bits
	leftover := total_space - weight_sum
	if leftover == 0 || (leftover & (leftover - 1)) != 0 {
		return 0, false
	}
	last_weight := u8(bits.count_trailing_zeros(leftover) + 1)
	weights[num_weights] = last_weight
	num_syms := num_weights + 1

	rank_count: [ZSTD_HUFF_MAX_BITS + 1]u32
	for i in 0 ..< num_syms {
		w := weights[i]
		if w > 0 {
			rank_count[w] += 1
		}
	}

	rank_idx: [ZSTD_HUFF_MAX_BITS + 1]u32
	cur: u32 = 0
	for w in u8(1) ..= max_bits {
		rank_idx[w] = cur
		cur += rank_count[w] << (w - 1)
	}
	if cur != total_space {
		return 0, false
	}

	tbl.max_bits = max_bits
	for s in 0 ..< num_syms {
		w := weights[s]
		if w == 0 {
			continue
		}
		nb := max_bits + 1 - w
		step := u32(1) << (w - 1)
		idx := rank_idx[w]
		entry := Zstd_Huff_Entry{symbol = u8(s), num_bits = nb}
		for k in u32(0) ..< step {
			tbl.entries[idx + k] = entry
		}
		rank_idx[w] = idx + step
	}
	return bytes_read, true
}

@(private)
zstd_decode_huff_stream :: proc(src: []u8, dst: []u8, tbl: ^Zstd_Huff_Table) -> bool {
	bs, ok := zstd_rev_init(src)
	if !ok {
		return false
	}
	max_b := int(tbl.max_bits)
	for i in 0 ..< len(dst) {
		peek := zstd_rev_peek_huff(&bs, max_b)
		e := tbl.entries[peek]
		if e.num_bits == 0 || bs.bit_pos < int(e.num_bits) {
			return false
		}
		dst[i] = e.symbol
		bs.bit_pos -= int(e.num_bits)
	}
	return bs.bit_pos == 0
}

@(private)
Zstd_Frame_State :: struct {
	rep_offsets: [3]u32,
	huff_tbl:    Zstd_Huff_Table,
	has_huff:    bool,
	ll_tbl:      Zstd_FSE_Table,
	of_tbl:      Zstd_FSE_Table,
	ml_tbl:      Zstd_FSE_Table,
	has_ll:      bool,
	has_of:      bool,
	has_ml:      bool,
}

@(private)
zstd_decode_literals :: proc(
	blk: []u8,
	st: ^Zstd_Frame_State,
	lit_buf: ^[dynamic]u8,
) -> (literals: []u8, consumed: int, ok: bool) {
	if len(blk) == 0 {
		return nil, 0, false
	}
	b0 := blk[0]
	lit_type := b0 & 3
	size_fmt := (b0 >> 2) & 3

	switch lit_type {
	case 0, 1:
		// Raw or RLE literals
		regen_size := 0
		hdr_len := 0
		switch size_fmt {
		case 0, 2:
			regen_size = int(b0 >> 3)
			hdr_len = 1
		case 1:
			if len(blk) < 2 {
				return nil, 0, false
			}
			regen_size = int(b0 >> 4) | (int(blk[1]) << 4)
			hdr_len = 2
		case 3:
			if len(blk) < 3 {
				return nil, 0, false
			}
			regen_size = int(b0 >> 4) | (int(blk[1]) << 4) | (int(blk[2]) << 12)
			hdr_len = 3
		}
		if regen_size > ZSTD_MAX_BLOCK_SIZE {
			return nil, 0, false
		}
		if lit_type == 0 {
			if hdr_len > len(blk) || regen_size > len(blk) - hdr_len {
				return nil, 0, false
			}
			return blk[hdr_len : hdr_len + regen_size], hdr_len + regen_size, true
		} else {
			if hdr_len >= len(blk) {
				return nil, 0, false
			}
			val := blk[hdr_len]
			resize(lit_buf, regen_size)
			for i in 0 ..< regen_size {
				lit_buf[i] = val
			}
			return lit_buf[:regen_size], hdr_len + 1, true
		}

	case 2, 3:
		// Compressed or Treeless Huffman literals
		regen_size := 0
		comp_size := 0
		hdr_len := 0
		num_streams := 4
		switch size_fmt {
		case 0, 1:
			if len(blk) < 3 {
				return nil, 0, false
			}
			v := u32(blk[0]) | (u32(blk[1]) << 8) | (u32(blk[2]) << 16)
			regen_size = int((v >> 4) & 0x3FF)
			comp_size = int((v >> 14) & 0x3FF)
			hdr_len = 3
			num_streams = 1 if size_fmt == 0 else 4
		case 2:
			if len(blk) < 4 {
				return nil, 0, false
			}
			v, _ := endian.get_u32(blk[0:4], .Little)
			regen_size = int((v >> 4) & 0x3FFF)
			comp_size = int((v >> 18) & 0x3FFF)
			hdr_len = 4
			num_streams = 4
		case 3:
			if len(blk) < 5 {
				return nil, 0, false
			}
			v := u64(blk[0]) | (u64(blk[1]) << 8) | (u64(blk[2]) << 16) | (u64(blk[3]) << 24) | (u64(blk[4]) << 32)
			regen_size = int((v >> 4) & 0x3FFFF)
			comp_size = int((v >> 22) & 0x3FFFF)
			hdr_len = 5
			num_streams = 4
		}
		if hdr_len + comp_size > len(blk) || regen_size > ZSTD_MAX_BLOCK_SIZE {
			return nil, 0, false
		}
		comp_data := blk[hdr_len : hdr_len + comp_size]
		tree_used := 0
		if lit_type == 2 {
			tu, tok := zstd_read_huff_table(comp_data, &st.huff_tbl)
			if !tok {
				return nil, 0, false
			}
			tree_used = tu
			st.has_huff = true
		} else {
			if !st.has_huff {
				return nil, 0, false
			}
		}
		if tree_used > len(comp_data) {
			return nil, 0, false
		}
		streams := comp_data[tree_used:]
		resize(lit_buf, regen_size)

		if num_streams == 1 {
			if !zstd_decode_huff_stream(streams, lit_buf[:regen_size], &st.huff_tbl) {
				return nil, 0, false
			}
		} else {
			if len(streams) < 6 {
				return nil, 0, false
			}
			s1, _ := endian.get_u16(streams[0:2], .Little)
			s2, _ := endian.get_u16(streams[2:4], .Little)
			s3, _ := endian.get_u16(streams[4:6], .Little)
			off1 := 6
			off2 := off1 + int(s1)
			off3 := off2 + int(s2)
			off4 := off3 + int(s3)
			if off4 > len(streams) {
				return nil, 0, false
			}
			chunk := (regen_size + 3) / 4
			if chunk * 3 > regen_size {
				return nil, 0, false
			}
			if !zstd_decode_huff_stream(streams[off1:off2], lit_buf[0:chunk], &st.huff_tbl) {
				return nil, 0, false
			}
			if !zstd_decode_huff_stream(streams[off2:off3], lit_buf[chunk : 2 * chunk], &st.huff_tbl) {
				return nil, 0, false
			}
			if !zstd_decode_huff_stream(streams[off3:off4], lit_buf[2 * chunk : 3 * chunk], &st.huff_tbl) {
				return nil, 0, false
			}
			if !zstd_decode_huff_stream(streams[off4:], lit_buf[3 * chunk : regen_size], &st.huff_tbl) {
				return nil, 0, false
			}
		}
		return lit_buf[:regen_size], hdr_len + comp_size, true
	}
	return nil, 0, false
}

@(private)
zstd_load_seq_table :: proc(
	src: []u8,
	mode: u8,
	tbl: ^Zstd_FSE_Table,
	has_tbl: ^bool,
	predef: []i16,
	predef_acc: u8,
	max_sym: int,
	max_acc: u8,
) -> (consumed: int, ok: bool) {
	switch mode {
	case 0: // Predefined
		if !zstd_build_fse_table(tbl, predef, predef_acc) {
			return 0, false
		}
		has_tbl^ = true
		return 0, true
	case 1: // RLE
		if len(src) < 1 || int(src[0]) > max_sym {
			return 0, false
		}
		zstd_build_fse_rle(tbl, src[0])
		has_tbl^ = true
		return 1, true
	case 2: // FSE Compressed
		n, fok := zstd_read_fse_table(src, tbl, max_sym, max_acc)
		if !fok {
			return 0, false
		}
		has_tbl^ = true
		return n, true
	case 3: // Repeat
		if !has_tbl^ {
			return 0, false
		}
		return 0, true
	}
	return 0, false
}

@(private)
zstd_decode_compressed_block :: proc(
	blk: []u8,
	st: ^Zstd_Frame_State,
	frame_start: int,
	window_size: u64,
	max_out_bytes: int,
	lit_buf: ^[dynamic]u8,
	out: ^[dynamic]u8,
) -> bool {
	block_start := len(out)
	block_max_out := int(min(u64(ZSTD_MAX_BLOCK_SIZE), window_size))
	literals, lit_used, lok := zstd_decode_literals(blk, st, lit_buf)
	if !lok || lit_used > len(blk) {
		return false
	}
	seq_data := blk[lit_used:]
	if len(seq_data) == 0 {
		return false
	}

	pos := 0
	num_seq := 0
	b0 := seq_data[0]
	if b0 == 0 {
		num_seq = 0
		pos = 1
	} else if b0 < 128 {
		num_seq = int(b0)
		pos = 1
	} else if b0 < 255 {
		if len(seq_data) < 2 {
			return false
		}
		num_seq = ((int(b0) - 128) << 8) + int(seq_data[1])
		pos = 2
	} else {
		if len(seq_data) < 3 {
			return false
		}
		num_seq = int(seq_data[1]) + (int(seq_data[2]) << 8) + 0x7F00
		pos = 3
	}

	if num_seq == 0 {
		if len(literals) > block_max_out || len(literals) > max_out_bytes - len(out) {
			return false
		}
		append(out, ..literals)
		return true
	}
	if pos >= len(seq_data) {
		return false
	}
	modes := seq_data[pos]
	pos += 1
	if (modes & 3) != 0 {
		return false
	}
	ll_mode := (modes >> 6) & 3
	of_mode := (modes >> 4) & 3
	ml_mode := (modes >> 2) & 3

	n1, ok1 := zstd_load_seq_table(seq_data[pos:], ll_mode, &st.ll_tbl, &st.has_ll, Zstd_Predef_LL[:], 6, 35, 9)
	if !ok1 {
		return false
	}
	pos += n1

	n2, ok2 := zstd_load_seq_table(seq_data[pos:], of_mode, &st.of_tbl, &st.has_of, Zstd_Predef_OF[:], 5, 31, 8)
	if !ok2 {
		return false
	}
	pos += n2

	n3, ok3 := zstd_load_seq_table(seq_data[pos:], ml_mode, &st.ml_tbl, &st.has_ml, Zstd_Predef_ML[:], 6, 52, 9)
	if !ok3 {
		return false
	}
	pos += n3

	if pos >= len(seq_data) {
		return false
	}
	bs, bok := zstd_rev_init(seq_data[pos:])
	if !bok {
		return false
	}

	ll_state, ok_ll := zstd_rev_read(&bs, int(st.ll_tbl.accuracy_log))
	of_state, ok_of := zstd_rev_read(&bs, int(st.of_tbl.accuracy_log))
	ml_state, ok_ml := zstd_rev_read(&bs, int(st.ml_tbl.accuracy_log))
	if !ok_ll || !ok_of || !ok_ml {
		return false
	}

	lit_pos := 0
	for i in 0 ..< num_seq {
		ll_e := st.ll_tbl.entries[ll_state]
		of_e := st.of_tbl.entries[of_state]
		ml_e := st.ml_tbl.entries[ml_state]

		ll_code := int(ll_e.symbol)
		of_code := int(of_e.symbol)
		ml_code := int(ml_e.symbol)
		if ll_code > 35 || of_code > 31 || ml_code > 52 {
			return false
		}

		// RFC 8878 §3.1.1.4: extra bits read in order OF, ML, LL.
		of_extra, ok_oe := zstd_rev_read(&bs, of_code)
		ml_extra, ok_me := zstd_rev_read(&bs, int(Zstd_ML_Extra_Bits[ml_code]))
		ll_extra, ok_le := zstd_rev_read(&bs, int(Zstd_LL_Extra_Bits[ll_code]))
		if !ok_oe || !ok_me || !ok_le {
			return false
		}

		of_val := (u32(1) << u32(of_code)) + of_extra
		match_len := int(Zstd_ML_Baseline[ml_code] + ml_extra)
		lit_len := int(Zstd_LL_Baseline[ll_code] + ll_extra)

		// Update FSE states in order LL, ML, OF for all sequences except the last.
		if i + 1 < num_seq {
			ll_b, ok_u1 := zstd_rev_read(&bs, int(ll_e.num_bits))
			ml_b, ok_u2 := zstd_rev_read(&bs, int(ml_e.num_bits))
			of_b, ok_u3 := zstd_rev_read(&bs, int(of_e.num_bits))
			if !ok_u1 || !ok_u2 || !ok_u3 {
				return false
			}
			ll_state = u32(ll_e.baseline) + ll_b
			ml_state = u32(ml_e.baseline) + ml_b
			of_state = u32(of_e.baseline) + of_b
		}

		// Resolve repeat offsets (RFC 8878 §3.1.1.5).
		offset: u32 = 0
		if of_val > 3 {
			offset = of_val - 3
			st.rep_offsets[2] = st.rep_offsets[1]
			st.rep_offsets[1] = st.rep_offsets[0]
			st.rep_offsets[0] = offset
		} else if lit_len == 0 {
			switch of_val {
			case 1:
				offset = st.rep_offsets[1]
				st.rep_offsets[1] = st.rep_offsets[0]
				st.rep_offsets[0] = offset
			case 2:
				offset = st.rep_offsets[2]
				st.rep_offsets[2] = st.rep_offsets[1]
				st.rep_offsets[1] = st.rep_offsets[0]
				st.rep_offsets[0] = offset
			case 3:
				if st.rep_offsets[0] <= 1 {
					return false
				}
				offset = st.rep_offsets[0] - 1
				st.rep_offsets[2] = st.rep_offsets[1]
				st.rep_offsets[1] = st.rep_offsets[0]
				st.rep_offsets[0] = offset
			case:
				return false
			}
		} else {
			switch of_val {
			case 1:
				offset = st.rep_offsets[0]
			case 2:
				offset = st.rep_offsets[1]
				st.rep_offsets[1] = st.rep_offsets[0]
				st.rep_offsets[0] = offset
			case 3:
				offset = st.rep_offsets[2]
				st.rep_offsets[2] = st.rep_offsets[1]
				st.rep_offsets[1] = st.rep_offsets[0]
				st.rep_offsets[0] = offset
			case:
				return false
			}
		}

		// Copy literals.
		if lit_len < 0 || lit_len > len(literals) - lit_pos {
			return false
		}
		if lit_len > block_max_out - (len(out) - block_start) || lit_len > max_out_bytes - len(out) {
			return false
		}
		if lit_len > 0 {
			append(out, ..literals[lit_pos : lit_pos + lit_len])
			lit_pos += lit_len
		}

		// Copy match (supports overlapping distance < match_len).
		produced := len(out) - frame_start
		if offset == 0 || int(offset) > produced || (window_size > 0 && u64(offset) > window_size) {
			return false
		}
		if match_len < 0 || match_len > block_max_out - (len(out) - block_start) || match_len > max_out_bytes - len(out) {
			return false
		}
		if match_len > 0 {
			old_len := len(out)
			resize(out, old_len + match_len)
			src_idx := old_len - int(offset)
			if int(offset) >= match_len {
				copy(out[old_len : old_len + match_len], out[src_idx : src_idx + match_len])
			} else {
				for k in 0 ..< match_len {
					out[old_len + k] = out[src_idx + k]
				}
			}
		}
	}

	if bs.bit_pos != 0 {
		return false
	}
	if lit_pos < len(literals) {
		rem_lits := len(literals) - lit_pos
		if rem_lits > block_max_out - (len(out) - block_start) || rem_lits > max_out_bytes - len(out) {
			return false
		}
		append(out, ..literals[lit_pos:])
	}
	return true
}

// Decompresses one or more RFC 8878 Zstandard frames (including skippable frames)
// into a newly allocated byte slice. Caller owns the returned slice.
decompress_zstd :: proc(
	src: []u8,
	allocator := context.allocator,
	max_out_bytes := DEFAULT_MAX_DECOMPRESS_BYTES,
) -> (out: []u8, ok: bool) {
	if max_out_bytes < 0 || len(src) < 4 {
		return nil, false
	}

	init_cap := min(max(len(src) * 2, 1024), max_out_bytes)
	buf := make([dynamic]u8, 0, init_cap, allocator)
	lit_buf := make([dynamic]u8, 0, 4096, allocator)
	defer delete(lit_buf)

	pos := 0
	decoded_any := false
	for pos < len(src) {
		if 4 > len(src) - pos {
			delete(buf)
			return nil, false
		}
		magic, _ := endian.get_u32(src[pos : pos + 4], .Little)
		pos += 4

		// Skippable frame: 0x184D2A50..0x184D2A5F
		if magic >= ZSTD_SKIPPABLE_MAGIC_MIN && magic <= ZSTD_SKIPPABLE_MAGIC_MAX {
			if 4 > len(src) - pos {
				delete(buf)
				return nil, false
			}
			skip_len, _ := endian.get_u32(src[pos : pos + 4], .Little)
			pos += 4
			if u64(skip_len) > u64(len(src) - pos) {
				delete(buf)
				return nil, false
			}
			pos += int(skip_len)
			decoded_any = true
			continue
		}

		if magic != ZSTD_FRAME_MAGIC {
			delete(buf)
			return nil, false
		}
		if pos >= len(src) {
			delete(buf)
			return nil, false
		}

		fhd := src[pos]
		pos += 1
		fcs_flag := (fhd >> 6) & 3
		single_seg := ((fhd >> 5) & 1) != 0
		reserved := (fhd >> 3) & 1
		has_checksum := ((fhd >> 2) & 1) != 0
		dict_flag := fhd & 3
		if reserved != 0 {
			delete(buf)
			return nil, false
		}

		window_size: u64 = 0
		if !single_seg {
			if pos >= len(src) {
				delete(buf)
				return nil, false
			}
			wd := src[pos]
			pos += 1
			exp := u32(wd >> 3)
			mant := u32(wd & 7)
			base := u64(1) << (10 + exp)
			window_size = base + (base >> 3) * u64(mant)
			if window_size > ZSTD_MAX_WINDOW_SIZE {
				delete(buf)
				return nil, false
			}
		}

		dict_sizes := [4]int{0, 1, 2, 4}
		dict_size := dict_sizes[dict_flag]
		if dict_size > len(src) - pos {
			delete(buf)
			return nil, false
		}
		dict_id: u32 = 0
		for i in 0 ..< dict_size {
			dict_id |= u32(src[pos + i]) << u32(i * 8)
		}
		pos += dict_size
		if dict_id != 0 {
			// External dictionaries are not supported for OCI tar blobs.
			delete(buf)
			return nil, false
		}

		fcs_size := 0
		switch fcs_flag {
		case 0:
			fcs_size = 1 if single_seg else 0
		case 1:
			fcs_size = 2
		case 2:
			fcs_size = 4
		case 3:
			fcs_size = 8
		}
		if fcs_size > len(src) - pos {
			delete(buf)
			return nil, false
		}
		has_fcs := fcs_size > 0
		fcs: u64 = 0
		switch fcs_size {
		case 1:
			fcs = u64(src[pos])
		case 2:
			v, _ := endian.get_u16(src[pos : pos + 2], .Little)
			fcs = u64(v) + 256
		case 4:
			v, _ := endian.get_u32(src[pos : pos + 4], .Little)
			fcs = u64(v)
		case 8:
			v, _ := endian.get_u64(src[pos : pos + 8], .Little)
			fcs = v
		}
		pos += fcs_size
		if single_seg {
			window_size = fcs
			if window_size > ZSTD_MAX_WINDOW_SIZE {
				delete(buf)
				return nil, false
			}
		}
		if has_fcs {
			if fcs > u64(max_out_bytes - len(buf)) {
				delete(buf)
				return nil, false
			}
			if fcs <= 256 * 1024 * 1024 {
				reserve(&buf, len(buf) + int(fcs))
			}
		}

		frame_start := len(buf)
		block_max_size := int(min(u64(ZSTD_MAX_BLOCK_SIZE), window_size))
		st := Zstd_Frame_State{
			rep_offsets = {1, 4, 8},
		}

		for {
			if 3 > len(src) - pos {
				delete(buf)
				return nil, false
			}
			bh := u32(src[pos]) | (u32(src[pos + 1]) << 8) | (u32(src[pos + 2]) << 16)
			pos += 3
			last_blk := (bh & 1) != 0
			blk_type := (bh >> 1) & 3
			blk_size := int(bh >> 3)

			switch blk_type {
			case 0: // Raw_Block
				if blk_size > block_max_size || blk_size > len(src) - pos || blk_size > max_out_bytes - len(buf) {
					delete(buf)
					return nil, false
				}
				append(&buf, ..src[pos : pos + blk_size])
				pos += blk_size
			case 1: // RLE_Block
				if blk_size > block_max_size || 1 > len(src) - pos || blk_size > max_out_bytes - len(buf) {
					delete(buf)
					return nil, false
				}
				b := src[pos]
				pos += 1
				old_len := len(buf)
				resize(&buf, old_len + blk_size)
				for k in 0 ..< blk_size {
					buf[old_len + k] = b
				}
			case 2: // Compressed_Block
				if blk_size > ZSTD_MAX_BLOCK_SIZE || blk_size > len(src) - pos {
					delete(buf)
					return nil, false
				}
				if !zstd_decode_compressed_block(src[pos : pos + blk_size], &st, frame_start, window_size, max_out_bytes, &lit_buf, &buf) {
					delete(buf)
					return nil, false
				}
				pos += blk_size
			case:
				delete(buf)
				return nil, false
			}

			if last_blk {
				break
			}
		}

		if has_fcs && u64(len(buf) - frame_start) != fcs {
			delete(buf)
			return nil, false
		}

		if has_checksum {
			if 4 > len(src) - pos {
				delete(buf)
				return nil, false
			}
			expected_sum, _ := endian.get_u32(src[pos : pos + 4], .Little)
			pos += 4
			actual_sum := u32(xxhash.XXH64(buf[frame_start:], 0) & 0xFFFF_FFFF)
			if actual_sum != expected_sum {
				delete(buf)
				return nil, false
			}
		}
		decoded_any = true
	}

	if !decoded_any {
		delete(buf)
		return nil, false
	}
	return buf[:], true
}
