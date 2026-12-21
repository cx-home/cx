module code

import cx

// stdlib_url.v — native primitives backing `cx-stdlib/url`
// (spec/03-approved/stdlib/url.md). RFC 3986 generic parse/build plus the WHATWG and
// lenient parse modes, component percent-encoding (§2.2), query-string
// codec (§3.3), reference resolution (§3.4), and the canonicalization
// contract (§4.3). The module's `[?def]` bodies (stdlib_src_url,
// stdlib_bundle.v) forward here via stdlib_dispatch.v::stdlib_builtin.
//
// ── CX value model ──────────────────────────────────────────────────
//   A parsed URL is an `[url …]` element with child elements named
//   scheme / userinfo / host / port / path / query / fragment, each
//   carrying a single string-scalar body (§2). Components absent from
//   the input are omitted. parse* return this element; build / build-raw
//   / normalize / encode / decode / join return a string scalar;
//   is-absolute a bool; query-parse a map value (sequence values for
//   repeated keys); query-encode a string.
//
// Errors are VALUES (mk_err, eval.v): CXER1400 E_URL_MALFORMED,
// CXER1401 E_URL_INVALID_PERCENT, CXER1402 E_URL_IDN_INVALID,
// CXER1403 E_URL_SCHEME_REQUIRED (§5). The runner matches the bare code
// string against `out-err`.
//
// url is pure — no process-global state, no `@[has_globals]`.
//
// RULED: CR-1/CR-2 (ledger/rulings_2026_08_30_codec_ring_layering.md, #1126) —
// the PARSE and BUILD cores moved to Ring 0 (vcx/cx/url_codec.v), with them
// UrlParts, the parse options record, the percent-encoding and IDN helpers
// they close over, and the registry adapters that used to reach the one
// registry through `code`'s init() overlay. What is LEFT here is layer 2,
// untouched by the move (TF-3): the module's verbs — the parse MODES
// (whatwg / lenient / with-opts) and their opts reader, query-parse /
// query-encode, join, encode / decode, is-absolute, normalize, the `-bytes`
// halves — argument extraction, and the ONE `!` → err-VALUE conversion
// (url_err_value). The Ring-0 core NEVER builds an err element: mk_err fires
// the §9.6 raise-stage observe hook, which is evaluator territory. Both lanes
// call the SAME cx.url_parse_impl / cx.url_build_impl; there is no second
// implementation (codec.md §6).

// ── value builders ───────────────────────────────────────────────────

fn url_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn url_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

fn url_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// url_arg_str reads the string content of a string-scalar argument.
fn url_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('url', 'url-', 'string', n)
	return none
}

// url_node_text reads the string content of a scalar / text node — the Ring-0
// helper, spelled here for the query-encode and opts readers below.
fn url_node_text(n cx.Node) string {
	return cx.url_node_text(n)
}

// ── error helpers ────────────────────────────────────────────────────

fn url_err_malformed(msg string) cx.Node {
	return mk_err(cx.url_err_malformed_code, 'E_URL_MALFORMED: ${msg}')
}

fn url_err_percent(msg string) cx.Node {
	return mk_err(cx.url_err_percent_code, 'E_URL_INVALID_PERCENT: ${msg}')
}

// url_err_value is the ONE `!` → err-VALUE conversion at the ring boundary
// (RULED: CR-2), the same shape json's and html's boundaries use. The Ring-0
// core raises the TF-9 contract shape (`cx-err:CXER14xx E_URL_CLASS: message`),
// so the first whitespace-delimited token is the code and the remainder is the
// message — exactly the split mk_err takes. mk_err lives here, not in Ring 0,
// because it fires the §9.6 raise-stage observe hook (evaluator territory): an
// err value born below the evaluator would bypass observation.
//
// This retires `url_err_text`, the old registry adapter that unpacked an err
// VALUE back into a `!` and returned the MESSAGE alone — two conversions at
// one boundary, and the direction that dropped `cx-err:CXER14xx` one frame
// from the CLI/ABI surface (the #1120 shape json exhibited).
fn url_err_value(msg string) cx.Node {
	idx := msg.index(' ') or { return mk_err(cx.url_err_malformed_code, msg) }
	ecode := msg[..idx]
	if !ecode.starts_with('cx-err:') {
		return mk_err(cx.url_err_malformed_code, msg)
	}
	return mk_err(ecode, msg[idx + 1..])
}

// url_do_parse / url_do_build are the module-side spellings of the Ring-0
// cores: the value on success, the converted err VALUE on refusal. Every verb
// below goes through them, so the conversion happens in exactly one place.
fn url_do_parse(s string, opts cx.UrlParseOpts) cx.Node {
	return cx.url_parse_impl(s, opts) or { return url_err_value(err.msg()) }
}

fn url_do_build(p cx.UrlParts, reencode bool) cx.Node {
	return url_str(cx.url_build_impl(p, reencode) or { return url_err_value(err.msg()) })
}

// ── percent-decoding (§3.2) ──────────────────────────────────────────

// url_hex_val — the Ring-0 helper, spelled here for the decoder below.
fn url_hex_val(c u8) ?u8 {
	return cx.url_hex_val(c)
}

// url_decode_bytes percent-decodes to a raw byte buffer. `plus_space`
// maps `+`→space (form decoding). Returns none on a malformed `%XX`.
fn url_decode_bytes(s string, plus_space bool) ?[]u8 {
	mut out := []u8{}
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == `%` {
			if i + 2 >= s.len {
				return none
			}
			hi := url_hex_val(s[i + 1]) or { return none }
			lo := url_hex_val(s[i + 2]) or { return none }
			out << u8((hi << 4) | lo)
			i += 3
		} else if plus_space && c == `+` {
			out << u8(` `)
			i++
		} else {
			out << c
			i++
		}
	}
	return out
}

// url_decode percent-decodes and validates UTF-8 (§3.2). On a malformed
// %XX returns CXER1401; on invalid UTF-8 likewise (the conformance error
// surface is the same code).
fn url_decode_strict(s string) cx.Node {
	bytes := url_decode_bytes(s, false) or {
		return url_err_percent('malformed %XX in "${s}"')
	}
	if !utf8_validate(bytes) {
		return url_err_percent('invalid UTF-8 after decode')
	}
	return url_str(bytes.bytestr())
}

// ── component encode sets (§2.2) ─────────────────────────────────────

// url_encode_generic — the §2.2 generic set used by `encode`: only
// unreserved survive, everything else is escaped.
fn url_encode_generic(s string) string {
	return cx.url_encode_set(s, '')
}

// url_query_component encodes one query key/value (form-style): unreserved
// survive, space → %20, everything else escaped. (`+` is NOT produced;
// decode of `+` to space is a form-only legacy handled in query-parse.)
fn url_query_component(s string) string {
	return cx.url_encode_set(s, '')
}

// ── query-parse / query-encode (§3.3) ────────────────────────────────

fn url_query_parse(s string) cx.Node {
	mut keys := []string{}
	mut vals := map[string][]string{}
	if s != '' {
		pairs := s.split('&')
		for pair in pairs {
			if pair == '' {
				continue
			}
			mut k := pair
			mut v := ''
			if eq := pair.index('=') {
				k = pair[..eq]
				v = pair[eq + 1..]
			}
			kb := url_decode_bytes(k, true) or { k.bytes() }
			vb := url_decode_bytes(v, true) or { v.bytes() }
			kd := kb.bytestr()
			vd := vb.bytestr()
			if kd !in vals {
				keys << kd
				vals[kd] = []string{}
			}
			vals[kd] << vd
		}
	}
	mut entries := []cx.MapEntry{cap: keys.len}
	for k in keys {
		vs := vals[k]
		if vs.len == 1 {
			entries << cx.mk_entry(k, url_str(vs[0]))
		} else {
			mut seq_items := []cx.Node{}
			for v in vs {
				seq_items << url_str(v)
			}
			entries << cx.mk_entry(k, url_seq(seq_items))
		}
	}
	return cx.mk_map(entries)
}

// url_query_encode serializes a map value to a query string. Sequence
// values produce repeated keys; insertion order preserved; key and value
// query-component percent-encoded (§3.3).
fn url_query_encode(m cx.Node) ?cx.Node {
	if !m.is_map_node() {
		return none
	}
	mut pairs := []string{}
	for entry in m.map_entries() {
		key := url_query_component(entry.key_str())
		if entry.is_decl() {
			pairs << key + '='
			continue
		}
		val := arr_marker_view(entry.value) // cx-examples#249
		if val.is_element() && (val.element_head().name == '__cx_seq__' || val.element_head().name == '__cx_arr__') {
			val_el := val.element()
			for it in val_el.items {
				pairs << key + '=' + url_query_component(url_node_text(it))
			}
		} else {
			pairs << key + '=' + url_query_component(url_node_text(val))
		}
	}
	return url_str(pairs.join('&'))
}

// ── join / is-absolute (§3.4, RFC 3986 §5) ───────────────────────────

// url_split_ref splits a raw reference string into RFC 3986 components
// for the resolution algorithm (no normalization).
struct RefComponents {
mut:
	has_scheme    bool
	scheme        string
	has_authority bool
	authority     string
	path          string
	has_query     bool
	query         string
	has_fragment  bool
	fragment      string
}

fn url_split_ref(s string) RefComponents {
	mut r := RefComponents{}
	mut rest := s
	// scheme
	if s.len > 0 && cx.url_is_alpha(s[0]) {
		mut i := 1
		for i < s.len && cx.url_is_scheme_char(s[i]) {
			i++
		}
		if i < s.len && s[i] == `:` {
			r.has_scheme = true
			r.scheme = s[..i]
			rest = s[i + 1..]
		}
	}
	// fragment
	if hi := rest.index('#') {
		r.has_fragment = true
		r.fragment = rest[hi + 1..]
		rest = rest[..hi]
	}
	// query
	if qi := rest.index('?') {
		r.has_query = true
		r.query = rest[qi + 1..]
		rest = rest[..qi]
	}
	// authority
	if rest.starts_with('//') {
		r.has_authority = true
		body := rest[2..]
		mut end := body.len
		for idx, c in body {
			if c == `/` {
				end = idx
				break
			}
		}
		r.authority = body[..end]
		rest = body[end..]
	}
	r.path = rest
	return r
}

// url_remove_dot_segments — the Ring-0 helper (RFC 3986 §5.2.4), spelled here
// for the resolution algorithm below.
fn url_remove_dot_segments(input string) string {
	return cx.url_remove_dot_segments(input)
}

fn url_merge_path(base RefComponents, ref_path string) string {
	if base.has_authority && base.path == '' {
		return '/' + ref_path
	}
	if li := base.path.last_index('/') {
		return base.path[..li + 1] + ref_path
	}
	return ref_path
}

// url_join resolves `ref` against `base` per RFC 3986 §5.3.
fn url_join(base_s string, ref_s string) cx.Node {
	base := url_split_ref(base_s)
	r := url_split_ref(ref_s)
	mut t := RefComponents{}

	if r.has_scheme {
		t.has_scheme = true
		t.scheme = r.scheme
		t.has_authority = r.has_authority
		t.authority = r.authority
		t.path = url_remove_dot_segments(r.path)
		t.has_query = r.has_query
		t.query = r.query
	} else {
		if r.has_authority {
			t.has_authority = true
			t.authority = r.authority
			t.path = url_remove_dot_segments(r.path)
			t.has_query = r.has_query
			t.query = r.query
		} else {
			if r.path == '' {
				t.path = base.path
				if r.has_query {
					t.has_query = true
					t.query = r.query
				} else {
					t.has_query = base.has_query
					t.query = base.query
				}
			} else {
				if r.path.starts_with('/') {
					t.path = url_remove_dot_segments(r.path)
				} else {
					merged := url_merge_path(base, r.path)
					t.path = url_remove_dot_segments(merged)
				}
				t.has_query = r.has_query
				t.query = r.query
			}
			t.has_authority = base.has_authority
			t.authority = base.authority
		}
		t.has_scheme = base.has_scheme
		t.scheme = base.scheme
	}
	t.has_fragment = r.has_fragment
	t.fragment = r.fragment

	// recompose (§5.3)
	mut out := ''
	if t.has_scheme {
		out += t.scheme + ':'
	}
	if t.has_authority {
		out += '//' + t.authority
	}
	out += t.path
	if t.has_query {
		out += '?' + t.query
	}
	if t.has_fragment {
		out += '#' + t.fragment
	}
	return url_str(out)
}

fn url_is_absolute(s string) bool {
	if s.len == 0 || !cx.url_is_alpha(s[0]) {
		return false
	}
	mut i := 1
	for i < s.len && cx.url_is_scheme_char(s[i]) {
		i++
	}
	return i < s.len && s[i] == `:`
}

// ── opts reader ──────────────────────────────────────────────────────

// url_parse_opt_keys is parse-with-opts' closed option key set (url.md §3).
const url_parse_opt_keys = ['model', 'permissive', 'default-scheme']

fn url_read_opts(n cx.Node) cx.UrlParseOpts {
	mut model := 'rfc3986'
	mut lenient := false
	mut default_scheme := ''
	if n.is_map_node() {
		for entry in n.map_entries() {
			if !entry.is_decl() {
				val := url_node_text(entry.value)
				match entry.key_str() {
					'model' { model = val }
					'permissive' {
						if val == 'true' {
							model = 'whatwg'
						}
					}
					'default-scheme' {
						if val != 'null' {
							default_scheme = val
						}
					}
					else {}
				}
			}
		}
	}
	return cx.UrlParseOpts{
		model:          model
		lenient:        lenient
		default_scheme: default_scheme
	}
}

// ── dispatch ─────────────────────────────────────────────────────────

// url_serializing_primitives — the verbs that project `args[0]` (a component
// element) back to a URL string or bytes. The #1147 guard's roster for this
// module.
const url_serializing_primitives = ['url-build', 'url-build-raw', 'url-emit-bytes']

fn url_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// #1147: url's builder is dedicated and chained ahead of the registry
	// (stdlib_dispatch.v), so `[$url:emit …]` — which routes to `url-build` —
	// never reached cx.codec_emit_node's guard. Measured before this: `''` —
	// the same silent-drop shape csv had, not a visible leak.
	if name in url_serializing_primitives && args.len >= 1 {
		if r := refuse_fn_value_at_emit(args[0]) {
			return r
		}
		if e := propagate_err_at_emit(args[0]) {
			return e
		}
	}
	match name {
		'url-parse' {
			s := url_arg_str(args[0]) or { return none }
			return url_do_parse(s, cx.UrlParseOpts{ model: 'rfc3986' })
		}
		'url-parse-lenient' {
			s := url_arg_str(args[0]) or { return none }
			return url_do_parse(s, cx.UrlParseOpts{ model: 'rfc3986', lenient: true })
		}
		'url-parse-whatwg' {
			s := url_arg_str(args[0]) or { return none }
			return url_do_parse(s, cx.UrlParseOpts{ model: 'whatwg' })
		}
		'url-parse-with-opts' {
			s := url_arg_str(args[0]) or { return none }
			// The closed key set (url.md §3 parse-with-opts table; README §4.1,
			// cx-private#1812, case url-046; RULED: GAPS-1) — only a `{…}` map
			// is read (url_read_opts), so only a `{…}` map is checked.
			if args[1].is_map_node() {
				if e := opts_refuse_unknown_map_only('[\$url:parse-with-opts]', 'cx-err:CXER0100',
					args[1], url_parse_opt_keys)
				{
					return e
				}
			}
			opts := url_read_opts(args[1])
			return url_do_parse(s, opts)
		}
		'url-build' {
			p := cx.url_parts_from_element(args[0]) or { return none }
			return url_do_build(p, true)
		}
		'url-build-raw' {
			p := cx.url_parts_from_element(args[0]) or { return none }
			return url_do_build(p, false)
		}
		'url-emit-bytes' {
			// #1115: the auto-derived bytes half — build, then UTF-8.
			p := cx.url_parts_from_element(args[0]) or { return none }
			out := cx.url_build_impl(p, true) or { return url_err_value(err.msg()) }
			return bytes_node(out.bytes())
		}
		'url-parse-bytes' {
			// #1115: bytes in, decoded at the ONE text-codec encoding boundary
			// (#1117), then the ordinary RFC 3986 parse. No second reader.
			s := url_arg_str(args[0]) or { return none }
			src := cx.codec_text_boundary('URL', s) or {
				return url_err_malformed(err.msg())
			}
			return url_do_parse(src.trim_space(), cx.UrlParseOpts{ model: 'rfc3986' })
		}
		'url-normalize' {
			// RULED: CR-2 — normalize is `build(parse($s))`, and the refusal
			// short-circuit used to be an err-VALUE inspection mid-chain
			// (url_is_err). The cores speak `!` now, so the chain propagates
			// through `or` and the err value is built ONCE, at this boundary.
			s := url_arg_str(args[0]) or { return none }
			parsed := cx.url_parse_impl(s, cx.UrlParseOpts{ model: 'rfc3986' }) or {
				return url_err_value(err.msg())
			}
			p := cx.url_parts_from_element(parsed) or { return none }
			return url_do_build(p, true)
		}
		'url-encode' {
			s := url_arg_str(args[0]) or { return none }
			return url_str(url_encode_generic(s))
		}
		'url-decode' {
			s := url_arg_str(args[0]) or { return none }
			return url_decode_strict(s)
		}
		'url-query-parse' {
			s := url_arg_str(args[0]) or { return none }
			return url_query_parse(s)
		}
		'url-query-encode' {
			return url_query_encode(args[0])
		}
		'url-join' {
			base := url_arg_str(args[0]) or { return none }
			ref := url_arg_str(args[1]) or { return none }
			return url_join(base, ref)
		}
		'url-is-absolute' {
			s := url_arg_str(args[0]) or { return none }
			return url_bool(url_is_absolute(s))
		}
		else {
			return none
		}
	}
}

// ── the registry entry moved with the core (RULED: CR-1, #1126) ──────────────
//
// url_codec_parse / url_codec_emit used to live here and reach the one
// registry through `code`'s init() overlay (#1115). They are Ring-0 now
// (vcx/cx/url_codec.v) and ride the BASE codec table, so `cx --from=url`, the
// C ABI and convert_by_name behave identically in EVERY artifact — not only in
// the ones that link `code`. codec.md §4 has listed url as a full-contract
// codec since the contract was written; the data profile's CLI answered
// `unknown source format: url` the whole time.
//
// `url_is_err` and `url_err_text` went with them (RULED: CR-2). They were the
// second error conversion at this boundary — an err VALUE built in the core,
// inspected mid-chain by `normalize`, then unpacked back into a `!` by the
// registry adapter, which returned the MESSAGE alone and dropped the
// `cx-err:CXER14xx` code one frame from the surface. Cores speak `!`;
// url_err_value runs once, in one direction.
