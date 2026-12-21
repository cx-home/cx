module store

import code
import cx
import encoding.hex
import hash
import sync
import time

// store_col_cache.v — store.md §6.6a (cx-platform-store#93 slice 3; RULING COLCACHE-93 (a),
// operator 18:33 ET 12-01): the column cache, `col-cache=BYTES`.
//
// A planar query whose source is a column scan (store_colscan.v) reads every document the
// path visits and copies the named attributes into typed columns — every statement. A store
// opened with `col-cache=BYTES` keeps, for each path scanned so, the columns read so far: one
// shaped record list per path, its fields the UNION of the names statements have read, and
// the store's document set when it was read. A later scan of that path whose names are a
// subset is answered from it while the store holds the same documents in the same order (the
// doc-cache's rule, store_doc_set: the same cold stack, the same deleted cold keys, the same
// hot keys — content-addressed, so the same rows); a scan that needs a name not kept rescans
// with the union. Extra fields change no answer: a column source is read only as `$v.name`
// for the names the statement uses.
//
// A miss on a `//NAME` path first makes ONE visit of the documents (store_col_cache_visit)
// that keeps a full list — every scalar attribute a field — for the statement's `//NAME`
// sources and every root name a flat store shows, so later statements over any of them are
// hits; the per-path scan above is what a table the visit did not keep falls back to.
//
// Its cost, stated: memory only — at most BYTES of column buffers (ShapedRecordList
// buffer_bytes; a list larger than BYTES is not kept, and the least recently read paths are
// dropped to make room) plus the hot-document keys the validity check copies; nothing is
// written or built by a write. Off by default (cx-platform-store#94): a store opened without
// it keeps nothing.
//
// A put does not make the kept lists cold (cx-platform-store#109 slice P). The visit STANDS:
// its state (ColStand — the tables being built, the catalog summary, the place in the store's
// order it has read up to) is kept with what it built, and a put appends its document at the
// end of that order — so the next statement that reads a kept list or the summary first
// CONTINUES the visit over the documents put since (store_col_catch_up: ColVisit.doc for each,
// the same step a fresh visit takes for it), ~10 µs a document, and answers from lists that
// now hold their rows. A delete, a checkpoint or any other change of the order still makes
// the next statement visit every document (ms.order_epoch moved, or another cold stack).

@[heap]
struct ColCache {
mut:
	cap    i64
	srcs   map[string]ColCacheSrc
	tick   u64
	hits   int
	misses int
	// the visits made (store_col_cache_visit) and the documents they decoded
	visits  int
	decoded int
	// the documents a kept-list seek read by key (store_colseek.v, cx-platform-store#112)
	seek_decoded int
	// the `//NAME` paths the last visit tried, and the document set it read: a path it did
	// not keep is not visited for again while the store holds that set
	tried    []string
	tried_on DocSet
}

struct ColCacheSrc {
	set   DocSet
	names []string
	list  cx.Node
	bytes i64
	// full: built by a visit — every scalar attribute of every row is a field, so a name
	// that is not one is an attribute no row carries
	full bool
mut:
	used u64
}

fn (c &ColCache) held_bytes() i64 {
	mut n := i64(0)
	for _, s in c.srcs {
		n += s.bytes
	}
	return n
}

// store_col_cache_apply sets the cache for the store an open just answered (the open-opt and
// the daemon mount share it). `bytes`: a whole number of bytes (0 or '': none); anything else
// refuses the open by name (CXER0108).
fn store_col_cache_apply(handle cx.Node, bytes string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	t := bytes.trim_space()
	if t == '' {
		return none
	}
	if !t.bytes().all(it >= `0` && it <= `9`) || t.len > 15 {
		return code.mk_err('cx-err:CXER0108', 'E_ARG: col-cache: a whole number of bytes — got `${bytes}`')
	}
	c := t.i64()
	if c <= 0 {
		ms.col_cache = unsafe { nil }
		return none
	}
	if ms.col_cache == unsafe { nil } {
		ms.col_cache = &ColCache{
			cap: c
		}
	} else {
		mut cc := unsafe { ms.col_cache }
		cc.cap = c
	}
	return none
}

// store_col_warm_apply is `col-warm=true` (store.md §6.6a, cx-platform-store#108) for the
// store an open just answered (the open-opt and the daemon mount share it; it runs after
// `col-cache` is applied): the one visit of the documents is made now, before the mount is
// served, not by the first statement that needs it. With `col-cache=BYTES` it is
// store_col_cache_visit — the catalog summary and the full column lists of a flat store's root
// tables within BYTES; without it the summary's own visit (ColVisit.run, no tables). What it
// read and kept is MemStore.col_warm (store-serve prints it before listening). 'false' or '':
// nothing; any other value, or a store the visit cannot read (remote, columnar, placed),
// refuses the open by name (CXER0108). Its cost: the open waits for the visit, and what
// `col-cache` allows is held from the start.
fn store_col_warm_apply(handle cx.Node, val string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	t := val.trim_space()
	if t == '' || t == 'false' {
		return none
	}
	if t != 'true' {
		return code.mk_err('cx-err:CXER0108', 'E_ARG: col-warm: true or false — got `${val}`')
	}
	if store_remote_active(ms) || ms.backend == 'columnar' || ms.placed
		|| (store_columnar_pending(ms) && !ms.read_only) {
		return code.mk_err('cx-err:CXER0108', 'E_ARG: col-warm: a remote, columnar or placed store has no visit to make at the open (store.md §6.6a)')
	}
	start := i64(time.sys_mono_now())
	k0 := store_doc_set(ms)
	mut w := ColWarm{
		ran: true
	}
	if ms.col_cache != unsafe { nil } {
		cc := unsafe { ms.col_cache }
		d0 := cc.decoded
		store_col_cache_visit(ms, k0, '', []string{})
		store_lock_enter(mut ms)
		w.documents = cc.decoded - d0
		for _, src in cc.srcs {
			if src.full && k0.same_set(src.set) {
				w.tables++
			}
		}
		w.bytes = cc.held_bytes()
		store_lock_exit(mut ms)
	} else {
		mut v := ColVisit{
			tables: false
			cat:    &SqlCatalogSummary{
				set: k0
			}
		}
		read := v.run(ms, k0)
		w.documents = v.seen
		gc_collect()
		store_lock_enter(mut ms)
		store_renew_maps(mut ms)
		store_lock_exit(mut ms)
		store_lock_enter(mut ms)
		if read && v.read_stands(ms, k0) {
			ms.sql_cat = v.cat
			store_col_stand_keep(mut ms, v, k0)
		}
		store_lock_exit(mut ms)
	}
	w.ms = (i64(time.sys_mono_now()) - start) / 1_000_000
	ms.col_warm = w
	return none
}

fn store_col_cache_union(a []string, b []string) []string {
	mut out := a.clone()
	for n in b {
		if n !in out {
			out << n
		}
	}
	return out
}

// store_columns_cached is [$store:columns hv PATH names] through the store's column cache
// when it keeps one (store_colscan_rewrite's read). A cached list is answered as a NEW node
// over the same columns: a source value's identity is never shared between statements
// (cx-core-code#326). A miss on a `//NAME` path the store's documents were not visited for
// makes the one visit (store_col_cache_visit) that fills the cache for it, for `peers` (the
// statement's other `//NAME` sources) and for the root names a flat store shows; what the
// visit did not keep is scanned as before.
fn store_columns_cached(hv cx.Node, path_text string, names []string, peers []string) ?cx.Node {
	path := path_text.trim_space()
	ms := store_for_guard(hv) or { return store_columns_names_call(hv, path, names) }
	if ms.col_cache == unsafe { nil } {
		return store_columns_names_call(hv, path, names)
	}
	mut cc := unsafe { ms.col_cache }
	mut m := unsafe { ms }
	// the documents put since the kept lists were read join them first (cx-platform-store#109)
	store_col_catch_up(ms, false)
	k0 := store_doc_set(ms)
	mut want := names.clone()
	store_lock_enter(mut m)
	cc.tick++
	if v := cc.hit(path, names, k0) {
		store_lock_exit(mut m)
		return v
	}
	if e := cc.srcs[path] {
		if k0.same_set(e.set) && !e.full {
			want = store_col_cache_union(e.names, names)
		}
	}
	visit := store_col_cache_desc_name(path) != ''
		&& !(path in cc.tried && k0.same_set(cc.tried_on))
	store_lock_exit(mut m)
	if visit && store_col_cache_visit(ms, k0, path, peers) {
		store_lock_enter(mut m)
		if v := cc.hit(path, names, k0) {
			// the visit was this read's miss
			cc.hits--
			cc.misses++
			store_lock_exit(mut m)
			return v
		}
		store_lock_exit(mut m)
	}
	v := store_columns_names_call(hv, path, want)?
	if code.is_err_value(v) {
		return v
	}
	l := v.shaped_record_list() or { return v }
	bytes := l.buffer_bytes()
	k1 := store_doc_set(ms)
	store_lock_enter(mut m)
	cc.misses++
	if k1.same_set(k0) && bytes <= cc.cap {
		cc.keep(path, ColCacheSrc{
			set:   k1
			names: want
			list:  v
			bytes: bytes
		})
	}
	store_lock_exit(mut m)
	return store_col_cache_fresh(v)
}

// hit answers `path`'s kept list when it stands for the document set `k` and holds every
// name (or was built by a visit, which kept every attribute); under the store lock
fn (mut cc ColCache) hit(path string, names []string, k DocSet) ?cx.Node {
	e := cc.srcs[path] or { return none }
	if !k.same_set(e.set) || !(e.full || names.all(it in e.names)) {
		return none
	}
	if e.full && '_' in names {
		// a visit's list holds the mark `_`, not an attribute of that name
		return none
	}
	cc.hits++
	cc.srcs[path] = ColCacheSrc{
		...e
		used: cc.tick
	}
	return store_col_cache_fresh(e.list)
}

// keep puts `src` for `path`, the least recently read paths dropped first to make room
// (src.bytes <= cap); under the store lock
fn (mut cc ColCache) keep(path string, src ColCacheSrc) {
	cc.srcs.delete(path)
	for cc.held_bytes() + src.bytes > cc.cap && cc.srcs.len > 0 {
		mut oldest := ''
		mut ot := u64(0)
		for p, s in cc.srcs {
			if oldest == '' || s.used < ot {
				oldest = p
				ot = s.used
			}
		}
		cc.srcs.delete(oldest)
	}
	cc.srcs[path] = ColCacheSrc{
		...src
		used: cc.tick
	}
}

// store_columns_names_call is a planar query's column scan: the named attributes of PATH's elements
fn store_columns_names_call(hv cx.Node, path string, names []string) ?cx.Node {
	ms, errn, ok := store_get_open(hv)
	if !ok {
		return errn
	}
	return store_columns_scan(hv, ms, path.trim_space(), names, true)
}

// store_col_cache_fresh: a new list node over the same chunks (no column is copied)
fn store_col_cache_fresh(v cx.Node) cx.Node {
	l := v.shaped_record_list() or { return v }
	return cx.mk_shaped_record_list(code.seq_marker_name, &cx.ShapedRecordList{
		chunks: l.chunks
		starts: l.starts
		flags:  l.flags
	})
}

fn (a DocSet) same_set(b DocSet) bool {
	return voidptr(a.cold) == voidptr(b.cold) && a.gen == b.gen && a.dead == b.dead
		&& a.hot == b.hot
}

// ── the visit: one read of the documents fills the cache ────────────────────────────────────

// at most this many tables a visit builds (the statement's `//NAME` sources first, then the
// root names a flat store shows)
const col_visit_tables_max = 64

// at most this many keys that are not addresses a visit remembers (ColVisit.named)
const col_visit_named_max = 4096
// the visit renews the store's mappings every this many documents (~6 MB of pack pages at
// cx-platform-reference#22's ~350 bytes a document): the pages it faulted in leave the
// resident set during the visit, not only at its end
const col_visit_renew_docs = 16384

// ColFill is one table a visit builds: the rows of `//name` in the store's order, every
// scalar attribute of each a field, plus the one-bit field `_` (store_columns_scan's mark),
// so every record has a field and a source read for its rows alone counts them
@[heap]
struct ColFill {
	name string
mut:
	ok     bool = true
	ix     map[string]int // a field's place in each record (`_` is 0)
	keys   []string
	b      &cx.RecordListBuilder = unsafe { nil }
	open   int // rows in the open builder
	chunks []&cx.Chunk
	starts []int
	flags  u16
	bytes  i64 // the sealed chunks' buffers
	// ids: each row's document, col_key_id of its key (sealed rows, then the tail's) — a
	// delete finds its rows by it (cx-platform-store#109 slice D); 8 bytes a row, in held()
	ids []u64
	// ords: each row's document's place in the store's order (ColVisit.seen when it was read;
	// never renumbered) — a delete of a column's first carrier refills the summary from them
	// (slice D2); dups: an element repeated an attribute name (its record keeps the first: the
	// summary's values cannot be refilled from it)
	ords ColOrds
	dups bool
	// mixed: the places (ords) of documents with a row whose attributes were not in the order of
	// `keys` — its record (kept in `keys` order) does not show its element's attribute order, so
	// a summary tie on that document reads the document (ColStand.settle); a row in order shows
	// it (https://github.com/cx-home/cx-platform-store/issues/127)
	mixed map[u32]bool
	// kd: each row's document key as its 32-byte sha2-256 digest, 32 bytes a row beside ids —
	// what the kept-list seek reads a document by (cx-platform-store#112 slice K, store.md
	// §6.6a; col_key_of); keyless: a row's key is not a `sha2-256:` address (the table is not
	// sought)
	kd      []u8
	keyless bool
	// kd_wait: the visit's rows carry no digest yet — kd is empty until the first seek (or a
	// delete's refill) fills it from the store's records (fill_kd; cx-platform-store#171: the
	// digests were 32 MB of the #93 serving process's heap, and none of its statements reads them)
	kd_wait bool
	// standing (cx-platform-store#109): the visit ended and the table is kept — a row added
	// now (a put's, store_col_catch_up) goes to the tail, a short run of records after the
	// sealed chunks that is sealed anew for the next read (tail_seal) and joins the sealed
	// chunks at col_tail_rows_max rows: a read after each put never leaves one-row chunks
	standing    bool
	tail        []cx.Node
	tail_dirty  bool
	tail_chunks []&cx.Chunk
	tail_ends   []int // each tail chunk's end, counted from the tail's first row
	tail_flags  u16
	tail_bytes  i64
	// keyed: the length of `keys` when every sealed chunk was last put on the table's key vector
	// (key_sealed); a chunk sealed since, or a key added since, makes it stale
	keyed int
}

// at most this many rows a standing table's tail holds before it joins the sealed chunks
// (the tail is sealed anew after a put: ~2 µs a row)
const col_tail_rows_max = 16384

fn col_fill_new(name string) &ColFill {
	return &ColFill{
		name:   name
		ix:     {
			'_': 0
		}
		keys:    ['_']
		b:       cx.new_record_list_builder()
		starts:  [0]
		kd_wait: true
	}
}

// add_row appends an element's record: its attributes in the table's field order (a name the
// table has not had appended to it, so every record fits the open chunk's key vector), the
// first of a repeated name as `$e@name` reads it. An element carrying an attribute `_` drops
// the table (the mark's name; that table is scanned as before).
fn (mut t ColFill) add_row(el &cx.Element, id u64, ord u32, kd []u8) {
	mut pos := []int{cap: el.attrs.len + 1}
	mut es := []cx.MapEntry{cap: el.attrs.len + 1}
	pos << 0
	es << cx.mk_entry('_', cx.mk_bool(true))
	for a in el.attrs {
		if a.name == '_' {
			t.drop()
			return
		}
		mut j := t.ix[a.name] or { -1 }
		if j < 0 {
			j = t.keys.len
			t.ix[a.name] = j
			t.keys << a.name
		} else if j in pos {
			t.dups = true
			continue
		}
		mut at := pos.len
		for at > 0 && pos[at - 1] > j {
			at--
		}
		if at != pos.len {
			t.mixed[ord] = true
		}
		pos.insert(at, j)
		es.insert(at, cx.mk_entry(a.name, cx.mk_scalar_node(store_attr_scalar(a))))
	}
	t.ids << id
	t.ords.push(ord)
	if !t.kd_wait {
		if kd.len == 32 {
			t.kd << kd
		} else {
			t.keyless = true
			t.kd << []u8{len: 32}
		}
	}
	if t.standing {
		t.tail << cx.mk_map(es)
		t.tail_dirty = true
		if t.tail.len >= col_tail_rows_max {
			t.tail_join()
		}
		return
	}
	t.b.push_item(cx.mk_map(es))
	t.open++
	if t.open >= cx.chunk_rows_max {
		t.seal()
	}
}

// tail_seal seals the tail's records as chunks of their own (a new builder: a list answered
// before keeps the chunks it was answered with)
fn (mut t ColFill) tail_seal() {
	if !t.tail_dirty {
		return
	}
	if t.key_sealed() {
		if chunks, ends, flags, bytes := t.tail_keyed() {
			t.tail_chunks = chunks
			t.tail_ends = ends
			t.tail_flags = flags
			t.tail_bytes = bytes
			t.tail_dirty = false
			return
		}
	}
	mut b := cx.new_record_list_builder()
	for r in t.tail {
		b.push_item(r)
	}
	l := b.finish()
	t.tail_chunks = l.chunks
	t.tail_ends = l.starts[1..].clone()
	t.tail_flags = l.flags
	t.tail_bytes = l.buffer_bytes()
	t.tail_dirty = false
}

// tail_keyed: the tail's records as chunks on the table's key vector `keys` (the sealed chunks'
// after key_sealed) — a record without one of its keys reads it absent — when every record is a
// map whose keys that vector holds; none otherwise (tail_seal's builder then keys them by their
// own). The column engine reads a list whose chunks share ONE key vector (fj_keys): a tail chunk
// keyed by its own rows alone — [_ id] for a put lacking a column — made every fused pass decline
// the whole table after it, and the statement walked a million rows
// (https://github.com/cx-home/cx-core-code/issues/334); a put carrying a new attribute is keyed
// on the grown vector, the sealed chunks with it (https://github.com/cx-home/cx-platform-store/issues/141).
fn (t &ColFill) tail_keyed() ?([]&cx.Chunk, []int, u16, i64) {
	if t.tail.len == 0 {
		return none
	}
	sh := cx.mk_struct_shape(t.keys.map(cx.mk_entry(it, cx.mk_null()))) or { return none }
	ks := sh.keys
	mut at := map[string]int{}
	for j, nm in t.keys {
		at[nm] = j
	}
	mut b := cx.new_chunk_builder(sh)
	mut chunks := []&cx.Chunk{}
	mut ends := []int{}
	mut flags := u16(0)
	mut vals := []cx.Node{len: ks.len}
	mut pres := []bool{len: ks.len}
	for i, r in t.tail {
		if !r.is_map_node() {
			return none
		}
		for j in 0 .. ks.len {
			vals[j] = cx.mk_null()
			pres[j] = false
		}
		for e in r.map_node().entries() {
			if e.key_type != .string_type {
				return none
			}
			j := at[e.key_value.string_value()] or { return none }
			vals[j] = e.value
			pres[j] = true
		}
		if b.is_full() {
			chunks << b.seal()
			ends << i
		}
		if !b.push_present(vals, pres) {
			return none
		}
		flags |= r.flags & cx.node_flag_propagated
	}
	chunks << b.seal_end()
	ends << t.tail.len
	mut bytes := i64(0)
	for ch in chunks {
		bytes += ch.buffer_bytes()
	}
	return chunks, ends, flags, bytes
}

// tail_join: the tail's chunks join the sealed ones and the tail starts empty
fn (mut t ColFill) tail_join() {
	if t.tail.len == 0 {
		return
	}
	t.tail_seal()
	base := t.starts[t.starts.len - 1]
	// new arrays: a list answered before reads the ones it was answered with
	mut chunks := t.chunks.clone()
	mut starts := t.starts.clone()
	for k, ch in t.tail_chunks {
		chunks << ch
		starts << base + t.tail_ends[k]
	}
	t.chunks = chunks
	t.starts = starts
	t.flags |= t.tail_flags
	t.bytes += t.tail_bytes
	t.tail = []cx.Node{}
	t.tail_chunks = []&cx.Chunk{}
	t.tail_ends = []int{}
	t.tail_flags = 0
	t.tail_bytes = 0
	t.tail_dirty = false
	t.keyed = 0
}

// held: the bytes of the table's buffers, the tail's included — the key digests' 32 bytes a row
// counted whether or not a seek has filled them yet (kd_wait): the bound holds the table once
// they are
fn (mut t ColFill) held() i64 {
	t.tail_seal()
	return t.bytes + t.tail_bytes + i64(t.ids.len) * (12 + 32)
}

// ord_at: row `i`'s document's place in the store's order (ColFill.ords)
fn (t &ColFill) ord_at(i int) u32 {
	return t.ords.at(i)
}

// ords_len: the rows the table keeps a place for
fn (t &ColFill) ords_len() int {
	return t.ords.len()
}

// ords_bytes: the bytes the rows' places hold (cx-platform-store#171 C1)
fn (t &ColFill) ords_bytes() i64 {
	return t.ords.bytes()
}

// col_key_id: a document key's 64-bit id (ColFill.ids, SqlCatalogSummary.firsts)
fn col_key_id(key string) u64 {
	return hash.wyhash_c(key.str, u64(key.len), 0x109d)
}

// col_key_digest: a document key `sha2-256:<64 lowercase hex>` as its 32-byte digest (ColFill.kd;
// cx-platform-store#112 slice K); empty for any other key
fn col_key_digest(key string) []u8 {
	pre := cx.cx_default_hash_algo + ':'
	if key.len != pre.len + 64 || !key.starts_with(pre) {
		return []u8{}
	}
	for c in key[pre.len..] {
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return []u8{}
		}
	}
	return hex.decode(key[pre.len..]) or { []u8{} }
}

struct ColKdRow {
	id u64
	r  int
}

// col_kd_put: the digest `d` of the key whose id is `id` into the rows of that id (fill_kd)
fn col_kd_put(by []ColKdRow, mut kd []u8, mut got []bool, id u64, d []u8) {
	mut lo := 0
	mut hi := by.len
	for lo < hi {
		mid := (lo + hi) / 2
		if by[mid].id < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for j := lo; j < by.len && by[j].id == id; j++ {
		r := by[j].r
		if !got[r] {
			got[r] = true
			for b in 0 .. 32 {
				kd[r * 32 + b] = d[b]
			}
		}
	}
}

// fill_kd fills a waiting table's digests (kd_wait): each row's, by its id, from the key digests
// the set `k0`'s cold records store (doc_kd_at, CXREFS05) and from its hot keys — no document
// is read, and the walk does not fill the cold block cache. A row whose key is not an address
// (no record or hot key of its id is one) keeps zeros and marks the table keyless, as add_row
// did. Run once, under the store's lock, by the first reader of the digests.
fn (mut t ColFill) fill_kd(k0 DocSet) {
	if !t.kd_wait {
		return
	}
	t.kd_wait = false
	n := t.ids.len
	// the rows by id, sorted, so a record finds its rows by a binary search
	mut by := []ColKdRow{len: n}
	for r in 0 .. n {
		by[r] = ColKdRow{
			id: t.ids[r]
			r:  r
		}
	}
	by.sort(a.id < b.id)
	mut kd := []u8{len: n * 32}
	mut got := []bool{len: n}
	pre := cx.cx_default_hash_algo + ':'
	mut buf := []u8{len: pre.len + 64}
	for i in 0 .. pre.len {
		buf[i] = pre[i]
	}
	hexd := '0123456789abcdef'
	if n > 0 && k0.cold != unsafe { nil } {
		cold_nofill_enter()
		defer {
			cold_nofill_exit()
		}
		st := unsafe { k0.cold }
		for l in st.levels {
			for jx in 0 .. l.ndo {
				d := l.doc_kd_at(l.doc_order_rec(jx))
				if d.len != 32 {
					continue
				}
				for b in 0 .. 32 {
					buf[pre.len + 2 * b] = hexd[d[b] >> 4]
					buf[pre.len + 2 * b + 1] = hexd[d[b] & 15]
				}
				col_kd_put(by, mut kd, mut got, hash.wyhash_c(&u8(buf.data), u64(buf.len), 0x109d), d)
			}
		}
	}
	for key in k0.hot {
		d := col_key_digest(key)
		if d.len == 32 {
			col_kd_put(by, mut kd, mut got, col_key_id(key), d)
		}
	}
	for r in 0 .. n {
		if !got[r] {
			t.keyless = true
		}
	}
	t.kd = kd
}

// col_key_of: row `r`'s document key, from its digest
fn (t &ColFill) col_key_of(r int) string {
	return cx.cx_tag_address(cx.cx_default_hash_algo, hex.encode(t.kd[r * 32..r * 32 + 32]))
}

// remove_rows takes the `want` rows of the document `id` out of a standing table: a tail row
// leaves the tail; a sealed chunk that holds one is sealed anew without it (new arrays: a list
// answered before reads the ones it was answered with). False when the table does not hold
// exactly `want` rows of it (the caller drops the table).
fn (mut t ColFill) remove_rows(id u64, want int) bool {
	mut pos := []int{}
	for i, x in t.ids {
		if x == id {
			pos << i
		}
	}
	if pos.len != want || t.open != 0 {
		return false
	}
	sealed := t.starts[t.starts.len - 1]
	mut cut := map[int][]int{} // chunk -> its rows to drop
	for p in pos {
		if p >= sealed {
			continue
		}
		mut lo := 0
		mut hi := t.chunks.len - 1
		for lo < hi {
			mid := (lo + hi + 1) / 2
			if t.starts[mid] <= p {
				lo = mid
			} else {
				hi = mid - 1
			}
		}
		mut rs := cut[lo] or { []int{} }
		rs << p - t.starts[lo]
		cut[lo] = rs
	}
	for j := pos.len - 1; j >= 0; j-- {
		p := pos[j]
		if p >= sealed {
			t.tail.delete(p - sealed)
			t.tail_dirty = true
		}
		t.ids.delete(p)
		t.ords.delete(p)
		if !t.kd_wait {
			t.kd.delete_many(p * 32, 32)
		}
	}
	if cut.len == 0 {
		return true
	}
	mut chunks := []&cx.Chunk{cap: t.chunks.len + 1}
	for k, ch in t.chunks {
		rs := cut[k] or {
			chunks << ch
			continue
		}
		if nc := col_chunk_without(ch, rs) {
			t.bytes += nc.buffer_bytes() - ch.buffer_bytes()
			if nc.rows > 0 {
				chunks << nc
			}
			continue
		}
		mut b := cx.new_record_list_builder()
		for r in 0 .. ch.rows {
			if r !in rs {
				b.push_item(ch.record(r))
			}
		}
		l := b.finish()
		t.bytes += l.buffer_bytes() - ch.buffer_bytes()
		t.flags |= l.flags
		t.keyed = 0
		for nc in l.chunks {
			if nc.rows > 0 {
				chunks << nc
			}
		}
	}
	mut starts := []int{cap: chunks.len + 1}
	starts << 0
	for ch in chunks {
		starts << starts[starts.len - 1] + ch.rows
	}
	t.chunks = chunks
	t.starts = starts
	return true
}

// col_chunk_without: a records chunk without its rows `rs`, rebuilt on the chunk's own shape — a row
// lacking a key reads it absent — so the chunk keeps its key vector whatever row is left first; none
// when the chunk is not records on a shape (remove_rows then rebuilds through a builder). A builder
// keys a chunk by its first record: a first row left lacking a key that is not the last one made
// the next full row a fresh key before a known one, the chunk split onto a second key vector and
// every fused pass declined the table (https://github.com/cx-home/cx-core-code/issues/334 S2b).
fn col_chunk_without(ch &cx.Chunk, rs []int) ?&cx.Chunk {
	if !ch.is_records() {
		return none
	}
	sh := ch.shape()
	if isnil(sh) {
		return none
	}
	n := ch.keys().len
	mut b := cx.new_chunk_builder(sh)
	mut vals := []cx.Node{len: n}
	mut pres := []bool{len: n}
	for r in 0 .. ch.rows {
		if r in rs {
			continue
		}
		for j in 0 .. n {
			if v := ch.cell(r, j) {
				vals[j] = v
				pres[j] = true
			} else {
				vals[j] = cx.mk_null()
				pres[j] = false
			}
		}
		if !b.push_present(vals, pres) {
			return none
		}
	}
	return b.seal_end()
}

// seal ends the open builder's rows: its chunks sealed at their length and width
fn (mut t ColFill) seal() {
	if t.open == 0 {
		return
	}
	l := t.b.finish()
	base := t.starts[t.starts.len - 1]
	for k, ch in l.chunks {
		t.chunks << ch
		t.starts << base + l.starts[k + 1]
	}
	t.flags |= l.flags
	t.bytes += l.buffer_bytes()
	t.open = 0
	t.keyed = 0
}

// key_sealed puts every sealed chunk on the table's key vector `keys` — a key a chunk lacks reads
// absent in each of its rows (col_chunk_keyed: the chunk's own columns shared, an absent column
// beside them; no row is copied). A builder keys a chunk by its FIRST record: the visit's builder
// starts a fresh chunk every cx.chunk_rows_max rows, and one whose first row lacked a mid-vector
// column was keyed without it and split at the next full row (road 3); a row or a put carrying an
// attribute the table had not had left the chunks sealed before it narrower (road 4). The column
// engine reads a list whose chunks share ONE key vector (fj_keys): every fused pass declined the
// whole table and each statement walked it (https://github.com/cx-home/cx-platform-store/issues/141).
// False (nothing changed) when a chunk cannot be keyed so.
fn (mut t ColFill) key_sealed() bool {
	if t.keyed == t.keys.len {
		return true
	}
	mut absent := map[int]&cx.Column{}
	mut chunks := []&cx.Chunk{cap: t.chunks.len}
	mut bytes := t.bytes
	mut moved := false
	for ch in t.chunks {
		nc := col_chunk_keyed(ch, t.keys, mut absent) or { return false }
		if voidptr(nc) != voidptr(ch) {
			moved = true
			bytes += nc.buffer_bytes() - ch.buffer_bytes()
		}
		chunks << nc
	}
	if moved {
		// a new array: a list answered before reads the one it was answered with
		t.chunks = chunks
		t.bytes = bytes
	}
	t.keyed = t.keys.len
	return true
}

// col_chunk_keyed: the records chunk `ch` on the key vector `keys` — the chunk itself when it is
// keyed so already, else a chunk over the same columns in `keys`' order with an absent column for
// each key it lacks (one per row count, shared through `absent`: a sealed column is immutable).
// None when the chunk is not records or holds a key `keys` lacks.
fn col_chunk_keyed(ch &cx.Chunk, keys []string, mut absent map[int]&cx.Column) ?&cx.Chunk {
	if !ch.is_records() {
		return none
	}
	ks := ch.keys()
	mut at := map[string]int{}
	mut same := ks.len == keys.len
	for j, e in ks {
		if e.key_type != .string_type {
			return none
		}
		nm := e.key_value.string_value()
		at[nm] = j
		if same && nm != keys[j] {
			same = false
		}
	}
	if same {
		return ch
	}
	if at.len != ks.len {
		return none
	}
	mut cols := []&cx.Column{cap: keys.len}
	mut found := 0
	for k in keys {
		j := at[k] or { -1 }
		if j >= 0 {
			cols << ch.col(j)
			found++
			continue
		}
		mut c := absent[ch.rows] or { &cx.Column(unsafe { nil }) }
		if isnil(c) {
			c = col_absent(ch.rows) or { return none }
			absent[ch.rows] = c
		}
		cols << c
	}
	if found != ks.len {
		return none
	}
	return cx.chunk_over(keys, cols, ch.rows)
}

// col_absent: a sealed column of `rows` rows, none of them present
fn col_absent(rows int) ?&cx.Column {
	sh := cx.mk_struct_shape([cx.mk_entry('_', cx.mk_null())]) or { return none }
	mut b := cx.new_chunk_builder(sh)
	vals := [cx.mk_null()]
	pres := [false]
	for _ in 0 .. rows {
		if !b.push_present(vals, pres) {
			return none
		}
	}
	ch := b.seal_end()
	return ch.col(0)
}

fn (mut t ColFill) drop() {
	t.ok = false
	t.chunks = []&cx.Chunk{}
	t.starts = [0]
	t.bytes = 0
	t.b = cx.new_record_list_builder()
	t.open = 0
	t.tail = []cx.Node{}
	t.tail_chunks = []&cx.Chunk{}
	t.tail_ends = []int{}
	t.tail_flags = 0
	t.tail_bytes = 0
	t.tail_dirty = false
	t.ids = []u64{}
	t.ords = ColOrds{}
	t.kd = []u8{}
	t.keyless = false
	t.keyed = 0
}

// first_values: the first 64 values of the column `a` in the table's rows (as the summary
// shows them) and their rows' documents' places; each such document joins `firsts`
fn (mut t ColFill) first_values(a string, mut firsts map[u64]u32) ([]string, []u32) {
	mut vs := []string{}
	mut fs := []u32{}
	sealed := t.starts[t.starts.len - 1]
	for row in 0 .. t.ids.len {
		rec := if row < sealed {
			mut lo := 0
			mut hi := t.chunks.len - 1
			for lo < hi {
				mid := (lo + hi + 1) / 2
				if t.starts[mid] <= row {
					lo = mid
				} else {
					hi = mid - 1
				}
			}
			t.chunks[lo].record(row - t.starts[lo])
		} else {
			t.tail[row - sealed]
		}
		if !rec.is_map_node() {
			continue
		}
		for e in rec.map_node().entries() {
			if e.key_image_is(a) {
				vs << cx.scalar_value_str_public(e.value.scalar_value())
				fs << t.ords.at(row)
				firsts[t.ids[row]] = t.ords.at(row)
				break
			}
		}
		if vs.len >= 64 {
			break
		}
	}
	return vs, fs
}

// rec_at: row `row`'s record (a sealed chunk's, or the tail's)
fn (t &ColFill) rec_at(row int) cx.Node {
	sealed := t.starts[t.starts.len - 1]
	if row >= sealed {
		return t.tail[row - sealed]
	}
	mut lo := 0
	mut hi := t.chunks.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if t.starts[mid] <= row {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return t.chunks[lo].record(row - t.starts[lo])
}

// cols_firsts: where each column of the table first appears in the document at the place
// `ord`, from the kept rows of that document (in the walk's order, each record's fields in its
// element's attribute order) — keyed `name` + NUL + `attribute`, as col_doc_firsts; none when a
// row of it was not in `keys` order (mixed) or the list holds no row of it
fn (t &ColFill) cols_firsts(ord u32) ?map[string]int {
	if ord in t.mixed || t.ords.len() != t.ids.len {
		return none
	}
	mut pos := map[string]int{}
	mut any := false
	for r in t.ords.rows_of(ord) {
		any = true
		rec := t.rec_at(r)
		if !rec.is_map_node() {
			continue
		}
		for e in rec.map_node().entries() {
			k := t.name + '\x00' + e.key_str()
			if e.key_str() != '_' && k !in pos {
				pos[k] = pos.len
			}
		}
	}
	if !any {
		return none
	}
	return pos
}

// first_element: the place of the first row that has an attribute (the summary's first
// element of the table)
fn (mut t ColFill) first_element() ?u32 {
	sealed := t.starts[t.starts.len - 1]
	for k, ch in t.chunks {
		for r in 0 .. ch.rows {
			rec := ch.record(r)
			if rec.is_map_node() && rec.map_node().entries().len > 1 {
				return t.ords.at(t.starts[k] + r)
			}
		}
	}
	for i, rec in t.tail {
		if rec.is_map_node() && rec.map_node().entries().len > 1 {
			return t.ords.at(sealed + i)
		}
	}
	return none
}

// list: the table's rows — the sealed chunks, then the tail's (sealed for this read when a
// row joined it since the last)
fn (mut t ColFill) list() cx.Node {
	if t.tail.len == 0 {
		return cx.mk_shaped_record_list(code.seq_marker_name, &cx.ShapedRecordList{
			chunks: t.chunks
			starts: t.starts
			flags:  t.flags
		})
	}
	t.tail_seal()
	base := t.starts[t.starts.len - 1]
	mut chunks := t.chunks.clone()
	mut starts := t.starts.clone()
	for k, ch in t.tail_chunks {
		chunks << ch
		starts << base + t.tail_ends[k]
	}
	return cx.mk_shaped_record_list(code.seq_marker_name, &cx.ShapedRecordList{
		chunks: chunks
		starts: starts
		flags:  t.flags | t.tail_flags
	})
}

struct ColVisit {
mut:
	fills []&ColFill
	by    map[string]bool
	flat  bool = true
	seen  int
	// named: the keys read that are not `sha2-256:` addresses (a named ref), by col_key_id — a
	// kept list holds no digest for their rows (ColFill.kd), and a refill reads one document
	// by its key (ColStand.settle); at most col_visit_named_max are kept
	named map[u64]string
	cap   i64
	// tables: the visit builds column lists (false: the catalog summary's own visit)
	tables bool = true
	// the catalog summary the same visit feeds (cx-platform-store#101), or nil
	cat &SqlCatalogSummary = unsafe { nil }
	// begun: run_held found the store on the documents the visit was started for, at the
	// order epoch `epoch` (cx-platform-store#109: while the epoch stands, the store's
	// documents are those plus the puts made since — a put does not end the visit)
	begun bool
	epoch u64
	// standing: the visit is kept and continued (store_col_stand_keep) — a table a put's new
	// root name starts now is standing from its first row: its rows go to the tail, which
	// list() reads (an open builder's rows are read by nothing until seal)
	standing bool
	// names: every element name, at any depth, of the documents read; blind: a document held an
	// item that may hold elements no walk sees (names is not every name any more). A name not in
	// names before a document is new to the store's order — no earlier document holds an element
	// of it — so it may start a table at that document (https://github.com/cx-home/cx-platform-store/issues/127 F2c / F2d)
	names map[string]bool
	blind bool
}

fn (mut v ColVisit) add(name string) {
	if v.tables && name != '' && name !in v.by && v.fills.len < col_visit_tables_max {
		v.by[name] = true
		mut t := col_fill_new(name)
		t.standing = v.standing
		v.fills << t
	}
}

// bound keeps the tables' sealed bytes within the cap: the last-listed table goes first (the
// root names a flat store shows go before the statement's own sources)
fn (mut v ColVisit) bound() {
	for {
		mut held := i64(0)
		mut last := -1
		for i, t in v.fills {
			if t.ok {
				mut tm := v.fills[i]
				held += tm.held()
				last = i
			}
		}
		if held <= v.cap || last < 0 {
			return
		}
		mut t := v.fills[last]
		t.drop()
	}
}

// col_holds_element: whether a value holds an element at some depth (one a `//NAME` path's
// evaluator may answer rows in). A shaped record list's rows are records, not elements; a plain
// list's marker element is walked; a map's values, a sequence's and an array's items are walked;
// a scalar or text holds none; any other kind counts as holding one
// (https://github.com/cx-home/cx-platform-store/issues/127 F2b)
fn col_holds_element(n cx.Node) bool {
	if n.is_scalar_node() || n.is_text_node() {
		return false
	}
	if n.is_element() {
		if _ := n.shaped_record_list() {
			return false
		}
		e := n.element()
		if e.name != code.seq_marker_name {
			return true
		}
		return e.items.any(col_holds_element(it))
	}
	if n.is_map_node() {
		return n.map_node().entries().any(col_holds_element(it.value))
	}
	if n.is_sequence_node() {
		return n.sequence_node().items.any(col_holds_element(it))
	}
	if n.is_array_node() {
		return n.array_node().items.any(col_holds_element(it))
	}
	return true
}

// col_doc_names: the element names of `n` at any depth that are not in `seen`, into `fresh`;
// false when an item is neither an element, a text nor a scalar (it may hold elements no walk
// here sees — store_desc_name_walk's own rule)
fn col_doc_names(n cx.Node, seen map[string]bool, mut fresh map[string]bool) bool {
	e := n.element()
	if e.name !in seen {
		fresh[e.name] = true
	}
	for it in e.items {
		if it.is_element() {
			if !col_doc_names(it, seen, mut fresh) {
				return false
			}
		} else if !it.is_text_node() && !it.is_scalar_node() {
			return false
		}
	}
	return true
}

// doc adds one document's rows to every table (false: it cannot be read, or is not an
// element — the visit keeps nothing). A root name no earlier document holds at any depth (not
// in names) is a new table: no document before it holds an element of that name — whatever
// `flat` says (https://github.com/cx-home/cx-platform-store/issues/127 F2d).
fn (mut v ColVisit) doc(ms &MemStore, key string) bool {
	doc := store_doc_node(ms, key) or { return false }
	return v.doc_node(ms, key, doc)
}

// doc_node adds the rows of `doc`, the document of `key` (doc's rule)
fn (mut v ColVisit) doc_node(ms &MemStore, key string, doc cx.Node) bool {
	listed := if v.cat != unsafe { nil } { v.cat.order.len } else { 0 }
	if v.cat != unsafe { nil } {
		mut cat := v.cat
		cat.walk_key(col_key_id(key), u32(v.seen), doc)
	}
	if !doc.is_element() {
		// a document that is not an element and holds none (a table document: its rows are
		// records) names no table: the visit and the catch-up skip it, as the catalog's own
		// visit does — failing here dropped every table the cache kept and the standing visit,
		// so each change visited again. One that holds an element at some depth can answer a
		// `//NAME` path through the evaluator: the cache's visit fails, as before, and the
		// statement scans (https://github.com/cx-home/cx-platform-store/issues/127 F2b)
		return !(v.tables && col_holds_element(doc))
	}
	e := doc.element()
	if v.tables {
		// the names new to the store's order at this document start a table here, whatever
		// `flat` says: its root name (F2d: a root table first met after a nested document), and
		// each name the summary first lists in this document (F2c: a nested element carrying
		// attributes, so a delete's refill finds a kept list for it). A name an earlier document
		// holds at any depth never starts one: that document's rows would be missing.
		// (https://github.com/cx-home/cx-platform-store/issues/127, design-store111d 14:55)
		mut fresh := map[string]bool{}
		if !v.blind && !col_doc_names(doc, v.names, mut fresh) {
			v.blind = true
		}
		if !v.blind {
			if e.name in fresh && store_colscan_ident(e.name) {
				v.add(e.name)
			}
			if v.cat != unsafe { nil } {
				for name in v.cat.order[listed..] {
					if name in fresh && store_colscan_ident(name) {
						v.add(name)
					}
				}
			}
		}
		for name, _ in fresh {
			v.names[name] = true
		}
	}
	if v.flat && e.items.any(!it.is_text_node() && !it.is_scalar_node()) {
		v.flat = false
	}
	kd := col_key_digest(key)
	if kd.len != 32 && v.tables && v.named.len < col_visit_named_max {
		v.named[col_key_id(key)] = key
	}
	for i in 0 .. v.fills.len {
		mut t := v.fills[i]
		if !t.ok {
			continue
		}
		// a document `//NAME` does not answer without the evaluator drops the table
		rows := store_desc_name_rows(doc, t.name) or {
			t.drop()
			continue
		}
		id := col_key_id(key)
		for r in rows {
			t.add_row(r.element(), id, u32(v.seen), kd)
			if !t.ok {
				break
			}
		}
	}
	v.seen++
	if v.seen % 4096 == 0 {
		// a document's decoded node is garbage once its rows are taken
		gc_collect_if_churned(store_columns_churn, .allocated)
		v.bound()
	}
	if v.seen % col_visit_renew_docs == 0 {
		// between documents nothing holds a page of the mappings but the rows' copied
		// values: a renewal maps the same bytes afresh at the same addresses
		mut m := unsafe { ms }
		store_lock_enter(mut m)
		store_renew_maps(mut m)
		store_lock_exit(mut m)
	}
	return true
}

// store_col_cache_visit reads every document once, in store_root_keys's order (the cold
// stack's levels walked in place — no list of every key — then the hot keys), and keeps a
// full list (ColCacheSrc.full) for each table it built within the cap: `path`'s and the
// peers' `//NAME` and the root names a flat store shows. False when it kept nothing it was
// asked for or could not visit.
fn store_col_cache_visit(ms &MemStore, k0 DocSet, path string, peers []string) bool {
	if store_remote_active(ms) || ms.backend == 'columnar' || ms.placed
		|| (store_columnar_pending(ms) && !ms.read_only) {
		return false
	}
	mut cc := unsafe { ms.col_cache }
	mut m := unsafe { ms }
	mut v := ColVisit{
		cap: cc.cap
	}
	v.add(store_col_cache_desc_name(path))
	for p in peers {
		v.add(store_col_cache_desc_name(p))
	}
	store_lock_enter(mut m)
	cc.visits++
	// lists of another document set are no answer any more: they go before the visit builds
	for p, s in cc.srcs.clone() {
		if !k0.same_set(s.set) {
			cc.srcs.delete(p)
		}
	}
	// the catalog summary (cx-platform-store#101) is read by the same visit when the one kept
	// is not of this document set: one visit per set, whichever statement comes first
	if ms.sql_cat == unsafe { nil } || !k0.same_set(ms.sql_cat.set) {
		v.cat = &SqlCatalogSummary{
			set: k0
		}
	}
	store_lock_exit(mut m)
	read := v.run(ms, k0)
	for i in 0 .. v.fills.len {
		mut t := v.fills[i]
		if !read {
			t.drop()
		} else if t.ok {
			t.seal()
			t.key_sealed()
		}
	}
	v.bound()
	// the visit's garbage back to the OS (the process keeps the columns), and the pages of
	// the packs and cold images it faulted in out of the resident set (store.md §10.1)
	gc_collect()
	store_lock_enter(mut m)
	store_renew_maps(mut m)
	store_lock_exit(mut m)
	store_lock_enter(mut m)
	cc.decoded += v.seen
	cc.tried = v.fills.map('//' + it.name)
	cc.tried_on = k0
	// what the visit read is kept when the store still begins with the documents it was
	// started for: the same set, or that set and the puts made during the visit — the next
	// reader continues over those (store_col_catch_up; cx-platform-store#109)
	stands := read && v.read_stands(ms, k0)
	if stands && v.cat != unsafe { nil } {
		m.sql_cat = v.cat
	}
	if stands {
		// the lowest-priority table first: a later keep makes room from the oldest
		for i := v.fills.len - 1; i >= 0; i-- {
			mut t := v.fills[i]
			if t.ok && t.bytes <= cc.cap {
				cc.keep('//' + t.name, ColCacheSrc{
					set:   k0
					names: t.keys[1..]
					list:  t.list()
					bytes: t.bytes
					full:  true
				})
			}
		}
		store_col_stand_keep(mut m, v, k0)
	}
	store_lock_exit(mut m)
	return read
}

// ── the standing visit: a put continues it (cx-platform-store#109 slice P) ───────────────────

// ColStand is a finished visit kept with what it built: its state (the tables, the catalog
// summary) and the place in the store's order it has read up to — the cold stack, the order
// epoch (it moves at every change of the order that is not an append, store_order_moved) and
// the count of hot keys applied. While the stack and the epoch are the store's, the store's
// documents are the ones read plus the hot keys after `applied`, in that order: exactly the
// documents a fresh visit would read next.
@[heap]
struct ColStand {
mut:
	v       ColVisit
	cc      &ColCache  = unsafe { nil } // the cache its tables are kept in (nil: the summary's own visit)
	cold    &ColdStack = unsafe { nil }
	epoch   u64
	applied int
	set     DocSet // the document set its lists and summary are kept for
	busy    bool   // a catch-up is between two holds of the op lock
	// gone: the documents it read that were deleted since, decoded before the delete, with
	// their ids — the next catch-up takes their rows out (cx-platform-store#109 slice D)
	gone       []cx.Node
	gone_ids   []u64
	gone_first []bool // the document gave one of a column's first 64 values (slice D2)
}

// at most this many deleted documents wait for a catch-up (more: the standing visit is dropped)
const col_stand_gone_max = 4096

// ColDel is a delete the standing visit `st` was told of before it ran (store_col_stand_deleting)
struct ColDel {
	st      &ColStand = unsafe { nil }
	e0      u64
	applied bool // a hot key the visit read: the count of hot keys applied goes down by one
	journal bool // a document with rows: its rows go at the next catch-up
	first   bool // it gave one of a column's first 64 values: the summary is refilled
	doc     cx.Node
	id      u64
}

// store_col_stand_deleting: before `key` is deleted (store_root_delete_in, store_docmap_delete),
// under the op lock — what the delete does to the standing visit. A key put since the visit read
// costs nothing; a document it read is decoded now (its rows go at the next catch-up) when it
// gave none of a column's first 64 values (SqlCatalogSummary.firsts) and fewer than
// col_stand_gone_max wait; anything else drops the standing visit (the next statement visits).
// none: no standing visit is left to follow the delete.
fn store_col_stand_deleting(mut ms MemStore, key string) ?ColDel {
	if ms.col_stand == unsafe { nil } {
		return none
	}
	mut st := ms.col_stand
	if st.busy || voidptr(ms.cold) != voidptr(st.cold) || ms.order_epoch != st.epoch
		|| ms.doc_order.len < st.applied || st.v.cat == unsafe { nil } || st.v.cat != ms.sql_cat
		|| st.cc != ms.col_cache {
		ms.col_stand = unsafe { nil }
		return none
	}
	idx := ms.doc_order.index(key)
	if idx >= st.applied {
		return ColDel{
			st: st
			e0: ms.order_epoch
		}
	}
	// a key live in obj_roots outside the order that the cold stack holds (a cold key a replace
	// advanced; not cold_dead) is read at its cold place: the visit reads the live version there
	// (https://github.com/cx-home/cx-platform-store/issues/127 F2c N1b)
	read := idx >= 0 || (ms.cold != unsafe { nil } && key !in ms.cold_dead && key !in ms.docs
		&& ms.cold.doc_has(key))
	if !read {
		if key in ms.obj_roots || key in ms.docs {
			// a live key outside the order: not a document the visit is known to have read
			ms.col_stand = unsafe { nil }
		}
		return none
	}
	if store_root_is_blob(ms, key) {
		return ColDel{
			st:      st
			e0:      ms.order_epoch
			applied: idx >= 0
		}
	}
	id := col_key_id(key)
	first := id in st.v.cat.firsts
	if st.v.cat.unkeyed || (first && st.cc == unsafe { nil }) || st.gone.len >= col_stand_gone_max {
		ms.col_stand = unsafe { nil }
		return none
	}
	doc := store_doc_node(ms, key) or {
		ms.col_stand = unsafe { nil }
		return none
	}
	return ColDel{
		st:      st
		e0:      ms.order_epoch
		applied: idx >= 0
		journal: true
		first:   first
		doc:     doc
		id:      id
	}
}

// store_col_stand_deleted: after the delete `d` was told of — `gone`: the key was live. The
// standing visit follows it (one move of the order epoch: the delete's) or is dropped.
fn store_col_stand_deleted(mut ms MemStore, d ColDel, gone bool) {
	if ms.col_stand != d.st {
		return
	}
	mut st := unsafe { d.st }
	if !gone {
		if ms.order_epoch != d.e0 {
			ms.col_stand = unsafe { nil }
		}
		return
	}
	if ms.order_epoch != d.e0 + 1 {
		ms.col_stand = unsafe { nil }
		return
	}
	if d.applied {
		st.applied--
	}
	if d.journal {
		st.gone << d.doc
		st.gone_ids << d.id
		st.gone_first << d.first
	}
	st.epoch = ms.order_epoch
}

// apply_gone: the deleted documents' rows out of every kept table and their elements out of the
// summary (a copy, as a put's walk); a table that does not hold them as visited is dropped. A
// document that gave one of a column's first 64 values refills the summary's entries it was in
// from the kept lists (refill). False: the summary cannot be brought current without a visit.
fn (mut st ColStand) apply_gone(ms &MemStore) bool {
	mut cat := st.v.cat
	// every deleted document's rows and elements go first: a refill then reads no row of a
	// document deleted in the same batch (one by one, the first values refilled after one
	// delete could be a later-deleted document's, kept when that one was no first carrier at
	// its own delete), and settle runs once, over the tables the refills placed
	for k, doc in st.gone {
		id := st.gone_ids[k]
		cat.unwalk(doc)
		if !doc.is_element() {
			continue
		}
		for i in 0 .. st.v.fills.len {
			mut t := st.v.fills[i]
			if !t.ok {
				continue
			}
			rows := store_desc_name_rows(doc, t.name) or {
				t.drop()
				continue
			}
			if rows.len > 0 && !t.remove_rows(id, rows.len) {
				t.drop()
			}
		}
	}
	mut moved := []string{}
	for k, doc in st.gone {
		if doc.is_element() && st.gone_first[k] && !st.refill(st.gone_ids[k], mut moved) {
			return false
		}
	}
	if !st.settle(ms, moved) {
		return false
	}
	st.gone = []cx.Node{}
	st.gone_ids = []u64{}
	st.gone_first = []bool{}
	return true
}

// fill_of: the standing table `name` the summary can be refilled from — kept whole, every row a
// record of its element's attributes
fn (st &ColStand) fill_of(name string) ?&ColFill {
	for t in st.v.fills {
		if t.name == name && t.ok && t.standing && !t.dups {
			return t
		}
	}
	return none
}

// refill (slice D2): the document `id` (its rows already out of the kept tables, its elements
// out of the counts) gave one of a column's first 64 values — each column it gave one to takes
// its first 64 values again from its table's kept list, a column or table no element has any
// more leaves the summary, and the tables and columns are put back in the order of their first
// documents. False when a table it touched has no kept list to refill from, or when two of
// the tables or columns it placed first appear in one document and that document cannot be
// read for their order in it (settle).
fn (mut st ColStand) refill(id u64, mut moved []string) bool {
	mut cat := st.v.cat
	ord := cat.firsts[id] or { return true }
	cat.firsts.delete(id)
	mut hit := map[string][]string{}
	for t, m in cat.fords {
		for a, fs in m {
			if ord in fs {
				mut l := hit[t] or { []string{} }
				l << a
				hit[t] = l
			}
		}
	}
	mut tables := hit.keys()
	for t, f in cat.tfirst {
		if f == ord && t !in tables {
			tables << t
		}
	}
	for t in tables {
		if (cat.counts[t] or { 0 }) <= 0 {
			cat.drop_table(t)
			continue
		}
		if t !in moved {
			moved << t
		}
		mut fill := st.fill_of(t) or { return false }
		ha := hit[t] or { []string{} }
		for a in ha {
			if (cat.present[t][a] or { 0 }) <= 0 {
				cat.drop_col(t, a)
				continue
			}
			vs, fs := fill.first_values(a, mut cat.firsts)
			if vs.len == 0 {
				return false
			}
			cat.vals[t][a] = vs
			cat.fords[t][a] = fs
		}
		if (cat.tfirst[t] or { 0 }) == ord {
			cat.tfirst[t] = fill.first_element() or { return false }
		}
		cat.order_by_first(t)
	}
	return true
}

// col_doc_firsts: where each table (an element name carrying attributes) and each of its
// columns (`name` + NUL + `attribute`) first appears in the document `n`, counted in the order
// sql_catalog_walk lists them (an element before the ones under it, its attributes in order)
fn col_doc_firsts(n cx.Node, mut pos map[string]int) {
	if !n.is_element() {
		return
	}
	e := n.element()
	if e.attrs.len > 0 {
		if e.name !in pos {
			pos[e.name] = pos.len
		}
		for a in e.attrs {
			k := e.name + '\x00' + a.name
			if k !in pos {
				pos[k] = pos.len
			}
		}
	}
	for ch in e.items {
		col_doc_firsts(ch, mut pos)
	}
}

// key_at: the key of the document at the place `ord` of the store's order, when the table
// holds a row of it — from the row's digest, or, for a key that is not an address (its digest
// is kept as zeros), from `named` by the row's id; '' when neither gives it
fn (t &ColFill) key_at(ord u32, named map[u64]string) string {
	if t.kd_wait {
		// the visit's rows carry no digest: a key that is not an address is named
		r := t.ords.first_row(ord)
		if r < 0 {
			return ''
		}
		return named[t.ids[r]] or { '' }
	}
	if t.kd.len != t.ords.len() * 32 || t.ids.len != t.ords.len() {
		return ''
	}
	r := t.ords.first_row(ord)
	if r < 0 {
		return ''
	}
	if t.kd[r * 32..r * 32 + 32].any(it != 0) {
		return t.col_key_of(r)
	}
	return named[t.ids[r]] or { '' }
}

// col_settle_run puts names[lo..hi] — tables, or one table's columns (`pre` = its name + NUL),
// all first met in the one document whose first places are `pos` — in that document's order.
// False when the document does not show one of them.
fn col_settle_run(mut names []string, lo int, hi int, pre string, pos map[string]int) bool {
	for i in lo .. hi {
		if pre + names[i] !in pos {
			return false
		}
	}
	for i in lo + 1 .. hi {
		mut j := i
		for j > lo && pos[pre + names[j - 1]] > pos[pre + names[j]] {
			names[j - 1], names[j] = names[j], names[j - 1]
			j--
		}
	}
	return true
}

// settle: after a refill placed the tables `moved` (and their columns) by their new first
// documents — tables, or columns of one table, whose first document is the SAME one stand in
// the order they have in that document, as a walk of the store lists them. order_by_first
// knows only the documents' places, so a tie kept whatever order the sort left (a delete of
// an item's first document listed its nested tables before it). The one document is read for
// it — its key from the kept list's rows — never a visit. False: it cannot be read, or the
// table keeps no keys (https://github.com/cx-home/cx-platform-store/issues/127 F2c).
fn (mut st ColStand) settle(ms &MemStore, moved []string) bool {
	if moved.len == 0 {
		return true
	}
	mut cat := st.v.cat
	mut read := map[u32]bool{}
	mut firsts := map[u32]map[string]int{}
	// the tables: runs of one first document that hold a table just placed
	mut o := cat.order.clone()
	mut lo := 0
	for lo < o.len {
		ord := cat.tfirst[o[lo]] or { 0 }
		mut hi := lo + 1
		for hi < o.len && (cat.tfirst[o[hi]] or { 0 }) == ord {
			hi++
		}
		if hi - lo > 1 {
			srcs := o[lo..hi].filter(it in moved)
			if srcs.len > 0 {
				if ord !in read {
					read[ord] = true
					firsts[ord] = st.doc_firsts(ms, srcs[0], ord) or { return false }
				}
				if !col_settle_run(mut o, lo, hi, '', firsts[ord]) {
					return false
				}
			}
		}
		lo = hi
	}
	cat.order = o
	// each placed table's columns: runs of one first document
	for t in moved {
		if t !in cat.cols {
			continue
		}
		mut cs := cat.cols[t].clone()
		lo = 0
		for lo < cs.len {
			a := cat.fords[t][cs[lo]] or { []u32{} }
			if a.len == 0 {
				lo++
				continue
			}
			mut hi := lo + 1
			for hi < cs.len {
				b := cat.fords[t][cs[hi]] or { []u32{} }
				if b.len == 0 || b[0] != a[0] {
					break
				}
				hi++
			}
			if hi - lo > 1 {
				// the kept rows of that document show its columns' order when each was in
				// `keys` order (no document read); else the document is read
				mut cf := map[string]int{}
				if fill := st.fill_of(t) {
					cf = fill.cols_firsts(a[0]) or { map[string]int{} }
				}
				if cf.len == 0 || !col_settle_run(mut cs, lo, hi, t + '\x00', cf) {
					if a[0] !in read {
						read[a[0]] = true
						firsts[a[0]] = st.doc_firsts(ms, t, a[0]) or { return false }
					}
					if !col_settle_run(mut cs, lo, hi, t + '\x00', firsts[a[0]]) {
						return false
					}
				}
			}
			lo = hi
		}
		cat.cols[t] = cs
	}
	return true
}

// doc_firsts: col_doc_firsts of the document at the place `ord`, read by its key from the
// kept list of the table `t` (which holds a row of it). A document deleted since, whose rows a
// later step of the same catch-up takes out (apply_gone refills one delete at a time: several
// first carriers deleted before a read), is not in the store any more: it is read from the
// copy the standing visit keeps of it (gone), decoded before its delete
fn (st &ColStand) doc_firsts(ms &MemStore, t string, ord u32) ?map[string]int {
	fill := st.fill_of(t)?
	doc := st.gone_doc_at(fill, ord) or {
		if fill.kd_wait {
			mut f := unsafe { fill }
			f.fill_kd(store_doc_set(ms))
		}
		key := fill.key_at(ord, st.v.named)
		if key == '' {
			return none
		}
		store_doc_node(ms, key) or { return none }
	}
	mut pos := map[string]int{}
	col_doc_firsts(doc, mut pos)
	return pos
}

// gone_doc_at: the kept copy of the deleted document at the place `ord` that `fill` still holds
// a row of (none: it is not one the standing visit was told was deleted)
fn (st &ColStand) gone_doc_at(fill &ColFill, ord u32) ?cx.Node {
	if fill.ids.len != fill.ords.len() {
		return none
	}
	r := fill.ords.first_row(ord)
	if r < 0 {
		return none
	}
	gi := st.gone_ids.index(fill.ids[r])
	if gi >= 0 {
		return st.gone[gi]
	}
	return none
}

// read_stands: the visit read every document of `k0` and the store still begins with them —
// the same cold stack, no change of the order but appends since the visit began, the hot keys
// it read still the first ones; under the op lock
fn (v &ColVisit) read_stands(ms &MemStore, k0 DocSet) bool {
	if !v.begun || voidptr(ms.cold) != voidptr(k0.cold) || ms.order_epoch != v.epoch
		|| ms.doc_order.len < k0.hot.len {
		return false
	}
	for i, key in k0.hot {
		if ms.doc_order[i] != key {
			return false
		}
	}
	return true
}

// store_col_stand_keep keeps the visit `v` of the documents `k0` as the store's standing
// visit (after its lists and summary were kept); under the op lock. A table that was not
// kept is dropped from it: a put adds no row to a list nothing answers from.
fn store_col_stand_keep(mut ms MemStore, v ColVisit, k0 DocSet) {
	mut st := &ColStand{
		v:       v
		cc:      ms.col_cache
		cold:    k0.cold
		epoch:   v.epoch
		applied: k0.hot.len
		set:     k0
	}
	if st.v.cat == unsafe { nil } {
		// the summary kept before the visit is of these documents (store_col_cache_visit
		// reads a new one otherwise)
		st.v.cat = ms.sql_cat
	}
	if st.v.cat == unsafe { nil } || !k0.same_set(st.v.cat.set) {
		ms.col_stand = unsafe { nil }
		return
	}
	for i in 0 .. st.v.fills.len {
		mut t := st.v.fills[i]
		if !t.ok {
			continue
		}
		mut kept := false
		if st.cc != unsafe { nil } {
			if e := st.cc.srcs['//' + t.name] {
				kept = e.full && k0.same_set(e.set)
			}
		}
		if kept {
			t.seal()
			t.key_sealed()
			t.standing = true
		} else {
			t.drop()
		}
	}
	st.v.standing = true
	ms.col_stand = st
}

// A checkpoint carries the standing visit over (cx-platform-store#109 slice K). A refs
// checkpoint replaces the cold stack — the freeze makes the hot tier its top level, the
// adoption swaps in the written images — and changes no document and no place in the order:
// the kept lists and the summary are still right. The two steps below go around the
// replacement, under the checkpoint's own hold of the op lock.

// store_col_stand_hold: before a checkpoint replaces the cold stack — the standing visit, made
// current first when at most col_visit_batch_docs documents were put since it read (more: it
// is dropped, the next statement visits — the checkpoint's hold is not for a long catch-up);
// nil when none stands for the store's present documents
fn store_col_stand_hold(mut ms MemStore) &ColStand {
	if ms.col_stand == unsafe { nil } {
		return unsafe { nil }
	}
	mut st := ms.col_stand
	if st.busy || voidptr(ms.cold) != voidptr(st.cold) || ms.order_epoch != st.epoch
		|| ms.doc_order.len < st.applied
		|| ms.doc_order.len - st.applied > col_visit_batch_docs {
		ms.col_stand = unsafe { nil }
		return unsafe { nil }
	}
	store_col_catch_up(ms, false)
	if ms.col_stand != st || st.applied != ms.doc_order.len {
		ms.col_stand = unsafe { nil }
		return unsafe { nil }
	}
	return st
}

// store_col_stand_restamp: after the checkpoint replaced the cold stack — the standing visit
// held before it (`st`, or nil) and everything kept with it stand for the same documents under
// the store's new document set: the new stack, the hot keys left
fn store_col_stand_restamp(mut ms MemStore, held &ColStand) {
	if held == unsafe { nil } {
		return
	}
	mut st := unsafe { held }
	if ms.col_stand != st || st.cc != ms.col_cache || st.v.cat != ms.sql_cat {
		ms.col_stand = unsafe { nil }
		return
	}
	before := st.set
	know := store_doc_set(ms)
	st.cold = ms.cold
	st.epoch = ms.order_epoch
	st.applied = ms.doc_order.len
	st.set = know
	mut cat := st.v.cat.clone()
	cat.set = know
	st.v.cat = cat
	ms.sql_cat = cat
	if st.cc == unsafe { nil } {
		return
	}
	mut cc := st.cc
	for p, s in cc.srcs.clone() {
		if before.same_set(s.set) {
			cc.srcs[p] = ColCacheSrc{
				...s
				set: know
			}
		}
	}
	if before.same_set(cc.tried_on) {
		cc.tried_on = know
	}
}

// store_col_behind: the store keeps a standing visit and documents were put since it read
// (the next reader continues it); under the op lock, taken here
fn store_col_behind(ms &MemStore) bool {
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	defer {
		store_lock_exit(mut m)
	}
	st := ms.col_stand
	return st != unsafe { nil } && !st.busy && voidptr(ms.cold) == voidptr(st.cold)
		&& ms.order_epoch == st.epoch && (ms.doc_order.len > st.applied || st.gone.len > 0)
}

// store_col_catch_up continues the store's standing visit over the documents put since it
// read: ColVisit.doc for each hot key after the ones applied — the catalog summary walks it
// (a copy: a statement that holds the one kept before reads it unchanged), each kept table
// takes its rows (a new attribute is a new field, a new root name of a flat store a new
// table), the cap bounds them as in a visit — then the lists, the summary and the tried
// paths are kept for the store's present document set. Nothing to do, O(1), when no document
// was put. A standing visit the store's order no longer continues (a delete, a checkpoint, a
// reload: the epoch or the cold stack moved) is dropped: the next statement visits.
//
// It runs under the op lock. `yields`: the caller holds the store's visit lock and not the
// op lock (store_visit_ahead) — the documents are applied col_visit_batch_docs to a hold, as
// a visit reads them; any other caller applies them in its one hold.
fn store_col_catch_up(ms &MemStore, yields bool) {
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	defer {
		store_lock_exit(mut m)
	}
	if m.col_stand == unsafe { nil } {
		return
	}
	mut st := m.col_stand
	if st.busy {
		// another thread's catch-up is between two holds: this reader does not wait for it
		return
	}
	if voidptr(ms.cold) != voidptr(st.cold) || ms.order_epoch != st.epoch
		|| ms.doc_order.len < st.applied || st.cc != ms.col_cache || st.v.cat == unsafe { nil }
		|| st.v.cat != ms.sql_cat {
		m.col_stand = unsafe { nil }
		return
	}
	if ms.doc_order.len == st.applied && st.gone.len == 0 {
		return
	}
	// a table whose list the cache dropped (the cap's eviction) takes no more rows
	for i in 0 .. st.v.fills.len {
		mut t := st.v.fills[i]
		if !t.ok {
			continue
		}
		mut kept := false
		if st.cc != unsafe { nil } {
			if e := st.cc.srcs['//' + t.name] {
				kept = e.full && st.set.same_set(e.set)
			}
		}
		if !kept {
			t.drop()
		}
	}
	st.v.cat = st.v.cat.clone()
	// the documents deleted since first: they were read, the ones put since were not
	if st.gone.len > 0 && !st.apply_gone(ms) {
		m.col_stand = unsafe { nil }
		return
	}
	st.busy = true
	mut held := 0
	mut n := 0
	mut ok := true
	for st.applied + n < ms.doc_order.len {
		if yields && held >= col_visit_batch_docs && m.lock_depth == 1 {
			store_lock_exit(mut m)
			store_lock_enter(mut m)
			held = 0
			if m.col_stand != st || voidptr(ms.cold) != voidptr(st.cold)
				|| ms.order_epoch != st.epoch || ms.doc_order.len < st.applied + n {
				ok = false
				break
			}
		}
		key := ms.doc_order[st.applied + n]
		n++
		held++
		if store_root_is_blob(ms, key) {
			continue
		}
		if !st.v.doc(ms, key) {
			ok = false
			break
		}
	}
	st.busy = false
	if st.cc != unsafe { nil } {
		mut c0 := st.cc
		c0.decoded += n
	}
	if !ok {
		// the lists and the summary kept are of the documents before: the next statement visits
		if m.col_stand == st {
			m.col_stand = unsafe { nil }
		}
		return
	}
	st.applied += n
	know := store_doc_set(ms)
	before := st.set
	st.set = know
	mut cat := st.v.cat
	cat.set = know
	m.sql_cat = cat
	if st.cc == unsafe { nil } {
		return
	}
	mut cc := st.cc
	st.v.cap = cc.cap
	st.v.bound()
	// a list a statement's own scan kept (not a visit's) is of the documents before
	for p, s in cc.srcs.clone() {
		if before.same_set(s.set) && !s.full {
			cc.srcs.delete(p)
		}
	}
	for i := st.v.fills.len - 1; i >= 0; i-- {
		mut t := st.v.fills[i]
		path := '//' + t.name
		if !t.ok || t.held() > cc.cap {
			if t.ok {
				t.drop()
			}
			if e := cc.srcs[path] {
				if e.full {
					cc.srcs.delete(path)
				}
			}
			continue
		}
		used := if e := cc.srcs[path] { e.used } else { cc.tick }
		cc.keep(path, ColCacheSrc{
			set:   know
			names: t.keys[1..]
			list:  t.list()
			bytes: t.held()
			full:  true
		})
		if e := cc.srcs[path] {
			cc.srcs[path] = ColCacheSrc{
				...e
				used: used
			}
		}
	}
	// a table a later keep's eviction dropped
	for i in 0 .. st.v.fills.len {
		mut t := st.v.fills[i]
		if t.ok && '//' + t.name !in cc.srcs {
			t.drop()
		}
	}
	cc.tried = st.v.fills.map('//' + it.name)
	cc.tried_on = know
}

// at most this many documents a visit reads in one hold of the op lock (cx-platform-store#108
// slice L): about 12 ms of the 1M set's 12.8 s visit
const col_visit_batch_docs = 1024

// stands: the store still holds the documents the visit started on, as far as a count tells
// (the same cold stack — the visit walks it in place —, as many deleted cold keys and hot
// keys); under the op lock. The exact check is the caller's, after the visit (same_set).
fn (v &ColVisit) stands(ms &MemStore, k0 DocSet) bool {
	if v.begun {
		// since the visit began: no change of the order but appends (a put does not end the
		// visit — the documents it was started for are still the store's first;
		// cx-platform-store#109)
		return voidptr(ms.cold) == voidptr(k0.cold) && ms.order_epoch == v.epoch
			&& ms.doc_order.len >= k0.hot.len
	}
	return voidptr(ms.cold) == voidptr(k0.cold) && ms.doc_order.len == k0.hot.len
		&& (ms.cold == unsafe { nil } || ms.cold_dead.len == k0.dead.len)
}

// run reads every structured document of `k0` once, in store_root_keys's order (the cold
// stack's levels walked in place — no list of every key — then the hot keys); an opaque
// document (a blob) is skipped, as store-iter-docs skips it. False when a document could
// not be read, or the store's documents changed under the visit.
//
// The documents are read under the op lock, col_visit_batch_docs to a hold
// (cx-platform-store#108 slice L): a caller that holds the lock already keeps it for the
// whole visit, as before (the holds nest); a caller that does not (store_visit_ahead, the
// open's col-warm) lets other sessions in between two holds, and on taking the lock again
// first checks the store still holds the documents it started on — before it touches the
// cold stack again — and ends the visit when it does not.
fn (mut v ColVisit) run(ms &MemStore, k0 DocSet) bool {
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	ok := v.run_held(ms, k0)
	store_lock_exit(mut m)
	return ok
}

// yield leaves the op lock between two batches and takes it again (a nested hold: nothing);
// false when the documents changed meanwhile
fn (mut v ColVisit) yield(ms &MemStore, k0 DocSet) bool {
	mut m := unsafe { ms }
	if m.lock_depth != 1 {
		return true
	}
	store_lock_exit(mut m)
	store_lock_enter(mut m)
	return v.stands(ms, k0)
}

fn (mut v ColVisit) run_held(ms &MemStore, k0 DocSet) bool {
	if !v.stands(ms, k0) {
		return false
	}
	v.begun = true
	v.epoch = ms.order_epoch
	mut held := 0
	// the visit reads every document once: its cold blocks do not stay in the cold block
	// cache, nor its pages in the page cache (store_page_cache_put), which hold what point
	// lookups read again (https://github.com/cx-home/cx-platform-store/issues/171: one visit
	// of 1.11 M documents left the block cache at its 32 MiB bound and 61,424 pages in the
	// page cache of the serving process)
	cold_nofill_enter()
	defer {
		cold_nofill_exit()
	}
	if k0.cold != unsafe { nil } {
		st := unsafe { k0.cold }
		for i, l in st.levels {
			for jx in 0 .. l.ndo {
				if held >= col_visit_batch_docs {
					if !v.yield(ms, k0) {
						return false
					}
					held = 0
				}
				held++
				rec := l.doc_order_rec(jx)
				key := l.doc_key_at(rec)
				// a key a newer level overwrote (a ref advanced, a replace) is read by its key: the
				// record here holds the root it was put with
				mut over := false
				if i != st.levels.len - 1 {
					home, ov := st.doc_home_over(key, i)
					if !home {
						continue
					}
					over = ov
				}
				if key in ms.cold_dead || l.doc_blob_at(rec) {
					continue
				}
				if over {
					if !v.doc(ms, key) {
						return false
					}
					continue
				}
				// the record holds the document's root: no search of the index by its key
				doc := store_cold_doc_node(ms, key, l.doc_root_at(rec)) or { return false }
				if !v.doc_node(ms, key, doc) {
					return false
				}
			}
		}
	}
	for key in k0.hot {
		if held >= col_visit_batch_docs {
			if !v.yield(ms, k0) {
				return false
			}
			held = 0
		}
		held++
		if store_root_is_blob(ms, key) {
			continue
		}
		if !v.doc(ms, key) {
			return false
		}
	}
	return true
}

// store_visit_needed: a statement that reads the `//NAME` paths `descs` as column scans
// (and, `cat`, the catalog summary) would make a visit of the documents now — the summary
// is not kept for the present document set, or a path has no full list and was not visited
// for on it. No statistics are counted.
fn store_visit_needed(ms &MemStore, descs []string, cat bool) bool {
	mut m := unsafe { ms }
	k := store_doc_set(ms)
	store_lock_enter(mut m)
	defer {
		store_lock_exit(mut m)
	}
	cc := ms.col_cache
	// a visit already made on these documents that kept no summary is not made again here
	visited := cc != unsafe { nil } && cc.visits > 0 && k.same_set(cc.tried_on)
	if cat && !visited && (ms.sql_cat == unsafe { nil } || !k.same_set(ms.sql_cat.set)) {
		return true
	}
	if cc == unsafe { nil } {
		return false
	}
	for p in descs {
		if e := cc.srcs[p] {
			if e.full && k.same_set(e.set) {
				continue
			}
		}
		if p in cc.tried && k.same_set(cc.tried_on) {
			continue
		}
		return true
	}
	return false
}

// store_visit_ahead makes the visit a statement needs BEFORE the statement takes its hold of
// the op lock (cx-platform-store#108 slice L; the Postgres wire's pg_run, pg_translate and
// pg_catalog_run call it): `paths` are the statement's column-scan sources, `cat` says it
// reads the catalog summary. The visit reads the documents in short holds (ColVisit.run), so
// another session's statement waits a batch, not the visit; one visit runs at a time for a
// store — a second session that needs it waits on the store's visit lock (taken before the
// op lock, never inside it) and then finds what the first built. A caller that already holds
// the op lock, a store without one, and a store no visit reads (remote, columnar, placed)
// are left as they are: the statement's own bind makes the visit, as before. A put between
// this visit and the statement's bind is applied by the bind (store_col_catch_up, in its hold).
fn store_visit_ahead(local cx.Node, paths []string, cat bool) {
	ms := store_for_guard(local) or { return }
	if ms.op_lock == unsafe { nil } || store_remote_active(ms) || ms.backend == 'columnar'
		|| ms.placed || (store_columnar_pending(ms) && !ms.read_only) {
		return
	}
	mut m := unsafe { ms }
	if m.lock_owner == code.cap_thread_id() && m.lock_depth > 0 {
		return
	}
	mut descs := []string{}
	if ms.col_cache != unsafe { nil } {
		for p in paths {
			t := p.trim_space()
			if store_col_cache_desc_name(t) != '' && t !in descs {
				descs << t
			}
		}
	}
	if !cat && descs.len == 0 {
		return
	}
	if !store_col_behind(ms) && !store_visit_needed(ms, descs, cat) {
		return
	}
	store_lock_enter(mut m)
	if m.visit_lock == unsafe { nil } {
		m.visit_lock = sync.new_mutex()
	}
	mut vl := m.visit_lock
	store_lock_exit(mut m)
	vl.@lock()
	// the documents put since the standing visit read join it, in short holds
	// (cx-platform-store#109): what a put changed, not a visit of every document
	store_col_catch_up(ms, true)
	// the visit waited for may have built what this statement reads
	if store_visit_needed(ms, descs, cat) {
		if ms.col_cache != unsafe { nil } {
			k0 := store_doc_set(ms)
			first := if descs.len > 0 { descs[0] } else { '' }
			peers := if descs.len > 1 { descs[1..] } else { []string{} }
			store_col_cache_visit(ms, k0, first, peers)
		} else {
			store_sql_catalog_summary(local) or {}
		}
	}
	vl.unlock()
}

// store_col_cache_desc_name: NAME of a `//NAME` path ('' for any other)
fn store_col_cache_desc_name(path string) string {
	p := path.trim_space()
	if !p.starts_with('//') {
		return ''
	}
	n := p[2..]
	if n.contains('/') || !store_colscan_ident(n) {
		return ''
	}
	return n
}

// store_sql_columns_retired answers the refusal of `sql-columns=…` (an open-opt, a daemon
// mount): the SQL column projection it kept (store.md §6.5e as it was, cx-platform-store#93's
// interim path) is gone — a SELECT runs as its comprehension on the column engine, and
// `col-cache=BYTES` (§6.6a) is what keeps a table's columns between statements. Refused by
// name, as an unknown value was (CXER0108), so a mount that names it says why it does not start.
fn store_sql_columns_retired(v string) cx.Node {
	return code.mk_err('cx-err:CXER0108', 'E_ARG: sql-columns is retired (got `${v}`) — a SELECT runs on the column engine; keep a table\'s columns with col-cache=BYTES (store.md §6.6a)')
}
