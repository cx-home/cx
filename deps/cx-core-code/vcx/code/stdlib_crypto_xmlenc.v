module code

import cx
import crypto.aes
import crypto.cipher
import crypto.sha1
import crypto.sha256
import crypto.sha512
import math.big

// stdlib_crypto_xmlenc.v — RSA key transport and AES-CBC block encryption
// for cx-stdlib/crypto §3.7/§3.8 (RULED: 1400-a §3, #1400).
//
// Why these four verbs live in `crypto` and not privately inside `saml`:
// they are general. XML Encryption needs them first, JWE will want the same
// four, and a primitive that only one caller can reach is a primitive nobody
// can audit. They sit beside `aead-*` because they are the same kind of
// thing — key material in, octets out, no policy.
//
// What is NOT here, deliberately: any decision about WHICH algorithm a
// document may use. `rsa-decrypt` will decode a PKCS#1 v1.5 block if asked;
// refusing `xmlenc#rsa-1_5` by default is saml's decision (saml.md §6), made
// where the document is, not where the arithmetic is.
//
// Two properties this file exists to get right:
//
//  1. PKCS#1 v1.5 decryption NEVER reports a padding failure. A padding
//     oracle is the whole Bleichenbacher/ROBOT class, and an error value is
//     an oracle as surely as a timing difference is. `crypto_pkcs1v15_open`
//     returns a deterministic pseudo-random plaintext derived from the
//     private key and the ciphertext (RFC 8017's implicit rejection, the
//     shape TLS 1.2 mandates), so a wrong ciphertext is indistinguishable
//     from a right one that carried the wrong key. The caller learns the
//     truth only when the content decrypt fails downstream — under a MAC or
//     a signature, which is exactly where the attacker learns nothing.
//
//  2. OAEP decoding accumulates its verdict rather than returning early.
//     Y != 0, a wrong lHash, and a malformed PS are one boolean at the end.
//
// SHA-1 is available HERE and nowhere else in this module. Inside OAEP the
// hash is not a collision-sensitive use — it fixes a label and drives MGF1 —
// so S-5's SHA-1 refusal, which is about digests over signed content, does
// not extend to it (RULED: 1400-a §2). `crypto_digest_info`, which serves
// the signature paths, still has no sha1 row, and that is the enforcement.

// CXER3720 E_CRYPTO_DECRYPT_FAILED — a CBC padding failure or an OAEP
// decode failure. The v1.5 path never raises it (implicit rejection); a GCM
// tag failure stays CXER3704.
const crypto_err_decrypt = 'cx-err:CXER3720'

// ── hashes usable inside OAEP / MGF1 ────────────────────────────────

// crypto_oaep_hash returns (output length, digest fn) for a hash named in
// an OAEP parameter. sha1 is here because XML-Enc 1.0's rsa-oaep-mgf1p
// identifier MEANS SHA-1, and every named IdP defaults to it.
fn crypto_oaep_hash(name string) ?(int, fn ([]u8) []u8) {
	match name {
		'sha1' { return 20, sha1.sum }
		'sha256' { return 32, sha256.sum256 }
		'sha384' { return 48, sha512.sum384 }
		'sha512' { return 64, sha512.sum512 }
		else { return none }
	}
}

// crypto_mgf1_digest is MGF1 (RFC 8017 §B.2.1) over a digest supplied as a
// value rather than a name — the OAEP paths need SHA-1, which
// crypto_digest_info deliberately does not serve.
fn crypto_mgf1_digest(seed []u8, length int, digest fn ([]u8) []u8) []u8 {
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

// ── EME-OAEP (RFC 8017 §7.1) ────────────────────────────────────────

// crypto_oaep_encode builds EM = 0x00 || maskedSeed || maskedDB for a
// k-octet modulus. The seed is the caller's — drawn fresh by the verb, so
// the randomness stays at the one place §2.4 gates.
fn crypto_oaep_encode(msg []u8, k int, seed []u8, hash string, mgf1_hash string, label []u8) ?[]u8 {
	hlen, digest := crypto_oaep_hash(hash)?
	_, mgf_digest := crypto_oaep_hash(mgf1_hash)?
	if k < 2 * hlen + 2 || msg.len > k - 2 * hlen - 2 || seed.len != hlen {
		return none
	}
	lhash := digest(label)
	db_len := k - hlen - 1
	mut db := []u8{cap: db_len}
	db << lhash
	for _ in 0 .. db_len - hlen - msg.len - 1 {
		db << u8(0)
	}
	db << u8(0x01)
	db << msg
	db_mask := crypto_mgf1_digest(seed, db_len, mgf_digest)
	mut masked_db := []u8{cap: db_len}
	for i in 0 .. db_len {
		masked_db << (db[i] ^ db_mask[i])
	}
	seed_mask := crypto_mgf1_digest(masked_db, hlen, mgf_digest)
	mut masked_seed := []u8{cap: hlen}
	for i in 0 .. hlen {
		masked_seed << (seed[i] ^ seed_mask[i])
	}
	mut em := []u8{cap: k}
	em << u8(0x00)
	em << masked_seed
	em << masked_db
	return em
}

// crypto_oaep_decode recovers the message from a k-octet EM, or none. Every
// inconsistency — a non-zero leading octet, a wrong lHash, a PS that is not
// zeros terminated by exactly one 0x01 — folds into ONE verdict taken at the
// end, so the three failures are not distinguishable by control flow.
fn crypto_oaep_decode(em []u8, hash string, mgf1_hash string, label []u8) ?[]u8 {
	hlen, digest := crypto_oaep_hash(hash)?
	_, mgf_digest := crypto_oaep_hash(mgf1_hash)?
	k := em.len
	if k < 2 * hlen + 2 {
		return none
	}
	mut bad := u8(0)
	bad |= em[0] // Y must be 0x00
	masked_seed := em[1..1 + hlen]
	masked_db := em[1 + hlen..]
	db_len := masked_db.len
	seed_mask := crypto_mgf1_digest(masked_db, hlen, mgf_digest)
	mut seed := []u8{cap: hlen}
	for i in 0 .. hlen {
		seed << (masked_seed[i] ^ seed_mask[i])
	}
	db_mask := crypto_mgf1_digest(seed, db_len, mgf_digest)
	mut db := []u8{cap: db_len}
	for i in 0 .. db_len {
		db << (masked_db[i] ^ db_mask[i])
	}
	lhash := digest(label)
	for i in 0 .. hlen {
		bad |= db[i] ^ lhash[i]
	}
	// walk PS: zero octets, then exactly one 0x01, then the message
	mut found := u8(0) // 1 once the 0x01 separator has been seen
	mut msg_start := 0
	for i in hlen .. db_len {
		is_one := u8(if db[i] == 0x01 { 1 } else { 0 })
		is_zero := u8(if db[i] == 0x00 { 1 } else { 0 })
		// before the separator, anything but 0x00 or the separator is bad
		bad |= (1 - found) & (1 - is_one) & (1 - is_zero)
		if found == 0 && is_one == 1 {
			found = 1
			msg_start = i + 1
		}
	}
	bad |= 1 - found
	if bad != 0 {
		return none
	}
	return db[msg_start..].clone()
}

// ── EME-PKCS1-v1_5 (RFC 8017 §7.2) ──────────────────────────────────

// crypto_pkcs1v15_pad builds EM = 0x00 || 0x02 || PS || 0x00 || M. `ps`
// carries the caller's random octets; any zero among them is replaced from
// the tail of the same draw, and a draw that cannot be made nonzero is a
// refusal rather than a padding with a predictable octet.
fn crypto_pkcs1v15_pad(msg []u8, k int, ps []u8) ?[]u8 {
	ps_len := k - msg.len - 3
	if msg.len > k - 11 || ps.len < ps_len {
		return none
	}
	mut out := []u8{cap: k}
	out << u8(0x00)
	out << u8(0x02)
	mut spare := ps_len
	for i in 0 .. ps_len {
		mut b := ps[i]
		for b == 0 {
			if spare >= ps.len {
				return none
			}
			b = ps[spare]
			spare++
		}
		out << b
	}
	out << u8(0x00)
	out << msg
	return out
}

// crypto_pkcs1v15_open decodes EM and reports (ok, message) WITHOUT
// branching on the verdict. The caller must not turn `ok == false` into an
// error: see crypto_rsa_decrypt_verb, which substitutes the implicit
// rejection value instead.
fn crypto_pkcs1v15_open(em []u8) (bool, []u8) {
	if em.len < 11 {
		return false, []u8{}
	}
	mut bad := u8(0)
	bad |= em[0]
	bad |= em[1] ^ 0x02
	mut found := u8(0)
	mut msg_start := 0
	for i in 2 .. em.len {
		is_zero := u8(if em[i] == 0x00 { 1 } else { 0 })
		if found == 0 && is_zero == 1 {
			found = 1
			msg_start = i + 1
			// PS must be at least 8 octets: the separator may not fall
			// before index 10.
			if i < 10 {
				bad |= 1
			}
		}
	}
	bad |= 1 - found
	if bad != 0 {
		return false, []u8{}
	}
	return true, em[msg_start..].clone()
}

// ── the RSA primitives themselves ───────────────────────────────────

// crypto_rsaep is the RFC 8017 §5.1.1 encryption primitive, m^e mod n.
fn crypto_rsaep(n big.Integer, e big.Integer, m big.Integer) ?big.Integer {
	if m.abs_cmp(n) >= 0 {
		return none
	}
	return m.big_mod_pow(e, n) or { none }
}

// crypto_rsa_public_from reads the public half out of an [rsa-public-key]
// or an RSA [jwk] (a private [jwk] carries its public members too).
fn crypto_rsa_public_from(key cx.Node) ?(big.Integer, big.Integer) {
	if !key.is_element() {
		return none
	}
	el := key.element()
	match el.name {
		'rsa-public-key', 'rsa-private-key' {
			n, e := crypto_rsa_key_from(*el)?
			return big.integer_from_bytes(n), big.integer_from_bytes(e)
		}
		'jwk' {
			m := crypto_jwt_material(key)?
			if m.kty != 'RSA' {
				return none
			}
			return big.integer_from_bytes(m.n), big.integer_from_bytes(m.e)
		}
		else {
			return none
		}
	}
}

// crypto_rsa_private_from_jwk reads a PRIVATE RSA [jwk] (RFC 7518 §6.3.2)
// into the same RsaPrivate the [rsa-private-key] element yields, CRT members
// included when the JWK carries them.
fn crypto_rsa_private_from_jwk(el cx.Element) ?RsaPrivate {
	if crypto_read_field_str(el, 'kty') or { '' } != 'RSA' {
		return none
	}
	n := crypto_b64url_decode(crypto_read_field_str(el, 'n')?)?
	e := crypto_b64url_decode(crypto_read_field_str(el, 'e')?)?
	d := crypto_b64url_decode(crypto_read_field_str(el, 'd')?)?
	zero := big.integer_from_int(0)
	ni := big.integer_from_bytes(n)
	ei := big.integer_from_bytes(e)
	di := big.integer_from_bytes(d)
	if ni == zero || ei == zero || di == zero || di.abs_cmp(ni) >= 0 {
		return none
	}
	mut parts := [][]u8{}
	for name in ['p', 'q', 'dp', 'dq', 'qi'] {
		s := crypto_read_field_str(el, name) or { '' }
		if s == '' {
			parts << []u8{}
			continue
		}
		parts << (crypto_b64url_decode(s) or { []u8{} })
	}
	crt := parts[0].len > 0 && parts[1].len > 0 && parts[2].len > 0 && parts[3].len > 0
		&& parts[4].len > 0
	if !crt {
		return RsaPrivate{
			n:   ni
			e:   ei
			d:   di
			p:   zero
			q:   zero
			dp:  zero
			dq:  zero
			qi:  zero
			crt: false
		}
	}
	pi := big.integer_from_bytes(parts[0])
	qi_prime := big.integer_from_bytes(parts[1])
	if pi * qi_prime != ni {
		return none
	}
	return RsaPrivate{
		n:   ni
		e:   ei
		d:   di
		p:   pi
		q:   qi_prime
		dp:  big.integer_from_bytes(parts[2])
		dq:  big.integer_from_bytes(parts[3])
		qi:  big.integer_from_bytes(parts[4])
		crt: true
	}
}

// crypto_rsa_private_any reads either private-key spelling.
fn crypto_rsa_private_any(key cx.Node) ?RsaPrivate {
	if !key.is_element() {
		return none
	}
	el := key.element()
	match el.name {
		'rsa-private-key' { return crypto_rsa_private_from(*el) }
		'jwk' { return crypto_rsa_private_from_jwk(*el) }
		else { return none }
	}
}

// crypto_opt_int reads an int-valued option, defaulting when absent or
// when the value is not an integer scalar.
fn crypto_opt_int(args []cx.Node, idx int, key string, def i64) i64 {
	if idx >= args.len {
		return def
	}
	m := crypto_opts(args[idx])
	n := m[key] or { return def }
	return crypto_arg_int(n) or { def }
}

// crypto_rsa_scheme_opts reads the three OAEP parameters off the opts map.
fn crypto_rsa_scheme_opts(args []cx.Node, idx int) (string, string, string, []u8) {
	scheme := crypto_opt_str(args, idx, 'scheme', 'oaep')
	hash := crypto_opt_str(args, idx, 'hash', 'sha1')
	mgf1 := crypto_opt_str(args, idx, 'mgf1-hash', hash)
	mut label := []u8{}
	if idx < args.len {
		m := crypto_opts(args[idx])
		if n := m['label'] {
			label = crypto_arg_bytes(n) or { []u8{} }
		}
	}
	return scheme, hash, mgf1, label
}

// crypto_rsa_encrypt_verb — §3.8 rsa-encrypt. IMPURE: the OAEP seed and the
// v1.5 padding octets are drawn fresh, for the same reason aead-encrypt
// draws its nonce (§2.4). A deterministic RSA encryption is a dictionary
// attack on a 32-byte content key.
fn crypto_rsa_encrypt_verb(args []cx.Node) cx.Node {
	n, e := crypto_rsa_public_from(args[0]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-encrypt takes an [rsa-public-key n= e=] or an RSA [jwk]')
	}
	msg := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-encrypt plaintext must be bytes')
	}
	scheme, hash, mgf1, label := crypto_rsa_scheme_opts(args, 2)
	k := (n.bit_len() + 7) / 8
	mut em := []u8{}
	match scheme {
		'oaep' {
			hlen, _ := crypto_oaep_hash(hash) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported OAEP hash "${hash}" (sha1, sha256, sha384, sha512)')
			}
			crypto_oaep_hash(mgf1) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported MGF1 hash "${mgf1}" (sha1, sha256, sha384, sha512)')
			}
			seed := crypto_random_octets(hlen) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: entropy unavailable')
			}
			em = crypto_oaep_encode(msg, k, seed, hash, mgf1, label) or {
				return mk_err(crypto_err_length, 'E_CRYPTO_LENGTH_INVALID: ${msg.len} bytes do not fit an OAEP-${hash} block under a ${k * 8}-bit modulus (max ${k - 2 * hlen - 2})')
			}
		}
		'pkcs1-v1_5' {
			if msg.len > k - 11 {
				return mk_err(crypto_err_length, 'E_CRYPTO_LENGTH_INVALID: ${msg.len} bytes do not fit a PKCS#1 v1.5 block under a ${k * 8}-bit modulus (max ${k - 11})')
			}
			// draw generously: zero octets in PS are replaced from the tail
			ps := crypto_random_octets(2 * k) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: entropy unavailable')
			}
			em = crypto_pkcs1v15_pad(msg, k, ps) or {
				return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: PKCS#1 v1.5 padding failed')
			}
		}
		else {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported RSA encryption scheme "${scheme}" (expected "oaep" or "pkcs1-v1_5")')
		}
	}
	c := crypto_rsaep(n, e, big.integer_from_bytes(em)) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: RSA exponentiation failed')
	}
	out := crypto_i2osp_exact(c, k) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ciphertext representative out of range')
	}
	return crypto_bytes_node(out)
}

// crypto_rsa_decrypt_verb — §3.8 rsa-decrypt. PURE.
//
// OAEP failures are CXER3720. v1.5 failures are NOT reported at all: the
// verb answers a deterministic pseudo-random plaintext of `expected-length`
// derived by HMAC from the private exponent and the ciphertext, so an
// attacker submitting chosen ciphertexts learns nothing from the answer
// (RFC 8017 implicit rejection). `expected-length` defaults to 32 — an
// AES-256 content key, the case this exists for — and IS enforced: a v1.5
// block that decodes to a different length is treated as a failure, which
// is what makes the answer's length carry no information either.
fn crypto_rsa_decrypt_verb(args []cx.Node) cx.Node {
	pk := crypto_rsa_private_any(args[0]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-decrypt takes an [rsa-private-key n= e= d= …] or a private RSA [jwk]')
	}
	ct := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: rsa-decrypt ciphertext must be bytes')
	}
	scheme, hash, mgf1, label := crypto_rsa_scheme_opts(args, 2)
	if scheme !in ['oaep', 'pkcs1-v1_5'] {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported RSA encryption scheme "${scheme}" (expected "oaep" or "pkcs1-v1_5")')
	}
	expected := int(crypto_opt_int(args, 2, 'expected-length', 32))
	if scheme == 'oaep' {
		crypto_oaep_hash(hash) or {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported OAEP hash "${hash}" (sha1, sha256, sha384, sha512)')
		}
		crypto_oaep_hash(mgf1) or {
			return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unsupported MGF1 hash "${mgf1}" (sha1, sha256, sha384, sha512)')
		}
	}
	msg := crypto_rsa_open(pk, ct, scheme, hash, mgf1, label, expected) or {
		// Reachable for OAEP only — the v1.5 arm never answers none.
		return mk_err(crypto_err_decrypt, 'E_CRYPTO_DECRYPT_FAILED: the OAEP block does not decode under this key (wrong key, wrong hash, or the ciphertext is not what was sent)')
	}
	return crypto_bytes_node(msg)
}

// crypto_rsa_open is the decryption itself, without the node plumbing — the
// entry the saml XML-Encryption path (stdlib_saml_xmlenc.v) unwraps an
// EncryptedKey through, so the two callers cannot drift.
//
// OAEP answers none on any failure. PKCS#1 v1.5 NEVER answers none: every
// failure arm — a wrong ciphertext length, a representative out of range, a
// malformed block, a message of the wrong length — yields the implicit
// rejection value, so no arm of this function is distinguishable from
// success by its result.
fn crypto_rsa_open(pk RsaPrivate, ct []u8, scheme string, hash string, mgf1 string, label []u8, expected int) ?[]u8 {
	v15 := scheme == 'pkcs1-v1_5'
	k := (pk.n.bit_len() + 7) / 8
	if ct.len != k {
		if v15 {
			return crypto_implicit_rejection(pk, ct, expected)
		}
		return none
	}
	ci := big.integer_from_bytes(ct)
	if ci.abs_cmp(pk.n) >= 0 {
		if v15 {
			return crypto_implicit_rejection(pk, ct, expected)
		}
		return none
	}
	mi := crypto_rsasp1(pk, ci) or {
		if v15 {
			return crypto_implicit_rejection(pk, ct, expected)
		}
		return none
	}
	em := crypto_i2osp(mi, k)
	if v15 {
		ok, msg := crypto_pkcs1v15_open(em)
		if !ok || msg.len != expected {
			return crypto_implicit_rejection(pk, ct, expected)
		}
		return msg
	}
	return crypto_oaep_decode(em, hash, mgf1, label)
}

// crypto_implicit_rejection derives the answer a failed PKCS#1 v1.5 decrypt
// returns: HMAC-SHA256 over the ciphertext, keyed by the private exponent,
// expanded to `length`. Deterministic for a given (key, ciphertext) — two
// different bad ciphertexts give two different answers, and the same bad
// ciphertext twice gives the same one, so a retry tells the attacker nothing
// either.
fn crypto_implicit_rejection(pk RsaPrivate, ct []u8, length int) []u8 {
	n := if length < 0 { 0 } else { length }
	k := (pk.n.bit_len() + 7) / 8
	key := crypto_i2osp(pk.d, k)
	mut out := []u8{cap: n + 32}
	mut counter := u8(0)
	for out.len < n {
		mut input := 'cx-rsa-implicit-rejection-v1'.bytes()
		input << counter
		input << ct
		block := crypto_hmac('sha256', key, input) or { []u8{len: 32} }
		out << block
		counter++
	}
	return out[..n].clone()
}

// ── AES-CBC (§3.7) ──────────────────────────────────────────────────

// crypto_cbc_keylen maps the algorithm name to its key length; the name
// carries the length, so a 16-byte key under "aes-256-cbc" is a refusal and
// not a quietly different cipher.
fn crypto_cbc_keylen(algo string) ?int {
	match algo {
		'aes-128-cbc' { return 16 }
		'aes-192-cbc' { return 24 }
		'aes-256-cbc' { return 32 }
		else { return none }
	}
}

// crypto_cbc_seal / crypto_cbc_open are the raw block chaining, padding
// left to the caller — the saml XML-Encryption path strips XML-Enc §5.2
// padding (last octet = pad length, the preceding pad octets ARBITRARY),
// which is a superset of PKCS#7 and cannot be expressed as this verb's
// `padding` option. Both callers go through these two functions so the
// cipher construction itself has one definition.
fn crypto_cbc_seal(key []u8, iv []u8, src []u8) []u8 {
	if src.len == 0 {
		return []u8{}
	}
	mut dst := []u8{len: src.len}
	mut enc := cipher.new_cbc(aes.new_cipher(key), iv)
	enc.encrypt_blocks(mut dst, src)
	return dst
}

fn crypto_cbc_open(key []u8, iv []u8, ct []u8) []u8 {
	if ct.len == 0 {
		return []u8{}
	}
	mut dst := []u8{len: ct.len}
	mut dec := cipher.new_cbc(aes.new_cipher(key), iv)
	dec.decrypt_blocks(mut dst, ct)
	return dst
}

// crypto_cbc_encrypt_verb — §3.7 cbc-encrypt → [cbc algo= iv= ciphertext=].
// IMPURE: the IV is generated internally, for the reason aead-encrypt
// generates its nonce — a caller-supplied IV is the reuse footgun, and CBC
// with a repeated IV leaks the first differing block.
fn crypto_cbc_encrypt_verb(args []cx.Node) cx.Node {
	algo := crypto_arg_str(args[0]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: algo must be a string')
	}
	key := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: key must be bytes')
	}
	plaintext := crypto_arg_bytes(args[2]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: plaintext must be bytes')
	}
	klen := crypto_cbc_keylen(algo) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown CBC algo "${algo}" (aes-128-cbc, aes-192-cbc, aes-256-cbc)')
	}
	if key.len != klen {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${algo} key must be ${klen} bytes, got ${key.len}')
	}
	padding := crypto_opt_str(args, 3, 'padding', 'pkcs7')
	if padding !in ['pkcs7', 'none'] {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown CBC padding "${padding}" (pkcs7, none)')
	}
	mut src := plaintext.clone()
	if padding == 'pkcs7' {
		pad := 16 - (src.len % 16)
		for _ in 0 .. pad {
			src << u8(pad)
		}
	} else if src.len % 16 != 0 {
		return mk_err(crypto_err_length, 'E_CRYPTO_LENGTH_INVALID: padding "none" needs a whole number of 16-byte blocks, got ${src.len}')
	}
	iv := crypto_random_octets(16) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: entropy unavailable')
	}
	dst := crypto_cbc_seal(key, iv, src)
	return cx.mk_element(cx.Element{
		name:  'cbc'
		attrs: [
			crypto_str_attr('algo', algo),
			crypto_bytes_attr('iv', iv),
			crypto_bytes_attr('ciphertext', dst),
		]
	})
}

// crypto_cbc_decrypt_verb — §3.7 cbc-decrypt. PURE; the IV is a parameter
// because the wire hands it over. A padding failure is CXER3720.
//
// CBC HAS NO INTEGRITY. This verb decrypts; it does not authenticate, and a
// caller that acts on its output without a signature or a MAC over the
// ciphertext has built a padding oracle of their own. saml's use is safe
// because the decrypted assertion must still carry a verifying signature.
fn crypto_cbc_decrypt_verb(args []cx.Node) cx.Node {
	algo := crypto_arg_str(args[0]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: algo must be a string')
	}
	key := crypto_arg_bytes(args[1]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: key must be bytes')
	}
	iv := crypto_arg_bytes(args[2]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: iv must be bytes')
	}
	ciphertext := crypto_arg_bytes(args[3]) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ciphertext must be bytes')
	}
	klen := crypto_cbc_keylen(algo) or {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown CBC algo "${algo}" (aes-128-cbc, aes-192-cbc, aes-256-cbc)')
	}
	if key.len != klen {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: ${algo} key must be ${klen} bytes, got ${key.len}')
	}
	if iv.len != 16 {
		return mk_err(crypto_err_nonce, 'E_CRYPTO_NONCE_INVALID: CBC iv must be 16 bytes, got ${iv.len}')
	}
	padding := crypto_opt_str(args, 4, 'padding', 'pkcs7')
	if padding !in ['pkcs7', 'none'] {
		return mk_err(crypto_err_key, 'E_CRYPTO_KEY_INVALID: unknown CBC padding "${padding}" (pkcs7, none)')
	}
	if ciphertext.len % 16 != 0 {
		return mk_err(crypto_err_length, 'E_CRYPTO_LENGTH_INVALID: CBC ciphertext must be a whole number of 16-byte blocks, got ${ciphertext.len}')
	}
	if ciphertext.len == 0 {
		if padding == 'pkcs7' {
			return mk_err(crypto_err_decrypt, 'E_CRYPTO_DECRYPT_FAILED: an empty ciphertext carries no padding block')
		}
		return crypto_bytes_node([]u8{})
	}
	dst := crypto_cbc_open(key, iv, ciphertext)
	if padding == 'none' {
		return crypto_bytes_node(dst)
	}
	pad := int(dst[dst.len - 1])
	if pad < 1 || pad > 16 || pad > dst.len {
		return mk_err(crypto_err_decrypt, 'E_CRYPTO_DECRYPT_FAILED: PKCS#7 padding length ${pad} is not in [1,16]')
	}
	mut bad := u8(0)
	for i in dst.len - pad .. dst.len {
		bad |= dst[i] ^ u8(pad)
	}
	if bad != 0 {
		return mk_err(crypto_err_decrypt, 'E_CRYPTO_DECRYPT_FAILED: PKCS#7 padding octets disagree with the length octet')
	}
	return crypto_bytes_node(dst[..dst.len - pad].clone())
}

// ── dispatch (called from crypto_stdlib_builtin) ────────────────────

// crypto_xmlenc_builtin serves the four §3.7/§3.8 encryption verbs.
// `crypto-rsa-encrypt` and `crypto-cbc-encrypt` draw entropy and are listed
// in crypto_entropy_prims, so the `random` capability is already checked by
// the time this is reached.
fn crypto_xmlenc_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'crypto-rsa-encrypt' {
			if args.len < 2 {
				return none
			}
			return crypto_rsa_encrypt_verb(args)
		}
		'crypto-rsa-decrypt' {
			if args.len < 2 {
				return none
			}
			return crypto_rsa_decrypt_verb(args)
		}
		'crypto-cbc-encrypt' {
			if args.len < 3 {
				return none
			}
			return crypto_cbc_encrypt_verb(args)
		}
		'crypto-cbc-decrypt' {
			if args.len < 4 {
				return none
			}
			return crypto_cbc_decrypt_verb(args)
		}
		else {
			return none
		}
	}
}
