module code

import cx
import strings

// ── Output rendering (Phase 3.11) ───────────────────────────────────────────
//
// `render` turns a CX-program evaluation result (a `cx.Node`) into the
// caller's requested output format. The supported targets are listed
// in `audits/code_abi_v1.md (retired) §3.1` (resolved at D5):
//
//   text (default) — newline-joined canonical-form per top-level item
//   cx             — single canonical-form CX document
//   json           — AST-JSON shape (audits/code_abi_v1.md (retired) §3.1)
//   yaml / xml     — Document-wrapped emit via vcx/cx/emitter_*.v
//   csv / tsv      — sequence-of-records → header + rows, CXER0100
//                    when the result shape is not tabular
//   html / markdown / svg / mermaid       — Phase 4-gated (reference renderer)
//
// json/yaml/xml/csv/tsv reuse the canonical emitters already living in
// the cx module — the program-result Node is normalised into either an
// AST-JSON value directly (for json) or a `cx.Document` (for yaml/xml)
// before delegating.

// The envelope marker names + the labelled-slot child prefix. RULED: CR-1
// (#1126): the marker→cx-native rewrite these name is Ring-0 now
// (vcx/cx/marker_flatten.v), so the literals are defined there and aliased
// here — one definition, the spelling this file has always used.
const cx_slot_prefix = cx.marker_slot_prefix
const cx_seq_name = cx.marker_seq_name
const cx_arr_name = cx.marker_arr_name
// RULED: RP-3 (#1206) — this is NOT a carrier name any more. A map value is
// a `cx.MapNode` (the `.map_node` arms below render it); this name matches
// only the transient CXPath navigation view (eval.v `map_node_view`) in the
// case where a `//` walk returns it as a result and it must lower again
// before it reaches an emitter.
const cx_map_name = cx.marker_map_name

// redaction_marker is the `cxdm.md §12.2` secret-redaction string. A
// secret value (`__cx_secret__` wrapper, `eval.v`) renders as this marker
// — never the underlying value — at every output boundary. The marker is
// a plain string (not a typed node) for format-portability across CX /
// JSON / XML / YAML / CSV (§12.5).
const redaction_marker = '‹redacted›'

// redacted_scalar returns the string ScalarNode that replaces a secret at
// an output boundary on the structured (JSON / YAML / XML / CSV)
// normalization paths.
fn redacted_scalar() cx.Node {
	return cx.mk_string(redaction_marker)
}

// redact_secrets deep-walks a program-result node and replaces every
// `__cx_secret__` wrapper (cxdm.md §12) with the redaction marker. The
// canonical / text / cx renderer redacts intrinsically inside
// render_element(_to); this pass is the equivalent for the structured
// normalizers (render_json / render_yaml / render_xml / render_delimited),
// which build their own node/Document shapes and never route through
// render_element. It is also reused by the log + err-build boundaries.
// Best-effort single-pass projection (§12.2): the wrapper is dropped and
// the marker substituted; non-secret nodes pass through unchanged.
fn redact_secrets(n cx.Node) cx.Node {
	match n.kind() {
		.element {
			n_el := n.element()
			if n_el.name == secret_marker_name {
				return redacted_scalar()
			}
			// D5: a `[?meta]` wrapper is an inert side-band — for the
			// structured normalizers (JSON / YAML / TOML / MD) it projects
			// to its inner value (the annotation has no native equivalent
			// there; XML preserves it losslessly via `<cx:meta>` elsewhere).
			if n_el.name == meta_marker_name {
				return if n_el.items.len >= 1 { redact_secrets(n_el.items[0]) } else { redacted_scalar() }
			}
			mut items := []cx.Node{cap: n_el.items.len}
			for it in n_el.items {
				items << redact_secrets(it)
			}
			return cx.mk_element(cx.Element{
				name:  n_el.name
				attrs: n_el.attrs
				items: items
				meta:  n_el.meta
				table: n_el.table
			})
		}
		.sequence_node {
			n_seq := n.sequence_node()
			return cx.mk_sequence_node(cx.SequenceNode{ items: n_seq.items.map(redact_secrets(it)) })
		}
		.array_node {
			n_arr := n.array_node()
			return cx.mk_array_node(cx.ArrayNode{ items: n_arr.items.map(redact_secrets(it)) })
		}
		.map_node {
			n_mp := n.map_node()
			mut entries := []cx.MapEntry{cap: n_mp.len()}
			for e in n_mp.entries() {
				entries << cx.MapEntry{
					key_type:  e.key_type
					key_value: e.key_value
					// a declared entry keeps its placeholder
					value:     if e.is_decl() { e.value } else { redact_secrets(e.value) }
				}
			}
			return cx.mk_map_node(cx.MapNode{ es: entries })
		}
		else {
			return n
		}
	}
}

// render selects the renderer keyed by `target` and produces the
// program output as a string. Empty / NULL target defaults to "text"
// per `audits/code_abi_v1.md (retired) §3.1`.
// fn_not_serializable_message is the ONE CXER0291 (E_FN_NOT_SERIALIZABLE,
// §8.6) diagnostic, shared by every serialization boundary that can meet a
// function value (here, and api.v's two program-result boundaries).
//
// #1142 rider 5: the message now names the FIX. The old text stated the rule
// and stopped ("a function value is not serialisable"), which was survivable
// while callables rarely escaped; with FE-1's operator values and FE-2/FE-4's
// callables-in-maps the boundary is reached far more often, and the reader's
// next question is always the same one — what do I do instead. The answer is
// "apply it and return the result", so the diagnostic says so. Codes and the
// symbolic name are unchanged; this is the teaching half only.
//
// #1147: the string itself MOVED to Ring 0 (cx.fn_not_serializable_message)
// with the scan that finds the value, so every boundary — the codec registry
// emit seam included — reads one definition. This is the alias that keeps
// this module's existing callers spelling it unqualified.
const fn_not_serializable_message = cx.fn_not_serializable_message

// fn_value_not_serializable is the ONE CXER0291 refusal, in the `?cx.Node`
// err-VALUE shape the stdlib primitives return. The `!`-returning boundaries
// build the same code + message as an EvalError.
fn fn_value_not_serializable() cx.Node {
	return mk_err('cx-err:CXER0291', fn_not_serializable_message)
}

// refuse_fn_value_at_emit is the guard every Ring-1 emit primitive calls on
// the value it is about to serialize (#1147). It returns the refusal when a
// callable is anywhere inside, and `none` otherwise, so a call site reads
// `if r := refuse_fn_value_at_emit(args[0]) { return r }`.
fn refuse_fn_value_at_emit(n cx.Node) ?cx.Node {
	if cx.contains_fn_value(n) {
		return fn_value_not_serializable()
	}
	return none
}

pub fn render(n cx.Node, target string) !string {
	// A function value is opaque and has no faithful data round-trip;
	// reaching this serialization boundary raises CXER0291
	// (E_FN_NOT_SERIALIZABLE, §8.6).
	//
	// #1147: the check is DEEP now. It used to test the root node by
	// identity, so a bare `[?fn …]` program result refused while
	// `[wrap [?fn …]]` and `{op: [+ _ _]}` — the same callable one level in —
	// rendered `[__cx_closure__]` into the output. The top-level behavior for
	// a bare callable is unchanged (same code, same message); what changed is
	// that a NESTED one no longer escapes the rule that already covered it.
	if cx.contains_fn_value(n) {
		return EvalError{
			code:    'cx-err:CXER0291'
			message: fn_not_serializable_message
		}
	}
	t := if target == '' { 'text' } else { target }
	// RULED: MSS-4 (#917): declaration-only map entries `{k: ::T}` have no
	// image on the lossy render targets — refuse (ANC-1 seam discipline),
	// never null or drop. cx/text and round-trip xml carry them.
	if t !in ['text', 'cx', 'xml'] {
		if hit := cx.first_map_declaration_key(n) {
			return EvalError{
				code:    'cx-err:CXER0100'
				message: 'declaration-only map entry `${hit}` has no lossy ${t} image — declarations carry through cx, xml, and the --lossless sidecar modes (cx-err:CXER0100)'
			}
		}
	}
	// RULED: CKEY-1 — json, yaml, xml and the delimited targets write map
	// keys as text: a map holding a compound key refuses by name (its path
	// and its image) rather than writing the image as a string key.
	if t in ['json', 'yaml', 'xml', 'csv', 'tsv'] && cx.has_compound_key(n) {
		cx.refuse_compound_keys(t, flatten_node(n)) or {
			msg := err.msg()
			idx := msg.index(' ') or { -1 }
			return EvalError{
				code:    if idx > 0 { msg[..idx] } else { 'cx-err:CXER0100' }
				message: if idx > 0 { msg[idx + 1..] } else { msg }
			}
		}
	}
	match t {
		'text', 'cx' { return render_canonical(n) }
		'json'       { return render_json(n) }
		'yaml'       { return render_yaml(n) }
		'xml'        { return render_xml(n)! }
		'csv'        { return render_delimited(n, ',')! }
		'tsv'        { return render_delimited(n, '\t')! }
		'svg', 'mermaid', 'png' {
			// Diagram targets are routed BEFORE result evaluation by
			// `eval_code` (they render the program AST + source,
			// not the result). If we reach `render` here, the caller
			// invoked us directly on a result Node — surface a
			// clear "use eval_code with target=…" message.
			return EvalError{
				code:    'cx-err:CXER0001'
				message: "output target '${t}' must be requested through eval_code (renders program AST + source for round-trip)"
			}
		}
		'html', 'markdown' {
			return EvalError{
				code:    'cx-err:CXER0001'
				message: "output target '${t}' requires the reference renderer (Phase 4 follow-up); not yet implemented"
			}
		}
		else {
			return EvalError{
				code:    'cx-err:CXER0100'
				message: "unknown output target '${t}' (accepted: text, cx, json, yaml, xml, csv, tsv, html, markdown, svg, mermaid)"
			}
		}
	}
}

// render_canonical is the text/cx renderer. The two targets produce
// the same output at Phase 3.11 — both are canonical CX. They diverge
// once richer formatting lands (text gets unquoted-when-possible scalar
// rendering; cx stays strictly canonical).
// render_canonical is THE §11.1a EV-RESULT-IMAGE producer (normative,
// spec/03-approved/core/code.md — rules R1–R6): the same image the `cx` run
// surface prints for the default text target AND the image the
// conformance harness grades out-text against (stream 22 W1 unified
// both on this one function; the harness carries no mirror renderer).
pub fn render_canonical(n cx.Node) string {
	// cx-core-code#422: a plain element tree is written once, into a builder of its size
	if n.kind() == .element {
		e := n.element()
		if render_plain_ok(e) {
			return render_plain(e)
		}
	}
	return render_node(n)
}

fn render_node(n cx.Node) string {
	match n.kind() {
		.text_node {
			n_txt := n.text_node()
			return n_txt.value
		}
		// I1 row 9 (L78): the authorable variable hole renders `$name` —
		// the same spelling the data emitter produces.
		.hole_node {
			n_hole := n.hole_node()
			return '\$${n_hole.name}'
		}
		.scalar_node {
			return render_scalar(n.scalar_node())
		}
		.element {
			return render_element(*n.element())
		}
		.sequence_node { return cx.cx_emit_sequence_inline(*n.sequence_node(), true) }
		// cx-examples#249: the evaluator's array is a cx.ArrayNode; it renders exactly as
		// the marker Element did (its items may hold the evaluator's markers)
		.array_node { return render_element(cx.Element{ name: cx_arr_name, items: n.array_items() }) }
		.map_node { return render_map_node(*n.map_node()) }
		.iterator_node {
			// materialize to Sequence at the host
			// boundary. Force-pull via iterate() so the memo is
			// fully populated before paren-comma render. Each item
			// is rendered through `render_node` recursively so nested
			// cx_seq_name / cx_arr_name markers (produced by
			// combinators like `[?zip]` / `[?enumerate]` /
			// `[?chunks]` / `[?partition]`) render in their canonical
			// paren / bracket forms rather than as raw element heads.
			items := iterate(n)
			mut parts := []string{cap: items.len}
			for it in items {
				parts << render_seq_item(it)
			}
			return '(${parts.join(', ')})'
		}
		// DATA↔PROGRAM seam: an embedded pure-DATA node value (from a `node_lit`
		// literal or a `[$cx:parse]` subtree — comments included) renders
		// through the data CX emitter so `cx file.cx` (eval) matches
		// `cx --from=cx --to=cx file.cx` (data) byte-for-byte.
		// CXDirectiveNode is the `[?cx …]` PI/config namespace (#421) —
		// preserved verbatim per code.md §13.2 (include resolution is opt-in).
		// EvalDirectiveNode is a directive carried as DATA (a `[$cx:parse]`
		// of directive-bearing source, #436) — it renders as its CX surface
		// form via the data emitter, never as a V struct repr.
		// CommentNode (#962): ast.md gives the Comment node exactly one CX
		// spelling; without this arm it fell to the debug-print `else` and
		// printed a raw V struct image into program output.
		.raw_text_node, .entity_ref_node, .doctype_decl, .entity_decl_node,
		.element_decl_node, .attlist_decl_node, .notation_decl_node,
		.pe_reference_node, .conditional_sect_node, .document_node,
		.cx_directive_node, .eval_directive_node, .comment_node, .block_content_node {
			return cx.cx_emit_node_str(n, true)
		}
		// a PathNode value is its canonical terse form (canonical.md §2.12;
		// cx-core-data#10), as render_node_to below writes it
		.path_node {
			return cx.render_path(*n.path_node())
		}
		else {
			return '<${n}>'
		}
	}
}

// render_node_to writes the canonical rendering of `n` directly to
// `b`. Functionally identical to `render_node(n)` but avoids
// allocating intermediate strings — the streaming path in
// `StreamCtx.emit_node` calls this to keep the per-yield render
// hot-loop free of per-attribute / per-child string-concat
// allocations (§11.6 gate 15 throughput).
pub fn render_node_to(mut b strings.Builder, n cx.Node) {
	match n.kind() {
		.text_node {
			n_txt := n.text_node()
			b.write_string(n_txt.value)
		}
		.scalar_node {
			render_scalar_to(mut b, n.scalar_node())
		}
		.element {
			render_element_to(mut b, *n.element())
		}
		// #804 leg 2 — THE HOT ARM. A lazy record whose span the scan
		// certified as already-canonical (804-1d) writes those bytes
		// straight through the recorded rewrite offsets: no parse, no
		// AST, no allocation. Anything else materialises and renders
		// like the element it is.
		//
		// This fires on the record's PROVENANCE — "these bytes are
		// already the canonical image" — and never on the shape of the
		// program. `[yield $u]` is fast here because it demands no
		// structure, not because anything recognises it.
		.lazy_record {
			n_lr := n.lazy_record()
			if n_lr.canonical {
				render_lazy_canonical_to(mut b, *n.lazy_record())
			} else {
				render_element_to(mut b, n_lr.force_or_panic())
			}
		}
		.sequence_node { b.write_string(cx.cx_emit_sequence_inline(*n.sequence_node(), true)) }
		.array_node { render_element_to(mut b, cx.Element{ name: cx_arr_name, items: n.array_items() }) } // cx-examples#249
		.map_node { b.write_string(render_map_node(*n.map_node())) }
		.iterator_node {
			// materialize to Sequence at the host
			// boundary. Force-pull via iterate() so the memo is
			// fully populated before paren-comma render. Recursive
			// per-item render keeps nested marker-named elements
			// (paren / bracket) canonical.
			items := iterate(n)
			b.write_string('(')
			for i, it in items {
				if i > 0 { b.write_string(', ') }
				render_seq_item_to(mut b, it)
			}
			b.write_string(')')
		}
		// DATA↔PROGRAM seam: render embedded pure-DATA node values via the data
		// CX emitter (see render_node above; CXDirectiveNode per #421,
		// EvalDirectiveNode per #436, CommentNode per #962, BlockContentNode per
		// #1577 — a `[|…|]` span crosses the seam whole).
		.raw_text_node, .entity_ref_node, .doctype_decl, .entity_decl_node,
		.element_decl_node, .attlist_decl_node, .notation_decl_node,
		.pe_reference_node, .conditional_sect_node, .document_node,
		.cx_directive_node, .eval_directive_node, .comment_node, .block_content_node {
			b.write_string(cx.cx_emit_node_str(n, true))
		}
		// a PathNode value renders as its canonical terse form (canonical.md
		// §2.12), as the data emitter writes it (cx-core-data#10), never the
		// host's debug repr
		.path_node {
			b.write_string(cx.render_path(*n.path_node()))
		}
		else {
			b.write_string('<')
			b.write_string('${n}')
			b.write_string('>')
		}
	}
}

fn render_scalar_to(mut b strings.Builder, n cx.ScalarNode) {
	// cx-core-code#77: a bytes value outside an ascribing context renders as
	// its image with the postfix ascription (`0x6869::bytes`), the item
	// position's rule (#933) — quoted it re-read as the STRING '0x6869'.
	if n.data_type == .bytes_type && n.value.is_string() {
		b.write_string(cx.cx_typed_collection_scalar_public(n))
		return
	}
	// atoms (data_type == .atom_type) carry their name in the
	// string ScalarValue but MUST render as `:name`, not as a quoted
	// string. Without this branch program output emits `"ok"` for `:ok`
	// and breaks round-trip through `cx eval` / playground.
	if n.data_type == .atom_type {
		if n.value.is_string() {
			b.write_string(':')
			b.write_string(n.value.string_value())
			return
		}
	}
	// bigint scalars carry their digits as a string value but are NUMERIC —
	// render bare (no quotes), matching the data emitter's cx_scalar so the
	// program result and the canonical-CX emitter agree. A bare over-i64
	// integer re-parses back to bigint (D-H auto-promotion), so this is
	// lossless.
	if n.data_type == .bigint_type {
		if n.value.is_string() {
			b.write_string(n.value.string_value())
			return
		}
	}
	// I1 stream 11 (2b): decimal scalars are NUMERIC — render bare; a bare
	// fixed-point image re-parses back to decimal, so this is lossless
	// (quoting it would flip the kind to string on re-parse).
	if n.data_type == .decimal_type {
		if n.value.is_string() {
			b.write_string(n.value.string_value())
			return
		}
	}
	// duration / period scalars carry their verbatim CX form (`1h30m`, `3mo`)
	// as a string but render BARE — they are typed temporal spans, not strings.
	if n.data_type == .duration_type || n.data_type == .period_type {
		if n.value.is_string() {
			b.write_string(n.value.string_value())
			return
		}
	}
	// #1378: date / datetime scalars park their canonical literal in a string
	// payload and render BARE — code.md §11.1a R2: "Date- and datetime-TYPED
	// scalars render their canonical literal bare — the value re-parses to the
	// same type". Quoting them (`'2026-01-01'`) re-parsed as a STRING, the
	// silent kind flip canonical.md §2.6a (CO-12) names a conformance failure;
	// the element-body and array-item arms already rendered them bare, and
	// `[$cx:emit]` agreed — only the top-level / item / map-value path quoted.
	if n.data_type == .date_type || n.data_type == .datetime_type || n.data_type == .time_type {
		if n.value.is_string() {
			b.write_string(n.value.string_value())
			return
		}
	}
	v := n.value
	match v.kind() {
		.string_kind {
			// RULED: FE-7 (#1148) — a string scalar standing on its own
			// (a top-level result, a `[?for]` yield line) takes the ONE
			// string rule, §11.1a R2 → R6 (`cx.cx_collection_string`):
			// bare iff bare-safe in BOTH readings and non-auto-typing.
			// `A` prints `A`, `'hello world'` and `'2026-01-01'` keep
			// their quotes. Quoting follows the VALUE, never provenance.
			// RULED: STRQ-1 (#1691) — a duration-shaped STRING (`'5m'`) is
			// no exception: its bare image reads back as a duration, so it
			// quotes like every other auto-typing string.
			b.write_string(cx.cx_collection_string(v.string_value()))
		}
		.int_kind    { b.write_string(v.int_value().str()) }
		.float_kind  { b.write_string(cx.cx_format_float(v.float_value())) }
		.bool_kind   { b.write_string(v.bool_value().str()) }
		.null_kind   { b.write_string('null') }
	}
}

// attr_needs_typed_render reports whether an attribute must be rendered
// through the shared type-aware authority `cx.cx_attr_scalar` rather than
// the value-only path below.
//
// #991 (RULED: CO-12): the answer is now "every attribute that CARRIES a
// type and is not a `string`". The old rule exempted the types
// `type_name_is_auto_recoverable` names — int / float / bool / null /
// date / datetime — on the theory that a value-only render reproduces
// their image. That held for int / bool / null and FAILED for the other
// two, because the value-only path decides from the `ScalarValue` union
// alone and the union cannot express the kind:
//
//   • `date` / `datetime` park their verbatim CX image in a *string*
//     payload, so `render_attr_value` read them as strings and
//     `needs_quoted_attr` quoted the digit-led image — `on='2026-08-25'`
//     re-parses as a STRING. (spec/03-approved/stdlib/format.md §2.1 deviation 1.)
//   • `float` reached `v.str()`, V's formatting policy, instead of the
//     CX-owned Ryū image the rest of the language uses — `r=1.5`, which
//     re-parses as a DECIMAL, and which COLLIDES with decimal 1.5's own
//     canonical image. (deviation 2; the #976 address-collision class.)
//
// That is exactly the trap `cx_attr_scalar_parts` was split out to close
// for pretty / diff-friendly under #978 (RULED: CO-3). Canonical and
// compact now share the same one decision, so quoting is decided from the
// scalar's TYPE in every form. Untyped and reference attributes keep the
// value-only rendering, and so does `string` — its program-reader-strict
// quoting (`needs_quoted_attr`) is the deliberate divergence documented
// there.
fn attr_needs_typed_render(a cx.Attribute) bool {
	if a.is_ref {
		return false
	}
	dt := a.data_type() or { return false }
	return dt != 'string'
}

fn render_attr_value_to(mut b strings.Builder, v cx.ScalarValue) {
	match v.kind() {
		.string_kind {
			// RULED: STRQ-1 (#1691): a duration-shaped string quotes here too
			// (`needs_quoted_attr` → `cx_would_autotype` names the shape).
			if needs_quoted_attr(v.string_value()) {
				b.write_string(choose_render_quote(v.string_value()))
			} else {
				b.write_string(v.string_value())
			}
		}
		.int_kind    { b.write_string(v.int_value().str()) }
		.float_kind  { b.write_string(cx.cx_format_float(v.float_value())) }
		.bool_kind   { b.write_string(v.bool_value().str()) }
		.null_kind   { b.write_string('null') }
	}
}

fn render_element_to(mut b strings.Builder, n cx.Element) {
	// RULED: 1363-b — a `[?quote]` value's CX TEXT image is the LOWERED
	// SOURCE FORM (canonical.md §11.4, semantic_value_model.md §2 L78),
	// never the emitter-internal reserved-prefix lift. Handled here (and in
	// render_element) so EVERY canonical/text/cx path lowers — the answer
	// print a case's out-text grades, a quote value riding in a tuple or an
	// element body, and the diagram's output subject alike. The lift stays
	// the XML projection of code.md §6.4.3.3 (program_xml.v), so it reaches
	// no CX text and is never parse input: E210 stays intact.
	if img := quote_lift_image_in_place(cx.mk_element(n)) {
		b.write_string(img)
		return
	}
	// Secret redaction (cxdm.md §12.2): a `__cx_secret__` wrapper emits
	// the redaction marker, never the underlying value. Handled here (and
	// in render_element) so EVERY canonical/text/cx path redacts — direct
	// render_canonical callers (gate, store, format/canonical, §9.2
	// stringification) and iterator-materialized items included.
	// cx-core-data#12 (cxdm.md §8: the parse-AST → CXDM direction loses
	// nothing): a body-position reference `[ref @s-1]` carries its target on
	// the element's meta, not as an item — written as the data emitter
	// writes it (cx_emit_element), never as a bare [ref].
	if br := n.body_ref() {
		b.write_string('[ref @')
		b.write_string(br)
		b.write_string(']')
		return
	}
	if n.name == secret_marker_name {
		b.write_string(choose_render_quote(redaction_marker))
		return
	}
	// D5: a `[?meta]` wrapper renders transparently as its inner value —
	// the annotation is an inert side-band, invisible to CX/text output.
	if n.name == meta_marker_name {
		if n.items.len >= 1 {
			render_node_to(mut b, n.items[0])
		}
		return
	}
	// `:table` block — delegate to the cx-module emitter (see render_element).
	if _ := n.table_opt() {
		b.write_string(cx.cx_emit_node_str(cx.mk_element(n), false))
		return
	}
	if n.name == '' {
		for i, it in n.items {
			if i > 0 { b.write_string('\n') }
			render_node_to(mut b, it)
		}
		return
	}
	if n.name == cx_seq_name {
		b.write_string('(')
		for i, it in n.items {
			if i > 0 { b.write_string(', ') }
			render_seq_item_to(mut b, it)
		}
		b.write_string(')')
		return
	}
	if n.name == cx_arr_name {
		b.write_string('[')
		for i, it in n.items {
			if i > 0 { b.write_string(', ') }
			render_arr_item_to(mut b, it)
		}
		// RULED: KWARR-1 — `[true]` is the element `true` (lexicon [L83] rule 3);
		// the one-item array of a keyword keeps its comma, as the canonical
		// writer does (canonical.md §2.11.2).
		if arr_is_one_keyword(n) {
			b.write_string(',')
		}
		b.write_string(']')
		return
	}
	// §9 / decision (a): typed-array body canonical render.
	if rendered := try_render_array_element(n) {
		b.write_string(rendered)
		return
	}
	b.write_string('[')
	b.write_string(n.name)
	// emit ElementMeta (anchor / merge / id / data_type) so the
	// `text`/`cx` render targets round-trip canonical-CX attribute
	// syntax (e.g. `[section :id "intro"]`). Without this, modify
	// pipelines that preserve `el.meta` through spine copies emit
	// truncated output where `:id intro` collapses to a bare scalar
	// child. Mirrors `cx_build_meta` in `vcx/cx/emitter_cx.v`.
	if a := n.anchor()    { b.write_string(' &'); b.write_string(a) }
	if m := n.merge()     { b.write_string(' *'); b.write_string(m) }
	if id := n.id()       { b.write_string(' #'); b.write_string(id) }
	if dt := n.data_type() { b.write_string('::'); b.write_string(dt) }
	for a in n.attrs {
		b.write_string(' ')
		// D3: an atom or a non-auto-recoverable typed attribute carries a
		// `:`-sigil / glued `::T` surface — delegate to the single source of
		// truth so both renderers agree. Untyped / auto-recoverable / ref
		// attributes keep the existing value-only path (no churn).
		if attr_needs_typed_render(a) {
			b.write_string(cx.cx_attr_scalar(a))
			continue
		}
		b.write_string(a.name)
		b.write_string('=')
		render_attr_value_to(mut b, a.value)
	}
	parent_scalar_typed := if dt := n.data_type() { !dt.ends_with('[]') } else { false }
	for idx, it in n.items {
		adjacent := body_item_has_adjacent_sibling(n.items, idx)
		if it.is_element() && it.element_head().name.starts_with(cx_slot_prefix) {
			it_el := it.element()
			b.write_string(' :')
			b.write_string(it_el.name[cx_slot_prefix.len..])
			b.write_string(' ')
			if it_el.items.len > 0 {
				render_body_item_to(mut b, it_el.items[0], adjacent, parent_scalar_typed)
			}
		} else {
			b.write_string(' ')
			render_body_item_to(mut b, it, adjacent, parent_scalar_typed)
		}
	}
	b.write_string(']')
}

// render_body_item_to renders a child node of an Element body.
//
// render_body_item_to renders a child node of an Element body.
//
// A TextNode in BODY position renders QUOTED — §11.1a R4. FE-7 (#1148)
// retired the ORIGINAL argument for this rule (task #43, 2026-05-23: keep a
// visual round trip with the quoted source surface, so a consumer can tell a
// quoted-source TextNode from a constructed one). That argument is dead:
// provenance is not value-level information, and source-faithfulness belongs
// to `cx fmt`. The rule survives on a DIFFERENT, measured ground — the one
// R4's parenthetical always claimed and never showed:
//
//   THE BARE IMAGE IS LOSSY IN A MIXED BODY. The data reader absorbs the
//   separator between a bare text run and its next element sibling into the
//   text: `[d x [a 1]]` reads back as text `'x '`, not `'x'`. `cx canonical`
//   is not even a fixpoint over it — `[d 'x' [a 1]]` canonicalizes to
//   `[d x [a 1]]`, whose canonical is `[d 'x ' [a 1]]`, at a DIFFERENT Tier-1
//   hash. Emitting bare here therefore changes the VALUE across any consumer
//   that re-reads the image, and the journal is one: stdlib_journal.v writes
//   entries with render_canonical and replays them through cx.parse, so a
//   bare `[delegation d-1 [tenant acme] …]` came back as `'d-1 '` and the
//   authz durability fixtures (authz-063/064/067), the migration byte count
//   and the vc signature goldens all moved. Measured on the FE-7 wave.
//
// This is NOT the producer split #1148 filed: BOTH result renderers already
// quoted body position identically, so nothing here was ever spelled two
// ways. The split was in collection-ITEM position (see render_seq_item_to).
// The underlying reader defect is worth its own issue; until it is fixed,
// body position is not a place a bare string can survive.
//
// Whitespace-only TextNodes (used internally for separator hygiene
// inside mixed-content elements) render bare so we do not noise up the
// output with `" "` markers.
// body_item_has_adjacent_sibling reports whether the item at `idx` will be
// emitted next to ANOTHER body item — the question `cx_body_text_run` asks
// before it lets a text run go bare, mirrored here so the two writers answer
// it the same way (RULED: 1566-c, #1566). The data emitter's own predicate is
// `cx_has_adjacent_emitted_item`; a comment or a hole is skipped there because
// neither contributes a separator the re-read would absorb into the run.
//
// Separator absorption is symmetric, so ANY other emitted item — before or
// after — is enough: `[d [a 1] x]` re-reads its text as `' x'`, and
// `[d x [a 1]]` as `'x '`.
fn body_item_has_adjacent_sibling(items []cx.Node, idx int) bool {
	for j, it in items {
		if j == idx {
			continue
		}
		if it.is_comment_node() || it.is_hole_node() {
			continue
		}
		return true
	}
	return false
}

fn render_body_item_to(mut b strings.Builder, n cx.Node, has_adjacent_sibling bool, parent_scalar_typed bool) {
	if n.is_text_node() {
		n_txt := n.text_node()
		// An empty or whitespace-only run takes the same rule (code.md §11.1a R4,
		// R6: the empty string quotes): written raw it read back as no child, so
		// `[note '']` came back from a journal as `[note]` (cx-core-code#211).
		// RULED: 1566-c — ONE quoting rule for a TEXT body item, the DATA
		// emitter's own: quote only what a bare run would not round-trip. This
		// renderer quoted every text run, so `cx FILE` answered
		// `[p 'hello world']` where `cx --from=cx --to=cx FILE` answered
		// `[p hello world]` — the same value in two spellings, from two copies
		// of one rule. The STRING SCALAR arm below keeps its quoted image: a
		// different node kind with its own round-trip rule.
		b.write_string(cx.cx_text_body_string(n_txt.value, has_adjacent_sibling))
		return
	}
	// A discrete date/datetime scalar in body position (a typed-list item, e.g.
	// `[ds 2024-01-15 2024-02-20]`) renders BARE — its value re-auto-types to a
	// date on round-trip, whereas the generic render_scalar would quote it (a
	// date's value is carried as a string), which would re-parse as a string and
	// LOSE the date type. Matches render_array_scalar_item's drop-annotation form.
	// A bytes scalar in body position likewise renders BARE (`0x3a7bd3e2` /
	// `SGVsbG8=`), matching the data emitter's cx_scalar — the enclosing
	// `::bytes` ascription re-types the token on round-trip, whereas quoting
	// would churn the canonical surface (#457). A top-level bytes result
	// (no ascription context) carries the postfix ascription (render_scalar_to).
	if n.is_scalar_node() {
		if (n.scalar_kind() == .date_type || n.scalar_kind() == .datetime_type || n.scalar_kind() == .time_type
			|| n.scalar_kind() == .bytes_type) && n.scalar_value().is_string() {
			b.write_string(n.scalar_value().string_value())
			return
		}
		// RULED: 1566-c — a plain (non-`::T`-headed) STRING scalar in body
		// position takes the SAME rule as the TextNode arm above, because the
		// data emitter's body loop routes both through `cx_body_text_run` and
		// the two arms must agree or they oscillate against each other (the
		// comment `cx_write_inline_body`'s `.scalar_node` arm carries). A
		// QUOTED source token parses to a string ScalarNode here and a bare
		// prose run to a TextNode, so leaving this arm behind gave ONE value
		// two images by provenance: `[$format:canonical $w]` answered
		// `[s 'text']` for a program literal and `[s text]` for the same
		// document re-read (format-026..029, red while only the text arm had
		// moved).
		if !parent_scalar_typed && n.scalar_kind() == .string_type
			&& n.scalar_value().is_string() {
			b.write_string(cx.cx_text_body_string(n.scalar_value().string_value(),
				has_adjacent_sibling))
			return
		}
		b.write_string(render_scalar_body(n.scalar_node()))
		return
	}
	// A `name==''` sequence wrapper (the multi-value shape produced by a
	// nested `[?for]` comprehension) renders newline-joined at top level,
	// but inside a named element's body that form is non-round-trippable.
	// In body position it serialises as a paren sequence `(a, b, c)` —
	// the canonical sequence-value form (program-conc-018).
	if n.is_element() && n.element_head().name == '' {
		n_el := n.element()
		b.write_string('(')
		for i, it in n_el.items {
			if i > 0 { b.write_string(', ') }
			render_node_to(mut b, it)
		}
		b.write_string(')')
		return
	}
	// #962 — a LINE comment (`# …`) in element-body position keeps its
	// terminating newline: the form runs to end-of-line, so an inline emit
	// would swallow every following sibling (and the closing `]`) on
	// re-parse — silent document truncation, a worse defect than the struct
	// dump this arm replaces. Block comments `[;…]` are self-delimiting and
	// stay inline via render_node_to.
	if n.is_comment_node() {
		n_cm := n.comment_node()
		if n_cm.is_line {
			b.write_string('# ')
			b.write_string(n_cm.value)
			b.write_string('\n')
			return
		}
	}
	render_node_to(mut b, n)
}

// render_scalar_body is `render_scalar` with the BODY-position string rule:
// a string payload ALWAYS quotes. It differs from render_scalar in exactly
// one arm, and only because body position cannot carry a bare string without
// losing its separator to the next sibling — see render_body_item_to for the
// measurement. Every non-string kind keeps its own image, so the split is one
// arm wide and cannot drift into a second spelling for anything else.
fn render_scalar_body(n cx.ScalarNode) string {
	// Kinds that park a verbatim CX image in a string payload and render
	// BARE on their own account (numeric / temporal / atom) — unchanged.
	// date / datetime / bytes never reach here: render_body_item handles
	// them one arm earlier, also bare.
	if n.data_type in [.atom_type, .bigint_type, .decimal_type, .duration_type,
		.period_type] {
		return render_scalar(n)
	}
	v := n.value
	if v.is_string() {
		// RULED: STRQ-1 (#1691): a duration-shaped string quotes like any other.
		return choose_render_quote(v.string_value())
	}
	return render_scalar(n)
}

pub fn render_scalar(n cx.ScalarNode) string {
	// cx-core-code#77: see render_scalar_to.
	if n.data_type == .bytes_type && n.value.is_string() {
		return cx.cx_typed_collection_scalar_public(n)
	}
	// atoms render with leading `:` from the wrapper's
	// data_type; see render_scalar_to for the rationale.
	if n.data_type == .atom_type {
		if n.value.is_string() {
			return ':' + (n.value.string_value())
		}
	}
	// bigint renders bare (numeric); see render_scalar_to for the rationale.
	if n.data_type == .bigint_type {
		if n.value.is_string() {
			return n.value.string_value()
		}
	}
	// decimal renders bare (I1 2b — numeric; quoting would flip the kind).
	if n.data_type == .decimal_type {
		if n.value.is_string() {
			return n.value.string_value()
		}
	}
	// duration / period render bare (typed temporal spans, not strings).
	if n.data_type == .duration_type || n.data_type == .period_type {
		if n.value.is_string() {
			return n.value.string_value()
		}
	}
	// #1378: date / datetime render bare (§11.1a R2); see render_scalar_to.
	if n.data_type == .date_type || n.data_type == .datetime_type || n.data_type == .time_type {
		if n.value.is_string() {
			return n.value.string_value()
		}
	}
	v := n.value
	match v.kind() {
		.string_kind {
			// RULED: FE-7 (#1148) — the ONE string rule; see
			// render_scalar_to (STRQ-1: duration-shaped strings included).
			return cx.cx_collection_string(v.string_value())
		}
		.int_kind    { return v.int_value().str() }
		.float_kind  { return cx.cx_format_float(v.float_value()) }
		.bool_kind   { return v.bool_value().str() }
		.null_kind   { return 'null' }
	}
}

// choose_render_quote picks the quote STYLE once the §11.1a R6 decision to
// quote has already been made. Since #563 it delegates to the shared
// single-line §2.3 chooser (no `'` → single-quoted; has `'` no `"` →
// double-quoted; both → single-quoted with `\'` escape) so the escape
// rules live in exactly one place. It deliberately bypasses the
// canonical emitter's multiline triquote branch: the result image keeps
// raw newlines inside the quoted form — the shape the entire fixture
// corpus is blessed against (csv:emit, to-format, triquote literals, …).
//
// WHETHER to quote is not decided here. Since FE-7 (#1148) every VALUE
// position that both result producers share goes through one authority —
// `cx.cx_collection_string` (§11.1a R6: scalar, sequence item, map value) or
// `cx.cx_array_item_string` (R6's array exception). The remaining direct
// callers are positions whose quoting is NOT the R6 question: a redaction
// marker, an attribute value (program-reader-strict `needs_quoted_attr`, the
// deliberate divergence documented at attr_needs_typed_render), a typed-array
// body item, and element-BODY text (where the bare image is lossy — see
// render_body_item_to).
fn choose_render_quote(s string) string {
	return cx.cx_choose_quote_render(s)
}

// ── §9 / decision (a): canonical array-body render ─────────────────────────
//
// A typed-array element body (`data_type` `T[]`, all-scalar items) renders
// per lexicon.ebnf §9 (D1): drop the REDUNDANT `::T[]`
// annotation and use the minimal array SIGNAL.
//   - int/float/bool/date/datetime (auto-array on whitespace): drop the
//     annotation, whitespace-separated, items as bare literals (dates emit
//     UNQUOTED so they re-auto-type to date, not string);
//   - string (whitespace would be prose): drop the annotation, COMMA-
//     separated, items bare-when-safe (quoted only when a bare token would
//     re-parse as a non-string / split / be ambiguous);
//   - a SINGLE non-string scalar would re-parse as a scalar, so its array-
//     ness has no whitespace signal → keep `::T[]` (a string singleton uses
//     the trailing-comma form instead);
//   - non-recoverable element types (sized ints, decimal, bigint, bytes,
//     atom, f16) and the empty array keep `::T[]` (type not inferrable).
// Heterogeneous bodies are an ArrayNode child (data_type none), not this
// path — they render as a nested array literal `[head [a, b, c]]` (D1, 1b).
// The drop/comma/trailing decision lives in `cx.array_render_plan` so this
// renderer and the canonical-CX emitter share one rule (no two-copy drift).

// needs_quote_string_item reports whether a string item of a comma array
// must be quoted to round-trip as a string (would otherwise split, re-parse
// as a non-string scalar, or carry a reserved leading sigil).
fn needs_quote_string_item(s string) bool {
	if s.len == 0 { return true }
	for c in s {
		// a C0 control byte or DEL is written quoted, escaped (canonical.md §2.4)
		if c < 0x20 || c == 0x7f { return true }
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` || c == `,`
			|| c == `[` || c == `]` || c == `(` || c == `)` || c == `{`
			|| c == `}` || c == `'` || c == `"` || c == `&` {
			return true
		}
	}
	if cx.cx_would_autotype(s) { return true }
	// the data writer's array rule: a digit-led word that is no number quotes
	// (the program reader refuses it bare in an array literal, 1559-d)
	if cx.cx_digit_led_word(s) { return true }
	// the data writer's array rule (cx-core-data#4): a `$`-led word, one opening
	// with a multibyte name character, or one holding ` #` re-reads otherwise bare
	if s[0] == `$` || cx.cx_multibyte_name_lead(s) || s.contains(' #') { return true }
	if s[0] == `@` || s[0] == `:` || s[0] == `#` { return true }
	return false
}

// render_array_scalar_item renders one item of a typed-array body. The
// explicit `::T[]` head pins the element type, so a bare-eligible string item
// stays BARE (`[tags::string[] admin user]`) — it is quoted only when the bare
// form would split or re-type. Dates/datetimes emit unquoted. This mirrors the
// cx-module data emitter (cx_emit_array_item) so `cx fmt` / `cx canonical` and
// the program renderer produce identical canonical text for a typed array.
// (`drop_ann` is retained in the signature for the shared array_render_plan
// contract; the plan now always keeps the annotation.)
fn render_array_scalar_item(s cx.ScalarNode, string_item bool, drop_ann bool) string {
	if s.data_type == .date_type || s.data_type == .datetime_type || s.data_type == .time_type
		|| s.data_type == .bytes_type {
		if s.value.is_string() {
			return s.value.string_value()
		}
	}
	if string_item && s.value.is_string() {
		v := s.value.string_value()
		if needs_quote_string_item(v) {
			return choose_render_quote(v)
		}
		return v
	}
	return render_scalar(s)
}

// try_render_array_element renders a typed-array element body per decision
// (a), or returns none when `n` is not an all-scalar typed array (the caller
// falls through to the generic element render).
fn try_render_array_element(n cx.Element) ?string {
	dt := n.data_type() or { return none }
	if !dt.ends_with('[]') { return none }
	if n.attrs.len > 0 { return none }
	base := dt#[..-2]
	mut scalars := []cx.ScalarNode{}
	for it in n.items {
		if it.is_scalar_node() {
			scalars << it.scalar_node()
		} else {
			return none
		}
	}
	cnt := scalars.len
	drop_ann, use_comma, trailing := cx.array_render_plan(base, cnt)
	mut s := '[${n.name}'
	if a := n.anchor() { s += ' &${a}' }
	if m := n.merge()  { s += ' *${m}' }
	if id := n.id()    { s += ' #${id}' }
	if !drop_ann { s += '::${dt}' }
	if cnt > 0 {
		sep := if use_comma { ', ' } else { ' ' }
		mut parts := []string{cap: cnt}
		for sc in scalars {
			parts << render_array_scalar_item(sc, base == 'string', drop_ann)
		}
		s += ' ' + parts.join(sep)
		if trailing { s += ',' }
	}
	s += ']'
	return s
}

fn render_element(n cx.Element) string {
	// RULED: 1363-b — the lowered source form of a quote value; see
	// render_element_to for the rule and the sentence it restores.
	if img := quote_lift_image_in_place(cx.mk_element(n)) {
		return img
	}
	// cx-core-data#12: the body-position reference — see render_element_to.
	if br := n.body_ref() {
		return '[ref @${br}]'
	}
	// Secret redaction (cxdm.md §12.2) — see render_element_to.
	if n.name == secret_marker_name {
		return choose_render_quote(redaction_marker)
	}
	// D5: a `[?meta]` wrapper renders transparently as its inner value.
	if n.name == meta_marker_name {
		return if n.items.len >= 1 { render_node(n.items[0]) } else { '' }
	}
	// A `:table` block carries its rows/cols in the pooled `table` field,
	// NOT in `items` — this code-module element renderer has no table-block
	// production, so delegate to the cx-module emitter (the same one `cx
	// canonical` / `--to=cx` use), which renders the full
	// `[name [table[col::T …]] rows]` form. Without this, a table that
	// evaluates to itself rendered as a bare `[name::table]` (rows dropped).
	if _ := n.table_opt() {
		return cx.cx_emit_node_str(cx.mk_element(n), false)
	}
	// Top-level program output wrapper (name=''): join items with
	// newlines. This matches the `[?for]` shape where the program
	// returns multiple values.
	if n.name == '' {
		mut lines := []string{cap: n.items.len}
		for it in n.items {
			lines << render_node(it)
		}
		return lines.join('\n')
	}
	// Sequence literal `(a, b, c)`.
	if n.name == cx_seq_name {
		mut parts := []string{cap: n.items.len}
		for it in n.items {
			parts << render_seq_item(it)
		}
		return '(${parts.join(', ')})'
	}
	// Array literal `[a, b, c]`.
	if n.name == cx_arr_name {
		mut parts := []string{cap: n.items.len}
		for it in n.items {
			parts << render_arr_item(it)
		}
		// RULED: KWARR-1 — `[true]` is the element `true` (lexicon [L83] rule 3):
		// the one-item array of a keyword keeps its comma (canonical.md §2.11.2)
		if arr_is_one_keyword(n) {
			return '[${parts[0]},]'
		}
		return '[${parts.join(', ')}]'
	}
	// §9 / decision (a): typed-array body canonical render.
	if rendered := try_render_array_element(n) {
		return rendered
	}
	// Named element. Attributes carry on the head; items render in
	// order, distinguishing labeled-slot children (name prefixed by
	// `__cx_slot:LABEL`) from positional items.
	//
	// cx-core-code#43: one builder for the whole element. The image was
	// grown with `s += …` once per child, which copies everything written
	// so far — quadratic in the child count (32k children 2.9 s against
	// 0.18 s for --json). The pieces and their order are unchanged.
	mut b := strings.new_builder(64 + 16 * n.items.len)
	b.write_string('[')
	b.write_string(n.name)
	// emit ElementMeta (anchor / merge / id / data_type) so the
	// `text`/`cx` render targets round-trip canonical-CX attribute
	// syntax — see render_element_to for rationale.
	if a := n.anchor()    { b.write_string(' &${a}') }
	if m := n.merge()     { b.write_string(' *${m}') }
	if id := n.id()       { b.write_string(' #${id}') }
	if dt := n.data_type() { b.write_string('::${dt}') }
	for a in n.attrs {
		if attr_needs_typed_render(a) {
			b.write_string(' ')
			b.write_string(cx.cx_attr_scalar(a))
			continue
		}
		b.write_string(' ${a.name}=')
		b.write_string(render_attr_value(a.value))
	}
	parent_scalar_typed := if dt := n.data_type() { !dt.ends_with('[]') } else { false }
	for idx, it in n.items {
		adjacent := body_item_has_adjacent_sibling(n.items, idx)
		if it.is_element() && it.element_head().name.starts_with(cx_slot_prefix) {
			it_el := it.element()
			label := it_el.name[cx_slot_prefix.len..]
			body := if it_el.items.len > 0 {
				render_body_item(it_el.items[0], adjacent, parent_scalar_typed)
			} else { '' }
			b.write_string(' :${label} ')
			b.write_string(body)
		} else {
			b.write_string(' ')
			b.write_string(render_body_item(it, adjacent, parent_scalar_typed))
		}
	}
	b.write_string(']')
	return b.str()
}

// render_seq_item renders one item of a rendered collection literal
// (`(…)` sequence, `[…]` array, `{…}` map value). Identical to
// `render_node` except for the bare `name==''` wrapper — the multi-value
// / absence shape produced by comprehensions and the conditional
// no-branch channel. At top level that wrapper renders newline-joined
// (empty string when empty), but INSIDE a collection literal the bare
// form is a hole: an empty `[?for]` result between commas emitted
// `((), , ())`, and a multi-item one emitted a raw newline mid-sequence —
// neither is parseable CX (#438). In item position the wrapper follows
// cxdm §2 ("every value is a sequence; a single value is a sequence of
// one"): a SINGLETON wrapper is its item and renders as it, while the
// empty and multi-item shapes serialise as a paren sequence — `()` /
// `(a, b)` — the canonical sequence-value form `render_body_item`
// already uses for element bodies (program-conc-018). Every empty item
// in a rendered sequence has ONE spelling and the emitted text re-parses.
fn render_seq_item(n cx.Node) string {
	if n.is_element() && n.element_head().name == '' {
		n_el := n.element()
		if n_el.items.len == 1 {
			return render_seq_item(n_el.items[0])
		}
		mut parts := []string{cap: n_el.items.len}
		for it in n_el.items {
			parts << render_seq_item(it)
		}
		return '(${parts.join(', ')})'
	}
	// #620: a TextNode in ITEM position (a `(…)` sequence entry, a `{k: v}`
	// map row value) must round-trip as the SAME string — bare text that
	// would auto-type (`5` → int) or split on a structural char re-imports
	// as a DIFFERENT value, a silent type flip. Observed as the replay
	// lane's records rendering `n: 5` where the live lane rendered `n: '5'`
	// (equal values, the data-parsed one holding TextNode where the program
	// lane holds a string scalar — the #587/#618 lane-parity invariant).
	//
	// RULED: FE-7 (#1148) — the predicate is now `cx.cx_collection_string`,
	// the same one the string-ScalarNode arm below and the data emitter's
	// `cx_emit_collection_item` use. Text and scalar carry ONE string kind,
	// so the two representations must not spell it two ways (the earlier
	// local `needs_quote_string_item` admitted `a.b` / `https://a.com` bare,
	// which the PROGRAM reader cannot read back).
	if n.is_text_node() {
		n_txt := n.text_node()
		return cx.cx_collection_string(n_txt.value)
	}
	// #831 (RULED: 831-1a′): a STRING SCALAR in item position renders
	// bare-when-safe through the SAME authority as the data lane
	// (cx.cx_collection_string). code.md §11.1a R6 has always been the
	// normative rule here — "a string renders BARE iff it is bare-safe AND
	// does not auto-type" — and quoting unconditionally was below it.
	//
	// The earlier attempt (#790/790-1a, 2026-08-15) was reverted for moving
	// the result-image goldens, on the reading that §11.1a meant "program
	// results quote their strings". R6 says the opposite; what the goldens
	// pinned was the pre-R6 behavior. The reason it is safe to land NOW is
	// that the safe SET was the actual defect: it was computed for the data
	// reading alone, so the shared rule emitted `{k: a b}` / `{k: a.b}` /
	// `{k: https://a.com}` — canonical text the PROGRAM reader cannot read
	// back. cx_collection_bare_safe narrows it to the intersection of the
	// two readings, so adopting it here converges the two surfaces onto a
	// spelling that BOTH can read, instead of onto the broken one.
	if n.is_scalar_node() && n.scalar_kind() == .string_type {
		sv := match n.scalar_value().kind() {
			.string_kind { n.scalar_value().string_value() }
			else { cx.scalar_value_str_public(n.scalar_value()) }
		}
		return cx.cx_collection_string(sv)
	}
	// #1378: a date / datetime scalar in ITEM position (a sequence entry, a
	// map row value) renders its canonical literal BARE — §11.1a R2; the array
	// item arm (render_array_scalar_item) and the element-body arm already did,
	// and quoting it here re-parsed the item as a STRING.
	if n.is_scalar_node() && (n.scalar_kind() == .date_type || n.scalar_kind() == .datetime_type || n.scalar_kind() == .time_type)
		&& n.scalar_value().is_string() {
		return n.scalar_value().string_value()
	}
	// #917/MSS-7 exposed (pre-existing): decimal/bigint scalars in item
	// position carry their ascription exactly when the bare image would
	// re-type (annotation-iff-retyping) — `(2::decimal)` emitted `(2)`,
	// a silent re-type to int. ONLY those kinds route through the
	// data lane's rule: its canonical float image is the exponent form,
	// which the program result lane deliberately does not use.
	// #933: bytes joins them — it rendered as a QUOTED STRING here
	// (`(0x2a::bytes, ok)` emitted `('0x2a', ok)`), a silent re-type to
	// string the data lane never had.
	if n.is_scalar_node() && (n.scalar_kind() == .decimal_type || n.scalar_kind() == .bigint_type
		|| n.scalar_kind() == .bytes_type) {
		return cx.cx_typed_collection_scalar_public(n.scalar_node())
	}
	return render_node(n)
}

// render_map_node renders a map value as `{k: v, k: v}` for the PROGRAM
// result lane. RULED: RP-3 (#1206) — this replaces the `__cx_map__` envelope
// arm that used to live in render_element_to / render_element, and it is why
// the program lane cannot simply delegate to `cx.cx_emit_map_inline`:
//
//   • KEYS go through `cx.cx_emit_map_key`, the ONE key rule. (The envelope
//     needed a second rule, `cx_emit_envelope_map_key`, precisely because it
//     erased the key's type; with the type carried there is nothing to
//     guess, and that rule is deleted.)
//   • VALUES go through `render_seq_item`, the PROGRAM item rule. It knows
//     the `__cx_seq__` / `__cx_arr__` marker elements a map value can still
//     hold (the data emitter renders one verbatim as `[__cx_arr__ 1 2]`),
//     and it carries the #620 / #831 / FE-7 string-quoting rules that keep a
//     rendered result re-readable by the PROGRAM reader.
fn render_map_node(m cx.MapNode) string {
	mut parts := []string{cap: m.len()}
	for e in m.entries() {
		// CKEY-1: a compound key's text is its canonical image.
		key_str := if e.is_compound() {
			e.key_str()
		} else {
			cx.cx_emit_map_key(e.key_type, e.key_value)
		}
		// RULED: MSS-4 (#917): a declaration-only entry renders `k: ::T` —
		// declared kind, value ABSENT (never null).
		if e.decl_kind() != '' {
			parts << '${key_str}: ::${e.decl_kind()}'
			continue
		}
		parts << '${key_str}: ${render_seq_item(e.value)}'
	}
	return '{${parts.join(', ')}}'
}

// render_arr_item / render_arr_item_to render one item of an ARRAY LITERAL
// `[a, b, c]` (the `__cx_arr__` marker element).
//
// RULED: FE-7 (#1148). Array position is STRICTER than sequence / map-value
// position and the two arms used to share `render_seq_item`, which produced
// text `cx canonical` REFUSES: a string array of bare names rendered
// `[A, B]`, and re-reading that is "bareword followed by ',' is an ambiguous
// bare array". The authority is now `cx.cx_array_item_string` — the same
// predicate `cx_emit_array_item_literal` applies in the data lane — so a
// bare NAME quotes (`['A', 'B']`) while a boundary-safe token that is not a
// name (`//variant`, `<=x`) stays bare. Everything that is not a string
// payload keeps the shared collection-item rule.
fn render_arr_item(n cx.Node) string {
	if n.is_text_node() {
		n_txt := n.text_node()
		return cx.cx_array_item_string(n_txt.value)
	}
	if n.is_scalar_node() && n.scalar_kind() == .string_type {
		sv := match n.scalar_value().kind() {
			.string_kind { n.scalar_value().string_value() }
			else { cx.scalar_value_str_public(n.scalar_value()) }
		}
		// a string SCALAR array item is always quoted, as the data writer writes
		// it (cx-core-data#4, code.md §11.1a R3): bare it re-reads as a Text node
		// in the data reading, an expression in the program reading
		return cx.cx_choose_quote(sv)
	}
	return render_seq_item(n)
}

fn render_arr_item_to(mut b strings.Builder, n cx.Node) {
	if n.is_text_node() {
		n_txt := n.text_node()
		b.write_string(cx.cx_array_item_string(n_txt.value))
		return
	}
	if n.is_scalar_node() && n.scalar_kind() == .string_type {
		sv := match n.scalar_value().kind() {
			.string_kind { n.scalar_value().string_value() }
			else { cx.scalar_value_str_public(n.scalar_value()) }
		}
		// a string SCALAR array item is always quoted, as the data writer writes
		// it (cx-core-data#4, code.md §11.1a R3): bare it re-reads as a Text node
		// in the data reading, an expression in the program reading
		b.write_string(cx.cx_choose_quote(sv))
		return
	}
	render_seq_item_to(mut b, n)
}

// render_seq_item_to is the streaming counterpart to `render_seq_item`.
// render_lazy_canonical_to writes a certified-canonical span's bytes into
// the builder, substituting `'` at each recorded delimiter offset.
//
// It writes RUNS rather than going through `cx.apply_rewrites`, which
// returns a String and so copies the span once per rewritten record. On the
// §11.4.4 workload every record is rewritten, and the ceiling probe measured
// that one allocation at 22% of the achievable throughput (315.8 -> 246.9
// MB/s). This is the reason the seam is a writer.
fn render_lazy_canonical_to(mut b strings.Builder, l cx.LazyRecord) {
	// ONE memmove, then patch the delimiters in place (#804 leg 5).
	//
	// Writing runs between the rewrite offsets meant one memmove per run —
	// five of them for a typical gate record with two strings, each moving
	// ~20 bytes, so the per-call overhead dominated the copy. Profiling put
	// `_platform_memmove` at ~223 samples on this path. Copying the span
	// whole and then storing four bytes over it is one large move plus four
	// stores.
	//
	// `strings.Builder` is a `[]u8`, so the bytes just written are directly
	// addressable at `base + (offset - l.start)`.
	base := b.len
	unsafe { b.write_ptr(&l.src[l.start], l.end - l.start) }
	for i in 0 .. l.rewrites.len {
		k := base + (l.rewrites.get(i) - l.start)
		if k >= base && k < b.len {
			b[k] = `'`
		}
	}
	if l.deletes.len == 0 {
		return
	}
	// RULED: 1566-c (#1566) — DELETION, the second rewrite this span can need.
	//
	// A lone body string's canonical image is the BARE run (`[name "a"]` renders
	// `[name a]`), which no substitution reaches: the two delimiter bytes have
	// to go. The scan records their offsets; here the span is compacted in
	// place, one forward pass over bytes already in the builder, so the shape
	// the leg-5 comment argues for — ONE memmove, then patch — is unchanged for
	// every record that needs no deletion, and a record that does pays one
	// extra linear pass rather than a materialisation.
	//
	// The offsets arrive in increasing order (the scan walks forward and an
	// element settles its own string before its parent closes), so `next` only
	// moves forward and the compaction is a single merge.
	mut write := base + (l.deletes.get(0) - l.start)
	mut next := 0
	mut read := write
	for read < b.len {
		if next < l.deletes.len && read == base + (l.deletes.get(next) - l.start) {
			next++
			read++
			continue
		}
		b[write] = b[read]
		write++
		read++
	}
	b.go_back_to(write)
}

fn render_seq_item_to(mut b strings.Builder, n cx.Node) {
	if n.is_element() && n.element_head().name == '' {
		n_el := n.element()
		if n_el.items.len == 1 {
			render_seq_item_to(mut b, n_el.items[0])
			return
		}
		b.write_string('(')
		for i, it in n_el.items {
			if i > 0 { b.write_string(', ') }
			render_seq_item_to(mut b, it)
		}
		b.write_string(')')
		return
	}
	// #620 + FE-7: same item-position TextNode rule as render_seq_item.
	if n.is_text_node() {
		n_txt := n.text_node()
		b.write_string(cx.cx_collection_string(n_txt.value))
		return
	}
	// #831 (RULED: 831-1a′) + FE-7 (#1148): the string-scalar item arm the
	// non-streaming twin carries. It was MISSING here, and that was a live
	// break of eval_and_print's byte-equivalence contract, not a stylistic
	// gap: `[?map ("a","b") [using $upper]]` STREAMED `('A', 'B')` while the
	// one-shot path rendered `(A, B)` for the same program. The stale note
	// this replaces claimed the bare-when-safe arm had been reverted — it was
	// reverted in 790-1a and then re-landed under #831 in render_seq_item
	// only, so the twins drifted for two rulings.
	if n.is_scalar_node() && n.scalar_kind() == .string_type {
		sv := match n.scalar_value().kind() {
			.string_kind { n.scalar_value().string_value() }
			else { cx.scalar_value_str_public(n.scalar_value()) }
		}
		b.write_string(cx.cx_collection_string(sv))
		return
	}
	// #917/MSS-7: the same typed-collection-scalar rule as the
	// non-streaming twin (decimal/bigint/bytes ascription carry, #933).
	if n.is_scalar_node() && (n.scalar_kind() == .decimal_type || n.scalar_kind() == .bigint_type
		|| n.scalar_kind() == .bytes_type) {
		b.write_string(cx.cx_typed_collection_scalar_public(n.scalar_node()))
		return
	}
	render_node_to(mut b, n)
}

// render_body_item is the non-streaming counterpart to
// `render_body_item_to` — see that function's doc for why body position
// still quotes after FE-7, and on what evidence.
fn render_body_item(n cx.Node, has_adjacent_sibling bool, parent_scalar_typed bool) string {
	if n.is_text_node() {
		n_txt := n.text_node()
		// RULED: 1566-c — the DATA emitter's rule, shared; see the streaming twin.
		return cx.cx_text_body_string(n_txt.value, has_adjacent_sibling)
	}
	// Discrete date/datetime/bytes scalar → bare (round-trips typed); see
	// render_body_item_to for the rationale.
	if n.is_scalar_node() {
		if (n.scalar_kind() == .date_type || n.scalar_kind() == .datetime_type || n.scalar_kind() == .time_type
			|| n.scalar_kind() == .bytes_type) && n.scalar_value().is_string() {
			return n.scalar_value().string_value()
		}
		// RULED: 1566-c — the data emitter's one rule for a plain string
		// scalar in body position; see the streaming twin.
		if !parent_scalar_typed && n.scalar_kind() == .string_type
			&& n.scalar_value().is_string() {
			return cx.cx_text_body_string(n.scalar_value().string_value(),
				has_adjacent_sibling)
		}
		return render_scalar_body(n.scalar_node())
	}
	// A `name==''` sequence wrapper (the multi-value shape produced by a
	// nested `[?for]` comprehension) renders newline-joined at top level,
	// but inside a named element's body that form is non-round-trippable.
	// In body position it serialises as a paren sequence `(a, b, c)` —
	// the canonical sequence-value form (program-conc-018).
	if n.is_element() && n.element_head().name == '' {
		n_el := n.element()
		mut parts := []string{cap: n_el.items.len}
		for it in n_el.items {
			parts << render_node(it)
		}
		return '(${parts.join(', ')})'
	}
	// #962 — line comment in body position → newline-terminated; see
	// render_body_item_to for the swallowed-sibling rationale.
	if n.is_comment_node() {
		n_cm := n.comment_node()
		if n_cm.is_line {
			return '# ${n_cm.value}\n'
		}
	}
	return render_node(n)
}

fn render_attr_value(v cx.ScalarValue) string {
	match v.kind() {
		.string_kind {
			// RULED: STRQ-1 (#1691): no duration-shaped exception.
			if needs_quoted_attr(v.string_value()) {
				return choose_render_quote(v.string_value())
			}
			return v.string_value()
		}
		.int_kind    { return v.int_value().str() }
		.float_kind  { return cx.cx_format_float(v.float_value()) }
		.bool_kind   { return v.bool_value().str() }
		.null_kind   { return 'null' }
	}
}

// is_program_safe_bare_attr reports whether `s` can be emitted as an
// UNQUOTED attribute value and survive a PROGRAM re-parse unchanged.
//
// The eval-result renderer's output is re-read by the program reader (the
// `data evaluates to itself` seam — `cx --xml`, `cx eval` piping all parse
// their input as a program). A bare attribute value must therefore lex as a
// single value token the program reader admits: a name-start-led run of
// ident parts, with `:` (the only mid-run fold — QName, lexicon [L70]:
// `urn:example`, `svg:rect`).
//
// Everything else is NOT expressible bare in program source and breaks the
// re-parse: a leading digit makes `1-doc` lex as `1` `-` `doc`; a `.` is its
// own path-step token so `pkg.mod` lexes as `pkg` `.` `mod`…; `/` is a path step
// (`America/New_York` lexes as `America` `/` `New_York`); and any non-ASCII
// byte (em-dash `—`, emoji `✅`, accented prose) or structural ASCII symbol
// is rejected ("unexpected character"). All such values MUST be quoted.
fn is_program_safe_bare_attr(s string) bool {
	if s.len == 0 { return false }
	mut i := 0
	for {
		// Each `:`-separated segment must be a non-empty ident: name-start
		// then ident-parts. This admits `urn:example` / `svg:rect` (QName)
		// but rejects `chrono::NaiveDate` — the glued `::` is the
		// type-annotation token, not a QName separator.
		if i >= s.len || !cx.is_name_start(s[i]) { return false }
		i++
		for i < s.len && cx.is_ident_part(s[i]) { i++ }
		if i == s.len { return true }
		if s[i] == `:` {
			i++
			continue
		}
		return false
	}
	return true
}

fn needs_quoted_attr(s string) bool {
	if s.len == 0 { return true }
	// Only a program-safe bare ident/QName may be emitted unquoted; every
	// other value (whitespace, brackets, quotes, digit-led `1-doc`, dotted
	// dotted `pkg.mod`, non-ASCII `—`/`✅`, structural symbols) must be quoted or the
	// program re-parse fails. This is the eval-result renderer feeding a
	// PROGRAM reader, which is STRICTER than the lenient data reader the
	// canonical emitter (`cx_quote_attr_if_needed`) targets — the divergence
	// is intentional and preserves the `data evaluates to itself` invariant.
	if !is_program_safe_bare_attr(s) { return true }
	// A bare value that auto-types (true / false / null / number / date) must
	// also be quoted to preserve string-ness on re-parse (canonical.md §2.3).
	// (`@id` refs and `:NAME` atoms are already excluded above — neither
	// starts with a name-start char.)
	if cx.cx_would_autotype(s) { return true }
	return false
}

// ── JSON (AST-JSON shape) ───────────────────────────────────────────────────
//
// Emits the canonical AST-JSON encoding of the program result. The
// program-result conventions (anon top-level wrapper, `__cx_seq__` /
// `__cx_arr__` collection markers, `__cx_slot:LABEL` labelled-child
// children) are flattened into the AST shape:
//
//   • anon wrapper with multiple items   → JSON array of items
//   • anon wrapper with one item         → that item's JSON shape
//   • `__cx_seq__` / `__cx_arr__`      → JSON array of items
//   • MapNode                            → JSON object keyed by entry key
//   • named Element                      → AST-JSON element shape
//     (slot children flattened as `:label` body slots in the items list)
//   • ScalarNode                         → AST-JSON scalar shape
//   • TextNode                           → AST-JSON text shape
//
// Strings, numbers, bools, null are emitted as their JSON-native form
// inside the AST-JSON `"value"` field — the existing `emit_ast_json_*`
// helpers handle that path.

fn render_json(n cx.Node) string {
	// Redact secrets before normalizing (cxdm.md §12.2) — the AST-JSON
	// path never routes through render_element's intrinsic backstop.
	return node_to_ast_json(redact_secrets(n))
}

fn node_to_ast_json(n cx.Node) string {
	match n.kind() {
		.element {
			return element_to_ast_json(*n.element())
		}
		.text_node {
			n_txt := n.text_node()
			return '{"type":"Text","value":${json_str(n_txt.value)}}'
		}
		.scalar_node {
			return scalar_node_to_ast_json(n.scalar_node())
		}
		.array_node {
			// cx-examples#249: the compact array value renders as the JSON array the
			// `__cx_arr__` marker rendered as (element_to_ast_json's array arm)
			return element_to_ast_json(cx.Element{ name: cx_arr_name, items: n.array_items() })
		}
		.map_node {
			// RULED: RP-3 — the map carrier renders as the JSON object the
			// `__cx_map__` marker rendered as (element_to_ast_json's map arm).
			return ast_json_map(n.map_node().entries())
		}
		// DATA↔PROGRAM seam (#421): a `node_lit` data node reaching the
		// program result at top level (e.g. a preserved `[?cx …]`
		// CXDirectiveNode, code.md §13) renders through the same AST-JSON
		// node encoding json_element already uses for nested children —
		// keeping top-level and child shapes consistent.
		.cx_directive_node, .raw_text_node, .entity_ref_node, .comment_node, .block_content_node,
		.pi_node {
			return cx.emit_ast_json_node(n)
		}
		else {
			// Unhandled node types — render as JSON null with a type
			// annotation so callers can detect the gap without it being
			// silently swallowed.
			return 'null'
		}
	}
}

// element_to_ast_json renders an Element using the AST-JSON shape, with
// the program-result conventions flattened (anon wrapper, collection
// markers, labelled slots, map marker).
fn element_to_ast_json(e cx.Element) string {
	// Top-level program output wrapper — array of items (or single item
	// when there's exactly one).
	if e.name == '' {
		if e.items.len == 1 {
			return node_to_ast_json(e.items[0])
		}
		return ast_json_array(e.items)
	}
	// Collection markers — render as JSON arrays / objects.
	if e.name == cx_seq_name || e.name == cx_arr_name {
		return ast_json_array(e.items)
	}
	if e.name == cx_map_name {
		return ast_json_map(cx.map_marker_to_node(e).map_node().entries())
	}
	// Named element — emit AST-JSON shape directly. Labelled slots are
	// represented by child elements whose name starts with
	// `__cx_slot:`; we preserve them as items but rewrite the synthetic
	// name to keep the JSON wire-form readable.
	clean := flatten_slots(e)
	return cx.emit_ast_json_element(clean)
}

fn scalar_node_to_ast_json(s cx.ScalarNode) string {
	dt := scalar_type_label(s.data_type)
	v := scalar_value_to_json(s.value)
	return '{"type":"Scalar","dataType":"${dt}","value":${v}}'
}

fn scalar_type_label(t cx.ScalarType) string {
	return match t {
		.invalid_type  { panic(cx.invalid_scalar_type_panic('scalar_type_label')) }
		.int_type      { 'int' }
		.float_type    { 'float' }
		.bool_type     { 'bool' }
		.null_type     { 'null' }
		.string_type   { 'string' }
		.date_type     { 'date' }
		.datetime_type { 'datetime' }
		.bytes_type    { 'bytes' }
		.decimal_type  { 'decimal' }
		.bigint_type   { 'bigint' }
		.duration_type { 'duration' }
		.period_type   { 'period' }
		.atom_type     { 'atom' }
		.time_type     { 'time' }
	}
}

fn scalar_value_to_json(v cx.ScalarValue) string {
	match v.kind() {
		.int_kind    { return v.int_value().str() }
		.float_kind  {
			s := v.float_value().str()
			if s.contains('.') || s.contains('e') || s.contains('n') {
				return s
			}
			return '${s}.0'
		}
		.bool_kind   { return if v.bool_value() { 'true' } else { 'false' } }
		.null_kind   { return 'null' }
		.string_kind { return json_str(v.string_value()) }
	}
}

fn ast_json_array(items []cx.Node) string {
	parts := items.map(node_to_ast_json(it))
	return '[${parts.join(',')}]'
}

fn ast_json_map(entries []cx.MapEntry) string {
	mut parts := []string{cap: entries.len}
	for entry in entries {
		// RULED: MSS-4 (#917) — a declaration-only entry carries no value.
		val := if entry.decl_kind() != '' { 'null' } else { node_to_ast_json(entry.value) }
		parts << '${json_str(entry.key_str())}:${val}'
	}
	return '{${parts.join(',')}}'
}

// flatten_slots returns an Element-equivalent whose labelled-slot child
// elements (name prefixed with `__cx_slot:LABEL`) are renamed to the
// label so downstream AST-JSON emitters don't leak the synthetic
// prefix into the wire form. Other children pass through unchanged.
//
// RULED: CR-1 (#1126): Ring-0 implementation (vcx/cx/marker_flatten.v) — it
// is flatten_node's element arm, so it moved with it. Alias only.
fn flatten_slots(e cx.Element) cx.Element {
	return cx.flatten_slots(e)
}

fn json_str(s string) string {
	mut result := '"'
	for b in s.bytes() {
		match b {
			`"`  { result += '\\"' }
			`\\` { result += '\\\\' }
			`\n` { result += '\\n' }
			`\r` { result += '\\r' }
			`\t` { result += '\\t' }
			else {
				if b < 0x20 {
					result += '\\u${b:04x}'
				} else {
					result += b.ascii_str()
				}
			}
		}
	}
	result += '"'
	return result
}

// ── YAML (Document-wrapped) ────────────────────────────────────────────────
//
// Wraps the program result in a `cx.Document` (lifting an anon
// top-level wrapper into a multi-element doc, or wrapping a single
// Element / ScalarNode in a synthetic `result` element) and calls
// `cx.emit_yaml` from the cx module.

fn render_yaml(n cx.Node) string {
	// Redact secrets before lifting to a Document (cxdm.md §12.2).
	doc := node_to_doc(redact_secrets(n))
	return cx.emit_yaml(doc)
}

// ── XML (Document-wrapped) ─────────────────────────────────────────────────

fn render_xml(n cx.Node) !string {
	// D5: XML is the one structured target that preserves `[?meta]`
	// annotations losslessly — rewrite the inert `__cx_meta__` wrappers
	// into reserved `<cx:meta>` elements BEFORE redaction/lifting (the
	// other targets drop the annotation via redact_secrets). Redact
	// secrets before lifting to a Document (cxdm.md §12.2).
	doc := node_to_doc(redact_secrets(meta_to_xml_element(n)))
	return cx.emit_xml(doc)!
}

// cx_meta_xml_name is the reserved XML element a `[?meta]` annotation
// serializes to (D5 / conversions.md §2.1).
const cx_meta_xml_name = 'cx:meta'

// meta_to_xml_element rewrites program-layer `[?meta]` wrappers
// (`__cx_meta__`) into a reserved `cx:meta` element for the XML target:
// `<cx:meta><cx:map>…annotation…</cx:map>INNER</cx:meta>`. The annotation
// map rides as the MapNode it already is and the inner
// value is marker-normalized via `flatten_node`, so the result emits and
// XML↔XML round-trips losslessly. Non-meta elements pass through with
// their children rewritten in place; non-element nodes are returned as-is.
fn meta_to_xml_element(n cx.Node) cx.Node {
	if n.is_element() {
		n_el := n.element()
		if n_el.name == meta_marker_name {
			inner := if n_el.items.len >= 1 {
				flatten_node(n_el.items[0])
			} else {
				cx.mk_text_node(cx.TextNode{})
			}
			map_node := if n_el.items.len >= 2 && n_el.items[1].is_map_node() {
				n_el.items[1]
			} else {
				cx.mk_empty_map()
			}
			return cx.mk_element(cx.Element{
				name:  cx_meta_xml_name
				items: [map_node, inner]
			})
		}
		return cx.mk_element(cx.Element{
			...(*n_el)
			items: n_el.items.map(meta_to_xml_element(it))
		})
	}
	return n
}

// node_to_doc lifts a program-result Node into a `cx.Document` so the
// existing cx-module emitters can consume it. The flattening rules
// match the program-result conventions described above on the JSON
// path; collection markers are mapped to cx-native SequenceNode /
// ArrayNode / MapNode.
//
// Both YAML and XML routes wrap top-level collection markers in a
// synthetic `result` element. YAML needs the wrapper (sem_document
// filters non-Element top-level nodes); XML used to take a hoisted
// bare-collection shape to dodge an emit_xml_inline_node SequenceNode-
// swallow bug, but commit 154beb61 fixed the emitter to handle nested
// collections correctly, so both targets now share one shape.
fn node_to_doc(n cx.Node) cx.Document {
	mut elements := []cx.Node{}
	match n.kind() {
		.element {
			n_el := n.element()
			if n_el.name == '' {
				for it in n_el.items {
					elements << lift_to_top_level(it)
				}
			} else if n_el.name == cx_seq_name || n_el.name == cx_arr_name
			          || n_el.name == cx_map_name {
				elements << lift_to_top_level(n)
			} else {
				elements << cx.mk_element(flatten_slots(*n.element()))
			}
		}
		.scalar_node {
			elements << cx.mk_element(cx.Element{
				name:  'result'
				items: [n]
			})
		}
		.text_node {
			elements << cx.mk_element(cx.Element{
				name:  'result'
				items: [n]
			})
		}
		.map_node {
			// RULED: RP-3 — a top-level map result takes the same synthetic
			// `result` wrapper the `__cx_map__` marker took on the arm above.
			// Without this it fell to the catch-all and emitted an EMPTY
			// `result` element: the map's own carrier reaching a lane that
			// only knew the envelope.
			elements << lift_to_top_level(n)
		}
		.array_node {
			// cx-examples#249: the evaluator's array is a cx.ArrayNode; it takes the
			// `result` wrapper the marker took
			elements << lift_to_top_level(n)
		}
		else {
			elements << cx.mk_element(cx.Element{ name: 'result' })
		}
	}
	return cx.Document{ elements: elements }
}

// lift_to_top_level converts a Node into a form suitable to live in
// `Document.elements`. Bare ScalarNode / TextNode get wrapped in an
// `item` element. Collection markers are rewritten into the cx-native
// SequenceNode / ArrayNode / MapNode and wrapped in a `result` element.
fn lift_to_top_level(n cx.Node) cx.Node {
	if n.is_element() {
		n_el := n.element()
		if n_el.name == cx_seq_name {
			return cx.mk_element(cx.Element{
				name:  'result'
				items: [cx.mk_sequence_node(cx.SequenceNode{
					items: n_el.items.map(flatten_node(it))
				})]
			})
		}
		if n_el.name == cx_arr_name {
			return cx.mk_element(cx.Element{
				name:  'result'
				items: [cx.mk_array_node(cx.ArrayNode{
					items: n_el.items.map(flatten_node(it))
				})]
			})
		}
		if n_el.name == cx_map_name {
			return cx.mk_element(cx.Element{
				name:  'result'
				items: [map_marker_to_node(*n.element())]
			})
		}
		return cx.mk_element(flatten_slots(*n.element()))
	}
	// cx-examples#249: the compact array value, as the marker arm above
	if n.is_array_node() {
		return cx.mk_element(cx.Element{
			name:  'result'
			items: [cx.mk_array_node(cx.ArrayNode{
				items: n.array_items().map(flatten_node(it))
			})]
		})
	}
	// RULED: RP-3 — a map value needs no rewriting, only the `result`
	// wrapper the marker lanes above build for it.
	if n.is_map_node() {
		return cx.mk_element(cx.Element{
			name:  'result'
			items: [flatten_node(n)]
		})
	}
	if n.is_scalar_node() || n.is_text_node() {
		return cx.mk_element(cx.Element{
			name:  'item'
			items: [n]
		})
	}
	return n
}

// flatten_node recursively rewrites collection markers and labelled
// slots inside a node tree so the canonical-form emitters see
// cx-native types. Used by lift_to_top_level when projecting a marker
// into a SequenceNode / ArrayNode item list.
//
// RULED: CR-1 (#1126): the implementation is Ring-0 (vcx/cx/marker_flatten.v)
// because the json codec's registry parse half calls it. This is the alias the
// ~15 Ring-1 call sites in this file keep using — one implementation.
fn flatten_node(n cx.Node) cx.Node {
	return cx.flatten_node(n)
}

// map_marker_to_node converts a `__cx_map__` element (entries are
// child elements whose name is the key and whose body is the value)
// into a cx-native MapNode.
//
// RULED: CR-1 (#1126): the implementation is Ring-0
// (vcx/cx/marker_flatten.v) — flatten_node needs it, and flatten_node is on
// the json codec's Ring-0 parse path. This alias keeps the two Ring-1 call
// sites in this file unchanged.
fn map_marker_to_node(e cx.Element) cx.Node {
	return cx.map_marker_to_node(e)
}

// ── CSV / TSV (sequence-of-records) ────────────────────────────────────────
//
// Only renders when the result shape is a sequence-of-elements with
// uniform names (the canonical "row" shape). Header order follows
// first-occurrence of attribute / scalar-body-key across the row set.
// Anything else falls back to a CXER0100 with a clear "shape not
// tabular" message — no faked output.

fn render_delimited(n cx.Node, delim string) !string {
	// A `:table` block carries its rows/cols in the `table` field; the
	// record-shape row extractor below doesn't understand it, so delegate a
	// table node to the cx-module delimited emitter — the SAME path (and
	// options) `cx --to=csv` / `--from=cx --to=csv` use, so eval and convert
	// emit byte-identical output for a pure-data table.
	if n.is_element() {
		n_el := n.element()
		if _ := n_el.table_opt() {
			mut topts := cx.default_emit_options()
			topts.delimiter = delim[0]
			return cx.emit_delimited(cx.Document{ elements: [n] }, topts)
		}
	}
	// Redact secrets before tabular extraction (cxdm.md §12.2).
	rows := extract_rows(redact_secrets(n)) or {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'csv/tsv: result shape is not a sequence of records (${err.msg()})'
		}
	}
	if rows.len == 0 {
		return ''
	}
	// Collect header keys in first-occurrence order across all rows.
	mut headers := []string{}
	mut seen := map[string]bool{}
	for row in rows {
		for a in row.attrs {
			if !seen[a.name] {
				seen[a.name] = true
				headers << a.name
			}
		}
	}
	// #416: records with zero attribute columns are not tabular — emitting
	// a blank header + blank rows was silent data loss (rc=0, empty
	// output that then fails reimport with "empty input").
	if headers.len == 0 {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'csv/tsv: result shape is not tabular — the ${rows.len} <${rows[0].name}> record(s) carry no attribute columns; a [table[...]] block or attribute-bearing records are required'
		}
	}
	mut lines := []string{cap: rows.len + 1}
	lines << headers.map(escape_delim_field(it, delim)).join(delim)
	for row in rows {
		mut cells := []string{cap: headers.len}
		for h in headers {
			cells << escape_delim_field(row_attr_value(row, h), delim)
		}
		lines << cells.join(delim)
	}
	return lines.join('\n')
}

// extract_rows inspects a result Node and returns the list of "row"
// Elements when the shape is a uniform sequence-of-records. Returns
// an error otherwise. Accepted shapes:
//   • `__cx_seq__` / `__cx_arr__` of same-named Elements
//   • anon top-level wrapper of same-named Elements
//   • single Element whose body is a `__cx_seq__` / `__cx_arr__` of
//     same-named Elements (the common `[ok :rows (…)]` shape)
fn extract_rows(n cx.Node) ![]cx.Element {
	candidates := collect_row_candidates(n) or { return error(err.msg()) }
	if candidates.len == 0 {
		return error('no records in result')
	}
	first_name := candidates[0].name
	for r in candidates {
		if r.name != first_name {
			return error('records have heterogeneous names: ${first_name} vs ${r.name}')
		}
	}
	return candidates
}

fn collect_row_candidates(n cx.Node) ![]cx.Element {
	if n.is_array_node() {
		return collect_elements(n.array_items()) // cx-examples#249
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == '' || n_el.name == cx_seq_name || n_el.name == cx_arr_name {
			return collect_elements(n_el.items)
		}
		// Single Element with a single seq/arr body item — peek through.
		if n_el.items.len == 1 {
			child := n_el.items[0]
			if child.is_element()
			   && (child.element_head().name == cx_seq_name || child.element_head().name == cx_arr_name) {
				return collect_elements(child.element().items)
			}
			if child.is_array_node() {
				return collect_elements(child.array_items())
			}
		}
		// Single record on its own — degenerate one-row table. Its CHILD
		// ELEMENTS are not columns, so a record that has any is not a row:
		// emitting its attributes alone drops them with rc=0, which is the
		// silent data loss #416 exists to stop, one lane over. Until 1559-a
		// the shapes that reach here this way (`[server host=0.0.0.0 [file
		// /var/log/app.log]]` — a bare path in a body) failed the PROGRAM
		// parse and went to the data-fallback convert lane, where
		// `emit_delimited` refuses them; the program reading is now the
		// document's reading, so the eval lane is the path taken and it owes
		// the same refusal in the same words (RULED: 1536-a, #1568).
		mut child_elements := []string{}
		for it in n_el.items {
			if it.is_element() {
				child_elements << it.element_head().name
			}
		}
		if child_elements.len > 0 {
			return error('element <${n_el.name}> does not flatten to a tabular shape — its child element(s) <${child_elements.join('>, <')}> are not columns; delimited emit needs a [table[...]] block, repeated attribute-bearing children, or leaf attributes (conversions.md §8.1)')
		}
		return [*n_el]
	}
	return error('top-level result is not an element / sequence')
}

fn collect_elements(items []cx.Node) ![]cx.Element {
	mut out := []cx.Element{cap: items.len}
	for it in items {
		if it.is_element() {
			it_el := it.element()
			if it_el.name.starts_with(cx_slot_prefix) {
				return error('row contains a labelled-slot child — not tabular')
			}
			out << *it.element()
		} else {
			return error('row is not an element')
		}
	}
	return out
}

fn row_attr_value(row cx.Element, key string) string {
	for a in row.attrs {
		if a.name == key {
			return scalar_value_text(a.value)
		}
	}
	return ''
}

fn scalar_value_text(v cx.ScalarValue) string {
	match v.kind() {
		.string_kind { return v.string_value() }
		.int_kind    { return v.int_value().str() }
		.float_kind  { return v.float_value().str() }
		.bool_kind   { return v.bool_value().str() }
		.null_kind   { return '' }
	}
}

fn escape_delim_field(s string, delim string) string {
	needs_quote := s.contains(delim) || s.contains('\n') || s.contains('\r')
		|| s.contains('"')
	if !needs_quote {
		return s
	}
	return '"${s.replace('"', '""')}"'
}

// arr_is_one_keyword reports whether an array marker element holds exactly one
// item written as a bare keyword literal — a bool or the null scalar — the array
// whose comma tells it from the element of that name (RULED: KWARR-1).
fn arr_is_one_keyword(n cx.Element) bool {
	return n.items.len == 1 && n.items[0].is_scalar_node()
		&& n.items[0].scalar_node().data_type in [cx.ScalarType.bool_type, .null_type]
}
