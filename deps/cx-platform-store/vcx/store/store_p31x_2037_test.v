module store

import arrow
import code { render_canonical }
import cx
import crypto.sha256

// store_p31x_2037_test.v — cx-private#2037 P31X: the 1-writer append's CPU.
// S1: the table-columns check of an append's document (ap_prep_pre / store_tc_put_cols)
// answers "no columns" with no rendering for a document holding no shaped record list
// (store_tc_may_hold_cols), and that answer is arrow.table_doc_columns' own.
// S2: the journal entry's strict-canonical text and address, written from the
// [entry-canonical] text the chain hash was taken of (jrn_lean_hash_entry_t,
// lap_entry_text, lap_text_addr), equal cx_node_hash_doc's of the entry itself over
// generated entries: odd names, long streams, every field, the default stream.

fn p31x_list(rows int) &cx.ShapedRecordList {
	sh := cx.mk_map_shape_strings(['id', 'name']) or { panic('shape') }
	mut b := cx.new_record_list_builder()
	for i in 0 .. rows {
		b.push_record(cx.mk_shaped_map(sh, [cx.mk_int(i64(i)), cx.mk_string('n${i}')]))
	}
	return b.finish()
}

fn p31x_cols(v cx.Node) int {
	return arrow.table_doc_columns(v, render_canonical(v), store_tc_render, store_tc_parse).len
}

fn test_s1_a_document_with_no_shaped_list_answers_no_columns_without_a_render() {
	plain := [
		cx.mk_element(cx.Element{
			name:  'put'
			attrs: [cx.Attribute{
				name:  'k'
				value: cx.sv_of(i64(7))
			}]
			items: [
				cx.mk_element(cx.Element{
					name:  'v'
					items: [cx.mk_text('x'.repeat(1000))]
				}),
			]
		}),
		cx.mk_map([cx.mk_entry('a', cx.mk_int(1)), cx.mk_entry('b', cx.mk_string('x'))]),
		cx.mk_map([cx.mk_entry('s', cx.mk_sequence_node(cx.SequenceNode{
			items: [cx.mk_int(1), cx.mk_map([cx.mk_entry('c', cx.mk_string('d'))])]
		}))]),
		cx.mk_text('just text'),
		cx.mk_int(42),
	]
	for v in plain {
		assert !store_tc_may_hold_cols(v), 'a list where none is: ${render_canonical(v)}'
		assert p31x_cols(v) == 0, 'columns for a document with no list: ${render_canonical(v)}'
	}
	lst := cx.mk_shaped_record_list('__cx_seq__', p31x_list(5))
	held := [
		cx.mk_map([cx.mk_entry('rows', lst), cx.mk_entry('n', cx.mk_int(1))]),
		cx.mk_map([cx.mk_entry('outer', cx.mk_map([cx.mk_entry('rows', lst)]))]),
		cx.mk_map([cx.mk_entry('s', cx.mk_sequence_node(cx.SequenceNode{
			items: [cx.mk_int(1), lst]
		}))]),
		cx.mk_element(cx.Element{
			name:  'doc'
			items: [cx.mk_element(cx.Element{
				name:  'inner'
				items: [lst]
			})]
		}),
	]
	mut any_cols := false
	for v in held {
		assert store_tc_may_hold_cols(v), 'no list where one is: ${render_canonical(v)}'
		if p31x_cols(v) > 0 {
			any_cols = true
		}
	}
	// the walk's answer "may hold" is only a gate: a document it lets through is
	// checked the full way; the table document of store_table_cols_test.v has columns
	assert any_cols, 'none of the list-holding documents answered columns'
}

const p31x_odd = ['', 'a', 'w1', 'tenant-x', 'with space', 'quo"te', "apo'strophe", 'back\\slash',
	'brack[et]', 'eq=ual', 'nl\nline', 'tab\tc', 'é ü 中文', '$hole', '#hash', '-dash', '7digit',
	'semi;colon', 'colon:x', 'a/b/c', '(paren)', '{brace}', '  lead', 'trail  ']

fn p31x_field(k int, i int) string {
	if i % 5 == 4 {
		// long values: a stream name of thousands of bytes
		return 'L${k}-'.repeat(200 + i * 37)
	}
	return p31x_odd[(i * 7 + k * 3) % p31x_odd.len]
}

fn test_s2_the_entry_text_and_address_are_cx_node_hash_docs() {
	mut n_lean := 0
	mut n_all := 0
	for i in 0 .. 600 {
		seq := [1, 2, 9, 10, 99, 1000, 65535, 2147483647][i % 8] + i
		tenant := p31x_field(1, i)
		stream := if i % 6 == 0 { 'default' } else { p31x_field(2, i + 1) }
		actor := p31x_field(3, i + 2)
		authority := p31x_field(4, i + 3)
		ts := if i % 3 == 0 { '2026-12-05T17:${i % 60:02}:00.123456789Z' } else { p31x_field(5, i) }
		prev := if i % 4 == 0 { '' } else { 'sha2-256:' + 'ab01'.repeat(16) }
		pay := 'sha2-256:' + '0f'.repeat(32)
		n_all++
		h, e, text := jrn_lean_hash_entry_t(cx.cx_default_hash_algo, seq, tenant, stream,
			actor, authority, ts, prev, pay) or { continue }
		// the chain hash is the general path's (jrn_chain_hash) wherever the lean one answers
		want_h := jrn_chain_hash(cx.cx_default_hash_algo, seq, tenant, stream, actor, authority,
			ts, prev, pay) or { panic('chain hash refused where the lean one answered: ${i}') }
		assert h == want_h, 'chain hash ${i}'
		// the entry the general path builds is the lean one
		assert render_canonical(e) == render_canonical(jrn_build_entry(seq, tenant, stream, actor,
			authority, ts, prev, h, pay)), 'entry ${i}'
		if text == '' {
			continue
		}
		n_lean++
		addr, canon := cx.cx_node_hash_doc(e) or {
			panic('cx_node_hash_doc refused an entry the lean text wrote: ${i}: ${text}')
		}
		assert text == canon, 'entry text ${i}:\n lean ${text}\n node ${canon}'
		assert lap_text_addr(text) == addr, 'entry address ${i}'
		// and the general prep's node lane answers the same address and text
		_, lh, lt := store_node_lane_sc(e, unsafe { nil })
		assert lh == addr && lt == text, 'node lane ${i}'
	}
	// the lean text must be written for the ordinary entry (a W1 append's): every one
	// whose fields carry no `[` or LF in their spelling
	assert n_lean * 2 > n_all, 'lean text written for ${n_lean} of ${n_all} entries'
	h, _, text := jrn_lean_hash_entry_t(cx.cx_default_hash_algo, 1, 'default', 'w1', 'w1',
		'bench', '2026-12-05T17:00:00Z', '', 'sha2-256:' + '0f'.repeat(32)) or {
		panic('the W1 entry answered none')
	}
	assert h != '' && text != '', 'the W1 entry takes the lean text'
}

fn test_s2_lap_entry_prep_is_store_put_prep_docs() {
	ms := &MemStore{
		backend: 'mem'
	}
	for i in 0 .. 50 {
		_, e, text := jrn_lean_hash_entry_t(cx.cx_default_hash_algo, i + 1, p31x_field(1, i),
			p31x_field(2, i), 'actor${i}', 'auth', '2026-12-05T17:00:00Z', '', 'sha2-256:' +
			'0f'.repeat(32)) or { continue }
		if text == '' {
			continue
		}
		a := lap_entry_prep(ms, e, text)
		b := store_put_prep_doc(ms, e, []cx.Node{}, unsafe { nil })
		assert a.ok == b.ok && a.parsed == b.parsed && a.canonical == b.canonical
			&& a.hash == b.hash && a.elems.len == b.elems.len, 'prep ${i}'
		for k in 0 .. a.elems.len {
			assert render_canonical(a.elems[k]) == render_canonical(b.elems[k]), 'prep elems ${i}'
		}
	}
}

fn test_s4_the_hash_spelling_is_the_emitters_and_the_address_is_sha256() {
	for i in 0 .. 40 {
		h := cx.cx_default_hash_algo + ':' + '${i:02x}'.repeat(32)
		pre, post := lap_hash_spelling(h)
		one := cx.cx_emit_node_str(cx.mk_element(cx.Element{
			name:  'e'
			attrs: [cx.Attribute{
				name:  'hash'
				value: cx.sv_of(h)
			}]
		}), false)
		assert pre != '' && '[e' + pre + h + post + ']' == one, 'spelling ${i}: ${one}'
	}
	// not the address form: no kept spelling (the caller emits)
	for h in ['', 'sha2-256:ABC', 'blake3:' + '0f'.repeat(32), 'sha2-256:' + '0f'.repeat(31)] {
		pre, _ := lap_hash_spelling(h)
		assert pre == '', h
	}
	for t in ['', 'a', '[entry x=1]\n', 'é'.repeat(100), 'x'.repeat(4097)] {
		assert lap_text_addr(t) == cx.cx_default_hash_algo + ':' + sha256.sum256(t.bytes()).hex(), 'addr of ${t.len} bytes'
	}
}
