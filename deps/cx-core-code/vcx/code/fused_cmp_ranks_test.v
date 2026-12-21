module code

import os

// fused_cmp_ranks_test.v — cx-core-code#309 (cx pivots TPC-H q04, q21 and q12, cx build --native):
// a [where] that compares two dictionary text fields of the row (q04's and q21's
// [< $l.l_commitdate $l.l_receiptdate]) is judged on each entry's rank in the two dictionaries'
// joint order — one u32 an entry, made once a worker while the chunks share their dictionaries
// (fcr_rank_fill) — so a row is two indices, two ranks and one comparison with no branch. Each row
// compared two entries' 24-byte keys (hi word, lo word, length) with a branch a field: at SF1 on
// box-p (cell box-p-cea28, core b5fa5153, cx build --native, 1 ms samples) q04's fcr_keep was 31 of
// the selection workers' 49 ms. The answers are the walker's bytes on 1 and 4 workers with the
// ranks on and off (CX_FUSED_CMP_RANKS=0, g_fcr_rank_off): every operator and its [not], dates,
// texts that are one another's start, upper and lower case, equal texts in both columns, a column
// against itself (one dictionary), two comparisons in a row.

fn fcrr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,c,r,a,b'
	mut x := u64(309052)
	words := ['a', 'ab', 'abc', 'abd', 'b', 'ba', 'B', 'abcd', 'c', 'ab ', 'zzzzzzzzzzzzzzzz', 'A']
	for i in 0 .. rows {
		mut q := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			q[j] = x >> 33
		}
		cd := '199${q[0] % 7 + 2}-0${q[1] % 9 + 1}-${q[2] % 19 + 10}'
		rd := if q[3] % 9 == 0 { cd } else { '199${q[3] % 7 + 2}-0${q[4] % 9 + 1}-${q[5] % 19 + 10}' }
		sb << '${i * 4 + 1},${int(q[0] % u64(rows / 4)) + 1},${q[1] % 7 + 10},${cd},${rd},${words[q[2] % 12]},${words[q[4] % 11]}'
	}
	return sb.join('\n') + '\n'
}

fn fcrr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_comparison_of_two_dictionary_texts_is_judged_by_joint_rank() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cmp-ranks-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fcr_rank_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fcrr_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], fk: [cast \$r.fk :int], t: [cast \$r.t :int], c: \$r.c, r: \$r.r, a: \$r.a, b: \$r.b}]]]\n'
	mut wheres := map[string]string{}
	for op in ['<', '<=', '>', '>=', '=', '!='] {
		wheres['date ${op}'] = '[where [${op} \$l.c \$l.r]]'
		wheres['word ${op}'] = '[where [${op} \$l.a \$l.b]]'
		wheres['not ${op}'] = '[where [not [${op} \$l.r \$l.c]]]'
	}
	wheres['two'] = '[where [< \$l.c \$l.r]] [where [>= \$l.a \$l.b]]'
	wheres['self'] = '[where [<= \$l.c \$l.c]] [where [!= \$l.a \$l.b]]'
	for name, w in wheres {
		// q04's form: the kept rows' keys to a map, read back by a second pass
		prog := head +
			'  [?let [= \$late [?to-map [?for [in \$l \$o] ${w} [group-by \$l.fk] [yield (\$key, true)]]]]\n' +
			'    [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$late \$x.ok]]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]]]'
		walk := fcrr_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for off in [false, true] {
			g_fcr_rank_off = off
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fcr_ranked
				fused := fcrr_eval(prog, false)
				assert walk == fused, '${name} on ${workers} off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if off {
					assert g_fcr_ranked == before, '${name} on ${workers}: CX_FUSED_CMP_RANKS=0 judged by joint rank'
				} else {
					assert g_fcr_ranked > before, '${name} on ${workers}: no chunk was judged by joint rank'
				}
			}
		}
	}
}
