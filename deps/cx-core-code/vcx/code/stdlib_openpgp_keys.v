module code

// ── cx-stdlib/openpgp: packets and transferable keys (cx-core-code#158) ─────
//
// The packet layer of RFC 4880 §4 (both header formats, partial body lengths)
// and the `keys` verb of openpgp.md §3.2: transferable public and secret keys
// (§11.1, §11.2) read into key maps — the v4 fingerprint and key id (§12.2),
// the user ids whose self-signature verifies, the subkeys whose binding
// signature verifies, the key flags (§5.2.3.21). Signatures verify with
// crypto's RSA PKCS #1 v1.5 and Ed25519 (EdDSA, algorithm 22, over the
// digest). Anything openpgp.md §1 and §4 leave out refuses CXER7701 by name.
import cx
import crypto.sha1
import crypto.sha256
import crypto.sha512
import crypto.ed25519
import time

const openpgp_e_unsupported = 'cx-err:CXER7701'

// the hashed subpackets this reader knows (§5.2.3.1): a critical one outside the set invalidates
// its signature
const openpgp_known_subpackets = [2, 3, 4, 5, 7, 9, 11, 12, 16, 20, 21, 22, 23, 24, 25, 26, 27, 28,
	29, 30, 31, 32, 33]

const openpgp_oid_ed25519 = [u8(0x2B), 0x06, 0x01, 0x04, 0x01, 0xDA, 0x47, 0x0F, 0x01]
const openpgp_oid_cv25519 = [u8(0x2B), 0x06, 0x01, 0x04, 0x01, 0x97, 0x55, 0x01, 0x05, 0x01]

struct PgpError {
	Error
	ecode string
	text  string
	// a capability refusal raised deep in an operation (a v6 signature's salt), answered as the
	// cap gate built it
	denial ?cx.Node
}

fn (e PgpError) msg() string {
	return e.text
}

fn pgp_fail(ecode string, text string) IError {
	name := match ecode {
		openpgp_e_unsupported { 'E_OPENPGP_UNSUPPORTED' }
		openpgp_e_malformed { 'E_OPENPGP_MALFORMED' }
		else { 'E_OPENPGP_OPTION' }
	}
	return PgpError{
		ecode: ecode
		text:  '${name}: ${text}'
	}
}

fn pgp_err_node(e IError) cx.Node {
	if e is PgpError {
		if d := e.denial {
			return d
		}
		return mk_err(e.ecode, e.text)
	}
	return mk_err(openpgp_e_malformed, 'E_OPENPGP_MALFORMED: ${e.msg()}')
}

// PgpPacket is one packet: its tag and its body (partial lengths joined).
struct PgpPacket {
	tag  int
	body []u8
}

// pgp_packets reads a packet sequence (RFC 4880 §4.2).
fn pgp_packets(data []u8) ![]PgpPacket {
	mut out := []PgpPacket{}
	mut i := 0
	for i < data.len {
		h := data[i]
		if h & 0x80 == 0 {
			return pgp_fail(openpgp_e_malformed, 'byte ${i} is not a packet header (bit 7 clear)')
		}
		i++
		if h & 0x40 != 0 {
			tag := int(h & 0x3F)
			mut body := []u8{}
			for {
				if i >= data.len {
					return pgp_fail(openpgp_e_malformed, 'a packet length runs past the input')
				}
				l0 := int(data[i])
				if l0 < 192 {
					i++
					body << pgp_take(data, i, l0)!
					i += l0
					break
				} else if l0 < 224 {
					if i + 1 >= data.len {
						return pgp_fail(openpgp_e_malformed, 'a packet length runs past the input')
					}
					l := ((l0 - 192) << 8) + int(data[i + 1]) + 192
					i += 2
					body << pgp_take(data, i, l)!
					i += l
					break
				} else if l0 == 255 {
					if i + 4 >= data.len {
						return pgp_fail(openpgp_e_malformed, 'a packet length runs past the input')
					}
					l := int(u32(data[i + 1]) << 24 | u32(data[i + 2]) << 16 | u32(data[i + 3]) << 8 | u32(data[i + 4]))
					i += 5
					body << pgp_take(data, i, l)!
					i += l
					break
				} else {
					// a partial body length: 1 << (l0 & 0x1F) octets, more follow
					l := 1 << (l0 & 0x1F)
					i++
					body << pgp_take(data, i, l)!
					i += l
				}
			}
			out << PgpPacket{
				tag:  tag
				body: body
			}
		} else {
			tag := int((h >> 2) & 0x0F)
			lt := h & 0x03
			mut l := 0
			if lt == 0 {
				l = int(pgp_take(data, i, 1)![0])
				i++
			} else if lt == 1 {
				b := pgp_take(data, i, 2)!
				l = int(u32(b[0]) << 8 | u32(b[1]))
				i += 2
			} else if lt == 2 {
				b := pgp_take(data, i, 4)!
				l = int(u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3]))
				i += 4
			} else {
				l = data.len - i
			}
			out << PgpPacket{
				tag:  tag
				body: pgp_take(data, i, l)!
			}
			i += l
		}
	}
	return out
}

fn pgp_take(data []u8, at int, n int) ![]u8 {
	if n < 0 || at < 0 || i64(at) + i64(n) > i64(data.len) {
		return pgp_fail(openpgp_e_malformed, 'a length of ${n} at byte ${at} runs past the input (${data.len})')
	}
	return data[at..at + n].clone()
}

fn pgp_u16(b []u8, at int) !int {
	x := pgp_take(b, at, 2)!
	return int(u32(x[0]) << 8 | u32(x[1]))
}

fn pgp_u32(b []u8, at int) !u32 {
	x := pgp_take(b, at, 4)!
	return u32(x[0]) << 24 | u32(x[1]) << 16 | u32(x[2]) << 8 | u32(x[3])
}

// pgp_mpi reads an MPI at `at` (§3.2): its value bytes and the offset after it.
fn pgp_mpi(b []u8, at int) !([]u8, int) {
	bits := pgp_u16(b, at)!
	n := (bits + 7) / 8
	return pgp_take(b, at + 2, n)!, at + 2 + n
}

// PgpKey is a public key packet's parts (§5.5.2, v4 only).
struct PgpKey {
	version int
	body    []u8
	created u32
	algo    int
	rsa_n   []u8
	rsa_e   []u8
	point   []u8 // Ed25519 / Curve25519: the 32-octet key
	kdf     []u8 // ECDH: the KDF parameters
	fpr     []u8
mut:
	until u64 // the instant the key stops being valid (§5.2.3.6): its expiry or its primary's; 0 never
}

fn pgp_key_of(body []u8) !PgpKey {
	if body.len < 6 {
		return pgp_fail(openpgp_e_malformed, 'a key packet of ${body.len} octets')
	}
	if body[0] != 4 && body[0] != 6 {
		return pgp_fail(openpgp_e_unsupported, 'a version ${body[0]} key packet (versions 4 and 6 are read)')
	}
	version := int(body[0])
	created := pgp_u32(body, 1)!
	algo := int(body[5])
	// version 6 counts its key material (RFC 9580 §5.5.2.3); the fields start after the count
	m0 := if version == 6 { 10 } else { 6 }
	if version == 6 {
		cnt := int(pgp_u32(body, 6)!)
		if i64(cnt) != i64(body.len) - 10 {
			return pgp_fail(openpgp_e_malformed, 'a version 6 key whose material count (${cnt}) is not its length')
		}
	}
	mut k := PgpKey{
		version: version
		body:    body
		created: created
		algo:    algo
		fpr:     pgp_fingerprint(body)
	}
	match algo {
		25, 27 {
			// X25519 and Ed25519 (RFC 9580 §5.5.5.7, §5.5.5.9): the 32-octet key, no MPI
			k = PgpKey{
				...k
				point: pgp_take(body, m0, 32)!
			}
		}
		1, 2, 3 {
			n, at := pgp_mpi(body, m0)!
			e, _ := pgp_mpi(body, at)!
			k = PgpKey{
				...k
				rsa_n: n
				rsa_e: e
			}
		}
		22, 18 {
			if version == 6 {
				return pgp_fail(openpgp_e_unsupported, 'a version 6 key of a legacy Curve25519 algorithm (${algo}); RFC 9580 forbids it')
			}
			ol := int(pgp_take(body, 6, 1)![0])
			oid := pgp_take(body, 7, ol)!
			want := if algo == 22 { openpgp_oid_ed25519 } else { openpgp_oid_cv25519 }
			if oid != want {
				return pgp_fail(openpgp_e_unsupported, 'a ${if algo == 22 { 'EdDSA' } else { 'ECDH' }} key on a curve other than ${if algo == 22 { 'Ed25519' } else { 'Curve25519' }}')
			}
			p, at := pgp_mpi(body, 7 + ol)!
			if p.len != 33 || p[0] != 0x40 {
				return pgp_fail(openpgp_e_malformed, 'an EC point that is not 0x40 followed by 32 octets')
			}
			mut kdf := []u8{}
			if algo == 18 {
				kl := int(pgp_take(body, at, 1)![0])
				kdf = pgp_take(body, at + 1, kl)!
			}
			k = PgpKey{
				...k
				point: p[1..].clone()
				kdf:   kdf
			}
		}
		else {
			return pgp_fail(openpgp_e_unsupported, 'public-key algorithm ${algo} (RSA, X25519, Ed25519 and the legacy ECDH Curve25519 and EdDSA Ed25519 are read)')
		}
	}
	return k
}

// pgp_fingerprint is the v4 fingerprint (§12.2): SHA-1 over 0x99, the two-octet length, the body.
fn pgp_fingerprint(body []u8) []u8 {
	if body.len > 0 && body[0] == 6 {
		// RFC 9580 §5.5.4.3: SHA-256 over 0x9B, the four-octet length, the body
		return sha256.sum256(pgp_key_hashed(body))
	}
	return sha1.sum(pgp_key_hashed(body))
}

// pgp_key_id is a key's 64-bit id: a v4 fingerprint's low 64 bits, a v6 fingerprint's high 64.
fn pgp_key_id(k PgpKey) []u8 {
	if k.version == 6 {
		return k.fpr[0..8].clone()
	}
	return k.fpr[12..].clone()
}

fn pgp_hex(b []u8) string {
	return b.hex().to_upper()
}

// PgpSig is a v4 signature packet's parts (§5.2.3).
struct PgpSig {
	version  int
	salt     []u8
	stype    int
	algo     int
	hash     int
	hashed   []u8 // the octets the trailer covers: version … hashed subpackets
	sub_h    []u8
	sub_u    []u8
	left16   []u8
	mpis     [][]u8
}

fn pgp_sig_of(body []u8) !PgpSig {
	if body.len < 1 || (body[0] != 4 && body[0] != 6) {
		v := if body.len > 0 { body[0] } else { u8(0) }
		return pgp_fail(openpgp_e_unsupported, 'a version ${v} signature (versions 4 and 6 are read)')
	}
	v6 := body[0] == 6
	// v4 counts its subpacket areas in two octets, v6 in four (RFC 9580 §5.2.3)
	w := if v6 { 4 } else { 2 }
	hl := if v6 { int(pgp_u32(body, 4)!) } else { pgp_u16(body, 4)! }
	if hl < 0 {
		return pgp_fail(openpgp_e_malformed, 'a hashed subpacket area past the input')
	}
	sub_h := pgp_take(body, 4 + w, hl)!
	ul := if v6 { int(pgp_u32(body, 4 + w + hl)!) } else { pgp_u16(body, 4 + w + hl)! }
	if ul < 0 {
		return pgp_fail(openpgp_e_malformed, 'an unhashed subpacket area past the input')
	}
	sub_u := pgp_take(body, 4 + 2 * w + hl, ul)!
	at := 4 + 2 * w + hl + ul
	left := pgp_take(body, at, 2)!
	mut p := at + 2
	mut salt := []u8{}
	if v6 {
		sl := int(pgp_take(body, p, 1)![0])
		salt = pgp_take(body, p + 1, sl)!
		p += 1 + sl
	}
	mut mpis := [][]u8{}
	if int(body[2]) == 27 {
		// Ed25519 (RFC 9580 §5.2.3.4): 64 raw octets
		mpis << pgp_take(body, p, 64)!
	} else {
		for p < body.len {
			m, nx := pgp_mpi(body, p)!
			mpis << m
			p = nx
		}
	}
	return PgpSig{
		version: int(body[0])
		salt:    salt
		stype:   int(body[1])
		algo:    int(body[2])
		hash:    int(body[3])
		hashed:  body[0..4 + w + hl].clone()
		sub_h:  sub_h
		sub_u:  sub_u
		left16: left
		mpis:   mpis
	}
}

// pgp_subpackets answers each (type, body) of a subpacket area (§5.2.3.1).
struct PgpSub {
	t    int
	b    []u8
	crit bool
}

fn pgp_subpackets(area []u8) ![]PgpSub {
	mut out := []PgpSub{}
	mut i := 0
	for i < area.len {
		l0 := int(area[i])
		mut l := 0
		if l0 < 192 {
			l = l0
			i++
		} else if l0 < 255 {
			l = ((l0 - 192) << 8) + int(pgp_take(area, i + 1, 1)![0]) + 192
			i += 2
		} else {
			l = int(pgp_u32(area, i + 1)!)
			i += 5
		}
		if l < 1 {
			return pgp_fail(openpgp_e_malformed, 'an empty signature subpacket')
		}
		b := pgp_take(area, i, l)!
		out << PgpSub{
			t:    int(b[0] & 0x7F)
			b:    b[1..].clone()
			crit: b[0] & 0x80 != 0
		}
		i += l
	}
	return out
}

fn pgp_sub(sig PgpSig, t int) ?[]u8 {
	for sp in pgp_subpackets(sig.sub_h) or { return none } {
		if sp.t == t {
			return sp.b
		}
	}
	return none
}

fn pgp_hash_name(h int) !string {
	return match h {
		8 { 'sha256' }
		9 { 'sha384' }
		10 { 'sha512' }
		else { return pgp_fail(openpgp_e_unsupported, 'hash algorithm ${h} (SHA-256, SHA-384 and SHA-512 sign)') }
	}
}

fn pgp_digest(hash string, data []u8) []u8 {
	return match hash {
		'sha384' { sha512.sum384(data) }
		'sha512' { sha512.sum512(data) }
		else { sha256.sum256(data) }
	}
}

// pgp_sig_input is what a v4 signature hashes after the signed data (§5.2.4): the hashed part and
// the trailer 0x04 0xFF and its four-octet length.
fn pgp_sig_input(data []u8, sig PgpSig) []u8 {
	// a v6 signature hashes its salt first (RFC 9580 §5.2.4)
	mut m := sig.salt.clone()
	m << data
	m << sig.hashed
	n := sig.hashed.len
	m << [u8(sig.version), 0xFF, u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
	return m
}

// pgp_key_hashed is a key packet as a certification hashes it (§5.2.4).
fn pgp_key_hashed(body []u8) []u8 {
	if body.len > 0 && body[0] == 6 {
		n := body.len
		mut h := [u8(0x9B), u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
		h << body
		return h
	}
	mut h := [u8(0x99), u8(body.len >> 8), u8(body.len)]
	h << body
	return h
}

// pgp_verify checks a signature over `data` (the signed octets before the hashed part) with `key`.
fn pgp_verify(key PgpKey, sig PgpSig, data []u8) !bool {
	hash := pgp_hash_name(sig.hash)!
	// an unknown critical subpacket makes the signature invalid (§5.2.3.1); a signature past its
	// own expiration (§5.2.3.10) verifies nothing
	for sp in pgp_subpackets(sig.sub_h)! {
		if sp.crit && sp.t !in openpgp_known_subpackets {
			return false
		}
	}
	sexp := pgp_sub_u32(sig, 3)
	if sexp > 0 && pgp_now() > u64(pgp_sub_u32(sig, 2)) + u64(sexp) {
		return false
	}
	input := pgp_sig_input(data, sig)
	digest := pgp_digest(hash, input)
	if digest[0..2] != sig.left16 {
		return false
	}
	if sig.version != key.version {
		return false
	}
	if sig.version == 6 && sig.salt.len != pgp_salt_len(sig.hash) {
		return false
	}
	match key.algo {
		27 {
			if sig.algo != 27 || sig.mpis.len != 1 || sig.mpis[0].len != 64 {
				return false
			}
			return ed25519.verify(ed25519.PublicKey(key.point), digest, sig.mpis[0]) or { false }
		}
		1, 3 {
			if sig.algo !in [1, 3] || sig.mpis.len != 1 {
				return false
			}
			r := crypto_rsa_verify(key.rsa_n, key.rsa_e, input, pgp_left_pad(sig.mpis[0], key.rsa_n.len),
				hash, 'pkcs1-v1_5')
			return !is_err_node(r)
		}
		22 {
			if sig.algo != 22 || sig.mpis.len != 2 {
				return false
			}
			mut rs := pgp_left_pad(sig.mpis[0], 32)
			rs << pgp_left_pad(sig.mpis[1], 32)
			return ed25519.verify(ed25519.PublicKey(key.point), digest, rs) or { false }
		}
		else {
			return false
		}
	}
}

// pgp_salt_len is a v6 signature's salt size for its hash (RFC 9580 Table 23).
fn pgp_salt_len(h int) int {
	return match h {
		8 { 16 }
		9 { 24 }
		10 { 32 }
		else { -1 }
	}
}

fn pgp_left_pad(b []u8, n int) []u8 {
	if b.len >= n {
		return b.clone()
	}
	mut out := []u8{len: n - b.len}
	out << b
	return out
}

// pgp_flags reads a key's usage from a signature's key flags subpacket (§5.2.3.21).
fn pgp_flags(sig PgpSig) []string {
	f := pgp_sub(sig, 27) or { return []string{} }
	if f.len == 0 {
		return []string{}
	}
	mut out := []string{}
	if f[0] & 0x01 != 0 {
		out << 'certify'
	}
	if f[0] & 0x02 != 0 {
		out << 'sign'
	}
	if f[0] & 0x0C != 0 {
		out << 'encrypt'
	}
	return out
}

fn pgp_algo_atom(k PgpKey) string {
	return match k.algo {
		1, 2, 3 { 'rsa' }
		18 { 'ecdh-cv25519' }
		25 { 'x25519' }
		27 { 'ed25519' }
		else { 'eddsa-ed25519' }
	}
}

fn pgp_key_map(k PgpKey, uids []string, usage []string, subkeys []cx.Node, secret bool, packets []u8, primary bool) cx.Node {
	return pgp_key_map_r(k, uids, usage, subkeys, secret, packets, primary, false)
}

fn pgp_key_map_r(k PgpKey, uids []string, usage []string, subkeys []cx.Node, secret bool, packets []u8, primary bool, revoked bool) cx.Node {
	mut ents := []MapNativeEntry{}
	ents << pgp_ent('fingerprint', cx.mk_string(pgp_hex(k.fpr)))
	ents << pgp_ent('key-id', cx.mk_string(pgp_hex(pgp_key_id(k))))
	ents << pgp_ent('algorithm', cx.mk_atom(pgp_algo_atom(k)) or { cx.mk_string(pgp_algo_atom(k)) })
	ents << pgp_ent('bits', cx.mk_int(if k.algo in [1, 2, 3] { i64(pgp_bits(k.rsa_n)) } else { i64(255) }))
	ents << pgp_ent('created', time_datetime_node(time.unix(i64(k.created)).format_rfc3339().all_before('.') + 'Z'))
	if primary {
		ents << pgp_ent('user-ids', fp_mk_seq(uids.map(cx.mk_string(it))))
	}
	ents << pgp_ent('usage', fp_mk_seq(usage.map(cx.mk_atom(it) or { cx.mk_string(it) })))
	if primary {
		ents << pgp_ent('subkeys', fp_mk_seq(subkeys))
		ents << pgp_ent('secret', cx.mk_bool(secret))
		ents << pgp_ent('revoked', cx.mk_bool(revoked))
		ents << pgp_ent('packets', crypto_bytes_node(packets))
	}
	return map_native_rebuild(ents)
}

fn pgp_ent(k string, v cx.Node) MapNativeEntry {
	return MapNativeEntry{
		kind:  'string'
		image: k
		value: v
	}
}

fn pgp_bits(n []u8) int {
	if n.len == 0 {
		return 0
	}
	mut top := n[0]
	mut b := 0
	for top != 0 {
		b++
		top >>= 1
	}
	return (n.len - 1) * 8 + b
}

// pgp_public_body answers a secret key packet's public part (§5.5.3): the version, time,
// algorithm and public key fields, up to where the secret-key material begins.
fn pgp_public_body(body []u8) ![]u8 {
	if body.len < 6 || (body[0] != 4 && body[0] != 6) {
		return pgp_fail(openpgp_e_unsupported, 'a secret key packet that is not version 4 or 6')
	}
	if body[0] == 6 {
		// RFC 9580 §5.5.2.3: the public material is counted
		cnt := i64(pgp_u32(body, 6)!)
		if cnt < 0 || 10 + cnt > i64(body.len) {
			return pgp_fail(openpgp_e_malformed, 'a version 6 key whose material count runs past the packet')
		}
		return pgp_take(body, 0, 10 + int(cnt))!
	}
	mut at := 6
	match int(body[5]) {
		1, 2, 3 {
			_, a1 := pgp_mpi(body, at)!
			_, a2 := pgp_mpi(body, a1)!
			at = a2
		}
		25, 27 {
			at = 6 + 32
		}
		22, 18 {
			ol := int(pgp_take(body, 6, 1)![0])
			_, a1 := pgp_mpi(body, 7 + ol)!
			at = a1
			if body[5] == 18 {
				at += 1 + int(pgp_take(body, at, 1)![0])
			}
		}
		else {
			return pgp_fail(openpgp_e_unsupported, 'public-key algorithm ${body[5]} (RSA, X25519, Ed25519 and the legacy ECDH Curve25519 and EdDSA Ed25519 are read)')
		}
	}
	return pgp_take(body, 0, at)!
}


// pgp_packet_bytes writes a packet in the new format (§4.2.2).
fn pgp_packet_bytes(tag int, body []u8) []u8 {
	mut out := [u8(0xC0 | tag)]
	n := body.len
	if n < 192 {
		out << u8(n)
	} else if n < 8384 {
		m := n - 192
		out << u8((m >> 8) + 192)
		out << u8(m & 0xFF)
	} else {
		out << [u8(0xFF), u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
	}
	out << body
	return out
}

// pgp_ring_bytes reads a ring argument: bytes, or an armored string.
fn pgp_ring_bytes(n cx.Node) ![]u8 {
	m := meta_unwrap(n)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		a := openpgp_dearmor([m])
		if is_err_node(a) {
			return pgp_fail(openpgp_e_malformed, 'the armored key ring does not read')
		}
		return crypto_arg_bytes(similar_opt_get(a, 'data') or { cx.mk_null() }) or { []u8{} }
	}
	if inner := secret_consume(m) {
		return pgp_ring_bytes(inner)
	}
	if b := crypto_arg_bytes(m) {
		return b
	}
	return pgp_fail(openpgp_e_malformed, 'a key ring must be bytes or an armored string')
}

fn openpgp_keys(args []cx.Node) cx.Node {
	data := pgp_ring_bytes(args[0]) or { return pgp_err_node(err) }
	keys := pgp_keys(data) or { return pgp_err_node(err) }
	return fp_mk_seq(keys)
}

// ── verify (openpgp.md §3.5) ─────────────────────────────────────────────

const openpgp_e_bad_signature = 'cx-err:CXER7706'

// pgp_candidate_keys reads every key packet `keys` holds — a key map (its packets), a ring (bytes
// or armor), or a sequence of either — primary keys and subkeys alike.
fn pgp_candidate_keys(keys cx.Node) ![]PgpKey {
	m := meta_unwrap(keys)
	mut items := []cx.Node{}
	if ckey_is_collection(m) {
		items = iterate(m)
	} else {
		items = [m]
	}
	mut out := []PgpKey{}
	for it in items {
		im := meta_unwrap(it)
		ring := if im.is_map_node() {
			crypto_arg_bytes(similar_opt_get(im, 'packets') or { cx.mk_null() }) or {
				return pgp_fail(openpgp_e_malformed, 'a key map without its packets')
			}
		} else {
			pgp_ring_bytes(im)!
		}
		out << pgp_ring_keys(ring)!
	}
	return out
}

fn pgp_sig_bytes(n cx.Node) ![]u8 {
	m := meta_unwrap(n)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		return pgp_ring_bytes(m)!
	}
	return crypto_arg_bytes(m) or { return pgp_fail(openpgp_e_malformed, 'a signature must be bytes or an armored string') }
}

// pgp_canonical_text is a text signature's input (§5.2.1, type 0x01): line ends as CR LF.
fn pgp_canonical_text(data []u8) []u8 {
	return data.bytestr().replace('\r\n', '\n').replace('\n', '\r\n').bytes()
}

fn pgp_bad_sig(text string) cx.Node {
	return mk_err(openpgp_e_bad_signature, 'E_OPENPGP_BAD_SIGNATURE: [\$openpgp:verify] ${text}')
}

fn openpgp_verify(args []cx.Node) cx.Node {
	dm := meta_unwrap(args[0])
	data := crypto_arg_bytes(dm) or { return mk_err('cx-err:CXER0100', '[\$openpgp:verify] data must be bytes or a string') }
	keys := pgp_candidate_keys(args[2]) or { return pgp_err_node(err) }
	mut signed := data.clone()
	mut sig := PgpSig{}
	if is_null_cell(args[1]) {
		// a signed message: its literal data and its signature (openpgp.md §3.5)
		lit := pgp_message(pgp_sig_bytes(args[0]) or { return pgp_err_node(err) }) or {
			return pgp_err_node(err)
		}
		if lit.sigs.len == 0 {
			return pgp_fail_node(openpgp_e_malformed, 'a message without a signature')
		}
		signed = lit.data.clone()
		sig = lit.sigs[0]
	} else {
		sig_bytes := pgp_sig_bytes(args[1]) or { return pgp_err_node(err) }
		packets := pgp_packets(sig_bytes) or { return pgp_err_node(err) }
		sigs := packets.filter(it.tag == 2)
		if sigs.len == 0 {
			return pgp_fail_node(openpgp_e_malformed, 'no signature packet')
		}
		sig = pgp_sig_of(sigs[0].body) or { return pgp_err_node(err) }
	}
	if sig.stype !in [0x00, 0x01] {
		return pgp_bad_sig('a signature of type 0x${sig.stype:02x}, not a binary (0x00) or text (0x01) document')
	}
	_ := pgp_hash_name(sig.hash) or { return pgp_bad_sig(err.msg()) }
	issuer_fpr := pgp_sub(sig, 33) or { []u8{} }
	mut issuer_id := pgp_sub(sig, 16) or { []u8{} }
	if issuer_id.len == 0 {
		for sp in pgp_subpackets(sig.sub_u) or { []PgpSub{} } {
			if sp.t == 16 {
				issuer_id = sp.b.clone()
			}
		}
	}
	input := if sig.stype == 0x01 { pgp_canonical_text(signed) } else { signed }
	for k in keys {
		if issuer_fpr.len in [21, 33] && issuer_fpr[1..] != k.fpr {
			continue
		}
		if issuer_fpr.len !in [21, 33] && issuer_id.len == 8 && issuer_id != pgp_key_id(k) {
			continue
		}
		if pgp_verify(k, sig, input) or { false } {
			if pgp_expired_at(k, sig) {
				return pgp_bad_sig('the signature was made after its key ${pgp_hex(k.fpr)} expired')
			}
			return pgp_verified_map(k, sig)
		}
	}
	return pgp_bad_sig('the signature does not verify with any key given')
}

fn pgp_fail_node(ecode string, text string) cx.Node {
	return pgp_err_node(pgp_fail(ecode, text))
}

// pgp_verified_map is verify's answer for a signature `k` verified.
fn pgp_verified_map(k PgpKey, sig PgpSig) cx.Node {
	created := pgp_sub(sig, 2) or { [u8(0), 0, 0, 0] }
	secs := if created.len == 4 { i64(pgp_u32(created, 0) or { 0 }) } else { i64(0) }
	hash := pgp_hash_name(sig.hash) or { 'sha256' }
	return map_native_rebuild([
		pgp_ent('verified', cx.mk_bool(true)),
		pgp_ent('fingerprint', cx.mk_string(pgp_hex(k.fpr))),
		pgp_ent('key-id', cx.mk_string(pgp_hex(pgp_key_id(k)))),
		pgp_ent('created', time_datetime_node(time.unix(secs).format_rfc3339().all_before('.') + 'Z')),
		pgp_ent('hash', cx.mk_atom(hash) or { cx.mk_string(hash) }),
	])
}


fn pgp_sub_u32(sig PgpSig, t int) u32 {
	b := pgp_sub(sig, t) or { return 0 }
	if b.len != 4 {
		return 0
	}
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

// pgp_expired_at reports whether `k` had expired when `sig` was made.
fn pgp_expired_at(k PgpKey, sig PgpSig) bool {
	return k.until > 0 && u64(pgp_sub_u32(sig, 2)) > k.until
}
