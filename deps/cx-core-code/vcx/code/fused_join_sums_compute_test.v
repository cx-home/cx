module code

import cx
import math

// fused_join_sums_compute_test.v — cx-core-code#270: fj_probe_sums answers a join's match count and
// each kept float field's sum over its matches straight from the probe, with no match pairs and no
// gathered column: the count and the sums are, bit for bit, what the gather's answer list
// (fj_hash_join_mk + fj_gather_m) answers to [$count] and to [$sum] (sum_column_of: the floats
// in fixed blocks of 65,536 by their place among the matches, RULING SUM-270 (a)) — at 1, 3, 4 and 8
// workers, over left lists of whole and ragged chunks, matches over several blocks; a block reads at
// most one step of 4,096 left rows before its first match (g_fj_sums_skip_max). A join it cannot
// sum that way (keys not unique, or spread past a direct table) answers none.

// fjsc_left: `n` rows {k, v1} in chunks of at most `per` rows; k in -50 .. 649
fn fjsc_left(n int, per int, seed u64) &cx.ShapedRecordList {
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

fn fjsc_right(keys []i64, seed u64) &cx.ShapedRecordList {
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

fn test_the_probe_sums_a_join_as_its_gathered_answer_sums() {
	defer {
		g_fused_workers = 0
	}
	mut uniq := []i64{}
	for k in 1 .. 601 {
		if k % 3 != 0 {
			uniq << k
		}
	}
	lb := fjsc_right(uniq, 7)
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
		la := fjsc_left(shape[0], shape[1], u64(270 + shape[0] + shape[1]))
		for w in [1, 3, 4, 8] {
			g_fused_workers = w
			mm := fj_hash_join_mk(la, 0, lb, 0, 1, []u8{})
			l := fj_gather_m(la, lb, outs, mm) or { panic('no gather') }
			want1 := sum_column_of(l, 0, false) or { panic('no v1 sum') }
			want2 := sum_column_of(l, 1, true) or { panic('no v2 sum') }
			got := fj_probe_sums(la, 0, lb, 0, 1, outs) or {
				assert false, '${shape} workers ${w}: the probe did not sum a join of unique dense keys'
				return
			}
			assert got.n == l.len(), '${shape} workers ${w}: count ${got.n}, the gather ${l.len()}'
			assert got.n > 0
			// a block finds its first match from the counts of its chunk's steps of 4,096 rows: it reads
			// at most one step's rows before that match, not the chunk's from its start
			assert g_fj_sums_skip_max <= fj_sums_step, '${shape} workers ${w}: a block read ${g_fj_sums_skip_max} rows before its first match (> ${fj_sums_step})'
			assert math.f64_bits(got.sums[0]) == math.f64_bits(want1.float_value()), '${shape} workers ${w}: v1 ${got.sums[0]} vs ${want1.float_value()}'
			assert math.f64_bits(got.sums[1]) == math.f64_bits(want2.float_value()), '${shape} workers ${w}: v2 ${got.sums[1]} vs ${want2.float_value()}'
		}
	}
	// keys held twice, and keys spread past a direct table: not the probe's to sum
	mut dup := []i64{}
	for k in 0 .. 400 {
		dup << i64(k % 200) - 20
	}
	mut sparse := []i64{}
	for k in 0 .. 300 {
		sparse << i64(k) * 100003 + 7
	}
	la := fjsc_left(30000, 65536, 9)
	for keys in [dup, sparse] {
		g_fused_workers = 4
		if _ := fj_probe_sums(la, 0, fjsc_right(keys, 3), 0, 1, outs) {
			assert false, 'the probe summed a join it cannot sum in place'
		}
	}
}
