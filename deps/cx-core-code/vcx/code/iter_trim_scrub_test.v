module code

import cx

// iter_trim_scrub_test.v — cx-private CRIT-1 (csv_bulk_200k peak RSS 17.6 -> 20.3 MB on
// every landing gate): a single reader's memo compaction (iter_trim_to) dropped the old
// backing with its 4,096 dead items still in it, and one stale conservative stack word
// into it (VGC_ROOTDIAG named a slot in the reader's closure-call frame) kept the whole
// prefix alive for the rest of the walk; the fix cleared the dropped backing's prefix.
// cx-examples#249: the compaction now drops no backing — the live tail moves to the front
// of the same backing, its capacity kept, so the next pulls append with no allocation
// (a fresh backing a trim plus its regrowth was ~96 B an item of garbage: k-nucleotide's
// windows). A slot vacated by the move is overwritten by the next pulls, so no dead item
// stays reachable past the next trim's worth of pulls (and V's vgc contract, cx #657,
// keeps a moved item's old copy until then). White-box: the backing the iterator held.

fn test_iter_trim_to_keeps_its_backing_and_moves_the_live_tail_to_the_front() {
	n := iter_trim_min + 5
	mut items := []cx.Node{cap: n}
	for i in 0 .. n {
		items << cx.mk_string('row-${i}')
	}
	mut it := cx.IteratorNode{
		source_kind: .iter_host_pull
		memo:        items
		trim:        true
	}
	old := it.memo.data
	cap0 := it.memo.cap
	idx := n - 1
	iter_trim_to(mut it, i64(idx))
	// the compaction ran: the item read is kept, everything below it is gone
	assert it.memo_base == i64(idx)
	assert it.memo.len == 1
	assert it.memo[0].string_value() == 'row-${idx}'
	// in the same backing, its capacity kept
	assert it.memo.data == old
	assert it.memo.cap == cap0
}

fn test_the_pulls_after_a_trim_append_with_no_allocation() {
	n := 2 * iter_trim_min
	mut pre := []cx.Node{cap: n}
	for i in 0 .. n {
		pre << cx.mk_string('row-${i}')
	}
	mut it := cx.IteratorNode{
		source_kind: .iter_host_pull
		memo:        []cx.Node{cap: n}
		trim:        true
	}
	// a reader reads item i and the memo is trimmed as it goes, eight rounds
	// of a full memo
	mut next := 0
	a0 := gc_thread_allocated()
	for _ in 0 .. 8 {
		for it.memo.len < n {
			it.memo << pre[next % n]
			next++
		}
		iter_trim_to(mut it, it.memo_base + i64(it.memo.len) - 1)
	}
	a := gc_thread_allocated() - a0
	assert it.memo_base == i64(next - 1)
	assert it.memo[0].string_value() == 'row-${(next - 1) % n}'
	// a fresh backing a trim was ~n x 24 B each time
	assert a < 4096, '${a} B over eight trims'
}

// below the threshold nothing is compacted and nothing is cleared
fn test_iter_trim_to_below_the_threshold_leaves_the_memo() {
	n := 100
	mut items := []cx.Node{cap: n}
	for i in 0 .. n {
		items << cx.mk_string('row-${i}')
	}
	mut it := cx.IteratorNode{
		source_kind: .iter_host_pull
		memo:        items
		trim:        true
	}
	iter_trim_to(mut it, i64(n - 1))
	assert it.memo_base == 0
	assert it.memo.len == n
	assert it.memo[0].string_value() == 'row-0'
}
