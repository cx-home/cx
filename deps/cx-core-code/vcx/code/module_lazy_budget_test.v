module code

import cx
import os

// REVIEW-378 R3 (cx-core-code#378, DECIDE-1): a bundled module bound by
// [?lib] in an env under an evaluation budget is loaded there, eagerly, and
// charged to that budget as before; only an env with no budget defers its
// imports and its const pass. Before: the LazyImport / LazyConsts kept the
// [?lib]'s budget and ran under it at the first read, so a read after that
// budget had tripped (the trip latches) panicked CXER0212 in a program that
// did nothing wrong.
//
// The module is a registered bundled text (loaded heads-only, as a product's
// is): one [?lib] by name (a lazy import) and one pure [?const] that reads it
// (a lazy const pass).
const mlb_name = 'cx-stdlib/zz-lazy-budget-378'

const mlb_text = "[?lib 'cx-stdlib/strings' as=s]
[?const greeting [\$s:upper \"ab\"]]
[?def get scope=public pure [returns string] () [\$concat \$greeting [\$s:lower \"CD\"]]]
"

fn mlb_registered() {
	if mlb_name !in g_product_source_names {
		register_bundled_source(mlb_name, mlb_text) or { panic(err) }
	}
}

fn mlb_eval(src string, mut env MatchEnv) string {
	prog := cx.parse_program(src) or { panic('parse ${src}: ${err}') }
	r := eval(prog.body, mut env) or { return 'err: ${err.msg()}' }
	return render_canonical(r)
}

// the answer with no budget anywhere: the reference
fn test_lazy_budget_reference_answer() {
	mlb_registered()
	mut env := new_env()
	mlb_eval("[?lib '${mlb_name}' as=z]", mut env)
	got := mlb_eval('[\$z:get]', mut env)
	assert got.contains('ABcd'), got
}

// [?lib] under a budget, the budget trips, the first read runs outside it
fn test_lazy_budget_import_bound_under_a_tripped_budget_reads_after_it() {
	mlb_registered()
	mut env := new_env()
	mut b := arm_eval_budget(mut env, 0, 0)
	mlb_eval("[?lib '${mlb_name}' as=z]", mut env)
	// the budget of an evaluation that has ended: tripped (it latches), and
	// no longer the env's
	b.tripped_conjunct = 'steps'
	env.eval_budget = unsafe { nil }
	got := mlb_eval('[\$z:get]', mut env)
	assert got.contains('ABcd'), 'a first read after the [?lib] budget tripped answered ${got}'
}

// the predicate itself: no deferral under a budget, none after a spawn
fn test_lazy_budget_defer_ok_only_with_no_budget_and_one_thread() {
	mut env := new_env()
	was := g_lazy_spawned
	g_lazy_spawned = false
	assert lazy_defer_ok(&env)
	arm_eval_budget(mut env, 0, 0)
	assert !lazy_defer_ok(&env)
	env.eval_budget = unsafe { nil }
	g_lazy_spawned = true
	assert !lazy_defer_ok(&env)
	g_lazy_spawned = was
}

// REVIEW-378 R1: a module whose scope is first built AFTER the program
// spawned (here B, imported lazily by A and first read inside 16 [?async]
// bodies at once) binds its consts before it is published — no const pass
// runs while the program has more than one thread (lazy_defer_ok). Every
// worker reads the right values. A race is not red on every base run; this
// holds the answer, and module_lazy_const.v's header holds the rule.
const mlb_b_name = 'cx-stdlib/zz-lazy-spawn-b-378'

const mlb_b_text = "[?lib 'cx-stdlib/strings' as=s]
[?const tag [\$s:upper \"xy\"]]
[?def tagged scope=public pure [returns string] (\$x::string) [\$concat \$tag \$x]]
"

const mlb_a_name = 'cx-stdlib/zz-lazy-spawn-a-378'

const mlb_a_text = "[?lib 'cx-stdlib/zz-lazy-spawn-b-378' as=b]
[?def one scope=public pure [returns string] (\$i::int) [\$b:tagged [\$string \$i]]]
"

fn test_lazy_spawn_module_first_read_on_sixteen_workers() {
	if mlb_b_name !in g_product_source_names {
		register_bundled_source(mlb_b_name, mlb_b_text) or { panic(err) }
		register_bundled_source(mlb_a_name, mlb_a_text) or { panic(err) }
	}
	mut env := new_env()
	mlb_eval("[?lib '${mlb_a_name}' as=a]", mut env)
	got := mlb_eval('[?await-all [?for [in \$i [\$range 1 16]] [yield [?async [\$a:one \$i]]]]]', mut env)
	for i in 1 .. 17 {
		assert got.contains('XY${i}'), 'worker ${i}: ${got}'
	}
	assert g_lazy_spawned, 'an [?async] marks the program spawned'
}

// REVIEW-378 R5: a refusal raised by a def, a command or a const of a lazily
// loaded bundled module names what the eager load names. The bundled stdlib
// is read positionless (RULED: 1545-a: no line inside a bundled text, the
// call site's position instead), so "names" is the module, the def's or the
// const's name and the refusal code. The eager reference is the same text
// loaded from a file (a writer's file loads whole: no lazy piece applies).
const mlb_bad_cmd_name = 'cx-stdlib/zz-lazy-bad-cmd-378'

const mlb_bad_cmd_text = "[?def push scope=public [effects [nosuchcap]] () 1]
"

const mlb_bad_pure_name = 'cx-stdlib/zz-lazy-bad-pure-378'

const mlb_bad_pure_text = "[?lib 'cx-stdlib/io' as=io]
[?def peek scope=public pure [returns string] () [\$io:read-file \"x\"]]
"

const mlb_bad_const_name = 'cx-stdlib/zz-lazy-bad-const-378'

const mlb_bad_const_text = "[?const ratio [\$div 1 0]]
[?def get scope=public pure [returns int] () \$ratio]
"

fn mlb_reg(name string, text string) {
	if name !in g_product_source_names {
		register_bundled_source(name, text) or { panic(err) }
	}
}

// the same text as a writer's file: the eager reference
fn mlb_file(tag string, text string) string {
	p := os.join_path(os.temp_dir(), 'mlb-378-${os.getpid()}-${tag}.cx')
	os.write_file(p, text) or { panic(err) }
	return p
}

// evaluate under every capability (a writer's file needs read), then back to
// the test process's default (none granted)
fn mlb_eval_all_caps(src string, mut env MatchEnv) string {
	caps_set_all()
	defer {
		caps_set_empty()
	}
	return mlb_eval(src, mut env)
}

// a command whose [effects] names no capability: refused at [?lib], by code
// and def name, as the eager load refuses it
fn test_lazy_command_contract_refused_at_lib_as_eager() {
	mlb_reg(mlb_bad_cmd_name, mlb_bad_cmd_text)
	mut env := new_env()
	got := mlb_eval("[?lib '${mlb_bad_cmd_name}' as=z]", mut env)
	mut env2 := new_env()
	want := mlb_eval_all_caps("[?lib '${mlb_file('cmd', mlb_bad_cmd_text)}' as=z]", mut env2)
	assert got.contains('CXER0274') && got.contains('`push`'), got
	assert want.contains('CXER0274') && want.contains('`push`'), want
}

// a pure def whose body reaches an effect: a heads-only module checks a def's
// purity as it builds it (cx-private#1977), and the refusal names the module
// and the def, as the eager load's does
fn test_lazy_def_purity_refusal_names_module_and_def() {
	mlb_reg(mlb_bad_pure_name, mlb_bad_pure_text)
	mut t := new_seeded_module_table()
	t.compact_bundled = true
	src := t.registered_sources[mlb_bad_pure_name] or { panic('no source') }
	m := load_module(src, mlb_bad_pure_name, mut t) or { panic(err) }
	def := m.def_full('peek') or { panic('no peek') }
	module_def_purity_check(m, &def) or {
		assert err.msg().contains(mlb_bad_pure_name), err.msg()
		assert err.msg().contains('peek'), err.msg()
		mut env2 := new_env()
		want := mlb_eval_all_caps("[?lib '${mlb_file('pure', mlb_bad_pure_text)}' as=z]", mut env2)
		println('R5 pure: lazy ${err.msg()} | eager ${want}')
		assert want.contains('CXER0233'), want
		return
	}
	assert false, 'a pure def reaching io:read-file passed the purity check'
}

// a const whose value is an error: the first read answers what the eager
// load's const pass binds (the same error value, the same position)
fn test_lazy_const_error_reads_as_eager() {
	mlb_reg(mlb_bad_const_name, mlb_bad_const_text)
	mut env := new_env()
	a := mlb_eval("[?lib '${mlb_bad_const_name}' as=z]", mut env)
	b := mlb_eval('[\$z:get]', mut env)
	mut env2 := new_env()
	wa := mlb_eval_all_caps("[?lib '${mlb_file('const', mlb_bad_const_text)}' as=z]", mut env2)
	wb := mlb_eval_all_caps('[\$z:get]', mut env2)
	println('R5 const: lazy ${a} ${b} | eager ${wa} ${wb}')
	assert b.contains('division by zero'), b
	// the same error value by code and message; the position and module= are
	// not compared: a bundled text is read positionless (RULED: 1545-a, the
	// call site's position) and only a writer's file carries module=<path>
	assert mlb_err_core(b) == mlb_err_core(wb), 'lazy ${b} eager ${wb}'
	// and the WHOLE answer, position included, against the same bundled text
	// loaded eagerly (deferral off: the program counts as spawned, so no lazy
	// piece applies; its own registered name, so no loaded module is reused)
	mlb_reg(mlb_bad_const_eager_name, mlb_bad_const_text)
	was := g_lazy_spawned
	g_lazy_spawned = true
	mut env3 := new_env()
	ea := mlb_eval("[?lib '${mlb_bad_const_eager_name}' as=z]", mut env3)
	eb := mlb_eval('[\$z:get]', mut env3)
	g_lazy_spawned = was
	println('R5 const: lazy bundled ${a} ${b} | eager bundled ${ea} ${eb}')
	assert b == eb, 'lazy bundled ${b} eager bundled ${eb}'
}

const mlb_bad_const_eager_name = 'cx-stdlib/zz-lazy-bad-const-eager-378'

// mlb_err_core — an [err …] rendering's code and message, without at= / module=
fn mlb_err_core(s string) string {
	ec := s.all_after('code=').all_before(' ')
	msg := s.all_after("message='").all_before("'")
	return '${ec} ${msg}'
}

// REVIEW-378 (smaller): an unaliased `cx:` member reached by a const body is
// admitted when pure (cx:select) and refused when impure (cx:eval); an
// unaliased prefix that is not `cx` is refused (one scope lookup answers all)
fn test_const_unread_cx_member_pure_and_impure() {
	mut todo := []UnreadTodo{}
	assert const_unread_name_ok(unsafe { nil }, unsafe { nil }, 'cx:select', mut todo)
	assert !const_unread_name_ok(unsafe { nil }, unsafe { nil }, 'cx:eval', mut todo)
	assert !const_unread_name_ok(unsafe { nil }, unsafe { nil }, 'zz:select', mut todo)
	assert todo.len == 0
}

// REVIEW-378 (2) R1: every thread start that can reach a module scope (the
// spawn copy, the native pool and async threads) first runs
// lazy_before_thread_start: the program is marked spawned and no const pass is
// left pending for a second thread to run beside another
fn test_lazy_before_thread_start_runs_every_pending_const_pass() {
	mlb_registered()
	was := g_lazy_spawned
	g_lazy_spawned = false
	mut env := new_env()
	mlb_eval("[?lib '${mlb_name}' as=zt]", mut env)
	lazy_before_thread_start(env.state)
	assert g_lazy_spawned
	assert env.state.lazy_consts_pending.len == 0, 'a const pass still pending after the thread-start helper'
	got := mlb_eval('[\$zt:get]', mut env)
	assert got.contains('ABcd'), got
	g_lazy_spawned = was
}
