// fixtures_grader — the SHARD layer over the one grading loop (#1448,
// RULED: 1448-a; the loop moved to `vcx/corpus` under #1591 D13a).
//
// ── Why this module exists ──────────────────────────────────────────────────
//
// `vcx/tests/code_eval_fixtures_test.v` was the post-merge run's critical path:
// one thread graded ~5,000 fixtures across every module corpus file in 16–29
// minutes while the next-longest test file in the same parallel fan-out
// finished in 4.1 (#1448's measured table, six runs 2026-09-13/14).
// V's `v test <dir>` compiles and runs each `*_test.v` file as its own process
// and fans THOSE out; the test functions inside one file run serially. So only
// separate FILES reach the runner's parallel jobs, and the module walk is split
// across shard files that this module grades on their behalf.
//
// The grading loop itself does not live here any more. D13a (#1591) ruled that
// the `cx` binary grades a corpus file itself, so the loop moved one directory
// further out — to `vcx/corpus`, which `vcx/cmd` links for `cx corpus FILE…` —
// and this module became what is genuinely test-lane-shaped: this repository's
// paths, the shard manifest, the per-shard census files and `run_shard`. Five
// runners once answered the `[out-err …]` question five different ways and
// 1408-a ended that by giving it one owner; the owner is `corpus` now, and a
// shard, the driver and the released binary all call into it.
//
// `vcx/tests/runners/profile_gate/profile_gate.v` still MIRRORS these
// semantics for the profile binaries. That mirror is not this module's
// business and was untouched by 1448-a and by D13a.
module fixtures_grader

import corpus
import cx
// The Ring-2 dispatch registration the module corpus needs: `xap`'s init (the
// composer's module since xap's split, RULED: RS-24) registers the store /
// journal / fabric surfaces, and a shard grading
// conformance/platform/*.cxd without it answers E_NO_CALLABLE for every one of
// them. It is imported HERE and not in `corpus`, deliberately: `corpus` is
// linked by the SHIPPED binary at every profile, and a Ring-2 import there
// would put the store plane into the cli, embed and data artifacts, which the
// profile contract (I4, partition spec §3/§4) forbids. The platform-profile
// `cx` carries the same registration through cmd/platform_verbs_d_cx_platform.v,
// which is why `cx corpus conformance/platform/sso.cxd` grades all 72 cases.
import xap as _
import os
import time

// ── Paths ───────────────────────────────────────────────────────────────────
// This file lives at vcx/tests/fixtures_grader/grader.v, so the repo root is
// three directories up. Every path below is derived from it, so a grader run
// from any CWD reads the same corpus.
pub fn repo_root() string {
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', '..'))
}

pub fn code_cxd_path() string {
	return os.join_path(repo_root(), 'conformance', 'code.cxd')
}

// The corpus ROOT the shard manifest's file names are relative to. #1427-c
// split the module corpus into the ring-legible directories the specs sit in
// (`stdlib/` Ring 1, `platform/` Ring 2) beside the `x/` tier and the XAP
// suites, and two files belong to no ring directory at all — `extended.cxd`
// (#1379) and the Ring-0 codec suite `xml_codec.cxd`. One root covers every
// one of them, which is why a manifest row spells `stdlib/ux.cxd` and
// `platform/flow.cxd` rather than a bare basename.
pub fn corpus_root() string {
	return os.join_path(repo_root(), 'conformance')
}

// The gate policy this repository's suites resolve against. `conformance/
// gates.cxd` is repo=cx (RULED: D68a, K7a crossing 2a) -- it never travels
// with this repository's own conformance/, pinned or standalone -- so the
// front door that builds this pin sets CX_GATES_CXD to ITS OWN copy; a
// standalone build of this repository (no front door) falls back to the
// repo_root()-relative path, which names nothing here and is refused by the
// caller the same way a missing corpus file already is.
pub fn gates_path() string {
	envval := os.getenv('CX_GATES_CXD')
	if envval != '' {
		return envval
	}
	return os.join_path(repo_root(), 'conformance', 'gates.cxd')
}

// corpus_dirs are the subdirectories the module walk discovers, and
// corpus_loose the files it names directly. `check_fixture_shard_manifest.sh`
// derives the same union independently — a walk left on `stdlib/` alone would
// go on passing while grading barely half the corpus, which is exactly the
// vacuous shape the census line refuses.
pub const corpus_dirs = ['stdlib', 'platform', 'x', 'xap']
// extended.cxd is cx-core-data's, graded from its pinned checkout (RULED: RS-12).
pub const corpus_loose = ['../deps/cx-core-data/conformance/extended.cxd', 'xml_codec.cxd']

// ── Delegations to the one loop (vcx/corpus) ────────────────────────────────
//
// Thin, by design: the driver and the shards keep the names they had, and
// there is still exactly ONE body behind each of them.
pub fn ms_line(kind string, what string, extra string, sw time.StopWatch) {
	corpus.ms_line(kind, what, extra, sw)
}

pub fn case_ms_text(fname string, id string, ms i64) string {
	return corpus.case_ms_text(fname, id, ms)
}

// The #1515 per-case timing switch, under the name its own test knows.
pub const timing_cases = corpus.timing_cases

@[inline]
pub fn graded_id(suite string, id string) {
	corpus.graded_id(suite, id)
}

pub fn clamp_section(s string) string {
	return corpus.clamp_section(s)
}

pub fn thrown_matches_out_err(msg string, out_err string) bool {
	return corpus.thrown_matches_out_err(msg, out_err)
}

pub fn same_shape(a string, b string) bool {
	return corpus.same_shape(a, b)
}

pub fn same_multiset(a string, b string) bool {
	return corpus.same_multiset(a, b)
}

pub fn quote_only_diff(got string, exp string) bool {
	return corpus.quote_only_diff(got, exp)
}

pub fn bless_emit(file string, id string, new_text string) {
	corpus.bless_emit(file, id, new_text)
}

pub fn bless_mode() (bool, bool, string) {
	return corpus.bless_mode()
}

pub fn bless_refusal() string {
	return corpus.bless_refusal()
}

pub fn parse_fixtures_in(path string) []corpus.ParsedFixture {
	return corpus.parse_fixtures_in(path)
}

pub fn parse_all_code_fixtures() []corpus.ParsedFixture {
	return corpus.parse_fixtures_in(code_cxd_path())
}

// code_suite_refusal is the shared loader's gate_refusal() for code.cxd — the
// element's gate status and every advisory case's issue (D49a; ADVIS-1,
// RULED: QUAL-1 (b)) — so this driver refuses the file the way `cx corpus`
// and the module shards do, rather than granting an untracked advisory red.
pub fn code_suite_refusal() string {
	return corpus.parse_suite_in(code_cxd_path()).refusal
}

// load_gate_policy resolves THIS repository's conformance/gates.cxd for a
// suite; the reading itself is `corpus`'s.
pub fn load_gate_policy(suite string) (map[string]string, string) {
	return corpus.load_gate_policy_at(gates_path(), suite)
}

// ── The cx build identity this step runs against (#1432, RULED: 1432-a) ─────
//
// The reading is `corpus.build_identity`; the ARTIFACT is this repository's.
pub fn cx_build_identity() string {
	return corpus.build_identity(os.join_path(repo_root(), 'vcx', 'target', 'cx'))
}

// Evaluated once at program init, before any case runs — the reading every
// later one is compared against.
pub const cx_identity_at_start = cx_build_identity()

// The line printed at a step's first recorded failure: unchanged says the
// artifacts held still, MOVED names the mid-run relink (#1432).
pub fn cx_build_identity_note(where string) string {
	return corpus.build_identity_note(grade_options(''), where)
}

// grade_options is the one place this repository's shape is handed to the
// loop: the corpus root, the gate policy, the suite the policy is keyed on and
// the build artifact the #1432 note reads.
fn grade_options(where string) corpus.Options {
	return corpus.Options{
		corpus_root:       corpus_root()
		gates_path:        gates_path()
		suite:             'stdlib'
		where:             where
		identity_bin:      os.join_path(repo_root(), 'vcx', 'target', 'cx')
		identity_at_start: cx_identity_at_start
	}
}

// begin is every driver's and shard's `testsuite_begin`.
//
// Fixture code reads repo files by repo-root-relative path (xap-dist's
// registry/store, packages/gtin/…, market/*.feature.cxd), so the repo root is
// pinned as the process CWD once for the whole file — the same [?lib]-
// resolution contract test_package_fixtures states. Without this the eight
// path-consuming xap-dist cases fail from any other invoking CWD (#377).
//
// It also emits the FIRST line the step writes (#1432, RULED: 1432-a), so a
// run that dies with no assertion still says which build it started against,
// and which shard died.
pub fn begin(step string) {
	root := repo_root()
	println('[code_eval_fixtures] start: ${step}: cx build identity ${cx_identity_at_start}')
	os.chdir(root) or { panic('cannot chdir to repo root ${root}: ${err}') }
}

// grade_stdlib_files runs every fixture of every named module file end-to-end,
// through the one loop in `corpus`.
pub fn grade_stdlib_files(shard string, names []string) corpus.Outcome {
	return corpus.grade_files(grade_options('stdlib/*.cxd (shard ${shard})'), names)
}

// ── The shard manifest (fixture_shards.cxd, beside this file) ───────────────
//
// ONE place says which module file belongs to which shard.
// `make check-fixture-shard-manifest` refuses a module file in no shard, a
// module file in two shards, a row naming a file that does not exist, and a
// shard file with no row — the vacuous-gate class this tree keeps paying for
// (#1127, #1134, #1180, #1209, #1212) applied to the partition itself.
pub struct FixtureShard {
pub:
	name  string
	test  string
	files []string
	// alone: graded after every other shard of its test file has exited, one
	// at a time (`alone=true`, cx-core-code#244: a CPU-cost gauge read beside
	// its sibling shards measures them, not the step).
	alone bool
}

// The manifest sits BESIDE this file, not under conformance/: every walker of
// `conformance/**/*.cxd` treats what it finds there as a fixture SUITE, and
// ring-tag-gate red the post-merge run on 942e7d513 with
// `UNTAGGED suite header (no ring=)` when it was filed there. A file that
// PARTITIONS corpus files is not one of them — the corpus README's own rule.
pub fn manifest_path() string {
	return os.join_path(os.dir(@FILE), 'fixture_shards.cxd')
}

pub fn load_shard_manifest() []FixtureShard {
	mut out := []FixtureShard{}
	src := os.read_file(manifest_path()) or {
		panic('fixture shard manifest unreadable at ${manifest_path()}: ${err}')
	}
	doc := cx.parse(src) or { panic('fixture shard manifest does not parse: ${err}') }
	for node in doc.elements {
		if !node.is_element() || node.element_head().name != 'fixture-shards' {
			continue
		}
		for s in node.element().items {
			if !s.is_element() || s.element_head().name != 'shard' {
				continue
			}
			mut name := ''
			mut test := ''
			mut alone := false
			for a in s.element().attrs {
				if a.name == 'name' {
					name = cx.scalar_value_str_public(a.value)
				}
				if a.name == 'test' {
					test = cx.scalar_value_str_public(a.value)
				}
				if a.name == 'alone' {
					alone = cx.scalar_value_str_public(a.value) == 'true'
				}
			}
			mut files := []string{}
			for f in s.element().items {
				if !f.is_element() || f.element_head().name != 'file' {
					continue
				}
				for a in f.element().attrs {
					if a.name == 'name' {
						files << cx.scalar_value_str_public(a.value)
					}
				}
			}
			out << FixtureShard{
				name:  name
				test:  test
				files: files
				alone: alone
			}
		}
	}
	return out
}

// shard_files answers the module-file list for one shard, and REFUSES an
// unknown shard name rather than grading an empty set: a shard file whose name
// drifted out of the manifest would otherwise pass by grading nothing, which
// is the exact failure this partition introduces.
pub fn shard_files(name string) []string {
	for s in load_shard_manifest() {
		if s.name == name {
			return s.files
		}
	}
	panic('fixture shard "${name}" is not in ${manifest_path()} — a shard that grades nothing is not a pass')
}

// ── FIXTURE_FILES: the pre-merge selection (#1513) ──────────────────────────
//
// `make fixtures FIXTURE_FILES="conformance/xap/xap-on.cxd …"` grades only the
// named corpus files, each through the shard that owns it. The wrapper
// (scripts/run_fixture_shards.sh) owns the resolution: it spells every name
// the manifest's way, REFUSES a name no shard owns rather than skipping it
// quietly, launches only the owning shards, and passes the list down in
// CX_FIXTURE_FILES. A shard reads it here and grades the intersection with its
// own manifest rows.
//
// With the variable unset or empty the intersection is not taken at all, so an
// unselected run is what it was before this existed — the property the
// post-merge run and INT-5 / INT-21 depend on.
pub fn selection() []string {
	raw := os.getenv('CX_FIXTURE_FILES').trim_space()
	if raw == '' {
		return []
	}
	return raw.fields()
}

// ── The per-shard census file ───────────────────────────────────────────────
//
// #1026's census line — `stdlib corpus: N fixtures ran across M module
// file(s); K exercised the [out-err …] channel — …` — is the evidence this
// lane STATES rather than leaves inferred, and every pre-merge RESULTS.md
// quotes it. With the walk sharded, no single process can print it, so each
// shard writes its counts here and scripts/fixtures_census.sh sums them and
// prints the one line in the same byte shape.
pub fn census_dir() string {
	return os.join_path(repo_root(), 'vcx', 'target', 'fixtures')
}

pub fn write_census(shard string, o corpus.Outcome) {
	dir := census_dir()
	os.mkdir_all(dir) or { panic('cannot create the census directory ${dir}: ${err}') }
	mut lines := ['shard=${shard}', 'files=${o.files}', 'ran=${o.ran}',
		'out_err_ran=${o.out_err_ran}']
	mut mods := o.out_err_by_module.keys()
	mods.sort()
	for m in mods {
		lines << 'module:${m}=${o.out_err_by_module[m]}'
	}
	os.write_file(os.join_path(dir, '${shard}.census'), lines.join('\n') + '\n') or {
		panic('cannot write the ${shard} census: ${err}')
	}
}

// report_stdlib_outcome prints the shard's own partial census and its failure
// lists, then answers the enforced-failure count the shard asserts on. The
// partial line is deliberately NOT the `stdlib corpus:` shape — a grep for the
// totals must find the aggregate line and nothing else.
pub fn report_stdlib_outcome(shard string, o corpus.Outcome) int {
	// cx-private#2038: a case CX_CORPUS_UNFAITHFUL lists is SKIP with its why,
	// counted apart from the fixtures that ran — never dropped from the log.
	if o.unfaithful.len > 0 {
		println('${o.unfaithful.len} stdlib fixture(s) SKIPPED in shard ${shard}, not run and not counted in the ${o.ran} that ran — unfaithful on this host (CX_CORPUS_UNFAITHFUL, cx-private#2038):')
		for u in o.unfaithful {
			println('  SKIP ${u}')
		}
	}
	if o.advisory.len > 0 {
		println('${o.advisory.len} advisory stdlib fixture failure(s) of ${o.ran} in shard ${shard} — frontier/unimplemented modules, reported not blocking.')
	}
	if o.enforced.len > 0 {
		println('${o.enforced.len} ENFORCED stdlib fixture failure(s) of ${o.ran} in shard ${shard}:')
		for fl in o.enforced {
			println('  ${fl}')
		}
	}
	mut err_mods := o.out_err_by_module.keys()
	err_mods.sort()
	mut err_parts := []string{}
	for m in err_mods {
		err_parts << '${m}=${o.out_err_by_module[m]}'
	}
	println('stdlib shard ${shard}: ${o.ran} fixtures ran across ${o.files} module file(s); ' +
		'${o.out_err_ran} exercised the [out-err …] channel — ${err_parts.join(' ')}')
	return o.enforced.len
}

// run_shard is the whole body of a shard test file: grade this shard's module
// files, write its census, report, and answer the enforced-failure count plus
// the count that ran. The caller asserts, so a failure is reported at the
// shard's own `test_` line.
pub fn run_shard(shard string) (int, int) {
	sw := time.new_stopwatch()
	mut files := shard_files(shard)
	sel := selection()
	if sel.len > 0 {
		files = files.filter(it in sel)
		// The wrapper launches a shard only when it owns at least one named
		// file, so an EMPTY intersection here means the wrapper and the shard
		// disagree about the partition. That is the vacuous shape one level
		// down — the same refusal shard_files makes for an unknown name.
		if files.len == 0 {
			panic('fixture shard "${shard}" ran under CX_FIXTURE_FILES="${os.getenv('CX_FIXTURE_FILES')}" ' +
				'and owns none of those files — a shard that grades nothing is not a pass')
		}
		println('[fixtures] shard ${shard} selection: ${files.join(' ')}')
	}
	o := grade_stdlib_files(shard, files)
	write_census(shard, o)
	enforced := report_stdlib_outcome(shard, o)
	ms_line('fn', 'shard ${shard}', ' files=${o.files} cases=${o.ran}', sw)
	return enforced, o.ran
}
