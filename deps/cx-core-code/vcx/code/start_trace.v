module code

import os
import time

// start_trace.v — CX_START_TRACE=1 names each phase of a run's start-up and
// its cost on stderr, one line a phase: `cx-start: <phase> <name> <n> us`
// (cx-private#2051: a built program's wall above its loop is its start-up —
// the payload read, the program image's decode, each carried module's parse,
// load and scope, the native tables, each lazy def's first-call build). Off,
// a phase costs one const read.
const start_trace = os.getenv('CX_START_TRACE') == '1'

// start_trace_t is the clock a phase starts on (monotonic ns); 0 when off.
@[inline]
pub fn start_trace_t() u64 {
	if !start_trace {
		return 0
	}
	return time.sys_mono_now()
}

// start_trace_mark prints PHASE NAME's cost since T0 when the trace is on.
pub fn start_trace_mark(phase string, name string, t0 u64) {
	if !start_trace {
		return
	}
	eprintln('cx-start: ${phase} ${name} heap=${gc_memory_use()} alloc=${gc_total_allocated()} ${(time.sys_mono_now() - t0) / 1000} us')
}
