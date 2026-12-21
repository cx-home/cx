module code

import cx

// native_ty_items_test.v — https://github.com/cx-home/cx-core-code/issues/473 S7c
// (issuecomment-7826839576): native_ty's homogeneous-list loop typed every item of a
// collection — a type, two lists and a key string a record, about 1.5 KB a record — and
// compared key strings. The items after the first are now compared with the first item's
// type by a comparison that allocates nothing, falling back to the typing walk at the first
// item that differs, so the answer is the same shape in every case.

fn nti_rec(i int) cx.Node {
	return cx.mk_map([cx.mk_entry('id', cx.mk_int(i)), cx.mk_entry('name', cx.mk_string('n${i}')),
		cx.mk_entry('score', cx.mk_float(f64(i) / 3.0)), cx.mk_entry('ok', cx.mk_bool(i % 2 == 0))])
}

fn nti_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: items
	})
}

fn nti_arr(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  arr_marker_name
		items: items
	})
}

fn nti_records(n int) cx.Node {
	mut items := []cx.Node{cap: n}
	for i in 0 .. n {
		items << nti_rec(i)
	}
	return nti_seq(items)
}

// nti_ty_before is native_ty's list typing as it stood on c473-base4 1d2564728 — every item
// typed and compared by its key string; the reference the same-key test reads
fn nti_ty_before(a cx.Node, depth int) ?&NTy {
	if a.is_native_held() {
		return native_held_of(a).t
	}
	if depth > 8 {
		return none
	}
	if a.is_scalar_node() || a.is_map_node() {
		if a.is_map_node() {
			m := a.map_node()
			if m.len() == 0 || m.len() > 64 {
				return none
			}
			mut keys := []string{}
			mut fts := []&NTy{}
			for i in 0 .. m.len() {
				e := unsafe { &m.entries()[i] }
				if e.key_type != .string_type || e.key_value.vkind != .string_kind
					|| e.decl_kind() != '' {
					return none
				}
				keys << e.key_value.string_value()
				fts << nti_ty_before(e.value, depth + 1) or { nty(.opq) }
			}
			return &NTy{
				k:    .rec
				keys: keys
				fts:  fts
			}
		}
		return native_ty(a, depth)
	}
	if _ := a.shaped_record_list() {
		return none
	}
	items := for_plain_items(a) or { return native_ty(a, depth) }
	if native_is_array(a) && native_is_tree(a) {
		return nty(.tree)
	}
	if items.len == 0 {
		return none
	}
	el := nti_ty_before(items[0], depth + 1)?
	ek := el.key()
	for i in 1 .. items.len {
		t := nti_ty_before(items[i], depth + 1)?
		if t.key() != ek {
			return native_tup_ty(a, items, depth)
		}
	}
	return &NTy{
		k:     .arr
		elem:  el
		array: native_is_array(a)
	}
}

fn nti_key(t ?&NTy) string {
	if x := t {
		return x.key()
	}
	return '<none>'
}

fn nti_deep(levels int) cx.Node {
	mut v := cx.mk_int(1)
	for _ in 0 .. levels {
		v = nti_seq([v, v])
	}
	return v
}

fn test_a_1000_record_list_types_with_no_allocation_an_item() {
	l := nti_records(1000)
	_ := native_ty(nti_records(2), 0) or { panic('warm') }
	a0 := gc_thread_allocated()
	t := native_ty(l, 0) or { panic('a record list typed none') }
	a := gc_thread_allocated() - a0
	println('native_ty of a 1,000-record list: ${a} bytes allocated (${t.key()})')
	assert t.key() == 'S[r{2:id=i;4:name=s;5:score=f;2:ok=b;}]'
	// the first record's type and the list's (a handful of allocations); before S7c about
	// 1.5 KB a record, 1.5 MB here
	assert a < 4096, 'native_ty allocated ${a} bytes for a 1,000-record list (bar 4,096)'
	l2 := nti_records(10000)
	b0 := gc_thread_allocated()
	_ := native_ty(l2, 0) or { panic('none') }
	b := gc_thread_allocated() - b0
	assert b <= a + 64, 'native_ty allocation grew with the item count: ${a} bytes at 1,000, ${b} at 10,000'
}

fn test_every_list_shape_answers_the_same_key() {
	recs := nti_records(5)
	mut differ_last := []cx.Node{}
	for i in 0 .. 5 {
		differ_last << nti_rec(i)
	}
	differ_last << cx.mk_map([cx.mk_entry('id', cx.mk_int(9)), cx.mk_entry('name', cx.mk_string('x')),
		cx.mk_entry('score', cx.mk_float(1.0)), cx.mk_entry('okk', cx.mk_bool(true))])
	mut differ_type := []cx.Node{}
	for i in 0 .. 5 {
		differ_type << nti_rec(i)
	}
	differ_type << cx.mk_map([cx.mk_entry('id', cx.mk_string('9')), cx.mk_entry('name', cx.mk_string('x')),
		cx.mk_entry('score', cx.mk_float(1.0)), cx.mk_entry('ok', cx.mk_bool(true))])
	opq_field := cx.mk_map([cx.mk_entry('a', cx.mk_null()), cx.mk_entry('b', cx.mk_int(1))])
	opq_field2 := cx.mk_map([cx.mk_entry('a', cx.mk_int(2)), cx.mk_entry('b', cx.mk_int(1))])
	opq_field3 := cx.mk_map([cx.mk_entry('a', cx.mk_element(cx.Element{ name: 'p' })),
		cx.mk_entry('b', cx.mk_int(1))])
	err_el := cx.mk_element(cx.Element{ name: 'err' })
	cases := {
		'ints':                 nti_seq([cx.mk_int(1), cx.mk_int(2), cx.mk_int(3)])
		'mixed kinds':          nti_seq([cx.mk_int(1), cx.mk_float(2.0), cx.mk_string('x')])
		'mixed late':           nti_seq([cx.mk_int(1), cx.mk_int(2), cx.mk_int(3), cx.mk_string('x')])
		'tuple pair':           nti_seq([cx.mk_float(0.27), cx.mk_string('a')])
		'none item':            nti_seq([cx.mk_int(1), cx.mk_null()])
		'none item first':      nti_seq([cx.mk_null(), cx.mk_int(1)])
		'records':              recs
		'differing key last':   nti_seq(differ_last)
		'differing type last':  nti_seq(differ_type)
		'nested lists':         nti_seq([nti_seq([cx.mk_int(1)]), nti_seq([cx.mk_int(2), cx.mk_int(3)])])
		'nested differ':        nti_seq([nti_seq([cx.mk_int(1)]), nti_seq([cx.mk_float(2.0)])])
		'nested seq vs arr':    nti_seq([nti_seq([cx.mk_int(1)]), nti_arr([cx.mk_int(2)])])
		'array of ints':        nti_arr([cx.mk_int(1), cx.mk_int(2)])
		'array of records':     nti_arr([nti_rec(1), nti_rec(2)])
		'tree':                 nti_arr([nti_arr([]), nti_arr([nti_arr([])])])
		'array of arrays':      nti_arr([nti_arr([cx.mk_int(1)]), nti_arr([cx.mk_int(2)])])
		'empty inner':          nti_seq([nti_seq([cx.mk_int(1)]), nti_seq([])])
		'depth 7':              nti_deep(7)
		'depth 8':              nti_deep(8)
		'depth 9':              nti_deep(9)
		'depth 10':             nti_deep(10)
		'opaque field none':    nti_seq([opq_field, opq_field, opq_field])
		'opaque field then int': nti_seq([opq_field, opq_field2])
		'opaque field element': nti_seq([opq_field, opq_field3])
		'int then opaque':      nti_seq([opq_field2, opq_field])
		'opaque elements':      nti_seq([cx.mk_element(cx.Element{ name: 'p' }), cx.mk_element(cx.Element{ name: 'q' })])
		'opaque then err':      nti_seq([cx.mk_element(cx.Element{ name: 'p' }), err_el])
		'errs':                 nti_seq([err_el, err_el])
		'record key order':     nti_seq([cx.mk_map([cx.mk_entry('a', cx.mk_int(1)), cx.mk_entry('b', cx.mk_int(1))]),
			cx.mk_map([cx.mk_entry('b', cx.mk_int(1)), cx.mk_entry('a', cx.mk_int(1))])])
		'record fewer keys':    nti_seq([cx.mk_map([cx.mk_entry('a', cx.mk_int(1)), cx.mk_entry('b', cx.mk_int(1))]),
			cx.mk_map([cx.mk_entry('a', cx.mk_int(1))])])
		'record of lists':      nti_seq([cx.mk_map([cx.mk_entry('l', nti_seq([cx.mk_int(1)]))]),
			cx.mk_map([cx.mk_entry('l', nti_seq([cx.mk_int(2), cx.mk_int(3)]))])])
	}
	for name, v in cases {
		want := nti_key(nti_ty_before(v, 0))
		got := nti_key(native_ty(v, 0))
		assert got == want, '${name}: native_ty answers ${got}, before S7c ${want}'
		// a list of the case's value, three times: the case typed as an item, the comparison
		// against the first item's type
		l := nti_seq([v, v, v])
		assert nti_key(native_ty(l, 0)) == nti_key(nti_ty_before(l, 0)), '${name} as an item'
	}
}
