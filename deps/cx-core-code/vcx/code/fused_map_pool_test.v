module code

import os

// fused_map_pool_test.v — cx-core-code#309 piece 121 (map_pool): the passes of a [?for-map]'s
// table made by chunk ranges run on the kept workers.
//
// fm_lookup_par (fused_map_par.v) makes the lookup table a [?for-map] of an int key keeps beside
// its lazy map in up to three passes — the ranges' values, the rows' placement, the placed cells'
// count — each one a thread a range made and joined (spawn … wait), while a selection's, a join's
// and a partition grouping's passes run on the workers piece 78 keeps (fw_run). box-1 (arm64),
// cx build --native of cx-core-code column-engine-a/s56b-floor cbeec0dd, the query windows x20
// under sample (STREAMS/state/measure/bin/column-engine-a/prof-cea63b): fm_lookup_par 43 of q05's
// 121 caller samples, 12 of them in _pthread_create; q12 46 of 166, q07 66 of 224.
//
// Now each of those passes hands its ranges to the kept workers (fm_run): the same functions over
// the same ranges, each answer in its range's place — the table cell for cell the one walk's.

fn fmq_csv(rows int, dup bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,nm,p'
	mut x := u64(309121)
	names := ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// ok: one key in four values; the key twice (the first range's and the last's) when dup
		ok := if dup && i == rows - 7 { 1 } else { i * 4 + 1 }
		fk := int(r % u64(rows + rows / 8)) * 4 + 1
		sb << '${ok},${fk},${r % 7 + 10},${names[(r >> 7) % 5]},${f64(r % 100000) / 100.0:.2f}'
	}
	return sb.join('\n') + '\n'
}

fn fmq_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fmq_head(p string, key string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], wk: [* [cast \$r.ok :int] 1000000], fok: [cast \$r.fk :int], fwk: [* [cast \$r.fk :int] 1000000], t: [cast \$r.t :int], nm: \$r.nm, p: [cast \$r.p :float]}]]]\n" +
		'      [= \$mi [?for-map [in \$x \$o] [yield-map \$x.${key} \$x.t]]]\n' +
		'      [= \$mt [?for-map [in \$x \$o] [yield-map \$x.${key} \$x.nm]]]\n' +
		'      [= \$mf [?for-map [in \$x \$o] [where [< \$x.t 14]] [yield-map \$x.${key} \$x.p]]]\n'
}

fn test_a_for_maps_table_passes_run_on_the_kept_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-pool-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_pool_off = false
		g_fm_dir_bits_off = false
	}
	// the three passes of a table of cells (piece 130 makes a text table by ascending keys a bit
	// table in two: its values' and its bits'; fused_map_dir_bits_test.v reads that one)
	g_fm_dir_bits_off = true
	p := os.join_path(dir, 'o.csv')
	// 200,000 rows: four chunks
	os.write_file(p, fmq_csv(200000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	progs := {
		'text': '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$mt \$c.fKEY]]] [= \$pr [\$map:get \$mt \$c.fKEY]] [= \$hi [?if [or [= \$pr "1-URGENT"] [= \$pr "2-HIGH"]] [then 1] [else 0]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, hi: [\$sum \$group/hi], n: \$count}]]]'
		'int':  '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$mi \$c.fKEY]]] [= \$v [\$map:get \$mi \$c.fKEY]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]]]'
		'flt':  '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$mf \$c.fKEY]]] [= \$a [* [\$map:get \$mf \$c.fKEY] \$c.p]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/a], n: \$count}]]]'
		'get':  '[?to-array [?for [in \$k [-5, 1, 2, 5, 9, 599997, 600001, 1000000, 5000000]] [yield [\$map:get \$mt \$k]]]]'
	}
	mut pooled := u64(0)
	// ok: one key in four values (the table by key: values, place, count); wk: 4,000,000 apart (the hash)
	for key in ['ok', 'wk'] {
		head := fmq_head(p, key)
		for name, q in progs {
			prog := head + '  ' + q.replace('KEY', key) + ']'
			walk := fmq_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
			for workers in [2, 4, 7] {
				g_fused_workers = workers
				maps := g_fm_par_maps
				before := g_fm_pool_runs
				fused := fmq_eval(prog, false)
				assert walk == fused, '${key} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fm_par_maps >= maps + 3, '${key} ${name} on ${workers}: ${g_fm_par_maps - maps} of the head\'s three tables were made by ranges'
				// each table by ranges: its values' pass and its placement's, and a table by key its count's
				runs := g_fm_pool_runs - before
				assert runs >= if key == 'ok' { u64(9) } else { u64(6) }, '${key} ${name} on ${workers}: ${runs} passes of the three tables ran on the kept workers'
				pooled += runs
				// the switch: a thread a range a pass, as before — the same answer
				g_fm_pool_off = true
				b2 := g_fm_pool_runs
				m2 := g_fm_par_maps
				off := fmq_eval(prog, false)
				g_fm_pool_off = false
				assert off == fused, '${key} ${name} on ${workers}: the answers differ with the switch'
				assert g_fm_pool_runs == b2, '${key} ${name} on ${workers}: the switch did not hold'
				assert g_fm_par_maps >= m2 + 3, '${key} ${name} on ${workers}: the switch made the tables another way'
			}
		}
	}
	assert pooled > 0
}

fn test_a_key_twice_in_two_ranges_is_still_the_walkers_refusal() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-pool-dup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_pool_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmq_csv(200000, true)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for key in ['ok', 'wk'] {
		prog := fmq_head(p, key) + '  [\$count \$mi]]'
		walk := fmq_eval(prog, true)
		assert walk.contains('CXERMAP-DUPKEY'), '${key}: the walker did not refuse the key: ${walk.limit(200)}'
		for workers in [2, 4] {
			g_fused_workers = workers
			before := g_fm_pool_runs
			fused := fmq_eval(prog, false)
			assert walk == fused, '${key} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fm_pool_runs > before, '${key} on ${workers}: no pass of the refused table ran on the kept workers'
			g_fm_pool_off = true
			off := fmq_eval(prog, false)
			g_fm_pool_off = false
			assert off == fused, '${key} on ${workers}: the answers differ with the switch'
		}
	}
}
