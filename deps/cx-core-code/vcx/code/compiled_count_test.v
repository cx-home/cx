module code

import cx

// compiled_count_test.v — https://github.com/cx-home/cx-core-code/issues/438
// (DESIGN-438 slice S2): a count runs the compiled tree, with the walker's
// step count. `[$perf:count …]` armed the step budget and every compiled path
// was taken only with none armed, so a counted tail-recursive def ran on the
// walker: 157 MB against about 9.5 MB on the tree for the issue's 300,000
// calls, 149 collections against 37.
//
// a — the issue's def runs on the tree inside a count (a tree run is counted,
//     and the count's bytes are at most a quarter of the walker's), with the
//     walker's steps (12 a call + 7).
// b — step parity: every program here (the issue's two defs, the rows of
//     perf/budget.cxd and perf/growth.cxd a test can run without a server,
//     and one def for each node kind a count takes the tree for) answers the
//     same steps and the same value inside a count as the walker does
//     (g_perf_count_walker: the count before S2).
//
// RED on 3043b7e71: a counts no tree run (the walker answers the count).

fn cc_run(prog string, walker bool) string {
	caps_set_all()
	g_perf_count_walker = walker
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_perf_count_walker = false
	return got.trim_space()
}

// cc_attr reads `name=<digits>` off a perf-count answer (-1: none)
fn cc_attr(out string, name string) i64 {
	i := out.index('${name}=') or { return -1 }
	mut j := i + name.len + 1
	mut k := j
	for k < out.len && out[k] >= `0` && out[k] <= `9` {
		k++
	}
	if k == j {
		return -1
	}
	return out[j..k].i64()
}

// cc_value: the answer's [value …] part, an inner count's bytes and
// instructions left out (they are the tree's, or the walker's)
fn cc_value(out string) string {
	i := out.index('[value') or { return out }
	mut v := out[i..]
	for name in ['bytes', 'instructions'] {
		for {
			j := v.index(' ${name}=') or { break }
			mut k := j + name.len + 2
			for k < v.len && v[k] >= `0` && v[k] <= `9` {
				k++
			}
			v = v[..j] + v[k..]
		}
	}
	return v
}

const cc_tail_def = '[?def tl pure (\$i \$n \$a) [?if [> \$i \$n] [then \$a] [else [\$tl [+ \$i 1] \$n [+ \$a [\$str-length [\$string \$i]]]]]]]'

fn test_a_a_counted_tail_def_runs_on_the_tree() {
	n := 30000
	prog := "[?lib 'cx-stdlib/perf']\n${cc_tail_def}\n[out [\$perf:count [?fn () [\$tl 1 ${n} 0]]]]"
	walker := cc_run(prog, true)
	r0 := compiled_def_runs()
	tree := cc_run(prog, false)
	runs := compiled_def_runs() - r0
	ws := cc_attr(walker, 'steps')
	ts := cc_attr(tree, 'steps')
	wb := cc_attr(walker, 'bytes')
	tb := cc_attr(tree, 'bytes')
	eprintln('[count-tree a] tree runs ${runs} steps walker ${ws} tree ${ts} (expected ${12 * n + 7}) bytes walker ${wb} tree ${tb}')
	assert ws == i64(12 * n + 7), walker
	assert ts == ws, 'steps on the tree ${ts} against the walker ${ws}: ${tree}'
	assert cc_value(tree) == cc_value(walker)
	assert runs >= 1, 'no tree run inside the count'
	assert tb * 4 <= wb, 'bytes inside the count ${tb} against the walker ${wb}'
}

struct CcProg {
	name string
	src  string
}

const cc_progs = [
	CcProg{'b-count-tail', "[?lib 'cx-stdlib/perf']\n${cc_tail_def}\n[out [\$perf:count [?fn () [\$tl 1 3000 0]]]]"},
	CcProg{'budget perf count', "[?lib 'cx-stdlib/perf' as=p]\n[out [\$p:count [?fn () [\$p:count [?fn () [\$range 1 1000]]]]]]"},
	CcProg{'growth perf count', "[?lib 'cx-stdlib/perf']\n[out [\$perf:count [?fn () [?let [= \$f [?fn (\$n) [\$perf:count [?fn () [\$count [?for-array [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]]]] [\$f 200]]]]]"},
	CcProg{'tail-walk-built-sequence', "[?lib 'cx-stdlib/perf']\n[?def gw-walk pure (\$xs \$n) [?if [= [\$count \$xs] 0] [then \$n] [else [\$gw-walk [\$tail \$xs] [+ \$n [\$first \$xs]]]]]]\n[out [\$perf:count [?fn () [\$gw-walk [\$range 1 400] 0]]]]"},
	CcProg{'tail-walk-json-array', "[?lib 'cx-stdlib/perf']\n[?lib 'cx-stdlib/strings' as=strings] [?lib 'cx-stdlib/json' as=json] [?def gw-walk pure (\$xs \$n) [?if [= [\$count \$xs] 0] [then \$n] [else [\$gw-walk [\$tail \$xs] [+ \$n [\$first \$xs]]]]]]\n[out [\$perf:count [?fn () [\$gw-walk [\$json:parse [\$concat '[' [\$strings:join [?to-sequence [?for [in \$i [\$range 1 400]] [yield [\$string \$i]]]] ','] ']']] 0]]]]"},
	CcProg{'tail-walk-parsed-cx-sequence', "[?lib 'cx-stdlib/perf']\n[?lib 'cx-stdlib/strings' as=strings] [?lib 'cx-stdlib/cx' as=cx] [?def gw-walk pure (\$xs \$n) [?if [= [\$count \$xs] 0] [then \$n] [else [\$gw-walk [\$tail \$xs] [+ \$n [\$first \$xs]]]]]]\n[out [\$perf:count [?fn () [\$gw-walk [\$cx:parse [\$concat '(' [\$strings:join [?to-sequence [?for [in \$i [\$range 1 400]] [yield [\$string \$i]]]] ', '] ')']] 0]]]]"},
	CcProg{'splice-first-accumulator', "[?lib 'cx-stdlib/perf']\n[?def gw-build pure (\$i \$n \$acc) [?if [> \$i \$n] [then \$acc] [else [\$gw-build [+ \$i 1] \$n ([?splice \$acc], \$i)]]]]\n[out [\$perf:count [?fn () [\$count [\$gw-build 1 400 ()]]]]]"},
	CcProg{'map-put-accumulator', "[?lib 'cx-stdlib/perf']\n[?def gw-map pure (\$i \$n \$acc) [?if [> \$i \$n] [then \$acc] [else [\$gw-map [+ \$i 1] \$n [\$map-put \$acc [\$string \$i] \$i]]]]]\n[out [\$perf:count [?fn () [\$count [\$gw-map 1 400 {}]]]]]"},
	// one def a node kind: a let, and / or / not in a tail position and not,
	// a match, a cast, %, a call of another def not in a tail position, a
	// wlit call not in a tail position
	CcProg{'kinds let logic', "[?lib 'cx-stdlib/perf']\n[?def kl pure (\$i \$n \$a) [?let [= \$j [+ \$i 1]] [= \$b [% \$i 3]] [?if [or [> \$i \$n] [and [= \$b 7] [not [= \$i 0]]]] [then \$a] [else [\$kl \$j \$n [+ \$a \$b]]]]]]\n[out [\$perf:count [?fn () [\$kl 1 500 0]]]]"},
	CcProg{'kinds logic tail', "[?lib 'cx-stdlib/perf']\n[?def ev pure (\$i) [or [= \$i 0] [and [> \$i 1] [\$ev [- \$i 2]]]]]\n[out [\$perf:count [?fn () [\$ev 400]]]]"},
	CcProg{'kinds match', "[?lib 'cx-stdlib/perf']\n[?def km pure (\$i \$n \$a) [?match [% \$i 4] [case 0 [?if [> \$i \$n] [then \$a] [else [\$km [+ \$i 1] \$n [+ \$a 1]]]]] [case 1 [\$km [+ \$i 1] \$n [+ \$a 5]]] [else [?if [> \$i \$n] [then \$a] [else [\$km [+ \$i 1] \$n [+ \$a 2]]]]]]]\n[out [\$perf:count [?fn () [\$km 1 300 0]]]]"},
	CcProg{'kinds cast call', "[?lib 'cx-stdlib/perf']\n[?def sq pure (\$x) [* \$x \$x]]\n[?def kc pure (\$i \$n \$a) [?if [> \$i \$n] [then [cast \$a :float]] [else [\$kc [+ \$i 1] \$n [+ \$a [\$sq [\$str-length [\$string \$i]]]]]]]]\n[out [\$perf:count [?fn () [\$kc 1 400 0]]]]"},
]

fn test_b_steps_inside_a_count_are_the_walkers() {
	mut bad := []string{}
	for p in cc_progs {
		walker := cc_run(p.src, true)
		tree := cc_run(p.src, false)
		ws := cc_attr(walker, 'steps')
		ts := cc_attr(tree, 'steps')
		eprintln('[count-tree b] ${p.name}: steps walker ${ws} tree ${ts} bytes walker ${cc_attr(walker,
			'bytes')} tree ${cc_attr(tree, 'bytes')}')
		if ws < 0 || ts != ws || cc_value(tree) != cc_value(walker) {
			bad << '${p.name}: walker ${walker} tree ${tree}'
		}
	}
	assert bad.len == 0, bad.join('\n')
}

// c — the bar's first row in this process: the issue's def at its own size
// (300,000 calls) takes at most 1.2x the collections inside a count that the
// same call takes without one (149 against 37 in a cx before S2)
fn test_c_collections_inside_a_count_are_the_calls_own() {
	plain := "${cc_tail_def}\n[out [\$tl 1 300000 0]]"
	counted := "[?lib 'cx-stdlib/perf']\n${cc_tail_def}\n[out [\$perf:count [?fn () [\$tl 1 300000 0]]]]"
	_ := cc_run(plain, false)
	g0 := gc_cycles()
	_ := cc_run(plain, false)
	g1 := gc_cycles()
	out := cc_run(counted, false)
	g2 := gc_cycles()
	walker := cc_run(counted, true)
	g3 := gc_cycles()
	np := g1 - g0
	nc := g2 - g1
	eprintln('[count-tree c] collections: no count ${np}, inside a count ${nc}, inside a count on the walker ${g3 - g2}; steps ${cc_attr(out,
		'steps')} walker ${cc_attr(walker, 'steps')}')
	assert cc_attr(out, 'steps') == 3600007
	assert nc * 10 <= np * 12 + 10, 'collections inside a count ${nc} against ${np} without'
}

// d — https://github.com/cx-home/cx-core-code/issues/442: the native tier's
// note of a def's answer (native_note: the answer's shape, read once a def at
// the end of its first tree run) is not taken inside a count. S2 let a count
// run the tree and left the note on: the budget row stdlib/perf.cx:count read
// 207,936 bytes against 29,580 with CX_NATIVE=0 (about 178 bytes an item of
// the 1,000-item answer; nothing past native_note_items_max). The count reads
// the same bytes with the tier on and off, and the def's first run outside a
// count takes the note.
//
// RED on a267d886c: the def is noted inside the count, and the tier-on count
// reads about 7x the tier-off bytes.
fn test_d_a_count_takes_no_native_note() {
	if native_off {
		// CX_NATIVE=0: the tier is off for the process, there is no note to read
		return
	}
	p := cx.parse_program('[\$range 1 1000]') or { panic('parse failed: ${err}') }
	mut ds := &Scope{}
	cd := compile_def([]string{}, []ParamSpec{}, p.body, ds)
	assert !isnil(cd) && !isnil(cd.root), 'the body did not compile'
	assert cd.cexact, 'a count would not take the tree for this def'
	caps_set_all()
	was := native_try_off_set(false)
	defer {
		native_try_off_set(was)
	}
	cap := map[string]cx.Node{}
	mut env := MatchEnv{
		scope: ds
		state: &ProgramState{}
	}
	env.eval_budget = &EvalBudget{
		count_only: true
	}
	r0 := compiled_def_runs()
	v := run_compiled(cd, ds, &cap, []cx.Node{}, mut env) or { cx.mk_string('BAIL') }
	assert compiled_def_runs() - r0 == 1, 'the counted call did not run on the tree: ${render_canonical(v).limit(40)}'
	assert !cd.native.rtried, 'the counted run noted the answer for the native tier (native_note inside a count)'
	env.eval_budget = unsafe { nil }
	_ := run_compiled(cd, ds, &cap, []cx.Node{}, mut env) or { cx.mk_string('BAIL') }
	assert cd.native.rtried, 'the first run outside a count did not note the answer'
	// the row's body, a fresh [?fn] each read: bytes with the tier on against off
	prog := "[?lib 'cx-stdlib/perf']\n[out [\$perf:count [?fn () [\$range 1 1000]]]]"
	on := cc_attr(cc_run(prog, false), 'bytes')
	native_try_off_set(true)
	off := cc_attr(cc_run(prog, false), 'bytes')
	native_try_off_set(false)
	eprintln('[count-tree d] bytes inside a count: native on ${on}, off ${off}')
	assert on > 0 && off > 0
	assert on * 100 <= off * 101, 'a count with the native tier on reads ${on} bytes against ${off} with it off'
}
