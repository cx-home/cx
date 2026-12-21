@[has_globals]
module code

import os

// fused_agg_map_fill.v — cx-core-code#309 (cx pivots TPC-H q21's $supps and $lates, cx build
// --native): fa_int_to_map's direct table (one cell a key value in [min, max]) for a grouping by
// an int key in order whose groups stay in their own order — its keys ascending and distinct —
// takes its bounds from the keys' two ends and is filled on the workers, a range of keys a worker
// (fa_dir_fill): the ranges' cells lie apart, so no two workers write one cell. Each worker reads
// its keys rising and within the bounds before it writes a cell; a key out of order leaves the map
// to the eager path. The table was scanned for its bounds and filled on the caller's thread: at
// SF1 on box-p (cell box-p-cea28, core b5fa5153, 1 ms samples) 6 + 2 ms of q21's 53.6.

// g_fa_map_fill_par counts the direct tables filled so (fused_map_fill_test.v).
// fa_map_fill_env_off (CX_FUSED_MAP_FILL_PAR=0) and g_fa_map_fill_off (a test's): bounds scanned and
// the table filled on the caller's thread, as before (a measurement reads both).
__global g_fa_map_fill_par = u64(0)
__global g_fa_map_fill_off = false

const fa_map_fill_env_off = os.getenv('CX_FUSED_MAP_FILL_PAR') == '0'

// fa_map_fill_min — fewer keys are filled on the caller's thread
const fa_map_fill_min = 65536

// fa_map_fill_on answers whether a direct table of `n` keys is filled on the workers.
fn fa_map_fill_on(n int) bool {
	return !fa_map_fill_env_off && !g_fa_map_fill_off && n >= fa_map_fill_min
}

// fa_dir_fill writes slot i + 1 at each key's cell for keys [lo, hi) of `keys` (ascending,
// distinct, every one in [kmin, kmax]); it answers false, with the cells from the first bad key on
// unwritten, at a key not above the one before it or outside the bounds.
@[direct_array_access]
fn fa_dir_fill(dps &int, keys []i64, kmin i64, kmax i64, lo int, hi int) bool {
	for i in lo .. hi {
		k := keys[i]
		if (i > 0 && k <= keys[i - 1]) || k < kmin || k > kmax {
			return false
		}
		unsafe {
			dps[int(u64(k) - u64(kmin))] = i + 1
		}
	}
	return true
}

// fa_dir_fill_par fills the direct table `dps` of `keys` on the workers; false: a key out of order.
fn fa_dir_fill_par(dps &int, keys []i64, kmin i64, kmax i64) bool {
	n := keys.len
	t := fused_workers(n / fa_map_fill_min + 1)
	if t <= 1 {
		return fa_dir_fill(dps, keys, kmin, kmax, 0, n)
	}
	// piece 78 (pool): the kept workers (fused_pool.v)
	mut oks := []bool{len: t}
	op := unsafe { &bool(oks.data) }
	fw_run(t, fn [dps, keys, kmin, kmax, n, t, op] (w int) {
		unsafe {
			op[w] = fa_dir_fill(dps, keys, kmin, kmax, n * w / t, n * (w + 1) / t)
		}
	})
	return oks.all(it)
}

// ── piece 97 (dir_bits): a bit a key value ───────────────────────────────────────────────────────
//
// cx-core-code#309 (TPC-H q21's $supps and $lates): fa_int_to_map's table by key value was one int
// cell a key VALUE in [min, max] — 24 MB for q21's order keys 1 .. 6,000,000, zero-filled on the
// caller's thread before the workers wrote it, twice a query (fa_int_to_map 93 of the caller's 775
// samples in q21 x20, cell box-1-cea43, 52 of them the zeros). When the groups stay in their own
// order and the key arrived in order, the keys are ascending and distinct, so a key's value index
// is its RANK among the keys: the table is then one bit a key value (FlLookup.dbits) and, for each
// word of 64 key values, the rank of the word's first key (FlLookup.drank) — span / 8 + span / 16
// bytes, ~1.1 MB for q21's. A reader tests the key's bit and adds the bits below it in its word
// to the word's rank (fl_dbits_at). The table is written on the workers, a range of keys a worker,
// the ranges cut where a key starts a new word, so no two workers write one word.

// g_fa_dir_bits counts the tables made so (fused_dir_bits_test.v). fa_dir_bits_env_off
// (CX_FUSED_DIR_BITS=0) and g_fa_dir_bits_off (a test's): a cell a key value, as before (a
// measurement reads both).
__global g_fa_dir_bits = u64(0)
__global g_fa_dir_bits_off = false

const fa_dir_bits_env_off = os.getenv('CX_FUSED_DIR_BITS') == '0'

// fa_dir_bits_on answers whether a table by key value of ascending distinct keys is a bit a value.
fn fa_dir_bits_on() bool {
	return !fa_dir_bits_env_off && !g_fa_dir_bits_off
}

// fa_dir_bits_fill sets the bit of each key of keys[lo .. hi) (ascending, distinct, every one in
// [kmin, kmax]) and writes, at each word a key of the range starts, that key's place; it answers
// false at a key not above the one before it or outside the bounds. The range's first key starts
// a word (fa_dir_bits_of cuts the ranges so), so its words are no other range's.
@[direct_array_access]
fn fa_dir_bits_fill(pb &u64, pr &u32, keys []i64, kmin i64, kmax i64, lo int, hi int) bool {
	mut lw := u64(0)
	mut have := false
	for i in lo .. hi {
		k := keys[i]
		if (i > 0 && k <= keys[i - 1]) || k < kmin || k > kmax {
			return false
		}
		d := u64(k) - u64(kmin)
		w := d >> 6
		unsafe {
			if !have || w != lw {
				pr[w] = u32(i)
				lw = w
				have = true
			}
			pb[w] |= u64(1) << (d & 63)
		}
	}
	return true
}

// fa_dir_bits_of answers the table by key value of `keys` (ascending and distinct, the first kmin
// and the last kmax; `vals` their values by place) as a bit a key value and a rank a word, or none
// at a key out of order (the eager path decides).
fn fa_dir_bits_of(keys []i64, kmin i64, kmax i64, vals []i64) ?&FlLookup {
	n := keys.len
	if n == 0 || kmax < kmin || keys[0] != kmin || keys[n - 1] != kmax {
		return none
	}
	span := u64(kmax) - u64(kmin)
	nw := int(span >> 6) + 1
	// (piece P19 stmt-scratch-tmp: the admitted binding's map's table is the arena's — ss_on)
	tab := ss_on() && st_on() && !st_env_off && !g_st_off
	mut bits := if tab { st_tab[u64](nw) } else { []u64{len: nw} }
	mut rank := if tab { st_tab[u32](nw) } else { []u32{len: nw} }
	pb := unsafe { &u64(bits.data) }
	pr := unsafe { &u32(rank.data) }
	mut t := fused_workers(n / fa_map_fill_min + 1)
	if g_fa_map_fill_off || fa_map_fill_env_off {
		t = 1
	}
	if t <= 1 {
		if !fa_dir_bits_fill(pb, pr, keys, kmin, kmax, 0, n) {
			return none
		}
	} else {
		// each range from the first key at or after its even share that starts a word (a range
		// whose share lies inside one word of keys is empty)
		mut los := []int{len: t + 1}
		for w in 1 .. t {
			mut s := int(i64(n) * w / t)
			if s < los[w - 1] {
				s = los[w - 1]
			}
			for s > 0 && s < n && (u64(keys[s]) - u64(kmin)) >> 6 == (u64(keys[s - 1]) - u64(kmin)) >> 6 {
				s++
			}
			los[w] = s
		}
		los[t] = n
		mut oks := []bool{len: t}
		op := unsafe { &bool(oks.data) }
		fw_run(t, fn [pb, pr, keys, kmin, kmax, los, op] (w int) {
			unsafe {
				op[w] = fa_dir_bits_fill(pb, pr, keys, kmin, kmax, los[w], los[w + 1])
			}
		})
		if !oks.all(it) {
			return none
		}
	}
	return &FlLookup{
		nk:    1
		dir:   true
		dmin:  kmin
		slot:  []int{len: 1}
		dbits: bits
		drank: rank
		dspan: span + 1
		ints:  vals
		full:  true
	}
}
