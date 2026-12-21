module code

import os

// fused_select_field_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a filtered
// comprehension whose yield is one field of the record,
//
//   [= $pos [?to-array [?for [in $c $cand] [where [> $c.c_acctbal 0.00e0]] [yield $c.c_acctbal]]]]
//
// (TPC-H q22 as the colbars kit writes it) is a selection (fused_select.v): the rows its [where]s
// keep are found on the columns and the yield's cells are read from the field's column in row order
// — the walker's bytes, with no frame and no record per row. Before the fix a selection's yield had
// to be the record or a record of kernel values, and q22 refused at 37:26 under CX_STRICT_FALLBACK=1.

fn fsf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_selection_yielding_one_field_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-field-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 30001}
	sb << 'ck,bal,dec,name,seg'
	mut x := u64(272277)
	segs := ['AUTOMOBILE', 'BUILDING', 'FURNITURE', 'HOUSEHOLD', 'MACHINERY']
	for i in 0 .. 30000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		bal := if i % 101 == 0 { '-0.0' } else { '${f64(r[0] % 2000000) / 100.0 - 999.99:.2f}' }
		sb << '${i + 1},${bal},${r[1] % 100000}.${r[2] % 100:02},Customer#${r[1] % 99999:09},${segs[r[2] % 5]}'
	}
	p := os.join_path(dir, 'customer.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$cand [?for [in \$r \$r0] [yield {c_custkey: [cast \$r.ck :int], c_acctbal: [cast \$r.bal :float], d: [cast \$r.dec :decimal], c_name: \$r.name, seg: \$r.seg}]]]\n"
	cases := {
		// q22's positive balances, as the kit writes them
		'q22-pos':   '[?to-array [?for [in \$c \$cand] [where [> \$c.c_acctbal 0.00e0]] [yield \$c.c_acctbal]]]'
		// an int field, a decimal field, a text field and a dictionary field; a sequence; none kept
		'int':       '[?to-array [?for [in \$c \$cand] [where [= \$c.seg "BUILDING"]] [yield \$c.c_custkey]]]'
		'decimal':   '[?for [in \$c \$cand] [where [< \$c.c_custkey 20000]] [where [>= \$c.d 500]] [yield \$c.d]]'
		'text':      '[?to-array [?for [in \$c \$cand] [where [< \$c.c_acctbal -500.0e0]] [yield \$c.c_name]]]'
		'dict':      '[?to-array [?for [in \$c \$cand] [where [> \$c.c_custkey 29000]] [yield \$c.seg]]]'
		'none-kept': '[?to-array [?for [in \$c \$cand] [where [> \$c.c_custkey 99999]] [yield \$c.c_acctbal]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fsf_eval(prog, true)
			before := g_fused_select_runs
			fused := fsf_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer differs from the walker\'s'
			assert g_fused_select_runs > before, '${name} on ${workers}: the selection walked'
		}
	}
	// a field of a field (no column), a field the records do not hold: the walker's, the same answer
	for name, q in {
		'missing': '[?to-array [?for [in \$c \$cand] [where [> \$c.c_custkey 29000]] [yield \$c.nope]]]'
	} {
		prog := head + '  ' + q + ']'
		assert fsf_eval(prog, true) == fsf_eval(prog, false), '${name}: the answers differ'
	}
}
