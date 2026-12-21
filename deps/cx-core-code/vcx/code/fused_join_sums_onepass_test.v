module code

import cx
import math

// fused_join_sums_onepass_test.v — cx-core-code#339 P10 (J1): at one worker fj_probe_sums_of counts
// and adds in one walk of the left rows (g_fj_onepass), cutting a block at every 65,536th match, and
// answers bit for bit what the two passes answer (g_fj_onepass_off) and what the gather's answer list
// sums (sum_column_of) — inner and :left, whole and ragged chunks, one block and several. At more than
// one worker, or switched off, the one walk is not taken.

// fjop_left: `n` rows {k, v1} in chunks of at most `per` rows; k in -50 .. 649
fn fjop_left(n int, per int, seed u64) &cx.ShapedRecordList {
	mut chunks := []&cx.Chunk{}
	mut x := seed
	mut i := 0
	for i < n {
		m := if n - i < per { n - i } else { per }
		mut ks := []i64{cap: m}
		mut vs := []f64{cap: m}
		for _ in 0 .. m {
			x = x * 6364136223846793005 + 1442695040888963407
			r := x >> 33
			ks << i64(r % 700) - 50
			vs << f64(r % 100000) * 0.001 + 0.1
		}
		chunks << cx.chunk_over(['k', 'v1'], [cx.column_of_ints(ks), cx.column_of_floats(vs)], m) or {
			panic('left chunk')
		}
		i += m
	}
	return cx.list_of_chunks(chunks)
}

fn fjop_right(keys []i64, seed u64) &cx.ShapedRecordList {
	mut x := seed
	mut vs := []f64{cap: keys.len}
	for _ in keys {
		x = x * 6364136223846793005 + 1442695040888963407
		vs << f64((x >> 33) % 5000) * 0.01 + 0.3
	}
	ch := cx.chunk_over(['k', 'v2'], [cx.column_of_ints(keys), cx.column_of_floats(vs)], keys.len) or {
		panic('right chunk')
	}
	return cx.list_of_chunks([ch])
}


fn test_one_worker_sums_a_join_in_one_walk_with_the_two_passes_bits() {
	defer {
		g_fused_workers = 0
		g_fj_onepass_off = false
	}
	mut uniq := []i64{}
	for k in 1 .. 601 {
		if k % 3 != 0 {
			uniq << k
		}
	}
	lb := fjop_right(uniq, 7)
	outs := [FjOut{
		name:  'v1'
		side:  0
		field: 1
	}, FjOut{
		name:  'v2'
		side:  1
		field: 1
	}]
	for shape in [[300000, 65536], [300000, 40000], [70000, 65536], [5000, 65536]] {
		la := fjop_left(shape[0], shape[1], u64(339 + shape[0] + shape[1]))
		for left in [false, true] {
			for w in [1, 4] {
				g_fused_workers = w
				g_fj_onepass_off = true
				two0 := g_fj_onepass
				want := fj_probe_sums_of(la, 0, lb, 0, 1, outs, left) or { panic('no two-pass sums') }
				assert g_fj_onepass == two0, '${shape} left ${left} workers ${w}: switched off, yet one walk'
				g_fj_onepass_off = false
				one0 := g_fj_onepass
				got := fj_probe_sums_of(la, 0, lb, 0, 1, outs, left) or {
					assert false, '${shape} left ${left} workers ${w}: no sums'
					return
				}
				if w == 1 {
					assert g_fj_onepass == one0 + 1, '${shape} left ${left}: one worker did not sum in one walk'
				} else {
					assert g_fj_onepass == one0, '${shape} left ${left} workers ${w}: one walk at many workers'
				}
				assert got.n == want.n, '${shape} left ${left} workers ${w}: count ${got.n} vs ${want.n}'
				for f in 0 .. outs.len {
					assert math.f64_bits(got.sums[f]) == math.f64_bits(want.sums[f]), '${shape} left ${left} workers ${w}: field ${f} ${got.sums[f]} vs ${want.sums[f]}'
				}
				if !left && w == 1 {
					mm := fj_hash_join_mk(la, 0, lb, 0, 1, []u8{})
					l := fj_gather_m(la, lb, outs, mm) or { panic('no gather') }
					assert got.n == l.len()
					want1 := sum_column_of(l, 0, false) or { panic('no v1 sum') }
					want2 := sum_column_of(l, 1, true) or { panic('no v2 sum') }
					assert math.f64_bits(got.sums[0]) == math.f64_bits(want1.float_value()), '${shape}: v1 ${got.sums[0]} vs the gather ${want1.float_value()}'
					assert math.f64_bits(got.sums[1]) == math.f64_bits(want2.float_value()), '${shape}: v2 ${got.sums[1]} vs the gather ${want2.float_value()}'
				}
			}
		}
	}
}
