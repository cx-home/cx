module code

import os

// stdlib_parquet_write_test.v — [$parquet:write] (cx pivots, cx-core-code#256). Where the columnar
// library is linked (-d cx_arrow_files: cx-columnar, and the front door's test-vcx-columnar step)
// the rows round-trip: written to a Parquet file and read back by the same library, each column in
// the type its cells give and every null kept. Elsewhere the call answers the error that names the
// library (CXER0136), after the write grant is charged.

fn pq_eval(prog string) string {
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

const pq_rows = "({id: 1, name: 'ada', score: 2.5e0, ok: true, price: 19.990}, {id: 2, name: 'grace', score: 3, ok: false}, {id: null, name: 'alan, t.', score: null, ok: null, price: 5.01})"

fn test_parquet_write_round_trips_where_the_columnar_library_is_linked() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx-parquet-write-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'out.parquet')
	got := pq_eval('[\$table-parquet-write ${pq_rows} "${path}"]')
	$if cx_arrow_files ? {
		assert got == 'null', got
		text := parquet_read_back_text(path) or { panic(err) }
		// each column in the type its cells give (id int64, score float64 — the int 3 widened —,
		// ok boolean, name and price utf8 with the decimal's digits), every null kept
		assert text == "[_ [table[id::int name score::float ok::bool price]]\n  1 ada 2.5e0 true 19.990\n  2 grace 3.0e0 false null\n  null 'alan, t.' null null 5.01\n]", text
	} $else {
		assert got.contains('CXER0136') && got.contains('columnar library'), got
		assert !os.exists(path)
	}
}

fn test_parquet_write_charges_the_write_grant_and_names_its_refusals() {
	caps_set_all()
	assert pq_eval('[\$table-parquet-write (1, 2) "/tmp/x.parquet"]').contains('CXER7600')
	assert pq_eval('[\$table-parquet-write ({a: 1}) 3]').contains('CXER0100')
	assert pq_eval('[\$table-parquet-write ({a: 1}) "/tmp/x.parquet" {cols: "a"}]').contains('CXER7601')
}
