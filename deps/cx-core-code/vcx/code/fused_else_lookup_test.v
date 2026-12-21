module code

import os

// fused_else_lookup_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a lookup with a
// default for a key the map does not hold,
//
//   [?for [in $c $customer] [= $n [?else [$map:get $per $c.c_custkey] 0]] [group-by $n]
//         [order-by $count desc $key desc] [yield {c_count: $key, custdist: $count}]]
//
// (TPC-H q13 as the colbars kit writes it: a customer with no orders counts at 0) is a lookup column
// of the grouped pass (fused_lookup.v) whose missing rows read the default — [?else] takes DEFAULT for
// an absent value (eval_else: is_empty_absence) — and answers the walker's bytes. Before the fix a
// missing row left the comprehension to the walker, and q13 refused at 38:26 under
// CX_STRICT_FALLBACK=1.

fn fel_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_lookup_with_a_default_runs_in_the_grouped_pass_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-else-lookup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 20001}
	sb << 'ck,seg'
	mut ob := []string{cap: 40001}
	ob << 'ok,ck'
	mut x := u64(272278)
	for i in 0 .. 20000 {
		x = x * 6364136223846793005 + 1442695040888963407
		sb << '${i + 1},${['A', 'B', 'C'][(x >> 33) % 3]}'
	}
	for i in 0 .. 40000 {
		x = x * 6364136223846793005 + 1442695040888963407
		// every third customer places no order
		mut ck := int((x >> 33) % 20000) + 1
		if ck % 3 == 0 {
			ck++
		}
		ob << '${i + 1},${ck}'
	}
	pc := os.join_path(dir, 'customer.csv')
	po := os.join_path(dir, 'orders.csv')
	os.write_file(pc, sb.join('\n') + '\n') or { panic(err) }
	os.write_file(po, ob.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${pc}' \"r\"]]]\n      [= \$customer [?for [in \$r \$r0] [yield {c_custkey: [cast \$r.ck :int], seg: \$r.seg}]]]\n      [= \$r1 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n      [= \$orders [?for [in \$r \$r1] [yield {o_orderkey: [cast \$r.ok :int], o_custkey: [cast \$r.ck :int]}]]]\n      [= \$per [?to-map [?for [in \$o \$orders] [group-by \$o.o_custkey] [yield (\$key, \$count)]]]]\n"
	cases := {
		// q13's distribution as the kit writes it
		'q13':       '[?to-array [?for [in \$c \$customer] [= \$n [?else [\$map:get \$per \$c.c_custkey] 0]] [group-by \$n] [order-by \$count desc \$key desc] [yield {c_count: \$key, custdist: \$count}]]]'
		// a negative default, a default beside a text key
		'neg':       '[?to-array [?for [in \$c \$customer] [= \$n [?else [\$map:get \$per \$c.c_custkey] -1]] [group-by (\$c.seg, \$n)] [order-by \$key] [yield {k: \$key, n: \$count}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		b0 := g_fused_runs
		fel_eval(head + '  [?to-array [?for [in \$c \$customer] [group-by \$c.seg] [order-by \$key] [yield {k: \$key, n: \$count}]]]]', false)
		base := g_fused_runs - b0
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fel_eval(prog, true)
			before := g_fused_runs
			fused := fel_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer differs from the walker\'s'
			assert g_fused_runs - before == base, '${name} on ${workers}: the grouping walked'
		}
	}
	// a default that is no int literal: the walker's, the same answer
	for name, q in {
		'text-default': '[?to-array [?for [in \$c \$customer] [= \$n [?else [\$map:get \$per \$c.c_custkey] "none"]] [group-by \$n] [order-by \$count desc] [yield {k: \$key, n: \$count}]]]'
	} {
		prog := head + '  ' + q + ']'
		assert fel_eval(prog, true) == fel_eval(prog, false), '${name}: the answers differ'
	}
}
