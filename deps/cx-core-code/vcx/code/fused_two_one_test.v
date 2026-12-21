module code

import os

// fused_two_one_test.v — cx-core-code#309 piece 106 (two_one; TPC-H q21's $supps and $lates, cx
// build --native): run_two's fill (fa_two_fill) walked each group's rows through a list of
// distinct counts — per row a loop over the counts, each cell read by a width switch, each
// value pushed through a growable array — though q21's two groupings count one column: in a
// profile of q21 x20 on the pieces' tree (cell box-1-cea48, box-1 arm64) fa_two_fill's own
// samples were 82 of the caller's 477 (the caller works a range too). A grouping of ONE
// distinct count now fills its groups by fa_two_fill1: the key and the counted column read at
// their widths in typed loops, a group's first sixteen distinct values held in a fixed array,
// past that every value kept and sorted once (as before). g_fa_two_one counts such fills;
// g_fa_two_one_off (CX_FUSED_TWO_ONE=0): the list's fill, as before. Every answer the walker's
// on 1, 2, 4, 5 and 16 workers, on and off.

fn fto_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -900, runs of 1 to 9 rows and one of 150,000
// from row 70,000 on (it covers whole ranges of 4, 5 and 16 workers); `bk` = ok x 4,000,000,007
// (an eight-byte key in the same order); `sk` 0 .. 39 (the long run holds 40 values: more than
// the 16 a group's values are compared pairwise), `n` -20 .. 19, `q` 1 .. 50
fn fto_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,bk,sk,n,q,rd,cd'
	mut x := u64(309094)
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
		sb << '${key},${key * 4000000007},${r[2] % 40},${i64(r[3] % 40) - 20},${r[1] % 50 + 1},${r[0] % 30},${r[3] % 30}'
	}
	p := os.join_path(dir, 'lt.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fto_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], bk: [cast \$r.bk :int], sk: [cast \$r.sk :int], n: [cast \$r.n :int], q: [cast \$r.q :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int]}]]]\n'
}

fn test_a_grouping_of_one_distinct_count_fills_by_the_typed_loop() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-two-one-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_two_one_off = false
	}
	caps_set_all()
	effects_trace_disable()
	h := fto_head(fto_csv(dir))
	// [0] the program; [1] 'one': fa_two_fill1 fills, 'list': the list's fill
	cases := {
		'map':   [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$map:get \$m -899])]\n',
			'one']
		'lates': [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900])]\n',
			'one']
		// an eight-byte key, a signed counted column
		'big':   [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$d \$l.n] [group-by \$l.bk] [yield (\$key, [\$count [\$distinct \$group/d]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -3600000006300])]\n',
			'one']
		// an eight-byte counted column, every group a record with its count
		'wide':  [
			h +
				'  [?to-array [?for [in \$l \$li] [= \$b \$l.bk] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/b]], c: \$count}]]]]\n',
			'one']
		// two distinct counts: the list's fill
		'two':   [
			h +
				'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$d \$l.n] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], b: [\$count [\$distinct \$group/d]], c: \$count}]]]]\n',
			'list']
	}
	for name, c in cases {
		prog := c[0]
		want := fto_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_two_one_off = off
			for w in [1, 2, 4, 5, 16] {
				g_fused_workers = w
				before := g_fa_two_one
				got := fto_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
				if !off && w > 1 && c[1] == 'one' {
					assert g_fa_two_one > before, '${name} workers ${w}: the groups were filled through the list'
				}
				if off || c[1] == 'list' {
					assert g_fa_two_one == before, '${name} workers ${w} off ${off}: the typed loop filled'
				}
			}
		}
	}
}
