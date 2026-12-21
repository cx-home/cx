@[has_globals]
module code

import cx
import os

// signal_trap.v — `env:on-signal` (cx-private#1705, env.md §3.5.1): a program
// runs code when IT receives SIGTERM / SIGHUP / SIGINT, the verdict trap a
// stopped run owes ("write RUN-EXIT even when killed").
//
// A cx function cannot run INSIDE a signal handler: the evaluator allocates,
// and neither the allocator nor the interpreter is async-signal-safe. So the
// C-level handler does one thing — record the signal number in a global — and
// the evaluator runs the program's handler at its next SAFE POINT: the
// eval_node funnel (every evaluation shape passes through it, the same
// property the stack guard and the F4 budget ride) and the wait loops of a
// blocking `process:run`, which stop waiting, take the child down with the
// §4.5 escalation, and return so the funnel can fire. After the handler runs
// the program exits 128 + the signal number — the shell's convention, so a
// caller reading the exit status still sees a killed run.
//
// Only the signals named are trapped; every other signal keeps its default.
// The handler fires ONCE: a second signal while it runs is recorded and
// ignored (kill -9 still ends a handler that hangs).

struct SignalTrapState {
mut:
	handlers map[int]cx.Node
	running  bool
}

__global (
	g_signal_trap     voidptr
	g_signal_pending  int
	g_signal_armed    bool
	// g_signal_running: the handler runs — no signal is pending any more, and
	// another one is ignored (cx-core-code#154)
	g_signal_running  bool
)

fn signal_trap_state() &SignalTrapState {
	if g_signal_trap == unsafe { nil } {
		s := &SignalTrapState{
			handlers: map[int]cx.Node{}
		}
		g_signal_trap = voidptr(s)
	}
	return unsafe { &SignalTrapState(g_signal_trap) }
}

fn signal_trap_record(sig os.Signal) {
	if g_signal_pending == 0 && !g_signal_running {
		g_signal_pending = int(sig)
	}
}

// signal_trap_pending is the cheap safe-point probe (one global load).
@[inline]
fn signal_trap_pending() bool {
	return g_signal_pending != 0
}

fn signal_trap_of_atom(a string) ?os.Signal {
	return match a {
		'term' { os.Signal.term }
		'hup' { os.Signal.hup }
		'int' { os.Signal.int }
		else { none }
	}
}

fn signal_trap_atom_of(sig int) string {
	return match sig {
		int(os.Signal.term) { 'term' }
		int(os.Signal.hup) { 'hup' }
		int(os.Signal.int) { 'int' }
		else { 'sig${sig}' }
	}
}

// signal_trap_register backs `[$env:on-signal SIGNALS FN]`: SIGNALS is one
// atom or a sequence of :term / :hup / :int; FN is any callable value taking
// the signal atom. A later registration for a signal replaces the earlier one.
fn signal_trap_register(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal expects SIGNALS and a function (env.md §3.5.1)')
	}
	mut atoms := []string{}
	sigs := arr_marker_view(args[0]) // cx-examples#249
	mut members := []cx.Node{}
	if sigs.is_scalar_node() {
		members << sigs
	} else if sigs.is_element() && sigs.element_head().name in ['__cx_seq__', '__cx_arr__', ''] {
		members << sigs.element().items
	} else {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal SIGNALS is an atom or a sequence of :term / :hup / :int')
	}
	if members.len == 0 {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal names no signal — :term / :hup / :int')
	}
	for m in members {
		if !(m.is_scalar_node() && m.scalar_kind() == cx.ScalarType.atom_type && m.scalar_value().is_string()) {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal SIGNALS is an atom or a sequence of :term / :hup / :int')
		}
		a := m.scalar_value().string_value()
		if _ := signal_trap_of_atom(a) {
			atoms << a
		} else {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal cannot trap :${a} — the trappable signals are :term, :hup and :int (env.md §3.5.1)')
		}
	}
	fv := args[1]
	if !is_fn_value(fv) {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal expects a function as its second operand (a [?fn], a $name, or a partial)')
	}
	$if windows {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal is POSIX-only; Windows has no SIGTERM/SIGHUP delivery to trap (env.md §3.5.1)')
	} $else {
		mut st := signal_trap_state()
		for a in atoms {
			sig := signal_trap_of_atom(a) or { continue }
			st.handlers[int(sig)] = fv
			os.signal_opt(sig, signal_trap_record) or {
				return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: on-signal could not install a handler for :${a}: ${err.msg()}')
			}
		}
		g_signal_armed = true
		return cx.mk_null()
	}
}

// signal_trap_fire runs the program's handler for the pending signal, then
// exits 128 + its number. Called only from a safe point.
fn signal_trap_fire(mut env MatchEnv) {
	mut st := signal_trap_state()
	if st.running {
		return
	}
	st.running = true
	sig := g_signal_pending
	// The signal is TAKEN here (cx-core-code#154): it stops being pending
	// before the handler runs, so no safe point inside the handler (a
	// process:run wait loop, a compiled or a native loop's probe) reads it as
	// a fresh stop and cuts the handler's own work short — a run the handler
	// made answered exit-code=143 timed-out=true at once. Running is set
	// before pending is cleared, so a second signal between the two stores is
	// ignored, as env.md §3.5.1 says.
	g_signal_running = true
	g_signal_pending = 0
	if fv := st.handlers[sig] {
		atom := cx.mk_scalar(.atom_type, cx.sv_string(signal_trap_atom_of(sig)))
		apply_fn_value(fv, [atom], mut env) or {}
	}
	os.flush()
	os.stderr().flush()
	exit(128 + sig)
}
