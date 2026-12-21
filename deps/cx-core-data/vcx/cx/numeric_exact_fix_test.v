module cx

// numeric_exact_fix_test.v — the cx-core-data#75 DIFFERENTIAL proof: a
// decimal held as its fixed point (DecFix, node_flag_dec) is indistinguishable
// from the image — the same bytes from string_value() on the value and on the
// node, the same answers from cx_exact_num_image / cx_exact_num_cmp, and the
// fixed-point `+ - *` IDENTICAL to the digit path's (the oracle
// cx_exact_*_digits), on random operands of the fast test's shape (signs,
// 1..20 significant digits so ~19 % of pairs leave the lane, scales 0..9,
// redundant zeros, the `1.10` and `-0.00` shapes). Each loop counts how often
// the fixed point answered and refuses to pass on a count that says it mostly
// declined.

const fix_diff_iters = 200_000

const fix_diff_seed = u64(0x9E3779B97F4A7C15)

// ── deterministic operand source (the fast test's, kept apart so this
// file runs on its own) ──────────────────────────────────────────────

struct FixRng {
mut:
	s u64
}

fn (mut r FixRng) next() u64 {
	mut x := r.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.s = x
	return x
}

fn (mut r FixRng) n(bound int) int {
	return int(r.next() % u64(bound))
}

fn (mut r FixRng) image() string {
	nsig := 1 + r.n(20)
	mut mag := ''
	if r.n(100) < 8 {
		mag = '0'.repeat(1 + r.n(3))
	} else {
		mut b := []u8{cap: nsig}
		b << u8(`1` + r.n(9))
		for _ in 0 .. nsig - 1 {
			b << u8(`0` + r.n(10))
		}
		mag = b.bytestr()
	}
	mut scale := r.n(10)
	if r.n(100) < 15 {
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
	ip = '0'.repeat(r.n(3)) + ip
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

fn fix_image_of(s string) string {
	return cx_exact_parse(s).render()
}

// fx is the fixed point of an image the lane must model.
fn fx(s string) DecFix {
	return cx_exact_fix_of_image(s) or { panic('the lane declined ${s}') }
}

fn must(d ?DecFix, what string) DecFix {
	return d or { panic('none: ${what}') }
}

fn test_sizes_are_unchanged() {
	assert sizeof(DecFix) == 16
	assert sizeof(ScalarValue) == 24
	assert sizeof(Node) == 24
}

fn test_round_trip_value_and_node() {
	mut r := FixRng{
		s: fix_diff_seed
	}
	mut answered := 0
	for _ in 0 .. fix_diff_iters {
		img := r.image()
		d := cx_exact_fix_of_image(img) or { continue }
		answered++
		want := fix_image_of(img)
		// the value
		v := sv_dec(d)
		assert v.is_string()
		assert v.is_dec()
		assert !v.is_big()
		assert v.string_value() == want, 'sv_dec(${img}): ${v.string_value()} != ${want}'
		assert must(v.dec_fix(), 'dec_fix') == d
		// the node
		n := mk_decimal_fix(d)
		assert n.is_scalar_node()
		assert n.is_string()
		assert n.flags & node_flag_dec != 0
		assert n.flags & node_flag_big == 0
		assert n.string_value() == want, 'mk_decimal_fix(${img}): ${n.string_value()} != ${want}'
		sn := n.scalar_node()
		assert sn.data_type == .decimal_type
		assert sn.value.is_dec()
		assert must(sn.value.dec_fix(), 'node dec_fix') == d
		assert (cx_exact_num_image(sn) or { '' }) == want
		// scalar_value() carries the fixed point, mk_scalar keeps it
		sv2 := n.scalar_value()
		assert sv2.is_dec()
		assert mk_scalar(.decimal_type, sv2).string_value() == want
		// cx_exact_dec_fix reads it back from either form
		assert must(cx_exact_dec_fix(sn), 'dec_fix of node') == d
		img_node := ScalarNode{
			data_type: .decimal_type
			value:     sv_string(img)
		}
		assert must(cx_exact_dec_fix(img_node), 'dec_fix of image') == d
	}
	assert answered > fix_diff_iters / 2, 'the fixed point answered only ${answered} of ${fix_diff_iters}'
}

fn test_zero_is_never_negative_and_keeps_its_scale() {
	d := fx('-0.00')
	assert !d.neg
	assert d.mant == 0
	assert d.scale == 2
	assert sv_dec(d).string_value() == '0.00'
	assert sv_dec(d).string_value() == fix_image_of('-0.00')
	e := fx('1.10')
	assert e.mant == 110
	assert e.scale == 2
	assert sv_dec(e).string_value() == '1.10'
}

fn test_int_operand_is_a_fixed_point_at_scale_zero() {
	n := ScalarNode{
		data_type: .int_type
		value:     sv_int(-42)
	}
	d := must(cx_exact_dec_fix(n), 'int -42')
	assert d.neg
	assert d.mant == 42
	assert d.scale == 0
	assert dec_fix_image(d) == '-42'
	z := must(cx_exact_dec_fix(ScalarNode{
		data_type: .int_type
		value:     sv_int(0)
	}), 'int 0')
	assert !z.neg
	assert dec_fix_image(z) == '0'
	// the most negative int has no u64 twin of its magnitude the lane models
	assert cx_exact_dec_fix(ScalarNode{
		data_type: .int_type
		value:     sv_int(min_i64)
	}) == none
	// a float never atomizes here
	assert cx_exact_dec_fix(ScalarNode{
		data_type: .float_type
		value:     sv_float(1.5)
	}) == none
}

fn test_add_sub_mul_match_the_digit_oracle() {
	mut r := FixRng{
		s: fix_diff_seed ^ u64(0x55)
	}
	mut adds := 0
	mut subs := 0
	mut muls := 0
	for _ in 0 .. fix_diff_iters {
		a := r.image()
		b := r.image()
		fa := cx_exact_fix_of_image(a) or { continue }
		fb := cx_exact_fix_of_image(b) or { continue }
		if s := cx_exact_fix_add(fa, fb) {
			adds++
			want := cx_exact_add_digits(a, b)
			got := dec_fix_image(s)
			assert got == want, '+ ${a} ${b}: ${got} != ${want}'
			assert mk_decimal_fix(s).string_value() == want
		}
		if s := cx_exact_fix_sub(fa, fb) {
			subs++
			want := cx_exact_sub_digits(a, b)
			got := dec_fix_image(s)
			assert got == want, '- ${a} ${b}: ${got} != ${want}'
		}
		if s := cx_exact_fix_mul(fa, fb) {
			muls++
			want := cx_exact_mul_digits(a, b)
			got := dec_fix_image(s)
			assert got == want, '* ${a} ${b}: ${got} != ${want}'
		}
	}
	assert adds > fix_diff_iters / 3, 'fixed-point + answered only ${adds}'
	assert subs > fix_diff_iters / 3, 'fixed-point - answered only ${subs}'
	assert muls > fix_diff_iters / 4, 'fixed-point * answered only ${muls}'
}

fn test_running_sum_folds_without_an_image() {
	// the aggregate's shape: 10,000 rows of `12.50` summed on the fixed point,
	// the image rendered once at the end, equal to the digit path's fold
	row := fx('12.50')
	mut acc := fx('0.00')
	mut img := '0.00'
	for _ in 0 .. 10_000 {
		acc = must(cx_exact_fix_add(acc, row), 'sum')
		img = cx_exact_add_digits(img, '12.50')
	}
	assert dec_fix_image(acc) == img
	assert img == '125000.00'
	// the multiply of the row: price * qty
	assert dec_fix_image(must(cx_exact_fix_mul(fx('19.99'), fx('3')), 'mul')) == '59.97'
	assert dec_fix_image(must(cx_exact_fix_mul(fx('19.99'), fx('1.10')), 'mul')) == '21.9890'
}

fn test_div_matches_the_digit_oracle() {
	// the digit path (cx_exact_div_digits) is the oracle: when the lane
	// answers, its image is the oracle's byte for byte; when the oracle
	// refuses (a zero on either side, a non-terminating quotient) the lane
	// has declined — never an answer the digit path would not give
	mut r := FixRng{
		s: fix_diff_seed ^ u64(0xD1)
	}
	mut divs := 0
	mut refused := 0
	for _ in 0 .. fix_diff_iters {
		a := r.image()
		b := r.image()
		fa := cx_exact_fix_of_image(a) or { continue }
		fb := cx_exact_fix_of_image(b) or { continue }
		got := cx_exact_fix_div(fa, fb)
		want := cx_exact_div_digits(a, b) or {
			refused++
			assert got == none, '/ ${a} ${b}: the lane answered ${dec_fix_image(got or { fa })} where the digit path refuses (${err.msg()})'
			continue
		}
		if q := got {
			divs++
			img := dec_fix_image(q)
			assert img == want, '/ ${a} ${b}: ${img} != ${want}'
			assert mk_decimal_fix(q).string_value() == want
		}
	}
	assert divs > fix_diff_iters / 100, 'fixed-point / answered only ${divs}'
	assert refused > fix_diff_iters / 2, 'the digit path refused only ${refused} (the random pairs mostly do not terminate)'
	// the terminating shapes the aggregate slice meets: a power-of-two and a
	// power-of-five denominator, a whole quotient, the scale convention (one
	// place per stripped 2 or 5) identical to cx_exact_div's
	assert dec_fix_image(must(cx_exact_fix_div(fx('1'), fx('8')), '1/8')) == cx_exact_div('1', '8') or {
		''
	}
	assert dec_fix_image(must(cx_exact_fix_div(fx('1'), fx('8')), '1/8')) == '0.125'
	assert dec_fix_image(must(cx_exact_fix_div(fx('7.5'), fx('2.5')), '7.5/2.5')) == cx_exact_div('7.5',
		'2.5') or { '' }
	assert dec_fix_image(must(cx_exact_fix_div(fx('10'), fx('4')), '10/4')) == '2.50'
	assert cx_exact_div('10', '4') or { '' } == '2.50'
	assert dec_fix_image(must(cx_exact_fix_div(fx('-59.97'), fx('3')), '-59.97/3')) == '-19.99'
	assert dec_fix_image(must(cx_exact_fix_div(fx('125000.00'), fx('10000')), 'sum/count')) == cx_exact_div('125000.00',
		'10000') or { '' }
	// the refusals stay the digit path's: the lane declines
	assert cx_exact_fix_div(fx('1'), fx('3')) == none
	assert cx_exact_fix_div(fx('19.99'), fx('1.1')) == none
	assert cx_exact_fix_div(fx('1'), fx('0')) == none
	assert cx_exact_fix_div(fx('0'), fx('7')) == none
	assert cx_exact_fix_div(fx('0.00'), fx('0')) == none
	// past the lane: a quotient whose magnitude leaves u64 declines
	assert cx_exact_fix_div(fx('999999999999999999'), fx('0.0000000002')) == none
}

fn test_cmp_matches_the_digit_oracle() {
	mut r := FixRng{
		s: fix_diff_seed ^ u64(0xC3)
	}
	mut n := 0
	for _ in 0 .. fix_diff_iters {
		a := r.image()
		b := r.image()
		fa := cx_exact_fix_of_image(a) or { continue }
		fb := cx_exact_fix_of_image(b) or { continue }
		c := cx_exact_fix_cmp(fa, fb) or { continue }
		n++
		want := cx_exact_num_cmp_digits(a, b)
		assert c == want, 'cmp ${a} ${b}: ${c} != ${want}'
	}
	assert n > fix_diff_iters / 2, 'fixed-point cmp answered only ${n}'
	// the identity rule: equal by value across scales
	assert (cx_exact_fix_cmp(fx('1.10'), fx('1.1')) or { 9 }) == 0
	assert (cx_exact_fix_cmp(fx('-0.00'), fx('0')) or { 9 }) == 0
	assert (cx_exact_fix_cmp(fx('-1'), fx('0.001')) or { 9 }) == -1
}

fn test_a_fixed_point_past_the_lane_is_declined() {
	// the lane models 18 significant digits: a 19th declines at the parse
	assert cx_exact_fix_of_image('1234567890123456789') == none
	assert cx_exact_fix_of_image('18446744073709551615') == none
	// two 18-digit maxima: their sum fits u64 (19 digits, rendered as the
	// oracle renders it), their product does not — the lane declines and the
	// caller takes the image path
	big := fx('999999999999999999')
	sum := must(cx_exact_fix_add(big, big), '18+18 digits')
	assert dec_fix_image(sum) == cx_exact_add_digits('999999999999999999', '999999999999999999')
	assert dec_fix_image(sum) == '1999999999999999998'
	assert cx_exact_fix_mul(big, big) == none
	// a scale alignment past 10^18 declines the compare
	assert cx_exact_fix_cmp(fx('1'), fx('0.0000000000000000001')) == none
	// a scale that would not render
	assert cx_exact_fix_of_image('0.' + '0'.repeat(130) + '1') == none
}

// cx-private#1925: fix_of admits a fixed point by exact_fast_render's length
// arithmetic, rendering nothing — so its admit/decline must equal the render's
// own, and an admitted payload's image must be the render, over every digit
// count a u64 has (1..20), both signs, scales from 0 past the cap, and random
// magnitudes.
fn test_fix_of_admits_exactly_what_renders() {
	mut mants := []u64{}
	mut p := u64(1)
	for _ in 0 .. 20 {
		mants << p
		mants << p - 1
		mants << p * 9
		if p > u64(1844674407370955161) {
			break
		}
		p *= 10
	}
	mants << 0
	mants << u64(18446744073709551615)
	mut rng := FixRng{ s: fix_diff_seed ^ 0x51 }
	for _ in 0 .. 2000 {
		mants << rng.next() >> u64(rng.n(64))
	}
	mut admitted := 0
	mut declined := 0
	for mant in mants {
		for scale := 0; scale <= exact_fast_render_cap + 4; scale++ {
			for neg in [false, true] {
				e := ExactFast{ neg: neg, mant: mant, scale: scale }
				// the payload keeps a zero magnitude non-negative (-0.00 is 0.00), so an
				// admitted zero's image is the render without the sign
				sign := neg && mant != 0
				rendered := exact_fast_render(sign, mant, scale)
				admit := fix_of(e)
				if r := rendered {
					d := admit or {
						assert false, 'fix_of declined mant ${mant} scale ${scale} neg ${neg} but the image renders (${r.len} bytes)'
						return
					}
					assert dec_fix_image(d) == r
					assert r.len == exact_fast_render_len(sign, exact_fast_digits(mant), scale)
					admitted++
				} else {
					assert admit == none, 'fix_of admitted mant ${mant} scale ${scale} neg ${neg} but the image does not render'
					declined++
				}
			}
		}
	}
	assert admitted > 100_000
	assert declined > 1_000
}
