// driver.v — the V side of native_linkage_test.v: the runtime the native unit
// (cx_native_gc_unit.c, linked as its own object) allocates through, the old
// objects it stores into, and the collector thread that forces cycles under
// it. Built by the test with the fork's `v -gc e -cc cc -cflags <unit.o>`.
// Usage: driver <mode> [n] [k] — modes frames | threads | threads-red | stores |
// stores-red | stores-mt | stores-mt-red (k mutator threads) | loop; prints one `RESULT <mode> bad=<n> ...` line, exit 0 on
// a sound run, 1 on a loss in a non-red mode, 2 on a usage error. The stores
// modes want the concurrent cycle (VGC_CM=1 in the environment; the test sets
// it): under the default selection a heap this small is collected
// stop-the-world and no store can race a mark.
module main

import os
import time

#include "@DIR/cx_native_gc_unit.h"

fn C.cxn_frames(rounds int) int
fn C.cxn_threads(attach int, n int) int
fn C.cxn_stores(gated int, frame voidptr, a voidptr, b voidptr, n int, steps int) int
fn C.cxn_stores_mt(gated int, frames voidptr, as voidptr, bs voidptr, n int, steps int, k int) int
fn C.cxn_loop(iters i64, done &int) i64

const len_ = 2048

@[heap]
struct Frame {
mut:
	slots [12]voidptr
}

@[export: 'cxn_alloc']
fn cxn_alloc(len int, fill u8) voidptr {
	p := unsafe { malloc(len) }
	unsafe { vmemset(p, fill, len) }
	return p
}

@[export: 'cxn_collect']
fn cxn_collect() {
	gc_collect()
}

@[export: 'cxn_churn']
fn cxn_churn(n int) {
	mut keep := []voidptr{cap: n}
	for i in 0 .. n {
		p := unsafe { malloc(len_) }
		unsafe { vmemset(p, 0x11, len_) }
		if i & 7 == 0 {
			keep << p
		}
	}
}

// collector_until runs collections back to back until *stop is set: the
// stores modes' pressure (every store lands in some phase of some cycle)
fn collector_until(stop &int, done &int) u64 {
	mut n := 0
	for unsafe { *stop } == 0 {
		gc_collect()
		n++
		// a gap: back to back, the mutators' allocations wait on every cycle and starve
		time.sleep(200 * time.microsecond)
	}
	unsafe {
		*done = n
	}
	return 0
}

fn collector(n int, done &int) u64 {
	for _ in 0 .. n {
		gc_collect()
		time.sleep(2 * time.millisecond)
	}
	unsafe {
		*done = 1
	}
	return 0
}

fn main() {
	if os.args.len < 2 {
		eprintln('usage: driver frames|threads|threads-red|stores|stores-red|stores-mt|stores-mt-red|loop [n] [k]')
		exit(2)
	}
	mode := os.args[1]
	n := if os.args.len > 2 { os.args[2].int() } else { 0 }
	t0 := time.now()
	mut bad := 0
	mut extra := ''
	match mode {
		'frames' {
			bad = C.cxn_frames(if n > 0 { n } else { 8 })
		}
		'threads', 'threads-red', 'threads-own' {
			attach := match mode {
				'threads' { 1 }
				'threads-own' { 2 }
				else { 0 }
			}

			bad = C.cxn_threads(attach, if n > 0 { n } else { 8 })
		}
		'stores', 'stores-red' {
			mut done := 0
			mut stop := 0
			frame := &Frame{}
			slots := 1024
			mut a := []voidptr{len: slots, init: unsafe { nil }}
			mut b := []voidptr{len: slots, init: unsafe { nil }}
			th := spawn collector_until(&stop, &done)
			bad = C.cxn_stores(if mode == 'stores' { 1 } else { 0 }, voidptr(frame), a.data,
				b.data, slots, if n > 0 { n } else { 300 })
			stop = 1
			th.wait()
			// keep the old objects alive to the end: the stores' targets
			extra = ' cycles=${done} slots=${a.len + b.len} frame=${voidptr(frame) != unsafe { nil }}'
		}
		'stores-mt', 'stores-mt-red' {
			// k mutator threads (argv[3], default 4), each on its own frame and
			// pair of arrays, under the one collector thread: the MP cell
			k := if os.args.len > 3 && os.args[3].int() > 0 { os.args[3].int() } else { 4 }
			mut done := 0
			mut stop := 0
			slots := 1024
			mut frames := []voidptr{len: k, init: unsafe { nil }}
			mut aa := []voidptr{len: k, init: unsafe { nil }}
			mut bb := []voidptr{len: k, init: unsafe { nil }}
			mut keep := [][]voidptr{cap: 2 * k}
			for i in 0 .. k {
				f := &Frame{}
				a := []voidptr{len: slots, init: unsafe { nil }}
				b := []voidptr{len: slots, init: unsafe { nil }}
				frames[i] = voidptr(f)
				aa[i] = a.data
				bb[i] = b.data
				keep << a
				keep << b
			}
			th := spawn collector_until(&stop, &done)
			bad = C.cxn_stores_mt(if mode == 'stores-mt' { 1 } else { 0 }, frames.data, aa.data,
				bb.data, slots, if n > 0 { n } else { 300 }, k)
			stop = 1
			th.wait()
			extra = ' k=${k} cycles=${done} slots=${slots * keep.len} frames=${frames.len}'
		}
		'loop' {
			mut done := 0
			th := spawn collector(20, &done)
			seen := C.cxn_loop(if n > 0 { i64(n) } else { i64(2_000_000_000) }, &done)
			th.wait()
			extra = ' seen=${seen}'
			if seen < 0 {
				bad = 1
			}
		}
		else {
			eprintln('unknown mode ${mode}')
			exit(2)
		}
	}

	ms := time.since(t0).milliseconds()
	println('RESULT ${mode} bad=${bad}${extra} ms=${ms}')
	if bad > 0 && !mode.ends_with('-red') {
		exit(1)
	}
}
