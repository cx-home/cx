module cx

import strconv
import math

// ── TOML 1.0.0 → CX reader ───────────────────────────────────────────────────
//
// STRICT READER (conversions.md §6.1, RULED: 738-2a). Malformed input is
// REFUSED with cx-err:CXER0100 — never folded into a best-effort tree.
//
// cx-private#1875 (toml-test, TOML 1.0.0's own suite): the reader is the
// grammar of TOML 1.0.0 (the toml.io specification and its ABNF), read in ONE pass over
// the document. The line-at-a-time reader it replaces guessed: a value it did
// not recognize became the string of the rest of the line (`a = True`,
// `a = 1__23`, `answer = 42 the ultimate answer?`), dotted keys were one key
// named `a.b.c`, quoted keys kept their quotes, escapes beyond \t \n \r \" \\
// stayed undecoded, a multi-line string could not span lines, empty tables
// were dropped, an array-of-tables element lost its sub-tables, and a table
// or key defined twice was merged. Each of those is now the grammar's answer.
//
// Value mapping (conversions.md §6.1): string → string, integer → int (64-bit;
// decimal, 0x, 0o, 0b), float → float (finite only), boolean → bool, offset
// date-time → datetime with its offset, local date-time → zoneless datetime,
// local date → date, array → array, table / inline table → map, array of
// tables → array of maps. Two TOML values were ruled under #1875:
//   - inf / nan (§12, ruled (a)): REFUSED, naming the special float — cx
//     floats are finite-only (json.md §4.4, the CXER3105 precedent);
//   - local time (§13): read as the `time` kind since cx-private#1876 (it
//     was its text, a string — the declared loss of ruling (b)).
//
// Definition rules (TOML 1.0.0 "Table", "Array of Tables", "Inline Table";
// the shape tomli implements): a key is defined once; a table is defined by a
// header at most once, and never after dotted keys of an earlier section
// defined it; dotted keys may not extend a table a header defined, nor one
// dotted keys of an earlier section defined; an inline table or a static
// array is complete where it is written — no header and no dotted key adds to
// it; `[[a]]` starts a fresh element, and every sub-table header after it
// belongs to that element.

// toml_parse_error_at is the ONE refusal shape for this reader (#1128, RULED:
// CR-5 = a): code + named class + `line:col`, the unit the XML and YAML
// readers print. Every refusal is a property of a place in the input; the
// whole-document encoding refusals belong to codec_text_boundary.
fn toml_parse_error_at(line int, col int, what string) IError {
	return error('cx-err:CXER0100 PARSE_ERROR: TOML — ${line}:${col}: ${what}')
}

// TomlNode is one table, array of tables or value of the document under
// construction (an arena of nodes, indexed). Tables keep their keys in
// document order.
struct TomlNode {
mut:
	kind  u8 // toml_table | toml_aot | toml_value
	keys  []string
	kids  map[string]int
	elems []int // toml_aot: its element tables
	val   JV = JVNull{} // toml_value: a scalar, a static array or an inline table
	// header: defined by a `[header]`; dotted: defined by dotted keys, in
	// section `section` (still extensible by dotted keys of that section only).
	header  bool
	dotted  bool
	section int
}

const toml_table = u8(0)
const toml_aot = u8(1)
const toml_value = u8(2)

struct TomlBuilder {
mut:
	nodes   []TomlNode
	section int
}

fn new_toml_builder() TomlBuilder {
	return TomlBuilder{
		nodes: [TomlNode{
			kind: toml_table
		}]
	}
}

fn (mut b TomlBuilder) add(n TomlNode) int {
	b.nodes << n
	return b.nodes.len - 1
}

// child answers the node under `key` in table `t`, or -1.
fn (b &TomlBuilder) child(t int, key string) int {
	return b.nodes[t].kids[key] or { -1 }
}

fn (mut b TomlBuilder) put(t int, key string, n TomlNode) int {
	id := b.add(n)
	b.nodes[t].keys << key
	b.nodes[t].kids[key] = id
	return id
}

// toml_key_text renders a key path for a refusal message.
fn toml_key_text(path []string) string {
	mut parts := []string{cap: path.len}
	for k in path {
		parts << if k.len > 0 && k.bytes().all(toml_is_bare_key_char(it)) { k } else { '"${k}"' }
	}
	return parts.join('.')
}

// table_header opens the table a `[path]` header names and answers it.
fn (mut b TomlBuilder) table_header(path []string) !int {
	b.section++
	mut t := 0
	for i, k in path {
		last := i == path.len - 1
		c := b.child(t, k)
		if c < 0 {
			t = b.put(t, k, TomlNode{
				kind:   toml_table
				header: last
			})
			continue
		}
		kind := b.nodes[c].kind
		if kind == toml_value {
			return error('`${toml_key_text(path[..i + 1])}` is already a value, not a table')
		} else if kind == toml_aot {
			if last {
				return error('`${toml_key_text(path)}` is an array of tables; `[${toml_key_text(path)}]` cannot also define it as a table')
			}
			t = b.nodes[c].elems.last()
		} else {
			if last {
				if b.nodes[c].header || b.nodes[c].dotted {
					return error('table `${toml_key_text(path)}` is defined twice')
				}
				b.nodes[c].header = true
			}
			t = c
		}
	}
	return t
}

// aot_header appends a fresh element to the array of tables `[[path]]` names
// and answers that element.
fn (mut b TomlBuilder) aot_header(path []string) !int {
	b.section++
	mut t := 0
	for i, k in path {
		last := i == path.len - 1
		c := b.child(t, k)
		if last {
			elem := b.add(TomlNode{
				kind:   toml_table
				header: true
			})
			if c < 0 {
				b.put(t, k, TomlNode{
					kind:  toml_aot
					elems: [elem]
				})
			} else if b.nodes[c].kind == toml_aot {
				b.nodes[c].elems << elem
			} else if b.nodes[c].kind == toml_value {
				return error('`${toml_key_text(path)}` is already a value; `[[${toml_key_text(path)}]]` cannot append to it (a static array is complete where it is written)')
			} else {
				return error('`${toml_key_text(path)}` is already a table; `[[${toml_key_text(path)}]]` cannot make it an array of tables')
			}
			return elem
		}
		if c < 0 {
			t = b.put(t, k, TomlNode{
				kind: toml_table
			})
			continue
		}
		kind := b.nodes[c].kind
		if kind == toml_value {
			return error('`${toml_key_text(path[..i + 1])}` is already a value, not a table')
		} else if kind == toml_aot {
			t = b.nodes[c].elems.last()
		} else {
			t = c
		}
	}
	return t
}

// set_dotted defines `key` (a dotted key path, relative to table `t`) as `v`.
fn (mut b TomlBuilder) set_dotted(t0 int, key []string, v JV) ! {
	mut t := t0
	for i, k in key[..key.len - 1] {
		c := b.child(t, k)
		if c < 0 {
			t = b.put(t, k, TomlNode{
				kind:    toml_table
				dotted:  true
				section: b.section
			})
			continue
		}
		n := b.nodes[c]
		if n.kind == toml_value {
			return error('`${toml_key_text(key[..i + 1])}` is already a value; a dotted key cannot add to it (an inline table is complete where it is written)')
		}
		if n.kind == toml_aot {
			return error('`${toml_key_text(key[..i + 1])}` is an array of tables; a dotted key cannot add to it')
		}
		if n.header || (n.dotted && n.section != b.section) {
			return error('table `${toml_key_text(key[..i + 1])}` is already defined; dotted keys cannot add to it here')
		}
		if !n.dotted {
			// an implicit table (named on an earlier header's path): dotted
			// keys define it now, as a header would have.
			b.nodes[c].dotted = true
			b.nodes[c].section = b.section
		}
		t = c
	}
	stem := key.last()
	if b.child(t, stem) >= 0 {
		return error('key `${toml_key_text(key)}` is defined twice')
	}
	b.put(t, stem, TomlNode{
		kind: toml_value
		val:  v
	})
}

fn (b &TomlBuilder) to_jv(id int) JV {
	n := b.nodes[id]
	if n.kind == toml_value {
		return n.val
	}
	if n.kind == toml_aot {
		mut arr := []JV{cap: n.elems.len}
		for e in n.elems {
			arr << b.to_jv(e)
		}
		return JV(arr)
	}
	mut m := map[string]JV{}
	for k in n.keys {
		m[k] = b.to_jv(n.kids[k])
	}
	return JV(m)
}

// ── the reader ───────────────────────────────────────────────────────────────

struct TomlReader {
mut:
	s     string
	pos   int
	line  int = 1
	col   int = 1
	depth int // #1106: value-nesting guard — the ruled limits.md §2 bound
}

fn (r &TomlReader) at_end() bool {
	return r.pos >= r.s.len
}

fn (r &TomlReader) peek() u8 {
	return if r.pos < r.s.len { r.s[r.pos] } else { u8(0) }
}

fn (r &TomlReader) peek_at(off int) u8 {
	return if r.pos + off < r.s.len { r.s[r.pos + off] } else { u8(0) }
}

fn (mut r TomlReader) advance() {
	if r.pos >= r.s.len {
		return
	}
	c := r.s[r.pos]
	r.pos++
	if c == `\n` {
		r.line++
		r.col = 1
	} else if c & 0xC0 != 0x80 {
		r.col++
	}
}

fn (mut r TomlReader) advance_n(n int) {
	for _ in 0 .. n {
		r.advance()
	}
}

fn (r &TomlReader) refuse(what string) IError {
	return toml_parse_error_at(r.line, r.col, what)
}

fn toml_char_phrase(c u8) string {
	if c == 0 {
		return 'end of input'
	}
	if c < 0x20 || c == 0x7F {
		return 'control character U+00${c.hex().to_upper()}'
	}
	if c >= 0x80 {
		return 'a non-ASCII character'
	}
	return '`${c.ascii_str()}`'
}

fn toml_is_bare_key_char(c u8) bool {
	return (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `_`
		|| c == `-`
}

fn toml_is_digit(c u8) bool {
	return c >= `0` && c <= `9`
}

// skip_ws skips spaces and tabs (TOML's whitespace).
fn (mut r TomlReader) skip_ws() {
	for r.pos < r.s.len && (r.s[r.pos] == ` ` || r.s[r.pos] == `\t`) {
		r.advance()
	}
}

// at_newline answers whether a newline (LF or CRLF) starts here; a CR not
// followed by LF is not a newline (and is refused where it stands).
fn (r &TomlReader) at_newline() bool {
	c := r.peek()
	return c == `\n` || (c == `\r` && r.peek_at(1) == `\n`)
}

fn (mut r TomlReader) skip_newline() {
	if r.peek() == `\r` {
		r.advance()
	}
	r.advance()
}

// skip_comment reads a `#` comment to the end of its line (not the newline).
// TOML 1.0.0: control characters other than tab are not permitted in comments.
fn (mut r TomlReader) skip_comment() ! {
	if r.peek() != `#` {
		return
	}
	r.advance()
	for r.pos < r.s.len {
		c := r.s[r.pos]
		if c == `\n` || (c == `\r` && r.peek_at(1) == `\n`) {
			return
		}
		if (c < 0x20 && c != `\t`) || c == 0x7F {
			return r.refuse('${toml_char_phrase(c)} in a comment')
		}
		r.advance()
	}
}

// end_of_line: after a key/value pair or a header only whitespace and a
// comment may follow before the newline (or the end of the document).
fn (mut r TomlReader) end_of_line(after string) ! {
	r.skip_ws()
	r.skip_comment()!
	if r.at_end() {
		return
	}
	if r.at_newline() {
		r.skip_newline()
		return
	}
	return r.refuse('${toml_char_phrase(r.peek())} after ${after}; a newline (or the end of the document) must follow it')
}

// skip_ws_comments_newlines: inside an array, whitespace, newlines and
// comments may precede values, commas and the closing bracket.
fn (mut r TomlReader) skip_ws_comments_newlines() ! {
	for {
		r.skip_ws()
		if r.peek() == `#` {
			r.skip_comment()!
		}
		if r.at_newline() {
			r.skip_newline()
			continue
		}
		return
	}
}

// ── keys ─────────────────────────────────────────────────────────────────────

fn (mut r TomlReader) read_simple_key() !string {
	c := r.peek()
	if c == `"` {
		if r.peek_at(1) == `"` && r.peek_at(2) == `"` {
			return r.refuse('a multi-line string cannot be a key')
		}
		return r.read_basic_string()
	}
	if c == `'` {
		if r.peek_at(1) == `'` && r.peek_at(2) == `'` {
			return r.refuse('a multi-line string cannot be a key')
		}
		return r.read_literal_string()
	}
	start := r.pos
	for r.pos < r.s.len && toml_is_bare_key_char(r.s[r.pos]) {
		r.advance()
	}
	if r.pos == start {
		return r.refuse('${toml_char_phrase(c)} where a key was expected (a bare key is A-Z a-z 0-9 _ -; any other key is quoted)')
	}
	return r.s[start..r.pos]
}

// read_key reads a (possibly dotted) key; whitespace around the dots is
// ignored.
fn (mut r TomlReader) read_key() ![]string {
	mut parts := [r.read_simple_key()!]
	for {
		save_pos := r.pos
		save_line := r.line
		save_col := r.col
		r.skip_ws()
		if r.peek() != `.` {
			r.pos = save_pos
			r.line = save_line
			r.col = save_col
			return parts
		}
		r.advance()
		r.skip_ws()
		parts << r.read_simple_key()!
	}
	return parts
}

// ── strings ──────────────────────────────────────────────────────────────────

// read_escape decodes one escape (the reader stands on the `\`) into `out`.
fn (mut r TomlReader) read_escape(mut out []u8) ! {
	r.advance() // `\`
	e := r.peek()
	match e {
		`b` {
			out << 0x08
		}
		`t` {
			out << `\t`
		}
		`n` {
			out << `\n`
		}
		`f` {
			out << 0x0C
		}
		`r` {
			out << `\r`
		}
		`"` {
			out << `"`
		}
		`\\` {
			out << `\\`
		}
		`u`, `U` {
			n := if e == `u` { 4 } else { 8 }
			mut v := u32(0)
			for k in 1 .. n + 1 {
				d := r.peek_at(k)
				hv := json_hex_digit(d) or {
					return r.refuse('`\\${e.ascii_str()}` needs ${n} hex digits')
				}
				v = v * 16 + u32(hv)
			}
			if (v >= 0xD800 && v <= 0xDFFF) || v > 0x10FFFF {
				return r.refuse('`\\${e.ascii_str()}${r.s[r.pos + 1..r.pos + 1 + n]}` is not a Unicode scalar value')
			}
			out << utf32_to_str(v).bytes()
			r.advance_n(n)
		}
		else {
			shown := if e == 0 { '' } else { e.ascii_str() }
			return r.refuse('`\\${shown}` is not a TOML escape (\\b \\t \\n \\f \\r \\" \\\\ \\uXXXX \\UXXXXXXXX)')
		}
	}
	r.advance()
}

// string_char_ok: control characters other than tab are not permitted in a
// string (a multi-line one also takes its newlines, handled by the caller).
fn toml_string_char_ok(c u8) bool {
	return !((c < 0x20 && c != `\t`) || c == 0x7F)
}

fn (mut r TomlReader) read_basic_string() !string {
	r.advance() // `"`
	mut out := []u8{}
	for {
		if r.at_end() || r.at_newline() || r.peek() == `\n` {
			return r.refuse('unterminated basic string')
		}
		c := r.peek()
		if c == `"` {
			r.advance()
			return out.bytestr()
		}
		if c == `\\` {
			r.read_escape(mut out)!
			continue
		}
		if !toml_string_char_ok(c) {
			return r.refuse('${toml_char_phrase(c)} in a string (escape it)')
		}
		out << c
		r.advance()
	}
	return out.bytestr()
}

fn (mut r TomlReader) read_literal_string() !string {
	r.advance() // `'`
	start := r.pos
	for {
		if r.at_end() || r.at_newline() || r.peek() == `\n` {
			return r.refuse('unterminated literal string')
		}
		c := r.peek()
		if c == `'` {
			s := r.s[start..r.pos]
			r.advance()
			return s
		}
		if !toml_string_char_ok(c) {
			return r.refuse('${toml_char_phrase(c)} in a literal string')
		}
		r.advance()
	}
	return ''
}

// read_ml_string reads a `"""` (basic) or `'''` (literal) multi-line string:
// a newline right after the opening delimiter is trimmed; one or two quotes
// may sit just inside the closing delimiter; three in a row end it, so six or
// more is an error; in the basic form a line-ending backslash trims the
// whitespace and newlines after it.
fn (mut r TomlReader) read_ml_string(q u8) !string {
	what := if q == `"` { 'multi-line basic string' } else { 'multi-line literal string' }
	r.advance_n(3)
	if r.at_newline() {
		r.skip_newline()
	}
	mut out := []u8{}
	for {
		if r.at_end() {
			return r.refuse('unterminated ${what}')
		}
		c := r.peek()
		if c == q && r.peek_at(1) == q && r.peek_at(2) == q {
			mut n := 3
			for r.peek_at(n) == q {
				n++
			}
			if n > 5 {
				return r.refuse('${n} quotes in a row end a ${what}; at most two may sit inside its closing delimiter')
			}
			for _ in 0 .. n - 3 {
				out << q
			}
			r.advance_n(n)
			return out.bytestr()
		}
		if r.at_newline() {
			if c == `\r` {
				out << `\r`
				r.advance()
			}
			out << `\n`
			r.advance()
			continue
		}
		if q == `"` && c == `\\` {
			// a line-ending backslash: only whitespace may follow it on its line
			mut k := 1
			for r.peek_at(k) == ` ` || r.peek_at(k) == `\t` {
				k++
			}
			nc := r.peek_at(k)
			if nc == `\n` || (nc == `\r` && r.peek_at(k + 1) == `\n`) {
				r.advance_n(k)
				for r.peek() == ` ` || r.peek() == `\t` || r.at_newline() {
					if r.at_newline() {
						r.skip_newline()
					} else {
						r.advance()
					}
				}
				continue
			}
			r.read_escape(mut out)!
			continue
		}
		if !toml_string_char_ok(c) {
			return r.refuse('${toml_char_phrase(c)} in a ${what}')
		}
		out << c
		r.advance()
	}
	return ''
}

// ── values ───────────────────────────────────────────────────────────────────

fn (mut r TomlReader) read_value() !JV {
	r.depth++
	defer {
		r.depth--
	}
	if r.depth > max_recursion_depth {
		return r.refuse('value nesting exceeds limit (${max_recursion_depth})')
	}
	c := r.peek()
	match c {
		`"` {
			if r.peek_at(1) == `"` && r.peek_at(2) == `"` {
				return JV(r.read_ml_string(`"`)!)
			}
			return JV(r.read_basic_string()!)
		}
		`'` {
			if r.peek_at(1) == `'` && r.peek_at(2) == `'` {
				return JV(r.read_ml_string(`'`)!)
			}
			return JV(r.read_literal_string()!)
		}
		`[` {
			return r.read_array()
		}
		`{` {
			return r.read_inline_table()
		}
		`t` {
			if r.s[r.pos..].starts_with('true') && !toml_is_bare_key_char(r.peek_at(4)) {
				r.advance_n(4)
				return JV(true)
			}
		}
		`f` {
			if r.s[r.pos..].starts_with('false') && !toml_is_bare_key_char(r.peek_at(5)) {
				r.advance_n(5)
				return JV(false)
			}
		}
		else {}
	}
	if toml_is_digit(c) || c == `+` || c == `-` || c == `i` || c == `n` {
		return r.read_number_or_date()
	}
	if c == 0 || r.at_newline() || c == `#` {
		return r.refuse('a key/value pair has no value (unspecified values are invalid)')
	}
	return r.refuse('${toml_char_phrase(c)} does not start a TOML value (a string is quoted; true and false are lowercase)')
}

fn (mut r TomlReader) read_array() !JV {
	r.advance() // `[`
	mut items := []JV{}
	for {
		r.skip_ws_comments_newlines()!
		if r.peek() == `]` {
			r.advance()
			return JV(items)
		}
		if r.peek() == `,` {
			return r.refuse('`,` with no value before it in an array')
		}
		if r.at_end() {
			return r.refuse('unterminated array (no closing `]`)')
		}
		items << r.read_value()!
		r.skip_ws_comments_newlines()!
		c := r.peek()
		if c == `,` {
			r.advance()
			continue
		}
		if c == `]` {
			r.advance()
			return JV(items)
		}
		if c == 0 {
			return r.refuse('unterminated array (no closing `]`)')
		}
		return r.refuse('${toml_char_phrase(c)} after an array value; a `,` or the closing `]` must follow it')
	}
	return JV(items)
}

fn (mut r TomlReader) read_inline_table() !JV {
	r.advance() // `{`
	mut b := new_toml_builder()
	r.skip_ws()
	if r.peek() == `}` {
		r.advance()
		return JV(map[string]JV{})
	}
	for {
		r.skip_ws()
		if r.at_end() || r.at_newline() {
			return r.refuse('an inline table must close on its line (no newlines between its braces)')
		}
		if r.peek() == `,` {
			return r.refuse('`,` with no key/value pair before it in an inline table')
		}
		kline, kcol := r.line, r.col
		key := r.read_key()!
		r.skip_ws()
		if r.peek() != `=` {
			return r.refuse('inline table key `${toml_key_text(key)}` is not followed by `=`')
		}
		r.advance()
		r.skip_ws()
		v := r.read_value()!
		b.set_dotted(0, key, v) or { return toml_parse_error_at(kline, kcol, err.msg()) }
		r.skip_ws()
		c := r.peek()
		if c == `}` {
			r.advance()
			return b.to_jv(0)
		}
		if c == `,` {
			r.advance()
			r.skip_ws()
			if r.peek() == `}` {
				return r.refuse('a trailing `,` is not permitted in an inline table')
			}
			continue
		}
		if c == 0 || r.at_newline() || c == `\n` {
			return r.refuse('an inline table must close on its line (no newlines between its braces)')
		}
		return r.refuse('${toml_char_phrase(c)} after an inline table value; a `,` or the closing `}` must follow it')
	}
	return JV(map[string]JV{})
}

// toml_digits_ok: digits of `ok`, an underscore only between two digits.
fn toml_digits_ok(s string, ok fn (u8) bool) bool {
	if s.len == 0 {
		return false
	}
	for i, c in s {
		if c == `_` {
			if i == 0 || i == s.len - 1 || !ok(s[i - 1]) || !ok(s[i + 1]) {
				return false
			}
			continue
		}
		if !ok(c) {
			return false
		}
	}
	return true
}

fn toml_dec_digit(c u8) bool {
	return c >= `0` && c <= `9`
}

fn toml_hex_digit(c u8) bool {
	return (c >= `0` && c <= `9`) || (c >= `a` && c <= `f`) || (c >= `A` && c <= `F`)
}

fn toml_oct_digit(c u8) bool {
	return c >= `0` && c <= `7`
}

fn toml_bin_digit(c u8) bool {
	return c == `0` || c == `1`
}

// toml_dec_int_ok: an unsigned decimal integer part — `0`, or digits with no
// leading zero, an underscore only between digits.
fn toml_dec_int_ok(s string) bool {
	if !toml_digits_ok(s, toml_dec_digit) {
		return false
	}
	return s == '0' || s[0] != `0`
}

// read_number_or_date reads the token at the reader (up to a delimiter) and
// answers the integer, float, date-time, date or time it spells — or refuses.
fn (mut r TomlReader) read_number_or_date() !JV {
	line, col := r.line, r.col
	start := r.pos
	for r.pos < r.s.len {
		c := r.s[r.pos]
		if c == ` ` && r.pos - start == 10 && toml_is_digit(r.peek_at(1)) && toml_looks_date(r.s[start..r.pos]) {
			// `1979-05-27 07:32:00`: a space may separate a date and a time
			r.advance()
			continue
		}
		if c == ` ` || c == `\t` || c == `,` || c == `]` || c == `}` || c == `#` || c == `\n`
			|| c == `\r` {
			break
		}
		r.advance()
	}
	tok := r.s[start..r.pos]
	return toml_scalar(tok) or { return toml_parse_error_at(line, col, err.msg()) }
}

fn toml_looks_date(s string) bool {
	return s.len == 10 && s[4] == `-` && s[7] == `-` && s.bytes().all(toml_is_digit(it) || it == `-`)
}

fn toml_scalar(tok string) !JV {
	if tok.len == 0 {
		return error('a key/value pair has no value (unspecified values are invalid)')
	}
	body := if tok[0] == `+` || tok[0] == `-` { tok[1..] } else { tok }
	if body in ['inf', 'nan'] {
		// #1875 §12, ruled (a): cx floats are finite-only.
		return error('`${tok}` is a TOML special float; cx floats are finite-only, so it is refused (conversions.md §6.1)')
	}
	// date / date-time / time
	if tok.len >= 5 && toml_is_digit(tok[0]) && ((tok.len > 4 && tok[4] == `-`)
		|| (tok.len > 2 && tok[2] == `:`)) {
		return toml_temporal(tok)
	}
	if tok.starts_with('0x') || tok.starts_with('0o') || tok.starts_with('0b') {
		digits := tok[2..]
		base := if tok[1] == `x` { 16 } else if tok[1] == `o` { 8 } else { 2 }
		ok := if base == 16 {
			toml_digits_ok(digits, toml_hex_digit)
		} else if base == 8 {
			toml_digits_ok(digits, toml_oct_digit)
		} else {
			toml_digits_ok(digits, toml_bin_digit)
		}
		if !ok {
			return error('`${tok}` is not a TOML integer')
		}
		v := toml_int_checked(digits.replace('_', ''), base, false) or {
			return error('`${tok}` does not fit a 64-bit signed integer')
		}
		return JV(v)
	}
	// decimal integer or float
	mut i := 0
	for i < body.len && (toml_is_digit(body[i]) || body[i] == `_`) {
		i++
	}
	int_part := body[..i]
	if !toml_dec_int_ok(int_part) {
		return error('`${tok}` is not a TOML number (no leading zeros; an underscore only between digits)')
	}
	if i == body.len {
		v := toml_int_checked(body.replace('_', ''), 10, tok[0] == `-`) or {
			return error('`${tok}` does not fit a 64-bit signed integer')
		}
		return JV(v)
	}
	mut rest := body[i..]
	if rest[0] == `.` {
		mut j := 1
		for j < rest.len && (toml_is_digit(rest[j]) || rest[j] == `_`) {
			j++
		}
		if !toml_digits_ok(rest[1..j], toml_dec_digit) {
			return error('`${tok}` is not a TOML float (a decimal point needs a digit on each side)')
		}
		rest = rest[j..]
	}
	if rest.len > 0 {
		if rest[0] != `e` && rest[0] != `E` {
			return error('`${tok}` is not a TOML value')
		}
		mut ex := rest[1..]
		if ex.len > 0 && (ex[0] == `+` || ex[0] == `-`) {
			ex = ex[1..]
		}
		if !toml_digits_ok(ex, toml_dec_digit) {
			return error('`${tok}` is not a TOML float (an exponent needs digits)')
		}
	}
	fv := cx_atof64(tok.replace('_', '')) or { return error('`${tok}` is not a TOML float') }
	// #1113 (audit F9): CX floats are finite-only (json.md §4.4).
	if math.is_inf(fv, 0) || math.is_nan(fv) {
		return error('`${tok}` is outside the finite float range — CX floats are finite-only (json.md §4.4)')
	}
	return JV(fv)
}

// toml_int_checked reads validated digits in `base` as an i64, refusing a
// value outside [-2^63, 2^63-1] — TOML 1.0.0 "Integer": "If an integer cannot
// be represented losslessly, an error must be thrown". strconv.parse_int
// clamps to the bound instead (0xFFFFFFFFFFFFFFFF read as 2^63-1).
fn toml_int_checked(digits string, base int, neg bool) !i64 {
	limit := if neg { u64(9223372036854775808) } else { u64(9223372036854775807) }
	mut acc := u64(0)
	for c in digits {
		d := if c >= `0` && c <= `9` {
			u64(c - `0`)
		} else if c >= `a` && c <= `f` {
			u64(c - `a` + 10)
		} else {
			u64(c - `A` + 10)
		}
		if acc > (limit - d) / u64(base) {
			return error('out of range')
		}
		acc = acc * u64(base) + d
	}
	if neg {
		return if acc == u64(9223372036854775808) { i64(-9223372036854775807 - 1) } else { -i64(acc) }
	}
	return i64(acc)
}

fn toml_num(s string, from int, n int) int {
	mut v := 0
	for k in from .. from + n {
		if k >= s.len || !toml_is_digit(s[k]) {
			return -1
		}
		v = v * 10 + int(s[k] - `0`)
	}
	return v
}

// toml_time_ok checks `HH:MM:SS[.frac]` at the head of `s` and answers its
// length (or -1).
fn toml_time_len(s string) int {
	if s.len < 8 || s[2] != `:` || s[5] != `:` {
		return -1
	}
	h, m, sec := toml_num(s, 0, 2), toml_num(s, 3, 2), toml_num(s, 6, 2)
	if h < 0 || m < 0 || sec < 0 || h > 23 || m > 59 || sec > 60 {
		return -1
	}
	mut n := 8
	if n < s.len && s[n] == `.` {
		n++
		f0 := n
		for n < s.len && toml_is_digit(s[n]) {
			n++
		}
		if n == f0 {
			return -1
		}
	}
	return n
}

fn toml_temporal(tok string) !JV {
	bad := error('`${tok}` is not a TOML date, time or date-time')
	if tok.len > 2 && tok[2] == `:` {
		// local time: the `time` kind (cx-private#1876, which replaces
		// #1875 §13's declared string loss). A leap second (:60) is refused
		// as a datetime's is — the cx clock has none (cxdm.md §2.3).
		if toml_time_len(tok) != tok.len || !is_time(tok) {
			return bad
		}
		return JV(JVTyped{
			typ:  'time'
			text: tok
		})
	}
	if tok.len < 10 || tok[4] != `-` || tok[7] != `-` {
		return bad
	}
	y, mo, d := toml_num(tok, 0, 4), toml_num(tok, 5, 2), toml_num(tok, 8, 2)
	if y < 0 || mo < 1 || mo > 12 || d < 1 || d > days_in_month(y, mo) {
		return bad
	}
	if tok.len == 10 {
		return JV(JVTyped{
			typ:  'date'
			text: tok
		})
	}
	sep := tok[10]
	if sep != `T` && sep != `t` && sep != ` ` {
		return bad
	}
	tl := toml_time_len(tok[11..])
	if tl < 0 {
		return bad
	}
	if toml_num(tok, 17, 2) == 60 {
		return error('`${tok}` has a leap second; cx datetimes have none')
	}
	mut off := tok[11 + tl..]
	if off.len > 0 {
		if off == 'Z' || off == 'z' {
			off = 'Z'
		} else if off.len == 6 && (off[0] == `+` || off[0] == `-`) && off[3] == `:` {
			oh, om := toml_num(off, 1, 2), toml_num(off, 4, 2)
			if oh < 0 || om < 0 || oh > 23 || om > 59 {
				return bad
			}
		} else {
			return bad
		}
	}
	text := '${tok[..10]}T${tok[11..11 + tl]}${off}'
	if !is_datetime(text) {
		return bad
	}
	return JV(JVTyped{
		typ:  'datetime'
		text: text
	})
}

// ── the document ─────────────────────────────────────────────────────────────

pub fn parse_toml(src0 string) !Document {
	src := codec_text_boundary('TOML', src0)!
	mut r := TomlReader{
		s: src
	}
	mut b := new_toml_builder()
	mut table := 0
	for {
		r.skip_ws()
		if r.at_end() {
			break
		}
		c := r.peek()
		if c == `#` {
			r.skip_comment()!
			r.end_of_line('a comment')!
			continue
		}
		if r.at_newline() {
			r.skip_newline()
			continue
		}
		line, col := r.line, r.col
		if c == `[` {
			aot := r.peek_at(1) == `[`
			r.advance_n(if aot { 2 } else { 1 })
			r.skip_ws()
			path := r.read_key()!
			r.skip_ws()
			if aot {
				if r.peek() != `]` || r.peek_at(1) != `]` {
					return r.refuse('array-of-tables header `[[${toml_key_text(path)}` is not closed by `]]`')
				}
				r.advance_n(2)
				table = b.aot_header(path) or { return toml_parse_error_at(line, col, err.msg()) }
			} else {
				if r.peek() != `]` {
					return r.refuse('table header `[${toml_key_text(path)}` is not closed by `]`')
				}
				r.advance()
				table = b.table_header(path) or { return toml_parse_error_at(line, col, err.msg()) }
			}
			r.end_of_line('a table header')!
			continue
		}
		if c == `\r` || (c < 0x20 && c != `\t`) || c == 0x7F {
			return r.refuse('${toml_char_phrase(c)} between expressions')
		}
		key := r.read_key()!
		r.skip_ws()
		if r.peek() != `=` {
			return r.refuse('key `${toml_key_text(key)}` is not followed by `=`')
		}
		r.advance()
		r.skip_ws()
		v := r.read_value()!
		b.set_dotted(table, key, v) or { return toml_parse_error_at(line, col, err.msg()) }
		r.end_of_line('a key/value pair')!
	}
	// #5: import losslessly to the native value model (Map/Array/scalars),
	// matching JSON/YAML — TOML tables → nested maps, arrays-of-tables →
	// arrays of maps — not synthesized elements. No XML namespaces in TOML.
	return jv_to_value_doc(b.to_jv(0))
}

pub fn parse_toml_cx(src string) !ParseResult {
	doc := parse_toml(src)!
	return ParseResult{
		is_multi: false
		single:   doc
	}
}
