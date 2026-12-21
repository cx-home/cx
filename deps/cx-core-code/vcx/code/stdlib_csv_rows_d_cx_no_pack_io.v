module code

import cx

// The `-d cx_no_pack_io` twin of stdlib_csv_rows_notd_cx_no_pack_io.v: with io
// compiled out there is no handle to read, so csv's handle readers are not
// callable here — the pack working, as every io verb is (E_NO_CALLABLE at the
// call; cx-core-code#95).
fn csv_rows_builtin(name string, args []cx.Node) ?cx.Node {
	return none
}

// csv_rows_pull — csv:rows' pull hook; with io compiled out no csv:rows
// source can be built, so it never runs.
fn csv_rows_pull(mut src cx.IteratorNode) ?cx.Node {
	return none
}

// csv_schema_rows_pull — csv:rows-with-schema's pull hook; with io compiled out no such source
// can be built, so it never runs.
fn csv_schema_rows_pull(mut src cx.IteratorNode) ?cx.Node {
	return none
}
