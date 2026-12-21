module cxnet

import crypto.rand
import encoding.base64
import json

// webpush_notd_wasm32_emcc.v — the Web Push message layer (cx-platform-xap#21):
// RFC 8291 message encryption (ECDH P-256 + HKDF-SHA-256 + the aes128gcm
// content coding of RFC 8188), RFC 8292 VAPID (an ES256 JWT and the sender's
// public key in one `Authorization: vapid` value), and the P-256 keys both
// need. The curve, HMAC and AES-GCM arithmetic is mbedtls' (the fork's
// thirdparty build, linked through net.mbedtls); the ECP/MPI declarations are
// this module's own (sftp_test_server_notd_wasm32_emcc.v). xap's push verbs
// call these (xap.md §26); the delivery itself (RFC 8030) is the caller's POST.

#include <mbedtls/gcm.h>

@[typedef]
struct C.mbedtls_gcm_context {}

fn C.mbedtls_gcm_init(&C.mbedtls_gcm_context)
fn C.mbedtls_gcm_free(&C.mbedtls_gcm_context)
fn C.mbedtls_gcm_setkey(&C.mbedtls_gcm_context, int, &u8, u32) int
fn C.mbedtls_gcm_crypt_and_tag(&C.mbedtls_gcm_context, int, usize, &u8, usize, &u8, usize, &u8, &u8, usize, &u8) int
fn C.mbedtls_gcm_auth_decrypt(&C.mbedtls_gcm_context, usize, &u8, usize, &u8, usize, &u8, usize, &u8, &u8) int
fn C.mbedtls_ecp_keypair_init(&C.mbedtls_ecp_keypair)
fn C.mbedtls_ecp_keypair_free(&C.mbedtls_ecp_keypair)
fn C.mbedtls_ecp_read_key(int, &C.mbedtls_ecp_keypair, &u8, usize) int
fn C.mbedtls_ecp_keypair_calc_public(&C.mbedtls_ecp_keypair, voidptr, voidptr) int
fn C.mbedtls_ecp_write_public_key(&C.mbedtls_ecp_keypair, int, &usize, &u8, usize) int

const wp_cipher_id_aes = 2 // MBEDTLS_CIPHER_ID_AES

const wp_gcm_encrypt = 1 // MBEDTLS_GCM_ENCRYPT

const wp_pf_uncompressed = 0 // MBEDTLS_ECP_PF_UNCOMPRESSED

// WebPushKey is a P-256 key: `d` the 32-byte private scalar (empty for a
// public-only key), `q` the 65-byte uncompressed point 0x04 ‖ x ‖ y.
pub struct WebPushKey {
pub:
	d []u8
	q []u8
}

fn wp_rng(_ voidptr, buf &u8, n usize) int {
	b := rand.bytes(int(n)) or { return -1 }
	unsafe { vmemcpy(buf, b.data, int(n)) }
	return 0
}

fn wp_hmac(key []u8, data []u8) []u8 {
	mut out := []u8{len: 32}
	C.mbedtls_md_hmac(C.mbedtls_md_info_from_type(sftpt_md_sha256), key.data, usize(key.len),
		data.data, usize(data.len), out.data)
	return out
}

// wp_hkdf is RFC 5869 HKDF-SHA-256 for an output of at most one block (32
// bytes), which is every length RFC 8291 asks for.
fn wp_hkdf(salt []u8, ikm []u8, info []u8, n int) []u8 {
	prk := wp_hmac(salt, ikm)
	mut t := info.clone()
	t << u8(1)
	return wp_hmac(prk, t)[..n].clone()
}

// webpush_keypair answers a fresh P-256 key (the sender's per-message key, or
// a VAPID key).
pub fn webpush_keypair() !WebPushKey {
	mut grp := C.mbedtls_ecp_group{}
	mut d := C.mbedtls_mpi{}
	mut q := C.mbedtls_ecp_point{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_mpi_init(&d)
	C.mbedtls_ecp_point_init(&q)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_mpi_free(&d)
		C.mbedtls_ecp_point_free(&q)
	}
	if C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1) != 0 {
		return error('P-256 group load failed')
	}
	if C.mbedtls_ecp_gen_keypair(&grp, &d, &q, wp_rng, unsafe { nil }) != 0 {
		return error('P-256 key generation failed')
	}
	mut db := []u8{len: 32}
	C.mbedtls_mpi_write_binary(&d, db.data, 32)
	mut qb := []u8{len: 65}
	mut olen := usize(0)
	C.mbedtls_ecp_point_write_binary(&grp, &q, wp_pf_uncompressed, &olen, qb.data, 65)
	return WebPushKey{
		d: db
		q: qb
	}
}

// webpush_public_of answers the uncompressed public point of the private
// scalar `d` (32 bytes), refusing a scalar outside [1, n-1].
pub fn webpush_public_of(d []u8) ![]u8 {
	if d.len != 32 {
		return error('a P-256 private key is 32 bytes (got ${d.len})')
	}
	mut kp := C.mbedtls_ecp_keypair{}
	C.mbedtls_ecp_keypair_init(&kp)
	defer {
		C.mbedtls_ecp_keypair_free(&kp)
	}
	if C.mbedtls_ecp_read_key(sftpt_secp256r1, &kp, d.data, 32) != 0
		|| C.mbedtls_ecp_keypair_calc_public(&kp, wp_rng, unsafe { nil }) != 0 {
		return error('the P-256 private key is not a scalar in [1, n-1]')
	}
	mut qb := []u8{len: 65}
	mut olen := usize(0)
	C.mbedtls_ecp_write_public_key(&kp, wp_pf_uncompressed, &olen, qb.data, 65)
	return qb
}

// wp_ecdh answers the x-coordinate of d·peer (RFC 8291's ecdh_secret),
// refusing a peer point that is not on the curve.
fn wp_ecdh(d []u8, peer []u8) ![]u8 {
	if peer.len != 65 || peer[0] != 0x04 {
		return error('a P-256 public key is the 65-byte uncompressed point (0x04 ‖ x ‖ y), got ${peer.len} bytes')
	}
	mut grp := C.mbedtls_ecp_group{}
	mut m := C.mbedtls_mpi{}
	mut z := C.mbedtls_mpi{}
	mut q := C.mbedtls_ecp_point{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_mpi_init(&m)
	C.mbedtls_mpi_init(&z)
	C.mbedtls_ecp_point_init(&q)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_mpi_free(&m)
		C.mbedtls_mpi_free(&z)
		C.mbedtls_ecp_point_free(&q)
	}
	C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1)
	if C.mbedtls_ecp_point_read_binary(&grp, &q, peer.data, 65) != 0
		|| C.mbedtls_ecp_check_pubkey(&grp, &q) != 0 {
		return error('the P-256 public key is not a point on the curve')
	}
	C.mbedtls_mpi_read_binary(&m, d.data, usize(d.len))
	if C.mbedtls_ecdh_compute_shared(&grp, &z, &q, &m, wp_rng, unsafe { nil }) != 0 {
		return error('ECDH on P-256 failed')
	}
	mut zb := []u8{len: 32}
	C.mbedtls_mpi_write_binary(&z, zb.data, 32)
	return zb
}

// wp_keys derives RFC 8291 §3.3-§3.4's content-encryption key and nonce.
fn wp_keys(ecdh_secret []u8, auth []u8, ua_public []u8, as_public []u8, salt []u8) ([]u8, []u8) {
	mut key_info := 'WebPush: info'.bytes()
	key_info << u8(0)
	key_info << ua_public
	key_info << as_public
	ikm := wp_hkdf(auth, ecdh_secret, key_info, 32)
	mut cek_info := 'Content-Encoding: aes128gcm'.bytes()
	cek_info << u8(0)
	mut nonce_info := 'Content-Encoding: nonce'.bytes()
	nonce_info << u8(0)
	return wp_hkdf(salt, ikm, cek_info, 16), wp_hkdf(salt, ikm, nonce_info, 12)
}

// webpush_encrypt is RFC 8291 §3-§4: one aes128gcm record (RFC 8188) holding
// `payload` and its 0x02 delimiter, under a key the sender's P-256 key
// `sender` (empty `d` = a fresh one, as RFC 8291 §4 requires per message) and
// the subscription's `ua_public` / `auth` agree, with the 16-byte `salt`
// (empty = fresh). The body is salt ‖ rs ‖ idlen=65 ‖ the sender's public
// point ‖ ciphertext ‖ tag. A payload that does not fit one record of `rs`
// bytes is refused: a push service may refuse more than 4096 bytes (RFC 8030
// §7.2), and RFC 8291 §4 sends exactly one record.
pub fn webpush_encrypt(ua_public []u8, auth []u8, payload []u8, sender WebPushKey, salt_in []u8, rs u32) ![]u8 {
	if auth.len != 16 {
		return error('the subscription auth secret is 16 bytes (got ${auth.len})')
	}
	if rs < 18 {
		return error('record size ${rs} is below the 18 bytes one record needs')
	}
	if u64(payload.len) + 17 > u64(rs) {
		return error('a ${payload.len}-byte payload does not fit one ${rs}-byte record (at most ${rs - 17} bytes)')
	}
	key := if sender.d.len == 0 { webpush_keypair()! } else { sender }
	as_public := if key.q.len == 65 { key.q } else { webpush_public_of(key.d)! }
	salt := if salt_in.len == 0 { rand.bytes(16)! } else { salt_in }
	if salt.len != 16 {
		return error('the salt is 16 bytes (got ${salt.len})')
	}
	secret := wp_ecdh(key.d, ua_public)!
	cek, nonce := wp_keys(secret, auth, ua_public, as_public, salt)
	mut plain := payload.clone()
	plain << u8(2)
	mut ct := []u8{len: plain.len}
	mut tag := []u8{len: 16}
	mut g := C.mbedtls_gcm_context{}
	C.mbedtls_gcm_init(&g)
	defer {
		C.mbedtls_gcm_free(&g)
	}
	C.mbedtls_gcm_setkey(&g, wp_cipher_id_aes, cek.data, 128)
	if C.mbedtls_gcm_crypt_and_tag(&g, wp_gcm_encrypt, usize(plain.len), nonce.data, 12, unsafe { nil },
		0, plain.data, ct.data, 16, tag.data) != 0 {
		return error('AES-128-GCM failed')
	}
	mut out := salt.clone()
	out << [u8(rs >> 24), u8(rs >> 16), u8(rs >> 8), u8(rs)]
	out << u8(65)
	out << as_public
	out << ct
	out << tag
	return out
}

// webpush_decrypt is the user agent's half of RFC 8291 (one record): the
// receiving side of a test, and a check that a body round-trips.
pub fn webpush_decrypt(ua_private []u8, ua_public []u8, auth []u8, body []u8) ![]u8 {
	if body.len < 21 + 65 + 17 || body[20] != 65 {
		return error('not an RFC 8291 aes128gcm body (header salt ‖ rs ‖ idlen=65 ‖ key)')
	}
	salt := body[..16]
	as_public := body[21..86]
	rest := body[86..]
	secret := wp_ecdh(ua_private, as_public)!
	cek, nonce := wp_keys(secret, auth, ua_public, as_public, salt)
	ct := rest[..rest.len - 16]
	tag := rest[rest.len - 16..]
	mut plain := []u8{len: ct.len}
	mut g := C.mbedtls_gcm_context{}
	C.mbedtls_gcm_init(&g)
	defer {
		C.mbedtls_gcm_free(&g)
	}
	C.mbedtls_gcm_setkey(&g, wp_cipher_id_aes, cek.data, 128)
	if C.mbedtls_gcm_auth_decrypt(&g, usize(ct.len), nonce.data, 12, unsafe { nil }, 0, tag.data,
		16, ct.data, plain.data) != 0 {
		return error('the record does not authenticate')
	}
	mut end := plain.len
	for end > 0 && plain[end - 1] == 0 {
		end--
	}
	if end == 0 || plain[end - 1] != 2 {
		return error('the last record lacks its 0x02 delimiter')
	}
	return plain[..end - 1].clone()
}

// webpush_vapid is RFC 8292 §2-§3: the `Authorization` value `vapid t=<JWT>,
// k=<public key>` for a push to `audience` (the push resource's origin),
// with an ES256 JWT {aud, exp, sub} signed by the VAPID key `key`.
pub fn webpush_vapid(audience string, subject string, exp i64, key WebPushKey) !string {
	if key.d.len != 32 {
		return error('the VAPID key is a P-256 private key (32-byte d)')
	}
	pubq := if key.q.len == 65 { key.q } else { webpush_public_of(key.d)! }
	claims := '{"aud":${json.encode(audience)},"exp":${exp},"sub":${json.encode(subject)}}'
	signing := base64.url_encode('{"typ":"JWT","alg":"ES256"}'.bytes()) + '.' +
		base64.url_encode(claims.bytes())
	hash := sftpt_sha256(signing.bytes())
	mut grp := C.mbedtls_ecp_group{}
	mut d := C.mbedtls_mpi{}
	mut r := C.mbedtls_mpi{}
	mut s := C.mbedtls_mpi{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_mpi_init(&d)
	C.mbedtls_mpi_init(&r)
	C.mbedtls_mpi_init(&s)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_mpi_free(&d)
		C.mbedtls_mpi_free(&r)
		C.mbedtls_mpi_free(&s)
	}
	C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1)
	C.mbedtls_mpi_read_binary(&d, key.d.data, 32)
	if C.mbedtls_ecdsa_sign(&grp, &r, &s, &d, hash.data, 32, wp_rng, unsafe { nil }) != 0 {
		return error('ES256 signing failed')
	}
	mut sig := []u8{len: 64}
	C.mbedtls_mpi_write_binary(&r, sig.data, 32)
	C.mbedtls_mpi_write_binary(&s, unsafe { &sig[32] }, 32)
	return 'vapid t=${signing}.${base64.url_encode(sig)}, k=${base64.url_encode(pubq)}'
}

// webpush_vapid_verify checks a `vapid t=…, k=…` value's ES256 signature
// against its own k (the push service's half; used by tests and a local
// push service), answering the claims JSON.
pub fn webpush_vapid_verify(auth string) !string {
	v := auth.trim_space()
	if !v.starts_with('vapid ') {
		return error('not a vapid Authorization value')
	}
	mut t := ''
	mut k := ''
	for part in v[6..].split(',') {
		p := part.trim_space()
		if p.starts_with('t=') {
			t = p[2..]
		} else if p.starts_with('k=') {
			k = p[2..]
		}
	}
	segs := t.split('.')
	if segs.len != 3 || k == '' {
		return error('the vapid value lacks t=<JWT> or k=<key>')
	}
	q := base64.url_decode(k)
	sig := base64.url_decode(segs[2])
	if q.len != 65 || sig.len != 64 {
		return error('k is not a 65-byte point or the signature is not 64 bytes')
	}
	hash := sftpt_sha256('${segs[0]}.${segs[1]}'.bytes())
	mut grp := C.mbedtls_ecp_group{}
	mut pt := C.mbedtls_ecp_point{}
	mut r := C.mbedtls_mpi{}
	mut s := C.mbedtls_mpi{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_ecp_point_init(&pt)
	C.mbedtls_mpi_init(&r)
	C.mbedtls_mpi_init(&s)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_ecp_point_free(&pt)
		C.mbedtls_mpi_free(&r)
		C.mbedtls_mpi_free(&s)
	}
	C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1)
	if C.mbedtls_ecp_point_read_binary(&grp, &pt, q.data, 65) != 0 {
		return error('k is not a P-256 point')
	}
	C.mbedtls_mpi_read_binary(&r, sig.data, 32)
	C.mbedtls_mpi_read_binary(&s, unsafe { &sig[32] }, 32)
	if C.mbedtls_ecdsa_verify(&grp, hash.data, 32, &pt, &r, &s) != 0 {
		return error('the vapid JWT signature does not verify against k')
	}
	return base64.url_decode_str(segs[1])
}
