module code

import os

// fused_onepart_merge_test.v — https://github.com/cx-home/cx-core-code/issues/339 S1 (one-part merge; H2O g10 on one
// core). With one worker, fa_range_groups scanned ONE part, then merged it: each of the part's local groups was
// hashed into a second table (gt.find) and its first row, count and int sums pushed again. That merge is the
// identity. In the symbolised profile of g10 (box-p, `sample`, CX_FUSED_WORKERS=1, 10 M groups) it was 44 % of
// the query: `fa_range_groups > FaTable_find` 15.1 % and `fa_range_groups > array_push` 13.6 % self, plus their
// table remakes and memmoves. Now a merge of one part takes the part's groups as the merged groups:
// g_fa_onepart_runs counts it, and g_fa_merge_inserts (the groups put into the merged table or packed map)
// reads 0 on one worker. g_fa_onepart_off / CX_FA_ONEPART=0: merged as before. Every answer is the walker's
// on 1, 4 and 5 workers, on and off.

fn fop_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,s,n,m,v1,v3'
	mut x := u64(339001)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// a: 100 texts; s: 40,000 ints (a slot map's span); n: 150,000 ints (past fa_pack_span, as H2O id6);
		// m: 2,000 ints; v1 an int, v3 a float
		sb << 'id${r % 100 + 1:03},${(r >> 7) % 40000 + 1},${(r >> 9) % 150000 + 1},${(r >> 3) % 2000 + 1},${(r >> 20) % 5 + 1},${(r >> 11) % 100000}.25'
	}
	return sb.join('\n') + '\n'
}

fn fop_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_one_part_merges_into_no_second_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-onepart-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_onepart_off = false
	}
	p := os.join_path(dir, 'g.csv')
	os.write_file(p, fop_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$d [?for [in \$r \$r0] [yield {a: \$r.a, s: [cast \$r.s :int], n: [cast \$r.n :int], m: [cast \$r.m :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n"
	cases := {
		// g10's shape: a tuple key of a text and ints, a float sum and a count; ~every row its own group
		'tuple': '[?to-array [?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.a, \$r.n, \$r.m)] [yield {a: [\$nth \$key 1], n: [\$nth \$key 2], m: [\$nth \$key 3], v3: [\$sum \$group/v3], count: \$count}]]]'
		// g5's shape: one int key past fa_pack_span, int and float sums
		'wide':  '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.n] [yield {n: \$key, v1: [\$sum \$group/v1], v3: [\$sum \$group/v3]}]]]'
		// one int key within the slot map's span: an int sum and a mean of ints (g.isum / g.inn)
		'narrow': '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.s] [yield {s: \$key, v1: [\$sum \$group/v1], mv: [\$math:mean \$group/v1], count: \$count}]]]'
	}
	for name, q in cases {
		// the answer read back as its row count, a few rows and a checksum of every cell
		prog := head + '      [= \$x ' + q + ']\n  ([\$count \$x], [\$nth \$x 1], [\$nth \$x 7], [\$nth \$x [\$count \$x]], [?reduce \$x [using [?fn (\$acc \$row) [+ \$acc [?reduce [?for [in \$c [\$map:values \$row]] [yield [?if [= [\$kind-of \$c] :string] [then 1.0e0] [else [cast \$c :float]]]]] [using [?fn (\$b \$c) [+ \$b \$c]]] [init 0.0e0]]]]] [init 0.0e0]])]'
		walk := fop_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(300)}'
		for off in [false, true] {
			g_fa_onepart_off = off
			for workers in [1, 4, 5] {
				g_fused_workers = workers
				ins0 := g_fa_merge_inserts
				one0 := g_fa_onepart_runs
				fused := fop_eval(prog, false)
				assert walk == fused, '${name} on ${workers} (onepart off ${off}): the fused answer ${fused.limit(300)} differs from the walker\'s ${walk.limit(300)}'
				ins := g_fa_merge_inserts - ins0
				one := g_fa_onepart_runs - one0
				if workers == 1 && off {
					// the route is the merge of fa_range_groups: as before, the one part's groups go into the merged table
					assert ins > 0, '${name} on 1 worker (onepart off): no merge of fa_range_groups ran (inserts ${ins})'
					assert one == 0, '${name} on 1 worker (onepart off): a one-part merge ran (${one})'
				} else if workers == 1 {
					assert ins == 0, '${name} on 1 worker: the merge put ${ins} groups into a second table'
					assert one > 0, '${name} on 1 worker: no one-part merge ran'
				}
				// more workers: the answers above (their route may be another pass; a merge of 2+ parts is unchanged)
			}
		}
	}
}
