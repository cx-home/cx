module code

import os

// fused_scratch_test.v — cx-core-code#309 (cx pivots TPC-H q21, q07, q05 and q20, cx build
// --native): a grouped pass's worker keeps the vectors of a chunk's keys and comparison operands —
// a lookup's values, value indexes and missing marks (fl_lookup_kept), a slice's indexes
// (fl_slice_kept), a plain int key field widened — and hands the same ones to its next chunk
// (FlScratch): they are read inside the chunk's loop and nothing keeps them after it. Before, each
// was a fresh array a chunk and a vector (512 KB, 256 KB and 64 KB at 65,536 rows) from the heap's
// large spans, taken under one lock by every worker and zero-filled: at SF1 on box-p (cell
// box-p-cea21, core 232877be, 1 ms samples) q21's scan workers spent 102 of their 120 ms taking
// them (fl_lookup_kept 74), q07's 84 of 118 (fl_lookup_kept 30), q05's 85 of 173, q20's 89 of 172
// (the two int key fields 36). The answers stay the walker's bytes on 1 worker (four chunks, the
// vectors handed on three times) and on 4.

fn fsx_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,sk,ok2,t,st,nm,d,p,disc'
	mut x := u64(309031)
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

fn fsx_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fsx_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], sk: [cast \$r.sk :int], ok2: [cast \$r.ok2 :int], t: [cast \$r.t :int], st: \$r.st, nm: \$r.nm, d: \$r.d, p: [cast \$r.p :float], disc: [cast \$r.disc :float]}]]]\n" +
		'      [= \$supn [?for-map [in \$x \$o] [where [<= \$x.id 1000]] [where [< \$x.t 12]] [yield-map \$x.id \$x.nm]]]\n' +
		'      [= \$supt [?for-map [in \$x \$o] [where [<= \$x.id 1000]] [where [< \$x.t 12]] [yield-map \$x.id \$x.t]]]\n' +
		'      [= \$ordn [?for-map [in \$x \$o] [where [= \$x.st "F"]] [where [< \$x.t 13]] [yield-map \$x.id \$x.nm]]]\n' +
		'      [= \$tv [?for-map [in \$x \$o] [yield-map \$x.id \$x.t]]]\n'
}

fn test_a_scan_worker_hands_its_key_and_comparison_vectors_to_its_next_chunk() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-scratch-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_scr_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fsx_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fsx_head(p)
	// [0] the program, [1] 'own': on one worker the pass hands a vector on (g_fl_scr_reuses)
	progs := {
		// q07: two probes, two text lookups compared, a tuple key of them and a slice, a float sum
		'q07':  ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1995-01-01"]] [where [<= \$c.d "1996-12-31"]] [where [\$present [\$map:get \$supn \$c.sk]]] [where [\$present [\$map:get \$ordn \$c.ok2]]] [= \$sn [\$map:get \$supn \$c.sk]] [= \$cn [\$map:get \$ordn \$c.ok2]] [where [not [= \$sn \$cn]]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by (\$sn, \$cn, [\$str:slice \$c.d 1 4])] [order-by \$key] [yield {a: [\$nth \$key 1], b: [\$nth \$key 2], y: [cast [\$nth \$key 3] :int], rev: [\$sum \$group/vol], n: \$count}]]]', 'own']
		// q21's $ans: int lookups compared with literals, the key a text lookup
		'q21':  ['[?to-array [?for [in \$c \$o] [where [> \$c.d "1997-06-01"]] [where [\$present [\$map:get \$supn \$c.sk]]] [where [> [\$map:get \$tv \$c.ok2] 13]] [where [= [\$map:get \$tv \$c.id] 10]] [group-by [\$map:get \$supn \$c.sk]] [order-by \$count desc \$key] [limit 100] [yield {s: \$key, n: \$count}]]]', 'own']
		// q20's $shipped: two int fields the key, a float summed, under a probe
		'q20':  ['[\$count [?to-map [?for [in \$c \$o] [where [>= \$c.d "1994-01-01"]] [where [< \$c.d "1995-01-01"]] [where [\$present [\$map:get \$ordn \$c.ok2]]] [= \$q \$c.p] [group-by (\$c.sk, \$c.t)] [yield (\$key, [\$sum \$group/q])]]]]', '']
		'q20s': ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1994-01-01"]] [where [\$present [\$map:get \$ordn \$c.ok2]]] [= \$q \$c.p] [group-by (\$c.t, \$c.sk)] [order-by \$key] [limit 50] [yield {t: [\$nth \$key 1], sk: [\$nth \$key 2], sq: [\$sum \$group/q], n: \$count}]]]', '']
		// an int lookup summed beside a float column (a summed column's vector is not the worker's)
		'sum':  ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1998-01-01"]] [where [\$present [\$map:get \$ordn \$c.ok2]]] [= \$v [\$map:get \$tv \$c.ok2]] [= \$q \$c.p] [group-by \$c.st] [order-by \$key] [yield {st: \$key, sv: [\$sum \$group/v], sq: [\$sum \$group/q], n: \$count}]]]', '']
		// a default for a key the table does not hold; a kept row whose key it does not hold
		'else': ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1998-01-01"]] [where [= \$c.st "F"]] [= \$v [?else [\$map:get \$supt \$c.sk] 0]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, sv: [\$sum \$group/v], n: \$count}]]]', '']
		'miss': ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1998-01-01"]] [where [= \$c.st "F"]] [= \$v [\$map:get \$supt \$c.sk]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, sv: [\$sum \$group/v], n: \$count}]]]', '']
		// a lookup the key under a comparison of a lookup that misses in some chunks' kept rows only
		'part': ['[?to-array [?for [in \$c \$o] [where [= \$c.t 10]] [where [= \$c.st "F"]] [where [\$present [\$map:get \$supt \$c.sk]]] [where [>= [\$map:get \$tv \$c.ok2] 12]] [group-by ([\$map:get \$supn \$c.sk], [\$str:slice \$c.d 1 7])] [order-by \$key] [limit 80] [yield {k: \$key, n: \$count}]]]', 'own']
		// most rows kept: every row's vectors
		'wide': ['[?to-array [?for [in \$c \$o] [where [>= \$c.d "1992-06-01"]] [= \$sn [\$map:get \$tv \$c.ok2]] [= \$vol [* \$c.p [- 1 \$c.disc]]] [group-by (\$sn, [\$str:slice \$c.d 1 4])] [order-by \$key] [yield {a: [\$nth \$key 1], y: [\$nth \$key 2], rev: [\$sum \$group/vol], n: \$count}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fsx_eval(prog, true)
		if name != 'miss' {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_scr_reuses
			fused := fsx_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'own' && workers == 1 {
				assert g_fl_scr_reuses > before, '${name}: the worker handed no vector to its next chunk'
			}
		}
		// the switch: a fresh vector a chunk, the same bytes
		g_fl_scr_off = true
		g_fused_workers = 1
		before := g_fl_scr_reuses
		fused := fsx_eval(prog, false)
		g_fl_scr_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_scr_reuses == before, '${name} off: a vector was handed on'
	}
}
