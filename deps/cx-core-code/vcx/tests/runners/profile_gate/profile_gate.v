module main

import os
import time
import cx
import fixtures
import code
import math
import encoding.base64

// I4 profile corpus gate (#651/#516, partition spec §4/§7) — proves the
// cli / embed profile ENGINE COMPOSITIONS against the ring-tagged corpus,
// plus the profile binaries' refusal contract.
//
// The runner deliberately does NOT import the platform module: compiled
// bare it IS the cli-profile engine (Rings 0–1, all local-effect packs);
// compiled with the nine `-d cx_no_pack_*` exclusions it IS the embed
// engine. The gate then:
//
//   1. EVAL lane — grades every ring≤1 eval fixture (code.cxd, eval-ring=1,
//      plus conformance/stdlib/* ring≤1 cases) in-process, mirroring the
//      grading semantics of vcx/tests/code_eval_fixtures_test.v (the source
//      of truth for eval grading — both run in the same battery, so a
//      semantic divergence between the two runners fails one of them).
//      On the embed composition the excluded packs' own suites are skipped
//      (their surfaces are OUT of the artifact by construction) and replaced
//      by per-pack REFUSAL probes.
//   2. REFUSAL probes — ring-2 names (store) must refuse as undefined
//      callables in BOTH compositions (no platform module -> live-but-empty
//      registries, spec §4); on embed, each excluded pack's module surface
//      must refuse the same way.
//   3. BINARY probes (--bin=PATH) — the profile binary reports the right
//      `profile` line, refuses the platform verb words BY NAME with rc=2
//      (the #426 rule, extended to profiles), and evaluates a pure program.
//
// Ring-tag semantics: per-case ring override wins over the suite header
// (corpus audit §2 Q2, via fixtures.FixtureSuite.case_ring); code.cxd's
// eval lane rides its `eval-ring=` discriminator. The doc lane is NOT
// re-graded here: parse/emit/canonical live in vcx/cx, byte-identical in
// every profile ≥ Ring 0 — the I2 extraction gate is the doc-lane
// authority (and `conform` already runs at the cli composition).
//
// Usage: v [-d cx_no_pack_*…] run profile_gate.v [--bin=<profile cx>]

// excluded_packs probes the SAME `-d cx_no_pack_*` gates the build uses —
// composition is read off the artifact, never passed as free text.
fn excluded_packs() []string {
	mut off := []string{}
	$if cx_no_pack_io ? {
		off << 'io'
	}
	$if cx_no_pack_env ? {
		off << 'env'
	}
	$if cx_no_pack_process ? {
		off << 'process'
	}
	$if cx_no_pack_time ? {
		off << 'time'
	}
	$if cx_no_pack_random ? {
		off << 'random'
	}
	$if cx_no_pack_log ? {
		off << 'log'
	}
	$if cx_no_pack_term ? {
		off << 'term'
	}
	$if cx_no_pack_http_client ? {
		off << 'http-client'
	}
	$if cx_no_pack_sched ? {
		off << 'sched'
	}
	$if cx_no_pack_ffi ? {
		off << 'ffi'
	}
	return off
}

fn composition() string {
	n := excluded_packs().len
	if n == 0 {
		return 'cli'
	}
	if n == 10 {
		return 'embed'
	}
	return 'custom'
}

// excluded pack -> its conformance/stdlib suite basename. term's row is new
// with #1427: it has no MODULE surface (no stdlib/term.cx, no `[?lib]`, so
// no entry in pack_probe below, which probes a module surface), but 1427-e
// gave it the corpus it had been shipping without — and a corpus is exactly
// what this map exists to skip on a profile that packs its dispatch out.
// Without the row the embed profile grades ten `$term-*` fixtures against a
// binary built with `-d cx_no_pack_term` and gets E_NO_CALLABLE ten times,
// which is the pack working, not the pack failing. The cli profile still
// grades all ten. http-client's cases are conformance/stdlib/http-client.cxd
// since 1427-e made the Ring-1 half a module of its own: they were http.cxd's
// `ring=1`-tagged cases, and a row still pointing at `http` would leave the
// embed profile grading 98 client fixtures against a binary built with
// `-d cx_no_pack_http_client` — E_NO_CALLABLE ninety-eight times, which is
// the pack working, not the pack failing.
//
// time has NO row (RULED: TIMEP-1, #1586): the `time` pack is the clock
// reads alone — the six `time_clock_prims` — and the module's clock-free half
// (parsing, formatting, construction, duration and calendar arithmetic, the
// recurrence and business-calendar surfaces) is composed into every profile.
// So conformance/stdlib/time.cxd is graded at embed like any other ring=1
// suite, and the cases that read the clock say so with `packs=time`, which is
// what skips them here — the whole-suite skip would have hidden the half the
// embed profile now carries, and a pure checker (connector's `validate`)
// depends on it there.
const pack_suite = {
	'io':          'io'
	'env':         'env'
	'process':     'process'
	'random':      'random'
	'log':         'log'
	'term':        'term'
	'http-client': 'http-client'
	'sched':       'sched'
	'ffi':         'ffi'
}

// per-pack refusal probes (embed): the pack's module surface must refuse
// as an undefined callable — grant-all, so a CXER0271 denial (which would
// mean the pack IS in the artifact) fails the probe. time's probe is a clock
// read: the clock is what the pack excludes, the rest of the module stays
// (RULED: TIMEP-1).
const pack_probe = {
	'io':          '[?lib "cx-stdlib/io" as=io] [$io:exists "/"]'
	'env':         '[?lib "cx-stdlib/env" as=env] [$env:os-name]'
	'process':     '[?lib "cx-stdlib/process" as=process] [$process:run "true"]'
	'time':        '[?lib "cx-stdlib/time" as=time] [$time:now]'
	'random':      '[?lib "cx-stdlib/random" as=random] [$random:crypto-bytes 4]'
	'log':         '[?lib "cx-stdlib/log" as=log] [$log:info "x"]'
	'http-client': '[?lib "cx-stdlib/http-client" as=http] [$http:get "http://127.0.0.1:1/x"]'
	'sched':       '[?lib "cx-stdlib/sched" as=sched] [$sched:timers]'
	'ffi':         '[?lib "cx-stdlib/ffi" as=ffi] [$ffi:open "libc.so.6"]'
}

const ring2_probe = '[?lib "cx-platform/store" as=store] [$store:open "mem://"]'

// dependent-module refusal probes (embed; RULED: SPF-1, #895) — the OTHER
// half of the pack story. `pack_probe` above proves the excluded pack's own
// surface is gone. This proves that a module which is PRESENT in every
// profile but NORMATIVELY depends on an excluded pack refuses at its own
// COMPOSITION point, with its own typed code, naming the missing pack —
// instead of composing something half-alive and failing later on a derived
// symptom. supervise did exactly that: with `sched` out it built its
// channel names from an empty id and surfaced `[?channel] requires :name`
// 25 fixtures deep. Keyed excluded pack -> (program, expected CXER code).
const dependent_module_probe = {
	'sched': [
		'[?lib "cx-stdlib/supervise" as=sup] [\$sup:start [policy strategy=:one-for-one] ([child name="a" [fn [?fn () 1]]])]',
		'CXER5095',
	]
}

// A recorded failure. `msg` is the same string this gate has always printed;
// the sidecar fields carry the fixture's identity alongside it, so a reader
// never has to guess it back out of prose.
struct Failure {
	label string // fixture label ('supervise.cxd/sup-011-…'); '' for a probe
	suite string // suite file basename ('supervise.cxd'); '' for a probe
	level string // the fixture's level= ('behavior', 'concurrency', …)
	lane  string // 'proc' (in-process grade) | 'bin' (profile binary) | 'probe'
	msg   string // the verbatim failure line
	// idx / seq — the case's WALK INDEX and the failure's order within the
	// case (#1590). A sharded run merges K slices back into the serial walk's
	// order on exactly these two numbers, so the failure list a parent prints
	// is the list the serial walk would have printed. `-1` for a probe.
	idx int = -1
	seq int
}

struct GateStats {
mut:
	ran               int
	skipped           int
	bin_ran           int // R3.11: cases graded through the profile BINARY
	bin_inexpressible int // R3.11: counted + reported, never silent
	bin_data_fallback int // R3.11: §1.3 data-echo answers on parse-error fixtures
	failures          []Failure
	advisory          []Failure
	// Grading context — set once at each grade entry, read by record() so
	// every failure carries the fixture's identity.
	cur_label string
	cur_suite string
	cur_level string
	cur_lane  string
	cur_idx   int = -1
	seq       int
}

// load_gate_policy mirrors code_eval_fixtures_test.v (conformance/gates.cxd:
// per-case gate= > per-module entry > per-suite default > enforced). Since
// D49a (#1633) a case's gate already carries its [test-suite] element's when it
// has none of its own — the shared loader folds it in — so the module row is
// only reached for a suite whose element is silent, and `make
// gates-manifest-gate` holds every row equal to its element.
fn load_gate_policy(conf_dir string, suite string) (map[string]string, string) {
	mut m := map[string]string{}
	mut suite_default := ''
	mut policy_default := ''
	// conformance/gates.cxd is repo=cx (RULED: D68a, K7a crossing 2a); the
	// front door sets CX_GATES_CXD to its own copy, same as grader.v's
	// gates_path() -- conf_dir here is @FILE-relative and correct for
	// code.cxd (which does travel with this repository) but not for gates.cxd.
	gates_envval := os.getenv('CX_GATES_CXD')
	gates_path := if gates_envval != '' { gates_envval } else { os.join_path(conf_dir, 'gates.cxd') }
	src := os.read_file(gates_path) or { return m, suite_default }
	doc := cx.parse(src) or { return m, suite_default }
	for node in doc.elements {
		if node.is_element() {
			if node.element_head().name == 'gate-policy' {
				for a in node.element().attrs {
					if a.name == 'default' {
						policy_default = cx.scalar_value_str_public(a.value)
					}
				}
				for s in node.element().items {
					if s.is_element() {
						if s.element_head().name == 'suite' {
							mut sname := ''
							mut sdefault := ''
							for a in s.element().attrs {
								if a.name == 'name' {
									sname = cx.scalar_value_str_public(a.value)
								}
								if a.name == 'default' {
									sdefault = cx.scalar_value_str_public(a.value)
								}
							}
							if sname != suite {
								continue
							}
							suite_default = sdefault
							for md in s.element().items {
								if md.is_element() {
									if md.element_head().name == 'module' {
										mut mn := ''
										mut mg := ''
										for a in md.element().attrs {
											if a.name == 'name' {
												mn = cx.scalar_value_str_public(a.value)
											}
											if a.name == 'gate' {
												mg = cx.scalar_value_str_public(a.value)
											}
										}
										if mn != '' {
											m[mn] = mg
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}
	if suite_default == '' {
		suite_default = policy_default
	}
	return m, suite_default
}

// same_shape / same_multiset mirror code_eval_fixtures_test.v verbatim.
fn same_shape(a string, b string) bool {
	at := a.fields()
	bt := b.fields()
	if at.len != bt.len {
		return false
	}
	for i, t in at {
		if t != bt[i] {
			return false
		}
	}
	return true
}

fn multiset_items(s string) []string {
	mut inner := s.trim_space()
	if inner.starts_with('(') && inner.ends_with(')') {
		inner = inner[1..inner.len - 1]
	}
	mut items := []string{}
	for part in inner.split(',') {
		t := part.trim_space()
		if t != '' {
			items << t
		}
	}
	return items
}

fn same_multiset(a string, b string) bool {
	mut ai := multiset_items(a)
	mut bi := multiset_items(b)
	if ai.len != bi.len {
		return false
	}
	ai.sort()
	bi.sort()
	for i, t in ai {
		if t != bi[i] {
			return false
		}
	}
	return true
}

// clamp_section mirrors code_eval_fixtures_test.v — the eval consumer's
// section end-detection (bare `---` line / blank-line-then-comment).
fn clamp_section(s string) string {
	mut end := s.len
	mut probe := 0
	for probe < s.len {
		next := s.index_after('\n---', probe) or { break }
		if next + 4 < s.len {
			c := s[next + 4]
			if c == ` ` || c == `\n` {
				end = next
				break
			}
		} else {
			end = next
			break
		}
		probe = next + 1
	}
	if ci := s.index('\n\n#') {
		if ci < end {
			end = ci
		}
	}
	return s[..end].trim_right(' \t\n')
}

// section reads a legacy-keyed section body off a FixtureCase, clamped the
// way the eval grader consumes it.
fn section(c fixtures.FixtureCase, key string) string {
	return clamp_section(c.sections[key] or { '' })
}

// grade_case mirrors the code_eval_fixtures_test.v eval-grading loop:
// grant policy (explicit > CXER0271->empty > all), parse_program, eval,
// out-err contains, multiset / tol / same_shape out-text.
// needs_excluded_pack reports whether the case declares a dependency on a
// pack this composition excludes (fixtures.cxs `packs=`) — or on the platform
// build's natives, the tag word `platform` (RULED: PNAT-1), which no
// composition this runner grades carries: it imports no platform module, and
// the cli and embed binaries are built without `-d cx_platform`.
fn needs_excluded_pack(c fixtures.FixtureCase, off []string) bool {
	for p in c.packs {
		if p in off || p == platform_tag {
			return true
		}
	}
	return false
}

// The `[out-err …]` readings are `code`'s, not this runner's — one grader
// for every lane (RULED: 1408-a, code/out_err_matches.v). R3.12 / audit F-19
// is unchanged: a THROWN error satisfies a case only when its message carries
// the expected CXER code.
fn thrown_matches_out_err(msg string, out_err string) bool {
	return code.out_err_matches_thrown(msg, out_err)
}

fn grade_case(label string, c fixtures.FixtureCase, mut st GateStats, advisory bool) {
	st.cur_label = label
	st.cur_suite = label.all_before('/')
	st.cur_level = c.level
	st.cur_lane = 'proc'
	in_code := section(c, 'in_code')
	in_cx := section(c, 'in_cx')
	out_text := section(c, 'out_text')
	out_err := section(c, 'out_err')
	out_multiset := section(c, 'out_multiset')
	if in_code.trim_space() == '' {
		return
	}
	if c.level == 'visualization' {
		return
	}
	st.ran++
	mut env := code.new_env()
	defer {
		env.close() // #1597: the finished case leaves nothing reachable
	}
	// gap-129 (cx-private#1809, RULED: GAPS-1): the case's [file …] inputs,
	// laid down in a fresh scratch directory the program runs from — the
	// mirror of vcx/corpus's case_files_lay_down, so this lane reads the same
	// files the module lane does.
	if c.files.len > 0 {
		why := fixtures.files_refusal(c.files)
		if why != '' {
			st.record('${label}: REFUSED — the case ${why}', advisory)
			return
		}
		orig_cwd := os.getwd()
		files_dir := os.join_path(os.temp_dir(), 'cx-profile-files-${os.getpid()}-${time.now().unix_nano()}')
		for f in c.files {
			target := os.join_path(files_dir, f.name)
			os.mkdir_all(os.dir(target)) or {
				st.record('${label}: cannot lay down [file name=\'${f.name}\']: ${err.msg()}', advisory)
				return
			}
			os.write_file(target, f.text) or {
				st.record('${label}: cannot lay down [file name=\'${f.name}\']: ${err.msg()}', advisory)
				return
			}
		}
		os.chdir(files_dir) or {
			st.record('${label}: cannot enter the case\'s scratch directory: ${err.msg()}', advisory)
			return
		}
		// defer(fn): a block-level `defer` runs when the `if` closes — the
		// files were removed and the working directory restored before the
		// program ran (the profile gate's io-file-fixture reds).
		defer(fn) {
			os.chdir(orig_cwd) or {}
			os.rmdir_all(files_dir) or {}
		}
	}
	// sched.md §3.3 loop-construction selector: the conformance harness runs the
	// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
	// without this every test-clock-advance case would answer CXER4970.
	// GUARDED for the EMBED profile. This same runner is compiled twice
	// (vcx/Makefile:951-952): once plainly for target/profiles/cli/cx, and
	// once with $(CX_PACKS_OFF) — which carries `-d cx_no_pack_sched` — for
	// target/profiles/embed/cx. `sched_set_manual_clock` is defined in
	// vcx/code/stdlib_sched_notd_cx_no_pack_sched.v, whose `_notd_` name is
	// exactly the rule that removes it under that flag, so an unguarded call
	// is `unknown function` at the embed compile. Same guard, same reason, as
	// the flag's two CLI parse sites (vcx/cmd/main.v, vcx/cmd/eval.v).
	$if !cx_no_pack_sched ? {
		code.sched_set_manual_clock(true)
	}
	code.register_conformance_test_modules(mut env.state.module_table)
	if 'strict-mode' in c.tags {
		env.state.strict = true
	}
	if in_cx != '' && in_cx != '[ignored]' && in_cx != '[empty]' {
		if n := code.fixture_doc_node(in_cx) {
			env.bind_set('doc', n)
			env.bind_set('input', n)
		}
	}
	if c.grant == 'none' {
		// PYE-3 (#926): behavior case pinned to the EMPTY set — proves the
		// exercised surface is ungated (argv/parse-args).
		code.caps_set_empty()
	} else if c.grant != '' {
		// Through the ABI grant-spec parser, not `caps_set_list`: a SCOPED
		// token (`read=/tmp/cx-scope-data`, RULED: 1061-a) is a grant with a
		// PATH ROOT, and `caps_set_list` only knows bare capability names — it
		// answered CXER0274 E_CAP_UNKNOWN for the whole token and this runner
		// PANICKED on it. `fixtures_grader/grader.v` and
		// `code_eval_fixtures_test.v` have used `caps_apply_spec` for exactly
		// this since the scoped grants landed; this is the third grader
		// catching up, not a new rule. The loud refusal for a genuinely
		// unknown name (#713) is unchanged — the parser still raises it.
		code.caps_apply_spec(c.grant) or {
			panic('fixture [grant …] refused (#713 loud unknown-cap): ${err.msg()}')
		}
	} else {
		// cx-private#1831: no grant= is no capability, whatever the case
		// expects — the expected answer never picks the set
		code.caps_set_empty()
	}
	// Program argv (#926, PYE-2): fixture-declared vector, argv[0] included;
	// cleared otherwise so no cross-case leak.
	code.set_program_argv(c.argv.split_any(' \t').filter(it != ''))
	// the effects trace is kept only for a case that declares [out-effects …] (the rule
	// corpus/grade.v grades by); every other case runs as the CLI does (trace off), so a
	// fused pass over a file — which declines while the trace is on — reports the same
	// plan in this lane and in the profile binary (cx-1957-02 at cx-core-code#168)
	code.effects_trace_set('out_effects' in c.sections)
	prog := cx.parse_program(in_code) or {
		if out_err != '' {
			// R3.12 / audit F-19: a thrown error only satisfies an out-err
			// case when it carries the EXPECTED code — the blanket pass here
			// replicated the #404–#407 false-green class into this lane.
			if !thrown_matches_out_err(err.msg(), out_err) {
				st.record('${label}: parse threw "${err.msg()}" but expected ${out_err} (R3.12)',
					advisory)
			}
			return
		}
		st.record('${label}: parse: ${err}', advisory)
		return
	}
	mut result := code.eval(prog.body, mut env) or {
		if out_err != '' {
			if !thrown_matches_out_err(err.msg(), out_err) {
				st.record('${label}: eval threw "${err.msg()}" but expected ${out_err} (R3.12)',
					advisory)
			}
			return
		}
		st.record('${label}: eval: ${err}', advisory)
		return
	}
	// EV-PULL (stream 17 W1): the runner is a result boundary — force
	// with the env alive (mirrors code_eval_fixtures_test.v).
	result = code.force_lazy_result(result, mut env)
	// Serialization boundary (§8.6, mirrors code_eval_fixtures_test.v): a
	// function value reaching the program result is CXER0291, not rendered.
	// #1147 deepened the boundary to the full walk (a NESTED callable — a
	// map value, a wrapped child — refuses the same way); this mirror must
	// walk too, or the [proc] lane diverges from the CLI result path, which
	// is how the bug-wave gate went red on program-fn-emit-002/003.
	if cx.contains_fn_value(result) {
		if out_err != '' {
			if !out_err.contains('CXER0291') {
				st.record('${label}: expected ${out_err}, got function value (CXER0291)', advisory)
			}
		} else {
			st.record('${label}: function value not serialisable (CXER0291), expected ${out_text.trim_space()}',
				advisory)
		}
		return
	}
	if out_err != '' {
		if !code.out_err_matches(code.render_canonical(result), out_err) {
			st.record('${label}: expected ${out_err}, got ${code.render_canonical(result)}',
				advisory)
		}
		return
	}
	rendered := code.render_canonical(result).trim_space()
	if out_multiset != '' {
		if !same_multiset(rendered, out_multiset.trim_space()) {
			st.record('${label}: multiset mismatch\n  got:      ${rendered}\n  expected: ${out_multiset.trim_space()}',
				advisory)
		}
		return
	}
	expected := out_text.trim_space()
	if c.tol > 0 {
		if math.abs(rendered.f64() - expected.f64()) > c.tol * math.abs(expected.f64()) {
			st.record('${label}: tol mismatch (tol=${c.tol})\n  got:      ${rendered}\n  expected: ${expected}',
				advisory)
		}
	} else if !same_shape(rendered, expected) {
		st.record('${label}: mismatch\n  got:      ${rendered}\n  expected: ${expected}', advisory)
	}
}

fn (mut st GateStats) record(msg string, advisory bool) {
	f := Failure{
		label: st.cur_label
		suite: st.cur_suite
		level: st.cur_level
		lane:  st.cur_lane
		msg:   msg
		idx:   st.cur_idx
		seq:   st.seq
	}
	st.seq++
	if advisory {
		st.advisory << f
	} else {
		st.failures << f
	}
}

// probe_fail records a REFUSAL/BINARY probe failure — there is no fixture
// behind it, so it carries no label/suite/level.
fn (mut st GateStats) probe_fail(msg string) {
	st.failures << Failure{
		lane: 'probe'
		msg:  msg
	}
}

// ── R3.11 (audit F-18): the FULL graded corpus through the PROFILE BINARY ──
//
// The in-process lane grades the engine COMPOSITION; the binary is what
// ships — a `$if cx_platform` mistake in cmd/ could break `cx <file>` at a
// profile and still pass the in-process battery. This lane runs every
// binary-expressible eval case through the real `cx` run surface:
// program → tmp file; in-cx doc → `--data=FILE` (spec code.md §1.3);
// grants → `--allow-<cap>` / `--allow-all` / deny-by-default for CXER0271
// cases (spec/03-approved/misc/cli.md §3.7).
//
// Binary-INEXPRESSIBLE cases are counted and reported, never silent:
//   - test-registry modules (./local-helpers.cx, github.com/example/*, …)
//     exist only in the in-process conformance registry (#701)
//   - strict-mode-tagged cases (no --strict run flag)
//   - [?channel]-carrying and visualization cases (session-scoped surfaces)
// Those stay covered by the in-process lane above.

const bin_inexpressible_libs = ['./local-helpers.cx', './public-only-module.cx', './mixed-module.cx',
	'./scope-frames-module.cx', 'github.com/example/', 'https://cdn.example.com/',
	'cx-stdlib/json/encoder',
	// #1298 — the module-purity battery. Same class as the four above: these
	// sources live in the in-process conformance registry and nowhere on
	// disk, so the run surface can only report that the file is missing.
	'./impure-sibling-dollar.cx', './impure-sibling-bareword.cx', './pure-siblings.cx',
	'./impure-only.cx', './calls-imported-impure.cx',
	// #1515 (RULED: GRADER-1) — the shared-parse isolation pair. Same class as
	// every name above: `register_conformance_test_modules` seeds these two
	// sources in the IN-PROCESS registry and they exist nowhere on disk, so the
	// spawned profile binary can only report the file missing. The in-process
	// lane is where the property lives — the parse is shared, the binding is
	// not — and the binary lane has nothing to add to it.
	//
	// `./shadowed-const.cx` is what red the gate: its case expects `(99, 10)`
	// and the binary answered CXER0210 MODULE_FILE_NOT_FOUND.
	// `./duplicate-def.cx` did not red, and that is worse — its case expects
	// CXER0210 and the binary produced CXER0210 for the WRONG reason (the file
	// is absent, not the def duplicated), so it passed while proving nothing.
	// Both are annotated, for the same one reason.
	'./duplicate-def.cx', './shadowed-const.cx',
	// https://github.com/cx-home/cx-core-code/issues/450 — the same in-process registry class.
	'./lib-const-tuple.cx',
	// #1661 (RULED: SHIP-1) — the raw-text module. Same class: an in-process
	// registry source the profile binary cannot open.
	'./raw-text-module.cx', './unterminated-raw-module.cx',
	// cx-private#1777 bug 1 — the same in-process registry class.
	'./def-body-unparsable.cx', './def-body-unparsable-inline.cx', './def-body-unlexable.cx',
	'./def-body-text-repeated-in-doc.cx', './def-body-text-repeated-in-quote.cx']

fn binary_expressible(c fixtures.FixtureCase) bool {
	in_code := section(c, 'in_code')
	for lib in bin_inexpressible_libs {
		if in_code.contains("'${lib}") || in_code.contains("'${lib}'") {
			return false
		}
	}
	if 'strict-mode' in c.tags {
		return false
	}
	// argv-carrying cases (#926, PYE-2): the fixture pins an exact
	// [resource, ...args] vector including argv[0]; on the run surface
	// argv[0] is the REAL tmp program path, so the pinned vector cannot be
	// reproduced. Covered by the in-process lane (which installs it).
	if c.argv != '' {
		return false
	}
	return true
}

fn grade_case_binary(label string, c fixtures.FixtureCase, bin string, tmp string, mut st GateStats, advisory bool) {
	st.cur_label = label
	st.cur_suite = label.all_before('/')
	st.cur_level = c.level
	st.cur_lane = 'bin'
	in_code := section(c, 'in_code')
	in_cx := section(c, 'in_cx')
	out_text := section(c, 'out_text')
	out_err := section(c, 'out_err')
	out_multiset := section(c, 'out_multiset')
	if in_code.trim_space() == '' || c.level == 'visualization' {
		return
	}
	if !binary_expressible(c) {
		st.bin_inexpressible++
		return
	}
	st.bin_ran++
	// gap-129 (cx-private#1809): the case's [file …] inputs, laid down in a
	// fresh scratch directory the spawned binary runs from (it inherits this
	// shard's working directory — a shard is one single-threaded process).
	if c.files.len > 0 {
		bwhy := fixtures.files_refusal(c.files)
		if bwhy != '' {
			st.record('${label}[bin]: REFUSED — the case ${bwhy}', advisory)
			return
		}
		orig_cwd := os.getwd()
		files_dir := os.join_path(os.abs_path(tmp), 'case-files-${time.now().unix_nano()}')
		for f in c.files {
			target := os.join_path(files_dir, f.name)
			os.mkdir_all(os.dir(target)) or {
				st.record('${label}[bin]: cannot lay down [file name=\'${f.name}\']: ${err.msg()}', advisory)
				return
			}
			os.write_file(target, f.text) or {
				st.record('${label}[bin]: cannot lay down [file name=\'${f.name}\']: ${err.msg()}', advisory)
				return
			}
		}
		os.chdir(files_dir) or {
			st.record('${label}[bin]: cannot enter the case\'s scratch directory: ${err.msg()}', advisory)
			return
		}
		defer(fn) {
			os.chdir(orig_cwd) or {}
			os.rmdir_all(files_dir) or {}
		}
	}
	prog_path := os.join_path(tmp, 'case.cx')
	os.write_file(prog_path, in_code) or {
		st.record('${label}[bin]: write: ${err}', advisory)
		return
	}
	// PYE-2 (#926): cx flags bind BEFORE the program resource — everything
	// after it is the program's argv. Flags first, prog_path LAST.
	mut args := []string{}
	// sched.md §3.3's loop-construction selector, on the BINARY lane (RULED:
	// 1358-b) — the same posture the in-process lane above selects with
	// `code.sched_set_manual_clock(true)`, and for the same reason. This lane
	// grades the SAME corpus through a spawned profile binary, where an
	// in-process global cannot reach; the flag is how a harness says it to a
	// subprocess.
	//
	// WHY IT WAS MISSING, since that is the actual defect (#1358, found by the
	// gate at f2d9501d0): before #1358 `clock_mode` was hard-set to `manual`
	// at construction, so a spawned binary was ALREADY deterministic and this
	// lane needed to say nothing. #1358 made `:wall` the production default,
	// which is right, and taught the in-process harness and `cx FILE
	// --manual-clock` to opt in — but this lane spawns a binary and opts into
	// nothing, so it began grading a `:manual` corpus against a `:wall` clock.
	// 25 cases across sched.cxd and supervise.cxd said so: `sched-005` read
	// back `':wall'` where it pins `':manual'`, and every `test-clock-advance`
	// body answered CXER0202 over CXER4970.
	//
	// It is safe for EVERY profile, not just the ones carrying sched: the flag
	// is parsed unconditionally (`vcx/cmd/main.v`) and its effect sits behind
	// `$if !cx_no_pack_sched ?`, so a sched-less profile accepts it and does
	// nothing. And it is not a capability flag, so it does not disturb the
	// PYE-3 deny-by-default pins below.
	args << '--manual-clock'
	if in_cx != '' && in_cx != '[ignored]' && in_cx != '[empty]' && in_cx != '[doc]' {
		doc_path := os.join_path(tmp, 'case-doc.cx')
		os.write_file(doc_path, in_cx) or {
			st.record('${label}[bin]: write doc: ${err}', advisory)
			return
		}
		args << '--data=${doc_path}'
	}
	if c.grant == 'none' {
		// PYE-3: ungated-surface behavior pin — deny-by-default, no flags.
	} else if c.grant != '' {
		for g in c.grant.split_any(' \t,').filter(it != '') {
			args << '--allow-${g}'
		}
	}
	// no grant=: deny-by-default, no flags, whatever the case expects
	// (cx-private#1831)
	args << prog_path
	case_tmp := os.join_path(tmp, 'scratch')
	os.rmdir_all(case_tmp) or {}
	os.mkdir_all(case_tmp) or {
		st.record('${label}[bin]: mkdir scratch: ${err}', advisory)
		return
	}
	mut r := run_bin_isolated_tmp(bin, args, case_tmp)
	// #1473 — a reading that says nothing about the CASE gets one second,
	// serial look before it is recorded. The gate spawns ~8000 short-lived
	// children per run; on 2026-09-14, under a 15-minute load average of 30,
	// `code.cxd/program-fn-010-fn-not-serializable[bin]` — two lines, cannot
	// loop — ran 120 s and was SIGKILLed, and the same case on the same binary
	// exited in under a second 25 times out of 25 in isolation. That is #973's
	// class, a runtime hang under scheduler pressure, and it is not a fact
	// about the tree.
	//
	// It is a RE-GRADE, not a retry-until-green: the case must still pass on
	// its second reading, and a second HANG is recorded exactly as the first
	// one was, with both loads named. Nothing is skipped and no bound moves —
	// `case_hang_limit_s` is untouched.
	mut regrade := fixtures.regrade_class(r.hung, r.rc, r.err)
	mut first_load := ''
	if regrade != '' {
		first_load = fixtures.load_1m_str()
		eprintln('PROFILE-GATE RE-GRADE: ${label}[bin] answered ${regrade} at one-minute load ${first_load} — reading it once more, serially (#1473, #1479)')
		os.rmdir_all(case_tmp) or {}
		os.mkdir_all(case_tmp) or {
			st.record('${label}[bin]: mkdir scratch for the re-grade: ${err}', advisory)
			return
		}
		r = run_bin_isolated_tmp(bin, args, case_tmp)
		regrade = fixtures.regrade_class(r.hung, r.rc, r.err)
	}
	if r.hung {
		// #1336: a hang is pathology, never a frontier-module shortfall —
		// it is recorded HARD (not advisory) so it cannot be summarized
		// away and the gate cannot print OK over it.
		twice := if first_load != '' { ' on BOTH readings (first at load ${first_load})' } else { '' }
		st.record('${label}[bin]: HANG — the case process was still running after ${case_hang_limit_s}s and was SIGKILLed${twice} (a case-internal liveness deadline tops out at 60s; this is a deadlock) [one-minute load ${fixtures.load_1m_str()}]',
			false)
		return
	}
	if first_load != '' {
		eprintln('PROFILE-GATE RE-GRADE: ${label}[bin] passed its second reading at one-minute load ${fixtures.load_1m_str()}')
	}
	got := r.out.trim_space()
	if out_err != '' {
		// an err VALUE prints [err code=…] rc=0; a THROWN error prints on
		// stderr rc!=0 — either must carry the expected code (R3.12 rule)
		if r.rc == 0 {
			if !code.out_err_matches(got, out_err) {
				// code.md §1.3: "a pure-data resource evaluates to itself" —
				// a program-parse-error fixture whose in-code IS valid data
				// legitimately answers the DATA echo on the bare run surface
				// (the fallback in code/api.v). The parse-error expectation is
				// the PROGRAM surface's, which the in-process lane grades.
				fallback := cx.convert_by_name(in_code, 'cx', 'cx', false) or { '' }
				if fallback != '' && same_shape(got, fallback.trim_space()) {
					st.bin_data_fallback++
					return
				}
				st.record('${label}[bin]: expected ${out_err}, got (rc=0): ${got}', advisory)
			}
		} else {
			if !thrown_matches_out_err(r.err + got, out_err) {
				st.record('${label}[bin]: expected ${out_err}, binary exited rc=${r.rc}: ${r.err.trim_space()}',
					advisory)
			}
		}
		return
	}
	if r.rc != 0 {
		// RULED R5.13: a top-level err RESULT is a FAILING program — the
		// rendered err is still the program's answer on STDOUT, but the
		// process exits 1. A fixture that pins an err VALUE as its
		// out_text is therefore graded on the OUTPUT with rc=1 expected,
		// not recorded as a crash. Anything else nonzero stays a failure.
		// #1351 — `starts_with('[err')` could not see a SEQUENCE. `[?for]` and
		// `[?map]` COLLECT errs, so the rendered answer starts with `(`, and
		// the run surface puts a multi-form result's err on a later line. The
		// wave-4 gate reported 16 of these as crashes — `([err …], [err …])`,
		// `([tick …], [err …])` — every one a program correctly exiting 1
		// under T1.1 with an EMPTY stderr.
		//
		// `code.output_carries_err` is now the ONE text-side implementation,
		// beside `result_carries_err`, so this grader and the next cannot
		// drift apart again. It only WIDENS what is tolerated: the output
		// still has to match the fixture's expectation below, so a real crash
		// — which produces no matching output — still fails.
		if r.rc == 1 && code.output_carries_err(out_text) {
			expected_err := out_text.trim_space()
			if same_shape(got, expected_err)
				|| same_shape(bin_tail(got, expected_err), expected_err) {
				return
			}
		}
		st.record('${label}[bin]: rc=${r.rc}: ${r.err.trim_space()}', advisory)
		return
	}
	// The run surface renders EACH top-level form's result (#16, deliberate:
	// it agrees with the data reading's multi-root emit) — the implicit doc
	// root / intermediate nulls print BEFORE the program result the fixture
	// pins. The fixture's expectation is the FINAL value, so a multi-form
	// output matches on its TAIL lines; the in-process lane still pins the
	// exact final result, so nothing weakens.
	if out_multiset != '' {
		if !same_multiset(got, out_multiset.trim_space())
			&& !same_multiset(bin_tail(got, out_multiset), out_multiset.trim_space()) {
			st.record('${label}[bin]: multiset mismatch\n  got:      ${got}\n  expected: ${out_multiset.trim_space()}',
				advisory)
		}
		return
	}
	expected := out_text.trim_space()
	if c.tol > 0 {
		gv := bin_tail(got, expected)
		if math.abs(gv.f64() - expected.f64()) > c.tol * math.abs(expected.f64()) {
			st.record('${label}[bin]: tol mismatch (tol=${c.tol})\n  got:      ${gv}\n  expected: ${expected}',
				advisory)
		}
	} else if !same_shape(got, expected) && !same_shape(bin_tail(got, expected), expected) {
		st.record('${label}[bin]: mismatch\n  got:      ${got}\n  expected: ${expected}', advisory)
	}
}

// bin_tail returns the last K lines of `got`, K = the expected text's line
// count — the multi-form run surface prints doc roots / intermediate values
// ahead of the final program result the fixture pins (#16).
fn bin_tail(got string, expected string) string {
	k := expected.trim_space().split_into_lines().len
	lines := got.split_into_lines()
	if lines.len <= k {
		return got
	}
	return lines[lines.len - k..].join('\n')
}

// probe_refusal evaluates PROGRAM under a full grant and requires the
// undefined-callable refusal (the §4 not-in-subset class). Anything else —
// a real result, a CXER0271 denial, any other error — fails the gate: the
// surface would be IN the artifact.
fn probe_refusal(what string, program string, mut st GateStats) {
	mut env := code.new_env()
	defer {
		env.close() // #1597: the finished case leaves nothing reachable
	}
	// sched.md §3.3 loop-construction selector: the conformance harness runs the
	// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
	// without this every test-clock-advance case would answer CXER4970.
	// GUARDED for the EMBED profile. This same runner is compiled twice
	// (vcx/Makefile:951-952): once plainly for target/profiles/cli/cx, and
	// once with $(CX_PACKS_OFF) — which carries `-d cx_no_pack_sched` — for
	// target/profiles/embed/cx. `sched_set_manual_clock` is defined in
	// vcx/code/stdlib_sched_notd_cx_no_pack_sched.v, whose `_notd_` name is
	// exactly the rule that removes it under that flag, so an unguarded call
	// is `unknown function` at the embed compile. Same guard, same reason, as
	// the flag's two CLI parse sites (vcx/cmd/main.v, vcx/cmd/eval.v).
	$if !cx_no_pack_sched ? {
		code.sched_set_manual_clock(true)
	}
	code.register_conformance_test_modules(mut env.state.module_table)
	code.caps_set_all()
	prog := cx.parse_program(program) or {
		st.probe_fail('refusal probe ${what}: parse: ${err}')
		return
	}
	mut result := code.eval(prog.body, mut env) or {
		st.probe_fail('refusal probe ${what}: eval error (${err}) — expected the CXER0136 no-callable err VALUE')
		return
	}
	result = code.force_lazy_result(result, mut env)
	rendered := code.render_canonical(result)
	// #1058 T1.6 (RULED: 1058-T1.6-b) — the absent-pack refusal this probe
	// grades is a name-resolution miss, and it now carries a real code. The
	// probe reads the CODE rather than the old bare `user-undefined` string:
	// §4's profile-by-construction rule is "a ring-2 name refuses as an
	// undefined callable", and the code is what makes that machine-checkable.
	if !rendered.contains('cx-err:CXER0136') {
		st.probe_fail('refusal probe ${what}: expected the CXER0136 no-callable refusal, got ${rendered}')
		return
	}
	st.ran++
}

// probe_import_refusal — cx-private#1581: a platform-group module imported in
// an artifact with no platform code refuses AT THE IMPORT with CXER0213 naming
// the module (the [?lib] raises), never imports fine and leaves the first verb
// to refuse as an undefined callable.
fn probe_import_refusal(what string, program string, module_name string, mut st GateStats) {
	mut env := code.new_env()
	defer {
		env.close()
	}
	code.caps_set_all()
	prog := cx.parse_program(program) or {
		st.probe_fail('import refusal probe ${what}: parse: ${err}')
		return
	}
	if result := code.eval(prog.body, mut env) {
		r := code.render_canonical(code.force_lazy_result(result, mut env))
		if !(r.contains('cx-err:CXER0213') && r.contains(module_name)) {
			st.probe_fail('import refusal probe ${what}: expected the [?lib] to refuse CXER0213 naming ${module_name}, got ${r}')
			return
		}
	} else {
		if !(err.msg().contains('CXER0213') && err.msg().contains(module_name)) {
			st.probe_fail('import refusal probe ${what}: expected CXER0213 naming ${module_name}, got ${err.msg()}')
			return
		}
	}
	st.ran++
}

// probe_typed_refusal is probe_refusal's sibling for a module that IS in the
// artifact: the program must evaluate to an err VALUE carrying `want` (the
// module's own code), not throw and not answer. See dependent_module_probe.
fn probe_typed_refusal(what string, program string, want string, mut st GateStats) {
	mut env := code.new_env()
	defer {
		env.close() // #1597: the finished case leaves nothing reachable
	}
	// sched.md §3.3 loop-construction selector: the conformance harness runs the
	// DETERMINISTIC clock (RULED: 1358-b). Production defaults to :wall, so
	// without this every test-clock-advance case would answer CXER4970.
	// GUARDED for the EMBED profile. This same runner is compiled twice
	// (vcx/Makefile:951-952): once plainly for target/profiles/cli/cx, and
	// once with $(CX_PACKS_OFF) — which carries `-d cx_no_pack_sched` — for
	// target/profiles/embed/cx. `sched_set_manual_clock` is defined in
	// vcx/code/stdlib_sched_notd_cx_no_pack_sched.v, whose `_notd_` name is
	// exactly the rule that removes it under that flag, so an unguarded call
	// is `unknown function` at the embed compile. Same guard, same reason, as
	// the flag's two CLI parse sites (vcx/cmd/main.v, vcx/cmd/eval.v).
	$if !cx_no_pack_sched ? {
		code.sched_set_manual_clock(true)
	}
	code.register_conformance_test_modules(mut env.state.module_table)
	code.caps_set_all()
	prog := cx.parse_program(program) or {
		st.probe_fail('typed refusal probe ${what}: parse: ${err}')
		return
	}
	mut result := code.eval(prog.body, mut env) or {
		st.probe_fail('typed refusal probe ${what}: eval error (${err}) — expected the ${want} err VALUE')
		return
	}
	result = code.force_lazy_result(result, mut env)
	rendered := code.render_canonical(result)
	if !rendered.contains(want) {
		st.probe_fail('typed refusal probe ${what}: expected ${want}, got ${rendered}')
		return
	}
	st.ran++
}

struct RunResult {
	rc  int
	out string
	err string
	// hung: the hang watchdog fired and SIGKILLed the child. #1336 —
	// a hang must NEVER be able to coexist with an OK verdict, so every
	// caller records it as a failure in its own lane.
	hung bool
}

// A spawned case must never hang the gate: measured 2026-08-23, the
// supervise sup-012 case deadlocked in [?wait-for worker] under the cli
// profile and this runner sat in stdout_slurp for 3.5 HOURS inside the
// release-verify record run (the parallel make kept 'Waiting for
// unfinished jobs' with no output — indistinguishable from a slow suite).
// Case-internal liveness deadlines top out at 60 s (supervise.cxd waits 30 s
// for its events, cx-core-code#292); 120 s is pure pathology.
const case_hang_limit_s = 120

fn C.kill(pid int, sig int) int

// HangWatch carries the watchdog's two one-shot signals.
//
// #1336: the watchdog must NOT decide liveness by polling the bare pid.
// `C.kill(pid, 0)` asks about a NUMBER, and the moment `pr.wait()` reaps
// the child that number belongs to nobody — the kernel is free to hand it
// to an unrelated process, which the watchdog then SIGKILLs up to 120 s
// later. The gate spawns ~8000 short-lived children per run, so that is
// not exotic; and the victim need not belong to the gate at all, which is
// what made the defect self-concealing (it surfaces as an unexplained
// flake in some other lane, or in a concurrent gate on the same box).
//
// `reaped` is the COMPLETE liveness signal, not an optimization: before
// the reap the pid CANNOT be recycled (an unwaited child is a zombie
// holding its own pid), and the parent sends the instant `pr.wait()`
// returns. So the watchdog can only ever fire on a pid that is still its
// own child.
struct HangWatch {
	reaped chan bool // parent -> watchdog, sent once, immediately after wait()
	fired  chan bool // watchdog -> parent, sent BEFORE the kill
}

fn new_hang_watch() HangWatch {
	return HangWatch{
		reaped: chan bool{cap: 1}
		fired:  chan bool{cap: 1}
	}
}

// hang_watchdog kills the child if it outlives the limit, and exits the
// moment the parent reports the reap. The killed child's slurp/wait then
// return and the case FAILS LOUDLY — both with this stderr line in the log
// and, since #1336, as a recorded failure in the caller's lane.
fn hang_watchdog(pid int, label string, w HangWatch) {
	reaped := w.reaped
	for _ in 0 .. case_hang_limit_s {
		select {
			_ := <-reaped {
				return
			}
			1 * time.second {}
		}
	}
	// Publish BEFORE the kill: the kill is what unblocks the parent's
	// slurp/wait, so a fired watchdog is always visible to close().
	fired := true
	w.fired.try_push(fired)
	eprintln('PROFILE-GATE HANG: case process ${pid} (${label}) still running after ${case_hang_limit_s}s — killed (a case-internal liveness deadline tops out at 60s; this is a deadlock, not a slow case) [one-minute load ${fixtures.load_1m_str()}]')
	// #1473(c) — SAMPLE THE PROCESS BEFORE KILLING IT. The evidence for what a
	// 120-second hang actually is dies with the process: #973's reading (a GC
	// stop-the-world against a blocking syscall, or the loader lock) can be
	// confirmed or ruled out from a stack sample and from nothing else the
	// artifact carries. One second of sampling, on a process that is already
	// being abandoned, and it is best-effort: a box without `sample` says so
	// and the kill proceeds unchanged.
	sample_hung_process(pid, label)
	C.kill(pid, 9)
}

// sample_hung_process takes a one-second stack sample of a process that is
// about to be SIGKILLed for hanging, and prints it (#1473(c)).
//
// The whole difficulty of #1473 is that the evidence dies with the process: a
// case that "ran 120 s and was killed" is compatible with a deadlock in the
// case, a deadlock in the loader, and a GC stop-the-world against a blocking
// syscall (#973), and the log cannot tell them apart. A sample can.
//
// Best-effort by construction. `sample` is macOS's; a box without it prints
// one line saying so. It is bounded at one second and its own failure is never
// allowed to change what happens next — the kill follows either way.
fn sample_hung_process(pid int, label string) {
	if os.execute('command -v sample').exit_code != 0 {
		eprintln('PROFILE-GATE HANG: no `sample` on this box — no stack for pid ${pid} (#1473(c))')
		return
	}
	res := os.execute('sample ${pid} 1 -mayDie 2>&1')
	if res.exit_code != 0 {
		eprintln('PROFILE-GATE HANG: `sample ${pid}` exited ${res.exit_code} — no stack (#1473(c))')
		return
	}
	eprintln('PROFILE-GATE HANG SAMPLE for pid ${pid} (${label}) — #1473(c), read this before calling it a case defect:')
	eprintln(res.output)
}

// close tells the watchdog its child has been reaped and reports whether
// the watchdog fired first. MUST be called after `pr.wait()` has returned.
fn (w &HangWatch) close() bool {
	done := true
	w.reaped.try_push(done)
	mut fired := false
	w.fired.try_pop(mut fired)
	return fired
}

// run_bin_isolated_tmp runs the binary with TMPDIR pointed at a FRESH
// per-case dir: fixtures reach scratch space via [$io:temp-dir "name"], a
// FIXED name under the process temp root — without isolation the binary
// pass shares (and re-appends) the state the in-process pass already
// wrote (io-058 'abab'), and effectful cases pollute each other (R3.11
// wave-run finding). Environment is a full copy + override, never a
// replacement (the child still needs PATH/HOME).
fn run_bin_isolated_tmp(bin string, args []string, tmpdir string) RunResult {
	mut pr := os.new_process(bin)
	pr.set_args(args)
	mut env := map[string]string{}
	for k, v in os.environ() {
		env[k] = v
	}
	env['TMPDIR'] = tmpdir
	pr.set_environment(env)
	pr.set_redirect_stdio()
	pr.run()
	w := new_hang_watch()
	spawn hang_watchdog(pr.pid, '${bin} ${args.join(' ')}', w)
	os.fd_close(pr.stdio_fd[0])
	// #1473's ROOT — both pipes are drained AT ONCE. Draining stdout to EOF
	// and only then reading stderr deadlocks a child whose diagnostic fills
	// the 64 KB stderr buffer: the child blocks in write(), the parent blocks
	// in read(), and nothing moves until the 120 s watchdog fires. The stack
	// sample this runner now takes before that kill is what showed it —
	// `main__eval_and_print → builtin__eprintln → __write_nocancel`.
	out, errs := fixtures.slurp_both(pr.stdio_fd[1], pr.stdio_fd[2])
	pr.wait()
	close_case_pipes(pr)
	return RunResult{
		rc:   pr.code
		out:  out
		err:  errs
		hung: w.close()
	}
}

fn run_bin(bin string, args []string, stdin_data string) RunResult {
	mut pr := os.new_process(bin)
	pr.set_args(args)
	pr.set_redirect_stdio()
	pr.run()
	w := new_hang_watch()
	spawn hang_watchdog(pr.pid, '${bin} ${args.join(' ')}', w)
	if stdin_data != '' {
		pr.stdin_write(stdin_data)
	}
	os.fd_close(pr.stdio_fd[0])
	// the same concurrent drain as run_bin_isolated_tmp (#1473): this entry
	// spawns the same binaries with the same pipes and had the same deadlock.
	out, errs := fixtures.slurp_both(pr.stdio_fd[1], pr.stdio_fd[2])
	pr.wait()
	close_case_pipes(pr)
	return RunResult{
		rc:   pr.code
		out:  out
		err:  errs
		hung: w.close()
	}
}

// probe_binary asserts the profile binary's identity + refusal contract.
fn probe_binary(bin string, comp string, mut st GateStats) {
	v := run_bin(bin, ['-v'], '')
	if v.hung {
		st.probe_fail('binary ${bin}: `-v` HUNG — SIGKILLed after ${case_hang_limit_s}s (#1336)')
	} else if v.rc != 0 || !v.out.contains('profile  ${comp}') {
		st.probe_fail('binary ${bin}: `-v` must report "profile  ${comp}" (rc=${v.rc}):\n${v.out}')
	} else {
		st.ran++
	}
	for verb in ['store-serve', 'fabric-serve', 'store-health', 'store-rotate-kek', 'store-operator', 'shell'] {
		r := run_bin(bin, [verb], '')
		if r.hung {
			st.probe_fail('binary ${bin}: `cx ${verb}` HUNG — SIGKILLed after ${case_hang_limit_s}s (#1336)')
		} else if r.rc != 2 || !r.err.contains('not available in the ${comp} profile') {
			st.probe_fail('binary ${bin}: `cx ${verb}` must refuse BY NAME with rc=2 naming the ${comp} profile (rc=${r.rc}): ${r.err.trim_space()}')
		} else {
			st.ran++
		}
	}
	e := run_bin(bin, ['-e', '[+ 1 2]'], '')
	if e.hung {
		st.probe_fail('binary ${bin}: `-e [+ 1 2]` HUNG — SIGKILLed after ${case_hang_limit_s}s (#1336)')
	} else if e.rc != 0 || e.out.trim_space() != '3' {
		st.probe_fail('binary ${bin}: `-e [+ 1 2]` must print 3 (rc=${e.rc}, out=${e.out.trim_space()})')
	} else {
		st.ran++
	}
}

// timing_cases — the per-case timing line, OFF unless asked (#1590). The same
// posture as the fixtures grader's CX_FIXTURE_TIMING (#1515, RULED: INT-17): a
// diagnostic that turns itself on is one more line every reader of a run log
// has to explain away, so the default is pinned off and the reading is opt-in.
//
// Why it exists: on box-2's baseline union the unselected profile gate ran for
// 119 minutes and the log could say WHICH corpus file was under grade only from
// the case file left under TMPDIR — nothing said where inside a 5,802-case walk
// the time went. One line per case, both lanes' milliseconds side by side, is
// what a measurement is parsed out of.
const timing_cases = os.getenv('CX_PROFILE_GATE_TIMING') == '1'

// case_ms_text renders the timing line: `[profile-gate] case <label> proc-ms=<t>
// bin-ms=<t>`, the `ms=` family the grader's line belongs to. The bin lane's
// figure is `-` when no binary was given.
fn case_ms_text(label string, proc_ms i64, bin_ms i64, has_bin bool) string {
	bin := if has_bin { bin_ms.str() } else { '-' }
	return '[profile-gate] case ${label} proc-ms=${proc_ms} bin-ms=${bin}'
}

// grade_lanes runs one case through the two grading lanes.
fn grade_lanes(label string, c fixtures.FixtureCase, bin string, tmp string, mut st GateStats, advisory bool) {
	mut sw := time.new_stopwatch()
	grade_case(label, c, mut st, advisory)
	proc_ms := sw.elapsed().milliseconds()
	sw.restart()
	if bin != '' {
		grade_case_binary(label, c, bin, tmp, mut st, advisory)
	}
	if timing_cases {
		eprintln(case_ms_text(label, proc_ms, sw.elapsed().milliseconds(), bin != ''))
	}
}

// ── PROCESS SHARDING (#1590) ─────────────────────────────────────────────────
//
// The gate's cost is its corpus walk. On box-2's baseline union (2026-09-22) the
// unselected step ran 119 minutes, 113 of them inside connector.cxd, and the
// per-case timing above put every connector case at ~1.1 s in-process and
// ~0.9 s through the binary — a fixed per-case cost, paid case after case on
// ONE core while twenty-seven idled. The cases are independent (a fresh env
// each, a per-case verdict, a per-case scratch dir) and every number in the
// census is a sum, so the walk takes the shape the extraction gate's CLI lane
// has had since VC-32: K copies of this PROCESS, each owning every Kth
// gradeable case, and a parent that merges their slices back into walk order
// and prints the one verdict.
//
// PROCESSES, not threads — for the reason VC-32 records (#973: a bounded
// thread pool deadlocked vgc's stop-the-world) and for one that is this gate's
// own: the in-process lane sets GLOBAL evaluator state per case (`caps_set_*`,
// `set_program_argv`, the manual clock), which no two threads could share.
// Separate processes have separate globals, and each shard's TMPDIR is its own
// directory, so the fixed `[$io:temp-dir "name"]` paths the in-process lane
// writes never collide across shards (the same reasoning as the per-composition
// TMPDIR in vcx/Makefile's recipe, one level down).
//
// What is UNCHANGED: which cases are graded (every shard takes every skip
// decision itself, and the parent refuses a run whose shards disagree on the
// skipped count), how a case is graded, the RE-GRADE class (#1473, #1479 — it
// runs inside the shard that owns the case, as it ran inside the serial walk),
// and the output: the parent prints the same header, the same failure lines in
// the same order and the same census line, byte for byte, because every count
// is a sum and every failure carries its case's walk index. `--jobs=1`, or no
// flag, IS the serial walk — not one line of the grading path is behind the
// flag. The probes (refusal, dependent-module, binary) run in the parent, once,
// exactly where the serial walk ran them.

// ShardCtx decides ownership. `gidx` advances in EVERY process for every
// gradeable case — including the ones this shard will not grade — so a case's
// index is the same number in all K shards and in the parent.
struct ShardCtx {
mut:
	k    int = 1 // shard count; 1 is the serial walk
	i    int // this shard's index; -1 is the parent, which owns nothing
	gidx int
}

// grade is the one entry the corpus walk calls: it takes the index, grades
// the case if this process owns it, and stamps the failures it records.
fn (mut sh ShardCtx) grade(label string, c fixtures.FixtureCase, bin string, tmp string, mut st GateStats, advisory bool) {
	idx := sh.gidx
	sh.gidx++
	if sh.i < 0 || idx % sh.k != sh.i {
		return
	}
	st.cur_idx = idx
	grade_lanes(label, c, bin, tmp, mut st, advisory)
}

// granted_gate is the gate a case is graded at once ADVIS-1 (RULED: QUAL-1 (b))
// has been asked: an advisory status that came from a register row or the
// policy's suite default — the tiers the loader cannot see — is granted
// only to a case naming the open issue that tracks its red, and is graded
// enforced otherwise. One the case or its element conferred was already
// refused by the loader (refuse_suite).
fn granted_gate(c fixtures.FixtureCase, eff string) string {
	if c.gate == '' && eff == 'advisory' && !fixtures.is_issue_ref(c.issue) {
		return 'enforced'
	}
	return eff
}

// refuse_suite records a corpus file the shared loader refuses — an element
// gate= it cannot grade (D49a) or an advisory case naming no open issue
// (ADVIS-1, RULED: QUAL-1 (b)) — as ONE enforced failure, the verdict `cx
// corpus` and the fixture shards give the same file. Only the process that
// owns no case records it (the parent, or the serial walk), so K shards do
// not report one file K times; every process skips the file alike, so the
// case index stays the same number in all of them.
fn (sh ShardCtx) refuse_suite(label string, refusal string, mut st GateStats) {
	if sh.k > 1 && sh.i >= 0 {
		return
	}
	st.cur_label = label
	st.cur_suite = label
	st.cur_lane = 'load'
	st.record('${label}: REFUSED — ${refusal}', false)
}

// shard_root — the parent's per-run scratch root, a pure function of the pid
// so `remove_shard_root` (registered with at_exit, #1511) needs no bookkeeping:
// a shard, whose TMPDIR is a directory UNDER its parent's root, computes a path
// that does not exist and removes nothing.
fn shard_root() string {
	return os.join_path(os.temp_dir(), 'cx_profile_gate_shards-${os.getpid()}')
}

fn remove_shard_root() {
	os.rmdir_all(shard_root()) or {}
}

fn shard_fatal(comp string, msg string) {
	eprintln('profile_gate[${comp}]: FATAL — ${msg}')
	exit(1)
}

// write_shard_report — a shard's slice: one census row, then one row per
// recorded failure and per advisory. Label and message travel base64, since a
// mismatch message is multi-line and quotes the case's own output.
fn write_shard_report(path string, st GateStats) {
	mut b := []string{cap: st.failures.len + st.advisory.len + 1}
	b << 'C\t${st.ran}\t${st.skipped}\t${st.bin_ran}\t${st.bin_inexpressible}\t${st.bin_data_fallback}'
	for f in st.failures {
		b << 'F\t${f.idx}\t${f.seq}\t${f.lane}\t${f.suite}\t${f.level}\t${base64.encode(f.label.bytes())}\t${base64.encode(f.msg.bytes())}'
	}
	for f in st.advisory {
		b << 'A\t${f.idx}\t${f.seq}\t${f.lane}\t${f.suite}\t${f.level}\t${base64.encode(f.label.bytes())}\t${base64.encode(f.msg.bytes())}'
	}
	os.write_file(path, b.join('\n') + '\n') or {
		eprintln('profile_gate: cannot write the shard report ${path}: ${err}')
		exit(1)
	}
}

// spawn_shards starts K copies of this binary, each with the caller's own
// arguments plus `--shard=i/K --report=PATH`, its stdio INHERITED (the parent
// is single-threaded over K children and reads no pipe — #973 again) and its
// TMPDIR a private directory under the parent's root.
fn spawn_shards(jobs int, fwd_args []string) ([]&os.Process, []string) {
	self := os.executable()
	root := shard_root()
	os.mkdir_all(root) or { panic('profile_gate: cannot mkdir ${root}: ${err}') }
	mut procs := []&os.Process{cap: jobs}
	mut reports := []string{cap: jobs}
	for i in 0 .. jobs {
		rep := os.join_path(root, 'shard-${i}.report')
		tmp := os.join_path(root, 'shard-${i}.tmp')
		os.mkdir_all(tmp) or { panic('profile_gate: cannot mkdir ${tmp}: ${err}') }
		mut args := fwd_args.clone()
		args << '--shard=${i}/${jobs}'
		args << '--report=${rep}'
		mut p := os.new_process(self)
		p.set_args(args)
		mut env := map[string]string{}
		for k, v in os.environ() {
			env[k] = v
		}
		env['TMPDIR'] = tmp
		p.set_environment(env)
		p.run()
		procs << p
		reports << rep
	}
	return procs, reports
}

// merge_shards waits for every shard and folds their slices into `st` — the
// parent's own stats, which after its ownerless walk hold the skipped count and
// nothing else. A shard that exits non-zero is a red verdict on its own (its
// failure text is already on stderr); a slice that is missing, malformed, or
// disagrees with the parent on what was skipped is fatal rather than
// tolerated, because each of those is a way for a gate to look green while
// grading less than it claims.
fn merge_shards(mut st GateStats, mut procs []&os.Process, reports []string, comp string, jobs int) {
	mut failed := 0
	for i, mut p in procs {
		p.wait()
		if p.code != 0 {
			eprintln('profile_gate[${comp}]: shard ${i}/${jobs} exited ${p.code}')
			failed++
		}
	}
	if failed > 0 {
		eprintln('profile_gate[${comp}]: ${failed} of ${jobs} shard(s) FAILED — verdict is red (see the shard output above)')
		exit(1)
	}
	mut rows := []Failure{}
	mut adv := []Failure{}
	for i, rep in reports {
		body := os.read_file(rep) or {
			shard_fatal(comp, 'shard ${i}/${jobs} left no report at ${rep}')
			return
		}
		mut saw_census := false
		for ln in body.split('\n') {
			if ln == '' {
				continue
			}
			f := ln.split('\t')
			match f[0] {
				'C' {
					if f.len != 6 {
						shard_fatal(comp, 'malformed census row in ${rep}: ${ln}')
					}
					if f[2].int() != st.skipped {
						shard_fatal(comp, 'shard ${i}/${jobs} skipped ${f[2]} cases where the parent skipped ${st.skipped} — the shards did not walk the same corpus')
					}
					st.ran += f[1].int()
					st.bin_ran += f[3].int()
					st.bin_inexpressible += f[4].int()
					st.bin_data_fallback += f[5].int()
					saw_census = true
				}
				'F', 'A' {
					if f.len != 8 {
						shard_fatal(comp, 'malformed failure row in ${rep}: ${ln}')
					}
					row := Failure{
						idx:   f[1].int()
						seq:   f[2].int()
						lane:  f[3]
						suite: f[4]
						level: f[5]
						label: base64.decode_str(f[6])
						msg:   base64.decode_str(f[7])
					}
					if row.idx < 0 || row.idx % jobs != i {
						shard_fatal(comp, 'shard ${i}/${jobs} reported a failure for case index ${row.idx}, which it does not own')
					}
					if f[0] == 'F' {
						rows << row
					} else {
						adv << row
					}
				}
				else {
					shard_fatal(comp, 'malformed row in ${rep}: ${ln}')
				}
			}
		}
		if !saw_census {
			shard_fatal(comp, 'shard ${i}/${jobs} report ${rep} carries no census row')
		}
	}
	rows.sort_with_compare(fn (a &Failure, b &Failure) int {
		if a.idx != b.idx {
			return a.idx - b.idx
		}
		return a.seq - b.seq
	})
	adv.sort_with_compare(fn (a &Failure, b &Failure) int {
		if a.idx != b.idx {
			return a.idx - b.idx
		}
		return a.seq - b.seq
	})
	st.failures << rows
	st.advisory << adv
}

// gap-264 (cx-private#1818 §45, RULED: GAPS-1) for this runner too: the
// in-process lane evaluates on a thread with cx's evaluation stack
// (code.cx_eval_stack_bytes, 256 MiB, spelled as the literal spawn_stack
// takes), as `cx` itself and the code.cxd grader (code_eval_fixtures_test.v)
// do. On the main thread's 8 MiB a -O0 build (~63 KB a level) refuses
// program-gap-264-recursion-depth's 1000 frames at call depth ~170 — and
// whether it does depends on how much of that stack the environment block
// takes: green in a shell, red on the post-merge loop (d089a5332's tick,
// four code.cxd cases CXER0272), reproduced locally with a 24 KB variable.
// One worker thread, waited on: the gate stays single-threaded in what it
// evaluates (the shards are still processes, #1590).
fn main() {
	t := spawn gate_main_on_eval_stack()
	t.wait()
}

@[spawn_stack: 268435456]
fn gate_main_on_eval_stack() {
	gate_main()
}

fn gate_main() {
	comp := composition()
	if comp == 'custom' {
		eprintln('profile_gate: compiled at a custom pack composition (${excluded_packs()}) — the gate runs at exactly the cli (no exclusions) and embed (all nine) compositions')
		exit(2)
	}
	// #1511's rule for every runner: nothing left under os.temp_dir() on ANY
	// exit path — at_exit, not defer, because the fatal paths below `exit()`.
	at_exit(remove_shard_root) or {
		eprintln('profile_gate: cannot register scratch cleanup: ${err}')
		exit(2)
	}
	mut bin := ''
	mut sel_files := []string{}
	mut jobs := 1
	mut shard_i := 0
	mut shard_k := 1
	mut report := ''
	mut fwd_args := []string{}
	for a in os.args[1..] {
		if a.starts_with('--bin=') {
			// Absolute: a case with [file …] inputs runs its spawned binary
			// from a scratch directory (gap-129), where the Makefile's
			// relative `target/profiles/<p>/cx` names nothing (the
			// io-file-fixture-001/002[bin] reds, `No such file or directory`).
			bin = os.abs_path(a[6..])
		}
		// #1560 (RULED: VCOST-1): the SELECTION. `--files=a.cxd b.cxd` grades
		// only the named corpus files; absent, the gate is exactly what it was
		// and grades everything. The unselected target and the union are
		// therefore untouched by construction — a selected run is an ADDITIONAL
		// entry point, never a narrowing of the one the merge gate uses.
		if a.starts_with('--files=') {
			for f in a[8..].split(' ') {
				t := f.trim_space()
				if t != '' {
					sel_files << os.base(t)
				}
			}
		}
		// #1590: `--jobs=K` is the parent of K shards (1 = the serial walk);
		// `--shard=I/K --report=PATH` is what the parent hands each shard. The
		// shard flags are internal — a caller passes `--jobs`.
		if a.starts_with('--jobs=') {
			jobs = a.all_after('=').int()
			if jobs < 1 {
				eprintln('profile_gate: --jobs expects a positive count, got ${a.all_after('=')}')
				exit(2)
			}
			continue // never forwarded: a shard that saw it would spawn shards
		}
		if a.starts_with('--shard=') {
			spec := a.all_after('=').split('/')
			if spec.len != 2 {
				eprintln('profile_gate: --shard expects I/K')
				exit(2)
			}
			shard_i = spec[0].int()
			shard_k = spec[1].int()
			if shard_k < 1 || shard_i < 0 || shard_i >= shard_k {
				eprintln('profile_gate: bad --shard=${a.all_after('=')}')
				exit(2)
			}
		}
		if a.starts_with('--report=') {
			report = a.all_after('=')
		}
		fwd_args << a
	}
	if shard_k > 1 && jobs > 1 {
		eprintln('profile_gate: --shard and --jobs are exclusive')
		exit(2)
	}
	if shard_k > 1 && report == '' {
		eprintln('profile_gate: a shard needs --report=PATH')
		exit(2)
	}
	// Printed on every run, selected or not, so a log says what was graded
	// rather than leaving it to be inferred from the census (#1513's lesson,
	// one gate over). `ALL` is the unselected run. A shard prints no header:
	// the parent speaks for the run.
	if shard_k <= 1 {
		println('PROFILE-GATE-FILES=' + if sel_files.len == 0 { 'ALL' } else { sel_files.join(' ') })
		println('PROFILE-GATE-PROFILES=' + composition())
		println('PROFILE-GATE-JOBS=${jobs}')
	}
	bin_tmp := os.join_path(os.temp_dir(), 'cx_profile_gate_bin_${os.getpid()}')
	if bin != '' {
		os.mkdir_all(bin_tmp) or { panic('mkdir ${bin_tmp}: ${err}') }
	}
	defer {
		os.rmdir_all(bin_tmp) or {}
	}
	conf_dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', '..', '..', 'conformance'))
	off := excluded_packs()
	mut excluded_suites := map[string]bool{}
	for p in off {
		if s := pack_suite[p] {
			excluded_suites[s] = true
		}
	}
	mut st := GateStats{}
	// #1590: the shard context. Serial: k=1, owns everything. A shard: owns
	// every Kth case. The parent: owns nothing — it walks the corpus only to
	// take the same skip decisions its shards take (the count is checked at
	// the merge) — and its shards are already running while it walks.
	mut sh := ShardCtx{
		k: shard_k
		i: shard_i
	}
	mut shard_procs := []&os.Process{}
	mut shard_reports := []string{}
	if jobs > 1 {
		sh = ShardCtx{
			k: jobs
			i: -1
		}
		shard_procs, shard_reports = spawn_shards(jobs, fwd_args)
	}

	// ── EVAL lane: code.cxd (eval-ring) + stdlib ring≤1 ─────────────────────
	if sel_files.len == 0 || 'code.cxd' in sel_files {
	code_suite := fixtures.load_suite(os.join_path(conf_dir, 'code.cxd'))
	code_refusal := code_suite.gate_refusal()
	if code_refusal != '' {
		sh.refuse_suite('code.cxd', code_refusal, mut st)
	}
	cmodule_gate, csuite_default := load_gate_policy(conf_dir, 'code')
	code_cases := if code_refusal == '' { code_suite.cases } else { []fixtures.FixtureCase{} }
	for c in code_cases {
		// eval-lane membership: per-case eval-ring > ring > suite eval-ring
		// > suite ring (fixtures.cxs; the svc family evals at ring 2 while
		// its doc lane stays ring 0).
		er := code_suite.case_eval_ring(c)
		if er == '' || er.int() > 1 {
			st.skipped++
			continue
		}
		if needs_excluded_pack(c, off) {
			st.skipped++
			continue
		}
		// per-case gate= > per-module row > suite default > enforced (R3.12:
		// the module tier was loaded then DISCARDED — a future [module] row
		// under the code suite is honored now, mirroring the stdlib lane).
		mut eff := if c.gate != '' { c.gate } else { cmodule_gate['code'] }
		if eff == '' {
			eff = csuite_default
		}
		if eff == '' {
			eff = 'enforced'
		}
		eff = granted_gate(c, eff)
		if eff == 'skip' || eff == 'pending' {
			st.skipped++
			continue
		}
		label := 'code.cxd/${c.name.all_before(' ')}'
		sh.grade(label, c, bin, bin_tmp, mut st, eff == 'advisory')
	}
	// #1427-c: the DIRECTORY is the suite's ring — `stdlib/` is Ring 1 and
	// `platform/` is Ring 2 — and the tags still decide a case. So this lane
	// walks both (plus the `x` tier and the XAP suites, which the ring split
	// does not govern and which keep stating their ring on the header), and
	// a suite or case that states nothing inherits the directory's ring
	// rather than falling out of every lane. `ring-tag-gate` is what refuses
	// a header that disagrees with the directory it sits in, so the two
	// readings can never diverge silently.
	}

	module_gate, suite_default := load_gate_policy(conf_dir, 'stdlib')
	for sub in ['stdlib', 'platform', 'x', 'xap'] {
		sdir := os.join_path(conf_dir, sub)
		dir_ring := match sub {
			'stdlib' { '1' }
			'platform' { '2' }
			else { '' }
		}
		mut sfiles := os.ls(sdir) or { continue }
		sfiles.sort()
		for fname in sfiles {
			if !fname.ends_with('.cxd') {
				continue
			}
			base := fname.all_before('.cxd')
			if sel_files.len > 0 && fname !in sel_files {
				continue
			}
			if excluded_suites[base] {
				st.skipped++
				continue
			}
			suite := fixtures.load_suite(os.join_path(sdir, fname))
			suite_refusal := suite.gate_refusal()
			if suite_refusal != '' {
				sh.refuse_suite(fname, suite_refusal, mut st)
				continue
			}
			for c in suite.cases {
				mut ring := suite.case_eval_ring(c)
				if ring == '' {
					ring = dir_ring
				}
				if ring == '' || ring.int() > 1 {
					st.skipped++
					continue
				}
				if needs_excluded_pack(c, off) {
					st.skipped++
					continue
				}
				mut eff := if c.gate != '' { c.gate } else { module_gate[base] }
				if eff == '' {
					eff = suite_default
				}
				if eff == '' {
					eff = 'enforced'
				}
				eff = granted_gate(c, eff)
				if eff == 'skip' || eff == 'pending' {
					st.skipped++
					continue
				}
				label := '${fname}/${c.name.all_before(' ')}'
				sh.grade(label, c, bin, bin_tmp, mut st, eff == 'advisory')
			}
		}
	}

	// #1590: a shard's job ends with its slice — the probes, the failure list
	// and the census are the parent's, once, as the serial walk had them.
	if shard_k > 1 {
		write_shard_report(report, st)
		return
	}
	if jobs > 1 {
		merge_shards(mut st, mut shard_procs, shard_reports, comp, jobs)
	}

	// ── refusal probes ───────────────────────────────────────────────────────
	probe_import_refusal('ring-2 store', ring2_probe, 'cx-platform/store', mut st)
	// A packed-out module's [?lib] refuses AT THE IMPORT with CXER0213 naming
	// the module and the pack (gaps2 74ad8f54, code.BuildComposition: the
	// build says what it does not contain). Before that the import passed and
	// the first verb refused as an undefined callable (CXER0136), which is
	// what this loop used to grade. time is the exception: its module is
	// composed into every profile and only the clock reads are packed out
	// (RULED: TIMEP-1), so its probe is still the call-time refusal.
	for p in off {
		if prog := pack_probe[p] {
			if p == 'time' {
				probe_refusal('pack ${p}', prog, mut st)
			} else {
				probe_import_refusal('pack ${p}', prog, 'cx-stdlib/${p}', mut st)
			}
		}
	}
	for p in off {
		if pr := dependent_module_probe[p] {
			probe_typed_refusal('module depending on pack ${p}', pr[0], pr[1], mut st)
		}
	}

	// ── binary probes ────────────────────────────────────────────────────────
	if bin != '' {
		probe_binary(bin, comp, mut st)
	}
	// the platform tag's table (RULED: PNAT-1), both lanes.
	probe_platform_tag(bin, comp, off, mut st)

	// The #1054 / #951 serial re-grade class was RETIRED with #1228: the
	// defect it re-graded (a monitor [?receive] ignoring deadline=) is fixed,
	// and six full gates since re-graded nothing. Every failure is reported
	// once and stays red.

	if st.advisory.len > 0 {
		println('profile_gate[${comp}]: ${st.advisory.len} advisory failure(s) — frontier modules, reported not blocking')
	}
	if st.failures.len > 0 {
		eprintln('profile_gate[${comp}]: ${st.failures.len} FAILURE(S) of ${st.ran} graded (${st.skipped} skipped):')
		for f in st.failures {
			eprintln('  ${f.msg}')
		}
		exit(1)
	}
	mut bin_note := ''
	if bin != '' {
		bin_note = '; BINARY lane: ${st.bin_ran} graded through ${bin}, ${st.bin_inexpressible} binary-inexpressible (test-registry modules / strict-mode — in-process-only), ${st.bin_data_fallback} §1.3 data-fallback answers (R3.11)'
	}
	println('profile_gate[${comp}] OK — ${st.ran} graded, ${st.skipped} skipped (ring>1 / excluded-pack suites / gate-skipped), packs off: ${off}${bin_note}')
}

// ── the platform tag (RULED: PNAT-1; cx-private #1737's remainder) ──────────
//
// fixtures.cxs declares ONE tag word in `packs=` that is not a local-effect
// pack: `platform`, the natives only the platform build composes (the store's
// capability guard, the audit and session registrations, the backends a
// platform module's pure-CX surface calls into). No profile this gate
// grades composes them — the runner does not import the platform module, and
// the cli and embed binaries are built without `-d cx_platform` — so a case
// declaring the word is SKIPPED BY THAT NAME in both lanes, never graded to
// an E_NO_CALLABLE that would be the profile working. The table below is the
// gate's own fixture for it: every case must be skipped by name in-process,
// and the profile binary's `cx corpus` must answer `SKIP <id>` naming the tag
// for every case and exit 0.
const platform_tag = 'platform'

const platform_tag_corpus = os.join_path(os.dir(@FILE), 'testdata', 'platform_tag.cxd')

fn probe_platform_tag(bin string, comp string, off []string, mut st GateStats) {
	suite := fixtures.load_suite(platform_tag_corpus)
	if suite.cases.len == 0 {
		st.probe_fail('platform tag: ${platform_tag_corpus} carries no case')
		return
	}
	mut ids := []string{}
	for c in suite.cases {
		id := c.name.all_before(' ')
		ids << id
		if platform_tag !in c.packs {
			st.probe_fail('platform tag: ${id} must declare packs=${platform_tag} (the table holds only tagged cases)')
		} else if !needs_excluded_pack(c, off) {
			st.probe_fail('platform tag (in-process, ${comp}): ${id} declares packs=${platform_tag} and would be GRADED — this runner composes no platform natives, so the case is skipped by that name (RULED: PNAT-1)')
		} else {
			st.ran++
		}
	}
	if bin == '' {
		return
	}
	r := run_bin(bin, ['corpus', platform_tag_corpus], '')
	if r.hung {
		st.probe_fail('platform tag: `${bin} corpus ${platform_tag_corpus}` HUNG — SIGKILLed after ${case_hang_limit_s}s (#1336)')
		return
	}
	mut missing := []string{}
	for id in ids {
		mut skipped := false
		for line in r.out.split_into_lines() {
			if line.starts_with('SKIP ${id} (') && line.contains(platform_tag) {
				skipped = true
				break
			}
		}
		if !skipped {
			missing << id
		}
	}
	if r.rc != 0 || missing.len > 0 {
		st.probe_fail('platform tag: the ${comp} binary must skip every packs=${platform_tag} case BY NAME and exit 0 (RULED: PNAT-1); rc=${r.rc}, not skipped by the tag: ${missing}\n${r.out}${r.err}')
	} else {
		st.ran++
	}
}

// close_case_pipes closes the read ends of a case binary's stdout and stderr
// once both are drained. Left open they stayed in this process for the rest of
// the walk, two per binary case — and every later child inherits them: a shard
// reached process-122 holding ~650 pipe fds, and that case's `$limits` child
// (nofile 211) is a /bin/sh that aborts with descriptors open above its soft
// limit, so its stage read '' in both lanes. Which shard crossed the line moved
// with the walk index, so adding cases anywhere ahead of it turned it red.
fn close_case_pipes(pr &os.Process) {
	os.fd_close(pr.stdio_fd[1])
	os.fd_close(pr.stdio_fd[2])
}
