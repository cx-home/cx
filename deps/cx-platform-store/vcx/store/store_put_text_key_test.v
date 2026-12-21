module store

import code { caps_set_all, is_err_value }
import cx
import os

// store.md put-doc-text (cx-platform-store#25): a document's key is the
// address of its text's strict-canonical form — `cx hash` of the text — and
// the text the store answers for that key is the same document (its own
// address is the key). A text and its canonical form are one document: the
// second put answers the first's key. Each text below differs
// from its canonical form (map order, comments, spacing, a datetime's
// spelling, quoting, several items).

const ptk_texts = [
	'[row id="1" [customer "c1"] [total "37.01"] [status "open"] [updated_at "2026-10-25T00:00:00Z"]]',
	'[d   [m {b: 2, a: 1, c: [3, 1, 2]}]  ]',
	'[; a comment ]\n[d [x "keep"] [; another ] [y 2]]',
	'[e at=2026-10-25T00:00:00.000Z n=1.50 [t "a b"]]',
	"[f [g 'single quoted'] [h \"tab\\there\"]]",
	'[n:x xmlns:n="urn:n" [n:y 1]]',
]

fn test_a_put_doc_text_key_is_the_address_of_its_canonical_form() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_ptk_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin_inner('store-open', [store_str('file://${root}/st')]) or { panic(err) }
	assert !is_err_value(h), '${h}'
	for t in ptk_texts {
		want := cx.cx_text_hash(t) or { panic('${t}: ${err}') }
		canonical := cx.cx_text_canonical(t) or { panic(err) }
		assert cx.cx_text_hash(canonical) or { '' } == want
		k := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(t)]) or { panic(err) }
		assert !is_err_value(k), '${t}: ${k}'
		assert k.string_value() == want, '${t}: key ${k.string_value()}, cx hash ${want}'
		got := store_stdlib_builtin_inner('store-get-doc-text', [h, store_str(want)]) or { panic(err) }
		assert cx.cx_text_hash(got.string_value()) or { '' } == want, '${t}: the stored text ${got.string_value()} is another document'
		again := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(canonical)]) or { panic(err) }
		assert again.string_value() == want, '${t}: its canonical form is the same document'
	}
	store_stdlib_builtin_inner('store-close', [h]) or {}
}
