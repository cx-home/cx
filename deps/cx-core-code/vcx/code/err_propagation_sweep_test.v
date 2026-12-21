module code

import cx
import os

// err_propagation_sweep_test.v — cx-private#1838: the ONE error-propagation
// rule (code.md §9.2, ERR-PROP-1) as a sweep the evaluator cannot outgrow.
//
// An err is a value that cannot be lost: an `[err …]` reaching any position a
// form consumes propagates AS ITSELF — the same value, its own @code — unless
// the form is a named handler. The rule is enforced centrally (eval_call checks
// every evaluated argument before any dispatch), so these rows do not test a
// verb; they test that NO registered callable escapes the check: every core
// builtin the purity table classifies and every def of every bundled stdlib
// module, called with a constructed err in each argument position (alone,
// first, last), must answer that err. A new verb that drops, re-blames or
// coerces an err fails here by name.
//
// The stdlib half — every def of every bundled module, each probe in a fresh
// env that loads its module again — runs in err_sweep_shards (4) CHILD
// PROCESSES of this test binary, all at once (cx-private#1917). One file of
// both halves ran 390 s of test-vcx-code's 472 s wall; four shard FILES then
// carried it in parallel, but every in-module test file is a full compile of
// module code (94 s each on a loaded tick, -usecache sharing nothing between
// them), so the shards are processes of one compile instead. A child runs with
// CX_ERR_SWEEP_SHARD=<k> (1-based; that is also how to re-run one shard by
// hand) and the runner fails naming every child that failed; its output prints
// on this step's own. err_sweep_stdlib_shard (below) is the one rule that
// assigns a probe to a shard: probe g, numbered over the whole roster, is shard
// g mod 4's, so the four together sweep every probe exactly once.
//
// The three value predicates that READ an err (`is-err`, `kind-of`, `is-kind`)
// are the §9.2 exemptions and are skipped by name; the directives' positions
// (sources, subjects, accumulators, counts, conditions, constructions) are the
// corpus's `program-1838-rule-*` cases, walked and compiled.

const sweep_exempt = ['is-err', 'kind-of', 'is-kind']

// sweep_shapes is the argument lists an err is tried in: alone, first of two,
// last of two, last of three — the arities the core builtins and stdlib defs
// take, so an arity refusal raised AHEAD of the operand check would show up.
// `and` / `or` short-circuit (code.md §6.5, #1713): an operand after the
// deciding one is never evaluated, so it never REACHES the form (§9.2) — the
// probe's neighbours must not decide: 0 beside `or`, 1 beside `and` and every
// other verb.
fn sweep_shapes(name string) []string {
	n := if name == 'or' { '0' } else { '1' }
	return ['${sweep_err}', '${sweep_err} ${n}', '${n} ${sweep_err}', '${n} ${n} ${sweep_err}']
}

const err_sweep_shard_env = 'CX_ERR_SWEEP_SHARD'

// sweep_stdlib_shard_here grades one stdlib shard (1-based) in this process —
// the whole body each err_propagation_sweep_stdlib_<k>_test.v file had.
fn sweep_stdlib_shard_here(k int) {
	assert k >= 1 && k <= err_sweep_shards, '${err_sweep_shard_env}=${k}: the shards are 1..${err_sweep_shards}'
	loaded, swept, violations := err_sweep_stdlib_shard(k - 1)
	assert loaded >= 10, 'shard ${k}: only ${loaded} bundled modules loaded — the stdlib roster is the input and it is not that small'
	assert violations.len == 0, '${violations.len} stdlib def call(s) lost an err argument (code.md §9.2 ERR-PROP-1, cx-private#1838; shard ${k}: ${swept} swept over ${loaded} modules):\n${violations.join('\n')}'
}

fn test_every_stdlib_def_answers_an_err_argument_as_itself() {
	one := os.getenv(err_sweep_shard_env)
	if one != '' {
		sweep_stdlib_shard_here(one.int())
		return
	}
	exe := os.executable()
	mut env := os.environ()
	mut procs := []&os.Process{}
	for k in 1 .. err_sweep_shards + 1 {
		env[err_sweep_shard_env] = '${k}'
		mut p := os.new_process(exe)
		p.set_environment(env)
		p.run()
		procs << p
	}
	mut failed := []string{}
	for i, mut p in procs {
		p.wait()
		rc := p.code
		p.close()
		if rc != 0 {
			failed << 'stdlib shard ${i + 1} (exit ${rc})'
		}
	}
	assert failed.len == 0, 'err-propagation sweep children failed: ${failed.join(', ')} — their own output above names the calls'
}

fn test_every_core_builtin_answers_an_err_argument_as_itself() {
	if os.getenv(err_sweep_shard_env) != '' {
		return
	}
	mut names := builtin_purity_rows_map().keys()
	names << 'present'
	names << 'any'
	names << 'every'
	names.sort()
	mut violations := []string{}
	mut swept := 0
	for name in names {
		if name in sweep_exempt {
			continue
		}
		for args in sweep_shapes(name) {
			swept++
			ok, why := sweep_answer('[\$${name} ${args}]')
			if !ok {
				violations << '[\$${name} ${args}] -> ${why}'
			}
		}
	}
	assert swept > 400, 'the sweep saw only ${swept} core-builtin calls — the purity table is the roster and it is not that small'
	assert violations.len == 0, '${violations.len} core builtin call(s) lost an err argument (code.md §9.2 ERR-PROP-1, cx-private#1838):\n${violations.join('\n')}'
}

// ── The sweep's probe, roster and partition (was err_sweep.v) ───────────────
//
// They lived in a non-test file, err_sweep.v, while the stdlib half was four
// shard test files (`v test` compiles each _test.v alone with the module, so
// the shards could not share one copy of the rule otherwise) — which compiled
// them into every cx binary for nothing. Since cx-private#1917 the shards are
// child processes of this one file, so the rule lives here, beside its only
// caller.

// sweep_err is the probe err every swept call is given.
const sweep_err = "[err code='x:probe' message='the original']"

// sweep_answer evaluates one program and reports whether its answer is the
// probe err itself (by @code). A raised refusal counts as a loss too: the
// rule says the err is ANSWERED, not replaced by a fresh refusal.
fn sweep_answer(src string) (bool, string) {
	prog := cx.parse_program(src) or { return false, 'parse: ${err}' }
	mut env := new_env()
	n := eval(prog.body, mut env) or { return false, 'raised: ${err}' }
	v := meta_unwrap(n)
	if is_err_value(v) && err_code_of(v) == 'x:probe' {
		return true, ''
	}
	return false, 'answered: ${v.str()#[..160]}'
}

// err_sweep_shards is how many child processes the stdlib half is split over.
const err_sweep_shards = 4

// err_sweep_roster is the bundled module roster the stdlib half sweeps, sorted
// so a shard's share does not depend on the registration order.
fn err_sweep_roster() []string {
	mut modules := bundled_stdlib_names()
	for n in embedded_bundled_names() {
		if n !in modules {
			modules << n
		}
	}
	modules.sort()
	return modules
}

// err_sweep_stdlib_shard runs the stdlib half's share of shard k (0-based) of
// err_sweep_shards: every def of every module, called with the probe err in
// each parameter position (every other slot a 1), numbered in roster, def-name
// and position order — probe g is shard g mod err_sweep_shards's. The share is
// by PROBE, not by module: one module's probes were 435 s of the 450 s half
// (each probe loads its module again in a fresh env, so a def's answer never
// sees another probe's state), and a split by module left that in one file.
// It answers (loaded, swept, violations).
fn err_sweep_stdlib_shard(k int) (int, int, []string) {
	mut violations := []string{}
	mut swept := 0
	mut loaded := 0
	mut g := 0
	for mname in err_sweep_roster() {
		alias := mname.all_after_last('/')
		lib := '[?lib "${mname}"]'
		// Load once to read the module's def roster.
		prog := cx.parse_program('${lib}\n:ok') or { continue }
		mut env := new_env()
		eval(prog.body, mut env) or { continue }
		mod := env.state.module_alias_get(alias) or { continue }
		loaded++
		mut defs := mod.def_names()
		defs.sort()
		for dname in defs {
			d := mod.def_full(dname) or { continue }
			if d.params.len == 0 {
				continue
			}
			for pos in 0 .. d.params.len {
				mine := g % err_sweep_shards == k
				g++
				if !mine {
					continue
				}
				mut parts := []string{}
				for i in 0 .. d.params.len {
					parts << if i == pos { sweep_err } else { '1' }
				}
				swept++
				ok, why := sweep_answer('${lib}\n[\$${alias}:${dname} ${parts.join(' ')}]')
				if !ok {
					violations << '[\$${alias}:${dname} ${parts.join(' ')}] -> ${why}'
				}
			}
		}
	}
	return loaded, swept, violations
}
