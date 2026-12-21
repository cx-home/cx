module code

// cx_select_steps_cache_test.v — https://github.com/cx-home/cx-core-code/issues/379:
// [$cx:select $r 'id'] cost ~23x the same static step `$r/id` (1.62 vs 0.07 us,
// pc56-w4's b6.cx): every call spliced the selector onto a fresh binding and
// ran the program parser over it. The parsed steps are now kept by selector
// text, so a call is the walk the static step runs plus the sequence wrap.
//   a — a one-name selector over a six-field record allocates no more a call
//       than the walk over pre-parsed steps (the static step's engine) + 256 B
//       (before: the parse, many KB a call)
//   b — over a corpus of selectors (names, attributes, descendants, predicates,
//       a computed predicate over a $var, malformed and non-path text), the
//       second and later calls answer exactly what the first call answered,
//       and a malformed selector stays an error every call
//   c — more distinct selectors than the table holds: every one still answers
//       its own result (the clear-when-full bound never serves a stale entry)
import cx

fn css_record() cx.Node {
	mut items := []cx.Node{}
	for f in [['id', 'rec-1'], ['name', 'A'], ['email', 'a@x.test'], ['amount', '3'],
		['updated_at', '2026-12-07T10:00:01Z'], ['region', 'us-west']] {
		items << cx.mk_element(cx.Element{
			name:  f[0]
			attrs: [cx.Attribute{
				name:  'k'
				value: cx.sv_of(f[0])
			}]
			items: [cx.mk_string(f[1])]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'record'
		items: items
	})
}

fn css_env() MatchEnv {
	mut sc := &Scope{}
	return MatchEnv{
		scope: sc
	}
}

// css_steps — the selector's steps parsed once, as cx:select's own parse does
fn css_steps(sel string) []cx.ProgramPathStep {
	prog := code_parse_program('\$__cxsel__/${sel}') or { panic(err.msg()) }
	b := prog.body as cx.ProgramBinding
	return b.path()
}

fn css_select(v cx.Node, sel string, mut env MatchEnv) cx.Node {
	return cx_mod_select([v, cx.mk_string(sel)], mut env)
}

fn test_a_one_name_select_costs_the_walk_not_a_parse() {
	rec := css_record()
	mut env := css_env()
	steps := css_steps('id')
	calls := 400
	// warm both paths once (the table entry, any lazy state of the walk)
	css_select(rec, 'id', mut env)
	walk_binding_path_seq(rec, steps, mut env, false) or { panic(err.msg()) }
	f0 := gc_thread_allocated()
	for _ in 0 .. calls {
		r := walk_binding_path_seq(rec, steps, mut env, false) or { panic(err.msg()) }
		_ = cx.mk_element(cx.Element{
			name:  seq_marker_name
			items: [r]
		})
	}
	floor := (gc_thread_allocated() - f0) / u64(calls)
	s0 := gc_thread_allocated()
	for _ in 0 .. calls {
		css_select(rec, 'id', mut env)
	}
	got := (gc_thread_allocated() - s0) / u64(calls)
	green := got <= floor + 256
	eprintln('CSS ROW a ${if green { 'GREEN' } else { 'RED' }} want <= ${floor + 256} B a call (walk floor ${floor} + 256), got ${got} B a call')
	assert green
}

fn test_b_cached_calls_answer_what_the_first_call_answered() {
	rec := css_record()
	mut env := css_env()
	env.bind_set('want', cx.mk_string('us-west'))
	sels := ['id', ' name ', '/region', '*', '@k', 'id/@k', '//region', 'region[. = "us-west"]',
		'*[@k = "email"]', 'region[. = \$want]', 'nosuch', '[', 'id[', '//', '1 +']
	for sel in sels {
		first := render_canonical(css_select(rec, sel, mut env))
		for i in 0 .. 3 {
			again := render_canonical(css_select(rec, sel, mut env))
			ok := again == first
			if !ok || i == 0 {
				eprintln('CSS ROW b ${if ok { 'GREEN' } else { 'RED' }} "${sel}" call ${i + 2}: want ${first}, got ${again}')
			}
			assert ok
		}
	}
}

fn test_c_more_selectors_than_the_table_holds() {
	mut items := []cx.Node{}
	n := 600 // over the table's bound (512)
	for i in 0 .. n {
		items << cx.mk_element(cx.Element{
			name:  'f${i}'
			items: [cx.mk_string('v${i}')]
		})
	}
	rec := cx.mk_element(cx.Element{
		name:  'wide'
		items: items
	})
	mut env := css_env()
	mut bad := 0
	for round in 0 .. 2 {
		for i in 0 .. n {
			got := render_canonical(css_select(rec, 'f${i}', mut env))
			if !got.contains('v${i}') || got.contains('v${i}0') {
				bad++
				if bad < 4 {
					eprintln('CSS ROW c RED round ${round} f${i}: got ${got}')
				}
			}
		}
	}
	eprintln('CSS ROW c ${if bad == 0 { 'GREEN' } else { 'RED' }} want every one of ${n} selectors x2 to answer its own field, ${bad} did not')
	assert bad == 0
}

// css_walk — cx:select's answer through the walk alone (the parsed steps and
// cx_mod_select's sequence normalization), the reference row d reads against
fn css_walk(v cx.Node, sel string, mut env MatchEnv) cx.Node {
	prog := code_parse_program('\$__cxsel__/${sel.trim_space()}') or {
		// a selector the parser refuses is cx:select's CXER4106
		return mk_err('cx-err:CXER4106', 'cx:select: malformed CXPath')
	}
	res := walk_binding_path_seq(v, (prog.body as cx.ProgramBinding).path(), mut env, false) or {
		return mk_err('cx-err:CXER4106', 'cx:select: ${err.msg()}')
	}
	if is_err_value(res) {
		return res
	}
	if res.is_element() {
		e := res.element()
		if e.name == '' || e.name == seq_marker_name {
			return cx.mk_element(cx.Element{ name: seq_marker_name, items: e.items })
		}
	}
	return cx.mk_element(cx.Element{ name: seq_marker_name, items: [res] })
}

// d — over built and parsed values (duplicate children, text and scalar items,
// attributes, nested same-name children, a sequence root, a document root, a
// labeled slot) and plain names (keyword-like ones included), cx:select
// answers exactly what the walk answers
fn test_d_one_name_select_answers_the_walk() {
	mut env := css_env()
	mut values := []cx.Node{}
	values << css_record()
	values << cx.codec_parse_node('cx', "[r [id 'rec-1'] [name 'A'] [id dup] 'txt' [n [id deep]] [true x] [null y] [text z] [node w] [a-b 1] [_u 2]]") or {
		panic(err.msg())
	}
	values << cx.codec_parse_node('cx', '[id 1] [id 2] [x 3]') or { panic(err.msg()) }
	values << cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: [css_record(), css_record()]
	})
	values << cx.mk_element(cx.Element{
		name:  'w'
		items: [
			cx.mk_element(cx.Element{
				name:  '${slot_child_prefix}id'
				items: [cx.mk_string('slot')]
			}),
		]
	})
	names := ['id', 'name', 'n', 'true', 'false', 'null', 'text', 'node', 'a-b', '_u', 'x', 'nosuch',
		'region', 'email', ' id ', 'and', 'or', 'div', 'mod', 'in', 'if', 'let']
	mut bad := 0
	for vi, v in values {
		for nm in names {
			w := css_walk(v, nm, mut env)
			g := css_select(v, nm, mut env)
			// an error is compared as an error (the walk's message is built
			// here, not cx:select's)
			want := if is_err_value(w) { 'error' } else { render_canonical(w) }
			got := if is_err_value(g) { 'error' } else { render_canonical(g) }
			if got != want {
				bad++
				eprintln('CSS ROW d RED value ${vi} "${nm}": walk ${want}, select ${got}')
			}
		}
	}
	eprintln('CSS ROW d ${if bad == 0 { 'GREEN' } else { 'RED' }} want select == walk on ${values.len} values x ${names.len} names, ${bad} differ')
	assert bad == 0
}

// e — a one-name select over a record allocates at most 256 B a call: the
// matched children and the sequence that holds them, no walk (before: the
// walk's focus lists, ancestors and resolved steps, ~570 B and up)
fn test_e_one_name_select_allocates_the_answer_only() {
	rec := css_record()
	mut env := css_env()
	calls := 400
	css_select(rec, 'id', mut env)
	s0 := gc_thread_allocated()
	for _ in 0 .. calls {
		css_select(rec, 'id', mut env)
	}
	got := (gc_thread_allocated() - s0) / u64(calls)
	green := got <= 256
	eprintln('CSS ROW e ${if green { 'GREEN' } else { 'RED' }} want <= 256 B a call, got ${got} B a call')
	assert green
}
