module code

// stdlib_xlsx_xml.v — the byte-level XML token scanner cx-stdlib/xlsx reads
// SpreadsheetML and OpenDocument parts with (xlsx.md §2, §3.3, §3.5). It is
// not a general XML parser: no DTD, no namespace resolution, no validation
// beyond what tokenizing needs. It tokenizes a []u8 into start tags,
// self-closing tags, end tags and character data, skipping the XML
// declaration, processing instructions, comments and a DOCTYPE; a CDATA
// section is a text token whose bytes are taken verbatim.
//
// Allocation-light by construction: a token is a set of offsets into `buf`
// (the tag's name, its attribute region, the text's span); attributes are
// looked up by local name over the attribute region without building a map;
// text is decoded (entities) only when the caller asks for it and only when an
// `&` is present. Names are matched by their LOCAL part, so `x:c` and `c` are
// the same element (a SpreadsheetML part written with a prefix reads the same).
//
// ── Driving it over a window (the streaming read, §3.3) ──
// The scanner never reads past `buf`. With `final = false` (more bytes follow
// the window), a token that runs past the end of `buf` — an unterminated tag,
// comment, CDATA section, or character data not yet closed by a `<` — answers
// `.partial` and leaves `pos` at that token's first byte (`tok_start == pos`).
// To resume: keep `buf[pos..]` (the unread tail), append the next inflated
// bytes after it, and call `rebase(new_buf, final)` (which sets `pos = 0`);
// then call `next()` again. Every offset a token carried (`name_*`, `attr_*`,
// `text_*`) is relative to the buffer it was read from: copy what you need
// (attr_str, text_string, append_text) BEFORE rebasing. With `final = true`
// (the whole part is in `buf`, the default) the same conditions answer
// `.malformed`, and a clean end answers `.eof`. A caller that consumes a whole
// element across calls (skip_element, the text collectors in the read path)
// must be prepared for `.partial` in the middle of it; the whole-buffer read
// path never sees one.

enum XmlTok {
	eof       // the buffer is exhausted at a token boundary
	start     // <name attrs>
	empty     // <name attrs/>
	end       // </name>
	text      // character data, or a CDATA section (cdata = true)
	partial   // the token at pos runs past the end of buf (final = false only)
	malformed // the token at pos cannot be read (final = true)
}

// XmlSpan is a [s, e) byte range of the scanner's buffer.
struct XmlSpan {
	s int
	e int
}

struct XmlScanner {
pub mut:
	buf   []u8
	pos   int  // the next unread byte
	final bool = true // buf holds the document's last byte
	// the current token
	tok       XmlTok
	tok_start int // offset of the token's first byte
	name_s    int // qualified name [name_s, name_e)
	name_e    int
	local_s   int // the local name starts here (after the prefix's `:`)
	attr_s    int // the attribute region [attr_s, attr_e) of a start / empty tag
	attr_e    int
	text_s    int // a text token's raw bytes [text_s, text_e)
	text_e    int
	text_amp  bool // the raw text carries an `&` (decode needed)
	cdata     bool // the text token is a CDATA section (taken verbatim)
}

// rebase hands the scanner a new buffer to continue on (the streaming read):
// `buf` must start with the unread tail of the previous one (from its `pos`).
fn (mut s XmlScanner) rebase(buf []u8, final bool) {
	s.buf = buf
	s.pos = 0
	s.final = final
	s.tok_start = 0
}

fn (mut s XmlScanner) short(at int) XmlTok {
	s.pos = at
	s.tok_start = at
	s.tok = if s.final { XmlTok.malformed } else { XmlTok.partial }
	return s.tok
}

@[direct_array_access; inline]
fn xml_is_space(c u8) bool {
	return c == ` ` || c == `\n` || c == `\r` || c == `\t`
}

// xml_find answers the offset of byte `c` in buf[from..to), or -1.
@[inline]
fn xml_find(buf []u8, c u8, from int, to int) int {
	if from >= to {
		return -1
	}
	p := unsafe { C.memchr(&u8(buf.data) + from, int(c), usize(to - from)) }
	if p == unsafe { nil } {
		return -1
	}
	return int(unsafe { &u8(p) - &u8(buf.data) })
}

// xml_find_seq answers the offset of `seq` in buf[from..), or -1.
@[direct_array_access]
fn xml_find_seq(buf []u8, seq string, from int) int {
	first := seq[0]
	mut p := from
	for {
		q := xml_find(buf, first, p, buf.len)
		if q < 0 || q + seq.len > buf.len {
			return -1
		}
		mut ok := true
		for k in 1 .. seq.len {
			if buf[q + k] != seq[k] {
				ok = false
				break
			}
		}
		if ok {
			return q
		}
		p = q + 1
	}
	return -1
}

@[direct_array_access]
fn xml_has_prefix_at(buf []u8, at int, seq string) bool {
	if at + seq.len > buf.len {
		return false
	}
	for k in 0 .. seq.len {
		if buf[at + k] != seq[k] {
			return false
		}
	}
	return true
}

// next reads the next token. See the file head for .partial / .malformed.
@[direct_array_access]
fn (mut s XmlScanner) next() XmlTok {
	n := s.buf.len
	for {
		p := s.pos
		if p >= n {
			s.tok_start = p
			s.tok = .eof
			return .eof
		}
		if s.buf[p] != `<` {
			mut q := xml_find(s.buf, `<`, p, n)
			if q < 0 {
				if !s.final {
					return s.short(p)
				}
				q = n
			}
			s.tok_start = p
			s.text_s = p
			s.text_e = q
			s.text_amp = xml_find(s.buf, `&`, p, q) >= 0
			s.cdata = false
			s.pos = q
			s.tok = .text
			return .text
		}
		if p + 1 >= n {
			return s.short(p)
		}
		c := s.buf[p + 1]
		if c == `?` {
			q := xml_find_seq(s.buf, '?>', p + 2)
			if q < 0 {
				return s.short(p)
			}
			s.pos = q + 2
			continue
		}
		if c == `!` {
			if p + 4 > n || (p + 9 > n && s.buf[p + 2] == `[`) {
				return s.short(p)
			}
			if xml_has_prefix_at(s.buf, p, '<!--') {
				q := xml_find_seq(s.buf, '-->', p + 4)
				if q < 0 {
					return s.short(p)
				}
				s.pos = q + 3
				continue
			}
			if xml_has_prefix_at(s.buf, p, '<![CDATA[') {
				q := xml_find_seq(s.buf, ']]>', p + 9)
				if q < 0 {
					return s.short(p)
				}
				s.tok_start = p
				s.text_s = p + 9
				s.text_e = q
				s.text_amp = false
				s.cdata = true
				s.pos = q + 3
				s.tok = .text
				return .text
			}
			// a DOCTYPE (or another declaration): skip to its `>`, past an
			// internal subset in brackets
			mut depth := 0
			mut q := p + 2
			for q < n {
				b := s.buf[q]
				if b == `[` {
					depth++
				} else if b == `]` {
					depth--
				} else if b == `>` && depth <= 0 {
					break
				}
				q++
			}
			if q >= n {
				return s.short(p)
			}
			s.pos = q + 1
			continue
		}
		if c == `/` {
			// end tag
			mut q := p + 2
			name_s := q
			mut local_s := q
			for q < n {
				b := s.buf[q]
				if b == `>` || xml_is_space(b) {
					break
				}
				if b == `:` {
					local_s = q + 1
				}
				q++
			}
			name_e := q
			gt := xml_find(s.buf, `>`, q, n)
			if gt < 0 {
				return s.short(p)
			}
			if name_e == name_s {
				s.pos = p
				s.tok_start = p
				s.tok = .malformed
				return .malformed
			}
			s.tok_start = p
			s.name_s = name_s
			s.name_e = name_e
			s.local_s = local_s
			s.attr_s = name_e
			s.attr_e = name_e
			s.pos = gt + 1
			s.tok = .end
			return .end
		}
		// start or self-closing tag
		mut q := p + 1
		name_s := q
		mut local_s := q
		for q < n {
			b := s.buf[q]
			if b == `>` || b == `/` || xml_is_space(b) {
				break
			}
			if b == `:` {
				local_s = q + 1
			}
			q++
		}
		name_e := q
		if q >= n {
			return s.short(p)
		}
		if name_e == name_s {
			s.pos = p
			s.tok_start = p
			s.tok = .malformed
			return .malformed
		}
		// the attribute region runs to the `>` outside a quoted value
		mut quote := u8(0)
		for q < n {
			b := s.buf[q]
			if quote != 0 {
				if b == quote {
					quote = 0
				}
			} else if b == `"` || b == `'` {
				quote = b
			} else if b == `>` {
				break
			}
			q++
		}
		if q >= n {
			return s.short(p)
		}
		self_closing := s.buf[q - 1] == `/` && q - 1 >= name_e
		s.tok_start = p
		s.name_s = name_s
		s.name_e = name_e
		s.local_s = local_s
		s.attr_s = name_e
		s.attr_e = if self_closing { q - 1 } else { q }
		s.pos = q + 1
		s.tok = if self_closing { XmlTok.empty } else { XmlTok.start }
		return s.tok
	}
	return .eof
}

// is answers whether the current tag's local name is `local`.
@[direct_array_access; inline]
fn (s &XmlScanner) is(local string) bool {
	if s.name_e - s.local_s != local.len {
		return false
	}
	for k in 0 .. local.len {
		if s.buf[s.local_s + k] != local[k] {
			return false
		}
	}
	return true
}

// local_name copies the current tag's local name (diagnostics, not the hot path).
fn (s &XmlScanner) local_name() string {
	return s.buf[s.local_s..s.name_e].bytestr()
}

// XmlAttr is one attribute of the current tag: its local name and its raw
// (undecoded) value, both as spans of the buffer.
struct XmlAttr {
	next    int // where the walk resumes
	local_s int
	name_e  int
	val_s   int
	val_e   int
}

// next_attr walks the current tag's attributes: start with `at = s.attr_s`
// and continue from each answer's `next`; none past the last.
@[direct_array_access]
fn (s &XmlScanner) next_attr(at int) ?XmlAttr {
	mut q := at
	e := s.attr_e
	for q < e && xml_is_space(s.buf[q]) {
		q++
	}
	if q >= e {
		return none
	}
	mut local_s := q
	for q < e {
		b := s.buf[q]
		if b == `=` || xml_is_space(b) {
			break
		}
		if b == `:` {
			local_s = q + 1
		}
		q++
	}
	name_e := q
	for q < e && xml_is_space(s.buf[q]) {
		q++
	}
	if q >= e || s.buf[q] != `=` {
		return none
	}
	q++
	for q < e && xml_is_space(s.buf[q]) {
		q++
	}
	if q >= e {
		return none
	}
	quote := s.buf[q]
	if quote != `"` && quote != `'` {
		return none
	}
	val_s := q + 1
	close := xml_find(s.buf, quote, val_s, e)
	if close < 0 {
		return none
	}
	return XmlAttr{
		next:    close + 1
		local_s: local_s
		name_e:  name_e
		val_s:   val_s
		val_e:   close
	}
}

// attr_is answers whether attribute `a`'s local name is `local`.
@[direct_array_access; inline]
fn (s &XmlScanner) attr_is(a XmlAttr, local string) bool {
	if a.name_e - a.local_s != local.len {
		return false
	}
	for k in 0 .. local.len {
		if s.buf[a.local_s + k] != local[k] {
			return false
		}
	}
	return true
}

// attr answers the raw value span of the current tag's attribute `local`.
fn (s &XmlScanner) attr(local string) ?XmlSpan {
	mut at := s.attr_s
	for {
		a := s.next_attr(at) or { return none }
		at = a.next
		if s.attr_is(a, local) {
			return XmlSpan{a.val_s, a.val_e}
		}
	}
	return none
}

// attr_str answers attribute `local`'s decoded value (a copy).
fn (s &XmlScanner) attr_str(local string) ?string {
	sp := s.attr(local)?
	return s.span_string(sp.s, sp.e)
}

// attr_eq answers whether attribute `local` is present with the raw value `val`.
fn (s &XmlScanner) attr_eq(local string, val string) bool {
	sp := s.attr(local) or { return false }
	return s.span_eq(sp.s, sp.e, val)
}

// attr_int answers attribute `local` read as a non-negative decimal int.
fn (s &XmlScanner) attr_int(local string) ?int {
	sp := s.attr(local)?
	return xml_span_int(s.buf, sp.s, sp.e)
}

// attr_bool answers attribute `local` as an xsd:boolean (`1`/`true`, `0`/`false`).
fn (s &XmlScanner) attr_bool(local string) ?bool {
	sp := s.attr(local)?
	if s.span_eq(sp.s, sp.e, '1') || s.span_eq(sp.s, sp.e, 'true') {
		return true
	}
	if s.span_eq(sp.s, sp.e, '0') || s.span_eq(sp.s, sp.e, 'false') {
		return false
	}
	return none
}

// span_eq compares buf[a..b) to `val` without allocating.
@[direct_array_access]
fn (s &XmlScanner) span_eq(a int, b int, val string) bool {
	if b - a != val.len {
		return false
	}
	for k in 0 .. val.len {
		if s.buf[a + k] != val[k] {
			return false
		}
	}
	return true
}

// span_string answers buf[a..b) entity-decoded, as a new string.
fn (s &XmlScanner) span_string(a int, b int) string {
	if xml_find(s.buf, `&`, a, b) < 0 {
		return s.buf[a..b].bytestr()
	}
	mut out := []u8{cap: b - a}
	xml_decode_append(mut out, s.buf, a, b)
	return out.bytestr()
}

// text_string answers the current text token, decoded, as a new string.
fn (s &XmlScanner) text_string() string {
	if s.cdata || !s.text_amp {
		return s.buf[s.text_s..s.text_e].bytestr()
	}
	mut out := []u8{cap: s.text_e - s.text_s}
	xml_decode_append(mut out, s.buf, s.text_s, s.text_e)
	return out.bytestr()
}

// append_text appends the current text token, decoded, to `out`.
fn (s &XmlScanner) append_text(mut out []u8) {
	if s.cdata || !s.text_amp {
		unsafe { out.push_many(&u8(s.buf.data) + s.text_s, s.text_e - s.text_s) }
		return
	}
	xml_decode_append(mut out, s.buf, s.text_s, s.text_e)
}

// skip_element skips past the end tag matching the start tag just read (a
// self-closing tag has nothing to skip). false when the part ends first or a
// token cannot be read.
fn (mut s XmlScanner) skip_element() bool {
	if s.tok == .empty {
		return true
	}
	mut depth := 1
	for {
		t := s.next()
		match t {
			.start {
				depth++
			}
			.end {
				depth--
				if depth == 0 {
					return true
				}
			}
			.empty, .text {}
			else {
				return false
			}
		}
	}
	return false
}

// xml_span_int reads buf[a..b) as a non-negative decimal int (surrounding
// whitespace allowed); none when it is not one or overflows.
@[direct_array_access]
fn xml_span_int(buf []u8, a_in int, b_in int) ?int {
	mut a := a_in
	mut b := b_in
	for a < b && xml_is_space(buf[a]) {
		a++
	}
	for b > a && xml_is_space(buf[b - 1]) {
		b--
	}
	if a >= b || b - a > 10 {
		return none
	}
	mut v := i64(0)
	for k in a .. b {
		c := buf[k]
		if c < `0` || c > `9` {
			return none
		}
		v = v * 10 + i64(c - `0`)
	}
	if v > 2147483647 {
		return none
	}
	return int(v)
}

// xml_decode_append decodes the predefined entities and character references
// of buf[a..b) onto `out`. An unknown or unterminated reference is kept as
// written (the lenient reading every spreadsheet reader takes).
@[direct_array_access]
fn xml_decode_append(mut out []u8, buf []u8, a int, b int) {
	mut i := a
	for i < b {
		amp := xml_find(buf, `&`, i, b)
		if amp < 0 {
			unsafe { out.push_many(&u8(buf.data) + i, b - i) }
			return
		}
		if amp > i {
			unsafe { out.push_many(&u8(buf.data) + i, amp - i) }
		}
		semi := xml_find(buf, `;`, amp + 1, if amp + 12 < b { amp + 12 } else { b })
		if semi < 0 {
			out << `&`
			i = amp + 1
			continue
		}
		ent_s := amp + 1
		ent_len := semi - ent_s
		mut done := true
		if ent_len == 3 && buf[ent_s] == `a` && buf[ent_s + 1] == `m` && buf[ent_s + 2] == `p` {
			out << `&`
		} else if ent_len == 2 && buf[ent_s + 1] == `t` && buf[ent_s] == `l` {
			out << `<`
		} else if ent_len == 2 && buf[ent_s + 1] == `t` && buf[ent_s] == `g` {
			out << `>`
		} else if ent_len == 4 && xml_has_prefix_at(buf, ent_s, 'quot') {
			out << `"`
		} else if ent_len == 4 && xml_has_prefix_at(buf, ent_s, 'apos') {
			out << `'`
		} else if ent_len >= 2 && buf[ent_s] == `#` {
			mut cp := u32(0)
			mut ok := true
			if buf[ent_s + 1] == `x` || buf[ent_s + 1] == `X` {
				if ent_len < 3 {
					ok = false
				}
				for k in ent_s + 2 .. semi {
					c := buf[k]
					d := if c >= `0` && c <= `9` {
						u32(c - `0`)
					} else if c >= `a` && c <= `f` {
						u32(c - `a` + 10)
					} else if c >= `A` && c <= `F` {
						u32(c - `A` + 10)
					} else {
						ok = false
						u32(0)
					}
					cp = cp * 16 + d
				}
			} else {
				for k in ent_s + 1 .. semi {
					c := buf[k]
					if c < `0` || c > `9` {
						ok = false
						break
					}
					cp = cp * 10 + u32(c - `0`)
				}
			}
			if ok && cp <= 0x10FFFF {
				xml_put_utf8(mut out, cp)
			} else {
				done = false
			}
		} else {
			done = false
		}
		if done {
			i = semi + 1
		} else {
			out << `&`
			i = amp + 1
		}
	}
}

// xml_put_utf8 appends code point `cp` as UTF-8.
fn xml_put_utf8(mut out []u8, cp u32) {
	if cp < 0x80 {
		out << u8(cp)
	} else if cp < 0x800 {
		out << u8(0xC0 | (cp >> 6))
		out << u8(0x80 | (cp & 0x3F))
	} else if cp < 0x10000 {
		out << u8(0xE0 | (cp >> 12))
		out << u8(0x80 | ((cp >> 6) & 0x3F))
		out << u8(0x80 | (cp & 0x3F))
	} else {
		out << u8(0xF0 | (cp >> 18))
		out << u8(0x80 | ((cp >> 12) & 0x3F))
		out << u8(0x80 | ((cp >> 6) & 0x3F))
		out << u8(0x80 | (cp & 0x3F))
	}
}
