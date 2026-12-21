module main

import os
import testenv

// join_sum_blocks_test.v — RULING (OPERATOR) SUM-270 = (a), cx-core-code#270: a float [$sum] over a
// join's answer adds FIXED ROW BLOCKS COMBINED IN ORDER in every tier — the join's matches in their
// order cut into blocks of 65,536 (cx.chunk_rows_max, the gathered chunk), each block added left to
// right from 0.0, the block sums then added left to right from 0.0. The answer is the same in the
// walker, the compiled tier and the native one, at 1, 4 and 8 workers; it differs from the one row-order
// chain only in the last bits. The chain was a serial ~7-8 ms on box-p for H2O j1's ~9e6 matches
// (DuckDB's whole j1: 2.7 ms), which no worker count shortens; the blocks are summed where they are
// gathered.

const jsb_block = 65536

// x: 200,000 rows, k 1 .. 50, v1 a float of mixed magnitude (so the association shows in the last
// bits); y: k 1 .. 50, one row each — the join's matches are x's rows in order
fn jsb_values() []f64 {
	mut v := []f64{cap: 200000}
	mut s := u64(270055)
	for i in 0 .. 200000 {
		s = s * 6364136223846793005 + 1442695040888963407
		r := s >> 33
		v << if i % 7 == 0 { f64(r % 100000) * 1.0e6 + 0.37 } else { f64(r % 1000) / 1000.0 + 1.0e-7 * f64(i) }
	}
	return v
}

fn jsb_blocked(v []f64) f64 {
	mut total := 0.0
	mut lo := 0
	for lo < v.len {
		hi := if lo + jsb_block < v.len { lo + jsb_block } else { v.len }
		mut b := 0.0
		for i in lo .. hi {
			b += v[i]
		}
		total += b
		lo = hi
	}
	return total
}

fn jsb_chain(v []f64) f64 {
	mut s := 0.0
	for x in v {
		s += x
	}
	return s
}

fn jsb_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

fn test_a_float_sum_over_a_join_adds_fixed_row_blocks_in_order_in_every_tier() {
	dir := os.join_path(os.temp_dir(), 'cx_jsb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	v := jsb_values()
	mut xs := []string{cap: v.len + 1}
	xs << 'k,v1'
	for i, x in v {
		xs << '${i % 50 + 1},${x}'
	}
	mut ys := []string{cap: 51}
	ys << 'k,e'
	for k in 1 .. 51 {
		ys << '${k},y${k}'
	}
	px := os.join_path(dir, 'x.csv')
	py := os.join_path(dir, 'y.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	// the values as the program reads them back (the CSV's text, parsed)
	mut back := []f64{cap: v.len}
	for x in v {
		back << '${x}'.f64()
	}
	want := jsb_blocked(back)
	chain := jsb_chain(back)
	assert want != chain, 'the values do not tell the blocks from the chain'
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?def run impure () [?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, v1: \$a.v1, e: \$b.e}]]]]\n' +
		'    [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]]]]]\n' +
		'[?for [in \$i (1, 2, 3)] [yield [\$run]]]\n'
	file := os.join_path(dir, 'jsb.cx')
	os.write_file(file, prog) or { panic(err) }
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	mut tiers := {
		'walker':   'CX_COMPILED_DEFS=0 CX_NATIVE=0'
		'compiled': 'CX_NATIVE=0'
	}
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		tiers['native'] = 'HOME=${os.quoted_path(home)} CX_NATIVE=sync'
	}
	for tier, env in tiers {
		// CX_SUM_BLOCKS_PAR=0: the blocks summed on one thread (sum_column_blocks_par off) — the same answer
		for w in [1, 4, 8, -4] {
			par := if w < 0 { 'CX_SUM_BLOCKS_PAR=0 ' } else { '' }
			r := jsb_run('${env} ${par}CX_FUSED_WORKERS=${if w < 0 { -w } else { w }}', file)
			assert r.exit_code == 0, '${tier} workers ${w}: ${r.output}'
			lines := r.output.split_into_lines().filter(!it.starts_with('cx-'))
			got := lines.join(' ').replace('[', ' ').replace(']', ' ').replace(',', ' ').fields()
			assert got.len == 3, '${tier} workers ${w}: ${r.output}'
			for g in got {
				assert g.f64() == want, '${tier} workers ${w}: sum ${g}, want the blocked ${want} (the row-order chain is ${chain})'
			}
		}
	}
}
