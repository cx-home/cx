module cxdb

import code {
	ring2_attr_builtin_register,
	ring2_builtin_register,
	ring2_impure_register,
}

// sql_register.v — cx-platform/db's registration — the sql and redis engines
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the sql and redis drivers ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls sql_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-db** by the same
// first-match rule that sends sql.v there.

// sql_ring2_register — the db_access family. This file is the whole answer to
// extract-db/REPORT.md's flag F-D1: before RS-18 these four lines sat in
// ring2_register.v, which `repos.cxd` allocates to cx-platform-xap, so a
// cx-platform-db repository shipped four driver bodies and a state-code table
// that nothing could reach — `[$sql-open]` could not resolve from db's own
// repository. They sit beside the drivers now.
pub fn sql_ring2_register() {
	$if cx_kit ? {
		$if cx_db_sqlite ? {
			sqlite_kit_hooks()
		}
	}
	ring2_impure_register([
		// db_access (#1455, RULED: 1455-a) — the four SQL verbs and the three
		// redis verbs. `sql-open` / `redis-open` are ALSO capability-gated and
		// therefore in the §2.1 mirror; `sql-exec`, `sql-query`,
		// `sql-close`, `redis-cmd` and `redis-close` take no capability of their
		// own (the authority was taken once at open, db_access.md §5) and are
		// impure without one. Nothing in the stdlib reached them until the
		// connector kit's `kind=db` adapter did, which is why they classify here
		// and not earlier: an unclassified effect verb reads as PURE to the
		// checker, and a pure-required context would have admitted a database
		// write instead of refusing loud (#788).
		//
		// FLAG, not a row (#1455): `sql-open` DOES gate a capability at its guard
		// site — `write` for a file-backed sqlite database and `net` for a networked
		// one, derived from the URL's scheme (sql.v ~158/169/180) — and `redis-open`
		// gates `net` (redis_d_cx_db_redis.v ~106). They are absent from the §2.1
		// mirror this family would otherwise contribute to, because security.md
		// §2.1's table is NORMATIVE and CLOSED (RULED: tables-1a) and carries no row
		// for either: the spec row lands first, and writing one is outside #1455's
		// decision. Both verbs ARE registered impure here, which is what the purity
		// checker needs; what the missing §2.1 rows cost is the mirror's
		// completeness, and that is the integrator's to book. The flag moved here
		// with the registration it is about.
		//
		// `sql-exec-many` (#18) runs a statement a row and writes like
		// `sql-exec`; it shipped without its line here, so it read as pure:
		// an impure def on the compiled tree made the call unlogged, and a bail
		// of that run re-ran it on the walker — the rows written again
		// (https://github.com/cx-home/cx-platform-db/issues/19).
		'sql-open', 'sql-exec', 'sql-exec-many', 'sql-exec-page', 'sql-query', 'sql-close',
		'redis-open', 'redis-cmd', 'redis-close',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(sql_stdlib_builtin, 'sql')
	// `[$sql-exec …]@changes` answers the attribute alone
	// (https://github.com/cx-home/cx-platform-reference/issues/15)
	ring2_attr_builtin_register(sql_attr_builtin, 'sql-')
	$if cx_db_redis ? {
		ring2_builtin_register(redis_stdlib_builtin, 'redis')
	}
}
