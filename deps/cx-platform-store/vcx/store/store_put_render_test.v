// store_put_render_test.v — cx-platform-store#29: a put's node lane is decided
// in one pass (store_node_lane), and a node in it keeps the strict-canonical
// bytes its address was taken of as its text, not rendered again. Wherever the
// lane answers, the text is cx_text_canonical of render_canonical's image, byte
// for byte — the text put-doc-text keeps for the same document — and the
// address is the text lane's, cx_text_hash(render_canonical(n)) (store.md §4:
// the store-key is the SHA-256 of the document's strict-canonical bytes) — for
// the fields-shaped row (`[row id= [customer 'c-1'] [total '0.01'] …]`, string
// scalar children, as a program builds it), for strings that look like other
// types, and over every element of the store's conformance corpus. An element
// carrying an anchor, merge, id, data type or table stays outside the lane
// (store_meta_plain).
module store

import code { render_canonical }
import cx
import os

fn spr_row(id string, fields [][]string) cx.Node {
	mut kids := []cx.Node{}
	for f in fields {
		kids << cx.mk_element(cx.Element{
			name:  f[0]
			items: [cx.mk_string(f[1])]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'row'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(id)
		}]
		items: kids
	})
}

// spr_check — the lane's answer for `n` against the text lane; whether it answered
fn spr_check(n cx.Node) bool {
	want_text := render_canonical(n)
	node, h, text := store_node_lane(n)
	if h == '' {
		return false
	}
	assert render_canonical(node) == want_text, 'the lane tree renders differently: ${render_canonical(node)} vs ${want_text}'
	want := cx.cx_text_hash(want_text) or {
		assert false, 'the lane answered where the text lane refuses: ${want_text}'
		return true
	}
	assert h == want, 'address differs for ${want_text}: ${h} vs ${want}'
	want_canon := cx.cx_text_canonical(want_text) or { '' }
	assert text == want_canon, 'the lane text differs: ${text} vs ${want_canon}'
	return true
}

fn test_the_fields_row_takes_the_lane_with_the_text_lanes_text_and_address() {
	row := spr_row('o-1', [['customer', 'c-1'], ['total', '0.01'], ['status', 'paid'],
		['updated_at', '2026-10-25T00:00:00Z']])
	assert spr_check(row), 'the fields-shaped row is outside the node lane'
	assert render_canonical(row).contains('[total '), render_canonical(row)
	// strings that read as other types keep the text lane's address
	odd := ['0.01', '1', '-2', '3.5e3', 'true', 'false', 'null', '2026-10-25T00:00:00Z',
		'2026-10-25', '08:00:00', 'P1D', ':kw', '$hole', '@ref', '#id', 'sha2-256:1c28',
		"it's", 'say "hi"', 'a b', 'ünïcödé ✓', '[x]', '{a: 1}', '(a, b)']
	mut answered := 0
	for s in odd {
		if spr_check(spr_row('o-2', [['v', s], ['w', 'x']])) {
			answered++
		}
	}
	assert answered > 0, 'the lane answered none of the odd strings'
	// the lane's tree is the caller's row itself, its string scalar fields as
	// they were built: no textual copy (an element, an items array and a text
	// node per field) is made on the put path (cx-platform-store#29)
	lane_node, _, _ := store_node_lane(row)
	for f in lane_node.element().items {
		assert f.element().items[0].kind() == .scalar_node, 'the lane copied a field: ${render_canonical(f)}'
	}
	// and the textual copy hashes and reads as the row does
	t := store_node_textual(row) or { panic('no textual copy of the fields row') }
	_, th, ttext := store_node_lane(t)
	_, rh, rtext := store_node_lane(row)
	assert th == rh && ttext == rtext, 'the row and its textual copy differ: ${rh} vs ${th}'
	println('store_put_render: the lane answered ${answered} of ${odd.len} odd strings')
	// a string with outer white space is outside the class (store_text_exact),
	// and the text lane takes it
	_, h, _ := store_node_lane(spr_row('o-3', [['v', ' padded ']]))
	assert h == ''
}

fn test_metadata_keeps_an_element_out_of_the_lane() {
	for k in ['anchor', 'merge', 'id', 'data_type'] {
		mut e := cx.Element{
			name:  'row'
			items: [cx.mk_element(cx.Element{
				name:  'v'
				items: [cx.mk_text('x')]
			})]
		}
		match k {
			'anchor' { e.set_anchor('a1') }
			'merge' { e.set_merge('a1') }
			'id' { e.set_id('r-1') }
			else { e.set_data_type('user') }
		}
		n := cx.mk_element(e)
		assert !store_meta_plain(n.element()), k
		_, h, _ := store_node_lane(n)
		assert h == '', '${k}: an element with metadata took the node lane'
	}
	plain := cx.mk_element(cx.Element{
		name: 'row'
	})
	assert store_meta_plain(plain.element())
}

fn spr_walk(n cx.Node, mut out []cx.Node) {
	if n.is_element() {
		out << n
		for it in n.element().items {
			spr_walk(it, mut out)
		}
	}
}

fn test_the_lane_is_the_text_lane_over_the_store_corpus() {
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len > 0, 'no corpus under ${dir}'
	mut nodes := 0
	mut answered := 0
	for f in files {
		src := os.read_file(f) or { continue }
		d := cx.parse(src) or { continue }
		mut els := []cx.Node{}
		for top in d.elements {
			spr_walk(top, mut els)
		}
		for n in els {
			nodes++
			if spr_check(n) {
				answered++
			}
		}
	}
	assert nodes > 1000, 'the corpus walk found ${nodes} elements'
	assert answered > 500, 'the lane answered ${answered} of ${nodes} corpus elements'
	println('store_put_render: the lane answered ${answered} of ${nodes} corpus elements')
}
