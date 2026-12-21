module code

import os

// fused_scr_arena_test.v — cx-core-code#309 piece 140 (scr_arena; TPC-H q21's $ans, cx build
// --native): a grouped scan's worker (fl_scan) keeps the vectors of its chunk's keys and
// comparison operands and hands them to its next chunk (fused_scratch.v) — but each worker made
// them from the heap at its first chunk: seven arrays of 512 KB a worker, 18 workers at once,
// every one a large span taken under the heap's lock. In 30 sampled cold runs of q21 (cell
// box-p-cea55, box-p arm64, V 5679b15117) the scan's workers read 955 samples, 286 of them waiting
// on that lock and ~260 more inside the allocator (fl_scr_i64 144, the pool's compensation, a
// collection's start). A worker's vectors now come from a mapping of its own (FlScratch.carve: 32
// MB of address space mapped at its first vector, the pages zero and faulted as they are written,
// beside no other thread's) and the mapping is released when the scan's range is done — nothing
// keeps a vector past its chunk's loop (the next chunk already overwrites it). g_fl_scr_arenas
// counts the mappings made, g_fl_scr_arena_live those not yet released (0 after every pass);
// g_fl_scr_arena_off (CX_FUSED_SCR_ARENA=0): the heap's arrays, as before. Every answer the
// walker's on 1, 2, 4, 5 and 16 workers, on and off.

fn fsa_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// lt.csv, 300,000 rows (five chunks): `ok` in order from 1, runs of 1 to 7 rows; `sk` 0 .. 399;
// `st` F / O / P; `q` 1 .. 50; `r` / `c` dates of 1995 as texts. su.csv: suppliers 0 .. 399, one
// in eight of nation 20.
fn fsa_csv(dir string) (string, string) {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,st,q,r,c'
	mut x := u64(309139)
	mut key := i64(1)
	mut left := 3
	for _ in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = int(r[1] % 7) + 1
		}
		left--
		st := ['F', 'O', 'P'][int(key % 3)]
		sb << '${key},${r[2] % 400},${st},${r[1] % 50 + 1},1995-${r[1] % 12 + 1:02}-${r[0] % 28 + 1:02},1995-${r[3] % 12 + 1:02}-${r[2] % 28 + 1:02}'
	}
	p := os.join_path(dir, 'lt.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	mut su := []string{cap: 401}
	su << 'sk,name,nk'
	for s in 0 .. 400 {
		nk := if s % 8 == 3 { 20 } else { s % 7 }
		su << '${s},Supplier#${s:05},${nk}'
	}
	q := os.join_path(dir, 'su.csv')
	os.write_file(q, su.join('\n') + '\n') or { panic(err) }
	return p, q
}

fn fsa_head(p string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], st: \$r.st, q: [cast \$r.q :int], r: \$r.r, c: \$r.c}]]]\n' +
		"      [= \$r1 [\$csv:rows [\$io:open '${q}' \"r\"]]]\n" +
		'      [= \$su [?for [in \$r \$r1] [yield {sk: [cast \$r.sk :int], name: \$r.name, nk: [cast \$r.nk :int]}]]]\n' +
		'      [= \$sasup [?for-map [in \$s \$su] [where [= \$s.nk 20]] [yield-map \$s.sk \$s.name]]]\n' +
		'      [= \$final [?to-map [?for [in \$l \$li] [where [= \$l.st "F"]] [group-by \$l.ok] [yield (\$key, \$count)]]]]\n' +
		'      [= \$supps [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n'
}

fn test_a_scan_workers_vectors_come_from_a_mapping_of_its_own() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-scr-arena-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_scr_arena_off = false
	}
	caps_set_all()
	effects_trace_disable()
	lt, su := fsa_csv(dir)
	h := fsa_head(lt, su)
	cases := {
		// q21's $ans: two date texts, two probes, a counted lookup; grouped by a lookup's text
		'q21':   h +
			'  [?to-array [?for [in \$l \$li] [where [> \$l.r \$l.c]] [where [\$present [\$map:get \$sasup \$l.sk]]] [where [\$present [\$map:get \$final \$l.ok]]] [where [> [\$map:get \$supps \$l.ok] 1]] [group-by [\$map:get \$sasup \$l.sk]] [order-by \$count desc \$key] [limit 20] [yield {s_name: \$key, numwait: \$count}]]]]\n'
		// a comparison that keeps no row
		'none':  h +
			'  [?to-array [?for [in \$l \$li] [where [> \$l.r \$l.c]] [where [> [\$map:get \$supps \$l.ok] 9]] [where [\$present [\$map:get \$sasup \$l.sk]]] [group-by [\$map:get \$sasup \$l.sk]] [order-by \$count desc \$key] [limit 20] [yield {s_name: \$key, numwait: \$count}]]]]\n'
		// one comparison of a counted lookup, a selection [where] before it, a field key
		'one':   h +
			'  [?to-array [?for [in \$l \$li] [where [> \$l.q 10]] [where [> [\$map:get \$supps \$l.ok] 2]] [group-by \$l.sk] [order-by \$count desc \$key] [limit 20] [yield {sk: \$key, n: \$count}]]]]\n'
		// a lookup's int summed a group, every row kept
		'sums':  h +
			'  [?to-array [?for [in \$l \$li] [= \$n [\$map:get \$supps \$l.ok]] [where [> \$n 0]] [group-by \$l.sk] [order-by \$key] [limit 30] [yield {sk: \$key, n: \$count, t: [\$sum \$group/n]}]]]]\n'
	}
	start := g_fl_scr_arenas
	for name, prog in cases {
		want := fsa_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fl_scr_arena_off = off
			for w in [1, 2, 4, 5, 16] {
				g_fused_workers = w
				before := g_fl_scr_arenas
				got := fsa_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
				assert g_fl_scr_arena_live == 0, '${name} workers ${w} off ${off}: ${g_fl_scr_arena_live} scratch mappings were not released'
				if off {
					assert g_fl_scr_arenas == before, '${name} workers ${w}: a mapping was made with the switch off'
				}
			}
		}
	}
	// the scans above read lookups into their workers' vectors: on macOS from mappings of their own
	$if macos {
		assert g_fl_scr_arenas > start, 'no scan worker took its vectors from a mapping of its own'
	}
}
