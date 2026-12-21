module code

// for_topn_test.v — https://github.com/cx-home/cx-core-code/issues/327: in the buffered
// comprehension path a [take N] (with any [drop M] / [limit]) written after the last [order-by]
// was applied only after EVERY sorted frame had been yielded (apply_take_drop_post), so
// `[order-by $k desc] [take 3] [yield [row …]]` — SQL's ORDER BY … LIMIT 3 as the store's SQL
// facade writes it — built and sorted all 100,000 rows of cx-platform-store#93's join to keep 3
// (eval_yield_leaf ~35 % and sort_keyed_frames ~17 % of the statement, box-2 sample).
//
// When only [take] / [drop] / [limit] clauses follow the last [order-by], the comprehension now
// selects the first M+N frames in order (a bounded stable selection; a full sort when M+N is
// large) and yields only those. g_for_topn_cut counts the frames not yielded; g_for_topn_off
// = true restores the full sort + post-cut. Every answer below is the same bytes both ways: ties
// kept in flow order, drop + take, limit composed with take, $_position, a [where] after the
// order (no cut), a take past the end (no cut), a large take (the full-sort branch), a grouping
// ordered then taken.

fn topn_eval(prog string, off bool) (string, u64) {
	g_fused_force_off = true
	g_for_topn_off = off
	g_for_topn_cut = 0
	defer {
		g_fused_force_off = false
		g_for_topn_off = false
	}
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return got, g_for_topn_cut
}

const topn_src = '[?for [in \$i [\$range 1 2000]] [= \$k [% [* \$i 7919] 1000]]'

fn topn_same(prog string, want_cut u64) {
	on, cut := topn_eval(prog, false)
	off, cut_off := topn_eval(prog, true)
	assert !on.starts_with('ERR'), on
	assert on == off, 'on:\n${on}\noff:\n${off}'
	assert cut_off == 0, 'off cut ${cut_off}'
	assert cut == want_cut, 'cut ${cut}, want ${want_cut}'
}

fn test_a_take_after_the_order_yields_only_the_kept_frames_ties_in_flow_order() {
	topn_same('[?to-array ' + topn_src + ' [order-by \$k desc] [take 5] [yield {i: \$i, k: \$k}]]]',
		1995)
}

fn test_a_drop_and_a_take_after_the_order_keep_drop_plus_take_frames() {
	topn_same('[?to-array ' + topn_src +
		' [order-by \$k] [drop 3] [take 4] [yield {i: \$i, k: \$k, p: \$_position}]]]', 1993)
}

fn test_a_limit_composed_with_a_take_keeps_the_smaller() {
	topn_same('[?to-array ' + topn_src + ' [order-by \$k desc \$i] [limit 9] [take 6] [yield \$i]]]',
		1994)
}

fn test_two_keys_each_direction_with_a_where_before_the_order() {
	topn_same('[?to-array ' + topn_src +
		' [where [> \$k 500]] [order-by [% \$k 10] \$i desc] [take 7] [yield (\$i, \$k)]]]', 991)
}

fn test_a_where_after_the_order_is_not_cut() {
	topn_same('[?to-array ' + topn_src + ' [order-by \$k desc] [where [> \$i 3]] [take 5] [yield \$i]]]',
		0)
}

fn test_a_take_past_the_end_is_not_cut() {
	topn_same('[?to-array ' + topn_src + ' [order-by \$k] [take 5000] [yield \$i]]]', 0)
}

fn test_a_large_take_sorts_in_full_and_still_cuts_the_yield() {
	topn_same('[?to-array ' + topn_src + ' [order-by \$k desc] [drop 100] [take 600] [yield \$i]]]',
		1300)
}

fn test_a_grouping_ordered_then_taken_keeps_its_first_groups() {
	topn_same('[?to-array ' + topn_src +
		' [group-by [% \$k 50]] [order-by \$count desc \$key] [take 3] [yield {g: \$key, n: \$count}]]]',
		47)
}

fn test_a_take_zero_yields_nothing() {
	topn_same('[?to-array ' + topn_src + ' [order-by \$k] [take 0] [yield \$i]]]', 2000)
}

// cx-platform-store#93's shape: a [join] runs on the walker's pivot path (eval_for_comp_pivot),
// which builds its own limit state and yield spec
const topn_join = '[?let [= \$c [?for [in \$i [\$range 1 50]] [yield {id: \$i, g: [% \$i 7]}]]] [= \$os [?for [in \$i [\$range 1 2000]] [yield {id: \$i, cid: [+ 1 [% \$i 50]], t: [% [* \$i 7919] 1000]}]]] '

fn test_a_join_ordered_then_taken_yields_only_the_kept_frames() {
	topn_same(topn_join +
		'[?to-array [?for [in \$o \$os] [join \$c on [= \$o.cid \$j.id] as=j] [order-by \$o.t desc \$o.id] [take 3] [yield {id: \$o.id, g: \$j.g, t: \$o.t}]]]]',
		1997)
}

fn test_a_join_with_a_where_on_the_joined_side_then_drop_and_take() {
	topn_same(topn_join +
		'[?to-array [?for [in \$o \$os] [join \$c on [= \$o.cid \$j.id] as=j] [where [= \$j.g 3]] [order-by \$o.t] [drop 1] [take 2] [yield \$o.id]]]]',
		277)
}
