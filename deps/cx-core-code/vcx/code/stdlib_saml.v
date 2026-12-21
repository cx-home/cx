module code

import cx
import crypto.sha1
import crypto.sha256
import crypto.sha512
import encoding.base64

// stdlib_saml.v — native primitives backing the cx-stdlib/saml module
// (spec/03-approved/stdlib/saml.md; RULED: S-0…S-9 —
// ledger/rulings_2026_08_29_saml_sp_1091.md, #1091). The VERIFY CORE of a
// SAML 2.0 service provider: XML-DSig verification and assertion validation
// as a pure codec. No bindings, no metadata, no I/O, no clock (S-6).
//
// The one property everything here serves (S-3): `verify` returns THE
// VERIFIED SUBTREE, never a boolean beside a document, and every other verb
// consumes only what `verify` returned. Signature wrapping — every variant
// of it — is a caller holding a "valid" answer from one node and reading a
// different one. This API has no such answer to hold.
//
// Reader: stdlib_saml_xml.v (S-8). Canonicalization: stdlib_saml_c14n.v
// (S-4). Signature primitives: crypto §3.8, reused, never re-coded (S-5).

const saml_ns_p = 'urn:oasis:names:tc:SAML:2.0:protocol'
const saml_ns_a = 'urn:oasis:names:tc:SAML:2.0:assertion'
const saml_ns_ds = 'http://www.w3.org/2000/09/xmldsig#'
const saml_exc_c14n = 'http://www.w3.org/2001/10/xml-exc-c14n#'
const saml_enveloped = 'http://www.w3.org/2000/09/xmldsig#enveloped-signature'
const saml_status_success = 'urn:oasis:names:tc:SAML:2.0:status:Success'
const saml_cm_bearer = 'urn:oasis:names:tc:SAML:2.0:cm:bearer'
const saml_nameid_unspecified = 'urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified'

// The SAML 2.0 version string, and the only one this module reads. SAML
// Core §2.3.3 makes `Version` REQUIRED and fixes it at "2.0" (RULED:
// 1404-a §5).
const saml_version_2_0 = '2.0'

// What a `<saml:Conditions>` may carry (RULED: 1404-a §1). SAML Core
// §2.5.1.1 rule 3: a condition the relying party does not understand makes
// the assertion Indeterminate, and "an assertion that is determined to be
// Invalid or Indeterminate MUST be rejected by a relying party". So this is
// an ALLOW-LIST and not a skip-list: anything outside it is CXER5406.
const saml_conditions_children = ['AudienceRestriction', 'OneTimeUse', 'ProxyRestriction']
const saml_conditions_attrs = ['NotBefore', 'NotOnOrAfter']

// CXER codes per spec/03-approved/stdlib/saml.md §7 (band 5400–5499 = saml).
const saml_err_malformed = 'cx-err:CXER5400'
const saml_err_sig_missing = 'cx-err:CXER5401'
const saml_err_sig_invalid = 'cx-err:CXER5402'
const saml_err_reference = 'cx-err:CXER5403'
const saml_err_transform = 'cx-err:CXER5404'
const saml_err_algorithm = 'cx-err:CXER5405'
const saml_err_conditions = 'cx-err:CXER5406'
const saml_err_subject = 'cx-err:CXER5407'
const saml_err_arg = 'cx-err:CXER5408'
const saml_err_status = 'cx-err:CXER5409'
const saml_err_issuer = 'cx-err:CXER5410'
const saml_err_unsupported = 'cx-err:CXER5411'
const saml_err_limit = 'cx-err:CXER5414'

// ── reader bounds (RULED: 1410-c) ───────────────────────────────────────────
//
// An ACS endpoint is unauthenticated BY CONSTRUCTION — anyone who can reach
// the host can post a document at it — so the reader has to have an upper
// bound that the deployment, not the peer, chose. The DOCTYPE refusal (§2.1)
// closes entity expansion; it does not close a 200 MiB document or a
// 100,000-deep nest, both of which are cheap to send and expensive to read.
//
// These are the `smtp`/`imap` kind of limit: about the PEER'S BEHAVIOUR, not
// about one message's syntax. That is why they are CXER5414 and not
// CXER5400 — the document may be perfectly well-formed, and the answer is
// still "not here, not at this size".
struct SamlLimits {
mut:
	max_bytes      int = saml_default_max_bytes
	max_depth      int = saml_default_max_depth
	max_attributes int = saml_default_max_attributes
	max_text_bytes int = saml_default_max_text_bytes
}

const saml_default_max_bytes = 1048576 // 1 MiB
const saml_default_max_depth = 64
const saml_default_max_attributes = 256
const saml_default_max_text_bytes = 262144 // 256 KiB

// The reader signals a bound refusal by opening its message with the error
// name; saml_read maps that prefix to CXER5414 and everything else to
// CXER5400. A well-formedness refusal opens with `line:col:`, so the two
// cannot be confused, and the prefix is the message text rather than a
// sentinel — it reads the way every other refusal in this module does.
const saml_limit_marker = 'E_SAML_LIMIT: '

// saml_limits reads the four bounds from opts. A bound must be a positive
// integer: zero or negative would mean "read nothing", which is not a bound
// a deployment means, and is the caller's own error.
fn saml_limits(opts map[string]cx.Node) (SamlLimits, ?cx.Node) {
	mut lim := SamlLimits{}
	for key, dest in {
		'max-bytes':      0
		'max-depth':      1
		'max-attributes': 2
		'max-text-bytes': 3
	} {
		n := opts[key] or { continue }
		v := saml_opt_int(n) or {
			return lim, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.${key} must be a positive integer — it is a reader bound this deployment sets (saml.md §2.1)')
		}
		if v <= 0 {
			return lim, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.${key} must be a positive integer — it is a reader bound this deployment sets (saml.md §2.1)')
		}
		match dest {
			0 { lim.max_bytes = v }
			1 { lim.max_depth = v }
			2 { lim.max_attributes = v }
			else { lim.max_text_bytes = v }
		}
	}
	return lim, none
}

fn saml_opt_int(n cx.Node) ?int {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.kind() == .int_kind {
			return int(v.int_value())
		}
	}
	return none
}

// ── options key sets (README §4.1; cx-private#1812 section 1, case
//    saml-207; RULED: GAPS-1) ──────────────────────────────────────────────
// An options map's key set is closed. Each verb's set is every key any code
// path of that verb reads (saml_limits, saml_emit_signed's forwarded
// xml-sign vocabulary, saml_check_confirmation …) plus every key §2–§4
// document for it. A key outside the set is CXER5408 E_SAML_ARG_INVALID —
// §7's row for "a verb handed … `opts` missing what its check needs, a
// reader bound that is not a positive integer": the caller's own error
// about a SAML option. Checked at the cx-facing dispatch, so a V caller that
// threads one internal map through verify → assertion → validate → claims
// (session:attach-saml) is not re-read; only a `{…}` map is checked, since
// saml_opts reads no other value.
//
// The four reader bounds (§2.1) ride every verb that reads a document; the
// emitters and sp-metadata admit xml-sign's vocabulary, which
// saml_emit_signed forwards under its own names (§3.3).

// saml_opts_allowed answers (opts index, allowed keys) for a verb that takes
// an options map.
fn saml_opts_allowed(name string) ?(int, []string) {
	match name {
		'saml-canonicalize' {
			return 1, ['id', 'prefix-list', 'max-bytes', 'max-depth', 'max-attributes',
				'max-text-bytes']
		}
		'saml-verify' {
			return 2, ['decryption-keys', 'allow-sha1', 'allow-rsa-1_5', 'max-bytes',
				'max-depth', 'max-attributes', 'max-text-bytes']
		}
		'saml-assertion' {
			return 1, ['issuer', 'in-response-to', 'destination', 'strict']
		}
		'saml-validate' {
			return 1, ['now', 'leeway', 'issuer', 'audience', 'recipient', 'in-response-to',
				'strict', 'idp-initiated']
		}
		'saml-attributes', 'saml-name-id' {
			return 1, []string{}
		}
		'saml-claims' {
			return 1, ['attrs']
		}
		'saml-metadata' {
			return 1, ['now', 'max-bytes', 'max-depth', 'max-attributes', 'max-text-bytes']
		}
		'saml-sp-metadata' {
			return 1, ['id', 'valid-until', 'cache-duration', 'sign', 'key-info', 'certificate',
				'key-name', 'digest', 'inclusive-ns']
		}
		'saml-acs-decode', 'saml-redirect-decode' {
			return 1, ['max-bytes', 'max-depth', 'max-attributes', 'max-text-bytes']
		}
		'saml-redirect-encode' {
			return 1, ['relay-state', 'max-bytes', 'max-depth', 'max-attributes', 'max-text-bytes']
		}
		'saml-authn-request' {
			return 1, ['id', 'issue-instant', 'destination', 'sign', 'key-info', 'certificate',
				'key-name', 'digest', 'inclusive-ns', 'name-id-format', 'allow-create',
				'force-authn', 'is-passive', 'requested-authn-context']
		}
		'saml-logout-request' {
			return 1, ['id', 'issue-instant', 'destination', 'sign', 'key-info', 'certificate',
				'key-name', 'digest', 'inclusive-ns', 'name-id', 'name-id-format',
				'session-index', 'reason']
		}
		'saml-logout-response' {
			return 1, ['id', 'issue-instant', 'destination', 'sign', 'key-info', 'certificate',
				'key-name', 'digest', 'inclusive-ns', 'in-response-to', 'status']
		}
		'saml-logout-parse' {
			return 2, ['issuer', 'in-response-to', 'allow-sha1', 'max-bytes', 'max-depth',
				'max-attributes', 'max-text-bytes']
		}
		else {
			return none
		}
	}
}

// saml_opts_gate refuses an unknown key in the verb's options map, or none.
fn saml_opts_gate(name string, args []cx.Node) ?cx.Node {
	idx, allowed := saml_opts_allowed(name) or { return none }
	if idx >= args.len || !args[idx].is_map_node() {
		return none
	}
	verb := '[\$saml:' + name.all_after('saml-') + ']'
	return opts_refuse_unknown_named(verb, saml_err_arg, 'E_SAML_ARG_INVALID', args[idx], allowed)
}

// ── dispatch ────────────────────────────────────────────────────────────────

fn saml_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if e := saml_opts_gate(name, args) {
		return e
	}
	match name {
		'saml-canonicalize' {
			if args.len < 1 {
				return none
			}
			return saml_canonicalize_verb(args)
		}
		'saml-verify' {
			if args.len < 2 {
				return none
			}
			return saml_verify_verb(args)
		}
		'saml-assertion' {
			if args.len < 1 {
				return none
			}
			return saml_assertion_verb(args)
		}
		'saml-validate' {
			if args.len < 1 {
				return none
			}
			return saml_validate_verb(args)
		}
		'saml-attributes' {
			if args.len < 1 {
				return none
			}
			return saml_attributes_verb(args)
		}
		'saml-name-id' {
			if args.len < 1 {
				return none
			}
			return saml_name_id_verb(args)
		}
		'saml-claims' {
			if args.len < 1 {
				return none
			}
			return saml_claims_verb(args)
		}
		// §3.1 metadata exchange (RULED: 1402-a) — stdlib_saml_metadata.v.
		'saml-metadata' {
			if args.len < 1 {
				return none
			}
			return saml_metadata_verb(args)
		}
		'saml-keys' {
			if args.len < 1 {
				return none
			}
			return saml_keys_verb(args)
		}
		'saml-sp-metadata' {
			if args.len < 1 {
				return none
			}
			return saml_sp_metadata_verb(args)
		}
		// §3.2/§3.3 the binding layer (RULED: 1402-b) —
		// stdlib_saml_binding.v.
		'saml-acs-decode' {
			if args.len < 1 {
				return none
			}
			return saml_acs_decode_verb(args)
		}
		'saml-redirect-encode' {
			if args.len < 1 {
				return none
			}
			return saml_redirect_encode_verb(args)
		}
		'saml-redirect-decode' {
			if args.len < 1 {
				return none
			}
			return saml_redirect_decode_verb(args)
		}
		'saml-authn-request' {
			if args.len < 1 {
				return none
			}
			return saml_authn_request_verb(args)
		}
		'saml-logout-request' {
			if args.len < 1 {
				return none
			}
			return saml_logout_request_verb(args)
		}
		'saml-logout-response' {
			if args.len < 1 {
				return none
			}
			return saml_logout_response_verb(args)
		}
		'saml-logout-parse' {
			if args.len < 2 {
				return none
			}
			return saml_logout_parse_verb(args)
		}
		else {
			return none
		}
	}
}

// ── small helpers ───────────────────────────────────────────────────────────

fn saml_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	return none
}

fn saml_opts(args []cx.Node, idx int) map[string]cx.Node {
	if idx >= args.len || !args[idx].is_map_node() {
		return map[string]cx.Node{}
	}
	return crypto_opts(args[idx])
}

fn saml_opt_str(opts map[string]cx.Node, key string) ?string {
	n := opts[key] or { return none }
	return saml_arg_str(n)
}

// saml_read parses the octets under the deployment's reader bounds, or
// returns the refusal — CXER5414 when a bound was the reason, CXER5400
// otherwise (RULED: 1410-c). The two are not the same statement: 5400 says
// this document is not well-formed SAML, 5414 says this document is
// well-formed and is bigger than the deployment agreed to read.
fn saml_read(xml string, lim SamlLimits) !SamlXmlDoc {
	return saml_xml_parse(xml, lim) or {
		if err.msg().starts_with(saml_limit_marker) {
			return error(err.msg())
		}
		return error('E_SAML_MALFORMED: not well-formed XML — ${err.msg()}')
	}
}

// saml_read_refusal turns a reader error into the right CXER value.
fn saml_read_refusal(e IError) cx.Node {
	msg := e.msg()
	if msg.starts_with(saml_limit_marker) {
		return mk_err(saml_err_limit, msg)
	}
	return mk_err(saml_err_malformed, msg)
}

// saml_b64 decodes XML-DSig base64 (whitespace-tolerant).
fn saml_b64(s string) ?[]u8 {
	mut clean := []u8{}
	for b in s.bytes() {
		if !saml_is_ws(b) {
			clean << b
		}
	}
	if clean.len == 0 {
		return none
	}
	out := base64.decode(clean.bytestr())
	if out.len == 0 {
		return none
	}
	return out
}

fn saml_ct_equal(a []u8, b []u8) bool {
	if a.len != b.len {
		return false
	}
	mut acc := u8(0)
	for i in 0 .. a.len {
		acc |= a[i] ^ b[i]
	}
	return acc == 0
}

fn saml_digest(hash string, data []u8) []u8 {
	return match hash {
		'sha1' { sha1.sum(data) }
		'sha384' { sha512.sum384(data) }
		'sha512' { sha512.sum512(data) }
		else { sha256.sum256(data) }
	}
}

// saml_collect_ids appends every element in `n`'s subtree whose `ID`
// attribute (the SAML identifier; no other spelling resolves) equals `id`.
fn saml_collect_ids(n cx.Node, id string, mut out []cx.Node) {
	if !n.is_element() {
		return
	}
	if v := saml_attr(n.element(), 'ID') {
		if v == id {
			out << n
		}
	}
	for it in n.element().items {
		if it.is_element() {
			saml_collect_ids(it, id, mut out)
		}
	}
}

// saml_collect_sigs appends every ds:Signature in the subtree with its
// parent and whether its position is admitted (saml.md §4.2): a child of
// the document element (depth 1), or of a top-level Assertion (depth 2).
fn saml_collect_sigs(n cx.Node, parent ?cx.Node, depth int, mut sites []SamlSigSite) {
	if !n.is_element() {
		return
	}
	if saml_el_is(n.element(), saml_ns_ds, 'Signature') {
		if p := parent {
			on_root := depth == 1
			admitted := on_root
				|| (depth == 2 && saml_el_is(p.element(), saml_ns_a, 'Assertion'))
			sites << SamlSigSite{
				sig:      n
				parent:   p
				admitted: admitted
				on_root:  on_root
			}
		}
		return // nothing inside a Signature is a SAML signature site
	}
	for it in n.element().items {
		if it.is_element() {
			saml_collect_sigs(it, n, depth + 1, mut sites)
		}
	}
}

// saml_count_assertions counts the Assertion elements in `n`'s subtree,
// `except` itself excluded.
fn saml_count_assertions(n cx.Node, except cx.Node) int {
	if !n.is_element() {
		return 0
	}
	mut c := 0
	if saml_el_is(n.element(), saml_ns_a, 'Assertion') && !saml_same(n, except) {
		c++
	}
	for it in n.element().items {
		if it.is_element() {
			c += saml_count_assertions(it, except)
		}
	}
	return c
}

fn saml_same(a cx.Node, b cx.Node) bool {
	return voidptr(a.element()) == voidptr(b.element())
}

// ── canonicalize ────────────────────────────────────────────────────────────

fn saml_canonicalize_verb(args []cx.Node) cx.Node {
	xml := saml_arg_str(args[0]) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: canonicalize takes the XML as a string')
	}
	opts := saml_opts(args, 1)
	lim, lim_err := saml_limits(opts)
	if e := lim_err {
		return e
	}
	doc := saml_read(xml, lim) or { return saml_read_refusal(err) }
	mut prefix_list := []string{}
	if pl := saml_opt_str(opts, 'prefix-list') {
		prefix_list = saml_prefix_list(pl)
	}
	if id := saml_opt_str(opts, 'id') {
		matches := saml_by_id(doc.root, id)
		if matches.len == 0 {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: no element carries ID="${id}"')
		}
		if matches.len > 1 {
			return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: ${matches.len} elements carry ID="${id}" — an ID must be unique in the document')
		}
		out := saml_c14n_subtree(&doc, matches[0].element(), prefix_list, unsafe { nil }) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: element not found in its own document')
		}
		return cx.mk_string(out)
	}
	return cx.mk_string(saml_c14n_document(&doc, prefix_list))
}

// saml_by_id — every element whose `ID` attribute (the SAML identifier; no
// other spelling) equals `id`.
fn saml_by_id(root cx.Node, id string) []cx.Node {
	mut out := []cx.Node{}
	saml_collect_ids(root, id, mut out)
	return out
}

// ── keys ────────────────────────────────────────────────────────────────────

// saml_keys flattens the caller's key sequence into verification material:
// [rsa-public-key], [ec-public-key], [jwk], or a [jwks] whose members are
// each tried. Anything else is the caller's fault.
fn saml_keys(n cx.Node) ([]CryptoJwtKey, ?cx.Node) {
	mut items := []cx.Node{}
	if n.is_sequence_node() {
		items = n.sequence_node().items.clone()
	} else if n.is_array_node() {
		items = n.array_items().clone()
	} else if n.is_element()
		&& (n.element_head().name == cx.marker_seq_name || n.element_head().name == cx.marker_arr_name) {
		// a sequence literal reaches a native primitive as its envelope element
		items = n.element().items.clone()
	} else if n.is_element() {
		// a one-member sequence reaches a call as its member: one key
		items = [n]
	} else {
		return []CryptoJwtKey{}, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: keys must be a sequence of crypto public-key elements')
	}
	mut out := []CryptoJwtKey{}
	for it in items {
		if !it.is_element() {
			return []CryptoJwtKey{}, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: a key must be an [rsa-public-key], [ec-public-key], [jwk] or [jwks] element')
		}
		el := it.element()
		match el.name {
			'jwks' {
				for jk in el.items {
					if jk.is_element() && jk.element_head().name == 'jwk' {
						m := crypto_jwt_material(jk) or {
							return []CryptoJwtKey{}, mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: malformed [jwk] in [jwks]')
						}
						out << m
					}
				}
			}
			'jwk' {
				m := crypto_jwt_material(it) or {
					return []CryptoJwtKey{}, mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: malformed [jwk]')
				}
				out << m
			}
			'rsa-public-key' {
				kn, ke := crypto_rsa_key_from(*el) or {
					return []CryptoJwtKey{}, mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-public-key missing n/e')
				}
				out << CryptoJwtKey{
					kty: 'RSA'
					n:   kn
					e:   ke
				}
			}
			'ec-public-key' {
				crv, kx, ky := crypto_ec_key_from(*el) or {
					return []CryptoJwtKey{}, mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ec-public-key missing x/y')
				}
				out << CryptoJwtKey{
					kty: 'EC'
					crv: crv
					x:   kx
					y:   ky
				}
			}
			else {
				return []CryptoJwtKey{}, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [${el.name}] is not a crypto public-key element')
			}
		}
	}
	return out, none
}

// ── algorithms (S-5) ────────────────────────────────────────────────────────

// The two SHA-1 identifiers the per-deployment opt-in unblocks (RULED:
// 1410-a). `dsa-sha1` and `hmac-sha1` stay refused with no opt-in: neither is
// an algorithm this module verifies at all, so there is nothing to opt into.
const saml_alg_rsa_sha1 = 'http://www.w3.org/2000/09/xmldsig#rsa-sha1'
const saml_alg_sha1 = 'http://www.w3.org/2000/09/xmldsig#sha1'

// saml_signature_alg maps a SignatureMethod URI to (family, hash, scheme).
// SHA-1 and anything outside crypto §3.8 is refused.
fn saml_signature_alg(uri string) ?(string, string, string) {
	return match uri {
		'http://www.w3.org/2001/04/xmldsig-more#rsa-sha256' { 'RSA', 'sha256', 'pkcs1-v1_5' }
		'http://www.w3.org/2001/04/xmldsig-more#rsa-sha384' { 'RSA', 'sha384', 'pkcs1-v1_5' }
		'http://www.w3.org/2001/04/xmldsig-more#rsa-sha512' { 'RSA', 'sha512', 'pkcs1-v1_5' }
		'http://www.w3.org/2007/05/xmldsig-more#sha256-rsa-MGF1' { 'RSA', 'sha256', 'pss' }
		'http://www.w3.org/2007/05/xmldsig-more#sha384-rsa-MGF1' { 'RSA', 'sha384', 'pss' }
		'http://www.w3.org/2007/05/xmldsig-more#sha512-rsa-MGF1' { 'RSA', 'sha512', 'pss' }
		'http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha256' { 'EC', 'sha256', '' }
		'http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha384' { 'EC', 'sha384', '' }
		'http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha512' { 'EC', 'sha512', '' }
		else { none }
	}
}

fn saml_digest_alg(uri string) ?string {
	return match uri {
		'http://www.w3.org/2001/04/xmlenc#sha256' { 'sha256' }
		'http://www.w3.org/2001/04/xmldsig-more#sha384' { 'sha384' }
		'http://www.w3.org/2001/04/xmlenc#sha512' { 'sha512' }
		else { none }
	}
}

// saml_signature_alg_opt / saml_digest_alg_opt widen the S-5 tables by
// exactly the two identifiers RULED 1410-a names, and only when THIS
// deployment asked. The underlying tables are untouched, so the default arm
// and every other caller still see a refusal.
fn saml_signature_alg_opt(uri string, allow_sha1 bool) ?(string, string, string) {
	if allow_sha1 && uri == saml_alg_rsa_sha1 {
		return 'RSA', 'sha1', 'pkcs1-v1_5'
	}
	return saml_signature_alg(uri)
}

fn saml_digest_alg_opt(uri string, allow_sha1 bool) ?string {
	if allow_sha1 && uri == saml_alg_sha1 {
		return 'sha1'
	}
	return saml_digest_alg(uri)
}

// saml_sha1_logged writes the loud line for one USE of SHA-1 under
// `opts.allow-sha1` (RULED: 1410-a). It mirrors allow-rsa-1_5
// exactly, down to the channel: this module has no effects (S-6), so the line
// goes to stderr, and it is written at EVERY use rather than once per call —
// an opt-in nobody can see is an opt-in nobody revisits. The document's `ID`
// rides the line so an operator reading a log can say which assertion it was.
fn saml_sha1_logged(doc_id string, what string, uri string) {
	eprintln('saml: opts.allow-sha1 is in force — ${what} `${uri}` on the document ID="${doc_id}", refused by default as a decision (saml.md §6, RULED: 1410-a)')
}

// ── verify (S-3) ────────────────────────────────────────────────────────────

struct SamlSigSite {
	sig      cx.Node
	parent   cx.Node
	admitted bool // child of the document element, or of a top-level Assertion
	on_root  bool // the parent IS the document element
}

// pub: cx-platform/session runs this pipeline in-path for attach-saml
// (session.md §2.2, RULED: 1360-b). Ring 2 cannot reach a private fn.
pub fn saml_verify_verb(args []cx.Node) cx.Node {
	xml := saml_arg_str(args[0]) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: verify takes the XML as a string')
	}
	keys, key_err := saml_keys(args[1])
	if e := key_err {
		return e
	}
	opts := saml_opts(args, 2)
	allow_sha1 := saml_opt_true(opts, 'allow-sha1')
	lim, lim_err := saml_limits(opts)
	if e := lim_err {
		return e
	}
	doc := saml_read(xml, lim) or { return saml_read_refusal(err) }
	root := doc.root
	root_el := root.element()
	root_is_response := saml_el_is(root_el, saml_ns_p, 'Response')
	root_is_assertion := saml_el_is(root_el, saml_ns_a, 'Assertion')
	if !root_is_response && !root_is_assertion {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the document element <${root_el.name}> is neither a SAML 2.0 Response nor an Assertion')
	}
	// ── step 1, continued: @Version (RULED: 1404-a §5). SAML Core §2.3.3
	//    makes it REQUIRED and fixes it at "2.0", so a document element
	//    carrying anything else — or nothing — is not a SAML 2.0 document
	//    however well-formed it is, which is exactly what §7 words 5400 as.
	//    It is checked HERE, before the signature search, because "this is
	//    not a SAML 2.0 document" is a more useful answer than any refusal
	//    about a signature inside one.
	if e := saml_check_version(root_el, 'document element') {
		return e
	}
	// ── XML Encryption is detected BEFORE the signature search (RULED:
	//    1401-a). The shape ADFS and Entra actually send — an unsigned
	//    Response carrying an encrypted, internally-signed assertion — used
	//    to be reported as "no ds:Signature anywhere", which sends the
	//    operator to check an IdP signing configuration that is correct.
	mut dec_keys := []RsaPrivate{}
	if kn := opts['decryption-keys'] {
		ks, derr := saml_decryption_keys(kn)
		if e := derr {
			return e
		}
		dec_keys = ks.clone()
	}
	mut enc_form := ''
	if f := saml_first_encrypted(root) {
		enc_form = f
	}
	if enc_form != '' && dec_keys.len == 0 {
		return mk_err(saml_err_encrypted, 'E_SAML_ENCRYPTED: the document carries a <saml:${enc_form}> and no decryption key was supplied — pass opts.decryption-keys (a sequence of [rsa-private-key …] elements, or private RSA [jwk]s) and verify reads through it (saml.md §4.3)')
	}
	// ── step 1: every VISIBLE signature, with its position ──
	mut sites := []SamlSigSite{}
	saml_collect_sigs(root, ?cx.Node(none), 0, mut sites)
	if sites.len == 0 && enc_form == '' {
		return mk_err(saml_err_sig_missing, 'E_SAML_SIGNATURE_MISSING: no ds:Signature anywhere in the document')
	}
	for s in sites {
		if !s.admitted {
			return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: a ds:Signature under <${s.parent.element_head().name}> is not in an admitted position — a signature is a child of the document element or of a top-level Assertion (saml.md §4.2); this is the shape signature wrapping takes')
		}
	}
	// Verified against the document AS DELIVERED: a signed Response is
	// verified over the CIPHERTEXT it carries, which is the only honest
	// reading and the reason decryption cannot be a separate verb the
	// caller sequences (RULED: 1400-a §1c).
	for s in sites {
		if e := saml_verify_site(&doc, s, keys, allow_sha1) {
			return e
		}
	}
	// ── step 2: decrypt each EncryptedAssertion and splice it where it
	//    stood; step 3 then verifies the signatures that came out with it.
	mut work := doc
	mut fresh := []cx.Node{}
	if enc_form != '' {
		mut run := SamlDecryptRun{
			keys:        dec_keys
			allow_rsa15: saml_opt_true(opts, 'allow-rsa-1_5')
			lim:         lim
			root:        root
		}
		new_root := run.saml_decrypt_form(root, 'EncryptedAssertion', saml_ns_a, 'Assertion')
		if run.failed {
			return run.err
		}
		if run.spliced.len > 0 {
			work = SamlXmlDoc{
				before: doc.before
				root:   new_root
				after:  doc.after
			}
			fresh = run.spliced.clone()
			// ── step 3: the decrypted assertion's OWN signatures. Only
			//    the sites INSIDE what was just spliced are new; the rest
			//    were verified above, over the ciphertext, and re-running
			//    them against the plaintext would (correctly) fail.
			mut all := []SamlSigSite{}
			saml_collect_sigs(work.root, ?cx.Node(none), 0, mut all)
			for s in all {
				mut inside := false
				for f in fresh {
					if saml_subtree_has(f, voidptr(s.sig.element())) {
						inside = true
					}
				}
				if !inside {
					continue
				}
				if !s.admitted {
					return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: a ds:Signature under <${s.parent.element_head().name}> inside a decrypted Assertion is not in an admitted position (saml.md §4.2)')
				}
				if e := saml_verify_site(&work, s, keys, allow_sha1) {
					return e
				}
			}
			sites = all.clone()
		}
	}
	// An unsigned decrypted assertion under an unsigned Response is
	// CXER5401, exactly as a plaintext one is: decryption is not
	// authentication, and an IdP that encrypts still signs. The check is
	// here rather than at the head because before decryption the only
	// honest answer about an encrypted document is "it is encrypted".
	if sites.len == 0 {
		return mk_err(saml_err_sig_missing, 'E_SAML_SIGNATURE_MISSING: no ds:Signature anywhere in the document, inside what was decrypted included — decryption is not authentication')
	}
	wroot := work.root
	// ── the outermost verified element ──
	mut root_signed := false
	mut signed_assertions := []cx.Node{}
	for s in sites {
		if s.on_root {
			root_signed = true
		} else {
			mut dup := false
			for a in signed_assertions {
				if saml_same(a, s.parent) {
					dup = true
				}
			}
			if !dup {
				signed_assertions << s.parent
			}
		}
	}
	mut verified := wroot
	if !root_signed {
		if signed_assertions.len != 1 {
			return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: ${signed_assertions.len} signed Assertions under an unsigned Response — there is no rule that picks one')
		}
		verified = signed_assertions[0]
		// nothing consumable may lie outside the verified subtree: every
		// Assertion in the document minus those inside the verified one
		stray := saml_count_assertions(wroot, verified) - saml_count_assertions(verified,
			verified)
		if stray > 0 {
			return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: ${stray} Assertion(s) outside the verified subtree — content the signature does not cover and no verb will read; an IdP does not send that beside a signed Assertion, an attacker does')
		}
	}
	if enc_form == '' {
		return saml_self_contained(&work, verified)
	}
	// ── step 4: EncryptedID → NameID and EncryptedAttribute → Attribute,
	//    in place. The walk runs over the whole tree rather than only the
	//    verified subtree because §4.2 has already refused any consumable
	//    content outside it, and both forms occur only inside an Assertion.
	//    The replacement is one-for-one, so the verified element's index
	//    path names the same element on the other side of the rebuild.
	mut acc := []int{}
	vpath := saml_path_of(wroot, voidptr(verified.element()), mut acc) or { []int{} }
	mut out := work
	for form, want in {
		'EncryptedID':        'NameID'
		'EncryptedAttribute': 'Attribute'
	} {
		mut run := SamlDecryptRun{
			keys:        dec_keys
			allow_rsa15: saml_opt_true(opts, 'allow-rsa-1_5')
			lim:         lim
			root:        out.root
		}
		next := run.saml_decrypt_form(out.root, form, saml_ns_a, want)
		if run.failed {
			return run.err
		}
		out = SamlXmlDoc{
			before: out.before
			root:   next
			after:  out.after
		}
	}
	final := saml_at_path(out.root, vpath) or {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the verified subtree did not survive decryption — this is a bug in this module, not in the document')
	}
	return saml_self_contained(&out, final)
}

// saml_opt_true reads a boolean opt; absent or non-boolean is false. The
// loud opt-ins (allow-rsa-1_5) are deliberately true-or-nothing: there is no
// spelling of "maybe" for a decision a security review has to be able to
// grep for.
fn saml_opt_true(opts map[string]cx.Node, key string) bool {
	n := opts[key] or { return false }
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return false
}

// saml_verify_site checks one signature end to end; returns the refusal or
// none when it verifies.
fn saml_verify_site(doc &SamlXmlDoc, s SamlSigSite, keys []CryptoJwtKey, allow_sha1 bool) ?cx.Node {
	sig_el := s.sig.element()
	doc_id := saml_attr(doc.root.element(), 'ID') or { '' }
	signed_infos := saml_children(sig_el, saml_ns_ds, 'SignedInfo')
	sig_values := saml_children(sig_el, saml_ns_ds, 'SignatureValue')
	if signed_infos.len != 1 || sig_values.len != 1 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: a ds:Signature carries exactly one SignedInfo and one SignatureValue')
	}
	si := signed_infos[0].element()
	// canonicalization method
	c14n_methods := saml_children(si, saml_ns_ds, 'CanonicalizationMethod')
	if c14n_methods.len != 1 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: SignedInfo carries exactly one CanonicalizationMethod')
	}
	c14n_alg := saml_attr(c14n_methods[0].element(), 'Algorithm') or { '' }
	if c14n_alg != saml_exc_c14n {
		return mk_err(saml_err_transform, 'E_SAML_TRANSFORM_UNSUPPORTED: CanonicalizationMethod `${c14n_alg}` — only exclusive C14N (${saml_exc_c14n}) is accepted (RULED: S-4)')
	}
	si_prefixes := saml_inclusive_prefixes(c14n_methods[0].element())
	// signature method
	sig_methods := saml_children(si, saml_ns_ds, 'SignatureMethod')
	if sig_methods.len != 1 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: SignedInfo carries exactly one SignatureMethod')
	}
	sig_alg := saml_attr(sig_methods[0].element(), 'Algorithm') or { '' }
	family, sig_hash, scheme := saml_signature_alg_opt(sig_alg, allow_sha1) or {
		return mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: SignatureMethod `${sig_alg}` — accepted: rsa-sha256/384/512, sha256/384/512-rsa-MGF1, ecdsa-sha256/384/512; SHA-1 is refused as a decision, and `${saml_alg_rsa_sha1}` is available only under opts.allow-sha1 for THIS deployment (RULED: S-5, 1410-a)')
	}
	if sig_hash == 'sha1' {
		saml_sha1_logged(doc_id, 'SignatureMethod', sig_alg)
	}
	// exactly one reference
	refs := saml_children(si, saml_ns_ds, 'Reference')
	if refs.len != 1 {
		return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: SignedInfo carries ${refs.len} References — a SAML signature has exactly one')
	}
	ref := refs[0].element()
	// transforms: exactly enveloped-signature then exclusive C14N
	transforms_els := saml_children(ref, saml_ns_ds, 'Transforms')
	if transforms_els.len != 1 {
		return mk_err(saml_err_transform, 'E_SAML_TRANSFORM_UNSUPPORTED: the Reference names no Transforms — the digest would be over inclusive C14N by XML-DSig default, which is refused (RULED: S-4)')
	}
	transforms := saml_children(transforms_els[0].element(), saml_ns_ds, 'Transform')
	if transforms.len != 2 {
		return mk_err(saml_err_transform, 'E_SAML_TRANSFORM_UNSUPPORTED: ${transforms.len} transforms — exactly enveloped-signature followed by exclusive C14N is accepted (RULED: S-4)')
	}
	t0 := saml_attr(transforms[0].element(), 'Algorithm') or { '' }
	t1 := saml_attr(transforms[1].element(), 'Algorithm') or { '' }
	if t0 != saml_enveloped || t1 != saml_exc_c14n {
		return mk_err(saml_err_transform, 'E_SAML_TRANSFORM_UNSUPPORTED: transforms `${t0}` then `${t1}` — exactly enveloped-signature followed by exclusive C14N is accepted; inclusive C14N, XPath and XSLT are refused loudly (RULED: S-4)')
	}
	ref_prefixes := saml_inclusive_prefixes(transforms[1].element())
	// digest method
	dm := saml_children(ref, saml_ns_ds, 'DigestMethod')
	if dm.len != 1 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: Reference carries exactly one DigestMethod')
	}
	dig_uri := saml_attr(dm[0].element(), 'Algorithm') or { '' }
	dig_hash := saml_digest_alg_opt(dig_uri, allow_sha1) or {
		return mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: DigestMethod `${dig_uri}` — accepted: SHA-256, SHA-384, SHA-512; SHA-1 is refused as a decision, and `${saml_alg_sha1}` is available only under opts.allow-sha1 for THIS deployment (RULED: S-5, 1410-a)')
	}
	if dig_hash == 'sha1' {
		saml_sha1_logged(doc_id, 'DigestMethod', dig_uri)
	}
	dv := saml_children(ref, saml_ns_ds, 'DigestValue')
	if dv.len != 1 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: Reference carries exactly one DigestValue')
	}
	expected_digest := saml_b64(saml_text_of(dv[0].element())) or {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: DigestValue is not base64')
	}
	// the reference resolves to exactly one element: the signature's parent
	uri := saml_attr(ref, 'URI') or {
		return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: Reference carries no URI')
	}
	mut target := cx.Node{}
	if uri == '' {
		target = doc.root
	} else if uri.starts_with('#') {
		id := uri[1..]
		matches := saml_by_id(doc.root, id)
		if matches.len == 0 {
			return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: Reference URI="${uri}" resolves to no element')
		}
		if matches.len > 1 {
			return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: Reference URI="${uri}" resolves to ${matches.len} elements — ID is duplicated (the wrapping class proper)')
		}
		target = matches[0]
	} else {
		return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: Reference URI="${uri}" — only a same-document `#ID` reference (or the empty URI) is admitted')
	}
	if !saml_same(target, s.parent) {
		return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: Reference URI="${uri}" names <${target.element_head().name} ID=…>, which is not the element the signature is enveloped in (<${s.parent.element_head().name}>) — the verified node would not be the consumed node (RULED: S-3)')
	}
	// digest over the enveloped, canonicalized parent
	canon := saml_c14n_subtree(doc, target.element(), ref_prefixes, voidptr(sig_el)) or {
		return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: referenced element not reachable from the document element')
	}
	actual := saml_digest(dig_hash, canon.bytes())
	if !saml_ct_equal(actual, expected_digest) {
		return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: DigestValue does not match the canonical <${target.element_head().name}> — the content the reference names is not the content that was signed')
	}
	// signature over the canonical SignedInfo
	si_canon := saml_c14n_subtree(doc, si, si_prefixes, unsafe { nil }) or {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: SignedInfo not reachable from the document element')
	}
	sig_bytes := saml_b64(saml_text_of(sig_values[0].element())) or {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: SignatureValue is not base64')
	}
	mut tried := 0
	for k in keys {
		if k.kty != family {
			continue
		}
		tried++
		ok := if family == 'RSA' {
			if sig_hash == 'sha1' {
				// the ONE SHA-1 signature path, reached only under the
				// per-deployment opt-in above (RULED: 1410-a)
				!is_err_value(crypto_rsa_verify_sha1_opt_in(k.n, k.e, si_canon.bytes(),
					sig_bytes))
			} else {
				!is_err_value(crypto_rsa_verify(k.n, k.e, si_canon.bytes(), sig_bytes,
					sig_hash, scheme))
			}
		} else {
			!is_err_value(crypto_ecdsa_verify(k.x, k.y, si_canon.bytes(), sig_bytes, k.crv,
				sig_hash))
		}
		if ok {
			return none
		}
	}
	if tried == 0 {
		return mk_err(saml_err_sig_invalid, 'E_SAML_SIGNATURE_INVALID: SignatureMethod `${sig_alg}` needs a ${family} key and none of the ${keys.len} supplied key(s) is one${saml_rotation_hint(sig_el, keys)}')
	}
	return mk_err(saml_err_sig_invalid, 'E_SAML_SIGNATURE_INVALID: the signature over <${s.parent.element_head().name}> does not verify under any of the ${tried} supplied ${family} key(s)${saml_rotation_hint(sig_el, keys)}')
}

// ── the rotation diagnostic: KeyInfo, read for the MESSAGE and nothing
//    else (#1410 item 3) ─────────────────────────────────────────────────────
//
// `KeyInfo` is still never consulted for key SELECTION — §9 is unchanged and
// the keys that count are the ones the deployment configured. What changed is
// the diagnostic: CXER5402 is "usually a rotation" (§4.3), and an operator who
// is told only "none of your 1 key worked" has to diff certificates by hand,
// during an outage, because a rotation logs everyone out. So the refusal now
// also says WHICH key the document pointed at and WHICH keys were supplied.
//
// Nothing here can change the outcome: it runs only on the refusal path, it
// reads no key material into `keys`, and a `KeyInfo` that is absent, malformed
// or hostile simply contributes nothing to the sentence.
//
// Certificates are named by SHA-256 FINGERPRINT and serial rather than by
// subject: rendering an X.501 Name needs RDN/DirectoryString decoding this
// tree does not have (crypto_x509.v walks to SubjectPublicKeyInfo and stops),
// and a fingerprint is what an operator compares anyway — `openssl x509
// -noout -fingerprint -sha256 -serial` prints exactly these two. The
// `thumbprint` beside them is the RFC 7638 JWK thumbprint of the key INSIDE
// the certificate, which is directly comparable with the supplied keys'.
fn saml_rotation_hint(sig_el &cx.Element, keys []CryptoJwtKey) string {
	mut doc_side := []string{}
	for ki in saml_children(sig_el, saml_ns_ds, 'KeyInfo') {
		kie := ki.element()
		for kn in saml_children(kie, saml_ns_ds, 'KeyName') {
			doc_side << 'KeyName=`${saml_text_of(kn.element())}`'
		}
		for xd in saml_children(kie, saml_ns_ds, 'X509Data') {
			xde := xd.element()
			for cert in saml_children(xde, saml_ns_ds, 'X509Certificate') {
				doc_side << saml_cert_hint(saml_text_of(cert.element()))
			}
			for isr in saml_children(xde, saml_ns_ds, 'X509IssuerSerial') {
				ie := isr.element()
				mut issuer := ''
				mut serial := ''
				for n in saml_children(ie, saml_ns_ds, 'X509IssuerName') {
					issuer = saml_text_of(n.element())
				}
				for n in saml_children(ie, saml_ns_ds, 'X509SerialNumber') {
					serial = saml_text_of(n.element())
				}
				doc_side << 'X509IssuerSerial issuer=`${issuer}` serial=${serial}'
			}
		}
	}
	mut ours := []string{}
	for k in keys {
		ours << saml_key_thumbprint(k)
	}
	supplied := if ours.len == 0 {
		'; no keys were supplied'
	} else {
		'; supplied key thumbprints (RFC 7638): ${ours.join(', ')}'
	}
	if doc_side.len == 0 {
		return '${supplied}. The document carries no ds:KeyInfo, so it does not say which key the IdP used'
	}
	return '${supplied}. The document\'s ds:KeyInfo names ${doc_side.join('; ')} — read for THIS MESSAGE only, never for key selection (saml.md §9)'
}

// saml_cert_hint names one ds:X509Certificate the way an operator can check
// it. A body that does not decode or does not parse says so rather than
// vanishing: a dropped hint is the silence this diagnostic exists to end.
fn saml_cert_hint(body string) string {
	der := saml_b64(body) or {
		return 'an X509Certificate whose body is not base64'
	}
	fp := saml_hex(saml_digest('sha256', der))
	serial := saml_cert_serial_hex(der) or { '?' }
	key_el := crypto_spki_key_element(der)
	if is_err_value(key_el) {
		return 'X509Certificate sha256=${fp} serial=${serial} (its SubjectPublicKeyInfo does not parse)'
	}
	mut tp := '?'
	if key_el.is_element() {
		if k := saml_key_of_element(key_el) {
			tp = saml_key_thumbprint(k)
		}
	}
	return 'X509Certificate sha256=${fp} serial=${serial} thumbprint=${tp}'
}

// saml_cert_serial_hex reads tbsCertificate.serialNumber — the first INTEGER
// after the optional `[0] EXPLICIT Version` — as uppercase hex, which is the
// form `openssl x509 -serial` prints.
fn saml_cert_serial_hex(der []u8) ?string {
	cert := crypto_der_read(der, 0)?
	if cert.tag != der_tag_sequence {
		return none
	}
	tbs := crypto_der_read(der, cert.start)?
	if tbs.tag != der_tag_sequence {
		return none
	}
	mut fld := crypto_der_read(der, tbs.start)?
	if fld.tag == 0xA0 {
		fld = crypto_der_read(der, fld.next)?
	}
	if fld.tag != der_tag_integer || fld.end <= fld.start {
		return none
	}
	return saml_hex(der[fld.start..fld.end])
}

// saml_key_of_element turns a crypto public-key ELEMENT into the material the
// thumbprint is computed over. It is deliberately narrow: this is diagnostic
// plumbing, not a second key reader.
fn saml_key_of_element(n cx.Node) ?CryptoJwtKey {
	el := n.element()
	match el.name {
		'rsa-public-key' {
			kn, ke := crypto_rsa_key_from(*el)?
			return CryptoJwtKey{
				kty: 'RSA'
				n:   kn
				e:   ke
			}
		}
		'ec-public-key' {
			crv, kx, ky := crypto_ec_key_from(*el)?
			return CryptoJwtKey{
				kty: 'EC'
				crv: crv
				x:   kx
				y:   ky
			}
		}
		else {
			return none
		}
	}
}

// saml_key_thumbprint is the RFC 7638 JWK thumbprint: SHA-256 over the JWK
// with only the required members, lexicographic, no whitespace, base64url
// unpadded. It is the one name for a public key that an operator can compute
// from the JWKS they configured and from the certificate the IdP sent.
fn saml_key_thumbprint(k CryptoJwtKey) string {
	json := match k.kty {
		'RSA' {
			'{"e":"${crypto_b64url_nopad(k.e)}","kty":"RSA","n":"${crypto_b64url_nopad(k.n)}"}'
		}
		'EC' {
			'{"crv":"${k.crv}","kty":"EC","x":"${crypto_b64url_nopad(k.x)}","y":"${crypto_b64url_nopad(k.y)}"}'
		}
		else {
			''
		}
	}
	if json == '' {
		return '?'
	}
	return crypto_b64url_nopad(saml_digest('sha256', json.bytes()))
}

fn saml_hex(b []u8) string {
	mut sb := []u8{cap: b.len * 2}
	digits := '0123456789ABCDEF'
	for x in b {
		sb << digits[x >> 4]
		sb << digits[x & 0x0F]
	}
	return sb.bytestr()
}

// saml_inclusive_prefixes reads an InclusiveNamespaces PrefixList child of a
// CanonicalizationMethod or Transform element (any prefix on the child).
fn saml_inclusive_prefixes(el &cx.Element) []string {
	for it in el.items {
		if it.is_element() && saml_el_is(it.element(), saml_exc_c14n, 'InclusiveNamespaces') {
			if pl := saml_attr(it.element(), 'PrefixList') {
				return saml_prefix_list(pl)
			}
		}
	}
	return []string{}
}

// ── assertion (§4.4) ────────────────────────────────────────────────────────

// pub: cx-platform/session runs this pipeline in-path for attach-saml
// (session.md §2.2, RULED: 1360-b). Ring 2 cannot reach a private fn.
pub fn saml_assertion_verb(args []cx.Node) cx.Node {
	v := args[0]
	if !v.is_element() {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: assertion takes the element verify returned')
	}
	opts := saml_opts(args, 1)
	el := v.element()
	if saml_el_is(el, saml_ns_a, 'Assertion') {
		// THE SIGNED-ASSERTION-ONLY SHAPE (RULED: 1397-a). `verify` returned
		// an Assertion, so either the document was one or the Response around
		// it was unsigned — and an unsigned Response is data no verb here
		// reads. Every envelope option below is therefore unreachable. Two of
		// them survive that: `issuer` is checked against the Assertion's own
		// signed Issuer by `validate`, and `in-response-to` against the signed
		// SubjectConfirmationData. `destination` does not: Destination exists
		// ONLY on the Response. Lenient, it is silently ignored — which is
		// exactly the defect #1397 measured, because a deployment that
		// configured a Destination check believes it has one.
		if saml_opt_true(opts, 'strict') {
			if want := saml_opt_str(opts, 'destination') {
				return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.destination `${want}` cannot be honoured — Destination lives only on the <samlp:Response>, and the verified element is the <saml:Assertion>, so the Response (if any) is unsigned and no verb reads it. Have the IdP sign the Response, or drop the key knowingly (saml.md §2.3)')
			}
		}
		if e := saml_check_version(el, 'Assertion') {
			return e
		}
		return v
	}
	if !saml_el_is(el, saml_ns_p, 'Response') {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: <${el.name}> is neither a SAML Response nor an Assertion — pass what verify returned')
	}
	// the envelope
	statuses := saml_children(el, saml_ns_p, 'Status')
	if statuses.len != 1 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: a Response carries exactly one Status')
	}
	codes := saml_children(statuses[0].element(), saml_ns_p, 'StatusCode')
	if codes.len != 1 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: Status carries exactly one StatusCode')
	}
	status_code := saml_attr(codes[0].element(), 'Value') or { '' }
	if status_code != saml_status_success {
		mut msg := ''
		for m in saml_children(statuses[0].element(), saml_ns_p, 'StatusMessage') {
			msg = saml_text_of(m.element())
		}
		mut sub := ''
		for c in saml_children(codes[0].element(), saml_ns_p, 'StatusCode') {
			sub = saml_attr(c.element(), 'Value') or { '' }
		}
		mut detail := status_code
		if sub != '' {
			detail += ' / ' + sub
		}
		if msg != '' {
			detail += ' — ' + msg
		}
		return mk_err(saml_err_status, 'E_SAML_STATUS: the IdP answered ${detail}')
	}
	if want := saml_opt_str(opts, 'issuer') {
		got := saml_issuer(el)
		if got != want {
			return mk_err(saml_err_issuer, 'E_SAML_ISSUER_MISMATCH: Response Issuer is `${got}`, expected `${want}`')
		}
	}
	if want := saml_opt_str(opts, 'in-response-to') {
		got := saml_attr(el, 'InResponseTo') or { '' }
		if got != want {
			return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: Response InResponseTo is `${got}`, expected `${want}`')
		}
	}
	if want := saml_opt_str(opts, 'destination') {
		got := saml_attr(el, 'Destination') or { '' }
		if got != want {
			return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: Response Destination is `${got}`, expected `${want}`')
		}
	}
	assertions := saml_children(el, saml_ns_a, 'Assertion')
	if assertions.len == 0 {
		if saml_children(el, saml_ns_a, 'EncryptedAssertion').len > 0 {
			// Unreachable from a value `verify` produced — verify refuses or
			// decrypts first (§4.3). Kept as the honest answer for a value
			// that came from somewhere else.
			return mk_err(saml_err_encrypted, 'E_SAML_ENCRYPTED: the Response carries an EncryptedAssertion that was never decrypted — this value did not come from `verify` with opts.decryption-keys (saml.md §4.3)')
		}
		return mk_err(saml_err_sig_missing, 'E_SAML_SIGNATURE_MISSING: the verified Response carries no Assertion')
	}
	if assertions.len > 1 {
		return mk_err(saml_err_reference, 'E_SAML_REFERENCE_INVALID: the verified Response carries ${assertions.len} Assertions — picking one is how the wrong one gets consumed')
	}
	// The Assertion's OWN @Version (RULED: 1404-a §5). The Response's was
	// read by `verify`; this is the element every verb after this one
	// consumes, and a SAML 1.1 assertion read by SAML 2.0 rules is not a
	// version mismatch to tolerate — it is a different format.
	if e := saml_check_version(assertions[0].element(), 'Assertion') {
		return e
	}
	return assertions[0]
}

// saml_check_version answers the CXER5400 an element whose `@Version` is
// absent or is not "2.0" earns (RULED: 1404-a §5). `where` names the place
// the caller is standing, because "the document element" and "the Assertion
// inside it" are different integration problems: the first is an endpoint
// wired to a SAML 1.1 identity provider, the second is a document mixing
// versions, which no honest identity provider emits.
fn saml_check_version(el &cx.Element, where string) ?cx.Node {
	got := saml_attr(el, 'Version') or {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the ${where} <${el.name}> carries no Version attribute — SAML Core §2.3.3 makes it required and fixes it at "${saml_version_2_0}", so this is well-formed XML that is not a SAML 2.0 document')
	}
	if got != saml_version_2_0 {
		return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the ${where} <${el.name}> carries Version="${got}" — this module reads SAML ${saml_version_2_0} and no other version (SAML Core §2.3.3); a different version is a different document format with different processing rules')
	}
	return none
}

fn saml_issuer(el &cx.Element) string {
	for it in saml_children(el, saml_ns_a, 'Issuer') {
		return saml_text_of(it.element())
	}
	return ''
}

// ── validate (§4.5) ─────────────────────────────────────────────────────────

// pub: cx-platform/session runs this pipeline in-path for attach-saml
// (session.md §2.2, RULED: 1360-b). Ring 2 cannot reach a private fn.
pub fn saml_validate_verb(args []cx.Node) cx.Node {
	v := args[0]
	if !v.is_element() || !saml_el_is(v.element(), saml_ns_a, 'Assertion') {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: validate takes the Assertion that `assertion` returned')
	}
	opts := saml_opts(args, 1)
	el := v.element()
	now_node := opts['now'] or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: validate requires opts.now (a datetime) — a pure module does not read the clock')
	}
	now_dt := decode_datetime(now_node) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.now must be a datetime')
	}
	now := now_dt.instant_ns()
	leeway := crypto_jwt_leeway_secs(opts) * ns_per_s
	// ── strict (RULED: 1397-a) ──────────────────────────────────────────
	// OPTS-GATED, never a new default: a caller composing SAML outside a
	// login surface reads exactly what it read before. `session:attach-saml`
	// always sets it, because a login has no honest use for lenient — see
	// session.md §2.2. What it adds is refusals on ABSENCE: the lenient
	// reading checks what the document happens to carry, so an assertion
	// that carries nothing passes every check there is.
	strict := saml_opt_true(opts, 'strict')
	idp_initiated := saml_opt_true(opts, 'idp-initiated')
	if want := saml_opt_str(opts, 'issuer') {
		got := saml_issuer(el)
		if got != want {
			return mk_err(saml_err_issuer, 'E_SAML_ISSUER_MISMATCH: Assertion Issuer is `${got}`, expected `${want}`')
		}
	}
	// Conditions
	mut expiry_seen := false
	for c in saml_children(el, saml_ns_a, 'Conditions') {
		cel := c.element()
		// ── SAML Core §2.5.1.1 rule 3 (RULED: 1404-a §1) ──────────────
		// "If an element is encountered that is not understood, then the
		// validity of the assertion cannot be determined and is considered
		// to be Indeterminate" — and "an assertion that is determined to be
		// Invalid or Indeterminate MUST be rejected by a relying party".
		// This runs BEFORE the windows and the audience, because a
		// condition nobody evaluated makes every other answer meaningless:
		// accepting an assertion on the terms we happen to understand is
		// accepting it on terms the issuer did not set. An abstract
		// <Condition xsi:type=…> is unrecognized by construction; there is
		// no arm here that reads a type and decides it is harmless.
		for a in cel.attrs {
			if a.name == 'xmlns' || a.name.starts_with('xmlns:') {
				continue // a namespace declaration is not a condition
			}
			if a.name !in saml_conditions_attrs {
				return mk_err(saml_err_conditions, 'E_SAML_CONDITIONS: <${cel.name}> carries the attribute `${a.name}`, which this service provider does not evaluate — SAML Core §2.5.1.1 rule 3 makes a condition we do not understand Indeterminate, and an Indeterminate assertion MUST be rejected. Conditions carries NotBefore and NotOnOrAfter and nothing else (saml.md §4.5)')
			}
		}
		for it in cel.items {
			if !it.is_element() {
				continue
			}
			ce := it.element()
			if saml_el_ns(ce) != saml_ns_a || saml_el_local(ce) !in saml_conditions_children {
				return mk_err(saml_err_conditions, 'E_SAML_CONDITIONS: <${ce.name}> is a condition this service provider does not evaluate — SAML Core §2.5.1.1 rule 3 makes an assertion carrying one Indeterminate, and an Indeterminate assertion MUST be rejected. The conditions this module reads are ${saml_conditions_children.join(', ')} (saml.md §4.5)')
			}
		}
		if nb := saml_attr(cel, 'NotBefore') {
			t := saml_instant(nb) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: Conditions NotBefore `${nb}` is not an xs:dateTime')
			}
			if now + leeway < t {
				return mk_err(saml_err_conditions, 'E_SAML_CONDITIONS: not yet valid — NotBefore ${nb}')
			}
		}
		if na := saml_attr(cel, 'NotOnOrAfter') {
			expiry_seen = true
			t := saml_instant(na) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: Conditions NotOnOrAfter `${na}` is not an xs:dateTime')
			}
			if now - leeway >= t {
				return mk_err(saml_err_conditions, 'E_SAML_CONDITIONS: expired — NotOnOrAfter ${na}')
			}
		}
		restrictions := saml_children(cel, saml_ns_a, 'AudienceRestriction')
		if restrictions.len > 0 {
			want := saml_opt_str(opts, 'audience') or {
				return mk_err(saml_err_conditions, 'E_SAML_CONDITIONS: the assertion carries an AudienceRestriction and opts.audience was not supplied — an audience the caller did not name is an audience the caller did not check')
			}
			for r in restrictions {
				mut hit := false
				mut seen := []string{}
				for a in saml_children(r.element(), saml_ns_a, 'Audience') {
					t := saml_text_of(a.element())
					seen << t
					if t == want {
						hit = true
					}
				}
				if !hit {
					return mk_err(saml_err_conditions, 'E_SAML_CONDITIONS: AudienceRestriction (${seen.join(', ')}) does not include `${want}`')
				}
			}
		}
	}
	// An assertion with no Conditions/@NotOnOrAfter never expires, so the
	// bearer credential it carries never expires either — and the lenient
	// reading, which checks the window the document names, has no window to
	// check and passes. Under strict the ABSENCE is the refusal (RULED:
	// 1397-a). It is also what makes `claims` always carry an `exp` on the
	// login path, so session's own expiry logic always has its input.
	if strict && !expiry_seen {
		return mk_err(saml_err_conditions, 'E_SAML_CONDITIONS: the assertion carries no Conditions/@NotOnOrAfter — an assertion that never expires is a bearer credential that never expires (saml.md §2.3)')
	}
	// Subject confirmation — bearer, and its data
	subjects := saml_children(el, saml_ns_a, 'Subject')
	if subjects.len != 1 {
		return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: the assertion carries ${subjects.len} Subject elements')
	}
	confirmations := saml_children(subjects[0].element(), saml_ns_a, 'SubjectConfirmation')
	mut bearer_seen := false
	mut other_method := ''
	mut first_refusal := ?cx.Node(none)
	for sc in confirmations {
		method := saml_attr(sc.element(), 'Method') or { '' }
		if method != saml_cm_bearer {
			other_method = method
			continue
		}
		bearer_seen = true
		if e := saml_check_confirmation(sc.element(), opts, now, leeway, strict, idp_initiated) {
			if first_refusal == none {
				first_refusal = e
			}
			continue
		}
		return v // one satisfied bearer confirmation is enough
	}
	if !bearer_seen {
		if other_method != '' {
			return mk_err(saml_err_unsupported, 'E_SAML_UNSUPPORTED: SubjectConfirmation Method `${other_method}` — only bearer is read (holder-of-key and sender-vouches are declined, saml.md §1.1)')
		}
		return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: the assertion carries no bearer SubjectConfirmation')
	}
	if e := first_refusal {
		return e
	}
	return v
}

fn saml_check_confirmation(sc &cx.Element, opts map[string]cx.Node, now i64, leeway i64, strict bool, idp_initiated bool) ?cx.Node {
	datas := saml_children(sc, saml_ns_a, 'SubjectConfirmationData')
	// Zero data children is zero checks, and the loop below then reports a
	// SATISFIED confirmation — which is how a bearer assertion naming no
	// recipient, no window and no request at all was accepted (RULED:
	// 1397-a). Under strict there is nothing here to be satisfied by.
	if strict && datas.len == 0 {
		return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: the bearer SubjectConfirmation carries no SubjectConfirmationData — there is no Recipient, no window and no request binding to check (saml.md §2.3)')
	}
	for d in datas {
		del := d.element()
		if na := saml_attr(del, 'NotOnOrAfter') {
			t := saml_instant(na) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: SubjectConfirmationData NotOnOrAfter `${na}` is not an xs:dateTime')
			}
			if now - leeway >= t {
				return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: SubjectConfirmationData expired — NotOnOrAfter ${na}')
			}
		}
		if nb := saml_attr(del, 'NotBefore') {
			t := saml_instant(nb) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: SubjectConfirmationData NotBefore `${nb}` is not an xs:dateTime')
			}
			if now + leeway < t {
				return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: SubjectConfirmationData not yet valid — NotBefore ${nb}')
			}
		}
		// An assertion that names no service provider is an assertion ANY
		// service provider can be made to accept; the lenient reading only
		// compares a Recipient the document happens to carry (RULED: 1397-a).
		if strict {
			rec := saml_attr(del, 'Recipient') or { '' }
			if rec == '' {
				return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: SubjectConfirmationData carries no Recipient — an assertion that names no service provider is one any service provider can be made to accept (saml.md §2.3)')
			}
		}
		// `idp-initiated` is the deployment saying there was no AuthnRequest.
		// A confirmation that answers one either belongs to somebody else's
		// login or the deployment is mis-declared; an unsolicited response
		// must not answer a request (RULED: 1397-a).
		if strict && idp_initiated {
			if ir := saml_attr(del, 'InResponseTo') {
				return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: opts.idp-initiated declares there was no AuthnRequest, and SubjectConfirmationData answers `${ir}` — an unsolicited response must not answer a request (saml.md §2.3)')
			}
		}
		if want := saml_opt_str(opts, 'recipient') {
			got := saml_attr(del, 'Recipient') or { '' }
			if got != want {
				return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: SubjectConfirmationData Recipient is `${got}`, expected `${want}`')
			}
		}
		if want := saml_opt_str(opts, 'in-response-to') {
			got := saml_attr(del, 'InResponseTo') or { '' }
			if got != want {
				return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: SubjectConfirmationData InResponseTo is `${got}`, expected `${want}`')
			}
		}
	}
	return none
}

// saml_instant parses an xs:dateTime into instant nanoseconds.
fn saml_instant(s string) ?i64 {
	dt := parse_datetime_iso(s) or { return none }
	return dt.instant_ns()
}

// ── attributes / name-id (§3) ───────────────────────────────────────────────

fn saml_attributes_verb(args []cx.Node) cx.Node {
	v := args[0]
	if !v.is_element() || !saml_el_is(v.element(), saml_ns_a, 'Assertion') {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: attributes takes the Assertion that `assertion` returned')
	}
	values, order := saml_attribute_values(v.element()) or {
		return mk_err(saml_err_malformed, err.msg())
	}
	mut entries := []cx.MapEntry{cap: order.len}
	for name in order {
		entries << cx.mk_entry(name, cx.mk_sequence_node(cx.SequenceNode{
			items: values[name] or { []cx.Node{} }
		}))
	}
	return cx.mk_map(entries)
}

fn saml_name_id_verb(args []cx.Node) cx.Node {
	v := args[0]
	if !v.is_element() || !saml_el_is(v.element(), saml_ns_a, 'Assertion') {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: name-id takes the Assertion that `assertion` returned')
	}
	subjects := saml_children(v.element(), saml_ns_a, 'Subject')
	if subjects.len != 1 {
		return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: the assertion carries ${subjects.len} Subject elements')
	}
	ids := saml_children(subjects[0].element(), saml_ns_a, 'NameID')
	if ids.len == 0 {
		if saml_children(subjects[0].element(), saml_ns_a, 'EncryptedID').len > 0 {
			// As above: `verify` decrypts an EncryptedID inside the verified
			// subtree, so reaching this means the assertion came from
			// somewhere other than `verify`.
			return mk_err(saml_err_encrypted, 'E_SAML_ENCRYPTED: the Subject carries an EncryptedID that was never decrypted — this value did not come from `verify` with opts.decryption-keys (saml.md §4.3)')
		}
		return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: the Subject carries no NameID')
	}
	if ids.len > 1 {
		return mk_err(saml_err_subject, 'E_SAML_SUBJECT_INVALID: the Subject carries ${ids.len} NameID elements')
	}
	nid := ids[0].element()
	mut keys := ['value', 'format']
	mut vals := [cx.mk_string(saml_text_of(nid)),
		cx.mk_string(saml_attr(nid, 'Format') or { saml_nameid_unspecified })]
	pairs := [['NameQualifier', 'name-qualifier'], ['SPNameQualifier', 'sp-name-qualifier'],
		['SPProvidedID', 'sp-provided-id']]
	for p in pairs {
		if x := saml_attr(nid, p[0]) {
			keys << p[1]
			vals << cx.mk_string(x)
		}
	}
	return oidc_map(keys, vals)
}

// ── claims (§4.6) ──────────────────────────────────────────────────
//
// saml_claims_verb projects a VERIFIED assertion onto the very [claims …]
// value crypto:jwt-verify yields (crypto.md §3.10). Like `attributes` and
// `name-id` it PROJECTS and does not verify — the caller has already put
// the document through `verify` (saml.md §4.4), and the fail-closed
// property lives in session's attach-saml.
//
// The shape cannot drift from the JWT one, because this builds the
// claim-set map and hands it to crypto_build_claims — the same function
// crypto:jwt-verify calls. That also settles the typing: exp/nbf/iat are
// NumericDate INTEGERS (epoch seconds), not xs:dateTime strings, because
// that is what the JWT shape carries and what session_claims_exp reads.
// A SAML xs:dateTime is converted here, at the boundary.
//
// Consequence worth stating: crypto_build_claims lifts a registered claim
// to an ATTRIBUTE only through crypto_jstr, which answers none for a
// sequence. So a multi-valued value — `groups`, or an `aud` with two
// Audience children — lives only in the [payload] child and is read back
// by crypto:claim. That is inherited from the JWT shape, not invented
// here, and session_claim_str already reads attribute-first with a
// payload fallback.
pub fn saml_claims_verb(args []cx.Node) cx.Node {
	v := args[0]
	if !v.is_element() || !saml_el_is(v.element(), saml_ns_a, 'Assertion') {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: claims takes the Assertion that `assertion` returned')
	}
	el := v.element()
	opts := saml_opts(args, 1)

	mut keys := []string{}
	mut vals := []cx.Node{}

	// iss — Issuer
	iss := saml_issuer(el)
	if iss != '' {
		keys << 'iss'
		vals << cx.mk_string(iss)
	}
	// sub — Subject/NameID. Delegated to name-id so the Subject/NameID
	// refusals are stated ONCE (0 or >1 Subject, 0 or >1 NameID, an
	// EncryptedID) instead of restated and drifting.
	nid := saml_name_id_verb([v])
	if is_err_value(nid) {
		return nid
	}
	if nv := nid.map_get('value') {
		keys << 'sub'
		vals << nv
	}
	// aud — AudienceRestriction/Audience. One → the scalar; several → a
	// sequence, exactly as a JWT `aud` array is carried.
	mut auds := []cx.Node{}
	for c in saml_children(el, saml_ns_a, 'Conditions') {
		for r in saml_children(c.element(), saml_ns_a, 'AudienceRestriction') {
			for a in saml_children(r.element(), saml_ns_a, 'Audience') {
				auds << cx.mk_string(saml_text_of(a.element()))
			}
		}
	}
	if auds.len == 1 {
		keys << 'aud'
		vals << auds[0]
	} else if auds.len > 1 {
		keys << 'aud'
		vals << cx.mk_sequence_node(cx.SequenceNode{ items: auds })
	}
	// The AuthnStatement, read here so `exp` below can be bounded by it
	// (RULED: 1404-a §4). SAML admits several statements and the Web SSO
	// profile sends one; the first is the authentication this login is.
	mut session_exp := i64(0)
	mut has_session_exp := false
	mut auth_time := i64(0)
	mut has_auth_time := false
	mut acr := ''
	for st in saml_children(el, saml_ns_a, 'AuthnStatement') {
		sel := st.element()
		if sna := saml_attr(sel, 'SessionNotOnOrAfter') {
			session_exp = saml_instant(sna) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: AuthnStatement SessionNotOnOrAfter `${sna}` is not an xs:dateTime')
			}
			has_session_exp = true
		}
		if ai := saml_attr(sel, 'AuthnInstant') {
			auth_time = saml_instant(ai) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: AuthnStatement AuthnInstant `${ai}` is not an xs:dateTime')
			}
			has_auth_time = true
		}
		for ctx in saml_children(sel, saml_ns_a, 'AuthnContext') {
			for r in saml_children(ctx.element(), saml_ns_a, 'AuthnContextClassRef') {
				acr = saml_text_of(r.element())
			}
		}
		break
	}
	// exp / nbf — Conditions/@NotOnOrAfter, Conditions/@NotBefore, with
	// `exp` taking the EARLIER of the assertion's own bound and the IdP's
	// own session bound (RULED: 1404-a §4). JWT `exp` is exactly "do not
	// accept on or after", and `session` derives a session's expiry from
	// it — so a SessionNotOnOrAfter the identity provider set is enforced
	// here, at the projection, with no new session code at all. It is a
	// MINIMUM and never a replacement: a session bound that ran PAST the
	// Conditions window would extend a credential `validate` already
	// refuses on that window.
	mut exp := i64(0)
	mut has_exp := false
	mut cond_nbf := i64(0)
	mut has_nbf := false
	mut one_time_use := false
	for c in saml_children(el, saml_ns_a, 'Conditions') {
		cel := c.element()
		if na := saml_attr(cel, 'NotOnOrAfter') {
			exp = saml_instant(na) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: Conditions NotOnOrAfter `${na}` is not an xs:dateTime')
			}
			has_exp = true
		}
		if nb := saml_attr(cel, 'NotBefore') {
			cond_nbf = saml_instant(nb) or {
				return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: Conditions NotBefore `${nb}` is not an xs:dateTime')
			}
			has_nbf = true
		}
		one_time_use = saml_children(cel, saml_ns_a, 'OneTimeUse').len > 0
		break // §2: one Conditions; a second is not read
	}
	if has_session_exp && (!has_exp || session_exp < exp) {
		exp = session_exp
		has_exp = true
	}
	if has_exp {
		keys << 'exp'
		vals << cx.mk_int(exp / ns_per_s)
	}
	if has_nbf {
		keys << 'nbf'
		vals << cx.mk_int(cond_nbf / ns_per_s)
	}
	// jti — @ID, the assertion's own identifier (RULED: 1405-a). Every
	// path that reaches the claim set carries the identifier a replay
	// table has to remember, in the JWT spelling the other paths use, so
	// ONE table defends the SAML assertion, the ID token and the logout
	// token. Projected, never checked here: saml holds no state (S-6).
	if id := saml_attr(el, 'ID') {
		if id != '' {
			keys << 'jti'
			vals << cx.mk_string(id)
		}
	}
	// iat — @IssueInstant
	if ii := saml_attr(el, 'IssueInstant') {
		t := saml_instant(ii) or {
			return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: IssueInstant `${ii}` is not an xs:dateTime')
		}
		keys << 'iat'
		vals << cx.mk_int(t / ns_per_s)
	}
	// auth_time / acr — the AuthnStatement, projected onto the JWT names
	// the platform ALREADY consumes rather than SAML spellings of its own
	// (RULED: 1404-a §4): an authz policy reads a SAML `acr` exactly the
	// way it reads an OIDC one, and session gets the authentication instant
	// without learning what an AuthnStatement is.
	if has_auth_time {
		keys << 'auth_time'
		vals << cx.mk_int(auth_time / ns_per_s)
	}
	if acr != '' {
		keys << 'acr'
		vals << cx.mk_string(acr)
	}
	// one_time_use — Conditions/OneTimeUse (RULED: 1404-a §2). The element
	// is RECOGNIZED and VALID: its normative text constrains the relying
	// party's caching ("MUST NOT be retained for future use"), never this
	// presentation's validity. Honouring it needs state, and this module
	// holds none (S-6) — so it is SURFACED here beside `jti`, which is the
	// other half a replay table needs: the flag that says this assertion
	// may be presented once, and the identifier that says which one.
	if one_time_use {
		keys << 'one_time_use'
		vals << cx.mk_bool(true)
	}

	// opts.attrs — claim name → SAML attribute Name.
	if attrs_node := opts['attrs'] {
		if !attrs_node.is_map_node() {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: claims opts.attrs must be a map from claim name to SAML attribute Name')
		}
		values, order := saml_attribute_values(el) or {
			return mk_err(saml_err_malformed, err.msg())
		}
		for e in attrs_node.map_entries() {
			if e.is_decl() {
				continue
			}
			claim := e.key_str()
			// A collision is REFUSED, never silently resolved: letting an
			// attribute overwrite `sub` lets an IdP attribute redirect the
			// principal with no diagnostic, and letting the registered
			// claim win ignores what the deployment configured. Both are
			// silent; this is the caller's own error (#1360, ledger).
			if claim in keys {
				return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: claims opts.attrs maps `${claim}`, which is a registered claim this assertion already carries — pick another claim name')
			}
			want := saml_arg_str(e.value) or {
				return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: claims opts.attrs.${claim} must be a SAML attribute Name (a string)')
			}
			if want !in order {
				continue // the assertion does not carry it: the claim is absent
			}
			vs := values[want] or { []cx.Node{} }
			keys << claim
			// Arity decides: one value is the scalar, any other count is a
			// sequence. saml.md's `attributes` rule always answers a
			// sequence; a CLAIM is read by name, so a single-valued
			// attribute reads as the string a JWT would carry.
			if vs.len == 1 {
				vals << vs[0]
			} else {
				vals << cx.mk_sequence_node(cx.SequenceNode{ items: vs })
			}
		}
	}

	mut entries := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		entries << cx.mk_entry(k, vals[i])
	}
	return crypto_build_claims(cx.mk_map(entries))
}

// saml_attribute_values walks the AttributeStatements once, answering the
// values by Name and the Names in declaration order. Factored out of
// saml_attributes_verb so `claims` reads the same bytes the `attributes`
// verb does rather than a second walk that can disagree.
fn saml_attribute_values(el &cx.Element) !(map[string][]cx.Node, []string) {
	mut order := []string{}
	mut values := map[string][]cx.Node{}
	for st in saml_children(el, saml_ns_a, 'AttributeStatement') {
		for a in saml_children(st.element(), saml_ns_a, 'Attribute') {
			ael := a.element()
			name := saml_attr(ael, 'Name') or {
				return error('E_SAML_MALFORMED: an Attribute carries no Name')
			}
			if name !in values {
				order << name
				values[name] = []cx.Node{}
			}
			mut vs := values[name] or { []cx.Node{} }
			for av in saml_children(ael, saml_ns_a, 'AttributeValue') {
				vs << cx.mk_string(saml_text_of(av.element()))
			}
			values[name] = vs
		}
	}
	return values, order
}
