module cli

import os
import cx

// tooling_verbs.v — the fmt / lint / code-tree verbs (RULED: CR-7, CR-9).
//
// CR-7 (owner, 2026-08-30) put these three in the DATA profile's verb set.
// They are pure functions of their input — no evaluator, no capability
// machinery, no I/O beyond reading the one FILE argument — so
// cannot-execute (partition §4) is untouched by mounting them.
//
// They live HERE, in the shared Ring-0 CLI layer, for the same reason
// canonical/hash/eq/diff/validate do: ONE implementation, dispatched by both
// the monolith (vcx/cmd/) and the data-profile binary (vcx/cmd_data/), so the
// two artifacts cannot drift. The I2 extraction gate compares them
// byte-for-byte.
//
// CR-9 is what made `fmt` possible here: the verb is backed by
// `cx.fmt_source` (the program-faithful, fail-closed formatter of
// #118/#391/#967/#980), which used to sit in Ring 1. A data profile that
// formatted through the data-only `cx_text_fmt` instead would have produced
// different bytes on 133 of 256 real CX sources — and would have rewritten
// program surface, the #118 data-loss shape, inside the artifact pitched at
// untrusted input.
//
// NOT here, deliberately: `fmt --migrate-predicates` and `--collapse-lets`.
// Those sweeps call code.migrate_predicates* / code.collapse_nested_lets*,
// which are genuinely Ring-1 surface. The monolith keeps them; the data
// profile refuses the FLAGS by name (see vcx/cmd_data/main.v).

// run_fmt implements the plain `cx fmt [FILE]` — the lossless canonical
// formatter. The monolith calls this AFTER its two migration-sweep flags
// have had their chance at the argv, so the two binaries agree on every
// argv that reaches here.
//
// cx.fmt_source is program-faithful + fail-closed: it never rewrites a
// program file through the data emitter (#118 — data loss on save). It
// returns UNTERMINATED text as a total contract (#980); the `println` below
// is the caller-supplied terminator that contract refers to.
// RULED: 1384-a / 1391-a — A FAIL-CLOSED ANSWER IS NOW SAID OUT LOUD.
//
// `cx fmt` had ONE exit and it said nothing either way: a formatted file and
// a file the formatter refused both printed text at exit 0. #1391 measured
// what that costs — 36% of the tracked corpus came back unchanged with no
// diagnostic, and the census read as stubborn legacy files rather than as one
// hole — and #1384 is the same silence over a tree the formatter CHANGED.
//
// The text contract is unchanged: the source is still printed verbatim on a
// refusal, so a pipeline that formats a file it cannot format still gets the
// file rather than an empty one. What changes is that the refusal reaches
// stderr as ONE line carrying its registered code, and the exit status is 1.
pub fn run_fmt(args []string) {
	// RULED: 1451-b (cx-core-data#43) — `--data` declares the file a DATA
	// document: the data emitter's canonical form, under the §1 tree guard and
	// the comment carry; without it the program lane stays the default.
	data_mode := '--data' in args
	rest := args.filter(it != '--data')
	src := read_one_input(rest, 'fmt')
	outcome := if data_mode {
		cx.fmt_data_source_outcome(src) or { eprintln('cx fmt: ${err}'); exit(1) }
	} else {
		cx.fmt_source_outcome(src) or { eprintln('cx fmt: ${err}'); exit(1) }
	}
	println(outcome.text)
	if refusal := outcome.refusal {
		eprintln(refusal.message)
		exit(1)
	}
}

// LintModuleSource answers the source of the module a `[?lib]` resolver names,
// for CX-L011's member check (RULED: LINTB-1): the resolver string exactly as
// the directive spells it and the directory a relative path resolves against.
// `none` leaves that import unresolved (CX-L011 then reads every local of its
// namespace). The data-only cx resolves file paths alone; a binary that
// carries the bundled modules passes a source that answers them too.
pub type LintModuleSource = fn (resolver string, base_dir string) ?string

// lint_file_module_source resolves a FILE-PATH resolver (`./`, `../`, `/`) the
// way the module loader reads one — absolute as written, else joined to the
// importing file's directory — and answers `none` for every other shape.
pub fn lint_file_module_source(resolver string, base_dir string) ?string {
	if !(resolver.starts_with('./') || resolver.starts_with('../') || resolver.starts_with('/')) {
		return none
	}
	full := if resolver.starts_with('/') || base_dir == '' {
		resolver
	} else {
		os.join_path(base_dir, resolver)
	}
	if !os.is_file(full) {
		return none
	}
	return os.read_file(full) or { return none }
}

// run_lint implements `cx lint [--format=text|json|summary]
// [--fail-on=info|warn|error|none] [--disable=ID1,ID2] [--only=ID]
// [--config=path] [--no-config] FILE` per internal design record. When
// --config is omitted and --no-config is not set, the CLI walks up from
// FILE's directory (or cwd for stdin) looking for the nearest `.cxlint.cx`
// and merges its disable list and severity overrides into the active
// LintOptions. `[?lib]` modules resolve from file paths only; see
// `run_lint_with`.
pub fn run_lint(args []string) {
	run_lint_with(args, lint_file_module_source)
}

// run_lint_with is `cx lint` with the caller's module source for CX-L011.
pub fn run_lint_with(args []string, module_source LintModuleSource) {
	mut format := 'text'
	mut fail_on := 'error'
	mut disabled := []string{}
	mut only := ''
	mut config_path := ''
	mut no_config := false
	mut files := []string{}
	for arg in args {
		if arg.starts_with('--format=') {
			format = arg[9..]
		} else if arg.starts_with('--fail-on=') {
			fail_on = arg[10..]
		} else if arg.starts_with('--disable=') {
			disabled = arg[10..].split(',')
		} else if arg.starts_with('--only=') {
			only = arg[7..]
		} else if arg.starts_with('--config=') {
			config_path = arg[9..]
		} else if arg == '--no-config' {
			no_config = true
		} else if arg.starts_with('--') {
			eprintln('cx lint: unknown flag ${arg}')
			eprintln('Usage: cx lint [--format=text|json|summary] [--fail-on=info|warn|error|none]')
			eprintln(' [--disable=ID1,ID2] [--only=ID]')
			eprintln(' [--config=path | --no-config] FILE')
			exit(2)
		} else {
			files << arg
		}
	}
	if files.len > 1 {
		eprintln('Usage: cx lint [opts] [FILE]')
		eprintln('Reads from FILE if given, otherwise stdin.')
		exit(2)
	}
	src := if files.len == 1 && files[0] != '-' {
		os.read_file(files[0]) or { eprintln('cx lint: ${err}'); exit(2) }
	} else {
		os.get_raw_lines_joined()
	}

	// Discover and apply .cxlint.cx config (D7 second mechanism).
	mut cfg := cx.LintConfig{}
	if !no_config {
		cfg_text := if config_path != '' {
			os.read_file(config_path) or { eprintln('cx lint: ${err}'); exit(2) }
		} else if files.len == 1 && files[0] != '-' {
			discover_cxlint_config(os.dir(files[0]))
		} else {
			discover_cxlint_config(os.getwd())
		}
		cfg = cx.load_lint_config_from(cfg_text) or {
			eprintln('cx lint: invalid .cxlint.cx: ${err}')
			exit(2)
		}
	}
	// P17's Ring-1 half — resolve the module's schema scope HERE and hand
	// the BYTES to the Ring-0 lint core, which does no I/O of its own.
	// A path that does not resolve is deliberately NOT a lint failure:
	// CX-L009 degrades to an info-level "unresolvable — exhaustiveness
	// not checked" on the affected `[of]` sites, so an editor or CI
	// linting a checkout without the schema at hand still runs, and says
	// plainly what it could not check.
	base_dir := if files.len == 1 && files[0] != '-' {
		os.dir(files[0])
	} else {
		os.getwd()
	}
	refs := cx.scan_program_schema_refs(src)
	mut lint_schemas := []cx.LintSchema{}
	for p in refs.paths {
		full := if os.is_abs_path(p) { p } else { os.join_path(base_dir, p) }
		text := os.read_file(full) or { continue }
		lint_schemas << cx.LintSchema{ origin: p, text: text }
	}
	for t in refs.inline {
		lint_schemas << cx.LintSchema{ origin: '[?cx schema-inline]', text: t }
	}
	// CX-L011's half of the same lane (RULED: LINTB-1): each `[?lib]` the
	// program declares is resolved HERE, through the caller's module source,
	// and its bytes handed down; one that does not resolve stays unresolved
	// and the core says so in the finding, never fails the lint.
	mut lint_modules := []cx.LintModule{}
	for r in cx.scan_program_lib_resolvers(src) {
		text := module_source(r, base_dir) or { continue }
		lint_modules << cx.LintModule{ resolver: r, text: text }
	}
	base_opts := cx.LintOptions{ disabled: disabled, only: only, schemas: lint_schemas, modules: lint_modules }
	opts := cx.merge_config_into_options(cfg, base_opts)
	mut findings := cx.cx_text_lint(src, opts) or { eprintln('cx lint: ${err}'); exit(2) }
	if cfg.severity_override.len > 0 {
		findings = cx.apply_severity_overrides(findings, cfg.severity_override)
	}

	out := match format {
		'text' { cx.lint_render_text(findings) }
		'json' { cx.lint_render_json(findings) }
		'summary' { cx.lint_render_summary(findings) }
		else {
			eprintln('cx lint: unknown --format=${format} (use text|json|summary)')
			exit(2)
		}
	}
	if out.len > 0 {
		println(out)
	}

	threshold := match fail_on {
		'info' { cx.Severity.info }
		'warn' { cx.Severity.warn }
		'error' { cx.Severity.error_severity }
		'none' { exit(0) }
		else {
			eprintln('cx lint: unknown --fail-on=${fail_on} (use info|warn|error|none)')
			exit(2)
		}
	}
	exit(if cx.findings_at_or_above_threshold(findings, threshold) { 1 } else { 0 })
}

// discover_cxlint_config walks up from `start_dir` looking for the
// nearest `.cxlint.cx`. Returns its contents on first match, or an
// empty string when no config exists between start_dir and the
// filesystem root. Following common conventions ('.gitignore'-style
// search), the walk stops at root or when the path no longer
// changes.
fn discover_cxlint_config(start_dir string) string {
	mut dir := start_dir
	for dir.len > 0 {
		path := os.join_path(dir, '.cxlint.cx')
		if os.exists(path) && !os.is_dir(path) {
			content := os.read_file(path) or { return '' }
			return content
		}
		parent := os.dir(dir)
		if parent == dir { break }
		dir = parent
	}
	return ''
}

// run_code_tree — `cx code-tree [FILE | -]` — Phase 2.11 surface for
// the Tree View JSON emitter. Reads source from FILE
// (or stdin when FILE is `-` or absent), prints JSON to stdout. The
// C ABI export `cx_code_tree` wraps the same V entry point — which
// libcx-core has always exported, while the sibling data CLI refused the
// verb (the artifact-internal asymmetry CR-7 closes).
pub fn run_code_tree(args []string) {
	mut input := ''
	if args.len > 0 && args[0] != '-' {
		input = os.read_file(args[0]) or {
			eprintln('cx code-tree: read ${args[0]}: ${err}')
			exit(1)
		}
	} else {
		input = os.get_raw_lines_joined()
	}
	out := cx.code_tree(input) or {
		eprintln('cx code-tree: ${err.msg()}')
		exit(1)
	}
	print(out)
}
