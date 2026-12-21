module code

import os

// fused_agg_irun_test.v — https://github.com/cx-home/cx-core-code/issues/270 (design slice 6, H2O g10:
// six key parts, a group a row): the hash route's rows are listed into their partitions in ONE
// pass (fa_intern_runs / fa_irun_list through fixed blocks), not a count pass and then a list pass
// that hash (or code) every row a second time. g_fa_irun_count_runs counts the count passes; on
// more than one worker it reads 0 for g10's shape and a one-part text key of many groups, with
// one partition a worker and with 16 (fa_part_fan), and the answers are the walker's bytes on 1, 2,
// 4 and 5 workers. With the switch off (g_fa_irun_blocks_off) the count pass runs, the same bytes.

fn fir_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// `rows` rows of H2O's shape: id1 id2 of 100, id3 of `distinct`, id4 id5 of 100, id6 of
// `distinct`, v1 1..5, v3 a float — with distinct = rows nearly every six-part key is new
fn fir_csv(path string, rows int, distinct int) {
	mut sb := []string{cap: rows + 1}
	sb << 'id1,id2,id3,id4,id5,id6,v1,v3'
	mut x := u64(2706)
	for _ in 0 .. rows {
		mut r := []u64{len: 8}
		for k in 0 .. 8 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		sb << 'id${r[0] % 100 + 1:03},id${r[1] % 100 + 1:03},id${r[2] % u64(distinct) + 1:010},${r[3] % 100 + 1},${
			r[4] % 100 + 1},${r[5] % u64(distinct) + 1},${r[6] % 5 + 1},${f64(r[7] % 10000000) / 100000.0:.6f}'
	}
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
}

fn fir_prog(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n" +
		"[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n" +
		'      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, id2: \$r.id2, id3: \$r.id3, id4: [cast \$r.id4 :int], id5: [cast \$r.id5 :int], id6: [cast \$r.id6 :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n' +
		'  [?to-array ${q}]]\n'
}

fn test_the_hash_routes_rows_are_listed_in_one_pass_no_count_pass() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-irun-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_fan_rows = 0
		g_fa_irun_blocks_off = false
	}
	caps_set_all()
	effects_trace_disable()
	rows := 300000
	// g10's file: id3 / id6 of 100,000 values as H2O's (the six parts' widths sum under 64 bits, so
	// the key packs into one code), every six-part key near-unique
	pg := os.join_path(dir, 'g.csv')
	fir_csv(pg, rows, 100000)
	// the text case's file: id3 near-unique, so its chunks stay utf8 under either dictionary rule
	pu := os.join_path(dir, 'u.csv')
	fir_csv(pu, rows, rows)
	cases := {
		// g10's shape: six key parts, a group a row, sums and a count
		'g10':  fir_prog(pg, '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {key: \$key, v3: [\$sum \$group/v3], n: \$count, v1: [\$sum \$group/v1]}]]')
		// one text key of many groups (g3's shape), near-unique so its chunks stay utf8: the run route
		// of a text part
		'text': fir_prog(pu, '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.id3] [yield {id3: \$key, v1: [\$sum \$group/v1], v3: [\$math:mean \$group/v3]}]]')
	}
	for name, prog in cases {
		want := fir_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for fan_rows in [0, 2048] {
			g_fa_fan_rows = fan_rows
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				counts := g_fa_irun_count_runs
				runs := g_fa_part_intern_runs
				got := fir_eval(prog, false)
				assert got == want, '${name} fan_rows ${fan_rows} workers ${w}: the fused answer differs from the walker\'s'
				if w > 1 {
					assert g_fa_part_intern_runs > runs, '${name} fan_rows ${fan_rows} workers ${w}: not folded from partition runs'
					assert g_fa_irun_count_runs == counts, '${name} fan_rows ${fan_rows} workers ${w}: the rows were counted per partition before the list pass'
				}
			}
		}
		// the switch off: the count pass and the list pass, the same answer
		g_fa_irun_blocks_off = true
		g_fa_fan_rows = 2048
		g_fused_workers = 4
		counts := g_fa_irun_count_runs
		assert fir_eval(prog, false) == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_irun_count_runs > counts, '${name} off: no count pass with the switch off'
		g_fa_irun_blocks_off = false
	}
}

// design slice 6, records (https://github.com/cx-home/cx-core-code/issues/270): H2O g10's own
// query — six key parts read by [$nth $key k], one float [$sum] and a count, a group a row — folds
// each partition into one 32-byte record a group (g_fa_irun_rec_runs), the walker's bytes on 1, 2,
// 4 and 5 workers, with one partition a worker and with fan; a [$math:mean] the same; with the
// switch off (g_fa_irun_recs_off) today's table, the same bytes.
fn test_the_hash_routes_near_unique_groups_fold_into_one_record_a_group() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-irec-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_fan_rows = 0
		g_fa_irun_recs_off = false
	}
	caps_set_all()
	effects_trace_disable()
	pg := os.join_path(dir, 'g.csv')
	fir_csv(pg, 300000, 100000)
	keys := 'id1: [\$nth \$key 1], id2: [\$nth \$key 2], id3: [\$nth \$key 3], id4: [\$nth \$key 4], id5: [\$nth \$key 5], id6: [\$nth \$key 6]'
	cases := {
		'g10':  fir_prog(pg, '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {${keys}, v3: [\$sum \$group/v3], count: \$count}]]')
		'mean': fir_prog(pg, '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by (\$r.id1, \$r.id2, \$r.id3, \$r.id4, \$r.id5, \$r.id6)] [yield {${keys}, v3: [\$math:mean \$group/v3], count: \$count}]]')
	}
	for name, prog in cases {
		want := fir_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for fan_rows in [0, 2048] {
			g_fa_fan_rows = fan_rows
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				recs := g_fa_irun_rec_runs
				got := fir_eval(prog, false)
				assert got == want, '${name} fan_rows ${fan_rows} workers ${w}: the fused answer differs from the walker\'s'
				if w > 1 {
					assert g_fa_irun_rec_runs > recs, '${name} fan_rows ${fan_rows} workers ${w}: the partitions were not folded into records'
				}
			}
		}
		g_fa_irun_recs_off = true
		g_fa_fan_rows = 2048
		g_fused_workers = 4
		recs := g_fa_irun_rec_runs
		assert fir_eval(prog, false) == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_irun_rec_runs == recs, '${name} off: records with the switch off'
		g_fa_irun_recs_off = false
	}
}
