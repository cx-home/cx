// `cx corpus FILE…` — the binary grades a module corpus file itself
// (#1591 D13a).
//
// ── Why this verb exists ────────────────────────────────────────────────────
//
// #1589 promises a component repository "its corpus against a downloaded `cx`,
// minutes, no toolchain". Until this verb, that sentence had nothing behind
// it: every `.cxd` grader in the tree was a V program under `vcx/tests/`
// (`code_eval_fixtures*_test.v` + `fixtures_grader/`, the document runner
// `runners/conformance/conformance_run.v`, `runners/profile_gate/`), so a
// pure-CX repository could ship a corpus and had no way to grade it. The
// extract-sso extraction named that as its one blocker (REPORT.md flag F-2:
// `conformance/platform/sso.cxd`, 72 cases, gradeable only where the V grader
// is). D13a rules the answer: `cx` on PATH plus the repository's own `.cxd`.
//
// ── Where the verb's body is (RULED: D56a) ──────────────────────────────────
//
// The verb's body — the argv, the gate-policy discovery, the file-level choice
// among the lanes, the refusals, the lines and the exit statuses — is
// `grading.run_corpus`, in cx-core-data's `grading` module (compiled from the
// pin, deps/cx-core-data/vcx/grading/), beside the lane cores a DATA corpus
// file needs: the document runner's core (#1631) and the `cx diff` / `cx lint`
// / `cx fmt` / streaming-writer cores (RULED: RS-31, D55c), all moved there
// unchanged from this tree's vcx/corpus/{document,difflint,fmtlane,streaming}.
// The data cx is built from cx-core-data and cannot import this tree's code;
// with the body there, it grades a data corpus file with its own build and
// `cx corpus` means the same in both binaries (the extraction gate's CLI lane
// pins that byte for byte).
//
// What stays HERE is the one lane only a binary with an evaluator can run: the
// PROGRAM lane. A `[case …]` with an `[in-code …]` program is the MODULE corpus
// shape, judged on `[out-text …]` / `[out-multiset …]` / `[out-err …]` under
// the case's `grant=`, `argv=`, `tol=`, `strict-mode` tag and its `gate=` — its
// own, else its `[test-suite]` element's (D49a), else the policy's suite
// default — with `packs=` read against THIS binary's own composition. The loop
// is `corpus.grade_files` (vcx/corpus, which the shards and the driver call
// too — the 1408-a rule, one owner per question, one level out), and this
// file hands it to the shared body as its ProgramLane. The data profile hands
// `grading.NoEvaluator`, which names those cases OTHER-LANE instead.
module main

import code
import corpus
import grading
import os

// EvalLane is this binary's program lane: every `[in-code …]` case of the file
// graded by the shards' loop, one record per case in file order, the document
// cases among them left (status '') to the shared body's document lane.
struct EvalLane {
	ceiling string // `--ceiling=SPEC` (cx-private#734): every case's grant= narrowed to it
}

fn (e EvalLane) grade(path string, gates string, suite string, manual_clock bool) []grading.Verdict {
	mut program_cases := 0
	for f in corpus.parse_fixtures_in(path) {
		if f.in_code != '' {
			program_cases++
		}
	}
	if program_cases == 0 {
		return []grading.Verdict{}
	}
	// cx-private#1813 §12 (RULED: GAPS-1): a case's relative `[?lib './x.cx']`
	// resolves against the corpus FILE's directory — the module root of every
	// case in it — not the directory the grader was started in, so a corpus
	// shipped beside its module grades from anywhere (cx-home/cx-examples#6).
	// An absolute path and a registered name are unchanged.
	code.module_set_default_root(os.dir(os.real_path(path)))
	defer {
		code.module_set_default_root('')
	}
	o := corpus.grade_files(corpus.Options{
		corpus_root:  ''
		gates_path:   gates
		suite:        suite
		manual_clock: manual_clock
		file_ms:      false
		skip_packs:   true
		record:       true
		ceiling:      e.ceiling
	}, [path])
	fname := os.base(path)
	mut out := []grading.Verdict{cap: o.records.len}
	for r in o.records {
		out << if r.status == 'other-lane' { grading.Verdict{} } else { program_verdict(o, fname, r) }
	}
	return out
}

// run_corpus is the verb: the shared body, with this binary's program lane.
//
// `--ceiling=SPEC` (cx-private#734) is this binary's alone — only the program
// lane evaluates effects — so it is read HERE and the rest of the argv goes to
// the shared body unchanged: SPEC is a host grant spec (the `grant=` / ABI
// spelling: `read=/w write=/w`, `net=host:443`, `''` for none), checked by the
// one parser that admits a grant, and every case's grant= is narrowed to it.
// It is what makes a corpus a sound HERMETIC step: the executor (flow.md
// §4.26) gives the step a work directory, and no case of the corpus is granted
// past it. An invocation case is refused under a ceiling (its argv names its
// own grants).
fn run_corpus(args []string) {
	mut rest := []string{cap: args.len}
	mut ceiling := ''
	mut has_ceiling := false
	for a in args {
		if a.starts_with('--ceiling=') {
			ceiling = a.all_after('--ceiling=')
			has_ceiling = true
			continue
		}
		rest << a
	}
	if has_ceiling {
		code.caps_spec_parse(if ceiling.trim_space() == 'none' { '' } else { ceiling }) or {
			eprintln('cx corpus: --ceiling=${ceiling} is not a grant spec: ${err.msg()}')
			exit(2)
		}
		if ceiling.trim_space() == '' {
			// an empty ceiling is the EMPTY set — no case may hold any grant.
			// caps_spec_within_ceiling reads '' that way; the field's '' means
			// "no ceiling", so the empty set travels as 'none'.
			ceiling = 'none'
		}
	}
	grading.run_corpus(rest, EvalLane{
		ceiling: ceiling
	})
}

// program_verdict turns one program-lane record into the line `report` prints.
fn program_verdict(o corpus.Outcome, fname string, r corpus.CaseRecord) grading.Verdict {
	if r.status in ['skip', 'skip-pack'] {
		return grading.Verdict{
			id:     r.id
			status: 'skip'
			note:   r.note
		}
	}
	lines := corpus.failures_for(o, fname, r.id)
	// r.us: the case's in-process wall time, which `--times` prints (GAPS-1,
	// cx-private#1813 §24).
	if lines.len == 0 {
		return grading.Verdict{
			id:     r.id
			status: 'pass'
			us:     r.us
		}
	}
	// The gates.cxd model: an advisory case is the spec-first frontier — its
	// failures are RUN and REPORTED but do NOT block the gate.
	return grading.Verdict{
		id:     r.id
		status: if r.gate == 'advisory' { 'advisory-red' } else { 'fail' }
		lines:  lines
		us:     r.us
	}
}

// corpus_help is the shared body's help text (both binaries print it).
const corpus_help = grading.corpus_help
