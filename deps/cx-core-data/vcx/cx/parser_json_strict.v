module cx

import math
import math.bits

// parser_json_strict.v — the STRICT JSON reader (RFC 8259), Ring-0.
//
// RULED: CR-1 (ledger/rulings_2026_08_30_codec_ring_layering.md, #1126): every
// registered codec's text parse/emit core is Ring-0 BY CONTRACT. This reader
// used to live in `vcx/code/stdlib_json.v`, which `cx` cannot import, so the
// base codec table carried json with EMIT only and the parse half arrived
// through a runtime overlay populated by `code`'s init(). Any artifact that
// does not link `code` — the shipped `data` profile's CLI and libcx-core —
// therefore had no json parser at all, while nine `cx_json_to_*` ABI symbols
// stayed exported and non-functional. Nothing in the reader ever needed Ring 1:
// its ONLY upward dependency was error-value construction.
//
// RULED: CR-2 — the core speaks V `!` errors. It NEVER constructs an err
// element: `mk_err` fires the §9.6 raise-stage observe hook, which is evaluator
// territory. The Ring-1 boundary (`json_do_parse`, vcx/code/stdlib_json.v)
// converts `!` → err value exactly once, in one direction.
//
// RULED: CR-5 (#1128) — a refusal carries its POSITION. The shape is the TF-9
// contract shape, position placed right after the class token, mirroring the
// XML reader (`cx-err:CXER0100 PARSE_ERROR: XML — 1:5: …`):
//
//     cx-err:CXER3100 E_JSON_MALFORMED: 2:8: unexpected character "x"
//
// Refusals with no position in the source — the byte cap, and the
// conversions.md §0.4 encoding-boundary refusal, both of which are decided
// BEFORE a byte is read — omit the `line:col:` segment rather than pointing at
// a spurious 1:1.
//
// ── value model (json.md §2) ─────────────────────────────────────────
//   JSON null/bool/int/float/string → ScalarNode of the matching kind.
//   JSON array  → Element{ name: '__cx_arr__', items }   (renders [a, b]).
//   JSON object → MapNode (renders {k: v}). RULED: RP-3 (#1206) — the object
//                 IS the map carrier; it used to be an `Element` named
//                 `__cx_map__` holding one child `Element` PER FIELD, which
//                 cost 96 B of pure carrier per 15-byte field and 15 MB of
//                 the JSON lane's 35 MB. Keys are STRINGS by definition
//                 (json.md §2); the `cx:key-type` sidecar re-types them
//                 afterwards, in the conversion lane, exactly as before.
//   Parse NEVER synthesizes a CX element. The one exception is the lossless
//   `named` encoding {"$tag","$attrs","$children"} (json_maybe_named), which
//   is the parse INVERSE of emit_named.

// ── error codes (json.md §5) ─────────────────────────────────────────
pub const json_err_malformed = 'cx-err:CXER3100' // E_JSON_MALFORMED
pub const json_err_depth = 'cx-err:CXER3101' // E_JSON_DEPTH_EXCEEDED
pub const json_err_bytes = 'cx-err:CXER3102' // E_JSON_BYTES_EXCEEDED
pub const json_err_unsupported = 'cx-err:CXER3103' // E_JSON_UNSUPPORTED_VALUE
pub const json_err_nan = 'cx-err:CXER3104' // E_JSON_NAN_DISALLOWED
pub const json_err_range = 'cx-err:CXER3105' // E_JSON_NUMBER_OUT_OF_RANGE
pub const json_err_dup_key = 'cx-err:CXER3106' // E_JSON_DUPLICATE_KEY

// ── scalar builders ──────────────────────────────────────────────────

pub fn jnode_str(s string) Node {
	return mk_scalar(ScalarType.string_type, sv_of(s))
}

pub fn jnode_int(i i64) Node {
	return mk_scalar(ScalarType.int_type, sv_of(i))
}

pub fn jnode_float(f f64) Node {
	return mk_scalar(ScalarType.float_type, sv_of(f))
}

pub fn jnode_bool(b bool) Node {
	return mk_scalar(ScalarType.bool_type, sv_of(b))
}

pub fn jnode_null() Node {
	return mk_scalar(ScalarType.null_type, sv_of(NullValue{}))
}

pub fn jnode_bytes(s string) Node {
	return mk_scalar(ScalarType.bytes_type, sv_of(s))
}

pub fn jnode_seq(items []Node) Node {
	return mk_element(Element{ name: marker_seq_name, items: items })
}

pub fn jnode_arr(items []Node) Node {
	return mk_element(Element{ name: marker_arr_name, items: items })
}

// jnode_map builds the JSON object value. RULED: RP-3 — the object IS a
// `MapNode`; the `__cx_map__` envelope (an `Element` per object PLUS one per
// field) is gone, and with it the flatten stage that used to lower it.
pub fn jnode_map(entries []MapEntry) Node {
	return mk_map_node(MapNode{ es: entries })
}

// jnode_as_str reads a string ScalarNode. The Ring-1 argument readers annotate
// an operand-kind fault on their reject path; this one does not — it is used
// only INSIDE the parser, where a non-string is a shape decision (fall back to
// the plain map), never a caller error.
fn jnode_as_str(n Node) ?string {
	if n.is_string() {
		return n.string_value()
	}
	return none
}

// json_maybe_named reconstructs a CX element from the lossless `named` encoding
// {"$tag","$attrs","$children"} (json.md §2) — the parse inverse of emit_named,
// completing the lossless element round-trip (`parse(emit(el)) ≡ el`). An object
// whose keys are EXACTLY a subset of {$tag,$attrs,$children} WITH $tag present
// becomes that element; any other shape returns the plain map unchanged.
pub fn json_maybe_named(entries []MapEntry) Node {
	mut tag := ''
	mut have_tag := false
	mut attrs := mk_text('')
	mut children := mk_text('')
	for en in entries {
		match en.key_str() {
			'\$tag' {
				tag = jnode_as_str(en.value) or { return jnode_map(entries) }
				have_tag = true
			}
			'\$attrs' {
				attrs = en.value
			}
			'\$children' {
				children = en.value
			}
			else {
				return jnode_map(entries) // extra key → ordinary data object
			}
		}
	}
	if !have_tag {
		return jnode_map(entries)
	}
	mut el := Element{
		name: tag
	}
	if attrs.is_map_node() {
		for ae in attrs.map_node().entries() {
			if ae.value.is_scalar_node() {
				el.attrs << Attribute{
					name:  ae.key_str()
					value: ae.value.scalar_value()
				}
			} else {
				// a non-scalar `$attrs` value is outside the `named`
				// subset (json.md §2) — bail to the plain map rather
				// than silently dropping the attribute; the
				// conversion-lane envelope walk (#475) owns the
				// extended shapes.
				return jnode_map(entries)
			}
		}
	}
	if children.is_array_node() {
		el.items = children.array_node().items.clone()
	} else if children.is_sequence_node() {
		el.items = children.sequence_node().items.clone()
	} else if children.is_element() {
		cm := children.element()
		if cm.name in [marker_arr_name, marker_seq_name] {
			el.items = cm.items.clone()
		}
	}
	return mk_element(el)
}

// ── the parse policy (json.md §3.1) ──────────────────────────────────
//
// JsonParseOpts is the plain Ring-0 image of the option map the module verb
// reads (`lenient` / `number-mode` / `max-depth` / `max-bytes`). Every zero
// value is the default the option-less verb already applied, so
// `JsonParseOpts{}` is exactly `[$json:parse]`.
pub struct JsonParseOpts {
pub mut:
	// lenient: accept the JSON5-ish relaxations — comments, trailing commas,
	// bare identifier keys, NaN / Infinity, last-value-wins duplicate keys.
	lenient bool
	// number_mode: auto | all-float | string | all-decimal.
	number_mode string = 'auto'
	// max_depth: nesting bound (CXER3101 above it).
	max_depth int = 100
	// max_bytes: input byte cap, 0 = uncapped (CXER3102 above it).
	max_bytes int
}

// ── parser ───────────────────────────────────────────────────────────

// json_swar_special answers a mask whose LOWEST set bit is the high bit of the
// first byte of `w` (in memory order) that is a quote, a backslash or below
// 0x20 — zero when none is. The has-zero test is exact for the lowest match
// (a borrow only runs upward), so the first special byte is found without a
// byte loop (cx-private#1869).
@[inline]
fn json_swar_special(w u64) u64 {
	lo := u64(0x0101010101010101)
	xq := w ^ u64(0x2222222222222222)
	xb := w ^ u64(0x5c5c5c5c5c5c5c5c)
	return (((xq - lo) & ~xq) | ((xb - lo) & ~xb) | ((w - u64(0x2020202020202020)) & ~w)) & u64(0x8080808080808080)
}

// json_dup_scan_max: an object with fewer keys finds a duplicate key by a
// linear scan; past it, by a hash map (cx-private#1869).
const json_dup_scan_max = 16

struct JsonParser {
mut:
	s           string
	pos         int
	lenient     bool
	number_mode string // auto|all-float|string|all-decimal
	num_auto    bool   // number_mode == 'auto', asked once per parse, not once per number
	max_depth   int
	depth       int
	err_code    string
	err_msg     string
	err_line    int
	err_col     int
	// the value / entry stacks parse_array and parse_object gather on, and
	// the key-intern map (parse_string_k) — pooled across parses
	// (parser_json_scratch.v); released by the entry points when the parse
	// is out
	sc &JsonScratch = unsafe { nil }
	// keys_canon — every object key read so far in this parse is the intern
	// table's canonical string for its text (parse_string_k), so two keys are
	// the same text exactly when they are the same string; the duplicate-key
	// scan compares pointers (cx-private#1869). Cleared by the first key the
	// table does not hold (an escaped key, a lenient bare key, a full table).
	keys_canon bool = true
}

// json_shape_max — the record shapes one scratch keeps (a page of records
// has one or two; a reader of many record kinds stops making them past this
// many until the set is emptied — see object_node).
const json_shape_max = 16

fn new_json_parser(s string, opts JsonParseOpts) JsonParser {
	return JsonParser{
		s:           s
		lenient:     opts.lenient
		number_mode: opts.number_mode
		num_auto:    opts.number_mode == 'auto'
		max_depth:   opts.max_depth
		sc:          json_scratch_acquire()
	}
}

// cp_at_cursor decodes the UTF-8 sequence starting at the cursor. `p.s` is a
// string, so the four bytes a sequence can span are copied into a window
// rather than the whole tail — this is a cold refusal path, and the window is
// bounded.
fn (p JsonParser) cp_at_cursor() (rune, int) {
	end := if p.pos + 4 < p.s.len { p.pos + 4 } else { p.s.len }
	return utf8_cp_at(p.s[p.pos..end].bytes(), 0)
}

// offending_input_phrase / offending_escape_phrase name the input byte at the
// cursor by its VALUE — the decoded character with its codepoint when the
// UTF-8 sequence starting here is complete, the byte's own value when it is
// not.
//
// #1547: both call sites used to paste the raw byte in as a character
// (`c.ascii_str()`), so one byte of a multi-byte sequence made the message
// invalid UTF-8 — and here that message travels in an [err] VALUE, so a cx
// program that reads `$e@message` receives bytes it cannot decode. An ASCII
// byte keeps its existing spelling; `conformance/conversions.cxd` pins it.
fn (p JsonParser) offending_input_phrase() string {
	c := p.s[p.pos]
	if c < 0x80 {
		return 'unexpected character "${c.ascii_str()}"'
	}
	cp, sz := p.cp_at_cursor()
	if sz > 0 {
		return 'unexpected character "${cp.str()}" (U+${u32(cp):04X})'
	}
	return 'unexpected byte 0x${c:02x}'
}

fn (p JsonParser) offending_escape_phrase() string {
	c := p.s[p.pos]
	if c < 0x80 {
		return 'invalid escape "\\${c.ascii_str()}"'
	}
	cp, sz := p.cp_at_cursor()
	if sz > 0 {
		return 'invalid escape "\\${cp.str()}" (U+${u32(cp):04X})'
	}
	return 'invalid escape: byte 0x${c:02x} after a backslash'
}

// fail records the FIRST refusal and the position it happened at (CR-5).
// Errors are cold, so resolving the byte offset to line:col with one scan
// here costs nothing on the success path.
fn (mut p JsonParser) fail(ecode string, msg string) {
	if p.err_code == '' {
		p.err_code = ecode
		p.err_msg = msg
		line, col := json_line_col(p.s, p.pos)
		p.err_line = line
		p.err_col = col
	}
}

// refusal_text renders the accumulated failure as the TF-9 contract shape.
fn (p &JsonParser) refusal_text() string {
	if p.err_code == '' {
		// Unreachable in practice: every `none` return sets a code first.
		return '${json_err_malformed} E_JSON_MALFORMED: parse failed'
	}
	return json_refusal_text(p.err_code, p.err_msg, p.err_line, p.err_col)
}

// json_refusal_text splices `line:col: ` in right after the named class token,
// mirroring the XML reader's placement. A refusal with no position (line 0)
// renders without the segment.
fn json_refusal_text(ecode string, msg string, line int, col int) string {
	if line <= 0 {
		return '${ecode} ${msg}'
	}
	idx := msg.index(': ') or { return '${ecode} ${msg}' }
	return '${ecode} ${msg[..idx + 2]}${line}:${col}: ${msg[idx + 2..]}'
}

// json_line_col resolves a byte offset to a 1-based line and 1-based column
// (columns counted in bytes, as the XML reader counts them).
fn json_line_col(s string, pos int) (int, int) {
	mut p := pos
	if p < 0 {
		p = 0
	}
	if p > s.len {
		p = s.len
	}
	mut line := 1
	mut last_nl := -1
	for i in 0 .. p {
		if s[i] == `\n` {
			line++
			last_nl = i
		}
	}
	return line, p - last_nl
}

// skip_ws steps over whitespace (and, lenient, comments). Inline: most calls
// land on a token byte — compact JSON has no whitespace at all — and answer
// at once; the loop is skip_ws_run (cx-private#1869: the call itself was ~7 %
// of a 1 KB parse).
@[inline]
fn (mut p JsonParser) skip_ws() {
	if p.pos < p.s.len {
		c := unsafe { p.s.str[p.pos] }
		if c > ` ` && c != `/` {
			return
		}
		p.skip_ws_run()
	}
}

fn (mut p JsonParser) skip_ws_run() {
	for p.pos < p.s.len {
		c := p.s[p.pos]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` {
			p.pos++
			continue
		}
		if p.lenient && c == `/` && p.pos + 1 < p.s.len {
			n := p.s[p.pos + 1]
			if n == `/` {
				p.pos += 2
				for p.pos < p.s.len && p.s[p.pos] != `\n` {
					p.pos++
				}
				continue
			}
			if n == `*` {
				p.pos += 2
				for p.pos + 1 < p.s.len && !(p.s[p.pos] == `*` && p.s[p.pos + 1] == `/`) {
					p.pos++
				}
				p.pos += 2
				continue
			}
		}
		break
	}
}

// parse_value parses one JSON value at the current position. Returns
// none + sets err_code on failure.
fn (mut p JsonParser) parse_value() ?Node {
	p.skip_ws()
	if p.pos >= p.s.len {
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: unexpected end of input')
		return none
	}
	c := p.s[p.pos]
	match c {
		`{` { return p.parse_object() }
		`[` { return p.parse_array() }
		`"` {
			str := p.parse_string()?
			return jnode_str(str)
		}
		`t`, `f` { return p.parse_bool() }
		`n` { return p.parse_null_or_nan() }
		`N` { return p.parse_nan() }
		`I` { return p.parse_infinity(false) }
		`-` {
			if p.pos + 1 < p.s.len && p.s[p.pos + 1] == `I` {
				p.pos++
				return p.parse_infinity(true)
			}
			return p.parse_number()
		}
		`0`...`9` { return p.parse_number() }
		else {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: ${p.offending_input_phrase()}')
			return none
		}
	}
}

fn (mut p JsonParser) expect_lit(lit string) bool {
	if p.pos + lit.len <= p.s.len && p.s[p.pos..p.pos + lit.len] == lit {
		p.pos += lit.len
		return true
	}
	return false
}

fn (mut p JsonParser) parse_bool() ?Node {
	if p.expect_lit('true') {
		return jnode_bool(true)
	}
	if p.expect_lit('false') {
		return jnode_bool(false)
	}
	p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid literal')
	return none
}

fn (mut p JsonParser) parse_null_or_nan() ?Node {
	if p.expect_lit('null') {
		return jnode_null()
	}
	p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid literal')
	return none
}

fn (mut p JsonParser) parse_nan() ?Node {
	if p.lenient && p.expect_lit('NaN') {
		return jnode_float(json_f64_nan())
	}
	p.fail(json_err_malformed, 'E_JSON_MALFORMED: NaN not allowed in strict mode')
	return none
}

fn (mut p JsonParser) parse_infinity(neg bool) ?Node {
	if p.lenient && p.expect_lit('Infinity') {
		return jnode_float(if neg { json_f64_neg_inf() } else { json_f64_inf() })
	}
	p.fail(json_err_malformed, 'E_JSON_MALFORMED: Infinity not allowed in strict mode')
	return none
}

fn (mut p JsonParser) parse_string() ?string {
	return p.parse_string_k(false, -1)
}

// parse_string_k reads a string; a KEY (`key`) with no escape is interned per
// parse, so a document's repeated keys share one string (cx-private#1869: a
// page of records spent an allocation, and its bytes, on every key).
fn (mut p JsonParser) parse_string_k(key bool, slot int) ?string {
	// assumes current char is the opening quote
	p.pos++ // skip "
	// cx-private#1869 (json-codec rows): the common string has no escape —
	// scan to its closing quote and take the slice in one copy, instead of
	// growing a byte buffer one byte at a time.
	start := p.pos
	mut q := p.pos
	for q < p.s.len {
		// eight bytes at a time while none is a quote, a backslash or a
		// control character (which the byte loop below refuses, #1868 §2)
		for q + 8 <= p.s.len {
			mut w := u64(0)
			unsafe { vmemcpy(&w, p.s.str + q, 8) }
			m := json_swar_special(w)
			if m != 0 {
				// straight to the first special byte (little-endian load:
				// the first byte in memory is the lowest)
				$if little_endian {
					q += bits.trailing_zeros_64(m) >> 3
				}
				break
			}
			q += 8
		}
		if q >= p.s.len {
			break
		}
		b := p.s[q]
		if b == `"` {
			p.pos = q + 1
			if key {
				n := q - start
				if slot >= 0 {
					r := p.sc.recent[slot]
					if r.len == n && unsafe { vmemcmp(r.str, p.s.str + start, n) } == 0 {
						return r
					}
				}
				view := unsafe { tos(p.s.str + start, n) }
				if k := p.sc.keys[view] {
					if slot >= 0 {
						p.sc.recent[slot] = k
					}
					return k
				}
				k := p.s[start..q]
				if p.sc.keys.len < 4096 {
					p.sc.keys[k] = k
					if slot >= 0 {
						p.sc.recent[slot] = k
					}
				} else {
					p.keys_canon = false
				}
				return k
			}
			return p.s[start..q]
		}
		if b == `\\` || b < 0x20 {
			break
		}
		q++
	}
	if key {
		p.keys_canon = false
	}
	mut out := []u8{cap: q - start + 16}
	unsafe { out.push_many(p.s.str + start, q - start) }
	p.pos = q
	for p.pos < p.s.len {
		c := p.s[p.pos]
		if c == `"` {
			p.pos++
			return out.bytestr()
		}
		if c == `\\` {
			p.pos++
			if p.pos >= p.s.len {
				break
			}
			e := p.s[p.pos]
			match e {
				`"` { out << `"` }
				`\\` { out << `\\` }
				`/` { out << `/` }
				`b` { out << 0x08 }
				`f` { out << 0x0c }
				`n` { out << `\n` }
				`r` { out << `\r` }
				`t` { out << `\t` }
				`u` {
					r := p.parse_unicode_escape() or { return none }
					out << r.bytes()
				}
				else {
					p.fail(json_err_malformed, 'E_JSON_MALFORMED: ${p.offending_escape_phrase()}')
					return none
				}
			}
			p.pos++
			continue
		}
		if c < 0x20 {
			// RFC 8259 §7: U+0000..U+001F MUST be escaped inside a string; a raw
			// one refuses in both modes (cx-private#1868 §2, JSONTestSuite
			// n_string_unescaped_*). Lenient's relaxations (json.md §3.1) do
			// not include it.
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: unescaped control character U+00${c.hex().to_upper()} in string')
			return none
		}
		out << c
		p.pos++
	}
	p.fail(json_err_malformed, 'E_JSON_MALFORMED: unterminated string')
	return none
}

// parse_unicode_escape parses `\uXXXX` (current pos is at `u`), handling
// surrogate pairs. Returns the decoded rune as a string (UTF-8).
fn (mut p JsonParser) parse_unicode_escape() ?string {
	hi := p.read_hex4() or { return none }
	if hi >= 0xD800 && hi <= 0xDBFF {
		// high surrogate — expect a following \uXXXX low surrogate
		if p.pos + 2 < p.s.len && p.s[p.pos + 1] == `\\` && p.s[p.pos + 2] == `u` {
			p.pos += 2
			lo := p.read_hex4() or { return none }
			if lo >= 0xDC00 && lo <= 0xDFFF {
				cp := 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
				return utf32_to_str(u32(cp))
			}
		}
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: unpaired surrogate')
		return none
	}
	if hi >= 0xDC00 && hi <= 0xDFFF {
		// A low surrogate with no high one before it is as unpaired as a lone
		// high one: it has no code point, and its three-byte encoding is not
		// UTF-8, so no cx string may hold it (cx-private#1868 §4).
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: unpaired surrogate')
		return none
	}
	return utf32_to_str(u32(hi))
}

// read_hex4 reads 4 hex digits starting AFTER the `u`. Leaves pos at the
// last hex digit (caller's loop does the final p.pos++).
fn (mut p JsonParser) read_hex4() ?int {
	if p.pos + 4 >= p.s.len {
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: truncated \\u escape')
		return none
	}
	mut v := 0
	for k in 1 .. 5 {
		d := json_hex_digit(p.s[p.pos + k]) or {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid hex in \\u escape')
			return none
		}
		v = v * 16 + d
	}
	p.pos += 4
	return v
}

// parse_number reads RFC 8259 §6's number and nothing wider, in both modes
// (json.md §3.1 lists lenient's relaxations; none is a number spelling):
//   number = [ minus ] int [ frac ] [ exp ]
//   int = zero / ( digit1-9 *DIGIT ); frac = "." 1*DIGIT; exp = e [ - / + ] 1*DIGIT
// A leading zero before a digit (`012`, `-01`), a point with no digit after it
// (`1.`, `2.e3`), an exponent marker with no digit after it (`0e`, `1.0e+`)
// and a missing integer part (`-.5`) refuse CXER3100 — they were read as
// numbers at exit 0 (cx-private#1868 §1, JSONTestSuite n_number_*).
fn (mut p JsonParser) parse_number() ?Node {
	start := p.pos
	mut is_float := false
	if p.pos < p.s.len && p.s[p.pos] == `-` {
		p.pos++
	}
	int_start := p.pos
	// cx-examples#296/#298: the digits accumulate as they are scanned, so the
	// common number (an int that fits 18 digits, a float of at most 19
	// significant digits within 10^±22) is read without cutting its text out
	// of the document or running strconv; anything else takes the text path
	// below, as before.
	mut m := u64(0)
	for p.pos < p.s.len && p.s[p.pos] >= `0` && p.s[p.pos] <= `9` {
		m = m * 10 + u64(p.s[p.pos] - `0`)
		p.pos++
	}
	int_len := p.pos - int_start
	if int_len == 0 || (int_len > 1 && p.s[int_start] == `0`) {
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid number')
		return none
	}
	mut frac_len := 0
	if p.pos < p.s.len && p.s[p.pos] == `.` {
		is_float = true
		p.pos++
		frac_start := p.pos
		for p.pos < p.s.len && p.s[p.pos] >= `0` && p.s[p.pos] <= `9` {
			m = m * 10 + u64(p.s[p.pos] - `0`)
			p.pos++
		}
		frac_len = p.pos - frac_start
		if frac_len == 0 {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid number')
			return none
		}
	}
	mut e10 := 0
	mut exp_fast := true
	if p.pos < p.s.len && (p.s[p.pos] == `e` || p.s[p.pos] == `E`) {
		is_float = true
		p.pos++
		mut eneg := false
		if p.pos < p.s.len && (p.s[p.pos] == `+` || p.s[p.pos] == `-`) {
			eneg = p.s[p.pos] == `-`
			p.pos++
		}
		exp_start := p.pos
		for p.pos < p.s.len && p.s[p.pos] >= `0` && p.s[p.pos] <= `9` {
			if p.pos - exp_start < 4 {
				e10 = e10 * 10 + int(p.s[p.pos] - `0`)
			} else {
				exp_fast = false
			}
			p.pos++
		}
		if p.pos == exp_start {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid number')
			return none
		}
		if eneg {
			e10 = -e10
		}
	}
	if p.num_auto {
		neg := p.s[start] == `-`
		if !is_float {
			if int_len <= 18 {
				return jnode_int(if neg { -i64(m) } else { i64(m) })
			}
		} else if exp_fast && int_len + frac_len <= 19 && m <= json_fast_float_mant_max {
			// Clinger's fast path: the mantissa and 10^|e| are exact f64
			// values, so one IEEE multiply or divide is the correctly
			// rounded reading of the literal — the value strconv answers
			e := e10 - frac_len
			if e >= -22 && e <= 22 {
				mut v := f64(m)
				if e >= 0 {
					v *= json_pow10_exact[e]
				} else {
					v /= json_pow10_exact[-e]
				}
				return jnode_float(if neg { -v } else { v })
			}
		}
	}
	raw := p.s[start..p.pos]
	if raw == '' || raw == '-' {
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid number')
		return none
	}
	if p.number_mode == 'string' {
		return jnode_str(raw)
	}
	if p.number_mode == 'all-float' {
		return p.json_finite_float(raw)
	}
	if p.number_mode == 'all-decimal' {
		// I1 stream 11 (defect D): the documented EXACT mode is genuinely
		// exact — the JSON digits become a fixed-point decimal, no f64
		// round-trip (it was aliased to lossy all-float). This helper is a
		// same-module call now (CR-1): it lived in Ring 0 all along, SOLELY
		// to serve this reader, which is the seam already leaking upward.
		img := cx_decimal_image_from_json_number(raw) or {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid number')
			return none
		}
		return mk_scalar(.decimal_type, sv_of(img))
	}
	// auto
	if is_float {
		return p.json_finite_float(raw)
	}
	// integer: an int when it fits int64; beyond int64 a bigint, exactly as
	// cx source reads the same numeral (parser.v's over-i64 promotion, L20) —
	// json.md §4.1 (GAPS-1, cx-private#1813 §1). It refused CXER3105, which
	// left Python's everyday `18446744073709551615` unreadable by default.
	if iv := json_parse_i64(raw) {
		return jnode_int(iv)
	}
	img := normalize_bigint_token(raw) or {
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: invalid number')
		return none
	}
	return mk_scalar(.bigint_type, sv_of(img))
}

// json_fast_float_mant_max is 2^53: every integer up to it is an exact f64.
const json_fast_float_mant_max = u64(9007199254740992)

// json_pow10_exact holds 10^0 .. 10^22, the powers of ten an f64 holds exactly.
const json_pow10_exact = [1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12,
	1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22]!

// json_finite_float converts a JSON float literal and REFUSES a magnitude the
// f64 range cannot hold. json.md §4.4: "CX floats are finite-only" (the
// INTEGER side reads an over-int64 numeral exactly as a bigint since
// cx-private#1813 §1; a float has no exact wider kind, so it refuses
// CXER3105, with `number-mode all-decimal` / `string` as the opt-ins). The float side admitted `1e400` as `+inf.0` at RC=0 — an upstream
// serializer's overflow artifact becoming a value CX's own arithmetic says
// cannot exist (#1113, audit F9). Underflow to 0.0 is untouched: that is
// ordinary IEEE rounding, not a value outside the model.
fn (mut p JsonParser) json_finite_float(raw string) ?Node {
	v := cx_correct_f64(raw) // float_read.v: correctly rounded (cx-home/v#25)
	if math.is_inf(v, 0) || math.is_nan(v) {
		p.fail(json_err_range, 'E_JSON_NUMBER_OUT_OF_RANGE: ${raw} is outside the finite float range (json.md §4.4); read it with number-mode all-decimal or string')
		return none
	}
	return jnode_float(v)
}

fn (mut p JsonParser) parse_array() ?Node {
	p.pos++ // [
	p.depth++
	if p.depth > p.max_depth {
		p.fail(json_err_depth, 'E_JSON_DEPTH_EXCEEDED: max-depth ${p.max_depth}')
		return none
	}
	p.skip_ws()
	if p.pos < p.s.len && p.s[p.pos] == `]` {
		p.pos++
		p.depth--
		return jnode_arr([]Node{})
	}
	// the items gather on the parser's value stack and leave it as one
	// exactly-sized array (cx-private#1869: an array grew by doubling, and a
	// growing array is a fresh allocation each time)
	base := p.sc.vstack.len
	for {
		v := p.parse_value() or { return none }
		p.sc.vstack << v
		p.skip_ws()
		if p.pos >= p.s.len {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: unterminated array')
			return none
		}
		c := p.s[p.pos]
		if c == `,` {
			p.pos++
			p.skip_ws()
			if p.lenient && p.pos < p.s.len && p.s[p.pos] == `]` {
				p.pos++
				p.depth--
				return jnode_arr(p.take_items(base))
			}
			continue
		}
		if c == `]` {
			p.pos++
			p.depth--
			return jnode_arr(p.take_items(base))
		}
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: expected , or ] in array')
		return none
	}
	return none
}

// take_items moves the value stack above `base` into a fresh array.
fn (mut p JsonParser) take_items(base int) []Node {
	// one block copy off the stack's own memory (not a slice of the stack:
	// that makes V reallocate it on the next push), not a push per item
	// (cx-private#1869: the per-element push was ~5 % of a 1 KB parse)
	n := p.sc.vstack.len - base
	mut items := []Node{cap: n}
	if n > 0 {
		unsafe { items.push_many(&p.sc.vstack[base], n) }
	}
	p.sc.vstack.trim(base)
	return items
}

// take_entries moves the entry stack above `base` into a fresh array, in one
// block copy (take_items).
fn (mut p JsonParser) take_entries(base int) []MapEntry {
	n := p.sc.estack.len - base
	mut entries := []MapEntry{cap: n}
	if n > 0 {
		unsafe { entries.push_many(&p.sc.estack[base], n) }
	}
	p.sc.estack.trim(base)
	return entries
}

// object_node answers the object whose entries are on the entry stack from
// `base`: shape-shared (cx-private#1925) when its keys are canonical and
// plain, at least two, none spelling the lossless `named` encoding's `$`
// keys — else json_maybe_named over the plain entries, as before.
//
// The shapes are the SCRATCH's (parser_json_scratch.v), kept across the
// parses that reuse it like the key intern they are built on: a page parsed
// a hundred thousand times (json-codec) makes its two shapes once, and every
// object after that — the first of each parse too — is a pointer compare per
// key and one strided copy of its values. The first sighting of a key set in
// a parse is a candidate (the plain map it is); the second makes the shape.
// A document whose objects each have their own keys (a 1 KB request, a
// config) never pays for a shape it would use once. The hit path reads no
// key text: a shape's keys were proven plain when it was made.
fn (mut p JsonParser) object_node(base int) Node {
	n := p.sc.estack.len - base
	if p.keys_canon && n >= 2 {
		mut hit := p.sc.last_shape
		if isnil(hit) || !p.same_keys(hit.keys, base, n) {
			hit = unsafe { nil }
			for sh in p.sc.shapes {
				if p.same_keys(sh.keys, base, n) {
					hit = sh
					break
				}
			}
		}
		if isnil(hit) && !p.has_dollar_key(base) {
			for ci, c in p.sc.cands {
				if p.same_keys(c, base, n) {
					// the second object with these keys: the shape is made
					// now (the first stays the plain map it is). The keys are
					// canonical strings the duplicate check already proved
					// distinct, none a `$` key. A full set starts over: the
					// stale shapes of other documents go, this one stays.
					if p.sc.shapes.len >= json_shape_max {
						p.sc.shapes.clear()
					}
					sh := mk_map_shape_plain_unique(p.sc.estack[base..])
					p.sc.shapes << sh
					// swap-remove: no allocation (array.delete copies)
					last := p.sc.cands.len - 1
					if ci != last {
						p.sc.cands[ci] = p.sc.cands[last]
					}
					p.sc.cands.trim(last)
					hit = sh
					break
				}
			}
			if isnil(hit) {
				entries := p.take_entries(base)
				if p.sc.cands.len < json_shape_max {
					p.sc.cands << entries
				}
				return json_maybe_named(entries)
			}
		}
		if !isnil(hit) {
			p.sc.last_shape = hit
			mut vals := []Node{len: n}
			unsafe {
				mut pv := &Node(vals.data)
				pe := &MapEntry(p.sc.estack.data) + base
				for i in 0 .. n {
					pv[i] = pe[i].value
				}
			}
			p.sc.estack.trim(base)
			return mk_shaped_map(hit, vals)
		}
	}
	return json_maybe_named(p.take_entries(base))
}

// same_keys — the keys of `ks` are the entry stack's n keys from `base`,
// pointer for pointer (canonical strings, keys_canon)
@[inline]
fn (p &JsonParser) same_keys(ks []MapEntry, base int, n int) bool {
	if ks.len != n {
		return false
	}
	unsafe {
		pk := &MapEntry(ks.data)
		pe := &MapEntry(p.sc.estack.data) + base
		for i in 0 .. n {
			if pk[i].key_value.u.s.str != pe[i].key_value.u.s.str {
				return false
			}
		}
	}
	return true
}

// has_dollar_key — one of the entry stack's keys from `base` spells a `$`
// key (the lossless `named` encoding's): canonical keys are plain string
// payloads (parse_string_k)
@[inline]
fn (p &JsonParser) has_dollar_key(base int) bool {
	unsafe {
		pe := &MapEntry(p.sc.estack.data)
		for k := base; k < p.sc.estack.len; k++ {
			ks := pe[k].key_value.u.s
			if ks.len > 0 && ks.str[0] == `$` {
				return true
			}
		}
	}
	return false
}

fn (mut p JsonParser) parse_object() ?Node {
	p.pos++ // {
	p.depth++
	if p.depth > p.max_depth {
		p.fail(json_err_depth, 'E_JSON_DEPTH_EXCEEDED: max-depth ${p.max_depth}')
		return none
	}
	p.skip_ws()
	if p.pos < p.s.len && p.s[p.pos] == `}` {
		p.pos++
		p.depth--
		return jnode_map([]MapEntry{})
	}
	// the entries gather on the parser's entry stack (as parse_array's
	// items do). key -> index (from base) is a hash map only once an object
	// passes json_dup_scan_max keys — below that a linear scan of the keys
	// read so far is cheaper than one map per object (cx-private#1869).
	base := p.sc.estack.len
	// the index map is built only when the object passes json_dup_scan_max
	// keys: an empty V map literal already allocates its first eight slots
	// and metas (~250 bytes), and this parser used to pay that for EVERY
	// object — 2 KB of the 11 KB a 765-byte eight-object document allocated
	// (cx-private#1910)
	mut seen := &map[string]int(unsafe { nil })
	for {
		p.skip_ws()
		if p.pos >= p.s.len {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: unterminated object')
			return none
		}
		mut key := ''
		if p.s[p.pos] == `"` {
			key = p.parse_string_k(true, json_key_slot(p.depth, p.sc.estack.len - base)) or {
				return none
			}
		} else if p.lenient && json_is_ident_start(p.s[p.pos]) {
			ks := p.pos
			for p.pos < p.s.len && json_is_ident_char(p.s[p.pos]) {
				p.pos++
			}
			key = p.s[ks..p.pos]
			p.keys_canon = false
		} else {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: expected object key')
			return none
		}
		p.skip_ws()
		if p.pos >= p.s.len || p.s[p.pos] != `:` {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: expected : after key')
			return none
		}
		p.pos++ // :
		v := p.parse_value() or { return none }
		n := p.sc.estack.len - base
		mut idx := -1
		if n < json_dup_scan_max && p.keys_canon {
			for k := base; k < p.sc.estack.len; k++ {
				// a canonical key is a plain string payload (parse_string_k)
				if unsafe { p.sc.estack[k].key_value.u.s.str == key.str } {
					idx = k - base
					break
				}
			}
		} else if n < json_dup_scan_max {
			for k := base; k < p.sc.estack.len; k++ {
				if p.sc.estack[k].key_value.string_value() == key {
					idx = k - base
					break
				}
			}
		} else {
			if isnil(seen) {
				seen = &map[string]int{}
				for k := base; k < p.sc.estack.len; k++ {
					unsafe {
						seen[p.sc.estack[k].key_value.string_value()] = k - base
					}
				}
			}
			idx = unsafe { seen[key] or { -1 } }
		}
		if idx >= 0 {
			if p.lenient {
				// last-value-wins
				p.sc.estack[base + idx].value = v
			} else {
				p.fail(json_err_dup_key, 'E_JSON_DUPLICATE_KEY: ${key}')
				return none
			}
		} else {
			if !isnil(seen) {
				unsafe {
					seen[key] = n
				}
			}
			p.sc.estack << mk_entry(key, v)
		}
		p.skip_ws()
		if p.pos >= p.s.len {
			p.fail(json_err_malformed, 'E_JSON_MALFORMED: unterminated object')
			return none
		}
		c := p.s[p.pos]
		if c == `,` {
			p.pos++
			p.skip_ws()
			if p.lenient && p.pos < p.s.len && p.s[p.pos] == `}` {
				p.pos++
				p.depth--
				return p.object_node(base)
			}
			continue
		}
		if c == `}` {
			p.pos++
			p.depth--
			return p.object_node(base)
		}
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: expected , or } in object')
		return none
	}
	return none
}

// parse_top parses a single value and requires no trailing content.
fn (mut p JsonParser) parse_top() ?Node {
	v := p.parse_value() or { return none }
	p.skip_ws()
	if p.pos < p.s.len {
		p.fail(json_err_malformed, 'E_JSON_MALFORMED: trailing content')
		return none
	}
	return v
}

// ── Ring-0 entry points ──────────────────────────────────────────────

// json_parse_strict is the codec's parse core: the byte cap, the
// conversions.md §0.4 encoding boundary, then ONE complete JSON value with no
// trailing content. Returns the CXDM value node (markers not yet lowered —
// json_codec_parse does that for the registry lane; the module lane keeps the
// markers, which is its own value model).
pub fn json_parse_strict(src string, opts JsonParseOpts) !Node {
	if opts.max_bytes > 0 && src.len > opts.max_bytes {
		// No position: the cap is decided before a byte is read.
		return error('${json_err_bytes} E_JSON_BYTES_EXCEEDED: ${src.len} > ${opts.max_bytes}')
	}
	// #1117 (audit F18): conversions.md §0.4's ONE encoding policy, applied at
	// the same boundary every other text codec applies it — invalid UTF-8
	// refuses, a UTF-16/32 BOM refuses by name, a UTF-8 BOM is tolerated and
	// discarded (it used to be `E_JSON_MALFORMED: unexpected character`).
	// The code stays JSON's own: CXER3100 is JSON's malformed band. No
	// position: the boundary decides on the input's first bytes, not on a
	// grammar position.
	text := codec_text_boundary('JSON', src) or {
		return error('${json_err_malformed} E_JSON_MALFORMED: ${err.msg().all_after('— ')}')
	}
	return json_parse_strict_value(text, opts)
}

// json_parse_strict_value reads ONE complete JSON value from `src` (no
// trailing content) WITHOUT the byte cap or the §0.4 encoding boundary — the
// shape the stream verbs need, where the caller owns the framing.
pub fn json_parse_strict_value(src string, opts JsonParseOpts) !Node {
	mut p := new_json_parser(src, opts)
	defer {
		json_scratch_release(p.sc)
	}
	return p.parse_top() or { return error(p.refusal_text()) }
}

// json_parse_strict_values reads a whitespace-separated CONCATENATION of JSON
// values (json.md §3.1 `parse-many`).
pub fn json_parse_strict_values(src string, opts JsonParseOpts) ![]Node {
	mut p := new_json_parser(src, opts)
	defer {
		json_scratch_release(p.sc)
	}
	mut out := []Node{}
	for {
		p.skip_ws()
		if p.pos >= p.s.len {
			break
		}
		v := p.parse_value() or { return error(p.refusal_text()) }
		out << v
	}
	return out
}

// json_is_valid_strict answers whether `src` is one complete JSON value — the
// same question strict `parse` answers (json.md §3.4), so it crosses the same
// byte cap and §0.4 encoding boundary: a leading UTF-8 BOM is tolerated by
// both (it answered false here while `parse` read the value; cx-private#1868 §5).
pub fn json_is_valid_strict(src string, opts JsonParseOpts) bool {
	json_parse_strict(src, opts) or { return false }
	return true
}

// json_codec_parse is the registry's `json` parse half (codec.md §6).
//
// On success the value node's collection markers (__cx_map__/__cx_arr__/
// __cx_seq__) are rewritten to cx-native MapNode / ArrayNode / SequenceNode
// (flatten_node) so the cx-tree emitters render the lossless value model. A
// simple `$tag`-encoded element decodes back to its CX element
// (json_maybe_named, already applied inside the parser, per json.md §2). The
// conversions.md §0.2 `cx:type` sidecar (#444) is then consumed —
// unconditionally, like the XML importer's reserved cx:type attributes — and
// the named fields re-type to their CX scalars. Finally the #475
// lossless-structure walk reconstructs the full reserved protocol
// (conversions.md §4.1): extended `$tag` envelopes, `$doc` multi-root
// wrappers, the per-item `cx:T` carriers, `cx:seq` / `cx:raw` / `cx:entity`,
// the `cx:key-type` sidecar, and `cx:k:` key escapes.
pub fn json_codec_parse(src string) !ParseResult {
	node := json_parse_strict(src, JsonParseOpts{})!
	root := apply_lossless_structure(apply_cx_type_sidecar(flatten_node(node)))
	return ParseResult{
		is_multi: false
		single:   Document{
			elements: lossless_root_to_elements(root)
		}
	}
}

// ── free helpers ─────────────────────────────────────────────────────

fn json_is_ident_start(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_` || c == `$`
}

fn json_is_ident_char(c u8) bool {
	return json_is_ident_start(c) || (c >= `0` && c <= `9`) || c == `-`
}

fn json_hex_digit(c u8) ?int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a`) + 10
	}
	if c >= `A` && c <= `F` {
		return int(c - `A`) + 10
	}
	return none
}

// json_parse_i64 parses a base-10 integer literal that may be negative,
// returning none on overflow (so the auto number-mode reads a bigint).
fn json_parse_i64(raw string) ?i64 {
	mut neg := false
	mut i := 0
	if raw.len > 0 && raw[0] == `-` {
		neg = true
		i = 1
	}
	if i >= raw.len {
		return none
	}
	mut acc := u64(0)
	limit := if neg { u64(9223372036854775808) } else { u64(9223372036854775807) }
	for j in i .. raw.len {
		c := raw[j]
		if c < `0` || c > `9` {
			return none
		}
		d := u64(c - `0`)
		// overflow guard
		if acc > (limit - d) / 10 {
			return none
		}
		acc = acc * 10 + d
	}
	if neg {
		if acc == u64(9223372036854775808) {
			return i64(-9223372036854775807 - 1)
		}
		return -i64(acc)
	}
	return i64(acc)
}

fn json_f64_inf() f64 {
	return math.inf(1)
}

fn json_f64_neg_inf() f64 {
	return math.inf(-1)
}

fn json_f64_nan() f64 {
	return math.nan()
}

// utf32_to_str encodes a Unicode scalar value to a UTF-8 string.
pub fn utf32_to_str(cp u32) string {
	mut out := []u8{}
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
	return out.bytestr()
}
