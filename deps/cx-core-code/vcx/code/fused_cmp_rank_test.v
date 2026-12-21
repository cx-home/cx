module code

import os

// fused_cmp_rank_test.v — cx-core-code#309 (cx pivots TPC-H q04, q21 and q12, cx build --native): a
// [where] that compares two text fields of the row, each a dictionary column,
//
//   [= $late [?to-map [?for [in $l $li] [where [< $l.l_commitdate $l.l_receiptdate]]
//              [group-by $l.l_orderkey] [yield ($key, true)]]]]
//
// is judged by the two dictionaries' entries read once a worker as fixed keys (sixteen bytes and
// the length, ordered as sf_cmp_text orders the texts): a row is two indices and one comparison
// of keys. The selection (fs_kept_range) read each
// row's two texts through their dictionaries and compared the bytes, and made every dictionary
// entry's node once a chunk for a comparison that reads none: at SF1 on box-p (cell box-p-cea21,
// core 232877be, 1 ms samples) q04's workers spent 57 of their 138 ms under the comparison and 25
// making the nodes, the caller waiting 9 of the query's 28 ms; q21 runs the same [where] three
// times. The answers stay the walker's bytes on 1 and 4 workers: every operator and its [not],
// texts that are one another's start, two comparisons in a row, a comparison after one of two int
// fields, a column of texts no dictionary holds, texts past sixteen bytes.

fn fcr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,c,r,a,b,u,la,lb'
	mut x := u64(309030)
	// texts that are one another's start, and equal ones in both columns
	words := ['a', 'ab', 'abc', 'abd', 'b', 'ba', 'B', 'abcd', 'c', 'ab ']
	for i in 0 .. rows {
		mut q := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			q[j] = x >> 33
		}
		// c, r: q04's commit and receipt dates, about one row in nine the same day
		cd := '199${q[0] % 7 + 2}-0${q[1] % 9 + 1}-${q[2] % 19 + 10}'
		rd := if q[3] % 9 == 0 { cd } else { '199${q[3] % 7 + 2}-0${q[4] % 9 + 1}-${q[5] % 19 + 10}' }
		sb << '${i * 4 + 1},${int(q[0] % u64(rows / 4)) + 1},${q[1] % 7 + 10},${cd},${rd},${words[q[2] % 10]},${words[q[4] % 10]},u${q[5]}x${i},a text of more than sixteen bytes ${q[1] % 5},a text of more than sixteen bytes ${q[3] % 6}'
	}
	return sb.join('\n') + '\n'
}

fn fcr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fcr_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], fk: [cast \$r.fk :int], t: [cast \$r.t :int], t2: [cast \$r.t :int], c: \$r.c, r: \$r.r, a: \$r.a, b: \$r.b, u: \$r.u, la: \$r.la, lb: \$r.lb}]]]\n"
}

// fcr_q04 and fcr_q21 are the two queries' forms: the kept rows grouped to a map of the key.
fn fcr_q04(w string) string {
	return '  [?let [= \$late [?to-map [?for [in \$l \$o] ${w} [group-by \$l.fk] [yield (\$key, true)]]]]\n' +
		'    [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$late \$x.ok]]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]]'
}

fn fcr_q21(w string) string {
	return '  [?let [= \$lates [?to-map [?for [in \$l \$o] ${w} [= \$s \$l.t] [group-by \$l.fk] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
		'    [?to-array [?for [in \$x \$o] [where [= [\$map:get \$lates \$x.ok] 2]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]]'
}

fn test_a_comparison_of_two_dictionary_texts_is_judged_by_rank() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cmp-rank-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fcr_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fcr_head(p)
	mut wheres := map[string]string{}
	for op in ['<', '<=', '>', '>=', '=', '!='] {
		// the dates, and the texts that are one another's start
		wheres['date ${op}'] = '[where [${op} \$l.c \$l.r]]'
		wheres['word ${op}'] = '[where [${op} \$l.a \$l.b]]'
		wheres['not ${op}'] = '[where [not [${op} \$l.r \$l.c]]]'
	}
	// two comparisons in a row; a column against itself
	wheres['two'] = '[where [< \$l.c \$l.r]] [where [>= \$l.a \$l.b]]'
	wheres['self'] = '[where [<= \$l.c \$l.c]] [where [!= \$l.a \$l.b]]'
	for name, w in wheres {
		for form in ['q04', 'q21'] {
			prog := head + if form == 'q04' { fcr_q04(w) } else { fcr_q21(w) } + ']'
			walk := fcr_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${form} ${name}: ${walk.limit(200)}'
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fcr_chunks
				fused := fcr_eval(prog, false)
				assert walk == fused, '${form} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fcr_chunks > before, '${form} ${name} on ${workers}: no chunk\'s comparison was judged by rank'
			}
		}
	}
}

fn test_a_comparison_the_ranks_do_not_take_is_judged_as_before() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cmp-rank-rest-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fcr_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fcr_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fcr_head(p)
	wheres := {
		// a comparison of two int fields first: the texts' is judged after it, on the rows it keeps
		'after': '[where [= \$l.t \$l.t2]] [where [< \$l.c \$l.r]]'
		// then one of ints: by rank, then as before
		'then':  '[where [< \$l.c \$l.r]] [where [<= \$l.t \$l.t2]] [where [!= \$l.a \$l.b]]'
		// a text no dictionary holds (a value a row), against a dictionary's and against itself
		'utf8':  '[where [> \$l.u \$l.a]]'
		'utf8s': '[where [= \$l.u \$l.u]] [where [< \$l.a \$l.b]]'
		// dictionaries with a text past sixteen bytes: no key is made of them
		'long':  '[where [< \$l.la \$l.lb]]'
		'longs': '[where [>= \$l.la \$l.lb]] [where [< \$l.c \$l.r]]'
		'mixed': '[where [< \$l.a \$l.lb]]'
	}
	for name, w in wheres {
		for form in ['q04', 'q21'] {
			prog := head + if form == 'q04' { fcr_q04(w) } else { fcr_q21(w) } + ']'
			walk := fcr_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${form} ${name}: ${walk.limit(200)}'
			for workers in [1, 4] {
				g_fused_workers = workers
				fused := fcr_eval(prog, false)
				assert walk == fused, '${form} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			}
		}
	}
	// the switch: every comparison read as before, the same bytes
	prog := head + fcr_q04('[where [< \$l.c \$l.r]]') + ']'
	walk := fcr_eval(prog, true)
	g_fcr_off = true
	g_fused_workers = 4
	before := g_fcr_chunks
	fused := fcr_eval(prog, false)
	assert walk == fused, 'off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
	assert g_fcr_chunks == before, 'off: a comparison was judged by rank'
}
