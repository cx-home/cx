module code

import os

// fused_sel_agg_test.v — cx-core-code#273 slice 2 (design-core273a's design, piece P2: a [where]
// leaves a selection; nothing copies the kept rows). A grouping whose [where]s precede its
// group-by (TPC-H q13's orders by customer, q15's lines by supplier),
//
//   [?to-map [?for [in $l $li] [where [< $l.d "1995-06-01"]] [group-by $l.k] [yield ($key, $count)]]]
//
// listed every kept row on the workers and joined them on the caller's thread (fs_kept_rows_cmp —
// a fan-out of its own), gathered the read fields from those rows into a list of their own
// (fj_gather_on) and grouped that list (two to three more fan-outs). Each worker of the grouping's
// own walk now keeps its chunks' rows (fs_keep_chunk, the selection's kernels) and reads the key
// and the folded columns through them: no row list is joined (g_fs_kept_lists) and no column is
// gathered (g_fl_agg_gathers). The grouping's own passes — the key's range, walk, listing, fold,
// merge, answer — remain: their fan-outs are pinned (fsa_fanout_pins, the read of 12-02) so they
// cannot grow; the design's one pass is the next step's. g_fa_sel_agg counts the
// groupings answered so, g_fl_agg_gathers the filtered groupings that gathered;
// g_fa_sel_agg_off (CX_FUSED_SEL_AGG=0): the kept rows listed and gathered, as before. Every
// answer is the walker's bytes on 1 and 4 workers, on and off.
//
// P4 r2 (DESIGN-309 section 4 (b), cx-core-code#273): the route is gated to the shape piece P4
// names — a small filtered group-by whose scan grows no array (q11's: the run route, a first
// chunk of few groups, a selection keeping at most a quarter of the list). Every other shape —
// q15's (the code fold), q13's (many groups on the run route), and the rest of the cases below —
// keeps today's route: gathered (g_fa_sel_agg stays, g_fl_agg_gathers counts). Read at
// box-p-pc273p4r: q15 4.86 ms through the selection, 3.22 gathered; q13 x1.226. The cases are
// read twice: gated (counter 0, gathered, the walker's bytes) and with g_fa_sel_ungated (a test's:
// the route as P2 r3 built it, its own asserts and fan-out pins).

fn fsa_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `k` 0 .. 19,999 (many groups), `s` 0 .. 39 (few), `q` an int,
// `x` a float with a fraction, `a` / `b` 0 .. 29, `d` a date of 1995 as text, `w` = k x 1,000 + 7
// (a span past the code fold's array: the packed key's run route), `y` 0.00 .. 0.09.
fn fsa_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'k,s,q,x,a,b,d,w,y'
	mut x := u64(273002)
	for _ in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 20000},${r[1] % 40},${i64(r[2] % 2001) - 1000},${r[3] % 100000}.${r[2] % 97},${r[1] % 30},${r[3] % 30},1995-${r[2] % 12 + 1:02}-${r[0] % 28 + 1:02},${(r[0] % 20000) * 1000 + 7},0.0${r[3] % 10}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fsa_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], s: [cast \$r.s :int], q: [cast \$r.q :int], x: [cast \$r.x :float], a: [cast \$r.a :int], b: [cast \$r.b :int], d: \$r.d, w: [cast \$r.w :int], y: [cast \$r.y :float]}]]]\n'
}

// fsa_fanout_pins: each case's fan-outs on 4 workers through the selection — the code fold's 7
// (range, walk, fold, merge, answer) and its listing pass for float columns; the run route's
// count, listing and partition passes. CX_SEL_AGG_FANOUTS names a file each case's count is added
// to (a measurement reads it). Each count is the whole program's, its load included: on core main
// 8022c6d33 the load makes two passes more than on 0bbfff997 (fused_load_one_dict's dictionary
// pass and the load's cut pass, cx-core-code#270 / #309), so every pin is the 12-02 read + 2 —
// read 12-03 (pc309-p14a, box-2): through the selection 7 8 8 8 8 8 8 8 at ccf5a58b9 and
// 9 10 10 10 10 10 10 10 at the rebase; without the [where]s count 4 -> 6, few 2 -> 4.
const fsa_fanout_pins = {
	'count': 9
	'sum':   10
	'recs':  10
	'few':   10
	'wide':  12
	'calc':  10
	'calcw': 12
	'calcm': 10
}

fn fsa_passes() u64 {
	return g_fw_pool_runs + g_fw_pool_spawned
}

fn test_a_filtered_grouping_reads_its_columns_through_the_selection() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-sel-agg-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_sel_agg_off = false
		g_fa_sel_ungated = false
	}
	caps_set_all()
	effects_trace_disable()
	h := fsa_head(fsa_csv(dir))
	mtail := '  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m 0], [\$map:get \$m 19999])]\n'
	// [0] the program with its [where]s; [1] the same grouping with none (its fan-outs printed);
	// [2] 'all': read through the selection on 1 and 4 workers, 'many': on 4 (the run route's
	// partitions are the workers'), 'other': not (a computed binding over most rows: the grouped pass)
	cases := {
		// q13's shape: a count by an int key of many groups
		'count': [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.d "1995-06-01"]] [group-by \$l.k] [yield (\$key, \$count)]]]]\n' +
				mtail,
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [group-by \$l.k] [yield (\$key, \$count)]]]]\n' +
				mtail, 'all']
		// q15's shape: a float sum by an int key, two [where]s
		'sum':   [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [>= \$l.d "1995-03-01"]] [where [< \$l.d "1995-06-01"]] [= \$v \$l.x] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
				mtail,
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$v \$l.x] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
				mtail, 'all']
		// records in first-appearance order: a float sum, an int sum, the count; a comparison of
		// two fields
		'recs':  [
			h +
				'  [?to-array [?for [in \$l \$li] [where [> \$l.a \$l.b]] [= \$v \$l.x] [= \$n \$l.q] [group-by \$l.k] [limit 50] [yield {k: \$key, s: [\$sum \$group/v], n: [\$sum \$group/n], c: \$count}]]]]\n',
			h +
				'  [?to-array [?for [in \$l \$li] [= \$v \$l.x] [= \$n \$l.q] [group-by \$l.k] [limit 50] [yield {k: \$key, s: [\$sum \$group/v], n: [\$sum \$group/n], c: \$count}]]]]\n', 'all']
		// few groups
		'few':   [
			h +
				'  [?to-array [?for [in \$l \$li] [where [< \$l.a 7]] [= \$v \$l.x] [group-by \$l.s] [yield {k: \$key, s: [\$sum \$group/v], c: \$count}]]]]\n',
			h +
				'  [?to-array [?for [in \$l \$li] [= \$v \$l.x] [group-by \$l.s] [yield {k: \$key, s: [\$sum \$group/v], c: \$count}]]]]\n', 'all']
		// q13's shape at a span past the code fold's: the packed key's run route
		'wide':  [
			h +
				'  [?to-array [?for [in \$l \$li] [where [< \$l.d "1995-10-01"]] [= \$v \$l.x] [group-by \$l.w] [limit 60] [yield {k: \$key, s: [\$sum \$group/v], c: \$count}]]]]\n',
			h +
				'  [?to-array [?for [in \$l \$li] [= \$v \$l.x] [group-by \$l.w] [limit 60] [yield {k: \$key, s: [\$sum \$group/v], c: \$count}]]]]\n', 'many']
		// computed bindings (cx-core-code#273 P2's next step): q15's [* ext [- 1 disc]] over a
		// selective [where] (a sixth of the rows: the kept rows' vectors, fl_arith_kept)
		'calc':  [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.d "1995-03-01"]] [= \$v [* \$l.x [- 1 \$l.y]]] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
				mtail,
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$v [* \$l.x [- 1 \$l.y]]] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
				mtail, 'all']
		// q11's [* cost qty] (a float by an int), a plain binding beside it, on the run route
		'calcw': [
			h +
				'  [?to-array [?for [in \$l \$li] [where [< \$l.d "1995-03-01"]] [= \$v [* \$l.x \$l.q]] [= \$n \$l.q] [group-by \$l.w] [limit 60] [yield {k: \$key, s: [\$sum \$group/v], n: [\$sum \$group/n], c: \$count}]]]]\n',
			h +
				'  [?to-array [?for [in \$l \$li] [= \$v [* \$l.x \$l.q]] [= \$n \$l.q] [group-by \$l.w] [limit 60] [yield {k: \$key, s: [\$sum \$group/v], n: [\$sum \$group/n], c: \$count}]]]]\n', 'many']
		// a third of the rows kept (past the kept vectors' quarter): every row's vector, read at
		// the kept rows
		'calcm': [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.d "1995-05-01"]] [= \$v [* \$l.x [- 1 \$l.y]]] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
				mtail,
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$v [* \$l.x [- 1 \$l.y]]] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
				mtail, 'all']
		// three quarters kept: the grouped pass (fl_agg_sample_most), as before
		'calcx': [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [< \$l.d "1995-10-01"]] [= \$v [* \$l.x [- 1 \$l.y]]] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
				mtail,
			'', 'other']
	}
	fo := os.getenv('CX_SEL_AGG_FANOUTS')
	// every case's fan-outs read before the pins are judged (one run reads them all)
	mut misses := []string{}
	// P18 (DESIGN-309 re-plan 7 section 4): each gated case's passes on the workers before
	// fa_sel_agg refused it — 0 (fa_pack_plan_k's range pass ran first: 1 a case at 62a2e8a2f)
	mut refused := []string{}
	for name, c in cases {
		prog := c[0]
		want := fsa_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		// P4 r2's gate: none of these shapes is q11's — today's route, the walker's bytes
		g_fa_sel_ungated = false
		for w in [1, 4] {
			g_fused_workers = w
			sel0 := g_fa_sel_agg
			rp0 := g_fa_sel_refused_passes
			got := fsa_eval(prog, false)
			assert got == want, '${name} workers ${w} gated: the fused answer differs from the walker\'s'
			assert g_fa_sel_agg == sel0, '${name} workers ${w}: read through the selection (P4 r2: only q11\'s shape takes the route)'
			// P18: the refusal is decided before any pass over the rows
			if g_fa_sel_refused_passes != rp0 {
				refused << '${name} workers ${w}: ${g_fa_sel_refused_passes - rp0}'
			}
		}
		g_fa_sel_ungated = true
		for off in [false, true] {
			g_fa_sel_agg_off = off
			for w in [1, 4] {
				g_fused_workers = w
				sel0 := g_fa_sel_agg
				gat0 := g_fl_agg_gathers
				kl0 := g_fs_kept_lists
				pk0 := g_fa_sel_packed
				p0 := fsa_passes()
				got := fsa_eval(prog, false)
				passes := fsa_passes() - p0
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
				if off {
					assert g_fa_sel_agg == sel0, '${name} workers ${w} off: read through the selection'
					continue
				}
				if c[2] == 'other' {
					assert g_fa_sel_agg == sel0, '${name} workers ${w}: read through the selection'
					continue
				}
				if c[2] == 'many' && w == 1 {
					continue
				}
				assert g_fa_sel_agg > sel0, '${name} workers ${w}: not read through the selection'
				assert g_fl_agg_gathers == gat0, '${name} workers ${w}: the kept rows\' columns were gathered'
				assert g_fs_kept_lists == kl0, '${name} workers ${w}: the kept rows were listed'
				// fewer than half a chunk's rows kept: the key's codes are packed at the kept rows
				// alone — no pass packs every row's (q15 keeps 8 % of lineitem: two passes packing
				// all 6 M codes made it 1.6 ms slower than the gather, box-p-pc273p2 12-02)
				if c[2] == 'all' || name == 'calcw' {
					assert g_fa_sel_packed - pk0 < 300000, '${name} workers ${w}: ${g_fa_sel_packed - pk0} codes packed through the selection, a pass over every row'
				}
				if w > 1 {
					// the fan-outs beside the same grouping's without its [where]s
					q0 := fsa_passes()
					all := fsa_eval(c[1], false)
					nall := fsa_passes() - q0
					assert !all.starts_with('ERR'), '${name}: ${all.limit(200)}'
					line := 'fused_sel_agg_test: ${name} workers ${w}: ${passes} fan-outs through the selection, ${nall} without the [where]s'
					if fo != '' {
						mut fh := os.open_append(fo) or { panic(err) }
						fh.writeln(line) or {}
						fh.close()
					}
					pin := fsa_fanout_pins[name] or { 0 }
					if u64(pin) < passes {
						misses << '${name} ${passes} > ${pin}'
					}
				}
			}
		}
	}
	g_fa_sel_ungated = false
	assert refused.len == 0, 'passes on the workers before the refusal (P18: none): ${refused.join("; ")}'
	assert misses.len == 0, 'fan-outs past their pins: ${misses.join("; ")}'
}

// P4 r2 (DESIGN-309 section 4 (b)): TPC-H q15's and q13's shapes at their own sizes keep today's
// route — q15 (lines of a quarter by supplier, [* ext [- 1 disc]] summed: the code fold) and q13
// (orders whose comment matches nothing, counted by customer: many groups on the run route) read
// 4.86 / 3.22 ms and x1.226 through the selection (box-p-pc273p4r). Route counter 0 on 1 and 4
// workers, gathered, the walker's bytes. RED on 0384949b1: both read through the selection.
fn test_q15_and_q13_shapes_keep_todays_route() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-sel-gate-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	h := fsa_head(fsa_csv(dir))
	mtail := '  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m 0], [\$map:get \$m 19999])]\n'
	shapes := {
		'q15': h +
			'      [= \$m [?to-map [?for [in \$l \$li] [where [>= \$l.d "1995-03-01"]] [where [< \$l.d "1995-06-01"]] [= \$v [* \$l.x [- 1 \$l.y]]] [group-by \$l.k] [yield (\$key, [\$sum \$group/v])]]]]\n' +
			mtail
		'q13': h +
			'  [?to-array [?for [in \$l \$li] [where [< \$l.d "1995-10-01"]] [group-by \$l.w] [limit 60] [yield {k: \$key, c: \$count}]]]]\n'
	}
	for name, prog in shapes {
		want := fsa_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 4] {
			g_fused_workers = w
			sel0 := g_fa_sel_agg
			gat0 := g_fl_agg_gathers
			rp0 := g_fa_sel_refused_passes
			got := fsa_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			assert g_fa_sel_agg == sel0, '${name} workers ${w}: ${g_fa_sel_agg - sel0} groupings read through the selection (P4 r2: today\'s route)'
			// P18 (DESIGN-309 re-plan 7 section 4): refused before any pass over the rows —
			// fa_pack_plan_k's range pass ran first at 62a2e8a2f (1 on 4 workers)
			assert g_fa_sel_refused_passes == rp0, '${name} workers ${w}: ${g_fa_sel_refused_passes - rp0} passes on the workers before the refusal (P18: none)'
			if w > 1 {
				assert g_fl_agg_gathers > gat0, '${name} workers ${w}: not gathered as today'
			}
		}
	}
}

// q11's shape (cx-core-code#273 piece P4): 786,432 rows (twelve chunks), `pk` = row / 21 in order
// (37,449 parts; 3,121 in a chunk, as TPC-H q11's first chunk of partsupp holds 3,076: a first
// chunk of few groups, fa_part_estimate under fa_part_min_groups — P4 r2 gates the route to that
// shape), `sk` a supplier 0 .. 9,999, `q` an int, `c` a float with
// a fraction; 10,000 suppliers of 25 nations. The suppliers of one nation are a presence map and
// the stock grouping keeps the rows whose supplier is in it (4 %), sums [* cost qty] by part.
fn fsa_q11_csv(dir string) (string, string) {
	mut sb := []string{cap: 786433}
	sb << 'pk,sk,q,c'
	mut x := u64(273004)
	for i in 0 .. 786432 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i / 21},${(i * 2503 + (i / 4) * 7) % 10000},${r % 9999 + 1},${r % 1000}.${r % 89 + 10}'
	}
	p := os.join_path(dir, 'ps.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	mut sp := []string{cap: 10001}
	sp << 'sk,n'
	for s in 0 .. 10000 {
		sp << '${s},${(s * 7) % 25}'
	}
	q := os.join_path(dir, 'sup.csv')
	os.write_file(q, sp.join('\n') + '\n') or { panic(err) }
	return p, q
}

// g_fa_table_grows counts the group tables a grouping's pass grew (FaTable.grow); a pass sized
// from the selection's count grows none.
fn test_a_presence_filtered_grouping_runs_on_the_workers_and_grows_no_array() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-sel-q11-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_sel_agg_off = false
		g_fa_sel_sized_off = false
	}
	caps_set_all()
	effects_trace_disable()
	ps, sup := fsa_q11_csv(dir)
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${ps}' \"r\"]]]\n" +
		'      [= \$ps [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], c: [cast \$r.c :float]}]]]\n' +
		"      [= \$r1 [\$csv:rows [\$io:open '${sup}' \"r\"]]]\n" +
		'      [= \$sup [?for [in \$r \$r1] [yield {sk: [cast \$r.sk :int], n: [cast \$r.n :int]}]]]\n' +
		'      [= \$de [?for-map [in \$s \$sup] [where [= \$s.n 7]] [yield-map \$s.sk true]]]\n'
	stock := '      [= \$st [?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$de \$x.sk]]] [= \$v [* \$x.c \$x.q]] [group-by \$x.pk] [yield {pk: \$key, value: [\$sum \$group/v]}]]]]\n'
	tail := '  ([\$count \$st], [\$sum [?for [in \$s \$st] [yield \$s.value]]], [\$nth \$st 1], [\$nth \$st 1000], [\$nth \$st [\$count \$st]])]\n'
	prog := head + stock + tail
	want := fsa_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), want.limit(200)
	for w in [1, 4] {
		g_fused_workers = w
		sel0 := g_fa_sel_agg
		gat0 := g_fl_agg_gathers
		gr0 := g_fa_table_grows
		p0 := fsa_passes()
		got := fsa_eval(prog, false)
		assert got == want, 'q11 workers ${w}: the fused answer differs from the walker\'s'
		if w == 1 {
			continue
		}
		// P18: the gate decided before any pass still admits q11's shape (asserted below)
		passes := fsa_passes() - p0
		eprintln('fused_sel_agg_test: q11 workers ${w}: ${passes} fan-outs, ${g_fa_table_grows - gr0} table grows, sel ${g_fa_sel_agg - sel0}, gathers ${g_fl_agg_gathers - gat0}')
		assert g_fa_sel_agg > sel0, 'q11 workers ${w}: the stock grouping was not read through the selection on the workers'
		assert g_fl_agg_gathers == gat0, 'q11 workers ${w}: the kept rows were gathered into a list of one worker\'s chunk'
		assert passes > 0, 'q11 workers ${w}: no pass ran on the workers'
		assert g_fa_table_grows == gr0, 'q11 workers ${w}: ${g_fa_table_grows - gr0} group tables grew in the pass (sized from the selection\'s count: none)'
	}
	// the piece's switch off (CX_FUSED_SEL_SIZED=0): gathered and grouped as before, the same bytes
	g_fused_workers = 4
	g_fa_sel_sized_off = true
	gat0 := g_fl_agg_gathers
	assert fsa_eval(prog, false) == want, 'q11 switch off: the fused answer differs from the walker\'s'
	assert g_fl_agg_gathers > gat0, 'q11 switch off: not gathered as before'
}
