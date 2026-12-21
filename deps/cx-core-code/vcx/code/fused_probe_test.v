module code

import os

// fused_probe_test.v — https://github.com/cx-home/cx-core-code/issues/339 S3 (probe; H2O g10 on one core).
// A hashed group-by of a one-code key (one int past the slot map's span, or a tuple packed into one code)
// finds each row's group in fa_scan's FaTable: in the symbolised profile of g10 (box-p, `sample`,
// CX_FUSED_WORKERS=1, 10 M groups) FaTable find was 21.1 % of the query — a probe read the slot, then the
// group's code in a second array (two cache misses a row), and the slots were re-made 15 times as the
// groups grew (perf-core339a 07:45 ET 12-04: ~190,700 first-touch faults). Now a one-code table keeps the
// code beside the group id in a 16-byte slot (g_fa_probe_wide), the scan reserves its table once from the
// rate its first fa_size_probe hashed rows open groups at (g_fa_scan_sized) so no re-make follows
// (g_fa_scan_late_grows 0), and (S3b) a chunk's codes are hashed first and each row probed with a later
// row's slot prefetched (g_fa_probe_pf_chunks). g_fa_probe_off / CX_FA_PROBE=0: none of it;
// g_fa_probe_pf_off / CX_FA_PROBE_PF=0: no prefetch. Every answer is the walker's on 1, 4 and 5 workers,
// on, off and without the prefetch.

fn fpr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,n,m,v1,v3'
	mut x := u64(339003)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// a: 100 texts; n: 150,000 ints (past fa_pack_span, as H2O id6); m: 2,000 ints; v1 an int, v3 a float
		sb << 'id${r % 100 + 1:03},${(r >> 9) % 150000 + 1},${(r >> 3) % 2000 + 1},${(r >> 20) % 5 + 1},${(r >> 11) % 100000}.25'
	}
	return sb.join('\n') + '\n'
}

fn fpr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_one_code_table_probes_wide_slots_sized_once() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-probe-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_probe_off = false
		g_fa_probe_pf_off = false
	}
	p := os.join_path(dir, 'g.csv')
	os.write_file(p, fpr_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$d [?for [in \$r \$r0] [yield {a: \$r.a, n: [cast \$r.n :int], m: [cast \$r.m :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n"
	cases := {
		// g10's shape: a tuple key of a text and ints packed into one code, a float sum and a count; ~every row its own group
		'tuple': '[?to-array [?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.a, \$r.n, \$r.m)] [yield {a: [\$nth \$key 1], n: [\$nth \$key 2], m: [\$nth \$key 3], v3: [\$sum \$group/v3], count: \$count}]]]'
		// one int key past fa_pack_span (H2O id6), an int and a float sum
		'wide':  '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.n] [yield {n: \$key, v1: [\$sum \$group/v1], v3: [\$sum \$group/v3]}]]]'
	}
	for name, q in cases {
		// the answer read back as its row count, a few rows and a checksum of every cell
		prog := head + '      [= \$x ' + q + ']\n  ([\$count \$x], [\$nth \$x 1], [\$nth \$x 7], [\$nth \$x [\$count \$x]], [?reduce \$x [using [?fn (\$acc \$row) [+ \$acc [?reduce [?for [in \$c [\$map:values \$row]] [yield [?if [= [\$kind-of \$c] :string] [then 1.0e0] [else [cast \$c :float]]]]] [using [?fn (\$b \$c) [+ \$b \$c]]] [init 0.0e0]]]]] [init 0.0e0]])]'
		walk := fpr_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(300)}'
		// on; on without the prefetch; off
		for mode in ['on', 'nopf', 'off'] {
			g_fa_probe_off = mode == 'off'
			g_fa_probe_pf_off = mode == 'nopf'
			for workers in [1, 4, 5] {
				g_fused_workers = workers
				wide0 := g_fa_probe_wide
				sized0 := g_fa_scan_sized
				late0 := g_fa_scan_late_grows
				pf0 := g_fa_probe_pf_chunks
				fused := fpr_eval(prog, false)
				assert walk == fused, '${name} on ${workers} (${mode}): the fused answer ${fused.limit(300)} differs from the walker\'s ${walk.limit(300)}'
				wide := g_fa_probe_wide - wide0
				sized := g_fa_scan_sized - sized0
				late := g_fa_scan_late_grows - late0
				pf := g_fa_probe_pf_chunks - pf0
				if workers != 1 {
					// more workers: the answers above (their pass may be another route)
					continue
				}
				if mode == 'off' {
					// as before: narrow slots, no sizing, the table re-made as its groups grow
					assert wide == 0, '${name} on 1 worker (probe off): ${wide} wide tables'
					assert sized == 0, '${name} on 1 worker (probe off): ${sized} scans sized'
					assert late > 0, '${name} on 1 worker (probe off): the scan\'s table was not re-made after its first rows (${late}) — the counter does not read the route'
					assert pf == 0, '${name} on 1 worker (probe off): ${pf} chunks prefetched'
				} else {
					assert wide > 0, '${name} on 1 worker (${mode}): no table kept its codes in its slots'
					assert sized > 0, '${name} on 1 worker (${mode}): the scan\'s table was not sized from its first rows'
					assert late == 0, '${name} on 1 worker (${mode}): the scan\'s table was re-made ${late} times after its first rows'
					if mode == 'on' {
						assert pf > 0, '${name} on 1 worker: no chunk was probed with its slots prefetched'
					} else {
						assert pf == 0, '${name} on 1 worker (no prefetch): ${pf} chunks prefetched'
					}
				}
			}
		}
	}
}
