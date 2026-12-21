// cxdb_mysql_binlog.h — the mysql engine's binlog read (cx-platform-connector#27,
// the mysql slice of sync.md §3.4; RULED: STREAM-1). libmysqlclient's binary-log
// interface (mysql_binlog_open / _fetch / _close = COM_BINLOG_DUMP) on a
// connection of its own, NON-BLOCKING (dump flag 1: the server answers an EOF at
// the end of the log instead of waiting). The session declares the server's own
// checksum algorithm (@source_binlog_checksum = @@global.binlog_checksum), as a
// replica does: every event is its 19-byte v4 header, its body and — when the
// server logs one — a CRC32 footer, which the FORMAT_DESCRIPTION event announces
// and the decode reads past (measured on 8.4.11: declaring 'NONE' did not remove
// the footer, so the read says what the log carries rather than ask for less). Up to `max` events from (file, pos) are appended to `o` as
// [u32 little-endian length][event bytes] — the OK byte the protocol puts in front
// of each packet is dropped. Answers 0, or -1 with the server's words in o->err.
#ifndef CXDB_MYSQL_BINLOG_H
#define CXDB_MYSQL_BINLOG_H
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

typedef struct cxdb_binlog_out {
	unsigned char *buf;
	unsigned long len;
	unsigned long cap;
	int n;
	char err[512];
} cxdb_binlog_out;

static inline int cxdb_binlog_put(cxdb_binlog_out *o, const unsigned char *p, unsigned long n) {
	if (o->len + n + 4 > o->cap) {
		unsigned long c = o->cap ? o->cap * 2 : 65536;
		while (c < o->len + n + 4) c *= 2;
		unsigned char *b = (unsigned char *)realloc(o->buf, c);
		if (!b) { snprintf(o->err, sizeof o->err, "out of memory reading the binlog"); return -1; }
		o->buf = b; o->cap = c;
	}
	o->buf[o->len] = n & 0xff; o->buf[o->len + 1] = (n >> 8) & 0xff;
	o->buf[o->len + 2] = (n >> 16) & 0xff; o->buf[o->len + 3] = (n >> 24) & 0xff;
	memcpy(o->buf + o->len + 4, p, n);
	o->len += n + 4; o->n++;
	return 0;
}

static inline int cxdb_mysql_binlog_read(MYSQL *m, const char *file, unsigned long long pos,
		unsigned int server_id, int max, cxdb_binlog_out *o) {
	if (mysql_query(m, "SET @source_binlog_checksum = @@global.binlog_checksum, @master_binlog_checksum = @@global.binlog_checksum")) {
		snprintf(o->err, sizeof o->err, "%s", mysql_error(m)); return -1;
	}
	MYSQL_RPL rpl;
	memset(&rpl, 0, sizeof rpl);
	rpl.file_name = file;
	rpl.file_name_length = strlen(file);
	rpl.start_position = pos;
	rpl.server_id = server_id;
	rpl.flags = 1; /* BINLOG_DUMP_NON_BLOCK */
	if (mysql_binlog_open(m, &rpl)) { snprintf(o->err, sizeof o->err, "%s", mysql_error(m)); return -1; }
	int rc = 0;
	while (o->n < max) {
		if (mysql_binlog_fetch(m, &rpl)) { snprintf(o->err, sizeof o->err, "%s", mysql_error(m)); rc = -1; break; }
		if (rpl.size == 0 || rpl.buffer == NULL) break; /* the end of the log */
		if (rpl.size < 2) continue;
		if (cxdb_binlog_put(o, rpl.buffer + 1, rpl.size - 1)) { rc = -1; break; }
	}
	mysql_binlog_close(m, &rpl);
	return rc;
}
#endif
