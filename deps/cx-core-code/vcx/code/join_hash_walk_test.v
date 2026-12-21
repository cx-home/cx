module code

import cx

// join_hash_walk_test.v — https://github.com/cx-home/cx-core-code/issues/326: the walker's [join]
// hash table (join_hash.v) keyed a source's hash by the clause position and the source value's
// address alone, and kept it (with the source) until 64 entries had gathered.
//
// (1) Retention: a [join] comprehension's hash outlived it. The same [join] re-run at each row of
// an outer [?for] over one source value read the first row's hash — with a build side reading
// the outer row ([= [+ $j.k $off] $o.a]), the first row's keys (shipped cx: [[3], [], []] for
// [[3], [2], [1]]); a later statement over the same source value whose [join] sits at the same
// place with another build side read the first's. (A server reading a fresh source per statement, cx-platform-store#93's
// Postgres listener, held up to 64 sources between statements: RSS 246 -> 1,124 MB over five
// psql sessions at 100,000 orders, box-2.) Now the table lives for the [join] comprehension's
// walk (join_hash_walk2_test.v reads that it holds nothing after).
//
// (2) The key omits the build side's inputs: inside one outer [join]'s walk (the table lives
// for it) the inner [join] re-run at each of its rows, its build side reading the outer row's
// name, keys the source differently at each row. Such a build side is now never hashed.

fn jw_node(src string) cx.Node {
	prog := code_parse_program(src) or { panic(err) }
	mut env := new_sandbox_env()
	return eval_node(prog.body, mut env) or { panic(err) }
}

fn jw_run(src string, c cx.Node, os cx.Node) string {
	prog := code_parse_program(src) or { return 'ERR parse ${err.msg()}' }
	mut env := new_sandbox_env()
	env.bind_set('c', c)
	env.bind_set('os', os)
	v := eval_node(prog.body, mut env) or { return 'ERR ${err.msg()}' }
	return render_node_pub(v)
}

fn test_each_row_of_an_outer_for_reads_its_own_join_hash() {
	c := jw_node('[?for [in \$i [\$range 1 3]] [yield {k: \$i, n: \$i}]]')
	os := jw_node('[?for [in \$i [\$range 3 3]] [yield {a: \$i}]]')
	r := jw_run('[?to-array [?for [in \$off [\$range 0 2]] [yield [?to-array [?for [in \$o \$os] [join \$c on [= [+ \$j.k \$off] \$o.a] as=j] [yield \$j.n]]]]]]',
		c, os)
	assert r == '[[3], [2], [1]]', r
}

fn test_a_later_statement_over_the_same_source_reads_its_own_build_side() {
	c := jw_node('[?for [in \$i [\$range 1 2]] [yield {ka: \$i, kb: [- 3 \$i], n: \$i}]]')
	os := jw_node('[?for [in \$i [\$range 1 2]] [yield {a: 1}]]')
	// two statements, one after the other, over one source value: their [join]s sit at the
	// same offset, line and column; only the build side differs
	a := jw_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.ka] as=j] [yield \$j.n]]]',
		c, os)
	b := jw_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.kb] as=j] [yield \$j.n]]]',
		c, os)
	assert a == '[1, 1]', a
	assert b == '[2, 2]', b
}

fn test_a_build_side_reading_the_outer_join_row_answers_each_row_its_own() {
	c := jw_node('[?for [in \$i [\$range 1 3]] [yield {k: \$i, n: \$i}]]')
	os := jw_node('[?for [in \$i [\$range 3 3]] [yield {a: \$i}]]')
	// the inner [join] sits at one place over one source value, inside the outer [join]'s walk;
	// its build side reads the outer row's \$q.off, so each outer row keys the source differently
	r := jw_run('[?let [= \$offs [?for [in \$i [\$range 0 2]] [yield {id: \$i, off: \$i}]]]
		[?to-array [?for [in \$r \$offs] [join \$offs on [= \$q.id \$r.id] as=q]
			[yield [?to-array [?for [in \$o \$os] [join \$c on [= [+ \$j.k \$q.off] \$o.a] as=j] [yield \$j.n]]]]]]]',
		c, os)
	assert r == '[[3], [2], [1]]', r
}

fn test_twelve_statements_over_freshly_read_sources_answer_each_its_rows() {
	os := jw_node('[?for [in \$i [\$range 1 1]] [yield {a: 7}]]')
	for i in 0 .. 12 {
		c := jw_node('[?for [in \$i [\$range 1 300]] [yield {k: \$i, s: ${i}}]]')
		r := jw_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.k] as=j] [yield \$j.s]]]',
			c, os)
		assert r == '[${i}]', '${i}: ${r}'
	}
}
