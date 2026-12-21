module code

import os

// fused_arith_kept_test.v — cx-core-code#309 piece 129 (arith_kept): a grouped scan's float
// binding is folded for the rows its [where]s kept only.
//
// fl_scan (fused_list.v) judges the [where]s the selection kernels take first and reads the keys,
// lookups and slices for the kept rows alone (fl_vec_kept), but a summed binding of arithmetic —
// TPC-H's [= $vol [* $l.l_extendedprice [- 1 $l.l_discount]]] — went to fl_arith_vec over every
// row of the chunk (fl_vec_view_kept_ar): two float steps over 6 M lineitem rows when q05 keeps
// about 3 % of them and q07 under 1 %. box-1 arm64, cx build --native of cx-core-code
// column-engine-a/one-ptr-r56b 21f43b6b, the query windows x20 under sample
// (STREAMS/state/measure/bin/column-engine-a/prof-cea70): fl_flt_step 209 worker samples in q05
// (the most of any working frame), 176 in q07, all under fl_arith_vec.
//
// Now a chunk whose [where]s keep at most one row in fl_kept_ratio folds such a binding over the
// kept rows' operands gathered in row order — the same IEEE steps in the same order on the same
// values, so each kept row's value is the walker's bit for bit — and writes each at its own row.

fn fak_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,g,p,d,q'
	mut x := u64(309129)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// k: 32 values (one kept in 32); p, d: two-decimal floats; q: an int
		sb << '${r % 32},${(r >> 5) % 11},${f64((r >> 9) % 10000000) / 100.0:.2f},0.0${(r >> 13) % 10},${i % 50 + 1}'
	}
	return sb.join('\n') + '\n'
}

fn fak_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fak_head(p string) string {
	pn := p + '.names.csv'
	os.write_file(pn, 'k,n\n3,A\n7,B\n11,C\n') or { panic(err) }
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$n0 [\$csv:rows [\$io:open '${pn}' \"r\"]]]\n" +
		'      [= \$nm [?for [in \$r \$n0] [yield {k: [cast \$r.k :int], n: \$r.n}]]]\n' +
		'      [= \$mk [?for-map [in \$z \$nm] [yield-map \$z.k \$z.n]]]\n' +
		"      [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$l [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], g: [cast \$r.g :int], p: [cast \$r.p :float], d: [cast \$r.d :float], q: [cast \$r.q :int]}]]]\n'
}

fn test_a_float_binding_is_folded_for_the_kept_rows_only() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-arith-kept-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_arith_kept_off = false
	}
	p := os.join_path(dir, 'l.csv')
	// 300,000 rows: five chunks
	os.write_file(p, fak_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// the bindings: q05/q07's revenue, an int operand widened, a nested fold on both sides, a
	// float literal, and a fold of three operands
	vols := {
		'rev':    '[* \$x.p [- 1 \$x.d]]'
		'int':    '[* \$x.p \$x.q]'
		'nest':   '[* [+ \$x.p 1.5e0] [- \$x.q \$x.d]]'
		'three':  '[- \$x.p \$x.d \$x.q]'
		'iprefx': '[* [+ \$x.q 2] \$x.d]'
	}
	mut kept := u64(0)
	for vname, v in vols {
		// q07's shape: a present lookup keeps three keys of 32 (fl_kept_ratio's side), a lookup binding
		// and a [where] on it after; k < 20 keeps most (every row's fold). A [where] after a computed
		// binding — q05's and q07's [where [= \$sn \$cn]] — keeps the
		// comprehension on the grouped pass (fl_agg_filtered gathers only when every [where] precedes
		// every computed binding, and then reads the bindings over the kept rows already)
		for wname, w in {
			'thin':  '[where [\$present [\$map:get \$mk \$x.k]]] [= \$s [\$map:get \$mk \$x.k]] [where [not [= \$s "B"]]]'
			'thin2': '[where [\$present [\$map:get \$mk \$x.k]]] [where [> \$x.p 1000.0e0]] [= \$s [\$map:get \$mk \$x.k]] [where [not [= \$s "B"]]]'
			'wide':  '[where [< \$x.k 20]] [= \$s [* \$x.q 2]] [where [> \$s 0]]'
		} {
			prog := fak_head(p) + '  [?to-array [?for [in \$x \$l] ' + w + ' [= \$v ' + v +
				'] [group-by \$x.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v], n: \$count}]]]]'
			walk := fak_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${vname} ${wname}: ${walk.limit(200)}'
			for workers in [2, 4, 7] {
				g_fused_workers = workers
				before := g_fl_arith_kept
				fused := fak_eval(prog, false)
				assert walk == fused, '${vname} ${wname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				got := g_fl_arith_kept - before
				if wname == 'wide' {
					assert got == 0, '${vname} ${wname} on ${workers}: ${got} chunks folded for kept rows that are most of the chunk'
				} else {
					assert got > 0, '${vname} ${wname} on ${workers}: no chunk folded \$v for its kept rows only'
				}
				kept += got
				// the switch: every row's fold, as before — the same answer
				g_fl_arith_kept_off = true
				b2 := g_fl_arith_kept
				off := fak_eval(prog, false)
				g_fl_arith_kept_off = false
				assert off == fused, '${vname} ${wname} on ${workers}: the answers differ with the switch'
				assert g_fl_arith_kept == b2, '${vname} ${wname} on ${workers}: the switch did not hold'
			}
		}
	}
	assert kept > 0
}

fn test_a_written_product_or_an_int_fold_keeps_its_own_path() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-arith-kept-fma-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_arith_kept_off = false
	}
	p := os.join_path(dir, 'l.csv')
	os.write_file(p, fak_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// a float product written as an operand of + fuses into its step (RULING FMA-1 (a)); an int
	// fold is the arithmetic kernel's: neither is this piece's, and both answer as the walker
	for vname, v in {
		'fma': '[+ [* \$x.p \$x.d] \$x.q]'
		'ints': '[* \$x.q [+ \$x.k 7]]'
	} {
		prog := fak_head(p) + '  [?to-array [?for [in \$x \$l] [where [\$present [\$map:get \$mk \$x.k]]] [= \$s [\$map:get \$mk \$x.k]] [where [not [= \$s "B"]]] [= \$v ' + v +
			'] [group-by \$x.g] [order-by \$key] [yield {g: \$key, s: [\$sum \$group/v], n: \$count}]]]]'
		walk := fak_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${vname}: ${walk.limit(200)}'
		for workers in [2, 4] {
			g_fused_workers = workers
			before := g_fl_arith_kept
			fused := fak_eval(prog, false)
			assert walk == fused, '${vname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fl_arith_kept == before, '${vname} on ${workers}: the kept fold took a binding that is not its own'
		}
	}
}
