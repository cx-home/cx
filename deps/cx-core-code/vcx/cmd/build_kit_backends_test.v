module main

// build_kit_backends_test.v — a link kit must carry every store and database
// backend the cx that builds from it carries (cx-private#2025). cx-columnar
// (-d cxstore_columnar -d cx_arrow_files …) linked OUT from the plain kit,
// target/native-kit: the build exited 0 and OUT refused every columnar
// put-docs at run time (CXER1100). The kit records its -d flags (kit.dflags,
// make cli-kit); `cx build` refuses a kit that lacks one of its backends, and
// a columnar cx looks for its own kit, native-kit-col, beside it.

fn test_a_kit_missing_a_backend_is_named() {
	have := ['cxstore_columnar', 'cx_arrow_files', 'cx_db_pg']
	plain := '-enable-globals -d cx_db_sqlite -d cx_db_redis'
	assert build_kit_missing(have, plain) == have
	col := '-enable-globals -d cxstore_columnar -d cx_arrow_files -d cx_arrow_lazy -d cx_db_pg -d cx_libpq=/x/libpq.5.dylib'
	assert build_kit_missing(have, col) == []string{}
	assert build_kit_missing(have, '-d cxstore_columnar') == ['cx_arrow_files', 'cx_db_pg']
}

fn test_a_kit_without_a_record_carries_no_backend() {
	assert build_kit_missing(['cxstore_columnar'], '') == ['cxstore_columnar']
	assert build_kit_missing([]string{}, '') == []string{}
}

fn test_a_plain_cx_carries_no_backend_and_looks_for_the_plain_kit() {
	$if !cxstore_columnar ? {
		assert build_binary_backends() == []string{}
		assert build_kit_name() == 'native-kit'
	}
}
