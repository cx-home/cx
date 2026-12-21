module code

import cx

// ── value order: strings and collections (cx-private#1809 §4, §5, §6, §25; GAPS-1) ──
//
// ONE order over the values the ordered comparisons, `$min` / `$max` and
// `$sort` read beyond numbers and durations:
//
//   * two STRINGS (string-typed scalars or untyped text; never atoms) order by
//     Unicode code point, the order `$sort` has always used for strings;
//   * two COLLECTIONS of the same kind — two arrays, or two sequences —
//     order LEXICOGRAPHICALLY: the first member pair that differs decides,
//     and a collection that is a proper prefix of the other is the lesser
//     (`[1, 9] < [2, 0]`, `[2] < [2, 0]`), the way Python's tuples compare;
//   * a member pair orders by this same rule recursively, numbers by exact
//     value on one number line (int / bigint / decimal / float — an int and a
//     float of one value are equal; decimal × float is the L44 refusal) and
//     durations by value.
//
// order_value_cmp is PARTIAL: none for a pair with no order (a string against
// a number, an array against a sequence, two elements, …) — the ordered
// comparisons and `$min` / `$max` refuse that pair by name. sort_value_cmp
// (below) is the TOTAL order `$sort` needs, which never refuses.

// order_collection_items answers the members of an array or a sequence (a
// finite lazy one included), and which of the two it is; none for every other
// value.
struct OrderColl {
	items  []cx.Node
	is_arr bool
}

fn order_collection_items(n_in cx.Node) ?OrderColl {
	n := meta_unwrap(n_in)
	if n.is_element() {
		el := n.element()
		if el.name == arr_marker_name {
			return OrderColl{ items: el.items, is_arr: true }
		}
		if (el.name == seq_marker_name || el.name == '') && el.attrs.len == 0 {
			return OrderColl{ items: el.items, is_arr: false }
		}
		return none
	}
	if n.is_array_node() {
		return OrderColl{ items: n.array_items(), is_arr: true }
	}
	if n.is_sequence_node() {
		return OrderColl{ items: n.sequence_node().items, is_arr: false }
	}
	// cx-core-code#403: a lazy sequence bounded by a finite source orders as
	// the Sequence it denotes (and prints as), as `=` compares it — so `<`,
	// `$min` / `$max` and `$sort` read a [?map] as its members. One that may
	// be unbounded is never forced here (it stays unorderable).
	if f := iter_seq_force(n) {
		if !f.failed {
			return OrderColl{ items: f.items, is_arr: false }
		}
	}
	return none
}

// order_string_of answers the text of a string-typed scalar or an untyped
// text node; none for atoms and every other kind.
fn order_string_of(n_in cx.Node) ?string {
	n := meta_unwrap(n_in)
	if n.is_text_node() {
		return n.text_node().value
	}
	if n.is_scalar_node() {
		if n.scalar_kind() == cx.ScalarType.atom_type {
			return none
		}
		v := n.scalar_value()
		if v.is_string() && n.scalar_kind() == cx.ScalarType.string_type {
			return v.string_value()
		}
	}
	return none
}

// order_string_cmp — code-point order (V's byte order over UTF-8 is exactly
// code-point order).
fn order_string_cmp(a string, b string) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

// order_number_cmp compares two numeric scalars by exact value; none when
// either is not a number or the pair is decimal × float (L44: cast is the
// only bridge).
fn order_number_cmp(a cx.Node, b cx.Node) ?int {
	an := order_scalar_num(a) or { return none }
	bn := order_scalar_num(b) or { return none }
	if (an.rank == 2 && bn.rank == 3) || (an.rank == 3 && bn.rank == 2) {
		return none
	}
	return sort_num_value_cmp(an, bn)
}

// order_scalar_num reads a BARE numeric scalar (no element atomization — a
// member of a collection is compared as itself).
fn order_scalar_num(n_in cx.Node) ?SortNum {
	n := meta_unwrap(n_in)
	if !n.is_scalar_node() {
		return none
	}
	return sort_num_of(n)
}

// order_value_cmp — the PARTIAL order above: -1 / 0 / +1, or none for a pair
// with no order.
fn order_value_cmp(a cx.Node, b cx.Node) ?int {
	if c := order_number_cmp(a, b) {
		return c
	}
	if ad := atomize_duration_ns(a) {
		if bd := atomize_duration_ns(b) {
			return if ad < bd { -1 } else if ad > bd { 1 } else { 0 }
		}
	}
	// cx-private#1876: two times of day order by their clock.
	if at := atomize_tod_ns(a) {
		if bt := atomize_tod_ns(b) {
			return if at < bt { -1 } else if at > bt { 1 } else { 0 }
		}
	}
	if as_ := order_string_of(a) {
		if bs := order_string_of(b) {
			return order_string_cmp(as_, bs)
		}
		return none
	}
	ac := order_collection_items(a) or { return none }
	bc := order_collection_items(b) or { return none }
	if ac.is_arr != bc.is_arr {
		return none
	}
	ai := ac.items
	bi := bc.items
	n := if ai.len < bi.len { ai.len } else { bi.len }
	for i in 0 .. n {
		c := order_value_cmp(ai[i], bi[i]) or { return none }
		if c != 0 {
			return c
		}
	}
	return if ai.len < bi.len { -1 } else if ai.len > bi.len { 1 } else { 0 }
}

// order_kind_name names a value's kind for the refusal of a pair with no
// order.
fn order_kind_name(n cx.Node) string {
	if oc := order_collection_items(n) {
		return if oc.is_arr { 'an array' } else { 'a sequence' }
	}
	if _ := order_string_of(n) {
		return 'a string'
	}
	return ordered_operand_kind(n)
}

// ordered_cmp_nonnumeric is the ordered comparisons' arm past numbers and
// durations (§4, §5): two strings, or two arrays / two sequences compared
// lexicographically. A single-item sequence wrapper reads as its member
// first (the atomization `<` applies to numbers). none when the pair has no
// order — the caller then refuses as before.
fn ordered_cmp_nonnumeric(a cx.Node, b cx.Node) ?int {
	if c := order_value_cmp(a, b) {
		return c
	}
	au := order_unwrap_single(a)
	bu := order_unwrap_single(b)
	if c := order_value_cmp(au, bu) {
		return c
	}
	return none
}

fn order_unwrap_single(n cx.Node) cx.Node {
	if oc := order_collection_items(n) {
		if !oc.is_arr && oc.items.len == 1 {
			return oc.items[0]
		}
	}
	return n
}

// ordered_cmp_apply turns a -1 / 0 / +1 order into the operator's answer.
fn ordered_cmp_apply(op string, c int) bool {
	return match op {
		'<' { c < 0 }
		'<=' { c <= 0 }
		'>' { c > 0 }
		'>=' { c >= 0 }
		else { false }
	}
}

// ordered_cmp_refusal is the refusal when a pair has no order: it names the
// offending operand as before when one side is not orderable at all, and
// both kinds when each is orderable but not against the other.
fn ordered_cmp_refusal(op string, a cx.Node, b cx.Node, bad cx.Node) cx.Node {
	a_ok := order_orderable(a)
	b_ok := order_orderable(b)
	if a_ok && b_ok {
		return mk_err('cx-err:CXER0100',
			'[${op}] ${order_kind_name(a)} and ${order_kind_name(b)} have no order between them; ordered comparison reads numbers, durations, two strings (code-point order) or two arrays / two sequences (member by member)')
	}
	return ordered_cmp_operand_err(op, bad)
}

// ── the TOTAL order $sort reads for members it cannot otherwise order ──
//
// sort_value_cmp extends order_value_cmp to every pair so a sort never
// refuses and never depends on input order: numbers first (by value), then
// durations, then strings, then every other scalar by its canonical text,
// then arrays, then sequences (each lexicographic, members by this same total
// order), then every other node by its canonical text.
fn sort_value_band(n cx.Node) int {
	if _ := order_scalar_num(n) {
		return 0
	}
	if _ := atomize_duration_ns(n) {
		if meta_unwrap(n).is_scalar_node() {
			return 1
		}
	}
	if _ := order_string_of(n) {
		return 2
	}
	if meta_unwrap(n).is_scalar_node() {
		return 3
	}
	if oc := order_collection_items(n) {
		return if oc.is_arr { 4 } else { 5 }
	}
	return 6
}

fn sort_value_cmp(a cx.Node, b cx.Node) int {
	ba := sort_value_band(a)
	bb := sort_value_band(b)
	if ba != bb {
		return if ba < bb { -1 } else { 1 }
	}
	match ba {
		0 {
			an := order_scalar_num(a) or { return 0 }
			bn := order_scalar_num(b) or { return 0 }
			return sort_num_value_cmp(an, bn)
		}
		1 {
			ad := atomize_duration_ns(a) or { return 0 }
			bd := atomize_duration_ns(b) or { return 0 }
			return if ad < bd { -1 } else if ad > bd { 1 } else { 0 }
		}
		2 {
			as_ := order_string_of(a) or { return 0 }
			bs := order_string_of(b) or { return 0 }
			return order_string_cmp(as_, bs)
		}
		4, 5 {
			ai := (order_collection_items(a) or { return 0 }).items
			bi := (order_collection_items(b) or { return 0 }).items
			n := if ai.len < bi.len { ai.len } else { bi.len }
			for i in 0 .. n {
				c := sort_value_cmp(ai[i], bi[i])
				if c != 0 {
					return c
				}
			}
			return if ai.len < bi.len { -1 } else if ai.len > bi.len { 1 } else { 0 }
		}
		else {
			// cx-private#1876: two times of day by their clock, not their text.
			if at := atomize_tod_ns(a) {
				if bt := atomize_tod_ns(b) {
					return if at < bt { -1 } else if at > bt { 1 } else { 0 }
				}
			}
			return order_string_cmp(render_node(a), render_node(b))
		}
	}
}

// order_orderable reports whether a value has an order at all (a number, a
// string, an array or a sequence) — used only to word the refusal.
fn order_orderable(n cx.Node) bool {
	if _ := order_string_of(n) {
		return true
	}
	if _ := atomize_tod_ns(n) {
		return true
	}
	if _ := order_collection_items(n) {
		return true
	}
	_, _ := atomize_numeric(n) or { return false }
	return true
}

// minmax_by_value_order is `$min` / `$max` past the numeric fold (GAPS-1,
// cx-private#1809 §6): none when EVERY item classifies as a number (the
// numeric fold, unchanged, answers); otherwise the least / greatest item by
// order_value_cmp — strings by code point, arrays / sequences
// lexicographically — read through the same one-child atomization the
// numeric fold applies, or CXER0100 naming the first pair with no order. An
// err member is the answer, unchanged (§24 — errors are values).
fn minmax_by_value_order(name string, items []cx.Node) ?cx.Node {
	mut all_num := true
	for raw in items {
		if is_err_value(raw) {
			return raw
		}
		if _ := agg_classify(raw) {
			continue
		}
		all_num = false
	}
	if all_num {
		return none
	}
	mut best := minmax_atomize(items[0])
	for i in 1 .. items.len {
		it := minmax_atomize(items[i])
		c := order_value_cmp(it, best) or {
			return mk_err('cx-err:CXER0100',
				'\$${name}: ${order_kind_name(best)} and ${order_kind_name(it)} have no order between them — \$${name} reads numbers, or strings (code-point order), or arrays / sequences (member by member), never a mix')
		}
		if (name == 'max' && c > 0) || (name == 'min' && c < 0) {
			best = it
		}
	}
	return best
}

// minmax_atomize reads an element holding exactly one scalar or text item as
// that item (the attribute / labeled-field shape the numeric fold atomizes).
fn minmax_atomize(raw cx.Node) cx.Node {
	n := meta_unwrap(raw)
	if n.is_element() {
		el := n.element()
		if el.name != arr_marker_name && el.name != seq_marker_name && el.name != ''
			&& el.items.len == 1 {
			only := el.items[0]
			if only.is_scalar_node() || only.is_text_node() {
				return only
			}
		}
	}
	return n
}
