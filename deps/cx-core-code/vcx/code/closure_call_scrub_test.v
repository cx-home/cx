module code

// closure_call_scrub_test.v — https://github.com/cx-home/cx-core-code/issues/469: a
// [?def] called once a page kept the whole previous page live (54 of 56 natural collections,
// https://github.com/cx-home/v/issues/125 proof read V12a). The holders were stale words in the
// frames each call re-enters (invoke_closure_l / invoke_closure_lx and the body's loop under
// them). The call's dead-stack scrub (scrub_point, cx-private#1924) ran inside
// invoke_closure_lx, under those frames, and cleared only what lies below them; it now runs in
// invoke_closure_l, in the frame above every frame the call will use, before they are opened.
// The census of the def-a-page program reads the page itself; this test reads where the scrub
// runs: the scrubs invoke_closure_l ran at a call's entry on its own mark (cx_scrub_call_n). Red: none.

// a page: pairs built by a def called per element, then a large array made after the last of
// those calls, as the journal's append-all makes its entries after the page was built. The
// page def is impure, as the row's page is, so each of its calls is the walker's.
const call_scrub_page = '[?def pair (\$i \$p) [\$i, \$p]] [?def page impure (\$p) [?let [= \$a [?for-array [in \$i [\$range 1 5000]] [yield [\$pair \$i \$p]]]] [= \$b [?for-array [in \$i [\$range 1 60000]] [yield [\$i, \$p]]]] [+ [\$count \$a] [\$count \$b]]]] '

fn test_a_def_call_scrubs_the_frames_it_will_open_from_the_callers_side() {
	caps_set_all()
	effects_trace_disable()
	c0 := C.cx_scrub_call_n()
	got := eval_code('', call_scrub_page + '[\$sum [?for-array [in \$p [\$range 1 4]] [yield [\$page \$p]]]]',
		'cx') or { 'ERR ${err.msg()}' }
	calls := C.cx_scrub_call_n() - c0
	assert got.trim_space() == '260000', got
	// pages 2-4 each open on the previous page's 60,000-pair array, allocated since the last
	// scrub: each call's entry scrub is due
	assert calls >= 3, '${calls} scrubs at a call entry from the caller\'s side for 4 page calls that each follow a page (cx-core-code#469: the frames a page call re-enters keep the last page)'
}
