module code

import os

// fused_run_keys_test.v — cx-core-code#309 (the column engine for cx pivots): a grouping by one
// int key in order (the run pass, fused_run_groups_test.v) hands what it already holds on. TPC-H
// q21's $supps and $lates are [?to-map]s of 1.5 million order keys, each a run:
//
//   - the map's table (fa_int_to_map) gathered every group's key cell again from the list at the
//     group's first row, 65,536 rows a gather, and copied the keys and the counts into new arrays
//     a group at a time through the answer's order — the groups' own order when no [order-by],
//     [limit] or [where] after the grouping reorders them (27 of the caller's 91 serial ms of
//     188, cx build --native, box-p arm64, 1 ms samples, cell box-p-cea19 at 56f03b2b). The run
//     pass read each group's key when it opened the group: the merge keeps them (FaGroups.dkeys)
//     and the map takes the keys and the folded ints as they are.
//   - the scan (fa_scan) pushed each new group onto seven arrays, each grown by doubling: a copy
//     and a large allocation under the heap's one lock a growth (the scan workers' allocator
//     samples: 155 of 950 ms). A range now sizes them from the groups its first chunk opened.
//
//   - the merge (fa_run_merge) copied every range's groups — first rows, counts, keys — into the
//     merged arrays a group at a time on the caller's thread (piece 72, merge_par: 2-3 of the
//     caller's ~45 query samples a map, cell box-p-cea32, cx build --native, box-p, sym31/q21). Each
//     range's groups land at their own place (the ranges' offsets are a prefix over their counts),
//     so with fa_run_merge_par_min groups or more each range copies its own on a worker
//     (g_fa_run_merge_par) and the caller adds only a run's count across two ranges.
//
// The answers stay the walker's bytes on 1 and 4 workers: runs across chunk and worker boundaries,
// a map read back by its keys, a grouping whose answer is reordered ([order-by], a [where] after
// the grouping), sums and counts.

fn frk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks: on 4 workers the last range holds two): `ok` in order (runs of 1 to 7
// rows; from row 262,144 on, that range's second chunk, a new key every row — more groups than its
// first chunk's rate sized), `sk` a small int, `q` 1 .. 50
fn frk_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,q'
	mut x := u64(309020)
	mut key := i64(-700)
	mut left := 3
	for i in 0 .. 300000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = if i >= 262144 { 1 } else { int(r[1] % 7) + 1 }
		}
		left--
		sb << '${key},${r[2] % 40},${r[1] % 50 + 1}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frk_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int]}]]]\n'
}

// what reads map $m back: its size, its values, single keys, and q21's read by the grouping's key
const frk_reads = '      [= \$big [?to-array [?for [in \$l \$li] [where [> [\$map:get \$m \$l.ok] 3]] [= \$q \$l.q] [group-by \$l.sk] [order-by \$key] [yield {s: \$key, c: \$count, q: [\$sum \$group/q]}]]]]\n' +
	'  (\$big, [\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -700], [\$map:get \$m -699], [\$present [\$map:get \$m 99999999]], [?to-array [?for [in \$k [\$map:keys \$m]] [where [< \$k -690]] [yield (\$k, [\$map:get \$m \$k])]]])]\n'

fn test_a_run_pass_hands_the_map_its_keys_and_sizes_its_groups_once() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-keys-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_two_off = false
	}
	// the range pass and its merge are read here: a grouping of distinct counts alone is written
	// in place with no range block and no merge (piece 94, fused_agg_run_two.v), so that pass is off
	g_fa_run_two_off = true
	caps_set_all()
	effects_trace_disable()
	h := frk_head(frk_csv(dir))
	progs := {
		// q21's $supps: a count of distinct values a key (an answer the kernels fold)
		'distinct': h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			frk_reads
		// the groups' counts and an int sum (read from the groups, not from an answer)
		'count':    h + '      [= \$m [?to-map [?for [in \$l \$li] [group-by \$l.ok] [yield (\$key, \$count)]]]]\n' +
			frk_reads
		'sum':      h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [yield (\$key, [\$sum \$group/q])]]]]\n' +
			frk_reads
		// an answer in another order than the groups': the keys and values are placed by it
		'ordered':  h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [order-by \$count desc \$key] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			frk_reads
		// some groups dropped after the grouping
		'having':   h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [where [> \$count 2]] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$present [\$map:get \$m -700]], [\$present [\$map:get \$m -699]], [?to-array [?for [in \$k [\$map:keys \$m]] [where [< \$k -650]] [yield (\$k, [\$map:get \$m \$k])]]])]\n'
	}
	for name, prog in progs {
		want := frk_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			g_fa_run_groups = 0
			g_fa_run_keys = 0
			g_fa_run_sized = 0
			g_fa_run_merge_par = 0
			maps0 := g_fa_map_runs
			got := frk_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			// an answer reordered or filtered after the grouping: its bytes only
			if name in ['ordered', 'having'] {
				continue
			}
			assert g_fa_map_runs > maps0, '${name} workers ${w}: the [?to-map] kept no table beside its map'
			// the run pass is the folded answer's ('distinct'): a grouping with no folded column
			// ('count') reads its groups from the table pass, as before
			if w > 1 && name == 'distinct' {
				assert g_fa_run_groups > 0, '${name} workers ${w}: the groups of a key in order were not found as runs'
				assert g_fa_run_keys > 0, '${name} workers ${w}: the map gathered its keys again from the list'
				assert g_fa_run_sized > 0, '${name} workers ${w}: the run pass grew its groups\' arrays a group at a time'
				// ~103,000 groups: the ranges' groups are copied on the workers
				assert g_fa_run_merge_par > 0, '${name} workers ${w}: the run merge copied the ranges\' groups on the caller'
			}
		}
	}
}
