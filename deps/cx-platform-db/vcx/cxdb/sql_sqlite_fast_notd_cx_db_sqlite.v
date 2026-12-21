module cxdb

import cx

// sql_query_fast without the sqlite engine: every connection keeps run()
// (cx-private#1836 L6; the engine's own file holds the fast path).
fn sql_query_fast(mut conn SqlConn, stmt string, pargs []cx.Node) (cx.Node, bool) {
	return cx.Node{}, false
}

fn sql_exec_fast(mut conn SqlConn, stmt string, pargs []cx.Node) (cx.Node, bool) {
	return cx.Node{}, false
}

fn sql_exec_attr_fast(mut conn SqlConn, stmt string, pargs []cx.Node, attr string) (cx.Attribute, cx.Node, int) {
	return cx.Attribute{}, cx.Node{}, 0
}

fn sql_exec_many_fast(mut conn SqlConn, stmt string, rows [][]cx.Node) (cx.Node, bool) {
	return cx.Node{}, false
}

fn sql_exec_many_named_fast(mut conn SqlConn, stmt string, rows [][]SqlNamedField) (cx.Node, bool) {
	return cx.Node{}, false
}

fn sql_exec_many_shaped_fast(mut conn SqlConn, stmt string, first []SqlNamedField, rows []cx.Node) (cx.Node, bool) {
	return cx.Node{}, false
}
