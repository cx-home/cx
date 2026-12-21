module code

import cx
import encoding.base64

// stdlib_saml_xmlenc.v — XML Encryption inside the SAML verify core
// (spec/03-approved/stdlib/saml.md §4.3/§6; RULED: 1400-a, 1401-a — #1400/#1401,
// ledger/rulings_2026_09_11_saml_xml_encryption_1400_1401.md).
//
// `verify` decrypts `EncryptedAssertion`, `EncryptedID` and
// `EncryptedAttribute` when the caller supplies `opts.decryption-keys`, and
// says `CXER5413 E_SAML_ENCRYPTED` when they do not. There is no separate
// `decrypt` verb on purpose (RULED: 1400-a §1c): the caller would have to
// get the ciphertext-then-plaintext ordering right, and a signed `Response`
// must be verified OVER THE CIPHERTEXT it carries — only `verify` can order
// that.
//
// The fixed order, which is the whole design:
//
//   1. every VISIBLE signature verifies, over the document as delivered
//   2. each EncryptedAssertion decrypts and is spliced where it stood
//   3. the decrypted assertion's OWN signatures verify — and an unsigned
//      decrypted assertion under an unsigned Response is CXER5401, exactly
//      as a plaintext one is; decryption is not authentication
//   4. inside the verified subtree, EncryptedID and EncryptedAttribute
//      decrypt and splice in place
//   5. a fully-plaintext verified subtree comes back
//
// Step 3 is why AES-CBC is safe to accept here despite carrying no
// integrity of its own: the signature over the decrypted assertion IS the
// integrity, and nothing this module returns has skipped it.
//
// The refusal half (#1401) is a walk that runs BEFORE the signature search.
// The measured shape an ADFS or Entra tenant sends — an unsigned Response
// carrying an encrypted, internally-signed assertion — used to be reported
// as `CXER5401 SIGNATURE_MISSING`, sending the operator to check an IdP
// signing configuration that was correct all along.

const saml_ns_xenc = 'http://www.w3.org/2001/04/xmlenc#'
const saml_ns_xenc11 = 'http://www.w3.org/2009/xmlenc11#'

// CXER5413 E_SAML_ENCRYPTED — the document is encrypted and this call
// cannot read it: no `decryption-keys`, no supplied key that unwraps the
// `EncryptedKey`, or a content decrypt that failed. The decryption analogue
// of 5402: "the key is wrong, or the ciphertext is not what was sent."
const saml_err_encrypted = 'cx-err:CXER5413'

// the three encrypted forms, in the order §4.3 meets them
const saml_encrypted_forms = ['EncryptedAssertion', 'EncryptedID', 'EncryptedAttribute']

// ── the algorithm tables (saml.md §6; RULED: 1400-a §2) ─────────────

struct SamlContentAlg {
	kind   string // 'cbc' | 'gcm'
	keylen int
}

// saml_content_alg maps an EncryptionMethod Algorithm for the CONTENT to
// the cipher and key length it names. The identifier carries the key
// length, so a key of another length is a refusal and not a quietly
// different cipher.
fn saml_content_alg(uri string) ?SamlContentAlg {
	match uri {
		'http://www.w3.org/2001/04/xmlenc#aes128-cbc' {
			return SamlContentAlg{ kind: 'cbc', keylen: 16 }
		}
		'http://www.w3.org/2001/04/xmlenc#aes192-cbc' {
			return SamlContentAlg{ kind: 'cbc', keylen: 24 }
		}
		'http://www.w3.org/2001/04/xmlenc#aes256-cbc' {
			return SamlContentAlg{ kind: 'cbc', keylen: 32 }
		}
		'http://www.w3.org/2009/xmlenc11#aes128-gcm' {
			return SamlContentAlg{ kind: 'gcm', keylen: 16 }
		}
		'http://www.w3.org/2009/xmlenc11#aes192-gcm' {
			return SamlContentAlg{ kind: 'gcm', keylen: 24 }
		}
		'http://www.w3.org/2009/xmlenc11#aes256-gcm' {
			return SamlContentAlg{ kind: 'gcm', keylen: 32 }
		}
		else {
			return none
		}
	}
}

// saml_xmlenc_declined explains an algorithm this module refuses ON POLICY,
// as a decision with a reason rather than a roster gap — the S-5 shape.
// Each carries the revisit trigger where the ruling recorded one.
fn saml_xmlenc_declined(uri string) ?string {
	match uri {
		'http://www.w3.org/2001/04/xmlenc#tripledes-cbc' {
			return 'Triple-DES CBC is refused as a decision and has no opt-in: its 64-bit block makes it Sweet32-vulnerable on any long-lived key, and no identity provider this module is built for defaults to it'
		}
		'http://www.w3.org/2001/04/xmlenc#kw-aes128', 'http://www.w3.org/2001/04/xmlenc#kw-aes192',
		'http://www.w3.org/2001/04/xmlenc#kw-aes256' {
			return 'symmetric AES key wrap is declined in v1: SAML identity providers use RSA key transport, and a wrap key has to reach the service provider by some channel this module does not define. Revisit trigger: the first IdP metadata advertising key-wrap only'
		}
		'http://www.w3.org/2001/04/xmlenc#kw-tripledes' {
			return 'Triple-DES key wrap is declined in v1, for both reasons above'
		}
		else {
			return none
		}
	}
}

struct SamlKeyAlg {
	scheme string // 'oaep' | 'pkcs1-v1_5'
	hash   string
	mgf1   string
}

// saml_oaep_digest maps a ds:DigestMethod URI to the OAEP hash. SHA-1 is
// ACCEPTED here and refused for signatures: inside OAEP the hash fixes a
// label and drives MGF1, neither of which is a collision-sensitive use, so
// S-5's refusal — about digests over signed content — does not extend to it
// (RULED: 1400-a §2). This is the line the ruling asked be written down.
fn saml_oaep_digest(uri string) ?string {
	match uri {
		'http://www.w3.org/2000/09/xmldsig#sha1' { return 'sha1' }
		'http://www.w3.org/2001/04/xmlenc#sha256' { return 'sha256' }
		'http://www.w3.org/2001/04/xmldsig-more#sha384' { return 'sha384' }
		'http://www.w3.org/2001/04/xmlenc#sha512' { return 'sha512' }
		else { return none }
	}
}

fn saml_oaep_mgf(uri string) ?string {
	match uri {
		'http://www.w3.org/2009/xmlenc11#mgf1sha1' { return 'sha1' }
		'http://www.w3.org/2009/xmlenc11#mgf1sha256' { return 'sha256' }
		'http://www.w3.org/2009/xmlenc11#mgf1sha384' { return 'sha384' }
		'http://www.w3.org/2009/xmlenc11#mgf1sha512' { return 'sha512' }
		else { return none }
	}
}

// ── the run ─────────────────────────────────────────────────────────

struct SamlDecryptRun {
mut:
	keys        []RsaPrivate
	allow_rsa15 bool
	lim         SamlLimits // the reader bounds apply to decrypted octets too (1410-c)
	root        cx.Node // the tree the EncryptedData sits in, for scope + id lookup
	failed      bool
	err         cx.Node
	spliced     []cx.Node
}

// saml_first_encrypted names the first of the three encrypted forms in
// document order, or none. This is the #1401 pre-walk: it runs BEFORE the
// signature search, so an encrypted document is never reported as an
// unsigned one.
fn saml_first_encrypted(n cx.Node) ?string {
	if !n.is_element() {
		return none
	}
	el := n.element()
	for form in saml_encrypted_forms {
		if saml_el_is(el, saml_ns_a, form) {
			return form
		}
	}
	for it in el.items {
		if it.is_element() {
			if f := saml_first_encrypted(it) {
				return f
			}
		}
	}
	return none
}

// saml_decryption_keys flattens opts.decryption-keys into private key
// material: [rsa-private-key …] elements and private RSA [jwk]s, tried in
// turn exactly as `keys` is.
fn saml_decryption_keys(n cx.Node) ([]RsaPrivate, ?cx.Node) {
	mut items := []cx.Node{}
	if n.is_sequence_node() {
		items = n.sequence_node().items.clone()
	} else if n.is_array_node() {
		items = n.array_items().clone()
	} else if n.is_element()
		&& (n.element_head().name == cx.marker_seq_name || n.element_head().name == cx.marker_arr_name) {
		items = n.element().items.clone()
	} else if n.is_element() {
		items = [n]
	} else {
		return []RsaPrivate{}, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.decryption-keys must be a sequence of [rsa-private-key …] elements or private RSA [jwk]s')
	}
	mut out := []RsaPrivate{}
	for it in items {
		if !it.is_element() {
			return []RsaPrivate{}, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: a decryption key must be an [rsa-private-key …] element or a private RSA [jwk]')
		}
		el := it.element()
		if el.name != 'rsa-private-key' && el.name != 'jwk' {
			return []RsaPrivate{}, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [${el.name}] is not a private key — decryption takes [rsa-private-key …] or a private RSA [jwk]')
		}
		pk := crypto_rsa_private_any(it) or {
			return []RsaPrivate{}, mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: a decryption key needs n/e/d, and any CRT members must satisfy p·q = n')
		}
		out << pk
	}
	if out.len == 0 {
		return []RsaPrivate{}, mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.decryption-keys is empty')
	}
	return out, none
}

// ── resolving the EncryptedKey ──────────────────────────────────────

// saml_cipher_octets reads xenc:CipherData/xenc:CipherValue as octets.
// CipherReference (a URI the SP would have to dereference) is not read:
// this module does no I/O (S-6).
fn saml_cipher_octets(el &cx.Element) ?[]u8 {
	datas := saml_children(el, saml_ns_xenc, 'CipherData')
	if datas.len != 1 {
		return none
	}
	values := saml_children(datas[0].element(), saml_ns_xenc, 'CipherValue')
	if values.len != 1 {
		return none
	}
	mut b64 := []u8{}
	for b in saml_text_of(values[0].element()).bytes() {
		if b != ` ` && b != `\t` && b != `\n` && b != `\r` {
			b64 << b
		}
	}
	out := base64.decode(b64.bytestr())
	if out.len == 0 {
		return none
	}
	return out
}

// saml_find_encrypted_key locates the EncryptedKey that wraps this
// EncryptedData's content key, in the three shapes the wire uses:
//
//   - inline, as ds:KeyInfo/xenc:EncryptedKey (Entra, Okta)
//   - by ds:KeyInfo/ds:RetrievalMethod URI="#id" naming a sibling
//   - a sibling EncryptedKey whose xenc:ReferenceList/xenc:DataReference
//     URI="#id" names this EncryptedData (ADFS)
fn saml_find_encrypted_key(ed &cx.Element, root cx.Node) ?cx.Element {
	for ki in saml_children(ed, saml_ns_ds, 'KeyInfo') {
		kel := ki.element()
		for ek in saml_children(kel, saml_ns_xenc, 'EncryptedKey') {
			return *ek.element()
		}
		for rm in saml_children(kel, saml_ns_ds, 'RetrievalMethod') {
			uri := saml_attr(rm.element(), 'URI') or { continue }
			if !uri.starts_with('#') {
				continue
			}
			if found := saml_by_xml_id(root, uri[1..], 'EncryptedKey') {
				return found
			}
		}
	}
	// a sibling EncryptedKey pointing back at us
	my_id := saml_attr(ed, 'Id') or { '' }
	if my_id != '' {
		mut hits := []cx.Element{}
		saml_collect_key_refs(root, my_id, mut hits)
		if hits.len == 1 {
			return hits[0]
		}
	}
	return none
}

// saml_by_xml_id — the element with this `Id` (the XML-Enc spelling, not
// SAML's `ID`) and this local name, in the xenc namespace.
fn saml_by_xml_id(n cx.Node, id string, local string) ?cx.Element {
	if !n.is_element() {
		return none
	}
	el := n.element()
	if saml_el_is(el, saml_ns_xenc, local) {
		if v := saml_attr(el, 'Id') {
			if v == id {
				return *el
			}
		}
	}
	for it in el.items {
		if it.is_element() {
			if f := saml_by_xml_id(it, id, local) {
				return f
			}
		}
	}
	return none
}

// saml_collect_key_refs gathers every EncryptedKey whose ReferenceList
// names `id` in a DataReference.
fn saml_collect_key_refs(n cx.Node, id string, mut hits []cx.Element) {
	if !n.is_element() {
		return
	}
	el := n.element()
	if saml_el_is(el, saml_ns_xenc, 'EncryptedKey') {
		for rl in saml_children(el, saml_ns_xenc, 'ReferenceList') {
			for dr in saml_children(rl.element(), saml_ns_xenc, 'DataReference') {
				uri := saml_attr(dr.element(), 'URI') or { continue }
				if uri.starts_with('#') && uri[1..] == id {
					hits << *el
				}
			}
		}
	}
	for it in el.items {
		if it.is_element() {
			saml_collect_key_refs(it, id, mut hits)
		}
	}
}

// saml_key_transport_alg reads the EncryptedKey's EncryptionMethod into the
// RSA scheme + hashes, applying §6's policy: rsa-1_5 needs the loud opt-in.
fn (r &SamlDecryptRun) saml_key_transport_alg(ek &cx.Element) (SamlKeyAlg, ?cx.Node) {
	methods := saml_children(ek, saml_ns_xenc, 'EncryptionMethod')
	if methods.len != 1 {
		return SamlKeyAlg{}, mk_err(saml_err_malformed, 'E_SAML_MALFORMED: an xenc:EncryptedKey carries exactly one EncryptionMethod, found ${methods.len}')
	}
	mel := methods[0].element()
	uri := saml_attr(mel, 'Algorithm') or { '' }
	match uri {
		'http://www.w3.org/2001/04/xmlenc#rsa-oaep-mgf1p' {
			// The 1.0 identifier MEANS SHA-1 digest with MGF1-SHA1; it takes
			// no parameters, and a DigestMethod beside it is not read.
			return SamlKeyAlg{ scheme: 'oaep', hash: 'sha1', mgf1: 'sha1' }, none
		}
		'http://www.w3.org/2009/xmlenc11#rsa-oaep' {
			mut hash := 'sha1'
			for dm in saml_children(mel, saml_ns_ds, 'DigestMethod') {
				duri := saml_attr(dm.element(), 'Algorithm') or { '' }
				hash = saml_oaep_digest(duri) or {
					return SamlKeyAlg{}, mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: OAEP DigestMethod `${duri}` — accepted: sha1, sha256, sha384, sha512 (SHA-1 inside OAEP is allowed by decision, RULED: 1400-a)')
				}
			}
			mut mgf := hash
			for mg in saml_children(mel, saml_ns_xenc11, 'MGF') {
				muri := saml_attr(mg.element(), 'Algorithm') or { '' }
				mgf = saml_oaep_mgf(muri) or {
					return SamlKeyAlg{}, mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: OAEP MGF `${muri}` — accepted: mgf1sha1, mgf1sha256, mgf1sha384, mgf1sha512')
				}
			}
			return SamlKeyAlg{ scheme: 'oaep', hash: hash, mgf1: mgf }, none
		}
		'http://www.w3.org/2001/04/xmlenc#rsa-1_5' {
			if !r.allow_rsa15 {
				return SamlKeyAlg{}, mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: key transport `${uri}` — PKCS#1 v1.5 is refused by default: it is the Bleichenbacher/ROBOT padding-oracle construction. If this IdP cannot be moved to rsa-oaep-mgf1p, set opts.allow-rsa-1_5 true for THIS deployment and read saml.md §6 first (RULED: 1400-a)')
			}
			// Logged at every use: an opt-in nobody can see is an opt-in
			// nobody revisits. There is no diagnostic channel in this
			// module (S-6: no effects), so this goes to stderr.
			eprintln('saml: opts.allow-rsa-1_5 is in force — this Response is using PKCS#1 v1.5 RSA key transport (xmlenc#rsa-1_5), refused by default as a padding-oracle construction (saml.md §6)')
			return SamlKeyAlg{ scheme: 'pkcs1-v1_5', hash: 'sha1', mgf1: 'sha1' }, none
		}
		else {
			if why := saml_xmlenc_declined(uri) {
				return SamlKeyAlg{}, mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: key transport `${uri}` — ${why}')
			}
			return SamlKeyAlg{}, mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: key transport `${uri}` — accepted: xmlenc#rsa-oaep-mgf1p, xmlenc11#rsa-oaep; xmlenc#rsa-1_5 under opts.allow-rsa-1_5 (saml.md §6)')
		}
	}
}

// ── decrypting one EncryptedData ────────────────────────────────────

// saml_xmlenc_plaintext resolves the content key and decrypts the content,
// returning the plaintext octets. `what` names the SAML element being
// decrypted, for the diagnostic.
fn (r &SamlDecryptRun) saml_xmlenc_plaintext(ed &cx.Element, what string) ([]u8, ?cx.Node) {
	if t := saml_attr(ed, 'Type') {
		if t != saml_ns_xenc + 'Element' {
			return []u8{}, mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the xenc:EncryptedData inside <${what}> is Type="${t}" — SAML 2.0 encrypts an ELEMENT (${saml_ns_xenc}Element), and content-type encryption has no assertion to splice')
		}
	}
	methods := saml_children(ed, saml_ns_xenc, 'EncryptionMethod')
	if methods.len != 1 {
		return []u8{}, mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the xenc:EncryptedData inside <${what}> carries ${methods.len} EncryptionMethod elements, expected exactly one')
	}
	content_uri := saml_attr(methods[0].element(), 'Algorithm') or { '' }
	alg := saml_content_alg(content_uri) or {
		if why := saml_xmlenc_declined(content_uri) {
			return []u8{}, mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: content encryption `${content_uri}` — ${why}')
		}
		return []u8{}, mk_err(saml_err_algorithm, 'E_SAML_ALGORITHM_REFUSED: content encryption `${content_uri}` — accepted: xmlenc#aes128/192/256-cbc, xmlenc11#aes128/192/256-gcm (saml.md §6)')
	}
	body := saml_cipher_octets(ed) or {
		return []u8{}, mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the xenc:EncryptedData inside <${what}> carries no readable xenc:CipherData/xenc:CipherValue (a CipherReference URI is not dereferenced: this module does no I/O)')
	}
	ek := saml_find_encrypted_key(ed, r.root) or {
		return []u8{}, mk_err(saml_err_malformed, 'E_SAML_MALFORMED: no xenc:EncryptedKey for the <${what}> content key — looked inside ds:KeyInfo, at a ds:RetrievalMethod URI, and for a sibling EncryptedKey whose ReferenceList names this EncryptedData')
	}
	key_alg, alg_err := r.saml_key_transport_alg(&ek)
	if e := alg_err {
		return []u8{}, e
	}
	wrapped := saml_cipher_octets(&ek) or {
		return []u8{}, mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the xenc:EncryptedKey for <${what}> carries no readable xenc:CipherValue')
	}
	// Every supplied key, in turn — the same discipline `keys` follows, and
	// the reason a rotation does not need a redeployment. Under v1.5 the
	// unwrap ALWAYS answers (implicit rejection), so the content decrypt is
	// what separates the right key from the wrong one; that is the point.
	for pk in r.keys {
		content_key := crypto_rsa_open(pk, wrapped, key_alg.scheme, key_alg.hash, key_alg.mgf1,
			[]u8{}, alg.keylen) or { continue }
		if content_key.len != alg.keylen {
			continue
		}
		plain := saml_content_open(alg, content_key, body) or { continue }
		return plain, none
	}
	return []u8{}, mk_err(saml_err_encrypted, 'E_SAML_ENCRYPTED: <${what}> did not decrypt — none of the ${r.keys.len} supplied decryption key(s) unwraps its xenc:EncryptedKey (${key_alg.scheme} key transport) into a ${alg.keylen}-byte key that opens the `${content_uri}` content. The key is wrong, or the ciphertext is not what was sent')
}

// saml_content_open decrypts the CipherValue body under the content key.
//
//   CBC: IV ‖ ciphertext, padding per XML-Enc §5.2 — the LAST octet gives
//        the number of padding octets including itself and the preceding
//        pad octets are ARBITRARY (PKCS#7 satisfies it, and is what every
//        real IdP emits, but §5.2 does not require it).
//   GCM: IV ‖ ciphertext ‖ tag, 12-byte IV and 16-byte tag.
fn saml_content_open(alg SamlContentAlg, key []u8, body []u8) ?[]u8 {
	if alg.kind == 'gcm' {
		if body.len < 12 + 16 {
			return none
		}
		nonce := body[..12].clone()
		tag := body[body.len - 16..].clone()
		ct := body[12..body.len - 16].clone()
		plain, ok := aes_gcm_open(key, nonce, ct, tag, []u8{})?
		if !ok {
			return none
		}
		return plain
	}
	if body.len < 16 + 16 || (body.len - 16) % 16 != 0 {
		return none
	}
	iv := body[..16].clone()
	ct := body[16..].clone()
	out := crypto_cbc_open(key, iv, ct)
	pad := int(out[out.len - 1])
	if pad < 1 || pad > 16 || pad > out.len {
		return none
	}
	return out[..out.len - pad].clone()
}

// ── the walk: decrypt in place, keeping every position ──────────────

// saml_decrypt_form rebuilds `n`, replacing every <saml:FORM> in it with the
// element its ciphertext carries. The replacement is ONE-FOR-ONE, so every
// child index in the tree is preserved and an index path taken before the
// walk still names the same element after it.
fn (mut r SamlDecryptRun) saml_decrypt_form(n cx.Node, form string, want_ns string, want_local string) cx.Node {
	if !n.is_element() {
		return n
	}
	el := n.element()
	if saml_el_is(el, saml_ns_a, form) {
		if r.failed {
			return n
		}
		return r.saml_decrypt_one(el, form, want_ns, want_local)
	}
	mut items := []cx.Node{cap: el.items.len}
	mut changed := false
	for it in el.items {
		if it.is_element() {
			nn := r.saml_decrypt_form(it, form, want_ns, want_local)
			if voidptr(nn.element()) != voidptr(it.element()) {
				changed = true
			}
			items << nn
		} else {
			items << it
		}
	}
	if !changed {
		return n
	}
	mut out := cx.Element{
		name:  el.name
		attrs: el.attrs.clone()
		items: items
	}
	saml_carry_names(el, mut out)
	return cx.mk_element(out)
}

// saml_carry_names copies the expanded-name metadata the reader set, so a
// rebuilt element still answers saml_el_is.
fn saml_carry_names(src &cx.Element, mut dst cx.Element) {
	pfx, local := saml_split_qname(src.name)
	if pfx != '' {
		dst.set_local(local)
	}
	if u := src.ns_uri() {
		dst.set_ns_uri(u)
	}
}

// saml_decrypt_one turns one <saml:EncryptedFORM> into the element it
// carries: decrypt, parse the plaintext IN THE POSITION'S OWN NAMESPACE
// CONTEXT (XML-Enc §4.3), and check that what came out is the element SAML
// says belongs there.
fn (mut r SamlDecryptRun) saml_decrypt_one(el &cx.Element, form string, want_ns string, want_local string) cx.Node {
	datas := saml_children(el, saml_ns_xenc, 'EncryptedData')
	if datas.len != 1 {
		r.err = mk_err(saml_err_malformed, 'E_SAML_MALFORMED: <saml:${form}> carries ${datas.len} xenc:EncryptedData children, expected exactly one')
		r.failed = true
		return cx.mk_element(*el)
	}
	ed := datas[0].element()
	plain, derr := r.saml_xmlenc_plaintext(ed, 'saml:${form}')
	if e := derr {
		r.err = e
		r.failed = true
		return cx.mk_element(*el)
	}
	// the bindings visible AT THIS POSITION — the ones the IdP's encryptor
	// left out of the octets because the parent already declared them
	inscope := saml_scope_above(r.root, voidptr(el), map[string]string{}) or {
		map[string]string{}
	}
	node := saml_xml_parse_fragment(plain.bytestr(), inscope, r.lim) or {
		if err.msg().starts_with(saml_limit_marker) {
			r.err = saml_read_refusal(err)
		} else {
			r.err = mk_err(saml_err_malformed, 'E_SAML_MALFORMED: the plaintext of <saml:${form}> is not one well-formed element in its parent\'s namespace context: ${err.msg()}')
		}
		r.failed = true
		return cx.mk_element(*el)
	}
	if !saml_el_is(node.element(), want_ns, want_local) {
		r.err = mk_err(saml_err_malformed, 'E_SAML_MALFORMED: <saml:${form}> decrypted to <${node.element_head().name}>, and SAML 2.0 says it carries a <saml:${want_local}>')
		r.failed = true
		return cx.mk_element(*el)
	}
	r.spliced << node
	return node
}

// ── index paths: the same element, across a rebuild ─────────────────

// saml_path_of records the child indices from `root` down to `target`. The
// decryption walk replaces elements one for one, so a path taken before it
// names the same element after it — which is how the verified subtree
// survives the EncryptedID / EncryptedAttribute pass without a pointer that
// the rebuild has invalidated.
fn saml_path_of(n cx.Node, target voidptr, mut acc []int) ?[]int {
	if !n.is_element() {
		return none
	}
	if voidptr(n.element()) == target {
		return acc.clone()
	}
	for i, it in n.element().items {
		if !it.is_element() {
			continue
		}
		acc << i
		if found := saml_path_of(it, target, mut acc) {
			return found
		}
		acc.delete_last()
	}
	return none
}

fn saml_at_path(root cx.Node, path []int) ?cx.Node {
	mut cur := root
	for i in path {
		if !cur.is_element() || i >= cur.element().items.len {
			return none
		}
		cur = cur.element().items[i]
	}
	if !cur.is_element() {
		return none
	}
	return cur
}

// saml_subtree_has — is `needle` the element `hay` or one of its
// descendants? Pointer identity, so it answers about THIS tree.
fn saml_subtree_has(hay cx.Node, needle voidptr) bool {
	if !hay.is_element() {
		return false
	}
	if voidptr(hay.element()) == needle {
		return true
	}
	for it in hay.element().items {
		if it.is_element() && saml_subtree_has(it, needle) {
			return true
		}
	}
	return false
}
