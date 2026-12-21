// cxdb_mysql_bind.h — the three MYSQL_BIND setters sql_mysql_d_cx_db_mysql.v
// needs (RULED: DBLANE-1, DBNUL-1). The V fork declares C.MYSQL_BIND with its
// fields private to module db.mysql, and its own binding entry points reach
// only the connection it keeps private, so a MYSQL_BIND this module fills has
// to be filled here, in C, beside libmysqlclient's header. Each setter clears
// the whole struct first: every field the C API reads and the V declaration
// does not name is zero.
#ifndef CXDB_MYSQL_BIND_H
#define CXDB_MYSQL_BIND_H
#include <string.h>

// a present parameter: text, `*len` bytes at `s`.
static inline void cxdb_mysql_bind_text(MYSQL_BIND *b, const char *s, unsigned long *len) {
	memset(b, 0, sizeof(*b));
	b->buffer_type = MYSQL_TYPE_STRING;
	b->buffer = (void *)s;
	b->buffer_length = *len;
	b->length = len;
}

// an absent parameter: SQL NULL at its position.
static inline void cxdb_mysql_bind_null(MYSQL_BIND *b) {
	memset(b, 0, sizeof(*b));
	b->buffer_type = MYSQL_TYPE_NULL;
}

// a result column read as text into `cap` bytes at `buf` (cap 0: report the
// length only), its length and NULL-ness written back through `len`, `is_null`.
static inline void cxdb_mysql_bind_out(MYSQL_BIND *b, void *buf, unsigned long cap, unsigned long *len, bool *is_null) {
	memset(b, 0, sizeof(*b));
	b->buffer_type = MYSQL_TYPE_STRING;
	b->buffer = buf;
	b->buffer_length = cap;
	b->length = len;
	b->is_null = is_null;
}
#endif
