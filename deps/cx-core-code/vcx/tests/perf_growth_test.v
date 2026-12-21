module main

import code

// perf_growth_test.v — piece P2 of https://github.com/cx-home/cx-private/issues/2126
// (PATTERNS-2126 part 3, check A): `[$perf:growth $body $n]` runs a body of one
// argument at n, 2n and 4n items and judges how its counts grow. Each size is
// read once to warm (a def's first call fills its caches) before the judged
// reads, which are `perf:count`s: steps (exact), bytes allocated and durable
// flushes. A count that grows by more than 2.2x for 2x items, at either
// doubling, fails the row: the answer reads pass=false and names the worst
// count. The judged rows of the piece (RULED by the judge, design-patterns-d
// 22:52 / 23:19 ET 12-08): the RED row of record is a nested [?for] over the
// input (n² by construction, whatever the list verbs do), 3.5x or more a
// doubling in steps AND bytes, and fails; the GREEN row is one [?for] walk,
// 2.2x or less, and passes. The planted `$tail` walk is INFORMATIONAL: printed,
// never judged — P5 (cx-private 2167, `$tail` a view, 1bad0d576) makes it
// linear from TRAIN 470 on. Instructions are printed beside each row (recorded,
// not judged: they move with the box).

const pg_lib = "[?lib 'cx-stdlib/perf' as=perf] "

// the red row of record: every pair of items, a nested [?for] — n² steps and
// n² bytes by construction
const pg_pairs = '[?def pairs (\$xs) [\$count [?for-array [in \$x \$xs] [in \$y \$xs] [yield [* \$x \$y]]]]] '

// informational: a self-recursive walk that hands [$tail $xs] to itself (rule
// R1 of cost_shapes.cx). Before P5 the rest of the list is copied a step (bytes
// ~3.9x a doubling); after TRAIN 470 (P5) [$tail] is a view and the row reads
// about 2x (P5's evidence: bytes 1.8-2.0x, steps 2.0x). A tail call, so the
// walk needs no stack: a V test thread refuses a non-tail recursion 247 calls
// deep (CXER0272), the cx command 10,000
const pg_tail = '[?def tw (\$xs \$k) [?if [= [\$count \$xs] 0] [then \$k] [else [\$tw [\$tail \$xs] [+ \$k 1]]]]] '

// the same work as one pass: a [?for] over the items
const pg_for = '[?def fw (\$xs) [\$count [?for-array [in \$x \$xs] [yield [* \$x 2]]]]] '

fn pg_eval(src string) string {
	out := code.eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space()
}

// pg_head is the perf-growth element's own head: its attributes before the
// first child (the three perf-count reads carry attributes of the same names)
fn pg_head(rendered string) string {
	assert rendered.starts_with('[perf-growth'), rendered
	i := rendered.index('[perf-count') or { panic('no perf-count read in ${rendered}') }
	return rendered[..i]
}

fn pg_word(head string, name string) string {
	key := ' ${name}='
	i := head.index(key) or { panic('no ${name} in ${head}') }
	rest := head[i + key.len..]
	mut j := 0
	for j < rest.len && rest[j] != ` ` && rest[j] != `]` {
		j++
	}
	return rest[..j].trim("'")
}

fn pg_f(head string, name string) f64 {
	return pg_word(head, name).f64()
}

// pg_instr: the larger instruction doubling of the three reads (recorded, not
// judged); 0 where the system gives no instruction count
fn pg_instr(r string) f64 {
	parts := r.split('[perf-count ')
	mut ins := []f64{}
	for p in parts[1..] {
		if !p.contains(' instructions=') && !p.starts_with('instructions=') {
			return 0
		}
		ins << pg_word(' ' + p, 'instructions').f64()
	}
	if ins.len != 3 || ins[0] <= 0 || ins[1] <= 0 {
		return 0
	}
	a := ins[1] / ins[0]
	b := ins[2] / ins[1]
	return if a > b { a } else { b }
}

fn pg_say(what string, r string) {
	h := pg_head(r)
	println('perf_growth: ${what}: steps ${pg_f(h, 'steps'):.3f}x bytes ${pg_f(h, 'bytes'):.3f}x flushes ${pg_f(h,
		'flushes'):.3f}x instructions ${pg_instr(r):.3f}x a doubling, worst ${pg_word(h, 'worst')} ${pg_f(h,
		'growth'):.3f}x, pass=${pg_word(h, 'pass')}')
}

fn pg_growth(defs string, call string, n int) string {
	return pg_eval(pg_lib + defs + '[\$perf:growth [?fn (\$n) ${call}] ${n}]')
}

fn test_a_nested_for_reads_3_5x_a_doubling_in_steps_and_bytes_and_fails() {
	r := pg_growth(pg_pairs, '[\$pairs [\$range 1 \$n]]', 100)
	h := pg_head(r)
	pg_say('nested [?for] (red row of record) at 100 / 200 / 400 items', r)
	assert pg_word(h, 'pass') == 'false', h
	assert pg_f(h, 'steps') >= 3.5, h
	assert pg_f(h, 'bytes') >= 3.5, h
	assert pg_f(h, 'growth') >= 3.5, h
	worst := pg_word(h, 'worst')
	assert pg_f(h, worst) == pg_f(h, 'growth'), h
	assert pg_word(h, 'n') == '100', h
	assert pg_f(h, 'bound') == 2.2, h
}

fn test_the_tail_walk_is_read_and_printed_not_judged() {
	// informational: its pass= moves with P5; only that it reads is asserted
	r := pg_growth(pg_tail, '[\$tw [\$range 1 \$n] 0]', 1000)
	pg_say('[\$tail] walk (informational; ~2x after TRAIN 470, P5) at 1,000 / 2,000 / 4,000 items',
		r)
	assert r.count('[perf-count ') == 3, r
}

fn test_a_for_walk_reads_2_2x_or_less_and_passes() {
	r := pg_growth(pg_for, '[\$fw [\$range 1 \$n]]', 1000)
	h := pg_head(r)
	pg_say('[?for] walk (green row) at 1,000 / 2,000 / 4,000 items', r)
	assert pg_word(h, 'pass') == 'true', h
	assert pg_f(h, 'growth') <= 2.2, h
	assert pg_f(h, 'steps') <= 2.2 && pg_f(h, 'bytes') <= 2.2 && pg_f(h, 'flushes') <= 2.2, h
	// a linear walk: the steps grow about 2x a doubling, not less (the counts are the body's)
	assert pg_f(h, 'steps') >= 1.8, h
}

fn test_the_answer_carries_the_three_judged_reads() {
	r := pg_growth(pg_for, '[\$fw [\$range 1 \$n]]', 500)
	assert r.count('[perf-count ') == 3, r
	// the reads are at n, 2n and 4n: their steps grow with the items
	parts := r.split('[perf-count ')
	mut steps := []i64{}
	for p in parts[1..] {
		steps << pg_word(' ' + p, 'steps').i64()
	}
	assert steps.len == 3 && steps[0] < steps[1] && steps[1] < steps[2], r
}

fn test_two_reads_of_one_body_agree() {
	// warmed reads: the second growth read in one program judges the same steps
	src := pg_lib + pg_for +
		'[?let [= \$f [?fn (\$n) [\$fw [\$range 1 \$n]]]] [= \$a [\$perf:growth \$f 400]] [= \$b [\$perf:growth \$f 400]] [= \$a@steps \$b@steps]]'
	assert pg_eval(src) == 'true'
}

fn test_a_body_that_errs_answers_its_err() {
	r := pg_eval(pg_lib + '[\$perf:growth [?fn (\$n) [\$idiv \$n 0]] 10]')
	assert r.contains('cx-err:') && !r.contains('perf-growth') && !r.contains('perf-count'), r
}

fn test_n_must_be_positive() {
	r := pg_eval(pg_lib + '[\$perf:growth [?fn (\$n) \$n] 0]')
	assert r.contains('CXER0100'), r
}
