module store

// journal_publish_atom_item_55_test.v — cx-platform-connector#55 piece P7 F1, fix 2 (design-connector55c
// re-plan 4 issuecomment-7867442933). With fix 1 (journal_run_oversize_55_test.v) a 4 MB bare
// `$fabric:publish` on the daemon read 92.8 -> 35.6 ms (box-p-pc55p14-t3); 67 % of what was left
// was ONE put prep that still rendered the event, parsed the text back and hashed it
// (cx_text_hash_doc), because the published event is `[do :cx.orders [order k='1' '<text>']]` and
// the node lane's class (store_render_exact_in) refused its atom scalar item `:cx.orders`. An
// atom is in the class as an attribute already (cx-core-data#101: `op=:create`); as an item the
// strict-canonical emitter writes it as the data reader reads it back, and cx_node_hash_doc refuses
// any spelling its passes would write — so an atom item joins the class.
//   (1) red/green: an append of a parsed `[do :cx.orders [order k='1' '<100 KiB>']]` (the daemon's
//       shape) on mem:// makes no text-lane prep; before the fix: one a publish.
//   (2) the bytes do not move: for every atom-item shape below the node lane's address and text are
//       the text lane's (render_canonical, then cx_text_hash) byte for byte, or the lane refuses it.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import strings
import cxstore

fn jpa_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jpa_parse(src string) cx.Node {
	return (cx.parse(src) or { panic('parse ${src}') }).elements[0]
}

fn jpa_append(j cx.Node, ev cx.Node) {
	at := [cx.mk_entry('stream', cx.mk_string('t/x')), cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('fabric:publish'))]
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(at)]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
}

fn test_publish_shape_with_an_atom_item_takes_the_node_lane_55() {
	g_jrn_run_lane = true
	j := jpa_open('mem://jpa55')
	body := strings.repeat(`x`, 100 * 1024)
	jpa_append(j, jpa_parse("[do :cx.orders [order k='0' '${body}']]"))
	for i in 1 .. 4 {
		ev := jpa_parse("[do :cx.orders [order k='${i}' '${body}']]")
		t0 := g_store_prep_text_n
		p0 := g_store_prep_doc_n
		jpa_append(j, ev)
		text := g_store_prep_text_n - t0
		preps := g_store_prep_doc_n - p0
		println('F1b publish-shaped append ${i}: ${preps} put preps, ${text} through the text lane')
		assert preps == 1
		assert text == 0, 'a [do :cx.orders [order …]] publish was prepped through the text lane (${text}): render, parse and hash of the whole event'
	}
}

fn test_atom_items_hash_as_their_text_55() {
	shapes := ['[do :cx.orders [order k=\'1\' xxxx]]', '[do :a]', '[a :b :c]', '[a :b x]', '[a x :b]',
		'[a :b [c :d]]', '[do :cx.orders [order k=1 [n 5]]]', '[a :b-c.d_e]', '[a :b 1 true]',
		'[a k=:v :w]', '[do :x.y.z [e]]', '[a :b \'two words\']', '[a [b :c] [d :e]]']
	mut laned := 0
	for src in shapes {
		n := jpa_parse(src)
		_, h, lt := store_node_lane(n)
		canon := render_canonical(n)
		th := cx.cx_text_hash(canon) or { panic('text hash ${src}') }
		println('F1b shape ${src}: lane=${h != ''} canon=${canon.trim_space()}')
		if h == '' {
			continue
		}
		laned++
		assert h == th, '${src}: node lane address ${h} != text lane ${th}'
		lh := cx.cx_text_hash(lt) or { panic('lane text hash ${src}') }
		assert lh == th, '${src}: the node lane text hashes to ${lh}, the rendering to ${th}'
		parsed := cx.parse(canon) or { panic('${canon}: ${err}') }
		mut s1 := cxstore.ObjectSink{}
		mut s2 := cxstore.ObjectSink{}
		assert cxstore.store_document(mut s1, cx.Document{ elements: [n] }, cxstore.default_fanout) == cxstore.store_document(mut s2, parsed, cxstore.default_fanout), '${src}: object graph root differs'
	}
	assert laned >= 8, 'only ${laned} of ${shapes.len} atom-item shapes took the node lane'
}
