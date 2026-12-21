module code

import cx
import math.bits

// stdlib_cx_scan.v — https://github.com/cx-home/cx-core-code/issues/457: two
// questions a caller asks of a whole element on every call, answered in one
// walk each, with no string built.
//
//   cx:texts-contain-any   (value, needles) → bool
//   cx:children-named      (value, name)    → bool
//
// The connector checks every call's rows for six needles (`://`, `handle:`, the
// credential handle, CR, LF, NUL). The cheapest cx form was one [$string] of the
// act and six [$str-contains] on it: 0.25 M instructions for a 200-row act — the
// string build copies some 400 short texts into one buffer, and each of the six
// passes reads the whole buffer again. texts-contain-any reads each text once,
// in place, for all the needles at once.
//
// THE LEAVES. texts-contain-any reads the texts [$string] concatenates — text
// nodes, raw text, scalars (a string as written, any other scalar as its
// canonical image), a secret as the redaction marker, never its value — and
// three more, because a check for a needle must not miss one the string form
// never shows: every attribute value, every item of a sequence or an array (the
// string form reads only a sequence's first), and every value of a map.
//
// THE BOUNDARY (done-when 3). Each leaf is matched on its own: a needle that
// would span the end of one text and the start of the next is NOT found. The
// string form finds it only because it glued two separate values together; a
// slot value is one text, and a needle the caller asks for is in a value or it
// is not. So the answer equals [$str-contains [$string $v] $needle] for every
// needle that sits inside one leaf the string form reads, and is true besides
// for a needle inside an attribute value, a later sequence item or a map value.
//
// An empty needle is in every text, as [$str-contains] answers: true.
//
// children-named answers whether every child ELEMENT of the value is named
// NAME — the question `[= [$count $v/*] [$count $v/name]]` asks, which builds
// two sequences (0.19 M instructions and 25 KB for a 200-row act). Items that
// are not elements (the act's leading scalar) are not children `*` selects, and
// are passed over; an element with no child element answers true.

// ts_max_needles — the needles one call holds in its fixed table (no
// allocation); a call with more is refused.
const ts_max_needles = 32

// ts_max_anchors — the distinct anchor bytes of 0x20 and above a text is
// tested for sixteen bytes at a time (cx_text_scan.c); a needle set with more
// is read a byte at a time. Every anchor byte below 0x20 (CR, LF, NUL) is one
// test: a byte below the highest of them.
const ts_max_anchors = 4

// the block test (cx_text_scan.c): whether a byte of the text is below BELOW
// or one of four anchor bytes
#include "cx_text_scan.c"

fn C.cx_ts_any(p &u8, n int, below u8, a0 u8, a1 u8, a2 u8, a3 u8, four int) int

// TextScan — the needles, each tested at one of its bytes (its ANCHOR, the
// rarest by ts_rare), and for each anchor byte the needles anchored on it. A
// text is tested sixteen bytes at a time for the anchor bytes (cx_ts_any); a
// text with one is read again byte by byte: one table read of a byte decides
// whether any needle can sit there, and only those needles are compared.
struct TextScan {
mut:
	first     [256]u32 // the needles (a bit each) anchored on the byte
	needles   [32]string
	off       [32]int // each needle's anchor offset
	n         int
	below     u8 // the highest anchor byte under 0x20, + 1; 0: none
	a0        u8
	a1        u8
	a2        u8
	a3        u8
	na        int
	blockwise bool = true // (no anchor of 0x20 and above: a0-a3 stay 0, below flags it)
	hit       bool
}

fn cx_mod_texts_contain_any(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100',
			'cx:texts-contain-any requires a VALUE and a NEEDLES argument (a string, or a sequence of strings)')
	}
	mut ts := TextScan{}
	nd := meta_unwrap(args[1])
	if nd.is_scalar_node() {
		s := ts_needle(nd) or {
			return mk_err('cx-err:CXER0100',
				'cx:texts-contain-any: NEEDLES must be a string or a sequence of strings')
		}
		ts.add(s)
	} else {
		items := s_join_members(nd) or {
			return mk_err('cx-err:CXER0100',
				'cx:texts-contain-any: NEEDLES must be a string or a sequence of strings')
		}
		if items.len > ts_max_needles {
			return mk_err('cx-err:CXER0100',
				'cx:texts-contain-any: ${items.len} needles, at most ${ts_max_needles}')
		}
		for i, it in items {
			s := ts_needle(meta_unwrap(it)) or {
				return mk_err('cx-err:CXER0100',
					'cx:texts-contain-any: needle ${i + 1} is not a string')
			}
			ts.add(s)
		}
	}
	if ts.hit {
		return cx.mk_bool(true)
	}
	if ts.n == 0 {
		return cx.mk_bool(false)
	}
	a0 := args[0]
	ts.walk(&a0)
	return cx.mk_bool(ts.hit)
}

fn ts_needle(n cx.Node) ?string {
	if !n.is_scalar_node() {
		return none
	}
	v := n.scalar_value()
	if !v.is_string() || n.scalar_kind() == .bytes_type {
		return none
	}
	return v.string_value()
}

fn (mut ts TextScan) add(s string) {
	if s.len == 0 {
		ts.hit = true // an empty needle is in every text
		return
	}
	a := ts.anchor(s)
	b := s[a]
	if ts.first[b] == 0 {
		if b < 0x20 {
			if b + 1 > ts.below {
				ts.below = b + 1
			}
		} else if ts.na < ts_max_anchors {
			match ts.na {
				0 { ts.a0, ts.a1, ts.a2, ts.a3 = b, b, b, b } // the unused ones repeat it
				1 { ts.a1, ts.a2, ts.a3 = b, b, b }
				2 { ts.a2, ts.a3 = b, b }
				else { ts.a3 = b }
			}
			ts.na++
		} else {
			ts.blockwise = false // more anchor bytes than the block test holds: bytes alone
		}
	}
	ts.first[b] |= u32(1) << ts.n
	ts.needles[ts.n] = s
	ts.off[ts.n] = a
	ts.n++
}

// anchor picks the byte of a needle the scan tests for: one an earlier needle
// is anchored on already (no new anchor), else a control byte, else a rare one
// (ts_rare), else the first. A datetime's ':' or a word's letters are common;
// `://` is tested at its '/'.
@[direct_array_access]
fn (ts &TextScan) anchor(s string) int {
	for i in 0 .. s.len {
		if ts.first[s[i]] != 0 {
			return i
		}
	}
	for i in 0 .. s.len {
		if s[i] < 0x20 {
			return i
		}
	}
	for i in 0 .. s.len {
		if ts_rare(s[i]) {
			return i
		}
	}
	return 0
}

// ts_rare answers whether a byte is uncommon in the texts of an act: ASCII
// punctuation other than the separators of numbers, dates, names and prose
@[inline]
fn ts_rare(b u8) bool {
	return b > 0x20 && b < 0x7f && !b.is_alnum() && b !in [`:`, `-`, `.`, `,`, `_`, `'`, `"`]
}

// ts_payload_ptr / ts_payload_str read a node's payload union in place. The
// accessors (element(), scalar_value()) are calls the walk paid on every node —
// a third of its instructions (sample of the 200-row act, 12-15); the payload
// is the union at Node.u, an element's pointer or a string scalar's header.
@[inline]
fn ts_payload_ptr(n &cx.Node) voidptr {
	return unsafe { *(&voidptr(&u8(n) + __offsetof(cx.Node, u))) }
}

@[inline]
fn ts_payload_str(n &cx.Node) string {
	return unsafe { *(&string(&u8(n) + __offsetof(cx.Node, u))) }
}

// ts_element answers an element node's Element as element() does — a
// vector-backed array or a shaped record list (no items of its own, a meta)
// reads its flat twin through element()
@[inline]
fn ts_element(n &cx.Node) &cx.Element {
	p := unsafe { &cx.Element(ts_payload_ptr(n)) }
	if p.items.len == 0 && !isnil(p.meta) {
		return n.element()
	}
	return p
}

// walk visits the leaves of n until a needle is found
fn (mut ts TextScan) walk(n &cx.Node) {
	match n.nkind {
		.scalar_node {
			if n.flags & (cx.node_flag_big | cx.node_flag_dec) == 0 && n.is_string() {
				ts.text(ts_payload_str(n))
				return
			}
			v := n.scalar_value()
			if v.is_string() {
				ts.text(v.string_value())
			} else {
				ts.text(cx.scalar_value_str_public(v))
			}
		}
		.element {
			ts.element(ts_element(n))
		}
		.text_node {
			ts.text(n.text_node().value)
		}
		.raw_text_node {
			ts.text(n.raw_text_node().value)
		}
		.sequence_node {
			ts.items(n.sequence_node().items)
		}
		.array_node {
			ts.items(n.array_items())
		}
		.map_node {
			for e in n.map_entries() {
				ev := e.value
				ts.walk(&ev)
				if ts.hit {
					return
				}
			}
		}
		else {
			// any other kind: the text the string form reads of it
			ts.text(xpath_string_value(*n))
		}
	}
}

// element reads an element's attribute values and items: a secret is the
// redaction marker, never its value
fn (mut ts TextScan) element(el &cx.Element) {
	if el.name.len == secret_marker_name.len && el.name == secret_marker_name {
		ts.text(redaction_marker)
		return
	}
	ts.attrs(el)
	if !ts.hit {
		ts.items(el.items)
	}
}

@[direct_array_access]
fn (mut ts TextScan) attrs(el &cx.Element) {
	for k in 0 .. el.attrs.len {
		a := unsafe { &el.attrs[k] }
		if a.value.is_string() {
			ts.text(a.value.string_value())
		} else {
			ts.text(cx.scalar_value_str_public(a.value))
		}
		if ts.hit {
			return
		}
	}
}

// TsFrame — a list of items the walk is inside, and the next one to read
struct TsFrame {
	data voidptr
	n    int
	k    int
}

const ts_depth = 16

// items reads a list of nodes and everything under them in ONE loop: an
// element's items are entered on a small stack of frames (no call per element,
// past ts_depth levels a call), a plain string is read in place — a short one
// byte by byte right here — and only another kind of node calls walk. The act's
// rows are elements of elements of strings: a call per node was most of the
// cost of the walk (12-15 read: 140 instructions for [row 'a']).
@[direct_array_access]
fn (mut ts TextScan) items(list []cx.Node) {
	mut stack := [ts_depth]TsFrame{}
	mut sp := 0
	mut data := list.data
	mut n := list.len
	mut k := 0
	// the block test's bytes, held in registers for the whole walk
	blockwise := ts.blockwise
	below := ts.below
	a0 := ts.a0
	a1 := ts.a1
	a2 := ts.a2
	a3 := ts.a3
	four := ts.four()
	for {
		if k >= n {
			if sp == 0 {
				return
			}
			sp--
			data = stack[sp].data
			n = stack[sp].n
			k = stack[sp].k
			continue
		}
		it := unsafe { &cx.Node(&u8(data) + k * int(sizeof(cx.Node))) }
		k++
		mut s := ''
		if ts_plain_string(it) {
			s = ts_payload_str(it)
		} else if it.nkind == .element {
			el := ts_element(it)
			if el.name.len == secret_marker_name.len && el.name == secret_marker_name {
				ts.text(redaction_marker)
				if ts.hit {
					return
				}
				continue
			}
			if el.attrs.len > 0 {
				ts.attrs(el)
				if ts.hit {
					return
				}
			}
			if el.items.len == 1 && ts_plain_string(unsafe { &cx.Node(el.items.data) }) {
				// a leaf element of one string ([id 'o-1']): read here, no frame
				s = ts_payload_str(unsafe { &cx.Node(el.items.data) })
			} else {
				if el.items.len > 0 {
					if sp < ts_depth {
						stack[sp] = TsFrame{data, n, k}
						sp++
						data = el.items.data
						n = el.items.len
						k = 0
					} else {
						ts.items(el.items)
						if ts.hit {
							return
						}
					}
				}
				continue
			}
		} else {
			ts.walk(it)
			if ts.hit {
				return
			}
			continue
		}
		// the text s, tested right here (scan's reading, no call)
		if s.len > 0 && (!blockwise || C.cx_ts_any(s.str, s.len, below, a0, a1, a2, a3, four) != 0)
			&& ts.bytes(s) {
			return
		}
	}
}

// ts_plain_string answers whether a node is a string scalar whose payload is
// its string header (no big / decimal image to build)
@[inline]
fn ts_plain_string(it &cx.Node) bool {
	return it.nkind == .scalar_node && it.flags & (cx.node_flag_big | cx.node_flag_dec) == 0
		&& it.is_string()
}

// four answers whether the block test compares a2 and a3 (a set of more
// than two anchor bytes; with fewer they repeat a0 and a1)
@[inline]
fn (ts &TextScan) four() int {
	return if ts.na > 2 { 1 } else { 0 }
}

// scan reads one text and answers whether a needle is in it (ts.hit set):
// the block test first, the bytes only of a text it flags
fn (mut ts TextScan) scan(s string) bool {
	if s.len == 0 {
		return false
	}
	if ts.blockwise && C.cx_ts_any(s.str, s.len, ts.below, ts.a0, ts.a1, ts.a2, ts.a3, ts.four()) == 0 {
		return false
	}
	return ts.bytes(s)
}

// text reads one text off the items loop (an attribute, a map value, a deep
// node)
fn (mut ts TextScan) text(s string) {
	ts.scan(s)
}

// bytes reads s a byte at a time: a text the block test flags, or every text
// of a needle set with more anchor bytes than it holds
@[direct_array_access]
fn (mut ts TextScan) bytes(s string) bool {
	for j in 0 .. s.len {
		if ts.first[unsafe { s.str[j] }] != 0 && ts.at_pos(s, j) {
			ts.hit = true
			return true
		}
	}
	return false
}

// at_pos answers whether a needle sits with its anchor at byte i of s — only
// the needles anchored on that byte are tried (its mask), each refused on its
// first byte before any compare of the rest
@[direct_array_access]
fn (ts &TextScan) at_pos(s string, i int) bool {
	mut mask := ts.first[unsafe { s.str[i] }]
	for mask != 0 {
		k := bits.trailing_zeros_32(mask)
		mask &= mask - 1
		nd := ts.needles[k]
		st := i - ts.off[k]
		if st < 0 || st + nd.len > s.len {
			continue
		}
		if unsafe { s.str[st] != nd.str[0] } {
			continue
		}
		if nd.len == 1 || unsafe { C.memcmp(s.str + st + 1, nd.str + 1, usize(nd.len - 1)) } == 0 {
			return true
		}
	}
	return false
}

fn cx_mod_children_named(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:children-named requires a VALUE and a NAME argument')
	}
	nm := meta_unwrap(args[1])
	mut name := ts_needle(nm) or {
		return mk_err('cx-err:CXER0100', 'cx:children-named: NAME must be a string')
	}
	v := meta_unwrap(args[0])
	if !v.is_element() {
		return mk_err('cx-err:CXER0100', 'cx:children-named: VALUE must be an element')
	}
	items := ts_element(&v).items
	for k in 0 .. items.len {
		it := unsafe { &items[k] }
		if it.nkind != .element {
			continue
		}
		// the name only: no flat twin is read (element_head's rule)
		q := unsafe { &cx.Element(ts_payload_ptr(it)) }
		if q.name.str == name.str && q.name.len == name.len {
			continue
		}
		if q.name.len != name.len || !ts_same_bytes(q.name, name) {
			return cx.mk_bool(false)
		}
		name = q.name // the children's names are mostly one shared string

	}
	return cx.mk_bool(true)
}

// ts_same_bytes compares two strings of one length: a short one byte by byte
// in place (no call), a long one by memcmp
@[direct_array_access; inline]
fn ts_same_bytes(a string, b string) bool {
	if a.str == b.str {
		return true
	}
	if a.len > 16 {
		return unsafe { C.memcmp(a.str, b.str, usize(a.len)) } == 0
	}
	for i in 0 .. a.len {
		if unsafe { a.str[i] != b.str[i] } {
			return false
		}
	}
	return true
}
