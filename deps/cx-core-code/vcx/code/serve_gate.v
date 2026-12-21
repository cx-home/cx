@[has_globals]
module code

import sync
import sync.stdatomic
import time

// ── the serve gate: a sched callback never runs beside a request handler ─────
// (cx-core-code#98; sched.md §2.6)
//
// A served process evaluates request handlers on the listener's executor
// threads, CONCURRENTLY — the http engine's throughput model (a handler races
// another handler only where the program asked for that: `serial` is the
// opt-out, RULED: 1411-a). A `sched` callback is not a handler. §2.6 fires it
// "inside the evaluator, on the fiber that armed the timer", and the serving
// fiber's park (`[?http-service … [block true]]`, `[$http:serve … block]`) is
// that fiber's safepoint. Before this gate the park applied the callback while
// the executors went on serving, so a handler ran beside it over the state the
// evaluator keeps per PROCESS: the handler ran under the callback's `[effects]`
// admission (`g_active_caps` — CXER0271 on a capability the process holds) and
// both touched one Store handle (CXER1140), with no `[par]` and no worker in
// the program.
//
// The gate is a reader/writer exclusion between the two:
//
//   READERS  — request handlers. net's dispatch_request enters around each
//              request (serve_gate_enter / serve_gate_leave). Handlers never
//              wait for each other: three atomic operations a request, no
//              mutex, so the concurrent engine keeps its throughput.
//   WRITER   — a sched callback application (sch_pump, before it fires a
//              callable timer). It closes the gate to new requests, waits for
//              the in-flight ones to finish, runs, and opens the gate again: a
//              request that arrives meanwhile waits until the callback
//              returns, exactly as on a single serving fiber.
//
// BLOCKING POINTS YIELD. A thread that blocks at a §10.5.4 safepoint (the
// `[?sleep]` slices, the 1 ms channel polls, `[?await]`) evaluates nothing
// while it waits, so it gives its side of the gate up for the wait
// (serve_gate_yield / serve_gate_resume, beside the turn's own yield): a
// handler parked on a channel does not hold a due callback off, and a callback
// that waits (a retry's back-off sleep, a `?receive … deadline=`) does not
// stall the service. A yielding CALLBACK also hands the process its own
// capability set back for the wait — the set the callback's `[effects]`
// narrowed is the callback's, not the process's — and re-installs its set when
// it resumes (after the requests let in meanwhile have finished).
//
// BOUNDED FIRST ENTRY. A handler blocked somewhere that is NOT a safepoint —
// an outbound request to its own service, say — never yields, and a writer
// that waited for it forever while holding new requests off would deadlock
// that pair. The writer therefore waits at most serve_gate_drain_ms for the
// in-flight requests to drain; when they do not, it reopens the gate, leaves
// the timer due, and does not try again for serve_gate_backoff_ms (requests
// flow in that window). The timer fires at a later safepoint, late but never
// beside a handler.
//
// A process that serves nothing pays one atomic load per callback fire and
// nothing on any other path: no reader ever enters, so in-flight is 0.

const serve_gate_drain_ms = i64(1000)
const serve_gate_backoff_ms = i64(100)

// Writers (the program thread's park and any [?worker] lineage's pump) are
// serialized among themselves by this mutex; readers never touch it.
const g_serve_gate_wmu = &sync.Mutex(sync.new_mutex())

__global (
	// requests evaluating right now (readers that entered and did not yield)
	g_serve_gate_inflight u64
	// 1 while a writer holds the gate or is draining it for entry
	g_serve_gate_closed u64
	// sys_mono_now() ns before which a writer that failed to drain does not
	// close the gate again (written only under g_serve_gate_wmu)
	g_serve_gate_backoff_until i64
	// the capability set the outermost writer found installed when it entered
	// — the process's own, restored around each yield of the callback
	g_serve_gate_base_caps voidptr
)

@[thread_local]
__global (
	// this thread's reader depth (a handler re-enters through a nested serve
	// dispatch on its own thread) and writer depth (a callback that blocks
	// pumps again on its own thread)
	g_serve_gate_rdepth int
	g_serve_gate_wdepth int
)

// serve_gate_reader_wait admits the calling thread as one in-flight request,
// waiting while the gate is closed. The increment-then-recheck pairs with the
// writer's close-then-read-in-flight (both sequentially consistent), so a
// reader and a writer can never both believe they are alone.
fn serve_gate_reader_wait() {
	for {
		if stdatomic.load_u64(&g_serve_gate_closed) == 0 {
			stdatomic.add_u64(&g_serve_gate_inflight, 1)
			if stdatomic.load_u64(&g_serve_gate_closed) == 0 {
				return
			}
			stdatomic.sub_u64(&g_serve_gate_inflight, 1)
		}
		time.sleep(time.millisecond)
	}
}

// serve_gate_enter marks the calling thread as evaluating a request handler —
// net's dispatch_request calls it before the handler and serve_gate_leave
// after. Waits while a sched callback runs.
pub fn serve_gate_enter() {
	if g_serve_gate_rdepth > 0 {
		g_serve_gate_rdepth++
		return
	}
	if g_serve_gate_wdepth > 0 {
		// a callback serving a request on its own thread (an in-process
		// dispatch) already excludes every other handler
		return
	}
	serve_gate_reader_wait()
	g_serve_gate_rdepth = 1
}

// serve_gate_leave ends one serve_gate_enter.
pub fn serve_gate_leave() {
	if g_serve_gate_rdepth == 0 {
		return
	}
	g_serve_gate_rdepth--
	if g_serve_gate_rdepth == 0 {
		stdatomic.sub_u64(&g_serve_gate_inflight, 1)
	}
}

// serve_gate_in_handler answers whether the calling thread is evaluating a
// request handler. sch_pump fires nothing there: a handler is not the fiber
// that armed the main lineage's timers, and firing a callback from inside a
// reader would wait on itself.
pub fn serve_gate_in_handler() bool {
	return g_serve_gate_rdepth > 0
}

// serve_gate_drained waits until no request is in flight, at most `max_ms`
// (unbounded when max_ms <= 0). The gate must already be closed.
fn serve_gate_drained(max_ms i64) bool {
	start := time.sys_mono_now()
	for stdatomic.load_u64(&g_serve_gate_inflight) != 0 {
		if max_ms > 0 && i64(time.sys_mono_now() - start) >= max_ms * 1_000_000 {
			return false
		}
		time.sleep(time.millisecond)
	}
	return true
}

// serve_gate_write_enter takes the gate for a sched callback. Answers false —
// fire nothing now — when in-flight requests did not drain within the bound
// (or the last attempt's back-off has not passed); the timer stays due.
pub fn serve_gate_write_enter() bool {
	if g_serve_gate_wdepth > 0 {
		g_serve_gate_wdepth++
		return true
	}
	mut mu := unsafe { g_serve_gate_wmu }
	mu.@lock()
	if g_serve_gate_backoff_until != 0 && i64(time.sys_mono_now()) < g_serve_gate_backoff_until {
		mu.unlock()
		return false
	}
	stdatomic.store_u64(&g_serve_gate_closed, 1)
	if !serve_gate_drained(serve_gate_drain_ms) {
		stdatomic.store_u64(&g_serve_gate_closed, 0)
		g_serve_gate_backoff_until = i64(time.sys_mono_now()) + serve_gate_backoff_ms * 1_000_000
		mu.unlock()
		return false
	}
	g_serve_gate_backoff_until = 0
	g_serve_gate_base_caps = caps_snapshot()
	g_serve_gate_wdepth = 1
	return true
}

// serve_gate_write_leave ends one serve_gate_write_enter.
pub fn serve_gate_write_leave() {
	if g_serve_gate_wdepth == 0 {
		return
	}
	g_serve_gate_wdepth--
	if g_serve_gate_wdepth > 0 {
		return
	}
	stdatomic.store_u64(&g_serve_gate_closed, 0)
	mut mu := unsafe { g_serve_gate_wmu }
	mu.unlock()
}

// ServeGateHold is what serve_gate_yield gave up, for serve_gate_resume.
pub struct ServeGateHold {
	rdepth int
	wdepth int
	caps   voidptr
}

// serve_gate_yield gives up the calling thread's side of the gate around a
// blocking wait (a safepoint) and answers what to take back. A no-op hold for
// a thread that holds neither side — every thread of a program that serves
// nothing.
pub fn serve_gate_yield() ServeGateHold {
	if g_serve_gate_rdepth > 0 {
		d := g_serve_gate_rdepth
		g_serve_gate_rdepth = 0
		stdatomic.sub_u64(&g_serve_gate_inflight, 1)
		return ServeGateHold{
			rdepth: d
		}
	}
	if g_serve_gate_wdepth > 0 {
		d := g_serve_gate_wdepth
		cur := caps_snapshot()
		// the requests let in during the wait run under the process's set,
		// not under the callback's `[effects]` narrowing
		caps_restore(g_serve_gate_base_caps)
		g_serve_gate_wdepth = 0
		stdatomic.store_u64(&g_serve_gate_closed, 0)
		mut mu := unsafe { g_serve_gate_wmu }
		mu.unlock()
		return ServeGateHold{
			wdepth: d
			caps:   cur
		}
	}
	return ServeGateHold{}
}

// serve_gate_resume takes back what serve_gate_yield gave up. A callback
// resuming waits, unbounded, for the requests admitted during its wait: it is
// mid-application and cannot step back.
pub fn serve_gate_resume(h ServeGateHold) {
	if h.rdepth > 0 {
		serve_gate_reader_wait()
		g_serve_gate_rdepth = h.rdepth
		return
	}
	if h.wdepth > 0 {
		mut mu := unsafe { g_serve_gate_wmu }
		mu.@lock()
		stdatomic.store_u64(&g_serve_gate_closed, 1)
		serve_gate_drained(0)
		g_serve_gate_base_caps = caps_snapshot()
		caps_restore(h.caps)
		g_serve_gate_wdepth = h.wdepth
	}
}

// safepoint_sleep is the blocking wait of every §10.5.4 safepoint: the
// evaluator gives up its side of the serve gate for the sleep and takes it
// back before the safepoint's sched pump runs.
fn safepoint_sleep(d time.Duration) {
	hold := serve_gate_yield()
	time.sleep(d)
	serve_gate_resume(hold)
}
