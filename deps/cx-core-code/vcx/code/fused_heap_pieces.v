@[has_globals]
module code

import os
import sync.stdatomic

// fused_heap_pieces.v — cx-core-code#309 piece 138 (heap_pieces; cx pivots TPC-H q21's $lates and
// $supps, cx build --native): a grouping's answer arrays — each group's first row, rows, key and
// folded int — are heap arrays made without a zero fill (fa_unfilled) and written for the first
// time by the workers, a range of groups each (fa_run_two_kept's copy, fa_two_fill1). A heap
// array of megabytes is a span of one of the heap's 64 MB mappings, and on macOS the first-write
// faults of one mapping are served one at a time (fa_scratch's measurement: 16 workers first
// writing one 80 MB heap array took 9-11 ms, the same range mapped in pieces 2 ms). In 30 sampled
// cold runs of q21 (cell box-p-cea54, box-p arm64) the workers read 622 samples copying $lates'
// groups into its four arrays (33 MB) and 531 filling $supps' — of ~3,200 in the query's kernels.
//
// fa_heap_pieces maps the whole hardware pages inside such an array again, in pieces of
// fa_scratch_piece bytes: fresh zero pages over the span's own, each piece a mapping of its own,
// so the workers' first writes are served side by side. It is what the collector's decommit of a
// pooled span does (vgc_os_decommit: a fixed anonymous mapping over the span's inner hardware
// pages) — the range stays the heap's span, readable and writable, kept, grown and collected as
// before. Only an array nothing has written yet is handed here (its slots hold no value), and
// only one whose pages are not resident: a span the heap hands out again with its pages in core
// has nothing to fault and is left as it is (fa_heap_warm: mincore at pages spread over the range).

// g_fa_heap_pieces counts the arrays mapped in pieces, g_fa_heap_pieces_warm those left because
// their pages are resident (fused_heap_pieces_test.v). fa_heap_pieces_env_off
// (CX_FUSED_HEAP_PIECES=0) and g_fa_heap_pieces_off (a test's): no array is touched, as before (a
// measurement reads both).
__global g_fa_heap_pieces = u64(0)
__global g_fa_heap_pieces_warm = u64(0)
__global g_fa_heap_pieces_off = false

const fa_heap_pieces_env_off = os.getenv('CX_FUSED_HEAP_PIECES') == '0'

fn C.mincore(addr voidptr, len usize, vec &char) i32

// cx-core-code#309 piece 141 (heap_probe): g_fa_heap_probed counts the pages asked of the system
// (fused_heap_probe_test.v). fa_heap_probe_env_off (CX_FUSED_HEAP_PROBE=0) and
// g_fa_heap_probe_off (a test's): every page of the range is asked, as before (a measurement
// reads both).
__global g_fa_heap_probed = u64(0)
__global g_fa_heap_probe_off = false

const fa_heap_probe_env_off = os.getenv('CX_FUSED_HEAP_PROBE') == '0'

// fa_heap_probes — the pages of a big range that are asked, spread evenly over it
const fa_heap_probes = 32

// fa_heap_warm answers whether more than one in eight of the hardware pages of [lo, hi) are
// resident; none when the system does not say. The one mincore call over the whole range looked
// up every page of it on the main thread — 66 MB for q21's two groupings, 38 of its 336 samples
// in the query (30 sampled cold runs, cell box-p-cea55) — for an answer of one bit: a span the
// heap hands out again is resident throughout or, fresh from the system, nowhere. A range of
// more than fa_heap_probes pages is asked at that many, spread evenly, one page a call (piece
// 141). No byte depends on the answer: the range is one nothing has written.
fn fa_heap_warm(lo usize, hi usize, page usize) ?bool {
	$if macos {
		pages := (hi - lo) / page
		if fa_heap_probe_env_off || g_fa_heap_probe_off || pages <= usize(fa_heap_probes) {
			// a byte a system page (4 KB or more)
			slots := (hi - lo) / 4096
			vec := []u8{len: int(slots) + 1}
			if unsafe { C.mincore(voidptr(lo), hi - lo, &char(vec.data)) } != 0 {
				return none
			}
			mut res := usize(0)
			for b in vec {
				res += usize(b & 1)
			}
			stdatomic.add_u64(&g_fa_heap_probed, int(pages))
			return res * 8 > pages
		}
		vec := []u8{len: 8}
		mut res := usize(0)
		for k in 0 .. fa_heap_probes {
			at := lo + (pages * usize(k) / usize(fa_heap_probes)) * page
			if unsafe { C.mincore(voidptr(at), page, &char(vec.data)) } != 0 {
				return none
			}
			res += usize(vec[0] & 1)
		}
		stdatomic.add_u64(&g_fa_heap_probed, fa_heap_probes)
		return res * 8 > usize(fa_heap_probes)
	} $else {
		return none
	}
}

// fa_heap_pieces maps the whole hardware pages of [data, data + bytes) again in pieces when the
// range is big (fa_scratch_min; a test's g_fa_scratch_min) and its pages are not resident. The
// bytes of the range are not kept: the caller has written none.
fn fa_heap_pieces(data voidptr, bytes usize) {
	_ = fa_heap_pieces_ask(data, bytes)
}

// fa_heap_pieces_ask is fa_heap_pieces, answering whether it asked the system which of the
// range's pages are resident (fa_heap_warm; https://github.com/cx-home/cx-core-code/issues/270 slice 4a counts fa_scan's asks)
fn fa_heap_pieces_ask(data voidptr, bytes usize) bool {
	$if macos {
		if fa_heap_pieces_env_off || g_fa_heap_pieces_off || isnil(data) {
			return false
		}
		least := if g_fa_scratch_min > 0 { usize(g_fa_scratch_min) } else { usize(fa_scratch_min) }
		if bytes < least {
			return false
		}
		// 16 KB: arm64's hardware page, and a multiple of x86-64's
		page := usize(16384)
		lo := (usize(data) + page - 1) & ~(page - 1)
		hi := (usize(data) + bytes) & ~(page - 1)
		piece0 := if g_fa_scratch_min > 0 { usize(g_fa_scratch_min) } else { usize(fa_scratch_piece) }
		piece := (piece0 + page - 1) & ~(page - 1)
		if hi <= lo || hi - lo < 2 * piece {
			return false
		}
		// resident pages: more than one in eight and the range is warm (fa_heap_warm)
		warm := fa_heap_warm(lo, hi, page) or { return true }
		if warm {
			stdatomic.add_u64(&g_fa_heap_pieces_warm, 1)
			return true
		}
		mut at := lo
		for at < hi {
			m := if at + piece > hi { hi - at } else { piece }
			got := unsafe {
				C.mmap(voidptr(at), m, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON | C.MAP_FIXED,
					-1, 0)
			}
			if isize(got) == -1 {
				// the pages from here on stay the mapping they were
				break
			}
			at += m
		}
		stdatomic.add_u64(&g_fa_heap_pieces, 1)
		return true
	} $else {
		return false
	}
}
