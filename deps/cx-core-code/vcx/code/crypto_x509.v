module code

import cx

// crypto_x509.v — `[$crypto:certificate-key CERT]` (#1287, RULED: 1287-Q1).
//
// Reads the SubjectPublicKeyInfo out of an X.509 certificate and answers the
// public-key ELEMENT the rest of the stdlib already speaks:
// `[rsa-public-key n= e=]` or `[ec-public-key crv= x= y=]`. That is the one
// step of enterprise SSO that could not be done in CX: every SAML IdP
// publishes its signing key as `<ds:X509Certificate>` base64 DER, and
// `cx-stdlib/saml` verifies against the key elements — correctly, since
// KeyInfo is never trusted and the key comes from configured metadata.
//
// WHAT THIS DELIBERATELY DOES NOT DO (the security half of 1287-Q1): no chain
// building, no validity-window check, no revocation check, no name or
// key-usage constraint check. Those are deployment policy over metadata trust,
// not codec work, and a verb that did SOME of them would read as if it did all
// of them. The contract is exactly "give me the key inside these certificate
// bytes"; deciding to trust the certificate happened when someone configured
// it. This is `jwks-parse`'s contract over the other wire form of the same
// material, which is why the verb lives in crypto and not in saml.
//
// The reader is a minimal DER walk — SEQUENCE / INTEGER / BIT STRING / OID —
// with no ASN.1 machinery beyond what SubjectPublicKeyInfo needs. It never
// allocates from a length field before checking it against the remaining
// input, so a truncated or hostile length answers CXER3700 rather than
// reading out of bounds.

// ── DER primitives ───────────────────────────────────────────────────────

const der_tag_integer = u8(0x02)
const der_tag_bit_string = u8(0x03)
const der_tag_oid = u8(0x06)
const der_tag_sequence = u8(0x30)

// The two public-key algorithm OIDs SubjectPublicKeyInfo can carry here, and
// the three named curves, in dotted form (crypto_der_oid_dotted renders it) so
// the table reads as the registry does rather than as encoded bytes.
const oid_rsa_encryption = '1.2.840.113549.1.1.1'
const oid_ec_public_key = '1.2.840.10045.2.1'

// DerTlv is one decoded tag-length-value: the value's byte range inside the
// input, plus where the next TLV begins.
struct DerTlv {
	tag   u8
	start int // first byte of the VALUE
	end   int // one past the last byte of the value
	next  int // first byte of the following TLV
}

// crypto_der_read reads the TLV at `off`. none on any malformed header: a
// truncated tag or length, an indefinite-length form (not valid DER), a
// length field wider than 4 bytes, or a length that runs past the input.
fn crypto_der_read(b []u8, off int) ?DerTlv {
	if off < 0 || off + 2 > b.len {
		return none
	}
	tag := b[off]
	l0 := b[off + 1]
	mut vstart := off + 2
	mut vlen := 0
	if l0 < 0x80 {
		vlen = int(l0)
	} else {
		nbytes := int(l0 & 0x7f)
		// 0x80 is the indefinite form — legal in BER, never in DER.
		if nbytes == 0 || nbytes > 4 || vstart + nbytes > b.len {
			return none
		}
		for i in 0 .. nbytes {
			vlen = (vlen << 8) | int(b[vstart + i])
		}
		if vlen < 0 {
			return none
		}
		vstart += nbytes
	}
	if vstart + vlen > b.len {
		return none
	}
	return DerTlv{
		tag:   tag
		start: vstart
		end:   vstart + vlen
		next:  vstart + vlen
	}
}

// crypto_der_oid_dotted renders an OID's content octets as dotted decimal.
// The first octet packs the first two arcs (40·a + b) per X.690 §8.19.
fn crypto_der_oid_dotted(b []u8, start int, end int) ?string {
	if start >= end {
		return none
	}
	first := int(b[start])
	mut arcs := [(first / 40).str(), (first % 40).str()]
	mut acc := u64(0)
	mut pending := false
	for i := start + 1; i < end; i++ {
		byte_ := b[i]
		// Guard the shift: 9 continuation bytes would overflow u64, and no
		// arc in any registered OID needs them.
		if acc > (u64(1) << 56) {
			return none
		}
		acc = (acc << 7) | u64(byte_ & 0x7f)
		if byte_ & 0x80 == 0 {
			arcs << acc.str()
			acc = 0
			pending = false
		} else {
			pending = true
		}
	}
	// A trailing continuation bit means the last sub-identifier never ended.
	if pending {
		return none
	}
	return arcs.join('.')
}

// crypto_der_unsigned_int reads an INTEGER's content as big-endian unsigned
// magnitude, dropping the one leading 0x00 DER adds to keep a high-bit-set
// value positive. A NEGATIVE integer (high bit set with no leading zero) is
// refused — no public-key field is ever negative, so this is malformed input
// rather than something to reinterpret.
fn crypto_der_unsigned_int(b []u8, start int, end int) ?[]u8 {
	if start >= end {
		return none
	}
	mut s := start
	if b[s] == 0x00 {
		s++
		if s >= end {
			// The integer zero. Not a valid modulus or exponent, but let the
			// caller's own emptiness check name it.
			return []u8{}
		}
	} else if b[s] & 0x80 != 0 {
		return none
	}
	return b[s..end].clone()
}

// crypto_der_bit_string reads a BIT STRING's content, requiring the unused-bit
// count to be 0 — every key encoding here is byte-aligned by construction.
fn crypto_der_bit_string(b []u8, start int, end int) ?[]u8 {
	if start >= end {
		return none
	}
	if b[start] != 0x00 {
		return none
	}
	return b[start + 1..end].clone()
}

// ── the verb ─────────────────────────────────────────────────────────────

// crypto_certificate_key is `[$crypto:certificate-key CERT]`. CERT is DER
// bytes, a PEM-armored certificate, or the bare base64 DER an IdP's
// `<ds:X509Certificate>` carries — the last one is admitted because it is
// unambiguous (a DER certificate always opens with a SEQUENCE tag) and it is
// exactly the form the metadata gives, which is the hand-rolled step this verb
// exists to remove.
pub fn crypto_certificate_key(arg cx.Node) cx.Node {
	der := crypto_certificate_der(arg) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: certificate-key expects DER bytes, a PEM certificate, or base64 DER')
	}
	return crypto_spki_key_element(der)
}

// crypto_certificate_der normalizes the argument to DER octets.
fn crypto_certificate_der(arg cx.Node) ?[]u8 {
	if b := crypto_arg_bytes(arg) {
		// Already DER if it opens with a SEQUENCE; otherwise it may be PEM or
		// base64 text that arrived as bytes.
		if b.len > 0 && b[0] == der_tag_sequence {
			return b
		}
		return crypto_pem_or_b64_der(b.bytestr())
	}
	if arg.is_scalar_node() {
		sv := arg.scalar_value()
		if sv.is_string() {
			return crypto_pem_or_b64_der(sv.string_value())
		}
	}
	if arg.is_text_node() {
		return crypto_pem_or_b64_der(arg.text_node().value)
	}
	return none
}

// crypto_pem_or_b64_der strips PEM armor when present and base64-decodes.
// Only a CERTIFICATE block is read: this verb's contract is "the key inside
// this certificate", and silently accepting a bare PUBLIC KEY block would make
// the name a lie in the one direction that matters for trust.
fn crypto_pem_or_b64_der(text string) ?[]u8 {
	mut body := text
	if text.contains('-----BEGIN') {
		begin := '-----BEGIN CERTIFICATE-----'
		end := '-----END CERTIFICATE-----'
		bi := text.index(begin) or { return none }
		ei := text.index(end) or { return none }
		if ei <= bi + begin.len {
			return none
		}
		body = text[bi + begin.len..ei]
	}
	mut b64 := ''
	for ch in body {
		if ch != ` ` && ch != `\n` && ch != `\r` && ch != `\t` {
			b64 += ch.ascii_str()
		}
	}
	if b64.len == 0 {
		return none
	}
	der := base64_decode_tolerant(b64, false)?
	if der.len == 0 || der[0] != der_tag_sequence {
		return none
	}
	return der
}

// crypto_spki_key_element walks a certificate to its SubjectPublicKeyInfo and
// builds the key element.
//
// The SPKI's POSITION inside tbsCertificate depends on whether the optional
// `[0] EXPLICIT Version` tag is present, so this does not count fields: it
// takes the FIRST child SEQUENCE that reads as an SPKI carrying a known
// public-key OID and a BIT STRING. That is unambiguous — the only other
// AlgorithmIdentifier in tbsCertificate is the signature algorithm, whose OID
// is a signature OID (sha256WithRSAEncryption and friends) and whose sibling
// is not a BIT STRING.
fn crypto_spki_key_element(der []u8) cx.Node {
	cert := crypto_der_read(der, 0) or {
		return crypto_x509_malformed('not a DER SEQUENCE')
	}
	if cert.tag != der_tag_sequence {
		return crypto_x509_malformed('not a DER SEQUENCE')
	}
	tbs := crypto_der_read(der, cert.start) or {
		return crypto_x509_malformed('certificate carries no tbsCertificate')
	}
	if tbs.tag != der_tag_sequence {
		return crypto_x509_malformed('certificate carries no tbsCertificate')
	}
	mut off := tbs.start
	for off < tbs.end {
		fld := crypto_der_read(der, off) or {
			return crypto_x509_malformed('malformed tbsCertificate field')
		}
		if fld.tag == der_tag_sequence {
			if key := crypto_spki_read(der, fld) {
				return key
			}
		}
		off = fld.next
	}
	return crypto_x509_malformed('no SubjectPublicKeyInfo with a supported algorithm (RSA, or EC over P-256/P-384/P-521)')
}

// crypto_spki_read reads ONE candidate SubjectPublicKeyInfo. none means "this
// SEQUENCE is not an SPKI I can use" — the caller keeps scanning, so a
// declining answer here must never be an error value.
fn crypto_spki_read(der []u8, spki DerTlv) ?cx.Node {
	alg := crypto_der_read(der, spki.start)?
	if alg.tag != der_tag_sequence {
		return none
	}
	oid_tlv := crypto_der_read(der, alg.start)?
	if oid_tlv.tag != der_tag_oid {
		return none
	}
	alg_oid := crypto_der_oid_dotted(der, oid_tlv.start, oid_tlv.end)?
	bits_tlv := crypto_der_read(der, alg.next)?
	if bits_tlv.tag != der_tag_bit_string {
		return none
	}
	key_bits := crypto_der_bit_string(der, bits_tlv.start, bits_tlv.end)?
	match alg_oid {
		oid_rsa_encryption {
			return crypto_rsa_key_element(key_bits)
		}
		oid_ec_public_key {
			// The named curve rides AlgorithmIdentifier.parameters.
			curve_tlv := crypto_der_read(der, oid_tlv.next)?
			if curve_tlv.tag != der_tag_oid {
				return none
			}
			curve_oid := crypto_der_oid_dotted(der, curve_tlv.start, curve_tlv.end)?
			return crypto_ec_key_element(curve_oid, key_bits)
		}
		else {
			return none
		}
	}
}

// crypto_rsa_key_element decodes `RSAPublicKey ::= SEQUENCE { modulus
// INTEGER, publicExponent INTEGER }` into `[rsa-public-key n= e=]`, with the
// big-endian bytes `rsa-verify` reads (§3.9).
fn crypto_rsa_key_element(key_bits []u8) cx.Node {
	seq := crypto_der_read(key_bits, 0) or {
		return crypto_x509_malformed('RSA subjectPublicKey is not a SEQUENCE')
	}
	if seq.tag != der_tag_sequence {
		return crypto_x509_malformed('RSA subjectPublicKey is not a SEQUENCE')
	}
	n_tlv := crypto_der_read(key_bits, seq.start) or {
		return crypto_x509_malformed('RSA key missing modulus')
	}
	if n_tlv.tag != der_tag_integer {
		return crypto_x509_malformed('RSA key modulus is not an INTEGER')
	}
	e_tlv := crypto_der_read(key_bits, n_tlv.next) or {
		return crypto_x509_malformed('RSA key missing publicExponent')
	}
	if e_tlv.tag != der_tag_integer {
		return crypto_x509_malformed('RSA key exponent is not an INTEGER')
	}
	n := crypto_der_unsigned_int(key_bits, n_tlv.start, n_tlv.end) or {
		return crypto_x509_malformed('RSA key modulus is not a positive integer')
	}
	e := crypto_der_unsigned_int(key_bits, e_tlv.start, e_tlv.end) or {
		return crypto_x509_malformed('RSA key exponent is not a positive integer')
	}
	if n.len == 0 || e.len == 0 {
		return crypto_x509_malformed('RSA key modulus or exponent is zero')
	}
	return cx.mk_element(cx.Element{
		name:  'rsa-public-key'
		attrs: [crypto_bytes_attr('n', n), crypto_bytes_attr('e', e)]
	})
}

// crypto_ec_key_element decodes the uncompressed EC point `0x04 || X || Y`
// into `[ec-public-key crv= x= y=]`. Only the three NIST curves the stdlib's
// `ecdsa-verify` supports are admitted; a COMPRESSED point (0x02 / 0x03) is
// refused rather than decompressed — decompression is arithmetic, not codec
// work, and no metadata profile in scope emits one.
fn crypto_ec_key_element(curve_oid string, point []u8) cx.Node {
	crv, coord_len := match curve_oid {
		'1.2.840.10045.3.1.7' { 'P-256', 32 }
		'1.3.132.0.34' { 'P-384', 48 }
		'1.3.132.0.35' { 'P-521', 66 }
		else { '', 0 }
	}
	if crv == '' {
		return crypto_x509_malformed('EC curve ${curve_oid} is not supported (P-256, P-384, P-521)')
	}
	if point.len != 1 + 2 * coord_len || point[0] != 0x04 {
		return crypto_x509_malformed('EC subjectPublicKey is not an uncompressed ${crv} point')
	}
	x := point[1..1 + coord_len].clone()
	y := point[1 + coord_len..].clone()
	return cx.mk_element(cx.Element{
		name:  'ec-public-key'
		attrs: [crypto_str_attr('crv', crv), crypto_bytes_attr('x', x),
			crypto_bytes_attr('y', y)]
	})
}

// crypto_x509_malformed is the ONE refusal shape for this verb — CXER3700
// (E_CRYPTO_KEY_INVALID), the code every other malformed-key path in this
// module answers, with a message that names what was wrong with the bytes and
// never echoes them.
fn crypto_x509_malformed(why string) cx.Node {
	return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: certificate-key: ${why}')
}

// ── the validity window (RULED: 1402-a) ──────────────────────────────────
//
// `[$crypto:certificate-validity CERT]` REPORTS the window; it never decides.
// The 1287-Q1 contract ("a verb that did SOME of them would read as if it did
// all of them") holds because this verb does exactly one named thing and
// `certificate-key` still does exactly its one — chain building, revocation
// and the name / key-usage constraints stay out for 1287-Q1's reason. It
// exists because `cx-stdlib/saml`'s `metadata` verb reports each published
// key's window, and the administrator importing an IdP's metadata is the one
// party who can act on an expiry (saml.md §3.1, §9; RULED: 1410-b).

const der_tag_utc_time = u8(0x17)
const der_tag_generalized_time = u8(0x18)

// CertValidity is one certificate's Validity, as the canonical datetime
// strings the CXDM carries AND as instants, so a caller that only compares
// does not re-parse what this already decoded.
struct CertValidity {
	not_before string
	not_after  string
	nb_ns      i64
	na_ns      i64
}

// CertTime is one decoded `Time` CHOICE.
struct CertTime {
	text string
	ns   i64
}

pub fn crypto_certificate_validity(arg cx.Node) cx.Node {
	der := crypto_certificate_der(arg) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: certificate-validity expects DER bytes, a PEM certificate, or base64 DER')
	}
	w := crypto_certificate_window(der) or {
		return crypto_x509_validity_malformed(err.msg())
	}
	return cx.mk_map([cx.mk_entry('not-before', time_datetime_node(w.not_before)),
		cx.mk_entry('not-after', time_datetime_node(w.not_after))])
}

// crypto_certificate_window walks a certificate to TBSCertificate's Validity.
// Like the SPKI walk it does NOT count fields — the optional `[0] EXPLICIT
// Version` moves them — it takes the first child SEQUENCE that reads as
// `Validity ::= SEQUENCE { notBefore Time, notAfter Time }` and nothing else.
// That test is exact: `Name` is a SEQUENCE OF SET, `AlgorithmIdentifier`
// opens with an OID, and no other TBSCertificate field is two Time values.
// Every read is bounds-checked by crypto_der_read, so a truncated or hostile
// length answers CXER3700 rather than reading out of bounds.
fn crypto_certificate_window(der []u8) !CertValidity {
	cert := crypto_der_read(der, 0) or { return error('not a DER SEQUENCE') }
	if cert.tag != der_tag_sequence {
		return error('not a DER SEQUENCE')
	}
	tbs := crypto_der_read(der, cert.start) or {
		return error('certificate carries no tbsCertificate')
	}
	if tbs.tag != der_tag_sequence {
		return error('certificate carries no tbsCertificate')
	}
	mut off := tbs.start
	for off < tbs.end {
		fld := crypto_der_read(der, off) or { return error('malformed tbsCertificate field') }
		if fld.tag == der_tag_sequence {
			if w := crypto_der_validity(der, fld) {
				return w
			}
		}
		off = fld.next
	}
	return error('no Validity SEQUENCE of two RFC 5280 Time values')
}

// crypto_der_validity reads ONE candidate Validity. none means "this SEQUENCE
// is not a Validity" — the caller keeps scanning, so a declining answer here
// must never be an error value.
fn crypto_der_validity(der []u8, seq DerTlv) ?CertValidity {
	if seq.start >= seq.end {
		return none
	}
	nb_tlv := crypto_der_read(der, seq.start)?
	if nb_tlv.next > seq.end {
		return none
	}
	nb := crypto_der_time(der, nb_tlv)?
	na_tlv := crypto_der_read(der, nb_tlv.next)?
	// EXACTLY two fields, or this SEQUENCE is something else.
	if na_tlv.next != seq.end {
		return none
	}
	na := crypto_der_time(der, na_tlv)?
	return CertValidity{
		not_before: nb.text
		not_after:  na.text
		nb_ns:      nb.ns
		na_ns:      na.ns
	}
}

// crypto_der_time decodes RFC 5280 §4.1.2.5's `Time`: a `UTCTime`
// `YYMMDDHHMMSSZ` with the 50-year pivot (§4.1.2.5.1 — YY >= 50 is 19YY, YY
// <= 49 is 20YY), or a `GeneralizedTime` `YYYYMMDDHHMMSSZ` (§4.1.2.5.2).
// Both forms are REQUIRED by that section to carry seconds and to be in Z;
// the local-time and fractional-second forms X.680 also allows are refused
// rather than guessed at, because a certificate that uses them was not issued
// under this profile.
fn crypto_der_time(der []u8, t DerTlv) ?CertTime {
	if t.tag != der_tag_utc_time && t.tag != der_tag_generalized_time {
		return none
	}
	s := der[t.start..t.end].bytestr()
	mut year := i64(0)
	mut rest := ''
	if t.tag == der_tag_utc_time {
		if s.len != 13 || s[12] != `Z` {
			return none
		}
		yy := crypto_der_digits(s, 0, 2)?
		year = if yy >= 50 { 1900 + yy } else { 2000 + yy }
		rest = s[2..12]
	} else {
		if s.len != 15 || s[14] != `Z` {
			return none
		}
		year = crypto_der_digits(s, 0, 4)?
		rest = s[4..14]
	}
	mo := crypto_der_digits(rest, 0, 2)?
	d := crypto_der_digits(rest, 2, 2)?
	h := crypto_der_digits(rest, 4, 2)?
	mi := crypto_der_digits(rest, 6, 2)?
	sec := crypto_der_digits(rest, 8, 2)?
	if !valid_date(year, mo, d) || !valid_time_of_day(h, mi, sec) {
		return none
	}
	dt := TDateTime{
		year:   year
		month:  mo
		day:    d
		hour:   h
		minute: mi
		second: sec
		offset: 0
	}
	return CertTime{
		text: dt.datetime_string()
		ns:   dt.instant_ns()
	}
}

fn crypto_der_digits(s string, at int, n int) ?i64 {
	if at + n > s.len {
		return none
	}
	mut v := i64(0)
	for i in at .. at + n {
		if s[i] < `0` || s[i] > `9` {
			return none
		}
		v = v * 10 + i64(s[i] - `0`)
	}
	return v
}

fn crypto_x509_validity_malformed(why string) cx.Node {
	return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: certificate-validity: ${why}')
}

// ── private-key-from-pem (cx-platform-connector#34, owner 2026-10-21 G-1 (a)) ──
//
// `[$crypto:private-key-from-pem TEXT]` reads a PEM-armored private key into
// the signing elements §3.8 already speaks: `[rsa-private-key n= e= d= p= q=
// dp= dq= qi=]` or `[ec-private-key crv= x= y= d=]`. It exists because the key
// a service account is issued arrives as PEM: Google's service-account JSON
// carries its key as a PKCS#8 `-----BEGIN PRIVATE KEY-----` block, and without
// this verb a deployment converts it offline at every rotation.
//
// Three armors are read, by label: `PRIVATE KEY` (PKCS#8, RFC 5208 / 5958),
// `RSA PRIVATE KEY` (PKCS#1, RFC 8017 A.1.2) and `EC PRIVATE KEY` (SEC 1 C.4,
// RFC 5915). An encrypted key — `ENCRYPTED PRIVATE KEY`, or a PKCS#1 block
// carrying `Proc-Type: 4,ENCRYPTED` — is REFUSED by name: decrypting it needs a
// passphrase and a KDF this verb does not take, and reading only the armor of
// one would answer garbage. A public key or certificate block is refused too —
// `certificate-key` reads those, and a verb named for private keys that
// quietly answered a public one would mislead the signer.
//
// It is pure: the bytes in are the key out. The refusal is CXER3700, the code
// every malformed-key path in this module answers; the message names what was
// wrong and never echoes key material.

const der_tag_octet_string = u8(0x04)

pub fn crypto_private_key_from_pem(arg cx.Node) cx.Node {
	text := (crypto_arg_bytes(arg) or {
		return crypto_pem_key_malformed('expects the PEM text as a string or bytes')
	}).bytestr()
	label, der := crypto_pem_block(text) or { return crypto_pem_key_malformed(err.msg()) }
	return match label {
		'PRIVATE KEY' { crypto_pkcs8_key(der) }
		'RSA PRIVATE KEY' { crypto_pkcs1_private_key(der) }
		'EC PRIVATE KEY' { crypto_sec1_private_key(der, '') }
		'ENCRYPTED PRIVATE KEY' { crypto_pem_key_malformed('an encrypted PKCS#8 key is not read — decrypt it first (openssl pkcs8 -nocrypt)') }
		else { crypto_pem_key_malformed('a "${label}" block is not a private key (PRIVATE KEY, RSA PRIVATE KEY or EC PRIVATE KEY)') }
	}
}

// crypto_pem_block finds the first PEM block, checks its END label matches,
// refuses RFC 1421 encryption headers, and base64-decodes the body.
fn crypto_pem_block(text string) !(string, []u8) {
	bi := text.index('-----BEGIN ') or { return error('no "-----BEGIN" armor') }
	rest := text[bi + 11..]
	le := rest.index('-----') or { return error('the BEGIN line is not closed') }
	label := rest[..le]
	body_start := bi + 11 + le + 5
	end_marker := '-----END ${label}-----'
	ei := text.index(end_marker) or { return error('no "-----END ${label}-----" for the "${label}" block') }
	if ei < body_start {
		return error('the "${label}" block is empty')
	}
	body := text[body_start..ei]
	if body.contains('Proc-Type:') || body.contains('DEK-Info:') {
		return error('an encrypted PEM key is not read — decrypt it first (openssl rsa / openssl ec)')
	}
	mut b64 := []u8{cap: body.len}
	for ch in body {
		if ch != ` ` && ch != `\n` && ch != `\r` && ch != `\t` {
			b64 << ch
		}
	}
	if label == 'ENCRYPTED PRIVATE KEY' {
		return label, []u8{}
	}
	der := base64_decode_tolerant(b64.bytestr(), false) or {
		return error('the "${label}" body is not base64')
	}
	if der.len == 0 || der[0] != der_tag_sequence {
		return error('the "${label}" body is not a DER SEQUENCE')
	}
	return label, der
}

// crypto_pkcs8_key reads PrivateKeyInfo / OneAsymmetricKey:
// SEQUENCE { version INTEGER (0|1), AlgorithmIdentifier, privateKey OCTET STRING, … }.
fn crypto_pkcs8_key(der []u8) cx.Node {
	top := crypto_der_read(der, 0) or { return crypto_pem_key_malformed('PKCS#8: not a DER SEQUENCE') }
	if top.tag != der_tag_sequence {
		return crypto_pem_key_malformed('PKCS#8: not a DER SEQUENCE')
	}
	ver := crypto_der_read(der, top.start) or { return crypto_pem_key_malformed('PKCS#8: no version') }
	if ver.tag != der_tag_integer || ver.end - ver.start != 1 || der[ver.start] > 1 {
		return crypto_pem_key_malformed('PKCS#8: version is not 0 or 1')
	}
	alg := crypto_der_read(der, ver.next) or { return crypto_pem_key_malformed('PKCS#8: no AlgorithmIdentifier') }
	if alg.tag != der_tag_sequence {
		return crypto_pem_key_malformed('PKCS#8: no AlgorithmIdentifier')
	}
	oid_tlv := crypto_der_read(der, alg.start) or { return crypto_pem_key_malformed('PKCS#8: no algorithm OID') }
	if oid_tlv.tag != der_tag_oid {
		return crypto_pem_key_malformed('PKCS#8: no algorithm OID')
	}
	alg_oid := crypto_der_oid_dotted(der, oid_tlv.start, oid_tlv.end) or {
		return crypto_pem_key_malformed('PKCS#8: malformed algorithm OID')
	}
	priv := crypto_der_read(der, alg.next) or { return crypto_pem_key_malformed('PKCS#8: no privateKey') }
	if priv.tag != der_tag_octet_string {
		return crypto_pem_key_malformed('PKCS#8: privateKey is not an OCTET STRING')
	}
	inner := der[priv.start..priv.end].clone()
	match alg_oid {
		oid_rsa_encryption {
			return crypto_pkcs1_private_key(inner)
		}
		oid_ec_public_key {
			mut curve_oid := ''
			if alg.end > oid_tlv.next {
				if c := crypto_der_read(der, oid_tlv.next) {
					if c.tag == der_tag_oid {
						curve_oid = crypto_der_oid_dotted(der, c.start, c.end) or { '' }
					}
				}
			}
			if curve_oid == '' {
				return crypto_pem_key_malformed('PKCS#8: an EC key names no curve')
			}
			return crypto_sec1_private_key(inner, curve_oid)
		}
		else {
			return crypto_pem_key_malformed('PKCS#8: algorithm ${alg_oid} is not supported (RSA, or EC over P-256/P-384/P-521)')
		}
	}
}

// crypto_pkcs1_private_key reads RSAPrivateKey (RFC 8017 A.1.2): SEQUENCE {
// version 0, n, e, d, p, q, dp, dq, qi }. A multi-prime key (version 1) is
// refused — the signer's CRT path is two-prime.
fn crypto_pkcs1_private_key(der []u8) cx.Node {
	seq := crypto_der_read(der, 0) or { return crypto_pem_key_malformed('RSAPrivateKey: not a DER SEQUENCE') }
	if seq.tag != der_tag_sequence {
		return crypto_pem_key_malformed('RSAPrivateKey: not a DER SEQUENCE')
	}
	names := ['version', 'n', 'e', 'd', 'p', 'q', 'dp', 'dq', 'qi']
	mut vals := [][]u8{}
	mut off := seq.start
	for name in names {
		t := crypto_der_read(der, off) or { return crypto_pem_key_malformed('RSAPrivateKey: missing ${name}') }
		if t.tag != der_tag_integer {
			return crypto_pem_key_malformed('RSAPrivateKey: ${name} is not an INTEGER')
		}
		v := crypto_der_unsigned_int(der, t.start, t.end) or {
			return crypto_pem_key_malformed('RSAPrivateKey: ${name} is not a non-negative integer')
		}
		vals << v
		off = t.next
	}
	if vals[0].len != 0 {
		return crypto_pem_key_malformed('RSAPrivateKey: a multi-prime key (version 1) is not supported')
	}
	mut attrs := []cx.Attribute{}
	for i in 1 .. names.len {
		if vals[i].len == 0 {
			return crypto_pem_key_malformed('RSAPrivateKey: ${names[i]} is zero')
		}
		attrs << crypto_bytes_attr(names[i], vals[i])
	}
	return cx.mk_element(cx.Element{
		name:  'rsa-private-key'
		attrs: attrs
	})
}

// crypto_sec1_private_key reads ECPrivateKey (RFC 5915): SEQUENCE { version 1,
// privateKey OCTET STRING, [0] parameters (curve OID) OPTIONAL, [1] publicKey
// BIT STRING OPTIONAL }. `curve_oid` is PKCS#8's when the key came wrapped;
// the [0] field governs otherwise and must agree when both are present.
fn crypto_sec1_private_key(der []u8, outer_curve string) cx.Node {
	seq := crypto_der_read(der, 0) or { return crypto_pem_key_malformed('ECPrivateKey: not a DER SEQUENCE') }
	if seq.tag != der_tag_sequence {
		return crypto_pem_key_malformed('ECPrivateKey: not a DER SEQUENCE')
	}
	ver := crypto_der_read(der, seq.start) or { return crypto_pem_key_malformed('ECPrivateKey: no version') }
	if ver.tag != der_tag_integer || ver.end - ver.start != 1 || der[ver.start] != 1 {
		return crypto_pem_key_malformed('ECPrivateKey: version is not 1')
	}
	dk := crypto_der_read(der, ver.next) or { return crypto_pem_key_malformed('ECPrivateKey: no privateKey') }
	if dk.tag != der_tag_octet_string || dk.end <= dk.start {
		return crypto_pem_key_malformed('ECPrivateKey: privateKey is not an OCTET STRING')
	}
	mut curve := outer_curve
	mut point := []u8{}
	mut off := dk.next
	for off < seq.end {
		f := crypto_der_read(der, off) or { return crypto_pem_key_malformed('ECPrivateKey: malformed optional field') }
		if f.tag == 0xa0 {
			c := crypto_der_read(der, f.start) or { return crypto_pem_key_malformed('ECPrivateKey: malformed parameters') }
			if c.tag != der_tag_oid {
				return crypto_pem_key_malformed('ECPrivateKey: parameters are not a named curve')
			}
			inner := crypto_der_oid_dotted(der, c.start, c.end) or {
				return crypto_pem_key_malformed('ECPrivateKey: malformed curve OID')
			}
			if curve != '' && curve != inner {
				return crypto_pem_key_malformed('ECPrivateKey: the curve disagrees with the PKCS#8 algorithm parameters')
			}
			curve = inner
		} else if f.tag == 0xa1 {
			b := crypto_der_read(der, f.start) or { return crypto_pem_key_malformed('ECPrivateKey: malformed publicKey') }
			if b.tag != der_tag_bit_string {
				return crypto_pem_key_malformed('ECPrivateKey: publicKey is not a BIT STRING')
			}
			point = crypto_der_bit_string(der, b.start, b.end) or {
				return crypto_pem_key_malformed('ECPrivateKey: publicKey is not a byte-aligned BIT STRING')
			}
		}
		off = f.next
	}
	if curve == '' {
		return crypto_pem_key_malformed('ECPrivateKey: names no curve')
	}
	crv, coord_len := match curve {
		'1.2.840.10045.3.1.7' { 'P-256', 32 }
		'1.3.132.0.34' { 'P-384', 48 }
		'1.3.132.0.35' { 'P-521', 66 }
		else { '', 0 }
	}
	if crv == '' {
		return crypto_pem_key_malformed('ECPrivateKey: curve ${curve} is not supported (P-256, P-384, P-521)')
	}
	raw := der[dk.start..dk.end]
	if raw.len > coord_len {
		return crypto_pem_key_malformed('ECPrivateKey: the private scalar is wider than ${crv}')
	}
	mut d := []u8{len: coord_len - raw.len}
	d << raw
	mut attrs := [crypto_str_attr('crv', crv)]
	// The public point is carried when the key wrote one (OpenSSL and the
	// cloud issuers do): the signer needs only crv and d, and x/y let a
	// caller derive the verification key without scalar multiplication.
	if point.len > 0 {
		pubkey := crypto_ec_key_element(curve, point)
		if is_err_value(pubkey) {
			return crypto_pem_key_malformed('ECPrivateKey: the public point is not an uncompressed ${crv} point')
		}
		for at in pubkey.element().attrs {
			if at.name in ['x', 'y'] {
				attrs << at
			}
		}
	}
	attrs << crypto_bytes_attr('d', d)
	return cx.mk_element(cx.Element{
		name:  'ec-private-key'
		attrs: attrs
	})
}

fn crypto_pem_key_malformed(why string) cx.Node {
	return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: private-key-from-pem: ${why}')
}
