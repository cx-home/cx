// grading/verb.v — `cx corpus FILE…`, the verb body both shipped binaries run
// (#1591 D13a; RULED: RS-16, RS-31 D55c, D56a).
//
// ── Why the verb lives here ─────────────────────────────────────────────────
//
// D13a gave the `cx` binary a verb that grades a corpus file with the SAME
// core the in-tree graders use, so a repository that ships a corpus grades it
// with `cx` on PATH and its own `.cxd`. #1631 and D55c put the document lane
// and the diff / lint / fmt / streaming-write lanes behind it. All of that was
// cx's (`vcx/cmd/corpus_verb.v` over `vcx/corpus/`), so the data format's own
// repository — whose data cx is built from THIS repository and cannot import
// cx's code — could grade its corpus only with a cx built elsewhere. D56a
// moves the lanes a data corpus file needs, and the verb's file-level logic
// that chooses among them, here: `cx corpus` means the same in both
// repositories because both binaries run THIS body.
//
// The one thing the two binaries differ in is the PROGRAM lane — a
// `[case …]` carrying an `[in-code …]` program is EVALUATED, and only a binary
// with an evaluator can do that. So the program lane is the caller's, passed
// in as a ProgramLane: cx's grades those cases through its `corpus` module;
// the data profile's names them OTHER-LANE (this artifact cannot execute
// programs, partition spec §4) — never a pass, never silently dropped.
//
// What it grades is BOTH lanes of a corpus file. A `[case …]` with an
// `[in-code …]` program is the MODULE corpus shape, graded by the program
// lane. A case with no `[in-code …]` is the DOCUMENT shape — an input parsed
// through its codec and judged on out-cx / out-ast / out-canonical / out-hash
// / out-hash-eq / … — and is graded by the document runner's core
// (document.v). One file may carry both (extended.cxd, identity_hash.cxd);
// each case is graded in its own lane and the file gets one summary.
//
// Four more document-case KINDS have lanes of their own (RULED: RS-31, D55c):
// the `cx diff` pair, the `cx lint` input, the `cx fmt` battery and the
// streaming writer's event script (difflint.v, fmtlane.v, streaming.v — the
// cores their V runners under cx's vcx/tests/runners/ grade with). A file
// whose document cases carry one of those kinds' sections is graded, whole,
// by that kind's lane (the fmt suite's fail-closed [in-cx]/[out-err] case is
// the fmt lane's, not the document core's); a file naming two of them is
// refused by name rather than split.
//
// What no lane can judge — a document case carrying a section no core reads
// (the Arrow shape, whose runner links a C library this binary does not carry,
// and the shapes the CX-program graders own: namespace migration, XPath parity,
// the code diagram — each run with `cx <script>`), a lane case carrying a
// section its lane never reads, or a case with no expectation at all — is
// REFUSED loudly (exit 2) with the file, the cases, the sections and the owning
// runner named, rather than reported as a column of passes: the #1134 lesson,
// kept.
module grading

import os
import cx
import fixtures
import time

// ProgramLane grades the `[in-code …]` cases of one corpus file. `grade`
// answers one Verdict per case of the file, in file order, or fewer; a Verdict
// whose status is '' leaves that case to the document lane (it is not a
// program case). An empty list means the lane graded nothing in the file.
pub interface ProgramLane {
	grade(path string, gates string, suite string, manual_clock bool) []Verdict
}

pub fn corpus_usage() {
	eprintln('Usage: cx corpus [--gates=FILE] [--suite=NAME] [--manual-clock[=BOOL]] [--quiet] [--times] FILE...')
}

// run_corpus is the verb body. Exit 0 every case passed, 1 at least one
// ENFORCED case failed, 2 usage / unreadable input / a suite neither lane can
// judge (cli.md §1.2).
pub fn run_corpus(args []string, program ProgramLane) {
	mut files := []string{}
	mut gates := ''
	mut gates_given := false
	mut suite := 'stdlib'
	mut manual_clock := true
	mut quiet := false
	mut times := false
	for a in args {
		if a == '--quiet' {
			quiet = true
			continue
		}
		// GAPS-1, cx-private#1813 §24: each graded case's in-process wall time.
		if a == '--times' {
			times = true
			continue
		}
		if a == '--manual-clock' {
			manual_clock = true
			continue
		}
		if a.starts_with('--manual-clock=') {
			v := a.all_after('=')
			if v !in ['true', 'false'] {
				eprintln("cx corpus: --manual-clock takes true or false, not '${v}'")
				exit(2)
			}
			manual_clock = v == 'true'
			continue
		}
		if a.starts_with('--gates=') {
			gates = a.all_after('=')
			gates_given = true
			continue
		}
		if a.starts_with('--suite=') {
			suite = a.all_after('=')
			continue
		}
		if a.starts_with('-') && a != '-' {
			eprintln("cx corpus: unknown flag '${a}'")
			corpus_usage()
			exit(2)
		}
		files << a
	}
	if files.len == 0 {
		corpus_usage()
		exit(2)
	}
	if gates_given && gates != '' && !os.exists(gates) {
		eprintln('cx corpus: --gates=${gates}: no such file')
		exit(2)
	}
	mut any_failed := false
	for path in files {
		if !os.exists(path) || os.is_dir(path) {
			eprintln('cx corpus: ${path}: not a readable corpus file')
			exit(2)
		}
		text := os.read_file(path) or {
			eprintln('cx corpus: ${path}: ${err}')
			exit(2)
		}
		// #1656: a file that does not PARSE is an unreadable input too. The
		// loader panics on it (a V backtrace at exit 1, the status that means
		// "an enforced case failed"), so the verb reads it first and refuses it
		// by name with the reader's error.
		cx.parse_cx(text) or {
			eprintln('cx corpus: ${path}: REFUSED — not a readable corpus file: ${err}')
			exit(2)
		}
		eff_gates := if gates_given { gates } else { discover_gates(path) }
		if !grade_one_corpus_file(path, eff_gates, suite, manual_clock, quiet, times, program) {
			any_failed = true
		}
	}
	if any_failed {
		exit(1)
	}
}

// discover_gates looks for the gate policy the way a repository lays it out:
// `gates.cxd` beside the corpus file, or in the `conformance/` root the file
// sits under. Not finding one is not an error — an absent policy is the EMPTY
// policy, which is deny-by-default, which is every case enforced.
pub fn discover_gates(path string) string {
	mut dir := os.dir(os.real_path(path))
	for _ in 0 .. 4 {
		cand := os.join_path(dir, 'gates.cxd')
		if os.exists(cand) {
			return cand
		}
		parent := os.dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return ''
}

// grade_one_corpus_file grades one file and prints the same lines the graders
// print: `PASS <id>` / `FAIL <id>` with the failure detail indented,
// `SKIP <id> (…)`, `ADVISORY-RED <id>`, `OTHER-LANE <id>`, and the
// `<path>: N passed, M failed, K skipped` summary. Answers false when an
// ENFORCED case failed.
fn grade_one_corpus_file(path string, gates string, suite string, manual_clock bool, quiet bool, times bool, program ProgramLane) bool {
	// The suite as the loader reads it — the same read cx's
	// `corpus.parse_suite_in` wraps (its cases are these, one for one, and its
	// refusal is this one), so both lanes see one file.
	s := fixtures.load_suite(path)
	if s.cases.len == 0 {
		eprintln('cx corpus: ${path}: REFUSED — no [case …] parsed out of it.')
		eprintln('  A file this lane cannot read is not a file this lane passed.')
		exit(2)
	}
	// D49a (#1633): the suite's gate status is its [test-suite] element's, and an
	// element gate= the core cannot grade is refused by name, never guessed at;
	// so is an advisory case that names no open issue (ADVIS-1, RULED: QUAL-1
	// (b)) — one question of the one reader, which the shards ask too.
	refusal := s.gate_refusal()
	if refusal != '' {
		eprintln('cx corpus: ${path}: REFUSED — ${refusal}')
		exit(2)
	}
	// The document lane's view of the same file: the same loader, so the same
	// cases in the same order, carrying the sections the document core reads.
	doc_cases := parse_suite(path)
	// D55c: a file of the diff / lint / fmt / streaming-write kind is graded,
	// whole, by that kind's lane; otherwise the document core's own refusal.
	lane := kind_lane_of(path, doc_cases)
	if lane == '' {
		refuse_ungradeable_document_cases(path, doc_cases)
	} else {
		refuse_ungradeable_lane_cases(path, lane, doc_cases)
	}
	// #1636 (RULED: RS-31 — D70a1's interim (b)): the program lane's own
	// vocabulary, asked of the same cases before anything is graded.
	refuse_ungradeable_program_cases(path, doc_cases)
	// gap-129 (RULED: GAPS-1): only the program lane lays [file …] inputs down;
	// a document case declaring one would be graded with its files ignored.
	refuse_files_outside_program_lane(path, doc_cases)
	// The program lane: one verdict per program case, in file order, the
	// document cases among them left to the document lane.
	program_verdicts := program.grade(path, gates, suite, manual_clock)
	// The document lane: the runner's own core, over the same cases. It names
	// a program case other-lane without running it.
	doc_verdicts := if lane == '' {
		grade_cases(doc_cases, Options{})
	} else {
		grade_kind_lane(lane, doc_cases)
	}
	// cx-private#2038: a case the host's unfaithful list names is SKIP with
	// its why whichever lane graded it. Every case the list was written for
	// is a program case, and the program lane does not read the list, so the
	// merge decides it — before the program lane's verdict is taken.
	unfaithful := unfaithful_from_env() or {
		eprintln('${err}')
		exit(2)
	}
	mut verdicts := []Verdict{cap: doc_verdicts.len}
	for i, dv in doc_verdicts {
		if i < doc_cases.len {
			if skip := unfaithful_verdict(doc_cases[i].name, unfaithful) {
				verdicts << skip
				continue
			}
		}
		if i < program_verdicts.len && program_verdicts[i].status != '' {
			verdicts << program_verdicts[i]
		} else {
			verdicts << dv
		}
	}
	if lane == '' {
		note_deferred_sections(path, doc_cases)
	}
	return report_timed(path, verdicts, quiet, times)
}

// ── the program lane's vocabulary (#1636; RULED: RS-31 — D70a1) ─────────────
//
// The program lane (the caller's ProgramLane — cx's `corpus.grade_files`)
// evaluates a case's [in-code …] in-process against its [in-cx …] and judges
// [out-text …], [out-multiset …], [out-effects …] or [out-err …]. It never
// read anything else, and nothing said so: `conformance/llm/antipatterns.cxd`'s
// [cli-argv …] cases FAILED for a reason that was not the case's (the argv was
// never applied) and its twenty [exit-code …] expectations passed unchecked.
// D70a1 rules the end state — the lane owns the whole corpus vocabulary,
// spawning the binary for [cli-argv …] and asserting [exit-code …] — as a
// design item after the cut, and MEANWHILE this: a file carrying a program
// case with a section the lane does not read is REFUSED by name (exit 2),
// naming the section and the grader that does read it, the way #1631 refuses a
// document case. Commentary ([doc]/[desc]/[note]/[why]) is prose for the
// reader and is never a refusal.
// RULED: D70 (a1) (cx-private#1636, cx-core-data#47): the program lane owns
// [cli-argv …] / [exit-code …] — the front door's grade_files spawns the cx
// binary with the case's argv and asserts its exit code beside
// [out-text …]/[out-err …], the vocabulary scripts/gen_docs/primer_build.cx
// grades — so they are read here, not refused.
const program_reads = ['in_cx', 'in_code', 'out_text', 'out_multiset', 'out_effects', 'out_err',
	'cli_argv', 'exit_code']

// program_gradeable answers '' when the program lane reads every section of a
// program case, and otherwise the reason it cannot grade it.
//
// Three more ways an expectation went unchecked, each found by the adversarial
// reader (REFUTE-1) and each refused the same way: a section declared TWICE
// (the loader keeps one body, so the other is never compared); TWO value
// channels — the lane judges [out-err …], else [out-multiset …], else
// [out-text …], so the second is never read; and a case ATTRIBUTE the loader
// does not read (exit-code=, cli-argv= … are dropped as silently as a section).
pub fn program_gradeable(t Case) string {
	mut why := []string{}
	unread := program_unread_sections(t)
	if unread.len > 0 {
		mut spelled := []string{}
		for k in unread {
			spelled << section_spelling(k)
		}
		why << 'carries ${spelled.join(', ')}, which the program lane does not read'
	}
	mut seen := map[string]bool{}
	mut twice := []string{}
	for k in t.order {
		if seen[k] && section_spelling(k) !in twice {
			twice << section_spelling(k)
		}
		seen[k] = true
	}
	if twice.len > 0 {
		why << 'carries ${twice.join(', ')} twice — the loader keeps one body, so the other is never compared'
	}
	mut channels := []string{}
	for k in program_value_channels {
		if k in t.sections {
			channels << section_spelling(k)
		}
	}
	if channels.len > 1 {
		why << 'carries ${channels.join(' and ')} — the program lane judges ONE value channel, so ${channels[1..].join(' and ')} would never be read'
	}
	// gap-129 (RULED: GAPS-1): the program lane lays a case's [file …] inputs
	// down in a scratch directory — one it cannot lay down is refused here.
	file_why := fixtures.files_refusal(t.files)
	if file_why != '' {
		why << file_why
	}
	if t.attrs.len > 0 {
		mut names := []string{}
		for a in t.attrs {
			names << '${a}='
		}
		names.sort()
		why << 'carries the attribute(s) ${names.join(', ')}, which the loader does not read'
	}
	return why.join('; ')
}

// program_value_channels, in the order the program lane consults them.
const program_value_channels = ['out_err', 'out_multiset', 'out_text']

fn program_unread_sections(t Case) []string {
	mut unread := []string{}
	for k, _ in t.sections {
		if k !in program_reads && k !in lane_commentary {
			unread << k
		}
	}
	unread.sort()
	return unread
}

// refuse_ungradeable_program_cases exits 2 when any PROGRAM case of the file
// carries a section the program lane does not read, naming up to five cases
// with their sections and every grader known to read them.
fn refuse_ungradeable_program_cases(path string, cases []Case) {
	mut refused := []string{}
	mut owners := []string{}
	mut unowned := false
	mut program_cases := 0
	for t in cases {
		if !is_program_eval_case(t) {
			continue
		}
		program_cases++
		why := program_gradeable(t)
		if why == '' {
			continue
		}
		refused << '${t.name.all_before(' ')} ${why}'
		for k in program_unread_sections(t) {
			owner := kind_owner(k)
			if owner == '' {
				unowned = true
			} else if owner !in owners {
				owners << owner
			}
		}
	}
	if refused.len == 0 {
		return
	}
	eprintln('cx corpus: ${path}: REFUSED — ${refused.len} of its ${program_cases} program cases carry an expectation the program lane would not check.')
	eprintln('  Grading them would judge [out-text …] alone and leave the rest unchecked (#1636) — not a verdict about the suite.')
	eprintln('')
	shown := if refused.len > 5 { 5 } else { refused.len }
	for line in refused[..shown] {
		eprintln('    ${line}')
	}
	if refused.len > shown {
		eprintln('    … and ${refused.len - shown} more')
	}
	eprintln('')
	if owners.len > 0 {
		eprintln('  Read by ${owners.join('; ')}.')
	}
	if unowned {
		eprintln('  No grader reads the others: an expectation nothing checks is not one.')
	}
	exit(2)
}

// ── the diff / lint / fmt / streaming-write lanes (RULED: RS-31, D55c) ──────

// lane_commentary are the prose sections every lane ignores.
const lane_commentary = ['doc', 'desc', 'note', 'why']

// lane_of_case names the kind lane a document case belongs to by the sections
// only that kind carries, or '' for a case of the document core's shape.
fn lane_of_case(t Case) string {
	for k in diff_checks {
		if k in t.sections {
			return 'diff'
		}
	}
	for k in lint_checks {
		if k in t.sections {
			return 'lint'
		}
	}
	if 'out_fmt' in t.sections {
		return 'fmt'
	}
	if 'events' in t.sections {
		return 'streaming-write'
	}
	return ''
}

// kind_lane_of answers the one kind lane a file's document cases name, or ''
// when none does. A file naming two is refused (exit 2): each lane owns a whole
// file — the fmt lane grades an [in-cx]/[out-err] case the document core would
// read as a parse expectation — so splitting one silently would grade a case in
// the wrong lane.
fn kind_lane_of(path string, cases []Case) string {
	mut by_lane := map[string][]string{}
	mut order := []string{}
	for t in cases {
		if is_program_eval_case(t) {
			continue
		}
		l := lane_of_case(t)
		if l == '' {
			continue
		}
		if l !in by_lane {
			order << l
		}
		by_lane[l] << t.name.all_before(' ')
	}
	if order.len == 0 {
		return ''
	}
	if order.len > 1 {
		eprintln('cx corpus: ${path}: REFUSED — its cases name ${order.len} lanes, and a file is graded by ONE:')
		for l in order {
			ids := by_lane[l]
			shown := if ids.len > 5 { ids[..5].join(' ') + ' …' } else { ids.join(' ') }
			eprintln('    the ${l} lane: ${shown}')
		}
		eprintln('  Split the file by lane; grading it here would judge a case in the wrong lane.')
		exit(2)
	}
	return order[0]
}

// lane_vocabulary is what a kind lane reads, and lane_checks what makes a case
// more than a run in it.
fn lane_vocabulary(lane string) ([]string, []string) {
	return match lane {
		'diff' { diff_sections, diff_checks }
		'lint' { lint_sections, lint_checks }
		'fmt' { fmt_sections, fmt_checks }
		else { stream_sections, stream_checks }
	}
}

// refuse_ungradeable_lane_cases exits 2 when any document case of a kind-lane
// file carries a section its lane never reads, or no expectation the lane
// checks — the vacuous pass #1134 took out of the document runner, one lane
// over.
fn refuse_ungradeable_lane_cases(path string, lane string, cases []Case) {
	reads, checks := lane_vocabulary(lane)
	mut refused := []string{}
	for t in cases {
		if is_program_eval_case(t) {
			continue
		}
		mut unread := []string{}
		mut checked := 0
		for k, _ in t.sections {
			if k in checks {
				checked++
			}
			if k !in reads && k !in lane_commentary {
				unread << section_spelling(k)
			}
		}
		unread.sort()
		if unread.len > 0 {
			refused << '${t.name} carries ${unread.join(', ')}, which the ${lane} lane does not read'
		} else if checked == 0 {
			refused << '${t.name} carries no expectation the ${lane} lane checks'
		}
	}
	if refused.len == 0 {
		return
	}
	eprintln('cx corpus: ${path}: REFUSED — ${refused.len} of its ${cases.len} cases cannot be graded in the ${lane} lane.')
	eprintln('  Grading them would print PASS for checks nobody ran (#1134) — not a verdict about the suite.')
	eprintln('')
	shown := if refused.len > 5 { 5 } else { refused.len }
	for line in refused[..shown] {
		eprintln('    ${line}')
	}
	if refused.len > shown {
		eprintln('    … and ${refused.len - shown} more')
	}
	exit(2)
}

// grade_kind_lane judges every document case of a kind-lane file in that lane,
// in file order, with the document lane's gate handling: a program case is
// other-lane, a pending / gate=skip case is skipped by name, an advisory case's
// failure is ADVISORY-RED.
fn grade_kind_lane(lane string, cases []Case) []Verdict {
	mut out := []Verdict{cap: cases.len}
	for t in cases {
		if is_program_eval_case(t) {
			out << Verdict{
				id:     t.name
				status: 'other-lane'
				note:   '[in-code …] — the program lane'
			}
			continue
		}
		if t.pending != '' {
			out << Verdict{
				id:     t.name
				status: 'skip'
				note:   'pending: ${t.pending}'
			}
			continue
		}
		if t.gate == 'skip' || t.gate == 'pending' {
			out << Verdict{
				id:     t.name
				status: 'skip'
				note:   'gate=${t.gate}'
			}
			continue
		}
		sw := time.new_stopwatch()
		suffixes := match lane {
			'diff' { grade_diff(t.sections) }
			'lint' { grade_lint(t.sections) }
			'fmt' { grade_fmt(t.sections).failures }
			else { grade_case(t.sections) }
		}
		us := sw.elapsed().microseconds()
		if suffixes.len == 0 {
			out << Verdict{
				id:     t.name
				status: 'pass'
				us:     us
			}
			continue
		}
		mut lines := []string{}
		for sfx in suffixes {
			for l in sfx.split('\n') {
				tl := l.trim_space()
				if tl == '' {
					continue
				}
				lines << if tl.starts_with(': ') { tl[2..] } else { tl }
			}
		}
		out << Verdict{
			id:     t.name
			status: if t.gate == 'advisory' { 'advisory-red' } else { 'fail' }
			lines:  lines
			us:     us
		}
	}
	return out
}

// refuse_ungradeable_document_cases exits 2 when any document case is one the
// document core cannot judge. A case like that would PASS having checked
// nothing — the vacuous shape #1127 and #1134 took out of the document runner
// — and a green grade and a skipped grade must not look alike.
fn refuse_ungradeable_document_cases(path string, cases []Case) {
	lines := refusal_lines(path, cases, 'no lane of `cx corpus` grades')
	if lines.len == 0 {
		return
	}
	eprintln('cx corpus: ${lines[0]}')
	for l in lines[1..] {
		eprintln(l)
	}
	exit(2)
}

// note_deferred_sections says, on stderr, which graded cases also carry
// another lane's half that this binary does not grade (the representation
// pair's Arrow lane): the verdict line stays the document runner's, and the
// part it does not cover is named rather than implied.
fn note_deferred_sections(path string, cases []Case) {
	for key, lane in deferred_sections {
		mut ids := []string{}
		for t in cases {
			if key in t.sections {
				ids << t.name.all_before(' ')
			}
		}
		if ids.len > 0 {
			eprintln('cx corpus: ${path}: ${ids.len} case(s) also carry ${section_spelling(key)} — ${lane}; not graded by this binary: ${ids.join(' ')}')
		}
	}
}

// ── the data profile's program lane ─────────────────────────────────────────

// NoEvaluator is the program lane of a binary that cannot execute programs
// (the data profile, partition spec §4): every `[in-code …]` case is named
// OTHER-LANE with the reason, never graded and never counted as a pass. The
// same file graded by a cx that has an evaluator grades those cases.
pub struct NoEvaluator {
pub:
	profile string = 'data'
}

pub fn (n NoEvaluator) grade(path string, gates string, suite string, manual_clock bool) []Verdict {
	mut out := []Verdict{}
	mut found := false
	for t in parse_suite(path) {
		if is_program_eval_case(t) {
			found = true
			out << Verdict{
				id:     t.name
				status: 'other-lane'
				note:   '[in-code …] — the program lane; this ${n.profile}-profile binary has no evaluator, a cx that has one grades it'
			}
		} else {
			out << Verdict{}
		}
	}
	return if found { out } else { []Verdict{} }
}

pub const corpus_help = [
	'Usage: cx corpus [--gates=FILE] [--suite=NAME] [--manual-clock[=BOOL]] [--quiet] [--times] FILE...',
	'',
	'Grade one or more corpus files — `[case …]` documents — with this binary,',
	'and print the same PASS / FAIL lines and `N passed, M failed, K skipped`',
	'summary the in-tree graders print. A case carrying an [in-code …] program',
	'is graded in the program lane; a DOCUMENT case (an input parsed through its',
	'codec, judged on out-cx / out-ast / out-canonical / out-hash / …) by the',
	'document runner\'s own core. One file may carry both.',
	'This is the grader a pure-CX repository runs: `cx` on PATH plus its own',
	'.cxd, with no V toolchain and no checkout of the cx repository.',
	'',
	'A case is judged on [out-text …], [out-multiset …] or [out-err …] under its',
	'own grant=, argv=, tol= and strict-mode tag. `packs=` is read against THIS',
	"binary's composition: a case naming a local-effect pack this profile packs",
	'out is SKIPPED by name, never graded (grading it would answer',
	'E_NO_CALLABLE, which is the pack working, not the case failing). One',
	'word in packs= is no local-effect pack: `platform` names the natives only',
	'the platform build composes, and the embed and cli profiles skip a case',
	'declaring it by that name (cli.md §3.11, RULED: PNAT-1).',
	'A program case may declare the files it reads, each [file name=\'N\' [#TEXT#]]:',
	'the lane writes them into a fresh scratch directory and runs the program',
	'from there, so a relative read finds them; a name that is absolute, climbs',
	'out with `..`, or is declared twice, and a [file …] on a document case, is',
	'REFUSED (exit 2).',
	'',
	'A case\'s gate resolves per-case gate= > the gate= on the file\'s own',
	'[test-suite …] element > the policy\'s suite default > enforced. A suite\'s',
	'status travels with its file: [test-suite … gate=advisory reason=\'…\'] is',
	'advisory wherever the file is graded, and an element gate= other than',
	'enforced or advisory, or gate=advisory with no reason=, is REFUSED (exit 2).',
	'An advisory case names the OPEN issue its red is tracked by —',
	'issue=\'<owner>/<repo>#<n>\', its own or its [test-suite] element\'s — and a',
	'file with an advisory case naming none, or an issue= that is not such a',
	'reference, is REFUSED (exit 2) with every such case named.',
	'The policy (gates.cxd) supplies only the suite default: --gates=FILE names',
	'it; with no flag it is looked for beside the corpus file and up to three',
	'directories above. An absent policy is the EMPTY policy: enforced.',
	'',
	'  --gates=FILE          the gate policy document (default: discovered)',
	'  --suite=NAME          the [suite name=…] the policy is keyed on (default: stdlib)',
	'  --manual-clock[=BOOL] run the DETERMINISTIC clock (default: true) — the way',
	'                        the conformance harness grades port-free cases',
	'                        (sched.md §3.3). --manual-clock=false runs the wall',
	'                        clock, under which every clock-advance case answers',
	'                        CXER4970.',
	'  --quiet               print only the failures and the summary',
	'  --times               end each graded line (PASS / FAIL / ADVISORY-RED) with',
	'                        the case\'s wall time, measured inside this process',
	'                        around that case alone (start-up excluded), as',
	'                        `(12.3 ms)`, and the summary with the file\'s total,',
	'                        `, 45.6 ms in cases`; SKIP and OTHER-LANE lines carry',
	'                        none. Without it no line changes.',
	'',
	'The `cx diff`, `cx lint`, `cx fmt` and streaming-writer suite kinds have',
	'lanes of their own: a file whose cases carry one of those kinds\' sections',
	'is graded, whole, by that lane, with the core its in-tree runner uses; a',
	'file naming two of them is REFUSED (exit 2).',
	'',
	'A program case carrying a section the program lane does not read — one',
	'no grader reads — REFUSES its file with exit 2, naming the case, the',
	'section and the grader that reads it (#1636); an invocation case\'s',
	'[cli-argv …] / [exit-code …] are the program lane\'s own (RULED: D70 (a1)),',
	'and commentary ([doc]/[desc]/[note]/[why]) never refuses.',
	'',
	'A document case of a kind no lane grades — the Arrow shape, the shapes the',
	'CX-program graders own (namespace migration, XPath parity, code diagram),',
	'a section its lane never reads, or no expectation at all — REFUSES its',
	'file with exit 2, naming the case and the runner that owns it, never',
	'reported as passes.',
	'',
	'Exit 0 every case passed; 1 at least one enforced case failed; 2 usage',
	'error, an unreadable file, or a suite neither lane can judge.',
]

// refuse_files_outside_program_lane exits 2 when a DOCUMENT case declares a
// `[file …]` input (gap-129, cx-private#1809, RULED: GAPS-1): the program lane
// is the one that lays a case's files down before it runs, so a document case
// carrying one would be graded with the file silently ignored.
fn refuse_files_outside_program_lane(path string, cases []Case) {
	mut refused := []string{}
	for t in cases {
		if is_program_eval_case(t) || t.files.len == 0 {
			continue
		}
		refused << '${t.name.all_before(' ')} carries [file …], which only the program lane ([in-code …]) lays down'
	}
	if refused.len == 0 {
		return
	}
	eprintln('cx corpus: ${path}: REFUSED — ${refused.len} document case(s) declare input files no document lane reads.')
	for line in refused {
		eprintln('    ${line}')
	}
	exit(2)
}
