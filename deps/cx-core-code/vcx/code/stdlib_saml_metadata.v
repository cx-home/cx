module code

import cx

// stdlib_saml_metadata.v — SAML 2.0 metadata exchange (RULED: 1402-a,
// ledger/rulings_2026_09_11_saml_metadata_exchange_1402a.md; #1402 item S3).
//
// Three verbs, all pure, all offline:
//
//   metadata    — read an IdP's (or an SP's) `md:EntityDescriptor` into the
//                 `[entity …]` value a deployment configures from: the keys
//                 with their validity windows, the endpoints, the NameID
//                 formats.
//   keys        — the crypto public-key elements of a role for a use, as the
//                 sequence `verify` takes. `signing` includes a use-less
//                 KeyDescriptor, and so does `encryption`, because SAML
//                 Metadata §2.4.1.1 says an absent `use` means BOTH — the one
//                 rule nobody should be writing by hand at each call site.
//   sp-metadata — emit OUR `md:EntityDescriptor`, in schema order, byte-
//                 deterministically, so an administrator can diff two exports.
//
// WHY THE MODULE'S OWN READER AND NOT `cx.parse_xml` (RULED 1402-a (b),
// refused): metadata fetched from a URL is attacker-reachable input, and the
// data importer tolerates duplicate attributes, autotypes text, and strips
// whitespace. A certificate body split across lines is exactly what it would
// mangle. So metadata goes through the §2.1 reader like everything else here,
// and a DOCTYPE / a duplicate attribute / a non-UTF-8 declaration is
// `CXER5400` at this door too.
//
// WHAT THIS DELIBERATELY DOES NOT DO: metadata SIGNATURES are not verified
// (saml.md §1.1, §9). A `ds:Signature` on the `EntityDescriptor` is left in
// place and ignored. The trust anchor for a metadata signer is a federation
// concept none of the four named IdPs use for a single tenant, and the
// document is obtained from the administrator over TLS — the posture RULED
// 1287-Q1 already gives the certificate itself. Revisit trigger, recorded in
// the spec: the first federation deployment.
//
// Certificate EXPIRY is checked here, at import, and only when the caller
// supplies `opts.now` — never inside `verify` (RULED 1410-b). Configuration
// time is where an administrator can act on it; assertion time is where a
// login just breaks.

const saml_ns_md = 'urn:oasis:names:tc:SAML:2.0:metadata'

// CXER5412 per spec/03-approved/stdlib/saml.md §7 — the metadata document is not one
// this module can configure a deployment from.
const saml_err_metadata = 'cx-err:CXER5412'

const saml_binding_base = 'urn:oasis:names:tc:SAML:2.0:bindings:'
const saml_bindings_short = ['HTTP-POST', 'HTTP-Redirect', 'HTTP-Artifact']

// ── small shared helpers ────────────────────────────────────────────────────

fn saml_md_str_attr(name string, v string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(v), cx.AttributeMeta{
		data_type: ?string(none)
	})
}

fn saml_md_bool_attr(name string, v bool) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(v), cx.AttributeMeta{
		data_type: ?string('bool')
	})
}

fn saml_md_int_attr(name string, v i64) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(v), cx.AttributeMeta{
		data_type: ?string('int')
	})
}

fn saml_md_dt_attr(name string, v string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(v), cx.AttributeMeta{
		data_type: ?string('datetime')
	})
}

// saml_md_strip_ws removes every XML whitespace byte — what a certificate
// body wrapped across lines needs before it is base64.
fn saml_md_strip_ws(s string) string {
	mut out := []u8{cap: s.len}
	for b in s.bytes() {
		if !saml_is_ws(b) {
			out << b
		}
	}
	return out.bytestr()
}

// saml_md_text reads an element's text the way the rest of this module does
// (every descendant text run concatenated, comments elided) AND additionally
// reads CX scalar children, because `sp-metadata`'s input is a CX element
// whose `[name-id-format "…"]` body is a scalar, not an XML text node.
fn saml_md_text(el &cx.Element) string {
	mut sb := []u8{}
	for it in el.items {
		if it.is_text_node() {
			sb << it.text_node().value.bytes()
		} else if it.is_scalar_node() {
			sb << cx.scalar_value_str_public(it.scalar_node().value).bytes()
		} else if it.is_element() {
			sb << saml_md_text(it.element()).bytes()
		}
	}
	return sb.bytestr()
}

// saml_md_bool reads an xs:boolean attribute. An absent attribute is the
// schema default the caller names; a value that is not an xs:boolean is the
// sender being wrong (CXER5400), never silently read as false.
fn saml_md_bool(el &cx.Element, name string, deflt bool) !bool {
	v := saml_attr(el, name) or { return deflt }
	return match v {
		'true', '1' { true }
		'false', '0' { false }
		else {
			error('E_SAML_MALFORMED: ${saml_el_local(el)} ${name}="${v}" is not an xs:boolean')
		}
	}
}

// saml_md_int reads a non-negative integer attribute.
fn saml_md_int(s string) ?i64 {
	if s.len == 0 {
		return none
	}
	for b in s.bytes() {
		if b < `0` || b > `9` {
			return none
		}
	}
	return s.i64()
}

// saml_binding_urn expands the three short binding names this module accepts
// and passes the full URNs through. Anything else is the caller's own error.
fn saml_binding_urn(v string) ?string {
	if v in saml_bindings_short {
		return saml_binding_base + v
	}
	for s in saml_bindings_short {
		if v == saml_binding_base + s {
			return v
		}
	}
	return none
}

// ── metadata — read an EntityDescriptor ─────────────────────────────────────

pub fn saml_metadata_verb(args []cx.Node) cx.Node {
	xml := saml_arg_str(args[0]) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: metadata takes the metadata XML as a string')
	}
	opts := saml_opts(args, 1)
	mut now := i64(0)
	mut have_now := false
	if n := opts['now'] {
		dt := decode_datetime(n) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: metadata opts.now must be a datetime')
		}
		now = dt.instant_ns()
		have_now = true
	}
	lim, lim_err := saml_limits(opts)
	if e := lim_err {
		return e
	}
	doc := saml_read(xml, lim) or { return saml_read_refusal(err) }
	mut root := doc.root
	mut root_el := root.element()
	// An EntitiesDescriptor is admitted only when it holds EXACTLY one
	// EntityDescriptor. Picking among several is how the wrong entity gets
	// trusted — the §4.2 rule, restated one layer out.
	if saml_el_is(root_el, saml_ns_md, 'EntitiesDescriptor') {
		ents := saml_children(root_el, saml_ns_md, 'EntityDescriptor')
		if ents.len != 1 {
			return mk_err(saml_err_metadata, 'E_SAML_METADATA: the EntitiesDescriptor holds ${ents.len} EntityDescriptor elements — this module will not pick one; supply the single entity you configured')
		}
		root = ents[0]
		root_el = root.element()
	}
	if !saml_el_is(root_el, saml_ns_md, 'EntityDescriptor') {
		return mk_err(saml_err_metadata, 'E_SAML_METADATA: the document element <${root_el.name}> is not a SAML 2.0 metadata EntityDescriptor')
	}
	mut attrs := []cx.Attribute{}
	if v := saml_attr(root_el, 'entityID') {
		attrs << saml_md_str_attr('entity-id', v)
	}
	if v := saml_attr(root_el, 'validUntil') {
		dt := parse_datetime_iso(v) or {
			return mk_err(saml_err_malformed, 'E_SAML_MALFORMED: EntityDescriptor validUntil `${v}` is not an xs:dateTime')
		}
		attrs << saml_md_dt_attr('valid-until', dt.datetime_string())
	}
	// cacheDuration is an xs:duration, whose year/month components have no
	// fixed length and therefore no faithful CX duration image. It is
	// REPORTED as the lexical form the document carries rather than
	// converted into something that would be a different quantity.
	if v := saml_attr(root_el, 'cacheDuration') {
		attrs << saml_md_str_attr('cache-duration', v)
	}
	mut items := []cx.Node{}
	for r in saml_children(root_el, saml_ns_md, 'IDPSSODescriptor') {
		node, refusal := saml_md_role(r.element(), true, have_now, now)
		if e := refusal {
			return e
		}
		items << node
	}
	for r in saml_children(root_el, saml_ns_md, 'SPSSODescriptor') {
		node, refusal := saml_md_role(r.element(), false, have_now, now)
		if e := refusal {
			return e
		}
		items << node
	}
	if items.len == 0 {
		return mk_err(saml_err_metadata, 'E_SAML_METADATA: the EntityDescriptor carries neither an IDPSSODescriptor nor an SPSSODescriptor — there is no SAML role to configure from')
	}
	return cx.mk_element(cx.Element{
		name:  'entity'
		attrs: attrs
		items: items
	})
}

// saml_md_role builds one `[idp …]` / `[sp …]` role, children in the order
// the ruling's shape names them: the protocol endpoints, the logout
// endpoints, the NameID formats, then the keys.
fn saml_md_role(el &cx.Element, is_idp bool, have_now bool, now i64) (cx.Node, ?cx.Node) {
	mut attrs := []cx.Attribute{}
	if is_idp {
		b := saml_md_bool(el, 'WantAuthnRequestsSigned', false) or {
			return cx.mk_string(''), mk_err(saml_err_malformed, err.msg())
		}
		attrs << saml_md_bool_attr('want-authn-requests-signed', b)
	} else {
		a := saml_md_bool(el, 'AuthnRequestsSigned', false) or {
			return cx.mk_string(''), mk_err(saml_err_malformed, err.msg())
		}
		w := saml_md_bool(el, 'WantAssertionsSigned', false) or {
			return cx.mk_string(''), mk_err(saml_err_malformed, err.msg())
		}
		attrs << saml_md_bool_attr('authn-requests-signed', a)
		attrs << saml_md_bool_attr('want-assertions-signed', w)
	}
	mut items := []cx.Node{}
	if is_idp {
		for s in saml_children(el, saml_ns_md, 'SingleSignOnService') {
			items << saml_md_endpoint('sso', s.element())
		}
	} else {
		for a in saml_children(el, saml_ns_md, 'AssertionConsumerService') {
			node, refusal := saml_md_acs(a.element())
			if e := refusal {
				return cx.mk_string(''), e
			}
			items << node
		}
	}
	for s in saml_children(el, saml_ns_md, 'SingleLogoutService') {
		items << saml_md_endpoint('slo', s.element())
	}
	for f in saml_children(el, saml_ns_md, 'NameIDFormat') {
		items << cx.mk_element(cx.Element{
			name:  'name-id-format'
			items: [cx.mk_string(saml_text_of(f.element()).trim_space())]
		})
	}
	for i, k in saml_children(el, saml_ns_md, 'KeyDescriptor') {
		node, refusal := saml_md_key(k.element(), i + 1, have_now, now)
		if e := refusal {
			return cx.mk_string(''), e
		}
		items << node
	}
	return cx.mk_element(cx.Element{
		name:  if is_idp { 'idp' } else { 'sp' }
		attrs: attrs
		items: items
	}), none
}

fn saml_md_endpoint(name string, el &cx.Element) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: [saml_md_str_attr('binding', saml_attr(el, 'Binding') or { '' }),
			saml_md_str_attr('location', saml_attr(el, 'Location') or { '' })]
	})
}

fn saml_md_acs(el &cx.Element) (cx.Node, ?cx.Node) {
	mut attrs := [saml_md_str_attr('binding', saml_attr(el, 'Binding') or { '' }),
		saml_md_str_attr('location', saml_attr(el, 'Location') or { '' })]
	if v := saml_attr(el, 'index') {
		i := saml_md_int(v) or {
			return cx.mk_string(''), mk_err(saml_err_malformed, 'E_SAML_MALFORMED: AssertionConsumerService index="${v}" is not an unsigned integer')
		}
		attrs << saml_md_int_attr('index', i)
	}
	d := saml_md_bool(el, 'isDefault', false) or {
		return cx.mk_string(''), mk_err(saml_err_malformed, err.msg())
	}
	attrs << saml_md_bool_attr('default', d)
	return cx.mk_element(cx.Element{
		name:  'acs'
		attrs: attrs
	}), none
}

// saml_md_key turns one KeyDescriptor into `[key use= not-before= not-after=
// [<public-key>]]`. The key element inside is exactly what
// `crypto:certificate-key` yields, so the result feeds `verify` unchanged; the
// window comes from `crypto:certificate-validity` over the same octets. A
// certificate that does not parse is refused NAMING THE KEY — never skipped,
// because a silently dropped key is a rotation that stops working with no
// diagnostic.
fn saml_md_key(el &cx.Element, idx int, have_now bool, now i64) (cx.Node, ?cx.Node) {
	use := saml_attr(el, 'use') or { 'both' }
	if use !in ['signing', 'encryption', 'both'] {
		return cx.mk_string(''), mk_err(saml_err_metadata, 'E_SAML_METADATA: KeyDescriptor ${idx} carries use="${use}" — SAML Metadata §2.4.1.1 admits `signing`, `encryption`, or no use at all (which is both)')
	}
	mut body := ''
	mut found := false
	for ki in saml_children(el, saml_ns_ds, 'KeyInfo') {
		for xd in saml_children(ki.element(), saml_ns_ds, 'X509Data') {
			for xc in saml_children(xd.element(), saml_ns_ds, 'X509Certificate') {
				if !found {
					body = saml_md_strip_ws(saml_text_of(xc.element()))
					found = true
				}
			}
		}
	}
	if !found {
		return cx.mk_string(''), mk_err(saml_err_metadata, 'E_SAML_METADATA: KeyDescriptor ${idx} carries no ds:X509Certificate — this module reads a metadata key from its certificate')
	}
	der := crypto_certificate_der(cx.mk_string(body)) or {
		return cx.mk_string(''), mk_err(saml_err_metadata, 'E_SAML_METADATA: KeyDescriptor ${idx}: the ds:X509Certificate body is not base64 DER')
	}
	key := crypto_spki_key_element(der)
	if is_err_value(key) {
		return cx.mk_string(''), mk_err(saml_err_metadata, 'E_SAML_METADATA: KeyDescriptor ${idx}: the ds:X509Certificate carries no public key this module reads (RSA, or EC over P-256/P-384/P-521)')
	}
	w := crypto_certificate_window(der) or {
		return cx.mk_string(''), mk_err(saml_err_metadata, 'E_SAML_METADATA: KeyDescriptor ${idx}: the ds:X509Certificate carries no readable Validity')
	}
	// RULED 1410-b: the expiry check is CONFIGURATION-time and opt-in. No
	// `now`, no refusal — the windows are reported and the caller decides.
	if have_now && use != 'encryption' {
		if now < w.nb_ns || now > w.na_ns {
			return cx.mk_string(''), mk_err(saml_err_metadata, 'E_SAML_METADATA: KeyDescriptor ${idx} (use=${use}) is outside its certificate validity window at opts.now — not-before ${w.not_before}, not-after ${w.not_after}')
		}
	}
	return cx.mk_element(cx.Element{
		name:  'key'
		attrs: [saml_md_str_attr('use', use), saml_md_dt_attr('not-before', w.not_before),
			saml_md_dt_attr('not-after', w.not_after)]
		items: [key]
	}), none
}

// ── keys — the sequence `verify` takes ──────────────────────────────────────

pub fn saml_keys_verb(args []cx.Node) cx.Node {
	v := args[0]
	if !v.is_element() || v.element_head().name !in ['entity', 'idp', 'sp'] {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: keys takes the [entity …] that `metadata` returned, or one of its [idp …] / [sp …] roles')
	}
	mut use := 'signing'
	if args.len > 1 {
		use = saml_arg_str(args[1]) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: keys takes a use of `signing` or `encryption`')
		}
	}
	if use !in ['signing', 'encryption'] {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: keys use must be `signing` or `encryption` — a KeyDescriptor with no use is BOTH and answers to either (SAML Metadata §2.4.1.1)')
	}
	mut out := []cx.Node{}
	saml_md_collect_keys(v.element(), use, mut out)
	return cx.mk_sequence_node(cx.SequenceNode{
		items: out
	})
}

fn saml_md_collect_keys(el &cx.Element, use string, mut out []cx.Node) {
	for it in el.items {
		if !it.is_element() {
			continue
		}
		c := it.element()
		if c.name == 'idp' || c.name == 'sp' {
			saml_md_collect_keys(c, use, mut out)
			continue
		}
		if c.name != 'key' {
			continue
		}
		ku := saml_attr(c, 'use') or { '' }
		if ku != use && ku != 'both' {
			continue
		}
		for k in c.items {
			if k.is_element() {
				out << k
			}
		}
	}
}

// ── sp-metadata — emit OUR EntityDescriptor ─────────────────────────────────
//
// Hand-written rather than routed through the generic XML codec, for the same
// reason the reader is this module's own: the schema is the contract here.
// Element ORDER is normative (ADFS's validator enforces the xsd:sequence),
// `protocolSupportEnumeration` is required on every RoleDescriptor, and the
// output has to be BYTE-stable so the corpus can pin it and an administrator
// can diff two exports. A codec that is free to change its pretty-printing is
// the wrong dependency for all three.

pub fn saml_sp_metadata_verb(args []cx.Node) cx.Node {
	v := args[0]
	if !v.is_element() || v.element_head().name != 'sp' {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: sp-metadata takes an [sp …] element')
	}
	el := v.element()
	opts := saml_opts(args, 1)
	entity_id := saml_attr(el, 'entity-id') or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: sp-metadata needs [sp entity-id="…"] — an EntityDescriptor with no entityID is not metadata')
	}
	// SIGNED SP METADATA (RULED: 1394-b) needs an `ID` on the descriptor:
	// an enveloped signature's Reference is `URI="#<ID>"`, so a document
	// with no ID has nothing for the Reference to name. opts.id is optional
	// on its own — an unsigned export carries the attribute only when the
	// caller asked for it — and REQUIRED with opts.sign. It is an xs:ID, so
	// the same NCName rule the §3.3 emitters enforce applies here.
	md_id := saml_opt_str(opts, 'id') or { '' }
	if md_id != '' && !saml_bind_ncname(md_id) {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: opts.id "${md_id}" is not an XML NCName — an EntityDescriptor ID is an xs:ID and cannot start with a digit (saml.md §3.1)')
	}
	if 'sign' in opts && md_id == '' {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: signed sp-metadata needs opts.id — the enveloped signature\'s Reference is URI="#<ID>", and an EntityDescriptor carrying no ID has nothing for it to name (crypto.md §3.11)')
	}
	authn_signed := saml_md_bool(el, 'authn-requests-signed', false) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: ${err.msg()}')
	}
	want_signed := saml_md_bool(el, 'want-assertions-signed', false) or {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: ${err.msg()}')
	}
	mut valid_until := ''
	if n := opts['valid-until'] {
		dt := decode_datetime(n) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: sp-metadata opts.valid-until must be a datetime')
		}
		valid_until = dt.datetime_string()
	}
	mut cache_duration := ''
	if n := opts['cache-duration'] {
		cache_duration = saml_md_xs_duration(n) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: sp-metadata opts.cache-duration must be a duration or an xs:duration string')
		}
	}
	// Collect the body in CX order, emit it in SCHEMA order.
	mut certs := [][]string{} // [use, base64 body]
	for pair in [['signing-certificate', 'signing'], ['encryption-certificate', 'encryption']] {
		for c in saml_md_named_children(el, pair[0]) {
			body := saml_md_cert_body(saml_md_text(c.element())) or {
				return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [${pair[0]}] is not a PEM certificate or base64 DER')
			}
			certs << [pair[1], body]
		}
	}
	mut slos := [][]string{}
	for s in saml_md_named_children(el, 'slo') {
		sel := s.element()
		b := saml_attr(sel, 'binding') or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [slo] needs a binding')
		}
		urn := saml_binding_urn(b) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: binding `${b}` is not one of HTTP-POST, HTTP-Redirect, HTTP-Artifact (short name or full URN)')
		}
		loc := saml_attr(sel, 'location') or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [slo] needs a location')
		}
		slos << [urn, loc]
	}
	mut formats := []string{}
	for f in saml_md_named_children(el, 'name-id-format') {
		formats << saml_md_text(f.element()).trim_space()
	}
	mut acss := [][]string{} // [urn, location, index, isDefault-or-empty]
	for a in saml_md_named_children(el, 'acs') {
		ael := a.element()
		b := saml_attr(ael, 'binding') or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [acs] needs a binding')
		}
		urn := saml_binding_urn(b) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: binding `${b}` is not one of HTTP-POST, HTTP-Redirect, HTTP-Artifact (short name or full URN)')
		}
		loc := saml_attr(ael, 'location') or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [acs] needs a location')
		}
		idx_s := saml_attr(ael, 'index') or { '0' }
		idx := saml_md_int(idx_s) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: [acs index=…] must be an unsigned integer')
		}
		d := saml_md_bool(ael, 'default', false) or {
			return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: ${err.msg()}')
		}
		acss << [urn, loc, idx.str(), if d { 'true' } else { '' }]
	}
	if acss.len == 0 {
		return mk_err(saml_err_arg, 'E_SAML_ARG_INVALID: sp-metadata needs at least one [acs …] — an SP with no AssertionConsumerService can receive nothing')
	}

	mut b := []u8{cap: 1024}
	b << '<md:EntityDescriptor xmlns:md="'.bytes()
	saml_md_attr_text(mut b, saml_ns_md)
	b << '" xmlns:ds="'.bytes()
	saml_md_attr_text(mut b, saml_ns_ds)
	b << '" entityID="'.bytes()
	saml_md_attr_text(mut b, entity_id)
	b << `"`
	if md_id != '' {
		b << ' ID="'.bytes()
		saml_md_attr_text(mut b, md_id)
		b << `"`
	}
	if valid_until != '' {
		b << ' validUntil="'.bytes()
		saml_md_attr_text(mut b, valid_until)
		b << `"`
	}
	if cache_duration != '' {
		b << ' cacheDuration="'.bytes()
		saml_md_attr_text(mut b, cache_duration)
		b << `"`
	}
	b << '>\n'.bytes()
	b << '  <md:SPSSODescriptor AuthnRequestsSigned="'.bytes()
	b << (if authn_signed { 'true' } else { 'false' }).bytes()
	b << '" WantAssertionsSigned="'.bytes()
	b << (if want_signed { 'true' } else { 'false' }).bytes()
	b << '" protocolSupportEnumeration="'.bytes()
	saml_md_attr_text(mut b, saml_ns_p)
	b << '">\n'.bytes()
	for c in certs {
		b << '    <md:KeyDescriptor use="'.bytes()
		b << c[0].bytes()
		b << '">\n'.bytes()
		b << '      <ds:KeyInfo>\n'.bytes()
		b << '        <ds:X509Data>\n'.bytes()
		b << '          <ds:X509Certificate>'.bytes()
		b << c[1].bytes()
		b << '</ds:X509Certificate>\n'.bytes()
		b << '        </ds:X509Data>\n'.bytes()
		b << '      </ds:KeyInfo>\n'.bytes()
		b << '    </md:KeyDescriptor>\n'.bytes()
	}
	for s in slos {
		b << '    <md:SingleLogoutService Binding="'.bytes()
		saml_md_attr_text(mut b, s[0])
		b << '" Location="'.bytes()
		saml_md_attr_text(mut b, s[1])
		b << '"/>\n'.bytes()
	}
	for f in formats {
		b << '    <md:NameIDFormat>'.bytes()
		saml_md_body_text(mut b, f)
		b << '</md:NameIDFormat>\n'.bytes()
	}
	for a in acss {
		b << '    <md:AssertionConsumerService Binding="'.bytes()
		saml_md_attr_text(mut b, a[0])
		b << '" Location="'.bytes()
		saml_md_attr_text(mut b, a[1])
		b << '" index="'.bytes()
		b << a[2].bytes()
		b << `"`
		if a[3] != '' {
			b << ' isDefault="true'.bytes()
			b << `"`
		}
		b << '/>\n'.bytes()
	}
	b << '  </md:SPSSODescriptor>\n'.bytes()
	b << '</md:EntityDescriptor>'.bytes()
	// The signature goes FIRST CHILD of the EntityDescriptor — the SAML
	// metadata schema's own particle order (Signature?, Extensions?, then
	// the descriptors) — which `crypto:xml-sign` already knows by expanded
	// name, so no placement is passed from here.
	return saml_emit_signed(b.bytestr(), md_id, opts, el)
}

// saml_md_named_children — the child elements with a bare CX name (the input
// side is a CX element, so there is no namespace to expand).
fn saml_md_named_children(el &cx.Element, name string) []cx.Node {
	mut out := []cx.Node{}
	for it in el.items {
		if it.is_element() && it.element_head().name == name {
			out << it
		}
	}
	return out
}

// saml_md_cert_body strips PEM armor and every whitespace byte, leaving the
// bare base64 body an `<ds:X509Certificate>` carries.
fn saml_md_cert_body(s string) ?string {
	mut body := s
	if s.contains('-----BEGIN') {
		begin := '-----BEGIN CERTIFICATE-----'
		end := '-----END CERTIFICATE-----'
		bi := s.index(begin) or { return none }
		ei := s.index(end) or { return none }
		if ei <= bi + begin.len {
			return none
		}
		body = s[bi + begin.len..ei]
	}
	out := saml_md_strip_ws(body)
	if out == '' {
		return none
	}
	return out
}

// saml_md_xs_duration renders `opts.cache-duration`. A STRING passes through
// verbatim so an administrator can pin an exact xs:duration (including the
// year/month components CX durations cannot express); a CX duration is
// rendered from its nanoseconds into the fixed-length subset.
fn saml_md_xs_duration(n cx.Node) ?string {
	s := saml_arg_str(n) or { return none }
	if s.starts_with('P') || s.starts_with('-P') {
		return s
	}
	total := parse_duration_str(s)?
	if total < 0 {
		return none
	}
	secs := total / ns_per_s
	days := secs / 86400
	hours := (secs % 86400) / 3600
	mins := (secs % 3600) / 60
	rest := secs % 60
	mut out := 'P'
	if days > 0 {
		out += '${days}D'
	}
	if hours > 0 || mins > 0 || rest > 0 || days == 0 {
		out += 'T'
		if hours > 0 {
			out += '${hours}H'
		}
		if mins > 0 {
			out += '${mins}M'
		}
		if rest > 0 || (hours == 0 && mins == 0) {
			out += '${rest}S'
		}
	}
	return out
}

// saml_md_attr_text / saml_md_body_text — XML escaping for the emitter. The
// same set exclusive C14N uses, so an emitted document and its canonical form
// never disagree about what a character means.
fn saml_md_attr_text(mut out []u8, s string) {
	saml_c14n_attr_value(mut out, s)
}

fn saml_md_body_text(mut out []u8, s string) {
	saml_c14n_text(mut out, s)
}
