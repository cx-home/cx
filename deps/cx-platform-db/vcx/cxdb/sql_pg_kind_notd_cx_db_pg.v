module cxdb

// sql_conn_is_pg without the postgres engine: no connection is one
// (db_access.md §7.5's :name scan rewrites to ? then).
fn sql_conn_is_pg(conn SqlConn) bool {
	return false
}
