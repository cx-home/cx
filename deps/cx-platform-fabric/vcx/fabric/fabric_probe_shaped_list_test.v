module fabric

import cx

// cx-core-code#164 (as cx-platform-store#30 for the journal hook): every builtin name the chain
// asks reaches fabric's dispatcher, so it must not read a non-fabric call's arguments, and its
// handle probes must not build a shaped record list's records-as-maps twin (Node.element does,
// cx-core-data cxdm.md §2.5a): the list stays in columns through any call. A fabric handle still
// reads as its handle.
fn test_a_shaped_list_argument_keeps_its_columns_through_the_fabric_dispatcher() {
	ch := cx.chunk_over(['id', 'v'], [cx.column_of_ints([i64(1), 2, 3]),
		cx.column_of_floats([0.5, 1.5, 2.5])], 3) or { panic('chunk') }
	l := cx.list_of_chunks([ch])
	for name in ['__cx_seq__', '__cx_arr__'] {
		v := cx.mk_shaped_record_list(name, l)
		if _ := fabric_stdlib_builtin('count', [v]) {
			assert false, '${name}: the fabric dispatcher answered [count]'
		}
		// a fabric verb given a list refuses it (its answer is the verb's own error), and reads the
		// list's head only
		_ := fabric_stdlib_builtin('fabric-publish', [v, cx.mk_map([]cx.MapEntry{})])
		for elem in ['fabric', 'fabric-sub', 'fabric-responder'] {
			if _ := fab_handle_of(v, elem) {
				assert false, '${name}: a shaped record list read as a ${elem} handle'
			}
		}
		if _ := fab_sub_id_of(v) {
			assert false, '${name}: a shaped record list read as a subscription'
		}
		assert !v.shaped_list_twin_built(), '${name}: the fabric dispatcher built the records-as-maps twin'
	}
	h := (cx.parse('[fabric handle="7"]') or { panic('parse') }).elements[0]
	got := fab_handle_of(h, 'fabric') or { -1 }
	assert got == 7
	s := (cx.parse('[fabric-sub id="9"]') or { panic('parse') }).elements[0]
	sid := fab_sub_id_of(s) or { -1 }
	assert sid == 9
}
