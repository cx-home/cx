module code

import strings

// str_trim_alloc_test.v — cx-home/cx-core-code#221: trim, trim-start, trim-end,
// trim-chars, split-whitespace, escape-html and unescape-html read the string
// in place. Each decoded the whole string into a rune array and rebuilt its
// answer rune by rune in a builder copied once more — about 5x the string a call.

// The ref_ functions are the five as they read before the fix (the answer key).
fn ref_trim_ws(s string, left bool, right bool) string {
	rs := s.runes()
	mut lo := 0
	mut hi := rs.len
	if left {
		for lo < hi && is_unicode_ws(rs[lo]) {
			lo++
		}
	}
	if right {
		for hi > lo && is_unicode_ws(rs[hi - 1]) {
			hi--
		}
	}
	return runes_slice_to_string(rs[lo..hi])
}

fn ref_trim_chars(s string, chars string, left bool, right bool) string {
	rs := s.runes()
	set := chars.runes()
	mut lo := 0
	mut hi := rs.len
	if left {
		for lo < hi && set.contains(rs[lo]) {
			lo++
		}
	}
	if right {
		for hi > lo && set.contains(rs[hi - 1]) {
			hi--
		}
	}
	return runes_slice_to_string(rs[lo..hi])
}

fn ref_str_split_whitespace(s string) []string {
	mut out := []string{}
	mut cur := strings.new_builder(16)
	mut have := false
	for r in s.runes() {
		if is_unicode_ws(r) {
			if have {
				out << cur.str()
				cur = strings.new_builder(16)
				have = false
			}
		} else {
			cur.write_rune(r)
			have = true
		}
	}
	if have {
		out << cur.str()
	}
	return out
}

fn ref_escape_html(s string) string {
	mut b := strings.new_builder(s.len)
	for r in s.runes() {
		match r {
			`&` { b.write_string('&amp;') }
			`<` { b.write_string('&lt;') }
			`>` { b.write_string('&gt;') }
			`"` { b.write_string('&quot;') }
			`'` { b.write_string('&#39;') }
			else { b.write_rune(r) }
		}
	}
	return b.str()
}

fn ref_unescape_html(s string) string {
	named := html_named_entities()
	mut b := strings.new_builder(s.len)
	rs := s.runes()
	mut i := 0
	for i < rs.len {
		if rs[i] != `&` {
			b.write_rune(rs[i])
			i++
			continue
		}
		// find the terminating ';' within a sane window
		mut j := i + 1
		mut found := false
		for j < rs.len && j < i + 34 {
			if rs[j] == `;` {
				found = true
				break
			}
			j++
		}
		if !found {
			b.write_rune(rs[i])
			i++
			continue
		}
		body := runes_slice_to_string(rs[i + 1..j])
		mut decoded := ''
		mut ok := true
		if body.len > 1 && body[0] == `#` {
			cp := if body.len > 2 && (body[1] == `x` || body[1] == `X`) {
				hex_to_int(body[2..])
			} else {
				dec_to_int(body[1..])
			}
			if cp >= 0 {
				decoded = runes_slice_to_string([rune(cp)])
			} else {
				ok = false
			}
		} else {
			if v := named[body] {
				decoded = v
			} else {
				ok = false
			}
		}
		if ok {
			b.write_string(decoded)
			i = j + 1
		} else {
			b.write_rune(rs[i])
			i++
		}
	}
	return b.str()
}

fn test_trim_split_escape_answer_as_before() {
	texts := ['', ' ', 'a', '  a  ', '\t\n a b \r\n', 'héllo', '  é 　', '　東京　',
		'  naïve  café  ', 'x y', '🙂 🙂', 'aaa', 'xxaxx', 'é a é', '<a href="x">Tom & \'Jerry\'</a>',
		'&amp;&lt;&gt;&quot;&#39;&#x41;&#66;&nbsp;&bogus;&;&#;& amp;', '&' + 'a'.repeat(40) + ';',
		'&é' + 'b'.repeat(20) + ';', 'é&amp;ü', '&#x1F642; &#128578;']
	for s in texts {
		for l in [true, false] {
			for r in [true, false] {
				assert trim_ws(s, l, r) == ref_trim_ws(s, l, r), 'trim_ws(${s}, ${l}, ${r})'
				for chars in ['', 'a', 'x', 'é ', '  ', '🙂'] {
					assert trim_chars(s, chars, l, r) == ref_trim_chars(s, chars, l, r), 'trim_chars(${s}, ${chars})'
				}
			}
		}
		assert str_split_whitespace(s) == ref_str_split_whitespace(s), 'split-whitespace(${s})'
		assert escape_html(s) == ref_escape_html(s), 'escape-html(${s})'
		assert unescape_html(s) == ref_unescape_html(s), 'unescape-html(${s})'
	}
}

// trim_allocated answers what `f` allocates, read from the monotone count of
// bytes the program has allocated (gc_total_allocated: a free or a collection
// does not lower it). It read bytes_since_gc after a gc_collect() and refused
// a collection inside the measurement; the collector paces one allocating
// thread's small marked set at a quarter of it (cx-home/v#56), so a measure
// that allocates more than that quarter ran a cycle and the meter failed.
fn trim_allocated(f fn () int) (u64, int) {
	before := gc_total_allocated()
	n := f()
	return gc_total_allocated() - before, n
}

fn test_trim_split_escape_allocate_about_their_answer() {
	body := 'naïve café <b>&</b> tōkyō '.repeat(40_000)
	padded := '　  ' + body + '   '
	for name, f in {
		'trim':          fn [padded] () int {
			return trim_ws(padded, true, true).len
		}
		'trim-chars':    fn [padded] () int {
			return trim_chars(padded, ' 　 ', true, true).len
		}
		'escape-html':   fn [body] () int {
			return escape_html(body).len
		}
	} {
		bytes, n := trim_allocated(f)
		assert n >= body.len - 1, '${name}: a ${n}-byte answer'
		// the answer once and slack; the rune array alone was 4x the string
		assert bytes < u64(n) * 3 / 2, '${name} allocated ${bytes} bytes for a ${n}-byte answer'
	}
	esc := escape_html(body)
	ubytes, un := trim_allocated(fn [esc] () int {
		return unescape_html(esc).len
	})
	assert un == body.len
	// a buffer the size of its input (the answer is no longer) and slack
	assert ubytes < u64(esc.len) * 5 / 4, 'unescape-html allocated ${ubytes} bytes over ${esc.len}'
	// split-whitespace's answer is a string per token: measured against the
	// decoding version on the same text (its rune array and a builder per token)
	words_text := 'naïve café <b>&</b> tōkyō '.repeat(5_000)
	rbytes, rwords := trim_allocated(fn [words_text] () int {
		return ref_str_split_whitespace(words_text).len
	})
	wbytes, words := trim_allocated(fn [words_text] () int {
		return str_split_whitespace(words_text).len
	})
	assert words == 20_000 && rwords == words
	// both build the answer; what the fix removes is the rune array of the
	// whole text (4 bytes a code point) and a builder per token
	cps := words_text.runes().len
	assert wbytes + u64(4 * cps) <= rbytes, 'split-whitespace allocated ${wbytes} bytes, the decoding version ${rbytes} (a rune array is ${4 * cps})'
}

// cx-core-code#221: unescape-html read its named-entity table from a function
// that built the map on every call — a rebuilt ~30-entry map per unescaped
// string, however short. Many short strings (a file's fields) paid it each.
fn test_unescape_html_builds_no_table_per_call() {
	s := 'Tom &amp; Jerry'
	assert unescape_html(s) == 'Tom & Jerry'
	before := gc_total_allocated()
	mut n := 0
	for _ in 0 .. 10_000 {
		n += unescape_html(s).len
	}
	allocated := gc_total_allocated() - before
	assert n == 10_000 * 11
	// each call's answer and its buffer, about 32 bytes; the table was KBs
	assert allocated < 10_000 * 128, 'unescaping allocated ${allocated} bytes over 10,000 calls'
}
