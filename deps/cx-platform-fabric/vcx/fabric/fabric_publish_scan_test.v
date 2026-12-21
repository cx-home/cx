@[has_globals]
module fabric

import cx
import code { render_canonical, xsp_decode_at, xsp_frame_octets }

// https://github.com/cx-home/cx-platform-connector/issues/55 F1, the 1 KB publish part: a served
// publish's request text was parsed whole on its reader (fs_pre_parse -> cx.parse, ~3.3 us of a
// 1 KB row's daemon time on box-p, L1's b1 sample). A publish of one plain shape is read by a
// scan of its text that builds the node the parser builds; anything else is parsed as before.
// The scan is held to the parser here: for every request it takes, the same node (its ast-bin
// octets) and the same rendering.

fn psn_pre(text string) FsPre {
	raw := xsp_frame_octets(1, 9, '', false, false, text.bytes()) or { panic(err) }
	node := xsp_decode_at(raw, 0)
	assert node.is_element()
	return fs_pre_parse(*node.element())
}

// psn_same — the reader's request node for `text` is the parser's; true when it was not parsed
fn psn_same(text string) bool {
	before := g_fs_pre_parses
	p := psn_pre(text)
	scanned := g_fs_pre_parses == before
	want := cx.parse(text) or {
		assert !p.ok, 'the reader takes what the parser refuses: ${text}'
		return scanned
	}
	assert p.done && p.ok, text
	assert p.doc.elements.len == want.elements.len, text
	for i in 0 .. want.elements.len {
		assert render_canonical(p.doc.elements[i]) == render_canonical(want.elements[i]), text
		pb := cx.codec_emit_bytes_node('ast', p.doc.elements[i]) or { panic(err) }
		wb := cx.codec_emit_bytes_node('ast', want.elements[i]) or { panic(err) }
		assert pb == wb, 'not the node the parser builds: ${text}'
	}
	return scanned
}

fn test_a_1kb_publish_is_read_with_no_parse() {
	for body in ['x'.repeat(1024), "'${'x'.repeat(1024)}'", "'${'order line '.repeat(93)}'"] {
		text := "[publish stream=w [event [do :cx.orders [order k='1' ${body}]]]]"
		assert psn_same(text), 'parsed: the 1 KB publish of L1 b1'
	}
	// the request as the client writes it (fab_publish_verb, rendered)
	ev := cx.parse("[do :cx.orders [order k='1' '${'x'.repeat(1024)}']]") or { panic(err) }
	req := render_canonical(fab_publish_verb('pc55p14b1A1b', ev.elements[0], cx.mk_null()))
	assert psn_same(req), 'parsed: ${req[..60]}'
	assert psn_same("[publish stream='pc55p14b1A1b' [event [do :cx.orders [order k='17' 'abc']]]]")
}

fn test_the_scan_answers_what_the_parser_answers() {
	mut took := 0
	corpus := [
		'[publish stream=w [event [m]]]',
		'[publish stream=AbC-1_x [event [m]]]',
		'[publish stream=True [event [m]]]',
		'[publish stream=NaN [event [m]]]',
		'[publish stream=Inf [event [m]]]',
		'[publish stream=e5 [event [m]]]',
		"[publish stream=w [event [m 'a' [n]]]]",
		"[publish stream=w [event [m [n] 'a']]]",
		"[publish stream=w [event [m :x 'a']]]",
		'[publish stream=w [event [m :x xx]]]',
		"[publish stream=w [event [m k='1' 'a b']]]",
		"[publish stream=w [event [m a='1' b='x y' c='']]]",
		"[publish stream=w [event [m a='true' b='null' c='1.5' d='-1' e='2026-01-02']]]",
		"[publish stream=w [event [m 'one' 'two']]]",
		"[publish stream=w [event [m [n 'a'] [o]]]]",
		'[publish stream=w [event [do :a.b-c [m]]]]',
		'[publish stream=w [event [do :a :b]]]',
		"[publish stream=w [event [m :true]]]",
		"[publish stream=w [event [m '']]]",
		"[publish stream=w [event [m ' lead' 'trail ']]]",
		"[publish stream=w [event [m-1 x2='a' y-z='b' [p_q 'c']]]]",
		"[publish stream=a:b [event [m]]]",
		"[publish stream='a b' [event [m]]]",
		"[publish stream='1' [event [m]]]",
		'[publish stream=true [event [m]]]',
		'[publish stream=12 [event [m]]]',
		"[publish stream=w [event [m 'it''s']]]",
		"[publish stream=w [event [m a='it''s']]]",
		'[publish stream=w [event [m "dq"]]]',
		"[publish stream=w [event [m 'a\\\\b']]]",
		"[publish stream=w [event [m '\$x']]]",
		"[publish stream=w [event [m 'a & b' '{c}' '<d>' 'e@f' 'g:h' '[i]']]]",
		"[publish stream=w [event [m 'naïve']]]",
		'[publish stream=w [event [m hello]]]',
		"[publish stream=w [event [order k='1' ${'x'.repeat(1024)}]]]",
		'[publish stream=w [event [m x]]]',
		'[publish stream=w [event [m Abc-d_9]]]',
		'[publish stream=w [event [m true]]]',
		'[publish stream=w [event [m inf]]]',
		'[publish stream=w [event [m e5]]]',
		'[publish stream=w [event [m xx [n]]]]',
		'[publish stream=w [event [m [n] xx]]]',
		'[publish stream=w [event [m a b]]]',
		'[publish stream=w [event [m a=1]]]',
		'[publish stream=w [event [m a=x]]]',
		"[publish stream=w [event [m 'a' b='c']]]",
		'[publish stream=w [event [M]]]',
		'[publish stream=w [event [m  [n]]]]',
		'[publish stream=w [event [m]]]\n',
		' [publish stream=w [event [m]]]',
		'[publish stream=w [event [m]] [attribution [expect-pos 3]]]',
		'[publish stream=w [event [m]] ]',
		'[publish stream=w [event [m 5]]]',
		'[publish stream=w [event [m {a: 1}]]]',
		'[publish stream=w [event [a.b]]]',
		'[publish stream=w [event [m :a:b]]]',
		'[publish stream=w [event [m :Ab]]]',
		'[publish stream=w [event [m :1]]]',
		'[publish stream=w [event [m :a.]]]',
		'[publish stream=w [event [m :]]]',
		'[publish-batch stream=w [event [m]]]',
		'[publish stream=w [event [m]]',
		'[publish stream=w [event [m]]]]',
		'[publish stream=w]',
		"[publish stream=w [event [a [b [c [d [e [f [g [h [i [j 'deep']]]]]]]]]]]]",
	]
	for text in corpus {
		if psn_same(text) {
			took++
		}
	}
	eprintln('scan: ${took} of ${corpus.len} read with no parse')
	assert took >= 12
}
