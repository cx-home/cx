module code

import cx
import strings

// program_fmt_ring0_alias.v — RULED: CR-9 (#1126).
//
// The fmt cone (program_emit.v + program_fmt.v) moved to RING 0. Its two
// public entry points keep their `code.`-qualified spellings here so that
// every existing caller — the LSP's whole-document format, the `cx fmt`
// verb, the fmt conformance runner, the dispatcher bridge in
// lower_to_cx_node.v, program_xml.v's round-trip, eval.v's source
// round-trip, and ~40 test call sites — compiles unchanged. Same shape as
// W1's flatten_node alias.
//
// These are ALIASES, not a second implementation: there is exactly one fmt
// in the tree, and both the CLI (`cx fmt`, both profiles) and the C ABI
// (`cx_fmt`) resolve to it. That single-definition property is the whole
// point of the move — the CLI and the ABI used to disagree on 133 of 256
// real sources because each had picked a different formatter.

// fmt_source formats CX source text safely: lossless for data, faithful for
// programs, never corrupting. Returns UNTERMINATED text — the caller supplies
// the final newline (#980). See cx.fmt_source for the full contract.
pub fn fmt_source(input string) !string {
	return cx.fmt_source(input)!
}

// program_node_to_source emits the canonical CX-source surface for a
// ProgramNode. See cx.program_node_to_source for the round-trip contract.
pub fn program_node_to_source(node cx.ProgramNode) string {
	return cx.program_node_to_source(node)
}

// ── Ring-1-internal aliases ───────────────────────────────────────────────
//
// Two helpers of the moved cone have callers that STAY in Ring 1, so they
// are exported from `cx` and re-spelled here unqualified. They are not part
// of the `code` module's public surface (no `pub`), exactly as before the
// move.

// prog_canon is the fail-closed program-parse oracle both migration sweeps
// (let_collapse.v, predicate_migrate.v) check their rewrites against.
fn prog_canon(input string) ?string {
	return cx.prog_canon(input)
}

// emit_path_predicate renders an `.expr` path predicate; ast_json.v's
// path_predicate_render is the Ring-1 caller.
fn emit_path_predicate(mut b strings.Builder, p cx.ProgramPathPredicate) {
	cx.emit_path_predicate(mut b, p)
}
