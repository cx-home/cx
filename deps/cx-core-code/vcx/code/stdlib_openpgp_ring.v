module code

// ── cx-stdlib/openpgp: a key ring's validated keys (cx-core-code#158) ───────
//
// One reading of a transferable key (RFC 4880 §11.1, §11.2) that every verb shares, so `keys`,
// `verify`, `encrypt` and `sign` agree on which keys a ring holds: a user id counts under a
// certification by its primary key that verifies; a subkey counts under a binding signature that
// verifies, and a signing subkey also needs the primary-key binding signature it embeds (§5.2.1,
// type 0x19); a key revocation (0x20) or subkey revocation (0x28) that verifies withdraws its key;
// the key flags and the key expiration come from the newest verifying self-signature (§5.2.3.6,
// §5.2.3.21). A subkey of an unsupported algorithm is left out; a primary key of one refuses
// CXER7701 (openpgp.md §3.2).
import cx
import time

// PgpRingKey is one validated primary key and its validated subkeys.
struct PgpRingKey {
mut:
	key     PgpKey
	uids    []string
	flags   []string
	revoked bool
	secret  bool
	subs    []PgpRingSub
	packets []u8
}

struct PgpRingSub {
mut:
	key     PgpKey
	flags   []string
	backsig bool
	revoked bool
	packets []u8
}

// pgp_until answers the instant a key stops being valid: its own expiry or its primary's, 0 none.
fn pgp_until(created u32, expires u32, primary_until u64) u64 {
	own := if expires > 0 { u64(created) + u64(expires) } else { u64(0) }
	if own == 0 {
		return primary_until
	}
	if primary_until == 0 || own < primary_until {
		return own
	}
	return primary_until
}

// pgp_valid_at reports whether a key is usable at `t` (seconds since the epoch).
fn pgp_valid_at(k PgpKey, revoked bool, t u64) bool {
	return !revoked && (k.until == 0 || t <= k.until)
}

fn pgp_now() u64 {
	return u64(time.now().unix())
}

// pgp_embedded_backsig verifies the 0x19 signature a signing subkey's binding embeds (§5.2.3.26).
fn pgp_embedded_backsig(binding PgpSig, primary PgpKey, sub PgpKey) bool {
	mut areas := [binding.sub_h, binding.sub_u]
	for area in areas {
		for sp in pgp_subpackets(area) or { []PgpSub{} } {
			if sp.t != 32 {
				continue
			}
			es := pgp_sig_of(sp.b) or { continue }
			if es.stype != 0x19 {
				continue
			}
			mut d := pgp_key_hashed(primary.body)
			d << pgp_key_hashed(sub.body)
			if pgp_verify(sub, es, d) or { false } {
				return true
			}
		}
	}
	return false
}

// pgp_ring reads every transferable key of a ring (bytes), validated as this file says.
fn pgp_ring(ring []u8) ![]PgpRingKey {
	packets := pgp_packets(ring)!
	mut out := []PgpRingKey{}
	mut i := 0
	for i < packets.len {
		p := packets[i]
		if p.tag in [10, 12] || p.tag >= 60 {
			i++
			continue
		}
		if p.tag !in [6, 5] {
			return pgp_fail(openpgp_e_malformed, 'a key ring item that starts with packet tag ${p.tag}, not a key')
		}
		pubbody := if p.tag == 5 { pgp_public_body(p.body)! } else { p.body }
		mut rk := PgpRingKey{
			key:    pgp_key_of(pubbody)!
			secret: p.tag == 5
		}
		primary := rk.key
		i++
		mut newest := u32(0)
		mut expires := u32(0)
		mut have_self := false
		mut cur_uid := []u8{}
		mut uid_pkts := []u8{}
		mut uid_ok := false
		mut in_uid := false
		mut sub := PgpRingSub{}
		mut in_sub := false
		mut sub_ok := false
		mut sub_newest := u32(0)
		mut sub_expires := u32(0)
		mut sub_skip := false
		mut subs_raw := []PgpRingSub{}
		mut sub_exp := []u32{}
		mut body_pkts := pgp_packet_bytes(6, pubbody)
		for i < packets.len && packets[i].tag !in [6, 5] {
			q := packets[i]
			i++
			match q.tag {
				13, 17 {
					if in_uid && uid_ok {
						body_pkts << uid_pkts
					}
					if in_sub && sub_ok && !sub_skip {
						subs_raw << sub
						sub_exp << sub_expires
					}
					in_sub = false
					in_uid = true
					uid_ok = false
					cur_uid = if q.tag == 13 { q.body.clone() } else { []u8{} }
					uid_pkts = pgp_packet_bytes(q.tag, q.body)
				}
				14, 7 {
					if in_uid && uid_ok {
						body_pkts << uid_pkts
					}
					if in_sub && sub_ok && !sub_skip {
						subs_raw << sub
						sub_exp << sub_expires
					}
					in_uid = false
					in_sub = true
					sub_ok = false
					sub_newest = 0
					sub_expires = 0
					sb := if q.tag == 7 { pgp_public_body(q.body) or { []u8{} } } else { q.body }
					k := pgp_key_of(sb) or {
						sub_skip = true
						continue
					}
					sub_skip = false
					sub = PgpRingSub{
						key:     k
						packets: pgp_packet_bytes(14, sb)
					}
				}
				2 {
					sig := pgp_sig_of(q.body) or { continue }
					created := pgp_sub_u32(sig, 2)
					if in_sub {
						if sub_skip {
							continue
						}
						mut d := pgp_key_hashed(primary.body)
						d << pgp_key_hashed(sub.key.body)
						if sig.stype == 0x18 && (pgp_verify(primary, sig, d) or { false }) {
							sub.packets << pgp_packet_bytes(2, q.body)
							sub_ok = true
							if created >= sub_newest {
								sub_newest = created
								sub.flags = pgp_flags(sig)
								sub_expires = pgp_sub_u32(sig, 9)
								sub.backsig = pgp_embedded_backsig(sig, primary, sub.key)
							}
						} else if sig.stype == 0x28 && (pgp_verify(primary, sig, d) or { false }) {
							sub.revoked = true
							sub.packets << pgp_packet_bytes(2, q.body)
						}
					} else if in_uid && sig.stype in [0x10, 0x11, 0x12, 0x13] {
						mut d := pgp_key_hashed(primary.body)
						d << [u8(0xB4), u8(cur_uid.len >> 24), u8(cur_uid.len >> 16), u8(cur_uid.len >> 8),
							u8(cur_uid.len)]
						d << cur_uid
						if pgp_verify(primary, sig, d) or { false } {
							if !uid_ok && cur_uid.len > 0 {
								u := cur_uid.bytestr()
								if u !in rk.uids {
									rk.uids << u
								}
							}
							uid_ok = true
							uid_pkts << pgp_packet_bytes(2, q.body)
							if created >= newest {
								newest = created
								rk.flags = pgp_flags(sig)
								expires = pgp_sub_u32(sig, 9)
								have_self = true
							}
						}
					} else if !in_uid && sig.stype in [0x1F, 0x20] {
						if pgp_verify(primary, sig, pgp_key_hashed(primary.body)) or { false } {
							body_pkts << pgp_packet_bytes(2, q.body)
							if sig.stype == 0x20 {
								rk.revoked = true
							} else if created >= newest {
								newest = created
								rk.flags = pgp_flags(sig)
								expires = pgp_sub_u32(sig, 9)
								have_self = true
							}
						}
					}
				}
				else {}
			}
		}
		if in_uid && uid_ok {
			body_pkts << uid_pkts
		}
		if in_sub && sub_ok && !sub_skip {
			subs_raw << sub
			sub_exp << sub_expires
		}
		_ = have_self
		rk.key.until = pgp_until(rk.key.created, expires, 0)
		for k, s in subs_raw {
			mut s2 := s
			s2.key.until = pgp_until(s.key.created, sub_exp[k], rk.key.until)
			body_pkts << s2.packets
			rk.subs << s2
		}
		rk.packets = body_pkts
		out << rk
	}
	return out
}

// pgp_ring_keys answers the keys of a ring that may verify a signature: each primary key, and each
// subkey bound with a signing flag and its embedded back-signature; revoked keys left out.
fn pgp_ring_keys(ring []u8) ![]PgpKey {
	mut out := []PgpKey{}
	for rk in pgp_ring(ring)! {
		if rk.revoked {
			continue
		}
		out << rk.key
		for s in rk.subs {
			if !s.revoked && 'sign' in s.flags && s.backsig {
				out << s.key
			}
		}
	}
	return out
}

// pgp_capable answers the keys of a ring usable now for `want` (:encrypt or :sign): the bound
// subkeys whose flags name it, newest first, then the primary key when its flags name it.
fn pgp_capable(ring []u8, want string) ![]PgpPicked {
	now := pgp_now()
	mut out := []PgpPicked{}
	for rk in pgp_ring(ring)! {
		if !pgp_valid_at(rk.key, rk.revoked, now) {
			continue
		}
		mut subs := rk.subs.filter(want in it.flags && pgp_valid_at(it.key, it.revoked, now)
			&& (want != 'sign' || it.backsig))
		subs.sort(a.key.created > b.key.created)
		for s in subs {
			out << PgpPicked{
				key:   s.key
				flags: s.flags.clone()
			}
		}
		if want in rk.flags {
			out << PgpPicked{
				key:   rk.key
				flags: rk.flags.clone()
			}
		}
	}
	return out
}

// pgp_keys answers the key maps of `keys` (openpgp.md §3.2).
fn pgp_keys(data []u8) ![]cx.Node {
	mut out := []cx.Node{}
	for rk in pgp_ring(data)! {
		subs := rk.subs.filter(!it.revoked).map(pgp_key_map(it.key, []string{}, it.flags, []cx.Node{},
			false, []u8{}, false))
		out << pgp_key_map_r(rk.key, rk.uids, rk.flags, subs, rk.secret, rk.packets, true, rk.revoked)
	}
	return out
}
