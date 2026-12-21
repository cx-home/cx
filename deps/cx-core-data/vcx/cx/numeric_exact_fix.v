module cx

// numeric_exact_fix.v — a decimal held as its VALUE (cx-core-data#75; the
// record slice of cx-private#1925).
//
// A decimal scalar carried its base-10 image, so every `+ - *` and every
// running sum parsed two images into the ≤18-digit fixed point the fast lane
// computes on (exact_fast_parse) and rendered the answer back into a fresh
// string (exact_fast_render) — one parse per operand and one allocation per
// result, on every operation of a 200k-row aggregate. cx-core-data#62 gave
// the integer side its limbs payload; this file gives the decimal side the
// same: DecFix {neg, mant u64, scale} held in the scalar's payload under
// node_flag_dec / ScalarValue.dec, the image rendered only when a reader asks
// for the string.
//
// The arithmetic here is the fast lane's own (exact_fast_add_signed,
// exact_fast_mul_u64, exact_fast_shift), unchanged; a fixed point is admitted
// (fix_of) only when its image renders, so string_value() never fails. What
// does not fit (a 19-digit sum, a scale past the render cap) answers none and
// the caller takes the image lane, as the fast lane does today.
//
// Division (cx_exact_fix_div) answers on the lane only the exact quotient
// that terminates inside it (exact_fast_quot, the body exact_fast_div runs
// on images); its refusals (a non-terminating quotient, a zero on either
// side) are the digit path's own, in its own order, and are not restated
// here — the lane declines and the image lane refuses by name.

// ef_of maps the payload's fixed point onto the fast lane's.
@[inline]
fn ef_of(d DecFix) ExactFast {
	return ExactFast{
		neg:   d.neg
		mant:  d.mant
		scale: int(d.scale)
	}
}

// fix_of admits a fast-lane fixed point as a payload: none unless its image
// renders (exact_fast_render's cap, judged by its length arithmetic — the
// image itself is rendered only when a reader asks, cx-private#1925); a zero
// magnitude is never negative.
fn fix_of(e ExactFast) ?DecFix {
	if e.scale < 0 {
		return none
	}
	sign := e.neg && e.mant != 0
	if exact_fast_render_len(sign, exact_fast_digits(e.mant), e.scale) > exact_fast_render_cap {
		return none
	}
	return DecFix{
		neg:   sign
		scale: i32(e.scale)
		mant:  e.mant
	}
}

// dec_fix_image renders a payload fixed point's image — byte for byte what
// cx_exact_parse(image).render() gives for the same (sign, digits, scale).
// A DecFix exists only through fix_of, which proved the render; a payload
// built any other way is the one error here, and it panics by name.
pub fn dec_fix_image(d DecFix) string {
	return exact_fast_render(d.neg, d.mant, int(d.scale)) or {
		panic('cx: a DecFix {neg: ${d.neg}, mant: ${d.mant}, scale: ${d.scale}} that does not render — built outside numeric_exact_fix.v')
	}
}

// cx_exact_dec_fix answers an exact-family operand as a fixed point: a
// decimal held as its value, a decimal or bigint IMAGE the ≤18-digit lane
// models, or an int. none for a bigint held as limbs (the integer lane's), a
// float, or an image past the lane (the digit path answers those).
pub fn cx_exact_dec_fix(sn ScalarNode) ?DecFix {
	match sn.data_type {
		.decimal_type {
			if d := sn.value.dec_fix() {
				return d
			}
			if sn.value.is_string() && !sn.value.is_big() {
				return fix_of(exact_fast_parse(sn.value.string_value())?)
			}
			return none
		}
		.int_type {
			if !sn.value.is_int() {
				return none
			}
			v := sn.value.int_value()
			if v == min_i64 {
				return none
			}
			return DecFix{
				neg:   v < 0
				scale: 0
				mant:  if v < 0 { u64(-v) } else { u64(v) }
			}
		}
		.bigint_type {
			if sn.value.is_big() || !sn.value.is_string() {
				return none
			}
			return fix_of(exact_fast_parse(sn.value.string_value())?)
		}
		else {
			return none
		}
	}
}

// cx_exact_fix_of_image parses one image onto a fixed point, or none when the
// lane does not model it (the cast's one parse at the row's edge).
pub fn cx_exact_fix_of_image(img string) ?DecFix {
	return fix_of(exact_fast_parse(img)?)
}

// cx_exact_fix_add is cx_exact_add on fixed points: the sum at the wider
// scale, the digit path's sign and zero rules (exact_fast_add_signed).
pub fn cx_exact_fix_add(a DecFix, b DecFix) ?DecFix {
	return fix_of(exact_fast_add_signed(ef_of(a), ef_of(b))?)
}

// cx_exact_fix_sub is cx_exact_sub on fixed points.
pub fn cx_exact_fix_sub(a DecFix, b DecFix) ?DecFix {
	mut fb := ef_of(b)
	if fb.mant != 0 {
		fb.neg = !fb.neg
	}
	return fix_of(exact_fast_add_signed(ef_of(a), fb)?)
}

// cx_exact_fix_mul is cx_exact_mul on fixed points: the magnitudes' product
// at the summed scale; none past u64.
pub fn cx_exact_fix_mul(a DecFix, b DecFix) ?DecFix {
	m := exact_fast_mul_u64(a.mant, b.mant)?
	return fix_of(ExactFast{
		neg:   a.neg != b.neg && m != 0
		mant:  m
		scale: int(a.scale) + int(b.scale)
	})
}

// cx_exact_fix_div is cx_exact_div on fixed points: the exact quotient when it
// terminates inside the lane (the denominator's 2s and 5s divided out as
// powers of ten, the rest dividing the numerator exactly — exact_fast_quot,
// the body the image fast path runs); none for a zero on either side, a
// non-terminating quotient (the digit path's CXER3002, in its own words) or
// a magnitude past u64 — the image lane answers, and refuses, those.
pub fn cx_exact_fix_div(a DecFix, b DecFix) ?DecFix {
	q := exact_fast_quot(ef_of(a), ef_of(b))?
	if q.nonterminating {
		return none
	}
	return fix_of(q.quot)
}

// cx_exact_fix_cmp is cx_exact_num_cmp on fixed points: -1, 0, +1 by VALUE
// (`1.10` = `1.1`); none when aligning the scales leaves u64 (the digit
// path compares then).
pub fn cx_exact_fix_cmp(a DecFix, b DecFix) ?int {
	if a.mant == 0 && b.mant == 0 {
		return 0
	}
	if a.neg != b.neg {
		// a zero magnitude is never negative, so unlike signs order by sign
		return if a.neg { -1 } else { 1 }
	}
	mut am := a.mant
	mut bm := b.mant
	if a.scale < b.scale {
		am = exact_fast_shift(am, int(b.scale - a.scale))?
	} else if b.scale < a.scale {
		bm = exact_fast_shift(bm, int(a.scale - b.scale))?
	}
	mag := if am < bm {
		-1
	} else if am > bm {
		1
	} else {
		0
	}
	return if a.neg { -mag } else { mag }
}

// mk_decimal_fix answers a decimal scalar node held as its fixed point.
pub fn mk_decimal_fix(d DecFix) Node {
	return mk_scalar(.decimal_type, sv_dec(d))
}
