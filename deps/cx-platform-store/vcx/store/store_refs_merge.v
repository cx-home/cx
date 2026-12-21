module store

import cxstore
import hash

// store_refs_merge.v — the byte-level merge of two adjacent refs levels
// (cx-platform-store#17; store.md §10.1 Refs images). Two CXREFS05 levels store
// their records alike, so the merge copies each surviving record's key and
// value fields as they are and merge-joins the two levels' sorted indexes: no
// key is rendered as text and parsed back, no key is searched for in the other
// level, and no index is sorted again. Its image is cold_merge_records', byte
// for byte (store_refs_merge_test.v); a pair with an older level takes that path.

// cold_bytes_order compares data_a[ao..ao+al] with data_b[bo..bo+bl] in string
// order: bytes up to the shorter length, then the shorter first
fn cold_bytes_order(da []u8, ao int, al int, db []u8, bo int, bl int) int {
	n := if al < bl { al } else { bl }
	for i in 0 .. n {
		x := da[ao + i]
		y := db[bo + i]
		if x != y {
			return if x < y { -1 } else { 1 }
		}
	}
	return if al < bl {
		-1
	} else if al > bl {
		1
	} else {
		0
	}
}

// cold_k16_order compares the u16-length field at `x` of `c` with the one at
// `y` of `d`, in the text order of the keys they hold (a stored digest compares
// as the address it names)
fn cold_k16_order(c &ColdRefs, x int, d &ColdRefs, y int) int {
	lx := c.im.u16(x)
	ly := d.im.u16(y)
	dx := c.v5 && lx == cold_k16_digest
	dy := d.v5 && ly == cold_k16_digest
	if dx && dy {
		c.im.ensure(x + 2, 32)
		d.im.ensure(y + 2, 32)
		mut ta := [cold_stack_key]u8{}
		mut tb := [cold_stack_key]u8{}
		return cold_bytes_order(c.im.span(x + 2, 32, &ta[0]), 0, 32, d.im.span(y + 2, 32, &tb[0]), 0, 32)
	}
	if dx {
		return c.im.address_cmp(x + 2, d.im.text(y + 2, ly))
	}
	if dy {
		return -d.im.address_cmp(y + 2, c.im.text(x + 2, lx))
	}
	c.im.ensure(x + 2, lx)
	d.im.ensure(y + 2, ly)
	mut ta := [cold_stack_key]u8{}
	mut tb := [cold_stack_key]u8{}
	return cold_bytes_order(c.im.span(x + 2, lx, &ta[0]), 0, lx, d.im.span(y + 2, ly, &tb[0]), 0, ly)
}

// cold_name_order compares the alias names of record `x` of `c` and record `y`
// of `d`
fn cold_name_order(c &ColdRefs, x int, d &ColdRefs, y int) int {
	nx := c.alias_nlen(x)
	ny := d.alias_nlen(y)
	c.im.ensure(x + 4, nx)
	d.im.ensure(y + 4, ny)
	mut ta := [cold_stack_key]u8{}
	mut tb := [cold_stack_key]u8{}
	return cold_bytes_order(c.im.span(x + 4, nx, &ta[0]), 0, nx, d.im.span(y + 4, ny, &tb[0]), 0, ny)
}

// cold_dead_name_order compares the alias name of record `x` of `c` with the
// dead-alias record `y` of `d` (u32 length, name)
fn cold_dead_name_order(c &ColdRefs, x int, d &ColdRefs, y int) int {
	nx := c.alias_nlen(x)
	ny := d.im.u32(y)
	c.im.ensure(x + 4, nx)
	d.im.ensure(y + 4, ny)
	mut ta := [cold_stack_key]u8{}
	mut tb := [cold_stack_key]u8{}
	return cold_bytes_order(c.im.span(x + 4, nx, &ta[0]), 0, nx, d.im.span(y + 4, ny, &tb[0]), 0, ny)
}

// cold_field_put appends the u16-length field at `at` of `c` as it is stored
fn cold_field_put(mut b []u8, c &ColdRefs, at int) {
	n := 2 + c.k16_size(at)
	mut t := [cold_stack_key]u8{}
	cxstore.bytes_put(mut b, c.im.span(at, n, &t[0]))
}

// cold_field_hash — the filter hash of the doc key field at `at` of `c`:
// cold_key_hash of the key it holds, from its stored bytes
fn cold_field_hash(c &ColdRefs, at int) u64 {
	l := c.im.u16(at)
	n := if c.v5 && l == cold_k16_digest { 32 } else { l }
	mut t := [cold_stack_key]u8{}
	k := c.im.span(at + 2, n, &t[0])
	return hash.wyhash_c(k.data, u64(n), cold_filter_seed)
}

// cold_join_pairs merge-joins two sorted record lists by `order`: the record
// pairs both hold (lower rec -> upper rec)
// ColdRecMap — record offset -> value for one merge (cx-platform-store#26):
// an open-addressed table sized once for the records it can hold (at most
// half full), so a merge allocates each table once rather than a collector map
// that rehashes as it grows — the maps were most of a merge's garbage (~300
// bytes a merged record at 300,000 rows, against ~150 of image).
struct ColdRecMap {
mut:
	keys []int // record offset + 1; 0 = empty
	vals []i64
	mask int
	n    int
	// P23X (CX_2037_CKLEAN): a list of (record offset, value) pairs, sorted by
	// seal() before the first lookup — 16 B an entry, not a table at most half
	// full (32-64 B an entry)
	list   bool
	sorted bool
}

// cold_rec_out — a merge's map of written records: the list form with
// CX_2037_CKLEAN on, else the table
fn cold_rec_out(n int) ColdRecMap {
	if cklean_on() {
		return ColdRecMap{
			keys: []int{cap: n}
			vals: []i64{cap: n}
			list: true
		}
	}
	return cold_rec_map(n)
}

// seal sorts a list-form map by record offset (no-op for a table); every set
// comes before it, every get after it
fn (mut m ColdRecMap) seal() {
	if !m.list || m.sorted {
		return
	}
	m.sorted = true
	n := m.keys.len
	mut asc := true
	for i in 1 .. n {
		if m.keys[i - 1] > m.keys[i] {
			asc = false
			break
		}
	}
	if asc {
		return
	}
	// heapsort of the pairs in place (no buffer)
	mut start := n / 2 - 1
	for start >= 0 {
		m.sift(start, n)
		start--
	}
	mut end := n - 1
	for end > 0 {
		m.swap(0, end)
		m.sift(0, end)
		end--
	}
}

fn (mut m ColdRecMap) swap(i int, j int) {
	k := m.keys[i]
	m.keys[i] = m.keys[j]
	m.keys[j] = k
	v := m.vals[i]
	m.vals[i] = m.vals[j]
	m.vals[j] = v
}

fn (mut m ColdRecMap) sift(root0 int, n int) {
	mut root := root0
	for {
		mut c := 2 * root + 1
		if c >= n {
			return
		}
		if c + 1 < n && m.keys[c + 1] > m.keys[c] {
			c++
		}
		if m.keys[root] >= m.keys[c] {
			return
		}
		m.swap(root, c)
		root = c
	}
}

// lfind — the list form's index of `k`, or -1
fn (m &ColdRecMap) lfind(k int) int {
	mut lo := 0
	mut hi := m.keys.len - 1
	for lo <= hi {
		mid := (lo + hi) / 2
		x := m.keys[mid]
		if x == k {
			return mid
		}
		if x < k {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return -1
}

fn cold_rec_map(n int) ColdRecMap {
	mut c := 16
	for c < 2 * n + 2 {
		c <<= 1
	}
	return ColdRecMap{
		keys: []int{len: c}
		vals: []i64{len: c}
		mask: c - 1
	}
}

@[inline]
fn (m &ColdRecMap) slot(k int) int {
	mut i := int((u64(k) * u64(0x9E3779B97F4A7C15)) >> 32) & m.mask
	for {
		kk := m.keys[i]
		if kk == 0 || kk == k + 1 {
			return i
		}
		i = (i + 1) & m.mask
	}
	return i
}

fn (mut m ColdRecMap) set(k int, v i64) {
	if m.list {
		m.keys << k
		m.vals << v
		m.n++
		return
	}
	i := m.slot(k)
	if m.keys[i] == 0 {
		m.n++
	}
	m.keys[i] = k + 1
	m.vals[i] = v
}

fn (m &ColdRecMap) get(k int) ?i64 {
	if m.list {
		x := m.lfind(k)
		if x < 0 {
			return none
		}
		return m.vals[x]
	}
	i := m.slot(k)
	if m.keys[i] == 0 {
		return none
	}
	return m.vals[i]
}

fn (m &ColdRecMap) geti(k int) ?int {
	if m.list {
		x := m.lfind(k)
		if x < 0 {
			return none
		}
		return int(m.vals[x])
	}
	i := m.slot(k)
	if m.keys[i] == 0 {
		return none
	}
	return int(m.vals[i])
}

fn (m &ColdRecMap) has(k int) bool {
	if m.list {
		return m.lfind(k) >= 0
	}
	return m.keys[m.slot(k)] != 0
}

// vals_set answers the table of this table's values (each a record offset)
fn (m &ColdRecMap) vals_set() ColdRecMap {
	if m.list {
		mut ks := []int{len: m.vals.len}
		mut vs := []i64{len: m.vals.len, init: 1}
		for i, v in m.vals {
			ks[i] = int(v)
		}
		mut l := ColdRecMap{
			keys: ks
			vals: vs
			n:    ks.len
			list: true
		}
		l.seal()
		return l
	}
	mut o := cold_rec_map(m.n)
	for i, k in m.keys {
		if k != 0 {
			o.set(int(m.vals[i]), 1)
		}
	}
	return o
}

// cold_rec_map_of answers the table of keys `ka` to values `kb`, sized for
// what it holds: a merge's hits and removals are found first, and are mostly
// none (each batch's keys are new)
fn cold_rec_map_of(ka []int, kb []int) ColdRecMap {
	if cklean_on() {
		// P23X: the list form on the join's own keys (sorted by seal), not a
		// table at most half full
		mut vals := []i64{len: kb.len}
		for i, v in kb {
			vals[i] = v
		}
		mut l := ColdRecMap{
			keys: ka
			vals: vals
			n:    ka.len
			list: true
		}
		l.seal()
		return l
	}
	mut m := cold_rec_map(ka.len)
	for i, k in ka {
		m.set(k, kb[i])
	}
	return m
}

fn cold_join_docs(a &ColdRefs, b &ColdRefs) ColdRecMap {
	mut ka := []int{}
	mut kb := []int{}
	mut i := 0
	mut j := 0
	for i < a.ndocs && j < b.ndocs {
		ar := a.doc_sorted_rec(i)
		br := b.doc_sorted_rec(j)
		c := cold_k16_order(a, ar + 1, b, br + 1)
		if c == 0 {
			ka << ar
			kb << br
			i++
			j++
		} else if c < 0 {
			i++
		} else {
			j++
		}
	}
	return cold_rec_map_of(ka, kb)
}

fn cold_join_aliases(a &ColdRefs, b &ColdRefs) ColdRecMap {
	mut ka := []int{}
	mut kb := []int{}
	mut i := 0
	mut j := 0
	for i < a.nalias && j < b.nalias {
		ar := a.alias_sorted_rec(i)
		br := b.alias_sorted_rec(j)
		c := cold_name_order(a, ar, b, br)
		if c == 0 {
			ka << ar
			kb << br
			i++
			j++
		} else if c < 0 {
			i++
		} else {
			j++
		}
	}
	return cold_rec_map_of(ka, kb)
}

// cold_join_dead_docs — a's doc records whose key b removes
fn cold_join_dead_docs(a &ColdRefs, b &ColdRefs) ColdRecMap {
	mut ka := []int{}
	mut kb := []int{}
	mut i := 0
	mut j := 0
	for i < a.ndocs && j < b.ndd {
		ar := a.doc_sorted_rec(i)
		dr := int(b.im.u64(b.ddi + 8 * j))
		c := cold_k16_order(a, ar + 1, b, dr)
		if c == 0 {
			ka << ar
			kb << 1
			i++
			j++
		} else if c < 0 {
			i++
		} else {
			j++
		}
	}
	return cold_rec_map_of(ka, kb)
}

fn cold_join_dead_aliases(a &ColdRefs, b &ColdRefs) ColdRecMap {
	mut ka := []int{}
	mut kb := []int{}
	mut i := 0
	mut j := 0
	for i < a.nalias && j < b.nda {
		ar := a.alias_sorted_rec(i)
		dr := int(b.im.u64(b.dai + 8 * j))
		c := cold_dead_name_order(a, ar, b, dr)
		if c == 0 {
			ka << ar
			kb << 1
			i++
			j++
		} else if c < 0 {
			i++
		} else {
			j++
		}
	}
	return cold_rec_map_of(ka, kb)
}

// ColdJoinOut — the records a merge has written: their offsets in write order,
// whether each is new at the merged level, and their filter hashes
struct ColdJoinOut {
mut:
	off []i64
	new []bool
	fh  []u64
	// P23X (CX_2037_CKLEAN): the records are counted, not listed — the order
	// index is read back from the record maps and the filter's bits are set
	// from the sorted index (cold_join_order_put, cold_join_filter_put)
	lean bool
	n    int
}

// cold_join_doc_put writes one doc record: the key field of `kc` at `krec`, the
// root and blob kind of `vc` at `vrec`
fn cold_join_doc_put(mut b []u8, mut o ColdJoinOut, mut sp ColdSpill, kc &ColdRefs, krec int, vc &ColdRefs, vrec int, over bool) !i64 {
	at := sp.pos(b)
	blob := vc.doc_blob_at(vrec)
	cxstore.bytes_put_u8(mut b, if blob && over {
		u8(`b`)
	} else if blob {
		u8(`B`)
	} else if over {
		u8(`d`)
	} else {
		u8(`D`)
	})
	cold_field_put(mut b, kc, krec + 1)
	ro := vrec + 1 + 2 + vc.k16_size(vrec + 1)
	mut t := [32]u8{}
	cxstore.bytes_put(mut b, vc.im.span(ro, 32, &t[0]))
	if o.lean {
		o.n++
	} else {
		o.off << at
		o.new << !over
		o.fh << cold_field_hash(kc, krec + 1)
	}
	sp.spill(mut b)!
	return at
}

// cold_join_alias_put writes one alias record: the name of `kc` at `krec`, the
// value field of `vc` at `vrec`
fn cold_join_alias_put(mut b []u8, mut o ColdJoinOut, mut sp ColdSpill, kc &ColdRefs, krec int, vc &ColdRefs, vrec int, over bool) !i64 {
	at := sp.pos(b)
	nl := kc.alias_nlen(krec)
	refs_put_u32(mut b, if over { int(u32(nl) | 0x80000000) } else { nl })
	mut t := [cold_stack_key]u8{}
	name := kc.im.span(krec + 4, nl, &t[0])
	cxstore.bytes_put(mut b, name)
	nh := hash.wyhash_c(name.data, u64(nl), cold_filter_seed)
	cold_field_put(mut b, vc, vrec + 4 + vc.alias_nlen(vrec))
	if o.lean {
		o.n++
	} else {
		o.off << at
		o.new << !over
		o.fh << nh
	}
	sp.spill(mut b)!
	return at
}

// cold_merge_join is cold_merge_records for two CXREFS05 levels, by bytes
fn cold_merge_join(s &ColdStack) ![]u8 {
	mut sp := ColdSpill{}
	return cold_merge_join_to(s, mut sp)
}

// cold_merge_join_to writes the merged image into `sp`: an open ColdSpill
// streams it to its file (answering no bytes, the image's name in sp.sum), a
// closed one leaves it in the answer (cx-platform-store#17)
fn cold_merge_join_to(s0 &ColdStack, mut sp ColdSpill) ![]u8 {
	// cached levels are read whole through mappings of their own
	// (cx-private#2037 M1)
	s := s0.scan_view()
	defer {
		s.scan_end(s0)
	}
	return cold_merge_join_views(s, mut sp)
}

fn cold_merge_join_views(s &ColdStack, mut sp ColdSpill) ![]u8 {
	k := s.levels.len - 1
	a := s.levels[k - 1]
	b := s.levels[k]
	mut img := []u8{cap: sp.buf_cap(cold_refs_head4 + a.im.body + b.im.body)}
	// P9X: a keyed image (CXREFS06) while CX_2037_KIDX is on
	kx := kidx_on()
	img << if kx { cold_refs_magic6.bytes() } else { cold_refs_magic5.bytes() }
	for _ in 0 .. 16 {
		cold_put_u64(mut img, 0)
	}
	img << cold_filter_tag.bytes()
	cold_put_u64(mut img, 0)
	cold_put_u64(mut img, 0)
	if kx {
		cold_put_u64(mut img, 0)
		cold_put_u64(mut img, 0)
	}
	// docs, in cold_merge_records' order: a's new (b's values where b
	// overrides), b's new, a's overrides, then b's overrides of lower levels
	dhit := cold_join_docs(a, b)
	bhit := dhit.vals_set()
	ddead := if b.ndd > 0 { cold_join_dead_docs(a, b) } else { cold_rec_map(0) }
	// P23X (CX_2037_CKLEAN): each record of a and of b is written once at most
	lean := cklean_on()
	mut dout := if lean {
		ColdJoinOut{
			lean: true
		}
	} else {
		nd := a.ndo + b.ndo + a.ndocs + b.ndocs
		ColdJoinOut{
			off: []i64{cap: nd}
			new: []bool{cap: nd}
			fh:  []u64{cap: nd}
		}
	}
	mut out_a := cold_rec_out(a.ndocs)
	mut out_b := cold_rec_out(b.ndocs)
	for j in 0 .. a.ndo {
		rec := a.doc_order_rec(j)
		if br := dhit.geti(rec) {
			if b.doc_new_at(br) {
				continue
			}
			out_a.set(rec, cold_join_doc_put(mut img, mut dout, mut sp, a, rec, b, br, false)!)
			continue
		}
		if ddead.has(rec) {
			continue
		}
		out_a.set(rec, cold_join_doc_put(mut img, mut dout, mut sp, a, rec, a, rec, false)!)
	}
	for j in 0 .. b.ndo {
		rec := b.doc_order_rec(j)
		out_b.set(rec, cold_join_doc_put(mut img, mut dout, mut sp, b, rec, b, rec, false)!)
	}
	for i in 0 .. a.ndocs {
		rec := a.doc_sorted_rec(i)
		if a.doc_new_at(rec) {
			continue
		}
		if br := dhit.geti(rec) {
			if !b.doc_new_at(br) {
				out_a.set(rec, cold_join_doc_put(mut img, mut dout, mut sp, a, rec, b, br, true)!)
			}
			continue
		}
		if ddead.has(rec) {
			continue
		}
		out_a.set(rec, cold_join_doc_put(mut img, mut dout, mut sp, a, rec, a, rec, true)!)
	}
	for i in 0 .. b.ndocs {
		rec := b.doc_sorted_rec(i)
		if b.doc_new_at(rec) || bhit.has(rec) {
			continue
		}
		out_b.set(rec, cold_join_doc_put(mut img, mut dout, mut sp, b, rec, b, rec, true)!)
	}
	// aliases, likewise
	ahit := cold_join_aliases(a, b)
	bahit := ahit.vals_set()
	adead := if b.nda > 0 { cold_join_dead_aliases(a, b) } else { cold_rec_map(0) }
	mut aout := if lean {
		ColdJoinOut{
			lean: true
		}
	} else {
		na := a.nao + b.nao + a.nalias + b.nalias
		ColdJoinOut{
			off: []i64{cap: na}
			new: []bool{cap: na}
			fh:  []u64{cap: na}
		}
	}
	mut aout_a := cold_rec_out(a.nalias)
	mut aout_b := cold_rec_out(b.nalias)
	for j in 0 .. a.nao {
		rec := a.alias_order_rec(j)
		if br := ahit.geti(rec) {
			if b.alias_new_at(br) {
				continue
			}
			aout_a.set(rec, cold_join_alias_put(mut img, mut aout, mut sp, a, rec, b, br, false)!)
			continue
		}
		if adead.has(rec) {
			continue
		}
		aout_a.set(rec, cold_join_alias_put(mut img, mut aout, mut sp, a, rec, a, rec, false)!)
	}
	for j in 0 .. b.nao {
		rec := b.alias_order_rec(j)
		aout_b.set(rec, cold_join_alias_put(mut img, mut aout, mut sp, b, rec, b, rec, false)!)
	}
	for i in 0 .. a.nalias {
		rec := a.alias_sorted_rec(i)
		if a.alias_new_at(rec) {
			continue
		}
		if br := ahit.geti(rec) {
			if !b.alias_new_at(br) {
				aout_a.set(rec, cold_join_alias_put(mut img, mut aout, mut sp, a, rec, b, br, true)!)
			}
			continue
		}
		if adead.has(rec) {
			continue
		}
		aout_a.set(rec, cold_join_alias_put(mut img, mut aout, mut sp, a, rec, a, rec, true)!)
	}
	for i in 0 .. b.nalias {
		rec := b.alias_sorted_rec(i)
		if b.alias_new_at(rec) || bahit.has(rec) {
			continue
		}
		aout_b.set(rec, cold_join_alias_put(mut img, mut aout, mut sp, b, rec, b, rec, true)!)
	}
	// the erased set and the removals of lower refs, as cold_merge_records
	// writes them
	erased := b.erased()!
	dead_docs, dead_alias := cold_merge_dead(s)
	er_at := sp.pos(img)
	for e in erased {
		cold_put_k16(mut img, e[0])
		refs_put_u32(mut img, e[1].len)
		cxstore.bytes_put_ptr(mut img, e[1].str, e[1].len)
		sp.spill(mut img)!
	}
	mut dd := dead_docs.clone()
	dd.sort()
	mut dd_off := []i64{cap: dd.len}
	for key in dd {
		dd_off << sp.pos(img)
		cold_put_k16(mut img, key)
		sp.spill(mut img)!
	}
	mut da := dead_alias.clone()
	da.sort()
	mut da_off := []i64{cap: da.len}
	for n in da {
		da_off << sp.pos(img)
		refs_put_u32(mut img, n.len)
		cxstore.bytes_put_ptr(mut img, n.str, n.len)
		sp.spill(mut img)!
	}
	out_a.seal()
	out_b.seal()
	aout_a.seal()
	aout_b.seal()
	// the sorted indexes: the two levels' indexes merge-joined
	ab := [a, b]
	mut dk := kidx_runs(true)
	di_at := sp.pos(img)
	mut i := 0
	mut j := 0
	for i < a.ndocs || j < b.ndocs {
		ar := if i < a.ndocs { a.doc_sorted_rec(i) } else { -1 }
		br := if j < b.ndocs { b.doc_sorted_rec(j) } else { -1 }
		c := if ar < 0 {
			1
		} else if br < 0 {
			-1
		} else {
			cold_k16_order(a, ar + 1, b, br + 1)
		}
		if c == 0 {
			o := out_a.get(ar) or { out_b.get(br) or { return error('refs merge: doc record lost') } }
			if kx {
				dk.add(ab, 0, ar, o, mut img, mut sp)!
			} else {
				cold_put_u64(mut img, o)
				sp.spill(mut img)!
			}
			i++
			j++
		} else if c < 0 {
			if o := out_a.get(ar) {
				if kx {
					dk.add(ab, 0, ar, o, mut img, mut sp)!
				} else {
					cold_put_u64(mut img, o)
					sp.spill(mut img)!
				}
			}
			i++
		} else {
			o := out_b.get(br) or { return error('refs merge: doc record lost') }
			if kx {
				dk.add(ab, 1, br, o, mut img, mut sp)!
			} else {
				cold_put_u64(mut img, o)
				sp.spill(mut img)!
			}
			j++
		}
	}
	if kx {
		dk.flush(ab, mut img, mut sp)!
	}
	do_at := sp.pos(img)
	mut ndo := 0
	if lean {
		ndo = cold_join_order_put(mut img, mut sp, a, b, out_a, out_b, false)!
	} else {
		for x, o in dout.off {
			if dout.new[x] {
				cold_put_u64(mut img, o)
				sp.spill(mut img)!
				ndo++
			}
		}
	}
	mut ak := kidx_runs(false)
	ai_at := sp.pos(img)
	i = 0
	j = 0
	for i < a.nalias || j < b.nalias {
		ar := if i < a.nalias { a.alias_sorted_rec(i) } else { -1 }
		br := if j < b.nalias { b.alias_sorted_rec(j) } else { -1 }
		c := if ar < 0 {
			1
		} else if br < 0 {
			-1
		} else {
			cold_name_order(a, ar, b, br)
		}
		if c == 0 {
			o := aout_a.get(ar) or { aout_b.get(br) or { return error('refs merge: alias record lost') } }
			if kx {
				ak.add(ab, 0, ar, o, mut img, mut sp)!
			} else {
				cold_put_u64(mut img, o)
				sp.spill(mut img)!
			}
			i++
			j++
		} else if c < 0 {
			if o := aout_a.get(ar) {
				if kx {
					ak.add(ab, 0, ar, o, mut img, mut sp)!
				} else {
					cold_put_u64(mut img, o)
					sp.spill(mut img)!
				}
			}
			i++
		} else {
			o := aout_b.get(br) or { return error('refs merge: alias record lost') }
			if kx {
				ak.add(ab, 1, br, o, mut img, mut sp)!
			} else {
				cold_put_u64(mut img, o)
				sp.spill(mut img)!
			}
			j++
		}
	}
	if kx {
		ak.flush(ab, mut img, mut sp)!
	}
	ao_at := sp.pos(img)
	mut nao := 0
	if lean {
		nao = cold_join_order_put(mut img, mut sp, a, b, aout_a, aout_b, true)!
	} else {
		for x, o in aout.off {
			if aout.new[x] {
				cold_put_u64(mut img, o)
				sp.spill(mut img)!
				nao++
			}
		}
	}
	ddi_at := sp.pos(img)
	for o in dd_off {
		cold_put_u64(mut img, o)
		sp.spill(mut img)!
	}
	dai_at := sp.pos(img)
	for o in da_off {
		cold_put_u64(mut img, o)
		sp.spill(mut img)!
	}
	df_at := sp.pos(img)
	if lean {
		cold_join_filter_put(mut img, a, b, out_a, out_b, false)
	} else {
		cold_filter_put(mut img, dout.fh)
	}
	sp.spill(mut img)!
	af_at := sp.pos(img)
	if lean {
		cold_join_filter_put(mut img, a, b, aout_a, aout_b, true)
	} else {
		cold_filter_put(mut img, aout.fh)
	}
	sp.spill(mut img)!
	sp.set_u64(mut img, cold_refs_head4 + 8, i64(df_at))
	sp.set_u64(mut img, cold_refs_head4 + 16, i64(af_at))
	if kx {
		sp.set_u64(mut img, cold_refs_head4 + 24, sp.pos(img))
		kidx_put_pres(mut img, dk.pres, dk.starts)
		sp.spill(mut img)!
		sp.set_u64(mut img, cold_refs_head4 + 32, sp.pos(img))
		kidx_put_pres(mut img, ak.pres, ak.starts)
		sp.spill(mut img)!
	}
	nd_all := if lean { out_a.n + out_b.n } else { dout.off.len }
	na_all := if lean { aout_a.n + aout_b.n } else { aout.off.len }
	for x, v in [i64(nd_all), i64(na_all), i64(erased.len), i64(di_at), i64(do_at),
		i64(ai_at), i64(ao_at), i64(er_at), i64(ndo), i64(nao), i64(dd.len), i64(da.len), i64(ddi_at),
		i64(dai_at), i64(b.live_d), i64(b.live_a)] {
		sp.set_u64(mut img, 8 + 8 * x, v)
	}
	sp.seal(mut img)!
	if sp.on {
		return []u8{} // streamed: the file holds it
	}
	return img
}

// cold_join_order_put (P23X, CX_2037_CKLEAN) writes a pair merge's insertion
// order index from its record maps: the records new at the merged level are
// a's new records written in a's order, then b's in b's order (the first two
// passes of cold_merge_join_views, the only ones that write a level's new
// records), so each one's offset is its map's value; answers their count
fn cold_join_order_put(mut img []u8, mut sp ColdSpill, a &ColdRefs, b &ColdRefs, out_a &ColdRecMap, out_b &ColdRecMap, alias bool) !int {
	mut n := 0
	na := if alias { a.nao } else { a.ndo }
	for j in 0 .. na {
		rec := if alias { a.alias_order_rec(j) } else { a.doc_order_rec(j) }
		if o := out_a.get(rec) {
			cold_put_u64(mut img, o)
			sp.spill(mut img)!
			n++
		}
	}
	nb := if alias { b.nao } else { b.ndo }
	for j in 0 .. nb {
		rec := if alias { b.alias_order_rec(j) } else { b.doc_order_rec(j) }
		if o := out_b.get(rec) {
			cold_put_u64(mut img, o)
			sp.spill(mut img)!
			n++
		}
	}
	return n
}

// cold_join_filter_put (P23X, CX_2037_CKLEAN) writes the filter of a pair
// merge's records as cold_filter_put writes it from their hashes, the hashes
// read from the records the maps name (a written record's key is its map's
// level's): a blocked filter's bits do not depend on the order they are set
fn cold_join_filter_put(mut img []u8, a &ColdRefs, b &ColdRefs, out_a &ColdRecMap, out_b &ColdRecMap, alias bool) {
	n := out_a.n + out_b.n
	nb := (u64(n * cold_filter_bits_per_key) + 511) / 512
	nw := int(nb * 8)
	mut words := []u64{len: nw}
	for x in 0 .. 2 {
		c := if x == 0 { a } else { b }
		m := if x == 0 { out_a } else { out_b }
		for rec in m.keys {
			h := if alias {
				nl := c.alias_nlen(rec)
				mut t := [cold_stack_key]u8{}
				name := c.im.span(rec + 4, nl, &t[0])
				hash.wyhash_c(name.data, u64(nl), cold_filter_seed)
			} else {
				cold_field_hash(c, rec + 1)
			}
			base := int(((h >> 32) * nb) >> 32) * 8
			g := h * cold_filter_mix
			for i in 0 .. cold_filter_probes {
				bit := (g >> (9 * u64(i))) & 511
				words[base + int(bit >> 6)] |= u64(1) << (bit & 63)
			}
		}
	}
	cold_put_u64(mut img, if nb == 0 { i64(0) } else { i64(cold_filter_blocked | (nb * 512)) })
	for w in words {
		cold_put_u64(mut img, i64(w))
	}
}
