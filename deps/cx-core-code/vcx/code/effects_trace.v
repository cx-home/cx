@[has_globals]
module code

import sync

// ── The effect trace — the `out-effects` witness channel (stream 22
// W1, L73; clean_room_implementability.md §6/§9) ─────────────────────
//
// One ordered, process-global record of every EXECUTED effect point:
// an entry is appended exactly where the capability gate ADMITS the
// effect (cap_guard's pass branch — the §2.1 closed effect-point
// table's one choke point), spelled `capability:resource`. Denied
// effects never execute and never trace (the denial is observable on
// the error channel instead). Reset per program (new_env — the
// prof/sched reset posture); read by the conformance runner to grade
// `[out-effects …]` sections, which makes effect ORDER and COUNT
// corpus-checkable — the blind spot §1 names.
//
// Concurrency: workers cross cap_guard concurrently — the log is
// mutex-guarded. Interleaving across concurrent tasks is genuinely
// nondeterministic; ordering witnesses over concurrent programs must
// assert per-task subsequences or use `out-multiset`-style matchers,
// never a total order.

// effects_trace_cap bounds the trace (cx-core-code#110). The trace is reset
// only at program start, so a long-running program — an xap host, `cx flow
// serve`, a journal writer — kept every file/net/clock effect it ever made
// (~130 B each; five per journal append). Its readers grade a short
// program's first entries; past the cap the rest are COUNTED, and a snapshot
// of an overflowed trace ends with one `trace:truncated <n>` entry, so a
// comparison against it fails loudly rather than passing on a prefix.
pub const effects_trace_cap = 16384

__global (
	g_effects_trace       []string
	g_effects_dropped     u64
	g_effects_trace_mu    &sync.Mutex
	g_effects_trace_ready bool
	// g_effects_trace_off: recording is off (effects_trace_disable)
	g_effects_trace_off bool
	// the [?select] tiebreak PRNG state (EV-SELECT-FAIR; eval.v
	// select_tiebreak_index — scheduling nondeterminism, ungated).
	g_select_rng_state    u64
)

fn effects_trace_mu() &sync.Mutex {
	if !g_effects_trace_ready {
		g_effects_trace_mu = sync.new_mutex()
		g_effects_trace_ready = true
	}
	return g_effects_trace_mu
}

// effects_trace_reset clears the trace (per-program; called by
// new_env alongside the other process-global resets).
pub fn effects_trace_reset() {
	mut mu := effects_trace_mu()
	mu.lock()
	g_effects_trace = []string{}
	g_effects_dropped = 0
	mu.unlock()
}

// effects_trace_disable turns the recording off for the rest of the process
// (cx-private#1978). The trace's readers are the conformance grader
// (corpus/grade.v) and tests, which build their own envs; nothing in a CLI
// program run reads it, and a run that reads a file a record at a time kept
// the capped 16,384 entries live (~650 KB, every `read:` of a csv:rows pull)
// and formatted each one under the trace's lock. The CLI calls this before it
// runs a program; a snapshot then reads empty.
pub fn effects_trace_disable() {
	g_effects_trace_off = true
}

// effects_trace_set turns the recording on or off for the cases the conformance
// grader runs in one process: on for a case that declares [out-effects …], off for
// every other, as the CLI runs (effects_trace_disable). A fused pass over a file
// declines while the trace is on (its reads bypass the trace), so with the trace
// kept for every case this lane reported path=:walker where the profile binary
// reported path=:fused (cx-1957-02 at cx-core-code#168's load).
pub fn effects_trace_set(on bool) {
	g_effects_trace_off = !on
}

// effects_trace_push appends one entry under the cap (caller holds the mutex).
fn effects_trace_push(entry string) {
	if g_effects_trace.len < effects_trace_cap {
		g_effects_trace << entry
	} else {
		g_effects_dropped++
	}
}

// effects_trace_record appends one ADMITTED effect point. Past the cap only the
// drop count moves, so the entry is formatted only while it can be kept
// (cx-private#1935: a csv:rows pull records one point per row).
fn effects_trace_record(capability string, resource string) {
	if g_effects_trace_off {
		return
	}
	mut mu := effects_trace_mu()
	mu.lock()
	if g_effects_trace.len < effects_trace_cap {
		g_effects_trace << '${capability}:${resource}'
	} else {
		g_effects_dropped++
	}
	mu.unlock()
}

// effects_trace_snapshot returns the ordered trace as recorded.
pub fn effects_trace_snapshot() []string {
	mut mu := effects_trace_mu()
	mu.lock()
	mut s := g_effects_trace.clone()
	if g_effects_dropped > 0 {
		s << 'trace:truncated ${g_effects_dropped}'
	}
	mu.unlock()
	return s
}

// effects_trace_note records one NON-capability event on the same ordered
// channel — the only process-global, observable, conformance-gradable
// record of what a program did that this tree has.
//
// It exists for cx-platform-mail:spec/03-approved/platform/smtp.md §6.2 point 2, which
// requires `tls=:none` / `tls=:opportunistic` to emit a startup audit
// event. The draft cited "security.md §2's audit channel"; security.md §2
// is the capability CATEGORY table and names no audit channel, §4 and §5
// mention "audit-events" in passing, and no such sink exists anywhere in
// the tree. Rather than invent a second channel or silently skip the
// requirement, RULED: 1085-c put the event on this one under a channel
// name that is NOT a capability (`audit`), so it can never be mistaken
// for a charge on the capability mirror the effect-alignment gate reads;
// smtp.md §6.2 point 2 now names this channel, and the audit sink proper
// — durable, structured, queryable, shareable with the authz PEP — is
// #1422.
pub fn effects_trace_note(channel string, detail string) {
	if g_effects_trace_off {
		return
	}
	mut mu := effects_trace_mu()
	mu.lock()
	effects_trace_push('${channel}:${detail}')
	mu.unlock()
}
