// grading/difflint.v — the `cx diff` and `cx lint` suite cores, one case at a
// time (RULED: RS-31, D55c; D56a).
//
// These are the loops tests/runners/diff_lint/diff_lint_conform.v ran, moved
// unchanged the way #1631 moved the document runner's core (D55c put them in
// cx's `vcx/corpus/difflint`; D56a moved them, unchanged, into this module),
// so both shipped `cx` binaries grade conformance/diff.cxd and
// conformance/lint.cxd with the SAME code the runner does: the runner keeps
// its suite loop and its output, `cx corpus` prints the verb's lines, and both
// judge a case here. Both cores are Ring 0: they call `cx` only.
//
// A grade answers the failures of one case as SUFFIXES of the line the runner
// prints — `FAIL <name><suffix>`, each suffix beginning `: ` or ` (` exactly as
// the runner wrote it — so the runner's output is byte-identical to before the
// move; an empty list is a pass.
module grading

import cx

// strip_blank_edges drops leading/trailing BLANK lines from a section body —
// the normalization the runner applied to the loader's byte-exact bodies. The
// document and fmt cores carried byte-identical private copies of it before
// D56a put the four cores in one module; this is the one they all call.
pub fn strip_blank_edges(s string) string {
	mut lines := s.split('\n')
	for lines.len > 0 && lines[0].trim_space() == '' { lines.delete(0) }
	for lines.len > 0 && lines[lines.len - 1].trim_space() == '' { lines.delete(lines.len - 1) }
	return lines.join('\n')
}

// ── what each lane reads ─────────────────────────────────────────────────────

// diff_sections are the keys the diff core reads; lint_sections the lint core's.
pub const diff_sections = ['in_a', 'in_b', 'expected_unified', 'expected_summary']
pub const lint_sections = ['in_cx', 'expected_check_count', 'expected_check', 'expected_severity',
	'expected_refusal']

// diff_checks / lint_checks are the keys that make a case more than a run: a
// case carrying none of them would pass having compared nothing (#1134).
pub const diff_checks = ['expected_unified', 'expected_summary']
pub const lint_checks = ['expected_check_count', 'expected_check', 'expected_severity',
	'expected_refusal']

// ── diff ─────────────────────────────────────────────────────────────────────

// grade_diff judges one `cx diff` case: cx_text_diff over [in-a]/[in-b], its
// unified rendering against [expected-unified] when the case declares one, its
// summary against [expected-summary] when non-empty. `sections` are the
// loader's bodies with their blank edges stripped.
pub fn grade_diff(sections map[string]string) []string {
	a := sections['in_a'] or { '' }
	b := sections['in_b'] or { '' }
	expected_unified := sections['expected_unified'] or { '' }
	expected_summary := sections['expected_summary'] or { '' }

	changes := cx.cx_text_diff(a, b) or { return [': cx_text_diff error: ${err}'] }
	actual_unified := cx.diff_render_unified(changes, false)
	actual_summary := cx.diff_render_summary(changes)

	mut out := []string{}
	// Compare unified output only when the fixture declares an
	// expected_unified section. Many summary-only fixtures
	// (where expected_summary is the only assertion) intentionally
	// omit expected_unified — the unified output is non-empty for
	// any non-equivalent pair, so requiring it == '' would be a
	// blanket failure for everything but the no-op case.
	if 'expected_unified' in sections {
		if actual_unified != expected_unified {
			out << ' (unified):\n expected: ${expected_unified.replace('\n', '\\n')}\n actual: ${actual_unified.replace('\n', '\\n')}'
		}
	}
	if expected_summary != '' {
		if actual_summary != expected_summary {
			out << ' (summary): expected "${expected_summary}", actual "${actual_summary}"'
		}
	}
	return out
}

// ── lint ─────────────────────────────────────────────────────────────────────

// grade_lint judges one `cx lint` case: cx_text_lint over [in-cx], the finding
// count against [expected-check-count], and — when exactly one finding came
// back — its check and severity against [expected-check]/[expected-severity].
// [expected-refusal] (#1526, RULED: TRAP-1) pins a lint that REFUSES the input
// rather than reporting findings; a case that declares it fails when lint
// returns findings instead.
pub fn grade_lint(sections map[string]string) []string {
	input := sections['in_cx'] or { '' }
	expected_count_str := sections['expected_check_count'] or { '' }
	expected_check := sections['expected_check'] or { '' }
	expected_severity := sections['expected_severity'] or { '' }
	expected_refusal := sections['expected_refusal'] or { '' }

	findings := cx.cx_text_lint(input, cx.LintOptions{ disabled: []string{}, only: '' }) or {
		if expected_refusal != '' {
			if err.msg() == expected_refusal {
				return []
			}
			return [': expected refusal "${expected_refusal}", got "${err.msg()}"']
		}
		return [': cx_text_lint error: ${err}']
	}
	if expected_refusal != '' {
		return [': expected refusal "${expected_refusal}", got ${findings.len} finding(s)']
	}

	mut out := []string{}
	if expected_count_str != '' {
		expected_count := expected_count_str.int()
		if findings.len != expected_count {
			mut lines := [': expected ${expected_count} finding(s), got ${findings.len}']
			for f in findings {
				lines << ' - ${f.check} ${cx.severity_str_pub(f.severity)}: ${f.message}'
			}
			return [lines.join('\n')]
		}
	}
	if findings.len == 1 {
		if expected_check != '' && findings[0].check != expected_check {
			out << ': expected check ${expected_check}, got ${findings[0].check}'
		}
		if expected_severity != '' && cx.severity_str_pub(findings[0].severity) != expected_severity {
			out << ': expected severity ${expected_severity}, got ${cx.severity_str_pub(findings[0].severity)}'
		}
	}
	return out
}
