module code

import cx
import compress.deflate
import encoding.base64

// stdlib_saml_binding.v — the SAML 2.0 BINDING layer (RULED: 1402-b,
// ledger/rulings_2026_09_11_saml_binding_1402b_scim_1406b.md; #1402 item
// S14). Seven verbs, all pure, all offline:
//
//   acs-decode       — the application/x-www-form-urlencoded body an
//                      Assertion Consumer Service receives, read into the
//                      Response octets and the RelayState.
//   redirect-encode  — a REQUEST or a LOGOUT message into the
//                      HTTP-Redirect query string (deflate-raw → base64 →
//                      percent-encoded), and
//   redirect-decode  — back again.
//   authn-request    — an UNSIGNED AuthnRequest in schema order.
//   logout-request   — a LogoutRequest, and
//   logout-response  — the answer to one, both in schema order.
//   logout-parse     — an incoming LogoutRequest / LogoutResponse, whose
//                      signature MUST verify against the IdP keys the
//                      deployment holds.
//
// WHY THE BINDINGS ARE IN AT ALL. S-6 kept them out as "transport", and for
// the POST binding that reading held only while nobody had written the
// decode: what an ACS actually receives is a form body whose SAMLResponse is
// base64 and whose RelayState is capped at 80 bytes, and every one of those
// three facts is a refusal a feature would otherwise re-derive. Lifting the
// exclusion is RULED 1402-b item 1; saml.md §1.1 records it.
//
// RELAYSTATE IS A KEY, NEVER A URL (item 1). The 80-byte cap the binding
// specification sets is not incidental — it is why the return-to cannot ride
// in RelayState at all. The deployment parks it in session's pending table
// under the AuthnRequest id and RelayState carries that id, so a RelayState
// that is not a parked key is refused by the route and there is no open
// redirect to build. This module therefore returns RelayState as an OPAQUE
// STRING and never as anything a caller could mistake for a location.
//
// THE REDIRECT BINDING CARRIES REQUESTS AND LOGOUT MESSAGES, NEVER A
// RESPONSE (item 3, refusal (c)). A Response is assertion-bearing, and the
// Redirect binding signs the QUERY STRING rather than the document — a
// placement the §4.2 verify core cannot honour, that no IdP in scope emits,
// and that would widen the reader for nothing. POST is its only binding, on
// both the encode and the decode side.
//
// NOTHING HERE SIGNS, AND THAT STAYS TRUE (item 4, amended by RULED:
// 1394-b). The emitters below produce no signature themselves: when the
// caller supplies `opts.sign`, the finished document and the SP's signing
// key go to `crypto:xml-sign` (crypto.md §3.11), which is where XML-DSig
// production lives, on the footing of `rsa-sign` and `jwt-sign`. saml.md
// S-6 is intact — this module is a verify core that CALLS a signer, and
// one canonicalizer serves both halves, so the signer and the verifier
// cannot disagree about what was signed. Without `opts.sign` the documents
// come out exactly as they did before, unsigned, which ADFS, Entra, Okta
// and Ping all accept by default.

// CXER codes per spec/03-approved/stdlib/saml.md §7 (band 5400–5499 = saml).
const saml_err_binding = 'cx-err:CXER5415'
const saml_err_logout = 'cx-err:CXER5416'
const saml_err_sign = 'cx-err:CXER5417'

const saml_relay_state_max = 80

const saml_binding_post = saml_binding_base + 'HTTP-POST'

// ── small helpers ───────────────────────────────────────────────────────────

// saml_bind_query reads a form body / query string with url:query-parse —
// the very function cx-stdlib/url exposes, never a second parser — and
// answers the ONE value of a key. A key that appears twice is refused: HTTP
// parameter pollution is a real shape at an unauthenticated endpoint, and
// there is no rule that picks one of two SAMLResponses (§4.2, one layer out).
struct SamlBindParam {
	found bool
	value string
	count int // how many times the key appeared; >1 is parameter pollution
}

fn saml_bind_query(body string, key string) SamlBindParam {
	m := url_query_parse(body)
	for e in m.map_entries() {
		if e.is_decl() || e.key_str() != key {
			continue
		}
		v := e.value
		if v.is_element() && v.element_head().name == '__cx_seq__' {
			return SamlBindParam{
				found: true
				count: v.element().items.len
			}
		}
		return SamlBindParam{
			found: true
			value: saml_arg_str(v) or { '' }
			count: 1
		}
	}
	return SamlBindParam{}
}

// saml_bind_dup is the refusal a polluted parameter earns, or none.
fn saml_bind_dup(p SamlBindParam, key string) ?cx.Node {
	if p.count > 1 {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: ${p.count} `${key}` parameters in one body — HTTP parameter pollution, and there is no rule that picks one of them (saml.md §3.2)')
	}
	return none
}

// saml_bind_b64 decodes a binding payload's base64. Only CR and LF are
// tolerated (an IdP that line-wraps the field), never SPACE or TAB: a space
// in this position is almost always a `+` that reached the form decoder
// unescaped, and silently folding it away turns a corrupted payload into a
// document whose signature then fails with 5402 — sending the operator to
// look at an IdP signing configuration that is correct.
fn saml_bind_b64_len(s string) int {
	mut n := 0
	for b in s.bytes() {
		if b != `\r` && b != `\n` {
			n++
		}
	}
	return n
}

fn saml_bind_b64(s string) ?[]u8 {
	mut clean := []u8{cap: s.len}
	for b in s.bytes() {
		if b == `\r` || b == `\n` {
			continue
		}
		is_alpha := (b >= `A` && b <= `Z`) || (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`)
			|| b == `+` || b == `/`
		if !is_alpha && b != `=` {
			return none
		}
		clean << b
	}
	if clean.len == 0 {
		return none
	}
	mut txt := clean.bytestr()
	// Unpadded input is accepted (RFC 4648 §3.2 makes padding optional when
	// the length is known), padded input unchanged.
	for txt.len % 4 != 0 {
		txt += '='
	}
	out := base64.decode(txt)
	if out.len == 0 {
		return none
	}
	return out
}

// saml_bind_decoded_len is the decoded octet count computed FROM THE
// ENCODED LENGTH, so the deployment's byte bound is checked before the
// allocation it governs rather than after (the 1410-c rule: a bound
// enforced after the fact is not a bound).
fn saml_bind_decoded_len(s string) int {
	n := saml_bind_b64_len(s)
	mut pad := 0
	mut i := s.len - 1
	for i >= 0 && pad < 2 {
		b := s[i]
		if b == `\r` || b == `\n` {
			i--
			continue
		}
		if b != `=` {
			break
		}
		pad++
		i--
	}
	return (n / 4) * 3 - pad
}

// saml_bind_relay_state checks the 80-byte cap and answers the value.
fn saml_bind_relay_state(v string) ?cx.Node {
	if v.len > saml_relay_state_max {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: RelayState is ${v.len} bytes and the SAML 2.0 bindings specification caps it at ${saml_relay_state_max} — which is the reason it can only be a KEY into this deployment\'s pending-request table and never the return-to URL itself (saml.md §3.2)')
	}
	return none
}

// saml_bind_ncname reports whether an id is an XML NCName, which is what
// xs:ID makes a SAML ID. The practical half of the rule is the first
// character: an id drawn from a bare UUID or a counter starts with a digit
// and every schema-validating IdP rejects the document, with a message that
// does not say why.
fn saml_bind_ncname(s string) bool {
	if s.len == 0 {
		return false
	}
	first := s[0]
	if !((first >= `A` && first <= `Z`) || (first >= `a` && first <= `z`) || first == `_`
		|| first >= 0x80) {
		return false
	}
	for b in s.bytes() {
		ok := (b >= `A` && b <= `Z`) || (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`)
			|| b == `_` || b == `-` || b == `.` || b >= 0x80
		if !ok {
			return false
		}
	}
	return true
}

// ── which messages ride the Redirect binding (item 3) ───────────────────────

// saml_bind_kind answers the protocol message's local name, or the refusal.
// A Response gets its own sentence because that is the one an integrator
// will try, and "not a Redirect message" would not tell them why.
fn saml_bind_kind(xml string, lim SamlLimits) !string {
	doc := saml_read(xml, lim)!
	el := doc.root.element()
	if !saml_el_is(el, saml_ns_p, saml_el_local(el)) {
		return error('E_SAML_BINDING: the document element <${el.name}> is not in the SAML 2.0 protocol namespace, so it is not a binding message')
	}
	local := saml_el_local(el)
	if local == 'Response' {
		return error('E_SAML_BINDING: a samlp:Response is assertion-bearing and the HTTP-Redirect binding signs the QUERY STRING rather than the document — a placement this module\'s verify core cannot honour. POST is the only binding for a Response (RULED: 1402-b item 3; saml.md §3.2, §4.4)')
	}
	if local !in ['AuthnRequest', 'LogoutRequest', 'LogoutResponse'] {
		return error('E_SAML_BINDING: the HTTP-Redirect binding here carries an AuthnRequest, a LogoutRequest or a LogoutResponse; <${el.name}> is none of them')
	}
	return local
}

fn saml_bind_param(kind string) string {
	return if kind == 'LogoutResponse' { 'SAMLResponse' } else { 'SAMLRequest' }
}

// saml_bind_refusal maps a reader / binding error onto its code: a bound is
// 5414 (RULED: 1410-c), a well-formedness failure is 5400, and everything
// this file raises itself opens with E_SAML_BINDING and is 5415.
fn saml_bind_refusal(e IError) cx.Node {
	msg := e.msg()
	if msg.starts_with('E_SAML_BINDING: ') {
		return mk_err(saml_err_binding, msg)
	}
	return saml_read_refusal(e)
}

// ── §3.2 acs-decode ─────────────────────────────────────────────────────────

pub fn saml_acs_decode_verb(args []cx.Node) cx.Node {
	body := saml_arg_str(args[0]) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: acs-decode takes the form body as a string')
	}
	opts := saml_opts(args, 1)
	lim, lim_err := saml_limits(opts)
	if e := lim_err {
		return e
	}
	enc := saml_bind_query(body, 'SAMLResponse')
	if e := saml_bind_dup(enc, 'SAMLResponse') {
		return e
	}
	if !enc.found {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: the form body carries no SAMLResponse — an ACS POST that is not one is refused here rather than answered with a document nobody can verify (saml.md §3.2)')
	}
	payload := enc.value
	if payload == '' {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: SAMLResponse is empty')
	}
	// The reader's byte bound applies BEFORE the base64 is decoded.
	est := saml_bind_decoded_len(payload)
	if est > lim.max_bytes {
		return mk_err(saml_err_limit, '${saml_limit_marker}the SAMLResponse decodes to about ${est} bytes and opts.max-bytes is ${lim.max_bytes} — refused before decoding (saml.md §2.1, §3.2)')
	}
	raw := saml_bind_b64(payload) or {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: SAMLResponse is not base64 — only CR and LF are tolerated inside it, because a SPACE in this position is a `+` that reached the form decoder unescaped and folding it away would produce a document whose signature fails for the wrong reason (saml.md §3.2)')
	}
	mut keys := ['response']
	mut vals := [cx.mk_string(raw.bytestr())]
	rs := saml_bind_query(body, 'RelayState')
	if e := saml_bind_dup(rs, 'RelayState') {
		return e
	}
	if rs.found {
		if e := saml_bind_relay_state(rs.value) {
			return e
		}
		keys << 'relay-state'
		vals << cx.mk_string(rs.value)
	}
	return oidc_map(keys, vals)
}

// ── §3.2 redirect-encode / redirect-decode ──────────────────────────────────

pub fn saml_redirect_encode_verb(args []cx.Node) cx.Node {
	xml := saml_arg_str(args[0]) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: redirect-encode takes the message XML as a string')
	}
	opts := saml_opts(args, 1)
	lim, lim_err := saml_limits(opts)
	if e := lim_err {
		return e
	}
	kind := saml_bind_kind(xml, lim) or { return saml_bind_refusal(err) }
	packed := deflate.compress_raw(xml.bytes()) or {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: the message did not compress')
	}
	mut q := saml_bind_param(kind) + '=' + url_query_component(bytes_encode_base64(packed))
	if v := saml_opt_str(opts, 'relay-state') {
		if e := saml_bind_relay_state(v) {
			return e
		}
		q += '&RelayState=' + url_query_component(v)
	}
	return cx.mk_string(q)
}

pub fn saml_redirect_decode_verb(args []cx.Node) cx.Node {
	query := saml_arg_str(args[0]) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: redirect-decode takes the query string as a string')
	}
	opts := saml_opts(args, 1)
	lim, lim_err := saml_limits(opts)
	if e := lim_err {
		return e
	}
	req := saml_bind_query(query, 'SAMLRequest')
	if e := saml_bind_dup(req, 'SAMLRequest') {
		return e
	}
	resp := saml_bind_query(query, 'SAMLResponse')
	if e := saml_bind_dup(resp, 'SAMLResponse') {
		return e
	}
	if req.found && resp.found {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: the query string carries both a SAMLRequest and a SAMLResponse — one message per redirect')
	}
	mut param := ''
	mut payload := ''
	if req.found {
		param = 'SAMLRequest'
		payload = req.value
	} else if resp.found {
		param = 'SAMLResponse'
		payload = resp.value
	}
	if param == '' {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: the query string carries neither a SAMLRequest nor a SAMLResponse, so it is not an HTTP-Redirect binding message (saml.md §3.2)')
	}
	packed := saml_bind_b64(payload) or {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: ${param} is not base64')
	}
	res := deflate.decompress_raw_with_consumed(packed) or {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: ${param} is not a raw DEFLATE stream (RFC 1951, no zlib header and no gzip frame — that is what the Redirect binding is defined over)')
	}
	if res.consumed != packed.len {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: ${packed.len - res.consumed} trailing byte(s) after the DEFLATE stream in ${param}')
	}
	if res.decoded.len > lim.max_bytes {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: ${param} inflates to ${res.decoded.len} bytes, past the ${lim.max_bytes}-byte opts.max-bytes this deployment set — a compression ratio is not a size the sender gets to choose, and this door is unauthenticated by construction (saml.md §2.1, §3.2)')
	}
	xml := res.decoded.bytestr()
	kind := saml_bind_kind(xml, lim) or { return saml_bind_refusal(err) }
	if saml_bind_param(kind) != param {
		return mk_err(saml_err_binding, 'E_SAML_BINDING: a ${kind} rides the ${saml_bind_param(kind)} parameter, and this one arrived as ${param}')
	}
	mut keys := ['param', 'message']
	mut vals := [cx.mk_string(param), cx.mk_string(xml)]
	rs := saml_bind_query(query, 'RelayState')
	if e := saml_bind_dup(rs, 'RelayState') {
		return e
	}
	if rs.found {
		if e := saml_bind_relay_state(rs.value) {
			return e
		}
		keys << 'relay-state'
		vals << cx.mk_string(rs.value)
	}
	return oidc_map(keys, vals)
}

// ── the emitters (§3.3) ─────────────────────────────────────────────────────

// SamlEmit — the three emitters' shared inputs, read once and validated
// once so each verb's body is the document it writes and nothing else.
struct SamlEmit {
	issuer  string
	id      string
	instant string
	dest    string
}

fn saml_emit_common(args []cx.Node, verb string) !(SamlEmit, map[string]cx.Node, &cx.Element) {
	v := args[0]
	if !v.is_element() || v.element_head().name != 'sp' {
		return error('E_SAML_ARG_INVALID: ${verb} takes the same [sp …] element sp-metadata takes')
	}
	el := v.element()
	issuer := saml_attr(el, 'entity-id') or {
		return error('E_SAML_ARG_INVALID: ${verb} needs [sp entity-id="…"] — it becomes the message\'s saml:Issuer')
	}
	opts := saml_opts(args, 1)
	id := saml_opt_str(opts, 'id') or {
		return error('E_SAML_ARG_INVALID: ${verb} needs opts.id — the verb is PURE and draws no randomness, and the id is what this deployment correlates its own pending-request table on (saml.md §3.3)')
	}
	if !saml_bind_ncname(id) {
		return error('E_SAML_ARG_INVALID: opts.id "${id}" is not an XML NCName — a SAML ID is an xs:ID and cannot start with a digit, so a bare UUID or a counter produces a document every schema-validating IdP rejects (saml.md §3.3)')
	}
	instant_node := opts['issue-instant'] or {
		return error('E_SAML_ARG_INVALID: ${verb} needs opts.issue-instant (a datetime) — the verb is PURE and reads no clock (saml.md §3.3)')
	}
	dt := decode_datetime(instant_node) or {
		return error('E_SAML_ARG_INVALID: ${verb} opts.issue-instant must be a datetime')
	}
	return SamlEmit{
		issuer:  issuer
		id:      id
		instant: dt.datetime_string()
		dest:    saml_opt_str(opts, 'destination') or { '' }
	}, opts, el
}

fn saml_emit_attr(mut b []u8, name string, v string) {
	b << ` `
	b << name.bytes()
	b << '="'.bytes()
	saml_md_attr_text(mut b, v)
	b << `"`
}

fn saml_emit_issuer(mut b []u8, issuer string) {
	b << '<saml:Issuer>'.bytes()
	saml_md_body_text(mut b, issuer)
	b << '</saml:Issuer>'.bytes()
}

const saml_emit_root_ns = ' xmlns:samlp="' + saml_ns_p + '" xmlns:saml="' + saml_ns_a + '"'

// ── signing the emitted document (RULED: 1394-b, sso.md §9.4 step 2) ────────
//
// THE SIGNER IS CRYPTO'S AND STAYS CRYPTO'S. Not one byte of XML-DSig is
// written here: the emitter finishes its document, and `crypto:xml-sign`
// (crypto.md §3.11) splices the `ds:Signature` in. S-6 holds — this module
// is a verify core that CALLS a signer — and because that signer reads the
// octets with THIS module's reader and canonicalizes with THIS module's
// exclusive canonicalizer, the signing half and the verifying half cannot
// disagree about what was signed. One canonicalizer, one opinion.
//
// The option is `opts.sign`, the SP's signing PRIVATE key — `active` during
// a rotation window, since the far side accepts either published
// certificate (sso.md §3.4). Everything else `xml-sign` takes rides through
// under its own names, so there is one vocabulary for a signature in this
// tree and not two: `key-info`, `certificate`, `key-name`, `digest`,
// `inclusive-ns`. `id` is not among them — the element signed is always the
// message this verb just emitted, and a caller that could point the
// Reference somewhere else would be signing a document it did not build.
//
// A KEY THIS MODULE CANNOT NAME IS THIS MODULE'S REFUSAL; A KEY CRYPTO
// CANNOT USE IS CRYPTO'S. `opts.sign` that is not an [rsa-private-key …] or
// an [ec-private-key …] is CXER5408, the caller's own error, named here
// because the caller's mistake is about SAML's own option. A malformed one
// of either reaches crypto and comes back as its CXER3700, unchanged: this
// module does not restate crypto's answers (the oidc.md:222 rule).
fn saml_emit_signed(doc string, id string, opts map[string]cx.Node, sp &cx.Element) cx.Node {
	key := opts['sign'] or { return cx.mk_string(doc) }
	if !key.is_element() {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.sign is the SP signing key — an [rsa-private-key …] or an [ec-private-key …], the `active` one during a rotation window (sso.md §3.4)')
	}
	kind := key.element_head().name
	if kind != 'rsa-private-key' && kind != 'ec-private-key' {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.sign is `[${kind}]`, and XML-DSig signs with an [rsa-private-key …] or an [ec-private-key …] (saml.md §6) — a PUBLIC key cannot sign, and neither can a JWK')
	}
	mut entries := [cx.mk_entry('id', cx.mk_string(id))]
	for k in ['key-info', 'certificate', 'key-name', 'digest', 'inclusive-ns'] {
		if n := opts[k] {
			entries << cx.mk_entry(k, n)
		}
	}
	// `key-info: :x509` with no explicit certificate publishes the [sp]'s
	// FIRST [signing-certificate] — the ACTIVE one of the rotation window,
	// which is the one the document was signed with (sso.md §3.4). Naming
	// it a second time in opts would be the drift §3.1 exists to prevent.
	if xmlsign_atom_or(opts, 'key-info', 'none') == 'x509' && 'certificate' !in opts {
		certs := saml_md_named_children(sp, 'signing-certificate')
		if certs.len == 0 {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: key-info :x509 publishes a certificate, and this [sp] carries no [signing-certificate] to publish — configure it there, where sp-metadata already reads it, rather than passing it twice')
		}
		entries << cx.mk_entry('certificate', cx.mk_string(saml_md_text(certs[0].element())))
	}
	return crypto_xml_sign([cx.mk_string(doc), key, cx.mk_map(entries)])
}

// saml_emit_sign_required — the refusal for a document this module knows
// must be signed and was handed no key. CXER5417, saml.md §7.
fn saml_emit_sign_required(what string, why string) cx.Node {
	return mk_err(saml_err_sign, 'E_SAML_SIGN_REQUIRED: ${what} must be signed and opts.sign names no key — ${why} (saml.md §3.3, RULED: 1394-b)')
}

// saml_authn_request_verb — item 4. Schema order, deterministic given
// opts.id and opts.issue-instant, which is what makes §8 able to pin it byte
// for byte; signed through crypto's signer when opts.sign names a key, and
// REFUSED unsigned when the [sp] itself advertises AuthnRequestsSigned="true"
// (RULED: 1394-b). An SP whose published metadata promises signed requests
// and then sends an unsigned one is a deployment Ping and every federation
// IdP rejects with a message the operator cannot act on.
pub fn saml_authn_request_verb(args []cx.Node) cx.Node {
	em, opts, sp := saml_emit_common(args, 'authn-request') or {
		return mk_err(saml_err_arg, err.msg())
	}
	if 'sign' !in opts {
		signed := saml_md_bool(sp, 'authn-requests-signed', false) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: ${err.msg()}')
		}
		if signed {
			return saml_emit_sign_required('an AuthnRequest from an [sp authn-requests-signed=true]',
				'that is what this SP\'s own metadata publishes, and sp-metadata says so on the wire')
		}
	}
	// The AssertionConsumerServiceURL is the SP's own POST endpoint, taken
	// from the [sp] the deployment already configured sp-metadata from:
	// two places to write one URL is how an onboarding silently half-works.
	mut acs_url := ''
	mut best := i64(-1)
	for a in saml_md_named_children(sp, 'acs') {
		ael := a.element()
		bind := saml_attr(ael, 'binding') or { continue }
		urn := saml_binding_urn(bind) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: binding `${bind}` is not one of HTTP-POST, HTTP-Redirect, HTTP-Artifact (short name or full URN)')
		}
		if urn != saml_binding_post {
			continue
		}
		loc := saml_attr(ael, 'location') or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [acs] needs a location')
		}
		d := saml_md_bool(ael, 'default', false) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: ${err.msg()}')
		}
		idx := saml_md_int(saml_attr(ael, 'index') or { '0' }) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [acs index=…] must be an unsigned integer')
		}
		rank := if d { i64(-1) } else { idx }
		if acs_url == '' || rank < best {
			acs_url = loc
			best = rank
		}
	}
	if acs_url == '' {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: authn-request emits ProtocolBinding=HTTP-POST (RULED: 1402-b item 4), so the [sp] has to carry an [acs binding=HTTP-POST …]; this one carries none')
	}
	mut b := []u8{cap: 512}
	b << '<samlp:AuthnRequest'.bytes()
	b << saml_emit_root_ns.bytes()
	saml_emit_attr(mut b, 'ID', em.id)
	saml_emit_attr(mut b, 'Version', '2.0')
	saml_emit_attr(mut b, 'IssueInstant', em.instant)
	if em.dest != '' {
		saml_emit_attr(mut b, 'Destination', em.dest)
	}
	if saml_opt_true(opts, 'force-authn') {
		saml_emit_attr(mut b, 'ForceAuthn', 'true')
	}
	if saml_opt_true(opts, 'is-passive') {
		saml_emit_attr(mut b, 'IsPassive', 'true')
	}
	saml_emit_attr(mut b, 'ProtocolBinding', saml_binding_post)
	saml_emit_attr(mut b, 'AssertionConsumerServiceURL', acs_url)
	b << `>`
	saml_emit_issuer(mut b, em.issuer)
	fmt := saml_opt_str(opts, 'name-id-format') or { '' }
	allow_create := saml_opt_true(opts, 'allow-create')
	if fmt != '' || allow_create {
		b << '<samlp:NameIDPolicy'.bytes()
		if fmt != '' {
			saml_emit_attr(mut b, 'Format', fmt)
		}
		if allow_create {
			saml_emit_attr(mut b, 'AllowCreate', 'true')
		}
		b << '/>'.bytes()
	}
	// cx-private#1812 gap-172: opts.requested-authn-context — the class (an
	// AuthnContextClassRef URI) the SP requires, emitted after NameIDPolicy in
	// schema order with Comparison="exact" (SAML core §3.3.2.2.1). sso.md
	// §6.2's step-up passed it and the verb dropped it silently until the
	// options key set was closed.
	if rac := saml_opt_str(opts, 'requested-authn-context') {
		if rac != '' {
			b << '<samlp:RequestedAuthnContext'.bytes()
			saml_emit_attr(mut b, 'Comparison', 'exact')
			b << '><saml:AuthnContextClassRef>'.bytes()
			saml_md_body_text(mut b, rac)
			b << '</saml:AuthnContextClassRef></samlp:RequestedAuthnContext>'.bytes()
		}
	}
	b << '</samlp:AuthnRequest>'.bytes()
	return saml_emit_signed(b.bytestr(), em.id, opts, sp)
}

// saml_logout_request_verb — item 5, the SP-initiated direction. SIGNED,
// with no lenient mode (RULED: 1394-b completing 1402-b item 5): an unsigned
// LogoutRequest is a forced logout of any user by anyone who learns a
// NameID, which is why saml_logout_parse_verb refuses one — and an emitter
// that produced a document its own reader must refuse is a shortfall, not an
// option. opts.sign is therefore required here.
pub fn saml_logout_request_verb(args []cx.Node) cx.Node {
	em, opts, sp := saml_emit_common(args, 'logout-request') or {
		return mk_err(saml_err_arg, err.msg())
	}
	if 'sign' !in opts {
		return saml_emit_sign_required('a LogoutRequest', 'an unsigned one is a forced logout of any user by anyone who learns a NameID, and logout-parse refuses one at the far end')
	}
	name_id := saml_opt_str(opts, 'name-id') or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: logout-request needs opts.name-id — a LogoutRequest that names no principal asks the IdP to log out nobody')
	}
	mut b := []u8{cap: 512}
	b << '<samlp:LogoutRequest'.bytes()
	b << saml_emit_root_ns.bytes()
	saml_emit_attr(mut b, 'ID', em.id)
	saml_emit_attr(mut b, 'Version', '2.0')
	saml_emit_attr(mut b, 'IssueInstant', em.instant)
	if em.dest != '' {
		saml_emit_attr(mut b, 'Destination', em.dest)
	}
	if r := saml_opt_str(opts, 'reason') {
		saml_emit_attr(mut b, 'Reason', r)
	}
	b << `>`
	saml_emit_issuer(mut b, em.issuer)
	b << '<saml:NameID'.bytes()
	if f := saml_opt_str(opts, 'name-id-format') {
		saml_emit_attr(mut b, 'Format', f)
	}
	b << `>`
	saml_md_body_text(mut b, name_id)
	b << '</saml:NameID>'.bytes()
	if si := saml_opt_str(opts, 'session-index') {
		b << '<samlp:SessionIndex>'.bytes()
		saml_md_body_text(mut b, si)
		b << '</samlp:SessionIndex>'.bytes()
	}
	b << '</samlp:LogoutRequest>'.bytes()
	return saml_emit_signed(b.bytestr(), em.id, opts, sp)
}

// saml_logout_response_verb — item 5, the answer. SIGNED, for the same
// reason and by the same rule as the request: an unsigned LogoutResponse
// convinces a peer that a logout it started succeeded when it need never
// have happened, and logout-parse refuses one.
pub fn saml_logout_response_verb(args []cx.Node) cx.Node {
	em, opts, sp := saml_emit_common(args, 'logout-response') or {
		return mk_err(saml_err_arg, err.msg())
	}
	if 'sign' !in opts {
		return saml_emit_sign_required('a LogoutResponse', 'an unsigned one tells a peer a logout succeeded that need never have happened, and logout-parse refuses one at the far end')
	}
	in_response_to := saml_opt_str(opts, 'in-response-to') or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: logout-response needs opts.in-response-to — a LogoutResponse that names no request is one the peer cannot match to anything it sent')
	}
	status := saml_opt_str(opts, 'status') or { saml_status_success }
	mut b := []u8{cap: 512}
	b << '<samlp:LogoutResponse'.bytes()
	b << saml_emit_root_ns.bytes()
	saml_emit_attr(mut b, 'ID', em.id)
	saml_emit_attr(mut b, 'InResponseTo', in_response_to)
	saml_emit_attr(mut b, 'Version', '2.0')
	saml_emit_attr(mut b, 'IssueInstant', em.instant)
	if em.dest != '' {
		saml_emit_attr(mut b, 'Destination', em.dest)
	}
	b << `>`
	saml_emit_issuer(mut b, em.issuer)
	b << '<samlp:Status><samlp:StatusCode'.bytes()
	saml_emit_attr(mut b, 'Value', status)
	b << '/></samlp:Status>'.bytes()
	b << '</samlp:LogoutResponse>'.bytes()
	return saml_emit_signed(b.bytestr(), em.id, opts, sp)
}

// ── §3.3 logout-parse ───────────────────────────────────────────────────────
//
// A LOGOUT MESSAGE MUST BE SIGNED (item 5, refusal (d)). An unsigned
// LogoutRequest is a forced logout of any user by anyone who learns a
// NameID — a denial of service that needs no credential and leaves no trace
// at the IdP. An unsigned LogoutResponse lets anyone convince the SP that a
// logout it started succeeded when it did not. There is no lenient mode.
//
// The signature is checked with the SAME code `verify` uses, so its refusals
// keep their own codes: 5402 still says the key is wrong or the bytes moved.
// 5416 is reserved for what is specific to logout — not a logout message,
// unsigned, or answering a request this caller did not send.
pub fn saml_logout_parse_verb(args []cx.Node) cx.Node {
	xml := saml_arg_str(args[0]) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: logout-parse takes the XML as a string')
	}
	keys, key_err := saml_keys(args[1])
	if e := key_err {
		return e
	}
	opts := saml_opts(args, 2)
	lim, lim_err := saml_limits(opts)
	if e := lim_err {
		return e
	}
	doc := saml_read(xml, lim) or { return saml_read_refusal(err) }
	el := doc.root.element()
	is_req := saml_el_is(el, saml_ns_p, 'LogoutRequest')
	is_resp := saml_el_is(el, saml_ns_p, 'LogoutResponse')
	if !is_req && !is_resp {
		return mk_err(saml_err_logout, 'E_SAML_LOGOUT: the document element <${el.name}> is neither a samlp:LogoutRequest nor a samlp:LogoutResponse — a Response belongs at the ACS route, not the logout one (saml.md §3.3)')
	}
	mut sites := []SamlSigSite{}
	saml_collect_sigs(doc.root, ?cx.Node(none), 0, mut sites)
	if sites.len == 0 {
		return mk_err(saml_err_logout, 'E_SAML_LOGOUT: the ${saml_el_local(el)} carries no ds:Signature, and a logout message MUST be signed — an unsigned LogoutRequest is a forced logout of any user by anyone who learns a NameID, and an unsigned LogoutResponse says a logout succeeded that need never have happened (RULED: 1402-b item 5)')
	}
	mut on_root := false
	for s in sites {
		if !s.admitted || !s.on_root {
			return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: a ds:Signature under <${s.parent.element_head().name}> is not on the logout message itself — the only admitted position here is a child of the document element (saml.md §4.2)')
		}
		on_root = true
	}
	allow_sha1 := saml_opt_true(opts, 'allow-sha1')
	for s in sites {
		if e := saml_verify_site(&doc, s, keys, allow_sha1) {
			return e
		}
	}
	if !on_root {
		return mk_err(saml_err_sig_missing, 'E_SAML_SIGNATURE_MISSING: nothing signed the logout message itself')
	}
	issuers := saml_children(el, saml_ns_a, 'Issuer')
	issuer := if issuers.len == 1 { saml_text_of(issuers[0].element()) } else { '' }
	if want := saml_opt_str(opts, 'issuer') {
		if issuer != want {
			return mk_err(saml_err_issuer, 'E_SAML_ISSUER_MISMATCH: the logout message Issuer is "${issuer}" and the caller named "${want}"')
		}
	}
	mut mkeys := ['kind', 'id', 'issue-instant']
	mut vals := [cx.mk_string(saml_el_local(el)),
		cx.mk_string(saml_attr(el, 'ID') or { '' }),
		cx.mk_string(saml_attr(el, 'IssueInstant') or { '' })]
	if issuer != '' {
		mkeys << 'issuer'
		vals << cx.mk_string(issuer)
	}
	if d := saml_attr(el, 'Destination') {
		mkeys << 'destination'
		vals << cx.mk_string(d)
	}
	if is_req {
		ids := saml_children(el, saml_ns_a, 'NameID')
		if ids.len != 1 {
			return mk_err(saml_err_logout, 'E_SAML_LOGOUT: the LogoutRequest carries ${ids.len} saml:NameID elements — exactly one names the principal to detach (an EncryptedID is not read here)')
		}
		nid := ids[0].element()
		mkeys << 'name-id'
		vals << cx.mk_string(saml_text_of(nid))
		mkeys << 'name-id-format'
		vals << cx.mk_string(saml_attr(nid, 'Format') or { saml_nameid_unspecified })
		// Always a SEQUENCE, even for one: a shape that changes with the
		// count is how a single-session logout breaks the route that
		// handled two (the §3 `attributes` rule).
		mut si := []cx.Node{}
		for s in saml_children(el, saml_ns_p, 'SessionIndex') {
			si << cx.mk_string(saml_text_of(s.element()))
		}
		mkeys << 'session-index'
		vals << cx.mk_sequence_node(cx.SequenceNode{ items: si })
		if r := saml_attr(el, 'Reason') {
			mkeys << 'reason'
			vals << cx.mk_string(r)
		}
	} else {
		irt := saml_attr(el, 'InResponseTo') or { '' }
		if want := saml_opt_str(opts, 'in-response-to') {
			if irt != want {
				return mk_err(saml_err_logout, 'E_SAML_LOGOUT: the LogoutResponse answers InResponseTo="${irt}" and this caller sent "${want}" — an unmatched logout answer would close the wrong logout (RULED: 1402-b item 5)')
			}
		}
		if irt != '' {
			mkeys << 'in-response-to'
			vals << cx.mk_string(irt)
		}
		mut status := ''
		for st in saml_children(el, saml_ns_p, 'Status') {
			for sc in saml_children(st.element(), saml_ns_p, 'StatusCode') {
				status = saml_attr(sc.element(), 'Value') or { '' }
			}
		}
		if status == '' {
			return mk_err(saml_err_logout, 'E_SAML_LOGOUT: the LogoutResponse carries no samlp:Status/samlp:StatusCode@Value, which the schema requires')
		}
		mkeys << 'status'
		vals << cx.mk_string(status)
	}
	return oidc_map(mkeys, vals)
}
