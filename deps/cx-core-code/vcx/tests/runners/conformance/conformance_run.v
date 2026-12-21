module main

import os
import grading
import fixtures

// conformance_run — the DOCUMENT runner: this repository's suite list, the
// #1026 refusal of an all-program suite, and the cmp-005 gauge's own process.
//
// The grading core is not here any more. #1631 (RULED: RS-16) moved it —
// parse_suite, run_test and every helper, verbatim — into `vcx/corpus/document`,
// and D56a moved it on, unchanged, into cx-core-data's `grading` module (the
// pin's vcx/grading/document.v): a module both shipped `cx` binaries link, so
// `cx corpus` grades a document suite with the SAME core this runner does. The file keeps what is genuinely
// this repository's: which suites `make -C vcx conform` drives (the list in
// `main`, which check-conformance-coverage reads), the refusal below, and the
// `--bounded-memory-probe` entry the gauge re-executes (#1364).

fn run_suite(path string) bool {
	tests := grading.parse_suite(path)

	// ADVIS-1 (RULED: QUAL-1 (b)): the shared loader's refusal first — an element
	// gate= no lane can grade, or an advisory case naming no open issue — with
	// the exit status and the text `cx corpus` uses for the same file.
	gate_refusal := fixtures.load_suite(path).gate_refusal()
	if gate_refusal != '' {
		eprintln('${path}: REFUSED — ${gate_refusal}')
		exit(2)
	}

	// Refuse a suite this runner cannot judge AT ALL, rather than printing a
	// column of fictional results (#1026). Loud (exit 2, the setup-failure
	// class) so it can never read as a lane that ran and was fine.
	mut judgeable := 0
	for t in tests {
		if !grading.is_program_eval_case(t) {
			judgeable++
		}
	}
	if tests.len > 0 && judgeable == 0 {
		eprintln('${path}: REFUSED — every one of its ${tests.len} cases is a PROGRAM-EVAL')
		eprintln('  fixture ([in-code …]), and conformance_run.v is the DOCUMENT lane: it')
		eprintln('  parses [in-cx …] and checks out-ast / out-cx / out-hash-eq. It has no')
		eprintln('  evaluator, so running this suite here would report vacuous passes and')
		eprintln('  false [out-err …] reds (#1026) — not a verdict about the suite.')
		eprintln('')
		eprintln('  Run it through the lane that owns it:')
		eprintln('      make -C vcx test-vcx-suite')
		eprintln('  which reaches it via vcx/tests/code_eval_fixtures_test.v — the runner')
		eprintln('  that actually evaluates [in-code …] under the gates.cxd policy.')
		exit(2)
	}

	// The mirror of that refusal one layer down (#1635): a DOCUMENT case whose
	// sections this core never reads — another runner's shape — would PASS here
	// having checked nothing, which is how streaming_write.cxd's 18 cases read
	// as 18 passes in conform-all. `cx corpus` refuses such a file by name with
	// the same text; so does this runner.
	refusal := grading.refusal_lines(path, tests, 'the document runner does not grade')
	if refusal.len > 0 {
		for l in refusal {
			eprintln(l)
		}
		exit(2)
	}

	// The cmp-005 gauge re-executes THIS binary with --bounded-memory-probe
	// (see main), so the loop runs in a process of its own (#1364).
	verdicts := grading.grade_cases(tests, grading.Options{
		probe_exe: os.executable()
	})
	return grading.report(path, verdicts, false)
}

fn main() {
	// R3.9 fail-loud: on a disarmed build (no -d cx_epoch_bless), asking for
	// the epoch re-bless is an ERROR, never a silently-ignored env var.
	$if !cx_epoch_bless ? {
		if os.getenv('CX_BLESS') == 'epoch' {
			eprintln('CX_BLESS=epoch REFUSED: the I1 epoch is closed; a re-bless build requires explicit -d cx_epoch_bless (remediation register R3.9)')
			exit(1)
		}
	}
	args := os.args[1..]
	// #1364: the cmp-005 gauge's own process — this binary re-executed by the
	// parent runner. Prints "baseline stress" in bytes and exits.
	if args.len == 6 && args[0] == '--bounded-memory-probe' {
		schema_cx := os.read_file(args[1]) or {
			eprintln('bounded-memory-probe: ${err}')
			exit(1)
		}
		b, st := grading.bounded_memory_probe(schema_cx, args[2].int(), args[3].int(), args[4].int(),
			args[5].int()) or {
			eprintln('bounded-memory-probe: ${err}')
			exit(1)
		}
		println('${b} ${st}')
		exit(0)
	}

	// Default: run ALL suites in ONE process (the #795 batch,
	// 2026-08-15: the previous 8-file subset left the transparency /
	// chunked / compression / schema-driven / atoms / delimited /
	// yaml / conversions / table / diff / lint / include / lockfile /
	// streaming-write suites OUTSIDE every union target — the
	// unwired-gate class; and fanning the per-suite make targets into
	// the parallel union OOM-killed the box with 27 concurrent `v run`
	// compiles. One compile, one process, every suite. The Arrow lane
	// stays its own target/runner (needs libcx_arrow at build time);
	// fmt stays its own target (a different runner).
	suites := if args.len > 0 {
		args
	} else {
		[
			'../deps/cx-core-data/conformance/core.cxd',
			'../deps/cx-core-data/conformance/extended.cxd',
			'../deps/cx-core-data/conformance/xml.cxd',
			'../deps/cx-core-data/conformance/md.cxd',
			'../deps/cx-core-data/conformance/namespaces.cxd',
			'../deps/cx-core-data/conformance/identity_hash.cxd',
			'../deps/cx-core-data/conformance/ast_bin.cxd',
			'../deps/cx-core-data/conformance/operator_heads.cxd',
			'../deps/cx-core-data/conformance/identity.cxd',
			'../deps/cx-core-data/conformance/table.cxd',
			'../deps/cx-core-data/conformance/table_transparency.cxd',
			'../deps/cx-core-data/conformance/atoms.cxd',
			'../deps/cx-core-data/conformance/delimited.cxd',
			'../deps/cx-core-data/conformance/yaml.cxd',
			'../deps/cx-core-data/conformance/conversions.cxd',
			'../deps/cx-core-data/conformance/data_bin_chunked.cxd',
			'../deps/cx-core-data/conformance/data_bin_compression.cxd',
			'../deps/cx-core-data/conformance/data_bin_schema_driven.cxd',
			'../deps/cx-core-data/conformance/schema_validate.cxd',
			// diff.cxd / lint.cxd are NOT here (#1134). They were, and this
			// runner has no branch for their `[in-a]`/`[in-b]` +
			// `[expected-unified]`/`[expected-summary]` shape, so all 34 cases
			// returned an empty failure list and PRINTED PASS without running —
			// the same vacuous-verdict class as #1127, one layer down (the
			// ASSERTION layer rather than input dispatch). One case-shape, one
			// runner: they are graded by tests/runners/diff_lint/
			// diff_lint_conform.v, reached from `make -C vcx conform-diff` /
			// `conform-lint`, which test-vcx-conform now runs — that wiring
			// landed WITH this removal, because the dedicated runner was not in
			// any `make test` lane before it (measured), so dropping the suites
			// here without it would have traded a false count for a real
			// coverage hole.
			'../deps/cx-core-data/conformance/include.cxd',
			// streaming_write.cxd is NOT here (#1635). Its cases carry only
			// [events]/[format]/[expect-ok*]/[expect-err] — the streaming
			// writer's shape, graded by tests/runners/streaming_write/
			// streaming_write_run.v — and this runner, reading none of those
			// sections, printed 18 PASS lines for it while the real runner sat
			// in no `make test` step. The #1134 story again; test-vcx-conform
			// now runs `conform-streaming-write`, and the refusal in run_suite
			// keeps the file from coming back here.
			'../deps/cx-core-data/conformance/lockfile.cxd',
		]
	}

	mut all_pass := true
	for suite in suites {
		if !run_suite(suite) { all_pass = false }
	}

	if !all_pass { exit(1) }
}
