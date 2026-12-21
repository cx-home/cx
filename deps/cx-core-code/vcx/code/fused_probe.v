@[has_globals]
module code

import cx
import os

// fused_probe.v — a [where] that probes a lookup map, read a chunk at a time (cx-core-code#163
// lever 5b: TPC-H q3, q4, q5, q7, q8, q9, q10, q12, q16, q18, q20, q21, q22 …).
//
//   [where [$present [$map:get $open $l.l_orderkey]]]      [where [not [$present [$map:get $buyers $c.c_custkey]]]]
//
// keeps the rows the walker keeps: [$map:get] of map M by the row's key (cx-stdlib/map through its
// import alias), [$present] of what it answers — absent only for a key M does not hold or an entry
// whose value reads absent (a declared entry, MSS-4; an absence), a null value present. The key is an
// int or text field with no null or absent cell, so the probe's argument is the int (an int-kind
// key of that value: map_native_small_find's int arm, the index's) or the text (a string key whose
// NFC form is the text's: map_native_key_is). M is read once, when the [where] is planned, into
// SfProbe — an open-addressing table of its int keys or a map of its string keys' NFC forms, the
// first entry of a key deciding (as every probe answers the first) — and the workers only read it.
//
// Anything else answers none and the walker runs the comprehension: another shape, a rebound
// `present` or `not`, an alias that is not cx-stdlib/map, an M that is no map (the walker's
// refusal), a key that is an expression or a field of another kind, an M holding a compound key or
// an int key not stored as an int, an entry whose value is a lazy sequence.

// SfProbe is a [where]'s probe of one map: its int keys (`text` false) or its string keys' NFC
// forms, each with whether the probe reads it present; `neg` the [not …] of it.
@[heap]
struct SfProbe {
mut:
	text bool
	neg  bool
	mask u64
	ints []i64
	used []u8 // 0 an empty slot, 1 a key whose value reads present, 2 one whose value reads absent
	strs map[string]bool
	slc  &FlSlice = unsafe { nil } // a text slice of the field, taken before the probe (cx-core-code#272)
	// dense / dmin — an int probe's states over its keys' range [dmin, dmin + dense.len) as a direct
	// table (`used`'s states, 0 for no key), when the range is at most sp_dense_span(keys)
	// (cx-core-code#272: q11's 400 supplier keys of 1 .. 10 000); empty otherwise
	dense []u8
	dmin  i64
	// bits / bmin / bspan — cx-core-code#309 piece 109 (bit_probe): a bit a key value over the keys'
	// range [bmin, bmin + bspan) when that range is too wide for `dense` but within eight times it
	// and every key's value reads present (sp_make_bits; q09's ~10,700 green part keys of
	// 1 .. 200,000); empty otherwise
	bits  []u64
	bmin  i64
	bspan u64
}

// g_sp_bit_probes counts the int probes made with a bit table over their key range
// (fused_bit_probe_test.v). sp_bits_env_off (CX_FUSED_BIT_PROBE=0) and g_sp_bits_off (a test's):
// such a probe keeps its hash alone, as before (a measurement reads both).
__global g_sp_bit_probes = u64(0)
__global g_sp_bits_off = false

const sp_bits_env_off = os.getenv('CX_FUSED_BIT_PROBE') == '0'

// cx-core-code#309 piece 120 (bits_floor): a key range of at most sp_bits_floor_span values (1 MiB
// of bits) takes the bit table whatever its keys' count — the hash it replaces holds two slots a
// key or more, nine bytes a slot (TPC-H q05's $ordn: ~45,000 order keys of 1 .. 6,000,000, past
// eight times sixteen values a key, ~1.2 MB of hash for 750 KB of bits). g_sp_bits_floor counts
// the bit tables only the floor allowed (fused_bits_floor_test.v); sp_bits_floor_env_off
// (CX_FUSED_BITS_FLOOR=0) and g_sp_bits_floor_off (a test's): eight times sp_dense_span alone, as
// before (a measurement reads both).
__global g_sp_bits_floor = u64(0)
__global g_sp_bits_floor_off = false

const sp_bits_floor_env_off = os.getenv('CX_FUSED_BITS_FLOOR') == '0'
const sp_bits_floor_span = u64(1) << 23

// sp_bits_max_slots: the most key slots a bit table is filled from (one walk of them on the
// caller's thread).
const sp_bits_max_slots = 1 << 20

// sp_make_bits gives int probe `p` — `n` keys of [lo, hi], no direct table — its bit table when
// the range is within eight times sp_dense_span (as many bytes as the direct table may take, a
// bit a value) and every key's value reads present: a key's bit set, every other value's clear.
@[direct_array_access]
fn sp_make_bits(mut p SfProbe, n int, lo i64, hi i64) {
	if sp_bits_env_off || g_sp_bits_off || n == 0 || p.dense.len > 0 || p.text
		|| p.used.len > sp_bits_max_slots || p.used.len != p.ints.len {
		return
	}
	span := u64(hi) - u64(lo)
	by_keys := 8 * sp_dense_span(n)
	floor := !sp_bits_floor_env_off && !g_sp_bits_floor_off && span < sp_bits_floor_span
	if span >= by_keys && !floor {
		return
	}
	mut b := []u64{len: int(span >> 6) + 1}
	for s, u in p.used {
		if u == 0 {
			continue
		}
		if u != 1 {
			// a key whose value reads absent: the three states are the hash's
			return
		}
		off := u64(p.ints[s]) - u64(lo)
		b[int(off >> 6)] |= u64(1) << (off & 63)
	}
	p.bits = b
	p.bmin = lo
	p.bspan = span + 1
	g_sp_bit_probes++
	if span >= by_keys {
		g_sp_bits_floor++
	}
}

// sp_dense_span is the widest key range an int probe of `n` keys reads as a direct table: 64 KiB
// of states, or sixteen a key, whichever is more, up to 16 MiB — fewer bytes than the hash's (at
// least two slots a key, nine bytes a slot; cx-core-code#309: TPC-H q21's 729,000 finished order
// keys of 1 .. 6,000,000 were 8.2 values a key).
fn sp_dense_span(n int) u64 {
	mut w := u64(65536)
	if u64(n) * 16 > w {
		w = u64(n) * 16
	}
	return if w > u64(1) << 24 { u64(1) << 24 } else { w }
}

// sp_probe_of answers [where] `e` as a probe of a map bound in `env` by a field of the records
// `bind` walks, and that field, or none.
fn sp_probe_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?(&SfProbe, int) {
	if isnil(env) {
		return none
	}
	mut x := e
	mut neg := false
	if nt := sf_elem_bool(e, ['not'], 1) {
		if nt.items().len != 1 || sp_rebound('not', env) {
			return none
		}
		x = nt.items()[0]
		neg = true
	}
	pc := sp_call(x, ['present', '\$present'], 1) or { return none }
	if sp_rebound('present', env) {
		return none
	}
	gc := sp_call(pc.args()[0], [], 2) or { return none }
	if !sp_is_map_get(gc.name, env) {
		return none
	}
	mb := gc.args()[0]
	if mb !is cx.ProgramBinding {
		return none
	}
	b := mb as cx.ProgramBinding
	if b.name == bind || b.path().len > 0 || b.type_test() != '' || b.is_rest() {
		return none
	}
	mv := env.bind_get(b.name) or { return none }
	if !mv.is_map_node() {
		return none
	}
	mut f := fl_field_of(gc.args()[1], bind, keys)
	mut slc := &FlSlice(unsafe { nil })
	if f < 0 {
		// cx-core-code#272: a text slice of a field by two int literals (q22's [$str:slice
		// $c.c_phone 1 2]), each cell sliced as the walker slices it before the probe
		sx := fl_slice_of(gc.args()[1], bind, keys, l, env) or { return none }
		f = sx.kids[0].field
		slc = sx.slc
	}
	mut kk := fj_key_kind(l, f)
	if kk == 0 || (!isnil(slc) && kk == 1) {
		return none
	}
	if kk == 1 && isnil(slc) {
		// cx-core-code#163 (q22's $buyers): the probe a dense grouping's [?to-map] kept beside its lazy
		// map (fa_pres_to_map) — no entry or index made
		if lk := fl_pre_find(mv) {
			if lk.pres && isnil(lk.jk) && !isnil(lk.sp) {
				return &SfProbe{
					...*lk.sp
					neg: neg
				}, f
			}
			// cx-core-code#309: any other table kept beside a lazy map (a [?for-map]'s, a
			// grouping's [?to-map]) answers the probe — no entry or index made
			if kp := sp_probe_kept(lk, neg) {
				return kp, f
			}
		}
	}
	entries := mv.map_node().entries()
	if kk == 1 {
		mut size := 16
		for size < 2 * entries.len {
			size *= 2
		}
		mut p := &SfProbe{
			neg:  neg
			mask: u64(size - 1)
			ints: []i64{len: size}
			used: []u8{len: size}
		}
		for en in entries {
			if en.is_compound() {
				return none
			}
			if en.key_type != .int_type {
				continue
			}
			if !en.key_value.is_int() {
				return none
			}
			st := sp_state_of(en)?
			v := en.key_value.int_value()
			mut s := int(fm_hash(v) & p.mask)
			for p.used[s] != 0 && p.ints[s] != v {
				s = int((u64(s) + 1) & p.mask)
			}
			if p.used[s] == 0 {
				p.ints[s] = v
				p.used[s] = st
			}
		}
		sp_make_dense(mut p)
		return p, f
	}
	mut p := &SfProbe{
		text: true
		neg:  neg
		slc:  slc
	}
	for en in entries {
		if en.is_compound() {
			return none
		}
		if en.key_type != .string_type {
			continue
		}
		st := sp_state_of(en)?
		k := cx.cx_nfc_name(en.key_value.string_value())
		if k !in p.strs {
			p.strs[k] = st == 1
		}
	}
	return p, f
}

// g_sp_kept_probes counts the probes read from a lazy map's kept lookup table
// (fused_probe_kept_test.v). sp_kept_env_off (CX_FUSED_PROBE_KEPT=0) and g_sp_kept_off (a test's):
// the probe is planned from the map's entries, as before (a measurement reads both).
__global g_sp_kept_probes = u64(0)
__global g_sp_kept_off = false

const sp_kept_env_off = os.getenv('CX_FUSED_PROBE_KEPT') == '0'

// sp_probe_kept answers the probe of one-int-key lookup table `lk` (the table a [$map:get M K]
// column reads, kept beside M: fl_pre_find): a key the table holds with a value reads present, a
// key it holds whose value reads absent (a slot below zero) reads absent as the entries' probe
// reads it, every other key is not held — fl_lookup_find's answer for each. A table by key
// (FlLookup.dir) is the probe's direct table, a state a cell; a hash is read slot by slot into
// the probe's own. none for a presence table (its own probe, above), a join's keys, a tuple key.
@[direct_array_access]
fn sp_probe_kept(lk &FlLookup, neg bool) ?&SfProbe {
	if sp_kept_env_off || g_sp_kept_off || lk.pres || !isnil(lk.jk) || lk.nk != 1
		|| lk.slot.len == 0 {
		return none
	}
	if lk.dir && lk.dbits.len > 0 {
		// a bit a key value (piece 97): a state a key value from the key's bit
		n := int(lk.dspan)
		mut d := []u8{len: n}
		unsafe {
			pb := &u64(lk.dbits.data)
			pd := &u8(d.data)
			for i in 0 .. n {
				pd[i] = u8((pb[i >> 6] >> u64(i & 63)) & 1)
			}
		}
		g_sp_kept_probes++
		return &SfProbe{
			neg:   neg
			dense: d
			dmin:  lk.dmin
		}
	}
	if lk.dir {
		n := lk.slot.len
		mut d := []u8{len: n}
		unsafe {
			ps := &int(lk.slot.data)
			pd := &u8(d.data)
			for i in 0 .. n {
				pd[i] = u8(ps[i] > 0)
			}
		}
		g_sp_kept_probes++
		return &SfProbe{
			neg:   neg
			dense: d
			dmin:  lk.dmin
		}
	}
	if lk.keys.len < lk.slot.len {
		return none
	}
	if !sp_share_env_off && !g_sp_share_off && lk.keys.len == lk.slot.len
		&& u64(lk.slot.len) == lk.mask + 1 {
		return sp_probe_shared(lk, neg)
	}
	mut n := 0
	for x in lk.slot {
		if x != 0 {
			n++
		}
	}
	mut size := 16
	for size < 2 * n {
		size *= 2
	}
	mut p := &SfProbe{
		neg:  neg
		mask: u64(size - 1)
		ints: []i64{len: size}
		used: []u8{len: size}
	}
	for t in 0 .. lk.slot.len {
		x := lk.slot[t]
		if x == 0 {
			continue
		}
		v := lk.keys[t]
		mut s := int(fm_hash(v) & p.mask)
		for p.used[s] != 0 && p.ints[s] != v {
			s = int((u64(s) + 1) & p.mask)
		}
		if p.used[s] == 0 {
			p.ints[s] = v
			p.used[s] = if x > 0 { u8(1) } else { u8(2) }
		}
	}
	sp_make_dense(mut p)
	g_sp_kept_probes++
	return p
}

// cx-core-code#309 piece 101 (probe_share): g_sp_kept_shared counts the probes that share a kept
// table's key slots (fused_probe_share_test.v). sp_share_env_off (CX_FUSED_PROBE_SHARE=0) and
// g_sp_share_off (a test's): every key inserted again into a table of the probe's own, as before
// (a measurement reads both).
__global g_sp_kept_shared = u64(0)
__global g_sp_share_off = false

const sp_share_env_off = os.getenv('CX_FUSED_PROBE_SHARE') == '0'

// SpShare is one range of a kept table's slots read for a shared probe: its keys and their range.
struct SpShare {
mut:
	n  int
	n2 int // the keys whose value reads absent (state 2)
	lo i64
	hi i64
}

// sp_share_range writes the states of slots [a, b) of kept table `lk` at pu (0 no key, 1 a value,
// 2 a value that reads absent) and answers the range's keys and their least and greatest.
@[direct_array_access]
fn sp_share_range(lk &FlLookup, pu &u8, a int, b int) SpShare {
	mut r := SpShare{}
	for t in a .. b {
		x := lk.slot[t]
		if x == 0 {
			unsafe {
				pu[t] = 0
			}
			continue
		}
		unsafe {
			pu[t] = if x > 0 { u8(1) } else { u8(2) }
		}
		if x < 0 {
			r.n2++
		}
		v := lk.keys[t]
		if r.n == 0 || v < r.lo {
			r.lo = v
		}
		if r.n == 0 || v > r.hi {
			r.hi = v
		}
		r.n++
	}
	return r
}

// sp_share_dense writes the states of the keys in slots [a, b) of `lk` at their offsets from `lo`
// in the probe's direct table pd (each key is one slot's: no two ranges write one cell).
@[direct_array_access]
fn sp_share_dense(lk &FlLookup, pu &u8, pd &u8, lo i64, a int, b int) {
	for t in a .. b {
		unsafe {
			if pu[t] != 0 {
				pd[int(u64(lk.keys[t]) - u64(lo))] = pu[t]
			}
		}
	}
}

// cx-core-code#309 piece 136 (bits_shared): g_sp_bits_par counts the bit tables of shared probes
// the workers filled (fused_bits_shared_test.v). sp_bits_par_env_off (CX_FUSED_BITS_PAR=0) and
// g_sp_bits_par_off (a test's): sp_make_bits' one walk on the caller's thread, as before (a
// measurement reads both).
__global g_sp_bits_par = u64(0)
__global g_sp_bits_par_off = false

const sp_bits_par_env_off = os.getenv('CX_FUSED_BITS_PAR') == '0'

// sp_share_bits sets the bit of each key in slots [a, b) of `lk` at its offset from `lo` in the
// probe's bit table pb. Two ranges' keys may share a word: each bit is set by a compare-and-swap
// of its word, so no range's bit is lost to another's write.
@[direct_array_access]
fn sp_share_bits(lk &FlLookup, pu &u8, pb &u64, lo i64, a int, b int) {
	for t in a .. b {
		unsafe {
			if pu[t] == 0 {
				continue
			}
			off := u64(lk.keys[t]) - u64(lo)
			w := &pb[int(off >> 6)]
			m := u64(1) << (off & 63)
			mut old := C.atomic_load_u64(w)
			for (old & m) == 0 {
				if C.atomic_compare_exchange_weak_u64(w, &old, old | m) {
					break
				}
			}
		}
	}
}

// sp_bits_shared gives shared probe `p` of table `lk` — `n` keys of [lo, hi], `absent` of them
// with a value that reads absent, the slots' states at pu — the bit table sp_make_bits would make
// (its rule, its bits), filled by `t` workers, a range of slots each; false when sp_make_bits
// makes none or the one walk stands (one worker, the switch off).
fn sp_bits_shared(mut p SfProbe, lk &FlLookup, pu &u8, n int, absent int, lo i64, hi i64, t int) bool {
	if t < 2 || sp_bits_par_env_off || g_sp_bits_par_off || sp_bits_env_off || g_sp_bits_off
		|| n == 0 || absent > 0 || p.dense.len > 0 || p.text || p.used.len > sp_bits_max_slots
		|| p.used.len != p.ints.len {
		return false
	}
	span := u64(hi) - u64(lo)
	by_keys := 8 * sp_dense_span(n)
	floor := !sp_bits_floor_env_off && !g_sp_bits_floor_off && span < sp_bits_floor_span
	if span >= by_keys && !floor {
		return false
	}
	mut b := []u64{len: int(span >> 6) + 1}
	pb := unsafe { &u64(b.data) }
	sz := p.used.len
	fw_run(t, fn [lk, pu, pb, lo, sz, t] (w int) {
		sp_share_bits(lk, pu, pb, lo, int(i64(sz) * w / t), int(i64(sz) * (w + 1) / t))
	})
	p.bits = b
	p.bmin = lo
	p.bspan = span + 1
	g_sp_bit_probes++
	if span >= by_keys {
		g_sp_bits_floor++
	}
	g_sp_bits_par++
	return true
}

// sp_probe_shared answers the probe of hashed one-int-key table `lk` (its own slots, a slot a
// mask value: fm_hash's home slot, the next on a collision — the probe's own walk) with the
// table's key slots as the probe's and each slot's state read in one walk of the slots, a range
// a worker; the keys' range read in that walk gives the probe its direct table when it is narrow
// enough (sp_make_dense's rule), filled on the workers. No key is hashed or placed again
// (sp_probe_kept counted the slots and inserted every key into a table of the probe's own, on
// the caller's thread: 35 + 17 of the caller's ~150 query samples in q07 x20, cell box-p-cea39).
fn sp_probe_shared(lk &FlLookup, neg bool) ?&SfProbe {
	sz := lk.slot.len
	mut used := fa_unfilled[u8](sz)
	pu := unsafe { &u8(used.data) }
	t := fused_workers(sz / 65536 + 1)
	mut rs := []SpShare{len: t}
	pr := unsafe { &SpShare(rs.data) }
	fw_run(t, fn [lk, pu, sz, t, pr] (w int) {
		unsafe {
			pr[w] = sp_share_range(lk, pu, int(i64(sz) * w / t), int(i64(sz) * (w + 1) / t))
		}
	})
	mut n := 0
	mut n2 := 0
	mut lo := i64(0)
	mut hi := i64(0)
	for r in rs {
		if r.n == 0 {
			continue
		}
		n2 += r.n2
		if n == 0 || r.lo < lo {
			lo = r.lo
		}
		if n == 0 || r.hi > hi {
			hi = r.hi
		}
		n += r.n
	}
	mut p := &SfProbe{
		neg:  neg
		mask: lk.mask
		ints: unsafe { lk.keys }
		used: used
	}
	if n > 0 && u64(hi) - u64(lo) < sp_dense_span(n) {
		mut d := []u8{len: int(u64(hi) - u64(lo)) + 1}
		pd := unsafe { &u8(d.data) }
		fw_run(t, fn [lk, pu, pd, lo, sz, t] (w int) {
			sp_share_dense(lk, pu, pd, lo, int(i64(sz) * w / t), int(i64(sz) * (w + 1) / t))
		})
		p.dense = d
		p.dmin = lo
		g_sp_dense_probes++
	} else if n > 0 {
		// piece 136 (bits_shared): the bit table filled on the workers, a range of slots each
		if !sp_bits_shared(mut p, lk, pu, n, n2, lo, hi, t) {
			sp_make_bits(mut p, n, lo, hi)
		}
	}
	g_sp_kept_probes++
	g_sp_kept_shared++
	return p
}

// sp_make_dense gives int probe `p` its direct table when its keys' range is narrow enough
// (sp_dense_span): each key's state at its offset from the least key, 0 elsewhere.
fn sp_make_dense(mut p SfProbe) {
	mut n := 0
	mut lo := i64(0)
	mut hi := i64(0)
	for s, u in p.used {
		if u == 0 {
			continue
		}
		v := p.ints[s]
		if n == 0 || v < lo {
			lo = v
		}
		if n == 0 || v > hi {
			hi = v
		}
		n++
	}
	if n == 0 {
		return
	}
	if u64(hi) - u64(lo) >= sp_dense_span(n) {
		// piece 109: too wide for a state a value — a bit a value when within eight times that
		sp_make_bits(mut p, n, lo, hi)
		return
	}
	mut d := []u8{len: int(u64(hi) - u64(lo)) + 1}
	for s, u in p.used {
		if u != 0 {
			d[int(u64(p.ints[s]) - u64(lo))] = u
		}
	}
	p.dense = d
	p.dmin = lo
	g_sp_dense_probes++
}

// sp_state_of answers how [$present [$map:get …]] reads entry `en`'s value: 1 present, 2 absent (a
// declared entry, an absence); none for a lazy sequence, which only the walker forces.
fn sp_state_of(en cx.MapEntry) ?u8 {
	if en.decl_kind() != '' {
		return 2
	}
	if en.value.is_iterator_node() {
		return none
	}
	return if is_absence_node(en.value) { u8(2) } else { u8(1) }
}

// sp_call answers `n` as a plain positional call of `nargs` arguments named in `names` (any name
// when `names` is empty), or none.
fn sp_call(n cx.ProgramNode, names []string, nargs int) ?cx.ProgramCall {
	if n !is cx.ProgramCall {
		return none
	}
	c := n as cx.ProgramCall
	if (names.len > 0 && c.name !in names) || c.args().len != nargs || c.path().len > 0 || c.fallible()
		|| c.must_succeed() || c.arg_labels().any(it != '') {
		return none
	}
	return c
}

// sp_rebound reports whether a call of `name` runs the program's own function (fused_name_rebound).
fn sp_rebound(name string, env &MatchEnv) bool {
	return fused_name_rebound(name, env)
}

// sp_is_map_get reports whether call name `raw` is cx-stdlib/map's `get` through its import alias.
fn sp_is_map_get(raw string, env &MatchEnv) bool {
	return sp_is_lib_fn(raw, 'cx-stdlib/map', 'get', env)
}

// sp_is_lib_fn reports whether call name `raw` is library `lib`'s function `fname` through its import
// alias, the program not rebinding it.
fn sp_is_lib_fn(raw string, lib string, fname string, env &MatchEnv) bool {
	name := if raw.starts_with('$') { raw[1..] } else { raw }
	idx := name.index(':') or { return false }
	if name[idx + 1..] != fname || isnil(env.state) || sp_rebound(name, env) {
		return false
	}
	mut st := unsafe { env.state }
	m := st.module_alias_get(name[..idx]) or { return false }
	return m.name == lib
}

// g_sp_dense_probes counts the int probes made with a direct table over their key range
// (fused_dense_probe_test.v)
__global g_sp_dense_probes = u64(0)

// sp_has_int answers whether probe `p` keeps a row whose key is `v`.
@[direct_array_access; inline]
fn sp_has_int(p &SfProbe, v i64) bool {
	if p.dense.len > 0 {
		// unsigned: a key below dmin wraps past the table's length
		off := u64(v) - u64(p.dmin)
		if off < u64(p.dense.len) {
			st := p.dense[off]
			return if st == 0 { p.neg } else { (st == 1) != p.neg }
		}
		return p.neg
	}
	if p.bits.len > 0 {
		// piece 109: a bit a key value (every key's value present)
		off := u64(v) - u64(p.bmin)
		if off < p.bspan {
			return (((p.bits[off >> 6] >> (off & 63)) & 1) == 1) != p.neg
		}
		return p.neg
	}
	mut s := int(fm_hash(v) & p.mask)
	for p.used[s] != 0 {
		if p.ints[s] == v {
			return (p.used[s] == 1) != p.neg
		}
		s = int((u64(s) + 1) & p.mask)
	}
	return p.neg
}

// g_sp_miss_off (a test's) and sp_miss_env_off (CX_FUSED_PROBE_MISS=0): a text probe reads its
// table as before cx-core-code#309 piece 117 (the slice's text made, a missed read's error value
// made; a measurement reads both).
__global g_sp_miss_off = false

const sp_miss_env_off = os.getenv('CX_FUSED_PROBE_MISS') == '0'

// sp_slice_peek is str_slice_text(s, lo, hi) for a lookup alone: the slice of a short ASCII text
// is answered where its bytes are (no copy; the caller keeps `s` and does not keep the answer),
// any other text's by str_slice_text.
@[inline]
fn sp_slice_peek(s string, lo int, hi int) string {
	if s.len < str_idx_min_len && str_bytes_ascii(s) {
		start := if lo < 1 { 1 } else { lo }
		end := if hi > s.len { s.len } else { hi }
		if start > s.len || end < start {
			return ''
		}
		return unsafe { tos(s.str + start - 1, end - start + 1) }
	}
	return str_slice_text(s, lo, hi)
}

// sp_has_text answers whether probe `p` keeps a row whose key is the text `s`. piece 117
// (probe_miss): the table is asked whether it holds the key before it is read — a missed
// `m[k] or { … }` builds an error value first, one allocation a row the map does not hold, and the
// pass's workers met at the allocator (TPC-H q22's candidates: 108,000 of 150,000 rows) — and a
// slice is looked up where its bytes are (sp_slice_peek).
@[inline]
fn sp_has_text(p &SfProbe, s string) bool {
	if sp_miss_env_off || g_sp_miss_off {
		t0 := if isnil(p.slc) { s } else { str_slice_text(s, p.slc.lo, p.slc.hi) }
		has := p.strs[cx.cx_nfc_name(t0)] or { false }
		return has != p.neg
	}
	t := if isnil(p.slc) { s } else { sp_slice_peek(s, p.slc.lo, p.slc.hi) }
	k := cx.cx_nfc_name(t)
	if k in p.strs {
		return p.strs[k] != p.neg
	}
	return p.neg
}

// sf_pred_kernel names a [where]'s kernel in the plan record: :lookup for a probe, :filter else.
@[inline]
fn sf_pred_kernel(pd SfPred) string {
	return if isnil(pd.probe) && isnil(pd.lkc) { 'filter' } else { 'lookup' }
}
