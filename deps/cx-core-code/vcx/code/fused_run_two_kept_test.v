module code

import os

// fused_run_two_kept_test.v — cx-core-code#309 piece 127 (run_two_kept; TPC-H q21's $lates, cx
// build --native): a grouping by an int key in order with [where]s before the group-by and one
// distinct count,
//
//   [?to-map [?for [in $l $li] [where [> $l.l_receiptdate $l.l_commitdate]] [= $s $l.l_suppkey]
//             [group-by $l.l_orderkey] [yield ($key, [$count [$distinct $group/s]])]]]
//
// listed every kept row (fs_kept_rows_cmp: the workers' rows joined on the caller's thread),
// gathered the key and the counted column from those rows into a list of their own
// (fj_gather_on) and walked that list twice (fa_run_two). In a profile of q21 x30 (cell
// box-p-cea50, box-p arm64) the join of the kept rows read 22 and the gather 34 of the query
// window's 391 caller samples. Each worker now reads its chunks' kept rows (fs_keep_chunk) and
// writes its groups — key, first row, rows, distinct values — as it meets them; the ranges'
// groups are copied to their places on the workers, and a group that two ranges share is one
// group with both ranges' rows and values. g_fa_two_kept counts the groupings answered so;
// g_fa_two_kept_off (CX_FUSED_RUN_TWO_KEPT=0): the kept rows listed and gathered, as before.
// Every answer the walker's on 1, 2, 4, 5 and 16 workers, on and off.

fn ftk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -900, runs of 1 to 9 rows and one of 150,000
// from row 70,000 on (it covers whole ranges of 4, 5 and 16 workers); `bk` = ok x 4,000,000,007;
// `sk` 0 .. 39 (the long run holds 40 values: more than the 16 a group's values are compared
// pairwise); `rd` / `cd` 0 .. 29; `r` / `c` dates of 1995 as texts (two dictionary columns).
fn ftk_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,bk,sk,rd,cd,r,c'
	mut x := u64(309127)
	mut key := i64(-900)
	mut left := 4
	for i in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = if i >= 70000 && i < 70010 { 150000 } else { int(r[1] % 9) + 1 }
		}
		left--
		sb << '${key},${key * 4000000007},${r[2] % 40},${r[0] % 30},${r[3] % 30},1995-${r[1] % 12 + 1:02}-${r[0] % 28 + 1:02},1995-${r[3] % 12 + 1:02}-${r[2] % 28 + 1:02}'
	}
	p := os.join_path(dir, 'lt.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn ftk_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], bk: [cast \$r.bk :int], sk: [cast \$r.sk :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int], r: \$r.r, c: \$r.c}]]]\n'
}

fn test_a_filtered_grouping_in_key_order_writes_its_groups_from_the_kept_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-two-kept-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_two_kept_off = false
		g_fa_scratch_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	h := ftk_head(ftk_csv(dir))
	tail := '  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$map:get \$m -899])]\n'
	// [0] the program; [1] 'kept': the groups are written from the kept rows; 'other': another pass
	cases := {
		// q21's $lates: two date texts compared
		'dates': [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.r \$l.c]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				tail,
			'kept']
		'ints':  [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				tail,
			'kept']
		// an eight-byte key, two [where]s
		'big':   [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd 3]] [where [< \$l.cd 25]] [= \$s \$l.sk] [group-by \$l.bk] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -3600000006300])]\n',
			'kept']
		// every group a record with its rows; an eight-byte counted column
		'recs':  [
			h +
				'  [?to-array [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$b \$l.bk] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/b]], c: \$count}]]]]\n',
			'kept']
		// the kept rows lie in the long run and after it: ranges that keep nothing, a group that
		// several ranges share
		'part':  [
			h +
				'  [?to-array [?for [in \$l \$li] [where [> \$l.ok -880]] [where [> \$l.rd 9]] [= \$s \$l.sk] [group-by \$l.ok] [limit 40] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], c: \$count}]]]]\n',
			'kept']
		// two distinct counts, and no [where]: the passes before
		'two':   [
			h +
				'  [?to-array [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [= \$d \$l.rd] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], b: [\$count [\$distinct \$group/d]], c: \$count}]]]]\n',
			'other']
		'all':   [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				tail,
			'other']
		// a key in no order among the kept rows (sk): the passes before
		'loose': [
			h +
				'  [?to-array [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$b \$l.ok] [group-by \$l.sk] [yield {k: \$key, a: [\$count [\$distinct \$group/b]], c: \$count}]]]]\n',
			'other']
	}
	for name, c in cases {
		prog := c[0]
		want := ftk_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_two_kept_off = off
			for w in [1, 2, 4, 5, 16] {
				g_fused_workers = w
				before := g_fa_two_kept
				got := ftk_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
				if !off && w > 1 && c[1] == 'kept' {
					assert g_fa_two_kept > before, '${name} workers ${w}: the kept rows were listed and gathered'
				}
				if off || c[1] == 'other' {
					assert g_fa_two_kept == before, '${name} workers ${w} off ${off}: the groups were written from the kept rows'
				}
				if off {
					continue
				}
				// the ranges' groups in paged scratch of their own (64 KB or more here): the same
				// answer, every mapping released
				g_fa_scratch_min = 65536
				maps := g_fa_scratch_maps
				paged := ftk_eval(prog, false)
				g_fa_scratch_min = 0
				assert paged == want, '${name} workers ${w}: the fused answer from paged groups differs from the walker\'s'
				fa_scratch_settle()
				assert g_fa_scratch_live == 0, '${name} workers ${w}: ${g_fa_scratch_live} paged arrays were not released'
				if w > 1 && w < 16 && c[1] == 'kept' {
					assert g_fa_scratch_maps > maps, '${name} workers ${w}: the ranges\' groups came from the heap'
				}
			}
		}
	}
}
