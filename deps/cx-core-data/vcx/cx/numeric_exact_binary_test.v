module cx

// numeric_exact_binary_test.v — a bigint held as its value (BigLimbs) keeps
// BINARY limbs, base 2^64 (2^32 at first), little-endian (cx-private#2052, pi-digits: the
// spigot's ~350,000 bigint operations ran on base-10^8 limbs, a division per
// limb per multiplication and ~1,500 limbs at 40,000 bits; Go's math/big
// holds binary limbs). The decimal lane (BgNum, lb_*) keeps base 10^8: this
// test reads only BigLimbs. The image oracle is the digit path
// (cx_exact_*_digits), as numeric_exact_big_test.v uses it.

const bin_diff_iters = 4000

struct BinRng {
mut:
	s u64
}

fn (mut r BinRng) next() u64 {
	mut x := r.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.s = x
	return x
}

fn (mut r BinRng) n(bound int) int {
	return int(r.next() % u64(bound))
}

fn (mut r BinRng) img(max_digits int) string {
	nd := 1 + r.n(max_digits)
	mut b := []u8{cap: nd + 1}
	if r.n(3) == 0 {
		b << `-`
	}
	b << u8(`1` + r.n(9))
	for _ in 0 .. nd - 1 {
		b << u8(`0` + r.n(10))
	}
	return b.bytestr()
}

// cx-private#2051 lever 4 (pi-digits 3.5x Go on binary 2^32 limbs, cx-examples#249):
// the limbs are 64-bit words, base 2^64 — a limb product is one 128-bit
// multiply (mul + umulh), a carry rides the word, and every kernel walks half
// the limbs it walked in base 2^32 (~520 for pi-digits 10,000 instead of ~1,040).
fn test_big_limbs_are_binary_base_2_64() {
	a := big_from_i64(i64(1) << 40)
	assert a.limbs.len == 1, 'limbs of 2^40: ${a.limbs}'
	assert u64(a.limbs[0]) == u64(1) << 40, 'the limb of 2^40: ${a.limbs}'
	b := big_from_i64(-9223372036854775807 - 1)
	assert b.limbs.len == 1 && b.neg, 'limbs of -2^63: ${b.limbs}'
	assert big_to_i64(b) or { 0 } == -9223372036854775807 - 1
	c := big_from_image('18446744073709551616') or { panic('no limbs') } // 2^64
	assert c.limbs.len == 2, 'limbs of 2^64: ${c.limbs}'
	assert u64(c.limbs[0]) == 0 && u64(c.limbs[1]) == 1, 'limbs of 2^64: ${c.limbs}'
	assert big_image(c) == '18446744073709551616'
	assert big_to_i64(a) or { -1 } == i64(1) << 40
	assert big_to_i64(c) == none
	// a factor of any i64 multiplies limb by limb (one 128-bit product each)
	d := big_from_image('340282366920938463463374607431768211456') or { panic('no limbs') } // 2^128
	assert d.limbs.len == 3, 'limbs of 2^128: ${d.limbs}'
	e := big_mul_i64_owned(big_copy(d, false), true, i64(1) << 62)
	assert e.limbs.len == 3, 'limbs of 2^190: ${e.limbs}'
	assert big_image(e) == cx_exact_mul_digits('340282366920938463463374607431768211456', '4611686018427387904')
}

// bin_oracle_divmod: trunc(a / b) and a - b * trunc(a / b) on the digit
// oracle (dg_divmod over magnitudes; the quotient's sign is the operands',
// the remainder's the dividend's; a zero is never negative)
fn bin_oracle_divmod(ai string, bi string) (string, string) {
	a := cx_exact_parse(ai)
	b := cx_exact_parse(bi)
	q, m := dg_divmod(a.digits, b.digits)
	qs := if q != '0' && a.neg != b.neg { '-' + q } else { q }
	ms := if m != '0' && a.neg { '-' + m } else { m }
	return qs, ms
}

fn test_binary_limb_arithmetic_matches_the_digit_oracle() {
	mut r := BinRng{
		s: 0x9e3779b97f4a7c15
	}
	for i in 0 .. bin_diff_iters {
		ai := r.img(if i % 7 == 0 { 300 } else { 40 })
		bi := r.img(if i % 5 == 0 { 300 } else { 24 })
		a := big_from_image(ai) or { panic('a: ${ai}') }
		b := big_from_image(bi) or { panic('b: ${bi}') }
		assert big_image(a) == ai, 'round trip ${ai} -> ${big_image(a)}'
		assert big_image(big_add(a, b)) == cx_exact_add_digits(ai, bi), '${ai} + ${bi}'
		assert big_image(big_sub(a, b)) == cx_exact_sub_digits(ai, bi), '${ai} - ${bi}'
		assert big_image(big_mul(a, b)) == cx_exact_mul_digits(ai, bi), '${ai} * ${bi}'
		q := big_idiv(a, b) or { panic('idiv by zero') }
		m := big_mod(a, b) or { panic('mod by zero') }
		oq, om := bin_oracle_divmod(ai, bi)
		assert big_image(q) == oq, '${ai} idiv ${bi}: ${big_image(q)} vs ${oq}'
		assert big_image(m) == om, '${ai} mod ${bi}: ${big_image(m)} vs ${om}'
		assert big_cmp(a, b) == cx_exact_num_cmp_digits(ai, bi), '${ai} cmp ${bi}'
		// the owned operations answer the same values
		ac := big_copy(a, false)
		bc := big_copy(b, false)
		assert big_image(big_addsub_owned(ac, true, b, false, false)) == cx_exact_add_digits(ai, bi), 'owned ${ai} + ${bi}'
		assert big_image(big_addsub_owned(bc, true, a, false, true)) == cx_exact_sub_digits(bi, ai), 'owned ${bi} - ${ai}'
		ac2 := big_copy(a, false)
		k := i64(r.n(1000000000)) * (if r.n(2) == 0 { 1 } else { -1 })
		assert big_image(big_mul_i64_owned(ac2, true, k)) == cx_exact_mul_digits(ai, k.str()), 'owned ${ai} * ${k}'
	}
}

// a quotient that fits one limb is read off the operands' top limbs, with no
// pass over the divisor (cx-private#2052: pi-digits asks [$idiv (3 num + acc)
// den] twice a term for one decimal digit, over ~1,300 limbs; the decimal
// lane has had this read since cx-core-data#69 — the binary lane ran Knuth's
// algorithm D, two fresh limb arrays and a multiply-subtract pass a call, and
// pi-digits read 4.26 s against the decimal limbs' 3.63 s). bl_divmod_short
// answers the quotient when the estimate is clear of an integer, and declines
// (the full division answers) when it is not; either way big_idiv is exact.
fn test_a_one_limb_quotient_is_read_off_the_top_limbs() {
	mut r := BinRng{
		s: 0x2545f4914f6cdd1d
	}
	mut answered := 0
	for i in 0 .. bin_diff_iters {
		// a divisor of 2 .. 60 limbs and a quotient under 2^32 (small ones often)
		n := 2 + r.n(59)
		mut v := []u64{len: n}
		for k in 0 .. n {
			v[k] = r.next()
		}
		if v[n - 1] == 0 {
			v[n - 1] = 1 + u64(r.n(1000))
		}
		q := if i % 3 == 0 { u64(r.n(10)) } else { r.next() % (u64(1) << (1 + r.n(32))) }
		// u = q × v + rem, rem one of: 0, 1, v - 1, a random value below v
		mut u := bl_mul_small(v, q)
		rem := match i % 4 {
			0 {
				[]u64{}
			}
			1 {
				[u64(1)]
			}
			2 {
				bl_sub(v, [u64(1)])
			}
			else {
				mut t := []u64{len: n}
				for k in 0 .. n - 1 {
					t[k] = r.next()
				}
				t[n - 1] = r.next() % v[n - 1]
				bl_trim(mut t)
				t
			}
		}
		u = bl_add(u, rem)
		want, _ := bl_divmod_long(u, v, false)
		mut wq := []u64{}
		if q > 0 {
			wq << q
		}
		assert want == wq, 'the long division: ${want} for ${q}'
		if s := bl_divmod_short(u, v) {
			answered++
			assert s == wq, 'the short read answered ${s} for ${q} (n=${n}, case ${i % 4})'
		}
		got, _ := bl_divmod(u, v, false)
		assert got == wq, 'bl_divmod answered ${got} for ${q} (n=${n}, case ${i % 4})'
	}
	// the random remainders are clear of an integer: the read answers them
	assert answered >= bin_diff_iters / 5, 'the short read answered ${answered} of ${bin_diff_iters}'
	// the spigot's shape: a digit over ~650 limbs is answered by the read
	mut den := []u64{len: 650, init: u64(0x9e3779b97f4a7c15) + u64(index)}
	half, _ := bl_divmod_small(den, 2)
	num := bl_add(bl_mul_small(den, 7), half)
	d := bl_divmod_short(num, den) or { panic('declined the spigot shape') }
	assert d == [u64(7)]
}
