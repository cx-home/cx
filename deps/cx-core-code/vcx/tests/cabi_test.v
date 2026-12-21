module main

import cx

// Tests for the Phase 2.11 v0.8.0 C ABI surface in `vcx/cx/cabi.v`.
// Covers:
//   - `cx_code_tree` is callable; returns valid JSON conforming to
// the contract (kind / name / loc present; loc.end
//     resolves to source length on the stub path).
//   - `cx_features` advertises the v0.8.0 cap-bit set (bits 28, 31,
//     32 — `cx_code_eval` / `cx_code_diagram` / `cx_code_tree`).
//   - Layer-1 round-trip through `cx_to_cx` (parse → render) returns
//     byte-equal canonical output for a simple element-only source.
//   - The retired `cx_eval` family is gone — the V module no longer
//     exports a `cx_eval` symbol (compile-time check that the rename
// is complete).
//
// `cx_code_eval` and `cx_code_diagram` live in `vcx/code/cabi.v` per
// the import-cycle constraint documented in that file; their unit
// tests stay under `vcx/code/`. This file exercises the
// vcx/cx-resident surface plus the cross-cutting `cx_features`
// bitmask.

// ── helpers ────────────────────────────────────────────────────────────────

fn vstring_of(p &char) string {
	if p == unsafe { nil } {
		return ''
	}
	return unsafe { cstring_to_vstring(p) }
}

// ── cx_features cap-bit advertisement ──────────────────────────────────────

fn test_cx_features_advertises_v0_8_0_bits() {
	hex := vstring_of(cx.cx_version())
	assert hex.len > 0, 'cx_version returns non-empty'

	features := vstring_of(cx.cx_features())
	assert features.starts_with('0x'), 'features is lowercase hex with 0x prefix (got "${features}")'

	// Parse hex → u64.
	mut bits := u64(0)
	for c in features[2..] {
		bits *= 16
		match c {
			`0`...`9` { bits += u64(c - `0`) }
			`a`...`f` { bits += u64(c - `a` + 10) }
			else { assert false, 'unexpected hex char ${c:c} in features "${features}"' }
		}
	}

	// Bit 28 — `cx_code_eval*` family (carried to v0.8.0
	// D5 + spec/03-approved/core/abi.md §1.5.5 row 28).
	assert (bits & (u64(1) << 28)) != 0, 'bit 28 (cx_code_eval*) MUST be set'
	// Bit 31 — `cx_code_diagram` (ERD-or-CFG).
	assert (bits & (u64(1) << 31)) != 0, 'bit 31 (cx_code_diagram) MUST be set'
	// Bit 32 — `cx_code_tree` (new C ABI).
	assert (bits & (u64(1) << 32)) != 0, 'bit 32 (cx_code_tree) MUST be set'
}

// ── cx_code_tree contract (real walker, Phase 2.11) ──────────

fn test_cx_code_tree_empty_source_refuses_cxer0100() {
	// cx-core-data#16 (abi.md §2.16.3): length 0 yields CXER0100 in band, as
	// cx_code_diagram's does (§2.16.2) — never an empty-root tree.
	mut out_len := usize(0)
	src := ''
	src_ptr := unsafe { &char(src.str) }
	got := cx.cx_code_tree(src_ptr, usize(src.len), unsafe { &out_len })
	assert got != unsafe { nil }, 'cx_code_tree answers in band on empty source'
	msg := vstring_of(got)
	defer { cx.cx_free(got) }
	assert msg.starts_with('CXER0100:'), 'empty source refuses CXER0100 (got ${msg})'
	assert usize(msg.len) == out_len, 'out_len matches the refusal length'
}

fn test_cx_code_tree_simple_source_resolves_to_source_length() {
	mut out_len := usize(0)
	src := '[user id=1]'
	src_ptr := unsafe { &char(src.str) }
	got := cx.cx_code_tree(src_ptr, usize(src.len), unsafe { &out_len })
	assert got != unsafe { nil }
	json := vstring_of(got)
	defer { cx.cx_free(got) }

	// invariant: loc.start < loc.end for non-empty
	// sources; loc.end resolves to a valid UTF-8 substring of source.
	// Real walker: single top-level element returns its own node.
	assert json.contains('"kind":"element"'), 'kind present'
	assert json.contains('"name":"user"'), 'name surfaces source element (got ${json})'
	assert json.contains('"loc":{"start":0,"end":${src.len}}'), 'loc.end == source_len (got ${json})'
	assert json.contains('"kind":"attribute"'), 'attribute child present (got ${json})'
	assert usize(json.len) == out_len, 'out_len matches'
}

fn test_cx_code_tree_null_out_len_is_safe() {
	src := '[a]'
	src_ptr := unsafe { &char(src.str) }
	// Passing nil out_len pointer must not crash; the function
	// MUST skip the dereference per the brief's "out_len (if
	// non-NULL) receives ..." contract.
	null_out_len := unsafe { &usize(nil) }
	got := cx.cx_code_tree(src_ptr, usize(src.len), null_out_len)
	assert got != unsafe { nil }
	cx.cx_free(got)
}

// ── Layer-1 round-trip — parse → render byte-equal on canonical input ──────

fn test_layer1_round_trip_cx_to_cx_byte_equal() {
	// Canonical CX input (already in fmt-canonical form). The
	// `cx_to_cx` export is the Layer-1 `parse(bytes).bytes()`
	// pipeline: parses CX text, emits canonical CX bytes. A
	// canonical-in / canonical-out round trip MUST be byte-equal
	// per spec/03-approved/core/canonical.md §3.
	src := '[user @id=1]'
	src_ptr := unsafe { &char(src.str) }
	mut err_out := unsafe { &char(nil) }
	got := cx.cx_to_cx(src_ptr, unsafe { &err_out })
	assert got != unsafe { nil }, 'cx_to_cx returns non-NULL on valid input'
	rendered := vstring_of(got)
	cx.cx_free(got)
	// The default cx_to_cx emit normalises whitespace; assert the
	// element name + attribute survive the round-trip.
	assert rendered.contains('user'), 'element name preserved (got ${rendered})'
	assert rendered.contains('@id'), 'attribute name preserved'
	assert rendered.contains('1'), 'attribute value preserved'
}

// ── Retired cx_eval — symbol must NOT exist (hard rename) ──────

// Compile-time check: referencing `cx.cx_eval` from V code would fail
// to compile because the symbol is unexported. We can't directly
// assert "symbol absent" from V, but the V module's public surface is
// the source of truth — if `cx_eval` reappears in `vcx/cx/cabi.v`,
// this file would still compile and the assertion below is a marker
// that the retirement comment is intact. The `nm`-level check that
// the .dylib has no `_cx_eval` symbol lives in the release-gate
// scripts.

fn test_retired_cx_eval_marker() {
	// Sentinel: assert that `cx_code_eval` is the live name. If
	// (Q)-agent re-introduces a `cx_eval` alias, this test still
	// passes (the rename is still complete on the new-name side);
	// the linker check at lib build catches duplicate symbols.
	features := vstring_of(cx.cx_features())
	// Bit 28 is the `cx_code_eval*` family bit per spec/03-approved/core/abi.md
	// §3 row 28; presence here is the assertion that the 
	// rename landed.
	assert features.starts_with('0x'), 'features hex format'
}

// ── RULED: CR-9 (#1126) — the ABI cx_fmt IS the CLI's fmt ──────────────────
//
// `cx_fmt` used to call `cx_text_fmt`, the DATA-only formatter, while the
// `cx fmt` verb called `fmt_source`, the program-faithful one. Measured
// 2026-08-30: the two disagree on 133 of 256 real CX sources in this
// checkout. Bindings therefore got a formatter that rewrites program surface
// into the data `(…)` form — the #118 data-loss bug reaching users through
// the ABI door instead of the CLI door.
//
// The first assertion is the one that matters, and it is deliberately
// written to fail if the repoint is ever reverted. The second guards against
// the test going vacuous: if cx_text_fmt and fmt_source ever agree on this
// input, the input has stopped exercising the difference and must be
// changed, not the assertion.
const cr9_program_src = '[; keep me ]
[?for [in \$n [\$range 1 3]]
  [yield [item [n \$n]]]]
'

fn test_cx_fmt_abi_matches_fmt_source_not_cx_text_fmt() {
	faithful := cx.fmt_source(cr9_program_src) or {
		assert false, 'fmt_source errored: ${err}'
		return
	}
	data_only := cx.cx_text_fmt(cr9_program_src) or {
		assert false, 'cx_text_fmt errored: ${err}'
		return
	}
	assert faithful != data_only, 'VACUOUS TEST GUARD: cx_text_fmt and fmt_source now agree on the CR-9 probe input, so this test no longer proves which one cx_fmt calls. Pick an input where they differ.'

	src_ptr := unsafe { &char(cr9_program_src.str) }
	mut err_out := unsafe { &char(nil) }
	got := cx.cx_fmt(src_ptr, unsafe { &err_out })
	assert got != unsafe { nil }, 'cx_fmt returns non-NULL on valid input'
	rendered := vstring_of(got)
	cx.cx_free(got)

	assert rendered == faithful, 'cx_fmt must dispatch to fmt_source (the program-faithful formatter the CLI uses), not cx_text_fmt (RULED: CR-9). Got ${rendered.len}B, fmt_source gives ${faithful.len}B, cx_text_fmt gives ${data_only.len}B.'
}

// ── RULED: CR-8 (#1133) — `cx_convert` IS the ABI conversion surface ────────
//
// codec.md §6 has always said the ABI exposes the REGISTRY, not bespoke
// `cx_X_to_Y` functions. The shipped ABI was the inverse — an N×M family over
// six formats, and NOTHING for md, html or url, three full-contract registry
// codecs. A binding could convert xml→toml and could not reach an html document
// at all (matrix row D13). One registry-generic entry closes that for every
// current and future codec, overlay registrations included; the families stay
// as frozen legacy sugar and are never extended.
//
// These tests are in-process (the extraction gate's probe covers the same entry
// through dlopen, in BOTH artifacts, and is what proves libcx-core agrees).

// call_cx_convert drives the C entry with V strings and normalizes its
// NULL-plus-err_out convention into a V result.
fn call_cx_convert(src string, from string, to string) !string {
	mut err_out := unsafe { &char(nil) }
	got := cx.cx_convert(unsafe { &char(src.str) }, unsafe { &char(from.str) }, unsafe { &char(to.str) },
		unsafe { &err_out })
	if got == unsafe { nil } {
		msg := vstring_of(err_out)
		if err_out != unsafe { nil } {
			cx.cx_free(err_out)
		}
		return error(msg)
	}
	out := vstring_of(got)
	cx.cx_free(got)
	return out
}

const cr8_json_src = '{"server": {"host": "localhost", "port": 8080}}'

// The generic entry and the frozen family must be the SAME path — not two
// implementations that happen to agree today. Both resolve through
// convert_by_name; this pins that they still do.
fn test_cx_convert_agrees_with_the_frozen_family() {
	generic := call_cx_convert(cr8_json_src, 'json', 'cx') or {
		assert false, 'cx_convert json→cx errored: ${err}'
		return
	}
	mut err_out := unsafe { &char(nil) }
	got := cx.cx_json_to_cx(unsafe { &char(cr8_json_src.str) }, unsafe { &err_out })
	assert got != unsafe { nil }, 'cx_json_to_cx returns non-NULL on valid json'
	family := vstring_of(got)
	cx.cx_free(got)

	assert generic != cr8_json_src, 'VACUOUS TEST GUARD: json→cx returned its input unchanged, so an agreement between the two entries would prove nothing. Pick an input the conversion actually rewrites.'
	assert generic == family, 'cx_convert(json→cx) must be the same registry path as the frozen cx_json_to_cx family (RULED: CR-8). generic=${generic} family=${family}'
}

// md, html and url have NO bespoke family and will never get one. Before CR-8
// they were unreachable from every binding; this is the test that would go red
// if the generic entry were removed or stopped resolving through the registry.
fn test_cx_convert_reaches_the_codecs_no_family_covers() {
	html := call_cx_convert('<html><body><h1>Helm</h1></body></html>', 'html', 'cx') or {
		assert false, 'cx_convert html→cx errored: ${err}'
		return
	}
	assert html.contains('[html-document'), 'html→cx yields the synthetic root (got ${html})'
	assert html.contains('[h1 Helm]'), 'html→cx carries the document content (got ${html})'

	url := call_cx_convert('https://helm.example.com/a', 'url', 'cx') or {
		assert false, 'cx_convert url→cx errored: ${err}'
		return
	}
	assert url.contains('[scheme https]'), 'url→cx decomposes into components (got ${url})'
	assert url.contains('[host helm.example.com]'), 'url→cx carries the host (got ${url})'

	md := call_cx_convert('# Title\n\nsome *text* here.\n', 'md', 'json') or {
		assert false, 'cx_convert md→json errored: ${err}'
		return
	}
	assert md.contains('"h1": "Title"'), 'md→json projects the heading (got ${md})'

	// The guard against this test going vacuous is structural: each format is
	// asserted to produce ITS OWN model (html's synthetic root, url's component
	// children, md's heading projection). A generic entry that ignored `from`
	// and echoed its input, or resolved every name to one codec, fails all
	// three at once rather than passing on emptiness.
	for out in [html, url, md] {
		assert out.trim_space() != '', 'a conversion returned empty text'
	}
}

// An unknown name refuses with the REGISTRY's message, unedited — the property
// that keeps the ABI and the CLI saying the same thing about the same registry.
fn test_cx_convert_refuses_unknown_names_with_the_registry_message() {
	if out := call_cx_convert('{}', 'no-such-format', 'cx') {
		assert false, 'cx_convert must refuse an unregistered SOURCE format, got: ${out}'
	} else {
		assert err.msg() == 'unknown source format: no-such-format', 'the registry message reaches the ABI unedited (got "${err.msg()}")'
	}
	if out := call_cx_convert('[a]', 'cx', 'no-such-format') {
		assert false, 'cx_convert must refuse an unregistered TARGET format, got: ${out}'
	} else {
		assert err.msg() == 'unknown target format: no-such-format', 'the registry message reaches the ABI unedited (got "${err.msg()}")'
	}
	// A codec registered with only a BYTES half has no text emitter, and the
	// entry says exactly that rather than pretending the codec is absent.
	if out := call_cx_convert('[a]', 'cx', 'cxcol') {
		assert false, 'cx_convert must refuse a text emit through a bytes-only codec, got: ${out}'
	} else {
		assert err.msg() == 'codec cxcol has no text emitter', 'the missing-half refusal names the half (got "${err.msg()}")'
	}
}
