module store

import code
import cx

// store_graph_verbs.v — cx-stdlib/graph's store verbs (graph.md §3.4; store.md
// §6.10; cx-platform-store#41): match-store, join-store and reach-store
// answer exactly what match, join and reach answer over the store's
// structured documents in insertion order. With the triple index they run
// those verbs over the candidate documents only (store_triple_index.v);
// without it, over every document (the per-call answer).

// GraphStoreRows answers each candidate's triples once per call (store.md
// §6.10, the graph verbs without decoding): a plain document's from the
// index, in document order, any other document read — the triples the
// in-memory verbs find in it either way.
struct GraphStoreRows {
mut:
	cache   map[int][]cx.Node
	decoded int
}

fn (mut r GraphStoreRows) at(ms &MemStore, ix &TripleIndex, positions []int) ![]cx.Node {
	mut out := []cx.Node{}
	for p in positions {
		if p in r.cache {
			out << r.cache[p] or { []cx.Node{} }
			continue
		}
		mut items := []cx.Node{}
		j := ix.slot_of(p)
		if j >= 0 && ix.plain[j] {
			for ti in ix.pstart[j] .. ix.pstart[j + 1] {
				items << ix.triple_node(ti)
			}
		} else if j >= 0 {
			k := store_root_keys_at(ms, [p])
			items << store_doc_node(ms, k[0])!
			r.decoded++
		}
		r.cache[p] = items
		out << items
	}
	return out
}

fn graph_seq_of(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

fn graph_empty() cx.Node {
	return graph_seq_of([]cx.Node{})
}

// graph_store_refusal: a byte-source remote handle (no daemon) refuses by
// name — never the silent empty an empty local key list would answer.
fn graph_store_refusal(ms &MemStore) ?cx.Node {
	if store_remote_active(ms) {
		return code.mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the graph verbs are not supported by the ${ms.remote.scheme}:// backend (no daemon to run them; store.md §6.10)')
	}
	return none
}

fn graph_triples_in(docs []cx.Node) []code.GraphTriple {
	mut ts := []code.GraphTriple{}
	for d in docs {
		code.graph_triples(d, mut ts)
	}
	return ts
}

fn graph_ix_err(ms &MemStore, err IError) cx.Node {
	return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: triple index: ${err.msg()}')
}

// graph_match_store — [$graph:match-store STORE PATTERN].
fn graph_match_store(args []cx.Node) ?cx.Node {
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// the pattern is refused before any document is read
	_ := code.graph_match(graph_empty(), args[1])?
	// store.md §6.10: a cx-store:// handle runs the verb on the daemon
	if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
		return store_remote_graph(ms.remote, 'match', args[1..])
	}
	if r := graph_store_refusal(ms) {
		return r
	}
	if ms.triple_ix == unsafe { nil } {
		docs := graph_store_all(ms) or { return graph_ix_err(ms, err) }
		return code.graph_match(docs, args[1])
	}
	mut ix := unsafe { ms.triple_ix }
	ix.refresh(ms) or { return graph_ix_err(ms, err) }
	g := code.graph_pattern_of(args[1])?
	pos := ix.candidates(g)
	ix.last_candidates = pos.len
	// store.md §6.10: plain documents answer from the projection
	return ix.match_rows(ms, pos, g) or { return graph_ix_err(ms, err) }
}

// graph_join_store — [$graph:join-store STORE PATTERNS]: hop 1's candidates
// from its pattern, each later hop's from the subjects the previous hop
// reached; the join then runs over the union, in insertion order.
fn graph_join_store(args []cx.Node) ?cx.Node {
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	_ := code.graph_join(graph_empty(), args[1])?
	// store.md §6.10: a cx-store:// handle runs the verb on the daemon
	if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
		return store_remote_graph(ms.remote, 'join', args[1..])
	}
	if r := graph_store_refusal(ms) {
		return r
	}
	if ms.triple_ix == unsafe { nil } {
		docs := graph_store_all(ms) or { return graph_ix_err(ms, err) }
		return code.graph_join(docs, args[1])
	}
	mut ix := unsafe { ms.triple_ix }
	ix.refresh(ms) or { return graph_ix_err(ms, err) }
	mut gs := []code.GraphPattern{}
	for m in code.graph_members(args[1]) {
		gs << code.graph_pattern_of(m)?
	}
	mut cache := GraphStoreRows{}
	mut visited := map[int]bool{}
	mut pos := ix.candidates(gs[0])
	mut objects := []string{}
	for k in 0 .. gs.len {
		if k > 0 {
			pos = ix.subjects(objects, gs[k])
		}
		for p in pos {
			visited[p] = true
		}
		if k == gs.len - 1 {
			break
		}
		docs := cache.at(ms, ix, pos) or { return graph_ix_err(ms, err) }
		mut next := map[string]bool{}
		subj := if k == 0 { map[string]bool{} } else { graph_set(objects) }
		for t in graph_triples_in(docs) {
			if gs[k].admits(t) && (k == 0 || t.s in subj) {
				next[t.o] = true
			}
		}
		objects = next.keys()
		if objects.len == 0 {
			break
		}
	}
	mut all := visited.keys()
	all.sort()
	ix.last_candidates = all.len
	docs := cache.at(ms, ix, all) or { return graph_ix_err(ms, err) }
	ix.last_decoded = cache.decoded
	return code.graph_join(graph_seq_of(docs), args[1])
}

fn graph_set(ss []string) map[string]bool {
	mut m := map[string]bool{}
	for s in ss {
		m[s] = true
	}
	return m
}

// graph_reach_store — [$graph:reach-store STORE FROM EDGE MAX]: breadth
// first over the documents holding the edges leaving each frontier; reach
// then runs over the union, in insertion order.
fn graph_reach_store(args []cx.Node) ?cx.Node {
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	_ := code.graph_reach(graph_empty(), args[1], args[2], args[3])?
	// store.md §6.10: a cx-store:// handle runs the verb on the daemon
	if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
		return store_remote_graph(ms.remote, 'reach', args[1..])
	}
	if r := graph_store_refusal(ms) {
		return r
	}
	if ms.triple_ix == unsafe { nil } {
		docs := graph_store_all(ms) or { return graph_ix_err(ms, err) }
		return code.graph_reach(docs, args[1], args[2], args[3])
	}
	mut ix := unsafe { ms.triple_ix }
	ix.refresh(ms) or { return graph_ix_err(ms, err) }
	g := code.graph_pattern_of(args[2])?
	max := args[3].scalar_value().int_value()
	from := cx.scalar_value_str_public(args[1].scalar_value())
	mut cache := GraphStoreRows{}
	mut visited := map[int]bool{}
	mut seen := map[string]bool{}
	seen[from] = true
	mut frontier := [from]
	for depth := i64(1); depth <= max && frontier.len > 0; depth++ {
		pos := ix.subjects(frontier, g)
		for p in pos {
			visited[p] = true
		}
		docs := cache.at(ms, ix, pos) or { return graph_ix_err(ms, err) }
		fs := graph_set(frontier)
		mut next := []string{}
		for t in graph_triples_in(docs) {
			if g.admits(t) && t.s in fs && t.o !in seen {
				seen[t.o] = true
				next << t.o
			}
		}
		frontier = next.clone()
	}
	mut all := visited.keys()
	all.sort()
	ix.last_candidates = all.len
	docs := cache.at(ms, ix, all) or { return graph_ix_err(ms, err) }
	ix.last_decoded = cache.decoded
	return code.graph_reach(graph_seq_of(docs), args[1], args[2], args[3])
}

// store_graph_ring2_builtin claims the store verbs of cx-stdlib/graph.
fn store_graph_ring2_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'graph-match-store' {
			if args.len == 2 {
				return graph_match_store(args)
			}
		}
		'graph-join-store' {
			if args.len == 2 {
				return graph_join_store(args)
			}
		}
		'graph-reach-store' {
			if args.len == 4 {
				return graph_reach_store(args)
			}
		}
		else {}
	}
	return none
}
