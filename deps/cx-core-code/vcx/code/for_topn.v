@[has_globals]
module code

import cx

// for_topn.v — https://github.com/cx-home/cx-core-code/issues/327: ORDER BY … LIMIT N in the
// buffered comprehension path. A [take N] / [drop M] / [limit N] written after the last
// [order-by] is applied to the result after the yield (apply_take_drop_post), so without a
// bound every sorted frame was yielded — 100,000 `[row …]` elements built to keep 3 — and the
// whole flow sorted where its first M+N frames would do. Each frame that reaches the leaf
// appends exactly one item, so yielding only the first M+N frames in order keeps the same items
// at the same `$_position`s; apply_take_drop_post then drops M and keeps N as before.
//
// g_for_topn_cut counts the frames not yielded (tests); g_for_topn_off = true is the full sort
// and the post-cut alone.
__global g_for_topn_cut = u64(0)
__global g_for_topn_off = false

// above this many kept frames the bounded insertion costs more than a full sort; the sort
// runs and the frames past the bound are still not yielded
const for_topn_select_max = 256

// for_topn_cap: the comprehension's frame bound from its counted clauses — -1 when a
// [take-while] / [drop-while] decides per item, a prefix consumer counts non-empty yields
// (cx-private#1859), or no [take] / [limit] is written
fn for_topn_cap(s ForLimitState) int {
	if g_for_topn_off || s.remaining < 0 || s.prefix_remaining >= 0 || s.takewhile_active
		|| s.dropwhile_active || s.early_takewhile {
		return -1
	}
	return s.remaining + s.drop_remaining
}

// for_topn_tail_cap: spec's bound for the frames of the barrier at `barrier` when every clause
// after it is a [take] / [drop] / [limit] of the whole comprehension; else -1
fn for_topn_tail_cap(clauses []cx.ProgramForClause, barrier int, spec YieldSpec) int {
	if spec.frame_cap < 0 || spec.pivot || spec.per_group {
		return -1
	}
	for j := barrier + 1; j < clauses.len; j++ {
		c := clauses[j]
		if c.per_group || !(c.kind == .take || c.kind == .drop || c.kind == .limit) {
			return -1
		}
	}
	return spec.frame_cap
}

// for_topn_frames: the first `cap` frames of keyed in the stable order sort_keyed_frames gives
// (keys, then flow order) — a bounded insertion while cap is small (an item later in the flow
// goes after the ones its keys tie), else the full sort cut at cap
fn for_topn_frames(mut keyed []KeyedFrame, cap int, descs []bool) []KeyedFrame {
	g_for_topn_cut += u64(keyed.len - cap)
	if cap > for_topn_select_max {
		sort_keyed_frames(mut keyed, descs)
		return keyed[..cap].clone()
	}
	mut top := []KeyedFrame{cap: cap + 1}
	if cap == 0 {
		return top
	}
	for kf in keyed {
		if top.len == cap && !keyed_lt(kf, top[cap - 1], descs) {
			continue
		}
		mut lo := 0
		mut hi := top.len
		for lo < hi {
			mid := (lo + hi) / 2
			if keyed_lt(kf, top[mid], descs) {
				hi = mid
			} else {
				lo = mid + 1
			}
		}
		top.insert(lo, kf)
		if top.len > cap {
			top.delete_last()
		}
	}
	return top
}
