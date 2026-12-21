@[has_globals]
module cx

import strings
import sync.stdatomic

// html_codec.v — the HTML parse/serialize CORE, Ring-0.
//
// RULED: CR-1 (ledger/rulings_2026_08_30_codec_ring_layering.md, #1126): every
// registered codec's text parse/emit core is Ring-0 BY CONTRACT. These two
// cores used to live in `vcx/code/stdlib_html.v`, which `cx` cannot import, so
// `html` reached the one registry through a runtime OVERLAY that `code`'s
// init() populated (#1115). Any artifact that does not link `code` — the
// shipped `data` profile's CLI, libcx-core — therefore had no html codec at
// all, while codec.md §4 listed html as a full-contract codec. Nothing in
// either core ever needed Ring 1: their ONLY upward dependency was
// error-value construction.
//
// RULED: CR-2 — the core speaks V `!` errors. It NEVER constructs an err
// element: `mk_err` fires the §9.6 raise-stage observe hook, which is
// evaluator territory. The Ring-1 boundary (`html_err_value`,
// vcx/code/stdlib_html.v) converts `!` → err value exactly once, in one
// direction.
//
// D16 (ledger/matrix_2026_08_30_format_surface.md) — the nesting guard. The
// html row read **unverified**, and the probe found the surface killable: a
// 50k-deep `<div>` document through `--from=html` was a SIGSEGV (RC=139), and
// so was 20k. The tokenizer and the tree builder are both structurally
// iterative — the builder keeps an explicit frame stack — so the crash is
// downstream, in the recursive consumers of the tree the parser hands back
// (the CX / json / html emitters). That is exactly the hole #1106 closed for
// xml/yaml/toml: a reader that accepts unbounded nesting from untrusted input
// makes every recursive consumer a stack-overflow vector. So html joins the
// SHARED ruled bound (limits.md §2, `max_recursion_depth` = 64) and refuses
// by name instead, in the format's own band:
//
//     cx-err:CXER3900 E_HTML_PARSE_FAILED: element nesting exceeds limit (64)
//
// ── CX value model (html.md) ─────────────────────────────────────────
//   HTML elements become CXDM elements (name = lowercased tag), attributes
//   become CXDM attributes, character data become TextNodes. The registry
//   parse half wraps the recovered roots in the `[html-document …]` root.

// ── error codes (html.md §5) ─────────────────────────────────────────
//
// The `_code` suffix is deliberate: Ring 1 keeps same-stemmed err-VALUE
// BUILDERS (`html_err_parse(msg)` → mk_err), and a bare `html_err_parse` in
// both layers meaning two different things is how a reader loses the thread.
// The suffix says "this is the code string" at every use site.
pub const html_err_parse_code = 'cx-err:CXER3900' // E_HTML_PARSE_FAILED
pub const html_err_policy_code = 'cx-err:CXER3901' // E_HTML_POLICY_INVALID
pub const html_err_serialize_code = 'cx-err:CXER3902' // E_HTML_SERIALIZE_FAILED

// document-root wrapper name. parse returns this so CXPath '//a' on the
// parse result reaches the recovered elements (descendant-or-self of the
// root). The sanitizer / serializer treat it as a transparent container.
pub const html_doc_root = 'html-document'

// ── HTML structural tables ───────────────────────────────────────────

// void elements emit no end tag and have no children (WHATWG §13.1.2).
const html_void_tags = {
	'area':   true
	'base':   true
	'br':     true
	'col':    true
	'embed':  true
	'hr':     true
	'img':    true
	'input':  true
	'link':   true
	'meta':   true
	'param':  true
	'source': true
	'track':  true
	'wbr':    true
}

// raw-text elements: content up to the matching end tag is literal text
// (no nested markup). script/style additionally are dropped wholesale by
// the sanitizer + extract-text.
const html_rawtext_tags = {
	'script':   true
	'style':    true
	'textarea': true
	'title':    true
}

fn html_is_void(tag string) bool {
	return tag in html_void_tags
}

// ── tokenizer ────────────────────────────────────────────────────────

enum HtmlTokKind {
	text
	start_tag
	end_tag
	comment
	doctype
}

struct HtmlAttr {
	name  string
	value string
}

struct HtmlToken {
	kind         HtmlTokKind
	name         string // tag name (lowercased) or text content
	attrs        []HtmlAttr
	self_closing bool
}

fn html_is_space(c u8) bool {
	return c == ` ` || c == `\t` || c == `\n` || c == `\r` || c == `\f`
}

fn html_is_tagname_char(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
		|| (c >= `0` && c <= `9`) || c == `-` || c == `_` || c == `:`
}

// html_tokenize scans the input into a flat token stream. Lenient: a
// stray `<` not beginning a tag is emitted as text; unterminated tags are
// recovered at end of input. Raw-text elements consume their content as a
// single text token up to the matching end tag.
fn html_tokenize(input string) []HtmlToken {
	mut toks := []HtmlToken{}
	mut i := 0
	n := input.len
	for i < n {
		c := input[i]
		if c == `<` {
			// Comment / doctype / bogus comment.
			if i + 3 < n && input[i + 1] == `!` && input[i + 2] == `-` && input[i + 3] == `-` {
				// comment: up to '-->'
				mut j := i + 4
				for j + 2 < n && !(input[j] == `-` && input[j + 1] == `-` && input[j + 2] == `>`) {
					j++
				}
				end := if j + 2 < n { j + 3 } else { n }
				toks << HtmlToken{ kind: .comment }
				i = end
				continue
			}
			if i + 1 < n && input[i + 1] == `!` {
				// doctype / bogus declaration: up to '>'
				mut j := i + 2
				for j < n && input[j] != `>` {
					j++
				}
				toks << HtmlToken{ kind: .doctype }
				i = if j < n { j + 1 } else { n }
				continue
			}
			// End tag </name ...>
			if i + 1 < n && input[i + 1] == `/` {
				mut j := i + 2
				start := j
				for j < n && html_is_tagname_char(input[j]) {
					j++
				}
				name := input[start..j].to_lower()
				// skip to '>'
				for j < n && input[j] != `>` {
					j++
				}
				i = if j < n { j + 1 } else { n }
				if name != '' {
					toks << HtmlToken{ kind: .end_tag, name: name }
				}
				continue
			}
			// Start tag <name attrs ...>
			if i + 1 < n && ((input[i + 1] >= `a` && input[i + 1] <= `z`)
				|| (input[i + 1] >= `A` && input[i + 1] <= `Z`)) {
				mut j := i + 1
				start := j
				for j < n && html_is_tagname_char(input[j]) {
					j++
				}
				tag := input[start..j].to_lower()
				mut attrs := []HtmlAttr{}
				mut self_closing := false
				// parse attributes
				for j < n {
					// skip whitespace
					for j < n && html_is_space(input[j]) {
						j++
					}
					if j >= n {
						break
					}
					if input[j] == `>` {
						j++
						break
					}
					if input[j] == `/` {
						// self-closing marker (or stray slash)
						if j + 1 < n && input[j + 1] == `>` {
							self_closing = true
							j += 2
							break
						}
						j++
						continue
					}
					// attribute name
					astart := j
					for j < n && !html_is_space(input[j]) && input[j] != `=`
						&& input[j] != `>` && input[j] != `/` {
						j++
					}
					aname := input[astart..j].to_lower()
					mut aval := ''
					// skip whitespace before '='
					mut k := j
					for k < n && html_is_space(input[k]) {
						k++
					}
					if k < n && input[k] == `=` {
						k++
						for k < n && html_is_space(input[k]) {
							k++
						}
						if k < n && (input[k] == `"` || input[k] == `'`) {
							q := input[k]
							k++
							vstart := k
							for k < n && input[k] != q {
								k++
							}
							aval = input[vstart..k]
							if k < n {
								k++
							}
						} else {
							vstart := k
							for k < n && !html_is_space(input[k]) && input[k] != `>` {
								k++
							}
							aval = input[vstart..k]
						}
						j = k
					}
					if aname != '' {
						attrs << HtmlAttr{ name: aname, value: html_decode_entities(aval) }
					}
				}
				// raw-text element: consume content as a single text token
				if tag in html_rawtext_tags && !self_closing {
					close := '</' + tag
					mut e := j
					mut found := -1
					for e + close.len <= n {
						if input[e..e + close.len].to_lower() == close {
							found = e
							break
						}
						e++
					}
					content_end := if found >= 0 { found } else { n }
					raw := input[j..content_end]
					toks << HtmlToken{ kind: .start_tag, name: tag, attrs: attrs }
					if raw.len > 0 {
						toks << HtmlToken{ kind: .text, name: raw }
					}
					if found >= 0 {
						// advance past the end tag '>'
						mut m := found + close.len
						for m < n && input[m] != `>` {
							m++
						}
						i = if m < n { m + 1 } else { n }
						toks << HtmlToken{ kind: .end_tag, name: tag }
					} else {
						i = n
						toks << HtmlToken{ kind: .end_tag, name: tag }
					}
					continue
				}
				toks << HtmlToken{ kind: .start_tag, name: tag, attrs: attrs, self_closing: self_closing }
				i = j
				continue
			}
			// stray '<' — literal text
			toks << HtmlToken{ kind: .text, name: '<' }
			i++
			continue
		}
		// text run up to next '<'
		start := i
		for i < n && input[i] != `<` {
			i++
		}
		raw := input[start..i]
		toks << HtmlToken{ kind: .text, name: html_decode_entities(raw) }
	}
	return toks
}

// ── tree builder (lenient recovery) ──────────────────────────────────
//
// A pragmatic subset of the WHATWG tree-construction algorithm covering
// the recovery the conformance corpus exercises: implied close of
// auto-closing block elements (<p>, <li>), unclosed-tag closing at EOF,
// and ignoring stray end tags. Implied <html>/<head>/<body> are NOT
// materialised as wrapper nodes — the spec's observable contracts are
// expressed via the recovered element tree and text, and the document
// root wrapper ([html-document]) stands in as the single queryable root.

// tags whose open instance is implicitly closed by a sibling start tag.
fn html_implies_close(open string, next string) bool {
	if open == 'p' {
		// a <p> is closed by a following block-level start tag
		return next in ['p', 'div', 'ul', 'ol', 'li', 'table', 'blockquote',
			'pre', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'hr', 'figure',
			'dl', 'address', 'section', 'article', 'header', 'footer']
	}
	if open == 'li' {
		return next == 'li'
	}
	if open == 'dt' || open == 'dd' {
		return next == 'dt' || next == 'dd'
	}
	if open in ['td', 'th'] {
		return next in ['td', 'th', 'tr']
	}
	if open == 'tr' {
		return next == 'tr'
	}
	if open in ['thead', 'tbody', 'tfoot'] {
		return next in ['thead', 'tbody', 'tfoot']
	}
	if open == 'option' {
		return next == 'option'
	}
	return false
}

struct HtmlBuildFrame {
mut:
	name  string
	attrs []Attribute
	items []Node
}

// html_build_tree turns the token stream into top-level CXDM nodes.
//
// D16: the open-element stack is bounded by the SHARED ruled nesting limit
// (limits.md §2, max_recursion_depth = 64) — see the file header. The check
// sits where a frame is PUSHED, so `stack.len` is the depth already open and
// the frame about to be added would be depth `stack.len + 1`.
fn html_build_tree(toks []HtmlToken) ![]Node {
	mut roots := []Node{}
	mut stack := []HtmlBuildFrame{}

	close_top := fn (mut stack []HtmlBuildFrame, mut roots []Node) {
		if stack.len == 0 {
			return
		}
		top := stack.pop()
		el := Element{
			name:  top.name
			attrs: top.attrs
			items: top.items
		}
		if stack.len > 0 {
			stack[stack.len - 1].items << mk_element(el)
		} else {
			roots << mk_element(el)
		}
	}

	push_node := fn (mut stack []HtmlBuildFrame, mut roots []Node, node Node) {
		if stack.len > 0 {
			stack[stack.len - 1].items << node
		} else {
			roots << node
		}
	}

	for tok in toks {
		match tok.kind {
			.text {
				if tok.name.len > 0 {
					push_node(mut stack, mut roots, mk_text(tok.name))
				}
			}
			.comment, .doctype {
				// dropped — not represented in the CXDM tree
			}
			.start_tag {
				// implied-close of auto-closing open elements
				for stack.len > 0 && html_implies_close(stack[stack.len - 1].name, tok.name) {
					close_top(mut stack, mut roots)
				}
				mut cattrs := []Attribute{}
				for a in tok.attrs {
					cattrs << Attribute{
						name:  a.name
						value: sv_of(a.value)
					}
				}
				if html_is_void(tok.name) || tok.self_closing {
					el := Element{
						name:  tok.name
						attrs: cattrs
					}
					push_node(mut stack, mut roots, mk_element(el))
				} else {
					if stack.len >= max_recursion_depth {
						return error('${html_err_parse_code} E_HTML_PARSE_FAILED: element nesting exceeds limit (${max_recursion_depth})')
					}
					stack << HtmlBuildFrame{
						name:  tok.name
						attrs: cattrs
					}
				}
			}
			.end_tag {
				// find the nearest matching open element; close down to it.
				mut found := -1
				for k := stack.len - 1; k >= 0; k-- {
					if stack[k].name == tok.name {
						found = k
						break
					}
				}
				if found >= 0 {
					for stack.len > found {
						close_top(mut stack, mut roots)
					}
				}
				// stray end tag with no matching open → ignored
			}
		}
	}
	// close any still-open elements at EOF
	for stack.len > 0 {
		close_top(mut stack, mut roots)
	}
	return roots
}

// html_parse_roots tokenizes + builds the recovered top-level node list.
// The ONE reader both the registry lane (html_codec_parse) and the Ring-1
// module verbs (`[$html:parse]`, sanitize*, extract-text) call — there is no
// second implementation (codec.md §6).
pub fn html_parse_roots(input string) ![]Node {
	return html_build_tree(html_tokenize(input))!
}

// ── entity decode ────────────────────────────────────────────────────

const html_named_entities = {
	'amp':    '&'
	'lt':     '<'
	'gt':     '>'
	'quot':   '"'
	'apos':   "'"
	'nbsp':   ' '
	'copy':   '©'
	'reg':    '®'
	'trade':  '™'
	'hellip': '…'
	'mdash':  '—'
	'ndash':  '–'
	'lsquo':  '‘'
	'rsquo':  '’'
	'ldquo':  '“'
	'rdquo':  '”'
	'laquo':  '«'
	'raquo':  '»'
	'times':  '×'
	'divide': '÷'
	'deg':    '°'
	'pound':  '£'
	'euro':   '€'
	'cent':   '¢'
	'yen':    '¥'
	'sect':   '§'
	'para':   '¶'
	'middot': '·'
	'bull':   '•'
	'dagger': '†'
	'permil': '‰'
	'micro':  'µ'
	'frac12': '½'
	'frac14': '¼'
	'frac34': '¾'
	'sup2':   '²'
	'sup3':   '³'
	'plusmn': '±'
}

fn html_codepoint_to_utf8(cp int) string {
	if cp <= 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) {
		return '�'
	}
	return utf32_to_str(u32(cp))
}

// html_decode_entities resolves named (&amp;) and numeric (&#65; / &#x41;)
// references. An unrecognized or malformed reference is left verbatim
// (browsers preserve a bare '&').
fn html_decode_entities(s string) string {
	if !s.contains('&') {
		return s
	}
	mut out := []u8{}
	mut i := 0
	n := s.len
	for i < n {
		if s[i] != `&` {
			out << s[i]
			i++
			continue
		}
		// find ';' within a bounded window
		mut semi := -1
		mut j := i + 1
		for j < n && j < i + 32 {
			if s[j] == `;` {
				semi = j
				break
			}
			j++
		}
		if semi < 0 {
			out << s[i]
			i++
			continue
		}
		body := s[i + 1..semi]
		if body.len == 0 {
			out << s[i]
			i++
			continue
		}
		if body[0] == `#` {
			mut cp := 0
			mut ok := false
			if body.len > 1 && (body[1] == `x` || body[1] == `X`) {
				hex := body[2..]
				if hex.len > 0 {
					ok = true
					for hc in hex {
						d := html_hex_digit(hc) or {
							ok = false
							break
						}
						cp = cp * 16 + d
					}
				}
			} else {
				dec := body[1..]
				if dec.len > 0 {
					ok = true
					for dc in dec {
						if dc < `0` || dc > `9` {
							ok = false
							break
						}
						cp = cp * 10 + int(dc - `0`)
					}
				}
			}
			if ok {
				out << html_codepoint_to_utf8(cp).bytes()
				i = semi + 1
				continue
			}
		} else if rep := html_named_entities[body] {
			out << rep.bytes()
			i = semi + 1
			continue
		}
		// unrecognized — keep the '&' literally and continue from next char
		out << s[i]
		i++
	}
	return out.bytestr()
}

fn html_hex_digit(c u8) ?int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a` + 10)
	}
	if c >= `A` && c <= `F` {
		return int(c - `A` + 10)
	}
	return none
}

// ── serialization ────────────────────────────────────────────────────

// html_escape_text escapes text-node content for HTML output (&, <, >).
fn html_escape_text(s string) string {
	mut sb := strings.new_builder(s.len + 8)
	html_write_escaped(mut sb, s, false)
	return sb.str()
}

// html_escape_attr escapes an attribute value for double-quoted output.
fn html_escape_attr(s string) string {
	mut sb := strings.new_builder(s.len + 8)
	html_write_escaped(mut sb, s, true)
	return sb.str()
}

// html_write_escaped writes `s` escaped — & < > in text, & " in an attribute
// value — copying the runs between the bytes that need it.
fn html_write_escaped(mut sb strings.Builder, s string, attr bool) {
	mut run := 0
	for i in 0 .. s.len {
		b := s[i]
		rep := match b {
			`&` { '&amp;' }
			`<` { if attr { '' } else { '&lt;' } }
			`>` { if attr { '' } else { '&gt;' } }
			`"` { if attr { '&quot;' } else { '' } }
			else { '' }
		}
		if rep == '' {
			continue
		}
		if i > run {
			unsafe { sb.write_ptr(s.str + run, i - run) }
		}
		sb.write_string(rep)
		run = i + 1
	}
	if s.len > run {
		unsafe { sb.write_ptr(s.str + run, s.len - run) }
	}
}

// html_serialize_node serializes one CXDM node to HTML. xhtml=true emits
// XML-well-formed output (void elements self-close). The ONE writer both the
// registry lane (html_codec_emit) and the Ring-1 module verbs
// (`[$html:serialize]`, `serialize-xhtml`, sanitize*) call.
pub fn html_serialize_node(n Node, xhtml bool) string {
	// cx-private#1836 L4: the builder is sized from the last page this
	// process wrote (a hint: a page renders the same however its buffer
	// grew), so a template page of 5 KB is written without three regrowths
	hint := int(stdatomic.load_i64(&html_last_len))
	mut sb := strings.new_builder(if hint > 1024 && hint <= 1048576 { hint + hint / 8 } else { 1024 })
	html_serialize_into(mut sb, n, xhtml)
	stdatomic.store_i64(&html_last_len, i64(sb.len))
	return sb.str()
}

__global html_last_len = i64(0)

// sb_put appends one byte, stored in place when the buffer has room
// (cx-private#1836 L4: the builder's own write_u8 is the generic array
// push, a memcpy of one element; a single-character write_string is a
// push_many) — the serializer's `<`, `>`, space and quote bytes
@[inline]
pub fn sb_put(mut sb strings.Builder, c u8) {
	if sb.len < sb.cap {
		unsafe {
			(&u8(sb.data))[sb.len] = c
			sb.len = sb.len + 1
		}
		return
	}
	sb.write_u8(c)
}

// html_serialize_into writes the node into one builder (cx-private#1869: each
// node answered its own string and its parent concatenated them, so a page
// was copied once per level of nesting).
fn html_serialize_into(mut sb strings.Builder, n Node, xhtml bool) {
	match n.kind() {
		.text_node {
			html_write_escaped(mut sb, n.text_node().value, false)
		}
		.scalar_node {
			html_write_escaped(mut sb, scalar_value_str_public(n.scalar_node().value), false)
		}
		.element {
			e := n.element()
			// transparent document-root / sequence wrappers: serialize
			// children only.
			if e.name == html_doc_root || e.name == '' || e.name == '__cx_seq__' {
				for it in e.items {
					html_serialize_into(mut sb, it, xhtml)
				}
				return
			}
			tag := e.name
			sb_put(mut sb, `<`)
			sb.write_string(tag)
			for a in e.attrs {
				sb_put(mut sb, ` `)
				sb.write_string(a.name)
				sb.write_string('="')
				html_write_escaped(mut sb, scalar_value_str_public(a.value), true)
				sb_put(mut sb, `"`)
			}
			if html_is_void(tag) {
				sb.write_string(if xhtml { '/>' } else { '>' })
				return
			}
			sb_put(mut sb, `>`)
			for it in e.items {
				html_serialize_into(mut sb, it, xhtml)
			}
			sb.write_string('</')
			sb.write_string(tag)
			sb_put(mut sb, `>`)
		}
		else {}
	}
}

// ── registry adapters (codec.md §6) ──────────────────────────────────

// html_codec_parse is the registry's `html` parse half.
//
// D17: the input crosses the ONE §0.4 encoding boundary (codec_text_boundary)
// before a byte is tokenized — a UTF-16/32 BOM or invalid UTF-8 refuses BY
// NAME there, exactly as every other text codec's parse half does.
fn html_codec_parse(src string) !ParseResult {
	roots := html_parse_roots(codec_text_boundary('HTML', src)!)!
	return ParseResult{
		single:   Document{
			elements: [mk_element(Element{ name: html_doc_root, items: roots })]
		}
		is_multi: false
	}
}

// html_codec_emit adapts the serializer to the registry's emit signature.
// `lossless` has no html image and is ignored — the registry's `lossless` flag
// is left false for this codec, so convert_by_name refuses `--lossless` here by
// name rather than accepting it as a silent no-op (conversions.md §0.2).
fn html_codec_emit(res ParseResult, lossless bool) !string {
	doc := res.single or { return error('html: no document') }
	if doc.elements.len == 0 {
		return ''
	}
	mut parts := []string{}
	for n in doc.elements {
		parts << html_serialize_node(n, false)
	}
	return parts.join('')
}
