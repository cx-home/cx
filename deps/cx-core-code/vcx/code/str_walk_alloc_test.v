module code

import cx

// str_walk_alloc_test.v — cx-home/cx-core-code#220: the character-class
// predicates (strings.md §3.8) and split-lines (§3.5) walk the string in place.
// Each decoded the whole string into a rune array (4 bytes a character) to walk
// it once; split-lines did so for any text that is not pure ASCII, then rebuilt
// every line rune by rune and copied it again.

// ref_pred is each predicate as it read before the fix, over a rune array.
fn ref_pred(name string, s string) bool {
	rs := s.runes()
	match name {
		'str-is-ascii' {
			return rs.all(it <= 0x7f)
		}
		'str-is-digit' {
			return rs.len > 0 && rs.all(is_unicode_digit(it))
		}
		'str-is-alpha' {
			return s.len > 0 && rs.all(is_unicode_alpha(it))
		}
		'str-is-alphanumeric' {
			return s.len > 0 && rs.all(is_unicode_alpha(it) || is_unicode_digit(it))
		}
		'str-is-whitespace' {
			return s.len > 0 && rs.all(is_unicode_ws(it))
		}
		'str-is-upper' {
			return !rs.any(rune_is_lower(it)) && rs.any(rune_is_upper(it))
		}
		'str-is-lower' {
			return !rs.any(rune_is_upper(it)) && rs.any(rune_is_lower(it))
		}
		'str-is-blank' {
			return rs.all(is_unicode_ws(it))
		}
		else {
			panic(name)
		}
	}
}

// ref_split_lines is split-lines as it read before the fix: on \n, \r\n or
// \r, a single trailing empty segment dropped.
fn ref_split_lines(s string) []string {
	mut out := []string{}
	if s.len == 0 {
		return out
	}
	rs := s.runes()
	mut cur := []rune{}
	mut i := 0
	for i < rs.len {
		r := rs[i]
		if r == `\r` || r == `\n` {
			out << cur.string()
			cur = []rune{}
			i += if r == `\r` && i + 1 < rs.len && rs[i + 1] == `\n` { 2 } else { 1 }
		} else {
			cur << r
			i++
		}
	}
	if cur.len > 0 {
		out << cur.string()
	}
	return out
}

const walk_preds = ['str-is-ascii', 'str-is-digit', 'str-is-alpha', 'str-is-alphanumeric',
	'str-is-whitespace', 'str-is-upper', 'str-is-lower', 'str-is-blank']

fn pred(name string, s string) bool {
	r := strings_stdlib_builtin(name, [cx.mk_string(s)]) or { panic('${name} answered nothing') }
	return r.scalar_value().bool_value()
}

fn test_predicates_and_split_lines_answer_as_before() {
	texts := ['', ' ', '  \t\n', 'abc', 'ABC', 'aBc', '123', '١٢٣', 'abc123', 'héllo', 'HÉLLO',
		'Straße', '東京', 'ǅ', '1a', ' ', 'a b', '🙂', 'Ω']
	for s in texts {
		for name in walk_preds {
			assert pred(name, s) == ref_pred(name, s), '${name}(${s})'
		}
	}
	for s in ['', 'a', 'a\n', 'a\nb', 'a\r\nb\r\n', 'a\rb\r', '\n\n', 'é\nü\r\n東京\r🙂', 'naïve\n\ncafé\n',
		'\r\n'] {
		assert str_split_lines(s) == ref_split_lines(s), 'split-lines(${s})'
	}
}

// allocated answers what `f` allocates, read from the lifetime allocation count
// (gc_total_allocated: monotone, a free does not lower it, a collection inside the
// window does not reset it — bytes_since_gc did, and one allocating thread now paces
// to half its marked set, so a window of a few MB spans a cycle).
fn walk_allocated(f fn () int) (u64, int) {
	gc_collect()
	before := gc_total_allocated()
	n := f()
	after := gc_total_allocated()
	return u64(after - before), n
}

fn test_predicates_and_split_lines_walk_in_place() {
	digits := '7'.repeat(1_000_000)
	upper := 'ÉA'.repeat(500_000)
	blank := ' '.repeat(1_000_000)
	bytes, n := walk_allocated(fn [digits, upper, blank] () int {
		mut t := 0
		for _ in 0 .. 4 {
			t += int(pred('str-is-digit', digits)) + int(pred('str-is-ascii', digits))
			t += int(pred('str-is-upper', upper)) + int(pred('str-is-alpha', upper))
			t += int(pred('str-is-blank', blank)) + int(pred('str-is-whitespace', blank))
		}
		return t
	})
	assert n == 24
	// the rune arrays were 4 MB a call here
	assert bytes < 64 * 1024, 'the predicates allocated ${bytes} bytes'
	text := 'naïve café — 東京 tōkyō, line of text\n'.repeat(50_000)
	lbytes, lines := walk_allocated(fn [text] () int {
		return str_split_lines(text).len
	})
	assert lines == 50_000
	// the lines themselves are about the input's size; the rune array alone was 4x
	assert lbytes < u64(text.len) * 2, 'split-lines allocated ${lbytes} bytes for ${text.len} bytes of text'
}
