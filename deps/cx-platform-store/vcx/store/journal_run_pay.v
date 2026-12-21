@[has_globals]
module store

// journal_run_pay.v — cx-platform-store#151 piece P11 jrn-payload-direct (ADDENDUM 6 F1,
// design-store151d). A laned append's payload — the event's strict-canonical text and its
// content address — written in one pass from the node and hashed with the ARMv8 SHA-256 block
// (crypto.sha256's own v_sha256_block_arm64, as the entry writer JrnRunCanon does), with no
// render-then-hash. The node lane it replaces for these events (jrn_run_payload_node ->
// cx.NodeHashScratch.hash_doc) walks the node three times (jrn_run_exact, then the core's
// canonical_pass_inert_as and canonical_emit_direct), emits it into a builder and hashes it with
// a scalar SHA-256 written in V: ~17 K instructions of the 12,000-row's record, 33 % of a file://
// append on the appending thread (ADDENDUM 6's profile).
//
// The class is narrow and inside jrn_run_exact's, so every byte is the emitter's by a rule that
// can be read off cx-core-data's emitter_cx.v; anything else answers none and takes
// jrn_run_payload_node as before:
//   - an element with no metadata and no table, its name store_plain_name;
//   - attributes: a plain run (cx_text_is_plain_run's bytes) as a string, bare when
//     cx_would_autotype refuses it and quoted `'…'` when it is ASCII digits only (a string such as
//     '0' or '007': no date-time, no time, so no canonical pass writes it); an atom whose name is
//     store_plain_name and not true / false / null (`op=:create`); an int typed inline (its digits);
//     a UTC instant, quoted, its fraction's end zeros trimmed as the date-time pass trims them; any other string no pass respells, as the
//     core spells it (attr_core, cx-platform-store#213);
//   - a body of child elements only (the emitter's multiline lane: the head, a newline, each
//     child two spaces deeper, then `]` at the element's depth), or of ONE item: a text or string
//     scalar that is a plain run (bare, or `'…'` when it would auto-type and is ASCII), an int
//     (its digits), a bool or an atom (`:` and a dotted run of plain names); or several items, the
//     inline lane: child elements, runs and atoms one space apart, and ints and bools where a
//     child element is among them (`inline`).
// The text ends with the one LF the address covers (hash_doc's bytes). A batch writer
// (jrn_run_all_payloads) checks its first answer against jrn_run_payload_node and falls back for
// the batch if they differ (as JrnRunCanon checks a page's first entry against the node lane);
// a single append checks one call in 256. journal_run_pay_151_test.v holds the bytes and the
// address equal to today's over the corpus. g_jrn_run_exp bit 8 turns the writer off.

import cx
import crypto.sha256

// JrnPayW — one writer's buffer (`p`, `cap` bytes, `pos` written: raw bytes written in place, no
// array push a byte) and the block its answers are carved out of (blk_size 0: each answer an
// allocation of its own, for a single append)
struct JrnPayW {
mut:
	p        &u8 = unsafe { nil }
	cap      int
	pos      int
	blk      &u8 = unsafe { nil }
	left     int
	tblk     &u8 = unsafe { nil } // a batch's texts, in blocks of their own
	tleft    int
	more     int // a batch's events whose address is not carved yet (0: not known)
	blk_size int
	off      bool
	checked  bool
}

__global g_jrn_pay_seen = u32(0)

// g_jrn_pay_node — the payloads the direct writer did not answer, which took the node path
// (cx-platform-fabric#33: the count of a body's shape the writer refuses; the check of one call
// in 256 is not in it)
__global g_jrn_pay_node = u64(0)

// g_jrn_pay_walk — the direct writer's walks of an event node (pay: one render into its buffer;
// connector#55 P10's kept payload makes none, journal_run_kept_55_test.v)
__global g_jrn_pay_walk = u64(0)

const jrn_pay_block = 8192

// jrn_pay_batch — a writer for the events of one append-all
fn jrn_pay_batch() JrnPayW {
	return JrnPayW{
		p:        unsafe { &u8(malloc_noscan(1024)) }
		cap:      1024
		blk_size: jrn_pay_block
	}
}

// jrn_run_payload — the payload's strict-canonical text and its address (the direct writer's
// when it answers, else jrn_run_payload_node's); none over the lane bound
fn jrn_run_payload(event cx.Node) ?(string, string) {
	g_jrn_pay_seen++
	// the buffer on the stack (a record's text and its padding fit; a bigger one moves to the heap)
	mut sb := [512]u8{}
	mut w := JrnPayW{
		p:       unsafe { &sb[0] }
		cap:     512
		checked: g_jrn_pay_seen & 255 != 1
	}
	return jrn_run_payload_w(mut w, event)
}

// jrn_run_payload_w — jrn_run_payload over a writer `w` held by the caller
fn jrn_run_payload_w(mut w JrnPayW, event cx.Node) ?(string, string) {
	// connector#55 P10: a publish whose reader kept its received canonical text is hashed as it
	// came (journal_run_kept.v), with no walk of the node
	if g_jrn_kept_live > 0 {
		if t, a := jrn_run_payload_kept(mut w, event) {
			return t, a
		}
	}
	if g_jrn_run_exp & 10 == 0 && !w.off {
		if t, a := w.pay(event) {
			if w.checked {
				return t, a
			}
			w.checked = true
			ot, oa := jrn_run_payload_node(event) or {
				w.off = true
				return none
			}
			if ot == t && oa == a {
				return t, a
			}
			w.off = true
			return ot, oa
		}
	}
	g_jrn_pay_node++
	return jrn_run_payload_node(event)
}

// pay — the event's text and address, or none (not this writer's class, or over the lane bound)
@[direct_array_access]
fn (mut w JrnPayW) pay(n cx.Node) ?(string, string) {
	g_jrn_pay_walk++
	w.pos = 0
	if !w.el(n, 0) {
		return none
	}
	tl := w.pos
	if tl > jrn_run_payload_max {
		return none
	}
	// SHA-256 padding after the text (the text is copied out before the buffer is reused)
	total := (tl + 8) / 64 * 64 + 64
	w.room(total - tl)
	unsafe {
		w.p[tl] = 0x80
		// the zeros a word at a time (at most eight stores; the last may reach into the length,
		// written after them), then the length in bits, big-endian
		zero := u64(0)
		for i := tl + 1; i < total - 8; i += 8 {
			vmemcpy(w.p + i, &zero, 8)
		}
		bits := jrn_pay_be64(u64(tl) << 3)
		vmemcpy(w.p + total - 8, &bits, 8)
	}
	mut st := [u32(0x6A09E667), 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C,
		0x1F83D9AB, 0x5BE0CD19]!
	if !jrn_sha256_blocks(&st[0], w.p, usize(total / 64)) {
		// not this machine's step: crypto.sha256 over the text
		d := sha256.sum256(unsafe { w.p.vbytes(tl) })
		for i in 0 .. 8 {
			st[i] = (u32(d[4 * i]) << 24) | (u32(d[4 * i + 1]) << 16) | (u32(d[4 * i + 2]) << 8) | u32(d[
				4 * i + 3])
		}
	}
	tag := cx.cx_default_hash_algo
	al := tag.len + 1 + 64
	// the text never shares a block with the address: a mem:// frame keeps the text and kept the
	// address too (connector#55 P2), an answered entry keeps the address and kept the text too
	// (https://github.com/cx-home/v/issues/125 V10: ~100 bytes a record of a kept answer)
	p := w.take(al + 1)
	if w.more > 0 {
		w.more--
	}
	unsafe {
		vmemcpy(p, tag.str, tag.len)
		p[tag.len] = `:`
		// the hex digits eight at a time (jrn_pay_hex8: a word's nibbles spread to bytes, the
		// digits added in one step; a string index is a bounds test a digit)
		mut h := p + tag.len + 1
		for k in 0 .. 8 {
			jrn_pay_hex8(h, st[k])
			h += 8
		}
		p[al] = 0
		q := w.take_text(tl + 1)
		vmemcpy(q, w.p, tl)
		q[tl] = 0
		return q.vstring_literal_with_len(tl), p.vstring_literal_with_len(al)
	}
}

// jrn_pay_hex8 — the eight lowercase hex digits of `x`, most significant first, written at `dst`
// (its nibbles spread one to a byte, each digit `0` + n, plus 39 where n > 9, in one u64)
@[inline]
fn jrn_pay_hex8(dst &u8, x u32) {
	mut v := u64(x)
	v = ((v & 0xFFFF0000) << 16) | (v & 0xFFFF)
	v = ((v & 0x0000FF000000FF00) << 8) | (v & 0x000000FF000000FF)
	v = ((v & 0x00F000F000F000F0) << 4) | (v & 0x000F000F000F000F)
	// byte i holds nibble i (the least significant first): the digits, then stored big-endian
	gt9 := ((v + 0x0606060606060606) >> 4) & 0x0101010101010101
	v += 0x3030303030303030 + gt9 * 39
	v = jrn_pay_be64(v)
	unsafe { vmemcpy(dst, &v, 8) }
}

// jrn_pay_be64 — `x` as a store writes it big-endian (byte-reversed on a little-endian host)
@[inline]
fn jrn_pay_be64(x u64) u64 {
	$if big_endian {
		return x
	} $else {
		mut v := ((x & 0x00FF00FF00FF00FF) << 8) | ((x >> 8) & 0x00FF00FF00FF00FF)
		v = ((v & 0x0000FFFF0000FFFF) << 16) | ((v >> 16) & 0x0000FFFF0000FFFF)
		return (v << 32) | (v >> 32)
	}
}

// take — `need` bytes out of the writer's block (pointer-free; never written again once carved)
fn (mut w JrnPayW) take(need int) &u8 {
	if w.blk_size == 0 || need > w.blk_size {
		return unsafe { &u8(malloc_noscan(isize(need))) }
	}
	if need > w.left {
		// an address has one size: the batch's last block holds the addresses still to come
		// (1,000 of them fill nine blocks and 272 bytes of a tenth)
		size := if w.more > 0 && w.more < w.blk_size / need { w.more * need } else { w.blk_size }
		w.blk = unsafe { &u8(malloc_noscan(isize(size))) }
		w.left = size
	}
	p := w.blk
	unsafe {
		w.blk = w.blk + need
	}
	w.left -= need
	return p
}

// room — `n` more bytes in the buffer (a full one moves to a heap buffer twice as big)
@[inline]
fn (mut w JrnPayW) room(n int) {
	if w.pos + n > w.cap {
		w.grow(n)
	}
}

fn (mut w JrnPayW) grow(n int) {
	mut c := w.cap * 2
	for c < w.pos + n {
		c *= 2
	}
	np := unsafe { &u8(malloc_noscan(isize(c))) }
	unsafe { vmemcpy(np, w.p, w.pos) }
	w.p = np
	w.cap = c
}

@[inline]
fn (mut w JrnPayW) b(c u8) {
	w.room(1)
	unsafe {
		w.p[w.pos] = c
	}
	w.pos++
}

@[inline]
fn (mut w JrnPayW) put(s string) {
	w.room(s.len)
	unsafe { vmemcpy(w.p + w.pos, s.str, s.len) }
	w.pos += s.len
}

// end — `]` and the LF that closes an element
@[inline]
fn (mut w JrnPayW) end() {
	w.room(2)
	unsafe {
		w.p[w.pos] = `]`
		w.p[w.pos + 1] = `\n`
	}
	w.pos += 2
}

fn (mut w JrnPayW) ind(depth int) {
	w.room(2 * depth + 8)
	unsafe {
		sp := u64(0x2020202020202020)
		for k := 0; k < 2 * depth; k += 8 {
			vmemcpy(w.p + w.pos + k, &sp, 8)
		}
	}
	w.pos += 2 * depth
}

// digits — an i64 as cx_scalar / str_value write it (counted, then written from the last digit
// back, in place)
fn (mut w JrnPayW) digits(n i64) {
	mut v := if n < 0 { u64(0) - u64(n) } else { u64(n) }
	mut k := 1
	for t := v; t >= 10; t /= 10 {
		k++
	}
	if n < 0 {
		k++
	}
	w.room(k)
	unsafe {
		mut q := w.p + w.pos + k
		for {
			q--
			*q = u8(`0` + v % 10)
			v /= 10
			if v == 0 {
				break
			}
		}
		if n < 0 {
			q--
			*q = `-`
		}
	}
	w.pos += k
}

// jrn_pay_name_to — store_plain_name(s) checked as its bytes are copied to `dst` (the caller
// holds the room): one table load a byte (jrn_pay_cp); false: not a plain name (what was written is
// dropped with the answer)
@[inline]
fn jrn_pay_name_to(dst &u8, s string) bool {
	if s.len == 0 || !jrn_pay_letter(unsafe { s.str[0] }) {
		return false
	}
	return jrn_pay_cp(dst, s, false)
}

// jrn_pay_run_to — jrn_pay_plain_run(s) checked as its bytes are copied to `dst` (the caller
// holds the room); false: not a plain run
@[inline]
fn jrn_pay_run_to(dst &u8, s string) bool {
	if s.len == 0 {
		return false
	}
	c0 := unsafe { s.str[0] }
	if !(jrn_pay_letter(c0) || (c0 >= `0` && c0 <= `9`) || c0 == `.` || c0 == `_` || c0 >= 0x80) {
		return false
	}
	return jrn_pay_cp(dst, s, true)
}

// jrn_pay_cls — a byte's class: bit 1 a name's byte after its first (store_plain_name: a letter, a
// digit, `-`, `_`), bit 2 a plain run's after its first (jrn_pay_plain_run: those and `.`, `+`,
// `:`, `/`, any byte over 0x7f)
const jrn_pay_cls = [u8(0), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 3, 2, 2, 3, 3, 3, 3, 3, 3, 3,
	3, 3, 3, 2, 0, 0, 0, 0, 0, 0, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
	3, 3, 3, 3, 3, 0, 0, 0, 0, 3, 0, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
	3, 3, 3, 3, 3, 3, 0, 0, 0, 0, 0, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2]!

// jrn_pay_cp — the bytes of `s` after its first checked against jrn_pay_cls (bit 1, or 2 when
// `run`) as all of it is copied to `dst`: one table load a byte
@[direct_array_access]
fn jrn_pay_cp(dst &u8, s string, run bool) bool {
	bit := if run { u8(2) } else { u8(1) }
	src := s.str
	unsafe {
		dst[0] = src[0]
		for i in 1 .. s.len {
			c := src[i]
			if jrn_pay_cls[c] & bit == 0 {
				return false
			}
			dst[i] = c
		}
	}
	return true
}

// jrn_pay_letter — `c` is an ASCII letter
@[inline]
fn jrn_pay_letter(c u8) bool {
	l := c | 0x20
	return l >= `a` && l <= `z`
}

// jrn_pay_tfn — `s` is true, false or null (what a plain run led by an ASCII letter re-types as)
@[inline]
fn jrn_pay_tfn(s string) bool {
	return (s.len == 4 && (s == 'true' || s == 'null')) || (s.len == 5 && s == 'false')
}

// el — cx_emit_element(e, depth, false) for this writer's class; false: not its class
fn (mut w JrnPayW) el(n cx.Node, depth int) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	if !isnil(e.meta) || !isnil(e.table) {
		return false
	}
	// the indentation (eight spaces a store), `[` and the name (store_plain_name checked as it
	// is copied), and room for a `]` LF after it
	nl := e.name.len
	ind := 2 * depth
	w.room(ind + nl + 10)
	unsafe {
		mut q := w.p + w.pos
		sp := u64(0x2020202020202020)
		for k := 0; k < ind; k += 8 {
			vmemcpy(q + k, &sp, 8)
		}
		q += ind
		*q = `[`
		if !jrn_pay_name_to(q + 1, e.name) {
			return false
		}
		w.pos += ind + 1 + nl
	}
	for i in 0 .. e.attrs.len {
		if !w.attr(unsafe { &e.attrs[i] }) {
			return false
		}
	}
	if e.items.len == 0 {
		// `[name]` and `[name attrs]` alike (the body separator is taken back)
		w.end()
		return true
	}
	if e.items.len > 1 && jrn_pay_mixed(e.items) {
		return w.inline(e.items)
	}
	it := e.items[0]
	if it.is_element() {
		// child elements and no text: the multiline lane
		w.b(`\n`)
		for c in e.items {
			if !w.el(c, depth + 1) {
				return false
			}
		}
		w.ind(depth)
		w.end()
		return true
	}
	if e.items.len != 1 {
		return false
	}
	w.b(` `)
	match it.kind() {
		.text_node {
			if !w.text(it.text_node().value) {
				return false
			}
		}
		.scalar_node {
			// scalar_node()'s data_type is the node's skind: read once, the value once
			k := it.skind
			v := it.scalar_value()
			if k == .string_type && v.is_string() {
				if !w.text(v.string_value()) {
					return false
				}
			} else if k == .int_type && v.is_int() {
				w.digits(v.int_value())
			} else if k == .bool_type && v.kind() == .bool_kind {
				w.put(if v.bool_value() { 'true' } else { 'false' })
			} else if k == .atom_type {
				if !w.atom(it) {
					return false
				}
			} else {
				return false
			}
		}
		else {
			return false
		}
	}

	w.end()
	return true
}

// jrn_pay_mixed — a body of more than one item that is not child elements only: the
// emitter's inline lane (cx_emit_element: has_text, so not the multiline one)
fn jrn_pay_mixed(items []cx.Node) bool {
	for it in items {
		if !it.is_element() {
			return true
		}
	}
	return false
}

// inline — cx_write_inline_body(items, false, false) for a body of child elements and
// string / text runs (https://github.com/cx-home/cx-platform-connector/issues/55 P2: the
// fabric row's `[do 'order-events/publish-order' [order k='1' '…']]`, rendered and parsed
// again by the classic canonical pass, ~0.7 M instructions a 1 KB publish on the daemon):
// the head's body separator, the items one space apart, each child element as
// cx_emit_element(item, 0, false) writes it with its trailing LF taken back, each run quoted
// as a run with a sibling beside it (cx_body_text_run(s, true): cx_choose_quote) — and `]`.
// Any other item (a float, a comment, a hole, an entity, a run the canonical pass could
// respell) is not this writer's class.
fn (mut w JrnPayW) inline(items []cx.Node) bool {
	mut nested := false // a child element is known to be among the items
	w.b(` `)
	for i, it in items {
		if i > 0 {
			w.b(` `)
		}
		if it.is_element() {
			if !w.el(it, 0) {
				return false
			}
			// sb_trim_trailing_nl: el ends every element with one LF
			w.pos--
			continue
		}
		if it.kind() == .scalar_node && it.scalar_kind() == .atom_type {
			// the topic a connector publishes on (cx-platform-store#218)
			if !w.atom(it) {
				return false
			}
			continue
		}
		if it.kind() == .scalar_node && it.skind in [.int_type, .bool_type] {
			// an int or a bool beside a child element (cx-platform-fabric#33): cx_body_list_scalar
			// writes both bare, as cx_scalar does. A body of scalars alone reads as a typed list: the
			// node path's (looked for once a body, at its first int or bool)
			if !nested {
				if !jrn_pay_has_element(items) {
					return false
				}
				nested = true
			}
			v := it.scalar_value()
			if it.skind == .int_type && v.is_int() {
				w.digits(v.int_value())
			} else if it.skind == .bool_type && v.kind() == .bool_kind {
				w.put(if v.bool_value() { 'true' } else { 'false' })
			} else {
				return false
			}
			continue
		}
		s := jrn_pay_run_of(it) or { return false }
		if jrn_pay_plain_run(s) && jrn_pay_ascii(s) {
			// cx_choose_quote of a run with no quote, escape or control byte: `'…'`
			w.b(`'`)
			w.put(s)
			w.b(`'`)
			continue
		}
		if !jrn_pay_quotable(s) {
			return false
		}
		w.put(cx.cx_text_body_string(s, true))
	}
	w.put(']\n')
	return true
}

// jrn_pay_has_element — a child element is among a body's items
fn jrn_pay_has_element(items []cx.Node) bool {
	for it in items {
		if it.is_element() {
			return true
		}
	}
	return false
}

// atom — an atom item as cx_scalar writes it, `:` and its name, where that text reads back as
// the same atom: store_plain_name runs joined by single dots (`:open`, `:cx.orders`), and not
// `:true` / `:false` / `:null` (as an atom attribute's). Any other name is the node path's.
fn (mut w JrnPayW) atom(it cx.Node) bool {
	v := it.scalar_value()
	if !v.is_string() {
		return false
	}
	s := v.string_value()
	if jrn_pay_tfn(s) || !jrn_pay_dotted_name(s) {
		return false
	}
	w.b(`:`)
	w.put(s)
	return true
}

// jrn_pay_dotted_name — store_plain_name runs joined by single dots
@[direct_array_access]
fn jrn_pay_dotted_name(s string) bool {
	mut first := true
	for i in 0 .. s.len {
		c := s[i]
		if first {
			if !jrn_pay_letter(c) {
				return false
			}
			first = false
		} else if c == `.` {
			first = true
		} else if jrn_pay_cls[c] & 1 == 0 {
			return false
		}
	}
	return !first
}

// jrn_pay_run_of — the string of a text item or of a plain string scalar (the two kinds
// cx_write_inline_body writes through cx_write_body_text_run); none for any other item
fn jrn_pay_run_of(it cx.Node) ?string {
	match it.kind() {
		.text_node {
			return it.text_node().value
		}
		.scalar_node {
			sn := it.scalar_node()
			if it.scalar_kind() == .string_type && sn.data_type == .string_type
				&& sn.value.is_string() {
				return sn.value.string_value()
			}
			return none
		}
		else {
			return none
		}
	}
}

// text — an element's only text item (cx_write_body_text_run(s, false)): bare unless
// cx_text_needs_quote, which for a plain run is cx_would_autotype; quoted `'…'` (no byte to
// escape) only when ASCII. Any other run of printable bytes (store#151 P16: Row A's
// `'Account x'`, `'u@example.test'`) is the core's own body-position spelling,
// cx.cx_text_body_string(s, false) — the emitter's quote choice and escapes — so its payload is
// written here, not walked and hashed again by the node lane (cx.NodeHashScratch.hash_doc, ~11 %
// of Row A's eval thread). Runs the canonical pass could respell (a control byte, a backslash, a
// space at either end or doubled, the empty string) stay with the node lane.
fn (mut w JrnPayW) text(s string) bool {
	if s.len > 0 && jrn_pay_letter(s[0]) {
		// led by an ASCII letter: it re-types only as true / false / null (jrn_pay_autotypes),
		// which are plain and ASCII; any other such run is written bare when it is plain, and
		// checked as it is copied
		if jrn_pay_tfn(s) {
			w.room(s.len + 2)
			unsafe {
				w.p[w.pos] = `'`
				vmemcpy(w.p + w.pos + 1, s.str, s.len)
				w.p[w.pos + 1 + s.len] = `'`
			}
			w.pos += s.len + 2
			return true
		}
		w.room(s.len)
		if unsafe { jrn_pay_run_to(w.p + w.pos, s) } {
			w.pos += s.len
			return true
		}
		// not a plain run: the quoting rule below (nothing of it was counted)
	}
	if !jrn_pay_plain_run(s) {
		if !jrn_pay_quotable(s) {
			return false
		}
		w.put(cx.cx_text_body_string(s, false))
		return true
	}
	if jrn_pay_autotypes(s) {
		if !jrn_pay_ascii(s) {
			return false
		}
		w.b(`'`)
		w.put(s)
		w.b(`'`)
		return true
	}
	w.put(s)
	return true
}

// attr — ` ` + cx_attr_scalar(a) for this writer's class; false: not its class
fn (mut w JrnPayW) attr(a &cx.Attribute) bool {
	if a.is_ref || !isnil(a.meta) {
		return false
	}
	is_str := a.value.is_string()
	if !is_str && !(a.value.is_int() && a.has_dtype && a.dtype == .int_type) {
		return false
	}
	// ` ` and the name (store_plain_name checked as it is copied)
	nl := a.name.len
	w.room(nl + 1)
	unsafe {
		w.p[w.pos] = ` `
		if !jrn_pay_name_to(w.p + w.pos + 1, a.name) {
			return false
		}
	}
	w.pos += 1 + nl
	if !is_str {
		w.b(`=`)
		w.digits(a.value.int_value())
		return true
	}
	s := a.value.string_value()
	if a.has_dtype {
		if a.dtype != .atom_type || jrn_pay_tfn(s) {
			return false
		}
		w.room(s.len + 2)
		unsafe {
			w.p[w.pos] = `=`
			w.p[w.pos + 1] = `:`
			if !jrn_pay_name_to(w.p + w.pos + 2, s) {
				return false
			}
		}
		w.pos += 2 + s.len
		return true
	}
	if s.len > 0 && jrn_pay_letter(s[0]) {
		// led by an ASCII letter: it auto-types only as true / false / null, which are not
		// digits (refused, as below); any other is written bare, checked as it is copied
		if jrn_pay_tfn(s) {
			return false
		}
		w.room(s.len + 1)
		unsafe {
			w.p[w.pos] = `=`
			if jrn_pay_run_to(w.p + w.pos + 1, s) {
				w.pos += 1 + s.len
				return true
			}
		}
		return w.attr_core(a, s)
	}
	if !jrn_pay_plain_run(s) {
		return w.attr_core(a, s)
	}
	if k := jrn_pay_instant(s) {
		w.put("='")
		w.room(k + 2)
		unsafe {
			vmemcpy(w.p + w.pos, s.str, k)
			w.p[w.pos + k] = `Z`
			w.p[w.pos + k + 1] = `'`
		}
		w.pos += k + 2
		return true
	}
	if jrn_pay_autotypes(s) {
		if !jrn_pay_digits(s) {
			return false
		}
		w.put("='")
		w.put(s)
		w.b(`'`)
		return true
	}
	w.b(`=`)
	w.put(s)
	return true
}

// attr_core — `=` and a string that is not a plain run as the core spells it at attribute
// position (cx.cx_attr_scalar: its quote choice; https://github.com/cx-home/cx-platform-store/issues/213:
// an audit record's `subject='cx.orders.*'` sent the whole record to the node lane). Only a run no
// canonical pass could respell (jrn_pay_quotable), and none led by a digit: a date-time or a time
// is, and the passes write those.
fn (mut w JrnPayW) attr_core(a &cx.Attribute, s string) bool {
	if !jrn_pay_quotable(s) || s[0].is_digit() {
		return false
	}
	sp := cx.cx_attr_scalar(*a)
	if sp.len <= a.name.len || sp[a.name.len] != `=` {
		return false
	}
	w.room(sp.len - a.name.len)
	unsafe { vmemcpy(w.p + w.pos, sp.str + a.name.len, sp.len - a.name.len) }
	w.pos += sp.len - a.name.len
	return true
}

// jrn_pay_instant — a UTC instant, `YYYY-MM-DDTHH:MM:SS[.f]Z` with at most nine digits in the
// fraction: a string that auto-types (so it is quoted), written by the date-time pass without the
// zeros at its fraction's end (a clock's microseconds end in one in ten). The bytes of `s` that
// stand before the `Z`; none: any other shape
fn jrn_pay_instant(s string) ?int {
	if s.len < 20 || s.len > 30 || s[s.len - 1] != `Z` || s[10] != `T` || !audit_fast_rfc3339(s) {
		return none
	}
	mut k := s.len - 1
	if k > 19 {
		for s[k - 1] == `0` {
			k--
		}
		if s[k - 1] == `.` {
			k--
		}
	}
	return k
}

// jrn_pay_plain_run — cx-core-data's cx_text_is_plain_run: non-empty, its first byte a letter,
// a digit, `.`, `_` or a byte of a multi-byte character, every other byte one of those or `-`,
// `+`, `:`, `/` (no space, quote, bracket, escape or sigil: of the quoting rules only
// cx_would_autotype can answer for it, at attribute and at body position)
fn jrn_pay_plain_run(s string) bool {
	if s.len == 0 {
		return false
	}
	c0 := s[0]
	if !(c0.is_letter() || c0.is_digit() || c0 == `.` || c0 == `_` || c0 >= 0x80) {
		return false
	}
	for i := 1; i < s.len; i++ {
		c := s[i]
		if c.is_letter() || c.is_digit() || c >= 0x80 || c == `.` || c == `_` || c == `-`
			|| c == `+` || c == `:` || c == `/` {
			continue
		}
		return false
	}
	return true
}

// jrn_pay_autotypes — cx_would_autotype(s) for a plain run `s`. A run led by an ASCII letter
// re-types only as true / false / null: every other shape it asks about leads with a digit, a
// sign, `0x` or `:` (an int, a radix int, a float or decimal mantissa, a date, a date-time, a time,
// a duration or period term, an atom), so it is answered without asking (two values a row
// record); any other run is asked. journal_run_pay_151_test.v holds the
// two answers equal.
fn jrn_pay_autotypes(s string) bool {
	c := s[0]
	if (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) {
		return s == 'true' || s == 'false' || s == 'null'
	}
	return cx.cx_would_autotype(s)
}

// jrn_pay_quotable — a run `text` writes by the core's quoting rule: non-empty, no control byte
// or DEL, no backslash, no space at either end and no two spaces together
fn jrn_pay_quotable(s string) bool {
	if s.len == 0 || s[0] == ` ` || s[s.len - 1] == ` ` {
		return false
	}
	for i, c in s {
		if c < 0x20 || c == 0x7f || c == `\\` || (c == ` ` && s[i + 1] == ` `) {
			return false
		}
	}
	return true
}

fn jrn_pay_ascii(s string) bool {
	for c in s {
		if c >= 0x80 {
			return false
		}
	}
	return true
}

fn jrn_pay_digits(s string) bool {
	for c in s {
		if !c.is_digit() {
			return false
		}
	}
	return s.len > 0
}

// take_text — take, out of the block of texts
fn (mut w JrnPayW) take_text(need int) &u8 {
	if w.blk_size == 0 || need > w.blk_size {
		return unsafe { &u8(malloc_noscan(isize(need))) }
	}
	if need > w.tleft {
		w.tblk = unsafe { &u8(malloc_noscan(isize(w.blk_size))) }
		w.tleft = w.blk_size
	}
	p := w.tblk
	unsafe {
		w.tblk = w.tblk + need
	}
	w.tleft -= need
	return p
}
