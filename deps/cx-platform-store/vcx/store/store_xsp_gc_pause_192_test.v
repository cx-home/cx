module store

import sync.stdatomic

// cx-platform-store#192 (box-p-rs192bk 851a2089, the liveness fn alone r10): three connections
// were swept at once, silent 363-396 ms at a 300 ms window, with nothing unread in their sockets
// (the #139 check) and the sweep on time. A bulk docs-put's release runs a stop-the-world
// collection (sx_bulk_release) that freezes every reader: one that has read a peer's ping into its
// buffer but not yet stamped `heard` reads as silent to a sweeper that runs before it does. The
// collection is the daemon's own work, never the peer's silence (xsp.md §5.1): the window does
// not count it.
fn gp192_conn(now i64, heard_ago i64) &SxConn {
	return &SxConn{
		id:          5
		open:        true
		established: true
		registered:  true
		last_seen:   now - heard_ago
		heard:       u64(now - heard_ago)
		fed:         u64(now - heard_ago)
		created:     now - 5000
		out:         sx_out_queue()
	}
}

fn gp192_mark(started i64, ended i64) {
	stdatomic.store_u64(&sx_gc_mark.started, u64(started))
	stdatomic.store_u64(&sx_gc_mark.ended, u64(ended))
}

fn test_a_bulk_collection_inside_the_silence_is_not_the_peers_silence() {
	now := sx_now_ms()
	c := gp192_conn(now, 400)
	// a 300 ms collection ran 350..50 ms ago: the peer was silent 100 ms of the daemon's time
	gp192_mark(now - 350, now - 50)
	assert !sx_conn_silent(c, now, 300), 'heard 400 ms ago, 300 ms of it a bulk collection that froze the readers: swept as silent at a 300 ms window'
	// a collection still running counts up to now
	gp192_mark(now - 200, now - 1000)
	assert !sx_conn_silent(c, now, 300), 'heard 400 ms ago, a bulk collection running the last 200 ms: swept as silent'
	gp192_mark(0, 0)
}

// the control: a collection before the peer's last frame takes nothing off its silence
fn test_a_collection_before_the_last_frame_leaves_the_silence_whole() {
	now := sx_now_ms()
	c := gp192_conn(now, 400)
	gp192_mark(now - 900, now - 500)
	assert sx_conn_silent(c, now, 300), 'heard 400 ms ago, the collection ended 100 ms before that: still silent past the window'
	gp192_mark(0, 0)
	assert sx_conn_silent(c, now, 300), 'no collection: silent 400 ms at a 300 ms window'
}
