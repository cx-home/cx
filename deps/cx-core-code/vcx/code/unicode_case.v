@[has_globals]
module code

import strings
import sync
import sync.stdatomic

// unicode_case.v — Unicode default case operations for cx-stdlib/strings
// (strings.md §3.3, cx-private#1871), over the UCD tables generated into
// unicode_case_tables.v (the version cx's NFC tables pin, 16.0.0).
//
//   upper / lower / title: Unicode's default case conversion (§3.13
//     toUppercase / toLowercase / toTitlecase): SpecialCasing's unconditional
//     full mapping where there is one (ß → SS, ﬁ → FI, ᾳ → ΑΙ, İ → i̇),
//     UnicodeData's simple mapping elsewhere, and the Final_Sigma context
//     (a final Σ lowers to ς).
//   case-fold: Unicode's default case folding — CaseFolding.txt C + F
//     (Python's str.casefold, ICU's default foldCase).

// UcTables holds the UCD tables of unicode_case_tables.v, built on the first
// case operation and shared by every thread after (cx-core-code#111: as
// consts they were copied from the binary's __const into the heap in _vinit
// on every start — ~300 KB read and allocated whether or not a program ever
// changes case).
struct UcTables {
	simple_upper_keys []u32
	simple_upper_vals []u32
	simple_lower_keys []u32
	simple_lower_vals []u32
	simple_title_keys []u32
	simple_title_vals []u32
	full_upper_keys   []u32
	full_upper_off    []u16
	full_upper_cps    []u32
	full_lower_keys   []u32
	full_lower_off    []u16
	full_lower_cps    []u32
	full_title_keys   []u32
	full_title_off    []u16
	full_title_cps    []u32
	fold_keys         []u32
	fold_off          []u16
	fold_cps          []u32
	letter_ranges     []u32
	cased_ranges      []u32
	ignorable_ranges  []u32
}

__global (
	g_uc_tables &UcTables
	g_uc_ready  u64
	g_uc_mu     = sync.new_mutex()
)

// uc_t answers the tables: a release/acquire flag past the first build, the
// mutex only on the way in.
fn uc_t() &UcTables {
	if stdatomic.load_u64(&g_uc_ready) == 1 {
		return g_uc_tables
	}
	g_uc_mu.lock()
	defer {
		g_uc_mu.unlock()
	}
	if g_uc_ready == 0 {
		g_uc_tables = &UcTables{
			simple_upper_keys: uc_simple_upper_keys_lit()
			simple_upper_vals: uc_simple_upper_vals_lit()
			simple_lower_keys: uc_simple_lower_keys_lit()
			simple_lower_vals: uc_simple_lower_vals_lit()
			simple_title_keys: uc_simple_title_keys_lit()
			simple_title_vals: uc_simple_title_vals_lit()
			full_upper_keys:   uc_full_upper_keys_lit()
			full_upper_off:    uc_full_upper_off_lit()
			full_upper_cps:    uc_full_upper_cps_lit()
			full_lower_keys:   uc_full_lower_keys_lit()
			full_lower_off:    uc_full_lower_off_lit()
			full_lower_cps:    uc_full_lower_cps_lit()
			full_title_keys:   uc_full_title_keys_lit()
			full_title_off:    uc_full_title_off_lit()
			full_title_cps:    uc_full_title_cps_lit()
			fold_keys:         uc_fold_keys_lit()
			fold_off:          uc_fold_off_lit()
			fold_cps:          uc_fold_cps_lit()
			letter_ranges:     uc_letter_ranges_lit()
			cased_ranges:      uc_cased_ranges_lit()
			ignorable_ranges:  uc_ignorable_ranges_lit()
		}
		stdatomic.store_u64(&g_uc_ready, 1)
	}
	return g_uc_tables
}

fn uc_find(keys []u32, cp u32) int {
	mut lo := 0
	mut hi := keys.len - 1
	for lo <= hi {
		mid := (lo + hi) / 2
		k := keys[mid]
		if k == cp {
			return mid
		}
		if k < cp {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return -1
}

fn uc_in_ranges(rs []u32, cp u32) bool {
	mut lo := 0
	mut hi := rs.len / 2 - 1
	for lo <= hi {
		mid := (lo + hi) / 2
		if cp < rs[2 * mid] {
			hi = mid - 1
		} else if cp > rs[2 * mid + 1] {
			lo = mid + 1
		} else {
			return true
		}
	}
	return false
}

fn uc_simple(keys []u32, vals []u32, r rune) rune {
	i := uc_find(keys, u32(r))
	if i < 0 {
		return r
	}
	return rune(vals[i])
}

// uc_write_full writes r's full mapping from a multi table when it has one,
// and answers whether it did.
fn uc_write_full(mut b []rune, keys []u32, off []u16, flat []u32, r rune) bool {
	i := uc_find(keys, u32(r))
	if i < 0 {
		return false
	}
	for j := int(off[i]); j < int(off[i + 1]); j++ {
		b << rune(flat[j])
	}
	return true
}

// uc_write_full_b is uc_write_full writing UTF-8 into a builder, and
// uc_buf_str hands the builder's buffer over as the answer — a case mapping
// that reads its input with runes_iterator() holds the answer once
// (cx-core-code#222: the input decoded, an output rune array of s.len runes
// and the answer encoded again, about 9x the input).
fn uc_write_full_b(mut b strings.Builder, keys []u32, off []u16, flat []u32, r rune) bool {
	i := uc_find(keys, u32(r))
	if i < 0 {
		return false
	}
	for j := int(off[i]); j < int(off[i + 1]); j++ {
		b.write_rune(rune(flat[j]))
	}
	return true
}

fn uc_buf_str(mut b strings.Builder) string {
	b << u8(0)
	return unsafe { tos(&u8(b.data), b.len - 1) }
}

fn uc_upper_rune(r rune) rune {
	return uc_simple(uc_t().simple_upper_keys, uc_t().simple_upper_vals, r)
}

fn uc_lower_rune(r rune) rune {
	return uc_simple(uc_t().simple_lower_keys, uc_t().simple_lower_vals, r)
}

fn uc_title_rune(r rune) rune {
	return uc_simple(uc_t().simple_title_keys, uc_t().simple_title_vals, r)
}

// uc_is_letter is the general category L* (Lu Ll Lt Lm Lo).
fn uc_is_letter(r rune) bool {
	return uc_in_ranges(uc_t().letter_ranges, u32(r))
}

fn uc_is_cased(r rune) bool {
	return uc_in_ranges(uc_t().cased_ranges, u32(r))
}

fn uc_is_case_ignorable(r rune) bool {
	return uc_in_ranges(uc_t().ignorable_ranges, u32(r))
}

// uc_is_mark is the general category M* that continues a word (Mn, Me, Mc
// fold into the ignorable table for Mn/Me; spacing marks are rare in cased
// scripts).
fn uc_is_mark(r rune) bool {
	return r >= 0x300 && uc_is_case_ignorable(r) && !uc_is_letter(r) && r != `'` && r != `.`
		&& r != `:`
}

// uc_final_sigma reports the Final_Sigma context of the Σ at rs[i]: a cased
// letter before it (skipping case-ignorables) and none after it (§3.13).
fn uc_final_sigma(rs []rune, i int) bool {
	mut j := i - 1
	for j >= 0 && uc_is_case_ignorable(rs[j]) {
		j--
	}
	if j < 0 || !uc_is_cased(rs[j]) {
		return false
	}
	mut k := i + 1
	for k < rs.len && uc_is_case_ignorable(rs[k]) {
		k++
	}
	return k >= rs.len || !uc_is_cased(rs[k])
}

fn uc_upper(s string) string {
	if ascii7(s) {
		// an ASCII subject maps byte by byte (cx-private#1836: k-nucleotide
		// upper-cases 1.25M letters; the rune array was 5 bytes a letter); the
		// buffer, NUL-terminated, is the string (cx-core-code#218: bytestr()
		// copied the whole result again)
		mut o := []u8{len: s.len + 1}
		for i in 0 .. s.len {
			c := s[i]
			o[i] = if c >= `a` && c <= `z` { c - 32 } else { c }
		}
		return unsafe { tos(&u8(o.data), s.len) }
	}
	mut b := strings.new_builder(s.len + 16)
	for r in s.runes_iterator() {
		if !uc_write_full_b(mut b, uc_t().full_upper_keys, uc_t().full_upper_off,
			uc_t().full_upper_cps, r) {
			b.write_rune(uc_upper_rune(r))
		}
	}
	return uc_buf_str(mut b)
}

fn uc_lower(s string) string {
	if ascii7(s) {
		// as uc_upper: the NUL-terminated buffer is the string (cx-core-code#218)
		mut o := []u8{len: s.len + 1}
		for i in 0 .. s.len {
			c := s[i]
			o[i] = if c >= `A` && c <= `Z` { c + 32 } else { c }
		}
		return unsafe { tos(&u8(o.data), s.len) }
	}
	if !s.contains('\u03a3') {
		// no capital sigma, so no final-sigma context to read: the answer
		// is written straight into one buffer (cx-core-code#222)
		mut b := strings.new_builder(s.len + 16)
		for r in s.runes_iterator() {
			if !uc_write_full_b(mut b, uc_t().full_lower_keys, uc_t().full_lower_off,
				uc_t().full_lower_cps, r) {
				b.write_rune(uc_lower_rune(r))
			}
		}
		return uc_buf_str(mut b)
	}
	rs := s.runes()
	mut b := []rune{cap: rs.len}
	for i, r in rs {
		if r == 0x3a3 {
			b << if uc_final_sigma(rs, i) { rune(0x3c2) } else { rune(0x3c3) }
			continue
		}
		if !uc_write_full(mut b, uc_t().full_lower_keys, uc_t().full_lower_off,
			uc_t().full_lower_cps, r) {
			b << uc_lower_rune(r)
		}
	}
	return b.string()
}

// uc_title_into writes r's full titlecase mapping.
fn uc_title_into(mut b []rune, r rune) {
	if !uc_write_full(mut b, uc_t().full_title_keys, uc_t().full_title_off, uc_t().full_title_cps,
		r) {
		b << uc_title_rune(r)
	}
}

// uc_title_into_b and uc_lower_into_b map one code point into a builder: the
// full titlecase / lowercase mapping, else the simple one (cx-core-code#226:
// title lowered each character through uc_lower(r.str()).runes()).
fn uc_title_into_b(mut b strings.Builder, r rune) {
	if !uc_write_full_b(mut b, uc_t().full_title_keys, uc_t().full_title_off,
		uc_t().full_title_cps, r) {
		b.write_rune(uc_title_rune(r))
	}
}

fn uc_lower_into_b(mut b strings.Builder, r rune) {
	if !uc_write_full_b(mut b, uc_t().full_lower_keys, uc_t().full_lower_off,
		uc_t().full_lower_cps, r) {
		b.write_rune(uc_lower_rune(r))
	}
}

fn uc_case_fold(s string) string {
	mut b := strings.new_builder(s.len + 16)
	for r in s.runes_iterator() {
		if !uc_write_full_b(mut b, uc_t().fold_keys, uc_t().fold_off, uc_t().fold_cps, r) {
			b.write_rune(r)
		}
	}
	return uc_buf_str(mut b)
}
