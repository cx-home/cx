module cxnet

import code { mk_err }
import cx

// stdlib_net_ip — the PURE value-level IP and CIDR helpers of cx-platform/net
// (#1087, RULED: 1087-a).
//
// Nothing here opens a socket, reads a clock or asks for a capability: every
// verb is a function from text to text or to a boolean, which is why they sit
// beside `net-parse-addr` (net.md's other pure pair) and outside
// `net_gated_prims`. They exist because an allowlist, an ACL or a piece of ops
// tooling has no way today to ask "is this address inside that network" without
// writing the arithmetic by hand, in a place where getting it wrong is a
// security defect rather than a wrong answer.
//
// ONE INTERNAL FORM. Every address becomes a 16-byte big-endian value plus a
// flag saying whether it was written as v4. That is not an implementation
// convenience — it is what makes `::ffff:192.0.2.1` and `192.0.2.1` compare
// equal, and what lets one containment routine serve both families. The flag
// only decides how the value is RENDERED back and what a prefix is measured
// against (32 bits for v4, 128 for v6).
//
// CLASSIFICATION IS A TABLE, NOT A CHAIN OF IFS (1087-a, explicitly). The
// special-purpose ranges are the rows of `ip_special_ranges` below, each with
// the registry name a reader can look up, and both `ip-is-private` and
// `ip-is-loopback` are one pass over that table. A range added to the table is
// a range both verbs honour; there is nowhere else to edit and nowhere for the
// two verbs to disagree. net.md §3.1.1 carries the same table as prose and the
// fn-docs cite it.
//
// REFUSALS use net's own band, `CXER4500 E_NET_ADDR_INVALID` (§8) — the row
// that already means "malformed address". No code is invented: the band
// 4500–4524 is fully allocated, and a malformed IP literal is what that row
// describes.

// IpVal — one address in the one internal form.
struct IpVal {
mut:
	b  [16]u8 // big-endian; a v4 address sits in the v4-mapped slot 10..15
	v4 bool   // written as, and rendered back as, IPv4
}

// CidrVal — an address with a prefix length, in that address's own family.
struct CidrVal {
mut:
	ip     IpVal
	prefix int // 0..32 for v4, 0..128 for v6
}

// ── the classification table (1087-a: DATA, not control flow) ───────────────
//
// `name` is the registry name so a reader can look the row up; `private` and
// `loopback` say which verb the row answers for. A row is a CIDR in the same
// text form a caller would write, parsed once at first use — so the table
// cannot drift from the parser it is read by.
struct SpecialRange {
	cidr     string
	name     string
	private  bool
	loopback bool
}

const ip_special_ranges = [
	// IPv4 (RFC 1918 private use, RFC 5735/6598, RFC 3927 link-local)
	SpecialRange{'10.0.0.0/8', 'RFC 1918 private-use', true, false},
	SpecialRange{'172.16.0.0/12', 'RFC 1918 private-use', true, false},
	SpecialRange{'192.168.0.0/16', 'RFC 1918 private-use', true, false},
	SpecialRange{'100.64.0.0/10', 'RFC 6598 shared address space', true, false},
	SpecialRange{'169.254.0.0/16', 'RFC 3927 link-local', true, false},
	SpecialRange{'127.0.0.0/8', 'RFC 1122 loopback', true, true},
	// IPv6 (RFC 4193 unique-local, RFC 4291 link-local and loopback)
	SpecialRange{'fc00::/7', 'RFC 4193 unique-local', true, false},
	SpecialRange{'fe80::/10', 'RFC 4291 link-local unicast', true, false},
	SpecialRange{'::1/128', 'RFC 4291 loopback', true, true},
]

// ── parsing ─────────────────────────────────────────────────────────────────

// ip_parse_v4 reads a dotted quad. STRICT: exactly four decimal octets, each
// 0..255, no leading zeros (`010.0.0.1` is refused rather than read as octal —
// the ambiguity is a documented source of allowlist bypasses), no spaces.
fn ip_parse_v4(s string) ?IpVal {
	parts := s.split('.')
	if parts.len != 4 {
		return none
	}
	mut out := IpVal{
		v4: true
	}
	// the v4-mapped prefix, so one containment routine serves both families
	out.b[10] = 0xff
	out.b[11] = 0xff
	for i, p in parts {
		if p.len == 0 || p.len > 3 {
			return none
		}
		if p.len > 1 && p[0] == `0` {
			return none
		}
		mut n := 0
		for c in p {
			if c < `0` || c > `9` {
				return none
			}
			n = n * 10 + int(c - `0`)
		}
		if n > 255 {
			return none
		}
		out.b[12 + i] = u8(n)
	}
	return out
}

// ip_parse_v6 reads an IPv6 literal, including `::` compression and a trailing
// dotted-quad (`::ffff:192.0.2.1`). A zone id (`%en0`) is NOT accepted here:
// a zone is a property of an interface, not of an address, and carrying one
// into containment arithmetic would let two different scopes compare equal.
fn ip_parse_v6(s string) ?IpVal {
	if s.contains('%') {
		return none
	}
	mut text := s
	mut tail_v4 := IpVal{}
	mut has_tail := false
	// a trailing dotted quad becomes the last two groups
	last_colon := text.last_index(':') or { return none }
	rest := text[last_colon + 1..]
	if rest.contains('.') {
		tail_v4 = ip_parse_v4(rest) or { return none }
		has_tail = true
		text = text[..last_colon + 1] + '0:0'
	}
	if text.contains(':::') {
		return none
	}
	mut head := []u16{}
	mut tail := []u16{}
	mut in_tail := false
	mut seen_gap := false
	mut i := 0
	if text.starts_with('::') {
		seen_gap = true
		in_tail = true
		i = 2
		if text.len == 2 {
			return ip_from_groups([]u16{}, []u16{}, true, has_tail, tail_v4)
		}
	} else if text.starts_with(':') {
		return none
	}
	// A TRAILING `::` has to set the gap here, not in the loop: the loop sees a
	// gap as an empty group BETWEEN two colons, and at the end of the text
	// there is no second colon to close it. Stripping one colon instead (the
	// first thing I tried) leaves `2001:db8:`, whose two groups then fail the
	// eight-group check with no gap recorded — measured, on `2001:db8::/32`.
	mut trailing_gap := false
	if text.ends_with('::') {
		trailing_gap = true
		text = text[..text.len - 2]
	} else if text.ends_with(':') {
		return none
	}
	mut cur := ''
	for ; i < text.len; i++ {
		c := text[i]
		if c == `:` {
			if cur == '' {
				if seen_gap {
					return none
				}
				seen_gap = true
				in_tail = true
				continue
			}
			g := ip_group(cur) or { return none }
			if in_tail { tail << g } else { head << g }
			cur = ''
			continue
		}
		cur += c.ascii_str()
	}
	if cur != '' {
		g := ip_group(cur) or { return none }
		if in_tail { tail << g } else { head << g }
	}
	if trailing_gap && seen_gap {
		return none
	}
	return ip_from_groups(head, tail, seen_gap || trailing_gap, has_tail, tail_v4)
}

// ip_group reads ONE hextet: 1..4 hex digits, case-insensitive.
fn ip_group(s string) ?u16 {
	if s.len == 0 || s.len > 4 {
		return none
	}
	mut n := 0
	for c in s {
		d := if c >= `0` && c <= `9` {
			int(c - `0`)
		} else if c >= `a` && c <= `f` {
			int(c - `a`) + 10
		} else if c >= `A` && c <= `F` {
			int(c - `A`) + 10
		} else {
			return none
		}
		n = n * 16 + d
	}
	return u16(n)
}

// ip_from_groups assembles the 16 bytes, expanding the `::` gap with zeros.
// Without a gap the groups must total exactly eight; with one they must total
// FEWER than eight — `::` standing for nothing is not a legal spelling.
fn ip_from_groups(head []u16, tail []u16, gap bool, has_tail_v4 bool, tail_v4 IpVal) ?IpVal {
	total := head.len + tail.len
	if gap {
		if total >= 8 {
			return none
		}
	} else if total != 8 {
		return none
	}
	mut groups := []u16{len: 8}
	for i, g in head {
		groups[i] = g
	}
	for i, g in tail {
		groups[8 - tail.len + i] = g
	}
	mut out := IpVal{}
	for i in 0 .. 8 {
		out.b[i * 2] = u8(groups[i] >> 8)
		out.b[i * 2 + 1] = u8(groups[i] & 0xff)
	}
	if has_tail_v4 {
		for k in 0 .. 4 {
			out.b[12 + k] = tail_v4.b[12 + k]
		}
	}
	return out
}

// ip_parse reads either family. The family is decided by the text, never
// guessed: a `:` makes it v6, otherwise v4.
fn ip_parse(s string) ?IpVal {
	if s.len == 0 {
		return none
	}
	if s.contains(':') {
		return ip_parse_v6(s)
	}
	return ip_parse_v4(s)
}

// ── rendering ───────────────────────────────────────────────────────────────

// ip_to_text renders the CANONICAL form: a dotted quad for v4, and RFC 5952
// for v6 — lowercase hex, no leading zeros in a group, and the `::` run
// applied to the LONGEST run of two or more zero groups, leftmost on a tie.
fn ip_to_text(v IpVal) string {
	if v.v4 {
		return '${v.b[12]}.${v.b[13]}.${v.b[14]}.${v.b[15]}'
	}
	// RFC 5952 §5: a v4-mapped address is written in MIXED notation, so
	// `::ffff:192.0.2.1` round-trips as itself rather than as
	// `::ffff:c000:201` — the same address, in the form nobody recognises.
	if ip_is_v4_mapped(v) {
		return '::ffff:${v.b[12]}.${v.b[13]}.${v.b[14]}.${v.b[15]}'
	}
	mut groups := []u16{len: 8}
	for i in 0 .. 8 {
		groups[i] = (u16(v.b[i * 2]) << 8) | u16(v.b[i * 2 + 1])
	}
	// RFC 5952 §4.2: the longest run of 2+ zero groups is compressed; a run of
	// ONE is written out, and a tie takes the leftmost run.
	mut best_start := -1
	mut best_len := 0
	mut run_start := -1
	mut run_len := 0
	for i in 0 .. 9 {
		z := i < 8 && groups[i] == 0
		if z {
			if run_start < 0 {
				run_start = i
				run_len = 0
			}
			run_len++
		} else {
			if run_start >= 0 && run_len >= 2 && run_len > best_len {
				best_start = run_start
				best_len = run_len
			}
			run_start = -1
			run_len = 0
		}
	}
	// Assemble as GROUPS either side of the gap and join, rather than appending
	// separators as we go. The append-as-you-go version I wrote first put ONE
	// colon at the gap and then suppressed the next group's separator because
	// the string already ended in a colon, so `2001:db8::1` came out as
	// `2001:db8:1` — a different address, rendered without complaint. Splitting
	// at the gap makes the two colons structural instead of arithmetic.
	mut parts := []string{}
	mut gap_at := -1
	mut i := 0
	for i < 8 {
		if i == best_start {
			gap_at = parts.len
			i += best_len
			continue
		}
		parts << ip_hex(groups[i])
		i++
	}
	if gap_at < 0 {
		return parts.join(':')
	}
	return parts[..gap_at].join(':') + '::' + parts[gap_at..].join(':')
}

// ip_is_v4_mapped — `::ffff:a.b.c.d`, the form RFC 5952 §5 says SHOULD be
// written in mixed notation. Ten zero bytes, then 0xffff, then the quad.
fn ip_is_v4_mapped(v IpVal) bool {
	for k in 0 .. 10 {
		if v.b[k] != 0 {
			return false
		}
	}
	return v.b[10] == 0xff && v.b[11] == 0xff
}

// ip_hex — lowercase, no leading zeros (RFC 5952 §4.1/§4.3).
fn ip_hex(g u16) string {
	if g == 0 {
		return '0'
	}
	digits := '0123456789abcdef'
	mut s := ''
	mut started := false
	for shift in [12, 8, 4, 0] {
		d := int((g >> u16(shift)) & 0xf)
		if d == 0 && !started {
			continue
		}
		started = true
		s += digits[d].ascii_str()
	}
	return s
}

// ── CIDR ────────────────────────────────────────────────────────────────────

fn cidr_parse(s string) ?CidrVal {
	slash := s.index('/') or { return none }
	ip := ip_parse(s[..slash]) or { return none }
	pfx_text := s[slash + 1..]
	if pfx_text.len == 0 || pfx_text.len > 3 {
		return none
	}
	if pfx_text.len > 1 && pfx_text[0] == `0` {
		return none
	}
	mut p := 0
	for c in pfx_text {
		if c < `0` || c > `9` {
			return none
		}
		p = p * 10 + int(c - `0`)
	}
	if p > cidr_bits(ip) {
		return none
	}
	return CidrVal{
		ip:     ip
		prefix: p
	}
}

// cidr_bits — the width a prefix is measured against, which is the family's,
// not the internal form's: a v4 CIDR's /24 is 24 bits of 32, even though the
// value is carried v4-mapped in 128.
fn cidr_bits(v IpVal) int {
	return if v.v4 { 32 } else { 128 }
}

// cidr_mask_apply answers the address with every host bit set to `fill`.
// `fill=false` is the network address, `fill=true` the broadcast/last address.
fn cidr_mask_apply(c CidrVal, fill bool) IpVal {
	mut out := c.ip
	// a v4 value lives in the last four bytes, so its bit 0 is bit 96 here
	offset := if c.ip.v4 { 96 } else { 0 }
	for bit in (offset + c.prefix) .. 128 {
		byte_i := bit / 8
		mask := u8(1 << (7 - (bit % 8)))
		if fill {
			out.b[byte_i] = out.b[byte_i] | mask
		} else {
			out.b[byte_i] = out.b[byte_i] & ~mask
		}
	}
	return out
}

// cidr_contains — is `ip` inside `c`? The families must agree: a v4 address is
// NOT inside a v6 network, and vice versa, even though both are carried in the
// same 16 bytes. Answering otherwise would make `::/0` contain every IPv4
// address, which is exactly the allowlist bypass these verbs exist to prevent.
fn cidr_contains(c CidrVal, ip IpVal) bool {
	if c.ip.v4 != ip.v4 {
		return false
	}
	offset := if c.ip.v4 { 96 } else { 0 }
	for bit in 0 .. (offset + c.prefix) {
		byte_i := bit / 8
		mask := u8(1 << (7 - (bit % 8)))
		if (c.ip.b[byte_i] & mask) != (ip.b[byte_i] & mask) {
			return false
		}
	}
	return true
}

// ip_classify walks the table once and answers (private, loopback, name).
// One pass, one table: the two verbs cannot disagree about an address.
fn ip_classify(v IpVal) (bool, bool, string) {
	for r in ip_special_ranges {
		c := cidr_parse(r.cidr) or { continue }
		if cidr_contains(c, v) {
			return r.private, r.loopback, r.name
		}
	}
	return false, false, ''
}

// ── the primitives ──────────────────────────────────────────────────────────

fn net_ip_err(verb string, s string) cx.Node {
	return mk_err(code.net_err_addr_invalid, 'E_NET_ADDR_INVALID: ${verb} cannot read "${s}" as an IP address or CIDR block')
}

fn net_ip_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'net-ip-parse' {
			s := net_arg_str(args[0]) or { return none }
			v := ip_parse(s) or { return net_ip_err('ip-parse', s) }
			return net_str(ip_to_text(v))
		}
		'net-cidr-parse' {
			s := net_arg_str(args[0]) or { return none }
			c := cidr_parse(s) or { return net_ip_err('cidr-parse', s) }
			return net_str('${ip_to_text(cidr_mask_apply(c, false))}/${c.prefix}')
		}
		'net-cidr-contains' {
			cs := net_arg_str(args[0]) or { return none }
			ips := net_arg_str(args[1]) or { return none }
			c := cidr_parse(cs) or { return net_ip_err('cidr-contains', cs) }
			v := ip_parse(ips) or { return net_ip_err('cidr-contains', ips) }
			return cx.mk_bool(cidr_contains(c, v))
		}
		'net-cidr-network' {
			s := net_arg_str(args[0]) or { return none }
			c := cidr_parse(s) or { return net_ip_err('cidr-network', s) }
			return net_str(ip_to_text(cidr_mask_apply(c, false)))
		}
		'net-cidr-broadcast' {
			s := net_arg_str(args[0]) or { return none }
			c := cidr_parse(s) or { return net_ip_err('cidr-broadcast', s) }
			return net_str(ip_to_text(cidr_mask_apply(c, true)))
		}
		'net-cidr-prefix' {
			s := net_arg_str(args[0]) or { return none }
			c := cidr_parse(s) or { return net_ip_err('cidr-prefix', s) }
			return net_int(i64(c.prefix))
		}
		'net-ip-is-private' {
			s := net_arg_str(args[0]) or { return none }
			v := ip_parse(s) or { return net_ip_err('ip-is-private', s) }
			private, _, _ := ip_classify(v)
			return cx.mk_bool(private)
		}
		'net-ip-is-loopback' {
			s := net_arg_str(args[0]) or { return none }
			v := ip_parse(s) or { return net_ip_err('ip-is-loopback', s) }
			_, loopback, _ := ip_classify(v)
			return cx.mk_bool(loopback)
		}
		else {
			return none
		}
	}
}
