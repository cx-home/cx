module code

// ── cx-stdlib/openpgp: encrypt and sign (cx-core-code#158) ──────────────────
//
// openpgp.md §3.3 and §3.5: a message for every recipient's encryption key (a PKESK per
// recipient: RSA EME-PKCS1-v1_5, or ECDH Curve25519 with the RFC 6637 KDF and RFC 3394 wrap),
// the literal packet (date 0) optionally signed inside (one-pass signature, literal, signature)
// and compressed, under a version 1 SEIPD with its MDC; and v4 signatures over binary data,
// detached or inline. The session key, the CFB prefix, the RSA padding and the ephemeral ECDH key
// come from the system's cryptographic random source.
import cx
import crypto.ed25519
import crypto.rand as crand
import crypto.sha1
import compress.deflate
import math.big
import crypto.aes
import crypto.hkdf
import crypto.sha256
import time

const openpgp_e_option = 'cx-err:CXER7705'

fn pgp_opt_err(verb string, text string) cx.Node {
	return mk_err(openpgp_e_option, 'E_OPENPGP_OPTION: [\$openpgp:${verb}] ${text}')
}

fn pgp_opt_atom(opts cx.Node, key string, allowed []string, def string) ?string {
	v := similar_opt_get(opts, key) or { return def }
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .atom_type {
		w := cx.scalar_value_str_public(m.scalar_value())
		if w in allowed {
			return w
		}
	}
	return none
}

fn pgp_opt_bool(opts cx.Node, key string, def bool) ?bool {
	v := similar_opt_get(opts, key) or { return def }
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .bool_type {
		return m.scalar_value().bool_value()
	}
	return none
}

// PgpPicked is a key chosen for an operation: its public key and its key flags.
struct PgpPicked {
	key   PgpKey
	flags []string
}


fn pgp_rand(n int) ![]u8 {
	return crand.bytes(n) or { return pgp_fail(openpgp_e_malformed, 'the system random source failed') }
}

fn pgp_mpi_of(v []u8) []u8 {
	mut i := 0
	for i < v.len - 1 && v[i] == 0 {
		i++
	}
	b := v[i..]
	mut bits := b.len * 8
	if b.len > 0 {
		mut top := b[0]
		mut lead := 0
		for lead < 8 && top & 0x80 == 0 {
			top <<= 1
			lead++
		}
		bits -= lead
	}
	mut out := [u8(bits >> 8), u8(bits)]
	out << b
	return out
}

// pgp_aes_wrap is RFC 3394's key wrap.
fn pgp_aes_wrap(kek []u8, plain []u8) []u8 {
	n := plain.len / 8
	c := aes.new_cipher(kek)
	mut a := []u8{len: 8, init: 0xA6}
	mut r := [][]u8{}
	for i in 0 .. n {
		r << plain[8 * i..8 * (i + 1)].clone()
	}
	mut blk := []u8{len: 16}
	mut outb := []u8{len: 16}
	for j in 0 .. 6 {
		for i in 1 .. n + 1 {
			for x in 0 .. 8 {
				blk[x] = a[x]
				blk[8 + x] = r[i - 1][x]
			}
			c.encrypt(mut outb, blk)
			t := u64(n * j + i)
			a = outb[0..8].clone()
			for x in 0 .. 8 {
				a[7 - x] ^= u8(t >> (8 * x))
			}
			r[i - 1] = outb[8..16].clone()
		}
	}
	mut out := a.clone()
	for b in r {
		out << b
	}
	return out
}

// pgp_pkesk writes the public-key encrypted session key packet body for `k` (§5.1).
fn pgp_pkesk(k PgpKey, algo int, session []u8, version int) ![]u8 {
	// a v3 PKESK encrypts the cipher octet with the key; a v6 PKESK carries none (RFC 9580 §5.1)
	mut m := if version == 3 { [u8(algo)] } else { []u8{} }
	m << session
	mut s := 0
	for b in session {
		s = (s + int(b)) & 0xFFFF
	}
	m << [u8(s >> 8), u8(s)]
	mut body := [u8(version)]
	if version == 3 {
		body << pgp_key_id(k)
	} else {
		body << u8(k.fpr.len + 1)
		body << u8(k.version)
		body << k.fpr
	}
	body << u8(k.algo)
	match k.algo {
		25 {
			// X25519 (RFC 9580 §5.1.6): HKDF over the ephemeral, the recipient and the shared
			// secret, AES-128 key wrap of the bare session key
			mut sk := pgp_rand(32)!
			x25519_clamp(mut sk)
			eph := x25519_scalar_base_mult(sk)
			zshared := x25519_scalar_mult(sk, k.point)
			kek := pgp_x25519_kek(eph, k.point, zshared) or {
				return pgp_fail(openpgp_e_malformed, 'HKDF failed')
			}
			wrapped := pgp_aes_wrap(kek, session)
			body << eph
			if version == 3 {
				body << u8(wrapped.len + 1)
				body << u8(algo)
			} else {
				body << u8(wrapped.len)
			}
			body << wrapped
		}
		1, 2 {
			kl := (pgp_bits(k.rsa_n) + 7) / 8
			if m.len > kl - 11 {
				return pgp_fail(openpgp_e_malformed, 'an RSA key too short for the session key')
			}
			mut em := [u8(0), 2]
			for em.len < kl - m.len - 1 {
				r := pgp_rand(1)!
				if r[0] != 0 {
					em << r[0]
				}
			}
			em << u8(0)
			em << m
			c := crypto_rsaep(big.integer_from_bytes(k.rsa_n), big.integer_from_bytes(k.rsa_e),
				big.integer_from_bytes(em)) or {
				return pgp_fail(openpgp_e_malformed, 'RSA encryption failed')
			}
			body << pgp_mpi_of(crypto_i2osp(c, kl))
		}
		18 {
			if k.kdf.len != 3 || k.kdf[0] != 1 || int(k.kdf[1]) !in [8, 9, 10] {
				return pgp_fail(openpgp_e_unsupported, 'an ECDH key whose KDF parameters are not version 1 with SHA-256, SHA-384 or SHA-512')
			}
			eph := pgp_rand(32)!
			mut sk := eph.clone()
			x25519_clamp(mut sk)
			pubk := x25519_scalar_base_mult(sk)
			zshared := x25519_scalar_mult(sk, k.point)
			kek_len := pgp_sym_keylen(int(k.kdf[2]))!
			mut param := [u8(openpgp_oid_cv25519.len)]
			param << openpgp_oid_cv25519
			param << u8(18)
			param << [u8(3), k.kdf[0], k.kdf[1], k.kdf[2]]
			param << 'Anonymous Sender    '.bytes()
			param << k.fpr
			mut z := [u8(0), 0, 0, 1]
			z << zshared
			z << param
			digest := pgp_hash_by_id(int(k.kdf[1]), z)!
			pad := 8 - m.len % 8
			mut padded := m.clone()
			for _ in 0 .. pad {
				padded << u8(pad)
			}
			wrapped := pgp_aes_wrap(digest[0..kek_len], padded)
			mut pt := [u8(0x40)]
			pt << pubk
			body << pgp_mpi_of(pt)
			body << u8(wrapped.len)
			body << wrapped
		}
		else {
			return pgp_fail(openpgp_e_unsupported, 'encryption to public-key algorithm ${k.algo}')
		}
	}
	return body
}

fn pgp_literal(data []u8, filename string) []u8 {
	mut b := [u8(`b`), u8(filename.len)]
	b << filename.bytes()
	b << [u8(0), 0, 0, 0]
	b << data
	return pgp_packet_bytes(11, b)
}

fn pgp_compress(algo string, packets []u8) ![]u8 {
	if algo == 'none' {
		return packets
	}
	raw := deflate.compress_raw(packets) or { return pgp_fail(openpgp_e_malformed, 'deflate failed') }
	mut body := []u8{}
	if algo == 'zip' {
		body << u8(1)
		body << raw
	} else {
		body << u8(2)
		body << [u8(0x78), 0x9C]
		body << raw
		a := pgp_adler32(packets)
		body << [u8(a >> 24), u8(a >> 16), u8(a >> 8), u8(a)]
	}
	return pgp_packet_bytes(8, body)
}

// pgp_seipd2 writes a version 2 SEIPD (RFC 9580 §5.13.2): OCB, the chunk size octet 10
// (64 KiB chunks), a fresh 32-octet salt.
fn pgp_seipd2(algo int, key []u8, packets []u8) ![]u8 {
	aead := pgp_aead_ocb
	c := 10
	klen := pgp_sym_keylen(algo)!
	nlen := pgp_aead_nonce_len(aead)!
	salt := pgp_rand(32)!
	info := [u8(0xD2), 2, u8(algo), u8(aead), u8(c)]
	okm := hkdf.key(sha256.new, key, salt, info.bytestr(), klen + nlen - 8) or {
		return pgp_fail(openpgp_e_malformed, 'HKDF failed')
	}
	mkey := okm[0..klen]
	iv := okm[klen..]
	chunk := 1 << (c + 6)
	mut body := info[1..].clone()
	body << salt
	mut idx := u64(0)
	mut at := 0
	for at < packets.len {
		n := if packets.len - at < chunk { packets.len - at } else { chunk }
		mut nonce := iv.clone()
		for x in 0 .. 8 {
			nonce << u8(idx >> (56 - 8 * x))
		}
		body << pgp_aead_seal(aead, mkey, nonce, info, packets[at..at + n])!
		at += n
		idx++
	}
	mut nonce := iv.clone()
	for x in 0 .. 8 {
		nonce << u8(idx >> (56 - 8 * x))
	}
	mut ad := info.clone()
	total := u64(packets.len)
	for x in 0 .. 8 {
		ad << u8(total >> (56 - 8 * x))
	}
	body << pgp_aead_seal(aead, mkey, nonce, ad, []u8{})!
	return pgp_packet_bytes(18, body)
}

fn pgp_seipd(algo int, key []u8, packets []u8) ![]u8 {
	mut prefix := pgp_rand(16)!
	prefix << prefix[14]
	prefix << prefix[15]
	mut plain := prefix.clone()
	plain << packets
	plain << [u8(0xD3), 0x14]
	plain << sha1.sum(plain)
	mut body := [u8(1)]
	body << pgp_cfb_encrypt(key, []u8{len: 16}, plain)
	_ = algo
	return pgp_packet_bytes(18, body)
}

fn pgp_adler32(data []u8) u32 {
	mut a := u32(1)
	mut b := u32(0)
	for x in data {
		a = (a + u32(x)) % 65521
		b = (b + a) % 65521
	}
	return (b << 16) | a
}

fn pgp_signer(ring []u8, pass []u8) !PgpSecret {
	picked := pgp_capable(ring, 'sign')!
	if picked.len == 0 {
		return terr(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: the key ring holds no signing-capable key')
	}
	for s in pgp_secrets(ring, pass, [pgp_key_id(picked[0].key)])! {
		if s.key.fpr == picked[0].key.fpr {
			return s
		}
	}
	return terr(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: the key ring holds no secret signing key')
}

// pgp_make_sig writes a v4 signature packet body of type `stype` over `data` (§5.2.3).
fn pgp_make_sig(sk PgpSecret, data []u8, hash string, stype int) ![]u8 {
	hid := match hash {
		'sha384' { 9 }
		'sha512' { 10 }
		else { 8 }
	}
	now := u32(time.now().unix())
	v6 := sk.key.version == 6
	ver := if v6 { 6 } else { 4 }
	mut sub := [u8(5), 2, u8(now >> 24), u8(now >> 16), u8(now >> 8), u8(now)]
	sub << [u8(sk.key.fpr.len + 2), 33, u8(ver)]
	sub << sk.key.fpr
	mut hashed := [u8(ver), u8(stype), u8(sk.key.algo), u8(hid)]
	if v6 {
		n := sub.len
		hashed << [u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
	} else {
		hashed << [u8(sub.len >> 8), u8(sub.len)]
	}
	hashed << sub
	// a v6 signature hashes a fresh salt first (RFC 9580 §5.2.4)
	salt := if v6 {
		// the salt is drawn fresh: `random`, charged where it is drawn (openpgp.md §8)
		if d := cap_guard('random', 'openpgp-sign') {
			return PgpError{
				ecode:  'cx-err:CXER0271'
				text:   'random capability required'
				denial: d
			}
		}
		pgp_rand(pgp_salt_len(hid))!
	} else {
		[]u8{}
	}
	mut input := salt.clone()
	input << data
	input << hashed
	n := hashed.len
	input << [u8(ver), 0xFF, u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
	digest := pgp_digest(hash, input)
	mut body := hashed.clone()
	if v6 {
		// a v6 signature names its issuer by fingerprint alone
		body << [u8(0), 0, 0, 0]
	} else {
		mut unhashed := [u8(9), 16]
		unhashed << pgp_key_id(sk.key)
		body << [u8(unhashed.len >> 8), u8(unhashed.len)]
		body << unhashed
	}
	body << digest[0..2]
	if v6 {
		body << u8(salt.len)
		body << salt
	}
	match sk.key.algo {
		27 {
			priv := ed25519.new_key_from_seed(sk.scalar)
			rs := ed25519.sign(priv, digest) or { return pgp_fail(openpgp_e_malformed, 'Ed25519 signing failed') }
			body << rs
		}
		1, 3 {
			s := crypto_rsa_sign(sk.rsa, input, hash, 'pkcs1-v1_5') or {
				return pgp_fail(openpgp_e_malformed, 'RSA signing failed')
			}
			body << pgp_mpi_of(s)
		}
		22 {
			priv := ed25519.new_key_from_seed(sk.scalar)
			rs := ed25519.sign(priv, digest) or { return pgp_fail(openpgp_e_malformed, 'Ed25519 signing failed') }
			body << pgp_mpi_of(rs[0..32])
			body << pgp_mpi_of(rs[32..64])
		}
		else {
			return pgp_fail(openpgp_e_unsupported, 'signing with public-key algorithm ${sk.key.algo}')
		}
	}
	return body
}

// pgp_signed_message is a one-pass signature, the literal packet and its signature (§11.3).
fn pgp_signed_message(sk PgpSecret, data []u8, filename string, hash string) ![]u8 {
	sig := pgp_make_sig(sk, data, hash, 0x00)!
	mut ops := []u8{}
	if sk.key.version == 6 {
		// a v6 one-pass signature carries the signature's salt and the fingerprint (RFC 9580 §5.4)
		s := pgp_sig_of(sig)!
		ops = [u8(6), 0x00, sig[3], sig[2], u8(s.salt.len)]
		ops << s.salt
		ops << sk.key.fpr
	} else {
		ops = [u8(3), 0x00, sig[3], sig[2]]
		ops << pgp_key_id(sk.key)
	}
	ops << u8(1)
	mut out := pgp_packet_bytes(4, ops)
	out << pgp_literal(data, filename)
	out << pgp_packet_bytes(2, sig)
	return out
}

fn pgp_answer(bytes []u8, armor bool, kind string) cx.Node {
	if !armor {
		return crypto_bytes_node(bytes)
	}
	return openpgp_armor([crypto_bytes_node(bytes), cx.mk_atom(kind) or { cx.mk_string(kind) }])
}

fn openpgp_encrypt(args []cx.Node) cx.Node {
	opts := if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) }
	if e := opts_refuse_unknown_named('[\$openpgp:encrypt]', openpgp_e_option, 'E_OPENPGP_OPTION',
		opts, ['cipher', 'compress', 'filename', 'sign-with', 'passphrase', 'hash', 'armor'])
	{
		return e
	}
	data := crypto_arg_bytes(meta_unwrap(args[0])) or { return mk_err('cx-err:CXER0100', '[\$openpgp:encrypt] data must be bytes') }
	cipher := pgp_opt_atom(opts, 'cipher', ['aes128', 'aes192', 'aes256'], 'aes256') or {
		return pgp_opt_err('encrypt', 'cipher: must be :aes128, :aes192 or :aes256')
	}
	compress := pgp_opt_atom(opts, 'compress', ['none', 'zip', 'zlib'], 'none') or {
		return pgp_opt_err('encrypt', 'compress: must be :none, :zip or :zlib')
	}
	hash := pgp_opt_atom(opts, 'hash', ['sha256', 'sha384', 'sha512'], 'sha256') or {
		return pgp_opt_err('encrypt', 'hash: must be :sha256, :sha384 or :sha512')
	}
	armor := pgp_opt_bool(opts, 'armor', false) or { return pgp_opt_err('encrypt', 'armor: must be a bool') }
	mut filename := ''
	if f := similar_opt_get(opts, 'filename') {
		fm := meta_unwrap(f)
		if !(fm.is_scalar_node() && fm.scalar_kind() == .string_type) {
			return pgp_opt_err('encrypt', 'filename: must be a string')
		}
		filename = cx.scalar_value_str_public(fm.scalar_value())
	}
	algo := match cipher {
		'aes128' { 7 }
		'aes192' { 8 }
		else { 9 }
	}
	klen := pgp_sym_keylen(algo) or { return pgp_err_node(err) }
	// the recipients' encryption keys
	rm := meta_unwrap(args[1])
	items := if ckey_is_collection(rm) { iterate(rm) } else { [rm] }
	mut targets := []PgpKey{}
	for it in items {
		im := meta_unwrap(it)
		ring := if im.is_map_node() {
			crypto_arg_bytes(similar_opt_get(im, 'packets') or { cx.mk_null() }) or {
				return pgp_fail_node(openpgp_e_malformed, 'a key map without its packets')
			}
		} else {
			pgp_ring_bytes(im) or { return pgp_err_node(err) }
		}
		picked := pgp_capable(ring, 'encrypt') or { return pgp_err_node(err) }
		if picked.len == 0 {
			return mk_err(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: [\$openpgp:encrypt] a recipient has no encryption-capable key')
		}
		targets << picked[0].key
	}
	if targets.len == 0 {
		return mk_err(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: [\$openpgp:encrypt] no recipient')
	}
	mut inner := []u8{}
	if sw := similar_opt_get(opts, 'sign-with') {
		ring := pgp_ring_bytes(sw) or { return pgp_err_node(err) }
		sk := pgp_signer(ring, pgp_pass_of(opts)) or {
			if err is TableError {
				return terr_node(err)
			}
			return pgp_err_node(err)
		}
		inner = pgp_signed_message(sk, data, filename, hash) or { return pgp_err_node(err) }
	} else {
		inner = pgp_literal(data, filename)
	}
	packets := pgp_compress(compress, inner) or { return pgp_err_node(err) }
	session := pgp_rand(klen) or { return pgp_err_node(err) }
	// a v6 recipient key takes a v6 PKESK and a v2 SEIPD; v4 keys alone, a v3 and a v1 as gnupg reads
	v6 := targets.any(it.version == 6)
	mut out := []u8{}
	for k in targets {
		out << pgp_packet_bytes(1, pgp_pkesk(k, algo, session, if v6 { 6 } else { 3 }) or {
			return pgp_err_node(err)
		})
	}
	out << if v6 {
		pgp_seipd2(algo, session, packets) or { return pgp_err_node(err) }
	} else {
		pgp_seipd(algo, session, packets) or { return pgp_err_node(err) }
	}
	return pgp_answer(out, armor, 'message')
}

fn openpgp_sign(args []cx.Node) cx.Node {
	opts := if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) }
	if e := opts_refuse_unknown_named('[\$openpgp:sign]', openpgp_e_option, 'E_OPENPGP_OPTION',
		opts, ['detached', 'hash', 'armor', 'passphrase', 'filename'])
	{
		return e
	}
	data := crypto_arg_bytes(meta_unwrap(args[0])) or { return mk_err('cx-err:CXER0100', '[\$openpgp:sign] data must be bytes') }
	hash := pgp_opt_atom(opts, 'hash', ['sha256', 'sha384', 'sha512'], 'sha256') or {
		return pgp_opt_err('sign', 'hash: must be :sha256, :sha384 or :sha512')
	}
	armor := pgp_opt_bool(opts, 'armor', false) or { return pgp_opt_err('sign', 'armor: must be a bool') }
	detached := pgp_opt_bool(opts, 'detached', true) or { return pgp_opt_err('sign', 'detached: must be a bool') }
	ring := pgp_ring_bytes(args[1]) or { return pgp_err_node(err) }
	sk := pgp_signer(ring, pgp_pass_of(opts)) or {
		if err is TableError {
			return terr_node(err)
		}
		return pgp_err_node(err)
	}
	if detached {
		sig := pgp_make_sig(sk, data, hash, 0x00) or { return pgp_err_node(err) }
		return pgp_answer(pgp_packet_bytes(2, sig), armor, 'signature')
	}
	msg := pgp_signed_message(sk, data, '', hash) or { return pgp_err_node(err) }
	return pgp_answer(msg, armor, 'message')
}
