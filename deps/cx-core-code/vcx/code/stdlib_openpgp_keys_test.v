module code

import cx
import crypto.ed25519
import crypto.sha1
import crypto.sha256

// stdlib_openpgp_keys_test.v: the packet layer and `keys` (openpgp.md §3.2) over a transferable
// key this test writes itself from RFC 4880's layouts — an Ed25519 primary key with a user id and
// its positive certification, a Curve25519 encryption subkey with its binding signature. The
// independent interop proof is the gnupg fixture of openpgp.md §7; this test pins the reader's
// own rules (fingerprint, a user id kept only under a signature that verifies, key flags).

fn tk_mpi(b []u8) []u8 {
	mut i := 0
	for i < b.len - 1 && b[i] == 0 {
		i++
	}
	v := b[i..]
	mut bits := v.len * 8
	mut top := v[0]
	mut lead := 0
	for lead < 8 && top & 0x80 == 0 {
		top <<= 1
		lead++
	}
	bits -= lead
	mut out := [u8(bits >> 8), u8(bits)]
	out << v
	return out
}

fn tk_ec_body(algo int, oid []u8, point []u8, kdf []u8) []u8 {
	mut b := [u8(4), 0x5F, 0x00, 0x00, 0x00, u8(algo)] // created 2020-08-29T…: 0x5F000000
	b << u8(oid.len)
	b << oid
	mut p := [u8(0x40)]
	p << point
	b << [u8(0x01), 0x07] // 263 bits
	b << p
	if kdf.len > 0 {
		b << u8(kdf.len)
		b << kdf
	}
	return b
}

fn tk_sig(priv ed25519.PrivateKey, stype int, flags u8, signed []u8) []u8 {
	mut sub := [u8(5), 2, 0x5F, 0x00, 0x00, 0x00] // creation time
	sub << [u8(2), 27, flags] // key flags
	mut hashed := [u8(4), u8(stype), 22, 8, u8(sub.len >> 8), u8(sub.len)]
	hashed << sub
	mut input := signed.clone()
	input << hashed
	n := hashed.len
	input << [u8(0x04), 0xFF, u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
	digest := sha256.sum256(input)
	rs := ed25519.sign(priv, digest) or { panic(err) }
	mut body := hashed.clone()
	body << [u8(0), 0] // no unhashed subpackets
	body << digest[0..2]
	body << tk_mpi(rs[0..32])
	body << tk_mpi(rs[32..64])
	return body
}

fn tk_ring(break_uid bool) ([]u8, []u8) {
	seed := []u8{len: 32, init: u8(index + 1)}
	priv := ed25519.new_key_from_seed(seed)
	pubk := priv.public_key()
	primary := tk_ec_body(22, openpgp_oid_ed25519, pubk, []u8{})
	sub := tk_ec_body(18, openpgp_oid_cv25519, []u8{len: 32, init: u8(0x22)}, [u8(1), 8, 9])
	uid := 'Test Key <test@example.org>'.bytes()
	mut cert_in := pgp_key_hashed(primary)
	cert_in << [u8(0xB4), 0, 0, 0, u8(uid.len)]
	cert_in << uid
	mut cert := tk_sig(priv, 0x13, 0x03, cert_in)
	if break_uid {
		cert[cert.len - 1] ^= 0x01
	}
	mut bind_in := pgp_key_hashed(primary)
	bind_in << pgp_key_hashed(sub)
	bind := tk_sig(priv, 0x18, 0x0C, bind_in)
	mut ring := pgp_packet_bytes(6, primary)
	ring << pgp_packet_bytes(13, uid)
	ring << pgp_packet_bytes(2, cert)
	ring << pgp_packet_bytes(14, sub)
	ring << pgp_packet_bytes(2, bind)
	mut h := [u8(0x99), u8(primary.len >> 8), u8(primary.len)]
	h << primary
	return ring, sha1.sum(h)
}

fn tk_get(m cx.Node, k string) cx.Node {
	return similar_opt_get(m, k) or { panic('no ${k}') }
}

fn tk_strs(n cx.Node) []string {
	return iterate(n).map(cx.scalar_value_str_public(meta_unwrap(it).scalar_value()))
}

fn tk_str(n cx.Node) string {
	return cx.scalar_value_str_public(meta_unwrap(n).scalar_value())
}

fn test_keys_reads_a_transferable_key() {
	ring, fpr := tk_ring(false)
	keys := iterate(openpgp_keys([crypto_bytes_node(ring)]))
	assert keys.len == 1
	k := keys[0]
	assert tk_str(tk_get(k, 'fingerprint')) == fpr.hex().to_upper()
	assert tk_str(tk_get(k, 'key-id')) == fpr[12..].hex().to_upper()
	assert tk_str(tk_get(k, 'algorithm')) == 'eddsa-ed25519'
	assert tk_strs(tk_get(k, 'user-ids')) == ['Test Key <test@example.org>']
	assert tk_strs(tk_get(k, 'usage')) == ['certify', 'sign']
	subs := iterate(tk_get(k, 'subkeys'))
	assert subs.len == 1
	assert tk_str(tk_get(subs[0], 'algorithm')) == 'ecdh-cv25519'
	assert tk_strs(tk_get(subs[0], 'usage')) == ['encrypt']
	assert tk_str(tk_get(k, 'secret')) == 'false'
}

fn test_a_user_id_whose_certification_does_not_verify_is_left_out() {
	ring, _ := tk_ring(true)
	k := iterate(openpgp_keys([crypto_bytes_node(ring)]))[0]
	assert tk_strs(tk_get(k, 'user-ids')).len == 0
}

fn test_a_truncated_ring_refuses_malformed() {
	ring, _ := tk_ring(false)
	r := openpgp_keys([crypto_bytes_node(ring[0..ring.len - 5])])
	assert is_err_node(r)
	assert render_node(r).contains('CXER7700'), render_node(r)
}

fn test_an_old_format_header_reads_as_the_new_one() {
	body := [u8(1), 2, 3]
	old := [u8(0x80 | (13 << 2) | 0), 3, 1, 2, 3]
	a := pgp_packets(old) or { panic(err) }
	b := pgp_packets(pgp_packet_bytes(13, body)) or { panic(err) }
	assert a.len == 1 && b.len == 1
	assert a[0].tag == b[0].tag && a[0].body == b[0].body
}
