module code

import cx
import strings

// str_pad_alloc_test.v — cx-home/cx-core-code#223: pad-start / pad-end /
// center count code points without decoding the string, capitalize decodes
// only its first code point, and swap-case hands its buffer over as the answer.
// Each decoded the whole string into a rune array (4 bytes a character).

// The ref_ functions are the three as they read before the fix (answer key).
fn ref_pad_string(s string, target int, pad string, side PadSide) string {
	cur := s.runes().len
	if target <= cur || pad.len == 0 {
		return s
	}
	need := target - cur
	match side {
		.start {
			return make_pad(pad, need) + s
		}
		.end {
			return s + make_pad(pad, need)
		}
		.center {
			left := need / 2
			right := need - left
			return make_pad(pad, left) + s + make_pad(pad, right)
		}
	}
}

fn ref_capitalize(s string) string {
	rs := s.runes()
	if rs.len == 0 {
		return ''
	}
	return unicode_upper(runes_slice_to_string([rs[0]])) + runes_slice_to_string(rs[1..])
}

fn ref_swap_case(s string) string {
	mut b := strings.new_builder(s.len)
	for r in s.runes() {
		if rune_is_upper(r) {
			b.write_rune(rune_to_lower(r))
		} else if rune_is_lower(r) {
			b.write_rune(rune_to_upper(r))
		} else {
			b.write_rune(r)
		}
	}
	return b.str()
}

fn str1(name string, s string) string {
	r := strings_stdlib_builtin(name, [cx.mk_string(s)]) or { panic('${name} answered nothing') }
	return r.scalar_value().string_value()
}

fn test_pad_capitalize_swap_case_answer_as_before() {
	texts := ['', 'a', 'abc', 'héllo', 'ßtraße', 'ﬁne', 'ǆemal', '東京', '🙂x', 'İi', 'ΣΑΣ', 'MiXeD Çase 9']
	for s in texts {
		for target in [0, 1, 3, 5, 8, 13] {
			for pad in ['', '*', 'ab', 'é', '🙂-'] {
				for side in [PadSide.start, PadSide.end, PadSide.center] {
					assert pad_string(s, target, pad, side) == ref_pad_string(s, target, pad, side), 'pad(${s}, ${target}, ${pad}, ${side})'
				}
			}
		}
		assert str1('str-capitalize', s) == ref_capitalize(s), 'capitalize(${s})'
		assert str1('str-swap-case', s) == ref_swap_case(s), 'swap-case(${s})'
	}
}

// pad_allocated answers what `f` allocates, read as bytes allocated since
// the last collection (a free does not lower it), with no collection between.
fn pad_allocated(name string, f fn () int) (u64, int) {
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	n := f()
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'a collection ran while measuring ${name}'
	return u64(after - before), n
}

fn test_pad_capitalize_swap_case_allocate_about_their_answer() {
	text := 'naïve Café — Tōkyō über '.repeat(40_000)
	cps := text.runes().len
	for name, f in {
		'pad-end':    fn [text, cps] () int {
			return pad_string(text, cps + 4, '*', .end).len
		}
		'center':     fn [text, cps] () int {
			return pad_string(text, cps + 6, '-', .center).len
		}
		'capitalize': fn [text] () int {
			return str1('str-capitalize', text).len
		}
		'swap-case':  fn [text] () int {
			return str1('str-swap-case', text).len
		}
	} {
		bytes, n := pad_allocated(name, f)
		assert n >= text.len, '${name}: a ${n}-byte answer'
		// the answer once and slack; the rune array alone was 4x the string
		assert bytes < u64(n) * 3 / 2, '${name} allocated ${bytes} bytes for a ${n}-byte answer'
	}
}
