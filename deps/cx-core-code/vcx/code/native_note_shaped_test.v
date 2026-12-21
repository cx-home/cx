module code

import cx

// native_note_shaped_test.v — native_note_large (the native tier's size probe on a def's
// arguments, run on every noted call in the training run of `cx build --native` and under
// CX_NATIVE=sync) asked element() of a shaped record list for its item count; element() of a
// list in columns builds its records-as-maps twin (columns_value.v), so the probe alone turned
// a 1e7-row group-by input into 1e7 maps. Found as fused_differential_test.v's
// test_a_compiled_comprehension_over_a_shaped_list_never_builds_its_twin red under
// CX_NATIVE_EMIT + CX_NATIVE=sync on core 0bff4534 (and green without them). The probe must
// read the list's own row count and leave it in columns, at either side of the limit; the
// signing walk (native_ty, reached from native_train_sign_hosted for a compiled comprehension's
// free names) and the item-cap probe (native_args_over_cap) must leave it in columns too.

fn nns_list(rows int) cx.Node {
	mut chunks := []&cx.Chunk{}
	mut at := 0
	for at < rows {
		n := if rows - at > 1024 { 1024 } else { rows - at }
		mut gs := []i64{cap: n} // two fields: a map shape has at least two keys
		for i in 0 .. n {
			gs << i64((at + i) % 7)
		}
		chunks << cx.chunk_over(['g', 'v'], [cx.column_of_ints(gs), cx.column_of_ints(gs)], n) or { panic('chunk') }
		at += n
	}
	return cx.mk_shaped_record_list(seq_marker_name, cx.list_of_chunks(chunks))
}

fn test_the_size_probe_reads_a_shaped_list_without_its_twin() {
	small := nns_list(10)
	assert !native_note_large(small)
	assert !small.shaped_list_twin_built(), 'the probe built the twin of a 10-row shaped list'
	big := nns_list(native_note_items_max + 1)
	assert native_note_large(big)
	assert !big.shaped_list_twin_built(), 'the probe built the twin of a shaped list past the limit'
}

fn test_the_size_probe_reads_a_record_field_holding_a_shaped_list_without_its_twin() {
	big := nns_list(native_note_items_max + 1)
	m := cx.mk_map([cx.mk_entry('rows', big)])
	assert native_note_large(m)
	assert !big.shaped_list_twin_built(), 'the probe built the twin of a record field'
}

fn test_a_shaped_list_signs_no_native_type_and_keeps_its_columns() {
	x := nns_list(10)
	if _ := native_ty(x, 0) {
		assert false, 'a shaped record list signed a native type'
	}
	assert !x.shaped_list_twin_built(), 'native_ty built the twin of a shaped list'
	assert !native_args_over_cap([x])
	assert !x.shaped_list_twin_built(), 'native_args_over_cap built the twin of a shaped list'
}
