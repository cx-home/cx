// grading/document.v — the ONE copy of the DOCUMENT-lane grading core, in the
// module both shipped binaries link (#1631, RULED: RS-16; D56a).
//
// ── Why this file exists ────────────────────────────────────────────────────
//
// RS-16 gave the `cx` binary a verb that grades a corpus file with the SAME
// core the in-tree graders use, and moved the program-eval loop out of
// `vcx/tests/` into cx's `vcx/corpus` to do it. It stopped at the program lane:
// a DOCUMENT suite — every case `[in-cx …]` / `[in-xml …]` / … parsed and
// judged on out-ast / out-cx / out-canonical / out-hash / out-hash-eq, with no
// `[in-code …]` — was refused by name. That was honest, and it left the data
// format's own repository (28 of its 32 corpus files were document suites)
// with no gate for what it ships (#1631). So the document runner's core moved
// the same way, one directory out of the test tree, and `cx corpus` reached it.
//
// D56a (RULED, #1591; #1624) moved it once more, unchanged, from cx's
// `vcx/corpus/document` into THIS repository's `grading` module, beside the
// diff / lint / fmt / streaming-write cores and the verb's data half
// (verb.v): the data cx is built from this repository and cannot import cx's
// code, so the cores a data corpus file needs live where the data cx is
// built, and cx's `cx corpus` imports them from the pin.
//
// NOTHING about grading changed in either move. `parse_suite`, `run_test` and
// every helper below are `vcx/tests/runners/conformance/conformance_run.v`'s,
// carried verbatim; that file keeps its suite list, its `main` and the #1026
// refusal of an all-program suite, and grades through THIS module. The one
// seam is `Options.probe_exe`: the cmp-005 gauge re-executes a binary with
// `--bounded-memory-probe` (#1364), which the runner passes as itself.
//
// WHY NOT cx's `corpus` module: `corpus` imports `code` (the evaluator), and
// the document runner is compiled with `v run` once per suite by
// `make -C vcx conform` — linking the engine to share a core that never
// evaluates would pay the whole engine's compile ~25 times per lane (the same
// reason recorded at `out_err` below). This module imports `cx` and
// `fixtures` only, as the runner always did.
//
// WHAT IT DOES NOT GRADE. The `cx diff` / `cx lint` / `cx fmt` / streaming-
// writer / Arrow suites have runners of their own, whose sections this core
// never reads; a case carrying one would PASS here having checked nothing —
// the vacuous shape #1127 and #1134 removed from this runner. `gradeable`
// below is the verb's test for that: a document case whose sections are not
// all in this core's vocabulary, or that carries no expectation it checks, is
// not this core's to judge, and the verb refuses the file by name.
module grading

import os
import cx
import fixtures
import runtime
import time

// ── I1 epoch re-bless (CX_BLESS=epoch) ───────────────────────────────────────
// Under CX_BLESS=epoch an EXPECTATION mismatch (never out_err / out_hash_eq —
// those flip semantically with their manifest rows and were re-pinned by hand)
// emits a section-aware record to /tmp/cx_epoch_blesses.txt for the offline V
// applier (apply_epoch_blesses.v) instead of failing. The ledger's red-class
// table is the audit checklist for the resulting fixture diff.
fn ebless(id string, section string, got string) bool {
	// I1 was the ONLY sanctioned epoch (closed 2026-08-06). The bulk re-bless
	// lane is DISARMED in normal builds (remediation register R3.9): it takes
	// an explicit `-d cx_epoch_bless` compile AND the env var — CX_BLESS=epoch
	// alone must never convert a mismatch into a bless record again.
	$if !cx_epoch_bless ? {
		return false
	}
	if os.getenv('CX_BLESS') != 'epoch' {
		return false
	}
	mut fh := os.open_append('/tmp/cx_epoch_blesses.txt') or { return false }
	fh.write_string('<<<EBLESS id=${id} section=${section}>>>\n${got}\n<<<ENDEBLESS>>>\n') or {}
	fh.close()
	return true
}

pub struct Case {
pub mut:
	name     string
	level    string
	tags     []string
	pending  string
	gate     string // per-case gate= attr: enforced|advisory|pending|skip ('' = enforced)
	chunk_at int = 1 << 20  // strict-canonical default
	sections map[string]string
	order    []string // section keys in document order, a duplicate twice (#1636)
	attrs    []string // case attributes the loader does not read (#1636)
	// files — the `[file …]` inputs the case declares (gap-129, RULED: GAPS-1);
	// only the program lane lays them down.
	files    []fixtures.FixtureFile
}

// strip_blank_edges (difflint.v — the one copy the four lanes share, byte for
// byte the body this file carried) reproduces the former flush()
// normalization: drop leading/trailing BLANK lines from a section body.
// Applied to the loader's byte-exact body so the sections fed to the runner
// are byte-identical to the old .txt path.

// parse_suite loads a .cxd conformance suite via the CX-native loader
// (fixtures.load_fixtures), replacing the bespoke `=== test:` / `--- key` scanner.
// level/tags come from the case attr / [tags] element; pending + chunk_at come
// from the [meta] block. The runner keys into t.sections[name] by presence
// exactly as before.
pub fn parse_suite(path string) []Case {
	mut tests := []Case{}
	for c in fixtures.load_fixtures(path) {
		mut t := Case{
			name:     c.name
			level:    c.level
			tags:     c.tags
			pending:  c.meta['pending'] or { '' }
			gate:     c.gate
			sections: map[string]string{}
			order:    c.order
			attrs:    c.extra_attrs
			files:    c.files
		}
		if 'chunk_at' in c.meta {
			t.chunk_at = (c.meta['chunk_at'] or { '' }).int()
			if t.chunk_at <= 0 { t.chunk_at = 1 << 20 }
		}
		for k, v in c.sections {
			t.sections[k] = strip_blank_edges(v)
		}
		tests << t
	}
	return tests
}

// ── Input-section vocabulary (RULED: CR-4, #1127) ───────────────────────────
//
// `non_format_input_sections` is the CLOSED set of `in_*` section kinds that
// are NOT a format-named document input. Each one has a dedicated branch in
// this runner (or belongs to a named sibling runner), so it must not be
// resolved through the codec registry:
//
//   in_code          — a PROGRAM to evaluate. Routed to the eval lane by
//                      is_program_eval_fixture before run_test is reached.
//   in_a / in_b      — a PAIR of CX documents. This runner grades the
//                      `[out-hash-eq …]` shape (branch above) and NOTHING
//                      else on this pair: diff.cxd / lint.cxd carry the
//                      `[expected-unified]` / `[expected-summary]` shape and
//                      belong to tests/runners/diff_lint/diff_lint_conform.v,
//                      which owns those two suites outright (#1134 — they are
//                      no longer in this runner's suite list, so there is no
//                      exemption to honor here any more).
//   in_data_bin_hex  — a framed BINARY payload in hex, handled by the decode
//                      branches above; it names no text codec.
//
// Anything else spelled `[in-<x> …]` IS a format claim and is resolved
// through cx.codec_lookup. Adding a member here is a deliberate act: it
// declares a new non-format section kind that some branch actually handles.
const non_format_input_sections = ['in_code', 'in_a', 'in_b', 'in_data_bin_hex']

// input_format_sections returns the case's format-naming input sections,
// sorted, so "exactly one input" is checkable and a violation can name both.
fn input_format_sections(t Case) []string {
	mut hits := []string{}
	for k, _ in t.sections {
		if !k.starts_with('in_') {
			continue
		}
		if k in non_format_input_sections {
			continue
		}
		hits << k
	}
	hits.sort()
	return hits
}

// codec_name_of_section maps a section key to the codec name it claims:
// `in_yaml` → `yaml`. The loader's keys are snake_case, so a hyphenated
// registry name (`data-bin`) arrives underscored; the hyphen form is tried
// too, so such a section gets the honest "no text parse half" refusal rather
// than a misleading "no registered codec".
fn codec_name_of_section(section string) string {
	name := section['in_'.len..]
	if _ := cx.codec_lookup(name) {
		return name
	}
	dashed := name.replace('_', '-')
	if _ := cx.codec_lookup(dashed) {
		return dashed
	}
	return name
}

// known_input_formats is the registry's own answer to "what may `[in-<fmt> …]`
// say" — every registered codec with a text parse half, sorted. It is quoted
// in the refusal so an author is told the live set, not a stale list.
fn known_input_formats() []string {
	mut names := []string{}
	for n in cx.codec_names() {
		c := cx.codec_lookup(n) or { continue }
		if _ := c.parse {
			names << n
		}
	}
	names.sort()
	return names
}

// section_display renders section keys back in fixture spelling for messages.
fn section_display(keys []string) []string {
	mut out := []string{cap: keys.len}
	for k in keys {
		out << '[${k.replace("_", "-")} …]'
	}
	return out
}

fn run_test(t Case, grader Options) []string {
	mut failures := []string{}

	// Decode-error fixtures: feed framed bytes through parse_data_bin
	// and assert the expected error message. Used by the chunked-table
	// negative tests in data_bin_compression.txt (cmp-003 / cmp-004).
	// Schema-driven decode-error fixtures supply `schema_cxs` and go
	// through the parse_data_bin_schema_driven path further below.
	if 'in_data_bin_hex' in t.sections && 'expected_decode_error' in t.sections
		&& 'schema_cxs' !in t.sections {
		hex := normalize_hex_text(t.sections['in_data_bin_hex'] or { '' })
		bytes := framed_bytes_from_hex(hex)
		expected_err := (t.sections['expected_decode_error'] or { '' }).trim_space()
		_ := cx.parse_data_bin(bytes) or {
			if expected_err != '' && err.msg().contains(expected_err) {
				return failures
			}
			failures << 'decode error: ${err} (expected: ${expected_err})'
			return failures
		}
		failures << 'decode: expected error containing "${expected_err}", but decode succeeded'
		return failures
	}

	// ── POSITIVE decode vectors (§9 pair family; stream 17 W7) ───────────────
	// `[in-data-bin-hex …]` + `[out-cx …]` with NO expected error: the
	// hex payload (CXCol header onward, frame added here) decodes and
	// renders the pinned CX text — the DECODER's clean-room witness for
	// the §3.10.2/§3.10.3/§3.10.5/§3.10.6 column forms, independent of
	// the encoder.
	if 'in_data_bin_hex' in t.sections && 'expected_decode_error' !in t.sections
		&& 'schema_cxs' !in t.sections && 'in_cx' !in t.sections && 'out_cx' in t.sections {
		hex := normalize_hex_text(t.sections['in_data_bin_hex'] or { '' })
		bytes := framed_bytes_from_hex(hex)
		doc := cx.parse_data_bin(bytes) or {
			failures << 'decode vector: decode error: ${err}'
			return failures
		}
		got := cx.emit_cx(doc)
		expected := t.sections['out_cx'] or { '' }
		if got.trim_space() != expected.trim_space() {
			failures << 'decode vector out_cx mismatch\n  expected:\n${expected}\n  got:\n${got}'
		}
		return failures
	}

	// ── Tier-1 identity-hash PAIR cases (corpus audit G1, Q3 form; C8/I0) ─────
	// `[in-a …]` + `[in-b …]` + `[out-hash-eq [# true|false #]]`: assert the
	// two documents' Tier-1 content hashes (SHA-256 over strict-canonical
	// text bytes) are equal / distinct. This is the pair-property form the
	// single-input corpus could not express (code-identity.md §4) — the
	// extraction-gate corpus pins hash EQUALITY semantics with it, not just
	// digest values.
	if 'in_a' in t.sections && 'in_b' in t.sections && 'out_hash_eq' in t.sections {
		ha := cx.cx_text_hash(t.sections['in_a'] or { '' }) or {
			failures << 'out_hash_eq: in-a hash error: ${err}'
			return failures
		}
		hb := cx.cx_text_hash(t.sections['in_b'] or { '' }) or {
			failures << 'out_hash_eq: in-b hash error: ${err}'
			return failures
		}
		expected_eq := (t.sections['out_hash_eq'] or { '' }).trim_space()
		got_eq := if ha == hb { 'true' } else { 'false' }
		if expected_eq != got_eq {
			failures << 'out_hash_eq mismatch: expected ${expected_eq}, got ${got_eq}\n  hash(in-a): ${ha}\n  hash(in-b): ${hb}'
		}
		return failures
	}

	// HH3: synthesized-table fixtures. `synth_table_rows: N`
	// + `synth_table_schema: [t [table[id::int v::string]]]` lets a
	// fixture declare a million-row corpus without authoring the
	// rows inline. The schema is parsed for its column declarations;
	// rows are generated deterministically (int columns get their
	// row index, string columns get "r_<i>", bool gets i % 2 == 0).
	// The resulting Document goes through the same chunked-emit /
	// hash / per-group-inspection assertions as in_cx-driven fixtures.
	if 'synth_table_rows' in t.sections {
		raw_n := (t.sections['synth_table_rows'] or { '0' }).trim_space()
		n_rows := raw_n.int()
		if n_rows <= 0 {
			failures << 'synth_table_rows: must be > 0, got "${raw_n}"'
			return failures
		}
		schema_cx := (t.sections['synth_table_schema'] or { '' }).trim_space()
		if schema_cx == '' {
			failures << 'synth_table_rows present but synth_table_schema missing'
			return failures
		}
		doc := synth_table_document(schema_cx, n_rows) or {
			failures << 'synth_table: ${err}'
			return failures
		}
		// HH4: RSS-bounded streaming-write test. The fixture
		// asserts the fd-streaming Table writer's process RSS stays
		// bounded as N row groups are emitted. The driver builds one
		// plain-body row-group payload once, opens the writer to
		// /dev/null, emits the payload `warmup_groups` times, snaps
		// RSS, emits `stress_groups` more, snaps RSS, and grades the
		// growth. Baseline isn't taken at 0 emits because the col-spec
		// / writer state hasn't reached steady state — the first row
		// group also exercises the GC's initial-large-allocation
		// pattern. The cmp-005 spec target (100M rows) is opt-in via
		// BENCH_STRESS=1.
		// The fourth token is the cap, in one of two shapes:
		//   `<decimal>`  — a RATIO: (stress / baseline) < max_ratio (the
		//                  cx-core-data#42 gauge);
		//   `<n>MB`      — an ABSOLUTE growth cap: stress - baseline <= n MB.
		// The ratio's denominator is the whole process (the collector's
		// own tables, the runtime, the pinned 8 MB pacer interval), so a
		// collector that SHRINKS its footprint reads as a regression — the
		// v#15 pin moved the probe's baseline 21.8 -> 14.9 MB with the same
		// 1.8 MB of growth and the ratio went 1.085 -> 1.122 (1.270 under a
		// loaded gate, cap 1.25). The growth in bytes is the property of the
		// PROGRAM the gauge is after: a writer that kept one row group per
		// emit would grow by stress_groups bodies (100 x ~1 MB here), a
		// bounded one by span fragmentation under the pinned pacer (1.8-4.1
		// MB measured idle and in-gate on both pins). Both readings are
		// printed whichever shape grades (#1358-g).
		if 'assert_streaming_write_bounded_memory' in t.sections {
			raw_bm := (t.sections['assert_streaming_write_bounded_memory'] or { '' }).trim_space()
			toks := raw_bm.split_any(' \t\r\n').filter(it.trim_space().len > 0)
			if toks.len != 4 {
				failures << 'assert_streaming_write_bounded_memory: needs 4 tokens "rows_per_group warmup_groups stress_groups max_ratio|<n>MB", got ${toks.len}: ${raw_bm}'
				return failures
			}
			rows_per_group := toks[0].int()
			warmup_groups := toks[1].int()
			stress_groups := toks[2].int()
			cap_tok := toks[3]
			mut max_ratio := 0.0
			mut max_growth := u64(0)
			if cap_tok.ends_with('MB') {
				mb := cap_tok.all_before('MB').u64()
				if mb == 0 {
					failures << 'assert_streaming_write_bounded_memory: the growth cap must be a positive whole number of MB, got "${cap_tok}"'
					return failures
				}
				max_growth = mb * 1024 * 1024
			} else {
				max_ratio = cap_tok.f64()
				if max_ratio <= 1.0 {
					failures << 'assert_streaming_write_bounded_memory: max_ratio must be > 1.0, got "${cap_tok}"'
					return failures
				}
			}
			// #1364 (RULED 1364-a): the gauge is PROCESS-wide, so it runs in a
			// process of its own. In one runner process ~100 suites shape the
			// heap before this loop, and the ratio of two process totals over
			// that heap answered differently on identical code (three gates,
			// three verdicts, a 17x baseline swing: 24.7 MB alone, 422.5 MB
			// in-gate). The child re-executes Options.probe_exe with
			// --bounded-memory-probe, runs exactly the loop
			// (bounded_memory_probe) and prints its two readings; the
			// fixture's tokens and its cap are unchanged.
			schema_file := os.join_path(os.temp_dir(), 'cx_cmp005_schema_${os.getpid()}.cx')
			os.write_file(schema_file, schema_cx) or {
				failures << 'assert_streaming_write_bounded_memory: write schema file: ${err}'
				return failures
			}
			defer {
				os.rm(schema_file) or {}
			}
			// cx-core-data#42 (cx-private#1593, decision (a)): the ratio is a
			// property of the PROGRAM, not of the box — the child runs with its
			// collector pinned (bounded_memory_probe_env), so its first
			// collection and its growth step are the same on every machine and
			// under any load; the probe refuses to run unpinned.
			cmd := '${bounded_memory_probe_env_prefix()}${os.quoted_path(grader.probe_exe)} --bounded-memory-probe ${os.quoted_path(schema_file)} ${n_rows} ${rows_per_group} ${warmup_groups} ${stress_groups}'
			res := os.execute(cmd)
			if res.exit_code != 0 {
				failures << 'assert_streaming_write_bounded_memory: probe process failed (${res.exit_code}): ${res.output.trim_space()}'
				return failures
			}
			nums := res.output.trim_space().split_any(' \n').filter(it.len > 0)
			if nums.len != 2 {
				failures << 'assert_streaming_write_bounded_memory: probe printed ${nums.len} numbers, expected "baseline stress": ${res.output.trim_space()}'
				return failures
			}
			baseline := nums[0].u64()
			stress := nums[1].u64()
			ratio := if baseline > 0 {
				f64(stress) / f64(baseline)
			} else {
				1.0 // baseline unmeasurable; pass through
			}
			growth := if stress > baseline { stress - baseline } else { u64(0) }
			// #1358-g: REPORT THE READINGS WHETHER THEY PASS OR NOT — a gauge whose
			// value is visible only when it trips cannot be told from a regression.
			if max_growth > 0 {
				println('cmp-005: assert_streaming_write_bounded_memory: growth ${growth} bytes (max ${max_growth} bytes; ratio ${ratio:.3f}, baseline=${baseline} bytes, stress=${stress} bytes, own process — #1364)')
				if growth > max_growth {
					failures << 'assert_streaming_write_bounded_memory: growth ${growth} bytes > max ${max_growth} bytes (ratio ${ratio:.3f}, baseline=${baseline} bytes, stress=${stress} bytes, own process)'
				}
				return failures
			}
			println('cmp-005: assert_streaming_write_bounded_memory: ratio ${ratio:.3f} (max ${max_ratio:.3f}, growth ${growth} bytes, baseline=${baseline} bytes, stress=${stress} bytes, own process — #1364)')
			if ratio >= max_ratio {
				failures << 'assert_streaming_write_bounded_memory: ratio ${ratio:.3f} >= max ${max_ratio:.3f} (baseline=${baseline} bytes, stress=${stress} bytes, own process)'
			}
			return failures
		}

		// Per-group inspection assertions on the chunked encoding.
		if 'assert_group_count' in t.sections || 'assert_group_row_counts' in t.sections {
			opts := cx.ChunkedEmitOptions{ chunk_size: t.chunk_at, compress: .never }
			framed := cx.emit_data_bin_chunked(doc, opts) or {
				failures << 'synth_table: chunked emit: ${err}'
				return failures
			}
			counts := cx.chunked_group_row_counts(framed) or {
				failures << 'synth_table: chunked_group_row_counts: ${err}'
				return failures
			}
			if 'assert_group_count' in t.sections {
				want := (t.sections['assert_group_count'] or { '' }).trim_space().int()
				if counts.len != want {
					failures << 'assert_group_count: expected ${want}, got ${counts.len} (per-group: ${counts})'
				}
			}
			if 'assert_group_row_counts' in t.sections {
				raw_rc := t.sections['assert_group_row_counts'] or { '' }
				want_strs := raw_rc.split_any(' \t\r\n').filter(it.trim_space().len > 0)
				mut want := []int{}
				for s in want_strs {
					want << s.int()
				}
				if counts.len != want.len {
					failures << 'assert_group_row_counts: expected ${want.len} groups ${want}, got ${counts.len}: ${counts}'
				} else {
					for i in 0 .. want.len {
						if counts[i] != want[i] {
							failures << 'assert_group_row_counts: group ${i} expected ${want[i]} rows, got ${counts[i]}'
						}
					}
				}
			}
		}
		return failures
	}

	// ── Input-format dispatch — REGISTRY-DRIVEN (RULED: CR-4, #1127) ─────────
	// This used to be a hand-maintained `in_cx / in_xml / in_md / in_csv /
	// in_tsv / in_psv / in_yaml / in_toml` if-chain with a silent `else {
	// return failures }` — and an empty failure list is a PASS. So a case
	// whose only input section was one the chain did not name (`[in-json …]`,
	// `[in-html …]`, `[in-url …]` — all registered codecs) was never parsed,
	// its `out-*` sections were never compared, and the corpus total went up
	// by one anyway. The map was also one of four copies of the same
	// format→parser table (audit §6.3 of the codec/Ring layering audit).
	//
	// Both halves are gone: the format name resolves through the ONE registry
	// (`cx.codec_lookup` → the codec's text parse half), and a section naming
	// no registered text parser FAILS the case loudly, naming the section and
	// the known set. The runner imports `cx` only; since CR-1 (#1126) the
	// json/html/url cores are Ring-0, so the registry it reads covers them.
	in_format_sections := input_format_sections(t)
	if in_format_sections.len > 1 {
		failures << 'input dispatch: ${in_format_sections.len} input-format sections in one case (${section_display(in_format_sections).join(', ')}) — a document case has exactly ONE input'
		return failures
	}
	if in_format_sections.len == 0 {
		// No input-format section. Cases that get here are the assertion-only
		// shapes handled by the dedicated branches above — `[out-hash-eq …]`
		// over an `[in-a]`/`[in-b]` pair, the data-bin hex decodes, and the
		// gate-shape cases.
		//
		// #1134: the exemption this arm used to carry — "or, for `[in-a]` /
		// `[in-b]` without `[out-hash-eq …]`, by the diff/lint runner" — is
		// GONE with the suites. #1127 documented it rather than changing
		// behavior; a documented vacuous pass is still a vacuous pass, and it
		// is what invites the next silent variant. The only suites that could
		// reach this arm with an ungraded assertion shape are no longer in the
		// list, so a case landing here now genuinely has nothing left to
		// compare.
		return failures
	}
	in_section := in_format_sections[0]
	parse_fmt := codec_name_of_section(in_section)
	input_src := t.sections[in_section] or { '' }
	codec := cx.codec_lookup(parse_fmt) or {
		failures << 'input dispatch: [${in_section.replace("_", "-")} …] names no registered codec ("${parse_fmt}") — registered text-input formats: ${known_input_formats().join(", ")}'
		return failures
	}
	parse_fn := codec.parse or {
		failures << 'input dispatch: [${in_section.replace("_", "-")} …] — codec "${parse_fmt}" is registered but has no TEXT parse half (binary-only codec) — registered text-input formats: ${known_input_formats().join(", ")}'
		return failures
	}

	// out_err fixtures (`[out-err [# CODE #]]`) assert the input is REJECTED:
	// parsing MUST fail with an error whose message contains the expected
	// code/substring. Capture the parse error instead of treating it as an
	// unconditional failure so these negative cases can pass.
	//
	// This is the THROWN path — a codec refuses by returning a V error, which
	// has no structure — so 1408-a leaves it exactly as it is. The shared
	// grader (`code/out_err_matches.v`) is not called here for a build reason
	// recorded at landing: this runner imports `cx` + `fixtures` only, and
	// `conform-all` re-compiles it with `v run` once per suite (~25 times).
	// Linking the engine to share a reading the ruling calls unchanged would
	// pay the whole engine's compile 25 times per lane.
	expected_parse_err := (t.sections['out_err'] or { '' }).trim_space()

	// Parse — through the codec the registry resolved. Every arm the old
	// if-chain spelled out is the registry entry's own parse half
	// (cx→parse_cx, xml→parse_xml_cx, md→parse_md_cx, yaml→parse_yaml_cx,
	// toml→parse_toml_cx, and csv/tsv/psv→delimited_codec_parse, which sets
	// the same `default_parse_options()` + per-dialect delimiter this runner
	// used to set by hand), so the graded behavior is unchanged for every
	// format that already had a branch.
	mut parse_err := ''
	result := parse_fn(input_src) or {
		parse_err = err.msg()
		cx.ParseResult{}
	}

	if expected_parse_err != '' {
		// Negative fixture: a matching parse error is the expected outcome.
		if parse_err == '' {
			failures << 'out_err: expected error containing "${expected_parse_err}", but parse succeeded'
		} else if !parse_err.contains(expected_parse_err) {
			failures << 'out_err: expected error containing "${expected_parse_err}", got: ${parse_err}'
		}
		return failures
	}
	if parse_err != '' {
		failures << 'parse error: ${parse_err}'
		return failures
	}

	// ── out_ast ───────────────────────────────────────────────────────────────
	if 'out_ast' in t.sections {
		expected_ast := t.sections['out_ast'] or { '' }
		// cx-core-data#51: a CX input is projected as `cx --ast` projects it
		// (cx.to_ast — the program tree for a call-shaped document, RULED:
		// 1536-a); every other input format keeps the data AST of its reading.
		ast_cx := if parse_fmt == 'cx' { cx.to_ast(input_src) or { '' } } else { '' }
		got_json := if ast_cx != '' {
			ast_cx
		} else if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_ast_json_docs(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_ast_json(doc)
		}
		if !json_equal(expected_ast, got_json) {
			if !ebless(t.name, 'out-ast', got_json) { failures << 'out_ast mismatch\n  expected: ${expected_ast}\n  got:      ${got_json}' }
		}
	}

	// ── out_xml ───────────────────────────────────────────────────────────────
	if 'out_xml' in t.sections {
		expected_xml := t.sections['out_xml'] or { '' }
		got_xml := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_xml_docs(docs) or { err.msg() }
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_xml(doc) or { err.msg() }
		}
		if expected_xml.trim_space() != got_xml.trim_space() {
			if !ebless(t.name, 'out-xml', got_xml) { failures << 'out_xml mismatch\n  expected:\n${expected_xml}\n  got:\n${got_xml}' }
		}
	}

	// ── out_json ──────────────────────────────────────────────────────────────
	if 'out_json' in t.sections {
		expected_json := t.sections['out_json'] or { '' }
		got_json := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_semantic_json_docs(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_semantic_json(doc)
		}
		if !json_equal(expected_json, got_json) {
			if !ebless(t.name, 'out-json', got_json) { failures << 'out_json mismatch\n  expected: ${expected_json}\n  got:      ${got_json}' }
		}
	}

	// ── out_json_lossless (conversions.md §0.2 `cx:type` sidecar, #444) ───────
	if 'out_json_lossless' in t.sections {
		expected_json := t.sections['out_json_lossless'] or { '' }
		got_json := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_semantic_json_docs_lossless(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_semantic_json_lossless(doc)
		}
		if !json_equal(expected_json, got_json) {
			if !ebless(t.name, 'out-json-lossless', got_json) { failures << 'out_json_lossless mismatch\n  expected: ${expected_json}\n  got:      ${got_json}' }
		}
	}

	// ── out_yaml_lossless (conversions.md §0.2 `!!cx:T` tags, #444) ───────────
	if 'out_yaml_lossless' in t.sections {
		expected_yaml := t.sections['out_yaml_lossless'] or { '' }
		got_yaml := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_yaml_docs_lossless(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_yaml_lossless(doc)
		}
		if expected_yaml.trim_space() != got_yaml.trim_space() {
			if !ebless(t.name, 'out-yaml-lossless', got_yaml) { failures << 'out_yaml_lossless mismatch\n  expected:\n${expected_yaml}\n  got:\n${got_yaml}' }
		}
	}

	// ── out_yaml ──────────────────────────────────────────────────────────────
	if 'out_yaml' in t.sections {
		expected_yaml := t.sections['out_yaml'] or { '' }
		got_yaml := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_yaml_docs(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_yaml(doc)
		}
		if expected_yaml.trim_space() != got_yaml.trim_space() {
			if !ebless(t.name, 'out-yaml', got_yaml) { failures << 'out_yaml mismatch\n  expected:\n${expected_yaml}\n  got:\n${got_yaml}' }
		}
	}

	// ── out_toml ──────────────────────────────────────────────────────────────
	if 'out_toml' in t.sections {
		expected_toml := t.sections['out_toml'] or { '' }
		got_toml := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_toml_docs(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_toml(doc)
		}
		if expected_toml.trim_space() != got_toml.trim_space() {
			if !ebless(t.name, 'out-toml', got_toml) { failures << 'out_toml mismatch\n  expected:\n${expected_toml}\n  got:\n${got_toml}' }
		}
	}

	// ── out_cx ────────────────────────────────────────────────────────────────
	if 'out_cx' in t.sections {
		expected_cx := t.sections['out_cx'] or { '' }
		got_cx := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_cx_docs(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_cx(doc)
		}
		if expected_cx.trim_space() != got_cx.trim_space() {
			if !ebless(t.name, 'out-cx', got_cx) { failures << 'out_cx mismatch\n  expected:\n${expected_cx}\n  got:\n${got_cx}' }
		}
	}

	// ── out_canonical ─────────────────────────────────────────────────────────
	// Strict-canonical text via cx_text_canonical (re-parse internally;
	// applies presentation strip + namespace prefix/declaration
	// canonicalization).
	if 'out_canonical' in t.sections {
		expected_canon := t.sections['out_canonical'] or { '' }
		got_canon := cx.cx_text_canonical(input_src) or {
			failures << 'out_canonical error: ${err}'
			''
		}
		if got_canon.len > 0 && expected_canon.trim_space() != got_canon.trim_space() {
			if !ebless(t.name, 'out-canonical', got_canon) { failures << 'out_canonical mismatch\n  expected:\n${expected_canon}\n  got:\n${got_canon}' }
		}
	}

	// ── out_hash (corpus audit G1; C8/I0) ────────────────────────────────────
	// Tier-1 content hash: lowercase hex SHA-256 over the strict-canonical
	// text bytes (cx_text_hash — the digest the §7 byte-for-byte extraction
	// gate names). The blessed value pins TODAY's canonical bytes so the I1
	// identity epoch's one re-bless covers this family (fixture-before-fix).
	if 'out_hash' in t.sections {
		expected_hash := (t.sections['out_hash'] or { '' }).trim_space()
		got_hash := cx.cx_text_hash(input_src) or {
			failures << 'out_hash error: ${err}'
			''
		}
		if got_hash.len > 0 && expected_hash != got_hash {
			if !ebless(t.name, 'out-hash', got_hash) { failures << 'out_hash mismatch\n  expected: ${expected_hash}\n  got:      ${got_hash}' }
		}
	}

	// ── assert_ast_bin_roundtrip (#464) ───────────────────────────────────
	// Verifies emit_ast_bin → bin_to_doc is the identity on the parsed
	// input (compared on emit_cx text). Added for the Element table
	// record (ast-bin.md §4.8) — the pooled [table[…]] payload must
	// survive the binary AST wire — but the lane is general: any fixture
	// can pin the ast_bin round-trip with `[assert-ast-bin-roundtrip 1]`.
	if 'assert_ast_bin_roundtrip' in t.sections {
		flag := (t.sections['assert_ast_bin_roundtrip'] or { '0' }).trim_space()
		if flag == '1' {
			docs := if result.is_multi {
				result.multi or { [] }
			} else {
				[result.single or { cx.Document{} }]
			}
			for i, doc in docs {
				bytes := cx.emit_ast_bin(doc)
				doc2 := cx.bin_to_doc(bytes) or {
					failures << 'assert_ast_bin_roundtrip: doc ${i} decode error: ${err}'
					continue
				}
				want := cx.emit_cx(doc)
				got := cx.emit_cx(doc2)
				if want != got {
					failures << 'assert_ast_bin_roundtrip: doc ${i} not identity\n  before:\n${want}\n  after:\n${got}'
				}
			}
		}
	}

	// ── out_ast_bin_hex (corpus audit G4; C8/I0) ─────────────────────────────
	// Golden ast-bin bytes: compares emit_ast_bin's payload (the 4-byte
	// [u32 LE size] framing prefix stripped, same convention as
	// out_data_bin_hex) against the fixture's expected hex, and asserts
	// determinism (two emits, byte-identical). This makes the Ring-0
	// binary-AST codec a cross-binding gate instead of V-tests-only.
	if 'out_ast_bin_hex' in t.sections {
		expected_hex := normalize_hex_text(t.sections['out_ast_bin_hex'] or { '' })
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		got1 := cx.emit_ast_bin(doc)
		got2 := cx.emit_ast_bin(doc)
		if got1 != got2 {
			failures << 'out_ast_bin_hex: emit_ast_bin is not deterministic (two emits differ)'
		}
		got_hex := bytes_to_hex(got1[4..]) // strip framing prefix
		if expected_hex != got_hex {
			if !ebless(t.name, 'out-ast-bin-hex', got_hex) { failures << 'out_ast_bin_hex mismatch\n  expected: ${expected_hex}\n  got:      ${got_hex}' }
		}
	}

	// ── out_csv / out_tsv / out_psv (delimited) ───────────────────
	for fmt_key in ['out_csv', 'out_tsv', 'out_psv'] {
		if fmt_key !in t.sections { continue }
		expected := t.sections[fmt_key] or { '' }
		delim := match fmt_key {
			'out_csv' { u8(`,`) }
			'out_tsv' { u8(`\t`) }
			'out_psv' { u8(`|`) }
			else      { u8(`,`) }
		}
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		mut opts := cx.default_emit_options()
		opts.delimiter = delim
		got := cx.emit_delimited(doc, opts) or {
			failures << '${fmt_key} emit error: ${err}'
			continue
		}
		// Expected text in the fixture is recorded with `\n` line
		// terminators (the fixture file is plain text); the emitter
		// produces `\r\n`. Normalize both sides on `\r\n` → `\n`
		// before comparing.
		exp_n := expected.replace('\r\n', '\n').trim_space()
		got_n := got.replace('\r\n', '\n').trim_space()
		if exp_n != got_n {
			failures << '${fmt_key} mismatch\n  expected:\n${exp_n}\n  got:\n${got_n}'
		}
	}

	// ── assert_chunked_distinct_from_plain (chunked-table canonicality) ───
	// Verifies that chunked (0x63) and non-chunked (0x60) encodings of the
	// same logical data produce DIFFERENT byte sequences, per
	// spec/03-approved/core/data-bin.md §3.11.3. The chunk boundaries are part of the
	// canonical form. Used by ch-004 to property-check that chunked is
	// not a free abstraction over plain.
	if 'assert_chunked_distinct_from_plain' in t.sections {
		flag := (t.sections['assert_chunked_distinct_from_plain'] or { '0' }).trim_space()
		if flag == '1' {
			doc := if result.is_multi {
				docs := result.multi or { [] }
				if docs.len > 0 { docs[0] } else { cx.Document{} }
			} else {
				result.single or { cx.Document{} }
			}
			plain := cx.emit_data_bin(doc) or {
				failures << 'assert_chunked_distinct: plain emit error: ${err}'
				return failures
			}
			opts := cx.ChunkedEmitOptions{ chunk_size: t.chunk_at, compress: .never }
			chunked := cx.emit_data_bin_chunked(doc, opts) or {
				failures << 'assert_chunked_distinct: chunked emit error: ${err}'
				return failures
			}
			if plain.len == chunked.len {
				mut all_eq := true
				for i in 0 .. plain.len {
					if plain[i] != chunked[i] { all_eq = false; break }
				}
				if all_eq {
					failures << 'assert_chunked_distinct_from_plain: chunked bytes match plain bytes (len=${plain.len})'
				}
			}
		}
	}

	// ── assert_hash_compression_invariance + assert_compressed_size_lt
	// (HH1) ────────────────────────────────────────────────────────────────
	// Encode the input in N modes and verify cx_data_bin_hash is invariant
	// across them. Spec: data-bin.md §3.12.2. Both section handlers live
	// together so the size-comparison branch can reuse the bytes computed
	// by the hash-invariance branch.
	//
	// assert_hash_compression_invariance value: whitespace-separated list of
	// encoding tokens:
	//   plain   → ChunkedEmitOptions{ compress: .never }
	//   auto    → ChunkedEmitOptions{ compress: .auto, compress_level: 3 }
	//   zstd1   → ChunkedEmitOptions{ compress: .always, compress_level: 1 }
	//   zstd3   → ChunkedEmitOptions{ compress: .always, compress_level: 3 }
	//   zstd19  → ChunkedEmitOptions{ compress: .always, compress_level: 19 }
	//
	// assert_compressed_size_lt value: two encoding tokens "smaller bigger"
	// — asserts sizeof(smaller) < sizeof(bigger). Both tokens must appear
	// in the assert_hash_compression_invariance encoding list above.
	if 'assert_hash_compression_invariance' in t.sections {
		raw := t.sections['assert_hash_compression_invariance'] or { '' }
		encs := raw.split_any(' \t\r\n').filter(it.trim_space().len > 0)
		if encs.len < 2 {
			failures << 'assert_hash_compression_invariance: needs >=2 encoding tokens, got ${encs.len}'
			return failures
		}
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		mut size_by_enc := map[string]int{}
		mut hash_by_enc := map[string]string{}
		for enc in encs {
			opts := encoding_token_to_opts(enc, t.chunk_at) or {
				failures << 'assert_hash_compression_invariance: ${err}'
				return failures
			}
			bytes := cx.emit_data_bin_chunked(doc, opts) or {
				failures << 'assert_hash_compression_invariance: emit(${enc}) error: ${err}'
				return failures
			}
			h := cx.cx_data_bin_hash(bytes) or {
				failures << 'assert_hash_compression_invariance: hash(${enc}) error: ${err}'
				return failures
			}
			hash_by_enc[enc] = h
			size_by_enc[enc] = bytes.len
		}
		// All hashes must match the first.
		base_enc := encs[0]
		base_hash := hash_by_enc[base_enc] or { '' }
		for i in 1 .. encs.len {
			e := encs[i]
			h := hash_by_enc[e] or { '' }
			if h != base_hash {
				failures << 'assert_hash_compression_invariance: hash(${base_enc})=${base_hash} != hash(${e})=${h}'
			}
		}
		// Companion size-ordering check, if requested.
		if 'assert_compressed_size_lt' in t.sections {
			raw_sz := t.sections['assert_compressed_size_lt'] or { '' }
			toks := raw_sz.split_any(' \t\r\n').filter(it.trim_space().len > 0)
			if toks.len != 2 {
				failures << 'assert_compressed_size_lt: needs exactly 2 encoding tokens (smaller bigger), got ${toks.len}'
				return failures
			}
			smaller := toks[0]
			bigger := toks[1]
			sz_small := size_by_enc[smaller] or {
				failures << 'assert_compressed_size_lt: encoding "${smaller}" not in assert_hash_compression_invariance list'
				return failures
			}
			sz_big := size_by_enc[bigger] or {
				failures << 'assert_compressed_size_lt: encoding "${bigger}" not in assert_hash_compression_invariance list'
				return failures
			}
			if sz_small >= sz_big {
				failures << 'assert_compressed_size_lt: ${smaller}=${sz_small} bytes is NOT < ${bigger}=${sz_big} bytes'
			}
		}
	}

	// ── out_data_bin_hex (chunked-table;) ──────────────────────
	// Compares the bytes produced by emit_data_bin_chunked against the
	// fixture's expected hex (whitespace + ` # comment` non-significant).
	// The framing prefix `[u32 LE size]` is stripped before comparison
	// (the fixture records the CXCol header onward).
	if 'out_data_bin_hex' in t.sections {
		expected_hex := normalize_hex_text(t.sections['out_data_bin_hex'] or { '' })
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		opts := cx.ChunkedEmitOptions{ chunk_size: t.chunk_at, compress: .never }
		got := cx.emit_data_bin_chunked(doc, opts) or {
			failures << 'out_data_bin_hex error: ${err}'
			return failures
		}
		got_hex := bytes_to_hex(got[4..]) // strip framing prefix
		if expected_hex != got_hex {
			if !ebless(t.name, 'out-data-bin-hex', got_hex) { failures << 'out_data_bin_hex mismatch\n  expected: ${expected_hex}\n  got:      ${got_hex}' }
		}
	}

	// ── out_data_bin_plain_hex (§9 pair family; stream 17 W7) ────────────────
	// The PLAIN-lane byte pin: emit_data_bin bytes (frame stripped)
	// against the fixture's expected hex — e.g. the 0x62 dictionary
	// form with an ::atom column (the engagement witness: the dict
	// encoder cannot go quietly dead while this pin holds).
	if 'out_data_bin_plain_hex' in t.sections {
		expected_hex := normalize_hex_text(t.sections['out_data_bin_plain_hex'] or { '' })
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		got := cx.emit_data_bin(doc) or {
			failures << 'out_data_bin_plain_hex error: ${err}'
			return failures
		}
		got_hex := bytes_to_hex(got[4..])
		if expected_hex != got_hex {
			if !ebless(t.name, 'out-data-bin-plain-hex', got_hex) { failures << 'out_data_bin_plain_hex mismatch\n  expected: ${expected_hex}\n  got:      ${got_hex}' }
		}
	}

	// ── repr-pair (§9 L92; stream 17 W7): representation transparency ────────
	// `[repr-pair …]` runs the case's out-cx / out-json / out-hash
	// expectations against each WIRE lane's round-trip in addition to
	// the direct lanes above: the same table as (b) 0x60 data-bin and
	// (c) 0x63 chunked must render/project/hash IDENTICALLY. Lane (d)
	// Arrow rides data_bin_arrow_run.v over the same sections (its
	// build links libcx_arrow). Section value: '1' = both wire lanes;
	// 'plain' = 0x60 only (e.g. collection-cell tables — the strict
	// chunked lane refuses those BY DESIGN). The chunked lane also
	// witnesses `from_chunked` NEVER-SERIALIZED: re-encoding the
	// chunked-decoded doc on the plain lane is byte-identical to the
	// direct plain encode (provenance is not a value property).
	if 'repr_pair' in t.sections {
		lane_spec := (t.sections['repr_pair'] or { '' }).trim_space()
		run_chunked := lane_spec == '1' || lane_spec.contains('chunked')
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		expected_cx := t.sections['out_cx'] or { '' }
		if expected_cx.trim_space() == '' {
			failures << 'repr_pair: requires an [out-cx] section (the shared truth all lanes render)'
			return failures
		}
		plain_bytes := cx.emit_data_bin(doc) or {
			failures << 'repr_pair: 0x60 emit error: ${err}'
			return failures
		}
		mut lanes := [['0x60', 'plain']]
		mut lane_bytes := [plain_bytes]
		if run_chunked {
			opts := cx.ChunkedEmitOptions{ chunk_size: t.chunk_at, compress: .never }
			cbytes := cx.emit_data_bin_chunked(doc, opts) or {
				failures << 'repr_pair: 0x63 emit error: ${err}'
				return failures
			}
			lanes << ['0x63', 'chunked']
			lane_bytes << cbytes
		}
		for i, lane in lanes {
			decoded := cx.parse_data_bin(lane_bytes[i]) or {
				failures << 'repr_pair ${lane[0]}: decode error: ${err}'
				continue
			}
			got_cx := cx.emit_cx(decoded)
			if got_cx.trim_space() != expected_cx.trim_space() {
				failures << 'repr_pair ${lane[0]}: out_cx mismatch\n  expected:\n${expected_cx}\n  got:\n${got_cx}'
			}
			if 'out_json' in t.sections {
				expected_json := t.sections['out_json'] or { '' }
				got_json := cx.emit_semantic_json(decoded)
				if !json_equal(expected_json, got_json) {
					failures << 'repr_pair ${lane[0]}: out_json mismatch\n  expected: ${expected_json}\n  got:      ${got_json}'
				}
			}
			if 'out_hash' in t.sections {
				expected_hash := (t.sections['out_hash'] or { '' }).trim_space()
				got_hash := cx.cx_text_hash(got_cx) or {
					failures << 'repr_pair ${lane[0]}: hash error: ${err}'
					continue
				}
				if got_hash != expected_hash {
					failures << 'repr_pair ${lane[0]}: out_hash mismatch\n  expected: ${expected_hash}\n  got:      ${got_hash}'
				}
			}
			if lane[1] == 'chunked' {
				reenc := cx.emit_data_bin(decoded) or {
					failures << 'repr_pair from_chunked witness: re-encode error: ${err}'
					continue
				}
				if reenc != plain_bytes {
					failures << 'repr_pair from_chunked witness: plain re-encode after chunked decode is NOT byte-identical to the direct plain encode (provenance leaked or lanes disagree)'
				}
			}
		}
	}

	// ── out_md ────────────────────────────────────────────────────────────────
	if 'out_md' in t.sections {
		expected_md := t.sections['out_md'] or { '' }
		got_md := if result.is_multi {
			docs := result.multi or { [] }
			cx.emit_md_docs(docs)
		} else {
			doc := result.single or { cx.Document{} }
			cx.emit_md(doc)
		}
		if expected_md.trim_space() != got_md.trim_space() {
			if !ebless(t.name, 'out-md', got_md) { failures << 'out_md mismatch\n  expected:\n${expected_md}\n  got:\n${got_md}' }
		}
	}

	// ── Schema-driven encoding ───────────────────
	// Three section types compose to verify schema-driven behavior:
	//
	//   schema_cxs              — schema source text (parsed as `.cxs`)
	//   sd_assert_round_trip    — opt-in flag: set to "1" to assert that
	//                             (encode → decode) preserves the input
	//                             at the data layer (ScalarValue level)
	//   sd_assert_flag_bit_1    — opt-in flag: set to "1" to assert that
	//                             encoded bytes have CXCol header flag bit
	//                             1 set
	//   sd_ref_form             — selects the schema-ref form: "hash" /
	//                             "inline" / "hash_with_name" /
	//                             "multihash". Default "hash".
	//   sd_assert_ref_tag       — expected first byte of the schema ref
	//                             ("0x10" / "0x11" / "0x12" / "0x13")
	//   sd_expected_emit_error  — expected substring of the encode error
	//                             (skips round-trip if the encoder must
	//                             reject — e.g., closed-mode rejection)
	//
	// schema_cxs_a / schema_cxs_b + sd_assert_hash_equal: hash-stability
	// assertion across two semantically-equivalent schemas.
	//
	// in_data_bin_hex + sd_expected_decode_error: feed concrete framed
	// bytes through the decoder and assert the error message.
	if 'sd_assert_hash_equal' in t.sections {
		schema_a := t.sections['schema_cxs_a'] or { '' }
		schema_b := t.sections['schema_cxs_b'] or { '' }
		ha := cx.schema_content_hash(schema_a) or {
			failures << 'sd_assert_hash_equal: hash A failed: ${err}'
			return failures
		}
		hb := cx.schema_content_hash(schema_b) or {
			failures << 'sd_assert_hash_equal: hash B failed: ${err}'
			return failures
		}
		if !slices_equal(ha, hb) {
			failures << 'sd_assert_hash_equal: hash A != hash B'
		}
	}
	has_sd := 'sd_assert_round_trip' in t.sections
		|| 'sd_assert_flag_bit_1' in t.sections
		|| 'sd_assert_ref_tag' in t.sections
		|| 'sd_ref_form' in t.sections
		|| 'sd_name_hint' in t.sections
		|| 'sd_expected_emit_error' in t.sections
		|| 'sd_expected_decoded_cx' in t.sections
		|| 'sd_decode_with_alt_schema' in t.sections
	if has_sd && 'schema_cxs' in t.sections {
		schema_text := t.sections['schema_cxs'] or { '' }
		ref_form := match (t.sections['sd_ref_form'] or { 'hash' }).trim_space() {
			'inline'         { cx.SchemaRefForm.inline_schema }
			'hash_with_name' { cx.SchemaRefForm.hash_with_name }
			'multihash'      { cx.SchemaRefForm.multihash }
			else             { cx.SchemaRefForm.hash_only }
		}
		name_hint := (t.sections['sd_name_hint'] or { '' }).trim_space()
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		bytes_or_err := cx.emit_data_bin_schema_driven(doc, schema_text: schema_text, ref_form: ref_form, name_hint: name_hint) or {
			expected_err := (t.sections['sd_expected_emit_error'] or { '' }).trim_space()
			if expected_err != '' && err.msg().contains(expected_err) {
				return failures  // expected emit-time rejection (e.g., closed mode)
			}
			failures << 'sd_emit error: ${err} (expected: ${expected_err})'
			return failures
		}
		// header is at offset 4 (after 4-byte framing prefix). The CXCol
		// header is magic(5) + version(1) + flags(1), so the flags byte
		// is payload offset 6, i.e., absolute offset 10. (Was offset 9
		// under the earlier 4-byte "CXDB" magic; commit 5cdc03cc grew
		// the magic to 5 bytes ("CXCol") and shifted flags by one.)
		flags_off := 4 + 5 + 1  // framing(4) + 5-byte magic + version(1) = 10
		if 'sd_assert_flag_bit_1' in t.sections {
			expected := (t.sections['sd_assert_flag_bit_1'] or { '0' }).trim_space()
			got_bit := bytes_or_err.len > flags_off && (bytes_or_err[flags_off] & 0x02) != 0
			want := expected == '1'
			if got_bit != want {
				failures << 'sd_assert_flag_bit_1: expected=${want} got=${got_bit} (flags byte=0x${bytes_or_err[flags_off]:02x})'
			}
		}
		if 'sd_assert_ref_tag' in t.sections {
			expected_tag := (t.sections['sd_assert_ref_tag'] or { '' }).trim_space()
			// schema ref starts at offset 16 (after 4-byte framing + 12-byte header)
			got_tag := if bytes_or_err.len > 16 { bytes_or_err[16] } else { u8(0) }
			want_tag := if expected_tag.starts_with('0x') {
				u8(parse_hex_byte(expected_tag[2..]))
			} else {
				u8(parse_hex_byte(expected_tag))
			}
			if got_tag != want_tag {
				failures << 'sd_assert_ref_tag: expected=0x${want_tag:02x} got=0x${got_tag:02x}'
			}
		}
		// HH5: content-store schema-mismatch test. Encode with
		// schema_cxs, then decode with a different schema text supplied
		// as the consumer's content-store response. The decoder must
		// reject with D002 (content-hash mismatch) because the embedded
		// reference hashes the original schema, not the alt.
		if 'sd_decode_with_alt_schema' in t.sections {
			alt := (t.sections['sd_decode_with_alt_schema'] or { '' }).trim_space()
			expected_err := (t.sections['sd_expected_decode_error'] or { '' }).trim_space()
			_ := cx.parse_data_bin_schema_driven(bytes_or_err, alt) or {
				if expected_err != '' && err.msg().contains(expected_err) {
					return failures
				}
				failures << 'sd_decode_with_alt_schema: ${err} (expected: ${expected_err})'
				return failures
			}
			if expected_err != '' {
				failures << 'sd_decode_with_alt_schema: expected error containing "${expected_err}", decode succeeded'
				return failures
			}
		}
		if (t.sections['sd_assert_round_trip'] or { '0' }).trim_space() == '1' {
			rec := cx.parse_data_bin_schema_driven(bytes_or_err, schema_text) or {
				failures << 'sd_round_trip decode error: ${err}'
				return failures
			}
			out := cx.emit_cx(rec)
			// Round-trip is data-equivalent, not byte-identical (type
			// annotations may be dropped on the way back through
			// DataVal). Compare against `sd_expected_decoded_cx` if the
			// fixture supplies it; otherwise just confirm decode
			// succeeded — the semantic compare is implicit in the
			// DataPairs round-trip.
			if 'sd_expected_decoded_cx' in t.sections {
				expected := t.sections['sd_expected_decoded_cx'] or { '' }
				if out.trim_space() != expected.trim_space() {
					failures << 'sd_round_trip mismatch\n  expected: ${expected}\n  got:      ${out}'
				}
			}
		}
	}
	if 'in_data_bin_hex' in t.sections {
		hex := normalize_hex_text(t.sections['in_data_bin_hex'] or { '' })
		bytes := framed_bytes_from_hex(hex)
		schema_hint := t.sections['schema_cxs'] or { '' }
		expected_err := (t.sections['sd_expected_decode_error'] or { '' }).trim_space()
		_ := cx.parse_data_bin_schema_driven(bytes, schema_hint) or {
			if expected_err != '' && err.msg().contains(expected_err) {
				return failures
			}
			failures << 'sd_decode error: ${err} (expected: ${expected_err})'
			return failures
		}
		if expected_err != '' {
			failures << 'sd_decode: expected error containing "${expected_err}", but decode succeeded'
		}
	}

	// ── Schema validator (Phase 7.74c-schema-validator-v-core) ─────────────
	// Section types driving the validator-fixture path:
	//
	//   schema_cxs                 — schema source (.cxs) (shared with sd_*)
	//   sv_assert_valid            — '1' to assert zero error diagnostics
	//                                (warnings / info do NOT invalidate)
	//   sv_expected_codes          — comma-separated error-severity codes
	//                                in document order, e.g. 'S002,S003'
	//   sv_expected_warn_codes     — comma-separated warn-severity codes
	//                                in document order (Phase 7.74d:
	//                                strict-mode S001/S012 etc.)
	//   sv_expected_info_codes     — comma-separated info-severity codes
	//                                in document order (reserved)
	//
	// The validator-only branch fires when any sv_* section is present
	// alongside schema_cxs. Other schema_cxs-using sections (sd_*) are
	// unaffected.
	//   expect_messages            — one expected message SUBSTRING per
	//                                line, positionally against the
	//                                diagnostics in document order (a
	//                                blank line skips that diagnostic).
	//                                Pins the message contract schema.md
	//                                §10.3 makes normative — canonical
	//                                value spelling and the key locus
	//                                (RULED: EN-2 rider D4).
	has_sv := 'sv_assert_valid' in t.sections
		|| 'sv_expected_codes' in t.sections
		|| 'sv_expected_warn_codes' in t.sections
		|| 'sv_expected_info_codes' in t.sections
		|| 'expect_messages' in t.sections
	if has_sv && 'schema_cxs' in t.sections {
		schema_text := t.sections['schema_cxs'] or { '' }
		doc := if result.is_multi {
			docs := result.multi or { [] }
			if docs.len > 0 { docs[0] } else { cx.Document{} }
		} else {
			result.single or { cx.Document{} }
		}
		report := cx.validate(doc, schema_text) or {
			failures << 'sv_validate error: ${err}'
			return failures
		}
		mut got_codes := []string{cap: report.diagnostics.len}
		mut got_warn_codes := []string{cap: report.diagnostics.len}
		mut got_info_codes := []string{cap: report.diagnostics.len}
		mut got_messages := []string{cap: report.diagnostics.len}
		for d in report.diagnostics {
			got_messages << d.message
			match d.severity {
				.error_severity { got_codes << d.code }
				.warn           { got_warn_codes << d.code }
				.info           { got_info_codes << d.code }
			}
		}
		if 'expect_messages' in t.sections {
			body := (t.sections['expect_messages'] or { '' })
			mut want := []string{}
			for line in body.split('\n') {
				l := line.trim_space()
				if l == '' && want.len == 0 { continue }
				want << l
			}
			for i, w in want {
				if w == '' { continue }
				if i >= got_messages.len {
					failures << 'expect_messages: no diagnostic #${i} to carry "${w}"\n  got: [${got_messages.join(" | ")}]'
					continue
				}
				if !got_messages[i].contains(w) {
					failures << 'expect_messages mismatch at #${i}\n  expected substring: ${w}\n  got message:        ${got_messages[i]}'
				}
			}
		}
		if 'sv_assert_valid' in t.sections {
			expected := (t.sections['sv_assert_valid'] or { '0' }).trim_space()
			if expected == '1' && got_codes.len > 0 {
				failures << 'sv_assert_valid: expected zero errors, got [${got_codes.join(",")}]'
			}
		}
		if 'sv_expected_codes' in t.sections {
			expected_str := (t.sections['sv_expected_codes'] or { '' }).trim_space()
			mut expected := []string{}
			for c in expected_str.split(',') {
				e := c.trim_space()
				if e != '' { expected << e }
			}
			if expected.join(',') != got_codes.join(',') {
				failures << 'sv_expected_codes mismatch\n  expected: [${expected.join(",")}]\n  got:      [${got_codes.join(",")}]'
			}
		}
		if 'sv_expected_warn_codes' in t.sections {
			expected_str := (t.sections['sv_expected_warn_codes'] or { '' }).trim_space()
			mut expected := []string{}
			for c in expected_str.split(',') {
				e := c.trim_space()
				if e != '' { expected << e }
			}
			if expected.join(',') != got_warn_codes.join(',') {
				failures << 'sv_expected_warn_codes mismatch\n  expected: [${expected.join(",")}]\n  got:      [${got_warn_codes.join(",")}]'
			}
		}
		if 'sv_expected_info_codes' in t.sections {
			expected_str := (t.sections['sv_expected_info_codes'] or { '' }).trim_space()
			mut expected := []string{}
			for c in expected_str.split(',') {
				e := c.trim_space()
				if e != '' { expected << e }
			}
			if expected.join(',') != got_info_codes.join(',') {
				failures << 'sv_expected_info_codes mismatch\n  expected: [${expected.join(",")}]\n  got:      [${got_info_codes.join(",")}]'
			}
		}
	}

	return failures
}

fn slices_equal(a []u8, b []u8) bool {
	if a.len != b.len { return false }
	for i in 0 .. a.len {
		if a[i] != b[i] { return false }
	}
	return true
}

// synth_table_document builds an N-row Document from a CX :table
// schema header. The schema_cx text declares one Element with a
// `[table[col::type, ...]]` body; rows are generated deterministically:
//   - int / i64 / i32 columns           → row index (i64)
//   - float / f64 columns               → row index as f64
//   - bool columns                      → i % 2 == 0
//   - string / unspecified columns      → "r_<i>"
//   - datetime columns                  → unix epoch + i seconds (i64 ns)
// HH3. Composes with assert_group_count + assert_group_row_counts
// for million-row corpus tests without inline row authoring.
fn synth_table_document(schema_cx string, n_rows int) !cx.Document {
	parsed := cx.parse(schema_cx)!
	if parsed.elements.len != 1 {
		return error('schema must declare exactly one Element, got ${parsed.elements.len}')
	}
	root := parsed.elements[0]
	if !root.is_element() {
		return error('schema root must be Element')
	}
	el := root.element()
	td := el.table_opt() or { return error('schema Element lacks :table body') }
	cols := td.cols
	if cols.len == 0 {
		return error('schema :table must declare at least one column')
	}
	mut rows := [][]cx.TableCellValue{cap: n_rows}
	for i in 0 .. n_rows {
		mut row := []cx.TableCellValue{cap: cols.len}
		for col in cols {
			t := col.type_name
			cell := if t == 'int' || t == 'i64' || t == 'i32' {
				cx.TableCellValue(i64(i))
			} else if t == 'float' || t == 'f64' || t == 'f32' {
				cx.TableCellValue(f64(i))
			} else if t == 'bool' {
				cx.TableCellValue(i % 2 == 0)
			} else {
				cx.TableCellValue('r_${i}')
			}
			row << cell
		}
		rows << row
	}
	synth_el := cx.mk_element(cx.Element{
		name:  el.name
		attrs: el.attrs
		table: &cx.TableData{ cols: cols, rows: rows, from_chunked: false }
	})
	return cx.Document{ elements: [synth_el] }
}

// encoding_token_to_opts maps an HH1 encoding token to a
// ChunkedEmitOptions value. Unknown tokens return an error so typos
// in fixtures surface immediately. chunk_at carries the fixture's
// `chunk_at:` metadata; the canonical default (2^20 rows) applies
// when chunk_at is 0.
fn encoding_token_to_opts(token string, chunk_at int) !cx.ChunkedEmitOptions {
	chunk := if chunk_at > 0 { chunk_at } else { 1 << 20 }
	return match token {
		'plain'  { cx.ChunkedEmitOptions{ chunk_size: chunk, compress: .never } }
		'auto'   { cx.ChunkedEmitOptions{ chunk_size: chunk, compress: .auto,   compress_level: 3 } }
		'zstd1'  { cx.ChunkedEmitOptions{ chunk_size: chunk, compress: .always, compress_level: 1 } }
		'zstd3'  { cx.ChunkedEmitOptions{ chunk_size: chunk, compress: .always, compress_level: 3 } }
		'zstd19' { cx.ChunkedEmitOptions{ chunk_size: chunk, compress: .always, compress_level: 19 } }
		else     { error('unknown encoding token "${token}" — expected plain / auto / zstd1 / zstd3 / zstd19') }
	}
}

fn parse_hex_byte(s string) int {
	mut v := 0
	for c in s.bytes() {
		mut d := 0
		if c >= `0` && c <= `9` { d = int(c - `0`) }
		else if c >= `a` && c <= `f` { d = int(c - `a`) + 10 }
		else if c >= `A` && c <= `F` { d = int(c - `A`) + 10 }
		else { continue }
		v = (v << 4) | d
	}
	return v
}

// framed_bytes_from_hex turns a hex string (header bytes onward, no
// framing prefix) into a framed [u32 LE size][payload] buffer ready to
// hand to the decoder. The fixture hex starts at the CXCol magic.
fn framed_bytes_from_hex(hex string) []u8 {
	mut payload := []u8{cap: hex.len / 2}
	mut i := 0
	for i + 1 < hex.len {
		hi := hex_digit(hex[i])
		lo := hex_digit(hex[i + 1])
		payload << u8((hi << 4) | lo)
		i += 2
	}
	mut framed := []u8{cap: 4 + payload.len}
	sz := u32(payload.len)
	framed << u8(sz & 0xFF)
	framed << u8((sz >> 8) & 0xFF)
	framed << u8((sz >> 16) & 0xFF)
	framed << u8((sz >> 24) & 0xFF)
	framed << payload
	return framed
}

fn hex_digit(b u8) int {
	if b >= `0` && b <= `9` { return int(b - `0`) }
	if b >= `a` && b <= `f` { return int(b - `a`) + 10 }
	if b >= `A` && b <= `F` { return int(b - `A`) + 10 }
	return 0
}

// ── Simple JSON value equality (parse and compare) ────────────────────────────

fn json_equal(a string, b string) bool {
	va := parse_json_val(a.trim_space())
	vb := parse_json_val(b.trim_space())
	return json_vals_equal(va, vb)
}

type JVal = JNull | bool | f64 | string | []JVal | map[string]JVal

struct JNull {}

fn json_vals_equal(a JVal, b JVal) bool {
	return match a {
		JNull    { b is JNull }
		bool     { b is bool && (a as bool) == (b as bool) }
		f64      { b is f64 && (a as f64) == (b as f64) }
		string   { b is string && (a as string) == (b as string) }
		[]JVal   {
			if b !is []JVal { return false }
			ba := b as []JVal
			aa := a as []JVal
			if aa.len != ba.len { return false }
			for i in 0..aa.len {
				if !json_vals_equal(aa[i], ba[i]) { return false }
			}
			true
		}
		map[string]JVal {
			if b !is map[string]JVal { return false }
			am := a as map[string]JVal
			bm := b as map[string]JVal
			if am.len != bm.len { return false }
			for k, v in am {
				bv := bm[k] or { return false }
				if !json_vals_equal(v, bv) { return false }
			}
			true
		}
	}
}

struct JsonReader {
mut:
	src []u8
	pos int
}

fn parse_json_val(src string) JVal {
	mut r := JsonReader{ src: src.bytes(), pos: 0 }
	return r.read_val()
}

fn json_is_ws(b u8) bool {
	return b == ` ` || b == `\t` || b == `\n` || b == `\r`
}

fn (mut r JsonReader) skip_ws() {
	for r.pos < r.src.len && json_is_ws(r.src[r.pos]) { r.pos++ }
}

fn (mut r JsonReader) peek() u8 {
	if r.pos < r.src.len { return r.src[r.pos] }
	return 0
}

fn (mut r JsonReader) read_val() JVal {
	r.skip_ws()
	if r.pos >= r.src.len { return JVal(JNull{}) }
	b := r.peek()
	return match b {
		`"` { r.read_json_str() }
		`{` { r.read_json_obj() }
		`[` { r.read_json_arr() }
		`t` { r.pos += 4; JVal(true) }
		`f` { r.pos += 5; JVal(false) }
		`n` { r.pos += 4; JVal(JNull{}) }
		else { r.read_json_num() }
	}
}

fn (mut r JsonReader) read_json_str() JVal {
	r.pos++ // '"'
	mut s := []u8{}
	for r.pos < r.src.len {
		b := r.src[r.pos]
		if b == `"` { r.pos++; break }
		if b == `\\` {
			r.pos++
			if r.pos < r.src.len {
				esc := r.src[r.pos]
				r.pos++
				match esc {
					`n` { s << `\n` }
					`r` { s << `\r` }
					`t` { s << `\t` }
					`"` { s << `"` }
					`\\` { s << `\\` }
					else { s << `\\`; s << esc }
				}
			}
		} else {
			s << b
			r.pos++
		}
	}
	return JVal(s.bytestr())
}

fn (mut r JsonReader) read_json_obj() JVal {
	r.pos++ // '{'
	mut obj := map[string]JVal{}
	r.skip_ws()
	if r.pos < r.src.len && r.peek() == `}` { r.pos++; return JVal(obj) }
	for r.pos < r.src.len {
		r.skip_ws()
		key_val := r.read_val()
		key := if key_val is string { key_val as string } else { '' }
		r.skip_ws()
		if r.peek() == `:` { r.pos++ }
		val := r.read_val()
		obj[key] = val
		r.skip_ws()
		if r.peek() == `,` { r.pos++; continue }
		if r.peek() == `}` { r.pos++; break }
		break
	}
	return JVal(obj)
}

fn (mut r JsonReader) read_json_arr() JVal {
	r.pos++ // '['
	mut arr := []JVal{}
	r.skip_ws()
	if r.pos < r.src.len && r.peek() == `]` { r.pos++; return JVal(arr) }
	for r.pos < r.src.len {
		val := r.read_val()
		arr << val
		r.skip_ws()
		if r.peek() == `,` { r.pos++; continue }
		if r.peek() == `]` { r.pos++; break }
		break
	}
	return JVal(arr)
}

fn (mut r JsonReader) read_json_num() JVal {
	mut s := []u8{}
	for r.pos < r.src.len {
		b := r.src[r.pos]
		if b == `,` || b == `}` || b == `]` || json_is_ws(b) { break }
		s << b
		r.pos++
	}
	num_str := s.bytestr()
	if num_str == 'null' { return JVal(JNull{}) }
	if num_str == 'true' { return JVal(true) }
	if num_str == 'false' { return JVal(false) }
	// try as float
	fv := num_str.f64()
	if fv != 0.0 || num_str == '0' || num_str == '0.0' {
		return JVal(fv)
	}
	return JVal(f64(0))
}

// ── Hex helpers (out_data_bin_hex section type) ───────────────────────────────

// normalize_hex_text strips comments (` # ...`) and whitespace from a
// fixture's hex section, returning a lowercase contiguous hex string.
fn normalize_hex_text(s string) string {
	mut out := []u8{cap: s.len}
	for line in s.split_into_lines() {
		mut l := line
		// strip line-tail comments after a `#`
		if hash := l.index('#') {
			l = l[..hash]
		}
		for b in l.bytes() {
			if (b >= `0` && b <= `9`) || (b >= `a` && b <= `f`) {
				out << b
			} else if b >= `A` && b <= `F` {
				out << b + 32 // to lowercase
			}
		}
	}
	return out.bytestr()
}

fn bytes_to_hex(bytes []u8) string {
	hex_chars := '0123456789abcdef'.bytes()
	mut out := []u8{cap: bytes.len * 2}
	for b in bytes {
		out << hex_chars[(b >> 4) & 0x0F]
		out << hex_chars[b & 0x0F]
	}
	return out.bytestr()
}

// ── The suite pass ──────────────────────────────────────────────────────────

// is_program_eval_case reports whether a case is the PROGRAM-EVAL kind —
// `[in-code …]` evaluated by an interpreter — rather than the DOCUMENT kind
// this core judges (`[in-cx …]` / `[in-xml …]` / … parsed, then checked
// against out-ast / out-cx / out-hash-eq / …).
//
// This core has NO evaluator. Handed an eval fixture it used to answer
// anyway, and both answers were fiction (#1026): the `[in-cx …]` of such a
// case is scaffolding (`[empty]`, `[ignored]`), so it PARSES, and then
//   • a case with `[out-err …]` was scored against that parse — the parse
//     succeeded, so every one reported "expected error …, but parse
//     succeeded". That is the 25 authz reds: a runner artifact, not a defect.
//   • a case without one had no section this runner checks, so it ran ZERO
//     assertions and printed PASS. That is the worse half — 57 authz cases,
//     plus 10 still sitting inside conform-all's own suites (extended.cxd,
//     identity_hash.cxd) — green marks nobody earned.
//
// The fix is to answer NEITHER. These cases are counted and named as belonging
// to another lane, never as passes; the document runner refuses a suite made
// ENTIRELY of them, and `cx corpus` grades them in the program lane.
pub fn is_program_eval_case(t Case) bool {
	// RULED: D70 (a1) (cx-core-data#47): an invocation case — [cli-argv …] or
	// [exit-code …], with or without an [in-code …] program — is the program
	// lane's too; the document core refused [cli-argv] by name.
	return 'in_code' in t.sections || 'cli_argv' in t.sections || 'exit_code' in t.sections
}

// Options is what differs between the two callers of this core.
pub struct Options {
pub:
	// probe_exe is the executable that answers `--bounded-memory-probe` with
	// the cmp-005 gauge's two readings, in a process of its OWN (#1364, RULED
	// 1364-a). The document runner passes itself. '' — the `cx` binary, which
	// has no such entry — SKIPS a case carrying the gauge by name: running the
	// loop in-process is exactly the reading #1364 retired, because the ratio
	// of two process totals depends on everything the process did before it.
	probe_exe string
}

// Verdict is one case's line: what `report` prints and the exit status reads.
pub struct Verdict {
pub:
	id     string   // the line's name — the case id, plus ' ' + its title when titled
	status string   // 'pass' | 'fail' | 'advisory-red' | 'skip' | 'other-lane'
	note   string   // why a 'skip' / 'other-lane' row was not graded
	lines  []string // the failure detail of a 'fail' / 'advisory-red' row
	// us is the case's wall time in microseconds, measured inside the process
	// around the grading of that one case (start-up excluded), which
	// `cx corpus --times` prints (GAPS-1, cx-private#1813 §24); -1 for a row
	// that was not graded (skip, other-lane) or a lane that did not time it.
	us i64 = -1
}

// unfaithful_from_env reads CX_CORPUS_UNFAITHFUL='<case id>[, <case id>…] : <why>'
// — the cases THIS HOST cannot run faithfully, each with the one reason
// (cx-private#2038, the owner's ruling of 11-16: the x86-64 suite is read under
// Rosetta; a case the emulator cannot run faithfully — an exec failure lost in
// its vfork child, its own descriptors in every child — is listed with the
// reason and re-read when real hardware exists). The Linux step's x86-64 arm
// sets it from the checked-in list cx-private registry/unfaithful.cxd (one
// row per case: id, host, why), one LINE per entry; nothing else sets it. A
// listed case is reported SKIP with the reason, counted apart from pass and
// fail, never dropped from the log; its id stays enforced everywhere the
// variable is not set. In an entry the reason follows the FIRST ':' and may
// hold colons of its own; a blank line is nothing. Fail-loud: an entry with
// no reason, or a reason with no case id, is an error, never a
// silently-ignored variable (remediation register R3.9).
pub fn unfaithful_from_env() !map[string]string {
	mut out := map[string]string{}
	shape := "expected one '<case id>[, <case id>…] : <why>' per line (cx-private#2038)"
	for line in os.getenv('CX_CORPUS_UNFAITHFUL').split_into_lines() {
		raw := line.trim_space()
		if raw == '' {
			continue
		}
		i := raw.index(':') or {
			return error("CX_CORPUS_UNFAITHFUL '${raw}': no reason after a ':' — ${shape}")
		}
		why := raw[i + 1..].trim_space()
		if why == '' {
			return error("CX_CORPUS_UNFAITHFUL '${raw}': the reason after ':' is empty — ${shape}")
		}
		mut n := 0
		for part in raw[..i].split(',') {
			id := part.trim_space()
			if id == '' {
				continue
			}
			out[id] = why
			n++
		}
		if n == 0 {
			return error("CX_CORPUS_UNFAITHFUL '${raw}': no case id before ':' — ${shape}")
		}
	}
	return out
}

// unfaithful_verdict is the SKIP row of a case the list names, or none. The
// list holds case ids; a titled case's name is its id, a space, then its
// title, so the id before the first space is matched as well as the whole
// name. One row shape for every lane that reads the list (the document lane
// here, the verb's merge over the program lane's verdicts).
pub fn unfaithful_verdict(name string, unfaithful map[string]string) ?Verdict {
	why := unfaithful[name] or { unfaithful[name.all_before(' ')] or { return none } }
	return Verdict{
		id:     name
		status: 'skip'
		note:   'unfaithful on this host (${why})'
	}
}

// grade_cases judges every case of a suite, in order: the loop the document
// runner's `run_suite` ran, with its printing lifted into `report` so the verb
// can interleave these rows with the program lane's.
pub fn grade_cases(tests []Case, opts Options) []Verdict {
	unfaithful := unfaithful_from_env() or {
		eprintln('${err}')
		exit(2)
	}
	mut out := []Verdict{cap: tests.len}
	for t in tests {
		if is_program_eval_case(t) {
			// Not this lane's to judge — see is_program_eval_case. Named,
			// not silently dropped: an unrunnable case must stay visible.
			out << Verdict{
				id:     t.name
				status: 'other-lane'
				note:   '[in-code …] — evaluated by code_eval_fixtures_test.v'
			}
			continue
		}
		if skip := unfaithful_verdict(t.name, unfaithful) {
			// cx-private#2038: this host cannot run the case faithfully; the
			// reason is on the row, the case stays enforced elsewhere.
			out << skip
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
		if opts.probe_exe == '' && 'assert_streaming_write_bounded_memory' in t.sections {
			out << Verdict{
				id:     t.name
				status: 'skip'
				note:   'own-process memory gauge (#1364) — this binary has no --bounded-memory-probe process to run it in'
			}
			continue
		}
		sw := time.new_stopwatch()
		failures := run_test(t, opts)
		us := sw.elapsed().microseconds()
		if failures.len == 0 {
			out << Verdict{
				id:     t.name
				status: 'pass'
				us:     us
			}
		} else if t.gate == 'advisory' {
			// The gates.cxd model: an advisory case is the spec-first
			// frontier — its failures are RUN and REPORTED but do NOT
			// block the gate. Promotion to enforced is the
			// gate-progression control.
			out << Verdict{
				id:     t.name
				status: 'advisory-red'
				lines:  failures
				us:     us
			}
		} else {
			out << Verdict{
				id:     t.name
				status: 'fail'
				lines:  failures
				us:     us
			}
		}
	}
	return out
}

// report prints the graders' lines — `PASS <id>`, `FAIL <id>` with the detail
// indented under it, `SKIP <id> (…)`, `ADVISORY-RED <id>`, `OTHER-LANE <id>
// (…)` — then the one summary line per file, and answers whether no ENFORCED
// case failed. Under `quiet` only the failures and the summary print. Both
// the document runner and `cx corpus` print through it, so the two cannot
// drift apart in the shape a gate log is read by.
pub fn report(path string, vs []Verdict, quiet bool) bool {
	return report_timed(path, vs, quiet, false)
}

// ms_text renders a case time (microseconds) as milliseconds to one decimal,
// `12.3` — integer arithmetic, so the rendering never depends on a float
// format (GAPS-1, cx-private#1813 §24).
pub fn ms_text(us i64) string {
	u := if us < 0 { i64(0) } else { us }
	return '${u / 1000}.${(u % 1000) / 100}'
}

// report_timed is `report` with `cx corpus --times` (GAPS-1,
// cx-private#1813 §24, mirrors cx-home/cx-examples#17): under `times` every
// graded row — PASS, FAIL, ADVISORY-RED — ends with its in-process wall time,
// ` (<ms> ms)`, and the summary with the file's total over those rows,
// `, <ms> ms in cases`. A SKIP / OTHER-LANE row was not graded and carries
// none. Without `times` every line is byte-for-byte `report`'s.
pub fn report_timed(path string, vs []Verdict, quiet bool, times bool) bool {
	mut total_us := i64(0)
	mut pass := 0
	mut fail := 0
	mut skip := 0
	mut advisory_red := 0
	mut other_lane := 0
	for v in vs {
		match v.status {
			'other-lane' {
				other_lane++
				if !quiet {
					println('OTHER-LANE ${v.id} (${v.note})')
				}
			}
			'skip' {
				skip++
				if !quiet {
					println('SKIP ${v.id} (${v.note})')
				}
			}
			'pass' {
				pass++
				total_us += if v.us > 0 { v.us } else { 0 }
				if !quiet {
					println('PASS ${v.id}${time_suffix(v, times)}')
				}
			}
			'advisory-red' {
				advisory_red++
				total_us += if v.us > 0 { v.us } else { 0 }
				println('ADVISORY-RED ${v.id}${time_suffix(v, times)}')
				for l in v.lines {
					println('     ${l}')
				}
			}
			else {
				fail++
				total_us += if v.us > 0 { v.us } else { 0 }
				println('FAIL ${v.id}${time_suffix(v, times)}')
				for l in v.lines {
					println('     ${l}')
				}
			}
		}
	}
	adv := if advisory_red > 0 { ', ${advisory_red} advisory-red' } else { '' }
	ol := if other_lane > 0 { ', ${other_lane} other-lane' } else { '' }
	tot := if times { ', ${ms_text(total_us)} ms in cases' } else { '' }
	println('${path}: ${pass} passed, ${fail} failed, ${skip} skipped${adv}${ol}${tot}')
	return fail == 0
}

// time_suffix is a graded row's ` (<ms> ms)` under --times, '' otherwise. A
// row a lane did not time (us < 0) reads 0.0 rather than vanishing, so every
// graded line of a --times run has the one shape a reader parses.
fn time_suffix(v Verdict, times bool) string {
	return if times { ' (${ms_text(v.us)} ms)' } else { '' }
}

// ── What this core can judge ────────────────────────────────────────────────
//
// The section vocabulary `run_test` reads, stated once beside it. A branch
// added to `run_test` adds its key here, or the verb refuses the suites that
// use it — the loud direction.

// expectation_sections are the keys `run_test` CHECKS: at least one of them
// is what makes a case more than a parse.
const expectation_sections = ['out_cx', 'out_ast', 'out_xml', 'out_json', 'out_json_lossless',
	'out_yaml', 'out_yaml_lossless', 'out_toml', 'out_md', 'out_csv', 'out_tsv', 'out_psv',
	'out_canonical', 'out_hash', 'out_hash_eq', 'out_err', 'out_ast_bin_hex', 'out_data_bin_hex',
	'out_data_bin_plain_hex', 'expected_decode_error', 'assert_ast_bin_roundtrip',
	'assert_chunked_distinct_from_plain', 'assert_hash_compression_invariance',
	'assert_compressed_size_lt', 'assert_group_count', 'assert_group_row_counts',
	'assert_streaming_write_bounded_memory', 'repr_pair', 'sd_assert_hash_equal',
	'sd_assert_round_trip', 'sd_assert_flag_bit_1', 'sd_assert_ref_tag', 'sd_expected_emit_error',
	'sd_expected_decoded_cx', 'sd_decode_with_alt_schema', 'sd_expected_decode_error',
	'sv_assert_valid', 'sv_expected_codes', 'sv_expected_warn_codes', 'sv_expected_info_codes',
	'expect_messages']

// input_sections are the non-format inputs and the operands the checks read;
// every other `in_<x>` is a format claim `run_test` resolves through the codec
// registry and FAILS loudly when it names no text parser.
const input_sections = ['in_a', 'in_b', 'in_data_bin_hex', 'synth_table_rows', 'synth_table_schema',
	'schema_cxs', 'schema_cxs_a', 'schema_cxs_b', 'sd_ref_form', 'sd_name_hint']

// commentary_sections carry prose for the reader and are never graded by any
// runner.
const commentary_sections = ['doc', 'desc', 'note', 'why']

// deferred_sections are another lane's half of a case this core grades: the
// §9 pair family's Arrow lane (d) rides data_bin_arrow_run.v, whose build links
// libcx_arrow. The case is graded here on lanes a–c exactly as the document
// runner grades it; the caller says what it did not grade.
pub const deferred_sections = {
	'repr_pair_arrow': 'the Arrow lane (d) of the representation pair, graded by data_bin_arrow_run.v, which links libcx_arrow'
}

// kind_owners name the runner that owns a section this core does not read, so
// a refusal can say where the suite IS graded rather than only that it is not.
const kind_owners = {
	'expected_unified':       'the `cx diff` runner (diff_lint_conform.v)'
	'expected_summary':       'the `cx diff` runner (diff_lint_conform.v)'
	'expected_check':         'the `cx lint` runner (diff_lint_conform.v)'
	'expected_check_count':   'the `cx lint` runner (diff_lint_conform.v)'
	'expected_refusal':       'the `cx lint` runner (diff_lint_conform.v)'
	'expected_severity':      'the `cx lint` runner (diff_lint_conform.v)'
	'out_fmt':                'the `cx fmt` runner (fmt_conform.v)'
	'events':                 'the streaming-writer runner (streaming_write_run.v)'
	'expect_ok':              'the streaming-writer runner (streaming_write_run.v)'
	'expect_ok_contains':     'the streaming-writer runner (streaming_write_run.v)'
	'expect_err':             'the streaming-writer runner (streaming_write_run.v)'
	'expect_values':          'the Arrow runner (data_bin_arrow_run.v, which links libcx_arrow)'
	'expect_values_in':       'the Arrow runner (data_bin_arrow_run.v, which links libcx_arrow)'
	'expect_values_out':      'the Arrow runner (data_bin_arrow_run.v, which links libcx_arrow)'
	'arrow_children_formats': 'the Arrow runner (data_bin_arrow_run.v, which links libcx_arrow)'
	'arrow_chunk_lengths':    'the Arrow runner (data_bin_arrow_run.v, which links libcx_arrow)'
	'out_report':             'the namespace-migration grader (check_migrate_namespace_fixtures.cx)'
	'input_xml':              'the XPath 3.1 parity grader (check_xpath_parity_fixtures.cx)'
	'expect_saxon':           'the XPath 3.1 parity grader (check_xpath_parity_fixtures.cx)'
	'expect_diff':            'the XPath 3.1 parity grader (check_xpath_parity_fixtures.cx)'
	'source':                 'the code-diagram grader (check_code_diagram_fixtures.cx)'
	'expected':               'the code-diagram grader (check_code_diagram_fixtures.cx)'
	'cli_argv':               'the program lane (`cx corpus`), which runs the cx binary with that argv and asserts [exit-code …] beside [out-text …]/[out-err …] (RULED: D70 (a1), #1636)'
	'exit_code':              'the program lane (`cx corpus`), which runs the cx binary with the case\'s [cli-argv …] and asserts its exit code (RULED: D70 (a1), #1636)'
	'out_text':               'the program-eval lane, which needs an [in-code …] program to judge [out-text …] against'
	'out_multiset':           'the program-eval lane, which needs an [in-code …] program to judge [out-multiset …] against'
}

// section_spelling renders a section key the way the fixture spells it.
pub fn section_spelling(key string) string {
	// The loader renames three typed sections to their legacy keys; a refusal
	// names the section the way the FILE spells it (#1636, REFUTE-1 r06).
	src := match key {
		'sv_assert_valid' { 'expect-valid' }
		'sv_expected_codes' { 'expect-codes' }
		'sv_expected_warn_codes' { 'expect-warn-codes' }
		else { key.replace('_', '-') }
	}
	return '[${src} …]'
}

// kind_owner answers the runner that owns a section this core does not read,
// or '' when none is known.
pub fn kind_owner(key string) string {
	return kind_owners[key] or { '' }
}

// unread_sections answers the keys of a document case that this core does not
// read at all, sorted.
pub fn unread_sections(t Case) []string {
	mut out := []string{}
	for k, _ in t.sections {
		if k in expectation_sections || k in input_sections || k in commentary_sections
			|| k in deferred_sections {
			continue
		}
		if k.starts_with('in_') && k !in non_format_input_sections {
			continue // a format claim: run_test resolves it or fails the case loudly
		}
		out << k
	}
	out.sort()
	return out
}

// gradeable answers '' when this core can judge a DOCUMENT case, and otherwise
// why not. A case it cannot judge is one that would print PASS having checked
// nothing (#1127, #1134): a section the core never reads, no expectation it
// checks, or an `[in-a]`/`[in-b]` pair without the `[out-hash-eq …]` that is
// the only thing this core asks of a pair.
pub fn gradeable(t Case) string {
	unread := unread_sections(t)
	if unread.len > 0 {
		mut spelled := []string{}
		for k in unread {
			spelled << section_spelling(k)
		}
		return 'carries ${spelled.join(', ')}, which the document core does not read'
	}
	mut checks := 0
	for k, _ in t.sections {
		if k in expectation_sections {
			checks++
		}
	}
	if checks == 0 {
		return 'carries no expectation the document core checks'
	}
	if ('in_a' in t.sections || 'in_b' in t.sections) && 'out_hash_eq' !in t.sections {
		return 'is an [in-a …]/[in-b …] pair without [out-hash-eq …], the only thing the document core judges of a pair'
	}
	return ''
}

// refusal_lines answers the refusal a caller prints (then exits 2) when any
// DOCUMENT case of a suite is one this core cannot judge, or nothing when every
// one is. `grader` completes "a kind …" with who is refusing — the document
// runner, or `cx corpus` — and the lines name the file, up to five cases with the reason each, and
// the runner that owns the kind. One text for both callers, so a refusal reads
// the same wherever the file was handed in.
pub fn refusal_lines(path string, cases []Case, grader string) []string {
	mut refused := []string{}
	mut owners := []string{}
	for t in cases {
		if is_program_eval_case(t) {
			continue
		}
		why := gradeable(t)
		if why == '' {
			continue
		}
		refused << '${t.name} ${why}'
		for k in unread_sections(t) {
			owner := kind_owner(k)
			if owner != '' && owner !in owners {
				owners << owner
			}
		}
	}
	if refused.len == 0 {
		return []
	}
	mut out := ['${path}: REFUSED — ${refused.len} of its ${cases.len} cases are of a kind',
		'  ${grader}. Grading them would print PASS for checks nobody ran (#1134)',
		'  — not a verdict about the suite.', '']
	shown := if refused.len > 5 { 5 } else { refused.len }
	for line in refused[..shown] {
		out << '    ${line}'
	}
	if refused.len > shown {
		out << '    … and ${refused.len - shown} more'
	}
	if owners.len > 0 {
		out << ''
		out << '  Its lane is ${owners.join('; ')}.'
	}
	return out
}

// bounded_memory_probe — the cmp-005 loop, run in a process of its OWN (#1364,
// RULED 1364-a). Returns (baseline, stress): process memory after a
// gc_collect() each — the first after `warmup` row groups, the second after
// `stress` more. Not taken at 0 emits because the col-spec / writer state has
// not reached steady state: the first row group also exercises the GC's
// initial-large-allocation pattern. The parent divides the two and grades the
// fixture's cap; this function only measures.
// bounded_memory_probe_env — cx-core-data#42: the vgc knobs the V fork reads
// at start, pinned in the probe child's environment only. VGC_NEXT_GC_MB pins
// the pacer headroom (adaptation off: "collect about every N MB of growth",
// deterministically); VGC_HEADROOM_MB, VGC_MEMLIMIT_MB and VGC_GROW_GATE_PCT
// are pinned at their defaults so a caller's environment cannot move them.
pub const bounded_memory_probe_env = {
	'VGC_NEXT_GC_MB':    '8'
	'VGC_HEADROOM_MB':   '64'
	'VGC_MEMLIMIT_MB':   '2048'
	'VGC_GROW_GATE_PCT': '30'
}

fn bounded_memory_probe_env_prefix() string {
	mut keys := bounded_memory_probe_env.keys()
	keys.sort()
	mut parts := []string{}
	for k in keys {
		parts << '${k}=${bounded_memory_probe_env[k]}'
	}
	return 'env ' + parts.join(' ') + ' '
}

// bounded_memory_probe_unpinned answers the first pinned knob the CURRENT
// process does not carry at its pinned value, or '' — the probe child refuses
// to measure on an unpinned collector, so a parent that stops pinning reds
// instead of reading a box-dependent ratio (cx-core-data#42).
fn bounded_memory_probe_unpinned_err() ?string {
	u := bounded_memory_probe_unpinned()
	if u == '' {
		return none
	}
	return 'the collector is not pinned for the cmp-005 gauge: ${u} — the parent runner sets these in the probe child\'s environment (cx-core-data#42)'
}

pub fn bounded_memory_probe_unpinned() string {
	mut keys := bounded_memory_probe_env.keys()
	keys.sort()
	for k in keys {
		if os.getenv(k) != bounded_memory_probe_env[k] {
			return '${k}=${bounded_memory_probe_env[k]} (got `${os.getenv(k)}`)'
		}
	}
	return ''
}

pub fn bounded_memory_probe(schema_cx string, n_rows int, rows_per_group int, warmup int, stress int) !(u64, u64) {
	if unpinned := bounded_memory_probe_unpinned_err() {
		return error(unpinned)
	}
	doc := synth_table_document(schema_cx, n_rows)!
	if doc.elements.len != 1 || !doc.elements[0].is_element() {
		return error('synth doc must have one Element root')
	}
	el := doc.elements[0].element()
	td := el.table_opt() or { return error('synth doc root lacks :table') }
	col_spec := cx.col_spec_to_ast_bin_pub(td.cols)
	plain_body := cx.build_synthesized_plain_row_group(td.cols, rows_per_group)!
	// /dev/null write-only fd (macOS + Linux both expose it).
	mut devnull := os.open_file('/dev/null', 'wb')!
	defer {
		devnull.close()
	}
	mut w := cx.new_table_writer_fd(col_spec, devnull.fd)!
	for _ in 0 .. warmup {
		w.emit_row_group_payload(plain_body)!
	}
	gc_collect()
	baseline := runtime.used_memory()!
	for _ in 0 .. stress {
		w.emit_row_group_payload(plain_body)!
	}
	gc_collect()
	after := runtime.used_memory()!
	w.writer_close()!
	return baseline, after
}
