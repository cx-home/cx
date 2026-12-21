module code

import os

// fused_bits_shared_test.v — cx-core-code#309 piece 136 (bits_shared; cx pivots TPC-H q07 / q05,
// cx build --native): a probe of a kept hashed map ([where [$present [$map:get $M $x.f]]], $M a
// [?for-map] over a loaded list: sp_probe_shared) whose keys' range is too wide for a state a
// value reads a bit a value (piece 109 / 120) — and that bit table was filled by one walk of the
// table's slots on the caller's thread (sp_make_bits), after the workers had read every slot's
// state: 17 of q07's ~174 window samples on the caller x30 (14 in the walk, 3 zero-filling; cell
// box-p-cea53, box-p arm64). The workers now set the bits, a range of slots each.
//
// The cases: 150,000 keys 61 apart (0 .. 9,149,939: past sixteen values a key, within eight times
// that) kept in a [?for-map] of int and of text values, probed by 150,000 rows of which half hit;
// the probe negated; a map with a [where] (every third key). Each answer the walker's on 0, 1, 2,
// 4 and 7 workers, on and off (g_sp_bits_par_off); g_sp_bits_par counts the bit tables the
// workers filled, g_sp_bit_probes the bit tables made (the same count on and off).

fn fbsh_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,w,q,s'
	mut x := u64(309136)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		hit := i64((u64(i) * 37) % u64(rows)) * 61
		w := if i % 2 == 0 { hit } else { hit + 1 }
		sb << '${i64(i) * 61},${w},${r % 50},t${r % 7}'
	}
	return sb.join('\n') + '\n'
}

fn fbsh_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_shared_probes_bit_table_is_filled_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bits-shared-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_sp_bits_par_off = false
	}
	pr := os.join_path(dir, 'r.csv')
	os.write_file(pr, fbsh_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${pr}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], w: [cast \$r.w :int], q: [cast \$r.q :int], s: \$r.s}]]]\n"
	grp := '[= \$v [* \$x.q 3]] [group-by \$x.q] [order-by \$key] [yield {q: \$key, n: [\$count \$group], v: [\$sum \$group/v]}]]]'
	ints := '      [= \$m [?for-map [in \$y \$rs] [yield-map \$y.k \$y.q]]]\n'
	texts := '      [= \$m [?for-map [in \$y \$rs] [yield-map \$y.k \$y.s]]]\n'
	third := '      [= \$m [?for-map [in \$y \$rs] [where [= \$y.q 7]] [yield-map \$y.k \$y.q]]]\n'
	cases := {
		'ints':    ints + '  [?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.w]]] ${grp}'
		'texts':   texts + '  [?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.w]]] ${grp}'
		'negated': ints + '  [?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$m \$x.w]]]] ${grp}'
		'kept':    third + '  [?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m \$x.w]]] ${grp}'
	}
	for name, c in cases {
		prog := head + c + ']'
		walk := fbsh_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_sp_bits_par_off = off
			for workers in [0, 1, 2, 4, 7] {
				g_fused_workers = workers
				before := g_sp_bits_par
				bits0 := g_sp_bit_probes
				fused := fbsh_eval(prog, false)
				assert walk == fused, '${name} on ${workers} off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				made := g_sp_bits_par - before
				if name != 'kept' {
					assert g_sp_bit_probes > bits0, '${name} on ${workers} off ${off}: the probe read no bit table'
				}
				if off || workers == 1 {
					assert made == 0, '${name} on ${workers} off ${off}: ${made} bit tables filled on the workers'
				} else if name != 'kept' && workers >= 2 {
					assert made > 0, '${name} on ${workers}: no bit table was filled on the workers'
				}
			}
		}
	}
}
