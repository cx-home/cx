module code

import cx

// The `-d cx_no_pack_io` twin of stdlib_xlsx_rows_notd_cx_no_pack_io.v: with io
// compiled out there is no handle to read or write, so xlsx's handle verbs are
// not callable here — the pack working, as every io verb is (E_NO_CALLABLE at
// the call; the csv precedent, cx-core-code#95).
fn xlsx_handle_builtin(name string, args []cx.Node) ?cx.Node {
	return none
}

// xlsx_rows_pull — xlsx:rows' pull hook; with io compiled out no xlsx:rows
// source can be built, so it never runs.
fn xlsx_rows_pull(mut src cx.IteratorNode) ?cx.Node {
	return none
}
