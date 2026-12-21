module code

import cx

// stdlib_graph.v — the native primitives of `cx-stdlib/graph`
// (spec/03-approved/stdlib/graph.md; cx-platform-store#41): pattern match
// over triples `[t s= p= o=]`, joins of patterns along object = subject, and
// bounded breadth-first traversal. These verbs are the definition the store's
// triple index answers (cx-platform-store store.md §6.10).

// GraphTriple is one triple read off its element (graph.md §2.1): the three
// positions as text, and the element itself (what every verb answers).
pub struct GraphTriple {
pub:
	s    string
	p    string
	o    string
	node cx.Node
}

// GraphPattern is a pattern's bound positions (graph.md §2.3); '' is free
// only through the has_* flags, since a bound position may be the empty text.
pub struct GraphPattern {
pub mut:
	s     string
	p     string
	o     string
	has_s bool
	has_p bool
	has_o bool
}

pub fn (g GraphPattern) admits(t GraphTriple) bool {
	return (!g.has_s || g.s == t.s) && (!g.has_p || g.p == t.p) && (!g.has_o || g.o == t.o)
}

fn graph_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// graph_triple_of reads a `t` element with all three positions; none when
// the element is no triple (§2.1).
fn graph_triple_of(n cx.Node) ?GraphTriple {
	e := n.element()
	if e.name != 't' {
		return none
	}
	mut s := ''
	mut p := ''
	mut o := ''
	mut seen := 0
	for a in e.attrs {
		match a.name {
			's' {
				s = cx.scalar_value_str_public(a.value)
				seen |= 1
			}
			'p' {
				p = cx.scalar_value_str_public(a.value)
				seen |= 2
			}
			'o' {
				o = cx.scalar_value_str_public(a.value)
				seen |= 4
			}
			else {}
		}
	}
	if seen != 7 {
		return none
	}
	return GraphTriple{
		s:    s
		p:    p
		o:    o
		node: n
	}
}

// graph_triples collects the triples of `n` in document order (§2.2).
pub fn graph_triples(n cx.Node, mut out []GraphTriple) {
	if n.is_element() {
		e := n.element()
		if e.name != '__cx_seq__' && e.name != '__cx_arr__' && e.name != '' {
			if t := graph_triple_of(n) {
				out << t
			}
		}
		for it in e.items {
			graph_triples(it, mut out)
		}
		return
	}
	if n.is_sequence_node() {
		for it in n.sequence_node().items {
			graph_triples(it, mut out)
		}
		return
	}
	if n.is_array_node() {
		for it in n.array_items() {
			graph_triples(it, mut out)
		}
		return
	}
	if n.is_document_node() {
		for it in n.document_node().elements {
			graph_triples(it, mut out)
		}
		return
	}
	if n.is_iterator_node() {
		for it in iterate(n) {
			graph_triples(it, mut out)
		}
	}
}

// graph_pattern_of reads a pattern (§2.3); none (with the operand fault
// noted, so the call answers CXER0100 naming the verb and the slot) when
// `n` is no `[t …]` with attributes among s, p, o.
pub fn graph_pattern_of(n cx.Node) ?GraphPattern {
	if !n.is_element() || n.element().name != 't' || n.element().items.len > 0 {
		note_operand_fault('graph', 'graph-', 'pattern [t s=? p=? o=?]', n)
		return none
	}
	mut g := GraphPattern{}
	for a in n.element().attrs {
		v := cx.scalar_value_str_public(a.value)
		match a.name {
			's' {
				g.s = v
				g.has_s = true
			}
			'p' {
				g.p = v
				g.has_p = true
			}
			'o' {
				g.o = v
				g.has_o = true
			}
			else {
				note_operand_fault('graph', 'graph-', 'pattern [t s=? p=? o=?]', n)
				return none
			}
		}
	}
	return g
}

// graph_members: the members of a sequence or array value (a lone pattern
// is a one-member list).
pub fn graph_members(n cx.Node) []cx.Node {
	if n.is_element() {
		e := n.element()
		if e.name in ['__cx_seq__', '__cx_arr__', ''] {
			return e.items
		}
		return [n]
	}
	if n.is_sequence_node() {
		return n.sequence_node().items
	}
	if n.is_array_node() {
		return n.array_items()
	}
	if n.is_iterator_node() {
		return iterate(n)
	}
	return []cx.Node{}
}

// graph_match — §3.1.
pub fn graph_match(src cx.Node, pat cx.Node) ?cx.Node {
	g := graph_pattern_of(pat)?
	mut ts := []GraphTriple{}
	graph_triples(src, mut ts)
	mut out := []cx.Node{}
	for t in ts {
		if g.admits(t) {
			out << t.node
		}
	}
	return graph_seq(out)
}

// graph_join — §3.2: every chain t1 … tk, ti matching the i-th pattern and
// o(ti) = s(t(i+1)), in nested-loop order. Each hop after the first reads
// the triples by subject (an index built once per call), so a chain costs
// the triples it extends through, not the whole set per hop.
pub fn graph_join(src cx.Node, pats cx.Node) ?cx.Node {
	members := graph_members(pats)
	if members.len == 0 {
		note_operand_fault('graph', 'graph-', 'a sequence of one or more patterns', pats)
		return none
	}
	mut gs := []GraphPattern{}
	for m in members {
		gs << graph_pattern_of(m)?
	}
	mut ts := []GraphTriple{}
	graph_triples(src, mut ts)
	mut by_s := map[string][]int{}
	for i, t in ts {
		by_s[t.s] << i
	}
	mut out := []cx.Node{}
	mut chain := []int{}
	for i, t in ts {
		if gs[0].admits(t) {
			chain << i
			graph_join_extend(ts, by_s, gs, mut chain, mut out)
			chain.delete_last()
		}
	}
	return graph_seq(out)
}

fn graph_join_extend(ts []GraphTriple, by_s map[string][]int, gs []GraphPattern, mut chain []int, mut out []cx.Node) {
	if chain.len == gs.len {
		out << cx.mk_element(cx.Element{
			name:  'chain'
			items: chain.map(ts[it].node)
		})
		return
	}
	next := by_s[ts[chain.last()].o] or { return }
	g := gs[chain.len]
	for j in next {
		if g.admits(ts[j]) {
			chain << j
			graph_join_extend(ts, by_s, gs, mut chain, mut out)
			chain.delete_last()
		}
	}
}

// graph_reach — §3.3: breadth-first from `from` over the triples the edge
// pattern admits, each node once at its least depth, up to `max` hops.
pub fn graph_reach(src cx.Node, from_n cx.Node, edge cx.Node, max_n cx.Node) ?cx.Node {
	g := graph_pattern_of(edge)?
	if !max_n.is_scalar_node() || !max_n.scalar_value().is_int() || max_n.scalar_value().int_value() < 1 {
		note_operand_fault('graph', 'graph-', 'a hop bound, an int ≥ 1', max_n)
		return none
	}
	max := max_n.scalar_value().int_value()
	from := if from_n.is_scalar_node() {
		cx.scalar_value_str_public(from_n.scalar_value())
	} else {
		note_operand_fault('graph', 'graph-', 'a node id, a string', from_n)
		return none
	}
	mut ts := []GraphTriple{}
	graph_triples(src, mut ts)
	mut by_s := map[string][]int{}
	for i, t in ts {
		if g.admits(t) {
			by_s[t.s] << i
		}
	}
	mut seen := map[string]bool{}
	seen[from] = true
	mut frontier := [from]
	mut out := []cx.Node{}
	for depth := i64(1); depth <= max && frontier.len > 0; depth++ {
		mut next := []string{}
		for n in frontier {
			for j in by_s[n] or { []int{} } {
				o := ts[j].o
				if o in seen {
					continue
				}
				seen[o] = true
				next << o
				out << cx.mk_element(cx.Element{
					name:  'node'
					attrs: [cx.Attribute{
						name:  'id'
						value: cx.sv_of(o)
					}, cx.Attribute{
						name:  'depth'
						value: cx.sv_int(depth)
					}]
				})
			}
		}
		frontier = next.clone()
	}
	return graph_seq(out)
}

// The store's -store verbs (graph.md §3.4) live in cx-platform-store: it
// narrows the documents with its triple index and answers these functions
// over the candidate documents, in insertion order.

// graph_stdlib_builtin dispatches the module's native primitives.
fn graph_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'graph-match' {
			if args.len != 2 {
				return none
			}
			return graph_match(args[0], args[1])
		}
		'graph-join' {
			if args.len != 2 {
				return none
			}
			return graph_join(args[0], args[1])
		}
		'graph-reach' {
			if args.len != 4 {
				return none
			}
			return graph_reach(args[0], args[1], args[2], args[3])
		}
		else {
			return none
		}
	}
}

// graph_fault_value is the CXER0100 value of the operand fault a graph verb
// noted (the dispatcher's own rendering, slot named) — the store's wire
// answers a daemon-side refusal with it (store.md §6.10).
pub fn graph_fault_value(name string, args []cx.Node) cx.Node {
	return operand_fault_err(name, args) or {
		mk_err('cx-err:CXER0100', '${name}: an operand-kind fault (E_ARG)')
	}
}
