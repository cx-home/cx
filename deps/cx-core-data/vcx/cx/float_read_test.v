module cx

import math
import strconv

// float_read_test.v — every cx-core-data text reader answers the correctly
// rounded f64 (float_read.v, cx-home/v#25). The bits are Python's float().

fn test_float_read_answers_the_correctly_rounded_f64() {
	want := {
		'5e+22':              u64(0x44a52d02c7e14af6)
		'1e23':               u64(0x44b52d02c7e14af6)
		'9007199254740993.0': u64(0x4340000000000000)
		'86379243.715156e10': u64(0x43a7f99d4a402ce2)
		'6.626e-34':          u64(0x390b85f8c5445f02)
		'-0.02':              u64(0xbf947ae147ae147b)
	}
	for lit, bits in want {
		v := cx_atof64(lit) or {
			assert false, '${lit}: ${err.msg()}'
			return
		}
		assert math.f64_bits(v) == bits, '${lit}: 0x${math.f64_bits(v):016x}, correctly rounded 0x${bits:016x}'
		assert math.f64_bits(cx_str_f64(lit)) == bits, '${lit} (str)'
	}
}

// what strconv refuses stays refused, and what a prefix reads as stays as
// strconv reads it: the helpers correct a rounding, never the acceptance
fn test_float_read_keeps_strconvs_acceptance() {
	for s in ['', 'abc', '1.5x', '--1', '1e'] {
		a := strconv.atof64(s) or { -1.0 }
		b := cx_atof64(s) or { -1.0 }
		assert math.f64_bits(a) == math.f64_bits(b), '${s}: strconv ${a}, cx_atof64 ${b}'
		assert math.f64_bits(s.f64()) == math.f64_bits(cx_str_f64(s)), '${s} (str)'
	}
	assert cx_str_f64('2.5kg') == 2.5
	assert math.is_inf(cx_atof64('1e400') or { 0 }, 1)
	assert math.signbit(cx_atof64('-0.0') or { 1 })
}

// the readers that went through strconv now agree with the JSON reader
fn test_text_readers_agree_on_a_hard_literal() {
	toml := (parse_toml('a = 5e+22') or { panic(err) }).to_json() or { panic(err) }
	yaml := (parse_yaml('a: 5e+22') or { panic(err) }).to_json() or { panic(err) }
	src := (parse('[a 1e23]') or { panic(err) }).to_json() or { panic(err) }
	for name, out in {'toml': toml, 'yaml': yaml, 'cx': src} {
		assert !out.contains('00000000000004') && !out.contains('00000000000001e'), '${name}: ${out}'
	}
}
