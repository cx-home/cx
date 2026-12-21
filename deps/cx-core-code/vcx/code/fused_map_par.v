@[has_globals]
module code

import cx
import os

// fused_map_par.v — cx-core-code#309: fm_lookup_of's table made on the workers. A [?for-map]'s
// pass ran whole on the caller's thread (TPC-H q09 at SF1 on box-p: 78 of the caller's 85 ms
// serial, q12 30 of 34, q08 27 of 30); here each worker reads a range of chunks and the table is
// the one walk's, cell for cell: the values in kept-row order, a text's index its place among the
// distinct texts in first-seen order.

// g_fm_par_maps counts the lookup tables fm_lookup_of made by chunk ranges on the workers
// (fused_map_par_test.v). fm_par_off (CX_FUSED_MAP_PAR=0): the one walk on the caller's thread, as
// before (a measurement reads both). fm_par_min_rows: fewer kept rows take the one walk.
__global g_fm_par_maps = u64(0)

const fm_par_off = os.getenv('CX_FUSED_MAP_PAR') == '0'

const fm_par_min_rows = 16384

// g_fm_pool_runs counts the passes of fm_lookup_par handed to the kept workers (piece 121,
// map_pool; fused_map_pool_test.v): the ranges' values, the rows' placement, a table by key's
// placed-cell count. fm_pool_env_off (CX_FUSED_MAP_POOL=0) and g_fm_pool_off (a test's): a thread
// a range a pass, as before (a measurement reads both).
__global g_fm_pool_runs = u64(0)
__global g_fm_pool_off = false

const fm_pool_env_off = os.getenv('CX_FUSED_MAP_POOL') == '0'

// g_fm_kept_vals counts the chunks of a range whose [?for-map] value lookup fm_par_vals read for the
// kept rows only (cx-core-code#309 piece 131, map_kept_vals; fused_map_kept_vals_test.v).
// fm_kept_vals_env_off (CX_FUSED_MAP_KEPT_VALS=0) and g_fm_kept_vals_off (a test's): every row's
// lookup, as before (a measurement reads both).
__global g_fm_kept_vals = u64(0)
__global g_fm_kept_vals_off = false

const fm_kept_vals_env_off = os.getenv('CX_FUSED_MAP_KEPT_VALS') == '0'

// fm_kept_vec is fl_vec(ch, lx) for fm_par_vals' reader of the kept rows rows[k .. ke) of chunk `ch`
// (its first row at list row `lo`): a lookup [$map:get M K] of an int key field, when those rows are
// at most one in fl_kept_ratio of the chunk, is read for them alone (fl_vec_kept: each kept row's
// cell at its row, every other row's 0 and not missing — never read here). TPC-H q07's $ordn keeps
// 8 % of 1.5 M orders and probed $custn for all of them (piece 131). Anything else, or every row
// kept (`all`): fl_vec, as before.
fn fm_kept_vec(ch &cx.Chunk, lx FlExpr, rows []int, all bool, k int, ke int, lo int) ?FlVec {
	cnt := ke - k
	if !all && !isnil(lx.lk) && cnt > 0 && !fm_kept_vals_env_off && !g_fm_kept_vals_off
		&& !fl_kept_off && i64(cnt) * fl_kept_ratio <= ch.rows {
		mut kp := []int{len: cnt}
		for q in 0 .. cnt {
			kp[q] = rows[k + q] - lo
		}
		if d := fl_lookup_kept(ch, lx, unsafe { &int(kp.data) }, cnt, unsafe { nil }) {
			g_fm_kept_vals++
			return d
		}
	}
	return fl_vec(ch, lx)
}

// fm_run is fw_run for a pass of fm_lookup_par (cx-core-code#309 piece 121): f(0) .. f(t - 1),
// each once, on the kept workers — where each of those passes made and joined a thread a range.
fn fm_run(t int, f fn (int)) {
	if t > 1 && (fm_pool_env_off || g_fm_pool_off) {
		fw_spawn(t, f)
		fw_release(f)
		return
	}
	if t > 1 {
		g_fm_pool_runs++
	}
	fw_run(t, f)
}

// FmParPart is one range's read: its kept rows' values in row order (`ints`, `flts`, or `tl` — a
// text's index among the range's distinct `texts`, first seen first, each with its node), the
// keys' least and greatest, and `bail` for a value the workers leave to the one walk (a utf8
// column's texts, a kept row's kernel value that misses, a kind the table does not hold).
struct FmParPart {
mut:
	bail  bool
	kind  int // 1 ints, 2 texts, 4 floats (fl_lookup_table's); 0 for a range with no kept row
	kmin  i64
	kmax  i64
	// asc: the range's kept keys ascend strictly in row order (piece 130, map_dir_bits)
	asc   bool
	ints  []i64
	flts  []f64
	tl    []int
	texts []string
	nodes []cx.Node
}

// fm_par_bound is the first kept row at or after list row `row` (rows ascending).
fn fm_par_bound(rows []int, row int) int {
	mut lo := 0
	mut hi := rows.len
	for lo < hi {
		mid := int(u32(lo + hi) >> 1)
		if rows[mid] < row {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// fm_par_vals reads chunks [clo, chi) — the kept rows k0 .. k1 of the pass — as fm_lookup_of's one
// walk reads them.
@[direct_array_access]
fn fm_par_vals(l &cx.ShapedRecordList, kf int, rows []int, all bool, k0 int, k1 int, clo int, chi int, vk int, vf int, lx FlExpr) FmParPart {
	mut r := FmParPart{}
	m := k1 - k0
	if m <= 0 {
		return r
	}
	mut tix := FmTextIx{}
	mut k := k0
	mut j := 0
	mut first := true
	r.asc = true
	mut prev := i64(0)
	for ci in clo .. chi {
		ch := l.chunks[ci]
		lo := l.starts[ci]
		hi := lo + ch.rows
		mut ke := k
		if all {
			ke = k + ch.rows
		} else {
			for ke < k1 && rows[ke] < hi {
				ke++
			}
		}
		cnt := ke - k
		if cnt == 0 {
			continue
		}
		kc := ch.col(kf)
		mut ck := 0
		mut tids := []int{}
		mut col := &cx.Column(unsafe { nil })
		mut lv := FlVec{}
		if vk == fm_value_kernel {
			lv = fm_kept_vec(ch, lx, rows, all, k, ke, lo) or {
				r.bail = true
				return r
			}
			if lv.miss.len > 0 && fm_kept_miss_off {
				r.bail = true
				return r
			}
			match lv.vk {
				.int_ {
					ck = 1
				}
				.float_ {
					ck = 4
				}
				.text {
					if lv.lids.len != ch.rows {
						r.bail = true
						return r
					}
					ck = 2
					tids = []int{len: lv.ltxt.len, init: -1}
				}
				else {
					r.bail = true
					return r
				}
			}
		} else {
			col = ch.col(vf)
			ckind := col.kind()
			st := col.scalar_type()
			if ckind == .integer && st == .int_type {
				ck = 1
			} else if ckind == .float64 && st == .float_type {
				ck = 4
			} else if ckind == .dict && st == .string_type {
				dict := col.dictionary() or {
					r.bail = true
					return r
				}
				ck = 2
				tids = []int{len: dict.len(), init: -1}
			} else {
				// a utf8 column's texts (mostly distinct: one index over them all), or a kind the
				// table does not hold: the one walk's
				r.bail = true
				return r
			}
		}
		if r.kind != 0 && r.kind != ck {
			r.bail = true
			return r
		}
		if r.kind == 0 {
			if ck == 1 {
				r.ints = []i64{len: m}
			} else if ck == 4 {
				r.flts = []f64{len: m}
			} else {
				r.tl = []int{len: m}
			}
		}
		r.kind = ck
		for q in 0 .. cnt {
			row := if all { q } else { rows[k + q] - lo }
			if lv.miss.len > 0 && lv.miss[row] {
				// a kept row's value the walker reads absent: the one walk's, and the walker's
				r.bail = true
				return r
			}
			key := kc.int_value(row)
			if !first && key <= prev {
				r.asc = false
			}
			prev = key
			if first || key < r.kmin {
				r.kmin = key
			}
			if first || key > r.kmax {
				r.kmax = key
			}
			first = false
			if ck == 1 {
				r.ints[j] = if vk == fm_value_kernel { lv.ints[row] } else { col.int_value(row) }
			} else if ck == 4 {
				r.flts[j] = if vk == fm_value_kernel { lv.flts[row] } else { col.float_value(row) }
			} else {
				x := if vk == fm_value_kernel { lv.lids[row] } else { col.dict_index(row) }
				if x < 0 || x >= tids.len {
					r.bail = true
					return r
				}
				mut ti := tids[x]
				if ti < 0 {
					node := if vk == fm_value_kernel { lv.dnode[x] } else { col.cell(row) }
					if !node.is_scalar_node() || node.scalar_kind() != .string_type
						|| node.scalar_value().kind() != .string_kind {
						r.bail = true
						return r
					}
					t := node.scalar_value().string_value()
					found, h := tix.find(r.texts, t)
					ti = found
					if ti < 0 {
						ti = r.texts.len
						tix.slot[h] = ti + 1
						r.texts << t
						r.nodes << node
					}
					tids[x] = ti
				}
				r.tl[j] = ti
			}
			j++
		}
		k = ke
	}
	return r
}

// fm_par_place writes one range's rows into the table: its values at their kept-row places
// (`ints` / `flts`: the table's, n long), and — a table by key (`dir`) — each row's cell, the
// key's value index + 1 (a text's merged index by `remap`). Two rows of one key write one cell:
// fm_par_count then reads one cell fewer than the rows.
@[direct_array_access]
fn fm_par_place(l &cx.ShapedRecordList, kf int, rows []int, all bool, k0 int, k1 int, clo int, chi int, pt &FmParPart, remap []int, ints &i64, flts &f64, slot &int, dir bool, dmin i64) {
	m := k1 - k0
	if m <= 0 {
		return
	}
	unsafe {
		if pt.kind == 1 {
			vmemcpy(&ints[k0], pt.ints.data, m * int(sizeof(i64)))
		} else if pt.kind == 4 {
			vmemcpy(&flts[k0], pt.flts.data, m * int(sizeof(f64)))
		}
	}
	if !dir {
		return
	}
	mut k := k0
	for ci in clo .. chi {
		ch := l.chunks[ci]
		lo := l.starts[ci]
		hi := lo + ch.rows
		mut ke := k
		if all {
			ke = k + ch.rows
		} else {
			for ke < k1 && rows[ke] < hi {
				ke++
			}
		}
		kc := ch.col(kf)
		for q in k .. ke {
			row := if all { q - k } else { rows[q] - lo }
			s := int(u64(kc.int_value(row)) - u64(dmin))
			unsafe {
				slot[s] = if pt.kind == 2 { remap[pt.tl[q - k0]] + 1 } else { q + 1 }
			}
		}
		k = ke
	}
}

// fm_par_count answers the cells of slot[lo .. hi) a row was placed in.
@[direct_array_access]
fn fm_par_count(slot &int, lo int, hi int) int {
	mut c := 0
	unsafe {
		for i in lo .. hi {
			if slot[i] != 0 {
				c++
			}
		}
	}
	return c
}

// fm_lookup_par is fm_lookup_of's table made by chunk ranges on t workers, or none for a pass the
// one walk answers (a range that bails, ranges of two kinds). The table and true for a key two
// kept rows hold are fm_lookup_of's.
fn fm_lookup_par(l &cx.ShapedRecordList, kf int, rows []int, all bool, n int, vk int, vf int, lx FlExpr, t int) ?(&FlLookup, bool) {
	nch := l.chunks.len
	mut clos := []int{len: t}
	mut chis := []int{len: t}
	mut kb := []int{len: t + 1}
	for w in 0 .. t {
		clos[w] = nch * w / t
		chis[w] = nch * (w + 1) / t
		kb[w] = if all { l.starts[clos[w]] } else { fm_par_bound(rows, l.starts[clos[w]]) }
	}
	kb[t] = n
	// piece 121 (map_pool): each pass's ranges on the kept workers, each answer in its range's place
	mut parts := []FmParPart{len: t}
	fm_run(t, fn [l, kf, rows, all, kb, clos, chis, vk, vf, lx, mut parts] (w int) {
		parts[w] = fm_par_vals(l, kf, rows, all, kb[w], kb[w + 1], clos[w], chis[w], vk,
			vf, lx)
	})
	mut kind := 0
	mut kmin := i64(0)
	mut kmax := i64(0)
	for pt in parts {
		if pt.bail {
			return none
		}
		if pt.kind == 0 {
			continue
		}
		if kind == 0 {
			kmin = pt.kmin
			kmax = pt.kmax
		} else if kind != pt.kind {
			return none
		}
		kind = pt.kind
		if pt.kmin < kmin {
			kmin = pt.kmin
		}
		if pt.kmax > kmax {
			kmax = pt.kmax
		}
	}
	if kind == 0 {
		return none
	}
	mut p := &FlLookup{
		nk: 1
	}
	// the ranges' texts joined in range order: each text's place is its first-seen place of the
	// one walk, its node the first row's that holds it
	mut remaps := [][]int{cap: t}
	if kind == 2 {
		mut tix := FmTextIx{}
		for pt in parts {
			mut rm := []int{len: pt.texts.len}
			for i, tx in pt.texts {
				found, h := tix.find(p.texts, tx)
				mut ti := found
				if ti < 0 {
					ti = p.texts.len
					tix.slot[h] = ti + 1
					p.texts << tx
					p.nodes << pt.nodes[i]
				}
				rm[i] = ti
			}
			remaps << rm
		}
	} else {
		for _ in 0 .. t {
			remaps << []int{}
		}
	}
	dspan := u64(kmax) - u64(kmin)
	dirt := !fm_dir_off && dspan < u64(fm_dir_span) * u64(n) + 1024
	mut size := 16
	for size < 2 * n && !dirt {
		size *= 2
	}
	// piece 130 (map_dir_bits): a text map whose kept keys ascend — each range's, and range after
	// range — is a bit a key value and a rank a word (fa_dir_bits_of's form), a key's rank its place
	// among the kept rows and drix[rank] its merged text index
	bitsp := dirt && kind == 2 && !fm_dir_bits_env_off && !g_fm_dir_bits_off && fm_parts_ascend(parts)
	if bitsp {
		nw := int(dspan >> 6) + 1
		p.dir = true
		p.dmin = kmin
		p.slot = []int{len: 1}
		p.dbits = []u64{len: nw}
		p.drank = []u32{len: nw}
		p.dspan = dspan + 1
		p.drix = []u32{len: n}
	} else if dirt {
		p.dir = true
		p.dmin = kmin
		p.slot = []int{len: int(dspan) + 1}
	} else {
		p.mask = u64(size - 1)
		p.keys = []i64{len: size}
		p.slot = []int{len: size}
	}
	if kind == 1 {
		p.ints = []i64{len: n}
	} else if kind == 4 {
		p.flts = []f64{len: n}
	}
	ip := unsafe { &i64(p.ints.data) }
	fp := unsafe { &f64(p.flts.data) }
	sp := unsafe { &int(p.slot.data) }
	ptp := unsafe { &FmParPart(parts.data) }
	if bitsp {
		fm_par_bits_place(l, kf, rows, all, kb, clos, chis, parts, remaps, kmin, t, mut p)
		g_fm_dir_bits++
	} else {
		fm_run(t, fn [l, kf, rows, all, kb, clos, chis, ptp, remaps, ip, fp, sp, dirt, kmin] (w int) {
			fm_par_place(l, kf, rows, all, kb[w], kb[w + 1], clos[w], chis[w], unsafe { &ptp[w] },
				remaps[w], ip, fp, sp, dirt, kmin)
		})
		if dirt {
			// a key twice: two rows wrote one cell, so the placed cells are fewer than the rows
			cells := p.slot.len
			mut counts := []int{len: t}
			fm_run(t, fn [sp, cells, t, mut counts] (w int) {
				counts[w] = fm_par_count(sp, int(i64(cells) * w / t), int(i64(cells) * (w + 1) / t))
			})
			mut placed := 0
			for c in counts {
				placed += c
			}
			if placed != n {
				return unsafe { nil }, true
			}
		} else {
			// the hash: placed by the caller in kept-row order, as the one walk places it
			if !fm_par_hash(l, kf, rows, all, n, parts, kb, remaps, mut p) {
				return unsafe { nil }, true
			}
		}
	}
	p.text = kind == 2
	p.flt = kind == 4
	if dirt {
		g_fm_dir_maps++
	}
	g_fm_par_maps++
	return p, false
}

// g_fm_dir_bits counts the text maps by key fm_lookup_par made as a bit table (piece 130,
// map_dir_bits; fused_map_dir_bits_test.v). fm_dir_bits_env_off (CX_FUSED_MAP_DIR_BITS=0) and
// g_fm_dir_bits_off (a test's): a cell a key value, as before (a measurement reads both).
__global g_fm_dir_bits = u64(0)
__global g_fm_dir_bits_off = false

const fm_dir_bits_env_off = os.getenv('CX_FUSED_MAP_DIR_BITS') == '0'

// fm_parts_ascend answers whether the ranges' kept keys ascend strictly: each range's in row order,
// and each range's least key past the last key of the range before it with rows.
fn fm_parts_ascend(parts []FmParPart) bool {
	mut have := false
	mut last := i64(0)
	for pt in parts {
		if pt.kind == 0 {
			continue
		}
		if !pt.asc || (have && pt.kmin <= last) {
			return false
		}
		have = true
		last = pt.kmax
	}
	return have
}

// fm_par_bits_place writes the ranges' kept keys into p's bit table (fm_parts_ascend holds): each
// key's bit, each word's rank — the place among the kept rows of its first key — and each place's
// merged text index (drix). A range writes its words on its worker; a word it shares with the range
// before it (its first word, that range's last) it gathers on its own and the caller adds after.
fn fm_par_bits_place(l &cx.ShapedRecordList, kf int, rows []int, all bool, kb []int, clos []int, chis []int, parts []FmParPart, remaps [][]int, kmin i64, t int, mut p FlLookup) {
	mut first := []i64{len: t, init: -1}
	mut prev_last := i64(-1)
	for w in 0 .. t {
		if parts[w].kind == 0 {
			continue
		}
		fw := i64((u64(parts[w].kmin) - u64(kmin)) >> 6)
		if prev_last == fw {
			first[w] = fw
		}
		prev_last = i64((u64(parts[w].kmax) - u64(kmin)) >> 6)
	}
	mut wbits := []u64{len: t}
	pb := unsafe { &u64(p.dbits.data) }
	pr := unsafe { &u32(p.drank.data) }
	pd := unsafe { &u32(p.drix.data) }
	ptp := unsafe { &FmParPart(parts.data) }
	psh := unsafe { &u64(wbits.data) }
	fm_run(t, fn [l, kf, rows, all, kb, clos, chis, ptp, remaps, kmin, first, pb, pr, pd, psh] (w int) {
		unsafe {
			psh[w] = fm_par_bits_range(l, kf, rows, all, kb[w], kb[w + 1], clos[w], chis[w], &ptp[w],
				remaps[w], kmin, first[w], pb, pr, pd)
		}
	})
	for w in 0 .. t {
		if first[w] >= 0 {
			unsafe {
				pb[first[w]] |= wbits[w]
			}
		}
	}
}

// fm_par_bits_range writes range k0 .. k1's keys (fm_par_bits_place) and answers the bits of its
// shared first word `sw` (-1: none shared), which it does not write.
@[direct_array_access]
fn fm_par_bits_range(l &cx.ShapedRecordList, kf int, rows []int, all bool, k0 int, k1 int, clo int, chi int, pt &FmParPart, remap []int, kmin i64, sw i64, pb &u64, pr &u32, pd &u32) u64 {
	if k1 - k0 <= 0 {
		return 0
	}
	mut sbits := u64(0)
	mut lw := i64(-1)
	mut k := k0
	for ci in clo .. chi {
		ch := l.chunks[ci]
		lo := l.starts[ci]
		hi := lo + ch.rows
		mut ke := k
		if all {
			ke = k + ch.rows
		} else {
			for ke < k1 && rows[ke] < hi {
				ke++
			}
		}
		kc := ch.col(kf)
		for q in k .. ke {
			row := if all { q - k } else { rows[q] - lo }
			d := u64(kc.int_value(row)) - u64(kmin)
			wd := i64(d >> 6)
			bit := u64(1) << (d & 63)
			unsafe {
				if wd == sw {
					sbits |= bit
				} else {
					pb[wd] |= bit
					if wd != lw {
						pr[wd] = u32(q)
						lw = wd
					}
				}
				pd[q] = u32(remap[pt.tl[q - k0]])
			}
		}
		k = ke
	}
	return sbits
}

// fm_par_hash places the kept rows' keys in p's hash in row order — each key's cell its value
// index + 1 (a text's merged index) — and answers false for a key two rows hold.
@[direct_array_access]
fn fm_par_hash(l &cx.ShapedRecordList, kf int, rows []int, all bool, n int, parts []FmParPart, kb []int, remaps [][]int, mut p FlLookup) bool {
	mut key := []i64{len: 1}
	mut w := 0
	mut k := 0
	for ci, ch in l.chunks {
		lo := l.starts[ci]
		hi := lo + ch.rows
		mut ke := k
		if all {
			ke = k + ch.rows
		} else {
			for ke < n && rows[ke] < hi {
				ke++
			}
		}
		kc := ch.col(kf)
		for q in k .. ke {
			for q >= kb[w + 1] {
				w++
			}
			row := if all { q - k } else { rows[q] - lo }
			key[0] = kc.int_value(row)
			mut s := int(fl_lookup_hash(key) & p.mask)
			for p.slot[s] != 0 && p.keys[s] != key[0] {
				s = int((u64(s) + 1) & p.mask)
			}
			if p.slot[s] != 0 {
				return false
			}
			p.keys[s] = key[0]
			p.slot[s] = if parts[w].kind == 2 { remaps[w][parts[w].tl[q - kb[w]]] + 1 } else { q + 1 }
		}
		k = ke
	}
	return true
}
