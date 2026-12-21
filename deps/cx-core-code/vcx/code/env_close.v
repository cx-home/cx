module code

import cx

// ── env teardown: what a finished program leaves reachable (#1597) ──────────
//
// The connector shard graded 591 cases in ONE process and paid 0.8 s for the
// first and 12–25 s for the last, RSS 0.83 → 6.34 GB. Measured with a forced
// collection between cases: every `[?lib 'cx-platform/connector']` load in a
// fresh env left ~13 MB of the finished env's object graph MARKED by `-gc e`'s
// collector — the parsed module (its defs' bodies, the module scope, the
// closures that point back at it), roughly forty times the module's source
// bytes — while `-gc boehm` freed it and walked the same 591 cases flat at
// ~80 ms each. Emptying the finished env's own containers before it died made
// the same load flat under `-gc e` too, which names the mechanism: the graph
// is reached THROUGH the dead env, not through any process-global table.
//
// How a dead env stays reachable to a precise-heap, conservative-root
// collector: vgc zero-fills only the bytes an allocation asked for, so a
// recycled slot keeps the previous occupant's words in its tail, and the
// marker scans whole slots conservatively — a live object born in a slot a
// dead env's object used to occupy carries that env's pointers, and a dead
// env carries the one before it. A module scope is one strongly connected
// component (`Scope.closures[*].defining_scope` is the scope), so one such
// word into any part of it keeps all of it. Boehm zero-fills on allocation
// and has no such tails.
//
// `close` is the owner's word that the program has FINISHED: it empties the
// env's shell (frames, the frame pool, the root scope, the closure table, the
// program-scoped registries) and BREAKS the cycles inside the module graph
// (every module's defs/consts, every module scope's closures/bindings), so a
// stale word into any of them reaches a few empty maps rather than the
// module. It changes no semantics: nothing reads a finished env. It refuses
// to touch an env that still has live work — a worker not done, a
// concurrent future not settled, a served listener — because those read the
// program's scopes on their own threads; such an env is left as it was.
//
// Callers: the CLI / C-ABI program run (`eval_code`, after its exit drains),
// the fixtures grader and the profile gate (one env per case, hundreds of
// cases per process). A long-lived evaluator that evaluates many programs
// calls it when each finishes.

// close tears a FINISHED env down. Safe to call once per env; a second call is
// a no-op on the already-empty shell. Returns false when the env still has
// live work and was left untouched.
pub fn (mut env MatchEnv) close() bool {
	if env.state != unsafe { nil } && env.state.has_live_work() {
		return false
	}
	// the frame chain, then the pool's free frames
	mut fr := env.frame
	for fr != unsafe { nil } {
		next := fr.parent
		frame_scrub(fr)
		fr = next
	}
	if env.frame_pool != unsafe { nil } {
		mut pool := env.frame_pool
		for f in pool.free {
			frame_scrub(f)
		}
		pool.free = []&Frame{}
	}
	scope_scrub(env.scope)
	scope_scrub(env.cur_defining_scope)
	env.closures = map[string]&Closure{}
	env.closures_shared = false
	env.dyn_context = []cx.MapEntry{}
	env.current_worker = unsafe { nil }
	env.current_future = unsafe { nil }
	env.eval_budget = unsafe { nil }
	if env.state != unsafe { nil } {
		env.state.close_program_scope()
	}
	return true
}

fn frame_scrub(fr &Frame) {
	if fr == unsafe { nil } {
		return
	}
	mut f := unsafe { fr }
	f.reset()
	f.scope = unsafe { nil }
}

fn scope_scrub(sc &Scope) {
	if sc == unsafe { nil } {
		return
	}
	mut s := unsafe { sc }
	s.closures = map[string]&Closure{}
	s.bindings = map[string]cx.Node{}
	// an alias holds the module it names and the members it has resolved
	// (ScopeAlias.hits): another module's closures, reached from here
	// (cx-core-code#471)
	s.aliases = map[string]ScopeAlias{}
	s.gen++
	s.predeclared_defs = map[string]&cx.DefNode{}
	s.predeclared_by_name = map[string]&cx.DefNode{}
	s.parent = unsafe { nil }
	// a scrubbed scope has no const pass left to run (cx-core-code#453)
	s.lazy_consts = unsafe { nil }
}

fn module_scrub(m &Module) {
	if m == unsafe { nil } {
		return
	}
	mut mm := unsafe { m }
	mm.defs = map[string]cx.DefNode{}
	mm.heads = map[string]&DefHead{}
	mm.rest = unsafe { nil }
	mm.consts = map[string]cx.ConstNode{}
	mm.libs = []cx.LibNode{}
	mm.const_order = []string{}
	mm.source = ''
	scope_scrub(mm.scope)
	mm.scope = unsafe { nil }
}

// has_live_work answers whether anything of this program still runs on its
// own thread — the one condition under which a teardown is not safe.
fn (mut s ProgramState) has_live_work() bool {
	mut live := false
	s.workers_lock.rlock()
	for _, rec in s.workers {
		if !rec.done {
			live = true
			break
		}
	}
	s.workers_lock.runlock()
	if live {
		return true
	}
	s.futures_lock.rlock()
	for _, f in s.futures {
		if f.concurrent && f.state !in ['done', 'failed', 'cancelled'] {
			live = true
			break
		}
	}
	s.futures_lock.runlock()
	if live {
		return true
	}
	s.services_lock.rlock()
	live = s.services.len > 0
	s.services_lock.runlock()
	return live
}

// close_program_scope empties the program-scoped state: the module table with
// every module and module scope it holds (the cycles broken first), and the
// registries whose values carry closures or documents.
fn (mut s ProgramState) close_program_scope() {
	s.module_table_lock.lock()
	for _, m in s.module_table.modules {
		module_scrub(m)
	}
	for _, m in s.module_table.alias_modules {
		module_scrub(m)
	}
	for _, sc in s.module_table.module_scopes {
		scope_scrub(sc)
	}
	s.module_table = new_module_table()
	s.module_table_lock.unlock()
	mut lmu := lazy_consts_pending_mu
	lmu.lock()
	s.lazy_consts_pending = []&Scope{}
	lmu.unlock()

	s.cb_state_lock.lock()
	s.cb_state = map[string]CbStateRecord{}
	s.cb_state_lock.unlock()
	s.rate_state_lock.lock()
	s.rate_state = map[string]RateStateRecord{}
	s.rate_state_lock.unlock()
	s.bulkhead_state_lock.lock()
	s.bulkhead_state = map[string]BulkheadStateRecord{}
	s.bulkhead_state_lock.unlock()
	s.channels_lock.lock()
	s.channels = map[string]&ChannelRecord{}
	s.channel_decls = map[string]int{}
	s.channels_lock.unlock()
	s.workers_lock.lock()
	s.workers = map[string]&WorkerRecord{}
	s.workers_lock.unlock()
	s.futures_lock.lock()
	s.futures = map[string]&FutureRecord{}
	s.futures_lock.unlock()
	s.closeables_lock.lock()
	s.closeables = map[string]&CloseableRecord{}
	s.close_log = []string{}
	s.closeables_lock.unlock()
	s.iter_closures_lock.lock()
	s.iter_any_scope = unsafe { nil }
	s.iter_closures_lock.unlock()
	s.idem_records_lock.lock()
	s.idem_records = map[string]IdemRecord{}
	s.idem_records_lock.unlock()
	if s.memo_results_lock != unsafe { nil } {
		s.memo_results_lock.lock()
		s.memo_results = map[string]cx.Node{}
		s.memo_images = map[string]MemoImage{}
		s.memo_images_bytes = 0
		s.memo_images_seen = map[string]bool{}
		s.memo_results_lock.unlock()
	}
	s.slice_literals_lock.lock()
	s.slice_literals = map[string][]cx.SliceAxis{}
	s.slice_literals_lock.unlock()
	s.schema_registry_lock.lock()
	s.schema_scope = []SchemaScopeEntry{}
	s.schema_bindings = map[string]string{}
	s.schema_contents = map[string]string{}
	s.schema_registry_lock.unlock()
	s.scheduler_tasks_lock.lock()
	s.scheduler_tasks = map[int]&TaskRecord{}
	s.scheduler_tasks_lock.unlock()
}
