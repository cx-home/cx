module code

import os

// fused_bits_floor_test.v — cx-core-code#309 piece 120 (bits_floor; cx pivots TPC-H q05, cx build
// --native): an int probe ([$present [$map:get $M $x.f]]) whose key range is too wide for the
// direct table of states read a bit a key value (SfProbe.bits, piece 109) only within eight times
// sp_dense_span(n) — sixteen bytes a key: q05's $ordn, ~45,000 order keys of 1 .. 6,000,000 for
// 1994 and Asian customers (8 x 720,000 = 5,760,000 < the range), kept the hash, whose slots
// (two a key or more, nine bytes a slot: ~1.2 MB) are more bytes than the range's bits (750 KB):
// sf_keep_col's hash arm 801 of the process's working samples of q05 x20 (box-1-cea58, box-1
// arm64), and CX_FUSED_BIT_PROBE=0 left q05 flat (box-1, cea60's build). A range of at most
// sp_bits_floor_span values (1 MiB of bits) now takes the bit table whatever its keys' count.
//
// The cases: 2,000 keys over ~4,000,000 values (past eight times sixteen a key, within the floor),
// the probe negated, the row's own key column summed; keys over ~20,000,000 values keep the hash.
// Each answer the walker's on 0, 1 and 4 workers, on and off (g_sp_bits_floor_off);
// g_sp_bits_floor counts the bit tables only the floor allowed.

fn fbf_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,w,q'
	mut x := u64(309120)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${i64(i) * 67 - 3000},${r % 50}'
	}
	return sb.join('\n') + '\n'
}

fn fbf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_an_int_probe_over_a_range_within_the_floor_reads_a_bit_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bits-floor-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sp_bits_floor_off = false
	}
	pr := os.join_path(dir, 'r.csv')
	os.write_file(pr, fbf_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${pr}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], w: [cast \$r.w :int], q: [cast \$r.q :int]}]]]\n"
	grp := '[= \$v [* \$x.q 3]] [group-by \$x.q] [order-by \$key] [yield {q: \$key, n: [\$count \$group], v: [\$sum \$group/v]}]]]'
	// 2,000 keys 1,999 apart (0 .. 3,996,001): 2,000 values a key; rows' w hits every 1,999th row
	wide := '[= \$m [?for-map [in \$i [?for [in \$j [\$range 0 2000]] [yield [* \$j 1999]]]] [yield-map \$i true]]]\n'
	// 2,000 keys 10,007 apart (0 .. ~20,000,000): past the floor
	wider := '[= \$m [?for-map [in \$i [?for [in \$j [\$range 0 2000]] [yield [* \$j 10007]]]] [yield-map \$i true]]]\n'
	cases := {
		'wide':    [wide + '[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.w]]] ${grp}', 'bits']
		'negated': [wide + '[?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$m \$x.w]]]] ${grp}', 'bits']
		'sum':     [wide + '[\$sum [?for [in \$x \$rs] [where [\$present [\$map:get \$m [* \$x.k 1999]]]] [yield \$x.q]]]', 'any']
		'wider':   [wider + '[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.w]]] ${grp}', 'hash']
	}
	for name, c in cases {
		prog := head + '  ' + c[0] + ']'
		walk := fbf_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_sp_bits_floor_off = off
			for workers in [0, 1, 4] {
				g_fused_workers = workers
				before := g_sp_bits_floor
				fused := fbf_eval(prog, false)
				assert walk == fused, '${name} on ${workers} floor off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				made := g_sp_bits_floor - before
				if c[1] == 'bits' && !off {
					assert made > 0, '${name} on ${workers}: no probe read a bit table under the floor'
				} else if c[1] != 'any' {
					assert made == 0, '${name} on ${workers} floor off ${off}: ${made} bit tables under the floor'
				}
			}
		}
	}
}
