@[has_globals]
module picoev

import os
import sync
import sync.stdatomic

// ── cx patch — held-open fds for SSE (§24) ───────────────────────────────────
//
// An SSE feed keeps its connection fd open across many pushes, fed from OTHER
// reactors' request handlers (a `/intent/sign` POST on reactor B pushes a frame
// to a held `/events` fd accepted by reactor A — a raw write to the socket fd
// works regardless of which loop owns it). picoev's per-fd idle timeout would
// otherwise close a held SSE fd, and an fd closed by picoev could have its
// number reused for a fresh connection before the next push (a cross-reactor
// write-to-wrong-socket race).
//
// The fix is a small, lock-guarded held-fd set the request callback marks via
// `cx_hold_fd` (no Picoev instance needed — the callback only has the fd):
// `handle_timeout` skips held fds, and `close_conn` notifies the cx layer (so it
// drops the fd from its subscriber set under the push lock) BEFORE the socket is
// closed, closing the reuse race. `cx_release_fd` clears the mark.
type CxSseCloseFn = fn (int)

// Up to this many independent SSE registries may register a close hook
// (the generic topic registry and the XAP feed registry are two TODAY —
// the original single global slot meant whichever registered last silently
// disconnected the other from close notifications, leaving stale fds whose
// numbers the OS then recycled onto fresh connections: cross-connection
// frame writes and swallowed requests, #873).
const cx_sse_close_cap = 4

// CxDeferCloseFn — cx-private #275 (handlers off reactors): consulted by
// close_conn BEFORE closing a socket. Returning true means a dispatch job for
// this fd is in flight on an executor thread: picoev deregisters the fd from
// its loop but LEAVES THE SOCKET OPEN — the executor performs the final
// cx_close_socket_fd when the job completes. Keeping the fd number allocated
// until then is what makes a late response write unable to land on a recycled
// fd (the same reuse race the SSE held-set closes for pushes).
type CxDeferCloseFn = fn (int) bool

__global (
	cx_held_fds             [max_fds]u8
	cx_sse_on_close         [cx_sse_close_cap]CxSseCloseFn
	cx_sse_on_close_n       int
	cx_dispatch_defer_close CxDeferCloseFn
)

fn C.atomic_load_byte(voidptr) u8
fn C.atomic_store_byte(voidptr, u8)

// The held set is per-fd byte ATOMICS, not a lock-guarded bool array: the
// marks are set/cleared on every dispatched request (#275) as well as per SSE
// stream, from reactors and executor threads alike — and the original
// VALUE-typed sync.Mutex global was a zeroed (non-functional on Darwin)
// pthread mutex anyway. Single-flag reads/writes have no compound invariant
// across fds; seq_cst byte atomics give the ordering the close path needs.

// cx_hold_fd marks `fd` as held open: exempt from the idle timeout, owned by
// the cx layer (an SSE stream, or an in-flight dispatch job) until released.
pub fn cx_hold_fd(fd int) {
	if fd < 0 || fd >= max_fds {
		return
	}
	C.atomic_store_byte(&cx_held_fds[fd], 1)
}

// cx_release_fd clears the held mark for `fd`.
pub fn cx_release_fd(fd int) {
	if fd < 0 || fd >= max_fds {
		return
	}
	C.atomic_store_byte(&cx_held_fds[fd], 0)
}

// cx_is_held reports whether `fd` is currently held open.
pub fn cx_is_held(fd int) bool {
	if fd < 0 || fd >= max_fds {
		return false
	}
	return C.atomic_load_byte(&cx_held_fds[fd]) != 0
}

// cx_set_sse_on_close registers a cx callback invoked (with the fd) just
// before a held SSE connection is closed by picoev, so the cx layer can drop it
// from its subscriber set synchronously and avoid pushing to a reused fd.
// APPEND semantics (#873): every SSE registry in the process gets notified;
// re-registering the same fn pointer is a no-op. Registration happens at
// serve setup (single-threaded per listener boot), before any close can fire.
pub fn cx_set_sse_on_close(cb CxSseCloseFn) {
	for i in 0 .. cx_sse_on_close_n {
		if cx_sse_on_close[i] == cb {
			return
		}
	}
	if cx_sse_on_close_n < cx_sse_close_cap {
		cx_sse_on_close[cx_sse_on_close_n] = cb
		cx_sse_on_close_n++
	}
}

// cx_notify_sse_close runs every registered SSE close hook for `fd` — the
// one purge point every socket-close path must pass through BEFORE the fd
// number can be recycled (#873). Idempotent: a registry without the fd
// drops nothing.
pub fn cx_notify_sse_close(fd int) {
	for i in 0 .. cx_sse_on_close_n {
		cx_sse_on_close[i](fd)
	}
}

// cx_set_dispatch_defer_close registers the #275 in-flight-dispatch probe —
// see CxDeferCloseFn.
pub fn cx_set_dispatch_defer_close(cb CxDeferCloseFn) {
	cx_dispatch_defer_close = cb
}

// cx_close_socket_fd is the executor-side final close for a deferred-close fd
// (already deregistered from every loop by close_conn).
pub fn cx_close_socket_fd(fd int) {
	close_socket(fd)
}

// cx patch — shared-listener multi-reactor support.
//
// macOS SO_REUSEPORT does NOT load-balance connections across separately
// bound sockets (only Linux does), so the per-worker-bind model pins all
// traffic to one core on macOS. The portable alternative is the classic
// shared-listener model: bind ONE socket, then run N picoev event loops
// (one per core, each on its own thread) that all watch that SAME listen
// fd. When a connection arrives, the kernel hands the accept() to one of
// the waiting worker loops; over many connections the load spreads across
// all workers — true multicore, no dependency on REUSEPORT semantics.
//
// listen_socket() binds the shared socket; new_with_listen_fd() builds a
// worker bound to it. Everything downstream (accept_callback, raw_callback,
// serve) is picoev's existing machinery.

// listen_socket binds a listening socket per `config` (host/port/family)
// and returns its raw fd, to be shared across new_with_listen_fd workers.
pub fn listen_socket(config Config) !int {
	return listen(config)
}

// new_with_listen_fd creates a Picoev worker that SHARES an existing
// listening socket (from listen_socket) instead of binding its own.
// Identical to new() except the bind step is skipped and the provided
// `listen_fd` is registered with the standard accept_callback. Run N of
// these, each on its own thread via serve(), for a multi-reactor server.
pub fn new_with_listen_fd(config Config, listen_fd int) !&Picoev {
	// Same SIGPIPE immunity as new() — this is the constructor the cx serve
	// path ACTUALLY uses (spawn_shared_reactors), so the process-wide ignore
	// must live here too. It also covers CLIENT-side writes with no
	// per-socket guard: mbedtls opens its own raw C socket (no SO_NOSIGPIPE,
	// no MSG_NOSIGNAL), so a TLS fetch whose peer reset the connection —
	// e.g. the weather fetch against a keep-alive server — killed the whole
	// process silently despite the server-side fd guards.
	$if !windows {
		os.signal_ignore(.pipe)
	}
	mut pv := &Picoev{
		num_loops:      1
		cb:             config.cb
		error_callback: config.err_cb
		raw_callback:   config.raw_cb
		user_data:      config.user_data
		timeout_secs:   config.timeout_secs
		max_headers:    config.max_headers
		max_read:       config.max_read
		max_body:       config.max_body
		max_write:      config.max_write
		tls:            config.tls
	}
	pv.t = new_fd_table()
	$if linux || termux {
		pv.loop = create_epoll_loop(0) or { panic(err) }
	} $else $if freebsd || macos || openbsd {
		pv.loop = create_kqueue_loop(0) or { panic(err) }
	} $else {
		pv.loop = create_select_loop(0) or { panic(err) }
	}
	if pv.loop == unsafe { nil } {
		elog('Failed to create loop')
		return unsafe { nil }
	}
	pv.init()
	pv.add(listen_fd, picoev_read, 0, accept_callback)
	return pv
}

// ── cx patch — the accept token (cx-platform-net#25) ─────────────────────
//
// The shared-listener model above had every reactor watch the ONE listening
// descriptor, level-triggered: each arriving connection woke ALL N reactors,
// one accept() won and N-1 returned EAGAIN. A TLS listener defaults to one
// reactor per core up to 16 (cx-platform-net#20), so a connection cost ~16
// wake-ups: ~310 us of kernel time per TLS handshake on box-2, against 50-60 us
// with 1-4 reactors, for the same throughput.
//
// The token: the listening descriptor is ENABLED in exactly one member's
// event queue (the holder) and disabled in the others. The holder's accept
// passes the token on, to the next member that is waiting in its poll (idle),
// else to the next in turn: it enables the descriptor in that member's queue,
// then disables it in its own, under the group's lock, so two passes never
// interleave and exactly the holder is enabled after each. A connection
// therefore wakes one reactor, and successive connections still spread over
// all of them (a burst's handshakes run on every core, net#20). A member that
// just lost the token can still wake on an event queued before its disable:
// its accept finds EAGAIN or takes the connection, either is harmless, and
// only the holder passes. A token must never sit with a busy reactor while
// the backlog grows (net#20's burst: each RSA handshake step holds a reactor
// ~12 ms, and an unaccepted backlog overflows the listen queue): a holder
// about to run a TLS handshake step passes the token first, and when a pass
// finds no idle member — every reactor is busy, a burst — the group opens
// to the herd (every member watches, as before #25) until an accept finds
// the backlog empty while another member idles, which closes it again. The
// herd also opens when a poll reports more than one connection waiting
// (note_backlog): the hand-off accepts one connection per wake-up, and a
// burst of a thousand fills the 128-deep listen queue faster than that. A busy box pays the herd only
// while it is saturated; a calm one pays one wake-up per connection.
// Where the loop has no per-queue enable (the epoll
// and select loops today), or CX_HTTP_ACCEPT=shared, there is no group and
// every reactor watches the descriptor as before.
const cx_accept_group_cap = 1024

@[heap]
pub struct CxAcceptGroup {
mut:
	mu        &sync.Mutex = unsafe { nil }
	listen_fd int
	n         int
	holder    u32 // the member whose queue has the listening descriptor enabled (atomic; written under mu)
	herd      u8  // 1: every member watches the descriptor (a burst found no idle member; atomic, written under mu)
	turn      bool // CX_HTTP_ACCEPT=turn: the token goes to the next idle member in turn, not the lowest idle one
	loops     [cx_accept_group_cap]int // each member's event-queue descriptor
	idle      [cx_accept_group_cap]u8  // 1 while the member waits in its poll (atomic)
	// inbox mode (the default; CX_HTTP_ACCEPT=token/turn is the token): member 0 is the one acceptor; each
	// accepted connection goes to a member's inbox, and a byte on the member's
	// wake pipe wakes it (one byte per empty -> non-empty, under mu)
	inbox  bool
	rr     int                        // the next member in turn when none is idle (under mu)
	inq    [cx_accept_group_cap][]int // accepted descriptors waiting for their member (under mu)
	woken  [cx_accept_group_cap]u8    // 1: a wake byte is in flight to the member (under mu)
	wake_w [cx_accept_group_cap]int   // each member's wake pipe, write end
	wake_r [cx_accept_group_cap]int   // each member's wake pipe, read end
	ready  [cx_accept_group_cap]u8    // 1 once the member has its wake pipe (under mu): a burst can arrive before the last member exists
	batch_k    int                      // CX_HTTP_INBOX_BATCH=K: one idle member takes up to K connections of a wake-up's batch (1: each to the next idle member; 0: no cap)
	batch_auto bool                     // no CX_HTTP_INBOX_BATCH (or =auto): K follows what a handshake step costs (batch_limit)
	step_ns    u64                      // a moving average of one TLS handshake step on the members, ns (atomic; note_step)
	shake_d    int                      // CX_HTTP_SHAKE_DEPTH=D: the shake depth fixed (0: it follows the step, shake_depth)
	got        [cx_accept_group_cap]int // connections handed to each member in the current batch (the acceptor only)
	// the connections each member holds (inbox mode; atomic): counted up when
	// the acceptor hands a connection on (pick_locked, the acceptor's own
	// included), down when the member's loop lets the descriptor go
	// (Picoev.delete) or fails to adopt it (cx-private#1869, live_spread)
	live [cx_accept_group_cap]u64
	// the TLS connections among them not yet answered once — in their handshake
	// or past it with their first request not yet answered — or answered for
	// the last time (Connection: close) and waiting for the client's FIN
	// (atomic; counted up with live when the listener is TLS, down when a
	// request is answered on a connection kept open or the connection goes;
	// cx-platform-net#29 levers 7 + 8, held_of)
	shaking [cx_accept_group_cap]u64
}

__global (
	cx_accept_empty u64 // accept() calls on a listening descriptor that found no connection
)

// cx_note_accept_empty counts an accept() that found no connection (EAGAIN):
// on a shared listener, a reactor woken for a connection another one took.
fn cx_note_accept_empty() {
	stdatomic.add_u64(&cx_accept_empty, 1)
}

// cx_accept_empty_count answers how many accept() calls on a listening
// descriptor have found no connection in this process (cx-platform-net#25).
pub fn cx_accept_empty_count() u64 {
	return stdatomic.load_u64(&cx_accept_empty)
}

// new_accept_group answers the accept-token group for `n` reactors sharing
// `listen_fd`: nil when there is nothing to share (n < 2), more members than
// the cap, a loop without a per-queue enable, or CX_HTTP_ACCEPT=shared.
pub fn new_accept_group(listen_fd int, n int) &CxAcceptGroup {
	if n < 2 || n > cx_accept_group_cap || !cx_loop_listen_supported()
		|| os.getenv('CX_HTTP_ACCEPT').trim_space().to_lower() == 'shared' {
		return unsafe { nil }
	}
	mode := os.getenv('CX_HTTP_ACCEPT').trim_space().to_lower()
	batch := os.getenv('CX_HTTP_INBOX_BATCH').trim_space().to_lower()
	return &CxAcceptGroup{
		mu:         sync.new_mutex()
		listen_fd:  listen_fd
		n:          n
		turn:       mode == 'turn'
		inbox:      mode !in ['token', 'turn']
		batch_k:    if batch in ['', 'auto'] { 1 } else { batch.int() }
		batch_auto: batch in ['', 'auto']
		shake_d:    os.getenv('CX_HTTP_SHAKE_DEPTH').trim_space().int()
	}
}

// new_with_listen_fd_in is new_with_listen_fd as member `member` of the
// accept-token group `g` (nil: exactly new_with_listen_fd). It runs on the
// spawning thread before the member's serve(): the listening descriptor is
// registered in the member's queue now, and stays enabled only in member 0,
// the first holder.
pub fn new_with_listen_fd_in(config Config, listen_fd int, g &CxAcceptGroup, member int) !&Picoev {
	mut pv := new_with_listen_fd(config, listen_fd)!
	if isnil(g) {
		return pv
	}
	if member < 0 || member >= g.n {
		return error('picoev: accept-token member ${member} outside its group of ${g.n}')
	}
	qfd := pv.cx_loop_register_now()
	if member != 0 && !cx_loop_listen_set(qfd, listen_fd, false) {
		return error('picoev: could not disable the listening descriptor in reactor ${member}\'s queue')
	}
	mut gm := unsafe { g }
	gm.loops[member] = qfd
	if gm.inbox {
		mut fds := [2]int{}
		if C.pipe(&fds[0]) != 0 {
			return error('picoev: could not make reactor ${member}\'s wake pipe')
		}
		C.fcntl(fds[0], C.F_SETFL, C.O_NONBLOCK)
		C.fcntl(fds[1], C.F_SETFL, C.O_NONBLOCK)
		gm.wake_r[member] = fds[0]
		gm.wake_w[member] = fds[1]
		if pv.add(fds[0], picoev_read, 0, inbox_callback) != 0 {
			return error('picoev: could not watch reactor ${member}\'s wake pipe')
		}
		gm.mu.lock()
		gm.ready[member] = 1
		gm.mu.unlock()
	}
	pv.accept_group = gm
	pv.accept_member = member
	return pv
}

// ── the lone reactor's accept (cx-platform-net#26) ───────────────────────
//
// A listener with ONE reactor accepted one connection per wake-up, then went
// back to its poll, where every connection's TLS handshake step and request
// waited in the same batch: a burst of 1,000 connections (net#20's shape)
// drained the listen queue at one connection per loop turn, and the last
// connections waited ~0.7 s for their accept (p99 703 ms; 10.5k req/s against
// Python's 32k, whose asyncio accept loop takes up to its backlog per
// wake-up). With no other reactor to share the backlog with, the lone reactor
// accepts until EAGAIN (at most cx_inbox_batch per wake-up, so a flood still
// yields to the connections it already has).

// cx_accept_alone marks this reactor as the listening descriptor's only
// watcher (the cx layer's one-reactor listener): its accepts drain the backlog.
pub fn (mut pv Picoev) cx_accept_alone() {
	pv.accept_alone = true
}

__global (
	cx_accept_lone_wakes u64 // wake-ups of a lone reactor's accept that took at least one connection
)

// cx_accept_lone_wake_count answers how many of a lone reactor's accept
// wake-ups took a connection (cx-platform-net#26: a burst drains in a few).
pub fn cx_accept_lone_wake_count() u64 {
	return stdatomic.load_u64(&cx_accept_lone_wakes)
}

fn (mut pv Picoev) accept_backlog(listen_fd int) {
	for k in 0 .. cx_inbox_batch {
		fd := accept(listen_fd)
		if fd == -1 {
			if k == 0 && fatal_socket_error(fd) == false {
				cx_note_accept_empty()
			} else if k == 0 {
				elog('Error during accept')
			}
			return
		}
		if k == 0 {
			stdatomic.add_u64(&cx_accept_lone_wakes, 1)
		}
		if fd >= max_fds {
			elog('Error during accept, accepted_fd >= max_fd')
			close_socket(fd)
			continue
		}
		pv.adopt_accepted(fd, listen_fd)
	}
}

// ── the inbox (cx-platform-net#25, the default accept model) ──────────────
//
// The token above still woke every member in a burst (the herd opens at a
// half-full listen queue) and paid two queue changes per hand-off; at the
// default 16 reactors the v#39 wave read 110 us of kernel time per handshake
// against 65 at 4 reactors and python's 60 with 4 workers. In inbox mode the
// listening descriptor stays with member 0, the acceptor: one wake-up drains
// the backlog (accept until EAGAIN, at most cx_inbox_batch), so the listen
// queue empties at accept speed and no herd ever opens. Each connection goes
// to the lowest member waiting in its poll (the load stays on as few reactors
// as it needs); when none waits, to the members in turn (a saturated box
// spreads its handshakes over every core; from 8 members on, every core but the
// acceptor's, which keeps draining the backlog). A
// connection for another member goes into that member's inbox, and one byte on
// its wake pipe wakes it when the inbox was empty; the member adopts the
// descriptor itself (socket options, its own TLS context, its own loop).
const cx_inbox_batch = 64

// The inbox is the default accept model (cx-platform-net#25); CX_HTTP_ACCEPT=token
// (or =turn) keeps the token above and CX_HTTP_ACCEPT=shared the herd.
//
// How many connections of one wake-up's batch an idle member takes (K) follows
// what a TLS handshake step costs on this listener. Each connection handed to
// a member that already has some costs one wake-up and one sleep less than
// waking another member, and adds its handshake step to the queue the others
// in the batch wait behind. With an ECDSA certificate a step is tens of
// microseconds: eight on one member wait well under a millisecond and save
// seven wake-ups (the v#39 reconnect wave at the default 16 reactors, x3: 70 us
// of kernel time per handshake at K = 1, 50 at K = 4, 45 at K = 8, python's 4
// workers 55). With RSA 4096 a step is about 12 ms: four on one member put 36 ms
// in front of the fourth, and net#20's 1,000-connection burst read a 478 ms p99
// against 37 at K = 1. So K is the pack budget over the measured step, between
// 1 and cx_inbox_batch_auto_max, and 1 until a step has been measured.
// CX_HTTP_INBOX_BATCH=K fixes it.
const cx_inbox_pack_budget_ns = u64(1_000_000)
const cx_inbox_batch_auto_max = 8

// note_step records one TLS handshake step's duration on a member (any thread;
// a lost update between two members only skips one sample).
@[inline]
fn (mut g CxAcceptGroup) note_step(ns u64) {
	if !g.inbox {
		return
	}
	old := stdatomic.load_u64(&g.step_ns)
	stdatomic.store_u64(&g.step_ns, if old == 0 { ns } else { old - old / 8 + ns / 8 })
}

// batch_limit answers K, the connections of one batch an idle member takes.
fn (g &CxAcceptGroup) batch_limit() int {
	if !g.batch_auto {
		return g.batch_k
	}
	step := stdatomic.load_u64(&g.step_ns)
	if step == 0 {
		return 1
	}
	k := cx_inbox_pack_budget_ns / step
	if k < 1 {
		return 1
	}
	if k > u64(cx_inbox_batch_auto_max) {
		return cx_inbox_batch_auto_max
	}
	return int(k)
}

// cx-platform-net#29 lever 12: how many TLS handshakes a member already running
// handshakes takes before an idle member is woken for the next one (the shake
// depth). A 1,000-client wave dealt to every idle member woke all 15 serving
// members of the default 16, and each slept and woke between nearly every
// handshake step: wave kernel time 64.4 us per handshake on 16 reactors, 55.3
// on 8, 32.4 on 4, Python's 57.2 (box-2-n29prof16/17). The depth is the shake
// budget over the measured step, between 1 and cx_inbox_shake_slack: with an
// ECDSA certificate (a step of tens of microseconds) a wave stacks on a few
// members; with RSA 4096 (a step of ~12 ms) it is 1 and a burst still spreads
// (net#20). 1 until a step has been measured; CX_HTTP_SHAKE_DEPTH=D fixes it.
const cx_inbox_shake_budget_ns = u64(16_000_000)

// shake_depth answers the handshakes a member already handshaking may hold
// before an idle member is woken instead.
pub fn (g &CxAcceptGroup) shake_depth() int {
	if g.shake_d > 0 {
		return g.shake_d
	}
	step := stdatomic.load_u64(&g.step_ns)
	if step == 0 {
		return 1
	}
	d := cx_inbox_shake_budget_ns / step
	if d < 1 {
		return 1
	}
	if d > cx_inbox_shake_slack {
		return int(cx_inbox_shake_slack)
	}
	return int(d)
}

const cx_inbox_acceptor_rest_n = 8

// cx-private#1869 (p99 at 128 connections): how many connections more than the
// emptiest serving member a member may hold and still take the next one. The
// pick below took the LOWEST idle member, and a member that has adopted its
// connection is idle again at its next poll — so connections arriving one after
// another (wrk opening -c128) all went to member 1 and stayed for their whole
// life: the http-json-echo row at 128 connections ran on one reactor of four
// (8 s of wrk -t4 -c128: 4.7 s of CPU on it against 1.7, 1.1 and 0.6) and its
// p99 read 2.54 ms against Python's 1.60. Within the slack the lowest idle
// member still wins, so a light load stays on as few reactors as it needs
// (net#25's kernel half: a 2-core load spread over 16 reactors paid a sleep and
// a wake-up per event); past it the connection goes to a member nearer the
// emptiest, and no member ever holds more than slack + 1 over another.
const cx_inbox_spread_slack = u64(3)

// cx-platform-net#29: how many connections of any kind (handshakes in flight
// included) more than the emptiest serving member a member may hold and still
// take the next one — a 1,000-client wave is on at least four members.
const cx_inbox_shake_slack = u64(256)

// serves_locked: member `c` takes connections from acceptor `m` — the acceptor
// itself only in a group too small to rest it, the others once their wake pipe
// exists.
@[inline]
fn (g &CxAcceptGroup) serves_locked(c int, m int, rest bool) bool {
	if c == m {
		return !rest
	}
	return g.ready[c] == 1
}

// pick_locked answers the member that takes the next connection (under mu) and
// counts the connection as that member's (live_spread) — as still in its
// handshake too when the listener is TLS (`tls`).
fn (mut g CxAcceptGroup) pick_locked(m int, k int, tls bool) int {
	t := g.pick_member_locked(m, k, tls)
	stdatomic.add_u64(&g.live[t], 1)
	if tls {
		stdatomic.add_u64(&g.shaking[t], 1)
	}
	return t
}

// held_of answers the connections member `c` holds that have been answered at
// least once: what the spread's slack bounds. Lever 7: a TLS client asks as
// soon as its handshake is done, so a wave of short TLS connections (one
// request, Connection: close) spent most of its life between the handshake and
// the answer; counted as held from the handshake's end, the wave was still
// dealt over every idle member (herd sys 55.1 us per handshake against
// Python's 38.3, box-p-rc11y). cx-platform-net#29: a connection still in its TLS
// handshake is work its member is doing now, which the idle signal already
// sees (a busy member takes nothing while an idle one can); bounding it too
// dealt a 1,000-client handshake wave over every member however few were busy,
// and each slept and woke between nearly every event — 237.9 us of server CPU
// per handshake on box-p at 16 reactors against 172-185 on 4 and Python's 214.4
// (box-p-rc02v, box-p-n29slw). The member a busy group falls back on is still the
// one with the fewest connections of any kind (pick_member_locked).
@[inline]
fn (g &CxAcceptGroup) held_of(c int) u64 {
	l := stdatomic.load_u64(&g.live[c])
	h := stdatomic.load_u64(&g.shaking[c])
	return if h >= l { u64(0) } else { l - h }
}

// shake_done uncounts one handshaking connection of member `m` (its handshake
// is done, or it went before it was).
@[inline]
fn (mut g CxAcceptGroup) shake_done(m int) {
	if m >= 0 && m < g.n && stdatomic.load_u64(&g.shaking[m]) > 0 {
		stdatomic.sub_u64(&g.shaking[m], 1)
	}
}

fn (mut g CxAcceptGroup) pick_member_locked(m int, k int, tls bool) int {
	// In a group of cx_inbox_acceptor_rest_n or more the acceptor sits out while
	// another member is ready — an acceptor that runs a handshake step (an RSA
	// 4096 signature is ~12 ms) is not draining the listen queue, and net#20's
	// burst at the default 16 reactors read a 69 ms p99 with the acceptor taking
	// its turn against 11 without (x5) — at the cost of at most an eighth of the
	// serving width; a smaller group cannot spare a member, and the acceptor
	// serves its turn
	rest := g.n >= cx_inbox_acceptor_rest_n
	mut emptiest := -1
	mut least := u64(0)
	mut least_held := u64(0)
	for c in 0 .. g.n {
		if !g.serves_locked(c, m, rest) {
			continue
		}
		l := stdatomic.load_u64(&g.live[c])
		h := g.held_of(c)
		if emptiest < 0 || h < least_held {
			least_held = h
		}
		if emptiest < 0 || l < least {
			emptiest = c
			least = l
		}
	}
	if emptiest < 0 {
		return m
	}
	bound := least_held + cx_inbox_spread_slack + 1
	// connections still in their handshakes count against a member only past
	// cx_inbox_shake_slack: an idle member keeps up with what it was dealt, but
	// clients that connect and then wait to start (a pool) must not all land
	// on one member and handshake there in a row
	bound_all := least + cx_inbox_shake_slack + 1
	// lever 12 (cx-platform-net#29): a TLS handshake goes first to the lowest
	// serving member already running handshakes, up to the shake depth — it is
	// awake for them anyway, and waking an idle member for each connection of a
	// burst made every member sleep and wake between nearly every step. An idle
	// member is woken only past the depth (shake_depth: 1 with a slow step, so an
	// RSA burst still spreads, net#20).
	if tls {
		depth := u64(g.shake_depth())
		if depth > 1 {
			for c in 0 .. g.n {
				if !g.serves_locked(c, m, rest) {
					continue
				}
				h := stdatomic.load_u64(&g.shaking[c])
				if h > 0 && h < depth && g.held_of(c) < bound
					&& stdatomic.load_u64(&g.live[c]) < bound_all {
					return c
				}
			}
		}
	}
	for c in 0 .. g.n {
		if c != m && C.atomic_load_byte(&g.idle[c]) == 1 && g.ready[c] == 1
			&& g.held_of(c) < bound && stdatomic.load_u64(&g.live[c]) < bound_all {
			// handed work, it is no longer idle: the rest of a batch goes on to
			// the next idle member (it marks itself idle again at its next poll)
			// — after K of them with CX_HTTP_INBOX_BATCH=K (net#25: a batch kept on
			// fewer members pays fewer wake-ups and sleeps per handshake)
			g.got[c]++
			if k > 0 && g.got[c] >= k {
				C.atomic_store_byte(&g.idle[c], 0)
			}
			return c
		}
	}
	// no idle member within the bound: the acceptor keeps it while it is within
	// the bound and serves, else the emptiest serving member (busy members read
	// their inbox at their next poll)
	if !rest && g.held_of(m) < bound && stdatomic.load_u64(&g.live[m]) < bound_all {
		return m
	}
	return emptiest
}

// live_spread answers the connections each member of `g` holds (inbox mode):
// what pick_locked balances (cx-private#1869).
pub fn (g &CxAcceptGroup) live_spread() []u64 {
	mut out := []u64{cap: g.n}
	for c in 0 .. g.n {
		out << stdatomic.load_u64(&g.live[c])
	}
	return out
}

// live_drop uncounts one connection of member `m` (its loop let it go, or it
// could not adopt it).
@[inline]
fn (mut g CxAcceptGroup) live_drop(m int) {
	if m >= 0 && m < g.n && stdatomic.load_u64(&g.live[m]) > 0 {
		stdatomic.sub_u64(&g.live[m], 1)
	}
}

// accept_into_inboxes runs on the acceptor when its poll reports the listening
// descriptor readable: it drains the backlog and hands each connection on.
fn (mut g CxAcceptGroup) accept_into_inboxes(mut pv Picoev, listen_fd int) {
	for i in 0 .. g.n {
		g.got[i] = 0
	}
	mut own := []int{}
	mut wake := []int{}
	limit := g.batch_limit()
	mut k := 0
	for k < cx_inbox_batch {
		fd := accept(listen_fd)
		if fd == -1 {
			if k == 0 && fatal_socket_error(fd) == false {
				cx_note_accept_empty()
			}
			break
		}
		k++
		if fd >= max_fds {
			elog('Error during accept, accepted_fd >= max_fd')
			close_socket(fd)
			continue
		}
		g.mu.lock()
		t := g.pick_locked(pv.accept_member, limit, !isnil(pv.tls))
		if t == pv.accept_member {
			g.mu.unlock()
			own << fd
			continue
		}
		g.inq[t] << fd
		if g.woken[t] == 0 {
			g.woken[t] = 1
			wake << t
		}
		g.mu.unlock()
	}
	for t in wake {
		b := u8(1)
		C.write(g.wake_w[t], &b, 1)
	}
	for fd in own {
		pv.adopt_accepted(fd, listen_fd)
	}
}

// inbox_callback runs on a member when its wake pipe is readable: it adopts
// every connection waiting in its inbox.
fn inbox_callback(fd int, _events int, cb_arg voidptr) {
	mut pv := unsafe { &Picoev(cb_arg) }
	mut g := pv.accept_group
	mut buf := [64]u8{}
	for C.read(fd, &buf[0], 64) == 64 {
	}
	g.mu.lock()
	got := g.inq[pv.accept_member]
	g.inq[pv.accept_member] = []int{}
	g.woken[pv.accept_member] = 0
	g.mu.unlock()
	for cfd in got {
		pv.adopt_accepted(cfd, g.listen_fd)
	}
}

// set_idle marks member `m` as waiting in its poll (or not).
@[inline]
fn (mut g CxAcceptGroup) set_idle(m int, on bool) {
	C.atomic_store_byte(&g.idle[m], if on { u8(1) } else { u8(0) })
}

// move_locked moves the token from `from` to `to` (under mu): enable in the
// new holder's queue first, then disable in the old one, so the descriptor is
// never watched by nobody.
fn (mut g CxAcceptGroup) move_locked(from int, to int) {
	if cx_loop_listen_set(g.loops[to], g.listen_fd, true) {
		cx_loop_listen_set(g.loops[from], g.listen_fd, false)
		C.atomic_store_u32(&g.holder, u32(to))
	}
}

// idle_other_locked answers a member other than `m` waiting in its poll; -1
// when none is. It answers the LOWEST-numbered idle member (net#25, the kernel
// half): handing the token round the whole group in turn spread a 2-core load
// (the v#39 wave) over all 16 reactors, so each one slept in kevent between
// nearly every event and every event paid a sleep and a wake-up. The lowest
// idle member keeps the load on as few reactors as it needs: a busy reactor
// is not idle, so the token moves up exactly as far as the load reaches, and
// a saturated group still opens to the herd. CX_HTTP_ACCEPT=turn restores the
// in-turn pick (scanning from m+1).
fn (g &CxAcceptGroup) idle_other_locked(m int) int {
	if !g.turn {
		for c in 0 .. g.n {
			if c != m && C.atomic_load_byte(&g.idle[c]) == 1 {
				return c
			}
		}
		return -1
	}
	for i := 1; i < g.n; i++ {
		c := (m + i) % g.n
		if C.atomic_load_byte(&g.idle[c]) == 1 {
			return c
		}
	}
	return -1
}

// pass_locked runs on the holder `m` (under mu): the token goes to an idle
// member; with none idle every reactor is busy (a burst), and the group
// opens to the herd — every member watches the descriptor until an accept
// finds the backlog empty (after_accept).
fn (mut g CxAcceptGroup) pass_locked(m int) {
	c := g.idle_other_locked(m)
	if c >= 0 {
		g.move_locked(m, c)
		return
	}
	for i in 0 .. g.n {
		if i != m {
			cx_loop_listen_set(g.loops[i], g.listen_fd, true)
		}
	}
	C.atomic_store_byte(&g.herd, 1)
}

// note_backlog runs on member `m` when its poll reports the listening
// descriptor readable with `pending` connections waiting (kqueue's data): a
// half of the listen queue waiting is a burst the token's one-at-a-time
// hand-off cannot keep up with (the queue overflows, SYNs are dropped and
// retried a second later), so the group opens to the herd until the backlog
// drains. A shallower backlog drains through the hand-off at one wake-up
// per connection (the v#39 reconnect wave stays there).
const cx_accept_herd_backlog = 64
@[inline]
fn (mut g CxAcceptGroup) note_backlog(m int, pending i64) {
	if g.inbox {
		return
	}
	if pending < cx_accept_herd_backlog || C.atomic_load_byte(&g.herd) == 1 {
		return
	}
	g.mu.lock()
	if g.herd == 0 {
		for i in 0 .. g.n {
			cx_loop_listen_set(g.loops[i], g.listen_fd, true)
		}
		C.atomic_store_byte(&g.herd, 1)
	}
	g.mu.unlock()
}

// before_long runs on member `m` before a TLS handshake step (a private-key
// operation: milliseconds of CPU): a holder passes the token on first.
@[inline]
fn (mut g CxAcceptGroup) before_long(m int) {
	if g.inbox {
		return
	}
	if C.atomic_load_byte(&g.herd) == 1 || int(C.atomic_load_u32(&g.holder)) != m {
		return
	}
	g.mu.lock()
	if g.herd == 0 && int(C.atomic_load_u32(&g.holder)) == m {
		g.pass_locked(m)
	}
	g.mu.unlock()
}

// after_accept runs on member `m` after its accept() on the listening
// descriptor; `took` says it took a connection. In token mode the holder
// that took one passes the token on. In herd mode an accept that found the
// backlog empty while another member idles closes the herd: `m` keeps the
// token, the others stop watching.
fn (mut g CxAcceptGroup) after_accept(m int, took bool) {
	if C.atomic_load_byte(&g.herd) == 1 {
		if took {
			return
		}
		g.mu.lock()
		// close only when the box is no longer saturated: a member besides
		// `m` waits in its poll (in a saturated herd most accepts lose the
		// race and find nothing, yet the backlog is still arriving)
		if g.herd == 1 && g.idle_other_locked(m) >= 0 {
			for i in 0 .. g.n {
				if i != m {
					cx_loop_listen_set(g.loops[i], g.listen_fd, false)
				}
			}
			C.atomic_store_u32(&g.holder, u32(m))
			C.atomic_store_byte(&g.herd, 0)
		}
		g.mu.unlock()
		return
	}
	if !took {
		return
	}
	g.mu.lock()
	if g.herd == 0 && int(C.atomic_load_u32(&g.holder)) == m {
		g.pass_locked(m)
	}
	g.mu.unlock()
}

// ── cx patch — TLS on the reactors (cx-platform-net#17, CX_TLS_REACTOR) ─────
//
// A listener whose Config carries `tls` (an opaque server context the cx layer
// built) terminates TLS on the reactor itself: accept attaches an ssl context
// to the descriptor, the read event drives the handshake as a connection state
// and then reads DECRYPTED bytes into the same request buffer the cleartext
// path parses. picoev holds no TLS code — the cx layer installs these hooks
// (cxnet tls_reactor), so a build without TLS never links it. cx_tls_fd is the
// per-descriptor state: 0 cleartext, 1 handshaking, 2 established.
pub struct CxTlsHooks {
pub:
	// attach builds the descriptor's ssl context against server context `srv`
	attach fn (srv voidptr, fd int) bool = unsafe { nil }
	// handshake runs one step: 0 done, 1 wants readable, 2 wants writable,
	// 3 the context is busy (try on the next event), < 0 failed
	handshake fn (fd int) int = unsafe { nil }
	// read answers > 0 bytes, 0 the peer closed, -1 with errno set
	// (EAGAIN: nothing now; anything else: fatal)
	read fn (fd int, buf &u8, len int) int = unsafe { nil }
	// buffered answers the bytes the read path holds that the socket will not
	// announce again (a record read ahead behind the one answered); nil: none
	// (cx-platform-net#29)
	buffered fn (fd int) int = unsafe { nil }
	// detach frees the descriptor's ssl context (never closes the descriptor)
	detach fn (fd int) = unsafe { nil }
	// h2 answers whether the finished handshake negotiated ALPN "h2"
	// (cx-platform-xap#20 slice B); nil: never
	h2 fn (fd int) bool = unsafe { nil }
	// handoff takes an h2 descriptor OFF the reactor: the cx layer serves it
	// on its own h2 thread over the same ssl context, and releases it with
	// cx_tls_release_handed_off before it closes the descriptor
	handoff fn (fd int, user_data voidptr) = unsafe { nil }
}

__global (
	cx_tls_hooks CxTlsHooks
	cx_tls_fd    [max_fds]u8
)

// cx_set_tls_hooks installs the TLS hooks (once, before any TLS listener).
pub fn cx_set_tls_hooks(h CxTlsHooks) {
	cx_tls_hooks = h
}

// cx_fd_tls_state answers the descriptor's TLS state (0 cleartext, 1
// handshaking, 2 established on the reactor, 3 handed off to an h2 thread).
@[inline]
pub fn cx_fd_tls_state(fd int) u8 {
	if fd < 0 || fd >= max_fds {
		return 0
	}
	return C.atomic_load_byte(&cx_tls_fd[fd])
}

// cx_tls_detach_fd frees a TLS descriptor's context before its close.
fn cx_tls_detach_fd(fd int) {
	if fd < 0 || fd >= max_fds {
		return
	}
	if C.atomic_load_byte(&cx_tls_fd[fd]) != 0 {
		C.atomic_store_byte(&cx_tls_fd[fd], 0)
		if !isnil(cx_tls_hooks.detach) {
			cx_tls_hooks.detach(fd)
		}
	}
}

// cx_tls_release_handed_off frees a handed-off descriptor's ssl context; the
// h2 thread that owned it calls it, then closes the descriptor.
pub fn cx_tls_release_handed_off(fd int) {
	cx_tls_detach_fd(fd)
}

// tls_attach_accepted attaches a fresh accepted descriptor to the listener's
// TLS server context; false: refuse the connection.
fn (mut pv Picoev) tls_attach_accepted(fd int) bool {
	if isnil(cx_tls_hooks.attach) || !cx_tls_hooks.attach(pv.tls, fd) {
		return false
	}
	C.atomic_store_byte(&cx_tls_fd[fd], 1)
	return true
}

// tls_step_handshake drives a handshaking descriptor on any event. true: the
// handshake is done and the event goes on to the read path; false: the event
// is consumed (waiting, or the connection was closed).
fn (mut pv Picoev) tls_step_handshake(fd int) bool {
	r := cx_tls_hooks.handshake(fd)
	if r == 0 {
		if !isnil(cx_tls_hooks.h2) && !isnil(cx_tls_hooks.handoff) && cx_tls_hooks.h2(fd) {
			// ALPN h2 (cx-platform-xap#20 slice B): HTTP/2 frames are served
			// on their own thread over this ssl context; the reactor lets go
			// of the descriptor (no events, no timeout, no buffers) without
			// closing it
			C.atomic_store_byte(&cx_tls_fd[fd], 3)
			if pv.delete(fd) != 0 {
				elog('Error during del (h2 handoff)')
			}
			pv.release_request_buffer(fd)
			cx_tls_hooks.handoff(fd, pv.user_data)
			return false
		}
		C.atomic_store_byte(&cx_tls_fd[fd], 2)
		pv.update_events(fd, picoev_read)
		// the connection stays counted as fresh (CxAcceptGroup.shaking) until
		// its first request is answered (cx-platform-net#29, lever 7)
		return true
	}
	if r == 1 {
		pv.update_events(fd, picoev_read)
		return false
	}
	if r == 2 {
		pv.update_events(fd, picoev_readwrite)
		return false
	}
	if r == 3 {
		return false
	}
	pv.close_conn(fd)
	return false
}

// conn_read is req_read through TLS for a TLS descriptor.
@[inline]
fn (mut pv Picoev) conn_read(fd int, buffer &u8, max_len int, offset int) int {
	if cx_fd_tls_state(fd) == 2 {
		return cx_tls_hooks.read(fd, unsafe { buffer + offset }, max_len - offset)
	}
	return req_read(fd, buffer, max_len, offset)
}

// ── cx patch — reactor-inline dispatch, the stuck-reactor handoff (cx-platform-net#29, lever 9) ──
//
// The cx layer runs an admitted request on the reactor that read it (no hop to
// a dispatch executor: the hop was one semaphore post and one wait per request,
// ~10 us of kernel time and a context switch per TLS handshake). The request
// callback only admits it (the request is copied off the read buffer); the
// loop runs it once the fd's callback has returned, so no read-buffer state of
// the loop is live on the stack while the handler runs (cx_after_callback,
// called by every backend's poll_once after each callback). While it runs, the
// loop's owner word (Picoev.cx_run) holds the time it began; the cx layer's
// sentinel (2 ms tick) sees a request older than a tick, swaps the word to 1
// with a compare-and-swap and gives the loop to a spare thread
// (cx_resume_loop) — that thread serves the reactor's other connections, the
// running request's fd being in flight exactly as if an executor ran it (its
// pipelined requests queue behind it, a disconnect defers its close). When the
// handler returns, its thread's own compare-and-swap (began -> 0) fails, so it
// leaves the loop untouched — poll_once returns cx_handed_off without reading
// another event of its batch; the backends are level-triggered, so the events
// it did not handle are reported again to the new owner — and the thread
// joins the cx layer's spares.
pub const cx_handed_off = 2

// CxAfterCbFn runs the request the callback just admitted, if any, and
// answers false when the loop was handed to another thread meanwhile.
pub type CxAfterCbFn = fn (mut Picoev) bool

__global (
	cx_after_cb CxAfterCbFn
)

// cx_cur_slot1 — the inline slot of the loop this thread runs, plus one (0:
// none). The request callback has no Picoev, only the fd; it reads this to
// admit the request to its loop.
@[thread_local]
__global (
	cx_cur_slot1 int
)

fn C.atomic_store_u64(voidptr, u64)

pub fn cx_set_after_callback(cb CxAfterCbFn) {
	cx_after_cb = cb
}

// cx_current_slot answers the inline slot of the loop this thread is running
// (-1 off a loop, or on a loop without one).
pub fn cx_current_slot() int {
	return cx_cur_slot1 - 1
}

fn (mut pv Picoev) cx_after_callback() bool {
	if isnil(cx_after_cb) {
		return true
	}
	return cx_after_cb(mut pv)
}

// cx_run_loop runs the loop on this thread until it is handed off (never,
// unless the cx layer gave it an inline slot).
pub fn (mut pv Picoev) cx_run_loop() {
	cx_cur_slot1 = pv.cx_slot + 1
	for {
		if pv.loop_once(1) == cx_handed_off {
			cx_cur_slot1 = 0
			return
		}
	}
}

// cx_resume_loop — a spare thread takes a loop the cx layer handed off (its
// owner word is 1) and runs it until it is handed off again.
pub fn (mut pv Picoev) cx_resume_loop() {
	C.atomic_store_u64(&pv.cx_run, 0)
	pv.cx_run_loop()
}
