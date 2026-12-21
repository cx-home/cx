module code

import cx

// stdlib_saml_xml.v — the infoset-faithful XML reader behind cx-stdlib/saml
// (spec/03-approved/stdlib/saml.md §2.1; RULED: S-8/S-9 —
// ledger/rulings_2026_08_29_saml_sp_1091.md, #1091).
//
// Why a second XML reader exists. XML-DSig verifies a digest over the
// CANONICAL OCTETS of a subtree, and canonical octets are reproducible only
// from a parse that keeps the infoset: every text run verbatim (whitespace-
// only runs included), attribute order, comments and processing
// instructions as nodes, namespace declarations as authored. `cx.parse_xml`
// is a data-oriented importer — it strips ignorable whitespace and autotypes
// text — and is right to; it is simply the wrong substrate for a signature.
// This reader emits ordinary `cx.Element` values, so what `verify` returns
// is still a path-addressable CX element (S-3 is untouched); it just gets
// there without losing a byte.
//
// What it REFUSES, as CXER5400 (S-9 — well-formedness is this module's own
// decision, not an inherited tolerance): duplicate attribute names, a
// DOCTYPE (SAML has no DTD; an internal subset is where entity expansion
// lives), any entity beyond the five predefined ones, an encoding other
// than UTF-8, an undeclared namespace prefix, mis-nesting, characters
// outside the XML `Char` production.
//
// What it normalizes, exactly as XML 1.0 requires of every processor:
// line ends (§2.11: CRLF and lone CR become LF) and attribute values
// (§3.3.3: literal tab/LF/CR become spaces; references are expanded).

pub const saml_xml_ns_uri = 'http://www.w3.org/XML/1998/namespace'

// SamlXmlDoc — a parsed document: the nodes before the document element
// (processing instructions and comments; document-level whitespace is not
// in the infoset), the document element, and the nodes after it.
struct SamlXmlDoc {
mut:
	before []cx.Node
	root   cx.Node
	after  []cx.Node
	// src is the octets the offsets in `spans` index — the source after the
	// byte-order mark and the §2.11 line-end rewrite, which is what the
	// parser actually walked.
	src   string
	spans map[u64]SamlSpan
}

// SamlSpan — where an element's octets sit in `SamlXmlDoc.src`, keyed by the
// element's own address. The VERIFIER never reads one: it exists so
// `crypto:xml-sign` (crypto.md §3.11, RULED: 1394-b) can insert a
// `ds:Signature` into the document the caller handed it WITHOUT
// re-serializing everything around it — a signer that re-rendered its input
// would hand back a document that is only equivalent to the one it was
// given, and equivalence is not what a far side reads.
//
//   start      — the `<` of the start tag
//   open_end   — just past the start tag's `>`, or -1 when the element was
//                written self-closed (`<a/>`), which has no content position
//   end        — just past the end tag's `>` (or past `/>`)
struct SamlSpan {
	start    int
	open_end int
	end      int
}

struct SamlXmlParser {
	src string
	lim SamlLimits
mut:
	pos   int
	depth int
	spans map[u64]SamlSpan
}

// ── reader bounds (RULED: 1410-c) ───────────────────────────────────────
//
// Each bound is checked BEFORE the allocation it governs: the octet count
// before the document is scanned at all, the depth on the way INTO an
// element rather than on the way out, the attribute count as each attribute
// is appended, and a text run's length as it grows rather than once the run
// has been buffered. A bound enforced after the fact is not a bound.
//
// The refusal is CXER5414 (saml.md §7), carried out of the parser behind
// `saml_limit_marker` so `saml_read` can tell it from a well-formedness
// refusal. The message always NAMES the bound and the option that moves it,
// because a deployment that hit one has to know which one it hit.
fn (p &SamlXmlParser) refuse_limit(what string) IError {
	return error('${saml_limit_marker}${what}')
}

// saml_xml_parse reads `src0` into a SamlXmlDoc or returns the first
// well-formedness violation (the message carries line:col) — or the first
// reader bound the document exceeds.
fn saml_xml_parse(src0 string, lim SamlLimits) !SamlXmlDoc {
	mut src := src0
	// The size bound comes first, before the octets are decoded, scanned for
	// line ends or copied: it is the bound that makes the others cheap.
	if src.len > lim.max_bytes {
		return error('${saml_limit_marker}the document is ${src.len} bytes and this deployment reads at most ${lim.max_bytes} (opts.max-bytes) — an ACS endpoint is unauthenticated by construction, so the bound is the deployment\'s, not the sender\'s')
	}
	// A UTF-8 byte-order mark is not content.
	if src.len >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		src = src[3..]
	}
	if bad := saml_utf8_violation(src) {
		return error('${bad} (XML 1.0 §2.2 Char / UTF-8)')
	}
	// §2.11 end-of-line handling, before anything else sees the text.
	if src.contains('\r') {
		src = src.replace('\r\n', '\n').replace('\r', '\n')
	}
	mut p := SamlXmlParser{
		src: src
		lim: lim
	}
	mut doc := p.parse_document()!
	doc.src = src
	doc.spans = p.spans.move()
	return doc
}

// ── character-level checks ──────────────────────────────────────────────

// saml_utf8_violation decodes the octets as UTF-8 and reports the first
// sequence that is not UTF-8, or the first code point outside the XML
// `Char` production. Returns none when the text is clean.
fn saml_utf8_violation(s string) ?string {
	mut i := 0
	mut line := 1
	mut col := 1
	for i < s.len {
		b := s[i]
		mut cp := u32(0)
		mut n := 0
		if b < 0x80 {
			cp = u32(b)
			n = 1
		} else if b & 0xE0 == 0xC0 {
			n = 2
			cp = u32(b & 0x1F)
		} else if b & 0xF0 == 0xE0 {
			n = 3
			cp = u32(b & 0x0F)
		} else if b & 0xF8 == 0xF0 {
			n = 4
			cp = u32(b & 0x07)
		} else {
			return 'not UTF-8 at ${line}:${col}'
		}
		if i + n > s.len {
			return 'truncated UTF-8 sequence at ${line}:${col}'
		}
		for k in 1 .. n {
			c := s[i + k]
			if c & 0xC0 != 0x80 {
				return 'not UTF-8 at ${line}:${col}'
			}
			cp = (cp << 6) | u32(c & 0x3F)
		}
		// overlong forms, surrogates, and beyond-Unicode are not UTF-8
		if (n == 2 && cp < 0x80) || (n == 3 && cp < 0x800) || (n == 4 && cp < 0x10000) {
			return 'overlong UTF-8 sequence at ${line}:${col}'
		}
		if cp >= 0xD800 && cp <= 0xDFFF {
			return 'UTF-16 surrogate code point at ${line}:${col}'
		}
		if cp > 0x10FFFF {
			return 'code point beyond U+10FFFF at ${line}:${col}'
		}
		if !saml_is_xml_char(cp) {
			return 'character U+${cp.hex().to_upper()} is outside the XML Char production at ${line}:${col}'
		}
		if cp == `\n` {
			line++
			col = 1
		} else {
			col++
		}
		i += n
	}
	return none
}

// saml_is_xml_char — XML 1.0 §2.2 [2] Char.
fn saml_is_xml_char(cp u32) bool {
	return cp == 0x9 || cp == 0xA || cp == 0xD || (cp >= 0x20 && cp <= 0xD7FF)
		|| (cp >= 0xE000 && cp <= 0xFFFD) || (cp >= 0x10000 && cp <= 0x10FFFF)
}

fn saml_is_name_start(b u8) bool {
	return (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || b == `_` || b == `:` || b >= 0x80
}

fn saml_is_name_char(b u8) bool {
	return saml_is_name_start(b) || (b >= `0` && b <= `9`) || b == `-` || b == `.`
}

fn saml_is_ws(b u8) bool {
	return b == ` ` || b == `\t` || b == `\n` || b == `\r`
}

// ── parser core ─────────────────────────────────────────────────────────

fn (p &SamlXmlParser) at_end() bool {
	return p.pos >= p.src.len
}

fn (p &SamlXmlParser) peek() u8 {
	if p.pos < p.src.len {
		return p.src[p.pos]
	}
	return 0
}

fn (p &SamlXmlParser) starts_with(lit string) bool {
	return p.src.len - p.pos >= lit.len && p.src[p.pos..p.pos + lit.len] == lit
}

fn (p &SamlXmlParser) line_col(at int) (int, int) {
	mut line := 1
	mut col := 1
	mut i := 0
	for i < at && i < p.src.len {
		if p.src[i] == `\n` {
			line++
			col = 1
		} else {
			col++
		}
		i++
	}
	return line, col
}

fn (p &SamlXmlParser) refuse(what string) IError {
	line, col := p.line_col(p.pos)
	return error('${line}:${col}: ${what}')
}

fn (p &SamlXmlParser) refuse_at(at int, what string) IError {
	line, col := p.line_col(at)
	return error('${line}:${col}: ${what}')
}

fn (mut p SamlXmlParser) skip_ws() {
	for !p.at_end() && saml_is_ws(p.src[p.pos]) {
		p.pos++
	}
}

fn (mut p SamlXmlParser) expect(lit string) ! {
	if !p.starts_with(lit) {
		return p.refuse('expected `${lit}`')
	}
	p.pos += lit.len
}

fn (mut p SamlXmlParser) read_name() !string {
	start := p.pos
	if p.at_end() || !saml_is_name_start(p.src[p.pos]) {
		return p.refuse('expected a name')
	}
	for !p.at_end() && saml_is_name_char(p.src[p.pos]) {
		p.pos++
	}
	return p.src[start..p.pos]
}

// parse_document — [1] document ::= prolog element Misc*
fn (mut p SamlXmlParser) parse_document() !SamlXmlDoc {
	mut doc := SamlXmlDoc{}
	if p.starts_with('<?xml') && p.pos + 5 < p.src.len && saml_is_ws(p.src[p.pos + 5]) {
		p.parse_xml_decl()!
	}
	// prolog Misc*, then the document element
	mut root_seen := false
	for {
		p.skip_ws()
		if p.at_end() {
			break
		}
		if p.starts_with('<?') {
			pi := p.parse_pi()!
			if root_seen {
				doc.after << pi
			} else {
				doc.before << pi
			}
			continue
		}
		if p.starts_with('<!--') {
			c := p.parse_comment()!
			if root_seen {
				doc.after << c
			} else {
				doc.before << c
			}
			continue
		}
		if p.starts_with('<!DOCTYPE') {
			return p.refuse('a DOCTYPE is refused — SAML has no DTD, and no entity beyond the five predefined ones is ever expanded')
		}
		if p.peek() == `<` {
			if root_seen {
				return p.refuse('a second element after the document element')
			}
			scope := map[string]string{}
			doc.root = p.parse_element(scope)!
			root_seen = true
			continue
		}
		return p.refuse('text outside the document element')
	}
	if !root_seen {
		return p.refuse('no document element')
	}
	return doc
}

// saml_xml_parse_fragment reads ONE element out of `src0`, resolving
// namespace prefixes against `inscope` — the bindings visible at the
// position the fragment is about to occupy (RULED: 1400-a; #1400).
//
// XML Encryption §4.3 is explicit that the decrypted octets of a
// `Type="…#Element"` EncryptedData are parsed IN THE IN-SCOPE NAMESPACE
// CONTEXT of the element they replace. A signed assertion encrypted inside a
// Response carries no `xmlns:saml` of its own — the IdP inherited it from
// the Response — so parsing the plaintext as a standalone document would
// refuse it as an undeclared prefix, and splicing a synthetic declaration
// into the octets would change the very bytes the enveloped signature
// digests. Seeding the parser's scope is the only reading that leaves the
// octets alone, and this reader already threads `scope` through
// parse_element, so it costs one entry point and no new machinery.
//
// Comments and processing instructions may surround the element (they are
// not content); text may not.
fn saml_xml_parse_fragment(src0 string, inscope map[string]string, lim SamlLimits) !cx.Node {
	mut src := src0
	// The bounds apply to decrypted octets too: a plaintext an attacker
	// chose is exactly as attacker-reachable as one they posted (RULED:
	// 1410-c). The ciphertext already passed the document bound; this is the
	// bound on what came out of it.
	if src.len > lim.max_bytes {
		return error('${saml_limit_marker}a decrypted element is ${src.len} bytes and this deployment reads at most ${lim.max_bytes} (opts.max-bytes)')
	}
	if src.len >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		src = src[3..]
	}
	if bad := saml_utf8_violation(src) {
		return error('${bad} (XML 1.0 §2.2 Char / UTF-8)')
	}
	if src.contains('\r') {
		src = src.replace('\r\n', '\n').replace('\r', '\n')
	}
	mut p := SamlXmlParser{
		src: src
		lim: lim
	}
	mut root := ?cx.Node(none)
	for {
		p.skip_ws()
		if p.at_end() {
			break
		}
		if p.starts_with('<?') {
			p.parse_pi()!
			continue
		}
		if p.starts_with('<!--') {
			p.parse_comment()!
			continue
		}
		if p.starts_with('<!DOCTYPE') {
			return p.refuse('a DOCTYPE is refused — SAML has no DTD, and no entity beyond the five predefined ones is ever expanded')
		}
		if p.peek() == `<` {
			if root != none {
				return p.refuse('a second element in a decrypted fragment — XML Encryption §4.3 carries exactly one')
			}
			root = p.parse_element(inscope.clone())!
			continue
		}
		return p.refuse('text outside the decrypted element')
	}
	if r := root {
		return r
	}
	return p.refuse('the decrypted octets carry no element')
}

// parse_xml_decl — the declaration is not content; only its encoding
// matters, and only UTF-8 is accepted.
fn (mut p SamlXmlParser) parse_xml_decl() ! {
	start := p.pos
	end := p.src.index_after('?>', p.pos) or { -1 }
	if end < 0 {
		return p.refuse('unterminated XML declaration')
	}
	decl := p.src[start + 5..end]
	// a loose scan of the pseudo-attributes is enough: the declaration
	// grammar is tiny and anything odd here is not an attack surface
	mut i := 0
	for i < decl.len {
		for i < decl.len && saml_is_ws(decl[i]) {
			i++
		}
		if i >= decl.len {
			break
		}
		ns := i
		for i < decl.len && !saml_is_ws(decl[i]) && decl[i] != `=` {
			i++
		}
		name := decl[ns..i]
		for i < decl.len && saml_is_ws(decl[i]) {
			i++
		}
		if i >= decl.len || decl[i] != `=` {
			return p.refuse_at(start, 'malformed XML declaration')
		}
		i++
		for i < decl.len && saml_is_ws(decl[i]) {
			i++
		}
		if i >= decl.len || (decl[i] != `"` && decl[i] != `'`) {
			return p.refuse_at(start, 'malformed XML declaration')
		}
		q := decl[i]
		i++
		vs := i
		for i < decl.len && decl[i] != q {
			i++
		}
		if i >= decl.len {
			return p.refuse_at(start, 'malformed XML declaration')
		}
		val := decl[vs..i]
		i++
		if name == 'encoding' && val.to_lower() != 'utf-8' {
			return p.refuse_at(start, 'encoding `${val}` is refused — this reader takes UTF-8 only')
		}
	}
	p.pos = end + 2
}

fn (mut p SamlXmlParser) parse_pi() !cx.Node {
	start := p.pos
	p.pos += 2
	target := p.read_name()!
	if target.to_lower() == 'xml' {
		return p.refuse_at(start, 'a processing instruction may not target `xml`')
	}
	end := p.src.index_after('?>', p.pos) or { -1 }
	if end < 0 {
		return p.refuse_at(start, 'unterminated processing instruction')
	}
	mut data := p.src[p.pos..end]
	// PI data is separated from the target by whitespace, which is not
	// part of the data
	mut k := 0
	for k < data.len && saml_is_ws(data[k]) {
		k++
	}
	if k == 0 && data.len > 0 {
		return p.refuse_at(start, 'processing instruction target must be followed by whitespace')
	}
	data = data[k..]
	p.pos = end + 2
	return cx.mk_pi_node(cx.PINode{
		target: target
		data:   if data.len > 0 { ?string(data) } else { ?string(none) }
	})
}

fn (mut p SamlXmlParser) parse_comment() !cx.Node {
	start := p.pos
	p.pos += 4
	end := p.src.index_after('--', p.pos) or { -1 }
	if end < 0 {
		return p.refuse_at(start, 'unterminated comment')
	}
	if end + 2 >= p.src.len || p.src[end + 2] != `>` {
		return p.refuse_at(start, '`--` inside a comment (XML 1.0 §2.5)')
	}
	body := p.src[p.pos..end]
	p.pos = end + 3
	return cx.mk_comment_node(cx.CommentNode{
		value:   body
		is_line: false
	})
}

// parse_element — [39] element, with the namespace scope threaded down.
// `scope` maps prefix → URI for the PARENT's in-scope bindings ('' is the
// default namespace; absent means undeclared).
fn (mut p SamlXmlParser) parse_element(parent_scope map[string]string) !cx.Node {
	start := p.pos
	// The depth bound is checked on the way IN — before this element's
	// attribute vector, scope map and item list are allocated, and before
	// the recursion that would allocate the next one's.
	p.depth++
	defer {
		p.depth--
	}
	if p.depth > p.lim.max_depth {
		return p.refuse_limit('element nesting reached depth ${p.depth} and this deployment reads at most ${p.lim.max_depth} (opts.max-depth)')
	}
	p.expect('<')!
	qname := p.read_name()!
	mut attrs := []cx.Attribute{}
	mut seen := map[string]bool{}
	mut scope := parent_scope.clone()
	// ── attributes ──
	for {
		had_ws := !p.at_end() && saml_is_ws(p.src[p.pos])
		p.skip_ws()
		if p.at_end() {
			return p.refuse_at(start, 'unterminated start tag <${qname}>')
		}
		c := p.src[p.pos]
		if c == `>` || c == `/` {
			break
		}
		if !had_ws {
			return p.refuse('attributes must be separated by whitespace')
		}
		aname_at := p.pos
		aname := p.read_name()!
		p.skip_ws()
		p.expect('=')!
		p.skip_ws()
		aval := p.read_attr_value()!
		if aname in seen {
			return p.refuse_at(aname_at, 'duplicate attribute `${aname}` on <${qname}> (XML 1.0 §3.1 WFC: Unique Att Spec)')
		}
		if attrs.len >= p.lim.max_attributes {
			return p.refuse_limit('<${qname}> carries more than ${p.lim.max_attributes} attributes and this deployment reads at most that many per element (opts.max-attributes)')
		}
		seen[aname] = true
		// namespace declarations bind the scope and stay as attributes
		if aname == 'xmlns' {
			scope[''] = aval
		} else if aname.starts_with('xmlns:') {
			pfx := aname[6..]
			if pfx == 'xmlns' {
				return p.refuse_at(aname_at, 'the `xmlns` prefix may not be declared')
			}
			if pfx == 'xml' && aval != saml_xml_ns_uri {
				return p.refuse_at(aname_at, 'the `xml` prefix may only be bound to its own namespace')
			}
			if aval == '' {
				return p.refuse_at(aname_at, 'a prefixed namespace declaration may not be empty (Namespaces 1.0 §2.2)')
			}
			scope[pfx] = aval
		}
		attrs << cx.new_attribute(aname, cx.sv_of(aval), cx.AttributeMeta{})
	}
	// ── resolve expanded names now that every declaration on this
	//    element is known ──
	epfx, elocal := saml_split_qname(qname)
	if elocal.contains(':') || elocal == '' {
		return p.refuse_at(start, '<${qname}> is not a QName (Namespaces 1.0 §3: one colon at most, both parts non-empty)')
	}
	mut ens := ?string(none)
	if epfx == 'xmlns' {
		return p.refuse_at(start, 'an element may not use the `xmlns` prefix')
	} else if epfx == 'xml' {
		ens = saml_xml_ns_uri
	} else if epfx != '' {
		if u := scope[epfx] {
			ens = u
		} else {
			return p.refuse_at(start, 'undeclared namespace prefix `${epfx}` on <${qname}>')
		}
	} else if d := scope[''] {
		if d != '' {
			ens = d
		}
	}
	mut expanded := map[string]bool{}
	for i, a in attrs {
		if a.name == 'xmlns' || a.name.starts_with('xmlns:') {
			continue
		}
		apfx, alocal := saml_split_qname(a.name)
		if alocal.contains(':') || alocal == '' {
			return p.refuse_at(start, 'attribute `${a.name}` on <${qname}> is not a QName (Namespaces 1.0 §3)')
		}
		mut auri := ''
		if apfx == 'xml' {
			auri = saml_xml_ns_uri
		} else if apfx != '' {
			auri = scope[apfx] or {
				return p.refuse_at(start, 'undeclared namespace prefix `${apfx}` on attribute `${a.name}` of <${qname}>')
			}
		}
		key := '{${auri}}${alocal}'
		if key in expanded {
			return p.refuse_at(start, 'two attributes with the same expanded name `${alocal}` in `${auri}` on <${qname}> (Namespaces 1.0 §6.3)')
		}
		expanded[key] = true
		if apfx != '' {
			attrs[i] = cx.new_attribute(a.name, a.value, cx.AttributeMeta{
				local:  alocal
				ns_uri: ?string(auri)
			})
		}
	}
	// ── content ──
	mut items := []cx.Node{}
	mut open_end := -1
	if p.peek() == `/` {
		p.pos++
		p.expect('>')!
	} else {
		p.expect('>')!
		open_end = p.pos
		p.parse_content(qname, start, mut items, scope)!
	}
	mut el := cx.Element{
		name:  qname
		attrs: attrs
		items: items
	}
	if epfx != '' {
		el.set_local(elocal)
	}
	if u := ens {
		el.set_ns_uri(u)
	}
	n := cx.mk_element(el)
	// Where these octets sit, for the signer (SamlSpan). Recorded on the way
	// out, once the end tag has been consumed.
	p.spans[u64(voidptr(n.element()))] = SamlSpan{
		start:    start
		open_end: open_end
		end:      p.pos
	}
	return n
}

fn saml_split_qname(q string) (string, string) {
	idx := q.index(':') or { return '', q }
	return q[..idx], q[idx + 1..]
}

// parse_content — [43] content, up to and including the matching end tag.
// Adjacent character data (text, CDATA, references) coalesces into one text
// node; a comment, PI or element ends the run.
fn (mut p SamlXmlParser) parse_content(qname string, start int, mut items []cx.Node, scope map[string]string) ! {
	mut text := []u8{}
	for {
		if p.at_end() {
			return p.refuse_at(start, 'unterminated element <${qname}>')
		}
		c := p.src[p.pos]
		if c == `<` {
			if p.starts_with('</') {
				if text.len > 0 {
					items << cx.mk_text(text.bytestr())
					text = []u8{}
				}
				p.pos += 2
				ename := p.read_name()!
				if ename != qname {
					return p.refuse('end tag </${ename}> does not match <${qname}>')
				}
				p.skip_ws()
				p.expect('>')!
				return
			}
			if p.starts_with('<![CDATA[') {
				end := p.src.index_after(']]>', p.pos + 9) or { -1 }
				if end < 0 {
					return p.refuse('unterminated CDATA section')
				}
				if text.len + (end - p.pos - 9) > p.lim.max_text_bytes {
					return p.refuse_limit('a text run under <${qname}> exceeds ${p.lim.max_text_bytes} bytes and this deployment reads at most that per text node (opts.max-text-bytes)')
				}
				text << p.src[p.pos + 9..end].bytes()
				p.pos = end + 3
				continue
			}
			if text.len > 0 {
				items << cx.mk_text(text.bytestr())
				text = []u8{}
			}
			if p.starts_with('<!--') {
				items << p.parse_comment()!
				continue
			}
			if p.starts_with('<?') {
				items << p.parse_pi()!
				continue
			}
			if p.starts_with('<!') {
				return p.refuse('markup declaration inside content')
			}
			items << p.parse_element(scope)!
			continue
		}
		if c == `&` {
			r := p.parse_reference()!
			if text.len + r.len > p.lim.max_text_bytes {
				return p.refuse_limit('a text run under <${qname}> exceeds ${p.lim.max_text_bytes} bytes and this deployment reads at most that per text node (opts.max-text-bytes)')
			}
			text << r.bytes()
			continue
		}
		if c == `]` && p.starts_with(']]>') {
			return p.refuse('`]]>` in character data (XML 1.0 §2.4)')
		}
		if text.len >= p.lim.max_text_bytes {
			return p.refuse_limit('a text run under <${qname}> exceeds ${p.lim.max_text_bytes} bytes and this deployment reads at most that per text node (opts.max-text-bytes)')
		}
		text << c
		p.pos++
	}
}

// read_attr_value — [10] AttValue with §3.3.3 normalization: references
// expanded (a referenced tab/LF/CR is kept as itself), literal whitespace
// characters become #x20, `<` refused.
fn (mut p SamlXmlParser) read_attr_value() !string {
	if p.at_end() || (p.src[p.pos] != `"` && p.src[p.pos] != `'`) {
		return p.refuse('attribute value must be quoted')
	}
	q := p.src[p.pos]
	p.pos++
	mut out := []u8{}
	for {
		if p.at_end() {
			return p.refuse('unterminated attribute value')
		}
		c := p.src[p.pos]
		if c == q {
			p.pos++
			break
		}
		if c == `<` {
			return p.refuse('`<` in an attribute value')
		}
		if c == `&` {
			out << p.parse_reference()!.bytes()
			continue
		}
		if c == `\t` || c == `\n` || c == `\r` {
			out << ` `
		} else {
			out << c
		}
		p.pos++
	}
	return out.bytestr()
}

// parse_reference — [67] Reference: a character reference or one of the
// five predefined entities. Anything else is a DTD question, and there is
// no DTD.
fn (mut p SamlXmlParser) parse_reference() !string {
	start := p.pos
	p.pos++ // &
	if p.peek() == `#` {
		p.pos++
		mut cp := u32(0)
		mut digits := 0
		if p.peek() == `x` {
			p.pos++
			for !p.at_end() && p.src[p.pos] != `;` {
				d := p.src[p.pos]
				v := if d >= `0` && d <= `9` {
					u32(d - `0`)
				} else if d >= `a` && d <= `f` {
					u32(d - `a` + 10)
				} else if d >= `A` && d <= `F` {
					u32(d - `A` + 10)
				} else {
					return p.refuse_at(start, 'malformed character reference')
				}
				cp = cp * 16 + v
				digits++
				if digits > 8 {
					return p.refuse_at(start, 'malformed character reference')
				}
				p.pos++
			}
		} else {
			for !p.at_end() && p.src[p.pos] != `;` {
				d := p.src[p.pos]
				if d < `0` || d > `9` {
					return p.refuse_at(start, 'malformed character reference')
				}
				cp = cp * 10 + u32(d - `0`)
				digits++
				if digits > 8 {
					return p.refuse_at(start, 'malformed character reference')
				}
				p.pos++
			}
		}
		if digits == 0 || p.at_end() {
			return p.refuse_at(start, 'malformed character reference')
		}
		p.pos++ // ;
		if !saml_is_xml_char(cp) || (cp >= 0xD800 && cp <= 0xDFFF) {
			return p.refuse_at(start, 'character reference to a character outside the XML Char production (WFC: Legal Character)')
		}
		return saml_utf8_encode(cp)
	}
	name := p.read_name() or { return p.refuse_at(start, 'malformed entity reference') }
	if p.peek() != `;` {
		return p.refuse_at(start, 'malformed entity reference')
	}
	p.pos++
	match name {
		'amp' { return '&' }
		'lt' { return '<' }
		'gt' { return '>' }
		'quot' { return '"' }
		'apos' { return "'" }
		else {}
	}
	return p.refuse_at(start, 'entity `&${name};` is not one of the five predefined entities — no DTD, so nothing else is declared')
}

fn saml_utf8_encode(cp u32) string {
	mut b := []u8{}
	if cp < 0x80 {
		b << u8(cp)
	} else if cp < 0x800 {
		b << u8(0xC0 | (cp >> 6))
		b << u8(0x80 | (cp & 0x3F))
	} else if cp < 0x10000 {
		b << u8(0xE0 | (cp >> 12))
		b << u8(0x80 | ((cp >> 6) & 0x3F))
		b << u8(0x80 | (cp & 0x3F))
	} else {
		b << u8(0xF0 | (cp >> 18))
		b << u8(0x80 | ((cp >> 12) & 0x3F))
		b << u8(0x80 | ((cp >> 6) & 0x3F))
		b << u8(0x80 | (cp & 0x3F))
	}
	return b.bytestr()
}

// ── read-side helpers shared by c14n and the verifier ──────────────────

// saml_el_ns returns the element's namespace URI ('' when in none).
fn saml_el_ns(el &cx.Element) string {
	return el.ns_uri() or { '' }
}

// saml_el_local returns the element's local name.
fn saml_el_local(el &cx.Element) string {
	_, l := saml_split_qname(el.name)
	return l
}

// saml_el_is reports whether the element has the given expanded name.
fn saml_el_is(el &cx.Element, ns string, local string) bool {
	return saml_el_local(el) == local && saml_el_ns(el) == ns
}

// saml_attr reads an attribute by its authored name.
fn saml_attr(el &cx.Element, name string) ?string {
	for a in el.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return none
}

// saml_text_of — the element's text content the way canonicalization sees
// it: every descendant text node concatenated, comments and processing
// instructions elided. NEVER the first text node (saml.md §9).
fn saml_text_of(el &cx.Element) string {
	mut sb := []u8{}
	saml_text_into(el, mut sb)
	return sb.bytestr()
}

fn saml_text_into(el &cx.Element, mut sb []u8) {
	for it in el.items {
		if it.is_text_node() {
			sb << it.text_node().value.bytes()
		} else if it.is_element() {
			saml_text_into(it.element(), mut sb)
		}
	}
}

// saml_children returns the child elements with the given expanded name.
fn saml_children(el &cx.Element, ns string, local string) []cx.Node {
	mut out := []cx.Node{}
	for it in el.items {
		if it.is_element() && saml_el_is(it.element(), ns, local) {
			out << it
		}
	}
	return out
}
