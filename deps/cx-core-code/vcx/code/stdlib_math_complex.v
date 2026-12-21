module code

import cx
import math

// stdlib_math_complex.v — cx-stdlib/math's complex numbers (cx-core-code#184,
// the owner's working shape (a)): a complex is the element
// [complex re=R im=I], both parts floats, made by math:complex and read by
// math:real / math:imag; the c- verbs answer Python's cmath / complex answers
// on the float parts. An int or float operand is the complex with that real
// part and a zero imaginary part. The core + - * / heads do not take a
// complex; no cxdm kind is added.

const math_complex_name = 'complex'

struct MComplex {
	re f64
	im f64
}

fn mc_node(z MComplex) cx.Node {
	return cx.mk_element(cx.Element{
		name:  math_complex_name
		attrs: [cx.Attribute{
			name:  're'
			value: cx.sv_float(z.re)
		}, cx.Attribute{
			name:  'im'
			value: cx.sv_float(z.im)
		}]
	})
}

fn mc_part(v cx.ScalarValue) ?f64 {
	return match v.kind() {
		.float_kind { v.float_value() }
		.int_kind { f64(v.int_value()) }
		else { none }
	}
}

// mc_arg reads a complex operand: the [complex re= im=] element, or an int or
// float (its imaginary part zero); none — with the operand fault noted — for
// anything else.
fn mc_arg(n cx.Node) ?MComplex {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if f := mc_part(v) {
			return MComplex{f, 0.0}
		}
	} else if n.is_element() {
		el := n.element_head()
		if el.name == math_complex_name && el.items.len == 0 {
			mut re := 0.0
			mut im := 0.0
			mut have := 0
			for a in el.attrs {
				if a.name == 're' {
					re = mc_part(a.value) or { break }
					have |= 1
				} else if a.name == 'im' {
					im = mc_part(a.value) or { break }
					have |= 2
				} else {
					have = -1
					break
				}
			}
			if have == 3 {
				return MComplex{re, im}
			}
		}
	}
	note_operand_fault('math', 'math-', 'complex', n)
	return none
}

// mc_fabs is C's fabs: the sign bit cleared, so -0.0 is 0.0 (cmath's sqrt
// reads the zero's sign)
@[inline]
fn mc_fabs(x f64) f64 {
	return math.copysign(x, 1.0)
}

fn mc_mul(a MComplex, b MComplex) MComplex {
	return MComplex{a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re}
}

// mc_div is CPython's complex division (_Py_c_quot): the larger part of the
// divisor scales, so the parts neither overflow nor lose precision early;
// none for a zero divisor
fn mc_div(a MComplex, b MComplex) ?MComplex {
	abr := mc_fabs(b.re)
	abi := mc_fabs(b.im)
	if abr >= abi {
		if abr == 0.0 {
			return none
		}
		ratio := b.im / b.re
		denom := b.re + b.im * ratio
		return MComplex{(a.re + a.im * ratio) / denom, (a.im - a.re * ratio) / denom}
	} else if abi >= abr {
		ratio := b.re / b.im
		denom := b.re * ratio + b.im
		return MComplex{(a.re * ratio + a.im) / denom, (a.im * ratio - a.re) / denom}
	}
	return MComplex{math.nan(), math.nan()}
}

// mc_powi is CPython's c_powi: an integer power by squaring
fn mc_powi(x MComplex, n i64) ?MComplex {
	if n < 0 {
		p := mc_powu(x, u64(-n))
		return mc_div(MComplex{1.0, 0.0}, p)
	}
	return mc_powu(x, u64(n))
}

fn mc_powu(x MComplex, n u64) MComplex {
	mut r := MComplex{1.0, 0.0}
	mut p := x
	mut m := n
	for m > 0 {
		if m & 1 == 1 {
			r = mc_mul(r, p)
		}
		p = mc_mul(p, p)
		m >>= 1
	}
	return r
}

// mc_pow is CPython's complex power: an integral real exponent below 100 in
// magnitude by squaring, 0 ** 0 = 1, 0 to a negative or complex power a domain
// error (none), otherwise through the polar form
fn mc_pow(a MComplex, b MComplex) ?MComplex {
	if b.im == 0.0 && b.re == math.floor(b.re) && mc_fabs(b.re) <= 100.0 {
		return mc_powi(a, i64(b.re))
	}
	if b.re == 0.0 && b.im == 0.0 {
		return MComplex{1.0, 0.0}
	}
	if a.re == 0.0 && a.im == 0.0 {
		if b.im != 0.0 || b.re < 0.0 {
			return none
		}
		return MComplex{0.0, 0.0}
	}
	vabs := math.hypot(a.re, a.im)
	mut l := math.pow(vabs, b.re)
	at := math.atan2(a.im, a.re)
	mut phase := at * b.re
	if b.im != 0.0 {
		l /= math.exp(at * b.im)
		phase += b.im * math.log(vabs)
	}
	return MComplex{l * math.cos(phase), l * math.sin(phase)}
}

// mc_sqrt: the principal root, cmath.sqrt's branch (the sign of a zero
// imaginary part kept)
fn mc_sqrt(z MComplex) MComplex {
	if z.re == 0.0 && z.im == 0.0 {
		return MComplex{0.0, z.im}
	}
	ax := mc_fabs(z.re)
	ay := mc_fabs(z.im)
	s := math.sqrt((ax + math.hypot(ax, ay)) / 2.0)
	d := ay / (2.0 * s)
	if z.re >= 0.0 {
		return MComplex{s, math.copysign(d, z.im)}
	}
	return MComplex{d, math.copysign(s, z.im)}
}

fn mc_exp(z MComplex) MComplex {
	if z.im == 0.0 {
		return MComplex{math.exp(z.re), z.im}
	}
	e := math.exp(z.re)
	return MComplex{e * math.cos(z.im), e * math.sin(z.im)}
}

const math_complex_verbs = ['math-complex', 'math-real', 'math-imag', 'math-c-add', 'math-c-sub',
	'math-c-mul', 'math-c-div', 'math-c-abs', 'math-c-arg', 'math-c-conj', 'math-c-exp', 'math-c-log',
	'math-c-sqrt', 'math-c-pow']

// math_complex_builtin answers the complex verbs; none for any other name,
// or an operand fault (noted) for an operand that is not a complex or number
fn math_complex_builtin(name string, args []cx.Node) ?cx.Node {
	unary := name in ['math-real', 'math-imag', 'math-c-abs', 'math-c-arg', 'math-c-conj', 'math-c-exp',
		'math-c-log', 'math-c-sqrt']
	if unary && args.len != 1 {
		return none
	}
	if !unary && args.len != 2 {
		return none
	}
	if name == 'math-complex' {
		re := mc_real_arg(args[0]) or { return none }
		im := mc_real_arg(args[1]) or { return none }
		return mc_node(MComplex{re, im})
	}
	a := mc_arg(args[0]) or { return none }
	if unary {
		return match name {
			'math-real' { cx.mk_float(a.re) }
			'math-imag' { cx.mk_float(a.im) }
			'math-c-abs' { cx.mk_float(math.hypot(a.re, a.im)) }
			'math-c-arg' { cx.mk_float(math.atan2(a.im, a.re)) }
			'math-c-conj' { mc_node(MComplex{a.re, -a.im}) }
			'math-c-exp' { mc_node(mc_exp(a)) }
			'math-c-sqrt' { mc_node(mc_sqrt(a)) }
			else {
				// c-log: log |z| + i arg z; log 0 is a domain error (cmath)
				if a.re == 0.0 && a.im == 0.0 {
					mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: \$math:c-log of zero')
				} else {
					mc_node(MComplex{math.log(math.hypot(a.re, a.im)), math.atan2(a.im, a.re)})
				}
			}
		}
	}
	b := mc_arg(args[1]) or { return none }
	return match name {
		'math-c-add' { mc_node(MComplex{a.re + b.re, a.im + b.im}) }
		'math-c-sub' { mc_node(MComplex{a.re - b.re, a.im - b.im}) }
		'math-c-mul' { mc_node(mc_mul(a, b)) }
		'math-c-div' {
			if q := mc_div(a, b) {
				mc_node(q)
			} else {
				mk_err('cx-err:CXER0101', 'division by zero')
			}
		}
		else {
			if p := mc_pow(a, b) {
				mc_node(p)
			} else {
				mk_err(math_err_domain, 'E_MATH_DOMAIN_ERROR: \$math:c-pow: 0 to a negative or complex power')
			}
		}
	}
}

// mc_real_arg reads math:complex's parts: an int or float
fn mc_real_arg(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		if f := mc_part(n.scalar_value()) {
			return f
		}
	}
	note_operand_fault('math', 'math-', 'number', n)
	return none
}
