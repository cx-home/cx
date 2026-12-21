@[has_globals]
module store

import code { ft_index_add, ft_index_decode, ft_index_encode, ft_index_remove }
import cx
import os
import runtime

// store_ft_index.v — the stored full-text index (store.md §6.9,
// cx-platform-store#39): an ft Index (ft.md §6) over the store's structured
// documents in insertion order, maintained — a put appends its document, a
// delete by any path removes it in place — persisted beside the refs at
// close, and answering [$ft:search-store] exactly as an Index built over
// [$store:iter-docs] answers. Derived and rebuildable, never authority.

const store_ft_file = 'ft.idx'
const store_ft_magic = 'CXSFT4'
const store_ft_dir = 'ft'
// store.md §6.9 Segments: the hot places are sealed into a segment file each
// time this many have been folded; past this many segments they are merged
const store_ft_seal = 2048
const store_ft_merge = 32

@[heap]
struct StoreFtIndex {
mut:
	idx     cx.Node         // the ft Index element (none until built)
	built   bool
	di_of   map[string]int  // store key -> its place, for the hot places (and any key that is no digest)
	ktabs   []SftMap        // the sealed places' keys: sorted (digest, place) tables, mapped
	segs    []SftMap        // the sealed segment images, mapped (the Index reads them in place)
	seq     int             // the next segment file's number
	seal_at  int = store_ft_seal
	merge_at int = store_ft_merge
	blobs   map[string]bool // folded opaque documents (no place in the Index)
	folded  int             // the store's insertion order folded in (documents and blobs)
	pending []string        // keys deleted since the last catch-up (store_ft_index_deleted)
	folding bool            // a catch-up is folding: the lock exits of its own reads do not follow
	replaced bool           // a root replaced while folding: taken at the fold's end (#117 X4)
	// the store's order_epoch when the folded order was last known to be a
	// prefix of the store's (store_order_unmoved); the sentinel until checked
	epoch u64 = max_u64
	// the witness the tests read: whether the Index came from ft.idx, how
	// many documents were ever folded in, and how many rebuilds ran
	loaded   bool
	n_folded int
	rebuilds int
}

// store_ft_index_apply turns the index on for the store an open just answered
// (the open-opt and the daemon mount share it): true / false; anything else
// refuses the open by name (CXER0108). A file-backed store reads ft.idx back.
fn store_ft_index_apply(handle cx.Node, on string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	match on.trim_space() {
		'true' {
			if ms.ft_ix == unsafe { nil } {
				mut f := &StoreFtIndex{}
				if ms.root != '' {
					f.load(os.join_path(ms.root, store_ft_file))
				}
				// store.md §6.9: the Index over a store with no documents is
				// built at the open (it folds nothing), so each later put is
				// folded at its put (store_ft_index_follow), never at a search
				if !f.built && store_root_count(ms) == 0 {
					f.rebuild(ms) or {}
				}
				ms.ft_ix = f
			}
		}
		'false', '' {}
		else {
			return code.mk_err('cx-err:CXER0108', 'E_ARG: ft-index: true or false — got `${on}`')
		}
	}
	return none
}

// store_ft_index_deleted records a deleted key (every delete reaches the two
// primitives that call this); the next catch-up removes its document.
fn store_ft_index_deleted(mut ms MemStore, key string) {
	if ms.ft_ix != unsafe { nil } {
		mut f := unsafe { ms.ft_ix }
		if f.built {
			f.pending << key
		}
	}
}

// store_ft_index_replaced — store_root_replaced (cx-platform-store#117): the document at
// `key` changed in place, which the Index cannot take in (it follows appends and deletes by
// place, never a key's content). A built Index is not built any more and its files are dropped
// now: the next search rebuilds it from the documents (store.md §6.9, as a store opened with
// documents and no readable ft.idx), and a close before that search writes no file that holds
// the old document. The write itself folds nothing (store_ft_index_follow skips an unbuilt
// Index). An Index never built: nothing.
fn store_ft_index_replaced(mut ms MemStore, key string) {
	if ms.ft_ix == unsafe { nil } {
		return
	}
	mut f := unsafe { ms.ft_ix }
	// a catch-up in flight writes these maps and may write files after a drop: it takes the
	// replacement at its end, or the next catch-up at its start (cx-platform-store#117 X4)
	if f.folding {
		f.replaced = true
		return
	}
	f.take_replaced(ms)
}

// take_replaced: the Index unbuilt, its files dropped; the next search rebuilds
fn (mut f StoreFtIndex) take_replaced(ms &MemStore) {
	f.replaced = false
	if !f.built {
		return
	}
	f.drop_files(ms)
	if ms.root != '' && !ms.read_only {
		os.rm(os.join_path(ms.root, store_ft_file)) or {}
	}
	f.built = false
	f.loaded = false
	f.di_of = map[string]int{}
	f.blobs = map[string]bool{}
	f.folded = 0
	f.pending.clear()
}

// store_ft_index_follow keeps a built Index at the store's order as each
// write ends (store.md §6.9 "Maintained, not rebuilt": a put appends its
// document to the Index and a delete removes it, the work of each in
// proportion to that document). It runs as the store's op-lock is released by
// its outermost holder, so every write path — a put, a put-docs batch, a
// remote objects-put/refs-set, a delete, a replay — is caught up inside the
// write that made it, and a search finds nothing to fold. The fold was left to
// the next search: the first search after a bulk load folded every document
// loaded since, one ft-search verb holding the store (and the daemon's server
// lock) for the whole fold — 50 s and more at 300,000 documents, every other
// attach refused `no M2` (cx-platform-store#55, reference#22's 1,000,000
// documents). An Index not built yet (a store opened with documents and no
// readable ft.idx) is left to its first search, as §6.9 says.
fn store_ft_index_follow(mut ms MemStore) {
	mut f := unsafe { ms.ft_ix }
	if !f.built || f.folding {
		return
	}
	if f.pending.len == 0 && f.folded == store_root_count(ms) {
		return
	}
	// an error here is the search's to report (CXER1120); the write stands
	f.catch_up(ms) or {}
}

// catch_up brings the Index to the store's order: the deletes since the last
// one removed in place, the appended documents added; an order that is
// neither (the witness — the folded length and its two end keys, each one the
// Index folded — fails) rebuilds from the documents.
fn (mut f StoreFtIndex) catch_up(ms &MemStore) ! {
	// a fold reads documents through the store's lock; those reads' lock
	// exits must not start a second catch-up inside this one
	if f.replaced {
		f.take_replaced(ms)
	}
	f.folding = true
	defer {
		f.folding = false
		if f.replaced {
			f.take_replaced(ms)
		}
	}
	if !f.built {
		f.rebuild(ms)!
		return
	}
	if sft_trace {
		eprintln('ft-index catch-up: folded ${f.folded} pending ${f.pending.len} order ${store_root_count(ms)}')
	}
	for k in f.pending {
		if di := f.place_of(k) {
			if ft_index_remove(f.idx, di) {
				f.folded--
			}
			f.di_of.delete(k)
		} else if k in f.blobs {
			f.blobs.delete(k)
			f.folded--
		}
	}
	f.pending.clear()
	n := store_root_count(ms)
	if f.folded > n {
		f.rebuild(ms)!
		return
	}
	if f.folded > 0 && !store_order_unmoved(ms, f.epoch) {
		// the witness: the first and the last folded keys. When every
		// document is folded they are the order's two ends, read without the
		// order's position table (store_root_end_keys) — building that table
		// for 1,000,000 cold documents was the first search's whole second
		w := if f.folded == n {
			a, z := store_root_end_keys(ms)
			[a, z]
		} else {
			if store_counting {
				store_order_prefix_reads++
			}
			store_root_keys_at(ms, [0, f.folded - 1])
		}
		for k in w {
			if (f.place_of(k) or { -1 }) < 0 && k !in f.blobs {
				f.rebuild(ms)!
				return
			}
		}
	}
	f.epoch = ms.order_epoch
	if f.folded < n {
		f.fold(ms, store_root_tail(ms, f.folded, n))!
	}
}

// CX_FT_TRACE=1: each catch-up and rebuild of the stored index on stderr
const sft_trace = os.getenv('CX_FT_TRACE') == '1'

fn (mut f StoreFtIndex) rebuild(ms &MemStore) ! {
	if sft_trace {
		eprintln('ft-index rebuild: order ${store_root_count(ms)}')
	}
	f.idx = code.ft_build_compact_index(code.FtBuildOpts{})
	f.drop_files(ms)
	f.di_of = map[string]int{}
	f.blobs = map[string]bool{}
	f.folded = 0
	f.pending.clear()
	f.built = true
	f.loaded = false
	f.rebuilds++
	f.epoch = ms.order_epoch
	f.fold(ms, store_root_keys(ms))!
}

// ── a large fold tokenizes on workers (cx-platform-store#57) ────────────
// Folding a document is tokenizing it (segment, case fold, stem: it reads the
// document and the Index's pipeline) and then appending it to the Index. A
// put-docs batch folded its documents one ft_index_add after another on the
// thread that serves the batch: 2,925 of that thread's 13,441 samples through
// the 1,000,000-document load (box-p-swg3w, store 691c668), the largest named
// piece of it. A fold of store_ft_fold_par_min keys or more takes them a
// chunk at a time: the chunk's trees are read on this thread (a write's own
// documents are its fresh trees), tokenized on workers in contiguous ranges
// (code.ft_index_doc_build writes nothing to the Index) and appended here in
// the store's order (code.ft_index_add_built), sealing where the one-thread
// fold seals — the Index, its segments and its key tables are the one-thread
// fold's, byte for byte (store_ft_fold_par_57_test.v). A chunk bounds the
// built documents held at once.
// (512 = two workers' shares: the load's 1,000-document call — RULING
// (OPERATOR) S57-CALL = (a), cx-platform-store#57 — folds on workers; it fell
// under 1,024 and was 1,352 of the serving thread's 3,756 samples, box-p-swl3)
const store_ft_fold_par_min = 512
const store_ft_fold_par_chunk = 2048
const store_ft_fold_par_cap = 8
// the fewest documents a worker takes (128: the load's 1,000-document call
// splits seven ways; at 256 it split three and the serving thread tokenized
// 334 of them itself, 151 of its ~1,000 busy samples — box-p-swn7,
// cx-platform-store#57)
const store_ft_fold_par_share = 128

// store_ft_fold_par_runs counts the folds that tokenized on workers
__global (
	store_ft_fold_par_runs u64
)

// store_ft_fold_workers — how many threads tokenize a chunk of `n` documents:
// one below store_ft_fold_par_share * 2, else one per share, bounded by the
// cores and the cap
fn store_ft_fold_workers(n int) int {
	mut k := n / store_ft_fold_par_share
	cpus := runtime.nr_cpus()
	if k > cpus {
		k = cpus
	}
	if k > store_ft_fold_par_cap {
		k = store_ft_fold_par_cap
	}
	return if k < 1 { 1 } else { k }
}

// store_ft_build_range tokenizes docs[lo..hi] against the Index (an opaque
// document's slot is left empty: it takes no place in the Index); a refused
// build ends the range short
fn store_ft_build_range(idx cx.Node, docs []cx.Node, blob []bool, lo int, hi int) []code.FtBuilt {
	mut out := []code.FtBuilt{cap: hi - lo}
	for i in lo .. hi {
		if blob[i] {
			out << code.FtBuilt{}
			continue
		}
		out << code.ft_index_doc_build(idx, docs[i]) or { return out }
	}
	return out
}

fn (mut f StoreFtIndex) fold_par(ms &MemStore, keys []string) ! {
	mut at := 0
	for at < keys.len {
		end := if at + store_ft_fold_par_chunk < keys.len { at + store_ft_fold_par_chunk } else { keys.len }
		part := keys[at..end]
		mut docs := []cx.Node{cap: part.len}
		mut blob := []bool{cap: part.len}
		for k in part {
			if store_root_is_blob(ms, k) {
				// ft.md §3.3: structured documents only (store F1')
				blob << true
				docs << cx.mk_null()
			} else {
				blob << false
				docs << store_follow_doc(ms, k)!
			}
		}
		nw := store_ft_fold_workers(part.len)
		per := (part.len + nw - 1) / nw
		mut ths := []thread []code.FtBuilt{cap: nw - 1}
		for w in 1 .. nw {
			lo := w * per
			hi := if lo + per < part.len { lo + per } else { part.len }
			if lo >= hi {
				break
			}
			ths << spawn store_ft_build_range(f.idx, docs, blob, lo, hi)
		}
		// this thread takes the first range while the workers run
		mut built := store_ft_build_range(f.idx, docs, blob, 0, if per < part.len { per } else { part.len })
		mut whole := built.len == (if per < part.len { per } else { part.len })
		for w, t in ths {
			r := t.wait()
			lo := (w + 1) * per
			hi := if lo + per < part.len { lo + per } else { part.len }
			if r.len != hi - lo {
				whole = false
			}
			built << r
		}
		if !whole {
			return error('ft index: add refused')
		}
		for i, k in part {
			if blob[i] {
				f.blobs[k] = true
			} else {
				di := code.ft_index_add_built(f.idx, built[i]) or { return error('ft index: add refused') }
				f.di_of[k] = di
			}
			f.folded++
			f.maybe_seal(ms)
		}
		at = end
	}
	f.n_folded += keys.len
	store_ft_fold_par_runs++
}

fn (mut f StoreFtIndex) fold(ms &MemStore, keys []string) ! {
	if keys.len >= store_ft_fold_par_min && store_ft_fold_workers(store_ft_fold_par_chunk) > 1 {
		f.fold_par(ms, keys)!
		return
	}
	for k in keys {
		if store_root_is_blob(ms, k) {
			// ft.md §3.3: the Index is over [$store:iter-docs], structured
			// documents only (store F1')
			f.blobs[k] = true
		} else {
			doc := store_follow_doc(ms, k)!
			di := ft_index_add(f.idx, doc) or { return error('ft index: add refused') }
			f.di_of[k] = di
		}
		f.folded++
		f.maybe_seal(ms)
	}
	f.n_folded += keys.len
}

// store_root_end_keys answers the first and the last live keys of the
// store's order (store_root_keys' first and last), reading only the ends of
// the cold levels and the hot order — not the position table store_root_keys_at
// builds over every cold document
fn store_root_end_keys(ms &MemStore) (string, string) {
	mut first := ''
	mut last := ''
	if ms.cold != unsafe { nil } {
		st := unsafe { ms.cold }
		top := st.levels.len - 1
		outer: for i, l in st.levels {
			for j in 0 .. l.ndo {
				k := l.doc_key_at(l.doc_order_rec(j))
				if (i == top || st.doc_home(k, i)) && k !in ms.cold_dead {
					first = k
					break outer
				}
			}
		}
		if ms.doc_order.len == 0 {
			outer2: for i := top; i >= 0; i-- {
				l := st.levels[i]
				for j := l.ndo - 1; j >= 0; j-- {
					k := l.doc_key_at(l.doc_order_rec(j))
					if (i == top || st.doc_home(k, i)) && k !in ms.cold_dead {
						last = k
						break outer2
					}
				}
			}
		}
	}
	if first == '' && ms.doc_order.len > 0 {
		first = ms.doc_order[0]
	}
	if ms.doc_order.len > 0 {
		last = ms.doc_order.last()
	}
	return first, last
}

// persist writes ft.idx beside the refs (store.md §6.9): magic, the folded
// length, the folded blob keys, the hot places' keys, the segment and key
// files in order, then the Index's manifest (ft.md §6a: everything but the
// sealed segments' contents). Written whole to a temporary and renamed.
fn (mut f StoreFtIndex) persist(path string) ! {
	if !f.built {
		return
	}
	man := code.ft_compact_manifest(f.idx) or { return error('ft index: no manifest') }
	mut e := []u8{}
	e << store_ft_magic.bytes()
	sft_uv(mut e, u64(f.folded))
	sft_uv(mut e, u64(f.blobs.len))
	for k, _ in f.blobs {
		sft_key(mut e, k)
	}
	sft_uv(mut e, u64(f.di_of.len))
	for k, di in f.di_of {
		sft_key(mut e, k)
		sft_uv(mut e, u64(di))
	}
	sft_uv(mut e, u64(f.segs.len))
	for i in 0 .. f.segs.len {
		sft_text(mut e, os.base(f.segs[i].path))
		sft_text(mut e, os.base(f.ktabs[i].path))
	}
	e << man
	tmp := path + '.tmp'
	os.write_file_array(tmp, e)!
	os.mv(tmp, path)!
}

// load reads ft.idx back over its segment files; anything unreadable leaves
// the Index unbuilt (the first search builds it) — it is derived, never
// authority.
fn (mut f StoreFtIndex) load(path string) {
	data := os.read_bytes(path) or { return }
	f.load_bytes(data, os.dir(path)) or {
		f.built = false
		f.di_of = map[string]int{}
		f.blobs = map[string]bool{}
		f.folded = 0
		f.segs = []SftMap{}
		f.ktabs = []SftMap{}
	}
}

fn (mut f StoreFtIndex) load_bytes(data []u8, root string) ! {
	if data.len < store_ft_magic.len || data[..store_ft_magic.len].bytestr() != store_ft_magic {
		return error('ft.idx: not a stored ft index')
	}
	mut r := SftDec{
		d:  data
		at: store_ft_magic.len
	}
	folded := int(r.uv()!)
	nb := int(r.uv()!)
	mut blobs := map[string]bool{}
	for _ in 0 .. nb {
		blobs[r.key()!] = true
	}
	nh := int(r.uv()!)
	mut di_of := map[string]int{}
	for _ in 0 .. nh {
		k := r.key()!
		di_of[k] = int(r.uv()!)
	}
	ns := int(r.uv()!)
	mut segs := []SftMap{}
	mut ktabs := []SftMap{}
	mut imgs := [][]u8{}
	mut seq := 0
	for _ in 0 .. ns {
		sp := os.join_path(root, store_ft_dir, r.text()!)
		kp := os.join_path(root, store_ft_dir, r.text()!)
		sm := sft_map(sp)!
		km := sft_map(kp)!
		segs << sm
		ktabs << km
		imgs << sm.data
		seq = sft_seq_of(sp) + 1
	}
	idx := code.ft_compact_open(data[r.at..], imgs)!
	_, live := code.ft_index_counts(idx)
	if live + blobs.len != folded {
		return error('ft.idx: places do not match the index')
	}
	f.idx = idx
	f.di_of = di_of.move()
	f.blobs = blobs.move()
	f.segs = segs
	f.ktabs = ktabs
	f.seq = seq
	f.folded = folded
	f.built = true
	f.loaded = true
}

// SftMap is one mapped file of the stored index (a segment or a key table)
struct SftMap {
	path string
	data []u8
	ptr  voidptr
	len  usize
}

fn sft_map(path string) !SftMap {
	size := os.file_size(path)
	if size == 0 {
		return SftMap{
			path: path
		}
	}
	data, ptr, len := cold_map(path, int(size))!
	return SftMap{
		path: path
		data: data
		ptr:  ptr
		len:  len
	}
}

fn (m SftMap) unmap() {
	if !isnil(m.ptr) {
		cold_unmap(m.ptr, m.len)
	}
}

fn sft_seq_of(path string) int {
	b := os.base(path)
	return b.all_after('-').all_before('.').int()
}

const sft_ktab_rec = 36 // a key table's row: the digest's 32 bytes, the place's 4 (little-endian)

// place_of answers a key's place: a hot one's from the map, a sealed one's
// from the newest key table holding its digest
fn (f &StoreFtIndex) place_of(k string) ?int {
	if di := f.di_of[k] {
		return di
	}
	if f.ktabs.len == 0 {
		return none
	}
	d := sft_digest(k) or { return none }
	for ti := f.ktabs.len - 1; ti >= 0; ti-- {
		t := f.ktabs[ti].data
		mut lo := 0
		mut hi := t.len / sft_ktab_rec - 1
		for lo <= hi {
			mid := (lo + hi) / 2
			at := mid * sft_ktab_rec
			c := unsafe { C.memcmp(&t[at], &d[0], 32) }
			if c == 0 {
				return int(u32(t[at + 32]) | (u32(t[at + 33]) << 8) | (u32(t[at + 34]) << 16) | (u32(t[at + 35]) << 24))
			} else if c < 0 {
				lo = mid + 1
			} else {
				hi = mid - 1
			}
		}
	}
	return none
}

// maybe_seal seals the hot places into a segment file and a key table once
// store_ft_seal of them are folded (a file-backed, writable store only), and
// merges the segments past store_ft_merge (store.md §6.9 Segments)
fn (mut f StoreFtIndex) maybe_seal(ms &MemStore) {
	if ms.root == '' || ms.read_only {
		return
	}
	_, hot := code.ft_compact_segments(f.idx)
	if hot < f.seal_at {
		return
	}
	f.seal(ms) or {}
}

fn (mut f StoreFtIndex) seal(ms &MemStore) ! {
	img := code.ft_compact_hot_segment(f.idx) or { return }
	nplaces, _ := code.ft_index_counts(f.idx)
	_, hot := code.ft_compact_segments(f.idx)
	first := nplaces - hot
	dir := os.join_path(ms.root, store_ft_dir)
	os.mkdir_all(dir)!
	sp := os.join_path(dir, 'seg-${f.seq:08}.fts')
	kp := os.join_path(dir, 'keys-${f.seq:08}.ftk')
	// the sealed places' digest keys, sorted by digest
	mut rows := [][]u8{}
	mut moved := []string{}
	for k, di in f.di_of {
		if di < first {
			continue
		}
		d := sft_digest(k) or { continue }
		mut row := d.clone()
		row << u8(di)
		row << u8(di >> 8)
		row << u8(di >> 16)
		row << u8(di >> 24)
		rows << row
		moved << k
	}
	rows.sort_with_compare(fn (a &[]u8, b &[]u8) int {
		return unsafe { C.memcmp(&a[0], &b[0], 32) }
	})
	mut kb := []u8{cap: rows.len * sft_ktab_rec}
	for row in rows {
		kb << row
	}
	sft_write(sp, img)!
	sft_write(kp, kb)!
	sm := sft_map(sp)!
	km := sft_map(kp)!
	code.ft_compact_attach(f.idx, sm.data)!
	f.segs << sm
	f.ktabs << km
	f.seq++
	// a fresh map of the keys still hot: a map keeps the room of the keys
	// deleted from it, so deleting the sealed ones would keep a row each
	mut left := map[string]int{}
	if moved.len < f.di_of.len {
		for k, di in f.di_of {
			if di < first || sft_digest(k) == none {
				left[k] = di
			}
		}
	}
	f.di_of = left.move()
	if f.segs.len > f.merge_at {
		f.merge(ms)!
	}
}

// merge writes every segment as one and every key table as one, maps them in
// their place, then drops the old files. Both are streamed to their files
// (store.md §6.9 Segments): the merged segment from the segments' own maps
// through a 64 KB buffer, the key tables as one ordered merge of the sorted
// tables — the heap holds no image of either (at 1,000,000 documents the
// in-heap image was one 256 MB array, live after the merge)
fn (mut f StoreFtIndex) merge(ms &MemStore) ! {
	dir := os.join_path(ms.root, store_ft_dir)
	sp := os.join_path(dir, 'seg-${f.seq:08}.fts')
	kp := os.join_path(dir, 'keys-${f.seq:08}.ftk')
	stmp := sp + '.tmp'
	mut out := os.create(stmp)!
	wrote := code.ft_compact_merged_segment_to(f.idx, mut out) or {
		out.close()
		os.rm(stmp) or {}
		return err
	}
	out.close()
	if !wrote {
		os.rm(stmp) or {}
		return
	}
	os.mv(stmp, sp)!
	sft_ktab_merge(f.ktabs, kp)!
	sm := sft_map(sp)!
	km := sft_map(kp)!
	code.ft_compact_replace_segments(f.idx, sm.data)!
	old := f.segs.clone()
	oldk := f.ktabs.clone()
	f.segs = [sm]
	f.ktabs = [km]
	f.seq++
	for m in old {
		m.unmap()
		os.rm(m.path) or {}
	}
	for m in oldk {
		m.unmap()
		os.rm(m.path) or {}
	}
}

// drop_files forgets every segment and key table (a rebuild starts over)
fn (mut f StoreFtIndex) drop_files(ms &MemStore) {
	// a read-only handle (a head-fresh reopen's swapped view, cx-platform-store#111 S5) unmaps
	// only: the files are the writer's
	for m in f.segs {
		m.unmap()
		if !ms.read_only {
			os.rm(m.path) or {}
		}
	}
	for m in f.ktabs {
		m.unmap()
		if !ms.read_only {
			os.rm(m.path) or {}
		}
	}
	f.segs = []SftMap{}
	f.ktabs = []SftMap{}
	if ms.root != '' && !ms.read_only {
		os.rmdir_all(os.join_path(ms.root, store_ft_dir)) or {}
	}
}

// sft_ktab_merge writes the key tables `tabs` (each sorted by digest) as one
// sorted table at `path`, a digest in more than one kept from the newest table
// (a key put again), streamed: one row at a time through a 64 KB buffer
fn sft_ktab_merge(tabs []SftMap, path string) ! {
	tmp := path + '.tmp'
	mut out := os.create(tmp)!
	mut buf := []u8{cap: 65536}
	mut at := []int{len: tabs.len}
	for {
		mut best := -1
		for ti in 0 .. tabs.len {
			if at[ti] + sft_ktab_rec > tabs[ti].data.len {
				continue
			}
			if best >= 0 {
				c := unsafe { C.memcmp(&tabs[ti].data[at[ti]], &tabs[best].data[at[best]], 32) }
				if c > 0 {
					continue
				}
			}
			// equal digests: the later (newer) table's row wins
			best = ti
		}
		if best < 0 {
			break
		}
		row := tabs[best].data[at[best]..at[best] + sft_ktab_rec]
		for ti in 0 .. tabs.len {
			for at[ti] + sft_ktab_rec <= tabs[ti].data.len
				&& unsafe { C.memcmp(&tabs[ti].data[at[ti]], &row[0], 32) } == 0 {
				at[ti] += sft_ktab_rec
			}
		}
		buf << row
		if buf.len > 65536 - sft_ktab_rec {
			out.write(buf) or {
				out.close()
				return err
			}
			buf.clear()
		}
	}
	if buf.len > 0 {
		out.write(buf) or {
			out.close()
			return err
		}
	}
	out.close()
	os.mv(tmp, path)!
}

fn sft_write(path string, b []u8) ! {
	tmp := path + '.tmp'
	os.write_file_array(tmp, b)!
	os.mv(tmp, path)!
}

fn sft_uv(mut e []u8, v u64) {
	mut x := v
	for x >= 0x80 {
		e << u8(x & 0x7f) | 0x80
		x >>= 7
	}
	e << u8(x)
}

fn sft_text(mut e []u8, s string) {
	sft_uv(mut e, u64(s.len))
	e << s.bytes()
}

// sft_key writes a place's store key: a `sha2-256:` key of 64 lowercase hex
// digits as 1 and the digest's 32 bytes, any other key (the empty key of a
// removed place included) as 0 and its text (store.md §6.9, Persisted).
fn sft_key(mut e []u8, k string) {
	if d := sft_digest(k) {
		e << u8(1)
		e << d
		return
	}
	e << u8(0)
	sft_text(mut e, k)
}

const sft_sha_prefix = 'sha2-256:'

fn sft_digest(k string) ?[]u8 {
	if k.len != sft_sha_prefix.len + 64 || !k.starts_with(sft_sha_prefix) {
		return none
	}
	mut out := []u8{cap: 32}
	for i := sft_sha_prefix.len; i < k.len; i += 2 {
		hi := sft_hex(k[i]) or { return none }
		lo := sft_hex(k[i + 1]) or { return none }
		out << (hi << 4) | lo
	}
	return out
}

fn sft_hex(c u8) ?u8 {
	if c >= u8(`0`) && c <= u8(`9`) {
		return c - u8(`0`)
	}
	if c >= u8(`a`) && c <= u8(`f`) {
		return c - u8(`a`) + 10
	}
	return none
}

struct SftDec {
	d []u8
mut:
	at int
}

fn (mut r SftDec) uv() !u64 {
	mut v := u64(0)
	mut sh := u32(0)
	for {
		if r.at >= r.d.len || sh > 63 {
			return error('ft.idx: truncated')
		}
		b := r.d[r.at]
		r.at++
		v |= u64(b & 0x7f) << sh
		if b & 0x80 == 0 {
			return v
		}
		sh += 7
	}
	return v
}

fn (mut r SftDec) key() !string {
	if r.at >= r.d.len {
		return error('ft.idx: truncated')
	}
	tag := r.d[r.at]
	r.at++
	if tag == 0 {
		return r.text()
	}
	if tag != 1 || r.d.len - r.at < 32 {
		return error('ft.idx: bad key')
	}
	k := sft_sha_prefix + r.d[r.at..r.at + 32].hex()
	r.at += 32
	return k
}

fn (mut r SftDec) text() !string {
	n := r.uv()!
	if n > u64(r.d.len - r.at) {
		return error('ft.idx: truncated')
	}
	s := r.d[r.at..r.at + int(n)].bytestr()
	r.at += int(n)
	return s
}

// store_ft_index_persist writes ft.idx for a file-backed, writable store
// whose Index is built — at the last close (store.md §6.9).
fn store_ft_index_persist(mut ms MemStore) {
	if ms.ft_ix == unsafe { nil } || ms.root == '' || ms.read_only {
		return
	}
	mut f := unsafe { ms.ft_ix }
	f.catch_up(ms) or { return }
	f.persist(os.join_path(ms.root, store_ft_file)) or {}
}
