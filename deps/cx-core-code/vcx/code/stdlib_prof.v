@[has_globals]
module code

import cx
import time as vtime
import math
import os

// stdlib_prof.v — native primitives backing the `cx-stdlib/prof` module
// (spec/03-approved/stdlib/prof.md): in-program profiling — timing, memory snapshots,
// named counters, histograms, structured trace events, flamegraph emission.
//
// The module's `[?def]` bodies (stdlib_src_prof in stdlib_bundle.v) forward
// to the `prof-*` primitives dispatched here. Counters / histograms / the
// trace buffer / the active config are process-global mutable state (§3.3 /
// §3.4 / §3.5) that a pure CX body cannot express; the state lives behind a
// nil-default `voidptr` global (the proven stdlib_store.v / stdlib_random.v
// pattern, `@[has_globals]` so no -enable-globals flag is needed) and is
// lazily allocated on first use.
//
// ── capability model (§7) ────────────────────────────────────────────
// Only the clock-reading surfaces (now-ns, now-cpu-ns, time-fn,
// time-and-trace, trace) consult the host clock and require `clock`; under
// deny-by-default they raise CXER0271 at the effect point BEFORE any clock
// read (security.md §4). The in-process surfaces (counter-*, histogram-*,
// mem-snapshot, gc-trigger, flamegraph-emit, trace-flush, prof-configure)
// need no capability and produce real values under the empty grant set.
//
// ── env seam ──────────────────────────────────────────────────────────
// time-fn / time-and-trace take a `$thunk::any` ([?fn] closure) that must be
// APPLIED with the evaluator env in scope; those two live in
// prof_stdlib_builtin_env (wired in eval.v::dispatch_call_l next to the
// test/ft env hooks). Everything else is env-free (prof_stdlib_builtin,
// stdlib_dispatch.v chain). Both clock-gated env surfaces still check the
// `clock` capability first, so under deny-by-default they short-circuit to
// CXER0271 before ever touching the thunk (matching prof.cxd 003/004/005).
//
// Errors are VALUE nodes (mk_err): §5 codes CXER2100..CXER2103. The
// conformance runner matches the bare code in `out-err`.

// ── error codes (§5) ─────────────────────────────────────────────────
const prof_err_sink     = 'cx-err:CXER2100' // E_PROF_TRACE_SINK_INVALID
const prof_err_file     = 'cx-err:CXER2101' // E_PROF_TRACE_FILE_UNWRITABLE
const prof_err_thunk    = 'cx-err:CXER2102' // E_PROF_THUNK_NOT_CALLABLE
const prof_err_histval  = 'cx-err:CXER2103' // E_PROF_HISTOGRAM_VALUE_INVALID

// ── process-global state (§3.3 / §3.4 / §3.5) ────────────────────────

// ProfBucket-free HDR estimator: observations land in exponentially-spaced
// buckets (base 2^(1/8)) so percentile queries are O(buckets) and memory is
// bounded regardless of observation count (§3.4). We also track the exact
// count / min / max / running sum for the deterministic stats the fixtures
// assert.
@[heap]
struct ProfHistogram {
mut:
	count   i64
	sum     f64
	min_val f64
	max_val f64
	buckets map[int]i64 // bucket index → observation count
}

@[heap]
struct ProfTraceEvent {
mut:
	event       string
	caller      string
	duration_ns i64
	has_dur     bool
}

@[heap]
struct ProfState {
mut:
	counters         map[string]i64
	hist             map[string]&ProfHistogram
	events           []ProfTraceEvent
	trace_sink       string // "stderr"(default)/"stdout"/"file"/"none"
	trace_file_path  string
	trace_buffer_max int
	counters_enabled bool
}

__global (
	g_prof_state voidptr
)

// prof_reset_state clears the process-global profiling state. Called from
// new_env() so each evaluated PROGRAM starts with fresh counters /
// histograms / trace buffer / default config — the same per-program
// isolation log/test apply to their program-global state, and the boundary
// the conformance cases assume (state is process-global WITHIN a program
// run, §3.3/§3.4, but never leaks across independent programs).
pub fn prof_reset_state() {
	g_prof_state = unsafe { nil }
}

// prof_state lazily allocates the process-global profiling state.
fn prof_state() &ProfState {
	if g_prof_state == unsafe { nil } {
		s := &ProfState{
			trace_sink:       'stderr'
			trace_buffer_max: 1024
			counters_enabled: true
		}
		g_prof_state = voidptr(s)
	}
	return unsafe { &ProfState(g_prof_state) }
}

// ── scalar / node builders ────────────────────────────────────────────

fn prof_null() cx.Node {
	return cx.mk_null()
}

fn prof_int(i i64) cx.Node {
	return cx.mk_int(i)
}

fn prof_float(f f64) cx.Node {
	return cx.mk_float(f)
}

fn prof_str(s string) cx.Node {
	return cx.mk_string(s)
}

// prof_attr_str / _int / _float build a typed attribute carrying the right
// V ScalarValue so the renderer emits the correct lexical form (string →
// quoted/bare per §2.3, i64 → bare int, f64 → `N.N`).
fn prof_attr_str(name string, v string) cx.Attribute {
	return cx.Attribute{ name: name, value: cx.sv_of(v) }
}

fn prof_attr_int(name string, v i64) cx.Attribute {
	return cx.Attribute{ name: name, value: cx.sv_of(v) }
}

fn prof_attr_float(name string, v f64) cx.Attribute {
	return cx.Attribute{ name: name, value: cx.sv_of(v) }
}

fn prof_err(err_code string, msg string) cx.Node {
	return mk_err(err_code, msg)
}

// ── argument readers ──────────────────────────────────────────────────

fn prof_arg_str(n cx.Node) ?string {
	match n.kind() {
		.scalar_node {
			v := n.scalar_value()
			if v.is_string() {
				return v.string_value()
			}
		}
		.text_node {
			n_txt := n.text_node()
			return n_txt.value
		}
		else {}
	}
	note_operand_fault('prof', 'prof-', 'string', n)
	return none
}

fn prof_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			else {}
		}
	}
	note_operand_fault('prof', 'prof-', 'int', n)
	return none
}

fn prof_arg_float(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.float_kind { return v.float_value() }
			.int_kind { return f64(v.int_value()) }
			else {}
		}
	}
	note_operand_fault('prof', 'prof-', 'float', n)
	return none
}

// prof_map_entries returns the entries of a map value.
fn prof_map_entries(n cx.Node) ?[]cx.MapEntry {
	if !n.is_map_node() {
		return none
	}
	return n.map_entries()
}

// prof_map_lookup_str reads a string/atom value held under map key `key`.
fn prof_map_lookup_str(n cx.Node, key string) ?string {
	entries := prof_map_entries(n) or { return none }
	for e in entries {
		if !e.is_decl() && e.key_image_is(key) {
			return prof_arg_str(e.value)
		}
	}
	return none
}

// prof_map_lookup_bool reads a bool value held under map key `key`.
fn prof_map_lookup_bool(n cx.Node, key string) ?bool {
	entries := prof_map_entries(n) or { return none }
	for e in entries {
		if !e.is_decl() && e.key_image_is(key) {
			v := e.value
			if v.is_scalar_node() {
				bv := v.scalar_value()
				if bv.is_bool() {
					return bv.bool_value()
				}
			}
		}
	}
	return none
}

// ── histogram (HDR estimator, §3.4) ──────────────────────────────────

// prof_hist_bucket maps a positive value to its exponential bucket index
// (base 2^(1/8) ⇒ ~9% relative-error bound). Non-positive values land in
// bucket 0.
fn prof_hist_bucket(v f64) int {
	if v <= 0.0 {
		return 0
	}
	return int(math.floor(math.log2(v) * 8.0))
}

// prof_hist_bucket_lower returns the lower edge of bucket `idx` — the value
// reported for a percentile that falls in that bucket.
fn prof_hist_bucket_lower(idx int) f64 {
	return math.pow(2.0, f64(idx) / 8.0)
}

// prof_hist_percentile returns the bucketed estimate of percentile `p`
// (0..100) over the histogram. Walks buckets in ascending index order,
// accumulating counts until the rank for `p` is reached.
fn prof_hist_percentile(h &ProfHistogram, p f64) f64 {
	if h.count == 0 {
		return 0.0
	}
	// Stable ascending bucket order.
	mut idxs := h.buckets.keys()
	idxs.sort()
	rank := math.ceil(p / 100.0 * f64(h.count))
	mut cum := i64(0)
	for idx in idxs {
		cum += h.buckets[idx]
		if f64(cum) >= rank {
			est := prof_hist_bucket_lower(idx)
			// Clamp to observed range so estimates never escape [min,max].
			if est < h.min_val {
				return h.min_val
			}
			if est > h.max_val {
				return h.max_val
			}
			return est
		}
	}
	return h.max_val
}

// prof_hist_stats builds the [histogram-stats …] element (§3.4). Fields are
// ATTRIBUTES so the fixtures' `$s@count` attribute-axis read resolves.
fn prof_hist_stats(name string, h &ProfHistogram) cx.Node {
	if h.count == 0 {
		return cx.mk_element(cx.Element{
			name:  'histogram-stats'
			attrs: [
				prof_attr_str('name', name),
				prof_attr_int('count', 0),
				prof_attr_float('p50', 0.0),
				prof_attr_float('p95', 0.0),
				prof_attr_float('p99', 0.0),
				prof_attr_float('min', 0.0),
				prof_attr_float('max', 0.0),
				prof_attr_float('mean', 0.0),
			]
		})
	}
	mean := h.sum / f64(h.count)
	return cx.mk_element(cx.Element{
		name:  'histogram-stats'
		attrs: [
			prof_attr_str('name', name),
			prof_attr_int('count', h.count),
			prof_attr_float('p50', prof_hist_percentile(h, 50.0)),
			prof_attr_float('p95', prof_hist_percentile(h, 95.0)),
			prof_attr_float('p99', prof_hist_percentile(h, 99.0)),
			prof_attr_float('min', h.min_val),
			prof_attr_float('max', h.max_val),
			prof_attr_float('mean', mean),
		]
	})
}

// prof_zero_stats is the §3.4 zero-valued stats element for an unobserved
// name (count=0 rather than raising).
fn prof_zero_stats(name string) cx.Node {
	empty := &ProfHistogram{
		min_val: 0.0
		max_val: 0.0
	}
	return prof_hist_stats(name, empty)
}

// ── timing helpers (granted-clock path) ──────────────────────────────

fn prof_now_ns() i64 {
	return i64(vtime.sys_mono_now())
}

// prof_now_cpu_ns reads the CALLING THREAD's CPU-time clock (prof.md §3.1,
// cx-core-code#106): the time this evaluation spent on a core, which a loaded
// box does not stretch the way it stretches the monotonic clock. The thread's
// clock, not the process's: a cost case on a [?spawn]ed worker, or a fixture
// harness with other threads, reads its own work only. A host without a
// per-thread CPU clock (wasm32_emcc, windows) answers the monotonic clock.
fn prof_now_cpu_ns() i64 {
	$if wasm32_emcc ? {
		return i64(vtime.sys_mono_now())
	} $else $if windows {
		return i64(vtime.sys_mono_now())
	} $else {
		ts := C.timespec{}
		if C.clock_gettime(C.CLOCK_THREAD_CPUTIME_ID, &ts) != 0 {
			return i64(vtime.sys_mono_now())
		}
		return i64(ts.tv_sec) * 1_000_000_000 + i64(ts.tv_nsec)
	}
}

// prof_unit_field maps an opt unit to (field-suffix, divisor-from-ns).
fn prof_unit_field(unit string) (string, f64) {
	return match unit {
		'ns' { 'ns', 1.0 }
		'us' { 'us', 1000.0 }
		's'  { 's', 1.0e9 }
		else { 'ms', 1.0e6 } // default ms
	}
}

// prof_timing_element builds the [timing …] result (§3.1).
fn prof_timing_element(label string, elapsed_ns i64, unit string, result cx.Node) cx.Node {
	suffix, div := prof_unit_field(unit)
	elapsed := f64(elapsed_ns) / div
	return cx.mk_element(cx.Element{
		name:  'timing'
		attrs: [
			prof_attr_str('label', label),
			prof_attr_float('elapsed-${suffix}', elapsed),
		]
		items: [
			cx.mk_element(cx.Element{ name: 'result', items: [result] }),
		]
	})
}

// ── env-free dispatch ─────────────────────────────────────────────────

fn prof_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	mut st := prof_state()
	match name {
		// ── §3.1 timing reads (clock-gated, §7) ──────────────────────
		'prof-now-ns' {
			if d := cap_guard('clock', 'now-ns') {
				return d
			}
			return prof_int(prof_now_ns())
		}
		'prof-now-cpu-ns' {
			if d := cap_guard('clock', 'now-cpu-ns') {
				return d
			}
			return prof_int(prof_now_cpu_ns())
		}
		// ── §3.2 memory ──────────────────────────────────────────────
		'prof-mem-snapshot' {
			// In-process; no capability (§7). rss-bytes + timestamp are the
			// required Tier-1 fields (§2.2); the GC fields are emitted when
			// available from the V runtime. gc-bytes-allocated-total is the
			// collector's monotone count of every thread's allocated bytes and
			// gc-collections-total its completed collections (§2.2's
			// standardized-when-present fields; cx-private#1923: a program
			// meters the bytes one unit of its work allocates by the
			// difference of two snapshots). Each is emitted only by a build
			// whose collector counts it (§2.2: a binding MAY omit any): the
			// bytes by any collector that reports them, the collections by vgc.
			rss := i64(gc_memory_use())
			now := vtime.utc()
			ts := now.format_rfc3339()
			// heap-bytes is the collector's LIVE heap as of its last completed
			// collection (vgc: the bytes that collection marked), so a value
			// dropped and collected leaves it and a held one is counted once
			// (cx-examples#249, prof-046/prof-052). It was gc_memory_use, the
			// bytes the arenas carved: that never falls at a collection and
			// grows with how the collector paced the work, so the held tree of
			// prof-046 read 97 bytes a leaf from one profile's binary and 102
			// from another's. Without vgc, the collector's own use, as before.
			mut heap := rss
			$if vgc ? {
				heap = i64(gc_heap_usage().total_bytes)
			}
			mut attrs := [
				prof_attr_int('rss-bytes', if rss > 0 { rss } else { i64(1) }),
				prof_attr_str('timestamp', ts),
				prof_attr_int('heap-bytes', if heap > 0 { heap } else { i64(1) }),
			]
			allocated := gc_total_allocated()
			if allocated > 0 {
				attrs << prof_attr_int('gc-bytes-allocated-total', i64(allocated))
			}
			$if vgc ? {
				attrs << prof_attr_int('gc-collections-total', i64(gc_cycles()))
			}
			return cx.mk_element(cx.Element{
				name:  'mem-snapshot'
				attrs: attrs
			})
		}
		'prof-gc-trigger' {
			gc_collect()
			return prof_null()
		}
		// ── §3.3 counters (no capability) ────────────────────────────
		'prof-counter-inc' {
			if args.len < 1 {
				return none
			}
			cname := prof_arg_str(args[0]) or { return none }
			if st.counters_enabled {
				st.counters[cname] = (st.counters[cname] or { 0 }) + 1
			}
			return prof_null()
		}
		'prof-counter-add' {
			if args.len < 2 {
				return none
			}
			cname := prof_arg_str(args[0]) or { return none }
			delta := prof_arg_int(args[1]) or { return none }
			if st.counters_enabled {
				st.counters[cname] = (st.counters[cname] or { 0 }) + delta
			}
			return prof_null()
		}
		'prof-counter-get' {
			if args.len < 1 {
				return none
			}
			cname := prof_arg_str(args[0]) or { return none }
			return prof_int(st.counters[cname] or { 0 })
		}
		'prof-counter-reset' {
			if args.len < 1 {
				return none
			}
			cname := prof_arg_str(args[0]) or { return none }
			st.counters[cname] = 0
			return prof_null()
		}
		'prof-counter-all' {
			mut entries := []cx.MapEntry{}
			mut keys := st.counters.keys()
			keys.sort()
			for k in keys {
				entries << cx.mk_entry(k, prof_int(st.counters[k]))
			}
			return cx.mk_map(entries)
		}
		// ── §3.4 histograms (no capability) ──────────────────────────
		'prof-histogram-observe' {
			if args.len < 2 {
				return none
			}
			hname := prof_arg_str(args[0]) or { return none }
			val := prof_arg_float(args[1]) or { return none }
			// §3.4 / §5: a non-finite observation (NaN / ±Inf) raises
			// CXER2103 — the FFI-boundary guard.
			if math.is_nan(val) || math.is_inf(val, 0) {
				return prof_err(prof_err_histval, 'E_PROF_HISTOGRAM_VALUE_INVALID: ${hname} observed a non-finite value')
			}
			mut h := st.hist[hname] or {
				nh := &ProfHistogram{
					min_val: val
					max_val: val
				}
				st.hist[hname] = nh
				nh
			}
			h.count += 1
			h.sum += val
			if val < h.min_val {
				h.min_val = val
			}
			if val > h.max_val {
				h.max_val = val
			}
			b := prof_hist_bucket(val)
			h.buckets[b] = (h.buckets[b] or { 0 }) + 1
			return prof_null()
		}
		'prof-histogram-stats' {
			if args.len < 1 {
				return none
			}
			hname := prof_arg_str(args[0]) or { return none }
			h := st.hist[hname] or { return prof_zero_stats(hname) }
			return prof_hist_stats(hname, h)
		}
		'prof-histogram-reset' {
			if args.len < 1 {
				return none
			}
			hname := prof_arg_str(args[0]) or { return none }
			// Discard observations; the name persists (§3.4).
			st.hist[hname] = &ProfHistogram{
				min_val: 0.0
				max_val: 0.0
			}
			return prof_null()
		}
		// ── §3.5 trace events ────────────────────────────────────────
		'prof-trace' {
			// clock-gated (§7): trace stamps host time, so the effect point
			// checks `clock` first; deny-by-default ⇒ CXER0271.
			if d := cap_guard('clock', 'trace') {
				return d
			}
			if args.len < 1 {
				return none
			}
			ev := prof_arg_str(args[0]) or { return none }
			mut caller := ''
			mut dur := i64(0)
			mut has_dur := false
			if args.len > 1 {
				if c := prof_map_lookup_str(args[1], 'caller') {
					caller = c
				}
				entries := prof_map_entries(args[1]) or { []cx.MapEntry{} }
				for e in entries {
					if !e.is_decl() && e.key_image_is('duration-ns') {
						if d := prof_arg_int(e.value) {
							dur = d
							has_dur = true
						}
					}
				}
			}
			st.events << ProfTraceEvent{
				event:       ev
				caller:      caller
				duration_ns: dur
				has_dur:     has_dur
			}
			return prof_null()
		}
		'prof-trace-flush' {
			// In-process flush to the configured sink (no capability, §7).
			return prof_trace_flush(mut st)
		}
		'prof-prof-configure' {
			if args.len < 1 {
				return none
			}
			return prof_configure(args[0], mut st)
		}
		// ── §3.7 flamegraph ──────────────────────────────────────────
		'prof-flamegraph-emit' {
			path := if args.len > 0 {
				prof_arg_str(args[0]) or { '' }
			} else {
				''
			}
			// flamegraph-emit is security.md §2.1's `write` effect point at
			// every arity (deny-by-default, the property step): a path names
			// the file written, judged under the write roots; with no path the
			// grant is still charged before the folded text is answered
			// (cx-core-code#54)
			if path != '' {
				if d := cap_guard_path('write', path, 'flamegraph-emit ${path}') {
					return d
				}
			} else {
				if d := cap_guard('write', 'flamegraph-emit') {
					return d
				}
				if args.len > 0 && prof_arg_str(args[0]) == none {
					return prof_err('cx-err:CXER0100', 'E_ARG: flamegraph-emit: the path argument must be a string, got ${operand_kind_label(args[0])} — omit it to answer the folded text')
				}
			}
			return prof_flamegraph_emit(path, mut st)
		}
		else {
			return none
		}
	}
}

// The closed key sets (README §4.1; cx-private#1812 gap-172, RULED:
// GAPS-1): prof.md §3.1's time-fn `$opts` and §3.5's prof-configure config.
// `trace`'s `$fields` is the event's own data (§3.5's "common field keys")
// and stays open.
const prof_time_fn_opt_keys = ['clock', 'unit', 'warmup-iterations']
const prof_config_keys = ['trace-sink', 'trace-file-path', 'trace-buffer-size', 'counters-enabled']

// prof_configure validates the config map (§3.5) and commits the supported
// keys to the process-global state. Unknown trace-sink raises CXER2100.
fn prof_configure(config cx.Node, mut st ProfState) cx.Node {
	if e := opts_refuse_unknown('[\$prof:prof-configure]', 'cx-err:CXER0100', config, prof_config_keys) {
		return e
	}
	if sink := prof_map_lookup_str(config, 'trace-sink') {
		if sink != 'stderr' && sink != 'stdout' && sink != 'file' && sink != 'none' {
			return prof_err(prof_err_sink, 'E_PROF_TRACE_SINK_INVALID: unsupported trace-sink `${sink}`')
		}
		st.trace_sink = sink
	}
	if fp := prof_map_lookup_str(config, 'trace-file-path') {
		st.trace_file_path = fp
	}
	if entries := prof_map_entries(config) {
		for e in entries {
			if !e.is_decl() && e.key_image_is('trace-buffer-size') {
				if n := prof_arg_int(e.value) {
					st.trace_buffer_max = int(n)
				}
			}
		}
	}
	if ce := prof_map_lookup_bool(config, 'counters-enabled') {
		st.counters_enabled = ce
	}
	return prof_null()
}

// prof_trace_flush drains the buffered events to the configured sink (§3.5).
// "none" discards; "file" must open the target (CXER2101 if unopenable);
// stderr/stdout write JSON-lines. Returns null on success.
fn prof_trace_flush(mut st ProfState) cx.Node {
	match st.trace_sink {
		'none' {
			st.events = []ProfTraceEvent{}
			return prof_null()
		}
		'file' {
			path := st.trace_file_path
			mut f := os.create(path) or {
				return prof_err(prof_err_file, 'E_PROF_TRACE_FILE_UNWRITABLE: cannot open ${path}')
			}
			for ev in st.events {
				f.write_string(prof_event_jsonline(ev) + '\n') or {}
			}
			f.close()
			st.events = []ProfTraceEvent{}
			return prof_null()
		}
		'stdout' {
			for ev in st.events {
				println(prof_event_jsonline(ev))
			}
			st.events = []ProfTraceEvent{}
			return prof_null()
		}
		else {
			// stderr (default).
			for ev in st.events {
				eprintln(prof_event_jsonline(ev))
			}
			st.events = []ProfTraceEvent{}
			return prof_null()
		}
	}
}

// prof_event_jsonline renders one trace event as a JSON line (§3.5 default
// json-lines format) through the sink layer's one formatter (sink_format.v,
// cx-core-code#16) — never a divergent copy.
fn prof_event_jsonline(ev ProfTraceEvent) string {
	mut fields := [sink_str_field('event', ev.event)]
	if ev.caller != '' {
		fields << sink_str_field('caller', ev.caller)
	}
	if ev.has_dur {
		fields << sink_int_field('duration-ns', ev.duration_ns)
	}
	return sink_json_line(fields)
}

// prof_flamegraph_emit folds buffered events into flamegraph.pl-compatible
// folded-stack output (§3.7). With a non-empty path the folded text is
// written and "" returned; otherwise the text is returned directly. An
// empty buffer yields "" (zero lines joined, no trailing newline).
fn prof_flamegraph_emit(path string, mut st ProfState) cx.Node {
	if st.events.len == 0 {
		if path != '' {
			os.write_file(path, '') or {}
			return prof_str('')
		}
		return prof_str('')
	}
	// Fold events sharing a stack prefix; stack = caller chain + event name.
	mut folded := map[string]i64{}
	mut order := []string{}
	for ev in st.events {
		mut stack := ev.event
		if ev.caller != '' {
			stack = '${ev.caller};${ev.event}'
		}
		weight := if ev.has_dur { ev.duration_ns } else { i64(1) }
		if stack !in folded {
			order << stack
		}
		folded[stack] = (folded[stack] or { 0 }) + weight
	}
	mut lines := []string{}
	for stack in order {
		lines << '${stack} ${folded[stack]}'
	}
	text := lines.join('\n')
	if path != '' {
		os.write_file(path, text) or {}
		return prof_str('')
	}
	return prof_str(text)
}

// ── env-aware dispatch (thunks) ───────────────────────────────────────
//
// time-fn / time-and-trace run a `[?fn]` thunk that must be APPLIED with the
// evaluator env in scope. Both are clock-gated (§7): the effect point checks
// `clock` FIRST, so under deny-by-default they short-circuit to CXER0271
// before touching the thunk (matching prof.cxd 003/004/005). Returns none
// for any name it does not own so the env-free chain handles it.
fn prof_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'prof-time-fn' {
			// §3.1's `$opts` keys — closed (README §4.1; cx-private#1812
			// gap-172, RULED: GAPS-1); a shape fault answers before the clock
			// guard.
			if args.len > 2 {
				if e := opts_refuse_unknown('[\$prof:time-fn]', 'cx-err:CXER0100', args[2], prof_time_fn_opt_keys) {
					return e
				}
			}
			if d := cap_guard('clock', 'time-fn') {
				return d
			}
			if args.len < 2 {
				return none
			}
			label := prof_arg_str(args[0]) or { '' }
			thunk := args[1]
			mut unit := 'ms'
			mut cpu := false
			if args.len > 2 {
				if u := prof_map_lookup_str(args[2], 'unit') {
					unit = u
				}
				// prof.md §3.1: `clock` "cpu" times the thunk on the CPU-time
				// clock (cx-core-code#106: the key was accepted and ignored).
				if c := prof_map_lookup_str(args[2], 'clock') {
					cpu = c == 'cpu'
				}
			}
			if !is_fn_value(thunk) {
				return prof_err(prof_err_thunk, 'E_PROF_THUNK_NOT_CALLABLE: time-fn $thunk is not callable')
			}
			t0 := if cpu { prof_now_cpu_ns() } else { prof_now_ns() }
			res := apply_fn_value(thunk, []cx.Node{}, mut env) or {
				// thunk raised: surface as an err VALUE (code from err.msg()).
				return mk_err(err.msg().all_before(': '), err.msg())
			}
			t1 := if cpu { prof_now_cpu_ns() } else { prof_now_ns() }
			return prof_timing_element(label, t1 - t0, unit, res)
		}
		'prof-time-and-trace' {
			if d := cap_guard('clock', 'time-and-trace') {
				return d
			}
			if args.len < 2 {
				return none
			}
			ev := prof_arg_str(args[0]) or { '' }
			thunk := args[1]
			if !is_fn_value(thunk) {
				return prof_err(prof_err_thunk, 'E_PROF_THUNK_NOT_CALLABLE: time-and-trace $thunk is not callable')
			}
			mut st := prof_state()
			t0 := prof_now_ns()
			res := apply_fn_value(thunk, []cx.Node{}, mut env) or {
				return mk_err(err.msg().all_before(': '), err.msg())
			}
			t1 := prof_now_ns()
			dur := t1 - t0
			st.events << ProfTraceEvent{
				event:       ev
				duration_ns: dur
				has_dur:     true
			}
			return prof_timing_element(ev, dur, 'ms', res)
		}
		// cx-stdlib/perf's native rides prof's env arm and slot (stdlib_perf.v):
		// an arm of this match, so a name that is neither costs one compare more
		// and no call (a call here read +1.6 % instructions on binary-trees)
		'perf-count' {
			return perf_count_native(args, mut env)
		}
		else {
			return none
		}
	}
}
