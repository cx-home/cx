module code

// map_put_set_fold_test.v — https://github.com/cx-home/cx-core-code/issues/375:
// a fold of `[$map:put $m $k true]` — the common spelling of a set — costs each
// put the same whatever the map's size. A map whose every member is bound to
// true lives in a set store (cx-core-data map_grow.v keyed / map_chunk_store.v
// chunked) that builds its entry list once per NODE, and every put answers a
// new node; map_native_put read entries() before its absence probe, so each put
// materialized the whole set: 190 us a put at 12,000 keys against ~1 us for any
// other value (pc56-w3, the cx-platform-connector#75 diff).
//   a — bytes allocated per put at 12,000 keys within 2x of those at 2,000,
//       and under 4 KB a put
//   b — the answers: the folded set holds every key once, bound to true, and
//       a put of a PRESENT key keeps the size (the in-place path)
import cx

fn mps_fold(n int) cx.Node {
	mut m := cx.mk_empty_map()
	for i in 0 .. n {
		m = map_native_put([m, cx.mk_string('k-${i}'), cx.mk_bool(true)])
	}
	return m
}

// mps_bytes_per_put — bytes allocated per put of 200 fresh keys onto `m`
fn mps_bytes_per_put(m_ cx.Node, tag string) u64 {
	mut m := m_
	before := gc_total_allocated()
	for i in 0 .. 200 {
		m = map_native_put([m, cx.mk_string('${tag}-${i}'), cx.mk_bool(true)])
	}
	return (gc_total_allocated() - before) / 200
}

fn test_a_a_true_put_costs_the_same_at_any_size() {
	small := mps_fold(2000)
	big := mps_fold(12000)
	b2 := mps_bytes_per_put(small, 's')
	b12 := mps_bytes_per_put(big, 'b')
	assert b12 < 4096 && b12 <= 2 * b2 + 512, 'a: a true put allocates ${b2} bytes at 2,000 keys and ${b12} at 12,000 (the set is copied per put)'
}

fn test_b_the_folded_set_answers_as_before() {
	m := mps_fold(3000)
	assert render_canonical(map_native_size([m])) == '3000', 'b: size'
	for i in [0, 1, 1499, 2999] {
		assert render_canonical(map_native_get([m, cx.mk_string('k-${i}')])) == 'true', 'b: get k-${i}'
	}
	assert render_canonical(map_native_contains([m, cx.mk_string('k-3000')])) == 'false', 'b: absent'
	again := map_native_put([m, cx.mk_string('k-7'), cx.mk_bool(true)])
	assert render_canonical(map_native_size([again])) == '3000', 'b: a present put grew the set'
	other := map_native_put([m, cx.mk_string('k-7'), cx.mk_int(5)])
	assert render_canonical(map_native_get([other, cx.mk_string('k-7')])) == '5', 'b: a present put did not replace'
	assert render_canonical(map_native_size([other])) == '3000', 'b: replace changed the size'
}
