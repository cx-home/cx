module code

import cx
import os
import crypto.ed25519

// stdlib_openpgp_rfc9580_test.v: RFC 9580 Appendix A's vectors, read from the RFC's own text in
// fixtures/openpgp/rfc9580.txt (fetched verbatim under the owner's PGP158-2; its URL and sha256 in
// rfc9580.txt.source) — openpgp.md §7. The v4 vectors (A.1 key, A.2 signature) are read here;
// the v6 vectors join with openpgp.md §9.

fn rfc9580_text() string {
	path := os.join_path(os.dir(os.dir(os.dir(@FILE))), 'fixtures', 'openpgp', 'rfc9580.txt')
	return os.read_file(path) or { panic(err) }
}

// rfc9580_block answers the armored block of kind `label` that follows `section` in the RFC,
// its three-space indent removed.
fn rfc9580_block(section string, label string) string {
	text := rfc9580_text()
	at := text.index('\n' + section) or { panic('no ${section}') }
	rest := text[at..]
	begin := '-----BEGIN PGP ${label}-----'
	end := '-----END PGP ${label}-----'
	b := rest.index(begin) or { panic('no ${begin} after ${section}') }
	e := rest.index(end) or { panic('no ${end} after ${section}') }
	lines := rest[b..e + end.len].split('\n').map(it.trim_space())
	return lines.join('\n') + '\n'
}

fn rv_get(m cx.Node, k string) string {
	v := similar_opt_get(m, k) or { panic('no ${k}') }
	return render_node(v)
}

fn test_a1_the_sample_v4_ed25519_key_reads_with_its_fingerprint() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	key := rfc9580_block('A.1.  Sample Version 4 Ed25519Legacy Key', 'PUBLIC KEY BLOCK')
	keys := iterate(openpgp_keys([cx.mk_string(key)]))
	assert keys.len == 1
	k := keys[0]
	assert rv_get(k, 'fingerprint').contains('C959BDBAFA32A2F89A153B678CFDE12197965A9A')
	assert rv_get(k, 'key-id').contains('8CFDE12197965A9A')
	assert rv_get(k, 'algorithm') == ':eddsa-ed25519'
	assert rv_get(k, 'created') == '2014-08-19T14:28:27Z'
}

fn test_a2_the_sample_v4_signature_verifies_over_openpgp() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	key := rfc9580_block('A.1.  Sample Version 4 Ed25519Legacy Key', 'PUBLIC KEY BLOCK')
	sig := rfc9580_block('A.2.  Sample Version 4 Ed25519Legacy Signature', 'SIGNATURE')
	r := openpgp_verify([crypto_bytes_node('OpenPGP'.bytes()), cx.mk_string(sig), cx.mk_string(key)])
	assert !is_err_node(r), render_node(r)
	assert rv_get(r, 'verified') == 'true'
	assert rv_get(r, 'fingerprint').contains('C959BDBAFA32A2F89A153B678CFDE12197965A9A')
	assert rv_get(r, 'created') == '2015-09-16T12:24:53Z'
	assert rv_get(r, 'hash') == ':sha256'
}

fn test_a2_over_other_data_refuses_bad_signature() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	key := rfc9580_block('A.1.  Sample Version 4 Ed25519Legacy Key', 'PUBLIC KEY BLOCK')
	sig := rfc9580_block('A.2.  Sample Version 4 Ed25519Legacy Signature', 'SIGNATURE')
	r := openpgp_verify([crypto_bytes_node('OpenPGQ'.bytes()), cx.mk_string(sig), cx.mk_string(key)])
	assert is_err_node(r)
	assert render_node(r).contains('CXER7706'), render_node(r)
}

fn test_the_fixture_is_the_recorded_text() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	src := os.read_file(os.join_path(os.dir(os.dir(os.dir(@FILE))), 'fixtures', 'openpgp',
		'rfc9580.txt.source')) or { panic(err) }
	want := src.all_after('sha256: ').all_before('\n').trim_space()
	got := crypto_bytes_hex_sha256(rfc9580_text().bytes())
	assert got == want
}

fn crypto_bytes_hex_sha256(b []u8) string {
	return pgp_digest('sha256', b).hex()
}

// ── version 6 (openpgp.md §9) ──

fn test_a3_the_v6_certificate_reads_with_its_v6_fingerprints() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	cert := rfc9580_block('A.3.  Sample Version 6 Certificate (Transferable Public Key)',
		'PUBLIC KEY BLOCK')
	ks := iterate(openpgp_keys([cx.mk_string(cert)]))
	assert ks.len == 1
	k := ks[0]
	assert rv_get(k, 'fingerprint').contains('CB186C4F0609A697E4D52DFA6C722B0C1F1E27C18A56708F6525EC27BAD9ACC9')
	assert rv_get(k, 'key-id').contains('CB186C4F0609A697')
	assert rv_get(k, 'algorithm') == ':ed25519'
	subs := iterate(similar_opt_get(k, 'subkeys') or { panic('') })
	assert subs.len == 1, 'the X25519 subkey is bound by a v6 binding signature that verifies'
	assert rv_get(subs[0], 'fingerprint').contains('12C83F1E706F6308FE151A417743A1F033790E93E9978488D1DB378DA9930885')
	assert rv_get(subs[0], 'algorithm') == ':x25519'
	assert rv_get(subs[0], 'usage') == '(:encrypt)'
}

fn test_a4_the_v6_secret_key_reads_and_matches_its_certificate() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	sec := rfc9580_block('A.4.  Sample Version 6 Secret Key (Transferable Secret Key)',
		'PRIVATE KEY BLOCK')
	k := iterate(openpgp_keys([cx.mk_string(sec)]))[0]
	assert rv_get(k, 'fingerprint').contains('CB186C4F0609A697E4D52DFA6C722B0C1F1E27C18A56708F6525EC27BAD9ACC9')
	assert rv_get(k, 'secret') == 'true'
	ring := pgp_ring_bytes(cx.mk_string(sec)) or { panic(err) }
	sks := pgp_secrets(ring, []u8{}, [][]u8{}) or { panic(err) }
	assert sks.len == 2
	// the Ed25519 secret seed derives the certificate's public key
	priv := ed25519.new_key_from_seed(sks[0].scalar)
	assert priv.public_key() == sks[0].key.point
}

fn test_a7_the_v6_inline_signed_message_verifies() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	cert := rfc9580_block('A.3.  Sample Version 6 Certificate (Transferable Public Key)',
		'PUBLIC KEY BLOCK')
	msg := rfc9580_block('A.7.  Sample Inline-Signed Message', 'MESSAGE')
	r := openpgp_verify([cx.mk_string(msg), cx.mk_null(), cx.mk_string(cert)])
	assert !is_err_node(r), render_node(r)
	assert rv_get(r, 'fingerprint').contains('CB186C4F0609A697E4D52DFA6C722B0C1F1E27C18A56708F6525EC27BAD9ACC9')
	assert rv_get(r, 'hash') == ':sha512'
}

// ── version 6 encryption: X25519, SEIPD v2 (OCB, EAX, GCM), SKESK, Argon2 ──

fn rv_data(r cx.Node) string {
	assert !is_err_node(r), render_node(r)
	return (crypto_arg_bytes(similar_opt_get(r, 'data') or { panic('no data') }) or { panic('') }).bytestr()
}

fn rv_pass(p string) cx.Node {
	return map_native_rebuild([pgp_ent('passphrase', cx.mk_string(p))])
}

fn test_a8_x25519_aead_ocb_decrypts_with_the_v6_secret_key() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	sec := rfc9580_block('A.4.  Sample Version 6 Secret Key (Transferable Secret Key)',
		'PRIVATE KEY BLOCK')
	msg := rfc9580_block('A.8.5.  Complete X25519-AEAD-OCB Encrypted Packet Sequence', 'MESSAGE')
	assert rv_data(openpgp_decrypt([cx.mk_string(msg), cx.mk_string(sec)])) == 'Hello, world!'
}

fn test_a5_the_locked_v6_key_unlocks_with_argon2_and_aead() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	sec := rfc9580_block('A.5.  Sample Locked Version 6 Secret Key (Transferable Secret Key)',
		'PRIVATE KEY BLOCK')
	msg := rfc9580_block('A.8.5.  Complete X25519-AEAD-OCB Encrypted Packet Sequence', 'MESSAGE')
	ok := openpgp_decrypt([cx.mk_string(msg), cx.mk_string(sec), rv_pass('correct horse battery staple')])
	assert rv_data(ok) == 'Hello, world!'
	bad := openpgp_decrypt([cx.mk_string(msg), cx.mk_string(sec), rv_pass('correct horse battery stapler')])
	assert is_err_node(bad) && render_node(bad).contains('CXER7704'), render_node(bad)
}

fn test_a9_a10_a11_v6_skesk_decrypts_eax_ocb_and_gcm_with_the_passphrase() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	for sec in ['A.9.5.  Complete AEAD-EAX Encrypted Packet Sequence',
		'A.10.5.  Complete AEAD-OCB Encrypted Packet Sequence',
		'A.11.5.  Complete AEAD-GCM Encrypted Packet Sequence'] {
		msg := rfc9580_block(sec, 'MESSAGE')
		r := openpgp_decrypt([cx.mk_string(msg), cx.mk_null(), rv_pass('password')])
		assert rv_data(r) == 'Hello, world!', sec
		w := openpgp_decrypt([cx.mk_string(msg), cx.mk_null(), rv_pass('passw0rd')])
		assert is_err_node(w) && render_node(w).contains('CXER7703'), '${sec}: ${render_node(w)}'
	}
}

fn test_a12_v4_skesk_with_argon2_decrypts_each_key_size() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	for sec in ['A.12.1.  V4 SKESK Using Argon2 with AES-128', 'A.12.2.  V4 SKESK Using Argon2 with AES-192',
		'A.12.3.  V4 SKESK Using Argon2 with AES-256'] {
		msg := rfc9580_block(sec, 'MESSAGE')
		assert rv_data(openpgp_decrypt([cx.mk_string(msg), cx.mk_null(), rv_pass('password')])) == 'Hello, world!', sec
	}
}

fn test_v6_encrypt_and_sign_round_trip_with_the_sample_keys() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	cert := cx.mk_string(rfc9580_block('A.3.  Sample Version 6 Certificate (Transferable Public Key)',
		'PUBLIC KEY BLOCK'))
	sec := cx.mk_string(rfc9580_block('A.4.  Sample Version 6 Secret Key (Transferable Secret Key)',
		'PRIVATE KEY BLOCK'))
	data := crypto_bytes_node('v6 round trip'.bytes())
	m := openpgp_encrypt([data, cert])
	assert !is_err_node(m), render_node(m)
	// a v6 PKESK and a v2 SEIPD
	pk := pgp_packets(crypto_arg_bytes(m) or { panic('') }) or { panic(err) }
	assert pk[0].tag == 1 && pk[0].body[0] == 6
	assert pk[1].tag == 18 && pk[1].body[0] == 2
	assert rv_data(openpgp_decrypt([m, sec])) == 'v6 round trip'
	sig := openpgp_sign([data, sec])
	assert !is_err_node(sig), render_node(sig)
	r := openpgp_verify([data, sig, cert])
	assert !is_err_node(r), render_node(r)
	inline := openpgp_sign([data, sec, map_native_rebuild([pgp_ent('detached', cx.mk_bool(false))])])
	r2 := openpgp_verify([inline, cx.mk_null(), cert])
	assert !is_err_node(r2), render_node(r2)
}

// ── the second reader's v6 gaps ──

fn rv_cert() cx.Node {
	return cx.mk_string(rfc9580_block('A.3.  Sample Version 6 Certificate (Transferable Public Key)',
		'PUBLIC KEY BLOCK'))
}

fn rv_sec() cx.Node {
	return cx.mk_string(rfc9580_block('A.4.  Sample Version 6 Secret Key (Transferable Secret Key)',
		'PRIVATE KEY BLOCK'))
}

fn rv_err(r cx.Node, ecode string) {
	assert is_err_node(r) && render_node(r).contains(ecode), render_node(r)
}

fn test_a_tampered_or_truncated_v2_seipd_refuses() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	msg := rfc9580_block('A.8.5.  Complete X25519-AEAD-OCB Encrypted Packet Sequence', 'MESSAGE')
	b := pgp_ring_bytes(cx.mk_string(msg)) or { panic(err) }
	for at in [b.len - 1, b.len - 20, b.len - 40] {
		mut m := b.clone()
		m[at] ^= 0x01
		rv_err(openpgp_decrypt([crypto_bytes_node(m), rv_sec()]), 'CXER7703')
	}
	// a SEIPD v2 cut short: its final tag gone
	pk := pgp_packets(b) or { panic(err) }
	mut cut := pgp_packet_bytes(1, pk[0].body)
	cut << pgp_packet_bytes(18, pk[1].body[0..pk[1].body.len - 16])
	rv_err(openpgp_decrypt([crypto_bytes_node(cut), rv_sec()]), 'CXER7703')
}

fn test_many_chunks_round_trip_and_a_flipped_middle_chunk_refuses() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	// 200 KiB: four 64 KiB chunks
	data := []u8{len: 200 * 1024, init: u8(index % 251)}
	m := openpgp_encrypt([crypto_bytes_node(data), rv_cert()])
	r := openpgp_decrypt([m, rv_sec()])
	assert !is_err_node(r), render_node(r)
	assert (crypto_arg_bytes(similar_opt_get(r, 'data') or { panic('') }) or { panic('') }) == data
	mut b := crypto_arg_bytes(m) or { panic('') }
	b[b.len - 100 * 1024] ^= 0x01
	rv_err(openpgp_decrypt([crypto_bytes_node(b), rv_sec()]), 'CXER7703')
	// an exact multiple of the chunk size
	exact := []u8{len: 2 * 65536, init: u8(index % 13)}
	m2 := openpgp_encrypt([crypto_bytes_node(exact), rv_cert()])
	r2 := openpgp_decrypt([m2, rv_sec()])
	assert (crypto_arg_bytes(similar_opt_get(r2, 'data') or { panic('') }) or { panic('') }) == exact
}

fn test_the_v6_one_pass_signature_carries_the_signatures_salt() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	sig := openpgp_sign([crypto_bytes_node('x'.bytes()), rv_sec(), map_native_rebuild([pgp_ent('detached',
		cx.mk_bool(false))])])
	pk := pgp_packets(crypto_arg_bytes(sig) or { panic('') }) or { panic(err) }
	ops := pk.filter(it.tag == 4)[0].body
	s := pgp_sig_of(pk.filter(it.tag == 2)[0].body) or { panic(err) }
	assert ops[0] == 6 && ops[1] == 0x00
	sl := int(ops[4])
	assert sl == s.salt.len && ops[5..5 + sl] == s.salt
	key := iterate(openpgp_keys([rv_cert()]))[0]
	assert pgp_hex(ops[5 + sl..5 + sl + 32]) == render_node(similar_opt_get(key, 'fingerprint') or {
		panic('')
	}).trim("'")
	assert ops[ops.len - 1] == 1
}

fn test_a_v4_signature_does_not_verify_with_a_v6_key() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	// RFC 9580 A.2's v4 signature, over A.1's key material, presented with the v6 certificate
	sig := cx.mk_string(rfc9580_block('A.2.  Sample Version 4 Ed25519Legacy Signature', 'SIGNATURE'))
	rv_err(openpgp_verify([crypto_bytes_node('OpenPGP'.bytes()), sig, rv_cert()]), 'CXER7706')
}

fn test_anonymous_and_mixed_recipients_decrypt() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	data := crypto_bytes_node('to two'.bytes())
	ed_pub := cx.mk_string(os.read_file(os.join_path(os.dir(os.dir(os.dir(@FILE))), 'fixtures', 'openpgp',
		'gnupg', 'ed.pub.asc')) or { panic(err) })
	ed_sec := cx.mk_string(os.read_file(os.join_path(os.dir(os.dir(os.dir(@FILE))), 'fixtures', 'openpgp',
		'gnupg', 'ed.sec.asc')) or { panic(err) })
	m := openpgp_encrypt([data, fp_mk_seq([rv_cert(), ed_pub])])
	assert !is_err_node(m), render_node(m)
	// a v6 PKESK to the v4 legacy-ECDH key beside the v6 one
	for sec in [rv_sec(), ed_sec] {
		assert rv_data(openpgp_decrypt([m, sec])) == 'to two'
	}
	// the first PKESK made anonymous: its size octet 0, no key named
	pk := pgp_packets(crypto_arg_bytes(m) or { panic('') }) or { panic(err) }
	b0 := pk[0].body
	n := int(b0[1])
	mut anon := [u8(6), 0]
	anon << b0[2 + n..]
	mut am := pgp_packet_bytes(1, anon)
	am << pgp_packet_bytes(18, pk.filter(it.tag == 18)[0].body)
	assert rv_data(openpgp_decrypt([crypto_bytes_node(am), rv_sec()])) == 'to two'
}

fn test_a_v3_x25519_session_key_round_trips() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	// a v4 key of algorithm 25 takes a v3 PKESK whose cipher octet is in clear (RFC 9580 §5.1.6)
	secret := []u8{len: 32, init: u8(index + 3)}
	mut sk := secret.clone()
	x25519_clamp(mut sk)
	public := x25519_scalar_base_mult(sk)
	mut body := [u8(4), 0x60, 0, 0, 0, 25]
	body << public
	k := pgp_key_of(body) or { panic(err) }
	session := []u8{len: 32, init: u8(index * 3)}
	pkt := pgp_pkesk(k, 9, session, 3) or { panic(err) }
	pk := pgp_pkesk_of(pkt) or { panic(err) }
	r := pgp_open_session(pk, PgpSecret{ key: k, scalar: sk }, 0) or { panic('no session') }
	assert r.algo == 9 && r.key == session
}

fn test_the_padding_packet_is_skipped_and_a_passphrase_message_needs_one() {
	// a v6 signature's salt is drawn under `random` (openpgp.md §8); the natives are called directly here
	caps_set_all()
	mut m := pgp_literal('padded'.bytes(), '')
	m << pgp_packet_bytes(21, []u8{len: 12})
	lit := pgp_message(m) or { panic(err) }
	assert lit.data.bytestr() == 'padded'
	msg := rfc9580_block('A.9.5.  Complete AEAD-EAX Encrypted Packet Sequence', 'MESSAGE')
	rv_err(openpgp_decrypt([cx.mk_string(msg), cx.mk_null()]), 'CXER7704')
}
