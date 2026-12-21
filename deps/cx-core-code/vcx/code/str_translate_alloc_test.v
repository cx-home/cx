module code

import cx
import strings

// str_translate_alloc_test.v — cx-home/cx-core-code#224: [$strings:translate]'s
// general path (a non-ASCII subject, or a table that is not ASCII byte for
// byte) reads the subject with runes_iterator() and hands its buffer over as
// the answer. It decoded the whole subject into a rune array and copied the
// answer once more — about 6x the text a call.

// ref_str_translate is str_translate as it read before the fix (answer key).
fn ref_str_translate(s string, table cx.Node, rest []cx.Node) cx.Node {
	ecode := 'cx-err:CXER2908'
	ename := 'E_STRINGS_TRANSLATE_TABLE_INVALID: translate'
	if rest.len > 1 {
		return s_err(ecode, '${ename}: takes \$s and either \$from \$to or one {char: replacement} map, got ${rest.len + 2} arguments')
	}
	mut by_rune := map[rune]string{}
	if table.is_map_node() {
		if rest.len != 0 {
			return s_err(ecode, '${ename}: a {char: replacement} map takes no \$to')
		}
		for e in table.map_entries() {
			k := e.key_str()
			kr := k.runes()
			if e.key_kind() != 'string' || kr.len != 1 {
				return s_err(ecode, '${ename}: the map key `${k}` is not a one-code-point string')
			}
			if e.is_decl() || !e.value.is_scalar_node() || !e.value.scalar_value().is_string() {
				return s_err(ecode, '${ename}: the replacement for `${k}` is not a string — write \'\' to delete the character')
			}
			if kr[0] !in by_rune {
				by_rune[kr[0]] = e.value.scalar_value().string_value()
			}
		}
	} else {
		if !table.is_scalar_node() || !table.scalar_value().is_string() {
			return s_err(ecode, '${ename}: the table must be a \$from string with a \$to string, or a {char: replacement} map, got ${operand_kind_label(table)}')
		}
		if rest.len != 1 {
			return s_err(ecode, '${ename}: a \$from string needs a \$to string of the same length')
		}
		to_n := rest[0]
		if !to_n.is_scalar_node() || !to_n.scalar_value().is_string() {
			return s_err(ecode, '${ename}: \$to must be a string, got ${operand_kind_label(to_n)}')
		}
		fr := table.scalar_value().string_value().runes()
		tr := to_n.scalar_value().string_value().runes()
		if fr.len != tr.len {
			return s_err(ecode, '${ename}: \$from has ${fr.len} code points and \$to ${tr.len} — they pair by position, so their lengths must be equal')
		}
		for i, r in fr {
			if r !in by_rune {
				by_rune[r] = runes_slice_to_string([tr[i]])
			}
		}
	}
	if ascii7(s) {
		// an ASCII subject whose table maps ASCII to one ASCII byte each is
		// a byte table (each byte its own code point); 204 ms -> a byte pass
		// over 12 MB (cx-private#1836 reverse-complement)
		mut tbl := []u8{len: 128, init: u8(index)}
		mut bytewise := true
		for r, rep in by_rune {
			if r >= 128 || rep.len != 1 || rep[0] >= 128 {
				bytewise = false
				break
			}
			tbl[int(r)] = rep[0]
		}
		if bytewise {
			// one pass, one buffer: the table read through pointers (the
			// bounds-checked `out[i] = tbl[s[i]]` over a zeroed array plus
			// bytestr's copy was 2 ns a byte on reverse-complement's 25 MB;
			// cx-private#1836)
			mut buf := unsafe { malloc_noscan(s.len + 1) }
			unsafe {
				tp := &u8(tbl.data)
				sp := s.str
				for i in 0 .. s.len {
					buf[i] = tp[sp[i]]
				}
				buf[s.len] = 0
			}
			return s_str(unsafe { buf.vstring_with_len(s.len) })
		}
	}
	mut b := strings.new_builder(s.len)
	for r in s.runes() {
		if rep := by_rune[r] {
			b.write_string(rep)
		} else {
			b.write_rune(r)
		}
	}
	return s_str(b.str())
}

fn tr_text(n cx.Node) string {
	return n.scalar_value().string_value()
}

fn test_translate_answers_as_before() {
	texts := ['', 'abc', 'hello world', 'héllo wörld', 'naïve café', '東京 tōkyō', '🙂 a 🙂', 'ACGT ACGT', 'ΣΑΣ']
	maps := [
		{
			'a': 'A'
			'é': 'E'
		},
		{
			'o': ''
			'ö': 'oe'
		},
		{
			'🙂': ':)'
			' ':  '_'
		},
	]
	for s in texts {
		for pair in [['abc', 'xyz'], ['éö', 'eo'], ['ACGT', 'TGCA'], ['東京', 'TK'], ['a🙂', '🙂a']] {
			got := str_translate(s, cx.mk_string(pair[0]), [cx.mk_string(pair[1])])
			want := ref_str_translate(s, cx.mk_string(pair[0]), [cx.mk_string(pair[1])])
			assert tr_text(got) == tr_text(want), 'translate(${s}, ${pair})'
		}
		for m in maps {
			mut entries := []cx.MapEntry{}
			for k, v in m {
				entries << cx.MapEntry{
					key_type:  .string_type
					key_value: cx.sv_of(k)
					value:     cx.mk_string(v)
				}
			}
			tbl := cx.mk_map_node(cx.MapNode{ es: entries })
			assert tr_text(str_translate(s, tbl, [])) == tr_text(ref_str_translate(s, tbl, [])), 'translate(${s}, ${m})'
		}
	}
}

fn test_translate_allocates_about_its_answer() {
	text := 'naïve café — tōkyō über déjà vu '.repeat(30_000)
	want := tr_text(ref_str_translate(text, cx.mk_string('éō'), [cx.mk_string('eo')])).len
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	n := tr_text(str_translate(text, cx.mk_string('éō'), [cx.mk_string('eo')])).len
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'a collection ran while measuring translate'
	assert n == want, 'translate answered ${n} bytes, want ${want}'
	// the answer once and slack; the rune array alone was 4x the text
	assert u64(after - before) < u64(n) * 3 / 2, 'translate allocated ${after - before} bytes for a ${n}-byte answer'
}
