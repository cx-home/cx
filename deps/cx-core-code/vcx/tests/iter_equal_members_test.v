module main

import cx
import code

// iter_equal_members_test.v — https://github.com/cx-home/cx-core-code/issues/403: two lazy
// sequences with equal members answered false under `=` when they were different iterators
// — a [?map] under [par] and a plain [?map] over one list, or two plain [?map]s — while each
// compared true against the list itself, so `=` was not transitive and disagreed with
// render and cx:canonical. Two iterators kept identity equality (code.md §6.7). Every
// value-equality consumer read the same way: `!=`, $eq, $distinct, $contains, a map or
// sequence holding them; and $sort ordered two of them by their string form, not member
// by member; `<` and $max refused an iterator even against a list.
//
// Now two iterators that are both bounded by a finite source compare as the Sequences they
// denote, as one iterator against a value already did, and order the same way under $sort,
// `<`, $min and $max.
// An unbounded iterator is never forced: two of them keep identity equality.
// Each case runs on the walker (an armed budget) and on the compiled tree.

const ie_let = "[?lib 'cx-stdlib/cx' as=c] [?let [= \$a [?map (1, 2, 3) [using [?fn (\$x) [* \$x 2]]] [par]]] [= \$b [?map (1, 2, 3) [using [?fn (\$x) [* \$x 2]]]]] [= \$b2 [?map (1, 2, 3) [using [?fn (\$x) [* \$x 2]]]]] [= \$f [?filter (2, 4, 6, 7) [using [?fn (\$x) [< \$x 7]]]]] [= \$t [?take 3 [?map [\$range 1 *] [using [?fn (\$x) [* \$x 2]]]]]] [= \$l (2, 4, 6)] "

fn ie_run(src string, walker bool) string {
	p := cx.parse_program(src) or { panic('parse failed: ${err}') }
	mut env := code.new_env()
	if walker {
		code.arm_eval_budget(mut env, 0, 0)
	}
	r := code.eval(p.body, mut env) or { panic('eval failed: ${err}') }
	return code.render_node_pub(r).trim_space()
}

fn test_two_iterators_with_equal_members_are_equal() {
	cases := [
		// the issue's case: [par] map against plain map, both orders; two plain maps
		['([= \$a \$b], [= \$b \$a], [= \$b \$b2], [= \$a \$l], [= \$b \$l])', '(true, true, true, true, true)'],
		// other lazy sources: a filter, a take over an unbounded range
		['([= \$a \$f], [= \$f \$t], [= \$t \$b])', '(true, true, true)'],
		// != and \$eq
		['([!= \$a \$b], [\$eq \$a \$b], [!= \$a [?map (1, 2) [using [?fn (\$x) [* \$x 2]]]]])', '(false, true, true)'],
		// unequal members stay unequal (length, value, order)
		['([= \$a [?map (1, 2) [using [?fn (\$x) [* \$x 2]]]]], [= \$a [?map (1, 2, 4) [using [?fn (\$x) [* \$x 2]]]]], [= \$a [?map (3, 2, 1) [using [?fn (\$x) [* \$x 2]]]]])', '(false, false, false)'],
		// nested: in a map, in a sequence, map key order
		['([= {k: \$a, j: 1} {j: 1, k: \$b}], [= (\$a, 1) (\$b, 1)], [= {k: (\$a)} {k: (\$f)}])', '(true, true, true)'],
		// membership and dedupe
		['([\$count [\$distinct (\$a, \$b, \$f)]], [\$contains (\$a) \$b])', '(1, true)'],
		// =, cx:canonical and render agree on the two
		['([= \$a \$b], [= [\$c:canonical \$a] [\$c:canonical \$b]], [= [?str "{\$a}"] [?str "{\$b}"]], [= [\$c:hash [?to-sequence \$a]] [\$c:hash [?to-sequence \$b]]])', '(true, true, true, true)'],
		// \$sort orders two lazy sequences member by member, as two lists
		['[\$sort ([?map (3, 1) [using [?fn (\$x) \$x]] [par]], [?map (1, 2) [using [?fn (\$x) \$x]]])]', '((1, 2), (3, 1))'],
		// <, \$max and \$min order two lazy sequences, or one and a list, member by member
		['([< \$a (3, 1)], [< (2, 4, 5) \$b], [> \$f [?map (1, 2) [using [?fn (\$x) \$x]]]], [\$max (\$a, [?map (3, 1) [using [?fn (\$x) \$x]]])], [\$min (\$a, \$t)])', '(true, true, true, (3, 1), (2, 4, 6))'],
		// an unbounded iterator is never forced: two keep identity equality; one is equal to itself
		['[?let [= \$u [\$range 1 *]] ([= \$u \$u], [= [\$range 1 *] [\$range 1 *]])]', '(true, false)'],
	]
	mut fails := []string{}
	for cs in cases {
		for walker in [true, false] {
			tier := if walker { 'walker' } else { 'compiled' }
			got := ie_run(ie_let + cs[0] + ']', walker)
			if got != cs[1] {
				fails << '${tier}: ${cs[0]} -> ${got} want ${cs[1]}'
			}
		}
	}
	for f in fails {
		eprintln('iter_equal_members FAIL ${f}')
	}
	assert fails.len == 0, '${fails.len} case(s) answer wrong'
}

// S2 (design-core403a, RULING DECIDE-1 01:10 ET 12-09) and
// https://github.com/cx-home/cx-core-code/issues/404: a comparison never reads a failed
// force as data, and never pulls from a single-use reader it would use up.
//   (a) a lazy sequence whose force fails, against a value or another failed one, under
//       `=`, `!=` and `$eq`: the force's own err (CXER0101), never true or false;
//   (b) a single-use reader already walked, against a value or another walked one: its
//       CXER0105, never a bool;
//   (c) two fresh single-use readers: `=` is false (identity, nothing read), and each
//       still counts its rows;
//   (d) `<`, `$min`, `$max` and `$sort` over a failed or single-use member answer as on
//       base cffb308d5 (the `at=` position aside).
const ie2_let = '[?let [= \$f [?fn (\$x) [/ 1 0]]] [= \$e [?map (1, 2) [using \$f]]] [= \$e2 [?map (3, 4) [using \$f]]] [= \$w [?test-single-use-iter 1 2 3 [walked]]] [= \$w2 [?test-single-use-iter 4 5 [walked]]] [= \$r1 [?test-single-use-iter 1 2 3]] [= \$r2 [?test-single-use-iter 1 2 3]] '

fn ie_strip_at(s string) string {
	mut out := s
	for {
		i := out.index(" at='") or { break }
		j := out.index_after("'", i + 5) or { break }
		out = out[..i] + out[j + 1..]
	}
	return out
}

fn test_a_failed_or_single_use_force_is_never_compared_as_data() {
	errs := [
		['[= \$e (1, 2)]', 'cx-err:CXER0101'],
		['[!= \$e (1, 2)]', 'cx-err:CXER0101'],
		['[\$eq \$e (1, 2)]', 'cx-err:CXER0101'],
		['[= (1, 2) \$e]', 'cx-err:CXER0101'],
		['[= \$e \$e2]', 'cx-err:CXER0101'],
		['[!= \$e \$e2]', 'cx-err:CXER0101'],
		['[\$eq \$e \$e2]', 'cx-err:CXER0101'],
		['[= \$w (1, 2, 3)]', 'cx-err:CXER0105'],
		['[!= \$w (1, 2, 3)]', 'cx-err:CXER0105'],
		['[\$eq \$w (1, 2, 3)]', 'cx-err:CXER0105'],
		['[= \$w \$w2]', 'cx-err:CXER0105'],
	]
	exact := [
		['([= \$r1 \$r2], [\$count \$r1], [\$count \$r2])', '(false, 3, 3)'],
		// (the eval API, with no program state, renders a failed lazy member in paren form;
		// the CLI renders it bare on base and fix alike — CLI case c15 of the box-p cells)
		['[\$sort (\$e, [?map (1, 2) [using [?fn (\$x) \$x]]])]', "(([err code=cx-err:CXER0101 message='division by zero']), (1, 2))"],
		['[< \$e (3, 1)]', "[err code=cx-err:CXER0100 message='[<] operand is not a single numeric scalar (got a non-scalar node); ordered comparison is strict — convert with [cast \$s :int] / [cast \$s :float]']"],
		['[\$max (\$e, (1, 2))]', "[err code=cx-err:CXER0100 message='\$max: a non-scalar node and a sequence have no order between them — \$max reads numbers, or strings (code-point order), or arrays / sequences (member by member), never a mix']"],
		['[\$min (\$r1, (1, 2))]', "[err code=cx-err:CXER0100 message='\$min: a non-scalar node and a sequence have no order between them — \$min reads numbers, or strings (code-point order), or arrays / sequences (member by member), never a mix']"],
		['[\$sort (\$r1, \$r2)]', '((1, 2, 3), (1, 2, 3))'],
	]
	mut fails := []string{}
	for walker in [true, false] {
		tier := if walker { 'walker' } else { 'compiled' }
		for cs in errs {
			got := ie_run(ie2_let + cs[0] + ']', walker)
			if !got.starts_with('[err code=${cs[1]} ') {
				fails << '${tier}: ${cs[0]} -> ${got} want err ${cs[1]}'
			}
		}
		// S3: cx:hash refuses BOTH lazy sequences, the [par] map and the plain one (an
		// iterator has no Tier-1 address); their hashes after [?to-sequence] are equal (row
		// 7 above)
		for h in ['[\$c:hash \$a]', '[\$c:hash \$b]'] {
			got := ie_run(ie_let + h + ']', walker)
			if !got.starts_with('[err code=cx-err:CXER4117 ') {
				fails << '${tier}: ${h} -> ${got} want err cx-err:CXER4117'
			}
		}
		for cs in exact {
			got := ie_strip_at(ie_run(ie2_let + cs[0] + ']', walker))
			if got != cs[1] {
				fails << '${tier}: ${cs[0]} -> ${got} want ${cs[1]}'
			}
		}
	}
	for f in fails {
		eprintln('iter_equal_members FAIL ${f}')
	}
	assert fails.len == 0, '${fails.len} S2 case(s) answer wrong'
}
