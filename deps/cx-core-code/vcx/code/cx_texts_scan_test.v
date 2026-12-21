module code

import cx

// cx_texts_scan_test.v — https://github.com/cx-home/cx-core-code/issues/457:
// the connector checks every call's act for six needles. The cheapest cx form
// was one [$string] of the act and six [$str-contains] on it (0.25 M
// instructions for a 200-row act on the release build), and the act's shape
// check `[= [$count $a/*] [$count $a/row]]` cost 0.19 M and 25 KB more.
// [$cx:texts-contain-any] and [$cx:children-named] answer both in one walk
// each, with no string built (stdlib_cx_scan.v).
//
// a — counts: for the issue's 200-row act with no hit, the two natives
//     together allocate at most 1 KB, and on an optimized build (-prod) take
//     at most a sixth of the string forms' instructions (the bar, 0.05 M
//     against 0.25 M + 0.19 M, is read on the release cx).
// b — equality: for each of the six needles at the first, middle and last
//     row, the native answers what the string form answers.
// c — the spec's two departures from the string form: a needle that spans
//     two texts is not found (each value is matched on its own), and a needle
//     in an attribute value is found (the string form never reads one).
//
// RED on 31850b5ba: neither name is a callable.

const ts_needles = '("://", "handle:", "handle:orders/db-url", "\\r", "\\n", "\\u0000")'

// ts_act: the issue's act of n rows; row k's id carries `extra` after its
// number (k = 0: no row does)
fn ts_act(n int, k int, extra string) string {
	return '[do \'orders-61/add-orders\' [?splice [?for [in \$i [\$range 1 ${n}]] [yield [row [id [?if [= \$i ${k}] [then [\$concat "o-" [\$string \$i] ${extra}]] [else [\$concat "o-" [\$string \$i]]]]] [at \'2026-09-13T09:00:00Z\']]]]]]'
}

// ts_attr reads `name=<digits>` off a perf-count answer (-1: none)
fn ts_attr(out string, name string) i64 {
	i := out.index('${name}=') or { return -1 }
	j := i + name.len + 1
	mut k := j
	for k < out.len && out[k] >= `0` && out[k] <= `9` {
		k++
	}
	if k == j {
		return -1
	}
	return out[j..k].i64()
}

fn ts_run(prog string) string {
	caps_set_all()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space()
}

const ts_string_form = '[?let [= \$x [\$string \$act]] [or [\$str-contains \$x "://"] [or [\$str-contains \$x "handle:"] [or [\$str-contains \$x "handle:orders/db-url"] [or [\$str-contains \$x "\\r"] [or [\$str-contains \$x "\\n"] [\$str-contains \$x "\\u0000"]]]]]]]'

const ts_string_shape = '[= [\$count \$act/*] [\$count \$act/row]]'

const ts_native = '[\$cx:texts-contain-any \$act ${ts_needles}]'

const ts_native_shape = '[\$cx:children-named \$act "row"]'

fn test_a_the_scan_and_the_shape_allocate_nothing_and_cost_a_sixth() {
	act := ts_act(200, 0, '""')
	prog := "[?lib 'cx-stdlib/perf']\n[?let [= \$act ${act}]
  [= \$w1 ${ts_string_form}] [= \$w2 ${ts_native}] [= \$w3 ${ts_string_shape}] [= \$w4 ${ts_native_shape}]
  [out [s [\$perf:count [?fn () ${ts_string_form}]]] [ss [\$perf:count [?fn () ${ts_string_shape}]]]
       [n [\$perf:count [?fn () ${ts_native}]]] [ns [\$perf:count [?fn () ${ts_native_shape}]]]
       [w \$w1 \$w2 \$w3 \$w4]]]"
	out := ts_run(prog)
	eprintln('[457 a] ${out}')
	assert !out.contains('err'), out
	parts := out.split('[ss ')
	assert parts.len == 2, out
	s := ts_attr(parts[0], 'instructions')
	sb := ts_attr(parts[0], 'bytes')
	rest := parts[1]
	n_at := rest.index('[n ') or { panic(out) }
	ns_at := rest.index('[ns ') or { panic(out) }
	ss := ts_attr(rest[..n_at], 'instructions')
	ssb := ts_attr(rest[..n_at], 'bytes')
	n := ts_attr(rest[n_at..ns_at], 'instructions')
	nb := ts_attr(rest[n_at..ns_at], 'bytes')
	ns := ts_attr(rest[ns_at..], 'instructions')
	nsb := ts_attr(rest[ns_at..], 'bytes')
	eprintln('[457 a] string form ${s} instr ${sb} B + shape ${ss} instr ${ssb} B; natives ${n} instr ${nb} B + ${ns} instr ${nsb} B')
	// the answers: no hit, every child a row
	assert rest.contains('[w false false true true]'), out
	assert nb >= 0 && nsb >= 0, out
	assert nb + nsb <= 1024, 'natives allocate ${nb} + ${nsb} B (bar 1 KB)'
	// instructions are held on an optimized build only: at -O0 the walk's
	// own loop is unoptimized V while the string form's copies and scans are
	// libc's (memcpy / memchr), so a debug build's ratio says nothing
	$if prod {
		if s > 0 && n > 0 {
			assert (n + ns) * 6 <= s + ss, 'natives ${n} + ${ns} instructions against the string forms ${s} + ${ss}'
		}
	}
}

fn test_b_each_needle_at_each_row_answers_as_the_string_form() {
	extras := ['"x://y"', '"handle:k"', '"handle:orders/db-url"', '"a\\rb"', '"a\\nb"', '"a\\u0000b"']
	for extra in extras {
		for k in [1, 100, 200] {
			act := ts_act(200, k, extra)
			prog := '[?let [= \$act ${act}] [out ${ts_string_form} ${ts_native}]]'
			out := ts_run(prog)
			assert out == '[out true true]', 'needle ${extra} in row ${k}: ${out}'
		}
	}
	// and with none anywhere, both answer false
	out := ts_run('[?let [= \$act ${ts_act(200, 0, '""')}] [out ${ts_string_form} ${ts_native}]]')
	assert out == '[out false false]', out
}

fn test_c_a_needle_across_two_texts_is_not_found_and_one_in_an_attribute_is() {
	// row 1's id ends `o-1`, its at starts `2026`: the string form reads
	// `o-12026-…` and finds `12026`; each value on its own holds no `12026`
	act := ts_act(3, 0, '""')
	out :=
		ts_run('[?let [= \$act ${act}] [out [\$str-contains [\$string \$act] "12026"] [\$cx:texts-contain-any \$act "12026"]]]')
	assert out == '[out true false]', out
	// a needle in an attribute value: the string form never reads it
	out2 :=
		ts_run('[?let [= \$act [do [row url=\'https://h/x\' [id "o-1"]]]] [out [\$str-contains [\$string \$act] "://"] [\$cx:texts-contain-any \$act ("://")]]]')
	assert out2 == '[out false true]', out2
	// an empty needle is in every text, as [\$str-contains] answers
	out3 :=
		ts_run('[out [\$cx:texts-contain-any [do] ""] [\$cx:texts-contain-any [do [a "x"]] ("q", "")]]')
	assert out3 == '[out true true]', out3
	// the shape: a child element of another name answers false; a leading
	// scalar is not a child element
	out4 :=
		ts_run('[out [\$cx:children-named [do \'p\' [row] [row]] "row"] [\$cx:children-named [do [row] [col]] "row"] [\$cx:children-named [do] "row"]]')
	assert out4 == '[out true false true]', out4
	// a needle that is not a string is refused
	out5 := ts_run('[out [\$cx:texts-contain-any [do] (1)]]')
	assert out5.contains('CXER0100'), out5
}

// d — the word-at-a-time test: every needle at every offset of texts of 1 to
//     40 bytes (ASCII and UTF-8 filler, the needle's own first byte nearby),
//     against string.contains
fn test_d_every_offset_of_every_length_answers_as_contains() {
	needles6 := ['://', 'handle:', 'handle:orders/db-url', '\r', '\n', '\u0000']
	mut nds := []cx.Node{}
	for x in needles6 {
		nds << cx.mk_string(x)
	}
	seq := cx.mk_sequence_node(cx.SequenceNode{ items: nds })
	for filler in ['a', 'é', 'h', ':', '/', '\t'] {
		for l in 1 .. 41 {
			base := filler.repeat(l)
			// no needle: the answer is contains' over the whole set
			want0 := needles6.any(base.contains(it))
			got0 := cx_mod_texts_contain_any([cx.mk_string(base), seq])
			assert got0.bool_value() == want0, 'filler ${filler} len ${l}'
			for nd in needles6 {
				for at in 0 .. base.len + 1 {
					t := base[..at] + nd + base[at..]
					got := cx_mod_texts_contain_any([
						cx.mk_element(cx.Element{
							name:  'row'
							items: [cx.mk_string(t)]
						}),
						seq,
					])
					assert got.bool_value(), 'needle ${nd.bytes()} at ${at} of ${filler} x ${l}'
				}
			}
		}
	}
}

// e — more first bytes than the word test holds (five of 0x20 and above):
//     the byte loop alone, the same answers
fn test_e_a_needle_set_past_the_word_test_reads_byte_by_byte() {
	needles := ['ab', 'cd', 'ef', 'gh', 'ij', 'kl']
	mut nds := []cx.Node{}
	for x in needles {
		nds << cx.mk_string(x)
	}
	seq := cx.mk_sequence_node(cx.SequenceNode{ items: nds })
	for l in 0 .. 30 {
		base := 'xyz'.repeat(l)
		assert !cx_mod_texts_contain_any([cx.mk_string(base), seq]).bool_value()
		for nd in needles {
			for at in 0 .. base.len + 1 {
				t := base[..at] + nd + base[at..]
				assert cx_mod_texts_contain_any([cx.mk_string(t), seq]).bool_value(), '${nd} at ${at} of ${l}'
			}
		}
	}
}

// f — the frame stack: forty levels of elements (past its sixteen frames), a
//     needle at the deepest level, or in a sibling read after the deep walk
//     returns, is found; with none, false
fn test_f_a_needle_forty_levels_down_or_after_them_is_found() {
	nd := cx.mk_string('://')
	for depth in [1, 15, 16, 17, 40] {
		for where in ['none', 'deep', 'after'] {
			mut n := cx.mk_element(cx.Element{
				name:  'leaf'
				items: [cx.mk_string(if where == 'deep' { 'x://y' } else { 'xy' })]
			})
			for _ in 0 .. depth {
				n = cx.mk_element(cx.Element{
					name:  'e'
					items: [cx.mk_string('a'), n, cx.mk_string('b')]
				})
			}
			top := cx.mk_element(cx.Element{
				name:  'do'
				items: [n, cx.mk_string(if where == 'after' { 'p://q' } else { 'pq' })]
			})
			got := cx_mod_texts_contain_any([top, nd]).bool_value()
			assert got == (where != 'none'), '${where} at depth ${depth}'
		}
	}
}

// g — a short text (sixteen bytes or fewer) is tested as one sixteen-byte
//     load that stays inside the 4 KB page its first byte is in: a text that
//     starts in a page's last fifteen bytes is loaded ending at its own last
//     byte. Each start in a page's last 24 bytes, each length 1-16, a needle
//     or none.
fn test_g_a_short_text_at_the_end_of_a_page_answers_as_contains() {
	needles6 := ['://', 'handle:', 'handle:orders/db-url', '\r', '\n', '\u0000']
	mut nds := []cx.Node{}
	for x in needles6 {
		nds << cx.mk_string(x)
	}
	seq := cx.mk_sequence_node(cx.SequenceNode{ items: nds })
	buf := unsafe { malloc(3 * 4096) }
	page := unsafe { &u8((u64(buf) + 4095) & ~u64(4095)) } // a page start inside buf
	for cut in ['', '\n', '\r', '\u0000', '://', ':/', 'h', 'x'] {
		for l in 1 .. 17 {
			for start in 4096 - 24 .. 4096 {
				mut t := 'zzzzzzzzzzzzzzzz'[..l]
				if cut.len > 0 && cut.len <= l {
					t = 'zzzzzzzzzzzzzzzz'[..l - cut.len] + cut
				}
				unsafe {
					C.memset(page + start - 16, `y`, 48)
					C.memcpy(page + start, t.str, t.len)
				}
				s := unsafe { tos(page + start, t.len) }
				want := needles6.any(s.contains(it))
				got := cx_mod_texts_contain_any([
					cx.mk_element(cx.Element{
						name:  'row'
						items: [cx.mk_string(s)]
					}),
					seq,
				])
				assert got.bool_value() == want, 'text ${t.bytes()} at page offset ${start}'
				got2 := cx_mod_texts_contain_any([cx.mk_string(s), seq])
				assert got2.bool_value() == want, 'bare text ${t.bytes()} at page offset ${start}'
			}
		}
	}
	unsafe { free(buf) }
}

// h — children-named compares a name once per distinct string: children whose
//     names are separate copies of NAME, and one that differs last
fn test_h_children_named_reads_copied_names_and_a_last_odd_one() {
	mut kids := []cx.Node{}
	for i in 0 .. 50 {
		kids << cx.mk_element(cx.Element{
			name: 'ro' + 'w'.repeat(1 + i % 1)
		})
	}
	ok := cx_mod_children_named([cx.mk_element(cx.Element{ name: 'act', items: kids }),
		cx.mk_string('row')])
	assert ok.bool_value()
	kids << cx.mk_element(cx.Element{
		name: 'rox'
	})
	bad := cx_mod_children_named([cx.mk_element(cx.Element{ name: 'act', items: kids }),
		cx.mk_string('row')])
	assert !bad.bool_value()
}

// i — needle sets drawn from a small alphabet (each needle is tested on its
//     rarest byte, not always its first): every text of a pseudo-random run
//     answers as contains over the set, as a bare string and as a leaf element
fn test_i_random_needle_sets_answer_as_contains() {
	alpha := 'a/:h\n-T0é'.bytes()
	mut seed := u64(457)
	for round in 0 .. 400 {
		mut needles := []string{}
		mut nds := []cx.Node{}
		k := 1 + int(seed % 6)
		for _ in 0 .. k {
			seed = seed * 6364136223846793005 + 1442695040888963407
			l := 1 + int((seed >> 33) % 4)
			mut b := []u8{}
			for _ in 0 .. l {
				seed = seed * 6364136223846793005 + 1442695040888963407
				b << alpha[int((seed >> 33) % u64(alpha.len))]
			}
			needles << b.bytestr()
			nds << cx.mk_string(b.bytestr())
		}
		seq := cx.mk_sequence_node(cx.SequenceNode{ items: nds })
		for _ in 0 .. 20 {
			seed = seed * 6364136223846793005 + 1442695040888963407
			l := int((seed >> 33) % 30)
			mut b := []u8{}
			for _ in 0 .. l {
				seed = seed * 6364136223846793005 + 1442695040888963407
				b << alpha[int((seed >> 33) % u64(alpha.len))]
			}
			t := b.bytestr()
			want := needles.any(t.contains(it))
			got := cx_mod_texts_contain_any([cx.mk_string(t), seq])
			assert got.bool_value() == want, 'round ${round} needles ${needles} text ${t}'
			got2 := cx_mod_texts_contain_any([
				cx.mk_element(cx.Element{
					name:  'row'
					items: [cx.mk_element(cx.Element{
						name:  'at'
						items: [cx.mk_string(t)]
					})]
				}),
				seq,
			])
			assert got2.bool_value() == want, 'element: round ${round} needles ${needles} text ${t}'
		}
	}
}
