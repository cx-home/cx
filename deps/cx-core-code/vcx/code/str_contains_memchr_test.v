module code

import cx
import time

// str_contains_memchr_test.v — https://github.com/cx-home/cx-core-code/issues/413:
// [$str-contains] scanned with string.contains, a byte at a time — 6 instructions a
// byte for a 1-byte needle and 11 for a 3- or 7-byte one — and the connector's
// kept publish lane makes five 1-byte scans of every payload (c--clean /
// c--uri-clean), 42 instructions a payload byte against a bar of 2. It scans by
// memchr now (s_contains: the needle's rarest byte located by memchr, the rest
// compared in place — sf_find, cx-core-code#309), the same answer.

fn sc_call(s string, needle string) bool {
	r := strings_stdlib_builtin('str-contains', [cx.mk_string(s), cx.mk_string(needle)]) or {
		panic('str-contains answered none')
	}
	return r.bool_value()
}

fn test_str_contains_answers_string_contains() {
	texts := ['', 'a', 'hello', 'abcabc', 'héllo wörld', 'naïve café — 東京 tōkyō', 'line\r\nnext',
		'nul\u0000here', 'tab\there', 'aaaa', 'é', 'x'.repeat(100) + 'yz']
	needles := ['', 'a', 'l', 'lo', 'abc', 'cab', 'é', 'ö', 'wörld', '東京', ' ', '\r', '\n',
		'\u0000', '\t', 'zz', 'aa', 'aaaaa', 'café — ', 'xy', 'yz', 'z', 'xyz']
	for s in texts {
		for needle in needles {
			assert s_contains(s, needle) == s.contains(needle), 'contains(${s}, ${needle})'
			assert sc_call(s, needle) == s.contains(needle), 'str-contains(${s}, ${needle})'
		}
	}
}

fn test_str_contains_scans_by_memchr() {
	// 4 MB of text without the needle: the byte loop walks every byte, memchr
	// strides; the lower of five reads each, so a loaded box slows both alike
	text := 'abcdefgh'.repeat(512 * 1024)
	mut best_new := i64(1) << 62
	mut best_old := i64(1) << 62
	for _ in 0 .. 5 {
		mut sw := time.new_stopwatch()
		for needle in ['\r', '\n', '\u0000', ' ', '\t'] {
			assert !sc_call(text, needle)
		}
		e1 := sw.elapsed().nanoseconds()
		if e1 < best_new {
			best_new = e1
		}
		sw = time.new_stopwatch()
		for needle in ['\r', '\n', '\u0000', ' ', '\t'] {
			assert !text.contains(needle)
		}
		e2 := sw.elapsed().nanoseconds()
		if e2 < best_old {
			best_old = e2
		}
	}
	assert best_new * 3 < best_old, 'str-contains ${best_new} ns vs the byte loop ${best_old} ns over 5 x 4 MB'
}
