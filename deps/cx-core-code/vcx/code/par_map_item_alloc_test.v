module code

// par_map_item_alloc_test.v — https://github.com/cx-home/cx-examples/issues/249
// (spectral-norm 5500 interpreted: time 0.450 of Python 3.12, peak 18.36 MB
// against 13.33 MB = 1.377 on box-p, bar 1.05; x3, interp-tier-l 11-27, kit of
// cx-core-code b0044595, raw STREAMS-box-p/state/measure/itier/rd1.rc). After
// b0044595 the row of the game's times allocates nothing, and the program
// still handed the collector ~390 B a row: every one of them the [par] map's
// own — an index in a channel of n, a ParResult in a second channel of n and
// again in a received list of n, and a heap argument array an item (box-p
// itier/pb1.out: a map of a step that allocates nothing, 365-395 B an item
// under [par], n = 1,000 and 2,000). The workers take their indices from one
// atomic cursor and write each answer at its index.

fn pmi_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

const pmi_prog = "[?lib 'cx-stdlib/prof' as=prof]\n" +
	'[?def pmi-map (\$n) [\$count [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) [* 2 \$i]]] [par]]]]]\n' +
	'[?let [= \$w [\$pmi-map 2000]] [= \$s0 [\$prof:mem-snapshot]] [= \$c [\$pmi-map 20000]] [= \$s1 [\$prof:mem-snapshot]]\n' +
	'  [?str "{\$c} {[\$idiv [- \$s1@gc-bytes-allocated-total \$s0@gc-bytes-allocated-total] 20000]}"]]\n'

fn test_a_par_map_of_a_step_that_allocates_nothing_costs_its_answer_arrays() {
	got := pmi_eval(pmi_prog).trim("'\"")
	parts := got.split(' ')
	assert parts.len == 2 && parts[0] == '20000', 'answered ${got}'
	per := parts[1].int()
	// the items, the answers and [?to-array]'s copy are 32 B an item each
	assert per <= 200, 'a [par] map of 20,000 items handed the collector ${per} B an item (bound 200; 365-395 before)'
}

fn test_a_par_map_answers_in_source_order() {
	got := pmi_eval('[\$sum [?for [in (\$k, \$v) [?enumerate [?to-array [?map [\$range 1 5000] [using [?fn (\$i) [* 3 \$i]]] [par]]]]] [yield [?if [= \$v [* 3 \$k]] [then 1] [else 0]]]]]')
	assert got == '5000', 'answered ${got}'
}
