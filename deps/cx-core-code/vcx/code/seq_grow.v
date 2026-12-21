module code

import cx
import sync.stdatomic

// ── a sequence built by splicing what was built (cx-private#2167) ────────────
//
// `([?splice $acc], $x)` answers a NEW sequence and leaves `$acc` as it was, so
// it copied `$acc` every time: a def that builds its answer by passing that
// literal to itself did n copies of up to n items — quadratic in bytes
// (cx-platform-store#161: audit.cx's builds grew 4x for each doubling). A
// sequence literal whose FIRST member is a splice of a sequence now grows that
// sequence's buffer in place when it can, by the same rule an array append
// follows (ArrGrow, stdlib_array.v; cx-private#1820 §1): the sequence carries
// its ArrGrow on its opaque slot and its items are the slice `buf[..len]`; a
// literal that adds k members to a value of length n whose items ARE the first
// n slots of the buffer claims slots n..n+k by moving the high-water mark from
// n to n+k atomically, writes them, and answers `buf[..n+k]`. The value spliced
// keeps its own slice, which still ends at n. A second growth of the same value
// loses the claim and copies into a fresh buffer of twice the new length, so no
// growth can observe or clobber another's members.
//
// A literal of fewer than arr_grow_min_cap members built from a value with no
// buffer is copied as before (a short literal pays no spare capacity).

// seq_grow_base reports whether v is a sequence a literal may grow from: a
// plain sequence (the marker, no attributes, no table), whose element carries
// no metadata or a growth buffer on its opaque slot.
fn seq_grow_base(v cx.Node) bool {
	if !v.is_element() {
		return false
	}
	el := v.element()
	if el.name != seq_marker_name || el.attrs.len > 0 || !isnil(el.table) || el.items.len == 0 {
		return false
	}
	if isnil(el.meta) {
		return true
	}
	ov := el.opaque() or { return false }
	// only seq_grow_publish puts a growth buffer on a sequence's opaque slot,
	// and it writes no other metadata
	return ov is ArrGrowBox
}

// seq_grow_publish answers the sequence of the buffer's first `len` slots;
// `flags` is the OR of its members' propagated bits, which the caller tracked.
// `meta` is the metadata of the value grown from, which holds the growth
// buffer and nothing else: every sequence of one buffer shares that one block
// (a fresh ElementMeta a growth was some 350 bytes); nil makes it.
fn seq_grow_publish(ov cx.OpaqueValue, meta &cx.ElementMeta, g &ArrGrow, len int, flags u16) cx.Node {
	mut el := cx.Element{
		name:  seq_marker_name
		attrs: unsafe { crun_no_attrs }
		items: g.buf[..len]
	}
	if isnil(meta) {
		el.set_opaque(ov)
	} else {
		el.meta = unsafe { meta }
	}
	return cx.mk_element_grown(el, flags)
}

// seq_grow_splice answers `([?splice base], *extra)` for a base seq_grow_base
// admits.
fn seq_grow_splice(base cx.Node, extra []cx.Node) cx.Node {
	bel := base.element()
	n := bel.items.len
	k := extra.len
	if k == 0 {
		// `([?splice $s])` is $s: a sequence is immutable to the program
		return base
	}
	mut xf := u16(0)
	for x in extra {
		xf |= x.pflags()
	}
	if r := arr_grow_of_named(base, seq_marker_name) {
		mut g := r.g
		if n + k <= g.buf.len && g.hw.compare_and_swap(u64(n), u64(n + k)) {
			// Slots n..n+k are ours alone: no other value ends past n in
			// this buffer, and every later claim starts at n+k.
			for i, x in extra {
				g.buf[n + i] = x
			}
			return seq_grow_publish(r.ov, bel.meta, g, n + k, base.pflags() | xf)
		}
	} else if n + k < arr_grow_min_cap {
		mut items := []cx.Node{cap: n + k}
		items << bel.items
		items << extra
		return cx.mk_element(cx.Element{
			name:  seq_marker_name
			attrs: unsafe { crun_no_attrs }
			items: items
		})
	}
	// A fresh buffer of twice the new length: the items, then the members
	// added, then free slots (never read: they lie past hw).
	cap := 2 * (n + k)
	mut buf := []cx.Node{len: cap}
	for i in 0 .. n {
		buf[i] = bel.items[i]
	}
	for i, x in extra {
		buf[n + i] = x
	}
	g := &ArrGrow{
		buf: buf
		hw:  stdatomic.new_atomic[u64](u64(n + k))
	}
	return seq_grow_publish(cx.OpaqueValue(ArrGrowBox{ g: g }), unsafe { nil }, g, n + k,
		base.pflags() | xf)
}

// tail_view answers `[$tail E]` for an element E of one item or more: the
// sequence of every item but the first, as a slice of E's own items — nothing
// copied (cx-private#2167: a def that walks a list by passing [$tail $xs] to
// itself copied the rest of the list every step, n²/2 copies). The slice is a
// V slice (cap == len), so a `<<` on any copy of it reallocates rather than
// writing into E's buffer, and it is no growth buffer's prefix, so a literal
// that splices it copies. Its propagated bits are E's when E is a plain
// sequence whose first item carries none (the OR of the rest is then the OR of
// all); otherwise the rest is scanned, as mk_element would.
//
// A view keeps its whole buffer alive, the items before it included (a tail
// held alone at the end of a long walk would pin the list it walked). So when
// the slots before the rest — the items already dropped, counted from the
// buffer's start — outnumber the rest, the rest is copied into a buffer of its
// own: a view never keeps more dropped slots than it names, and a walk copies
// n/2 + n/4 + … items in all, still linear.
fn tail_view(el &cx.Element, a0 cx.Node) cx.Node {
	mut rest := el.items[1..]
	if el.items.offset / int(sizeof(cx.Node)) + 1 > rest.len {
		rest = rest.clone()
	}
	mut f := u16(0)
	if el.name == seq_marker_name && isnil(el.table) && el.items[0].pflags() == 0 {
		f = a0.pflags()
	} else {
		for it in rest {
			f |= it.pflags()
			if f == cx.node_flag_propagated {
				break
			}
		}
	}
	return cx.mk_element_grown(cx.Element{
		name: seq_marker_name
		items: rest
	}, f)
}
