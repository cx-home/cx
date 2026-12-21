module store

import cx

// store_range_packed.v — the range index's numerals PACKED (store.md §6.5
// 'Resident cost', cx-platform-store#58 step 2). An exact-family numeral is
// kept as a scaled integer — its value times 10^scale, the index's largest
// decimal scale so far — beside its document position, 16 bytes a value and
// no string, instead of a {string, int} entry and its string (~40 bytes). The
// order of the keys is the numerals' mathematical order (one scale for all).
// A numeral that does not fit (more than 18 decimals, or past i64 at the
// scale) unpacks the whole index back to the string entries, which answer
// exactly as before. A numeral whose spelling is not the key's own rendering
// ("9.50", "+5", "007") keeps its spelling beside it, so facets name values as
// the documents spell them. Seeks compare a literal with a key through the
// key's rendering and cx_exact_num_cmp — the evaluator's own order — so the
// candidates are the string entries' candidates, position for position.

struct NumEnt {
	key i64
	pos u32
	// the document's spelling when it is not the key's own rendering: an
	// index into pspells (0: the rendering) — per entry, since one document
	// may hold several values (cx-platform-store#58)
	sp u32
}

const range_pack_max_scale = 18

// range_parse_numeral: (mantissa, scale, ok) of an exact numeral's text —
// "-12.340" is (-12340, 3); false when it does not fit an i64
fn range_parse_numeral(s string) (i64, int, bool) {
	mut neg := false
	mut b := s
	if b.starts_with('-') {
		neg = true
		b = b[1..]
	} else if b.starts_with('+') {
		b = b[1..]
	}
	if b.len == 0 {
		return 0, 0, false
	}
	mut m := i64(0)
	mut sc := 0
	mut seen_dot := false
	for c in b {
		if c == `.` {
			if seen_dot {
				return 0, 0, false
			}
			seen_dot = true
			continue
		}
		if c < `0` || c > `9` {
			return 0, 0, false
		}
		if seen_dot {
			sc++
		}
		if m > (max_i64 - i64(c - `0`)) / 10 {
			return 0, 0, false
		}
		m = m * 10 + i64(c - `0`)
	}
	if sc > range_pack_max_scale {
		return 0, 0, false
	}
	return if neg { -m } else { m }, sc, true
}

fn range_pow10(n int) i64 {
	mut p := i64(1)
	for _ in 0 .. n {
		p *= 10
	}
	return p
}

// range_render_key renders a key at `scale` in its shortest exact spelling:
// "12.5" for 12500 at scale 3, "-7" for -7000, "0" for 0
fn range_render_key(key i64, scale int) string {
	neg := key < 0
	mut a := if neg { u64(-(key + 1)) + 1 } else { u64(key) }
	mut ds := a.str()
	if scale > 0 {
		if ds.len <= scale {
			ds = '0'.repeat(scale - ds.len + 1) + ds
		}
		mut ip := ds[..ds.len - scale]
		mut fp := ds[ds.len - scale..].trim_right('0')
		ds = if fp == '' { ip } else { '${ip}.${fp}' }
	}
	if neg && ds != '0' {
		return '-' + ds
	}
	return ds
}

// pack_add adds the numeral text `v` at `pos` packed; false when it cannot
// be packed (the caller unpacks the index)
fn (mut ix RangeIndex) pack_add(v string, pos int) bool {
	m, sc, ok := range_parse_numeral(v)
	if !ok || pos < 0 || i64(pos) > i64(max_u32) {
		return false
	}
	if sc > ix.pscale {
		if !ix.pack_rescale(sc) {
			return false
		}
	}
	f := range_pow10(ix.pscale - sc)
	if m != 0 && (m > max_i64 / f || m < -(max_i64 / f)) {
		return false
	}
	key := m * f
	mut sp := u32(0)
	if range_render_key(key, ix.pscale) != v {
		if ix.pspells.len == 0 {
			ix.pspells << ''
		}
		ix.pspells << v
		sp = u32(ix.pspells.len - 1)
	}
	ix.pnum << NumEnt{
		key: key
		pos: u32(pos)
		sp:  sp
	}
	return true
}

// pack_rescale moves every key to the larger scale `sc`; false on overflow
fn (mut ix RangeIndex) pack_rescale(sc int) bool {
	if sc > range_pack_max_scale {
		return false
	}
	f := range_pow10(sc - ix.pscale)
	lim := max_i64 / f
	for e in ix.pnum {
		if e.key > lim || e.key < -lim {
			return false
		}
	}
	for i in 0 .. ix.pnum.len {
		ix.pnum[i] = NumEnt{
			key: ix.pnum[i].key * f
			pos: ix.pnum[i].pos
			sp:  ix.pnum[i].sp
		}
	}
	ix.pscale = sc
	return true
}

// pack_spelling: the text the document spells the packed value at `e` with
fn (ix &RangeIndex) pack_spelling(e NumEnt) string {
	if e.sp > 0 && int(e.sp) < ix.pspells.len {
		return ix.pspells[e.sp]
	}
	return range_render_key(e.key, ix.pscale)
}

// unpack turns the packed numerals back into string entries (a numeral that
// does not pack arrived): from here on the index keeps strings, as before
fn (mut ix RangeIndex) unpack() {
	for e in ix.pnum {
		ix.num << RangeEntry{
			val: ix.pack_spelling(e)
			pos: int(e.pos)
		}
	}
	ix.pnum = []NumEnt{}
	ix.pnum_sorted = 0
	ix.pspells = []string{}
	ix.packed = false
	ix.num_sorted = 0
	ix.dirty = true
}

fn range_nument_cmp(a &NumEnt, b &NumEnt) int {
	if a.key < b.key {
		return -1
	}
	if a.key > b.key {
		return 1
	}
	return 0
}

// range_merge_tail_num: range_merge_tail for packed numerals (stable)
fn range_merge_tail_num(arr []NumEnt, k int) []NumEnt {
	if k >= arr.len {
		return arr
	}
	// the tail copied entry by entry, never through a slice (range_merge_tail)
	mut tail := []NumEnt{cap: arr.len - k}
	for i in k .. arr.len {
		tail << arr[i]
	}
	tail.sort_with_compare(range_nument_cmp)
	if k == 0 {
		return tail
	}
	if tail.len <= range_insert_max {
		// cx-platform-store#65: a few entries go in at their places (range_merge_tail)
		mut out := unsafe { arr }
		out.trim(k)
		for t in tail {
			mut lo := 0
			mut hi := out.len
			for lo < hi {
				mid := (lo + hi) / 2
				if t.key < out[mid].key {
					hi = mid
				} else {
					lo = mid + 1
				}
			}
			out.insert(lo, t)
		}
		return out
	}
	mut out := []NumEnt{cap: arr.len}
	mut i := 0
	mut j := 0
	for i < k && j < tail.len {
		if tail[j].key < arr[i].key {
			out << tail[j]
			j++
		} else {
			out << arr[i]
			i++
		}
	}
	for i < k {
		out << arr[i]
		i++
	}
	for j < tail.len {
		out << tail[j]
		j++
	}
	return out
}

// the first packed index whose value is not < key (the key a numeral text)
fn (ix &RangeIndex) pack_lower_bound(key string) int {
	mut lo := 0
	mut hi := ix.pnum.len
	for lo < hi {
		mid := (lo + hi) / 2
		if cx.cx_exact_num_cmp(range_render_key(ix.pnum[mid].key, ix.pscale), key) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// the first packed index whose value is > key
fn (ix &RangeIndex) pack_upper_bound(key string) int {
	mut lo := 0
	mut hi := ix.pnum.len
	for lo < hi {
		mid := (lo + hi) / 2
		if cx.cx_exact_num_cmp(range_render_key(ix.pnum[mid].key, ix.pscale), key) <= 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// pack_seek: range_seek over the packed numerals
fn (ix &RangeIndex) pack_seek(key string, op string, mut out map[int]bool) {
	lo := ix.pack_lower_bound(key)
	hi := ix.pack_upper_bound(key)
	mut a := 0
	mut b := 0
	match op {
		'=' { a, b = lo, hi }
		'<' { a, b = 0, lo }
		'<=' { a, b = 0, hi }
		'>' { a, b = hi, ix.pnum.len }
		'>=' { a, b = lo, ix.pnum.len }
		else { return }
	}
	for i in a .. b {
		out[int(ix.pnum[i].pos)] = true
	}
}

// num_view: the numerals as string entries in their order — the string array
// itself when the index is unpacked, else built from the packed keys (with the
// documents' spellings) once per version, for facets
fn (mut ix RangeIndex) num_view() []RangeEntry {
	if !ix.packed {
		return ix.num
	}
	if ix.nview_ver != ix.ver || ix.nview.len != ix.pnum.len {
		mut v := []RangeEntry{cap: ix.pnum.len}
		for e in ix.pnum {
			v << RangeEntry{
				val: ix.pack_spelling(e)
				pos: int(e.pos)
			}
		}
		ix.nview = v
		ix.nview_ver = ix.ver
	}
	return ix.nview
}

// step 3 (store.md §6.5 'Resident cost'): the text order PACKED. While the
// index holds at most range_intern_max distinct texts, an element of txt_non
// is its text's number (u16) beside the document position (u32) — 8 bytes, no
// string reference — and each distinct text is held once in ptexts. The order
// is the texts' byte order (the string entries' order); the 65,537th distinct
// text unpacks the text order back to string entries, with the same answers.
struct TxtEnt {
	pos u32
	id  u16
}

// txt_add adds the text `v` at `pos` to the text order
fn (mut ix RangeIndex) txt_add(v string, pos int) {
	if ix.tpacked {
		if pos >= 0 && i64(pos) <= i64(max_u32) {
			if id := ix.tids[v] {
				ix.ptxt << TxtEnt{
					pos: u32(pos)
					id:  id
				}
				return
			}
			if ix.ptexts.len < range_intern_max {
				id := u16(ix.ptexts.len)
				ix.ptexts << v
				ix.tids[v] = id
				ix.ptxt << TxtEnt{
					pos: u32(pos)
					id:  id
				}
				return
			}
		}
		ix.txt_unpack()
	}
	ix.txt_non << RangeEntry{
		val: ix.intern(v)
		pos: pos
	}
}

// txt_unpack turns the packed text order back into string entries (each text
// still shared through `interned`); its ordered prefix stays ordered
fn (mut ix RangeIndex) txt_unpack() {
	for t in ix.ptexts {
		if ix.interned.len < range_intern_max {
			ix.interned[t] = t
		}
	}
	mut v := []RangeEntry{cap: ix.ptxt.len}
	for e in ix.ptxt {
		v << RangeEntry{
			val: ix.ptexts[e.id]
			pos: int(e.pos)
		}
	}
	ix.txt_non = v
	ix.txt_non_sorted = ix.ptxt_sorted
	ix.ptxt = []TxtEnt{}
	ix.ptxt_sorted = 0
	ix.ptexts = []string{}
	ix.tids = map[string]u16{}
	ix.tpacked = false
	ix.dirty = true
}

// txt_ranks: each text number's place in the texts' byte order
fn (ix &RangeIndex) txt_ranks() []int {
	mut order := []int{len: ix.ptexts.len, init: index}
	texts := ix.ptexts
	order.sort_with_compare(fn [texts] (a &int, b &int) int {
		ta := texts[*a]
		tb := texts[*b]
		return if ta < tb {
			-1
		} else if ta > tb {
			1
		} else {
			0
		}
	})
	mut rank := []int{len: ix.ptexts.len}
	for r, id in order {
		rank[id] = r
	}
	return rank
}

// txt_merge_tail: range_merge_tail for the packed text order — the tail sorted
// by (text, position) through one integer key each, then merged (stable)
fn (ix &RangeIndex) txt_merge_tail(arr []TxtEnt, k int) []TxtEnt {
	if k >= arr.len {
		return arr
	}
	rank := ix.txt_ranks()
	mut keys := []u64{cap: arr.len - k}
	// read entry by entry, never through a slice (range_merge_tail)
	for i in k .. arr.len {
		e := arr[i]
		keys << (u64(rank[e.id]) << 32) | u64(e.pos)
	}
	keys.sort()
	mut byrank := []u16{len: rank.len}
	for id, r in rank {
		byrank[r] = u16(id)
	}
	mut tail := []TxtEnt{cap: keys.len}
	for kk in keys {
		tail << TxtEnt{
			pos: u32(kk & 0xffffffff)
			id:  byrank[int(kk >> 32)]
		}
	}
	if k == 0 {
		return tail
	}
	if tail.len <= range_insert_max {
		// cx-platform-store#65: a few entries go in at their places (range_merge_tail)
		mut out := unsafe { arr }
		out.trim(k)
		for t in tail {
			mut lo := 0
			mut hi := out.len
			for lo < hi {
				mid := (lo + hi) / 2
				if rank[t.id] < rank[out[mid].id] {
					hi = mid
				} else {
					lo = mid + 1
				}
			}
			out.insert(lo, t)
		}
		return out
	}
	mut out := []TxtEnt{cap: arr.len}
	mut i := 0
	mut j := 0
	for i < k && j < tail.len {
		if rank[tail[j].id] < rank[arr[i].id] {
			out << tail[j]
			j++
		} else {
			out << arr[i]
			i++
		}
	}
	for i < k {
		out << arr[i]
		i++
	}
	for j < tail.len {
		out << tail[j]
		j++
	}
	return out
}

// the first packed text index whose text is not < key
fn (ix &RangeIndex) txt_lower_bound(key string) int {
	mut lo := 0
	mut hi := ix.ptxt.len
	for lo < hi {
		mid := (lo + hi) / 2
		if ix.ptexts[ix.ptxt[mid].id] < key {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// the first packed text index whose text is > key
fn (ix &RangeIndex) txt_upper_bound(key string) int {
	mut lo := 0
	mut hi := ix.ptxt.len
	for lo < hi {
		mid := (lo + hi) / 2
		if ix.ptexts[ix.ptxt[mid].id] <= key {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// txt_seek: range_seek over the text order, packed or not
fn (ix &RangeIndex) txt_seek(key string, op string, mut out map[int]bool) {
	if !ix.tpacked {
		range_seek(ix.txt_non, key, op, false, mut out)
		return
	}
	lo := ix.txt_lower_bound(key)
	hi := ix.txt_upper_bound(key)
	mut a := 0
	mut b := 0
	match op {
		'=' { a, b = lo, hi }
		'<' { a, b = 0, lo }
		'<=' { a, b = 0, hi }
		'>' { a, b = hi, ix.ptxt.len }
		'>=' { a, b = lo, ix.ptxt.len }
		else { return }
	}
	for i in a .. b {
		out[int(ix.ptxt[i].pos)] = true
	}
}

// txt_len: how many values the text order holds
fn (ix &RangeIndex) txt_len() int {
	return if ix.tpacked { ix.ptxt.len } else { ix.txt_non.len }
}

// txt_view: the text order as string entries — txt_non itself when unpacked,
// else built from the packed order once per version, for facets
fn (mut ix RangeIndex) txt_view() []RangeEntry {
	if !ix.tpacked {
		return ix.txt_non
	}
	if ix.tview_ver != ix.ver || ix.tview.len != ix.ptxt.len {
		mut v := []RangeEntry{cap: ix.ptxt.len}
		for e in ix.ptxt {
			v << RangeEntry{
				val: ix.ptexts[e.id]
				pos: int(e.pos)
			}
		}
		ix.tview = v
		ix.tview_ver = ix.ver
	}
	return ix.tview
}
