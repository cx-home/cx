module store

import os

// store.md §10.1 Resident memory (cx-platform-store#58): a daemon that has served a bulk write
// returns the collector's idle pages before it answers it. The load's garbage (each 10,000-document
// docs-put decodes, renders and hashes its documents) left the collector's pool at its high water:
// cx-platform-reference#22's daemon read 487-641 MB resident without the text index over a live heap
// of 96-134 MB at 1,000,000 documents (box-2 11-08), and nothing in an idle daemon runs a cycle to
// trim it. sx_bulk_release runs an explicit collection after a docs-put of sx_bulk_release_docs
// documents or more (the collector's explicit collect returns every pooled page, vgc_pool_trim_all).

// the process's resident set, KB (what reference#22 reads of the daemon)
fn br_rss_kb() i64 {
	r := os.execute('ps -o rss= -p ${os.getpid()}')
	return r.output.trim_space().i64()
}

// a load's shape: a batch's working set held, then dropped (the daemon's batches are garbage once
// answered); a small collection cycle later it is the collector's pool, still resident
fn br_batch(mb int) {
	mut held := [][]string{}
	for _ in 0 .. mb * 16 {
		mut xs := []string{cap: 512}
		for j in 0 .. 512 {
			xs << 'batch-${j}-padding-padding-padding-padding-padding-padding-padding-padding-padding-padding-padding'
		}
		held << xs
	}
	assert held.len == mb * 16
	held = [][]string{}
	// the next batch's allocation runs a cycle: the dropped pages go to the pool
	mut churn := 0
	for _ in 0 .. 4096 {
		churn += 'x${churn}'.len
	}
	assert churn > 0
}

fn test_a_bulk_write_returns_the_collectors_idle_pages() {
	br_batch(256)
	sx_bulk_release(10) // a small write: no collection of its own
	before := br_rss_kb()
	assert before > 200 * 1024, 'the batch left ${before / 1024} MB resident (the test needs a pool to return)'
	sx_bulk_release(sx_bulk_release_docs)
	after := br_rss_kb()
	assert after < before / 2, 'after a bulk write the daemon is still ${after / 1024} MB resident (was ${before / 1024} MB after the batch)'
}

// a connection that wrote in bulk returns the collector's idle pages when it closes: the last batch's
// request, frame and answer become garbage only then, and an idle daemon runs no cycle that would
// trim them (cell release-epic-428: 28 MB live, 149 MB pooled and resident after the 1 M load)
fn test_a_bulk_writers_close_returns_the_collectors_idle_pages() {
	mut c := &SxConn{
		id:   2
		open: true
	}
	br_batch(256)
	sx_conn_closed_release(c) // no bulk write on it: nothing to do
	before := br_rss_kb()
	assert before > 200 * 1024, 'the batch left ${before / 1024} MB resident (the test needs a pool to return)'
	sx_conn_bulk_mark(mut c, sx_bulk_release_docs)
	sx_conn_closed_release(c)
	after := br_rss_kb()
	assert after < before / 2, 'after a bulk writer closed the daemon is still ${after / 1024} MB resident (was ${before / 1024} MB)'
}
