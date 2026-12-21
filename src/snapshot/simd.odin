package snapshot

import "base:intrinsics"
import "core:simd"
import "core:time"

// Apple Silicon hardware page size (16 KiB).
// 1 bit per page -> 1 KiB L1-resident bitmap per 128 MiB of guest RAM.
PAGE_SIZE :: 16 * 1024

// Returns the number of u64 words needed to store 1 bit per PAGE_SIZE page.
bitmap_word_count :: proc(ram_size: u64) -> int {
	if ram_size == 0 {
		return 0
	}
	pages := (ram_size + PAGE_SIZE - 1) / PAGE_SIZE
	return int((pages + 63) / 64)
}

bitmap_is_set :: proc(bitmap: []u64, page_idx: u64) -> bool {
	word := int(page_idx >> 6)
	if word < 0 || word >= len(bitmap) {
		return false
	}
	return (bitmap[word] & (u64(1) << (page_idx & 63))) != 0
}

bitmap_set :: proc(bitmap: []u64, page_idx: u64) {
	word := int(page_idx >> 6)
	if word < 0 || word >= len(bitmap) {
		return
	}
	bitmap[word] |= u64(1) << (page_idx & 63)
}

// Scalar reference zero-page scanner (64-bit word scan + byte tail).
is_page_zero_scalar :: proc(page: []u8) -> bool {
	n := len(page)
	if n == 0 {
		return true
	}
	ptr := raw_data(page)
	i := 0
	for i + 8 <= n {
		w := intrinsics.unaligned_load((^u64)(uintptr(ptr) + uintptr(i)))
		if w != 0 {
			return false
		}
		i += 8
	}
	for i < n {
		if page[i] != 0 {
			return false
		}
		i += 1
	}
	return true
}

// ARM64 NEON #simd[2]u64 4x-unrolled (64 bytes/iter) bitwise-OR zero-page scanner.
// Safe for arbitrary slice alignment and non-multiple lengths; zero heap allocations.
is_page_zero_simd :: proc(page: []u8) -> bool {
	n := len(page)
	if n == 0 {
		return true
	}
	ptr := uintptr(raw_data(page))
	i := 0

	// 4x-unrolled 64-byte NEON loop with 4 independent accumulators checked per 1 KiB
	// block to keep all Apple Silicon NEON pipes saturated while early-exiting on dirty pages.
	aligned_end := n & ~int(63)
	for i < aligned_end {
		blk_end := min(i + 1024, aligned_end)
		acc0, acc1, acc2, acc3: #simd[2]u64
		for i < blk_end {
			acc0 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i)))
			acc1 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i + 16)))
			acc2 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i + 32)))
			acc3 |= intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i + 48)))
			i += 64
		}
		if simd.reduce_or((acc0 | acc1) | (acc2 | acc3)) != 0 {
			return false
		}
	}

	// 16-byte NEON tail.
	for i + 16 <= n {
		v := intrinsics.unaligned_load((^#simd[2]u64)(ptr + uintptr(i)))
		if simd.reduce_or(v) != 0 {
			return false
		}
		i += 16
	}

	// Scalar byte tail (< 16 bytes).
	for i < n {
		if page[i] != 0 {
			return false
		}
		i += 1
	}
	return true
}

// ARM64 NEON #simd[2]u64 4x-unrolled (64 bytes/iter) XOR equality scanner for two pages.
@(private)
pages_equal_simd :: proc(a, b: []u8) -> bool {
	n := len(a)
	if n != len(b) {
		return false
	}
	if n == 0 {
		return true
	}
	pa := uintptr(raw_data(a))
	pb := uintptr(raw_data(b))
	i := 0

	aligned_end := n & ~int(63)
	for i < aligned_end {
		blk_end := min(i + 1024, aligned_end)
		acc0, acc1, acc2, acc3: #simd[2]u64
		for i < blk_end {
			acc0 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i)))
			acc1 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i + 16))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i + 16)))
			acc2 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i + 32))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i + 32)))
			acc3 |= intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i + 48))) ~ intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i + 48)))
			i += 64
		}
		if simd.reduce_or((acc0 | acc1) | (acc2 | acc3)) != 0 {
			return false
		}
	}

	for i + 16 <= n {
		va := intrinsics.unaligned_load((^#simd[2]u64)(pa + uintptr(i)))
		vb := intrinsics.unaligned_load((^#simd[2]u64)(pb + uintptr(i)))
		if simd.reduce_or(va ~ vb) != 0 {
			return false
		}
		i += 16
	}

	for i < n {
		if a[i] != b[i] {
			return false
		}
		i += 1
	}
	return true
}

// Scans ram in PAGE_SIZE chunks and populates bitmap with 1 bit per non-zero page.
// Zero heap allocations.
build_nonzero_page_bitmap :: proc(ram: []u8, bitmap: []u64) -> (nonzero_pages: u64) {
	for i in 0 ..< len(bitmap) {
		bitmap[i] = 0
	}
	total := len(ram)
	if total == 0 {
		return 0
	}
	page_idx := u64(0)
	for off := 0; off < total; off += PAGE_SIZE {
		end := min(off + PAGE_SIZE, total)
		if !is_page_zero_simd(ram[off:end]) {
			bitmap_set(bitmap, page_idx)
			nonzero_pages += 1
		}
		page_idx += 1
	}
	return nonzero_pages
}

// Compares base_ram vs cur_ram in PAGE_SIZE chunks using NEON XOR-OR and populates
// bitmap with 1 bit per modified page. Zero heap allocations.
diff_dirty_pages_simd :: proc(base_ram, cur_ram: []u8, bitmap: []u64) -> (dirty_pages: u64) {
	for i in 0 ..< len(bitmap) {
		bitmap[i] = 0
	}
	total := min(len(base_ram), len(cur_ram))
	if total == 0 {
		return 0
	}
	page_idx := u64(0)
	for off := 0; off < total; off += PAGE_SIZE {
		end := min(off + PAGE_SIZE, total)
		if !pages_equal_simd(base_ram[off:end], cur_ram[off:end]) {
			bitmap_set(bitmap, page_idx)
			dirty_pages += 1
		}
		page_idx += 1
	}
	return dirty_pages
}

// Benchmarks build_nonzero_page_bitmap scan throughput in GiB/s over ram.
// Uses a stack bitmap for buffers up to 512 MiB (zero heap allocations).
benchmark_zero_scan_gibs :: proc(ram: []u8, iterations: int = 4) -> (gibs: f64, nonzero_pages: u64) {
	if len(ram) == 0 || iterations <= 0 {
		return 0, 0
	}
	words := bitmap_word_count(u64(len(ram)))
	stack_bm: [512]u64
	bm: []u64
	dyn_bm: []u64
	if words <= len(stack_bm) {
		bm = stack_bm[:words]
	} else {
		dyn_bm = make([]u64, words)
		bm = dyn_bm
	}
	defer if dyn_bm != nil { delete(dyn_bm) }

	t0 := time.tick_now()
	for _ in 0 ..< iterations {
		nonzero_pages = build_nonzero_page_bitmap(ram, bm)
	}
	elapsed_s := time.duration_seconds(time.tick_since(t0))
	if elapsed_s <= 0 {
		return 0, nonzero_pages
	}
	total_gib := (f64(len(ram)) * f64(iterations)) / (1024.0 * 1024.0 * 1024.0)
	return total_gib / elapsed_s, nonzero_pages
}
