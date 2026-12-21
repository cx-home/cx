module store

// journal_run_hashdoc_151_test.v — cx-platform-store#151 piece P16 jrn-hashdoc (design-store151i,
// PIECES 14:41 ET 12-09). Row A's laned append-all spent ~11 % of its eval thread (pjrn-p3l's
// PROFILE 12-09, cx785) in cx.NodeHashScratch.hash_doc under a stripped caller: it is
// jrn_run_payload_node, reached once an event because the direct writer (journal_run_pay.v, P11)
// refused Row A's record — its `[name 'Account x']` and `[email 'u@example.test']` items are
// quoted text (a space, an `@`), outside the writer's plain-run class. So every event was walked
// and hashed a second way: the node lane's emit + scalar SHA-256.
//   (1) red/green: an append-all of 200 Row A records (as the program builds them, and as parsed)
//       on mem:// and file:// makes at most ONE node-lane doc hash (the writer's first-answer
//       check a batch); per append 0. Before the fix: 200.
//   (2) the bytes do not move: every quoted-text payload the writer now answers is the node
//       lane's text and address byte for byte (quotes, both quotes, escapes, controls, typed-list
//       runs, attribute-like, comment-like, sigil-led, non-ASCII).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn jhd_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jhd_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

// Row A's record (rowab.cx.in) as the program builds it: identity and id a string, the two
// literal items quoted strings
fn jhd_row_event(i int, built bool) cx.Node {
	id := 'r-${i}'
	if !built {
		return (cx.parse("[delta op=:create identity=${id} [record [id ${id}] [name 'Account x'] [email 'u@example.test']]]") or {
			panic('parse')
		}).elements[0]
	}
	return jhd_el('delta', [cx.Attribute{
		name:      'op'
		value:     cx.sv_of('create')
		has_dtype: true
		dtype:     .atom_type
	}, cx.Attribute{
		name:  'identity'
		value: cx.sv_of(id)
	}], [
		jhd_el('record', [], [jhd_el('id', [], [cx.mk_string(id)]),
			jhd_el('name', [], [cx.mk_string('Account x')]),
			jhd_el('email', [], [cx.mk_string('u@example.test')])]),
	])
}

fn jhd_page(j cx.Node, p int, built bool) {
	mut evs := []cx.Node{}
	for k in 0 .. 200 {
		evs << jhd_row_event(p * 200 + k, built)
	}
	at := [cx.mk_entry('stream', cx.mk_string('t/x')), cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${p}')
	}
	assert !is_err_value(r), 'append-all ${p}: ${render_canonical(r)}'
}

fn test_row_a_laned_append_all_makes_no_doc_hash_an_append_151() {
	g_jrn_run_lane = true
	dir := os.join_path(os.temp_dir(), 'jhd151-${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	for url in ['mem://jhd151', 'file://${dir}'] {
		j := jhd_open(url)
		for built in [true, false] {
			for p in 0 .. 3 {
				before := g_jrn_run_hashdoc_n
				jhd_page(j, p + if built { 0 } else { 3 }, built)
				n := g_jrn_run_hashdoc_n - before
				println('P16 ${url.all_before(':')} built=${built} page ${p}: ${n} node-lane doc hashes for 200 appends')
				assert n <= 1, '${url} built=${built} page ${p}: ${n} doc hashes for 200 laned appends (want <= 1: the batch\'s one check)'
			}
		}
	}
}

// every quoted-text item the writer answers is the node lane's text and address
fn test_quoted_text_payloads_are_the_node_lanes_bytes_151() {
	vals := ['Account x', 'u@example.test', "it's", 'say "hi"', 'both \' and "', 'a\\b', 'a\\nb',
		'end\\', 'tab\there', 'line\nbreak', 'ctl\x01x', ' lead', 'trail ', 'two  sp', 'a=b',
		'x=1 y', '#c', 'a #c', 'x # y', '1 2', '1 x', 'true false', '2026-12-09 x', '[x]', 'a]b',
		'a&b', 'a,b', ':atom x', '+tls', '-debug', '*a', '@r', '$h', '{a}', 'x {a}', '(1, 2)', '()',
		'(x)', 'é x', 'naïve café', '日本 語', '', 'x', 'true', '007', '1.5', 'a b c d e', "'q'",
		'"dq"', 'x\'', '\'x', 'mid\'q"x']
	mut wrote := 0
	for v in vals {
		for it in [cx.mk_string(v), cx.mk_text(v)] {
			ev := jhd_el('r', [cx.Attribute{
				name:  'id'
				value: cx.sv_of('r-1')
			}], [jhd_el('n', [], [it]), jhd_el('id', [], [cx.mk_string('r-1')])])
			mut w := jrn_pay_batch()
			t, a := w.pay(ev) or { continue }
			wrote++
			nt, na := jrn_run_payload_node(ev) or {
				assert false, 'the writer answered where the node lane refuses: ${v}'
				continue
			}
			assert t == nt, 'text moved for ${v}:\n${t}\n-- node lane --\n${nt}'
			assert a == na, 'address moved for ${v}'
		}
	}
	println('P16 quoted text: ${wrote} payloads written, each the node lane\'s bytes')
	assert wrote >= 60
}
