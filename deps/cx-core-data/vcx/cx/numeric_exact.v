@[has_globals]
module cx

import os

// numeric_exact.v — exact-family numeric comparison (I1 stream 11,
// L40/L42): int, bigint, and decimal compare MATHEMATICALLY across kinds
// (`bigint 99 = int 99`; `1.10::decimal = 1.1::decimal` — scale is
// identity, value is equality). The comparison is pure digit arithmetic
// over the base-10 fixed-point images — no f64 round-trip, so bigint
// ordering is exact beyond 2^53 and decimal never loses scale digits.

// cx_exact_num_image returns the base-10 fixed-point image of an
// exact-family scalar (int / bigint / decimal), or none for every other
// kind — float is deliberately NOT in the family (L44: `[cast]` is the
// only decimal↔float bridge).
pub fn cx_exact_num_image(sn ScalarNode) ?string {
	match sn.data_type {
		.int_type {
			v := sn.value
			if v.is_int() {
				return v.int_value().str()
			}
			return none
		}
		.bigint_type, .decimal_type {
			v := sn.value
			if v.is_string() {
				return v.string_value()
			}
			return none
		}
		else {
			return none
		}
	}
}

// cx_exact_num_cmp compares two base-10 fixed-point images
// mathematically: -1, 0, +1. Lenient on non-canonical spellings
// (leading `+`, redundant zeros) — runtime-built values may not have
// passed the coercion normalizer.
pub fn cx_exact_num_cmp(a string, b string) int {
	if !cx_exact_no_fastpath {
		// cx-core-data#62: the copy-free lane (numeric_exact_big.v).
		if c := exact_big_cmp(a, b) {
			return c
		}
	}
	return cx_exact_num_cmp_digits(a, b)
}

// cx_exact_num_cmp_digits is the comparison's ORACLE, unchanged.
fn cx_exact_num_cmp_digits(a string, b string) int {
	a_neg, a_int, a_frac := exact_split(a)
	b_neg, b_int, b_frac := exact_split(b)
	a_zero := a_int == '0' && a_frac.len == 0
	b_zero := b_int == '0' && b_frac.len == 0
	if a_zero && b_zero {
		return 0
	}
	an := a_neg && !a_zero
	bn := b_neg && !b_zero
	if an != bn {
		return if an { -1 } else { 1 }
	}
	mag := exact_mag_cmp(a_int, a_frac, b_int, b_frac)
	return if an { -mag } else { mag }
}

// exact_split normalizes one image into (negative, integer digits without
// leading zeros, fraction digits without trailing zeros).
fn exact_split(s_in string) (bool, string, string) {
	mut s := s_in
	mut neg := false
	if s.starts_with('+') {
		s = s[1..]
	} else if s.starts_with('-') {
		neg = true
		s = s[1..]
	}
	mut int_part := s
	mut frac := ''
	if idx := s.index('.') {
		int_part = s[..idx]
		frac = s[idx + 1..]
	}
	mut ip := int_part.trim_left('0')
	if ip.len == 0 {
		ip = '0'
	}
	fr := frac.trim_right('0')
	return neg, ip, fr
}

fn exact_mag_cmp(a_int string, a_frac string, b_int string, b_frac string) int {
	if a_int.len != b_int.len {
		return if a_int.len < b_int.len { -1 } else { 1 }
	}
	if a_int != b_int {
		return if a_int < b_int { -1 } else { 1 }
	}
	// Equal integer parts: compare fractions digit-by-digit with implicit
	// trailing zeros (already stripped, so a longer fraction that matches
	// the shorter as a prefix is strictly larger).
	min := if a_frac.len < b_frac.len { a_frac.len } else { b_frac.len }
	for i in 0 .. min {
		if a_frac[i] != b_frac[i] {
			return if a_frac[i] < b_frac[i] { -1 } else { 1 }
		}
	}
	if a_frac.len == b_frac.len {
		return 0
	}
	return if a_frac.len < b_frac.len { -1 } else { 1 }
}

// ── Exact arithmetic (I1 stream 11, L44) ─────────────────────────────────────
//
// Schoolbook digit-string arithmetic over the same base-10 fixed-point
// images the comparator uses. Scale rules per L44: max(s₁,s₂) for +/−,
// s₁+s₂ for ×; ÷ computes the exact quotient when it terminates and
// errors otherwise (CXER3002 family — the caller maps the message).

struct CxExact {
mut:
	neg    bool
	digits string // magnitude, no sign/dot, no leading zeros ('0' for zero)
	scale  int    // value = (-1)^neg × digits × 10^-scale
}

fn cx_exact_parse(img string) CxExact {
	neg0, ip, _ := exact_split(img)
	// exact_split trims TRAILING fraction zeros (comparison form) — for
	// arithmetic the authored scale matters, so re-derive it here.
	mut frac := ''
	if idx := img.index('.') {
		frac = img[idx + 1..]
	}
	mut digits := ip + frac
	digits = digits.trim_left('0')
	if digits.len == 0 {
		digits = '0'
	}
	return CxExact{
		neg:    neg0 && digits != '0'
		digits: digits
		scale:  frac.len
	}
}

fn (e CxExact) render() string {
	mut d := e.digits
	if e.scale == 0 {
		return if e.neg { '-' + d } else { d }
	}
	for d.len <= e.scale {
		d = '0' + d
	}
	cut := d.len - e.scale
	out := d[..cut] + '.' + d[cut..]
	return if e.neg { '-' + out } else { out }
}

fn dg_trim(s string) string {
	t := s.trim_left('0')
	return if t.len == 0 { '0' } else { t }
}

fn dg_cmp(a string, b string) int {
	if a.len != b.len {
		return if a.len < b.len { -1 } else { 1 }
	}
	if a == b {
		return 0
	}
	return if a < b { -1 } else { 1 }
}

fn dg_add(a string, b string) string {
	mut out := []u8{cap: a.len + 1}
	mut i := a.len - 1
	mut j := b.len - 1
	mut carry := 0
	for i >= 0 || j >= 0 || carry > 0 {
		mut sum := carry
		if i >= 0 {
			sum += int(a[i] - `0`)
			i--
		}
		if j >= 0 {
			sum += int(b[j] - `0`)
			j--
		}
		out << u8(`0` + (sum % 10))
		carry = sum / 10
	}
	out.reverse_in_place()
	return out.bytestr()
}

// dg_sub computes a − b for a ≥ b (caller compares first).
fn dg_sub(a string, b string) string {
	mut out := []u8{cap: a.len}
	mut i := a.len - 1
	mut j := b.len - 1
	mut borrow := 0
	for i >= 0 {
		mut d := int(a[i] - `0`) - borrow
		if j >= 0 {
			d -= int(b[j] - `0`)
			j--
		}
		if d < 0 {
			d += 10
			borrow = 1
		} else {
			borrow = 0
		}
		out << u8(`0` + d)
		i--
	}
	out.reverse_in_place()
	return dg_trim(out.bytestr())
}

fn dg_mul(a string, b string) string {
	if a == '0' || b == '0' {
		return '0'
	}
	mut acc := []int{len: a.len + b.len}
	for i := a.len - 1; i >= 0; i-- {
		for j := b.len - 1; j >= 0; j-- {
			acc[i + j + 1] += int(a[i] - `0`) * int(b[j] - `0`)
		}
	}
	for k := acc.len - 1; k > 0; k-- {
		acc[k - 1] += acc[k] / 10
		acc[k] %= 10
	}
	mut out := []u8{cap: acc.len}
	for d in acc {
		out << u8(`0` + d)
	}
	return dg_trim(out.bytestr())
}

// dg_divmod_small divides by a small positive constant, returning the
// quotient digits and the remainder.
fn dg_divmod_small(a string, m int) (string, int) {
	mut out := []u8{cap: a.len}
	mut rem := 0
	for i in 0 .. a.len {
		cur := rem * 10 + int(a[i] - `0`)
		out << u8(`0` + (cur / m))
		rem = cur % m
	}
	return dg_trim(out.bytestr()), rem
}

// dg_divmod_sel is long division for the image-level entry points: Knuth's
// algorithm D on base-10^8 limbs (dg_divmod_fast, numeric_exact_big.v —
// cx-private#1820 §10) unless the #1234 DIFFER hook disarms the fast lanes,
// then the digit path below, the oracle, which stays unchanged.
fn dg_divmod_sel(a string, b string) (string, string) {
	if !cx_exact_no_fastpath {
		return dg_divmod_fast(a, b)
	}
	return dg_divmod(a, b)
}

// dg_divmod is schoolbook long division a ÷ b (b ≠ '0'), returning
// (quotient, remainder) digit strings.
fn dg_divmod(a string, b string) (string, string) {
	if dg_cmp(a, b) < 0 {
		return '0', a
	}
	mut q := []u8{cap: a.len}
	mut rem := ''
	for i in 0 .. a.len {
		rem = dg_trim(rem + a[i..i + 1])
		mut d := 0
		for d < 9 {
			trial := dg_mul(b, (d + 1).str())
			if dg_cmp(trial, rem) > 0 {
				break
			}
			d++
		}
		q << u8(`0` + d)
		if d > 0 {
			rem = dg_sub(rem, dg_mul(b, d.str()))
		}
	}
	return dg_trim(q.bytestr()), rem
}

fn cx_exact_add_signed(a CxExact, b CxExact) CxExact {
	// Align scales.
	mut ad := a.digits
	mut bd := b.digits
	mut sc := a.scale
	if a.scale < b.scale {
		for _ in 0 .. b.scale - a.scale {
			ad += '0'
		}
		sc = b.scale
	} else if b.scale < a.scale {
		for _ in 0 .. a.scale - b.scale {
			bd += '0'
		}
	}
	ad = dg_trim(ad)
	bd = dg_trim(bd)
	if a.neg == b.neg {
		return CxExact{
			neg:    a.neg
			digits: dg_add(ad, bd)
			scale:  sc
		}
	}
	c := dg_cmp(ad, bd)
	if c == 0 {
		return CxExact{
			neg:    false
			digits: '0'
			scale:  sc
		}
	}
	if c > 0 {
		return CxExact{
			neg:    a.neg
			digits: dg_sub(ad, bd)
			scale:  sc
		}
	}
	return CxExact{
		neg:    b.neg
		digits: dg_sub(bd, ad)
		scale:  sc
	}
}

// cx_exact_add / cx_exact_sub / cx_exact_mul / cx_exact_div: the image-level
// entry points. Each is a two-line dispatcher over the #1234 fast lane
// (exact_fast_* below) with the digit path — `*_digits`, the ORACLE — as the
// unconditional fallback. The digit routines below are UNCHANGED from before
// #1234 apart from their names.
pub fn cx_exact_add(a string, b string) string {
	if !cx_exact_no_fastpath {
		if r := exact_fast_add(a, b) {
			return r
		}
		// cx-private#1820 §6: a longer operand takes the eight-digit /
		// base-10^8 lane (numeric_exact_big.v), the same answer.
		if r := exact_big_add(a, b) {
			return r
		}
	}
	return cx_exact_add_digits(a, b)
}

pub fn cx_exact_sub(a string, b string) string {
	if !cx_exact_no_fastpath {
		if r := exact_fast_sub(a, b) {
			return r
		}
		// cx-private#1820 §6: a longer operand takes the eight-digit /
		// base-10^8 lane (numeric_exact_big.v), the same answer.
		if r := exact_big_sub(a, b) {
			return r
		}
	}
	return cx_exact_sub_digits(a, b)
}

pub fn cx_exact_mul(a string, b string) string {
	if !cx_exact_no_fastpath {
		if r := exact_fast_mul(a, b) {
			return r
		}
		// cx-private#1820 §6: a longer operand takes the eight-digit /
		// base-10^8 lane (numeric_exact_big.v), the same answer.
		if r := exact_big_mul(a, b) {
			return r
		}
	}
	return cx_exact_mul_digits(a, b)
}

pub fn cx_exact_div(a string, b string) !string {
	if !cx_exact_no_fastpath {
		if r := exact_fast_div(a, b) {
			if r.nonterminating {
				return error('non-terminating decimal division — supply a rounding context (cx-err:CXER3002)')
			}
			return r.out
		}
	}
	return cx_exact_div_digits(a, b)
}

fn cx_exact_add_digits(a string, b string) string {
	return cx_exact_add_signed(cx_exact_parse(a), cx_exact_parse(b)).render()
}

fn cx_exact_sub_digits(a string, b string) string {
	mut bb := cx_exact_parse(b)
	if bb.digits != '0' {
		bb.neg = !bb.neg
	}
	return cx_exact_add_signed(cx_exact_parse(a), bb).render()
}

fn cx_exact_mul_digits(a string, b string) string {
	aa := cx_exact_parse(a)
	bb := cx_exact_parse(b)
	return CxExact{
		neg:    aa.neg != bb.neg && aa.digits != '0' && bb.digits != '0'
		digits: dg_mul(aa.digits, bb.digits)
		scale:  aa.scale + bb.scale
	}.render()
}

// cx_exact_div_digits computes the EXACT quotient of two decimal images.
// Errors when the quotient does not terminate (the reduced denominator
// carries a prime factor other than 2 or 5) — the L44 rounding-context rule:
// without an explicit context, a non-terminating division is CXER3002.
fn cx_exact_div_digits(a string, b string) !string {
	aa := cx_exact_parse(a)
	bb := cx_exact_parse(b)
	if bb.digits == '0' {
		return error('division by zero')
	}
	if aa.digits == '0' {
		return '0'
	}
	// value = (aa/bb) × 10^(bb.scale − aa.scale). Strip 2s and 5s from the
	// denominator; whatever remains must divide the numerator exactly.
	mut den := bb.digits
	mut twos := 0
	mut fives := 0
	for {
		q, r := dg_divmod_small(den, 2)
		if r != 0 {
			break
		}
		den = q
		twos++
	}
	for {
		q, r := dg_divmod_small(den, 5)
		if r != 0 {
			break
		}
		den = q
		fives++
	}
	mut num := aa.digits
	if den != '1' {
		q, r := dg_divmod(num, den)
		if r != '0' {
			return error('non-terminating decimal division — supply a rounding context (cx-err:CXER3002)')
		}
		num = q
	}
	// Divide by the remaining 2^twos·5^fives by multiplying into powers of
	// ten: ÷2 = ×5/10, ÷5 = ×2/10.
	for _ in 0 .. twos {
		num = dg_mul(num, '5')
	}
	for _ in 0 .. fives {
		num = dg_mul(num, '2')
	}
	mut res := CxExact{
		neg:    aa.neg != bb.neg
		digits: dg_trim(num)
		scale:  twos + fives + aa.scale - bb.scale
	}
	if res.scale < 0 {
		for _ in 0 .. -res.scale {
			res.digits += '0'
		}
		res.scale = 0
	}
	if res.digits == '0' {
		res.neg = false
	}
	return res.render()
}

// ── The ≤18-digit fixed-point fast lane (#1234) ──────────────────────────────
//
// A bare fraction literal IS a decimal (L44), so every money-shaped
// `+ − × ÷` lands in the four entry points above — and the digit path pays
// roughly four allocations per binary op: two parses that build magnitude
// STRINGS, a schoolbook routine that builds another, and a render that
// concatenates a fourth. Money is nowhere near the range that needs digit
// strings: 18 significant digits is 10^18 and a u64 holds 1.8×10^19.
//
// So when BOTH images parse to a magnitude of at most 18 significant digits,
// the SAME arithmetic runs on {neg, mant u64, scale} with an overflow check
// at every step — the alignment multiply by 10^k, the add/sub, the multiply,
// and ÷'s 2/5 stripping and ×5/×2 re-scaling — and a byte-exact renderer
// replaces CxExact.render(). On ANY overflow, and on any shape the lane does
// not model (more than 18 significant digits, an exponent or a second point,
// a zero operand in ÷), the call falls through to the digit path UNCHANGED.
//
// The digit path is the ORACLE: it is not edited, it is still directly
// callable (cx_exact_*_digits), and it alone decides every case the fast lane
// declines. numeric_exact_fast_test.v is the differential proof — 200 000
// random operand pairs per operator, compared byte for byte (and for ÷,
// verdict for verdict) against the oracle.
//
// The SEMANTICS are untouched: scale max(s₁,s₂) for + and −, s₁+s₂ for ×;
// ÷ strips 2s and 5s from the denominator and refuses CXER3002 when what
// remains does not divide the numerator; a zero result normalises to
// non-negative; the render pads the magnitude with leading zeros to the scale
// before placing the point, so `0` at scale 2 is `0.00` and `1.10` keeps its
// scale (`1.10 ≢ 1.1` as bytes).

// cx_exact_no_fastpath is the #1234 DIFFER hook: the process-wide disarm that
// forces the digit path. Same discipline as #1139's CX_MATCH_NO_FASTPATH —
// the env var is read ONCE per program (new_env seeds it through
// cx_exact_set_no_fastpath), never on the arithmetic hot path, which pays
// exactly one bool read. Declared in the block form WITHOUT an initializer,
// matching regex_re2_cache.v and the code-module globals (a top-level
// `__global x = false` has SEGFAULTED under parallel test jobs); V
// zero-initializes, so the fast lane is ARMED until something disarms it.
__global (
	cx_exact_no_fastpath bool
)

const cx_exact_no_fastpath_marker = 'CX_EXACT_NO_FASTPATH'

// cx_exact_no_fastpath_default reads the disarm env var. Call it once per
// program — never per op.
pub fn cx_exact_no_fastpath_default() bool {
	return os.getenv(cx_exact_no_fastpath_marker) == '1'
}

// cx_exact_set_no_fastpath seeds the process-wide disarm. Guarded so the
// write happens at most ONCE per process rather than on every new_env: the
// seed is os.getenv of a marker nothing sets at runtime, so every caller
// stores the same value, and new_env is reachable from more than the main
// thread (planar query, the xsp journal, the dispatcher bridge). A repeated
// identical store is a benign race, but it is still a race the #1219/#1229
// class taught us not to leave lying around — read-and-skip closes it after
// the first call.
pub fn cx_exact_set_no_fastpath(on bool) {
	if cx_exact_no_fastpath != on {
		cx_exact_no_fastpath = on
	}
}

// exact_fast_max_digits — 10^18 − 1 is the largest magnitude the lane
// admits, which leaves a full decimal order of headroom inside u64 for one
// carry (`999999999999999999 + 1` stays exact) and for the ×10 of an
// alignment step to be caught by a division check rather than by wrapping.
const exact_fast_max_digits = 18

const exact_fast_u64_max = u64(18446744073709551615)

const exact_fast_pow10 = [u64(1), 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000,
	1000000000, 10000000000, 100000000000, 1000000000000, 10000000000000, 100000000000000,
	1000000000000000, 10000000000000000, 100000000000000000, 1000000000000000000]

// exact_fast_render_cap bounds the stack render buffer. A scale is bounded
// only by the authored image (`0.000…1`), so a rendering that would not fit
// is declined and the digit path takes it.
const exact_fast_render_cap = 120

struct ExactFast {
mut:
	neg   bool
	mant  u64
	scale int
}

// exact_fast_parse maps an image onto {neg, mant, scale}, or none when the
// lane does not model it. It reproduces cx_exact_parse EXACTLY for everything
// it accepts: leading zeros are not significant, the scale is the AUTHORED
// fraction length (trailing zeros included, so `1.10` keeps scale 2), and a
// zero magnitude is never negative (`-0.00` parses non-negative).
@[direct_array_access]
fn exact_fast_parse(img string) ?ExactFast {
	if img.len == 0 {
		return none
	}
	mut i := 0
	mut neg := false
	c0 := img[0]
	if c0 == `-` {
		neg = true
		i = 1
	} else if c0 == `+` {
		i = 1
	}
	mut mant := u64(0)
	mut nsig := 0
	mut scale := 0
	mut dot := false
	mut any := false
	for ; i < img.len; i++ {
		c := img[i]
		if c == `.` {
			// cx_exact_parse splits on the FIRST point and folds whatever
			// follows into the magnitude — a second point makes its digit
			// string non-numeric. Decline rather than reproduce that.
			if dot {
				return none
			}
			dot = true
			continue
		}
		if c < `0` || c > `9` {
			return none
		}
		any = true
		if dot {
			scale++
		}
		if mant == 0 && c == `0` {
			continue // leading zero: counted for the scale, not significant
		}
		nsig++
		if nsig > exact_fast_max_digits {
			return none
		}
		mant = mant * 10 + u64(c - `0`)
	}
	if !any {
		return none
	}
	return ExactFast{
		neg:   neg && mant != 0
		mant:  mant
		scale: scale
	}
}

// exact_fast_shift multiplies by 10^k, declining on overflow.
@[inline]
fn exact_fast_shift(m u64, k int) ?u64 {
	if m == 0 {
		return u64(0)
	}
	if k < 0 || k >= exact_fast_pow10.len {
		return none
	}
	p := exact_fast_pow10[k]
	if m > exact_fast_u64_max / p {
		return none
	}
	return m * p
}

@[inline]
fn exact_fast_mul_u64(a u64, b u64) ?u64 {
	if a == 0 || b == 0 {
		return u64(0)
	}
	if a > exact_fast_u64_max / b {
		return none
	}
	return a * b
}

@[inline]
fn exact_fast_add_u64(a u64, b u64) ?u64 {
	s := a + b
	if s < a {
		return none
	}
	return s
}

// exact_fast_render is byte-identical to CxExact.render() for the same
// (neg, digits, scale): at scale 0 the magnitude is the whole image; other-
// wise the magnitude is padded with leading zeros until it is LONGER than
// the scale and the point is placed `scale` digits from the right — so a
// magnitude no longer than the scale renders as `0.` followed by the
// zero-padded digits.
@[direct_array_access]
fn exact_fast_render(neg bool, mant u64, scale int) ?string {
	// Digits of the magnitude, least significant first. 20 covers u64.
	mut rev := [20]u8{}
	mut nd := 0
	mut m := mant
	for {
		rev[nd] = u8(`0` + int(m % 10))
		nd++
		m /= 10
		if m == 0 {
			break
		}
	}
	if exact_fast_render_len(neg, nd, scale) > exact_fast_render_cap {
		return none
	}
	mut buf := [128]u8{}
	mut p := 0
	if neg {
		buf[p] = `-`
		p++
	}
	if scale == 0 {
		for i := nd - 1; i >= 0; i-- {
			buf[p] = rev[i]
			p++
		}
	} else if nd > scale {
		for i := nd - 1; i >= scale; i-- {
			buf[p] = rev[i]
			p++
		}
		buf[p] = `.`
		p++
		for i := scale - 1; i >= 0; i-- {
			buf[p] = rev[i]
			p++
		}
	} else {
		buf[p] = `0`
		p++
		buf[p] = `.`
		p++
		for _ in 0 .. scale - nd {
			buf[p] = `0`
			p++
		}
		for i := nd - 1; i >= 0; i-- {
			buf[p] = rev[i]
			p++
		}
	}
	buf[p] = 0
	return unsafe { tos_clone(&buf[0]) }
}

// exact_fast_add_signed mirrors cx_exact_add_signed: align to the wider
// scale, then add magnitudes on like signs or subtract the smaller from the
// larger on unlike ones, the result carrying the LARGER magnitude's sign.
// Equal magnitudes of unlike sign are the normalised non-negative zero AT
// the common scale (so `1.10 - 1.10` is `0.00`).
fn exact_fast_add_signed(a ExactFast, b ExactFast) ?ExactFast {
	mut ad := a.mant
	mut bd := b.mant
	mut sc := a.scale
	if a.scale < b.scale {
		ad = exact_fast_shift(ad, b.scale - a.scale)?
		sc = b.scale
	} else if b.scale < a.scale {
		bd = exact_fast_shift(bd, a.scale - b.scale)?
	}
	if a.neg == b.neg {
		// A zero magnitude parses non-negative, so a like-sign sum of zero
		// can only come from two zeros — already non-negative.
		return ExactFast{
			neg:   a.neg
			mant:  exact_fast_add_u64(ad, bd)?
			scale: sc
		}
	}
	if ad == bd {
		return ExactFast{
			neg:   false
			mant:  0
			scale: sc
		}
	}
	if ad > bd {
		return ExactFast{
			neg:   a.neg
			mant:  ad - bd
			scale: sc
		}
	}
	return ExactFast{
		neg:   b.neg
		mant:  bd - ad
		scale: sc
	}
}

fn exact_fast_add(a string, b string) ?string {
	fa := exact_fast_parse(a)?
	fb := exact_fast_parse(b)?
	r := exact_fast_add_signed(fa, fb)?
	out := exact_fast_render(r.neg, r.mant, r.scale)?
	return out
}

fn exact_fast_sub(a string, b string) ?string {
	fa := exact_fast_parse(a)?
	mut fb := exact_fast_parse(b)?
	if fb.mant != 0 {
		fb.neg = !fb.neg
	}
	r := exact_fast_add_signed(fa, fb)?
	out := exact_fast_render(r.neg, r.mant, r.scale)?
	return out
}

fn exact_fast_mul(a string, b string) ?string {
	fa := exact_fast_parse(a)?
	fb := exact_fast_parse(b)?
	m := exact_fast_mul_u64(fa.mant, fb.mant)?
	out := exact_fast_render(fa.neg != fb.neg && m != 0, m, fa.scale + fb.scale)?
	return out
}

// ExactFastQuot carries ÷'s two fast outcomes apart: a rendered quotient, or
// the CXER3002 refusal. `none` from exact_fast_div is neither — it is the
// lane declining, and the digit path then decides.
struct ExactFastQuot {
	nonterminating bool
	out            string
}

fn exact_fast_div(a string, b string) ?ExactFastQuot {
	fa := exact_fast_parse(a)?
	fb := exact_fast_parse(b)?
	q := exact_fast_quot(fa, fb)?
	if q.nonterminating {
		return ExactFastQuot{
			nonterminating: true
			out:            ''
		}
	}
	out := exact_fast_render(q.quot.neg, q.quot.mant, q.quot.scale)?
	return ExactFastQuot{
		nonterminating: false
		out:            out
	}
}

// ExactFastQ is exact_fast_quot's answer: the exact quotient as a fixed
// point, or the non-terminating flag (the digit path's CXER3002); `none` is
// the lane declining (a zero on either side, a magnitude past u64).
struct ExactFastQ {
	nonterminating bool
	quot           ExactFast
}

// exact_fast_quot is ÷ on the lane's fixed points — the one body behind
// exact_fast_div (images) and cx_exact_fix_div (a decimal held as its value,
// cx-core-data#75): the denominator's 2s and 5s divided out as powers of
// ten, whatever remains dividing the numerator exactly or the quotient does
// not terminate.
fn exact_fast_quot(fa ExactFast, fb ExactFast) ?ExactFastQ {
	// A zero on either side is the digit path's own decision, in its own
	// order — division by zero is checked BEFORE a zero dividend, and a zero
	// dividend returns the bare `0`, NOT a zero at the result scale. Decline
	// rather than restate two rules that would then exist twice.
	if fa.mant == 0 || fb.mant == 0 {
		return none
	}
	mut den := fb.mant
	mut twos := 0
	mut fives := 0
	for den % 2 == 0 {
		den /= 2
		twos++
	}
	for den % 5 == 0 {
		den /= 5
		fives++
	}
	mut num := fa.mant
	if den != 1 {
		if num % den != 0 {
			return ExactFastQ{
				nonterminating: true
			}
		}
		num /= den
	}
	// Divide out the remaining 2^twos·5^fives by multiplying into powers of
	// ten: ÷2 = ×5/10, ÷5 = ×2/10. Every step is overflow-checked.
	for _ in 0 .. twos {
		num = exact_fast_mul_u64(num, 5)?
	}
	for _ in 0 .. fives {
		num = exact_fast_mul_u64(num, 2)?
	}
	mut sc := twos + fives + fa.scale - fb.scale
	if sc < 0 {
		num = exact_fast_shift(num, -sc)?
		sc = 0
	}
	return ExactFastQ{
		nonterminating: false
		quot:           ExactFast{
			neg:   fa.neg != fb.neg && num != 0
			mant:  num
			scale: sc
		}
	}
}

// cx_exact_div_ctx — decimal division under an explicit rounding context
// (stream 11 §5, L44: "÷ requires an explicit rounding context (precision
// + mode)"): the exact quotient rounded to `scale` fractional digits per
// `mode` (:half-up | :half-even | :down | :up). This is the ONLY way to
// divide a non-terminating quotient; cx_exact_div stays the exact form.
pub fn cx_exact_div_ctx(a string, b string, scale int, mode string) !string {
	if scale < 0 {
		return error('rounding context: precision must be >= 0')
	}
	aa := cx_exact_parse(a)
	bb := cx_exact_parse(b)
	if bb.digits == '0' {
		return error('division by zero')
	}
	if aa.digits == '0' {
		mut z := CxExact{
			neg:    false
			digits: '0'
			scale:  scale
		}
		if scale > 0 {
			z.digits = '0'
		}
		return z.render()
	}
	// |a/b| × 10^(scale+1) = (aa.digits × 10^bb.scale) / (bb.digits ×
	// 10^aa.scale) × 10^(scale+1) — pad both sides non-negatively.
	num := aa.digits + '0'.repeat(bb.scale + scale + 1)
	den := bb.digits + '0'.repeat(aa.scale)
	q, r := dg_divmod_sel(num, den)
	// split off the rounding digit (the scale+1-th fractional digit).
	mut body := '0'
	mut rd := 0
	if q.len > 1 {
		body = q[..q.len - 1]
	}
	rd = int(q[q.len - 1] - `0`)
	rest_nonzero := r != '0'
	mut round_up := false
	match mode {
		':down', 'down' {
			round_up = false
		}
		':up', 'up' {
			round_up = rd > 0 || rest_nonzero
		}
		':half-up', 'half-up' {
			round_up = rd >= 5
		}
		':half-even', 'half-even' {
			if rd > 5 || (rd == 5 && rest_nonzero) {
				round_up = true
			} else if rd == 5 && !rest_nonzero {
				last := body[body.len - 1]
				round_up = (last - `0`) % 2 == 1
			}
		}
		else {
			return error('rounding context: unknown mode `${mode}` (:half-up | :half-even | :down | :up)')
		}
	}

	if round_up {
		body = dg_add(body, '1')
	}
	res := CxExact{
		neg:    aa.neg != bb.neg && dg_trim(body) != '0'
		digits: dg_trim(body)
		scale:  scale
	}
	return res.render()
}

// cx_exact_int_divmod: truncated integer division over integer images
// (bigint ⊕ int lanes). Signs follow truncation-toward-zero.
pub fn cx_exact_int_divmod(a string, b string) !(string, string) {
	if !cx_exact_no_fastpath {
		// cx-core-data#62: limbs read from the images without a copy.
		q, r := exact_big_int_divmod(a, b) or { return cx_exact_int_divmod_digits(a, b) }
		return q, r
	}
	return cx_exact_int_divmod_digits(a, b)
}

fn cx_exact_int_divmod_digits(a string, b string) !(string, string) {
	aa := cx_exact_parse(a)
	bb := cx_exact_parse(b)
	if bb.digits == '0' {
		return error('division by zero')
	}
	if aa.scale != 0 || bb.scale != 0 {
		return error('integer division over non-integer images')
	}
	q, r := dg_divmod_sel(aa.digits, bb.digits)
	qs := if aa.neg != bb.neg && q != '0' { '-' + q } else { q }
	rs := if aa.neg && r != '0' { '-' + r } else { r }
	return qs, rs
}

// cx_exact_mod computes the EXACT remainder `a − b × trunc(a/b)` over two
// decimal/bigint images, with the SIGN OF THE DIVIDEND (XPath 3.1 §3.5, the
// same rule the int and float lanes already follow) and scale max(s₁,s₂).
//
// The scale is not a free choice — L44 forces it by composition. The
// remainder IS a subtraction (`a − b×q`), `q` is integral so `b×q` carries
// scale s₂ (L44's `×` rule: s₁+s₂ with s(q)=0), and L44's `−` rule is
// max(s₁,s₂). Hence max(s₁,s₂), which is exactly the common scale the two
// operands align to below.
//
// Unlike `÷`, this ALWAYS terminates and is ALWAYS exact — the quotient is
// truncated to an integer, so no rounding context is ever needed and
// CXER3002 cannot arise. Aligning both operands to the common scale makes
// their digit strings integers, so one integer divmod yields the remainder.
pub fn cx_exact_mod(a string, b string) !string {
	if !cx_exact_no_fastpath {
		// cx-core-data#62: limbs read from the images without a copy.
		if r := exact_big_mod(a, b) {
			return r
		}
	}
	return cx_exact_mod_digits(a, b)
}

fn cx_exact_mod_digits(a string, b string) !string {
	aa := cx_exact_parse(a)
	bb := cx_exact_parse(b)
	if bb.digits == '0' {
		return error('division by zero')
	}
	sc := if aa.scale > bb.scale { aa.scale } else { bb.scale }
	mut ad := aa.digits
	mut bd := bb.digits
	for _ in 0 .. sc - aa.scale {
		ad += '0'
	}
	for _ in 0 .. sc - bb.scale {
		bd += '0'
	}
	_, r := dg_divmod_sel(dg_trim(ad), dg_trim(bd))
	return CxExact{
		neg:    aa.neg && r != '0'
		digits: r
		scale:  sc
	}.render()
}

// cx_exact_idiv computes the EXACT integral quotient `trunc(a/b)` over two
// decimal/bigint images — `[$idiv]`'s exact-family lane (#1044) and the
// complement of cx_exact_mod above: `a = b × idiv(a,b) + mod(a,b)` holds by
// construction, both truncating toward zero (code.md §6.5 / XPath 3.1 §3.5).
//
// Like `%` and UNLIKE `÷`, this ALWAYS terminates and is ALWAYS exact, so no
// rounding context is ever needed and CXER3002 cannot arise here: `idiv` does
// not ASK for the quotient's fractional part, and truncation toward zero is
// §6.5's own already-normative rounding, not an invented one. L44 leaves the
// scale/mode question open only for `÷`, which is a different question.
//
// Aligning both operands to the common scale makes their digit strings
// integers whose shared 10^k factor cancels in the quotient, so a single
// integer divmod yields it — and the quotient is integral, hence scale 0.
pub fn cx_exact_idiv(a string, b string) !string {
	if !cx_exact_no_fastpath {
		// cx-core-data#62: limbs read from the images without a copy.
		if r := exact_big_idiv(a, b) {
			return r
		}
	}
	return cx_exact_idiv_digits(a, b)
}

fn cx_exact_idiv_digits(a string, b string) !string {
	aa := cx_exact_parse(a)
	bb := cx_exact_parse(b)
	if bb.digits == '0' {
		return error('division by zero')
	}
	sc := if aa.scale > bb.scale { aa.scale } else { bb.scale }
	mut ad := aa.digits
	mut bd := bb.digits
	for _ in 0 .. sc - aa.scale {
		ad += '0'
	}
	for _ in 0 .. sc - bb.scale {
		bd += '0'
	}
	q, _ := dg_divmod_sel(dg_trim(ad), dg_trim(bd))
	return CxExact{
		neg:    aa.neg != bb.neg && q != '0'
		digits: q
		scale:  0
	}.render()
}

// cx_decimal_image_from_float renders a finite double as a FIXED-POINT
// decimal image (L44 float→decimal cast: shortest-round-trip digits per
// Ryū/L18, expanded — the decimal surface has no exponent form). none for
// NaN/±Inf.
pub fn cx_decimal_image_from_float(v f64) ?string {
	if !cx_f64_is_finite(v) {
		return none
	}
	img := cx_format_float(v)
	eidx := img.index('e') or { return img }
	mant := img[..eidx]
	exp := img[eidx + 1..].int()
	neg := mant.starts_with('-')
	m := if neg { mant[1..] } else { mant }
	dot := m.index('.') or { m.len }
	digits := m.replace('.', '')
	frac_len := digits.len - dot
	mut e := CxExact{
		neg:    neg
		digits: dg_trim(digits)
		scale:  frac_len - exp
	}
	if e.scale < 0 {
		for _ in 0 .. -e.scale {
			e.digits += '0'
		}
		e.scale = 0
	}
	if e.digits == '0' {
		e.neg = false
	}
	return e.render()
}

// ── Exact unary math (I1 stream 11 — math.md §4.4 non-transcendentals) ──────

pub fn cx_exact_abs(img string) string {
	e := cx_exact_parse(img)
	return CxExact{
		neg:    false
		digits: e.digits
		scale:  e.scale
	}.render()
}

// cx_exact_floor / cx_exact_ceiling / cx_exact_round_half_away return the
// INTEGRAL digit image (no fraction) of the rounded value.
pub fn cx_exact_floor(img string) string {
	e := cx_exact_parse(img)
	ip, frac_nonzero := exact_int_part(e)
	if !e.neg || !frac_nonzero {
		return if e.neg && ip != '0' { '-' + ip } else { ip }
	}
	bumped := dg_add(ip, '1')
	return '-' + bumped
}

pub fn cx_exact_ceiling(img string) string {
	e := cx_exact_parse(img)
	ip, frac_nonzero := exact_int_part(e)
	if e.neg || !frac_nonzero {
		return if e.neg && ip != '0' { '-' + ip } else { ip }
	}
	return dg_add(ip, '1')
}

// Half-away-from-zero (XPath fn:round).
pub fn cx_exact_round_half_away(img string) string {
	e := cx_exact_parse(img)
	ip, _ := exact_int_part(e)
	mut out := ip
	if first_frac_digit(e) >= 5 {
		out = dg_add(ip, '1')
	}
	if e.neg && out != '0' {
		return '-' + out
	}
	return out
}

// exact_int_part returns (integer digit image, fraction-nonzero?).
fn exact_int_part(e CxExact) (string, bool) {
	mut d := e.digits
	if e.scale == 0 {
		return d, false
	}
	for d.len <= e.scale {
		d = '0' + d
	}
	cut := d.len - e.scale
	frac := d[cut..]
	mut nonzero := false
	for c in frac {
		if c != `0` {
			nonzero = true
			break
		}
	}
	return dg_trim(d[..cut]), nonzero
}

fn first_frac_digit(e CxExact) int {
	if e.scale == 0 {
		return 0
	}
	mut d := e.digits
	for d.len <= e.scale {
		d = '0' + d
	}
	return int(d[d.len - e.scale] - `0`)
}

// cx_decimal_image_from_json_number renders a JSON number literal
// (mantissa [.frac] [e exp]) as an EXACT fixed-point decimal image — JSON
// decimal text is always exactly representable in fixed point, so the
// documented `all-decimal` mode can be genuinely exact (I1 stream 11,
// defect D). none for malformed input.
//
// Its ONE caller is parser_json_strict.v's number reader, which is now a
// same-module call: this helper sat in Ring 0 to serve a Ring-1 parser, the
// seam already leaking upward that CR-1 (#1126) closed by moving the parser
// down rather than moving this up.
pub fn cx_decimal_image_from_json_number(raw string) ?string {
	mut s := raw
	mut neg := false
	if s.starts_with('-') {
		neg = true
		s = s[1..]
	} else if s.starts_with('+') {
		s = s[1..]
	}
	mut exp := 0
	eidx := s.index_any('eE')
	if eidx >= 0 {
		exp = s[eidx + 1..].int()
		s = s[..eidx]
	}
	mut int_part := s
	mut frac := ''
	if idx := s.index('.') {
		int_part = s[..idx]
		frac = s[idx + 1..]
	}
	if int_part.len == 0 && frac.len == 0 {
		return none
	}
	if (int_part.len > 0 && !is_all_digits(int_part)) || (frac.len > 0 && !is_all_digits(frac)) {
		return none
	}
	mut e := CxExact{
		neg:    neg
		digits: dg_trim(int_part + frac)
		scale:  frac.len - exp
	}
	if e.scale < 0 {
		for _ in 0 .. -e.scale {
			e.digits += '0'
		}
		e.scale = 0
	}
	if e.digits == '0' {
		e.neg = false
	}
	return e.render()
}

// exact_fast_digits counts the decimal digits of a magnitude (1 for zero; 20
// covers u64) — the digit loop of exact_fast_render without its buffer.
@[inline]
fn exact_fast_digits(mant u64) int {
	mut nd := 0
	mut m := mant
	for {
		nd++
		m /= 10
		if m == 0 {
			break
		}
	}
	return nd
}

// exact_fast_render_len is the byte length exact_fast_render's image has for
// a sign, `nd` magnitude digits and a scale — the sign, the digits, the point
// when there is a fraction, and the `0.` with its leading zeros when the
// magnitude sits inside the fraction. One arithmetic for the render and for
// fix_of's admit (cx-private#1925): the payload's admit used to render the
// image to prove the cap, one string per fixed-point result.
@[inline]
fn exact_fast_render_len(neg bool, nd int, scale int) int {
	mut total := if neg { 1 } else { 0 }
	if scale == 0 {
		total += nd
	} else if nd > scale {
		total += nd + 1 // the point
	} else {
		total += scale + 2 // '0', the point, `scale` fraction digits
	}
	return total
}
