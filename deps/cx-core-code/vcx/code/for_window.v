@[has_globals]
module code

import cx

// for_window.v — the [window] clause of [?for] (code.md §7.2a; cx-private#800
// member 3, #797: planar_algebra.md L98's reserved seam filled as a CLAUSE,
// never a head). An ANALYTIC window: every frame reaching the clause keeps
// its place in the flow and gains, for its window `$W`:
//
//   $W            its frame of rows — `[item …]` members of the group shape
//                 (§7.2 `$group`), so `$W/NAME` is the column and aggregates
//                 run over it unchanged ([$sum $W/amount]);
//   $W-row        its 1-based position in its partition's window order;
//   $W-rank       1 + the rows of its partition strictly before it in that
//                 order (peers share a rank, gaps follow);
//   $W-dense-rank 1 + the distinct keys before it (no gaps).
//
// The partition is [partition-by EXPR] (value equality, as [group-by]
// partitions; none ⇒ one partition), the window order [order-by KEY …] (the
// comprehension's own stable lexicographic key order, RULED: ORDK-1; none ⇒
// the partition in flow order, every row a peer), and the frame [rows LO HI]
// (row offsets from the current row, clamped to the partition; none ⇒ the
// whole partition). Window order never leaks into the flow: the frames leave
// in the order they arrived (the window defines its own order through its
// clauses, never by observing the ambient one — #797).
//
// ERR-TOTALITY: an err-valued partition key, order key, or binder value is
// the comprehension's err (as for [order-by] / [group-by], §7.2) — never a
// row dropped from a window.

// window_binders_prefix — the hidden binding a [window $W] barrier sets
// beside `$W` (the binder-name list its `[item …]` members carry), named per
// window so two windows never read each other's columns. A source program
// cannot spell it.
const window_binders_prefix = '__cx_window_binders__'

// window_binds_seen is set the first time a [window] barrier binds its hidden
// binder list (never cleared). Until then no frame holds one, so the path reads
// that ask window_has skip the name concatenation and the frame-chain lookup
// (cx-private#1935: every $x.path read paid both, 3 % of csv-aggregate).
__global window_binds_seen bool

fn window_has(e &MatchEnv, name string) bool {
	if !window_binds_seen {
		return false
	}
	if _ := e.bind_get(name) {
		return true
	}
	return false
}

// window_item builds one frame's `[item …]` member — the binder values as
// named children in clause order, an absent value contributing no child
// (#1083), exactly as a [group-by] member is built.
fn window_item(fr MatchEnv, binders []string) cx.Node {
	mut children := []cx.Node{}
	for b in binders {
		if v := fr.bind_get(b) {
			if is_absence_node(v) {
				continue
			}
			children << cx.mk_element(cx.Element{
				name:  b
				items: [v]
			})
		}
	}
	return cx.mk_element(cx.Element{
		name:  'item'
		items: children
	})
}

// window_partitions groups frame indices by the partition key, partitions in
// first-appearance order and each partition's frames in flow order.
fn window_partitions(c cx.ProgramForClause, flowed []MatchEnv) ![][]int {
	expr := c.expr or {
		mut all := []int{cap: flowed.len}
		for i in 0 .. flowed.len {
			all << i
		}
		return [all]
	}
	mut keys := []cx.Node{}
	mut parts := [][]int{}
	mut index_by_image := map[string]int{}
	mut exotic_seen := false
	for i, fr in flowed {
		mut fenv := fr
		key := eval_node(expr, mut fenv)!
		if is_err_value(key) {
			return mk_guard_passthrough(key)
		}
		mut found := -1
		mut img := ''
		mut fast := false
		if !exotic_seen {
			if im := group_key_fast_image(key) {
				img = im
				fast = true
				// read in place: a new key's missed read built an error value (cx-core-code#225)
				gi_at := unsafe { &int(index_by_image.value_ptr(img)) }
				if !isnil(gi_at) {
					gi := *gi_at
					found = gi
				}
			} else {
				exotic_seen = true
			}
		}
		if !fast {
			for ki, kk in keys {
				if nodes_equal(kk, key) {
					found = ki
					break
				}
			}
		}
		if found < 0 {
			keys << key
			parts << [i]
			if fast {
				index_by_image[img] = keys.len - 1
			}
		} else {
			parts[found] << i
		}
	}
	return parts
}

// for_window_apply runs one [window] barrier over the whole flowed frame set
// and answers the frames, in flow order, each carrying its window bindings.
fn for_window_apply(c cx.ProgramForClause, flowed []MatchEnv, binders []string) ![]MatchEnv {
	for fr in flowed {
		for b in binders {
			if bv := fr.bind_get(b) {
				if is_err_value(bv) {
					return mk_guard_passthrough(bv)
				}
			}
		}
	}
	name := c.bind
	mut out := []MatchEnv{len: flowed.len}
	descs := c.order_keys.map(it.direction == 'desc')
	binders_v := group_binders_value(binders)
	for part in window_partitions(c, flowed)! {
		// the window order: stable by the keys (flow order breaks full ties)
		mut keyed := []KeyedFrame{cap: part.len}
		for fi in part {
			mut fenv := flowed[fi]
			mut keys := []cx.Node{cap: c.order_keys.len + 1}
			for k in c.order_keys {
				kv := eval_node(k.expr, mut fenv)!
				if is_err_value(kv) {
					return mk_guard_passthrough(kv)
				}
				keys << kv
			}
			keyed << KeyedFrame{
				frame: flowed[fi]
				keys:  keys
			}
		}
		// KeyedFrame carries no index; sort a parallel permutation instead.
		mut order := []int{len: part.len, init: index}
		if c.order_keys.len > 0 {
			window_sort_perm(mut order, keyed, descs)
		}
		n := part.len
		items := order.map(window_item(keyed[it].frame, binders))
		mut rank := 1
		mut dense := 1
		for p, ki in order {
			if p > 0 && c.order_keys.len > 0 {
				prev := keyed[order[p - 1]]
				if keyed_lt(prev, keyed[ki], descs) {
					rank = p + 1
					dense++
				}
			}
			mut lo := 0
			mut hi := n - 1
			if c.window_rows {
				// cx-core-code#83: each bound is clamped to the partition in
				// i64 before it narrows to an index — `int` is 32-bit, and an
				// int64 offset at either extreme overflowed the sum
				if !c.window_lo_unbounded {
					lo = window_clamp_index(p, c.window_lo, n)
				}
				if !c.window_hi_unbounded {
					hi = window_clamp_index(p, c.window_hi, n)
				}
				if lo < 0 {
					lo = 0
				}
				if hi > n - 1 {
					hi = n - 1
				}
			}
			mut frame_items := []cx.Node{}
			if lo <= hi {
				frame_items = items[lo..hi + 1].clone()
			}
			mut fenv := keyed[ki].frame.clone_frame_sharing_closures()
			fenv.bind_set(name, cx.mk_element(cx.Element{
				name:  seq_marker_name
				items: frame_items
			}))
			window_binds_seen = true
			fenv.bind_set(window_binders_prefix + name, binders_v)
			fenv.bind_set('${name}-row', cx.mk_int(i64(p + 1)))
			fenv.bind_set('${name}-rank', cx.mk_int(i64(rank)))
			fenv.bind_set('${name}-dense-rank', cx.mk_int(i64(dense)))
			out[part[ki]] = fenv
		}
	}
	return out
}

// window_sort_perm sorts `perm` (indices into keyed) by the keys — stable
// (a merge sort; the right run wins only when strictly less), the same
// comparator [order-by] sorts with (keyed_lt, RULED: ORDK-1).
fn window_sort_perm(mut perm []int, keyed []KeyedFrame, descs []bool) {
	n := perm.len
	if n < 2 {
		return
	}
	mut buf := []int{len: n}
	mut width := 1
	for width < n {
		mut lo := 0
		for lo < n {
			mid := if lo + width < n { lo + width } else { n }
			hi := if lo + 2 * width < n { lo + 2 * width } else { n }
			mut i := lo
			mut j := mid
			mut k := lo
			for i < mid && j < hi {
				if keyed_lt(keyed[perm[j]], keyed[perm[i]], descs) {
					buf[k] = perm[j]
					j++
				} else {
					buf[k] = perm[i]
					i++
				}
				k++
			}
			for i < mid {
				buf[k] = perm[i]
				i++
				k++
			}
			for j < hi {
				buf[k] = perm[j]
				j++
				k++
			}
			lo = hi
		}
		for x in 0 .. n {
			perm[x] = buf[x]
		}
		width *= 2
	}
}

// window_clamp_index answers row p's frame bound p + off clamped to the
// partition's index range as a sentinel-safe index: below the first row it is
// -1, past the last row n (an empty side), else the row — computed without an
// i64 overflow at the literal's extremes (cx-core-code#83).
fn window_clamp_index(p int, off i64, n int) int {
	if off < -i64(n) - 1 {
		return -1
	}
	if off > i64(n) + 1 {
		return n
	}
	v := i64(p) + off
	if v < 0 {
		return if v < -1 { -1 } else { int(v) }
	}
	if v > i64(n) {
		return n
	}
	return int(v)
}
