module code

import os

// fused_bit_probe_test.v — cx-core-code#309 piece 109 (bit_probe; cx pivots TPC-H q09, cx build
// --native): a [where] that probes a map of int keys ([$present [$map:get $M $x.f]]) whose key
// range is too wide for the direct table of states (SfProbe.dense: 64 KiB or sixteen values a
// key) but within eight times that reads a bit a key value over the range (SfProbe.bits) — no
// hash and no slot walk a row.
//
// TPC-H q09 at SF1: [where [$present [$map:get $green $l.l_partkey]]] over 6,001,215 lines, $green
// the ~10,700 part keys of 1 .. 200,000 whose name holds "green" (18.7 values a key): the probe
// loop (sf_keep_col's hash arm) was 1,306 of the process's ~2,500 working samples of q09 x20 and
// 171 of the caller's 491 (box-1-cea50, column-engine-a/next-r52, box-1 arm64).
//
// The cases: the q09 shape (keys spread over a wide range), the probe negated, keys below zero
// with rows past the range on both sides, another [where] beside the probe; a narrow range keeps
// the direct table and one key at 10^12 the hash. Each answer the walker's on 0, 1 and 4 workers,
// on and off (g_sp_bits_off); g_sp_bit_probes counts the probes made with a bit table.

fn fbp_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,s,q'
	mut x := u64(309109)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${i64(r % 500000) - 150000},${r % 50}'
	}
	return sb.join('\n') + '\n'
}

fn fbp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_an_int_probe_over_a_wide_key_range_reads_a_bit_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bit-probe-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sp_bits_off = false
	}
	pr := os.join_path(dir, 'r.csv')
	os.write_file(pr, fbp_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${pr}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], s: [cast \$r.s :int], q: [cast \$r.q :int]}]]]\n      [= \$ks [?for [in \$i [\$range 0 3000]] [yield [* \$i 131]]]]\n"
	grp := '[= \$v [* \$x.q 3]] [group-by \$x.q] [order-by \$key] [yield {q: \$key, n: [\$count \$group], v: [\$sum \$group/v]}]]]'
	// each case: its program and the table its probe reads
	cases := {
		// q09: 3,000 keys spread over 0 .. 392,869 (131 values a key), a grouping of the rows they keep
		'spread':   ['[= \$m [?for-map [in \$i \$ks] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.s]]] ${grp}', 'bits']
		// the same probe negated
		'negated':  ['[= \$m [?for-map [in \$i \$ks] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$m \$x.s]]]] ${grp}', 'bits']
		// keys below zero and rows past the range on both sides
		'negative': ['[= \$m [?for-map [in \$i [?for [in \$j [\$range 0 2000]] [yield [- [* \$j 97] 120000]]]] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.s]]] ${grp}', 'bits']
		// another [where] before the probe and one after it
		'beside':   ['[= \$m [?for-map [in \$i \$ks] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [> \$x.q 7]] [where [\$present [\$map:get \$m \$x.s]]] [where [< \$x.k 50000]] ${grp}', 'bits']
		// the row's own key column, a selection's sum
		'sum':      ['[= \$m [?for-map [in \$i \$ks] [yield-map \$i true]]]
			[\$sum [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.k]]] [yield \$x.q]]]', 'bits']
		// a narrow range: the direct table of states, as before
		'narrow':   ['[= \$m [?for-map [in \$i [?for [in \$j [\$range 0 400]] [yield [* \$j 25]]]] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.s]]] ${grp}', 'dense']
		// one key at 10^12: too sparse for either table, the hash answers
		'sparse':   ['[= \$m [?for-map [in \$i [?for [in \$j \$ks] [yield [?if [= \$j 131] [then 1000000000000] [else \$j]]]]] [yield-map \$i true]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.s]]] ${grp}', 'hash']
	}
	for name, c in cases {
		prog := head + '  ' + c[0] + ']'
		walk := fbp_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_sp_bits_off = off
			for workers in [0, 1, 4] {
				g_fused_workers = workers
				before := g_sp_bit_probes
				dense := g_sp_dense_probes
				fused := fbp_eval(prog, false)
				assert walk == fused, '${name} on ${workers} bits off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				made := g_sp_bit_probes - before
				if c[1] == 'bits' && !off {
					assert made > 0, '${name} on ${workers}: no probe read a bit table'
				} else {
					assert made == 0, '${name} on ${workers} bits off ${off}: ${made} bit tables made'
				}
				if c[1] == 'dense' {
					assert g_sp_dense_probes > dense, '${name} on ${workers}: the narrow range lost its direct table'
				}
			}
		}
	}
}
