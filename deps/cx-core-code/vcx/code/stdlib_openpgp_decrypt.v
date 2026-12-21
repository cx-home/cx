module code

// ── cx-stdlib/openpgp: secret keys and decrypt (cx-core-code#158) ───────────
//
// openpgp.md §3.4: a secret key ring read (§5.5.3: plain, or S2K iterated and salted with the
// SHA-1 or two-octet check), the session key recovered from a public-key encrypted session key
// packet (§5.1: RSA EME-PKCS1-v1_5; ECDH Curve25519 per RFC 6637 §8 with the KDF and AES key
// unwrap of RFC 3394), the SEIPD packet decrypted in CFB and checked against its MDC (§5.13,
// §5.14) before any plaintext is answered, decompressed (ZIP, ZLIB), and its literal packet read.
// Every failure after the packets parse answers one code, CXER7703, one message: an error that
// tells them apart is a decryption oracle (crypto.md §3.8).
import cx
import crypto.aes
import crypto.sha1
import crypto.sha256
import crypto.sha512
import compress.deflate
import crypto.argon2
import crypto.hkdf
import math.big

const openpgp_e_no_key = 'cx-err:CXER7702'
const openpgp_e_decrypt = 'cx-err:CXER7703'
const openpgp_e_passphrase = 'cx-err:CXER7704'
const openpgp_decrypt_msg = 'E_OPENPGP_DECRYPT_FAILED: [\$openpgp:decrypt] the message does not decrypt with this key'
const openpgp_inflate_max = i64(1) << 30

// PgpSecret is one secret key of a ring: its public key and its secret parts.
struct PgpSecret {
	key    PgpKey
	rsa    RsaPrivate
	scalar []u8 // Ed25519 seed, or the X25519 secret (little-endian, as X25519 takes it)
}

fn pgp_sym_keylen(algo int) !int {
	return match algo {
		7 { 16 }
		8 { 24 }
		9 { 32 }
		else { return pgp_fail(openpgp_e_unsupported, 'symmetric algorithm ${algo} (AES-128, AES-192 and AES-256 are read)') }
	}
}

// pgp_cfb_decrypt is plain CFB with a zero or given IV (the SEIPD and secret-key form; §13.9's
// resynchronising variant is tag 9's, which is never read).
fn pgp_cfb_decrypt(key []u8, iv []u8, data []u8) []u8 {
	c := aes.new_cipher(key)
	mut fb := iv.clone()
	mut out := []u8{len: data.len}
	mut ks := []u8{len: 16}
	mut i := 0
	for i < data.len {
		c.encrypt(mut ks, fb)
		n := if data.len - i < 16 { data.len - i } else { 16 }
		for j in 0 .. n {
			out[i + j] = data[i + j] ^ ks[j]
		}
		if n == 16 {
			fb = data[i..i + 16].clone()
		}
		i += n
	}
	return out
}

fn pgp_cfb_encrypt(key []u8, iv []u8, data []u8) []u8 {
	c := aes.new_cipher(key)
	mut fb := iv.clone()
	mut out := []u8{len: data.len}
	mut ks := []u8{len: 16}
	mut i := 0
	for i < data.len {
		c.encrypt(mut ks, fb)
		n := if data.len - i < 16 { data.len - i } else { 16 }
		for j in 0 .. n {
			out[i + j] = data[i + j] ^ ks[j]
		}
		if n == 16 {
			fb = out[i..i + 16].clone()
		}
		i += n
	}
	return out
}

fn pgp_hash_by_id(h int, data []u8) ![]u8 {
	return match h {
		2 { sha1.sum(data) }
		8 { sha256.sum256(data) }
		9 { sha512.sum384(data) }
		10 { sha512.sum512(data) }
		else { return pgp_fail(openpgp_e_unsupported, 'S2K hash algorithm ${h}') }
	}
}

// pgp_s2k derives a key of `n` octets (§3.7.1): simple (0), salted (1), iterated and salted (3).
fn pgp_s2k(spec []u8, pass []u8, n int) !([]u8, int) {
	t := int(pgp_take(spec, 0, 1)![0])
	if t == 4 {
		// Argon2id (RFC 9580 §3.7.1.4): salt 16, passes t, parallelism p, memory 2^m KiB
		salt := pgp_take(spec, 1, 16)!
		f := pgp_take(spec, 17, 3)!
		passes := u32(f[0])
		par := f[1]
		em := int(f[2])
		if passes == 0 || par == 0 || em > 31 || (u64(1) << em) < 8 * u64(par) {
			return pgp_fail(openpgp_e_malformed, 'Argon2 S2K parameters out of range')
		}
		// a bound on the work a hostile message can ask for: memory up to 2^21 KiB (2 GiB, the
		// RFC's first recommended setting), passes up to 8 (openpgp.md §5)
		if em > 21 || passes > 8 {
			return pgp_fail(openpgp_e_unsupported, 'an Argon2 S2K asking for 2^${em} KiB and ${passes} passes (at most 2^21 KiB and 8 passes are read)')
		}
		k := argon2.id_key(pass, salt, passes, u32(1) << em, par, u32(n)) or {
			return pgp_fail(openpgp_e_malformed, 'Argon2 failed')
		}
		return k, 20
	}
	h := int(pgp_take(spec, 1, 1)![0])
	mut salt := []u8{}
	mut count := 0
	mut used := 2
	if t != 3 {
		return pgp_fail(openpgp_e_unsupported, 'S2K type ${t} (the iterated and salted S2K, type 3, and Argon2, type 4, are read)')
	}
	salt = pgp_take(spec, 2, 8)!
	c := int(pgp_take(spec, 10, 1)![0])
	count = (16 + (c & 15)) << ((c >> 4) + 6)
	used = 11
	mut out := []u8{}
	mut pre := 0
	for out.len < n {
		mut buf := []u8{len: pre}
		mut sp := salt.clone()
		sp << pass
		if t == 3 {
			total := if count < sp.len { sp.len } else { count }
			for buf.len - pre + sp.len <= total {
				buf << sp
			}
			rest := total - (buf.len - pre)
			buf << sp[0..rest]
		} else {
			buf << sp
		}
		out << pgp_hash_by_id(h, buf)!
		pre++
	}
	return out[0..n].clone(), used
}

// pgp_secret_of reads a secret key packet's secret parts (§5.5.3).
fn pgp_secret_of(body []u8, pass []u8, tag int) !PgpSecret {
	pubbody := pgp_public_body(body)!
	key := pgp_key_of(pubbody)!
	mut at := pubbody.len
	usage := int(pgp_take(body, at, 1)![0])
	at++
	v6 := key.version == 6
	if v6 && usage != 0 {
		// RFC 9580 §5.5.3: a v6 packet counts its S2K parameter fields
		at++
	}
	mut plain := []u8{}
	if usage == 0 && v6 {
		// a v6 key in clear carries no checksum
		plain = body[at..].clone()
	} else if usage == 0 {
		plain = body[at..].clone()
		if plain.len < 2 {
			return pgp_fail(openpgp_e_malformed, 'a secret key without its checksum')
		}
		sum := plain[plain.len - 2..]
		plain = plain[0..plain.len - 2].clone()
		mut s := 0
		for b in plain {
			s = (s + int(b)) & 0xFFFF
		}
		if [u8(s >> 8), u8(s)] != sum {
			return pgp_fail(openpgp_e_malformed, 'a secret key whose checksum does not match')
		}
	} else if usage == 254 || usage == 255 {
		if v6 && usage == 255 {
			return pgp_fail(openpgp_e_malformed, 'a version 6 secret key protected with MalleableCFB (255)')
		}
		sym := int(pgp_take(body, at, 1)![0])
		at++
		if v6 {
			// the S2K specifier's own length octet
			_ := pgp_take(body, at, 1)!
			at++
		}
		klen := pgp_sym_keylen(sym)!
		if pgp_take(body, at, 1)![0] == 4 {
			// RFC 9580 §3.7.2.1: Argon2 with a CFB-protected key is malformed
			return pgp_fail(openpgp_e_malformed, 'a secret key protected in CFB with the Argon2 S2K')
		}
		if pass.len == 0 {
			return terr(openpgp_e_passphrase, 'E_OPENPGP_BAD_PASSPHRASE: the secret key is protected and no passphrase was given')
		}
		k, used := pgp_s2k(pgp_take(body, at, body.len - at)!, pass, klen)!
		at += used
		iv := pgp_take(body, at, 16)!
		at += 16
		dec := pgp_cfb_decrypt(k, iv, pgp_take(body, at, body.len - at)!)
		if usage == 254 {
			if dec.len < 20 || sha1.sum(dec[0..dec.len - 20]) != dec[dec.len - 20..] {
				return terr(openpgp_e_passphrase, 'E_OPENPGP_BAD_PASSPHRASE: the passphrase does not unlock the secret key')
			}
			plain = dec[0..dec.len - 20].clone()
		} else {
			if dec.len < 2 {
				return terr(openpgp_e_passphrase, 'E_OPENPGP_BAD_PASSPHRASE: the passphrase does not unlock the secret key')
			}
			plain = dec[0..dec.len - 2].clone()
			mut s := 0
			for b in plain {
				s = (s + int(b)) & 0xFFFF
			}
			if [u8(s >> 8), u8(s)] != dec[dec.len - 2..] {
				return terr(openpgp_e_passphrase, 'E_OPENPGP_BAD_PASSPHRASE: the passphrase does not unlock the secret key')
			}
		}
	} else if usage == 253 {
		// AEAD (RFC 9580 §5.5.3): the KEK by HKDF from the S2K key, the public key packet the AD
		sym := int(pgp_take(body, at, 1)![0])
		aead := int(pgp_take(body, at + 1, 1)![0])
		at += 2
		if v6 {
			_ := pgp_take(body, at, 1)!
			at++
		}
		klen := pgp_sym_keylen(sym)!
		nlen := pgp_aead_nonce_len(aead)!
		if pass.len == 0 {
			return terr(openpgp_e_passphrase, 'E_OPENPGP_BAD_PASSPHRASE: the secret key is protected and no passphrase was given')
		}
		k, used := pgp_s2k(pgp_take(body, at, body.len - at)!, pass, klen)!
		at += used
		iv := pgp_take(body, at, nlen)!
		at += nlen
		info := [u8(0xC0 | tag), u8(key.version), u8(sym), u8(aead)]
		kek := hkdf.key(sha256.new, k, []u8{}, info.bytestr(), klen) or {
			return pgp_fail(openpgp_e_malformed, 'HKDF failed')
		}
		mut ad := [u8(0xC0 | tag)]
		ad << pubbody
		plain = pgp_aead_open(aead, kek, iv, ad, pgp_take(body, at, body.len - at)!) or {
			return terr(openpgp_e_passphrase, 'E_OPENPGP_BAD_PASSPHRASE: the passphrase does not unlock the secret key')
		}
	} else {
		return pgp_fail(openpgp_e_unsupported, 'secret-key protection ${usage}')
	}
	match key.algo {
		1, 2, 3 {
			d, a1 := pgp_mpi(plain, 0)!
			p, a2 := pgp_mpi(plain, a1)!
			q, a3 := pgp_mpi(plain, a2)!
			_, a4 := pgp_mpi(plain, a3)!
			pgp_exact(plain, a4)!
			return PgpSecret{
				key: key
				rsa: RsaPrivate{
					n:   big.integer_from_bytes(key.rsa_n)
					e:   big.integer_from_bytes(key.rsa_e)
					d:   big.integer_from_bytes(d)
					p:   big.integer_from_bytes(p)
					q:   big.integer_from_bytes(q)
					crt: false
				}
			}
		}
		22 {
			s, a1 := pgp_mpi(plain, 0)!
			pgp_exact(plain, a1)!
			return PgpSecret{
				key:    key
				scalar: pgp_left_pad(s, 32)
			}
		}
		25, 27 {
			// X25519 and Ed25519 (RFC 9580 §5.5.5.8, §5.5.5.10): the 32 native octets
			pgp_exact(plain, 32)!
			return PgpSecret{
				key:    key
				scalar: pgp_take(plain, 0, 32)!
			}
		}
		else {
			// ECDH Curve25519: the MPI is the X25519 secret in reverse octet order (RFC 6637
			// as gnupg and RFC 9580 §5.5.5.6 read it)
			s, a1 := pgp_mpi(plain, 0)!
			pgp_exact(plain, a1)!
			mut le := pgp_left_pad(s, 32)
			le.reverse_in_place()
			return PgpSecret{
				key:    key
				scalar: le
			}
		}
	}
}

// pgp_exact refuses secret key material with octets past its fields (RFC 9580 §5.5.3).
fn pgp_exact(plain []u8, end int) ! {
	if end != plain.len {
		return pgp_fail(openpgp_e_malformed, 'secret key material of ${plain.len} octets whose fields end at ${end}')
	}
}

// pgp_secrets reads the secret key packets of a ring (primary keys and subkeys) — every one, or
// with `only` the ones whose key id it names, so a key the operation does not use is never
// unlocked.
fn pgp_secrets(ring []u8, pass []u8, only [][]u8) ![]PgpSecret {
	mut out := []PgpSecret{}
	for p in pgp_packets(ring)! {
		if p.tag in [5, 7] {
			if only.len > 0 {
				k := pgp_key_of(pgp_public_body(p.body)!)!
				if !only.any(it == pgp_key_id(k)) {
					continue
				}
			}
			out << pgp_secret_of(p.body, pass, p.tag)!
		}
	}
	if out.len == 0 {
		return terr(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: the key ring holds no secret key')
	}
	return out
}

// pgp_aes_unwrap is RFC 3394's key unwrap.
fn pgp_aes_unwrap(kek []u8, wrapped []u8) ?[]u8 {
	if wrapped.len < 24 || wrapped.len % 8 != 0 {
		return none
	}
	n := wrapped.len / 8 - 1
	c := aes.new_cipher(kek)
	mut a := wrapped[0..8].clone()
	mut r := [][]u8{}
	for i in 0 .. n {
		r << wrapped[8 * (i + 1)..8 * (i + 2)].clone()
	}
	mut blk := []u8{len: 16}
	mut outb := []u8{len: 16}
	for j := 5; j >= 0; j-- {
		for i := n; i >= 1; i-- {
			t := u64(n * j + i)
			for x in 0 .. 8 {
				a[7 - x] ^= u8(t >> (8 * x))
			}
			for x in 0 .. 8 {
				blk[x] = a[x]
				blk[8 + x] = r[i - 1][x]
			}
			c.decrypt(mut outb, blk)
			a = outb[0..8].clone()
			r[i - 1] = outb[8..16].clone()
		}
	}
	for x in 0 .. 8 {
		if a[x] != 0xA6 {
			return none
		}
	}
	mut out := []u8{}
	for b in r {
		out << b
	}
	return out
}

struct PgpSession {
	algo int
	key  []u8
}

// pgp_session_from answers the session from a decrypted session-key block: algo, key, checksum.
fn pgp_session_from(m []u8) ?PgpSession {
	if m.len < 3 {
		return none
	}
	algo := int(m[0])
	klen := pgp_sym_keylen(algo) or { return none }
	if m.len < 1 + klen + 2 {
		return none
	}
	key := m[1..1 + klen].clone()
	mut s := 0
	for b in key {
		s = (s + int(b)) & 0xFFFF
	}
	if [u8(s >> 8), u8(s)] != m[1 + klen..1 + klen + 2] {
		return none
	}
	return PgpSession{
		algo: algo
		key:  key
	}
}

// PgpPkesk is a public-key encrypted session key packet read (RFC 9580 §5.1): its version, the
// key it names (a v3 key id; a v6 key version and fingerprint, none for an anonymous recipient),
// its algorithm and its algorithm-specific fields.
struct PgpPkesk {
	version int
	keyid   []u8
	fpr     []u8
	algo    int
	fields  []u8
}

fn pgp_pkesk_of(body []u8) !PgpPkesk {
	if body.len < 2 {
		return pgp_fail(openpgp_e_malformed, 'a public-key encrypted session key packet of ${body.len} octets')
	}
	match body[0] {
		3 {
			b := pgp_take(body, 0, 10)!
			return PgpPkesk{
				version: 3
				keyid:   b[1..9].clone()
				algo:    int(b[9])
				fields:  body[10..].clone()
			}
		}
		6 {
			n := int(body[1])
			if n !in [0, 21, 33] {
				return pgp_fail(openpgp_e_malformed, 'a v6 public-key encrypted session key naming a key in ${n} octets (0, 21 or 33)')
			}
			mut fpr := []u8{}
			if n > 0 {
				f := pgp_take(body, 2, n)!
				fpr = f[1..].clone()
			}
			algo := int(pgp_take(body, 2 + n, 1)![0])
			return PgpPkesk{
				version: 6
				fpr:     fpr
				algo:    algo
				fields:  body[3 + n..].clone()
			}
		}
		else {
			return pgp_fail(openpgp_e_unsupported, 'a version ${body[0]} public-key encrypted session key packet')
		}
	}
}

// pgp_pkesk_names reports whether a PKESK names `k` (an anonymous v6 recipient names every key).
fn pgp_pkesk_names(pk PgpPkesk, k PgpKey) bool {
	if pk.version == 3 {
		return pk.keyid == pgp_key_id(k)
	}
	return pk.fpr.len == 0 || pk.fpr == k.fpr
}

// pgp_x25519_kek is the AES-128 key-wrap key of an X25519 session key (RFC 9580 §5.1.6).
fn pgp_x25519_kek(eph []u8, recipient []u8, zshared []u8) ?[]u8 {
	mut ikm := eph.clone()
	ikm << recipient
	ikm << zshared
	return hkdf.key(sha256.new, ikm, []u8{}, 'OpenPGP X25519', 16) or { return none }
}

// pgp_open_session tries a PKESK with secret `sk`: the session (algo, key), or none. `v2_sym` is the
// v2 SEIPD's cipher (a v6 PKESK carries none of its own).
fn pgp_open_session(pk PgpPkesk, sk PgpSecret, v2_sym int) ?PgpSession {
	f := pk.fields
	v6 := pk.version == 6
	match pk.algo {
		1, 2 {
			if sk.key.algo !in [1, 2] {
				return none
			}
			ct, _ := pgp_mpi(f, 0) or { return none }
			k := (sk.rsa.n.bit_len() + 7) / 8
			wants := if v6 {
				[(pgp_sym_keylen(v2_sym) or { return none }) + 2]
			} else {
				[35, 27, 19]
			}
			for want in wants {
				m := crypto_rsa_open(sk.rsa, pgp_left_pad(ct, k), 'pkcs1-v1_5', '', '', []u8{},
					want) or { continue }
				r := if v6 { pgp_session_v6(v2_sym, m) } else { pgp_session_from(m) }
				if x := r {
					return x
				}
			}
			return none
		}
		25 {
			if sk.key.algo != 25 || f.len < 33 {
				return none
			}
			eph := f[0..32]
			n := int(f[32])
			if 33 + n > f.len || n < 1 {
				return none
			}
			mut rest := f[33..33 + n].clone()
			mut algo := v2_sym
			if !v6 {
				algo = int(rest[0])
				rest = rest[1..].clone()
			}
			zshared := x25519_scalar_mult(sk.scalar, eph)
			kek := pgp_x25519_kek(eph, sk.key.point, zshared) or { return none }
			key := pgp_aes_unwrap(kek, rest) or { return none }
			klen := pgp_sym_keylen(algo) or { return none }
			if key.len != klen {
				return none
			}
			return PgpSession{
				algo: algo
				key:  key
			}
		}
		18 {
			if sk.key.algo != 18 {
				return none
			}
			eph, at := pgp_mpi(f, 0) or { return none }
			if eph.len != 33 || eph[0] != 0x40 || at >= f.len {
				return none
			}
			wl := int(f[at])
			if at + 1 + wl > f.len {
				return none
			}
			wrapped := f[at + 1..at + 1 + wl].clone()
			zshared := x25519_scalar_mult(sk.scalar, eph[1..])
			kdf := sk.key.kdf
			if kdf.len != 3 || kdf[0] != 1 || int(kdf[1]) !in [8, 9, 10] {
				return none
			}
			kek_len := pgp_sym_keylen(int(kdf[2])) or { return none }
			mut param := [u8(openpgp_oid_cv25519.len)]
			param << openpgp_oid_cv25519
			param << u8(18)
			param << [u8(3), kdf[0], kdf[1], kdf[2]]
			param << 'Anonymous Sender    '.bytes()
			param << sk.key.fpr
			mut z := [u8(0), 0, 0, 1]
			z << zshared
			z << param
			digest := pgp_hash_by_id(int(kdf[1]), z) or { return none }
			m := pgp_aes_unwrap(digest[0..kek_len], wrapped) or { return none }
			pad := int(m[m.len - 1])
			if pad < 1 || pad > 8 || pad > m.len {
				return none
			}
			for x in m[m.len - pad..] {
				if int(x) != pad {
					return none
				}
			}
			if v6 {
				return pgp_session_v6(v2_sym, m[0..m.len - pad])
			}
			return pgp_session_from(m[0..m.len - pad])
		}
		else {
			return none
		}
	}
}

// pgp_session_v6 reads a v6 PKESK's session block: the key and its checksum, the cipher the SEIPD's.
fn pgp_session_v6(sym int, m []u8) ?PgpSession {
	klen := pgp_sym_keylen(sym) or { return none }
	if m.len != klen + 2 {
		return none
	}
	key := m[0..klen].clone()
	mut s := 0
	for b in key {
		s = (s + int(b)) & 0xFFFF
	}
	if [u8(s >> 8), u8(s)] != m[klen..] {
		return none
	}
	return PgpSession{
		algo: sym
		key:  key
	}
}

// pgp_seipd2_open decrypts a version 2 SEIPD body (RFC 9580 §5.13.2): every chunk's tag and the
// final tag checked before the plaintext is answered; none on any failure.
fn pgp_seipd2_open(body []u8, key []u8) ?[]u8 {
	if body.len < 4 + 32 + 16 || body[0] != 2 {
		return none
	}
	sym := int(body[1])
	aead := int(body[2])
	c := int(body[3])
	if c > 16 {
		return none
	}
	klen := pgp_sym_keylen(sym) or { return none }
	nlen := pgp_aead_nonce_len(aead) or { return none }
	if key.len != klen {
		return none
	}
	salt := body[4..36]
	info := [u8(0xD2), 2, u8(sym), u8(aead), u8(c)]
	okm := hkdf.key(sha256.new, key, salt, info.bytestr(), klen + nlen - 8) or { return none }
	mkey := okm[0..klen]
	iv := okm[klen..]
	data := body[36..body.len - 16]
	final_tag := body[body.len - 16..]
	if data.len < 16 {
		// one or more chunks (RFC 9580 §5.13.2)
		return none
	}
	chunk := 1 << (c + 6)
	mut out := []u8{}
	mut idx := u64(0)
	mut at := 0
	for at < data.len {
		n := if data.len - at < chunk + 16 { data.len - at } else { chunk + 16 }
		if n < 16 {
			return none
		}
		mut nonce := iv.clone()
		for x in 0 .. 8 {
			nonce << u8(idx >> (56 - 8 * x))
		}
		p := pgp_aead_open(aead, mkey, nonce, info, data[at..at + n]) or { return none }
		out << p
		at += n
		idx++
	}
	mut nonce := iv.clone()
	for x in 0 .. 8 {
		nonce << u8(idx >> (56 - 8 * x))
	}
	mut ad := info.clone()
	total := u64(out.len)
	for x in 0 .. 8 {
		ad << u8(total >> (56 - 8 * x))
	}
	mut ft := []u8{}
	ft << final_tag
	_ := pgp_aead_open(aead, mkey, nonce, ad, ft) or { return none }
	return out
}

// pgp_skesk_check refuses a symmetric-key encrypted session key whose version, cipher, AEAD mode
// or S2K type this module does not read (openpgp.md §4: CXER7701, named).
fn pgp_skesk_check(body []u8) ! {
	v := int(pgp_take(body, 0, 1)![0])
	match v {
		4 {
			_ := pgp_sym_keylen(int(pgp_take(body, 1, 1)![0]))!
			t := int(pgp_take(body, 2, 1)![0])
			if t !in [3, 4] {
				return pgp_fail(openpgp_e_unsupported, 'S2K type ${t} (the iterated and salted S2K, type 3, and Argon2, type 4, are read)')
			}
		}
		6 {
			h := pgp_take(body, 0, 6)!
			_ := pgp_sym_keylen(int(h[2]))!
			_ := pgp_aead_nonce_len(int(h[3]))!
			t := int(h[5])
			if t !in [3, 4] {
				return pgp_fail(openpgp_e_unsupported, 'S2K type ${t} (the iterated and salted S2K, type 3, and Argon2, type 4, are read)')
			}
		}
		else {
			return pgp_fail(openpgp_e_unsupported, 'a version ${v} symmetric-key encrypted session key packet')
		}
	}
}

// pgp_skesk_session answers the session a symmetric-key encrypted session key packet (§5.3) yields
// under a passphrase, with the following SEIPD's version; none when it does not.
fn pgp_skesk_session(body []u8, pass []u8) ?PgpSession {
	if body.len < 2 {
		return none
	}
	if body[0] == 4 {
		sym := int(body[1])
		klen := pgp_sym_keylen(sym) or { return none }
		k, used := pgp_s2k(body[2..], pass, klen) or { return none }
		rest := body[2 + used..]
		if rest.len == 0 {
			return PgpSession{
				algo: sym
				key:  k
			}
		}
		dec := pgp_cfb_decrypt(k, []u8{len: 16}, rest)
		algo := int(dec[0])
		ks := pgp_sym_keylen(algo) or { return none }
		if dec.len != 1 + ks {
			return none
		}
		return PgpSession{
			algo: algo
			key:  dec[1..].clone()
		}
	}
	if body[0] == 6 {
		if body.len < 5 {
			return none
		}
		sym := int(body[2])
		aead := int(body[3])
		sl := int(body[4])
		klen := pgp_sym_keylen(sym) or { return none }
		nlen := pgp_aead_nonce_len(aead) or { return none }
		if 5 + sl + nlen > body.len {
			return none
		}
		k, _ := pgp_s2k(body[5..5 + sl], pass, klen) or { return none }
		iv := body[5 + sl..5 + sl + nlen]
		info := [u8(0xC3), 6, u8(sym), u8(aead)]
		kek := hkdf.key(sha256.new, k, []u8{}, info.bytestr(), klen) or { return none }
		key := pgp_aead_open(aead, kek, iv, info, body[5 + sl + nlen..]) or { return none }
		if key.len != klen {
			return none
		}
		return PgpSession{
			algo: sym
			key:  key
		}
	}
	return none
}

// pgp_seipd_open decrypts a version 1 SEIPD body and checks its MDC; none on any failure.
fn pgp_seipd_open(body []u8, algo int, key []u8) ?[]u8 {
	if body.len < 1 + 18 + 22 || body[0] != 1 {
		return none
	}
	_ := pgp_sym_keylen(algo) or { return none }
	dec := pgp_cfb_decrypt(key, []u8{len: 16}, body[1..])
	if dec[14] != dec[16] || dec[15] != dec[17] {
		return none
	}
	if dec.len < 18 + 22 || dec[dec.len - 22] != 0xD3 || dec[dec.len - 21] != 0x14 {
		return none
	}
	if sha1.sum(dec[0..dec.len - 20]) != dec[dec.len - 20..] {
		return none
	}
	return dec[18..dec.len - 22].clone()
}

fn pgp_inflate(algo int, data []u8, max i64) ![]u8 {
	raw := match algo {
		0 { return data }
		1 { data }
		2 {
			if data.len < 2 {
				return pgp_fail(openpgp_e_malformed, 'a ZLIB packet without its header')
			}
			data[2..]
		}
		else { return pgp_fail(openpgp_e_unsupported, 'compression algorithm ${algo} (none, ZIP and ZLIB are read)') }
	}
	mut inf := xlsx_inflater_new(xlsx_slice_source(raw))
	mut out := []u8{}
	mut buf := []u8{len: 65536}
	for {
		n := inf.read(mut buf) or { return pgp_fail(openpgp_e_malformed, 'a compressed packet does not inflate') }
		if n == 0 {
			break
		}
		if i64(out.len + n) > max {
			return pgp_fail(openpgp_e_malformed, if max == openpgp_inflate_max {
				'a compressed packet inflates past 1 GiB'
			} else {
				'a compressed packet inflates past max-bytes (${max} octets with its packet framing)'
			})
		}
		out << buf[0..n]
	}
	return out
}

// PgpLiteral is a message's literal data and the signatures around it.
struct PgpLiteral {
	data     []u8
	filename string
	text     bool
	sigs     []PgpSig
}

// pgp_message reads a decrypted packet sequence: compressed packets opened, a literal packet,
// one-pass signatures and their signatures.
fn pgp_message(data []u8) !PgpLiteral {
	return pgp_message_at(data, 0, openpgp_inflate_max)
}

// pgp_message_bounded reads a decrypted message whose literal data stays within `max` octets, and
// whose every inflation stays within `max` and 64 KiB of packet framing (`decrypt`'s `max-bytes:`,
// openpgp.md §3.4).
fn pgp_message_bounded(data []u8, max i64) !PgpLiteral {
	// an inflation answers packets, not only the literal data: its framing and the signatures
	// around the data get 64 KiB beyond the bound, never past the module's own 1 GiB
	framed := if max > openpgp_inflate_max - 65536 { openpgp_inflate_max } else { max + 65536 }
	lit := pgp_message_at(data, 0, framed)!
	if i64(lit.data.len) > max {
		return pgp_fail(openpgp_e_malformed, 'the literal data passes max-bytes: ${max}')
	}
	return lit
}

// pgp_message_at reads a message at compression depth `depth` (at most 8 nested packets).
fn pgp_message_at(data []u8, depth int, max i64) !PgpLiteral {
	if depth > 8 {
		return pgp_fail(openpgp_e_malformed, 'compressed packets nested more than 8 deep')
	}
	mut lit := PgpLiteral{}
	mut found := false
	mut sigs := []PgpSig{}
	for p in pgp_packets(data)! {
		match p.tag {
			8 {
				if p.body.len < 1 {
					return pgp_fail(openpgp_e_malformed, 'an empty compressed packet')
				}
				inner := pgp_message_at(pgp_inflate(int(p.body[0]), p.body[1..], max)!, depth + 1,
					max)!
				lit = inner
				found = true
				sigs << inner.sigs
			}
			11 {
				b := p.body
				if b.len < 6 {
					return pgp_fail(openpgp_e_malformed, 'a literal packet of ${b.len} octets')
				}
				fl := int(b[1])
				name := pgp_take(b, 2, fl)!.bytestr()
				lit = PgpLiteral{
					data:     pgp_take(b, 2 + fl + 4, b.len - 2 - fl - 4)!
					filename: name
					text:     b[0] in [u8(`t`), `u`]
				}
				found = true
			}
			4 {}
			2 {
				sigs << pgp_sig_of(p.body)!
			}
			10, 12, 21 {}
			else {
				if p.tag >= 60 {
					continue
				}
				return pgp_fail(openpgp_e_unsupported, 'packet tag ${p.tag} inside a message (openpgp.md §4)')
			}
		}
	}
	if !found {
		return pgp_fail(openpgp_e_malformed, 'a message without its literal data')
	}
	return PgpLiteral{
		...lit
		sigs: sigs
	}
}

fn pgp_pass_of(opts cx.Node) []u8 {
	v := similar_opt_get(opts, 'passphrase') or { return []u8{} }
	return crypto_arg_key_bytes(meta_unwrap(v)) or { []u8{} }
}

// pgp_max_bytes reads `decrypt`'s `max-bytes:` — the plaintext bound, at most the module's own
// 1 GiB (openpgp.md §3.4, §5); none on a value that is not an int in that range.
fn pgp_max_bytes(opts cx.Node) ?i64 {
	v := similar_opt_get(opts, 'max-bytes') or { return openpgp_inflate_max }
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .int_type {
		n := m.scalar_value().int_value()
		if n >= 1 && n <= openpgp_inflate_max {
			return n
		}
	}
	return none
}

fn openpgp_decrypt(args []cx.Node) cx.Node {
	opts := if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) }
	if e := opts_refuse_unknown_named('[\$openpgp:decrypt]', 'cx-err:CXER7705', 'E_OPENPGP_OPTION',
		opts, ['passphrase', 'verify-with', 'max-bytes'])
	{
		return e
	}
	max := pgp_max_bytes(opts) or {
		return pgp_opt_err('decrypt', 'max-bytes: must be an int from 1 to 1073741824')
	}
	msg := pgp_sig_bytes(args[0]) or { return pgp_err_node(err) }
	packets := pgp_packets(msg) or { return pgp_err_node(err) }
	seipd := packets.filter(it.tag == 18)
	if packets.any(it.tag == 9) || seipd.len != 1 || seipd[0].body.len < 1 {
		return mk_err(openpgp_e_decrypt, openpgp_decrypt_msg)
	}
	sv := int(seipd[0].body[0])
	if sv !in [1, 2] {
		return pgp_fail_node(openpgp_e_unsupported, 'a version ${sv} SEIPD packet')
	}
	v2_sym := if sv == 2 && seipd[0].body.len > 1 { int(seipd[0].body[1]) } else { 0 }
	if sv == 2 {
		// the v2 SEIPD's cipher and AEAD mode are in clear: one this module does not read is
		// named, not hidden in the decryption failure (openpgp.md §4)
		hdr := pgp_take(seipd[0].body, 0, 4) or { return pgp_err_node(err) }
		_ := pgp_sym_keylen(int(hdr[1])) or { return pgp_err_node(err) }
		_ := pgp_aead_nonce_len(int(hdr[2])) or { return pgp_err_node(err) }
	}
	mut session := PgpSession{}
	mut opened := false
	if is_null_cell(args[1]) {
		// a message encrypted to a passphrase (SKESK, RFC 9580 §5.3)
		pass := pgp_pass_of(opts)
		if pass.len == 0 {
			return terr_node(terr(openpgp_e_passphrase, 'E_OPENPGP_BAD_PASSPHRASE: [\$openpgp:decrypt] a message for a passphrase needs passphrase:'))
		}
		skesks := packets.filter(it.tag == 3)
		if skesks.len == 0 {
			return mk_err(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: [\$openpgp:decrypt] no secret key given and the message is for no passphrase')
		}
		for p in skesks {
			if (p.body.len > 0 && int(p.body[0]) == 4) != (sv == 1) {
				continue
			}
			pgp_skesk_check(p.body) or { return pgp_err_node(err) }
			if r := pgp_skesk_session(p.body, pass) {
				session = r
				opened = true
				break
			}
		}
	} else {
		ring := pgp_ring_bytes(args[1]) or { return pgp_err_node(err) }
		mut pkesks := []PgpPkesk{}
		for p in packets {
			if p.tag == 1 {
				pkesks << pgp_pkesk_of(p.body) or { return pgp_err_node(err) }
			}
		}
		if pkesks.len == 0 {
			return mk_err(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: [\$openpgp:decrypt] the message is for no public key')
		}
		// the keys of the ring the message names, unlocked only if named
		mut named := [][]u8{}
		for rk in pgp_ring(ring) or { return pgp_err_node(err) } {
			mut ks := [rk.key]
			ks << rk.subs.map(it.key)
			for k in ks {
				if pkesks.any(pgp_pkesk_names(it, k)) {
					named << pgp_key_id(k)
				}
			}
		}
		recipients := pkesks.map(if it.version == 3 { pgp_hex(it.keyid) } else if it.fpr.len > 0 { pgp_hex(it.fpr) } else { 'an anonymous recipient' })
		if named.len == 0 {
			return mk_err(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: [\$openpgp:decrypt] the message is for ${recipients.join(', ')}, none of which the key ring holds')
		}
		secrets := pgp_secrets(ring, pgp_pass_of(opts), named) or {
			if err is TableError {
				if err.ecode == openpgp_e_no_key {
					return mk_err(openpgp_e_no_key, 'E_OPENPGP_NO_KEY: [\$openpgp:decrypt] the message is for ${recipients.join(', ')}, none of which the key ring holds as a secret key')
				}
				return terr_node(err)
			}
			return pgp_err_node(err)
		}
		for pk in pkesks {
			// a v3 PKESK goes with a v1 SEIPD, a v6 with a v2 (RFC 9580 §5.1)
			if (pk.version == 3) != (sv == 1) {
				continue
			}
			for sk in secrets {
				if !pgp_pkesk_names(pk, sk.key) {
					continue
				}
				if r := pgp_open_session(pk, sk, v2_sym) {
					session = r
					opened = true
					break
				}
			}
			if opened {
				break
			}
		}
	}
	if !opened {
		return mk_err(openpgp_e_decrypt, openpgp_decrypt_msg)
	}
	plain := if sv == 1 {
		pgp_seipd_open(seipd[0].body, session.algo, session.key) or {
			return mk_err(openpgp_e_decrypt, openpgp_decrypt_msg)
		}
	} else {
		pgp_seipd2_open(seipd[0].body, session.key) or {
			return mk_err(openpgp_e_decrypt, openpgp_decrypt_msg)
		}
	}
	// the MDC has verified the plaintext: a packet in it that does not read is the message's own
	// defect, answered by its code (no oracle is left to protect)
	lit := pgp_message_bounded(plain, max) or { return pgp_err_node(err) }
	mut results := []cx.Node{}
	if lit.sigs.len > 0 {
		keys := if vw := similar_opt_get(opts, 'verify-with') {
			pgp_candidate_keys(vw) or { return pgp_err_node(err) }
		} else {
			[]PgpKey{}
		}
		checking := if _ := similar_opt_get(opts, 'verify-with') { true } else { false }
		for sig in lit.sigs {
			input := if sig.stype == 0x01 { pgp_canonical_text(lit.data) } else { lit.data }
			r := pgp_sig_result(sig, keys, input)
			if checking && render_node(similar_opt_get(r, 'verified') or { cx.mk_bool(false) }) != 'true' {
				return mk_err(openpgp_e_bad_signature, 'E_OPENPGP_BAD_SIGNATURE: [\$openpgp:decrypt] a signature in the message does not verify with the keys of verify-with')
			}
			results << r
		}
	}
	return map_native_rebuild([
		pgp_ent('data', crypto_bytes_node(lit.data)),
		pgp_ent('filename', cx.mk_string(lit.filename)),
		pgp_ent('signatures', fp_mk_seq(results)),
	])
}

// pgp_sig_result is one inline signature's result: verify's map, or {verified: false, key-id:}.
fn pgp_sig_result(sig PgpSig, keys []PgpKey, input []u8) cx.Node {
	issuer := pgp_sig_issuer(sig)
	if sig.stype !in [0x00, 0x01] {
		return map_native_rebuild([
			pgp_ent('verified', cx.mk_bool(false)),
			pgp_ent('key-id', cx.mk_string(pgp_hex(issuer))),
		])
	}
	for k in keys {
		if issuer.len == 8 && issuer != pgp_key_id(k) {
			continue
		}
		if !pgp_expired_at(k, sig) && (pgp_verify(k, sig, input) or { false }) {
			return pgp_verified_map(k, sig)
		}
	}
	return map_native_rebuild([
		pgp_ent('verified', cx.mk_bool(false)),
		pgp_ent('key-id', cx.mk_string(pgp_hex(issuer))),
	])
}

// pgp_sig_issuer answers the issuer key id: the fingerprint's low 64 bits, or the key id subpacket.
fn pgp_sig_issuer(sig PgpSig) []u8 {
	if f := pgp_sub(sig, 33) {
		if f.len == 21 {
			return f[13..].clone()
		}
		if f.len == 33 {
			return f[1..9].clone()
		}
	}
	if k := pgp_sub(sig, 16) {
		return k
	}
	for sp in pgp_subpackets(sig.sub_u) or { []PgpSub{} } {
		if sp.t == 16 {
			return sp.b.clone()
		}
	}
	return []u8{}
}
