module cx

import strings

// program_emit.v — ProgramNode → CX source-text emitter (Phase 2.13 +
// dispatcher-integration bridge for Z79f).
//
// RULED: CR-9 (#1126) — this file lives in RING 0. It is an EMITTER of
// program forms, not an evaluator: its whole dependency cone is `cx` +
// `strings` (measured), and partition §2 already places the never-forked
// program grammar here, so the `code` module was an accident of file
// placement rather than a ring boundary. `cx fmt` is backed by
// `fmt_source` (program_fmt.v), which needs this emitter as its canonical
// PROGRAM form — keeping the pair in Ring 1 is what made the data profile
// unable to carry a truthful `fmt` verb (CR-7) and what let the ABI
// `cx_fmt` and the CLI `cx fmt` disagree on 133 of 256 real sources.
// Ring-1 aliases (`vcx/code/program_fmt_ring0_alias.v`) keep every
// existing `code.`-qualified caller compiling unchanged.
//
// The output is canonical CX surface that re-parses to a `ProgramNode`
// `.eq()`-equal to the input (the round-trip identity property). The
// dispatcher integration of the standalone `[?match]` / `[?modify]`
// evaluators no longer round-trips through this emitter — it lowers
// the `ProgramDirective` directly to `MatchNode` / `ModifyNode`
// via `vcx/code/lower_to_cx_node.v` (the source round-trip + second
// cx-data parser were removed when the surface moved to clause form).
//
// Cross-references:
//   - `vcx/cx/path_renderer.v` (Phase 2.9): PathNode → text. This file
//     adopts the same conventions for ProgramPathExpr emission.
//   - `vcx/code/code_diagram.v` (Phase 2.10): program AST visualisation.
//   - `vcx/code/render.v`: Node → text (program *value* renderer).
//     Distinct surface — this file renders *AST*, that one renders
//     evaluated *values*.
//   - `cx-core-code:spec/03-approved/core/code.md §5–§10`: surface syntax for program nodes.
//   - `spec/03-approved/core/canonical.md §2.12`: canonical-form rules (this emitter
//     adapts the path-step shape from §2.12).
//
// Round-trip contract: every ProgramNode that the parser produces
// MUST round-trip through `program_node_to_source` then back via
// `code.parse(...)` to an `.eq()`-equal ProgramNode for the variants
// reachable in `[?match]` / `[?modify]` slot positions (the dispatcher
// integration surface). Variants reachable only through unusual
// surface (e.g. `Program` block lit, `ProgramWildcard` outside pattern
// body, `ProgramForComp` with full clause vocabulary) emit canonical
// text but may not be exhaustively round-trip pinned at Phase 2.13 —
// they are emitted with shape preservation pending full 
// graft. See `vcx/tests/v08_program_emit_test.v` for the round-trip
// suite.

// ── The emit buffer, and the layout pass's span table ────────────────────────
//
// RULED 1058-T1.2: the canonical form and the width-bounded layout are ONE
// emitter, not two, and the canonical form is that emitter at width =
// unbounded. `Emitter` is what carries the second width's only extra state —
// where each node's bytes landed — so that the layout can measure a subtree
// without re-rendering it. See program_layout.v for the rules and the cost
// argument; recording is OFF for every existing caller, which is why
// `program_node_to_source` is byte-identical to its pre-layout self by
// construction rather than by test.

// NodeSpan is one ProgramNode's byte range in the flat buffer, plus the
// pre-order index of the node that enclosed it. `end` is -1 until the span
// closes.
struct NodeSpan {
mut:
	start  int
	end    int
	parent int
	// src_off — where this layout unit began in the SOURCE, or -1 when
	// unknown. #1320 wave 2 needs it to decide which interior comments belong
	// before which break site, and the source offset is the only thing that
	// can answer that: the flat buffer has no comments in it at all (RULED
	// 1320-A keeps the inventory off the AST so `program_node_to_source`
	// cannot reach it).
	//
	// A CLAUSE span has no position of its own — a `[?match]` clause is a
	// labeled-slot run, not a node — so it inherits the minimum of its
	// children in `resolve_span_src_offs`. Two ProgramNode variants
	// (ProgramWildcard, ProgramSliceAccess) return a zero Position from
	// `program_node_position`, and a zero Position means UNKNOWN rather than
	// offset 0, which is this file's existing convention.
	src_off int = -1
	// src_body / src_end — where this unit's BODY begins in the source and
	// where the unit ENDS, or -1 when unknown. Recorded for a `[?def]` span
	// only (#1058 T1.9, RULED 1058-T1.9-a), whose captured raw span makes
	// both exact. They let the layout place a comment on the first line of a
	// def body and one trailing its last statement, force the def to break
	// for a comment inside its single child, and refuse a comment that sits
	// in the verbatim clause region (RULED 1318-A) instead of relocating it.
	src_body int = -1
	src_end  int = -1
	// src_limit — the source offset just past this span's SUBTREE, or -1 when
	// the layout did not resolve one. Unlike `src_end` it is not recorded by
	// the emitter (only a `[?def]`'s captured raw span makes an end exact);
	// it is reconstructed top-down in `resolve_span_src_limits` from the
	// sibling that follows, which is what a comment-placement decision
	// actually needs: "is the next unplaced comment inside me?" (#1436).
	src_limit int = -1
}

struct Emitter {
mut:
	sb strings.Builder
	// src_base is added to every recorded source offset. A `[?def]` body is
	// re-parsed from the def's captured SUBSTRING, so its nodes' positions
	// are body-relative; the comment inventory is file-absolute. Without the
	// rebase no def-interior comment could ever match a break site (#1058
	// T1.9). src_hidden records offsets as unknown while a body whose own
	// absolute position is unknown is emitted.
	src_base   int
	src_hidden bool
	// record — set only by the layout entry. When false `enter` / `leave`
	// are one branch each and the table stays empty, so the canonical form
	// pays nothing for the layout's existence.
	record bool
	spans  []NodeSpan
	stack  []int
}

fn new_emitter(cap int, record bool) Emitter {
	return Emitter{
		sb:     strings.new_builder(cap)
		record: record
	}
}

@[inline]
fn (mut e Emitter) write_string(s string) {
	e.sb.write_string(s)
}

@[inline]
fn (mut e Emitter) write_u8(c u8) {
	e.sb.write_u8(c)
}

fn (mut e Emitter) str() string {
	return e.sb.str()
}

// enter opens a span for the CLAUSE about to be emitted and returns its
// pre-order index, or -1 when not recording. A clause carries no source
// position of its own; it inherits one from its children.
fn (mut e Emitter) enter() int {
	return e.open_span(-1)
}

// enter_at opens a span for a ProgramNode, recording where it began in the
// source. A zero Position means UNKNOWN (this file's convention), not 0.
fn (mut e Emitter) enter_at(pos Position) int {
	return e.open_span(if pos.line == 0 || e.src_hidden { -1 } else { pos.offset + e.src_base })
}

fn (mut e Emitter) open_span(src_off int) int {
	if !e.record {
		return -1
	}
	idx := e.spans.len
	e.spans << NodeSpan{
		start:   e.sb.len
		end:     -1
		parent:  if e.stack.len > 0 { e.stack.last() } else { -1 }
		src_off: src_off
	}
	e.stack << idx
	return idx
}

// leave closes the span `enter` returned.
//
// A span is a LAYOUT UNIT, not necessarily a ProgramNode. `emit_program_node`
// opens one per node, and each directive CLAUSE emitter opens one per clause,
// because a clause is not a node: the parser flattens `[?match]`'s
// `[case P [where G] R]` and `[?for]`'s `[in …] [where …] [yield …]` into
// labeled-slot runs / ProgramForClause structs, and each emitter above is that
// run's exact inverse. Recording only nodes leaves the gap between two clauses
// spelled `] [where [` — not whitespace — so the layout finds NO break site
// and the whole `[?for]` stays on one unbounded line, which is exactly what
// #1058 T1.2 reported. The clause separator is written OUTSIDE the span, so
// the gap between two clauses is one space and the layout's
// whitespace-for-whitespace substitution applies to clauses unchanged.
fn (mut e Emitter) leave(idx int) {
	if idx < 0 {
		return
	}
	e.spans[idx].end = e.sb.len
	e.stack.delete_last()
}

// ── Public entry ──────────────────────────────────────────────────────────────

// program_node_to_source emits the canonical CX-source surface for a
// ProgramNode. The output round-trips through `code.parse` to an
// `.eq()`-equal ProgramNode for every node the parser produces
// (Phase 2.13 scope: `[?match]` + `[?modify]` slot variants).
pub fn program_node_to_source(node ProgramNode) string {
	// Width = unbounded (see program_layout.v). Nothing fits-checks when
	// nothing can overflow, so these are the same bytes this function has
	// always produced — the flat pass with recording off.
	mut b := new_emitter(64, false)
	emit_program_node(mut b, node)
	return b.str()
}

// emit_program_node dispatches on the ProgramNode sum-type variant.
//
// It is also the ONE place the layout's span table is written (#1058 T1.2):
// every node the emitter renders passes through here, including every
// recursive descent, so recording the buffer offset on the way in and on the
// way out yields each node's byte range in pre-order together with its
// enclosing node — the whole structure the layout pass needs, from a single
// hook rather than from a width parameter threaded through 30 helpers.
fn emit_program_node(mut b Emitter, node ProgramNode) {
	span := b.enter_at(program_node_position(node))
	match node {
		Program          { emit_program(mut b, node) }
		ProgramBinding   { emit_program_binding(mut b, node) }
		ProgramCall      { emit_program_call(mut b, node) }
		ProgramPattern   { emit_program_pattern(mut b, node) }
		// PS-1 (#886): the postfix step run on a directive / for-comp /
		// literal / slice-literal RESULT emits glued to the closing
		// bracket, exactly as the parser requires — one emission
		// (emit_path_steps), shared with bindings and the CRS-1 calls.
		// A step-less node appends zero bytes.
		ProgramDirective {
			emit_program_directive(mut b, node)
			emit_path_steps(mut b, node.path())
		}
		ProgramForComp {
			emit_program_for_comp(mut b, node)
			emit_path_steps(mut b, node.path)
		}
		ProgramLiteral {
			emit_program_literal(mut b, node)
			emit_path_steps(mut b, node.path())
		}
		ProgramPathExpr  { emit_program_path_expr(mut b, node) }
		ProgramSliceAccess { emit_program_slice_access(mut b, node) }
		ProgramSliceLiteral {
			emit_program_slice_literal(mut b, node)
			emit_path_steps(mut b, node.path)
		}
		ProgramWildcard  { emit_program_wildcard(mut b, node) }
	}
	b.leave(span)
}

// ── Program (top-level wrapper) ──────────────────────────────────────────────

fn emit_program(mut b Emitter, p Program) {
	emit_program_node(mut b, p.body)
}

// ── ProgramBinding — `$ident(path)?` ────────────────────────────────────────

fn emit_program_binding(mut b Emitter, n ProgramBinding) {
	// #1149: the two PATTERN markers ride on the binding and were dropped, so an
	// AST → source round-trip silently changed meaning — `*$r` (rest, [140f])
	// came back as a fixed item and `$n::int` ([140g]) lost its kind test. The
	// Tier-2 identity emitter (code_identity.v emit_binding) already marks
	// both; this emitter now spells them.
	if n.is_rest() {
		b.write_string('*')
		// GAPS-2 (#1819 §15): the anonymous rest is spelled `*_`.
		if n.name == '_' {
			b.write_string('_')
			if n.type_test() != '' {
				b.write_string('::')
				b.write_string(n.type_test())
			}
			return
		}
	}
	b.write_string('\$')
	b.write_string(n.name)
	emit_path_steps(mut b, n.path())
	if n.type_test() != '' {
		b.write_string('::')
		b.write_string(n.type_test())
	}
}

// emit_path_steps emits a [135a] step run — shared by binding paths and
// the CRS-1 call-result postfix (emit_program_call), so the two surfaces
// stay ONE emission.
fn emit_path_steps(mut b Emitter, path []ProgramPathStep) {
	for step in path {
		// #925 (PYE-1a/1b): a computed step spells its binding — `.$k`,
		// `/$k`, `//$k`, `@$k` — shared by every arm below.
		cname := if step.computed_name != '' { '\$' + step.computed_name } else { '' }
		match step.kind {
			.child {
				b.write_string('/')
				// A kind test replaces the name outright ([131b]); its
				// spelling keeps its parens per canonical.md §2.12.4.
				b.write_string(if step.kind_test != .none {
					step.kind_test.spelling()
				} else if cname != '' {
					cname
				} else {
					step.name
				})
			}
			.attr {
				b.write_string('@')
				b.write_string(if cname != '' { cname } else { step.name })
			}
			.member {
				b.write_string('.')
				b.write_string(if cname != '' { cname } else { step.name })
			}
			.wildcard_children {
				b.write_string('/*')
			}
			.descendant {
				b.write_string('//')
				b.write_string(if step.kind_test != .none {
					step.kind_test.spelling()
				} else if cname != '' {
					cname
				} else {
					step.name
				})
			}
			.descendant_wildcard {
				b.write_string('//*')
			}
			.parent {
				b.write_string('/..')
			}
		}
		for pred in step.predicates {
			// Full predicate emission — the emitted source is REPARSED by
			// the dispatcher bridges (match/modify), so the informational
			// `[expr]` label placeholder is not acceptable here; a general
			// body must round-trip ([159]).
			emit_path_predicate_into(mut b, pred)
		}
	}
}

// ── ProgramCall — `name(args) [? | !]?` ─────────────────────────────────────

fn emit_program_call(mut b Emitter, n ProgramCall) {
	// Partial-application hole sentinel — emits as the bare `_`.
	if n.name == program_hole_name {
		b.write_string('_')
		return
	}
	// LETD-1 (#1810 §6): a [?let] destructuring clause `[= PATTERN value]`.
	if n.name == program_let_destructure_name && n.args().len == 2 {
		b.write_string('[= ')
		emit_program_node(mut b, n.args()[0])
		b.write_string(' ')
		emit_program_node(mut b, n.args()[1])
		b.write_string(']')
		return
	}
	// cx-core-code#199: a call whose head is an expression, `[[EXPR] ARG …]`
	if n.name == program_apply_name && n.args().len >= 1 {
		b.write_string('[')
		emit_program_node(mut b, n.args()[0])
		for i in 1 .. n.args().len {
			b.write_string(' ')
			if i < n.arg_labels().len && n.arg_labels()[i].len > 0 {
				b.write_string(n.arg_labels()[i])
				b.write_string('=')
			}
			emit_program_node(mut b, n.args()[i])
		}
		b.write_string(']')
		if n.fallible() {
			b.write_string('?')
		} else if n.must_succeed() {
			b.write_string('!')
		}
		emit_path_steps(mut b, n.path())
		return
	}
	// GAPS-1 (#1810 §12): the spread of a computed value — `*EXPR`, glued.
	if n.name == program_spread_name && n.args().len == 1 {
		b.write_string('*')
		emit_program_node(mut b, n.args()[0])
		return
	}
	// Bare reference (function VALUE, e.g. a [?pipe] stage) — no call.
	if !n.explicit_call() && n.args().len == 0 {
		b.write_string(n.name)
		return
	}
	// Head-dispatch `[$name arg …]` — the ONLY call surface (code.md
	// §6.3); the paren-call emission this replaces was retired with
	// grammar [132]–[134].
	b.write_string('[\$')
	b.write_string(n.name)
	for i, a in n.args() {
		b.write_string(' ')
		if i < n.arg_labels().len && n.arg_labels()[i].len > 0 {
			b.write_string(n.arg_labels()[i])
			b.write_string('=')
		}
		emit_program_node(mut b, a)
	}
	b.write_string(']')
	if n.fallible() {
		b.write_string('?')
	} else if n.must_succeed() {
		b.write_string('!')
	}
	// Call-result postfix steps (RULED CRS-1) — emitted byte-adjacent to
	// the closing `]` / postfix, exactly as the parser requires.
	emit_path_steps(mut b, n.path())
}

// ── ProgramPattern — structural shape match per §5 ──────────────────────────

fn emit_program_pattern(mut b Emitter, p ProgramPattern) {
	b.write_string('[')
	// Head per ProgramPatternHeadKind. `bind` lives on the head; emitted
	// trailing the head selector with a space, then the optional `:direct`,
	// then attrs, then body items.
	match p.head.kind {
		.named      { b.write_string(p.head.value) }
		.wildcard   { b.write_string('*') }
		.deep       { b.write_string('**') }
		.type_guard {
			b.write_string(':')
			b.write_string(p.head.value)
		}
	}
	if p.head.bind != '' {
		// A Name head's bind is GLUED (`[err$e]`, grammar [126a]): spaced, it
		// re-reads as a body item — under PCHLD-1 the CHILD, not the element
		// — so `cx fmt` must keep the glue (the fmt sweep's head-bind reds).
		if p.head.kind == .named {
			b.write_string('\$')
		} else {
			b.write_string(' \$')
		}
		b.write_string(p.head.bind)
	}
	if p.direct {
		b.write_string(' :direct')
	}
	for a in p.attrs {
		b.write_string(' ')
		emit_pattern_attr(mut b, a)
	}
	for it in p.body {
		b.write_string(' ')
		emit_program_node(mut b, it)
	}
	b.write_string(']')
}

fn emit_pattern_attr(mut b Emitter, a ProgramPatternAttr) {
	match a.kind {
		.existence {
			b.write_string('@')
			b.write_string(a.name)
		}
		.absence {
			b.write_string('@!')
			b.write_string(a.name)
		}
		.equality {
			b.write_string('@')
			b.write_string(a.name)
			b.write_string('=')
			if v := a.value {
				emit_program_node(mut b, v)
			}
		}
		.comparison {
			b.write_string('@')
			b.write_string(a.name)
			b.write_string(a.op)
			if v := a.value {
				emit_program_node(mut b, v)
			}
		}
		.type_test {
			b.write_string('@')
			b.write_string(a.name)
			b.write_string('::')
			b.write_string(a.type_name)
		}
		.rest {
			// `@* $a` — the attribute rest (grammar [126d]; RULED: 1270-Q1).
			b.write_string('@* $')
			b.write_string(a.bind)
		}
	}
}

// ── ProgramWildcard — `*` / `**` in body position ───────────────────────────

fn emit_program_wildcard(mut b Emitter, w ProgramWildcard) {
	if w.deep {
		b.write_string('**')
	} else {
		b.write_string('*')
	}
}

// ── ProgramDirective — `[?name slot+]` ──────────────────────────────────────
//
// Universal directive shape. Slots emit in source order; positional
// slots are bare, labeled slots get a `:label ` prefix. The 39
// directives are all valid `n.name` values.
//
// Special-form parsers in `parser.v` reshape some directives before
// storing them as a ProgramDirective. To round-trip cleanly, the
// emitter MUST reverse that reshape:
//
//   - `[?let]`  : parsed as slots `:bind STRING_LIT :value EXPR :body EXPR`
//                 but the parser only accepts the surface
//                 `[?let $name = expr :in body]`. Emit the surface form.
//   - `[?modify]`: action slots have heterogeneous arities. Emit each
//                  action with its action-specific operand convention.
//   - `[?match]`: `:else` slots carry a placeholder bool that's invalid
//                 in re-parse position; suppress it.
// module_directive_raw returns the verbatim source span
// `parse_module_directive` captured for a `[?def]` / `[?lib]` / `[?const]`,
// or none when this directive is not one of them (or was synthesised without
// the carrier slot).
fn module_directive_raw(d ProgramDirective) ?string {
	if d.name != 'def' && d.name != 'lib' && d.name != 'const' {
		return none
	}
	if d.slots().len != 1 || d.slots()[0].kind != .labeled || d.slots()[0].label != 'raw-source' {
		return none
	}
	v := d.slots()[0].value
	if v is ProgramLiteral {
		if v.kind == .string_lit {
			return v.str_val()
		}
	}
	return none
}

// emit_module_directive renders a `[?def]` / `[?lib]` / `[?const]` from the
// verbatim span the parser captured, and reports whether it handled the node.
//
// RULED 1318-A. These three directives get no structural PROGRAM parse:
// `parse_module_directive` captures the span and defers the structural read to
// the module loader (`parse_def` / `parse_lib` / `parse_const`) so there is one
// module-directive grammar rather than two. But the generic labeled-slot path
// below then rendered the carrier as the RETIRED colon-slot spelling
// `[?def :raw-source "…"]`, which re-parses to a DIFFERENT span — so the
// emitter was not a fixed point, `faithful_program_fmt` fell back to the
// source, and `cx fmt` was a silent no-op on every file containing one.
// Measured: 0 of 153 def-bearing files in this checkout changed under
// `cx fmt`, against 33 of 105 formattable def-free files (#1318).
//
// `[?lib]` carries no program sub-expression, so its span is emitted verbatim
// — that alone restores the fixed point. `[?def]` additionally canonicalizes
// the two regions with structural models: the parameter list and the body.
// Everything between the name and the parameter list — `[returns T]`,
// `[effects …]`, `[requires …]`, `[preconditions …]`, `:pure` / `:impure`,
// `[window …]`, `[compensates …]`, `[requires-at …]` — is copied BYTE FOR
// BYTE, because `DefNode` models those clauses as verbatim source strings and
// a formatter that re-spelled them would be inventing a canonical form for
// bytes whose model is the bytes.
fn emit_module_directive(mut b Emitter, d ProgramDirective) bool {
	raw := module_directive_raw(d) or { return false }
	// The directive's absolute source offset, or -1 when unknown. `d.pos` is
	// relative to whatever text this node was parsed from, so a def nested in
	// another def's body is rebased through the enclosing body's src_base.
	abs := if d.pos().line == 0 || b.src_hidden { -1 } else { d.pos().offset + b.src_base }
	emit_canonical_module_source(mut b, d.name, raw, abs)
	return true
}

// canonical_module_source is the canonical spelling of a module directive's
// captured span. It is the single definition shared by the EMITTER and by the
// program SHAPE fingerprint (`shape_node`), which is what keeps those two from
// disagreeing: a fingerprint taken over the verbatim span would report a
// meaning change every time the emitter canonicalized whitespace inside a def,
// and `faithful_program_fmt`'s shape check would fail closed on the emitter's
// own correct output.
//
// `[?lib]` and `[?const]` carry no region with a structural model, so their
// span is canonical as written.
fn canonical_module_source(name string, raw string) string {
	mut b := new_emitter(raw.len + 16, false)
	emit_canonical_module_source(mut b, name, raw, -1)
	return b.str()
}

// emit_canonical_module_source is the single implementation the string entry
// above and the EMITTER share.
//
// It writes into the caller's buffer rather than returning a string, and that
// is load-bearing for #1058 T1.2: a `[?def]` body is canonical program text
// emitted through `emit_program_node`, so it has to be emitted into the SAME
// buffer the layout's span table is being recorded against. Rendered into a
// nested builder, the body's spans would be offsets into a buffer that gets
// copied somewhere else, and the def — ~94% of real CX source by bytes — could
// never be laid out at all.
fn emit_canonical_module_source(mut b Emitter, name string, raw string, src_off int) {
	if name == 'const' {
		emit_canonical_const_source(mut b, raw, src_off)
		return
	}
	if name != 'def' {
		b.write_string(raw)
		return
	}
	emit_canonical_def_source(mut b, raw, src_off)
}

// emit_canonical_const_source writes a captured `[?const …]` span. The span
// is canonical as written (RULED 1318-A) — EXCEPT a value that is a MAP,
// SEQUENCE or ARRAY LITERAL, which is emitted as the program node it is
// (RULED: FMT-3, #1436; the sequence and array under STREAM-1).
//
// 1318-A copies a const's span verbatim because nothing in it had a
// structural model the formatter could re-spell. A map value does: FMT-2
// gave the program lane a break site after a map entry's comma. Copied
// verbatim, the map had no layout units, so a comment written between two of
// its entries had no line the layout could give it and the whole file
// declined CXER0301 (bench_report.cx line 91). The head — `[?const`, the
// modifiers and the name — stays byte for byte; only the value is re-emitted,
// into the SAME buffer with its source offsets rebased to the file, exactly as
// a `[?def]` body is, so its spans place comments. Fails closed to the
// verbatim span whenever the const does not parse, the value is not found
// where the loader read it, or it is not one map literal.
fn emit_canonical_const_source(mut b Emitter, raw string, src_off int) {
	cn := parse_const(raw) or {
		b.write_string(raw)
		return
	}
	head := raw.trim_right(' \t\r\n')
	if !head.ends_with(']') {
		b.write_string(raw)
		return
	}
	before_close := head[..head.len - 1].trim_right(' \t\r\n')
	vs := cn.value_source
	if vs.len == 0 || !before_close.ends_with(vs) {
		b.write_string(raw)
		return
	}
	vs_off := before_close.len - vs.len
	value_prog := parse_program(vs) or {
		b.write_string(raw)
		return
	}
	value := value_prog.body
	// RULED: STREAM-1 — FMT-3's reasoning carries to the other two
	// collection literals: a sequence `( … )` or array `[ … ]` value has the
	// same comma break sites, so a comment between its items gets a line
	// (scripts/check_version_consistency.cx's STRAY-SCAN-ROOTS declined
	// CXER0301: fmt-sweep-gate).
	if value !is ProgramLiteral
		|| (value as ProgramLiteral).kind !in [.map_lit, .sequence_lit, .array_lit]
		|| (value as ProgramLiteral).path().len > 0 {
		b.write_string(raw)
		return
	}
	b.write_string(raw[..vs_off].trim_right(' \t\r\n'))
	b.write_u8(` `)
	if b.record && src_off >= 0 && b.stack.len > 0 {
		top := b.stack.last()
		b.spans[top].src_body = src_off + vs_off
		b.spans[top].src_end = src_off + raw.len
	}
	saved_base := b.src_base
	saved_hidden := b.src_hidden
	if src_off >= 0 {
		b.src_base = src_off + vs_off
	} else {
		b.src_hidden = true
	}
	emit_program_node(mut b, value)
	b.src_base = saved_base
	b.src_hidden = saved_hidden
	b.write_u8(`]`)
}

// canonical_def_source re-reads a captured `[?def …]` span with the module
// loader's OWN parser and re-spells the regions that have a structural model.
// Fails closed to the verbatim span whenever the def does not parse, the
// recorded offsets are absent or inconsistent, or the body does not re-parse
// as a program — a `[?def]` the loader cannot read must never be rewritten by
// the formatter.
//
// `src_off` is where `raw` begins in the SOURCE the comment inventory was
// taken from, or -1 when unknown. While the body is emitted the emitter's
// src_base is the body's absolute start, so every body span records a
// file-absolute offset (#1058 T1.9); the def's own span records where its
// body begins and where it ends.
fn emit_canonical_def_source(mut b Emitter, raw string, src_off int) {
	dn := parse_def(raw) or {
		b.write_string(raw)
		return
	}
	// Offsets are zero for a DefNode built by a constructor rather than by
	// parse_def; and a malformed ordering means the regions cannot be trusted.
	if dn.name_end <= 0 || dn.params_start < dn.name_end || dn.params_end <= dn.params_start
		|| dn.body_start < dn.params_end || dn.body_end <= dn.body_start
		|| dn.body_end > raw.len {
		b.write_string(raw)
		return
	}
	body_prog := parse_program(raw[dn.body_start..dn.body_end]) or {
		b.write_string(raw)
		return
	}
	// Every fail-closed exit is taken BEFORE the first byte is written, so a
	// def the loader cannot read leaves the caller's buffer exactly as a
	// verbatim span would.
	b.write_string('[?def ')
	b.write_string(dn.name)
	clauses := raw[dn.name_end..dn.params_start].trim_space()
	if clauses != '' {
		b.write_u8(` `)
		b.write_string(clauses)
	}
	b.write_u8(` `)
	emit_def_param_list(mut b, dn.params)
	b.write_u8(` `)
	if b.record && src_off >= 0 && b.stack.len > 0 {
		top := b.stack.last()
		b.spans[top].src_body = src_off + dn.body_start
		b.spans[top].src_end = src_off + raw.len
	}
	saved_base := b.src_base
	saved_hidden := b.src_hidden
	if src_off >= 0 {
		b.src_base = src_off + dn.body_start
	} else {
		b.src_hidden = true
	}
	emit_program_node(mut b, body_prog.body)
	b.src_base = saved_base
	b.src_hidden = saved_hidden
	b.write_u8(`]`)
}

fn emit_program_directive(mut b Emitter, d ProgramDirective) {
	if emit_module_directive(mut b, d) {
		return
	}
	if d.name == 'let' {
		emit_let_directive(mut b, d)
		return
	}
	if d.name == 'modify' {
		emit_modify_directive(mut b, d)
		return
	}
	if d.name == 'eval' {
		emit_eval_directive(mut b, d)
		return
	}
	if d.name == 'match' {
		emit_match_directive(mut b, d)
		return
	}
	if d.name == 'str' {
		emit_str_directive(mut b, d)
		return
	}
	b.write_string('[?')
	b.write_string(d.name)
	for s in d.slots() {
		emit_directive_slot(mut b, d.name, s)
	}
	b.write_string(']')
}

// emit_str_directive emits `[?str 'LIT{HOLE}LIT']` — the exact inverse of
// `parse_str_body` / `scan_str_template` (cx-core-code:spec/03-approved/core/code.md §8.12).
//
// RULED: 1339-A. `parse_str_body` REQUIRES a single string-literal argument
// and reshapes it into an alternating `[lit …]` / `[hole …]` labeled-slot
// stream for `eval_str`. The generic path emitted those slots, so the
// canonical text raised "[?str] requires a single string-literal argument"
// and `cx fmt` declined the file (4 files in this checkout). The template has
// to be reassembled.
//
// The two escaping layers are independent and both are needed:
//   - TEMPLATE layer — `scan_str_template` reads `{{` / `}}` as a literal
//     `{` / `}`, so a literal segment re-doubles them here. Skipping this
//     turns a literal brace into an interpolation hole on re-parse.
//   - STRING layer — the reassembled template is emitted through
//     `emit_quoted_string`, so `cx_escape_quoted` handles quotes, newlines
//     and backslashes. The lexer decodes them again before
//     `scan_str_template` ever sees the text, so the two layers compose
//     rather than fight.
fn emit_str_directive(mut b Emitter, d ProgramDirective) {
	mut tmpl := strings.new_builder(64)
	for s in d.slots() {
		if s.kind == .labeled && s.label == 'hole' {
			tmpl.write_string('{')
			tmpl.write_string(program_node_to_source(s.value))
			tmpl.write_string('}')
			continue
		}
		// A literal segment. Its stored `str_val` is the DECODED text, so any
		// brace in it was written `{{` / `}}` in the source and must be
		// written that way again.
		if s.value is ProgramLiteral {
			lit := s.value as ProgramLiteral
			for c in lit.str_val() {
				if c == `{` {
					tmpl.write_string('{{')
				} else if c == `}` {
					tmpl.write_string('}}')
				} else {
					tmpl.write_u8(c)
				}
			}
		}
	}
	b.write_string('[?str ')
	emit_quoted_string(mut b, tmpl.str())
	b.write_string(']')
}

// emit_eval_directive emits `[?eval TREE [context MAP]? [opts MAP]?]` in the
// canonical clause-child surface (§6.4.4). The parse stores the leading TREE as
// a positional slot and context/opts as labeled slots; the generic emitter
// would write them as retired `:context`/`:opts` colon-slots, which fail to
// re-parse — so labeled slots reshape to `[label VALUE]` clause-children.
fn emit_eval_directive(mut b Emitter, d ProgramDirective) {
	b.write_string('[?eval')
	for s in d.slots() {
		b.write_string(' ')
		if s.kind == .labeled {
			span := b.enter()
			b.write_string('[')
			b.write_string(s.label)
			b.write_string(' ')
			emit_program_node(mut b, s.value)
			b.write_string(']')
			b.leave(span)
		} else {
			emit_program_node(mut b, s.value)
		}
	}
	b.write_string(']')
}

// emit_match_directive emits `[?match]` in the canonical CLAUSE-CHILD surface
// (#400): `[?match SCRUTINEE [case P [where G]? R] [when PRED R] [else R]
// [yield R]]`. The parser flattens each clause into labeled-slot runs
// (case→pattern, optional where→guard, yield→result; when→pred, yield→result;
// else→placeholder-bool, yield→result; bare yield→result for the single-arm
// form) — parse_match_clause is the forward map, this is its exact inverse.
// The generic emit_directive_slot path wrote the RETIRED `:label` colon-slot
// spelling, which is stable under re-parse-and-re-emit at the TEXT level but
// yields a different AST (bare atoms in argument position) that [?match]
// evaluation rejects — fmt was corrupting valid match programs.
// match_chain_positionals reports whether this `[?match]` is the CHAIN form
// (#1175, RULED: 1175-b) — two or more positional slots and no `[case …]` /
// `[when …]` arm — so the emitter knows its positionals come in
// `(expression, pattern)` pairs. It is the emitter's half of the same
// discriminator `eval_match` applies.
fn match_chain_positionals(d ProgramDirective) bool {
	mut positional_count := 0
	for s in d.slots() {
		if s.kind != .labeled {
			positional_count++
			continue
		}
		if s.label == 'case' || s.label == 'when' {
			return false
		}
	}
	return positional_count >= 2
}

fn emit_match_directive(mut b Emitter, d ProgramDirective) {
	b.write_string('[?match')
	// #1175 (RULED: 1175-b): a chain's positionals are `(expression, pattern)`
	// STEPS, and a step is ONE layout unit. Recording a span per PAIR (rather
	// than letting each node's own span be a break site) is what makes the
	// width-bounded layout put one step per line with the pair kept together —
	// the flat form exists to remove the drift between an expression and the
	// pattern it feeds, and breaking between them would put it straight back.
	// The FLAT bytes are unchanged: a span emits nothing (program_emit.v's
	// `leave` note — a span is a layout unit, not text), so
	// `program_node_to_source` is byte-identical for every `[?match]`, chain
	// or not. The multi-arm form has at most one positional, so it never
	// enters this branch with a pair to group.
	chain := match_chain_positionals(d)
	mut i := 0
	for i < d.slots().len {
		s := d.slots()[i]
		if s.kind != .labeled {
			if chain && i + 1 < d.slots().len && d.slots()[i + 1].kind != .labeled {
				b.write_string(' ')
				step_span := b.enter()
				emit_program_node(mut b, s.value)
				b.write_string(' ')
				emit_program_node(mut b, d.slots()[i + 1].value)
				b.leave(step_span)
				i += 2
				continue
			}
			b.write_string(' ')
			emit_program_node(mut b, s.value)
			i++
			continue
		}
		match s.label {
			'case' {
				b.write_string(' ')
				case_span := b.enter()
				b.write_string('[case ')
				emit_program_node(mut b, s.value)
				i++
				if i < d.slots().len && d.slots()[i].kind == .labeled
					&& d.slots()[i].label == 'where' {
					b.write_string(' ')
					where_span := b.enter()
					b.write_string('[where ')
					emit_program_node(mut b, d.slots()[i].value)
					b.write_string(']')
					b.leave(where_span)
					i++
				}
				if i < d.slots().len && d.slots()[i].kind == .labeled
					&& d.slots()[i].label == 'yield' {
					b.write_string(' ')
					emit_program_node(mut b, d.slots()[i].value)
					i++
				}
				b.write_string(']')
				b.leave(case_span)
			}
			'when' {
				b.write_string(' ')
				when_span := b.enter()
				b.write_string('[when ')
				emit_program_node(mut b, s.value)
				i++
				if i < d.slots().len && d.slots()[i].kind == .labeled
					&& d.slots()[i].label == 'yield' {
					b.write_string(' ')
					emit_program_node(mut b, d.slots()[i].value)
					i++
				}
				b.write_string(']')
				b.leave(when_span)
			}
			'else' {
				// The stored else value is the parser's placeholder bool —
				// the clause surface carries only the result expression.
				i++
				b.write_string(' ')
				else_span := b.enter()
				b.write_string('[else')
				if i < d.slots().len && d.slots()[i].kind == .labeled
					&& d.slots()[i].label == 'yield' {
					b.write_string(' ')
					emit_program_node(mut b, d.slots()[i].value)
					i++
				}
				b.write_string(']')
				b.leave(else_span)
			}
			'yield' {
				// Single-arm form: a yield slot with no owning clause.
				b.write_string(' ')
				yield_span := b.enter()
				b.write_string('[yield ')
				emit_program_node(mut b, s.value)
				b.write_string(']')
				b.leave(yield_span)
				i++
			}
			'of' {
				// `[of TypeName]` (RULED: EN-1, P13 — the identity
				// surface moves as one unit with the parse).
				//
				// The type name is stored as a string_lit but its SOURCE
				// spelling is a BAREWORD, so it must be emitted bare. The
				// generic fallback below would write `[of 'status']`,
				// which re-parses as a quoted string and fails the
				// `[of]` clause's ident expectation — a round-trip that
				// does not round-trip, and a hash that does not stay
				// stable across parse → canonical → reparse.
				b.write_string(' [of ')
				if s.value is ProgramLiteral {
					b.write_string(s.value.str_val())
				} else {
					emit_program_node(mut b, s.value)
				}
				b.write_string(']')
				i++
			}
			else {
				// Unknown labeled slot: fall back to the clause-child shape
				// so the output at least stays in the current surface.
				b.write_string(' [')
				b.write_string(s.label)
				b.write_string(' ')
				emit_program_node(mut b, s.value)
				b.write_string(']')
				i++
			}
		}
	}
	b.write_string(']')
}

fn emit_directive_slot(mut b Emitter, directive_name string, s ProgramSlot) {
	b.write_string(' ')
	if s.kind == .labeled {
		// `:else` on [?match] / [?modify] carries a placeholder bool the
		// parser inserts; suppress the operand on re-emit.
		if directive_name == 'match' && s.label == 'else' {
			b.write_string(':')
			b.write_string(s.label)
			return
		}
		// RULED: 1339-A — the ATTRIBUTE form, which is what the parser
		// accepts. `parse_directive_slot` states the surface outright:
		// "every directive modifier is either a scalar attribute
		// (`name=value`) or a clause-child element (`[name …]`); the legacy
		// `:label V` surface was REMOVED."
		//
		// This path wrote that removed surface. Re-parsing it read `:label`
		// as a positional ATOM, so every labeled slot became TWO positional
		// slots and the AST differed — `[?http-service on=http port=… name=…]`
		// came back as `[?http-service :on "http" :port … :name "…"]`, slot
		// count 6 -> 9. The TEXT is a stable fixed point, so only the SHAPE
		// check caught it, and `cx fmt` declined 20 files.
		//
		// In THIS path a labeled slot can only originate from the attribute
		// branch (`ident` followed by `=`); the clause-child labeled slots are
		// built by each special form's own pre-pass (`[?eval]`'s
		// `context`/`opts`, `[?match]`'s `case`/`where`), which have their own
		// inverse maps above. So the inverse here is unambiguous.
		//
		// The value goes through `emit_program_node` unchanged, which is
		// shape-stable: a bare attribute value parses to `str_val='http'` with
		// `src=''`, a re-parsed quoted `'http'` has `src == str_val`, and
		// under #1328's rule both fingerprint as `shape_str('')`. A
		// number-shaped bare run still fails closed (fmt-008).
		//
		// #1058 T1.2 — the attribute slot is a layout unit, opened at the
		// LABEL. The gap between two attribute values is ` name=`, which is
		// not whitespace, so without this span a directive carrying several
		// attributes had no break site at all.
		span := b.enter()
		b.write_string(s.label)
		b.write_string('=')
		// The VALUE is emitted BARE exactly when the parser will read it
		// back as a bare string, and the test for that is the parser's OWN
		// predicate — `bare_run_is_lone_ident`, the condition its attribute
		// branch uses to produce a `string_lit` from a bare run. Emitter and
		// parser therefore agree by construction rather than by a second
		// rule that can drift.
		//
		// The obvious shortcut here — reuse `cx_quote_attr_if_needed`, the
		// DATA emitter's attribute rule — is WRONG and was measured wrong:
		// it is tuned for the data tokenizer, so it returns a value like
		// `http://host` bare, and the PROGRAM lexer then reads `:` + `//` and
		// raises "expected identifier after ':' in atom literal"
		// (examples/code-tour.cx). Two tokenizers, two bare-safety rules.
		//
		// Keeping the bare spelling where it is safe also keeps the DATA
		// canonical form unchanged for the common case, which is what
		// `conformance/fmt.cxd`'s §1 purity check compares: the data reading
		// of a `[?directive]` is VERBATIM, so re-quoting a bare-authored
		// `on=http` would be visible there even though the program reading is
		// identical.
		//
		// Only a plain string literal takes this path. Numbers
		// (`port=8080`), calls (`port=[$env:flag …]`) and nested forms go
		// through `emit_program_node`, which renders them from their own
		// fields; routing a number here would strip the `src` spelling that
		// a `::T` coercion reads.
		// BOTH conditions are load-bearing, and this is #1328's rule one layer
		// over — its record says so in as many words ("the exclusion needs
		// BOTH conditions"), and omitting the second here reproduced the
		// defect exactly. `bare_run_is_lone_ident('null')` is TRUE, so the
		// string 'null' emitted bare as `null`: the PROGRAM reading is
		// genuinely unchanged (a bare `null` in attribute position parses back
		// to the string, so the shape check passes and cannot catch it) while
		// the DATA reading silently becomes the null LITERAL. `true` / `false`
		// escape only by accident — they tokenize as bool, not ident.
		// `cx_would_autotype` is the whole auto-typing set, so this covers
		// dates, durations, hex and bigints too rather than special-casing.
		if s.value is ProgramLiteral && (s.value as ProgramLiteral).kind == .string_lit
			&& bare_run_is_lone_ident((s.value as ProgramLiteral).str_val())
			&& !cx_would_autotype((s.value as ProgramLiteral).str_val()) {
			b.write_string((s.value as ProgramLiteral).str_val())
		} else {
			emit_program_node(mut b, s.value)
		}
		b.leave(span)
	} else {
		emit_program_node(mut b, s.value)
	}
}

// emit_let_directive emits `[?let]` in the canonical surface
// `[?let [= $name value] body]` (code.md §8.5). Two stored encodings are
// reshaped to this one surface: the legacy parse produced three labeled
// slots (`:bind STRING_LIT`, `:value EXPR`, `:body EXPR`); the clause-child
// parse stores positional slots (the `[= …]` binding clause(s) + body
// expr). The legacy `:label` colon surface was retired in the capstone.
fn emit_let_directive(mut b Emitter, d ProgramDirective) {
	mut has_labeled := false
	for s in d.slots() {
		if s.kind == .labeled {
			has_labeled = true
			break
		}
	}
	b.write_string('[?let')
	if has_labeled {
		mut bind_name := ''
		mut value_expr := ?ProgramNode(none)
		mut body_expr := ?ProgramNode(none)
		for s in d.slots() {
			if s.kind != .labeled {
				continue
			}
			match s.label {
				'bind' {
					if s.value is ProgramLiteral && (s.value as ProgramLiteral).kind == .string_lit {
						bind_name = (s.value as ProgramLiteral).str_val()
					}
				}
				'value' { value_expr = s.value }
				'body'  { body_expr = s.value }
				else    {}
			}
		}
		b.write_string(' ')
		bind_span := b.enter()
		b.write_string('[= \$')
		b.write_string(bind_name)
		b.write_string(' ')
		if v := value_expr {
			emit_program_node(mut b, v)
		}
		b.write_string(']')
		b.leave(bind_span)
		if bd := body_expr {
			b.write_string(' ')
			emit_program_node(mut b, bd)
		}
	} else {
		// Clause-child encoding: positional `[= …]` binding clause(s) +
		// body expr, already in canonical shape — emit each bare.
		for s in d.slots() {
			b.write_string(' ')
			emit_program_node(mut b, s.value)
		}
	}
	b.write_string(']')
}

// emit_modify_directive emits `[?modify]` in its surface form
// `[?modify DOC FOCUS_PATH ACTION+]` with each action as a clause-child
// `[label …]` (code.md §8.10). Action emit is heterogeneous per
// `parse_modify_action` in `parser.v`:
//
//   [delete]                  — no operand (parser stores placeholder bool)
//   [rename NAME]             — bareword (parser stores as string_lit)
//   [delete-attr NAME]        — bareword (parser stores as string_lit)
//   [set-attr NAME EXPR]      — bareword + expr (parser stores as sequence_lit)
//   [set …] / [using …] / etc — single expr
fn emit_modify_directive(mut b Emitter, d ProgramDirective) {
	b.write_string('[?modify')
	for s in d.slots() {
		b.write_string(' ')
		if s.kind == .positional {
			emit_program_node(mut b, s.value)
		} else {
			span := b.enter()
			emit_modify_action(mut b, s)
			b.leave(span)
		}
	}
	b.write_string(']')
}

fn emit_modify_action(mut b Emitter, s ProgramSlot) {
	b.write_string('[')
	b.write_string(s.label)
	match s.label {
		'delete' {
			// No operand — placeholder bool suppressed.
		}
		'rename', 'delete-attr' {
			// Bareword name — parser stores as string_lit; emit unquoted.
			if s.value is ProgramLiteral && (s.value as ProgramLiteral).kind == .string_lit {
				b.write_string(' ')
				b.write_string((s.value as ProgramLiteral).str_val())
			} else {
				b.write_string(' ')
				emit_program_node(mut b, s.value)
			}
		}
		'set-attr' {
			// Parser stores as sequence_lit(string_lit name, value_expr).
			// Emit as `NAME EXPR` (no parens, no commas).
			if s.value is ProgramLiteral && (s.value as ProgramLiteral).kind == .sequence_lit {
				lit := s.value as ProgramLiteral
				if lit.items().len == 2 {
					name_item := lit.items()[0]
					value_item := lit.items()[1]
					b.write_string(' ')
					// Name is a bareword (string_lit) or a computed `[?name …]`
					// sub-form (§6.4.2) — emit the directive verbatim, never the
					// paren-sequence fallback (which the parser rejects).
					if name_item is ProgramLiteral && (name_item as ProgramLiteral).kind == .string_lit {
						b.write_string((name_item as ProgramLiteral).str_val())
					} else {
						emit_program_node(mut b, name_item)
					}
					b.write_string(' ')
					emit_program_node(mut b, value_item)
					b.write_string(']')
					return
				}
			}
			// Fallback — emit verbatim (shouldn't happen with parser-produced AST).
			b.write_string(' ')
			emit_program_node(mut b, s.value)
		}
		else {
			// [set …], [using …], [append …], [prepend …],
			// [insert-before …], [insert-after …], [replace …]
			b.write_string(' ')
			emit_program_node(mut b, s.value)
		}
	}
	b.write_string(']')
}

// ── ProgramForComp — for-comprehension per §7 ────────────────────────────────
//
// Emitted in the canonical clause-child surface (grammar [129],
// code.md §7): `[?for [in $x SRC] [where …] [= $y E] … [yield EXPR]]`.
// Clauses emit in source order; the yield clause emits last. The legacy
// `:label` colon surface was retired in the capstone.
fn emit_program_for_comp(mut b Emitter, f ProgramForComp) {
	// outer-container heads.
	head := match f.outer_form {
		.sequence { '[?for' }
		.array    { '[?for-array' }
		.map      { '[?for-map' }
	}
	b.write_string(head)
	// cx-core-data#85: a modifier written after the yield is emitted after it.
	for ci, c in f.clauses {
		if c.after_yield || c.join_on {
			continue
		}
		b.write_string(' ')
		span := b.enter()
		if c.join && ci + 1 < f.clauses.len && f.clauses[ci + 1].join_on {
			// cx-core-code#251: the generator + on-filter pair is one [join …]
			b.write_string('[join ')
			if src := c.source {
				emit_program_node(mut b, src)
			}
			b.write_string(' on ')
			if e := f.clauses[ci + 1].expr {
				emit_program_node(mut b, e)
			}
			b.write_string(' as=')
			b.write_string(c.bind)
			if c.join_left {
				b.write_string(' left=true')
			}
			b.write_string(']')
		} else {
			emit_for_clause_src(mut b, c)
		}
		b.leave(span)
	}
	// cx-core-code#262: the projection clauses, in written order, just before the yield.
	for st in f.projection {
		b.write_string(if st.rename { ' [rename ' } else { ' [select ' })
		b.write_string(st.names.join(' '))
		b.write_string(']')
	}
	// Yield clause-child: `[yield E]` / `[yield-array E]` / `[yield-map K V]`.
	yield_kw := match f.yield_form {
		.sequence { '[yield ' }
		.array    { '[yield-array ' }
		.map      { '[yield-map ' }
	}
	b.write_string(' ')
	yield_span := b.enter()
	b.write_string(yield_kw)
	emit_program_node(mut b, f.yield)
	if f.yield_form == .map {
		if val_expr := f.yield_value {
			b.write_string(' ')
			emit_program_node(mut b, val_expr)
		}
	}
	b.write_string(']') // close yield clause
	b.leave(yield_span)
	for c in f.clauses {
		if !c.after_yield {
			continue
		}
		b.write_string(' ')
		span := b.enter()
		emit_for_clause_src(mut b, c)
		b.leave(span)
	}
	b.write_string(']') // close [?for]
}

// emit_for_clause_src emits one for-comp clause in the clause-child
// bracket surface (grammar [129a]-[129q]).
fn emit_for_clause_src(mut b Emitter, c ProgramForClause) {
	match c.kind {
		.generator {
			// `[in $x SRC]` (explicit), `[in SRC]` (anonymous, $_), or
			// `[in PATTERN SRC]` (pattern-bind — c.expr carries the pattern).
			// The bare pattern-generator shortcut (grammar [129b1]:
			// bind='_', source=Pattern, no expr) MUST re-emit BARE — wrapped
			// as `[in [user]]` the pattern re-parses as an element-literal
			// SOURCE (construct-and-iterate), a semantics change the quote
			// round-trip exposed (stream-2 W6).
			mut has_pat_expr := false
			if _ := c.expr {
				has_pat_expr = true
			}
			if c.bind == '_' && !has_pat_expr {
				if src := c.source {
					if src is ProgramPattern {
						emit_program_node(mut b, src)
						return
					}
				}
			}
			b.write_string('[in ')
			if pat := c.expr {
				emit_program_node(mut b, pat)
				b.write_string(' ')
				if src := c.source {
					emit_program_node(mut b, src)
				}
			} else if c.bind == '_' {
				if src := c.source {
					emit_program_node(mut b, src)
				}
			} else {
				b.write_string('\$')
				b.write_string(c.bind)
				b.write_string(' ')
				if src := c.source {
					emit_program_node(mut b, src)
				}
			}
			b.write_string(']')
		}
		.filter {
			// cx-core-code#248: a filter written as [having …] keeps its spelling.
			b.write_string(if c.having { '[having ' } else { '[where ' })
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			b.write_string(']')
		}
		.binding {
			// GAPS-1 (#1810 §6): a destructuring clause spells its pattern.
			if pat := c.pattern {
				b.write_string('[= ')
				emit_program_node(mut b, pat)
			} else {
				b.write_string('[= \$')
				b.write_string(c.bind)
			}
			b.write_string(' ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			b.write_string(']')
		}
		.order_by {
			// RULED: ORDK-1 — one clause, the keys in order, each followed by
			// the direction written for it (none when none was written).
			b.write_string('[order-by')
			emit_order_keys(mut b, c.order_keys)
			b.write_string(']')
		}
		.group_by {
			b.write_string('[group-by ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			b.write_string(']')
		}
		.pivot_by {
			// cx-core-code#250: [pivot-by KEY] or [pivot-by KEY in LIST]
			b.write_string('[pivot-by ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			if cols := c.pivot_in {
				b.write_string(' in ')
				emit_program_node(mut b, cols)
			}
			b.write_string(']')
		}
		.window {
			// code.md §7.2a — the binding, then the sub-clauses that were
			// written, in the one canonical order.
			b.write_string('[window \$')
			b.write_string(c.bind)
			if e := c.expr {
				b.write_string(' [partition-by ')
				emit_program_node(mut b, e)
				b.write_string(']')
			}
			if c.order_keys.len > 0 {
				b.write_string(' [order-by')
				emit_order_keys(mut b, c.order_keys)
				b.write_string(']')
			}
			if c.window_rows {
				b.write_string(' [rows ')
				b.write_string(if c.window_lo_unbounded { 'unbounded' } else { c.window_lo.str() })
				b.write_string(' ')
				b.write_string(if c.window_hi_unbounded { 'unbounded' } else { c.window_hi.str() })
				b.write_string(']')
			}
			b.write_string(']')
		}
		.limit {
			b.write_string('[limit ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			if c.per_group {
				b.write_string(' per-group=true')
			}
			b.write_string(']')
		}
		.par {
			// cx-core-data#85: the width is written back — `[par N]` / `[par max]`
			// (#94); `[par]` only when none was written.
			if c.par_max {
				b.write_string('[par max]')
			} else if c.par_width > 0 {
				b.write_string('[par ')
				b.write_string(c.par_width.str())
				b.write_string(']')
			} else {
				b.write_string('[par]')
			}
		}
		.lazy    { b.write_string('[lazy]') }
		.ordered { b.write_string('[ordered]') }
		.fail_fast { b.write_string('[fail-fast]') }
		.take {
			b.write_string('[take ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			b.write_string(']')
		}
		.drop {
			b.write_string('[drop ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			b.write_string(']')
		}
		.takewhile {
			b.write_string('[take-while ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			b.write_string(']')
		}
		.dropwhile {
			b.write_string('[drop-while ')
			if e := c.expr {
				emit_program_node(mut b, e)
			}
			b.write_string(']')
		}
	}
}

// ── ProgramLiteral ──────────────────────────────────────────────────────────

// emit_def_param_list spells a [153] parameter list — the ONE surface shared
// by `[?fn]` and `[?def]` (FE-4). Space-separated, never comma-separated:
//
//   [153b] PositionalParam  `$Name TypeAnnot?`, optionally with a bare
//                           space-separated Default (`$opts::map {}`)
//   [153c] NamedParam       `$Name TypeAnnot? '=' Default`
//   [153e] RestParam        `*$Name TypeAnnot?`
//
// The `=` is what distinguishes a NAMED parameter from a DEFAULTED POSITIONAL
// one, so `is_named` selects the separator and must not be inferred from the
// presence of a default.
fn emit_def_param_list(mut b Emitter, params []DefParam) {
	b.write_u8(`(`)
	for i, p in params {
		if i > 0 {
			b.write_u8(` `)
		}
		// GAPS-2 (cx-private#1819 §13): a destructuring parameter is spelled
		// by its pattern.
		if ps := p.pattern {
			b.write_string(ps)
			continue
		}
		if p.is_rest {
			b.write_u8(`*`)
		}
		b.write_u8(`$`)
		b.write_string(p.name)
		if te := p.type_expr_source {
			b.write_string('::')
			b.write_string(te)
		}
		if d := p.default {
			b.write_u8(if p.is_named { `=` } else { ` ` })
			b.write_string(d)
		}
	}
	b.write_u8(`)`)
}

fn emit_program_literal(mut b Emitter, l ProgramLiteral) {
	match l.kind {
		.string_lit   { emit_quoted_string(mut b, l.str_val()) }
		.int_lit      { b.write_string(cx_int_image(l.int_val(), l.src())) }
		.bigint_lit   { b.write_string(l.str_val()) }
		.decimal_lit  { b.write_string(l.str_val()) }
		// RULED: 1347-b — the §2.5 float image: shortest round-trip Ryū WITH
		// an exponent, through the Ring-0 renderer every other lane already
		// uses (`ast.v`, `render.v`). `flt_val.str()` dropped the exponent,
		// and an exponent-less image re-parses as a DECIMAL (`1.5` is
		// decimal's spelling, `1.5e0` float's — canonical.md §2.5 keeps the
		// two kinds on two images so they cannot share a content address);
		// the fingerprint saw that kind change and declined every file with
		// an exponent float, which is why nothing shipped carried the old
		// bytes. `1.10e0` → `1.1e0`, `1_000.5e0` → `1.0005e3`.
		.float_lit    { b.write_string(cx_format_float(l.flt_val())) }
		.bool_lit     { b.write_string(l.bool_val().str()) }
		.duration_lit { b.write_string(l.dur_val()) }
		.period_lit   { b.write_string(l.dur_val()) }
		.date_lit, .datetime_lit, .time_lit { b.write_string(l.str_val()) }
		.sequence_lit {
			// #1318 — A `[?fn]` PARAMETER LIST IS SPACE-SEPARATED, NOT A
			// COMMA SEQUENCE. `parse_fn_param_list` produces a sequence_lit
			// whose `def_params` carries the [153] model (populated for a
			// parameter list and NOTHING else — see ProgramLiteral.def_params),
			// but this arm emitted the generic `(a, b)` comma form. `($a, $b)`
			// is not a parameter list: re-parsing it fails, so the emitter was
			// not a fixed point and `faithful_program_fmt` handed back the
			// source. Every `[?fn]` of TWO OR MORE parameters was therefore
			// exempt from `cx fmt` entirely; a one-parameter list has no
			// separator to get wrong, which is why this survived.
			if l.def_params().len > 0 {
				emit_def_param_list(mut b, l.def_params())
				return
			}
			b.write_string('(')
			for i, it in l.items() {
				if i > 0 { b.write_string(', ') }
				emit_program_node(mut b, it)
			}
			if l.one_tuple() && l.items().len == 1 {
				b.write_string(',') // `(x,)` stays a sequence to the data reading
			}
			b.write_string(')')
		}
		.array_lit {
			b.write_string('[')
			for i, it in l.items() {
				if i > 0 { b.write_string(', ') }
				emit_program_node(mut b, it)
			}
			// RULED: KWARR-1 — `[true]` is the element `true` ([L83] rule 3); the
			// one-item array of a keyword keeps its comma (canonical.md §2.11.2).
			if l.items().len == 1 && program_node_is_keyword_literal(l.items()[0]) {
				b.write_string(',')
			}
			b.write_string(']')
		}
		.map_lit {
			b.write_string('{')
			for i in 0 .. l.items().len {
				if i > 0 { b.write_string(', ') }
				// a map rest `*$m` (code.md §5.2 rule 11) and a map spread
				// (`*$m`, `*EXPR`) carry no key: the entry is the starred form
				// alone — `{k: $v, : *$m}` did not re-parse, so cx fmt
				// declined every [?let] / [?match] carrying one (cx-private#1830)
				if program_map_entry_is_starred(l, i) {
					emit_program_node(mut b, l.items()[i])
					continue
				}
				if i < l.keys().len {
					emit_map_key(mut b, l.keys()[i], if i < l.key_kinds().len {
						l.key_kinds()[i]
					} else {
						''
					})
				}
				b.write_string(': ')
				// RULED: MSS-4 (#917): a declaration-only entry re-emits its
				// `::T` spelling — the placeholder item is never the value.
				//
				// RULED: FMT-3 (#1436) — and the spelling is a LAYOUT UNIT of
				// its own, recorded at the `::`'s source position. A map whose
				// entries all declare had no value span at all, so FMT-2's
				// break site after an entry's comma had nothing to break
				// between and a comment trailing a declaration had no line
				// (examples/vcore.cx line 41). With a span per declaration
				// the gap before the next entry is `, key: ` like any other.
				if i < l.decl_kinds().len && l.decl_kinds()[i] != '' {
					decl_span := b.enter_at(program_node_position(l.items()[i]))
					b.write_string('::${l.decl_kinds()[i]}')
					b.leave(decl_span)
					continue
				}
				emit_program_node(mut b, l.items()[i])
			}
			b.write_string('}')
		}
		.cx_element {
			emit_cx_element_literal(mut b, l)
		}
		.block {
			// Multi-statement top-level block — emit each statement on
			// its own line. Round-trips through the parser's block-shape
			// recognition (multiple top-level statements).
			for i, it in l.items() {
				if i > 0 { b.write_string('\n') }
				emit_program_node(mut b, it)
			}
		}
		.atom_lit {
			// Atom literal — surface `:NAME`.
			b.write_string(':')
			b.write_string(l.str_val())
		}
		.node_lit {
			// Embedded pure-DATA construct (`[#…#]` / `&…;` / `[!…]`). Re-emit
			// the verbatim span captured by the lexer so program source
			// round-trips identically.
			b.write_string(l.str_val())
		}
	}
}

// emit_cx_element_literal renders a `cx_element` ProgramLiteral as
// `[name attr=val :label slot positional...]`.
fn emit_cx_element_literal(mut b Emitter, l ProgramLiteral) {
	// Computed element name `[?element NAME-EXPR …]` (§6.4.2): the name lives
	// in name_expr (l.name is empty). Emit the directive form so it re-parses;
	// the body grammar (static attrs interleaved with items) is identical.
	if name_e := l.name_expr() {
		// A computed element name has no glued head to hang a `::T` on, and
		// `parse_element_directive` never sets one. If a constructed node ever
		// carries both, the annotation is not emitted here and `prog_shape_of`
		// fails the file closed — which is the right answer for a shape the
		// surface cannot spell.
		b.write_string('[?element ')
		emit_program_node(mut b, name_e)
		for a in l.attrs() {
			b.write_string(' ')
			emit_construction_attr(mut b, a)
		}
		// one body grammar with the static element (parse_element_body): a prose
		// body is written back as prose there too
		if l.prose_body() {
			emit_prose_body(mut b, l.items())
		} else {
			for it in l.items() {
				b.write_string(' ')
				emit_body_item(mut b, it)
			}
		}
		b.write_string(']')
		return
	}
	b.write_string('[')
	b.write_string(l.name())
	// The GLUED head TypeAnnotation `::T` / `::T[]` / `::[]` (lexicon §7
	// [L50], §9 [L25d]).
	//
	// #1341: this had no emitter lane, so `[count::int 42]` canonicalized to
	// `[count 42]` and `[id::i64 N]` to `[id N]`. The second is a real meaning
	// change — the D3 ascription is what selects the width, and without it the
	// body auto-types by the [L25a] rules — and `prog_shape_of` fingerprints
	// `data_type`, so `faithful_program_fmt` caught it and `cx fmt` DECLINED
	// the whole file (5 files in this checkout after #1338/#1339).
	//
	// The ATTRIBUTE-level ascription already round-tripped
	// (`emit_construction_attr`, `[rec id::i64=1]`); only the element-level one
	// was missing. Byte-adjacency is the parser's rule
	// (`read_head_type_annotation` refuses a space before `::` and between
	// `::` and the type name), so the emission is glued.
	if l.data_type() != '' {
		b.write_string('::')
		b.write_string(l.data_type())
	}
	// Attributes — element-construction attrs (name=expr / name::T=expr).
	// Each is a layout unit for the same reason a directive attribute is: the
	// gap between two attribute VALUES is ` name=`, not whitespace.
	for a in l.attrs() {
		b.write_string(' ')
		span := b.enter()
		emit_construction_attr(mut b, a)
		b.leave(span)
	}
	// Body items (positional). Slots come in the parallel `slots` list
	// for labeled `:label value` pairs.
	if l.prose_body() {
		emit_prose_body(mut b, l.items())
	} else {
		for it in l.items() {
			b.write_string(' ')
			emit_body_item(mut b, it)
		}
	}
	for s in l.slots() {
		b.write_string(' :')
		b.write_string(s.label)
		b.write_string(' ')
		emit_program_node(mut b, s.value)
	}
	b.write_string(']')
}

// emit_map_key writes one map-literal key so it re-reads as the SAME key
// (#777, RULED: 777-1a; MSS-3, #917): its identity is (kind, image), and
// `key_kinds` records the kind exactly when the image does not imply it.
//
//   * no kind — a self-identifying image (`7`, `true`, `2026-08-16`): as is;
//   * `string` — a quoted or bare-name key ([L87]: one key): bare when the
//     image re-reads as one name (`run`, `JAVA_HOME`), QUOTED otherwise
//     (`'C#'`, `'a b'`, `'7'`, `'true'`) — written bare, `C#` opened a
//     comment and `'7'` became the int key;
//   * any other kind — an ASCRIBED key (`1.10::decimal`): the image glued to
//     its `::T`, which the old emitter dropped (`{1.10: …}`, another key).
//
// Measured: every map with such a key declined `cx fmt` on the program lane
// (examples/vcore.cx line 40, bench_report.cx's `'C#'` once FMT-3 laid out the
// [?const] map it sits in).
// program_map_entry_is_starred reports whether entry i of a map literal or
// map pattern is a keyless starred entry — the pattern rest or the spread
// (stored with an empty key; parse_map_pattern, parse_map_literal).
fn program_map_entry_is_starred(l ProgramLiteral, i int) bool {
	if i < l.keys().len && l.keys()[i] != '' {
		return false
	}
	it := l.items()[i]
	if it is ProgramBinding {
		return it.is_rest()
	}
	if it is ProgramCall {
		return it.name == program_spread_name && it.args().len == 1
	}
	return false
}

fn emit_map_key(mut b Emitter, key string, kind string) {
	// RULED: CKEY-1 — a compound key's text IS its canonical image.
	if key == computed_entry_key_marker || kind == '' || is_compound_key_kind(kind) {
		b.write_string(key)
		return
	}
	if kind == 'string' {
		if map_key_is_bare_name(key) {
			b.write_string(key)
		} else {
			emit_quoted_string(mut b, key)
		}
		return
	}
	// A datetime or time key carries `:` in its image, and a bare `:` ends
	// the key (`{01:02:03::time: 1}` re-read as the key `01`): the quoted
	// image with its ascription, as the data writer spells it (emitter_cx.v
	// cx_map_key; cx-private#1876 — the datetime key declined cx fmt too).
	if kind in ['datetime', 'time'] {
		emit_quoted_string(mut b, key)
	} else {
		b.write_string(key)
	}
	b.write_string('::')
	b.write_string(kind)
}

// map_key_is_bare_name reports whether a string key's image re-reads, bare,
// as that same string key: one identifier ([A-Za-z_][A-Za-z0-9_-]*) that is
// not a bool or null literal.
fn map_key_is_bare_name(key string) bool {
	if key == '' || key in ['true', 'false', 'null'] {
		return false
	}
	c0 := key[0]
	if !((c0 >= `a` && c0 <= `z`) || (c0 >= `A` && c0 <= `Z`) || c0 == `_`) {
		return false
	}
	for c in key {
		if !((c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
			|| c == `_` || c == `-`) {
			return false
		}
	}
	return true
}

// emit_prose_body writes a PROSE body (RULED: PROSE-1, #1579) back as the
// prose it was read from: each text run BARE, in its own source spelling
// (`src` — a character reference as written, whitespace collapsed), and every
// other item by its own emitter. No separator is invented beside an inline
// element or an entity: a run carries the join space the data reading gave it
// at that edge, or none, so the bytes re-read to the same runs (`[em
// integer];` keeps its `;` glued). A quoted string self-delimits — the data
// reading keeps no space beside one — so it, and two adjacent non-run items,
// take one space. Quoting a run instead would be a different reading (#1538:
// a quoted string beside its neighbours is not joined into the run).
//
// The body is ONE layout unit: span recording is off while it is written, so
// the width-bounded layout never breaks inside a sentence — a break replaces
// whitespace, and between a run and an inline element there may be none.
fn emit_prose_body(mut b Emitter, items []ProgramNode) {
	saved_record := b.record
	b.record = false
	b.write_u8(` `)
	for i, it in items {
		if i > 0 && prose_separator_needed(items[i - 1], it) {
			b.write_u8(` `)
		}
		if is_prose_run(it) {
			run := it as ProgramLiteral
			b.write_string(if run.src() != '' { run.src() } else { run.str_val() })
		} else {
			emit_program_node(mut b, it)
		}
	}
	b.record = saved_record
}

// is_prose_run reports whether a body item is a text run of a prose body.
fn is_prose_run(n ProgramNode) bool {
	if n is ProgramLiteral {
		return n.kind == .string_lit && n.bare_run()
	}
	return false
}

// prose_separator_needed reports whether a space stands between two adjacent
// items of a prose body — see emit_prose_body.
fn prose_separator_needed(a ProgramNode, b ProgramNode) bool {
	ra := is_prose_run(a)
	rb := is_prose_run(b)
	if !ra && !rb {
		return true
	}
	qa := a is ProgramLiteral && (a as ProgramLiteral).kind == .string_lit && !ra
	qb := b is ProgramLiteral && (b as ProgramLiteral).kind == .string_lit && !rb
	return (ra && qb) || (qa && rb)
}

// emit_body_item renders one ELEMENT BODY item.
//
// RULED: 1384-a — a #935 BARE RUN is re-emitted BARE. `[p abc. &#169;]` reads
// as one Text node `"abc. ©"` in the data reading; the bare run `abc.` was
// stored as a string literal and re-emitted QUOTED, and a quoted scalar
// beside a character reference is TWO nodes with the separating space gone
// (#1384 defect 2). Quoting is a presentation axis §2 grants the formatter
// only while it does not change the tree, and here it does.
//
// The condition is narrow on purpose, and each half is load-bearing:
//
//   * `src == str_val` (both non-empty) says this literal CAME FROM a bare
//     run — the shape `bare_run_literal` builds. A QUOTED body string
//     (`[p 'demo']`) carries no `src`, and must stay quoted: a bare body word
//     is a CALL in the program reading (`[name demo]` holds a ProgramCall,
//     the #967 note), so un-quoting one is a meaning change.
//   * `bare_body_run_is_safe` re-lexes the image through the REAL lexer in
//     body position and requires it back as exactly the same single run —
//     emitter and lexer agreeing by construction rather than by a second
//     rule that can drift (the #1328 lesson), and the reason the `null` /
//     number / temporal shapes never take this path.
fn emit_body_item(mut b Emitter, n ProgramNode) {
	if n is ProgramLiteral {
		l := n as ProgramLiteral
		if l.kind == .string_lit && l.src() != '' && l.src() == l.str_val()
			&& bare_body_run_is_safe(l.str_val()) {
			b.write_string(l.str_val())
			return
		}
	}
	emit_program_node(mut b, n)
}

// bare_body_run_is_safe reports whether `s` re-lexes, in element-body
// position, as exactly the ONE `bare_value` run it spells — and is not a
// token the data reading would AUTO-TYPE, since a bare `null` / `1000` /
// `2026-01-01` is a different node than the string that spells it.
fn bare_body_run_is_safe(s string) bool {
	if s == '' {
		return false
	}
	if cx_would_autotype(s) {
		return false
	}
	toks := tokenize('[x ${s}]') or { return false }
	// `[`, the head ident, the run, `]`, eof.
	if toks.len != 5 {
		return false
	}
	return toks[2].kind == .bare_value && toks[2].text == s
}

// emit_construction_attr renders one element-construction attribute
// clause — `name=VALUE`, or the typed `name::T=VALUE` when the attr
// carries a D3 ascription ([L50]; #466) — so the canonical program
// surface re-parses to the same ProgramAttr.
fn emit_construction_attr(mut b Emitter, a ProgramAttr) {
	b.write_string(a.name)
	if a.data_type != '' {
		b.write_string('::')
		b.write_string(a.data_type)
	}
	b.write_string('=')
	emit_program_node(mut b, a.value)
}

// cx_int_image is canonical.md §2.5's INTEGER image.
//
// RULED 1058-Q2 (a). §2.5's Hex-integer row states the rule outright: a hex
// prefix is "used in canonical output only if source used hex form (lossless
// preserves intent); strict canonical converts all integers to decimal".
// `cx fmt` IS the lossless canonical formatter, so it is the lane that
// preserves the intent — and this arm rendered `l.int_val.str()`
// unconditionally, so `[hash::bytes 0x3a7bd3e2]` canonicalized to
// `[hash::bytes 981193698]`. That is a meaning change under a `::T`
// ascription, which coerces from the SOURCE TEXT and never from the
// auto-typed value ([L50], #457), so `prog_shape_of` caught it (#1328 hashes
// `src`) and `cx fmt` DECLINED the whole file instead.
//
// The image is derived from `int_val` and never copied from `src`; only the
// CHOICE OF BASE reads `src`. So the emitter cannot spell a different number
// than the one it holds, which is the property that makes this safe to put in
// front of the shape check.
//
// SCOPE, and it is a real limit rather than an omission. `prog_shape_of`
// hashes the raw `src`, so a file whose hex token is written in a
// NON-canonical spelling (`0x3A7B_D3E2`) still fails closed: the emitter's
// correctly-normalized `0x3a7bd3e2` re-parses with a different `src` and the
// shape check cannot tell a spelling normalization from a meaning change.
// Making the fingerprint hash this image instead — emitter and fingerprint
// agreeing BY CONSTRUCTION, the #1318 lesson — is sound only for a
// VALUE-coercing ascription and not for a text-coercing one
// (`[note::text 1_000]` really does mean the four characters), so it needs
// its own ruling. Filed with the rest of §2.5 as #1347, together with the
// float rows: shortest round-trip Ryū with an exponent ALWAYS, through the
// Ring-0 `cx_format_float` rather than `flt_val.str()`, which would move
// canonical bytes across every data corpus.
fn cx_int_image(v i64, src string) string {
	if !cx_int_src_is_hex(src) {
		// §2.5: shortest decimal, no leading zeros, no `+`, and underscores
		// in the source are stripped — all of which rendering from the VALUE
		// gives for free.
		return v.str()
	}
	if v < 0 {
		// -(i64 min) overflows; that value has no hex image this function can
		// build, and decimal is always a correct §2.5 integer image.
		if v == min_i64 {
			return v.str()
		}
		return '-0x' + (-v).hex()
	}
	return '0x' + v.hex()
}

// cx_int_src_is_hex reports whether the SOURCE token was written in hex form —
// the only thing §2.5 lets the source spelling decide.
fn cx_int_src_is_hex(src string) bool {
	s := if src.starts_with('-') { src[1..] } else { src }
	return s.len > 2 && s[0] == `0` && (s[1] == `x` || s[1] == `X`)
}

// emit_quoted_string emits a string literal in the CANONICAL quoted form.
//
// RULED: 1338-A — this delegates to `cx_choose_quote` (which escapes via
// `cx_escape_quoted`), the Ring-0 rule anchored to lexicon.ebnf §5 [L32] /
// canonical.md §2.4 that the DATA lane already uses. It replaces a local
// second rule that was wrong in two independent ways:
//
//  1. It NEVER ESCAPED. It picked a quote character absent from the body and
//     wrote the body verbatim, so the value `a\nb` (4 bytes: `a`, backslash,
//     `n`, `b`) emitted as `"a\nb"` and RE-PARSED AS 3 BYTES. The emitter's
//     own output changed the value; `faithful_program_fmt` caught it and
//     `cx fmt` declined the whole file (9 files in this checkout).
//  2. It emitted the TRIQUOTE spelling when the content held both quote
//     styles. lexicon.ebnf [L31a]: "Canonical NEVER re-emits the triquote
//     spelling (canonical.md §2.3 / L15+L17), so raw triple is an INPUT
//     spelling only." `stdlib/csv.cx`'s canonical text carried 10 `"""`.
//
// Triple-quoted [L31] and raw-triple [L31a] remain valid INPUT spellings —
// nothing is removed from the language. Only what the formatter writes back
// changes, and it changes to the spelling the language already specifies.
//
// The escape pass is deliberately LENIENT (a backslash before a byte that is
// not a recognized escape initial is kept verbatim), so `\d` / `\.` / `\w`
// survive undoubled and the regex surface does not churn.
fn emit_quoted_string(mut b Emitter, s string) {
	b.write_string(cx_choose_quote(s))
}

// ── ProgramPathExpr — CXPath value-kind ─────────────────────────────────────
//
// Adopts the canonical-form rules of `vcx/cx/path_renderer.v` (Phase
// 2.9) adapted to `ProgramPathExpr` shape. The leading discriminator
// is rendered as `/` (absolute), `//` (descendant), or empty
// (relative). Each step renders as `(axis::)?nodetest(predicate)*`
// with the default axis omitted per §2.12.3.
fn emit_program_path_expr(mut b Emitter, p ProgramPathExpr) {
	match p.leading {
		.absolute   { b.write_string('/') }
		.descendant { b.write_string('//') }
		.relative   {}
	}
	for i, s in p.steps {
		if i > 0 {
			b.write_string('/')
		}
		emit_path_step(mut b, s)
	}
}

fn emit_path_step(mut b Emitter, s ProgramPathExprStep) {
	// Axis prefix. `child` is the default and omitted unless
	// axis_explicit is set. `attribute` uses the `@` sugar.
	// All other axes emit `name::`.
	if s.axis == .attribute && !s.axis_explicit {
		b.write_string('@')
	} else if s.axis_explicit || (s.axis != .child && s.axis != .descendant_or_self) {
		b.write_string(path_axis_emit_name(s.axis))
		b.write_string('::')
	}
	// NodeTest: a kind test ([131b]) is the whole test and outranks the
	// name/namespace fields, which are empty whenever it is set.
	if s.kind_test != .none {
		b.write_string(s.kind_test.spelling())
		for pred in s.predicates {
			emit_path_predicate_into(mut b, pred)
		}
		return
	}
	// NodeTest per ns_kind.
	match s.ns_kind {
		.none {
			b.write_string(s.name)
		}
		.any_ns {
			b.write_string('*:')
			b.write_string(s.name)
		}
		.prefix_any_local {
			b.write_string(s.ns_prefix)
			b.write_string(':*')
		}
		.prefix_local {
			b.write_string(s.ns_prefix)
			b.write_string(':')
			b.write_string(s.name)
		}
	}
	for pred in s.predicates {
		emit_path_predicate_into(mut b, pred)
	}
}

fn path_axis_emit_name(a ProgramPathAxis) string {
	return match a {
		.child              { 'child' }
		.descendant         { 'descendant' }
		.descendant_or_self { 'descendant-or-self' }
		.parent             { 'parent' }
		.ancestor           { 'ancestor' }
		.ancestor_or_self   { 'ancestor-or-self' }
		.following_sibling  { 'following-sibling' }
		.preceding_sibling  { 'preceding-sibling' }
		.following          { 'following' }
		.preceding          { 'preceding' }
		.self_axis          { 'self' }
		.attribute          { 'attribute' }
	}
}

// pub since CR-9 (#1126): Ring-1's ast_json.v renders `.expr` predicates
// through this emitter, so the move to Ring 0 exports it (aliased back into
// `code` by program_fmt_ring0_alias.v) rather than forking a second copy.
// emit_path_predicate is the PUBLIC entry (`vcx/code/ast_json.v`), and it
// keeps its `strings.Builder` signature: an external caller has no span table
// and no use for one. It renders through a non-recording Emitter and copies.
pub fn emit_path_predicate(mut b strings.Builder, p ProgramPathPredicate) {
	mut e := new_emitter(64, false)
	emit_path_predicate_into(mut e, p)
	b.write_string(e.str())
}

fn emit_path_predicate_into(mut b Emitter, p ProgramPathPredicate) {
	match p.kind {
		.position {
			b.write_string('[')
			b.write_string(p.int_index.str())
			b.write_string(']')
		}
		.attr_test {
			b.write_string('[')
			emit_pattern_attr(mut b, ProgramPatternAttr{
				kind:      p.attr_kind
				name:      p.attr_name
				op:        p.attr_op
				value:     p.attr_value
				type_name: p.type_name
			})
			b.write_string(']')
		}
		.expr {
			// General PredicateExpr body — FUSED BRACKETS ([159b]): a
			// bracketed form body (operator element / call / directive)
			// already carries its own brackets, which double as the
			// predicate's — emitting an extra pair would produce the
			// invalid `[[…]]`. Only non-form bodies (binding/path EBV)
			// get wrapped. The retired `last()` marker emits its
			// canonical replacement.
			body := p.body or {
				b.write_string('[?]')
				return
			}
			if body is ProgramCall && (body as ProgramCall).name == '__pred_last' {
				b.write_string('[= \$_position \$_last]')
				return
			}
			fused := match body {
				ProgramLiteral { (body as ProgramLiteral).kind == .cx_element }
				ProgramCall { true }
				ProgramDirective { true }
				else { false }
			}
			if fused {
				emit_program_node(mut b, body)
			} else {
				b.write_string('[')
				emit_program_node(mut b, body)
				b.write_string(']')
			}
		}
	}
}

// emit_program_slice_access parser-only stub.
//
// Emits the literal `$binding[axes]` source. Per-axis shape:
//   .single → `EXPR`
//   .range  → `START?:STOP?(:STEP)?`  (any of start / stop / step may be
//                                       absent)
//   .full   → `*`
// Round-trip fidelity at this milestone is "good enough to parse back";
// canonical-render pinning lands with W5c when the evaluator surface is
// in place.
// emit_program_slice_literal first-class Slice literal.
//
// Emits a bare `[axes]` source (no preceding $binding). Round-trips to
// the same surface form: a standalone bracket whose body has slice shape
// (leading `:`/`::`/`*`, or top-level `:` between exprs).
fn emit_program_slice_literal(mut b Emitter, s ProgramSliceLiteral) {
	b.write_string('[')
	for i, ax in s.axes {
		if i > 0 {
			b.write_string(', ')
		}
		match ax.kind {
			.single {
				if start := ax.start {
					emit_program_node(mut b, start)
				}
			}
			.range {
				if start := ax.start {
					emit_program_node(mut b, start)
				}
				b.write_string(':')
				if stop := ax.stop {
					emit_program_node(mut b, stop)
				}
				if step := ax.step {
					b.write_string(':')
					emit_program_node(mut b, step)
				}
			}
			.full {
				b.write_string('*')
			}
		}
	}
	b.write_string(']')
}

fn emit_program_slice_access(mut b Emitter, s ProgramSliceAccess) {
	emit_program_binding(mut b, s.binding)
	b.write_string('[')
	for i, ax in s.axes {
		if i > 0 {
			b.write_string(', ')
		}
		match ax.kind {
			.single {
				if start := ax.start {
					emit_program_node(mut b, start)
				}
			}
			.range {
				if start := ax.start {
					emit_program_node(mut b, start)
				}
				b.write_string(':')
				if stop := ax.stop {
					emit_program_node(mut b, stop)
				}
				if step := ax.step {
					b.write_string(':')
					emit_program_node(mut b, step)
				}
			}
			.full {
				b.write_string('*')
			}
		}
	}
	b.write_string(']')
}

// program_node_is_keyword_literal reports whether a program node is written as
// a bare keyword literal — `true` / `false` (a bool literal) or `null` (the
// null scalar, spelled as the bare null call) (RULED: KWARR-1).
fn program_node_is_keyword_literal(n ProgramNode) bool {
	match n {
		ProgramLiteral {
			return n.kind == .bool_lit
		}
		ProgramCall {
			return n.name == 'null' && !n.explicit_call() && n.args().len == 0
		}
		else {
			return false
		}
	}
}

// emit_order_keys writes an [order-by]'s keys after its keyword: each key and the
// direction written for it, or — written as one tuple (cx-core-code#254) — the tuple.
fn emit_order_keys(mut b Emitter, keys []ProgramOrderKey) {
	tuple := keys.len > 0 && keys[0].tuple
	b.write_string(if tuple { ' (' } else { '' })
	for i, k in keys {
		if tuple {
			if i > 0 {
				b.write_string(', ')
			}
		} else {
			b.write_string(' ')
		}
		emit_program_node(mut b, k.expr)
		if k.direction != '' {
			b.write_string(' ')
			b.write_string(k.direction)
		}
	}
	if tuple {
		b.write_string(')')
	}
}
