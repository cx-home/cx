module code

import cx

// The `-d cx_no_pack_io` twin of stdlib_csv_write_notd_cx_no_pack_io.v: with io compiled out
// there is no file to write, so csv:write is not callable here (E_NO_CALLABLE at the call), as
// every io verb is.
fn csv_write_builtin(args []cx.Node) ?cx.Node {
	return none
}
