module code

import cx
import os

// stdlib_openpgp_gnupg_test.v: the independent RFC 4880 v4 interop fixture made with gnupg
// (fixtures/openpgp/gnupg, the owner's PGP158-1 (a); the transcript in fixtures/openpgp/README.md)
// — every message gnupg encrypted decrypts to plain.txt with its key, every signature gnupg made
// verifies, and each refusal of openpgp.md §6 is its code (openpgp.md §7).

const gk_fpr_ed = '5F2A67E86BC5E17219859EC2D111248116C8978B'
const gk_fpr_rsa = '82BED64B0A7BB41202F850E1A53EFE5B6BA985BB'

fn gk_path(name string) string {
	return os.join_path(os.dir(os.dir(os.dir(@FILE))), 'fixtures', 'openpgp', 'gnupg', name)
}

fn gk_bytes(name string) cx.Node {
	return crypto_bytes_node(os.read_bytes(gk_path(name)) or { panic(err) })
}

fn gk_text(name string) cx.Node {
	return cx.mk_string(os.read_file(gk_path(name)) or { panic(err) })
}

fn gk_plain() []u8 {
	return os.read_bytes(gk_path('plain.txt')) or { panic(err) }
}

fn gk_opts(pairs map[string]cx.Node) cx.Node {
	mut ents := []MapNativeEntry{}
	for k, v in pairs {
		ents << pgp_ent(k, v)
	}
	return map_native_rebuild(ents)
}

fn gk_data(r cx.Node) []u8 {
	assert !is_err_node(r), render_node(r)
	return crypto_arg_bytes(similar_opt_get(r, 'data') or { panic('no data') }) or { panic('not bytes') }
}

fn test_keys_reads_gnupgs_keys_with_their_fingerprints_and_subkeys() {
	for name, fpr in {
		'ed.pub.pgp':  gk_fpr_ed
		'rsa.pub.asc': gk_fpr_rsa
		'ed.sec.asc':  gk_fpr_ed
	} {
		ks := iterate(openpgp_keys([if name.ends_with('.asc') { gk_text(name) } else { gk_bytes(name) }]))
		assert ks.len == 1, name
		assert render_node(similar_opt_get(ks[0], 'fingerprint') or { panic('') }).contains(fpr), name
		assert iterate(similar_opt_get(ks[0], 'subkeys') or { panic('') }).len == 1, name
		assert iterate(similar_opt_get(ks[0], 'user-ids') or { panic('') }).len == 1, name
	}
}

fn test_every_gnupg_message_decrypts_to_the_plaintext() {
	for msg, ring in {
		'ed.enc.gpg':              'ed.sec.asc'
		'ed.enc.uncompressed.gpg': 'ed.sec.asc'
		'ed.enc.zip.gpg':          'ed.sec.asc'
		'ed.enc-signed.gpg':       'ed.sec.asc'
		'rsa.enc.gpg':             'rsa.sec.asc'
		'rsa.enc.aes128.gpg':      'rsa.sec.asc'
		'rsa.enc-signed.gpg':      'rsa.sec.asc'
	} {
		r := openpgp_decrypt([gk_bytes(msg), gk_text(ring)])
		assert gk_data(r) == gk_plain(), msg
	}
	for ring in ['ed.sec.asc', 'rsa.sec.asc'] {
		r := openpgp_decrypt([gk_text('two.enc.asc'), gk_text(ring)])
		assert gk_data(r) == gk_plain(), 'two.enc.asc with ${ring}'
	}
}

fn test_a_signed_message_verifies_with_verify_with() {
	r := openpgp_decrypt([gk_bytes('ed.enc-signed.gpg'), gk_text('ed.sec.asc'),
		gk_opts({
		'verify-with': gk_text('ed.pub.asc')
	})])
	sigs := iterate(similar_opt_get(r, 'signatures') or { panic('') })
	assert sigs.len == 1
	assert render_node(similar_opt_get(sigs[0], 'verified') or { panic('') }) == 'true'
	r2 := openpgp_decrypt([gk_bytes('rsa.enc-signed.gpg'), gk_text('rsa.sec.asc')])
	s2 := iterate(similar_opt_get(r2, 'signatures') or { panic('') })
	assert render_node(similar_opt_get(s2[0], 'verified') or { panic('') }) == 'false'
}

fn test_the_locked_key_needs_its_passphrase() {
	ok := openpgp_decrypt([gk_bytes('locked.enc.gpg'), gk_text('locked.sec.asc'),
		gk_opts({
		'passphrase': cx.mk_string('test-passphrase')
	})])
	assert gk_data(ok) == gk_plain()
	for pass in ['', 'wrong'] {
		r := openpgp_decrypt([gk_bytes('locked.enc.gpg'), gk_text('locked.sec.asc'),
			gk_opts({
			'passphrase': cx.mk_string(pass)
		})])
		assert is_err_node(r) && render_node(r).contains('CXER7704'), render_node(r)
	}
}

fn test_a_modified_message_refuses_with_one_code() {
	b := os.read_bytes(gk_path('ed.enc.gpg')) or { panic(err) }
	for at in [b.len - 1, b.len - 30, 120] {
		mut m := b.clone()
		m[at] ^= 0x01
		r := openpgp_decrypt([crypto_bytes_node(m), gk_text('ed.sec.asc')])
		assert is_err_node(r) && render_node(r).contains('CXER7703'), 'byte ${at}: ${render_node(r)}'
	}
}

fn test_a_message_for_another_key_refuses_no_key() {
	r := openpgp_decrypt([gk_bytes('ed.enc.gpg'), gk_text('rsa.sec.asc')])
	assert is_err_node(r) && render_node(r).contains('CXER7702'), render_node(r)
}

fn test_gnupgs_signatures_verify() {
	data := crypto_bytes_node(gk_plain())
	for sig, key in {
		'plain.ed.sig':      'ed.pub.asc'
		'plain.rsa.sig':     'rsa.pub.asc'
		'plain.ed.text.asc': 'ed.pub.asc'
	} {
		s := if sig.ends_with('.asc') { gk_text(sig) } else { gk_bytes(sig) }
		r := openpgp_verify([data, s, gk_text(key)])
		assert !is_err_node(r), '${sig}: ${render_node(r)}'
	}
	inline := openpgp_verify([gk_bytes('plain.ed.signed.gpg'), cx.mk_null(), gk_text('ed.pub.asc')])
	assert !is_err_node(inline), render_node(inline)
	wrong := openpgp_verify([data, gk_bytes('plain.ed.sig'), gk_text('rsa.pub.asc')])
	assert is_err_node(wrong) && render_node(wrong).contains('CXER7706')
}

// ── encrypt and sign, read back (openpgp.md §3.3, §3.5) ──

// stdlib_openpgp_roundtrip_test.v: encrypt and sign (openpgp.md §3.3, §3.5) over the gnupg
// fixture's keys, read back by decrypt and verify. gnupg's own reading of the module's output is
// fixtures/openpgp/gnupg/cx-made/ and its transcript; CX_OPENPGP_FIXTURE_OUT, when set, is where
// this test writes that output.

fn rt_opts(pairs map[string]cx.Node) cx.Node {
	mut ents := []MapNativeEntry{}
	for k, v in pairs {
		ents << pgp_ent(k, v)
	}
	return map_native_rebuild(ents)
}

fn rt_atom(a string) cx.Node {
	return cx.mk_atom(a) or { panic(err) }
}

fn rt_write(name string, n cx.Node) {
	dir := os.getenv('CX_OPENPGP_FIXTURE_OUT')
	if dir == '' {
		return
	}
	m := meta_unwrap(n)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		os.write_file(os.join_path(dir, name), cx.scalar_value_str_public(m.scalar_value())) or { panic(err) }
	} else {
		os.write_file_array(os.join_path(dir, name), crypto_arg_bytes(m) or { panic('') }) or { panic(err) }
	}
}

fn test_encrypt_decrypts_with_each_key() {
	plain := crypto_bytes_node(gk_plain())
	ed := openpgp_encrypt([plain, gk_text('ed.pub.asc')])
	assert !is_err_node(ed), render_node(ed)
	rt_write('cx.ed.enc.gpg', ed)
	assert gk_data(openpgp_decrypt([ed, gk_text('ed.sec.asc')])) == gk_plain()
	rsa := openpgp_encrypt([plain, gk_text('rsa.pub.asc'), rt_opts({
		'cipher':   rt_atom('aes128')
		'compress': rt_atom('zip')
	})])
	assert !is_err_node(rsa), render_node(rsa)
	rt_write('cx.rsa.enc.gpg', rsa)
	assert gk_data(openpgp_decrypt([rsa, gk_text('rsa.sec.asc')])) == gk_plain()
}

fn test_encrypt_to_two_signed_and_armored() {
	plain := crypto_bytes_node(gk_plain())
	recips := fp_mk_seq([gk_text('ed.pub.asc'), gk_bytes('rsa.pub.pgp')])
	m := openpgp_encrypt([plain, recips, rt_opts({
		'sign-with': gk_text('ed.sec.asc')
		'compress':  rt_atom('zlib')
		'armor':     cx.mk_bool(true)
	})])
	assert !is_err_node(m), render_node(m)
	rt_write('cx.two.enc-signed.asc', m)
	for ring in ['ed.sec.asc', 'rsa.sec.asc'] {
		r := openpgp_decrypt([m, gk_text(ring), rt_opts({
			'verify-with': gk_text('ed.pub.asc')
		})])
		assert gk_data(r) == gk_plain(), ring
		sigs := iterate(similar_opt_get(r, 'signatures') or { panic('') })
		assert sigs.len == 1
		assert render_node(similar_opt_get(sigs[0], 'verified') or { panic('') }) == 'true'
	}
}

fn test_sign_detached_and_inline_verify() {
	plain := crypto_bytes_node(gk_plain())
	for ring, pubring in {
		'rsa.sec.asc': 'rsa.pub.asc'
		'ed.sec.asc':  'ed.pub.asc'
	} {
		sig := openpgp_sign([plain, gk_text(ring)])
		assert !is_err_node(sig), render_node(sig)
		rt_write('cx.${ring.all_before('.')}.sig', sig)
		r := openpgp_verify([plain, sig, gk_text(pubring)])
		assert !is_err_node(r), '${ring}: ${render_node(r)}'
	}
	inline := openpgp_sign([plain, gk_text('locked.sec.asc'), rt_opts({
		'detached':   cx.mk_bool(false)
		'passphrase': cx.mk_string('test-passphrase')
	})])
	assert !is_err_node(inline), render_node(inline)
	rt_write('cx.locked.signed.gpg', inline)
	r := openpgp_verify([inline, cx.mk_null(), gk_text('locked.pub.asc')])
	assert !is_err_node(r), render_node(r)
}

fn test_encrypt_refuses_an_unknown_option() {
	r := openpgp_encrypt([crypto_bytes_node('x'.bytes()), gk_text('ed.pub.asc'), rt_opts({
		'cipher': rt_atom('cast5')
	})])
	assert is_err_node(r) && render_node(r).contains('CXER7705')
}

// ── refusals the corpus names (openpgp.md §7) ──

fn rf_ed_pkesk(session []u8) []u8 {
	ring := os.read_bytes(gk_path('ed.pub.pgp')) or { panic(err) }
	k := (pgp_capable(ring, 'encrypt') or { panic(err) })[0].key
	return pgp_packet_bytes(1, pgp_pkesk(k, 9, session, 3) or { panic(err) })
}

fn test_a_message_without_its_mdc_or_with_a_tag_9_packet_refuses() {
	session := []u8{len: 32, init: u8(index * 7)}
	mut prefix := []u8{len: 16, init: u8(index)}
	prefix << prefix[14]
	prefix << prefix[15]
	mut plain := prefix.clone()
	plain << pgp_literal('x'.bytes(), '')
	mut no_mdc := [u8(1)]
	no_mdc << pgp_cfb_encrypt(session, []u8{len: 16}, plain)
	mut m1 := rf_ed_pkesk(session)
	m1 << pgp_packet_bytes(18, no_mdc)
	r1 := openpgp_decrypt([crypto_bytes_node(m1), gk_text('ed.sec.asc')])
	assert is_err_node(r1) && render_node(r1).contains('CXER7703'), render_node(r1)
	mut m2 := rf_ed_pkesk(session)
	m2 << pgp_packet_bytes(9, pgp_cfb_encrypt(session, []u8{len: 16}, plain))
	r2 := openpgp_decrypt([crypto_bytes_node(m2), gk_text('ed.sec.asc')])
	assert is_err_node(r2) && render_node(r2).contains('CXER7703'), render_node(r2)
	mut m3 := rf_ed_pkesk(session)
	m3 << pgp_packet_bytes(18, [u8(3), 9, 2, 6, 0])
	r3 := openpgp_decrypt([crypto_bytes_node(m3), gk_text('ed.sec.asc')])
	assert is_err_node(r3) && render_node(r3).contains('CXER7701'), render_node(r3)
}

fn test_a_signature_after_the_key_expired_refuses() {
	data := crypto_bytes_node(gk_plain())
	in_time := openpgp_verify([data, gk_bytes('plain.expired-in-time.sig'), gk_bytes('expired.pub.pgp')])
	assert !is_err_node(in_time), render_node(in_time)
	// sign refuses an expired key (no valid signing key); a signature made after the expiry —
	// written here with the module's own signer — verifies nothing
	refused := openpgp_sign([data, gk_text('expired.sec.asc')])
	assert is_err_node(refused) && render_node(refused).contains('CXER7702'), render_node(refused)
	ring := pgp_ring_bytes(gk_text('expired.sec.asc')) or { panic(err) }
	sk := (pgp_secrets(ring, []u8{}, [][]u8{}) or { panic(err) })[0]
	late := crypto_bytes_node(pgp_packet_bytes(2, pgp_make_sig(sk, gk_plain(), 'sha256', 0x00) or {
		panic(err)
	}))
	r := openpgp_verify([data, late, gk_bytes('expired.pub.pgp')])
	assert is_err_node(r) && render_node(r).contains('CXER7706'), render_node(r)
}

fn test_a_dsa_key_refuses_unsupported() {
	r := openpgp_keys([gk_bytes('dsa.pub.pgp')])
	assert is_err_node(r) && render_node(r).contains('CXER7701'), render_node(r)
}

// ── the second reader's gaps (openpgp.md §2–§7) ──

fn gk_err(r cx.Node, ecode string) {
	assert is_err_node(r) && render_node(r).contains(ecode), render_node(r)
}

fn test_a_tampered_session_key_refuses_as_a_tampered_body_does() {
	b := os.read_bytes(gk_path('ed.enc.gpg')) or { panic(err) }
	mut sk := b.clone()
	sk[40] ^= 0x01
	r1 := openpgp_decrypt([crypto_bytes_node(sk), gk_text('ed.sec.asc')])
	mut body := b.clone()
	body[b.len - 1] ^= 0x01
	r2 := openpgp_decrypt([crypto_bytes_node(body), gk_text('ed.sec.asc')])
	gk_err(r1, 'CXER7703')
	assert render_node(r1) == render_node(r2), 'two decryption failures that tell themselves apart'
	rs := os.read_bytes(gk_path('rsa.enc.gpg')) or { panic(err) }
	mut rk := rs.clone()
	rk[100] ^= 0x01
	r3 := openpgp_decrypt([crypto_bytes_node(rk), gk_text('rsa.sec.asc')])
	gk_err(r3, 'CXER7703')
	assert render_node(r3) == render_node(r2)
}

fn test_verify_with_a_signature_that_does_not_verify_refuses() {
	r := openpgp_decrypt([gk_bytes('ed.enc-signed.gpg'), gk_text('ed.sec.asc'), gk_opts({
		'verify-with': gk_text('rsa.pub.asc')
	})])
	gk_err(r, 'CXER7706')
}

fn test_a_subkey_whose_binding_does_not_verify_is_left_out() {
	mut b := os.read_bytes(gk_path('ed.pub.pgp')) or { panic(err) }
	b[b.len - 3] ^= 0x01
	ks := iterate(openpgp_keys([crypto_bytes_node(b)]))
	assert iterate(similar_opt_get(ks[0], 'subkeys') or { panic('') }).len == 0
}

fn test_a_certification_is_no_document_signature() {
	pkts := pgp_packets(os.read_bytes(gk_path('ed.pub.pgp')) or { panic(err) }) or { panic(err) }
	cert := pkts.filter(it.tag == 2)[0]
	r := openpgp_verify([crypto_bytes_node(gk_plain()), crypto_bytes_node(pgp_packet_bytes(2,
		cert.body)), gk_text('ed.pub.asc')])
	gk_err(r, 'CXER7706')
}

fn test_a_packet_outside_the_read_set_refuses_naming_it() {
	mut m := pgp_packet_bytes(20, [u8(1), 2, 3])
	m << pgp_literal('x'.bytes(), '')
	r := openpgp_verify([crypto_bytes_node(m), cx.mk_null(), gk_text('ed.pub.asc')])
	gk_err(r, 'CXER7701')
	assert render_node(r).contains('tag 20')
}

fn test_the_modules_own_fixture_output_reads_back() {
	for msg, ring in {
		'cx.ed.enc.gpg':         'ed.sec.asc'
		'cx.rsa.enc.gpg':        'rsa.sec.asc'
		'cx.two.enc-signed.asc': 'rsa.sec.asc'
	} {
		m := if msg.ends_with('.asc') { gk_text('cx-made/${msg}') } else { gk_bytes('cx-made/${msg}') }
		assert gk_data(openpgp_decrypt([m, gk_text(ring)])) == gk_plain(), msg
	}
	for sig, key in {
		'cx.ed.sig':  'ed.pub.asc'
		'cx.rsa.sig': 'rsa.pub.asc'
	} {
		r := openpgp_verify([crypto_bytes_node(gk_plain()), gk_bytes('cx-made/${sig}'), gk_text(key)])
		assert !is_err_node(r), '${sig}: ${render_node(r)}'
	}
}

fn test_no_encryption_key_and_no_signing_key_refuse_no_key() {
	a1 := cx.mk_string(rfc9580_like_a1())
	gk_err(openpgp_encrypt([crypto_bytes_node('x'.bytes()), a1]), 'CXER7702')
	gk_err(openpgp_sign([crypto_bytes_node('x'.bytes()), gk_text('ed.pub.asc')]), 'CXER7702')
}

// rfc9580_like_a1 is a key with no self-signature and no flags: RFC 9580 A.1's packet.
fn rfc9580_like_a1() string {
	body := [u8(0x04), 0x53, 0xf3, 0x5f, 0x0b, 0x16, 0x09, 0x2b, 0x06, 0x01, 0x04, 0x01, 0xda, 0x47,
		0x0f, 0x01, 0x01, 0x07, 0x40, 0x3f, 0x09, 0x89, 0x94, 0xbd, 0xd9, 0x16, 0xed, 0x40, 0x53, 0x19,
		0x79, 0x34, 0xe4, 0xa8, 0x7c, 0x80, 0x73, 0x3a, 0x12, 0x80, 0xd6, 0x2f, 0x80, 0x10, 0x99, 0x2e,
		0x43, 0xee, 0x3b, 0x24, 0x06]
	a := openpgp_armor([crypto_bytes_node(pgp_packet_bytes(6, body)), cx.mk_atom('public-key') or {
		panic(err)
	}])
	return cx.scalar_value_str_public(meta_unwrap(a).scalar_value())
}

fn test_bad_option_values_refuse_option() {
	d := crypto_bytes_node('x'.bytes())
	for k, v in {
		'compress': cx.mk_atom('lz') or { panic(err) }
		'hash':     cx.mk_atom('md5') or { panic(err) }
		'armor':    cx.mk_int(1)
		'filename': cx.mk_int(3)
	} {
		gk_err(openpgp_encrypt([d, gk_text('ed.pub.asc'), gk_opts({
			k: v
		})]), 'CXER7705')
	}
	gk_err(openpgp_sign([d, gk_text('ed.sec.asc'), gk_opts({
		'detached': cx.mk_int(1)
	})]), 'CXER7705')
}

fn test_keys_reads_secret_bits_usage_and_a_locked_ring_without_its_passphrase() {
	ed := iterate(openpgp_keys([gk_text('ed.sec.asc')]))[0]
	assert render_node(similar_opt_get(ed, 'secret') or { panic('') }) == 'true'
	assert render_node(similar_opt_get(ed, 'bits') or { panic('') }) == '255'
	assert render_node(similar_opt_get(ed, 'usage') or { panic('') }).contains(':sign')
	rsa := iterate(openpgp_keys([gk_text('rsa.pub.asc')]))[0]
	assert render_node(similar_opt_get(rsa, 'bits') or { panic('') }) == '3072'
	locked := iterate(openpgp_keys([gk_text('locked.sec.asc')]))
	assert locked.len == 1
	assert render_node(similar_opt_get(locked[0], 'fingerprint') or { panic('') }).contains('C712EAA8C928B720E49F746C6F29533FAAA45330')
}

fn test_armor_round_trips_each_kind_and_filename_round_trips() {
	data := 'some octets'.bytes()
	for kind in ['message', 'public-key', 'private-key', 'signature'] {
		a := openpgp_armor([crypto_bytes_node(data), cx.mk_atom(kind) or { panic(err) }])
		d := openpgp_dearmor([a])
		assert render_node(similar_opt_get(d, 'kind') or { panic('') }) == ':${kind}'
		assert crypto_arg_bytes(similar_opt_get(d, 'data') or { panic('') }) or { panic('') } == data
	}
	m := openpgp_encrypt([crypto_bytes_node(data), gk_text('ed.pub.asc'), gk_opts({
		'filename': cx.mk_string('f.txt')
	})])
	r := openpgp_decrypt([m, gk_text('ed.sec.asc')])
	assert render_node(similar_opt_get(r, 'filename') or { panic('') }) == "'f.txt'"
}

// max-bytes: bounds the plaintext — the literal data, and every inflation as it inflates (with
// 64 KiB of packet framing) — so a small message cannot answer gigabytes (openpgp.md §3.4, §5; the connector's
// [transport encryption=:openpgp] passes the gateway's transfer bound, cx-core-code#158).
fn test_max_bytes_bounds_the_plaintext() {
	n := gk_plain().len
	for msg in ['ed.enc.gpg', 'ed.enc.zip.gpg', 'ed.enc.uncompressed.gpg'] {
		gk_err(openpgp_decrypt([gk_bytes(msg), gk_text('ed.sec.asc'), gk_opts({
			'max-bytes': cx.mk_int(4)
		})]), 'CXER7700')
		r := openpgp_decrypt([gk_bytes(msg), gk_text('ed.sec.asc'), gk_opts({
			'max-bytes': cx.mk_int(n)
		})])
		assert gk_data(r) == gk_plain(), msg
	}
	for v in [cx.mk_int(0), cx.mk_int(i64(1) << 31), cx.mk_string('1')] {
		gk_err(openpgp_decrypt([gk_bytes('ed.enc.gpg'), gk_text('ed.sec.asc'), gk_opts({
			'max-bytes': v
		})]), 'CXER7705')
	}
}
