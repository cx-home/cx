module code

import cx

// stdlib_crypto_xmlverify.v — `crypto:xml-verify`, the signer's twin
// (crypto.md §3.12, cx-private#1507, RULED: 1502-b).
//
// It verifies ONE XML-DSig signature, enveloped or detached, written in the
// shapes `crypto:xml-sign` writes (§3.11 / §3.11.1): exclusive C14N for the
// SignedInfo and for every Reference, RSA PKCS#1 v1.5 or ECDSA over
// SHA-256/384/512, the same digest roster, and SHA-1 unreachable. It reads
// the octets with the reader the SAML verify core and the signer read, and
// canonicalizes with the same canonicalizer — the functions themselves, so
// the signer and the verifier cannot hold two opinions about what was signed.
//
// TRUST comes from the caller's key element(s) alone: the signature's
// KeyInfo is never consulted to choose or build a key (a document cannot
// introduce the key that verifies it).

const crypto_err_xmlverify = 'cx-err:CXER3722' // E_XML_VERIFY_FAILED

const crypto_xml_verify_opt_keys = ['signature', 'references']

fn xmlverify_fail(msg string) cx.Node {
	return mk_err(crypto_err_xmlverify, 'E_XML_VERIFY_FAILED: ${msg}')
}

// xmlverify_sigs collects every ds:Signature in the subtree (a signature's
// own content is not searched: nothing inside a Signature is a signature site).
fn xmlverify_sigs(n cx.Node, mut out []cx.Node) {
	if !n.is_element() {
		return
	}
	if saml_el_is(n.element(), xmlsign_ns_ds, 'Signature') {
		out << n
		return
	}
	for it in n.element().items {
		if it.is_element() {
			xmlverify_sigs(it, mut out)
		}
	}
}

// xmlverify_parent answers the element whose child `target` is.
fn xmlverify_parent(n cx.Node, target voidptr) ?cx.Node {
	if !n.is_element() {
		return none
	}
	for it in n.element().items {
		if it.is_element() {
			if voidptr(it.element()) == target {
				return n
			}
			if p := xmlverify_parent(it, target) {
				return p
			}
		}
	}
	return none
}

// crypto_xml_verify implements `crypto:xml-verify $xml $key $opts`.
pub fn crypto_xml_verify(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0100', 'xml-verify expects (\$xml, \$key, \$opts)')
	}
	xml := crypto_arg_str(args[0]) or {
		return mk_err('cx-err:CXER0100', 'xml-verify: argument 1 is the document as a string')
	}
	opts := if args.len > 2 { crypto_opts(args[2]) } else { map[string]cx.Node{} }
	keys, key_err := saml_keys(args[1])
	if e := key_err {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: xml-verify takes an [rsa-public-key …], an [ec-public-key …], a [jwk …] / [jwks …], or a sequence of them — ${render_canonical(e).trim_space()}')
	}
	if keys.len == 0 {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: xml-verify was handed no key')
	}
	doc := saml_xml_parse(xml, SamlLimits{}) or {
		return xmlverify_fail('the document is not well-formed XML — ${err.msg()}')
	}

	// ── the signature: the one in the document, or the standalone one the
	//    detached signer answered (opts.signature) ──
	mut sig_doc := doc
	mut sig := cx.Node{}
	mut standalone := false
	if sn := opts['signature'] {
		s := crypto_arg_str(sn) or {
			return mk_err('cx-err:CXER0100', 'xml-verify: opts.signature is the standalone <ds:Signature> as a string')
		}
		sd := saml_xml_parse(s, SamlLimits{}) or {
			return xmlverify_fail('opts.signature is not well-formed XML — ${err.msg()}')
		}
		if !saml_el_is(sd.root.element(), xmlsign_ns_ds, 'Signature') {
			return xmlverify_fail('opts.signature is a <${sd.root.element_head().name}>, not a ds:Signature')
		}
		sig_doc = sd
		sig = sd.root
		standalone = true
	} else {
		mut sigs := []cx.Node{}
		xmlverify_sigs(doc.root, mut sigs)
		if sigs.len == 0 {
			return xmlverify_fail('no ds:Signature in the document (a detached signature held apart is passed as opts.signature)')
		}
		if sigs.len > 1 {
			return xmlverify_fail('${sigs.len} ds:Signature elements in the document — which one is meant is an ambiguity, refused rather than resolved; pass the one to verify as opts.signature')
		}
		sig = sigs[0]
	}
	sig_el := sig.element()

	// ── SignedInfo: exclusive C14N, one of the two algorithms ──
	signed_infos := saml_children(sig_el, xmlsign_ns_ds, 'SignedInfo')
	sig_values := saml_children(sig_el, xmlsign_ns_ds, 'SignatureValue')
	if signed_infos.len != 1 || sig_values.len != 1 {
		return xmlverify_fail('a ds:Signature carries exactly one SignedInfo and one SignatureValue')
	}
	si := signed_infos[0].element()
	c14n_methods := saml_children(si, xmlsign_ns_ds, 'CanonicalizationMethod')
	if c14n_methods.len != 1 {
		return xmlverify_fail('SignedInfo carries exactly one CanonicalizationMethod')
	}
	c14n_alg := saml_attr(c14n_methods[0].element(), 'Algorithm') or { '' }
	if c14n_alg != xmlsign_alg_exc_c14n {
		return xmlverify_fail('CanonicalizationMethod `${c14n_alg}` — only exclusive C14N (${xmlsign_alg_exc_c14n}) is accepted')
	}
	si_prefixes := saml_inclusive_prefixes(c14n_methods[0].element())
	sig_methods := saml_children(si, xmlsign_ns_ds, 'SignatureMethod')
	if sig_methods.len != 1 {
		return xmlverify_fail('SignedInfo carries exactly one SignatureMethod')
	}
	sig_alg := saml_attr(sig_methods[0].element(), 'Algorithm') or { '' }
	family, sig_hash, scheme := saml_signature_alg(sig_alg) or {
		return xmlverify_fail('SignatureMethod `${sig_alg}` — accepted: rsa-sha256/384/512 and ecdsa-sha256/384/512, the two algorithms xml-sign writes; SHA-1 is refused as a decision (crypto.md §3.11)')
	}
	if scheme == 'pss' {
		return xmlverify_fail('SignatureMethod `${sig_alg}` — RSA-PSS is not one of the two algorithms xml-sign writes (RSA PKCS#1 v1.5, ECDSA)')
	}

	// ── the References: all enveloped (one, over the parent) or all detached ──
	refs := saml_children(si, xmlsign_ns_ds, 'Reference')
	if refs.len == 0 {
		return xmlverify_fail('SignedInfo carries no Reference — a signature over nothing is not a signature')
	}
	mut mode := ''
	mut ids := []string{}
	mut seen := map[string]bool{}
	for r in refs {
		ref := r.element()
		transforms_els := saml_children(ref, xmlsign_ns_ds, 'Transforms')
		if transforms_els.len != 1 {
			return xmlverify_fail('a Reference names no Transforms — its digest would be over inclusive C14N by XML-DSig default, which is refused')
		}
		transforms := saml_children(transforms_els[0].element(), xmlsign_ns_ds, 'Transform')
		mut algs := []string{}
		for t in transforms {
			algs << (saml_attr(t.element(), 'Algorithm') or { '' })
		}
		mut this_mode := ''
		mut c14n_t := cx.Node{}
		if algs.len == 2 && algs[0] == xmlsign_alg_enveloped && algs[1] == xmlsign_alg_exc_c14n {
			this_mode = 'enveloped'
			c14n_t = transforms[1]
		} else if algs.len == 1 && algs[0] == xmlsign_alg_exc_c14n {
			this_mode = 'detached'
			c14n_t = transforms[0]
		} else {
			return xmlverify_fail('transforms ${algs} — accepted: enveloped-signature then exclusive C14N (enveloped), or exclusive C14N alone (detached); inclusive C14N, XPath and XSLT are refused')
		}
		if mode == '' {
			mode = this_mode
		} else if mode != this_mode {
			return xmlverify_fail('the References mix the enveloped and the detached shapes — one signature is one or the other')
		}
		if mode == 'enveloped' && refs.len != 1 {
			return xmlverify_fail('an enveloped signature carries exactly one Reference; this one carries ${refs.len}')
		}
		ref_prefixes := saml_inclusive_prefixes(c14n_t.element())
		dm := saml_children(ref, xmlsign_ns_ds, 'DigestMethod')
		if dm.len != 1 {
			return xmlverify_fail('a Reference carries exactly one DigestMethod')
		}
		dig_uri := saml_attr(dm[0].element(), 'Algorithm') or { '' }
		dig_hash := saml_digest_alg(dig_uri) or {
			return xmlverify_fail('DigestMethod `${dig_uri}` — accepted: SHA-256, SHA-384, SHA-512; SHA-1 is refused as a decision')
		}
		_, digest_of := crypto_digest_info(dig_hash) or {
			return xmlverify_fail('DigestMethod `${dig_uri}` is not supported')
		}
		dv := saml_children(ref, xmlsign_ns_ds, 'DigestValue')
		if dv.len != 1 {
			return xmlverify_fail('a Reference carries exactly one DigestValue')
		}
		expected := saml_b64(saml_text_of(dv[0].element())) or {
			return xmlverify_fail('a DigestValue is not base64')
		}
		uri := saml_attr(ref, 'URI') or { '' }
		if !uri.starts_with('#') || uri.len < 2 {
			return xmlverify_fail('Reference URI="${uri}" — only a same-document `#id` reference is admitted')
		}
		id := uri[1..]
		if id in seen {
			return xmlverify_fail('two References name "${id}" — an ambiguity, refused rather than resolved')
		}
		seen[id] = true
		hits := xmlsign_by_ref_id(doc.root, id)
		if hits.len == 0 {
			return xmlverify_fail('Reference URI="${uri}" resolves to no node in the document')
		}
		if hits.len > 1 {
			return xmlverify_fail('Reference URI="${uri}" resolves to ${hits.len} nodes — the id is duplicated, the signature-wrapping shape')
		}
		target := hits[0]
		if saml_el_is(target.element(), xmlsign_ns_ds, 'Signature') {
			return xmlverify_fail('Reference URI="${uri}" names a ds:Signature — a counter-signature, which xml-sign does not write')
		}
		mut exclude := unsafe { nil }
		if mode == 'enveloped' {
			if standalone {
				return xmlverify_fail('opts.signature carries an enveloped signature — an enveloped signature is verified where it stands, in the document')
			}
			parent := xmlverify_parent(doc.root, voidptr(sig_el)) or {
				return xmlverify_fail('the enveloped signature is the document element — it envelops nothing')
			}
			if !saml_same(parent, target) {
				return xmlverify_fail('Reference URI="${uri}" names <${target.element_head().name}>, which is not the element the signature is enveloped in (<${parent.element_head().name}>) — the verified node would not be the node the signature sits in')
			}
			exclude = voidptr(sig_el)
		}
		canon := saml_c14n_subtree(&doc, target.element(), ref_prefixes, exclude) or {
			return xmlverify_fail('the node "${id}" is not reachable from its own document element')
		}
		if !saml_ct_equal(digest_of(canon.bytes()), expected) {
			return xmlverify_fail('the DigestValue of Reference URI="${uri}" does not match the canonical <${target.element_head().name}> — the content the reference names is not the content that was signed')
		}
		ids << id
	}

	// ── a caller that names what it consumes gets that checked ──
	if want := crypto_opt_str_list(opts, 'references') {
		for w in want {
			if w !in seen {
				return xmlverify_fail('opts.references names "${w}", which the signature does not cover (it covers ${ids})')
			}
		}
	}

	// ── the signature over the canonical SignedInfo ──
	si_canon := saml_c14n_subtree(&sig_doc, si, si_prefixes, unsafe { nil }) or {
		return xmlverify_fail('SignedInfo is not reachable from its own document element')
	}
	sig_bytes := saml_b64(saml_text_of(sig_values[0].element())) or {
		return xmlverify_fail('the SignatureValue is not base64')
	}
	mut tried := 0
	for k in keys {
		if k.kty != family {
			continue
		}
		tried++
		ok := if family == 'RSA' {
			!is_err_value(crypto_rsa_verify(k.n, k.e, si_canon.bytes(), sig_bytes, sig_hash,
				scheme))
		} else {
			!is_err_value(crypto_ecdsa_verify(k.x, k.y, si_canon.bytes(), sig_bytes, k.crv,
				sig_hash))
		}
		if ok {
			mut items := []cx.Node{}
			for id in ids {
				items << mk_elem('reference', [mk_attr('id', id)], []cx.Node{})
			}
			return mk_elem('xml-verified', [mk_attr('mode', mode)], items)
		}
	}
	if tried == 0 {
		return xmlverify_fail('SignatureMethod `${sig_alg}` needs ${if family == 'RSA' { 'an RSA' } else { 'an EC' }} key and none of the ${keys.len} supplied key(s) is one')
	}
	return xmlverify_fail('the signature does not verify under any of the ${tried} supplied ${family} key(s)')
}
