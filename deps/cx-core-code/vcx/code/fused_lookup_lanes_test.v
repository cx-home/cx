module code

import os

// fused_lookup_lanes_test.v — cx-core-code#309 (the column engine for cx pivots), piece 3: the
// [$map:get] lookups of TPC-H q21's and q7's shapes.
//
// (a) A [?to-map] of a grouping by one int field whose pairs are ($key, an int the kernels fold) —
//     q21's $supps: [?to-map [?for [in $l $li] [= $s $l.l_suppkey] [group-by $l.l_orderkey]
//     [yield ($key, [$count [$distinct $group/s]])]]], 1.5 million keys — answers a lazy map with
//     its lookup table beside it (fa_int_to_map, fl_pre_put): the kernels that read it later
//     ([where [> [$map:get $supps $l.l_orderkey] 1]]) read the table, and no entry, key cell or
//     index is made until a read needs one. Before, the map was built entry by entry with its
//     index, and each kernel that read it built its own table again from the entries; the
//     selection's comparison kernel sized three arrays to the map before declining an int value.
// (b) A lookup column of one int key probes its table on raw lanes (fl_lookup_lane): each row's
//     home slot read with no branch between rows, then resolved; a hit, a miss, a default
//     ([?else LOOKUP 0]), int, float and text values.
//
// The answers stay the walker's bytes on 1 and 4 workers, and a lazy map reads as the map it is.

fn fll_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fll_csvs(dir string) (string, string) {
	flags := ['A', 'N', 'R']
	mut li := []string{cap: 30001}
	li << 'ok,sk,f,v'
	mut x := u64(309021)
	for i in 0 .. 30000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		li << '${i / 4 + 1},${r[0] % 100},${flags[r[1] % 3]},${r[2] % 1000}.${r[3] % 100:02}'
	}
	mut su := []string{cap: 101}
	su << 'sk,nk,name,w'
	for s in 0 .. 100 {
		su << '${s},${s % 7},name${s % 11:02},${s % 5 + 1}.25'
	}
	pl := os.join_path(dir, 'li.csv')
	ps := os.join_path(dir, 'su.csv')
	os.write_file(pl, li.join('\n') + '\n') or { panic(err) }
	os.write_file(ps, su.join('\n') + '\n') or { panic(err) }
	return pl, ps
}

fn fll_head(pl string, ps string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], f: \$r.f, v: [cast \$r.v :float]}]]]\n' +
		"      [= \$r1 [\$csv:rows [\$io:open '${ps}' \"r\"]]]\n" +
		'      [= \$su [?for [in \$r \$r1] [yield {sk: [cast \$r.sk :int], nk: [cast \$r.nk :int], name: \$r.name, w: [cast \$r.w :float]}]]]\n'
}

// q21's shape: two [?to-map]s of groupings by an int key, read by a later grouping's [where]s
fn fll_q21(h string) string {
	return h +
		'      [= \$supps [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
		'      [= \$cnt [?to-map [?for [in \$l \$li] [group-by \$l.ok] [yield (\$key, \$count)]]]]\n' +
		'  [?to-array [?for [in \$l \$li] [where [> [\$map:get \$supps \$l.ok] 3]] [where [= [\$map:get \$cnt \$l.ok] 4]]\n' +
		'      [group-by \$l.f] [order-by \$key] [yield {f: \$key, c: \$count}]]]]\n'
}

// the lazy map read as a map: its keys, a value, a key it does not hold, its values
fn fll_map(h string) string {
	return h +
		'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
		'  ([\$count [\$map:keys \$m]], [\$map:get \$m 17], [\$present [\$map:get \$m 999999]], [\$sum [\$map:values \$m]])]\n'
}

// q7's shape: int, float and text lookups of one int key in the grouped pass, some keys missing
fn fll_q7(h string) string {
	return h + '      [= \$sup [?for-map [in \$s \$su] [yield-map \$s.sk \$s.nk]]]\n' +
		'      [= \$nm [?for-map [in \$s \$su] [yield-map \$s.sk \$s.name]]]\n' +
		'      [= \$wt [?for-map [in \$s \$su] [where [< \$s.sk 40]] [yield-map \$s.sk \$s.w]]]\n' +
		'  [?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$wt \$l.sk]]]\n' +
		'      [= \$n [\$map:get \$sup \$l.sk]] [= \$x [* \$l.v [\$map:get \$wt \$l.sk]]]\n' +
		'      [group-by [\$map:get \$nm \$l.sk]] [order-by \$key]\n' +
		'      [yield {k: \$key, sn: [\$sum \$group/n], sx: [\$sum \$group/x], c: \$count}]]]]\n'
}

// a default: a key the map does not hold answers the [?else]'s int
fn fll_else(h string) string {
	return h + '      [= \$sup [?for-map [in \$s \$su] [where [< \$s.sk 60]] [yield-map \$s.sk \$s.nk]]]\n' +
		'  [?to-array [?for [in \$l \$li]\n' + '      [= \$n [?else [\$map:get \$sup \$l.sk] 0]]\n' +
		'      [group-by \$l.f] [order-by \$key]\n' +
		'      [yield {f: \$key, sn: [\$sum \$group/n], c: \$count}]]]]\n'
}

fn test_int_to_maps_stay_lazy_with_their_tables_and_lookups_probe_on_raw_lanes() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lookup-lanes-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	pl, ps := fll_csvs(dir)
	h := fll_head(pl, ps)
	progs := [fll_q21(h), fll_map(h), fll_q7(h), fll_else(h)]
	names := ['q21', 'map', 'q7', 'else']
	// the [?to-map]s each program holds that fa_int_to_map answers, and whether its grouped pass
	// reads a lookup column
	maps := [2, 1, 0, 0]
	lanes := [false, false, true, true]
	for pi, prog in progs {
		want := fll_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			g_fa_int_maps = 0
			g_fl_lookup_lanes = 0
			hits := g_fl_pre_hits
			got := fll_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
			assert int(g_fa_int_maps) == maps[pi], '${names[pi]} workers ${w}: ${g_fa_int_maps} [?to-map]s answered lazily with a table, want ${maps[pi]}'
			if maps[pi] == 2 {
				assert g_fl_pre_hits > hits, '${names[pi]} workers ${w}: no kernel read a [?to-map]\'s kept table'
			}
			if lanes[pi] {
				assert g_fl_lookup_lanes > 0, '${names[pi]} workers ${w}: no lookup column probed on a raw lane'
			}
		}
	}
}
