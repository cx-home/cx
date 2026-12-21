module code

import cx
import crypto.sha256
import crypto.sha512
import encoding.base64

// stdlib_oidc.v — native primitives backing the cx-stdlib/oidc module
// (spec/03-approved/stdlib/oidc.md; RULED: O-0…O-8 —
// ledger/rulings_2026_08_28_oidc_rp_1090.md, #1090). The relying-party
// half of OpenID Connect: discovery, the authorization request, token
// exchange, ID-token validation, refresh and logout.
//
// Two properties shape this file.
//
// The module STORES NOTHING (O-3) — no discovery cache, no session, no
// token store. Every verb takes values and returns values; the caller
// persists what it needs, which is what cx-platform/session is for.
//
// The NETWORKED verbs are thin (O-4): each is a pure request builder, one
// http call, and a pure response parser. That is deliberate — it puts the
// logic worth testing on either side of the socket, where a fixture can
// reach it, and leaves the socket itself to cx-platform/http, which already
// tests it.

// CXER codes per spec/03-approved/stdlib/oidc.md §7 (band 5300–5399 = oidc).
const oidc_err_discovery   = 'cx-err:CXER5300'
const oidc_err_issuer      = 'cx-err:CXER5301'
const oidc_err_config      = 'cx-err:CXER5302'
const oidc_err_provider    = 'cx-err:CXER5303'
const oidc_err_callback    = 'cx-err:CXER5304'
const oidc_err_binding     = 'cx-err:CXER5305'
const oidc_err_exchange    = 'cx-err:CXER5306'
const oidc_err_client_auth = 'cx-err:CXER5307'
const oidc_err_claim       = 'cx-err:CXER5308'
const oidc_err_logout      = 'cx-err:CXER5309'
const oidc_err_arg         = 'cx-err:CXER5310'

// ── dispatch ────────────────────────────────────────────────────────────────

// ── options key sets (README §4.1; cx-private#1812 section 1, case
//    oidc-074; RULED: GAPS-1) ──────────────────────────────────────────────
// An options map's key set is closed. Each verb's set is every key any code
// path of that verb reads (oidc_verify_opts → `alg`, oidc_acr_values →
// `acr-values`, oidc_transport_map / oidc_opts_transport → `transport`, …)
// plus every key §3 documents for it. A key outside the set is CXER5310
// E_OIDC_ARG_INVALID, §7's row for the caller's own `opts` (`opts.alg`).
// `transport`'s own keys are the http client's and are read by its parser.
// OPEN by spec, never checked: `begin`'s and `authorize-url`'s maps carry
// CALLER EXTRAS — query parameters this module does not model, emitted
// verbatim (oidc.md §3.3, §4; RULED: 1399-a §2) — and `complete`'s
// `$callback` is the IdP's query parameters, data. Checked at the cx-facing
// dispatch, so a V caller of the verb functions is not re-read.
fn oidc_opts_allowed(name string) ?(int, []string) {
	match name {
		'oidc-discover' {
			return 1, ['transport']
		}
		'oidc-config' {
			return 1, ['client-id', 'redirect-uri', 'scope', 'allow-insecure', 'transport', 'audience',
				'prompt', 'acr-values', 'ui-locales', 'login-hint']
		}
		'oidc-complete' {
			return 5, ['alg', 'acr-values', 'transport']
		}
		'oidc-refresh' {
			return 4, ['alg', 'previous', 'transport']
		}
		'oidc-client-credentials', 'oidc-device-begin' {
			return 3, ['scope', 'transport']
		}
		'oidc-jwt-bearer' {
			return 3, ['scope', 'sub', 'alg', 'kid', 'transport']
		}
		'oidc-device-poll' {
			return 4, ['alg', 'acr-values', 'transport']
		}
		'oidc-userinfo' {
			return 3, ['transport']
		}
		'oidc-validate-id-token' {
			return 4, ['access-token', 'acr-values', 'alg']
		}
		'oidc-logout-url' {
			return 1, ['id-token-hint', 'post-logout-redirect-uri', 'state']
		}
		else {
			return none
		}
	}
}

// oidc_opts_gate refuses an unknown key in the verb's options map, or none.
// Only a `{…}` map is checked: crypto_opts reads no other value.
fn oidc_opts_gate(name string, args []cx.Node) ?cx.Node {
	idx, allowed := oidc_opts_allowed(name) or { return none }
	if idx >= args.len || !args[idx].is_map_node() {
		return none
	}
	verb := '[\$oidc:' + name.all_after('oidc-') + ']'
	return opts_refuse_unknown_named(verb, oidc_err_arg, 'E_OIDC_ARG_INVALID', args[idx], allowed)
}

fn oidc_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if e := oidc_opts_gate(name, args) {
		return e
	}
	match name {
		'oidc-discover' {
			if args.len < 1 { return none }
			iss := crypto_arg_str(args[0]) or { return none }
			return oidc_discover(iss, args)
		}
		'oidc-config' {
			if args.len < 1 { return none }
			return oidc_config(args)
		}
		'oidc-begin' {
			if args.len < 1 { return none }
			return oidc_begin(args)
		}
		'oidc-complete' {
			if args.len < 5 { return none }
			return oidc_complete(args)
		}
		'oidc-refresh' {
			if args.len < 4 { return none }
			return oidc_refresh(args)
		}
		'oidc-client-credentials' {
			if args.len < 3 { return none }
			return oidc_client_credentials(args)
		}
		'oidc-jwt-bearer' {
			if args.len < 3 { return none }
			return oidc_jwt_bearer(args)
		}
		'oidc-device-begin' {
			if args.len < 3 { return none }
			return oidc_device_begin(args)
		}
		'oidc-device-poll' {
			if args.len < 4 { return none }
			return oidc_device_poll(args)
		}
		'oidc-authorize-url' {
			if args.len < 2 { return none }
			return oidc_authorize_url_verb(args)
		}
		'oidc-pkce-challenge' {
			if args.len < 1 { return none }
			v := crypto_arg_str(args[0]) or { return none }
			if v.len < 43 || v.len > 128 {
				return mk_err(oidc_err_arg,
					'E_OIDC_ARG_INVALID: a PKCE code verifier is 43-128 characters (RFC 7636 §4.1), got ${v.len}')
			}
			return crypto_string_node(oidc_b64url(sha256.sum256(v.bytes())))
		}
		'oidc-validate-id-token' {
			if args.len < 4 { return none }
			return oidc_validate_id_token_verb(args)
		}
		'oidc-logout-url' {
			if args.len < 1 { return none }
			return oidc_logout_url(args)
		}
		'oidc-claims' {
			if args.len < 1 { return none }
			return oidc_claims(args[0])
		}
		'oidc-verify-logout-token' {
			if args.len < 3 { return none }
			return oidc_verify_logout_token(args)
		}
		'oidc-userinfo' {
			if args.len < 3 { return none }
			return oidc_userinfo(args)
		}
		else {
			return none
		}
	}
}

// ── small shared helpers ────────────────────────────────────────────────────

// oidc_b64url is the unpadded base64url of RFC 7515 §2 — the encoding
// every JOSE and PKCE value uses.
fn oidc_b64url(b []u8) string {
	return base64.url_encode(b).trim_right('=')
}

// oidc_atom_str reads a value that may be written as an atom (`:none`) or
// a string ("none") and returns it without the sigil. Accepting both is
// not dual-accept: `:none` and `"none"` are two spellings the READER
// produces for the same authored token, not two supported input shapes.
fn oidc_atom_str(s string) string {
	if s.starts_with(':') {
		return s[1..]
	}
	return s
}

fn oidc_elem(n cx.Node, want string) ?cx.Element {
	if n.is_element() && n.element_head().name == want {
		return *n.element()
	}
	return none
}

// oidc_opt_value reads one key off a verb's opts map, whatever its shape
// — `crypto_opt_str` is for the scalar keys, and this is for the ones
// whose value is an element (`transport`, `client-auth`).
fn oidc_opt_value(args []cx.Node, idx int, key string) ?cx.Node {
	if args.len <= idx {
		return none
	}
	opts := crypto_opts(args[idx])
	return opts[key] or { return none }
}

// oidc_form_encode renders form pairs in the order given — the order is
// part of the value, because §4 makes an equal request a byte-identical
// URL.
fn oidc_form_encode(pairs [][]string) string {
	mut parts := []string{cap: pairs.len}
	for p in pairs {
		parts << url_encode_generic(p[0]) + '=' + url_encode_generic(p[1])
	}
	return parts.join('&')
}

// oidc_map builds a map value from ordered pairs (see stdlib_zip.v for the
// same convention).
fn oidc_map(keys []string, vals []cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		entries << cx.mk_entry(k, vals[i])
	}
	return cx.mk_map(entries)
}

fn oidc_empty_map() cx.Node {
	return cx.mk_empty_map()
}

// oidc_claims_payload digs the decoded claim-set out of the [claims]
// value crypto:jwt-verify returns. The registered claims are attributes,
// but nonce / azp / at_hash / auth_time are not registered, so an RP has
// to read the payload itself.
fn oidc_claims_payload(claims cx.Node) ?cx.Node {
	el := oidc_elem(claims, 'claims')?
	for it in el.items {
		if it.is_element() && it.element_head().name == 'payload' && it.element().items.len > 0 {
			it_el := it.element()
			return it_el.items[0]
		}
	}
	return none
}

fn oidc_payload_str(payload cx.Node, key string) ?string {
	return crypto_jstr(crypto_jmap_get(payload, key)?)
}

fn oidc_payload_int(payload cx.Node, key string) ?i64 {
	n := crypto_jmap_get(payload, key)?
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			else { return none }
		}
	}
	return none
}

// oidc_payload_bool reads a JSON boolean member. Absent or not a boolean
// → none, which is NOT the same as `false`: a discovery document that is
// silent about a feature has not declined it (§3.1, RFC 9207).
fn oidc_payload_bool(payload cx.Node, key string) ?bool {
	n := crypto_jmap_get(payload, key)?
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return none
}

// oidc_scalar_str renders any scalar node as the string that goes on the
// wire. Extras (§4) are caller-supplied query parameters, so an integer
// or a boolean is written the way the reader printed it rather than
// refused for not being a string.
fn oidc_scalar_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_value())
	}
	return none
}

// ── §3.1 provider + config ──────────────────────────────────────────────────

// oidc_provider_from normalizes a discovery document into the
// [oidc-provider …] element the rest of the module reads.
fn oidc_provider_of(config cx.Element) ?cx.Element {
	for it in config.items {
		if it.is_element() && it.element_head().name == 'oidc-provider' {
			return *it.element()
		}
	}
	return none
}

fn oidc_endpoint(provider cx.Element, name string) ?string {
	s := crypto_read_field_str(provider, name)?
	if s == '' {
		return none
	}
	return s
}

// oidc_https_ok enforces §3.1: an endpoint must be https, unless the
// caller explicitly allowed an insecure one AND it is loopback. The
// escape hatch exists for a local test IdP and refuses to widen past it.
fn oidc_https_ok(url string, allow_insecure bool) bool {
	if url.starts_with('https://') {
		return true
	}
	if !allow_insecure || !url.starts_with('http://') {
		return false
	}
	host := url[7..].all_before('/').all_before(':')
	return host == 'localhost' || host == '127.0.0.1' || host == '[::1]' || host == '::1'
}

fn oidc_config(args []cx.Node) cx.Node {
	provider := oidc_elem(args[0], 'oidc-provider') or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config expects an [oidc-provider …] element')
	}
	client_id := crypto_opt_str(args, 1, 'client-id', '')
	if client_id == '' {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: opts.client-id is required')
	}
	redirect_uri := crypto_opt_str(args, 1, 'redirect-uri', '')
	if redirect_uri == '' {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: opts.redirect-uri is required')
	}
	scope := crypto_opt_str(args, 1, 'scope', 'openid')
	opts := if args.len > 1 { crypto_opts(args[1]) } else { map[string]cx.Node{} }
	allow_insecure := if n := opts['allow-insecure'] {
		if n.is_scalar_node() {
			v := n.scalar_value()
			if v.is_bool() { v.bool_value() } else { false }
		} else {
			false
		}
	} else {
		false
	}
	// §3.1: the issuer is the identity every later check is made AGAINST —
	// `validate-id-token`'s `iss` equality and `verify-logout-token`'s both
	// read it. A provider without one would make those checks compare
	// against the empty string, which is the one way they could pass
	// vacuously (#1407).
	oidc_endpoint(provider, 'issuer') or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider has no issuer — every later iss check is made against it')
	}
	for ep in ['authorization-endpoint', 'token-endpoint', 'jwks-uri'] {
		url := oidc_endpoint(provider, ep) or {
			return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider has no ${ep}')
		}
		if !oidc_https_ok(url, allow_insecure) {
			return mk_err(oidc_err_config,
				'E_OIDC_CONFIG_INVALID: ${ep} "${url}" is not https (an http endpoint needs opts.allow-insecure AND a loopback host)')
		}
	}
	mut attrs := [
		crypto_str_attr('client-id', client_id),
		crypto_str_attr('redirect-uri', redirect_uri),
		crypto_str_attr('scope', scope),
	]
	for k in ['prompt', 'acr-values', 'ui-locales', 'login-hint', 'audience'] {
		v := crypto_opt_str(args, 1, k, '')
		if v != '' {
			attrs << crypto_str_attr(k, v)
		}
	}
	if allow_insecure {
		attrs << cx.new_attribute('allow-insecure', cx.sv_of(true), cx.AttributeMeta{})
	}
	// §3.1: the deployment's transport, recorded ONCE here and inherited by
	// every dialing verb that takes this config (RULED: 1396-a §1).
	mut items := [cx.mk_element(provider)]
	if t := oidc_transport_child(opts) {
		items << t
	}
	return cx.mk_element(cx.Element{
		name:  'oidc-config'
		attrs: attrs
		items: items
	})
}

// ── §3.1 the `transport` map (RULED: 1396-a §1) ─────────────────────────
//
// ONE map, not five per-verb arguments. `config` records what the
// deployment configured as a `[transport …]` child on the
// `[oidc-config]`; every dialing verb rebuilds its http options from
// that child and then from `opts.transport` on the call, per-call
// winning KEY BY KEY — so a lane can override just the proxy without
// re-stating the trust anchor. `discover` and `crypto:jwks-fetch` run
// before any config exists and read `opts.transport` directly.
//
// The recorded shape keeps scalar keys as ATTRIBUTES (typed: a
// `{timeout: 5s}` duration comes back a duration) and non-scalar keys —
// notably the nested net `tls::map` — as CHILDREN holding the value
// unchanged. Round-tripping through a flattened string would be the one
// place a `tls` map could quietly lose a key.

// oidc_transport_child renders an `opts.transport` map as the recorded
// `[transport …]` element. None when the caller configured none — an
// absent transport is absent, not an empty one.
fn oidc_transport_child(opts map[string]cx.Node) ?cx.Node {
	t := opts['transport'] or { return none }
	mut attrs := []cx.Attribute{}
	mut items := []cx.Node{}
	mut n := 0
	for e in t.map_entries() {
		if e.is_decl() {
			continue
		}
		n++
		key := e.key_str()
		if e.value.is_scalar_node() {
			mut a := cx.Attribute{
				name:  key
				value: e.value.scalar_value()
			}
			k := e.value.scalar_kind()
			if k != cx.ScalarType.string_type {
				a.has_dtype = true
				a.dtype = k
			}
			attrs << a
		} else {
			items << cx.mk_element(cx.Element{
				name:  key
				items: [e.value]
			})
		}
	}
	if n == 0 {
		return none
	}
	return cx.mk_element(cx.Element{
		name:  'transport'
		attrs: attrs
		items: items
	})
}

// oidc_transport_entries reads a recorded `[transport …]` back into map
// entries — the inverse of oidc_transport_child.
fn oidc_transport_entries(config cx.Element) []cx.MapEntry {
	mut out := []cx.MapEntry{}
	for it in config.items {
		if !it.is_element() || it.element_head().name != 'transport' {
			continue
		}
		t := it.element()
		for a in t.attrs {
			dt := if a.has_dtype { a.dtype } else { cx.ScalarType.string_type }
			out << cx.mk_entry(a.name, cx.mk_scalar(dt, a.value))
		}
		for child in t.items {
			if child.is_element() && child.element().items.len > 0 {
				c := child.element()
				out << cx.mk_entry(c.name, c.items[0])
			}
		}
	}
	return out
}

// oidc_transport_map merges the recorded transport with the per-call
// `opts.transport`, the call winning key by key. The result is an
// ordinary options map, which is exactly what the http client's own
// parser reads — there is no second mapping of these keys anywhere.
fn oidc_transport_map(config cx.Element, call_opts cx.Node) cx.Node {
	mut entries := oidc_transport_entries(config)
	over := oidc_call_transport_entries(call_opts)
	for e in over {
		mut replaced := false
		for i, have in entries {
			if have.key_str() == e.key_str() {
				entries[i] = e
				replaced = true
				break
			}
		}
		if !replaced {
			entries << e
		}
	}
	return cx.mk_map(entries)
}

// oidc_call_transport_entries reads `opts.transport` off a per-call opts
// map (the whole of it for `discover` / `jwks-fetch`, which have no
// config to inherit from).
fn oidc_call_transport_entries(call_opts cx.Node) []cx.MapEntry {
	mut out := []cx.MapEntry{}
	for e in call_opts.map_entries() {
		if e.is_decl() || e.key_str() != 'transport' {
			continue
		}
		for t in e.value.map_entries() {
			if !t.is_decl() {
				out << t
			}
		}
	}
	return out
}

// oidc_opts_transport is the `discover` / `jwks-fetch` form: opts as
// handed in, with no config behind it.
fn oidc_opts_transport(call_opts cx.Node) cx.Node {
	return cx.mk_map(oidc_call_transport_entries(call_opts))
}

// oidc_transport_proxy_resource → the `host:port` a transport's `proxy`
// names, for the §4 capability guard. Parsed here rather than through
// the http client's own parser because the guard must run in EVERY
// profile, including the embed build that carries no http client pack.
fn oidc_transport_proxy_resource(transport cx.Node) string {
	mut url := ''
	for e in transport.map_entries() {
		if !e.is_decl() && e.key_str() == 'proxy' && e.value.is_scalar_node() {
			v := e.value.scalar_value()
			if v.is_string() {
				url = v.string_value()
			}
		}
	}
	if url == '' {
		return ''
	}
	mut rest := url.trim_space()
	if idx := rest.index('://') {
		rest = rest[idx + 3..]
	}
	if sl := rest.index('/') {
		rest = rest[..sl]
	}
	if at := rest.last_index('@') {
		rest = rest[at + 1..]
	}
	if rest == '' {
		return ''
	}
	if rest.contains(':') && !rest.starts_with('[') {
		return rest.to_lower()
	}
	return '${rest.to_lower()}:80'
}

// oidc_http_call is THE dialing seam — the one place an SSO request
// turns into an http request, so the transport map is applied once and
// every verb inherits it (RULED: 1396-a §1).
//
// `follow_redirects=false` is what a token-endpoint POST passes (§5): a
// 3xx there would re-POST the authorization code and the client secret
// to wherever the Location pointed.
fn oidc_http_call(method string, url string, extra_headers [][]string, body string, transport cx.Node, follow_redirects bool, err_code string) cx.Node {
	// §4: BOTH hosts must be within the `net` grant, and the PROXY is
	// checked first — a refusal that named only the target would leave
	// the operator adding the wrong host to --allow-net.
	pxr := oidc_transport_proxy_resource(transport)
	if pxr != '' {
		if d := cap_guard('net', pxr) {
			return d
		}
	}
	// Capability BEFORE pack availability: deny-by-default must not
	// depend on which packs a build happened to include, or the answer
	// to "may I reach the network" would differ between the platform
	// and embed profiles for the same program.
	if d := cap_guard('net', url) {
		return d
	}
	$if cx_no_pack_http_client ? {
		return mk_err(err_code, 'the http client pack is not in this profile')
	} $else {
		o := if follow_redirects {
			http_parse_req_opts(transport)
		} else {
			// §5: the token POST's opts come from the builder that
			// CANNOT answer true, so "never follows a redirect" is a
			// property of one function rather than of every call site.
			http_req_opts_no_redirect(transport)
		}
		return http_do_request(method, url, extra_headers, body.bytes(), o)
	}
}

// oidc_retry_after_of reads a response's Retry-After as seconds
// (RULED: 1396-a §6). Absent, malformed, or no http pack → none.
fn oidc_retry_after_of(resp cx.Node, now_secs i64) ?i64 {
	$if cx_no_pack_http_client ? {
		return none
	} $else {
		return http_resp_retry_after(resp, now_secs)
	}
}

// oidc_err_retry_after re-stamps a refusal with the interval the server
// asked for. SURFACED, NEVER SLEPT ON: the attribute is the whole of the
// feature — `sched`, the deployment or the driver decides what to do
// with it, and no verb of this module blocks for a server's chosen
// interval.
pub fn err_with_retry_after(e cx.Node, secs i64) cx.Node {
	if !e.is_element() {
		return e
	}
	mut el := *e.element()
	for a in el.attrs {
		if a.name == 'retry-after' {
			return e
		}
	}
	el.attrs << cx.new_attribute('retry-after', cx.sv_of(secs), cx.AttributeMeta{})
	return cx.mk_element(el)
}

// ── transport (thin, and absent by construction in the embed profile) ───────
//
// The §4 embed profile is built without the Ring-1 http-client pack
// (-d cx_no_pack_http_client), so these refuse by construction there —
// the same failure envelope as a transport fault, and the same posture
// crypto:jwks-fetch takes. Note the explicit cap_guard: these call
// http_do_request directly rather than through the http verb, so the net
// guard is THIS module's responsibility.

fn oidc_http_get(url string, err_code string, transport cx.Node) cx.Node {
	return oidc_http_call('GET', url, [][]string{}, '', transport, true, err_code)
}

// oidc_http_post_form is the TOKEN-ENDPOINT post. It never follows a
// redirect (RULED: 1396-a §5) — see oidc_token_post for why a 3xx here
// is a refusal rather than a second request.
fn oidc_http_post_form(url string, extra_headers [][]string, body string, transport cx.Node) cx.Node {
	mut h := [['Content-Type', 'application/x-www-form-urlencoded'],
		['Accept', 'application/json']]
	for e in extra_headers {
		h << e
	}
	return oidc_http_call('POST', url, h, body, transport, false, oidc_err_exchange)
}

fn oidc_resp_status(resp cx.Node) int {
	if resp.is_element() {
		resp_el := resp.element()
		if st := resp_el.attr_val('status') {
			return cx.scalar_value_str_public(st).int()
		}
	}
	return 0
}

fn oidc_resp_text(resp cx.Node) string {
	$if cx_no_pack_http_client ? {
		return ''
	} $else {
		return crypto_arg_str(http_body_text_impl([resp])) or { '' }
	}
}

// oidc_maybe_retry_after stamps an already-built refusal.
fn oidc_maybe_retry_after(e cx.Node, resp cx.Node) cx.Node {
	secs := oidc_retry_after_of(resp, 0) or { return e }
	return err_with_retry_after(e, secs)
}

// oidc_resp_location reads the Location header off a [response …].
fn oidc_resp_location(resp cx.Node) string {
	$if cx_no_pack_http_client ? {
		return ''
	} $else {
		return http_response_header(resp, 'location')
	}
}

// oidc_refuse_with_retry_after is the ONE non-2xx refusal path of this
// module: the same code it has always raised, plus the `retry-after`
// attribute when the server sent one (RULED: 1396-a §6). The message names
// the status and the URL, and the response is still chained as the cause —
// the §9.2 panic converter is not borrowed for it (RULED: 1408-a §1).
fn oidc_refuse_with_retry_after(err_code string, what string, resp cx.Node) cx.Node {
	e := oidc_response_refusal(err_code, what, resp)
	secs := oidc_retry_after_of(resp, 0) or { return e }
	return err_with_retry_after(e, secs)
}

// oidc_response_refusal is the non-2xx arm: the message names what answered
// and with what status, the `[response …]` is still chained, and the §9.2
// panic converter is not borrowed for it (RULED: 1408-a §1).
fn oidc_response_refusal(err_code string, what string, resp cx.Node) cx.Node {
	return err_caused(err_code, '${oidc_err_prefix(err_code)}: ${what}', resp)
}

// ── §3.1 discover ───────────────────────────────────────────────────────────

fn oidc_discover(issuer_in string, args []cx.Node) cx.Node {
	issuer := issuer_in.trim_right('/')
	if issuer == '' {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: issuer must be a non-empty URL')
	}
	// §3.1: `discover` runs BEFORE a config exists, so it takes the
	// transport map straight off its own opts (RULED: 1396-a §1). Until
	// #1396 it never read its opts at all.
	transport := if args.len > 1 { oidc_opts_transport(args[1]) } else { cx.mk_empty_map() }
	well_known := '${issuer}/.well-known/openid-configuration'
	resp := oidc_http_get(well_known, oidc_err_discovery, transport)
	if is_err_value(resp) {
		return oidc_transport_refusal(oidc_err_discovery, 'the discovery GET to ${well_known} did not complete',
			resp)
	}
	if oidc_resp_status(resp) / 100 != 2 {
		return oidc_refuse_with_retry_after(oidc_err_discovery, 'the discovery document at ${well_known} answered ${oidc_resp_status(resp)}',
			resp)
	}
	doc := json_do_parse(oidc_resp_text(resp), map[string]cx.Node{})
	if is_err_value(doc) {
		return mk_err(oidc_err_discovery, 'E_OIDC_DISCOVERY_FAILED: the discovery document is not JSON')
	}
	// §3.1: the mix-up check. A document that names a DIFFERENT issuer than
	// the one asked for is the whole reason discovery is a verb and not a
	// URL fetch — an attacker who can steer the well-known URL must not be
	// able to steer the identity the tokens are then validated against.
	doc_issuer := oidc_payload_str(doc, 'issuer') or {
		return mk_err(oidc_err_discovery, 'E_OIDC_DISCOVERY_FAILED: the discovery document has no issuer')
	}
	if doc_issuer.trim_right('/') != issuer {
		return mk_err(oidc_err_issuer,
			'E_OIDC_ISSUER_MISMATCH: asked ${issuer}, the document names ${doc_issuer}')
	}
	jwks_uri := oidc_payload_str(doc, 'jwks_uri') or {
		return mk_err(oidc_err_discovery, 'E_OIDC_DISCOVERY_FAILED: the discovery document has no jwks_uri')
	}
	jresp := oidc_http_get(jwks_uri, oidc_err_discovery, transport)
	if is_err_value(jresp) {
		return oidc_transport_refusal(oidc_err_discovery, 'the JWKS GET to ${jwks_uri} did not complete',
			jresp)
	}
	if oidc_resp_status(jresp) / 100 != 2 {
		return oidc_refuse_with_retry_after(oidc_err_discovery, 'the JWKS at ${jwks_uri} answered ${oidc_resp_status(jresp)}',
			jresp)
	}
	jwks := crypto_jwks_parse(oidc_resp_text(jresp))
	if is_err_value(jwks) {
		return oidc_transport_refusal(oidc_err_discovery, 'the JWKS at ${jwks_uri} did not read as a key set',
			jwks)
	}
	return oidc_build_provider(doc_issuer.trim_right('/'), doc, jwks)
}

fn oidc_build_provider(issuer string, doc cx.Node, jwks cx.Node) cx.Node {
	mut attrs := [crypto_str_attr('issuer', issuer)]
	pairs := [
		['authorization_endpoint', 'authorization-endpoint'],
		['token_endpoint', 'token-endpoint'],
		['jwks_uri', 'jwks-uri'],
		['end_session_endpoint', 'end-session-endpoint'],
		// RFC 7009 (RULED: 1409-b, landed with #1394): the relying party's
		// logout route revokes the refresh token when — and only when — the
		// provider ADVERTISES a revocation endpoint. Silence is a provider
		// that does not offer revocation, not one we may guess a URL for.
		['revocation_endpoint', 'revocation-endpoint'],
		['userinfo_endpoint', 'userinfo-endpoint'],
		// RFC 8628 §4: the device authorization endpoint, which is what
		// `device-begin` dials. A provider that does not publish one runs
		// no device flow, and that is a CONFIGURATION answer (CXER5302)
		// rather than a round trip that fails at the wire (RULED: 1394-b).
		['device_authorization_endpoint', 'device-authorization-endpoint'],
	]
	for p in pairs {
		if v := oidc_payload_str(doc, p[0]) {
			attrs << crypto_str_attr(p[1], v)
		}
	}
	// RFC 9207 (RULED: 1409-b): a provider that ADVERTISES the
	// authorization-response `iss` has promised to send one, so `complete`
	// refuses a callback that carries none. Recorded only when the document
	// says true — silence is not a declination, and a provider built by
	// hand rather than by `discover` carries no promise either way.
	if b := oidc_payload_bool(doc, 'authorization_response_iss_parameter_supported') {
		if b {
			attrs << cx.new_attribute('iss-parameter-supported', cx.sv_of(true),
				cx.AttributeMeta{})
		}
	}
	// §3.4: the PKCE methods the provider published. This module always
	// sends S256, so a document that lists methods WITHOUT it is a provider
	// a `:none` public client cannot authenticate to at all (#1407).
	if m := crypto_jmap_get(doc, 'code_challenge_methods_supported') {
		methods := crypto_node_str_list(m)
		if methods.len > 0 {
			attrs << crypto_str_attr('code-challenge-methods', methods.join(' '))
		}
	}
	return cx.mk_element(cx.Element{
		name:  'oidc-provider'
		attrs: attrs
		items: [jwks]
	})
}

// ── §3.3 authorize-url, and §3.2 begin ──────────────────────────────────────

// ── §4 caller extras (RULED: 1399-a §2) ─────────────────────────────────
//
// The eight parameters the flow OWNS, plus the config-derived five and
// `max_age`. An extra naming one of these is CXER5310 rather than a
// silent override: overriding `state` or `nonce` through an extras map is
// the very hazard §2.1's "generated together, internally" exists to
// prevent, and a caller who could spell `state=` in extras would have
// re-opened it.
const oidc_reserved_params = ['response_type', 'client_id', 'redirect_uri', 'scope', 'state',
	'nonce', 'code_challenge', 'code_challenge_method', 'audience', 'prompt', 'acr_values',
	'ui_locales', 'login_hint', 'max_age', 'max-age']

// oidc_extras_of reads an opts map as ordered extra pairs. `max-age` and
// `client-auth` are the keys the flow CONSUMES rather than passes
// through: `max-age` is in the reserved list above, and `client-auth` is
// the element `begin` runs §3.4's public-client guard against — a
// mis-spelled scalar spelling of it must not turn into a query
// parameter named `client-auth`.
fn oidc_extras_of(opts_node cx.Node) [][]string {
	mut out := [][]string{}
	for e in opts_node.map_entries() {
		if e.is_decl() {
			continue
		}
		k := e.key_str()
		if k in ['max-age', 'client-auth'] {
			continue
		}
		v := oidc_scalar_str(e.value) or { continue }
		out << [k, v]
	}
	return out
}

// oidc_reserved_extra names the first extra that collides with a
// parameter the flow owns, or none.
fn oidc_reserved_extra(extras [][]string) ?string {
	for p in extras {
		if p[0] in oidc_reserved_params {
			return p[0]
		}
	}
	return none
}

// oidc_recorded_extras reads the `[extras …]` child `begin` wrote on the
// `[auth-request …]`. This is what makes `authorize-url $config $request`
// re-derive the byte-identical URL from the request ALONE (RULED:
// 1399-a §2) — without it a deployment that persisted the request and
// rebuilt the URL later would silently drop the caller's parameters.
fn oidc_recorded_extras(request cx.Element) [][]string {
	mut out := [][]string{}
	for it in request.items {
		if it.is_element() && it.element_head().name == 'extras' {
			e := it.element()
			for a in e.attrs {
				out << [a.name, cx.scalar_value_str_public(a.value)]
			}
		}
	}
	return out
}

// oidc_authorize_url builds the redirect URL. Parameter ORDER is fixed
// (§4) so an equal request is a byte-identical URL — which is what lets a
// fixture pin one.
fn oidc_authorize_url(config cx.Element, request cx.Element, call_extras [][]string) cx.Node {
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	endpoint := oidc_endpoint(provider, 'authorization-endpoint') or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider has no authorization-endpoint')
	}
	state := crypto_read_field_str(request, 'state') or { '' }
	nonce := crypto_read_field_str(request, 'nonce') or { '' }
	verifier := crypto_read_field_str(request, 'code-verifier') or { '' }
	if state == '' || nonce == '' || verifier == '' {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: an [auth-request …] carries state, nonce and code-verifier — build it with begin')
	}
	mut pairs := [
		['response_type', 'code'],
		['client_id', crypto_read_field_str(config, 'client-id') or { '' }],
		['redirect_uri', crypto_read_field_str(config, 'redirect-uri') or { '' }],
		['scope', crypto_read_field_str(config, 'scope') or { 'openid' }],
		['state', state],
		['nonce', nonce],
		['code_challenge', oidc_b64url(sha256.sum256(verifier.bytes()))],
		['code_challenge_method', 'S256'],
	]
	// §4, fixed emission order: the eight above, then the config-derived
	// five with `audience` FIRST (RULED: 1399-a §3 — it is the Auth0 /
	// Okta-authorization-server parameter for API-audience access tokens,
	// recorded by `config` since #1090 and emitted nowhere until now),
	// then `max_age` off the request, then the caller's extras in input
	// order. The order is part of the value: §4 makes an equal request a
	// byte-identical URL, which is the only reason a fixture can pin one.
	for opt in [['audience', 'audience'], ['prompt', 'prompt'], ['acr-values', 'acr_values'],
		['ui-locales', 'ui_locales'], ['login-hint', 'login_hint']] {
		if v := crypto_read_field_str(config, opt[0]) {
			if v != '' {
				pairs << [opt[1], v]
			}
		}
	}
	if v := crypto_read_field_str(request, 'max-age') {
		if v != '' {
			pairs << ['max_age', v]
		}
	}
	// A per-call extras map wins over the recorded one; with neither
	// supplied the request's own `[extras …]` is what `begin` wrote.
	mut extras := call_extras.clone()
	if extras.len == 0 {
		extras = oidc_recorded_extras(request)
	}
	if name := oidc_reserved_extra(extras) {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: the extra "${name}" names a parameter this flow owns — state, nonce and the PKCE challenge are generated together and are not overridable through extras')
	}
	for p in extras {
		pairs << p
	}
	sep := if endpoint.contains('?') { '&' } else { '?' }
	return crypto_string_node(endpoint + sep + oidc_form_encode(pairs))
}

fn oidc_authorize_url_verb(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: authorize-url expects an [oidc-config …]')
	}
	request := oidc_elem(args[1], 'auth-request') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: authorize-url expects an [auth-request …]')
	}
	extras := if args.len > 2 { oidc_extras_of(args[2]) } else { [][]string{} }
	return oidc_authorize_url(config, request, extras)
}

// oidc_begin is the module's ONLY source of randomness (O-4). It draws
// state, nonce and the PKCE verifier TOGETHER, so a caller cannot
// generate two of the three and forget the last — which is the failure
// this shape exists to make impossible.
fn oidc_begin(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: begin expects an [oidc-config …]')
	}
	// §3.4's public-client guard, at the START of the flow when the
	// caller says which client authentication it will use (RULED:
	// 1407-a §7). `complete` checks it unconditionally; checking it here
	// too is what keeps a user from being sent to an identity provider
	// this client could never have completed against.
	if ca_node := oidc_opt_value(args, 1, 'client-auth') {
		ca := oidc_client_auth_of(ca_node) or {
			return mk_err(oidc_err_client_auth,
				'E_OIDC_CLIENT_AUTH_INVALID: opts.client-auth is the same [client-auth method=… …] element complete takes')
		}
		provider := oidc_provider_of(config) or {
			return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
		}
		if e := oidc_pkce_unavailable(provider, ca.method) {
			return e
		}
	}
	if d := cap_guard('random', 'oidc/begin: state, nonce and PKCE verifier') {
		return d
	}
	state := oidc_b64url(crypto_random_octets(32) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: entropy source unavailable')
	})
	nonce := oidc_b64url(crypto_random_octets(32) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: entropy source unavailable')
	})
	verifier := oidc_b64url(crypto_random_octets(32) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: entropy source unavailable')
	})
	mut attrs := [
		crypto_str_attr('state', state),
		crypto_str_attr('nonce', nonce),
		crypto_str_attr('code-verifier', verifier),
	]
	max_age := crypto_opt_str(args, 1, 'max-age', '')
	if max_age != '' {
		attrs << crypto_str_attr('max-age', max_age)
	}
	// RULED: 1399-a §2 — `begin`'s opts pass through to the URL AND are
	// RECORDED on the request, so a deployment that persists the request
	// and rebuilds the URL from it later gets the same bytes back. The
	// two halves are one decision: extras that only reached the URL would
	// be lost by every caller that stores the `[auth-request …]`.
	mut items := []cx.Node{}
	extras := if args.len > 1 { oidc_extras_of(args[1]) } else { [][]string{} }
	if extras.len > 0 {
		mut eattrs := []cx.Attribute{}
		for p in extras {
			eattrs << crypto_str_attr(p[0], p[1])
		}
		items << cx.mk_element(cx.Element{
			name:  'extras'
			attrs: eattrs
		})
	}
	partial := cx.Element{
		name:  'auth-request'
		attrs: attrs
		items: items
	}
	url_node := oidc_authorize_url(config, partial, extras)
	if is_err_value(url_node) {
		return url_node
	}
	url := crypto_arg_str(url_node) or { '' }
	mut full := [crypto_str_attr('url', url)]
	for a in attrs {
		full << a
	}
	return cx.mk_element(cx.Element{
		name:  'auth-request'
		attrs: full
		items: items
	})
}

// ── §3.4 client authentication ──────────────────────────────────────────────

struct OidcClientAuth {
	method string
	secret string
	kid    string
	alg    string
	key    cx.Node
}

fn oidc_client_auth_of(n cx.Node) ?OidcClientAuth {
	el := oidc_elem(n, 'client-auth')?
	m := oidc_atom_str(crypto_read_field_str(el, 'method') or { '' })
	if m !in ['secret-basic', 'secret-post', 'private-key-jwt', 'secret-jwt', 'none'] {
		return none
	}
	mut key := cx.mk_element(cx.Element{})
	for it in el.items {
		if it.is_element() && it.element_head().name in ['ec-private-key', 'rsa-private-key'] {
			key = it
		}
	}
	return OidcClientAuth{
		method: m
		secret: crypto_read_field_str(el, 'secret') or { '' }
		kid:    crypto_read_field_str(el, 'kid') or { '' }
		alg:    crypto_read_field_str(el, 'alg') or { '' }
		key:    key
	}
}

// oidc_pkce_unavailable is §3.4's public-client guard, shared by `begin`
// and `complete` (RULED: 1407-a §7). A `:none` client has no secret at
// all, so PKCE is the whole of its protection against a stolen
// authorization code — and this module only ever sends `S256`.
//
// SILENCE IS A REFUSAL here, unlike the RFC 9207 `iss` promise: RFC 8414
// §2 says of `code_challenge_methods_supported` that "if omitted, the
// authorization server does not support PKCE", so a metadata document
// without the field is not silent — it has answered no.
fn oidc_pkce_unavailable(provider cx.Element, method string) ?cx.Node {
	if method != 'none' {
		return none
	}
	methods := crypto_read_field_str(provider, 'code-challenge-methods') or { '' }
	if 'S256' in methods.split(' ') {
		return none
	}
	if methods == '' {
		return mk_err(oidc_err_client_auth,
			'E_OIDC_CLIENT_AUTH_INVALID: method=:none is a public client and is accepted only with PKCE, and this provider publishes no code_challenge_methods_supported — RFC 8414 §2 says an omitted field means the server does not support PKCE')
	}
	return mk_err(oidc_err_client_auth,
		'E_OIDC_CLIENT_AUTH_INVALID: method=:none is a public client and is accepted only with PKCE, but the provider advertises code_challenge_methods_supported "${methods}" without S256')
}

// oidc_default_alg picks the JOSE alg a private key can actually sign
// with, so the common case needs no alg= at all.
fn oidc_default_alg(key cx.Node) string {
	if key.is_element() {
		key_el := key.element()
		if key_el.name == 'rsa-private-key' {
			return 'RS256'
		}
		if key_el.name == 'ec-private-key' {
			return match crypto_read_field_str(*key.element(), 'crv') or { 'P-256' } {
				'P-384' { 'ES384' }
				'P-521' { 'ES512' }
				else { 'ES256' }
			}
		}
	}
	return ''
}

// oidc_client_assertion mints the RFC 7523 assertion for
// private_key_jwt. It composes crypto:jwt-sign (#1093 J-3) — which is why
// that item was sequenced before this one.
fn oidc_client_assertion(ca OidcClientAuth, client_id string, token_endpoint string, now_secs i64) !string {
	alg := if ca.alg != '' { ca.alg } else { oidc_default_alg(ca.key) }
	if alg == '' {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: private_key_jwt needs an [rsa-private-key …] or [ec-private-key …] child')
	}
	jti := oidc_b64url(crypto_random_octets(16) or {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: entropy source unavailable for the assertion jti')
	})
	claims := oidc_map(['iss', 'sub', 'aud', 'jti', 'iat', 'exp'], [
		crypto_string_node(client_id),
		crypto_string_node(client_id),
		crypto_string_node(token_endpoint),
		crypto_string_node(jti),
		bytes_int_node(now_secs),
		bytes_int_node(now_secs + 300),
	])
	mut okeys := ['alg']
	mut ovals := [crypto_string_node(alg)]
	if ca.kid != '' {
		okeys << 'kid'
		ovals << crypto_string_node(ca.kid)
	}
	signed := crypto_jwt_sign([claims, ca.key, oidc_map(okeys, ovals)])
	if is_err_value(signed) {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: the client assertion did not sign')
	}
	return crypto_arg_str(signed) or {
		error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: the client assertion did not sign')
	}
}

// ── §3.4 client_secret_jwt (RFC 7523 §2.2; RULED: 1409-a, owner) ────────
//
// THE SCOPE OF THE HS EXCEPTION IS THE WHOLE RULING. `HS*` stays
// permanently refused for ID tokens and everywhere else — crypto.md §3.10
// J-4 is untouched, `crypto:jwt-sign`'s alg set does not gain `HS256`, and
// `crypto:jwt-verify`'s allow-list does not either. What lands is ONE
// private signing path, unreachable from any public verb, that mints the
// client's own assertion to a token endpoint it ALREADY shares a secret
// with.
//
// That is not the alg-confusion hazard J-4 exists to close: the key is not
// fetched from a JWKS (it is the registered client secret), the token is
// not one this module ever verifies, and the audience is a single endpoint
// the deployment configured. Okta and Ping commonly default a
// confidential client to `client_secret_jwt`; without this a tenant so
// configured cannot connect and could not be made to.
//
// conformance/stdlib/oidc.cxd carries a case asserting an HS256 ID TOKEN
// is still refused (CXER3713) in the same landing, so the exception reads
// exactly as wide as it is.
fn oidc_hs256_client_assertion(ca OidcClientAuth, client_id string, token_endpoint string, now_secs i64) !string {
	if ca.secret == '' {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: secret-jwt needs secret= — the client assertion is signed with the registered client secret')
	}
	if ca.alg != '' && ca.alg != 'HS256' {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: secret-jwt signs HS256 only, got alg "${ca.alg}" — the exception to crypto.md §3.10 J-4 is exactly this one algorithm on exactly this one token')
	}
	jti := oidc_b64url(crypto_random_octets(16) or {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: entropy source unavailable for the assertion jti')
	})
	claims := oidc_map(['iss', 'sub', 'aud', 'jti', 'iat', 'exp'], [
		crypto_string_node(client_id),
		crypto_string_node(client_id),
		crypto_string_node(token_endpoint),
		crypto_string_node(jti),
		bytes_int_node(now_secs),
		bytes_int_node(now_secs + 300),
	])
	payload_node := json_emit_with(claims, 0, false, false, 'error')
	if is_err_value(payload_node) {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: the client assertion claims do not encode as JSON')
	}
	payload := crypto_arg_str(payload_node) or {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: the client assertion claims do not encode as JSON')
	}
	mut header := '{"alg":"HS256"'
	if ca.kid != '' {
		header += ',"kid":"${ca.kid}"'
	}
	header += ',"typ":"JWT"}'
	signing_input := oidc_b64url(header.bytes()) + '.' + oidc_b64url(payload.bytes())
	// crypto's own HMAC primitive, called directly. There is deliberately
	// no route from here back into the public JOSE surface.
	sig := crypto_hmac('sha256', ca.secret.bytes(), signing_input.bytes()) or {
		return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: the client assertion did not sign')
	}
	return signing_input + '.' + oidc_b64url(sig)
}

// oidc_client_auth_mints_assertion — the two methods that draw a fresh
// `jti` per assertion, and therefore the two that need the `random`
// capability on their branch rather than charged to every caller (§9).
fn oidc_client_auth_mints_assertion(method string) bool {
	return method == 'private-key-jwt' || method == 'secret-jwt'
}

// oidc_client_auth_parts returns (extra headers, extra form pairs).
fn oidc_client_auth_parts(ca OidcClientAuth, client_id string, token_endpoint string, now_secs i64) !([][]string, [][]string) {
	match ca.method {
		'none' {
			return [][]string{}, [['client_id', client_id]]
		}
		'grant-assertion' {
			// RFC 7523 §2.1: the jwt-bearer grant's assertion IS the
			// authentication, and client authentication is optional — the
			// service-account providers (Google) take none. Internal only:
			// oidc_client_auth_of never admits this method from a caller.
			return [][]string{}, [][]string{}
		}
		'secret-basic' {
			if ca.secret == '' {
				return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: secret-basic needs secret=')
			}
			// RFC 6749 §2.3.1 form-urlencodes both halves BEFORE base64.
			cred := url_encode_generic(client_id) + ':' + url_encode_generic(ca.secret)
			return [['Authorization', 'Basic ' + base64.encode_str(cred)]], [][]string{}
		}
		'secret-post' {
			if ca.secret == '' {
				return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: secret-post needs secret=')
			}
			return [][]string{}, [['client_id', client_id], ['client_secret', ca.secret]]
		}
		'private-key-jwt' {
			assertion := oidc_client_assertion(ca, client_id, token_endpoint, now_secs)!
			return [][]string{}, [
				['client_id', client_id],
				['client_assertion_type', 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'],
				['client_assertion', assertion],
			]
		}
		'secret-jwt' {
			// RFC 7523 §2.2 — the SAME wire shape as private_key_jwt; only
			// the key and the algorithm differ, which is why the two arms
			// stand side by side here rather than in separate code.
			assertion := oidc_hs256_client_assertion(ca, client_id, token_endpoint, now_secs)!
			return [][]string{}, [
				['client_id', client_id],
				['client_assertion_type', 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'],
				['client_assertion', assertion],
			]
		}
		else {
			return error('${oidc_err_client_auth}|E_OIDC_CLIENT_AUTH_INVALID: unsupported method "${ca.method}"')
		}
	}
}

// oidc_err_node converts the "CODE|message" convention into a catchable
// err value (the stdlib_zip.v convention).
fn oidc_err_node(e IError) cx.Node {
	msg := e.msg()
	if idx := msg.index('|') {
		return mk_err(msg[..idx], msg[idx + 1..])
	}
	return mk_err(oidc_err_arg, msg)
}

// ── token endpoint: build (pure) / call / parse (pure) ──────────────────────

// oidc_token_post NEVER follows a redirect (RULED: 1396-a §5). Before
// #1396 the client followed 3xx method-preserving, so a redirect from a
// token endpoint re-POSTed the authorization code and the client secret
// to whatever the Location named. A 3xx here is CXER5306 naming the
// status and the Location, and the caller decides.
fn oidc_token_post(config cx.Element, ca OidcClientAuth, grant_pairs [][]string, now_secs i64, transport cx.Node) cx.Node {
	node, _ := oidc_token_post_soft(config, ca, grant_pairs, now_secs, transport, []string{})
	return node
}

// oidc_token_post_soft is `oidc_token_post` with a list of RFC 6749 §5.2
// error names the CALLER will handle itself. The device grant is the
// reason it exists (RFC 8628 §3.5): `authorization_pending` and
// `slow_down` arrive as a `400` carrying an `error`, and they are not
// failures — they are the normal state of a flow whose whole shape is
// "ask again in a moment". Mapping them onto `CXER5303` would put waiting
// into the error channel, where a caller's error handling would catch it.
//
// A soft error answers `(parsed-body, error-name)`; every other outcome is
// unchanged, and answers `(node, '')`.
fn oidc_token_post_soft(config cx.Element, ca OidcClientAuth, grant_pairs [][]string, now_secs i64, transport cx.Node, soft []string) (cx.Node, string) {
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]'), ''
	}
	endpoint := oidc_endpoint(provider, 'token-endpoint') or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider has no token-endpoint'), ''
	}
	client_id := crypto_read_field_str(config, 'client-id') or { '' }
	hdrs, auth_pairs := oidc_client_auth_parts(ca, client_id, endpoint, now_secs) or {
		return oidc_err_node(err), ''
	}
	mut pairs := grant_pairs.clone()
	for p in auth_pairs {
		pairs << p
	}
	resp := oidc_http_post_form(endpoint, hdrs, oidc_form_encode(pairs), transport)
	if is_err_value(resp) {
		return oidc_transport_refusal(oidc_err_exchange, 'the token POST to ${endpoint} did not complete',
			resp), ''
	}
	status := oidc_resp_status(resp)
	if status / 100 == 3 {
		loc := oidc_resp_location(resp)
		return oidc_maybe_retry_after(mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the token endpoint answered ${status} redirecting to "${loc}" — a token POST is never re-sent to a redirect target, because that would hand the authorization code and the client secret to whatever the Location names'),
			resp), ''
	}
	body := oidc_resp_text(resp)
	parsed := json_do_parse(body, map[string]cx.Node{})
	if status / 100 != 2 {
		// §3.2 step 3: surface the IdP's OWN error, verbatim. A relying
		// party cannot debug "the token endpoint said no".
		if !is_err_value(parsed) {
			e := oidc_payload_str(parsed, 'error') or { '' }
			d := oidc_payload_str(parsed, 'error_description') or { '' }
			// The caller asked to handle this one itself (the device
			// grant's `authorization_pending` / `slow_down`): the parsed
			// body goes back with the error NAME, and nothing is coded.
			if e != '' && e in soft {
				return parsed, e
			}
			// RFC 6749 §5.2's third field, carried VERBATIM (RULED:
			// 1409-b). Entra and Okta both put the tenant-specific
			// explanation behind it and nothing else in the response says
			// what went wrong.
			u := oidc_payload_str(parsed, 'error_uri') or { '' }
			if e != '' {
				mut m := 'E_OIDC_PROVIDER_ERROR: ${e}'
				if d != '' {
					m += ': ' + d
				}
				m += oidc_error_uri_suffix(u)
				return oidc_maybe_retry_after(mk_err(oidc_err_provider, m), resp), ''
			}
			if u != '' {
				return oidc_maybe_retry_after(mk_err(oidc_err_exchange,
					'E_OIDC_TOKEN_EXCHANGE_FAILED: the token endpoint answered ${status}${oidc_error_uri_suffix(u)}'),
					resp), ''
			}
		}
		return oidc_refuse_with_retry_after(oidc_err_exchange, 'the token endpoint at ${endpoint} answered ${status}',
			resp), ''
	}
	if is_err_value(parsed) {
		return mk_err(oidc_err_exchange, 'E_OIDC_TOKEN_EXCHANGE_FAILED: the token response is not JSON'), ''
	}
	return parsed, ''
}

// oidc_build_tokens is PURE: it turns a parsed token response plus a
// validated claim-set into the [tokens …] value.
fn oidc_build_tokens(parsed cx.Node, claims cx.Node, now_secs i64) cx.Node {
	mut attrs := []cx.Attribute{}
	if v := oidc_payload_str(parsed, 'access_token') {
		attrs << crypto_str_attr('access', v)
	}
	if v := oidc_payload_str(parsed, 'refresh_token') {
		attrs << crypto_str_attr('refresh', v)
	}
	if v := oidc_payload_str(parsed, 'token_type') {
		attrs << crypto_str_attr('token-type', v)
	}
	if v := oidc_payload_int(parsed, 'expires_in') {
		attrs << cx.new_attribute('expires-at', cx.sv_of(now_secs + v), cx.AttributeMeta{})
	}
	mut items := []cx.Node{}
	if claims.is_element() {
		items << claims
	}
	return cx.mk_element(cx.Element{
		name:  'tokens'
		attrs: attrs
		items: items
	})
}

// ── §5 ID-token validation ──────────────────────────────────────────────────

fn oidc_str_list(n cx.Node) []string {
	if n.is_array_node() {
		return oidc_str_list(arr_marker_view(n)) // cx-examples#249: the compact array value
	}
	if n.is_element() && n.element_head().name in ['__cx_arr__', '__cx_seq__'] {
		n_el := n.element()
		mut out := []string{cap: n_el.items.len}
		for it in n_el.items {
			if s := crypto_jstr(it) {
				out << s
			}
		}
		return out
	}
	if s := crypto_jstr(n) {
		return [s]
	}
	return []string{}
}

// oidc_token_header decodes a compact JWS header. The module reads two
// things out of it and neither is a claim: the `alg` that picks the
// at_hash digest, and the `typ` a logout token is explicitly typed with.
fn oidc_token_header(token string) ?cx.Node {
	parts := token.split('.')
	if parts.len != 3 {
		return none
	}
	hb := crypto_b64url_decode(parts[0]) or { return none }
	h := json_do_parse(hb.bytestr(), map[string]cx.Node{})
	if is_err_value(h) {
		return none
	}
	return h
}

fn oidc_token_alg(token string) string {
	h := oidc_token_header(token) or { return '' }
	return oidc_payload_str(h, 'alg') or { '' }
}

fn oidc_token_typ(token string) string {
	h := oidc_token_header(token) or { return '' }
	return oidc_payload_str(h, 'typ') or { '' }
}

// oidc_at_hash is OIDC Core §3.1.3.6: the base64url of the LEFT HALF of
// the digest, with the digest chosen by the ID token's own alg (EdDSA
// uses SHA-512).
fn oidc_at_hash(access_token string, alg string) string {
	mut d := sha256.sum256(access_token.bytes())
	if alg == 'EdDSA' || alg.ends_with('512') {
		d = sha512.sum512(access_token.bytes())
	} else if alg.ends_with('384') {
		d = sha512.sum384(access_token.bytes())
	}
	return oidc_b64url(d[..d.len / 2])
}

// OidcValidate carries the checks that DIFFER between the two callers of
// the §5 machine. A LOGIN (`complete`, `validate-id-token`) binds the
// token to the authorization request that asked for it. A REFRESH (OIDC
// Core §12.2, RULED: 1399-a §1) has no request to bind to and binds to the
// ORIGINAL claim-set instead: the nonce "SHOULD NOT be present … however,
// if it is present, its value MUST be the same as in the ID Token issued
// at the time of the original authentication", and `sub` / `aud` / `azp` /
// `auth_time` must be the original's. Everything else — signature, `iss`,
// `aud`, `azp`, `exp`, `iat`, `at_hash` — runs identically in both, which
// is why there is one function and not two.
struct OidcValidate {
	access_token string
	// login mode: a nonce MUST be present and equal `want_nonce`.
	bind_nonce   bool
	want_nonce   string
	max_age      string
	acr_values   []string
	// the opts handed to crypto:jwt-verify — empty, or carrying the
	// caller's NARROWED `expected-alg` allow-list (§5).
	verify_opts  cx.Node
	// refresh mode: continuity against the original [claims …].
	previous     cx.Node
	has_previous bool
}

// oidc_verify_opts reads `opts.alg` — the caller's NARROWING of the
// signature algorithms this deployment will accept — and renders it as
// the `expected-alg` allow-list crypto:jwt-verify already takes (§5;
// RULED: 1407-a §3). The knob only ever narrows: crypto checks its own
// supported roster BEFORE the allow-list, so listing `HS256` or `none`
// buys nothing, and this refuses the attempt by name rather than leaving
// a deployment to discover that every login now fails. `kid` pinning is
// deliberately NOT offered — JWKS rotation makes a pinned kid a
// self-inflicted outage.
//
// Returns the opts map for crypto, or an `[err]` the caller propagates.
fn oidc_verify_opts(call_opts cx.Node) cx.Node {
	for e in call_opts.map_entries() {
		if e.is_decl() || e.key_str() != 'alg' {
			continue
		}
		algs := crypto_node_str_list(e.value)
		if algs.len == 0 {
			return mk_err(oidc_err_arg,
				'E_OIDC_ARG_INVALID: opts.alg names no algorithm — it is an allow-list of JOSE alg values, one or several')
		}
		for a in algs {
			if a !in crypto_jwt_supported_algs {
				return mk_err(oidc_err_arg,
					'E_OIDC_ARG_INVALID: opts.alg can only NARROW the allow-list, and "${a}" is not in it (${crypto_jwt_supported_algs.join(", ")}) — HS* and none stay permanently refused for a token this module verifies')
			}
		}
		return oidc_map(['expected-alg'], [e.value])
	}
	return oidc_empty_map()
}

// oidc_previous_payload digs the decoded payload out of the original
// `[claims …]` a caller handed as `opts.previous`.
fn oidc_previous_payload(previous cx.Node) ?cx.Node {
	return oidc_claims_payload(previous)
}

// oidc_validate_id_token_opts is §5's entry point: the login shape,
// binding the token to `request@nonce`.
fn oidc_validate_id_token_opts(config cx.Element, request cx.Element, id_token string, now_node cx.Node, access_token string, acr_values []string, verify_opts cx.Node) cx.Node {
	return oidc_validate_claims(config, id_token, now_node, OidcValidate{
		access_token: access_token
		bind_nonce:   true
		want_nonce:   crypto_read_field_str(request, 'nonce') or { '' }
		max_age:      crypto_read_field_str(request, 'max-age') or { '' }
		acr_values:   acr_values
		verify_opts:  verify_opts
		previous:     cx.mk_element(cx.Element{})
		has_previous: false
	})
}

// oidc_validate_claims runs every check an RP owes beyond a signature.
// Each failure carries its OWN code (O-7): an integration that cannot
// tell "wrong nonce" from "expired" cannot be debugged.
fn oidc_validate_claims(config cx.Element, id_token string, now_node cx.Node, v OidcValidate) cx.Node {
	access_token := v.access_token
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	mut jwks := cx.mk_element(cx.Element{})
	mut have_jwks := false
	for it in provider.items {
		if it.is_element() && it.element_head().name == 'jwks' {
			jwks = it
			have_jwks = true
		}
	}
	if !have_jwks {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider carries no [jwks …] — discovery fetches it')
	}
	// (1) signature + temporal + structure, delegated — with the caller's
	// narrowed `expected-alg` allow-list when one was given (§5). Its
	// CXER371x code propagates unchanged: this module does not restate
	// crypto's answers, and an alg outside the narrowed set is crypto's
	// own CXER3713 for the same reason an HS256 ID token is.
	claims := crypto_jwt_verify([crypto_string_node(id_token), jwks, now_node, v.verify_opts])
	if is_err_value(claims) {
		return claims
	}
	payload := oidc_claims_payload(claims) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: the verified claim-set carries no payload')
	}
	client_id := crypto_read_field_str(config, 'client-id') or { '' }
	issuer := oidc_endpoint(provider, 'issuer') or { '' }

	// (2) iss must equal the provider's issuer EXACTLY — never a prefix.
	tok_iss := oidc_payload_str(payload, 'iss') or { '' }
	if tok_iss.trim_right('/') != issuer.trim_right('/') {
		return mk_err(oidc_err_issuer,
			'E_OIDC_ISSUER_MISMATCH: the token names ${tok_iss}, the provider is ${issuer}')
	}
	// (3) sub is the principal. OIDC Core §2 makes it REQUIRED, and every
	// consumer downstream — session's principal, authz's subject — reads
	// it, so a token without one would mint a session for nobody (#1407).
	tok_sub := oidc_payload_str(payload, 'sub') or { '' }
	if tok_sub == '' {
		return mk_err(oidc_err_claim,
			'E_OIDC_CLAIM_INVALID: the ID token carries no sub — OIDC Core §2 makes it required, and it is the principal every consumer reads')
	}
	// (4) aud must contain the client id; azp must pin it when aud is plural.
	auds := oidc_str_list(crypto_jmap_get(payload, 'aud') or { cx.mk_element(cx.Element{}) })
	if client_id !in auds {
		return mk_err(oidc_err_claim, 'E_OIDC_CLAIM_INVALID: aud does not contain the client id')
	}
	if auds.len > 1 {
		azp := oidc_payload_str(payload, 'azp') or { '' }
		if azp != client_id {
			return mk_err(oidc_err_claim,
				'E_OIDC_CLAIM_INVALID: aud has ${auds.len} values, so azp must equal the client id (got "${azp}")')
		}
	}
	// (5) nonce. In the LOGIN shape it binds the token to THIS
	// authorization request. On a REFRESH (§12.2) there is no request to
	// bind to: an absent nonce is correct, and a present one must equal
	// the original's — Entra returns the original, which is why the check
	// has to be possible rather than skipped (RULED: 1399-a §1).
	tok_nonce := oidc_payload_str(payload, 'nonce') or { '' }
	if v.bind_nonce {
		if v.want_nonce == '' || !crypto_ct_equal(v.want_nonce.bytes(), tok_nonce.bytes()) {
			return mk_err(oidc_err_binding, 'E_OIDC_BINDING_MISMATCH: the token nonce does not match the authorization request')
		}
	}
	// (6) at_hash binds the ID token to the access token it arrived with.
	// When `aud` is plural it is REQUIRED, not optional: that is the one
	// shape where the ID token alone cannot say which party the access
	// token was issued to (oidc.md §5; #1407).
	mut at_hash_present := false
	if _ := oidc_payload_str(payload, 'at_hash') {
		at_hash_present = true
	}
	if at_hash := oidc_payload_str(payload, 'at_hash') {
		if access_token == '' {
			return mk_err(oidc_err_claim, 'E_OIDC_CLAIM_INVALID: the token carries at_hash but no access token was supplied')
		}
		if !crypto_ct_equal(at_hash.bytes(), oidc_at_hash(access_token, oidc_token_alg(id_token)).bytes()) {
			return mk_err(oidc_err_claim, 'E_OIDC_CLAIM_INVALID: at_hash does not match the access token')
		}
	}
	if auds.len > 1 && !at_hash_present {
		return mk_err(oidc_err_claim,
			'E_OIDC_CLAIM_INVALID: aud has ${auds.len} values, so at_hash is required — it is what binds the access token to this party')
	}
	// (7) auth_time, when the request asked for a max age.
	if v.max_age != '' {
		auth_time := oidc_payload_int(payload, 'auth_time') or {
			return mk_err(oidc_err_claim, 'E_OIDC_CLAIM_INVALID: max_age was requested but the token has no auth_time')
		}
		now_secs := crypto_jwt_now_secs(now_node)
		if now_secs - auth_time > v.max_age.i64() {
			return mk_err(oidc_err_claim,
				'E_OIDC_CLAIM_INVALID: auth_time ${auth_time} is older than max_age ${v.max_age} at ${now_secs}')
		}
	}
	// (8) acr, when the request asked for one (RULED: 1409-b). A returned
	// `acr` outside the set asked for is a weaker authentication than the
	// deployment required, and silently accepting it is the whole failure
	// mode an acr_values request exists to prevent. `amr` is projected
	// as-is in the payload and is policy's business, not this module's.
	if v.acr_values.len > 0 {
		if tok_acr := oidc_payload_str(payload, 'acr') {
			if tok_acr !in v.acr_values {
				return mk_err(oidc_err_claim,
					'E_OIDC_CLAIM_INVALID: the token carries acr "${tok_acr}", which is not one of the requested acr_values "${v.acr_values.join(' ')}"')
			}
		}
	}
	// (9) §12.2 continuity — the refreshed token must be about the same
	// authentication as the original. Skipped without `opts.previous`:
	// the honest refresh-token-only caller keeps working, and what it
	// gives up is continuity, never signature, issuer, audience or expiry
	// (RULED: 1399-a §1(b) refused).
	if v.has_previous {
		prev := oidc_previous_payload(v.previous) or {
			return mk_err(oidc_err_arg,
				'E_OIDC_ARG_INVALID: opts.previous is not the [claims …] value oidc:claims returns')
		}
		prev_nonce := oidc_payload_str(prev, 'nonce') or { '' }
		if tok_nonce != '' && tok_nonce != prev_nonce {
			return mk_err(oidc_err_binding,
				'E_OIDC_BINDING_MISMATCH: the refreshed token carries nonce "${tok_nonce}", the original authentication used "${prev_nonce}" (OIDC Core §12.2)')
		}
		prev_sub := oidc_payload_str(prev, 'sub') or { '' }
		if tok_sub != prev_sub {
			return mk_err(oidc_err_claim,
				'E_OIDC_CLAIM_INVALID: the refreshed token is about sub "${tok_sub}", the original authentication was about "${prev_sub}" (OIDC Core §12.2)')
		}
		prev_auds := oidc_str_list(crypto_jmap_get(prev, 'aud') or { cx.mk_element(cx.Element{}) })
		if auds.join(' ') != prev_auds.join(' ') {
			return mk_err(oidc_err_claim,
				'E_OIDC_CLAIM_INVALID: the refreshed token names aud "${auds.join(' ')}", the original named "${prev_auds.join(' ')}" (OIDC Core §12.2)')
		}
		tok_azp := oidc_payload_str(payload, 'azp') or { '' }
		prev_azp := oidc_payload_str(prev, 'azp') or { '' }
		if tok_azp != prev_azp {
			return mk_err(oidc_err_claim,
				'E_OIDC_CLAIM_INVALID: the refreshed token names azp "${tok_azp}", the original named "${prev_azp}" (OIDC Core §12.2)')
		}
		// auth_time is the ORIGINAL authentication time: compared only
		// when both carry one, because a provider that omits it from the
		// refreshed token has not re-authenticated anybody.
		if tok_at := oidc_payload_int(payload, 'auth_time') {
			if prev_at := oidc_payload_int(prev, 'auth_time') {
				if tok_at != prev_at {
					return mk_err(oidc_err_claim,
						'E_OIDC_CLAIM_INVALID: the refreshed token says auth_time ${tok_at}, the original authentication was at ${prev_at} (OIDC Core §12.2)')
				}
			}
		}
	}
	return claims
}

fn oidc_validate_id_token_verb(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: validate-id-token expects an [oidc-config …]')
	}
	request := oidc_elem(args[1], 'auth-request') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: validate-id-token expects an [auth-request …]')
	}
	id_token := crypto_arg_str(args[2]) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: validate-id-token expects the token as a string')
	}
	access_token := crypto_opt_str(args, 4, 'access-token', '')
	call_opts := if args.len > 4 { args[4] } else { cx.mk_empty_map() }
	verify_opts := oidc_verify_opts(call_opts)
	if is_err_value(verify_opts) {
		return verify_opts
	}
	return oidc_validate_id_token_opts(config, request, id_token, args[3], access_token,
		oidc_acr_values(config, call_opts), verify_opts)
}

// oidc_acr_values — what the authorization request ASKED for: the call's
// own `opts.acr-values` when given, otherwise the config's, which is what
// `authorize-url` emitted as `acr_values` (RULED: 1409-b). Absent means no
// ACR was requested, and then nothing is checked: a provider is free to
// report the acr it used.
fn oidc_acr_values(config cx.Element, call_opts cx.Node) []string {
	mut s := ''
	for e in call_opts.map_entries() {
		if !e.is_decl() && e.key_str() == 'acr-values' {
			s = oidc_scalar_str(e.value) or { '' }
		}
	}
	if s == '' {
		s = crypto_read_field_str(config, 'acr-values') or { '' }
	}
	if s == '' {
		return []string{}
	}
	mut out := []string{}
	for w in s.split(' ') {
		if w != '' {
			out << w
		}
	}
	return out
}

// ── §3.2 complete / refresh ─────────────────────────────────────────────────

pub fn oidc_complete(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: complete expects an [oidc-config …]')
	}
	request := oidc_elem(args[1], 'auth-request') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: complete expects the [auth-request …] begin returned')
	}
	cb := crypto_opts(args[2])
	ca := oidc_client_auth_of(args[3]) or {
		return mk_err(oidc_err_client_auth,
			'E_OIDC_CLIENT_AUTH_INVALID: expected [client-auth method=:secret-basic|:secret-post|:private-key-jwt|:none …]')
	}
	now_secs := crypto_jwt_now_secs(args[4])
	call_opts := if args.len > 5 { args[5] } else { cx.mk_empty_map() }
	// §5's narrowed algorithm allow-list, read BEFORE the code is spent:
	// a malformed `opts.alg` is the caller's own bug, and finding it out
	// after the exchange would have burned an authorization code to say
	// so (RULED: 1407-a §3).
	verify_opts := oidc_verify_opts(call_opts)
	if is_err_value(verify_opts) {
		return verify_opts
	}

	// (1) an IdP-reported error is the IdP's answer, surfaced verbatim —
	// `error_uri` included (RULED: 1409-b), because the page it names is
	// often the only place a tenant's own reason is written down.
	if e := cb['error'] {
		msg := crypto_jstr(e) or { '' }
		desc := if d := cb['error_description'] { crypto_jstr(d) or { '' } } else { '' }
		uri := if u := cb['error_uri'] { crypto_jstr(u) or { '' } } else { '' }
		mut m := 'E_OIDC_PROVIDER_ERROR: ${msg}'
		if desc != '' {
			m += ': ' + desc
		}
		m += oidc_error_uri_suffix(uri)
		return mk_err(oidc_err_provider, m)
	}
	auth_code := if c := cb['code'] { crypto_jstr(c) or { '' } } else { '' }
	if auth_code == '' {
		return mk_err(oidc_err_callback, 'E_OIDC_CALLBACK_INVALID: the callback carries no code')
	}
	// (2) state BEFORE the code is spent — this is the CSRF check, and
	// spending the code first would defeat the point of having it.
	got_state := if s := cb['state'] { crypto_jstr(s) or { '' } } else { '' }
	want_state := crypto_read_field_str(request, 'state') or { '' }
	if want_state == '' || !crypto_ct_equal(want_state.bytes(), got_state.bytes()) {
		return mk_err(oidc_err_binding, 'E_OIDC_BINDING_MISMATCH: the callback state does not match the authorization request')
	}
	// (3) RFC 9207 issuer identification, also BEFORE the code is spent
	// (RULED: 1409-b). A relying party configured for several identity
	// providers must be able to tell which one answered before it redeems
	// the code at a token endpoint — that is the mix-up attack, and the
	// citation at oidc.md §10 was there while the parameter was never read.
	provider_for_iss := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	want_iss := (oidc_endpoint(provider_for_iss, 'issuer') or { '' }).trim_right('/')
	got_iss := if i := cb['iss'] { crypto_jstr(i) or { '' } } else { '' }
	if got_iss != '' {
		if got_iss.trim_right('/') != want_iss {
			return mk_err(oidc_err_issuer,
				'E_OIDC_ISSUER_MISMATCH: the callback names issuer ${got_iss}, this config is for ${want_iss} (RFC 9207)')
		}
	} else if oidc_advertises_iss(provider_for_iss) {
		// The provider PROMISED one in its discovery document, so a
		// callback without it is either not from that provider or has been
		// stripped on the way — and either way the promise is the point.
		return mk_err(oidc_err_callback,
			'E_OIDC_CALLBACK_INVALID: the provider advertises authorization_response_iss_parameter_supported, so the callback must carry iss (RFC 9207) and this one carries none')
	}
	// (4) the request's own PKCE verifier. An empty one would POST
	// `code_verifier=` and let the provider decide what that means. PKCE
	// is not optional here (§3.3), so the malformed request is refused on
	// this side (#1407) — and BEFORE the provider-capability check below,
	// because a request this module could not have built is the caller's
	// bug whatever the provider supports.
	verifier := crypto_read_field_str(request, 'code-verifier') or { '' }
	if verifier == '' {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: the [auth-request …] carries no code-verifier — PKCE is not optional, build the request with begin')
	}
	// (5) §3.4: a `:none` public client is accepted only with PKCE, and
	// this module always sends S256 — so a provider that does not
	// advertise S256 is one this client cannot authenticate to at all
	// (#1407). `begin` refuses the same shape when it was told the
	// client auth, which is earlier; this is the check that cannot be
	// skipped.
	if e := oidc_pkce_unavailable(provider_for_iss, ca.method) {
		return e
	}
	if oidc_client_auth_mints_assertion(ca.method) {
		if d := cap_guard('random', 'oidc: the client assertion jti (private_key_jwt or client_secret_jwt)') {
			return d
		}
	}
	// (6) exchange.
	redirect_uri := crypto_read_field_str(config, 'redirect-uri') or { '' }
	parsed := oidc_token_post(config, ca, [
		['grant_type', 'authorization_code'],
		['code', auth_code],
		['redirect_uri', redirect_uri],
		['code_verifier', verifier],
	], now_secs, oidc_transport_map(config, call_opts))
	if is_err_value(parsed) {
		return parsed
	}
	id_token := oidc_payload_str(parsed, 'id_token') or {
		return mk_err(oidc_err_exchange, 'E_OIDC_TOKEN_EXCHANGE_FAILED: the token response carries no id_token')
	}
	access_token := oidc_payload_str(parsed, 'access_token') or { '' }
	// (6) + (7) validation, including at_hash against the access token —
	// and the ONE bounded JWKS re-fetch when the `kid` is unknown, which is
	// what a rotation looks like from here (RULED: 1405-a §3).
	claims, refreshed := oidc_validate_claims_refetching(config, id_token, args[4], OidcValidate{
		access_token: access_token
		bind_nonce:   true
		want_nonce:   crypto_read_field_str(request, 'nonce') or { '' }
		max_age:      crypto_read_field_str(request, 'max-age') or { '' }
		acr_values:   oidc_acr_values(config, call_opts)
		verify_opts:  verify_opts
		previous:     cx.mk_element(cx.Element{})
		has_previous: false
	}, call_opts)
	if is_err_value(claims) {
		return claims
	}
	return oidc_with_refreshed(oidc_build_tokens(parsed, claims, now_secs), refreshed)
}

// oidc_err_prefix — the `E_OIDC_…` word each code's message opens with.
// One table, so a refusal built anywhere in this module reads the same as
// the ones written by hand (RULED: 1408-a §1).
fn oidc_err_prefix(err_code string) string {
	return match err_code {
		oidc_err_discovery { 'E_OIDC_DISCOVERY_FAILED' }
		oidc_err_issuer { 'E_OIDC_ISSUER_MISMATCH' }
		oidc_err_config { 'E_OIDC_CONFIG_INVALID' }
		oidc_err_provider { 'E_OIDC_PROVIDER_ERROR' }
		oidc_err_callback { 'E_OIDC_CALLBACK_INVALID' }
		oidc_err_binding { 'E_OIDC_BINDING_MISMATCH' }
		oidc_err_exchange { 'E_OIDC_TOKEN_EXCHANGE_FAILED' }
		oidc_err_client_auth { 'E_OIDC_CLIENT_AUTH_INVALID' }
		oidc_err_claim { 'E_OIDC_CLAIM_INVALID' }
		oidc_err_logout { 'E_OIDC_LOGOUT_TOKEN_INVALID' }
		else { 'E_OIDC_ARG_INVALID' }
	}
}

// oidc_transport_refusal — how EVERY dialing verb in this module answers a
// transport fault (RULED: 1408-a). The two rules and the shape they share are
// `transport_refusal.v`; what belongs to this module is the `E_OIDC_…` word.
fn oidc_transport_refusal(err_code string, what string, e cx.Node) cx.Node {
	return transport_refusal(err_code, oidc_err_prefix(err_code), what, e)
}

// oidc_advertises_iss — did the discovery document PROMISE an
// authorization-response `iss` (RFC 9207)? Recorded by
// `oidc_build_provider` only when the document said true.
fn oidc_advertises_iss(provider cx.Element) bool {
	if sv := provider.attr_val('iss-parameter-supported') {
		return cx.scalar_value_str_public(sv) == 'true'
	}
	return false
}

// oidc_error_uri_suffix carries the provider's own `error_uri` VERBATIM
// (RULED: 1409-b). It is a URI the tenant's administrator can open, and
// re-wording or truncating it would destroy the only part of a provider
// error a relying party cannot reconstruct.
fn oidc_error_uri_suffix(uri string) string {
	if uri == '' {
		return ''
	}
	return ' (see ${uri})'
}

fn oidc_refresh(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: refresh expects an [oidc-config …]')
	}
	// cx-core-code#374: a [?secret] refresh token (the shape the secrets seam
	// hands an operation) is CONSUMED here — it goes onto the token request and
	// is never answered, as the client-auth secret field is (crypto_read_field_str;
	// RULED: SEC-1, Letter 34.3)
	rt_node := secret_consume(args[1]) or { args[1] }
	refresh_token := crypto_arg_str(rt_node) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: refresh expects the refresh token as a string')
	}
	ca := oidc_client_auth_of(args[2]) or {
		return mk_err(oidc_err_client_auth, 'E_OIDC_CLIENT_AUTH_INVALID: expected a [client-auth …] element')
	}
	now_secs := crypto_jwt_now_secs(args[3])
	opts_node := if args.len > 4 { args[4] } else { cx.mk_empty_map() }
	// §5's narrowed allow-list, read before the refresh token is spent
	// (RULED: 1407-a §3).
	verify_opts := oidc_verify_opts(opts_node)
	if is_err_value(verify_opts) {
		return verify_opts
	}
	if oidc_client_auth_mints_assertion(ca.method) {
		if d := cap_guard('random', 'oidc: the client assertion jti (private_key_jwt or client_secret_jwt)') {
			return d
		}
	}
	parsed := oidc_token_post(config, ca, [
		['grant_type', 'refresh_token'],
		['refresh_token', refresh_token],
	], now_secs, oidc_transport_map(config, opts_node))
	if is_err_value(parsed) {
		return parsed
	}
	// §3.2: rotation is honoured. When the response carries a NEW refresh
	// token it is what comes back, and the caller must persist it — keeping
	// the old one silently loses the session at the next refresh.
	//
	// RULED: 1399-a §1 — and the ID token, when one comes back, is
	// REVALIDATED per OIDC Core §12.2 rather than discarded. Before this
	// the returned value always carried `[no-claims]`, so a deployment
	// that refreshed a session and then read the principal off the result
	// got a refusal.
	id_token := oidc_payload_str(parsed, 'id_token') or {
		return oidc_build_tokens(parsed, cx.mk_element(cx.Element{
			name:  'no-claims'
			attrs: [
				crypto_str_attr('reason', "the provider's refresh response carried no id_token"),
			]
		}), now_secs)
	}
	access_token := oidc_payload_str(parsed, 'access_token') or { '' }
	mut previous := cx.mk_element(cx.Element{})
	mut has_previous := false
	for e in opts_node.map_entries() {
		if !e.is_decl() && e.key_str() == 'previous' {
			previous = e.value
			has_previous = true
		}
	}
	claims, refreshed := oidc_validate_claims_refetching(config, id_token, args[3], OidcValidate{
		access_token: access_token
		bind_nonce:   false
		max_age:      ''
		acr_values:   oidc_acr_values(config, opts_node)
		verify_opts:  verify_opts
		previous:     previous
		has_previous: has_previous
	}, opts_node)
	if is_err_value(claims) {
		return claims
	}
	return oidc_with_refreshed(oidc_build_tokens(parsed, claims, now_secs), refreshed)
}

// oidc_client_credentials is §3.2's machine grant (RULED: #728 CK-7). It
// is `refresh`'s sibling on the same token endpoint, and the two
// differences carry the whole meaning of the grant: there is no user, so
// no ID token is asked for and none is validated; and a machine token is
// RE-MINTED before `expires-at` rather than refreshed, so a
// `refresh_token` in the response is DROPPED rather than carried.
// Passing one back would invite a caller to build exactly the refresh
// loop this grant exists to avoid.
fn oidc_client_credentials(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: client-credentials expects an [oidc-config …]')
	}
	ca := oidc_client_auth_of(args[1]) or {
		return mk_err(oidc_err_client_auth, 'E_OIDC_CLIENT_AUTH_INVALID: expected a [client-auth …] element')
	}
	now_secs := crypto_jwt_now_secs(args[2])
	if oidc_client_auth_mints_assertion(ca.method) {
		if d := cap_guard('random', 'oidc: the client assertion jti (private_key_jwt or client_secret_jwt)') {
			return d
		}
	}
	mut grant := [['grant_type', 'client_credentials']]
	// §3.2: `scope` rides on opts when the caller wants one. An absent
	// scope is not an empty scope — the parameter is omitted entirely, so
	// the IdP applies whatever the client is registered for.
	scope := crypto_opt_str(args, 3, 'scope', '')
	if scope != '' {
		grant << ['scope', scope]
	}
	parsed := oidc_token_post(config, ca, grant, now_secs, oidc_transport_map(config,
		if args.len > 3 { args[3] } else { cx.mk_empty_map() }))
	if is_err_value(parsed) {
		return parsed
	}
	// §7: a token response carrying no access_token is CXER5306 — the
	// same code `complete` answers for a missing id_token, because in
	// both cases the exchange nominally succeeded and produced nothing
	// the caller can use.
	access := oidc_payload_str(parsed, 'access_token') or {
		return mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the token response carries no access_token')
	}
	return oidc_build_machine_tokens(parsed, access, now_secs)
}

// ── §3.2 the jwt-bearer grant — RFC 7523 §2.1 (cx-platform-connector#34;
// owner 2026-10-21, G-1 (a)) ─────────────────────────────────────────────
//
// A service account's machine grant: the account signs an assertion with its
// own key and POSTs it as the grant itself —
// `grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion=<jwt>`.
// It is NOT client_credentials (that grant authenticates a client and asks
// for its token; this one presents a signed statement as the authorization),
// and it is what Google's service accounts speak: the key arrives as PKCS#8
// PEM in the account's JSON, `crypto:private-key-from-pem` reads it, and
// this verb signs with it.
//
// The assertion: `iss` = the config's client-id (the account), `aud` = the
// provider's token endpoint, `iat` = $now, `exp` = $now + 300, `scope` =
// opts.scope (Google reads the requested scopes from the ASSERTION, not from
// a form parameter), `sub` = opts.sub when given (the user an account with
// domain-wide delegation acts for). No `jti`: RFC 7523 §3 makes it optional,
// and leaving it out keeps the verb free of the `random` capability — the
// assertion is a pure function of (config, key, now, opts). The answer is
// the same `[tokens access= token-type= expires-at= [scope …]]` the machine
// grant returns, with any refresh_token dropped: a bearer assertion is
// re-minted, never refreshed (CK-7's reasoning, unchanged).
fn oidc_jwt_bearer(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: jwt-bearer expects an [oidc-config …]')
	}
	mut key := args[1]
	mut iss := crypto_read_field_str(config, 'client-id') or { '' }
	mut kid := crypto_opt_str(args, 3, 'kid', '')
	// The key file a service account is issued, AS ISSUED (Google's JSON:
	// client_email, private_key, private_key_id): `[service-account-key
	// <text>]`, the text a string or the `[?secret]` a connector resolved.
	// It is CONSUMED here, where the key is used, and never returned — the
	// same rule as the client-auth `[secret …]` child (RULED: SEC-1, Letter
	// 34.3) — so a deployment binds the file whole and no cx value holds the
	// key. The file is the authority on the account: its client_email is the
	// assertion's iss, and its private_key_id the header's kid unless
	// opts.kid names one. A refusal names the field, never its value.
	if key.is_element() && key.element_head().name == 'service-account-key' {
		kf := key.element()
		if kf.items.len != 1 {
			return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: [service-account-key] carries the key file\'s JSON text as its one item')
		}
		mut raw := kf.items[0]
		if inner := secret_consume(raw) {
			raw = inner
		}
		text := crypto_arg_str(raw) or {
			return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: [service-account-key] carries the key file\'s JSON text as its one item')
		}
		parsed := json_do_parse(text, map[string]cx.Node{})
		if is_err_value(parsed) {
			return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: the service-account key file is not JSON')
		}
		email := oidc_payload_str(parsed, 'client_email') or { '' }
		pem := oidc_payload_str(parsed, 'private_key') or { '' }
		if email == '' || pem == '' {
			return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: the service-account key file carries no client_email or no private_key')
		}
		k := crypto_private_key_from_pem(crypto_string_node(pem))
		if is_err_value(k) {
			return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: the key file\'s private_key is not a PEM private key cx reads (PKCS#8, PKCS#1 or SEC 1, unencrypted)')
		}
		key = k
		iss = email
		if kid == '' {
			kid = oidc_payload_str(parsed, 'private_key_id') or { '' }
		}
	}
	alg_opt := crypto_opt_str(args, 3, 'alg', '')
	alg := if alg_opt != '' { alg_opt } else { oidc_default_alg(key) }
	if alg == '' {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: jwt-bearer signs with an [rsa-private-key …] or [ec-private-key …] (crypto:private-key-from-pem reads one from PEM), or a [service-account-key …] file')
	}
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	endpoint := oidc_endpoint(provider, 'token-endpoint') or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider has no token-endpoint')
	}
	if iss == '' {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: jwt-bearer needs the config\'s client-id — the account the assertion is issued by')
	}
	assertion := oidc_bearer_assertion(iss, endpoint, key, alg, crypto_jwt_now_secs(args[2]),
		crypto_opt_str(args, 3, 'scope', ''), crypto_opt_str(args, 3, 'sub', ''), kid)
	if is_err_value(assertion) {
		return assertion
	}
	jwt := crypto_arg_str(assertion) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: the jwt-bearer assertion did not sign')
	}
	grant := [['grant_type', 'urn:ietf:params:oauth:grant-type:jwt-bearer'],
		['assertion', jwt]]
	parsed := oidc_token_post(config, OidcClientAuth{
		method: 'grant-assertion'
	}, grant, crypto_jwt_now_secs(args[2]), oidc_transport_map(config, if args.len > 3 {
		args[3]
	} else {
		cx.mk_empty_map()
	}))
	if is_err_value(parsed) {
		return parsed
	}
	access := oidc_payload_str(parsed, 'access_token') or {
		return mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the token response carries no access_token')
	}
	return oidc_build_machine_tokens(parsed, access, crypto_jwt_now_secs(args[2]))
}

// oidc_bearer_assertion is PURE: the signed RFC 7523 §2.1 assertion. A
// signing refusal (a key inconsistent with alg, a malformed key) is crypto's
// own code, propagated unchanged — this module does not restate crypto's
// answers (§8).
fn oidc_bearer_assertion(iss string, aud string, key cx.Node, alg string, now_secs i64, scope string, sub string, kid string) cx.Node {
	mut ckeys := ['iss']
	mut cvals := [crypto_string_node(iss)]
	if sub != '' {
		ckeys << 'sub'
		cvals << crypto_string_node(sub)
	}
	ckeys << 'aud'
	cvals << crypto_string_node(aud)
	if scope != '' {
		ckeys << 'scope'
		cvals << crypto_string_node(scope)
	}
	ckeys << 'iat'
	cvals << bytes_int_node(now_secs)
	ckeys << 'exp'
	cvals << bytes_int_node(now_secs + 300)
	mut okeys := ['alg']
	mut ovals := [crypto_string_node(alg)]
	// `kid` names the key in the header (Google: the JSON's private_key_id),
	// so a provider holding several keys for one account picks the right one.
	if kid != '' {
		okeys << 'kid'
		ovals << crypto_string_node(kid)
	}
	return crypto_jwt_sign([oidc_map(ckeys, cvals), key, oidc_map(okeys, ovals)])
}

// oidc_build_machine_tokens is PURE, and it is deliberately NOT
// oidc_build_tokens. The user-grant builder carries `refresh_token`
// through; §3.2 says the machine grant returns none, so a response that
// volunteers one has it DROPPED here rather than handed on. The two
// builders standing side by side is the point — the difference between
// the grants is one function, and a test can hold both against the same
// response.
fn oidc_build_machine_tokens(parsed cx.Node, access string, now_secs i64) cx.Node {
	mut attrs := [crypto_str_attr('access', access)]
	if v := oidc_payload_str(parsed, 'token_type') {
		attrs << crypto_str_attr('token-type', v)
	}
	if v := oidc_payload_int(parsed, 'expires_in') {
		attrs << cx.new_attribute('expires-at', cx.sv_of(now_secs + v), cx.AttributeMeta{})
	}
	mut items := []cx.Node{}
	// §3.2 writes the granted scopes as `[scope …]` — a CHILD, which is
	// the notation §2.2 uses for items throughout, as against the
	// `access=` / `token-type=` attributes written on the same line. RFC
	// 6749 §5.1 puts them on the wire as one space-delimited string, so
	// splitting it here is what makes the value one scope per item
	// rather than a string every caller has to re-split.
	if s := oidc_payload_str(parsed, 'scope') {
		mut granted := []cx.Node{}
		for w in s.split(' ') {
			if w != '' {
				granted << crypto_string_node(w)
			}
		}
		items << cx.mk_element(cx.Element{
			name:  'scope'
			items: granted
		})
	}
	return cx.mk_element(cx.Element{
		name:  'tokens'
		attrs: attrs
		items: items
	})
}

// ── §3.2 the device grant — RFC 8628, in two verbs (RULED: 1394-b) ──────────
//
// The grant a TERMINAL logs in with: a CLI, an agent on a machine with no
// browser, a device with no keyboard worth typing a password on. It is the
// third way a principal reaches a session in this module — `complete` is
// the browser's, `client-credentials` is a machine's OWN identity, and this
// one is a PERSON authorizing a device out of band.
//
// Two verbs rather than one, because the flow has two instants separated by
// a human walking to another screen: `device-begin` asks for the codes and
// answers them to be rendered, and `device-poll` asks the token endpoint
// whether that has happened yet. A single verb would have to block, and a
// verb that blocks for the length of a person's attention is not one a
// deployment can mount behind a request.
//
// Waiting is a VALUE. `device-poll` answers `[device-pending …]` while the
// authorization has not happened — never a refusal — because a code meaning
// "not yet" caught by a caller's error handling would turn the normal state
// of the flow into a fault (RFC 8628 §3.5, `sso.md` §5.4).

// oidc_device_endpoint_of reads the device authorization endpoint a
// provider published. Its absence is a CONFIGURATION refusal: the flow
// cannot start, and saying so before the dial is what keeps a deployment
// from reading a connection error as a network problem.
fn oidc_device_endpoint_of(provider cx.Element) ?string {
	return oidc_endpoint(provider, 'device-authorization-endpoint')
}

const oidc_device_grant_type = 'urn:ietf:params:oauth:grant-type:device_code'
const oidc_device_default_interval = i64(5)

fn oidc_device_begin(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: device-begin expects an [oidc-config …]')
	}
	ca := oidc_client_auth_of(args[1]) or {
		return mk_err(oidc_err_client_auth, 'E_OIDC_CLIENT_AUTH_INVALID: expected a [client-auth …] element')
	}
	now_secs := crypto_jwt_now_secs(args[2])
	call_opts := if args.len > 3 { args[3] } else { cx.mk_empty_map() }
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	endpoint := oidc_device_endpoint_of(provider) or {
		return mk_err(oidc_err_config,
			'E_OIDC_CONFIG_INVALID: the provider publishes no device_authorization_endpoint — this identity provider runs no device flow, and the deployment that asked for one is configured for a grant it does not have (RFC 8628 §4)')
	}
	// The client assertion's audience is the TOKEN endpoint even here: RFC
	// 7523 §3 binds the assertion to the authorization server, and the
	// device authorization endpoint is the same server's other door.
	token_endpoint := oidc_endpoint(provider, 'token-endpoint') or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider has no token-endpoint')
	}
	if oidc_client_auth_mints_assertion(ca.method) {
		if d := cap_guard('random', 'oidc: the client assertion jti (private_key_jwt or client_secret_jwt)') {
			return d
		}
	}
	client_id := crypto_read_field_str(config, 'client-id') or { '' }
	hdrs, auth_pairs := oidc_client_auth_parts(ca, client_id, token_endpoint, now_secs) or {
		return oidc_err_node(err)
	}
	mut pairs := [][]string{}
	for p in auth_pairs {
		pairs << p
	}
	// RFC 8628 §3.1: `scope` when the client wants one. An absent scope is
	// not an empty scope — exactly as in `client-credentials`.
	config_scope := crypto_read_field_str(config, 'scope') or { '' }
	scope := crypto_opt_str(args, 3, 'scope', config_scope)
	if scope != '' {
		pairs << ['scope', scope]
	}
	transport := oidc_transport_map(config, call_opts)
	resp := oidc_http_post_form(endpoint, hdrs, oidc_form_encode(pairs), transport)
	if is_err_value(resp) {
		return oidc_transport_refusal(oidc_err_exchange, 'the device authorization POST to ${endpoint} did not complete',
			resp)
	}
	status := oidc_resp_status(resp)
	parsed := json_do_parse(oidc_resp_text(resp), map[string]cx.Node{})
	if status / 100 != 2 {
		if !is_err_value(parsed) {
			e := oidc_payload_str(parsed, 'error') or { '' }
			if e != '' {
				d := oidc_payload_str(parsed, 'error_description') or { '' }
				u := oidc_payload_str(parsed, 'error_uri') or { '' }
				mut m := 'E_OIDC_PROVIDER_ERROR: ${e}'
				if d != '' {
					m += ': ' + d
				}
				m += oidc_error_uri_suffix(u)
				return oidc_maybe_retry_after(mk_err(oidc_err_provider, m), resp)
			}
		}
		return oidc_refuse_with_retry_after(oidc_err_exchange, 'the device authorization endpoint at ${endpoint} answered ${status}',
			resp)
	}
	if is_err_value(parsed) {
		return mk_err(oidc_err_exchange, 'E_OIDC_TOKEN_EXCHANGE_FAILED: the device authorization response is not JSON')
	}
	// RFC 8628 §3.2 makes device_code, user_code, verification_uri and
	// expires_in REQUIRED. A response missing one is not a flow that can be
	// continued, and answering it anyway would hand a caller a value whose
	// poll can only fail later, further from the cause.
	device_code := oidc_payload_str(parsed, 'device_code') or {
		return mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the device authorization response carries no device_code (RFC 8628 §3.2)')
	}
	user_code := oidc_payload_str(parsed, 'user_code') or {
		return mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the device authorization response carries no user_code (RFC 8628 §3.2)')
	}
	verification_uri := oidc_payload_str(parsed, 'verification_uri') or {
		return mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the device authorization response carries no verification_uri (RFC 8628 §3.2)')
	}
	mut attrs := [
		crypto_str_attr('device-code', device_code),
		crypto_str_attr('user-code', user_code),
		crypto_str_attr('verification-uri', verification_uri),
	]
	if v := oidc_payload_str(parsed, 'verification_uri_complete') {
		attrs << crypto_str_attr('verification-uri-complete', v)
	}
	// `expires-at` rather than `expires_in`, for the same reason `[tokens]`
	// carries one: a duration is only meaningful next to the instant it was
	// read, and the caller that persists this value across a redirect no
	// longer has that instant.
	if v := oidc_payload_int(parsed, 'expires_in') {
		attrs << cx.new_attribute('expires-at', cx.sv_of(now_secs + v), cx.AttributeMeta{})
	}
	interval := oidc_payload_int(parsed, 'interval') or { oidc_device_default_interval }
	attrs << cx.new_attribute('interval', cx.sv_of(interval), cx.AttributeMeta{})
	return cx.mk_element(cx.Element{
		name:  'device-authorization'
		attrs: attrs
	})
}

fn oidc_device_poll(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: device-poll expects an [oidc-config …]')
	}
	auth := oidc_elem(args[1], 'device-authorization') or {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: device-poll expects the [device-authorization …] value device-begin returned')
	}
	ca := oidc_client_auth_of(args[2]) or {
		return mk_err(oidc_err_client_auth, 'E_OIDC_CLIENT_AUTH_INVALID: expected a [client-auth …] element')
	}
	now_secs := crypto_jwt_now_secs(args[3])
	call_opts := if args.len > 4 { args[4] } else { cx.mk_empty_map() }
	verify_opts := oidc_verify_opts(call_opts)
	if is_err_value(verify_opts) {
		return verify_opts
	}
	device_code := crypto_read_field_str(auth, 'device-code') or { '' }
	if device_code == '' {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: the [device-authorization …] carries no device-code')
	}
	interval_str := crypto_read_field_str(auth, 'interval') or { '' }
	interval := interval_str.i64()
	cur_interval := if interval > 0 { interval } else { oidc_device_default_interval }
	// The device code EXPIRES, and the expiry is checked here rather than
	// discovered at the provider: a poll past `expires-at` cannot succeed,
	// and spending a round trip to be told so is a round trip a CLI makes
	// every five seconds forever.
	expires_at_str := crypto_read_field_str(auth, 'expires-at') or { '' }
	expires_at := expires_at_str.i64()
	if expires_at > 0 && now_secs > expires_at {
		return mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: this device authorization expired at ${expires_at} and it is now ${now_secs} — the person did not authorize it in time, and a new device-begin is the only way on (RFC 8628 §3.5 expired_token)')
	}
	if oidc_client_auth_mints_assertion(ca.method) {
		if d := cap_guard('random', 'oidc: the client assertion jti (private_key_jwt or client_secret_jwt)') {
			return d
		}
	}
	parsed, soft := oidc_token_post_soft(config, ca, [
		['grant_type', oidc_device_grant_type],
		['device_code', device_code],
	], now_secs, oidc_transport_map(config, call_opts), ['authorization_pending', 'slow_down'])
	if soft != '' {
		// RFC 8628 §3.5: `slow_down` WIDENS the interval by 5 seconds, and
		// the widened value is carried back so the next poll uses it. A
		// caller that kept polling at the old interval would be told to
		// slow down again, forever.
		mut next := cur_interval
		if soft == 'slow_down' {
			next = cur_interval + 5
		}
		return cx.mk_element(cx.Element{
			name:  'device-pending'
			attrs: [
				cx.new_attribute('interval', cx.sv_of(next), cx.AttributeMeta{}),
				crypto_str_attr('reason', soft),
			]
		})
	}
	if is_err_value(parsed) {
		return parsed
	}
	id_token := oidc_payload_str(parsed, 'id_token') or {
		return mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the device token response carries no id_token — this verb mints a session for a PERSON, and without an ID token there is no verified principal to mint it for')
	}
	access_token := oidc_payload_str(parsed, 'access_token') or { '' }
	// No nonce, and no PKCE: RFC 8628 has neither. The binding that makes
	// the browser flow safe is the device code itself, which never left
	// this process — so the validation shape here is `refresh`'s, not
	// `complete`'s, and saying so is better than pretending a nonce exists.
	claims, refreshed := oidc_validate_claims_refetching(config, id_token, args[3], OidcValidate{
		access_token: access_token
		bind_nonce:   false
		max_age:      ''
		acr_values:   oidc_acr_values(config, call_opts)
		verify_opts:  verify_opts
		previous:     cx.mk_element(cx.Element{})
		has_previous: false
	}, call_opts)
	if is_err_value(claims) {
		return claims
	}
	return oidc_with_refreshed(oidc_build_tokens(parsed, claims, now_secs), refreshed)
}

// ── §5 the ONE-TIME JWKS re-fetch (RULED: 1405-a §3) ────────────────────────
//
// An identity provider rotates its signing keys on its own schedule and
// tells nobody. The first token signed by the new key names a `kid` the
// provider value does not carry, key selection answers `CXER3714`, and
// every login fails until something re-reads the JWKS. Before this the
// module held no cache and nothing re-fetched, so "until something
// re-reads it" meant "until an operator restarts the deployment".
//
// So: ONE re-fetch, bounded, on exactly that code. The impure verbs that
// already hold `net` — `complete`, `refresh`, `device-poll` — re-GET the
// provider's `jwks-uri` once and retry selection. A second miss is the
// `CXER3714` refusal unchanged, because a `kid` that is still unknown
// after a fresh read is not a rotation: it is a token this provider did
// not sign, and re-fetching in a loop on one would be a request amplifier
// pointed at the identity provider.
//
// The module holds NO cache (O-3 stands). The refreshed key set is handed
// back on the result so the caller — which is the thing that persists the
// provider value — can store it; a module that kept it would be state.
//
// `validate-id-token` is deliberately NOT in the list: it is PURE (§4), it
// reads no clock and dials nothing, and a pure verb that fetched a key set
// over the network would be neither. A caller holding only the pure verb
// re-runs `discover` and validates again, which is the same two reads in
// the caller's own hands.
fn oidc_is_unknown_kid(e cx.Node) bool {
	if !is_err_value(e) {
		return false
	}
	return e.element().attr('code') == crypto_err_jwt_key_nf
}

// oidc_jwks_refetch GETs the provider's published `jwks-uri` once and
// parses it. Every failure answers `none`: this is a RECOVERY path, and a
// re-fetch that did not work leaves the ORIGINAL refusal standing rather
// than replacing the honest "unknown kid" with a transport message that
// says nothing about why the login failed.
fn oidc_jwks_refetch(provider cx.Element, transport cx.Node) ?cx.Node {
	uri := oidc_endpoint(provider, 'jwks-uri')?
	resp := oidc_http_get(uri, oidc_err_discovery, transport)
	if is_err_value(resp) {
		return none
	}
	if oidc_resp_status(resp) / 100 != 2 {
		return none
	}
	jwks := crypto_jwks_parse(oidc_resp_text(resp))
	if is_err_value(jwks) {
		return none
	}
	return jwks
}

// oidc_provider_with_jwks replaces the provider's key set, leaving every
// endpoint it carries exactly where it was.
fn oidc_provider_with_jwks(provider cx.Element, jwks cx.Node) cx.Node {
	mut items := []cx.Node{}
	for it in provider.items {
		if it.is_element() && it.element_head().name == 'jwks' {
			continue
		}
		items << it
	}
	items << jwks
	return cx.mk_element(cx.Element{
		name:  'oidc-provider'
		attrs: provider.attrs
		items: items
	})
}

fn oidc_config_with_provider(config cx.Element, provider cx.Node) cx.Element {
	mut items := []cx.Node{}
	for it in config.items {
		if it.is_element() && it.element_head().name == 'oidc-provider' {
			continue
		}
		items << it
	}
	items << provider
	return cx.Element{
		name:  'oidc-config'
		attrs: config.attrs
		items: items
	}
}

// oidc_validate_claims_refetching is `oidc_validate_claims` plus the one
// bounded retry. Only the impure verbs call it. It answers the verified
// claim-set and, when a re-fetch was made and worked, the REFRESHED
// `[oidc-provider …]` — otherwise an empty node.
fn oidc_validate_claims_refetching(config cx.Element, id_token string, now_node cx.Node, v OidcValidate, call_opts cx.Node) (cx.Node, cx.Node) {
	none_node := cx.mk_element(cx.Element{})
	first := oidc_validate_claims(config, id_token, now_node, v)
	if !oidc_is_unknown_kid(first) {
		return first, none_node
	}
	provider := oidc_provider_of(config) or { return first, none_node }
	jwks := oidc_jwks_refetch(provider, oidc_transport_map(config, call_opts)) or {
		return first, none_node
	}
	refreshed := oidc_provider_with_jwks(provider, jwks)
	second := oidc_validate_claims(oidc_config_with_provider(config, refreshed), id_token,
		now_node, v)
	if is_err_value(second) {
		// A `kid` still unknown after a fresh read is the refusal,
		// unchanged — one re-fetch, not a loop.
		return second, none_node
	}
	return second, refreshed
}

// oidc_with_refreshed carries the refreshed key set out ON the `[tokens …]`
// as an `[oidc-provider …]` child, because the caller is the thing that
// persists the provider value and this module holds no cache (O-3). A call
// that made no re-fetch adds nothing, so the ordinary result is
// byte-identical to what it has always been.
fn oidc_with_refreshed(tokens cx.Node, refreshed cx.Node) cx.Node {
	if !refreshed.is_element() || refreshed.element_head().name != 'oidc-provider' {
		return tokens
	}
	if !tokens.is_element() {
		return tokens
	}
	el := tokens.element()
	mut items := el.items.clone()
	items << refreshed
	return cx.mk_element(cx.Element{
		name:  el.name
		attrs: el.attrs
		items: items
	})
}

// ── §3.3 logout ─────────────────────────────────────────────────────────────

fn oidc_logout_url(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: logout-url expects an [oidc-config …]')
	}
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	endpoint := oidc_endpoint(provider, 'end-session-endpoint') or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider has no end-session-endpoint')
	}
	mut pairs := [][]string{}
	hint := crypto_opt_str(args, 1, 'id-token-hint', '')
	if hint != '' {
		pairs << ['id_token_hint', hint]
	}
	post := crypto_opt_str(args, 1, 'post-logout-redirect-uri', '')
	if post != '' {
		pairs << ['post_logout_redirect_uri', post]
	}
	state := crypto_opt_str(args, 1, 'state', '')
	if state != '' {
		pairs << ['state', state]
	}
	pairs << ['client_id', crypto_read_field_str(config, 'client-id') or { '' }]
	sep := if endpoint.contains('?') { '&' } else { '?' }
	return crypto_string_node(endpoint + sep + oidc_form_encode(pairs))
}

// oidc_verify_logout_token implements OIDC Back-Channel Logout §2.6. The
// nonce refusal is the one worth reading twice: a logout_token carrying a
// nonce means someone is replaying an ID TOKEN as one.
fn oidc_verify_logout_token(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: verify-logout-token expects an [oidc-config …]')
	}
	token := crypto_arg_str(args[1]) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: verify-logout-token expects the token as a string')
	}
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	mut jwks := cx.mk_element(cx.Element{})
	mut have_jwks := false
	for it in provider.items {
		if it.is_element() && it.element_head().name == 'jwks' {
			jwks = it
			have_jwks = true
		}
	}
	if !have_jwks {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: provider carries no [jwks …]')
	}
	claims := crypto_jwt_verify([crypto_string_node(token), jwks, args[2], oidc_empty_map()])
	if is_err_value(claims) {
		return claims
	}
	payload := oidc_claims_payload(claims) or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: the verified claim-set carries no payload')
	}
	// EXPLICIT TYPING (RFC 8725 §3.11, OIDC Back-Channel Logout §2.4;
	// RULED: 1407-a §4). `typ` is a header parameter, not a claim. It is
	// optional — a provider that types nothing is accepted — but a
	// provider that DOES type its tokens has said what this one is, and
	// a value other than `logout+jwt` means this is some other token
	// being presented at the logout endpoint.
	tok_typ := oidc_token_typ(token)
	if tok_typ != '' && tok_typ != 'logout+jwt' {
		return mk_err(oidc_err_logout,
			'E_OIDC_LOGOUT_TOKEN_INVALID: the token is typed "${tok_typ}", and a logout token is typed "logout+jwt" or not at all (RFC 8725 §3.11)')
	}
	issuer := oidc_endpoint(provider, 'issuer') or { '' }
	tok_iss := oidc_payload_str(payload, 'iss') or { '' }
	if tok_iss.trim_right('/') != issuer.trim_right('/') {
		return mk_err(oidc_err_issuer, 'E_OIDC_ISSUER_MISMATCH: the logout token names ${tok_iss}, the provider is ${issuer}')
	}
	// `aud` MUST contain this client id — the same check §5 makes on an
	// ID token, and it was missing here (#1407). Without it a logout
	// token minted for a DIFFERENT relying party at the same issuer
	// would log this one's user out.
	client_id := crypto_read_field_str(config, 'client-id') or { '' }
	auds := oidc_str_list(crypto_jmap_get(payload, 'aud') or { cx.mk_element(cx.Element{}) })
	if client_id !in auds {
		return mk_err(oidc_err_logout,
			'E_OIDC_LOGOUT_TOKEN_INVALID: aud "${auds.join(' ')}" does not contain the client id "${client_id}" — this logout token was not issued to this relying party')
	}
	if _ := crypto_jmap_get(payload, 'nonce') {
		return mk_err(oidc_err_logout,
			'E_OIDC_LOGOUT_TOKEN_INVALID: a logout token must NOT carry a nonce — this is an ID token being replayed as one')
	}
	sub := oidc_payload_str(payload, 'sub') or { '' }
	sid := oidc_payload_str(payload, 'sid') or { '' }
	if sub == '' && sid == '' {
		return mk_err(oidc_err_logout, 'E_OIDC_LOGOUT_TOKEN_INVALID: a logout token must carry sub, sid, or both')
	}
	events := crypto_jmap_get(payload, 'events') or {
		return mk_err(oidc_err_logout, 'E_OIDC_LOGOUT_TOKEN_INVALID: a logout token must carry an events claim')
	}
	if _ := crypto_jmap_get(events, 'http://schemas.openid.net/event/backchannel-logout') {
		return claims
	}
	return mk_err(oidc_err_logout,
		'E_OIDC_LOGOUT_TOKEN_INVALID: the events claim does not carry the back-channel logout event')
}

// oidc_claims hands back the verified [claims …] a [tokens …] carries.
//
// It exists because a path step does NOT give it back: `$tokens/claims`
// steps INTO the element and yields its content, so a caller would have
// to write `[$first $tokens/*]` — which is not an expression a spec
// should ask anyone to write for the most common operation in the module.
// The value returned is crypto:jwt-verify's own [claims], unchanged, so
// session and authz consume it with the machinery they already have.
pub fn oidc_claims(n cx.Node) cx.Node {
	el := oidc_elem(n, 'tokens') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: claims expects the [tokens …] value complete returned')
	}
	for it in el.items {
		if it.is_element() && it.element_head().name == 'claims' {
			return it
		}
	}
	// RULED: 1399-a §1 — `[no-claims]` now means one thing only: the
	// provider returned no ID token. The refusal SAYS that, because the
	// caller's next question is always "why not".
	for it in el.items {
		if it.is_element() && it.element_head().name == 'no-claims' {
			if reason := crypto_read_field_str(*it.element(), 'reason') {
				if reason != '' {
					return mk_err(oidc_err_arg,
						'E_OIDC_ARG_INVALID: this [tokens …] carries no verified claim-set — ${reason}')
				}
			}
		}
	}
	return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: this [tokens …] carries no verified claim-set')
}

// ── §3.2 userinfo (OIDC Core §5.3; RULED: 1409-b) ───────────────────────
//
// Okta's thin ID token is the named consumer: a tenant configured that way
// puts most claims behind the UserInfo endpoint, and `discover` has
// recorded `userinfo_endpoint` since #1090 while NO verb ever consumed it.
//
// The `sub` check is the whole security content of the verb. OIDC Core
// §5.3.2: "the sub Claim in the UserInfo Response MUST be verified to
// exactly match the sub Claim in the ID Token; if they do not match, the
// UserInfo Response values MUST NOT be used". Without it a UserInfo
// response from a confused or hostile endpoint would hand the caller
// another principal's profile under this session's authority.
fn oidc_userinfo(args []cx.Node) cx.Node {
	config := oidc_elem(args[0], 'oidc-config') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: userinfo expects an [oidc-config …]')
	}
	tokens := oidc_elem(args[1], 'tokens') or {
		return mk_err(oidc_err_arg, 'E_OIDC_ARG_INVALID: userinfo expects the [tokens …] value complete returned')
	}
	provider := oidc_provider_of(config) or {
		return mk_err(oidc_err_config, 'E_OIDC_CONFIG_INVALID: config carries no [oidc-provider …]')
	}
	endpoint := oidc_endpoint(provider, 'userinfo-endpoint') or {
		return mk_err(oidc_err_config,
			'E_OIDC_CONFIG_INVALID: provider has no userinfo-endpoint — discovery records it when the issuer publishes one')
	}
	access := crypto_read_field_str(tokens, 'access') or { '' }
	if access == '' {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: this [tokens …] carries no access token, and UserInfo is a bearer-authenticated GET')
	}
	// The ID token's `sub` is read BEFORE the dial: a [tokens …] with no
	// verified claim-set has nothing to compare the response against, and
	// a verb that dialled first would have spent the network to find out.
	id_sub := oidc_tokens_sub(tokens) or {
		return mk_err(oidc_err_arg,
			'E_OIDC_ARG_INVALID: this [tokens …] carries no verified claim-set, so the UserInfo sub cannot be checked against the ID token (OIDC Core §5.3.2)')
	}
	now_secs := crypto_jwt_now_secs(args[2])
	transport := oidc_transport_map(config, if args.len > 3 {
		args[3]
	} else {
		cx.mk_empty_map()
	})
	resp := oidc_http_call('GET', endpoint, [['Authorization', 'Bearer ' + access]], '',
		transport, true, oidc_err_exchange)
	if is_err_value(resp) {
		return oidc_transport_refusal(oidc_err_exchange, 'the userinfo GET to ${endpoint} did not complete',
			resp)
	}
	if oidc_resp_status(resp) / 100 != 2 {
		e := mk_err(oidc_err_exchange,
			'E_OIDC_TOKEN_EXCHANGE_FAILED: the userinfo endpoint answered ${oidc_resp_status(resp)}')
		secs := oidc_retry_after_of(resp, now_secs) or { return e }
		return err_with_retry_after(e, secs)
	}
	doc := json_do_parse(oidc_resp_text(resp), map[string]cx.Node{})
	if is_err_value(doc) {
		return mk_err(oidc_err_exchange, 'E_OIDC_TOKEN_EXCHANGE_FAILED: the userinfo response is not JSON')
	}
	got_sub := oidc_payload_str(doc, 'sub') or { '' }
	if got_sub != id_sub {
		return mk_err(oidc_err_claim,
			'E_OIDC_CLAIM_INVALID: the userinfo response is about sub "${got_sub}", the ID token is about "${id_sub}" — OIDC Core §5.3.2 says these values MUST NOT be used')
	}
	// The SAME [claims …] shape crypto:jwt-verify returns, so session,
	// authz and crypto:claim consume it with the machinery they have.
	// §2.2: this module introduces no second claim shape.
	return crypto_build_claims(doc)
}

// oidc_tokens_sub reads the verified ID token's subject off a [tokens …].
fn oidc_tokens_sub(tokens cx.Element) ?string {
	for it in tokens.items {
		if it.is_element() && it.element_head().name == 'claims' {
			payload := oidc_claims_payload(it)?
			s := oidc_payload_str(payload, 'sub')?
			if s != '' {
				return s
			}
		}
	}
	return none
}
