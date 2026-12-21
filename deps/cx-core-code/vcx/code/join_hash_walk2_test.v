module code

import cx

// join_hash_walk2_test.v — https://github.com/cx-home/cx-core-code/issues/326, with the fix's
// names (join_walk_enter / join_walk_leave, join_hash_held, g_join_hash_builds,
// g_join_hash_max_items): a [join] comprehension's hashes live for its walk — nothing is held
// once it returns (an answer or an err); one walk builds a source's hash once for all its rows;
// inside one walk held open across statements, a shared source value with another build side is
// another hash; a walk the entries do not count is bounded by the items the table holds.

fn jx_node(src string) cx.Node {
	prog := code_parse_program(src) or { panic(err) }
	mut env := new_sandbox_env()
	return eval_node(prog.body, mut env) or { panic(err) }
}

fn jx_run(src string, c cx.Node, os cx.Node) string {
	prog := code_parse_program(src) or { return 'ERR parse ${err.msg()}' }
	mut env := new_sandbox_env()
	env.bind_set('c', c)
	env.bind_set('os', os)
	v := eval_node(prog.body, mut env) or { return 'ERR ${err.msg()}' }
	return render_node_pub(v)
}

fn test_a_join_comprehension_holds_no_source_once_it_returns() {
	c := jx_node('[?for [in \$i [\$range 1 3000]] [yield {k: \$i, n: \$i}]]')
	os := jx_node('[?for [in \$i [7, 2999]] [yield {a: \$i}]]')
	b0 := g_join_hash_builds
	r := jx_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.k] as=j] [yield \$j.n]]]',
		c, os)
	assert r == '[7, 2999]', r
	assert g_join_hash_builds - b0 == 1, '${g_join_hash_builds - b0} hashes built'
	n, items := join_hash_held()
	assert n == 0 && items == 0, '${n} sources (${items} items) held after the walk'
	// an err out of the walk holds none either
	e := jx_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.k] as=j] [yield \$nope]]]',
		c, os)
	n2, _ := join_hash_held()
	assert n2 == 0, '${n2} sources held after an err (${e})'
	assert g_join_walks == 0
}

fn test_one_walk_builds_a_source_s_hash_once_for_all_its_rows() {
	c := jx_node('[?for [in \$i [\$range 1 3]] [yield {k: \$i, n: \$i}]]')
	os := jx_node('[?for [in \$i [1, 3, 2, 3]] [yield {a: \$i}]]')
	// the inner [join] runs once per outer row, inside the outer [join]'s walk: \$c is hashed
	// once, \$os once
	b0 := g_join_hash_builds
	r := jx_run('[?to-array [?for [in \$o \$os] [join \$os on [= \$p.a \$o.a] as=p]
		[yield [?to-array [?for [in \$z [\$range 1 1]] [join \$c on [= \$o.a \$j.k] as=j] [yield \$j.n]]]]]]',
		c, os)
	assert r == '[[1], [3], [3], [2], [3], [3]]', r
	assert g_join_hash_builds - b0 == 2, '${g_join_hash_builds - b0} hashes built'
	n, _ := join_hash_held()
	assert n == 0, '${n} sources held after the walk'
}

fn test_one_source_shared_by_two_statements_in_one_walk_with_another_build_side() {
	c := jx_node('[?for [in \$i [\$range 1 2]] [yield {ka: \$i, kb: [- 3 \$i], n: \$i}]]')
	os := jx_node('[?for [in \$i [\$range 1 2]] [yield {a: 1}]]')
	// both statements run inside one walk (a host holding it open across statements): the
	// two [join]s sit at the same offset, line and column; only the build side differs — the
	// key carries the on-condition's storage
	join_walk_enter()
	a := jx_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.ka] as=j] [yield \$j.n]]]',
		c, os)
	b := jx_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.kb] as=j] [yield \$j.n]]]',
		c, os)
	n, _ := join_hash_held()
	join_walk_leave()
	assert a == '[1, 1]', a
	assert b == '[2, 2]', b
	assert n == 2, '${n} entries'
}

fn test_the_table_is_bounded_by_the_items_it_holds_in_a_walk_held_open() {
	saved := g_join_hash_max_items
	g_join_hash_max_items = 1000
	defer {
		g_join_hash_max_items = saved
	}
	os := jx_node('[?for [in \$i [\$range 1 1]] [yield {a: 7}]]')
	join_walk_enter()
	mut most := 0
	for _ in 0 .. 12 {
		c := jx_node('[?for [in \$i [\$range 1 300]] [yield {k: \$i}]]')
		r := jx_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.k] as=j] [yield \$j.k]]]',
			c, os)
		assert r == '[7]', r
		_, items := join_hash_held()
		if items > most {
			most = items
		}
	}
	// a source larger than the bound is still kept for its walk
	big := jx_node('[?for [in \$i [\$range 1 1500]] [yield {k: \$i}]]')
	r := jx_run('[?to-array [?for [in \$o \$os] [join \$c on [= \$o.a \$j.k] as=j] [yield \$j.k]]]',
		big, os)
	n, _ := join_hash_held()
	join_walk_leave()
	assert most <= 1000, '${most} items held'
	assert r == '[7]', r
	assert n == 1, '${n} entries'
}
