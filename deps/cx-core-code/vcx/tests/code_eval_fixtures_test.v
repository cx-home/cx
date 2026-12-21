module main

import cx
import code
import tests.fixtures_grader as grader
import corpus
import os
import testenv
import time
// cx-core-code#72 step 3 (RULED: STREAM-1): `code` embeds no cx-platform/*
// source; the front door registers the package repositories' (connector, sync,
// sso, flow, secrets, ux, agent's) from its module platform_sources, which the
// platform cx imports too — this test composes it the way it does.
import platform_sources as _

// ── The eval lane's DRIVER (#1448, RULED: 1448-a) ────────────────────────────
//
// This file used to be the whole eval lane: `conformance/code.cxd`, every
// module corpus file, `packages/*/*.test.cxd` and the four
// fast-path differs, all in one process. Measured over six post-merge runs
// (2026-09-13/14) it took 16–29 minutes of a `make test` whose next-longest
// test file finished in 4.1, and it was the run's critical path every time.
//
// V's `v test <dir>` compiles and runs each `*_test.v` file as its own process
// and fans THOSE out; the test functions inside one file run serially, in
// declaration order. So the split that reaches the runner's parallel jobs is a
// split into FILES, and the module-corpus walk — the large half, which #1427-c
// spread over conformance/{stdlib,platform,x,xap}/ plus extended.cxd and
// xml_codec.cxd — now lives in shards partitioned by MEASURED per-file cost
// in `vcx/tests/fixtures_grader/fixture_shards.cxd`, each a child process of
// the ONE binary `code_eval_fixtures_shards_test.v` (cx-private#1917).
//
// What stayed here is what `code.cxd` owns: the end-to-end evaluation of every
// fixture in it, the CXER0291 boundary pin, and the four byte-identity differs
// (#1139, #1141, #1237, #1235) — each of which re-evaluates a selected slice of
// code.cxd TWICE in one process and so must see the same parse the main loop
// does. `test_package_fixtures` stays too: it is small and it pins the repo
// root as CWD for the `[?lib]` resolution contract.
//
// The grading loop itself is in `tests.fixtures_grader` — ONE copy, called by
// this file and by every shard. Five runners once answered the `[out-err …]`
// question five ways and 1408-a ended that; a shard with its own copy of the
// loop would re-open the same defect class one level up.
//
// `make fixtures` (scripts/run_fixture_shards.sh) runs this file and every
// shard in parallel under the pipelines' flags and prints the aggregated
// census line — the one-command form the pre-merge pipelines rely on.

// thrown_matches_out_err / out_err_matches — this runner does not carry its own
// reading of the `[out-err …]` channel. Both live in `code`
// (`code/out_err_matches.v`, RULED: 1408-a): the value path pins the TOP-LEVEL
// code by equality and reads a `cause=` token against a `[cause]` descendant;
// the thrown path is R3.12 / audit F-19, unchanged. Five runners used to answer
// this question five ways; they answer it once now.
fn thrown_matches_out_err(msg string, out_err string) bool {
	return grader.thrown_matches_out_err(msg, out_err)
}

// R3.12: the discriminator that closes the false-green — a thrown error only
// satisfies an out-err case when its message carries the expected CXER code.
// The table itself is `code/out_err_matches_test.v`; this row proves THIS
// runner reaches it.
fn test_r312_thrown_error_must_match_out_err() {
	if !runs_here(@FN) {
		return
	}
	assert thrown_matches_out_err('eval: no arm matched cx-err:CXER0100 at …', 'cx-err:CXER0100')
	assert !thrown_matches_out_err('boom cx-err:CXER0271 caps', 'cx-err:CXER0100')
	assert !thrown_matches_out_err('anything', '')
}

// 1408-a: the value path is the shared grader too — a wrapped err answers a
// different case than its cause does.
fn test_out_err_value_path_pins_the_top_level_code() {
	if !runs_here(@FN) {
		return
	}
	wrapped := "[err code=cx-err:CXER5306 message='E_OIDC_TOKEN_EXCHANGE_FAILED: the token POST did not complete' [cause [err code=cx-err:CXER0271 message='E_CAP_DENIED: net']]]"
	assert code.out_err_matches(wrapped, 'cx-err:CXER5306')
	assert code.out_err_matches(wrapped, 'cx-err:CXER5306 cause=cx-err:CXER0271')
	assert !code.out_err_matches(wrapped, 'cx-err:CXER0271')
}

// ── End-to-end fixture-evaluation test ───────────────────────────────────────
//
// Runs EVERY fixture in conformance/code.cxd through parse → eval, and
// compares the result against the fixture's declared output. There is no
// whitelist: a fixture that is spec-inconsistent or depends on an
// unimplemented feature / absent module FAILS the gate until fixed.
//
// Comparison is shape-based: the actual result is rendered via
// code.render_canonical — the ONE §11.1a EV-RESULT-IMAGE owner
// (stream 22 W1) — then compared to the fixture's out_text /
// out_multiset / out_err (whitespace-normalised).

// Fixture code reads repo files by repo-root-relative path (xap-dist's
// registry/store, packages/gtin/…, market/*.feature.cxd), so the repo
// root is pinned as the process CWD once for the whole file — the same
// [?lib]-resolution contract test_package_fixtures states. Without this the
// eight path-consuming xap-dist cases fail from any other invoking CWD (#377).
// The first line this step emits names the cx build identity (#1432).
fn testsuite_begin() {
	grader.begin('code.cxd + packages + the fast-path differs')
}

// ── The file runs in seven processes (cx-private#1917) ────────────────────────
//
// One compile, several processes of this test binary at once: three each run one
// of the long tests and the fourth runs the rest. Measured on one tree, the
// file was 540 s on one core and 234 + 135 + 133 s of it was three tests —
// test_connector_package_fixtures, test_match_multiarm_fastpath_byte_identity
// and test_fn_capture_byte_identity — with code.cxd's whole walk 8 s; it was
// test-vcx-suite's wall (563 s of 705). Every test builds its own envs and the
// per-case process state (the manual clock, argv, the grant, the effect trace)
// is per process, so a test answers in a child exactly as it did in the one
// process. A child's failures print on this step's own output; the runner's
// process fails when a child does, naming it. CX_CODE_FIXTURE_PARTS=1 runs the
// file in one process, as before.
//
// test_connector_package_fixtures was then the wall (~200 s in its child): it
// runs as three children, each grading a third of the connector packages
// (share_files — dealt longest-first by corpus bytes, so order-pipeline, a
// third of the time, is graded alone), and test_for_pattern_fastpath_byte_
// identity (84 s of the `rest` child's ~155 s) has its own child. Measured
// at load 230: connectors in two shares 72 + 125 s, fn capture 20 s, match
// multiarm 32 s, the rest 152 s.
const file_part_env = 'CX_CODE_FIXTURE_PART'

const file_part_long = ['test_connector_package_fixtures', 'test_match_multiarm_fastpath_byte_identity',
	'test_fn_capture_byte_identity', 'test_for_pattern_fastpath_byte_identity']

// file_part_shares: how many children a long test is spread over (a child's
// part is then "<test>:<k>/<n>").
const file_part_shares = {
	'test_connector_package_fixtures': 3
}

const file_part_rest = 'rest'

// in_one_process: CX_CODE_FIXTURE_PARTS=1 keeps every test in the runner's process.
fn in_one_process() bool {
	return os.getenv('CX_CODE_FIXTURE_PARTS') == '1'
}

// runs_here answers whether test `name` runs in this process: in a child, the
// one long test it was started for, or every other test in the `rest` child;
// in the runner's process, none — unless the file runs in one process.
fn runs_here(name string) bool {
	part := os.getenv(file_part_env)
	if part == '' {
		return in_one_process()
	}
	if part == file_part_rest {
		return name !in file_part_long
	}
	return part == name || part.starts_with('${name}:')
}

// part_share answers this child's share (k of n, 1-based) of a long test
// spread over several children; 1 of 1 anywhere else.
fn part_share(name string) (int, int) {
	part := os.getenv(file_part_env)
	if !part.starts_with('${name}:') {
		return 1, 1
	}
	kn := part.all_after('${name}:').split('/')
	if kn.len != 2 {
		return 1, 1
	}
	return kn[0].int(), kn[1].int()
}

// share_files deals `files` longest-first (by byte size) onto n shares, each
// to the share with the fewest bytes so far, and answers share k (1-based),
// sorted.
fn share_files(files []string, k int, n int) []string {
	if n <= 1 {
		return files
	}
	mut sized := files.map(it)
	sized.sort_with_compare(fn (a &string, b &string) int {
		sa := os.file_size(*a)
		sb := os.file_size(*b)
		if sa != sb {
			return if sa > sb { -1 } else { 1 }
		}
		return compare_strings(a, b)
	})
	mut load := []u64{len: n}
	mut owner := map[string]int{}
	for f in sized {
		mut best := 0
		for i in 1 .. n {
			if load[i] < load[best] {
				best = i
			}
		}
		load[best] += os.file_size(f)
		owner[f] = best + 1
	}
	return files.filter(owner[it] == k)
}

fn test_the_file_runs_in_seven_processes() {
	if os.getenv(file_part_env) != '' || in_one_process() {
		return
	}
	exe := os.executable()
	mut parts := []string{}
	for long in file_part_long {
		n := file_part_shares[long] or { 1 }
		if n <= 1 {
			parts << long
			continue
		}
		for k in 1 .. n + 1 {
			parts << '${long}:${k}/${n}'
		}
	}
	parts << file_part_rest
	mut env := os.environ()
	mut procs := []&os.Process{}
	for part in parts {
		env[file_part_env] = part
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
			failed << '${parts[i]} (exit ${rc})'
		}
	}
	assert failed.len == 0, 'code_eval_fixtures_test.v parts failed: ${failed.join(', ')} — their own output above names the cases'
}

fn parse_all_fixtures() []corpus.ParsedFixture {
	return grader.parse_all_code_fixtures()
}

fn test_all_code_fixtures_evaluate() {
	if !runs_here(@FN) {
		return
	}
	sw := time.new_stopwatch()
	defer {
		grader.ms_line('fn', 'test_all_code_fixtures_evaluate', '', sw)
	}
	bless, epoch, refusal := grader.bless_mode()
	// I1 epoch re-bless: DISARMED in normal builds (register R3.9) — the
	// epoch is closed; adopting every enforced out-text mismatch now takes
	// an explicit `-d cx_epoch_bless` compile AND CX_BLESS=epoch.
	assert refusal == '', refusal
	// ADVIS-1 (RULED: QUAL-1 (b)): the file is refused before any case runs when
	// its element gate is ungradeable or an advisory case names no open issue.
	suite_refusal := grader.code_suite_refusal()
	assert suite_refusal == '', 'code.cxd: REFUSED — ${suite_refusal}'
	// Runs EVERY fixture in conformance/code.cxd end-to-end (parse -> eval
	// -> render) against the fixture's OWN declared output (out_err /
	// out_multiset / out_text). NO whitelist and NO test-side overrides:
	// a new fixture is covered the moment it lands, and any fixture that
	// is spec-inconsistent or depends on an unimplemented feature / absent
	// module FAILS this gate until it is made spec-consistent. The
	// fixture's declared output is the spec-expected output.
	// gap-264 (cx-private#1818 §45, RULED: GAPS-1): the cases run on a thread
	// with cx's evaluation stack (code.cx_eval_stack_bytes — the stack `cx`
	// itself evaluates on), so a non-tail recursion the CLI admits is admitted
	// here too (program-gap-264-recursion-depth reaches 1000 frames); the
	// verdict is asserted back on the test's own thread.
	t := spawn code_fixtures_evaluate_on_eval_stack(bless, epoch)
	r := t.wait()
	assert r.ran > 0, 'no fixtures ran'
	if !bless && !epoch {
		assert r.enforced == 0
	}
}

struct CodeFixtureRun {
	ran      int
	enforced int
}

// code_fixtures_evaluate_on_eval_stack runs every code.cxd case and reports
// the counts; test_all_code_fixtures_evaluate asserts them. The stack size is
// code.cx_eval_stack_bytes, spelled as the literal spawn_stack takes.
@[spawn_stack: 268435456]
fn code_fixtures_evaluate_on_eval_stack(bless bool, epoch bool) CodeFixtureRun {
	all := parse_all_fixtures()
	mut ran := 0
	mut failures := []string{}
	mut adv_ids := map[string]bool{}
	mut pending := []string{}
	// #1432: the build-identity read at the first recorded failure, once per step.
	mut identity_reported := false
	for f in all {
		if failures.len > 0 && !identity_reported {
			identity_reported = true
			println(grader.cx_build_identity_note('code.cxd'))
		}
		if f.in_code.trim_space() == '' {
			continue
		} // section/header rows carry no program
		// gap-129 (cx-private#1809, RULED: GAPS-1): [file …] inputs are laid
		// down by the module lane (vcx/corpus, `cx corpus`); this lane does
		// not, so a code.cxd case declaring one is refused by name rather than
		// graded with its files ignored.
		if f.files.len > 0 {
			failures << 'code.cxd/${f.id}: declares [file …] inputs, which only the module corpus lane lays down — move the case to its module corpus'
			continue
		}
		// `level=visualization` fixtures are RENDER-spec, not eval: their
		// out-text is the structure recovered by rendering to a diagram and
		// reverse-parsing it (§11.6 gate 9), not an evaluation result. They are
		// validated by code_diagram_roundtrip_test.v (mermaid/svg/png round-trip).
		// Evaluating them here is the wrong harness — skip.
		if f.level == 'visualization' {
			continue
		}
		// Per-case `gate=pending`: a fixture explicitly deferred with a
		// documented reason (e.g. an unbuilt tier-3 surface, or a test of
		// an internal-only invariant unreachable from conformant user
		// code). Tracked, not silently whitelisted — the case carries its
		// reason inline. Excluded from the enforced assertion until the
		// gate is flipped back to enforced.
		if f.gate == 'pending' {
			pending << f.id
			continue
		}
		ran++
		grader.graded_id('code.cxd', f.id)
		// Per-case `gate=advisory` (the TDD expected-red state, SAP migration):
		// the fixture RUNS and a failure is REPORTED but does NOT block the
		// gate — flipped to enforced when its impl lands. Partitioned at the
		// end of the loop by this id->advisory map (mirrors the stdlib runner).
		adv_ids[f.id] = f.gate == 'advisory'
		mut env := code.new_env()
		// sched.md §3.3 loop-construction selector: the conformance harness runs the
		// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
		// without this every test-clock-advance case would answer CXER4970.
		code.sched_set_manual_clock(true)
		// #701: fixture module sources register EXPLICITLY per-env — the
		// production constructor no longer seeds them (they shadowed user
		// files; pin = module_loader_shadowing_test.v).
		code.register_conformance_test_modules(mut env.state.module_table)
		// A `strict-mode`-tagged fixture runs under --strict type
		// validation (§12.7: CXER0206/0207). Default fixtures erase
		// `::T` / `[returns T]` annotations.
		if 'strict-mode' in f.tags {
			env.state.strict = true
		}
		if f.in_cx != '' && f.in_cx != '[ignored]' && f.in_cx != '[empty]' {
			if n := code.fixture_doc_node(f.in_cx) {
				env.bind_set('doc', n)
				env.bind_set('input', n)
			}
		}
		// Capability-set injection (security.md §3, Effort A/B): the ONE
		// rule, shared with the differs and the package lane (#1592).
		apply_fixture_grant(f)
		// Program argv (#926, PYE-2): install the fixture-declared vector
		// (argv[0] included) before eval; clear back to the host fallback
		// otherwise so a prior case's vector never leaks.
		code.set_program_argv(f.argv.split_any(' \t').filter(it != ''))
		prog := cx.parse_program(f.in_code) or {
			if f.out_err != '' {
				if !thrown_matches_out_err(err.msg(), f.out_err) {
					failures << '${f.id}: parse threw "${err.msg()}" but expected ${f.out_err} (R3.12)'
				}
				continue
			}
			failures << '${f.id}: parse: ${err}'
			continue
		}
		mut result := code.eval(prog.body, mut env) or {
			if f.out_err != '' {
				if !thrown_matches_out_err(err.msg(), f.out_err) {
					failures << '${f.id}: eval threw "${err.msg()}" but expected ${f.out_err} (R3.12)'
				}
				// out-effects grades on the THROWN path too (stream 14, the
				// audit note): effects admitted BEFORE the throw are part of
				// the witness — skipping the trace here read as covered when
				// it never graded.
				if f.has_out_effects {
					got_trace2 := code.effects_trace_snapshot().join('\n')
					exp_trace2 := f.out_effects.trim_space()
					if got_trace2 != exp_trace2 {
						failures << '${f.id}: effect-trace mismatch (thrown path)\n  got:      ${got_trace2}\n  expected: ${exp_trace2}'
					}
				}

				continue
			}
			failures << '${f.id}: eval: ${err}'
			continue
		}
		// EV-PULL: the runner IS a result boundary — force with env alive.
		result = code.force_lazy_result(result, mut env)
		// RULED: 1239-a (cx-core-data#45) — the contains-err bit the boundary
		// reads must equal the walk it replaces, on every node of every result
		// the corpus evaluates: a constructor path that publishes a node
		// without it would let an [err] past CO-2's boundary silently.
		if dis := code.err_bit_disagreement(result) {
			failures << '${f.id}: contains-err bit disagrees with the walk at ${dis}'
		}
		// Serialization boundary: a function value reaching the program
		// result is not data-serialisable — CXER0291 (§8.6), mirroring
		// code.render()'s guard.
		//
		// #1147: the mirror is DEEP now, because the guard is. This runner
		// renders with render_canonical (a non-fallible string), so it cannot
		// observe render()'s refusal — it has to reproduce the predicate. A
		// shallow mirror of a deep guard is the same defect class this wave
		// closed: the harness would report `[wrap [__cx_closure__]]` as an
		// ordinary result for a program the engine refuses.
		if cx.contains_fn_value(result) {
			if f.out_err != '' {
				if !f.out_err.contains('CXER0291') {
					failures << '${f.id}: expected ${f.out_err}, got function value (CXER0291)'
				}
			} else {
				failures << '${f.id}: function value not serialisable (CXER0291), expected ${f.out_text.trim_space()}'
			}
			continue
		}
		rendered := code.render_canonical(result).trim_space()
		if f.out_err != '' {
			if !code.out_err_matches(rendered, f.out_err) {
				failures << '${f.id}: expected ${f.out_err}, got ${rendered}'
			}
		} else if f.out_multiset != '' {
			if !grader.same_multiset(rendered, f.out_multiset.trim_space()) {
				failures << '${f.id}: multiset mismatch\n  got:      ${rendered}\n  expected: ${f.out_multiset.trim_space()} (as multiset)'
			}
		} else {
			exp := f.out_text.trim_space()
			if !grader.same_shape(rendered, exp) {
				if (bless && grader.quote_only_diff(rendered, exp)) || epoch {
					grader.bless_emit('code.cxd', f.id, rendered)
				} else {
					failures << '${f.id}: shape mismatch\n  got:      ${rendered}\n  expected: ${exp}'
				}
			}
		}
		// out-effects: the ordered admitted-effect-point trace (stream
		// 22 W1) — graded IN ADDITION to the value channel; the trace
		// is exact (order AND count), one `capability:resource` line
		// per admitted effect point.
		if f.has_out_effects {
			// A DECLARED-but-empty section asserts ZERO admissions —
			// the undeclared-effect-never-exercised witness shape.
			got_trace := code.effects_trace_snapshot().join('\n')
			exp_trace := f.out_effects.trim_space()
			if got_trace != exp_trace {
				failures << '${f.id}: effect-trace mismatch\n  got:      ${got_trace}\n  expected: ${exp_trace}'
			}
		}
	}
	// Partition failures by per-case gate: `advisory` cases (the SAP migration's
	// TDD expected-red frontier) are reported but NOT blocking; everything else
	// is enforced. Mirrors the stdlib runner's adv_ids partition.
	mut enforced := []string{}
	mut advisory := []string{}
	for fl in failures {
		if adv_ids[fl.all_before(': ')] {
			advisory << fl
		} else {
			enforced << fl
		}
	}
	if advisory.len > 0 {
		eprintln('${advisory.len} advisory code.cxd fixture failure(s) of ${ran} — spec-first frontier (unimplemented), reported not blocking:')
		for fl in advisory {
			eprintln('  ${fl}')
		}
	}
	if enforced.len > 0 {
		eprintln('${enforced.len} ENFORCED code.cxd fixture failure(s) of ${ran} run:')
		for fl in enforced {
			eprintln('  ${fl}')
		}
	}
	if pending.len > 0 {
		eprintln('${pending.len} fixture(s) gate=pending (tracked, not enforced): ${pending.join(', ')}')
	}
	return CodeFixtureRun{
		ran:      ran
		enforced: enforced.len
	}
}

// test_fn_not_serializable_names_the_fix pins the #1142 rider-5 CXER0291
// diagnostic at the boundary that raises it. It cannot be a .cxd fixture: the
// corpus harness classifies a fn-valued program result before rendering it, so
// the boundary's message is never compared there (see the note in code.cxd next
// to program-fn-010). Asserted on the FIX half specifically — a message that
// only restates the rule is the thing the rider replaced.
fn test_fn_not_serializable_names_the_fix() {
	if !runs_here(@FN) {
		return
	}
	prog := cx.parse_program('[?fn (\$x) [+ \$x 1]]') or {
		assert false, 'parse failed: ${err}'
		return
	}
	mut env := code.new_env()
	// sched.md §3.3 loop-construction selector: the conformance harness runs the
	// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
	// without this every test-clock-advance case would answer CXER4970.
	code.sched_set_manual_clock(true)
	fnval := code.eval(prog.body, mut env) or {
		assert false, 'eval failed: ${err}'
		return
	}
	assert code.is_fn_value(fnval), 'expected a function value to render'
	code.render(fnval, 'text') or {
		m := err.msg()
		assert m.contains('CXER0291'), 'CXER0291 code missing: ${m}'
		assert m.contains('E_FN_NOT_SERIALIZABLE'), 'symbolic name missing: ${m}'
		assert m.contains('APPLY it and return its RESULT'),
			'the message does not name the fix (return the callable\'s result, not the callable): ${m}'
		// #1280: the advice also names the SIGIL, because naming only "apply it"
		// sent that report's author to the wrong place. Two bare spellings adopt
		// a callable by accident — a bare def name in value position (§6.3b) and
		// a bareword head, which constructs rather than calls (§6.5) — and both
		// have a canonical `$` form that does what they meant. §12.2.3 already
		// says to prefer `$name` in new code, so the diagnostic says so too.
		assert m.contains('bare def NAME in value position'),
			'the message does not name the bare-reference spelling (#1280): ${m}'
		assert m.contains('[\$f a b]') && m.contains('constructs a data element'),
			'the message does not contrast construction with the \$-call (#1280): ${m}'
		return
	}
	assert false, 'render of a function value must refuse (CXER0291)'
}

// ── #1139 — the destructuring fast path's BYTE-IDENTITY differ ──────────────
//
// The fast path (matcher.v structural_match) is an OPTIMIZATION of single-arm
// `[?match]`, so the only acceptable evidence is that it changes NOTHING an
// observer can see. This test is that evidence, and it is the gate the issue
// names as "the differ": every single-arm-`[?match]` fixture in code.cxd runs
// TWICE in this one process — once with the fast path armed (the default) and
// once with `ProgramState.match_fastpath_off` forcing every pattern through
// the general `match_arm_pattern` — and the two runs are compared BYTE for
// byte, on the value channel and on the refusal channel alike.
//
// Why byte-compare the rendered image rather than the bindings: the rendered
// image is what a program can observe (§11.1a EV-RESULT-IMAGE), and it catches
// a divergence in the bound VALUES (a rest-bind of the wrong kind, an
// off-by-one tail) as readily as in the match DECISION. A refusal is compared
// as its full message text, so a fast-path miss that produced a different
// diagnostic — even the right code with different prose — fails here.
//
// The corpus is selected STRUCTURALLY (fixtures whose program contains a
// single-arm `[?match]`), never by an id list, so a fixture added to the
// family later is differed the moment it lands and cannot quietly opt out.
//
// #1448: these four differs stay in THIS file rather than moving to a shard.
// They re-evaluate a slice of code.cxd, not of the stdlib corpus, and their
// cost is the cost of code.cxd — the half the shards do not carry.
fn single_arm_match_fixture(f corpus.ParsedFixture) bool {
	if !f.in_code.contains('[?match') {
		return false
	}
	// The single-arm form is the one with no `[case`/`[when`/`[else` arm: its
	// second positional slot IS the pattern (grammar [136] alt-2).
	return f.in_code.contains('[yield') && !f.in_code.contains('[case ')
		&& !f.in_code.contains('[when ') && !f.in_code.contains('[else')
}

// apply_fixture_grant installs the capability set a fixture runs under — the
// ONE rule for every lane in this file (security.md §3, Effort A/B; #1592).
// An explicit per-fixture `grant=` is the Effort B least-privilege set (the
// stream-6 command fixtures need it: cmd-002 proves the [effects] NARROWING
// denies a capability the host DID grant — running it under the empty set
// would be a false green for the wrong denial); `grant=none` is PYE-3's
// (#926) EMPTY set, the pin that a surface is ungated; a scoped token
// (`read=/tmp`) goes through the ABI grant-spec parser and means the same on
// a fixture as on the CLI (RULED: 1061-a). Otherwise a CXER0271-expecting
// case runs empty and a behavior case runs under the full grant.
//
// The differs below used to install the FULL grant whatever the fixture
// said. box-2's first union (2026-09-21, #1592) showed what that costs: the
// multi-arm differ ran `program-caps-audit-write-001-no-grant-refuses` — a
// grant=none audit whose program calls write-file / make-dir / remove /
// rename on /tmp — with every capability, so the program wrote /tmp for real,
// twice in one process, and the second run read the first run's leftover
// directory (E_IO_ALREADY_EXISTS) as a "fast-path divergence"; whether it
// diverged depended on whether the box already carried the directory. The
// evaluator was never wrong — the io gate refuses before any filesystem
// observation on both paths — the harness was. A fixture now runs in a differ
// under exactly the set the graded lane gives it.
fn apply_fixture_grant(f corpus.ParsedFixture) {
	if f.grant == 'none' {
		code.caps_set_empty()
	} else if f.grant != '' {
		code.caps_apply_spec(f.grant) or {
			assert false, 'fixture grant= refused (#713 loud unknown-cap): ${err.msg()}'
		}
	} else {
		// cx-private#1831: no grant= is no capability — the expected answer
		// never picks the set (the CLI and the ABI are deny-by-default)
		code.caps_set_empty()
	}
}

// run_match_fixture_once evaluates one fixture end-to-end and returns the
// observable image: the rendered result, or `THREW: <message>` for the
// refusal channel. Deliberately minimal — a fixture in the match families
// needs no argv / module registration, and takes its `[doc]` binding and its
// `grant=` the same way the main harness does. Anything that changes there is
// caught by the main harness, not hidden here.
fn run_match_fixture_once(f corpus.ParsedFixture, fastpath_off bool) string {
	mut env := code.new_env()
	// sched.md §3.3 loop-construction selector: the conformance harness runs the
	// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
	// without this every test-clock-advance case would answer CXER4970.
	code.sched_set_manual_clock(true)
	env.state.match_fastpath_off = fastpath_off
	if 'strict-mode' in f.tags {
		env.state.strict = true
	}
	apply_fixture_grant(f)
	if f.in_cx != '' && f.in_cx != '[ignored]' && f.in_cx != '[empty]' {
		if n := code.fixture_doc_node(f.in_cx) {
			env.bind_set('doc', n)
			env.bind_set('input', n)
		}
	}
	prog := cx.parse_program(f.in_code) or { return 'PARSE-THREW: ${err.msg()}' }
	mut result := code.eval(prog.body, mut env) or { return 'THREW: ${err.msg()}' }
	result = code.force_lazy_result(result, mut env)
	if cx.contains_fn_value(result) { // #1147: deep, like the boundary
		return 'FN-VALUE'
	}
	return code.render_canonical(result)
}

fn test_match_fastpath_byte_identity() {
	if !runs_here(@FN) {
		return
	}
	sw := time.new_stopwatch()
	defer {
		grader.ms_line('fn', 'test_match_fastpath_byte_identity', '', sw)
	}
	all := parse_all_fixtures()
	mut ran := 0
	mut diverged := []string{}
	for f in all {
		if f.in_code.trim_space() == '' || f.level == 'visualization' || f.gate == 'pending' {
			continue
		}
		if !single_arm_match_fixture(f) {
			continue
		}
		ran++
		grader.graded_id('differ:match-single', f.id)
		fast := run_match_fixture_once(f, false)
		slow := run_match_fixture_once(f, true)
		if fast != slow {
			diverged << '${f.id}\n    fast: ${fast}\n    slow: ${slow}'
		}
	}
	if diverged.len > 0 {
		eprintln('#1139 FAST-PATH DIVERGENCE — the destructuring fast path is not byte-identical to the general matcher in ${diverged.len} of ${ran} single-arm case(s):')
		for d in diverged {
			eprintln('  ${d}')
		}
	}
	// The floor is the FE-2 battery (program-match-single-001..027 plus the
	// #1139 additions): a selector that silently stopped matching the family
	// would otherwise make this gate vacuously green.
	assert ran >= 27, 'single-arm differ selected only ${ran} fixture(s) — the selector no longer sees the FE-2 battery'
	assert diverged.len == 0
}

// ── #1141 (FE-3) — the same differ over the [?for] pattern slot ─────────────
//
// FE-3 routes `[?for]`'s [129b] pattern slot through the SAME structural fast
// path #1139 built for single-arm `[?match]` (eval.v bind_for_item), so it owes
// the SAME evidence: the fast path must change nothing an observer can see.
// This is that gate for the third position — every `[in PATTERN SRC]` fixture
// runs twice in one process, armed and disarmed, byte-compared on the value
// channel and the refusal channel alike.
//
// Selected STRUCTURALLY, never by an id list, so a `[?for]` pattern fixture
// added later is differed the moment it lands. The selector is the SLOT's
// syntax (a two-operand `[in …]` whose first operand opens a pattern), not the
// `program-for-pattern-` id prefix — a case filed under any other prefix is
// covered too.
fn for_pattern_slot_fixture(f corpus.ParsedFixture) bool {
	if !f.in_code.contains('[?for') || !f.in_code.contains('[in ') {
		return false
	}
	// The kinds that reach the fast path: collection / scalar-literal / bind /
	// wildcard. An element pattern (`[in [user $u] …]`) is the SEARCH form and
	// never enters structural_match, so it is not this differ's business — but
	// including it costs nothing and pins that it stays out.
	for opener in ['[in (', '[in {', '[in [', '[in _', '[in \$'] {
		if f.in_code.contains(opener) {
			return true
		}
	}
	return f.in_code.contains('[in 1 ') || f.in_code.contains('[in 0 ')
}

fn test_for_pattern_fastpath_byte_identity() {
	if !runs_here(@FN) {
		return
	}
	sw := time.new_stopwatch()
	defer {
		grader.ms_line('fn', 'test_for_pattern_fastpath_byte_identity', '', sw)
	}
	all := parse_all_fixtures()
	mut ran := 0
	mut diverged := []string{}
	for f in all {
		if f.in_code.trim_space() == '' || f.level == 'visualization' || f.gate == 'pending' {
			continue
		}
		// Effect-bearing levels run listeners / workers / clocks; this differ
		// evaluates each program TWICE in-process, which those cannot take.
		if f.level !in ['core', 'purity'] {
			continue
		}
		if !for_pattern_slot_fixture(f) {
			continue
		}
		ran++
		grader.graded_id('differ:for-pattern', f.id)
		fast := run_match_fixture_once(f, false)
		slow := run_match_fixture_once(f, true)
		if fast != slow {
			diverged << '${f.id}\n    fast: ${fast}\n    slow: ${slow}'
		}
	}
	if diverged.len > 0 {
		eprintln('#1141 FAST-PATH DIVERGENCE — the [?for] pattern slot is not byte-identical to the general matcher in ${diverged.len} of ${ran} case(s):')
		for d in diverged {
			eprintln('  ${d}')
		}
	}
	// The floor is the FE-3 battery (program-for-pattern-001..031) plus the
	// long-standing `[in $x SRC]` corpus the same selector sees: a selector
	// that silently stopped matching would otherwise make this gate vacuously
	// green.
	assert ran >= 31, '[?for] pattern differ selected only ${ran} fixture(s) — the selector no longer sees the FE-3 battery'
	assert diverged.len == 0
}

// ── The reference connectors — the second acceptance-fixture root ─────────
// (RULED: 1430-f; cx-platform-connector's reference/connectors/README.md
// §5.3.) Each reference connector is a feature package whose
// <name>/<name>.test.cxd is its acceptance corpus, exactly as packages/'s are
// — but the packages live in the cx-platform-connector pin (RULED: RS-12), so
// the root is that pin's checkout under the front door that built this binary
// (testenv.front_door_root(), K7a crossing 2a), graded with THAT checkout as
// the working directory, because the cases read the package's own documents
// by their repository-root-relative paths. A standalone checkout of this
// repository pins no connector and answers '' — the lane then runs clean, the
// packages lane's shape before any package existed.
fn test_connectors_acceptance_root_is_the_connector_pin() {
	if !runs_here(@FN) {
		return
	}
	root := connectors_acceptance_root()
	pin := os.join_path(testenv.front_door_root(), 'deps', 'cx-platform-connector')
	if os.is_dir(os.join_path(pin, 'reference', 'connectors')) {
		assert root == pin
		assert connectors_acceptance_files(root).len >= 1, 'the connector pin carries reference/connectors/ but no <name>/<name>.test.cxd was found — the second root would pass vacuously'
	} else {
		assert root == ''
	}
}

// test_package_fixtures runs every package's OWN acceptance corpus —
// packages/<name>/<name>.test.cxd (distribution spec §1: "acceptance fixtures
// (requirements are the tests)") — through the same engine as the stdlib
// corpus. Package fixtures import their code via a repo-root-relative
// [?lib './packages/<name>/…'] path, so this test pins the repo root as the
// process CWD (the [?lib] resolution contract for `cx <file>` run from the
// root). Gate policy comes from the 'packages' suite in conformance/gates.cxd,
// keyed by package directory name; absent = enforced (deny-by-default).
// Runs clean (ran == 0) before any package exists.
fn test_package_fixtures() {
	if !runs_here(@FN) {
		return
	}
	sw := time.new_stopwatch()
	defer {
		grader.ms_line('fn', 'test_package_fixtures', '', sw)
	}
	root := grader.repo_root()
	grade_acceptance_root('packages', 'packages', root, acceptance_files_in(os.join_path(root,
		'packages')))
}

// connectors_acceptance_root — the cx-platform-connector checkout the front
// door pins, when it carries reference/connectors/; '' otherwise.
fn connectors_acceptance_root() string {
	pin := os.join_path(testenv.front_door_root(), 'deps', 'cx-platform-connector')
	if os.is_dir(os.join_path(pin, 'reference', 'connectors')) {
		return pin
	}
	return ''
}

fn connectors_acceptance_files(root string) []string {
	if root == '' {
		return []string{}
	}
	return acceptance_files_in(os.join_path(root, 'reference', 'connectors'))
}

// test_connector_package_fixtures grades every reference connector's
// acceptance corpus under the `connectors` suite of conformance/gates.cxd,
// with the connector pin's checkout as the working directory.
fn test_connector_package_fixtures() {
	if !runs_here(@FN) {
		return
	}
	sw := time.new_stopwatch()
	defer {
		grader.ms_line('fn', 'test_connector_package_fixtures', '', sw)
	}
	root := connectors_acceptance_root()
	if root == '' {
		return
	}
	k, n := part_share(@FN)
	grade_acceptance_root('connectors', 'connectors', root, share_files(connectors_acceptance_files(root),
		k, n))
}

// acceptance_files_in — every <name>/<name>.test.cxd one level under dir, sorted.
fn acceptance_files_in(dir string) []string {
	entries := os.ls(dir) or { return []string{} }
	mut files := []string{}
	for e in entries {
		p := os.join_path(dir, e, '${e}.test.cxd')
		if os.exists(p) {
			files << p
		}
	}
	files.sort()
	return files
}

// grade_acceptance_root — the ONE package-corpus loop, for both roots: each
// case graded through the same engine as the stdlib corpus with `root` as the
// process CWD (the [?lib] resolution contract), its gate resolved per case >
// the suite's module row keyed by package directory name > the suite default,
// advisory failures reported and enforced ones failing the step.
fn grade_acceptance_root(label string, suite string, root string, files []string) {
	if files.len == 0 {
		return
	}
	// The rest of this file reads repo-root-relative paths from the CWD
	// testsuite_begin pinned; a root that is not this repository's hands it
	// back when its corpus is graded.
	prev := os.getwd()
	defer {
		os.chdir(prev) or {}
	}
	os.chdir(root) or { return }
	mut ran := 0
	mut failures := []string{}
	module_gate, suite_default := grader.load_gate_policy(suite)
	mut adv_ids := map[string]bool{}
	// #1432: the build-identity read at the first recorded failure, once per step.
	mut identity_reported := false
	for path in files {
		pkg := os.base(os.dir(path))
		cases := grader.parse_fixtures_in(path)
		for f in cases {
			if failures.len > 0 && !identity_reported {
				identity_reported = true
				println(grader.cx_build_identity_note('${label}/*.cxd'))
			}
			mut eff_gate := if f.gate != '' { f.gate } else { module_gate[pkg] }
			if eff_gate == '' {
				eff_gate = suite_default
			}
			if eff_gate == 'skip' || eff_gate == 'pending' {
				continue
			}
			ran++
			grader.graded_id(pkg, f.id)
			adv_ids['${pkg}/${f.id}'] = eff_gate == 'advisory'
			mut env := code.new_env()
			// sched.md §3.3 loop-construction selector: the conformance harness runs the
			// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
			// without this every test-clock-advance case would answer CXER4970.
			code.sched_set_manual_clock(true)
			// strict-tag parity (stream 14, the audit note): the stdlib and
			// package lanes honor 'strict-mode' exactly as the code.cxd lane
			// does — a tagged fixture must never silently run un-strict.
			if 'strict-mode' in f.tags {
				env.state.strict = true
			}
			code.register_conformance_test_modules(mut env.state.module_table) // #701
			apply_fixture_grant(f)
			code.set_program_argv(f.argv.split_any(' \t').filter(it != '')) // PYE-2
			prog := cx.parse_program(f.in_code) or {
				// a parse failure is NEVER an expected outcome for a package
				// fixture — even err cases must parse (the xap-compose M0
				// lesson: parse-as-pass masks authoring defects).
				failures << '${pkg}/${f.id}: parse: ${err}'
				continue
			}
			result := code.eval(prog.body, mut env) or {
				if f.out_err != '' {
					if !thrown_matches_out_err(err.msg(), f.out_err) {
						failures << '${pkg}/${f.id}: eval threw "${err.msg()}" but expected ${f.out_err} (R3.12)'
					}
					continue
				}
				failures << '${pkg}/${f.id}: eval: ${err}'
				continue
			}
			if f.out_err != '' {
				if !code.out_err_matches(code.render_canonical(result), f.out_err) {
					failures << '${pkg}/${f.id}: expected ${f.out_err}, got ${code.render_canonical(result)}'
				}
				continue
			}
			rendered := code.render_canonical(result).trim_space()
			expected := f.out_text.trim_space()
			if !grader.same_shape(rendered, expected) {
				failures << '${pkg}/${f.id}: mismatch\n  got:      ${rendered}\n  expected: ${expected}'
			}
		}
	}
	mut enforced := []string{}
	mut advisory := []string{}
	for fl in failures {
		if adv_ids[fl.all_before(': ')] {
			advisory << fl
		} else {
			enforced << fl
		}
	}
	if advisory.len > 0 {
		println('${advisory.len} advisory ${label} fixture failure(s) of ${ran} — frontier, reported not blocking.')
	}
	if enforced.len > 0 {
		println('${enforced.len} ENFORCED ${label} fixture failure(s) of ${ran}:')
		for fl in enforced {
			println('  ${fl}')
		}
	}
	assert enforced.len == 0
}

// ── #1237 — the same differ over the MULTI-ARM [?match] loop ────────────────
//
// #1237 routes a multi-arm `[?match]`'s binding-capable `[case]` arms through
// the SAME structural fast path #1139 built for the single-arm form (eval.v,
// the `case` arm of the multi-arm loop): a miss skips the arm with no frame, a
// hit derives one child frame for the binds. It owes the SAME evidence — the
// fast path must change nothing an observer can see — so every fixture whose
// program contains a multi-arm `[?match]` (a `[case` arm) runs twice in one
// process, armed and disarmed, byte-compared on the value channel and the
// refusal channel alike. Selected STRUCTURALLY, never by an id list.
fn multi_arm_match_fixture(f corpus.ParsedFixture) bool {
	return f.in_code.contains('[?match') && f.in_code.contains('[case ')
}

fn test_match_multiarm_fastpath_byte_identity() {
	if !runs_here(@FN) {
		return
	}
	sw := time.new_stopwatch()
	defer {
		grader.ms_line('fn', 'test_match_multiarm_fastpath_byte_identity', '', sw)
	}
	all := parse_all_fixtures()
	mut ran := 0
	mut diverged := []string{}
	for f in all {
		if f.in_code.trim_space() == '' || f.level == 'visualization' || f.gate == 'pending' {
			continue
		}
		if !multi_arm_match_fixture(f) {
			continue
		}
		ran++
		grader.graded_id('differ:match-multi', f.id)
		fast := run_match_fixture_once(f, false)
		slow := run_match_fixture_once(f, true)
		if fast != slow {
			diverged << '${f.id}\n    fast: ${fast}\n    slow: ${slow}'
		}
	}
	if diverged.len > 0 {
		eprintln('#1237 FAST-PATH DIVERGENCE — the multi-arm fast path is not byte-identical to the general matcher in ${diverged.len} of ${ran} case(s):')
		for d in diverged {
			eprintln('  ${d}')
		}
	}
	// The floor is the match-multi family in code.cxd: a selector that silently
	// stopped seeing `[case` arms would otherwise make this gate vacuously green.
	assert ran >= 20, 'multi-arm differ selected only ${ran} fixture(s) — the selector no longer sees the match-multi family'
	assert diverged.len == 0
}

// ── #1592 — a differ runs a fixture under the fixture's OWN grant ───────────
//
// The box-state-free witness for #1592 (see apply_fixture_grant). A synthetic
// grant=none fixture whose program would CREATE a directory under the full
// grant is run through both differ harnesses, on both paths: every answer must
// be the CXER0271 refusal and the directory must not exist afterwards. Before
// the fix the first run created it (`:created`), the second saw it
// (`:observed`), and the differ reported the evaluator for what the harness
// had done.
fn test_differs_run_a_fixture_under_its_own_grant() {
	if !runs_here(@FN) {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-1592-differ-grant-${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	arms := "[case [err @code='cx-err:CXER0271'] :denied] [case [err] :observed] [else :created]"
	f := corpus.ParsedFixture{
		id:      'synthetic-1592-match-differ-under-grant-none'
		in_cx:   '[empty]'
		in_code: "[?lib 'cx-stdlib/io']\n[?match [\$io:make-dir \"${dir}\"] ${arms}]"
		grant:   'none'
		level:   'core'
	}
	fast := run_match_fixture_once(f, false)
	slow := run_match_fixture_once(f, true)
	assert fast == ':denied', 'multi-arm differ, fast path: a grant=none program answered ${fast} — the differ granted it write'
	assert slow == ':denied', 'multi-arm differ, general matcher: a grant=none program answered ${slow} — the differ granted it write'
	assert !os.exists(dir), 'the multi-arm differ ran a grant=none program with a write grant: ${dir} exists'
	g := corpus.ParsedFixture{
		id:      'synthetic-1592-fn-differ-under-grant-none'
		in_cx:   '[empty]'
		in_code: "[?lib 'cx-stdlib/io']\n[?let [= \$mk [?fn (\$p) [\$io:make-dir \$p]]] [?match [\$mk \"${dir}\"] ${arms}]]"
		grant:   'none'
		level:   'core'
	}
	free := run_fn_fixture_once(g, false)
	whole := run_fn_fixture_once(g, true)
	assert free == ':denied', '[?fn] differ, free-name capture: a grant=none program answered ${free} — the differ granted it write'
	assert whole == ':denied', '[?fn] differ, whole-frame capture: a grant=none program answered ${whole} — the differ granted it write'
	assert !os.exists(dir), 'the [?fn] differ ran a grant=none program with a write grant: ${dir} exists'
}

// ── #1235 (#1236 W3) — the differ over [?fn] capture ────────────────────────
//
// W3 makes a `[?fn]` capture only its body's FREE names (fn_capture.v) instead
// of the whole frame. EV-CLOSURE-CAP's snapshot semantics are unchanged, so the
// only acceptable evidence is that nothing an observer can see changes: every
// fixture whose program contains a `[?fn` runs twice in one process — free-name
// capture (the default) and `ProgramState.fn_capture_all` forcing the old
// whole-frame snapshot — byte-compared on the value channel and the refusal
// channel alike. Selected STRUCTURALLY, never by an id list.
fn run_fn_fixture_once(f corpus.ParsedFixture, capture_all bool) string {
	mut env := code.new_env()
	// sched.md §3.3 loop-construction selector: the conformance harness runs the
	// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
	// without this every test-clock-advance case would answer CXER4970.
	code.sched_set_manual_clock(true)
	env.state.fn_capture_all = capture_all
	if 'strict-mode' in f.tags {
		env.state.strict = true
	}
	apply_fixture_grant(f)
	if f.in_cx != '' && f.in_cx != '[ignored]' && f.in_cx != '[empty]' {
		if n := code.fixture_doc_node(f.in_cx) {
			env.bind_set('doc', n)
			env.bind_set('input', n)
		}
	}
	prog := cx.parse_program(f.in_code) or { return 'PARSE-THREW: ${err.msg()}' }
	mut result := code.eval(prog.body, mut env) or { return 'THREW: ${err.msg()}' }
	result = code.force_lazy_result(result, mut env)
	if cx.contains_fn_value(result) {
		return 'FN-VALUE'
	}
	return code.render_canonical(result)
}

// fixture_reads_clock answers whether a fixture's grant= names the clock.
fn fixture_reads_clock(f corpus.ParsedFixture) bool {
	return f.grant.split(' ').any(it == 'clock' || it.starts_with('clock='))
}

fn test_fn_capture_byte_identity() {
	if !runs_here(@FN) {
		return
	}
	sw := time.new_stopwatch()
	defer {
		grader.ms_line('fn', 'test_fn_capture_byte_identity', '', sw)
	}
	all := parse_all_fixtures()
	mut ran := 0
	mut diverged := []string{}
	for f in all {
		if f.in_code.trim_space() == '' || f.level == 'visualization' || f.gate == 'pending' {
			continue
		}
		if !f.in_code.contains('[?fn') {
			continue
		}
		// a fixture granted the clock reads it: its answer may carry a timing
		// comparison (the gap-274 cost bound, program-lazy-flatten-forced-once-
		// gap274, answered true on one run and false on the next under a loaded
		// box), so two runs are not a byte-identity oracle for it — the graded
		// lane still runs it
		if fixture_reads_clock(f) {
			continue
		}
		ran++
		grader.graded_id('differ:fn-capture', f.id)
		narrow := run_fn_fixture_once(f, false)
		whole := run_fn_fixture_once(f, true)
		if narrow != whole {
			diverged << '${f.id}\n    free-names: ${narrow}\n    whole-frame: ${whole}'
		}
	}
	if diverged.len > 0 {
		eprintln('#1235 CAPTURE DIVERGENCE — free-name capture is not byte-identical to the whole-frame snapshot in ${diverged.len} of ${ran} [?fn] case(s):')
		for d in diverged {
			eprintln('  ${d}')
		}
	}
	assert ran >= 30, 'fn-capture differ selected only ${ran} fixture(s) — the selector no longer sees the [?fn] family'
	assert diverged.len == 0
}
