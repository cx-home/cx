module code

import os

// fused_merge_nosum_test.v — cx-core-code#309 piece 89 (merge_nosum; TPC-H q21, cx build --native):
// the run merge (fa_run_merge) of a grouping by a key in order made every merged group a zeroed
// int sum and a zeroed count of cells for each read column — q21's $supps and $lates, each a
// [?to-map] of distinct counts over ~1.5 million groups, zero-filled two arrays of total x
// columns cells (~12 MB each) that no output reads: fa_run_merge's large allocations 26 of the
// caller's 64 samples in a profile of $supps alone x30 (cell box-p-cea39, cx build --native, box-p
// arm64). A grouping with no int sum (fp.isum) now merges with none (g_fa_merge_nosum counts);
// one that sums a column (int or float: fp.isum) merges them as before. g_fa_merge_nosum_off (CX_FUSED_MERGE_NOSUM=0):
// the arrays made, as before. Every answer the walker's on 1, 4 and 5 workers, on and off.

fn fmn_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,sk,q,f,d'
	mut x := u64(309089)
	mut ok := 1
	mut left := 0
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		if left == 0 {
			ok += 1 + int(r % 3)
			left = 1 + int((r >> 8) % 7)
		}
		left--
		sb << '${ok},${(r >> 12) % 10000 + 1},${(r >> 20) % 50 + 1},${(r >> 26) % 1000}.5,${if (r >> 30) % 2 == 0 {
			'1994-01-02'
		} else {
			'1994-03-04'
		}}'
	}
	return sb.join('\n') + '\n'
}

fn fmn_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_run_merge_with_no_int_sum_makes_no_sum_arrays() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-merge-nosum-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_two_off = false
		g_fa_merge_nosum_off = false
	}
	p := os.join_path(dir, 'l.csv')
	os.write_file(p, fmn_csv(400000)) or { panic(err) }
	// the range pass and its merge are read here: a grouping of distinct counts alone is written
	// in place with no range block and no merge (piece 94, fused_agg_run_two.v), so that pass is off
	g_fa_run_two_off = true
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], f: [cast \$r.f :float], d: \$r.d}]]]\n"
	// [0] the grouping, read back as a few keys and a count; [1] 'none': no int sum (merged with none)
	cases := {
		// q21's $supps and $lates
		'supps': ['[= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]',
			'none']
		'lates': ['[= \$m [?to-map [?for [in \$l \$li] [where [> \$l.d "1994-02-01"]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]',
			'none']
		// a count and a float sum: fp.isum marks a column read only by sums, floats too (fa_plan:
		// the sum's cells ride g.isum / g.inn), so it merges with the sums, as before
		'fsum':  ['[= \$m [?to-map [?for [in \$l \$li] [= \$v \$l.f] [group-by \$l.ok] [yield (\$key, (\$count, [\$sum \$group/v]))]]]]',
			'sums']
		// an int sum and a mean of ints: merged with the sums, as before
		'isum':  ['[= \$m [?to-map [?for [in \$l \$li] [= \$v \$l.q] [group-by \$l.ok] [yield (\$key, ([\$sum \$group/v], [\$math:mean \$group/v]))]]]]',
			'sums']
	}
	read := '[?to-array [?for [in \$k [2, 3, 4, 5, 100, 1001, 50000, 99999, 150000]] [yield (\$k, [\$map:get \$m \$k])]]]'
	for name, c in cases {
		prog := head + '      ' + c[0] + '\n  (' + read + ', [\$count [\$map:keys \$m]])]'
		walk := fmn_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4, 5] {
			g_fused_workers = workers
			before := g_fa_merge_nosum
			fused := fmn_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
			if workers > 1 && c[1] == 'none' {
				assert g_fa_merge_nosum > before, '${name} on ${workers}: the run merge made the sum arrays'
			}
			if c[1] == 'sums' {
				assert g_fa_merge_nosum == before, '${name} on ${workers}: a grouping that sums a column merged with no sums'
			}
		}
		g_fa_merge_nosum_off = true
		g_fused_workers = 4
		before := g_fa_merge_nosum
		off := fmn_eval(prog, false)
		g_fa_merge_nosum_off = false
		assert walk == off, '${name} off: the answer ${off.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fa_merge_nosum == before, '${name} off: merged with no sums'
	}
}
