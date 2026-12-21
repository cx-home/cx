module store

// store_refs.v — the refs layer's one access path (cx-platform-store#15).
//
// A store's refs are doc-roots (store key → document-root object), the doc
// order, aliases and their order. They live in two tiers: the HOT tier —
// the in-memory maps (obj_roots, doc_order, blob_kind, aliases,
// alias_order) — and, on a cxpack store opened from a CXREFS03 checkpoint,
// the COLD tier: the mapped images (ms.cold, a ColdStack: the base and the
// levels above it, store_refs_cold.v), read in place. Every reader and writer of the refs goes through these functions,
// so the cold tier is invisible above them. Without a cold image (every
// other substrate, and a cxpack store before its first checkpoint) they are
// the plain map operations they replace.
//
// Invariants with a cold image:
//   - a cold doc removed since the checkpoint is in cold_dead; a removed
//     cold doc put again is a HOT doc (it re-enters at the end of the order,
//     as any re-put does) and stays dead in the cold tier;
//   - an alias in `aliases` that is NOT in `alias_order` overrides a live
//     cold alias of that name in place (its position is the cold one); a
//     removed cold alias is in cold_alias_dead, and set again it is a hot
//     alias at the end of the order;
//   - doc count = cold live + hot; alias count = cold live + alias_order.len.

// store_root answers the document-root object of `key`. A local columnar
// table's cold records point at part rows, not objects (cx-platform-store#26
// slice 3): it has no document root, as no docs-map store has.
fn store_root(ms &MemStore, key string) ?[]u8 {
	if r := ms.obj_roots[key] {
		return r
	}
	if ms.cold != unsafe { nil } && key !in ms.cold_dead && ms.col == unsafe { nil } {
		if store_cold_memo_on(ms) {
			if d := ms.cold_memo.docs[key] {
				return d.root
			}
			if key in ms.cold_memo.nodoc {
				return none
			}
		}
		return ms.cold.doc_root(key)
	}
	return none
}

// ColdMemo — what a stream's first touch read of the store's cold stack with
// the op-lock let go (jrn_first_touch_warm, cx-private#2037 W2): its head
// alias's target, and that doc's root and kind. On a store of 10 M streams
// whose stack keeps 136 levels an append read its head alias through the
// stack six to ten times under the op-lock — the first touch, the head load,
// two head refreshes, the alias's put — each a probe of every level's filter
// and a search of one: the lock was busy 91 % of the time, ~475 us an append.
// The answers stand while the stack they were read on is the store's (a stack
// is never changed, only replaced — ColdKnown's rule); what the store holds
// above the stack (a hot alias or root, the dropped sets) is asked first, as
// before. At cold_memo_cap answers the memo starts afresh: it serves the
// appends in flight, not the store's history.
@[heap]
struct ColdMemo {
mut:
	st    &ColdStack = unsafe { nil }
	alias map[string]string
	docs  map[string]ColdMemoDoc
	// P7X C4 (CX_2037_ULMEMO): names with no live alias and doc keys with no
	// live record on `st`, read off the lock (ColdPre)
	noalias map[string]bool
	nodoc   map[string]bool
}

struct ColdMemoDoc {
	root []u8
	blob bool
}

const cold_memo_cap = 4096

@[inline]
fn store_cold_memo_on(ms &MemStore) bool {
	return ms.cold_memo != unsafe { nil } && voidptr(ms.cold_memo.st) == voidptr(ms.cold)
}

fn cold_memo_len(ms &MemStore) int {
	return if ms.cold_memo == unsafe { nil } { 0 } else { ms.cold_memo.alias.len }
}

// store_cold_memo_put keeps one first touch's answers, read on stack `st`:
// alias `name` names `target`, whose root is `root` (empty: not read). Under
// the op-lock. Nothing is kept of a stack that is no longer the store's.
fn store_cold_memo_put(mut ms MemStore, st &ColdStack, name string, target string, root []u8, blob bool) {
	if ms.cold == unsafe { nil } || voidptr(ms.cold) != voidptr(st) {
		return
	}
	store_cold_memo_ready(mut ms, st)
	ms.cold_memo.alias[name] = target
	if root.len > 0 {
		ms.cold_memo.docs[target] = ColdMemoDoc{
			root: root.clone()
			blob: blob
		}
	}
}

// store_cold_memo_ready — the store's memo, for stack `st` (the store's), with
// room: a memo of another stack, or one at cold_memo_cap answers, starts afresh
fn store_cold_memo_ready(mut ms MemStore, st &ColdStack) {
	if !store_cold_memo_on(ms) || ms.cold_memo.alias.len + ms.cold_memo.noalias.len +
		ms.cold_memo.nodoc.len >= cold_memo_cap {
		ms.cold_memo = &ColdMemo{
			st: unsafe { st }
		}
	}
}

// store_cold_memo_absent keeps that stack `st` holds no live alias `name` /
// no live record of doc `key` ('' = not asked). Under the op-lock.
fn store_cold_memo_absent(mut ms MemStore, st &ColdStack, name string, key string) {
	if ms.cold == unsafe { nil } || voidptr(ms.cold) != voidptr(st) {
		return
	}
	store_cold_memo_ready(mut ms, st)
	if name != '' {
		ms.cold_memo.noalias[name] = true
	}
	if key != '' {
		ms.cold_memo.nodoc[key] = true
	}
}

// store_has_root answers whether `key` is a live doc of the refs layer.
fn store_has_root(ms &MemStore, key string) bool {
	return store_has_root_k(ms, key, ColdKnown{})
}

// ColdKnown — one key's cold-stack answer read ahead of its use
// (cx-platform-store#26): a put-docs batch reads its documents' and aliases'
// cold answers on workers under its hold (store_put_docs_cold_read), so the
// staging loop on the caller's thread does not walk the stack's levels once a
// key. `st` is the stack the answer was read on; the answer stands only while
// that stack is still the store's (store_cold_known_on), else the key is read
// again. A zero ColdKnown is "not read".
struct ColdKnown {
	st   voidptr // the &ColdStack (or &LinStack) the answer was read on
	hit  bool
	val  string // an alias's cold target
	head i64    // a lineage stream's sealed head
}

// store_cold_known_on — `k` was read on stack `st` (non-nil): the answer stands
@[inline]
fn store_cold_known_on(k ColdKnown, st voidptr) bool {
	return k.st != unsafe { nil } && k.st == st
}

// store_cold_doc_has_k — ms.cold.doc_has(key), or the answer read ahead on
// the same stack
fn store_cold_doc_has_k(ms &MemStore, key string, k ColdKnown) bool {
	if store_cold_known_on(k, voidptr(ms.cold)) {
		return k.hit
	}
	if store_cold_memo_on(ms) {
		if key in ms.cold_memo.docs {
			return true
		}
		if key in ms.cold_memo.nodoc {
			return false
		}
	}
	return ms.cold.doc_has(key)
}

fn store_has_root_k(ms &MemStore, key string, k ColdKnown) bool {
	if key in ms.obj_roots {
		return true
	}
	if ms.cold != unsafe { nil } && key !in ms.cold_dead {
		return store_cold_doc_has_k(ms, key, k)
	}
	return false
}

// store_root_is_blob answers whether `key` is stored under the opaque
// identity rule (F1').
fn store_root_is_blob(ms &MemStore, key string) bool {
	if key in ms.obj_roots {
		return key in ms.blob_kind
	}
	if ms.cold != unsafe { nil } && key !in ms.cold_dead {
		if store_cold_memo_on(ms) {
			if d := ms.cold_memo.docs[key] {
				return d.blob
			}
		}
		live, blob := ms.cold.doc_blob(key)
		if live {
			return blob
		}
	}
	return key in ms.blob_kind
}

// store_root_put records `key` → `root`. A new key joins the end of the
// order and the call answers true. A live key keeps its place and answers
// false; with `overwrite` its root is replaced (a replay's later record, a
// ref advance) — for a cold key as an override in the hot map that is not
// in doc_order (its position stays the cold one).
fn store_root_put(mut ms MemStore, key string, root []u8, blob bool, overwrite bool) bool {
	if key in ms.obj_roots {
		if overwrite {
			if ms.obj_roots[key] or { []u8{} } != root {
				ms.doc_over_dirty << key // cx-platform-store#20
				store_root_replaced(mut ms, key)
			}
			ms.obj_roots[key] = root
		}
		if blob {
			ms.blob_kind[key] = true
		}
		return false
	}
	if ms.cold != unsafe { nil } && key !in ms.cold_dead && ms.cold.doc_has(key) {
		if overwrite {
			if ms.cold.doc_root(key) or { []u8{} } != root {
				ms.doc_over_dirty << key // cx-platform-store#20
				store_root_replaced(mut ms, key)
			}
			ms.obj_roots[key] = root
			if blob {
				ms.blob_kind[key] = true
			}
		}
		return false
	}
	ms.obj_roots[key] = root
	ms.doc_order << key
	if blob {
		ms.blob_kind[key] = true
	}
	return true
}

// store_root_replaced is told that a live key's root is replaced by another (store_root_put's
// two overwrite branches, only when the root differs): the document at the key changed in
// place, which no state kept for the keys alone can see (cx-platform-store#111). The set's
// count moves (DocSet.gen: the summary, every kept list and doc-cache source miss, and a
// visit or a source read in flight across it keeps nothing); the standing visit is dropped
// and the order moved (store_order_moved), so the next statement visits every document once;
// the key's decoded node and the follow memo are dropped. A put, a delete, a checkpoint and
// the same root set again do not come here.
fn store_root_replaced(mut ms MemStore, key string) {
	ms.root_gen++
	store_order_moved(mut ms)
	ms.col_stand = unsafe { nil }
	if ms.doc_cache != unsafe { nil } {
		mut dc := unsafe { ms.doc_cache }
		dc.nodes.delete(key)
	}
	if ms.doc_memo_key == key {
		ms.doc_memo_key = ''
	}
	// the indexes rebuild at their next read (cx-platform-store#117)
	store_ft_index_replaced(mut ms, key)
	store_range_replaced(mut ms, key)
	store_name_index_replaced(mut ms, key)
	store_spatial_replaced(mut ms, key)
	store_triple_replaced(mut ms, key)
}

// store_view_replaced — a read view swapped in (store_swap_read_view, a read-only handle's
// head-fresh reopen) may hold any key at another root: the same keys in the same order are
// not the same documents. What store_root_replaced drops for one key is dropped for every
// key: the DocSet-kept state (root_gen), the standing visit, every doc-cache node, the
// memo, and the five indexes rebuild at their next read (cx-platform-store#111 S5).
fn store_view_replaced(mut ms MemStore) {
	ms.root_gen++
	ms.col_stand = unsafe { nil }
	if ms.doc_cache != unsafe { nil } {
		mut dc := unsafe { ms.doc_cache }
		dc.nodes.clear()
	}
	ms.doc_memo_key = ''
	store_ft_index_replaced(mut ms, '')
	store_range_replaced(mut ms, '')
	store_name_index_replaced(mut ms, '')
	store_spatial_replaced(mut ms, '')
	store_triple_replaced(mut ms, '')
}

// store_root_insert_new records a key the caller has just found absent
// (store_has_root false, under the op-lock): store_root_put's own presence
// checks — a second walk of the cold stack — are skipped (cx-platform-store#17).
fn store_root_insert_new(mut ms MemStore, key string, root []u8, blob bool) {
	ms.obj_roots[key] = root
	ms.doc_order << key
	if blob {
		ms.blob_kind[key] = true
	}
}

// store_root_delete removes `key` from the refs layer; true iff it was live.
// Removing below the #603 scan cursor keeps the cursor aligned.
fn store_root_delete(mut ms MemStore, key string) bool {
	gone := store_root_delete_in(mut ms, key)
	if gone {
		ms.doc_removed << key // cx-platform-store#21: its T leads the next delta
		store_ft_index_deleted(mut ms, key) // store.md §6.9
	}
	return gone
}

fn store_root_delete_in(mut ms MemStore, key string) bool {
	if ms.col_stand == unsafe { nil } {
		return store_root_delete_in0(mut ms, key)
	}
	// the standing visit follows the delete (cx-platform-store#109 slice D)
	d := store_col_stand_deleting(mut ms, key) or { return store_root_delete_in0(mut ms, key) }
	gone := store_root_delete_in0(mut ms, key)
	store_col_stand_deleted(mut ms, d, gone)
	return gone
}

fn store_root_delete_in0(mut ms MemStore, key string) bool {
	mut was := false
	if key in ms.obj_roots {
		ms.obj_roots.delete(key)
		ms.blob_kind.delete(key)
		idx := ms.doc_order.index(key)
		if idx >= 0 {
			store_order_moved(mut ms)
			ms.doc_order.delete(idx)
			if idx < ms.doc_scanned {
				ms.doc_scanned--
			}
			return true
		}
		was = true // an override: the cold record dies with it
	}
	if ms.cold != unsafe { nil } && key !in ms.cold_dead && ms.cold.doc_has(key) {
		ms.cold_dead[key] = true
		store_order_moved(mut ms)
		ms.cold_dead_dirty << key
		return true
	}
	return was
}

// store_root_count answers the number of live docs.
fn store_root_count(ms &MemStore) int {
	mut n := ms.doc_order.len
	if ms.cold != unsafe { nil } {
		n += ms.cold.ndocs - ms.cold_dead.len
	}
	return n
}

// store_root_keys answers every live doc key in order (cold, then hot). With
// a cold image this materializes the whole order — for the whole-store
// passes (list, iterate, verify, compaction) that are O(store) anyway.
fn store_root_keys(ms &MemStore) []string {
	if ms.cold == unsafe { nil } {
		return ms.doc_order
	}
	mut out := []string{cap: store_root_count(ms)}
	for k in ms.cold.doc_keys() {
		if k !in ms.cold_dead {
			out << k
		}
	}
	out << ms.doc_order
	return out
}

// store_root_keys_at answers the live doc keys at the doc_order positions
// `pos` (each in 0 .. store_root_count), in the order given. A query the
// indexes prune reads only the keys it visits (store.md §6.5, §6.5a,
// cx-platform-store#43): over a cold image without deletes a position is
// read from the image's order table, one key decoded per position; with
// deleted cold documents the whole order is materialized as before.
fn store_root_keys_at(ms &MemStore, pos []int) []string {
	if ms.cold == unsafe { nil } {
		return pos.map(ms.doc_order[it])
	}
	// positions all in the hot tail (the documents written since the last
	// checkpoint — an index's fold of a write's documents) are read from it,
	// with no position table over the cold image (cx-platform-store#59, #60)
	cl := store_root_count(ms) - ms.doc_order.len
	if pos.all(it >= cl) {
		return pos.map(ms.doc_order[it - cl])
	}
	if ms.cold_dead.len > 0 {
		all := store_root_keys(ms)
		return pos.map(all[it])
	}
	mut out := []string{cap: pos.len}
	mut st := unsafe { ms.cold }
	if st.levels.len == 1 {
		l := st.levels[0]
		for p in pos {
			out << if p < l.ndo { l.doc_key_at(l.doc_order_rec(p)) } else { ms.doc_order[p - l.ndo] }
		}
		return out
	}
	// positions near the order's ends (an index's prefix check after a
	// checkpoint, the tail of a fold) are read by walking from those ends:
	// the table visits every cold document (cx-platform-store#59, #60)
	if !st.pos_ok {
		cpos := pos.filter(it < cl)
		if ends := st.doc_pos_ends(cpos, cold_pos_reach) {
			mut ci := 0
			for p in pos {
				if p < cl {
					e := ends[ci]
					ci++
					l := st.levels[int(e >> 32)]
					out << l.doc_key_at(l.doc_order_rec(int(e & 0xffffffff)))
				} else {
					out << ms.doc_order[p - cl]
				}
			}
			return out
		}
	}
	tab := st.doc_pos()
	for p in pos {
		if p < tab.len {
			l := st.levels[int(tab[p] >> 32)]
			out << l.doc_key_at(l.doc_order_rec(int(tab[p] & 0xffffffff)))
		} else {
			out << ms.doc_order[p - tab.len]
		}
	}
	return out
}

// store_root_tail answers the live doc keys at positions from .. n.
fn store_root_tail(ms &MemStore, from int, n int) []string {
	return store_root_keys_at(ms, []int{len: n - from, init: from + index})
}

// store_alias answers the target of alias `name`.
fn store_alias(ms &MemStore, name string) ?string {
	if v := ms.aliases[name] {
		return v
	}
	if v := store_lazy_alias(ms, name) {
		return v // cx-platform-store#115 S3: by the name's hash, no GET
	}
	if ms.cold != unsafe { nil } && name !in ms.cold_alias_dead {
		if store_cold_memo_on(ms) {
			if v := ms.cold_memo.alias[name] {
				return v
			}
			if name in ms.cold_memo.noalias {
				return none
			}
		}
		return ms.cold.alias_value(name)
	}
	return none
}

fn store_has_alias(ms &MemStore, name string) bool {
	if name in ms.aliases {
		return true
	}
	if _ := store_lazy_alias(ms, name) {
		return true
	}
	if ms.cold != unsafe { nil } && name !in ms.cold_alias_dead {
		if store_cold_memo_on(ms) {
			if name in ms.cold_memo.alias {
				return true
			}
			if name in ms.cold_memo.noalias {
				return false
			}
		}
		return ms.cold.alias_has(name)
	}
	return false
}

// store_alias_put sets alias `name` → `target`; a new alias joins the end of
// the order, an existing one keeps its place. Returns true iff it was new.
fn store_alias_put(mut ms MemStore, name string, target string) bool {
	store_lazy_alias_claim(mut ms, name) // cx-platform-store#115 S3
	if name in ms.aliases {
		ms.aliases[name] = target
		return false
	}
	in_cold := ms.cold != unsafe { nil } && name !in ms.cold_alias_dead
		&& ((store_cold_memo_on(ms) && name in ms.cold_memo.alias)
		|| (!(store_cold_memo_on(ms) && name in ms.cold_memo.noalias) && ms.cold.alias_has(name)))
	return store_alias_put_known(mut ms, name, target, in_cold)
}

// store_alias_put_known is store_alias_put for a caller that has just read
// the alias (store_alias) and knows whether the cold tier holds it live, so
// the level stack is not searched again (put-docs reads each name once for
// its undo list; cx-platform-store#26).
fn store_alias_put_known(mut ms MemStore, name string, target string, in_cold bool) bool {
	store_lazy_alias_claim(mut ms, name) // cx-platform-store#115 S3
	if name in ms.aliases || in_cold {
		ms.aliases[name] = target // an existing alias, or an override in the cold position
		return false
	}
	ms.aliases[name] = target
	ms.alias_order << name
	return true
}

// store_alias_read answers the alias's target and whether the cold tier
// holds it live (store_alias_put_known's `in_cold`), from one lookup.
fn store_alias_read(ms &MemStore, name string) (?string, bool) {
	return store_alias_read_k(ms, name, ColdKnown{})
}

// store_alias_read_k — store_alias_read with the name's cold target read
// ahead (cx-platform-store#26; ColdKnown)
fn store_alias_read_k(ms &MemStore, name string, k ColdKnown) (?string, bool) {
	if v := ms.aliases[name] {
		return v, false
	}
	if v := store_lazy_alias(ms, name) {
		return v, false
	}
	if ms.cold != unsafe { nil } && name !in ms.cold_alias_dead {
		if store_cold_known_on(k, voidptr(ms.cold)) {
			if k.hit {
				return k.val, true
			}
			return none, false
		}
		if v := ms.cold.alias_value(name) {
			return v, true
		}
	}
	return none, false
}

// store_alias_remove removes alias `name`; true iff it was live.
fn store_alias_remove(mut ms MemStore, name string) bool {
	gone := store_alias_remove_in(mut ms, name)
	if gone {
		ms.alias_removed << name // cx-platform-store#21: its Y leads the next delta
	}
	return gone
}

fn store_alias_remove_in(mut ms MemStore, name string) bool {
	store_lazy_alias_claim(mut ms, name) // cx-platform-store#115 S3
	mut was := false
	if name in ms.aliases {
		ms.aliases.delete(name)
		idx := ms.alias_order.index(name)
		if idx >= 0 {
			ms.alias_order.delete(idx)
			if idx < ms.alias_scanned {
				ms.alias_scanned--
			}
			return true
		}
		was = true // an override: the cold entry dies with it
	}
	if ms.cold != unsafe { nil } && name !in ms.cold_alias_dead && ms.cold.alias_has(name) {
		ms.cold_alias_dead[name] = true
		ms.cold_alias_dead_dirty << name
		return true
	}
	return was
}

fn store_alias_count(ms &MemStore) int {
	mut n := ms.alias_order.len + store_lazy_alias_count(ms)
	if ms.cold != unsafe { nil } {
		n += ms.cold.nalias - ms.cold_alias_dead.len
	}
	return n
}

// store_alias_names answers every live alias name in order.
fn store_alias_names(ms &MemStore) []string {
	store_names_settle(ms) // cx-platform-store#115 S3: a listing reads the names
	if ms.cold == unsafe { nil } {
		return ms.alias_order
	}
	mut out := []string{cap: store_alias_count(ms)}
	for n in ms.cold.alias_names() {
		if n !in ms.cold_alias_dead {
			out << n
		}
	}
	out << ms.alias_order
	return out
}

// store_alias_map answers every live alias as a map (a copy with a cold
// image; the live map itself without one — callers must not mutate it).
fn store_alias_map(ms &MemStore) map[string]string {
	store_names_settle(ms)
	if ms.cold == unsafe { nil } {
		return ms.aliases
	}
	mut out := map[string]string{}
	for n in store_alias_names(ms) {
		out[n] = store_alias(ms, n) or { continue }
	}
	return out
}

// store_alias_prefixed answers every live alias whose name starts with
// `prefix`, as [name, target] pairs — a range of the cold tier's sorted
// index (never a pass over every alias) plus the hot matches.
fn store_alias_prefixed(ms &MemStore, prefix string) [][]string {
	store_names_settle(ms)
	mut out := [][]string{}
	for k, v in ms.aliases {
		if k.starts_with(prefix) {
			out << [k, v]
		}
	}
	if ms.cold != unsafe { nil } {
		for p in ms.cold.alias_prefixed(prefix) {
			if p[0] !in ms.aliases && p[0] !in ms.cold_alias_dead {
				out << p
			}
		}
	}
	return out
}

// ── docs-map stores (file, columnar) ───────────────────────────────────────
//
// A docs-map store keeps its docs as text in `docs` (insertion order in
// doc_order). A local columnar table (cx-platform-store#26 slice 3) holds
// only the docs since its last commit there — the committed ones are the cold
// tier, its parts' key index levels; a removed cold doc is in cold_dead (a
// removed doc put again is a hot doc, as on cxpack).

// store_docmap_has answers whether `key` is a live doc of a docs-map store.
fn store_docmap_has(ms &MemStore, key string) bool {
	return store_docmap_has_k(ms, key, ColdKnown{})
}

fn store_docmap_has_k(ms &MemStore, key string, k ColdKnown) bool {
	if key in ms.docs {
		return true
	}
	return ms.cold != unsafe { nil } && key !in ms.cold_dead && store_cold_doc_has_k(ms, key, k)
}

// store_docmap_delete removes `key` from a docs-map store; true iff it was
// live. Removing below the #603 scan cursor keeps the cursor aligned.
fn store_docmap_delete(mut ms MemStore, key string) bool {
	if ms.col_stand == unsafe { nil } {
		return store_docmap_delete0(mut ms, key)
	}
	// the standing visit follows the delete (cx-platform-store#109 slice D)
	d := store_col_stand_deleting(mut ms, key) or { return store_docmap_delete0(mut ms, key) }
	gone := store_docmap_delete0(mut ms, key)
	store_col_stand_deleted(mut ms, d, gone)
	return gone
}

fn store_docmap_delete0(mut ms MemStore, key string) bool {
	if key in ms.docs {
		ms.docs.delete(key)
		idx := ms.doc_order.index(key)
		if idx >= 0 {
			store_order_moved(mut ms)
			ms.doc_order.delete(idx)
			if idx < ms.doc_scanned {
				ms.doc_scanned--
			}
		}
		store_ft_index_deleted(mut ms, key) // store.md §6.9
		return true
	}
	if ms.cold != unsafe { nil } && key !in ms.cold_dead && ms.cold.doc_has(key) {
		ms.cold_dead[key] = true
		store_order_moved(mut ms)
		ms.cold_dead_dirty << key
		store_ft_index_deleted(mut ms, key) // store.md §6.9
		return true
	}
	return false
}

// store_doc_live answers whether `key` is a live doc of a local store,
// whichever model holds it.
fn store_doc_live(ms &MemStore, key string) bool {
	return if store_objgraph_active(ms) { store_has_root(ms, key) } else { store_docmap_has(ms, key) }
}

// store_act_root answers the root a lineage act records for the live doc
// `key`: its document root on an object-graph store, none on a docs-map store
// (empty), none when `key` is not live.
fn store_act_root(ms &MemStore, key string) ?[]u8 {
	if store_objgraph_active(ms) {
		return store_root(ms, key)
	}
	return if store_docmap_has(ms, key) { []u8{} } else { none }
}
