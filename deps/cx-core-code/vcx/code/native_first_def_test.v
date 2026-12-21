@[has_globals]
module code

import cx

// native_first_def_test.v — https://github.com/cx-home/cx-core-code/issues/474
// (DESIGN-474 S1, issuecomment-7864350625). A bundled module def whose body is
//
//   [?let [= $q [$NATIVE p1 … pk C…]] [?if [= $q null] [then BODY] [else $q]]]
//
// over its own positional parameters (in order, each once, first) and reads of
// the module's own [?const]s, where NATIVE is a pack native declared by
// ring2_first_register (its `null` answer means it did nothing and wrote
// nothing), is a "native first" def: a call that binds its parameters
// positionally (all n, or n-1 with the literal default filled) is answered by
// the native through its direct dispatcher inside the def's narrowed
// capability set, and only a `null` runs the def's own path. Every other call
// — a label, a miscount, --strict, an err argument, the native's name a def of
// the module, a missing grant — answers exactly what the def's own path
// answers (g_fwd_native_off is that path).
//
// The fake `nfx` pack: `nfx-bound` is the native first (counts its calls,
// answers null for a record named `skip` before any effect, else guards the
// `write` capability and answers a text naming what it was handed);
// `nfx-slow` is BODY's own native (counts its calls).

__global (
	g_nfx_bound_calls u64
	g_nfx_slow_calls  u64
	g_nfx_ready       bool
	g_nfx_kept        []cx.Node
)

fn nfx_native(name string, args []cx.Node) ?cx.Node {
	if name == 'nfx-bound' {
		g_nfx_bound_calls++
		if args.len == 0 {
			return cx.mk_null()
		}
		rec := if args[0].is_element() { args[0].element().name } else { '?' }
		if rec == 'skip' {
			return cx.mk_null()
		}
		if d := cap_guard('write', 'nfx') {
			return d
		}
		mut parts := ['bound', rec, '${args.len}']
		for a in args[1..] {
			parts << render_node_pub(a)
		}
		return cx.mk_string(parts.join('|'))
	}
	if name == 'nfx-keep' {
		// keeps its argument array (no ring2_args_unkept_register): the core must
		// hand it a list of its own
		unsafe {
			g_nfx_kept = args
		}
		return cx.mk_string('kept|${args.len}')
	}
	if name == 'nfx-slow' {
		g_nfx_slow_calls++
		rec := if args.len > 0 && args[0].is_element() { args[0].element().name } else { '?' }
		return cx.mk_string('slow|${rec}|${args.len}')
	}
	return none
}

const nfx_src = "[?const nfx--pad \"P\"]
[?def emit scope=public impure [effects [read] [write]] [returns element] (\$record::element \$opts::map {})
  [?let [= \$q0 [\$nfx-bound \$record \$opts \$nfx--pad]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record \$opts]] [else \$q0]]]]
[?def emit-ro scope=public impure [effects [read]] (\$record \$opts::map {})
  [?let [= \$q0 [\$nfx-bound \$record \$opts]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record]] [else \$q0]]]]
[?def emit-one scope=public (\$record)
  [?let [= \$q0 [\$nfx-bound \$record]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record]] [else \$q0]]]]
[?def emit-pinned scope=public impure [effects [read] [write]] [requires-at stream=\"sku:88\" seq=1 hash=\"sha2-256:5ea2624a305d00e40d18a0b41adbd212d727f0910e8770c7411b886c1c4c7ec0\"] (\$record)
  [?let [= \$q0 [\$nfx-bound \$record]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record]] [else \$q0]]]]
[?def undo-emit scope=public impure [effects [read] [write]] (\$record) \"undone\"]
[?def emit-comp scope=public impure [effects [read] [write]] [compensates undo-emit] (\$record)
  [?let [= \$q0 [\$nfx-bound \$record]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record]] [else \$q0]]]]
[?def emit-keep scope=public (\$record \$opts::map {})
  [?let [= \$q0 [\$nfx-keep \$record \$opts \$nfx--pad]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record]] [else \$q0]]]]
[?def emit-other scope=public (\$record)
  [?let [= \$q0 [\$nfx-bound \$record]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record]] [else \$record]]]]
"

// nfx_shadow_src: the native's own name is a def of the module — the body's
// call is that def's, so the def is no native-first def
const nfx_shadow_src = "[?def nfx-bound scope=private (\$r) \"shadowed\"]
[?def emit scope=public (\$record)
  [?let [= \$q0 [\$nfx-bound \$record]]
    [?if [= \$q0 null] [then [\$nfx-slow \$record]] [else \$q0]]]]
"

fn nfx_setup() {
	caps_set_all()
	effects_trace_disable()
	g_nfirst_probe = true
	if g_nfx_ready {
		return
	}
	g_nfx_ready = true
	ring2_builtin_register(nfx_native, 'nfx')
	ring2_impure_register(['nfx-bound'])
	ring2_direct_register(['nfx-bound', 'nfx-keep'], nfx_native)
	ring2_first_register(['nfx-bound', 'nfx-keep'])
	// nfx-bound reads its arguments during the call and builds its answer of its
	// own (https://github.com/cx-home/cx-core-code/issues/474 S4c)
	ring2_args_unkept_register(['nfx-bound'])
	ring2_registry_seal()
	register_bundled_source('cx-platform/nfx', nfx_src) or { panic(err) }
	register_bundled_source('cx-platform/nfxshadow', nfx_shadow_src) or { panic(err) }
}

fn nfx_eval(prog string, off bool) string {
	g_fwd_native_off = off
	defer {
		g_fwd_native_off = false
	}
	return (eval_code('', "[?lib 'cx-platform/nfx' as=nfx]\n[?lib 'cx-platform/nfxshadow' as=nfs]\n" +
		prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

// nfx_same runs `prog` with the mechanism on and off and answers the on run's
// answer and native-first hits; the two answers must read the same
fn nfx_same(what string, prog string) (string, u64) {
	h0 := g_nfirst_hits
	on := nfx_eval(prog, false)
	hits := g_nfirst_hits - h0
	off := nfx_eval(prog, true)
	assert on == off, '${what}: native first answers ${on}, the def ${off}'
	return on, hits
}

fn test_a_native_first_def_call_is_answered_by_its_native() {
	nfx_setup()
	loop := "[\$count [?to-sequence [?for [in \$i [\$range 1 200]] [yield [\$nfx:emit [?element 'a']]]]]]"
	c0 := g_nfx_bound_calls
	s0 := g_nfirst_site[0]
	s1 := g_nfirst_site[1]
	got, hits := nfx_same('plain loop', loop)
	println('474 sites: a top-level [?for] yield of [\$nfx:emit REC] — walker eval_call ${g_nfirst_site[0] - s0}, invoke_closure_lx ${g_nfirst_site[1] - s1} of ${hits}')
	assert got == '200'
	assert hits == 200, '474: ${hits} of 200 [\$nfx:emit REC] calls answered by the native first'
	// on and off each called the native once a call
	assert g_nfx_bound_calls - c0 == 400
	one, h1 := nfx_same('one call', "[\$nfx:emit [?element 'a']]")
	assert one.contains("bound|a|3|"), one
	assert h1 == 1
	// the def's other shapes: no constant, one parameter, no effects
	ro, _ := nfx_same('emit-ro', "[\$nfx:emit-ro [?element 'b']]")
	assert ro.contains('E_CAP_DENIED') || ro.contains('CXER0271'), 'emit-ro (effects [read]) must refuse the write: ${ro}'
	o1, h2 := nfx_same('emit-one', "[\$nfx:emit-one [?element 'c']]")
	assert o1.contains('bound|c|1'), o1
	assert h2 == 1
	// the else arm answers something other than the native's answer: not the shape
	_, h3 := nfx_same('emit-other', "[\$nfx:emit-other [?element 'c']]")
	assert h3 == 0
}

// https://github.com/cx-home/cx-core-code/issues/474 S4b: in an effectful
// compiled run (the bar's [?for] yield loop: exec_call_d_eff) the native is
// asked before the def's entry — every call is answered at site 2 and none
// reaches invoke_closure_lx (red before S4b: all at site 1). The answers read
// the same with the mechanism on and off, and the native runs once a call.
fn test_an_effectful_run_asks_the_native_before_the_defs_entry() {
	nfx_setup()
	// the bar's shape (pc474-p1a's run-E1): a yield loop bound in a [?let]
	// whose record reads the clock runs as an effectful compiled run
	// (run_yield_kept -> exec_call_d_eff); a pure one is the walker's (site 0)
	loop := "[?lib 'cx-stdlib/time' as=time]\n[?let [= \$ps [?to-sequence [?for [in \$i [\$range 1 200]] [yield [\$nfx:emit [?element 'a' [?attr 'at' [\$time:format-rfc3339 [\$time:now]]]]]]]]] [\$count \$ps]]"
	c0 := g_nfx_bound_calls
	s0 := g_nfirst_site[0]
	s1 := g_nfirst_site[1]
	s2 := g_nfirst_site[2]
	h0 := g_nfirst_hits
	on := nfx_eval(loop, false)
	hits := g_nfirst_hits - h0
	at1 := g_nfirst_site[1] - s1
	at2 := g_nfirst_site[2] - s2
	println('474 S4b read: 200 calls in an effectful run: native first ${hits}, at the run (site 2) ${at2}, at invoke_closure_lx ${at1}, at the walker ${g_nfirst_site[0] - s0}')
	assert on == '200', on
	assert hits == 200, '${hits} of 200 calls answered by the native first'
	assert at2 == 200, '${at2} of 200 answered in the run before the def entry (site 2); ${at1} at invoke_closure_lx'
	assert at1 == 0, '${at1} calls entered the def (invoke_closure_lx) before the native answered'
	assert g_nfx_bound_calls - c0 == 200, 'the native ran ${g_nfx_bound_calls - c0} times for 200 calls'
	off := nfx_eval(loop, true)
	assert off == on, 'native first answers ${on}, the def ${off}'
	// a value the run keeps in a binding: answered the same way, and the log replays it
	kept := nfx_eval("[?let [= \$xs [?to-sequence [?for [in \$i [\$range 1 3]] [yield [\$nfx:emit [?element 'k']]]]]] [\$count \$xs]]", false)
	assert kept == '3', kept
}

fn test_a_native_first_def_answers_what_its_def_answers() {
	nfx_setup()
	rec := "[?element 'a']"
	cases := {
		'label':                 '[\$nfx:emit record=${rec}]'
		'last labelled':         '[\$nfx:emit ${rec} opts={}]'
		'too many':              '[\$nfx:emit ${rec} {} 3]'
		'too few':               '[\$nfx:emit]'
		'err argument':          '[\$nfx:emit [\$arr-size]]'
		'non-default last':      '[\$nfx:emit ${rec} {k: 1}]'
		'not a map last':        '[\$nfx:emit ${rec} 5]'
		'not an element':        '[\$nfx:emit 5]'
		'shadowed native':       '[\$nfs:emit ${rec}]'
		'loop of shadowed':      '[?for [in \$i [\$range 1 3]] [yield [\$nfs:emit ${rec}]]]'
		'in a def':              '[?def w (\$r) [\$nfx:emit \$r]] [\$w ${rec}]'
		'impure def in a loop':  '[?def w impure (\$r) [\$nfx:emit \$r]] [?for [in \$i [\$range 1 3]] [yield [\$w ${rec}]]]'
		'with-caps narrowed':    "[?with-caps [deny write] [\$nfx:emit ${rec}]]"
	}
	for what, prog in cases {
		nfx_same(what, prog)
	}
	// a labelled or miscounted call takes the def's path
	for what in ['label', 'last labelled', 'too many', 'too few', 'shadowed native'] {
		_, hits := nfx_same(what, cases[what])
		assert hits == 0, '${what}: ${hits} native-first answers'
	}
	// a non-default last argument is passed to the native as written
	nd, ndh := nfx_same('non-default last', cases['non-default last'])
	assert nd.contains("bound|a|3|") && nd.contains("k"), nd
	assert ndh == 1
}

// a [requires-at] command's admission pin (CXER4951 off a journal-bound
// commit) and a compensated command's pairing are its own path's: neither def
// is native first (core keeper read R1, issuecomment-7865909929)
fn test_a_pinned_or_compensated_command_is_not_native_first() {
	nfx_setup()
	pinned, ph := nfx_same('requires-at', "[\$nfx:emit-pinned [?element 'a']]")
	assert ph == 0, 'a [requires-at] command was answered native first ${ph} times'
	assert pinned.contains('CXER4951'), 'the pin was not checked: ${pinned}'
	_, chits := nfx_same('compensates', "[\$nfx:emit-comp [?element 'a']]")
	assert chits == 0, 'a compensated command was answered native first ${chits} times'
}

fn test_strict_takes_the_def_path() {
	nfx_setup()
	set_strict_mode_cli(true)
	defer {
		set_strict_mode_cli(false)
	}
	for prog in ["[\$nfx:emit [?element 'a']]", '[\$nfx:emit 5]', "[\$nfx:emit [?element 'a'] 5]"] {
		_, hits := nfx_same('strict ${prog}', prog)
		assert hits == 0, 'strict ${prog}: ${hits} native-first answers'
	}
}

fn test_a_missing_grant_refuses_alike() {
	nfx_setup()
	caps_set_list(['read']) or { panic(err) }
	defer {
		caps_set_all()
	}
	got, _ := nfx_same('no write grant', "[\$nfx:emit [?element 'a']]")
	assert got.contains('CXER0271'), got
	caps_set_empty()
	got2, _ := nfx_same('no grant', "[\$nfx:emit [?element 'a']]")
	assert got2.contains('CXER0271'), got2
}

fn test_a_null_answer_runs_the_body_once() {
	nfx_setup()
	b0 := g_nfx_bound_calls
	s0 := g_nfx_slow_calls
	h0 := g_nfirst_hits
	on := nfx_eval("[\$nfx:emit [?element 'skip']]", false)
	assert on == "'slow|skip|2'", on
	assert g_nfx_slow_calls - s0 == 1, 'the body ran ${g_nfx_slow_calls - s0} times'
	assert g_nfx_bound_calls - b0 <= 2, 'the native was called ${g_nfx_bound_calls - b0} times'
	assert g_nfirst_hits == h0
	off := nfx_eval("[\$nfx:emit [?element 'skip']]", true)
	assert on == off
}

// https://github.com/cx-home/cx-core-code/issues/474 S4c: a native-first call
// whose native keeps no argument array (ring2_args_unkept_register) hands it the
// arguments, the default and the constants in slots of the call's own frame — no
// list is built on the heap a call (red before S4c: one a call, 0.024-0.031 us of
// the bar's emit). A native that may keep its array still gets a list of its own,
// and the answers read the same with the mechanism on and off.
fn test_an_unkept_native_gets_no_heap_argument_list() {
	nfx_setup()
	walker := "[\$count [?to-sequence [?for [in \$i [\$range 1 200]] [yield [\$nfx:emit [?element 'a']]]]]]"
	run := "[?lib 'cx-stdlib/time' as=time]\n[?let [= \$ps [?to-sequence [?for [in \$i [\$range 1 200]] [yield [\$nfx:emit [?element 'a' [?attr 'at' [\$time:format-rfc3339 [\$time:now]]]]]]]]] [\$count \$ps]]"
	progs := {
		'walker loop':   walker
		'effectful run': run
	}
	for what, prog in progs {
		a0 := g_nfirst_heap_args
		h0 := g_nfirst_hits
		on := nfx_eval(prog, false)
		hits := g_nfirst_hits - h0
		heap := g_nfirst_heap_args - a0
		println('474 S4c read: ${what}: 200 [\$nfx:emit REC] calls, native first ${hits}, heap argument lists ${heap}')
		assert on == '200', on
		assert hits == 200, '${what}: ${hits} of 200 answered by the native first'
		assert heap == 0, '${what}: ${heap} heap argument lists for 200 calls of a native that keeps none'
		assert nfx_eval(prog, true) == on
	}
	// the native is handed the arguments, the filled default and the constant as before
	one, _ := nfx_same('one call', "[\$nfx:emit [?element 'a']]")
	assert one.contains('bound|a|3|') && one.contains('P'), one
	// a native that may keep its array: a heap list a call, intact after the call
	k0 := g_nfirst_heap_args
	kh0 := g_nfirst_hits
	kept := nfx_eval("[\$count [?to-sequence [?for [in \$i [\$range 1 200]] [yield [\$nfx:emit-keep [?element 'a']]]]]]", false)
	assert kept == '200', kept
	// emit-keep is pure: a pure def's loop is not asked native first on every
	// route; each call that is gets a heap list
	khits := g_nfirst_hits - kh0
	println('474 S4c read: 200 [\$nfx:emit-keep REC] calls (a native that may keep its array), native first ${khits}, heap argument lists ${g_nfirst_heap_args - k0}')
	assert khits > 0
	assert g_nfirst_heap_args - k0 == khits, '${g_nfirst_heap_args - k0} heap lists for ${khits} native-first calls of a native that may keep its array'
	last := nfx_eval("[\$nfx:emit-keep [?element 'last']]", false)
	assert last == "'kept|3'", last
	assert g_nfx_kept.len == 3 && g_nfx_kept[0].is_element() && g_nfx_kept[0].element().name == 'last'
}
