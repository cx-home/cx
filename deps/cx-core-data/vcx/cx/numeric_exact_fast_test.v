module cx

import os

// numeric_exact_fast_test.v — the #1234 DIFFERENTIAL proof.
//
// The ≤18-digit fixed-point fast lane in numeric_exact.v must be
// indistinguishable from the schoolbook digit path it shortcuts. Not
// "close": IDENTICAL BYTES, because a decimal's scale is its identity
// (`1.10 ≢ 1.1`), and identical VERDICTS for ÷, because a non-terminating
// quotient is a refusal, not a value.
//
// So the digit path is kept intact and callable (cx_exact_*_digits) and is
// used here as the ORACLE. Every assertion below compares the fast lane's
// OWN output — exact_fast_add / _sub / _mul / _div, not just the public
// dispatcher — against it, so the test cannot go vacuously green if the
// dispatcher ever stopped reaching the lane. Each loop also COUNTS how often
// the lane actually answered and refuses to pass on a count that says it
// mostly declined.
//
// Operands are random: sign (including a rare leading `+`), 1..20
// significant digits (so ~10% of operands, ~19% of pairs, exceed the
// 18-digit window and exercise the fallback), scale 0..9, redundant leading
// zeros, explicit trailing zeros (the `1.10` shape), and ~8% zeros — which,
// with a negative sign and a scale, are the `-0.00` shape. The RNG is seeded
// from a fixed constant, so a failure reproduces exactly; the failing pair is
// printed before the assert fires.

const fast_diff_iters = 200_000

const fast_diff_seed = u64(0x2545F4914F6CDD1D)

// ── deterministic operand source ─────────────────────────────────────────────

struct FastRng {
mut:
	s u64
}

fn (mut r FastRng) next() u64 {
	mut x := r.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.s = x
	return x
}

// n returns a value in [0, bound).
fn (mut r FastRng) n(bound int) int {
	return int(r.next() % u64(bound))
}

// image builds one random fixed-point decimal image.
fn (mut r FastRng) image() string {
	nsig := 1 + r.n(20) // 1..20 — over 18 is the fallback window
	mut mag := ''
	if r.n(100) < 8 {
		mag = '0'.repeat(1 + r.n(3)) // a zero, sometimes spelled `000`
	} else {
		mut b := []u8{cap: nsig}
		b << u8(`1` + r.n(9)) // no leading zero: all nsig digits are significant
		for _ in 0 .. nsig - 1 {
			b << u8(`0` + r.n(10))
		}
		mag = b.bytestr()
	}
	mut scale := r.n(10) // 0..9
	if r.n(100) < 15 {
		// Explicit trailing zeros at a wider scale — the `1.10` shape, where
		// the scale is identity and must survive the round trip.
		k := 1 + r.n(3)
		mag += '0'.repeat(k)
		scale += k
	}
	nd := mag.len
	mut ip := ''
	mut fp := ''
	if nd > scale {
		ip = mag[..nd - scale]
		fp = mag[nd - scale..]
	} else {
		ip = '0'
		fp = '0'.repeat(scale - nd) + mag
	}
	ip = '0'.repeat(r.n(3)) + ip // redundant leading zeros
	mut s := ip
	if scale > 0 {
		s += '.' + fp
	}
	if r.n(2) == 0 {
		s = '-' + s
	} else if r.n(30) == 0 {
		s = '+' + s
	}
	return s
}

// divisor_image builds an operand for the ÷ loop. A RANDOM divisor almost
// never terminates — the first cut of this test found the fast lane refusing
// CXER3002 on 95% of its answers, which left the actual quotient arithmetic
// (the 2/5 stripping, the ×5/×2 re-scaling and their overflow checks) barely
// exercised. So most divisors here are 2^a·5^b at a random scale, which
// ALWAYS terminates whatever the numerator is, and the rest are plain random
// images that keep the refusal lane covered.
fn (mut r FastRng) divisor_image() string {
	if r.n(100) < 35 {
		return r.image()
	}
	a := r.n(13)
	b := r.n(13)
	mut m := u64(1)
	for _ in 0 .. a {
		if m > 1000000000000000000 / 2 {
			break
		}
		m *= 2
	}
	for _ in 0 .. b {
		if m > 1000000000000000000 / 5 {
			break
		}
		m *= 5
	}
	mut mag := m.str()
	scale := r.n(7)
	mut s := ''
	if mag.len > scale {
		s = mag[..mag.len - scale]
		if scale > 0 {
			s += '.' + mag[mag.len - scale..]
		}
	} else {
		s = '0.' + '0'.repeat(scale - mag.len) + mag
	}
	if r.n(2) == 0 {
		s = '-' + s
	}
	return s
}

// ── helpers: the lane's own verdict, and whether it answered at all ──────────

// div_verdict / div_verdict_digits return (value, error message) — '' for no
// error — so the two paths can be compared on BOTH at once.
fn div_verdict(a string, b string) (string, string) {
	v := cx_exact_div(a, b) or { return '', err.msg() }
	return v, ''
}

fn div_verdict_digits(a string, b string) (string, string) {
	v := cx_exact_div_digits(a, b) or { return '', err.msg() }
	return v, ''
}

fn fast_admits(img string) bool {
	if p := exact_fast_parse(img) {
		return p.scale >= 0
	}
	return false
}

fn fast_takes_add(a string, b string) bool {
	if s := exact_fast_add(a, b) {
		return s.len > 0
	}
	return false
}

fn fast_takes_div(a string, b string) bool {
	if q := exact_fast_div(a, b) {
		return q.nonterminating || q.out.len > 0
	}
	return false
}

// ── differential loops ───────────────────────────────────────────────────────

fn test_fast_add_matches_the_digit_oracle() {
	assert cx_exact_no_fastpath == false, 'the fast lane must be ARMED for this test'
	mut r := FastRng{
		s: fast_diff_seed
	}
	mut hits := 0
	for i in 0 .. fast_diff_iters {
		x := r.image()
		y := r.image()
		want := cx_exact_add_digits(x, y)
		if f := exact_fast_add(x, y) {
			hits++
			if f != want {
				eprintln('#1234 ADD MISMATCH i=${i} a=`${x}` b=`${y}` fast=`${f}` digits=`${want}`')
			}
			assert f == want
		}
		got := cx_exact_add(x, y)
		if got != want {
			eprintln('#1234 ADD DISPATCH MISMATCH i=${i} a=`${x}` b=`${y}` got=`${got}` digits=`${want}`')
		}
		assert got == want
	}
	eprintln('#1234 add: ${fast_diff_iters} random pairs, fast lane answered ${hits}')
	assert hits > fast_diff_iters / 2, 'fast lane answered only ${hits}/${fast_diff_iters}'
}

fn test_fast_sub_matches_the_digit_oracle() {
	mut r := FastRng{
		s: fast_diff_seed + 1
	}
	mut hits := 0
	for i in 0 .. fast_diff_iters {
		x := r.image()
		y := r.image()
		want := cx_exact_sub_digits(x, y)
		if f := exact_fast_sub(x, y) {
			hits++
			if f != want {
				eprintln('#1234 SUB MISMATCH i=${i} a=`${x}` b=`${y}` fast=`${f}` digits=`${want}`')
			}
			assert f == want
		}
		got := cx_exact_sub(x, y)
		if got != want {
			eprintln('#1234 SUB DISPATCH MISMATCH i=${i} a=`${x}` b=`${y}` got=`${got}` digits=`${want}`')
		}
		assert got == want
	}
	eprintln('#1234 sub: ${fast_diff_iters} random pairs, fast lane answered ${hits}')
	assert hits > fast_diff_iters / 2, 'fast lane answered only ${hits}/${fast_diff_iters}'
}

fn test_fast_mul_matches_the_digit_oracle() {
	mut r := FastRng{
		s: fast_diff_seed + 2
	}
	mut hits := 0
	for i in 0 .. fast_diff_iters {
		x := r.image()
		y := r.image()
		want := cx_exact_mul_digits(x, y)
		if f := exact_fast_mul(x, y) {
			hits++
			if f != want {
				eprintln('#1234 MUL MISMATCH i=${i} a=`${x}` b=`${y}` fast=`${f}` digits=`${want}`')
			}
			assert f == want
		}
		got := cx_exact_mul(x, y)
		if got != want {
			eprintln('#1234 MUL DISPATCH MISMATCH i=${i} a=`${x}` b=`${y}` got=`${got}` digits=`${want}`')
		}
		assert got == want
	}
	eprintln('#1234 mul: ${fast_diff_iters} random pairs, fast lane answered ${hits}')
	// × leaves u64 far sooner than +/− do (18 digits × 18 digits is 36), so
	// the lane declines much more often here. A quarter is the floor that
	// still proves it ran.
	assert hits > fast_diff_iters / 4, 'fast lane answered only ${hits}/${fast_diff_iters}'
}

fn test_fast_div_matches_the_digit_oracle() {
	mut r := FastRng{
		s: fast_diff_seed + 3
	}
	mut hits := 0
	mut refusals := 0
	mut values := 0
	for i in 0 .. fast_diff_iters {
		x := r.image()
		y := r.divisor_image()
		wv, werr := div_verdict_digits(x, y)
		if q := exact_fast_div(x, y) {
			hits++
			if q.nonterminating {
				refusals++
				if werr == '' {
					eprintln('#1234 DIV VERDICT MISMATCH i=${i} a=`${x}` b=`${y}` fast=REFUSE digits=`${wv}`')
				}
				assert werr != ''
				assert werr.contains('CXER3002')
			} else {
				values++
				if werr != '' || q.out != wv {
					eprintln('#1234 DIV MISMATCH i=${i} a=`${x}` b=`${y}` fast=`${q.out}` digits=`${wv}` digits_err=`${werr}`')
				}
				assert werr == ''
				assert q.out == wv
			}
		}
		gv, gerr := div_verdict(x, y)
		if gerr != werr || gv != wv {
			eprintln('#1234 DIV DISPATCH MISMATCH i=${i} a=`${x}` b=`${y}` got=`${gv}`/`${gerr}` digits=`${wv}`/`${werr}`')
		}
		assert gerr == werr
		assert gv == wv
	}
	eprintln('#1234 div: ${fast_diff_iters} random pairs, fast lane answered ${hits} (${values} quotients, ${refusals} CXER3002 refusals)')
	assert hits > fast_diff_iters / 2, 'fast lane answered only ${hits}/${fast_diff_iters}'
	assert refusals > fast_diff_iters / 100, 'too few non-terminating quotients (${refusals}) — the refusal lane is undertested'
	assert values > fast_diff_iters / 4, 'too few terminating quotients (${values}) — the quotient arithmetic is undertested'
}

// ── named edge cases ─────────────────────────────────────────────────────────

fn test_fast_named_edges() {
	// The classic float embarrassment the exact lane exists to refuse.
	assert cx_exact_add('0.1', '0.2') == '0.3'
	assert cx_exact_add_digits('0.1', '0.2') == '0.3'

	// ÷'s scale convention: twos + fives + s₁ − s₂ (2 from `1.00`, 3 from 8).
	v1, e1 := div_verdict('1.00', '8')
	d1, de1 := div_verdict_digits('1.00', '8')
	assert e1 == '' && de1 == ''
	assert v1 == '0.12500'
	assert d1 == '0.12500'

	// Money.
	assert cx_exact_add('19.99', '19.99') == '39.98'
	assert cx_exact_mul('19.99', '3') == '59.97'
	assert cx_exact_sub('19.99', '19.99') == '0.00'

	// A zero result normalises to NON-negative and keeps the common scale.
	assert cx_exact_add('-0.00', '0.00') == '0.00'
	assert cx_exact_add_digits('-0.00', '0.00') == '0.00'
	assert cx_exact_sub('1.10', '1.10') == '0.00'
	assert cx_exact_sub_digits('1.10', '1.10') == '0.00'

	// Scale is identity: `1.10` is not `1.1`.
	assert cx_exact_add('1.10', '0.00') == '1.10'
	assert cx_exact_mul('1.10', '1') == '1.10'

	// 19 significant digits: OVER the window, so the lane declines outright
	// and the digit path answers.
	assert !fast_admits('9999999999999999999')
	assert !fast_takes_add('9999999999999999999', '1')
	assert cx_exact_add('9999999999999999999', '1') == '10000000000000000000'
	assert cx_exact_add_digits('9999999999999999999', '1') == '10000000000000000000'

	// 18 significant digits: INSIDE the window — the lane takes it and the
	// 19-digit SUM must come out exact, not wrapped.
	assert fast_admits('999999999999999999')
	assert fast_takes_add('999999999999999999', '1')
	assert cx_exact_add('999999999999999999', '1') == '1000000000000000000'
	assert cx_exact_add_digits('999999999999999999', '1') == '1000000000000000000'
	assert cx_exact_add('999999999999999999', '999999999999999999') == '1999999999999999998'
	assert cx_exact_add_digits('999999999999999999', '999999999999999999') == '1999999999999999998'
	// 18 × 18 digits is 36 — over u64, so × declines where + did not.
	assert cx_exact_mul('999999999999999999', '999999999999999999') == cx_exact_mul_digits('999999999999999999',
		'999999999999999999')

	// A non-terminating quotient is a REFUSAL, from either path, in the same
	// words.
	v2, e2 := div_verdict('1', '3')
	d2, de2 := div_verdict_digits('1', '3')
	assert v2 == '' && d2 == ''
	assert e2 == de2
	assert e2 == 'non-terminating decimal division — supply a rounding context (cx-err:CXER3002)'

	// Terminating quotients.
	assert div_pair_ok('1', '8', '0.125')
	assert div_pair_ok('2.5', '0.5', '5.0')
	assert div_pair_ok('0.001', '1000', '0.000001000')

	// A zero factor keeps the ×-scale s₁+s₂ and drops the sign.
	assert cx_exact_mul('-7.5', '0') == '0.0'
	assert cx_exact_mul_digits('-7.5', '0') == '0.0'

	// A zero operand in ÷ is the digit path's own decision — the lane
	// declines, so the bare `0` (NOT a scaled zero) and the division-by-zero
	// refusal each live in exactly one place.
	assert !fast_takes_div('0.00', '5')
	assert !fast_takes_div('1.00', '0.0')
	v3, e3 := div_verdict('0.00', '5')
	assert e3 == ''
	assert v3 == '0'
	_, e4 := div_verdict('1.00', '0.0')
	assert e4 == 'division by zero'

	// Redundant spellings the parse must fold identically.
	assert cx_exact_add('+0.50', '0.50') == '1.00'
	assert cx_exact_add_digits('+0.50', '0.50') == '1.00'
	assert cx_exact_add('007', '3') == '10'
	assert cx_exact_add_digits('007', '3') == '10'

	// Unequal scales take the wider one (+/−) and the sum (×).
	assert cx_exact_add('1.5', '2.25') == '3.75'
	assert cx_exact_sub('1.5', '2.25') == '-0.75'
	assert cx_exact_mul('1.5', '2.25') == '3.375'
	assert cx_exact_mul('0.5', '0.2') == '0.10'
}

// div_pair_ok asserts BOTH paths divide cleanly to the same expected image.
fn div_pair_ok(a string, b string, want string) bool {
	v, e := div_verdict(a, b)
	d, de := div_verdict_digits(a, b)
	return e == '' && de == '' && v == want && d == want
}

// ── the disarm hook ──────────────────────────────────────────────────────────

// Declared LAST: it flips the process-wide flag, and restores it.
fn test_fast_disarm_hook() {
	assert cx_exact_no_fastpath == false

	os.unsetenv(cx_exact_no_fastpath_marker)
	assert cx_exact_no_fastpath_default() == false
	os.setenv(cx_exact_no_fastpath_marker, '1', true)
	assert cx_exact_no_fastpath_default() == true
	os.unsetenv(cx_exact_no_fastpath_marker)
	assert cx_exact_no_fastpath_default() == false

	// Disarmed, every entry point is the digit path verbatim.
	cx_exact_set_no_fastpath(true)
	assert cx_exact_no_fastpath == true
	assert cx_exact_add('19.99', '19.99') == cx_exact_add_digits('19.99', '19.99')
	assert cx_exact_sub('1.10', '1.10') == cx_exact_sub_digits('1.10', '1.10')
	assert cx_exact_mul('1.10', '2') == cx_exact_mul_digits('1.10', '2')
	assert div_pair_ok('1.00', '8', '0.12500')
	_, e := div_verdict('1', '3')
	assert e.contains('CXER3002')

	cx_exact_set_no_fastpath(false)
	assert cx_exact_no_fastpath == false
}
