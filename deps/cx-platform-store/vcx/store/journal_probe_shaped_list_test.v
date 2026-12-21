module store

import code
import cx

// cx-platform-store#30: every call name reaches the journal's builtin env hook, so the hook must
// not read a non-journal call's arguments, and its handle probe must not build a shaped record
// list's records-as-maps twin (Node.element does, cx-core-data cxdm.md §2.5a): the list stays in
// columns through any call. A journal handle still reads as its handle.
fn test_a_shaped_list_argument_keeps_its_columns_through_the_journal_hook() {
	ch := cx.chunk_over(['id', 'v'], [cx.column_of_ints([i64(1), 2, 3]),
		cx.column_of_floats([0.5, 1.5, 2.5])], 3) or { panic('chunk') }
	l := cx.list_of_chunks([ch])
	for name in ['__cx_seq__', '__cx_arr__'] {
		v := cx.mk_shaped_record_list(name, l)
		mut env := code.new_env()
		if _ := journal_stdlib_builtin_env('table-fill', [v, cx.mk_map([]cx.MapEntry{})], mut env) {
			assert false, '${name}: the journal hook answered a table verb'
		}
		if _ := jrn_handle_of(v) {
			assert false, '${name}: a shaped record list read as a journal handle'
		}
		assert !v.shaped_list_twin_built(), '${name}: the journal hook built the records-as-maps twin'
	}
	h := (cx.parse('[journal handle="7"]') or { panic('parse') }).elements[0]
	got := jrn_handle_of(h) or { -1 }
	assert got == 7
}
