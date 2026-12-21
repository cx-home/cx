module fixtures

import os

// Regression tests for the CX-native fixture loader: a parser canary (inline,
// file-free bootstrap guard) plus validation against the hardest .cxd suites
// (code.cxd: 591 cases, `---` inside RawText, `#]` splits; schema_validate:
// typed atom-array / bool sections).

fn probe_base() string {
	return os.join_path(os.dir(@FILE), '..', '..', 'conformance')
}

// Parser canary (bootstrap guard). Parses a tiny INLINE .cxd-shaped document
// — no file load — and asserts the loader's parse path is alive. If the
// structural CX parser regresses, THIS fails with a precise error independent
// of any conformance/*.cxd file, pinpointing "the parser that reads fixtures
// is broken" vs "a fixture's logic failed". The file-based loaders panic
// loudly; this canary names the cause.
fn test_loader_parser_canary() {
	src := '[test-suite name=canary
 [case id=c1 level=core
  [tags smoke]
  [in-cx [#
[p hi]
#]]
  [out-text [#
HI
#]]
 ]
]
'
	cases := parse_fixture_suite(src, '<canary>')
	assert cases.len == 1, 'canary: expected 1 case, got ${cases.len}'
	c := cases[0]
	assert c.name == 'c1', 'canary: name=${c.name}'
	assert c.level == 'core', 'canary: level=${c.level}'
	assert c.tags == ['smoke'], 'canary: tags=${c.tags}'
	assert c.sections['in_cx'] == '[p hi]', 'canary: in_cx=${c.sections['in_cx']}'
	assert c.sections['out_text'] == 'HI', 'canary: out_text=${c.sections['out_text']}'
}

fn test_probe_loader_counts() {
	// Load the hardest suites; each must yield cases, each with a name.
	// (Exact counts aren't asserted — the conformance .txt churn; the Python
	// audit proves .cxd ≡ .txt losslessly.) The suites THIS repository carries:
	// code.cxd and code_diagram.cxd are the language's corpora and live with it,
	// where every grader that reads them goes through this same loader (RULED:
	// RS-7, RS-12).
	for f in ['core.cxd', 'extended.cxd', 'xml.cxd', 'schema_validate.cxd'] {
		cases := load_fixtures(os.join_path(probe_base(), f))
		eprintln('${f}: ${cases.len} cases')
		assert cases.len > 0, '${f}: no cases'
		for c in cases {
			assert c.name != '', '${f}: empty case name'
		}
	}
}

fn test_probe_schema_validate_typed() {
	sv := load_fixtures(os.join_path(probe_base(), 'schema_validate.cxd'))
	mut saw_codes := false
	mut saw_valid := false
	for c in sv {
		if codes := c.sections['sv_expected_codes'] {
			// must be a bare comma-joined code list, e.g. "S002,S004"
			assert !codes.contains(':'), 'codes leaked atom colon: ${codes}'
			assert !codes.contains('['), 'codes leaked array bracket: ${codes}'
			saw_codes = true
		}
		if v := c.sections['sv_assert_valid'] {
			assert v == '1' || v == '0', 'sv_assert_valid not 1/0: ${v}'
			saw_valid = true
		}
	}
	assert saw_codes, 'no sv_expected_codes reconstructed'
	assert saw_valid, 'no sv_assert_valid reconstructed'
}

fn test_probe_rawtext_hash_split() {
	// extended.cxd carries `[message body=[# raw [literal] content #]]` whose
	// payload contains a literal `#]` (split across RawText siblings). Verify
	// it rejoins exactly.
	ex := load_fixtures(os.join_path(probe_base(), 'extended.cxd'))
	mut saw := false
	for c in ex {
		for _, body in c.sections {
			if body.contains('raw [literal] content #]') {
				saw = true
			}
		}
	}
	assert saw, 'literal #] payload did not rejoin'
}

// D49a (#1633, RULED: RS-27): a suite's gate status lives ON its element. The
// loader reads `gate=` / `reason=` off `[test-suite …]`, and a case that
// carries no `gate=` of its own inherits the suite's — so every lane that
// resolves a case's gate (the program grader, `cx corpus`, the document
// runner, the profile gate) reads the element without a second lookup, and a
// per-case `gate=` still outranks it.
fn test_suite_element_gate_is_read_and_inherited() {
	src := "[test-suite name=adv ring=2 gate=advisory reason='not built yet' issue='example/fixture#1'
 [case id=a1 level=core
  [in-code [#
[+ 1 2]
#]]
  [out-text [#
3
#]]
 ]
 [case id=a2 level=core gate=enforced
  [in-code [#
[+ 1 2]
#]]
  [out-text [#
3
#]]
 ]
]
"
	s := parse_fixture_suite_meta(src, '<suite-gate>')
	assert s.gate == 'advisory', 'suite gate=${s.gate}'
	assert s.reason == 'not built yet', 'suite reason=${s.reason}'
	assert s.gate_refusal() == '', s.gate_refusal()
	assert s.cases.len == 2
	assert s.cases[0].gate == 'advisory', 'a case with no gate= inherits the suite element: ${s.cases[0].gate}'
	assert s.cases[1].gate == 'enforced', 'a per-case gate= outranks the suite element: ${s.cases[1].gate}'
}

fn test_suite_element_without_gate_leaves_cases_unset() {
	src := '[test-suite name=plain ring=1
 [case id=p1 level=core
  [in-code [#
[+ 1 2]
#]]
  [out-text [#
3
#]]
 ]
]
'
	s := parse_fixture_suite_meta(src, '<suite-plain>')
	assert s.gate == ''
	assert s.gate_refusal() == ''
	assert s.cases[0].gate == '', 'no gate anywhere stays unset (= enforced): ${s.cases[0].gate}'
}

fn test_suite_element_gate_refusals_name_the_value_and_the_missing_reason() {
	bad := parse_fixture_suite_meta("[test-suite name=b ring=1 gate=pending reason='x'
 [case id=b1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]]
",
		'<suite-bad>')
	r1 := bad.gate_refusal()
	assert r1.contains('gate=pending'), r1
	assert r1.contains('enforced') && r1.contains('advisory'), r1
	nor := parse_fixture_suite_meta('[test-suite name=n ring=1 gate=advisory
 [case id=n1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]]
',
		'<suite-no-reason>')
	r2 := nor.gate_refusal()
	assert r2.contains('gate=advisory'), r2
	assert r2.contains('reason='), r2
	enf := parse_fixture_suite_meta('[test-suite name=e ring=1 gate=enforced
 [case id=e1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]]
',
		'<suite-enforced>')
	assert enf.gate_refusal() == '', 'gate=enforced needs no reason: ${enf.gate_refusal()}'
}

// ADVIS-1 (RULED: QUAL-1 (b)): an advisory case is a sanctioned red, so it
// names the OPEN issue that tracks it — `issue='<owner>/<repo>#<n>'` on the
// case, else on its [test-suite] element, resolved here exactly as gate= is,
// in the one reader every lane shares. gate_refusal() refuses an advisory
// element with no issue=, an advisory case whose resolved issue is empty, and
// an issue= anywhere that is not an issue reference, naming each case.
fn test_issue_is_read_and_inherited_like_gate() {
	src := "[test-suite name=adv ring=1 gate=advisory reason='r' issue='cx-home/cx-private#1497'
 [case id=i1 level=core
  [in-code [#
[+ 1 2]
#]]
  [out-text [#
3
#]]
 ]
 [case id=i2 level=core issue='cx-home/cx-platform-db#7'
  [in-code [#
[+ 1 2]
#]]
  [out-text [#
3
#]]
 ]
]
"
	s := parse_fixture_suite_meta(src, '<suite-issue>')
	assert s.issue == 'cx-home/cx-private#1497', 'suite issue=${s.issue}'
	assert s.gate_refusal() == '', s.gate_refusal()
	assert s.cases[0].issue == 'cx-home/cx-private#1497', 'a case with no issue= inherits the element: ${s.cases[0].issue}'
	assert s.cases[1].issue == 'cx-home/cx-platform-db#7', 'a per-case issue= outranks the element: ${s.cases[1].issue}'
}

fn test_an_advisory_element_without_an_issue_is_refused() {
	s := parse_fixture_suite_meta("[test-suite name=n ring=1 gate=advisory reason='r'
 [case id=n1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]]
",
		'<suite-no-issue>')
	r := s.gate_refusal()
	assert r.contains('[test-suite name=n]'), r
	assert r.contains('issue='), r
}

fn test_an_advisory_case_without_an_issue_is_refused_by_name() {
	s := parse_fixture_suite_meta('[test-suite name=c ring=1
 [case id=c1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]
 [case id=c2 level=core gate=advisory [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]
 [case id=c3 level=core gate=advisory issue=\'cx-home/cx-core-data#3\' [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]
 [case id=c4 level=core gate=advisory [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]]
',
		'<case-no-issue>')
	r := s.gate_refusal()
	assert r.contains('c2') && r.contains('c4'), 'every untracked advisory case is named, not the first alone: ${r}'
	assert !r.contains('c1') && !r.contains('c3'), 'an enforced case and a tracked one are not named: ${r}'
	assert r.contains('issue='), r
}

fn test_an_issue_that_is_not_a_reference_is_refused() {
	for bad in ['1497', '#1497', 'cx-private#1497', 'cx-home/cx-private', 'cx-home/cx-private#',
		'cx-home/cx-private#0', 'cx-home/cx-private#12a', 'https://github.com/cx-home/cx-private/issues/1',
		'cx-home//cx-private#1', 'cx home/cx-private#1', 'a/b/c#1', 'TODO'] {
		assert !is_issue_ref(bad), 'not an issue reference: ${bad}'
		s := parse_fixture_suite_meta("[test-suite name=m ring=1
 [case id=m1 level=core gate=advisory issue='${bad}' [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]]
",
			'<bad-issue>')
		r := s.gate_refusal()
		assert r.contains('m1') && r.contains(bad), 'the refusal names the case and the value: ${r}'
	}
	for good in ['cx-home/cx-private#1497', 'cx-home/cx-platform-db#7', 'example/fixture#1', 'a.b/c_d-e#42'] {
		assert is_issue_ref(good), 'an issue reference: ${good}'
	}
	// a malformed element issue= is refused even when every case names its own
	el := parse_fixture_suite_meta("[test-suite name=e ring=1 gate=advisory reason='r' issue='soon'
 [case id=e1 level=core issue='cx-home/cx-core-data#3' [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]]
",
		'<bad-element-issue>')
	r := el.gate_refusal()
	assert r.contains('[test-suite name=e]') && r.contains('soon'), r
}

// ADVIS-1 refutation (r01, r02): a file of two documents carries two
// [test-suite] elements, and each element's gate=, reason= and issue= govern
// ITS cases only. The second element naming no issue must not inherit the
// first's, and a refusable first element must not be hidden by an enforced
// second one (the loader used to keep one set of element fields and let the
// later document overwrite or leak them).
fn test_each_element_of_a_multi_document_file_governs_its_own_cases() {
	leak := parse_fixture_suite_meta("[test-suite name=one ring=1 gate=advisory reason='r' issue='cx-home/cx-private#1497'
 [case id=one-1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]]
---
[test-suite name=two ring=1
 [case id=two-1 level=core gate=advisory [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]]
",
		'<two-docs-leak>')
	assert leak.cases.len == 2, '${leak.cases.len}'
	assert leak.cases[0].issue == 'cx-home/cx-private#1497', leak.cases[0].issue
	assert leak.cases[1].issue == '', 'the second element names no issue, so its case inherits none: ${leak.cases[1].issue}'
	assert leak.cases[1].gate == 'advisory'
	r1 := leak.gate_refusal()
	assert r1.contains('two-1'), 'the untracked advisory case of the second document is refused by name: ${r1}'
	hide := parse_fixture_suite_meta("[test-suite name=first ring=1 gate=advisory
 [case id=f-1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]]
---
[test-suite name=second ring=1 gate=enforced
 [case id=s-1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]]
",
		'<two-docs-hide>')
	r2 := hide.gate_refusal()
	assert r2.contains('[test-suite name=first]') && r2.contains('reason='), 'a later enforced element does not hide an earlier refusable one: ${r2}'
	assert hide.cases[1].gate == 'enforced', 'the second element governs its own case: ${hide.cases[1].gate}'
	gate_leak := parse_fixture_suite_meta("[test-suite name=adv ring=1 gate=advisory reason='r' issue='cx-home/cx-private#1497'
 [case id=a-1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
3
#]]]]
---
[test-suite name=plain ring=1
 [case id=p-1 level=core [in-code [#
[+ 1 2]
#]] [out-text [#
4
#]]]]
",
		'<two-docs-gate-leak>')
	assert gate_leak.cases[1].gate == '', 'an element with no gate= confers none — the first element\'s advisory does not leak: ${gate_leak.cases[1].gate}'
}

// gap-129 (cx-private#1809 §29; RULED: GAPS-1) and REFUTE-1 on the union: a
// case's [file …] names are refused when they cannot be laid down once, in the
// case's scratch directory — CAP2's absolute / `..` / empty / repeated names,
// and the reader's `./x` beside `x`, case-folded twins, `.`, a file that is
// another's directory, and an attribute the loader does not read.
// cx-private#1827 (the gap-wave-1 reader; #1809 §29): APFS is normalization-
// insensitive as well as case-insensitive, so an NFC and an NFD spelling of one
// name (U+00E9 / e + U+0301), and two cases of a non-ASCII letter, are one file
// — refused as declared twice, never one text laid over the other.
fn test_file_names_unicode_twins_refused() {
	nfc := 'caf\u00e9.txt'
	nfd := 'cafe\u0301.txt'
	assert files_refusal([FixtureFile{ name: nfc, text: 'a' }, FixtureFile{ name: nfd, text: 'b' }]).contains('twice')
	assert files_refusal([FixtureFile{ name: 'caf\u00c9.txt' }, FixtureFile{ name: nfc }]).contains('twice')
	assert files_refusal([FixtureFile{ name: nfd }, FixtureFile{ name: 'cafe\u0301.txt/x' }]) != ''
	assert files_refusal([FixtureFile{ name: nfc }, FixtureFile{ name: 'cafe.txt' }]) == ''
}

fn test_gaps_file_fixture_names_refused() {
	ok := [FixtureFile{ name: 'x.txt', text: 'a' }, FixtureFile{ name: 'sub/y.txt', text: 'b' }]
	assert files_refusal(ok) == '', 'two laid-down names are admitted'
	bad := [
		[FixtureFile{ name: '' }],
		[FixtureFile{ name: '/etc/passwd' }],
		[FixtureFile{ name: '../x' }],
		[FixtureFile{ name: 'a//b' }],
		[FixtureFile{ name: 'x.txt' }, FixtureFile{ name: 'x.txt' }],
		[FixtureFile{ name: 'x.txt' }, FixtureFile{ name: './x.txt' }],
		[FixtureFile{ name: 'x.txt' }, FixtureFile{ name: 'X.txt' }],
		[FixtureFile{ name: '.' }],
		[FixtureFile{ name: 'a' }, FixtureFile{ name: 'a/b' }],
		[FixtureFile{ name: 'x.txt', extra: 'mode' }],
	]
	for i, fs in bad {
		assert files_refusal(fs) != '', 'refusal ${i} (${fs.map(it.name)}) is refused'
	}
	meta := parse_fixture_suite_meta("[test-suite name=f ring=1
 [case id=f-1 level=core [file name='x.txt' mode='0777' [#t#]] [in-code [#
1
#]] [out-text [#
1
#]]]]
", '<file-extra-attr>')
	assert meta.cases[0].files.len == 1 && meta.cases[0].files[0].extra == 'mode', 'the loader records the attribute it does not read'
}
