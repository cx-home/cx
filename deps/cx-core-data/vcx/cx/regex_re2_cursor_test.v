module cx

// regex_re2_cursor_test.v — cx-core-data#68: the find-all cursor's
// anchored-first match answers exactly what the unanchored match_at answers,
// match for match and group for group, across contiguous and sparse matches,
// zero-width matches, optional groups, anchors and leftmost-longest.
// cx-examples#249: the same agreement when the anchored try is RE2's one-pass
// machine alone (a one-pass pattern, 2 to 5 spans, more than 4,096 bytes after
// the cursor), re.md §5 (the answer is RE2's leftmost match, in linear time).

fn find_all_plain(re &C.cx_re2, text string) [][]Re2Span {
	mut out := [][]Re2Span{}
	mut pos := 0
	for pos <= text.len {
		spans := re2_match_at_handle(re, text, pos)
		if spans.len == 0 {
			break
		}
		out << spans
		pos = if spans[0].end == spans[0].start {
			int(spans[0].start) + re2_utf8_advance(text, int(spans[0].start))
		} else {
			int(spans[0].end)
		}
	}
	return out
}

fn find_all_cursor(re &C.cx_re2, text string) [][]Re2Span {
	mut out := [][]Re2Span{}
	mut cur := re2_cursor(re)
	mut pos := 0
	mut contiguous := false
	for pos <= text.len {
		spans := cur.next(text, pos, contiguous)
		if spans.len == 0 {
			break
		}
		out << spans
		if spans[0].end == spans[0].start {
			pos = int(spans[0].start) + re2_utf8_advance(text, int(spans[0].start))
			contiguous = false
		} else {
			pos = int(spans[0].end)
			contiguous = true
		}
	}
	return out
}

struct CursorCase {
	pattern string
	flags   Re2Flags
	text    string
}

fn test_cursor_anchored_first_agrees_with_unanchored() {
	letters := 'ACGTTGCAacgtNNNN'.repeat(40)
	cases := [
		CursorCase{'.{1,60}', Re2Flags{}, letters},
		CursorCase{'.{1,60}', Re2Flags{}, letters + '\n' + letters},
		CursorCase{'[0-9]+', Re2Flags{}, 'a1b22c333dd4444 55555x'},
		CursorCase{'[0-9]+', Re2Flags{}, '1234567890'},
		CursorCase{'a*', Re2Flags{}, 'baaacaab'},
		CursorCase{'', Re2Flags{}, 'héllo'},
		CursorCase{'(a)|(b)', Re2Flags{}, 'abbaxab'},
		CursorCase{'(\\w+)(?:-(\\d+))?', Re2Flags{}, 'ab-1 cd ef-22-gh'},
		CursorCase{'a|ab', Re2Flags{}, 'abababab'},
		CursorCase{'a|ab', Re2Flags{
			longest_match: true
		}, 'abababab'},
		CursorCase{'^x', Re2Flags{
			multiline: true
		}, 'xx\nxx\nx'},
		CursorCase{'\\bab', Re2Flags{}, 'abab ab xab'},
		CursorCase{'ab$', Re2Flags{}, 'ababab'},
		CursorCase{'é.', Re2Flags{}, 'ééééé'},
		CursorCase{'A', Re2Flags{
			case_insensitive: true
		}, 'aAaA'},
	]
	for c in cases {
		mut e := re2_cache_acquire(c.pattern, c.flags) or { panic(err) }
		want := find_all_plain(e.handle, c.text)
		got := find_all_cursor(e.handle, c.text)
		re2_cache_release(mut e)
		assert got.len == want.len, 'pattern ${c.pattern}: ${got.len} matches, want ${want.len}'
		for i in 0 .. want.len {
			assert got[i].len == want[i].len
			for g in 0 .. want[i].len {
				assert got[i][g].start == want[i][g].start, 'pattern ${c.pattern} match ${i} group ${g}'
				assert got[i][g].end == want[i][g].end, 'pattern ${c.pattern} match ${i} group ${g}'
			}
		}
	}
}

fn test_cursor_anchored_miss_falls_back() {
	mut e := re2_cache_acquire('[0-9]+', Re2Flags{}) or { panic(err) }
	defer { re2_cache_release(mut e) }
	mut cur := re2_cursor(e.handle)
	text := 'ab12cd'
	// nothing starts at 0: the anchored try misses, the unanchored search finds 2..4
	s := cur.next(text, 0, true)
	assert s.len == 1
	assert s[0].start == 2 && s[0].end == 4
	assert cur.next(text, 4, true).len == 0
	assert cur.next(text, text.len, true).len == 0
	assert cur.next(text, text.len + 1, true).len == 0
}

fn test_cursor_many_groups_past_the_stack_buffer() {
	pat := '(a)'.repeat(20)
	mut e := re2_cache_acquire(pat, Re2Flags{}) or { panic(err) }
	defer { re2_cache_release(mut e) }
	mut cur := re2_cursor(e.handle)
	text := 'a'.repeat(40)
	s := cur.next(text, 20, true)
	assert s.len == 21
	assert s[0].start == 20 && s[0].end == 40
	assert s[20].start == 39 && s[20].end == 40
}

// fasta_like builds sections the way the Benchmarks Game input has them: a
// header line, then 60-letter lines, each section far past 4,096 bytes.
fn fasta_like(sections int, lines int) string {
	mut sb := []string{}
	row := 'ACGTTGCAacgtNNNNRYKMSWBDHV'.repeat(3)[..60]
	for s in 0 .. sections {
		sb << '>SEQ${s} section number ${s}\n'
		for _ in 0 .. lines {
			sb << row
			sb << '\n'
		}
	}
	return sb.join('')
}

fn test_cursor_one_pass_long_text_agrees_with_unanchored() {
	fasta := fasta_like(3, 400)
	assert fasta.len > 3 * 4096
	xs := 'x'.repeat(9000)
	cases := [
		// reverse-complement's section scan: one-pass, 3 spans, contiguous matches
		CursorCase{'(>[^\n]*)\n([^>]*)', Re2Flags{}, fasta},
		// a header with no newline before the end, and text before the first header
		CursorCase{'(>[^\n]*)\n([^>]*)', Re2Flags{}, 'pre' + fasta + '>tail'},
		// 2 spans, an optional group unset in every match
		CursorCase{'(x+)(y)?', Re2Flags{}, xs + 'z' + xs},
		// 5 spans (the one-pass limit), every group set
		CursorCase{'(a)(b)(c)(d+)', Re2Flags{}, 'abc' + 'd'.repeat(5000) + 'abcd'},
		// 6 spans: past the one-pass limit, the DFA pass as before
		CursorCase{'(a)(b)(c)(d)(e+)', Re2Flags{}, 'abcd' + 'e'.repeat(5000) + 'abcde'},
		// leftmost-longest: a one-pass pattern searched for the longest match
		CursorCase{'(x+)(y*)', Re2Flags{
			longest_match: true
		}, xs + 'yyy' + 'z' + xs},
		// a text anchor: ^ holds only at 0, $ only at the end, with the cursor past 0
		CursorCase{'^(x+)', Re2Flags{}, xs + 'y' + xs},
		CursorCase{'(x+)$', Re2Flags{}, xs + 'y' + xs},
		// line anchors and a word boundary see the bytes before the cursor
		CursorCase{'^(x+)(\n?)', Re2Flags{
			multiline: true
		}, xs + '\n' + xs + '\nyx'},
		CursorCase{'\\b(x+)(y?)', Re2Flags{}, xs + 'y' + xs},
		// a pattern RE2 cannot one-pass: the DFA pass as before
		CursorCase{'(x|xy)(y*)', Re2Flags{}, 'x' + 'y'.repeat(5000) + 'x'},
		// zero-width matches over a long text
		CursorCase{'(x*)(y*)', Re2Flags{}, xs + 'zz' + 'y'.repeat(5000)},
		// case-insensitive and multi-byte letters
		CursorCase{'(é+)(A?)', Re2Flags{
			case_insensitive: true
		}, 'é'.repeat(3000) + 'a' + 'é'.repeat(3000)},
	]
	for c in cases {
		mut e := re2_cache_acquire(c.pattern, c.flags) or { panic(err) }
		want := find_all_plain(e.handle, c.text)
		got := find_all_cursor(e.handle, c.text)
		re2_cache_release(mut e)
		assert want.len > 0, 'pattern ${c.pattern}: no match at all'
		assert got.len == want.len, 'pattern ${c.pattern}: ${got.len} matches, want ${want.len}'
		for i in 0 .. want.len {
			assert got[i].len == want[i].len
			for g in 0 .. want[i].len {
				assert got[i][g].start == want[i][g].start, 'pattern ${c.pattern} match ${i} group ${g}'
				assert got[i][g].end == want[i][g].end, 'pattern ${c.pattern} match ${i} group ${g}'
			}
		}
	}
}

fn test_cursor_one_pass_section_scan_spans() {
	fasta := fasta_like(3, 100)
	mut e := re2_cache_acquire('(>[^\n]*)\n([^>]*)', Re2Flags{}) or { panic(err) }
	defer { re2_cache_release(mut e) }
	got := find_all_cursor(e.handle, fasta)
	assert got.len == 3
	mut at := 0
	for s in 0 .. 3 {
		header := '>SEQ${s} section number ${s}'
		assert got[s][0].start == at
		assert fasta[int(got[s][1].start)..int(got[s][1].end)] == header
		assert got[s][2].start == at + header.len + 1
		at += header.len + 1 + 100 * 61
		assert got[s][2].end == at && got[s][0].end == at
	}
	assert at == fasta.len
}

fn test_cursor_one_pass_anchored_miss_falls_back() {
	// nothing starts at the cursor on a long text: the one-pass try misses and
	// the unanchored search finds the first header
	text := 'N'.repeat(6000) + '>h\nACGT'
	mut e := re2_cache_acquire('(>[^\n]*)\n([^>]*)', Re2Flags{}) or { panic(err) }
	defer { re2_cache_release(mut e) }
	mut cur := re2_cursor(e.handle)
	s := cur.next(text, 0, true)
	assert s.len == 3
	assert s[0].start == 6000 && s[0].end == text.len
	assert s[1].start == 6000 && s[1].end == 6002
	assert cur.next(text, text.len, true).len == 0
}

// cx-examples#249: a search that is not anchored first, for a one-pass pattern
// that begins with a literal (2 to 5 spans, more than 4,096 bytes after the
// cursor), tries the one-pass machine at the literal's first occurrence — no
// match begins before it (re.md §5) — and searches as before when the match
// does not start there. Every start answers what the unanchored match_at
// answers, group for group: a match at the first occurrence, a first
// occurrence that misses and a later one that matches, no occurrence at all,
// an occurrence and no match, a case-folded and a multi-byte literal, a
// literal inside nested groups with many occurrences that miss, and
// leftmost-longest.
fn test_cursor_prefix_first_search_agrees_with_unanchored() {
	fasta := fasta_like(3, 100)
	ns := 'N'.repeat(6000)
	cases := [
		CursorCase{'(>[^\n]*)\n([^>]*)', Re2Flags{}, ns + fasta},
		CursorCase{'(>[a-z]*)(;)', Re2Flags{}, '>abcq' + ns + '>abc;' + ns + '>x;'},
		CursorCase{'(>[a-z]*)(;)', Re2Flags{}, ns},
		CursorCase{'(>[a-z]*)(;)', Re2Flags{}, ns + '>abc'},
		CursorCase{'(ab)(c+)', Re2Flags{
			case_insensitive: true
		}, 'x'.repeat(6000) + 'AbCCcc' + 'x'.repeat(5000) + 'aBc'},
		CursorCase{'(é)(x+)', Re2Flags{}, 'e'.repeat(6000) + 'éxx' + 'e'.repeat(5000) + 'éx'},
		CursorCase{'((ab)c)(d+)', Re2Flags{}, 'ab'.repeat(3000) + 'abcddd' + 'ab'.repeat(3000) + 'abcd'},
		CursorCase{'(x)(y+)', Re2Flags{
			longest_match: true
		}, 'z'.repeat(6000) + 'xyyy' + 'z'.repeat(5000) + 'xy'},
	]
	for c in cases {
		mut e := re2_cache_acquire(c.pattern, c.flags) or { panic(err) }
		want := find_all_plain(e.handle, c.text)
		got := find_all_cursor(e.handle, c.text)
		assert got.len == want.len, 'pattern ${c.pattern}: ${got.len} matches, want ${want.len}'
		for i in 0 .. want.len {
			assert got[i].len == want[i].len
			for g in 0 .. want[i].len {
				assert got[i][g].start == want[i][g].start, 'pattern ${c.pattern} match ${i} group ${g}'
				assert got[i][g].end == want[i][g].end, 'pattern ${c.pattern} match ${i} group ${g}'
			}
		}
		mut cur := re2_cursor(e.handle)
		for from in [0, 1, 4, 5999, 6000, 6001, c.text.len / 2, c.text.len - 4097, c.text.len - 4096] {
			if from < 0 || from > c.text.len {
				continue
			}
			w := re2_match_at_handle(e.handle, c.text, from)
			s := cur.next(c.text, from, false)
			assert s.len == w.len, 'pattern ${c.pattern} from ${from}: ${s.len} spans, want ${w.len}'
			for g in 0 .. w.len {
				assert s[g].start == w[g].start && s[g].end == w[g].end, 'pattern ${c.pattern} from ${from} group ${g}'
			}
		}
		re2_cache_release(mut e)
	}
}

fn test_cursor_prefix_first_search_spans() {
	// the first header past a long run of other bytes, its groups exact; a
	// first '>' with no match there is passed over for the next one
	text := 'N'.repeat(6000) + '>h1\nACGT\n>h2\nTT'
	mut e := re2_cache_acquire('(>[^\n]*)\n([^>]*)', Re2Flags{}) or { panic(err) }
	mut cur := re2_cursor(e.handle)
	s := cur.next(text, 0, false)
	assert s.len == 3
	assert s[0].start == 6000 && s[0].end == 6009
	assert s[1].start == 6000 && s[1].end == 6003
	assert s[2].start == 6004 && s[2].end == 6009
	re2_cache_release(mut e)
	t2 := '>abcq' + 'N'.repeat(6000) + '>ab;'
	mut e2 := re2_cache_acquire('(>[a-z]*)(;)', Re2Flags{}) or { panic(err) }
	mut cur2 := re2_cursor(e2.handle)
	s2 := cur2.next(t2, 0, false)
	assert s2.len == 3
	assert s2[0].start == 6005 && s2[0].end == 6009
	assert s2[1].start == 6005 && s2[1].end == 6008
	assert cur2.next('N'.repeat(6000), 0, false).len == 0
	re2_cache_release(mut e2)
}
