module code

// ── cx-stdlib/openpgp: the AEAD modes of RFC 9580 (cx-core-code#158) ───────
//
// openpgp.md §9: EAX (RFC 9580 §5.13.3, the EAX of Bellare, Rogaway and Wagner over AES's CMAC),
// OCB (RFC 7253, 128-bit tags, the 15-octet nonce RFC 9580 §5.13.4 uses) and GCM (crypto's
// aes_gcm_open, a 12-octet nonce). Each opens a ciphertext with its 16-octet tag and checks the
// tag before it answers any plaintext; each seals the same way.
import crypto.aes
import crypto.cipher

const pgp_aead_eax = 1
const pgp_aead_ocb = 2
const pgp_aead_gcm = 3

// pgp_aead_nonce_len is the nonce size of an AEAD algorithm (RFC 9580 Table 25).
fn pgp_aead_nonce_len(a int) !int {
	return match a {
		pgp_aead_eax { 16 }
		pgp_aead_ocb { 15 }
		pgp_aead_gcm { 12 }
		else { return pgp_fail(openpgp_e_unsupported, 'AEAD algorithm ${a} (EAX, OCB and GCM are read)') }
	}
}

fn pgp_xor16(a []u8, b []u8) []u8 {
	mut out := []u8{len: 16}
	for i in 0 .. 16 {
		out[i] = a[i] ^ b[i]
	}
	return out
}

// pgp_dbl is doubling in GF(2^128) as CMAC and OCB define it.
fn pgp_dbl(s []u8) []u8 {
	mut out := []u8{len: 16}
	carry := s[0] >> 7
	for i in 0 .. 15 {
		out[i] = (s[i] << 1) | (s[i + 1] >> 7)
	}
	out[15] = s[15] << 1
	if carry == 1 {
		out[15] ^= 0x87
	}
	return out
}

fn pgp_enc_block(c cipher.Block, b []u8) []u8 {
	mut out := []u8{len: 16}
	c.encrypt(mut out, b)
	return out
}

fn pgp_dec_block(c cipher.Block, b []u8) []u8 {
	mut out := []u8{len: 16}
	c.decrypt(mut out, b)
	return out
}

// ── EAX ──

// pgp_cmac_t is OMAC^t_K(M): CMAC over the block [t]_16 followed by M.
fn pgp_cmac_t(c cipher.Block, t u8, m []u8) []u8 {
	l := pgp_enc_block(c, []u8{len: 16})
	k1 := pgp_dbl(l)
	k2 := pgp_dbl(k1)
	mut msg := []u8{len: 16}
	msg[15] = t
	msg << m
	// msg is never empty: the [t] block leads it
	full := msg.len % 16 == 0
	mut last := []u8{}
	n := (msg.len + 15) / 16
	start := (n - 1) * 16
	if full {
		last = pgp_xor16(msg[start..start + 16], k1)
	} else {
		mut pad := msg[start..].clone()
		pad << u8(0x80)
		for pad.len < 16 {
			pad << u8(0)
		}
		last = pgp_xor16(pad, k2)
	}
	mut x := []u8{len: 16}
	for i in 0 .. n - 1 {
		x = pgp_enc_block(c, pgp_xor16(x, msg[i * 16..i * 16 + 16]))
	}
	return pgp_enc_block(c, pgp_xor16(x, last))
}

fn pgp_ctr(c cipher.Block, iv []u8, data []u8) []u8 {
	mut ctr := iv.clone()
	mut out := []u8{len: data.len}
	mut i := 0
	for i < data.len {
		ks := pgp_enc_block(c, ctr)
		n := if data.len - i < 16 { data.len - i } else { 16 }
		for j in 0 .. n {
			out[i + j] = data[i + j] ^ ks[j]
		}
		i += n
		for k := 15; k >= 0; k-- {
			ctr[k]++
			if ctr[k] != 0 {
				break
			}
		}
	}
	return out
}

fn pgp_eax_tag(c cipher.Block, nonce []u8, ad []u8, ct []u8) ([]u8, []u8) {
	n := pgp_cmac_t(c, 0, nonce)
	h := pgp_cmac_t(c, 1, ad)
	cm := pgp_cmac_t(c, 2, ct)
	mut tag := []u8{len: 16}
	for i in 0 .. 16 {
		tag[i] = n[i] ^ h[i] ^ cm[i]
	}
	return n, tag
}

// ── OCB (RFC 7253, TAGLEN 128) ──

struct PgpOcb {
	c     cipher.Block
	lstar []u8
	ldol  []u8
mut:
	l []([]u8)
}

fn pgp_ocb_new(c cipher.Block) PgpOcb {
	ls := pgp_enc_block(c, []u8{len: 16})
	ld := pgp_dbl(ls)
	return PgpOcb{
		c:     c
		lstar: ls
		ldol:  ld
		l:     [pgp_dbl(ld)]
	}
}

fn (mut o PgpOcb) li(i int) []u8 {
	for o.l.len <= i {
		o.l << pgp_dbl(o.l[o.l.len - 1])
	}
	return o.l[i]
}

fn pgp_ntz(i int) int {
	mut n := 0
	mut x := i
	for x & 1 == 0 {
		x >>= 1
		n++
	}
	return n
}

fn (mut o PgpOcb) offset0(nonce []u8) []u8 {
	mut nb := []u8{len: 16}
	// 0^7 || zeros || 1 || N for a 128-bit tag
	nb[15 - nonce.len] = 0x01
	for i, b in nonce {
		nb[16 - nonce.len + i] = b
	}
	bottom := int(nb[15] & 0x3F)
	mut top := nb.clone()
	top[15] &= 0xC0
	ktop := pgp_enc_block(o.c, top)
	mut stretch := ktop.clone()
	for i in 0 .. 8 {
		stretch << (ktop[i] ^ ktop[i + 1])
	}
	// Offset_0 = Stretch[1+bottom .. 128+bottom] (bits)
	byte_shift := bottom / 8
	bit_shift := bottom % 8
	mut off := []u8{len: 16}
	for i in 0 .. 16 {
		hi := stretch[i + byte_shift]
		lo := stretch[i + byte_shift + 1]
		off[i] = if bit_shift == 0 { hi } else { (hi << bit_shift) | (lo >> (8 - bit_shift)) }
	}
	return off
}

fn (mut o PgpOcb) hash(ad []u8) []u8 {
	mut sum := []u8{len: 16}
	mut off := []u8{len: 16}
	m := ad.len / 16
	for i in 1 .. m + 1 {
		off = pgp_xor16(off, o.li(pgp_ntz(i)))
		sum = pgp_xor16(sum, pgp_enc_block(o.c, pgp_xor16(ad[(i - 1) * 16..i * 16], off)))
	}
	if ad.len % 16 != 0 {
		off = pgp_xor16(off, o.lstar)
		mut pad := ad[m * 16..].clone()
		pad << u8(0x80)
		for pad.len < 16 {
			pad << u8(0)
		}
		sum = pgp_xor16(sum, pgp_enc_block(o.c, pgp_xor16(pad, off)))
	}
	return sum
}

// pgp_ocb runs OCB over `data`: encrypting (decrypt false) or decrypting; answers the output and
// the tag (computed over the plaintext either way).
fn (mut o PgpOcb) run(nonce []u8, ad []u8, data []u8, decrypt bool) ([]u8, []u8) {
	mut off := o.offset0(nonce)
	mut check := []u8{len: 16}
	mut out := []u8{len: data.len}
	m := data.len / 16
	for i in 1 .. m + 1 {
		off = pgp_xor16(off, o.li(pgp_ntz(i)))
		blk := data[(i - 1) * 16..i * 16]
		if decrypt {
			p := pgp_xor16(off, pgp_dec_block(o.c, pgp_xor16(blk, off)))
			for j in 0 .. 16 {
				out[(i - 1) * 16 + j] = p[j]
			}
			check = pgp_xor16(check, p)
		} else {
			cb := pgp_xor16(off, pgp_enc_block(o.c, pgp_xor16(blk, off)))
			for j in 0 .. 16 {
				out[(i - 1) * 16 + j] = cb[j]
			}
			check = pgp_xor16(check, blk)
		}
	}
	rest := data.len - m * 16
	if rest > 0 {
		off = pgp_xor16(off, o.lstar)
		pad := pgp_enc_block(o.c, off)
		mut p := []u8{len: 16}
		for j in 0 .. rest {
			out[m * 16 + j] = data[m * 16 + j] ^ pad[j]
			p[j] = if decrypt { out[m * 16 + j] } else { data[m * 16 + j] }
		}
		p[rest] = 0x80
		check = pgp_xor16(check, p)
	}
	tag := pgp_xor16(pgp_enc_block(o.c, pgp_xor16(pgp_xor16(check, off), o.ldol)), o.hash(ad))
	return out, tag
}

// pgp_aead_open decrypts `ct` (its tag the last 16 octets) under `algo`; none when the tag fails.
fn pgp_aead_open(algo int, key []u8, nonce []u8, ad []u8, ct_tag []u8) ?[]u8 {
	if ct_tag.len < 16 {
		return none
	}
	ct := ct_tag[0..ct_tag.len - 16]
	tag := ct_tag[ct_tag.len - 16..]
	c := aes.new_cipher(key)
	match algo {
		pgp_aead_eax {
			n, want := pgp_eax_tag(c, nonce, ad, ct)
			if !crypto_ct_equal(want, tag) {
				return none
			}
			return pgp_ctr(c, n, ct)
		}
		pgp_aead_ocb {
			mut o := pgp_ocb_new(c)
			p, want := o.run(nonce, ad, ct, true)
			if !crypto_ct_equal(want, tag) {
				return none
			}
			return p
		}
		pgp_aead_gcm {
			p, ok := aes_gcm_open(key, nonce, ct, tag, ad) or { return none }
			if !ok {
				return none
			}
			return p
		}
		else {
			return none
		}
	}
}

// pgp_aead_seal encrypts `pt` under `algo`, the 16-octet tag appended.
fn pgp_aead_seal(algo int, key []u8, nonce []u8, ad []u8, pt []u8) ![]u8 {
	c := aes.new_cipher(key)
	match algo {
		pgp_aead_eax {
			n := pgp_cmac_t(c, 0, nonce)
			ct := pgp_ctr(c, n, pt)
			_, tag := pgp_eax_tag(c, nonce, ad, ct)
			mut out := ct.clone()
			out << tag
			return out
		}
		pgp_aead_ocb {
			mut o := pgp_ocb_new(c)
			ct, tag := o.run(nonce, ad, pt, false)
			mut out := ct.clone()
			out << tag
			return out
		}
		pgp_aead_gcm {
			ct, tag := aes_gcm_seal(key, nonce, pt, ad) or {
				return pgp_fail(openpgp_e_malformed, 'GCM sealing failed')
			}
			mut out := ct.clone()
			out << tag
			return out
		}
		else {
			return pgp_fail(openpgp_e_unsupported, 'AEAD algorithm ${algo}')
		}
	}
}
