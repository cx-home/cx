module main

import cx
import fixtures
import os
import testenv

// ╔══════════════════════════════════════════════════════════════════════════╗
// ║  HEADLINE RE-BLESS SCOPING SCAN (A+B+C+D) — compared, not rewritten (#1621) ║
// ╚══════════════════════════════════════════════════════════════════════════╝
// Scopes the @CHOICE-1 headline re-bless BEFORE landing (user ruling 3a). For
// every conformance `in_cx` it runs the CURRENT cx.parse and classifies which
// bucket would re-shape the tree, so the affected-fixture list can be signed off
// in advance. The committed report is _gate_evidence/
// cxparse_headline_rebless_scope.md, and it is EVIDENCE the tree moves only
// deliberately (#1621): every run writes the fresh scan to
// vcx/target/cxparse_headline_rebless_scope.md (untracked) and COMPARES it
// with the committed file, failing with the first differing lines and the
// regenerate command when the in-cx census moved. Regenerate with
//   CX_REBLESS_SCAN_WRITE=1 make test-vcx-suite SUITE_FILES=vcx/tests/cxparse_headline_rebless_scan_test.v
// and commit the file. (It used to WRITE the tracked file on every run, which
// left every worktree and the post-merge checkout dirty.) Buckets:
//   A-WS    auto whitespace-array  ([ports 80 443] → cx:type="int[]"; contract: mixed children, no array)
//   B-COMMA auto comma-array       ([ports 80, 443] → cx:type="int[]"; contract: <cx:array>)
//   C-INFER inferred ::[]          ([xs::[] 1 2.0] → promotes to float[]; contract: keep [] heterogeneous)
//   D-TOP   bare scalar/atom doc   (`42` / `:ok` → cx:string; contract: cx:int / cx:atom)
// Explicit `::T[]` (T nonempty) is REPORTED separately as UNCHANGED (the contract
// keeps those — M-TYPED-ARRAY-1 already passes).

fn conformance_dir2() string {
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
}

// conformance_dir2_suites — the top-level suites, as full paths sorted by name: what stays
// in conformance/ and the data-language suites that left it for cx-core-data's
// pinned checkout (RULED: RS-7, RS-12). The union is the population this file
// has always read; a tree without the pin fails here instead of shrinking it.
fn conformance_dir2_suites() []string {
	pinned := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'deps', 'cx-core-data',
		'conformance'))
	assert os.is_dir(pinned), '${pinned} is not there -- run `make deps-sync`'
	mut out := []string{}
	for f in os.ls(conformance_dir2()) or { []string{} } {
		out << os.join_path(conformance_dir2(), f)
	}
	// a pinned suite this tree still carries under the same name is read from
	// this tree's copy, once (the files the allocation assigns and this tree
	// has not released yet)
	for f in os.ls(pinned) or { []string{} } {
		if !os.exists(os.join_path(conformance_dir2(), f)) {
			out << os.join_path(pinned, f)
		}
	}
	out.sort_with_compare(fn (a &string, b &string) int {
		return compare_strings(os.base(*a), os.base(*b))
	})
	return out
}

// has_top_level_comma reports a comma at bracket-depth 0 outside quotes in the
// element BODY (everything after the first WS run following the head name). Used
// only to split auto-arrays into WS- vs comma-shaped for the scope report.
fn has_top_level_comma(src string) bool {
	mut depth := 0
	mut in_sq := false
	mut in_dq := false
	for c in src {
		if in_sq {
			if c == `'` { in_sq = false }
			continue
		}
		if in_dq {
			if c == `"` { in_dq = false }
			continue
		}
		match c {
			`'` { in_sq = true }
			`"` { in_dq = true }
			`[`, `{`, `(` { depth++ }
			`]`, `}`, `)` { depth-- }
			`,` { if depth == 1 { return true } }
			else {}
		}
	}
	return false
}

struct ScopeRow {
	suite    string
	name     string
	bucket   string
	src      string
	dt       string
	sections string
}

// looks_typed reports whether a body token would autotype to a NON-string scalar
// (int/float/bool/atom/null/date) — the signal that a merged-text body would
// re-shape into typed children under @CHOICE-1. Cheap surface check (not the full
// classifier); used only for scope estimation of the MIXED bucket.
fn looks_typed(tok string) bool {
	if tok.len == 0 {
		return false
	}
	if tok == 'true' || tok == 'false' || tok == 'null' {
		return true
	}
	if tok[0] == `:` && tok.len > 1 {
		return true // atom
	}
	c0 := tok[0]
	if (c0 >= `0` && c0 <= `9`) || ((c0 == `-` || c0 == `+`) && tok.len > 1) {
		// numeric-ish (int/float/date all start with a digit or sign)
		mut seen_digit := false
		for ch in tok {
			if ch >= `0` && ch <= `9` {
				seen_digit = true
			} else if ch in [`.`, `-`, `+`, `e`, `E`, `_`, `:`, `T`, `Z`, `x`, `X`] {
				continue
			} else if (ch >= `a` && ch <= `f`) || (ch >= `A` && ch <= `F`) {
				continue // hex
			} else {
				return false // a bareword like `a-b` or `404-error`
			}
		}
		return seen_digit
	}
	return false
}

// mixed_text_reshapes reports whether any TextNode child carries ≥2 WS tokens of
// which ≥1 looks_typed — i.e. the contract would split it into typed items where
// the current parser merged prose+scalars into one text node (@CHOICE-1 bucket A).
fn mixed_text_reshapes(e cx.Element) bool {
	mut typed_items := 0
	mut text_typed := false
	for it in e.items {
		if it.is_text_node() {
			toks := it.text_node().value.split_any(' \t\r\n').filter(it.len > 0)
			if toks.len >= 2 {
				mut n := 0
				for t in toks {
					if looks_typed(t) {
						n++
					}
				}
				if n >= 1 {
					text_typed = true
				}
			}
		}
		if it.is_scalar_node() {
			typed_items++
		}
	}
	// also: a body that is ≥2 items mixing a scalar with text/child (already split)
	return text_typed || (typed_items >= 1 && e.items.len >= 2)
}

fn classify_in_cx(src string) (string, string) {
	// returns (bucket, data_type-or-note); '' bucket = no re-shape
	doc := cx.parse(src) or { return '', 'REJECT' }
	roots := doc.elements
	if roots.len == 0 {
		return '', 'empty'
	}
	// D-TOP: a single bare scalar/atom/number document (no element wrapper).
	if roots.len == 1 {
		r0 := roots[0]
		if r0.is_scalar_node() {
			if r0.scalar_kind() == .string_type {
				return 'D-TOP', 'top-string (would retype int/atom/…)'
			}
		}
		if r0.is_text_node() {
			return 'D-TOP', 'top-text (would retype)'
		}
	}
	if roots.len != 1 {
		return '', 'multi'
	}
	el := roots[0]
	if !el.is_element() {
		return '', 'non-element'
	}
	e := el.element()
	dt := e.data_type() or { '' }
	explicit_ann := src.contains('::')
	if explicit_ann && src.contains('::[]') {
		return 'C-INFER', dt
	}
	if dt.ends_with('[]') {
		if explicit_ann {
			return 'UNCHANGED-EXPLICIT', dt // ::T[] — contract keeps it
		}
		if has_top_level_comma(src) {
			return 'B-COMMA', dt
		}
		return 'A-WS', dt
	}
	// A-MIXED: merged prose+scalar body the contract would split into typed items.
	if mixed_text_reshapes(e) {
		return 'A-MIXED', dt
	}
	return '', dt
}

fn test_headline_rebless_scope() {
	files := conformance_dir2_suites()
	mut rows := []ScopeRow{}
	mut counts := map[string]int{}
	mut total := 0
	for path in files {
		f := os.base(path)
		if !f.ends_with('.cxd') {
			continue
		}
		for c in fixtures.load_fixtures(path) {
			src := c.sections['in_cx'].trim_space()
			if src == '' || src == '[ignored]' || src == '[empty]' {
				continue
			}
			total++
			bucket, dt := classify_in_cx(src)
			if bucket == '' {
				continue
			}
			// which expected sections this fixture carries (what re-blesses)
			mut secs := []string{}
			for k, _ in c.sections {
				if k.starts_with('out_') {
					secs << k
				}
			}
			secs.sort()
			counts[bucket]++
			rows << ScopeRow{
				suite:    f
				name:     c.name
				bucket:   bucket
				src:      src.replace('\n', '\\n')
				dt:       dt
				sections: secs.join(',')
			}
		}
	}

	mut r := []string{}
	r << '# cxparse headline (A+B+C+D) re-bless SCOPE'
	r << ''
	r << 'Generated by cxparse_headline_rebless_scan_test.v over conformance/*.cxd.'
	r << 'Classifies each `in_cx` by the bucket that would re-shape its parse tree'
	r << 'under the @CHOICE-1 headline. UNCHANGED-EXPLICIT = `::T[]` annotated arrays'
	r << 'the contract KEEPS (listed for contrast, NOT a re-bless).'
	r << ''
	r << '## Counts (over ${total} in-cx inputs)'
	r << ''
	mut keys := []string{}
	for k, _ in counts {
		keys << k
	}
	keys.sort()
	for k in keys {
		r << '- **${k}**: ${counts[k]}'
	}
	r << ''
	r << '## Affected fixtures (re-bless candidates; UNCHANGED-EXPLICIT excluded)'
	r << ''
	for want in ['A-WS', 'A-MIXED', 'B-COMMA', 'C-INFER', 'D-TOP'] {
		r << '### ${want}'
		r << ''
		for row in rows {
			if row.bucket == want {
				r << '- [${row.suite}] ${row.name} — `${row.src}` → dt=`${row.dt}` (out: ${row.sections})'
			}
		}
		r << ''
	}
	r << '## UNCHANGED-EXPLICIT (`::T[]` — contract keeps; for contrast only)'
	r << ''
	for row in rows {
		if row.bucket == 'UNCHANGED-EXPLICIT' {
			r << '- [${row.suite}] ${row.name} — `${row.src}` → dt=`${row.dt}`'
		}
	}

	fresh := r.join('\n')
	// The fresh scan always lands under vcx/target/ (untracked, like every
	// other run artifact), so a failed comparison leaves the file to diff.
	target_dir := os.norm_path(os.join_path(os.dir(@FILE), '..', 'target'))
	os.mkdir_all(target_dir) or { panic('cannot create ${target_dir}: ${err}') }
	fresh_path := os.join_path(target_dir, rebless_scope_name)
	os.write_file(fresh_path, fresh) or { panic('cannot write ${fresh_path}: ${err}') }
	// _gate_evidence/ is repo=cx (RULED: D68a, K7a crossing 2a); see
	// testenv.front_door_root()'s own doc comment. The "public clone" branch
	// below already handles the front-door-less standalone fallback.
	ev_dir := os.join_path(testenv.front_door_root(), '_gate_evidence')
	tracked := os.join_path(ev_dir, rebless_scope_name)
	if os.getenv('CX_REBLESS_SCAN_WRITE') == '1' {
		os.mkdir_all(ev_dir) or { panic('cannot create evidence dir: ${err}') }
		os.write_file(tracked, fresh) or { panic('cannot write scope report: ${err}') }
		println('cxparse_headline_rebless_scan: CX_REBLESS_SCAN_WRITE=1 — wrote ${tracked}; commit it')
		return
	}
	// _gate_evidence/ is deliberately unpublished (allowlist), so a fresh
	// PUBLIC clone has no committed report to compare with — writing into it
	// was once the suite's one public-clone panic (the previous release's §11
	// catch). There the fresh scan under vcx/target/ is the whole output.
	if !os.exists(tracked) {
		println('cxparse_headline_rebless_scan: no committed ${tracked} (a public clone) — fresh scan at ${fresh_path}, nothing to compare')
		return
	}
	committed := os.read_file(tracked) or { panic('cannot read ${tracked}: ${err}') }
	if committed != fresh {
		assert false, rebless_scope_drift(committed, fresh, tracked, fresh_path)
	}
}

const rebless_scope_name = 'cxparse_headline_rebless_scope.md'

// rebless_scope_drift names the first differing lines of the committed report
// against the fresh scan (at most five) and the one-line regenerate command.
fn rebless_scope_drift(committed string, fresh string, tracked string, fresh_path string) string {
	a := committed.split('\n')
	b := fresh.split('\n')
	n := if a.len > b.len { a.len } else { b.len }
	mut diffs := []string{}
	for i in 0 .. n {
		la := if i < a.len { a[i] } else { '<end of file>' }
		lb := if i < b.len { b[i] } else { '<end of file>' }
		if la != lb {
			diffs << '  line ${i + 1}: committed `${la}`'
			diffs << '  line ${i + 1}: fresh     `${lb}`'
			if diffs.len >= 10 {
				break
			}
		}
	}
	return 'the committed ${tracked} is STALE against the in-cx census of this tree ' +
		'(fresh scan: ${fresh_path}); first differing lines:\n' + diffs.join('\n') +
		'\nRegenerate and commit: CX_REBLESS_SCAN_WRITE=1 make test-vcx-suite SUITE_FILES=vcx/tests/cxparse_headline_rebless_scan_test.v'
}
