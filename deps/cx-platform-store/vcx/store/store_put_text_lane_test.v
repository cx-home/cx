module store

import code { caps_set_all, is_err_value }
import cx
import cxstore
import os

// store.md put-doc-text (cx-platform-store#25): the lane that takes a text's
// address and strict-canonical bytes from its one parse (store_put_text_lane)
// answers exactly what the text lane answers — the key is `cx hash` of the
// text, the canonical bytes are cx_text_canonical's — and the object graph it
// builds from that parse has the root the text lane's parse of the canonical
// bytes builds. A text outside the lane (a comment, a prolog, a map, a
// datetime, a namespace, two elements, two documents) takes the text lane.

const ptl_lane = [
	'[row id="1" [customer "c1"] [total "37.01"] [status "open"] [updated_at "2026-10-25T00:00:00Z"]]',
	'[row id="2" [customer "c9972"] [total "74.2"] [status "paid"] [updated_at "2026-10-25T00:00:00Z"]]',
	'[a]',
	"[f [g 'single quoted'] [h \"tab\\there\"] [i \"quote \\\" inside\"]]",
	'[p n=-3 [q 1] [q 2] [q "3"] [r [s [t deep]]]]',
	'[u "é ü ✓" [v "line\\nbreak"]]',
	'[w "  padded  " [x ""]]',
]

const ptl_text = [
	'[; a comment ]\n[d [x "keep"] [; another ] [y 2]]',
	'[d   [m {b: 2, a: 1, c: [3, 1, 2]}]  ]',
	'[e at=2026-10-25T00:00:00.000Z n=1.50 [t "a b"]]',
	'[n:x xmlns:n="urn:n" [n:y 1]]',
	'[a] [b]',
	'[a]\n---\n[b]',
]

fn ptl_open(tag string) (cx.Node, string) {
	root := os.join_path(os.temp_dir(), 'cx_ptl_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	h := store_stdlib_builtin_inner('store-open', [store_str('file://${root}/st')]) or { panic(err) }
	assert !is_err_value(h), '${h}'
	return h, root
}

fn test_the_lane_answers_the_text_lanes_key_and_canonical_bytes() {
	for t in ptl_lane {
		parsed := cx.parse(t) or { panic('${t}: ${err}') }
		canonical, hash := store_put_text_lane(parsed)
		assert hash != '', '${t}: outside the lane'
		assert hash == cx.cx_text_hash(t) or { '' }, '${t}: lane key ${hash}'
		assert canonical == cx.cx_text_canonical(t) or { '' }, '${t}: lane bytes ${canonical}'
		// the lane leaves the parse as it stands: a second pass answers the same
		_, again := store_put_text_lane(parsed)
		assert again == hash
	}
	for t in ptl_text {
		parsed := cx.parse(t) or { continue }
		_, hash := store_put_text_lane(parsed)
		assert hash == '', '${t}: in the lane'
	}
}

fn test_a_lane_put_builds_the_text_lanes_object_graph() {
	caps_set_all()
	h, root := ptl_open('g')
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms, _, ok := store_get_open(h)
	assert ok
	for t in ptl_lane {
		want := cx.cx_text_hash(t) or { panic(err) }
		k := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(t)]) or { panic(err) }
		assert !is_err_value(k), '${t}: ${k}'
		assert k.string_value() == want, '${t}: key ${k.string_value()}, cx hash ${want}'
		mut sink := cxstore.ObjectSink{}
		canonical := cx.cx_text_canonical(t) or { panic(err) }
		text_root := cxstore.store_document(mut sink, cx.parse(canonical) or { panic(err) },
			cxstore.default_fanout)
		got_root := store_root(ms, want) or { panic('${t}: no root') }
		assert got_root == text_root, '${t}: the lane built another graph'
		got := store_stdlib_builtin_inner('store-get-doc-text', [h, store_str(want)]) or { panic(err) }
		assert cx.cx_text_hash(got.string_value()) or { '' } == want, '${t}: the stored text ${got.string_value()} is another document'
	}
	store_stdlib_builtin_inner('store-close', [h]) or {}
	// replayed from disk, every key reads back the same document
	h2 := store_stdlib_builtin_inner('store-open', [store_str('file://${root}/st')]) or { panic(err) }
	assert !is_err_value(h2), '${h2}'
	for t in ptl_lane {
		want := cx.cx_text_hash(t) or { panic(err) }
		got := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(want)]) or { panic(err) }
		assert got.is_string(), '${t}: after the replay ${got}'
		assert cx.cx_text_hash(got.string_value()) or { '' } == want, '${t}: after the replay ${got.string_value()}'
	}
	store_stdlib_builtin_inner('store-close', [h2]) or {}
}

fn test_a_text_outside_the_lane_keys_as_before() {
	caps_set_all()
	h, root := ptl_open('t')
	defer {
		os.rmdir_all(root) or {}
	}
	for t in ptl_text {
		// the text lane refuses a text the reader or the canonical form refuses
		refused := if _ := cx.parse(t) { (cx.cx_text_canonical(t) or { '' }) == '' } else { true }
		k := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(t)]) or { panic(err) }
		assert is_err_value(k) == refused, '${t}: ${k}'
		if refused {
			continue
		}
		want := cx.cx_text_hash(t) or { panic(err) }
		assert k.string_value() == want, '${t}: key ${k.string_value()}, cx hash ${want}'
	}
	store_stdlib_builtin_inner('store-close', [h]) or {}
}
