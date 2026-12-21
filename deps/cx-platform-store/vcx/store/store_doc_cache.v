module store

import code
import cx

// store_doc_cache.v — store.md §6.5d (cx-platform-store#93): the decoded-document cache.
//
// A scan (a path query, `$store:source`, so a comprehension's generator and a SQL FROM)
// decodes every document it visits: the object graph's nodes are rebuilt (or a document's
// text parsed) for each document, every statement. On the SQL bar's statements that decode
// was ~45 % of the listener's time and the join source's read another ~33 % (profile
// store-write-v j93s10k). A document's key is its content hash, so the node a hash decodes
// to never changes: a store opened with `doc-cache=N` keeps up to N decoded documents by
// hash and a scan reads a cached one instead of decoding it again. Nothing is invalidated
// — a put adds a new hash, a delete removes the hash from the visit — but for one write: a
// refs-set that replaces a live key's root (a ref advance) drops that key's node and the kept
// sources (store_root_replaced, cx-platform-store#111). A node is a value no reader changes
// (the name index's leaf projection shares its nodes the same way).
// Past N documents nothing more is kept (the first N decoded stay); 0 keeps none.

@[heap]
struct DocCache {
mut:
	cap    int
	nodes  map[string]cx.Node
	hits   int
	misses int
	// a planar query's sources by path: the documents' keys in order when read, and the value
	srcs       map[string]DocCacheSrc
	src_hits   int
	src_misses int
}

// DocCacheSrc: a source's value and the store's document set when it was read — the
// cold stack (a stack's documents are fixed for its life: a checkpoint or an adopt makes a
// new one; held here, so its address is not reused), the cold documents deleted since, and
// the hot documents in order: exactly what store_root_keys visits.
struct DocCacheSrc {
	cold &ColdStack = unsafe { nil }
	dead []string
	hot  []string
	gen  u64 // ms.root_gen when read (cx-platform-store#111)
	val  cx.Node
}

// DocSet is the store's document set as store_root_keys reads it, without listing the cold keys
struct DocSet {
	cold &ColdStack = unsafe { nil }
	dead []string
	hot  []string
	// ms.root_gen: a live key's root replaced since is another set on the same keys
	// (cx-platform-store#111)
	gen u64
}

fn (a DocSet) same(e DocCacheSrc) bool {
	return voidptr(a.cold) == voidptr(e.cold) && a.gen == e.gen && a.dead == e.dead
		&& a.hot == e.hot
}

const doc_cache_max_srcs = 16

// store_doc_cache_apply sets the cache for the store an open just answered (the open-opt
// and the daemon mount share it). `n` is the opt's value: a whole number of documents
// (0 or '': none); anything else refuses the open by name (CXER0108).
fn store_doc_cache_apply(handle cx.Node, n string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	t := n.trim_space()
	if t == '' {
		return none
	}
	if !t.bytes().all(it >= `0` && it <= `9`) || t.len > 10 {
		return code.mk_err('cx-err:CXER0108', 'E_ARG: doc-cache: a whole number of documents — got `${n}`')
	}
	c := t.int()
	if c <= 0 {
		ms.doc_cache = unsafe { nil }
		return none
	}
	if ms.doc_cache == unsafe { nil } {
		ms.doc_cache = &DocCache{
			cap: c
		}
	} else {
		mut dc := unsafe { ms.doc_cache }
		dc.cap = c
	}
	return none
}

// store_doc_node_read is store_doc_node through the store's cache when it keeps one —
// the read of a scan's visit.
fn store_doc_node_read(ms &MemStore, hash string) !cx.Node {
	if ms.doc_cache == unsafe { nil } {
		return store_doc_node(ms, hash)
	}
	mut m := unsafe { ms }
	mut dc := unsafe { ms.doc_cache }
	store_lock_enter(mut m)
	if n := dc.nodes[hash] {
		dc.hits++
		store_lock_exit(mut m)
		return n
	}
	gen := ms.root_gen
	store_lock_exit(mut m)
	n := store_doc_node(ms, hash)!
	store_lock_enter(mut m)
	dc.misses++
	// a root replaced during the decode: the node may be the old one, keep nothing (#111)
	if dc.nodes.len < dc.cap && ms.root_gen == gen {
		dc.nodes[hash] = n
	}
	store_lock_exit(mut m)
	return n
}

// store_doc_set reads the store's document set (copies: the live order grows)
fn store_doc_set(ms &MemStore) DocSet {
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	mut dead := []string{}
	if ms.cold != unsafe { nil } {
		for k, _ in ms.cold_dead {
			dead << k
		}
		dead.sort()
	}
	d := DocSet{
		cold: ms.cold
		dead: dead
		hot:  ms.doc_order.clone()
		gen:  ms.root_gen
	}
	store_lock_exit(mut m)
	return d
}

// store_source_cached is `[$store:source h PATH]` for a planar query's generator
// (store_join_hoist): with doc-cache, the source a statement before it read is answered again
// when the store holds the same documents in the same order (store_doc_set: the same cold
// stack, the same deleted cold keys, the same hot keys) — content-addressed keys, so the same
// rows — as a NEW sequence value over the same items (the evaluator keys a join's hash
// by the source value's address and clause position, not its condition: a shared value could
// answer another statement's condition, cx-core-code#326). The set is read before and after
// the read; a write between them keeps nothing. Without doc-cache, on a remote, columnar or
// placed store, it is store_source.
fn store_source_cached(hv cx.Node, path string) ?cx.Node {
	ms := store_for_guard(hv) or { return store_source([hv, store_str(path)]) }
	if ms.doc_cache == unsafe { nil } || store_remote_active(ms) || ms.backend == 'columnar'
		|| ms.placed {
		return store_source([hv, store_str(path)])
	}
	mut dc := unsafe { ms.doc_cache }
	mut m := unsafe { ms }
	k0 := store_doc_set(ms)
	store_lock_enter(mut m)
	if e := dc.srcs[path] {
		if k0.same(e) {
			dc.src_hits++
			store_lock_exit(mut m)
			return store_seq(e.val.element().items)
		}
	}
	store_lock_exit(mut m)
	v := store_source([hv, store_str(path)])?
	if code.is_err_value(v) || !v.is_element() || v.element().name != code.seq_marker_name {
		return v
	}
	k1 := store_doc_set(ms)
	store_lock_enter(mut m)
	dc.src_misses++
	if k1.same_set(k0) {
		if path !in dc.srcs && dc.srcs.len >= doc_cache_max_srcs {
			dc.srcs = map[string]DocCacheSrc{}
		}
		dc.srcs[path] = DocCacheSrc{
			cold: k1.cold
			dead: k1.dead
			hot:  k1.hot
			gen:  k1.gen
			val:  v
		}
	}
	store_lock_exit(mut m)
	return v
}
