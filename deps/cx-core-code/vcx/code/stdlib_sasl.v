module code

import cx

// stdlib_sasl.v — native primitives backing the cx-stdlib/sasl module
// (spec/03-approved/stdlib/sasl.md; RULED: 1085-a, 1085-b — #1085). The SASL
// mechanism registry and framing codec: which mechanism to use given what the
// server offered and what credential is held, what octets are the initial
// client response, and what octets answer a challenge.
//
// Three properties shape this file.
//
// EVERY VERB IS PURE (§4). No socket, no clock, no randomness, no capability,
// no module-level state, no cache. That is stronger than the purity split
// `smtp` and `imap` draw, because there is no impure half at all to split
// from — this module has NO effect point, the `saml` v1 posture (RULED: S-6).
// It is what lets §7's corpus be the whole of this module's grading and lets
// an entire hostile exchange replay offline.
//
// IT IS NOT AN OAUTH FLOW (§1). The bearer token a `:oauthbearer` or
// `:xoauth2` credential carries comes from cx-stdlib/oidc. Nothing here
// mints, refreshes, caches, introspects or validates a token; it puts the one
// it was handed into the mechanism's framing.
//
// THERE IS EXACTLY ONE BASE64 (§3.4). `bytes_encode_base64` (stdlib_bytes.v)
// is the encoder `bytes:to-base64` itself uses; this module defines none of
// its own, and a malformed base64 CHALLENGE is `bytes`' own CXER2302
// propagated unchanged — `step` is handed already-DECODED octets, so the
// refusal can only ever be the decoder's.
//
// The refusals below are the whole reason `initial-response` is not four
// lines of string concatenation in two transports: RFC 7628's gs2-header and
// its %x01 separators, and RFC 4616's NUL placement, are the kind of
// one-line-wrong-forever detail that must have exactly one implementation and
// exactly one attack corpus (conformance/stdlib/sasl.cxd).

// CXER codes per sasl.md §6 (band 5900–5999 = sasl; governance.md §9.6).
const sasl_err_credential = 'cx-err:CXER5900'
const sasl_err_mechanism = 'cx-err:CXER5901'
const sasl_err_challenge = 'cx-err:CXER5902'
const sasl_err_server = 'cx-err:CXER5903'

// RFC 7628 §3.1's kvsep, and RFC 4616 §2's field delimiter.
const sasl_kvsep = u8(0x01)
const sasl_nul = u8(0x00)

// The four v1 mechanisms, in their canonical wire spelling. SASL mechanism
// names are case-insensitive on the wire (RFC 7628 §4's own note), so an
// advertised name is folded for comparison and this spelling is what comes
// back out of `mechanisms`.
const sasl_mech_plain = 'PLAIN'
const sasl_mech_login = 'LOGIN'
const sasl_mech_oauthbearer = 'OAUTHBEARER'
const sasl_mech_xoauth2 = 'XOAUTH2'

// Preference is strongest-first WITHIN the credential's class and never
// across it (§3.3). OAUTHBEARER outranks XOAUTH2 because it is the
// standards-track mechanism and carries host/port; PLAIN outranks LOGIN
// because it is specified, carries an authzid and completes in one round
// trip.
const sasl_token_class = ['OAUTHBEARER', 'XOAUTH2']
const sasl_secret_class = ['PLAIN', 'LOGIN']

// ── dispatch ────────────────────────────────────────────────────────────────

pub fn sasl_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'sasl-initial-response' {
			if args.len < 1 {
				return none
			}
			return sasl_initial_response(args[0])
		}
		'sasl-step' {
			if args.len < 2 {
				return none
			}
			return sasl_step(args[0], args[1])
		}
		'sasl-mechanisms' {
			if args.len < 2 {
				return none
			}
			return sasl_mechanisms(args[0], args[1])
		}
		else {
			return none
		}
	}
}

// sasl_refusal_reason answers §5's permanently refused mechanisms. These are
// DECISIONS, not gaps: refused with a code, never silently unimplemented, and
// the refusal names the mechanism and the reason.
pub fn sasl_refusal_reason(mech string) string {
	return match mech {
		'CRAM-MD5' {
			'CRAM-MD5 requires the SERVER to hold a password-equivalent secret in reversible form, which is the opposite of everything crypto:password-hash exists for; its specification never advanced past Historic'
		}
		'DIGEST-MD5' {
			'DIGEST-MD5 was moved to Historic by RFC 6331 — an unimplementable-in-agreement specification, a broken hash, and a security layer nobody uses correctly'
		}
		'GSSAPI', 'GS2-KRB5' {
			'a Kerberos mechanism needs a platform-specific credential cache, a keytab and a realm configuration to reach a server that also takes a bearer token'
		}
		'NTLM' {
			'NTLM needs a platform-specific credential cache and a domain configuration to reach a server that also takes a bearer token'
		}
		else {
			''
		}
	}
}

// ── the credential value (§2) ───────────────────────────────────────────────

// SaslCred is the read `[sasl-auth …]`. Presence is carried BESIDE each
// optional member rather than inferred from an empty string, because absent
// and empty are different values for `authzid` (§2) and pinning that
// difference is half of what §7.1's gs2 row exists to catch.
struct SaslCred {
	mech        string // canonical wire name; '' when no `mechanism=` pin
	authcid     string
	authzid     string
	has_authzid bool
	secret      string
	has_secret  bool
	token       string
	has_token   bool
	host        string
	has_host    bool
	port        string
	has_port    bool
}

// sasl_fail formats the `<code>|<message>` carrier the reader raises and
// sasl_err_value converts back into an err VALUE at the dispatch boundary —
// the oidc convention, so a refusal deep in the reader still reaches the
// caller as a catchable value rather than a thrown EvalError.
fn sasl_fail(err_code string, message string) string {
	return '${err_code}|${message}'
}

fn sasl_err_value(e IError) cx.Node {
	msg := e.msg()
	idx := msg.index('|') or { return mk_err(sasl_err_credential, msg) }
	return mk_err(msg[..idx], msg[idx + 1..])
}

// sasl_absence returns the CX absence channel `()`. `initial-response` on
// `:login` yields THIS and not an empty `bytes` (§3.1): a transport handed an
// empty bytes would dutifully write an empty initial-response argument and
// change the exchange, which is a different bug from having no argument.
fn sasl_absence() cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_seq__' })
}

// sasl_has_byte reports whether a member carries one raw octet. Written over
// bytes rather than runes because NUL and %x01 are DELIMITERS here, not
// characters — what matters is the octet reaching the wire.
fn sasl_has_byte(s string, b u8) bool {
	for i in 0 .. s.len {
		if s[i] == b {
			return true
		}
	}
	return false
}

// sasl_member reads one member off the element. Attributes are the authored
// form; a child element of the same name is accepted for the same reason
// crypto_read_field_str accepts one — a value assembled from a document
// carries its long members as children.
fn sasl_member(el cx.Element, name string) ?string {
	if sv := el.attr_val(name) {
		return cx.scalar_value_str_public(sv)
	}
	for it in el.items {
		if it.is_element() && it.element_head().name == name && it.element().items.len > 0 {
			it_el := it.element()
			if s := arg_string(it_el.items[0]) {
				return s
			}
		}
	}
	return none
}

// sasl_mech_name folds an authored mechanism spelling (`:plain`, `plain`,
// `"PLAIN"`) to the canonical wire name. Accepting the atom and the string
// spelling is not dual-accept: they are two spellings the READER produces for
// the same authored token.
fn sasl_mech_name(raw string) string {
	mut s := raw.trim_space()
	if s.starts_with(':') {
		s = s[1..]
	}
	return s.to_upper()
}

// sasl_read_auth reads and VALIDATES a `[sasl-auth …]`. Every refusal below
// is §3.1's "before it encodes anything", and none of them ever echoes
// `secret` or `token` — they name the MEMBER, not the value (§6).
fn sasl_read_auth(n cx.Node) !SaslCred {
	if !n.is_element() || n.element_head().name != 'sasl-auth' {
		return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: expected a [sasl-auth …] element (sasl.md §2)'))
	}
	el := *n.element()

	// mechanism= — present, it is a PIN (§3.3). A §5-refused mechanism gets
	// §5's own code and reason, because naming a decision reads differently
	// from naming a typo, and an integration must be able to tell them apart.
	mut mech := ''
	if raw := sasl_member(el, 'mechanism') {
		mech = sasl_mech_name(raw)
		reason := sasl_refusal_reason(mech)
		if reason != '' {
			return error(sasl_fail(sasl_err_mechanism, 'E_SASL_MECHANISM_UNAVAILABLE: ${mech} is permanently refused (sasl.md §5) — ${reason}'))
		}
		if mech !in sasl_token_class && mech !in sasl_secret_class {
			return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: mechanism="${mech}" is not one of the four v1 mechanisms (PLAIN, LOGIN, OAUTHBEARER, XOAUTH2 — sasl.md §1)'))
		}
	}

	mut authcid := ''
	if v := sasl_member(el, 'authcid') {
		authcid = v
	}
	mut authzid := ''
	mut has_authzid := false
	if v := sasl_member(el, 'authzid') {
		authzid = v
		has_authzid = true
	}
	mut secret := ''
	mut has_secret := false
	if v := sasl_member(el, 'secret') {
		secret = v
		has_secret = true
	}
	mut token := ''
	mut has_token := false
	if v := sasl_member(el, 'token') {
		token = v
		has_token = true
	}
	mut host := ''
	mut has_host := false
	if v := sasl_member(el, 'host') {
		host = v
		has_host = true
	}
	mut port := ''
	mut has_port := false
	if v := sasl_member(el, 'port') {
		port = v
		has_port = true
	}

	// authcid is required for every mechanism (§2), and RFC 4616 §2's grammar
	// is `authcid = 1*SAFE` — an empty one is not a shorter identity, it is a
	// missing field.
	if authcid == '' {
		return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: authcid= is required for every mechanism and must not be empty (sasl.md §2, RFC 4616 §2)'))
	}

	// A secret credential and a token credential are DIFFERENT CLASSES and
	// this module never converts between them (§3.3). Carrying both leaves
	// the class undecidable, which is the state a downgrade needs.
	if has_secret && has_token {
		return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: a [sasl-auth …] carries either secret= or token=, never both — they are different mechanism classes (sasl.md §2)'))
	}
	if !has_secret && !has_token {
		return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: a [sasl-auth …] carries secret= (for PLAIN/LOGIN) or token= (for OAUTHBEARER/XOAUTH2); this one carries neither (sasl.md §2)'))
	}

	// A pin whose class disagrees with the material has no framing: PLAIN's
	// third field is a password and this module never dresses a token as one.
	if mech != '' {
		if has_token && mech in sasl_secret_class {
			return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: mechanism=${mech} frames a password but this credential carries token= — a bearer token is never presented as a password (sasl.md §3.3)'))
		}
		if has_secret && mech in sasl_token_class {
			return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: mechanism=${mech} frames a bearer token but this credential carries secret= — a password is never dressed as a bearer token (sasl.md §3.3)'))
		}
	}

	// A CR or LF anywhere in ANY member (§3.1) is command injection into
	// whichever line-oriented transport carries the framing — RFC 4954's
	// `AUTH …` line or RFC 4959's `AUTHENTICATE …`. Refused here, once, for
	// both, because `sasl` is the only place that sees every member.
	for pair in [['authcid', authcid], ['authzid', authzid], ['secret', secret],
		['token', token], ['host', host], ['port', port]] {
		if pair[1].contains('\r') || pair[1].contains('\n') {
			return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: ${pair[0]}= carries a CR or LF, which would break out of the transport command line (sasl.md §3.1)'))
		}
	}

	// RFC 4616 §2 forbids NUL in authzid, authcid and passwd — and a NUL
	// inside authcid is the FIELD-SPLITTING attack: `a<NUL>b` must not parse
	// as two fields on the far side.
	for pair in [['authcid', authcid], ['authzid', authzid], ['secret', secret]] {
		if sasl_has_byte(pair[1], sasl_nul) {
			return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: ${pair[0]}= carries a NUL, which RFC 4616 §2 forbids — it would split one credential into two fields on the far side'))
		}
	}

	// %x01 is RFC 7628 §3.1's kvsep. Inside an identity it splits the
	// key/value run and lets an attacker-controlled member forge an `auth=`
	// pair of its own — the same field-splitting shape as the NUL above.
	for pair in [['authcid', authcid], ['authzid', authzid]] {
		if sasl_has_byte(pair[1], sasl_kvsep) {
			return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: ${pair[0]}= carries a %x01, which is RFC 7628 §3.1 kvsep — it would forge a key/value pair in the framing'))
		}
	}

	// RFC 6750 §2.1's b64token. A space inside a token ends the
	// `auth=Bearer …` value and starts a forged kvpair.
	if has_token && !sasl_is_b64token(token) {
		return error(sasl_fail(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: token= carries a character outside RFC 6750 §2.1 b64token (ALPHA / DIGIT / "-" / "." / "_" / "~" / "+" / "/", with "=" only as trailing padding)'))
	}

	return SaslCred{
		mech: mech
		authcid: authcid
		authzid: authzid
		has_authzid: has_authzid
		secret: secret
		has_secret: has_secret
		token: token
		has_token: has_token
		host: host
		has_host: has_host
		port: port
		has_port: has_port
	}
}

// sasl_is_b64token implements RFC 6750 §2.1:
//   b64token = 1*( ALPHA / DIGIT / "-" / "." / "_" / "~" / "+" / "/" ) *"="
// The `=` run is TRAILING padding only — an `=` in the middle is not a
// padding character, it is a key/value separator in the wrong place.
fn sasl_is_b64token(t string) bool {
	if t.len == 0 {
		return false
	}
	mut i := 0
	for i < t.len {
		c := t[i]
		is_body := (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`)
			|| c == `-` || c == `.` || c == `_` || c == `~` || c == `+` || c == `/`
		if !is_body {
			break
		}
		i++
	}
	if i == 0 {
		return false
	}
	for i < t.len {
		if t[i] != `=` {
			return false
		}
		i++
	}
	return true
}

// sasl_resolved_mech answers "which mechanism does this credential frame?"
// when no advertised set is in hand. A `mechanism=` pin decides; otherwise the
// credential's MATERIAL selects the class and §3.3's preference order picks
// the strongest within it.
fn sasl_resolved_mech(c SaslCred) string {
	if c.mech != '' {
		return c.mech
	}
	if c.has_token {
		return sasl_mech_oauthbearer
	}
	return sasl_mech_plain
}

// ── §3.1 initial-response ───────────────────────────────────────────────────

fn sasl_initial_response(auth cx.Node) cx.Node {
	c := sasl_read_auth(auth) or { return sasl_err_value(err) }
	mech := sasl_resolved_mech(c)
	// LOGIN has NO initial response (§3.1); the exchange is driven entirely
	// by `step`.
	if mech == sasl_mech_login {
		return sasl_absence()
	}
	if mech == sasl_mech_plain {
		// RFC 4616 §2: `[authzid] UTF8NUL authcid UTF8NUL passwd`. An absent
		// authzid leaves an EMPTY first field, so the octets begin with
		// exactly one NUL — and an empty authzid spells the same octets,
		// which is where RFC 4616 says the two must agree.
		mut buf := []u8{}
		buf << c.authzid.bytes()
		buf << sasl_nul
		buf << c.authcid.bytes()
		buf << sasl_nul
		buf << c.secret.bytes()
		return sasl_b64_node(buf)
	}
	if mech == sasl_mech_oauthbearer {
		return sasl_oauthbearer_frame(c)
	}
	// XOAUTH2: `user=<authcid>` %x01 `auth=Bearer <token>` %x01 %x01. No gs2
	// header and no host/port — XOAUTH2 is not OAUTHBEARER under another name.
	mut buf := []u8{}
	buf << 'user=${c.authcid}'.bytes()
	buf << sasl_kvsep
	buf << 'auth=Bearer ${c.token}'.bytes()
	buf << sasl_kvsep
	buf << sasl_kvsep
	return sasl_b64_node(buf)
}

// sasl_oauthbearer_frame builds RFC 7628 §3.1's client-resp. The gs2 header
// and the kvpair run are the one-line-wrong-forever detail §1 created this
// module to hold, so every refusal they need lives here rather than in two
// transports.
fn sasl_oauthbearer_frame(c SaslCred) cx.Node {
	// A bearer token presented with no statement of WHERE is a token an
	// interposed server can replay elsewhere (§2).
	if !c.has_host || c.host == '' {
		return mk_err(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: mechanism=:oauthbearer requires host= — RFC 7628 §3.1 names the service the token is presented to, and a token presented with no statement of where is one an interposed server can replay elsewhere')
	}
	if !c.has_port || c.port == '' {
		return mk_err(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: mechanism=:oauthbearer requires port= — RFC 7628 §3.1 names the service the token is presented to, and a token presented with no statement of where is one an interposed server can replay elsewhere')
	}
	// A `,` closes the gs2 header early and everything after it is read as
	// the kvsep run; an `=` is what RFC 5801 §4 requires escaped as `=3D`.
	// This module REFUSES rather than escapes — an escaping encoder is a
	// second place to get the escaping wrong (§7.1).
	if c.has_authzid {
		if c.authzid.contains(',') {
			return mk_err(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: authzid= carries a "," which would close the gs2 header early (RFC 5801 §4); this module refuses rather than escapes')
		}
		if c.authzid.contains('=') {
			return mk_err(sasl_err_credential, 'E_SASL_CREDENTIAL_INVALID: authzid= carries an "=" which RFC 5801 §4 requires escaped as "=3D"; this module refuses rather than escapes')
		}
	}
	mut buf := []u8{}
	// gs2-header: `n,` + (`a=`authzid, or nothing at all) + `,`. The `p=`
	// channel-binding flag is NEVER emitted (§1.1 defers channel binding, and
	// claiming a binding this module does not compute would be a lie on the
	// wire). An ABSENT authzid emits `n,,`; an EMPTY one emits `n,a=,` — two
	// distinct byte strings, and conflating them is the bug.
	buf << 'n,'.bytes()
	if c.has_authzid {
		buf << 'a=${c.authzid}'.bytes()
	}
	buf << ','.bytes()
	// The kvpairs in a FIXED order — host, port, auth (§4) — so an equal
	// credential yields byte-identical octets and §7 can pin them.
	buf << sasl_kvsep
	buf << 'host=${c.host}'.bytes()
	buf << sasl_kvsep
	buf << 'port=${c.port}'.bytes()
	buf << sasl_kvsep
	buf << 'auth=Bearer ${c.token}'.bytes()
	buf << sasl_kvsep
	buf << sasl_kvsep
	return sasl_b64_node(buf)
}

// sasl_b64_node wraps cleartext framing as the base64 octets a transport
// writes. The encoder is `bytes`' own (§3.4) — there is no second base64 in
// this tree, and creating one on the way INTO the module that exists to
// prevent duplication would be an odd thing to do.
fn sasl_b64_node(clear []u8) cx.Node {
	return bytes_node(bytes_encode_base64(clear).bytes())
}

// ── §3.2 step ───────────────────────────────────────────────────────────────

fn sasl_step(auth cx.Node, challenge cx.Node) cx.Node {
	c := sasl_read_auth(auth) or { return sasl_err_value(err) }
	ch := arg_bytes(challenge) or {
		return mk_err(sasl_err_challenge, 'E_SASL_CHALLENGE_INVALID: expected the DECODED challenge octets as bytes (sasl.md §3.2)')
	}
	mech := sasl_resolved_mech(c)
	// The initial response completes a PLAIN exchange. A challenge at all
	// means the server is signalling failure and the OUTCOME LINE carries it,
	// so the mechanism has nothing further to say.
	if mech == sasl_mech_plain {
		return sasl_step_done()
	}
	if mech == sasl_mech_login {
		return sasl_login_step(c, ch)
	}
	if mech == sasl_mech_oauthbearer {
		// RFC 7628 §3.2.2: a challenge after a successful initial response IS
		// the error JSON, and the client must answer with a single %x01 so
		// the server can fail the exchange cleanly rather than the client
		// dropping the connection.
		return sasl_token_failure(ch, [sasl_kvsep], sasl_mech_oauthbearer)
	}
	// XOAUTH2 — the same failure shape, with an EMPTY continuation: an
	// AUTH/AUTHENTICATE continuation line with no base64 at all.
	return sasl_token_failure(ch, []u8{}, sasl_mech_xoauth2)
}

// sasl_step_done is `[sasl-step done=true]` — the mechanism has nothing
// further to say and the transport should read the outcome line. It carries
// NO `response=`, which is what distinguishes it from a step that answers.
fn sasl_step_done() cx.Node {
	return cx.mk_element(cx.Element{
		name: 'sasl-step'
		attrs: [cx.Attribute{
			name: 'done'
			value: cx.sv_of(true)
		}]
	})
}

// sasl_step_response is `[sasl-step response=<base64 octets> done=false]`.
// The response rides an ATTRIBUTE because base64 is ASCII by construction, so
// the attribute image IS the octets a transport writes back.
fn sasl_step_response(clear []u8) cx.Node {
	return cx.mk_element(cx.Element{
		name: 'sasl-step'
		attrs: [
			cx.Attribute{
				name: 'response'
				value: cx.sv_string(bytes_encode_base64(clear))
			},
			cx.Attribute{
				name: 'done'
				value: cx.sv_of(false)
			},
		]
	})
}

// sasl_login_step answers one LOGIN prompt.
//
// §4 forbids state that outlives a call, so LOGIN's POSITION in the exchange
// is read from the challenge ITSELF — the `Username:` / `Password:` prompts
// the mechanism is defined by. That is the only PURE reading available, and
// it is why an unrecognized third prompt is CXER5902 rather than a silent
// replay of the password: answering a prompt we did not understand is how a
// password reaches a field that was asking for something else.
fn sasl_login_step(c SaslCred, ch []u8) cx.Node {
	if !utf8_validate(ch) {
		return mk_err(sasl_err_challenge, 'E_SASL_CHALLENGE_INVALID: the LOGIN challenge is not valid UTF-8')
	}
	prompt := ch.bytestr().trim_space().to_lower()
	if prompt.starts_with('user') {
		return sasl_step_response(c.authcid.bytes())
	}
	if prompt.starts_with('pass') {
		return sasl_step_response(c.secret.bytes())
	}
	return mk_err(sasl_err_challenge, 'E_SASL_CHALLENGE_INVALID: LOGIN has exactly two prompts (Username:, Password:) and this challenge is neither — a prompt this mechanism cannot be in a position to receive is not answered')
}

// sasl_token_failure surfaces a token mechanism's own error JSON as CXER5903
// together with the continuation that mechanism requires the client to send
// next (§3.2).
//
// It is surfaced, NOT swallowed. "Token expired, refresh and retry" and
// "wrong scope, re-consent" are different answers and only the server knows
// which; a caller that cannot tell them apart cannot act on either. The
// transport writes `[continuation]`, reads the server's final refusal, and
// surfaces its own auth-failed code (smtp's CXER5708, imap's CXER5808) with
// this err as `[cause]`.
fn sasl_token_failure(ch []u8, continuation []u8, mech string) cx.Node {
	if !utf8_validate(ch) {
		return mk_err(sasl_err_challenge, 'E_SASL_CHALLENGE_INVALID: the ${mech} challenge is not valid UTF-8, so it cannot be the peer error report')
	}
	parsed := json_do_parse(ch.bytestr(), map[string]cx.Node{})
	if parsed.is_element() && is_err_value(parsed) {
		return mk_err(sasl_err_challenge, 'E_SASL_CHALLENGE_INVALID: the ${mech} challenge is not JSON, so it is not a peer error report — a challenge we cannot READ must not arrive wearing CXER5903 "the server told us why" meaning')
	}
	if !parsed.is_map_node() {
		return mk_err(sasl_err_challenge, 'E_SASL_CHALLENGE_INVALID: the ${mech} challenge is JSON but not an OBJECT, so it carries no status to surface')
	}
	// Every field is carried VERBATIM, in the order the peer wrote it — a
	// status this module has never heard of and a FIELD it has never heard of
	// included. A vendor hint dropped here is a debugging session lost
	// downstream, and re-wording a peer's refusal is how its meaning is lost.
	mut se_attrs := []cx.Attribute{}
	for ent in parsed.map_node().entries() {
		se_attrs << cx.Attribute{
			name: cx.scalar_value_str_public(ent.key_value)
			value: cx.sv_string(xpath_string_value(ent.value))
		}
	}
	server_error := cx.mk_element(cx.Element{
		name: 'server-error'
		attrs: se_attrs
	})
	// The continuation is PRESENT in both shapes and differs only in its
	// octets: a single %x01 for OAUTHBEARER, ZERO octets for XOAUTH2. An
	// empty continuation is therefore NOT the absence of one — a `:plain`
	// step carries no continuation child at all.
	cont := cx.mk_element(cx.Element{
		name: 'continuation'
		items: [cx.mk_string(bytes_encode_base64(continuation))]
	})
	errv := cx.mk_element(cx.Element{
		name: 'err'
		attrs: [
			cx.Attribute{
				name: 'code'
				value: cx.sv_of(sasl_err_server)
			},
			cx.Attribute{
				name: 'message'
				value: cx.sv_of('E_SASL_SERVER_ERROR: the ${mech} server answered the exchange with its own error report; write [continuation], read the outcome line, and surface it with this err as [cause]')
			},
		]
		items: [server_error, cont]
	})
	// §9.6 raise-stage observe — a runtime err-value is being born, exactly as
	// mk_err would announce it.
	fire_raise_observe(errv)
	return errv
}

// ── §3.3 mechanisms ─────────────────────────────────────────────────────────

fn sasl_mechanisms(advertised cx.Node, auth cx.Node) cx.Node {
	c := sasl_read_auth(auth) or { return sasl_err_value(err) }
	mut offered := []string{}
	if items := arg_items(advertised) {
		for it in items {
			name := sasl_mech_name(xpath_string_value(it))
			if name != '' {
				offered << name
			}
		}
	}
	// A `mechanism=` pin is a caller's INSTRUCTION, not a hint — including in
	// the strictly-weaker-SIBLING case (`:oauthbearer` against a server
	// offering only `XOAUTH2`), which a class check alone would let through.
	mut supported := []string{}
	if c.mech != '' {
		supported << c.mech
	} else if c.has_token {
		supported << sasl_token_class
	} else {
		supported << sasl_secret_class
	}
	for want in supported {
		if want in offered {
			return bytes_string_node(want)
		}
	}
	return mk_err(sasl_err_mechanism, sasl_unavailable_message(c, offered, supported))
}

// sasl_unavailable_message names BOTH sides — what was offered and what the
// credential supports — and, on the downgrade case, which mechanisms it
// refused to fall back to. "No acceptable mechanism" with neither list in it
// is an error report an operator cannot act on (§3.3).
fn sasl_unavailable_message(c SaslCred, offered []string, supported []string) string {
	offered_txt := if offered.len == 0 { 'nothing' } else { '(${offered.join(', ')})' }
	mut msg := 'E_SASL_MECHANISM_UNAVAILABLE: no acceptable mechanism — the server offered ${offered_txt}; this credential supports (${supported.join(', ')})'
	if c.mech != '' {
		msg += '. mechanism=${c.mech} is a PIN, not a hint, and the server did not advertise it'
	}
	// The cross-class fall-back this module refuses to take. A client that
	// silently fell back here has just sent nothing usable, or worse, sent a
	// token into a password field where it lands in a log.
	other := if c.has_token { sasl_secret_class } else { sasl_token_class }
	mut cross := []string{}
	for m in other {
		if m in offered {
			cross << m
		}
	}
	if cross.len > 0 {
		holds := if c.has_token { 'a bearer token' } else { 'a password' }
		presented := if c.has_token { 'as a password' } else { 'as a bearer token' }
		msg += '. This credential holds ${holds} and is never presented ${presented}: refused to fall back to ${cross.join(', ')} (sasl.md §3.3)'
	}
	// A §5 refusal offered alone is a DECISION and says so, so an operator
	// does not read it as a mechanism nobody got round to.
	mut refused := []string{}
	for m in offered {
		if sasl_refusal_reason(m) != '' {
			refused << m
		}
	}
	if refused.len > 0 {
		msg += '. ${refused.join(', ')} permanently refused (sasl.md §5) and never a fall-back'
	}
	return msg
}
