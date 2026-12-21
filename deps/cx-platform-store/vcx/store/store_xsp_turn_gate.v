module store

import sync.stdatomic
import time

// SxTurnGate — frame turns take srv.mu in the order they arrived (cx-platform-store#60).
// srv.mu is a first-fit mutex: at an unlock the waiter it wakes races every turn that arrives
// meanwhile, and under four writers a woken reader lost again and again — about one op in four
// per writer waited ~2 ms (reference#22's write-4) while the median op was 0.29 ms. A frame turn
// takes a ticket, waits until the ticket is served, then takes srv.mu (now uncontended by other
// frame turns; the sweeper, the writers' bookkeeping and the idle ticks still take it directly)
// and leaves the gate when it unlocks. Only the next ticket in line polls; the others sleep in
// short steps, so a handoff costs no wakeup. A collection stops a polling thread like any other
// (vgc suspends every mutator), so the poll never holds a cycle up.
struct SxTurnGate {
mut:
	next    u64
	serving u64
}

const sx_gate_sleep = 20 * time.microsecond

// take draws the next ticket
fn (mut g SxTurnGate) take() u64 {
	return C.atomic_fetch_add_u64(voidptr(&g.next), 1)
}

// is_turn — the ticket is the one being served
fn (g &SxTurnGate) is_turn(t u64) bool {
	return stdatomic.load_u64(&g.serving) == t
}

// enter takes a ticket and returns once it is served
fn (mut g SxTurnGate) enter() u64 {
	t := g.take()
	for {
		s := stdatomic.load_u64(&g.serving)
		if s == t {
			return t
		}
		if t - s > 1 {
			time.sleep(sx_gate_sleep)
		}
	}
	return t
}

// leave serves the next ticket
fn (mut g SxTurnGate) leave() {
	C.atomic_fetch_add_u64(voidptr(&g.serving), 1)
}
