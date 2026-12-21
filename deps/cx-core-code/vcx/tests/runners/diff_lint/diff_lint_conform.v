module main

// Runner for conformance/diff.txt and conformance/lint.txt fixture
// files. Mirrors conformance_run.v's section-parsing format but
// runs cx_text_diff / cx_text_lint instead of parse/emit.
//
// Per internal design record internal design record

import os
import fixtures
import grading

// The per-case cores moved, unchanged, into vcx/corpus/difflint (RULED: RS-31,
// D55c) and from there into cx-core-data's `grading` module (D56a), so
// `cx corpus` grades diff.cxd and lint.cxd with the SAME code this runner does. This file keeps its suite loop and its output, byte-identical.

struct DiffLintCase {
mut:
	name string
	level string
	tags []string
	sections map[string]string
}

// strip_blank_edges reproduces the former flush() normalization: drop
// leading/trailing BLANK lines from a section body, applied to the loader's
// byte-exact body so the runner sees byte-identical sections vs the old .txt.
fn strip_blank_edges(s string) string {
	return grading.strip_blank_edges(s)
}

// parse_suite loads a .cxd suite (diff.cxd / lint.cxd) via fixtures.load_fixtures,
// replacing the bespoke `=== test:` / `--- key` scanner. level/tags come from
// the case attr / [tags] element; the runner keys into t.sections[name] by
// presence exactly as before.
fn parse_suite(path string) []DiffLintCase {
	mut tests := []DiffLintCase{}
	for c in fixtures.load_fixtures(path) {
		mut t := DiffLintCase{
			name:     c.name
			level:    c.level
			tags:     c.tags
			sections: map[string]string{}
		}
		for k, v in c.sections {
			t.sections[k] = strip_blank_edges(v)
		}
		tests << t
	}
	return tests
}

// run_suite grades every case of one suite with `grade` and prints each
// failure as `FAIL <name><suffix>` on stderr — the lines the runner printed
// before the move, one per failed check.
fn run_suite(path string, grade fn (sections map[string]string) []string) (int, int) {
	tests := parse_suite(path)
	mut passed := 0
	mut failed := 0
	for t in tests {
		failures := grade(t.sections)
		if failures.len == 0 {
			passed++
			continue
		}
		for f in failures {
			eprintln('FAIL ${t.name}${f}')
		}
		failed++
	}
	return passed, failed
}

fn run_diff_suite(path string) (int, int) {
	return run_suite(path, grading.grade_diff)
}

fn run_lint_suite(path string) (int, int) {
	return run_suite(path, grading.grade_lint)
}

fn main() {
	args := os.args[1..]
	if args.len == 0 {
		eprintln('Usage: diff_lint_conform <diff|lint> <fixture.txt>')
		exit(2)
	}
	mode := args[0]
	path := args[1]
	mut p := 0
	mut f := 0
	if mode == 'diff' {
		p, f = run_diff_suite(path)
	} else if mode == 'lint' {
		p, f = run_lint_suite(path)
	} else {
		eprintln('unknown mode: ${mode}')
		exit(2)
	}
	println('${path}: ${p} passed, ${f} failed')
	if f > 0 { exit(1) }
}
