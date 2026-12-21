@[has_globals]
module code

import cx

__global (
	// g_fwd_native_off: every module forwarder takes its def's own path (the
	// differential test's other side, forward_io_verbs_test.v)
	g_fwd_native_off bool
	// g_fwd_io_probe: count the io verbs a forwarder answers by their native
	// (g_fwd_io_answers) — a test sets it; off, nothing is written
	g_fwd_io_probe   bool
	g_fwd_io_answers u64
	// g_fwd_time_answers: the time verbs a forwarder answers by their native,
	// counted under g_fwd_io_probe as well (cx-core-code#471)
	g_fwd_time_answers u64
	// g_alias_probe: count the `prefix:member` reads resolved through the
	// alias's module tables (g_alias_resolves, scope_alias_member_ptr) — a
	// test sets it; off, nothing is written (cx-core-code#471)
	g_alias_probe    bool
	g_alias_resolves u64
)

// forward_io_verbs are the io module's handle verbs whose def only forwards its
// parameters to its native (stdlib/io.cx: `[?def tell … ($handle::element)
// [$io-tell $handle]]`), the per-record verbs of a read or write loop. The
// handle-producing verbs (open, open-with-opts, temp-file) are left out: their
// native's answer is stamped closeable with the env (io_stdlib_builtin_env,
// cx-core-code#62); so are line-iter and close, whose handles [?with-open] and
// the iterator machinery track.
const forward_io_verbs = ['io-tell', 'io-seek', 'io-is-eof', 'io-read-line', 'io-read-all',
	'io-read-all-bytes', 'io-write-line', 'io-write-string', 'io-write-bytes', 'io-flush']

// forward_io_call answers a forwarded io handle verb by its native, exactly as
// the def's body call reaches it (dispatch_call_fallback → stdlib_builtin →
// stdlib_builtin_chain_every, which asks io_stdlib_builtin first for an io-
// name; no env-aware arm before it answers one of these names): the native's
// capability gate, effect trace and refusals are its own. none = the native
// declined (an operand fault the chain's end converts) — the def's path
// re-runs it and answers. In the link kit (a `cx build` executable) the native
// is the program's io slot, the one stdlib_builtin_chain_kit's io arm asks for
// the def body's call (https://github.com/cx-home/cx-private/issues/2052: fasta's
// 4.17 million line writes each walked the def; none without the slot); in a
// build without the io pack the def's path answers.
fn forward_io_call(name string, args []cx.Node) ?cx.Node {
	$if cx_kit ? {
		if !g_code_slot_on[g_code_slot_io] {
			return none
		}
		clear_operand_fault()
		r := g_code_slot_fns[g_code_slot_io](name, args) or { return none }
		if g_fwd_io_probe {
			g_fwd_io_answers++
		}
		return r
	} $else $if cx_no_pack_io ? {
		return none
	} $else {
		clear_operand_fault()
		r := io_stdlib_builtin(name, args) or { return none }
		if g_fwd_io_probe {
			g_fwd_io_answers++
		}
		return r
	}
}

// forward_time_verb_ok: a clock-free time native a forwarder may answer
// directly — every `time-` name but the clock reads (time_clock_prims, impure
// and parameterless: forward_clock_call answers those). The time module's
// verbs are one-line forwards (`[?def format-rfc3339 … ($dt::datetime)
// [$time-format-rfc3339 $dt]]`); through the def each call built a frame,
// bound the parameter and walked the chain to the time arm: ~6,700
// instructions a call, more than the format itself once its text is one
// buffer (https://github.com/cx-home/cx-core-code/issues/471).
@[inline]
fn forward_time_verb_ok(name string) bool {
	return name.starts_with('time-') && name !in time_clock_prims
}

// forward_time_call answers a forwarded clock-free time verb by its native,
// exactly as the def body's call reaches it in the chain (stdlib_builtin_chain_every:
// no dispatcher before the time arms answers a `time-` name; the chain refuses a
// short call first, time_arity_refusal, then asks time_pure_stdlib_builtin — whose
// instant-to-datetime reading of a datetime slot is its own). In the link kit the
// native is the time-pure slot, the one stdlib_builtin_chain_kit asks; an empty
// slot answers none and the def's path answers. none = the native declined (an
// operand fault the chain's end converts): the def's path re-runs it.
fn forward_time_call(name string, args []cx.Node) ?cx.Node {
	if name in time_clock_prims {
		return forward_clock_call(name, args)
	}
	if !forward_time_verb_ok(name) {
		return none
	}
	clear_operand_fault()
	if e := time_arity_refusal(name, args) {
		return e
	}
	$if cx_kit ? {
		if !g_code_slot_on[g_code_slot_time_pure] {
			return none
		}
		r := g_code_slot_fns[g_code_slot_time_pure](name, args) or { return none }
		if g_fwd_io_probe {
			g_fwd_time_answers++
		}
		return r
	} $else {
		r := time_pure_stdlib_builtin(name, args) or { return none }
		if g_fwd_io_probe {
			g_fwd_time_answers++
		}
		return r
	}
}

// forward_clock_call answers a parameterless clock forwarder (`[?def now …
// impure … () [$time-now]]`, fwd_clock_body) by its native, as the def body's
// call reaches it: a bailed effectful run's log answers it first
// (dispatch_call_fallback_at's replay, the io forwarders' rule), then the
// chain's time-clock arm — its `clock` capability gate included. The def's
// frame was ~6,700 instructions of a ~14,000-instruction [$time:now]
// (https://github.com/cx-home/cx-core-code/issues/471). In the link kit the
// native is the time-clock slot; an empty slot answers none and the def's
// path answers, as in a build without the time pack.
fn forward_clock_call(name string, args []cx.Node) ?cx.Node {
	if args.len != 0 {
		return none
	}
	if !isnil(eff_replay_held()) && builtin_is_impure(name) {
		if r := eff_replay_answer(name, args) {
			return r
		}
	}
	clear_operand_fault()
	$if cx_kit ? {
		if !g_code_slot_on[g_code_slot_time_clock] {
			return none
		}
		r := g_code_slot_fns[g_code_slot_time_clock](name, args) or { return none }
		if g_fwd_io_probe {
			g_fwd_time_answers++
		}
		return r
	} $else $if cx_no_pack_time ? {
		return none
	} $else {
		r := time_clock_stdlib_builtin(name, args) or { return none }
		if g_fwd_io_probe {
			g_fwd_time_answers++
		}
		return r
	}
}
