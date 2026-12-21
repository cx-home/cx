module code

import cx
import encoding.base64

// stdlib_crypto_xmlsign.v — `crypto:xml-sign`, the enveloped XML-DSig signer
// (spec/03-approved/stdlib/crypto.md §3.11; RULED: 1394-b —
// ledger/rulings_2026_09_12_sso_enterprise_complete_1394b.md item 1).
//
// WHY IT IS HERE AND NOT IN `saml`. saml.md S-6 says the SAML module
// produces no signature, and that stays true: it is a verify core. What
// signs is a crypto primitive, the way `rsa-sign` and `jwt-sign` are, and
// saml's emitters call it. The signer unlocks the three things an enterprise
// deployment cannot do without one — a signed `AuthnRequest` and
// `LogoutRequest` (so SP metadata can say `AuthnRequestsSigned="true"`
// truthfully), signed SP metadata, and an in-tree identity provider that
// mints live, correctly-dated assertions, which is what lets the interop
// step grade the ACS ACCEPT path over the wire instead of against a stale
// fixture.
//
// ONE CANONICALIZER, ONE READER. This file writes neither. It calls
// `saml_xml_parse` (stdlib_saml_xml.v) and `saml_c14n_subtree`
// (stdlib_saml_c14n.v) — the very functions the verifier runs. A second
// implementation of exclusive C14N would be a second opinion about what was
// signed, and two opinions is exactly the class of defect XML-DSig is
// notorious for. Both live in `module code`, so no move was needed.
//
// THE ANSWER IS THE CALLER'S OCTETS PLUS A SIGNATURE, and nothing else
// moves. The `ds:Signature` is spliced into the source at one offset, read
// off the reader's own `SamlSpan` table; comments, processing instructions,
// attribute order, self-closed tags and insignificant whitespace outside
// the insertion point come back byte-identical. A signer that re-rendered
// its input would hand back a document merely EQUIVALENT to the one it was
// given, and the far side reads octets.
//
// DETERMINISTIC. RSA PKCS#1 v1.5 is deterministic by construction and
// ECDSA's `k` is RFC 6979 (crypto.md §3.8, RULED: J-3), so the whole answer
// is a pure function of its inputs: nothing here draws entropy, the verb
// needs no capability, and the conformance corpus can pin exact bytes.

// TWO MODES, ONE SIGNER (crypto.md §3.11.1, RULED: 1502-a). `opts.references`
// — a list of reference ids — selects a DETACHED signature: one
// `ds:Reference URI="#<id>"` per named node in list order, exclusive C14N as
// each Reference's only transform (nothing to envelop), and the
// `ds:Signature` answered STANDALONE for the caller to place, which is what
// WS-Security needs (`soap.md` §1.3 and §4.1's `sign`). Its absence leaves
// the enveloped default exactly as it was. The reader, the canonicalizer,
// the digest roster, the SignatureMethod table, the KeyInfo shapes and the
// signing primitives below are shared, not copied: this file branches on the
// Reference list and on where the answer goes, and on nothing else.
//
// A DETACHED SignedInfo is canonicalized as a STANDALONE FRAGMENT, which is
// well-defined because SignedInfo repeats its own `xmlns:ds`. It has to be:
// the signer has not seen the document the caller will place the Signature
// into, so `inclusive-ns` writes its PrefixList on each Reference's
// transform — where the referenced nodes ARE in a document this verb was
// handed — and not on the CanonicalizationMethod, whose PrefixList would
// name prefixes whose in-scope declarations depend on a placement nobody
// showed it.

// CXER3721 — the CALLER's own error, and only ever the caller's: this verb
// is handed a document the caller built and a placement the caller chose.
// A key this verb cannot sign with, or a digest that is not on the roster,
// stays CXER3700, the code every other malformed-key path in this module
// answers (crypto.md §5).
const crypto_err_xmlsign = 'cx-err:CXER3721' // E_XML_SIGN_ARG_INVALID

const xmlsign_ns_ds = 'http://www.w3.org/2000/09/xmldsig#'
const xmlsign_alg_exc_c14n = 'http://www.w3.org/2001/10/xml-exc-c14n#'
const xmlsign_alg_enveloped = 'http://www.w3.org/2000/09/xmldsig#enveloped-signature'

// The expanded names whose signature position this module knows. Matched on
// the EXPANDED name and not on the local name alone: `<Response>` in some
// other vocabulary is not a SAML `Response`, and a signer that assumed it
// was would place the element where that schema does not admit it.
//
//   after Issuer — the SAML protocol messages and the assertion.
//     `LogoutResponse` is here for the same reason `Response` is: both are
//     `StatusResponseType`, whose particle order is Issuer?, Signature?,
//     Extensions?, Status. `Issuer` is optional in each, and the signature
//     still precedes `Extensions` without it, so an absent Issuer places the
//     signature first rather than refusing.
//   first child — the metadata descriptors (SAML metadata schema:
//     Signature?, Extensions?, then the descriptors), which is what a signed
//     SP metadata document needs.
const xmlsign_after_issuer = ['{urn:oasis:names:tc:SAML:2.0:protocol}AuthnRequest',
	'{urn:oasis:names:tc:SAML:2.0:protocol}LogoutRequest',
	'{urn:oasis:names:tc:SAML:2.0:protocol}LogoutResponse',
	'{urn:oasis:names:tc:SAML:2.0:protocol}Response',
	'{urn:oasis:names:tc:SAML:2.0:assertion}Assertion']

const xmlsign_signature_first = [
	'{urn:oasis:names:tc:SAML:2.0:metadata}EntityDescriptor',
	'{urn:oasis:names:tc:SAML:2.0:metadata}EntitiesDescriptor',
]

// xmlsign_signature_uri — the SignatureMethod identifier for a key family
// and digest. The inverse of saml_signature_alg's table (saml.md §6), and
// deliberately narrower: this signer mints PKCS#1 v1.5 for RSA, the SAML
// default every named identity provider reads, and never PSS — a signature
// nobody asked for in a form half the field cannot verify is not a service.
fn xmlsign_signature_uri(family string, hash string) ?string {
	return match family {
		'rsa' {
			match hash {
				'sha256' { 'http://www.w3.org/2001/04/xmldsig-more#rsa-sha256' }
				'sha384' { 'http://www.w3.org/2001/04/xmldsig-more#rsa-sha384' }
				'sha512' { 'http://www.w3.org/2001/04/xmldsig-more#rsa-sha512' }
				else { none }
			}
		}
		'ecdsa' {
			match hash {
				'sha256' { 'http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha256' }
				'sha384' { 'http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha384' }
				'sha512' { 'http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha512' }
				else { none }
			}
		}
		else {
			none
		}
	}
}

// xmlsign_digest_uri — the DigestMethod identifier. The inverse of
// saml_digest_alg's table, and it has no `sha1` row for the same reason
// `crypto_digest_info` has none: RULED 1410-a gave SHA-1 a per-deployment
// opt-in on the VERIFY side, because ADFS tenants still emit it and the only
// other remedy is on the customer's side of the engagement. There is no
// signing counterpart. Minting a NEW SHA-1 signature is a choice nobody has
// to make, so the roster simply does not contain one.
fn xmlsign_digest_uri(hash string) ?string {
	return match hash {
		'sha256' { 'http://www.w3.org/2001/04/xmlenc#sha256' }
		'sha384' { 'http://www.w3.org/2001/04/xmldsig-more#sha384' }
		'sha512' { 'http://www.w3.org/2001/04/xmlenc#sha512' }
		else { none }
	}
}

// ── escaping ────────────────────────────────────────────────────────────
//
// The signer writes attribute values and element text into the document it
// is splicing into, so both go through the same escape the canonicalizer
// applies when it READS them back (stdlib_saml_c14n.v). Anything else would
// make the octets it signed and the octets it emitted disagree.

fn xmlsign_attr_escape(s string) string {
	mut out := []u8{}
	for b in s.bytes() {
		match b {
			`&` { out << '&amp;'.bytes() }
			`<` { out << '&lt;'.bytes() }
			`>` { out << '&gt;'.bytes() }
			`"` { out << '&quot;'.bytes() }
			`\t` { out << '&#x9;'.bytes() }
			`\n` { out << '&#xA;'.bytes() }
			`\r` { out << '&#xD;'.bytes() }
			else { out << b }
		}
	}
	return out.bytestr()
}

fn xmlsign_text_escape(s string) string {
	mut out := []u8{}
	for b in s.bytes() {
		match b {
			`&` { out << '&amp;'.bytes() }
			`<` { out << '&lt;'.bytes() }
			`>` { out << '&gt;'.bytes() }
			`\r` { out << '&#xD;'.bytes() }
			else { out << b }
		}
	}
	return out.bytestr()
}

// xmlsign_bare_base64 strips PEM armor and every whitespace octet, leaving
// the base64 DER a `<ds:X509Certificate>` carries. Absent or undecodable →
// none: publishing an empty certificate element, or one carrying armor the
// far side's parser will choke on, is a misconfiguration nobody sees until
// an integration fails.
fn xmlsign_bare_base64(pem string) ?string {
	mut out := []u8{}
	for line in pem.split('\n') {
		t := line.trim_space()
		if t.starts_with('-----') {
			continue
		}
		for b in t.bytes() {
			if b != ` ` && b != `\t` && b != `\r` {
				out << b
			}
		}
	}
	s := out.bytestr()
	if s.len == 0 {
		return none
	}
	if base64.decode(s).len == 0 {
		return none
	}
	return s
}

// xmlsign_ref_id_attrs — the attribute LOCAL names a detached
// `opts.references` id is looked up under (crypto.md §3.11.1). Matched on the
// local name and in no other way, so `wsu:Id` — how WS-Security labels a Body
// and a Timestamp — resolves without this file learning the WS-Security
// vocabulary, and a SAML `ID` resolves as it always did. The enveloped path
// keeps `saml_by_id`'s `ID`, which is what a SAML schema declares.
const xmlsign_ref_id_attrs = ['ID', 'Id', 'id']

fn xmlsign_el_carries_ref_id(el &cx.Element, id string) bool {
	for a in el.attrs {
		_, local := saml_split_qname(a.name)
		if local !in xmlsign_ref_id_attrs {
			continue
		}
		if cx.scalar_value_str_public(a.value) == id {
			return true
		}
	}
	return false
}

// xmlsign_by_ref_id collects every element carrying `id`. Exactly one is
// admitted: zero is an id naming no node, and two is the duplicate-id
// wrapping shape the verify side refuses (saml.md §4.3).
fn xmlsign_by_ref_id(n cx.Node, id string) []cx.Node {
	mut out := []cx.Node{}
	xmlsign_collect_ref_ids(n, id, mut out)
	return out
}

fn xmlsign_collect_ref_ids(n cx.Node, id string, mut out []cx.Node) {
	if !n.is_element() {
		return
	}
	if xmlsign_el_carries_ref_id(n.element(), id) {
		out << n
	}
	for it in n.element().items {
		if it.is_element() {
			xmlsign_collect_ref_ids(it, id, mut out)
		}
	}
}

// xmlsign_reference renders one `ds:Reference`. `enveloped` writes the
// `#enveloped-signature` transform ahead of the exclusive-C14N one — the only
// transform pair saml's verifier admits for an enveloped signature (§5
// there); a detached Reference carries the exclusive-C14N transform alone,
// because there is no signature in the document for a transform to remove.
fn xmlsign_reference(id string, digest_uri string, digest_value string, incl string, enveloped bool) string {
	env := if enveloped {
		'<ds:Transform Algorithm="${xmlsign_alg_enveloped}"></ds:Transform>'
	} else {
		''
	}
	return '<ds:Reference URI="#${xmlsign_attr_escape(id)}">' + '<ds:Transforms>' + env +
		'<ds:Transform Algorithm="${xmlsign_alg_exc_c14n}">${incl}</ds:Transform>' +
		'</ds:Transforms>' + '<ds:DigestMethod Algorithm="${digest_uri}"></ds:DigestMethod>' +
		'<ds:DigestValue>${digest_value}</ds:DigestValue>' + '</ds:Reference>'
}

// ── the verb ────────────────────────────────────────────────────────────

// crypto_xml_sign implements `crypto:xml-sign $xml $key $opts`.
pub fn crypto_xml_sign(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(crypto_err_xmlsign,
			'E_XML_SIGN_ARG_INVALID: xml-sign expects ($xml, $key, $opts)')
	}
	xml := crypto_arg_str(args[0]) or {
		return mk_err(crypto_err_xmlsign,
			'E_XML_SIGN_ARG_INVALID: xml-sign takes the document as a string')
	}
	opts := if args.len > 2 {
		crypto_opts(args[2])
	} else {
		map[string]cx.Node{}
	}

	// ── the key chooses the signature method (§3.11) ──
	if !args[1].is_element() {
		return mk_err(crypto_err_key,
			'E_CRYPTO_KEY_INVALID: xml-sign takes an [rsa-private-key …] or an [ec-private-key …]')
	}
	key_el := args[1].element()
	mut family := ''
	match key_el.name {
		'rsa-private-key' {
			family = 'rsa'
		}
		'ec-private-key' {
			family = 'ecdsa'
		}
		else {
			return mk_err(crypto_err_key,
				'E_CRYPTO_KEY_INVALID: XML-DSig signs with RSA or ECDSA (saml.md §6); `[${key_el.name}]` names neither')
		}
	}

	// ── the digest, and the SHA-1 that is not on the roster ──
	hash := crypto_opt_str(args, 2, 'digest', 'sha256')
	digest_uri := xmlsign_digest_uri(hash) or {
		return mk_err(crypto_err_key,
			'E_CRYPTO_KEY_INVALID: digest "${hash}" is not signable — xml-sign writes sha256 (default), sha384 or sha512, and SHA-1 has no signing counterpart (RULED: 1410-a gave it a verify-side opt-in and no more)')
	}
	signature_uri := xmlsign_signature_uri(family, hash) or {
		return mk_err(crypto_err_key,
			'E_CRYPTO_KEY_INVALID: no XML-DSig SignatureMethod for ${family}/${hash}')
	}
	_, digest_of := crypto_digest_info(hash) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: digest "${hash}" is not supported')
	}

	// ── the mode: `references` selects detached (§3.11.1), its absence
	//    leaves the enveloped default untouched ──
	mut detached := false
	mut ref_ids := []string{}
	if r := crypto_opt_str_list(opts, 'references') {
		detached = true
		ref_ids = r.clone()
	}

	// ── the element(s) to sign ──
	id := crypto_opt_str(args, 2, 'id', '')
	if detached {
		if id != '' || 'after' in opts {
			return mk_err(crypto_err_xmlsign,
				'E_XML_SIGN_ARG_INVALID: opts.id and opts.after place the signature, and the detached mode places nothing — it answers the ds:Signature and the caller places it (crypto.md §3.11.1)')
		}
		if ref_ids.len == 0 {
			return mk_err(crypto_err_xmlsign,
				'E_XML_SIGN_ARG_INVALID: opts.references is empty — a SignedInfo carrying no Reference signs nothing, and a signature over nothing is not a signature')
		}
	} else if id == '' {
		return mk_err(crypto_err_xmlsign,
			'E_XML_SIGN_ARG_INVALID: opts.id names the ID attribute of the element to sign, and is required')
	}
	doc := saml_xml_parse(xml, SamlLimits{}) or {
		return mk_err(crypto_err_xmlsign,
			'E_XML_SIGN_ARG_INVALID: the document is not well-formed XML — ${err.msg()}')
	}

	// ── the reference digests: each referenced node, exclusively
	//    canonicalized in its document context. In the enveloped mode the
	//    enveloped-signature transform removes THIS signature, and this
	//    signature does not exist yet, so the octets below are exactly the
	//    octets the transform will leave behind; in the detached mode no
	//    signature is ever added to the document, so they are the octets
	//    themselves. One canonicalizer either way. ──
	inclusive := crypto_opt_str(args, 2, 'inclusive-ns', '')
	prefixes := saml_prefix_list(inclusive)
	incl := if inclusive != '' {
		'<ec:InclusiveNamespaces xmlns:ec="${xmlsign_alg_exc_c14n}" PrefixList="${xmlsign_attr_escape(inclusive)}"></ec:InclusiveNamespaces>'
	} else {
		''
	}
	// The enveloped path resolves this; the detached path places nothing and
	// never reads it. Seeded with the document element rather than a nil
	// pointer, so no arm of this function can dereference one.
	mut target := doc.root.element()
	mut references := ''
	if detached {
		mut seen := map[string]bool{}
		for rid in ref_ids {
			if rid in seen {
				return mk_err(crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID: opts.references names "${rid}" twice — two References over one node is an ambiguity, and an ambiguity is refused rather than resolved (soap.md I-5)')
			}
			seen[rid] = true
			hits := xmlsign_by_ref_id(doc.root, rid)
			if hits.len == 0 {
				return mk_err(crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID: no node carries ID/Id/wsu:Id="${rid}"')
			}
			if hits.len > 1 {
				return mk_err(crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID: ${hits.len} nodes carry ID/Id/wsu:Id="${rid}" — a Reference that resolved to more than one node is the duplicate-id wrapping shape, refused here as it is on the verify side (saml.md §4.3)')
			}
			node := hits[0].element()
			if saml_el_is(node, xmlsign_ns_ds, 'Signature') {
				return mk_err(crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID: the node carrying "${rid}" is a ds:Signature — signing a signature is a counter-signature, which this verb does not write, and in a Security header it is the shape a wrapping attack wears')
			}
			node_c14n := saml_c14n_subtree(&doc, node, prefixes, unsafe { nil }) or {
				return mk_err(crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID: the node carrying "${rid}" is not reachable from its own document element')
			}
			references += xmlsign_reference(rid, digest_uri,
				base64.encode(digest_of(node_c14n.bytes())), incl, false)
		}
	} else {
		matches := saml_by_id(doc.root, id)
		if matches.len == 0 {
			return mk_err(crypto_err_xmlsign,
				'E_XML_SIGN_ARG_INVALID: no element carries ID="${id}"')
		}
		if matches.len > 1 {
			return mk_err(crypto_err_xmlsign,
				'E_XML_SIGN_ARG_INVALID: ${matches.len} elements carry ID="${id}" — a Reference that resolved to more than one element is the duplicate-ID wrapping shape, refused here as it is on the verify side (saml.md §4.3)')
		}
		target = matches[0].element()
		ref_c14n := saml_c14n_subtree(&doc, target, prefixes, unsafe { nil }) or {
			return mk_err(crypto_err_xmlsign,
				'E_XML_SIGN_ARG_INVALID: the element ID="${id}" is not reachable from its own document element')
		}
		references = xmlsign_reference(id, digest_uri, base64.encode(digest_of(ref_c14n.bytes())),
			incl, true)
	}

	// ── KeyInfo, by reference (§3.11) ──
	key_info_kind := xmlsign_atom_or(opts, 'key-info', 'none')
	mut key_info := ''
	match key_info_kind {
		'none' {
			key_info = ''
		}
		'x509' {
			pem := crypto_opt_str(args, 2, 'certificate', '')
			der := xmlsign_bare_base64(pem) or {
				return mk_err(crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID: key-info :x509 publishes opts.certificate, which is absent or is not base64 DER')
			}
			key_info = '<ds:KeyInfo><ds:X509Data><ds:X509Certificate>${der}</ds:X509Certificate></ds:X509Data></ds:KeyInfo>'
		}
		'key-name' {
			name := crypto_opt_str(args, 2, 'key-name', '')
			if name == '' {
				return mk_err(crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID: key-info :key-name names the key in opts.key-name, which is absent')
			}
			key_info = '<ds:KeyInfo><ds:KeyName>${xmlsign_text_escape(name)}</ds:KeyName></ds:KeyInfo>'
		}
		else {
			return mk_err(crypto_err_xmlsign,
				'E_XML_SIGN_ARG_INVALID: key-info is :none, :x509 or :key-name; `:${key_info_kind}` is none of them')
		}
	}

	// ── SignedInfo. The `xmlns:ds` is repeated on it deliberately: it makes
	//    the element standalone-parseable, so the `xmllint --exc-c14n`
	//    oracle can canonicalize it as a fragment and reach the same octets
	//    this module reaches in document context — and, in the detached
	//    mode, so that canonicalizing it as a fragment is what the signer
	//    does. That is also why the InclusiveNamespaces goes on the
	//    CanonicalizationMethod only in the enveloped mode: a detached
	//    SignedInfo has no document context for a PrefixList to name. ──
	si_incl := if detached { '' } else { incl }
	signed_info := '<ds:SignedInfo xmlns:ds="${xmlsign_ns_ds}">' +
		'<ds:CanonicalizationMethod Algorithm="${xmlsign_alg_exc_c14n}">${si_incl}</ds:CanonicalizationMethod>' +
		'<ds:SignatureMethod Algorithm="${signature_uri}"></ds:SignatureMethod>' + references +
		'</ds:SignedInfo>'

	// ── where the signature goes. Detached: nowhere — the element is
	//    answered alone and the caller places it (WS-Security's
	//    wsse:Security header is soap.md's, not this verb's). ──
	mut prefix := ''
	mut suffix := ''
	if !detached {
		p, sfx := xmlsign_split(&doc, target, opts) or {
			return mk_err(crypto_err_xmlsign, err.msg())
		}
		prefix = p
		suffix = sfx
	}
	si_prefixes := if detached { saml_prefix_list('') } else { prefixes }

	// ── canonicalize SignedInfo IN ITS DOCUMENT CONTEXT. It has to be in
	//    the tree first: an InclusiveNamespaces PrefixList naming a prefix
	//    the document declares above the signature renders that declaration
	//    here too, and the verifier reads it the same way. The
	//    SignatureValue is empty for this pass and its content does not
	//    reach SignedInfo, so filling it in afterwards changes nothing. ──
	staged := prefix + xmlsign_element(signed_info, '', key_info) + suffix
	doc2 := saml_xml_parse(staged, SamlLimits{}) or {
		return mk_err(crypto_err_xmlsign,
			'E_XML_SIGN_ARG_INVALID: the signed document did not re-read — ${err.msg()}')
	}
	si_el := xmlsign_signed_info_at(&doc2, prefix.len) or {
		return mk_err(crypto_err_xmlsign,
			'E_XML_SIGN_ARG_INVALID: the inserted signature did not re-read')
	}
	si_c14n := saml_c14n_subtree(&doc2, si_el, si_prefixes, unsafe { nil }) or {
		return mk_err(crypto_err_xmlsign,
			'E_XML_SIGN_ARG_INVALID: the inserted SignedInfo is not reachable from its own document element')
	}

	// ── sign it, through crypto's own primitives and no others ──
	mut raw := []u8{}
	if family == 'rsa' {
		pk := crypto_rsa_private_from(key_el) or {
			return mk_err(crypto_err_key,
				'E_CRYPTO_KEY_INVALID: rsa-private-key needs n/e/d, and any CRT members must satisfy p·q = n')
		}
		raw = crypto_rsa_sign(pk, si_c14n.bytes(), hash, 'pkcs1-v1_5') or {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${err.msg()}')
		}
	} else {
		crv, d := crypto_ec_private_from(key_el) or {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ec-private-key missing d')
		}
		c := ec_curve(crv) or {
			return mk_err(crypto_err_key,
				'E_CRYPTO_KEY_INVALID: unsupported curve "${crv}" (expected P-256, P-384 or P-521)')
		}
		// XML-DSig's ECDSA SignatureValue is the raw fixed-width r‖s
		// (RFC 4050) — the same encoding crypto speaks for JOSE, never
		// ASN.1/DER, which is what crypto_ecdsa_sign already emits.
		raw = crypto_ecdsa_sign(c, d, si_c14n.bytes(), hash) or {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${err.msg()}')
		}
	}
	return cx.mk_string(prefix + xmlsign_element(signed_info, base64.encode(raw), key_info) + suffix)
}

// xmlsign_element renders the `ds:Signature` around a SignedInfo.
fn xmlsign_element(signed_info string, signature_value string, key_info string) string {
	return '<ds:Signature xmlns:ds="${xmlsign_ns_ds}">' + signed_info +
		'<ds:SignatureValue>${signature_value}</ds:SignatureValue>' + key_info + '</ds:Signature>'
}

// xmlsign_atom_or reads an atom-valued option (`:x509`) by name.
fn xmlsign_atom_or(opts map[string]cx.Node, key string, def string) string {
	n := opts[key] or { return def }
	if n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.atom_type {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value().trim_left(':')
		}
	}
	return ''
}

// xmlsign_split cuts the source at the position the `ds:Signature` occupies,
// so the answer is `prefix + signature + suffix` and every other octet the
// caller wrote survives untouched.
//
// The position is schema order, stated rather than guessed: after `Issuer`
// for the SAML protocol messages and the assertion, first for the metadata
// descriptors, and whatever `opts.after` names for anything else (the empty
// string placing it first). A name no child carries is a refusal — a signer
// that put the element somewhere plausible would produce documents the far
// side rejects for reasons nobody can see.
fn xmlsign_split(doc &SamlXmlDoc, target &cx.Element, opts map[string]cx.Node) !(string, string) {
	span := doc.spans[u64(voidptr(target))] or {
		return error('E_XML_SIGN_ARG_INVALID: the element to sign has no source position')
	}
	mut after := ''
	mut after_given := false
	if n := opts['after'] {
		after_given = true
		after = crypto_arg_str(n) or {
			return error('E_XML_SIGN_ARG_INVALID: opts.after names a sibling element by local name, as a string')
		}
	}
	expanded := '{${saml_el_ns(target)}}${saml_el_local(target)}'
	if !after_given {
		if expanded in xmlsign_after_issuer {
			after = 'Issuer'
		} else if expanded in xmlsign_signature_first {
			after = ''
		} else {
			known := xmlsign_after_issuer.join(', ') + ', ' + xmlsign_signature_first.join(', ')
			return error('E_XML_SIGN_ARG_INVALID: <${target.name}> is not a schema whose signature position this module knows (${known}) — name the preceding sibling in opts.after, or "" to place the signature first')
		}
	}
	// ── after a named sibling ──
	if after != '' {
		mut found := false
		mut at := 0
		for it in target.items {
			if !it.is_element() {
				continue
			}
			if saml_el_local(it.element()) != after {
				continue
			}
			s := doc.spans[u64(voidptr(it.element()))] or {
				return error('E_XML_SIGN_ARG_INVALID: <${after}> has no source position')
			}
			at = s.end
			found = true
			break
		}
		if !found {
			// `Issuer` is optional in every schema that admits one, and the
			// signature still precedes Extensions when it is absent — so an
			// absent Issuer falls through to the first position rather than
			// refusing, while a name the CALLER chose does refuse.
			if after_given || after != 'Issuer' {
				return error('E_XML_SIGN_ARG_INVALID: <${target.name}> carries no child named `${after}` for the signature to follow')
			}
		} else {
			return doc.src[..at], doc.src[at..]
		}
	}
	// ── first child ──
	if span.open_end >= 0 {
		return doc.src[..span.open_end], doc.src[span.open_end..]
	}
	// The element was written self-closed (`<a/>`): it has no content
	// position, so the `/>` becomes `>` and a matching end tag is written.
	return doc.src[..span.end - 2] + '>', '</${target.name}>' + doc.src[span.end..]
}

// xmlsign_signed_info_at finds the `ds:SignedInfo` of the signature that
// starts at `offset` in the re-read document. The offset is how the inserted
// element is identified rather than by name: a document may already carry
// signatures, and the one being minted is the one at the position it was
// spliced into.
fn xmlsign_signed_info_at(doc &SamlXmlDoc, offset int) ?&cx.Element {
	sig := xmlsign_element_at(doc, doc.root, offset)?
	if !saml_el_is(sig, xmlsign_ns_ds, 'Signature') {
		return none
	}
	for it in sig.items {
		if it.is_element() && saml_el_is(it.element(), xmlsign_ns_ds, 'SignedInfo') {
			return it.element()
		}
	}
	return none
}

fn xmlsign_element_at(doc &SamlXmlDoc, n cx.Node, offset int) ?&cx.Element {
	if !n.is_element() {
		return none
	}
	el := n.element()
	if s := doc.spans[u64(voidptr(el))] {
		if s.start == offset {
			return el
		}
		if offset < s.start || offset >= s.end {
			return none
		}
	}
	for it in el.items {
		if it.is_element() {
			if found := xmlsign_element_at(doc, it, offset) {
				return found
			}
		}
	}
	return none
}
