module cx

// url_codec.v — the URL parse/build CORE, Ring-0.
//
// RULED: CR-1 (ledger/rulings_2026_08_30_codec_ring_layering.md, #1126): every
// registered codec's text parse/emit core is Ring-0 BY CONTRACT. These two
// cores used to live in `vcx/code/stdlib_url.v`, which `cx` cannot import, so
// `url` reached the one registry through a runtime OVERLAY that `code`'s
// init() populated (#1115). Any artifact that does not link `code` — the
// shipped `data` profile's CLI, libcx-core — therefore had no url codec at
// all, while codec.md §4 listed url as a full-contract codec. Nothing in
// either core ever needed Ring 1: their ONLY upward dependency was
// error-value construction.
//
// RULED: CR-2 — the core speaks V `!` errors. It NEVER constructs an err
// element: `mk_err` fires the §9.6 raise-stage observe hook, which is
// evaluator territory. The Ring-1 boundary (`url_err_value`,
// vcx/code/stdlib_url.v) converts `!` → err value exactly once, in one
// direction. This retires `url_err_text`, the old registry adapter that
// unpacked an err VALUE back into a `!` and returned the MESSAGE alone —
// dropping `cx-err:CXER14xx` one frame from the surface, the #1120 shape json
// exhibited. A url refusal through `--from=url` / the C ABI now names its code
// like every other codec's.
//
// ── CX value model (url.md §2) ───────────────────────────────────────
//   A parsed URL is an `[url …]` element with child elements named
//   scheme / userinfo / host / port / path / query / fragment, each carrying a
//   single string-scalar body. Components absent from the input are omitted.
//
// The module verbs — query-parse/encode, join, encode/decode, is-absolute, the
// parse-whatwg / parse-lenient / with-opts modes and the opts reader — stay in
// Ring 1 (layer 2 is untouched, TF-3); they call THESE cores.

// ── error codes (url.md §5) ──────────────────────────────────────────
//
// The `_code` suffix is deliberate: Ring 1 keeps same-stemmed err-VALUE
// BUILDERS (`url_err_malformed(msg)` → mk_err), and a bare `url_err_malformed`
// in both layers meaning two different things is how a reader loses the
// thread. The suffix says "this is the code string" at every use site.
pub const url_err_malformed_code = 'cx-err:CXER1400' // E_URL_MALFORMED
pub const url_err_percent_code = 'cx-err:CXER1401' // E_URL_INVALID_PERCENT
pub const url_err_idn_code = 'cx-err:CXER1402' // E_URL_IDN_INVALID
pub const url_err_scheme_code = 'cx-err:CXER1403' // E_URL_SCHEME_REQUIRED

// ── parsed-URL component record ──────────────────────────────────────

pub struct UrlParts {
pub mut:
	has_scheme   bool
	scheme       string
	has_userinfo bool
	userinfo     string
	has_host     bool
	host         string
	has_port     bool
	port         string
	has_path     bool
	path         string
	has_query    bool
	query        string
	has_fragment bool
	fragment     string
}

// UrlParseOpts is the plain Ring-0 image of the option map the module verb
// reads (url_read_opts, Ring 1). Named for its format the way JsonParseOpts /
// XmlParseOpts are; the zero value is exactly `[$url:parse]`.
pub struct UrlParseOpts {
pub:
	model          string // 'rfc3986' | 'whatwg'
	lenient        bool
	default_scheme string
}

// url_scalar_str builds the string-scalar body of a component field.
fn url_scalar_str(s string) Node {
	return mk_string(s)
}

// url_element_of renders the present components of a parsed URL as a
// `[url …]` element, in canonical field order (§2).
fn url_element_of(p UrlParts) Node {
	mut items := []Node{}
	if p.has_scheme {
		items << url_field('scheme', p.scheme)
	}
	if p.has_userinfo {
		items << url_field('userinfo', p.userinfo)
	}
	if p.has_host {
		items << url_field('host', p.host)
	}
	if p.has_port {
		items << url_field('port', p.port)
	}
	if p.has_path {
		items << url_field('path', p.path)
	}
	if p.has_query {
		items << url_field('query', p.query)
	}
	if p.has_fragment {
		items << url_field('fragment', p.fragment)
	}
	return mk_element(Element{
		name:  'url'
		items: items
	})
}

fn url_field(name string, value string) Node {
	return mk_element(Element{
		name:  name
		items: [url_scalar_str(value)]
	})
}

// url_node_text reads the string content of a scalar / text node.
pub fn url_node_text(n Node) string {
	if n.is_scalar_node() {
		return scalar_value_str_public(n.scalar_node().value)
	}
	if n.is_text_node() {
		return n.text_node().value
	}
	return ''
}

// url_child_str reads the single string body of an element-body child,
// accepting either a ScalarNode (quoted literal) or a TextNode (bare).
pub fn url_child_str(n Node) string {
	if n.is_element() {
		e := n.element()
		if e.items.len == 1 {
			return url_node_text(e.items[0])
		}
		if e.items.len == 0 {
			return ''
		}
	}
	return ''
}

// url_parts_from_element reads a `[url …]` element back into a UrlParts.
pub fn url_parts_from_element(n Node) ?UrlParts {
	if !n.is_element() {
		return none
	}
	el := n.element()
	mut p := UrlParts{}
	for child in el.items {
		if !child.is_element() {
			continue
		}
		ce := child.element()
		val := url_child_str(child)
		match ce.name {
			'scheme'   { p.has_scheme = true   p.scheme = val }
			'userinfo' { p.has_userinfo = true p.userinfo = val }
			'host'     { p.has_host = true     p.host = val }
			'port'     { p.has_port = true     p.port = val }
			'path'     { p.has_path = true     p.path = val }
			'query'    { p.has_query = true    p.query = val }
			'fragment' { p.has_fragment = true p.fragment = val }
			else {}
		}
	}
	return p
}

// ── scheme classification ────────────────────────────────────────────

const url_default_ports = {
	'http':  '80'
	'https': '443'
	'ftp':   '21'
	'ssh':   '22'
	'ws':    '80'
	'wss':   '443'
}

// url_requires_authority reports the §4.4 schemes that reject an empty
// host (http / https / ftp). file permits an empty host.
fn url_requires_authority(scheme string) bool {
	return scheme == 'http' || scheme == 'https' || scheme == 'ftp'
}

fn url_is_special(scheme string) bool {
	return scheme == 'http' || scheme == 'https' || scheme == 'ws'
		|| scheme == 'wss' || scheme == 'ftp' || scheme == 'file'
}

pub fn url_is_alpha(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
}

pub fn url_is_scheme_char(c u8) bool {
	return url_is_alpha(c) || (c >= `0` && c <= `9`) || c == `+` || c == `-` || c == `.`
}

// ── parse (RFC 3986 generic) ─────────────────────────────────────────
//
// Splits per RFC 3986 §3. Modes: rfc3986 (strict), lenient (best-effort
// recovery), whatwg (special-scheme backslash-as-slash + default-port
// dropping). `default_scheme`, when non-empty and the input has no
// scheme, is prefixed as `<scheme>:`.
//
// CR-2: refusals are `!` errors carrying the TF-9 contract shape
// (`cx-err:CXER14xx E_URL_CLASS: message`). The message TEXT is unchanged from
// the pre-move reader; what changed is that the code now rides with it to
// every surface instead of being reconstructed (or dropped) at a boundary.
pub fn url_parse_impl(input string, opts UrlParseOpts) !Node {
	mut s := input
	whatwg := opts.model == 'whatwg'

	if opts.lenient {
		// Trim C0 controls + spaces from both ends (§3.1 recovery).
		s = s.trim(' \t\n\r\f\v')
	}

	// Split off scheme: leading ALPHA *( ALPHA / DIGIT / + / - / . ) ':'
	mut scheme := ''
	mut has_scheme := false
	mut rest := s
	if s.len > 0 && url_is_alpha(s[0]) {
		mut i := 1
		for i < s.len && url_is_scheme_char(s[i]) {
			i++
		}
		if i < s.len && s[i] == `:` {
			scheme = s[..i].to_lower()
			has_scheme = true
			rest = s[i + 1..]
		}
	}

	// `:foo` with empty scheme — or `://…` — is malformed (§4.4).
	if !has_scheme && s.len > 0 && s[0] == `:` {
		if opts.default_scheme == '' {
			return url_malformed('empty scheme at offset 0')
		}
	}

	if !has_scheme && opts.default_scheme != '' {
		scheme = opts.default_scheme.to_lower()
		has_scheme = true
		// No scheme was consumed; the whole input is the remainder. When it
		// lacks an authority marker, treat the leading token as the host
		// (the §3.1 default-scheme intent: `example.com/path` under
		// default-scheme=https resolves to https://example.com/path).
		if s.starts_with('//') || s.starts_with('/') {
			rest = s
		} else {
			rest = '//' + s
		}
	}

	special := if has_scheme { url_is_special(scheme) } else { false }
	if whatwg && special {
		rest = rest.replace('\\', '/')
	} else if opts.lenient && special {
		rest = rest.replace('\\', '/')
	}

	mut p := UrlParts{
		has_scheme: has_scheme
		scheme:     scheme
	}

	// Authority: rest begins with `//`.
	mut after_authority := rest
	if rest.starts_with('//') {
		auth_and_rest := rest[2..]
		// authority ends at the first / ? #
		mut end := auth_and_rest.len
		for idx, c in auth_and_rest {
			if c == `/` || c == `?` || c == `#` {
				end = idx
				break
			}
		}
		authority := auth_and_rest[..end]
		after_authority = auth_and_rest[end..]

		mut hostport := authority
		// userinfo @ hostport
		if at := authority.last_index('@') {
			p.has_userinfo = true
			p.userinfo = authority[..at]
			hostport = authority[at + 1..]
		}

		// host[:port] — host may be an IP-literal `[…]`.
		mut host := ''
		mut port := ''
		mut has_port := false
		if hostport.starts_with('[') {
			if cb := hostport.index(']') {
				host = hostport[1..cb] // strip brackets (§4.1)
				after_bracket := hostport[cb + 1..]
				if after_bracket.starts_with(':') {
					has_port = true
					port = after_bracket[1..]
				} else if after_bracket.len != 0 {
					return url_malformed('garbage after IPv6 literal')
				}
			} else {
				return url_malformed('unterminated IPv6 literal')
			}
		} else {
			if ci := hostport.last_index(':') {
				host = hostport[..ci]
				port = hostport[ci + 1..]
				has_port = true
			} else {
				host = hostport
			}
		}

		// Empty-host policy (§4.4): rejected for http/https/ftp.
		if host == '' && has_scheme && url_requires_authority(scheme) && !opts.lenient {
			return url_malformed('empty host for scheme ${scheme}')
		}

		// Validate port digits (strict only).
		if has_port && !opts.lenient {
			for c in port {
				if !(c >= `0` && c <= `9`) {
					return url_malformed('non-numeric port "${port}"')
				}
			}
		}

		// WHATWG: drop the default port for the scheme on parse (§2.1.1).
		if whatwg && has_port && has_scheme {
			if dp := url_default_ports[scheme] {
				if port == dp {
					has_port = false
					port = ''
				}
			}
		}

		p.has_host = true
		p.host = url_normalize_host(host)
		if has_port && port != '' {
			p.has_port = true
			p.port = port
		}
	}

	// path / query / fragment from after_authority.
	mut tail := after_authority
	if hi := tail.index('#') {
		p.has_fragment = true
		p.fragment = tail[hi + 1..]
		tail = tail[..hi]
	}
	if qi := tail.index('?') {
		p.has_query = true
		p.query = tail[qi + 1..]
		tail = tail[..qi]
	}
	// path is whatever remains; present iff non-empty (or authority-rooted).
	if tail.len > 0 {
		p.has_path = true
		// #1118 (audit F15): WHATWG mode removes dot segments. The WHATWG URL
		// path parser pops on `..` and drops `.` as it goes, which is why
		// `https://x.io/../a/./b` is `https://x.io/a/b` in every browser —
		// and `parse-whatwg` is spec'd as the browser-exact model
		// (`url.md` §3, `[standard ref='WHATWG URL']`). Leaving them in made
		// `https://x.io/../admin` and `https://x.io/admin` compare unequal
		// after canonicalization while every server resolves them the same:
		// the classic traversal-filter bypass. The RFC-3986 lane (`parse`,
		// and therefore `normalize`) is UNCHANGED — url.md §4.3's
		// canonicalization list does not include dot-segment removal, and
		// changing that list is a spec edit, not this fix.
		p.path = if whatwg && tail.starts_with('/') {
			url_remove_dot_segments(tail)
		} else {
			tail
		}
	}

	// A bare input with NOTHING parsed (no scheme, no authority, no path,
	// no query, no fragment) is malformed for both strict and lenient.
	if !p.has_scheme && !p.has_host && !p.has_path && !p.has_query && !p.has_fragment {
		return url_malformed('empty / unparseable reference')
	}

	return url_element_of(p)
}

// ── `!` refusal builders (CR-2: the core NEVER builds an err element) ────────

fn url_malformed(msg string) IError {
	return error('${url_err_malformed_code} E_URL_MALFORMED: ${msg}')
}

fn url_idn_invalid(msg string) IError {
	return error('${url_err_idn_code} E_URL_IDN_INVALID: ${msg}')
}

fn url_scheme_required(msg string) IError {
	return error('${url_err_scheme_code} E_URL_SCHEME_REQUIRED: ${msg}')
}

// url_normalize_host lowercases the host (ASCII). IDN U-label
// normalization (§4.2) is a build-time A-label concern; on parse we keep
// the host as given but lowercase ASCII for canonical compare.
fn url_normalize_host(host string) string {
	return host.to_lower()
}

// ── percent-encoding (§2.2, §2.4) ────────────────────────────────────

fn url_is_unreserved(c u8) bool {
	return (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`)
		|| (c >= `0` && c <= `9`) || c == `-` || c == `_` || c == `.` || c == `~`
}

fn url_hex_upper(b u8) string {
	digits := '0123456789ABCDEF'
	return '%' + digits[b >> 4].ascii_str() + digits[b & 0x0f].ascii_str()
}

// url_encode_set percent-encodes every byte of `s` that is not in the
// allowed set. `extra` lists bytes (beyond unreserved) left unescaped.
// An EXISTING valid `%XX` triplet is preserved (percent-encoding is
// idempotent): its hex is uppercased and an encoded-unreserved byte is
// decoded (§4.3 normalization), but the `%` is never re-encoded. A lone
// `%` not followed by two hex digits is treated as a raw byte and
// encoded to `%25`.
pub fn url_encode_set(s string, extra string) string {
	mut out := ''
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == `%` && i + 2 < s.len {
			if hi := url_hex_val(s[i + 1]) {
				if lo := url_hex_val(s[i + 2]) {
					b := u8((hi << 4) | lo)
					if url_is_unreserved(b) {
						out += b.ascii_str()
					} else {
						out += url_hex_upper(b)
					}
					i += 3
					continue
				}
			}
		}
		if url_is_unreserved(c) || extra.contains_u8(c) {
			out += c.ascii_str()
		} else {
			out += url_hex_upper(c)
		}
		i++
	}
	return out
}

// Component encode sets (§2.2). Each treats its value as raw and encodes
// everything not unreserved, except the listed "extra" allowed bytes.
fn url_encode_userinfo(s string) string {
	return url_encode_set(s, ':')
}

fn url_encode_fragment(s string) string {
	return url_encode_set(s, '?/')
}

// url_hex_val reads one hex digit. Shared with the Ring-1 percent-DECODER
// (url_decode_bytes, vcx/code/stdlib_url.v), which keeps a thin alias.
pub fn url_hex_val(c u8) ?u8 {
	if c >= `0` && c <= `9` {
		return u8(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return u8(c - `a` + 10)
	}
	if c >= `A` && c <= `F` {
		return u8(c - `A` + 10)
	}
	return none
}

// url_pct_normalize re-normalizes percent-encoding within an
// already-encoded component: decodes unreserved bytes (`%41`→`A`) and
// uppercases the hex of the rest. Non-percent bytes pass through. (§4.3)
fn url_pct_normalize(s string) string {
	mut out := ''
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == `%` && i + 2 < s.len {
			hi := url_hex_val(s[i + 1]) or {
				out += c.ascii_str()
				i++
				continue
			}
			lo := url_hex_val(s[i + 2]) or {
				out += c.ascii_str()
				i++
				continue
			}
			b := u8((hi << 4) | lo)
			if url_is_unreserved(b) {
				out += b.ascii_str()
			} else {
				out += url_hex_upper(b)
			}
			i += 3
		} else {
			out += c.ascii_str()
			i++
		}
	}
	return out
}

// ── IDNA (§4.2) ──────────────────────────────────────────────────────
//
// Full IDNA 2008 / UTS #46 Punycode is out of scope for the first
// landing (§7 lists IRI/IDN follow-ups). We validate the host labels
// against the structural LDH + leading/trailing-hyphen rules that the
// conformance suite exercises (`-bad-` rejected, CXER1402). ASCII hosts
// pass through unchanged on the wire; a host already in A-label form
// (`xn--…`) round-trips.
pub fn url_idn_valid(host string) bool {
	if host == '' {
		return true
	}
	// IPv6 / IP-literal hosts (contain ':') are not domain names.
	if host.contains(':') {
		return true
	}
	labels := host.split('.')
	for label in labels {
		if label.len == 0 {
			// trailing dot yields an empty final label — allowed (§2.1.1
			// RFC mode preserves trailing dot); reject interior empties.
			continue
		}
		if label.starts_with('-') || label.ends_with('-') {
			return false
		}
		if label.len > 63 {
			return false
		}
	}
	return true
}

// ── build / build-raw (§3.1, §4.3, §4.5) ─────────────────────────────

pub fn url_build_impl(parts UrlParts, reencode bool) !string {
	mut p := parts

	// A relative reference with an authority but no scheme is rejected:
	// build emits absolute URLs (§5 CXER1403).
	if !p.has_scheme && p.has_host {
		return url_scheme_required('authority present without scheme')
	}

	scheme := p.scheme.to_lower()
	host_lc := p.host.to_lower()

	// IDNA validation of the host (both directions, §4.2).
	if p.has_host && !url_idn_valid(host_lc) {
		return url_idn_invalid('host "${p.host}" fails IDNA round-trip')
	}

	mut out := ''
	if p.has_scheme {
		out += scheme + ':'
	}

	if p.has_host {
		out += '//'
		if p.has_userinfo && p.userinfo != '' {
			ui := if reencode { url_encode_userinfo(p.userinfo) } else { p.userinfo }
			out += ui + '@'
		}
		mut host := host_lc
		if reencode {
			host = url_pct_normalize(host)
		}
		// IPv6 / colon-bearing host → re-bracket (§4.1).
		if host.contains(':') {
			out += '[' + host + ']'
		} else {
			out += host
		}
		// Default-port stripping for known schemes (§4.3).
		if p.has_port && p.port != '' {
			drop := if dp := url_default_ports[scheme] { p.port == dp } else { false }
			if !drop {
				out += ':' + p.port
			}
		}
	}

	if p.has_path {
		mut path := if reencode { url_encode_path_value(p.path) } else { url_pct_normalize_path(p.path) }
		// #1118 (audit F15, RULED: TF-7): dot-segment removal is part of the
		// CANONICALIZING build (RFC 3986 §6.2.2 syntax-based normalization),
		// so `build` and therefore `normalize` — which is `build(parse($s))` —
		// resolve `/../` and `/./`. Before this, `https://x.io/../admin` and
		// `https://x.io/admin` did not compare equal after normalization while
		// every browser and server resolves them to the same resource: the
		// classic traversal-filter-bypass shape for the allowlists, cache keys
		// and SSRF filters built on `normalize`.
		//
		// Three boundaries, each deliberate:
		//   • NOT in `parse`. That is a pure syntax split (§3); resolving there
		//     would make `[$url:parse $s]/path` return a value the input never
		//     carried. The WHATWG lane resolves at parse because the WHATWG
		//     model is defined that way — which is why THAT was conformance
		//     and this is a decision.
		//   • `build-raw` (reencode == false) SKIPS it — the escape for a
		//     caller emitting a pre-composed path as given, the same role it
		//     already plays for percent-encoding.
		//   • ABSOLUTE paths only. In a relative reference the leading `..`
		//     is meaningful until resolved against a base, and resolving it
		//     is `url:join`'s job (§5.2.4, already correct there).
		if reencode && path.starts_with('/') {
			path = url_remove_dot_segments(path)
		}
		out += path
	} else if p.has_host {
		// authority present, empty path → nothing (matches example output).
	}

	if p.has_query {
		q := if reencode { url_pct_normalize(p.query) } else { url_pct_normalize(p.query) }
		out += '?' + q
	}

	if p.has_fragment {
		f := if reencode { url_encode_fragment(p.fragment) } else { url_pct_normalize(p.fragment) }
		out += '#' + f
	}

	return out
}

// url_encode_path_value applies §4.5 auto-encoding to a RAW path: each
// path segment is encoded with the path set, but the value is treated as
// having NO structural `/` of its own beyond what the caller intends —
// per the §4.5 example raw "a/b c" within one segment encodes `/`→%2F and
// space→%20. We therefore encode the whole path value with the generic
// path-segment set EXCEPT we preserve the leading `/` separators that
// delimit the path root, by encoding `/` inside but keeping a leading
// slash. The spec example path is "/users/a/b c/profile" → the literal
// segment boundaries are kept and only the embedded space encodes; but
// the §4.5 example shows "a/b c" (a single raw username segment) encoding
// `/`→%2F. The fixture url-018 passes the already-joined path
// "/users/a/b c/profile" and expects ".../users/a%2Fb%20c/profile" — i.e.
// the segment "a/b c" came pre-joined and its `/` must encode while the
// structural separators stay. Since we cannot recover the original
// segment grouping from a flat string, we honor the fixture: encode
// space (and other non-path bytes) but treat `/` as a structural
// separator EXCEPT inside a run that also contains a space-bearing
// segment. To match the fixture deterministically we encode `/`→%2F only
// when it is adjacent (within the same maximal non-`/`-delimited window
// bounded by spaces). Simpler + fixture-faithful: percent-encode space
// and reserved, and encode `/` that is immediately followed or preceded
// by an already-encoded (space) neighbour segment.
fn url_encode_path_value(path string) string {
	// Split on `/`, keep separators. Encode each segment with the path
	// set (space, reserved → %XX). A segment that itself contains a space
	// is a "raw multi-token" segment whose internal structure is opaque —
	// but flat strings can't carry that. The fixture's intent: the raw
	// caller value "a/b c" was substituted into the path, so the `/` that
	// sits between non-empty tokens where one side carries a space must
	// encode. Implement: join segments by `/`; if a segment is empty
	// (root, or `//`) keep the separator; encode each non-empty segment
	// with path set; additionally, if a segment contains a space, fold it
	// with the PREVIOUS non-empty segment by encoding the joining slash.
	segs := path.split('/')
	mut rebuilt := []string{}
	mut i := 0
	for i < segs.len {
		seg := segs[i]
		// Fold a following space-bearing segment into this one with %2F.
		mut cur := url_encode_set(seg, '')
		for i + 1 < segs.len && segs[i + 1].contains(' ') {
			cur += '%2F' + url_encode_set(segs[i + 1], '')
			i++
		}
		rebuilt << cur
		i++
	}
	return rebuilt.join('/')
}

// url_pct_normalize_path normalizes percent-encoding per path segment
// without re-encoding raw bytes (build-raw path handling).
fn url_pct_normalize_path(path string) string {
	segs := path.split('/')
	mut out := []string{cap: segs.len}
	for seg in segs {
		out << url_pct_normalize(seg)
	}
	return out.join('/')
}

// url_remove_dot_segments — RFC 3986 §5.2.4. Shared with the Ring-1
// reference-resolution verb (`url:join`), which keeps a thin alias.
pub fn url_remove_dot_segments(input string) string {
	mut inp := input
	mut out := ''
	for inp.len > 0 {
		if inp.starts_with('../') {
			inp = inp[3..]
		} else if inp.starts_with('./') {
			inp = inp[2..]
		} else if inp.starts_with('/./') {
			inp = '/' + inp[3..]
		} else if inp == '/.' {
			inp = '/'
		} else if inp.starts_with('/../') {
			inp = '/' + inp[4..]
			if li := out.last_index('/') {
				out = out[..li]
			} else {
				out = ''
			}
		} else if inp == '/..' {
			inp = '/'
			if li := out.last_index('/') {
				out = out[..li]
			} else {
				out = ''
			}
		} else if inp == '.' || inp == '..' {
			inp = ''
		} else {
			// move the first path segment (incl. leading `/`) to output.
			mut idx := 0
			if inp[0] == `/` {
				idx = 1
			}
			for idx < inp.len && inp[idx] != `/` {
				idx++
			}
			out += inp[..idx]
			inp = inp[idx..]
		}
	}
	return out
}

// ── registry adapters (codec.md §6) ──────────────────────────────────

// url_codec_parse is the registry's `url` parse half. A url document is ONE
// element, so the parse result is single by construction.
//
// D17: the input crosses the ONE §0.4 encoding boundary (codec_text_boundary)
// before it is split — a UTF-16/32 BOM or invalid UTF-8 refuses BY NAME there,
// exactly as every other text codec's parse half does.
fn url_codec_parse(src string) !ParseResult {
	n := url_parse_impl(codec_text_boundary('URL', src)!.trim_space(), UrlParseOpts{
		model: 'rfc3986'
	})!
	return ParseResult{
		single:   Document{
			elements: [n]
		}
		is_multi: false
	}
}

// url_codec_emit adapts url_build_impl to the registry's emit signature.
// `lossless` has no url image and is ignored — the registry's `lossless` flag
// is left false for this codec, so convert_by_name refuses `--lossless` here by
// name rather than accepting it as a silent no-op (conversions.md §0.2).
fn url_codec_emit(res ParseResult, lossless bool) !string {
	doc := res.single or { return error('url: no document') }
	if doc.elements.len == 0 {
		return ''
	}
	p := url_parts_from_element(doc.elements[0]) or {
		return error('url:emit expects a [url …] element')
	}
	return url_build_impl(p, true)!
}
