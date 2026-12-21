@[has_globals]
module store

// ── a put-docs call's working lists, held by the bulk session (cx-platform-store#99) ──
// A put-docs call of n documents built, every call, the lists it works
// through: the items' alias names, its prepared documents, the cold stack's
// answers (each worker range's, then the same answers joined into lists at
// the batch's size), the documents and aliases its undo would take back.
// About 400 bytes a document of collected memory, handed to the collector
// inside the call. A local columnar table's bulk session (its first
// put-docs call to its last close, store_bulk_gc_hold) holds them instead,
// one batch's worth, and each call reuses them: the cold ranges write their
// answers into the session's lists in place, the run fills the rest. A call
// that finds them in use (a put-docs nested in another's scope) or a store
// with no bulk session works on lists of its own, as before. The lists keep
// nothing of a call after it returns (store_put_docs_lists_give clears the
// slots the call filled), so a batch's documents are not held live by the
// next one's buffers.

@[heap]
struct PutDocsLists {
mut:
	busy         bool
	names        []string
	preps        []PutPrep
	cold         ColdReads
	undo_docs    []string
	undo_aliases []StoreAliasUndo
	key          []u8 // a stream key built in place (store_feed_stream_key_in)
	// the store's lists the last call staged into (store_put_docs_reserve):
	// its acts, dirty alias names and order lists, which a columnar commit
	// replaces with empty ones; the next call takes them back
	acts        []StoreAdvance
	dirty       []string
	doc_order   []string
	alias_order []string
}

// store_put_docs_lists_take — the lists a call of `n` documents works on:
// the bulk session's (taken until store_put_docs_lists_give) when the store
// has one and they are free, else lists of the call's own. The names come
// back `n` long and empty, every other list empty.
fn store_put_docs_lists_take(mut ms MemStore, n int) &PutDocsLists {
	if n >= store_put_docs_prep_par_min && store_columnar_is_local(ms) {
		if ms.put_lists == unsafe { nil } {
			ms.put_lists = &PutDocsLists{}
		}
		mut pl := ms.put_lists
		if !pl.busy {
			pl.busy = true
			store_put_docs_lists_size(mut pl, n)
			store_put_docs_lists_taken++
			return pl
		}
	}
	return &PutDocsLists{
		names:     []string{len: n}
		preps:     []PutPrep{cap: n}
		undo_docs: []string{cap: n}
	}
}

// store_put_docs_lists_size makes the session's lists ready for `n`
// documents: room grows to the batch (never shrinks); the names are `n` empty slots
fn store_put_docs_lists_size(mut pl PutDocsLists, n int) {
	if pl.names.cap < n {
		pl.names = []string{len: n}
	} else {
		unsafe { pl.names.grow_len(-pl.names.len) }
		for _ in 0 .. n {
			pl.names << ''
		}
	}
	if pl.preps.cap < n {
		pl.preps = []PutPrep{cap: n}
	}
	if pl.undo_docs.cap < n {
		pl.undo_docs = []string{cap: n}
	}
	if pl.undo_aliases.cap < n {
		pl.undo_aliases = []StoreAliasUndo{cap: n}
	}
}

// store_put_docs_lists_give hands the session's lists back: every slot is
// cleared (the run fills them through copies of the lists' headers, so the
// whole room is: no string or document of the call stays reachable through
// them) and each list is empty again. A call's own lists are left to the
// collector.
fn store_put_docs_lists_give(mut ms MemStore, mut pl PutDocsLists) {
	if !pl.busy || voidptr(ms.put_lists) != voidptr(pl) {
		return
	}
	store_list_wipe(mut pl.names)
	store_list_wipe(mut pl.preps)
	store_list_wipe(mut pl.undo_docs)
	store_list_wipe(mut pl.undo_aliases)
	store_list_wipe(mut pl.cold.docs)
	store_list_wipe(mut pl.cold.alias)
	store_list_wipe(mut pl.cold.head)
	// the store's lists the call staged into, once a commit replaced them,
	// hold nothing of the call either
	store_put_docs_unkeep(mut pl.acts, ms.advances)
	store_put_docs_unkeep(mut pl.dirty, ms.alias_dirty)
	store_put_docs_unkeep(mut pl.doc_order, ms.doc_order)
	store_put_docs_unkeep(mut pl.alias_order, ms.alias_order)
	pl.busy = false
}

// store_put_docs_unkeep zeroes `keep` when the store's list `l` is another one
fn store_put_docs_unkeep[T](mut keep []T, l []T) {
	if keep.data != unsafe { nil } && keep.data != l.data {
		store_list_wipe(mut keep)
	}
}

// store_list_wipe zeroes a list's whole room and empties it
fn store_list_wipe[T](mut a []T) {
	if a.cap > 0 && a.data != unsafe { nil } {
		unsafe { vmemset(a.data, 0, a.cap * int(sizeof(T))) }
	}
	// the length only: clear() lets go of a buffer a slice was ever taken
	// of (a part range of the order list, a lineage drain's acts), and the
	// next call would allocate the list again
	unsafe { a.grow_len(-a.len) }
}

// store_put_docs_cold_lists — `pl`'s cold answer lists, `n` long and zeroed
// (no answer read), for the ranges to write in place
fn store_put_docs_cold_lists(mut pl PutDocsLists, n int) {
	if pl.cold.docs.cap < n {
		pl.cold = ColdReads{
			docs:  []ColdKnown{len: n}
			alias: []ColdKnown{len: n}
			head:  []ColdKnown{len: n}
		}
		return
	}
	store_list_wipe(mut pl.cold.docs)
	store_list_wipe(mut pl.cold.alias)
	store_list_wipe(mut pl.cold.head)
	unsafe {
		pl.cold.docs.grow_len(n)
		pl.cold.alias.grow_len(n)
		pl.cold.head.grow_len(n)
	}
}

// store_put_docs_lists_held — `pl` is the bulk session's lists, taken by this call
fn store_put_docs_lists_held(ms &MemStore, pl &PutDocsLists) bool {
	return pl.busy && voidptr(ms.put_lists) == voidptr(pl)
}

// store_put_docs_keep — the store's list `l`, empty and too small for
// `need`, takes back `keep`, the list the call before staged into, when the
// store no longer holds it (`l` is not it: a commit replaced it). `keep`'s
// slots are zeroed first; true when `l` is `keep` now.
fn store_put_docs_keep[T](mut l []T, mut keep []T, need int) bool {
	if l.len != 0 || keep.cap < need || keep.data == unsafe { nil } || keep.data == l.data {
		return false
	}
	store_list_wipe(mut keep)
	unsafe {
		l = keep
	}
	store_put_docs_lists_kept++
	return true
}

// store_put_docs_lists_kept counts the store lists a call took back from the
// call before it (store_put_docs_keep; tests read it)
__global (
	store_put_docs_lists_kept u64
)

// store_no_root / store_no_known — an act's empty root and an answer not
// read ahead, made once (cx-platform-store#99: built at each act, they were
// collected allocations a document)
const store_no_root = []u8{}
const store_no_known = ColdKnown{}

// store_alias_read_kv — store_alias_read_k without the option: the alias's
// target ('' and false for none), whether it has one, and whether the cold
// tier holds it live
fn store_alias_read_kv(ms &MemStore, name string, k ColdKnown) (string, bool, bool) {
	if name in ms.aliases {
		return ms.aliases[name], true, false
	}
	if ms.cold != unsafe { nil } && name !in ms.cold_alias_dead {
		if store_cold_known_on(k, voidptr(ms.cold)) {
			return k.val, k.hit, k.hit
		}
		if v := ms.cold.alias_value(name) {
			return v, true, true
		}
	}
	return '', false, false
}

// store_put_docs_lists_taken counts the calls that worked on a bulk
// session's lists (tests read it)
__global (
	store_put_docs_lists_taken u64
)

// store_feed_stream_key_in — store_feed_stream_key built into `buf` in place:
// the answer is a view of `buf`, valid until `buf` is next written. A caller
// that keeps the key (a map insert clones it) keeps a copy of its own.
fn store_feed_stream_key_in(mut buf []u8, plane string, name string) string {
	if plane == 'docs' {
		return 'docs'
	}
	buf.clear()
	unsafe {
		buf.push_many(plane.str, plane.len)
		buf << `/`
		buf.push_many(name.str, name.len)
		return tos(&u8(buf.data), buf.len)
	}
}

// store_kept answers `s` itself. V copies a string variable or field pushed
// onto a list (`l << s` is `l << s.clone()`), not a call's answer:
// `l << store_kept(s)` keeps the string as it stands. A put-docs batch on a
// local columnar table pushes its own addresses and alias names this way
// (cx-platform-store#99: four copies a document and alias, ~200 bytes) —
// the undo list is cleared at the call's end and the order and dirty lists at
// the commit, and the hot maps keep keys of their own.
@[inline]
fn store_kept(s string) string {
	return s
}

// store_alias_set_batch_k — store_alias_set_local_known_k for a put-docs
// batch: the alias's put, its dirty mark and its act, the name pushed onto the
// order and dirty lists as it stands when `kept` (store_kept; a local columnar
// table's batch, whose commit empties both lists)
fn store_alias_set_batch_k(mut ms MemStore, name string, hash string, in_cold bool, hk ColdKnown, kept bool) {
	if !kept {
		store_alias_set_local_known_k(mut ms, name, hash, in_cold, hk)
		return
	}
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	ksub := store_put_stage_sub(mut ms, put_stage_keys)
	// store_alias_put_known, the order list keeping the name itself
	if name !in ms.aliases && !in_cold {
		ms.alias_order << store_kept(name)
	}
	ms.aliases[name] = hash
	ms.alias_dirty << store_kept(name)
	store_put_stage_back(mut ms, ksub)
	asub := store_put_stage_sub(mut ms, put_stage_acts)
	store_feed_append_k(mut ms, 'aliases', 'advance', name, hash, store_no_root, hk)
	store_put_stage_back(mut ms, asub)
}
