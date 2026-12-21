module code

import cx
import crypto.sha1
import crypto.sha256
import crypto.sha512
import crypto.blake3
import crypto.ed25519
import crypto.aes
import crypto.cipher
import crypto.argon2
import crypto.rand as crand
import math.big
import encoding.base64

// stdlib_crypto.v — native primitives backing the `cx-stdlib/crypto`
// module (spec/03-approved/stdlib/crypto.md). Keyed / secret / authentication
// primitives are not expressible as pure CX `[?def]` bodies, so the
// bundle bodies (stdlib_bundle.v :: stdlib_src_crypto) forward to the
// `crypto-*` primitives dispatched here (see stdlib_dispatch.v).
//
// ── value model ──────────────────────────────────────────────────────
//   bytes  → ScalarType.bytes_type, raw octets carried as a string.
//   bool   → ScalarType.bool_type.   string → ScalarType.string_type.
//   hmac hasher → [hmac-hasher algo=<str> key=<bytes>] (§3.2). The
//                 hasher is observably immutable: update returns a fresh
//                 element carrying the accumulated buffer.
//   aead   → [aead algo=<str> ciphertext=<bytes> nonce=<bytes> tag=<bytes>]
//            (§3.7). Scalar bytes fields shape to ATTRIBUTES per the
//            simplest-adequate rule (eval.v append_result_field), so the
//            fixtures read `$ct@tag` / `$ct@nonce`.
//   keypair → [keypair public=<bytes> private=<bytes>] (§3.8).
//
// Errors are VALUE nodes (mk_err, eval.v) carrying the spec §5 codes
// CXER3700..CXER3707. The conformance runner matches the bare code in
// `out-err`.
//
// V provides crypto.sha256 / sha512 (digests + block size), crypto.blake3
// (sum_keyed256), crypto.ed25519 (RFC 8032), crypto.argon2 (Argon2id PHC).
// HMAC is implemented inline (ipad/opad over the V digests) so the
// streaming hasher can be observably-immutable. AES-256-GCM, ChaCha20-
// Poly1305 and X25519 are not in V's stdlib and are vendored below per
// their RFCs (no new C deps).

// ── spec §5 error codes ─────────────────────────────────────────────
const crypto_err_key      = 'cx-err:CXER3700' // E_CRYPTO_KEY_INVALID
const crypto_err_mac      = 'cx-err:CXER3701' // E_CRYPTO_MAC_VERIFY_FAILED
const crypto_err_length   = 'cx-err:CXER3703' // E_CRYPTO_LENGTH_INVALID
const crypto_err_aead     = 'cx-err:CXER3704' // E_CRYPTO_AEAD_AUTH_FAILED
const crypto_err_sig      = 'cx-err:CXER3705' // E_CRYPTO_SIGNATURE_INVALID
const crypto_err_password = 'cx-err:CXER3706' // E_CRYPTO_PASSWORD_VERIFY_FAILED
const crypto_err_nonce    = 'cx-err:CXER3707' // E_CRYPTO_NONCE_INVALID

// ── value builders ──────────────────────────────────────────────────

pub fn crypto_bytes_node(buf []u8) cx.Node {
	return bytes_node(buf)
}

pub fn crypto_string_node(s string) cx.Node {
	return cx.mk_string(s)
}

pub fn crypto_bool_node(b bool) cx.Node {
	return cx.mk_bool(b)
}

// crypto_arg_key_bytes reads a KEY argument: a bytes/string scalar, or a
//  wrapping one, CONSUMED here (cxdm.md §12.1: crypto's key inputs
// are secret by default; RULED: SEC-1, Letter 34.3). Only a verb whose answer
// is a MAC, a signature or a verdict — never the key — reads its key through
// this (ed25519-sign since cx-private#1685).
fn crypto_arg_key_bytes(n cx.Node) ?[]u8 {
	if inner := secret_consume(n) {
		return crypto_arg_bytes(inner)
	}
	return crypto_arg_bytes(n)
}

// crypto_arg_bytes extracts raw octets from a bytes/string scalar arg.
fn crypto_arg_bytes(n cx.Node) ?[]u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_octets(n, v)
		}
	}
	note_operand_fault('crypto', 'crypto-', 'bytes', n)
	return none
}

fn crypto_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('crypto', 'crypto-', 'string', n)
	return none
}

fn crypto_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			else {}
		}
	}
	note_operand_fault('crypto', 'crypto-', 'int', n)
	return none
}

// crypto_bytes_attr builds a bytes-valued attribute. Scalar bytes shape
// to attributes per the simplest-adequate rule, so element-literal reads
// (`$x@name`) round-trip.
fn crypto_bytes_attr(name string, buf []u8) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(bytes_image(buf)), cx.AttributeMeta{
		data_type: ?string('bytes')
	})
}

fn crypto_str_attr(name string, s string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(s), cx.AttributeMeta{
		data_type: ?string(none)
	})
}

// crypto_read_field reads a named field off an element: a scalar
// attribute or a `[name value]` child element (the two simplest-adequate
// shapes). Returns the raw octets.
fn crypto_read_field_bytes(el cx.Element, name string) ?[]u8 {
	if b := attr_octets(el, name) {
		return b
	}
	for it in el.items {
		if it.is_element() && it.element_head().name == name && it.element().items.len > 0 {
			it_el := it.element()
			return crypto_arg_bytes(it_el.items[0])
		}
	}
	return none
}

// crypto_read_key_field_bytes reads a PRIVATE-KEY member of a key element
// (`d`, the RSA CRT members, an OKP `private`) the way crypto_arg_key_bytes
// reads a key argument: a child holding a `[?secret]` is CONSUMED here, where
// the value is used and never returned (cxdm.md §12.1, RULED: SEC-1 Letter
// 34.3). Only the SIGNATURE verbs read their key through it — rsa-sign,
// ecdsa-sign, jwt-sign — because their answer is never the key; a reader whose
// answer can carry the field back (a streaming hasher's state, an export) keeps
// crypto_read_field_bytes, which consumes nothing (cx-private#1685).
fn crypto_read_key_field_bytes(el cx.Element, name string) ?[]u8 {
	if b := attr_octets(el, name) {
		return b
	}
	for it in el.items {
		if it.is_element() && it.element_head().name == name && it.element().items.len > 0 {
			return crypto_arg_key_bytes(it.element().items[0])
		}
	}
	return none
}

// crypto_key_element_arg answers a signature verb's KEY argument with a
// `[?secret]` wrapper around the whole key element consumed (the same rule,
// one level up: a key resolved through cx-platform/secrets arrives wrapped).
fn crypto_key_element_arg(n cx.Node) cx.Node {
	if inner := secret_consume(n) {
		return inner
	}
	return n
}

fn crypto_read_field_str(el cx.Element, name string) ?string {
	if sv := el.attr_val(name) {
		return cx.scalar_value_str_public(sv)
	}
	for it in el.items {
		if it.is_element() && it.element_head().name == name && it.element().items.len > 0 {
			it_el := it.element()
			// a field given as a child may carry a `[?secret]` — the client-auth
			// `[secret …]` a connector resolves — consumed here, where the value
			// is used and never returned (RULED: SEC-1, Letter 34.3).
			if inner := secret_consume(it_el.items[0]) {
				return crypto_arg_str(inner)
			}
			return crypto_arg_str(it_el.items[0])
		}
	}
	return none
}

// ── HMAC (RFC 2104), inline over the V digests ──────────────────────
//
// algo → (block size, digest fn). Implementing inline (rather than via
// crypto.hmac.new) lets the streaming hasher accumulate chunks in an
// observably-immutable element value (§3.2 / §2.4).

fn crypto_hmac_params(algo string) ?(int, fn ([]u8) []u8) {
	match algo {
		'sha256' { return 64, sha256.sum256 }
		'sha384' { return 128, sha512.sum384 }
		'sha512' { return 128, sha512.sum512 }
		else { return none }
	}
}

// crypto_hmac computes HMAC(key, msg) for a supported algo.
pub fn crypto_hmac(algo string, key []u8, msg []u8) ?[]u8 {
	block_size, digest := crypto_hmac_params(algo)?
	mut k := key.clone()
	if k.len > block_size {
		k = digest(k)
	}
	if k.len < block_size {
		mut padded := []u8{len: block_size}
		for i in 0 .. k.len {
			padded[i] = k[i]
		}
		k = padded.clone()
	}
	mut ipad := []u8{len: block_size}
	mut opad := []u8{len: block_size}
	for i in 0 .. block_size {
		ipad[i] = k[i] ^ 0x36
		opad[i] = k[i] ^ 0x5c
	}
	mut inner := ipad.clone()
	inner << msg
	inner_digest := digest(inner)
	mut outer := opad.clone()
	outer << inner_digest
	return digest(outer)
}

// ── HKDF (RFC 5869) ─────────────────────────────────────────────────

pub fn crypto_hkdf_extract(algo string, salt []u8, ikm []u8) ?[]u8 {
	hash_len, _ := crypto_hmac_len(algo)?
	mut s := salt.clone()
	if s.len == 0 {
		s = []u8{len: hash_len}
	}
	return crypto_hmac(algo, s, ikm)
}

pub fn crypto_hkdf_expand(algo string, prk []u8, info []u8, length int) ?cx.Node {
	hash_len, _ := crypto_hmac_len(algo)?
	if length <= 0 || length > 255 * hash_len {
		return mk_err(crypto_err_length, 'E_CRYPTO_LENGTH_INVALID: length ${length} out of (0, ${255 * hash_len}]')
	}
	mut okm := []u8{cap: length}
	mut t := []u8{}
	mut counter := u8(1)
	for okm.len < length {
		mut input := t.clone()
		input << info
		input << counter
		t = crypto_hmac(algo, prk, input)?
		okm << t
		counter++
	}
	return crypto_bytes_node(okm[..length].clone())
}

// crypto_hmac_len returns (hash-len-bytes, block-size) for an algo.
fn crypto_hmac_len(algo string) ?(int, int) {
	match algo {
		'sha256' { return 32, 64 }
		'sha384' { return 48, 128 }
		'sha512' { return 64, 128 }
		else { return none }
	}
}

// ── dispatch ────────────────────────────────────────────────────────

// crypto_entropy_prims are the impure crypto surfaces that draw fresh
// OS/CSPRNG randomness (spec/03-approved/stdlib/crypto.md §2.4) — AEAD nonce,
// Ed25519 / X25519 keypair generation, and Argon2id password hashing
// (random salt). They are gated under the `random` capability and
// denied fail-closed BEFORE any algorithm/key/cost validation (§4 /
// security.md). Every other crypto surface (HMAC, HKDF, keyed-BLAKE3,
// verify, sign, aead-decrypt, password-verify, shared-secret) is pure
// and ungated.
// `crypto-rsa-encrypt` draws the OAEP seed / the v1.5 padding octets and
// `crypto-cbc-encrypt` draws the IV, for the reason `aead-encrypt` draws its
// nonce (RULED: 1400-a §3) — a caller-supplied IV is the reuse footgun, and
// a deterministic RSA encryption of a 32-byte content key is a dictionary
// attack. Their decrypting halves stay pure and ungated.
const crypto_entropy_prims = ['crypto-aead-encrypt', 'crypto-ed25519-keypair',
	'crypto-x25519-keypair', 'crypto-password-hash', 'crypto-rsa-encrypt',
	'crypto-cbc-encrypt']

// ── options key sets (README §4.1; cx-private#1812 section 1, RULED:
//    GAPS-1) ─────────────────────────────────────────────────────────
// Every key ANY code path of the verb reads, plus every key §3 documents
// for it. A key outside the set is refused by name (the verb as written,
// the key, the keys taken) under `cx-err:CXER0100` — the module's §5 has no
// options-error row — except `xml-sign`, whose own `$opts` refusal is
// CXER3721 E_XML_SIGN_ARG_INVALID (§3.11.1: "every one of them is a
// statement about the caller's own `$opts`").
const crypto_cbc_opt_keys = ['padding'] // §3.7 cbc-encrypt / cbc-decrypt
const crypto_rsa_sig_opt_keys = ['hash', 'scheme'] // §3.8 rsa-verify / rsa-sign
const crypto_ecdsa_opt_keys = ['curve', 'hash'] // §3.8 ecdsa-verify / ecdsa-sign
const crypto_rsa_encrypt_opt_keys = ['scheme', 'hash', 'mgf1-hash', 'label'] // §3.8 table
const crypto_rsa_decrypt_opt_keys = ['scheme', 'hash', 'mgf1-hash', 'label', 'expected-length']
const crypto_jwt_verify_opt_keys = ['expected-alg', 'expected-iss', 'expected-aud', 'leeway',
	'require'] // §3.10
const crypto_jwt_sign_opt_keys = ['alg', 'kid', 'typ'] // §3.10
const crypto_jwks_fetch_opt_keys = ['transport'] // §3.10 — oidc.md §3.1's transport map
const crypto_xml_sign_opt_keys = ['id', 'references', 'key-info', 'certificate', 'key-name',
	'inclusive-ns', 'after', 'digest'] // §3.11 table

const crypto_err_opts = 'cx-err:CXER0100'

// crypto_opts_gate answers the refusal for an unknown key in the options map
// of the verb `name`, or none (a verb without an options map, an absent
// argument, a non-map argument, or an admitted key set).
fn crypto_opts_gate(name string, args []cx.Node) ?cx.Node {
	match name {
		'crypto-cbc-encrypt' {
			return crypto_opts_at(args, 3, '[\$crypto:cbc-encrypt]', crypto_cbc_opt_keys)
		}
		'crypto-cbc-decrypt' {
			return crypto_opts_at(args, 4, '[\$crypto:cbc-decrypt]', crypto_cbc_opt_keys)
		}
		'crypto-rsa-verify' {
			return crypto_opts_at(args, 3, '[\$crypto:rsa-verify]', crypto_rsa_sig_opt_keys)
		}
		'crypto-rsa-sign' {
			return crypto_opts_at(args, 2, '[\$crypto:rsa-sign]', crypto_rsa_sig_opt_keys)
		}
		'crypto-ecdsa-verify' {
			return crypto_opts_at(args, 3, '[\$crypto:ecdsa-verify]', crypto_ecdsa_opt_keys)
		}
		'crypto-ecdsa-sign' {
			return crypto_opts_at(args, 2, '[\$crypto:ecdsa-sign]', crypto_ecdsa_opt_keys)
		}
		'crypto-rsa-encrypt' {
			return crypto_opts_at(args, 2, '[\$crypto:rsa-encrypt]', crypto_rsa_encrypt_opt_keys)
		}
		'crypto-rsa-decrypt' {
			return crypto_opts_at(args, 2, '[\$crypto:rsa-decrypt]', crypto_rsa_decrypt_opt_keys)
		}
		'crypto-jwt-verify' {
			return crypto_opts_at(args, 3, '[\$crypto:jwt-verify]', crypto_jwt_verify_opt_keys)
		}
		'crypto-jwt-sign' {
			return crypto_opts_at(args, 2, '[\$crypto:jwt-sign]', crypto_jwt_sign_opt_keys)
		}
		'crypto-jwks-fetch' {
			return crypto_opts_at(args, 1, '[\$crypto:jwks-fetch]', crypto_jwks_fetch_opt_keys)
		}
		'crypto-xml-sign' {
			if args.len > 2 && args[2].is_map_node() {
				return opts_refuse_unknown_named('[\$crypto:xml-sign]', crypto_err_xmlsign,
					'E_XML_SIGN_ARG_INVALID', args[2], crypto_xml_sign_opt_keys)
			}
			return none
		}
		'crypto-xml-verify' {
			if args.len > 2 && args[2].is_map_node() {
				return opts_refuse_unknown_named('[\$crypto:xml-verify]', crypto_err_xmlverify,
					'E_XML_VERIFY_FAILED', args[2], crypto_xml_verify_opt_keys)
			}
			return none
		}
		else {
			return none
		}
	}
}

// crypto_opts_at refuses an unknown key in the options map at `idx`, when
// the call carries one. Only a `{…}` map is checked: crypto_opts reads no
// other value (a `[map …]` element reads as no options here), and what a
// non-map argument does is unchanged.
fn crypto_opts_at(args []cx.Node, idx int, verb string, allowed []string) ?cx.Node {
	if idx >= args.len || !args[idx].is_map_node() {
		return none
	}
	return opts_refuse_unknown(verb, crypto_err_opts, args[idx], allowed)
}

pub fn crypto_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if name in crypto_entropy_prims {
		if d := cap_guard('random', name) {
			return d
		}
	}
	if name == 'crypto-jwks-fetch' {
		// §3.10: jwks-fetch GETs over cx-platform/http — net-gated on the URI,
		// and (RULED: 1396-a §4) on the transport's PROXY first, because a
		// refusal that named only the URI would leave the operator adding
		// the wrong host to --allow-net.
		if args.len > 1 {
			pxr := oidc_transport_proxy_resource(oidc_opts_transport(args[1]))
			if pxr != '' {
				if d := cap_guard('net', pxr) {
					return d
				}
			}
		}
		uri := crypto_arg_str(args[0]) or { '' }
		if d := cap_guard('net', uri) {
			return d
		}
	}
	// README §4.1 (RULED: GAPS-1; cx-private#1812, case crypto-156): an
	// options map's key set is closed. Checked here,
	// at the cx-facing dispatch and after the capability gates, so a V
	// caller that hands a helper its own internal map is not re-read.
	if e := crypto_opts_gate(name, args) {
		return e
	}
	match name {
		// ── §3.1 HMAC single-shot ───────────────────────────────────
		'crypto-hmac-sha256', 'crypto-hmac-sha384', 'crypto-hmac-sha512' {
			algo := name.all_after_last('-')
			key := crypto_arg_key_bytes(args[0]) or { return none }
			msg := crypto_arg_bytes(args[1]) or { return none }
			mac := crypto_hmac(algo, key, msg) or { return none }
			return crypto_bytes_node(mac)
		}

		// ── §3.2 HMAC streaming ─────────────────────────────────────
		'crypto-hmac-new' {
			algo := crypto_arg_str(args[0]) or { return none }
			key := crypto_arg_bytes(args[1]) or { return none }
			crypto_hmac_params(algo) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown HMAC algo "${algo}"')
			}
			return cx.mk_element(cx.Element{
				name:  'hmac-hasher'
				attrs: [
					crypto_str_attr('algo', algo),
					crypto_bytes_attr('key', key),
					crypto_bytes_attr('buffer', []u8{}),
				]
			})
		}
		'crypto-hmac-update' {
			h := args[0]
			chunk := crypto_arg_bytes(args[1]) or { return none }
			if !h.is_element() {
				return none
			}
			el := h.element()
			if el.name != 'hmac-hasher' {
				return none
			}
			algo := crypto_read_field_str(el, 'algo') or { return none }
			key := crypto_read_field_bytes(el, 'key') or { return none }
			mut buf := crypto_read_field_bytes(el, 'buffer') or { return none }
			buf << chunk
			return cx.mk_element(cx.Element{
				name:  'hmac-hasher'
				attrs: [
					crypto_str_attr('algo', algo),
					crypto_bytes_attr('key', key),
					crypto_bytes_attr('buffer', buf),
				]
			})
		}
		'crypto-hmac-finalize' {
			h := args[0]
			if !h.is_element() {
				return none
			}
			el := h.element()
			if el.name != 'hmac-hasher' {
				return none
			}
			algo := crypto_read_field_str(el, 'algo') or { return none }
			key := crypto_read_field_bytes(el, 'key') or { return none }
			buf := crypto_read_field_bytes(el, 'buffer') or { return none }
			mac := crypto_hmac(algo, key, buf) or { return none }
			return crypto_bytes_node(mac)
		}

		// ── §3.3 keyed-BLAKE3 ───────────────────────────────────────
		'crypto-blake3-keyed' {
			key := crypto_arg_bytes(args[0]) or { return none }
			msg := crypto_arg_bytes(args[1]) or { return none }
			if key.len != 32 {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: BLAKE3 key must be 32 bytes, got ${key.len}')
			}
			return crypto_bytes_node(blake3.sum_keyed256(msg, key))
		}
		'crypto-blake3-mac-verify' {
			key := crypto_arg_bytes(args[0]) or { return none }
			msg := crypto_arg_bytes(args[1]) or { return none }
			expected := crypto_arg_bytes(args[2]) or { return none }
			if key.len != 32 {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: BLAKE3 key must be 32 bytes, got ${key.len}')
			}
			got := blake3.sum_keyed256(msg, key)
			if !crypto_ct_equal(got, expected) {
				return mk_err(crypto_err_mac, 'E_CRYPTO_MAC_VERIFY_FAILED: BLAKE3 MAC mismatch')
			}
			return crypto_bool_node(true)
		}

		// ── §3.4 HKDF ───────────────────────────────────────────────
		'crypto-hkdf-extract', 'crypto-hkdf-extract-sha512' {
			algo := if name.ends_with('sha512') { 'sha512' } else { 'sha256' }
			salt := crypto_arg_bytes(args[0]) or { return none }
			ikm := crypto_arg_bytes(args[1]) or { return none }
			prk := crypto_hkdf_extract(algo, salt, ikm) or { return none }
			return crypto_bytes_node(prk)
		}
		'crypto-hkdf-expand', 'crypto-hkdf-expand-sha512' {
			algo := if name.ends_with('sha512') { 'sha512' } else { 'sha256' }
			prk := crypto_arg_bytes(args[0]) or { return none }
			info := crypto_arg_bytes(args[1]) or { return none }
			length := crypto_arg_int(args[2]) or { return none }
			return crypto_hkdf_expand(algo, prk, info, int(length))
		}
		'crypto-hkdf', 'crypto-hkdf-sha512' {
			algo := if name.ends_with('sha512') { 'sha512' } else { 'sha256' }
			// cx-core-code#9: the ikm is key material (a shared secret is
			// its natural input, crypto.md §3.7) — a [?secret] one is
			// consumed and the derived key answers secret (cxdm.md §12.3).
			ikm := crypto_arg_key_bytes(args[0]) or { return none }
			salt := crypto_arg_bytes(args[1]) or { return none }
			info := crypto_arg_bytes(args[2]) or { return none }
			length := crypto_arg_int(args[3]) or { return none }
			prk := crypto_hkdf_extract(algo, salt, ikm) or { return none }
			okm := crypto_hkdf_expand(algo, prk, info, int(length)) or { return none }
			if is_secret_wrapper(args[0]) {
				return secret_taint(name, okm)
			}
			return okm
		}

		// ── §3.6 verification ───────────────────────────────────────
		'crypto-hmac-verify' {
			algo := crypto_arg_str(args[0]) or { return none }
			key := crypto_arg_key_bytes(args[1]) or { return none }
			msg := crypto_arg_bytes(args[2]) or { return none }
			expected := crypto_arg_bytes(args[3]) or { return none }
			crypto_hmac_params(algo) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown HMAC algo "${algo}"')
			}
			got := crypto_hmac(algo, key, msg) or { return none }
			if !crypto_ct_equal(got, expected) {
				return mk_err(crypto_err_mac, 'E_CRYPTO_MAC_VERIFY_FAILED: HMAC mismatch')
			}
			return crypto_bool_node(true)
		}

		// ── §3.7 AEAD ───────────────────────────────────────────────
		'crypto-aead-encrypt' {
			return crypto_aead_encrypt(args)
		}
		'crypto-aead-decrypt' {
			return crypto_aead_decrypt(args)
		}

		// ── §3.7/§3.8 XML-Encryption primitives (stdlib_crypto_xmlenc.v,
		//    RULED: 1400-a §3) — RSA key transport and AES-CBC. General,
		//    not saml-private: JWE will want the same four.
		'crypto-rsa-encrypt', 'crypto-rsa-decrypt', 'crypto-cbc-encrypt', 'crypto-cbc-decrypt' {
			return crypto_xmlenc_builtin(name, args)
		}

		// ── §3.8 asymmetric ─────────────────────────────────────────
		'crypto-ed25519-keypair' {
			pub_key, priv := ed25519.generate_key() or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: keypair generation failed')
			}
			// `private` is the 32-byte seed (§3.8); priv is seed||public.
			seed := priv[..32].clone()
			return cx.mk_element(cx.Element{
				name:  'keypair'
				attrs: [
					crypto_bytes_attr('public', pub_key),
					crypto_bytes_attr('private', seed),
				]
			})
		}
		'crypto-ed25519-sign' {
			seed := crypto_arg_key_bytes(args[0]) or { return none }
			msg := crypto_arg_bytes(args[1]) or { return none }
			if seed.len != 32 {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: Ed25519 seed must be 32 bytes, got ${seed.len}')
			}
			priv := ed25519.new_key_from_seed(seed)
			sig := priv.sign(msg) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: signing failed')
			}
			return crypto_bytes_node(sig)
		}
		'crypto-ed25519-verify' {
			pub_key := crypto_arg_bytes(args[0]) or { return none }
			msg := crypto_arg_bytes(args[1]) or { return none }
			sig := crypto_arg_bytes(args[2]) or { return none }
			if pub_key.len != 32 || sig.len != 64 {
				return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: malformed key or signature')
			}
			ok := ed25519.verify(ed25519.PublicKey(pub_key), msg, sig) or {
				return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: verification error')
			}
			if !ok {
				return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: signature does not verify')
			}
			return crypto_bool_node(true)
		}
		'crypto-x25519-keypair' {
			priv := crypto_random_octets(32) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: entropy unavailable')
			}
			mut sk := priv.clone()
			x25519_clamp(mut sk)
			pub_key := x25519_scalar_base_mult(sk)
			return cx.mk_element(cx.Element{
				name:  'keypair'
				attrs: [
					crypto_bytes_attr('public', pub_key),
					crypto_bytes_attr('private', sk),
				]
			})
		}
		'crypto-x25519-shared-secret' {
			// cx-core-code#9 (cxdm.md §12.1/§12.3): the private key is a key
			// input — a [?secret] one is consumed — and the shared secret is
			// key material computed from it, so a secret key answers a secret
			// (secret_taint): emitted, it reads ‹redacted›.
			priv := crypto_arg_key_bytes(args[0]) or { return none }
			peer := crypto_arg_bytes(args[1]) or { return none }
			if priv.len != 32 || peer.len != 32 {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: X25519 keys must be 32 bytes')
			}
			mut sk := priv.clone()
			x25519_clamp(mut sk)
			ss := crypto_bytes_node(x25519_scalar_mult(sk, peer))
			if is_secret_wrapper(args[0]) {
				return secret_taint(name, ss)
			}
			return ss
		}

		'crypto-ecdh-shared-secret' {
			return crypto_ecdh_node(args, name)
		}

		// ── §3.8 rsa/ecdsa verify + sign ────────────────────────────
		'crypto-rsa-verify' {
			return crypto_rsa_verify_node(args)
		}
		'crypto-ecdsa-verify' {
			return crypto_ecdsa_verify_node(args)
		}
		'crypto-rsa-sign' {
			return crypto_rsa_sign_node(args)
		}
		'crypto-ecdsa-sign' {
			return crypto_ecdsa_sign_node(args)
		}

		// ── §3.10 JWT / JWKS ────────────────────────────────────────
		'crypto-jwt-verify' {
			return crypto_jwt_verify(args)
		}
		'crypto-jwt-sign' {
			return crypto_jwt_sign(args)
		}
		'crypto-jwks-fetch' {
			return crypto_jwks_fetch(args)
		}
		'crypto-jwks-parse' {
			json_text := crypto_arg_str(args[0]) or { return none }
			return crypto_jwks_parse(json_text)
		}
		// ── §3.11 enveloped XML-DSig (stdlib_crypto_xmlsign.v,
		//    RULED: 1394-b) — the signer saml's emitters call. Pure: RSA
		//    PKCS#1 v1.5 is deterministic and ECDSA's k is RFC 6979, so
		//    nothing here draws entropy.
		'crypto-xml-sign' {
			return crypto_xml_sign(args)
		}
		// §3.12 the signer's twin (stdlib_crypto_xmlverify.v, cx-private#1507).
		'crypto-xml-verify' {
			return crypto_xml_verify(args)
		}
		'crypto-certificate-key' {
			// #1287 (RULED: 1287-Q1) — the certificate is the other wire form
			// of the JWKS material, so its reader sits beside jwks-parse.
			if args.len != 1 {
				return none
			}
			return crypto_certificate_key(args[0])
		}
		'crypto-private-key-from-pem' {
			// cx-platform-connector#34 (owner 2026-10-21, G-1 (a)) — the key a
			// service account is issued is PEM; this reads it into the signing
			// elements jwt-sign / rsa-sign / ecdsa-sign already take.
			if args.len != 1 {
				return none
			}
			return crypto_private_key_from_pem(args[0])
		}
		'crypto-certificate-validity' {
			// #1402 (RULED: 1402-a) — the window, REPORTED. saml's `metadata`
			// verb publishes each key's validity, and the administrator
			// importing the document is the party who can act on an expiry.
			if args.len != 1 {
				return none
			}
			return crypto_certificate_validity(args[0])
		}
		'crypto-claim' {
			name_arg := crypto_arg_str(args[1]) or { return none }
			return crypto_claim(args[0], name_arg)
		}
		'crypto-jwk-by-kid' {
			kid := crypto_arg_str(args[1]) or { return none }
			return crypto_jwk_by_kid(args[0], kid)
		}

		// ── §3.9 password hashing ───────────────────────────────────
		'crypto-password-hash' {
			return crypto_password_hash(args)
		}
		'crypto-password-verify' {
			password := crypto_arg_bytes(args[0]) or { return none }
			encoded := crypto_arg_str(args[1]) or { return none }
			argon2.compare_hash_and_password(password, encoded.bytes()) or {
				return mk_err(crypto_err_password, 'E_CRYPTO_PASSWORD_VERIFY_FAILED: ${err.msg()}')
			}
			return crypto_bool_node(true)
		}

		else {
			return none
		}
	}
}

// crypto_ct_equal compares two byte buffers in constant time over the
// shorter length, with an unconditional length check (§2.2).
pub fn crypto_ct_equal(a []u8, b []u8) bool {
	if a.len != b.len {
		return false
	}
	mut diff := u8(0)
	for i in 0 .. a.len {
		diff |= a[i] ^ b[i]
	}
	return diff == 0
}

// crypto_password_hash implements §3.9 password-hash via Argon2id PHC.
fn crypto_password_hash(args []cx.Node) cx.Node {
	password := crypto_arg_bytes(args[0]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: password must be bytes')
	}
	cost := args[1]
	if !cost.is_element() {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: cost must be an [argon2-cost …] element')
	}
	cel := cost.element()
	if cel.name != 'argon2-cost' {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: cost must be an [argon2-cost …] element')
	}
	memory := crypto_cost_field(cel, 'memory-kib')
	iterations := crypto_cost_field(cel, 'iterations')
	parallelism := crypto_cost_field(cel, 'parallelism')
	if memory <= 0 || iterations <= 0 || parallelism <= 0 {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: malformed argon2-cost (m=${memory} t=${iterations} p=${parallelism})')
	}
	params := argon2.Params{
		time:    u32(iterations)
		memory:  u32(memory)
		threads: u8(parallelism)
		key_len: 32
	}
	enc := argon2.generate_from_password_with_params(password, params) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${err.msg()}')
	}
	return crypto_string_node(enc)
}

// crypto_cost_field reads an int cost field from the [argon2-cost …]
// element (attribute or `[name value]` child); -1 when absent/malformed.
fn crypto_cost_field(el cx.Element, name string) i64 {
	if sv := el.attr_val(name) {
		return cx.scalar_value_str_public(sv).i64()
	}
	for it in el.items {
		if it.is_element() && it.element_head().name == name && it.element().items.len > 0 {
			it_el := it.element()
			if v := crypto_arg_int(it_el.items[0]) {
				return v
			}
		}
	}
	return -1
}

// ── AEAD: AES-128/192/256-GCM + ChaCha20-Poly1305 ───────────────────

// crypto_aead_keylen maps an AEAD algorithm to its key length. The three
// AES-GCM identifiers name the key length, so a key of another length is a
// refusal rather than a quietly different cipher. 128 and 192 came in with
// XML Encryption (xmlenc11#aes128-gcm / #aes192-gcm, RULED: 1400-a §3);
// underneath, `aes.new_cipher` always took all three lengths — the old
// `key.len != 32` was a gate, not a primitive.
fn crypto_aead_keylen(algo string) ?int {
	match algo {
		'aes-128-gcm' { return 16 }
		'aes-192-gcm' { return 24 }
		'aes-256-gcm' { return 32 }
		'chacha20-poly1305' { return 32 }
		else { return none }
	}
}

fn crypto_aead_is_gcm(algo string) bool {
	return algo.ends_with('-gcm')
}

fn crypto_aead_encrypt(args []cx.Node) cx.Node {
	algo := crypto_arg_str(args[0]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: algo must be a string')
	}
	key := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: key must be bytes')
	}
	plaintext := crypto_arg_bytes(args[2]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: plaintext must be bytes')
	}
	aad := crypto_arg_bytes(args[3]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: aad must be bytes')
	}
	klen := crypto_aead_keylen(algo) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown AEAD algo "${algo}"')
	}
	if key.len != klen {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${algo} key must be ${klen} bytes, got ${key.len}')
	}
	nonce := crypto_random_octets(12) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: entropy unavailable')
	}
	mut ciphertext := []u8{}
	mut tag := []u8{}
	if crypto_aead_is_gcm(algo) {
		ciphertext, tag = aes_gcm_seal(key, nonce, plaintext, aad) or {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: AES-GCM error')
		}
	} else {
		ciphertext, tag = chacha20poly1305_seal(key, nonce, plaintext, aad)
	}
	return cx.mk_element(cx.Element{
		name:  'aead'
		attrs: [
			crypto_str_attr('algo', algo),
			crypto_bytes_attr('ciphertext', ciphertext),
			crypto_bytes_attr('nonce', nonce),
			crypto_bytes_attr('tag', tag),
		]
	})
}

fn crypto_aead_decrypt(args []cx.Node) cx.Node {
	algo := crypto_arg_str(args[0]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: algo must be a string')
	}
	key := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: key must be bytes')
	}
	aead := args[2]
	aad := crypto_arg_bytes(args[3]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: aad must be bytes')
	}
	klen := crypto_aead_keylen(algo) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown AEAD algo "${algo}"')
	}
	if key.len != klen {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${algo} key must be ${klen} bytes, got ${key.len}')
	}
	if !aead.is_element() {
		return mk_err(crypto_err_aead, 'E_CRYPTO_AEAD_AUTH_FAILED: malformed aead value')
	}
	ael := aead.element()
	ciphertext := crypto_read_field_bytes(ael, 'ciphertext') or {
		return mk_err(crypto_err_aead, 'E_CRYPTO_AEAD_AUTH_FAILED: missing ciphertext')
	}
	nonce := crypto_read_field_bytes(ael, 'nonce') or {
		return mk_err(crypto_err_nonce, 'E_CRYPTO_NONCE_INVALID: missing nonce')
	}
	tag := crypto_read_field_bytes(ael, 'tag') or {
		return mk_err(crypto_err_nonce, 'E_CRYPTO_NONCE_INVALID: missing tag')
	}
	if nonce.len != 12 {
		return mk_err(crypto_err_nonce, 'E_CRYPTO_NONCE_INVALID: nonce must be 12 bytes, got ${nonce.len}')
	}
	if tag.len != 16 {
		return mk_err(crypto_err_nonce, 'E_CRYPTO_NONCE_INVALID: tag must be 16 bytes, got ${tag.len}')
	}
	mut plaintext := []u8{}
	mut ok := false
	if crypto_aead_is_gcm(algo) {
		plaintext, ok = aes_gcm_open(key, nonce, ciphertext, tag, aad) or {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: AES-GCM error')
		}
	} else {
		plaintext, ok = chacha20poly1305_open(key, nonce, ciphertext, tag, aad)
	}
	if !ok {
		return mk_err(crypto_err_aead, 'E_CRYPTO_AEAD_AUTH_FAILED: authentication tag mismatch')
	}
	return crypto_bytes_node(plaintext)
}

// random_crypto_bytes reads n fresh OS/CSPRNG bytes. Moved here from the
// random pack file (I4, #651/#516): crypto's entropy-drawing surfaces must
// survive in artifacts built with `-d cx_no_pack_random`; both files share
// this ONE definition (same module).
fn random_crypto_bytes(n int) ?string {
	if n < 0 {
		return none
	}
	if n == 0 {
		return ''
	}
	buf := crand.bytes(n) or { return none }
	return buf.bytestr()
}

// crypto_random_octets draws n fresh CSPRNG bytes (shared with the
// random module's source). Returns none on entropy failure.
pub fn crypto_random_octets(n int) ?[]u8 {
	s := random_crypto_bytes(n)?
	return s.bytes()
}

// ════════════════════════════════════════════════════════════════════
// Vendored primitives not present in V's stdlib.
// ════════════════════════════════════════════════════════════════════

// ── AES-256-GCM (NIST SP 800-38D), over crypto.aes block ────────────
//
// Counter mode with GHASH over GF(2^128). 12-byte nonce → J0 = nonce ||
// 0x00000001 (the §7.1 standard case). Tag is GHASH(AAD, C) ⊕ E(K, J0).

fn gcm_block(c cipher.Block, src []u8) []u8 {
	mut dst := []u8{len: 16}
	c.encrypt(mut dst, src)
	return dst
}

// gf_mult multiplies two 128-bit blocks in GF(2^128) (GCM bit-reflected
// polynomial x^128 + x^7 + x^2 + x + 1, reduction constant 0xe1…).
fn gf_mult(x []u8, y []u8) []u8 {
	mut z := []u8{len: 16}
	mut v := y.clone()
	for i in 0 .. 128 {
		bit := (x[i / 8] >> (7 - u8(i % 8))) & 1
		if bit == 1 {
			for j in 0 .. 16 {
				z[j] ^= v[j]
			}
		}
		// v = v >> 1, with reduction when the low bit was set.
		mut lsb := v[15] & 1
		for j := 15; j > 0; j-- {
			v[j] = (v[j] >> 1) | ((v[j - 1] & 1) << 7)
		}
		v[0] = v[0] >> 1
		if lsb == 1 {
			v[0] ^= 0xe1
		}
	}
	return z
}

// ghash computes the GHASH of data under hash subkey h (zero-padded
// per 16-byte block).
fn ghash(h []u8, data []u8) []u8 {
	mut y := []u8{len: 16}
	mut i := 0
	for i < data.len {
		mut block := []u8{len: 16}
		end := if i + 16 <= data.len { i + 16 } else { data.len }
		for j in i .. end {
			block[j - i] = data[j]
		}
		for j in 0 .. 16 {
			y[j] ^= block[j]
		}
		y = gf_mult(y, h)
		i += 16
	}
	return y
}

// gcm_inc32 increments the low 32 bits of a 16-byte counter block.
fn gcm_inc32(mut ctr []u8) {
	mut n := u32(ctr[12]) << 24 | u32(ctr[13]) << 16 | u32(ctr[14]) << 8 | u32(ctr[15])
	n += 1
	ctr[12] = u8(n >> 24)
	ctr[13] = u8(n >> 16)
	ctr[14] = u8(n >> 8)
	ctr[15] = u8(n)
}

// gcm_ctr applies AES-CTR starting at counter j0+1, returning input
// xored with the keystream.
fn gcm_ctr(c cipher.Block, j0 []u8, input []u8) []u8 {
	mut ctr := j0.clone()
	mut out := []u8{cap: input.len}
	mut i := 0
	for i < input.len {
		gcm_inc32(mut ctr)
		ks := gcm_block(c, ctr)
		end := if i + 16 <= input.len { i + 16 } else { input.len }
		for j in i .. end {
			out << input[j] ^ ks[j - i]
		}
		i += 16
	}
	return out
}

// gcm_lengths builds the 16-byte trailing block: len(AAD)·8 || len(C)·8
// as 64-bit big-endian values.
fn gcm_lengths(aad_len int, c_len int) []u8 {
	mut b := []u8{len: 16}
	a_bits := u64(aad_len) * 8
	c_bits := u64(c_len) * 8
	for i in 0 .. 8 {
		b[7 - i] = u8(a_bits >> (u32(i) * 8))
		b[15 - i] = u8(c_bits >> (u32(i) * 8))
	}
	return b
}

fn gcm_tag(h []u8, ej0 []u8, aad []u8, ciphertext []u8) []u8 {
	mut s := []u8{cap: aad.len + ciphertext.len + 32}
	s << aad
	gcm_pad16(mut s)
	s << ciphertext
	gcm_pad16(mut s)
	s << gcm_lengths(aad.len, ciphertext.len)
	g := ghash(h, s)
	mut tag := []u8{len: 16}
	for i in 0 .. 16 {
		tag[i] = g[i] ^ ej0[i]
	}
	return tag
}

fn gcm_pad16(mut s []u8) {
	for s.len % 16 != 0 {
		s << u8(0)
	}
}

fn aes_gcm_seal(key []u8, nonce []u8, plaintext []u8, aad []u8) ?([]u8, []u8) {
	c := aes.new_cipher(key)
	h := gcm_block(c, []u8{len: 16})
	mut j0 := nonce.clone()
	j0 << [u8(0), 0, 0, 1]
	ciphertext := gcm_ctr(c, j0, plaintext)
	ej0 := gcm_block(c, j0)
	tag := gcm_tag(h, ej0, aad, ciphertext)
	return ciphertext, tag
}

fn aes_gcm_open(key []u8, nonce []u8, ciphertext []u8, tag []u8, aad []u8) ?([]u8, bool) {
	c := aes.new_cipher(key)
	h := gcm_block(c, []u8{len: 16})
	mut j0 := nonce.clone()
	j0 << [u8(0), 0, 0, 1]
	ej0 := gcm_block(c, j0)
	want := gcm_tag(h, ej0, aad, ciphertext)
	if !crypto_ct_equal(want, tag) {
		return []u8{}, false
	}
	plaintext := gcm_ctr(c, j0, ciphertext)
	return plaintext, true
}

// ── ChaCha20-Poly1305 AEAD (RFC 8439) ───────────────────────────────

fn chacha_rotl(x u32, n u32) u32 {
	return (x << n) | (x >> (32 - n))
}

fn chacha_quarter_round(mut s []u32, a int, b int, c int, d int) {
	s[a] += s[b]  s[d] ^= s[a]  s[d] = chacha_rotl(s[d], 16)
	s[c] += s[d]  s[b] ^= s[c]  s[b] = chacha_rotl(s[b], 12)
	s[a] += s[b]  s[d] ^= s[a]  s[d] = chacha_rotl(s[d], 8)
	s[c] += s[d]  s[b] ^= s[c]  s[b] = chacha_rotl(s[b], 7)
}

fn le32(b []u8, off int) u32 {
	return u32(b[off]) | u32(b[off + 1]) << 8 | u32(b[off + 2]) << 16 | u32(b[off + 3]) << 24
}

// chacha20_block produces the 64-byte keystream block for counter.
fn chacha20_block(key []u8, counter u32, nonce []u8) []u8 {
	mut s := []u32{len: 16}
	s[0] = 0x61707865
	s[1] = 0x3320646e
	s[2] = 0x79622d32
	s[3] = 0x6b206574
	for i in 0 .. 8 {
		s[4 + i] = le32(key, i * 4)
	}
	s[12] = counter
	s[13] = le32(nonce, 0)
	s[14] = le32(nonce, 4)
	s[15] = le32(nonce, 8)
	mut w := s.clone()
	for _ in 0 .. 10 {
		chacha_quarter_round(mut w, 0, 4, 8, 12)
		chacha_quarter_round(mut w, 1, 5, 9, 13)
		chacha_quarter_round(mut w, 2, 6, 10, 14)
		chacha_quarter_round(mut w, 3, 7, 11, 15)
		chacha_quarter_round(mut w, 0, 5, 10, 15)
		chacha_quarter_round(mut w, 1, 6, 11, 12)
		chacha_quarter_round(mut w, 2, 7, 8, 13)
		chacha_quarter_round(mut w, 3, 4, 9, 14)
	}
	mut out := []u8{len: 64}
	for i in 0 .. 16 {
		v := w[i] + s[i]
		out[i * 4] = u8(v)
		out[i * 4 + 1] = u8(v >> 8)
		out[i * 4 + 2] = u8(v >> 16)
		out[i * 4 + 3] = u8(v >> 24)
	}
	return out
}

// chacha20_xor encrypts/decrypts input under (key, nonce) starting at the
// given block counter.
fn chacha20_xor(key []u8, counter u32, nonce []u8, input []u8) []u8 {
	mut out := []u8{cap: input.len}
	mut ctr := counter
	mut i := 0
	for i < input.len {
		ks := chacha20_block(key, ctr, nonce)
		end := if i + 64 <= input.len { i + 64 } else { input.len }
		for j in i .. end {
			out << input[j] ^ ks[j - i]
		}
		ctr += 1
		i += 64
	}
	return out
}

// ── Poly1305 (RFC 8439 §2.5) over 130-bit arithmetic via u32 limbs ──

fn poly1305_mac(key []u8, msg []u8) []u8 {
	// r (clamped) + s, little-endian 16-byte halves.
	mut r := [u64(0), 0, 0, 0, 0]
	mut h := [u64(0), 0, 0, 0, 0]
	// Load r as 5 26-bit limbs with the RFC clamp.
	t0 := le32(key, 0)
	t1 := le32(key, 4)
	t2 := le32(key, 8)
	t3 := le32(key, 12)
	r[0] = u64(t0 & 0x3ffffff)
	// RFC 8439 §2.5.1 clamps r's limb 1 too (r &= 0x0ffffffc0ffffffc0ffffffc0fffffff):
	// unclamped it, every tag differed from every other implementation's and
	// only round-tripped with itself (cx-core-code#126)
	r[1] = u64(((u64(t1) << 32 | u64(t0)) >> 26) & 0x3ffff03)
	r[2] = u64(((u64(t2) << 32 | u64(t1)) >> 20) & 0x3ffc0ff)
	r[3] = u64(((u64(t3) << 32 | u64(t2)) >> 14) & 0x3f03fff)
	r[4] = u64((u64(t3) >> 8) & 0x00fffff)
	s1 := r[1] * 5
	s2 := r[2] * 5
	s3 := r[3] * 5
	s4 := r[4] * 5
	mut i := 0
	for i < msg.len {
		end := if i + 16 <= msg.len { i + 16 } else { msg.len }
		mut block := []u8{len: 17}
		for j in i .. end {
			block[j - i] = msg[j]
		}
		block[end - i] = 1
		b0 := le32(block, 0)
		b1 := le32(block, 4)
		b2 := le32(block, 8)
		b3 := le32(block, 12)
		hibit := u64(block[16])
		h[0] += u64(b0 & 0x3ffffff)
		h[1] += u64(((u64(b1) << 32 | u64(b0)) >> 26) & 0x3ffffff)
		h[2] += u64(((u64(b2) << 32 | u64(b1)) >> 20) & 0x3ffffff)
		h[3] += u64(((u64(b3) << 32 | u64(b2)) >> 14) & 0x3ffffff)
		h[4] += u64((u64(b3) >> 8) | (hibit << 24))
		// h *= r mod (2^130 - 5)
		d0 := h[0] * r[0] + h[1] * s4 + h[2] * s3 + h[3] * s2 + h[4] * s1
		d1 := h[0] * r[1] + h[1] * r[0] + h[2] * s4 + h[3] * s3 + h[4] * s2
		d2 := h[0] * r[2] + h[1] * r[1] + h[2] * r[0] + h[3] * s4 + h[4] * s3
		d3 := h[0] * r[3] + h[1] * r[2] + h[2] * r[1] + h[3] * r[0] + h[4] * s4
		d4 := h[0] * r[4] + h[1] * r[3] + h[2] * r[2] + h[3] * r[1] + h[4] * r[0]
		mut c := u64(0)
		mut nd0 := d0
		c = nd0 >> 26
		h[0] = nd0 & 0x3ffffff
		nd1 := d1 + c
		c = nd1 >> 26
		h[1] = nd1 & 0x3ffffff
		nd2 := d2 + c
		c = nd2 >> 26
		h[2] = nd2 & 0x3ffffff
		nd3 := d3 + c
		c = nd3 >> 26
		h[3] = nd3 & 0x3ffffff
		nd4 := d4 + c
		c = nd4 >> 26
		h[4] = nd4 & 0x3ffffff
		h[0] += c * 5
		c = h[0] >> 26
		h[0] = h[0] & 0x3ffffff
		h[1] += c
		i += 16
	}
	// Final reduction / carry propagation.
	mut c := h[1] >> 26
	h[1] = h[1] & 0x3ffffff
	h[2] += c
	c = h[2] >> 26
	h[2] = h[2] & 0x3ffffff
	h[3] += c
	c = h[3] >> 26
	h[3] = h[3] & 0x3ffffff
	h[4] += c
	c = h[4] >> 26
	h[4] = h[4] & 0x3ffffff
	h[0] += c * 5
	c = h[0] >> 26
	h[0] = h[0] & 0x3ffffff
	h[1] += c
	// Compute h - p and select.
	mut g := [u64(0), 0, 0, 0, 0]
	g[0] = h[0] + 5
	c = g[0] >> 26
	g[0] = g[0] & 0x3ffffff
	g[1] = h[1] + c
	c = g[1] >> 26
	g[1] = g[1] & 0x3ffffff
	g[2] = h[2] + c
	c = g[2] >> 26
	g[2] = g[2] & 0x3ffffff
	g[3] = h[3] + c
	c = g[3] >> 26
	g[3] = g[3] & 0x3ffffff
	g[4] = h[4] + c - (u64(1) << 26)
	mask := (g[4] >> 63) - 1 // 0xff..ff if g[4] did NOT borrow → use g
	mut nmask := ~mask
	for j in 0 .. 5 {
		h[j] = (h[j] & nmask) | (g[j] & mask)
	}
	// Serialize h (26-bit limbs) to a 128-bit little-endian value.
	mut f := [u64(0), 0, 0, 0]
	f[0] = (h[0] | (h[1] << 26)) & 0xffffffff
	f[1] = ((h[1] >> 6) | (h[2] << 20)) & 0xffffffff
	f[2] = ((h[2] >> 12) | (h[3] << 14)) & 0xffffffff
	f[3] = ((h[3] >> 18) | (h[4] << 8)) & 0xffffffff
	// Add s.
	mut acc := u64(0)
	mut out := []u8{len: 16}
	for j in 0 .. 4 {
		acc += f[j] + u64(le32(key, 16 + j * 4))
		out[j * 4] = u8(acc)
		out[j * 4 + 1] = u8(acc >> 8)
		out[j * 4 + 2] = u8(acc >> 16)
		out[j * 4 + 3] = u8(acc >> 24)
		acc = acc >> 32
	}
	return out
}

// poly1305_key derives the one-time Poly1305 key from the ChaCha20
// keystream block 0 (RFC 8439 §2.6).
fn poly1305_key(key []u8, nonce []u8) []u8 {
	block := chacha20_block(key, 0, nonce)
	return block[..32].clone()
}

// chacha_aead_input builds the Poly1305 input: AAD || pad16 || C ||
// pad16 || len(AAD) || len(C) (each 8-byte little-endian).
fn chacha_aead_input(aad []u8, ciphertext []u8) []u8 {
	mut s := []u8{}
	s << aad
	for s.len % 16 != 0 {
		s << u8(0)
	}
	s << ciphertext
	for s.len % 16 != 0 {
		s << u8(0)
	}
	mut lens := []u8{len: 16}
	a := u64(aad.len)
	c := u64(ciphertext.len)
	for i in 0 .. 8 {
		lens[i] = u8(a >> (u32(i) * 8))
		lens[8 + i] = u8(c >> (u32(i) * 8))
	}
	s << lens
	return s
}

fn chacha20poly1305_seal(key []u8, nonce []u8, plaintext []u8, aad []u8) ([]u8, []u8) {
	otk := poly1305_key(key, nonce)
	ciphertext := chacha20_xor(key, 1, nonce, plaintext)
	tag := poly1305_mac(otk, chacha_aead_input(aad, ciphertext))
	return ciphertext, tag
}

fn chacha20poly1305_open(key []u8, nonce []u8, ciphertext []u8, tag []u8, aad []u8) ([]u8, bool) {
	otk := poly1305_key(key, nonce)
	want := poly1305_mac(otk, chacha_aead_input(aad, ciphertext))
	if !crypto_ct_equal(want, tag) {
		return []u8{}, false
	}
	plaintext := chacha20_xor(key, 1, nonce, ciphertext)
	return plaintext, true
}

// ── X25519 (RFC 7748) — Montgomery ladder over GF(2^255 - 19) ───────

pub fn x25519_clamp(mut k []u8) {
	k[0] &= 248
	k[31] &= 127
	k[31] |= 64
}

// ── X25519 field arithmetic: radix-2^51, 5×u64 limbs (ref10 style) ──
//
// A field element is five u64 limbs h0..h4 each holding ~51 bits, value =
// h0 + h1·2^51 + h2·2^102 + h3·2^153 + h4·2^204 (mod p = 2^255 - 19).
// This representation keeps every limb well below 2^64 after a carry pass,
// giving clean, input-independent modular arithmetic.

const fe_mask51 = u64(0x7ffffffffffff) // 2^51 - 1

struct Fe {
mut:
	l [5]u64
}

fn load64_le(b []u8, off int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(b[off + i]) << (u32(i) * 8)
	}
	return v
}

fn fe_from_bytes(b []u8) Fe {
	mut f := Fe{}
	f.l[0] = load64_le(b, 0) & fe_mask51
	f.l[1] = (load64_le(b, 6) >> 3) & fe_mask51
	f.l[2] = (load64_le(b, 12) >> 6) & fe_mask51
	f.l[3] = (load64_le(b, 19) >> 1) & fe_mask51
	f.l[4] = (load64_le(b, 24) >> 12) & fe_mask51
	return f
}

// fe_carry normalizes limbs so each is < 2^51, folding the top carry ×19.
fn fe_carry(mut f Fe) {
	mut c := u64(0)
	c = f.l[0] >> 51
	f.l[0] &= fe_mask51
	f.l[1] += c
	c = f.l[1] >> 51
	f.l[1] &= fe_mask51
	f.l[2] += c
	c = f.l[2] >> 51
	f.l[2] &= fe_mask51
	f.l[3] += c
	c = f.l[3] >> 51
	f.l[3] &= fe_mask51
	f.l[4] += c
	c = f.l[4] >> 51
	f.l[4] &= fe_mask51
	f.l[0] += c * 19
	c = f.l[0] >> 51
	f.l[0] &= fe_mask51
	f.l[1] += c
}

fn fe_to_bytes(f Fe) []u8 {
	mut t := f
	fe_carry(mut t)
	// Conditionally subtract p = 2^255 - 19 to reach canonical form.
	// q = (h + 19) / 2^255 — whether h >= p.
	mut q := (t.l[0] + 19) >> 51
	q = (t.l[1] + q) >> 51
	q = (t.l[2] + q) >> 51
	q = (t.l[3] + q) >> 51
	q = (t.l[4] + q) >> 51
	t.l[0] += 19 * q
	t.l[1] += t.l[0] >> 51
	t.l[0] &= fe_mask51
	t.l[2] += t.l[1] >> 51
	t.l[1] &= fe_mask51
	t.l[3] += t.l[2] >> 51
	t.l[2] &= fe_mask51
	t.l[4] += t.l[3] >> 51
	t.l[3] &= fe_mask51
	t.l[4] &= fe_mask51
	// Pack 5×51-bit limbs into 32 little-endian bytes.
	mut acc := [u64(0), 0, 0, 0]
	acc[0] = t.l[0] | (t.l[1] << 51)
	acc[1] = (t.l[1] >> 13) | (t.l[2] << 38)
	acc[2] = (t.l[2] >> 26) | (t.l[3] << 25)
	acc[3] = (t.l[3] >> 39) | (t.l[4] << 12)
	mut out := []u8{len: 32}
	for i in 0 .. 4 {
		for j in 0 .. 8 {
			out[i * 8 + j] = u8(acc[i] >> (u32(j) * 8))
		}
	}
	return out
}

fn fe_zero() Fe {
	return Fe{}
}

fn fe_one() Fe {
	mut f := Fe{}
	f.l[0] = 1
	return f
}

fn fe_add(a Fe, b Fe) Fe {
	mut r := Fe{}
	for i in 0 .. 5 {
		r.l[i] = a.l[i] + b.l[i]
	}
	return r
}

// fe_sub computes a - b. Adds 2·p (per-limb biased) to stay non-negative
// before the subtraction, then carries.
fn fe_sub(a Fe, b Fe) Fe {
	mut r := Fe{}
	// 2p limbs: 2*(2^51-1) for low limbs, with the -19 fold on limb 0.
	r.l[0] = a.l[0] + 0xfffffffffffda - b.l[0]
	r.l[1] = a.l[1] + 0xffffffffffffe - b.l[1]
	r.l[2] = a.l[2] + 0xffffffffffffe - b.l[2]
	r.l[3] = a.l[3] + 0xffffffffffffe - b.l[3]
	r.l[4] = a.l[4] + 0xffffffffffffe - b.l[4]
	fe_carry(mut r)
	return r
}

fn mul128(a u64, b u64) (u64, u64) {
	a_lo := a & 0xffffffff
	a_hi := a >> 32
	b_lo := b & 0xffffffff
	b_hi := b >> 32
	ll := a_lo * b_lo
	lh := a_lo * b_hi
	hl := a_hi * b_lo
	hh := a_hi * b_hi
	mut lo := ll
	mut hi := hh
	mid1 := lh
	mid2 := hl
	t := lo + (mid1 << 32)
	if t < lo {
		hi += 1
	}
	lo = t
	hi += mid1 >> 32
	t2 := lo + (mid2 << 32)
	if t2 < lo {
		hi += 1
	}
	lo = t2
	hi += mid2 >> 32
	return lo, hi
}

// add128 adds (lo,hi) accumulators.
fn add128(alo u64, ahi u64, blo u64, bhi u64) (u64, u64) {
	lo := alo + blo
	mut hi := ahi + bhi
	if lo < alo {
		hi += 1
	}
	return lo, hi
}

fn fe_mul(a Fe, b Fe) Fe {
	// Schoolbook with the 2^255≡19 fold: cross terms above limb 4 are
	// pre-multiplied by 19. Accumulate each output limb in a 128-bit
	// (lo,hi) pair, then carry down through 51-bit limbs.
	b1_19 := b.l[1] * 19
	b2_19 := b.l[2] * 19
	b3_19 := b.l[3] * 19
	b4_19 := b.l[4] * 19

	mut r := [u64(0), 0, 0, 0, 0]

	// helper inline via repeated mul/add
	mut lo0, mut h0 := mul128(a.l[0], b.l[0])
	mut t1lo, mut t1hi := mul128(a.l[1], b4_19)
	lo0, h0 = add128(lo0, h0, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[2], b3_19)
	lo0, h0 = add128(lo0, h0, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[3], b2_19)
	lo0, h0 = add128(lo0, h0, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[4], b1_19)
	lo0, h0 = add128(lo0, h0, t1lo, t1hi)

	mut lo1, mut h1 := mul128(a.l[0], b.l[1])
	t1lo, t1hi = mul128(a.l[1], b.l[0])
	lo1, h1 = add128(lo1, h1, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[2], b4_19)
	lo1, h1 = add128(lo1, h1, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[3], b3_19)
	lo1, h1 = add128(lo1, h1, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[4], b2_19)
	lo1, h1 = add128(lo1, h1, t1lo, t1hi)

	mut lo2, mut h2 := mul128(a.l[0], b.l[2])
	t1lo, t1hi = mul128(a.l[1], b.l[1])
	lo2, h2 = add128(lo2, h2, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[2], b.l[0])
	lo2, h2 = add128(lo2, h2, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[3], b4_19)
	lo2, h2 = add128(lo2, h2, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[4], b3_19)
	lo2, h2 = add128(lo2, h2, t1lo, t1hi)

	mut lo3, mut h3 := mul128(a.l[0], b.l[3])
	t1lo, t1hi = mul128(a.l[1], b.l[2])
	lo3, h3 = add128(lo3, h3, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[2], b.l[1])
	lo3, h3 = add128(lo3, h3, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[3], b.l[0])
	lo3, h3 = add128(lo3, h3, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[4], b4_19)
	lo3, h3 = add128(lo3, h3, t1lo, t1hi)

	mut lo4, mut h4 := mul128(a.l[0], b.l[4])
	t1lo, t1hi = mul128(a.l[1], b.l[3])
	lo4, h4 = add128(lo4, h4, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[2], b.l[2])
	lo4, h4 = add128(lo4, h4, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[3], b.l[1])
	lo4, h4 = add128(lo4, h4, t1lo, t1hi)
	t1lo, t1hi = mul128(a.l[4], b.l[0])
	lo4, h4 = add128(lo4, h4, t1lo, t1hi)

	// Carry chain: each (lo,hi) → 51-bit limb + carry to next.
	mut c := u64(0)
	r[0] = lo0 & fe_mask51
	c = (lo0 >> 51) | (h0 << 13)
	lo1n, h1n := add128(lo1, h1, c, 0)
	r[1] = lo1n & fe_mask51
	c = (lo1n >> 51) | (h1n << 13)
	lo2n, h2n := add128(lo2, h2, c, 0)
	r[2] = lo2n & fe_mask51
	c = (lo2n >> 51) | (h2n << 13)
	lo3n, h3n := add128(lo3, h3, c, 0)
	r[3] = lo3n & fe_mask51
	c = (lo3n >> 51) | (h3n << 13)
	lo4n, h4n := add128(lo4, h4, c, 0)
	r[4] = lo4n & fe_mask51
	c = (lo4n >> 51) | (h4n << 13)
	// Fold final carry ×19 into limb 0 and propagate once.
	r[0] += c * 19
	r[1] += r[0] >> 51
	r[0] &= fe_mask51
	mut out := Fe{}
	for i in 0 .. 5 {
		out.l[i] = r[i]
	}
	return out
}

fn fe_sq(a Fe) Fe {
	return fe_mul(a, a)
}

fn fe_mul_small(a Fe, k u64) Fe {
	mut r := [u64(0), 0, 0, 0, 0]
	mut hi := [u64(0), 0, 0, 0, 0]
	for i in 0 .. 5 {
		lo, h := mul128(a.l[i], k)
		r[i] = lo
		hi[i] = h
	}
	mut c := u64(0)
	mut out := Fe{}
	for i in 0 .. 5 {
		v := r[i] + c
		out.l[i] = v & fe_mask51
		c = (v >> 51) | (hi[i] << 13)
	}
	out.l[0] += c * 19
	out.l[1] += out.l[0] >> 51
	out.l[0] &= fe_mask51
	return out
}

fn fe_cswap(swap u64, mut a Fe, mut b Fe) {
	mask := -swap
	for i in 0 .. 5 {
		t := mask & (a.l[i] ^ b.l[i])
		a.l[i] ^= t
		b.l[i] ^= t
	}
}

// fe_invert = a^(p-2) via the ref10 addition chain.
fn fe_invert(z Fe) Fe {
	z2 := fe_sq(z)
	mut t := fe_sq(z2)
	t = fe_sq(t)
	z9 := fe_mul(t, z)
	z11 := fe_mul(z9, z2)
	z2_5_0 := fe_mul(fe_sq(z11), z9)
	mut z2_10_0 := fe_sq(z2_5_0)
	for _ in 0 .. 4 {
		z2_10_0 = fe_sq(z2_10_0)
	}
	z2_10_0 = fe_mul(z2_10_0, z2_5_0)
	mut z2_20_0 := fe_sq(z2_10_0)
	for _ in 0 .. 9 {
		z2_20_0 = fe_sq(z2_20_0)
	}
	z2_20_0 = fe_mul(z2_20_0, z2_10_0)
	mut z2_40_0 := fe_sq(z2_20_0)
	for _ in 0 .. 19 {
		z2_40_0 = fe_sq(z2_40_0)
	}
	z2_40_0 = fe_mul(z2_40_0, z2_20_0)
	mut z2_50_0 := fe_sq(z2_40_0)
	for _ in 0 .. 9 {
		z2_50_0 = fe_sq(z2_50_0)
	}
	z2_50_0 = fe_mul(z2_50_0, z2_10_0)
	mut z2_100_0 := fe_sq(z2_50_0)
	for _ in 0 .. 49 {
		z2_100_0 = fe_sq(z2_100_0)
	}
	z2_100_0 = fe_mul(z2_100_0, z2_50_0)
	mut z2_200_0 := fe_sq(z2_100_0)
	for _ in 0 .. 99 {
		z2_200_0 = fe_sq(z2_200_0)
	}
	z2_200_0 = fe_mul(z2_200_0, z2_100_0)
	mut z2_250_0 := fe_sq(z2_200_0)
	for _ in 0 .. 49 {
		z2_250_0 = fe_sq(z2_250_0)
	}
	z2_250_0 = fe_mul(z2_250_0, z2_50_0)
	mut r := fe_sq(z2_250_0)
	for _ in 0 .. 4 {
		r = fe_sq(r)
	}
	return fe_mul(r, z11)
}

pub fn x25519_scalar_mult(scalar []u8, u_coord []u8) []u8 {
	mut clamped := scalar.clone()
	x25519_clamp(mut clamped)
	x1 := fe_from_bytes(u_coord)
	mut x2 := fe_one()
	mut z2 := fe_zero()
	mut x3 := x1
	mut z3 := fe_one()
	mut swap := u64(0)
	for t := 254; t >= 0; t-- {
		kt := u64((clamped[t >> 3] >> (u8(t) & 7)) & 1)
		swap ^= kt
		fe_cswap(swap, mut x2, mut x3)
		fe_cswap(swap, mut z2, mut z3)
		swap = kt
		a := fe_add(x2, z2)
		aa := fe_sq(a)
		b := fe_sub(x2, z2)
		bb := fe_sq(b)
		e := fe_sub(aa, bb)
		c := fe_add(x3, z3)
		d := fe_sub(x3, z3)
		da := fe_mul(d, a)
		cb := fe_mul(c, b)
		x3 = fe_sq(fe_add(da, cb))
		z3 = fe_mul(x1, fe_sq(fe_sub(da, cb)))
		x2 = fe_mul(aa, bb)
		z2 = fe_mul(e, fe_add(aa, fe_mul_small(e, 121665)))
	}
	fe_cswap(swap, mut x2, mut x3)
	fe_cswap(swap, mut z2, mut z3)
	return fe_to_bytes(fe_mul(x2, fe_invert(z2)))
}

pub fn x25519_scalar_base_mult(scalar []u8) []u8 {
	mut base := []u8{len: 32}
	base[0] = 9
	return x25519_scalar_mult(scalar, base)
}

// ════════════════════════════════════════════════════════════════════
// §3.8 rsa-verify / ecdsa-verify  +  §3.10 JWT / JWKS
//
// Verify-only public-key primitives (RSASSA-PKCS1-v1_5 RFC 8017 §8.2,
// ECDSA over NIST P-256 FIPS 186 / SEC1) backing the JWT RS*/ES256
// families, plus the offline JWT verification state machine and JWKS
// parsing. The big-integer arithmetic is `math.big`; no new C deps.
//
// All verification is FAIL-CLOSED: rsa-verify / ecdsa-verify follow the
// §3.6 true-or-raise contract; jwt-verify answers the composite four-
// channel question and returns a present `[claims …]` value or an `[err]`
// (never `false`, never unverified claims).
// ════════════════════════════════════════════════════════════════════

// ── §5 error codes (JWT/JWKS sub-block, CXER3709..3719) ──────────────
const crypto_err_jwt_malformed = 'cx-err:CXER3709' // E_JWT_MALFORMED
const crypto_err_jwt_sig       = 'cx-err:CXER3710' // E_JWT_SIGNATURE_INVALID
const crypto_err_jwt_expired   = 'cx-err:CXER3711' // E_JWT_EXPIRED
const crypto_err_jwt_nbf       = 'cx-err:CXER3712' // E_JWT_NOT_YET_VALID
const crypto_err_jwt_alg       = 'cx-err:CXER3713' // E_JWT_ALG_UNSUPPORTED
const crypto_err_jwt_key_nf    = 'cx-err:CXER3714' // E_JWT_KEY_NOT_FOUND
const crypto_err_jwt_claim     = 'cx-err:CXER3715' // E_JWT_CLAIM_MISMATCH
const crypto_err_jwks_fetch    = 'cx-err:CXER3716' // E_JWKS_FETCH_FAILED
const crypto_err_jwks_invalid  = 'cx-err:CXER3717' // E_JWKS_INVALID
const crypto_err_jwt_arg       = 'cx-err:CXER3718' // E_JWT_ARG_INVALID
const crypto_err_jwt_key_alg   = 'cx-err:CXER3719' // E_JWT_KEY_ALG_MISMATCH

const crypto_jwt_supported_algs = ['RS256', 'RS384', 'RS512', 'PS256', 'PS384', 'PS512', 'ES256',
	'ES384', 'ES512', 'EdDSA']

// ── base64url (RFC 4648 §5), strict, padding-tolerant ────────────────

fn crypto_b64url_val(c u8) ?u8 {
	if c >= `A` && c <= `Z` {
		return u8(c - `A`)
	}
	if c >= `a` && c <= `z` {
		return u8(c - `a` + 26)
	}
	if c >= `0` && c <= `9` {
		return u8(c - `0` + 52)
	}
	// STRICT base64url (RFC 4648 §5): the 62/63 glyphs are `-`/`_` ONLY. The
	// standard-alphabet `+`/`/` are REJECTED — JWT/JWK material (RFC 7515/7517)
	// is base64url by mandate, and silently accepting `+`/`/` let a non-
	// conformant token/key through the "strict" path (audit MINOR). Any other
	// byte → none.
	if c == `-` {
		return u8(62)
	}
	if c == `_` {
		return u8(63)
	}
	return none
}

// crypto_b64url_decode decodes a STRICT base64url string (url-safe alphabet
// only, RFC 4648 §5), tolerating present or absent `=` padding. A standard-
// alphabet `+`/`/` or any other character → none.
pub fn crypto_b64url_decode(s string) ?[]u8 {
	mut out := []u8{}
	mut acc := u32(0)
	mut nbits := 0
	for c in s.bytes() {
		if c == `=` {
			continue
		}
		v := crypto_b64url_val(c) or { return none }
		acc = (acc << 6) | u32(v)
		nbits += 6
		if nbits >= 8 {
			nbits -= 8
			out << u8((acc >> u32(nbits)) & 0xFF)
		}
	}
	return out
}

// ── hex helpers (curve / DigestInfo constants) ───────────────────────

fn crypto_hex_nib(c u8) ?u8 {
	if c >= `0` && c <= `9` {
		return u8(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return u8(c - `a` + 10)
	}
	if c >= `A` && c <= `F` {
		return u8(c - `A` + 10)
	}
	return none
}

fn crypto_hex_bytes(s string) []u8 {
	mut out := []u8{cap: s.len / 2}
	for i := 0; i + 1 < s.len; i += 2 {
		hi := crypto_hex_nib(s[i]) or { return out }
		lo := crypto_hex_nib(s[i + 1]) or { return out }
		out << u8(hi * 16 + lo)
	}
	return out
}

// ── RSASSA — PKCS#1 v1.5 and PSS (RFC 8017 §8.1/§8.2) ────────────────
//
// One primitive, two padding schemes (RULED: J-1 —
// ledger/rulings_2026_08_28_jose_completeness_1093.md, #1093): `RS*` is
// PKCS#1 v1.5, `PS*` is PSS. The PSS parameters are the JOSE profile and
// are not caller-tunable (RFC 7518 §3.5): MGF1 over the same hash, salt
// length = hash length, trailer 0xBC.

// crypto_digest_info returns the ASN.1 DER DigestInfo prefix and the
// matching digest function for a PKCS#1 v1.5 hash. Unsupported → none.
fn crypto_digest_info(hash string) ?([]u8, fn ([]u8) []u8) {
	match hash {
		'sha256' {
			return crypto_hex_bytes('3031300d060960864801650304020105000420'), sha256.sum256
		}
		'sha384' {
			return crypto_hex_bytes('3041300d060960864801650304020205000430'), sha512.sum384
		}
		'sha512' {
			return crypto_hex_bytes('3051300d060960864801650304020305000440'), sha512.sum512
		}
		else {
			return none
		}
	}
}

// crypto_i2osp renders a big.Integer as a fixed-length big-endian octet
// string (RFC 8017 I2OSP), left-padding with zero bytes.
fn crypto_i2osp(n big.Integer, length int) []u8 {
	b, _ := n.bytes()
	if b.len >= length {
		return b[b.len - length..].clone()
	}
	mut out := []u8{len: length - b.len}
	out << b
	return out
}

// crypto_i2osp_exact is I2OSP that REFUSES rather than truncating when the
// integer does not fit — the difference between rejecting a malformed
// signature representative and silently verifying a mangled one.
fn crypto_i2osp_exact(n big.Integer, length int) ?[]u8 {
	b, _ := n.bytes()
	if b.len > length {
		return none
	}
	return crypto_i2osp(n, length)
}

// crypto_mgf1 is the RFC 8017 §B.2.1 mask generation function.
fn crypto_mgf1(seed []u8, length int, hash string) ?[]u8 {
	_, digest := crypto_digest_info(hash)?
	mut out := []u8{cap: length + 64}
	mut counter := u32(0)
	for out.len < length {
		mut t := seed.clone()
		t << u8((counter >> 24) & 0xff)
		t << u8((counter >> 16) & 0xff)
		t << u8((counter >> 8) & 0xff)
		t << u8(counter & 0xff)
		out << digest(t)
		counter++
	}
	return out[..length].clone()
}

// crypto_pss_encode is EMSA-PSS-ENCODE (RFC 8017 §9.1.1) with the salt
// supplied by the caller — this module derives it rather than drawing it
// fresh, so signing stays pure (§3.8).
fn crypto_pss_encode(mhash []u8, salt []u8, em_bits int, hash string) ?[]u8 {
	hlen := mhash.len
	slen := salt.len
	em_len := (em_bits + 7) / 8
	if em_len < hlen + slen + 2 {
		return none
	}
	_, digest := crypto_digest_info(hash)?
	mut m_prime := []u8{len: 8}
	m_prime << mhash
	m_prime << salt
	h := digest(m_prime)
	mut db := []u8{len: em_len - slen - hlen - 2}
	db << u8(0x01)
	db << salt
	mask := crypto_mgf1(h, db.len, hash)?
	mut masked := []u8{cap: db.len}
	for i in 0 .. db.len {
		masked << (db[i] ^ mask[i])
	}
	clear_bits := 8 * em_len - em_bits
	if clear_bits > 0 {
		masked[0] &= u8(0xff) >> u8(clear_bits)
	}
	mut em := masked.clone()
	em << h
	em << u8(0xbc)
	return em
}

// crypto_pss_verify is EMSA-PSS-VERIFY (RFC 8017 §9.1.2). Returns false on
// every inconsistency — the caller turns that into CXER3705.
fn crypto_pss_verify(em []u8, em_bits int, mhash []u8, slen int, hash string) bool {
	hlen := mhash.len
	em_len := (em_bits + 7) / 8
	if em.len != em_len || em_len < hlen + slen + 2 {
		return false
	}
	if em[em_len - 1] != 0xbc {
		return false
	}
	db_len := em_len - hlen - 1
	masked := em[..db_len]
	h := em[db_len..db_len + hlen]
	clear_bits := 8 * em_len - em_bits
	if clear_bits > 0 && (masked[0] >> u8(8 - clear_bits)) != 0 {
		return false
	}
	mask := crypto_mgf1(h, db_len, hash) or { return false }
	mut db := []u8{cap: db_len}
	for i in 0 .. db_len {
		db << (masked[i] ^ mask[i])
	}
	if clear_bits > 0 {
		db[0] &= u8(0xff) >> u8(clear_bits)
	}
	ps_len := db_len - slen - 1
	for i in 0 .. ps_len {
		if db[i] != 0 {
			return false
		}
	}
	if db[ps_len] != 0x01 {
		return false
	}
	salt := db[ps_len + 1..]
	_, digest := crypto_digest_info(hash) or { return false }
	mut m_prime := []u8{len: 8}
	m_prime << mhash
	m_prime << salt
	return crypto_ct_equal(digest(m_prime), h)
}

// crypto_rsa_verify implements RSASSA verification for both schemes.
// `n`/`e` are the big-endian modulus / public exponent; returns the §3.6
// true node or CXER3705 / CXER3700.
fn crypto_rsa_verify(n []u8, e []u8, msg []u8, sig []u8, hash string, scheme string) cx.Node {
	prefix, digest := crypto_digest_info(hash) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported RSA hash "${hash}"')
	}
	return crypto_rsa_verify_with(n, e, msg, sig, hash, scheme, prefix, digest)
}

// crypto_rsa_verify_sha1_opt_in is RSA PKCS#1 v1.5 over SHA-1, and it is the
// ONLY way to reach a SHA-1 signature in this tree. It exists for
// `cx-stdlib/saml`'s per-deployment `opts.allow-sha1` (saml.md §6, RULED:
// 1410-a): an ADFS tenant that still emits `xmldsig#rsa-sha1` cannot connect
// otherwise, and the remedy is on the IdP's side.
//
// The enforcement is STRUCTURAL, exactly the way §6.1's OAEP note describes:
// `crypto_digest_info` deliberately still has NO `sha1` row, so no ordinary
// signature path — JOSE `alg` dispatch, `rsa-verify`, saml's default arm —
// can reach SHA-1 by naming a hash. A caller has to name this function, and
// this function has exactly one caller, which logs every use. PSS is not
// offered here: XML-DSig's SHA-1 identifier is PKCS#1 v1.5 and nothing else.
fn crypto_rsa_verify_sha1_opt_in(n []u8, e []u8, msg []u8, sig []u8) cx.Node {
	return crypto_rsa_verify_with(n, e, msg, sig, 'sha1', 'pkcs1-v1_5', crypto_sha1_digest_info_prefix(),
		crypto_sha1_sum)
}

// crypto_sha1_digest_info_prefix — the ASN.1 DER DigestInfo prefix for SHA-1
// (RFC 8017 §9.2 notes). Deliberately NOT a crypto_digest_info row.
fn crypto_sha1_digest_info_prefix() []u8 {
	return crypto_hex_bytes('3021300906052b0e03021a05000414')
}

fn crypto_sha1_sum(data []u8) []u8 {
	return sha1.sum(data)
}

fn crypto_rsa_verify_with(n []u8, e []u8, msg []u8, sig []u8, hash string, scheme string, prefix []u8, digest fn ([]u8) []u8) cx.Node {
	if scheme !in ['pkcs1-v1_5', 'pss'] {
		return mk_err(crypto_err_key,
			'E_CRYPTO_KEY_INVALID: unsupported RSA scheme "${scheme}" (expected "pkcs1-v1_5" or "pss")')
	}
	if n.len == 0 || e.len == 0 {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: empty RSA modulus/exponent')
	}
	ni := big.integer_from_bytes(n)
	ei := big.integer_from_bytes(e)
	mod_bits := ni.bit_len()
	k := (mod_bits + 7) / 8
	if sig.len != k {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: signature length ${sig.len} != modulus length ${k}')
	}
	si := big.integer_from_bytes(sig)
	if si.abs_cmp(ni) >= 0 {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: signature representative out of range')
	}
	mi := si.big_mod_pow(ei, ni) or {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: RSA exponentiation failed')
	}
	h := digest(msg)
	if scheme == 'pss' {
		em_bits := mod_bits - 1
		em_len := (em_bits + 7) / 8
		em := crypto_i2osp_exact(mi, em_len) or {
			return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: encoded message longer than the modulus allows')
		}
		if crypto_pss_verify(em, em_bits, h, h.len, hash) {
			return crypto_bool_node(true)
		}
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: RSA-PSS verification failed')
	}
	em := crypto_i2osp(mi, k)
	ps_len := k - 3 - prefix.len - h.len
	if ps_len < 8 {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: RSA modulus too small for ${hash}')
	}
	mut expected := []u8{cap: k}
	expected << 0x00
	expected << 0x01
	for _ in 0 .. ps_len {
		expected << 0xFF
	}
	expected << 0x00
	expected << prefix
	expected << h
	if crypto_ct_equal(em, expected) {
		return crypto_bool_node(true)
	}
	return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: RSA PKCS#1 v1.5 verification failed')
}

// ── RSA private-key operations (RULED: J-3) ──────────────────────────
//
// This module signs with key material it is HANDED — it does not
// generate, import, store, or rotate keys. `p`/`q`/`dp`/`dq`/`qi` are
// optional: present, signing takes the CRT path; absent, it computes
// m^d mod n directly. Both produce the identical signature.

struct RsaPrivate {
	n  big.Integer
	e  big.Integer
	d  big.Integer
	p  big.Integer
	q  big.Integer
	dp big.Integer
	dq big.Integer
	qi big.Integer
	crt bool
}

// crypto_rsasp1 is the RFC 8017 §5.2.1 signature primitive.
fn crypto_rsasp1(key RsaPrivate, m big.Integer) !big.Integer {
	if m.abs_cmp(key.n) >= 0 {
		return error('message representative out of range')
	}
	if !key.crt {
		return m.big_mod_pow(key.d, key.n) or { return error('RSA exponentiation failed') }
	}
	m1 := m.big_mod_pow(key.dp, key.p) or { return error('RSA exponentiation failed') }
	m2 := m.big_mod_pow(key.dq, key.q) or { return error('RSA exponentiation failed') }
	h := (key.qi * (m1 - m2)).mod_euclid(key.p)
	return m2 + key.q * h
}

// crypto_rsa_sign produces a signature under either scheme. The PSS salt
// is DERIVED from (d, message digest) by HMAC rather than drawn fresh, so
// the verb is pure: PSS is secure with any salt — RFC 8017 explicitly
// permits a zero-length one — so determinism costs nothing here, unlike
// ECDSA's nonce, where reuse is catastrophic.
fn crypto_rsa_sign(key RsaPrivate, msg []u8, hash string, scheme string) ![]u8 {
	prefix, digest := crypto_digest_info(hash) or { return error('unsupported RSA hash "${hash}"') }
	if scheme !in ['pkcs1-v1_5', 'pss'] {
		return error('unsupported RSA scheme "${scheme}"')
	}
	mod_bits := key.n.bit_len()
	k := (mod_bits + 7) / 8
	h := digest(msg)
	mut em := []u8{}
	if scheme == 'pss' {
		em_bits := mod_bits - 1
		d_oct := crypto_i2osp(key.d, k)
		mut seed := 'cx-pss-salt-v1'.bytes()
		seed << h
		salt := crypto_hmac(hash, d_oct, seed) or { return error('salt derivation failed') }
		em = crypto_pss_encode(h, salt[..h.len], em_bits, hash) or {
			return error('RSA modulus too small for PSS with ${hash}')
		}
	} else {
		ps_len := k - 3 - prefix.len - h.len
		if ps_len < 8 {
			return error('RSA modulus too small for ${hash}')
		}
		em << u8(0x00)
		em << u8(0x01)
		for _ in 0 .. ps_len {
			em << u8(0xFF)
		}
		em << u8(0x00)
		em << prefix
		em << h
	}
	s := crypto_rsasp1(key, big.integer_from_bytes(em))!
	return crypto_i2osp_exact(s, k) or { return error('signature representative out of range') }
}

// ── ECDSA over the NIST prime curves (FIPS 186 / SEC1) ───────────────

struct EcPoint {
	x   big.Integer
	y   big.Integer
	inf bool
}

// EcCurve carries the short-Weierstrass domain parameters. `size` is the
// JOSE fixed-width coordinate length in bytes (RFC 7518 §3.4) — note that
// P-521 is 66, not 64: a 521-bit coordinate needs 66 octets.
struct EcCurve {
	name string
	p    big.Integer
	n    big.Integer
	a    big.Integer
	b    big.Integer
	g    EcPoint
	size int
	bits int
}

fn crypto_hexi(s string) big.Integer {
	return big.integer_from_bytes(crypto_hex_bytes(s))
}

// ec_curve returns the domain parameters for a JOSE curve name. The
// constants are the published NIST/SECG values; `a` is p-3 on all three,
// and test_ec_curve_constants_are_self_consistent proves the transcription
// by checking that G is on the curve and that n·G is the identity.
fn ec_curve(name string) ?EcCurve {
	match name {
		'P-256' {
			p := crypto_hexi('ffffffff00000001000000000000000000000000ffffffffffffffffffffffff')
			return EcCurve{
				name: 'P-256'
				p:    p
				n:    crypto_hexi('ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551')
				a:    (p - big.integer_from_int(3)).mod_euclid(p)
				b:    crypto_hexi('5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b')
				g:    EcPoint{
					x: crypto_hexi('6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296')
					y: crypto_hexi('4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5')
				}
				size: 32
				bits: 256
			}
		}
		'P-384' {
			p := crypto_hexi('fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff')
			return EcCurve{
				name: 'P-384'
				p:    p
				n:    crypto_hexi('ffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52973')
				a:    (p - big.integer_from_int(3)).mod_euclid(p)
				b:    crypto_hexi('b3312fa7e23ee7e4988e056be3f82d19181d9c6efe8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef')
				g:    EcPoint{
					x: crypto_hexi('aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab7')
					y: crypto_hexi('3617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5f')
				}
				size: 48
				bits: 384
			}
		}
		'P-521' {
			p := crypto_hexi('01ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff')
			return EcCurve{
				name: 'P-521'
				p:    p
				n:    crypto_hexi('01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386409')
				a:    (p - big.integer_from_int(3)).mod_euclid(p)
				b:    crypto_hexi('51953eb9618e1c9a1f929a21a0b68540eea2da725b99b315f3b8b489918ef109e156193951ec7e937b1652c0bd3bb1bf073573df883d2c34f1ef451fd46b503f00')
				g:    EcPoint{
					x: crypto_hexi('00c6858e06b70404e9cd9e3ecb662395b4429c648139053fb521f828af606b4d3dbaa14b5e77efe75928fe1dc127a2ffa8de3348b3c1856a429bf97e7e31c2e5bd66')
					y: crypto_hexi('011839296a789a3bc0045c8a5fb42c7d1bd998f54449579b446817afbd17273e662c97ee72995ef42640c550b9013fad0761353c7086a272c24088be94769fd16650')
				}
				size: 66
				bits: 521
			}
		}
		else {
			return none
		}
	}
}

fn ec_double(pt EcPoint, p big.Integer, a big.Integer) EcPoint {
	zero := big.integer_from_int(0)
	if pt.inf || pt.y == zero {
		return EcPoint{
			inf: true
		}
	}
	two := big.integer_from_int(2)
	three := big.integer_from_int(3)
	num := (three * pt.x * pt.x + a).mod_euclid(p)
	den := (two * pt.y).mod_euclid(p)
	deninv := den.mod_inverse(p) or {
		return EcPoint{
			inf: true
		}
	}
	lam := (num * deninv).mod_euclid(p)
	xr := (lam * lam - two * pt.x).mod_euclid(p)
	yr := (lam * (pt.x - xr) - pt.y).mod_euclid(p)
	return EcPoint{
		x: xr
		y: yr
	}
}

fn ec_add(p1 EcPoint, p2 EcPoint, p big.Integer, a big.Integer) EcPoint {
	if p1.inf {
		return p2
	}
	if p2.inf {
		return p1
	}
	zero := big.integer_from_int(0)
	if p1.x == p2.x {
		if (p1.y + p2.y).mod_euclid(p) == zero {
			return EcPoint{
				inf: true
			}
		}
		return ec_double(p1, p, a)
	}
	num := (p2.y - p1.y).mod_euclid(p)
	den := (p2.x - p1.x).mod_euclid(p)
	deninv := den.mod_inverse(p) or {
		return EcPoint{
			inf: true
		}
	}
	lam := (num * deninv).mod_euclid(p)
	xr := (lam * lam - p1.x - p2.x).mod_euclid(p)
	yr := (lam * (p1.x - xr) - p1.y).mod_euclid(p)
	return EcPoint{
		x: xr
		y: yr
	}
}

// ec_mul is plain double-and-add. It is used ONLY with PUBLIC scalars
// (the u1/u2 of verification), where an operation count that tracks the
// scalar's bits leaks nothing.
fn ec_mul(k big.Integer, pt EcPoint, p big.Integer, a big.Integer) EcPoint {
	mut result := EcPoint{
		inf: true
	}
	mut addend := pt
	nbits := k.bit_len()
	for i := 0; i < nbits; i++ {
		if k.get_bit(u32(i)) {
			result = ec_add(result, addend, p, a)
		}
		addend = ec_double(addend, p, a)
	}
	return result
}

// ec_mul_ladder is the Montgomery ladder, used with the PRIVATE scalar in
// ecdsa-sign. It runs one add and one double per bit over the curve's
// FIXED bit length, so neither the operation count nor the loop trip count
// depends on the scalar. The big-integer arithmetic underneath is not
// itself constant-time, so this removes the dominant leak rather than
// giving a constant-time guarantee — a deployment that must resist local
// timing or power analysis should sign in an HSM.
fn ec_mul_ladder(k big.Integer, pt EcPoint, c EcCurve) EcPoint {
	mut r0 := EcPoint{
		inf: true
	}
	mut r1 := pt
	for i := c.bits - 1; i >= 0; i-- {
		if k.get_bit(u32(i)) {
			r0 = ec_add(r0, r1, c.p, c.a)
			r1 = ec_double(r1, c.p, c.a)
		} else {
			r1 = ec_add(r0, r1, c.p, c.a)
			r0 = ec_double(r0, c.p, c.a)
		}
	}
	return r0
}

// ec_on_curve reports whether an affine point satisfies y² = x³ + ax + b.
fn ec_on_curve(pt EcPoint, c EcCurve) bool {
	if pt.inf {
		return false
	}
	lhs := (pt.y * pt.y).mod_euclid(c.p)
	rhs := (pt.x * pt.x * pt.x + c.a * pt.x + c.b).mod_euclid(c.p)
	return lhs == rhs
}

// crypto_bits2int reduces a hash to an integer per FIPS 186 / SEC1 — the
// leftmost `bit_len(n)` bits of the digest.
fn crypto_bits2int(h []u8, n big.Integer) big.Integer {
	mut e := big.integer_from_bytes(h)
	excess := h.len * 8 - n.bit_len()
	if excess > 0 {
		e = e.right_shift(u32(excess))
	}
	return e
}

// crypto_ecdsa_verify verifies an ECDSA signature in JOSE fixed-width raw
// r‖s form (RFC 7518 §3.4). `xb`/`yb` are the big-endian affine public-key
// coordinates. Returns the §3.6 true node or CXER3705 / CXER3700.
fn crypto_ecdsa_verify(xb []u8, yb []u8, msg []u8, sig []u8, curve string, hash string) cx.Node {
	c := ec_curve(curve) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported curve "${curve}" (expected P-256, P-384 or P-521)')
	}
	_, digest := crypto_digest_info(hash) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported ECDSA hash "${hash}"')
	}
	if sig.len != 2 * c.size {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: ECDSA ${c.name} signature must be ${2 * c.size}-byte raw r‖s (got ${sig.len}; DER not accepted)')
	}
	zero := big.integer_from_int(0)
	r := big.integer_from_bytes(sig[..c.size])
	s := big.integer_from_bytes(sig[c.size..])
	if r == zero || s == zero || r.abs_cmp(c.n) >= 0 || s.abs_cmp(c.n) >= 0 {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: r/s out of range')
	}
	q := EcPoint{
		x: big.integer_from_bytes(xb)
		y: big.integer_from_bytes(yb)
	}
	if !ec_on_curve(q, c) {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: public key point not on curve')
	}
	h := digest(msg)
	// cx-home/cx-core-code#156: mbedtls' verify where it is linked; the same
	// checks above have run, so only the verdict differs in cost
	if ok := crypto_ec_fast_verify(c.name, c.size, xb, yb, h, sig) {
		if ok {
			return crypto_bool_node(true)
		}
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: ECDSA verification failed')
	}
	e := crypto_bits2int(h, c.n)
	sinv := s.mod_inverse(c.n) or {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: s not invertible')
	}
	u1 := (e * sinv).mod_euclid(c.n)
	u2 := (r * sinv).mod_euclid(c.n)
	pt := ec_add(ec_mul(u1, c.g, c.p, c.a), ec_mul(u2, q, c.p, c.a), c.p, c.a)
	if pt.inf {
		return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: point at infinity')
	}
	if pt.x.mod_euclid(c.n) == r {
		return crypto_bool_node(true)
	}
	return mk_err(crypto_err_sig, 'E_CRYPTO_SIGNATURE_INVALID: ECDSA verification failed')
}

// ── RFC 6979 deterministic nonces (RULED: J-3) ───────────────────────
//
// ECDSA's per-signature `k` is derived from (private key, message) by
// HMAC-DRBG instead of drawn from the RNG. That keeps `ecdsa-sign` pure
// AND removes the failure mode where one bad RNG call discloses the
// private key outright — the same reasoning §3.7 uses to generate AEAD
// nonces internally rather than accepting them from a caller.

struct Rfc6979 {
	hash string
	rlen int
	n    big.Integer
mut:
	k []u8
	v []u8
}

fn rfc6979_new(c EcCurve, d big.Integer, h1 []u8, hash string) !Rfc6979 {
	hlen := h1.len
	rlen := (c.bits + 7) / 8
	x_oct := crypto_i2osp(d, rlen)
	h1_oct := crypto_i2osp(crypto_bits2int(h1, c.n).mod_euclid(c.n), rlen)
	mut v := []u8{len: hlen, init: u8(0x01)}
	mut k := []u8{len: hlen, init: u8(0x00)}
	mut buf := v.clone()
	buf << u8(0x00)
	buf << x_oct
	buf << h1_oct
	k = crypto_hmac(hash, k, buf) or { return error('RFC 6979 HMAC failed') }
	v = crypto_hmac(hash, k, v) or { return error('RFC 6979 HMAC failed') }
	buf = v.clone()
	buf << u8(0x01)
	buf << x_oct
	buf << h1_oct
	k = crypto_hmac(hash, k, buf) or { return error('RFC 6979 HMAC failed') }
	v = crypto_hmac(hash, k, v) or { return error('RFC 6979 HMAC failed') }
	return Rfc6979{
		hash: hash
		rlen: rlen
		n:    c.n
		k:    k
		v:    v
	}
}

// next yields candidate nonces in RFC 6979 §3.2 step-h order. The K/V
// update happens after T is generated, so the FIRST value this returns is
// exactly the RFC's k, and a later call is exactly its rejection path.
fn (mut g Rfc6979) next() !big.Integer {
	one := big.integer_from_int(1)
	for _ in 0 .. 1024 {
		mut t := []u8{}
		for t.len < g.rlen {
			g.v = crypto_hmac(g.hash, g.k, g.v) or { return error('RFC 6979 HMAC failed') }
			t << g.v
		}
		cand := crypto_bits2int(t[..g.rlen], g.n)
		mut b := g.v.clone()
		b << u8(0x00)
		g.k = crypto_hmac(g.hash, g.k, b) or { return error('RFC 6979 HMAC failed') }
		g.v = crypto_hmac(g.hash, g.k, g.v) or { return error('RFC 6979 HMAC failed') }
		if cand.abs_cmp(one) >= 0 && cand.abs_cmp(g.n) < 0 {
			return cand
		}
	}
	return error('RFC 6979 produced no in-range nonce')
}

// crypto_ecdsa_sign produces a JOSE fixed-width raw r‖s signature.
fn crypto_ecdsa_sign(c EcCurve, d big.Integer, msg []u8, hash string) ![]u8 {
	_, digest := crypto_digest_info(hash) or { return error('unsupported ECDSA hash "${hash}"') }
	one := big.integer_from_int(1)
	zero := big.integer_from_int(0)
	if d.abs_cmp(one) < 0 || d.abs_cmp(c.n) >= 0 {
		return error('private scalar out of range for ${c.name}')
	}
	h1 := digest(msg)
	e := crypto_bits2int(h1, c.n)
	mut gen := rfc6979_new(c, d, h1, hash)!
	for _ in 0 .. 64 {
		k := gen.next()!
		pt := ec_mul_ladder(k, c.g, c)
		if pt.inf {
			continue
		}
		r := pt.x.mod_euclid(c.n)
		if r == zero {
			continue
		}
		kinv := k.mod_inverse(c.n) or { continue }
		s := (kinv * (e + r * d)).mod_euclid(c.n)
		if s == zero {
			continue
		}
		mut out := crypto_i2osp(r, c.size)
		out << crypto_i2osp(s, c.size)
		return out
	}
	return error('ECDSA signing found no usable nonce')
}

// crypto_ecdh_node — ECDH on a NIST curve (crypto.md §3.8; cx-core-code#125):
// `[ec-private-key crv= [d …]]` and the peer's `[ec-public-key crv= [x …] [y …]]`
// on the same curve. The peer point is validated before any arithmetic —
// coordinates below p, on the curve (an invalid-curve point would leak the
// private scalar), not the identity — and a refusal names the point
// (CXER3700). The answer is the shared point's x-coordinate, the curve's
// size in bytes big-endian (SEC 1 §3.3.1; RFC 8291's ecdh_secret). A
// [?secret] private key answers a secret, as x25519-shared-secret does.
fn crypto_ecdh_node(args []cx.Node, name string) cx.Node {
	if args.len < 2 {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdh-shared-secret expects (\$private-key \$peer-public-key)')
	}
	key := crypto_key_element_arg(args[0])
	if !key.is_element() {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdh-shared-secret private key must be an [ec-private-key …] element')
	}
	crv, d := crypto_ec_private_from(key.element()) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ec-private-key missing d')
	}
	if !args[1].is_element() {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdh-shared-secret peer key must be an [ec-public-key …] element')
	}
	pcrv, xb, yb := crypto_ec_key_from(args[1].element()) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ec-public-key missing x/y')
	}
	if pcrv != crv {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdh-shared-secret keys are on different curves (${crv}, ${pcrv})')
	}
	c := ec_curve(crv) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported curve "${crv}" (expected P-256, P-384 or P-521)')
	}
	one := big.integer_from_int(1)
	if d.abs_cmp(one) < 0 || d.abs_cmp(c.n) >= 0 {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: private scalar out of range for ${crv}')
	}
	x := big.integer_from_bytes(xb)
	y := big.integer_from_bytes(yb)
	if xb.len > c.size || yb.len > c.size || x.abs_cmp(c.p) >= 0 || y.abs_cmp(c.p) >= 0 {
		return mk_err(crypto_err_key, 'E_CRYPTO_POINT_INVALID: the peer point\'s coordinates are not below the ${crv} field prime')
	}
	pt := EcPoint{
		x: x
		y: y
	}
	if !ec_on_curve(pt, c) {
		return mk_err(crypto_err_key, 'E_CRYPTO_POINT_INVALID: the peer point is not on ${crv}')
	}
	sh := ec_mul_ladder(d, pt, c)
	if sh.inf {
		return mk_err(crypto_err_key, 'E_CRYPTO_POINT_INVALID: the shared point is the identity')
	}
	out := crypto_bytes_node(crypto_i2osp(sh.x, c.size))
	if is_secret_wrapper(args[0]) {
		return secret_taint(name, out)
	}
	return out
}

// ── public-key element extraction (§3.8 element shapes) ──────────────

// crypto_rsa_key_from reads [rsa-public-key n=<bytes> e=<bytes>].
fn crypto_rsa_key_from(el cx.Element) ?([]u8, []u8) {
	n := crypto_read_field_bytes(el, 'n')?
	e := crypto_read_field_bytes(el, 'e')?
	return n, e
}

// crypto_ec_key_from reads [ec-public-key crv=".." x=<bytes> y=<bytes>].
fn crypto_ec_key_from(el cx.Element) ?(string, []u8, []u8) {
	crv := crypto_read_field_str(el, 'crv') or { 'P-256' }
	x := crypto_read_field_bytes(el, 'x')?
	y := crypto_read_field_bytes(el, 'y')?
	return crv, x, y
}

// ── §3.8 rsa-verify / ecdsa-verify dispatch helpers ──────────────────

fn crypto_rsa_verify_node(args []cx.Node) cx.Node {
	key := args[0]
	if !key.is_element() {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-verify key must be an [rsa-public-key …] element')
	}
	el := key.element()
	n, e := crypto_rsa_key_from(el) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-public-key missing n/e')
	}
	msg := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-verify msg must be bytes')
	}
	sig := crypto_arg_bytes(args[2]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-verify sig must be bytes')
	}
	hash := crypto_opt_str(args, 3, 'hash', 'sha256')
	scheme := crypto_opt_str(args, 3, 'scheme', 'pkcs1-v1_5')
	return crypto_rsa_verify(n, e, msg, sig, hash, scheme)
}

fn crypto_ecdsa_verify_node(args []cx.Node) cx.Node {
	key := args[0]
	if !key.is_element() {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdsa-verify key must be an [ec-public-key …] element')
	}
	el := key.element()
	crv, x, y := crypto_ec_key_from(el) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ec-public-key missing x/y')
	}
	msg := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdsa-verify msg must be bytes')
	}
	sig := crypto_arg_bytes(args[2]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdsa-verify sig must be bytes')
	}
	opt_crv := crypto_opt_str(args, 3, 'curve', crv)
	hash := crypto_opt_str(args, 3, 'hash', 'sha256')
	return crypto_ecdsa_verify(x, y, msg, sig, opt_crv, hash)
}

// crypto_opt_str reads a string option from a map-node arg at index `idx`.
fn crypto_opt_str(args []cx.Node, idx int, key string, def string) string {
	if idx >= args.len {
		return def
	}
	m := crypto_opts(args[idx])
	n := m[key] or { return def }
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return def
}

// crypto_opts lifts a map node into a V map (mirrors json_opts).
fn crypto_opts(n cx.Node) map[string]cx.Node {
	mut m := map[string]cx.Node{}
	for e in n.map_entries() {
		if !e.is_decl() {
			m[e.key_str()] = e.value
		}
	}
	return m
}

// crypto_opt_str_list reads a list-valued option (sequence / array / single
// scalar) into a []string. Absent → none.
fn crypto_opt_str_list(m map[string]cx.Node, key string) ?[]string {
	n := m[key] or { return none }
	return crypto_node_str_list(n)
}

pub fn crypto_node_str_list(n cx.Node) []string {
	if n.is_array_node() {
		return crypto_node_str_list(arr_marker_view(n)) // cx-examples#249: the compact array value
	}
	mut out := []string{}
	if n.is_sequence_node() {
		n_seq := n.sequence_node()
		for it in n_seq.items {
			if s := crypto_jstr(it) {
				out << s
			}
		}
		return out
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == '__cx_arr__' || n_el.name == '__cx_seq__' || n_el.name == '' {
			for it in n_el.items {
				if s := crypto_jstr(it) {
					out << s
				}
			}
			return out
		}
	}
	if s := crypto_jstr(n) {
		out << s
	}
	return out
}

// ── JSON map readers (over the cx-stdlib/json node model) ────────────

pub fn crypto_jmap_get(m cx.Node, key string) ?cx.Node {
	return m.map_get(key)
}

pub fn crypto_jstr(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return none
}

fn crypto_jint(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			else {}
		}
	}
	return none
}

// ── §3.10 jwks-parse ─────────────────────────────────────────────────

// crypto_jwks_parse parses a JWKS JSON document into [jwks [jwk …] …].
// Validates each [jwk]'s alg against its kty/crv (CXER3717 on mismatch).
pub fn crypto_jwks_parse(json_text string) cx.Node {
	root := json_do_parse(json_text, map[string]cx.Node{})
	if is_err_value(root) {
		return mk_err(crypto_err_jwks_invalid, 'E_JWKS_INVALID: JWKS is not valid JSON')
	}
	keys := crypto_jmap_get(root, 'keys') or {
		return mk_err(crypto_err_jwks_invalid, 'E_JWKS_INVALID: JWKS document missing "keys" array')
	}
	if !keys.is_element() {
		return mk_err(crypto_err_jwks_invalid, 'E_JWKS_INVALID: "keys" is not an array')
	}
	keys_el := keys.element()
	if keys_el.name != '__cx_arr__' {
		return mk_err(crypto_err_jwks_invalid, 'E_JWKS_INVALID: "keys" is not an array')
	}
	mut jwk_items := []cx.Node{}
	for jk in keys_el.items {
		jwk := crypto_jwk_from_json(jk) or {
			return mk_err(crypto_err_jwks_invalid, 'E_JWKS_INVALID: malformed or inconsistent JWK')
		}
		jwk_items << cx.mk_element(jwk)
	}
	return cx.mk_element(cx.Element{
		name:  'jwks'
		items: jwk_items
	})
}

// crypto_jwk_from_json lifts one JSON JWK object into a [jwk …] element,
// validating kty↔alg↔crv consistency. b64url material is preserved as the
// string attributes (n/e/x/y) per the spec [jwks] shape.
fn crypto_jwk_from_json(jk cx.Node) ?cx.Element {
	kty := crypto_jstr(crypto_jmap_get(jk, 'kty') or { return none })?
	mut attrs := []cx.Attribute{}
	if kid := crypto_jmap_get(jk, 'kid') {
		if s := crypto_jstr(kid) {
			attrs << crypto_str_attr('kid', s)
		}
	}
	attrs << crypto_str_attr('kty', kty)
	alg := if a := crypto_jmap_get(jk, 'alg') {
		crypto_jstr(a) or { '' }
	} else {
		''
	}
	if alg != '' {
		attrs << crypto_str_attr('alg', alg)
	}
	match kty {
		'RSA' {
			n := crypto_jstr(crypto_jmap_get(jk, 'n') or { return none })?
			e := crypto_jstr(crypto_jmap_get(jk, 'e') or { return none })?
			if alg != '' && !alg.starts_with('RS') && !alg.starts_with('PS') {
				return none
			}
			attrs << crypto_str_attr('n', n)
			attrs << crypto_str_attr('e', e)
		}
		'EC' {
			crv := crypto_jstr(crypto_jmap_get(jk, 'crv') or { return none })?
			x := crypto_jstr(crypto_jmap_get(jk, 'x') or { return none })?
			y := crypto_jstr(crypto_jmap_get(jk, 'y') or { return none })?
			if alg != '' && !alg.starts_with('ES') {
				return none
			}
			attrs << crypto_str_attr('crv', crv)
			attrs << crypto_str_attr('x', x)
			attrs << crypto_str_attr('y', y)
		}
		'OKP' {
			crv := crypto_jstr(crypto_jmap_get(jk, 'crv') or { return none })?
			x := crypto_jstr(crypto_jmap_get(jk, 'x') or { return none })?
			if crv != 'Ed25519' {
				return none
			}
			if alg != '' && alg != 'EdDSA' {
				return none
			}
			attrs << crypto_str_attr('crv', crv)
			attrs << crypto_str_attr('x', x)
		}
		else {
			return none
		}
	}
	return cx.Element{
		name:  'jwk'
		attrs: attrs
	}
}

// ── §3.10 jwk-by-kid / claim ─────────────────────────────────────────

fn crypto_jwk_by_kid(jwks cx.Node, kid string) cx.Node {
	if jwks.is_element() && jwks.element_head().name == 'jwks' {
		jwks_el := jwks.element()
		for it in jwks_el.items {
			if it.is_element() && it.element_head().name == 'jwk' {
				it_el := it.element()
				if k := it_el.attr_val('kid') {
					if cx.scalar_value_str_public(k) == kid {
						return it
					}
				}
			}
		}
	}
	return cx.mk_element(cx.Element{}) // absence channel
}

pub fn crypto_claim(claims cx.Node, name string) cx.Node {
	if !claims.is_element() || (claims.element()).name != 'claims' {
		return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: claim expects a verified [claims …] value')
	}
	cel := claims.element()
	for it in cel.items {
		if it.is_element() && it.element_head().name == 'payload' && it.element().items.len > 0 {
			it_el := it.element()
			if v := crypto_jmap_get(it_el.items[0], name) {
				return v
			}
		}
	}
	return cx.mk_element(cx.Element{}) // absence channel
}

// ── §3.10 jwt-verify state machine ───────────────────────────────────

// crypto_jwt_key resolves the chosen verification key into typed material.
struct CryptoJwtKey {
	kty string // 'RSA' / 'EC' / 'OKP'
	crv string
	n   []u8
	e   []u8
	x   []u8
	y   []u8
}

// crypto_jwt_select_key picks the verification key from $key for the token
// header. A [jwks] set resolves by kid; a single key element / Ed25519 key
// bytes is used directly. Errors: CXER3714 (no/ambiguous kid), CXER3718
// (unrecognised $key shape).
fn crypto_jwt_select_key(key cx.Node, kid string) cx.Node {
	if key.is_element() {
		key_el := key.element()
		match key_el.name {
			'jwks' {
				mut hits := []cx.Element{}
				mut singleton := cx.Element{}
				mut count := 0
				for it in key_el.items {
					if it.is_element() && it.element_head().name == 'jwk' {
						it_el := it.element()
						count++
						singleton = *it_el
						if k := it_el.attr_val('kid') {
							if cx.scalar_value_str_public(k) == kid {
								hits << *it_el
							}
						}
					}
				}
				if kid != '' {
					// header kid present → it MUST select exactly one [jwk];
					// no match / ambiguous → CXER3714 (no single-key fallback,
					// §3.10 — the kid is authoritative once supplied).
					if hits.len == 1 {
						return cx.mk_element(hits[0])
					}
					if hits.len == 0 {
						return mk_err(crypto_err_jwt_key_nf, 'E_JWT_KEY_NOT_FOUND: no JWK matches kid "${kid}"')
					}
					return mk_err(crypto_err_jwt_key_nf, 'E_JWT_KEY_NOT_FOUND: kid "${kid}" ambiguous (${hits.len} matches)')
				}
				// token carries no kid → only a single-key set is unambiguous.
				if count == 1 {
					return cx.mk_element(singleton)
				}
				return mk_err(crypto_err_jwt_key_nf, 'E_JWT_KEY_NOT_FOUND: token has no kid and JWKS holds ${count} keys')
			}
			'jwk', 'rsa-public-key', 'ec-public-key' {
				return key
			}
			else {
				return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: unrecognised key element [${key_el.name}]')
			}
		}
	}
	// raw bytes scalar → Ed25519 public key
	if _ := crypto_arg_bytes(key) {
		return key
	}
	return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: key is none of [jwk]/[jwks]/[rsa-public-key]/[ec-public-key]/Ed25519 bytes')
}

// crypto_jwt_material extracts typed key material from a resolved key node.
fn crypto_jwt_material(key cx.Node) ?CryptoJwtKey {
	if key.is_element() {
		key_el := key.element()
		match key_el.name {
			'jwk' {
				kty := crypto_read_field_str(*key.element(), 'kty') or { return none }
				match kty {
					'RSA' {
						n := crypto_b64url_decode(crypto_read_field_str(*key.element(), 'n') or { return none })?
						e := crypto_b64url_decode(crypto_read_field_str(*key.element(), 'e') or { return none })?
						return CryptoJwtKey{
							kty: 'RSA'
							n:   n
							e:   e
						}
					}
					'EC' {
						crv := crypto_read_field_str(*key.element(), 'crv') or { 'P-256' }
						x := crypto_b64url_decode(crypto_read_field_str(*key.element(), 'x') or { return none })?
						y := crypto_b64url_decode(crypto_read_field_str(*key.element(), 'y') or { return none })?
						return CryptoJwtKey{
							kty: 'EC'
							crv: crv
							x:   x
							y:   y
						}
					}
					'OKP' {
						crv := crypto_read_field_str(*key.element(), 'crv') or { 'Ed25519' }
						x := crypto_b64url_decode(crypto_read_field_str(*key.element(), 'x') or { return none })?
						return CryptoJwtKey{
							kty: 'OKP'
							crv: crv
							x:   x
						}
					}
					else {
						return none
					}
				}
			}
			'rsa-public-key' {
				n, e := crypto_rsa_key_from(*key.element())?
				return CryptoJwtKey{
					kty: 'RSA'
					n:   n
					e:   e
				}
			}
			'ec-public-key' {
				crv, x, y := crypto_ec_key_from(*key.element())?
				return CryptoJwtKey{
					kty: 'EC'
					crv: crv
					x:   x
					y:   y
				}
			}
			else {
				return none
			}
		}
	}
	xb := crypto_arg_bytes(key)?
	return CryptoJwtKey{
		kty: 'OKP'
		crv: 'Ed25519'
		x:   xb
	}
}

// crypto_jwt_verify is the §3.10 fail-closed verification state machine.
pub fn crypto_jwt_verify(args []cx.Node) cx.Node {
	token := crypto_arg_str(args[0]) or {
		return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: token must be a string')
	}
	key := args[1]
	opts := if args.len > 3 { crypto_opts(args[3]) } else { map[string]cx.Node{} }

	// (1) structural — three b64url segments
	parts := token.split('.')
	if parts.len != 3 {
		return mk_err(crypto_err_jwt_malformed, 'E_JWT_MALFORMED: token is not three dot-separated segments')
	}
	header_bytes := crypto_b64url_decode(parts[0]) or {
		return mk_err(crypto_err_jwt_malformed, 'E_JWT_MALFORMED: header is not base64url')
	}
	payload_bytes := crypto_b64url_decode(parts[1]) or {
		return mk_err(crypto_err_jwt_malformed, 'E_JWT_MALFORMED: payload is not base64url')
	}
	header := json_do_parse(header_bytes.bytestr(), map[string]cx.Node{})
	if is_err_value(header) {
		return mk_err(crypto_err_jwt_malformed, 'E_JWT_MALFORMED: header is not JSON')
	}
	payload := json_do_parse(payload_bytes.bytestr(), map[string]cx.Node{})
	if is_err_value(payload) {
		return mk_err(crypto_err_jwt_malformed, 'E_JWT_MALFORMED: payload is not JSON')
	}
	// required claims present
	require := crypto_opt_str_list(opts, 'require') or { ['exp'] }
	for rc in require {
		crypto_jmap_get(payload, rc) or {
			return mk_err(crypto_err_jwt_malformed, 'E_JWT_MALFORMED: required claim "${rc}" absent')
		}
	}

	// (2) algorithm — header alg in allow-list; never "none"
	alg := if a := crypto_jmap_get(header, 'alg') {
		crypto_jstr(a) or { '' }
	} else {
		''
	}
	if alg == '' || alg == 'none' {
		return mk_err(crypto_err_jwt_alg, 'E_JWT_ALG_UNSUPPORTED: alg "${alg}" rejected')
	}
	if alg !in crypto_jwt_supported_algs {
		return mk_err(crypto_err_jwt_alg, crypto_jwt_alg_refusal(alg))
	}
	allow := crypto_opt_str_list(opts, 'expected-alg') or { crypto_jwt_supported_algs.clone() }
	if alg !in allow {
		return mk_err(crypto_err_jwt_alg, 'E_JWT_ALG_UNSUPPORTED: alg "${alg}" is not in the expected-alg allow-list (${allow.join(", ")})')
	}

	// (3) key resolution — kid selects the JWK; kty must match alg
	kid := if k := crypto_jmap_get(header, 'kid') {
		crypto_jstr(k) or { '' }
	} else {
		''
	}
	resolved := crypto_jwt_select_key(key, kid)
	if is_err_value(resolved) {
		return resolved
	}
	mat := crypto_jwt_material(resolved) or {
		return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: unusable key material')
	}
	if e := crypto_jwt_alg_kty_ok(alg, mat) {
		return e
	}

	// (4) signature over the reconstructed signing input
	signing_input := (parts[0] + '.' + parts[1]).bytes()
	sig := crypto_b64url_decode(parts[2]) or {
		return mk_err(crypto_err_jwt_malformed, 'E_JWT_MALFORMED: signature is not base64url')
	}
	sig_ok := crypto_jwt_check_sig(alg, mat, signing_input, sig)
	if !sig_ok {
		return mk_err(crypto_err_jwt_sig, 'E_JWT_SIGNATURE_INVALID: signature does not verify against the resolved key')
	}

	// (5) temporal — exp / nbf with leeway
	now_secs := crypto_jwt_now_secs(args[2])
	leeway := crypto_jwt_leeway_secs(opts)
	if exp := crypto_jmap_get(payload, 'exp') {
		if exp_secs := crypto_jint(exp) {
			if now_secs > exp_secs + leeway {
				return mk_err(crypto_err_jwt_expired, 'E_JWT_EXPIRED: exp ${exp_secs} < now ${now_secs} (leeway ${leeway}s)')
			}
		}
	}
	if nbf := crypto_jmap_get(payload, 'nbf') {
		if nbf_secs := crypto_jint(nbf) {
			if now_secs < nbf_secs - leeway {
				return mk_err(crypto_err_jwt_nbf, 'E_JWT_NOT_YET_VALID: nbf ${nbf_secs} > now ${now_secs} (leeway ${leeway}s)')
			}
		}
	}

	// (6) issuer / audience
	exp_iss := crypto_opt_str(args, 3, 'expected-iss', '')
	if exp_iss != '' {
		tok_iss := if i := crypto_jmap_get(payload, 'iss') {
			crypto_jstr(i) or { '' }
		} else {
			''
		}
		if tok_iss != exp_iss {
			return mk_err(crypto_err_jwt_claim, 'E_JWT_CLAIM_MISMATCH: iss "${tok_iss}" != expected "${exp_iss}"')
		}
	}
	exp_aud := crypto_opt_str(args, 3, 'expected-aud', '')
	if exp_aud != '' {
		if aud := crypto_jmap_get(payload, 'aud') {
			auds := crypto_node_str_list(aud)
			if exp_aud !in auds {
				return mk_err(crypto_err_jwt_claim, 'E_JWT_CLAIM_MISMATCH: aud does not contain "${exp_aud}"')
			}
		} else {
			return mk_err(crypto_err_jwt_claim, 'E_JWT_CLAIM_MISMATCH: token has no aud claim')
		}
	}

	return crypto_build_claims(payload)
}

// crypto_jwt_alg_family maps a JOSE alg to the key type, curve, hash and
// RSA padding scheme it requires (§3.10). An unsupported alg gives ''.
fn crypto_jwt_alg_family(alg string) (string, string, string, string) {
	match alg {
		'RS256' { return 'RSA', '', 'sha256', 'pkcs1-v1_5' }
		'RS384' { return 'RSA', '', 'sha384', 'pkcs1-v1_5' }
		'RS512' { return 'RSA', '', 'sha512', 'pkcs1-v1_5' }
		'PS256' { return 'RSA', '', 'sha256', 'pss' }
		'PS384' { return 'RSA', '', 'sha384', 'pss' }
		'PS512' { return 'RSA', '', 'sha512', 'pss' }
		'ES256' { return 'EC', 'P-256', 'sha256', '' }
		'ES384' { return 'EC', 'P-384', 'sha384', '' }
		'ES512' { return 'EC', 'P-521', 'sha512', '' }
		'EdDSA' { return 'OKP', 'Ed25519', '', '' }
		else { return '', '', '', '' }
	}
}

// crypto_jwt_alg_kty_ok enforces alg↔kty consistency (CXER3719).
fn crypto_jwt_alg_kty_ok(alg string, mat CryptoJwtKey) ?cx.Node {
	expected, crv, _, _ := crypto_jwt_alg_family(alg)
	if mat.kty != expected {
		return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: alg ${alg} needs ${expected} key, got ${mat.kty}')
	}
	if crv != '' && mat.crv != crv {
		return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: ${alg} needs ${crv}, got ${mat.crv}')
	}
	return none
}

// crypto_jwt_check_sig verifies the signature for the resolved alg/key.
fn crypto_jwt_check_sig(alg string, mat CryptoJwtKey, signing_input []u8, sig []u8) bool {
	kty, crv, hash, scheme := crypto_jwt_alg_family(alg)
	match kty {
		'RSA' {
			return !is_err_value(crypto_rsa_verify(mat.n, mat.e, signing_input, sig, hash,
				scheme))
		}
		'EC' {
			return !is_err_value(crypto_ecdsa_verify(mat.x, mat.y, signing_input, sig, crv,
				hash))
		}
		'OKP' {
			if mat.x.len != 32 || sig.len != 64 {
				return false
			}
			return ed25519.verify(mat.x, signing_input, sig) or { false }
		}
		else {
			return false
		}
	}
}

// crypto_jwt_now_secs reads `$now` (a datetime) as Unix seconds.
fn crypto_jwt_now_secs(now cx.Node) i64 {
	dt := decode_datetime(now) or { return 0 }
	return dt.instant_ns() / ns_per_s
}

// crypto_jwt_leeway_secs reads opts.leeway (duration scalar or int seconds).
// PUBLIC so the session layer reads the SAME spelling of the key it forwards
// (a second parser is a second answer, #1398). Absence is 0 here by design:
// crypto.md §3.10 pins `leeway (0s)` for the pure verb, and it is the
// SESSION layer that supplies the product-surface default (session.md §3.1).
pub fn crypto_jwt_leeway_secs(opts map[string]cx.Node) i64 {
	n := opts['leeway'] or { return 0 }
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind {
				return v.int_value()
			}
			.float_kind {
				return i64(v.float_value())
			}
			.string_kind {
				ns := parse_duration_str(v.string_value()) or { return 0 }
				return ns / ns_per_s
			}
			else {}
		}
	}
	return 0
}

// crypto_build_claims assembles the verified [claims …] value: registered
// scalar claims as attributes + a [payload <map>] child carrying the full
// decoded claim-set (so `claim` reaches any claim).
fn crypto_build_claims(payload cx.Node) cx.Node {
	mut attrs := []cx.Attribute{}
	for rc in ['iss', 'sub', 'aud', 'jti'] {
		if v := crypto_jmap_get(payload, rc) {
			if s := crypto_jstr(v) {
				attrs << crypto_str_attr(rc, s)
			}
		}
	}
	for rc in ['exp', 'nbf', 'iat'] {
		if v := crypto_jmap_get(payload, rc) {
			if i := crypto_jint(v) {
				attrs << cx.new_attribute(rc, cx.sv_of(i), cx.AttributeMeta{})
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  'claims'
		attrs: attrs
		items: [
			cx.mk_element(cx.Element{
				name:  'payload'
				items: [payload]
			}),
		]
	})
}

// crypto_jwks_fetch GETs a JWKS document over cx-platform/http (net-gated)
// and parses it. The live transport is the synthetic http client (gate
// pending for a network-granted harness); a non-2xx / transport fault /
// non-JWKS body → CXER3716 carrying the http/net [err] child.
fn crypto_jwks_fetch(args []cx.Node) cx.Node {
	// The transport is the Ring-1 http-client pack; in an artifact built
	// without it (I4, `-d cx_no_pack_http_client` — the §4 embed profile)
	// the fetch refuses by construction, same failure envelope as a
	// transport fault.
	$if cx_no_pack_http_client ? {
		return mk_err(crypto_err_jwks_fetch,
			'E_JWKS_FETCH_FAILED: the http client pack is not in this profile')
	} $else {
		uri := crypto_arg_str(args[0]) or {
			return mk_err(crypto_err_jwks_fetch, 'E_JWKS_FETCH_FAILED: jwks-uri must be a string')
		}
		// §3.10: `opts.transport` is the same map `oidc:config` records
		// and `oidc:discover` takes (RULED: 1396-a §1) — a rotation
		// re-fetch runs through the deployment's proxy and trust anchor,
		// not past them. `stdlib/crypto.cx:67` declared the opts; until
		// #1396 this verb never read them.
		call_opts := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
		resp := oidc_http_call('GET', uri, [][]string{}, '', oidc_opts_transport(call_opts),
			true, crypto_err_jwks_fetch)
		if is_err_value(resp) {
			// RULED: 1408-a §1/§2 — a `net` denial is the effect point's
			// answer (`crypto.md` §7: "`CXER0271` on denial") and reaches
			// the caller unchanged; any other dial fault gets a message
			// that names the URI and carries the cause's own text, with
			// the `[err]` child §3.10 promises still chained. This path
			// used to borrow the §9.2 panic converter, so both arms read
			// `message='panic'`.
			return transport_refusal(crypto_err_jwks_fetch, 'E_JWKS_FETCH_FAILED',
				'the JWKS GET to ${uri} did not complete', resp)
		}
		if resp.is_element() {
			resp_el := resp.element()
			if st := resp_el.attr_val('status') {
				status_code := cx.scalar_value_str_public(st)
				if !status_code.starts_with('2') {
					e := err_caused(crypto_err_jwks_fetch, 'E_JWKS_FETCH_FAILED: the JWKS at ${uri} answered ${status_code}',
						resp)
					if secs := http_resp_retry_after(resp, 0) {
						return err_with_retry_after(e, secs)
					}
					return e
				}
			}
			body_node := http_body_text_impl([resp])
			body := crypto_arg_str(body_node) or { '' }
			if body == '' {
				return mk_err(crypto_err_jwks_fetch, 'E_JWKS_FETCH_FAILED: empty JWKS body')
			}
			return crypto_jwks_parse(body)
		}
		return mk_err(crypto_err_jwks_fetch, 'E_JWKS_FETCH_FAILED: no response')
	}
}

// ── §3.8 private-key elements + signing dispatch (RULED: J-3) ────────
//
// This module signs with key material it is HANDED. It does not generate,
// import, store, or rotate keys — key lifecycle is a platform concern,
// and a JWK carrying its private members is the form an enterprise
// deployment already holds a client-authentication key in.

// crypto_jwt_alg_refusal explains an unsupported `alg` as a DECISION where
// there is one. HS* is not a roster gap: a shared-secret JWS is the
// material of the RS256→HS256 alg-confusion downgrade, and this surface
// verifies tokens an EXTERNAL IdP minted (RULED: J-4).
fn crypto_jwt_alg_refusal(alg string) string {
	if alg.starts_with('HS') {
		return 'E_JWT_ALG_UNSUPPORTED: alg "${alg}" is refused by design — a shared-secret JWS invites the RS256→HS256 alg-confusion downgrade, so this surface is asymmetric-only. Use crypto:hmac-verify if you genuinely hold a shared secret.'
	}
	return 'E_JWT_ALG_UNSUPPORTED: alg "${alg}" is not a supported algorithm (${crypto_jwt_supported_algs.join(", ")})'
}

// crypto_rsa_private_from reads [rsa-private-key n= e= d= p= q= dp= dq= qi=].
// The CRT members are OPTIONAL and, when present, must actually describe
// this modulus — p·q ≠ n is a malformed key, not a slow path.
fn crypto_rsa_private_from(el cx.Element) ?RsaPrivate {
	n := crypto_read_field_bytes(el, 'n')?
	e := crypto_read_field_bytes(el, 'e')?
	d := crypto_read_key_field_bytes(el, 'd')?
	zero := big.integer_from_int(0)
	ni := big.integer_from_bytes(n)
	ei := big.integer_from_bytes(e)
	di := big.integer_from_bytes(d)
	if ni == zero || ei == zero || di == zero || di.abs_cmp(ni) >= 0 {
		return none
	}
	pb := crypto_read_key_field_bytes(el, 'p') or { []u8{} }
	qb := crypto_read_key_field_bytes(el, 'q') or { []u8{} }
	dpb := crypto_read_key_field_bytes(el, 'dp') or { []u8{} }
	dqb := crypto_read_key_field_bytes(el, 'dq') or { []u8{} }
	qib := crypto_read_key_field_bytes(el, 'qi') or { []u8{} }
	crt := pb.len > 0 && qb.len > 0 && dpb.len > 0 && dqb.len > 0 && qib.len > 0
	if !crt {
		return RsaPrivate{
			n: ni
			e: ei
			d: di
			p: zero
			q: zero
			dp: zero
			dq: zero
			qi: zero
			crt: false
		}
	}
	pi := big.integer_from_bytes(pb)
	qi_prime := big.integer_from_bytes(qb)
	if pi * qi_prime != ni {
		return none
	}
	return RsaPrivate{
		n: ni
		e: ei
		d: di
		p: pi
		q: qi_prime
		dp: big.integer_from_bytes(dpb)
		dq: big.integer_from_bytes(dqb)
		qi: big.integer_from_bytes(qib)
		crt: true
	}
}

// crypto_ec_private_from reads [ec-private-key crv=".." d=<bytes>].
fn crypto_ec_private_from(el cx.Element) ?(string, big.Integer) {
	crv := crypto_read_field_str(el, 'crv') or { 'P-256' }
	d := crypto_read_key_field_bytes(el, 'd')?
	return crv, big.integer_from_bytes(d)
}

fn crypto_rsa_sign_node(args []cx.Node) cx.Node {
	key := crypto_key_element_arg(args[0])
	if !key.is_element() {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-sign key must be an [rsa-private-key …] element')
	}
	pk := crypto_rsa_private_from(key.element()) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-private-key needs n/e/d, and any CRT members must satisfy p·q = n')
	}
	msg := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-sign msg must be bytes')
	}
	hash := crypto_opt_str(args, 2, 'hash', 'sha256')
	scheme := crypto_opt_str(args, 2, 'scheme', 'pkcs1-v1_5')
	sig := crypto_rsa_sign(pk, msg, hash, scheme) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${err.msg()}')
	}
	return crypto_bytes_node(sig)
}

fn crypto_ecdsa_sign_node(args []cx.Node) cx.Node {
	key := crypto_key_element_arg(args[0])
	if !key.is_element() {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdsa-sign key must be an [ec-private-key …] element')
	}
	crv, d := crypto_ec_private_from(key.element()) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ec-private-key missing d')
	}
	msg := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ecdsa-sign msg must be bytes')
	}
	opt_crv := crypto_opt_str(args, 2, 'curve', crv)
	hash := crypto_opt_str(args, 2, 'hash', 'sha256')
	c := ec_curve(opt_crv) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported curve "${opt_crv}" (expected P-256, P-384 or P-521)')
	}
	sig := crypto_ecdsa_sign(c, d, msg, hash) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${err.msg()}')
	}
	return crypto_bytes_node(sig)
}

// ── §3.10 jwt-sign (RULED: J-3) ──────────────────────────────────────

// crypto_b64url_nopad is the JWS segment encoding: base64url, padding
// stripped (RFC 7515 §2).
fn crypto_b64url_nopad(b []u8) string {
	return base64.url_encode(b).trim_right('=')
}

// crypto_jwt_sign builds a compact JWS over the caller's claim-set.
// It is PURE and reads no clock: `iat` / `exp` / `jti` are ordinary
// members of `$claims`, exactly as `now` is passed to jwt-verify. It
// mints only what it is given.
pub fn crypto_jwt_sign(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: jwt-sign expects ($claims, $key, $opts)')
	}
	alg := crypto_opt_str(args, 2, 'alg', 'RS256')
	if alg == '' || alg == 'none' {
		return mk_err(crypto_err_jwt_alg, 'E_JWT_ALG_UNSUPPORTED: alg "${alg}" rejected')
	}
	if alg !in crypto_jwt_supported_algs {
		return mk_err(crypto_err_jwt_alg, crypto_jwt_alg_refusal(alg))
	}
	kty, crv, hash, scheme := crypto_jwt_alg_family(alg)
	key := crypto_key_element_arg(args[1])
	// kid: explicit opt wins; otherwise the key element's own kid, if any.
	mut kid := crypto_opt_str(args, 2, 'kid', '')
	if kid == '' && key.is_element() {
		kid = crypto_read_field_str(*key.element(), 'kid') or { '' }
	}
	payload_node := json_emit_with(args[0], 0, false, false, 'error')
	if is_err_value(payload_node) {
		return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: claims do not encode as JSON')
	}
	payload := crypto_arg_str(payload_node) or {
		return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: claims do not encode as JSON')
	}
	// EXPLICIT TYPING (RFC 8725 §3.11). `JWT` is the default and what a
	// plain ID token or API token carries; a profile that registers its
	// own media type asks for it by name — `logout+jwt` for an OIDC
	// back-channel logout token is the live consumer (oidc.md §3.3), and
	// a verifier that enforces the type cannot be exercised by a signer
	// that can only ever write one.
	typ := crypto_opt_str(args, 2, 'typ', 'JWT')
	if typ == '' {
		return mk_err(crypto_err_jwt_arg, 'E_JWT_ARG_INVALID: opts.typ is the JOSE header type and cannot be empty')
	}
	mut header := '{"alg":"${alg}"'
	if kid != '' {
		header += ',"kid":"${kid}"'
	}
	header += ',"typ":"${typ}"}'
	signing_input := (crypto_b64url_nopad(header.bytes()) + '.' +
		crypto_b64url_nopad(payload.bytes()))
	mut sig := []u8{}
	match kty {
		'RSA' {
			if !key.is_element() {
				return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: alg ${alg} needs an [rsa-private-key …] element')
			}
			pk := crypto_rsa_private_from(key.element()) or {
				return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: alg ${alg} needs an [rsa-private-key …] with n/e/d')
			}
			sig = crypto_rsa_sign(pk, signing_input.bytes(), hash, scheme) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${err.msg()}')
			}
		}
		'EC' {
			if !key.is_element() {
				return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: alg ${alg} needs an [ec-private-key …] element')
			}
			key_crv, d := crypto_ec_private_from(key.element()) or {
				return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: alg ${alg} needs an [ec-private-key …] with d')
			}
			if key_crv != crv {
				return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: ${alg} needs ${crv}, got ${key_crv}')
			}
			c := ec_curve(crv) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported curve "${crv}"')
			}
			sig = crypto_ecdsa_sign(c, d, signing_input.bytes(), hash) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${err.msg()}')
			}
		}
		'OKP' {
			seed := crypto_ed25519_seed(key) or {
				return mk_err(crypto_err_jwt_key_alg, 'E_JWT_KEY_ALG_MISMATCH: EdDSA needs a 32-byte Ed25519 private key (bytes, or a [keypair private=…] element)')
			}
			sig = ed25519.sign(ed25519.new_key_from_seed(seed), signing_input.bytes()) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: Ed25519 signing failed')
			}
		}
		else {
			return mk_err(crypto_err_jwt_alg, crypto_jwt_alg_refusal(alg))
		}
	}
	return crypto_string_node(signing_input + '.' + crypto_b64url_nopad(sig))
}

// crypto_ed25519_seed accepts the 32-byte seed either as raw bytes or in
// the [keypair public= private=] element §3.8 already defines — no new key
// shape is invented for EdDSA.
fn crypto_ed25519_seed(key cx.Node) ?[]u8 {
	if key.is_element() {
		b := crypto_read_key_field_bytes(*key.element(), 'private')?
		if b.len != 32 {
			return none
		}
		return b
	}
	b := crypto_arg_bytes(key)?
	if b.len != 32 {
		return none
	}
	return b
}
