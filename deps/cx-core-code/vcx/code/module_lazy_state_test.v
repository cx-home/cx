module code

import cx

// https://github.com/cx-home/cx-core-code/issues/453: a deferred const pass
// (cx-core-code#378 P2) belongs to the program state that loaded the module.
// Before: every pending pass sat in one process-wide list, which (1) kept the
// env of a program that never read a const of the module reachable for the
// life of the process (env_retention_test: ~1 MB an unclosed connector env),
// and (2) was run whole — the passes of closed and of unrelated envs too — at
// the first thread start of ANY env.
const mls_name = 'cx-stdlib/zz-lazy-state-453'

const mls_text = "[?lib 'cx-stdlib/strings' as=s]
[?const greeting [\$s:upper \"ab\"]]
[?def get scope=public pure [returns string] () [\$concat \$greeting [\$s:lower \"CD\"]]]
"

const mls_spawn = '[?await-all [?for [in \$i [\$range 1 2]] [yield [?async \$i]]]]'

fn mls_registered() {
	if mls_name !in g_product_source_names {
		register_bundled_source(mls_name, mls_text) or { panic(err) }
	}
}

fn mls_eval(src string, mut env MatchEnv) string {
	prog := cx.parse_program(src) or { panic('parse ${src}: ${err}') }
	r := eval(prog.body, mut env) or { return 'err: ${err.msg()}' }
	return render_canonical(r)
}

// mls_pending — the LazyConsts of ENV's scope of the test module while its
// pass is pending; nil when the module's consts are bound
fn mls_pending(env &MatchEnv) &LazyConsts {
	for _, sc in env.state.module_table.module_scopes {
		if scope_consts_pending(sc) && sc.lazy_consts.mod.name == mls_name {
			return sc.lazy_consts
		}
	}
	return unsafe { nil }
}

fn mls_ran(lc &LazyConsts) bool {
	return C.atomic_load_ptr(unsafe { voidptr(&lc.done) }) != unsafe { nil }
}

// env A loads the module, reads no const and is closed; env B starts a
// thread. A's pass must not run: its scope and state are scrubbed.
fn test_a_closed_envs_const_pass_is_not_run_by_another_envs_thread_start() {
	mls_registered()
	was := g_lazy_spawned
	g_lazy_spawned = false
	mut a := new_env()
	mls_eval("[?lib '${mls_name}' as=z]", mut a)
	lc := mls_pending(&a)
	assert !isnil(lc), 'the const pass of ${mls_name} was not deferred'
	assert a.close()
	mut b := new_env()
	got := mls_eval(mls_spawn, mut b)
	assert got.contains('1') && got.contains('2'), got
	assert g_lazy_spawned
	assert !mls_ran(lc), "a closed env's const pass was run by another env's thread start"
	g_lazy_spawned = was
}

// env A (live, not closed) holds a pending pass; env B starts a thread. B's
// threads reach no scope of A, so A's pass still waits for A's first read —
// and A's own thread start runs it.
fn test_a_thread_start_runs_the_pending_passes_of_its_own_state_alone() {
	mls_registered()
	was := g_lazy_spawned
	g_lazy_spawned = false
	mut a := new_env()
	mls_eval("[?lib '${mls_name}' as=z]", mut a)
	lc := mls_pending(&a)
	assert !isnil(lc), 'the const pass of ${mls_name} was not deferred'
	mut b := new_env()
	mls_eval(mls_spawn, mut b)
	assert !mls_ran(lc), "env A's const pass was run by env B's thread start"
	mls_eval(mls_spawn, mut a)
	assert mls_ran(lc), "env A's own thread start left its const pass pending"
	got := mls_eval('[\$z:get]', mut a)
	assert got.contains('ABcd'), got
	g_lazy_spawned = was
}

// an evaluation inside a program (new_sandbox_env: [$cx:eval], a query
// sandbox) defers no const pass: a thread of the enclosing program starts
// under the enclosing state, which does not hold the sandbox's passes.
fn test_a_sandbox_state_defers_no_const_pass() {
	mls_registered()
	was := g_lazy_spawned
	g_lazy_spawned = false
	mut sb := new_sandbox_env()
	mls_eval("[?lib '${mls_name}' as=z]", mut sb)
	assert isnil(mls_pending(&sb)), 'a sandbox state deferred a const pass'
	got := mls_eval('[\$z:get]', mut sb)
	assert got.contains('ABcd'), got
	mut p := new_env()
	mls_eval("[?lib '${mls_name}' as=z]", mut p)
	assert !isnil(mls_pending(&p)), 'a program state no longer defers its const pass'
	g_lazy_spawned = was
}
