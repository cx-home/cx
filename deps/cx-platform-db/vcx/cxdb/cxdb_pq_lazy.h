// cxdb_pq_lazy.h — cx-private#2022: the postgres engine's libpq, loaded on its first open.
//
// Included only by a lazy build (`-d cx_db_lazy`, sql_pg_link_d_cx_db_pg.v), after <libpq-fe.h>:
// the binary links nothing of libpq, and every libpq entry point the engine calls is a pointer
// this header fills from the library dlopen'd on the first `cxdb_pq_ready`. Each name the engine
// calls is redefined below to its pointer, so the engine's own calls (sql_pg_d_cx_db_pg.v) read as
// libpq's API and need no wrapper. CXDB_PQ_FNS is the whole list: a name missing from it is a
// direct reference, and the link fails (no -lpq is passed), never a silent eager load.
#ifndef CXDB_PQ_LAZY_H
#define CXDB_PQ_LAZY_H

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>

#define CXDB_PQ_FNS(X) \
	X(PQconnectdb) X(PQstatus) X(PQerrorMessage) X(PQfinish) X(PQexec) X(PQexecParams) \
	X(PQresultStatus) X(PQresultErrorField) X(PQnfields) X(PQntuples) X(PQfname) \
	X(PQgetisnull) X(PQgetvalue) X(PQclear)

#define CXDB_PQ_PTR(f) static __typeof__(&f) cxdb_pq_##f;
CXDB_PQ_FNS(CXDB_PQ_PTR)
#undef CXDB_PQ_PTR

static pthread_mutex_t cxdb_pq_mu = PTHREAD_MUTEX_INITIALIZER;
static int cxdb_pq_state; // 0 not tried, 1 loaded, 2 failed (cxdb_pq_err says why)
static char cxdb_pq_err[768];

// cxdb_pq_ready loads libpq from `path` on the first call, under a lock, and answers NULL once
// it is loaded with every entry point, else the reason (the same reason on every later call).
static const char *cxdb_pq_ready(const char *path) {
	pthread_mutex_lock(&cxdb_pq_mu);
	if (cxdb_pq_state == 0) {
		void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
		cxdb_pq_state = 1;
		if (h == NULL) {
			const char *why = dlerror();
			snprintf(cxdb_pq_err, sizeof cxdb_pq_err, "cannot load libpq (%s): %s", path,
				why ? why : "dlopen failed");
			cxdb_pq_state = 2;
		}
#define CXDB_PQ_SYM(f) \
	if (cxdb_pq_state == 1 && !(cxdb_pq_##f = (__typeof__(&f))dlsym(h, #f))) { \
		snprintf(cxdb_pq_err, sizeof cxdb_pq_err, "cannot load libpq (%s): it has no %s", path, #f); \
		cxdb_pq_state = 2; \
	}
		CXDB_PQ_FNS(CXDB_PQ_SYM)
#undef CXDB_PQ_SYM
	}
	int st = cxdb_pq_state;
	pthread_mutex_unlock(&cxdb_pq_mu);
	return st == 1 ? NULL : cxdb_pq_err;
}

// cxdb_pq_loaded answers 1 once libpq is loaded with every entry point (a test reads it).
static int cxdb_pq_loaded(void) {
	pthread_mutex_lock(&cxdb_pq_mu);
	int st = cxdb_pq_state;
	pthread_mutex_unlock(&cxdb_pq_mu);
	return st == 1;
}

#define PQconnectdb cxdb_pq_PQconnectdb
#define PQstatus cxdb_pq_PQstatus
#define PQerrorMessage cxdb_pq_PQerrorMessage
#define PQfinish cxdb_pq_PQfinish
#define PQexec cxdb_pq_PQexec
#define PQexecParams cxdb_pq_PQexecParams
#define PQresultStatus cxdb_pq_PQresultStatus
#define PQresultErrorField cxdb_pq_PQresultErrorField
#define PQnfields cxdb_pq_PQnfields
#define PQntuples cxdb_pq_PQntuples
#define PQfname cxdb_pq_PQfname
#define PQgetisnull cxdb_pq_PQgetisnull
#define PQgetvalue cxdb_pq_PQgetvalue
#define PQclear cxdb_pq_PQclear

#endif
