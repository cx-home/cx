@[has_globals]
module store

import sync
import sync.stdatomic
import time

// JrnLock — a journal handle's jmu (cx-private#2037 W1 at 64 writers). The
// writers a group commit answers come back to the handle together, and each
// holds the jmu for its append's staging (~60 us of work). Behind a plain mutex
// every one of them slept, and each release woke ONE sleeper: the lock stood
// free for that thread's wake-up before the next append could stage, so the
// handle staged an append every ~175 us of which ~60 were work, and the commit
// leader's gather (store.md §10.1) ended with a fraction of its batch back.
//
// Here the thread that TAKES the lock wakes one sleeper at once — its heir —
// which is awake and trying by the time the lock is released: the hand-over
// costs no wake-up. At most the heir tries in a loop, for at most
// jrn_lock_spin_ns; a thread that arrives while another is already trying goes
// to sleep, and an heir whose holder outlasts its budget (a first touch
// reading the device, a fold) sleeps again and is woken by the release.
//
// The inner mutex is only ever tried, never waited on, so it has no kernel
// queue; sleepers wait on the semaphore. `parked` counts the threads asleep
// (or about to be) and `awake` the ones trying. A sleeper counts itself parked
// BEFORE its last try, and both the taker and the releaser post when a thread
// is parked and none is trying — so a lock that is free with a thread parked
// always has a wake-up on its way (a wake-up too many costs one loop).
@[heap]
struct JrnLock {
mut:
	mu     &sync.Mutex     = sync.new_mutex()
	sem    &sync.Semaphore = sync.new_semaphore()
	parked u64
	awake  u64
	// hand-overs made to a thread that was already awake and trying, and the
	// times a thread went to sleep (tests read them)
	handed u64
	slept  u64
	// how the holder took it (P7X LOCKTIME; written under the lock): 0 at the
	// first try, 1 trying awake and never parked, 2 after a park
	how int
}

const jrn_lock_spin_ns = i64(300 * time.microsecond)

__global (
	// arrivals the add answered 0 that read more than 1 (P7X LOCKTIME)
	g_jl_lost_tries u64
)

fn new_jrn_lock() &JrnLock {
	return &JrnLock{}
}

fn (mut l JrnLock) try_lock() bool {
	if l.mu.try_lock() {
		l.how = 0
		l.wake_heir()
		return true
	}
	return false
}

// wake_heir — by the thread that holds the lock (just taken) or has just
// released it: a parked thread is woken unless one is already trying.
@[inline]
fn (mut l JrnLock) wake_heir() {
	if stdatomic.load_u64(&l.parked) > 0 && stdatomic.load_u64(&l.awake) == 0 {
		l.sem.post()
	}
}

fn (mut l JrnLock) @lock() {
	if l.mu.try_lock() {
		l.how = 0
		l.wake_heir()
		return
	}
	mut woken := false
	for {
		// as stdatomic.add_u64 (the add, then a re-read): the decision stays
		// today's; a re-read past 1 by an arrival the add answered 0 is an
		// arrival that parks with nobody trying (P7X LOCKTIME, counted with
		// CX_COLD_STATS: jrnlock-lost-tries=)
		was := C.atomic_fetch_add_u64(voidptr(&l.awake), 1)
		trying := stdatomic.load_u64(&l.awake)
		if was == 0 && trying != 1 && g_wl_stat {
			stdatomic.add_u64(&g_jl_lost_tries, 1)
		}
		if woken || trying == 1 {
			until := time.sys_mono_now() + jrn_lock_spin_ns
			for {
				if l.mu.try_lock() {
					l.how = if woken { 2 } else { 1 }
					stdatomic.sub_u64(&l.awake, 1)
					stdatomic.add_u64(&l.handed, 1)
					l.wake_heir()
					return
				}
				if time.sys_mono_now() >= until {
					break
				}
			}
		}
		stdatomic.add_u64(&l.parked, 1)
		stdatomic.sub_u64(&l.awake, 1)
		if l.mu.try_lock() {
			l.how = if woken { 2 } else { 1 }
			stdatomic.sub_u64(&l.parked, 1)
			l.wake_heir()
			return
		}
		stdatomic.add_u64(&l.slept, 1)
		l.sem.wait()
		stdatomic.sub_u64(&l.parked, 1)
		woken = true
	}
}

fn (mut l JrnLock) unlock() {
	l.mu.unlock()
	l.wake_heir()
}

// jrn_stripes — how many stream locks a handle has (a power of two): a
// stream's name picks one, so two streams share a lock one time in jrn_stripes
// (64 writers on a stream each: two of them share one in two runs of three).
const jrn_stripes = 1024

// JrnStripe — one of a handle's stream locks, and the head advances its
// streams' appends left for the next holder (JrnPend; under `lk`, or under
// the jmu held whole).
@[heap]
struct JrnStripe {
mut:
	lk   &JrnLock = new_jrn_lock()
	pend []&JrnPend
	// loaded — the named streams of this stripe a lazy handle loaded, oldest
	// first (cx-private#2037 S2: under the gate's smu; jrn_named_trim)
	loaded []string
}

// jrn_stripe_of — the stream lock a stream's name picks (FNV-1a).
fn jrn_stripe_of(stream string) int {
	mut h := u32(2166136261)
	for i in 0 .. stream.len {
		h = (h ^ u32(unsafe { stream.str[i] })) * u32(16777619)
	}
	return int(h & u32(jrn_stripes - 1))
}

// JrnGate — a journal handle's jmu (cx-private#2037 W1 at 64 writers, W2).
// The handle's head state is per stream (journal.md §2.1.1: a stream is the
// unit of contention and ordering), and behind one lock the appends of 64
// writers on 64 streams staged one behind the other — W2's writers waited for
// it 73 % of their time, and a group commit carried a quarter of them.
//
// An APPEND holds the jmu SHARED (rlock) and its stream's lock (stripe):
// appends to one stream stage one at a time, in chain order; appends to
// disjoint streams stage side by side and meet only at the store's op-lock.
// EVERY OTHER verb holds the jmu WHOLE (@lock), as it always did: no append is
// inside, so it reads and writes any stream's state. The whole-handle holders
// queue on `x`, a JrnLock (handed over awake), and then wait for the appends
// inside to leave `rw`; a holder waiting for `rw` keeps new appends out.
//
// `smu` guards the handle's maps (Journal.named, Journal.head_seen) between
// shared holders: held for the one lookup or store, never across a call.
@[heap]
struct JrnGate {
mut:
	x       &JrnLock      = new_jrn_lock()
	rw      &sync.RwMutex = sync.new_rwmutex()
	smu     &sync.Mutex   = sync.new_mutex()
	stripes []&JrnStripe  = []&JrnStripe{len: jrn_stripes, init: unsafe { nil }}
}

fn new_jrn_gate() &JrnGate {
	return &JrnGate{}
}

fn (mut g JrnGate) @lock() {
	g.x.@lock()
	g.rw.@lock()
}

fn (mut g JrnGate) try_lock() bool {
	if !g.x.try_lock() {
		return false
	}
	if !g.rw.try_wlock() {
		g.x.unlock()
		return false
	}
	return true
}

fn (mut g JrnGate) unlock() {
	g.rw.unlock()
	g.x.unlock()
}

fn (mut g JrnGate) rlock() {
	g.rw.rlock()
}

fn (mut g JrnGate) try_rlock() bool {
	return g.rw.try_rlock()
}

fn (mut g JrnGate) runlock() {
	g.rw.runlock()
}

// stripe — the stream's lock, made on its first use. Under the jmu, shared or
// whole.
fn (mut g JrnGate) stripe(stream string) &JrnStripe {
	i := jrn_stripe_of(stream)
	g.smu.@lock()
	mut s := g.stripes[i]
	if s == unsafe { nil } {
		s = &JrnStripe{}
		g.stripes[i] = s
	}
	g.smu.unlock()
	return s
}
