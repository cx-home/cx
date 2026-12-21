module store

// store_pgcat_notd_cx_db_sqlite.v — a build without the SQLite engine
// (`-d cx_db_sqlite` absent) answers no pg_catalog statement: the refusal is
// a clear SQLSTATE and the session stays usable (cx-platform-store#92).
pub fn pgcat_exec(view PgcatView, q string, params []?string, describe bool) !PgcatResult {
	return error('0A000|pg_catalog is answered by the catalog engine, which this build does not carry (built without -d cx_db_sqlite; store.md §6.6)')
}
