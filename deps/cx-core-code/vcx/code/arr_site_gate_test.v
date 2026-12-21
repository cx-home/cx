module code

import cx
import os
import time

// arr_site_gate_test.v — https://github.com/cx-home/cx-core-code/issues/410
// (DESIGN-410, design-core402a): the walker answers an `arr-` name at its
// special head (eval_call_special_head → eval_arr_builtin) before any chain;
// a compiled def's call site did not. exec_call_bfn gave only a `map-` name
// to its family's stage (#373 / #384) and dispatch_call_fallback did the same
// for `map-` only (#388), so [$arr-sort $xs] in a def's body went to
// stdlib_builtin: no slot declares the `arr` family, so the chain asked every
// dispatcher (each one's entry page made resident — about 0.9 MB of code on
// the first call in a process) and answered nothing before the array family
// answered. g_br_every counts the entries into stdlib_builtin_chain_every and
// g_br_asked the dispatchers asked, while g_br_probe is on: 0 for an `arr-`
// name the array family answers. (`arr-slice`, named in the design, is no
// core name; `arr-subarray` stands in for it.)

fn asg_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('walk', 'walk${u}')
}

const asg_cases = [
	['arr-sort', '[\$arr-get [\$arr-sort \$xs] 1]', '1'],
	['arr-size', '[\$arr-size \$xs]', '2'],
	['arr-get', '[\$arr-get \$xs 1]', '2'],
	['arr-append', '[\$arr-size [\$arr-append \$xs 3]]', '3'],
	['arr-subarray', '[\$arr-size [\$arr-subarray \$xs 1 1]]', '1'],
]

// asg_run calls EXPR N times inside a compiled def (CX_NATIVE=0, as the
// design's read) and answers the sum, the chain entries and the dispatchers
// asked over the run
fn asg_run(expr string, n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := asg_u(
		'[?def walk (\$n \$xs) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s ${expr}]]]]]]\n' +
		'[\$walk ${n} [2, 1]]')
	g_native_try_off = true
	g_br_every = 0
	g_br_asked = 0
	g_br_probe = true
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_br_probe = false
	g_native_try_off = false
	return got.trim_space(), g_br_every, g_br_asked
}

// asg_walked answers EXPR on the walker (a top-level call: the special head)
fn asg_walked(expr string) string {
	caps_set_all()
	effects_trace_disable()
	got := eval_code('', '[?let [= \$xs [2, 1]] ${expr}]', 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space()
}

// asg_no_at drops an err's at='line:col' (the two programs place the call at
// different columns)
fn asg_no_at(s string) string {
	i := s.index(" at='") or { return s }
	rest := s[i + 5..]
	j := rest.index("'") or { return s }
	return s[..i] + rest[j + 1..]
}

fn test_a_compiled_arr_call_reaches_no_dispatch_chain() {
	for c in asg_cases {
		name, expr, one := c[0], c[1], c[2]
		asg_run(expr, 10)
		got, every, asked := asg_run(expr, 1000)
		assert got == '${one.int() * 1000}', '${name}: ${got}'
		assert every == 0, '${name}: 1,000 compiled calls entered stdlib_builtin_chain_every ${every} times, want 0'
		assert asked == 0, '${name}: 1,000 compiled calls asked ${asked} dispatchers, want 0'
	}
}

fn test_b_compiled_arr_answers_equal_the_walkers() {
	for c in asg_cases {
		name, expr, one := c[0], c[1], c[2]
		got, _, _ := asg_run(expr, 1)
		assert got == one, '${name}: compiled ${got}, want ${one}'
		assert asg_walked(expr) == one, '${name}: walked ${asg_walked(expr)}, want ${one}'
	}
	// an err operand: the compiled def answers what the walker answers
	for bad in ['[\$arr-sort 5]', '[\$arr-get \$xs 9]', '[\$arr-size]'] {
		prog := asg_u('[?def walk (\$xs) ${bad}]\n[\$walk [2, 1]]')
		g_native_try_off = true
		compiled := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
		g_native_try_off = false
		walked := asg_no_at(asg_walked(bad))
		got := asg_no_at(compiled.trim_space())
		assert got == walked, '${bad}: compiled ${got}\nwalked ${walked}'
	}
}

// the families the walker answers at its special head (eval_call_special_head:
// the higher-order words, meta-of, fp-, map-, arr-), each name put to
// dispatch_call_fallback — where a compiled call site's builtin goes — with
// the entries into stdlib_builtin_chain_every counted (#410 bar 3's census).
// Every arr- name but the five that apply a callable enters no chain; the
// table is written to $ASG_CENSUS when it is set.
const asg_census_names = ['filter', 'map', 'reduce', 'max-by', 'min-by', 'meta-of', 'fp-map',
	'fp-flat-map', 'fp-pure', 'fp-fold', 'fp-sequence', 'fp-traverse', 'map-get', 'map-put',
	'map-keys', 'map-values', 'map-entries', 'map-size', 'map-contains', 'map-entry', 'map-merge',
	'map-remove', 'map-for-each', 'arr-size', 'arr-get', 'arr-append', 'arr-head', 'arr-tail',
	'arr-last', 'arr-pop', 'arr-reverse', 'arr-subarray', 'arr-put', 'arr-remove',
	'arr-insert-before', 'arr-flatten', 'arr-join', 'arr-filter', 'arr-bisect-left',
	'arr-bisect-right', 'arr-for-each', 'arr-fold-left', 'arr-fold-right', 'arr-sort',
	'arr-combinations', 'arr-permutations', 'arr-k-permutations', 'arr-windows', 'arr-zip',
	'arr-partition-by']

fn test_d_census_of_the_special_head_families() {
	caps_set_all()
	effects_trace_disable()
	mut env := new_env()
	xs := cx.mk_array_node(cx.ArrayNode{
		items: [cx.mk_int(2), cx.mk_int(1)]
	})
	mut rows := []string{}
	for name in asg_census_names {
		g_br_every = 0
		g_br_asked = 0
		g_br_probe = true
		mut answer := 'none'
		if a := dispatch_call_fallback(name, [xs], mut env) {
			answer = if a.is_element() && is_err_value(a) { 'err' } else { 'value' }
		}
		g_br_probe = false
		rows << '${name}\tchain=${g_br_every}\tasked=${g_br_asked}\t${answer}'
		if name.starts_with('arr-')
			&& name !in ['arr-filter', 'arr-for-each', 'arr-fold-left', 'arr-fold-right', 'arr-partition-by'] {
			assert g_br_every == 0, '${name}: entered stdlib_builtin_chain_every ${g_br_every} times'
		}
	}
	p := os.getenv('ASG_CENSUS')
	if p != '' {
		os.write_file(p, rows.join('\n') + '\n') or { panic(err) }
	}
}
