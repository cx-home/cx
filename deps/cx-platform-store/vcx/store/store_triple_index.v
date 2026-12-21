module store

import code
import cx

// store_triple_index.v — the triple index (store.md §6.10,
// cx-platform-store#41): the graph verbs across a store. For each subject,
// predicate and object text it keeps the doc_order positions of the
// documents holding a triple `[t s= p= o=]` with that text in that position
// (graph.md §2.1), ascending — so a pattern with any position bound visits
// only the documents holding a triple that can match it.
//
// Like the name index it never decides: the store's three verbs answer what
// cx-stdlib/graph's verbs answer over the store's documents in insertion
// order (graph.md §3.4) by running those verbs over the CANDIDATE documents,
// in insertion order. A pruned document holds no triple some hop can use, so
// the relation over the candidates is the relation over every document, row
// for row, in the same order. Maintenance is the name index's: the append
// tail folded in; a prefix that no longer matches (a delete, a reorder)
// rebuilds from the documents. Opt-in: the `triple-index` open-opt (true) or
// a daemon mount's `triple-index=true`.

@[heap]
struct TripleIndex {
mut:
	by_s      map[string][]int // subject text -> doc_order positions, ascending
	by_p      map[string][]int
	by_o      map[string][]int
	any       []int // the positions of every document holding a triple
	built_len int
	first     string
	last      string
	// the last call's accounting: the documents it decoded (the witness the
	// tests read; -1 = no call through the index yet)
	last_candidates int = -1
	// the triple projection (store.md §6.10, the graph verbs without decoding):
	// aligned with `any`, document any[i]'s triples are pstart[i] ..
	// pstart[i+1]-1 in document order — three text numbers each in `tri`
	// (s, p, o) and the order of its attributes in `perm` — when plain[i];
	// a document holding a triple that is not plain is read instead
	texts   map[string]u32
	text_of []string
	tri     []u32
	perm    []u8
	pstart  []int = [0]
	plain   []bool
	// the documents the last graph verb read (-1 = none yet)
	last_decoded int = -1
	// the posting entries the last subjects call read (a hop's cost witness)
	last_probed int = -1
	// cx-platform-store#117: a live key's root was replaced since the last fold
	// (store_triple_replaced) — the postings and the projection are void, and the next
	// refresh rebuilds; rebuilds counts those rebuilds (the tests read it)
	replaced bool
	rebuilds int
}

// the six orders of a plain triple's attributes
const graph_perms = [['s', 'p', 'o'], ['s', 'o', 'p'], ['p', 's', 'o'], ['p', 'o', 's'],
	['o', 's', 'p'], ['o', 'p', 's']]

// graph_plain_perm: the order of the plain triple `n`'s attributes (an index
// into graph_perms), or none when `n` is not plain — an element `t` with no
// items and exactly the attributes s, p and o, each an untyped string with no
// reference or namespace (store.md §6.10).
fn graph_plain_perm(n cx.Node) ?u8 {
	e := n.element()
	if e.name != 't' || e.items.len > 0 || e.attrs.len != 3 || e.meta != unsafe { nil }
		|| e.table != unsafe { nil } {
		return none
	}
	for a in e.attrs {
		if a.is_ref || a.has_dtype || a.meta != unsafe { nil } || a.value.vkind != .string_kind
			|| a.value.big || a.value.dec {
			return none
		}
	}
	for i, pm in graph_perms {
		if e.attrs[0].name == pm[0] && e.attrs[1].name == pm[1] && e.attrs[2].name == pm[2] {
			return u8(i)
		}
	}
	return none
}

fn (mut ix TripleIndex) text_id(t string) u32 {
	if id := ix.texts[t] {
		return id
	}
	id := u32(ix.text_of.len)
	c := t.clone()
	ix.text_of << c
	ix.texts[c] = id
	return id
}

// triple_node rebuilds projected triple `ti` as the element the document
// holds: `t` with s, p and o in their order, each an untyped string.
fn (ix &TripleIndex) triple_node(ti int) cx.Node {
	mut attrs := []cx.Attribute{cap: 3}
	for nm in graph_perms[int(ix.perm[ti])] {
		k := match nm {
			's' { 0 }
			'p' { 1 }
			else { 2 }
		}
		attrs << cx.Attribute{
			name:  nm
			value: cx.sv_string(ix.text_of[ix.tri[3 * ti + k]])
		}
	}
	return cx.mk_element(cx.Element{
		name:  't'
		attrs: attrs
	})
}

// match_rows answers match-store's pattern `g` over the candidate positions
// `pos` (ascending): a plain document's triples from the projection, any other
// document read and matched, in insertion order × document order — the rows
// the in-memory match answers over those documents (store.md §6.10).
fn (mut ix TripleIndex) match_rows(ms &MemStore, pos []int, g code.GraphPattern) !cx.Node {
	none_id := u32(0xffffffff)
	gs := if g.has_s { ix.texts[g.s] or { none_id } } else { none_id }
	gp := if g.has_p { ix.texts[g.p] or { none_id } } else { none_id }
	go_ := if g.has_o { ix.texts[g.o] or { none_id } } else { none_id }
	mut out := []cx.Node{}
	mut decoded := 0
	mut j := 0
	for p in pos {
		for j < ix.any.len && ix.any[j] < p {
			j++
		}
		if j >= ix.any.len || ix.any[j] != p {
			continue
		}
		if !ix.plain[j] {
			decoded++
			k := store_root_keys_at(ms, [p])
			doc := store_doc_node(ms, k[0])!
			mut ts := []code.GraphTriple{}
			code.graph_triples(doc, mut ts)
			for t in ts {
				if g.admits(t) {
					out << t.node
				}
			}
			continue
		}
		for ti in ix.pstart[j] .. ix.pstart[j + 1] {
			if (g.has_s && ix.tri[3 * ti] != gs) || (g.has_p && ix.tri[3 * ti + 1] != gp)
				|| (g.has_o && ix.tri[3 * ti + 2] != go_) {
				continue
			}
			out << ix.triple_node(ti)
		}
	}
	ix.last_decoded = decoded
	return graph_seq_of(out)
}

// store_triple_index_apply turns the index on for the store an open just
// answered (the open-opt and the daemon mount share it).
fn store_triple_index_apply(handle cx.Node, on string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	match on.trim_space() {
		'true' {
			if ms.triple_ix == unsafe { nil } {
				ms.triple_ix = &TripleIndex{}
			}
		}
		'false', '' {}
		else {
			return code.mk_err('cx-err:CXER0108', 'E_ARG: triple-index: true or false — got `${on}`')
		}
	}
	return none
}

// add_doc records the triples of the document `doc` at `pos`.
fn (mut ix TripleIndex) add_doc(pos int, doc cx.Node) {
	mut ts := []code.GraphTriple{}
	code.graph_triples(doc, mut ts)
	if ts.len == 0 {
		return
	}
	ix.any << pos
	// the projection: every triple plain, or the document is read instead
	mut perms := []u8{cap: ts.len}
	for t in ts {
		pm := graph_plain_perm(t.node) or { break }
		perms << pm
	}
	plain := perms.len == ts.len
	if plain {
		for i, t in ts {
			ix.tri << ix.text_id(t.s)
			ix.tri << ix.text_id(t.p)
			ix.tri << ix.text_id(t.o)
			ix.perm << perms[i]
		}
	}
	ix.plain << plain
	ix.pstart << ix.perm.len
	// each text once per document, then one posting per text, as the name
	// index adds its postings (store_name_index.v): a map of position lists
	// grown through a `mut map` parameter read back other bytes as positions
	// (store_graph_verbs_test.v: index 878916707 of 61)
	mut ss := map[string]bool{}
	mut ps := map[string]bool{}
	mut os_ := map[string]bool{}
	for t in ts {
		ss[t.s] = true
		ps[t.p] = true
		os_[t.o] = true
	}
	for k, _ in ss {
		if k !in ix.by_s {
			ix.by_s[k] = []int{}
		}
		ix.by_s[k] << pos
	}
	for k, _ in ps {
		if k !in ix.by_p {
			ix.by_p[k] = []int{}
		}
		ix.by_p[k] << pos
	}
	for k, _ in os_ {
		if k !in ix.by_o {
			ix.by_o[k] = []int{}
		}
		ix.by_o[k] << pos
	}
}

fn (mut ix TripleIndex) fold(ms &MemStore, tail []string, base int) ! {
	for i, h in tail {
		if store_root_is_blob(ms, h) {
			continue // F1': an opaque document holds no triple
		}
		ix.add_doc(base + i, store_doc_node(ms, h)!)
	}
	ix.built_len = base + tail.len
	if base == 0 {
		ix.first = if tail.len > 0 { tail[0] } else { '' }
	}
	if tail.len > 0 {
		ix.last = tail[tail.len - 1]
	} else if base == 0 {
		ix.last = ''
	}
}

fn (mut ix TripleIndex) refresh(ms &MemStore) ! {
	n := store_root_count(ms)
	intact := !ix.replaced && ix.built_len <= n && (ix.built_len == 0
		|| store_root_keys_at(ms, [0, ix.built_len - 1]) == [ix.first, ix.last])
	if !intact {
		ix.replaced = false
		ix.rebuilds++
		ix.by_s = map[string][]int{}
		ix.by_p = map[string][]int{}
		ix.by_o = map[string][]int{}
		ix.any = []int{}
		ix.texts = map[string]u32{}
		ix.text_of = []string{}
		ix.tri = []u32{}
		ix.perm = []u8{}
		ix.pstart = [0]
		ix.plain = []bool{}
		ix.built_len = 0
		ix.fold(ms, store_root_keys(ms), 0)!
		return
	}
	if ix.built_len < n {
		ix.fold(ms, store_root_tail(ms, ix.built_len, n), ix.built_len)!
	}
}

// store_triple_replaced — store_root_replaced (cx-platform-store#117): the document at `key`
// changed in place, which the postings and the projection cannot see (their witness is the
// order's keys): both are void, and the next refresh rebuilds them from the documents. The
// write folds nothing; the triple index keeps no stored form.
fn store_triple_replaced(mut ms MemStore, key string) {
	if ms.triple_ix == unsafe { nil } {
		return
	}
	mut ix := unsafe { ms.triple_ix }
	if ix.built_len > 0 {
		ix.replaced = true
	}
}

// candidates: the positions of the documents holding a triple `g` can match
// — the intersection of its bound positions' lists (every triple-holding
// document when it binds none).
fn (ix &TripleIndex) candidates(g code.GraphPattern) []int {
	mut lists := [][]int{}
	if g.has_s {
		lists << (ix.by_s[g.s] or { []int{} })
	}
	if g.has_p {
		lists << (ix.by_p[g.p] or { []int{} })
	}
	if g.has_o {
		lists << (ix.by_o[g.o] or { []int{} })
	}
	if lists.len == 0 {
		return ix.any.clone()
	}
	lists.sort(a.len < b.len)
	mut cur := lists[0].clone()
	for li in 1 .. lists.len {
		cur = name_index_intersect(cur, lists[li])
	}
	return cur
}

// subjects: the documents holding a triple whose subject is one of `ss`
// and that `g` can match (the next hop of a join or a traversal), ascending.
// Each subject's postings are read and kept when every bound predicate and
// object list holds them (a binary search over that ascending list), so a
// hop costs its subjects' postings times log n — never the bound lists'
// length (store.md §6.10: candidates O(log n + hits)).
fn (mut ix TripleIndex) subjects(ss []string, g code.GraphPattern) []int {
	mut bound := [][]int{}
	if g.has_p {
		bound << (ix.by_p[g.p] or {
			ix.last_probed = 0
			return []int{}
		})
	}
	if g.has_o {
		bound << (ix.by_o[g.o] or {
			ix.last_probed = 0
			return []int{}
		})
	}
	mut probed := 0
	mut seen := map[int]bool{}
	mut out := []int{}
	for sv in ss {
		if g.has_s && sv != g.s {
			continue
		}
		for p in ix.by_s[sv] or { []int{} } {
			probed++
			if p in seen {
				continue
			}
			seen[p] = true
			mut keep := true
			for l in bound {
				if !triple_posting_has(l, p) {
					keep = false
					break
				}
			}
			if keep {
				out << p
			}
		}
	}
	out.sort()
	ix.last_probed = probed
	return out
}

// slot_of: the index of position `p` in `any` (the document's projection
// slot), or -1 when the document holds no triple.
fn (ix &TripleIndex) slot_of(p int) int {
	mut lo := 0
	mut hi := ix.any.len
	for lo < hi {
		mid := (lo + hi) / 2
		if ix.any[mid] < p {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return if lo < ix.any.len && ix.any[lo] == p { lo } else { -1 }
}

// triple_posting_has: whether the ascending position list `l` holds `p`.
fn triple_posting_has(l []int, p int) bool {
	mut lo := 0
	mut hi := l.len
	for lo < hi {
		mid := (lo + hi) / 2
		if l[mid] < p {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo < l.len && l[lo] == p
}

// graph_store_docs decodes the documents at `positions` (ascending) as one
// sequence, in insertion order — the value the in-memory verbs run over.
fn graph_store_docs(ms &MemStore, positions []int) !cx.Node {
	mut docs := []cx.Node{}
	keys := store_root_keys_at(ms, positions)
	for k in keys {
		if store_root_is_blob(ms, k) {
			continue
		}
		docs << store_doc_node(ms, k)!
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: docs
	})
}

// graph_store_all: every structured document, in insertion order (the
// per-call answer of a store without the index — graph.md §3.4).
fn graph_store_all(ms &MemStore) !cx.Node {
	mut docs := []cx.Node{}
	for h in store_root_keys(ms) {
		if store_root_is_blob(ms, h) {
			continue
		}
		docs << store_doc_node(ms, h)!
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: docs
	})
}
