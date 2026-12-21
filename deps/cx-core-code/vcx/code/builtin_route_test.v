module code

import cx
import os

// builtin_route_test.v — https://github.com/cx-home/cx-core-code/issues/371
// design-core371a C1 + ADDENDUM B (P1 builtin-route): a builtin call asks only
// the stages that may answer its name, from the first call.
//   a — dispatchers asked a call <= the length of the name's route (1 for
//       str-length / str-contains / attr / count), with no warm-up
//   b — routing allocates nothing outside the answer
//   c — every stage, asked every builtin name its declaration does not cover,
//       answers none (generated from the declarations: a builtin added to a
//       stage without its declaration fails here, not in a user's program)
//   d — the core match's declared names are exactly invoke_builtin's arms
//   e — a shared name (ft-index-with-opts: the ft env arm with a tokenizer
//       closure, the env-free chain without) answers as the whole chain does,
//       in both shapes and both orders, from one site
//   f — a name registered after it was first called (and missed) is found

fn br_asked(name string, args []cx.Node, calls int) (cx.Node, f64) {
	mut env := new_env()
	g_br_asked = 0
	g_br_probe = true
	mut last := cx.mk_string('')
	for _ in 0 .. calls {
		last = dispatch_call_fallback(name, args, mut env) or { panic('${name}: no answer') }
	}
	g_br_probe = false
	return last, f64(g_br_asked) / f64(calls)
}

fn br_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: items
	})
}

fn br_show(n cx.Node) string {
	if n.is_int() {
		return n.int_value().str()
	}
	if n.is_bool() {
		return n.bool_value().str()
	}
	if n.is_string() {
		return n.string_value()
	}
	return n.str()
}

fn br_elem() cx.Node {
	return cx.mk_element(cx.Element{
		name:  'order'
		attrs: [cx.Attribute{
			name:  'k'
			value: cx.sv_of('v7')
		}]
	})
}

fn test_a_a_call_asks_only_the_stages_of_its_route() {
	caps_set_all()
	seq := br_seq([cx.mk_int(1), cx.mk_int(2), cx.mk_int(3)])
	cases := [
		['str-length', 'one stage: strings'],
		['str-contains', 'one stage: strings'],
		['attr', 'one stage: the core match'],
		['count', 'one stage: the core match'],
	]
	for c in cases {
		name := c[0]
		args := match name {
			'str-length' { [cx.mk_string('abcdef')] }
			'str-contains' { [cx.mk_string('abcdef'), cx.mk_string('cd')] }
			'attr' { [br_elem(), cx.mk_string('k')] }
			else { [seq] }
		}

		// from the first call: no warm-up before the count
		got, per := br_asked(name, args, 1000)
		want := match name {
			'str-length' { '6' }
			'str-contains' { 'true' }
			'attr' { 'v7' }
			else { '3' }
		}

		assert br_show(got) == want, '${name} answered ${br_show(got)}, want ${want}'
		assert per <= 1.0, '${name} asked ${per} dispatchers a call (${c[1]}), want <= 1'
	}
}

fn test_b_routing_allocates_nothing_outside_the_answer() {
	caps_set_all()
	mut env := new_env()
	args := [cx.mk_string('abcdef')]
	eargs := [br_elem(), cx.mk_string('k')]
	for _ in 0 .. 50 {
		dispatch_call_fallback('str-length', args, mut env) or { panic('str-length') }
		dispatch_call_fallback('attr', eargs, mut env) or { panic('attr') }
		strings_stdlib_builtin('str-length', args) or { panic('str-length direct') }
		invoke_builtin('attr', eargs) or { panic('attr direct') }
	}
	calls := 2000
	b0 := gc_total_allocated()
	for _ in 0 .. calls {
		strings_stdlib_builtin('str-length', args) or { panic('str-length direct') }
		invoke_builtin('attr', eargs) or { panic('attr direct') }
	}
	direct := gc_total_allocated() - b0
	b1 := gc_total_allocated()
	for _ in 0 .. calls {
		dispatch_call_fallback('str-length', args, mut env) or { panic('str-length') }
		dispatch_call_fallback('attr', eargs, mut env) or { panic('attr') }
	}
	routed := gc_total_allocated() - b1
	extra := if routed > direct { (routed - direct) / u64(calls) } else { u64(0) }
	assert extra == 0, 'dispatch allocated ${extra} bytes a call above the answer (routed ${routed}, direct ${direct} over ${calls} calls)'
}

// the stages of dispatch_call_fallback but the env-free chain (which is in
// every route), each called as dispatch_call_fallback calls it
fn br_stage_call(stage u32, name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if stage == br_core {
		return invoke_builtin_secret_aware(name, args)
	}
	if stage == br_ring2_env {
		return ring2_stdlib_builtin_env_main(name, args, mut env)
	}
	if stage == br_cx_mod {
		return cx_module_stdlib_builtin_env(name, args, mut env)
	}
	if stage == br_ft {
		return ft_stdlib_builtin_env(name, args, mut env)
	}
	if stage == br_log {
		$if !cx_no_pack_log ? {
			return log_stdlib_builtin_env(name, args, mut env)
		}
		return none
	}
	if stage == br_test {
		return test_stdlib_builtin_env(name, args, mut env)
	}
	if stage == br_validate {
		return validate_stdlib_builtin_env(name, args, mut env)
	}
	if stage == br_prof {
		return prof_stdlib_builtin_env(name, args, mut env)
	}
	if stage == br_io {
		return io_stdlib_builtin_env(name, args, mut env)
	}
	if stage == br_sched {
		$if !cx_no_pack_sched ? {
			return sched_stdlib_builtin_env(name, args, mut env)
		}
		return none
	}
	if stage == br_core_seq {
		return core_seq_builtin_env(name, args, mut env)
	}
	if stage == br_similar {
		return similar_stdlib_builtin_env(name, args, mut env)
	}
	if stage == br_table {
		return table_stdlib_builtin_env(name, args, mut env)
	}
	return none
}

fn br_corpus() []string {
	mut names := map[string]bool{}
	for n, _ in builtin_purity_rows_map() {
		names[n] = true
	}
	for n in builtin_route_core_names {
		names[n] = true
	}
	for n in ['ft-index-with-opts', 'cx:eval-tree', 'cx:serialize', 'cx:select', 'io-open',
		'io-update-file', 'register-schema', 'validate-against', 'enum-values', 'validate-shape',
		'any', 'every', 'sort', 'log-info', 'test-assert-throws', 'prof-time-fn', 'perf-count', 'sched-after',
		'table-pivot', 'bus-emit', 'map-get', 'map-contains', 'str-length', 'sql-exec', 'json-parse',
		'zzq-none'] {
		names[n] = true
	}
	mut out := names.keys()
	out.sort()
	return out
}

fn test_c_every_stage_answers_none_outside_its_declaration() {
	caps_set_all()
	mut env := new_env()
	shapes := [
		[]cx.Node{},
		[cx.mk_string('x')],
		[cx.mk_string('x'), cx.mk_string('y')],
		[cx.mk_int(1), cx.mk_int(2)],
		[br_seq([cx.mk_int(1), cx.mk_int(2)]), cx.mk_string('y')],
	]
	stages := [br_core, br_ring2_env, br_cx_mod, br_ft, br_log, br_test, br_validate, br_prof,
		br_io, br_sched, br_core_seq, br_similar, br_table]
	corpus := br_corpus()
	assert corpus.len > 300, 'the builtin corpus holds only ${corpus.len} names'
	mut wrong := []string{}
	for name in corpus {
		declared := builtin_route_stages(name)
		for st in stages {
			if declared & st != 0 {
				continue
			}
			for sh in shapes {
				if r := br_stage_call(st, name, sh, mut env) {
					wrong << '${br_stage_names[br_bit(st)]} answered ${name}/${sh.len} (${r.str()#[..60]}) outside its declaration'
					break
				}
			}
		}
	}
	assert wrong.len == 0, wrong.join('\n')
}

fn br_bit(st u32) int {
	for i in 0 .. 32 {
		if st == u32(1) << i {
			return i
		}
	}
	return 0
}

fn test_d_the_core_declaration_is_invoke_builtins_match() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'eval.v')) or { panic(err) }
	start := src.index('\nfn invoke_builtin(name string, args []cx.Node) ?cx.Node {') or {
		panic('invoke_builtin not found in eval.v')
	}
	body := src[start + 1..]
	end := body.index('\n}\n') or { panic('invoke_builtin has no end') }
	mut arms := []string{}
	for line in body[..end].split_into_lines() {
		t := line.trim_space()
		if !t.starts_with("'") || !t.ends_with('{') {
			continue
		}
		for part in t.all_before_last('{').split(',') {
			p := part.trim_space()
			if p.len > 2 && p.starts_with("'") && p.ends_with("'") {
				arms << p[1..p.len - 1]
			}
		}
	}
	mut want := arms.clone()
	want.sort()
	mut got := builtin_route_core_names.clone()
	got.sort()
	assert got == want, 'builtin_route_core_names differs from invoke_builtin arms: missing ${want.filter(it !in got)}, extra ${got.filter(it !in want)}'
}

fn test_e_a_shared_name_answers_as_the_whole_chain_in_both_shapes_and_orders() {
	caps_set_all()
	effects_trace_disable()
	tok := '{tokenizer: [?fn (\$text) ("alpha", "beta", "gamma")], stopwords: :none, stemmer: "none"}'
	plain := '{stopwords: :none, stemmer: "none"}'
	for order in [[tok, plain], [plain, tok]] {
		// one site ([\$ft:index-with-opts] inside q), each shape in turn, twice
		prog := "[?lib 'cx-stdlib/ft']\n" +
			'[?def q (\$o \$w) [\$ft:doc-ids [\$ft:search [\$ft:index-with-opts ([doc id="d1" "alpha-beta gamma"],) \$o] [\$ft:parse-query \$w] 10]]]\n' +
			'([\$q ${order[0]} "beta"], [\$q ${order[1]} "gamma"], [\$q ${order[0]} "beta"], [\$q ${order[1]} "gamma"])'
		g_br_off = true
		whole := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
		g_br_off = false
		routed := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
		assert !whole.starts_with('ERR'), whole
		assert routed == whole, 'routed ${routed} != whole chain ${whole}'
	}
	// and from one call site, the closure shape and the plain shape in turn
	mut env := new_env()
	docs := br_seq([
		cx.mk_element(cx.Element{
			name:  'doc'
			items: [cx.mk_string('alpha beta')]
		}),
	])
	opts := cx.mk_map([cx.mk_entry('stopwords', cx.mk_string('none'))])
	g_br_off = true
	w := dispatch_call_fallback('ft-index-with-opts', [docs, opts], mut env) or {
		panic('whole: none')
	}
	g_br_off = false
	r := dispatch_call_fallback('ft-index-with-opts', [docs, opts], mut env) or {
		panic('routed: none')
	}
	// (an index carries per-build state, so two builds are compared by what
	// answered them: the same kind of node, an [index] element both times)
	assert r.is_element() == w.is_element(), 'plain ft-index-with-opts: routed ${r.kind()} vs whole ${w.kind()}'
	if r.is_element() {
		assert r.element_head().name == w.element_head().name, 'plain ft-index-with-opts: routed [${r.element_head().name}] vs whole [${w.element_head().name}]'
	}
}

fn br_zzq_family(name string, args []cx.Node) ?cx.Node {
	if name == 'zzqreg-one' {
		return cx.mk_int(41)
	}
	return none
}

fn test_f_a_name_registered_after_its_first_call_is_found() {
	mut env := new_env()
	if _ := dispatch_call_fallback('zzqreg-one', [], mut env) {
		assert false, 'zzqreg-one answered before it was registered'
	}
	register_stdlib_builtin('zzqreg', br_zzq_family) or { panic(err) }
	r := dispatch_call_fallback('zzqreg-one', [], mut env) or {
		panic('zzqreg-one: none after registration')
	}
	assert r.int_value() == 41
}

// https://github.com/cx-home/cx-private/issues/2126: perf-count is an arm of prof's env match
// (prof_stdlib_builtin_env), so its route must ask the prof stage. A route that set the prof
// stage for 'prof-' names alone sent a built cx's [$perf:count …] past it: CXER0136 no callable
// "perf-count" (pp2126-p2a 22:31 ET 12-08), while code.eval_code's unrouted arm answered it.
fn test_f_perf_count_routes_to_the_prof_stage() {
	assert builtin_route_stages('perf-count') & br_prof != 0, 'perf-count route ${builtin_route_stages('perf-count')} lacks the prof stage'
}

// https://github.com/cx-home/cx-core-code/issues/383 P2: a routed call reads
// its family's slots from the route, not from stdlib_name_slots again (a map
// lookup of the family on every call, ~0.8 % of the 400k a--fast-valid loop),
// and puts the name to the product registry only when its family is
// registered (registered_stdlib_builtin cut the family out of the name and
// looked it up on every call, ~0.4 %)
fn test_g_a_routed_call_reads_no_family_lookup_and_no_registry_probe() {
	caps_set_all()
	mut env := new_env()
	cases := [
		['format-canonical', '[a k="v7"]'],
		['str-length', '6'],
	]
	for c in cases {
		name := c[0]
		args := if name == 'str-length' {
			[cx.mk_string('abcdef')]
		} else {
			[br_elem()]
		}
		// the first call computes and keeps the route
		first := dispatch_call_fallback(name, args, mut env) or { panic('${name}: no answer') }
		g_br_name_slots = 0
		g_br_reg_probes = 0
		g_br_probe = true
		mut last := first
		for _ in 0 .. 1000 {
			last = dispatch_call_fallback(name, args, mut env) or { panic('${name}: no answer') }
		}
		g_br_probe = false
		assert br_show(last) == br_show(first), '${name} answered ${br_show(last)} after its first call answered ${br_show(first)}'
		assert g_br_name_slots == 0, '${name}: ${g_br_name_slots} stdlib_name_slots lookups in 1000 routed calls, want 0'
		assert g_br_reg_probes == 0, '${name}: ${g_br_reg_probes} product-registry probes in 1000 routed calls (no family `${name.all_before('-')}` is registered), want 0'
	}
}

