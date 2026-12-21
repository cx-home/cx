module cx

import math
import strconv

// float_read.v — the correctly rounded float reading every cx-core-data text
// reader shares (cx-home/v#25). V's strconv.atof64 is a 96-bit approximation
// that answers 1 ulp off on some literals (5e+22, 1e23, the halfway
// 9007199254740993.0, 86379243.715156e10), so two readers of the same numeral
// disagreed once one of them read it correctly (cx-examples#296's JSON number
// path; toml-test valid/spec-1.0.0/float-0.toml's 5e+22). These keep
// strconv's ACCEPTANCE — what is a number, what is refused, what a prefix
// reads as — and take the C library's strtod value (correctly rounded; cx
// never calls setlocale, so the decimal point is `.`) only where strtod reads
// the same numeral to within 2 ulp of strconv's answer: a rounding
// correction, never a different number. When the fork's atof64 is correctly
// rounded (v#25) the two always agree and this costs one strtod.

fn C.strtod(nptr &char, endptr &&char) f64

// cx_atof64 is strconv.atof64(s) with the correctly rounded value.
pub fn cx_atof64(s string) !f64 {
	v := strconv.atof64(s)!
	return cx_round_f64(s, v)
}

// cx_str_f64 is s.f64() (the leading numeral, 0 for none) with the correctly
// rounded value.
pub fn cx_str_f64(s string) f64 {
	v := strconv.atof64(s, allow_extra_chars: true) or { return 0 }
	return cx_round_f64(s, v)
}

// cx_correct_f64 reads a numeral the caller has already validated as one
// (the JSON scanner's literal) — strtod's value, no strconv pass.
fn cx_correct_f64(s string) f64 {
	r, _ := cx_strtod(s)
	return r
}

fn cx_round_f64(s string, v f64) f64 {
	if math.is_nan(v) || math.is_inf(v, 0) {
		return v
	}
	r, n := cx_strtod(s)
	if n == 0 || math.is_nan(r) || math.is_inf(r, 0) || math.signbit(r) != math.signbit(v) {
		return v
	}
	a := math.f64_bits(r)
	b := math.f64_bits(v)
	d := if a > b { a - b } else { b - a }
	return if d <= 2 { r } else { v }
}

// cx_strtod answers strtod's value of s and how many bytes it read.
fn cx_strtod(s string) (f64, int) {
	mut buf := [128]u8{}
	mut end := &char(unsafe { nil })
	if s.len < buf.len {
		unsafe {
			vmemcpy(&buf[0], s.str, s.len)
			buf[s.len] = 0
			p := &char(&buf[0])
			r := C.strtod(p, &end)
			return r, int(i64(voidptr(end)) - i64(voidptr(p)))
		}
	}
	z := s.clone()
	unsafe {
		p := &char(z.str)
		r := C.strtod(p, &end)
		return r, int(i64(voidptr(end)) - i64(voidptr(p)))
	}
}
