module cxdb

import os

// The postgres engine's link (cx-private#2022). Until #2022 the engine imported the fork's db.pg
// for its header, link flags and C declarations, and that module links libpq unconditionally —
// in cx-columnar, libpq and the libcurl its pkg-config pulls in loaded into every process, a
// hello world included. The engine declares what it calls here and owns its link, as the sqlite
// engine does (sql_sqlite_link_d_cx_db_sqlite.v):
//
//   -d cx_db_lazy   links nothing of libpq: cxdb_pq_lazy.h loads it on the first postgres open
//     (new_pg_conn) from $CX_LIBPQ, else the path the build names with -d cx_libpq=<path>, else
//     the library's soname — so a program that never opens a postgres URL never maps it;
//   otherwise the link db.pg made: pkg-config's libpq when present, else -lpq and the usual
//     include and library directories.
$if cx_db_lazy ? {
	$if $pkgconfig('libpq') {
		#pkgconfig --cflags libpq
	} $else {
		#flag linux -I/usr/include/postgresql
		#flag darwin -I/opt/homebrew/opt/libpq/include
		#flag darwin -I/usr/local/opt/libpq/include
		#flag freebsd -I/usr/local/include
		#flag openbsd -I/usr/local/include/postgresql
	}
	$if linux {
		#flag -ldl
	}
} $else {
	$if $pkgconfig('libpq') {
		#pkgconfig --cflags --libs libpq
	} $else {
		$if msvc {
			#flag -llibpq
		} $else {
			#flag -lpq
		}
		#flag linux -I/usr/include/postgresql
		#flag darwin -I/opt/homebrew/opt/libpq/include
		#flag darwin -L/opt/homebrew/opt/libpq/lib
		#flag darwin -I/usr/local/opt/libpq/include
		#flag darwin -L/usr/local/opt/libpq/lib
		#flag darwin -I/opt/homebrew/include
		#flag darwin -L/opt/homebrew/lib
		#flag windows -I @VEXEROOT/thirdparty/pg/libpq
		#flag windows -L @VEXEROOT/thirdparty/pg/win64
		#flag freebsd -I/usr/local/include
		#flag freebsd -L/usr/local/lib
		#flag openbsd -I/usr/local/include/postgresql
		#flag openbsd -L/usr/local/lib
	}
}
#include <libpq-fe.h>
$if cx_db_lazy ? {
	#include "@DIR/cxdb_pq_lazy.h"
}

@[typedef]
pub struct C.PGconn {}

@[typedef]
pub struct C.PGresult {}

fn C.PQconnectdb(conninfo &char) &C.PGconn
fn C.PQstatus(conn &C.PGconn) i32
fn C.PQerrorMessage(conn &C.PGconn) &char
fn C.PQfinish(conn &C.PGconn)
fn C.PQexec(conn &C.PGconn, query &char) &C.PGresult
fn C.PQexecParams(conn &C.PGconn, command &char, n_params i32, param_types &int, param_values &char,
	param_lengths &int, param_formats &int, result_format i32) &C.PGresult
fn C.PQresultStatus(res &C.PGresult) i32
fn C.PQnfields(res &C.PGresult) i32
fn C.PQntuples(res &C.PGresult) i32
fn C.PQfname(res &C.PGresult, col i32) &char
fn C.PQgetisnull(res &C.PGresult, row i32, col i32) i32
fn C.PQgetvalue(res &C.PGresult, row i32, col i32) &char
fn C.PQclear(res &C.PGresult)
fn C.cxdb_pq_ready(path &char) &char
fn C.cxdb_pq_loaded() int

// pq_lib_path is the libpq a lazy build loads: $CX_LIBPQ when set, else the path the build
// named (-d cx_libpq=<path>), else libpq's soname for the loader's own search.
fn pq_lib_path() string {
	if p := os.getenv_opt('CX_LIBPQ') {
		if p != '' {
			return p
		}
	}
	built := $d('cx_libpq', '')
	if built != '' {
		return built
	}
	return $if macos { 'libpq.5.dylib' } $else { 'libpq.so.5' }
}

// pq_lib_ready loads libpq on a lazy build's first postgres open (a no-op on a linked build), or
// answers why it cannot be loaded.
fn pq_lib_ready() ! {
	$if cx_db_lazy ? {
		lib := pq_lib_path()
		why := C.cxdb_pq_ready(&char(lib.str))
		if why != unsafe { nil } {
			return error(unsafe { cstring_to_vstring(why) })
		}
	}
}

// pq_lib_loaded answers whether libpq is in the process: on a lazy build, once the first
// postgres open has loaded it; on a linked build, always.
pub fn pq_lib_loaded() bool {
	$if cx_db_lazy ? {
		return C.cxdb_pq_loaded() != 0
	} $else {
		return true
	}
}
