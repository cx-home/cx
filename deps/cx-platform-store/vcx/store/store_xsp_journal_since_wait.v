@[has_globals]
module store

import cx
import sync.stdatomic
import time

// store_xsp_journal_since_wait.v — a served `since` that waits on the daemon
// (https://github.com/cx-home/cx-platform-store/issues/195). A client's since with wait-ms on a
// journal opened with lane "run" (jrn_served_since_wait) asked the daemon again every 2 ms until
// an entry arrived or the wait ended: ~15,000 requests for an idle 30 s wait. The client now
// sends `wait-ms=` on [journal-since …]; a since that finds no entry is PARKED here instead of
// answered empty: srv.mu is not held while it waits, and its own thread reads it again
//   - when a journal append in this process ends (g_sxj_append_gen: the daemon's own
//     append-all, any other listener's, an embedded handle's) — within a 2 ms poll of an atomic;
//   - every 250 ms (a writer in another process on a shared mount);
//   - at its deadline, where it answers what it reads (empty: the wait ended).
// The answer is the same credit-governed stream an unparked since gets. While a since is parked
// its peer waits on the daemon (its session's lock is held for the exchange, so it sends no
// heartbeat): SxConn.parked keeps the liveness sweep off it, and the window runs again from the
// answer. A wait-ms= outside 1..10000 is not parked: the since answers at once, as on a daemon
// that does not read the attribute (the client backs off against such a daemon).

__global (
	// journal appends this process ended (each append / append-all call, committed or refused):
	// a parked since reads again when it moves
	g_sxj_append_gen u64
	// since waits parked on this process's daemons now (each answered or dropped takes itself off)
	g_sxj_parked u64
)

const sxj_since_wait_max_ms = i64(10000)
const sxj_since_wait_tick_ms = i64(250)
const sxj_since_wait_poll_ms = 2

fn sxj_append_seen() {
	stdatomic.add_u64(&g_sxj_append_gen, 1)
}

// sxj_since_park_locked parks an empty journal-since that carries wait-ms=: true when parked
// (the answer comes from sxj_since_wait). Caller holds srv.mu.
fn sxj_since_park_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node, window i64, windowed bool) bool {
	if req.name != 'journal-since' || !req.has_attr('wait-ms') {
		return false
	}
	w := req.attr('wait-ms').i64()
	if w < 1 || w > sxj_since_wait_max_ms {
		return false
	}
	stdatomic.add_u64(&c.parked, 1)
	stdatomic.add_u64(&g_sxj_parked, 1)
	gen := stdatomic.load_u64(&g_sxj_append_gen)
	spawn sxj_since_wait(mut srv, c.id, stream, req, local, window, windowed, sx_now_ms() + w,
		gen)
	return true
}

// sxj_since_wait — the parked since's own thread: it reads the since again under srv.mu when an
// append ended in this process, every sxj_since_wait_tick_ms, and at the deadline
fn sxj_since_wait(mut srv StoreXspServer, conn_id int, stream i64, req cx.Element, local cx.Node, window i64, windowed bool, deadline i64, gen0 u64) {
	mut gen := gen0
	mut tick := sx_now_ms() + sxj_since_wait_tick_ms
	for {
		time.sleep(sxj_since_wait_poll_ms * time.millisecond)
		now := sx_now_ms()
		g := stdatomic.load_u64(&g_sxj_append_gen)
		last := now >= deadline || svc_shutdown_requested()
		if g == gen && now < tick && !last {
			continue
		}
		gen = g
		tick = now + sxj_since_wait_tick_ms
		srv.mu.lock()
		done := sxj_since_wait_turn_locked(mut srv, conn_id, stream, req, local, window, windowed,
			last)
		srv.mu.unlock()
		if done {
			return
		}
	}
}

// sxj_since_wait_turn_locked reads the parked since once: true when it is answered (an entry, a
// refusal, the wait's end) or its connection is gone. Caller holds srv.mu.
fn sxj_since_wait_turn_locked(mut srv StoreXspServer, conn_id int, stream i64, req cx.Element, local cx.Node, window i64, windowed bool, last bool) bool {
	mut c := srv.conns[conn_id] or {
		// the connection closed: nothing to answer
		sxj_since_done()
		return true
	}
	if !c.open {
		sxj_since_done()
		return true
	}
	items := sxj_stream_items(mut srv, mut c, stream, req, local) or {
		// a refusal, answered by sxj_stream_items
		sxj_since_unpark(mut c)
		return true
	}
	if items.len == 0 && !last {
		return false
	}
	sxj_since_unpark(mut c)
	sx_conn_read_mark(mut c, items.len)
	c.streams[stream] = &SxStream{
		items:    items
		credits:  window
		windowed: windowed
	}
	sx_pump_stream_locked(mut srv, mut c, stream)
	return true
}

// sxj_since_unpark — the parked since is answered: the peer's window runs again from here
fn sxj_since_unpark(mut c SxConn) {
	stdatomic.sub_u64(&c.parked, 1)
	c.last_seen = sx_now_ms()
	sxj_since_done()
}

// sxj_since_done — a parked since left the daemon (answered, or its connection gone)
fn sxj_since_done() {
	stdatomic.sub_u64(&g_sxj_parked, 1)
}
