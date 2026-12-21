module code

import cx
import math
import strings

// json_float_emit_test.v — cx-home/cx-core-data#77 (the json-codec 1 MB row's time clause,
// cx-private#1925): `emit` writes a float digit by digit into its builder. It rendered each
// float through f64.str(), three allocations a float (the shortest digits in scientific
// notation, the decimal buffer, its copy): a 1 MB document of 4,700 floats left ~0.4 MB a
// serialization for the collector beside the 1 MB answer.
//
// json.md §4.3: parse(emit(v)) structurally equals v — a float reads back as itself. The
// image is the one emit always wrote (f64.str(): the shortest digits that read back, in
// decimal notation with `.0` on an integral value for 1e-4 <= |f| < 1e6), so no emitted
// byte changes.

// json_float_emit_lcg: a fixed pseudo-random sequence (the test reads the same values on
// every run)
fn json_float_emit_lcg(s u64) u64 {
	return s * 6364136223846793005 + 1442695040888963407
}

fn json_float_emit_cases() []f64 {
	mut fs := [0.0001, 0.00010000000000000002, 0.5, 1.0, 5.0, 9.25, 18.5, 27.75, 0.1, 0.2,
		0.1 + 0.2, 1.1, 2.675, 123456.789, 999999.9999999999, 999999.0, 100000.0, 0.3333333333333333,
		0.6666666666666666, 3.141592653589793, 2.718281828459045, 1.0e-4 * 1.5, 12.0e-5, 1.0e6,
		1.0e6 - 1.0e-10, 9.999999999999999e-5, 1.0e15, 1.0e21, 1.0e22, 5.0e-324, 1.7976931348623157e308,
		2.2250738585072014e-308, 0.0, -0.0, 4503599627370496.0, 9007199254740993.0]
	mut seed := u64(77)
	for _ in 0 .. 200_000 {
		seed = json_float_emit_lcg(seed)
		r := seed
		// short decimals: d / 10^k, the floats a JSON document carries
		d := f64(r % 100_000_000)
		k := int((r >> 40) % 12)
		mut p := 1.0
		for _ in 0 .. k {
			p *= 10.0
		}
		fs << d / p
		// any finite double in and around the decimal-notation range
		e := int((r >> 52) % 40) - 20
		mut m := f64(r & 0xF_FFFF_FFFF_FFFF) / f64(u64(1) << 52) + 1.0
		ae := if e < 0 { -e } else { e }
		for _ in 0 .. ae {
			m = if e < 0 { m / 2.0 } else { m * 2.0 }
		}
		fs << m
		fs << -(d / p)
	}
	return fs
}

fn test_a_float_emits_the_image_it_always_wrote_and_reads_back_as_itself() {
	for f in json_float_emit_cases() {
		mut sb := strings.new_builder(32)
		json_write_float(mut sb, f)
		got := sb.str()
		assert got == f.str(), '${f.str()} wrote ${got}'
		assert got.f64() == f, '${got} reads back as ${got.f64()}, not ${f.str()}'
	}
}

// json_float_emit_sig_digits: the significant digits of the image f.str() writes
fn json_float_emit_sig_digits(f f64) int {
	mut n := 0
	mut lead := true
	for c in f.str().bytes() {
		if c >= `1` && c <= `9` {
			lead = false
		}
		if c >= `0` && c <= `9` && !lead {
			n++
		}
	}
	return n
}

// A float in the decimal-notation range whose shortest image has at most 15 significant
// digits (a document's prices, scores, coordinates) is written with no allocation. A longer
// one (16-17 digits, beyond what a double's integer part holds exactly) is written through
// f64.str() as before.
fn test_a_float_emit_allocates_nothing() {
	mut fs := []f64{}
	for f in json_float_emit_cases() {
		if math.abs(f) >= 0.0001 && math.abs(f) < 1.0e6 && json_float_emit_sig_digits(f) <= 15 {
			fs << f
		}
	}
	mut sb := strings.new_builder(fs.len * 32)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for f in fs {
		json_write_float(mut sb, f)
		n++
	}
	after := gc_heap_usage().bytes_since_gc
	assert n > 300_000
	assert gc_cycles() == c0, 'writing ${n} floats ran a collection'
	assert after - before < 64 * 1024, 'writing ${n} floats allocated ${after - before} bytes'
}

fn test_a_document_of_floats_emits_as_before() {
	doc := '[0.5,9.25,18.5,-27.75,0.0001,123456.789,1.0,1e-7,1e21,0.1,[2.5,{"a":-0.0}]]'
	v := json_do_parse(doc, map[string]cx.Node{})
	out := json_emit_with(v, 0, false, false, 'null')
	small := f64(1.0e-7).str()
	large := f64(1.0e21).str()
	assert out.string_value() == '[0.5,9.25,18.5,-27.75,0.0001,123456.789,1.0,${small},${large},0.1,[2.5,{"a":-0.0}]]'
}
