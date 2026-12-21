@[has_globals]
module code

import cx

// stdlib_html.v — native primitives backing `cx-stdlib/html`
// (spec/03-approved/stdlib/html.md). Lenient WHATWG-style HTML parse into a CXDM
// element tree, HTML5 / XHTML serialization, safe-default + policy-driven
// sanitization, and tag-stripping text extraction. The module's [?def]
// bodies (stdlib_src_html, stdlib_bundle.v) forward here via
// stdlib_dispatch.v::stdlib_builtin.
//
// ── CX value model ──────────────────────────────────────────────────
//   parse returns a single document-root `[html-document …]` element
//   wrapping the recovered top-level element tree; HTML elements become
//   CXDM elements (name = lowercased tag), attributes become CXDM
//   attributes, character data become TextNodes. parse-fragment returns a
//   `name=''` sequence wrapper of the fragment's top-level nodes (no
//   document wrapper). serialize / serialize-xhtml / sanitize* (string
//   variants) / extract-text return a string scalar. sanitize-tree* return
//   an element tree.
//
// Errors are VALUES (mk_err, eval.v): CXER3900 E_HTML_PARSE_FAILED,
// CXER3901 E_HTML_POLICY_INVALID, CXER3902 E_HTML_SERIALIZE_FAILED (§5).
//
// html is pure — no process-global state, no `@[has_globals]`.
//
// RULED: CR-1/CR-2 (ledger/rulings_2026_08_30_codec_ring_layering.md, #1126) —
// the PARSE and SERIALIZE cores moved to Ring 0 (vcx/cx/html_codec.v): the
// tokenizer, the lenient tree builder, the void/raw-text/entity tables, the
// node serializer, and with them the registry adapters that used to reach the
// one registry through `code`'s init() overlay. What is LEFT here is layer 2,
// untouched by the move (TF-3): the module's nine verbs, argument extraction,
// the sanitizer and its policy reader, extract-text, and the ONE `!` →
// err-VALUE conversion (html_err_value). The Ring-0 core NEVER builds an err
// element — mk_err fires the §9.6 raise-stage observe hook, which is evaluator
// territory. Both lanes call the SAME cx.html_parse_roots /
// cx.html_serialize_node; there is no second implementation (codec.md §6).

// ── value builders ───────────────────────────────────────────────────

fn html_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn html_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('html', 'html-', 'string', n)
	return none
}

fn html_err_parse(msg string) cx.Node {
	return mk_err(cx.html_err_parse_code, 'E_HTML_PARSE_FAILED: ${msg}')
}

fn html_err_policy(msg string) cx.Node {
	return mk_err(cx.html_err_policy_code, 'E_HTML_POLICY_INVALID: ${msg}')
}

fn html_err_serialize(msg string) cx.Node {
	return mk_err(cx.html_err_serialize_code, 'E_HTML_SERIALIZE_FAILED: ${msg}')
}

// html_err_value is the ONE `!` → err-VALUE conversion at the ring boundary
// (RULED: CR-2), the same shape json's boundary uses. The Ring-0 core raises
// the TF-9 contract shape (`cx-err:CXER39xx E_HTML_CLASS: message`), so the
// first whitespace-delimited token is the code and the remainder is the
// message — exactly the split mk_err takes. mk_err lives here, not in Ring 0,
// because it fires the §9.6 raise-stage observe hook (evaluator territory): an
// err value born below the evaluator would bypass observation.
fn html_err_value(msg string) cx.Node {
	idx := msg.index(' ') or { return mk_err(cx.html_err_parse_code, msg) }
	ecode := msg[..idx]
	if !ecode.starts_with('cx-err:') {
		return mk_err(cx.html_err_parse_code, msg)
	}
	return mk_err(ecode, msg[idx + 1..])
}

// document-root wrapper name — defined in Ring 0 alongside the cores that
// treat it as a transparent container; spelled here for the verbs and the
// sanitizer.
const html_doc_root = cx.html_doc_root

// ── serialization entry ──────────────────────────────────────────────

// html_serialize is the entry for serialize / serialize-xhtml. The arg
// must be a CXDM element tree (the parse / sanitize-tree shape).
fn html_serialize(arg cx.Node, xhtml bool) cx.Node {
	// D7 — a transparent DocumentNode (e.g. from [$cx:parse]) serializes its
	// top-level children. Non-element prolog nodes (comments/PIs) drop out via
	// cx.html_serialize_node's `else` arm, matching HTML's comment handling.
	if arg.is_document_node() {
		arg_doc := arg.document_node()
		mut out := ''
		for c in arg_doc.prolog {
			out += cx.html_serialize_node(c, xhtml)
		}
		for c in arg_doc.elements {
			out += cx.html_serialize_node(c, xhtml)
		}
		return html_str(out)
	}
	if !arg.is_element() {
		return html_err_serialize('argument is not a CXDM element tree')
	}
	return html_str(cx.html_serialize_node(arg, xhtml))
}

// ── extract-text ─────────────────────────────────────────────────────

fn html_extract_collect(n cx.Node, mut parts []string) {
	match n.kind() {
		.text_node {
			n_txt := n.text_node()
			t := n_txt.value.trim_space()
			if t != '' {
				parts << t
			}
		}
		.element {
			n_el := n.element()
			if n_el.name == 'script' || n_el.name == 'style' {
				return
			}
			for it in n_el.items {
				html_extract_collect(it, mut parts)
			}
		}
		else {}
	}
}

fn html_extract_text(input string) cx.Node {
	roots := cx.html_parse_roots(input) or { return html_err_value(err.msg()) }
	mut parts := []string{}
	for r in roots {
		html_extract_collect(r, mut parts)
	}
	return html_str(parts.join(' '))
}

// ── sanitizer policy ─────────────────────────────────────────────────

fn html_default_allowed_tags_build() map[string]bool {
	return {
	'a':          true
	'abbr':       true
	'address':    true
	'b':          true
	'blockquote': true
	'br':         true
	'caption':    true
	'cite':       true
	'code':       true
	'col':        true
	'colgroup':   true
	'dd':         true
	'del':        true
	'dfn':        true
	'div':        true
	'dl':         true
	'dt':         true
	'em':         true
	'figcaption': true
	'figure':     true
	'h1':         true
	'h2':         true
	'h3':         true
	'h4':         true
	'h5':         true
	'h6':         true
	'hr':         true
	'i':          true
	'img':        true
	'ins':        true
	'kbd':        true
	'li':         true
	'mark':       true
	'ol':         true
	'p':          true
	'pre':        true
	'q':          true
	's':          true
	'samp':       true
	'small':      true
	'span':       true
	'strong':     true
	'sub':        true
	'sup':        true
	'table':      true
	'tbody':      true
	'td':         true
	'tfoot':      true
	'th':         true
	'thead':      true
	'time':       true
	'tr':         true
	'u':          true
	'ul':         true
	'var':        true
	'wbr':        true
	}
}

// global attributes allowed on any element.
fn html_global_attrs_build() map[string]bool {
	return {
	'class': true
	'id':    true
	'lang':  true
	'dir':   true
	}
}

// per-tag attribute allowlist (beyond globals).
fn html_tag_allows_attr(tag string, attr string) bool {
	if attr in html_global_attrs() {
		return true
	}
	match tag {
		'a' { return attr == 'href' || attr == 'title' }
		'img' { return attr in ['src', 'alt', 'width', 'height'] }
		'td', 'th' { return attr == 'colspan' || attr == 'rowspan' }
		'blockquote', 'q', 'del', 'ins' {
			if attr == 'cite' {
				return true
			}
			if (tag == 'del' || tag == 'ins') && attr == 'datetime' {
				return true
			}
			return false
		}
		'time' { return attr == 'datetime' }
		else { return false }
	}
}

// URL-bearing attributes whose value must pass scheme validation.
fn html_is_url_attr(attr string) bool {
	return attr == 'href' || attr == 'src' || attr == 'cite'
}

struct HtmlPolicy {
mut:
	allow_tags     map[string]bool // additive over default
	deny_tags      map[string]bool
	allow_attrs    map[string]bool // additive global attrs
	deny_attrs     map[string]bool
	url_schemes    map[string]bool // allowed URL schemes (replaces default if set_schemes)
	set_schemes    bool
	data_mimes     map[string]bool
	data_mimes_set bool // allow-data-mime clause present (even if empty → deny all)
	allow_css      bool
}

fn html_default_policy() HtmlPolicy {
	return HtmlPolicy{
		allow_css: true
	}
}

fn html_default_url_schemes_build() map[string]bool {
	return {
	'http':   true
	'https':  true
	'mailto': true
	}
}

fn html_default_data_mimes_build() map[string]bool {
	return {
	'image/png':  true
	'image/jpeg': true
	'image/gif':  true
	'image/webp': true
	}
}

// html_read_policy parses an `[html-policy …]` element into an HtmlPolicy,
// validating it. Returns an error VALUE (CXER3901) on a forbidden /
// malformed clause.
fn html_read_policy(n cx.Node) (HtmlPolicy, cx.Node, bool) {
	mut pol := html_default_policy()
	if !n.is_element() {
		return pol, html_err_policy('policy is not an [html-policy …] element'), true
	}
	el := n.element()
	if el.name != 'html-policy' {
		return pol, html_err_policy('expected [html-policy …], got [${el.name}]'), true
	}
	for clause in el.items {
		if !clause.is_element() {
			continue
		}
		ce := clause.element()
		toks := html_clause_tokens(ce)
		match ce.name {
			'allow-tags' {
				for t in toks {
					lt := t.to_lower()
					if lt == 'script' || lt == 'style' {
						return pol, html_err_policy('cannot re-allow forbidden tag <${lt}>'), true
					}
					pol.allow_tags[lt] = true
				}
			}
			'deny-tags' {
				for t in toks {
					pol.deny_tags[t.to_lower()] = true
				}
			}
			'allow-attributes' {
				for t in toks {
					lt := t.to_lower()
					if lt.starts_with('on') {
						return pol, html_err_policy('cannot re-allow event-handler attribute ${lt}'), true
					}
					pol.allow_attrs[lt] = true
				}
			}
			'deny-attributes' {
				for t in toks {
					pol.deny_attrs[t.to_lower()] = true
				}
			}
			'allow-url-schemes' {
				pol.set_schemes = true
				for t in toks {
					pol.url_schemes[t.to_lower()] = true
				}
			}
			'allow-data-mime' {
				pol.data_mimes_set = true
				for t in toks {
					lt := t.to_lower()
					if lt == 'text/html' || lt == 'image/svg+xml' {
						return pol, html_err_policy('data: MIME ${lt} can never be allowed'), true
					}
					pol.data_mimes[lt] = true
				}
			}
			'allow-css' {
				if toks.len > 0 {
					pol.allow_css = toks[0].to_lower() == 'true'
				}
			}
			else {
				return pol, html_err_policy('unknown policy clause [${ce.name}]'), true
			}
		}
	}
	return pol, cx.mk_element(cx.Element{}), false
}

// html_clause_tokens reads the bare-word / scalar tokens of a policy
// clause body (e.g. `[allow-tags table tr td]` → ['table','tr','td']).
fn html_clause_tokens(ce cx.Element) []string {
	mut out := []string{}
	for it in ce.items {
		match it.kind() {
			.text_node {
				it_txt := it.text_node()
				for w in it_txt.value.fields() {
					out << w
				}
			}
			.scalar_node {
				out << cx.scalar_value_str_public(it.scalar_value())
			}
			.element {
				it_el := it.element()
				// a bareword arg parses as a childless element [table]
				if it_el.items.len == 0 && it_el.attrs.len == 0 {
					out << it_el.name
				}
			}
			else {}
		}
	}
	return out
}

fn html_policy_allows_tag(pol HtmlPolicy, tag string) bool {
	if tag in pol.deny_tags {
		return false
	}
	if tag in html_default_allowed_tags() {
		return true
	}
	return tag in pol.allow_tags
}

fn html_policy_allows_attr(pol HtmlPolicy, tag string, attr string) bool {
	if attr in pol.deny_attrs {
		return false
	}
	// on* handlers are never allowed.
	if attr.starts_with('on') {
		return false
	}
	if html_tag_allows_attr(tag, attr) {
		return true
	}
	return attr in pol.allow_attrs
}

// html_url_scheme extracts the lowercased scheme of a URL value, or '' for
// a scheme-relative / relative URL.
fn html_url_scheme(url string) string {
	mut i := 0
	for i < url.len {
		c := url[i]
		if c == `:` {
			return url[..i].to_lower()
		}
		if (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
			|| (c >= `0` && c <= `9`) || c == `+` || c == `-` || c == `.` {
			i++
			continue
		}
		// no scheme (e.g. '/', '#', '?', or path char before ':')
		return ''
	}
	return ''
}

// html_url_allowed validates a URL-bearing attribute value against the
// policy's scheme + data: MIME rules.
fn html_url_allowed(pol HtmlPolicy, url string) bool {
	trimmed := url.trim_space()
	scheme := html_url_scheme(trimmed)
	if scheme == '' {
		// scheme-relative ('//host') or relative/anchor URL → allowed.
		return true
	}
	if scheme == 'data' {
		return html_data_url_allowed(pol, trimmed)
	}
	if scheme == 'javascript' {
		return false
	}
	schemes := if pol.set_schemes {
		// additive over default
		mut m := map[string]bool{}
		for k, _ in html_default_url_schemes() {
			m[k] = true
		}
		for k, _ in pol.url_schemes {
			m[k] = true
		}
		m
	} else {
		html_default_url_schemes().clone()
	}
	return scheme in schemes
}

// html_data_url_allowed checks a data: URL against the data: MIME
// allowlist. text/html and image/svg+xml are always denied.
fn html_data_url_allowed(pol HtmlPolicy, url string) bool {
	// data:<mime>[;...],<payload>
	rest := url[5..] // after 'data:'
	mut mime := rest
	if ci := rest.index(',') {
		mime = rest[..ci]
	}
	if sc := mime.index(';') {
		mime = mime[..sc]
	}
	mime = mime.trim_space().to_lower()
	if mime == 'text/html' || mime == 'image/svg+xml' {
		return false
	}
	mimes := if pol.data_mimes_set {
		pol.data_mimes.clone()
	} else {
		html_default_data_mimes().clone()
	}
	return mime in mimes
}

// ── inline-CSS sanitization ──────────────────────────────────────────

fn html_css_allowed_props_build() map[string]bool {
	return {
	'color':                true
	'background-color':     true
	'font-family':          true
	'font-size':            true
	'font-weight':          true
	'font-style':           true
	'font-variant':         true
	'text-align':           true
	'text-decoration':      true
	'line-height':          true
	'letter-spacing':       true
	'white-space':          true
	'margin':               true
	'margin-top':           true
	'margin-right':         true
	'margin-bottom':        true
	'margin-left':          true
	'padding':              true
	'padding-top':          true
	'padding-right':        true
	'padding-bottom':       true
	'padding-left':         true
	'border':               true
	'border-top':           true
	'border-right':         true
	'border-bottom':        true
	'border-left':          true
	'border-color':         true
	'border-width':         true
	'border-style':         true
	'border-radius':        true
	'width':                true
	'height':               true
	'max-width':            true
	'max-height':           true
	'display':              true
	'vertical-align':       true
	'list-style':           true
	'list-style-type':      true
	'list-style-position':  true
	}
}

// html_sanitize_css filters a `style` declaration list to the property
// allowlist + value validation, re-serializing in canonical form
// (`prop:value;prop:value`, lowercased property, no trailing `;`).
fn html_sanitize_css(style string) string {
	mut kept := []string{}
	for decl in style.split(';') {
		d := decl.trim_space()
		if d == '' {
			continue
		}
		ci := d.index(':') or { continue }
		prop := d[..ci].trim_space().to_lower()
		val := d[ci + 1..].trim_space()
		if prop !in html_css_allowed_props() {
			continue
		}
		if !html_css_value_ok(prop, val) {
			continue
		}
		kept << prop + ':' + val
	}
	return kept.join(';')
}

fn html_css_value_ok(prop string, val string) bool {
	lv := val.to_lower()
	if lv.contains('expression(') {
		return false
	}
	if lv.contains('behavior') || lv.contains('-moz-binding') {
		return false
	}
	if val.contains('<') {
		return false
	}
	if prop == 'position' && (lv.contains('fixed') || lv.contains('sticky')) {
		return false
	}
	if lv.contains('url(') {
		// url() target must use a safe scheme
		idx := lv.index('url(') or { return true }
		mut inner := lv[idx + 4..]
		if cp := inner.index(')') {
			inner = inner[..cp]
		}
		inner = inner.trim(' \t\'"')
		sch := html_url_scheme(inner)
		if sch == 'javascript' || sch == 'data' {
			return false
		}
	}
	return true
}

// ── tree sanitization ────────────────────────────────────────────────

// html_sanitize_nodes filters a node list per policy, returning the kept
// (possibly rewritten) nodes. Disallowed elements are dropped WITH their
// content for script/style/svg/math; other disallowed elements are
// dropped but — per a conservative reading we drop the whole subtree for
// non-allowlisted tags (the spec lists svg/math content-drop; an
// unrecognized tag is dropped, and the corpus only asserts content-drop
// for script/style/svg). To stay faithful to the fixtures (svg dropped
// with content), non-allowlisted elements are dropped entirely.
fn html_sanitize_nodes(nodes []cx.Node, pol HtmlPolicy) []cx.Node {
	mut out := []cx.Node{}
	for n in nodes {
		match n.kind() {
			.text_node {
				out << n
			}
			.scalar_node {
				out << n
			}
			.element {
				n_el := n.element()
				if n_el.name == html_doc_root || n_el.name == '' {
					// transparent wrapper: recurse, keep wrapper
					inner := html_sanitize_nodes(n_el.items, pol)
					out << cx.mk_element(cx.Element{
						name:  n_el.name
						items: inner
					})
					continue
				}
				if !html_policy_allows_tag(pol, n_el.name) {
					// dropped entirely (with content) — script/style/svg/math
					// and any unrecognized tag.
					continue
				}
				mut kept_attrs := []cx.Attribute{}
				for a in n_el.attrs {
					aval := cx.scalar_value_str_public(a.value)
					// `style` is governed by the inline-CSS policy, not the
					// element attribute allowlist.
					if a.name == 'style' {
						// on* check still applies via the generic guard below;
						// style itself is never an on* handler.
						if a.name in pol.deny_attrs {
							continue
						}
						if !pol.allow_css {
							continue
						}
						cleaned := html_sanitize_css(aval)
						if cleaned == '' {
							continue
						}
						kept_attrs << cx.Attribute{
							name:  'style'
							value: cx.sv_of(cleaned)
						}
						continue
					}
					if !html_policy_allows_attr(pol, n_el.name, a.name) {
						continue
					}
					if html_is_url_attr(a.name) {
						if !html_url_allowed(pol, aval) {
							continue
						}
					}
					kept_attrs << cx.Attribute{
						name:  a.name
						value: cx.sv_of(aval)
					}
				}
				inner := html_sanitize_nodes(n_el.items, pol)
				out << cx.mk_element(cx.Element{
					name:  n_el.name
					attrs: kept_attrs
					items: inner
				})
			}
			else {}
		}
	}
	return out
}

// html_sanitize_tree applies a policy to a parsed tree, returning a new
// tree. The root wrapper is preserved.
fn html_sanitize_tree(tree cx.Node, pol HtmlPolicy) cx.Node {
	res := html_sanitize_nodes([tree], pol)
	if res.len == 1 {
		return res[0]
	}
	// wrapper was dropped (shouldn't happen for a real root) → re-wrap
	return cx.mk_element(cx.Element{
		name:  html_doc_root
		items: res
	})
}

// ── public dispatch ──────────────────────────────────────────────────

// html_serializing_primitives — the verbs that project `args[0]` (a tree) to
// HTML text or bytes. The #1147 guard's roster for this module. The sanitize /
// extract-text verbs are NOT here: they answer with a TREE or with text
// derived from one, and their own kind checks own that surface.
const html_serializing_primitives = ['html-serialize', 'html-serialize-xhtml', 'html-emit-bytes']

fn html_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// #1147: html's serializer is dedicated and chained ahead of the registry
	// (stdlib_dispatch.v), so `[$html:emit …]` — which routes to
	// `html-serialize` — never reached cx.codec_emit_node's guard. Measured
	// before this: `'<__cx_closure__></__cx_closure__>'`.
	if name in html_serializing_primitives && args.len >= 1 {
		if r := refuse_fn_value_at_emit(args[0]) {
			return r
		}
		if e := propagate_err_at_emit(args[0]) {
			return e
		}
	}
	match name {
		'html-parse' {
			s := html_arg_str(args[0]) or { return html_err_parse('non-string input') }
			roots := cx.html_parse_roots(s) or { return html_err_value(err.msg()) }
			return cx.mk_element(cx.Element{
				name:  html_doc_root
				items: roots
			})
		}
		'html-parse-fragment' {
			s := html_arg_str(args[0]) or { return html_err_parse('non-string input') }
			roots := cx.html_parse_roots(s) or { return html_err_value(err.msg()) }
			return cx.mk_element(cx.Element{
				name:  ''
				items: roots
			})
		}
		'html-serialize' {
			return html_serialize(args[0], false)
		}
		'html-emit-bytes' {
			// #1115: the auto-derived bytes half — serialize, then UTF-8.
			out := html_serialize(args[0], false)
			if s := html_arg_str(out) {
				return bytes_node(s.bytes())
			}
			return out // err passthrough
		}
		'html-parse-bytes' {
			// #1115: bytes in, decoded at the ONE text-codec encoding boundary
			// (#1117 — invalid UTF-8 refuses, a UTF-8 BOM is dropped), then the
			// ordinary parse. No second reader.
			s := html_arg_str(args[0]) or { return html_err_parse('non-bytes input') }
			src := cx.codec_text_boundary('HTML', s) or { return html_err_parse(err.msg()) }
			roots := cx.html_parse_roots(src) or { return html_err_value(err.msg()) }
			return cx.mk_element(cx.Element{
				name:  html_doc_root
				items: roots
			})
		}
		'html-serialize-xhtml' {
			return html_serialize(args[0], true)
		}
		'html-extract-text' {
			// Accepts either a raw HTML string (parse, then strip) or an
			// already-parsed CXDM element tree (the parse / serialize-round-
			// trip composition the conformance corpus exercises, §6).
			a0 := args[0]
			if a0.is_element() {
				mut parts := []string{}
				html_extract_collect(a0, mut parts)
				return html_str(parts.join(' '))
			}
			s := html_arg_str(a0) or { return html_err_parse('non-string input') }
			return html_extract_text(s)
		}
		'html-sanitize' {
			s := html_arg_str(args[0]) or { return html_err_parse('non-string input') }
			roots := cx.html_parse_roots(s) or { return html_err_value(err.msg()) }
			tree := cx.Element{
				name:  html_doc_root
				items: roots
			}
			cleaned := html_sanitize_tree(cx.mk_element(tree), html_default_policy())
			return html_str(cx.html_serialize_node(cleaned, false))
		}
		'html-sanitize-with-policy' {
			s := html_arg_str(args[0]) or { return html_err_parse('non-string input') }
			pol, errnode, is_err := html_read_policy(args[1])
			if is_err {
				return errnode
			}
			roots := cx.html_parse_roots(s) or { return html_err_value(err.msg()) }
			tree := cx.Element{
				name:  html_doc_root
				items: roots
			}
			cleaned := html_sanitize_tree(cx.mk_element(tree), pol)
			return html_str(cx.html_serialize_node(cleaned, false))
		}
		'html-sanitize-tree' {
			if !args[0].is_element() {
				return html_err_serialize('argument is not a CXDM element tree')
			}
			return html_sanitize_tree(args[0], html_default_policy())
		}
		'html-sanitize-tree-with-policy' {
			if !args[0].is_element() {
				return html_err_serialize('argument is not a CXDM element tree')
			}
			pol, errnode, is_err := html_read_policy(args[1])
			if is_err {
				return errnode
			}
			return html_sanitize_tree(args[0], pol)
		}
		else {
			return none
		}
	}
}

// ── bundled module source ────────────────────────────────────────────
//
// stdlib_src_html is the `cx-stdlib/html` [?def] surface (spec §3). Every
// body forwards to a native `html-`-prefixed primitive
// (html_stdlib_builtin, above); WHATWG parse / serialize / sanitize are
// not expressible in pure CX. All nine functions are pure (§2.4).
//
// NOTE: this const is $embed_file-d from stdlib/html.cx — edit that file.

// ── the registry entry moved with the core (RULED: CR-1, #1126) ──────────────
//
// html_codec_parse / html_codec_emit used to live here and reach the one
// registry through `code`'s init() overlay (#1115). They are Ring-0 now
// (vcx/cx/html_codec.v) and ride the BASE codec table, so `cx --from=html`,
// the C ABI and convert_by_name behave identically in EVERY artifact — not
// only in the ones that link `code`. codec.md §4 has listed html as a
// full-contract codec since the contract was written; the data profile's CLI
// answered `unknown source format: html` the whole time.

// ── tables built on first use (cx-core-code#63): a const map is built before
//    main by every program; these are read only by the verbs that need them. ──

__global g_html_default_allowed_tags voidptr

// html_default_allowed_tags is built on first use and published once (cx-core-code#63).
fn html_default_allowed_tags() map[string]bool {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_html_default_allowed_tags) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]bool(voidptr(p))) }
	}
	m := &map[string]bool{}
	unsafe {
		*m = html_default_allowed_tags_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_html_default_allowed_tags) }, voidptr(m))
	return *m
}

__global g_html_global_attrs voidptr

// html_global_attrs is built on first use and published once (cx-core-code#63).
fn html_global_attrs() map[string]bool {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_html_global_attrs) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]bool(voidptr(p))) }
	}
	m := &map[string]bool{}
	unsafe {
		*m = html_global_attrs_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_html_global_attrs) }, voidptr(m))
	return *m
}

__global g_html_default_url_schemes voidptr

// html_default_url_schemes is built on first use and published once (cx-core-code#63).
fn html_default_url_schemes() map[string]bool {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_html_default_url_schemes) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]bool(voidptr(p))) }
	}
	m := &map[string]bool{}
	unsafe {
		*m = html_default_url_schemes_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_html_default_url_schemes) }, voidptr(m))
	return *m
}

__global g_html_default_data_mimes voidptr

// html_default_data_mimes is built on first use and published once (cx-core-code#63).
fn html_default_data_mimes() map[string]bool {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_html_default_data_mimes) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]bool(voidptr(p))) }
	}
	m := &map[string]bool{}
	unsafe {
		*m = html_default_data_mimes_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_html_default_data_mimes) }, voidptr(m))
	return *m
}

__global g_html_css_allowed_props voidptr

// html_css_allowed_props is built on first use and published once (cx-core-code#63).
fn html_css_allowed_props() map[string]bool {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_html_css_allowed_props) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]bool(voidptr(p))) }
	}
	m := &map[string]bool{}
	unsafe {
		*m = html_css_allowed_props_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_html_css_allowed_props) }, voidptr(m))
	return *m
}
