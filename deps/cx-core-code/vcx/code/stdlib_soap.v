module code

import cx
import strings
import encoding.base64

// stdlib_soap.v — the V backing for `cx-stdlib/soap`, the Ring 1 PURE SOAP
// codec (spec/03-approved/stdlib/soap.md; issue #1456, RULED: 1430-c, 1430-d,
// 1430-g, 1456-a).
//
// Sixteen primitives, sixteen pure. Octets and values in, octets and values
// out: an envelope built and read in ONE representation for both versions, one
// canonical reading of the two fault vocabularies, the WS-Addressing header
// built and read, WS-Security's four members, the DETACHED signature over the
// Body, and the WSDL the kit's ingest consumes.
//
// IT IS NOT A SECOND XML READER AND NOT A SECOND SIGNER. `saml_read` is the
// strict reader (a DOCTYPE refused outright, so XXE and the expansion bomb are
// one refusal and not two), `saml_c14n_subtree` the exclusive canonicalizer,
// `saml_signature_alg_opt` / `saml_digest_alg_opt` the algorithm rosters, and
// `crypto_xml_sign`'s DETACHED mode (crypto.md §3.11.1, #1502) mints the
// `ds:Signature` this module then places in the `wsse:Security` header. A
// second copy of any of them would be a second opinion about what was signed.
//
// Nothing here opens a socket, reads a clock or draws entropy (I-3): `$now` is
// an argument to `timestamp-check` and a nonce is an argument to
// `username-token`, which is why a window that closed in 2026 grades
// identically in 2046.
//
// Band CXER6600–CXER6699 (governance.md §9.6), allocated 6600–6615.

const soap_e_parse = '6600' // E_SOAP_PARSE
const soap_e_envelope = '6601' // E_SOAP_ENVELOPE_INVALID
const soap_e_version = '6602' // E_SOAP_VERSION
const soap_e_bound = '6603' // E_SOAP_BOUND
const soap_e_mu = '6604' // E_SOAP_MUST_UNDERSTAND
const soap_e_fault = '6605' // E_SOAP_FAULT
const soap_e_fault_invalid = '6606' // E_SOAP_FAULT_INVALID
const soap_e_addressing = '6607' // E_SOAP_ADDRESSING
const soap_e_security = '6608' // E_SOAP_SECURITY_HEADER
const soap_e_token = '6609' // E_SOAP_TOKEN_INVALID
const soap_e_timestamp = '6610' // E_SOAP_TIMESTAMP
const soap_e_sig_invalid = '6611' // E_SOAP_SIGNATURE_INVALID
const soap_e_sig_scope = '6612' // E_SOAP_SIGNATURE_SCOPE
const soap_e_sig_transform = '6613' // E_SOAP_SIGNATURE_TRANSFORM
const soap_e_wsdl = '6614' // E_SOAP_WSDL_INVALID
const soap_e_wsdl_bound = '6615' // E_SOAP_WSDL_BOUND

// ── the namespaces, in full, because a SOAP reading that matched a PREFIX
//    instead of an expanded name is the first half of every wrapping attack.
const soap_ns_11 = 'http://schemas.xmlsoap.org/soap/envelope/'
const soap_ns_12 = 'http://www.w3.org/2003/05/soap-envelope'
const soap_ns_wsa = 'http://www.w3.org/2005/08/addressing'
const soap_ns_wsse = 'http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd'
const soap_ns_wsu = 'http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd'
const soap_ns_dsig = 'http://www.w3.org/2000/09/xmldsig#'
const soap_ns_wsdl = 'http://schemas.xmlsoap.org/wsdl/'
const soap_ns_wsdl_soap11 = 'http://schemas.xmlsoap.org/wsdl/soap/'
const soap_ns_wsdl_soap12 = 'http://schemas.xmlsoap.org/wsdl/soap12/'

const soap_role_next_11 = 'http://schemas.xmlsoap.org/soap/actor/next'
const soap_role_next_12 = 'http://www.w3.org/2003/05/soap-envelope/role/next'
const soap_role_ultimate_12 = 'http://www.w3.org/2003/05/soap-envelope/role/ultimateReceiver'
const soap_anonymous = 'http://www.w3.org/2005/08/addressing/anonymous'

const soap_pw_text = 'http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordText'
const soap_pw_digest = 'http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest'
const soap_x509v3 = 'http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-x509-token-profile-1.0#X509v3'
const soap_b64binary = 'http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary'

const soap_alg_exc_c14n = 'http://www.w3.org/2001/10/xml-exc-c14n#'
const soap_alg_str_transform = 'http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#STR-Transform'

// ── §5: every bound is a spec'd CEILING a caller may lower and may not raise.
const soap_max_bytes = 1048576
const soap_max_depth = 64
const soap_max_attributes = 256
const soap_max_text_bytes = 262144
const soap_max_header_blocks = 64
const soap_max_elements = 100000
const soap_max_window_s = 300
const soap_max_skew_s = 60
const soap_max_nonce_bytes = 1024
const soap_max_wsdl_bytes = 4194304
const soap_max_wsdl_nodes = 200000
const soap_max_wsdl_operations = 512

// ── error plumbing ───────────────────────────────────────────────────────────

fn soap_fail(ecode string, msg string) IError {
	return error('${ecode}|${msg}')
}

fn soap_err_of(e IError) cx.Node {
	m := e.msg()
	idx := m.index('|') or { return mk_err('cx-err:CXER${soap_e_parse}', m) }
	return mk_err('cx-err:CXER${m[..idx]}', m[idx + 1..])
}

// ── node helpers ─────────────────────────────────────────────────────────────

fn soap_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn soap_a(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	}
}

fn soap_a_atom(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_string(v)
		has_dtype: true
		dtype:     .atom_type
	}
}

fn soap_a_bool(name string, v bool) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_bool(v)
	}
}

fn soap_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

fn soap_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

fn soap_is_str(n cx.Node) bool {
	if n.is_text_node() {
		return true
	}
	if !n.is_scalar_node() {
		return false
	}
	k := n.scalar_kind()
	return k == .string_type || k == .date_type || k == .datetime_type || k == .time_type
}

fn soap_text(n cx.Node) string {
	match n.kind() {
		.scalar_node { return cx.scalar_value_str_public(n.scalar_value()) }
		.text_node { return n.text_node().value }
		else { return '' }
	}
}

fn soap_map_get(n cx.Node, key string) ?cx.Node {
	if !n.is_map_node() {
		return none
	}
	for entry in n.map_entries() {
		if !entry.is_decl() && entry.key_image_is(key) {
			return entry.value
		}
	}
	return none
}

fn soap_opt_str(opts cx.Node, key string) string {
	v := soap_map_get(opts, key) or { return '' }
	if v.is_scalar_node() && v.scalar_kind() == cx.ScalarType.atom_type {
		return soap_text(v)
	}
	return soap_text(v)
}

fn soap_opt_has(opts cx.Node, key string) bool {
	soap_map_get(opts, key) or { return false }
	return true
}

fn soap_opt_true(opts cx.Node, key string) bool {
	v := soap_map_get(opts, key) or { return false }
	if v.is_scalar_node() && v.scalar_value().is_bool() {
		return v.scalar_value().bool_value()
	}
	return soap_text(v) == 'true'
}

// soap_opt_bound reads a bound a caller LOWERS and never raises (§4.3).
fn soap_opt_bound(opts cx.Node, key string, ceiling int, ecode string) !int {
	v := soap_map_get(opts, key) or { return ceiling }
	if !(v.is_scalar_node() && v.scalar_value().is_int()) {
		return soap_fail(ecode, 'soap: the ${key} bound must be an integer')
	}
	n := int(v.scalar_value().int_value())
	if n < 0 {
		return soap_fail(ecode, 'soap: the ${key} bound may not be negative')
	}
	if n > ceiling {
		return soap_fail(ecode, 'soap: ${key}=${n} raises the bound above its ceiling ${ceiling}; a bound is a ceiling a caller lowers and never raises')
	}
	return n
}

fn soap_items_of(n cx.Node) []cx.Node {
	if n.is_element() {
		el := n.element()
		return el.items
	}
	if n.is_sequence_node() {
		return n.sequence_node().items
	}
	if n.is_array_node() {
		return n.array_items()
	}
	return []cx.Node{}
}

fn soap_child(el cx.Element, name string) ?cx.Element {
	for c in el.items {
		if c.is_element() && c.element_head().name == name {
			return *c.element()
		}
	}
	return none
}

fn soap_kids(el cx.Element, name string) []cx.Element {
	mut out := []cx.Element{}
	for c in el.items {
		if c.is_element() && c.element_head().name == name {
			out << *c.element()
		}
	}
	return out
}

// soap_xattr reads an XML attribute by its EXPANDED name. An attribute in no
// namespace is matched by local name with an empty URI, which is what
// `wsu:Id` versus a bare `Id` turns on.
fn soap_xattr(el &cx.Element, ns string, local string) ?string {
	for a in el.attrs {
		if a.name.starts_with('xmlns:') || a.name == 'xmlns' {
			continue
		}
		auri := a.ns_uri() or { '' }
		mut alocal := a.local()
		if alocal == '' {
			_, l := saml_split_qname(a.name)
			alocal = l
		}
		if alocal == local && auri == ns {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return none
}

// ── the XML element, carried (§2.2) ──────────────────────────────────────────
//
// `[element name=<local> ns=<uri> …]`, its attributes as `[attribute …]`
// children and its text as string items. The tag is `element` and the name is
// an attribute because a CXDM element name cannot hold a namespace, and a
// representation that put the local name in the tag would lose exactly the fact
// I-4 rests on.

fn soap_carry(el &cx.Element) cx.Node {
	mut attrs := [soap_a('name', saml_el_local(el)), soap_a('ns', saml_el_ns(el))]
	mut items := []cx.Node{}
	for a in el.attrs {
		if a.name.starts_with('xmlns:') || a.name == 'xmlns' {
			continue
		}
		auri := a.ns_uri() or { '' }
		mut alocal := a.local()
		if alocal == '' {
			_, l := saml_split_qname(a.name)
			alocal = l
		}
		items << soap_el('attribute', [soap_a('name', alocal), soap_a('ns', auri),
			soap_a('value', cx.scalar_value_str_public(a.value))], [])
	}
	mut has_el := false
	for it in el.items {
		if it.is_element() {
			has_el = true
			break
		}
	}
	for it in el.items {
		if it.is_element() {
			items << soap_carry(it.element())
			continue
		}
		if it.is_text_node() {
			t := it.text_node().value
			// Insignificant whitespace between elements is not content; mixed
			// content keeps every run.
			if has_el && t.trim_space() == '' {
				continue
			}
			items << soap_str(t)
		}
	}
	return soap_el('element', attrs, items)
}

// ── the reader (§2.1) ────────────────────────────────────────────────────────

struct SoapCount {
mut:
	n int
}

fn soap_limits(opts cx.Node) !SamlLimits {
	return SamlLimits{
		max_bytes: soap_opt_bound(opts, 'max-bytes', soap_max_bytes, soap_e_bound)!
		max_depth: soap_opt_bound(opts, 'max-depth', soap_max_depth, soap_e_bound)!
		max_attributes: soap_opt_bound(opts, 'max-attributes', soap_max_attributes,
			soap_e_bound)!
		max_text_bytes: soap_opt_bound(opts, 'max-text-bytes', soap_max_text_bytes,
			soap_e_bound)!
	}
}

fn soap_read(xml string, lim SamlLimits) !SamlXmlDoc {
	return saml_read(xml, lim) or {
		if err.msg().starts_with(saml_limit_marker) {
			// Well-formed and bigger than this deployment agreed to read.
			return soap_fail(soap_e_bound, 'soap: ${err.msg()}')
		}
		return soap_fail(soap_e_parse, 'soap: ${err.msg()}')
	}
}

fn soap_count_elements(n cx.Node, mut c SoapCount) {
	if !n.is_element() {
		return
	}
	c.n++
	for it in n.element().items {
		soap_count_elements(it, mut c)
	}
}

// soap_prefix_map collects every `xmlns:` declaration in the document. It is
// read for ONE purpose — expanding the QName inside a `faultcode` / `Code`
// text node, which XML namespaces put in the document's scope and not in an
// attribute the reader already resolved.
fn soap_prefix_map(n cx.Node, mut m map[string]string) {
	if !n.is_element() {
		return
	}
	el := n.element()
	for a in el.attrs {
		if a.name.starts_with('xmlns:') {
			m[a.name[6..]] = cx.scalar_value_str_public(a.value)
		}
	}
	for it in el.items {
		soap_prefix_map(it, mut m)
	}
}

fn soap_expand_qname(q string, prefixes map[string]string, default_ns string) (string, string) {
	if q.contains(':') {
		p := q.all_before(':')
		l := q.all_after(':')
		uri := prefixes[p] or { '' }
		return uri, l
	}
	return default_ns, q
}

fn soap_expanded(ns string, local string) string {
	if ns == '' {
		return local
	}
	return '${ns} ${local}'
}

fn soap_parse(xml string, opts cx.Node) !cx.Node {
	lim := soap_limits(opts)!
	max_blocks := soap_opt_bound(opts, 'max-header-blocks', soap_max_header_blocks, soap_e_bound)!
	max_elements := soap_opt_bound(opts, 'max-elements', soap_max_elements, soap_e_bound)!
	doc := soap_read(xml, lim)!
	if !doc.root.is_element() {
		return soap_fail(soap_e_envelope, 'soap: the document element is not an Envelope')
	}
	root := doc.root.element()
	ns := saml_el_ns(root)
	if saml_el_local(root) != 'Envelope' || (ns != soap_ns_11 && ns != soap_ns_12) {
		return soap_fail(soap_e_envelope, 'soap: <${root.name}> is not a SOAP Envelope — a gateway\'s error page and a bare operation element are this same refusal')
	}
	other := if ns == soap_ns_11 { soap_ns_12 } else { soap_ns_11 }
	if soap_has_ns(doc.root, other) {
		return soap_fail(soap_e_version, 'soap: the document carries BOTH envelope namespaces — one envelope, one version, stated by the expanded name of the document element')
	}
	if want := soap_map_get(opts, 'version') {
		asked := soap_text(want)
		got := if ns == soap_ns_11 { '1.1' } else { '1.2' }
		if asked != '' && asked != got && asked != ':${got}' {
			return soap_fail(soap_e_version, 'soap: the caller declared SOAP ${asked} and the document carries ${got}')
		}
	}
	mut counted := SoapCount{}
	soap_count_elements(doc.root, mut counted)
	if counted.n > max_elements {
		return soap_fail(soap_e_bound, 'soap: the envelope carries ${counted.n} elements, over the element bound ${max_elements}')
	}
	// ── the Envelope's children: at most one Header, exactly one Body, and
	//    nothing else. A second Body is the wrapping ambiguity moved up one
	//    level and is refused before anything can pick.
	mut header_el := ?&cx.Element(none)
	mut body_el := ?&cx.Element(none)
	mut seen_body := false
	for it in root.items {
		if !it.is_element() {
			continue
		}
		ch := it.element()
		if saml_el_ns(ch) != ns {
			return soap_fail(soap_e_envelope, 'soap: <${ch.name}> is a child of Envelope in neither the Header nor the Body position')
		}
		match saml_el_local(ch) {
			'Header' {
				if header_el != none {
					return soap_fail(soap_e_envelope, 'soap: a second Header')
				}
				if seen_body {
					return soap_fail(soap_e_envelope, 'soap: the Header follows the Body')
				}
				header_el = ch
			}
			'Body' {
				if seen_body {
					return soap_fail(soap_e_envelope, 'soap: a second Body makes "the Body" ambiguous — refused at parse, before anything can pick')
				}
				seen_body = true
				body_el = ch
			}
			else {
				return soap_fail(soap_e_envelope, 'soap: <${ch.name}> is a child of Envelope that is neither a Header nor a Body')
			}
		}
	}
	body := body_el or {
		return soap_fail(soap_e_envelope, 'soap: the envelope carries no Body')
	}
	mut items := []cx.Node{}
	if h := header_el {
		blocks := soap_header_blocks(h, ns, max_blocks)!
		items << soap_el('header', [], blocks)
	}
	mut body_items := []cx.Node{}
	for it in body.items {
		if it.is_element() {
			body_items << soap_carry(it.element())
		}
	}
	items << soap_el('body', [], body_items)
	version := if ns == soap_ns_11 { '1.1' } else { '1.2' }
	// `src` carries the octets the reader walked. `verify` canonicalizes THEM
	// and never a re-emission: the verified node must be the consumed node, and
	// a digest over this module's own output would be a digest over a document
	// only equivalent to the one that was signed.
	return soap_el('envelope', [soap_a_atom('version', version), soap_a('src', doc.src)],
		items)
}

fn soap_has_ns(n cx.Node, ns string) bool {
	if !n.is_element() {
		return false
	}
	el := n.element()
	if saml_el_ns(el) == ns {
		return true
	}
	for it in el.items {
		if soap_has_ns(it, ns) {
			return true
		}
	}
	return false
}

fn soap_header_blocks(h &cx.Element, ns string, max_blocks int) ![]cx.Node {
	mut blocks := []cx.Node{}
	mut wsa_seen := []&cx.Element{}
	mut roles := map[string]bool{}
	mut n := 0
	for it in h.items {
		if !it.is_element() {
			continue
		}
		b := it.element()
		n++
		if n > max_blocks {
			return soap_fail(soap_e_bound, 'soap: more than ${max_blocks} header blocks')
		}
		bns := saml_el_ns(b)
		if bns == soap_ns_wsa {
			wsa_seen << b
			continue
		}
		if bns == soap_ns_wsse && saml_el_local(b) == 'Security' {
			role := soap_block_role(b, ns)
			if role in roles {
				return soap_fail(soap_e_security, 'soap: two Security blocks for the role "${role}" — two answers to which token authenticated this message')
			}
			roles[role] = true
			blocks << soap_security_block(b, ns, role)!
			continue
		}
		blocks << soap_unknown_block(b, ns)
	}
	if wsa_seen.len > 0 {
		blocks.insert(0, soap_addressing_block(wsa_seen)!)
	}
	return blocks
}

fn soap_block_mu(b &cx.Element, ns string) bool {
	// The two versions spell mustUnderstand differently — 1.1 writes 1 and 0,
	// 1.2 writes true and false — and the reading is ONE bool.
	v := soap_xattr(b, ns, 'mustUnderstand') or { return false }
	return v == '1' || v == 'true'
}

fn soap_block_role(b &cx.Element, ns string) string {
	if ns == soap_ns_11 {
		return soap_xattr(b, ns, 'actor') or { '' }
	}
	return soap_xattr(b, ns, 'role') or { '' }
}

fn soap_unknown_block(b &cx.Element, ns string) cx.Node {
	carried := soap_carry(b)
	mut el := *carried.element()
	el.attrs << soap_a_bool('must-understand', soap_block_mu(b, ns))
	el.attrs << soap_a('role', soap_block_role(b, ns))
	return cx.mk_element(el)
}

fn soap_addressing_block(els []&cx.Element) !cx.Node {
	mut to := ''
	mut action := ''
	mut message_id := ''
	mut reply_to := ''
	mut relates_to := ''
	mut from := ''
	mut fault_to := ''
	mut actions := 0
	for e in els {
		local := saml_el_local(e)
		text := saml_text_of(e).trim_space()
		match local {
			'To' { to = text }
			'Action' {
				actions++
				action = text
			}
			'MessageID' { message_id = text }
			'RelatesTo' { relates_to = text }
			'ReplyTo' { reply_to = soap_address_of(e) }
			'From' { from = soap_address_of(e) }
			'FaultTo' { fault_to = soap_address_of(e) }
			else {}
		}
	}
	if actions > 1 {
		return soap_fail(soap_e_addressing, 'soap: ${actions} wsa:Action headers — WS-Addressing admits exactly one, and two is an ambiguity this module refuses rather than resolves')
	}
	return soap_el('addressing', [soap_a('name', 'Addressing'), soap_a('ns', soap_ns_wsa),
		soap_a('to', to), soap_a('action', action), soap_a('message-id', message_id),
		soap_a('reply-to', reply_to), soap_a('relates-to', relates_to),
		soap_a('from', from), soap_a('fault-to', fault_to)], [])
}

fn soap_address_of(e &cx.Element) string {
	for it in e.items {
		if it.is_element() && saml_el_is(it.element(), soap_ns_wsa, 'Address') {
			return saml_text_of(it.element()).trim_space()
		}
	}
	return saml_text_of(e).trim_space()
}

fn soap_security_block(b &cx.Element, ns string, role string) !cx.Node {
	mut members := []cx.Node{}
	for it in b.items {
		if !it.is_element() {
			continue
		}
		m := it.element()
		mns := saml_el_ns(m)
		local := saml_el_local(m)
		if mns == soap_ns_wsu && local == 'Timestamp' {
			members << soap_timestamp_of(m)
			continue
		}
		if mns == soap_ns_wsse && local == 'UsernameToken' {
			members << soap_username_token_of(m)!
			continue
		}
		if mns == soap_ns_wsse && local == 'BinarySecurityToken' {
			members << soap_bst_of(m)
			continue
		}
		if mns == soap_ns_dsig && local == 'Signature' {
			members << soap_signature_of(m)
			continue
		}
		// A member this module neither builds nor reads is CARRIED, never
		// dropped and never refused: the wrapping corpus puts a decoy inside
		// the Security header on purpose, and a reader that refused it could
		// not then refuse the signature's SCOPE, which is the real defect.
		members << soap_carry(m)
	}
	return soap_el('security', [soap_a('name', 'Security'), soap_a('ns', soap_ns_wsse),
		soap_a_bool('must-understand', soap_block_mu(b, ns)), soap_a('role', role)],
		members)
}

fn soap_timestamp_of(m &cx.Element) cx.Node {
	mut created := ''
	mut expires := ''
	for it in m.items {
		if !it.is_element() {
			continue
		}
		c := it.element()
		if saml_el_ns(c) != soap_ns_wsu {
			continue
		}
		match saml_el_local(c) {
			'Created' { created = saml_text_of(c).trim_space() }
			'Expires' { expires = saml_text_of(c).trim_space() }
			else {}
		}
	}
	id := soap_xattr(m, soap_ns_wsu, 'Id') or { '' }
	return soap_el('timestamp', [soap_a('name', 'Timestamp'), soap_a('created', created),
		soap_a('expires', expires), soap_a('id', id)], [])
}

fn soap_username_token_of(m &cx.Element) !cx.Node {
	mut username := ''
	mut nonce := ''
	mut created := ''
	mut pw_text := ''
	mut pw_digest := ''
	mut pw_forms := 0
	for it in m.items {
		if !it.is_element() {
			continue
		}
		c := it.element()
		if saml_el_ns(c) != soap_ns_wsse && saml_el_ns(c) != soap_ns_wsu {
			continue
		}
		local := saml_el_local(c)
		text := saml_text_of(c).trim_space()
		match local {
			'Username' { username = text }
			'Nonce' { nonce = text }
			'Created' { created = text }
			'Password' {
				pw_forms++
				t := soap_xattr(c, '', 'Type') or { soap_pw_text }
				if t == soap_pw_digest {
					pw_digest = text
				} else {
					pw_text = text
				}
			}
			else {}
		}
	}
	if pw_forms > 1 {
		return soap_fail(soap_e_token, 'soap: a UsernameToken carrying both a PasswordText and a PasswordDigest lets the receiver be talked out of the digest — one token, one password form')
	}
	if username == '' {
		return soap_fail(soap_e_token, 'soap: a UsernameToken carries a Username')
	}
	mode := if pw_digest != '' { 'digest' } else { 'plain' }
	pw_type := if pw_digest != '' { soap_pw_digest } else { soap_pw_text }
	return soap_el('username-token', [soap_a('name', 'UsernameToken'),
		soap_a('username', username), soap_a_atom('mode', mode),
		soap_a('password', pw_text), soap_a('password-type', pw_type),
		soap_a('password-digest', pw_digest), soap_a('nonce', nonce),
		soap_a('created', created)], [])
}

fn soap_bst_of(m &cx.Element) cx.Node {
	return soap_el('binary-security-token', [soap_a('name', 'BinarySecurityToken'),
		soap_a('id', soap_xattr(m, soap_ns_wsu, 'Id') or { '' }),
		soap_a('value-type', soap_xattr(m, '', 'ValueType') or { soap_x509v3 }),
		soap_a('encoding-type', soap_xattr(m, '', 'EncodingType') or { soap_b64binary }),
		soap_a('value', saml_text_of(m).trim_space())], [])
}

// soap_signature_of carries what a WS-Security signature IS, read off the
// document: a DETACHED reference from the Security header to the Body's
// wsu:Id, canonicalized exclusively and with NO enveloped-signature transform.
fn soap_signature_of(m &cx.Element) cx.Node {
	mut c14n := ''
	mut sig_method := ''
	mut sig_value := ''
	mut refs := []cx.Node{}
	for si in saml_children(m, soap_ns_dsig, 'SignedInfo') {
		s := si.element()
		for c in saml_children(s, soap_ns_dsig, 'CanonicalizationMethod') {
			c14n = saml_attr(c.element(), 'Algorithm') or { '' }
		}
		for sm in saml_children(s, soap_ns_dsig, 'SignatureMethod') {
			sig_method = saml_attr(sm.element(), 'Algorithm') or { '' }
		}
		for r in saml_children(s, soap_ns_dsig, 'Reference') {
			refs << soap_reference_of(r.element())
		}
	}
	for sv in saml_children(m, soap_ns_dsig, 'SignatureValue') {
		sig_value = saml_text_of(sv.element()).trim_space()
	}
	mut covers_body := false
	if refs.len == 1 {
		covers_body = true
	}
	mut items := refs.clone()
	items << soap_el('signature-value', [], [soap_str(sig_value)])
	return soap_el('signature', [soap_a('name', 'Signature'), soap_a('ns', soap_ns_dsig),
		soap_a('canonicalization', c14n), soap_a('signature-method', sig_method),
		soap_a_bool('covers-body', covers_body)], items)
}

fn soap_reference_of(r &cx.Element) cx.Node {
	uri := saml_attr(r, 'URI') or { '' }
	trimmed := if uri.starts_with('#') { uri[1..] } else { uri }
	mut transforms := []string{}
	for ts in saml_children(r, soap_ns_dsig, 'Transforms') {
		for t in saml_children(ts.element(), soap_ns_dsig, 'Transform') {
			transforms << (saml_attr(t.element(), 'Algorithm') or { '' })
		}
	}
	mut digest_method := ''
	for dm in saml_children(r, soap_ns_dsig, 'DigestMethod') {
		digest_method = saml_attr(dm.element(), 'Algorithm') or { '' }
	}
	mut digest_value := ''
	for dv in saml_children(r, soap_ns_dsig, 'DigestValue') {
		digest_value = saml_text_of(dv.element()).trim_space()
	}
	return soap_el('reference', [soap_a('uri', trimmed),
		soap_a('transforms', transforms.join(' ')), soap_a('digest-method', digest_method),
		soap_a('digest-value', digest_value)], [])
}

// ── the canonical form (§3.2) ────────────────────────────────────────────────
//
// Schema order — Header before Body, and inside Security the profile's own
// order — every element with an explicit end tag rather than self-closed,
// which is what exclusive C14N produces, and namespace declarations written
// where they are first used.
//
// `emit` is NOT the canonicalizer: the octets a signature is computed over are
// `saml_c14n_subtree`'s, never these.

struct SoapPrefixes {
mut:
	by_uri map[string]string
	used   map[string]bool
	n      int
}

fn soap_new_prefixes() SoapPrefixes {
	mut p := SoapPrefixes{}
	p.by_uri[soap_ns_11] = 'soap'
	p.by_uri[soap_ns_12] = 'env'
	p.by_uri[soap_ns_wsa] = 'wsa'
	p.by_uri[soap_ns_wsse] = 'wsse'
	p.by_uri[soap_ns_wsu] = 'wsu'
	p.by_uri[soap_ns_dsig] = 'ds'
	for _, v in p.by_uri {
		p.used[v] = true
	}
	return p
}

// prefix_for mints a prefix for a namespace the module has no fixed one for:
// the first letter of the URI's last `:`- or `/`-separated segment, which is
// what makes `urn:orders` read `o:` — disambiguated with a digit on collision.
// The rule is stated here because the octets are content-addressed and a
// minting that varied would move the address.
fn (mut p SoapPrefixes) prefix_for(uri string) string {
	if uri == '' {
		return ''
	}
	if have := p.by_uri[uri] {
		return have
	}
	mut seg := uri.trim_right('/')
	if seg.contains('/') {
		seg = seg.all_after_last('/')
	}
	if seg.contains(':') {
		seg = seg.all_after_last(':')
	}
	mut base := 'n'
	for i in 0 .. seg.len {
		c := seg[i]
		if (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) {
			base = seg[i..i + 1].to_lower()
			break
		}
	}
	mut candidate := base
	mut k := 1
	for p.used[candidate] {
		candidate = '${base}${k}'
		k++
	}
	p.used[candidate] = true
	p.by_uri[uri] = candidate
	return candidate
}

fn soap_xml_escape_text(s string) string {
	return s.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;')
}

fn soap_xml_escape_attr(s string) string {
	return s.replace('&', '&amp;').replace('<', '&lt;').replace('"', '&quot;')
}

struct SoapWriter {
mut:
	b        strings.Builder
	prefixes SoapPrefixes
	declared map[string]int // namespace -> the depth of the element that declared it
	depth    int
}

fn (mut w SoapWriter) open(ns string, local string, attrs []string) {
	pfx := w.prefixes.prefix_for(ns)
	qname := if pfx == '' { local } else { '${pfx}:${local}' }
	w.b.write_string('<')
	w.b.write_string(qname)
	w.depth++
	if ns != '' && !(ns in w.declared) {
		w.declared[ns] = w.depth
		w.b.write_string(' xmlns:${pfx}="${soap_xml_escape_attr(ns)}"')
	}
	for a in attrs {
		w.b.write_string(' ')
		w.b.write_string(a)
	}
	w.b.write_string('>')
}

fn (mut w SoapWriter) close(ns string, local string) {
	pfx := w.prefixes.prefix_for(ns)
	qname := if pfx == '' { local } else { '${pfx}:${local}' }
	w.b.write_string('</')
	w.b.write_string(qname)
	w.b.write_string('>')
	// A declaration is in scope for the element that makes it and nothing
	// after it: a sibling that uses the same namespace declares it again
	// (cx-home/cx-core-code#4 — a WS-Addressing header is several sibling
	// blocks in one namespace).
	mut gone := []string{}
	for k, d in w.declared {
		if d == w.depth {
			gone << k
		}
	}
	for k in gone {
		w.declared.delete(k)
	}
	w.depth--
}

fn (mut w SoapWriter) qattr(ns string, local string, value string) string {
	if ns == '' {
		return '${local}="${soap_xml_escape_attr(value)}"'
	}
	pfx := w.prefixes.prefix_for(ns)
	// An attribute in a namespace needs its declaration in scope; the element
	// that carries it declares it.
	return '${pfx}:${local}="${soap_xml_escape_attr(value)}"'
}

fn (mut w SoapWriter) element(el cx.Element) {
	ns := el.attr('ns')
	local := el.attr('name')
	mut attrs := []string{}
	mut extra_ns := []string{}
	for c in el.items {
		if c.is_element() && c.element_head().name == 'attribute' {
			ce := c.element()
			ans := ce.attr('ns')
			if ans != '' && !(ans in w.declared) {
				pfx := w.prefixes.prefix_for(ans)
				extra_ns << 'xmlns:${pfx}="${soap_xml_escape_attr(ans)}"'
				w.declared[ans] = w.depth + 1
			}
			attrs << w.qattr(ans, ce.attr('name'), ce.attr('value'))
		}
	}
	mut all := extra_ns.clone()
	all << attrs
	w.open(ns, local, all)
	for c in el.items {
		if c.is_element() {
			ce := c.element()
			if ce.name == 'attribute' {
				continue
			}
			w.element(*ce)
			continue
		}
		if soap_is_str(c) {
			w.b.write_string(soap_xml_escape_text(soap_text(c)))
		}
	}
	w.close(ns, local)
}

fn soap_emit(env cx.Node, opts cx.Node) !string {
	if !env.is_element() || env.element_head().name != 'envelope' {
		return soap_fail(soap_e_envelope, 'soap: emit takes the [envelope …] parse answers')
	}
	e := *env.element()
	version := e.attr('version')
	ns := if version == '1.2' { soap_ns_12 } else { soap_ns_11 }
	mut w := SoapWriter{
		b:        strings.new_builder(256)
		prefixes: soap_new_prefixes()
	}
	w.open(ns, 'Envelope', [])
	if h := soap_child(e, 'header') {
		if h.items.len > 0 {
			w.open(ns, 'Header', [])
			for blk in h.items {
				if blk.is_element() {
					w.block(*blk.element(), ns)
				}
			}
			w.close(ns, 'Header')
		}
	}
	w.open(ns, 'Body', [])
	if b := soap_child(e, 'body') {
		for c in b.items {
			if c.is_element() && c.element_head().name == 'element' {
				w.element(*c.element())
			}
		}
	}
	w.close(ns, 'Body')
	w.close(ns, 'Envelope')
	return w.b.str()
}

fn (mut w SoapWriter) block(b cx.Element, ns string) {
	match b.name {
		'element' {
			w.element(b)
		}
		'addressing' {
			w.wsa(b)
		}
		'security' {
			w.security(b, ns)
		}
		else {}
	}
}

fn (mut w SoapWriter) wsa(b cx.Element) {
	pairs := [['To', b.attr('to')], ['Action', b.attr('action')],
		['MessageID', b.attr('message-id')], ['RelatesTo', b.attr('relates-to')]]
	for p in pairs {
		if p[1] == '' {
			continue
		}
		w.open(soap_ns_wsa, p[0], [])
		w.b.write_string(soap_xml_escape_text(p[1]))
		w.close(soap_ns_wsa, p[0])
	}
	addrs := [['ReplyTo', b.attr('reply-to')], ['From', b.attr('from')],
		['FaultTo', b.attr('fault-to')]]
	for p in addrs {
		if p[1] == '' {
			continue
		}
		w.open(soap_ns_wsa, p[0], [])
		w.open(soap_ns_wsa, 'Address', [])
		w.b.write_string(soap_xml_escape_text(p[1]))
		w.close(soap_ns_wsa, 'Address')
		w.close(soap_ns_wsa, p[0])
	}
}

fn (mut w SoapWriter) security(b cx.Element, ns string) {
	mut attrs := []string{}
	if b.attr('must-understand') == 'true' {
		local := if ns == soap_ns_11 { 'mustUnderstand' } else { 'mustUnderstand' }
		val := if ns == soap_ns_11 { '1' } else { 'true' }
		attrs << w.qattr(ns, local, val)
	}
	if b.attr('role') != '' {
		local := if ns == soap_ns_11 { 'actor' } else { 'role' }
		attrs << w.qattr(ns, local, b.attr('role'))
	}
	w.open(soap_ns_wsse, 'Security', attrs)
	for m in b.items {
		if !m.is_element() {
			continue
		}
		me := *m.element()
		match me.name {
			'timestamp' { w.timestamp(me) }
			'username-token' { w.username_token(me) }
			'binary-security-token' { w.bst(me) }
			'signature' { w.b.write_string(me.attr('xml')) }
			'element' { w.element(me) }
			else {}
		}
	}
	w.close(soap_ns_wsse, 'Security')
}

fn (mut w SoapWriter) timestamp(t cx.Element) {
	mut attrs := []string{}
	if t.attr('id') != '' {
		attrs << w.qattr(soap_ns_wsu, 'Id', t.attr('id'))
	}
	w.open(soap_ns_wsu, 'Timestamp', attrs)
	for p in [['Created', t.attr('created')], ['Expires', t.attr('expires')]] {
		if p[1] == '' {
			continue
		}
		w.open(soap_ns_wsu, p[0], [])
		w.b.write_string(soap_xml_escape_text(p[1]))
		w.close(soap_ns_wsu, p[0])
	}
	w.close(soap_ns_wsu, 'Timestamp')
}

fn (mut w SoapWriter) username_token(t cx.Element) {
	mut attrs := []string{}
	if t.attr('id') != '' {
		attrs << w.qattr(soap_ns_wsu, 'Id', t.attr('id'))
	}
	w.open(soap_ns_wsse, 'UsernameToken', attrs)
	w.open(soap_ns_wsse, 'Username', [])
	w.b.write_string(soap_xml_escape_text(t.attr('username')))
	w.close(soap_ns_wsse, 'Username')
	if t.attr('mode') == 'digest' {
		w.open(soap_ns_wsse, 'Password', [w.qattr('', 'Type', soap_pw_digest)])
		w.b.write_string(soap_xml_escape_text(t.attr('password-digest')))
		w.close(soap_ns_wsse, 'Password')
		w.open(soap_ns_wsse, 'Nonce', [])
		w.b.write_string(soap_xml_escape_text(t.attr('nonce')))
		w.close(soap_ns_wsse, 'Nonce')
		w.open(soap_ns_wsu, 'Created', [])
		w.b.write_string(soap_xml_escape_text(t.attr('created')))
		w.close(soap_ns_wsu, 'Created')
	} else {
		w.open(soap_ns_wsse, 'Password', [w.qattr('', 'Type', soap_pw_text)])
		w.b.write_string(soap_xml_escape_text(t.attr('password')))
		w.close(soap_ns_wsse, 'Password')
	}
	w.close(soap_ns_wsse, 'UsernameToken')
}

fn (mut w SoapWriter) bst(t cx.Element) {
	mut attrs := [w.qattr('', 'ValueType', t.attr('value-type')),
		w.qattr('', 'EncodingType', t.attr('encoding-type'))]
	if t.attr('id') != '' {
		attrs << w.qattr(soap_ns_wsu, 'Id', t.attr('id'))
	}
	w.open(soap_ns_wsse, 'BinarySecurityToken', attrs)
	w.b.write_string(soap_xml_escape_text(t.attr('value')))
	w.close(soap_ns_wsse, 'BinarySecurityToken')
}

// ── envelope, headers, outcome, fault ────────────────────────────────────────

fn soap_envelope_build(body cx.Node, opts cx.Node) !cx.Node {
	if !body.is_element() {
		return soap_fail(soap_e_envelope, 'soap: envelope takes the body ELEMENT the call carries')
	}
	v := soap_opt_str(opts, 'version')
	version := if v == '1.2' || v == ':1.2' { '1.2' } else { '1.1' }
	mut items := []cx.Node{}
	if hs := soap_map_get(opts, 'header') {
		blocks := soap_items_of(hs)
		if blocks.len > 0 {
			items << soap_el('header', [], blocks)
		}
	}
	items << soap_el('body', [], [body])
	return soap_el('envelope', [soap_a_atom('version', version)], items)
}

fn soap_envelope_el(n cx.Node) !cx.Element {
	if !n.is_element() || n.element_head().name != 'envelope' {
		return soap_fail(soap_e_envelope, 'soap: expected the [envelope …] parse answers')
	}
	return *n.element()
}

fn soap_headers(n cx.Node, opts cx.Node) !cx.Node {
	e := soap_envelope_el(n)!
	mut understood := map[string]bool{}
	if u := soap_map_get(opts, 'understood') {
		for it in soap_items_of(u) {
			understood[soap_text(it)] = true
		}
	}
	h := soap_child(e, 'header') or { return soap_seq([]) }
	mut out := []cx.Node{}
	for blk in h.items {
		if !blk.is_element() {
			continue
		}
		b := *blk.element()
		role := b.attr('role')
		if !soap_targets_this_node(role, e.attr('version')) {
			continue
		}
		// This module IMPLEMENTS WS-Addressing and WS-Security, so it
		// understands them by construction; every other block is the caller's
		// to declare.
		known := b.name == 'addressing' || b.name == 'security'
		if !known && b.attr('must-understand') == 'true' {
			key := soap_expanded(b.attr('ns'), b.attr('name'))
			if !(key in understood) {
				return soap_fail(soap_e_mu, 'soap: the header block `${key}` is marked mustUnderstand and this caller did not declare it understood — a node that silently ignored it would have processed the message under semantics it did not implement')
			}
		}
		out << blk
	}
	return soap_seq(out)
}

fn soap_targets_this_node(role string, version string) bool {
	if role == '' {
		return true
	}
	if version == '1.1' {
		return role == soap_role_next_11
	}
	return role == soap_role_next_12 || role == soap_role_ultimate_12
}

fn soap_body_children(e cx.Element) []cx.Element {
	b := soap_child(e, 'body') or { return []cx.Element{} }
	mut out := []cx.Element{}
	for c in b.items {
		if c.is_element() && c.element_head().name == 'element' {
			out << *c.element()
		}
	}
	return out
}

fn soap_env_ns(e cx.Element) string {
	return if e.attr('version') == '1.2' { soap_ns_12 } else { soap_ns_11 }
}

fn soap_fault_child(e cx.Element) ?cx.Element {
	ns := soap_env_ns(e)
	for c in soap_body_children(e) {
		if c.attr('name') == 'Fault' && c.attr('ns') == ns {
			return c
		}
	}
	return none
}

fn soap_outcome(n cx.Node) !cx.Node {
	e := soap_envelope_el(n)!
	kids := soap_body_children(e)
	ns := soap_env_ns(e)
	// There are two arms and no third: SOAP admits no half-answer, which is
	// the one place this kind is SIMPLER than kind=graphql.
	state := if kids.len == 1 && kids[0].attr('name') == 'Fault' && kids[0].attr('ns') == ns {
		'fault'
	} else {
		'ok'
	}
	return soap_el('outcome', [soap_a_atom('state', state)], [])
}

fn soap_carried_kids(el cx.Element, ns string, local string) []cx.Element {
	mut out := []cx.Element{}
	for c in el.items {
		if c.is_element() && c.element_head().name == 'element' {
			ce := *c.element()
			if ce.attr('name') == local && ce.attr('ns') == ns {
				out << ce
			}
		}
	}
	return out
}

fn soap_carried_text(el cx.Element) string {
	mut b := strings.new_builder(32)
	soap_carried_text_into(el, mut b)
	return b.str()
}

fn soap_carried_text_into(el cx.Element, mut b strings.Builder) {
	for c in el.items {
		if c.is_element() {
			ce := *c.element()
			if ce.name == 'element' {
				soap_carried_text_into(ce, mut b)
			}
			continue
		}
		if soap_is_str(c) {
			b.write_string(soap_text(c))
		}
	}
}

fn soap_carried_attr(el cx.Element, ns string, local string) string {
	for c in el.items {
		if c.is_element() && c.element_head().name == 'attribute' {
			ce := c.element()
			if ce.attr('name') == local && ce.attr('ns') == ns {
				return ce.attr('value')
			}
		}
	}
	return ''
}

const soap_fault_words = ['Sender', 'Receiver', 'MustUnderstand', 'VersionMismatch',
	'DataEncodingUnknown']

fn soap_normalize_11(local string) ?string {
	return match local {
		'Client' { 'sender' }
		// The one pair a reader gets backwards: Server sounds like the
		// sender's fault and is not.
		'Server' { 'receiver' }
		'MustUnderstand' { 'must-understand' }
		'VersionMismatch' { 'version-mismatch' }
		else { none }
	}
}

fn soap_normalize_12(local string) ?string {
	return match local {
		'Sender' { 'sender' }
		'Receiver' { 'receiver' }
		'MustUnderstand' { 'must-understand' }
		'VersionMismatch' { 'version-mismatch' }
		'DataEncodingUnknown' { 'data-encoding-unknown' }
		else { none }
	}
}

fn soap_fault(n cx.Node, opts cx.Node) !cx.Node {
	e := soap_envelope_el(n)!
	ns := soap_env_ns(e)
	kids := soap_body_children(e)
	mut faults := 0
	for c in kids {
		if c.attr('name') == 'Fault' && c.attr('ns') == ns {
			faults++
		}
	}
	if faults == 0 {
		return soap_fail(soap_e_fault_invalid, 'soap: this envelope carries no Fault — `outcome` is the question that has an answer for every envelope')
	}
	if kids.len != 1 {
		return soap_fail(soap_e_fault_invalid, 'soap: a Fault is the Body\'s ONLY child; an envelope carrying a Fault beside a result is both a failure and a success, and the classification would depend on which child the vendor wrote first')
	}
	f := kids[0]
	mut prefixes := map[string]string{}
	if src := soap_src_doc(e) {
		soap_prefix_map(src.root, mut prefixes)
	}
	mut soap_code := ''
	mut subcode := ''
	mut reason := ''
	mut node_attr := ''
	mut role_attr := ''
	mut detail_items := []cx.Node{}
	if ns == soap_ns_11 {
		// SOAP 1.1's fault children are UNQUALIFIED — in no namespace at all.
		codes := soap_carried_kids(f, '', 'faultcode')
		if codes.len == 0 {
			return soap_fail(soap_e_fault_invalid, 'soap: the Fault carries no faultcode — a failure nothing can classify')
		}
		q := soap_carried_text(codes[0]).trim_space()
		curi, clocal := soap_expand_qname(q, prefixes, '')
		if curi != soap_ns_11 {
			return soap_fail(soap_e_fault_invalid, 'soap: faultcode `${q}` does not name a code in the SOAP 1.1 envelope namespace')
		}
		soap_code = soap_normalize_11(clocal) or {
			return soap_fail(soap_e_fault_invalid, 'soap: faultcode `${q}` is outside SOAP 1.1\'s four codes')
		}
		strings_ := soap_carried_kids(f, '', 'faultstring')
		if strings_.len == 0 {
			return soap_fail(soap_e_fault_invalid, 'soap: the Fault carries no faultstring')
		}
		reason = soap_carried_text(strings_[0]).trim_space()
		for a in soap_carried_kids(f, '', 'faultactor') {
			role_attr = soap_carried_text(a).trim_space()
		}
		for d in soap_carried_kids(f, '', 'detail') {
			for c in d.items {
				if c.is_element() && c.element_head().name == 'element' {
					detail_items << c
				}
			}
		}
	} else {
		code_els := soap_carried_kids(f, ns, 'Code')
		if code_els.len == 0 {
			return soap_fail(soap_e_fault_invalid, 'soap: the Fault carries no Code')
		}
		values := soap_carried_kids(code_els[0], ns, 'Value')
		if values.len == 0 {
			return soap_fail(soap_e_fault_invalid, 'soap: the Fault\'s Code carries no Value')
		}
		q := soap_carried_text(values[0]).trim_space()
		curi, clocal := soap_expand_qname(q, prefixes, '')
		if curi != ns || clocal !in soap_fault_words {
			// 1.2's Code/Value is a CLOSED set of five, and a vendor's own word
			// belongs in the Subcode where this module carries it verbatim.
			return soap_fail(soap_e_fault_invalid, 'soap: Code/Value `${q}` is outside SOAP 1.2\'s closed five — a vendor\'s own word belongs in the Subcode')
		}
		soap_code = soap_normalize_12(clocal) or {
			return soap_fail(soap_e_fault_invalid, 'soap: Code/Value `${q}` is outside SOAP 1.2\'s closed five')
		}
		for sc in soap_carried_kids(code_els[0], ns, 'Subcode') {
			for sv in soap_carried_kids(sc, ns, 'Value') {
				sq := soap_carried_text(sv).trim_space()
				suri, slocal := soap_expand_qname(sq, prefixes, '')
				subcode = soap_expanded(suri, slocal)
			}
		}
		reasons := soap_carried_kids(f, ns, 'Reason')
		if reasons.len == 0 {
			return soap_fail(soap_e_fault_invalid, 'soap: the Fault carries no Reason')
		}
		texts := soap_carried_kids(reasons[0], ns, 'Text')
		if texts.len == 0 {
			return soap_fail(soap_e_fault_invalid, 'soap: the Fault\'s Reason carries no Text')
		}
		want := soap_opt_str(opts, 'lang')
		// The first Text is the fallback, STATED rather than left to document
		// order: a reader that took the first hands an operator a message in
		// whichever language the vendor listed first.
		reason = soap_carried_text(texts[0]).trim_space()
		if want != '' {
			for t in texts {
				if soap_carried_attr(t, saml_xml_ns_uri, 'lang') == want {
					reason = soap_carried_text(t).trim_space()
					break
				}
			}
		}
		for nn in soap_carried_kids(f, ns, 'Node') {
			node_attr = soap_carried_text(nn).trim_space()
		}
		for rr in soap_carried_kids(f, ns, 'Role') {
			role_attr = soap_carried_text(rr).trim_space()
		}
		for d in soap_carried_kids(f, ns, 'Detail') {
			for c in d.items {
				if c.is_element() && c.element_head().name == 'element' {
					detail_items << c
				}
			}
		}
	}
	mut items := []cx.Node{}
	items << soap_el('detail', [], detail_items)
	return soap_el('err', [soap_a('code', 'cx-err:CXER${soap_e_fault}'),
		soap_a('message', 'E_SOAP_FAULT: ${reason}'), soap_a_atom('soap-code', soap_code),
		soap_a('subcode', subcode), soap_a('reason', reason), soap_a('node', node_attr),
		soap_a('role', role_attr)], items)
}

// soap_src_doc re-reads the octets `parse` carried. The reader is
// deterministic, so the tree is the one `parse` walked — and it is the tree the
// signature was computed over, which a re-emission would not be.
fn soap_src_doc(e cx.Element) ?SamlXmlDoc {
	src := e.attr('src')
	if src == '' {
		return none
	}
	return saml_read(src, SamlLimits{}) or { return none }
}

// ── WS-Addressing (§2.4) ─────────────────────────────────────────────────────

fn soap_addressing_clean(v string, what string) !string {
	for i in 0 .. v.len {
		c := v[i]
		if c == `\r` || c == `\n` || c == 0 {
			return soap_fail(soap_e_addressing, 'soap: ${what} carries a CR, an LF or a NUL — the header-injection class read at this module\'s layer')
		}
	}
	return v
}

fn soap_is_absolute_iri(v string) bool {
	idx := v.index(':') or { return false }
	if idx == 0 {
		return false
	}
	for i in 0 .. idx {
		c := v[i]
		ok := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
			|| c == `+` || c == `-` || c == `.`
		if !ok {
			return false
		}
	}
	first := v[0]
	return (first >= `a` && first <= `z`) || (first >= `A` && first <= `Z`)
}

fn soap_addressing(args cx.Node) !cx.Node {
	to := soap_addressing_clean(soap_opt_str(args, 'to'), 'To')!
	action := soap_addressing_clean(soap_opt_str(args, 'action'), 'Action')!
	message_id := soap_addressing_clean(soap_opt_str(args, 'message-id'), 'MessageID')!
	mut reply_to := soap_addressing_clean(soap_opt_str(args, 'reply-to'), 'ReplyTo')!
	relates_to := soap_addressing_clean(soap_opt_str(args, 'relates-to'), 'RelatesTo')!
	from := soap_addressing_clean(soap_opt_str(args, 'from'), 'From')!
	fault_to := soap_addressing_clean(soap_opt_str(args, 'fault-to'), 'FaultTo')!
	if action == '' {
		return soap_fail(soap_e_addressing, 'soap: an addressing header carries an Action')
	}
	if message_id != '' && !soap_is_absolute_iri(message_id) {
		return soap_fail(soap_e_addressing, 'soap: MessageID `${message_id}` is not an absolute IRI — it is what RelatesTo correlates against and what the kit\'s audit record carries across hops, and a value that is not one correlates with nothing')
	}
	if relates_to != '' && !soap_is_absolute_iri(relates_to) {
		return soap_fail(soap_e_addressing, 'soap: RelatesTo `${relates_to}` is not an absolute IRI')
	}
	if reply_to == '' {
		// A request/response binding over http has nowhere else to reply to.
		reply_to = soap_anonymous
	}
	return soap_el('addressing', [soap_a('name', 'Addressing'), soap_a('ns', soap_ns_wsa),
		soap_a('to', to), soap_a('action', action), soap_a('message-id', message_id),
		soap_a('reply-to', reply_to), soap_a('relates-to', relates_to),
		soap_a('from', from), soap_a('fault-to', fault_to)], [])
}

fn soap_action(n cx.Node, opts cx.Node) !cx.Node {
	e := soap_envelope_el(n)!
	h := soap_child(e, 'header') or {
		return soap_fail(soap_e_addressing, 'soap: the envelope carries no addressing header and therefore no Action')
	}
	a := soap_child(h, 'addressing') or {
		return soap_fail(soap_e_addressing, 'soap: the envelope carries no wsa:Action')
	}
	action := a.attr('action')
	if action == '' {
		return soap_fail(soap_e_addressing, 'soap: the envelope carries no wsa:Action')
	}
	if soap_opt_has(opts, 'soap-action') {
		want := soap_opt_str(opts, 'soap-action')
		if want != action {
			// A gateway dispatches on the transport header and the service on
			// the envelope, so a document carrying two is one that two hops
			// read as two different calls.
			return soap_fail(soap_e_addressing, 'soap: the transport says the action is `${want}` and the envelope says `${action}` — two hops would read one message as two different calls')
		}
	}
	return soap_str(action)
}

// ── WS-Security's four members (§2.5) ────────────────────────────────────────

fn soap_security(members cx.Node, opts cx.Node) !cx.Node {
	list := soap_items_of(members)
	// The profile's own order: a receiver processes the block's children in
	// document order, so the timestamp and the token precede the signature that
	// covers them.
	order := ['timestamp', 'binary-security-token', 'username-token', 'signature']
	mut out := []cx.Node{}
	for want in order {
		for m in list {
			if m.is_element() && m.element_head().name == want {
				out << m
			}
		}
	}
	for m in list {
		if !m.is_element() {
			continue
		}
		if m.element_head().name in order {
			continue
		}
		out << m
	}
	return soap_el('security', [soap_a('name', 'Security'), soap_a('ns', soap_ns_wsse),
		soap_a_bool('must-understand', soap_opt_true(opts, 'must-understand')),
		soap_a('role', soap_opt_str(opts, 'role'))], out)
}

fn soap_username_token(args cx.Node) !cx.Node {
	mut username := soap_opt_str(args, 'username')
	mut password := soap_opt_str(args, 'password')
	// A password a deployment binds arrives as the secrets seam's SECRET
	// (RULED: SEC-1): it is CONSUMED here, at the digest, and never handed
	// back — the token carries a digest of it and no password. A binding's
	// one credential for a UsernameToken names the pair `user:password`, so
	// with no username= the pair is split where it is consumed
	// (cx-home/cx-core-code#5; connector.md §3.12.6).
	mut sealed := false
	if pw := soap_map_get(args, 'password') {
		if inner := secret_consume(pw) {
			sealed = true
			password = soap_text(inner)
			if username == '' {
				if i := password.index(':') {
					username = password[..i]
					password = password[i + 1..]
				}
			}
		}
	}
	if username == '' {
		return soap_fail(soap_e_token, 'soap: a UsernameToken carries a Username')
	}
	mut mode := soap_opt_str(args, 'mode')
	if mode.starts_with(':') {
		mode = mode[1..]
	}
	if mode == '' {
		mode = 'plain'
	}
	if mode != 'plain' && mode != 'digest' {
		return soap_fail(soap_e_token, 'soap: a UsernameToken is :plain or :digest, never `${mode}`')
	}
	if mode == 'plain' && sealed {
		return soap_fail(soap_e_token, 'soap: a :plain UsernameToken carries its password, and a password the secrets seam resolved is consumed and never handed back to the program — the :digest form is the one a bound credential builds (SEC-1)')
	}
	if mode == 'plain' {
		return soap_el('username-token', [soap_a('name', 'UsernameToken'),
			soap_a('username', username), soap_a_atom('mode', 'plain'),
			soap_a('password', password), soap_a('password-type', soap_pw_text),
			soap_a('password-digest', ''), soap_a('nonce', ''), soap_a('created', '')],
			[])
	}
	nonce := soap_opt_str(args, 'nonce')
	created := soap_opt_str(args, 'created')
	if nonce == '' || created == '' {
		// This module has NO entropy and NO clock, so the nonce and the instant
		// are arguments the caller supplies; a digest asked for without them is
		// a refusal rather than a value drawn from somewhere.
		return soap_fail(soap_e_token, 'soap: a :digest UsernameToken needs its nonce and its created instant — this module draws neither')
	}
	raw := base64.decode(nonce)
	if raw.len == 0 && nonce != '' {
		return soap_fail(soap_e_token, 'soap: the Nonce is not base64')
	}
	if raw.len > soap_max_nonce_bytes {
		return soap_fail(soap_e_token, 'soap: the Nonce is ${raw.len} bytes, over the bound ${soap_max_nonce_bytes}')
	}
	// The profile fixes the digest: Base64(SHA-1(nonce ‖ created ‖ password))
	// over the DECODED nonce — a digest over the base64 TEXT is the classic
	// interop failure. This is a digest and not a signature over signed
	// content (RULED: 1456-a), and it reaches SHA-1 through this single caller.
	mut buf := []u8{}
	buf << raw
	buf << created.bytes()
	buf << password.bytes()
	digest := base64.encode(crypto_sha1_sum(buf))
	return soap_el('username-token', [soap_a('name', 'UsernameToken'),
		soap_a('username', username), soap_a_atom('mode', 'digest'), soap_a('password', ''),
		soap_a('password-type', soap_pw_digest), soap_a('password-digest', digest),
		soap_a('nonce', nonce), soap_a('created', created)], [])
}

fn soap_timestamp(args cx.Node) !cx.Node {
	created := soap_opt_str(args, 'created')
	expires := soap_opt_str(args, 'expires')
	if created == '' {
		return soap_fail(soap_e_timestamp, 'soap: a Timestamp carries a Created')
	}
	if expires != '' {
		c := saml_instant(created) or {
			return soap_fail(soap_e_timestamp, 'soap: Created `${created}` is not an xs:dateTime')
		}
		x := saml_instant(expires) or {
			return soap_fail(soap_e_timestamp, 'soap: Expires `${expires}` is not an xs:dateTime')
		}
		if x < c {
			// A window that runs backwards is not a window, and a checker that
			// compared only against now would accept it for every instant
			// outside it.
			return soap_fail(soap_e_timestamp, 'soap: Created is after Expires — a window that runs backwards is not a window')
		}
		if (x - c) / 1000000000 > soap_max_window_s {
			return soap_fail(soap_e_timestamp, 'soap: the window is wider than the ${soap_max_window_s}s bound — a very wide window is a replay window, and a receiver that dedups on the nonce holds its index for exactly as long')
		}
	}
	return soap_el('timestamp', [soap_a('name', 'Timestamp'), soap_a('created', created),
		soap_a('expires', expires), soap_a('id', soap_opt_str(args, 'id'))], [])
}

fn soap_timestamp_check(n cx.Node, now cx.Node, opts cx.Node) !cx.Node {
	e := soap_envelope_el(n)!
	skew := soap_opt_bound(opts, 'max-skew', soap_max_skew_s, soap_e_timestamp)!
	require_expires := soap_opt_true(opts, 'require-expires')
	h := soap_child(e, 'header') or {
		return soap_fail(soap_e_timestamp, 'soap: the envelope carries no Security header and therefore no Timestamp')
	}
	s := soap_child(h, 'security') or {
		return soap_fail(soap_e_timestamp, 'soap: the envelope carries no Security header and therefore no Timestamp')
	}
	t := soap_child(s, 'timestamp') or {
		return soap_fail(soap_e_timestamp, 'soap: the Security header carries no Timestamp')
	}
	now_s := soap_text(now)
	now_ns := saml_instant(now_s) or {
		return soap_fail(soap_e_timestamp, 'soap: `${now_s}` is not an xs:dateTime — timestamp-check takes the instant as an ARGUMENT, which is why a window that closed in 2026 grades identically in 2046')
	}
	created := t.attr('created')
	expires := t.attr('expires')
	if expires == '' && require_expires {
		return soap_fail(soap_e_timestamp, 'soap: the Timestamp carries no Expires and this caller required one')
	}
	skew_ns := i64(skew) * 1000000000
	if created != '' {
		c := saml_instant(created) or {
			return soap_fail(soap_e_timestamp, 'soap: Created `${created}` is not an xs:dateTime')
		}
		if now_ns < c - skew_ns {
			return soap_fail(soap_e_timestamp, 'soap: ${now_s} is before the window opened at ${created} (skew ${skew}s)')
		}
	}
	if expires != '' {
		x := saml_instant(expires) or {
			return soap_fail(soap_e_timestamp, 'soap: Expires `${expires}` is not an xs:dateTime')
		}
		if now_ns > x + skew_ns {
			return soap_fail(soap_e_timestamp, 'soap: ${now_s} is past the window that closed at ${expires} (skew ${skew}s) — a replayed envelope is a valid envelope, and its own window is what makes it stale')
		}
	}
	return soap_el('ok', [], [])
}

fn soap_bst(args cx.Node) !cx.Node {
	cert := soap_opt_str(args, 'certificate')
	if cert == '' {
		return soap_fail(soap_e_token, 'soap: a BinarySecurityToken carries the certificate')
	}
	value := soap_strip_pem(cert)
	return soap_el('binary-security-token', [soap_a('name', 'BinarySecurityToken'),
		soap_a('id', soap_opt_str(args, 'id')), soap_a('value-type', soap_x509v3),
		soap_a('encoding-type', soap_b64binary), soap_a('value', value)], [])
}

// soap_strip_pem strips the armor the same way saml.md §3.1 strips a
// KeyDescriptor's: a certificate enters as PEM or as bare base64 DER and the
// token carries the bare base64 either way.
fn soap_strip_pem(s string) string {
	if !s.contains('-----BEGIN') {
		mut clean := []u8{}
		for b in s.bytes() {
			if b != ` ` && b != `\t` && b != `\n` && b != `\r` {
				clean << b
			}
		}
		return clean.bytestr()
	}
	mut out := []u8{}
	for line in s.split('\n') {
		l := line.trim_space()
		if l.starts_with('-----') {
			continue
		}
		out << l.bytes()
	}
	return out.bytestr()
}

// ── the signature over the Body (§2.6) ───────────────────────────────────────

fn soap_body_id(e cx.Element) string {
	src := soap_src_doc(e) or { return '' }
	root := src.root.element()
	ns := soap_env_ns(e)
	for it in root.items {
		if it.is_element() && saml_el_is(it.element(), ns, 'Body') {
			return soap_xattr(it.element(), soap_ns_wsu, 'Id') or { '' }
		}
	}
	return ''
}

fn soap_sign(n cx.Node, key cx.Node, opts cx.Node) !cx.Node {
	e := soap_envelope_el(n)!
	body_id := soap_body_id(e)
	if body_id == '' {
		// sign checks the DOCUMENT before it touches the key, so this refusal
		// is the same refusal for every key.
		return soap_fail(soap_e_sig_scope, 'soap: the Body carries no wsu:Id — there is nothing a Reference can name, and a signer that invented one would be signing a document the caller cannot reproduce')
	}
	xml := soap_emit(n, opts)!
	mut entries := []cx.MapEntry{}
	entries << cx.mk_entry('references', cx.mk_sequence_node(cx.SequenceNode{
		items: [soap_str(body_id)]
	}))
	for k in ['digest', 'key-info', 'certificate', 'inclusive-ns'] {
		if v := soap_map_get(opts, k) {
			entries << cx.mk_entry(k, v)
		}
	}
	// The detached mode answers the ds:Signature ALONE and places nothing —
	// WS-Security's wsse:Security header is this module's, not the signer's
	// (crypto.md §3.11.1, #1502).
	signed := crypto_xml_sign([soap_str(xml), key, cx.mk_map(entries)])
	if is_err_value(signed) {
		// crypto's refusal propagates UNCHANGED rather than being re-coded in
		// this band: one refusal, one code, whichever layer counted.
		return error('!${cx.scalar_value_str_public(signed.element().attrs[0].value)}|${soap_render_err_message(signed)}')
	}
	sig_xml := soap_text(signed)
	placed := soap_place_signature(xml, sig_xml, soap_env_ns(e))!
	return soap_parse(placed, cx.mk_null())
}

fn soap_render_err_message(n cx.Node) string {
	if !n.is_element() {
		return ''
	}
	for a in n.element().attrs {
		if a.name == 'message' {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

// soap_place_signature puts the minted ds:Signature inside the Security header,
// creating the header and the block when the document carries none.
fn soap_place_signature(xml string, sig string, ns string) !string {
	pfx := if ns == soap_ns_11 { 'soap' } else { 'env' }
	sec_open := '<wsse:Security xmlns:wsse="${soap_ns_wsse}">'
	if xml.contains('<wsse:Security') {
		idx := xml.index('</wsse:Security>') or {
			return soap_fail(soap_e_security, 'soap: the Security header is not closed')
		}
		return xml[..idx] + sig + xml[idx..]
	}
	header_open := '<${pfx}:Header>'
	if xml.contains(header_open) {
		idx := xml.index('</${pfx}:Header>') or {
			return soap_fail(soap_e_envelope, 'soap: the Header is not closed')
		}
		return xml[..idx] + sec_open + sig + '</wsse:Security>' + xml[idx..]
	}
	body_at := xml.index('<${pfx}:Body') or {
		return soap_fail(soap_e_envelope, 'soap: the envelope carries no Body')
	}
	return xml[..body_at] + header_open + sec_open + sig + '</wsse:Security></${pfx}:Header>' +
		xml[body_at..]
}

fn soap_verify(n cx.Node, keys cx.Node, opts cx.Node) !cx.Node {
	e := soap_envelope_el(n)!
	require := soap_opt_str(opts, 'require')
	if require != '' && require != 'body' && require != ':body' {
		return soap_fail(soap_e_sig_scope, 'soap: opts.require names the node the signature must cover, and :body is the only one this module admits')
	}
	h := soap_child(e, 'header') or {
		return soap_fail(soap_e_sig_invalid, 'soap: the envelope carries no signature — "verified nothing" must not look like "verified"')
	}
	s := soap_child(h, 'security') or {
		return soap_fail(soap_e_sig_invalid, 'soap: the envelope carries no Security header and therefore no signature')
	}
	sig := soap_child(s, 'signature') or {
		return soap_fail(soap_e_sig_invalid, 'soap: the envelope carries no signature — verify answers the verified Body or it refuses')
	}
	refs := soap_kids(sig, 'reference')
	if refs.len != 1 {
		return soap_fail(soap_e_sig_scope, 'soap: the signature carries ${refs.len} References — one Reference, over the Body, and no second one; a SignedInfo carrying none signs nothing and two are two statements about what was signed')
	}
	ref := refs[0]
	// The transform algebra is where XML-DSig implementations die: exclusive
	// C14N alone, and every other transform refused with its own code.
	if sig.attr('canonicalization') != soap_alg_exc_c14n {
		return soap_fail(soap_e_sig_transform, 'soap: CanonicalizationMethod `${sig.attr('canonicalization')}` — a detached Reference admits exclusive C14N alone')
	}
	for t in ref.attr('transforms').split(' ') {
		if t == '' {
			continue
		}
		if t != soap_alg_exc_c14n {
			extra := if t == soap_alg_str_transform {
				' — the STR-Transform dereferences a SecurityTokenReference and canonicalizes whatever it points at, which is an indirection an attacker chooses'
			} else {
				''
			}
			return soap_fail(soap_e_sig_transform, 'soap: Transform `${t}` is outside exclusive C14N${extra}')
		}
	}
	body_id := soap_body_id(e)
	if body_id == '' {
		return soap_fail(soap_e_sig_scope, 'soap: the Body carries no wsu:Id, so no Reference can name it')
	}
	if ref.attr('uri') != body_id {
		// Correct about the cryptography and wrong about the message.
		return soap_fail(soap_e_sig_scope, 'soap: the Reference names `${ref.attr('uri')}` and the Body is `${body_id}` — the signature does not cover the Body')
	}
	doc := soap_src_doc(e) or {
		return soap_fail(soap_e_sig_invalid, 'soap: this envelope carries no source octets to verify — verify reads the octets that were signed and never a re-emission')
	}
	matches := soap_by_wsu_id(doc.root, body_id)
	if matches.len == 0 {
		return soap_fail(soap_e_sig_scope, 'soap: the Reference URI="#${body_id}" resolves to no element')
	}
	if matches.len > 1 {
		// Ambiguity is refused rather than resolved by a rule, because every
		// rule for resolving it is a rule an attacker can aim at.
		return soap_fail(soap_e_sig_scope, 'soap: the wsu:Id `${body_id}` occurs on ${matches.len} nodes — the verified node and the consumed node could differ')
	}
	target := matches[0].element()
	ns := soap_env_ns(e)
	if !saml_el_is(target, ns, 'Body') {
		return soap_fail(soap_e_sig_scope, 'soap: the Reference names <${target.name}>, which is not the Body')
	}
	dig_hash := saml_digest_alg_opt(ref.attr('digest-method'), false) or {
		return soap_fail(soap_e_sig_transform, 'soap: DigestMethod `${ref.attr('digest-method')}` is not on the roster')
	}
	expected := saml_b64(ref.attr('digest-value')) or {
		return soap_fail(soap_e_sig_invalid, 'soap: DigestValue is not base64')
	}
	canon := saml_c14n_subtree(&doc, target, []string{}, unsafe { nil }) or {
		return soap_fail(soap_e_sig_invalid, 'soap: the Body is not reachable from the document element')
	}
	if !saml_ct_equal(saml_digest(dig_hash, canon.bytes()), expected) {
		return soap_fail(soap_e_sig_invalid, 'soap: the DigestValue does not match the canonical Body — the content the Reference names is not the content that was signed')
	}
	sig_el := soap_source_signature(doc) or {
		return soap_fail(soap_e_sig_invalid, 'soap: the source carries no ds:Signature')
	}
	soap_check_signature_value(&doc, sig_el, keys)!
	// The verified node IS the consumed node (I-6): the answer is the Body.
	b := soap_child(e, 'body') or {
		return soap_fail(soap_e_envelope, 'soap: the envelope carries no body')
	}
	return cx.mk_element(b)
}

fn soap_by_wsu_id(n cx.Node, id string) []cx.Node {
	mut out := []cx.Node{}
	soap_collect_wsu_id(n, id, mut out)
	return out
}

fn soap_collect_wsu_id(n cx.Node, id string, mut out []cx.Node) {
	if !n.is_element() {
		return
	}
	el := n.element()
	if v := soap_xattr(el, soap_ns_wsu, 'Id') {
		if v == id {
			out << n
		}
	}
	for it in el.items {
		soap_collect_wsu_id(it, id, mut out)
	}
}

fn soap_source_signature(doc SamlXmlDoc) ?&cx.Element {
	return soap_find_el(doc.root, soap_ns_dsig, 'Signature')
}

fn soap_find_el(n cx.Node, ns string, local string) ?&cx.Element {
	if !n.is_element() {
		return none
	}
	el := n.element()
	if saml_el_is(el, ns, local) {
		return el
	}
	for it in el.items {
		if f := soap_find_el(it, ns, local) {
			return f
		}
	}
	return none
}

fn soap_check_signature_value(doc &SamlXmlDoc, sig_el &cx.Element, keys cx.Node) ! {
	sis := saml_children(sig_el, soap_ns_dsig, 'SignedInfo')
	svs := saml_children(sig_el, soap_ns_dsig, 'SignatureValue')
	if sis.len != 1 || svs.len != 1 {
		return soap_fail(soap_e_sig_invalid, 'soap: a ds:Signature carries exactly one SignedInfo and one SignatureValue')
	}
	si := sis[0].element()
	mut sig_alg := ''
	for sm in saml_children(si, soap_ns_dsig, 'SignatureMethod') {
		sig_alg = saml_attr(sm.element(), 'Algorithm') or { '' }
	}
	family, sig_hash, scheme := saml_signature_alg_opt(sig_alg, false) or {
		return soap_fail(soap_e_sig_transform, 'soap: SignatureMethod `${sig_alg}` is not on the roster')
	}
	si_canon := saml_c14n_subtree(doc, si, []string{}, unsafe { nil }) or {
		return soap_fail(soap_e_sig_invalid, 'soap: SignedInfo is not reachable from the document element')
	}
	raw := saml_b64(saml_text_of(svs[0].element())) or {
		return soap_fail(soap_e_sig_invalid, 'soap: SignatureValue is not base64')
	}
	key_list, key_err := saml_keys(keys)
	if _ := key_err {
		return soap_fail(soap_e_sig_invalid, 'soap: the supplied keys are not readable')
	}
	mut tried := 0
	for k in key_list {
		if k.kty != family {
			continue
		}
		tried++
		ok := if family == 'RSA' {
			!is_err_value(crypto_rsa_verify(k.n, k.e, si_canon.bytes(), raw, sig_hash,
				scheme))
		} else {
			!is_err_value(crypto_ecdsa_verify(k.x, k.y, si_canon.bytes(), raw, k.crv,
				sig_hash))
		}
		if ok {
			return
		}
	}
	if tried == 0 {
		return soap_fail(soap_e_sig_invalid, 'soap: SignatureMethod `${sig_alg}` needs a ${family} key and none was supplied')
	}
	return soap_fail(soap_e_sig_invalid, 'soap: the signature over the Body does not verify under any of the ${tried} supplied ${family} key(s)')
}

// ── the WSDL (§2.7) ──────────────────────────────────────────────────────────

fn soap_wsdl(text string, opts cx.Node) !cx.Node {
	max_bytes := soap_opt_bound(opts, 'max-bytes', soap_max_wsdl_bytes, soap_e_wsdl_bound)!
	max_nodes := soap_opt_bound(opts, 'max-nodes', soap_max_wsdl_nodes, soap_e_wsdl_bound)!
	max_ops := soap_opt_bound(opts, 'max-operations', soap_max_wsdl_operations, soap_e_wsdl_bound)!
	mut lim := soap_limits(opts)!
	lim.max_bytes = max_bytes
	// The WSDL is read with the SAME reader the envelope is: a document fetched
	// from a vendor's URL at build time is attacker-reachable input, and a
	// build-time XXE reads the BUILDER's filesystem.
	doc := saml_read(text, lim) or {
		if err.msg().starts_with(saml_limit_marker) {
			return soap_fail(soap_e_wsdl_bound, 'soap: ${err.msg()}')
		}
		return soap_fail(soap_e_parse, 'soap: ${err.msg()}')
	}
	if !doc.root.is_element() {
		return soap_fail(soap_e_wsdl, 'soap: the document element is not wsdl:definitions')
	}
	root := doc.root.element()
	if !saml_el_is(root, soap_ns_wsdl, 'definitions') {
		return soap_fail(soap_e_wsdl, 'soap: <${root.name}> is not a wsdl:definitions')
	}
	mut counted := SoapCount{}
	soap_count_elements(doc.root, mut counted)
	if counted.n > max_nodes {
		return soap_fail(soap_e_wsdl_bound, 'soap: the WSDL carries ${counted.n} nodes, over the node bound ${max_nodes}')
	}
	if saml_children(root, soap_ns_wsdl, 'import').len > 0 {
		// It names a location, and a transform that followed it would fetch —
		// at build time, from whatever the document said.
		return soap_fail(soap_e_wsdl, 'soap: wsdl:import names a location this transform will not fetch — an author who has an imported document inlines it')
	}
	target_ns := saml_attr(root, 'targetNamespace') or { '' }
	mut prefixes := map[string]string{}
	soap_prefix_map(doc.root, mut prefixes)
	// ── the port types: operation name → (input, output) ──
	mut inputs := map[string]string{}
	mut outputs := map[string]string{}
	mut port_type_ops := map[string][]string{}
	for pt in saml_children(root, soap_ns_wsdl, 'portType') {
		pte := pt.element()
		pt_name := saml_attr(pte, 'name') or { '' }
		mut names := []string{}
		for op in saml_children(pte, soap_ns_wsdl, 'operation') {
			ope := op.element()
			op_name := saml_attr(ope, 'name') or { '' }
			names << op_name
			for i in saml_children(ope, soap_ns_wsdl, 'input') {
				q := saml_attr(i.element(), 'message') or { '' }
				u, l := soap_expand_qname(q, prefixes, target_ns)
				inputs['${pt_name}/${op_name}'] = soap_expanded(u, l)
			}
			for o in saml_children(ope, soap_ns_wsdl, 'output') {
				q := saml_attr(o.element(), 'message') or { '' }
				u, l := soap_expand_qname(q, prefixes, target_ns)
				outputs['${pt_name}/${op_name}'] = soap_expanded(u, l)
			}
		}
		port_type_ops[pt_name] = names
	}
	// ── the bindings: the SOAP version comes from the BINDING namespace ──
	mut binding_version := map[string]string{}
	mut binding_style := map[string]string{}
	mut binding_pt := map[string]string{}
	mut binding_actions := map[string]string{}
	for bd in saml_children(root, soap_ns_wsdl, 'binding') {
		be := bd.element()
		b_name := saml_attr(be, 'name') or { '' }
		q := saml_attr(be, 'type') or { '' }
		_, pt_local := soap_expand_qname(q, prefixes, target_ns)
		binding_pt[b_name] = pt_local
		mut version := ''
		mut style := 'document'
		for it in be.items {
			if !it.is_element() {
				continue
			}
			c := it.element()
			cns := saml_el_ns(c)
			if saml_el_local(c) == 'binding' && (cns == soap_ns_wsdl_soap11
				|| cns == soap_ns_wsdl_soap12) {
				version = if cns == soap_ns_wsdl_soap12 { '1.2' } else { '1.1' }
				style = saml_attr(c, 'style') or { 'document' }
			}
		}
		binding_version[b_name] = version
		binding_style[b_name] = style
		for op in saml_children(be, soap_ns_wsdl, 'operation') {
			ope := op.element()
			op_name := saml_attr(ope, 'name') or { '' }
			for it in ope.items {
				if !it.is_element() {
					continue
				}
				c := it.element()
				cns := saml_el_ns(c)
				if cns != soap_ns_wsdl_soap11 && cns != soap_ns_wsdl_soap12 {
					continue
				}
				if saml_el_local(c) == 'operation' {
					binding_actions['${b_name}/${op_name}'] = saml_attr(c, 'soapAction') or { '' }
				}
			}
			// SOAP encoding's multi-reference graph and href indirection are a
			// second aliasing surface; document/literal and rpc/literal are read.
			for dir in ['input', 'output'] {
				for io in saml_children(ope, soap_ns_wsdl, dir) {
					for it in io.element().items {
						if !it.is_element() {
							continue
						}
						c := it.element()
						cns := saml_el_ns(c)
						if cns != soap_ns_wsdl_soap11 && cns != soap_ns_wsdl_soap12 {
							continue
						}
						if saml_el_local(c) == 'body' {
							use := saml_attr(c, 'use') or { 'literal' }
							if use == 'encoded' {
								return soap_fail(soap_e_wsdl, 'soap: an rpc/encoded binding is refused as a decision, not a gap — SOAP encoding\'s multi-reference graph and href indirection are a second aliasing surface')
							}
						}
					}
				}
			}
		}
	}
	// ── the service ──
	services := saml_children(root, soap_ns_wsdl, 'service')
	if services.len == 0 {
		return soap_fail(soap_e_wsdl, 'soap: the WSDL declares no service')
	}
	svc := services[0].element()
	svc_name := saml_attr(svc, 'name') or { '' }
	mut ports := []cx.Node{}
	mut ops_out := []cx.Node{}
	mut seen_ops := map[string]bool{}
	for p in saml_children(svc, soap_ns_wsdl, 'port') {
		pe := p.element()
		p_name := saml_attr(pe, 'name') or { '' }
		q := saml_attr(pe, 'binding') or { '' }
		_, b_local := soap_expand_qname(q, prefixes, target_ns)
		if !(b_local in binding_version) {
			return soap_fail(soap_e_wsdl, 'soap: the port `${p_name}` names the binding `${b_local}`, which this document does not declare — a service with no operations and no reason why')
		}
		mut location := ''
		for it in pe.items {
			if !it.is_element() {
				continue
			}
			c := it.element()
			cns := saml_el_ns(c)
			if (cns == soap_ns_wsdl_soap11 || cns == soap_ns_wsdl_soap12)
				&& saml_el_local(c) == 'address' {
				location = saml_attr(c, 'location') or { '' }
			}
		}
		version := binding_version[b_local] or { '' }
		if version == '' {
			return soap_fail(soap_e_wsdl, 'soap: the binding `${b_local}` names no SOAP binding, so the port speaks no envelope this module can build')
		}
		ports << soap_el('port', [soap_a('name', p_name), soap_a_atom('version', version),
			soap_a('style', binding_style[b_local] or { 'document' }),
			soap_a('location', location), soap_a('binding', b_local)], [])
		pt_local := binding_pt[b_local] or { '' }
		names := port_type_ops[pt_local] or { []string{} }
		for op_name in names {
			if op_name in seen_ops {
				continue
			}
			seen_ops[op_name] = true
			// A WSDL states NO idempotency: there is nowhere in the grammar to
			// say whether an operation is safe to repeat, so the ingest can
			// only ever write an authoring TODO (CK-4b).
			ops_out << soap_el('operation', [soap_a('name', op_name),
				soap_a('action', binding_actions['${b_local}/${op_name}'] or { '' }),
				soap_a('input', inputs['${pt_local}/${op_name}'] or { '' }),
				soap_a('output', outputs['${pt_local}/${op_name}'] or { '' }),
				soap_a('style', binding_style[b_local] or { 'document' })], [])
		}
	}
	if ops_out.len > max_ops {
		return soap_fail(soap_e_wsdl_bound, 'soap: the WSDL declares ${ops_out.len} operations, over the bound ${max_ops}')
	}
	mut items := ports.clone()
	items << ops_out
	return soap_el('service', [soap_a('name', svc_name), soap_a('ns', target_ns)], items)
}

// ── the primitives ───────────────────────────────────────────────────────────

fn soap_arg(args []cx.Node, i int) cx.Node {
	if i < args.len {
		return args[i]
	}
	return cx.mk_null()
}

fn soap_err_or(e IError) cx.Node {
	m := e.msg()
	if m.starts_with('!') {
		// A refusal propagated UNCHANGED from another module's band.
		rest := m[1..]
		idx := rest.index('|') or { return mk_err(rest, '') }
		return mk_err(rest[..idx], rest[idx + 1..])
	}
	return soap_err_of(e)
}

fn soap_parse_primitive(args []cx.Node) cx.Node {
	if args.len < 1 || !soap_is_str(args[0]) {
		return mk_err('cx-err:CXER${soap_e_parse}', 'soap: parse takes the envelope OCTETS as a string')
	}
	return soap_parse(soap_text(args[0]), soap_arg(args, 1)) or { soap_err_or(err) }
}

fn soap_emit_primitive(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${soap_e_envelope}', 'soap: emit takes an envelope')
	}
	return soap_str(soap_emit(args[0], soap_arg(args, 1)) or { return soap_err_or(err) })
}

fn soap_wsdl_primitive(args []cx.Node) cx.Node {
	if args.len < 1 || !soap_is_str(args[0]) {
		return mk_err('cx-err:CXER${soap_e_wsdl}', 'soap: wsdl takes the description as a string')
	}
	return soap_wsdl(soap_text(args[0]), soap_arg(args, 1)) or { soap_err_or(err) }
}

// soap_opt_keys answers each def's closed key set — soap.md §4.3's table per
// def, plus every key the def's code reads (README §4.1; cx-private#1812
// gap-172, RULED: GAPS-1). The four `$args::map` builders (§4.1) are closed
// the same way: their keys are the attributes of the element they build.
// `sign` forwards its map to `emit` inside this file, which is why the check
// lives at the dispatch entry and never in soap_emit.
fn soap_opt_keys(name string) []string {
	return match name {
		'soap-parse' {
			['max-bytes', 'max-depth', 'max-attributes', 'max-text-bytes', 'max-header-blocks',
				'max-elements', 'version']
		}
		'soap-envelope' { ['version', 'header'] }
		'soap-headers' { ['understood'] }
		'soap-fault' { ['lang'] }
		'soap-action' { ['soap-action'] }
		'soap-addressing' { ['to', 'action', 'message-id', 'reply-to', 'relates-to', 'from', 'fault-to'] }
		'soap-security' { ['must-understand', 'role'] }
		'soap-username-token' { ['username', 'password', 'mode', 'nonce', 'created'] }
		'soap-timestamp' { ['created', 'expires', 'id'] }
		'soap-timestamp-check' { ['max-skew', 'require-expires'] }
		'soap-binary-security-token' { ['certificate', 'id'] }
		'soap-sign' { ['id', 'digest', 'key-info', 'certificate', 'inclusive-ns'] }
		'soap-verify' { ['require'] }
		'soap-wsdl' {
			['max-bytes', 'max-depth', 'max-attributes', 'max-text-bytes', 'max-nodes',
				'max-operations']
		}
		else { []string{} } // emit reads no key: every key it is handed is unknown
	}
}

// soap_opt_idx answers the index of a def's map argument, or -1 when the def
// takes none.
fn soap_opt_idx(name string) int {
	return match name {
		'soap-addressing', 'soap-username-token', 'soap-timestamp', 'soap-binary-security-token' { 0 }
		'soap-parse', 'soap-emit', 'soap-envelope', 'soap-headers', 'soap-fault', 'soap-action',
		'soap-security', 'soap-wsdl' { 1 }
		'soap-timestamp-check', 'soap-sign', 'soap-verify' { 2 }
		else { -1 }
	}
}

// soap_stdlib_builtin — the env-free dispatch entry. Every name is pure.
fn soap_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	oi := soap_opt_idx(name)
	if oi >= 0 && args.len > oi {
		short := name.all_after('soap-')
		if e := opts_refuse_unknown('[\$soap:${short}]', 'cx-err:CXER0100', args[oi], soap_opt_keys(name)) {
			return e
		}
	}
	return match name {
		'soap-parse' { soap_parse_primitive(args) }
		'soap-emit' { soap_emit_primitive(args) }
		'soap-envelope' {
			soap_envelope_build(soap_arg(args, 0), soap_arg(args, 1)) or { soap_err_or(err) }
		}
		'soap-headers' {
			soap_headers(soap_arg(args, 0), soap_arg(args, 1)) or { soap_err_or(err) }
		}
		'soap-outcome' { soap_outcome(soap_arg(args, 0)) or { soap_err_or(err) } }
		'soap-fault' { soap_fault(soap_arg(args, 0), soap_arg(args, 1)) or { soap_err_or(err) } }
		'soap-action' { soap_action(soap_arg(args, 0), soap_arg(args, 1)) or { soap_err_or(err) } }
		'soap-addressing' { soap_addressing(soap_arg(args, 0)) or { soap_err_or(err) } }
		'soap-security' {
			soap_security(soap_arg(args, 0), soap_arg(args, 1)) or { soap_err_or(err) }
		}
		'soap-username-token' { soap_username_token(soap_arg(args, 0)) or { soap_err_or(err) } }
		'soap-timestamp' { soap_timestamp(soap_arg(args, 0)) or { soap_err_or(err) } }
		'soap-timestamp-check' {
			soap_timestamp_check(soap_arg(args, 0), soap_arg(args, 1), soap_arg(args, 2)) or {
				soap_err_or(err)
			}
		}
		'soap-binary-security-token' { soap_bst(soap_arg(args, 0)) or { soap_err_or(err) } }
		'soap-sign' {
			soap_sign(soap_arg(args, 0), soap_arg(args, 1), soap_arg(args, 2)) or {
				soap_err_or(err)
			}
		}
		'soap-verify' {
			soap_verify(soap_arg(args, 0), soap_arg(args, 1), soap_arg(args, 2)) or {
				soap_err_or(err)
			}
		}
		'soap-wsdl' { soap_wsdl_primitive(args) }
		else { none }
	}
}
