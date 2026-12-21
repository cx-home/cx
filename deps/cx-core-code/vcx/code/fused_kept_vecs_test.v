module code

import os

// fused_kept_vecs_test.v — cx-core-code#309 (cx pivots TPC-H q07 and q21, cx build --native): a
// grouped pass judges its [where]s' selection first and reads a chunk's lookups ([$map:get M K] of
// a plain int key field) and text slices for the KEPT rows only when they are at most one row in
// four (fl_vec_kept: fl_lookup_kept, fl_slice_kept). Before, every vector was read for every row
// of the chunk and the selection applied after: q07 at SF1 on box-p (cell box-p-cea19, core
// 56f03b2b, 1 ms samples) probed four tables and sliced one date for each of 6 M lines to group
// the 2 in 1,000 its [where]s keep — fl_lookup_direct 109 and fl_slice_vec 59 of the scan workers'
// ~250 working samples; q21's $ans three tables (fl_lookup_direct 101).
// A lookup never refuses for a row (a key the table does not hold is the row's missing mark,
// judged on the kept rows as before) and a slice is a text, so a row no [where] kept leaves
// nothing unjudged: the answers stay the walker's bytes on 1 and 4 workers.

fn fkv_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,sk,ok2,t,st,nm,d,p,disc'
	mut x := u64(309025)
	names := ['FRANCE', 'GERMANY']
	for i in 0 .. rows {
		mut r := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		st := if r[1] % 2 == 0 { 'F' } else { 'O' }
		sb << '${i + 1},${r[0] % 1000 + 1},${r[2] % u64(rows) + 1},${r[3] % 7 + 10},${st},${names[r[4] % 2]},199${r[5] % 7 + 2}-${r[4] % 12 + 1:02}-${r[3] % 28 + 1:02},${f64(r[2] % 1000000) / 100.0:.2f},0.0${r[0] % 10}'
	}
	return sb.join('\n') + '\n'
}

fn fkv_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fkv_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], sk: [cast \$r.sk :int], ok2: [cast \$r.ok2 :int], t: [cast \$r.t :int], st: \$r.st, nm: \$r.nm, d: \$r.d, p: [cast \$r.p :float], disc: [cast \$r.disc :float]}]]]\n" +
		'      [= \$supn [?for-map [in \$x \$o] [where [<= \$x.id 1000]] [where [< \$x.t 12]] [yield-map \$x.id \$x.nm]]]\n' +
		'      [= \$supt [?for-map [in \$x \$o] [where [<= \$x.id 1000]] [where [< \$x.t 12]] [yield-map \$x.id \$x.t]]]\n' +
		'      [= \$ordn [?for-map [in \$x \$o] [where [= \$x.st "F"]] [where [< \$x.t 13]] [yield-map \$x.id \$x.nm]]]\n' +
		'      [= \$tv [?for-map [in \$x \$o] [yield-map \$x.id \$x.t]]]\n'
}

fn test_a_selective_chunk_reads_its_lookups_and_slices_for_the_kept_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-kept-vecs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fkv_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fkv_head(p)
	// [0] the program, [1] 'kept': the pass reads kept rows only (g_fl_kept_vecs); 'all': it must not
	progs := {
		// q07: two probes, two text lookups compared, a tuple key of them and a slice, a float sum
		'q07':   ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1995-01-01"]] [where [<= \$c.d "1996-12-31"]] [where [\$present [\$map:get \$supn \$c.sk]]] [where [\$present [\$map:get \$ordn \$c.ok2]]] [= \$sn [\$map:get \$supn \$c.sk]] [= \$cn [\$map:get \$ordn \$c.ok2]] [where [not [= \$sn \$cn]]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by (\$sn, \$cn, [\$str:slice \$c.d 1 4])] [order-by \$key] [yield {a: [\$nth \$key 1], b: [\$nth \$key 2], y: [cast [\$nth \$key 3] :int], rev: [\$sum \$group/vol], n: \$count}]]]', 'kept']
		// q21's $ans: int lookups compared with literals, the key a text lookup
		'q21':   ['[?to-array [?for [in \$c \$o] [where [> \$c.d "1997-06-01"]] [where [\$present [\$map:get \$supn \$c.sk]]] [where [> [\$map:get \$tv \$c.ok2] 13]] [where [= [\$map:get \$tv \$c.id] 10]] [group-by [\$map:get \$supn \$c.sk]] [order-by \$count desc \$key] [limit 100] [yield {s: \$key, n: \$count}]]]', 'kept']
		// an int lookup summed beside a float column
		'sum':   ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1998-01-01"]] [where [\$present [\$map:get \$ordn \$c.ok2]]] [= \$v [\$map:get \$tv \$c.ok2]] [= \$q \$c.p] [group-by \$c.st] [order-by \$key] [yield {st: \$key, sv: [\$sum \$group/v], sq: [\$sum \$group/q], n: \$count}]]]', '']
		// a default for a key the table does not hold
		'else':  ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1998-01-01"]] [where [= \$c.st "F"]] [= \$v [?else [\$map:get \$supt \$c.sk] 0]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, sv: [\$sum \$group/v], n: \$count}]]]', '']
		// a kept row whose key the table does not hold: the walker's absence
		'miss':  ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1998-01-01"]] [where [= \$c.st "F"]] [= \$v [\$map:get \$supt \$c.sk]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, sv: [\$sum \$group/v], n: \$count}]]]', '']
		// the slice alone as the key
		'year':  ['[?to-array [?for [in \$c \$o] [where [= \$c.t 10]] [where [= \$c.st "F"]] [= \$q \$c.p] [group-by [\$str:slice \$c.d 1 7]] [order-by \$key] [yield {ym: \$key, sq: [\$sum \$group/q], n: \$count}]]]', '']
		// most rows kept: every row's vectors, as before
		'wide':  ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1992-06-01"]] [= \$sn [\$map:get \$tv \$c.ok2]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by (\$sn, [\$str:slice \$c.d 1 4])] [order-by \$key] [yield {a: [\$nth \$key 1], y: [\$nth \$key 2], rev: [\$sum \$group/vol], n: \$count}]]]', 'all']
		// no [where]: every row
		'none':  ['[?to-array [?for [in \$c \$o] [= \$sn [\$map:get \$tv \$c.ok2]] [= \$q \$c.p] [group-by \$sn] [order-by \$key] [yield {a: \$key, sq: [\$sum \$group/q], n: \$count}]]]', 'all']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fkv_eval(prog, true)
		if name != 'miss' {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_kept_vecs
			runs := g_fused_runs
			fused := fkv_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'kept' {
				assert g_fused_runs > runs, '${name} on ${workers}: no fused pass took the comprehension'
				assert g_fl_kept_vecs > before, '${name} on ${workers}: the lookups were read for every row'
			} else if q[1] == 'all' {
				assert g_fl_kept_vecs == before, '${name} on ${workers}: a chunk that keeps most rows read kept rows only'
			}
		}
	}
}
