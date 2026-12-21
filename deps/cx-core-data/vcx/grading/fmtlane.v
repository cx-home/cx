// grading/fmtlane.v — the `cx fmt` suite core, one case at a time (RULED:
// RS-31, D55c; D56a).
//
// The per-case battery tests/runners/fmt/fmt_conform.v ran, moved unchanged
// the way #1631 moved the document runner's core (D55c into cx's
// `vcx/corpus/fmtlane`, D56a from there into this module), so both shipped
// `cx` binaries grade conformance/fmt.cxd with the SAME code the runner does.
// It drives cx.fmt_source — the program-faithful, fail-closed formatter
// behind `cx fmt FILE`, in Ring 0 since CR-9; the `code.fmt_source` this core
// called before D56a is an alias of it (code/program_fmt_ring0_alias.v), so
// the call is the same function — and enforces the formatting.md contract on
// every positive case:
//
//   1. byte-pinned output:  fmt(in_cx) == out_fmt (exact);
//   2. §1 purity:           cx_text_canonical(fmt(in_cx)) ==
//                           cx_text_canonical(in_cx) — same tree in,
//                           same tree out (presentation only). An input
//                           with NO data reading has no data tree to
//                           preserve and is outside the clause
//                           (formatting.md §7, RULED: 1391-a); the grade
//                           names it in `no_data`. A PROGRAM directive's
//                           PI payload is program source, compared by the
//                           program lane's guards rather than here
//                           (RULED: 1384-a, FMT-3);
//   3. §7 idempotence:      fmt(fmt(in_cx)) == fmt(in_cx);
//   4. §7 idempotence at the BYTE level (#980): fmt_source returns
//      UNTERMINATED text and the caller supplies the final newline
//      (`cx fmt`'s println, the LSP whole-document edit), so the SECOND
//      pass of `cx fmt FILE` is handed fmt(x) + '\n' — not fmt(x). The
//      real fixed-point obligation is therefore
//      fmt(fmt(x) + '\n') == fmt(x), compared BYTE-EXACTLY.
//
// Check 4 exists because checks 1–3 structurally cannot see a trailing
// newline: `strip_blank_edges` normalizes both sides of every comparison
// above (and the fixture loader strips the raw section's own edges), which
// is exactly how #980 — `cx fmt` appending one newline per pass, unbounded,
// on corpus/rosetta/21-fetch-csv-validate.cx — lived under a green lane.
//
// A case with out-err pins the fail-closed lane instead: fmt_source must
// refuse the input with an error containing the given code. Purity and
// idempotence are mechanical here (not per-case sections), so every new
// fixture added to fmt.cxd inherits the full invariant battery.
//
// A failure is the SUFFIX of the line the runner prints, `FAIL <name><suffix>`,
// so the runner's output is byte-identical to before the move.
module grading

import cx

// fmt_sections are the keys this core reads; fmt_checks the ones that make a
// case more than a run.
// fmt_mode — `[fmt-mode [# data #]]` grades the case under `cx fmt --data`
// (RULED: 1451-b, cx-core-data#43); absent, the default program lane.
pub const fmt_sections = ['in_cx', 'out_fmt', 'out_err', 'fmt_mode']
pub const fmt_checks = ['out_fmt', 'out_err']

// strip_blank_edges: the one copy in difflint.v (this core's own was byte for
// byte the same body).

// Grade is one case's verdict: the failure suffixes (empty = pass) and, when
// the input has no data reading, the reader's diagnostic (§1 purity is then
// outside the clause, RULED: 1391-a — named, never silent).
pub struct Grade {
pub:
	failures []string
	no_data  string
}

// purity_verdict answers §1 for one case. It returns the empty string when
// the input and the formatted output have the same canonical data text, the
// `purity_no_data` marker plus the reader's diagnostic when the INPUT has no
// data reading at all (RULED: 1391-a — outside the clause), and otherwise the
// failure line. It is a function so no verdict has to be carried out of an
// `or` block into a later read.
const purity_no_data = 'NO-DATA-READING '

fn purity_verdict(input string, out string) string {
	canon_in := cx.cx_text_canonical(input) or {
		return purity_no_data + err.msg().replace('\n', ' ')
	}
	canon_out := cx.cx_text_canonical(out) or {
		return 'the input HAS a data reading and the formatted output does not: ' +
			err.msg().replace('\n', ' ')
	}
	if canon_in != canon_out {
		// RULED: 1384-a, FMT-3 — a PROGRAM directive's PI payload is program
		// source, which the data reading carries as an opaque string; §1
		// compares its node, target and order, and the program lane's own
		// guards (canonical text, shape, comment inventory) verify the
		// payload. A `[?const]` whose map value the layout breaks (FMT-3's
		// break site between the entries of a map inside a directive's value)
		// changes that payload's bytes and nothing else; every other byte of
		// the canonical form is still compared exactly.
		if mi := canonical_masking_program_payloads(input) {
			if mo := canonical_masking_program_payloads(out) {
				if mi == mo {
					return ''
				}
			}
		}
		return 'canonical form changed\n before: ${canon_in.replace('\n', '\\n')}\n after:  ${canon_out.replace('\n', '\\n')}'
	}
	return ''
}

// canonical_masking_program_payloads is the strict canonical text of `src`
// with the payload of every processing instruction whose target is a
// registered PROGRAM directive emptied (RULED: 1384-a). Everything else —
// every node, every attribute, the PI's target and position — is the strict
// canonical form `cx_text_canonical` answers.
fn canonical_masking_program_payloads(src string) ?string {
	docs := cx.parse_stream(src) or { return none }
	mut parts := []string{cap: docs.len}
	for d in docs {
		mask_program_payloads(d.prolog)
		mask_program_payloads(d.elements)
		parts << cx.cx_text_canonical(cx.emit_cx(d)) or { return none }
	}
	return parts.join('\n---\n')
}

// mask_program_payloads empties, in place, the payload of every program
// directive PI among `nodes` and their descendants (the parsed documents are
// this grader's own; nothing else holds them).
fn mask_program_payloads(nodes []cx.Node) {
	for n in nodes {
		match n.kind() {
			.pi_node {
				mut pi := n.pi_node_mut()
				if pi.target in cx.directive_names {
					pi.data = ?string('')
				}
			}
			.element {
				mask_program_payloads(n.element().items)
			}
			.eval_directive_node {
				mask_program_payloads(n.eval_directive_node().items)
			}
			else {}
		}
	}
}

// fmt_lane_run is the formatter a case asks for: `cx fmt` (the program lane,
// cx.fmt_source) or `cx fmt --data` (cx.fmt_data_source_outcome, whose
// refusal is thrown here as fmt_source throws its own).
fn fmt_lane_run(input string, data_mode bool) !string {
	if !data_mode {
		return cx.fmt_source(input)
	}
	o := cx.fmt_data_source_outcome(input)!
	if r := o.refusal {
		return error(r.message)
	}
	return o.text
}

// grade_fmt judges one case from the loader's raw section bodies.
pub fn grade_fmt(sections map[string]string) Grade {
	input := strip_blank_edges(sections['in_cx'] or { '' })
	data_mode := strip_blank_edges(sections['fmt_mode'] or { '' }) == 'data'
	if 'out_err' in sections {
		expected_code := strip_blank_edges(sections['out_err'] or { '' })
		if out := fmt_lane_run(input, data_mode) {
			return Grade{
				failures: [': expected error containing "${expected_code}", got output: ${out}']
			}
		} else {
			// RULED: 1408-a — one grader. `fmt_source` REFUSES (throws), so
			// this is the R3.12 path with the document runners' extra pin:
			// the body's text must appear too. The THROWN half of that grader
			// is in Ring 0 since D56a (cx/out_err_thrown.v); `code` keeps the
			// value half and calls the same functions.
			if !cx.out_err_matches_thrown_strict(err.msg(), expected_code) {
				return Grade{
					failures: [': expected error containing "${expected_code}", got: ${err.msg()}']
				}
			}
			return Grade{}
		}
	}
	expected := strip_blank_edges(sections['out_fmt'] or { '' })
	out := fmt_lane_run(input, data_mode) or {
		return Grade{
			failures: [': fmt_source error: ${err.msg()}']
		}
	}
	mut failures := []string{}
	mut no_data := ''
	if strip_blank_edges(out) != expected {
		failures << ' (bytes):\n expected: ${expected.replace('\n', '\\n')}\n actual:   ${strip_blank_edges(out).replace('\n', '\\n')}'
	}
	// §1 purity — formatting never changes the data.
	pv := purity_verdict(input, out)
	if pv.starts_with(purity_no_data) {
		// RULED: 1391-a — AN INPUT WITH NO DATA READING IS OUTSIDE THE
		// CLAUSE, and `formatting.md` §7 now says so. #1391's boundary table
		// is exactly that class — a bracketed or collection value in
		// ATTRIBUTE position is program surface the data grammar refuses
		// (`cx-err:E211`) — and those documents FORMAT now. The skip is NAMED
		// by the caller and counted, never silent; every other check still
		// applies to these cases.
		no_data = pv[purity_no_data.len..]
	} else if pv != '' {
		failures << ' (purity): ${pv}'
	}
	// §7 idempotence — the formatted form is a fixed point.
	twice := fmt_lane_run(out, data_mode) or {
		failures << ' (idempotence): second fmt errored: ${err.msg()}'
		return Grade{
			failures: failures
			no_data:  no_data
		}
	}
	if strip_blank_edges(twice) != strip_blank_edges(out) {
		failures << ' (idempotence): fmt(fmt(x)) != fmt(x)'
	}
	// §7 idempotence at the BYTE level (#980) — the entry point's
	// termination contract, then the CLI/LSP round trip it implies.
	// Compared byte-exactly: strip_blank_edges is what hid the defect.
	if out.ends_with('\n') {
		failures << ' (termination): fmt_source returned TERMINATED text; the caller supplies the final newline, so a terminated return grows the file one line per pass (#980)'
	}
	cycled := fmt_lane_run(out + '\n', data_mode) or {
		failures << ' (cli-cycle): fmt of the written-back text errored: ${err.msg()}'
		return Grade{
			failures: failures
			no_data:  no_data
		}
	}
	if cycled != out {
		failures << ' (cli-cycle): fmt(fmt(x) + newline) != fmt(x)\n once:   |${out.replace('\n', '\\n')}|\n cycled: |${cycled.replace('\n', '\\n')}|'
	}
	return Grade{
		failures: failures
		no_data:  no_data
	}
}
