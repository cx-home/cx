@[has_globals]
module cxnet
import code {
	CapCarry,
	cap_thread_carry,
	caps_thread_adopt,
	caps_thread_pop_net_denies,
	caps_thread_unadopt,
	eval_turn_acquire,
	eval_turn_release,
	serve_gate_enter,
	serve_gate_leave,
	Frame,
	frame_of_map,
	FramePool,
	frame_pool_new,
	frame_borrow,
	frame_return,
	ClosureTable,
	MatchEnv,
	merge_dyn_context,
	ProgramState,
	ResourceRecord,
	Scope,
	ServiceRecord,
	apply_fn_value,
	eval_node,
	http_node_str,
	http_sse_frame_event,
	// #1393: the [auth …] seam's err-value test, the same one services.v uses
	is_err_value,
	is_fn_value,
	render,
	scalar_to_text,
	scalar_octets,
}

import cx
import os
import net
import runtime
import transport.picoev
import transport.picohttpparser
import strings
import sync
import time

#include <errno.h>

// services_listener.v — real-socket HTTP/1.1 listener for [?http-service]
//
// This file owns the picoev + picohttpparser surface (the cx-native
// server-leg backend; spec/02-inprogress/stdlib_http.md §9). Keeping it
// isolated from services.v (otherwise pure data-plumbing) lets the
// substrate compile under build modes that don't link the event-loop
// stack (the `_d_wasm32_emcc` sibling stubs it out), and makes the wire
// emitter a single grep target.
//
// The isolation bench (fe99c6ea) settled the backend question
// empirically: the request path is transport-bound (~93.5% of
// wall-clock on V's blocking net.http serve), so this listener runs a
// picoev event loop driving picohttpparser instead of a
// thread-per-request accept-loop.
//
// Spawned by `start_http_listener` when the trigger fires. The loop:
//   1. binds an OS socket on `bind_host:port` (defaulting to LOOPBACK,
//      listener_default_host, when bind_host is empty) — picoev.new() binds synchronously,
//   2. accepts + reads + parses each HTTP/1.1 request via picohttpparser
//      inside the event loop,
//   3. looks up the matching resource via match_resource, evaluates the
//      handler body in a per-request MatchEnv clone (with $request bound
//      and cx-service-root stashed into dyn_context), maps the
//      [response …] envelope onto the wire,
//   4. sends the response directly on the connection fd (C.send) so a
//      large static-file body is NOT capped by picoev's per-fd write
//      buffer (max_write).
//
// Concurrency model mirrors par_eval.v: each request-handler clones
// bindings + closures, shares `&ProgramState` via pointer. The
// `state_locks.v` mutexes already cover concurrent map mutations.
//
// KNOWN LIMITATION (increment-2): picoev exposes only an infinite
// `serve()` (no `loop_once`/break). In-process `[?stop]` therefore
// flips the service to `stopped` (subsequent requests get 503) but does
// NOT close the listening socket until process exit — the serve thread
// leaks. A clean stop (and SSE held-open fds) needs a small picoev fork
// patch, deferred to a single later increment. No test exercises
// in-process stop-then-continue; `[block true]` programs are killed by
// signal, which tears the socket down with the process.

// ListenerMode selects how a parsed request is dispatched:
//   .service — directive `[?http-service]`: route via match_resource over
//              the service's [resource] table (path-params, HEAD→GET).
//   .handler — module `[$http:serve url $handler]`: invoke a single CX
//              handler closure with the built [request].
// Both modes share the picoev engine, the per-request env clone, and the
// [response]→wire mapping (the "one HTTP stack" the spec requires —
// spec/02-inprogress/stdlib_http.md §3.5/§6).
pub enum ListenerMode {
	service
	handler
	xap // cx-xap `[$xap:serve]` — dispatch via xap_dispatch_http (V, no CX closure)
}

// ListenerHandler carries the env snapshot (bindings + closures + state
// pointer) plus either the service name (.service) or the handler
// closure value (.handler) across the picoev C-callback boundary via the
// `user_data voidptr`. Per-request env clones happen in dispatch_request.
// One picoev instance (hence one handler) per listener, so the pointer is
// stable for the listener's life. @[heap] — always created via `&ListenerHandler{}`
// and shared by reference (picoev voidptr + the cx_http_live_handlers vgc root, #57);
// the attribute lets the reference be stored in that global retainer.
@[heap]
pub struct ListenerHandler {
pub:
	mode         ListenerMode
	service_name string
pub mut:
	handler            cx.Node = cx.mk_string('')
	enclosing_bindings map[string]cx.Node
	enclosing_closures ClosureTable
	enclosing_dyn      []cx.MapEntry
	// enclosing_scope is the program's lexical Scope at serve time. Per-request
	// envs carry it so a caller-supplied handler closure (a top-level [?def]/[?fn]
	// passed into the lib `[$http:serve …]`) resolves via the program scope —
	// `serve`'s own call env only sees the http module's scope (#19 higher-order).
	enclosing_scope    &Scope = unsafe { nil }
	state              &ProgramState = unsafe { nil }
	xap_rt             int // .xap mode: the cx-xap runtime id this listener serves
	// max_body is the request-body cap the reactor enforces (#1734): the
	// service's max-body-bytes= for a directive listener; 0 takes the
	// code.md §10.3 default (10 MiB) in spawn_shared_reactors.
	max_body int
	// carry is the serving thread's capability set and scoped net denies at
	// serve time (cx-platform-net#14): every request adopts it, so a serve
	// inside a narrowing ([?with-caps], a command's [effects]) runs its
	// handlers narrowed, on whichever thread the request lands.
	carry CapCarry
	// tmpl_frame is the per-request env's TEMPLATE frame (#1236 W2: each
	// request env is a child of it) over enclosing_bindings, built once with
	// the handler instead of per request (cx-private#1910: two fresh Frames a
	// request). Nothing writes it: a request's writes land in its own leaf.
	tmpl_frame &Frame = unsafe { nil }
	// limiter holds the `[limit …]` token buckets (http.md §14.4,
	// cx-platform-xap#22); nil = no limits, nothing checked.
	limiter &InboundLimiter = unsafe { nil }
	// immutable holds the `[immutable-content prefix= store=]` clauses
	// (http.md §14.5, cx-platform-net#22): a path under one of their prefixes
	// is answered from the store before the resource table is consulted.
	immutable []ImmutableContentSpec
}

// listener_tmpl_frame is h's template frame — the one built with the handler,
// or a fresh one for a handler constructed without it.
@[inline]
fn listener_tmpl_frame(h &ListenerHandler) &Frame {
	if h.tmpl_frame != unsafe { nil } {
		return h.tmpl_frame
	}
	return frame_of_map(h.enclosing_bindings)
}

// WireHeader / WireResp are the transport-neutral response shape the CX
// dispatch pipeline produces; serialize_wire turns one into HTTP/1.1
// bytes. (Replaces the former dependency on V's http.Response.)
pub struct WireHeader {
pub:
	name  string
	value string
}

pub struct WireResp {
pub:
	status  int
	headers []WireHeader
	body    string
	// §24 SSE: when sse=true the dispatcher is promoting this connection to a
	// held-open event-stream — `body` is the initial frame and `sse_rt` is the
	// runtime whose subscriber set this fd joins. listener_callback writes the
	// prelude, holds the fd, and subscribes it instead of a one-shot response.
	sse    bool
	sse_rt int
	// #609 changed-panel SSE: the fd opted into delta frames; sse_seq is its
	// initial high-water commit_seq (the initial full frame covers it).
	sse_delta bool
	sse_seq   u64
	// Generic SSE topic (#28): when sse=true and sse_topic is non-empty, the fd
	// joins the named string-keyed topic in the generic registry instead of an
	// xap runtime's set — the concurrent-SSE path for `[$http:serve]` handlers
	// (a handler returns `[sse-subscribe topic="…" [event …]?]`; any other
	// handler fans out with `[$http:sse-publish "…" [event …]]`).
	sse_topic string
	// SSE-1 (xsp.md §4.1): the subscription negotiated the XSP envelope —
	// each event's `data:` field is base64(XSP event frame) instead of the
	// plain CX text. Carriage only; the framed payload is byte-identical to
	// what the plain lane delivers.
	sse_xsp bool
	// http.md §14.5 (cx-platform-net#22): the [immutable-content] clause's 304
	// is written without a Content-Length (RFC 9110 §8.6: a 304 may carry one
	// only as the length the 200 would have had, and the clause answers it
	// without reading the blob). Every other response — a handler's own 304
	// included — keeps the Content-Length it always had.
	no_length bool
}

// listener_callback is the picoev request callback — a TOP-LEVEL fn (no
// closure) so V's C-callback ABI gets a clean function pointer. picoev
// has already accepted, read, and parsed the request via picohttpparser
// by the time we are called.
__global (
	cx_http_gc_lock   &sync.Mutex
	cx_http_gc_count  u64
	cx_http_gc_every  u64
	cx_http_gc_bytes  u64
	cx_http_gc_metric GcChurnMetric
	cx_http_gc_init   bool
)

// ── #57 reactor UAF fix: retain &ListenerHandler as a vgc root ───────────────
// picoev stores the handler only as a `voidptr` (Config/Picoev.user_data),
// which vgc cannot trace. The only V-typed reference is the local `h` in
// start_*_listener, which goes dead after spawn (and during the block-loop).
// So the collector frees the handler AND its enclosing_bindings strings while
// the reactor threads still read them via the voidptr — under concurrent
// multi-reactor load a reactor's per-request `env.clone()` then reads a freed
// binding string and crashes in builtin__string_clone (#57: the residual
// "vgc frees a live object" UAF; boehm was clean because its conservative scan
// kept the handler alive). Retaining each handler here roots it: the fixed
// array's pointer slots live in the __DATA segment, which vgc scans
// conservatively (vgc_data_segments), so the handler + its bindings stay
// marked. Handlers live for the process lifetime (no stop path — see the
// KNOWN LIMITATION), so retaining forever is correct and bounded (a handful
// per process, capped well under the slot count).
__global (
	cx_http_live_handlers [256]&ListenerHandler
	cx_http_live_count    int
	cx_http_live_lock     &sync.Mutex
	cx_stackcheck_done    bool // #145 deep-fix A: one-shot guard for the cx_stackcheck STACKMISS probe
)

// retain_listener_handler pins `h` so vgc never reclaims it while reactors hold
// it only through picoev's untraced voidptr user_data (#57).
fn retain_listener_handler(h &ListenerHandler) {
	cx_http_live_lock.lock()
	if cx_http_live_count < 256 {
		cx_http_live_handlers[cx_http_live_count] = h
		cx_http_live_count++
	}
	cx_http_live_lock.unlock()
}

// http_reactor_maybe_collect drives a periodic GC collection from the reactor
// request loop (#57). The per-request path allocates transient garbage — the
// parsed [request], the handler's comprehension results and cx:parse ASTs, the
// [response] tree — that is dead once the response is written. vgc's auto-collect
// (the heap-doubling trigger) does NOT fire on the reactor's allocation pattern,
// so this garbage accumulates monotonically until malloc returns null →
// `V panic: memory allocation failure` (the reported OOM). It is genuinely
// reclaimable, not rooted: forcing a collect holds RSS to the working set
// (verified — a 200-item `[?for]` handler grows unbounded past 1.4 GB at 2000
// requests without this; with periodic collects it plateaus near baseline,
// ~50 MB).
//
// The collect is gated by CHURN GROWTH, not request count. A request-count gate
// cannot serve both handler shapes: a small count (the old default 64) fires a
// global STW collect ~hundreds of times/sec under load, which serialized every
// reactor thread and cut throughput ~3x (125k→61k single, and NEGATIVE
// multi-reactor scaling); a large count would OOM a heavy handler. Instead we
// collect once a churn metric has grown by `cx_http_gc_bytes` since the last
// collect: a light handler barely allocates so it almost never trips (full
// throughput + multi-reactor scaling restored), while a heavy value-building
// handler trips every few requests so committed pages — and thus RSS — stay
// bounded (#57/#131).
//
// The metric defaults to .allocated (the total_alloc churn delta). MEASURED on
// the #131 repro (single reactor, 20 s of /heavy churn): .allocated holds RSS
// dead flat at ~49 MB, while .committed climbs unbounded at EVERY threshold
// (512 KB → 138 MB and rising, 1 MB → 149 MB and rising) — committed bytes are
// monotonic on new carves and never returned, so gating on their delta cannot
// flatten RSS once carves outpace the gate. Collecting on allocation churn
// instead keeps the free-span pool ahead of demand, so no new spans carve and
// RSS sits at the working-set floor. CX_HTTP_GC_METRIC=committed opts back to the
// committed delta (cheaper read, but does not bound RSS for #131-shaped loads).
// The mechanics (metric read, single-collector window claim, collect, rebase)
// live in builtin.gc_collect_if_churned; only policy stays here.
//
// DEFAULT = DISABLED (#71): vgc's adaptive pacer (third_party/v, cx #71) now
// reclaims request transients by construction — a churn-heavy handler with a
// small live set collects every few MB at the collector's own trigger, holding
// RSS at the working-set floor without any host-side drive (guard:
// http_reactor_rss_bound_test.v runs the #131 heavy shape with this gate off).
// The churn gate stays available as an ops override for workloads that need a
// HOST-CHOSEN pace: CX_HTTP_GC_KB sets the threshold in KB, CX_HTTP_GC_MB in MB
// (precedence; 1 MB — the vgc accounting flush granularity — is the useful
// floor for .allocated). Legacy CX_HTTP_GC_EVERY (request count) is likewise
// honored only when explicitly set.
fn http_reactor_maybe_collect() {
	cx_http_gc_lock.lock()
	if !cx_http_gc_init {
		cx_http_gc_init = true
		cx_http_gc_bytes = 0 // disabled by default — the vgc adaptive pacer owns pacing (#71)
		if ov := os.getenv_opt('CX_HTTP_GC_KB') {
			k := ov.i64()
			if k >= 0 {
				cx_http_gc_bytes = u64(k) * 1024 // 0 ⇒ disabled
			}
		}
		if ov := os.getenv_opt('CX_HTTP_GC_MB') {
			k := ov.i64()
			if k >= 0 {
				cx_http_gc_bytes = u64(k) * 1024 * 1024 // precedence; 0 ⇒ disabled
			}
		}
		cx_http_gc_metric = .allocated
		if os.getenv('CX_HTTP_GC_METRIC') == 'committed' {
			cx_http_gc_metric = .committed
		}
		// Legacy request-count gate — only when explicitly set; takes precedence.
		if ov := os.getenv_opt('CX_HTTP_GC_EVERY') {
			k := ov.i64()
			if k >= 0 {
				cx_http_gc_every = u64(k)
			}
		}
	}
	every := cx_http_gc_every
	threshold := cx_http_gc_bytes
	metric := cx_http_gc_metric
	mut count_hit := false
	if every > 0 {
		cx_http_gc_count++
		if cx_http_gc_count >= every {
			cx_http_gc_count = 0
			count_hit = true
		}
	}
	cx_http_gc_lock.unlock()
	// Collect outside the lock; the STW pause must not serialize other reactor
	// threads behind a held mutex. The churn seam does its own atomic window
	// claim, so concurrent reactors won't double-collect.
	if count_hit {
		gc_collect()
	} else {
		gc_collect_if_churned(threshold, metric)
	}
}

// ── #275: handlers off reactors — the bounded dispatch-executor pool ─────────
//
// A request handler is arbitrary cx code: it may sleep, dial upstreams, or call
// a model whose generation takes minutes. Evaluating it ON a picoev reactor
// thread parks that reactor; at the default min(4, cores) fan-out, four slow
// upstream calls froze the ENTIRE HTTP plane — health checks and SSE pushes
// included, so supervised deployments were wedge-killed (the third marine-helm
// wedge mechanism; forensics on the issue). The client whole-request timeout
// (http §4.5) bounds each park at the request budget; it cannot remove the class.
//
// Model (http.md §14, graduated from xap_architecture §11): reactors own sockets — accept, read, parse,
// disconnect reaping — and never evaluation. A parsed request is COPIED off the
// reactor's per-fd read buffer and enqueued; K executor threads dequeue, run
// dispatch_request, and write the response to the fd directly (fd writes are
// cross-thread-safe, backpressure-correct and SIGPIPE-immune — write_all_fd).
// When the queue is full the REACTOR answers 503 inline (a constant string, no
// evaluation): saturation degrades loudly, a wedge is impossible by construction.
//
// Fd lifecycle: a job holds its fd (the §24 held-fd set — idle-timeout-exempt)
// for the dispatch duration. A peer disconnect mid-dispatch defers the socket
// close to the executor (close_conn deregisters the fd, the number stays
// allocated), so a late response write can never land on a recycled fd. A
// pipelined request arriving while one is in flight queues per-fd and runs in
// order — one in-flight dispatch per connection.
//
// Sizing (env knobs, deploy-time ops config like CX_HTTP_N): CX_HTTP_EXEC
// executor threads (default 16 — deliberately ABOVE the reactor count: an
// executor parked on a bounded upstream call is cheap, a frozen serve plane is
// not; eval-side GC-lock contention only involves RUNNING mutators, so parked
// executors don't pay it) and CX_HTTP_QUEUE pending jobs (default: the open
// connections, the spill — cx-private#1869; an integer N is at most N, 503 past it).
// XspReqHdrs carries the three §4.8 rule-2 possession-proof headers (and the
// handshake's channel locator) from the reactor to the dispatcher. Empty on
// every request that doesn't send them — the common case costs three empty
// strings, nothing else.
pub struct XspReqHdrs {
pub mut:
	channel string
	counter string
	proof   string
}

struct DispatchJob {
mut:
	h      &ListenerHandler = unsafe { nil }
	method string
	path   string
	body   string
	xsp    XspReqHdrs
	// every wire header (cloned off the reactor's read buffer) — the
	// module-serve `.handler` mode surfaces them on the [request] element
	// per the http.md locked server-received shape (a handler reads e.g.
	// the Authorization bearer; previously [headers] was always empty).
	hdrs []WireHeader
	fd   int
	// cx-platform-xap#22: the peer's address as this server's socket sees it
	// ("<ip>:<port>", IPv6 "[<addr>]:<port>") — the [request]'s remote-addr
	peer string
	// cx-platform-net#12: the request's persistence (RFC 9112 §9.3; http.md
	// §7 note 8, "keep-alive defaults off per the RFC" for HTTP/1.0) —
	// conn_persist (HTTP/1.1 default), conn_close (HTTP/1.0 without
	// keep-alive, or a `close` token: answer `Connection: close`, then close),
	// conn_keep10 (HTTP/1.0 asking keep-alive: answer `Connection: keep-alive`).
	conn u8
	// #875 (http.md §13): the h2/TLS lane. When h2c is set the job came off
	// an HTTP/2 connection's owner thread, not a picoev reactor: fd is -1,
	// none of the per-fd flag/pipeline machinery applies, and the executor
	// completes the job through h2s_execute_job (response frames or SSE
	// promotion on stream h2_stream). Same bounded pool, same shed contract.
	h2c       &H2ServeConn = unsafe { nil }
	h2_stream u32
}

// Initialized in the module init() (stdlib_codec.v — one init per module,
// before any thread): a zero-valued VALUE-typed sync.Mutex global is not a
// usable pthread mutex on Darwin, so it MUST be a reference created by
// sync.new_mutex(), and the maps need their explicit empty-map init.
//
// cx_disp_flags is the LOCK-FREE fast path: one atomic flags byte per fd
// (bit0 in-flight, bit1 close-pending, bit2 has-pending). The common request
// cycle is two CASes — admit 0->1 on the reactor, finish 1->0 on the executor
// — with no mutex and no kernel sync (a mutex pair per request across 16
// executors + reactors measured as a hard serialization point). The mutex
// guards only the RARE states: a pipelined request queuing behind an
// in-flight one (bit2 + cx_disp_pending) and a peer disconnect mid-dispatch
// (bit1 + the deferred close). Flag-state invariants: bit1/bit2 are only ever
// set while bit0 is set; every terminal path clears to 0.
__global (
	cx_disp_mu      &sync.Mutex
	cx_disp_started bool
	cx_disp_flags   [picoev.max_fds]u8 // one per fd picoev can hold (accept refuses fds >= max_fds)
	cx_disp_pending map[int][]DispatchJob
)

// ── #280: the handoff queue — bounded MPMC ring + parked-executor tokens ─────
//
// The queue between reactors and executors was a V `chan DispatchJob`. On the
// serve57/no-op microbench that chan WAS the dispatch tax; sampled under wrk
// load (12t/200c, no-op handler, this box):
//
//   - 48% of a reactor's busy samples sat inside `channel_select_lang`: the
//     `select … else` enqueue heap-allocates three arrays + a Subscription
//     list, inits AND destroys a pthread mutex+cond Semaphore, takes the
//     subscriber spinlock twice and calls rand.intn — per request, even
//     though the else-arm never waits. Its allocations also tripped GC
//     safepoints mid-enqueue (vgc_park_spill from inside the select).
//   - The chan's ONE readsem backs every parked executor. Semaphore.post
//     takes the internal pthread mutex whenever count <= 1 — i.e. on nearly
//     every push at steady load (queue oscillates empty<->one) — so 16
//     executors + all reactors serialize on a single pthread mutex
//     (__psynch_mutexwait was the top reactor-side kernel cost). Worse, each
//     GC cycle signal-interrupts all 16 parked cond_waits, and every one of
//     them re-acquires that same shared mutex on wake — a contention spike
//     per collection.
//
// Measured effect: no-op rps scaled INVERSELY with pool size (default 16
// executors ≈ 86k rps; 4 ≈ 128k; reactor-inline reference ≈ 125k). The pool
// default stays deliberately large for blocking tolerance (#275/#279), so the
// queue must make idle executors FREE instead of shrinking the pool.
//
// Replacement (issue #280 candidate (a)):
//   - A bounded MPMC ring (Vyukov sequence counters, power-of-two capacity,
//     cursors on their own cache lines). Push and pop are one CAS + two
//     seq_cst loads/stores each — no mutex, no semaphore, no allocation.
//     The ring array is a __global, so vgc roots the queued jobs' payloads
//     (same conservative DATA-segment scan that roots cx_http_live_handlers).
//   - Parking: each executor owns a PRIVATE semaphore; parked executors push
//     their id onto a LIFO stack (cx_disp_park_mu guards the stack — parking
//     is the idle path, never the loaded path). A reactor that pushed a job
//     wakes at most ONE executor, and only when the ring backlog exceeds the
//     count of executors already spinning for work (see cx_dispatch_wake_one)
//     — at steady load that gate is two atomic loads and the reactor never
//     touches a lock or the kernel. LIFO keeps the same few executors hot
//     (cache-warm) while the reserve stays parked and contention-free.
//
// No-lost-wake protocol (eventcount): the executor REGISTERS (stack push +
// atomic count store), RE-CHECKS the ring, and only then sleeps; the producer
// PUSHES, then reads the parked count. All ring/count operations are seq_cst,
// so either the producer's count-read sees the registration (and posts a
// token), or the executor's re-check sees the pushed job. A token posted to
// an executor that deregistered after consuming work on the re-check is
// retained by its private semaphore and surfaces as one spurious re-check on
// its NEXT park — harmless. Shutdown/drain is unchanged: executors live for
// the process (the listener has no stop path — see KNOWN LIMITATION), and a
// shed on ring-full stays the reactor-inline 503.
struct DispatchSlot {
mut:
	seq u64
	job DispatchJob
}

__global (
	cx_disp_ring    []DispatchSlot // pow2 capacity (≥ 2 — see try_push); slot.seq per Vyukov MPMC
	cx_disp_qcap    u64 // the REQUESTED logical capacity (CX_HTTP_QUEUE) — shed above this
	cx_disp_qmask   u64
	cx_disp_enq_pad [16]u64 // [0] = enqueue cursor, alone on its cache line
	cx_disp_deq_pad [16]u64 // [0] = dequeue cursor, alone on its cache line
	cx_disp_sems    []&sync.Semaphore // one PRIVATE semaphore per executor
	cx_disp_pools   []&FramePool      // one evaluator FramePool per executor (rooted here; the thread-local below only caches it)
	cx_disp_parked  []int // LIFO stack of parked executor ids (under cx_disp_park_mu)
	cx_disp_park_n  u32   // atomic mirror of cx_disp_parked.len (producer fast path)
	cx_disp_spin_n  u32   // atomic count of executors currently in the try_pop spin
	cx_disp_nexec   int   // pool size K (set once at start, read-only after)
	cx_disp_hot_w   int   // instant-wake width W (adapted by the sentinel between hot_min and hot_max; see cx_dispatch_adapt_width)
	cx_disp_hot_min int   // the adaptive width's floor
	cx_disp_hot_max int   // and its ceiling, min(K, 8) — CX_HTTP_HOT pins W (min = max)
	cx_disp_busy_ns u64   // atomic: executor wall time spent running jobs (the width's signal)
	cx_disp_boost   u32   // outstanding sentinel escalations (bypass demotion once each)
	cx_disp_park_mu &sync.Mutex
)

// ── cx-private#1869: the SPILL — the queue holds every open connection's request ──
//
// The ring's 1,024 slots were also the queue's logical capacity, so a server
// holding more keep-alive connections than that shed healthy requests: 4,000
// connections with one request in flight each answered 1,204 of 300,000 with
// 503 at 92k req/s (#1869's 10,000-connection errors row). A connection queues
// at most ONE job here (its pipelined requests wait on its fd, cx_disp_pending),
// so the open connections already bound the queue; a count below them only
// turns ordinary concurrency into errors. By default (and with
// CX_HTTP_QUEUE=conns; the owner's 2026-10-21 ruling on #1869, see
// cx_disp_queue_config) the logical
// capacity is the connection capacity (picoev.max_fds) and jobs past the ring
// wait in this mutex-guarded FIFO — the overload path only: the steady state
// stays one lock-free ring push and pop. FIFO across the two: once a job
// spills, later pushes spill too (cx_disp_try_push) until the spill drains,
// and executors take the ring (the older jobs) first. An explicit
// CX_HTTP_QUEUE=N keeps its contract exactly — at most N pending, 503 beyond
// — and never spills.
__global (
	cx_disp_spill_on  bool           // the default and CX_HTTP_QUEUE=conns (set once at start)
	cx_disp_spill     []DispatchJob // FIFO past the ring, oldest at cx_disp_spill_hd (under cx_disp_spill_mu)
	cx_disp_spill_hd  int
	cx_disp_spill_n   u64 // atomic mirror of the spill's length (the fast-path read)
	cx_disp_spill_deq u64 // atomic count of spill pops — the sentinel's progress beside the ring cursor
	cx_disp_spill_mu  &sync.Mutex
	cx_disp_trace_w    bool // CX_HTTP_EXEC_TRACE: print each hot-width change (=2: every window)
	cx_disp_trace_all  bool
	// CX_HTTP_DISP_STATS=1 (cx-platform-net#29): every ~100 ms that changed them the
	// sentinel prints the requests admitted to dispatch and the parked executors
	// woken for them (a semaphore post: a sleep and a wake-up, two context
	// switches) — the tests read it
	cx_disp_stats_on    bool
	cx_disp_stat_jobs   u64 // atomic: admitted requests (pool or inline)
	cx_disp_stat_wakes  u64 // atomic: tokens posted to parked executors
	cx_disp_stat_hand   u64 // atomic: reactor loops handed to a spare thread (a handler past a tick)
)

// cx_exec_frame_pool is THIS thread's executor FramePool (cx_disp_pools[id]),
// nil on every other thread (a reactor, an h2 connection thread): a .handler
// request on an executor borrows its leaf frame from it and its env carries it
// so the handler's calls borrow theirs (cx-private#1910). A thread-local is
// not a collector root — cx_disp_pools is.
@[thread_local]
__global (
	cx_exec_frame_pool voidptr
)

fn C.atomic_load_byte(voidptr) u8
fn C.atomic_store_byte(voidptr, u8)
fn C.atomic_compare_exchange_strong_byte(voidptr, voidptr, u8) bool
fn C.atomic_load_u32(voidptr) u32
fn C.atomic_store_u32(voidptr, u32)
fn C.atomic_fetch_add_u32(voidptr, u32) u32
fn C.atomic_fetch_sub_u32(voidptr, u32) u32
fn C.atomic_compare_exchange_strong_u32(voidptr, voidptr, u32) bool
fn C.atomic_load_u64(voidptr) u64
fn C.atomic_store_u64(voidptr, u64)
fn C.atomic_compare_exchange_weak_u64(voidptr, voidptr, u64) bool
fn C.atomic_fetch_add_u64(voidptr, u64) u64

// cx_disp_depth is the dispatch queue's approximate depth: the enqueue
// cursor read BEFORE the dequeue cursor, so a race only under-counts — and
// an under-count past zero (pops overtaking the stale enqueue read) is 0,
// not an unsigned wrap (cx-platform-net#13) — plus the spill's length
// (cx-private#1869).
@[inline]
fn cx_disp_depth() u64 {
	enq := C.atomic_load_u64(&cx_disp_enq_pad[0])
	deq := C.atomic_load_u64(&cx_disp_deq_pad[0])
	ring := if enq > deq { enq - deq } else { u64(0) }
	return ring + C.atomic_load_u64(&cx_disp_spill_n)
}

// cx_disp_try_push admits one job (multi-producer safe): false only at the
// logical capacity, when the caller sheds 503. The ring first; the spill when
// the ring is full or jobs already wait there (cx-private#1869, the FIFO rule
// above) — not under an explicit CX_HTTP_QUEUE=N.
fn cx_disp_try_push(job DispatchJob) bool {
	if cx_disp_depth() >= cx_disp_qcap {
		return false
	}
	if !cx_disp_spill_on {
		return cx_disp_ring_try_push(job)
	}
	if C.atomic_load_u64(&cx_disp_spill_n) == 0 && cx_disp_ring_try_push(job) {
		return true
	}
	return cx_disp_spill_push(job)
}

fn cx_disp_spill_push(job DispatchJob) bool {
	cx_disp_spill_mu.lock()
	defer {
		cx_disp_spill_mu.unlock()
	}
	if cx_disp_depth() >= cx_disp_qcap {
		return false
	}
	cx_disp_spill << job
	C.atomic_store_u64(&cx_disp_spill_n, u64(cx_disp_spill.len - cx_disp_spill_hd))
	return true
}

// cx_disp_try_pop takes the oldest job: the ring, then the spill.
fn cx_disp_try_pop(mut job DispatchJob) bool {
	if cx_disp_ring_try_pop(mut job) {
		return true
	}
	if C.atomic_load_u64(&cx_disp_spill_n) == 0 {
		return false
	}
	cx_disp_spill_mu.lock()
	defer {
		cx_disp_spill_mu.unlock()
	}
	if cx_disp_spill_hd >= cx_disp_spill.len {
		return false
	}
	job = cx_disp_spill[cx_disp_spill_hd]
	// the taken slot holds no request buffers for the collector's scan
	cx_disp_spill[cx_disp_spill_hd] = DispatchJob{}
	cx_disp_spill_hd++
	if cx_disp_spill_hd == cx_disp_spill.len {
		cx_disp_spill.clear()
		cx_disp_spill_hd = 0
	} else if cx_disp_spill_hd >= 1024 && cx_disp_spill_hd * 2 >= cx_disp_spill.len {
		cx_disp_spill = cx_disp_spill[cx_disp_spill_hd..].clone()
		cx_disp_spill_hd = 0
	}
	C.atomic_store_u64(&cx_disp_spill_n, u64(cx_disp_spill.len - cx_disp_spill_hd))
	C.atomic_fetch_add_u64(&cx_disp_spill_deq, 1)
	return true
}

// cx_disp_ring_try_push enqueues one job on the ring (multi-producer safe).
// Returns false when the ring is full — cx_disp_try_push then spills or sheds
// 503. One weak CAS on the enqueue cursor + a release-ordered (seq_cst here)
// sequence publish; no locks, no kernel, no allocation.
fn cx_disp_ring_try_push(job DispatchJob) bool {
	// Logical-capacity shed (#355; applied in cx_disp_try_push since
	// cx-private#1869, against the same cursors). The PHYSICAL ring is floored at 2 slots
	// because Vyukov MPMC degenerates at capacity 1: with qmask == 0 the
	// producer's post-write marker (seq = pos+1) is numerically identical to
	// the consumer's post-pop marker (seq = pos + qmask + 1), so a second
	// producer saw the UNCONSUMED slot as writable — it overwrote the pending
	// job (request silently lost, never answered), full-detection never
	// returned false (the 503 shed never fired), and a consumer whose
	// expected seq was skipped span forever in the reload branch. The
	// CX_HTTP_QUEUE contract (at most qcap pending jobs, shed beyond) is
	// therefore enforced against the cursors, not the ring. Read order enq-then-deq:
	// a push or pop completing between the loads only makes the computed
	// depth SMALLER than the instantaneous truth (stale-small enq, fresh
	// deq), so a race can transiently over-admit (bounded by the producer
	// count; the physical ring still bounds it, and the next push sheds) but
	// the check never falsely 503s a request the queue had room for —
	// provided "smaller" stays non-negative: when pops overtake the stale enq
	// between the loads (a preempted reactor; executors draining), deq > enq
	// and the unsigned difference wrapped to ~2^64, shedding 503 with the
	// queue nearly empty (cx-platform-net#13: 1 in ~60k at 64 connections on
	// a loaded box). cx_disp_depth reads that as empty.
	mut pos := C.atomic_load_u64(&cx_disp_enq_pad[0])
	for {
		idx := int(pos & cx_disp_qmask)
		seq := C.atomic_load_u64(&cx_disp_ring[idx].seq)
		if seq == pos {
			mut expected := pos
			if C.atomic_compare_exchange_weak_u64(&cx_disp_enq_pad[0], &expected, pos + 1) {
				cx_disp_ring[idx].job = job
				C.atomic_store_u64(&cx_disp_ring[idx].seq, pos + 1)
				return true
			}
			pos = expected
		} else if seq < pos {
			return false // slot still holds an unconsumed lap — ring full
		} else {
			pos = C.atomic_load_u64(&cx_disp_enq_pad[0])
		}
	}
	return false
}

// cx_disp_ring_try_pop dequeues one job (multi-consumer safe). Returns false
// when the ring is empty.
fn cx_disp_ring_try_pop(mut job DispatchJob) bool {
	mut pos := C.atomic_load_u64(&cx_disp_deq_pad[0])
	for {
		idx := int(pos & cx_disp_qmask)
		seq := C.atomic_load_u64(&cx_disp_ring[idx].seq)
		if seq == pos + 1 {
			mut expected := pos
			if C.atomic_compare_exchange_weak_u64(&cx_disp_deq_pad[0], &expected, pos + 1) {
				job = cx_disp_ring[idx].job
				// Release the payload's string refs from the slot so vgc's
				// conservative scan of the (rooted) ring cannot keep a
				// completed request's buffers alive for a whole lap.
				cx_disp_ring[idx].job = DispatchJob{}
				C.atomic_store_u64(&cx_disp_ring[idx].seq, pos + cx_disp_qmask + 1)
				return true
			}
			pos = expected
		} else if seq <= pos {
			return false // slot not yet published — ring empty
		} else {
			pos = C.atomic_load_u64(&cx_disp_deq_pad[0])
		}
	}
	return false
}

// cx_dispatch_wake_one hands a park token to one parked executor — but ONLY
// when the ring backlog exceeds the number of executors currently spinning
// for work. An unconditional wake-on-push re-created the kernel round-trip
// this ring exists to remove: with a deliberately-large pool (#279) some
// executors are parked at ANY load level, so `parked > 0` alone woke one per
// request, and the woken executor usually lost the race to a hot spinner and
// re-parked — measured as a park/wake churn that ate the ring's win (and
// degraded over runtime). The `depth > spinning` gate adapts by itself:
//   - no-op flood: the hot subset spins between requests, depth stays at or
//     under the spinner count, the reserve stays parked and untouched;
//   - slow handlers (#275): occupied executors are not spinning, so depth
//     immediately exceeds the spinner count and the reserve is woken 1:1
//     with the backlog — the isolation property is unchanged.
// A pusher that skips the wake because a spinner was up can never strand the
// job: a spinner only parks after RE-CHECKING the ring post-registration, so
// the job is either drained by the spinner or collected at that re-check.
//
// HOT-WIDTH CAP (W = cx_disp_hot_w): instant wakes stop once W executors are
// already awake. Uncapped, a saturating CPU-bound handler (serve57's 64 KB
// body build) grew the awake set to the full pool and COLLAPSED throughput —
// 16 concurrent allocation-heavy mutators cost more in GC stop-the-world
// rendezvous + allocator contention than their parallelism returns (measured:
// serve57 12.8k rps at width 16 vs 21.9k at width 8, reactor-inline 21.3k;
// the old chan produced ~20.5k at K=16 only because its serialized handoff
// ACCIDENTALLY throttled the awake set). The reserve beyond W still exists
// for what #279 sized it for — absorbing BLOCKED handlers — and is grown by
// the progress sentinel below, which distinguishes "stuck" from "busy"
// without any handler-cost oracle. All gate reads are approximate (racy)
// heuristics — correctness lives in the register→re-check→sleep protocol
// plus the sentinel's periodic re-check, not here.
fn cx_dispatch_wake_one() {
	depth := cx_disp_depth()
	if depth <= u64(C.atomic_load_u32(&cx_disp_spin_n)) {
		return
	}
	parked := C.atomic_load_u32(&cx_disp_park_n)
	if parked == 0 {
		return
	}
	if cx_disp_nexec - int(parked) >= cx_disp_hot_w {
		return // W already awake — growth belongs to the progress sentinel
	}
	cx_dispatch_post_token()
}

// cx_dispatch_post_token pops one parked executor and posts its private
// semaphore. Shared by the capped instant-wake and the sentinel escalation.
fn cx_dispatch_post_token() {
	cx_disp_park_mu.lock()
	if cx_disp_parked.len == 0 {
		cx_disp_park_mu.unlock()
		return
	}
	id := cx_disp_parked.pop()
	C.atomic_store_u32(&cx_disp_park_n, u32(cx_disp_parked.len))
	cx_disp_park_mu.unlock()
	mut sem := cx_disp_sems[id]
	C.atomic_fetch_add_u64(&cx_disp_stat_wakes, 1)
	sem.post()
}

// cx_dispatch_sentinel — the oracle-free escalation that lets the pool grow
// past the hot width W exactly when growing helps. Every tick it compares the
// dequeue cursor against the previous tick: jobs queued AND zero dequeues in
// a whole tick means every awake executor is STUCK inside a handler (parked
// on an upstream, a lock, a sleep — the #275 wedge shape), so one more
// reserve is woken; repeated stuck ticks keep escalating, one per tick, up to
// the full pool. A CPU-bound saturating handler NEVER trips it — its cursor
// advances every few hundred µs — so the awake set stays at W and the GC
// collapse above cannot re-form. The discriminator is PROGRESS, not demand
// and not handler-cost prediction (issue #280's non-goal): a queue can be
// deep forever under saturation, but it can only be FROZEN when dispatch has
// genuinely stalled. Worst-case added latency for a fast request behind W
// blocked handlers is one tick (2 ms) per additional blocked handler —
// invisible against the §4.5 request budgets and the isolation contract
// (http_slow_handler_isolation_test asserts ~20 ms probes). The sentinel is
// also a belt-and-braces backstop for any missed wake: ANY queued job with
// a fully-parked pool is dispatched within a tick.
fn cx_dispatch_sentinel() {
	mut prev_deq := u64(0)
	mut ticks := u64(0)
	mut prev_jobs := u64(0)
	mut prev_busy := u64(0)
	mut prev_stat := u64(0)
	for {
		// #316: the tick sleep is a GC-safe region — the sentinel would otherwise
		// be a mach-suspend straggler on every collection (it never reaches an
		// alloc poll while sleeping). nanosleep allocates nothing and stores no
		// GC pointers; prev_deq and the globals it reads on wake are covered.
		gc_safe_region_enter()
		time.sleep(2 * time.millisecond)
		gc_safe_region_exit()
		// progress counts the spill's pops too (cx-private#1869): a pool
		// draining the spill is not stuck
		deq := C.atomic_load_u64(&cx_disp_deq_pad[0]) + C.atomic_load_u64(&cx_disp_spill_deq)
		depth := cx_disp_depth()
		if depth > 0 && deq == prev_deq && C.atomic_load_u32(&cx_disp_park_n) > 0 {
			// The boost credit lets the woken reserve bypass width demotion
			// for exactly ONE collect — otherwise it would hand its slot
			// straight back (awake > W) before it could reach the stuck-
			// behind job this escalation exists for.
			C.atomic_fetch_add_u32(&cx_disp_boost, 1)
			cx_dispatch_post_token()
		}
		prev_deq = deq
		// cx-platform-net#29 (lever 9): a reactor inside one request past a
		// tick hands its loop to a spare thread
		if C.atomic_load_u32(&cx_inline_n) > 0 {
			cx_inline_check_stuck()
		}
		ticks++
		if cx_disp_stats_on && ticks % 50 == 0 {
			sj := C.atomic_load_u64(&cx_disp_stat_jobs)
			sw := C.atomic_load_u64(&cx_disp_stat_wakes)
			sh := C.atomic_load_u64(&cx_disp_stat_hand)
			if sj + sw + sh != prev_stat {
				prev_stat = sj + sw + sh
				eprintln('cx http: dispatch jobs ${sj} executor-wakes ${sw} handoffs ${sh}')
			}
		}
		if ticks % 10 == 0 {
			busy := C.atomic_load_u64(&cx_disp_busy_ns)
			cx_dispatch_adapt_width(busy - prev_busy, deq - prev_jobs)
			prev_jobs = deq
			prev_busy = busy
		}
	}
}

// dispatch_width_for — the hot width for the jobs the pool is running
// (cx-private#1910). Every awake executor costs each request something —
// parks and wakes, the send guard's turns, cores shared with the reactors —
// and short jobs are all overhead: the echo row at 8 executors measured
// 51 us CPU per request at W=8 (119k req/s) against 39 us at W=4 (126k
// req/s; one executor: 31 us). Long jobs are all compute and need the cores:
// a handler doing ~40x the echo's work ran 17.8k req/s at W=8 and 11.2k at
// W=4. So the sentinel sets W each ~20 ms window from the window's mean job
// time: under 100 us, half of hot_max less an eighth of it
// (8 -> 3, 6 -> 3, 4 -> 2; floor hot_min); over 200 us, hot_max;
// between, unchanged. CX_HTTP_HOT pins W. The short width was half (8 -> 4)
// until #1910's k table at 8 executors read W=3 34.7-38.0 us CPU per request
// against W=4's 38.8-40.4 (one executor 29.7: 1.17-1.28x against 1.31-1.36x,
// the bar 1.3x) for 113-118k req/s against 120-124k — every awake executor
// past three adds its parks, wakes and send-guard turns to each request.
pub fn dispatch_width_for(w int, busy_ns u64, jobs u64, wmin int, wmax int) int {
	if wmin >= wmax || jobs == 0 {
		return w
	}
	mean := busy_ns / jobs
	if mean < 100_000 {
		short := wmax / 2 - wmax / 8
		return if short < wmin { wmin } else { short }
	}
	if mean > 200_000 {
		return wmax
	}
	return w
}

fn cx_dispatch_adapt_width(busy_ns u64, jobs u64) {
	w := cx_disp_hot_w
	nw := dispatch_width_for(w, busy_ns, jobs, cx_disp_hot_min, cx_disp_hot_max)
	cx_disp_hot_w = nw
	if cx_disp_trace_w && (nw != w || cx_disp_trace_all) {
		eprintln('cx http: hot width ${w} -> ${nw} (jobs ${jobs}, mean ${if jobs > 0 { busy_ns / jobs / 1000 } else { 0 }} us)')
	}
}

// cx_dispatch_deregister removes executor `id`'s park registration, if a
// producer has not already popped it. Called on every exit from the park
// cycle so an executor never leaves a live entry behind (see the executor's
// re-park loop).
fn cx_dispatch_deregister(id int) {
	cx_disp_park_mu.lock()
	for i, pid in cx_disp_parked {
		if pid == id {
			cx_disp_parked.delete(i)
			C.atomic_store_u32(&cx_disp_park_n, u32(cx_disp_parked.len))
			break
		}
	}
	cx_disp_park_mu.unlock()
}

const cx_disp_503 = 'HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nContent-Length: 24\r\nConnection: close\r\n\r\nserver busy - try again\n'

// cx_dispatch_defer_close_probe — called by picoev's close_conn (reactor
// thread) when a connection dies. In-flight fd: set the close-pending bit and
// tell picoev to defer (the executor closes after the job). Also drop any
// queued pipeline jobs — their client is gone.
fn cx_dispatch_defer_close_probe(fd int) bool {
	if fd < 0 || fd >= picoev.max_fds {
		return false
	}
	for {
		f := C.atomic_load_byte(&cx_disp_flags[fd])
		if f & 1 == 0 {
			return false // not in flight — close normally
		}
		mut expected := f
		if C.atomic_compare_exchange_strong_byte(&cx_disp_flags[fd], &expected, f | 2) {
			// Deferred. Drop queued pipeline jobs under the mutex — the
			// executor's slow path takes the same mutex before reading them.
			cx_disp_mu.lock()
			cx_disp_pending.delete(fd)
			cx_disp_mu.unlock()
			return true
		}
		// Lost the race (executor finished and cleared, or a pending bit
		// flipped) — reload and re-decide.
	}
	return false
}

// cx_disp_queue_config reads CX_HTTP_QUEUE: (the requested logical capacity,
// whether the spill is on). cx-private#1869, the owner's ruling of 2026-10-21
// (the Python bar governs): the DEFAULT is the spill — the queue holds every
// open connection's request (a connection queues at most one), so 10,000
// keep-alive connections are served, late, rather than shed 503 at a 1,024
// bound. At c10k the bound answered 17,912 errors (503s and reconnects)
// against Python's 13,487; the spill 9,102, at 71.7k req/s and p99 916 ms
// against Python's 985 ms (#1869 issuecomment-6307864682). It costs the bound's
// c10k throughput and latency (cx-private#1922: 115.5k req/s, p99 42.5 ms),
// recorded as the one re-pin exception against cx-private#1884's rule. Under
// 1,024 waiting requests the two are the same path (the ring). An integer
// N >= 1 is the old contract — at most N pending, 503 beyond, never a spill —
// for a deployment that prefers a fast refusal; `conns` names the default;
// anything else (empty, 0, a typo) is the default.
fn cx_disp_queue_config(env ?string) (int, bool) {
	v := env or { return 1024, true }
	if v.trim_space() == 'conns' {
		return 1024, true
	}
	k := v.int()
	if k >= 1 {
		return k, false
	}
	return 1024, true
}

// cx_dispatch_start_executors spawns the pool once (called at listener start,
// before any reactor can enqueue).
fn cx_dispatch_start_executors() {
	cx_disp_mu.lock()
	defer {
		cx_disp_mu.unlock()
	}
	if cx_disp_started {
		return
	}
	cx_disp_started = true
	mut nexec := 16
	if ov := os.getenv_opt('CX_HTTP_EXEC') {
		k := ov.int()
		if k >= 1 {
			nexec = k
		}
	}
	qcap, spill := cx_disp_queue_config(os.getenv_opt('CX_HTTP_QUEUE'))
	// The MPMC ring indexes with a mask, so the PHYSICAL capacity is rounded
	// UP to the next power of two (1024 default stays 1024) — never silently
	// reduced — and floored at 2: Vyukov sequence arithmetic degenerates at
	// capacity 1 (#355; see cx_disp_ring_try_push). The REQUESTED capacity is
	// kept in cx_disp_qcap and enforced at push, so CX_HTTP_QUEUE=1 still
	// means exactly one pending job.
	cx_disp_qcap = u64(qcap)
	// CX_HTTP_QUEUE=conns: the logical capacity is the connection capacity and
	// the 1,024-slot ring spills past itself (cx-private#1869, the spill above)
	cx_disp_spill_on = spill
	cx_disp_spill_mu = sync.new_mutex()
	if spill {
		cx_disp_qcap = u64(picoev.max_fds)
	}
	mut cap2 := u64(2)
	for cap2 < u64(qcap) {
		cap2 <<= 1
	}
	cx_disp_ring = []DispatchSlot{len: int(cap2)}
	for i in 0 .. int(cap2) {
		cx_disp_ring[i].seq = u64(i) // slot i is writable at lap cursor i (Vyukov init)
	}
	cx_disp_qmask = cap2 - 1
	cx_disp_enq_pad[0] = 0
	cx_disp_deq_pad[0] = 0
	cx_disp_park_mu = sync.new_mutex()
	cx_disp_parked = []int{cap: nexec}
	cx_disp_park_n = 0
	cx_disp_nexec = nexec
	// Hot width W: how many executors the dispatcher keeps awake for
	// THROUGHPUT; the rest are the blocking reserve, grown only by the
	// progress sentinel. min(K, 8) measured best for both bench shapes
	// (no-op AND the serve57 heavy body) on a multi-core box — wider only
	// adds GC-rendezvous cost. CX_HTTP_HOT overrides (deploy-time ops
	// config like CX_HTTP_EXEC; capped at K, floor 1 — never silently
	// reinterpreted).
	mut hotw := if nexec < 8 { nexec } else { 8 }
	if ov := os.getenv_opt('CX_HTTP_HOT') {
		k := ov.int()
		if k >= 1 {
			hotw = if k > nexec { nexec } else { k }
		}
	}
	cx_disp_hot_w = hotw
	cx_disp_hot_max = hotw
	cx_disp_hot_min = if hotw < 2 { hotw } else { 2 }
	if os.getenv('CX_HTTP_HOT') != '' {
		cx_disp_hot_min = hotw // an explicit width is pinned, never adapted
	}
	cx_disp_trace_w = os.getenv('CX_HTTP_EXEC_TRACE') != ''
	cx_disp_stats_on = os.getenv('CX_HTTP_DISP_STATS') == '1'
	cx_disp_trace_all = os.getenv('CX_HTTP_EXEC_TRACE') == '2'
	cx_disp_sems = []&sync.Semaphore{cap: nexec}
	cx_disp_pools = []&FramePool{cap: nexec}
	for _ in 0 .. nexec {
		cx_disp_sems << sync.new_semaphore()
		cx_disp_pools << frame_pool_new()
	}
	picoev.cx_set_dispatch_defer_close(cx_dispatch_defer_close_probe)
	cx_inline_mu = sync.new_mutex()
	cx_inline_job = []DispatchJob{len: cx_inline_cap}
	cx_inline_has = []bool{len: cx_inline_cap}
	cx_inline_pvs = unsafe { []voidptr{len: cx_inline_cap} }
	cx_spare_sems = unsafe { []voidptr{len: cx_inline_cap} }
	// every spare's semaphore up front: nothing allocates under cx_inline_mu
	for i in 0 .. cx_inline_cap {
		cx_spare_sems[i] = voidptr(sync.new_semaphore())
	}
	cx_spare_pv = unsafe { []voidptr{len: cx_inline_cap} }
	cx_spare_parked = []int{cap: cx_inline_cap}
	picoev.cx_set_after_callback(cx_inline_after_cb)
	for i in 0 .. nexec {
		spawn cx_dispatch_executor(i)
	}
	spawn cx_dispatch_sentinel()
	if os.getenv('CX_HTTP_EXEC_TRACE') != '' {
		eprintln('cx http: dispatch pool up — ${nexec} executors (hot width ${hotw}), ring cap ${cap2}')
	}
}

// cx_dispatch_finish releases a completed job's fd — or hands back the next
// pipelined job for it. Returns the follow-on job when one is queued.
// `keep_hold` (SSE promotion) transfers the held mark to the SSE layer instead
// of releasing it — the fd stays out of the idle-timeout reaper for the
// stream's life, exactly as the reactor-inline path did.
// Fast path: flags == 1 (in-flight, nothing pending) -> one CAS, no mutex.
fn cx_dispatch_finish(fd int, keep_hold bool) ?DispatchJob {
	if !keep_hold {
		mut expected := u8(1)
		if C.atomic_compare_exchange_strong_byte(&cx_disp_flags[fd], &expected, 0) {
			picoev.cx_release_fd(fd)
			return none
		}
	}
	// Slow path: close-pending and/or pipelined jobs (or an SSE promotion,
	// which always resolves state under the mutex).
	cx_disp_mu.lock()
	f := C.atomic_load_byte(&cx_disp_flags[fd])
	if f & 2 != 0 {
		// The peer vanished mid-dispatch; picoev deferred the close to us.
		// #873 (the 4-fast-clicks hang): when the completed job was an SSE
		// promotion, the fd is ALREADY in a subscriber set — the close must
		// purge every registry before the socket closes, or the OS recycles
		// the number onto a fresh connection that then receives other
		// visitors' frames and answers nothing. This exact race is a
		// 1-second-navigation browser's steady state: every page opens
		// /stream and the FIN lands while its dispatch is still in flight.
		cx_disp_pending.delete(fd)
		C.atomic_store_byte(&cx_disp_flags[fd], 0)
		cx_disp_mu.unlock()
		picoev.cx_notify_sse_close(fd)
		picoev.cx_release_fd(fd)
		picoev.cx_close_socket_fd(fd)
		return none
	}
	if !keep_hold {
		// Absent key == empty queue (nothing pipelined for this fd).
		mut q := cx_disp_pending[fd] or { []DispatchJob{} }
		if q.len > 0 {
			next := q[0]
			q.delete(0)
			if q.len == 0 {
				cx_disp_pending.delete(fd)
				C.atomic_store_byte(&cx_disp_flags[fd], 1) // in-flight, drained
			} else {
				cx_disp_pending[fd] = q
			}
			cx_disp_mu.unlock()
			return next
		}
	}
	cx_disp_pending.delete(fd)
	C.atomic_store_byte(&cx_disp_flags[fd], 0)
	cx_disp_mu.unlock()
	if !keep_hold {
		picoev.cx_release_fd(fd)
	}
	return none
}

// cx_dispatch_executor — one pool thread: dequeue, evaluate, respond, repeat.
//
// SPIN-THEN-PARK dequeue on the #280 MPMC ring: a short try_pop spin (~µs
// budget) keeps executors hot under load — a push then finds no parked
// receiver and both sides stay userspace CAS + copy — while an idle executor
// parks on its PRIVATE semaphore after one budget, costing nothing until a
// reactor hands it a token (cx_dispatch_wake_one). The register → re-check →
// sleep order is the no-lost-wake protocol documented at the ring globals; a
// stale token (producer popped us right as the re-check found work) is
// retained by the semaphore and shows up as one spurious re-check on the next
// park — never a lost job.
fn cx_dispatch_executor(id int) {
	mut sem := cx_disp_sems[id]
	cx_exec_frame_pool = voidptr(cx_disp_pools[id])
	for {
		mut job := DispatchJob{}
		mut got := false
		// WIDTH DEMOTION: if more than W executors are awake (a sentinel
		// escalation, or a spurious one after a long GC pause froze the
		// cursor across a tick), hand the slot back BETWEEN jobs — park
		// without collecting. Collecting here instead would keep the
		// oversized awake set working under a saturating backlog forever
		// (the width could never shrink — measured as a permanent GC-
		// rendezvous ratchet). Deliberately no ring re-check before this
		// park: a job pushed into the registration window is covered by the
		// sentinel within one tick, and the instant-wake gate refills the
		// set to W (LIFO — the just-parked, cache-warm executor) at once. A
		// boost credit (sentinel escalation for a genuinely STUCK pool)
		// bypasses one demotion so the escalated reserve actually reaches
		// the stuck-behind job.
		for cx_disp_nexec - int(C.atomic_load_u32(&cx_disp_park_n)) > cx_disp_hot_w {
			mut bo := C.atomic_load_u32(&cx_disp_boost)
			mut boosted := false
			for bo > 0 {
				mut exp := bo
				if C.atomic_compare_exchange_strong_u32(&cx_disp_boost, &exp, bo - 1) {
					boosted = true
					break
				}
				bo = exp
			}
			if boosted {
				break
			}
			cx_disp_park_mu.lock()
			cx_disp_parked << id
			C.atomic_store_u32(&cx_disp_park_n, u32(cx_disp_parked.len))
			cx_disp_park_mu.unlock()
			// #316: park inside a GC-safe region so the STW rendezvous skips this
			// thread (no mach suspend/resume, no park-wait burn, no signal-
			// interrupted cond_wait) — the suspend set is the AWAKE set. Contract
			// holds: Semaphore.wait is pure atomics + pthread (no allocation, no
			// GC-pointer stores), and everything this frame uses afterwards (sem,
			// id, job) was live in the frame/registers at enter. Exit blocks if a
			// collection is mid-flight (world-resume handshake). try_wait first:
			// a token already posted (wake churn under load) consumes WITHOUT the
			// region — the register spill is only worth paying for a real sleep
			// (measured: always-wrapping cost ~8-10% at the CX_HTTP_HOT=16
			// maximal-churn extreme, where every push wakes a parked executor).
			if !sem.try_wait() {
				gc_safe_region_enter()
				sem.wait()
				gc_safe_region_exit()
			}
			cx_dispatch_deregister(id)
		}
		// Advertise the spin so pushers skip the wake while we are collecting
		// (the cx_dispatch_wake_one gate); cleared before parking OR running.
		C.atomic_fetch_add_u32(&cx_disp_spin_n, 1)
		for _ in 0 .. 500 {
			if cx_disp_try_pop(mut job) {
				got = true
				break
			}
		}
		C.atomic_fetch_sub_u32(&cx_disp_spin_n, 1)
		for !got {
			// Register as parked, then RE-CHECK the ring before sleeping.
			cx_disp_park_mu.lock()
			cx_disp_parked << id
			C.atomic_store_u32(&cx_disp_park_n, u32(cx_disp_parked.len))
			cx_disp_park_mu.unlock()
			if cx_disp_try_pop(mut job) {
				got = true
			} else {
				// #316: same GC-safe park as the width-demotion path above,
				// including the try_wait churn fast path.
				if !sem.try_wait() {
					gc_safe_region_enter()
					sem.wait()
					gc_safe_region_exit()
				}
			}
			// Deregister our entry if still present — the producer that woke us
			// popped it, but on the found-work-at-re-check path (and on a wake
			// by a STALE token from an earlier cycle) the entry is still there.
			// Always clearing it here keeps the invariant: one stack entry per
			// parked executor, none for a running one — so a token can never
			// target a running executor twice.
			cx_dispatch_deregister(id)
			if !got && cx_disp_try_pop(mut job) {
				got = true
			}
			// !got: raced away by a spinning executor (or stale token) — re-park.
		}
		busy_t0 := time.sys_mono_now()
		for {
			$if cx_disp_trace ? {
				eprintln('disp: t=${time.ticks() % 1000000} run fd=${job.fd} ${job.method} ${job.path}')
			}
			// #875: an h2-lane job completes through the connection's frame
			// writer — no fd flags, no per-fd pipelining (h2 streams are
			// concurrent by construction). Same dispatch, same pool.
			if job.h2c != unsafe { nil } {
				h2s_execute_job(mut job)
				http_reactor_maybe_collect()
				break
			}
			w := dispatch_request(mut job.h, job.method, job.path, job.body, job.xsp,
				job.hdrs, job.peer)
			if w.sse {
				// §24 SSE promotion — subscribe is atomic under the registry
				// lock; the initial frame is the readiness ack (see the topic
				// subscribe doc). The held mark transfers to the SSE layer.
				prelude := 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n'
				if w.sse_topic != '' {
					// SSE-1: an XSP-envelope subscription registers under the
					// topic's envelope sibling key — same topic, negotiated
					// carriage; the publish fans out to both keys.
					cx_sse_topic_subscribe(sse_topic_key(w.sse_topic, w.sse_xsp),
						job.fd, prelude + w.body)
				} else {
					cx_xap_sse_subscribe_hook(w.sse_rt, job.fd, prelude + w.body, w.sse_delta,
						w.sse_seq, w.sse_xsp)
				}
				cx_dispatch_finish(job.fd, true)
				break
			}
			is_head := job.method.to_upper() == 'HEAD'
			wr, closing := listener_apply_conn_mode(w, job.conn)
			send_all(job.fd, serialize_wire(wr, is_head))
			if closing {
				// The answer is on the wire; end the connection with a FIN
				// (a half-close: the client reads to EOF, then closes, and the
				// reactor reaps the fd on that close — or on the idle timeout
				// for a client that never does). Closing the fd here would race
				// the owning reactor's registration.
				// cx-platform-net#21: the response may still sit in the darwin
				// TLS sender's queue — it goes out before the FIN; while it
				// does, the sender puts the FIN after it and this executor
				// goes on (cx-platform-net#29: waiting here was about one
				// condition wait per handshake)
				if C.cx_tls_fd_shut_after(job.fd) != 0 {
					net.shutdown(job.fd, how: .write)
				}
			}
			// Reclaim this request's transients before the next one (#57). Runs
			// after the response is on the wire, so the collect never delays it.
			http_reactor_maybe_collect()
			if next := cx_dispatch_finish(job.fd, false) {
				job = next
				continue
			}
			break
		}
		C.atomic_fetch_add_u64(&cx_disp_busy_ns, time.sys_mono_now() - busy_t0)
	}
}

fn listener_callback(data voidptr, req picohttpparser.Request, mut res picohttpparser.Response) {
	mut h := unsafe { &ListenerHandler(data) }
	// COPY the request strings: req.* are views into this reactor's per-fd read
	// buffer, which is reset/reused the moment this callback returns — the
	// executor must own its bytes.
	mut xsp := XspReqHdrs{}
	mut all_hdrs := []WireHeader{cap: int(req.num_headers)}
	mut ask_close := false
	mut ask_keep := false
	for i in 0 .. req.num_headers {
		hn := req.headers[i].name
		all_hdrs << WireHeader{
			name:  hn.clone()
			value: req.headers[i].value.clone()
		}
		if hn.len == 10 && hn.to_lower() == 'connection' {
			for tok in req.headers[i].value.split(',') {
				t := tok.trim_space().to_lower()
				if t == 'close' {
					ask_close = true
				} else if t == 'keep-alive' {
					ask_keep = true
				}
			}
			continue
		}
		if hn.len < 9 || (hn[0] != `x` && hn[0] != `X`) {
			continue
		}
		lo := hn.to_lower()
		if lo == 'xsp-channel' {
			xsp.channel = req.headers[i].value.clone()
		} else if lo == 'xsp-counter' {
			xsp.counter = req.headers[i].value.clone()
		} else if lo == 'xsp-proof' {
			xsp.proof = req.headers[i].value.clone()
		}
	}
	job := DispatchJob{
		h:      h
		method: req.method.clone()
		path:   req.path.clone()
		body:   req.body.clone()
		xsp:    xsp
		hdrs:   all_hdrs
		fd:     res.fd
		peer:   listener_peer(res.fd)
		conn:   listener_conn_mode(req.minor_version, ask_close, ask_keep)
	}
	// Lock-free admit: CAS the fd's flags 0 -> in-flight. All admit/close events
	// for one fd run on its OWNING reactor loop (picoev per-loop fd ownership),
	// so this reactor is the only admitter for job.fd; the CAS races only the
	// executor's finish.
	mut expected := u8(0)
	if !C.atomic_compare_exchange_strong_byte(&cx_disp_flags[job.fd], &expected, 1) {
		// Busy: a pipelined request while one is in flight (rare) — queue it
		// per-fd under the mutex; the executor drains in order.
		cx_disp_mu.lock()
		mut exp2 := u8(0)
		if C.atomic_compare_exchange_strong_byte(&cx_disp_flags[job.fd], &exp2, 1) {
			// The in-flight job finished between the CAS and the lock —
			// admitted after all; fall through to the enqueue below.
			cx_disp_mu.unlock()
		} else {
			// Absent key == empty queue; append and write back under the mutex.
			mut q := cx_disp_pending[job.fd] or { []DispatchJob{} }
			if q.len < 64 {
				q << job
				cx_disp_pending[job.fd] = q
				// Publish the has-pending bit so the executor's finish takes the
				// mutex-guarded slow path. If the executor fast-finished while we
				// appended (bit0 gone), recover: this job is ours again.
				mut orphaned := false
				for {
					f := C.atomic_load_byte(&cx_disp_flags[job.fd])
					if f & 1 == 0 {
						orphaned = true
						break
					}
					mut e := f
					if C.atomic_compare_exchange_strong_byte(&cx_disp_flags[job.fd], &e, f | 4) {
						break
					}
				}
				if !orphaned {
					cx_disp_mu.unlock()
					return
				}
				cx_disp_pending.delete(job.fd)
				mut exp3 := u8(0)
				C.atomic_compare_exchange_strong_byte(&cx_disp_flags[job.fd], &exp3, 1)
				cx_disp_mu.unlock()
				// fall through to the enqueue below
			} else {
				cx_disp_mu.unlock()
				send_all(res.fd, cx_disp_503)
				return
			}
		}
	}
	// Hold BEFORE enqueue: the executor may complete (and release) the job the
	// instant it is queued; holding after would strand the mark. The hold makes
	// the fd idle-timeout-exempt for the dispatch and routes a mid-dispatch
	// disconnect through the deferred-close probe.
	picoev.cx_hold_fd(job.fd)
	C.atomic_fetch_add_u64(&cx_disp_stat_jobs, 1)
	$if cx_disp_trace ? {
		qlen := cx_disp_depth()
		eprintln('disp: t=${time.ticks() % 1000000} enq fd=${job.fd} ${job.method} ${job.path} qlen=${qlen}/${cx_disp_qmask + 1}')
	}
	// #280: one CAS-push on the MPMC ring, then a wake only if the backlog
	// outruns the executors already spinning for work (cx_dispatch_wake_one)
	// — at steady load the whole enqueue is userspace and lock-free (the old
	// `select … else` paid three array allocations, a Semaphore init+destroy
	// and a contended pthread mutex per request; see the ring doc above).
	if cx_http_inline_on() {
		// cx-platform-net#29 (lever 9): the request runs on this reactor once
		// its fd's callback returns (picoev's poll_once -> cx_inline_after_cb);
		// here it is only admitted to the reactor's slot. Off a reactor loop
		// with a slot (or a second admission in one callback, which picoev's
		// per-fd callback cannot make) it goes to the pool below.
		slot := picoev.cx_current_slot()
		if slot >= 0 && slot < cx_inline_cap && !cx_inline_has[slot] {
			cx_inline_job[slot] = job
			cx_inline_has[slot] = true
			return
		}
	}
	if cx_disp_try_push(job) {
		cx_dispatch_wake_one()
	} else {
		// Queue full: shed load LOUDLY from the reactor — a constant
		// response, no evaluation. The plane stays responsive no matter
		// what handlers are doing (#275). Safe as a plain store: only this
		// reactor admits/sheds this fd, and no executor owns it (the job
		// never entered the queue).
		$if cx_disp_trace ? {
			eprintln('disp: t=${time.ticks() % 1000000} SHED fd=${job.fd} queue full')
		}
		C.atomic_store_byte(&cx_disp_flags[job.fd], 0)
		picoev.cx_release_fd(job.fd)
		send_all(res.fd, cx_disp_503)
	}
}

const conn_persist = u8(0)
const conn_close = u8(1)
const conn_keep10 = u8(2)

// listener_conn_mode is a request's persistence (cx-platform-net#12; RFC 9112
// §9.3): a `close` token closes on any version; HTTP/1.0 persists only when it
// asks `keep-alive`; HTTP/1.1 persists by default.
// listener_peer — the connected socket's peer address ("<ip>:<port>", IPv6
// "[<addr>]:<port>"), '' when the socket has none to report. One getpeername
// a request on the reactor lane (an fd number is reused across connections,
// so a per-fd cache would need the close path to clear it), once a connection
// on the TLS lanes (cx-platform-xap#22).
fn listener_peer(fd int) string {
	if fd < 0 {
		return ''
	}
	a := net.peer_addr_from_socket_handle(fd) or { return '' }
	return a.str()
}

fn listener_conn_mode(minor_version int, ask_close bool, ask_keep bool) u8 {
	if ask_close {
		return conn_close
	}
	if minor_version == 0 {
		return if ask_keep { conn_keep10 } else { conn_close }
	}
	return conn_persist
}

// listener_apply_conn_mode answers w with the `Connection` header the
// request's mode asks, and reports whether the connection closes after it. A
// handler's own `Connection: close` closes it too; a handler's own
// `Connection` header otherwise stands (it is not doubled).
fn listener_apply_conn_mode(w WireResp, mode u8) (WireResp, bool) {
	mut has_conn := false
	mut handler_close := false
	for hk in w.headers {
		if hk.name.len == 10 && hk.name.to_lower() == 'connection' {
			has_conn = true
			if hk.value.to_lower().split(',').any(it.trim_space() == 'close') {
				handler_close = true
			}
		}
	}
	if mode == conn_close {
		if !handler_close {
			mut hs := w.headers.filter(!(it.name.len == 10 && it.name.to_lower() == 'connection'))
			hs << WireHeader{
				name:  'Connection'
				value: 'close'
			}
			return WireResp{
				...w
				headers: hs
			}, true
		}
		return w, true
	}
	if mode == conn_keep10 && !has_conn {
		mut hs := w.headers.clone()
		hs << WireHeader{
			name:  'Connection'
			value: 'keep-alive'
		}
		return WireResp{
			...w
			headers: hs
		}, false
	}
	return w, handler_close
}

// send_all writes the full response on the connection fd, bypassing
// picoev's bounded per-fd write buffer (max_write) so a large static-file
// body is not capped. Delegates to write_all_fd; a false return means the
// peer is gone — picoev reaps the fd on its own disconnect read event.
pub fn send_all(fd int, data string) {
	write_all_fd(fd, data)
}

// write_all_fd writes `data` fully to a picoev-held NON-BLOCKING socket fd.
// The old `n <= 0 → break` loop had two failure modes on O_NONBLOCK fds:
// EAGAIN (peer not draining, buffer full) silently TRUNCATED the response
// mid-wire — a pane fetch under backpressure rendered blank — and EINTR
// dropped it entirely. EAGAIN now waits and retries (bounded: a peer that
// drains nothing for ~5s is treated as gone); EINTR retries immediately;
// EPIPE/ECONNRESET/anything else reports false and the caller drops the fd
// (with SIGPIPE ignored at the listener, a post-RST write is an EPIPE error,
// not a process kill — transport.picoev new()/setup_sock own that).
pub fn write_all_fd(fd int, data string) bool {
	if fd >= sse_vsink_base {
		// cx-platform-xap#20: a TLS-h1 or h2 feed's virtual descriptor
		return sse_vsink_send(fd, data)
	}
	handled, ok := tls_reactor_write_all(fd, data)
	if handled {
		// a TLS connection on the reactors (CX_TLS_REACTOR): encrypted
		return ok
	}
	mut off := 0
	mut stalled_ms := 0
	for off < data.len {
		// one sender at a time on darwin (cx_send_guard.h, cx-platform-xap#20)
		n := unsafe { C.cx_send_guarded(fd, voidptr(data.str + off), usize(data.len - off)) }
		if n > 0 {
			off += int(n)
			stalled_ms = 0
			continue
		}
		if n == 0 {
			return false
		}
		e := C.errno
		if e == C.EINTR {
			continue
		}
		if e == C.EAGAIN || e == C.EWOULDBLOCK {
			if stalled_ms >= 5000 {
				return false
			}
			time.sleep(1 * time.millisecond)
			stalled_ms += 1
			continue
		}
		return false
	}
	return true
}

// dispatch_request routes one request to its resource handler and
// returns the wire-ready response. Mirrors the former net.http
// `ListenerHandler.handle`, retargeted onto picohttpparser inputs.
//
// Every request evaluates inside the serve gate (cx-core-code#98, sched.md
// §2.6): handlers still run beside each other, but never beside a sched
// callback the serving fiber fires — a request that arrives while one runs
// waits until it returns, and the callback waits for the requests in flight.
//
// The request runs under the serving thread's capabilities (cx-platform-net#14,
// cx-core-code#101): a thread other than the serving one adopts the carry
// taken at serve time for the request and drops it after.
fn dispatch_request(mut h ListenerHandler, raw_method string, raw_path string, raw_body string, xsp_hdrs XspReqHdrs, wire_hdrs []WireHeader, peer string) WireResp {
	// http.md §14.4 (cx-platform-xap#22): an over-limit request is answered
	// 429 before any evaluation — no gate, no env, no handler.
	if h.limiter != unsafe { nil } {
		mut lim := unsafe { &InboundLimiter(h.limiter) }
		retry := lim.admit(peer, raw_path)
		if retry > 0 {
			return inbound_refusal(retry)
		}
	}
	// cx-platform-flow#46: the serve gate holds every request while a sched
	// callback runs (cx-core-code#98, sched.md §2.6) — on a deployment host
	// that callback is the courier, whose turn performs the flow law and can
	// run for as long as a step takes. A route the application host answers
	// with no evaluation of the program beside that turn — the XSP attach
	// handshake, an act or a webhook delivery it only ENQUEUES for the
	// courier (RULED: XAP-1b: 'answered at enqueue, not after advancing') —
	// is named gate-free by the host and is answered without waiting for the
	// turn. Every other request enters the gate as before.
	gated := !(h.mode == .xap && cx_xap_gate_free_hook(h.xap_rt, raw_method.to_upper(), raw_path,
		raw_body))
	if gated {
		serve_gate_enter()
	}
	defer {
		if gated {
			serve_gate_leave()
		}
	}
	cur := cap_thread_carry()
	// (a handler built without a carry — nil caps — runs as before)
	adopt := h.carry.caps != unsafe { nil }
		&& (cur.caps != h.carry.caps || cur.net_denies != h.carry.net_denies)
	mut nd := false
	if adopt {
		nd = caps_thread_adopt(h.carry)
	}
	defer {
		if adopt {
			if nd {
				caps_thread_pop_net_denies(cur.net_denies)
			}
			caps_thread_unadopt()
		}
	}
	return dispatch_request_in_gate(mut h, raw_method, raw_path, raw_body, xsp_hdrs, wire_hdrs, peer)
}

fn dispatch_request_in_gate(mut h ListenerHandler, raw_method string, raw_path string, raw_body string, xsp_hdrs XspReqHdrs, wire_hdrs []WireHeader, peer string) WireResp {
	// cx-xap `[$xap:serve]` — dispatch the request against the runtime in V
	// (no CX closure). Renders the surface as text/html on GET, runs the
	// cascade on POST, and re-renders the swapped fragment (xap.md §9/§13.2).
	if h.mode == .xap {
		$if cx_envclone_trace ? {
			// #272 measurement probe: size + wall cost of the per-request env
			// clone, one line per request on stderr. Dev-diagnostic build only.
			ct0 := time.sys_mono_now()
			cb := h.enclosing_bindings.clone()
			cc := h.enclosing_closures.clone()
			cd := h.enclosing_dyn.clone()
			eprintln('cx#272 envclone: bindings=${cb.len} closures=${cc.len} dyn=${cd.len} clone_us=${(time.sys_mono_now() - ct0) / 1000}')
		}
		// #317: per-request TEMPLATE-ALIAS env — bindings + closures alias the
		// immutable listener-start snapshot read-only (bindings_shared /
		// closures_shared); a request that actually writes a binding realizes a
		// private copy via cow_bindings()/cow_closures() first. The former
		// unconditional map_clone pair here was ~30% of executor wall time on
		// trivial handlers (#280 profile). dyn_context follows the
		// build_param_call_env pattern: alias only when empty (an append to an
		// aliased empty array allocates fresh; a non-empty alias would share
		// spare capacity across executor threads).
		mut xenv := MatchEnv{
			frame:        &Frame{ parent: listener_tmpl_frame(h) } // child of the template (#1236 W2)
			closures:        h.enclosing_closures
			closures_shared: true
			state:           unsafe { h.state }
			anon_counter:    0
			dyn_context:     if h.enclosing_dyn.len > 0 { h.enclosing_dyn.clone() } else { h.enclosing_dyn }
			scope:           h.enclosing_scope
		}
		// The wire headers ride along because the bridge resolves the
		// request's SESSION off them — the session cookie, or a bearer
		// (RULED: 1292-a, xap.md §3.1.1). Before that the xap branch was the
		// one dispatch mode that threw every header away.
		return cx_xap_http_dispatch_hook(h.xap_rt, raw_method.to_upper(), raw_path, raw_body, xsp_hdrs,
			wire_hdrs, peer, mut xenv)
	}
	// Module `[$http:serve url $handler]` — invoke the single CX handler
	// closure with the built [request] in a per-request env clone. No
	// resource table / routing (that is the directive's .service layer).
	if h.mode == .handler {
		method := raw_method.to_upper()
		mut path := raw_path
		mut query_nodes := []cx.Node{}
		if q := path.index('?') {
			// #627: the query rides the request as parsed [query-params].
			query_nodes = http_parse_query(path[q + 1..])
			path = path[..q]
		}
		// #317 template-alias request env (see the .xap branch above): zero
		// map clones on this hot path — the handler closure's call frame is
		// built by build_param_call_env, and any in-place request-scope
		// write realizes a private copy first (cow_bindings/cow_closures).
		// On a dispatch executor the request's leaf frame comes from the
		// executor's FramePool and goes back when the request is answered, and
		// the env carries the pool so the handler's calls borrow their frames
		// too (cx-private#1910: a leaf Frame + its empty map + a call Frame + its
		// map were ~1.9 KB of a constant handler's ~9 KB a request). Sound by the
		// evaluator's frame rule: nothing outlives the request holding the leaf
		// (captures snapshot; workers / async / error hooks flatten at spawn).
		mut epool := unsafe { &FramePool(cx_exec_frame_pool) }
		mut leaf := frame_borrow(epool)
		leaf.parent = listener_tmpl_frame(h) // child of the template (#1236 W2)
		defer {
			frame_return(epool, leaf)
		}
		mut renv := MatchEnv{
			frame:           leaf
			closures:        h.enclosing_closures
			closures_shared: true
			state:           unsafe { h.state }
			anon_counter:    0
			dyn_context:     if h.enclosing_dyn.len > 0 { h.enclosing_dyn.clone() } else { h.enclosing_dyn }
			scope:           h.enclosing_scope
			frame_pool:      epool
		}
		$if cx_stackcheck ? {
			// #145 deep-fix A: is renv's stack frame within the conservative root
			// scan's [sp, stack_base]? If &renv exceeds the registered stack_base it
			// sits ABOVE the recorded stack top -> never scanned -> the per-request
			// env root (and its key buffers) are swept-while-live. One-shot per
			// reactor (cx_stackcheck_done guard) to avoid log spam; non-masking.
			base := vgc_my_stack_base()
			renv_addr := usize(voidptr(&renv))
			if !cx_stackcheck_done {
				cx_stackcheck_done = true
				if base == 0 {
					eprintln('cx#145 STACKMISS: reactor UNREGISTERED (stack_base=0) — whole stack unscanned')
				} else if renv_addr > base {
					eprintln('cx#145 STACKMISS: &renv=0x${u64(renv_addr).hex()} > stack_base=0x${u64(base).hex()} (renv ABOVE scanned top — unscanned root)')
				} else {
					eprintln('cx#145 stackcheck OK: &renv=0x${u64(renv_addr).hex()} <= stack_base=0x${u64(base).hex()} (renv within scan top; miss is NOT a stack-bounds issue)')
				}
			}
		}
		// Forward the request body as a string scalar so the handler can read
		// `$request/body` for POST/PUT payloads (form-encoded or raw).
		body_node := cx.mk_string(raw_body)
		mut hdr_nodes := []cx.Node{cap: wire_hdrs.len}
		for wh in wire_hdrs {
			hdr_nodes << cx.mk_element(cx.Element{
				name:  'header'
				attrs: [
					cx.Attribute{
						name:  'name'
						value: cx.sv_of(wh.name)
					},
					cx.Attribute{
						name:  'value'
						value: cx.sv_of(wh.value)
					},
				]
			})
		}
		reqnode := build_request_node_from(method, path, []cx.Node{}, ?cx.Node(body_node),
			hdr_nodes, query_nodes, peer)
		// RULED: 1411-a — under a `serial` serve the handler runs only while it
		// holds the program's evaluator turn (a no-op for every other serve):
		// the main thread gives the turn up inside [?sleep] and nowhere else,
		// so a handler never interleaves with the program's own evaluation
		// over the per-process caps / store / journal state.
		eval_turn_acquire()
		defer {
			eval_turn_release()
		}
		result := apply_fn_value(h.handler, [reqnode], mut renv) or {
			return mk_wire(500, [], 'handler error: ${err.msg()}\n')
		}
		return cx_response_to_wire(result, [])
	}
	// Snapshot the service record; a [?stop] races in-flight requests
	// gracefully — we keep serving with the current handler table.
	svc := h.state.service_get(h.service_name) or {
		return mk_wire(503, [], 'service vanished\n')
	}
	// Post-stop: socket may still be open (see KNOWN LIMITATION) — answer
	// 503 so a draining service does not serve stale content.
	if svc.status == 'stopped' {
		return mk_wire(503, svc.default_headers, 'service stopping\n')
	}
	method := raw_method.to_upper()
	// req path is the request-target; strip the query for path matching and
	// carry it as parsed [query-params] (#627).
	mut path := raw_path
	mut query_nodes := []cx.Node{}
	if q := path.index('?') {
		query_nodes = http_parse_query(path[q + 1..])
		path = path[..q]
	}
	// http.md §14.5: a path under an [immutable-content] prefix is the
	// clause's — the blob, 304, 404 or 500 — and never reaches a resource.
	if h.immutable.len > 0 {
		if w := immutable_content_answer(h.immutable, method, path, wire_hdrs, svc.default_headers) {
			return w
		}
	}
	// HEAD falls back to GET so static-file routes Just Work under
	// `curl -I` (HTTP/1.1 §9.4 — HEAD MUST be supported by any
	// GET-supporting resource). serialize_wire drops the body for HEAD.
	res, path_params := match_resource(svc, method, path) or {
		if method == 'HEAD' {
			r2, p2 := match_resource(svc, 'GET', path) or {
				return mk_wire(404, svc.default_headers, 'not found: ${method} ${path}\n')
			}
			return invoke_handler(svc, r2, p2, 'HEAD', path, raw_body, query_nodes, wire_hdrs,
				peer, mut h)
		}
		return mk_wire(404, svc.default_headers, 'not found: ${method} ${path}\n')
	}
	return invoke_handler(svc, res, path_params, method, path, raw_body, query_nodes,
		wire_hdrs, peer, mut h)
}

// ServeFileSpec marks a resource body that is a bare static `[$serve-file]`
// / `[$serve-file "PATH"]` call, eligible for the allocation-cheap fast path.
struct ServeFileSpec {
	has_literal bool   // true for `[$serve-file "PATH"]`, false for `[$serve-file]`
	literal     string // the literal path arg (only when has_literal)
}

// static_serve_file_spec returns a ServeFileSpec iff `body` is exactly a
// bare `[$serve-file]` or `[$serve-file "PATH"]` call (no `?`/`!` postfix,
// at most one plain string-literal arg) AND `serve-file` is not shadowed by
// an enclosing closure / closure-valued binding (in which case the slow path
// would invoke that instead of the builtin). Returns none otherwise so the
// caller falls back to the general eval path. The check is purely structural
// (AST + the per-service enclosing scope), so the fast path can NEVER change
// behaviour for a non-static-file handler.
fn static_serve_file_spec(body cx.ProgramNode, closures ClosureTable, bindings map[string]cx.Node) ?ServeFileSpec {
	if body !is cx.ProgramCall {
		return none
	}
	call := body as cx.ProgramCall
	if call.name != 'serve-file' || call.fallible() || call.must_succeed() {
		return none
	}
	// serve-file shadowed by a user closure / closure-valued binding → the
	// eval path would call that, not the builtin; do not fast-path.
	if _ := closures['serve-file'] {
		return none
	}
	if v := bindings['serve-file'] {
		if is_fn_value(v) {
			return none
		}
	}
	if call.args().len == 0 {
		return ServeFileSpec{ has_literal: false }
	}
	if call.args().len == 1 {
		a := call.args()[0]
		if a is cx.ProgramLiteral {
			al := a as cx.ProgramLiteral
			if al.kind == .string_lit {
				return ServeFileSpec{ has_literal: true, literal: al.str_val() }
			}
		}
	}
	return none
}

// serve_file_fast_wire produces the WireResp for a static `[$serve-file]`
// resource WITHOUT the per-request env clone, `$request` node, or call
// dispatch — the dominant per-request allocation (see the alloc attribution
// in the http multicore work). It deliberately reuses the SAME
// serve_file_outcome (cache + resolution), mk_serve_response, and
// cx_response_to_wire the eval path uses, so its wire output is byte-identical
// to evaluating `[$serve-file]` through the handler — only the wasteful
// allocation is skipped. Verified by v08_http_serve_file_fastpath_test.v.
fn serve_file_fast_wire(spec ServeFileSpec, svc &ServiceRecord, req_path string) WireResp {
	// invoke_handler stashes svc.root into dyn_context only when non-empty,
	// so an empty root means "no service root in scope" (500) — match it.
	if svc.root == '' {
		return cx_response_to_wire(mk_serve_response(500, '', 'no service root in scope'),
			svc.default_headers)
	}
	rp := if spec.has_literal { spec.literal } else { req_path }
	o := serve_file_outcome(rp, svc.root, svc.cache)
	return cx_response_to_wire(mk_serve_response(o.status, o.ct, o.body), svc.default_headers)
}

// invoke_handler runs a matched resource handler in a per-request env
// clone and maps the [response …] envelope to a WireResp. Factored out
// so the HEAD-falls-back-to-GET branch reuses the eval + wire pipeline.
//
// `wire_hdrs` reaches `$request/headers` for the same reason (#838, RULED):
// §10.3.3's request shape states the `headers` child normatively too, and the
// directive lane left it empty. The original rationale — that a directive
// service's auth rides the `[auth …]` seam — explains why headers were not
// NEEDED for auth; it does not make a normative field unpopulated by design. A
// session cookie is a header, so actor stamping cannot see its own principal
// without this.
fn invoke_handler(svc &ServiceRecord, res ResourceRecord, path_params []cx.Node,
	method string, path string, raw_body string, query_nodes []cx.Node,
	wire_hdrs []WireHeader, peer string, mut h ListenerHandler) WireResp {
	// Static-file fast path: a bare `[$serve-file]` resource skips the
	// per-request env clone + `$request` node (the bulk of per-request
	// allocation) while producing byte-identical wire output.
	//
	// A GUARDED resource is not eligible, and that exclusion is the whole
	// point of the `res.auth == none` test: the fast path returns before any
	// request env exists, so an `[auth …]` on a `[$serve-file]` route was
	// bypassed twice over — once by this early return and once by the missing
	// check below. Measured on #1393: an `[auth]` returning err served
	// `secret.txt` with 200 over a real socket. A guarded static route pays
	// the ordinary env clone; correctness outranks the allocation saving, and
	// an unguarded route is unaffected.
	// http.md §14.4: a principal-keyed limit on a resource with no [auth]
	// counts the request against its peer's ip (there is no one to name)
	plim := h.limiter != unsafe { nil } && unsafe { &InboundLimiter(h.limiter) }.principal
	if plim && res.auth == none {
		mut lim := unsafe { &InboundLimiter(h.limiter) }
		retry := lim.admit_principal('', peer, path)
		if retry > 0 {
			return inbound_refusal(retry)
		}
	}
	if res.auth == none {
		if spec := static_serve_file_spec(res.body, h.enclosing_closures, h.enclosing_bindings) {
			return serve_file_fast_wire(spec, svc, path)
		}
	}
	// #317 template-alias request env: closures stay aliased for the whole
	// request (pure savings — the big table); the `request` write below
	// realizes the private bindings copy via cow_bindings(), so the bindings
	// cost is unchanged from the former unconditional clone while the
	// closures + map-header allocations are gone.
	mut env := MatchEnv{
		frame:        &Frame{ parent: listener_tmpl_frame(h) } // child of the template (#1236 W2)
		closures:        h.enclosing_closures
		closures_shared: true
		state:           unsafe { h.state }
		anon_counter:    0
		// dyn stays an unconditional (tiny) clone: the service-root append
		// below writes it in place, and an aliased array with spare capacity
		// would share that write across executor threads.
		dyn_context:     h.enclosing_dyn.clone()
		scope:           h.enclosing_scope
	}
	// #838 — the request BODY reaches the handler on this lane too.
	//
	// `dispatch_request` had `raw_body` in scope and this call passed
	// `?cx.Node(none)`, so `$request/body` was absent for every request served
	// over a real socket: no form submission, no command post, no JSON body
	// reachable from a directive-defined service. code.md §10.3.3 states the
	// request shape normatively and says `body` holds the parsed body when
	// `consumes=` permits — the default is `*/*`, so every resource permits it.
	//
	// EMPTY BODY STAYS ABSENT, deliberately. The in-process lane passes
	// `opts.payload`, which is `none` when there is no payload, and
	// build_request_node renders absence as an empty `[body]`. Forwarding `''`
	// as a string scalar would make a GET read `[body '']` here and `[body ()]`
	// there — a NEW divergence of exactly the kind this fixes. So absence maps
	// to absence and only a real body becomes a scalar.
	mut body_arg := ?cx.Node(none)
	if raw_body.len > 0 {
		body_arg = ?cx.Node(cx.mk_string(raw_body))
	}
	mut hdr_nodes := []cx.Node{cap: wire_hdrs.len}
	for wh in wire_hdrs {
		hdr_nodes << cx.mk_element(cx.Element{
			name:  'header'
			attrs: [
				cx.Attribute{
					name:  'name'
					value: cx.sv_of(wh.name)
				},
				cx.Attribute{
					name:  'value'
					value: cx.sv_of(wh.value)
				},
			]
		})
	}
	env.bind_set('request', build_request_node_from(method, path, path_params, body_arg,
		hdr_nodes, query_nodes, peer))
	// #1393 — THE `[auth …]` SEAM RUNS ON THIS LANE TOO.
	//
	// It did not. `CXER0161` was raised at exactly one site in the tree —
	// `route_client_call` in services.v, which serves the in-process
	// `cx-test://` substrate — and this function never read `res.auth`. So a
	// resource whose guard returns err answered 401 under
	// `[?test-service-client]` and 200 over a socket, with no diagnostic
	// anywhere. code.md §10.3.6 makes the 401 normative and scim.md §10 sends
	// deployments to this exact seam to put a bearer check in front of a
	// directory-wide write surface, so the lane that ships was the lane that
	// did not enforce it.
	//
	// WHY THE CHECK SITS HERE, AFTER `request` IS BOUND: a real guard reads a
	// credential off `$request/headers`, and headers reach this lane (#838).
	// Binding first is what makes a bearer check expressible at all.
	//
	// TWO OUTCOMES, BOTH FAIL-CLOSED, AND THE SPEC ASSIGNS BOTH CODES:
	//   * the guard evaluates to an err value  -> 401 CXER0161 (§10.3.6, and
	//     the shape `program-svc-009` already pins in-process)
	//   * the guard cannot be evaluated at all -> 500 CXER0165. A guard that
	//     faulted has not authorized anything, so the request is refused; but
	//     it is our fault and not the caller's credentials, and reporting 401
	//     would send an operator to check a token that was never read.
	//
	// `mk_wire` DIRECTLY, NOT `cx_response_to_wire`, AND THAT IS NOT A
	// SHORTCUT. Routing a `[response 401 [body [err …]]]` node through the
	// response converter hands it to the CO-2 err-at-boundary guard (RULED:
	// CO-2, #975), which correctly refuses to externalize a document carrying
	// an `[err]` — so the first build of this fix answered
	// `500 CXER0275 E_ERR_AT_BOUNDARY` instead of 401, measured. CO-2 exists
	// to catch a HANDLER leaking an err it did not mean to emit; this is the
	// framework's own refusal, and `cx_response_to_wire`'s own comment records
	// the rule: "The daemon's own error paths build wires via mk_wire directly
	// and never pass here, so framework refusals stay loud and unaffected."
	// The 404 and 503 paths above do exactly this. The body still NAMES the
	// code, so an operator and a client both see which check fired.
	if auth_expr := res.auth {
		auth_result := eval_auth(auth_expr, mut env) or {
			return mk_wire(500, svc.default_headers,
				'cx-err:CXER0165 internal server error: [auth …] could not be evaluated\n')
		}
		if is_err_value(auth_result) {
			return mk_wire(401, svc.default_headers, 'cx-err:CXER0161 unauthorized\n')
		}
		// http.md §14.4: the principal-keyed limits, once [auth] has named
		// the principal (cx-platform-xap#22 slice 3)
		if plim {
			mut lim := unsafe { &InboundLimiter(h.limiter) }
			retry := lim.admit_principal(inbound_principal_text(auth_result), peer, path)
			if retry > 0 {
				return inbound_refusal(retry)
			}
		}
	}
	if svc.root != '' {
		// The `cache` key carries the service's static-file cache opt-in to
		// [$serve-file] (read via serve_file_lookup_cache). RULED: RP-3
		// (#1206) — it rides as a map key; it used to be an ATTRIBUTE on the
		// dyn entry's ELEMENT, a slot the map carrier does not have and that
		// no other dyn-context entry ever used.
		// REPLACE, never append in place (#1245): dyn_context is aliased across
		// every call env, so a `<<` here would write into a shared buffer.
		env.dyn_context = merge_dyn_context(env.dyn_context, [
			cx.mk_entry('cx-service-root', cx.mk_map([
				cx.mk_entry('root', cx.mk_string(svc.root)),
				cx.mk_entry('cache', cx.mk_bool(svc.cache)),
			])),
		])
	}
	body_result := eval_node(res.body, mut env) or {
		msg := err.msg()
		return mk_wire(500, svc.default_headers, 'handler error: ${msg}\n')
	}
	wire := cx_response_to_wire(body_result, svc.default_headers)
	return wire
}

// cx_response_to_wire converts a CX response envelope (cx.Element named
// 'response') to a WireResp, applying default headers where the handler
// did not override (per-key, per-response overrides win).
// ── generic SSE topic registry (#28) ─────────────────────────────────────────
//
// The concurrent-SSE path for `[$http:serve]`. Mirrors the proven XAP SSE
// machinery (xap_sse_subs) but keyed by a generic STRING topic instead of an
// xap runtime id, so a plain CX handler can promote a connection to a live feed
// and any other handler can fan-out to it WITHOUT blocking a reactor thread:
//
//   - A handler returns `[sse-subscribe topic="…" [event …]?]`; listener_callback
//     holds the fd (exempt from the idle timeout), then — atomically under this
//     lock — writes the SSE prelude + the optional initial frame and adds the fd
//     to `cx_sse_topic_subs[topic]`. The atomicity makes the initial frame a
//     readiness ack a client can rely on (see cx_sse_topic_subscribe).
//   - Any handler (on any reactor) calls `[$http:sse-publish "…" [event …]]`,
//     which renders one SSE frame and writes it to every subscriber fd.
//
// Cleanup is synchronous: picoev's close_conn invokes cx_sse_topic_on_close_fd
// (registered via cx_set_sse_on_close at handler-listener startup) under this
// lock BEFORE the socket closes, so a push from another reactor can never write
// to a reused fd. Same safety model as the XAP feed.
//
// #303: the lock is REFERENCE-typed, initialized in the module init()
// (stdlib_codec.v) — a VALUE-typed zeroed sync.Mutex global is NOT a usable
// pthread mutex on Darwin (PTHREAD_MUTEX_INITIALIZER is not all-zeros):
// .lock() failed silently and provided NO mutual exclusion, so two concurrent
// subscribes raced the `subs << fd` append and lost a registration — the
// pushed=1 flake this registry's ack barrier exists to prevent. Same latent
// class as cx_disp_mu / cx_http_gc_lock / cx_http_live_lock (#275).
__global (
	cx_sse_topic_subs map[string][]int
	cx_sse_topic_lock &sync.Mutex
)

// cx_sse_topic_subscribe writes the SSE prelude + initial frame (`ack`) to a
// held fd and adds the fd to `topic`'s subscriber set — atomically, under the
// registry lock. The lock makes the ack a readiness barrier: a concurrent
// cx_sse_topic_publish either acquires the lock first (its snapshot misses this
// fd — but the client cannot have read its ack yet, so no acknowledged
// subscriber is skipped) or acquires it after (its snapshot has the fd, and its
// frame follows the fully-written prelude on the wire, since a publisher can
// only learn the fd once the ack write completed and the lock was released).
// A failed ack write (peer already gone) still registers the fd; the next
// publish's failed write or picoev's disconnect event drops it, same as any
// dead subscriber.
fn cx_sse_topic_subscribe(topic string, fd int, ack string) {
	cx_sse_topic_lock.lock()
	send_all(fd, ack)
	cx_sse_topic_subs[topic] << fd
	cx_sse_topic_lock.unlock()
}

// cx_sse_topic_on_close_fd drops `fd` from every topic. Invoked by picoev's
// close_conn (held-fd close) and by a failed publish write; idempotent.
fn cx_sse_topic_on_close_fd(fd int) {
	cx_sse_topic_lock.lock()
	for topic, fds in cx_sse_topic_subs {
		mut kept := []int{}
		for f in fds {
			if f != fd {
				kept << f
			}
		}
		cx_sse_topic_subs[topic] = kept
	}
	cx_sse_topic_lock.unlock()
}

// cx_sse_topic_publish writes `frame` to every subscriber of `topic` and returns
// the number of fds that accepted the write. A fd whose write fails (peer gone)
// is dropped (picoev closes the socket on its own disconnect read event).
fn cx_sse_topic_publish(topic string, frame string) int {
	cx_sse_topic_lock.lock()
	fds := (cx_sse_topic_subs[topic] or { []int{} }).clone()
	cx_sse_topic_lock.unlock()
	mut dead := []int{}
	mut delivered := 0
	for fd in fds {
		if write_all_fd(fd, frame) {
			delivered++
		} else {
			dead << fd
		}
	}
	for fd in dead {
		cx_sse_topic_on_close_fd(fd)
	}
	// #875 (http.md §13.3): fan out to the TLS-transport subscribers too —
	// h2 streams (frames enqueued under per-stream flow control) and TLS-h1
	// feeds (sink queues). Enqueue-only on both: a slow consumer stalls its
	// own stream/connection, never this publisher.
	delivered += cx_sse_h2_topic_publish(topic, frame)
	delivered += cx_sse_tls1_topic_publish(topic, frame)
	return delivered
}

pub fn cx_response_to_wire(node cx.Node, defaults []cx.Attribute) WireResp {
	// RULED: CO-2 (#975): response emission is an externalizing effect — a
	// handler result containing an [err] at ANY depth (root included: a bare
	// [err] result previously left as a 200 with the err serialized into the
	// body, the exact rendered-into-HTML class) refuses as a LOUD 500 naming
	// the first err's code and path, unless the [response]/[sse-subscribe]
	// element carries errs=:permit. The daemon's own error paths build wires
	// via mk_wire directly and never pass here, so framework refusals stay
	// loud and unaffected.
	mut co2_permit := false
	if node.is_element() {
		pe := node.element()
		if pe.name == 'response' || pe.name == 'sse-subscribe' {
			co2_permit = code.errs_permitted_node(cx.mk_element(cx.Element{
				name:  pe.name
				attrs: pe.attrs
			}))
		}
	}
	if !co2_permit {
		if hit := code.find_err_at_rest(node) {
			hcode := if hit.code == '' { 'an [err] with no code' } else { hit.code }
			return mk_wire(500, defaults, 'cx-err:CXER0275 E_ERR_AT_BOUNDARY: refusing the http response — the handler result contains ${hcode} at ${hit.path}; a refusal must not leave the program as silent data (set errs=:permit on the [response] to externalize it deliberately)\n')
		}
	}
	// #28 concurrent-SSE: a handler promotes its connection to a live feed by
	// returning `[sse-subscribe topic="…" [event …]?]`. The reactor holds the fd
	// and subscribes it to the topic; pushes arrive via [$http:sse-publish] from
	// other handlers. The optional `[event …]` child is the initial frame.
	if node.is_element() {
		sub := node.element()
		if sub.name == 'sse-subscribe' {
			topic := sub.attr('topic')
			if topic == '' {
				return mk_wire(500, defaults, 'sse-subscribe requires a non-empty topic="…" attribute\n')
			}
			// SSE-1 (xsp.md §4.1): an `[envelope codec="xsp"]` child opts THIS
			// subscription into XSP-envelope carriage — mirroring the upstream
			// POST's opt-in vocabulary. An unknown codec refuses the promotion
			// loudly; a silent plain fallback would hand an XSP-decoding client
			// undecodable frames.
			mut xsp_env := false
			for it in sub.items {
				if it.is_element() && (it.element()).name == 'envelope' {
					codec := (it.element()).attr('codec')
					if codec != 'xsp' {
						return mk_wire(500, defaults, 'sse-subscribe envelope: unknown codec "${codec}" — the v1 web binding negotiates codec="xsp" (xsp.md §4.1)\n')
					}
					xsp_env = true
				}
			}
			mut frame := ''
			for it in sub.items {
				if it.is_element() && (it.element()).name == 'event' {
					fr := http_sse_frame_event(it.element())
					if fr.is_element() && (fr.element()).name == 'err' {
						// malformed initial [event] — surface it instead of holding a feed
						return mk_wire(500, defaults, 'sse-subscribe initial event invalid\n')
					}
					// the initial frame rides the subscription's negotiated carriage
					if xsp_env {
						frame = sse_frame_event_xsp(it.element()) or {
							return mk_wire(500, defaults, 'sse-subscribe initial event refused XSP framing\n')
						}
					} else {
						frame = http_node_str(fr)
					}
					break
				}
			}
			return WireResp{
				status:    200
				sse:       true
				sse_topic: topic
				sse_xsp:   xsp_env
				body:      frame
			}
		}
	}
	if !node.is_element() {
		return mk_wire(200, defaults, render_node_text(node))
	}
	el := node.element()
	if el.name != 'response' {
		return mk_wire(200, defaults, render_node_text(node))
	}
	mut status := 200
	if s_attr := el.attr_val('status') {
		match s_attr.kind() {
			.int_kind { status = int(s_attr.int_value()) }
			.string_kind { status = s_attr.string_value().int() }
			else {}
		}
	}
	// code.md §10.3.3: a response status MUST be a valid HTTP status code
	// (100–599); any other value is the service's internal error, so the
	// wire carries a 500 naming CXER0165 — never the out-of-range number
	// (cx-platform-net#3; program-svc-025). The in-process lane applies the
	// same rule (http_response_status_refusal).
	if status < 100 || status > 599 {
		return mk_wire(500, defaults, 'cx-err:CXER0165 internal server error: the handler answered [response status=${status}], which is not an HTTP status code (100-599; code.md §10.3.3)\n')
	}
	// Defaults first (ordered), then per-response headers override per key —
	// except the repeatable ones, which are collected rather than keyed.
	mut hdr := map[string]string{}
	mut order := []string{}
	mut repeats := []WireHeader{}
	for a in defaults {
		v := match a.value.kind() {
			.string_kind { a.value.string_value() }
			else { '' }
		}
		if a.name !in hdr {
			order << a.name
		}
		hdr[a.name] = v
	}
	mut body_str := ''
	for it in el.items {
		if it.is_element() {
			ce := it.element()
			if ce.name == 'headers' {
				for h_it in ce.items {
					if h_it.is_element() && (h_it.element()).name == 'header' {
						he := h_it.element()
						hname := he.attr('name')
						hval := he.attr('value')
						if hname != '' {
							// `Set-Cookie` is the ONE header a server must
							// REPEAT rather than fold (RFC 6265 §3: "servers
							// SHOULD NOT fold multiple Set-Cookie header
							// fields into a single header field") — a cookie
							// value may contain a comma, so the comma-join
							// every other header takes is not reversible for
							// it. The map below is per-NAME and therefore
							// kept exactly one, which meant a login could set
							// its session cookie or its CSRF companion but
							// never both: measured on #1394's deployment,
							// where the callback's 302 reached the wire
							// carrying only the second directive `session`
							// had handed it. Repeats are collected in order
							// and emitted as separate fields; every other
							// header keeps last-wins (RULED: 1394-a).
							if hname.to_lower() == 'set-cookie' {
								repeats << WireHeader{
									name:  hname
									value: hval
								}
								continue
							}
							if hname !in hdr {
								order << hname
							}
							hdr[hname] = hval
						}
					}
				}
				continue
			}
			if ce.name == 'body' {
				body_str = render_response_body(ce)
				continue
			}
		}
	}
	// Alternate: body as a direct attribute on the response element.
	if body_str == '' {
		if b := el.attr_val('body') {
			match b.kind() {
				.string_kind { body_str = b.string_value() }
				else {}
			}
		}
	}
	mut headers := []WireHeader{}
	headers << repeats
	mut declares_ctype := false
	for name in order {
		if name.to_lower() == 'content-type' {
			declares_ctype = true
		}
		headers << WireHeader{
			name:  name
			value: hdr[name]
		}
	}
	// #1058 T1.8 (RULED: 1058-T1.8-a): the ONE Content-Type fallback, at the
	// wire. After the defaults-then-response merge, a response that still
	// states no media type takes `text/plain; charset=utf-8` — the same
	// condition `mk_wire` applies to the listener's own refusals, so a
	// handler's [response], a built-in refusal and the static-file builtin's
	// 403/404/500 all read one rule. An EMPTY body grows no media type: a 204
	// has nothing for a type to describe.
	if !declares_ctype && body_str != '' {
		headers << WireHeader{
			name:  'Content-Type'
			value: 'text/plain; charset=utf-8'
		}
	}
	return WireResp{
		status:  status
		headers: headers
		body:    body_str
	}
}

// mk_wire builds a built-in WireResp (the 404/500/503 fallback shape) from
// the service's declared default headers.
//
// #1058 T1.7 (RULED: 1058-T1.7-a, 1058-T1.7-c). The Content-Type comes from
// the service's own `[default-headers Content-Type=…]`; `text/plain` is the
// fallback for a service that declares none, never an override. Before this
// the `text/plain` line was appended UNCONDITIONALLY after the defaults were
// copied, which is two defects in one statement:
//
//   1. a JSON service's unrouted path answered `text/plain` — the built-in
//      404 contradicted the content type every routed response on that
//      service declares, so a client parsing the service's own media type
//      choked on the one response it did not ask for;
//   2. the response carried Content-Type TWICE, because the declared header
//      was copied by the loop above and then a second one appended. The
//      duplicate is not cosmetic: `serialize_wire` writes every header it is
//      given, so both reached the wire.
//
// Zero new surface — the declaration this reads has always been there.
pub fn mk_wire(status int, defaults []cx.Attribute, body string) WireResp {
	mut headers := []WireHeader{}
	mut declares_ctype := false
	for a in defaults {
		v := match a.value.kind() {
			.string_kind { a.value.string_value() }
			else { '' }
		}
		if a.name.to_lower() == 'content-type' {
			declares_ctype = true
		}
		headers << WireHeader{
			name:  a.name
			value: v
		}
	}
	if !declares_ctype {
		headers << WireHeader{
			name:  'Content-Type'
			value: 'text/plain; charset=utf-8'
		}
	}
	return WireResp{
		status:  status
		headers: headers
		body:    body
	}
}

// serialize_wire emits HTTP/1.1 response bytes. Content-Length is always
// computed from the body length (the GET body length, even for HEAD);
// any handler-supplied Content-Length is dropped. For HEAD the body
// bytes are omitted but Content-Length is preserved (HTTP/1.1 §9.4).
fn serialize_wire(w WireResp, is_head bool) string {
	mut sb := strings.new_builder(256 + w.body.len)
	sb.write_string('HTTP/1.1 ${w.status} ${reason_phrase(w.status)}\r\n')
	for hkv in w.headers {
		if hkv.name.to_lower() == 'content-length' {
			continue
		}
		sb.write_string('${hkv.name}: ${hkv.value}\r\n')
	}
	if !w.no_length {
		sb.write_string('Content-Length: ${w.body.len}\r\n')
	}
	sb.write_string('\r\n')
	if is_head {
		return sb.str()
	}
	sb.write_string(w.body)
	return sb.str()
}

// reason_phrase maps the status codes this listener emits to RFC 9110
// reason phrases; unknown codes fall back to a class-generic phrase.
fn reason_phrase(status int) string {
	return match status {
		200 { 'OK' }
		201 { 'Created' }
		204 { 'No Content' }
		301 { 'Moved Permanently' }
		302 { 'Found' }
		304 { 'Not Modified' }
		400 { 'Bad Request' }
		// #1393: the listener emits 401 now that the `[auth …]` seam is
		// enforced here. The table had 400 and 403 and not 401 for the plain
		// reason that nothing on this lane had ever refused for want of a
		// credential — so the first enforced refusal went out as the
		// class-generic `401 Client Error`.
		401 { 'Unauthorized' }
		403 { 'Forbidden' }
		404 { 'Not Found' }
		405 { 'Method Not Allowed' }
		408 { 'Request Timeout' }
		// http.md §14.4: the inbound limiter's refusal (cx-platform-xap#22)
		429 { 'Too Many Requests' }
		500 { 'Internal Server Error' }
		503 { 'Service Unavailable' }
		else {
			match status / 100 {
				2 { 'OK' }
				3 { 'Redirect' }
				4 { 'Client Error' }
				5 { 'Server Error' }
				else { 'Status' }
			}
		}
	}
}

// render_response_body produces the wire body string from a `[body …]`
// element. Scalar string → verbatim; scalar non-string → stringified;
// structured child → re-rendered via CX text-render.
fn render_response_body(body_el cx.Element) string {
	if body_el.items.len == 0 {
		if body_el.attrs.len > 0 {
			b := body_el.attrs[0]
			match b.value.kind() {
				.string_kind { return b.value.string_value() }
				else {}
			}
		}
		return ''
	}
	first := body_el.items[0]
	return render_node_text(first)
}

// render_node_text — simple text rendering for response bodies. A
// ScalarNode string is returned verbatim; other node kinds run through
// the standard render pipeline.
fn render_node_text(n cx.Node) string {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		// A bytes body is its OCTETS on the wire. In memory a bytes value is
		// its `0x…` image (cx-core-code#77), so returning the payload string
		// served the image's hex characters — a `[body [$io:read-file-bytes
		// …]]` reached the client as `0x3c…` (cx-platform-sso#4's SAML rows).
		if n.scalar_kind() == .bytes_type && v.is_string() {
			return scalar_octets(n, v).bytestr()
		}
		if v.is_string() {
			return v.string_value()
		}
		return scalar_to_text(v)
	}
	return render(n, 'text') or { '' }
}

// listener_default_body_cap is code.md §10.3.1's default max-body-bytes= —
// the cap a listener with none of its own (`[$http:serve]`, the xap host)
// enforces (#1734).
const listener_default_body_cap = 10_485_760

// listener_body_cap maps a service's max-body-bytes= onto the reactor's int
// bound: a positive value is the cap; 0 (no cap, the in-process lane's reading
// in services.v) is the largest body one buffer can be.
fn listener_body_cap(max_body_bytes i64) int {
	if max_body_bytes <= 0 || max_body_bytes > i64(max_int - 65536) {
		return max_int - 65536
	}
	return int(max_body_bytes)
}

// listener_error_callback is the reactor's err_cb. A request whose body is over
// the listener's cap is answered 413 `CXER0164` PAYLOAD_TOO_LARGE (code.md
// §10.3.1, the 413 row of the services table) before any of the body is read,
// and the reactor then closes the connection. It used to have no err_cb at
// all, so the default ended the response with nothing written: a body over
// 64 KiB answered NOTHING (`curl: (52) Empty reply from server`), whatever
// max-body-bytes= said (#1734). Built with mk_wire like the 401 and 404 paths,
// so a framework refusal stays loud; the body names the code. Every other
// reactor error keeps the default's answer.
fn listener_error_callback(data voidptr, req picohttpparser.Request, mut res picohttpparser.Response, err IError) {
	if err.msg() == 'RequestBodyTooLargeError' {
		w := WireResp{
			status:  413
			headers: [WireHeader{
				name:  'Content-Type'
				value: 'text/plain; charset=utf-8'
			}, WireHeader{
				name:  'Connection'
				value: 'close'
			}]
			body:    'cx-err:CXER0164 payload too large\n'
		}
		send_all(res.fd, serialize_wire(w, false))
		return
	}
	if err.msg() == 'RequestChunkedMalformedError' {
		// cx-platform-net#2: a chunked body whose framing is malformed is a
		// 400 BAD_REQUEST CXER0160, the code the in-process lane answers an
		// unparseable body with (code.md §10.3.6).
		w := WireResp{
			status:  400
			headers: [WireHeader{
				name:  'Content-Type'
				value: 'text/plain; charset=utf-8'
			}, WireHeader{
				name:  'Connection'
				value: 'close'
			}]
			body:    'cx-err:CXER0160 bad request: malformed chunked body\n'
		}
		send_all(res.fd, serialize_wire(w, false))
		return
	}
	// cx-platform-net#16: a request head the strict parser refuses (a bare LF,
	// whitespace before a field, obs-fold, a non-ASCII request-target) or a
	// framing it refuses (Transfer-Encoding beside Content-Length, chunked not
	// last, an unknown coding, an empty Content-Length) is a 400 BAD_REQUEST
	// CXER0160 — it used to be answered with nothing, or framed by
	// Content-Length and served. The reactor closes the connection after it.
	// An unknown transfer coding is the same 400 (RFC 9112 §6.1's 501 is a
	// SHOULD; the services table's code for a malformed request is CXER0160).
	msg := err.msg()
	if msg.starts_with('RequestInvalidError') || msg.starts_with('error parsing request') {
		why := if msg.starts_with('RequestInvalidError: ') {
			msg.all_after('RequestInvalidError: ')
		} else {
			msg.all_after('error parsing request: ')
		}
		w := WireResp{
			status:  400
			headers: [WireHeader{
				name:  'Content-Type'
				value: 'text/plain; charset=utf-8'
			}, WireHeader{
				name:  'Connection'
				value: 'close'
			}]
			body:    'cx-err:CXER0160 bad request: ${why}\n'
		}
		send_all(res.fd, serialize_wire(w, false))
		return
	}
	res.end()
}

// spawn_shared_reactors binds ONE listening socket and spawns N picoev
// worker loops (one per core) that all watch that shared fd — the kernel
// distributes accept()s across the worker threads (the shared-listener
// multi-reactor model; picoev cx_shared_listener patch). macOS
// SO_REUSEPORT does not load-balance, but shared-fd accept does. All
// workers share the read-only &ListenerHandler; per-request env clones +
// the &ProgramState locks keep concurrent handler eval safe.
pub fn spawn_shared_reactors(mut h ListenerHandler, host string, port int) ! {
	spawn_reactors(mut h, host, port, TlsReactorSpec{})!
}

// http_default_reactors — the reactor count when CX_HTTP_N is unset.
// Cleartext: min(4, cores). The reactors only parse; the handlers run on the
// dispatch executors, and 4 is where the per-request GC lock starts to
// dominate (the note below). TLS: one per core up to 16 (cx-platform-net#20).
// A TLS reactor also runs its connections' handshakes, and a server
// handshake is one private-key operation (~12 ms for RSA-4096 under mbedtls).
// With 4 reactors a listener completed 330 handshakes a second, so a burst of
// 1,000 clients connecting at once overflowed the listen queue: `connect
// ETIMEDOUT`, p99 ~1 s, 8.6k req/s. 16 reactors complete 1,150-1,290
// handshakes a second, with the steady 10k row unchanged (73-79k req/s,
// p99 0.17-0.20 s, peak RSS 421-425 MB).
pub fn http_default_reactors(ncpu int, tls bool) int {
	if ncpu < 1 {
		return 1
	}
	if tls {
		return if ncpu < 16 { ncpu } else { 16 }
	}
	return if ncpu < 4 { ncpu } else { 4 }
}

// spawn_reactors — spawn_shared_reactors, TLS-terminating every connection on
// the reactors when `tls` names a certificate (tls_reactor).
fn spawn_reactors(mut h ListenerHandler, host string, port int, tls TlsReactorSpec) ! {
	bind_host := if host == '' { listener_default_host } else { host }
	family := if bind_host.contains(':') { net.AddrFamily.ip6 } else { net.AddrFamily.ip }
	config := picoev.Config{
		port:      port
		host:      bind_host
		family:    family
		cb:        listener_callback
		user_data: h
		// The per-connection read buffer bounds one REQUEST (head + body):
		// picoev's 4096 default could not hold a SAML response form POST
		// (#1394's ACS row, 6–20 KB) and the served fold answered nothing.
		// 64 KiB per fd × max_fds (1024) is address space, not resident memory;
		// a request above it is refused, never silently truncated.
		max_read:  65536
		// #1734: the BODY bound is the service's max-body-bytes= (code.md
		// §10.3.1, default 10 MiB) and not the 64 KiB read buffer. A body within
		// it grows that connection's buffer to fit; a body over it is answered
		// 413 CXER0164 by listener_error_callback before any of it is read. The
		// 64 KiB bound above now holds the request HEAD only.
		max_body: if h.max_body > 0 { h.max_body } else { listener_default_body_cap }
		err_cb:   listener_error_callback
	}
	// Warm the static-file cache singleton before workers spawn (the
	// cache fills concurrently afterward under its own rwlock).
	serve_file_cache_init()
	// #275: the dispatch-executor pool must exist before any reactor can
	// enqueue (idempotent; shared by every listener in the process).
	cx_dispatch_start_executors()
	listen_fd := picoev.listen_socket(config)!
	// Default to a SINGLE reactor for soundness. The multi-reactor model exposes a
	// residual macOS-specific vgc allocator concurrency corruption (#57): under >=2
	// concurrent reactor mutators a small-object span slot can be reissued while live,
	// crashing ~3% of heavy-load runs. Single-reactor is sound BY CONSTRUCTION — one
	// mutator on the HTTP request path means the race's >=2-mutator precondition cannot
	// occur (verified: 0 crashes single-reactor vs ~3% multi; Linux 0/92, i.e. the bug
	// is in the macOS mach-suspend-STW interaction, not the request logic). That residual
	// is fixed on the cooperative-safepoint collector (the default -gc e; #63/#58 — the
	// concurrency-soundness gate passes on it), so the listener now DEFAULTS to a small
	// multi-core fan-out (min(4, cores)); CX_HTTP_WORKERS tunes it. The #37 own-vs-rent
	// allocator rework remains a perf follow-up. The #57 OOM is addressed in three parts: the vgc_alloc_large wait
	// (large-span path), the per-iteration closures-table aliasing in the [?for] walker
	// (eval.v / matcher.v clone_frame_sharing_closures), and http_reactor_maybe_collect()
	// below, which bounds the per-request transient heap (the large-span fix alone left a
	// linear small-object leak that still OOM'd under sustained polling).
	// Reactor (worker) count. Default: a small multi-core fan-out — min(4, cores);
	// a TLS listener, min(cores, 16), since its reactors run the handshakes
	// (http_default_reactors, cx-platform-net#20).
	// 4 is where the per-request global GC lock starts to dominate on a many-core
	// box, so the default doesn't fan out to every core (it scales sensibly from a
	// laptop to a big server without tuning). CX_HTTP_N overrides (#97):
	//   - an integer → that many workers (HONORED, incl. > cores — a 64-core test
	//                  gets 64). > cores oversubscribes (kernel time-slices,
	//                  usually slower) — honored but flagged, never silently shrunk.
	//   - `max`      → one worker per core.
	// `CX_HTTP_WORKERS` is the retired (verbose) name, still read as a DEPRECATED
	// alias (CX_HTTP_N wins if both are set). HTTP worker count stays an env var
	// by design (deploy-time ops config, not source syntax — #95).
	ncpu := runtime.nr_cpus()
	// #145 RESOLVED: the multi-reactor vgc sweep-while-live residual was a macOS-only
	// async mach-suspend register/SP capture gap (Linux's signal-suspend was always
	// sound). Fixed by switching the darwin STW to a signal-based suspend (precise,
	// kernel-delivered capture) — third_party/v vgc_platform.h. Gate-green bf1=0 +
	// crash=0 on macOS AND Linux Docker at the #144 churn cadence, comparable/higher
	// throughput. So the default returns to the multi-core fan-out min(4, cores).
	// Evidence + gate: vcx/tests/soundness/ISSUE-145-NOTES.md
	// (make test-vcx-concurrency-soundness).
	mut n := http_default_reactors(ncpu, tls.cert != '')
	mut requested := 0 // >0 when the user asked for an explicit count
	mut wname := 'CX_HTTP_N'
	mut ovopt := os.getenv_opt('CX_HTTP_N')
	if ovopt == none {
		if legacy := os.getenv_opt('CX_HTTP_WORKERS') {
			eprintln('cx http: CX_HTTP_WORKERS is deprecated — use CX_HTTP_N (honoring it for now)')
			ovopt = legacy
			wname = 'CX_HTTP_WORKERS'
		}
	}
	if ov := ovopt {
		s := ov.trim_space().to_lower()
		if s == 'max' {
			n = ncpu
		} else {
			k := s.int()
			if k >= 1 {
				n = k
				requested = k
			}
		}
	}
	if n < 1 {
		n = 1
	}
	// Fail-loud worker cap (#94): an explicit count over 64×ncpu is a typo /
	// resource error, raised loudly — never silently clamped (the old behaviour).
	// Mirrors the `[par]` CXER0153 sanity cap; `max` / the default never trip it.
	http_worker_cap := 64 * (if ncpu < 1 { 1 } else { ncpu })
	if n > http_worker_cap {
		return error('cx-err:CXER0153: E_PAR_WIDTH_TOO_LARGE: ${wname}=${n} exceeds the fail-loud cap of 64×ncpu (${http_worker_cap}) — lower it; cx http never silently clamps the worker count')
	}
	if requested > ncpu && n > ncpu {
		// Guidance, not a cap: more workers than cores time-slice and usually run
		// SLOWER on this workload. Honored as asked.
		eprintln('cx http: ${n} workers on ${ncpu} cores — oversubscribed (usually slower than ~${ncpu})')
	}
	mut tickets_from := unsafe { nil }
	// One reactor at a time watches the listening descriptor (the accept
	// token, cx-platform-net#25): a connection wakes one reactor, not n.
	accept_group := picoev.new_accept_group(listen_fd, n)
	for ri in 0 .. n {
		// One TLS server context PER REACTOR: mbedtls serializes every private-key
		// operation on one key behind the key's own mutex (RSA blinding), so a
		// shared context ran every reactor's handshakes on one core. The
		// session-ticket keys are the listener's, not the reactor's: every
		// context after the first seals and opens tickets with the first one's
		// keys (cx-platform-net#21), so a reconnect resumes on any reactor.
		rcfg := if tls.cert == '' {
			config
		} else {
			srv := tls_reactor_server(tls.cert, tls.key, tls.alpn, tickets_from)!
			if isnil(tickets_from) {
				tickets_from = srv
			}
			picoev.Config{
				...config
				tls: srv
			}
		}
		mut w := picoev.new_with_listen_fd_in(rcfg, listen_fd, accept_group, ri)!
		if n == 1 {
			// one reactor: it accepts the whole backlog per wake-up (cx-platform-net#26)
			w.cx_accept_alone()
		}
		// cx-platform-net#29 (lever 9): an inline slot (requests run on the
		// reactor; the sentinel hands a stuck reactor's loop to a spare)
		cx_inline_register(voidptr(w))
		spawn cx_reactor_thread(voidptr(w))
	}
}

// start_http_listener binds + spawns the real-socket picoev listener for
// the service. listen_socket() binds synchronously, so the socket is
// listening (backlog queued) by the time we return — callers may issue
// requests immediately. When `rec.block` is true, blocks until [?stop]
// or process termination flips the service status.
fn start_http_listener(mut rec ServiceRecord, limits []InboundLimit, ljournal LimitsJournalSpec, immutable []ImmutableContentSpec, mut env MatchEnv) ! {
	host := if rec.bind_host == '' { listener_default_host } else { rec.bind_host }
	mut h := &ListenerHandler{
		mode:               .service
		service_name:       rec.name
		enclosing_bindings: env.bind_snapshot()
		enclosing_closures: env.closures.clone()
		enclosing_dyn:      env.dyn_context.clone()
		enclosing_scope:    env.scope
		state:              unsafe { env.state }
		carry:              cap_thread_carry()
		max_body:           listener_body_cap(rec.max_body_bytes)
		limiter:            new_inbound_limiter(limits)
		immutable:          immutable
	}
	h.tmpl_frame = frame_of_map(h.enclosing_bindings)
	if ljournal.url != '' {
		// cx-platform-xap#27 (http.md §14.4): the refusal journal and the shared
		// counters are the application host's (it holds the journal); a binding
		// it refuses refuses the service before the socket binds.
		cx_limits_journal_hook(h.limiter, ljournal, rec.name) or {
			return code.EvalError{
				code:    'cx-err:CXER0001'
				message: '[?http-service] [limits-journal] ${err.msg()}'
			}
		}
	}
	// Stash the handler pointer (no stoppable server handle exists — see
	// KNOWN LIMITATION). stop is observed via the service `status`.
	rec.listener_handle = voidptr(h)
	// #28/W26 (found live by the studio's layout broadcast): the generic-topic
	// SSE close hook was registered ONLY on the handler-listener path, so on
	// THIS path — [?http-service], i.e. every reference estate — a client that
	// dropped its /stream left its fd in cx_sse_topic_subs forever. The OS
	// recycles the number onto the next accepted connection and the next
	// [$http:sse-publish] writes the frame INTO THAT CONNECTION'S RESPONSE
	// (curl: "Received HTTP/0.9"). Registration is append-only and idempotent;
	// picoev's close_conn and the accept-time recycle guard both notify it.
	picoev.cx_set_sse_on_close(cx_sse_topic_on_close_fd)
	retain_listener_handler(h) // vgc root — picoev holds h only as voidptr (#57)
	if rec.tls_cert != '' {
		// #875 (http.md §13.1): a [tls cert= key=] child puts TLS + ALPN
		// ("h2", "http/1.1") on this port; the negotiated protocol selects
		// the framing. No [tls] → the cleartext picoev path below, exactly
		// as before (no h2c — §13.1).
		start_tls_service_listener(mut h, host, rec.port, rec.tls_cert, rec.tls_key)!
	} else {
		spawn_shared_reactors(mut h, host, rec.port)!
	}
	if rec.block {
		// Block until [?stop] or process termination flips status. Polls
		// every 100ms — coarse but ample for a static-file host.
		//
		// This poll is also the service's sched SAFEPOINT (RULED: 1358-a): a
		// blocking service IS the live loop that turns the timer wheel, so a
		// timer armed before the service blocks fires here. Sliced to the
		// earliest armed deadline so a 100 ms poll does not delay a shorter one.
		for {
			cur := env.state.service_get(rec.name) or { break }
			if cur.status == 'stopped' {
				break
			}
			mut step_ms := i64(100)
			$if !cx_no_pack_sched ? {
				cap_ms := code.sched_slice_cap_ms(env)
				if cap_ms > 0 && cap_ms < step_ms {
					step_ms = cap_ms
				}
			}
			time.sleep(step_ms * time.millisecond)
			$if !cx_no_pack_sched ? {
				code.sch_pump(mut env)
			}
		}
	}
}

// start_handler_listener is the module `[$http:serve url $handler $opts]`
// entry (env-aware dispatch in stdlib_http.v). It runs the SAME picoev
// engine as the directive, dispatching each request to the single CX
// handler closure (.handler mode). picoev.new() binds synchronously.
// When `block` is true, serve() runs on the calling fiber and does not
// return (until process termination — picoev has no break path, see
// KNOWN LIMITATION); otherwise the listener is spawned and an
// [http-server] handle is returned.
fn start_handler_listener(handler cx.Node, host string, port int, block bool, tls_cert string, tls_key string, mut env MatchEnv) !cx.Node {
	mut h := &ListenerHandler{
		mode:               .handler
		service_name:       ''
		handler:            handler
		enclosing_bindings: env.bind_snapshot()
		enclosing_closures: env.closures.clone()
		enclosing_dyn:      env.dyn_context.clone()
		enclosing_scope:    env.scope
		state:              unsafe { env.state }
		carry:              cap_thread_carry()
	}
	h.tmpl_frame = frame_of_map(h.enclosing_bindings)
	// #28: register the generic-topic SSE close hook so a held feed fd is dropped
	// from every topic synchronously when picoev closes the socket (under the
	// publish lock), preventing a concurrent [$http:sse-publish] from writing to
	// a reused fd. Matches the XAP feed's cx_set_sse_on_close discipline.
	picoev.cx_set_sse_on_close(cx_sse_topic_on_close_fd)
	retain_listener_handler(h) // vgc root — picoev holds h only as voidptr (#57)
	if tls_cert != '' {
		// #875 (http.md §13.1): tls:// serve — TLS + ALPN ("h2", "http/1.1").
		start_tls_service_listener(mut h, host, port, tls_cert, tls_key)!
	} else {
		spawn_shared_reactors(mut h, host, port)!
	}
	bind_host := if host == '' { listener_default_host } else { host }
	scheme := if tls_cert != '' { 'tls' } else { 'tcp' }
	url := '${scheme}://${bind_host}:${port}'
	if block {
		// All worker loops spawned on their own threads; keep the calling
		// fiber alive (no in-process stop pre-fork-patch — a signal tears
		// it down with the process).
		//
		// The park is a sched SAFEPOINT (RULED: 1358-a). It used to sleep an
		// HOUR at a time, which meant a served process armed timers that could
		// not fire for up to an hour — the reason a `[$sched:after]` in a
		// serving program looked inert. It now waits at most a second, and less
		// when this lineage has a nearer deadline.
		for {
			mut step_ms := i64(1000)
			$if !cx_no_pack_sched ? {
				cap_ms := code.sched_slice_cap_ms(env)
				if cap_ms > 0 && cap_ms < step_ms {
					step_ms = cap_ms
				}
			}
			time.sleep(step_ms * time.millisecond)
			$if !cx_no_pack_sched ? {
				code.sch_pump(mut env)
			}
		}
		return http_server_handle(url) // unreachable; satisfies the return type
	}
	return http_server_handle(url)
}

// stop_http_listener_for marks the listener bound to `rec` as drained.
// picoev has no break path (see KNOWN LIMITATION), so the listening
// socket is freed only at process exit; until then dispatch_request
// answers 503 for the stopped service. The service-status flip is owned
// by eval_stop (services.v); this hook exists for symmetry with the
// wasm stub and future fork-patched teardown.
fn stop_http_listener_for(rec &ServiceRecord) {
	// No socket-level teardown available pre-fork-patch; intentional no-op.
}

// services_listener_init_globals — module-init hook called from
// stdlib_codec.v's init(): this file's dispatch/gc/SSE globals need REAL
// reference mutexes (a zero-valued value-typed sync.Mutex is NOT a usable
// pthread mutex on Darwin — #275), and the init must live per-variant so
// the wasm build (which excludes this file) still compiles (#329).
pub fn services_listener_init_globals() {
	// #275: dispatch-executor bookkeeping — 16 executors corrupt the maps
	// without real mutual exclusion (map_delete/rehash crashes in the
	// concurrency-soundness gate).
	cx_disp_mu = sync.new_mutex()
	cx_disp_pending = map[int][]DispatchJob{}
	// Same latent class, pre-existing: silently non-locking value-typed
	// globals; the gc-churn counters and the handler retainer tolerated it
	// by luck (rare/benign collisions).
	cx_http_gc_lock = sync.new_mutex()
	cx_http_live_lock = sync.new_mutex()
	// #303: the SSE subscriber registries did NOT tolerate it by luck —
	// concurrent subscribes raced the `subs << fd` append and lost a
	// registration (pushed=1 under load). The subscribe-ack readiness
	// barrier (#124/#176) depends on these locks actually locking.
	cx_sse_topic_lock = sync.new_mutex()
	cx_sse_topic_subs = map[string][]int{}
	// The application host's SSE/render/push/pump globals were seeded here
	// until RS-24; they are xap's, so xap's init() (vcx/xap/module_init.v) seeds them through
	// xap_serve_init_globals() (stdlib_xap_serve_notd_wasm32_emcc.v). What net
	// seeds instead is the default for its two xap hooks, below.
	cx_xap_http_dispatch_hook = xap_http_dispatch_unwired
	cx_xap_sse_subscribe_hook = xap_sse_subscribe_unwired
	cx_xap_gate_free_hook = xap_gate_free_unwired
	cx_limits_journal_hook = limits_journal_unwired
	// #875: the TLS/h2 serve lane's registries + connection cap
	// (http_h2_serve_notd_wasm32_emcc.v) — same real-mutex requirement.
	http_tls_serve_init_globals()
}

// ── the application host's two hooks (RS-24, owner D28a/D34a) ──────────
//
// A listener in `.xap` mode (bound by `[$xap:serve]`) hands each request to
// the application host and, on an SSE promotion, the fd to the host's
// subscriber set. Until RS-24 those were two same-module calls into
// stdlib_xap_serve_notd_wasm32_emcc.v — a call from cx-platform-net into
// cx-platform-xap, against the pin direction (xap pins net, never the
// reverse). D34a fixes such a call by the mover, never by inverting a pin:
// net declares the two hooks and xap's registrar installs them
// (xap_serve_register_net_hooks, called from xap_ring2_register). The
// signatures are the two functions' own, unchanged.
// The peer address rides along (cx-platform-xap#22 slice 3): a principal-keyed
// limit on [$xap:serve] counts a request that proved no one against it.
type XapHttpDispatchFn = fn (rt_id int, method string, raw_path string, body string, xsp_hdrs XspReqHdrs, wire_hdrs []WireHeader, peer string, mut env MatchEnv) WireResp

type XapSseSubscribeFn = fn (rt_id int, fd int, ack string, delta bool, seq u64, xsp bool)

// XapGateFreeFn answers whether the application host serves this request
// without evaluating the program beside a running sched callback, so that
// dispatch_request answers it without entering the serve gate
// (cx-platform-flow#46). Registered by xap's registrar with the two hooks
// above; the default answers false — every request is gated.
pub type XapGateFreeFn = fn (rt_id int, method string, raw_path string, body string) bool

// LimitsJournalFn attaches a [?http-service]'s `[limits-journal …]` to its
// limiter (cx-platform-xap#27): the refusal sink, and with share_ms > 0 the
// exchange of consumption with the other nodes on the stream. The journal is
// the application host's (xap holds the journal machinery), so it is a hook.
pub type LimitsJournalFn = fn (lim &InboundLimiter, spec LimitsJournalSpec, service string) !

__global (
	cx_xap_http_dispatch_hook XapHttpDispatchFn
	cx_xap_sse_subscribe_hook XapSseSubscribeFn
	cx_xap_gate_free_hook     XapGateFreeFn
	cx_limits_journal_hook    LimitsJournalFn
)

// register_limits_journal_hook — installed once by xap's registrar, beside
// register_xap_hooks.
pub fn register_limits_journal_hook(f LimitsJournalFn) {
	cx_limits_journal_hook = f
}

// limits_journal_unwired — the default: a binary without the application host
// refuses a [limits-journal] by name instead of serving unjournaled.
fn limits_journal_unwired(lim &InboundLimiter, spec LimitsJournalSpec, service string) ! {
	return error('needs the application host (cx-platform/xap) in this binary — it holds the journal')
}

// register_xap_hooks — installed once by xap's registrar, before any
// listener exists (the composer runs from platform's init()).
pub fn register_xap_hooks(dispatch XapHttpDispatchFn, subscribe XapSseSubscribeFn) {
	cx_xap_http_dispatch_hook = dispatch
	cx_xap_sse_subscribe_hook = subscribe
}

// The defaults services_listener_init_globals seeds. Only `[$xap:serve]` binds
// a `.xap` listener, and that verb is registered by the same registrar that
// installs the hooks, so reaching either default means a binary composed an
// xap listener without the application host — a composition defect, which
// panics by name rather than answering as if a host were there.
fn xap_http_dispatch_unwired(rt_id int, method string, raw_path string, body string, xsp_hdrs XspReqHdrs, wire_hdrs []WireHeader, peer string, mut env MatchEnv) WireResp {
	panic('cx-platform-net: an xap-mode listener dispatched ${method} ${raw_path} with no application host registered (register_xap_hooks was never called)')
}

// register_xap_gate_free_hook — installed by xap's registrar beside
// register_xap_hooks (cx-platform-flow#46).
pub fn register_xap_gate_free_hook(f XapGateFreeFn) {
	cx_xap_gate_free_hook = f
}

// xap_gate_free_unwired — the default: no route is gate-free.
fn xap_gate_free_unwired(rt_id int, method string, raw_path string, body string) bool {
	return false
}

fn xap_sse_subscribe_unwired(rt_id int, fd int, ack string, delta bool, seq u64, xsp bool) {
	panic('cx-platform-net: an xap-mode listener promoted fd ${fd} to SSE with no application host registered (register_xap_hooks was never called)')
}

// listener_default_host is the address a listener binds when its declaration
// names none — LOOPBACK, never every interface (cx-private#1806; RULED:
// STREAM-1). A service reachable from the network is a choice its author
// spells (`[bind-host "0.0.0.0"]`, a `tcp://0.0.0.0:…` URL, a deployment's
// host=), not a default every test host and every scaffold inherits: an
// omitted host bound 0.0.0.0, so every real-socket test host asked macOS's
// application firewall about every rebuilt cx (cx-private#1784), and a demo
// served on a laptop answered the whole LAN. http.md §10.3's [?http-service]
// mapping and the xap host (which binds through spawn_shared_reactors) read it.
pub const listener_default_host = '127.0.0.1'

// CX_HTTP_INLINE (cx-platform-net#29, lever 9; RULING NET-29-LEVER9 (b)):
// reactor-inline by default; a stuck reactor is handed off; CX_HTTP_INLINE=0
// keeps the pool. An admitted request runs on the reactor that parsed it, with
// no hop to a dispatch executor. The hop was one semaphore post to a parked
// executor and its wait per request: on box-2's 16-reactor TLS herd every
// libSystem call per handshake was at parity with Python's asyncio server but
// that one (cond_signal 1.00, cond_wait 0.75, ~2.3 context switches per
// handshake), herd kernel time 92.6 us per handshake against Python's 54.9 and
// 59.5 inline (box-2-n29prof12, net 2060f29). #275's isolation holds: the
// dispatch sentinel (2 ms tick) sees a reactor inside one request past a tick
// and hands the reactor's loop to a spare thread (picoev's cx_resume_loop), so
// a blocking handler stalls its reactor's other connections at most ~a tick;
// the stuck thread joins the spares when its handler returns. The spares are
// threads made for handoffs, at most CX_HTTP_EXEC of them (default 16) beside
// the reactors; with none parked and the cap reached a stuck reactor waits for
// its handler. CX_HTTP_INLINE=0 runs every request on the dispatch-executor
// pool (§14's bounded queue and its 503); HTTP/2 streams always do.
__global (
	cx_http_inline_state int // 0 unread, 1 off, 2 on
)

fn cx_http_inline_on() bool {
	if cx_http_inline_state == 0 {
		cx_http_inline_state = if os.getenv('CX_HTTP_INLINE') == '0' { 1 } else { 2 }
	}
	return cx_http_inline_state == 2
}

// cx_inline_cap bounds the reactors with an inline slot (all listeners of the
// process); a reactor past it sends its requests to the pool
const cx_inline_cap = 256

// cx_inline_stuck_ns — a request running on its reactor longer than this (one
// sentinel tick) hands the reactor's loop off
const cx_inline_stuck_ns = u64(2_000_000)

// The slot arrays are allocated once, at cx_inline_cap, before any reactor
// runs (cx_dispatch_start_executors) and never grow (a reactor reads its slot
// while another listener registers): cx_inline_job roots the admitted request
// between the callback that admitted it and the run right after (a __global,
// as the ring roots queued jobs). The spare arrays are guarded by
// cx_inline_mu (nothing allocates under it: the spares' semaphores are made
// with the arrays); a spare reads its own assignment after the post.
__global (
	cx_inline_job   []DispatchJob
	cx_inline_has   []bool
	cx_inline_pvs   []voidptr // &picoev.Picoev of slot i
	cx_inline_n     u32 // atomic: registered reactors
	cx_inline_mu    &sync.Mutex
	cx_spare_sems   []voidptr // &sync.Semaphore of spare i
	cx_spare_pv     []voidptr // the &picoev.Picoev handed to spare i (nil: none)
	cx_spare_parked []int // parked spares (LIFO)
	cx_spare_ids    int   // spare ids given out (threads made for handoffs + reactor threads turned spare)
	cx_spare_made   int   // threads made for handoffs (at most cx_disp_nexec)
)

fn C.atomic_compare_exchange_strong_u64(voidptr, voidptr, u64) bool

// cx_inline_register gives a reactor an inline slot (before its thread runs).
fn cx_inline_register(pvp voidptr) {
	if !cx_http_inline_on() {
		return
	}
	mut pv := unsafe { &picoev.Picoev(pvp) }
	cx_inline_mu.lock()
	n := int(C.atomic_load_u32(&cx_inline_n))
	if n < cx_inline_cap {
		pv.cx_slot = n
		cx_inline_pvs[n] = pvp
		C.atomic_store_u32(&cx_inline_n, u32(n + 1))
	}
	cx_inline_mu.unlock()
}

// cx_inline_after_cb — picoev's poll_once calls it after each fd callback:
// the request that callback admitted runs now, on this reactor. The loop's
// owner word holds the time it began while it runs; false when the sentinel
// swapped the word meanwhile (the loop is a spare's now).
fn cx_inline_after_cb(mut pv picoev.Picoev) bool {
	slot := pv.cx_slot
	if slot < 0 || slot >= cx_inline_cap || !cx_inline_has[slot] {
		return true
	}
	job := cx_inline_job[slot]
	cx_inline_job[slot] = DispatchJob{}
	cx_inline_has[slot] = false
	began := u64(time.sys_mono_now()) | 2 // never 0 (running the loop) or 1 (handed off)
	C.atomic_store_u64(&pv.cx_run, began)
	cx_dispatch_run_inline(job)
	mut expected := began
	return C.atomic_compare_exchange_strong_u64(&pv.cx_run, &expected, 0)
}

// cx_inline_check_stuck — the sentinel's tick: every reactor inside one
// request for more than a tick is handed off.
fn cx_inline_check_stuck() {
	n := int(C.atomic_load_u32(&cx_inline_n))
	now := u64(time.sys_mono_now())
	for i in 0 .. n {
		pvp := cx_inline_pvs[i]
		pv := unsafe { &picoev.Picoev(pvp) }
		began := C.atomic_load_u64(&pv.cx_run)
		if began <= 1 || now <= began || now - began < cx_inline_stuck_ns {
			continue
		}
		cx_inline_handoff(pvp, began)
	}
}

// cx_inline_handoff gives the loop of `pvp` (a &picoev.Picoev) to a spare thread: a parked one, else a
// new one under the cap (none: the reactor waits for its handler). The
// compare-and-swap of the owner word (began -> 1) decides against the running
// request's own (began -> 0) — exactly one of them wins.
fn cx_inline_handoff(pvp voidptr, began u64) {
	pv := unsafe { &picoev.Picoev(pvp) }
	cx_inline_mu.lock()
	mut id := -1
	mut made := false
	if cx_spare_parked.len > 0 {
		id = cx_spare_parked.pop()
	} else if cx_spare_made < cx_disp_nexec && cx_spare_ids < cx_inline_cap {
		id = cx_spare_ids
		cx_spare_ids++
		cx_spare_made++
		made = true
	} else {
		cx_inline_mu.unlock()
		return
	}
	mut expected := began
	if !C.atomic_compare_exchange_strong_u64(&pv.cx_run, &expected, 1) {
		// the request returned meanwhile: the spare goes back (a new one is
		// parked unstarted: its thread starts at its first handoff)
		if made {
			cx_spare_ids--
			cx_spare_made--
		} else {
			cx_spare_parked << id
		}
		cx_inline_mu.unlock()
		return
	}
	cx_spare_pv[id] = pvp
	cx_inline_mu.unlock()
	C.atomic_fetch_add_u64(&cx_disp_stat_hand, 1)
	if made {
		spawn cx_spare_thread(id)
	} else {
		mut sem := unsafe { &sync.Semaphore(cx_spare_sems[id]) }
		sem.post()
	}
}

// cx_reactor_thread runs a reactor's loop; when the loop is handed off (its
// request blocked past a tick) the thread finishes that request, then joins
// the spares.
fn cx_reactor_thread(pvp voidptr) {
	mut pv := unsafe { &picoev.Picoev(pvp) }
	pv.serve()
	cx_inline_mu.lock()
	if cx_spare_ids >= cx_inline_cap {
		cx_inline_mu.unlock()
		return // no room for another spare: the thread ends
	}
	id := cx_spare_ids
	cx_spare_ids++
	cx_inline_mu.unlock()
	cx_spare_serve(id)
}

// cx_spare_thread — a thread made for a handoff: it runs the loop it was
// given, then serves as a spare.
fn cx_spare_thread(id int) {
	mut pv := cx_spare_take(id)
	pv.cx_resume_loop()
	cx_spare_serve(id)
}

// cx_spare_serve parks spare `id` until a handoff gives it a loop, runs that
// loop until it is handed off again, and parks again.
fn cx_spare_serve(id int) {
	mut sem := unsafe { &sync.Semaphore(cx_spare_sems[id]) }
	for {
		cx_inline_mu.lock()
		cx_spare_parked << id
		cx_inline_mu.unlock()
		// #316: parked in a GC-safe region, like a parked executor
		gc_safe_region_enter()
		sem.wait()
		gc_safe_region_exit()
		mut pv := cx_spare_take(id)
		pv.cx_resume_loop()
	}
}

fn cx_spare_take(id int) &picoev.Picoev {
	cx_inline_mu.lock()
	pvp := cx_spare_pv[id]
	cx_spare_pv[id] = unsafe { nil }
	cx_inline_mu.unlock()
	return unsafe { &picoev.Picoev(pvp) }
}

fn cx_dispatch_run_inline(job0 DispatchJob) {
	mut job := job0
	for {
		w := dispatch_request(mut job.h, job.method, job.path, job.body, job.xsp, job.hdrs,
			job.peer)
		if w.sse {
			prelude := 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n'
			if w.sse_topic != '' {
				cx_sse_topic_subscribe(sse_topic_key(w.sse_topic, w.sse_xsp), job.fd, prelude + w.body)
			} else {
				cx_xap_sse_subscribe_hook(w.sse_rt, job.fd, prelude + w.body, w.sse_delta, w.sse_seq,
					w.sse_xsp)
			}
			cx_dispatch_finish(job.fd, true)
			return
		}
		is_head := job.method.to_upper() == 'HEAD'
		wr, closing := listener_apply_conn_mode(w, job.conn)
		send_all(job.fd, serialize_wire(wr, is_head))
		if closing {
			// the FIN after the queued records: the sender's when any are
			// queued (cx-platform-net#29)
			if C.cx_tls_fd_shut_after(job.fd) != 0 {
				net.shutdown(job.fd, how: .write)
			}
		}
		http_reactor_maybe_collect()
		if next := cx_dispatch_finish(job.fd, false) {
			job = next
			continue
		}
		return
	}
}
