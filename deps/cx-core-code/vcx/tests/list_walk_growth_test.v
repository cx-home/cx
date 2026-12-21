module main

import cx
import code

// list_walk_growth_test.v — https://github.com/cx-home/cx-private/issues/2167 (piece 5 of
// https://github.com/cx-home/cx-private/issues/2126): a def that walks a list by passing
// [$tail $xs] to itself, or builds its answer by splicing what it has built into a new
// sequence, did work that grew with the square of the list: $tail copied the rest of the
// list every step and a splice copied everything built so far. cx-platform-store#161
// measured audit.cx's a--order at 7.1 to 7.5x bytes for each doubling.
//
// $tail now answers a view of the list it was given (no member copied), and a splice of a
// sequence as a literal's FIRST member, when the literal is the newest growth of that
// sequence's buffer, appends in place (the older value keeps its own length; a second
// growth of the same older value copies). Each shape runs at 1,000 / 2,000 / 4,000 items,
// on the walker (an armed, unbounded evaluation budget: its steps are exact) and on the
// compiled tree, and each doubling must cost 2.2x or less in steps and in bytes allocated.
// The accumulator shapes of sync.cx's s--diff-run ([?splice $acc], [?splice $new]) and
// connector.cx's (([?splice $acc], $v), $p) pair are among them.

const lw_defs = '[?def lw-walk ($xs $n) [?if [= [\$count \$xs] 0] [then \$n] [else [\$lw-walk [\$tail \$xs] [+ \$n [\$first \$xs]]]]]]
[?def lw-build ($i $n $acc) [?if [> \$i \$n] [then \$acc] [else [\$lw-build [+ \$i 1] \$n ([?splice \$acc], \$i)]]]]
[?def lw-build2 ($i $n $acc) [?if [> \$i \$n] [then \$acc] [else [\$lw-build2 [+ \$i 1] \$n ([?splice \$acc], [?splice ([\$str \$i], \$i)])]]]]
[?def lw-grow ($b $i) [?let [= \$s ([?splice \$b], [+ 1000 \$i])] [- [\$last \$s] [\$count \$s]]]]
[?def lw-want ($i) [- [+ 1000 \$i] 21]]
[?def lw-drop ($xs $k) [?if [< \$k 1] [then \$xs] [else [\$lw-drop [\$tail \$xs] [- \$k 1]]]]]
[?def lw-held (\$n) [\$count ([?splice [?to-sequence [\$range 1 \$n]]], [?splice [?to-sequence [?for [in \$i [\$range 1 40000]] [yield [\$str [* \$i 7]]]]]])]]
[?def lw-pair ($xs $acc $p) [?if [= [\$count \$xs] 0] [then (\$acc, \$p)] [else [\$lw-pair [\$tail \$xs] ([?splice \$acc], [* [\$first \$xs] 2]) [+ \$p 1]]]]]
'

struct LwShape {
	name string
	call string // with {n} for the size
	want string // the answer at n, with {n} / {sum} / {twice}
}

fn lw_shapes() []LwShape {
	return [
		LwShape{'tail walk', '[\$lw-walk [\$range 1 {n}] 0]', '{sum}'},
		LwShape{'splice build', '[\$count [\$lw-build 1 {n} ()]]', '{n}'},
		LwShape{'splice accumulator', '[\$count [\$lw-build2 1 {n} ()]]', '{twice}'},
		LwShape{'tail walk + splice pair', '[?let [= \$r [\$lw-pair [\$range 1 {n}] () 0]] [\$count [\$first \$r]]]', '{n}'},
	]
}

fn lw_fill(s string, n int) string {
	return s.replace('{n}', '${n}').replace('{sum}', '${i64(n) * (n + 1) / 2}').replace('{twice}',
		'${2 * n}')
}

struct LwRead {
	steps u64
	bytes i64
	ans   string
}

// lw_run evaluates the program once and answers its steps (walker only: an armed budget
// counts eval_node entries) and the bytes allocated (least of three).
fn lw_run(src string, walker bool) LwRead {
	mut best := i64(-1)
	mut steps := u64(0)
	mut ans := ''
	for _ in 0 .. 3 {
		gc_collect()
		p := cx.parse_program(src) or { panic('parse failed: ${err}') }
		mut env := code.new_env()
		mut b := &code.EvalBudget(unsafe { nil })
		if walker {
			b = code.arm_eval_budget(mut env, 0, 0)
		}
		a0 := gc_total_allocated()
		r := code.eval(p.body, mut env) or { panic('eval failed: ${err}') }
		d := i64(gc_total_allocated()) - i64(a0)
		ans = code.render_node_pub(r)
		if walker {
			steps = b.steps
		}
		if best < 0 || d < best {
			best = d
		}
	}
	return LwRead{steps, best, ans}
}

fn lw_ratio(a f64, b f64) f64 {
	return if a <= 0 { 0.0 } else { b / a }
}

fn test_tail_walk_and_splice_build_grow_linearly() {
	sizes := [1000, 2000, 4000]
	mut fails := []string{}
	for sh in lw_shapes() {
		for walker in [true, false] {
			tier := if walker { 'walker' } else { 'compiled' }
			mut reads := []LwRead{}
			for n in sizes {
				r := lw_run(lw_defs + lw_fill(sh.call, n), walker)
				want := lw_fill(sh.want, n)
				assert r.ans.trim_space() == want, '${sh.name} ${tier} n=${n}: answer ${r.ans} want ${want}'
				reads << r
			}
			mut row := 'list_walk_growth ${sh.name} ${tier}:'
			for i, n in sizes {
				row += ' n=${n} steps=${reads[i].steps} bytes=${reads[i].bytes}'
			}
			for i in 1 .. sizes.len {
				bx := lw_ratio(f64(reads[i - 1].bytes), f64(reads[i].bytes))
				row += ' bytes x${bx:.2f}'
				if bx > 2.2 {
					fails << '${sh.name} ${tier} ${sizes[i - 1]}->${sizes[i]}: bytes x${bx:.2f}'
				}
				if walker {
					sx := lw_ratio(f64(reads[i - 1].steps), f64(reads[i].steps))
					row += ' steps x${sx:.2f}'
					if sx > 2.2 {
						fails << '${sh.name} ${tier} ${sizes[i - 1]}->${sizes[i]}: steps x${sx:.2f}'
					}
				}
			}
			println(row)
		}
	}
	assert fails.len == 0, 'grows faster than 2.2x a doubling: ${fails}'
}

// The value semantics hold: a view and an in-place growth never change a value another
// binding holds (design-patterns-c's rows, 19:17 ET 12-08). $b is built by lw-build to 20
// items, so it carries a growth buffer with free slots and every growth below takes the
// in-place path first.
fn test_tail_view_and_in_place_append_keep_older_values() {
	cases := [
		// (1) two growths of ONE base answer [..x] and [..y]; the base is unchanged — the
		// second loses the claim and copies (an unchecked write would make $x end in 102)
		['[?let [= \$b [\$lw-build 1 20 ()]] [= \$x ([?splice \$b], 101)] [= \$y ([?splice \$b], 102)] ([\$count \$b], [\$last \$b], [\$count \$x], [\$last \$x], [\$count \$y], [\$last \$y])]', '(20, 20, 21, 101, 21, 102)'],
		// (2) 64 growths of one base from four [par] workers at once: each answers its own
		// last member and the base keeps its 20
		['[?let [= \$b [\$lw-build 1 20 ()]] [= \$r [?map [\$range 1 64] [using [\$lw-grow \$b _]] [par 4]]] ([= [?to-sequence \$r] [?to-sequence [?map [\$range 1 64] [using [\$lw-want _]]]]], [\$count \$b], [\$last \$b])]', '(true, 20, 20)'],
		// (3) a tail view kept after its parent is grown answers its old members
		['[?let [= \$b [\$lw-build 1 20 ()]] [= \$t [\$tail \$b]] [= \$c ([?splice \$b], 99)] [= \$d ([?splice \$t], 98)] ([\$count \$t], [\$first \$t], [\$last \$t], [\$last \$c], [\$count \$d], [\$last \$d], [\$count \$b])]', '(19, 2, 20, 99, 20, 98, 20)'],
		// a chain of growths, then a growth of a middle link
		['[?let [= \$a [\$lw-build 1 9 ()]] [= \$b ([?splice \$a], 10)] [= \$c ([?splice \$b], 11)] [= \$d ([?splice \$b], 12)] ([\$count \$a], [\$last \$b], [\$last \$c], [\$last \$d], [\$count \$d])]', '(9, 10, 11, 12, 11)'],
		// growing a tail never writes into its parent's next member
		['[?let [= \$a (1, 2, 3)] [= \$t [\$tail [\$tail \$a]]] [= \$b ([?splice [\$tail \$a]], 5)] (\$a, \$t, \$b)]', '((1, 2, 3), (3), (2, 3, 5))'],
		// the tail of an empty and a one-member list
		['([\$count [\$tail ()]], [\$count [\$tail (1)]], [\$count [\$tail (1, 2)]], [\$first [\$tail (1, 2)]])', '(0, 0, 1, 2)'],
		// (5) a view and a grown sequence are equal, hash and render as the copied list
		["[?lib 'cx-stdlib/cx' as=c] [?let [= \$t [\$tail [?to-sequence [\$range 1 20]]]] [= \$u [?to-sequence [\$range 2 20]]] [= \$g [\$lw-build 1 20 ()]] [= \$h [?to-sequence [\$range 1 20]]] ([= \$t \$u], [= [\$c:hash \$t] [\$c:hash \$u]], [= [\$c:canonical \$t] [\$c:canonical \$u]], [= [?str \"{\$t}\"] [?str \"{\$u}\"]], [= \$g \$h], [= [\$c:hash \$g] [\$c:hash \$h]], [= [\$c:canonical \$g] [\$c:canonical \$h]], [= [?str \"{\$g}\"] [?str \"{\$h}\"]])]", '(true, true, true, true, true, true, true, true)'],
	]
	for walker in [true, false] {
		for c in cases {
			r := lw_run(lw_defs + c[0], walker)
			assert r.ans.trim_space() == c[1], 'walker=${walker} ${c[0]}: ${r.ans} want ${c[1]}'
		}
	}
}

// (4) a view does not pin its parent: the tail 3,990 steps into a 4,000-item list keeps
// no more slots of the buffer it came from than about twice its own 10 — past that,
// $tail copies the rest into a buffer of its own (a walk still copies n/2 + n/4 + …).
fn test_a_tail_view_held_alone_keeps_no_more_than_twice_its_slots() {
	for walker in [true, false] {
		p := cx.parse_program(lw_defs + '[\$lw-drop [?to-sequence [\$range 1 4000]] 3990]') or {
			panic(err)
		}
		mut env := code.new_env()
		if walker {
			code.arm_eval_budget(mut env, 0, 0)
		}
		r := code.eval(p.body, mut env) or { panic(err) }
		items := r.element().items
		kept := items.offset / int(sizeof(cx.Node)) + items.len
		println('list_walk_growth view retention walker=${walker}: ${items.len} items name ${kept} slots (${kept * int(sizeof(cx.Node))} B) of the 4,000-item buffer')
		assert items.len == 10
		assert kept <= 2 * items.len + 1, 'walker=${walker}: a 10-item view keeps ${kept} slots of its parent'
	}
}

// (6) the base a literal grows is held while its later members run: a later member that
// allocates megabytes (collections, stack scrubs between members) must not collect it.
// $chunks of cxer_registry_report.cx (([?splice A], [?splice B], [?splice C]), A of 1,058
// items) answered B+C alone, or A's block reused by another sequence, 2 calls in 8 on a
// built cx (core 2cc837637, the p470 red).
fn test_a_grown_base_is_held_while_later_members_run() {
	for walker in [true, false] {
		r := lw_run(lw_defs + '[?to-sequence [?for [in \$k [\$range 1 16]] [where [!= [\$lw-held 1000] 41000]] [yield \$k]]]', walker)
		assert r.ans.trim_space() == '()', 'walker=${walker}: calls whose grown base was lost: ${r.ans}'
	}
}
