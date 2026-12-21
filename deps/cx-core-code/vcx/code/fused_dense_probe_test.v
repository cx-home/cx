module code

import os

// fused_dense_probe_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a [where] that
// probes a map of int keys ([$present [$map:get $M $x.f]]) over a key range a little wider than the
// map reads the key's state from a direct table over that range (SfProbe.dense), not a hash — each
// answer as the walker's.
//
// TPC-H q11 at SF1 (box-1-pvpair11, core ced6b460): 1.04x pandas. Its stock grouping keeps the 4 %
// of partsupp's 800 000 rows whose supplier is German ([$present [$map:get $desup
// $x.ps_suppkey]], 400 supplier keys of 1 .. 10 000): the probe loop (sf_keep_col) was most of
// the query's samples on box-2.
//
// The cases: the q11 shape (keys spread over the range), a negated probe, keys below zero with rows
// past the range on both sides, and a map too sparse for a table (one key at 10^12) that keeps the
// hash.

fn fdp_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,s,q'
	mut x := u64(272295)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${i64(r % 12000) - 1000},${r % 50}'
	}
	return sb.join('\n') + '\n'
}

fn fdp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_an_int_probe_over_a_narrow_key_range_reads_a_direct_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dense-probe-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	pr := os.join_path(dir, 'r.csv')
	os.write_file(pr, fdp_csv(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${pr}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], s: [cast \$r.s :int], q: [cast \$r.q :int]}]]]\n      [= \$ks [?for [in \$i [\$range 0 400]] [yield [* \$i 25]]]]\n"
	grp := '[= \$v [* \$x.q 3]] [group-by \$x.q] [order-by \$key] [yield {q: \$key, n: [\$count \$group], v: [\$sum \$group/v]}]]]'
	// each case: its program and whether the probe reads a direct table
	cases := {
		// q11: 400 keys spread over 0 .. 9 975, a grouping of the rows they keep
		'spread':   ['[= \$m [?for-map [in \$i \$ks] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.s]]] ${grp}', 'dense']
		// the same probe negated
		'negated':  ['[= \$m [?for-map [in \$i \$ks] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$m \$x.s]]]] ${grp}', 'dense']
		// keys below zero and rows past the range on both sides
		'negative': ['[= \$m [?for-map [in \$i [?for [in \$j [\$range 0 300]] [yield [- [* \$j 7] 600]]]] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.s]]] ${grp}', 'dense']
		// one key at 10^12: too sparse for a table, the hash answers
		'sparse':   ['[= \$m [?for-map [in \$i [?for [in \$j \$ks] [yield [?if [= \$j 25] [then 1000000000000] [else \$j]]]]] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.s]]] ${grp}', 'hash']
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, c in cases {
			prog := head + '  ' + c[0] + ']'
			walk := fdp_eval(prog, true)
			before := g_sp_dense_probes
			fused := fdp_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			made := g_sp_dense_probes - before
			if c[1] == 'dense' {
				assert made > 0, '${name} on ${workers}: no probe read a direct table'
			} else {
				assert made == 0, '${name} on ${workers}: ${made} direct tables made for a sparse map'
			}
		}
	}
}
