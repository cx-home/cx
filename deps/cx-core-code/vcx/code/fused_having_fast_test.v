module code

import os

// fused_having_fast_test.v — cx-core-code#309 (cx pivots TPC-H q18, cx build --native): the
// [where]s after a group-by that compare a float output (a [$sum], [$max] or [$min] of a float
// column) with a number literal are judged a range of groups at a time from the output's f64
// lane, each operand's kind read once a range — fa_having_keeps asked fa_out_int (a match, and
// for an alias a recursion) twice a group and fa_flt_at once more: at SF1 on box-p (cell
// box-p-cea29, core 4e21246b, cx build --native, W/sym29) q18's $big ([where [> [$sum $group/q]
// 300]] over 1.5 million order keys) spent fa_having_keeps 6 + fa_out_int 6 + fa_flt_at 4 worker
// ms. The answers are the walker's bytes on 1, 2, 4 and 5 workers (300,000 rows, about 120,000
// groups: the judging runs on the workers): q18's form in a [?to-map], a float literal, the
// literal on the left, >= and = and !=, two [where]s, a [where] on [$max], a [where] on an int
// output (the general route, as before), and CX_FUSED_HAVING_FAST=0 (g_fa_having_fast_off).

fn fhf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows: `ok` in order from -300 (runs of 1 to 4 rows); `q` a float 1 .. 50 with a
// fraction of quarters, `n` an int 1 .. 50
fn fhf_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,q,n'
	mut x := u64(309064)
	mut key := i64(-300)
	mut left := 2
	for _ in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 2) + 1
			left = int(r[1] % 4) + 1
		}
		left--
		sb << '${key},${r[2] % 50 + 1}.${(r[3] % 4) * 25},${r[3] % 50 + 1}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fhf_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :float], n: [cast \$r.n :int]}]]]\n'
}

fn fhf_recs(h string, where string) string {
	return h +
		'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$n \$l.n] [group-by \$l.ok] ${where} [yield {k: \$key, s: [\$sum \$group/q], c: \$count}]]]]\n'
}

fn test_a_having_on_a_float_output_and_a_literal_reads_the_f64_lane() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-having-fast-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_having_fast_off = false
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	h := fhf_head(fhf_csv(dir))
	// [0] the program, [1] 'fast': judged from the f64 lane
	progs := {
		// q18's $big: the float sum against an int literal, in a [?to-map] read back
		'q18':    [
			h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [where [> [\$sum \$group/q] 120]] [yield (\$key, [\$sum \$group/q])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$present [\$map:get \$m 999999]])]\n',
			'fast',
		]
		'flit':   [fhf_recs(h, '[where [> [\$sum \$group/q] 100.5e0]]'), 'fast']
		'left':   [fhf_recs(h, '[where [< 100 [\$sum \$group/q]]]'), 'fast']
		'ge':     [fhf_recs(h, '[where [>= [\$sum \$group/q] 101.25e0]]'), 'fast']
		'eq':     [fhf_recs(h, '[where [= [\$sum \$group/q] 50.5e0]]'), 'fast']
		'ne':     [fhf_recs(h, '[where [!= [\$sum \$group/q] 50]]'), 'fast']
		'two':    [fhf_recs(h, '[where [> [\$sum \$group/q] 60]] [where [< [\$sum \$group/q] 140.75e0]]'), 'fast']
		'max':    [fhf_recs(h, '[where [> [\$max \$group/q] 49.5e0]]'), 'fast']
		// an int output: the general route
		'int':    [fhf_recs(h, '[where [> [\$sum \$group/n] 100]]'), '']
		'mixed':  [fhf_recs(h, '[where [> [\$sum \$group/q] 60]] [where [> \$count 2]]'), '']
	}
	for name, q in progs {
		want := fhf_eval(q[0], true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fa_having_fast
			got := fhf_eval(q[0], false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if q[1] == 'fast' {
				assert g_fa_having_fast > before, '${name} workers ${w}: the [where] after the group-by read each group through fa_having_keeps'
			}
		}
	}
	// CX_FUSED_HAVING_FAST=0: the general route, the same answers
	g_fa_having_fast_off = true
	for name, q in progs {
		want := fhf_eval(q[0], true)
		g_fused_workers = 4
		before := g_fa_having_fast
		got := fhf_eval(q[0], false)
		assert got == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_having_fast == before, '${name} off: judged from the f64 lane with the switch off'
	}
}
