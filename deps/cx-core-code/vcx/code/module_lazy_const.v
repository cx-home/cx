@[has_globals]
module code

import os
import cx
import sync

// module_lazy_const.v — https://github.com/cx-home/cx-core-code/issues/378
// piece P2 (cause C4 of the design, issuecomment-7537354493): a bundled
// module whose every [?const] is pure — the purity rule const_unread.v applies
// to `cx build --native`'s training run (const_unread_pure) — has its consts
// evaluated at the first read, not at [?lib]. `[?lib 'cx-platform/connector']`
// evaluated `c--adapter-table` (forcing 26 defs) and the rest at its load:
// ~1.9 MB and 8-24 ms of a load-only program.
//
// The module's const pass runs whole, once, in its topological order, at the
// first of: a force of one of the module's lazy defs (LazyDef.force, before it
// takes lazy_def_mu), a read of a name its scope does not bind
// (bind_get / bind_peek / bind_ptr on a module root frame), an importer's
// `prefix:const` read (scope_alias_const), a referral of its consts
// ([only …], register_lib_referred) or a scope-less registration. A module
// scope is published read-only (#1229), and the pass writes its bindings: so a
// spawn ([?worker] / [?async], scope_copy_for_spawn) first runs every pass
// still pending — the pass only ever runs while the program is one thread.
//
// CX_LAZY_CONSTS=0 evaluates every const at [?lib] (the A/B arm of the row).
const lazy_consts_off = os.getenv('CX_LAZY_CONSTS') == '0'

// LazyConsts is a module scope's const pass not run yet, with the env it is
// run in: the program state, program scope and budget of the [?lib] that
// built the scope.
@[heap]
pub struct LazyConsts {
	mod    &Module     = unsafe { nil }
	st     &ProgramState = unsafe { nil }
	pscope &Scope      = unsafe { nil }
	budget &EvalBudget = unsafe { nil }
mut:
	mu    &sync.Mutex = sync.new_mutex()
	done  voidptr // non-nil once the pass ran (atomic)
	busy  bool
	owner u64
}

// lazy_consts_pending_mu guards every ProgramState.lazy_consts_pending, the
// scopes of a state whose pass has not run (forced all at a thread start of
// that state). The list is the state's own
// (https://github.com/cx-home/cx-core-code/issues/453): a process-wide list
// kept the env of every program that ended with a pass pending reachable for
// the life of the process, and ran the passes of closed and unrelated envs at
// the first thread start of any env.
const lazy_consts_pending_mu = sync.new_mutex()

// module_consts_lazy_ok answers whether MOD's const pass may wait for the
// first read: a bundled module loaded heads-only, not a built executable's
// (whose consts are carried or named unread by its build), outside the
// training run, every const pure. Each const body is parsed here and dropped.
// A built executable's module is the one whose rest is its keep set's
// (rest not in_scope); a kept image with no keep set leaves its defs' heads in
// a rest too (in_scope, slice S4a of
// https://github.com/cx-home/cx-platform-connector/issues/61) and defers its
// const pass as a module with every head decoded does (module_lazy_state_test).
fn module_consts_lazy_ok(mod &Module, s &Scope, const_bases map[string]cx.Position) bool {
	built := !isnil(mod.rest) && !mod.rest.in_scope
	if lazy_consts_off || !mod.purity_deferred || mod.const_order.len == 0
		|| const_fold_emit_dir != '' || module_is_writer_file(mod.name)
		|| g_unread_consts.len > 0 || built {
		return const_lazy_why(mod, 'gate off=${lazy_consts_off} deferred=${mod.purity_deferred} consts=${mod.const_order.len} emit=${const_fold_emit_dir.len > 0} writer=${module_is_writer_file(mod.name)} unread=${g_unread_consts.len} rest=${!isnil(mod.rest)} built=${built}')
	}
	mut pure := map[string]bool{}
	// a const's verdict reads the verdicts of the consts it names (pure), so
	// the consts are judged dependencies first: in const_order when it is
	// sorted, and to a fixpoint when a heads-only load left the sort to the
	// first const pass (const_order_lazy, cx-core-code#378) — the same set of
	// verdicts either way
	mut csts := []cx.ConstNode{cap: mod.const_order.len}
	mut bodies := []cx.Program{cap: mod.const_order.len}
	for cname in mod.const_order {
		cst := mod.consts[cname] or { return const_lazy_why(mod, 'no const ${cname}') }
		if _ := const_fold_carried(mod, cst) {
			return const_lazy_why(mod, 'carried ${cname}')
		}
		csts << cst
		bodies << module_const_body_parse(cst, const_bases) or {
			return const_lazy_why(mod, 'const parse ${cname}')
		}
	}
	mut left := []int{len: mod.const_order.len, init: index}
	for left.len > 0 {
		mut next := []int{}
		for k in left {
			if !const_unread_pure(mod, s, csts[k], bodies[k], pure) {
				if !mod.const_order_lazy {
					return const_lazy_why(mod, 'impure const ${mod.const_order[k]}')
				}
				next << k
				continue
			}
			pure[mod.const_order[k]] = true
		}
		if next.len == left.len {
			return const_lazy_why(mod, 'impure const ${mod.const_order[next[0]]}')
		}
		left = next.clone()
	}
	return true
}

fn module_consts_defer(mod &Module, s_ &Scope, env &MatchEnv) {
	mut s := unsafe { s_ }
	s.lazy_consts = &LazyConsts{
		mod:    unsafe { mod }
		st:     env.state
		pscope: env.scope
		budget: env.eval_budget
	}
	mut mu := lazy_consts_pending_mu
	mu.lock()
	mut st := unsafe { env.state }
	st.lazy_consts_pending << s
	mu.unlock()
	start_trace_mark('const lazy', '${mod.name} ${mod.const_order.len}', start_trace_t())
}

// scope_consts_pending reports whether S's const pass has not run.
@[inline]
fn scope_consts_pending(s &Scope) bool {
	if isnil(s) || isnil(s.lazy_consts) {
		return false
	}
	return C.atomic_load_ptr(unsafe { voidptr(&s.lazy_consts.done) }) == unsafe { nil }
}

// scope_consts_force runs S's pending const pass (a no-op when none is
// pending, and on the thread already running it: a const body calling the
// module's own defs reads the consts bound so far, as at [?lib]). A bundled
// text whose const raises is a broken build.
fn scope_consts_force(s &Scope) {
	if !scope_consts_pending(s) {
		return
	}
	mut lc := unsafe { s.lazy_consts }
	me := cap_thread_id()
	if lc.busy && lc.owner == me {
		return
	}
	lc.mu.lock()
	defer {
		lc.mu.unlock()
	}
	if C.atomic_load_ptr(unsafe { voidptr(&lc.done) }) != unsafe { nil } {
		return
	}
	lc.busy = true
	lc.owner = me
	t_force := start_trace_t()
	mut env := MatchEnv{
		state:       lc.st
		scope:       lc.pscope
		eval_budget: lc.budget
	}
	module_scope_consts(lc.mod, s, mut env) or {
		panic('cx-err:CXER0212 [?lib] ${lc.mod.name} const: ${err.msg()} (cx-core-code#378)')
	}
	lc.busy = false
	$if vgc_concurrent ? {
		vgc_wb_store(unsafe { voidptr(&lc.done) })
	}
	C.atomic_store_ptr(unsafe { voidptr(&lc.done) }, voidptr(lc))
	start_trace_mark('const force', lc.mod.name, t_force)
	if isnil(lc.st) {
		return
	}
	mut st := unsafe { lc.st }
	mut mu := lazy_consts_pending_mu
	mu.lock()
	for i, p in st.lazy_consts_pending {
		if voidptr(p) == voidptr(s) {
			st.lazy_consts_pending.delete(i)
			break
		}
	}
	mu.unlock()
}

// lazy_consts_force_all runs every pending const pass of state ST (before a
// thread start under it).
fn lazy_consts_force_all(st &ProgramState) {
	if isnil(st) || st.lazy_consts_pending.len == 0 {
		return
	}
	mut mu := lazy_consts_pending_mu
	mu.lock()
	pend := st.lazy_consts_pending.clone()
	mu.unlock()
	for p in pend {
		scope_consts_force(p)
	}
}

// const_lazy_why names, under CX_START_TRACE=1, why a const pass is not
// deferred (a `const lazy refused` mark: the module and the refusing const,
// def or name) and answers false — the reason a lazy const pass stays eager
// is otherwise unseen (cx-core-code#378 P2).
fn const_lazy_why(mod &Module, why string) bool {
	if start_trace {
		start_trace_mark('const lazy refused', '${mod.name} ${why}', start_trace_t())
	}
	return false
}

// g_lazy_spawned: the program has spawned a thread (scope_copy_for_spawn sets
// it, once, before the first spawn and before it runs every pending const
// pass). From then on nothing is deferred (lazy_defer_ok), so a const pass
// only ever runs while the program is one thread (REVIEW-378 R1).
__global g_lazy_spawned = false

// lazy_defer_ok answers whether a load ENV binds may be deferred to its first
// read (an import, cx-core-code#378 P1; a const pass, P2): only while the
// program is one thread (R1), and only when ENV runs under no evaluation
// budget — a deferred load runs with no budget, as the eager load at that
// [?lib] would have, and is never charged to (or refused by) a budget that
// has moved on (REVIEW-378 R3, DECIDE-1).
// lazy_before_thread_start: every thread start that can reach a module scope
// calls this first (scope_copy_for_spawn for [?async] / [?worker] / tasks, and
// the native backend's pool and async threads, REVIEW-378 (2) R1): the program
// is marked spawned and every pending const pass runs while it is still one
// thread. ST is the state the thread starts under (nil: a thread that reaches
// no module scope): its pending passes run — the threads of one state reach no
// module scope of another, and a state inside a program defers no pass
// (lazy_consts_defer_ok) — https://github.com/cx-home/cx-core-code/issues/453.
fn lazy_before_thread_start(st &ProgramState) {
	g_lazy_spawned = true
	lazy_consts_force_all(st)
}

// lazy_consts_defer_ok: a const pass waits for its first read only in a
// program's own state (new_env). The state of an evaluation inside a program
// ([$cx:eval], a query sandbox: new_sandbox_env) binds its consts at [?lib]:
// a value it answers can carry its module scope to a thread the enclosing
// program starts, and that thread start runs the enclosing state's passes
// alone.
@[inline]
fn lazy_consts_defer_ok(env &MatchEnv) bool {
	return lazy_defer_ok(env) && !isnil(env.state) && env.state.lazy_program
}

@[inline]
fn lazy_defer_ok(env &MatchEnv) bool {
	return !g_lazy_spawned && isnil(env.eval_budget)
}
