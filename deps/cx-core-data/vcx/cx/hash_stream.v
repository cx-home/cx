module cx

import strings

// hash_stream.v — https://github.com/cx-home/cx-core-code/issues/422: the Tier-1 address of a
// tree whose strict-canonical bytes are its own emission (canonical_emit_direct, the node lane
// of cx-core-data#81) needs no canonical text. The bytes are written into one reused buffer of
// about nh_stream_flush bytes and fed to an in-place SHA-256 (NhSha256) as it fills, so hashing
// a 12,000-child element allocates the buffer, not its 1.8 MB text, the text's copies
// (trim_right, + '\n', .bytes()) and the rebuilt tree the passes make.
//
// The bytes fed are exactly cx_write_doc's, trailing newline run trimmed, plus the one LF the
// address covers: an element on emit_cx's multiline lane (no metadata, no table, every item an
// element) is written head, items, close, as cx_emit_element writes it, with each item streamed
// the same way; any other node is written whole by cx_emit_node. The trailing newline run is
// never fed until the end, so the final trim sees all of it.

// (4 KB: the buffer is allocated a hash, so its size is what a small document's hash costs —
// 64 KB was 69 of the 71.5 KB a small get-doc took, cx-platform-store#219; an item written whole
// over it grows it)
const nh_stream_flush = 4096

struct NhStream {
mut:
	b strings.Builder
	h NhSha256
}

fn new_nh_stream() NhStream {
	mut s := NhStream{
		b: strings.new_builder(nh_stream_flush + 512)
	}
	s.h.reset()
	return s
}

// flush feeds the buffer to the hash, all but its trailing newline run
fn (mut s NhStream) flush() {
	mut k := s.b.len
	for k > 0 && s.b.byte_at(k - 1) == `\n` {
		k--
	}
	if k == 0 {
		return
	}
	s.h.write(unsafe { &u8(s.b.data) }, k)
	rest := s.b.len - k
	unsafe {
		vmemmove(s.b.data, &u8(s.b.data) + k, rest)
	}
	s.b.go_back_to(rest)
}

// node writes `n` at `depth` as cx_emit_node(n, depth, false) writes it
fn (mut s NhStream) node(n Node, depth int) {
	if n.kind() == .element {
		e := n.element()
		if isnil(e.meta) && isnil(e.table) && e.items.len > 0 && nh_items_all_elements(e.items) {
			cx_write_ind(depth, false, mut s.b)
			s.b.write_u8(`[`)
			s.b.write_string(e.name)
			cx_write_meta(e, mut s.b)
			s.b.write_u8(`\n`)
			for it in e.items {
				s.node(it, depth + 1)
			}
			cx_write_ind(depth, false, mut s.b)
			s.b.write_u8(`]`)
			s.b.write_u8(`\n`)
			if s.b.len >= nh_stream_flush {
				s.flush()
			}
			return
		}
	}
	cx_emit_node(n, depth, false, mut s.b)
	if s.b.len >= nh_stream_flush {
		s.flush()
	}
}

fn nh_items_all_elements(items []Node) bool {
	for it in items {
		if !it.is_element() {
			return false
		}
	}
	return true
}

// address trims the trailing newline run, adds the one LF, finishes the hash and answers the
// tagged address (cx_tag_address(cx_default_hash_algo, hex))
fn (mut s NhStream) address() string {
	sb_trim_trailing_nl(mut s.b, 0)
	s.b.write_u8(`\n`)
	s.h.write(unsafe { &u8(s.b.data) }, s.b.len)
	s.h.finish()
	tag := cx_default_hash_algo
	n := tag.len + 1 + 64
	unsafe {
		mut p := &u8(malloc_noscan(n + 1))
		vmemcpy(p, tag.str, tag.len)
		p[tag.len] = `:`
		mut j := tag.len + 1
		for w in 0 .. 8 {
			x := s.h.h[w]
			for sh := 28; sh >= 0; sh -= 4 {
				p[j] = '0123456789abcdef'[(x >> u32(sh)) & 15]
				j++
			}
		}
		p[n] = 0
		return tos(p, n)
	}
}

// nh_stream_node_address is cx_node_hash(n) by streaming, or none when the passes could write
// any of `n` (then the caller takes the canonical text)
fn nh_stream_node_address(n Node) ?string {
	if !canonical_pass_inert_as(n, true) || !canonical_emit_direct(n) {
		return none
	}
	mut s := new_nh_stream()
	s.node(n, 0)
	return s.address()
}

// nh_stream_doc_address is the address of one parsed document by streaming, or none when the
// passes could rewrite any of it (canonical_passes_leave_parse) or a node is not its own
// canonical emission
fn nh_stream_doc_address(d Document) ?string {
	if _ := d.doctype {
		return none
	}
	if !canonical_passes_leave_parse(d) {
		return none
	}
	for n in d.elements {
		if !canonical_emit_direct(n) {
			return none
		}
	}
	mut s := new_nh_stream()
	for n in d.elements {
		s.node(n, 0)
	}
	return s.address()
}

// ── the text lane (cx-core-code#422 bar 1: "the hashes need no tree") ─────────────────────────
//
// text_stream_address hashes a text in the inert subset as it reads it: no Document, no Node, no
// canonical text. The subset is one top element, at most ts_max_depth deep, whose elements carry
// only `name=value` attributes and element children — the shape cx_text_canonical writes back
// as cx_emit_element's own layout (multiline when it has children, `[name attrs]` when not) with
// no canonical pass touching it. A value is
//   - a quoted run of plain printable ASCII (no `\`, `&`, `$`, braces, backquote): a string;
//   - a bare run of name bytes, `/`, `:` and `+`: an int when it is digits (no leading zero, at
//     most 18), else a string when the emitter would write that string bare (cx_would_autotype
//     no, cx_attr_quote_kind 0) — any other bare run types, and is the tree's;
// and a string is written by cx_write_attr_string, the emitter's own rule. A string the passes
// respell (a non-canonical date-time or time image), a repeated attribute name, `xmlns`, and
// anything else the scan does not read answers none: cx_text_hash then parses, as before. Names
// and values are views of the input (tos over its bytes, never NUL-terminated): every reader
// they reach reads them by length.
const ts_max_depth = 32
const ts_max_attrs = 32
const ts_flush = 4096

fn ts_name_start(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_`
}

fn ts_name_cont(c u8) bool {
	return ts_name_start(c) || (c >= `0` && c <= `9`) || c == `-` || c == `.`
}

fn ts_bare(c u8) bool {
	return ts_name_cont(c) || c == `/` || c == `:` || c == `+`
}

fn ts_quoted(c u8) bool {
	return c >= 0x20 && c < 0x7f && c != `\\` && c != `&` && c != `$` && c != `{` && c != `}`
		&& c != `\``
}

fn ts_space(c u8) bool {
	return c == ` ` || c == `\t` || c == `\n`
}

@[inline]
fn ts_view(s string, a int, b int) string {
	return unsafe { tos(s.str + a, b - a) }
}

fn text_stream_address(input string) ?string {
	n := input.len
	mut i := 0
	for i < n && ts_space(input[i]) {
		i++
	}
	if i >= n || input[i] != `[` {
		return none
	}
	mut s := NhStream{
		b: strings.new_builder(ts_flush + 512)
	}
	s.h.reset()
	mut multi := [ts_max_depth]bool{}
	mut an := [ts_max_attrs]int{} // this element's attribute names: start
	mut al := [ts_max_attrs]int{} // and length
	mut depth := -1
	mut done := false
	for i < n {
		c := input[i]
		if ts_space(c) {
			i++
			continue
		}
		if done {
			return none
		}
		if c == `]` {
			if depth < 0 {
				return none
			}
			if multi[depth] {
				cx_write_ind(depth, false, mut s.b)
			}
			s.b.write_u8(`]`)
			s.b.write_u8(`\n`)
			depth--
			i++
			if depth < 0 {
				done = true
			}
			if s.b.len >= ts_flush {
				s.flush()
			}
			continue
		}
		if c != `[` {
			return none
		}
		// an element: its head, then its attributes
		if depth >= 0 && !multi[depth] {
			multi[depth] = true
			s.b.write_u8(`\n`)
		}
		depth++
		if depth >= ts_max_depth {
			return none
		}
		multi[depth] = false
		i++
		if i >= n || !ts_name_start(input[i]) {
			return none
		}
		ns := i
		for i < n && ts_name_cont(input[i]) {
			i++
		}
		if i >= n || !(ts_space(input[i]) || input[i] == `]`) {
			return none
		}
		cx_write_ind(depth, false, mut s.b)
		s.b.write_u8(`[`)
		s.b.write_string(ts_view(input, ns, i))
		mut na := 0
		for {
			for i < n && ts_space(input[i]) {
				i++
			}
			if i >= n {
				return none
			}
			if input[i] == `[` || input[i] == `]` {
				break
			}
			// name=value
			if !ts_name_start(input[i]) {
				return none
			}
			a0 := i
			for i < n && ts_name_cont(input[i]) {
				i++
			}
			a1 := i
			if i >= n || input[i] != `=` || na >= ts_max_attrs {
				return none
			}
			name := ts_view(input, a0, a1)
			if name == 'xmlns' {
				return none
			}
			for k in 0 .. na {
				if al[k] == a1 - a0 && unsafe { vmemcmp(input.str + an[k], input.str + a0, a1 - a0) } == 0 {
					return none
				}
			}
			an[na] = a0
			al[na] = a1 - a0
			na++
			i++
			if i >= n {
				return none
			}
			q := input[i]
			s.b.write_u8(` `)
			if q == `"` || q == `'` {
				i++
				v0 := i
				for i < n && input[i] != q {
					if !ts_quoted(input[i]) {
						return none
					}
					i++
				}
				if i >= n {
					return none
				}
				sv := ts_view(input, v0, i)
				i++
				// https://github.com/cx-home/cx-core-code/issues/422 S1: asked in place, nothing built
				if (is_datetime(sv) && dt_spelling_moves(sv)) || time_spelling_moves(sv) {
					return none
				}
				cx_write_attr_string(name, sv, mut s.b)
			} else {
				v0 := i
				mut digits := true
				for i < n && ts_bare(input[i]) {
					if !input[i].is_digit() {
						digits = false
					}
					i++
				}
				if i == v0 {
					return none
				}
				t := ts_view(input, v0, i)
				if digits {
					if (t.len > 1 && t[0] == `0`) || t.len > 18 {
						return none
					}
					s.b.write_string(name)
					s.b.write_u8(`=`)
					s.b.write_string(t)
				} else {
					if cx_would_autotype(t) || cx_attr_quote_kind(t) != 0 {
						return none
					}
					cx_write_attr_string(name, t, mut s.b)
				}
			}
			if i >= n || !(ts_space(input[i]) || input[i] == `]`) {
				return none
			}
		}
	}
	if !done {
		return none
	}
	return s.address()
}
