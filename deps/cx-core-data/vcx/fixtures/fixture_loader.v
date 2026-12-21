module fixtures

import os
import cx
import encoding.utf8

// CX-native conformance fixture loader — corpus tooling, NOT Ring-0 runtime.
//
// Lives in its own test-support module (I2 cleanup rider, partition spec
// §10 phase 2): it used to be `module cx`, which compiled it into every
// shipped libcx despite having zero production consumers. Only test lanes
// and conformance runners import it.
//
// The canonical fixture format is the CX document (`conformance/*.cxd`,
// schema `conformance/fixtures.cxs`). This loader reads a suite via the CX
// parser itself — dogfooding the parser on every test run — and reconstructs
// each `[case …]` into the legacy-shaped fields the test consumers expect,
// replacing the per-consumer hand-rolled `=== test:` / `--- key` text parsers.
//
// Section keys are returned in their LEGACY snake_case form (`in_cx`,
// `out_ast`, `sv_expected_codes`, …) so consumers key into `sections` exactly
// as they did against the old `.txt`. Typed sections (atom arrays / bools) are
// rendered back to their legacy textual form.

pub struct FixtureCase {
pub mut:
	name     string            // legacy test name: id, plus ' ' + title when titled
	level    string            // '' when the case carried no level
	gate     string            // gate toggle: enforced|advisory|pending|skip — the case's own, else its suite element's (D49a); '' = unset → enforced
	grant    string            // Effort B least-privilege grant: space-separated capability list (e.g. 'read write'); 'none' = the EMPTY set (deny-all — pins ungated surfaces, PYE-3); '' = host default
	argv     string            // program argv the runner installs before eval (#926, PYE-2): space-separated, argv[0] included (e.g. 'prog.cx alpha'); '' = none installed
	ring     string            // per-case ring override ('' = inherit the suite header's ring=)
	eval_ring string           // per-case EVAL-lane ring override (I4; '' = inherit — see case_eval_ring)
	packs    []string          // declared local-effect pack dependencies (I4; profile gate skips when excluded)
	tol      f64               // relative float tolerance for out-text match (0 = exact, as today)
	rule     string            // normative evaluation-rule id this case witnesses (stream 22 §8: 'EV-…'; '' = none) — the rule→witness map is a corpus query
	issue    string            // the OPEN issue an advisory case's red is tracked by, '<owner>/<repo>#<n>' — the case's own, else its suite element's (RULED: QUAL-1 (b)); '' = none
	tags     []string
	meta     map[string]string // extra header lines: view/kind/note/chunk_at/pending/…
	sections map[string]string // legacy section key -> normalized body
	order    []string          // section keys, document order (a key declared twice appears twice; `sections` keeps the last body)
	extra_attrs []string       // case attribute names this loader does not read, in document order (#1636: recorded so a lane can refuse them by name)
	// files — the input files the case declares, `[file name='N' [#TEXT#]]`,
	// in document order (gap-129, cx-private#1809, RULED: GAPS-1): the program
	// lane lays each one down in a scratch directory and runs the program from
	// there, so a case carries the texts it reads. Kept out of `sections`: a
	// case may declare several, and a repeated name is a refusal, not a
	// last-wins section.
	files       []FixtureFile
}

// FixtureFile is one `[file name='N' [#TEXT#]]` input a case declares
// (gap-129, RULED: GAPS-1). `name` is the path relative to the case's
// scratch directory; `text` is the RawText payload under the loader's one
// leading / one trailing newline rule.
pub struct FixtureFile {
pub:
	name string
	text string
	// extra is the first attribute other than name= the [file …] carried —
	// refused by name (files_refusal), never ignored (REFUTE-1 on the union).
	extra string
}

// FixtureSuite carries the suite-header metadata the ring-lane consumers
// (the I2 extraction gate, per-ring runners) resolve against: `ring=` with
// the per-case → per-suite resolution order (partition corpus audit §2 Q2)
// and the `eval-ring=` lane discriminator (code.cxd).
//
// `gate=` / `reason=` are the suite's gate STATUS (D49a, #1633; RULED: RS-27).
// The status lives on the element so it travels with the file: a component
// repository that carries only the suite grades it the way this tree does,
// and conformance/gates.cxd is the DERIVED cx-wide register, held equal to
// the elements by `make gates-manifest-gate`. A case with no `gate=` of its
// own inherits the suite's here, in the one reader every lane shares, so the
// program grader, `cx corpus`, the document runner and the profile gate all
// resolve per-case gate= > the suite element's gate= without a second lookup.
// `issue=` resolves the same way (ADVIS-1, RULED: QUAL-1 (b)): the open issue
// an advisory case's red is tracked by, per-case > the element's.
pub struct FixtureSuite {
pub mut:
	name      string
	ring      string // suite-header ring= ('' = untagged)
	eval_ring string // suite-header eval-ring= ('' = no split eval lane)
	gate      string // suite-header gate=: enforced | advisory ('' = unset, enforced)
	reason    string // suite-header reason=: why an advisory suite does not block
	issue     string // suite-header issue=: the OPEN issue an advisory suite's red is tracked by, '<owner>/<repo>#<n>' (RULED: QUAL-1 (b))
	elements  []SuiteElement // every [test-suite] element of the file, in order — a multi-document file carries one per document, each governing its own cases
	cases     []FixtureCase
}

// SuiteElement is one [test-suite] element's gate status: what its own cases
// inherit, and what gate_refusal() judges, element by element.
pub struct SuiteElement {
pub mut:
	name   string
	gate   string
	reason string
	issue  string
}

// gate_refusal answers why this suite's gates cannot be graded ('' when they
// can): first the element's own gate= (D49a), then the issue every advisory
// case names (ADVIS-1). Every lane that grades a corpus file asks this one
// question of the one reader — `cx corpus` refuses the file with exit 2, a
// fixture shard fails it as an enforced failure — so the rule cannot hold in
// one runner and not another.
pub fn (s FixtureSuite) gate_refusal() string {
	el := s.element_gate_refusal()
	if el != '' {
		return el
	}
	return s.advisory_issue_refusal()
}

// element_gate_refusal is the element half. A suite element takes
// gate=enforced or gate=advisory: pending and skip say "do not run this case",
// a statement about one case, and a suite that means it for every case says
// so on each. An advisory suite states why its failures do not block — the
// reason= the register row used to carry — and which OPEN issue tracks them,
// issue= (RULED: QUAL-1 (b)). An issue= on the element is an issue reference
// whatever the gate, because every case of the file inherits it.
fn (s FixtureSuite) element_gate_refusal() string {
	// Every element of the file, each on its own (refutation r02): a suite
	// built by hand rather than parsed carries no elements and is judged on
	// its own fields.
	elems := if s.elements.len > 0 {
		s.elements
	} else {
		[SuiteElement{
			name:   s.name
			gate:   s.gate
			reason: s.reason
			issue:  s.issue
		}]
	}
	for e in elems {
		r := e.refusal()
		if r != '' {
			return r
		}
	}
	return ''
}

// refusal is one element's half of gate_refusal().
fn (s SuiteElement) refusal() string {
	if s.issue != '' && !is_issue_ref(s.issue) {
		return "[test-suite name=${s.name}] carries issue='${s.issue}', which is not an issue reference — issue= is '<owner>/<repo>#<n>' (RULED: QUAL-1 (b))"
	}
	if s.gate == '' || s.gate == 'enforced' {
		return ''
	}
	if s.gate != 'advisory' {
		return '[test-suite name=${s.name}] carries gate=${s.gate} — a suite element takes gate=enforced or gate=advisory; pending and skip are per-case toggles (D49a)'
	}
	if s.reason.trim_space() == '' {
		return '[test-suite name=${s.name}] carries gate=advisory with no reason= — an advisory suite states why its failures do not block (D49a)'
	}
	if s.issue.trim_space() == '' {
		return "[test-suite name=${s.name}] carries gate=advisory with no issue= — an advisory suite names the OPEN issue its red is tracked by, issue='<owner>/<repo>#<n>' (RULED: QUAL-1 (b))"
	}
	return ''
}

// advisory_issue_refusal is the case half (ADVIS-1, RULED: QUAL-1 (b)). An
// advisory case is a sanctioned red, and a red no open issue tracks is the
// false sense of progress the ruling names: every case whose resolved gate is
// advisory carries an issue= — its own, else its element's — and every
// issue= a case carries is an issue reference. It names EVERY case it refuses,
// never the first alone, so one read of the refusal is the whole worklist.
// Whether the issue is open and in the current milestone is the audit's
// question (`make advisory-audit`, which reads GitHub); this one is offline.
fn (s FixtureSuite) advisory_issue_refusal() string {
	mut missing := []string{}
	mut malformed := []string{}
	for c in s.cases {
		id := c.name.all_before(' ')
		if c.issue != '' && !is_issue_ref(c.issue) {
			malformed << "${id} (issue='${c.issue}')"
		} else if c.gate == 'advisory' && c.issue.trim_space() == '' {
			missing << id
		}
	}
	mut parts := []string{}
	if missing.len > 0 {
		parts << "${missing.len} advisory case(s) name no issue= — an advisory case names the OPEN issue its red is tracked by, issue='<owner>/<repo>#<n>' on the case or on its [test-suite] element (RULED: QUAL-1 (b)): ${missing.join(', ')}"
	}
	if malformed.len > 0 {
		parts << "${malformed.len} case(s) carry an issue= that is not an issue reference '<owner>/<repo>#<n>' (RULED: QUAL-1 (b)): ${malformed.join(', ')}"
	}
	return parts.join('; ')
}

// is_issue_ref answers whether s is an issue reference, `<owner>/<repo>#<n>`:
// an owner and a repository of letters, digits, `-`, `_` and `.`, and an issue
// number with no leading zero. A bare number, a URL, a word or a reference
// missing its owner is not one — a reference nobody can resolve to one issue
// in one repository is not a tracked issue.
pub fn is_issue_ref(s string) bool {
	hash := s.index('#') or { return false }
	num := s[hash + 1..]
	if num.len == 0 || num[0] == `0` {
		return false
	}
	for ch in num {
		if !ch.is_digit() {
			return false
		}
	}
	parts := s[..hash].split('/')
	if parts.len != 2 {
		return false
	}
	for p in parts {
		if p.len == 0 {
			return false
		}
		for ch in p {
			if !(ch.is_letter() || ch.is_digit() || ch in [`-`, `_`, `.`]) {
				return false
			}
		}
	}
	return true
}

// load_suite parses a `.cxd` conformance suite and returns its cases along
// with the suite-header ring metadata. `case_ring(c)` resolves per-case.
pub fn load_suite(path string) FixtureSuite {
	src := os.read_file(path) or { panic('load_suite: cannot read ${path}: ${err}') }
	return parse_fixture_suite_meta(src, path)
}

// case_ring resolves the effective ring of a case within this suite
// (per-case override wins over the suite header).
pub fn (s FixtureSuite) case_ring(c FixtureCase) string {
	return if c.ring != '' { c.ring } else { s.ring }
}

// case_eval_ring resolves the EVAL-lane ring of a case (I4, fixtures.cxs):
// per-case eval-ring > per-case ring > suite eval-ring > suite ring. The
// doc/parse lane keeps case_ring — one case, two lane memberships (the
// code.cxd svc family: inert-data doc at ring 0, platform-substrate eval
// at ring 2).
pub fn (s FixtureSuite) case_eval_ring(c FixtureCase) string {
	if c.eval_ring != '' {
		return c.eval_ring
	}
	if c.ring != '' {
		return c.ring
	}
	if s.eval_ring != '' {
		return s.eval_ring
	}
	return s.ring
}

// load_fixtures parses a `.cxd` conformance suite and returns its cases.
pub fn load_fixtures(path string) []FixtureCase {
	src := os.read_file(path) or { panic('load_fixtures: cannot read ${path}: ${err}') }
	return parse_fixture_suite(src, path)
}

// parse_fixture_suite parses suite text already in memory (path is for errors).
//
// Uses parse_cx (not parse): a suite payload may contain a `---` line inside a
// RawText block (CX multi-doc *examples* under test). parse_cx routes through
// the lexer-driven parse_stream, which consumes `---` inside RawText correctly
// and only treats a top-level `---` as a separator — so such a suite parses to
// a single intact document.
pub fn parse_fixture_suite(src string, path string) []FixtureCase {
	return parse_fixture_suite_meta(src, path).cases
}

// parse_fixture_suite_meta is parse_fixture_suite plus the suite-header
// attributes (name / ring / eval-ring / gate / reason).
pub fn parse_fixture_suite_meta(src string, path string) FixtureSuite {
	res := cx.parse_cx(src) or { panic('load_fixtures: parse error in ${path}: ${err}') }
	mut docs := []cx.Document{}
	if m := res.multi {
		for d in m {
			docs << d
		}
	} else if d := res.single {
		docs << d
	}
	mut suite := FixtureSuite{}
	for doc in docs {
		for node in doc.elements {
			if node.is_element() {
				el := node.element()
				if el.name == 'test-suite' {
					// ADVIS-1 refutation r01/r02: each element's gate=, reason= and
					// issue= govern ITS cases, so they are read fresh per element and
					// recorded per element for gate_refusal(); the suite-level fields
					// keep their last-element reading for the callers that read them.
					mut elem := SuiteElement{}
					for a in el.attrs {
						match a.name {
							'name' {
								suite.name = cx.scalar_value_str_public(a.value)
										}
							'ring' { suite.ring = cx.scalar_value_str_public(a.value) }
							'eval-ring' { suite.eval_ring = cx.scalar_value_str_public(a.value) }
							'gate' { elem.gate = cx.scalar_value_str_public(a.value) }
							'reason' { elem.reason = cx.scalar_value_str_public(a.value) }
							'issue' { elem.issue = cx.scalar_value_str_public(a.value) }
							else {}
						}
					}
					elem.name = suite.name
					suite.gate = elem.gate
					suite.reason = elem.reason
					suite.issue = elem.issue
					suite.elements << elem
					for child in el.items {
						if child.is_element() {
							cel := child.element()
							if cel.name == 'case' {
								mut fc := fixture_case_from(cel)
								// D49a: per-case gate= > the suite element's gate=.
								if fc.gate == '' {
									fc.gate = elem.gate
								}
								// ADVIS-1: per-case issue= > the element's, as gate= is.
								if fc.issue == '' {
									fc.issue = elem.issue
								}
								suite.cases << fc
							}
						}
					}
				}
			}
		}
	}
	return suite
}

fn fixture_case_from(c cx.Element) FixtureCase {
	mut fc := FixtureCase{
		sections: map[string]string{}
		meta:     map[string]string{}
	}
	mut id := ''
	for a in c.attrs {
		match a.name {
			'id' { id = cx.scalar_value_str_public(a.value) }
			'level' { fc.level = cx.scalar_value_str_public(a.value) }
			'gate' { fc.gate = cx.scalar_value_str_public(a.value) }
			'grant' { fc.grant = cx.scalar_value_str_public(a.value) }
			'argv' { fc.argv = cx.scalar_value_str_public(a.value) }
			'ring' { fc.ring = cx.scalar_value_str_public(a.value) }
			'eval-ring' { fc.eval_ring = cx.scalar_value_str_public(a.value) }
			'packs' { fc.packs = cx.scalar_value_str_public(a.value).split_any(' \t').filter(it != '') }
			'tol' { fc.tol = cx.scalar_value_str_public(a.value).f64() }
			'rule' { fc.rule = cx.scalar_value_str_public(a.value) }
			'issue' { fc.issue = cx.scalar_value_str_public(a.value) }
			// #1636 (REFUTE-1): an attribute this loader does not read is
			// recorded, not dropped, so a lane can refuse it by name.
			else { fc.extra_attrs << a.name }
		}
	}
	mut title := ''
	for child in c.items {
		if !child.is_element() {
			continue
		}
		el := child.element()
		match el.name {
			'title' {
				title = fixture_rawtext(el) // inline [#…#] — exact, no normalize
			}
			'tags' {
				fc.tags = fixture_text(el).split_any(' \t').filter(it != '')
			}
			'meta' {
				body := fixture_normalize(fixture_rawtext(el))
				for line in body.split('\n') {
					idx := line.index(':') or { continue }
					fc.meta[line[..idx].trim_space()] = line[idx + 1..].trim_space()
				}
			}
			'file' {
				// gap-129 (RULED: GAPS-1): an input file the case declares.
				mut fname := ''
				mut extra := ''
				for a in el.attrs {
					if a.name == 'name' {
						fname = cx.scalar_value_str_public(a.value)
					} else if extra == '' {
						extra = a.name
					}
				}
				fc.files << FixtureFile{
					name:  fname
					text:  fixture_normalize(fixture_rawtext(el))
					extra: extra
				}
			}
			'expect-valid' {
				fc.sections['sv_assert_valid'] = if fixture_bool(el) { '1' } else { '0' }
				fc.order << 'sv_assert_valid'
			}
			'expect-codes' {
				fc.sections['sv_expected_codes'] = fixture_atom_csv(el)
				fc.order << 'sv_expected_codes'
			}
			'expect-warn-codes' {
				fc.sections['sv_expected_warn_codes'] = fixture_atom_csv(el)
				fc.order << 'sv_expected_warn_codes'
			}
			else {
				key := el.name.replace('-', '_')
				fc.sections[key] = fixture_normalize(fixture_rawtext(el))
				fc.order << key
			}
		}
	}
	fc.name = if title != '' { '${id} ${title}' } else { id }
	return fc
}

// fixture_rawtext concatenates the RawText payload(s) of a section element.
// (A literal `#]` in the payload is carried as adjacent RawText siblings;
// concatenation rejoins them.)
fn fixture_rawtext(e cx.Element) string {
	mut s := ''
	for it in e.items {
		if it.is_raw_text_node() {
			s += it.raw_text_node().value
		}
	}
	return s
}

// fixture_text joins text/scalar body (used for the tags line).
fn fixture_text(e cx.Element) string {
	mut s := ''
	for it in e.items {
		match it.kind() {
			.text_node { s += it.text_node().value }
			.scalar_node { s += cx.scalar_value_str_public(it.scalar_node().value) }
			else {}
		}
	}
	return s
}

// fixture_normalize is the loader rule: strip one leading and one trailing
// newline (the ones introduced by the `[#` ⏎ … ⏎ `#]` layout).
fn fixture_normalize(raw string) string {
	mut s := raw
	if s.starts_with('\n') {
		s = s[1..]
	}
	if s.ends_with('\n') {
		s = s[..s.len - 1]
	}
	return s
}

fn fixture_bool(e cx.Element) bool {
	for it in e.items {
		if it.is_scalar_node() {
			v := it.scalar_node().value
			if v.is_bool() {
				return v.bool_value()
			}
		}
	}
	return false
}

fn fixture_atom_csv(e cx.Element) string {
	mut names := []string{}
	for it in e.items {
		if it.is_array_node() {
			for item in it.array_node().items {
				if item.is_scalar_node() {
					v := item.scalar_node().value
					if v.is_string() {
						names << v.string_value()
					}
				}
			}
		}
	}
	return names.join(',')
}

// files_refusal answers '' when every `[file …]` a case declares can be laid
// down inside its scratch directory, and otherwise the reason it cannot
// (gap-129, cx-private#1809, RULED: GAPS-1): a file with no `name=`, a name
// that is absolute, climbs out with a `..` segment, carries a NUL or a
// backslash, or ends in `/`, and a name declared twice (one text would be
// lost, as a section declared twice loses a body, #1636).
pub fn files_refusal(files []FixtureFile) string {
	mut seen := map[string]bool{}
	for f in files {
		if f.name == '' {
			return 'declares a [file …] with no name='
		}
		if f.name.starts_with('/') || f.name.contains('\\') || f.name.bytes().contains(u8(0))
			|| f.name.ends_with('/') {
			return "declares [file name='${f.name}'], which is not a relative file path"
		}
		if f.extra != '' {
			return "declares [file name='${f.name}' ${f.extra}=…] — a [file] takes name= and its text only, and ${f.extra}= would be ignored"
		}
		for seg in f.name.split('/') {
			if seg == '..' || seg == '' {
				return "declares [file name='${f.name}'], which would land outside the case's scratch directory"
			}
			// REFUTE-1 on the union: a `.` segment names the same file two
			// ways (`x.txt`, `./x.txt`) or the directory itself (`.`).
			if seg == '.' {
				return "declares [file name='${f.name}'] with a `.` segment — write the path once, without `./`"
			}
		}
		// Duplicates are judged as the file system judges a name: APFS (by
		// default) is case-insensitive AND normalization-insensitive, so
		// `x.txt` / `X.txt`, and `é.txt` written NFC (U+00E9) / NFD (e +
		// U+0301), are one file each — the key is the NFC form, Unicode-
		// lowercased (cx-private#1827).
		key := utf8.to_lower(cx.cx_nfc_name(f.name))
		if seen[key] {
			return "declares [file name='${f.name}'] twice (names are compared as the file system compares them, without case or Unicode normalization) — one text would never be laid down"
		}
		seen[key] = true
	}
	// A name that is another's directory (`a` beside `a/b`) cannot be both.
	for k, _ in seen {
		for k2, _ in seen {
			if k2.starts_with(k + '/') {
				return "declares [file name='${k}'] and [file name='${k2}'] — '${k}' cannot be a file and a directory"
			}
		}
	}
	return ''
}
