module cx

// float_format_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/412 P2: a float's
// canonical text (cx_format_float, the CX-owned Ryū renderer) is built in one allocation: the
// digits and the exponent are written into a stack buffer and the text copied out once. It made
// six to eight small strings a call (the digits, two slices, four joins, the exponent) — the
// connector row's `[$string [$map-get $r "amount"]]`, 251 bytes a record. The text is the
// renderer's as it was, byte for byte: ffa_ref below is the renderer before the change.

fn ffa_ref(v f64) string {
	b := cx_f64_bits(v)
	neg := (b >> 63) != 0
	biased_exp := (b >> 52) & 0x7ff
	raw_mant := b & u64(0x000f_ffff_ffff_ffff)
	if biased_exp == 0x7ff {
		if raw_mant != 0 {
			return 'nan'
		}
		return if neg { '-inf.0' } else { '+inf.0' }
	}
	if (b << 1) == 0 {
		return if neg { '-0.0e0' } else { '0.0e0' }
	}
	mut d, ok := cx_ryu_f64_to_decimal_exact_int(raw_mant, biased_exp)
	if !ok {
		d = cx_ryu_f64_to_decimal(raw_mant, biased_exp)
	}
	digits := d.m.str()
	l := digits.len
	point := d.e + l
	rest := if l > 1 { digits[1..] } else { '0' }
	sci := digits[..1] + '.' + rest + 'e' + (point - 1).str()
	return if neg { '-' + sci } else { sci }
}

const ffa_table = [0.0, -0.0, 1.5, -1.5, 123.45, -2.25, 0.1, 100.0, 7.0, 1e21, 1e-7, 5e-324,
	-5e-324, 2.2250738585072014e-308, 1.7976931348623157e308, -1.7976931348623157e308, 1.0, 9.5,
	1234567890123456789.0, 0.30000000000000004, 3.141592653589793, 1e100, 1e-100, 123456.789e3]

fn ffa_f64(bits u64) f64 {
	return unsafe { *(&f64(&bits)) }
}

fn test_the_text_is_the_renderers_byte_for_byte() {
	for v in ffa_table {
		assert cx_format_float(v) == ffa_ref(v), '${ffa_ref(v)}'
	}
	nan := ffa_f64(u64(0x7ff8_0000_0000_0001))
	assert cx_format_float(nan) == 'nan'
	assert cx_format_float(ffa_f64(u64(0x7ff0_0000_0000_0000))) == '+inf.0'
	assert cx_format_float(ffa_f64(u64(0xfff0_0000_0000_0000))) == '-inf.0'
	// 200,000 bit patterns (xorshift64), every exponent and sign
	mut x := u64(0x9e37_79b9_7f4a_7c15)
	for _ in 0 .. 200000 {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		v := ffa_f64(x)
		got := cx_format_float(v)
		want := ffa_ref(v)
		assert got == want, 'bits ${x:016x}: ${got} vs ${want}'
	}
	// integers and short decimals, as records carry them
	for i in 0 .. 5000 {
		for v in [f64(i), f64(i) / 100.0, -f64(i) * 1.25, f64(i) * 1e9] {
			assert cx_format_float(v) == ffa_ref(v)
		}
	}
}

fn ffa_bytes(f fn ()) u64 {
	f()
	b0 := gc_thread_allocated()
	f()
	return gc_thread_allocated() - b0
}

// the number: 2,000 floats of a record's amount column, at most 24 bytes a call — the text's one
// block (15 bytes a call on x86-64 at the change, 14 characters); the renderer before it took 61
fn test_a_floats_text_is_one_allocation() {
	b := ffa_bytes(fn () {
		mut n := 0
		for i in 0 .. 2000 {
			s := cx_format_float(f64(i) * 1.37 + 0.25)
			n += s.len
		}
		assert n > 0
	})
	if b == 0 {
		// no per-thread count under this collector
		return
	}
	assert b <= 2000 * 24, 'cx_format_float: ${b} bytes over 2,000 calls (${b / 2000} a call; want <= 24)'
}
