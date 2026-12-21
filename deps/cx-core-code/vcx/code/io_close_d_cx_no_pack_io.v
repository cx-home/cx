module code

import cx

// io_close_by_handle / io_stdlib_builtin_env — the `-d cx_no_pack_io` twins of
// the io module's (stdlib_io_notd_cx_no_pack_io.v): with io compiled out no
// `io/close` record can exist and no io verb answers, so close_by_kind and the
// env-aware dispatch chains resolve to these no-ops (cx-core-code#62). Plain
// functions, never closures, so the wasm32 build creates none (#1374).
fn io_close_by_handle(hid int) ! {}

// io_close_owned — with io compiled out no evaluation holds an io handle (cx-core-code#303).
fn io_close_owned(owner u64) {}

fn io_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	return none
}

// io_line_pull — io:line-iter's pull hook; with io compiled out no line-iter
// source can be built, so it answers the end.
fn io_line_pull(handle cx.Node, idn cx.Node) ?cx.Node {
	return none
}

// io_line_block / io_line_block_rem / io_line_block_end — the fused line join's
// block reads (cx-private#2121); with io compiled out no line-iter source exists
fn io_line_block(hid int, consume i64, want int, mut buf []u8, lazy bool) ?(voidptr, i64, bool) {
	return none
}

fn io_line_block_rem(hid int) i64 {
	return -1
}

fn io_line_block_end(hid int) {}

fn io_line_block_ok(hid int) bool {
	return false
}

fn io_line_block_take(hid int, n i64) bool {
	return false
}
