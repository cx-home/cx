@[has_globals]
module code

import cx
import math
import math.big
import strings
import strconv
import sync

// stdlib_strings.v — native primitives backing the cx-stdlib/strings
// module's [?def] bodies (spec/03-approved/stdlib/strings.md §3).
//
// Every primitive here is named with a `str-` prefix so it can never
// clash with a language-core builtin (the core invoke_builtin set is
// consulted before stdlib_builtin, and several core names — `contains`,
// `reverse`, `upper` — carry sequence/ASCII semantics that differ from
// the Unicode-aware string contract this module owes). The bundle
// bodies call these prefixed names directly, e.g.
//   [?def upper scope=public pure [returns string] ($s::string) [$str-upper $s]]
//
// CX strings are UTF-8; indexing / length / slicing are codepoint
// (rune) aware per spec §2. We operate on `[]rune` for those, on bytes
// only for `length-bytes`.

// ── result builders ─────────────────────────────────────────────────────────

fn s_str(v string) cx.Node {
	return cx.mk_string(v)
}

fn s_int(v i64) cx.Node {
	return cx.mk_int(v)
}

// s_contains answers [$str-contains]: whether `needle`'s bytes occur in `s` —
// string.contains's answer. string.contains stepped a byte at a time (6
// instructions a byte for a 1-byte needle, 11 for a 3- or 7-byte one), and the
// connector's kept publish lane scans every payload five times for one byte
// (https://github.com/cx-home/cx-core-code/issues/413); sf_find locates the
// needle's rarest byte by memchr and compares the rest in place
// (cx-core-code#309).
fn s_contains(s string, needle string) bool {
	if needle.len == 0 {
		return true
	}
	return sf_find(s.str, s.len, needle) >= 0
}

fn s_bool(v bool) cx.Node {
	return cx.mk_bool(v)
}

fn s_float(v f64) cx.Node {
	return cx.mk_float(v)
}

// s_absence returns the CX absence channel — the empty sequence `()` that
// `[?else]` / coalescing treat as "missing" (eval.v::is_empty_absence). The
// `to-number` / `to-int` / `to-float` parsers return this for a non-numeric
// input instead of a silent string passthrough (#54), so the caller can branch
// with `[?else …]` rather than discover the failure at a later arithmetic op.
fn s_absence() cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_seq__' })
}

fn s_seq_str(items []string) cx.Node {
	mut nodes := []cx.Node{}
	for it in items {
		nodes << s_str(it)
	}
	return cx.mk_element(cx.Element{ name: '__cx_seq__', items: nodes })
}

fn s_seq_int(items []int) cx.Node {
	mut nodes := []cx.Node{}
	for it in items {
		nodes << s_int(i64(it))
	}
	return cx.mk_element(cx.Element{ name: '__cx_seq__', items: nodes })
}

// s_err builds the strings module's refusal: an `[err code=… message=…]`
// value (strings.md §5), the value every other verb refuses with, so it
// propagates, fails an uncaught run and is seen by `[case [err] …]` and
// `[?else]`. It was a plain `[result status=err …]` element, which none of
// those saw (cx-private#1812 gap-176).
fn s_err(err_code string, message string) cx.Node {
	return mk_err(err_code, message)
}

// ── arg extraction ──────────────────────────────────────────────────────────
//
// R-A8 (#955): the reject path of every reader NOTES the operand-kind
// fault (module, primitive prefix, expected kind, offending node) before
// returning none. The arms keep their `or { return none }` shape — the
// chain head in stdlib_dispatch.v turns a standing fault into the CXER0100
// err naming `strings:<fn>`, never the internal `str-<fn>` primitive.

fn s_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('strings', 'str-', 'string', n)
	return none
}

// index_from_bigint reads a bigint index as the int it equals (gap-253,
// #1818 §34): digits divided out of a bigint stay bigints and then index a
// table, so every index argument takes a bigint whose value fits. One past
// the int64 range answers the int64 bound of its sign — out of range for
// every sequence, string and array — so the verb refuses it naming the
// index, never the sequence. none when the operand is not a bigint.
fn index_from_bigint(n cx.Node) ?i64 {
	u := meta_unwrap(n)
	if !u.is_scalar_node() || u.scalar_kind() != cx.ScalarType.bigint_type {
		return none
	}
	img := cx.cx_exact_num_image(u.scalar_node()) or { return none }
	if v := strconv.parse_int(img, 10, 64) {
		if v.str() == img {
			return v
		}
	}
	return if img.starts_with('-') { i64(-9223372036854775807 - 1) } else { i64(9223372036854775807) }
}

// index_int_clamp narrows an index to V's int, keeping it out of range when
// it is (a wrap could land a huge index inside a short string).
fn index_int_clamp(v i64) int {
	if v > i64(max_i32) {
		return max_i32
	}
	if v < i64(min_i32) {
		return min_i32
	}
	return int(v)
}

fn s_arg_int(n cx.Node) ?int {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return int(v.int_value()) }
			.float_kind { return int(v.float_value()) }
			else {}
		}
	}
	if v := index_from_bigint(n) {
		return index_int_clamp(v)
	}
	note_operand_fault('strings', 'str-', 'int', n)
	return none
}

// s_arg_i64 reads an int argument WHOLE — no float truncation and no
// narrowing to 32 bits (s_arg_int does both), so from-code-point never reads
// 4294967361 as 65 (cx-private#1813 §4).
fn s_arg_i64(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.kind() == .int_kind {
			return v.int_value()
		}
	}
	note_operand_fault('strings', 'str-', 'int', n)
	return none
}

// translate and reverse of a text's bytes, sixteen a step (cx_str_kernels.c)
#include "cx_str_kernels.c"

fn C.cx_str_translate7(dst &u8, src &u8, n usize, tbl &u8) u8
fn C.cx_str_reverse(dst &u8, src &u8, n usize)
fn C.cx_str_reverse7(dst &u8, src &u8, n usize) int
fn C.cx_str_revtr7(p &u8, n usize, tbl &u8) int
fn C.cx_str_striprevtr7(dst &u8, m usize, src &u8, n usize, drop u8, tbl &u8) int
fn C.cx_str_count_byte(p &u8, n usize, c u8) usize

// g_str_fstr_fused counts the texts str_fstr_revtr reversed and translated in
// their own buffer (a test's witness).
__global g_str_fstr_fused = u64(0)

// str_fstr_revtr answers `translate(reverse(replace(S, RF, RT)), FROM, TO)` for
// FROM and TO ASCII of one length (RF not empty) when the replaced text is
// ASCII without a CR — its grapheme clusters its bytes, each byte a code
// point — and none otherwise (the caller runs the three verbs). The replace's
// new text is reversed and translated in its own buffer (cx_str_revtr7): one
// text made, where the three verbs made three. A replace that replaced
// nothing answers S itself, which is never written: it is reversed into a
// buffer of its own and translated there.
// g_str_fstr_strip counts the answers str_fstr_revtr made in the one pass of a replace that drops
// one byte (a test's).
__global g_str_fstr_strip = u64(0)

fn str_fstr_revtr(s0 string, rf string, rt string, from string, to string) ?string {
	return str_fstr_revtr_in(s0, rf, rt, from, to, unsafe { nil }, 0)
}

// str_fstr_revtr_in is str_fstr_revtr writing its answer in the caller's block DST of DCAP bytes
// when the answer and its terminating zero fit there and no replace's text is made (a replace
// that drops one byte, or replaces nothing) — the answer's bytes are then DST's; any other
// answer is in a block of its own, as before (fused_write_join.v's texts, taken again a write
// after: https://github.com/cx-home/cx-private/issues/2052).
fn str_fstr_revtr_in(s0 string, rf string, rt string, from string, to string, dst &u8, dcap int) ?string {
	mut tbl := [128]u8{}
	for i in 0 .. 128 {
		tbl[i] = u8(i)
	}
	mut seen := [128]bool{}
	for i in 0 .. from.len {
		c := int(from[i])
		if !seen[c] {
			seen[c] = true
			tbl[c] = to[i]
		}
	}
	if rf.len == 1 && rt.len == 0 && rf[0] < 0x80 && s0.len > 0 {
		// the replace drops one byte: the kept bytes reversed and translated in one read of the
		// subject (cx_str_striprevtr7), no replace's text
		unsafe {
			m := s0.len - int(C.cx_str_count_byte(s0.str, usize(s0.len), rf[0]))
			if m == 0 {
				return none
			}
			mut buf := if dcap > m { &u8(voidptr(dst)) } else { str_buf_unfilled(m + 1) }
			if C.cx_str_striprevtr7(buf, usize(m), s0.str, usize(s0.len), rf[0], &tbl[0]) != 0 {
				return none
			}
			buf[m] = 0
			g_str_fstr_fused++
			g_str_fstr_strip++
			ans := buf.vstring_with_len(m)
			str_idx_note_ascii(ans)
			return ans
		}
	}
	out := str_replace_n_room(s0, rf, rt, -1, 0)
	n := out.len
	if n == 0 {
		return none
	}
	unsafe {
		if out.str != s0.str {
			if C.cx_str_revtr7(out.str, usize(n), &tbl[0]) != 0 {
				return none
			}
			g_str_fstr_fused++
			// the kernel told no byte past ASCII: the answer's index is known
			str_idx_note_ascii(out)
			return out
		}
		mut buf := if dcap > n { &u8(voidptr(dst)) } else { str_buf_unfilled(n + 1) }
		if C.cx_str_reverse7(buf, s0.str, usize(n)) != 0 {
			return none
		}
		C.cx_str_translate7(buf, buf, usize(n), &tbl[0])
		buf[n] = 0
		g_str_fstr_fused++
		ans := buf.vstring_with_len(n)
		str_idx_note_ascii(ans)
		return ans
	}
}

// g_str_reverse_kernel counts the reverses the checking kernel answered (a test's).
__global g_str_reverse_kernel = u64(0)

// g_str_translate_kernel counts the translates the byte kernel answered (a test's).
__global g_str_translate_kernel = u64(0)

// str_translate is `translate` (strings.md §3.6; cx-private#1813 §7, RULED:
// GAPS-1). The position form takes `$from` and one `$to` of EQUAL code-point
// length: each code point of `$s` found in `$from` becomes the code point at
// the same position of `$to`, the FIRST position winning when `$from` repeats
// a code point. The map form takes a `{c: r}` map and no `$to`: each key a
// one-code-point string, each value a string — empty deletes the character,
// several code points replace it with all of them. A code point of `$s` the
// table does not name is kept. Any other table refuses CXER2908 as a value.
fn str_translate(s string, table cx.Node, rest []cx.Node) cx.Node {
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
	// a table that maps ASCII to one ASCII byte each is a byte table (each byte of an
	// ASCII subject its own code point); the kernel reads the subject once and tells a
	// byte past ASCII by the OR of what it read — then the walk below answers
	// (cx-private#1836 reverse-complement: 204 ms -> a byte pass over 12 MB; a pass asking
	// whether the subject was ASCII and a lookup a byte through a pointer were 65 ms of
	// 127 MB, https://github.com/cx-home/cx-private/issues/2052)
	if s.len > 0 {
		mut tbl := [128]u8{}
		for i in 0 .. 128 {
			tbl[i] = u8(i)
		}
		mut bytewise := true
		for r, rep in by_rune {
			if r >= 128 || rep.len != 1 || rep[0] >= 128 {
				bytewise = false
				break
			}
			tbl[int(r)] = rep[0]
		}
		if bytewise {
			mut buf := str_buf_unfilled(s.len + 1)
			acc := unsafe { C.cx_str_translate7(buf, s.str, usize(s.len), &tbl[0]) }
			if acc & 0x80 == 0 {
				g_str_translate_kernel++
				unsafe {
					buf[s.len] = 0
				}
				return s_str(unsafe { buf.vstring_with_len(s.len) })
			}
		}
	}
	// read in place, the table read in place, the builder's buffer the answer
	// (cx-core-code#224: the subject was decoded into a rune array, every code
	// point the table does not name built a heap error value on the missed
	// `if rep := by_rune[r]`, and the answer was copied again)
	mut b := strings.new_builder(s.len + 16)
	for r in s.runes_iterator() {
		rp := unsafe { &string(by_rune.value_ptr(r)) }
		if !isnil(rp) {
			b.write_string(*rp)
		} else {
			b.write_rune(r)
		}
	}
	b << u8(0)
	return s_str(unsafe { tos(&u8(b.data), b.len - 1) })
}

// s_join_members answers the members of `join`'s first argument: the items of
// a sequence or array (the marker element, a SequenceNode or an ArrayNode),
// or a lazy iterator FORCED as a sequence — `[?drop 1 ('a', 'b', 'c')]` joins
// as ('b', 'c') (code.md: "a consumer forces them"; cx-private#1809 §7,
// RULED: GAPS-1). It forces through `iterate`, the helper `$count` and
// `$empty` force with, so a force error (a statically infinite generator)
// arrives as the one err item and `join` answers it (an err member is
// answered unchanged, never written as text — the 'str-join' arm).
fn s_join_members(n cx.Node) ?[]cx.Node {
	if n.is_iterator_node() || n.is_sequence_node() || n.is_array_node() {
		return iterate(n)
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == '__cx_seq__' || n_el.name == '__cx_arr__' || n_el.name == '' {
			return n_el.items
		}
	}
	note_operand_fault('strings', 'str-', 'sequence of strings', n)
	return none
}

// str_join_fast is [\$strings:join]'s answer when the separator and every
// member are plain string scalars of a plain sequence or array — the same
// text the 'str-join' arm writes (scalar_to_string of a string is its value),
// built in one allocation; none = anything else, which the arm answers.
fn str_join_fast(args []cx.Node) ?cx.Node {
	if args.len != 2 || !args[1].is_scalar_node() || !args[0].is_element() {
		return none
	}
	sv := args[1].scalar_value()
	if !sv.is_string() || args[1].scalar_kind() == .bytes_type {
		return none
	}
	sep := sv.string_value()
	el := args[0].element()
	if el.name != '__cx_seq__' && el.name != '__cx_arr__' && el.name != '' {
		return none
	}
	mut total := 0
	for it in el.items {
		if !it.is_scalar_node() {
			return none
		}
		v := it.scalar_value()
		if !v.is_string() {
			return none
		}
		total += v.string_value().len
	}
	if el.items.len > 1 {
		total += sep.len * (el.items.len - 1)
	}
	if total == 0 {
		return cx.mk_string('')
	}
	// one allocation, written in place (strings.Builder.str() copied it again)
	unsafe {
		buf := &u8(malloc_noscan(total + 1))
		mut pos := 0
		for i, it in el.items {
			if i > 0 && sep.len > 0 {
				vmemcpy(buf + pos, sep.str, sep.len)
				pos += sep.len
			}
			t := it.scalar_value().string_value()
			if t.len > 0 {
				vmemcpy(buf + pos, t.str, t.len)
				pos += t.len
			}
		}
		buf[total] = 0
		return cx.mk_string(tos(buf, total))
	}
}

// str_join_stream is [\$strings:join]'s answer over a chain written in place
// as its first argument (an owned iterator, its one reader): each member is
// pulled, written and let go, so the chain's stages trim what they have
// passed and nothing holds the members (cx-examples#249: k-nucleotide's
// third sequence, 2,083,334 lines, was forced as a sequence before its
// 125 MB were joined). The answer is the 'str-join' arm's over the forced
// sequence, member by member in sequence order: a string as written, every
// other scalar as its text, the first err member answered unchanged (a pull
// failure arrives as that err, as the force delivers it), a member with no
// text refused naming its position (strings.md §3.5). none = not answered
// here, nothing pulled: a separator that is not a plain string, or a chain
// whose length nothing bounds (the force keeps its refusal, code.md §6.7).
fn str_join_stream(src cx.Node, sepv cx.Node, mut env MatchEnv) ?cx.Node {
	env.join_fresh = unsafe { nil }
	if !sepv.is_scalar_node() || !iter_statically_finite(src) {
		return none
	}
	sv := sepv.scalar_value()
	if !sv.is_string() || sepv.scalar_kind() == .bytes_type {
		return none
	}
	sep := sv.string_value()
	mut b := []u8{cap: 256}
	mut i := i64(0)
	for {
		it, ended := iter_owned_read(src, i, mut env)
		if ended {
			break
		}
		if is_err_node(it) {
			return it
		}
		u := meta_unwrap(it)
		text := scalar_to_string(u) or {
			return s_err('cx-err:CXER0100', '[\$strings:join] member ${i + 1} is ${s_join_kind(u)}, which has no text to write — render it first ([\$string …])')
		}
		if i > 0 && sep.len > 0 {
			unsafe { b.push_many(sep.str, sep.len) }
		}
		if text.len > 0 {
			unsafe { b.push_many(text.str, text.len) }
		}
		i++
	}
	if b.len == 0 {
		return cx.mk_string('')
	}
	b << u8(0)
	// the answer is this buffer, which nothing else holds: a case verb over the
	// join in place that asked for it (eval_join_cased; cx-examples#249) reads
	// it so — a join no reader asked records nothing
	if env.join_want {
		env.join_fresh = b.data
	}
	return cx.mk_string(unsafe { tos(&u8(b.data), b.len - 1) })
}

// str_case_in_place answers whether `v`, the streamed join's answer whose
// buffer is `fresh` (env.join_fresh), was upper- (`up`) or lower-cased in that
// buffer: only a plain string whose text is that buffer and is all ASCII —
// where §3.3's default case conversion maps byte for byte, as uc_upper /
// uc_lower's ASCII path does — is; anything else (an err, a text with a
// non-ASCII character, which a full mapping may lengthen) is left as it is for
// the call's own path.
fn str_case_in_place(v cx.Node, fresh voidptr, up bool) bool {
	if fresh == unsafe { nil } || !v.is_scalar_node() || v.scalar_kind() != .string_type {
		return false
	}
	sv := v.scalar_value()
	if !sv.is_string() || sv.is_big() {
		return false
	}
	s := sv.string_value()
	if voidptr(s.str) != fresh || !ascii7(s) {
		return false
	}
	unsafe {
		mut p := &u8(s.str)
		if up {
			for i in 0 .. s.len {
				c := p[i]
				if c >= `a` && c <= `z` {
					p[i] = c - 32
				}
			}
		} else {
			for i in 0 .. s.len {
				c := p[i]
				if c >= `A` && c <= `Z` {
					p[i] = c + 32
				}
			}
		}
	}
	return true
}

// s_join_kind names a member kind for join's refusal.
fn s_join_kind(n cx.Node) string {
	if n.is_element() {
		name := n.element_head().name
		return match name {
			'__cx_arr__' { 'an array' }
			'__cx_seq__', '' { 'a sequence' }
			'__cx_map__' { 'a map' }
			else { 'the element [${name} …]' }
		}
	}
	if n.is_map_node() {
		return 'a map'
	}
	if n.is_array_node() {
		return 'an array'
	}
	if n.is_sequence_node() {
		return 'a sequence'
	}
	return 'a ${n.kind()}'
}

// ── Unicode whitespace ──────────────────────────────────────────────────────

// is_unicode_ws reports whether a rune is Unicode whitespace
// (White_Space property), covering the ASCII set plus NBSP, the various
// Unicode spaces, line/paragraph separators, etc.
fn is_unicode_ws(r rune) bool {
	return r == ` ` || r == `\t` || r == `\n` || r == `\r` || r == 0x0b
		|| r == 0x0c || r == 0x85 || r == 0xa0 || r == 0x1680
		|| (r >= 0x2000 && r <= 0x200a) || r == 0x2028 || r == 0x2029
		|| r == 0x202f || r == 0x205f || r == 0x3000
}

fn is_ascii_digit(r rune) bool {
	return r >= `0` && r <= `9`
}

// is_unicode_digit covers ASCII plus a representative set of Unicode
// decimal-digit ranges (Nd) — Eastern Arabic, Devanagari, Bengali,
// fullwidth, etc. (spec §3.8 calls out Eastern Arabic numerals).
// unicode_digit_ranges holds the decimal-digit blocks is_unicode_digit admits,
// as [lo, hi] pairs: a module constant (cx-core-code#226: it was an array
// literal of arrays built on every call for every code point not an ASCII
// digit — every letter, space and mark is-alphanumeric or title read).
const unicode_digit_ranges = [
	u32(0x0660), 0x0669, // Arabic-Indic
	u32(0x06f0), 0x06f9, // Extended Arabic-Indic
	u32(0x0966), 0x096f, // Devanagari
	u32(0x09e6), 0x09ef, // Bengali
	u32(0x0a66), 0x0a6f, // Gurmukhi
	u32(0x0ae6), 0x0aef, // Gujarati
	u32(0x0b66), 0x0b6f, // Oriya
	u32(0x0be6), 0x0bef, // Tamil
	u32(0x0c66), 0x0c6f, // Telugu
	u32(0x0ce6), 0x0cef, // Kannada
	u32(0x0d66), 0x0d6f, // Malayalam
	u32(0x0e50), 0x0e59, // Thai
	u32(0x0ed0), 0x0ed9, // Lao
	u32(0xff10), 0xff19, // Fullwidth
]

fn is_unicode_digit(r rune) bool {
	if is_ascii_digit(r) {
		return true
	}
	if u32(r) < 0x0660 {
		return false
	}
	for i := 0; i < unicode_digit_ranges.len; i += 2 {
		if u32(r) >= unicode_digit_ranges[i] && u32(r) <= unicode_digit_ranges[i + 1] {
			return true
		}
	}
	return false
}

// ── locale-free numeric parsing (§3.11, #54) ─────────────────────────────────

// strings_classify_number validates a LOCALE-FREE numeric string against a
// fixed grammar and reports `is_int`:
//
//   number   = ws? sign? mantissa exponent? ws?
//   sign     = "+" | "-"
//   mantissa = digits | digits "." digits? | "." digits      (at least one digit)
//   exponent = ("e"|"E") sign? digits                         (at least one digit)
//
// `is_int` is true iff the (trimmed) string is pure integer syntax — no `.`
// and no exponent (e.g. "-5", "42"); a `.` and/or an exponent make it false
// ("3.07", "1e3", ".5", "5."). Returns none — i.e. NOT a number — for the
// empty string, a lone sign, a lone `.`, a missing-mantissa exponent ("e3"),
// thousands separators ("1,234"), and any trailing junk ("3.07abc"). ASCII
// digits only (this is the locale-free surface; cx-stdlib/locale owns
// grouping / Unicode-digit / alternate-decimal parsing).
fn strings_classify_number(raw string) ?bool {
	s := raw.trim_space()
	if s == '' {
		return none
	}
	mut i := 0
	n := s.len
	if s[i] == `+` || s[i] == `-` {
		i++
	}
	mut int_digits := 0
	for i < n && s[i] >= `0` && s[i] <= `9` {
		int_digits++
		i++
	}
	mut seen_dot := false
	mut frac_digits := 0
	if i < n && s[i] == `.` {
		seen_dot = true
		i++
		for i < n && s[i] >= `0` && s[i] <= `9` {
			frac_digits++
			i++
		}
	}
	if int_digits == 0 && frac_digits == 0 {
		return none // no mantissa digits (e.g. "", "+", ".", "-.")
	}
	mut seen_exp := false
	if i < n && (s[i] == `e` || s[i] == `E`) {
		seen_exp = true
		i++
		if i < n && (s[i] == `+` || s[i] == `-`) {
			i++
		}
		mut exp_digits := 0
		for i < n && s[i] >= `0` && s[i] <= `9` {
			exp_digits++
			i++
		}
		if exp_digits == 0 {
			return none // "e" / "E" with no exponent digits
		}
	}
	if i != n {
		return none // trailing junk (e.g. "3.07abc", "1,234")
	}
	return !seen_dot && !seen_exp
}

// strings_num_node converts an ALREADY-VALIDATED numeric string (per
// strings_classify_number) to an int, bigint or float scalar. A leading `+` is
// dropped first so `"+5".i64()` parses (V's int parse does not consume the
// sign).
//
// A numeral is never clamped (cx-private#1786). An integer numeral past the
// signed 64-bit range answers the BIGINT it spells — Python's `int("923…")`,
// the value `[cast s :bigint]` reads (cx-private#1818 §6, RULED: GAPS-2; the
// first wave refused it CXER2905). A numeral whose float is not finite
// (`"1e400"`; code.md's floats are finite-only) is refused CXER2905. V's
// `.i64()` saturates at the int64 limit and `.f64()` answers ±inf, so both
// are checked here — the one conversion all three verbs share.
fn strings_num_node(validated string, is_int bool) cx.Node {
	mut c := validated
	if c.starts_with('+') {
		c = c[1..]
	}
	if is_int {
		if !strings_int_numeral_fits(c) {
			// validated integer syntax: an optional `-`, then ASCII digits —
			// normalize_bigint_token drops the leading zeros and never fails here.
			norm := cx.normalize_bigint_token(c) or { return s_absence() }
			return cx.mk_scalar(.bigint_type, cx.sv_string(norm))
		}
		return s_int(c.i64())
	}
	f := f64_nearest(c) // correctly rounded (cx-core-code#127)
	if math.is_inf(f, 0) || math.is_nan(f) {
		return s_err('cx-err:CXER2905', 'E_STRINGS_NUMERAL_OUT_OF_RANGE: `${validated}` is past the finite float range')
	}
	return s_float(f)
}

// strings_radix_int_node reads trimmed text as an integer in `base` (2–36,
// not 10 — base 10 keeps strings_classify_number's grammar): an optional sign,
// then the base's own prefix when it has one — `0b` for 2, `0o` for 8, `0x`
// for 16, either case, optional — then one or more digits of the base, read
// case-insensitively (Python's int(s, base)). It answers an int while the
// value fits int64 and the bigint past it, exact through math.big; text that
// is not that shape — a foreign digit, another base's prefix, a bare prefix,
// a `_`, the empty string — is the absence channel, as every to-int miss is
// (cx-private#1818 §15, RULED: GAPS-2).
fn strings_radix_int_node(t string, base int) cx.Node {
	mut i := 0
	mut neg := false
	if i < t.len && (t[i] == `+` || t[i] == `-`) {
		neg = t[i] == `-`
		i++
	}
	if i + 1 < t.len && t[i] == `0` {
		p := t[i + 1]
		if (base == 16 && (p == `x` || p == `X`)) || (base == 8 && (p == `o` || p == `O`))
			|| (base == 2 && (p == `b` || p == `B`)) {
			i += 2
		}
	}
	body := t[i..]
	if body.len == 0 {
		return s_absence()
	}
	for c in body {
		if radix_digit_value(c) >= base {
			return s_absence()
		}
	}
	img := int_numeral_image(if neg { '-' + body } else { body }, base) or {
		return s_absence()
	}
	return exact_int_or_bigint(img)
}

// strings_source_num_node converts an ALREADY-VALIDATED numeral (per
// strings_classify_number) to the scalar the same numeral reads as in cx
// source (lexicon [L20]; cxdm §2.3 — `to-number`, cx-private#1813 §17,
// RULED: GAPS-1):
//   - integer syntax: an int while it fits int64, the bigint past it (a source
//     integer literal that overflows i64 auto-promotes to bigint) — never
//     clamped, never refused;
//   - a fixed-point fraction with digits after the point ("0.10", ".5",
//     "-0.10"): the exact decimal, scale kept (normalize_decimal_token, the
//     reading `[cast s :decimal]` and a source literal share — "0.10" stays
//     0.10, ".5" gains its leading 0);
//   - an exponent form ("1e3", "1.5E-2") or a trailing dot ("5."): the float,
//     as the source literals `1e3` and `5.` read; a non-finite float refuses
//     CXER2905 as before (strings_num_node).
fn strings_source_num_node(validated string) cx.Node {
	mut c := validated
	if c.starts_with('+') {
		c = c[1..]
	}
	has_exp := c.contains_any('eE')
	dot := c.index('.') or { -1 }
	if !has_exp && dot < 0 {
		if strings_int_numeral_fits(c) {
			return s_int(c.i64())
		}
		norm := cx.normalize_bigint_token(c) or {
			return s_err('cx-err:CXER2905', 'E_STRINGS_NUMERAL_OUT_OF_RANGE: `${validated}` is not an integer numeral')
		}
		return cx.mk_scalar(.bigint_type, cx.sv_string(norm))
	}
	if !has_exp && dot < c.len - 1 {
		norm := cx.normalize_decimal_token(c) or {
			return s_err('cx-err:CXER2905', 'E_STRINGS_NUMERAL_OUT_OF_RANGE: `${validated}` is not a fixed-point decimal numeral')
		}
		return cx.mk_scalar(.decimal_type, cx.sv_string(norm))
	}
	return strings_num_node(validated, false)
}

// strings_int_numeral_fits reports whether a validated integer numeral (an
// optional `-`, then ASCII digits) lies in [-2^63, 2^63-1]. It compares the
// digits as text — leading zeros dropped, then length, then lexicographic
// order against the bound — because V's `.i64()` and `strconv.parse_int`
// both SATURATE at the limit rather than report the overflow (measured: the
// parse_int form still answered 9223372036854775807 for "…808").
fn strings_int_numeral_fits(c string) bool {
	neg := c.starts_with('-')
	digits := (if neg { c[1..] } else { c }).trim_left('0')
	bound := if neg { '9223372036854775808' } else { '9223372036854775807' }
	if digits.len != bound.len {
		return digits.len < bound.len
	}
	return digits <= bound
}

// is_unicode_alpha is the general category L* — Lu Ll Lt Lm Lo — from the
// UCD tables (cx-private#1871 §2: a coarse band heuristic read µ ª º as
// punctuation and € → ™ as letters).
fn is_unicode_alpha(r rune) bool {
	if (r >= `a` && r <= `z`) || (r >= `A` && r <= `Z`) {
		return true
	}
	if r < 0x80 {
		return false
	}
	return uc_is_letter(r)
}

// ── case helpers ────────────────────────────────────────────────────────────

// The case helpers are Unicode's DEFAULT case operations (strings.md §3.3,
// cx-private#1871), over the UCD the build pins (unicode_case.v, generated
// from tools/ucd/16.0.0 — the version cx's NFC tables pin): `upper` / `lower`
// / `title` take SpecialCasing's unconditional full mapping where there is
// one (ß → SS, ﬁ → FI, ᾳ → ΑΙ, İ → i̇) and UnicodeData's simple mapping
// elsewhere, with the Final_Sigma context (a final Σ lowers to ς);
// `case-fold` is CaseFolding.txt C + F. They read V's rune tables before —
// Go's, Unicode 15 — with ß → SS and two folding exceptions in code.
fn unicode_upper(s string) string {
	return uc_upper(s)
}

fn unicode_lower(s string) string {
	return uc_lower(s)
}

fn unicode_case_fold(s string) string {
	return uc_case_fold(s)
}

fn rune_to_upper(r rune) rune {
	return uc_upper_rune(r)
}

fn rune_to_lower(r rune) rune {
	return uc_lower_rune(r)
}

// rune_to_title is the Unicode simple TITLECASE mapping (UnicodeData field
// 14 — ǆ → ǅ, a Georgian Mkhedruli letter itself).
fn rune_to_title(r rune) rune {
	return uc_title_rune(r)
}

fn rune_is_upper(r rune) bool {
	return rune_to_lower(r) != r
}

fn rune_is_lower(r rune) bool {
	return rune_to_upper(r) != r
}

// ── search helpers (codepoint-position aware) ────────────────────────────────

// rune_find_from returns the codepoint position of the first occurrence of
// needle in s at or after rune-position `from`, or -1. Empty needle
// matches at `from`. It reads s in place: a byte search from the byte that
// starts code point `from`, then the code points before the match counted by
// their lead bytes — a needle that is valid UTF-8 matches only at a code point
// boundary, so the answer is the rune-by-rune one (cx-core-code#217: it
// decoded s and needle into rune arrays every call, 4 bytes a character).
fn rune_find_from(s string, needle string, from int) int {
	start := if from < 0 { 0 } else { from }
	mut b := 0
	mut k := 0
	for k < start && b < s.len {
		b += utf8_char_len(s[b])
		k++
	}
	if k < start {
		return -1
	}
	if b > s.len {
		b = s.len
	}
	if needle.len == 0 {
		return start
	}
	at := s.index_after(needle, b) or { return -1 }
	mut pos := k
	for i in b .. at {
		if s[i] & 0xc0 != 0x80 {
			pos++
		}
	}
	return pos
}

// cp_between counts the code points that start in s[from..to] — a lead byte
// or an ASCII byte each, never a continuation byte — so a byte offset becomes
// a code-point position without decoding the string.
fn cp_between(s string, from int, to int) int {
	mut n := 0
	for i in from .. to {
		if s[i] & 0xc0 != 0x80 {
			n++
		}
	}
	return n
}

// rune_rfind returns the codepoint position of the last occurrence of needle
// in s, or -1; an empty needle matches at the end. A byte search from the
// end, then the code points before the match counted (cx-core-code#219: it
// decoded s and needle into rune arrays every call, 4 bytes a character).
fn rune_rfind(s string, needle string) int {
	if needle.len == 0 {
		return cp_between(s, 0, s.len)
	}
	at := s.last_index(needle) or { return -1 }
	return cp_between(s, 0, at)
}

// non-overlapping occurrence positions of needle in s (codepoint posns). Each
// match is a byte search from the end of the last one, and the position runs
// on by the code points between them, so the string is read once and never
// decoded (cx-core-code#219; before it, a rune array of s and needle — and
// before that, one per match).
fn rune_find_all(s string, needle string) []int {
	mut out := []int{}
	if needle.len == 0 {
		return out
	}
	nlen := cp_between(needle, 0, needle.len)
	mut b := 0
	mut pos := 0
	for {
		at := s.index_after(needle, b) or { break }
		pos += cp_between(s, b, at)
		out << pos
		pos += nlen
		b = at + needle.len
	}
	return out
}

// g_str_count_dense counts the counts of one byte that left the memchr sweep for the stepped
// count (a test's).
__global g_str_count_dense = u64(0)

// rune_count is the number of rune_find_all's positions, counted without
// building the list (cx-core-code#219).
fn rune_count(s string, needle string) int {
	if needle.len == 0 {
		return 0
	}
	mut n := 0
	if needle.len == 1 {
		// one byte: a memchr a find (https://github.com/cx-home/cx-private/issues/2052:
		// reverse-complement's [$str:count $text '>'] a 1 MiB chunk was a byte a step) — until
		// the finds come dense (read at every sixteenth: one in 256 bytes or more so far), then
		// the rest of the text sixteen bytes a step (cx_str_count_byte: the port's count of a
		// chunk's newlines, one every 61 bytes, was a memchr call each)
		unsafe {
			c := int(needle.str[0])
			mut p := s.str
			end := s.str + s.len
			for p < end {
				q := &u8(C.memchr(p, c, end - p))
				if isnil(q) {
					break
				}
				n++
				p = q + 1
				if n & 15 == 0 && i64(p - s.str) < i64(n) * 256 {
					n += int(C.cx_str_count_byte(p, usize(end - p), u8(c)))
					g_str_count_dense++
					break
				}
			}
		}
		return n
	}
	mut b := 0
	for {
		at := s.index_after(needle, b) or { break }
		n++
		b = at + needle.len
	}
	return n
}

fn runes_slice_to_string(rs []rune) string {
	mut b := strings.new_builder(rs.len)
	for r in rs {
		b.write_rune(r)
	}
	return b.str()
}

// ── positioned reads in time proportional to the read (cx-private#1820 §5) ──
//
// `length`, `at` and `slice` count CODE POINTS, so each one decoded the whole
// string into a rune array on every call — 0.6 ms a call on 100,000
// characters wherever the read fell, and a scan reading a long text by
// position was quadratic. A long string (str_idx_min_len bytes or more) now
// gets a StrIndex, built once and kept in a small process-wide table keyed by
// the string's buffer: its code-point count, whether it is all ASCII (then a
// code point is a byte), and the byte offset of every str_idx_stride-th code
// point. `length` reads the count; `at` / `slice` find their byte range from
// the nearest mark (an ASCII string needs none) and decode only that range, so
// a read costs time in its own length. A short string keeps the direct path.
//
// The answers are the decode's own: code points are stepped exactly as the
// rune array was built (str_step_len is builtin utf8_decode_rune's length rule,
// an ill-formed byte one replacement code point), and a decoded range is
// re-encoded by the same runes_slice_to_string. The entry HOLDS its string, so
// the buffer the key names stays alive — no other string can take its address
// while the entry stands — and strings are immutable. The table is guarded by
// one mutex (a regular global, in the collector's root set — the
// regex_re2_cache precedent); an index is built outside the lock. The table
// is small (str_idx_slots entries, a colliding string replaces the entry), so
// it keeps at most that many strings alive past their use.
const str_idx_min_len = 256
const str_idx_slots = 16
const str_idx_stride = 64

@[heap]
struct StrIndex {
	s      string
	nrunes int
	ascii  bool
	marks  []int // marks[k] = byte offset of code point k * str_idx_stride
}

__global (
	g_str_idx_mu &sync.Mutex
	g_str_idx    []&StrIndex
)

// str_idx_init makes the table live; called from the module's init().
fn str_idx_init() {
	g_str_idx_mu = sync.new_mutex()
	g_str_idx = []&StrIndex{len: str_idx_slots, init: unsafe { nil }}
}

// str_step_len — the byte length of the code point the rune decode reads at
// byte `i` (vlib builtin utf8_decode_rune's rule: a well-formed sequence its
// own length, anything else one byte decoded as the replacement character).
@[direct_array_access]
fn str_step_len(s string, i int) int {
	avail := s.len - i
	b0 := s[i]
	if b0 < 0x80 || b0 < 0xc2 {
		return 1
	}
	char_len := if b0 < 0xe0 {
		2
	} else if b0 < 0xf0 {
		3
	} else if b0 < 0xf5 {
		4
	} else {
		return 1
	}
	if avail < char_len {
		return 1
	}
	b1 := s[i + 1]
	if (b1 & 0xc0) != 0x80 {
		return 1
	}
	if char_len == 2 {
		return 2
	}
	if (b0 == 0xe0 && b1 < 0xa0) || (b0 == 0xed && b1 >= 0xa0) {
		return 1
	}
	if (s[i + 2] & 0xc0) != 0x80 {
		return 1
	}
	if char_len == 3 {
		return 3
	}
	if (b0 == 0xf0 && b1 < 0x90) || (b0 == 0xf4 && b1 > 0x8f) {
		return 1
	}
	if (s[i + 3] & 0xc0) != 0x80 {
		return 1
	}
	return 4
}

// str_buf_unfilled answers N bytes (one at least) of a block of their own that no one has written
// — a noscan list's capacity, which is not zero-filled — for a text its caller writes whole before
// anything reads it (https://github.com/cx-home/cx-private/issues/2052: a 1 MiB chunk's replace,
// reverse, translate, joined lines, its octets and its image were each zero-filled first, then
// written — 132 ms of reverse-complement's 1,230).
@[inline]
fn str_buf_unfilled(n int) &u8 {
	a := []u8{cap: if n > 0 { n } else { 1 }}
	return unsafe { &u8(a.data) }
}

// str_all_ascii reports whether every byte of `s` is below 0x80, sixty-four bytes a step: the
// words of a block are or-ed and the block's high bits read once
// (https://github.com/cx-home/cx-private/issues/2052: every [$str:length] / [$str:slice] of a
// 1 MiB chunk asked a byte at a time).
@[direct_array_access]
fn str_all_ascii(s string) bool {
	mut i := 0
	unsafe {
		for i + 64 <= s.len {
			mut w := [8]u64{}
			vmemcpy(&w[0], s.str + i, 64)
			if (w[0] | w[1] | w[2] | w[3] | w[4] | w[5] | w[6] | w[7]) & u64(0x8080808080808080) != 0 {
				return false
			}
			i += 64
		}
		for i + 8 <= s.len {
			mut w := u64(0)
			vmemcpy(&w, s.str + i, 8)
			if w & u64(0x8080808080808080) != 0 {
				return false
			}
			i += 8
		}
		for i < s.len {
			if s.str[i] >= 0x80 {
				return false
			}
			i++
		}
	}
	return true
}

// str_reverse_bytes is the bytes of `s` in reverse order in a buffer of their own, eight bytes a
// step (a word read from the end, its bytes swapped, written at the front).
@[direct_array_access]
fn str_reverse_bytes(s string) string {
	n := s.len
	if n == 0 {
		return ''
	}
	unsafe {
		mut buf := str_buf_unfilled(n + 1)
		sp := s.str
		C.cx_str_reverse(buf, sp, usize(n))
		buf[n] = 0
		return buf.vstring_with_len(n)
	}
}

// str_reverse_ascii_no_cr answers S reversed when every byte of it is ASCII and none a CR, none
// otherwise — reversed and asked in one pass (cx_str_reverse7).
fn str_reverse_ascii_no_cr(s string) ?string {
	n := s.len
	if n == 0 {
		return ''
	}
	unsafe {
		mut buf := str_buf_unfilled(n + 1)
		if C.cx_str_reverse7(buf, s.str, usize(n)) != 0 {
			return none
		}
		buf[n] = 0
		g_str_reverse_kernel++
		return buf.vstring_with_len(n)
	}
}

// g_str_join_chunks counts the joins str_join_chunks wrote (a test's).
__global g_str_join_chunks = u64(0)

// str_join_chunks is [$strings:join [$strings:chunks S K] SEP] written in one pass: the chunks of
// an ASCII string not yet walked are the string's bytes K at a time, so the join is those bytes
// with SEP after every K but the last — no piece is made, no list
// (https://github.com/cx-home/cx-private/issues/2052: reverse-complement's lines of 60, 17,476
// pieces a 1 MiB chunk pulled through the iterator, pushed and joined). The sequence is left as it
// was: a later walk pulls its pieces. none = any other member list, which the arm answers.
fn str_join_chunks(a0 cx.Node, sepn cx.Node) ?string {
	if !a0.is_iterator_node() || !sepn.is_scalar_node() || sepn.scalar_kind() == .bytes_type
		|| !sepn.scalar_value().is_string() {
		return none
	}
	it := a0.iterator_node()
	if it.source_kind != .iter_host_pull || it.source_args.len != 3 || it.consumed != 0
		|| it.consumed_inner != 0 || it.memo.len != 0 || it.exhausted || it.err_terminal {
		return none
	}
	if scalar_text_of(it.source_args[0]) != host_pull_str_chunks {
		return none
	}
	s := scalar_text_of(it.source_args[1])
	k := it.source_args[2].scalar_value().int_value()
	sep := scalar_text(sepn, sepn.scalar_value())
	return str_join_pieces(s, k, sep)
}

// str_join_pieces is str_join_chunks' text: the pieces of K bytes of the ASCII text S, in order,
// SEP between them, in one block of its own; none for K under 1, an empty S or a text past the
// int range. A write of joined chunks written in place asks it for a text it owns
// (fused_write_join.v, https://github.com/cx-home/cx-private/issues/2052).
fn str_join_pieces(s string, k i64, sep string) ?string {
	return str_join_pieces_in(s, k, sep, unsafe { nil }, 0)
}

// str_join_pieces_in is str_join_pieces writing the text in the caller's block DST of DCAP bytes
// when the text and its terminating zero fit there (fused_write_join.v).
fn str_join_pieces_in(s string, k i64, sep string, dst &u8, dcap int) ?string {
	if k < 1 || s.len == 0 {
		return none
	}
	pieces := (i64(s.len) + k - 1) / k
	total := i64(s.len) + (pieces - 1) * i64(sep.len)
	if total >= i64(max_i32) {
		return none
	}
	g_str_join_chunks++
	unsafe {
		mut p := if i64(dcap) > total { &u8(voidptr(dst)) } else { str_buf_unfilled(int(total) + 1) }
		mut w := 0
		mut i := 0
		kk := int(if k > i64(s.len) { i64(s.len) } else { k })
		if kk <= 64 {
			// a short piece: sixty-four bytes copied whole (no call a piece), the piece's own
			// kept; what follows it is written next
			for i + kk < s.len && i + 64 <= s.len && w + 64 <= int(total) {
				vmemcpy(p + w, s.str + i, 64)
				w += kk
				if sep.len == 1 {
					p[w] = sep.str[0]
				} else {
					vmemcpy(p + w, sep.str, sep.len)
				}
				w += sep.len
				i += kk
			}
		}
		for i + kk < s.len {
			vmemcpy(p + w, s.str + i, kk)
			w += kk
			vmemcpy(p + w, sep.str, sep.len)
			w += sep.len
			i += kk
		}
		vmemcpy(p + w, s.str + i, s.len - i)
		p[total] = 0
		return tos(p, int(total))
	}
}

@[direct_array_access]
// g_str_idx_builds counts the indexes str_idx_build made (a test's).
__global g_str_idx_builds = u64(0)

// str_idx_note_ascii puts the index of S, known ASCII where it was made, in the table, so its first
// length or slice does not walk it again (https://github.com/cx-home/cx-private/issues/2052:
// reverse-complement's 1 MiB chunks were walked at to-string-utf8, at their first length, and the
// complement at its own). A text under 4 KiB is not noted: it is cheap to walk and would only
// push a long one out of the table.
fn str_idx_note_ascii(s string) {
	if s.len < 4096 {
		return
	}
	ix := &StrIndex{
		s:      s
		nrunes: s.len
		ascii:  true
	}
	slot := str_idx_slot(s)
	g_str_idx_mu.lock()
	g_str_idx[slot] = ix
	g_str_idx_mu.unlock()
}

fn str_idx_build(s string) &StrIndex {
	g_str_idx_builds++
	ascii := str_all_ascii(s)
	if ascii {
		return &StrIndex{
			s:      s
			nrunes: s.len
			ascii:  true
		}
	}
	mut marks := []int{cap: s.len / str_idx_stride + 1}
	mut n := 0
	mut i := 0
	for i < s.len {
		if n % str_idx_stride == 0 {
			marks << i
		}
		i += str_step_len(s, i)
		n++
	}
	return &StrIndex{
		s:      s
		nrunes: n
		ascii:  false
		marks:  marks
	}
}

// str_idx_forget takes S's index out of the table: its block is about to be given back
// (fused_write_join.v), and a text made later at the same address with the same length must not
// read this one's index.
fn str_idx_forget(s string) {
	if g_str_idx.len == 0 {
		return
	}
	slot := str_idx_slot(s)
	g_str_idx_mu.lock()
	hit := g_str_idx[slot]
	if hit != unsafe { nil } && hit.s.len == s.len && voidptr(hit.s.str) == voidptr(s.str) {
		g_str_idx[slot] = unsafe { nil }
	}
	g_str_idx_mu.unlock()
}

@[inline]
fn str_idx_slot(s string) int {
	return int(((unsafe { u64(s.str) } >> 4) ^ u64(s.len)) % u64(str_idx_slots))
}

// str_idx_of answers the index of a long string, from the table or built.
fn str_idx_of(s string) &StrIndex {
	slot := str_idx_slot(s)
	g_str_idx_mu.lock()
	hit := g_str_idx[slot]
	g_str_idx_mu.unlock()
	if hit != unsafe { nil } && hit.s.len == s.len && voidptr(hit.s.str) == voidptr(s.str) {
		return hit
	}
	ix := str_idx_build(s)
	g_str_idx_mu.lock()
	g_str_idx[slot] = ix
	g_str_idx_mu.unlock()
	return ix
}

// byte_of answers the byte offset of 0-based code point `k` (0 <= k <=
// nrunes; nrunes answers the string's byte length).
fn (ix &StrIndex) byte_of(k int) int {
	if ix.ascii {
		return k
	}
	if k >= ix.nrunes {
		return ix.s.len
	}
	mut i := ix.marks[k / str_idx_stride]
	for _ in 0 .. k % str_idx_stride {
		i += str_step_len(ix.s, i)
	}
	return i
}

// str_idx_runes decodes code points [a, b) (0-based) as the rune array would
// hold them: the byte range between two code-point starts decodes, by the
// same stepping, to exactly those code points.
fn (ix &StrIndex) runes_between(a int, b int) []rune {
	return ix.s[ix.byte_of(a)..ix.byte_of(b)].runes()
}

// ── dispatch ────────────────────────────────────────────────────────────────

fn strings_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		// §3.1 Inspection
		'str-length' {
			return strings_stdlib_builtin_arm_str_length(name, args)
		}
		'str-length-bytes' {
			s := s_arg_str(args[0]) or { return none }
			return s_int(i64(s.len))
		}
		'str-is-empty' {
			s := s_arg_str(args[0]) or { return none }
			return s_bool(s.len == 0)
		}
		'str-at' {
			return strings_stdlib_builtin_arm_str_at(name, args)
		}
		'str-slice' {
			return strings_stdlib_builtin_arm_str_slice(name, args)
		}
		'str-reverse' {
			return strings_stdlib_builtin_arm_str_reverse(name, args)
		}
		// §3.1 a character's code point and back (cx-private#1813 §4, GAPS-1)
		'str-code-point' {
			return strings_stdlib_builtin_arm_str_code_point(name, args)
		}
		'str-from-code-point' {
			return strings_stdlib_builtin_arm_str_from_code_point(name, args)
		}
		'str-graphemes' {
			return strings_stdlib_builtin_arm_str_graphemes(name, args)
		}
		'str-chunks' {
			return strings_stdlib_builtin_arm_str_chunks(name, args)
		}
		'str-windows' {
			return strings_stdlib_builtin_arm_str_windows(name, args)
		}
		// §3.2 Search
		'str-contains' {
			s := s_arg_str(args[0]) or { return none }
			needle := s_arg_str(args[1]) or { return none }
			return s_bool(s_contains(s, needle))
		}
		// The find family: 1-based positions, and ABSENCE is the empty
		// sequence — never the `-1` sentinel (RULED: #1177).
		//
		// The sentinel was wrong twice over. `-1` is a legal-looking int
		// that arithmetic and indexing accept in silence, and it had no
		// successor under the origin change: 1-based indexing makes `0`
		// out of range too, so no negative-or-zero value was left that a
		// caller could still tell apart from a position. The absence
		// channel is how every other optional read in CX already answers
		// (#584), and `[$present]` / `[?else]` test it directly.
		'str-find' {
			s := s_arg_str(args[0]) or { return none }
			needle := s_arg_str(args[1]) or { return none }
			return s_find_result(rune_find_from(s, needle, 0))
		}
		'str-find-from' {
			return strings_stdlib_builtin_arm_str_find_from(name, args)
		}
		'str-rfind' {
			s := s_arg_str(args[0]) or { return none }
			needle := s_arg_str(args[1]) or { return none }
			return s_find_result(rune_rfind(s, needle))
		}
		'str-starts-with' {
			s := s_arg_str(args[0]) or { return none }
			prefix := s_arg_str(args[1]) or { return none }
			return s_bool(s.starts_with(prefix))
		}
		'str-strip-prefix' {
			return strings_stdlib_builtin_arm_str_strip_prefix(name, args)
		}
		'str-strip-suffix' {
			s := s_arg_str(args[0]) or { return none }
			suffix := s_arg_str(args[1]) or { return none }
			return s_str(if suffix.len > 0 && s.ends_with(suffix) { s[..s.len - suffix.len] } else { s })
		}
		'str-ends-with' {
			s := s_arg_str(args[0]) or { return none }
			suffix := s_arg_str(args[1]) or { return none }
			return s_bool(s.ends_with(suffix))
		}
		'str-count' {
			s := s_arg_str(args[0]) or { return none }
			needle := s_arg_str(args[1]) or { return none }
			return s_int(i64(rune_count(s, needle)))
		}
		'str-find-all' {
			return strings_stdlib_builtin_arm_str_find_all(name, args)
		}
		// §3.3 Case
		'str-upper' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(unicode_upper(s))
		}
		'str-lower' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(unicode_lower(s))
		}
		'str-title' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(title_case(s))
		}
		'str-capitalize' {
			return strings_stdlib_builtin_arm_str_capitalize(name, args)
		}
		'str-case-fold' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(unicode_case_fold(s))
		}
		'str-swap-case' {
			return strings_stdlib_builtin_arm_str_swap_case(name, args)
		}
		'str-upper-locale', 'str-lower-locale' {
			return strings_stdlib_builtin_arm_str_upper_locale(name, args)
		}
		// §3.4 Trim
		'str-trim' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(trim_ws(s, true, true))
		}
		'str-trim-start' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(trim_ws(s, true, false))
		}
		'str-trim-end' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(trim_ws(s, false, true))
		}
		'str-trim-chars' {
			s := s_arg_str(args[0]) or { return none }
			chars := s_arg_str(args[1]) or { return none }
			return s_str(trim_chars(s, chars, true, true))
		}
		'str-trim-start-chars' {
			s := s_arg_str(args[0]) or { return none }
			chars := s_arg_str(args[1]) or { return none }
			return s_str(trim_chars(s, chars, true, false))
		}
		'str-trim-end-chars' {
			s := s_arg_str(args[0]) or { return none }
			chars := s_arg_str(args[1]) or { return none }
			return s_str(trim_chars(s, chars, false, true))
		}
		// §3.5 Split and join
		'str-split' {
			s := s_arg_str(args[0]) or { return none }
			sep := s_arg_str(args[1]) or { return none }
			return s_seq_str(str_split(s, sep))
		}
		'str-split-limit' {
			return strings_stdlib_builtin_arm_str_split_limit(name, args)
		}
		'str-split-lines' {
			s := s_arg_str(args[0]) or { return none }
			return s_seq_str(str_split_lines(s))
		}
		'str-split-whitespace' {
			s := s_arg_str(args[0]) or { return none }
			return s_seq_str(str_split_whitespace(s))
		}
		'str-join' {
			return strings_stdlib_builtin_arm_str_join(name, args)
		}
		// §3.6 Replace
		'str-replace' {
			return strings_stdlib_builtin_arm_str_replace(name, args)
		}
		'str-translate' {
			return strings_stdlib_builtin_arm_str_translate(name, args)
		}
		'str-replace-first' {
			return strings_stdlib_builtin_arm_str_replace_first(name, args)
		}
		'str-replace-n' {
			return strings_stdlib_builtin_arm_str_replace_n(name, args)
		}
		'str-replace-exactly' {
			return strings_stdlib_builtin_arm_str_replace_exactly(name, args)
		}
		// §3.7 Pad and repeat
		'str-pad-start' {
			return strings_stdlib_builtin_arm_str_pad_start(name, args)
		}
		'str-pad-end' {
			return strings_stdlib_builtin_arm_str_pad_end(name, args)
		}
		'str-center' {
			return strings_stdlib_builtin_arm_str_center(name, args)
		}
		'str-repeat' {
			return strings_stdlib_builtin_arm_str_repeat(name, args)
		}
		// §3.8 Character class predicates. Each walks the string with
		// runes_iterator(), never a decoded copy (cx-core-code#220: a rune
		// array of the whole string, 4 bytes a character, to walk it once).
		'str-is-ascii' {
			return strings_stdlib_builtin_arm_str_is_ascii(name, args)
		}
		'str-is-digit' {
			return strings_stdlib_builtin_arm_str_is_digit(name, args)
		}
		'str-is-alpha' {
			return strings_stdlib_builtin_arm_str_is_alpha(name, args)
		}
		'str-is-alphanumeric' {
			return strings_stdlib_builtin_arm_str_is_alphanumeric(name, args)
		}
		'str-is-whitespace' {
			return strings_stdlib_builtin_arm_str_is_whitespace(name, args)
		}
		'str-is-upper' {
			return strings_stdlib_builtin_arm_str_is_upper(name, args)
		}
		'str-is-lower' {
			return strings_stdlib_builtin_arm_str_is_lower(name, args)
		}
		'str-is-blank' {
			return strings_stdlib_builtin_arm_str_is_blank(name, args)
		}
		// §3.11 Locale-free numeric parsing (#54). Each returns a numeric
		// scalar for a valid input and the absence channel `()` (s_absence) for
		// a non-numeric one — NEVER a silent string passthrough (the unsafe
		// behavior of the `[$cx:parse …]` workaround). For grouping / Unicode
		// digits / alternate decimal separators use cx-stdlib/locale.
		'str-to-number' {
			return strings_stdlib_builtin_arm_str_to_number(name, args)
		}
		'str-to-int' {
			return strings_stdlib_builtin_arm_str_to_int(name, args)
		}
		'str-to-float' {
			return strings_stdlib_builtin_arm_str_to_float(name, args)
		}
		// §3.9 Integer to radix text (cx-private#1818 §14, RULED: GAPS-2).
		'str-to-radix' {
			return strings_stdlib_builtin_arm_str_to_radix(name, args)
		}
		// §3.9 Format / interpolation
		'str-format' {
			template := s_arg_str(args[0]) or { return none }
			return str_format(template, args[1])
		}
		// §3.10 Encoding helpers
		'str-escape-html' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(escape_html(s))
		}
		'str-unescape-html' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(unescape_html(s))
		}
		'str-escape-shell' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(escape_shell(s))
		}
		'str-escape-json' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(escape_json(s))
		}
		'str-escape-regex' {
			s := s_arg_str(args[0]) or { return none }
			return s_str(escape_regex(s))
		}
		else {
			return none
		}
	}
}

// str-length: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_length(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	if s.len >= str_idx_min_len {
		return s_int(i64(str_idx_of(s).nrunes))
	}
	return s_int(i64(s.runes().len))
}

// str-at: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_at(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	i := s_arg_int(args[1]) or { return none }
	if s.len >= str_idx_min_len {
		ix := str_idx_of(s)
		if i < 1 || i > ix.nrunes {
			return s_err('cx-err:CXER2900', 'E_STRINGS_INDEX_OUT_OF_RANGE: at(${i}) out of range for length ${ix.nrunes} — positions are 1-based')
		}
		return s_str(runes_slice_to_string(ix.runes_between(i - 1, i)))
	}
	rs := s.runes()
	// 1-BASED (code.md §D4; RULED: #1177). `at(s, 1)` is the first
	// character and `at(s, 0)` is out of range — the same space as
	// [$nth] / [$substring] / cx-stdlib/array, whose out-of-range
	// diagnostic has always said "positions are 1-based".
	if i < 1 || i > rs.len {
		return s_err('cx-err:CXER2900', 'E_STRINGS_INDEX_OUT_OF_RANGE: at(${i}) out of range for length ${rs.len} — positions are 1-based')
	}
	return s_str(runes_slice_to_string([rs[i - 1]]))
}

// str-slice: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_slice(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	start := s_arg_int(args[1]) or { return none }
	end := s_arg_int(args[2]) or { return none }
	return s_str(str_slice_text(s, start, end))
}

// str-reverse: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_reverse(name string, args []cx.Node) ?cx.Node {
	// reverses extended grapheme CLUSTERS (UAX #29), not code points,
	// so a combining mark stays on its letter: 'Wu\u0308rst' reverses to
	// 'tsru\u0308W' (cx-private#1813 §3, GAPS-1). The segmentation is
	// V's builtin string.graphemes(), the one 'str-graphemes' answers.
	s := s_arg_str(args[0]) or { return none }
	// every ASCII character but CR is its own cluster (UAX #29: only CR LF
	// joins), so the clusters reversed are the bytes reversed (cx-private#1836:
	// reverse-complement) — one pass into one buffer that also tells a CR or a
	// byte past ASCII (cx_str_reverse7; the question was a pass of its own,
	// https://github.com/cx-home/cx-private/issues/2052); then the clusters below
	if rev := str_reverse_ascii_no_cr(s) {
		return s_str(rev)
	}
	mut gs := s.graphemes()
	gs.reverse_in_place()
	return s_str(gs.join(''))
}

// str-code-point: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_code_point(name string, args []cx.Node) ?cx.Node {
	// exactly one code point → its scalar value; zero or two-plus
	// (a decomposed ü is two) refuse CXER2906 as a value.
	s := s_arg_str(args[0]) or { return none }
	rs := s.runes()
	if rs.len != 1 {
		return s_err('cx-err:CXER2906', 'E_STRINGS_NOT_ONE_CODE_POINT: code-point takes a string of exactly one code point, got ${rs.len} — read each with [\$strings:split \$s \'\'] or a cluster with [\$strings:graphemes \$s]')
	}
	return s_int(i64(rs[0]))
}

// str-from-code-point: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_from_code_point(name string, args []cx.Node) ?cx.Node {
	// a Unicode scalar value (0..0x10FFFF, no surrogate) → the
	// one-character string; anything else refuses CXER2907 as a value
	// — the rule a `\u` / `\U` escape obeys (lexicon [L32]).
	n := args[0]
	if n.is_scalar_node() && n.scalar_kind() == .bigint_type {
		return s_err('cx-err:CXER2907', 'E_STRINGS_CODE_POINT_OUT_OF_RANGE: from-code-point: ${cx.scalar_value_str_public(n.scalar_value())} is not a Unicode scalar value (0 to 0x10FFFF, no surrogate 0xD800 to 0xDFFF)')
	}
	cp := s_arg_i64(n) or { return none }
	if cp < 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) {
		return s_err('cx-err:CXER2907', 'E_STRINGS_CODE_POINT_OUT_OF_RANGE: from-code-point: ${cp} is not a Unicode scalar value (0 to 0x10FFFF, no surrogate 0xD800 to 0xDFFF)')
	}
	return s_str(runes_slice_to_string([rune(cp)]))
}

// str-graphemes: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_graphemes(name string, args []cx.Node) ?cx.Node {
	// the extended grapheme clusters (UAX #29) in order, as a sequence
	// of strings; '' has none (cx-private#1813 §3, GAPS-1).
	s := s_arg_str(args[0]) or { return none }
	return s_seq_str(s.graphemes())
}

// str-chunks: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_chunks(name string, args []cx.Node) ?cx.Node {
	// §3.1 the pieces of K code points, in order, the last shorter
	// (cx-private#1836: reverse-complement's 60-letter lines were a
	// regex over 25 MB, 0.19 s of its 0.4). An ASCII string's pieces
	// are pulled one at a time (iter_host_pull, as windows'); any
	// other string's are built once over its runes. K < 1 or an empty
	// string is the empty sequence.
	s := s_arg_str(args[0]) or { return none }
	k := s_arg_int(args[1]) or { return none }
	if k < 1 || s.len == 0 {
		return s_seq_str([]string{})
	}
	if str_all_ascii(s) {
		return cx.mk_iterator_node(cx.IteratorNode{
			source_kind: .iter_host_pull
			source_args: [cx.mk_string(host_pull_str_chunks), args[0], cx.mk_int(i64(k))]
		})
	}
	rs := s.runes()
	mut out := []string{cap: (rs.len + int(k) - 1) / int(k)}
	for i := 0; i < rs.len; i += int(k) {
		end := if i + int(k) < rs.len { i + int(k) } else { rs.len }
		out << rs[i..end].string()
	}
	return s_seq_str(out)
}

// str-windows: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_windows(name string, args []cx.Node) ?cx.Node {
	// §3.1 the windows of K code points, in order, as a sequence of
	// strings (cx-private#1836: k-nucleotide's k-mers — an array of
	// one-character strings cost 44 bytes a letter live, a window an
	// element and a join). An ASCII string's windows are pulled one at
	// a time (iter_host_pull, the window read off the string at the
	// reader's index: O(1) live for a streaming consumer, re-walkable);
	// any other string's are built once over its runes. K < 1 or K
	// past the length is the empty sequence.
	s := s_arg_str(args[0]) or { return none }
	k := s_arg_int(args[1]) or { return none }
	if k < 1 {
		return s_seq_str([]string{})
	}
	if s.is_ascii() {
		if k > s.len {
			return s_seq_str([]string{})
		}
		return cx.mk_iterator_node(cx.IteratorNode{
			source_kind: .iter_host_pull
			source_args: [cx.mk_string(host_pull_str_windows), args[0], cx.mk_int(i64(k))]
		})
	}
	rs := s.runes()
	if k > rs.len {
		return s_seq_str([]string{})
	}
	mut out := []string{cap: rs.len - k + 1}
	for i := 0; i + k <= rs.len; i++ {
		out << rs[i..i + k].string()
	}
	return s_seq_str(out)
}

// str-find-from: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_find_from(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	needle := s_arg_str(args[1]) or { return none }
	from := s_arg_int(args[2]) or { return none }
	// `$from` is a 1-based position in the same space, so
	// find-from(s, needle, 1) searches the whole string. Clamped
	// rather than refused: a caller threading a computed position
	// through gets a search, not an error.
	mut from0 := from - 1
	if from0 < 0 {
		from0 = 0
	}
	return s_find_result(rune_find_from(s, needle, from0))
}

// str-strip-prefix: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_strip_prefix(name string, args []cx.Node) ?cx.Node {
	// cx-core-code#198: one occurrence at the start, else unchanged
	s := s_arg_str(args[0]) or { return none }
	prefix := s_arg_str(args[1]) or { return none }
	return s_str(if prefix.len > 0 && s.starts_with(prefix) { s[prefix.len..] } else { s })
}

// str-find-all: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_find_all(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	needle := s_arg_str(args[1]) or { return none }
	// 1-based positions (RULED: #1177). No occurrences already
	// answered the empty sequence, so only the origin moves here.
	mut ps := rune_find_all(s, needle)
	for k in 0 .. ps.len {
		ps[k] = ps[k] + 1
	}
	return s_seq_int(ps)
}

// str-capitalize: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_capitalize(name string, args []cx.Node) ?cx.Node {
	// The first character as `upper` maps it (so ß → SS), the rest
	// unchanged; '' → '' (strings.md §3.3; cx-private#1809 §9,
	// RULED: GAPS-1).
	// Only the first code point is decoded, and the answer is built once
	// (cx-core-code#223: the whole string was decoded and re-encoded).
	s := s_arg_str(args[0]) or { return none }
	if s.len == 0 {
		return s_str('')
	}
	_, n0 := str_rune_at(s, 0)
	head := unicode_upper(s[..n0])
	mut b := strings.new_builder(head.len + s.len - n0 + 1)
	b.write_string(head)
	unsafe { b.write_ptr(s.str + n0, s.len - n0) }
	b << u8(0)
	return s_str(unsafe { tos(&u8(b.data), b.len - 1) })
}

// str-swap-case: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_swap_case(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	// read in place, the builder's buffer the answer (cx-core-code#223)
	mut b := strings.new_builder(s.len + 16)
	for r in s.runes_iterator() {
		if rune_is_upper(r) {
			b.write_rune(rune_to_lower(r))
		} else if rune_is_lower(r) {
			b.write_rune(rune_to_upper(r))
		} else {
			b.write_rune(r)
		}
	}
	b << u8(0)
	return s_str(unsafe { tos(&u8(b.data), b.len - 1) })
}

// str-upper-locale: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_upper_locale(name string, args []cx.Node) ?cx.Node {
	// strings.md §3.3: these delegate to cx-stdlib/locale — its
	// SpecialCasing language lines (Turkish dotted i, Lithuanian) —
	// and answer what [$locale:upper-locale] / lower-locale answer
	// (cx-private#1871 §6: the locale was ignored).
	s := s_arg_str(args[0]) or { return none }
	if args.len < 2 {
		return none
	}
	return locale_stdlib_builtin(name.replace('str-', 'locale-'), [args[0], args[1]]) or {
		s_str(if name == 'str-upper-locale' { unicode_upper(s) } else { unicode_lower(s) })
	}
}

// str-split-limit: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_split_limit(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	sep := s_arg_str(args[1]) or { return none }
	max := s_arg_int(args[2]) or { return none }
	return s_seq_str(str_split_limit(s, sep, max))
}

// str-join: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_join(name string, args []cx.Node) ?cx.Node {
	// gap-130 (cx-private#1809, RULED: GAPS-1): every scalar member is
	// written as its text — a string as written, an int, decimal,
	// float, bool or atom as `[$concat]` writes it — an err member is
	// the answer, and a member with no text (an element, a map, an
	// array) refuses by position. The member was blanked before, at
	// exit 0, so `(3, 0)` joined to `,`. A lazy iterator is forced as a
	// sequence first (s_join_members, cx-private#1809 §7).
	if cut := str_join_chunks(meta_unwrap(args[0]), args[1]) {
		return s_str(cut)
	}
	sep := s_arg_str(args[1]) or { return none }
	items := s_join_members(meta_unwrap(args[0])) or { return none }
	mut parts := []string{cap: items.len}
	for i, it in items {
		if is_err_node(it) {
			return it
		}
		u := meta_unwrap(it)
		if text := scalar_to_string(u) {
			parts << text
			continue
		}
		return s_err('cx-err:CXER0100', '[\$strings:join] member ${i + 1} is ${s_join_kind(u)}, which has no text to write — render it first ([\$string …])')
	}
	return s_str(parts.join(sep))
}

// str-replace: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_replace(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	from := s_arg_str(args[1]) or { return none }
	to := s_arg_str(args[2]) or { return none }
	return s_str(str_replace_n(s, from, to, -1))
}

// str-translate: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_translate(name string, args []cx.Node) ?cx.Node {
	// §3.6 character translation (cx-private#1813 §7, GAPS-1):
	// `translate $s $from $to` by position, or `translate $s {c: r}`.
	// The bundled [?def] passes its rest parameter as the third
	// argument — a sequence of zero or one $to.
	if args.len < 2 {
		return s_err('cx-err:CXER2908', 'E_STRINGS_TRANSLATE_TABLE_INVALID: translate takes \$s and a table (\$from \$to, or a {char: replacement} map)')
	}
	s := s_arg_str(args[0]) or { return none }
	mut rest := []cx.Node{}
	if args.len >= 3 {
		rest = iterate(args[2])
	}
	return str_translate(s, args[1], rest)
}

// str-replace-first: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_replace_first(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	from := s_arg_str(args[1]) or { return none }
	to := s_arg_str(args[2]) or { return none }
	return s_str(str_replace_n(s, from, to, 1))
}

// str-replace-n: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_replace_n(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	from := s_arg_str(args[1]) or { return none }
	to := s_arg_str(args[2]) or { return none }
	nrep := s_arg_int(args[3]) or { return none }
	return s_str(str_replace_n(s, from, to, nrep))
}

// str-replace-exactly: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_replace_exactly(name string, args []cx.Node) ?cx.Node {
	// Fail-loud surgical replace (#93): `from` MUST occur exactly once,
	// else an err VALUE (CXER2903) — the safety the harness Edit tool
	// gives, so a typo'd / ambiguous target can't silently no-op or
	// over-replace.
	s := s_arg_str(args[0]) or { return none }
	from := s_arg_str(args[1]) or { return none }
	to := s_arg_str(args[2]) or { return none }
	if from == '' {
		return s_err('cx-err:CXER2903', 'E_STRINGS_REPLACE_NOT_UNIQUE: replace-exactly requires a non-empty "from"')
	}
	cnt := rune_find_all(s, from).len
	if cnt != 1 {
		return s_err('cx-err:CXER2903', 'E_STRINGS_REPLACE_NOT_UNIQUE: "from" must occur exactly once, found ${cnt}')
	}
	return s_str(str_replace_n(s, from, to, 1))
}

// str-pad-start: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_pad_start(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	target := s_arg_int(args[1]) or { return none }
	pad := s_arg_str(args[2]) or { return none }
	return s_str(pad_string(s, target, pad, .start))
}

// str-pad-end: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_pad_end(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	target := s_arg_int(args[1]) or { return none }
	pad := s_arg_str(args[2]) or { return none }
	return s_str(pad_string(s, target, pad, .end))
}

// str-center: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_center(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	target := s_arg_int(args[1]) or { return none }
	pad := s_arg_str(args[2]) or { return none }
	return s_str(pad_string(s, target, pad, .center))
}

// str-repeat: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_repeat(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	nrep := s_arg_int(args[1]) or { return none }
	if nrep <= 0 {
		return s_str('')
	}
	return s_str(s.repeat(nrep))
}

// str-is-ascii: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_ascii(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	for r in s.runes_iterator() {
		if r > 0x7f {
			return s_bool(false)
		}
	}
	return s_bool(true)
}

// str-is-digit: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_digit(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	if s.len == 0 {
		return s_bool(false)
	}
	for r in s.runes_iterator() {
		if !is_unicode_digit(r) {
			return s_bool(false)
		}
	}
	return s_bool(true)
}

// str-is-alpha: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_alpha(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	if s.len == 0 {
		return s_bool(false)
	}
	for r in s.runes_iterator() {
		if !is_unicode_alpha(r) {
			return s_bool(false)
		}
	}
	return s_bool(true)
}

// str-is-alphanumeric: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_alphanumeric(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	if s.len == 0 {
		return s_bool(false)
	}
	for r in s.runes_iterator() {
		if !(is_unicode_alpha(r) || is_unicode_digit(r)) {
			return s_bool(false)
		}
	}
	return s_bool(true)
}

// str-is-whitespace: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_whitespace(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	if s.len == 0 {
		return s_bool(false)
	}
	for r in s.runes_iterator() {
		if !is_unicode_ws(r) {
			return s_bool(false)
		}
	}
	return s_bool(true)
}

// str-is-upper: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_upper(name string, args []cx.Node) ?cx.Node {
	// True iff the text holds at least one cased letter and no
	// lower-case one (Python's str.isupper; #1818 §35, gap-254).
	s := s_arg_str(args[0]) or { return none }
	mut cased := false
	for r in s.runes_iterator() {
		if rune_is_lower(r) {
			return s_bool(false)
		}
		if rune_is_upper(r) {
			cased = true
		}
	}
	return s_bool(cased)
}

// str-is-lower: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_lower(name string, args []cx.Node) ?cx.Node {
	s := s_arg_str(args[0]) or { return none }
	mut cased := false
	for r in s.runes_iterator() {
		if rune_is_upper(r) {
			return s_bool(false)
		}
		if rune_is_lower(r) {
			cased = true
		}
	}
	return s_bool(cased)
}

// str-is-blank: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_is_blank(name string, args []cx.Node) ?cx.Node {
	// blank == empty or all-whitespace
	s := s_arg_str(args[0]) or { return none }
	for r in s.runes_iterator() {
		if !is_unicode_ws(r) {
			return s_bool(false)
		}
	}
	return s_bool(true)
}

// str-to-number: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_to_number(name string, args []cx.Node) ?cx.Node {
	// the kind the same numeral reads as in cx source (cx-private#1813
	// §17, GAPS-1): an int for integer syntax ("-5"), a bigint past
	// int64, an exact decimal for a fixed-point fraction ("0.10",
	// ".5"), a float for an exponent form or a trailing dot ("1e3",
	// "5.") — strings_source_num_node.
	s := s_arg_str(args[0]) or { return none }
	t := s.trim_space()
	strings_classify_number(t) or { return s_absence() }
	return strings_source_num_node(t)
}

// str-to-int: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_to_int(name string, args []cx.Node) ?cx.Node {
	// pure-integer syntax only; "3.07" / "1e3" → absence (not integers).
	s := s_arg_str(args[0]) or { return none }
	t := s.trim_space()
	// The optional base (cx-private#1818 §15, RULED: GAPS-2): 2–36, the
	// def's default 10. Any base but 10 reads the radix grammar.
	if args.len > 1 {
		base := s_arg_int(args[1]) or { return none }
		if base < 2 || base > 36 {
			return s_err('cx-err:CXER0100', '[\$strings:to-int] base ${base} is outside 2..36 (E_ARG)')
		}
		if base != 10 {
			return strings_radix_int_node(t, base)
		}
	}
	is_int := strings_classify_number(t) or { return s_absence() }
	if !is_int {
		return s_absence()
	}
	return strings_num_node(t, true)
}

// str-to-float: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_to_float(name string, args []cx.Node) ?cx.Node {
	// any valid numeric syntax, coerced to float ("5" → 5.0).
	s := s_arg_str(args[0]) or { return none }
	t := s.trim_space()
	strings_classify_number(t) or { return s_absence() }
	return strings_num_node(t, false)
}

// str-to-radix: an arm of strings_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn strings_stdlib_builtin_arm_str_to_radix(name string, args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return none
	}
	base := s_arg_int(args[1]) or { return none }
	if base < 2 || base > 36 {
		return s_err('cx-err:CXER0100', '[\$strings:to-radix] base ${base} is outside 2..36 (E_ARG)')
	}
	text := strings_radix_text(args[0], base) or {
		note_operand_fault('strings', 'str-', 'int or bigint', args[0])
		return none
	}
	return s_str(text)
}

// ── title casing (UAX-29-ish word boundaries) ────────────────────────────────

// title_case uppercases the first letter following any non-alphanumeric
// boundary and lowercases the rest. Per spec §3.3 the hyphen is a word
// break (matching Python str.title), so "jean-paul sartre" →
// "Jean-Paul Sartre".
// title_case reads the string at byte offsets — the code point before and
// after an apostrophe read in place — and writes the answer's UTF-8 into one
// buffer that is the answer (cx-core-code#226: a rune array of the string, a
// second of s.len runes, and a string and a rune array per lowercased
// character). A capital sigma's final form reads its neighbours over the
// whole word, so a text holding one keeps the rune-array path.
fn title_case(s string) string {
	if s.contains('Σ') {
		return title_case_runes(s)
	}
	mut b := strings.new_builder(s.len + 16)
	mut at_boundary := true
	mut prev := rune(0)
	mut has_prev := false
	mut i := 0
	for i < s.len {
		r, n := str_rune_at(s, i)
		// UAX #29 WB6/WB7 (REFUTE-1 on the union): an apostrophe between two
		// letters is MidLetter — no word boundary, so "it's" stays one word.
		if (r == `'` || r == `’`) && has_prev && i + n < s.len && is_unicode_alpha(prev) {
			nr, _ := str_rune_at(s, i + n)
			if is_unicode_alpha(nr) {
				b.write_rune(r)
				prev = r
				i += n
				continue
			}
		}
		if !at_boundary && uc_is_mark(r) {
			// a combining mark continues its word (UAX #29 WB4)
			b.write_rune(r)
		} else if is_unicode_alpha(r) || is_unicode_digit(r) || uc_is_cased(r) {
			if at_boundary {
				// the full titlecase mapping (ß → Ss, ﬁ → Fi; cx-private#1871 §5)
				uc_title_into_b(mut b, r)
			} else {
				uc_lower_into_b(mut b, r)
			}
			at_boundary = false
		} else {
			b.write_rune(r)
			at_boundary = true
		}
		prev = r
		has_prev = true
		i += n
	}
	return uc_buf_str(mut b)
}

fn title_case_runes(s string) string {
	mut b := []rune{cap: s.len}
	mut at_boundary := true
	rs := s.runes()
	for i, r in rs {
		// UAX #29 WB6/WB7 (REFUTE-1 on the union): an apostrophe between two
		// letters is MidLetter — no word boundary, so "it's" stays one word.
		if (r == `'` || r == `\u2019`) && i > 0 && i + 1 < rs.len && is_unicode_alpha(rs[i - 1])
			&& is_unicode_alpha(rs[i + 1]) {
			b << r
			continue
		}
		// a combining mark continues its word (UAX #29 WB4)
		if !at_boundary && uc_is_mark(r) {
			b << r
			continue
		}
		// a word character: a letter, a digit, or any cased character (the
		// Other_Lowercase / Other_Uppercase ones: U+0345, Ⅰ, Ⓐ)
		if is_unicode_alpha(r) || is_unicode_digit(r) || uc_is_cased(r) {
			if at_boundary {
				// the full titlecase mapping (ß → Ss, ﬁ → Fi; cx-private#1871 §5)
				uc_title_into(mut b, r)
			} else if r == 0x3a3 {
				b << if uc_final_sigma(rs, i) { rune(0x3c2) } else { rune(0x3c3) }
			} else {
				b << uc_lower(r.str()).runes()
			}
			at_boundary = false
		} else {
			b << r
			at_boundary = true
		}
	}
	return b.string()
}

// ── trim ──────────────────────────────────────────────────────────────────

// str_rune_at decodes the code point that starts at byte i of s and answers
// it with its byte length (1 for a byte that starts no valid sequence, as
// runes_iterator steps) — a read in place, no rune array.
fn str_rune_at(s string, i int) (rune, int) {
	b0 := s[i]
	if b0 < 0x80 {
		return rune(b0), 1
	}
	n := utf8_char_len(b0)
	if n < 2 || i + n > s.len {
		return rune(b0), 1
	}
	mut r := u32(b0) & (u32(0x7f) >> n)
	for k in 1 .. n {
		r = (r << 6) | (u32(s[i + k]) & 0x3f)
	}
	return rune(r), n
}

// str_rune_start_before answers the byte offset of the code point that ends
// at byte hi of s, stepping back over continuation bytes no further than lo.
fn str_rune_start_before(s string, lo int, hi int) int {
	mut st := hi - 1
	for st > lo && s[st] & 0xc0 == 0x80 {
		st--
	}
	return st
}

// trim_ws trims Unicode whitespace from either end, reading only the ends:
// a code point decoded forward at the left, stepped back to at the right, and
// one copy of what is left (cx-core-code#221: it decoded the whole string and
// rebuilt the middle rune by rune). An untrimmed string is answered as is.
fn trim_ws(s string, left bool, right bool) string {
	mut lo := 0
	mut hi := s.len
	if left {
		for lo < hi {
			r, n := str_rune_at(s, lo)
			if !is_unicode_ws(r) {
				break
			}
			lo += n
		}
	}
	if right {
		for hi > lo {
			st := str_rune_start_before(s, lo, hi)
			r, _ := str_rune_at(s, st)
			if !is_unicode_ws(r) {
				break
			}
			hi = st
		}
	}
	if lo == 0 && hi == s.len {
		return s
	}
	return s[lo..hi]
}

// trim_chars is trim_ws over the code points of `chars` (decoded once — the
// set, never the string; cx-core-code#221).
fn trim_chars(s string, chars string, left bool, right bool) string {
	set := chars.runes()
	mut lo := 0
	mut hi := s.len
	if left {
		for lo < hi {
			r, n := str_rune_at(s, lo)
			if !set.contains(r) {
				break
			}
			lo += n
		}
	}
	if right {
		for hi > lo {
			st := str_rune_start_before(s, lo, hi)
			r, _ := str_rune_at(s, st)
			if !set.contains(r) {
				break
			}
			hi = st
		}
	}
	if lo == 0 && hi == s.len {
		return s
	}
	return s[lo..hi]
}

// ── split ────────────────────────────────────────────────────────────────

// str_split — split on each occurrence of sep. Empty sep splits on every
// character (spec §4.1). Empty input → empty sequence (spec §3.5).
fn str_split(s string, sep string) []string {
	// An empty text with a non-empty separator is ONE empty part, one more
	// part than there are separators (Python, JavaScript, Go, Rust; #1818
	// §36, gap-255). With an empty separator it has no characters, so no parts.
	if s.len == 0 {
		return if sep.len == 0 { []string{} } else { [''] }
	}
	if sep.len == 0 {
		if ascii7(s) {
			// an ASCII text's characters are its bytes: each part is the one
			// shared string of that byte (cx-private#1836: k-nucleotide split
			// 1.25M letters, a rune array and a string allocation each)
			mut out := []string{cap: s.len}
			for i in 0 .. s.len {
				out << ascii_one_strs[s[i]]
			}
			return out
		}
		mut out := []string{}
		for r in s.runes() {
			out << runes_slice_to_string([r])
		}
		return out
	}
	return s.split(sep)
}

// ascii_one_strs holds the one-byte string of each ASCII byte, shared by
// every split that answers it (a string is immutable).
const ascii_one_strs = build_ascii_one_strs()

fn build_ascii_one_strs() []string {
	mut t := []string{cap: 128}
	for c in 0 .. 128 {
		t << u8(c).ascii_str()
	}
	return t
}

fn str_split_limit(s string, sep string, max int) []string {
	if s.len == 0 {
		return if sep.len == 0 { []string{} } else { [''] }
	}
	if max <= 0 {
		return [s]
	}
	if sep.len == 0 {
		rs := s.runes()
		mut out := []string{}
		mut i := 0
		for i < rs.len && out.len < max {
			out << runes_slice_to_string([rs[i]])
			i++
		}
		if i < rs.len {
			out << runes_slice_to_string(rs[i..])
		}
		return out
	}
	// at most `max` splits → at most max+1 segments.
	return s.split_nth(sep, max + 1)
}

// str_split_lines — split on \n, \r\n, or \r; drop a single trailing
// empty segment after a final line break (spec §3.5).
fn str_split_lines(s string) []string {
	// a byte scan, each line one copy (cx-private#1836: a rune array and a
	// builder per line before) — for every text, not only ASCII: \r and \n are
	// single bytes in UTF-8 and never occur inside a multi-byte character
	// (cx-core-code#220: a non-ASCII text was still decoded whole and every
	// line rebuilt rune by rune, then copied again)
	mut out := []string{}
	mut start := 0
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == `\r` {
			out << s[start..i]
			i += if i + 1 < s.len && s[i + 1] == `\n` { 2 } else { 1 }
			start = i
		} else if c == `\n` {
			out << s[start..i]
			i++
			start = i
		} else {
			i++
		}
	}
	if start < s.len {
		out << s[start..]
	}
	return out
}

// str_split_whitespace — split on Unicode whitespace; consecutive
// whitespace collapsed; leading/trailing whitespace produces no empty
// segments (spec §3.5).
fn str_split_whitespace(s string) []string {
	// each token is one copy of its bytes, cut where a whitespace code point
	// starts or ends (cx-core-code#221: the string was decoded whole and each
	// token rebuilt rune by rune, then copied again)
	mut out := []string{}
	mut start := -1
	mut i := 0
	for i < s.len {
		r, n := str_rune_at(s, i)
		if is_unicode_ws(r) {
			if start >= 0 {
				out << s[start..i]
				start = -1
			}
		} else if start < 0 {
			start = i
		}
		i += n
	}
	if start >= 0 {
		out << s[start..]
	}
	return out
}

// ── replace ────────────────────────────────────────────────────────────────

// str_replace_n replaces up to `limit` non-overlapping occurrences of
// `from` with `to`. limit < 0 means replace all.
fn str_replace_n(s string, from string, to string, limit int) string {
	return str_replace_n_room(s, from, to, limit, 0)
}

// str_replace_n_room is str_replace_n with its new text's buffer made `room`
// bytes past the subject's length (exec_let_own: a concat written in it).
fn str_replace_n_room(s string, from string, to string, limit int, room int) string {
	if from.len == 0 || limit == 0 || from.len > s.len {
		return s
	}
	last := s.len - from.len
	mut i := str_next_match(s, from, 0, last)
	if i < 0 {
		return s
	}
	mut run := 0
	mut done := 0
	if to.len <= from.len {
		// the answer is no longer than the subject: it is written in one
		// buffer of the subject's length and room, the runs between matches
		// copied whole (cx-examples#249: reverse-complement's newline strip
		// over 254 MB pushed each 60-byte line through a builder)
		buf := str_buf_unfilled(s.len + room + 1)
		mut w := 0
		for i >= 0 {
			unsafe { vmemcpy(buf + w, s.str + run, i - run) }
			w += i - run
			if to.len > 0 {
				unsafe { vmemcpy(buf + w, to.str, to.len) }
				w += to.len
			}
			run = i + from.len
			done++
			if limit >= 0 && done >= limit {
				break
			}
			i = str_next_match(s, from, run, last)
		}
		unsafe {
			vmemcpy(buf + w, s.str + run, s.len - run)
			w += s.len - run
			buf[w] = 0
		}
		return unsafe { tos(buf, w) }
	}
	// runs between matches are copied whole, never a substring per byte
	// (the s[i..i + from.len] probe allocated at every byte: 264 ms for a
	// newline strip over 12 MB, cx-private#1836 reverse-complement)
	mut b := strings.new_builder(s.len + room)
	for i >= 0 {
		unsafe { b.write_ptr(s.str + run, i - run) }
		b.write_string(to)
		run = i + from.len
		done++
		if limit >= 0 && done >= limit {
			break
		}
		i = str_next_match(s, from, run, last)
	}
	unsafe { b.write_ptr(s.str + run, s.len - run) }
	// the builder's buffer is handed over as the string, as str_of_buf does
	// ([?str], cx-private#1836): b.str() memdup'd the whole result again
	// (cx-core-code#218: 480 MB peak over a 254 MB newline strip)
	b << u8(0)
	return unsafe { tos(&u8(b.data), b.len - 1) }
}

// str_next_match answers the offset of the first `from` in s at or after
// `start` and at or before `last` (s.len - from.len), or -1: memchr finds
// each candidate by its first byte, a compare checks the rest.
fn str_next_match(s string, from string, start int, last int) int {
	mut i := start
	for i <= last {
		p := unsafe { C.memchr(s.str + i, int(from.str[0]), usize(last - i + 1)) }
		if isnil(p) {
			return -1
		}
		j := int(u64(p) - u64(s.str))
		if from.len == 1 || unsafe { vmemcmp(s.str + j, from.str, from.len) } == 0 {
			return j
		}
		i = j + 1
	}
	return -1
}

// ── pad ────────────────────────────────────────────────────────────────────

enum PadSide {
	start
	end
	center
}

// pad_string pads s (codepoint width) up to `target` using repetitions
// of `pad`, truncating a multi-char pad to exactly fill (spec §3.7).
fn pad_string(s string, target int, pad string, side PadSide) string {
	// the width is a count of lead bytes and the answer is built once in a
	// buffer of its exact size (cx-core-code#223: s was decoded into a rune
	// array to be counted, and center concatenated twice)
	cur := cp_between(s, 0, s.len)
	if target <= cur || pad.len == 0 {
		return s
	}
	need := target - cur
	left := match side {
		.start { make_pad(pad, need) }
		.end { '' }
		.center { make_pad(pad, need / 2) }
	}
	right := match side {
		.start { '' }
		.end { make_pad(pad, need) }
		.center { make_pad(pad, need - need / 2) }
	}
	mut b := strings.new_builder(left.len + s.len + right.len + 1)
	b.write_string(left)
	b.write_string(s)
	b.write_string(right)
	b << u8(0)
	return unsafe { tos(&u8(b.data), b.len - 1) }
}

// make_pad returns exactly `width` codepoints built from repetitions of
// pad, truncated (spec §3.7 "truncates if pad is multi-char").
fn make_pad(pad string, width int) string {
	pr := pad.runes()
	mut out := []rune{}
	mut i := 0
	for out.len < width {
		out << pr[i % pr.len]
		i++
	}
	return runes_slice_to_string(out)
}

// ── encoding helpers ─────────────────────────────────────────────────────────

// escape_html escapes the five XML/HTML metacharacters (spec §3.10).
fn escape_html(s string) string {
	// the five metacharacters are ASCII, so the bytes between them are copied
	// in runs into a buffer sized exactly by a first count, and that buffer is
	// the answer (cx-core-code#221: the string was decoded whole and written
	// back a rune at a time, then copied)
	mut extra := 0
	for i in 0 .. s.len {
		extra += match s[i] {
			`&` { 4 }
			`<`, `>` { 3 }
			`"` { 5 }
			`'` { 4 }
			else { 0 }
		}
	}
	if extra == 0 {
		return s
	}
	mut b := strings.new_builder(s.len + extra + 1)
	mut run := 0
	for i in 0 .. s.len {
		rep := match s[i] {
			`&` { '&amp;' }
			`<` { '&lt;' }
			`>` { '&gt;' }
			`"` { '&quot;' }
			`'` { '&#39;' }
			else { '' }
		}
		if rep.len > 0 {
			unsafe { b.write_ptr(s.str + run, i - run) }
			b.write_string(rep)
			run = i + 1
		}
	}
	unsafe { b.write_ptr(s.str + run, s.len - run) }
	b << u8(0)
	return unsafe { tos(&u8(b.data), b.len - 1) }
}

// unescape_html decodes numeric entities (&#65; / &#x41;) and a curated
// set of named entities including the spec-called-out ones (&hellip;
// &mdash; &copy; &euro;) plus the five core metacharacters. (The full
// ~2,200-entity WHATWG table ships with libcx in the C reference impl;
// the V evaluator carries the common subset the conformance suite
// exercises.)
fn unescape_html(s string) string {
	// `&` and `;` are ASCII: the scan is over bytes, the text between entities
	// copied in runs (cx-core-code#221). The window is 33 bytes after the `&`
	// where it was 33 code points: an entity is ASCII, so a `;` the code-point
	// window reached and the byte window did not had a non-ASCII byte before
	// it and named no entity either way.
	mut b := strings.new_builder(s.len)
	mut run := 0
	mut i := 0
	for i < s.len {
		if s[i] != `&` {
			i++
			continue
		}
		mut j := i + 1
		mut found := false
		for j < s.len && j < i + 34 {
			if s[j] == `;` {
				found = true
				break
			}
			j++
		}
		if !found {
			i++
			continue
		}
		// the entity's body is read through views into s (a lookup key and a
		// number parse keep neither), and a numeric entity's code point is
		// written straight into the answer: no allocation per entity
		body := unsafe { tos(s.str + i + 1, j - i - 1) }
		mut decoded := ''
		mut cp := -1
		mut ok := true
		if body.len > 1 && body[0] == `#` {
			cp = if body.len > 2 && (body[1] == `x` || body[1] == `X`) {
				hex_to_int(unsafe { tos(s.str + i + 3, j - i - 3) })
			} else {
				dec_to_int(unsafe { tos(s.str + i + 2, j - i - 2) })
			}
			ok = cp >= 0
		} else {
			// the constant table read in place: a missed if-guard read built an
			// error value (cx-core-code#225)
			ents := html_named_entity_map()
			vp := unsafe { &string(ents.value_ptr(body)) }
			if !isnil(vp) {
				decoded = *vp
			} else {
				ok = false
			}
		}
		if ok {
			unsafe { b.write_ptr(s.str + run, i - run) }
			if cp >= 0 {
				b.write_rune(rune(cp))
			} else {
				b.write_string(decoded)
			}
			i = j + 1
			run = i
		} else {
			i++
		}
	}
	if run == 0 {
		return s
	}
	unsafe { b.write_ptr(s.str + run, s.len - run) }
	b << u8(0)
	return unsafe { tos(&u8(b.data), b.len - 1) }
}

fn dec_to_int(s string) int {
	mut n := 0
	if s.len == 0 {
		return -1
	}
	for c in s {
		if c < `0` || c > `9` {
			return -1
		}
		n = n * 10 + int(c - `0`)
	}
	return n
}

fn hex_to_int(s string) int {
	mut n := 0
	if s.len == 0 {
		return -1
	}
	for c in s {
		d := if c >= `0` && c <= `9` {
			int(c - `0`)
		} else if c >= `a` && c <= `f` {
			int(c - `a`) + 10
		} else if c >= `A` && c <= `F` {
			int(c - `A`) + 10
		} else {
			-1
		}
		if d < 0 {
			return -1
		}
		n = n * 16 + d
	}
	return n
}

// html_named_entity_map is unescape-html's named-entity table, a module
// constant (cx-core-code#221: html_named_entities() built the map on every
// call, once per string unescaped).
__global g_html_named_entity_map voidptr

// html_named_entity_map is built on first use and published once (cx-core-code#63): a const map is
// built before main by every program, a built executable's start-up included (cx-private#2068).
fn html_named_entity_map() map[string]string {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_html_named_entity_map) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]string(voidptr(p))) }
	}
	m := &map[string]string{}
	unsafe {
		*m = html_named_entity_map_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_html_named_entity_map) }, voidptr(m))
	return *m
}

fn html_named_entity_map_build() map[string]string {
	return {
		'amp':    '&'
		'lt':     '<'
		'gt':     '>'
		'quot':   '"'
		'apos':   "'"
		'nbsp':   ' '
		'copy':   '©'
		'reg':    '®'
		'trade':  '™'
		'hellip': '…'
		'mdash':  '—'
		'ndash':  '–'
		'euro':   '€'
		'pound':  '£'
		'yen':    '¥'
		'cent':   '¢'
		'sect':   '§'
		'para':   '¶'
		'middot': '·'
		'laquo':  '«'
		'raquo':  '»'
		'deg':    '°'
		'plusmn': '±'
		'times':  '×'
		'divide': '÷'
		'frac12': '½'
		'frac14': '¼'
		'frac34': '¾'
		'bull':   '•'
		'dagger': '†'
		'Dagger': '‡'
		'ldquo':  '“'
		'rdquo':  '”'
		'lsquo':  '‘'
		'rsquo':  '’'
	}
}

fn html_named_entities() map[string]string {
	return html_named_entity_map().clone()
}

// escape_shell — POSIX single-quote shell quoting. Wraps in single
// quotes; embedded single quotes become '\'' (spec §3.10).
fn escape_shell(s string) string {
	mut b := strings.new_builder(s.len + 2)
	b.write_u8(`'`)
	for c in s {
		if c == `'` {
			b.write_string("'\\''")
		} else {
			b.write_u8(c)
		}
	}
	b.write_u8(`'`)
	return b.str()
}

// escape_json — JSON string-body escapes (no surrounding quotes; spec
// §3.10).
fn escape_json(s string) string {
	mut b := strings.new_builder(s.len)
	for c in s {
		match c {
			`"` { b.write_string('\\"') }
			`\\` { b.write_string('\\\\') }
			`\n` { b.write_string('\\n') }
			`\r` { b.write_string('\\r') }
			`\t` { b.write_string('\\t') }
			0x08 { b.write_string('\\b') }
			0x0c { b.write_string('\\f') }
			else {
				if c < 0x20 {
					b.write_string('\\u00')
					b.write_string(byte_hex(c))
				} else {
					b.write_u8(c)
				}
			}
		}
	}
	return b.str()
}

fn byte_hex(c u8) string {
	digits := '0123456789abcdef'
	return '${digits[c >> 4]:c}${digits[c & 0x0f]:c}'
}

// escape_regex — escape characters special to the regex engine so the
// string matches itself literally (spec §3.10).
fn escape_regex(s string) string {
	specials := '.^\$*+?()[]{}|\\'
	mut b := strings.new_builder(s.len)
	for c in s {
		if specials.contains_u8(c) {
			b.write_u8(`\\`)
		}
		b.write_u8(c)
	}
	return b.str()
}

// ── format ────────────────────────────────────────────────────────────────

// str_format performs runtime template substitution per spec §3.9.
// Placeholders: `{}` positional (implicit index), `{N}` positional by
// index, `{name}` named (from a map arg), and after a colon an optional
// spec `[[fill]align][0][width][.precision][type]` (str_format_spec_parse; the fill /
// align / zero / width part is cx-private#1809 §13, the precision and the e / E
// types #1818 §31, RULED: GAPS-1). No
// sign or grouping — `{x:+d}` raises CXER2901. Missing arg →
// CXER2902. `{{` / `}}` are literal braces.
fn str_format(template string, args_node cx.Node) ?cx.Node {
	// Build positional + named lookup from the args node.
	mut positional := []cx.Node{}
	mut named := map[string]cx.Node{}
	if args_node.is_map_node() {
		for e in args_node.map_entries() {
			if !e.is_decl() {
				named[e.key_str()] = e.value
			}
		}
	} else if arr_marker_view(args_node).is_element() {
		args_node_el := arr_marker_view(args_node).element() // cx-examples#249
		if args_node_el.name == '__cx_seq__' || args_node_el.name == '__cx_arr__'
			|| args_node_el.name == '' {
			positional = args_node_el.items.clone()
		}
	}

	rs := template.runes()
	mut b := strings.new_builder(template.len)
	mut i := 0
	mut auto_idx := 0
	for i < rs.len {
		r := rs[i]
		if r == `{` {
			if i + 1 < rs.len && rs[i + 1] == `{` {
				b.write_rune(`{`)
				i += 2
				continue
			}
			// find closing brace
			mut j := i + 1
			for j < rs.len && rs[j] != `}` {
				j++
			}
			if j >= rs.len {
				return s_err('cx-err:CXER2901', 'E_STRINGS_FORMAT_TEMPLATE_INVALID: unterminated placeholder')
			}
			field := runes_slice_to_string(rs[i + 1..j])
			// parse field_name + optional :spec
			mut fname := field
			mut spec_text := ''
			if field.contains(':') {
				parts := field.split_nth(':', 2)
				fname = parts[0]
				spec_text = if parts.len > 1 { parts[1] } else { '' }
			}
			// reject any spec outside [[fill]align][0][width][type]
			spec := str_format_spec_parse(spec_text) or {
				return s_err('cx-err:CXER2901', 'E_STRINGS_FORMAT_TEMPLATE_INVALID: unsupported format spec "${spec_text}"')
			}
			// resolve the arg value
			mut val := cx.mk_null()
			if fname == '' {
				if auto_idx >= positional.len {
					return s_err('cx-err:CXER2902', 'E_STRINGS_FORMAT_ARG_MISSING: positional arg ${auto_idx} missing')
				}
				val = positional[auto_idx]
				auto_idx++
			} else if is_all_digits(fname) {
				idx := dec_to_int(fname)
				if idx < 0 || idx >= positional.len {
					return s_err('cx-err:CXER2902', 'E_STRINGS_FORMAT_ARG_MISSING: positional arg ${fname} missing')
				}
				val = positional[idx]
			} else {
				val = named[fname] or {
					return s_err('cx-err:CXER2902', 'E_STRINGS_FORMAT_ARG_MISSING: named arg "${fname}" missing')
				}
			}
			rendered, errcode := format_value_spec(val, spec)
			if errcode != '' {
				return s_err(errcode, 'E_STRINGS_FORMAT: ${rendered}')
			}
			padded := str_format_pad(rendered, val, spec) or {
				return s_err('cx-err:CXER2903', 'E_STRINGS_FORMAT_TYPE_MISMATCH: the zero flag in {:${spec_text}} requires a number')
			}
			b.write_string(padded)
			i = j + 1
		} else if r == `}` {
			if i + 1 < rs.len && rs[i + 1] == `}` {
				b.write_rune(`}`)
				i += 2
				continue
			}
			return s_err('cx-err:CXER2901', 'E_STRINGS_FORMAT_TEMPLATE_INVALID: unmatched "}"')
		} else {
			b.write_rune(r)
			i++
		}
	}
	return s_str(b.str())
}

// StrFormatSpec is one placeholder's parsed spec (strings.md §3.9):
// `[[fill]align][0][width][type]`. `align` is 0 when none is written (the
// default: a number right-aligned, any other value left-aligned).
struct StrFormatSpec {
mut:
	fill  rune = ` `
	align rune
	zero  bool
	width int
	prec  int = -1 // the digits after "." (#1818 §31); -1 when none is written
	tchar string
}

// str_format_width_max bounds a placeholder's width: a wider spec refuses
// CXER2901 rather than allocate an unbounded pad (strings.md §3.9).
const str_format_width_max = 10000

// str_format_spec_parse reads the text after a placeholder's colon. It
// answers none for any spec outside the grammar — a precision beside a type
// other than f / e / E, a sign,
// grouping, a `{` / `}` fill, a zero flag beside an explicit alignment, a
// width above str_format_width_max, or more than one type char — and the
// caller refuses that CXER2901 as before (cx-private#1809 §13, RULED: GAPS-1).
fn str_format_spec_parse(spec string) ?StrFormatSpec {
	rs := spec.runes()
	mut f := StrFormatSpec{}
	mut i := 0
	if rs.len >= 2 && rs[1] in [`<`, `>`, `^`] {
		if rs[0] == `{` || rs[0] == `}` {
			return none
		}
		f.fill = rs[0]
		f.align = rs[1]
		i = 2
	} else if rs.len >= 1 && rs[0] in [`<`, `>`, `^`] {
		f.align = rs[0]
		i = 1
	}
	// The zero flag is a `0` that a width digit follows (`{:02}`); a lone
	// `0` is the width 0.
	if i + 1 < rs.len && rs[i] == `0` && rs[i + 1] >= `0` && rs[i + 1] <= `9` {
		if f.align != 0 {
			return none
		}
		f.zero = true
		i++
	}
	start := i
	for i < rs.len && rs[i] >= `0` && rs[i] <= `9` {
		i++
	}
	if i > start {
		digits := runes_slice_to_string(rs[start..i]).trim_left('0')
		if digits.len > 5 {
			return none
		}
		w := if digits.len == 0 { 0 } else { digits.int() }
		if w > str_format_width_max {
			return none
		}
		f.width = w
	}
	// A precision — `.` and one or more digits — before the type char
	// (#1818 §31, gap-250): the digits after the point for f, the mantissa
	// digits for e / E. It needs one of those three type chars.
	if i < rs.len && rs[i] == `.` {
		i++
		pstart := i
		for i < rs.len && rs[i] >= `0` && rs[i] <= `9` {
			i++
		}
		if i == pstart {
			return none
		}
		pdigits := runes_slice_to_string(rs[pstart..i]).trim_left('0')
		if pdigits.len > 5 {
			return none
		}
		p := if pdigits.len == 0 { 0 } else { pdigits.int() }
		if p > str_format_width_max {
			return none
		}
		f.prec = p
	}
	if i < rs.len {
		if i + 1 != rs.len {
			return none
		}
		t := runes_slice_to_string([rs[i]])
		if t !in ['d', 'f', 's', 'b', 'o', 'x', 'X', 'e', 'E'] {
			return none
		}
		f.tchar = t
	}
	if f.prec >= 0 && f.tchar !in ['f', 'e', 'E'] {
		return none
	}
	return f
}

// str_format_is_number reports whether a placeholder's value is a number —
// an int, a float, a bigint or a decimal — for the default alignment and
// the zero flag.
fn str_format_is_number(n cx.Node) bool {
	if !n.is_scalar_node() {
		return false
	}
	sn := n.scalar_node()
	if sn.data_type == .bigint_type || sn.data_type == .decimal_type {
		return true
	}
	return match sn.value.kind() {
		.int_kind, .float_kind { true }
		else { false }
	}
}

// str_format_pad widens a rendered placeholder to the spec's width, counted
// in characters (codepoints); a rendering already as wide is unchanged,
// never cut. The zero flag pads a number with `0` after its sign
// (`{:03}` of -5 → `-05`) and answers none for any other value (the caller
// refuses CXER2903). Otherwise `<` / `>` / `^` place the rendering left,
// right or centred (the odd fill character on the right) in `fill`; no
// alignment means right for a number, left for any other value.
fn str_format_pad(rendered string, val cx.Node, spec StrFormatSpec) ?string {
	is_num := str_format_is_number(val)
	if spec.zero {
		if !is_num {
			return none
		}
		if spec.width <= cp_between(rendered, 0, rendered.len) {
			return rendered
		}
		if rendered.starts_with('-') || rendered.starts_with('+') {
			return rendered[..1] + pad_string(rendered[1..], spec.width - 1, '0', .start)
		}
		return pad_string(rendered, spec.width, '0', .start)
	}
	if spec.width == 0 {
		return rendered
	}
	fill := runes_slice_to_string([spec.fill])
	side := match spec.align {
		`<` { PadSide.end }
		`>` { PadSide.start }
		`^` { PadSide.center }
		else { if is_num { PadSide.start } else { PadSide.end } }
	}
	return pad_string(rendered, spec.width, fill, side)
}

fn is_all_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for c in s {
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

// format_value_spec renders one placeholder's value under its spec: the
// precision and exponent forms (#1818 §31, gap-250) — `{:.Nf}`, `{:e}`,
// `{:.Ne}`, `{:.NE}` and `{:f}` with no precision — here, every other type
// char through format_value as before.
fn format_value_spec(n cx.Node, spec StrFormatSpec) (string, string) {
	if spec.tchar !in ['f', 'e', 'E'] {
		return format_value(n, spec.tchar)
	}
	img, special := format_number_image(n) or {
		return '{:${spec.tchar}} requires number', 'cx-err:CXER2903'
	}
	if special != '' {
		if spec.tchar == 'E' {
			return special.to_upper(), ''
		}
		return special, ''
	}
	if spec.tchar == 'f' {
		if spec.prec < 0 {
			return format_fixed_shortest(n, img), ''
		}
		r := cx.cx_exact_div_ctx(img, '1', spec.prec, 'half-even') or { return err.msg(), 'cx-err:CXER2903' }
		return r, ''
	}
	p := if spec.prec < 0 { 6 } else { spec.prec }
	return format_sci(img, p, spec.tchar == 'E'), ''
}

// format_number_image is a number's EXACT base-10 image — an int's digits,
// a decimal's or bigint's image, a finite float's exact binary expansion
// (float_exact_image) — so a precision rounds the value itself, half to
// even, as Python's format rounds it. A non-finite float answers its
// display spelling as `special` ('inf', '-inf', 'nan', Python's).
fn format_number_image(n cx.Node) ?(string, string) {
	v := unwrap_single_item(meta_unwrap(n))
	if !v.is_scalar_node() {
		return none
	}
	sn := v.scalar_node()
	if sn.data_type == .decimal_type || sn.data_type == .bigint_type {
		img := cx.cx_exact_num_image(sn) or { return none }
		return img, ''
	}
	sv := v.scalar_value()
	match sv.kind() {
		.int_kind {
			return sv.int_value().str(), ''
		}
		.float_kind {
			fv := sv.float_value()
			if math.is_nan(fv) {
				return '', 'nan'
			}
			if math.is_inf(fv, 1) {
				return '', 'inf'
			}
			if math.is_inf(fv, -1) {
				return '', '-inf'
			}
			return float_exact_image(fv), ''
		}
		else {
			return none
		}
	}
}

// format_fixed_shortest is `{:f}` with no precision: fixed-point notation of
// the shortest digits that read back as the value (a float's canonical
// image with its exponent laid out positionally: 2.8114567e9 →
// '2811456700.0'), always with a fractional digit; an int or a bigint
// writes N.0, a decimal its own image.
fn format_fixed_shortest(n cx.Node, img string) string {
	v := unwrap_single_item(meta_unwrap(n))
	if v.is_scalar_node() && v.scalar_node().data_type != .decimal_type
		&& v.scalar_node().data_type != .bigint_type && v.scalar_value().kind() == .float_kind {
		canon := cx.cx_format_float(v.scalar_value().float_value())
		neg := canon.starts_with('-')
		body := if neg { canon[1..] } else { canon }
		mant := body.all_before('e')
		e10 := body.all_after('e').int()
		ip := mant.all_before('.')
		fp := if mant.contains('.') { mant.all_after('.') } else { '' }
		mut digits := ip + fp
		mut point := ip.len + e10
		if point <= 0 {
			digits = '0'.repeat(-point + 1) + digits
			point = 1
		}
		for digits.len < point {
			digits += '0'
		}
		mut whole := digits[..point].trim_left('0')
		if whole == '' {
			whole = '0'
		}
		mut frac := digits[point..].trim_right('0')
		if frac == '' {
			frac = '0'
		}
		out := whole + '.' + frac
		return if neg { '-' + out } else { out }
	}
	if img.contains('.') {
		return img
	}
	return img + '.0'
}

// format_sci is `{:e}` / `{:.Ne}`: one digit, the point, `p` digits, then
// `e`, the exponent's sign and at least two exponent digits — Python's
// spelling, e.g. 1.2044e+24 — the mantissa rounded half to even from the
// exact image; `upper` writes `E`.
fn format_sci(img string, p int, upper bool) string {
	neg := img.starts_with('-')
	a := if neg { img[1..] } else { img }
	ip := a.all_before('.').trim_left('0')
	fp := if a.contains('.') { a.all_after('.') } else { '' }
	echar := if upper { 'E' } else { 'e' }
	if ip == '' && fp.trim_left('0') == '' {
		m := if p > 0 { '0.' + '0'.repeat(p) } else { '0' }
		return '${m}${echar}+00'
	}
	mut e10 := 0
	if ip != '' {
		e10 = ip.len - 1
	} else {
		e10 = -(fp.len - fp.trim_left('0').len + 1)
	}
	mut m := format_shift(a, -e10)
	mut r := cx.cx_exact_div_ctx(m, '1', p, 'half-even') or { '0' }
	if r.all_before('.').len > 1 {
		e10++
		m = format_shift(a, -e10)
		r = cx.cx_exact_div_ctx(m, '1', p, 'half-even') or { '0' }
	}
	esign := if e10 < 0 { '-' } else { '+' }
	mut ed := math.abs(e10).str()
	if ed.len < 2 {
		ed = '0' + ed
	}
	sign := if neg { '-' } else { '' }
	return '${sign}${r}${echar}${esign}${ed}'
}

// format_shift multiplies a non-negative exact image by 10^k, exactly.
fn format_shift(a string, k int) string {
	if k >= 0 {
		return cx.cx_exact_mul(a, '1' + '0'.repeat(k))
	}
	return cx.cx_exact_div(a, '1' + '0'.repeat(-k)) or { a }
}

// format_value renders a single CX scalar according to the optional type
// char. Returns (rendered, errcode); errcode is '' on success or a CXER
// code on type/value incompatibility. No type char → default rendering.
fn format_value(n cx.Node, tchar string) (string, string) {
	if n.is_scalar_node() {
		// The radix type chars (cx-private#1818 §14, RULED: GAPS-2): `b`, `o`,
		// `x`, `X` write an int OR a bigint in base 2, 8 or 16 — a negative as
		// `-` then the magnitude's digits, Python's format — exact at any width.
		if tchar in ['b', 'o', 'x', 'X'] {
			base := match tchar {
				'b' { 2 }
				'o' { 8 }
				else { 16 }
			}
			text := strings_radix_text(n, base) or {
				return '{:${tchar}} requires an int or a bigint', 'cx-err:CXER2903'
			}
			rendered := if tchar == 'X' { text.to_upper() } else { text }
			return rendered, ''
		}
		v := n.scalar_value()
		match tchar {
			'', 's' {
				return scalar_plain(v), ''
			}
			'd' {
				match v.kind() {
					.int_kind { return v.int_value().str(), '' }
					.float_kind { return i64(v.float_value()).str(), '' }
					else { return '{:d} requires int', 'cx-err:CXER2903' }
				}
			}
			'f' {
				match v.kind() {
					.int_kind { return f64(v.int_value()).str(), '' }
					.float_kind { return v.float_value().str(), '' }
					else { return '{:f} requires number', 'cx-err:CXER2903' }
				}
			}
			else {
				return 'unsupported type char', 'cx-err:CXER2901'
			}
		}
	}
	return 'non-scalar arg', 'cx-err:CXER2903'
}

fn scalar_plain(v cx.ScalarValue) string {
	match v.kind() {
		.string_kind { return v.string_value() }
		.int_kind { return v.int_value().str() }
		.float_kind { return cx.cx_format_float(v.float_value()) }
		.bool_kind { return v.bool_value().str() }
		.null_kind { return 'null' }
	}
}

// strings_integer_value answers an int or bigint scalar as a big.Integer —
// the one reading the radix writers share — and none for any other value (a
// float, a decimal, a string, a bool, a non-scalar).
fn strings_integer_value(n cx.Node) ?big.Integer {
	if !n.is_scalar_node() {
		return none
	}
	sn := n.scalar_node()
	if sn.data_type == .bigint_type {
		if !sn.value.is_string() {
			return none
		}
		x := big.integer_from_string(sn.value.string_value()) or { return none }
		return x
	}
	if sn.value.kind() == .int_kind {
		return big.integer_from_i64(sn.value.int_value())
	}
	return none
}

// strings_radix_text writes an int or bigint in `base` (2–36): lowercase
// digits, no prefix, a negative as `-` then the magnitude's digits (Python's
// format and numpy.base_repr), `0` for zero — exact at any width, the int64
// minimum included (cx-private#1818 §14, RULED: GAPS-2). None for any other
// value; the caller refuses it.
fn strings_radix_text(n cx.Node, base int) ?string {
	x := strings_integer_value(n)?
	return x.radix_str(u32(base))
}

// s_find_result renders a search outcome from the internal 0-based
// rune-scan result: a hit becomes its 1-BASED position, and the
// not-found sentinel becomes the ABSENCE CHANNEL — the empty sequence
// (RULED: #1177, code.md §9.0).
//
// The two conversions live together on purpose. They are one decision:
// once positions are 1-based, `-1` and `0` are BOTH outside the legal
// range, so a sentinel has nowhere left to stand that a caller could
// still distinguish from a position by looking at it.
fn s_find_result(pos0 int) cx.Node {
	if pos0 < 0 {
		return s_absence()
	}
	return s_int(i64(pos0 + 1))
}

// str_ascii_no_cr reports whether every byte of `s` is ASCII and none is CR —
// the strings whose grapheme clusters are their bytes. Eight bytes per step:
// a word with no byte of 0x80 or more has a CR byte exactly when the word
// xor CR repeated has a zero byte (no borrow crosses a byte below 0x80).
@[direct_array_access]
fn str_ascii_no_cr(s string) bool {
	mut i := 0
	unsafe {
		for i + 8 <= s.len {
			mut w := u64(0)
			vmemcpy(&w, s.str + i, 8)
			if w & u64(0x8080808080808080) != 0 {
				return false
			}
			x := w ^ u64(0x0d0d0d0d0d0d0d0d)
			if (x - u64(0x0101010101010101)) & ~x & u64(0x8080808080808080) != 0 {
				return false
			}
			i += 8
		}
	}
	for i < s.len {
		c := s[i]
		if c >= 0x80 || c == `\r` {
			return false
		}
		i++
	}
	return true
}

// ascii7 answers whether every byte of s is below 0x80 — each byte its own
// code point. V's string.is_ascii answers PRINTABLE ASCII (a newline or a
// tab is "not ascii" there), which sent a multi-line subject down the
// code-point paths (cx-private#1836: reverse-complement's sections walked
// 25 MB byte by byte per regex match cursor). Eight bytes per step.
@[direct_array_access]
fn ascii7(s string) bool {
	mut i := 0
	unsafe {
		for i + 8 <= s.len {
			mut w := u64(0)
			vmemcpy(&w, s.str + i, 8)
			if w & u64(0x8080808080808080) != 0 {
				return false
			}
			i += 8
		}
	}
	for i < s.len {
		if s[i] >= 0x80 {
			return false
		}
		i++
	}
	return true
}

// str_slice_text answers [$str:slice S START END]: 1-based, INCLUSIVE of both endpoints (code.md
// §D4/§D5; RULED: #1177) — `slice(s, 1, 3)` is the first three characters — by code point. Was
// Python-style half-open, which disagreed with [$substring] on BOTH axes at once. Bounds clamp
// rather than raise (D20): an empty-direction or out-of-range range answers ''. The builtin and the
// fused slice kernel (fused_slice.v, cx-core-code#163 lever 10) both answer through it.
// str_bytes_ascii reports whether every byte of `s` is below 0x80.
@[inline]
fn str_bytes_ascii(s string) bool {
	for i in 0 .. s.len {
		if unsafe { s.str[i] } >= 0x80 {
			return false
		}
	}
	return true
}

// g_str_slice_view counts the slices str_slice_text answered in their subject's place (a test's).
__global g_str_slice_view = u64(0)

// str_slice_view_ok: a slice of N bytes that runs to the end of an ASCII text of LEN bytes is
// answered where its bytes are when it is long (4 KiB or more) and at least half the text — a short
// tail is copied so that it does not keep the whole text alive. A string is never written once
// made, so the share is safe; the collector keeps the subject while a pointer into it lives.
fn str_slice_view_ok(len int, n int) bool {
	return n >= 4096 && i64(n) * 2 >= i64(len)
}

fn str_slice_text(s string, start0 int, end0 int) string {
	mut start := start0
	mut end := end0
	// a short ASCII text (cx-core-code#272, TPC-H q22's [$str:slice $c.c_phone 1 2] on every
	// customer): its code points are its bytes, so the slice is the bytes between — no rune array
	if s.len < str_idx_min_len && str_bytes_ascii(s) {
		if start < 1 {
			start = 1
		}
		if end > s.len {
			end = s.len
		}
		if start > s.len || end < start {
			return ''
		}
		return s[start - 1..end]
	}
	if s.len >= str_idx_min_len {
		ix := str_idx_of(s)
		if start < 1 {
			start = 1
		}
		if end > ix.nrunes {
			end = ix.nrunes
		}
		if start > ix.nrunes || end < start {
			return ''
		}
		if ix.ascii {
			if end == s.len && str_slice_view_ok(s.len, end - start + 1) {
				// a long suffix: the subject's own bytes from START on, its end and its
				// terminating zero the subject's (cx-private#2052: reverse-complement's lines of a
				// 1 MiB chunk were copied out of the chunk's complement only to be joined)
				g_str_slice_view++
				if start == 1 {
					return s
				}
				return unsafe { tos(s.str + start - 1, end - start + 1) }
			}
			return s[start - 1..end]
		}
		return runes_slice_to_string(ix.runes_between(start - 1, end))
	}
	rs := s.runes()
	n := rs.len
	if start < 1 {
		start = 1
	}
	if end > n {
		end = n
	}
	if start > n || end < start {
		return ''
	}
	return runes_slice_to_string(rs[start - 1..end])
}
