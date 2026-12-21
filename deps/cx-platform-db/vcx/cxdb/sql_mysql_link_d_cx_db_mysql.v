module cxdb

import os

// The mysql engine's link (cx-private#2022). Until #2022 the engine imported the fork's db.mysql
// for its header, link flags and C declarations, and that module links libmysqlclient
// unconditionally — in cx-columnar, libmysqlclient (and the OpenSSL it links) loaded into every
// process, a hello world included. The engine declares what it calls here and owns its link, as
// the sqlite engine does (sql_sqlite_link_d_cx_db_sqlite.v):
//
//   -d cx_db_lazy   links nothing of libmysqlclient: cxdb_mysql_lazy.h loads it on the first
//     mysql open (new_mysql_conn) from $CX_LIBMYSQLCLIENT, else the path the build names with
//     -d cx_libmysqlclient=<path>, else the library's unversioned name — so a program that never
//     opens a mysql URL never maps it;
//   otherwise the link db.mysql made: pkg-config's mysqlclient, mariadb or libmariadb when one
//     is present, else the usual library and include paths.
//
// The engine's two C headers (cxdb_mysql_bind.h, cxdb_mysql_binlog.h) are included here, after
// the lazy header, so the binlog read's libmysqlclient calls go through the same loaded library.
$if cx_db_lazy ? {
	$if $pkgconfig('mysqlclient') {
		#pkgconfig --cflags mysqlclient
	} $else $if $pkgconfig('mariadb') {
		#pkgconfig --cflags mariadb
	} $else $if $pkgconfig('libmariadb') {
		#pkgconfig --cflags libmariadb
	} $else {
		#flag linux -I$when_first_existing('/usr/include/mysql','/usr/include/mariadb','/usr/local/include/mysql','/usr/local/include/mariadb')
		#flag darwin -I$when_first_existing('/opt/homebrew/include/mysql','/opt/homebrew/include/mariadb','/opt/homebrew/opt/mysql-client/include/mysql','/opt/homebrew/opt/mariadb-connector-c/include/mariadb','/usr/local/include/mysql','/usr/local/include/mariadb','/usr/local/opt/mysql-client/include/mysql','/usr/local/opt/mariadb-connector-c/include/mariadb')
		#flag freebsd -I$when_first_existing('/usr/local/include/mysql','/usr/local/include/mariadb')
		#flag openbsd -I$when_first_existing('/usr/local/include/mysql','/usr/local/include/mariadb')
	}
	$if linux {
		#flag -ldl
	}
} $else {
	$if $pkgconfig('mysqlclient') {
		#pkgconfig mysqlclient
	} $else $if $pkgconfig('mariadb') {
		#pkgconfig mariadb
	} $else $if $pkgconfig('libmariadb') {
		#pkgconfig libmariadb
	} $else {
		#flag linux -I$when_first_existing('/usr/include/mysql','/usr/include/mariadb','/usr/local/include/mysql','/usr/local/include/mariadb')
		#flag linux $when_first_existing('/usr/lib64/libmysqlclient.so','/usr/lib64/mysql/libmysqlclient.so','/usr/lib/libmysqlclient.so','/usr/lib/mysql/libmysqlclient.so','/usr/lib/x86_64-linux-gnu/libmysqlclient.so','/usr/lib/aarch64-linux-gnu/libmysqlclient.so','/usr/local/lib/libmysqlclient.so','/usr/local/mysql/lib/libmysqlclient.so','/usr/lib64/libmariadb.so','/usr/lib64/mysql/libmariadb.so','/usr/lib/libmariadb.so','/usr/lib/mysql/libmariadb.so','/usr/lib/x86_64-linux-gnu/libmariadb.so','/usr/lib/aarch64-linux-gnu/libmariadb.so','/usr/local/lib/libmariadb.so')
		#flag darwin -I$when_first_existing('/opt/homebrew/include/mysql','/opt/homebrew/include/mariadb','/opt/homebrew/opt/mysql-client/include/mysql','/opt/homebrew/opt/mariadb-connector-c/include/mariadb','/usr/local/include/mysql','/usr/local/include/mariadb','/usr/local/opt/mysql-client/include/mysql','/usr/local/opt/mariadb-connector-c/include/mariadb')
		#flag darwin $when_first_existing('/opt/homebrew/lib/libmysqlclient.dylib','/opt/homebrew/opt/mysql-client/lib/libmysqlclient.dylib','/usr/local/lib/libmysqlclient.dylib','/usr/local/opt/mysql-client/lib/libmysqlclient.dylib','/opt/homebrew/lib/libmariadb.dylib','/opt/homebrew/opt/mariadb-connector-c/lib/libmariadb.dylib','/usr/local/lib/libmariadb.dylib','/usr/local/opt/mariadb-connector-c/lib/libmariadb.dylib')
		#flag freebsd -I$when_first_existing('/usr/local/include/mysql','/usr/local/include/mariadb')
		#flag freebsd $when_first_existing('/usr/local/lib/libmysqlclient.so','/usr/local/lib/libmariadb.so')
		#flag openbsd -I$when_first_existing('/usr/local/include/mysql','/usr/local/include/mariadb')
		#flag openbsd $when_first_existing('/usr/local/lib/libmysqlclient.so','/usr/local/lib/libmariadb.so')
	}
}
#include <mysql.h>
$if cx_db_lazy ? {
	#include "@DIR/cxdb_mysql_lazy.h"
}
#include "@DIR/cxdb_mysql_bind.h"
#include "@DIR/cxdb_mysql_binlog.h"

// the binlog read's out-parameter, defined by cxdb_mysql_binlog.h — declared in this file, beside
// the header's #include, so V reads the header's definition and writes none of its own
struct C.cxdb_binlog_out {
mut:
	buf &u8
	len u64
	cap u64
	n   int
	err [512]char
}

@[typedef]
pub struct C.MYSQL {}

@[typedef]
pub struct C.MYSQL_RES {}

@[typedef]
pub struct C.MYSQL_FIELD {
	name &u8
}

@[typedef]
pub struct C.MYSQL_STMT {}

@[typedef]
pub struct C.MYSQL_BIND {}

fn C.mysql_init(mysql &C.MYSQL) &C.MYSQL
fn C.mysql_real_connect(mysql &C.MYSQL, host &char, user &char, passwd &char, db &char, port u32, unix_socket &char,
	client_flag u64) &C.MYSQL
fn C.mysql_close(sock &C.MYSQL)
fn C.mysql_error(mysql &C.MYSQL) &u8
fn C.mysql_real_query(mysql &C.MYSQL, q &u8, len u32) i32
fn C.mysql_store_result(mysql &C.MYSQL) &C.MYSQL_RES
fn C.mysql_num_fields(res &C.MYSQL_RES) i32
fn C.mysql_fetch_fields(res &C.MYSQL_RES) &C.MYSQL_FIELD
fn C.mysql_fetch_row(res &C.MYSQL_RES) &charptr
fn C.mysql_free_result(res &C.MYSQL_RES)
fn C.mysql_affected_rows(mysql &C.MYSQL) u64
fn C.mysql_stmt_init(mysql &C.MYSQL) &C.MYSQL_STMT
fn C.mysql_stmt_prepare(stmt &C.MYSQL_STMT, query charptr, len u32) i32
fn C.mysql_stmt_bind_param(stmt &C.MYSQL_STMT, bind &C.MYSQL_BIND) bool
fn C.mysql_stmt_execute(stmt &C.MYSQL_STMT) i32
fn C.mysql_stmt_close(stmt &C.MYSQL_STMT) bool
fn C.mysql_stmt_free_result(stmt &C.MYSQL_STMT) bool
fn C.mysql_stmt_error(stmt &C.MYSQL_STMT) &char
fn C.mysql_stmt_result_metadata(stmt &C.MYSQL_STMT) &C.MYSQL_RES
fn C.mysql_stmt_bind_result(stmt &C.MYSQL_STMT, bind &C.MYSQL_BIND) bool
fn C.mysql_stmt_fetch(stmt &C.MYSQL_STMT) i32
fn C.mysql_stmt_store_result(stmt &C.MYSQL_STMT) i32
fn C.mysql_stmt_fetch_column(stmt &C.MYSQL_STMT, bind &C.MYSQL_BIND, column u32, offset u64) i32
fn C.cxdb_mysql_ready(path &char) &char
fn C.cxdb_mysql_loaded() int

// mysql_lib_path is the libmysqlclient a lazy build loads: $CX_LIBMYSQLCLIENT when set, else the
// path the build named (-d cx_libmysqlclient=<path>), else its unversioned name for the loader's
// own search.
fn mysql_lib_path() string {
	if p := os.getenv_opt('CX_LIBMYSQLCLIENT') {
		if p != '' {
			return p
		}
	}
	built := $d('cx_libmysqlclient', '')
	if built != '' {
		return built
	}
	return $if macos { 'libmysqlclient.dylib' } $else { 'libmysqlclient.so' }
}

// mysql_lib_ready loads libmysqlclient on a lazy build's first mysql open (a no-op on a linked
// build), or answers why it cannot be loaded.
fn mysql_lib_ready() ! {
	$if cx_db_lazy ? {
		lib := mysql_lib_path()
		why := C.cxdb_mysql_ready(&char(lib.str))
		if why != unsafe { nil } {
			return error(unsafe { cstring_to_vstring(why) })
		}
	}
}

// mysql_lib_loaded answers whether libmysqlclient is in the process: on a lazy build, once the
// first mysql open has loaded it; on a linked build, always.
pub fn mysql_lib_loaded() bool {
	$if cx_db_lazy ? {
		return C.cxdb_mysql_loaded() != 0
	} $else {
		return true
	}
}
