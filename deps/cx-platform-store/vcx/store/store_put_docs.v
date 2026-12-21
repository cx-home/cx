@[has_globals]
module store

// store_put_docs.v — the bulk write (cx-platform-store#26 slice 1, store.md
// §6.1 `put-docs`). One call takes a sequence of documents and, optionally,
// an alias per document, and commits them as ONE commit: every item is
// validated before anything is staged, every item is staged under one #614
// flush hold, and the hold's release makes one flush (one fsync) at the
// strongest durability the call asks for. The answer is the documents'
// addresses in order.
//
// All or nothing (owner decision A = (a), 2026-10-22): a refusal while
// staging, or a failed flush, puts the in-memory state back from the
// batch's undo list — each document the batch added is removed and each
// alias it moved goes back to its previous target (or away, if it had none)
// — before the call answers the error. On disk a batch is one frame: one
// CRC-framed append to the cxpack active log, one CRC-framed `G` record in
// the file:// index (store_read_index drops a torn or mismatched frame
// whole). The per-item work that needs no store state (render, hash, parse)
// runs before the op-lock (store_put_docs_preps), as put-doc's does (#17).
import code {
	cst_atom,
	cst_refusal,
	err_boundary_refusal,
	errs_permitted_node,
	find_err_at_rest,
	is_err_value,
	mk_err,
}
import cx
import cxstore
import runtime

// a batch's bounds: past either the call refuses (CXER1100) — it is never
// split silently, since a split would not be all or nothing
const store_put_docs_max_items = 65536
const store_put_docs_max_bytes = 256 * 1024 * 1024

// cx-platform-store#26: a batch of at least store_put_docs_prep_par_min
// documents prepares them on up to store_put_docs_prep_par_cap workers, each
// taking at least half the threshold's share (store_put_docs_prep_workers)
// (8 -> 16, cx-platform-store#26: the prep is a synchronous phase of the call,
// 505 of 6,391 main-thread samples on 8 workers, w26 2M on a 28-core box)
const store_put_docs_prep_par_min = 1024
const store_put_docs_prep_par_cap = 16

struct StoreAliasUndo {
	name string
	prev string
	had  bool
}

// store_seq_items — the items of a sequence argument; a value that is not a
// sequence is a one-item batch (a one-item sequence may reach a builtin
// already unwrapped to its item).
fn store_seq_items(n cx.Node) []cx.Node {
	if n.is_element() {
		e := n.element()
		if e.name == code.seq_marker_name || e.name == '' {
			return e.items
		}
	}
	return [n]
}

// store_opt_node — the value at `key` in an opts map, as a node (a map
// literal's entry, a [map …] element's child, or an attribute).
fn store_opt_node(m cx.Node, key string) ?cx.Node {
	if m.is_map_node() {
		for e in m.map_entries() {
			if e.key_image_is(key) {
				if e.is_decl() {
					return none
				}
				return e.value
			}
		}
		return none
	}
	if m.is_element() {
		me := m.element()
		for it in me.items {
			if it.is_element() && it.element().name == key {
				ite := it.element()
				if ite.items.len == 1 {
					return ite.items[0]
				}
				return store_seq(ite.items)
			}
		}
		for a in me.attrs {
			if a.name == key {
				return cx.mk_string(cx.scalar_value_str_public(a.value))
			}
		}
	}
	return none
}

// store_err_at_item names the batch item a refusal is about (`item=<i>`,
// 0-based; `at=` is the err's source position, RULED: 1545-a).
fn store_err_at_item(n cx.Node, i int) cx.Node {
	if !n.is_element() {
		return n
	}
	e := n.element()
	mut attrs := e.attrs.clone()
	attrs << cx.Attribute{
		name:  'item'
		value: cx.sv_int(i64(i))
	}
	return cx.mk_element(cx.Element{
		...e
		attrs: attrs
	})
}

fn store_batch_refusal(msg string) cx.Node {
	return mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: put-docs ${msg}')
}

// store_put_docs_preps — each document's pure work (canonical text, address,
// parse) BEFORE the op-lock; the run computes any it was not handed.
// cx-platform-store#26: that work depends only on each document (#17 runs it
// from concurrent writers), so a large batch splits it into contiguous
// ranges, one per worker, and joins them in order — the answer is the
// one-worker answer, document by document (store_put_docs_prep_par_26_test.v).
fn store_put_docs_preps(ms &MemStore, args []cx.Node) []PutPrep {
	if args.len < 2 || ms.read_only || store_remote_active(ms) {
		return []PutPrep{}
	}
	docs := store_seq_items(args[1])
	if docs.len > store_put_docs_max_items {
		return []PutPrep{}
	}
	// cx-platform-store#99: the calling thread's prep bytes (its range, the
	// spawns and the join); each worker's range charges its own
	m0 := gc_thread_allocated()
	defer {
		store_put_alloc_add(put_alloc_prep, gc_thread_allocated() - m0)
	}
	k := store_put_docs_prep_workers(docs.len)
	if k <= 1 {
		return store_put_docs_prep_range(ms, args[0], docs, 0, docs.len)
	}
	per := (docs.len + k - 1) / k
	// cx-platform-store#99 P5: a bulk session's workers take the ranges
	// (store_put_docs_pool.v); the call starts threads only without one
	mut pool := store_put_pool_take(ms, store_put_pool_k(k) - 1)
	if pool != unsafe { nil } {
		kp := store_put_pool_k(k)
		kper := (docs.len + kp - 1) / kp
		mut nr := 0
		for w in 1 .. kp {
			lo := w * kper
			hi := if lo + kper < docs.len { lo + kper } else { docs.len }
			if lo >= hi {
				break
			}
			pool.jobs[nr] = PutPoolJob{
				kind: put_pool_prep
				ms:   ms
				args: args
				docs: docs
				lo:   lo
				hi:   hi
			}
			nr++
		}
		store_put_pool_start(mut pool, nr)
		first := store_put_docs_prep_range(ms, args[0], docs, 0, kper)
		pool.wg.wait()
		mut out := []PutPrep{cap: docs.len}
		out << first
		for w in 0 .. nr {
			r := pool.jobs[w].res
			if out.len + r.len > out.cap {
				store_put_docs_join_grows++
			}
			out << r
		}
		store_put_pool_give(mut pool, nr)
		return out
	}
	mut ths := []thread []PutPrep{cap: k - 1}
	for w in 1 .. k {
		lo := w * per
		hi := if lo + per < docs.len { lo + per } else { docs.len }
		if lo >= hi {
			break
		}
		ths << spawn store_put_docs_prep_range_w(ms, args[0], docs, lo, hi)
		store_put_docs_thread_starts++
	}
	// the caller's thread takes the first range while the workers run; the
	// ranges join into one list allocated at the batch's size
	// (cx-platform-store#26: appended onto the first range's list, it grew by
	// doubling through the join)
	first := store_put_docs_prep_range(ms, args[0], docs, 0, per)
	mut out := []PutPrep{cap: docs.len}
	out << first
	for t in ths {
		r := t.wait()
		if out.len + r.len > out.cap {
			store_put_docs_join_grows++
		}
		out << r
	}
	return out
}

// ── the batch's object graphs, on the prep workers (cx-platform-store#57) ──
// Staging a document on an object-graph store builds its graph: every element
// and leaf of its tree encoded as an object and named by its hash
// (cxstore.store_document), on the thread that holds the op-lock — 1,264 of
// the serving thread's 13,441 samples through the 1,000,000-document load
// (box-p-swg3w, store 691c668). A graph depends on its document alone, so a
// large batch builds each prepared document's graph on the prep workers, into
// a sink of its own, and staging hands the store's sink the objects it does
// not hold (ObjectSink.absorb): the sink, the roots and the order of the
// objects are the ones staging built itself (store_put_docs_graph_57_test.v).
// A document the store already holds, or one staged by another path (a
// subject document), leaves its graph unused.

// DocGraph — a prepared document's object graph: its root and its objects in
// the order its puts made them; built false = none (staging builds it)
struct DocGraph {
mut:
	built bool
	root  []u8
	sink  cxstore.ObjectSink
}

// store_adv_grows counts the acts that found ms.advances full — each one a
// reallocation and a copy of every act staged so far (cx-platform-store#26)
__global (
	store_adv_grows u64
)

// store_put_docs_join_grows counts the worker ranges that found a joined list
// full (the batch's preps, its cold reads) — each a reallocation and a copy of
// what was joined so far (cx-platform-store#26)
__global (
	store_put_docs_join_grows u64
)

// store_put_docs_thread_starts counts the threads put-docs calls started for
// their prep and cold-read ranges (cx-platform-store#99 P5: a bulk session's
// calls after its first start none; tests reset it)
__global (
	store_put_docs_thread_starts u64
)

// store_put_docs_graph_runs counts the batches whose graphs were built on the workers
__global (
	store_put_docs_graph_runs u64
)

// store_put_docs_graph_chunk — the documents whose graphs a batch builds, and
// holds, at once (cx-platform-store#60): the workers build a chunk as staging
// reaches it. Every graph of a 10,000-document batch built before the first was
// staged raised the load's peak heap, and the rows after the load on the same
// daemon carried the footprint (store_put_docs_graph_chunk_60_test.v).
const store_put_docs_graph_chunk = 2048

// store_put_docs_graph_chunks counts the chunks built; store_put_docs_graph_live_max
// is the most graphs a batch held at once (tests reset it)
__global (
	store_put_docs_graph_chunks   u64
	store_put_docs_graph_live_max int
)

// store_put_docs_graphs_due — a batch of n prepared documents builds its
// graphs on the workers: store_put_docs_prep_par_min or more, on a store that
// keeps an object graph and not the whole-document model
fn store_put_docs_graphs_due(ms &MemStore, n int) bool {
	return n >= store_put_docs_prep_par_min && store_objgraph_active(ms) && ms.model != 'document'
		&& store_put_docs_prep_workers(n) > 1
}

// store_put_docs_graphs — the graphs of a batch's prepared documents, by item,
// all at once (a caller that wants them so; the run builds its own a chunk at
// a time, store_put_docs_run_g); empty for a batch under
// store_put_docs_prep_par_min, a store that keeps no object graph, or the
// whole-document model
fn store_put_docs_graphs(ms &MemStore, preps []PutPrep) []DocGraph {
	if !store_put_docs_graphs_due(ms, preps.len) {
		return []DocGraph{}
	}
	out := store_put_docs_graphs_of(preps, 0, preps.len)
	store_put_docs_graph_runs++
	return out
}

// store_put_docs_graphs_of — the graphs of preps[lo .. hi], by item, on the
// prep workers (one thread for a range under store_put_docs_prep_par_min)
fn store_put_docs_graphs_of(preps []PutPrep, lo0 int, hi0 int) []DocGraph {
	n := hi0 - lo0
	k := store_put_docs_prep_workers(n)
	if k <= 1 {
		return store_put_docs_graph_range(preps, lo0, hi0)
	}
	per := (n + k - 1) / k
	mut ths := []thread []DocGraph{cap: k - 1}
	for w in 1 .. k {
		lo := lo0 + w * per
		hi := if lo + per < hi0 { lo + per } else { hi0 }
		if lo >= hi {
			break
		}
		ths << spawn store_put_docs_graph_range_w(preps, lo, hi)
	}
	mut out := store_put_docs_graph_range(preps, lo0, if lo0 + per < hi0 { lo0 + per } else { hi0 })
	for t in ths {
		out << t.wait()
	}
	return out
}

fn store_put_docs_graph_range(preps []PutPrep, lo int, hi int) []DocGraph {
	mut out := []DocGraph{cap: hi - lo}
	for i in lo .. hi {
		p := preps[i]
		if !p.ok || !p.parsed {
			out << DocGraph{}
			continue
		}
		mut g := DocGraph{
			built: true
		}
		g.root = cxstore.store_document(mut g.sink, p.doc(), cxstore.default_fanout)
		out << g
	}
	return out
}

// store_put_docs_prep_workers — how many workers prepare a batch of `n`
// documents: one below store_put_docs_prep_par_min, else one per
// half-threshold share of the batch, bounded by the cores and the cap
fn store_put_docs_prep_workers(n int) int {
	if n < store_put_docs_prep_par_min {
		return 1
	}
	mut k := n / (store_put_docs_prep_par_min / 2)
	cpus := runtime.nr_cpus()
	if k > cpus {
		k = cpus
	}
	if k > store_put_docs_prep_par_cap {
		k = store_put_docs_prep_par_cap
	}
	return if k < 1 { 1 } else { k }
}

fn store_put_docs_prep_range(ms &MemStore, h cx.Node, docs []cx.Node, lo int, hi int) []PutPrep {
	mut out := []PutPrep{cap: hi - lo}
	// cx-platform-store#99 (slice 1): the range owns one node-lane scratch —
	// one builder and one SHA-256 state for all its documents, their texts and
	// addresses carved from shared pointer-free blocks — and hands each
	// document itself (store_put_prep's argument list was one more allocation
	// a document). Only the answers outlive the range.
	mut sc := cx.new_node_hash_scratch()
	for i in lo .. hi {
		out << store_put_prep_doc(ms, docs[i], unsafe { docs[i..i + 1] }, sc)
	}
	return out
}

// ── the batch's cold-stack reads, on workers (cx-platform-store#26) ──────
// Staging a document asks the cold stack whether its address is there
// (store_has_root / store_docmap_has), an alias asks for its cold target
// (store_alias_read) and its stream's sealed head (store_adv_head): three
// walks of the stack's levels a row for a key no level holds, on the
// caller's thread under the op-lock (759 of put-docs' 4,194 calling-thread
// samples, w26 2M on box-2, store 691c668: cold_filter_has across the
// uncapped levels). The stack does not change while the batch holds the
// op-lock (store_flush_hold: no commit, no adopt), and the reads only read
// it, so a large batch reads them on the prep workers before staging and
// the loop takes each answer in order (ColdKnown). A hot entry still
// answers first, read live: a batch that names a key twice sees its own
// first write. A stack that keeps read counts (ColdStack.stats, the
// tests' meter) is read on the caller's thread as before.

// store_put_docs_cold_reads counts the batches whose cold reads ran on workers
__global (
	store_put_docs_cold_reads u64
)

// ColdReads — a batch's cold answers by item: docs[i] for document i's
// address, alias[i] / head[i] for its alias (names[i] != '')
struct ColdReads {
mut:
	docs  []ColdKnown
	alias []ColdKnown
	head  []ColdKnown
}

fn store_put_docs_cold_read(ms &MemStore, preps []PutPrep, names []string, mut pl PutDocsLists) ColdReads {
	n := preps.len
	if n < store_put_docs_prep_par_min || ms.cold == unsafe { nil } || ms.cold.stats != unsafe { nil } {
		return ColdReads{}
	}
	st := ms.cold
	lin := ms.lin_cold
	k := store_put_docs_prep_workers(n)
	if k <= 1 {
		return ColdReads{}
	}
	// cx-platform-store#99: each range writes its answers in place, into
	// lists at the batch's size the bulk session holds (PutDocsLists) — no
	// lists a range and no second copy at the join (cx-platform-store#26
	// joined the ranges' lists into lists allocated at the batch's size)
	store_put_docs_cold_lists(mut pl, n)
	out := &pl.cold
	per := (n + k - 1) / k
	// cx-platform-store#99 P5: the bulk session's workers, as the preps'
	mut pool := store_put_pool_take(ms, store_put_pool_k(k) - 1)
	if pool != unsafe { nil } {
		kp := store_put_pool_k(k)
		kper := (n + kp - 1) / kp
		mut nr := 0
		for w in 1 .. kp {
			lo := w * kper
			hi := if lo + kper < n { lo + kper } else { n }
			if lo >= hi {
				break
			}
			pool.jobs[nr] = PutPoolJob{
				kind:  put_pool_cold
				st:    st
				lin:   lin
				preps: preps
				names: names
				out:   out
				lo:    lo
				hi:    hi
			}
			nr++
		}
		store_put_pool_start(mut pool, nr)
		store_put_docs_cold_read_range(st, lin, preps, names, 0, kper, out)
		pool.wg.wait()
		store_put_pool_give(mut pool, nr)
		store_put_docs_cold_reads++
		return pl.cold
	}
	mut ths := []thread{cap: k - 1}
	for w in 1 .. k {
		lo := w * per
		hi := if lo + per < n { lo + per } else { n }
		if lo >= hi {
			break
		}
		ths << spawn store_put_docs_cold_read_range_w(st, lin, preps, names, lo, hi, out)
		store_put_docs_thread_starts++
	}
	store_put_docs_cold_read_range(st, lin, preps, names, 0, per, out)
	ths.wait()
	store_put_docs_cold_reads++
	return pl.cold
}

// store_put_docs_cold_read_range reads items [lo, hi) on stack `st` (and the
// lineage stack `lin`, nil for none) into out's slots [lo, hi); it reads
// nothing else of the store and writes no other slot
fn store_put_docs_cold_read_range(st &ColdStack, lin &LinStack, preps []PutPrep, names []string, lo int, hi int, out &ColdReads) {
	hi2 := if hi < preps.len { hi } else { preps.len }
	mut o := unsafe { out }
	// the alias streams' keys are built in one buffer of the range's
	// (store_feed_stream_key_in); a head read keeps no key
	mut key := []u8{cap: 64}
	for i in lo .. hi2 {
		p := preps[i]
		if p.ok && p.hash != '' {
			o.docs[i] = ColdKnown{
				st:  voidptr(st)
				hit: st.doc_has(p.hash)
			}
		}
		name := names[i]
		if name == '' {
			continue
		}
		if v := st.alias_value(name) {
			o.alias[i] = ColdKnown{
				st:  voidptr(st)
				hit: true
				val: v
			}
		} else {
			o.alias[i] = ColdKnown{
				st: voidptr(st)
			}
		}
		if lin != unsafe { nil } && !name.starts_with(grp_local_alias_prefix) {
			o.head[i] = ColdKnown{
				st:   voidptr(lin)
				head: lin.head(store_feed_stream_key_in(mut key, 'aliases', name))
			}
		}
	}
}

fn store_put_docs_run(args []cx.Node, given []PutPrep) cx.Node {
	return store_put_docs_run_g(args, given, []DocGraph{})
}

// store_put_docs_reserve makes room, in one allocation each, for `acts` more
// lineage acts and `aliases` more dirty alias names — and for the batch's
// documents and aliases in the hot tier's maps and order lists (cx-platform-store#26:
// array_ensure_cap under store_feed_append_k, 33 of the put-docs call's 618
// samples late in a 10M-row w26 write, box-p-swo4p). A list that is too small
// is replaced by a copy at the batch's size, or at twice its own when that is
// more (a store whose acts stay between commits, one not sealed at each, keeps
// the doubling's amortized copy); a list that shares its storage is left as it is.
//
// cx-platform-store#99: a columnar commit restarts the act list, the dirty
// alias names and the order lists empty, so every call allocated them again
// at the batch's size (an act is 112 bytes, two a row with aliases). A call
// on the bulk session's lists (PutDocsLists) takes back the lists the call
// before it reserved, once the store no longer holds them (store_put_docs_keep).
fn store_put_docs_reserve(mut ms MemStore, acts int, aliases int, mut pl PutDocsLists) {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	session := store_put_docs_lists_held(ms, pl)
	need := ms.advances.len + acts
	if acts > 0 && need > ms.advances.cap {
		// an act list is taken back only when no lineage drain still reads
		// acts on a worker and the lineage has a cold tier (a reader of
		// every act copies them out, store_adv_all)
		if !(session && ms.lin_drain.len == 0 && ms.lin_cold != unsafe { nil }
			&& store_put_docs_keep(mut ms.advances, mut pl.acts, need)) {
			mut a := []StoreAdvance{cap: store_reserve_cap(need, ms.advances.cap)}
			a << ms.advances
			ms.advances = a
		}
	}
	dneed := ms.alias_dirty.len + aliases
	if aliases > 0 && dneed > ms.alias_dirty.cap {
		if !(session && store_put_docs_keep(mut ms.alias_dirty, mut pl.dirty, dneed)) {
			mut d := []string{cap: store_reserve_cap(dneed, ms.alias_dirty.cap)}
			d << ms.alias_dirty
			ms.alias_dirty = d
		}
	}
	// the hot tier's maps and order lists: a columnar commit restarts them
	// empty, so a call's documents and aliases regrew each from eight slots
	// (cx-platform-store#26: map_set under store_feed_append_k,
	// store_alias_put_known and store_put_canonical_doc_g, box-p-swo4p). A map
	// is reserved to hold the batch without a rehash; a store whose hot tier
	// stays between commits only reserves what its next doubling would.
	docs := acts - aliases
	if docs > 0 {
		if store_objgraph_active(ms) {
			ms.obj_roots.reserve(u32(ms.obj_roots.len + docs))
		} else {
			ms.docs.reserve(u32(ms.docs.len + docs))
			if ms.col != unsafe { nil } {
				mut cs := ms.col
				cs.nodes.reserve(u32(cs.nodes.len + docs))
			}
		}
		if !(session && store_put_docs_keep(mut ms.doc_order, mut pl.doc_order, ms.doc_order.len + docs)) {
			store_reserve_strings(mut ms.doc_order, docs)
		}
	}
	if aliases > 0 {
		ms.aliases.reserve(u32(ms.aliases.len + aliases))
		if !(session && store_put_docs_keep(mut ms.alias_order, mut pl.alias_order, ms.alias_order.len +
			aliases)) {
			store_reserve_strings(mut ms.alias_order, aliases)
		}
		// each alias heads its own stream (aliases/<name>) and the plane's one
		// (store_alias_plane_key); a document's acts share the 'docs' stream
		ms.adv_pos.reserve(u32(ms.adv_pos.len + aliases + 2))
	}
	if session {
		// the lists this call stages into are the ones the next call takes back
		unsafe {
			pl.acts = ms.advances
			pl.dirty = ms.alias_dirty
			pl.doc_order = ms.doc_order
			pl.alias_order = ms.alias_order
		}
	}
}

// store_reserve_strings makes room for `n` more names in one allocation, at
// the batch's size or twice the list's own (store_reserve_cap).
fn store_reserve_strings(mut l []string, n int) {
	need := l.len + n
	if need > l.cap {
		mut d := []string{cap: store_reserve_cap(need, l.cap)}
		d << l
		unsafe {
			l = d // d is this call's own copy
		}
	}
}

fn store_reserve_cap(need int, cap int) int {
	return if need > 2 * cap { need } else { 2 * cap }
}

// store_put_docs_run_g — store_put_docs_run with the prepared documents'
// object graphs (store_put_docs_graphs; graphs[i] is given[i]'s, or none)
fn store_put_docs_run_g(args []cx.Node, given []PutPrep, graphs []DocGraph) cx.Node {
	if args.len < 2 {
		return store_batch_refusal('takes a store and a sequence of documents')
	}
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if ms.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
	}
	docs := store_seq_items(args[1])
	if docs.len > store_put_docs_max_items {
		return store_batch_refusal('takes at most ${store_put_docs_max_items} documents in one call (${docs.len} given); chunk the load')
	}
	// ── 1. validate every item before anything is staged ─────────────────
	if drej := store_commit_level_check(args, 2) {
		return drej
	}
	permit := args.len > 2 && errs_permitted_node(args[2])
	// cx-platform-store#99: the call's lists are the bulk session's, reused
	// (PutDocsLists); every return below hands them back cleared
	mut pl := store_put_docs_lists_take(mut ms, docs.len)
	defer {
		store_put_docs_lists_give(mut ms, mut pl)
	}
	mut names := unsafe { pl.names }
	mut any_alias := false
	if args.len > 2 {
		if an := store_opt_node(args[2], 'aliases') {
			items := store_seq_items(an)
			if items.len != docs.len {
				return store_batch_refusal('aliases: ${items.len} names for ${docs.len} documents — one name (or null) per document')
			}
			for i, it in items {
				if it.is_null() {
					continue
				}
				if it.is_scalar_node() && it.scalar_node().value.is_string() {
					names[i] = it.scalar_node().value.string_value()
					if names[i] == '' {
						return store_err_at_item(store_batch_refusal('aliases: an alias name is empty'),
							i)
					}
					any_alias = true
					continue
				}
				return store_err_at_item(store_batch_refusal('aliases: each name is a string or null'),
					i)
			}
		}
	}
	if any_alias && store_floor_declared(ms, 'linearizable-ref') {
		return cst_refusal('write', cst_atom('linearizable-ref'), ':linearizable-ref',
			'store:put-docs', store_guarantee_advert(ms), 'expect-less ref writes are last-writer-wins — this handle declared CAS-only ref advancement; use branch (fast-forward) or the expect= wire CAS',
			'')
	}
	if store_remote_active(ms) {
		return store_put_docs_remote(ms, args, docs, names, permit)
	}
	// cx-platform-store#99: the calling thread's bytes from here to the
	// return, by phase (store_put_docs_alloc.v); the rest is staging
	alloc_began := store_put_alloc_begin(mut ms)
	defer {
		store_put_alloc_end(mut ms, alloc_began)
	}
	mut preps := unsafe { pl.preps }
	mut bytes := i64(0)
	for i, d in docs {
		if !permit {
			if hit := find_err_at_rest(d) {
				return store_err_at_item(err_boundary_refusal('store document write', hit),
					i)
			}
		}
		if ms.backend == 'columnar' && ms.columnar_schema != '' {
			if v := store_columnar_schema_violation(ms, cx.Document{
				elements: [d]
			})
			{
				return store_err_at_item(v, i)
			}
		}
		if vrej := vis_put_check(ms, d) {
			return store_err_at_item(vrej, i)
		}
		// cx-platform-store#99: the prepared document goes into the list as
		// it stands — a PutPrep by value, and the copy an if-expression
		// made of it was a collected allocation a document
		if i < given.len && given[i].ok {
			preps << given[i]
		} else {
			ph := store_put_alloc_to(mut ms, put_alloc_prep)
			preps << store_put_prep(ms, 'store-put-doc', [args[0], d])
			store_put_alloc_back(mut ms, ph)
		}
		if !preps[i].ok {
			return store_err_at_item(store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: hash failed'),
				i)
		}
		bytes += i64(preps[i].canonical.len)
		if bytes > store_put_docs_max_bytes {
			return store_err_at_item(store_batch_refusal('stages at most ${store_put_docs_max_bytes} bytes in one call; chunk the load'),
				i)
		}
	}
	// ── 2. stage every item under one hold ───────────────────────────────
	store_flush_hold(mut ms)
	outermost := ms.flush_hold == 1
	held0 := ms.held_recs.len
	dirty0 := ms.flush_dirty
	// cx-platform-store#29: a local columnar table commits an outermost batch
	// as ONE part and level (store_flush_release: batch_frame), never through
	// its delta log, so the batch's D and A records would be built only to be
	// dropped at the release — about 860 bytes a row of garbage, every byte of
	// it a collector cycle's share while the batch is live. The batch marks the
	// store dirty instead; an enclosing scope (not outermost) still holds them.
	frame_commit := outermost && store_columnar_is_local(ms)
	// the batch's lineage acts stage no record texts: its release renders
	// them on a worker (store_lineage.v, store_lineage_drain_spawn)
	ms.lin_defer = frame_commit
	cph := store_put_alloc_to(mut ms, put_alloc_cold)
	cr := store_put_docs_cold_read(ms, preps, names, mut pl)
	store_put_alloc_back(mut ms, cph)
	// cx-platform-store#26: the batch's lineage acts (one a document, one an
	// alias), its dirty alias names and its undo lists are reserved once, at
	// the batch's size — every commit's seal publish leaves ms.advances empty,
	// and pushed one at a time they regrew by doubling through the call
	mut nalias := 0
	if any_alias {
		for name in names {
			if name != '' {
				nalias++
			}
		}
	}
	rsub := store_put_stage_sub(mut ms, put_stage_reserve)
	store_put_docs_reserve(mut ms, docs.len + nalias, nalias, mut pl)
	store_put_stage_back(mut ms, rsub)
	mut undo_docs := unsafe { pl.undo_docs }
	mut undo_aliases := unsafe { pl.undo_aliases }
	if undo_aliases.cap < nalias {
		undo_aliases = []StoreAliasUndo{cap: nalias}
	}
	hlsub := store_put_stage_sub(mut ms, put_stage_answer)
	mut hashes := []cx.Node{cap: docs.len}
	store_put_stage_back(mut ms, hlsub)
	mut refusal := ?cx.Node(none)
	// cx-platform-store#60: no graphs handed in — the run builds them on the
	// workers a chunk at a time (store_put_docs_graph_chunk), as it stages
	lazy_graphs := graphs.len == 0 && given.len == docs.len
		&& store_put_docs_graphs_due(ms, given.len)
	mut chunk := []DocGraph{}
	mut chunk_lo := 0
	mut chunk_hi := 0
	if lazy_graphs {
		store_put_docs_graph_runs++
	}
	for i, d in docs {
		p := preps[i]
		if subj := store_subject_attr(d) {
			present := store_doc_present(ms, p.hash)
			r := store_put_doc_subject(mut ms, d, subj, p.canonical, p.hash)
			if is_err_value(r) {
				refusal = store_err_at_item(r, i)
				break
			}
			if !present {
				undo_docs << p.hash
			}
			hashes << r
			continue
		}
		// the graph is the prepared document's only: an item the run prepared
		// itself (given[i] absent or refused) builds its own at staging
		// cx-platform-store#60: the run builds the graphs itself, a chunk of
		// the prepared documents at a time, when the caller hands it none
		if lazy_graphs && i >= chunk_hi {
			chunk_lo = i
			chunk_hi = if i + store_put_docs_graph_chunk < given.len {
				i + store_put_docs_graph_chunk
			} else {
				given.len
			}
			chunk = store_put_docs_graphs_of(given, chunk_lo, chunk_hi)
			store_put_docs_graph_chunks++
			if chunk.len > store_put_docs_graph_live_max {
				store_put_docs_graph_live_max = chunk.len
			}
		}
		gp := if lazy_graphs {
			if i < chunk_hi && given[i].ok && chunk[i - chunk_lo].built {
				unsafe { &chunk[i - chunk_lo] }
			} else {
				unsafe { &DocGraph(nil) }
			}
		} else if i < graphs.len && i < given.len && given[i].ok && graphs[i].built {
			unsafe { &graphs[i] }
		} else {
			unsafe { &DocGraph(nil) }
		}
		// cx-platform-store#99: the document goes as the prep holds it (its
		// elements; the whole Document only with a prolog or a doctype) — a
		// cx.Document local whose address is taken is moved to the heap, a
		// 290-byte collected allocation a document
		added := store_put_canonical_doc_g(mut ms, p.hash, p.canonical, p.parsed, p.elems, p.full,
			if i < cr.docs.len { cr.docs[i] } else { ColdKnown{} }, gp, frame_commit) or {
			refusal = store_err_at_item(store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}'),
				i)
			break
		}
		if added {
			usub := store_put_stage_sub(mut ms, put_stage_answer)
			undo_docs << store_kept(p.hash)
			store_put_stage_back(mut ms, usub)
			if frame_commit {
				ms.flush_dirty = true
				hsub := store_put_stage_sub(mut ms, put_stage_answer)
				hashes << store_str(p.hash)
				store_put_stage_back(mut ms, hsub)
				continue
			}
			store_append(mut ms, store_doc_record(p.hash, p.canonical)) or {
				refusal = store_persist_err(ms, err.msg())
				break
			}
		}
		hashes << store_str(p.hash)
	}
	// cx-platform-store#26: every document of the batch is staged — a large
	// batch that commits as one part and level starts its part writer here,
	// while its aliases stage (store_columnar_parts_early); nothing below
	// touches the hot documents until the commit takes the parts, or the
	// refusal and failure arms drop them
	if refusal == none && frame_commit && any_alias && docs.len >= store_put_docs_prep_par_min {
		$if cxstore_columnar ? {
			eph := store_put_alloc_to(mut ms, put_alloc_commit)
			store_columnar_parts_early(mut ms)
			store_put_alloc_back(mut ms, eph)
		}
	}
	if refusal == none {
		for i, name in names {
			if name == '' {
				continue
			}
			target := preps[i].hash
			if name.starts_with('computation/') {
				if r := store_computation_admission_check(ms, name, target) {
					refusal = store_err_at_item(r, i)
					break
				}
			}
			// one lookup a name: the undo list's previous target and the
			// put's cold-position check come from the same read
			// (cx-platform-store#99: read without an option, which was a
			// collected allocation an alias)
			rdsub := store_put_stage_sub(mut ms, put_stage_alias_read)
			prev, had, in_cold := store_alias_read_kv(ms, name, if i < cr.alias.len {
				cr.alias[i]
			} else {
				store_no_known
			})
			undo_aliases << StoreAliasUndo{
				name: name
				prev: prev
				had:  had
			}
			store_put_stage_back(mut ms, rdsub)
			store_alias_set_batch_k(mut ms, name, target, in_cold, if i < cr.head.len {
				cr.head[i]
			} else {
				ColdKnown{}
			}, frame_commit)
			if frame_commit {
				ms.flush_dirty = true
				continue
			}
			store_append(mut ms, store_alias_record(name, target)) or {
				refusal = store_persist_err(ms, err.msg())
				break
			}
		}
	}
	if r := refusal {
		$if cxstore_columnar ? {
			store_columnar_parts_early_drop(mut ms)
		}
		store_put_docs_undo(mut ms, undo_docs, undo_aliases)
		ms.lin_defer = false
		// the batch's staged records never reach the disk; an enclosing
		// scope's records stay
		if ms.held_recs.len > held0 {
			ms.held_recs = ms.held_recs[..held0].clone()
		}
		if outermost && !dirty0 && ms.held_recs.len == 0 {
			ms.flush_dirty = false
		}
		store_flush_release(mut ms) or {}
		return r
	}
	// ── 3. flush once, at the strongest level the call asks for ──────────
	if lvl := store_commit_level_opt(args, 2) {
		store_note_commit_level(mut ms, lvl)
	}
	ms.batch_frame = outermost && (ms.backend == 'file' || store_columnar_is_local(ms))
	ms.lin_defer = false
	fph := store_put_alloc_to(mut ms, put_alloc_commit)
	store_flush_release(mut ms) or {
		store_put_alloc_back(mut ms, fph)
		ms.batch_frame = false
		// ── 4. a failed flush puts the in-memory state back ──────────────
		$if cxstore_columnar ? {
			store_columnar_parts_early_drop(mut ms)
		}
		store_lock_enter(mut ms)
		store_put_docs_undo(mut ms, undo_docs, undo_aliases)
		store_lock_exit(mut ms)
		return store_persist_err(ms, err.msg())
	}
	store_put_alloc_back(mut ms, fph)
	ms.batch_frame = false
	return store_seq(hashes)
}

// store_put_docs_remote — put-docs on a cx-store(+xsp|+grpc):// client: ONE
// `docs-put` request (xsp_store_profile.md §4.1); the daemon validates every
// item and commits the batch on its mount, all or nothing, and its refusal
// comes back VERBATIM (the item's own code and item=). A byte-source remote
// has no store service to ask (CXER5012, as set-alias).
fn store_put_docs_remote(ms &MemStore, args []cx.Node, docs []cx.Node, names []string, permit bool) cx.Node {
	owc := store_objwire_client(ms) or {
		return mk_err('cx-err:CXER5012',
			'E_XSP_STORE_UNSUPPORTED: put-docs — this remote is a byte source with no store service; a batch is a store write')
	}
	durability := if args.len > 2 { jrn_map_get(args[2], 'durability') or { '' } } else { '' }
	st, top, tok := owc.docs_put(docs, names, durability, if permit { ':permit' } else { '' })
	if !tok {
		// the transport fault the exchange named rides after the url (cx-platform-store#139:
		// a bare 'docs-put on <url>' could not say a closed connection from a reply timeout)
		mut detail := ''
		if top.is_element() {
			detail = sw_attr(top.element(), 'message').all_after('E_STORE_BACKEND_UNREACHABLE: ')
		}
		tail := if detail != '' { ': ${detail}' } else { '' }
		return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: docs-put on ${ms.url}${tail}')
	}
	if is_err_value(top) {
		return top
	}
	if st == 200 && top.is_element() && top.element().name == 'docs-put-result' {
		mut hashes := []cx.Node{cap: docs.len}
		for it in top.element().items {
			if it.is_element() && it.element().name == 'd' {
				hashes << store_str(sw_attr(it.element(), 'hash'))
			}
		}
		if hashes.len == docs.len {
			return store_seq(hashes)
		}
	}
	return match st {
		401, 403 { mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: docs-put on ${ms.url} (status ${st})') }
		429 { mk_err('cx-err:CXER1132', 'E_STORE_RATE_LIMITED: docs-put on ${ms.url}') }
		else { mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: docs-put on ${ms.url} (status ${st})') }
	}
}

// store_put_docs_undo applies a batch's undo list, newest first: each alias
// it moved goes back to its previous target (or away), each document it
// added is removed. The feed records the retractions (an honest history: the
// batch's acts, then their undoing); nothing is appended to the durable
// index — the batch never reached it.
fn store_put_docs_undo(mut ms MemStore, docs []string, aliases []StoreAliasUndo) {
	for k := aliases.len - 1; k >= 0; k-- {
		u := aliases[k]
		if u.had {
			store_alias_set_local(mut ms, u.name, u.prev)
		} else {
			store_alias_delete_local(mut ms, u.name)
		}
	}
	for k := docs.len - 1; k >= 0; k-- {
		store_delete_local(mut ms, docs[k])
	}
}

// store_batch_frame wraps a batch's file:// index records in ONE `G` record:
// `G\t<payload bytes>\t<crc32 hex>\n<payload>\n`. Replay applies the payload
// only when it is whole and its CRC matches, so a batch torn by a crash is
// dropped whole (store_read_index).
fn store_batch_frame(recs string) string {
	return 'G\t${recs.len}\t${cxstore.crc32_ieee(recs.bytes()):08x}\n${recs}\n'
}

fn store_batch_frame_ok(payload string, crc string) bool {
	return '${cxstore.crc32_ieee(payload.bytes()):08x}' == crc
}
