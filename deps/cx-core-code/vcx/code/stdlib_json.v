@[has_globals]
module code

import cx
import strings
import math
import sync
import sync.stdatomic

// stdlib_json.v — native primitives backing the `cx-stdlib/json` module
// (spec/03-approved/stdlib/json.md). JSON (RFC 8259) parse → CXDM values and emit
// CXDM values → JSON. Not expressible as pure CX `[?def]` bodies, so the
// bundle bodies (stdlib_src_json) forward to the primitives dispatched here.
// See stdlib_dispatch.v for the registration line.
//
// ── what is here and what is NOT (RULED: CR-1/CR-2, #1126) ──────────
// The strict recursive-descent PARSER is Ring-0 now
// (vcx/cx/parser_json_strict.v): the codec registry is Ring-0 and
// profile-visible, so a parse core sitting above it subtracted `--from=json`
// from every artifact that does not link `code` — the shipped data profile's
// CLI and libcx-core both. Nothing in the reader ever needed Ring 1; its only
// upward dependency was error-value construction.
//
// This file keeps: the layer-2 module verbs, the argument/option readers, the
// module's own JsonEmitter (json.md §3's emit options), and — the ONE thing
// CR-2 puts here — the `!` → err-VALUE conversion at the ring boundary
// (json_err_value). mk_err fires the §9.6 raise-observe hook, which is
// evaluator territory, so Ring-0 never builds an err element and this
// boundary converts exactly once, in one direction.
//
// ── value model (spec §2) ───────────────────────────────────────────
//   JSON null/bool/int/float/string → ScalarNode of the matching kind.
//   JSON array  → Element{ name: '__cx_arr__', items }   (renders [a, b]).
//   JSON object → MapNode (renders {k: v}) — RULED: RP-3 (#1206), the same
//                 carrier a `{k: v}` literal and `[?to-map]` produce.
//   Parse NEVER synthesizes a CX element. emit on a CX element uses the
//   lossless `named` encoding {"$tag","$attrs","$children"} (§2).
//
// Errors are returned as `[err :code cx-err:CXERxxxx …]` VALUES (mk_err,
// eval.v); the renderer surfaces the code string matched by `out-err`.

// ── error codes (spec §5) — defined in Ring 0, aliased here ──────────
const json_err_malformed = cx.json_err_malformed // CXER3100 E_JSON_MALFORMED
const json_err_bytes = cx.json_err_bytes // CXER3102 E_JSON_BYTES_EXCEEDED
const json_err_unsupported = cx.json_err_unsupported // CXER3103 E_JSON_UNSUPPORTED_VALUE
const json_err_nan = cx.json_err_nan // CXER3104 E_JSON_NAN_DISALLOWED

// ── scalar builders — Ring-0 implementations, module-local spellings ─
// The ~80 call sites in stdlib_scim.v / stdlib_geo.v / stdlib_crypto.v build
// CXDM values with these names; the builders themselves moved with the parser
// that shares them.

fn jnode_str(s string) cx.Node {
	return cx.jnode_str(s)
}

fn json_int(i i64) cx.Node {
	return cx.jnode_int(i)
}

fn json_float(f f64) cx.Node {
	return cx.jnode_float(f)
}

fn json_bool(b bool) cx.Node {
	return cx.jnode_bool(b)
}

fn json_null() cx.Node {
	return cx.jnode_null()
}

fn json_bytes(s string) cx.Node {
	return cx.jnode_bytes(s)
}

fn json_seq(items []cx.Node) cx.Node {
	return cx.jnode_seq(items)
}

fn json_arr(items []cx.Node) cx.Node {
	return cx.jnode_arr(items)
}

fn json_map(entries []cx.MapEntry) cx.Node {
	return cx.jnode_map(entries)
}

// utf32_to_str encodes a Unicode scalar value to a UTF-8 string. Ring-0
// (it moved with the \uXXXX escape reader); aliased for stdlib_html.v's
// numeric character references and the UTF-16 decoders below.
fn utf32_to_str(cp u32) string {
	return cx.utf32_to_str(cp)
}

// ── argument readers ─────────────────────────────────────────────────

fn json_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('json', 'json-', 'string', n)
	return none
}

fn json_seq_items(n cx.Node) ?[]cx.Node {
	if n.is_array_node() {
		return n.array_items() // cx-examples#249
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == '__cx_seq__' || n_el.name == '__cx_arr__' || n_el.name == '' {
			return n_el.items
		}
	}
	return none
}

// json_parse_opt_keys / json_emit_opt_keys are the closed option key sets of
// parse-with-opts and emit-with-opts (json.md §3.1 / §3.2 tables; README
// §4.1, cx-private#1812, case json-054; RULED: GAPS-1).
const json_parse_opt_keys = ['lenient', 'number-mode', 'max-depth', 'max-bytes']
const json_emit_opt_keys = ['indent', 'sort-keys', 'ensure-ascii', 'trailing-newline', 'lossless',
	'nan-handling']

// json_opts collects an opts map value into a key->node map.
fn json_opts(n cx.Node) map[string]cx.Node {
	mut m := map[string]cx.Node{}
	for e in n.map_entries() {
		if e.decl_kind() == '' {
			m[e.key_str()] = e.value
		}
	}
	return m
}

fn json_opt_bool(m map[string]cx.Node, key string, def bool) bool {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return def
	}
	n := *np
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return def
}

fn json_opt_int(m map[string]cx.Node, key string, def int) int {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return def
	}
	n := *np
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return int(v.int_value())
		}
	}
	return def
}

fn json_opt_str(m map[string]cx.Node, key string, def string) string {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return def
	}
	n := *np
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return def
}

// ── emitter ──────────────────────────────────────────────────────────

struct JsonEmitter {
mut:
	sb           strings.Builder = strings.new_builder(1024)
	indent       int  // 0 = compact
	sort_keys    bool
	ensure_ascii bool
	nan_handling string // null|string|error
	err_code     string
	// idx is the key-order scratch of every object being emitted, a stack:
	// each unsorted object pushes its entries' indices above its parent's,
	// sorts its own segment and trims it back (pooled with sb across emits;
	// a JsonPair array per object was ~40 bytes an entry, cx-private#1910)
	idx []int
	// pieces[..full] are this emit's filled pieces, in order, before sb;
	// pieces[full..] are empty ones an earlier emit left (cx-core-code#466)
	pieces []strings.Builder
	full   int
}

// json_emit_piece_bytes: an emit moves to its next piece at the first item past
// this many bytes. One builder that doubled from 1 KB allocated 2 MB for a 1 MB
// document, half of it outgrown buffers; the pieces are never copied
// until the result, whose size is known by then (cx-core-code#466).
const json_emit_piece_bytes = 64 * 1024

// a piece's capacity: room for the item that crosses the line
const json_emit_piece_cap = json_emit_piece_bytes + 4 * 1024

// next_piece files the filled builder and takes an empty one.
@[noinline]
fn (mut e JsonEmitter) next_piece() {
	filled := e.sb
	if e.full < e.pieces.len {
		e.sb = e.pieces[e.full]
		e.pieces[e.full] = filled
	} else {
		e.pieces << filled
		e.sb = strings.new_builder(json_emit_piece_cap)
	}
	e.full++
}

// text copies the pieces into the result and leaves every piece empty.
fn (mut e JsonEmitter) text() string {
	if e.full == 0 {
		// Builder.str() copies the text out and clears the builder
		return e.sb.str()
	}
	mut n := e.sb.len
	for k in 0 .. e.full {
		n += e.pieces[k].len
	}
	unsafe {
		buf := malloc_noscan(n + 1)
		mut at := 0
		for k in 0 .. e.full {
			C.memcpy(buf + at, e.pieces[k].data, e.pieces[k].len)
			at += e.pieces[k].len
		}
		C.memcpy(buf + at, e.sb.data, e.sb.len)
		buf[n] = 0
		e.clear_pieces()
		return tos(buf, n)
	}
}

// clear_pieces empties the filled pieces; what they hold beyond the pool's bound
// is dropped.
fn (mut e JsonEmitter) clear_pieces() {
	mut kept := e.sb.cap
	for k in 0 .. e.pieces.len {
		kept += e.pieces[k].cap
		e.pieces[k].clear()
	}
	if kept > json_emit_buf_max_bytes {
		e.pieces = []strings.Builder{}
	}
	e.full = 0
}

fn (mut e JsonEmitter) write_indent(depth int) {
	if e.indent <= 0 {
		return
	}
	cx.sb_put(mut e.sb, `\n`)
	for _ in 0 .. depth * e.indent {
		cx.sb_put(mut e.sb, ` `)
	}
}

// emit_node writes the JSON for `n` at nesting `depth`. Sets err_code +
// returns false on a non-emittable value.
fn (mut e JsonEmitter) emit_node(n cx.Node, depth int) bool {
	match n.kind() {
		.scalar_node {
			return e.emit_scalar(n.scalar_node())
		}
		.text_node {
			n_txt := n.text_node()
			// A text child emits as a JSON string (json.md §2 — element
			// $children); reuses the scalar string path.
			return e.emit_scalar(cx.ScalarNode{
				value:     cx.sv_of(n_txt.value)
				data_type: cx.ScalarType.string_type
			})
		}
		.document_node {
			n_doc := n.document_node()
			// D7 transparent document carrier: single-element doc emits as
			// that element; multi-root as a JSON array of its elements.
			if n_doc.elements.len == 1 && n_doc.prolog.len == 0 {
				return e.emit_node(n_doc.elements[0], depth)
			}
			return e.emit_array(n_doc.elements, depth)
		}
		.map_node {
			if n.map_is_shaped() {
				return e.emit_shaped(n, depth)
			}
			return e.emit_object(n.map_node().entries(), depth)
		}
		.array_node {
			// cx-examples#249: the evaluator's array value (and a decoder's) is a
			// cx.ArrayNode; it emits as the marker Element did
			return e.emit_array(n.array_items(), depth)
		}
		.element {
			n_el := n.element()
			match n_el.name {
				// '' is the evaluator's anonymous sequence carrier (≡
				// __cx_seq__ throughout eval.v) — comprehension results
				// arrive as it (#1114).
				'__cx_arr__', '__cx_seq__', '' {
					return e.emit_array(n_el.items, depth)
				}
				else {
					return e.emit_named(*n.element(), depth)
				}
			}
		}
		else {
			e.err_code = json_err_unsupported
			return false
		}
	}
}

fn (mut e JsonEmitter) emit_scalar(n cx.ScalarNode) bool {
	dt := n.data_type
	if dt == cx.ScalarType.atom_type || dt == cx.ScalarType.bytes_type
		|| dt == cx.ScalarType.date_type || dt == cx.ScalarType.datetime_type
		|| dt == cx.ScalarType.time_type {
		e.err_code = json_err_unsupported
		return false
	}
	v := n.value
	// A bigint is a JSON integer: it writes back as the bare numeral (its
	// canonical image), so `parse` → `emit` round-trips the over-int64
	// integer `parse` now reads (json.md §2, §4.1; GAPS-1, cx-private#1813
	// §1). It was written as a JSON string ("18446744073709551615").
	if dt == cx.ScalarType.bigint_type {
		e.sb.write_string(v.string_value())
		return true
	}
	match v.kind() {
		.string_kind {
			e.write_json_string(v.string_value())
		}
		.int_kind {
			// written digit by digit into the builder: no string per integer
			e.sb.write_decimal(v.int_value())
		}
		.float_kind {
			if json_is_nonfinite(v.float_value()) {
				match e.nan_handling {
					'string' { e.write_json_string(v.float_value().str()) }
					'error' { e.err_code = json_err_nan return false }
					else { e.sb.write_string('null') }
				}
			} else {
				json_write_float(mut e.sb, v.float_value())
			}
		}
		.bool_kind {
			e.sb.write_string(v.bool_value().str())
		}
		.null_kind {
			e.sb.write_string('null')
		}
	}
	return true
}

fn (mut e JsonEmitter) emit_array(items []cx.Node, depth int) bool {
	if items.len == 0 {
		e.sb.write_string('[]')
		return true
	}
	cx.sb_put(mut e.sb, `[`)
	for i, it in items {
		if i > 0 {
			cx.sb_put(mut e.sb, `,`)
			if e.sb.len >= json_emit_piece_bytes {
				e.next_piece()
			}
		}
		e.write_indent(depth + 1)
		if !e.emit_node(it, depth + 1) {
			return false
		}
	}
	e.write_indent(depth)
	cx.sb_put(mut e.sb, `]`)
	return true
}

// emit_object emits a MapNode's entries (RP-3: the map carrier). Entries
// already in key order — a map read from canonical JSON, or any map when keys
// are not sorted — are written straight from the carrier; only an unsorted map
// under sort-keys builds the pair list to sort (cx-private#1910: every object
// was copied into a fresh pair list per emit, 40 bytes an entry — 1.7 KB of
// the 7.7 KB the echo server's emit of a 765-byte body left for the collector).
fn (mut e JsonEmitter) emit_object(entries []cx.MapEntry, depth int) bool {
	if !e.sort_keys || json_entries_sorted(entries) {
		return e.emit_entries(entries, depth)
	}
	// key order through an index segment on the emitter's stack: a nested
	// object pushes above it (a reallocation leaves this segment's view
	// intact — it keeps the old storage alive), and it is trimmed back after
	base := e.idx.len
	for i in 0 .. entries.len {
		e.idx << i
	}
	mut seg := unsafe { e.idx[base..] }
	json_sort_entry_index(mut seg, entries)
	cx.sb_put(mut e.sb, `{`)
	for n, i in seg {
		ent := entries[i]
		if n > 0 {
			cx.sb_put(mut e.sb, `,`)
			if e.sb.len >= json_emit_piece_bytes {
				e.next_piece()
			}
		}
		e.write_indent(depth + 1)
		e.write_json_string(ent.key_str())
		if e.indent > 0 { e.sb.write_string(': ') } else { cx.sb_put(mut e.sb, `:`) }
		val := if ent.decl_kind() == '' { ent.value } else { json_null() }
		if !e.emit_node(val, depth + 1) {
			e.idx.trim(base)
			return false
		}
	}
	e.write_indent(depth)
	cx.sb_put(mut e.sb, `}`)
	e.idx.trim(base)
	return true
}

// emit_shaped writes a shape-shared map (cx-private#1925) in place: the
// shape's keys beside the map's values, no entry view built. A shape's keys
// are plain (never declaration-only), so every value writes as itself; a
// sort that would reorder them takes the entry view instead.
fn (mut e JsonEmitter) emit_shaped(n cx.Node, depth int) bool {
	keys := n.map_shape_or_nil().keys
	vals := n.map_shaped_vals()
	if e.sort_keys && !json_entries_sorted(keys) {
		return e.emit_object(n.map_node().entries(), depth)
	}
	if vals.len == 0 {
		e.sb.write_string('{}')
		return true
	}
	cx.sb_put(mut e.sb, `{`)
	for i, v in vals {
		if i > 0 {
			cx.sb_put(mut e.sb, `,`)
			if e.sb.len >= json_emit_piece_bytes {
				e.next_piece()
			}
		}
		e.write_indent(depth + 1)
		e.write_json_string(keys[i].key_str())
		if e.indent > 0 { e.sb.write_string(': ') } else { cx.sb_put(mut e.sb, `:`) }
		if !e.emit_node(v, depth + 1) {
			return false
		}
	}
	e.write_indent(depth)
	cx.sb_put(mut e.sb, `}`)
	return true
}

// json_sort_entry_index orders `seg` (indices into `entries`) by key image —
// Shell sort with Ciura's gaps, in place: no allocation, O(n^1.3)-ish on the
// object sizes JSON carries; a map's keys are distinct, so stability is moot.
fn json_sort_entry_index(mut seg []int, entries []cx.MapEntry) {
	gaps := [701, 301, 132, 57, 23, 10, 4, 1]!
	for g in gaps {
		if g >= seg.len {
			continue
		}
		for i in g .. seg.len {
			t := seg[i]
			tk := entries[t].key_str()
			mut j := i
			for j >= g && entries[seg[j - g]].key_str() > tk {
				seg[j] = seg[j - g]
				j -= g
			}
			seg[j] = t
		}
	}
}

// json_entries_sorted: the carrier's own entries, in key order already?
fn json_entries_sorted(entries []cx.MapEntry) bool {
	for i := 1; i < entries.len; i++ {
		if entries[i].key_str() < entries[i - 1].key_str() {
			return false
		}
	}
	return true
}

// emit_entries writes a MapNode's entries in their own order (emit_object
// decided no sort is needed); a declaration-only entry (decl_kind set, MSS-4)
// writes null, as emit_object's pair list does.
fn (mut e JsonEmitter) emit_entries(entries []cx.MapEntry, depth int) bool {
	if entries.len == 0 {
		e.sb.write_string('{}')
		return true
	}
	cx.sb_put(mut e.sb, `{`)
	for i, ent in entries {
		if i > 0 {
			cx.sb_put(mut e.sb, `,`)
			if e.sb.len >= json_emit_piece_bytes {
				e.next_piece()
			}
		}
		e.write_indent(depth + 1)
		e.write_json_string(ent.key_str())
		if e.indent > 0 { e.sb.write_string(': ') } else { cx.sb_put(mut e.sb, `:`) }
		val := if ent.decl_kind() == '' { ent.value } else { json_null() }
		if !e.emit_node(val, depth + 1) {
			return false
		}
	}
	e.write_indent(depth)
	cx.sb_put(mut e.sb, `}`)
	return true
}

// json_pairs_sorted: a map read from canonical JSON is in key order already,
// and a linear check is cheaper than a sort (cx-private#1869).
fn json_pairs_sorted(pairs []JsonPair) bool {
	for i := 1; i < pairs.len; i++ {
		if pairs[i].key < pairs[i - 1].key {
			return false
		}
	}
	return true
}

struct JsonPair {
	key   string
	value cx.Node
}

// emit_pairs sorts the caller's fresh list in place (cx-private#1869: every
// object was cloned before it was written).
fn (mut e JsonEmitter) emit_pairs(mut pairs []JsonPair, depth int) bool {
	if e.sort_keys && !json_pairs_sorted(pairs) {
		pairs.sort(a.key < b.key)
	}
	if pairs.len == 0 {
		e.sb.write_string('{}')
		return true
	}
	cx.sb_put(mut e.sb, `{`)
	for i, pr in pairs {
		if i > 0 {
			cx.sb_put(mut e.sb, `,`)
			if e.sb.len >= json_emit_piece_bytes {
				e.next_piece()
			}
		}
		e.write_indent(depth + 1)
		e.write_json_string(pr.key)
		if e.indent > 0 { e.sb.write_string(': ') } else { cx.sb_put(mut e.sb, `:`) }
		if !e.emit_node(pr.value, depth + 1) {
			return false
		}
	}
	e.write_indent(depth)
	cx.sb_put(mut e.sb, `}`)
	return true
}

// emit_named emits a CX element via the lossless `named` encoding (§2):
// {"$tag": name, "$attrs": {...}, "$children": [...]}.
fn (mut e JsonEmitter) emit_named(el cx.Element, depth int) bool {
	mut attr_entries := []cx.MapEntry{}
	for a in el.attrs {
		attr_entries << cx.mk_entry(a.name, cx.mk_scalar_node(scalar_value_to_node(a.value)))
	}
	mut pairs := [
		JsonPair{ key: '\$tag', value: jnode_str(el.name) },
		JsonPair{ key: '\$attrs', value: json_map(attr_entries) },
		JsonPair{ key: '\$children', value: json_arr(el.items.clone()) },
	]
	return e.emit_pairs(mut pairs, depth)
}

fn (mut e JsonEmitter) write_json_string(s string) {
	cx.sb_put(mut e.sb, `"`)
	// cx-private#1869 (json-codec rows): a run of bytes that need no escape
	// is written in one copy; it walked the runes and wrote each ASCII
	// character as a fresh one-character string.
	mut run := 0
	mut i := 0
	for i < s.len {
		b := s[i]
		if b >= 0x20 && b != `"` && b != `\\` && (b < 0x80 || !e.ensure_ascii) {
			i++
			continue
		}
		if i > run {
			unsafe { e.sb.write_ptr(s.str + run, i - run) }
		}
		if b >= 0x80 {
			// ensure_ascii: one code point as \uXXXX (a surrogate pair
			// above the BMP)
			r, n := json_decode_rune_at(s, i)
			c := u32(r)
			if c > 0xFFFF {
				cp := c - 0x10000
				hi := 0xD800 + (cp >> 10)
				lo := 0xDC00 + (cp & 0x3FF)
				e.sb.write_string('\\u' + json_hex4(hi))
				e.sb.write_string('\\u' + json_hex4(lo))
			} else {
				e.sb.write_string('\\u' + json_hex4(c))
			}
			i += n
			run = i
			continue
		}
		match b {
			0x22 { e.sb.write_string('\\"') }
			0x5c { e.sb.write_string('\\\\') }
			0x08 { e.sb.write_string('\\b') }
			0x0c { e.sb.write_string('\\f') }
			0x0a { e.sb.write_string('\\n') }
			0x0d { e.sb.write_string('\\r') }
			0x09 { e.sb.write_string('\\t') }
			else { e.sb.write_string('\\u' + json_hex4(u32(b))) }
		}
		i++
		run = i
	}
	if i > run {
		unsafe { e.sb.write_ptr(s.str + run, i - run) }
	}
	cx.sb_put(mut e.sb, `"`)
}

// json_decode_rune_at decodes the UTF-8 sequence at s[i] (the string is
// valid UTF-8 — every cx string is) and answers the rune and its length.
fn json_decode_rune_at(s string, i int) (rune, int) {
	b := s[i]
	if b < 0x80 {
		return rune(b), 1
	}
	n := if b >= 0xF0 {
		4
	} else if b >= 0xE0 {
		3
	} else if b >= 0xC0 {
		2
	} else {
		1
	}
	if i + n > s.len {
		return rune(b), 1
	}
	// decoded in place when the continuation bytes are well formed (cx-core-code
	// #225: s[i..i + n].runes() copied and decoded into an array per code point);
	// anything else answers as the decoding read did
	if n > 1 && b >= 0xc2 && b <= 0xf4 {
		// well formed only (RFC 3629 section 4): no overlong form, no surrogate, nothing
		// past U+10FFFF — the second byte's range narrows after E0, ED, F0, F4
		c1 := s[i + 1]
		lo := if b == 0xe0 { u8(0xa0) } else if b == 0xf0 { u8(0x90) } else { u8(0x80) }
		hi := if b == 0xed { u8(0x9f) } else if b == 0xf4 { u8(0x8f) } else { u8(0xbf) }
		mut r := u32(b) & (u32(0x7f) >> n)
		mut ok := c1 >= lo && c1 <= hi
		for k in 1 .. n {
			c := s[i + k]
			if !ok || (c & 0xc0) != 0x80 {
				ok = false
				break
			}
			r = (r << 6) | (u32(c) & 0x3f)
		}
		if ok {
			return rune(r), n
		}
	}
	return s[i..i + n].runes()[0], n
}

// ── the ring boundary (RULED: CR-2 — one conversion, one direction) ──

// json_parse_policy translates the module's option MAP (json.md §3.1) into the
// Ring-0 parse policy. The four keys and their defaults are the ones the verb
// has always read; the struct's zero value is the same default set, so
// `JsonParseOpts{}` is `[$json:parse]`.
fn json_parse_policy(opts map[string]cx.Node) cx.JsonParseOpts {
	if opts.len == 0 {
		// [$json:parse] / [$json:read]: the defaults, without four probes of
		// an empty map per call (cx-private#1869: ~1 % of a 1 KB parse)
		return cx.JsonParseOpts{}
	}
	return cx.JsonParseOpts{
		lenient:     json_opt_bool(opts, 'lenient', false)
		number_mode: json_opt_str(opts, 'number-mode', 'auto')
		max_depth:   json_opt_int(opts, 'max-depth', 100)
		max_bytes:   json_opt_int(opts, 'max-bytes', 0)
	}
}

// json_err_value is the ONE `!` → err-VALUE conversion at the ring boundary.
// The Ring-0 reader raises the TF-9 contract shape
// (`cx-err:CXER31xx E_JSON_CLASS: line:col: message`), so the first
// whitespace-delimited token is the code and the remainder is the message —
// which is exactly the split mk_err takes. mk_err lives here, not in Ring 0,
// because it fires the §9.6 raise-stage observe hook (evaluator territory): an
// err value born below the evaluator would bypass observation.
fn json_err_value(msg string) cx.Node {
	idx := msg.index(' ') or { return mk_err(json_err_malformed, msg) }
	ecode := msg[..idx]
	if !ecode.starts_with('cx-err:') {
		return mk_err(json_err_malformed, msg)
	}
	return mk_err(ecode, msg[idx + 1..])
}

// json_no_parse_opts is the empty option map [$json:parse] / [$json:read]
// hand json_do_parse — one shared, never written: a map literal per call was
// ~460 bytes (cx-private#1910)
const json_no_parse_opts = map[string]cx.Node{}

pub fn json_do_parse(s string, opts map[string]cx.Node) cx.Node {
	return cx.json_parse_strict(s, json_parse_policy(opts)) or { return json_err_value(err.msg()) }
}

fn json_emit_with(value cx.Node, indent int, sort_keys bool, ensure_ascii bool, nan_handling string) cx.Node {
	sc := json_emit_buf_acquire()
	mut e := JsonEmitter{
		sb:           sc.sb
		idx:          sc.idx
		pieces:       sc.pieces
		indent:       indent
		sort_keys:    sort_keys
		ensure_ascii: ensure_ascii
		nan_handling: nan_handling
	}
	if !e.emit_node(value, 0) {
		e.clear_pieces()
		json_emit_buf_release(mut e.sb, mut e.idx, e.pieces)
		return mk_err(e.err_code, json_emit_err_msg(e.err_code))
	}
	// the text is copied out and the pieces cleared: they go back to the pool
	// with their capacity
	out := e.text()
	json_emit_buf_release(mut e.sb, mut e.idx, e.pieces)
	return jnode_str(out)
}

// ── the emit buffer pool ─────────────────────────────────────────────
//
// An emit grew its builder from 1 KB by doubling: for a 1 MB document that is
// ~4 MB of 1 KB..2 MB spans per emit left for the collector, beside the 1 MB
// result — and large spans allocated between two cycles fragment the
// collector's span pool into a fresh arena (cx-private#1869 json-codec peak
// row; #1910: the echo server's emit of a 765-byte body cost 7.7 KB). The
// buffers are pooled across emits: an emit takes the most recently returned
// builder (its capacity grown by the documents before it) and gives it back
// cleared; one past json_emit_buf_max_bytes is dropped instead. A REGULAR
// global behind a mutex, heap-initialised in the module's init()
// (stdlib_codec.v) — the cx regex_re2_cache.v shape; a @[thread_local]
// holder is not a collector root.
//
// STRIPED (cx-private#1923): one pool behind one mutex was the hottest lock of
// a parallel emit — json-codec 1 KB on [?map … [par 16]] read 7,500 of its
// samples waiting in this acquire/release (sys time 0.1 s at k=1, 5.1 s at
// k=16; CPU per unit 11 -> 42 us from k=8, priv's rows). The pool is
// json_emit_buf_stripes pools, each behind its own mutex; a thread takes the
// stripe it was handed on its first emit, round-robin from one counter (an
// int in a @[thread_local] holds no pointer, so the collector-root rule above
// does not reach it), so up to json_emit_buf_stripes live threads never share
// a lock and a buffer is reused by the thread that returned it. The bound is
// unchanged: json_emit_buf_pool_cap buffers in all.

const json_emit_buf_pool_cap = 64
const json_emit_buf_max_bytes = 4 * 1024 * 1024
const json_emit_buf_stripes = 32
const json_emit_buf_stripe_cap = json_emit_buf_pool_cap / json_emit_buf_stripes

// One stripe: its mutex (a value, initialised in place by init()) and its pool.
// The table is a fixed global (cx-private#2068): start-up allocates no heap block
// for it — 32 mutexes and 32 pool arrays were 7,696 bytes of every process's
// start-up. The data-segment scan keeps a pooled buffer alive through it.
struct JsonEmitStripe {
mut:
	mu   sync.Mutex
	n    int
	pool [json_emit_buf_stripe_cap]JsonEmitScratch
}

__global (
	json_emit_buf_tab      [json_emit_buf_stripes]JsonEmitStripe // one per stripe, each under its own mutex
	json_emit_buf_next_tid u64 // the round-robin counter json_emit_buf_stripe hands out
)

@[thread_local]
__global (
	json_emit_buf_my_stripe int // this thread's stripe + 1 (0 = not handed one yet)
)

// json_emit_buf_init makes each stripe's mutex usable in place (called from the
// module's init(), before any thread exists; a zeroed pthread mutex is not usable
// on Darwin). It allocates nothing.
fn json_emit_buf_init() {
	for k in 0 .. json_emit_buf_stripes {
		json_emit_buf_tab[k].mu.init()
	}
}

// json_emit_buf_stripe answers the calling thread's stripe, handing it the
// next one round-robin on its first emit.
@[inline]
fn json_emit_buf_stripe() int {
	if json_emit_buf_my_stripe == 0 {
		n := stdatomic.add_u64(&json_emit_buf_next_tid, 1)
		json_emit_buf_my_stripe = int(n % u64(json_emit_buf_stripes)) + 1
	}
	return json_emit_buf_my_stripe - 1
}

// JsonEmitScratch is one pooled emit's reusable state: the output builder, the
// empty pieces after it (JsonEmitter.pieces) and the key-order index stack
// (JsonEmitter.idx). The index stack holds ints
// only, so a stale tail keeps nothing alive.
struct JsonEmitScratch {
mut:
	sb     strings.Builder
	idx    []int
	pieces []strings.Builder
}

const json_emit_idx_max = 1 << 16

fn json_emit_buf_acquire() JsonEmitScratch {
	k := json_emit_buf_stripe()
	mut st := unsafe { &json_emit_buf_tab[k] }
	st.mu.lock()
	if st.n > 0 {
		st.n--
		sc := st.pool[st.n]
		st.pool[st.n] = JsonEmitScratch{}
		st.mu.unlock()
		return sc
	}
	st.mu.unlock()
	return JsonEmitScratch{
		sb:  strings.new_builder(1024)
		idx: []int{cap: 64}
	}
}

fn json_emit_buf_release(mut b strings.Builder, mut idx []int, pieces []strings.Builder) {
	if b.cap > json_emit_buf_max_bytes {
		return
	}
	b.clear()
	idx.trim(0)
	if idx.cap > json_emit_idx_max {
		idx = []int{cap: 64}
	}
	k := json_emit_buf_stripe()
	mut st := unsafe { &json_emit_buf_tab[k] }
	st.mu.lock()
	if st.n < json_emit_buf_stripe_cap {
		st.pool[st.n] = JsonEmitScratch{
			sb:     b
			idx:    idx
			pieces: pieces
		}
		st.n++
	}
	st.mu.unlock()
}

fn json_emit_err_msg(ecode string) string {
	return match ecode {
		json_err_unsupported { 'E_JSON_UNSUPPORTED_VALUE: value kind has no JSON mapping' }
		json_err_nan { 'E_JSON_NAN_DISALLOWED: non-finite float with nan-handling=error' }
		else { 'E_JSON: emit failed' }
	}
}

// ── primitive dispatch ───────────────────────────────────────────────

// json_emit_value renders a CX value as JSON. By default (lossy, idiomatic) an
// element/document tree emits SEMANTICALLY (the shared codec.md §6 mapping,
// conversions.md §2.2 — `[a 1]` → `{"a":1}`); under `lossless` it emits via the
// `named` $tag encoding (round-trips an element tree exactly). A CXDM value
// (a scalar, a map, or an `__cx_arr__`/`__cx_seq__` marker) emits directly.
fn json_emit_value(value cx.Node, indent int, sort_keys bool, ensure_ascii bool, nan string, lossless bool) cx.Node {
	if !lossless {
		if value.is_document_node() {
			return jnode_str(cx.emit_semantic_json_opts(cx.node_to_doc(value), indent, sort_keys))
		}
		if value.is_element() {
			value_el := value.element()
			// '' = the anonymous sequence carrier (comprehension results,
			// #1114) — a CXDM value, not a named element to emit semantically.
			if value_el.name !in ['__cx_arr__', '__cx_seq__', ''] {
				return jnode_str(cx.emit_semantic_json_opts(cx.Document{ elements: [value] },
					indent, sort_keys))
			}
		}
	}
	return json_emit_with(value, indent, sort_keys, ensure_ascii, nan)
}

// json_serializing_primitives are the json verbs that project `args[0]` to
// JSON text or bytes — the #1147 guard's roster for this module. Keep in step
// with the emit arms below.
const json_serializing_primitives = ['json-emit', 'json-emit-pretty', 'json-emit-with-opts',
	'json-emit-bytes', 'json-emit-stream']

fn json_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// #1147: the json module is the one codec with a DEDICATED emit
	// implementation rather than a registry entry (the S3 residual named in
	// stdlib_codec.v's header), so the registry guard in cx.codec_emit_node
	// does not cover it. Every `json-emit*` verb serializes args[0] — emit,
	// emit-pretty, emit-with-opts, emit-bytes, and emit-stream (whose args[0]
	// is a sequence of values the same scan walks) — so one check at the
	// module's own dispatch head covers the lane. Measured before this:
	// `[$json:emit [?fn …]]` answered `'{"__cx_closure__":null}'` and
	// `[$json:emit {op: [+ _ _]}]` wrote the marker into a `$tag` envelope.
	// The name set is explicit, not a prefix test: returning a value from this
	// function means "this dispatcher OWNS this name" (stdlib_dispatch.v), so
	// a prefix match would let an unowned `json-emit…` spelling be answered
	// with a refusal instead of falling through the chain.
	if name in json_serializing_primitives && args.len >= 1 {
		if r := refuse_fn_value_at_emit(args[0]) {
			return r
		}
		if e := propagate_err_at_emit(args[0]) {
			return e
		}
		// RULED: CKEY-1 — JSON object keys are text: a map holding a
		// compound key refuses by name (the key's path and image), never
		// writes the key's image as a string key.
		if r := refuse_compound_key_at_emit('json', args[0]) {
			return r
		}
	}
	match name {
		'json-parse' {
			s := json_arg_str(args[0]) or { return none }
			return json_do_parse(s, json_no_parse_opts)
		}
		'json-parse-with-opts' {
			s := json_arg_str(args[0]) or { return none }
			// only a `{…}` map is read (json_opts), so only a `{…}` map is checked
			// the scalar refusal too (REFUTE-1): no is_map_node() guard.
			if e := opts_refuse_unknown_map_only('[\$json:parse-with-opts]', 'cx-err:CXER0100',
				args[1], json_parse_opt_keys)
			{
				return e
			}
			opts := json_opts(args[1])
			return json_do_parse(s, opts)
		}
		'json-parse-bytes' {
			raw := json_arg_str(args[0]) or { return none }
			return json_do_parse(json_strip_bom(raw), json_no_parse_opts)
		}
		'json-emit' {
			// canonical: compact, keys sorted
			return json_emit_value(args[0], 0, true, false, 'null', false)
		}
		'json-emit-pretty' {
			// two-space indent, insertion order preserved
			return json_emit_value(args[0], 2, false, false, 'null', false)
		}
		'json-emit-with-opts' {
			// the scalar refusal too (REFUTE-1): no is_map_node() guard.
			if e := opts_refuse_unknown_map_only('[\$json:emit-with-opts]', 'cx-err:CXER0100',
				args[1], json_emit_opt_keys)
			{
				return e
			}
			opts := json_opts(args[1])
			indent := json_opt_int(opts, 'indent', 0)
			sort_keys := json_opt_bool(opts, 'sort-keys', false)
			ensure_ascii := json_opt_bool(opts, 'ensure-ascii', false)
			trailing_nl := json_opt_bool(opts, 'trailing-newline', false)
			nan_handling := json_opt_str(opts, 'nan-handling', 'null')
			lossless := json_opt_bool(opts, 'lossless', false)
			res := json_emit_value(args[0], indent, sort_keys, ensure_ascii, nan_handling,
				lossless)
			if res.is_scalar_node() {
				if trailing_nl {
					if sv := json_arg_str(res) {
						return jnode_str(sv + '\n')
					}
				}
			}
			return res
		}
		'json-emit-bytes' {
			res := json_emit_value(args[0], 0, true, false, 'null', false)
			if s := json_arg_str(res) {
				return json_bytes(s)
			}
			return res // err passthrough
		}
		'json-parse-stream' {
			items := json_seq_items(args[0]) or { return none }
			mut out := []cx.Node{}
			for it in items {
				s := json_arg_str(it) or {
					return mk_err(json_err_malformed, 'E_JSON_MALFORMED: stream element not a string')
				}
				// The per-element read: the caller owns the framing, so no
				// byte cap and no §0.4 boundary here — exactly as before.
				v := cx.json_parse_strict_value(s, cx.JsonParseOpts{}) or {
					return json_err_value(err.msg())
				}
				out << v
			}
			return json_seq(out)
		}
		'json-parse-many' {
			s := json_arg_str(args[0]) or { return none }
			out := cx.json_parse_strict_values(s, cx.JsonParseOpts{}) or {
				return json_err_value(err.msg())
			}
			return json_seq(out)
		}
		'json-emit-stream' {
			items := json_seq_items(args[0]) or { return none }
			mut out := []cx.Node{}
			for it in items {
				res := json_emit_with(it, 0, true, false, 'null')
				if s := json_arg_str(res) {
					out << jnode_str(s + '\n')
				} else {
					return res
				}
			}
			return json_seq(out)
		}
		'json-is-valid' {
			s := json_arg_str(args[0]) or { return none }
			return json_bool(cx.json_is_valid_strict(s, cx.JsonParseOpts{}))
		}
		else {
			return none
		}
	}
}

// ── free helpers ─────────────────────────────────────────────────────

fn json_strip_bom(s string) string {
	if s.len >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		return s[3..]
	}
	// UTF-16 BOM auto-detect → decode to UTF-8
	if s.len >= 2 && s[0] == 0xFF && s[1] == 0xFE {
		return utf16le_to_utf8(s[2..])
	}
	if s.len >= 2 && s[0] == 0xFE && s[1] == 0xFF {
		return utf16be_to_utf8(s[2..])
	}
	return s
}

fn utf16le_to_utf8(s string) string {
	mut sb := strings.new_builder(s.len)
	mut i := 0
	for i + 1 < s.len {
		cp := u32(s[i]) | (u32(s[i + 1]) << 8)
		sb.write_string(utf32_to_str(cp))
		i += 2
	}
	return sb.str()
}

fn utf16be_to_utf8(s string) string {
	mut sb := strings.new_builder(s.len)
	mut i := 0
	for i + 1 < s.len {
		cp := (u32(s[i]) << 8) | u32(s[i + 1])
		sb.write_string(utf32_to_str(cp))
		i += 2
	}
	return sb.str()
}

fn json_hex4(c u32) string {
	digits := '0123456789abcdef'
	mut out := []u8{len: 4}
	out[0] = digits[(c >> 12) & 0xF]
	out[1] = digits[(c >> 8) & 0xF]
	out[2] = digits[(c >> 4) & 0xF]
	out[3] = digits[c & 0xF]
	return out.bytestr()
}

// json_pow10: 10^k for k in 0 ..= 22, each exact in an f64.
const json_pow10 = [1.0e0, 1.0e1, 1.0e2, 1.0e3, 1.0e4, 1.0e5, 1.0e6, 1.0e7, 1.0e8, 1.0e9, 1.0e10, 1.0e11,
	1.0e12, 1.0e13, 1.0e14, 1.0e15, 1.0e16, 1.0e17, 1.0e18, 1.0e19, 1.0e20, 1.0e21, 1.0e22]!

const json_pow10_u = [u64(1), 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, 1000000000,
	10000000000, 100000000000, 1000000000000, 10000000000000, 100000000000000, 1000000000000000,
	10000000000000000, 100000000000000000, 1000000000000000000]!

// json_write_float writes a finite f64 as f64.str() renders it — the image emit has always
// written (json.md §4.3: it reads back as the same float) — digit by digit into the builder,
// where f64.str() made three strings a float (cx-core-data#77, cx-private#1925: the json-codec
// 1 MB row's 4,700 floats left ~0.4 MB a serialization for the collector).
//
// For 1e-4 <= |f| < 1e6 f64.str() is the shortest digits that read back as f, in decimal
// notation, `.0` on an integral value. Those digits are found here as the least k for which
// d = round(|f| * 10^k) reads back, d / 10^k == |f| (both exact below 2^53 and 10^22, and an
// IEEE division rounds as a correctly rounded read does). While d < 10^15 a float's read-back
// interval (one ulp, under 0.23 * 10^-k) holds at most one multiple of 10^-k, and the product's
// error (under 0.07) cannot move the rounding off it, so the k found is the shortest image's and
// d its digits. Anything else — zeros, the scientific range, 16 or more significant digits —
// is written by f64.str(), as before.
fn json_write_float(mut sb strings.Builder, f f64) {
	a := if f < 0 { -f } else { f }
	if a >= 0.0001 && a < 1.0e6 {
		for k in 0 .. 19 {
			x := a * json_pow10[k]
			if x >= 1.0e15 {
				break
			}
			d := u64(x + 0.5)
			if f64(d) / json_pow10[k] != a {
				continue
			}
			if f < 0 {
				cx.sb_put(mut sb, `-`)
			}
			p := json_pow10_u[k]
			sb.write_decimal(i64(d / p))
			cx.sb_put(mut sb, `.`)
			if k == 0 {
				cx.sb_put(mut sb, `0`)
				return
			}
			mut frac := d % p
			mut buf := [19]u8{}
			for i := k - 1; i >= 0; i-- {
				buf[i] = u8(`0` + frac % 10)
				frac /= 10
			}
			unsafe { sb.write_ptr(&buf[0], k) }
			return
		}
	}
	sb.write_string(f.str())
}

fn json_is_nonfinite(f f64) bool {
	return math.is_nan(f) || math.is_inf(f, 0)
}

// scalar_value_to_node lifts an attribute ScalarValue into a ScalarNode.
fn scalar_value_to_node(v cx.ScalarValue) cx.ScalarNode {
	match v.kind() {
		.string_kind { return cx.ScalarNode{ value: cx.sv_of(v), data_type: cx.ScalarType.string_type } }
		.int_kind { return cx.ScalarNode{ value: cx.sv_of(v), data_type: cx.ScalarType.int_type } }
		.float_kind { return cx.ScalarNode{ value: cx.sv_of(v), data_type: cx.ScalarType.float_type } }
		.bool_kind { return cx.ScalarNode{ value: cx.sv_of(v), data_type: cx.ScalarType.bool_type } }
		.null_kind { return cx.ScalarNode{ value: cx.sv_of(cx.NullValue{}), data_type: cx.ScalarType.null_type } }
	}
}
