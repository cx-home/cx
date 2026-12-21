module cx

import strconv

// ── XML Parser ────────────────────────────────────────────────────────────────
// Parses XML to the same AST as the CX parser.

pub fn parse_xml(src0 string) !Document {
	src := codec_text_boundary("XML", src0)!
	if src.contains('\n---\n') {
		return error('use parse_xml_stream for multi-doc XML input')
	}
	mut p := new_xml_parser(src)
	return p.parse_xml_document()
}

pub fn parse_xml_stream(src0 string) ![]Document {
	src := codec_text_boundary("XML", src0)!
	parts := src.split('\n---\n')
	mut docs := []Document{}
	for part in parts {
		trimmed := part.trim_space()
		if trimmed.len == 0 { continue }
		mut p := new_xml_parser(trimmed)
		doc := p.parse_xml_document()!
		docs << doc
	}
	return docs
}

pub fn parse_xml_cx(src0 string) !ParseResult {
	src := codec_text_boundary("XML", src0)!
	if src.contains('\n---\n') {
		docs := parse_xml_stream(src)!
		return ParseResult{ multi: docs, is_multi: true }
	}
	mut p := new_xml_parser(src)
	doc := p.parse_xml_document()!
	return ParseResult{ single: doc, is_multi: false }
}

// XmlParseOpts is the xml reader's policy set — the parse half of the codec
// opts surface (codec.md §3.2, RULED: TF-3). The ZERO VALUE is the default
// lane, so every existing entry point keeps its behavior exactly and
// `parse-with-opts SRC {}` is `parse SRC`.
pub struct XmlParseOpts {
pub:
	// W-6 (owner-ruled 2026-08-05) strips layout whitespace at import — right
	// for the data documents that dominate this lane, and wrong for
	// document-oriented mixed content, where XML has no *ignorable* whitespace
	// unless a schema declares it (audit F6). This is that consumer's opt-in:
	// an EXPLICIT signal from the caller, never a guess by the reader.
	preserve_ws bool
	// Custom entity references are preserved as EntityRefNodes by default —
	// entity NON-expansion is the deliberate policy (limits.md §3) and is why
	// this reader is structurally immune to the billion-laughs class. With
	// this set, an undeclared reference in element text is a parse error
	// instead, which is already what the ATTRIBUTE lane does (#1107).
	refuse_custom_entities bool
}

// parse_xml_cx_opts is parse_xml_cx under an explicit policy.
pub fn parse_xml_cx_opts(src0 string, opts XmlParseOpts) !ParseResult {
	src := codec_text_boundary('XML', src0)!
	if src.contains('\n---\n') {
		mut docs := []Document{}
		for part in src.split('\n---\n') {
			trimmed := part.trim_space()
			if trimmed.len == 0 { continue }
			mut sp := new_xml_parser_opts(trimmed, opts)
			docs << sp.parse_xml_document()!
		}
		return ParseResult{ multi: docs, is_multi: true }
	}
	mut p := new_xml_parser_opts(src, opts)
	doc := p.parse_xml_document()!
	return ParseResult{ single: doc, is_multi: false }
}

struct XmlParser {
mut:
	src   []u8
	pos   int
	line  int
	col   int
	depth int // #1106: element-nesting guard — the ruled limits.md §2 bound
	opts  XmlParseOpts // TF-3: the parse policy (zero value = the default lane)
	// ws_preserve is the EFFECTIVE whitespace policy at the current point in
	// the document: the TF-3 opt, as overridden by any enclosing `xml:space`
	// (TF-4). Two signals, one state — so every site that asks "is layout
	// whitespace a value here?" asks ONE question.
	ws_preserve bool
}

fn new_xml_parser(src string) XmlParser {
	return XmlParser{ src: src.bytes(), pos: 0, line: 1, col: 1 }
}

// new_xml_parser_opts is new_xml_parser under an explicit parse policy (TF-3).
fn new_xml_parser_opts(src string, opts XmlParseOpts) XmlParser {
	return XmlParser{ src: src.bytes(), pos: 0, line: 1, col: 1, opts: opts, ws_preserve: opts.preserve_ws }
}

fn (p &XmlParser) at_end() bool { return p.pos >= p.src.len }

fn (p &XmlParser) peek() u8 {
	if p.pos < p.src.len { return p.src[p.pos] }
	return 0
}

fn (mut p XmlParser) advance() {
	if p.pos >= p.src.len { return }
	b := p.src[p.pos]
	p.pos++
	if b == `\n` { p.line++; p.col = 1 } else { p.col++ }
}

fn (mut p XmlParser) skip_ws() {
	for !p.at_end() && is_ws(p.peek()) { p.advance() }
}

// refuse is the ONE refusal shape for this reader (#1105, mirroring the TOML
// reader's): code + named class + position. conversions.md §6.1 — a
// data-ingestion surface never guesses at input it cannot read.
//
// #1120 (audit F13): it is now the ONLY one. A bare position-prefixed `err`
// lived beside it for the errors that predate #1105, so the SAME reader
// answered `cx-err:CXER0100 PARSE_ERROR: XML — 1:5: …` for a truncation and
// `1:10: end tag mismatch…` — no code, no class — for a mismatched end tag.
// A caller cannot dispatch on a class that only some refusals carry, and a
// reader that is inconsistent with ITSELF is the hardest kind to write against.
fn (p &XmlParser) refuse(what string) string {
	return 'cx-err:CXER0100 PARSE_ERROR: XML — ${p.line}:${p.col}: ${what}'
}

// refuse_at is `refuse` for a fault whose position is NOT the cursor: the
// reader has already consumed the offending construct by the time it can
// judge it (#1104 — a duplicate attribute is only knowable after its value
// has been read, and pointing at the value's closing quote would name the
// wrong token). Same ONE shape, an explicitly carried position.
fn (p &XmlParser) refuse_at(line int, col int, what string) string {
	return 'cx-err:CXER0100 PARSE_ERROR: XML — ${line}:${col}: ${what}'
}

// xml_predefined_entity resolves the five XML 1.0 §4.6 predefined entities.
// These are characters by definition (not declarations), so both the text
// and attribute lanes decode them at parse (#1107).
fn xml_predefined_entity(name string) ?u8 {
	return match name {
		'amp' { u8(`&`) }
		'lt' { u8(`<`) }
		'gt' { u8(`>`) }
		'quot' { u8(`"`) }
		'apos' { u8(`'`) }
		else { none }
	}
}

// xml_normalize_attr_value applies XML 1.0 §3.3.3 attribute-value
// normalization (#1107, audit F4): character references and the predefined
// entities decode to their characters; literal whitespace (TAB / LF / CR,
// with CRLF first line-end-normalized per §2.11) becomes one space each —
// whitespace arriving via a character reference is exempt and survives
// verbatim. A `&` that does not form a decodable reference REFUSES: an
// undeclared entity is ill-formed, and this reader never expands entity
// declarations (limits.md §3 — the structural billion-laughs immunity).
fn xml_normalize_attr_value(raw string) !string {
	mut out := []u8{cap: raw.len}
	mut i := 0
	for i < raw.len {
		b := raw[i]
		if b == `\r` {
			out << ` `
			i += if i + 1 < raw.len && raw[i + 1] == `\n` { 2 } else { 1 }
			continue
		}
		if b == `\n` || b == `\t` {
			out << ` `
			i++
			continue
		}
		if b != `&` {
			out << b
			i++
			continue
		}
		mut j := i + 1
		for j < raw.len && raw[j] != `;` && j - i <= 34 {
			j++
		}
		if j >= raw.len || raw[j] != `;` || j == i + 1 {
			return error('bare `&` in attribute value (spell it &amp;)')
		}
		ref := raw[i + 1..j]
		if ref[0] == `#` {
			cp := if ref.len > 2 && (ref[1] == `x` || ref[1] == `X`) {
				u32(strconv.parse_int(ref[2..], 16, 64) or {
					return error('malformed character reference &${ref};')
				})
			} else if ref.len > 1 {
				u32(strconv.parse_int(ref[1..], 10, 64) or {
					return error('malformed character reference &${ref};')
				})
			} else {
				return error('malformed character reference &${ref};')
			}
			out << rune_to_utf8(cp).bytes()
		} else if ch := xml_predefined_entity(ref) {
			out << ch
		} else {
			return error('undeclared entity &${ref}; in attribute value (this reader never expands entity declarations)')
		}
		i = j + 1
	}
	return out.bytestr()
}

fn (mut p XmlParser) parse_xml_document() !Document {
	mut prolog := []Node{}
	mut doctype := ?DoctypeDecl(none)
	mut elements := []Node{}

	for {
		p.skip_ws()
		if p.at_end() { break }
		b := p.peek()
		if b == `<` {
			p.advance()
			b2 := p.peek()
			if b2 == `?` {
				// PI or XML decl
				p.advance()
				n := p.parse_xml_pi()!
				if is_prolog_node_type(n) { prolog << n } else { elements << n }
			} else if b2 == `!` {
				p.advance()
				if p.peek() == `-` {
					// comment
					n := p.parse_xml_comment()!
					if elements.len == 0 { prolog << n } else { elements << n }
				} else if p.peek() == `[` {
					// CDATA or conditional
					elements << p.parse_xml_cdata()!
				} else {
					// DOCTYPE or other decl
					kw := p.xml_read_name()!
					if kw == 'DOCTYPE' {
						dt := p.parse_xml_doctype()!
						doctype = dt
					} else if kw == 'ENTITY' {
						elements << p.parse_xml_entity_decl()!
					} else {
						// skip unknown decl
						for !p.at_end() && p.peek() != `>` { p.advance() }
						if !p.at_end() { p.advance() }
					}
				}
			} else if b2 == `/` {
				// End tag — error at document level
				return error(p.refuse('unexpected end tag at document level'))
			} else {
				// Element — #919: the §2.1 collection carriers decode at the
				// DOCUMENT ROOT exactly as they decode in child position
				// (a top-level `{…}`/`[…]`/`(…)` document emits a root
				// <cx:map>/<cx:arr>/<cx:seq>, and the round-trip lane must
				// invert it; only child carriers decoded before this).
				n := p.parse_xml_element()!
				elements << xml_decode_collection_carrier(n)!
			}
		} else if b == `&` {
			n := p.parse_xml_ref()!
			elements << n
		} else {
			// #1105: skip_ws already ran at the loop top, so this byte is
			// NON-whitespace character data at document level — ill-formed
			// (XML 1.0 §2.1). The old loop advanced over it byte-by-byte,
			// which parsed arbitrary garbage as an empty document at RC=0.
			return error(p.refuse('character data at document level (expected an element)'))
		}
	}

	// #1105: a document with no root element is not an XML document — this
	// also refuses empty and whitespace-only input, which used to yield an
	// empty Document at RC=0.
	if elements.len == 0 {
		return error(p.refuse('no root element'))
	}

	mut doc := Document{ prolog: prolog, doctype: doctype, elements: elements }
	resolve_namespaces(mut doc)
	validate_reserved_ns_bindings(doc)!
	// #1109 (audit F8): attributes are NO LONGER promoted to references by
	// value collision (mark_ref_attrs, deleted with this change).
	// The old posture — "any attribute whose value matches a known ID becomes
	// a reference" — was documented in this file as conservative and was the
	// opposite: `<r><a xml:id="x7">t</a><b color="x7"/></r>` turned `color`'s
	// plain string into a typed reference because an unrelated element used
	// that id. Documents carrying id-shaped codes (SKUs, hex tokens,
	// correlation ids) silently changed attribute KIND, and a downstream
	// string match or `[?match]` stopped holding.
	//
	// conversions.md §1.1 specifies XML's IDREF side as "attr="id-1" with
	// XSD-typed IDREF attribute" — a schema CX does not carry in band — so
	// without a declaration there is nothing to promote FROM. The CX→XML→CX
	// round trip is not lost to this: the emitter now DECLARES a reference in
	// the `cx:attr-types` sidecar (`name=ref`, the same spelling the JSON /
	// YAML lossless envelope already uses), and apply_xml_attr_types honors
	// it. Declared, not guessed.
	resolve_ids(doc)!
	return doc
}

// apply_xml_attr_types re-types XML-imported attributes (D3). An entry in
// the `cx:attr-types` sidecar (`name=type`) is authoritative: the value is
// coerced to that type (a `string` entry pins the value to string, blocking
// auto-typing). Every other attribute is auto-typed from its bare lexical
// form — int / float / bool / null / date / datetime — exactly mirroring the
// CX-side attribute auto-typer, so `cx_to_xml → xml_to_cx` round-trips.
// Atom-shaped values are never auto-detected here; atoms arrive only via the
// sidecar (their XML value is the bare name, with no `:` sigil).
fn apply_xml_attr_types(mut attrs []Attribute, spec string) {
	mut typemap := map[string]string{}
	if spec.len > 0 {
		for pair in spec.split(' ') {
			if pair.len == 0 {
				continue
			}
			eq := pair.index('=') or { continue }
			typemap[pair[..eq]] = pair[eq + 1..]
		}
	}
	for mut a in attrs {
		if t := typemap[a.name] {
			if t == 'ref' {
				// #1109: the `ref` pseudo-type — the DECLARED half of what
				// mark_ref_attrs used to guess. The value stays the bare id;
				// only the reference bit is set. Same spelling as the JSON /
				// YAML lossless envelope's `$attr-types` (parser_lossless.v).
				a.is_ref = true
				continue
			}
			if t == 'string' {
				// Explicit string — leave the raw value, no annotation.
				a.set_data_type(none)
			} else {
				a.value = scalar_value_from_str(a.str_value(), t)
				a.set_data_type(t)
			}
			continue
		}
		if sc := try_autotype(a.str_value()) {
			if sc.data_type != .atom_type {
				a.value = sc.value
				a.set_data_type(scalar_type_name(sc.data_type))
			}
		}
	}
}

fn (mut p XmlParser) parse_xml_pi() !Node {
	name := p.xml_read_name()!
	p.skip_ws()
	mut data := []u8{}
	for !p.at_end() {
		b := p.peek()
		if b == `?` {
			p.advance()
			if p.peek() == `>` { p.advance(); break }
			data << `?`
		} else {
			data << b
			p.advance()
		}
	}
	data_str := data.bytestr().trim_space()
	if name == 'xml' {
		// parse XML declaration attributes
		mut attrs := []Attribute{}
		mut ap := new_xml_parser(data_str)
		for {
			ap.skip_ws()
			if ap.at_end() { break }
			aname := ap.xml_read_name() or { break }
			ap.skip_ws()
			ap.xml_expect(`=`) or { break }
			ap.skip_ws()
			aval := ap.xml_read_quoted() or { break }
			attrs << Attribute{ name: aname, value: sv_of(aval) }
		}
		version := find_attr_value(attrs, 'version') or { '1.0' }
		encoding := find_attr_value(attrs, 'encoding')
		standalone := find_attr_value(attrs, 'standalone')
		return mk_xml_decl_node(XMLDeclNode{ version: version, encoding: encoding, standalone: standalone })
	}
	if name == 'cx' {
		mut attrs := []Attribute{}
		mut ap := new_xml_parser(data_str)
		for {
			ap.skip_ws()
			if ap.at_end() { break }
			aname := ap.xml_read_name() or { break }
			ap.skip_ws()
			ap.xml_expect(`=`) or { break }
			ap.skip_ws()
			aval := ap.xml_read_quoted() or { break }
			attrs << Attribute{ name: aname, value: sv_of(aval) }
		}
		return mk_cx_directive_node(CXDirectiveNode{ attrs: attrs })
	}
	d := if data_str.len == 0 { ?string(none) } else { ?string(data_str) }
	return mk_pi_node(PINode{ target: name, data: d })
}

fn (mut p XmlParser) parse_xml_comment() !Node {
	// <!-- ... -->
	p.advance() // '-'
	p.advance() // '-'
	mut val := []u8{}
	for !p.at_end() {
		b := p.peek()
		if b == `-` {
			p.advance()
			if p.peek() == `-` {
				p.advance()
				if p.peek() == `>` { p.advance(); break }
				val << `-`; val << `-`
			} else {
				val << `-`
			}
		} else {
			val << b
			p.advance()
		}
	}
	return mk_comment_node(CommentNode{ value: val.bytestr() })
}

fn (mut p XmlParser) parse_xml_cdata() !Node {
	// <![CDATA[...]]>
	p.advance() // '['
	// read CDATA keyword
	for !p.at_end() && p.peek() != `[` { p.advance() }
	if !p.at_end() { p.advance() } // consume '['
	mut val := []u8{}
	for !p.at_end() {
		b := p.peek()
		if b == `]` {
			p.advance()
			if p.peek() == `]` {
				p.advance()
				if p.peek() == `>` { p.advance(); break }
				val << `]`; val << `]`
			} else {
				val << `]`
			}
		} else {
			val << b
			p.advance()
		}
	}
	return mk_raw_text_node(RawTextNode{ value: val.bytestr() })
}

fn (mut p XmlParser) parse_xml_doctype() !DoctypeDecl {
	p.skip_ws()
	name := p.xml_read_name()!
	p.skip_ws()
	mut ext := ?ExternalID(none)
	b := p.peek()
	if b == `S` || b == `P` {
		ext = p.parse_xml_external_id()
	}
	p.skip_ws()
	mut int_subset := []Node{}
	if !p.at_end() && p.peek() == `[` {
		p.advance()
		for {
			p.skip_ws()
			if p.at_end() { break }
			b2 := p.peek()
			if b2 == `]` { p.advance(); break }
			if b2 == `<` {
				p.advance()
				if p.peek() == `!` {
					p.advance()
					kw := p.xml_read_name() or { break }
					match kw {
						'ENTITY' { int_subset << p.parse_xml_entity_decl()! }
						'ELEMENT' {
							p.skip_ws()
							ename := p.xml_read_name() or { '' }
							p.skip_ws()
							mut spec := []u8{}
							for !p.at_end() && p.peek() != `>` { spec << p.peek(); p.advance() }
							p.advance() // '>'
							int_subset << mk_element_decl_node(ElementDeclNode{ name: ename, contentspec: spec.bytestr().trim_space() })
						}
						else {
							for !p.at_end() && p.peek() != `>` { p.advance() }
							if !p.at_end() { p.advance() }
						}
					}
				} else {
					for !p.at_end() && p.peek() != `>` { p.advance() }
					if !p.at_end() { p.advance() }
				}
			} else if b2 == `%` {
				// PEReference `%name;` as a DeclSep — preserve it as an
				// opaque PEReferenceNode (previously dropped char-by-char).
				p.advance() // consume '%'
				mut nm := []u8{}
				for !p.at_end() && p.peek() != `;` && p.peek() != `]` && !is_ws(p.peek()) {
					nm << p.peek()
					p.advance()
				}
				if !p.at_end() && p.peek() == `;` { p.advance() }
				int_subset << mk_pe_reference_node(PEReferenceNode{ name: nm.bytestr() })
			} else {
				p.advance()
			}
		}
	}
	p.skip_ws()
	if !p.at_end() && p.peek() == `>` { p.advance() }
	return DoctypeDecl{ name: name, external_id: ext, int_subset: int_subset }
}

fn (mut p XmlParser) parse_xml_external_id() ?ExternalID {
	if p.pos + 6 <= p.src.len && p.src[p.pos..p.pos+6] == 'SYSTEM'.bytes() {
		p.pos += 6; p.col += 6
		p.skip_ws()
		system := p.xml_read_quoted() or { return none }
		return ExternalID{ system: system }
	}
	if p.pos + 6 <= p.src.len && p.src[p.pos..p.pos+6] == 'PUBLIC'.bytes() {
		p.pos += 6; p.col += 6
		p.skip_ws()
		public := p.xml_read_quoted() or { return none }
		p.skip_ws()
		if !p.at_end() && (p.peek() == `"` || p.peek() == `'`) {
			system := p.xml_read_quoted() or { return ExternalID{ public: public } }
			return ExternalID{ public: public, system: system }
		}
		return ExternalID{ public: public }
	}
	return none
}

fn (mut p XmlParser) parse_xml_entity_decl() !Node {
	p.skip_ws()
	mut kind := EntityKind.ge
	if !p.at_end() && p.peek() == `%` {
		p.advance(); p.skip_ws()
		kind = EntityKind.pe
	}
	name := p.xml_read_name()!
	p.skip_ws()
	b := p.peek()
	def := if b == `S` || b == `P` {
		ext := p.parse_xml_external_id() or { return error(p.refuse('expected external ID')) }
		p.skip_ws()
		mut ndata := ?string(none)
		if p.pos + 5 <= p.src.len && p.src[p.pos..p.pos+5] == 'NDATA'.bytes() {
			p.pos += 5; p.col += 5; p.skip_ws()
			nd := p.xml_read_name()!
			ndata = nd
		}
		EntityDef(ExternalEntityDef{ external_id: ext, ndata: ndata })
	} else {
		val := p.xml_read_quoted()!
		EntityDef(val)
	}
	p.skip_ws()
	if !p.at_end() && p.peek() == `>` { p.advance() }
	return mk_entity_decl_node(EntityDeclNode{ kind: kind, name: name, def: def })
}

// xml_cx_scalar_node builds a typed ScalarNode from a `<cx:TYPE>` carrier's
// local type name + decoded text content (the inverse of emit_xml_cx_typed_item).
// atom / null / string are handled directly; every other (auto-recoverable)
// type name routes through coerce_scalar, which reconstructs the value.
fn xml_cx_scalar_node(local string, text string) !Node {
	match local {
		'null' {
			return mk_null()
		}
		'atom' {
			// RULED: 1575-a: a name [L40] cannot spell is never minted as an
			// atom (it has no readable rendering); it stays the text it is.
			return mk_atom(text) or { mk_string(text) }
		}
		'string' {
			return mk_string(text)
		}
		'duration' {
			// The XML body is the ISO 8601 image; parse it back to the canonical
			// CX duration form ([L25]). Text that is not one refuses (cx-core-data#88;
			// parser-rules-for-cx-meaning line 67: parse_T fail ⇒ CXER0290) — it
			// used to ride verbatim as a duration.
			cx_form := iso_to_duration_cx(text) or {
				return error('cannot coerce `${text}` to duration — an ISO 8601 duration required (cx-err:CXER0290)')
			}
			return mk_scalar(.duration_type, sv_of(cx_form))
		}
		'period' {
			cx_form := iso_to_period_cx(text) or {
				return error('cannot coerce `${text}` to period — an ISO 8601 period required (cx-err:CXER0290)')
			}
			return mk_scalar(.period_type, sv_of(cx_form))
		}
		else {
			// the checked core (coerce_scalar_strict), as a `::T` ascription in CX
			// text: `<cx:int>abc</cx:int>` was 0 at rc 0 (cx-core-data#88)
			return mk_scalar_node(coerce_scalar_strict(local, text)!)
		}
	}
}

// xml_unescape_text reverses xml_escape_text (the three predefined entities the
// emitter writes). Applied to `<cx:TYPE>` text content on decode.
fn xml_unescape_text(s string) string {
	if !s.contains('&') {
		return s
	}
	return s.replace('&lt;', '<').replace('&gt;', '>').replace('&amp;', '&')
}

fn (mut p XmlParser) parse_xml_element() !Node {
	// #1106 (audit F3): the codec parsers carry the SAME ruled nesting guard
	// as the cx text parser (limits.md §2 row 1) — before this a ~10k-deep
	// document was a stack-overflow SIGSEGV, not a parse error.
	p.depth++
	defer { p.depth-- }
	if p.depth > max_recursion_depth {
		return error(p.refuse('element nesting exceeds limit (${max_recursion_depth})'))
	}
	name := p.xml_read_name()!
	mut cx_anchor := ?string(none)
	mut cx_merge := ?string(none)
	mut cx_type := ?string(none)
	mut cx_id := ?string(none)
	mut cx_body_ref := ?string(none)
	mut cx_attr_types := ''
	mut cx_cols := ''
	mut attrs := []Attribute{}
	// #1104: XML 1.0 §3.1 `WFC: Unique Att Spec` — "No attribute name may
	// appear more than once in the same start-tag or empty-element tag."
	// This is a WELL-FORMEDNESS constraint, so a conforming processor reports
	// a FATAL error; the reader used to keep both bindings, which left two
	// consumers of one document free to disagree about the attribute's value
	// depending on how they iterate (and is the substrate the duplicate-`ID`
	// signature-wrapping class is built on — #1091's S-8).
	//
	// Uniqueness is per attribute NAME as written, which is the whole of
	// §3.1. EXPANDED-name duplicates (`xmlns:a="u" xmlns:b="u" a:x="1"
	// b:x="2"`) are a Namespaces-in-XML constraint, not an XML 1.0 one, and
	// are NOT judged here: this reader resolves namespaces in a post-parse
	// pass (resolve_namespaces), so the literal-name rule is the one that
	// belongs at this position. The boundary is stated in the fixture block.
	//
	// The set covers the RESERVED names too (`cx:type`, `xml:id`, …): they are
	// consumed into fields below rather than pushed onto `attrs`, so a
	// `find_attr_value` scan could never have caught a repeat of one.
	mut seen_attr_names := map[string]bool{}

	// Read attributes
	for {
		p.skip_ws()
		if p.at_end() { break }
		b := p.peek()
		if b == `>` || b == `/` { break }
		aname_line := p.line
		aname_col := p.col
		aname := p.xml_read_name() or { break }
		if aname in seen_attr_names {
			return error(p.refuse_at(aname_line, aname_col,
				'duplicate attribute `${aname}` on <${name}> (XML 1.0 §3.1 WFC: Unique Att Spec — an attribute name may appear at most once per tag)'))
		}
		seen_attr_names[aname] = true
		p.skip_ws()
		p.xml_expect(`=`) or { break }
		p.skip_ws()
		aval_raw := p.xml_read_quoted() or { break }
		// #1107: XML 1.0 §3.3.3 attribute-value normalization at parse.
		aval := xml_normalize_attr_value(aval_raw) or {
			return error(p.refuse('${err.msg()} (attribute `${aname}`)'))
		}

		if aname == 'cx:anchor' { cx_anchor = aval }
		else if aname == 'cx:merge' { cx_merge = aval }
		else if aname == 'cx:type' { cx_type = aval }
		else if aname == 'cx:attr-types' {
			// D3: reserved per-attribute type sidecar. Consumed here;
			// applied to the sibling attributes in a post-pass below so it
			// works regardless of source ordering.
			cx_attr_types = aval
		}
		else if aname == 'cx:cols' {
			// #413: reserved `[table]`-block column sidecar (conversions.md
			// §2.1). Consumed here; combined with cx:type="table" below to
			// reconstruct the TableData payload from <cx:row>/<cx:cell>
			// children.
			cx_cols = aval
		}
		else if aname == 'cx:body-ref' {
			// GG7: the
			// emitter writes body_ref as `cx:body-ref="<id>"`;
			// the XML import path consumes the attribute and
			// reconstructs Element.body_ref. The CX emitter
			// reproduces the `[ref @id]` body-position form from
			// the field.
			cx_body_ref = aval
		}
		else if aname == 'xml:id' {
			// v3.4: xml:id (XML built-in URI ns) hoists
			// to Element.id. The attribute is consumed; the bare CX
			// emitter writes #id from the field, never as an attribute.
			cx_id = aval
		}
		else {
			// v3.4: xmlns / xmlns:foo declarations round-trip
			// as plain attributes carrying the literal source name. The
			// post-parse resolve_namespaces() pass sees them and uses
			// them to fill Element.ns_uri / Attribute.ns_uri across the
			// scope. The legacy `ns:foo` translation is dropped.
			attrs << Attribute{ name: aname, value: sv_of(aval) }
		}
	}

	// D3: re-type the imported attributes — explicit types from the
	// `cx:attr-types` sidecar (overriding), else auto-type from the bare
	// lexical form. Restores CX⇄XML round-trip fidelity for typed attrs.
	apply_xml_attr_types(mut attrs, cx_attr_types)

	// cx:alias → AliasNode (may appear at any level)
	if name == 'cx:alias' {
		alias_name := find_attr_value(attrs, 'name') or { '' }
		p.skip_ws()
		if !p.at_end() && p.peek() == `/` { p.advance() }
		p.xml_expect(`>`)!
		return mk_alias_node(AliasNode{ name: alias_name })
	}

	// cx:TYPE scalar carriers (@CHOICE-1 typed-list item form, ruling a): a
	// `<cx:int>10</cx:int>` / `<cx:atom>id</cx:atom>` / `<cx:null/>` child decodes
	// back to a typed ScalarNode item (the inverse of emit_xml_cx_typed_item).
	// `cx:alias` is handled above; the collection carriers (cx:arr/cx:seq/cx:map)
	// and others fail is_valid_type_tag and fall through to normal element parsing.
	if name.starts_with('cx:') {
		local := name[3..]
		if local == 'atom' || local == 'null' || is_valid_type_tag(local) {
			p.skip_ws()
			if !p.at_end() && p.peek() == `/` {
				p.advance()
				p.xml_expect(`>`)!
				return xml_cx_scalar_node(local, '') or { return error(p.refuse(err.msg())) }
			}
			p.xml_expect(`>`)!
			mut tb := []u8{}
			for !p.at_end() && p.peek() != `<` {
				tb << p.peek()
				p.advance()
			}
			// consume the end tag </cx:local>
			if !p.at_end() && p.peek() == `<` {
				p.advance()
				if !p.at_end() && p.peek() == `/` { p.advance() }
				p.xml_read_name() or { '' }
				p.skip_ws()
				if !p.at_end() && p.peek() == `>` { p.advance() }
			}
			return xml_cx_scalar_node(local, xml_unescape_text(tb.bytestr())) or {
				return error(p.refuse(err.msg()))
			}
		}
	}

	p.skip_ws()
	b := p.peek()
	if b == `/` {
		p.advance() // '/'
		p.xml_expect(`>`)!
		mut el := new_element(name, ElementMeta{
			anchor:    cx_anchor
			merge:     cx_merge
			data_type: cx_type
			id:        cx_id
			body_ref:  cx_body_ref
		}, attrs, []Node{})
		// #413: a self-closing table image is a header-only table (zero
		// rows, valid per conversions.md §8.3). Legacy `cx:type="table"`
		// WITHOUT cx:cols (the pre-#413 emit) keeps its old reading: a bare
		// `::table`-annotated element with no payload.
		if xml_is_table_image(cx_type, cx_cols) {
			td := xml_build_table_data(cx_cols, []Node{})!
			el = el.with_table(td)
		}
		return mk_element(el)
	}

	p.xml_expect(`>`)!

	// #1122 (RULED: TF-4): `xml:space` is honored in EVERY lane. It is
	// attribute-scoped and INHERITED per XML 1.0 §2.10 — `preserve` turns the
	// W-6 layout strip off for this element and its descendants, `default`
	// turns it back on for a subtree, and an absent attribute inherits.
	//
	// This is not a heuristic and not a guess: it is the DOCUMENT'S OWN
	// instruction about its own whitespace, which is why it beats the layout
	// presumption. TF-4 rejected inferring document-ness from shape; a
	// declaration is the opposite of an inference.
	//
	// Saved and restored around the content so the scope is exactly the
	// element's subtree.
	outer_ws := p.ws_preserve
	if sp := find_attr_value(attrs, 'xml:space') {
		match sp {
			'preserve' { p.ws_preserve = true }
			'default' { p.ws_preserve = false }
			else {} // any other value is not a §2.10 signal — inherit
		}
	}
	defer {
		p.ws_preserve = outer_ws
	}

	// Parse children
	mut items := []Node{}
	p.parse_xml_content(name, cx_type, mut items)!

	// #413: cx:type="table" + cx:cols reconstructs the TableData payload
	// from the reserved <cx:row>/<cx:cell> children (the exact inverse of
	// emit_xml_table_element). The rows live in the pooled `table` field;
	// the element body stays empty, matching the CX parse of a `[table]`
	// block.
	if xml_is_table_image(cx_type, cx_cols) {
		td := xml_build_table_data(cx_cols, items)!
		return mk_element(new_element(name, ElementMeta{
			anchor:    cx_anchor
			merge:     cx_merge
			data_type: cx_type
			id:        cx_id
			body_ref:  cx_body_ref
		}, attrs, []Node{}).with_table(td))
	}

	// If cx_type is an array type, items should already be Scalar nodes
	return mk_element(new_element(name, ElementMeta{
		anchor:    cx_anchor
		merge:     cx_merge
		data_type: cx_type
		id:        cx_id
		body_ref:  cx_body_ref
	}, attrs, items))
}

// xml_is_table_image reports whether the element carries the #413 table
// image markers: cx:type="table" plus a non-empty cx:cols sidecar.
fn xml_is_table_image(cx_type ?string, cx_cols string) bool {
	ct := cx_type or { return false }
	return ct == 'table' && cx_cols.trim_space().len > 0
}

// xml_build_table_data reconstructs a TableData from the reserved cx:cols
// sidecar and the parsed <cx:row> children (#413, conversions.md §2.1).
// Column tokens are the canonical CX header form: `name::type` or a bare
// (string-typed) name. Every non-whitespace child must be a <cx:row> whose
// children are <cx:cell> elements, one per declared column — anything else
// in a table body is a reserved-shape import error.
fn xml_build_table_data(cols_spec string, items []Node) !TableData {
	mut cols := []TableColumn{}
	for tok in cols_spec.split_any(' \t').filter(it.len > 0) {
		if tok.contains('::') {
			cols << TableColumn{ name: tok.all_before('::'), type_name: tok.all_after('::') }
		} else {
			cols << TableColumn{ name: tok }
		}
	}
	if cols.len == 0 {
		return error('cx:cols declares no columns')
	}
	mut rows := [][]TableCellValue{}
	for n in items {
		match n.kind() {
			.text_node {
				tv := n.text_node().value
				if tv.trim_space().len > 0 {
					return error('cx:type="table" body must contain only <cx:row> children; found text "${tv.trim_space()}"')
				}
			}
			.comment_node, .pi_node {
				// Tolerated (stripped) — matches the CX parser, which skips
				// comments between table rows.
			}
			.element {
				e := n.element()
				if e.name != 'cx:row' {
					return error('cx:type="table" body must contain only <cx:row> children; found <${e.name}> (reserved cx: shape, conversions.md §2.1)')
				}
				row := xml_table_row_cells(e, cols)!
				rows << row
			}
			else {
				return error('cx:type="table" body must contain only <cx:row> children')
			}
		}
	}
	return TableData{ cols: cols, rows: rows }
}

// xml_table_row_cells decodes one <cx:row> into its TableCellValue list.
fn xml_table_row_cells(row Element, cols []TableColumn) ![]TableCellValue {
	mut cells := []TableCellValue{cap: cols.len}
	for c in row.items {
		match c.kind() {
			.text_node {
				cv := c.text_node().value
				if cv.trim_space().len > 0 {
					return error('<cx:row> must contain only <cx:cell> children; found text "${cv.trim_space()}"')
				}
			}
			.element {
				ce := c.element()
				if ce.name != 'cx:cell' {
					return error('<cx:row> must contain only <cx:cell> children; found <${ce.name}>')
				}
				col_type := if cells.len < cols.len { cols[cells.len].type_name } else { '' }
				cells << xml_decode_table_cell(ce, col_type)!
			}
			else {
				return error('<cx:row> must contain only <cx:cell> children')
			}
		}
	}
	if cells.len != cols.len {
		return error('<cx:row> has ${cells.len} cells; cx:cols declares ${cols.len} columns')
	}
	return cells
}

// xml_decode_table_cell decodes one <cx:cell>. A `<cx:TYPE>` carrier child
// (already decoded to a typed ScalarNode by the element walk) is
// authoritative; a decoded collection carrier becomes a collection cell;
// bare text recovers per the column's declared type via
// xml_recover_bare_cell; an empty cell is the empty string.
fn xml_decode_table_cell(cell Element, col_type string) !TableCellValue {
	// Single decoded value (carrier or collection)?
	mut text_parts := []string{}
	mut value := ?TableCellValue(none)
	mut value_count := 0
	for it in cell.items {
		match it.kind() {
			.scalar_node {
				// A `<cx:TYPE>` carrier decode (typed) — authoritative.
				value = cell_value_from_scalar(it.scalar_node().value)
				value_count++
			}
			.array_node {
				value = TableCellValue(*it.array_node())
				value_count++
			}
			.map_node {
				value = TableCellValue(*it.map_node())
				value_count++
			}
			.sequence_node {
				value = TableCellValue(*it.sequence_node())
				value_count++
			}
			.text_node {
				text_parts << it.text_node().value
			}
			.entity_ref_node {
				text_parts << xml_expand_std_entity(it.entity_ref_node().name)!
			}
			else {
				return error('<cx:cell> content must be text, a <cx:TYPE> carrier, or a collection carrier')
			}
		}
	}
	if value_count > 1 || (value_count == 1 && text_parts.len > 0) {
		return error('<cx:cell> must carry exactly one value')
	}
	if v := value {
		return v
	}
	if text_parts.len == 0 {
		// <cx:cell/> — the empty string (only string cells can be empty).
		return TableCellValue('')
	}
	return xml_recover_bare_cell(text_parts.join(''), col_type)!
}

// xml_expand_std_entity maps the five XML built-in entities to their
// character; anything else inside a <cx:cell> is an import error (general
// entities are not resolvable at this layer).
fn xml_expand_std_entity(name string) !string {
	return match name {
		'amp'  { '&' }
		'lt'   { '<' }
		'gt'   { '>' }
		'quot' { '"' }
		'apos' { "'" }
		else   { error('unresolvable entity &${name}; inside <cx:cell>') }
	}
}

// xml_recover_bare_cell types a bare-text cell per its column's declared
// type — mirroring the CX parser's read_table_cell bare path: the literal
// token `null` is the null cell; a string-family column keeps the text
// verbatim; any other column's text is that type's spelling or the import
// refuses it (coerce_scalar_strict: CXER0290, CXERLEX-RANGE past a sized
// int), as the CX parser's read_table_cell does (cx-core-data#88: the lenient
// coerce_scalar read `+` in a ::bool column as false and `abc` in a ::int
// column as 0, at rc 0). The emitter probes this exact function
// (xml_bare_cell_roundtrips) before choosing the bare form, so emit and
// import can never disagree; text the import refuses is never written bare.
fn xml_recover_bare_cell(text string, col_type string) !TableCellValue {
	if text == 'null' {
		return TableCellValue(NullValue{})
	}
	if col_type == '' || col_type == 'string' || col_type == 's' {
		return TableCellValue(text)
	}
	sc := coerce_scalar_strict(expand_type_alias(col_type), text.trim_space()) or {
		return error('<cx:cell> in a `${col_type}` column: ${err.msg()}')
	}
	return cell_value_from_scalar(sc.value)
}

fn (mut p XmlParser) parse_xml_content(parent_name string, cx_type ?string, mut items []Node) ! {
	is_array := if cxt := cx_type { cxt.ends_with('[]') } else { false }
	arr_elem_type := if is_array {
		if cxt := cx_type { cxt[..cxt.len-2] } else { 'string' }
	} else {
		'string'
	}
	mut text_buf := []u8{}

	for {
		if p.at_end() {
			// #1105: EOF before the end tag is truncation, not success. The
			// old break here made a cut-off document parse clean — and fed
			// the EOF text flush below, which was the parser's ONLY autotype
			// path, so `<c>42` yielded int where `<c>42</c>` yields string.
			return error(p.refuse('unexpected end of input inside <${parent_name}> — missing </${parent_name}>'))
		}
		b := p.peek()
		if b == `<` {
			// flush text
			if text_buf.len > 0 {
				tv := text_buf.bytestr()
				text_buf = []u8{}
				// I1 W-6 companion (owner-ruled 2026-08-05): XML LAYOUT
				// whitespace strips at IMPORT — a whitespace-only text run
				// from XML is pretty-printing, never a value (it used to
				// survive into the tree and be hidden by the CX emitter's
				// skip; that skip is gone, whitespace-only STRINGS are
				// values in the CX lane).
				if tv.trim_space().len > 0 {
					if is_array {
						// each token in text is a scalar
						for tok in tv.split_any(' \t\r\n').filter(it.len > 0) {
							items << mk_scalar_node(coerce_scalar_strict(arr_elem_type, tok) or {
								return error(p.refuse(err.msg()))
							})
						}
					} else {
						// apply explicit cx:type coerce if present
						cxt_val := cx_type or { '' }
						if cxt_val.len > 0 && !cxt_val.ends_with('[]') && items.len == 0 {
							items << mk_scalar_node(coerce_scalar_strict(cxt_val, tv.trim_space()) or {
								return error(p.refuse(err.msg()))
							})
						} else {
							items << mk_text(tv)
						}
					}
				} else if p.ws_preserve {
					// TF-3 `whitespace: preserve` (#1121; TF-4 consumes this):
					// a whitespace-only run is LAYOUT to a data document and
					// CONTENT to a document-oriented one. XML has no ignorable
					// whitespace without a schema to declare it, so the caller
					// says which kind it is holding — the reader never guesses
					// (the heuristic TF-4 rejected fails the motivating
					// `<p><b>x</b> <i>y</i></p>` outright).
					items << mk_text(tv)
				}
			}
			p.advance()
			b2 := p.peek()
			if b2 == `/` {
				// End tag
				p.advance()
				ename := p.xml_read_name() or { '' }
				p.skip_ws()
				if ename != parent_name {
					return error(p.refuse('end tag mismatch: expected </${parent_name}> got </${ename}>'))
				}
				// #1105: the end tag must actually close — `</c` at EOF was
				// accepted silently.
				if p.at_end() || p.peek() != `>` {
					return error(p.refuse('unterminated end tag </${ename}'))
				}
				p.advance()
				break
			} else if b2 == `!` {
				p.advance()
				if p.peek() == `-` {
					n := p.parse_xml_comment()!
					items << n
				} else if p.peek() == `[` {
					n := p.parse_xml_cdata()!
					items << n
				} else {
					for !p.at_end() && p.peek() != `>` { p.advance() }
					if !p.at_end() { p.advance() }
				}
			} else if b2 == `?` {
				p.advance()
				n := p.parse_xml_pi()!
				items << n
			} else {
				// Check for cx:alias
				if p.pos + 7 < p.src.len {
					prefix := p.src[p.pos..p.pos+8].bytestr()
					if prefix == 'cx:alias' {
						// parse cx:alias element
						p.pos += 8; p.col += 8
						p.skip_ws()
						mut alias_name := ''
						for {
							p.skip_ws()
							if p.at_end() { break }
							b3 := p.peek()
							if b3 == `/` || b3 == `>` { break }
							aname := p.xml_read_name() or { break }
							p.skip_ws()
							p.xml_expect(`=`) or { break }
							p.skip_ws()
							aval := p.xml_read_quoted() or { break }
							if aname == 'name' { alias_name = aval }
						}
						if p.peek() == `/` { p.advance() }
						if p.peek() == `>` { p.advance() }
						items << mk_alias_node(AliasNode{ name: alias_name })
						continue
					}
				}
				// child element
				n := p.parse_xml_element()!
				if is_array {
					// <cx:item>value</cx:item> → Scalar (conversions.md §2.1:
					// the per-item wrapper of a cx:type="T[]" array is the
					// reserved cx:item element; a bare <item> is an ordinary
					// user element, #392)
					if n.is_element() {
						ne := n.element()
						if ne.name == 'cx:item' {
							text_val := ne.items.filter(it.is_text_node()).map(it.text_node().value).join('')
							items << mk_scalar_node(coerce_scalar_strict(arr_elem_type, text_val.trim_space()) or {
								return error(p.refuse(err.msg()))
							})
						}
					}
				} else {
					items << xml_decode_collection_carrier(n)!
				}
			}
		} else if b == `&` {
			p.advance()
			if p.peek() == `#` {
				p.advance()
				n := p.parse_charref_xml()!
				match n.kind() {
					.text_node { text_buf << n.text_node().value.bytes() }
					else { items << n }
				}
			} else {
				ref_name := p.xml_read_name() or { '' }
				p.xml_expect(`;`) or {}
				if ch := xml_predefined_entity(ref_name) {
					// #1107 (audit F5): the §4.6 predefined entities ARE
					// characters — decode into the running text exactly like
					// numeric char refs, so imported text stays ONE TextNode
					// and the #878/ENT-1 emitter rider (built for the
					// CX-authored idiom) never sees an import-lane adjacency.
					text_buf << ch
				} else if p.opts.refuse_custom_entities {
					// TF-3 `entities: refuse` (#1121): an undeclared reference
					// is ill-formed XML, and this reader never expands entity
					// declarations — so for an ingest lane that would rather
					// refuse than carry a reference it cannot read, this is the
					// ATTRIBUTE lane's answer (#1107) applied to element text.
					// The DEFAULT is unchanged: non-expansion is what makes CX
					// structurally immune to billion-laughs (limits.md §3), and
					// no option here trades that away.
					return error(p.refuse('undeclared entity &${ref_name}; in element text (entities: refuse)'))
				} else {
					// CUSTOM entities stay EntityRefNodes — entity
					// non-expansion is the deliberate policy (limits.md §3).
					if text_buf.len > 0 {
						items << mk_text(text_buf.bytestr())
						text_buf = []u8{}
					}
					items << mk_entity_ref_node(EntityRefNode{ name: ref_name })
				}
			}
		} else {
			text_buf << b
			p.advance()
		}
	}

	// #1105: the loop now exits ONLY through the matched end tag, which
	// flushes pending text on `<` — so the historical EOF text flush that
	// lived here (the parser's one reachable `try_autotype` path, giving a
	// TRUNCATED document different scalar types than its complete form) is
	// unreachable and gone.
	// Strip whitespace-only text nodes when element has child elements (ignorable
	// whitespace). TF-3: `whitespace: preserve` turns this off too — a run kept
	// by the flush above and then dropped here would be the same loss with an
	// extra step, and this filter is the one that reaches runs arriving via
	// CDATA or character references.
	if items.any(it.is_element()) && !p.ws_preserve {
		items = items.filter(!(it.is_text_node() && it.text_node().value.trim_space().len == 0))
	}
}

fn (mut p XmlParser) parse_charref_xml() !Node {
	codepoint := if !p.at_end() && (p.peek() == `x` || p.peek() == `X`) {
		p.advance()
		mut hex := []u8{}
		for !p.at_end() && p.peek() != `;` { hex << p.peek(); p.advance() }
		if !p.at_end() { p.advance() }
		u32(strconv.parse_int(hex.bytestr(), 16, 64) or { 63 })
	} else {
		mut dec := []u8{}
		for !p.at_end() && p.peek() != `;` { dec << p.peek(); p.advance() }
		if !p.at_end() { p.advance() }
		u32(dec.bytestr().u64())
	}
	return mk_text(rune_to_utf8(codepoint))
}

fn (mut p XmlParser) parse_xml_ref() !Node {
	p.advance() // '&'
	if p.peek() == `#` {
		p.advance()
		return p.parse_charref_xml()!
	}
	name := p.xml_read_name()!
	p.xml_expect(`;`)!
	return mk_entity_ref_node(EntityRefNode{ name: name })
}

fn (mut p XmlParser) xml_read_name() !string {
	mut s := []u8{}
	for !p.at_end() {
		b := p.peek()
		if is_name_char(b) {
			s << b
			p.advance()
		} else if b >= 0x80 {
			// I1 L22: XML names share the [L10a]/[L10b] ranges (they ARE
			// the XML NameChar set) — keeps CX⇄XML bijective for
			// non-ASCII element names.
			cp, sz := utf8_cp_at(p.src, p.pos)
			if sz == 0 {
				break
			}
			ok := if s.len == 0 { is_name_start_cp(cp) } else { is_name_char_cp(cp) }
			if !ok {
				break
			}
			for _ in 0 .. sz {
				s << p.peek()
				p.advance()
			}
		} else {
			break
		}
	}
	if s.len == 0 { return error(p.refuse('expected XML name')) }
	// I1 L23: XML names normalize NFC exactly like CX names.
	return cx_nfc_name(s.bytestr())
}

fn (mut p XmlParser) xml_read_quoted() !string {
	if p.at_end() { return error(p.refuse('expected quote')) }
	q := p.peek()
	if q != `"` && q != `'` { return error(p.refuse('expected quote')) }
	p.advance()
	mut s := []u8{}
	for !p.at_end() {
		b := p.peek()
		if b == q { p.advance(); break }
		s << b
		p.advance()
	}
	return s.bytestr()
}

fn (mut p XmlParser) xml_expect(expected u8) ! {
	if p.at_end() { return error(p.refuse("expected '${rune(expected)}' got EOF")) }
	b := p.peek()
	if b != expected { return error(p.refuse("expected '${rune(expected)}' got '${rune(b)}'")) }
	p.advance()
}

// ── conversions.md §2.1 collection-carrier IMPORT (the exact inverse of the
// emit mapping; #392) ────────────────────────────────────────────────────────
// The reserved carriers decode back to cx-native collection nodes:
//   <cx:arr><cx:item>v</cx:item>…</cx:arr>            → ArrayNode
//   <cx:seq><cx:item>v</cx:item>…</cx:seq>            → SequenceNode
//   <cx:map><cx:entry cx:key="k">v</cx:entry>…</cx:map> → MapNode
//     (cx:key-type restores a non-string key's scalar type)
// The child loop decodes depth-first, so a nested carrier inside a cx:item /
// cx:entry value is already a collection node by the time its wrapper is
// unwrapped here. Any non-carrier node passes through unchanged.

fn xml_decode_collection_carrier(n Node) !Node {
	if n.is_element() {
		e := n.element()
		match e.name {
			'cx:arr' {
				return mk_array_node(ArrayNode{
					items: xml_carrier_items(e)
				})
			}
			'cx:seq' {
				return mk_sequence_node(SequenceNode{
					items: xml_carrier_items(e)
				})
			}
			'cx:map' {
				mut entries := []MapEntry{cap: e.items.len}
				for it in e.items {
					if it.is_element() && it.element_head().name == 'cx:entry' {
						ee := it.element()
						key_str := find_attr_value(ee.attrs, 'cx:key') or { '' }
						ktype := find_attr_value(ee.attrs, 'cx:key-type') or { 'string' }
						key := coerce_scalar_strict(ktype, key_str) or {
							return error('<cx:entry cx:key-type="${ktype}">: ${err.msg()}')
						}
						// RULED: MSS-4 (#917): cx:decl-kind restores a
						// declaration-only entry (value ABSENT).
						if dk := find_attr_value(ee.attrs, 'cx:decl-kind') {
							entries << MapEntry{
								key_type:  key.data_type
								key_value: key.value
								value:     mk_decl_value(dk)
							}
							continue
						}
						entries << MapEntry{
							key_type:  key.data_type
							key_value: key.value
							value:     xml_wrapped_item_value(ee)
						}
					}
				}
				return mk_map_node(MapNode{
					es: entries
				})
			}
			else {
				return n
			}
		}
	}
	return n
}

// xml_carrier_items unwraps each <cx:item> child of a cx:arr / cx:seq carrier
// to its value. Non-cx:item children (indentation text) are skipped — cx:item
// is the ONLY legal child of a carrier per conversions.md, and an orphan
// cx:item elsewhere is already an import error at the reserved-prefix layer.
fn xml_carrier_items(e Element) []Node {
	mut out := []Node{cap: e.items.len}
	for it in e.items {
		if it.is_element() && it.element_head().name == 'cx:item' {
			out << xml_wrapped_item_value(it.element())
		}
	}
	return out
}

// xml_wrapped_item_value extracts the single value a cx:item / cx:entry
// wrapper carries: a sole structural child (element / already-decoded
// collection / typed-carrier scalar) passes through; a text-only body
// auto-types exactly like other imported XML scalars, so `<cx:item>3</cx:item>`
// round-trips to int 3 the way `[3, …]` emitted it.
fn xml_wrapped_item_value(e Element) Node {
	mut structural := []Node{}
	mut text := []u8{}
	for it in e.items {
		match it.kind() {
			.text_node {
				text << it.text_node().value.bytes()
			}
			else {
				structural << it
			}
		}
	}
	if structural.len == 1 {
		return structural[0]
	}
	if structural.len > 1 {
		// A multi-node item value is an inline sequence at the item position
		// (conversions.md: `<cx:seq>…</cx:seq>` inline is the canonical form,
		// but be liberal on import — wrap what is there).
		return mk_sequence_node(SequenceNode{
			items: structural
		})
	}
	tok := text.bytestr().trim_space()
	if node := try_autotype(tok) {
		return mk_scalar_node(node)
	}
	return mk_string(tok)
}
