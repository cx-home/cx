// cxdb_mysql_lazy.h — cx-private#2022: the mysql engine's libmysqlclient, loaded on its first open.
//
// Included only by a lazy build (`-d cx_db_lazy`, sql_mysql_link_d_cx_db_mysql.v), after <mysql.h>
// and before cxdb_mysql_bind.h / cxdb_mysql_binlog.h: the binary links nothing of libmysqlclient,
// and every entry point the engine calls — from V (sql_mysql_d_cx_db_mysql.v) and from the binlog
// header — is a pointer this header fills from the library dlopen'd on the first
// `cxdb_mysql_ready`. Each name is redefined below to its pointer, so the calls read as
// libmysqlclient's API. CXDB_MYSQL_FNS is the whole list: a name missing from it is a direct
// reference, and the link fails (no -lmysqlclient is passed), never a silent eager load.
#ifndef CXDB_MYSQL_LAZY_H
#define CXDB_MYSQL_LAZY_H

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>

#define CXDB_MYSQL_FNS(X) \
	X(mysql_init) X(mysql_real_connect) X(mysql_close) X(mysql_error) X(mysql_sqlstate) \
	X(mysql_query) X(mysql_real_query) X(mysql_store_result) X(mysql_field_count) \
	X(mysql_num_fields) X(mysql_fetch_fields) X(mysql_fetch_row) X(mysql_fetch_lengths) \
	X(mysql_free_result) X(mysql_affected_rows) X(mysql_insert_id) \
	X(mysql_stmt_init) X(mysql_stmt_prepare) X(mysql_stmt_param_count) X(mysql_stmt_bind_param) \
	X(mysql_stmt_execute) X(mysql_stmt_result_metadata) X(mysql_stmt_bind_result) \
	X(mysql_stmt_store_result) X(mysql_stmt_fetch) X(mysql_stmt_fetch_column) \
	X(mysql_stmt_free_result) X(mysql_stmt_close) X(mysql_stmt_error) X(mysql_stmt_sqlstate) \
	X(mysql_stmt_affected_rows) X(mysql_stmt_insert_id) \
	X(mysql_binlog_open) X(mysql_binlog_fetch) X(mysql_binlog_close)

#define CXDB_MYSQL_PTR(f) static __typeof__(&f) cxdb_my_##f;
CXDB_MYSQL_FNS(CXDB_MYSQL_PTR)
#undef CXDB_MYSQL_PTR

static pthread_mutex_t cxdb_my_mu = PTHREAD_MUTEX_INITIALIZER;
static int cxdb_my_state; // 0 not tried, 1 loaded, 2 failed (cxdb_my_err says why)
static char cxdb_my_err[768];

// cxdb_mysql_ready loads libmysqlclient from `path` on the first call, under a lock, and answers
// NULL once it is loaded with every entry point, else the reason (the same on every later call).
static const char *cxdb_mysql_ready(const char *path) {
	pthread_mutex_lock(&cxdb_my_mu);
	if (cxdb_my_state == 0) {
		void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
		cxdb_my_state = 1;
		if (h == NULL) {
			const char *why = dlerror();
			snprintf(cxdb_my_err, sizeof cxdb_my_err, "cannot load libmysqlclient (%s): %s", path,
				why ? why : "dlopen failed");
			cxdb_my_state = 2;
		}
#define CXDB_MYSQL_SYM(f) \
	if (cxdb_my_state == 1 && !(cxdb_my_##f = (__typeof__(&f))dlsym(h, #f))) { \
		snprintf(cxdb_my_err, sizeof cxdb_my_err, "cannot load libmysqlclient (%s): it has no %s", \
			path, #f); \
		cxdb_my_state = 2; \
	}
		CXDB_MYSQL_FNS(CXDB_MYSQL_SYM)
#undef CXDB_MYSQL_SYM
	}
	int st = cxdb_my_state;
	pthread_mutex_unlock(&cxdb_my_mu);
	return st == 1 ? NULL : cxdb_my_err;
}

// cxdb_mysql_loaded answers 1 once libmysqlclient is loaded with every entry point (a test reads it).
static int cxdb_mysql_loaded(void) {
	pthread_mutex_lock(&cxdb_my_mu);
	int st = cxdb_my_state;
	pthread_mutex_unlock(&cxdb_my_mu);
	return st == 1;
}

#define mysql_init cxdb_my_mysql_init
#define mysql_real_connect cxdb_my_mysql_real_connect
#define mysql_close cxdb_my_mysql_close
#define mysql_error cxdb_my_mysql_error
#define mysql_sqlstate cxdb_my_mysql_sqlstate
#define mysql_query cxdb_my_mysql_query
#define mysql_real_query cxdb_my_mysql_real_query
#define mysql_store_result cxdb_my_mysql_store_result
#define mysql_field_count cxdb_my_mysql_field_count
#define mysql_num_fields cxdb_my_mysql_num_fields
#define mysql_fetch_fields cxdb_my_mysql_fetch_fields
#define mysql_fetch_row cxdb_my_mysql_fetch_row
#define mysql_fetch_lengths cxdb_my_mysql_fetch_lengths
#define mysql_free_result cxdb_my_mysql_free_result
#define mysql_affected_rows cxdb_my_mysql_affected_rows
#define mysql_insert_id cxdb_my_mysql_insert_id
#define mysql_stmt_init cxdb_my_mysql_stmt_init
#define mysql_stmt_prepare cxdb_my_mysql_stmt_prepare
#define mysql_stmt_param_count cxdb_my_mysql_stmt_param_count
#define mysql_stmt_bind_param cxdb_my_mysql_stmt_bind_param
#define mysql_stmt_execute cxdb_my_mysql_stmt_execute
#define mysql_stmt_result_metadata cxdb_my_mysql_stmt_result_metadata
#define mysql_stmt_bind_result cxdb_my_mysql_stmt_bind_result
#define mysql_stmt_store_result cxdb_my_mysql_stmt_store_result
#define mysql_stmt_fetch cxdb_my_mysql_stmt_fetch
#define mysql_stmt_fetch_column cxdb_my_mysql_stmt_fetch_column
#define mysql_stmt_free_result cxdb_my_mysql_stmt_free_result
#define mysql_stmt_close cxdb_my_mysql_stmt_close
#define mysql_stmt_error cxdb_my_mysql_stmt_error
#define mysql_stmt_sqlstate cxdb_my_mysql_stmt_sqlstate
#define mysql_stmt_affected_rows cxdb_my_mysql_stmt_affected_rows
#define mysql_stmt_insert_id cxdb_my_mysql_stmt_insert_id
#define mysql_binlog_open cxdb_my_mysql_binlog_open
#define mysql_binlog_fetch cxdb_my_mysql_binlog_fetch
#define mysql_binlog_close cxdb_my_mysql_binlog_close

#endif
