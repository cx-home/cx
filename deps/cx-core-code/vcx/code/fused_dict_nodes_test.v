module code

import os

// fused_dict_nodes_test.v — cx-core-code#309 (cx pivots TPC-H q07 / q21, cx build --native): a
// grouped pass's worker makes a dictionary text column's entry nodes once for the chunks that
// share that dictionary (a loaded list's do), in its own scratch (fused_scratch.v), not a fresh
// array of every entry's node a chunk: fl_vec's dictionary branch made one for a key, a
// comparison's operand and a slice's source (fl_slice_kept, which reads none of them), from the
// heap's large spans under its one lock — at SF1 on box-p (cell box-p-cea29, core 4e21246b, cx build
// --native, W/sym29) q07's fl_scan workers waited on that lock 19 of their 76 ms, 6 of them under
// q07's [$str:slice $l.l_shipdate 1 4]. The answers are the walker's bytes on 1, 2, 4 and 5 workers
// (300,000 rows, five chunks): a text key, a slice of a text as a key (q07's), a text key beside a
// text comparison against a literal, two text keys; and CX_FUSED_DICT_NODES=0
// (g_fl_dict_nodes_off).

fn fdn_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows: `nm` one of 30 names, `md` one of 12 modes, `sd` a 'YYYY-MM-DD' date of
// 1993-1998, `q` 1 .. 50
fn fdn_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'nm,md,sd,q'
	mut x := u64(309060)
	for _ in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		y := 1993 + r[2] % 6
		m := r[2] / 6 % 12 + 1
		d := r[3] % 28 + 1
		sb << 'name${r[0] % 30},mode${r[1] % 12},${y}-${m:02}-${d:02},${r[3] % 50 + 1}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fdn_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {nm: \$r.nm, md: \$r.md, sd: \$r.sd, q: [cast \$r.q :int]}]]]\n'
}

fn test_a_worker_makes_a_dictionary_s_nodes_once() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dict-nodes-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_dict_nodes_off = false
	}
	caps_set_all()
	effects_trace_disable()
	h := fdn_head(fdn_csv(dir))
	progs := {
		// a text key, a sum
		'key':   h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.nm] [yield {k: \$key, c: \$count, sq: [\$sum \$group/q]}]]]]\n'
		// q07's year: a slice of a text as a key
		'slice': h +
			'  [?to-array [?for [in \$l \$li] [where [< \$l.q 40]] [= \$q \$l.q] [group-by ([\$str:slice \$l.sd 1 4], \$l.md)] [yield {k: \$key, c: \$count, sq: [\$sum \$group/q]}]]]]\n'
		// a text key beside a comparison of a text with a literal
		'cmp':   h +
			'  [?to-array [?for [in \$l \$li] [where [>= \$l.sd "1995-06-01"]] [group-by \$l.md] [yield {k: \$key, c: \$count}]]]]\n'
		// two text keys
		'two':   h +
			'  [?to-array [?for [in \$l \$li] [group-by (\$l.nm, \$l.md)] [yield {k: \$key, c: \$count}]]]]\n'
	}
	for name, prog in progs {
		want := fdn_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fl_dict_nodes_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				got := fdn_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
			}
		}
	}
	g_fl_dict_nodes_off = false
	// on 2 workers each range is two or three chunks of one dictionary: a later chunk's nodes
	// are the worker's from its first (q07's form runs in the grouped pass, fl_scan; a plain text
	// key may be the aggregate kernels' — their answers are asserted above)
	g_fused_workers = 2
	for name in ['slice'] {
		before := g_fl_dict_nodes_reused
		fdn_eval(progs[name], false)
		assert g_fl_dict_nodes_reused > before, '${name} workers 2: every chunk made its dictionary\'s nodes (reused ${g_fl_dict_nodes_reused - before}, scratch reuses ${g_fl_scr_reuses})'
	}
	// the switch
	g_fl_dict_nodes_off = true
	off0 := g_fl_dict_nodes_reused
	fdn_eval(progs['key'], false)
	assert g_fl_dict_nodes_reused == off0, 'key workers 2 off: CX_FUSED_DICT_NODES=0 reused nodes'
}
