module main

import os
import tests.fixtures_grader as grader

// ── The stdlib corpus: every shard, one compile (#1448, cx-private#1917) ─────
//
// The module corpus — conformance/{stdlib,platform,x,xap}/*.cxd plus
// extended.cxd and xml_codec.cxd — is graded in shards, partitioned by
// measured per-file cost in `vcx/tests/fixtures_grader/fixture_shards.cxd`
// (RULED: 1448-a). Until cx-private#1917 every shard was its own test file
// (code_eval_fixtures_shard_<k>_test.v), because V's `v test <dir>` fans out
// over FILES. But a test file is also a COMPILE: each shard file built the
// whole interpreter again, and `-usecache` shares no module objects between
// suite binaries (measured: a fresh cache compiled shard 1 in 296 s and then
// shard 2 in 606 s). On a pin move the seven shard binaries were seven of the
// suite's fifteen module-importing compiles — ~2,800 s of its ~6,000 s.
//
// So this ONE binary runs every shard as a CHILD PROCESS of itself, all at
// once — the shape code_eval_fixtures_test.v already uses for its long tests.
// A child is exactly the process a shard file was: the same imports, the same
// `grader.run_shard`, its own `-gc e` heap and per-process state, its own
// census file (`vcx/target/fixtures/<shard>.census`). Its output prints on this
// step's own output, and the runner fails naming every child that failed.
//
// The manifest stays the ONE place the partition is written: a shard row whose
// `test=` names this file is a child of it; this file names no shard and no
// corpus file. Under the pre-merge selection (CX_FIXTURE_FILES, #1513) only
// the shards that own a named file are started, and a selection that owns none
// of this file's shards FAILS rather than passing on nothing.
//
// A shard row marked `alone=true` is the exception to "all at once": it starts
// only after every other shard has exited, in a wave of its own (launch_waves,
// cx-core-code#244 — a CPU-cost gauge graded beside its siblings measured them).
//
// CX_FIXTURE_SHARD=<name> runs one shard in this process (that is how a child
// is started, and how to re-run one shard by hand); CX_FIXTURE_SHARDS_SERIAL=1
// runs every shard in this process, one after another.
const shard_env = 'CX_FIXTURE_SHARD'

const this_test = 'vcx/tests/code_eval_fixtures_shards_test.v'

fn testsuite_begin() {
	shard := os.getenv(shard_env)
	grader.begin(if shard == '' { 'conformance/stdlib shards (runner)' } else { 'conformance/stdlib shard ${shard}' })
}

// shards_here answers the manifest's shards whose test file is this one, in
// manifest order — under a selection, only those owning a named file.
fn shards_here() []grader.FixtureShard {
	sel := grader.selection()
	mut out := []grader.FixtureShard{}
	for s in grader.load_shard_manifest() {
		if s.test != this_test {
			continue
		}
		if sel.len > 0 && !s.files.any(it in sel) {
			continue
		}
		out << s
	}
	return out
}

// launch_waves orders the shards into waves (cx-core-code#244): every shard
// that is not `alone` in the first wave, all at once, then each `alone` shard
// in a wave of its own, after the wave before it has exited. A CPU-cost gauge
// (prof.cxd's step-cost cases) read beside its siblings measures their load,
// not the step: graded so on Linux arm64 it red, and green alone.
fn launch_waves(shards []grader.FixtureShard) [][]string {
	mut waves := [][]string{}
	first := shards.filter(!it.alone).map(it.name)
	if first.len > 0 {
		waves << first
	}
	for s in shards {
		if s.alone {
			waves << [s.name]
		}
	}
	return waves
}

// grade_one is the whole body a shard test file had: grade the shard, refuse
// a shard that graded nothing, answer its enforced-failure count.
fn grade_one(shard string) {
	enforced, ran := grader.run_shard(shard)
	// A shard that discovers its files but grades nothing is the vacuous-pass
	// shape #1026 put the census in the tree to close, one shard down.
	assert ran > 0, 'shard ${shard}: its module files graded ZERO fixtures'
	assert enforced == 0, 'shard ${shard}: ${enforced} enforced failure(s) — the shard output above names the cases'
}

// ── The grader's per-case timing line (#1515, RULED: INT-17) ────────────────
//
// Folded in from fixtures_grader_timing_test.v (cx-private#1917): it imported
// only the grader, so as its own file it was one more full compile (~89 s on a
// loaded tick) for 0.4 s of asserts. They run in the runner's process only,
// before the shards start.
//
// The reading itself is a diagnostic, but its two properties are not: the line
// SHAPE is what a measurement is parsed out of (`[fixtures] case <file>/<id>
// ms=<t>`, the same `[fixtures] … ms=` family the manifest's author reads the
// file rows from), and the empty id must print NOTHING — the grader flushes the
// pending case unconditionally at the top of its loop, so an id that leaked
// through as '' would put a `case /` row in every file's log and in whatever
// re-measures the manifest from it. The env default is pinned too: a
// diagnostic that turns itself on is one more line every reader of a run log
// has to explain away.
fn in_runner() bool {
	return os.getenv(shard_env) == ''
}

fn test_case_ms_text_shape() {
	if !in_runner() {
		return
	}
	assert grader.case_ms_text('connector.cxd', 'connector-001-cr-in-a-cursor-refused', 2417) == '[fixtures] case connector.cxd/connector-001-cr-in-a-cursor-refused ms=2417'
	// the id is taken verbatim; the file label is the basename the failure
	// rows and the gate policy already use.
	assert grader.case_ms_text('flow.cxd', 'flow-001', 0) == '[fixtures] case flow.cxd/flow-001 ms=0'
}

fn test_case_ms_text_is_empty_for_no_pending_case() {
	if !in_runner() {
		return
	}
	assert grader.case_ms_text('connector.cxd', '', 91) == ''
	assert grader.case_ms_text('', '', 0) == ''
}

fn test_timing_is_off_unless_asked() {
	if !in_runner() {
		return
	}
	// The const is read at program init, so this asserts the DEFAULT of the
	// process the test runs in — no run sets CX_FIXTURE_TIMING.
	if os.getenv('CX_FIXTURE_TIMING') == '1' {
		assert grader.timing_cases
		return
	}
	assert !grader.timing_cases
}

// ── The alone shard (cx-core-code#244) ──────────────────────────────────────
//
// prof.cxd's step-cost cases (prof-040..043) are a CPU-cost gauge: a compiled
// step's cost against a native [$sum] calibration taken beside it. On Linux
// arm64 they red when graded beside the sibling shards and pass with the file
// alone, so the step measured the siblings' load. The shard holding prof.cxd is
// `alone`: graded after every other shard has exited, in a wave of its own.
fn test_a_step_cost_gauge_shard_is_graded_alone() {
	if !in_runner() {
		return
	}
	mut owner := ''
	mut alone := false
	for s in grader.load_shard_manifest() {
		if 'stdlib/prof.cxd' in s.files {
			owner = s.name
			alone = s.alone
		}
	}
	assert owner != '', 'no shard owns stdlib/prof.cxd'
	assert alone, 'shard ${owner} holds prof.cxd\'s step-cost gauges and must be alone=true'
	rows := [
		grader.FixtureShard{
			name: 'a'
		},
		grader.FixtureShard{
			name:  'g'
			alone: true
		},
		grader.FixtureShard{
			name: 'b'
		},
		grader.FixtureShard{
			name:  'h'
			alone: true
		},
	]
	assert launch_waves(rows) == [['a', 'b'], ['g'], ['h']]
	assert launch_waves([grader.FixtureShard{ name: 'g', alone: true }]) == [['g']]
	waves := launch_waves(grader.load_shard_manifest().filter(it.test == this_test))
	assert waves.last() == [owner], 'the alone shard ${owner} must be graded last, alone: ${waves}'
	for w in waves[..waves.len - 1] {
		assert owner !in w
	}
}

// https://github.com/cx-home/cx-private/issues/2183: a grade of io.cxd (its
// shard, selected to that one file) under a fresh TMPDIR leaves that TMPDIR
// as it found it — empty: each case that makes a temp dir or file removes it
// before it answers. Before, a grade left 51 `cxc<pid>-<n>` entries, and
// box-2's $TMPDIR held 171,371 of them; a parent of a quarter-million entries
// made every later realpath under it walk them (libc's getcwd fallback).
fn test_a_shard_grade_leaves_no_entry_in_tmpdir() {
	if !in_runner() {
		return
	}
	mut owner := ''
	for row in shards_here() {
		if 'stdlib/io.cxd' in row.files {
			owner = row.name
		}
	}
	if owner == '' {
		// io.cxd is another shard test file's: that file's run reads it
		return
	}
	box := os.join_path(os.temp_dir(), 'cxfx-tmpdir-probe-${os.getpid()}')
	os.rmdir_all(box) or {}
	os.mkdir_all(box) or { panic(err) }
	defer {
		os.rmdir_all(box) or {}
	}
	mut env := os.environ()
	env[shard_env] = owner
	env['CX_FIXTURE_FILES'] = 'stdlib/io.cxd'
	env['TMPDIR'] = box
	mut p := os.new_process(os.executable())
	p.set_environment(env)
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp()
	p.wait()
	rc := p.code
	p.close()
	assert rc == 0, 'the io.cxd grade (shard ${owner}) exited ${rc}: ${out#[-2000..]}'
	left := os.ls(box) or { []string{} }
	assert left.len == 0, 'a grade of io.cxd left ${left.len} entries in its TMPDIR (want 0; https://github.com/cx-home/cx-private/issues/2183): ${left#[..8]}'
}

fn test_stdlib_fixture_shards() {
	// The I1 epoch re-bless is closed (register R3.9): CX_BLESS=epoch without
	// an explicit `-d cx_epoch_bless` build is refused HERE, in the runner and
	// in every child, so the diagnostic names the process that was asked.
	assert grader.bless_refusal() == '', grader.bless_refusal()
	one := os.getenv(shard_env)
	if one != '' {
		grade_one(one)
		return
	}
	rows := shards_here()
	shards := rows.map(it.name)
	sel_note := if grader.selection().len > 0 {
		' and owns a file of CX_FIXTURE_FILES="${os.getenv('CX_FIXTURE_FILES')}"'
	} else {
		''
	}
	assert shards.len > 0, 'no shard in ${grader.manifest_path()} names ${this_test}${sel_note} — a step that grades nothing is not a pass'
	if os.getenv('CX_FIXTURE_SHARDS_SERIAL') == '1' {
		for shard in shards {
			grade_one(shard)
		}
		return
	}
	exe := os.executable()
	mut env := os.environ()
	mut failed := []string{}
	for wave in launch_waves(rows) {
		mut procs := []&os.Process{}
		for shard in wave {
			env[shard_env] = shard
			mut p := os.new_process(exe)
			p.set_environment(env)
			p.run()
			procs << p
		}
		for i, mut p in procs {
			p.wait()
			rc := p.code
			p.close()
			if rc != 0 {
				failed << '${wave[i]} (exit ${rc})'
			}
		}
	}
	assert failed.len == 0, 'stdlib fixture shards failed: ${failed.join(', ')} — their own output above names the cases'
}
