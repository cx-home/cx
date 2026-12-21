@[has_globals]
module code

import cx
import time as vtime
import sync

// stdlib_sched.v — native primitives + in-process registry for the
// `cx-stdlib/sched` durable scheduler (spec/03-approved/stdlib/sched.md).
//
// sched is a THIN module over the picoev timer wheel that COMPOSES three
// shipped modules and adds NO calendar grammar, NO persistence mechanism, and
// NO new capability of its own (§0/§5):
//   - cx-stdlib/time  — every relative verb takes a ::duration (i64 ns scalar);
//     `at` takes a ::datetime; `recur` consumes a [recurrence …] value and
//     re-arms via `time-next-occurrence` (COUNT/UNTIL honored); `cron` parses
//     a cron string via `time-parse-cron` → [recurrence …]. sched does NO
//     date/calendar arithmetic — it asks `time` for the next instant.
//   - cx-platform/journal — the `durable` opt persists timer intent+schedule to a
//     caller-supplied [journal] (journal-append); `restore` folds the journal
//     (journal-fold-value over the materialized entries) to re-arm pending
//     timers. sched composes journal-over-store; it adds no store of its own.
//   - the picoev event loop — the LIVE held-open firing loop is the synthetic-
//     transport part (gate=pending, like net/http live paths). The
//     DETERMINISTIC surface implemented + enforced here is: compute next fire
//     from a rule+now, the schedule registry, due-set queries given a pinned
//     `now`, and the `:manual` test clock drain. Any clock read is the caller's
//     pinned virtual `now` (pure), mirroring time's recurrence design.
//
// CLOCK MODEL (RULED: 1358-a, 1358-b, 1358-c). The loop clock mode is
// process/loop-scoped and set at loop construction — there is no public verb to
// flip a live loop to `:manual` (§3.3).
//
//   :wall    the PRODUCTION default. sch_now() reads the real epoch clock, and
//            an armed timer fires at the next SAFEPOINT — see below.
//   :manual  the deterministic test clock, opted into process-wide by the
//            in-process fixture harness or `cx FILE --manual-clock`. Timers fire
//            only when `test-clock-advance` moves virtual-now past their
//            deadline, in deadline order, sleep-free (§4.2). Under `:wall`,
//            `test-clock-advance` answers CXER4970.
//
// SAFEPOINTS. Firing applies a CX callable, so it must happen INSIDE the
// evaluator, on the fiber that armed the timer — never on a thread of sched's
// own (that is letter 1(b), refused: applying CX off the main fiber races the
// evaluator's state locks and scope regions, the reason the picoev reactors
// hold their handler as an untraced voidptr). So sched does not drive itself.
// It is pumped, by the loops that already block and already turn at the right
// cadence — the §10.5.4 blocking cancellation points and the blocking serve
// loops. sch_pump() is that entry point; every caller is listed on it.
//
// The deletion this buys, stated rather than discovered: A PROGRAM THAT NEVER
// REACHES A BLOCKING POINT FIRES NOTHING until it does. A minute of straight-
// line computation fires no timer. The `[?for]` iteration boundary is
// deliberately NOT a pump point — it would cost a clock read per iteration on
// every hot loop — which is the same posture CX already takes for channels and
// sockets, and the same class of statement as §2.2's "a long callback delays
// the next arm".
//
// FOUR-CHANNEL MODEL (code.md §9.1.2, spec §0):
//   armed/fired/canceled timer  → a present [timer] VALUE (value channel)
//   bad arg / mode / durable     → [err] (failure channel) in the CXER49xx band
//   COUNT/UNTIL exhaustion       → the NORMAL terminal "fired" transition (a
//                                  value), NOT a fault
//   orphaned durable intent      → a present finding in the [restore-report …]
//                                  VALUE, never silently dropped
//   timer-state of present handle → a value; sched never returns null for absence
//
// FIRING. Firing is one of two effects chosen by $ev's shape (§2.1):
//   - a zero-arg callable (closure sentinel) → invoked on the loop (return
//     ignored). A raw effect in the callback without a live grant hits CXER0271
//     at the callback's effect point (§4.1) — sched grants nothing.
//   - a [?channel] value (channel-handle element) → a tick posted to its queue.
// Because firing applies a CX callable / touches the channel queue, the firing
// verbs (test-clock-advance) reach sched via sched_stdlib_builtin_env(name,
// args, mut env) from the env-aware dispatch path in eval.v (alongside
// journal/bus); every non-firing verb routes through the env-free
// sched_stdlib_builtin(name, args) chain in stdlib_dispatch.v.

// ── error band CXER4970–4989 (spec §8) ───────────────────────────────────

const sch_err_test_clock     = 'cx-err:CXER4970' // E_SCHED_TEST_CLOCK
const sch_err_arg_invalid    = 'cx-err:CXER4971' // E_SCHED_ARG_INVALID
const sch_err_mode_invalid   = 'cx-err:CXER4972' // E_SCHED_MODE_INVALID
const sch_err_durable_no_name = 'cx-err:CXER4973' // E_SCHED_DURABLE_NO_NAME
const sch_err_durable_no_jrn = 'cx-err:CXER4974' // E_SCHED_DURABLE_NO_JOURNAL
const sch_err_restore_intent = 'cx-err:CXER4975' // E_SCHED_RESTORE_INTENT

// ── timer kinds + states ──────────────────────────────────────────────────

const sch_kind_after = 'after'
const sch_kind_at    = 'at'
const sch_kind_every = 'every'
const sch_kind_recur = 'recur'
const sch_kind_cron  = 'cron'

const sch_state_armed    = 'armed'
const sch_state_fired    = 'fired'
const sch_state_canceled = 'canceled'

const sch_mode_fixed_delay = 'fixed-delay'
const sch_mode_fixed_rate  = 'fixed-rate'

const sch_clock_manual = 'manual'
const sch_clock_wall   = 'wall'

const sch_miss_skip     = 'skip'
const sch_miss_coalesce = 'coalesce'
const sch_miss_fire_all = 'fire-all'

// ── registry ──────────────────────────────────────────────────────────────

// SchedTimer is the in-process state for one armed [timer] handle. A timer is
// mutable in-process state (its deadline advances across re-arms, its state
// flips on fire/cancel) which cannot be a pure CX value, so — exactly like
// store/journal — each timer is a heap record in a process-global registry
// referenced by an integer handle carried on the returned [timer handle=N …].
@[heap]
struct SchedTimer {
mut:
	id        int
	kind      string // after | at | every | recur | cron
	state     string // armed | fired | canceled
	name      string
	deadline  i64  // virtual ns-since-epoch instant of the next fire
	dur_ns    i64  // for after/every: the relative period
	mode      string // fixed-delay | fixed-rate
	on_missed string // skip | coalesce | fire-all
	anchor_ns i64  // for every:fixed-rate — the arm instant t0 (grid anchor)
	arm_seq   int  // tie-break for deadline ordering (arm order)
	// recurrence (recur/cron): the [recurrence …] rule value + the last-fire
	// cursor (an ISO datetime string) handed to time-next-occurrence.
	rule       cx.Node
	last_fire  string // ISO datetime of the last occurrence consumed
	has_rule   bool
	// fire value: a closure sentinel (callable) or a channel-handle element.
	// Never serialized for durability (a callable/channel is not data) — only
	// the `name` descriptor is persisted; restore rebinds by name (§3.2).
	ev         cx.Node
	// durable: the [journal] handle this timer's intent/progress is persisted
	// to (cx.mk_element(cx.Element{}) when non-durable).
	durable    bool
	journal    cx.Node
	// owner is the LINEAGE that armed this timer — the &WorkerRecord of the
	// enclosing concurrent [?worker], or nil for the main program lineage
	// (RULED: 1358-a, binding 1). sched.md §2.1: "the arming worker owns the
	// handle", callback "invoked on the loop". A `[?worker]` body is a real V
	// thread sharing ProgramState (eval.v `spawn run_worker_thread`), so a
	// safepoint pump that drained the WHOLE registry from any thread would
	// apply the main program's closure ON a worker thread — the second-
	// evaluator entry letter 1(b) was refused for. A pump therefore fires only
	// its own lineage's timers; `test-clock-advance` keeps draining every one,
	// so no `:manual` fixture moves.
	//
	// Held as a voidptr, never dereferenced here: sched compares identity, it
	// does not read the record, and a voidptr keeps the timer registry free of
	// a reference into concurrency's object graph.
	owner      voidptr = unsafe { nil }
	// net_denies — the scoped net denies the ARMING thread held
	// (cx-private#747, RULED: CK-10): a callback runs under the narrowing it
	// was armed under, whichever thread the loop fires it on, so a host's
	// per-feature reach follows the feature's timers (cap_thread_net_denies).
	net_denies []string
	// firing is set for exactly the span of one callback application, so a
	// callback that BLOCKS (and therefore pumps) cannot re-fire the timer it is
	// already running — see sch_fire_due. Never persisted: it is a property of
	// this instant, not of the schedule.
	firing     bool
	// close_id is the [?with-open] close-registry id stamped on this timer's
	// handle and ps the ProgramState it is filed in, so a retired timer takes
	// its close record with it (cx-core-code#61). Held as a voidptr for the
	// reason owner is.
	close_id   string
	ps         voidptr = unsafe { nil }
}

@[heap]
struct SchedRegistry {
mut:
	timers     map[int]&SchedTimer
	// due is the per-lineage deadline index the safepoint pump reads
	// (cx-core-code#60): one binary min-heap per owner, ordered by (deadline,
	// arm_seq) exactly as the old full scan broke ties. An entry is a snapshot
	// of a timer at the moment it was armed, re-armed or re-owned; it is valid
	// only while the timer is still armed at that deadline under that owner, so
	// a cancel, a fire or a re-arm needs no removal — the stale entry is
	// dropped when it reaches the top. Before it, every 1 ms channel poll and
	// every sleep slice of a lineage scanned EVERY timer ever armed, so a
	// process holding n armed timers paid O(n) per safepoint: a supervisor
	// storm arming two window timers per restart grew quadratically.
	due        map[u64][]SchedDueEnt
	// due_mu guards `due`: a [?worker] lineage arms and pumps on its own thread
	// while the program thread pumps its own, and both write the one map.
	due_mu     &sync.Mutex = unsafe { nil }
	// ended answers timer-state for a RETIRED timer (cx-core-code#61): a one-shot
	// that fired or any timer that was cancelled leaves `timers` and its close
	// record, keeping only this bit — true when it was cancelled, false when it
	// fired — so a long-running program holds a record per ARMED timer, not
	// one per timer it ever armed. Guarded by due_mu.
	ended      map[int]bool
	next_id    int
	arm_seq    int
	// clock_mode is the loop's clock (§2.6/§3.3), process-scoped and set at
	// loop construction. `wall` — the PRODUCTION default (RULED: 1358-b) —
	// reads the real epoch clock through sch_now(); `manual` reads
	// virtual_now, the deterministic test clock test-clock-advance moves.
	// Nothing in the public CX surface flips it: the in-process conformance
	// harness calls sched_set_clock_mode after new_env, and `cx FILE
	// --manual-clock` selects it for a developer running a fixture body by
	// hand. §3.3's prohibition on a public verb stands.
	clock_mode string // "manual" | "wall"
	// virtual_now is the :manual clock's absolute ns-since-epoch instant. It
	// is meaningless under :wall — read the clock through sch_now(), never
	// this field, at every site that means "now".
	virtual_now i64
}

__global (
	g_sched_reg voidptr
	// g_sched_manual_clock is the process's opt INTO the deterministic clock
	// (RULED: 1358-b). Set once, before any program runs, by the fixture
	// harness or the `--manual-clock` CLI flag; read by sched_reset_state so
	// the choice survives the per-program registry reset.
	g_sched_manual_clock bool
)

fn sched_reg() &SchedRegistry {
	if g_sched_reg == unsafe { nil } {
		r := &SchedRegistry{
			timers:      map[int]&SchedTimer{}
			next_id:     0
			arm_seq:     0
			clock_mode:  sch_clock_wall
			virtual_now: 0
			due_mu:      sync.new_mutex()
		}
		g_sched_reg = voidptr(r)
	}
	return unsafe { &SchedRegistry(g_sched_reg) }
}

// sched_reset_state clears the process-global timer registry + virtual clock
// between programs (called from new_env in matcher.v, mirroring
// session_reset_state). Without this a timer armed in one fixture would leak
// into the next, breaking determinism.
fn sched_reset_state() {
	mut r := sched_reg()
	r.timers = map[int]&SchedTimer{}
	r.next_id = 0
	r.due_mu.lock()
	r.due = map[u64][]SchedDueEnt{}
	r.ended = map[int]bool{}
	r.due_mu.unlock()
	r.arm_seq = 0
	// The PRODUCTION posture is the default (RULED: 1358-b): a program run by
	// the shipped binary gets the `:wall` clock and its armed timers fire. The
	// manual clock is opted INTO, process-wide and once, by the in-process
	// conformance harness or `cx FILE --manual-clock` — g_sched_manual_clock
	// is what makes that opt survive this per-program reset, which new_env
	// calls for every fixture in the harness's single process.
	r.clock_mode = if g_sched_manual_clock { sch_clock_manual } else { sch_clock_wall }
	r.virtual_now = 0
}

// sched_set_manual_clock is the §3.3 loop-construction selector — the ONLY way
// into `:manual`, and deliberately not a CX verb (RULED: 1358-b). Two callers,
// both outside the language surface: the in-process fixture harness
// (vcx/tests/code_eval_fixtures_test.v, which runs every case under the
// deterministic clock) and `cx FILE --manual-clock`, plumbed like `--strict`
// so a developer can run a fixture body by hand without hitting CXER4970.
//
// Process-wide and sticky by design: sched_reset_state runs per program, and a
// mode that did not survive it would be silently lost on the second fixture.
pub fn sched_set_manual_clock(on bool) {
	g_sched_manual_clock = on
	mut r := sched_reg()
	r.clock_mode = if on { sch_clock_manual } else { sch_clock_wall }
	if on {
		r.virtual_now = 0
	}
}

// sch_now answers the loop's current instant as absolute ns since the Unix
// epoch — the ONE clock read sched has (RULED: 1358-c).
//
// The epoch, not a monotonic counter, and that is forced rather than chosen:
// SchedTimer.deadline is stored as an absolute epoch instant, `at` resolves a
// ::datetime to one, and `restore` decodes one back out of a journal written by
// a previous process. A monotonic source has no shared origin across a restart,
// so §2.6's word "monotonic" cannot be read literally without making `at` and
// `restore` incoherent. Nothing in §4 depends on the source: §4.2's deadline
// ordering and §4.3's fixed-rate/fixed-delay arithmetic are both differences.
fn sch_now() i64 {
	r := sched_reg()
	if r.clock_mode == sch_clock_manual {
		return r.virtual_now
	}
	return vtime.utc().unix_nano()
}

fn sched_lookup(id int) ?&SchedTimer {
	r := sched_reg()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if id !in r.timers {
		return none
	}
	t := unsafe { r.timers[id] }
	return t
}

// sch_release_fire_value drops a terminal one-shot's fire value. The record
// stays (timer-state reads it) but nothing fires it again, and a callable fire
// value holds its closure's environment: kept, every cancelled or fired timer
// of a long-running program held its callback live (cx-core-code#60).
fn sch_release_fire_value(mut t SchedTimer) {
	t.ev = cx.mk_element(cx.Element{})
}

// sch_retire removes a terminal timer from the registry (cx-core-code#61): its
// record leaves `timers`, its close record leaves the program's close registry
// (a later close of the handle is the no-op a terminal timer's close always
// was), and `ended` keeps whether it fired or was cancelled for timer-state.
// A durable timer's terminal is persisted before this runs.
fn sch_retire(t &SchedTimer) {
	if t.state == sch_state_armed {
		return
	}
	mut r := sched_reg()
	r.due_mu.lock()
	r.ended[t.id] = t.state == sch_state_canceled
	r.due_mu.unlock()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if t.id in r.timers {
		cur := unsafe { r.timers[t.id] }
		if voidptr(cur) == voidptr(t) {
			r.timers.delete(t.id)
		}
	}
	if t.ps != unsafe { nil } && t.close_id != '' {
		mut ps := unsafe { &ProgramState(t.ps) }
		ps.closeable_forget(t.close_id)
	}
}

// sch_ended_state answers a retired timer's terminal state, or none when the
// id never retired in this program.
fn sch_ended_state(id int) ?string {
	mut r := sched_reg()
	r.due_mu.lock()
	defer {
		r.due_mu.unlock()
	}
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if id !in r.ended {
		return none
	}
	canceled := unsafe { r.ended[id] }
	return if canceled { sch_state_canceled } else { sch_state_fired }
}

// ── the per-lineage due index (cx-core-code#60) ─────────────────────────────

struct SchedDueEnt {
	id       int
	deadline i64
	seq      int
}

fn sch_due_less(a SchedDueEnt, b SchedDueEnt) bool {
	return a.deadline < b.deadline || (a.deadline == b.deadline && a.seq < b.seq)
}

fn sch_due_push(mut h []SchedDueEnt, e SchedDueEnt) {
	h << e
	mut i := h.len - 1
	for i > 0 {
		p := (i - 1) / 2
		if !sch_due_less(h[i], h[p]) {
			break
		}
		h[i], h[p] = h[p], h[i]
		i = p
	}
}

fn sch_due_pop(mut h []SchedDueEnt) {
	last := h.len - 1
	h[0] = h[last]
	h.delete_last()
	mut i := 0
	for {
		l := 2 * i + 1
		if l >= h.len {
			break
		}
		mut m := l
		if l + 1 < h.len && sch_due_less(h[l + 1], h[l]) {
			m = l + 1
		}
		if !sch_due_less(h[m], h[i]) {
			break
		}
		h[i], h[m] = h[m], h[i]
		i = m
	}
}

// sch_due_index records `t` at its current deadline under its current owner.
// Called wherever a timer becomes armed at a deadline or changes lineage: arm
// (sch_register), re-own (sch_set_owner) and after every fire (a recurring
// timer's re-arm moves its deadline inside sch_fire_due). A timer that is not
// armed is not indexed.
fn sch_due_index(t &SchedTimer) {
	if t.state != sch_state_armed {
		return
	}
	mut r := sched_reg()
	key := u64(t.owner)
	r.due_mu.lock()
	defer {
		r.due_mu.unlock()
	}
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	mut h := unsafe { if key in r.due { r.due[key] } else { []SchedDueEnt{} } }
	sch_due_push(mut h, SchedDueEnt{
		id:       t.id
		deadline: t.deadline
		seq:      t.arm_seq
	})
	r.due[key] = h
}

// sch_due_live answers the timer an entry still stands for, or none when the
// entry is stale: the timer is gone, no longer armed, re-armed to another
// deadline or owned by another lineage since the entry was pushed.
fn sch_due_live(e SchedDueEnt, key u64) ?&SchedTimer {
	r := sched_reg()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if e.id !in r.timers {
		return none
	}
	t := unsafe { r.timers[e.id] }
	if t.state != sch_state_armed || t.deadline != e.deadline || t.arm_seq != e.seq
		|| u64(t.owner) != key {
		return none
	}
	return t
}

// sch_due_first answers the earliest live, not-firing timer of lineage `owner`
// as (id, deadline), or (0, 0) when it has none — popping stale entries as it
// meets them. A timer whose callback is running (`firing`) is skipped but kept:
// its entries are set aside and pushed back, so the next one down is found.
fn sch_due_first(owner voidptr) (int, i64) {
	mut r := sched_reg()
	key := u64(owner)
	r.due_mu.lock()
	defer {
		r.due_mu.unlock()
	}
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if key !in r.due {
		return 0, 0
	}
	mut h := unsafe { r.due[key] }
	mut held := []SchedDueEnt{}
	mut best_id := 0
	mut best_deadline := i64(0)
	for h.len > 0 {
		e := h[0]
		t := sch_due_live(e, key) or {
			sch_due_pop(mut h)
			continue
		}
		if t.firing {
			held << e
			sch_due_pop(mut h)
			continue
		}
		best_id = e.id
		best_deadline = e.deadline
		break
	}
	for e in held {
		sch_due_push(mut h, e)
	}
	if h.len == 0 {
		r.due.delete(key)
	} else {
		r.due[key] = h
	}
	return best_id, best_deadline
}

// ── scalar / arg helpers ───────────────────────────────────────────────────

fn sch_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('sched', 'sched-', 'string', n)
	return none
}

fn sch_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			.string_kind {
				// a ::duration literal carries its text ('100ms', '10m', '1s',
				// '2h') — as does the quoted "10m" form (§3); parse it to ns.
				return duration_to_ns(v.string_value())
			}
			else {}
		}
	}
	note_operand_fault('sched', 'sched-', 'int or duration', n)
	return none
}

fn sch_str(v string) cx.Node {
	return cx.mk_string(v)
}

fn sch_bool(v bool) cx.Node {
	return cx.mk_bool(v)
}

fn sch_int(v i64) cx.Node {
	return cx.mk_int(v)
}

// sch_absence is the empty node-set () — the absence channel (§0). sched never
// returns null for absence.
fn sch_absence() cx.Node {
	return cx.mk_element(cx.Element{})
}

// sch_map_get reads a value-bearing key from a `{k: v}` map literal — a map
// value (or the `map`-named element spelling) whose entries are keyed by name
// (eval.v eval_map), with an attribute-form fallback. Mirrors jrn_map_get.
// Returns the raw node so atoms/handles/strings round-trip.
fn sch_map_get_node(m cx.Node, key string) ?cx.Node {
	if m.is_map_node() {
		for e in m.map_entries() {
			if e.key_image_is(key) {
				// A declaration-only entry has NO value — absence, which is
				// what an empty-bodied entry element read as.
				if e.is_decl() {
					return cx.mk_element(cx.Element{})
				}
				return e.value
			}
		}
		return none
	}
	if m.is_element() {
		m_el := m.element()
		if m_el.name == 'map' {
			for it in m_el.items {
				if it.is_element() && it.element_head().name == key {
					it_el := it.element()
					if it_el.items.len > 0 {
						return it_el.items[0]
					}
					return cx.mk_element(cx.Element{})
				}
			}
		}
	}
	return none
}

fn sch_map_get_str(m cx.Node, key string) ?string {
	n := sch_map_get_node(m, key) or { return none }
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_value())
	}
	return none
}

// sch_atom_of reads an atom value (`:foo` → "foo"). Atoms render with a leading
// colon; the scalar value holds the bare name.
fn sch_atom_of(n cx.Node) ?string {
	if n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.atom_type {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return none
}

fn sch_map_get_atom(m cx.Node, key string) ?string {
	n := sch_map_get_node(m, key) or { return none }
	return sch_atom_of(n)
}

fn sch_map_has(m cx.Node, key string) bool {
	if _ := sch_map_get_node(m, key) {
		return true
	}
	return false
}

// ── $ev shape (§2.1) ───────────────────────────────────────────────────────

// sch_ev_is_callable reports whether $ev is a zero-arg callable (closure
// sentinel). A builtin/partial closure sentinel also qualifies.
fn sch_ev_is_callable(n cx.Node) bool {
	return is_fn_value(n)
}

// sch_ev_is_channel reports whether $ev is a [?channel] value (channel-handle).
fn sch_ev_is_channel(n cx.Node) bool {
	return n.is_element() && (n.element()).name == 'channel-handle'
}

fn sch_ev_valid(n cx.Node) bool {
	return sch_ev_is_callable(n) || sch_ev_is_channel(n)
}

// ── canonical datetime <-> instant (composing time's TDateTime core) ─────────
// sched does NO calendar math; these reuse the shared time helpers
// (decode_datetime / dt_from_instant / instant_ns) for at/recur deadlines.

fn sch_datetime_to_instant(n cx.Node) ?i64 {
	dt := decode_datetime(n) or { return none }
	return dt.instant_ns()
}

fn sch_instant_to_datetime_node(instant i64) cx.Node {
	dt := dt_from_instant(instant, 0)
	return cx.mk_scalar(.datetime_type, cx.sv_string(dt.datetime_string()))
}

// ── [timer] handle value ────────────────────────────────────────────────────

fn sch_timer_handle(t &SchedTimer) cx.Node {
	mut attrs := [
		cx.Attribute{ name: 'handle', value: cx.sv_of(i64(t.id)) },
		cx.Attribute{ name: 'kind', value: cx.sv_of(t.kind) },
		cx.Attribute{ name: 'state', value: cx.sv_of(t.state) },
		cx.Attribute{ name: 'name', value: cx.sv_of(t.name) },
		// the closeable-handle contract (SAP §5.1): close ≡ cancel.
		cx.Attribute{ name: 'on-close', value: cx.sv_of('sched/close') },
	]
	if t.durable {
		attrs << cx.Attribute{ name: 'durable', value: cx.sv_of('true') }
	}
	return cx.mk_element(cx.Element{ name: 'timer', attrs: attrs })
}

// sch_handle_of reads the integer timer handle off a [timer handle=N …].
fn sch_handle_of(n cx.Node) ?int {
	if n.is_element() && n.element_head().name == 'timer' {
		n_el := n.element()
		for a in n_el.attrs {
			if a.name == 'handle' {
				return int(cx.scalar_value_str_public(a.value).i64())
			}
		}
	}
	return none
}

// ── opts parsing (shared by all arming verbs, §3.1) ──────────────────────────

struct SchedOpts {
mut:
	name      string
	has_name  bool
	mode      string
	on_missed string
	durable   bool
	journal   cx.Node
	// rearmed: this arm is `restore` re-arming a PERSISTED intent (#1, core-code):
	// the timer is durable over the same journal, so its firing and a cancel
	// append the terminal exactly as the original arm's would (sched.md §2.4,
	// §4.5), and its pending intent is already on that journal — sch_register
	// does not append it a second time.
	rearmed bool
	// Whether the caller NAMED on-missed. A durable ONE-SHOT that named
	// nothing defaults to :fire-all, not to :skip (RULED: 1324-SK-2 a-i):
	// a recurrence has a next occurrence to skip to and a one-shot does
	// not, and the common durable one-shot is a deadline, where late beats
	// never. Applied in sch_register, the single funnel for every arm.
	has_on_missed bool
}

// sch_parse_opts validates the shared $opts map. Returns an err node on a bad
// mode/on-missed value (CXER4972) or a durable-without-journal / durable-
// without-name violation (CXER4974 / CXER4973).
fn sch_parse_opts(opts cx.Node) (SchedOpts, cx.Node, bool) {
	mut o := SchedOpts{
		mode:      sch_mode_fixed_delay
		on_missed: sch_miss_skip
		journal:   cx.mk_element(cx.Element{})
	}
	if nm := sch_map_get_str(opts, 'name') {
		o.name = nm
		o.has_name = true
	}
	if m := sch_map_get_atom(opts, 'mode') {
		if m !in [sch_mode_fixed_delay, sch_mode_fixed_rate] {
			return o, mk_err(sch_err_mode_invalid, 'E_SCHED_MODE_INVALID: mode must be :fixed-delay or :fixed-rate, got :${m}'), false
		}
		o.mode = m
	}
	if om := sch_map_get_atom(opts, 'on-missed') {
		if om !in [sch_miss_skip, sch_miss_coalesce, sch_miss_fire_all] {
			return o, mk_err(sch_err_mode_invalid, 'E_SCHED_MODE_INVALID: on-missed must be :skip, :coalesce or :fire-all, got :${om}'), false
		}
		o.on_missed = om
		o.has_on_missed = true
	}
	// durable: bool OR a [journal] handle.
	if sch_map_has(opts, 'durable') {
		dn := sch_map_get_node(opts, 'durable') or { cx.mk_element(cx.Element{}) }
		if dn.is_element() && dn.element_head().name == 'journal' {
			o.durable = true
			o.journal = dn
		} else if dn.is_scalar_node() {
			v := dn.scalar_value()
			if v.is_bool() {
				o.durable = v.bool_value()
			} else if v.is_string() {
				o.durable = v.string_value() == 'true'
			}
			// a bare `true` requires a loop-config journal; this loop has none,
			// so a bare durable:true with no journal is CXER4974.
			if o.durable {
				return o, mk_err(sch_err_durable_no_jrn, 'E_SCHED_DURABLE_NO_JOURNAL: durable: true requires a [journal] handle (no loop-config journal available)'), false
			}
		}
		if o.durable && !o.has_name {
			return o, mk_err(sch_err_durable_no_name, 'E_SCHED_DURABLE_NO_NAME: a durable timer must be named (the registry key on restore)'), false
		}
	}
	return o, sch_absence(), true
}

// sch_synthesize_name labels an unnamed timer for diagnostics.
fn sch_synthesize_name(id int) string {
	return 'timer-${id}'
}

// ── arming: register a timer in the registry ─────────────────────────────────

// sch_register builds a SchedTimer, persists its durable intent if requested,
// and returns the [timer] handle. `deadline` is the absolute virtual instant of
// the first fire.
fn sch_register(kind string, deadline i64, dur_ns i64, ev cx.Node, o_in SchedOpts, rule cx.Node, has_rule bool, last_fire string) cx.Node {
	// RULED: 1324-SK-2 (a-i) — on-missed absent on a durable ONE-SHOT
	// (`after`/`at`) is :fire-all; a recurrence keeps :skip. Stamped HERE so
	// the persisted intent records the effective policy rather than leaving a
	// later reader to re-derive it, and so restore has nothing kind-specific
	// to remember.
	mut o := o_in
	if !o.has_on_missed && sch_kind_is_one_shot(kind) {
		o.on_missed = sch_miss_fire_all
	}
	mut r := sched_reg()
	r.next_id++
	r.arm_seq++
	id := r.next_id
	name := if o.has_name { o.name } else { sch_synthesize_name(id) }
	// Name is the registry IDENTITY for an explicitly-named timer (§3.2 — a
	// durable timer MUST be named, and `restore` rebinds by name). Replace any
	// live timer of the same name rather than leaking a DUPLICATE: without this
	// a second `restore` (or worker-recycle) re-armed every intent again,
	// producing two live timers per name that both fire — making the §2.4
	// worker-recycle contract wrong and unverifiable.
	if o.has_name {
		mut stale := []int{}
		for eid, et in r.timers {
			if et.name == name {
				stale << eid
			}
		}
		for eid in stale {
			r.timers.delete(eid)
		}
	}
	mut t := &SchedTimer{
		id:        id
		kind:      kind
		state:     sch_state_armed
		name:      name
		deadline:  deadline
		dur_ns:    dur_ns
		mode:      o.mode
		on_missed: o.on_missed
		anchor_ns: sch_now()
		arm_seq:   r.arm_seq
		rule:      rule
		last_fire: last_fire
		has_rule:  has_rule
		ev:        ev
		durable:   o.durable
		journal:   o.journal
		net_denies: cap_thread_net_denies()
	}
	r.timers[id] = t
	sch_due_index(t)
	if t.durable && !o.rearmed {
		sch_persist_intent(t)
	}
	return sch_timer_handle(t)
}

// sch_kind_is_one_shot answers whether a timer kind has exactly ONE occurrence.
// The on-missed axis is written in terms of "N occurrences due at once"
// (sched.md §2.5), so the one-shot kinds are where its default differs
// (RULED: 1324-SK-2).
fn sch_kind_is_one_shot(kind string) bool {
	return kind == sch_kind_after || kind == sch_kind_at
}

// ── arming verbs (§3.1) ──────────────────────────────────────────────────────

fn sch_after(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: after expects ($dur, $ev)')
	}
	dur := sch_arg_int(args[0]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: after expects a ::duration')
	}
	if dur <= 0 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: $dur must be a positive ::duration')
	}
	if !sch_ev_valid(args[1]) {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: $ev must be a zero-arg callable or a [?channel]')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	o, errn, ok := sch_parse_opts(opts)
	if !ok {
		return errn
	}
	return sch_register(sch_kind_after, sch_now() + dur, dur, args[1], o, cx.mk_element(cx.Element{}), false, '')
}

fn sch_at(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: at expects ($when, $ev)')
	}
	instant := sch_datetime_to_instant(args[0]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: at expects a ::datetime $when')
	}
	if !sch_ev_valid(args[1]) {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: $ev must be a zero-arg callable or a [?channel]')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	o, errn, ok := sch_parse_opts(opts)
	if !ok {
		return errn
	}
	return sch_register(sch_kind_at, instant, 0, args[1], o, cx.mk_element(cx.Element{}), false, '')
}

fn sch_every(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: every expects ($dur, $ev)')
	}
	dur := sch_arg_int(args[0]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: every expects a ::duration')
	}
	if dur <= 0 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: $dur must be a positive ::duration')
	}
	if !sch_ev_valid(args[1]) {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: $ev must be a zero-arg callable or a [?channel]')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	o, errn, ok := sch_parse_opts(opts)
	if !ok {
		return errn
	}
	return sch_register(sch_kind_every, sch_now() + dur, dur, args[1], o, cx.mk_element(cx.Element{}), false, '')
}

fn sch_recur(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: recur expects ($rule, $ev)')
	}
	rule := args[0]
	if !(rule.is_element() && (rule.element()).name == 'recurrence') {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: recur expects a [recurrence …] $rule')
	}
	if !sch_ev_valid(args[1]) {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: $ev must be a zero-arg callable or a [?channel]')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	o, errn, ok := sch_parse_opts(opts)
	if !ok {
		return errn
	}
	return sch_arm_recurrence(rule, args[1], o)
}

fn sch_cron(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: cron expects ($expr, $ev)')
	}
	expr := sch_arg_str(args[0]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: cron expects a string $expr')
	}
	if !sch_ev_valid(args[1]) {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: $ev must be a zero-arg callable or a [?channel]')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	o, errn, ok := sch_parse_opts(opts)
	if !ok {
		return errn
	}
	// parse the cron string via time → [recurrence …]; a malformed $expr
	// surfaces time's parse fault UNCHANGED (§2.3/§8 — not a sched code).
	tz := sch_str('UTC')
	rule := sch_time('time-parse-cron', [sch_str(expr), tz, cx.mk_element(cx.Element{ name: 'map' })]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: cron parse failed')
	}
	if is_err_value(rule) {
		return rule
	}
	return sch_arm_recurrence(rule, args[1], o)
}

// sch_arm_recurrence arms a recur/cron timer: the first fire is the first
// occurrence AT-OR-AFTER now. `time-next-occurrence` returns the first
// occurrence STRICTLY after its cursor, so we probe with a cursor one
// NANOSECOND before now (datetimes carry nanoseconds): an occurrence landing
// exactly at now is included, and one already past is not. The cursor was one
// SECOND before now, which held only while occurrences were minute-spaced: a
// seconds cron (`*/1 * * * * *`) armed at :39.84 fired at once for the :39
// occurrence nobody scheduled (cx-core-code#93, sched.md §2.3 — on-missed
// governs occurrences missed across a restart, not one before the arm). When
// `time` reports absence (no occurrence after now), the timer is born
// terminal "fired" (it does not arm).
fn sch_arm_recurrence(rule cx.Node, ev cx.Node, o SchedOpts) cx.Node {
	probe_instant := sch_now() - 1
	now_dt := sch_instant_to_datetime_node(probe_instant)
	next := sch_time('time-next-occurrence', [rule, now_dt]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: recurrence has no next occurrence')
	}
	if is_err_value(next) {
		return next
	}
	if sch_is_absence(next) {
		// no occurrence after now: terminal at arm.
		mut tt := &SchedTimer{
			id:        0
			kind:      sch_kind_recur
			state:     sch_state_fired
			name:      if o.has_name { o.name } else { 'recur' }
			has_rule:  true
			rule:      rule
			mode:      o.mode
			on_missed: o.on_missed
		}
		mut rg := sched_reg()
		rg.next_id++
		rg.arm_seq++
		tt.id = rg.next_id
		tt.arm_seq = rg.arm_seq
		rg.timers[tt.id] = tt
		return sch_timer_handle(tt)
	}
	first_instant := sch_datetime_to_instant(next) or { sch_now() }
	first_iso := sch_arg_str(next) or { '' }
	return sch_register(sch_kind_recur, first_instant, 0, ev, o, rule, true, first_iso)
}

fn sch_is_absence(n cx.Node) bool {
	return n.is_element() && (n.element()).name == '' && (n.element()).items.len == 0
}

// ── cancel / state (§3.1) ────────────────────────────────────────────────────

// sch_cancel returns true iff the timer was armed (the fire was prevented),
// false if it had already fired or been canceled (idempotent — never CXER0108).
fn sch_cancel(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: cancel expects a [timer] handle')
	}
	id := sch_handle_of(args[0]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: cancel expects a [timer] handle')
	}
	mut t := sched_lookup(id) or {
		// unknown handle → benign no-op false (idempotent total cancel, §4.4).
		return sch_bool(false)
	}
	if t.state != sch_state_armed {
		return sch_bool(false)
	}
	t.state = sch_state_canceled
	if t.durable {
		sch_persist_closed(t, 'canceled')
	}
	sch_release_fire_value(mut t)
	sch_retire(t)
	return sch_bool(true)
}

fn sch_timer_state(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: timer-state expects a [timer] handle')
	}
	id := sch_handle_of(args[0]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: timer-state expects a [timer] handle')
	}
	t := sched_lookup(id) or {
		if ended := sch_ended_state(id) {
			return sch_str(ended)
		}
		// a [timer] value whose registry record is gone reads as its embedded
		// attr (handles round-trip as values). Fall back to the handle's attr.
		if args[0].is_element() {
			el := args[0].element()
			s := el.attr('state')
			if s != '' {
				return sch_str(s)
			}
		}
		return sch_str(sch_state_fired)
	}
	return sch_str(t.state)
}

fn sch_clock_mode(args []cx.Node) cx.Node {
	r := sched_reg()
	return sch_str(':' + r.clock_mode)
}

// ── durability (§3.2): persist intent / progress to the journal ──────────────
// sched appends descriptor entries via journal-append; the fire value itself is
// NEVER serialized (a callable/channel is not data) — only its `name`.

fn sch_persist_intent(t &SchedTimer) {
	if t.journal.is_element() && (t.journal.element()).name != 'journal' {
		return
	}
	mut items := []cx.Node{}
	items << cx.mk_element(cx.Element{ name: 'kind', items: [sch_str(t.kind)] })
	items << cx.mk_element(cx.Element{ name: 'name', items: [sch_str(t.name)] })
	items << cx.mk_element(cx.Element{ name: 'deadline', items: [sch_int(t.deadline)] })
	items << cx.mk_element(cx.Element{ name: 'dur-ns', items: [sch_int(t.dur_ns)] })
	items << cx.mk_element(cx.Element{ name: 'mode', items: [sch_str(t.mode)] })
	items << cx.mk_element(cx.Element{ name: 'on-missed', items: [sch_str(t.on_missed)] })
	items << cx.mk_element(cx.Element{ name: 'status', items: [sch_str('pending')] })
	if t.has_rule {
		items << cx.mk_element(cx.Element{ name: 'rule', items: [t.rule] })
		items << cx.mk_element(cx.Element{ name: 'last-fire', items: [sch_str(t.last_fire)] })
	}
	intent := cx.Element{ name: 'sched-intent', items: items }
	attribution := cx.Element{ name: 'map', items: [
		cx.mk_element(cx.Element{ name: 'actor', items: [sch_str('sched')] }),
		cx.mk_element(cx.Element{ name: 'authority', items: [sch_str('sched/durable')] }),
	] }
	// I3: durable-timer persistence reaches the Ring-2 journal pack BY
	// NAME through the registry — sched (Ring 1) holds no direct journal
	// reference. Unregistered (a profile without the journal pack) ⇒ the
	// probe returns none and the existing or-arm degrades persistence
	// gracefully, which is the correct profile behavior.
	ring2_stdlib_builtin('journal-append', [t.journal, cx.mk_element(intent), cx.mk_element(attribution)]) or { return }
}

fn sch_persist_closed(t &SchedTimer, status string) {
	if t.journal.is_element() && (t.journal.element()).name != 'journal' {
		return
	}
	closed := cx.Element{ name: 'sched-intent', items: [
		cx.mk_element(cx.Element{ name: 'name', items: [sch_str(t.name)] }),
		cx.mk_element(cx.Element{ name: 'status', items: [sch_str(status)] }),
	] }
	attribution := cx.Element{ name: 'map', items: [
		cx.mk_element(cx.Element{ name: 'actor', items: [sch_str('sched')] }),
		cx.mk_element(cx.Element{ name: 'authority', items: [sch_str('sched/durable')] }),
	] }
	ring2_stdlib_builtin('journal-append', [t.journal, cx.mk_element(closed), cx.mk_element(attribution)]) or { return }
}

// sch_persist_dropped closes a pending intent that restore decided NOT to
// re-arm, by NAME — the restore path holds the journal handle and the intent
// element, never a live [SchedTimer], so it cannot use sch_persist_closed.
//
// This append is REQUIRED, not a nicety (RULED: 1324-SK-2 a-iii). Without it
// the intent stays `pending`, so the next boot re-drops and re-reports it and
// the [restore-report …] never converges — the drop would be recorded once per
// restart, forever, instead of once.
fn sch_persist_dropped(journal cx.Node, name string) {
	if journal.is_element() && (journal.element()).name != 'journal' {
		return
	}
	closed := cx.Element{ name: 'sched-intent', items: [
		cx.mk_element(cx.Element{ name: 'name', items: [sch_str(name)] }),
		cx.mk_element(cx.Element{ name: 'status', items: [sch_str('dropped')] }),
	] }
	attribution := cx.Element{ name: 'map', items: [
		cx.mk_element(cx.Element{ name: 'actor', items: [sch_str('sched')] }),
		cx.mk_element(cx.Element{ name: 'authority', items: [sch_str('sched/durable')] }),
	] }
	ring2_stdlib_builtin('journal-append', [journal, cx.mk_element(closed), cx.mk_element(attribution)]) or {
		return
	}
}

// ── env-free dispatch chain ──────────────────────────────────────────────────
// cancel / timer-state / clock-mode touch only the process-global registry.
// The arming verbs (after/at/every/recur/cron) are env-AWARE so they can stamp
// the returned [timer] handle closeable ([?with-open], SAP §5.1), and restore /
// test-clock-advance are env-aware because they fire $ev callables.

fn sched_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'sched-cancel' {
			return sch_cancel(args)
		}
		'sched-timer-state' {
			return sch_timer_state(args)
		}
		'sched-clock-mode' {
			return sch_clock_mode(args)
		}
		else {
			return none
		}
	}
}

// ── env-aware dispatch chain (closeable stamp / firing applies $ev) ──────────

// sch_arm_opt_keys: sched.md §3.1's opts table, shared by the five arming
// verbs — a closed key set (README §4.1; cx-private#1812 gap-172, RULED:
// GAPS-1). `restore`'s `$opts` has no documented key and none is read, so
// every key it is handed is unknown; its `$registry` is the caller's own
// name → `$ev` binding map (§3.2) and stays open.
const sch_arm_opt_keys = ['name', 'mode', 'on-missed', 'durable']

fn sched_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	// the options map is the third argument of every opts-taking verb here;
	// an unknown key is refused by name before anything arms or folds.
	if args.len > 2 && name in ['sched-after', 'sched-at', 'sched-every', 'sched-recur', 'sched-cron',
		'sched-restore'] {
		keys := if name == 'sched-restore' { []string{} } else { sch_arm_opt_keys }
		short := name.all_after('sched-')
		if e := opts_refuse_unknown('[\$sched:${short}]', 'cx-err:CXER0100', args[2], keys) {
			return e
		}
	}
	match name {
		'sched-after' {
			return sch_stamp_timer(sch_after(args), mut env)
		}
		'sched-at' {
			return sch_stamp_timer(sch_at(args), mut env)
		}
		'sched-every' {
			return sch_stamp_timer(sch_every(args), mut env)
		}
		'sched-recur' {
			return sch_stamp_timer(sch_recur(args), mut env)
		}
		'sched-cron' {
			return sch_stamp_timer(sch_cron(args), mut env)
		}
		'sched-test-clock-advance' {
			return sch_test_clock_advance(args, mut env)
		}
		'sched-restore' {
			return sch_restore(args, mut env)
		}
		else {
			return none
		}
	}
}

// sch_stamp_timer registers a CloseableRecord whose close_fn cancels the timer
// by handle id, and appends a `__cx_close_id__` attr so [?with-open] recognizes
// the [timer] (SAP §5.1 / code.md §8.10.7). close ≡ cancel — idempotent, never
// CXER0108. An err value (a faulted arm) passes through unstamped.
fn sch_stamp_timer(el cx.Node, mut env MatchEnv) cx.Node {
	if !el.is_element() {
		return el
	}
	mut e := *el.element()
	if e.name == 'err' {
		return el
	}
	hid := sch_handle_of(cx.mk_element(e)) or { return el }
	// The arming lineage owns the handle (sched.md §2.1, RULED: 1358-a): a
	// safepoint pump fires only its own, so a timer armed inside a [?worker]
	// body fires at that worker's own next block, not on the main fiber.
	sch_set_owner(cx.mk_element(e), voidptr(env.current_worker))
	// The close rides on the record as `sched/close` + the handle id and is
	// dispatched by fire_close → close_by_kind → sched_close_by_handle: a
	// plain function, not a `fn [hid]` closure (#1374 — V closures do not
	// run under wasm32).
	id := env.state.closeable_register(&CloseableRecord{
		label:      'sched/close'
		closed:     false
		close_fn:   closeable_noop_close
		close_kind: 'sched/close'
		close_num:  hid
	})
	if mut t := sched_lookup(hid) {
		t.close_id = id
		t.ps = voidptr(env.state)
	}
	e.attrs << cx.Attribute{
		name:  close_id_attr
		value: cx.sv_of(id)
	}
	return cx.mk_element(e)
}

// sched_close_by_handle is the `sched/close` close (#1374): cancel an armed
// timer by handle; a fired or already-canceled timer is left alone. The
// `-d cx_no_pack_sched` build carries a no-op twin (sched_close_d_cx_no_pack_sched.v).
fn sched_close_by_handle(hid int) ! {
	mut t := sched_lookup(hid) or { return }
	if t.state != sch_state_armed {
		return
	}
	t.state = sch_state_canceled
	if t.durable {
		sch_persist_closed(t, 'canceled')
	}
	sch_release_fire_value(mut t)
	sch_retire(t)
}

// ── test-clock-advance (§3.3 / §4.6) ─────────────────────────────────────────
// Advance the manual virtual clock by $dur and DRAIN all timers whose deadline
// is now ≤ virtual-now, in DEADLINE ORDER (ties by arm order), firing each
// deterministically. A recurring timer re-arms against virtual time; how many
// of its crossed occurrences fire follows its on-missed policy (§2.5).

fn sch_test_clock_advance(args []cx.Node, mut env MatchEnv) ?cx.Node {
	r := sched_reg()
	if r.clock_mode != sch_clock_manual {
		return mk_err(sch_err_test_clock, 'E_SCHED_TEST_CLOCK: test-clock-advance is a test-harness control; not available under the production :wall clock')
	}
	if args.len < 1 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: test-clock-advance expects a ::duration')
	}
	dur := sch_arg_int(args[0]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: test-clock-advance expects a ::duration')
	}
	if dur < 0 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: test-clock-advance $dur must be non-negative')
	}
	target := r.virtual_now + dur
	// Drain loop: repeatedly find the earliest due armed timer (deadline ≤
	// target), advance virtual-now to its deadline, and fire it. A re-arming
	// timer may push a new deadline still ≤ target, so the loop re-scans until
	// no armed timer is due. The loop is bounded by a fire budget to bound a
	// pathological infinite recurrence under one advance.
	mut budget := 100000
	for budget > 0 {
		budget--
		due_id, due_deadline := sch_earliest_due(target)
		if due_id == 0 {
			break
		}
		mut rr := sched_reg()
		if due_deadline > rr.virtual_now {
			rr.virtual_now = due_deadline
		}
		sch_fire_due(due_id, target, mut env)
	}
	mut rg := sched_reg()
	rg.virtual_now = target
	// the verb returns null (§3.3).
	return cx.mk_null()
}

// sch_earliest_due finds the armed timer with the smallest deadline ≤ target,
// breaking ties by arm order. Returns (0, 0) when none is due.
//
// `owner` scopes the scan to one LINEAGE when `scoped` is true (the safepoint
// pump — RULED: 1358-a, binding 1); `scoped: false` scans every timer, which is
// what `test-clock-advance` does and why no `:manual` fixture moves.
fn sch_earliest_due_for(target i64, owner voidptr, scoped bool) (int, i64) {
	// a scoped (pump) read takes its lineage's earliest from the due index in
	// O(log n); the unscoped `test-clock-advance` drain keeps the full scan.
	if scoped {
		id, deadline := sch_due_first(owner)
		if id == 0 || deadline > target {
			return 0, 0
		}
		return id, deadline
	}
	r := sched_reg()
	mut best_id := 0
	mut best_deadline := i64(0)
	mut best_seq := int(0)
	for id, t in r.timers {
		if t.firing {
			continue
		}
		if t.state != sch_state_armed {
			continue
		}
		if t.deadline > target {
			continue
		}
		if scoped && t.owner != owner {
			continue
		}
		if best_id == 0 || t.deadline < best_deadline
			|| (t.deadline == best_deadline && t.arm_seq < best_seq) {
			best_id = id
			best_deadline = t.deadline
			best_seq = t.arm_seq
		}
	}
	return best_id, best_deadline
}

fn sch_earliest_due(target i64) (int, i64) {
	return sch_earliest_due_for(target, unsafe { nil }, false)
}

// sch_next_deadline_ns answers the smallest armed deadline belonging to
// `owner`, or 0 when that lineage has none. It is how a sleeping fiber caps its
// poll slice: `[?sleep 10s]` with a 100 ms timer armed must wake at 100 ms to
// fire it, not 50 ms after the timer was already late (RULED: 1358-a).
pub fn sch_next_deadline_ns(owner voidptr) i64 {
	_, best := sch_due_first(owner)
	return best
}

// sch_lineage_posts_to answers whether lineage `owner` holds an armed :wall
// timer whose fire value is the channel named `name`: a producer the waiting
// lineage's own pump fires, so a [?receive] on the main program thread can
// block for its tick (code.md §10.4.3 "blocks on an empty channel") without
// any risk of a deadlock — the wait ends at the next fire, or when the timer
// is canceled or retires. Before it the main thread answered RECV_TIMEOUT on
// the first empty look, so `[$sched:every 200ms $ch]` read by a [?receive]
// loop delivered nothing (cx-private#1803 item 3). Under :manual it answers
// false: virtual time moves only by test-clock-advance, never by waiting.
pub fn sch_lineage_posts_to(owner voidptr, name string) bool {
	mut r := sched_reg()
	if r.timers.len == 0 || r.clock_mode != sch_clock_wall || name == '' {
		return false
	}
	key := u64(owner)
	r.due_mu.lock()
	defer {
		r.due_mu.unlock()
	}
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if key !in r.due {
		return false
	}
	h := unsafe { r.due[key] }
	for e in h {
		t := sch_due_live(e, key) or { continue }
		if sch_ev_is_channel(t.ev) && t.ev.is_element() && t.ev.element().attr('name') == name {
			return true
		}
	}
	return false
}

// sch_pump fires every timer of the CALLING lineage whose deadline has passed,
// in deadline order, against the live clock. It is the whole of #1358's fix:
// before it, `sch_fire_due` had exactly one caller — the `test-clock-advance`
// drain — so no armed timer in a production process ever fired.
//
// Called from the blocking §10.5.4 cancellation points and the blocking serve
// loops, which are the safepoints where the evaluator is idle and holds `env`:
//
//   [?sleep]                        eval.v, the 50 ms cancel-poll slices
//   [?send] / [?receive]            eval.v, the 1 ms chan_poll_interval waits
//   [?try-send] / [?try-receive]    (same)
//   monitor receive single/batch    eval.v
//   [?await] on a concurrent future async.v, await_concurrent
//   [?http-service … [block true]]  platform, the 100 ms status poll
//   [$http:serve … block]           platform, the calling fiber's park
//   [$xap:serve … block]            platform, the calling fiber's park
//
// `[?select]` is named in the ruling among the waits but has no pump point in
// this evaluator: it probes every case once and returns (CXER0202 when none is
// ready), so there is no loop to turn — its `:timeout` case fires at entry.
//
// A no-op under `:manual`: the deterministic drain belongs to
// `test-clock-advance` alone, and a pump that also fired there would make a
// fixture's output depend on how often the program happened to block.
pub fn sch_pump(mut env MatchEnv) {
	r := sched_reg()
	// The empty-registry fast path, and it is the load-bearing one: this runs
	// on EVERY 1 ms channel poll and every 50 ms sleep slice of every program,
	// and almost no program arms a timer. Nothing below this line — not even
	// the clock read — happens for those.
	if r.timers.len == 0 {
		return
	}
	if r.clock_mode != sch_clock_wall {
		return
	}
	// A request handler's safepoint fires nothing (cx-core-code#98): the
	// handler is not the fiber that armed the timer, and the serving fiber's
	// park pumps the same lineage within a slice of the deadline.
	if serve_gate_in_handler() {
		return
	}
	owner := voidptr(env.current_worker)
	// A callable fire closes the serve gate first, so no request handler runs
	// beside the callback (serve_gate.v). Under a `serial` serve the turn this
	// thread holds already excludes every handler — and a handler waiting for
	// the turn is in flight, so draining the gate there would wait on itself.
	mut gated := false
	defer {
		if gated {
			serve_gate_write_leave()
		}
	}
	// Bounded for the same reason the manual drain is: a pathological `every`
	// with a sub-poll period must not hold the fiber for an unbounded catch-up.
	// The remainder is simply still due at the next safepoint.
	mut budget := 1024
	for budget > 0 {
		budget--
		now := sch_now()
		due_id, _ := sch_earliest_due_for(now, owner, true)
		if due_id == 0 {
			return
		}
		if !gated && !eval_turn_held() {
			if t := sched_lookup(due_id) {
				if sch_ev_is_callable(t.ev) {
					if !serve_gate_write_enter() {
						// requests did not drain in time: still due, fired
						// at a later safepoint
						return
					}
					gated = true
				}
			}
		}
		sch_fire_due(due_id, now, mut env)
	}
}

// ── the call-boundary safepoint (RULED: 1387-b; sched.md §2.6) ─────────────
// The single-threaded wasm bundle (libcx-sync: no pthreads, no asyncify) has
// no blocking point — `[?sleep]` refuses there — so a `:wall` timer a program
// arms would never fire. The ruling makes the embedding's CALL BOUNDARY a
// safepoint: when the host next calls into cx (an evaluation entry of the ABI,
// which is a program start, new_env), the main lineage's due timers fire, in
// deadline order, before that call's own work runs. The fiber was idle there,
// so nothing is interrupted mid-expression.
//
// A timer fires on the env of the program that armed it — its closure's module
// scope lives there — so a finished program with armed `:wall` timers is NOT
// torn down at its exit in this posture (program_env_finish retains it); the
// next entry fires what is due on it, then closes it, then resets the registry
// as every program start does. A timer not yet due at that entry ends with its
// program, as a native program's armed timers end at its exit.
//
// On in libcx-sync by construction; every other build leaves it off, and the
// self-test (sched_call_boundary_test.v) turns it on natively.
__global (
	g_sched_call_boundary     bool
	g_sched_boundary_env      voidptr
	g_sched_boundary_fired    int
)

fn sched_call_boundary_on() bool {
	$if wasm32_emcc ? {
		$if !asyncify_build ? {
			return true
		}
	}
	return g_sched_call_boundary
}

// sched_set_call_boundary turns the call-boundary safepoint on or off outside
// libcx-sync — the self-test's switch; not a CX verb and not an ABI export.
pub fn sched_set_call_boundary(on bool) {
	g_sched_call_boundary = on
}

// sched_boundary_fired answers how many timers the LAST call-boundary pump
// fired (0 when it found none or did not run) — the self-test's observation.
pub fn sched_boundary_fired() int {
	return g_sched_boundary_fired
}

// program_env_finish is a finished program's teardown: env.close() (#1597),
// unless the call-boundary safepoint is on and the program left `:wall` timers
// armed — then the env is kept for the next entry's pump, which closes it.
pub fn program_env_finish(mut env MatchEnv) {
	r := sched_reg()
	if sched_call_boundary_on() && r.clock_mode == sch_clock_wall && r.timers.len > 0 {
		mut kept := &MatchEnv{
			...env
		}
		g_sched_boundary_env = voidptr(kept)
		return
	}
	env.close()
}

// sched_call_boundary_pump fires the kept program's due main-lineage timers,
// in deadline order (bounded like sch_pump), then closes that env. Called at
// every program start (new_env) before the per-program reset.
fn sched_call_boundary_pump() {
	g_sched_boundary_fired = 0
	if g_sched_boundary_env == unsafe { nil } {
		return
	}
	mut env := unsafe { &MatchEnv(g_sched_boundary_env) }
	g_sched_boundary_env = unsafe { nil }
	r := sched_reg()
	if r.timers.len > 0 && r.clock_mode == sch_clock_wall {
		mut budget := 1024
		for budget > 0 {
			budget--
			now := sch_now()
			due_id, _ := sch_earliest_due_for(now, unsafe { nil }, true)
			if due_id == 0 {
				break
			}
			sch_fire_due(due_id, now, mut env)
			g_sched_boundary_fired++
		}
	}
	env.state.drain_futures_at_exit()
	env.state.drain_workers_at_exit()
	env.close()
}

// sched_slice_cap_ms answers the milliseconds remaining until the CALLING
// lineage's earliest armed deadline, or 0 when it has none — how a sleeping
// fiber shortens its poll slice so a timer fires ON its deadline rather than at
// the next tick after it (RULED: 1358-a). Never 0 for a live deadline: a due-or
// -overdue timer answers 1, because a 0 ms slice would spin the sleep loop.
//
// 0 under `:manual` by construction — sch_now() is then the virtual clock, and
// a fixture's sleep must not be re-timed by a timer it has not advanced onto.
pub fn sched_slice_cap_ms(env MatchEnv) i64 {
	r := sched_reg()
	if r.timers.len == 0 || r.clock_mode != sch_clock_wall {
		return 0
	}
	due := sch_next_deadline_ns(voidptr(env.current_worker))
	if due == 0 {
		return 0
	}
	rem_ms := (due - sch_now()) / 1_000_000
	return if rem_ms < 1 { i64(1) } else { rem_ms }
}

// sch_set_owner stamps the arming lineage onto a freshly armed [timer] handle.
// Called from sch_stamp_timer (after/at/every/recur/cron) and from restore's
// re-arm — the two places a timer enters the registry with a live env in hand.
fn sch_set_owner(el cx.Node, owner voidptr) {
	hid := sch_handle_of(el) or { return }
	mut t := sched_lookup(hid) or { return }
	if t.owner == owner {
		return
	}
	t.owner = owner
	sch_due_index(t)
}

// sch_fire_due fires the timer `id` (currently due) and re-arms it per its kind
// + on-missed policy. `target` is the advance ceiling (for catch-up math).
fn sch_fire_due(id int, target i64, mut env MatchEnv) {
	mut t := sched_lookup(id) or { return }
	if t.state != sch_state_armed || t.firing {
		return
	}
	// RE-ENTRANCY. Firing applies a CX callable, and under `:wall` that callable
	// may itself BLOCK — a `[?sleep]`, a `[?receive]`, an `[?await]`. Every one
	// of those is a safepoint, so it pumps, and the pump would find this very
	// timer: a one-shot is still `armed` here (its terminal state is set AFTER
	// the callback returns, which is what lets a callback read its own
	// timer-state), so it would fire again, and again, without bound.
	//
	// The flag is per TIMER, not per pump, deliberately: a process-wide "already
	// pumping" bit would be shared across worker threads and would silence a
	// worker's own timers while the main fiber happened to be firing one. A
	// timer belongs to exactly one lineage, so this bit is only ever touched by
	// that lineage. `test-clock-advance` inherits the same protection for free —
	// its callbacks were only safe before because a manual advance cannot
	// recurse through a blocking point.
	t.firing = true
	defer {
		t.firing = false
	}
	match t.kind {
		sch_kind_after, sch_kind_at {
			// one-shot: fire once, terminal.
			sch_invoke(t, mut env)
			t.state = sch_state_fired
			// The terminal is appended unless the callback re-armed the SAME
			// name: restore folds the journal by name, so a `fired` written after
			// the re-arm's own `pending` buried the live intent and the next
			// restore re-armed nothing — a flow `until`'s every= wait, re-armed by
			// its own fire, stalled across restarts once a restored timer kept its
			// durability (core-code#1). The superseding intent is the name's
			// record; the fire stays at-least-once (appended after the callback).
			if t.durable && !sch_name_rearmed(t) {
				sch_persist_closed(t, 'fired')
			}
			sch_release_fire_value(mut t)
		}
		sch_kind_every {
			sch_fire_every(mut t, target, mut env)
		}
		sch_kind_recur, sch_kind_cron {
			sch_fire_recur(mut t, target, mut env)
		}
		else {}
	}
	// a recurring timer re-armed at its next deadline is indexed there
	// (cx-core-code#60); a one-shot, or a recurrence that ran out, is terminal
	// now and retires (cx-core-code#61).
	if t.state == sch_state_armed {
		sch_due_index(t)
	} else {
		sch_retire(t)
	}
}

// sch_fire_every handles a recurring `every` timer due at virtual-now. It fires
// per its cadence mode + on-missed policy (§2.2/§2.5) then re-arms (or stays
// terminal — every never exhausts, only cancel stops it).
fn sch_fire_every(mut t SchedTimer, target i64, mut env MatchEnv) {
	now := sch_now()
	if t.mode == sch_mode_fixed_rate {
		// anchored grid t0 + k·dur. Count grid points in (last_deadline, target].
		// The current deadline is the first crossed grid point. Compute the next
		// grid point strictly after target.
		mut next_grid := t.deadline + t.dur_ns
		for next_grid <= target {
			next_grid += t.dur_ns
		}
		// number of crossed grid points = those in [t.deadline, target].
		mut crossed := i64(1) // the current deadline
		mut g := t.deadline + t.dur_ns
		for g <= target {
			crossed++
			g += t.dur_ns
		}
		sch_fire_count_policy(mut t, crossed, mut env)
		t.deadline = next_grid
		// every stays armed (re-arm).
		t.state = sch_state_armed
	} else {
		// :fixed-delay — no backlog: each crossed re-arm boundary fires once in
		// order; re-arm is now + dur after the callback "returns" (here:
		// instantaneous virtual callback). A single advance that crosses N
		// re-arm boundaries fires N times under :skip (the default) — there is
		// no backlog to coalesce because each boundary is a distinct fire (§2.2).
		// We fire once here; the drain loop re-scans and re-fires the re-armed
		// timer if its new deadline is still ≤ target.
		sch_invoke(t, mut env)
		t.deadline = now + t.dur_ns
		t.state = sch_state_armed
	}
}

// sch_fire_recur handles a recur/cron timer due at virtual-now. It asks `time`
// for the next occurrence, applies on-missed for occurrences crossed in this
// advance, and re-arms (or goes terminal "fired" at COUNT/UNTIL exhaustion).
fn sch_fire_recur(mut t SchedTimer, target i64, mut env MatchEnv) {
	// :skip / :coalesce fire EXACTLY ONCE per advance regardless of how many
	// occurrences were crossed, so they need NO per-occurrence count. The prior
	// code walked time-next-occurrence once per crossed occurrence just to
	// compute a `crossed` value it then discarded for these policies — O(N) in
	// the missed count (≈1s for a year of daily, ≈4.5min for 100k). Jump
	// straight to the first occurrence strictly after `target` in a SINGLE
	// fast-forwarding next-occurrence call.
	if t.on_missed != sch_miss_fire_all {
		sch_fire_count_policy(mut t, 1, mut env) // fire once
		target_node := sch_instant_to_datetime_node(target)
		next := sch_time('time-next-occurrence', [t.rule, target_node]) or {
			t.state = sch_state_fired
			if t.durable {
				sch_persist_closed(t, 'fired')
			}
			return
		}
		if is_err_value(next) || sch_is_absence(next) {
			// no occurrence after target → COUNT/UNTIL exhausted (§3.1).
			t.state = sch_state_fired
			if t.durable {
				sch_persist_closed(t, 'fired')
			}
			return
		}
		ni := sch_datetime_to_instant(next) or {
			t.state = sch_state_fired
			return
		}
		t.deadline = ni
		t.last_fire = sch_arg_str(next) or { t.last_fire }
		t.state = sch_state_armed
		return
	}
	// :fire-all — one fire per crossed occurrence; the walk is bounded by the
	// real occurrences in (last_fire, target] (each is genuine work).
	// Count how many occurrences fall in (last_fire, target]. The current
	// deadline is one. Walk time-next-occurrence forward until past target or
	// absence.
	mut crossed := i64(1)
	mut cursor := t.last_fire
	mut exhausted := false
	for {
		cursor_node := if cursor == '' {
			sch_instant_to_datetime_node(sch_now())
		} else {
			cx.mk_scalar(.datetime_type, cx.sv_string(cursor))
		}
		next := sch_time('time-next-occurrence', [t.rule, cursor_node]) or { break }
		if is_err_value(next) || sch_is_absence(next) {
			exhausted = true
			break
		}
		ni := sch_datetime_to_instant(next) or { break }
		niso := sch_arg_str(next) or { break }
		if ni <= target {
			crossed++
			cursor = niso
		} else {
			// next occurrence is past the advance ceiling — re-arm there.
			t.deadline = ni
			break
		}
	}
	// crossed counts the current deadline + every further occurrence ≤ target.
	sch_fire_count_policy(mut t, crossed, mut env)
	if exhausted {
		// last occurrence consumed → terminal (COUNT/UNTIL, §3.1).
		t.state = sch_state_fired
		if t.durable {
			sch_persist_closed(t, 'fired')
		}
		return
	}
	// re-arm: t.deadline already set to the next future occurrence above; if the
	// loop broke on exhaustion-after-target it stays armed at the last computed.
	t.last_fire = cursor
	t.state = sch_state_armed
}

// sch_fire_count_policy fires the callback the number of times dictated by the
// on-missed policy for `crossed` occurrences due at once (§2.5/§4.6):
//   :skip     → fire once (only the latest)
//   :coalesce → fire once
//   :fire-all → fire once per crossed occurrence
fn sch_fire_count_policy(mut t SchedTimer, crossed i64, mut env MatchEnv) {
	mut fires := i64(1)
	if t.on_missed == sch_miss_fire_all {
		fires = crossed
	}
	// :skip and :coalesce both fire exactly once.
	for _ in 0 .. fires {
		sch_invoke(t, mut env)
	}
}

// sch_ev_wants_instant reports whether the fire value is a CX-bodied callable
// that DECLARES a parameter, and is therefore asking for the fire instant
// (RULED: 1358-e). A zero-parameter callable is §2.1's zero-arg fire value and
// is applied with no arguments, exactly as before — which is why no existing
// fixture moves.
//
// A builtin / operator / partial fire value is deliberately excluded: those do
// their own arity checking over arguments the CALLER chose, so handing them an
// extra one would change what they compute rather than tell them when they
// fired.
fn sch_ev_wants_instant(ev cx.Node, env MatchEnv) bool {
	cl := resolve_closure(ev, env) or { return false }
	if cl.builtin_name != '' || cl.operator_head() != '' || cl.partial_target().len > 0 {
		return false
	}
	return cl.params.len > 0 || cl.param_specs.len > 0
}

// sch_invoke fires $ev: invoke a callable (return ignored) or post a tick to a
// channel (§2.1). A faulted callback's [err] is swallowed at the loop boundary
// (firing is a side effect; the return is ignored, §2.1) — a raw effect without
// a grant still hits CXER0271 at the callback's own effect point.
//
// THE FIRE INSTANT (RULED: 1358-e). Firing binds the instant into the fire
// value, read from sch_now() — the clock that armed the timer — so a fired
// value and the deadline it fired against are a consistent pair. Before this,
// a callback that wanted to know when it fired had to read a clock of its own:
// `flow`'s deadline callback called `[$time-now]`, which under `:manual`
// stamped a 2026 real instant onto a fire whose deadline was a 1970 virtual
// one, and a replay read a pair that never happened. The instant is the
// ::datetime the rest of the surface speaks (`at`, `[$time-now]`), not raw ns.
fn sch_invoke(t &SchedTimer, mut env MatchEnv) {
	// CK-10: the callback runs under the scoped net denies it was armed under.
	nd_prev := caps_thread_push_net_denies(t.net_denies)
	defer {
		caps_thread_pop_net_denies(nd_prev)
	}
	if sch_ev_is_callable(t.ev) {
		if sch_ev_wants_instant(t.ev, env) {
			apply_fn_value(t.ev, [sch_instant_to_datetime_node(sch_now())], mut env) or { return }
			return
		}
		apply_fn_value(t.ev, [], mut env) or { return }
		return
	}
	if sch_ev_is_channel(t.ev) {
		if t.ev.is_element() {
			el := t.ev.element()
			nm := el.attr('name')
			if nm != '' {
				if mut ch := env.state.channel_get(nm) {
					// THE CHANNEL FACE IS NOT LANDED HERE. A tick reader has
					// the same second-clock problem a callback had, but
					// `[tick timer=…]` is asserted verbatim by twenty
					// gate=enforced sched cases, so giving the tick an `at=`
					// changes twenty prior expectations — a RULING, not an
					// implementation choice (drafted as 1358-f on #1358).
					tick := cx.Element{
						name:  'tick'
						attrs: [
							cx.Attribute{ name: 'timer', value: cx.sv_of(t.name) },
						]
					}
					// Locked enqueue: the channel may be shared with
					// concurrent [?worker] threads (eval.v ch_* discipline).
					// A fan-out stream (sharing=independent, U1.11a) delivers
					// through its retention window — ch_enqueue on it would
					// strand the tick in the group queue where no subscriber
					// ever looks (found at supervise graduation, RULED: SUP-1
					// rider SUP-1e; the eval_select send-case makes the same
					// split).
					if ch.sharing == 'independent' {
						ch_fan_send(mut ch, cx.mk_element(tick))
					} else {
						ch_enqueue(mut ch, cx.mk_element(tick))
					}
				}
			}
		}
	}
}

// ── restore (§3.2): fold a journal to its pending intents + re-arm ───────────

// sch_restore folds $journal to its still-pending [sched-intent …] set and
// re-arms each against the CURRENT clock, binding the fire value by `name` from
// $registry. Returns a [restore-report rearmed=N skipped=M [orphaned …]] VALUE.
fn sch_restore(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: restore expects ($journal, $registry)')
	}
	journal := args[0]
	if !(journal.is_element() && (journal.element()).name == 'journal') {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: restore expects a [journal] handle')
	}
	registry := args[1]
	// Read the full entry list via journal-since(1) (a [sequence element]).
	entries_node := ring2_stdlib_builtin('journal-since', [journal, sch_int(1)]) or {
		return mk_err(sch_err_arg_invalid, 'E_SCHED_ARG_INVALID: restore could not read the journal')
	}
	if is_err_value(entries_node) {
		return entries_node
	}
	// Fold the entry list to the still-pending intents (a closed/canceled
	// status for a name removes it from the pending set).
	mut pending := map[string]cx.Element{}
	mut order := []string{}
	if entries_node.is_element() {
		for ent in (entries_node.element()).items {
			intent := sch_intent_of_entry(ent) or { continue }
			nm := sch_intent_field(intent, 'name') or {
				return mk_err(sch_err_restore_intent, 'E_SCHED_RESTORE_INTENT: a [sched-intent] entry has no name')
			}
			status := sch_intent_field(intent, 'status') or { 'pending' }
			if status == 'pending' {
				if nm !in pending {
					order << nm
				}
				pending[nm] = intent
			} else {
				// closed / fired / canceled → drop from pending.
				if nm in pending {
					pending.delete(nm)
					order = order.filter(it != nm)
				}
			}
		}
	}
	mut rearmed := 0
	mut skipped := 0
	mut orphaned := []cx.Node{}
	mut dropped := []cx.Node{}
	for nm in order {
		// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
		if nm !in pending {
			continue
		}
		intent := unsafe { pending[nm] }
		ev := sch_registry_lookup(registry, nm) or {
			// orphaned: a pending intent with no registry binding — left armed-
			// but-unbound, surfaced as a finding, NEVER silently dropped (§3.2).
			orphaned << cx.mk_element(cx.Element{ name: 'orphan', attrs: [
				cx.Attribute{ name: 'name', value: cx.sv_of(nm) },
			] })
			continue
		}
		// RULED: 1324-SK-2 (a-ii, a-iii) — a durable ONE-SHOT whose deadline
		// passed while the process was down and whose policy is :skip is NOT
		// armed: `:skip` keeps meaning skip, and sched.md §2.5's parenthetical
		// stands. It is NEVER silent — it is named in the report and the intent
		// is closed in the journal, the same posture §3.2 already takes for an
		// orphan. Decided HERE rather than inside sch_rearm_intent because the
		// row and the append both need the intent's own fields, and because a
		// drop and an exhausted recurrence must not funnel to one outcome.
		//
		// AFTER the registry lookup on purpose: an intent whose name this
		// process does not bind stays ORPHANED and UNTOUCHED. Closing it would
		// mean a runner writing a terminal status onto another component's
		// intent — the thing #1322's orphan rule exists to prevent ("a runner
		// never re-arms someone else's timer", and it must not bury one
		// either). `ev` is unused on this path; the binding is the ownership
		// proof, not an input.
		if drop := sch_one_shot_drop(intent, nm) {
			dropped << drop
			sch_persist_dropped(journal, nm)
			skipped++
			continue
		}
		res := sch_rearm_intent(intent, ev, journal) or {
			skipped++
			continue
		}
		// A restored timer is owned by the lineage that restored it — the same
		// rule as a freshly armed one (RULED: 1358-a). Without this the re-armed
		// timer would carry the zero value (nil = main lineage) and a restore
		// performed inside a [?worker] would fire on the main fiber.
		sch_set_owner(res, voidptr(env.current_worker))
		if sch_is_absence(res) {
			skipped++
		} else {
			rearmed++
		}
	}
	mut items := []cx.Node{}
	if orphaned.len > 0 {
		items << cx.mk_element(cx.Element{ name: 'orphaned', items: orphaned })
	}
	// Emitted only when non-empty, exactly as [orphaned …] is. `skipped=` keeps
	// counting occurrences that did not fire and a drop lands in it; the
	// reader's question is WHICH timer is gone forever, and that is what this
	// block answers (RULED: 1324-SK-2 — why there is no fourth count).
	if dropped.len > 0 {
		items << cx.mk_element(cx.Element{ name: 'dropped', items: dropped })
	}
	return cx.mk_element(cx.Element{
		name:  'restore-report'
		attrs: [
			cx.Attribute{ name: 'rearmed', value: cx.sv_of(i64(rearmed)) },
			cx.Attribute{ name: 'skipped', value: cx.sv_of(i64(skipped)) },
			cx.Attribute{ name: 'orphaned', value: cx.sv_of(i64(orphaned.len)) },
		]
		items: items
	})
}

// sch_intent_of_entry extracts the [sched-intent …] payload from a journal
// [entry … [event [sched-intent …]]] element.
fn sch_intent_of_entry(ent cx.Node) ?cx.Element {
	if ent.is_element() {
		el := ent.element()
		for it in el.items {
			if it.is_element() {
				ch := it.element()
				if ch.name == 'event' {
					for inner in ch.items {
						if inner.is_element() && inner.element_head().name == 'sched-intent' {
							return *inner.element()
						}
					}
				}
				if ch.name == 'sched-intent' {
					return *ch
				}
			}
		}
		if el.name == 'sched-intent' {
			return *el
		}
	}
	return none
}

// sch_intent_field reads a string field from a [sched-intent …]. A journal
// round-trip re-parses scalar child text as a TextNode (not a ScalarNode), so
// both shapes are handled.
fn sch_intent_field(intent cx.Element, key string) ?string {
	for it in intent.items {
		if it.is_element() && it.element_head().name == key {
			it_el := it.element()
			if it_el.items.len > 0 {
				v := it_el.items[0]
				if v.is_scalar_node() {
					return cx.scalar_value_str_public(v.scalar_value())
				}
				if v.is_text_node() {
					v_txt := v.text_node()
					return v_txt.value
				}
			}
			return ''
		}
	}
	return none
}

fn sch_intent_child_node(intent cx.Element, key string) ?cx.Node {
	for it in intent.items {
		if it.is_element() && it.element_head().name == key {
			it_el := it.element()
			if it_el.items.len > 0 {
				return it_el.items[0]
			}
		}
	}
	return none
}

// sch_registry_lookup binds a persisted timer's name to a live $ev from the
// {name → $ev} registry map.
fn sch_registry_lookup(registry cx.Node, name string) ?cx.Node {
	n := sch_map_get_node(registry, name) or { return none }
	if sch_ev_valid(n) {
		return n
	}
	return none
}

// sch_intent_on_missed answers the EFFECTIVE on-missed policy of a persisted
// intent: the value it carries, or the per-kind default when it carries none
// (RULED: 1324-SK-2 a-i). Since SK-2 the arm path stamps the effective policy
// into the intent, so the fallback reaches only journals written before it —
// and for those the default has to be the same per-kind rule, not the old
// uniform :skip, or a pre-SK-2 one-shot would be read as a deliberate skip.
fn sch_intent_on_missed(intent cx.Element, kind string) string {
	if om := sch_intent_field(intent, 'on-missed') {
		if om != '' {
			return om
		}
	}
	return if sch_kind_is_one_shot(kind) { sch_miss_fire_all } else { sch_miss_skip }
}

// sch_one_shot_drop answers the `[drop …]` finding when a pending intent is a
// durable ONE-SHOT that came due while the process was down under an explicit
// `:skip` — the case `:skip` names and SK-2 keeps (a-ii). None for every other
// intent, including an exhausted recurrence: that one legitimately ended, and
// conflating "ended" with "lost forever" is the distinction this block exists
// to draw.
fn sch_one_shot_drop(intent cx.Element, name string) ?cx.Node {
	kind := sch_intent_field(intent, 'kind') or { return none }
	if !sch_kind_is_one_shot(kind) {
		return none
	}
	if sch_intent_on_missed(intent, kind) != sch_miss_skip {
		return none
	}
	dl_text := sch_intent_field(intent, 'deadline') or { return none }
	deadline := dl_text.i64()
	if deadline >= sch_now() {
		return none
	}
	return cx.mk_element(cx.Element{
		name:  'drop'
		attrs: [
			cx.Attribute{ name: 'name', value: cx.sv_of(name) },
			cx.Attribute{ name: 'kind', value: cx.sv_of(kind) },
			cx.Attribute{ name: 'deadline', value: cx.sv_of(deadline) },
		]
	})
}

// sch_rearm_intent re-arms a single pending intent against the current clock,
// binding $ev. Returns the re-armed [timer] handle, or absence when the intent
// is already past its bound (e.g. an exhausted recurrence) → skipped.
fn sch_rearm_intent(intent cx.Element, ev cx.Node, journal cx.Node) ?cx.Node {
	kind := sch_intent_field(intent, 'kind') or { return mk_err(sch_err_restore_intent, 'E_SCHED_RESTORE_INTENT: intent has no kind') }
	name := sch_intent_field(intent, 'name') or { 'restored' }
	on_missed := sch_intent_on_missed(intent, kind)
	mode := sch_intent_field(intent, 'mode') or { sch_mode_fixed_delay }
	mut o := SchedOpts{
		name:          name
		has_name:      true
		mode:          mode
		on_missed:     on_missed
		// the intent's policy is the EFFECTIVE one (sch_intent_on_missed
		// already applied the per-kind default), so sch_register must not
		// apply it a second time.
		has_on_missed: true
		// A restored timer keeps its intent's durability (core-code#1): it was
		// read off `journal`, so its terminal is appended there when it fires
		// or is canceled — without this every later restore found the intent
		// still pending and re-armed (and re-fired) a timer that had fired.
		durable:       true
		journal:       journal
		rearmed:       true
	}
	match kind {
		sch_kind_after, sch_kind_at {
			deadline := i64(sch_intent_field(intent, 'deadline') or { '0' }.i64())
			// Always the PERSISTED absolute deadline. A past one-shot under
			// :skip never reaches here — the restore loop drops it — so the
			// only arms left are a still-future deadline or a :fire-all /
			// :coalesce catch-up, and both want the original instant.
			//
			// This is where the second half of #1324 was: the old code armed a
			// past one-shot at `r.virtual_now` under :skip, so it fired stamped
			// with the BOOT instant and lost the original — which 789-WF-27a
			// forbids in as many words ("an SLA must not be a function of
			// operator uptime"). SK-1 ruled on the firing and never noticed the
			// instant.
			return sch_register(kind, deadline, 0, ev, o, cx.mk_element(cx.Element{}), false, '')
		}
		sch_kind_every {
			dur := i64(sch_intent_field(intent, 'dur-ns') or { '0' }.i64())
			if dur <= 0 {
				return mk_err(sch_err_restore_intent, 'E_SCHED_RESTORE_INTENT: every intent has no dur-ns')
			}
			return sch_register(sch_kind_every, sch_now() + dur, dur, ev, o, cx.mk_element(cx.Element{}), false, '')
		}
		sch_kind_recur, sch_kind_cron {
			rule := sch_intent_child_node(intent, 'rule') or {
				return mk_err(sch_err_restore_intent, 'E_SCHED_RESTORE_INTENT: recur intent has no rule')
			}
			return sch_arm_recurrence(rule, ev, o)
		}
		else {
			return mk_err(sch_err_restore_intent, 'E_SCHED_RESTORE_INTENT: unknown intent kind "${kind}"')
		}
	}
}

// ── bundled module source (the [?def] surface) ───────────────────────────────
// This const is the SAME source as stdlib/sched.cx (if a disk copy is added).
// Backslash-escaped `$` because V interpolates `$` in a string literal.

// stdlib_src_sched lives in stdlib_bundle.v (I4: source embeds are data,
// profile-invariant; see stdlib_src_env's note).

// sch_name_rearmed answers whether another armed timer now carries `t`'s name —
// the callback of a firing one-shot re-armed it (sch_register replaces a live
// timer of the same name), so `t`'s terminal must not be appended over the new
// intent's `pending` (core-code#1).
fn sch_name_rearmed(t &SchedTimer) bool {
	r := sched_reg()
	for _, other in r.timers {
		if other.id != t.id && other.name == t.name && other.state == sch_state_armed {
			return true
		}
	}
	return false
}

// sch_time asks time for the rules a cron or recur timer reads
// (time-parse-cron, time-next-occurrence; time.md, sched.md §2.3). In the link
// kit it is the time-pure slot's, asked by index (g_code_slot_time_pure): cx
// build fills the slot for a closure that names `$sched-` as for one that
// names `$time-` (build_closure_fill), so an executable whose closure names
// neither links no time verb through the event loop's timer pump
// (cx-private#2008). Outside the kit it is time_stdlib_builtin.
fn sch_time(name string, args []cx.Node) ?cx.Node {
	$if cx_kit ? {
		if !g_code_slot_on[g_code_slot_time_pure] {
			return none
		}
		return g_code_slot_fns[g_code_slot_time_pure](name, args)
	} $else {
		return time_stdlib_builtin(name, args)
	}
}
