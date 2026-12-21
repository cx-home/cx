module cxstore

// digest_pack.v — the packed byte form (store.md §10.1, "Digests are stored as
// 32 bytes, not as 73 characters of text"; cx-private#784, write amplification).
//
// A sha2-256 address is `sha2-256:` and 64 hex digits: 73 bytes of text for a
// 32-byte digest. A journal append wrote a dozen of them (its envelope, its
// refs lines, its lineage acts), the largest single part of the bytes the
// store wrote per append. The packed form keeps each as its 32 bytes behind a
// `0xFE` escape — a byte that never occurs in UTF-8 text:
//
//   FE 00          one literal 0xFE byte
//   FE 01 <32 B>   `sha2-256:` and the 64 lowercase hex digits of the bytes
//   FE 02 <32 B>   the 64 lowercase hex digits alone
//
// Every other byte stands for itself. The form is an encoding of the STORED
// bytes only: unpacking gives back exactly the bytes that were packed, so the
// canonical bytes, their addresses and every hash over them are unchanged.

pub const digest_pack_escape = u8(0xfe)
const dpk_literal = u8(0x00)
const dpk_address = u8(0x01)
const dpk_hex = u8(0x02)
const dpk_prefix = 'sha2-256:'
const dpk_hexdigits = '0123456789abcdef'

@[inline]
fn dpk_is_hex(c u8) bool {
	return (c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)
}

@[inline]
fn dpk_nibble(c u8) u8 {
	return if c <= `9` { c - `0` } else { c - `a` + 10 }
}

// dpk_put_digest appends the 32 bytes that 64 lowercase hex digits at b[at..]
// spell, written through the buffer (bytes_reserve: one push a byte called the
// collector's write barrier 32 times a digest, cx-platform-store#26).
@[inline]
fn dpk_put_digest(mut out []u8, b []u8, at int) {
	if at < 0 || at + 64 > b.len {
		panic('cxstore.dpk_put_digest: ${at}..${at + 64} is outside the ${b.len} bytes')
	}
	o := bytes_reserve(mut out, 32)
	unsafe {
		p := &u8(out.data)
		for k in 0 .. 32 {
			p[o + k] = (dpk_nibble(b[at + 2 * k]) << 4) | dpk_nibble(b[at + 2 * k + 1])
		}
	}
}

// dpk_put_hex appends the 64 lowercase hex digits of the 32 bytes at d[at..],
// written through the buffer as dpk_put_digest.
@[inline]
fn dpk_put_hex(mut out []u8, d []u8, at int) {
	if at < 0 || at + 32 > d.len {
		panic('cxstore.dpk_put_hex: ${at}..${at + 32} is outside the ${d.len} bytes')
	}
	o := bytes_reserve(mut out, 64)
	unsafe {
		p := &u8(out.data)
		for k in 0 .. 32 {
			x := d[at + k]
			p[o + 2 * k] = dpk_hexdigits[x >> 4]
			p[o + 2 * k + 1] = dpk_hexdigits[x & 0x0f]
		}
	}
}

// dpk_hex_run answers how many lowercase hex digits start at b[at..] (capped at
// `cap`).
@[inline]
fn dpk_hex_run(b []u8, at int, cap int) int {
	mut j := at
	end := if at + cap < b.len { at + cap } else { b.len }
	for j < end && dpk_is_hex(b[j]) {
		j++
	}
	return j - at
}

// dpk_is_address answers whether b[at..] starts with a sha2-256 address
// (`sha2-256:` and 64 lowercase hex digits).
@[inline]
fn dpk_is_address(b []u8, at int) bool {
	if at + 73 > b.len || b[at] != `s` {
		return false
	}
	for k in 1 .. 9 {
		if b[at + k] != dpk_prefix[k] {
			return false
		}
	}
	return dpk_hex_run(b, at + 9, 64) == 64
}

// digest_pack answers `b` in the packed form, or none when packing would not
// make it shorter (the caller stores `b` as it is). Left to right: each
// address, then each run of 64 lowercase hex digits, becomes its 32 bytes; a
// literal 0xFE becomes FE 00.
pub fn digest_pack(b []u8) ?[]u8 {
	mut out := []u8{cap: b.len}
	if digest_pack_into(b, mut out) {
		return out
	}
	return none
}

// digest_pack_into is digest_pack writing into `out` (cleared first, its
// capacity reused — a fold or a seal packs thousands of payloads through one
// buffer): true when `out` holds the packed form, false when packing would not
// make `b` shorter (`out` is then unspecified).
pub fn digest_pack_into(b []u8, mut out []u8) bool {
	if !dpk_has_run(b) {
		return false
	}
	return dpk_pack_write(b, mut out)
}

// digest_pack_into_safe is digest_pack_into run in a GC-safe region
// (https://github.com/cx-home/v/issues/125 P4): the scan and the copy never reach the
// collector's poll, so a stop that came while a fold or a seal packed had to mach-suspend
// the thread (166 of the 768,000 row's 931 forced suspends). The region's contract holds:
// the scan reads only; before the copy `out` is made an array of its own with room for
// the longest packed form (each byte, plus one a literal 0xFE), so the copy neither
// allocates nor stores a pointer (bytes_reserve and the pushes stay inside the capacity).
// Same answer and the same bytes in `out` as digest_pack_into.
pub fn digest_pack_into_safe(b []u8, mut out []u8) bool {
	if b.len < 64 {
		return false
	}
	n := b.len
	gc_safe_region_enter()
	found := dpk_has_run(b)
	mut need := 0
	if found && (out.flags.has(.is_slice) || out.cap < 2 * n) {
		need = n + dpk_escapes(b)
	}
	gc_safe_region_exit()
	if !found {
		return false
	}
	if need > 0 && (out.flags.has(.is_slice) || out.cap < need) {
		out = []u8{cap: need}
	}
	gc_safe_region_enter()
	ok := dpk_pack_write(b, mut out)
	gc_safe_region_exit()
	return ok
}

// dpk_escapes counts the literal 0xFE bytes of `b` (each packs as two bytes)
fn dpk_escapes(b []u8) int {
	p := unsafe { &u8(b.data) }
	mut e := 0
	for k in 0 .. b.len {
		if unsafe { p[k] } == digest_pack_escape {
			e++
		}
	}
	return e
}

// dpk_has_run answers whether `b` holds a run of 64 lowercase hex digits: the common
// no-op case of digest_pack_into answered without allocating
fn dpk_has_run(b []u8) bool {
	n := b.len
	if n < 64 {
		// no 64-digit run fits: nothing to pack
		return false
	}
	// cx-private#2037 P32X: the bytes read through the pointer and each byte's
	// class off one table (dpk_class: 1 a lowercase hex digit, 2 `s`, 3 the
	// escape, 0 any other) — the same scan, without a bounds check and a chain of
	// compares a byte (a log record's packing was 2.2 % of a 1-writer append's
	// thread)
	p := unsafe { &u8(b.data) }
	ct := unsafe { &u8(dpk_class.data) }
	// the common no-op case first: no `0xFE` and no 64-digit hex run means
	// nothing to pack — answered without allocating
	mut found := false
	mut run := 0
	for k in 0 .. n {
		if unsafe { ct[p[k]] } == 1 {
			run++
			if run >= 64 {
				found = true
				break
			}
		} else {
			run = 0
		}
	}
	return found
}

// dpk_pack_write is digest_pack_into's copy, once dpk_has_run said yes
fn dpk_pack_write(b []u8, mut out []u8) bool {
	n := b.len
	p := unsafe { &u8(b.data) }
	ct := unsafe { &u8(dpk_class.data) }
	out.clear()
	mut lit := 0 // the start of the pending literal bytes
	mut saved := 0
	mut i := 0
	for i < n {
		c := unsafe { p[i] }
		cl := unsafe { ct[c] }
		if cl == 0 {
			i++
			continue
		}
		if cl == 2 && dpk_is_address(b, i) {
			if i > lit {
				unsafe { out.push_many(&b[lit], i - lit) }
			}
			out << digest_pack_escape
			out << dpk_address
			dpk_put_digest(mut out, b, i + 9)
			saved += 73 - 34
			i += 73
			lit = i
			continue
		}
		if cl == 1 {
			mut j := i + 1
			for j < n && unsafe { ct[p[j]] } == 1 {
				j++
			}
			if j - i >= 64 {
				if i > lit {
					unsafe { out.push_many(&b[lit], i - lit) }
				}
				for j - i >= 64 {
					out << digest_pack_escape
					out << dpk_hex
					dpk_put_digest(mut out, b, i)
					saved += 64 - 34
					i += 64
				}
				lit = i
			}
			i = j
			continue
		}
		if cl == 3 {
			if i > lit {
				unsafe { out.push_many(&b[lit], i - lit) }
			}
			out << digest_pack_escape
			out << dpk_literal
			saved--
			i++
			lit = i
			continue
		}
		i++
	}
	if saved <= 0 {
		return false
	}
	if n > lit {
		unsafe { out.push_many(&b[lit], n - lit) }
	}
	return true
}

// dpk_class — each byte's class for digest_pack_into: 1 a lowercase hex digit,
// 2 `s` (an address may start), 3 the escape byte, 0 any other
const dpk_class = dpk_class_table()

fn dpk_class_table() []u8 {
	mut t := []u8{len: 256}
	for c in dpk_hexdigits {
		t[c] = 1
	}
	t[`s`] = 2
	t[digest_pack_escape] = 3
	return t
}

// digest_unpack answers the bytes `b` (in the packed form) stands for. Any
// other byte after FE, or an escape cut short, is a malformed record: the
// read fails closed.
pub fn digest_unpack(b []u8) ![]u8 {
	mut out := []u8{}
	digest_unpack_into(b, mut out)!
	return out
}

// digest_unpack_into is digest_unpack writing into `out` (cleared first, its
// capacity reused).
pub fn digest_unpack_into(b []u8, mut out []u8) ! {
	// the exact length first, so the output is one allocation
	mut size := 0
	mut i := 0
	for i < b.len {
		if b[i] != digest_pack_escape {
			size++
			i++
			continue
		}
		if i + 1 >= b.len {
			return error('cxstore: packed bytes end inside an escape')
		}
		match b[i + 1] {
			dpk_literal {
				size++
				i += 2
			}
			dpk_address, dpk_hex {
				if i + 34 > b.len {
					return error('cxstore: packed bytes end inside a digest')
				}
				size += if b[i + 1] == dpk_address { 73 } else { 64 }
				i += 34
			}
			else {
				return error('cxstore: packed bytes hold an unknown escape 0x${b[i + 1]:02x}')
			}
		}
	}
	out.clear()
	if out.cap < size {
		out = []u8{cap: size}
	}
	i = 0
	for i < b.len {
		mut j := i
		for j < b.len && b[j] != digest_pack_escape {
			j++
		}
		if j > i {
			unsafe { out.push_many(&b[i], j - i) }
		}
		if j >= b.len {
			break
		}
		t := b[j + 1]
		if t == dpk_literal {
			out << digest_pack_escape
			i = j + 2
			continue
		}
		if t == dpk_address {
			unsafe { out.push_many(dpk_prefix.str, dpk_prefix.len) }
		}
		dpk_put_hex(mut out, b, j + 2)
		i = j + 34
	}
}

// address_digest answers the 32 bytes a sha2-256 address names, or none when
// `s` is not exactly one (the refs and lineage images store such a field as
// its digest; store.md §10.1).
pub fn address_digest(s string) ?[]u8 {
	if s.len != 73 {
		return none
	}
	mut out := []u8{len: 32}
	if !address_digest_at(s, mut out, 0) {
		return none
	}
	return out
}

// dpk_unhex maps a lowercase hex digit to its value and every other byte to
// 0xff (a digest's validity is one or-and-test over its 64 digits)
const dpk_unhex = dpk_unhex_table()

fn dpk_unhex_table() []u8 {
	mut t := []u8{len: 256, init: 0xff}
	for i, c in dpk_hexdigits {
		t[c] = u8(i)
	}
	return t
}

// address_digest_at writes the 32 bytes the sha2-256 address `s` names at
// out[at..at + 32] and answers true, or answers false when `s` is not exactly
// one (out[at..at + 32] then holds no digest). One pass reads and checks the
// 64 digits, and nothing is allocated (cx-platform-store#26: a refs level
// encode parsed each key twice, a fresh 32-byte array each time).
pub fn address_digest_at(s string, mut out []u8, at int) bool {
	if s.len != 73 || at < 0 || at + 32 > out.len {
		return false
	}
	unsafe {
		p := s.str
		if vmemcmp(p, dpk_prefix.str, 9) != 0 {
			return false
		}
		t := &u8(dpk_unhex.data)
		o := &u8(out.data) + at
		mut bad := u8(0)
		for k in 0 .. 32 {
			hi := t[p[9 + 2 * k]]
			lo := t[p[10 + 2 * k]]
			bad |= hi | lo
			o[k] = (hi << 4) | (lo & 0x0f)
		}
		return bad & 0xf0 == 0
	}
}

// address_of_digest answers the sha2-256 address the 32 bytes at d[at..] name.
pub fn address_of_digest(d []u8, at int) string {
	mut out := []u8{cap: 73}
	unsafe { out.push_many(dpk_prefix.str, dpk_prefix.len) }
	dpk_put_hex(mut out, d, at)
	return out.bytestr()
}

// address_cmp compares the sha2-256 address the 32 bytes at d[at..] name with
// `s`, in the byte order of the address text — without building the text.
pub fn address_cmp(d []u8, at int, s string) int {
	for k in 0 .. 73 {
		if k >= s.len {
			return 1
		}
		mut a := u8(0)
		if k < 9 {
			a = dpk_prefix[k]
		} else {
			x := d[at + (k - 9) / 2]
			nib := if (k - 9) % 2 == 0 { x >> 4 } else { x & 0x0f }
			a = dpk_hexdigits[nib]
		}
		c := s[k]
		if a != c {
			return if a < c { -1 } else { 1 }
		}
	}
	return 73 - s.len
}

// digest_pack_form answers `b` in the packed form whether or not packing
// shrinks it: digest_pack's bytes, else `b` with each literal 0xFE escaped
// (a record whose bytes are always read through digest_unpack).
pub fn digest_pack_form(b []u8) []u8 {
	if p := digest_pack(b) {
		return p
	}
	if digest_pack_escape !in b {
		return b
	}
	mut out := []u8{cap: b.len + 8}
	for c in b {
		out << c
		if c == digest_pack_escape {
			out << dpk_literal
		}
	}
	return out
}
