module cxdb

// The sqlite engine's link (cx-platform-db#8). Until #8 the engine imported the
// fork's db.sqlite for its header, link flags and C declarations, and on macOS
// that module links the system dylib unconditionally (`#flag darwin
// -lsqlite3`): Apple's libsqlite3 3.51 with its purgeable page cache and
// locking-style VFS, ~1 us slower per autocommit SELECT than an upstream
// build (sql-roundtrips' SELECT loop in C, 100k statements, box-2: Apple 3.51.0
// 6.2-7.3 us, upstream 3.53.3 static 5.2-5.8 us; the Python baseline links
// Homebrew's upstream 3.53.4). A dylib named on the link line also wins over
// a static archive named beside it, so the static library cannot be ADDED to
// that module's flags — the engine declares what it calls here and owns its
// link:
//
//   -d cx_sqlite_static=<libsqlite3.a> -d cx_sqlite_include=<dir of sqlite3.h>
//     links that archive (the front door passes devbox's upstream build when
//     its profile holds one), so the binary carries the library and needs no
//     libsqlite3 at run time;
//   otherwise the link db.sqlite made: pkg-config's sqlite3 when present, the
//     fork's amalgamation object on Windows, else the system -lsqlite3.
$if cx_sqlite_static ? {
	#flag -I $d('cx_sqlite_include', '')
	#flag $d('cx_sqlite_static', '')
	#include "sqlite3.h"
} $else $if $pkgconfig('sqlite3') {
	#pkgconfig sqlite3
	#include "sqlite3.h"
} $else $if windows {
	#flag -I@VEXEROOT/thirdparty/sqlite
	#flag @VEXEROOT/thirdparty/sqlite/sqlite3.o
	#include "sqlite3.h"
} $else {
	#flag -lsqlite3
	#include "sqlite3.h"
}
$if linux {
	#flag -lm
}

pub struct C.sqlite3 {}

pub struct C.sqlite3_stmt {}

const sqlite_ok = 0
const sqlite_row = 100
const sqlite_done = 101
const sqlite_open_readwrite = 0x00000002
const sqlite_open_create = 0x00000004
const sqlite_open_nomutex = 0x00008000

// sqlite_is_error — a result code that is neither SQLITE_OK, SQLITE_ROW nor
// SQLITE_DONE (the predicate db.sqlite's is_error answered).
@[inline]
fn sqlite_is_error(rc int) bool {
	return rc != sqlite_ok && rc != sqlite_row && rc != sqlite_done
}

fn C.sqlite3_open(&char, &&C.sqlite3) i32
fn C.sqlite3_open_v2(&char, &&C.sqlite3, i32, &char) i32
fn C.sqlite3_close(&C.sqlite3) i32
fn C.sqlite3_busy_timeout(&C.sqlite3, i32) i32
fn C.sqlite3_errmsg(&C.sqlite3) &char
fn C.sqlite3_prepare_v2(&C.sqlite3, &char, i32, &&C.sqlite3_stmt, &&char) i32
fn C.sqlite3_step(&C.sqlite3_stmt) i32
fn C.sqlite3_reset(&C.sqlite3_stmt) i32
fn C.sqlite3_finalize(&C.sqlite3_stmt) i32
fn C.sqlite3_bind_null(&C.sqlite3_stmt, i32) i32
fn C.sqlite3_bind_text(&C.sqlite3_stmt, i32, &char, i32, voidptr) i32
fn C.sqlite3_bind_int64(&C.sqlite3_stmt, i32, i64) i32
fn C.sqlite3_column_count(&C.sqlite3_stmt) i32
fn C.sqlite3_stmt_status(&C.sqlite3_stmt, i32, i32) i32
fn C.sqlite3_column_name(&C.sqlite3_stmt, i32) &char
fn C.sqlite3_column_text(&C.sqlite3_stmt, i32) &u8
fn C.sqlite3_column_bytes(&C.sqlite3_stmt, i32) i32
fn C.sqlite3_column_int64(&C.sqlite3_stmt, i32) i64
fn C.sqlite3_changes(&C.sqlite3) i32
fn C.sqlite3_last_insert_rowid(&C.sqlite3) i64
