module code

// ── cx-stdlib/set natives (#1173, #1174; RULED: 1173-b, 1174-a, 1174-b,
//    SETB-1, SETM-1) ──────────────────────────────────────────────────────
//
// The `set-` primitives stdlib/set.cx bottoms out in. A set IS a map whose
// values are ignored (spec/03-approved/stdlib/set.md §2): its members are the
// map's keys under the one (kind, image) key identity of cxdm §2.6. A member's
// identity here is cx.map_index_key — the carrier's own kind-qualified index
// key, the normalization map_native_get / map_native_contains probe with — so
// `set:*` and `map:*` can never disagree about what a member is. Every set
// these natives build binds each member to `true`, and carries each key over
// AS STORED (a map's keys are already normalized where it was built, #1692).
//
// Why V at all, where the rest of the module is CX: the reason the map module
// has natives. A key-set operation spelled over `map:put` copies the map once
// per member — O(n²) for the graph and closure workloads #1173 names — while
// here each operation is one pass over its operands with a V hash of member
// identities: O(|a| + |b|). The fixed-point loop itself stays CX
// (stdlib/set.cx `closure`), so what a round does is readable where it runs;
// the `set-closure-*` natives are the parts of a round that must not cost a
// pass over the whole set (the new members, the grown set) and the one that
// raises this module's code (the bound).
//
// The one refusal of this module's band (governance.md §9.6, CXER7100–7109):
// CXER7100 E_SET_BOUND_REACHED — the closure reached a bound in force before a
// fixed point; the message names the bound and its value (RULED: SETM-1). A
// member that is not an admissible key scalar refuses CXER0100 with the rule
// map:entry states (RULED: SETB-1); an operand that is not a set is the same
// CXER0100 operand refusal map's natives answer.
import cx

const set_err_bound = 'cx-err:CXER7100'

// set_closure_default_rounds is 1174-b's documented default for max-rounds.
const set_closure_default_rounds = i64(10000)

const set_operand_msg = 'every set operand must be a set — a map, whose keys are its members (set.md §2)'


// set_member_refusal is the CXER0100 refusal of a member that is not an
// admissible key scalar: it names what the member WAS (operand_kind_label's
// words — an empty sequence, an element, a map, an atom …) and, when the
// member came from a sequence, its 1-based position, and gives the advice
// that fits that member, not a fixed one (cx-private#1812 gap-179: an absent
// member was told to "project a key from an element or a document").
fn set_member_refusal(verb string, idx int, member cx.Node) cx.Node {
	m := meta_unwrap(member)
	what := operand_kind_label(m)
	advice := if what.starts_with('absence') {
		'an absent value is no member — drop it (a [where [\$present …]] filter) or give a value'
	} else if m.is_element() || m.is_map_node() {
		'project a key from it (an attribute or a field)'
	} else if what == 'atom' || what == 'null' {
		'an atom or null is never a key — a string or a number keys a set'
	} else {
		'give a string, a number, a bool, a date or a datetime'
	}
	at := if idx > 0 { ' ${idx}' } else { '' }
	// RULED: CKEY-1 — a sequence or array member is a compound key; one that
	// still refuses says which of ITS members is not a key scalar.
	if ckey_is_collection(m) && !what.starts_with('absence') {
		return set_err('[\$set:${verb}] member${at} is not a key${map_native_key_refusal(m)} — MEMBER must be an admissible key scalar or a sequence/array of them (cxdm §2.6, never atom/null)')
	}
	return set_err('[\$set:${verb}] member${at} is ${what} — MEMBER must be an admissible key scalar or a sequence/array of them (cxdm §2.6, never atom/null): ${advice}')
}

fn set_err(msg string) cx.Node {
	return mk_err('cx-err:CXER0100', msg)
}

// set_member_entry is one member of an answer: the key as stored, bound to
// true. A declaration-only entry ({k: ::T}) is a member too — its key is bound
// (map.md §3, `contains` counts it) — and becomes an ordinary valued entry.
@[inline]
fn set_member_entry(e cx.MapEntry) cx.MapEntry {
	return cx.MapEntry{
		key_type:  e.key_type
		key_value: e.key_value
		value:     cx.mk_bool(true)
	}
}

// set_operand reads a set operand: a map's own entries.
fn set_operand(n cx.Node, verb string) ![]cx.MapEntry {
	m := meta_unwrap(n)
	if !m.is_map_node() {
		return error('[\$set:${verb}] ${set_operand_msg}')
	}
	return m.map_node().entries()
}

// set_ids is the member-identity set of a map's entries.
fn set_ids(entries []cx.MapEntry) map[string]bool {
	mut ids := map[string]bool{}
	for e in entries {
		ids[cx.map_index_key(e)] = true
	}
	return ids
}

// set_has probes a set for a member identity: through the carrier's
// kind-qualified index when the set is wide (#1240-Q1), else through `ids`
// (built by the caller once, never per probe).
@[inline]
fn set_has(qx &cx.MapIndexes, len int, ids map[string]bool, id string) bool {
	if qx != unsafe { nil } {
		qx.kind_pos(id, len) or { return false }
		return true
	}
	return id in ids
}

// set_index_of is the set's index, or nil (a narrow map carries none).
fn set_index_of(n cx.Node) &cx.MapIndexes {
	if qx := map_native_qindex(meta_unwrap(n)) {
		return qx
	}
	return unsafe { nil }
}

// set_build answers the set of the given entries' keys.
fn set_build(entries []cx.MapEntry) cx.Node {
	mut out := []cx.MapEntry{cap: entries.len}
	for e in entries {
		out << set_member_entry(e)
	}
	return cx.mk_map(out)
}

// set_member_items is what `set:of` reads its members from: a sequence, an
// array or an iterator gives its items; any other value is ONE member (so a
// map, an element or a document given alone is a non-scalar member and
// refuses, rather than being taken apart).
fn set_member_items(n cx.Node) []cx.Node {
	if n.is_sequence_node() || n.is_array_node() || n.is_iterator_node() {
		return iterate(n)
	}
	if n.is_element() {
		el := n.element()
		if el.name == '' || el.name == seq_marker_name || el.name == arr_marker_name {
			return el.items
		}
	}
	return [n]
}

fn set_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('set-') {
		return none
	}
	match name {
		'set-of' { return set_native_of(args) }
		'set-contains' { return set_native_contains(args) }
		'set-members' { return set_native_members(args) }
		'set-union' { return set_native_union(args) }
		'set-add' { return set_native_add_remove(args, 'add') }
		'set-remove' { return set_native_add_remove(args, 'remove') }
		'set-intersection' { return set_native_filter(args, 'intersection') }
		'set-difference' { return set_native_filter(args, 'difference') }
		'set-subset' { return set_native_subset(args) }
		'set-closure-bounds' { return set_native_closure_bounds(args) }
		'set-closure-new' { return set_native_closure_new(args) }
		'set-closure-grow' { return set_native_closure_grow(args) }
		'set-closure-reached' { return set_native_closure_reached(args) }
		else { return none }
	}
}

// set:of — the set of a sequence's members, first occurrence fixing order.
fn set_native_of(args []cx.Node) cx.Node {
	if args.len != 1 {
		return set_err('[\$set:of] wrong arity — expected one sequence of members, got ${args.len} argument(s)')
	}
	items := set_member_items(meta_unwrap(args[0]))
	mut seen := map[string]bool{}
	mut out := []cx.MapEntry{cap: items.len}
	for i, it in items {
		if is_err_node(it) {
			return it
		}
		kind, image := map_native_key_of(it) or { return set_member_refusal('of', i + 1, it) }
		id := kind + '\x00' + image
		if id in seen {
			continue
		}
		seen[id] = true
		out << cx.mk_entry_kind(kind, image, cx.mk_bool(true))
	}
	// grown once wide, so set:add / set:union onto it append in amortized
	// O(1) (cx-private#1843 §12)
	return cx.map_growable(out)
}

// set_contains_int answers [$set:contains S M] for a plain int member — 1
// present, 0 absent — read straight off the set's own store: a keyed set's
// int index, or a narrow set's entries compared as ints (an int member is
// never a key of another kind, set.md §2: no numeric widening). -1 when M is
// not a plain int or S is neither shape: the general probe answers then. No
// option answer and no operand checks on the way, so a membership test costs
// what a builtin call costs (set.md §3 contains; gap-269, cx-private#1820:
// beside a compiled [=] filter whose count streams, the general probe paid
// 1.8x the compare).
@[direct_array_access; inline]
fn set_contains_int(s cx.Node, member cx.Node) int {
	// cx-core-code#276: the common shapes are read off the Node header — a
	// bare int scalar, a map — so the call pays no meta_unwrap call (only an
	// element can be a [?meta] wrapper) and walks the entries by reference;
	// the 1.5x bound beside a compiled [=] had no margin under the check's
	// parallel load with those calls in the path
	m := if member.nkind == .scalar_node { member } else { meta_unwrap(member) }
	if m.nkind != .scalar_node || m.skind != .int_type {
		return -1
	}
	v := m.int_value()
	sm := if s.nkind == .map_node { s } else { meta_unwrap(s) }
	if sm.nkind != .map_node {
		return -1
	}
	mn := sm.map_node()
	if mn.idx != unsafe { nil } {
		if has := cx.map_set_has_int(sm, v) {
			return if has { 1 } else { 0 }
		}
		return -1
	}
	es := mn.entries()
	if es.len >= cx.map_index_threshold {
		return -1
	}
	for i in 0 .. es.len {
		e := unsafe { &es[i] }
		if e.key_type != .int_type {
			continue
		}
		if e.key_value.vkind != .int_kind {
			return -1
		}
		if e.key_value.int_value() == v {
			return 1
		}
	}
	return 0
}

// set:contains — membership under key identity.
fn set_native_contains(args []cx.Node) cx.Node {
	if args.len != 2 {
		return set_err('[\$set:contains] wrong arity — expected a set and a member, got ${args.len} argument(s)')
	}
	hi := set_contains_int(args[0], args[1])
	if hi >= 0 {
		return cx.mk_bool(hi == 1)
	}
	entries := set_operand(args[0], 'contains') or { return set_err(err.msg()) }
	if entries.len < cx.map_index_threshold && set_index_of(args[0]) == unsafe { nil } {
		if i := map_native_small_find(entries, args[1]) {
			return cx.mk_bool(i >= 0)
		}
	}
	kind, image := map_native_key_of(args[1]) or {
		return set_member_refusal('contains', 0, args[1])
	}
	qx := set_index_of(args[0])
	if qx != unsafe { nil } {
		qx.kind_pos(kind + '\x00' + image, entries.len) or { return cx.mk_bool(false) }
		return cx.mk_bool(true)
	}
	for e in entries {
		if map_native_key_is(e, kind, image) {
			return cx.mk_bool(true)
		}
	}
	return cx.mk_bool(false)
}

// set:members — the members in insertion order, each carrying its own kind.
fn set_native_members(args []cx.Node) cx.Node {
	if args.len != 1 {
		return set_err('[\$set:members] wrong arity — expected one set, got ${args.len} argument(s)')
	}
	if ints := cx.map_set_member_ints(meta_unwrap(args[0])) {
		mut iout := []cx.Node{cap: ints.len}
		for v in ints {
			iout << cx.mk_int(v)
		}
		return fp_mk_seq(iout)
	}
	ua := meta_unwrap(args[0])
	if cx.map_set_is_chunked(ua) {
		// cx-core-code#133: a chunked set's members are read one by one off
		// the store (no entry view built — the 72 B entry per member that
		// entries() would keep on the value for the rest of its life)
		n := ua.map_node().len()
		mut cout := []cx.Node{cap: n}
		for i in 0 .. n {
			e := cx.map_set_member_key_at(ua, i) or { break }
			cout << set_member_key_node(e)
		}
		return fp_mk_seq(cout)
	}
	entries := set_operand(args[0], 'members') or { return set_err(err.msg()) }
	// cx-core-code#133: one scalar per member, read off the entry itself —
	// not a MapNativeEntry per member with its key's image as a fresh string,
	// parsed back into a scalar (27 MB marked at the end of a 200k-member
	// set:members, more than the set's own live peak).
	mut out := []cx.Node{cap: entries.len}
	for e in entries {
		out << set_member_key_node(e)
	}
	return fp_mk_seq(out)
}

// set_plain_int answers a member that is a plain int (kind int, an i64
// payload) — the key an int set store holds — or none.
@[inline]
fn set_plain_int(n cx.Node) ?i64 {
	m := meta_unwrap(n)
	if m.is_int() && m.scalar_kind() == .int_type {
		return m.int_value()
	}
	return none
}

// set_member_key_node is the member an entry's key stands for — what
// map_native_key_scalar answers for that entry's MapNativeEntry. An int key
// holding its integer is that int as stored (its image is the canonical
// decimal, which coerces back to the same value), with no image built; every
// other key goes the normalized-image way.
@[inline]
fn set_member_key_node(e cx.MapEntry) cx.Node {
	if e.key_type == .int_type && e.key_value.is_int() {
		return cx.mk_scalar(.int_type, e.key_value)
	}
	kind := e.key_kind()
	return map_native_key_scalar(MapNativeEntry{
		kind:  kind
		image: map_native_norm_image(kind, cx.scalar_value_str_public(e.key_value))
	})
}

// set:add / set:remove — gap-263 (cx-private#1818 §44, RULED: GAPS-1): the
// set with one member more (Python's set.add — a present member stays where
// it is) or one fewer (set.discard — an absent member answers the set
// unchanged, as map:remove of an absent key does), one pass over the set, so
// either is the natural [using] step of a fold. The member refuses as set:of's
// members do: an admissible key scalar under (kind, image) identity.
fn set_native_add_remove(args []cx.Node, verb string) cx.Node {
	if args.len != 2 {
		return set_err('[\$set:${verb}] wrong arity — expected a set and a member, got ${args.len} argument(s)')
	}
	if is_err_node(args[1]) {
		return args[1]
	}
	// cx-core-code#133: an int member onto a grown set of ints goes to the
	// int set store (cx map_grow.v) — 8 B a member, probed by the int, no key
	// image built
	if verb == 'add' {
		if v := set_plain_int(args[1]) {
			if res, _ := cx.map_set_add_int(meta_unwrap(args[0]), v) {
				return res
			}
		}
	}
	// the operand is checked here, its entries read only below the grown-set
	// path: entries() of a chunked set (the key-only store) builds every
	// member's entry, so reading them first made each add O(n) and a fold of
	// n adds quadratic (https://github.com/cx-home/cx-core-code/issues/468)
	ua := meta_unwrap(args[0])
	if !ua.is_map_node() {
		return set_err('[\$set:${verb}] ${set_operand_msg}')
	}
	kind, image := map_native_key_of(args[1]) or {
		return set_member_refusal(verb, 0, args[1])
	}
	// cx-private#1843 §12: set:add onto a grown set (cx.map_set_shaped)
	// probes the kind-qualified index and appends an absent member in
	// amortized O(1) (cx map_grow.v) — a fold of n adds is linear, as
	// map:put's is; a present member answers the set itself (it stays
	// where it is).
	if verb == 'add' {
		if cx.map_set_shaped(ua) {
			cur := ua.map_node()
			if cur.idx != unsafe { nil } {
				// (kind, image) is the member's normalized identity
				// (map_native_key_of), so kind + NUL + image IS the new
				// entry's map_index_key — built once, for the probe and the
				// append (cx-core-code#133)
				qk := kind + '\x00' + image
				if _ := cur.idx.kind_pos(qk, cur.len()) {
					return ua
				}
				return cx.map_append_absent_q(ua, cx.mk_entry_kind(kind, image, cx.mk_bool(true)),
					qk)
			}
		}
	}
	entries := ua.map_node().entries()
	mut out := []cx.MapEntry{cap: entries.len + 1}
	mut found := false
	for e in entries {
		if map_native_key_is(e, kind, image) {
			found = true
			if verb == 'remove' {
				continue
			}
		}
		out << set_member_entry(e)
	}
	if verb == 'add' && !found {
		out << cx.mk_entry_kind(kind, image, cx.mk_bool(true))
	}
	// a grown answer once wide (cx.map_growable), so the next add takes the
	// amortized path above (cx-private#1843 §12)
	return cx.map_growable(out)
}

fn set_two(args []cx.Node, verb string) !([]cx.MapEntry, []cx.MapEntry) {
	if args.len != 2 {
		return error('[\$set:${verb}] wrong arity — expected two sets, got ${args.len} argument(s)')
	}
	a := set_operand(args[0], verb)!
	b := set_operand(args[1], verb)!
	return a, b
}

// set:union — `a`'s members in its order, then `b`'s new members in its order.
//
// cx-private#1820 §2 (gap-267): when `a` is a grown map whose every entry is
// already a set member (cx.map_set_shaped — every wide union / set:of-grown
// answer is one), `a` IS the answer's prefix, and each new member of `b` is
// appended to it in amortized O(1) (cx map_grow.v): a union with a singleton
// costs O(1), not a copy of `a`, so a fold that adds one member per step is
// linear. Otherwise the answer is built as before, as a grown map.
fn set_native_union(args []cx.Node) cx.Node {
	a, b := set_two(args, 'union') or { return set_err(err.msg()) }
	ua := meta_unwrap(args[0])
	if cx.map_set_shaped(ua) {
		mut acc := ua
		for e in b {
			id := cx.map_index_key(e)
			cur := acc.map_node()
			if cur.idx != unsafe { nil } {
				if _ := cur.idx.kind_pos(id, cur.len()) {
					continue
				}
			} else {
				mut dup := false
				for ce in cur.entries() {
					if cx.map_index_key(ce) == id {
						dup = true
						break
					}
				}
				if dup {
					continue
				}
			}
			acc = cx.map_append_absent(acc, set_member_entry(e))
		}
		return acc
	}
	qa := set_index_of(args[0])
	mut ids := if qa == unsafe { nil } {
		set_ids(a)
	} else {
		map[string]bool{}
	}
	mut out := []cx.MapEntry{cap: a.len + b.len}
	for e in a {
		out << set_member_entry(e)
	}
	for e in b {
		id := cx.map_index_key(e)
		if set_has(qa, a.len, ids, id) {
			continue
		}
		ids[id] = true
		out << set_member_entry(e)
	}
	return cx.map_growable(out)
}

// set:intersection / set:difference — `a`'s members kept (or dropped) by
// membership in `b`, in `a`'s order.
fn set_native_filter(args []cx.Node, verb string) cx.Node {
	a, b := set_two(args, verb) or { return set_err(err.msg()) }
	qb := set_index_of(args[1])
	ids := if qb == unsafe { nil } {
		set_ids(b)
	} else {
		map[string]bool{}
	}
	keep := verb == 'intersection'
	mut out := []cx.MapEntry{cap: a.len}
	for e in a {
		if set_has(qb, b.len, ids, cx.map_index_key(e)) == keep {
			out << set_member_entry(e)
		}
	}
	return cx.mk_map(out)
}

// set:subset — every member of `a` is a member of `b`.
fn set_native_subset(args []cx.Node) cx.Node {
	a, b := set_two(args, 'subset') or { return set_err(err.msg()) }
	qb := set_index_of(args[1])
	ids := if qb == unsafe { nil } {
		set_ids(b)
	} else {
		map[string]bool{}
	}
	for e in a {
		if !set_has(qb, b.len, ids, cx.map_index_key(e)) {
			return cx.mk_bool(false)
		}
	}
	return cx.mk_bool(true)
}

// set_bound_value reads one closure bound from the options map: an int >= 1.
fn set_bound_value(v cx.Node, bound string) !i64 {
	x := meta_unwrap(v)
	if x.is_scalar_node() && cx.scalar_type_name_public(x.scalar_kind()) == 'int' {
		sv := x.scalar_value()
		if sv.is_int() && sv.int_value() >= 1 {
			return sv.int_value()
		}
	}
	return error('[\$set:closure] ${bound} must be an int >= 1 (set.md §4)')
}

// set-closure-bounds — the options map read into the two bounds in force,
// `(max-rounds, max-size)`: max-rounds defaults to 10,000 (RULED: 1174-b),
// max-size is 0 when absent (no size bound). An unknown option refuses — a
// misspelt bound silently ignored would be a bound nobody set.
fn set_native_closure_bounds(args []cx.Node) cx.Node {
	if args.len != 1 {
		return set_err('[\$set:closure] wrong arity for the options — expected one map')
	}
	o := meta_unwrap(args[0])
	if !o.is_map_node() {
		return set_err('[\$set:closure] the options must be a map — {max-rounds: N, max-size: M} (set.md §4)')
	}
	mut rounds := set_closure_default_rounds
	mut size := i64(0)
	for e in o.map_node().entries() {
		key := e.key_str()
		match key {
			'max-rounds' {
				rounds = set_bound_value(e.value, 'max-rounds') or { return set_err(err.msg()) }
			}
			'max-size' {
				size = set_bound_value(e.value, 'max-size') or { return set_err(err.msg()) }
			}
			else {
				return set_err('[\$set:closure] unknown option `${key}` — the options are max-rounds and max-size (set.md §4)')
			}
		}
	}
	return fp_mk_seq([cx.mk_int(rounds), cx.mk_int(size)])
}

// set-closure-new — one round's new members: the step's answer minus the
// members already seen, in the answer's order; one probe per candidate. The
// step must answer a set; an err it answers propagates as itself (the
// call-argument rule) before this native is reached.
fn set_native_closure_new(args []cx.Node) cx.Node {
	if args.len != 2 {
		return set_err('[\$set:closure] internal: set-closure-new takes the step answer and the seen set')
	}
	cand := meta_unwrap(args[0])
	if !cand.is_map_node() {
		return set_err('[\$set:closure] the step must answer a set — a map, whose keys are the candidate members (set.md §4)')
	}
	seen := set_operand(args[1], 'closure') or { return set_err(err.msg()) }
	qs := set_index_of(args[1])
	mut ids := if qs == unsafe { nil } {
		set_ids(seen)
	} else {
		map[string]bool{}
	}
	entries := cand.map_node().entries()
	mut out := []cx.MapEntry{cap: entries.len}
	for e in entries {
		id := cx.map_index_key(e)
		if set_has(qs, seen.len, ids, id) {
			continue
		}
		ids[id] = true
		out << set_member_entry(e)
	}
	return cx.mk_map(out)
}

// set-closure-grow — the set so far with one round's new members appended
// (`new` is disjoint from `seen` by construction: set-closure-new built it).
//
// The one place this module does not build its answer through cx.mk_map, and
// why: mk_map_node rebuilds a wide map's lookup index from EVERY entry, and
// that rebuild parses each key (map_normalized_key_image). Once per round
// over the whole set, it made the closure O(rounds × size) key parses — a
// 10,000-round closure took 144 s on box-2; cloning the index per round
// instead still took 7 s. So the index is HANDED OVER: the grown set takes
// seen's index with the new members' positions added — exactly what
// map_build_indexes computes over the grown entries (first position wins in
// every index; seen's entries keep their positions; a new member never
// collides with a seen one), recorded through the index's own append_entry
// (cx-core-data#87) — and seen's own index is dropped to nil. A nil index
// is always correct: it means "probe the ordered entries"
// (map_native_qindex, cx map_get), so seen still answers every lookup, only
// by scan, and no map is ever left holding an index that describes more
// entries than it has. The index is a lookup cache, not representation
// (cx MapNode), so no value changes. A set still under the index threshold,
// or one crossing it with no index yet, goes through cx.mk_map as usual.
fn set_native_closure_grow(args []cx.Node) cx.Node {
	if args.len != 2 {
		return set_err('[\$set:closure] internal: set-closure-grow takes the seen set and the new members')
	}
	seen := set_operand(args[0], 'closure') or { return set_err(err.msg()) }
	fresh := set_operand(args[1], 'closure') or { return set_err(err.msg()) }
	if fresh.len == 0 {
		return meta_unwrap(args[0])
	}
	mut entries := []cx.MapEntry{cap: seen.len + fresh.len}
	entries << seen
	entries << fresh
	mut qs := set_index_of(args[0])
	// a shape-shared seen set (cx-core-data#91) has no MapNode to hand over,
	// and the index its entry view answers is its shape's, shared by every
	// record of the shape: never written here, so it is rebuilt as usual
	if qs == unsafe { nil } || entries.len < cx.map_index_threshold
		|| meta_unwrap(args[0]).map_is_shaped() {
		return cx.mk_map(entries)
	}
	if qs.grow != unsafe { nil } {
		// A grown map's index is shared by every value grown from its buffer
		// (cx map_grow.v): it is never handed over. Rebuild as a grown map.
		return cx.map_growable(entries)
	}
	// Each member through the index's own append (cx-core-data#87): an
	// int-keyed set's index is one int-keyed table, not the two string maps,
	// and append_entry records a member in whichever the index holds.
	for i, e in fresh {
		qs.append_entry(e, seen.len + i) or {
			// seen's index may already hold a member seen does not: drop it
			// (nil = scan) and build the grown set afresh
			meta_unwrap(args[0]).map_node_mut().idx = unsafe { nil }
			return cx.map_growable(entries)
		}
	}
	mut old := meta_unwrap(args[0]).map_node_mut()
	old.idx = unsafe { nil }
	// A fresh map value nobody else holds, filled through the carrier's own
	// writable reference (cx map_node_mut).
	grown := cx.mk_empty_map()
	mut mn := grown.map_node_mut()
	mn.es = entries
	mn.idx = qs
	return grown
}

// set-closure-reached — the module's one code (RULED: SETM-1): the closure
// reached the bound named, whose value in force is given, before a fixed
// point. The message names both, and says how to raise the bound, so a
// caller learns the knob from the refusal (1174-b).
fn set_native_closure_reached(args []cx.Node) cx.Node {
	if args.len != 2 {
		return set_err('[\$set:closure] internal: set-closure-reached takes the bound and its value')
	}
	bound := set_node_text(args[0])
	value := set_node_text(args[1])
	return mk_err(set_err_bound,
		'E_SET_BOUND_REACHED: [\$set:closure] reached ${bound} ${value} before a fixed point — the bound in force; pass {${bound}: N} to raise it')
}

// set_node_text is a scalar's or a text node's image (the bound's name and
// value as set.cx passes them).
fn set_node_text(n cx.Node) string {
	x := meta_unwrap(n)
	if x.is_text_node() {
		return x.text_node().value
	}
	if x.is_scalar_node() {
		return cx.scalar_value_str_public(x.scalar_value())
	}
	return ''
}
