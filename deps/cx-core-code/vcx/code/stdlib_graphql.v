module code

import cx
import strings

// stdlib_graphql.v — the V backing for `cx-stdlib/graphql`, the Ring 1 PURE
// GraphQL CLIENT codec (spec/03-approved/stdlib/graphql.md; issue #1429,
// RULED: GQL-1, 1430-c, 1430-d, 1430-g).
//
// Twelve primitives, twelve pure: `parse` / `emit` (the document as an element
// tree and its canonical one-line form), `schema` (SDL text or a parsed
// introspection result into ONE representation), `request` (the wire envelope
// for exactly one operation, every value carried as a declared variable),
// `response` / `outcome` / `errors` / `error-code` (the envelope a failure
// arrives inside a 200 in, and the code this module READS and never
// classifies), `cost` / `bound` (the document measured after fragment
// expansion, before the call), `validate` (total — [ok] or [invalid …] as an
// inspectable value) and `connection` (the Relay page projected for the
// connector kit's walk).
//
// Nothing here opens a socket, reads a clock, holds a handle or reaches an
// effect point (I-3): every answer is a function of the arguments, which is
// what lets the whole corpus be hermetic and graded at every profile — the
// `embed` profile, with no http-client pack, included.
//
// `parse` answers a DOCUMENT node (cx.DocumentNode) rather than an element
// named `document`: a document's definitions are ROOTS, so `$d/operation` is a
// node-set query (R-A2) and `[$count $d/operation]` answers "how many
// operations", not "how many children the one operation has". The readers here
// still accept an element whose children are the definitions, which is the
// shape a caller assembles by hand.
//
// Band CXER6500–CXER6599 (governance.md §9.6), allocated 6500–6511.

const gql_e_parse = '6500' // E_GRAPHQL_PARSE
const gql_e_document = '6501' // E_GRAPHQL_DOCUMENT_INVALID
const gql_e_variable = '6502' // E_GRAPHQL_VARIABLE
const gql_e_response = '6503' // E_GRAPHQL_RESPONSE_INVALID
const gql_e_depth = '6504' // E_GRAPHQL_DEPTH_BOUND
const gql_e_alias = '6505' // E_GRAPHQL_ALIAS_BOUND
const gql_e_cost = '6506' // E_GRAPHQL_COST_BOUND
const gql_e_batch = '6507' // E_GRAPHQL_BATCH_REFUSED
const gql_e_schema = '6508' // E_GRAPHQL_SCHEMA_INVALID
const gql_e_schema_bomb = '6509' // E_GRAPHQL_SCHEMA_BOMB
const gql_e_connection = '6510' // E_GRAPHQL_CONNECTION_INVALID
const gql_e_name = '6511' // E_GRAPHQL_NAME_INVALID

// ── §5: every bound is a spec'd CEILING a caller may lower and may not
//    raise. A value outside its bound is a refusal naming the bound — never a
//    truncation and never a clamp (I-7).
const gql_max_bytes = 1048576
const gql_max_operations = 64
const gql_max_depth = 32
const gql_max_aliases = 64
const gql_max_fields = 5000
const gql_max_expansions = 10000
const gql_max_variables = 256
const gql_max_schema_depth = 64
const gql_max_schema_nodes = 200000
const gql_max_cursor = 4096

// ── error plumbing ───────────────────────────────────────────────────────────
//
// The parsers and readers below signal with V's `!` channel carrying
// `<code>|<message>`; `gql_err_of` turns one back into the `[err …]` VALUE the
// corpus matches on. Keeping the code in the error keeps every refusal site to
// one line and keeps the code where the refusal is decided.

fn gql_fail(ecode string, msg string) IError {
	return error('${ecode}|${msg}')
}

fn gql_err_of(e IError) cx.Node {
	m := e.msg()
	idx := m.index('|') or { return mk_err('cx-err:CXER${gql_e_parse}', m) }
	return mk_err('cx-err:CXER${m[..idx]}', m[idx + 1..])
}

// ── node helpers ─────────────────────────────────────────────────────────────

fn gql_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn gql_attr(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	}
}

// gql_attr_atom writes an ATOM-typed attribute; the stored value carries no
// leading `:` (the renderer adds it), which is what makes `[$string $o@kind]`
// answer `query` and `@kind` compare equal to `:query`.
fn gql_attr_atom(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_string(v)
		has_dtype: true
		dtype:     .atom_type
	}
}

fn gql_attr_bool(name string, v bool) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_bool(v)
	}
}

fn gql_attr_int(name string, v i64) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_int(v)
	}
}

fn gql_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

fn gql_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// gql_map_get answers the value bound to `key`. A `{…}` literal and
// `[$json:parse]` of a JSON object both evaluate to the one map carrier.
fn gql_map_get(n cx.Node, key string) ?cx.Node {
	if !n.is_map_node() {
		return none
	}
	for entry in n.map_entries() {
		if !entry.is_decl() && entry.key_image_is(key) {
			return entry.value
		}
	}
	return none
}

fn gql_map_keys(n cx.Node) []string {
	mut out := []string{}
	if !n.is_map_node() {
		return out
	}
	for entry in n.map_entries() {
		if !entry.is_decl() {
			out << entry.key_str()
		}
	}
	return out
}

// gql_items answers the member nodes of a sequence/array value, or none when
// the node is not list-shaped.
fn gql_items(n cx.Node) ?[]cx.Node {
	if n.is_element() {
		el := n.element()
		if el.name == '__cx_seq__' || el.name == '__cx_arr__' {
			return el.items
		}
		return none
	}
	if n.is_sequence_node() {
		return n.sequence_node().items
	}
	if n.is_array_node() {
		return n.array_items()
	}
	return none
}

fn gql_is_list(n cx.Node) bool {
	if n.is_sequence_node() || n.is_array_node() {
		return true
	}
	if n.is_element() {
		nm := n.element_head().name
		return nm == '__cx_seq__' || nm == '__cx_arr__'
	}
	return false
}

fn gql_is_null(n cx.Node) bool {
	return n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.null_type
}

fn gql_text(n cx.Node) string {
	match n.kind() {
		.scalar_node { return cx.scalar_value_str_public(n.scalar_value()) }
		.text_node { return n.text_node().value }
		else { return '' }
	}
}

fn gql_is_string_scalar(n cx.Node) bool {
	if !n.is_scalar_node() {
		return n.is_text_node()
	}
	k := n.scalar_kind()
	return k == .string_type || k == .date_type || k == .datetime_type || k == .time_type
}

fn gql_is_int_scalar(n cx.Node) bool {
	if !n.is_scalar_node() {
		return false
	}
	k := n.scalar_kind()
	return k == .int_type || k == .bigint_type
}

fn gql_is_float_scalar(n cx.Node) bool {
	if !n.is_scalar_node() {
		return false
	}
	k := n.scalar_kind()
	return k == .float_type || k == .decimal_type
}

fn gql_is_bool_scalar(n cx.Node) bool {
	return n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.bool_type
}

fn gql_is_atom_scalar(n cx.Node) bool {
	return n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.atom_type
}

fn gql_bool_of(n cx.Node) bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return false
}

// gql_child answers the first child element of `el` named `name`.
fn gql_child(el cx.Element, name string) ?cx.Element {
	for c in el.items {
		if c.is_element() && c.element_head().name == name {
			return *c.element()
		}
	}
	return none
}

fn gql_children(el cx.Element, name string) []cx.Element {
	mut out := []cx.Element{}
	for c in el.items {
		if c.is_element() && c.element_head().name == name {
			out << *c.element()
		}
	}
	return out
}

// gql_definitions answers a document's definition roots. `parse` answers a
// DocumentNode (its definitions are roots, so `$d/operation` is a node-set
// query); a caller that assembles `[document …]` by hand gets the same reading.
fn gql_definitions(n cx.Node) ?[]cx.Node {
	if n.is_document_node() {
		return n.document_node().elements
	}
	if n.is_element() {
		return n.element().items
	}
	return none
}

fn gql_defs_named(n cx.Node, name string) []cx.Element {
	mut out := []cx.Element{}
	roots := gql_definitions(n) or { return out }
	for r in roots {
		if r.is_element() && r.element_head().name == name {
			out << *r.element()
		}
	}
	return out
}

// ── opts: a bound a caller LOWERS, never raises (§4.3) ───────────────────────

fn gql_opt_bound(opts cx.Node, key string, ceiling int, ecode string) !int {
	v := gql_map_get(opts, key) or { return ceiling }
	if !gql_is_int_scalar(v) {
		return gql_fail(ecode, 'graphql: the ${key} bound must be an integer')
	}
	n := int(v.scalar_value().int_value())
	if n < 0 {
		return gql_fail(ecode, 'graphql: the ${key} bound may not be negative')
	}
	if n > ceiling {
		return gql_fail(ecode, 'graphql: ${key}=${n} raises the ${key} bound above its ceiling ${ceiling}; a bound is a ceiling a caller lowers and never raises')
	}
	return n
}

fn gql_opt_bool(opts cx.Node, key string) bool {
	v := gql_map_get(opts, key) or { return false }
	return gql_bool_of(v)
}

// ── the lexer (GraphQL, October 2021 §2) ─────────────────────────────────────
//
// A comma is insignificant and is skipped with whitespace, which is exactly
// why the canonical form of §3.2 carries none.

// GqlCounter carries the schema node budget across the SDL / introspection
// readers: V admits a `mut` parameter only for a struct, an array or a map.
struct GqlCounter {
mut:
	n int
}

struct GqlTok {
	kind string // 'name' | 'int' | 'float' | 'string' | 'punct' | 'eof'
	text string
}

fn gql_is_name_start(c u8) bool {
	return c == `_` || (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
}

fn gql_is_name_char(c u8) bool {
	return gql_is_name_start(c) || (c >= `0` && c <= `9`)
}

// gql_name_ok is GraphQL's own Name production, and nothing looser: a CR, an
// LF or a NUL in a name would reach a header, a log line and an audit detail
// (§5.1 class 6).
fn gql_name_ok(s string) bool {
	if s.len == 0 {
		return false
	}
	if !gql_is_name_start(s[0]) {
		return false
	}
	for i := 1; i < s.len; i++ {
		if !gql_is_name_char(s[i]) {
			return false
		}
	}
	return true
}

fn gql_lex(src string) ![]GqlTok {
	mut toks := []GqlTok{}
	mut i := 0
	for i < src.len {
		c := src[i]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` || c == `,` {
			i++
			continue
		}
		if c == 0xef && i + 2 < src.len && src[i + 1] == 0xbb && src[i + 2] == 0xbf {
			i += 3
			continue
		}
		if c == `#` {
			for i < src.len && src[i] != `\n` {
				i++
			}
			continue
		}
		if c == 0 {
			return gql_fail(gql_e_parse, 'graphql: a NUL byte is not a source character')
		}
		if c == `.` {
			if i + 2 < src.len && src[i + 1] == `.` && src[i + 2] == `.` {
				toks << GqlTok{
					kind: 'punct'
					text: '...'
				}
				i += 3
				continue
			}
			return gql_fail(gql_e_parse, 'graphql: a lone "." is not a punctuator (a spread is "...")')
		}
		if c in [u8(`!`), `$`, `&`, `(`, `)`, `:`, `=`, `@`, `[`, `]`, `{`, `|`, `}`] {
			toks << GqlTok{
				kind: 'punct'
				text: c.ascii_str()
			}
			i++
			continue
		}
		if gql_is_name_start(c) {
			start := i
			for i < src.len && gql_is_name_char(src[i]) {
				i++
			}
			toks << GqlTok{
				kind: 'name'
				text: src[start..i]
			}
			continue
		}
		if c == `-` || (c >= `0` && c <= `9`) {
			start := i
			if src[i] == `-` {
				i++
			}
			if i >= src.len || src[i] < `0` || src[i] > `9` {
				return gql_fail(gql_e_parse, 'graphql: "-" is not a number')
			}
			for i < src.len && src[i] >= `0` && src[i] <= `9` {
				i++
			}
			mut is_float := false
			if i < src.len && src[i] == `.` && i + 1 < src.len && src[i + 1] >= `0`
				&& src[i + 1] <= `9` {
				is_float = true
				i++
				for i < src.len && src[i] >= `0` && src[i] <= `9` {
					i++
				}
			}
			if i < src.len && (src[i] == `e` || src[i] == `E`) {
				is_float = true
				i++
				if i < src.len && (src[i] == `+` || src[i] == `-`) {
					i++
				}
				if i >= src.len || src[i] < `0` || src[i] > `9` {
					return gql_fail(gql_e_parse, 'graphql: an exponent with no digits')
				}
				for i < src.len && src[i] >= `0` && src[i] <= `9` {
					i++
				}
			}
			toks << GqlTok{
				kind: if is_float { 'float' } else { 'int' }
				text: src[start..i]
			}
			continue
		}
		if c == `"` {
			if i + 2 < src.len && src[i + 1] == `"` && src[i + 2] == `"` {
				i += 3
				start := i
				mut closed := false
				for i + 2 < src.len {
					if src[i] == `"` && src[i + 1] == `"` && src[i + 2] == `"` {
						closed = true
						break
					}
					i++
				}
				if !closed {
					return gql_fail(gql_e_parse, 'graphql: an unterminated block string')
				}
				toks << GqlTok{
					kind: 'string'
					text: src[start..i]
				}
				i += 3
				continue
			}
			i++
			mut b := strings.new_builder(16)
			mut closed := false
			for i < src.len {
				ch := src[i]
				if ch == `"` {
					closed = true
					i++
					break
				}
				if ch == `\n` || ch == `\r` {
					return gql_fail(gql_e_parse, 'graphql: a line terminator inside a string')
				}
				if ch == `\\` {
					i++
					if i >= src.len {
						return gql_fail(gql_e_parse, 'graphql: a trailing escape in a string')
					}
					e := src[i]
					match e {
						`"` { b.write_u8(`"`) }
						`\\` { b.write_u8(`\\`) }
						`/` { b.write_u8(`/`) }
						`b` { b.write_u8(0x08) }
						`f` { b.write_u8(0x0c) }
						`n` { b.write_u8(`\n`) }
						`r` { b.write_u8(`\r`) }
						`t` { b.write_u8(`\t`) }
						`u` {
							if i + 4 >= src.len {
								return gql_fail(gql_e_parse, 'graphql: a truncated \\u escape')
							}
							hex := src[i + 1..i + 5]
							cp := gql_hex4(hex) or {
								return gql_fail(gql_e_parse, 'graphql: "${hex}" is not a \\u escape')
							}
							b.write_string(utf32_to_str(u32(cp)))
							i += 4
						}
						else {
							return gql_fail(gql_e_parse, 'graphql: "\\${e.ascii_str()}" is not an escape')
						}
					}
					i++
					continue
				}
				b.write_u8(ch)
				i++
			}
			if !closed {
				return gql_fail(gql_e_parse, 'graphql: an unterminated string')
			}
			toks << GqlTok{
				kind: 'string'
				text: b.str()
			}
			continue
		}
		return gql_fail(gql_e_parse, 'graphql: "${c.ascii_str()}" is not a source character')
	}
	toks << GqlTok{
		kind: 'eof'
		text: ''
	}
	return toks
}

fn gql_hex4(s string) ?int {
	mut v := 0
	for i in 0 .. s.len {
		c := s[i]
		d := if c >= `0` && c <= `9` {
			int(c - `0`)
		} else if c >= `a` && c <= `f` {
			int(c - `a`) + 10
		} else if c >= `A` && c <= `F` {
			int(c - `A`) + 10
		} else {
			return none
		}
		v = v * 16 + d
	}
	return v
}

// ── the document parser (§2.1) ───────────────────────────────────────────────

struct GqlParser {
	toks []GqlTok
mut:
	i int
}

fn (p GqlParser) peek() GqlTok {
	return p.toks[p.i]
}

fn (mut p GqlParser) next() GqlTok {
	t := p.toks[p.i]
	if p.i < p.toks.len - 1 {
		p.i++
	}
	return t
}

fn (p GqlParser) at_punct(s string) bool {
	t := p.peek()
	return t.kind == 'punct' && t.text == s
}

fn (mut p GqlParser) expect_punct(s string) ! {
	if !p.at_punct(s) {
		t := p.peek()
		return gql_fail(gql_e_parse, 'graphql: expected "${s}", found ${gql_tok_image(t)}')
	}
	p.next()
}

fn gql_tok_image(t GqlTok) string {
	return match t.kind {
		'eof' { 'the end of the document' }
		'string' { '"${t.text}"' }
		else { t.text }
	}
}

// expect_name reads a NAME where the grammar requires one. Anything else is
// CXER6511 and not CXER6500: a name outside GraphQL's own production is the
// injection class of §5.1 read at this layer, and the kit re-raises it
// unchanged rather than coding it twice.
fn (mut p GqlParser) expect_name(what string) !string {
	t := p.peek()
	if t.kind != 'name' {
		return gql_fail(gql_e_name, 'graphql: ${what} must be a GraphQL Name, found ${gql_tok_image(t)}')
	}
	p.next()
	return t.text
}

fn gql_parse_document(src string, max_ops int) !cx.Node {
	toks := gql_lex(src)!
	mut p := GqlParser{
		toks: toks
	}
	mut defs := []cx.Node{}
	mut ops := 0
	mut anon := 0
	for p.peek().kind != 'eof' {
		t := p.peek()
		if t.kind == 'punct' && t.text == '{' {
			defs << p.parse_operation('query', true)!
			ops++
			anon++
			continue
		}
		if t.kind != 'name' {
			return gql_fail(gql_e_parse, 'graphql: expected a definition, found ${gql_tok_image(t)}')
		}
		match t.text {
			'query', 'mutation', 'subscription' {
				p.next()
				op := p.parse_operation(t.text, false)!
				if op.element().attr('name') == '' {
					anon++
				}
				defs << op
				ops++
			}
			'fragment' {
				p.next()
				defs << p.parse_fragment()!
			}
			else {
				return gql_fail(gql_e_parse, 'graphql: "${t.text}" does not open an executable definition')
			}
		}
	}
	if ops == 0 && defs.len == 0 {
		return gql_fail(gql_e_parse, 'graphql: the document carries no definition')
	}
	// GraphQL admits ONE anonymous operation in a document and no more,
	// because nothing can name the second (§2.1, graphql-008).
	if anon > 0 && ops > 1 {
		return gql_fail(gql_e_document, 'graphql: a document carrying an anonymous operation may carry no other operation (${ops} found)')
	}
	if ops > max_ops {
		return gql_fail(gql_e_document, 'graphql: ${ops} operations is over the operations-per-document bound ${max_ops}')
	}
	return cx.mk_document_node(cx.DocumentNode{
		elements: defs
	})
}

fn (mut p GqlParser) parse_operation(kind string, shorthand bool) !cx.Node {
	mut attrs := [gql_attr_atom('kind', kind)]
	mut items := []cx.Node{}
	if !shorthand {
		t := p.peek()
		if t.kind == 'name' {
			p.next()
			attrs.insert(0, gql_attr('name', t.text))
		} else if !(t.kind == 'punct' && t.text in ['(', '{', '@']) {
			// `query 2Products { … }` — the operation-name slot holds
			// something GraphQL's Name production does not admit.
			return gql_fail(gql_e_name, 'graphql: an operation name must be a GraphQL Name, found ${gql_tok_image(t)}')
		}
		if p.at_punct('(') {
			items << p.parse_variable_definitions()!
		}
		items << p.parse_directives()!
	}
	items << p.parse_selection_set()!
	return gql_el('operation', attrs, items)
}

fn (mut p GqlParser) parse_fragment() !cx.Node {
	name := p.expect_name('a fragment name')!
	if name == 'on' {
		return gql_fail(gql_e_name, 'graphql: "on" may not name a fragment')
	}
	on_kw := p.expect_name('the "on" keyword of a fragment definition')!
	if on_kw != 'on' {
		return gql_fail(gql_e_parse, 'graphql: expected "on" in a fragment definition, found ${on_kw}')
	}
	type_name := p.expect_name('a fragment type condition')!
	mut items := p.parse_directives()!
	items << p.parse_selection_set()!
	return gql_el('fragment', [gql_attr('name', name), gql_attr('on', type_name)], items)
}

fn (mut p GqlParser) parse_variable_definitions() ![]cx.Node {
	p.expect_punct('(')!
	mut out := []cx.Node{}
	for !p.at_punct(')') {
		if p.peek().kind == 'eof' {
			return gql_fail(gql_e_parse, 'graphql: an unterminated variable-definition list')
		}
		p.expect_punct('$')!
		name := p.expect_name('a variable name')!
		p.expect_punct(':')!
		spelling, named, nullable, is_list := p.parse_type()!
		mut attrs := [gql_attr('name', name), gql_attr('type', spelling),
			gql_attr('named', named), gql_attr_bool('null', nullable),
			gql_attr_bool('list', is_list)]
		mut items := []cx.Node{}
		if p.at_punct('=') {
			p.next()
			items << p.parse_value('default')!
		}
		items << p.parse_directives()!
		out << gql_el('variable', attrs, items)
	}
	p.expect_punct(')')!
	return out
}

// parse_type answers the type's canonical spelling, its NAMED type, whether it
// is nullable and whether it is a list — three separate facts, because
// `[ProductEdge!]!`, `[ProductEdge]!` and `ProductEdge` are three different
// contracts and a mapping that kept only the type name would flatten them into
// one (§2.6, graphql-035).
fn (mut p GqlParser) parse_type() !(string, string, bool, bool) {
	mut spelling := ''
	mut named := ''
	mut is_list := false
	if p.at_punct('[') {
		p.next()
		inner, inner_named, _, _ := p.parse_type()!
		p.expect_punct(']')!
		spelling = '[${inner}]'
		named = inner_named
		is_list = true
	} else {
		n := p.expect_name('a type name')!
		spelling = n
		named = n
	}
	mut nullable := true
	if p.at_punct('!') {
		p.next()
		spelling += '!'
		nullable = false
	}
	return spelling, named, nullable, is_list
}

fn (mut p GqlParser) parse_directives() ![]cx.Node {
	mut out := []cx.Node{}
	for p.at_punct('@') {
		p.next()
		name := p.expect_name('a directive name')!
		mut items := []cx.Node{}
		if p.at_punct('(') {
			items << p.parse_arguments()!
		}
		out << gql_el('directive', [gql_attr('name', name)], items)
	}
	return out
}

fn (mut p GqlParser) parse_selection_set() ![]cx.Node {
	p.expect_punct('{')!
	mut out := []cx.Node{}
	for !p.at_punct('}') {
		if p.peek().kind == 'eof' {
			return gql_fail(gql_e_parse, 'graphql: an unterminated selection set')
		}
		out << p.parse_selection()!
	}
	p.expect_punct('}')!
	if out.len == 0 {
		return gql_fail(gql_e_parse, 'graphql: an empty selection set')
	}
	return out
}

fn (mut p GqlParser) parse_selection() !cx.Node {
	if p.at_punct('...') {
		p.next()
		t := p.peek()
		if t.kind == 'name' && t.text == 'on' {
			p.next()
			type_name := p.expect_name('an inline-fragment type condition')!
			mut items := p.parse_directives()!
			items << p.parse_selection_set()!
			return gql_el('inline-fragment', [gql_attr('on', type_name)], items)
		}
		if t.kind == 'punct' && t.text == '{' {
			mut items := p.parse_selection_set()!
			return gql_el('inline-fragment', [], items)
		}
		name := p.expect_name('a fragment-spread name')!
		items := p.parse_directives()!
		return gql_el('fragment-spread', [gql_attr('name', name)], items)
	}
	first := p.expect_name('a field name')!
	mut alias := ''
	mut name := first
	if p.at_punct(':') {
		p.next()
		alias = first
		name = p.expect_name('an aliased field name')!
	}
	mut attrs := [gql_attr('name', name)]
	if alias != '' {
		attrs << gql_attr('alias', alias)
	}
	mut items := []cx.Node{}
	if p.at_punct('(') {
		items << p.parse_arguments()!
	}
	items << p.parse_directives()!
	if p.at_punct('{') {
		items << p.parse_selection_set()!
	}
	return gql_el('field', attrs, items)
}

fn (mut p GqlParser) parse_arguments() ![]cx.Node {
	p.expect_punct('(')!
	mut out := []cx.Node{}
	for !p.at_punct(')') {
		if p.peek().kind == 'eof' {
			return gql_fail(gql_e_parse, 'graphql: an unterminated argument list')
		}
		name := p.expect_name('an argument name')!
		p.expect_punct(':')!
		v := p.parse_value('argument')!
		mut v_el := *v.element()
		v_el.name = 'argument'
		v_el.attrs.insert(0, gql_attr('name', name))
		out << cx.mk_element(v_el)
	}
	p.expect_punct(')')!
	return out
}

// parse_value answers `[<tag> kind=:<k> value=…]`, the one shape every literal
// takes: an argument, a list item, an object entry and a variable default all
// read and emit through it.
fn (mut p GqlParser) parse_value(tag string) !cx.Node {
	t := p.peek()
	if t.kind == 'punct' && t.text == '$' {
		p.next()
		name := p.expect_name('a variable reference')!
		return gql_el(tag, [gql_attr_atom('kind', 'variable'), gql_attr('variable', name)],
			[])
	}
	if t.kind == 'int' {
		p.next()
		return gql_el(tag, [gql_attr_atom('kind', 'int'),
			gql_attr_int('value', t.text.i64())], [])
	}
	if t.kind == 'float' {
		p.next()
		return gql_el(tag, [gql_attr_atom('kind', 'float'),
			cx.Attribute{
				name:  'value'
				value: cx.sv_of(t.text)
			}], [])
	}
	if t.kind == 'string' {
		p.next()
		return gql_el(tag, [gql_attr_atom('kind', 'string'), gql_attr('value', t.text)],
			[])
	}
	if t.kind == 'name' {
		p.next()
		match t.text {
			'true' {
				return gql_el(tag, [gql_attr_atom('kind', 'bool'), gql_attr_bool('value', true)],
					[])
			}
			'false' {
				return gql_el(tag, [gql_attr_atom('kind', 'bool'),
					gql_attr_bool('value', false)], [])
			}
			'null' {
				return gql_el(tag, [gql_attr_atom('kind', 'null')], [])
			}
			else {
				return gql_el(tag, [gql_attr_atom('kind', 'enum'), gql_attr('value', t.text)],
					[])
			}
		}
	}
	if t.kind == 'punct' && t.text == '[' {
		p.next()
		mut items := []cx.Node{}
		for !p.at_punct(']') {
			if p.peek().kind == 'eof' {
				return gql_fail(gql_e_parse, 'graphql: an unterminated list value')
			}
			items << p.parse_value('item')!
		}
		p.expect_punct(']')!
		return gql_el(tag, [gql_attr_atom('kind', 'list')], items)
	}
	if t.kind == 'punct' && t.text == '{' {
		p.next()
		mut items := []cx.Node{}
		for !p.at_punct('}') {
			if p.peek().kind == 'eof' {
				return gql_fail(gql_e_parse, 'graphql: an unterminated object value')
			}
			name := p.expect_name('an input-object field name')!
			p.expect_punct(':')!
			v := p.parse_value('entry')!
			mut v_el := *v.element()
			v_el.attrs.insert(0, gql_attr('name', name))
			items << cx.mk_element(v_el)
		}
		p.expect_punct('}')!
		return gql_el(tag, [gql_attr_atom('kind', 'object')], items)
	}
	return gql_fail(gql_e_parse, 'graphql: expected a value, found ${gql_tok_image(t)}')
}

// ── the canonical form (§3.2) ────────────────────────────────────────────────
//
// A comma is insignificant in GraphQL, so the canonical form carries NONE,
// separates every token with one space and is one line. Two authors whose
// documents differ only in whitespace and commas emit the same bytes, which is
// what makes a document's content address stable.

fn gql_emit_document(n cx.Node) !string {
	roots := gql_definitions(n) or {
		return gql_fail(gql_e_parse, 'graphql: emit expects a document')
	}
	mut parts := []string{}
	for r in roots {
		if !r.is_element() {
			continue
		}
		el := *r.element()
		match el.name {
			'operation' { parts << gql_emit_operation(el)! }
			'fragment' { parts << gql_emit_fragment(el)! }
			else {}
		}
	}
	if parts.len == 0 {
		return gql_fail(gql_e_parse, 'graphql: the document carries no definition to emit')
	}
	return parts.join(' ')
}

fn gql_emit_name(s string, what string) !string {
	if !gql_name_ok(s) {
		return gql_fail(gql_e_name, 'graphql: "${s}" is not a GraphQL Name (${what})')
	}
	return s
}

fn gql_emit_operation(el cx.Element) !string {
	kind := if el.attr('kind') == '' { 'query' } else { el.attr('kind') }
	name := el.attr('name')
	vars := gql_children(el, 'variable')
	dirs := gql_children(el, 'directive')
	sel := gql_emit_selections(el)!
	if name == '' && kind == 'query' && vars.len == 0 && dirs.len == 0 {
		return sel
	}
	mut b := strings.new_builder(64)
	b.write_string(kind)
	if name != '' {
		b.write_string(' ')
		b.write_string(gql_emit_name(name, 'an operation name')!)
	}
	if vars.len > 0 {
		b.write_string('(')
		mut vs := []string{}
		for v in vars {
			mut one := '\$' + gql_emit_name(v.attr('name'), 'a variable name')! + ': ' +
				v.attr('type')
			if d := gql_child(v, 'default') {
				one += ' = ' + gql_emit_value(d)!
			}
			vs << one
		}
		b.write_string(vs.join(' '))
		b.write_string(')')
	}
	b.write_string(gql_emit_directives(dirs)!)
	b.write_string(' ')
	b.write_string(sel)
	return b.str()
}

fn gql_emit_fragment(el cx.Element) !string {
	mut b := strings.new_builder(48)
	b.write_string('fragment ')
	b.write_string(gql_emit_name(el.attr('name'), 'a fragment name')!)
	b.write_string(' on ')
	b.write_string(gql_emit_name(el.attr('on'), 'a fragment type condition')!)
	b.write_string(gql_emit_directives(gql_children(el, 'directive'))!)
	b.write_string(' ')
	b.write_string(gql_emit_selections(el)!)
	return b.str()
}

fn gql_emit_directives(dirs []cx.Element) !string {
	mut out := ''
	for d in dirs {
		out += ' @' + gql_emit_name(d.attr('name'), 'a directive name')!
		args := gql_children(d, 'argument')
		if args.len > 0 {
			out += '(' + gql_emit_arguments(args)! + ')'
		}
	}
	return out
}

fn gql_emit_selections(el cx.Element) !string {
	mut parts := []string{}
	for c in el.items {
		if !c.is_element() {
			continue
		}
		ce := *c.element()
		match ce.name {
			'field' { parts << gql_emit_field(ce)! }
			'fragment-spread' {
				parts << '...' + gql_emit_name(ce.attr('name'), 'a fragment-spread name')!
			}
			'inline-fragment' {
				mut one := '...'
				if ce.attr('on') != '' {
					one += ' on ' + gql_emit_name(ce.attr('on'), 'a type condition')!
				}
				one += gql_emit_directives(gql_children(ce, 'directive'))!
				one += ' ' + gql_emit_selections(ce)!
				parts << one
			}
			else {}
		}
	}
	if parts.len == 0 {
		return gql_fail(gql_e_parse, 'graphql: a selection set with no selection')
	}
	return '{ ' + parts.join(' ') + ' }'
}

fn gql_emit_field(el cx.Element) !string {
	mut b := strings.new_builder(32)
	if el.attr('alias') != '' {
		b.write_string(gql_emit_name(el.attr('alias'), 'a field alias')!)
		b.write_string(': ')
	}
	b.write_string(gql_emit_name(el.attr('name'), 'a field name')!)
	args := gql_children(el, 'argument')
	if args.len > 0 {
		b.write_string('(')
		b.write_string(gql_emit_arguments(args)!)
		b.write_string(')')
	}
	b.write_string(gql_emit_directives(gql_children(el, 'directive'))!)
	if gql_has_selection(el) {
		b.write_string(' ')
		b.write_string(gql_emit_selections(el)!)
	}
	return b.str()
}

fn gql_has_selection(el cx.Element) bool {
	for c in el.items {
		if c.is_element() {
			n := c.element_head().name
			if n == 'field' || n == 'fragment-spread' || n == 'inline-fragment' {
				return true
			}
		}
	}
	return false
}

fn gql_emit_arguments(args []cx.Element) !string {
	mut parts := []string{}
	for a in args {
		parts << gql_emit_name(a.attr('name'), 'an argument name')! + ': ' +
			gql_emit_value(a)!
	}
	return parts.join(' ')
}

fn gql_emit_value(el cx.Element) !string {
	kind := el.attr('kind')
	match kind {
		'variable' {
			return '\$' + gql_emit_name(el.attr('variable'), 'a variable reference')!
		}
		'int' {
			return el.attr('value')
		}
		'float' {
			return el.attr('value')
		}
		'bool' {
			return el.attr('value')
		}
		'null' {
			return 'null'
		}
		'enum' {
			return gql_emit_name(el.attr('value'), 'an enum value')!
		}
		'string' {
			return gql_quote(el.attr('value'))
		}
		'list' {
			mut parts := []string{}
			for c in el.items {
				if c.is_element() && c.element_head().name == 'item' {
					parts << gql_emit_value(*c.element())!
				}
			}
			return '[' + parts.join(' ') + ']'
		}
		'object' {
			mut parts := []string{}
			for c in el.items {
				if c.is_element() && c.element_head().name == 'entry' {
					ce := *c.element()
					parts << gql_emit_name(ce.attr('name'), 'an input-object field name')! +
						': ' + gql_emit_value(ce)!
				}
			}
			return '{' + parts.join(' ') + '}'
		}
		else {
			return gql_fail(gql_e_parse, 'graphql: "${kind}" is not a value kind')
		}
	}
}

fn gql_quote(s string) string {
	mut b := strings.new_builder(s.len + 2)
	b.write_u8(`"`)
	for i in 0 .. s.len {
		c := s[i]
		match c {
			`"` { b.write_string('\\"') }
			`\\` { b.write_string('\\\\') }
			`\n` { b.write_string('\\n') }
			`\r` { b.write_string('\\r') }
			`\t` { b.write_string('\\t') }
			0x08 { b.write_string('\\b') }
			0x0c { b.write_string('\\f') }
			else {
				if c < 0x20 {
					b.write_string('\\u' + gql_hex_of(int(c)))
				} else {
					b.write_u8(c)
				}
			}
		}
	}
	b.write_u8(`"`)
	return b.str()
}

fn gql_hex_of(v int) string {
	digits := '0123456789abcdef'
	mut out := ''
	for shift in [12, 8, 4, 0] {
		out += digits[(v >> shift) & 0xf].ascii_str()
	}
	return out
}

// ── cost, measured over the document BEFORE the call (§3.4, I-7) ─────────────

struct GqlCost {
mut:
	depth         int
	aliases       int
	set_aliases   int // the largest alias count in ANY ONE selection set
	fields        int
	nodes         int
	operations    int
	expansions    int
	arguments     int
	variables_max int
}

fn gql_fragment_table(n cx.Node) map[string]cx.Element {
	mut t := map[string]cx.Element{}
	for f in gql_defs_named(n, 'fragment') {
		t[f.attr('name')] = f
	}
	return t
}

fn gql_measure(n cx.Node) !GqlCost {
	frags := gql_fragment_table(n)
	mut c := GqlCost{}
	ops := gql_defs_named(n, 'operation')
	c.operations = ops.len
	for op in ops {
		vars := gql_children(op, 'variable').len
		if vars > c.variables_max {
			c.variables_max = vars
		}
		mut stack := []string{}
		gql_walk(op, frags, 0, mut c, mut stack)!
	}
	return c
}

// gql_walk expands fragments and counts. A fragment CYCLE does not terminate
// under expansion and is therefore refused rather than bounded — an expansion
// bound would answer "too big" for a document that is not big, it is infinite
// (§3.4, graphql-053).
fn gql_walk(el cx.Element, frags map[string]cx.Element, depth int, mut c GqlCost, mut stack []string) ! {
	if depth > c.depth {
		c.depth = depth
	}
	mut set_aliases := 0
	for item in el.items {
		if !item.is_element() {
			continue
		}
		ie := *item.element()
		match ie.name {
			'field' {
				c.fields++
				c.nodes++
				if ie.attr('alias') != '' {
					c.aliases++
					set_aliases++
				}
				c.arguments += gql_children(ie, 'argument').len
				c.nodes += gql_children(ie, 'argument').len
				gql_walk(ie, frags, depth + 1, mut c, mut stack)!
			}
			'inline-fragment' {
				c.nodes++
				gql_walk(ie, frags, depth, mut c, mut stack)!
			}
			'fragment-spread' {
				name := ie.attr('name')
				if name in stack {
					return gql_fail(gql_e_cost, 'graphql: the fragment cycle through "${name}" does not terminate under expansion and is refused, not bounded')
				}
				target := frags[name] or {
					return gql_fail(gql_e_document, 'graphql: the spread "...${name}" names no fragment in this document')
				}
				c.expansions++
				if c.expansions > gql_max_expansions {
					return gql_fail(gql_e_cost, 'graphql: ${c.expansions} fragment expansions is over the expansion bound ${gql_max_expansions}')
				}
				stack << name
				gql_walk(target, frags, depth, mut c, mut stack)!
				stack.delete_last()
			}
			else {}
		}
	}
	if set_aliases > c.set_aliases {
		c.set_aliases = set_aliases
	}
}

// ── the request envelope (§3.3) ──────────────────────────────────────────────

fn gql_carrier_ok(named string, is_list bool, nullable bool, v cx.Node) bool {
	if gql_is_null(v) {
		return nullable
	}
	if is_list {
		items := gql_items(v) or { return false }
		for it in items {
			if !gql_carrier_ok(named, false, true, it) {
				return false
			}
		}
		return true
	}
	return match named {
		'Int' { gql_is_int_scalar(v) }
		'Float' { gql_is_float_scalar(v) || gql_is_int_scalar(v) }
		'String' { gql_is_string_scalar(v) }
		'Boolean' { gql_is_bool_scalar(v) }
		// The specification admits both carriers for ID.
		'ID' { gql_is_string_scalar(v) || gql_is_int_scalar(v) }
		// An enum arrives as an atom, an input object as a map, and a CUSTOM
		// SCALAR is carried verbatim whatever its carrier — the schema says
		// nothing about its shape and neither does this module (§2.2).
		else { true }
	}
}

fn gql_request(doc cx.Node, args cx.Node, opts cx.Node) !cx.Node {
	ops := gql_defs_named(doc, 'operation')
	if ops.len > 1 {
		// I-4: one request is ONE operation. A batched list is N budgets, N
		// audit records and N classifications inside one call, which is the
		// control 1430-d refused to lose — refused HERE and not at the
		// transport, so no adapter has to decide which of N results the call
		// was.
		return gql_fail(gql_e_batch, 'graphql: a request carries ONE operation and this document carries ${ops.len}')
	}
	if ops.len == 0 {
		return gql_fail(gql_e_document, 'graphql: the document carries no operation to request')
	}
	op := ops[0]
	name := op.attr('name')
	if name != '' && !gql_name_ok(name) {
		return gql_fail(gql_e_name, 'graphql: "${name}" is not a GraphQL Name (an operation name)')
	}
	mut want := cx.mk_null()
	if w := gql_map_get(opts, 'operation-name') {
		want = w
	}
	if !gql_is_null(want) {
		asked := gql_text(want)
		if asked != name {
			return gql_fail(gql_e_document, 'graphql: operation-name "${asked}" names no operation in this document')
		}
	}
	vars := gql_children(op, 'variable')
	if vars.len > gql_max_variables {
		return gql_fail(gql_e_variable, 'graphql: ${vars.len} variables is over the variables-per-operation bound ${gql_max_variables}')
	}
	mut declared := map[string]bool{}
	for v in vars {
		declared[v.attr('name')] = true
	}
	for k in gql_map_keys(args) {
		if k !in declared {
			// The refusal happens at build time, which is the whole point: a
			// server would answer a 200 carrying an error for it.
			return gql_fail(gql_e_variable, 'graphql: the operation does not declare the variable "${k}"')
		}
	}
	mut members := []cx.Node{}
	for v in vars {
		vname := v.attr('name')
		named := v.attr('named')
		nullable := gql_attr_true(v, 'null')
		is_list := gql_attr_true(v, 'list')
		if supplied := gql_map_get(args, vname) {
			if !gql_carrier_ok(named, is_list, nullable, supplied) {
				return gql_fail(gql_e_variable, 'graphql: the value supplied for "\$${vname}" is not a carrier the declared type ${v.attr('type')} admits')
			}
			// I-8: a supplied null is CARRIED. `after: null` asks for the
			// first page and an omitted `after` may mean the server's own
			// default, and GraphQL is one of the few protocols where the
			// difference is observable.
			members << gql_el(vname, [], [supplied])
			continue
		}
		if d := gql_child(v, 'default') {
			members << gql_el(vname, [], [gql_default_value(d)])
			continue
		}
		if !nullable {
			return gql_fail(gql_e_variable, 'graphql: "\$${vname}" is declared ${v.attr('type')} and carries no value and no default')
		}
	}
	query := gql_emit_document(doc)!
	mut attrs := [gql_attr('query', query)]
	if name != '' {
		// The operation name is carried even for a single-operation document:
		// a server's logs and its persisted-query cache both key on it.
		attrs << gql_attr('operation-name', name)
	}
	return gql_el('request', attrs, [gql_el('variables', [], members)])
}

fn gql_attr_true(el cx.Element, name string) bool {
	for a in el.attrs {
		if a.name == name {
			if a.value.is_bool() {
				return a.value.bool_value()
			}
			return cx.scalar_value_str_public(a.value) == 'true'
		}
	}
	return false
}

fn gql_default_value(el cx.Element) cx.Node {
	match el.attr('kind') {
		'int' {
			for a in el.attrs {
				if a.name == 'value' && a.value.is_int() {
					return cx.mk_int(a.value.int_value())
				}
			}
			return cx.mk_int(el.attr('value').i64())
		}
		'float' { return cx.mk_float(el.attr('value').f64()) }
		'bool' { return cx.mk_bool(el.attr('value') == 'true') }
		'null' { return cx.mk_null() }
		// RULED: 1575-a: the checked constructor — a name [L40] cannot spell
		// stays the string it is, never an unreadable atom.
		'enum' { return cx.mk_atom(el.attr('value')) or { gql_str(el.attr('value')) } }
		else { return gql_str(el.attr('value')) }
	}
}

// ── the response envelope (§2.3) ─────────────────────────────────────────────

fn gql_response(body cx.Node) !cx.Node {
	if gql_is_list(body) {
		// ATTACK 4's response half: a list body is N results in one envelope.
		return gql_fail(gql_e_batch, 'graphql: a batched (list) response body carries N results in one envelope and is refused')
	}
	if !body.is_map_node() {
		return gql_fail(gql_e_response, 'graphql: a response body is a JSON object carrying data, errors, or both')
	}
	mut data := cx.mk_null()
	mut has_data := false
	if d := gql_map_get(body, 'data') {
		data = d
		has_data = true
	}
	mut errs := cx.mk_null()
	mut has_errors := false
	if e := gql_map_get(body, 'errors') {
		errs = e
		has_errors = true
	}
	if !has_data && !has_errors {
		// A body carrying neither is not a GraphQL response, and answering
		// :ok over it would report success for a gateway's error page.
		return gql_fail(gql_e_response, 'graphql: the body carries neither data nor errors and is not a GraphQL response')
	}
	mut items := []cx.Node{}
	if has_data {
		items << gql_el('data', [], [data])
	}
	if has_errors {
		if gql_is_null(errs) {
			return gql_fail(gql_e_response, 'graphql: the errors member is a LIST; null is not one')
		}
		list := gql_items(errs) or {
			return gql_fail(gql_e_response, 'graphql: the errors member is a LIST — a vendor that sends an object there sends a response this module refuses')
		}
		mut error_items := []cx.Node{}
		for e in list {
			error_items << gql_error_node(e)!
		}
		items << gql_el('errors', [], error_items)
	}
	if ext := gql_map_get(body, 'extensions') {
		items << gql_el('extensions', [], [ext])
	}
	return gql_el('response', [], items)
}

fn gql_error_node(e cx.Node) !cx.Node {
	if !e.is_map_node() {
		return gql_fail(gql_e_response, 'graphql: an error is a JSON object carrying a message')
	}
	msg := gql_map_get(e, 'message') or {
		// `message` is the one member every error MUST carry: an error with
		// none is a failure nobody can report, and a codec that invented one
		// would be writing the vendor's diagnostic for them.
		return gql_fail(gql_e_response, 'graphql: an error carries no message')
	}
	if !gql_is_string_scalar(msg) {
		return gql_fail(gql_e_response, 'graphql: an error message is a string')
	}
	mut attrs := [gql_attr('message', gql_text(msg))]
	if p := gql_map_get(e, 'path') {
		attrs << gql_attr('path', gql_path_image(p))
	}
	mut items := []cx.Node{}
	if ext := gql_map_get(e, 'extensions') {
		mut ext_attrs := []cx.Attribute{}
		if c := gql_map_get(ext, 'code') {
			ext_attrs << gql_attr('code', gql_text(c))
		}
		items << gql_el('extensions', ext_attrs, [ext])
	}
	if locs := gql_map_get(e, 'locations') {
		items << gql_el('locations', [], [locs])
	}
	return gql_el('error', attrs, items)
}

fn gql_path_image(p cx.Node) string {
	items := gql_items(p) or { return gql_text(p) }
	mut parts := []string{}
	for it in items {
		parts << gql_text(it)
	}
	return parts.join('/')
}

fn gql_response_el(n cx.Node) !cx.Element {
	if !n.is_element() || n.element_head().name != 'response' {
		return gql_fail(gql_e_response, 'graphql: expected a [response …] element')
	}
	return *n.element()
}

fn gql_outcome(n cx.Node) !cx.Node {
	r := gql_response_el(n)!
	mut errs := 0
	if e := gql_child(r, 'errors') {
		errs = gql_children(e, 'error').len
	}
	mut data_present := false
	if d := gql_child(r, 'data') {
		data_present = d.items.len > 0 && !gql_is_null(d.items[0])
	}
	state := if errs == 0 {
		'ok'
	} else if data_present {
		// The state no status code can express: the server resolved part of
		// the selection and failed the rest. This module REPORTS it and
		// decides nothing — connector.md §3.11.3 is where a partial page
		// becomes a refusal.
		'partial'
	} else {
		'failed'
	}
	return gql_el('outcome', [gql_attr_atom('state', state)], [])
}

fn gql_errors(n cx.Node) !cx.Node {
	r := gql_response_el(n)!
	e := gql_child(r, 'errors') or { return gql_seq([]) }
	mut out := []cx.Node{}
	for c in e.items {
		if c.is_element() && c.element_head().name == 'error' {
			out << c
		}
	}
	return gql_seq(out)
}

fn gql_error_code(n cx.Node) !cx.Node {
	if !n.is_element() || n.element_head().name != 'error' {
		return gql_fail(gql_e_response, 'graphql: expected an [error …] element')
	}
	el := *n.element()
	// The specification makes `extensions` optional, so a vendor that sends
	// none is ORDINARY: the empty string is the answer and never an [err].
	ext := gql_child(el, 'extensions') or { return gql_str('') }
	return gql_str(ext.attr('code'))
}

// ── the schema, from SDL or from an introspection result (§2.6) ──────────────

fn gql_schema(source cx.Node, opts cx.Node) !cx.Node {
	max_depth := gql_opt_bound(opts, 'max-schema-depth', gql_max_schema_depth, gql_e_schema_bomb)!
	max_nodes := gql_opt_bound(opts, 'max-schema-nodes', gql_max_schema_nodes, gql_e_schema_bomb)!
	if gql_is_string_scalar(source) {
		return gql_schema_from_sdl(gql_text(source), max_depth, max_nodes)
	}
	if source.is_map_node() {
		return gql_schema_from_introspection(source, max_depth, max_nodes)
	}
	return gql_fail(gql_e_schema, 'graphql: a schema is SDL text or a parsed introspection result')
}

fn gql_schema_from_sdl(src string, max_depth int, max_nodes int) !cx.Node {
	toks := gql_lex(src) or { return gql_fail(gql_e_schema, 'graphql: the SDL does not lex') }
	mut p := GqlParser{
		toks: toks
	}
	mut types := []cx.Node{}
	mut query_root := ''
	mut mutation_root := ''
	mut subscription_root := ''
	mut nodes := GqlCounter{}
	for p.peek().kind != 'eof' {
		t := p.peek()
		if t.kind == 'string' {
			// A leading description; carried by nothing here.
			p.next()
			continue
		}
		if t.kind != 'name' {
			return gql_fail(gql_e_schema, 'graphql: expected an SDL definition, found ${gql_tok_image(t)}')
		}
		p.next()
		match t.text {
			'schema' {
				p.expect_punct('{') or {
					return gql_fail(gql_e_schema, 'graphql: a schema definition opens with "{"')
				}
				for !p.at_punct('}') {
					if p.peek().kind == 'eof' {
						return gql_fail(gql_e_schema, 'graphql: an unterminated schema definition')
					}
					role := p.expect_name('a schema root operation') or {
						return gql_fail(gql_e_schema, 'graphql: a schema root is named')
					}
					p.expect_punct(':') or {
						return gql_fail(gql_e_schema, 'graphql: a schema root is "name: Type"')
					}
					tn := p.expect_name('a schema root type') or {
						return gql_fail(gql_e_schema, 'graphql: a schema root names a type')
					}
					match role {
						'query' { query_root = tn }
						'mutation' { mutation_root = tn }
						'subscription' { subscription_root = tn }
						else {}
					}
				}
				p.next()
			}
			'type', 'interface', 'input' {
				types << p.sdl_object(t.text, mut nodes, max_depth)!
			}
			'enum' {
				types << p.sdl_enum()!
				nodes.n++
			}
			'union' {
				types << p.sdl_union()!
				nodes.n++
			}
			'scalar' {
				name := p.expect_name('a scalar type name') or {
					return gql_fail(gql_e_schema, 'graphql: a scalar definition names a type')
				}
				p.sdl_skip_directives()!
				types << gql_el('type', [gql_attr('name', name), gql_attr_atom('kind', 'scalar')],
					[])
				nodes.n++
			}
			'directive', 'extend' {
				return gql_fail(gql_e_schema, 'graphql: "${t.text}" definitions are not read by this transform')
			}
			else {
				return gql_fail(gql_e_schema, 'graphql: "${t.text}" does not open an SDL definition')
			}
		}
		if nodes.n > max_nodes {
			return gql_fail(gql_e_schema_bomb, 'graphql: the schema is over the node bound ${max_nodes}')
		}
	}
	if types.len == 0 {
		return gql_fail(gql_e_schema, 'graphql: the SDL declares no type')
	}
	if query_root == '' {
		for t in types {
			if t.element().attr('name') == 'Query' {
				query_root = 'Query'
			}
		}
	}
	mut attrs := []cx.Attribute{}
	if query_root != '' {
		attrs << gql_attr('query', query_root)
	}
	if mutation_root != '' {
		attrs << gql_attr('mutation', mutation_root)
	}
	if subscription_root != '' {
		attrs << gql_attr('subscription', subscription_root)
	}
	return gql_el('schema', attrs, types)
}

fn (mut p GqlParser) sdl_object(keyword string, mut nodes GqlCounter, max_depth int) !cx.Node {
	name := p.expect_name('a type name') or {
		return gql_fail(gql_e_schema, 'graphql: a ${keyword} definition names a type')
	}
	kind := if keyword == 'input' { 'input-object' } else { keyword }
	mut attrs := [gql_attr('name', name), gql_attr_atom('kind', kind)]
	mut ifaces := []string{}
	if p.peek().kind == 'name' && p.peek().text == 'implements' {
		p.next()
		for {
			iface := p.expect_name('an implemented interface') or {
				return gql_fail(gql_e_schema, 'graphql: an implements clause names an interface')
			}
			ifaces << iface
			if p.at_punct('&') {
				p.next()
				continue
			}
			break
		}
	}
	if ifaces.len > 0 {
		attrs << gql_attr('implements', ifaces.join(' '))
	}
	p.sdl_skip_directives()!
	nodes.n++
	mut fields := []cx.Node{}
	if p.at_punct('{') {
		p.next()
		for !p.at_punct('}') {
			if p.peek().kind == 'eof' {
				return gql_fail(gql_e_schema, 'graphql: an unterminated ${keyword} definition')
			}
			if p.peek().kind == 'string' {
				p.next()
				continue
			}
			fname := p.expect_name('a field name') or {
				return gql_fail(gql_e_schema, 'graphql: a field is named')
			}
			mut fattrs := [gql_attr('name', fname)]
			mut args := []cx.Node{}
			if p.at_punct('(') {
				p.next()
				for !p.at_punct(')') {
					if p.peek().kind == 'eof' {
						return gql_fail(gql_e_schema, 'graphql: an unterminated argument list')
					}
					aname := p.expect_name('an argument name') or {
						return gql_fail(gql_e_schema, 'graphql: an argument is named')
					}
					p.expect_punct(':') or {
						return gql_fail(gql_e_schema, 'graphql: an argument is "name: Type"')
					}
					sp, nm, nullable, is_list := p.sdl_type_at(max_depth, 1)!
					mut aattrs := [gql_attr('name', aname), gql_attr('type', sp),
						gql_attr('named', nm), gql_attr_bool('null', nullable),
						gql_attr_bool('list', is_list)]
					if p.at_punct('=') {
						p.next()
						_ := p.parse_value('default') or {
							return gql_fail(gql_e_schema, 'graphql: an argument default is a value')
						}
						// the default's VALUE is not read by this transform;
						// only the fact that the argument carries one is.
						aattrs << gql_attr_bool('has-default', true)
					}
					aattrs << p.sdl_field_directives()!
					args << gql_el('arg', aattrs, [])
					nodes.n++
				}
				p.next()
			}
			p.expect_punct(':') or {
				return gql_fail(gql_e_schema, 'graphql: a field is "name: Type"')
			}
			sp, nm, nullable, is_list := p.sdl_type_at(max_depth, 1)!
			fattrs << gql_attr('type', sp)
			fattrs << gql_attr('named', nm)
			fattrs << gql_attr_bool('null', nullable)
			fattrs << gql_attr_bool('list', is_list)
			fattrs << p.sdl_field_directives()!
			fields << gql_el('field', fattrs, args)
			nodes.n++
		}
		p.next()
	}
	return gql_el('type', attrs, fields)
}

// sdl_field_directives reads the directives applied to a field, an argument
// or an enum member (GraphQL's `Directives[Const]`; cx-core-code#6). Only
// `@deprecated` is carried — as `deprecated=true` plus its `reason` as
// `deprecation-reason=` when one is given, the same two facts an introspection
// result's isDeprecated / deprecationReason carry (§2.6: one representation),
// which connector.md §3.11.9 maps to the field carried with its note. Any
// other directive is read and dropped: it states nothing the [schema] holds.
fn (mut p GqlParser) sdl_field_directives() ![]cx.Attribute {
	mut out := []cx.Attribute{}
	dirs := p.parse_directives() or {
		return gql_fail(gql_e_schema, 'graphql: a directive is "@name" with an optional argument list')
	}
	for d in dirs {
		del := d.element()
		if del.attr('name') != 'deprecated' {
			continue
		}
		out << gql_attr_bool('deprecated', true)
		for a in del.items {
			if a.is_element() && a.element().attr('name') == 'reason' {
				if r := gql_value_string(a) {
					out << gql_attr('deprecation-reason', r)
				}
			}
		}
	}
	return out
}

// sdl_skip_directives reads the directives applied to a type definition and
// drops them (they state nothing the [schema] holds).
fn (mut p GqlParser) sdl_skip_directives() ! {
	p.parse_directives() or {
		return gql_fail(gql_e_schema, 'graphql: a directive is "@name" with an optional argument list')
	}
}

// gql_value_string answers a parsed string literal's text (`[argument
// kind=:string value=…]`), none for any other kind.
fn gql_value_string(v cx.Node) ?string {
	if !v.is_element() {
		return none
	}
	el := v.element()
	if el.attr('kind') != 'string' {
		return none
	}
	for a in el.attrs {
		if a.name == 'value' && a.value.is_string() {
			return a.value.string_value()
		}
	}
	return none
}

fn (mut p GqlParser) sdl_type_at(max_depth int, depth int) !(string, string, bool, bool) {
	if depth > max_depth {
		return gql_fail(gql_e_schema_bomb, 'graphql: the type reference nests past the schema depth bound ${max_depth}')
	}
	mut spelling := ''
	mut named := ''
	mut is_list := false
	if p.at_punct('[') {
		p.next()
		inner, inner_named, _, _ := p.sdl_type_at(max_depth, depth + 1)!
		if !p.at_punct(']') {
			return gql_fail(gql_e_schema, 'graphql: an unterminated list type')
		}
		p.next()
		spelling = '[${inner}]'
		named = inner_named
		is_list = true
	} else {
		t := p.peek()
		if t.kind != 'name' {
			return gql_fail(gql_e_schema, 'graphql: expected a type name, found ${gql_tok_image(t)}')
		}
		p.next()
		spelling = t.text
		named = t.text
	}
	mut nullable := true
	if p.at_punct('!') {
		p.next()
		spelling += '!'
		nullable = false
	}
	return spelling, named, nullable, is_list
}

fn (mut p GqlParser) sdl_enum() !cx.Node {
	name := p.expect_name('an enum type name') or {
		return gql_fail(gql_e_schema, 'graphql: an enum definition names a type')
	}
	p.sdl_skip_directives()!
	mut members := []cx.Node{}
	if p.at_punct('{') {
		p.next()
		for !p.at_punct('}') {
			if p.peek().kind == 'eof' {
				return gql_fail(gql_e_schema, 'graphql: an unterminated enum definition')
			}
			if p.peek().kind == 'string' {
				p.next()
				continue
			}
			m := p.expect_name('an enum member') or {
				return gql_fail(gql_e_schema, 'graphql: an enum member is a Name')
			}
			mut mattrs := [gql_attr('name', m)]
			mattrs << p.sdl_field_directives()!
			members << gql_el('member', mattrs, [])
		}
		p.next()
	}
	return gql_el('type', [gql_attr('name', name), gql_attr_atom('kind', 'enum')], members)
}

fn (mut p GqlParser) sdl_union() !cx.Node {
	name := p.expect_name('a union type name') or {
		return gql_fail(gql_e_schema, 'graphql: a union definition names a type')
	}
	p.sdl_skip_directives()!
	mut members := []cx.Node{}
	if p.at_punct('=') {
		p.next()
		for {
			if p.at_punct('|') {
				p.next()
				continue
			}
			m := p.expect_name('a union member') or {
				return gql_fail(gql_e_schema, 'graphql: a union member is a type name')
			}
			members << gql_el('member', [gql_attr('name', m)], [])
			if p.at_punct('|') {
				continue
			}
			break
		}
	}
	return gql_el('type', [gql_attr('name', name), gql_attr_atom('kind', 'union')], members)
}

// gql_schema_from_introspection reads a parsed `__schema` result into the SAME
// [schema …] an SDL source answers: two sources, ONE representation, pinned by
// graphql-031 rather than left to the reader. A discovery document is exactly
// as untrusted as a response body, so the depth and node bounds apply here too
// (§5.1 class 5).
fn gql_schema_from_introspection(src cx.Node, max_depth int, max_nodes int) !cx.Node {
	mut root := cx.mk_null()
	if r := gql_map_get(src, '__schema') {
		root = r
	}
	if gql_is_null(root) {
		if d := gql_map_get(src, 'data') {
			if r2 := gql_map_get(d, '__schema') {
				root = r2
			}
		}
	}
	if gql_is_null(root) || !root.is_map_node() {
		return gql_fail(gql_e_schema, 'graphql: an introspection result carries a __schema member')
	}
	types_node := gql_map_get(root, 'types') or {
		return gql_fail(gql_e_schema, 'graphql: the __schema carries no types list')
	}
	list := gql_items(types_node) or {
		return gql_fail(gql_e_schema, 'graphql: the __schema types member is a list')
	}
	mut nodes := GqlCounter{}
	mut types := []cx.Node{}
	for t in list {
		types << gql_introspect_type(t, max_depth, mut nodes)!
		if nodes.n > max_nodes {
			return gql_fail(gql_e_schema_bomb, 'graphql: the schema is over the node bound ${max_nodes}')
		}
	}
	mut attrs := []cx.Attribute{}
	roles := [['query', 'queryType'], ['mutation', 'mutationType'],
		['subscription', 'subscriptionType']]
	for pair in roles {
		role := pair[0]
		key := pair[1]
		if rt := gql_map_get(root, key) {
			if n := gql_map_get(rt, 'name') {
				if gql_is_string_scalar(n) {
					attrs << gql_attr(role, gql_text(n))
				}
			}
		}
	}
	return gql_el('schema', attrs, types)
}

fn gql_introspect_type(t cx.Node, max_depth int, mut nodes GqlCounter) !cx.Node {
	if !t.is_map_node() {
		return gql_fail(gql_e_schema, 'graphql: an introspection type is an object')
	}
	name := gql_map_get(t, 'name') or {
		return gql_fail(gql_e_schema, 'graphql: an introspection type carries a name')
	}
	mut kind := 'type'
	if k := gql_map_get(t, 'kind') {
		kind = gql_introspect_kind(gql_text(k))
	}
	nodes.n++
	mut fields := []cx.Node{}
	mut raw_fields := []cx.Node{}
	if f := gql_map_get(t, 'fields') {
		raw_fields = gql_items(f) or { []cx.Node{} }
	}
	if f := gql_map_get(t, 'inputFields') {
		more := gql_items(f) or { []cx.Node{} }
		raw_fields << more
	}
	for f in raw_fields {
		fields << gql_introspect_field(f, max_depth, mut nodes)!
	}
	mut members := []cx.Node{}
	if e := gql_map_get(t, 'enumValues') {
		members_list := gql_items(e) or { []cx.Node{} }
		for m in members_list {
			if mn := gql_map_get(m, 'name') {
				members << gql_el('member', [gql_attr('name', gql_text(mn))], [])
				nodes.n++
			}
		}
	}
	mut items := fields.clone()
	items << members
	return gql_el('type', [gql_attr('name', gql_text(name)), gql_attr_atom('kind', kind)],
		items)
}

fn gql_introspect_kind(k string) string {
	return match k {
		'OBJECT' { 'type' }
		'INTERFACE' { 'interface' }
		'INPUT_OBJECT' { 'input-object' }
		'ENUM' { 'enum' }
		'UNION' { 'union' }
		'SCALAR' { 'scalar' }
		else { k.to_lower() }
	}
}

fn gql_introspect_field(f cx.Node, max_depth int, mut nodes GqlCounter) !cx.Node {
	if !f.is_map_node() {
		return gql_fail(gql_e_schema, 'graphql: an introspection field is an object')
	}
	name := gql_map_get(f, 'name') or {
		return gql_fail(gql_e_schema, 'graphql: an introspection field carries a name')
	}
	tref := gql_map_get(f, 'type') or {
		return gql_fail(gql_e_schema, 'graphql: an introspection field carries a type')
	}
	spelling, named, nullable, is_list := gql_type_ref(tref, max_depth, 1)!
	nodes.n++
	mut args := []cx.Node{}
	if a := gql_map_get(f, 'args') {
		arg_list := gql_items(a) or { []cx.Node{} }
		for one in arg_list {
			an := gql_map_get(one, 'name') or { continue }
			at := gql_map_get(one, 'type') or { continue }
			asp, anm, anull, alist := gql_type_ref(at, max_depth, 1)!
			args << gql_el('arg', [gql_attr('name', gql_text(an)), gql_attr('type', asp),
				gql_attr('named', anm), gql_attr_bool('null', anull),
				gql_attr_bool('list', alist)], [])
			nodes.n++
		}
	}
	mut fattrs := [gql_attr('name', gql_text(name)), gql_attr('type', spelling),
		gql_attr('named', named), gql_attr_bool('null', nullable),
		gql_attr_bool('list', is_list)]
	// isDeprecated / deprecationReason — the facts SDL's @deprecated states
	// (cx-core-code#6, §2.6: one representation).
	if dep := gql_map_get(f, 'isDeprecated') {
		if dep.is_scalar_node() && dep.scalar_value().is_bool() && dep.scalar_value().bool_value() {
			fattrs << gql_attr_bool('deprecated', true)
			if r := gql_map_get(f, 'deprecationReason') {
				if r.is_scalar_node() && r.scalar_value().is_string() {
					fattrs << gql_attr('deprecation-reason', r.scalar_value().string_value())
				}
			}
		}
	}
	return gql_el('field', fattrs, args)
}

// gql_type_ref walks the NON_NULL / LIST / named chain of an introspection type
// reference. The chain is where an introspection bomb lives, so the depth bound
// is measured here and refused rather than clamped (graphql-055).
fn gql_type_ref(t cx.Node, max_depth int, depth int) !(string, string, bool, bool) {
	if depth > max_depth {
		return gql_fail(gql_e_schema_bomb, 'graphql: the type reference nests past the schema depth bound ${max_depth}')
	}
	if !t.is_map_node() {
		return gql_fail(gql_e_schema, 'graphql: a type reference is an object')
	}
	kind := if k := gql_map_get(t, 'kind') { gql_text(k) } else { '' }
	match kind {
		'NON_NULL' {
			of := gql_map_get(t, 'ofType') or {
				return gql_fail(gql_e_schema, 'graphql: a NON_NULL type reference carries an ofType')
			}
			sp, nm, _, is_list := gql_type_ref(of, max_depth, depth + 1)!
			return sp + '!', nm, false, is_list
		}
		'LIST' {
			of := gql_map_get(t, 'ofType') or {
				return gql_fail(gql_e_schema, 'graphql: a LIST type reference carries an ofType')
			}
			sp, nm, _, _ := gql_type_ref(of, max_depth, depth + 1)!
			return '[${sp}]', nm, true, true
		}
		else {
			n := gql_map_get(t, 'name') or {
				return gql_fail(gql_e_schema, 'graphql: a named type reference carries a name')
			}
			return gql_text(n), gql_text(n), true, false
		}
	}
}

// ── validation, and it is TOTAL (§3.5) ───────────────────────────────────────

fn gql_validate(doc cx.Node, schema cx.Node) !cx.Node {
	if !schema.is_element() || schema.element_head().name != 'schema' {
		// "Validated against nothing" must not look like "valid" (I-6).
		return gql_fail(gql_e_schema, 'graphql: validate takes a [schema …] this module read')
	}
	sch := *schema.element()
	mut types := map[string]cx.Element{}
	for t in gql_children(sch, 'type') {
		types[t.attr('name')] = t
	}
	frags := gql_fragment_table(doc)
	mut violations := []cx.Node{}
	for op in gql_defs_named(doc, 'operation') {
		role := op.attr('kind')
		root_name := match role {
			'mutation' { sch.attr('mutation') }
			'subscription' { sch.attr('subscription') }
			else { sch.attr('query') }
		}
		if root_name == '' || root_name !in types {
			violations << gql_el('violation', [gql_attr_atom('reason', 'no-root-type'),
				gql_attr('operation', op.attr('name'))], [])
			continue
		}
		root_type := types[root_name] or { continue }
		gql_validate_set(op, root_type, types, frags, mut violations)
	}
	if violations.len == 0 {
		return gql_el('ok', [], [])
	}
	return gql_el('invalid', [], violations)
}

fn gql_validate_set(holder cx.Element, on cx.Element, types map[string]cx.Element, frags map[string]cx.Element, mut violations []cx.Node) {
	for item in holder.items {
		if !item.is_element() {
			continue
		}
		ie := *item.element()
		match ie.name {
			'field' {
				fname := ie.attr('name')
				if fname == '__typename' {
					continue
				}
				mut fd := cx.Element{}
				mut have := false
				for f in gql_children(on, 'field') {
					if f.attr('name') == fname {
						fd = f
						have = true
						break
					}
				}
				if !have {
					violations << gql_el('violation', [gql_attr('field', fname),
						gql_attr('on', on.attr('name'))], [])
					continue
				}
				gql_validate_arguments(ie, fd, on, mut violations)
				if gql_has_selection(ie) {
					child := types[fd.attr('named')] or { continue }
					gql_validate_set(ie, child, types, frags, mut violations)
				}
			}
			'inline-fragment' {
				cond := ie.attr('on')
				next := types[cond] or { on }
				gql_validate_set(ie, next, types, frags, mut violations)
			}
			'fragment-spread' {
				target := frags[ie.attr('name')] or {
					violations << gql_el('violation', [gql_attr('fragment', ie.attr('name')),
						gql_attr_atom('reason', 'undefined-fragment')], [])
					continue
				}
				cond := target.attr('on')
				next := types[cond] or { on }
				gql_validate_set(target, next, types, frags, mut violations)
			}
			else {}
		}
	}
}

// gql_validate_arguments reaches the ARGUMENTS and not only the fields: a
// String where the schema declares Int! is a violation naming the argument
// rather than the operation (graphql-034).
fn gql_validate_arguments(field cx.Element, decl cx.Element, on cx.Element, mut violations []cx.Node) {
	for a in gql_children(field, 'argument') {
		aname := a.attr('name')
		mut ad := cx.Element{}
		mut have := false
		for d in gql_children(decl, 'arg') {
			if d.attr('name') == aname {
				ad = d
				have = true
				break
			}
		}
		if !have {
			violations << gql_el('violation', [gql_attr('argument', aname),
				gql_attr('field', field.attr('name')), gql_attr('on', on.attr('name'))],
				[])
			continue
		}
		if a.attr('kind') == 'variable' {
			continue
		}
		if !gql_literal_fits(a, ad) {
			violations << gql_el('violation', [gql_attr('argument', aname),
				gql_attr('field', field.attr('name')), gql_attr('on', on.attr('name')),
				gql_attr('type', ad.attr('type'))], [])
		}
	}
}

fn gql_literal_fits(a cx.Element, decl cx.Element) bool {
	kind := a.attr('kind')
	named := decl.attr('named')
	nullable := gql_attr_true(decl, 'null')
	if kind == 'null' {
		return nullable
	}
	if gql_attr_true(decl, 'list') {
		// A single value coerces to a one-member list per the specification's
		// input coercion; a list literal is checked member by member.
		return true
	}
	return match named {
		'Int' { kind == 'int' }
		'Float' { kind == 'float' || kind == 'int' }
		'String' { kind == 'string' }
		'Boolean' { kind == 'bool' }
		'ID' { kind == 'string' || kind == 'int' }
		else { true }
	}
}

// ── the Relay connection (§2.5, §3.6) ────────────────────────────────────────

fn gql_connection(resp cx.Node, path string, opts cx.Node) !cx.Node {
	max_cursor := gql_opt_bound(opts, 'max-cursor', gql_max_cursor, gql_e_connection)!
	r := gql_response_el(resp)!
	d := gql_child(r, 'data') or {
		return gql_fail(gql_e_connection, 'graphql: the response carries no data to project a connection from')
	}
	if d.items.len == 0 || gql_is_null(d.items[0]) {
		return gql_fail(gql_e_connection, 'graphql: the response data is null')
	}
	mut cur := d.items[0]
	for seg in path.split('/') {
		if seg == '' {
			continue
		}
		cur = gql_map_get(cur, seg) or {
			return gql_fail(gql_e_connection, 'graphql: "${path}" names no member of the response data')
		}
	}
	if !cur.is_map_node() {
		return gql_fail(gql_e_connection, 'graphql: "${path}" does not name a connection object')
	}
	page_info := gql_map_get(cur, 'pageInfo') or {
		return gql_fail(gql_e_connection, 'graphql: the connection carries no pageInfo')
	}
	if !page_info.is_map_node() {
		// A connection whose pageInfo is a scalar is not a connection: refusing
		// beats a projection with two absent attributes, which a walk would
		// read as "stop" and truncate on.
		return gql_fail(gql_e_connection, 'graphql: the connection pageInfo is not an object')
	}
	mut has_next := false
	if h := gql_map_get(page_info, 'hasNextPage') {
		if !gql_is_bool_scalar(h) {
			return gql_fail(gql_e_connection, 'graphql: pageInfo.hasNextPage is a boolean')
		}
		has_next = gql_bool_of(h)
	}
	mut end_cursor := ''
	mut end_cursor_present := false
	if e := gql_map_get(page_info, 'endCursor') {
		if !gql_is_null(e) {
			if !gql_is_string_scalar(e) {
				return gql_fail(gql_e_connection, 'graphql: pageInfo.endCursor is a string')
			}
			end_cursor = gql_text(e)
			end_cursor_present = true
		}
	}
	if has_next && !end_cursor_present {
		// The server says there is more and hands back nothing to ask with:
		// continuing would loop and stopping would truncate silently.
		return gql_fail(gql_e_connection, 'graphql: pageInfo.hasNextPage is true with no endCursor to continue from')
	}
	if end_cursor.len > max_cursor {
		return gql_fail(gql_e_connection, 'graphql: the endCursor is ${end_cursor.len} bytes, over the cursor-length bound ${max_cursor}')
	}
	edges_node := gql_map_get(cur, 'edges') or {
		return gql_fail(gql_e_connection, 'graphql: the connection carries no edges list')
	}
	edges := gql_items(edges_node) or {
		return gql_fail(gql_e_connection, 'graphql: the connection edges member is a list')
	}
	mut nodes := []cx.Node{}
	for e in edges {
		if !e.is_map_node() {
			return gql_fail(gql_e_connection, 'graphql: a connection edge is an object')
		}
		if c := gql_map_get(e, 'cursor') {
			if !gql_is_null(c) && gql_text(c).len > max_cursor {
				return gql_fail(gql_e_connection, 'graphql: an edge cursor is over the cursor-length bound ${max_cursor}')
			}
		}
		node := gql_map_get(e, 'node') or {
			return gql_fail(gql_e_connection, 'graphql: a connection edge carries no node')
		}
		nodes << gql_node_element(node)
	}
	// hasNextPage false makes the continuation ABSENT whatever endCursor still
	// holds: a server that answers a cursor past the end is the ordinary case,
	// not an error.
	continuation := if has_next { end_cursor } else { '' }
	return gql_el('connection', [gql_attr_bool('has-next-page', has_next),
		gql_attr('end-cursor', end_cursor), gql_attr('continuation', continuation),
		gql_attr_bool('empty', edges.len == 0)], nodes)
}

// gql_node_element projects one edge's node: its SCALAR members become
// attributes (the projection a caller actually wants, with the edge wrapper
// gone) and its structured members stay children.
fn gql_node_element(n cx.Node) cx.Node {
	if !n.is_map_node() {
		return gql_el('node', [], [n])
	}
	mut attrs := []cx.Attribute{}
	mut items := []cx.Node{}
	for entry in n.map_entries() {
		if entry.is_decl() {
			continue
		}
		key := entry.key_str()
		v := entry.value
		if v.is_map_node() {
			inner := gql_node_element(v)
			mut inner_el := *inner.element()
			inner_el.name = key
			items << cx.mk_element(inner_el)
			continue
		}
		if list := gql_items(v) {
			mut members := []cx.Node{}
			for m in list {
				members << gql_node_element(m)
			}
			items << gql_el(key, [], members)
			continue
		}
		if gql_is_null(v) {
			attrs << cx.Attribute{
				name:  key
				value: cx.sv_null()
			}
			continue
		}
		if gql_is_bool_scalar(v) {
			attrs << gql_attr_bool(key, gql_bool_of(v))
			continue
		}
		if gql_is_int_scalar(v) {
			attrs << gql_attr_int(key, v.scalar_value().int_value())
			continue
		}
		attrs << gql_attr(key, gql_text(v))
	}
	return gql_el('node', attrs, items)
}

// ── the primitives ───────────────────────────────────────────────────────────

fn gql_arg(args []cx.Node, i int) cx.Node {
	if i < args.len {
		return args[i]
	}
	return cx.mk_null()
}

fn gql_parse_primitive(args []cx.Node) cx.Node {
	if args.len < 1 || !gql_is_string_scalar(args[0]) {
		return mk_err('cx-err:CXER${gql_e_parse}', 'graphql: parse takes document TEXT')
	}
	opts := gql_arg(args, 1)
	// Counted BEFORE the parse, so a hostile document costs one comparison
	// rather than a tree (§5, graphql-059).
	max_bytes := gql_opt_bound(opts, 'max-bytes', gql_max_bytes, gql_e_parse) or {
		return gql_err_of(err)
	}
	max_ops := gql_opt_bound(opts, 'max-operations', gql_max_operations, gql_e_document) or {
		return gql_err_of(err)
	}
	src := gql_text(args[0])
	if src.len > max_bytes {
		return mk_err('cx-err:CXER${gql_e_parse}', 'graphql: the document is ${src.len} bytes, over the document byte bound ${max_bytes}')
	}
	return gql_parse_document(src, max_ops) or { gql_err_of(err) }
}

fn gql_emit_primitive(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${gql_e_parse}', 'graphql: emit takes a document')
	}
	return gql_str(gql_emit_document(args[0]) or { return gql_err_of(err) })
}

fn gql_cost_primitive(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${gql_e_parse}', 'graphql: cost takes a document')
	}
	c := gql_measure(args[0]) or { return gql_err_of(err) }
	return gql_el('cost', [gql_attr_int('depth', i64(c.depth)), gql_attr_int('aliases', i64(c.aliases)),
		gql_attr_int('fields', i64(c.fields)), gql_attr_int('nodes', i64(c.nodes)),
		gql_attr_int('operations', i64(c.operations))], [])
}

fn gql_bound_primitive(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${gql_e_parse}', 'graphql: bound takes a document')
	}
	bounds := gql_arg(args, 1)
	max_depth := gql_opt_bound(bounds, 'max-depth', gql_max_depth, gql_e_depth) or {
		return gql_err_of(err)
	}
	max_aliases := gql_opt_bound(bounds, 'max-aliases', gql_max_aliases, gql_e_alias) or {
		return gql_err_of(err)
	}
	max_fields := gql_opt_bound(bounds, 'max-fields', gql_max_fields, gql_e_cost) or {
		return gql_err_of(err)
	}
	c := gql_measure(args[0]) or { return gql_err_of(err) }
	if c.depth > max_depth {
		return mk_err('cx-err:CXER${gql_e_depth}', 'graphql: the selection depth ${c.depth} is over the depth bound ${max_depth}')
	}
	if c.set_aliases > max_aliases {
		return mk_err('cx-err:CXER${gql_e_alias}', 'graphql: ${c.set_aliases} aliases in one selection set is over the alias bound ${max_aliases}')
	}
	if c.fields > max_fields {
		return mk_err('cx-err:CXER${gql_e_cost}', 'graphql: ${c.fields} fields after fragment expansion is over the field bound ${max_fields}')
	}
	return gql_el('ok', [], [])
}

fn gql_request_primitive(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${gql_e_parse}', 'graphql: request takes a document')
	}
	return gql_request(args[0], gql_arg(args, 1), gql_arg(args, 2)) or { gql_err_of(err) }
}

fn gql_response_primitive(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${gql_e_response}', 'graphql: response takes a parsed body')
	}
	return gql_response(args[0]) or { gql_err_of(err) }
}

fn gql_schema_primitive(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${gql_e_schema}', 'graphql: schema takes SDL text or an introspection result')
	}
	return gql_schema(args[0], gql_arg(args, 1)) or { gql_err_of(err) }
}

fn gql_validate_primitive(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER${gql_e_schema}', 'graphql: validate takes a document and a schema')
	}
	return gql_validate(args[0], args[1]) or { gql_err_of(err) }
}

fn gql_connection_primitive(args []cx.Node) cx.Node {
	if args.len < 2 || !gql_is_string_scalar(args[1]) {
		return mk_err('cx-err:CXER${gql_e_connection}', 'graphql: connection takes a response and the PATH that names the connection inside data')
	}
	return gql_connection(args[0], gql_text(args[1]), gql_arg(args, 2)) or { gql_err_of(err) }
}

// gql_opt_keys answers each def's closed options key set — graphql.md
// §4.3's table per def, plus every key the def's code reads (`request`'s
// `operation-name`, §3.3) — README §4.1; cx-private#1812 gap-172, RULED:
// GAPS-1. `request`'s `$args` is the operation's VARIABLES (§2.2, I-2) —
// the caller's own data, checked against the declared variables (CXER6502)
// and never closed here. `cost` admits §4.3's three bounds though it reads
// none of them.
fn gql_opt_keys(name string) []string {
	return match name {
		'graphql-parse' { ['max-bytes', 'max-operations'] }
		'graphql-schema' { ['max-schema-depth', 'max-schema-nodes'] }
		'graphql-request' { ['operation-name'] }
		'graphql-cost', 'graphql-bound' { ['max-depth', 'max-aliases', 'max-fields'] }
		'graphql-connection' { ['max-cursor'] }
		else { []string{} }
	}
}

// gql_opt_idx answers the index of a def's options map, or -1 when the def
// takes none.
fn gql_opt_idx(name string) int {
	return match name {
		'graphql-parse', 'graphql-schema', 'graphql-cost', 'graphql-bound' { 1 }
		'graphql-request', 'graphql-connection' { 2 }
		else { -1 }
	}
}

// graphql_stdlib_builtin — the env-free dispatch entry. Every name is pure.
fn graphql_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	oi := gql_opt_idx(name)
	if oi >= 0 && args.len > oi {
		short := name.all_after('graphql-')
		if e := opts_refuse_unknown_map_only('[\$graphql:${short}]', 'cx-err:CXER0100', args[oi], gql_opt_keys(name)) {
			return e
		}
	}
	return match name {
		'graphql-parse' { gql_parse_primitive(args) }
		'graphql-emit' { gql_emit_primitive(args) }
		'graphql-schema' { gql_schema_primitive(args) }
		'graphql-request' { gql_request_primitive(args) }
		'graphql-response' { gql_response_primitive(args) }
		'graphql-outcome' { gql_outcome(gql_arg(args, 0)) or { gql_err_of(err) } }
		'graphql-errors' { gql_errors(gql_arg(args, 0)) or { gql_err_of(err) } }
		'graphql-error-code' { gql_error_code(gql_arg(args, 0)) or { gql_err_of(err) } }
		'graphql-cost' { gql_cost_primitive(args) }
		'graphql-bound' { gql_bound_primitive(args) }
		'graphql-validate' { gql_validate_primitive(args) }
		'graphql-connection' { gql_connection_primitive(args) }
		else { none }
	}
}
