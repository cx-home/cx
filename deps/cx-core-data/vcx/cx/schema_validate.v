module cx

import strconv

// CX schema validator (Phase 7.74c-schema-validator-v-core, bootstrap).
//
// Implements spec/03-approved/core/schema.md §10 — walks a parsed Document
// against a parsed schema (`.cxs`), accumulating diagnostics in
// document order without short-circuiting (spec §10.2).
//
// Implemented end-to-end (all 20 spec rules):
//   S001 — unknown element under strict/closed mode
//   S002 — missing required attribute
//   S003 — child-element cardinality (too few)
//   S004 — child-element cardinality (too many)
//   S005 — type mismatch on attribute / scalar body
//   S006 — range violation ([range 'M..N'])
//   S007 — enum violation ([enum v1 v2 ...])
//   S008 — pattern (RE2 via libcx-vendored cre2)
//   S009 — schema not found / malformed
//   S010 — target-doc `[?cx schema=PATH]` directive references missing schema
//   S011 — default-value coercion failure (schema-load)
//   S012 — unknown attribute under strict/closed mode
//   S013 — fragment alias resolution failure
//   S014 — duplicate attribute declaration on same type
//   S015 — child-element order violation
//   S016 — cyclic fragment reference at schema-load
//   S017 — root-element name mismatch
//   S018 — length violation (:len='M..N' — byte length)
//   S019 — required content missing
//   S020 — schema-version unsupported
// S023 — body :ref shape mismatch (GG10)
//
// The validator reads its rules from the unified SchemaModel (defined
// in data_bin_schema_driven.v); no second AST walk happens here.
//
// Source-location reporting uses 0:0 in the bootstrap — Element /
// Attribute do not yet carry line/col (parser only threads it for
// errors). Adding those fields is a separate additive phase
// (Phase 7.74e); diagnostic messages name the offending element /
// attribute / value so adopters can locate it without coordinates.

// ── Public types ─────────────────────────────────────────────────────────────

// Severity is shared with the linter (vcx/cx/lint.v defines the
// canonical enum). Ordering: info < warn < error_severity, so
// "at or above threshold" tests use `int(severity) >= int(threshold)`.

pub struct Diagnostic {
pub:
	code       string  // 'S002' / 'S003' / ...
	message    string
	line       int     // target-document line; 0 if unavailable
	col        int     // target-document col; 0 if unavailable
	schema_loc string  // 'schema.cxs:LL:CC' (informational); '' when unavailable
	severity   Severity = .error_severity
}

pub struct ValidationReport {
pub:
	diagnostics    []Diagnostic
	modified_doc   ?Document  // populated by validate_with_defaults when
	                          // --apply-defaults inserts schema-driven defaults
}

// is_valid returns true when the report contains no diagnostics at
// or above the `error` severity. Warnings and info do NOT cause
// `is_valid` to return false; that's handled by the CLI's
// `--fail-on=` threshold.
pub fn (r ValidationReport) is_valid() bool {
	for d in r.diagnostics {
		if d.severity == .error_severity { return false }
	}
	return true
}

pub fn (r ValidationReport) error_count() int {
	mut n := 0
	for d in r.diagnostics {
		if d.severity == .error_severity { n++ }
	}
	return n
}

pub fn (r ValidationReport) warn_count() int {
	mut n := 0
	for d in r.diagnostics {
		if d.severity == .warn { n++ }
	}
	return n
}

pub fn (r ValidationReport) info_count() int {
	mut n := 0
	for d in r.diagnostics {
		if d.severity == .info { n++ }
	}
	return n
}

// has_at_or_above_severity tests whether any diagnostic in the report
// has severity at least `threshold`. Severity ordering: info=0,
// warn=1, error_severity=2 (per lint.v); higher value = more severe.
pub fn (r ValidationReport) has_at_or_above_severity(threshold Severity) bool {
	for d in r.diagnostics {
		if int(d.severity) >= int(threshold) { return true }
	}
	return false
}

// render returns a CLI-format string per spec/03-approved/core/schema.md §10.3.
// One line per diagnostic, document-order.
pub fn (r ValidationReport) render(doc_path string) string {
	mut out := []string{cap: r.diagnostics.len}
	for d in r.diagnostics {
		path := if doc_path == '' { '<doc>' } else { doc_path }
		sev := severity_str_pub(d.severity)
		out << '${path}:${d.line}:${d.col}: ${sev}: ${d.code}: ${d.message}'
	}
	return out.join('\n')
}

// ── Public entry points ──────────────────────────────────────────────────────

@[params]
pub struct ValidateOptions {
pub:
	mode_override ?SchemaMode  // CLI `--mode=open|strict|closed` override
	// #1186 (RULED: AD-6) — the tenant's [extensions …] document text.
	// Empty means none, and the validator behaves exactly as before.
	extensions string
}

// validate runs the bootstrap schema validator. Returns a
// report with zero diagnostics when the document satisfies every
// implemented rule.
//
// Schema-load failures (S009 parse, S010 missing root, S011 default-
// value coercion, S014 duplicate attr decl, S016 cyclic fragment,
// S020 unsupported version) per spec/03-approved/core/schema.md §10.1 produce a single
// diagnostic and abort tree-walk. They are surfaced inside the
// ValidationReport (one error-severity Diagnostic carrying the code),
// so adopters can treat schema-load failure uniformly with per-
// document diagnostics.
pub fn validate(doc Document, schema_text string, opts ValidateOptions) !ValidationReport {
	if d := preflight_target_schema_directive(doc, schema_text) {
		return ValidationReport{ diagnostics: [d] }
	}
	mut sm := parse_schema(schema_text) or {
		return ValidationReport{ diagnostics: [schema_load_diag(err.msg())] }
	}
	if mode := opts.mode_override {
		sm.mode = mode
	}
	// #1186 (RULED: AD-6) — bind the tenant's declarations, if any. A broken
	// declaration is surfaced exactly like a broken SCHEMA (one error-severity
	// diagnostic, tree-walk aborted) rather than as a silent no-op: an adopter
	// whose extension document does not load must hear about it, or the fields
	// they believe are validated are simply not.
	if opts.extensions != '' {
		ext := parse_schema_extensions(opts.extensions) or {
			return ValidationReport{ diagnostics: [schema_load_diag(err.msg())] }
		}
		sm.extensions = bind_schema_extensions(ext, schema_text, sm) or {
			return ValidationReport{ diagnostics: [schema_load_diag(err.msg())] }
		}
	}
	return validate_against_model(doc, sm)
}

// preflight_target_schema_directive enforces the rules around
// `[?cx schema=PATH]` directives in the target document
// (spec/03-approved/core/schema.md §13). Returns a single error-severity Diagnostic
// when the directive set itself is malformed, and `none` otherwise.
//
// Rules:
//   - Multiple `[?cx schema=...]` directives in one document → S009
//     (per spec/03-approved/core/schema.md §13).
//   - Exactly one directive AND no caller-supplied schema source →
//     S010 (the validator has no way to resolve the path; consumers
//     who want directive-driven loading do that at the CLI layer
//     and pass the resolved schema text in).
//   - Otherwise (zero directives, or one directive with a schema
//     supplied by the caller) the directive is informational and
//     parsing falls through to the regular schema-load path.
fn preflight_target_schema_directive(doc Document, schema_text string) ?Diagnostic {
	paths := scan_target_doc_schema_directives(doc)
	if paths.len > 1 {
		return Diagnostic{
			code:    'S009'
			message: 'multiple `[?cx schema=...]` directives in target document (found ${paths.len})'
		}
	}
	if paths.len == 1 && schema_text.trim_space() == '' {
		return Diagnostic{
			code:    'S010'
			message: '`[?cx schema=${paths[0]}]` references missing schema (no schema source supplied; resolve the path at the CLI/binding layer and pass the schema text to validate)'
		}
	}
	return none
}

// scan_target_doc_schema_directives walks both `doc.prolog` and
// `doc.elements` looking for `[?cx schema=PATH]` directives. The
// parser routes top-level CXDirective nodes into `prolog`
// (parser.v::is_prolog_node_type), so a target document that opens
// with `[?cx schema=...]` lands its directive there. A directive
// that appears mid-document (after the root element) lands in
// `elements`; we cover both for completeness.
fn scan_target_doc_schema_directives(doc Document) []string {
	mut paths := []string{}
	collect_schema_directive_paths(doc.prolog, mut paths)
	collect_schema_directive_paths(doc.elements, mut paths)
	return paths
}

fn collect_schema_directive_paths(nodes []Node, mut paths []string) {
	for n in nodes {
		if n.is_cx_directive_node() {
			cd := n.cx_directive_node()
			if cd.attrs.len > 0 && cd.attrs[0].name == 'schema' {
				path := cd.attrs[0].str_value()
				if path != '' {
					paths << path
				}
			}
		}
	}
}

// schema_load_diag converts a parse_schema error message into a single
// error-severity Diagnostic. Expected error format is `Sxxx: message`
// (set by the various `return error(...)` sites in
// data_bin_schema_driven.v); fallback code is S009 when unparseable.
fn schema_load_diag(msg string) Diagnostic {
	idx := msg.index(':') or {
		return Diagnostic{ code: 'S009', message: msg }
	}
	if idx >= 4 && idx <= 5 && msg.len > 0 && msg[0] == `S` {
		code := msg[..idx].trim_space()
		tail := msg[idx + 1..].trim_space()
		return Diagnostic{ code: code, message: tail }
	}
	return Diagnostic{ code: 'S009', message: msg }
}

// validate_with_defaults validates `doc` against the schema and
// returns a ValidationReport whose `modified_doc` carries the document
// with schema-defaults inserted per spec/03-approved/core/schema.md §11. Mirrors the
// `cx_validate_apply_defaults` C ABI (§11). When the document
// supplies a value that violates the schema, the original value is
// preserved in `modified_doc`; defaults only fill genuinely-missing
// slots.
//
// Bootstrap: defaults are applied for missing attributes whose
// schema declares `:def=<value>`. Body / child-element defaults are
// TODO(phase-7.74d): rule S011.
pub fn validate_with_defaults(doc Document, schema_text string, opts ValidateOptions) !ValidationReport {
	if d := preflight_target_schema_directive(doc, schema_text) {
		return ValidationReport{ diagnostics: [d] }
	}
	mut sm := parse_schema(schema_text) or {
		return ValidationReport{ diagnostics: [schema_load_diag(err.msg())] }
	}
	if mode := opts.mode_override {
		sm.mode = mode
	}
	mut diags := []Diagnostic{}
	mut modified := Document{
		prolog:   doc.prolog.clone()
		doctype:  doc.doctype
		elements: doc.elements.clone()
	}
	// Find root element index.
	mut root_idx := -1
	for i, n in modified.elements {
		if n.is_element() { root_idx = i; break }
	}
	if root_idx < 0 {
		diags << validate_value_root(doc, sm)
		return ValidationReport{ diagnostics: diags, modified_doc: modified }
	}
	root := modified.elements[root_idx].element()
	if sm.root != '' && root.name != sm.root {
		diags << Diagnostic{
			code:    'S017'
			message: 'root element \'${root.name}\' does not match the schema header\'s of \'${sm.root}\''
		}
		return ValidationReport{ diagnostics: diags, modified_doc: modified }
	}
	new_root := apply_defaults_to_element(root, sm.root, sm)
	validate_element(new_root, sm.root, sm, mut diags)
	modified.elements[root_idx] = mk_element(new_root)
	return ValidationReport{ diagnostics: diags, modified_doc: modified }
}

fn validate_against_model(doc Document, sm SchemaModel) ValidationReport {
	mut diags := []Diagnostic{}
	mut root_elem := ?Element(none)
	for n in doc.elements {
		if n.is_element() {
			root_elem = *n.element()
			break
		}
	}
	root := root_elem or {
		diags << validate_value_root(doc, sm)
		return ValidationReport{ diagnostics: diags }
	}
	if sm.root != '' && root.name != sm.root {
		diags << Diagnostic{
			code:    'S017'
			message: 'root element \'${root.name}\' does not match the schema header\'s of \'${sm.root}\''
		}
		return ValidationReport{ diagnostics: diags }
	}
	validate_element(root, sm.root, sm, mut diags)
	return ValidationReport{ diagnostics: diags }
}

// validate_value_root validates a VALUE-rooted document (schema.md §2,
// cx-private#697): the one top-level value against the body shape of the
// type `of=` names. No value, more than one, or a root type with no body
// shape is S017.
fn validate_value_root(doc Document, sm SchemaModel) []Diagnostic {
	mut vals := []Node{}
	for n in doc.elements {
		if n.is_comment_node() || n.is_pi_node() || n.is_xml_decl_node() || n.is_cx_directive_node() {
			continue
		}
		vals << n
	}
	st := sm.types[sm.root] or { SchemaType{} }
	if vals.len != 1 || !st.body.declared || st.body.kind == '' {
		return [Diagnostic{
			code:    'S017'
			message: 'document has no root element; schema declares root \'${sm.root}\''
		}]
	}
	text := match st.body.kind {
		'record' { st.body.item_kind }
		'arr' { '[list ${st.body.item_kind}]' }
		'seq' { '[seq ${st.body.item_kind}]' }
		'map' { '[map ${st.body.key_kind} ${st.body.item_kind}]' }
		'or' { '[or ${st.body.members.join(' ')}]' }
		else { st.body.kind }
	}
	mut diags := []Diagnostic{}
	validate_value_shape('<${sm.root}>', parse_shape_text(text), vals[0], sm.mode, mut diags)
	return diags
}

// severity_for_unknown returns the diagnostic severity for S001/S012
// (undeclared element / attribute) under the given mode, or `none`
// when the mode suppresses the diagnostic (open). Spec/schema.md §9.
fn severity_for_unknown(m SchemaMode) ?Severity {
	return match m {
		.open   { ?Severity(none) }
		.strict { ?Severity(.warn) }
		.closed { ?Severity(.error_severity) }
	}
}

// validate_element walks one element against its SchemaType and
// recurses into declared children. Open mode skips subtree validation
// when the element name has no declaration; strict mode emits S001 at
// `warn` severity and skips the subtree; closed mode emits S001 at
// `error` severity and skips the subtree (spec/03-approved/core/schema.md §9 + §10.1).
// stamp_positions gives every diagnostic appended since `from` the
// element's own source position, unless it already carries one (#792).
// The target-document line/col were never populated — every diagnostic
// printed `FILE:0:0` — because the DATA AST carried no positions to
// report; `parse_cx_positioned` now records them and this is where they
// reach the report.
//
// One stamping frame per element covers all ~56 diagnostic construction
// sites: every diagnostic raised while validating an element is ABOUT
// that element, and the attribute/body helpers are called from its
// frame. Recursion makes the attribution precise rather than coarse —
// a child's frame runs to completion first, so a child's diagnostics are
// already stamped with the CHILD's position when the parent's frame
// runs, and the `line != 0` guard leaves them alone.
//
// A document read WITHOUT tracking has no positions, so this is a no-op
// and diagnostics keep the documented 0:0 "unavailable" contract.
fn stamp_positions(mut diags []Diagnostic, from int, e Element) {
	p := e.pos() or { return }
	for i := from; i < diags.len; i++ {
		d := diags[i]
		if d.line != 0 || d.col != 0 {
			continue
		}
		diags[i] = Diagnostic{
			code:       d.code
			message:    d.message
			line:       p.line
			col:        p.col
			schema_loc: d.schema_loc
			severity:   d.severity
		}
	}
}

fn validate_element(e Element, type_name string, sm SchemaModel, mut diags []Diagnostic) {
	from := diags.len
	defer {
		stamp_positions(mut diags, from, e)
	}
	st := sm.types[type_name] or {
		if sev := severity_for_unknown(sm.mode) {
			diags << Diagnostic{
				code:     'S001'
				message:  'unknown element <${e.name}>: no type declaration'
				severity: sev
			}
		}
		return
	}

	// S002 — required attributes.
	for name, ar in st.attrs {
		if ar.required {
			mut found := false
			for a in e.attrs {
				if a.name == name { found = true; break }
			}
			if !found && !ar.has_def {
				diags << Diagnostic{
					code:    'S002'
					message: 'missing required attribute \'${name}\' on <${e.name}>'
				}
			}
		}
	}

	// S005 — attribute type mismatch (scalar attrs only at bootstrap).
	// S006 — range violation ([range 'M..N']).
	// S007 — enum violation ([enum v1 v2 ...]).
	// S008 — pattern check via libcx-vendored RE2 (centralised across
	//        all bindings per spec/03-approved/core/schema.md §7).
	// S012 — undeclared attribute under strict/closed mode.
	// S018 — byte length outside :len='M..N'.
	sev_unknown := severity_for_unknown(sm.mode)
	for a in e.attrs {
		if ar := st.attrs[a.name] {
			// (stream 16 W2, L66) — [or T…] attr unions validate
			// member-wise: the scalar must match at least one member.
			if ar.type_name == 'or' && ar.members.len > 0 {
				mut any_ok := false
				for m in ar.members {
					if attr_value_matches_type(a, m) {
						any_ok = true
						break
					}
				}
				if !any_ok {
					got := sv_attr_kind(a)
					diags << Diagnostic{
						code:    'S005'
						message: 'attribute \'${a.name}\' on <${e.name}>: type mismatch (declared :[or ${ar.members.join(" ")}], got :${got} = ${sv_spell(a.value, got)})'
					}
				}
			} else if ar.type_name.starts_with('unsatisfiable:') {
				// attrs are strictly scalar (cxdm §2.4 / CXER1603): a
				// container/tuple/record attr declaration can never
				// validate — refuse LOUD, never silently pass.
				diags << Diagnostic{
					code:    'S024'
					message: 'attribute \'${a.name}\' on <${e.name}>: the schema declares a ${ar.type_name.all_after(':')} type in attribute position — attributes are strictly scalar (cxdm §2.4); declare the shape on a body or [type] position'
				}
			} else if ar.type_name != '' && !attr_value_matches_type(a, ar.type_name) {
				got := sv_attr_kind(a)
				diags << Diagnostic{
					code:    'S005'
					message: 'attribute \'${a.name}\' on <${e.name}>: type mismatch (declared :${ar.type_name}, got :${got} = ${sv_spell(a.value, got)})'
				}
			}
			if ar.pat != '' {
				val := scalar_value_str(a.value)
				if !schema_pattern_match(ar.pat, val) {
					diags << Diagnostic{
						code:    'S008'
						message: 'attribute \'${a.name}\' on <${e.name}>: value ${sv_spell(a.value, sv_attr_kind(a))} does not match [pattern \'${ar.pat}\']'
					}
				}
			}
			if ar.range_min != '' || ar.range_max != '' {
				if msg := check_range(a.value, ar.range_min, ar.range_max) {
					diags << Diagnostic{
						code:    'S006'
						message: 'attribute \'${a.name}\' on <${e.name}>: ${msg}'
					}
				}
			}
			if ar.len_min != '' || ar.len_max != '' {
				if msg := check_length(a.value, ar.len_min, ar.len_max) {
					diags << Diagnostic{
						code:    'S018'
						message: 'attribute \'${a.name}\' on <${e.name}>: ${msg}'
					}
				}
			}
			if ar.enum_vals.len > 0 && !check_enum(a.value, ar.enum_vals) {
				diags << Diagnostic{
					code:    'S007'
					message: 'attribute \'${a.name}\' on <${e.name}>: value ${sv_spell(a.value, sv_attr_kind(a))} not in ${sv_spell_enum(ar.enum_vals, ar.type_name)}'
				}
			}
		} else if ef := sm.extensions[type_name][a.name] {
			// #1186 (RULED: AD-6) — a TENANT-declared extension field. The
			// vendor schema does not declare it and never will; the tenant's
			// own declarations do, and they live in a tenant document that
			// never reaches the composed grammar. So the field is accepted
			// here — and CHECKED against its declared type, which is the
			// whole difference between this and an untyped extension blob.
			if !extension_type_ok(ef, a.value) {
				diags << Diagnostic{
					code:    'S005'
					message: "extension field '${a.name}' on <${e.name}>: value ${sv_spell(a.value,
						sv_attr_kind(a))} does not match declared type '${ef.typ}'"
				}
			}
		} else if sev := sev_unknown {
			diags << Diagnostic{
				code:     'S012'
				message:  'unknown attribute \'${a.name}\' on <${e.name}>'
				severity: sev
			}
		}
	}

	// S019 — required content missing. Element declares `[body ...]`
	// with implicit-or-explicit `:req` (every scalar shape is
	// implicit-required per spec/03-approved/core/schema.md §4) but the target element
	// has no body content at all (`[name]` form). Any non-comment /
	// non-PI / non-directive node satisfies "has content"; type checks
	// for the content kind are S005 / S006 / S007 / S008 / S018.
	if st.body.declared && st.body.required && !element_has_body_content(e) {
		diags << Diagnostic{
			code:    'S019'
			message: 'body of <${e.name}>: required content is missing'
		}
	}

	// S005 / S006 / S007 / S008 / S018 — body checks for scalar bodies.
	// A quoted/prose body parses as a TEXT run, not a ScalarNode — to the
	// schema it IS a string value (stream 14, #813: int-declared bodies
	// silently accepted any prose because the text shape was invisible to
	// this block; the check must be symmetric across both body shapes).
	if st.body.declared && is_scalar_kind(st.body.kind) {
		if scalar, scalar_kind := scalar_or_text_body_kinded(e) {
			if !scalar_value_matches_type_kinded(scalar, scalar_kind, st.body.kind) {
				got := if scalar_kind != '' { scalar_kind } else { scalar_runtime_type_name(scalar) }
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: type mismatch (declared :${st.body.kind}, got :${got} = ${sv_spell(scalar, got)})'
				}
			}
			if st.body.pat != '' {
				val := scalar_value_str(scalar)
				if !schema_pattern_match(st.body.pat, val) {
					diags << Diagnostic{
						code:    'S008'
						message: 'body of <${e.name}>: value ${sv_spell(scalar, scalar_kind)} does not match [pattern \'${st.body.pat}\']'
					}
				}
			}
			if st.body.range_min != '' || st.body.range_max != '' {
				if msg := check_range(scalar, st.body.range_min, st.body.range_max) {
					diags << Diagnostic{
						code:    'S006'
						message: 'body of <${e.name}>: ${msg}'
					}
				}
			}
			if st.body.len_min != '' || st.body.len_max != '' {
				if msg := check_length(scalar, st.body.len_min, st.body.len_max) {
					diags << Diagnostic{
						code:    'S018'
						message: 'body of <${e.name}>: ${msg}'
					}
				}
			}
			if st.body.enum_vals.len > 0 && !check_enum(scalar, st.body.enum_vals) {
				diags << Diagnostic{
					code:    'S007'
					message: 'body of <${e.name}>: value ${sv_spell(scalar, scalar_kind)} not in ${sv_spell_enum(st.body.enum_vals, st.body.kind)}'
				}
			}
		}
	}

	// container productions `arr[T]` / `seq[T]`
	// `map[K, V]`. The body must carry exactly one collection literal
	// of the declared kind, and each item must match the declared
	// item type (and key type, for maps). Length constraints (`:len`)
	// apply to the item count, not byte length.
	if st.body.declared && is_container_collection_kind(st.body.kind) {
		validate_container_body(e, st.body, mut diags)
	}
	// (stream 16 W2, L66) — algebraic body shapes + named-type refs.
	if st.body.declared && st.body.kind in ['or', 'tuple', 'typeref'] {
		validate_algebraic_body(e, st.body, sm, mut diags)
	}
	// cx-private#697 (schema.md §4): a `[record …]` body is the one Map
	// literal the element carries, read field by field.
	if st.body.declared && st.body.kind == 'record' {
		if coll := single_collection_node(e) {
			validate_value_shape('body of <${e.name}>', parse_shape_text(st.body.item_kind), coll,
				sm.mode, mut diags)
		} else {
			diags << Diagnostic{
				code:    'S005'
				message: 'body of <${e.name}>: declared [record …] but no map literal found'
			}
		}
	}
	// cx-private#697 (schema.md §6.1): `[rows T]` — every row of the
	// element's table, as the Map from column to cell.
	if st.rows != '' {
		validate_table_rows(e, st.rows, sm.mode, mut diags)
	}

	// GG10: `body :ref` declares
	// that the element must use the `[<name> @<id>]` body-position
	// reference form — Element.body_ref is set and Element.items is
	// empty. S023 fires when the element lacks body_ref OR has
	// non-empty items.
	if st.body.declared && st.body.kind == 'ref' {
		has_body_ref := e.body_ref() != none
		if !has_body_ref {
			diags << Diagnostic{
				code:    'S023'
				message: 'body of <${e.name}>: declared :ref but element has no body-position reference (expected `[${e.name} @<id>]` form)'
			}
		} else if e.items.len > 0 {
			diags << Diagnostic{
				code:    'S023'
				message: 'body of <${e.name}>: declared :ref but element has both body_ref and child items'
			}
		}
	}

	// S015 — child-element order under strict ordering policy
	// (`[check ordering=strict]` on parent type). Walk declared-child
	// elements in document order and verify their indices in the
	// declared list are non-decreasing. Children whose names do not
	// appear in the declared list are skipped (they get S001 elsewhere
	// when the mode demands it).
	if st.child_order_strict && st.elems_order.len > 0 {
		mut declared_idx := map[string]int{}
		for i, name in st.elems_order { declared_idx[name] = i }
		mut last_idx := -1
		mut last_name := ''
		mut reported := false
		for n in e.items {
			if n.is_element() {
				ce := n.element()
				if ce.name in declared_idx {
					idx := declared_idx[ce.name]
					if idx < last_idx && !reported {
						diags << Diagnostic{
							code:    'S015'
							message: 'child <${ce.name}> under <${e.name}> appears out of declared order (after <${last_name}>)'
						}
						reported = true
					}
					last_idx = idx
					last_name = ce.name
				}
			}
		}
	}

	// S003 / S004 — child-element cardinality.
	for child_name, er in st.elems {
		mut count := 0
		for n in e.items {
			if n.is_element() && n.element_head().name == child_name { count++ }
		}
		if count < er.min {
			diags << Diagnostic{
				code:    'S003'
				message: 'too few <${child_name}> under <${e.name}>: have ${count}, need at least ${er.min}'
			}
		}
		if !er.max_unbounded && count > er.max {
			diags << Diagnostic{
				code:    'S004'
				message: 'too many <${child_name}> under <${e.name}>: have ${count}, allow at most ${er.max}'
			}
		}
	}

	// Recurse into children. Type lookup: parent's `[elem]` table
	// resolves to the declared type_name; otherwise fall through to
	// the child's element name. validate_element itself emits S001
	// when sm.types lookup misses (open: silent, strict: warn,
	// closed: error) and skips the subtree.
	for n in e.items {
		if n.is_element() {
			ce := n.element()
			child_type := if er := st.elems[ce.name] { er.type_name } else { ce.name }
			validate_element(ce, child_type, sm, mut diags)
		}
	}
}

// apply_defaults_to_element returns a copy of `e` with schema-default
// attribute values inserted for missing attrs whose AttrRule declares
// `has_def`. Recurses into declared children. Body / child-element
// defaults are TODO(phase-7.74d): rule S011.
fn apply_defaults_to_element(e Element, type_name string, sm SchemaModel) Element {
	st := sm.types[type_name] or { return e }
	mut new_attrs := e.attrs.clone()
	for name, ar in st.attrs {
		if !ar.has_def { continue }
		mut present := false
		for a in new_attrs {
			if a.name == name { present = true; break }
		}
		if present { continue }
		new_attrs << Attribute{
			name:  name
			value: sv_of(ar.def_value)
		}
	}
	mut new_items := []Node{cap: e.items.len}
	for n in e.items {
		if n.is_element() {
			ce := n.element()
			child_type := if er := st.elems[ce.name] { er.type_name } else { ce.name }
			new_items << mk_element(apply_defaults_to_element(ce, child_type, sm))
		} else {
			new_items << n
		}
	}
	return Element{
		name:  e.name
		attrs: new_attrs
		items: new_items
		meta:  e.meta
		table: e.table
	}
}

// ── Type-match helpers ───────────────────────────────────────────────────────

// scalar_or_text_body_kinded returns the element's single scalar body —
// or its single text-run body lifted to a string, the schema-facing
// value either way (stream 14, #813) — together with the value's OWN
// kind name. The kind is what a diagnostic needs to spell the value
// canonically (RULED: EN-2 rider D4) and what tells an atom body from a
// string body at all. Text-run bodies are strings by construction.
fn scalar_or_text_body_kinded(e Element) ?(ScalarValue, string) {
	mut found_idx := -1
	for idx, n in e.items {
		if n.is_comment_node() || n.is_pi_node() || n.is_xml_decl_node() || n.is_cx_directive_node() {
			continue
		}
		if n.is_scalar_node() || n.is_text_node() {
			if found_idx >= 0 {
				return none
			}
			found_idx = idx
			continue
		}
		return none
	}
	if found_idx < 0 {
		return none
	}
	n := e.items[found_idx]
	if n.is_scalar_node() {
		s := n.scalar_node()
		return s.value, scalar_type_name(s.data_type)
	}
	if n.is_text_node() {
		return sv_of(n.text_node().value), 'string'
	}
	return none
}

// element_has_body_content returns true when the element has at least
// one node that counts as body content. Comment / PI / XML-decl /
// CX-directive nodes do not count (they're metadata). ScalarNode,
// TextNode, RawTextNode, child Element, and array nodes all count.
fn element_has_body_content(e Element) bool {
	for n in e.items {
		if n.is_comment_node() || n.is_pi_node() || n.is_xml_decl_node()
			|| n.is_cx_directive_node()
			|| n.is_interpolation_node() || n.is_eval_directive_node() { continue }
		return true
	}
	return false
}

fn is_scalar_kind(k string) bool {
	return k == 'string' || k == 'int' || k == 'i8' || k == 'i16' || k == 'i32'
		|| k == 'i64' || k == 'u8' || k == 'u16' || k == 'u32' || k == 'u64'
		|| k == 'bool' || k == 'float' || k == 'f32' || k == 'f64'
		|| k == 'date' || k == 'datetime' || k == 'time'
		|| k == 'bytes' || k == 'decimal' || k == 'bigint'
		// `null` is a scalar SHAPE like any other and was the remaining
		// sibling of the `atom` hole below (#1163, RULED: EN A1): without
		// it `[type unset::null]` ran no body checks at all and imposed no
		// required-body.
		|| k == 'null'
		// `atom` is a scalar SHAPE (schema.md §4) and was missing here, so
		// every clause on an atom-typed BODY — `[type status::atom
		// [enum :ok :err]]`, the enum campaign's own worked shape — was
		// skipped outright: an out-of-set atom body validated clean while
		// the identical constraint in ATTRIBUTE position reported S007.
		// (RULED: EN-2; the attr half was repaired earlier, fixtures
		// sv-060/061; the body half had no fixture and stayed dead.)
		|| k == 'atom'
}

fn scalar_runtime_type_name(v ScalarValue) string {
	return match v.kind() {
		.int_kind    { 'int' }
		.float_kind  { 'float' }
		.bool_kind   { 'bool' }
		.string_kind { 'string' }
		.null_kind   { 'null' }
	}
}

// scalar_value_matches_type_kinded is the KIND-AWARE type test
// (#1163, RULED: EN A1, letter `1d`).
//
// `value_kind` is the value's OWN kind as the carrier reports it —
// 'atom' for an atom, 'null' for null, and the ordinary scalar names
// otherwise. It is needed because the AST stores an atom's name and a
// string's text in the SAME `ScalarValue` carrier (both `string`), so
// `scalar_value_matches_type` alone cannot tell `:ok` from `'ok'` and
// answered `true` for every atom-or-null declaration by falling through
// to its `else` arm.
//
// A1 puts kind enforcement HERE and nowhere else: once this gate is
// kind-tight, `check_enum` may go on comparing string forms, because
// both sides are then known to be of one kind (the payload by S022's
// hygiene rule, the value by this test). That keeps `[enum]` a pure
// MEMBERSHIP constraint rather than a second kind test — the same
// factoring EN-2 chose for `[keys]`.
//
// The test is symmetric on purpose. An atom failing `::string` matters
// exactly as much as a string failing `::atom`: `:ok` ≠ `'ok'` is one
// boundary (cxdm.md §5.1, no coercion), not a one-way door.
fn scalar_value_matches_type_kinded(v ScalarValue, value_kind string, declared string) bool {
	vk := value_kind.trim_space()
	d := declared.trim_space()
	// `any` / `scalar` bypass every kind test, as before.
	if d == 'any' || d == 'scalar' {
		return true
	}
	if d == 'atom' {
		return vk == 'atom'
	}
	if d == 'null' {
		return vk == 'null' || v.is_null()
	}
	// The reverse direction: an atom (or null) value satisfies NO other
	// declared scalar kind. Without this the bridge simply ran backwards
	// — `[type doc::string]` accepted the atom `:ok`, because the atom's
	// name reaches the carrier as an ordinary string.
	if vk == 'atom' || vk == 'null' {
		return false
	}
	return scalar_value_matches_type(v, d)
}

fn scalar_value_matches_type(v ScalarValue, declared string) bool {
	rt := scalar_runtime_type_name(v)
	match declared {
		'string', 's' { return rt == 'string' }
		'int', 'i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64' {
			return rt == 'int'
		}
		'float', 'f32', 'f64' { return rt == 'float' || rt == 'int' }
		'bool' { return rt == 'bool' }
		'date', 'datetime', 'time', 'bytes', 'decimal', 'bigint' {
			// These ride a string-typed ScalarValue in the AST today
			// (parser annotates data_type but stores text). Bootstrap
			// accepts string here; tighter checks land in
			// TODO(phase-7.74d): rule S005 for typed scalars.
			return rt == 'string'
		}
		'any', 'scalar' { return true }
		else { return true }
	}
}

fn attr_value_matches_type(a Attribute, declared string) bool {
	if dt := a.data_type() {
		// Collapse the carrier's canonical name (which may be a sized
		// numeric like `u16`/`f32`) to its base kind for the match below.
		dt_name := scalar_type_name(scalar_type_from_name(dt) or { ScalarType.string_type })
		match declared {
			'string', 's' { return dt_name == 'string' }
			'int', 'i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64' {
				return dt_name == 'int'
			}
			'float', 'f32', 'f64' { return dt_name == 'float' || dt_name == 'int' }
			'bool' { return dt_name == 'bool' }
			'date' { return dt_name == 'date' }
			'datetime' { return dt_name == 'datetime' }
			'time' { return dt_name == 'time' }
			'bytes' { return dt_name == 'bytes' }
			'decimal' { return dt_name == 'decimal' }
			'bigint' { return dt_name == 'bigint' }
			// #1163 / RULED: EN A1 — the two kinds the carrier cannot
			// distinguish on its own. `[attr status::atom]` accepted the
			// string `'ok'` before this arm existed.
			'atom' { return dt_name == 'atom' }
			'null' { return dt_name == 'null' }
			'any', 'scalar' { return true }
			else {
				// Symmetric half: an atom / null value satisfies no OTHER
				// declared scalar kind.
				if dt_name == 'atom' || dt_name == 'null' {
					return false
				}
			}
		}
	}
	return scalar_value_matches_type_kinded(a.value, sv_attr_kind(a), declared)
}

// ── Canonical value spelling in diagnostics ─────────────────────────────────
//
// spec/03-approved/core/schema.md §10.3 (RULED: EN-2 rider D4). A message that renders
// the atom `:gone` and the string `'gone'` identically cannot be acted
// on — they are distinct values in distinct kinds (cxdm.md §5.1, no
// coercion), and only one of them is ever in an atom enum's domain. So
// every S-code message spells a value the way CX spells it: an atom is
// `:gone`, a string is `'gone'`, and numbers / booleans / null / the
// temporal and exact kinds render bare.

// sv_spell renders one runtime value in canonical CX spelling. `kind`
// is the value's OWN kind name ('' when unknown — the runtime carrier
// then decides).
fn sv_spell(v ScalarValue, kind string) string {
	if kind == 'atom' {
		return ':' + scalar_value_str(v)
	}
	if v.is_string() {
		if kind in ['date', 'datetime', 'time', 'decimal', 'bigint', 'duration', 'period'] {
			return scalar_value_str(v)
		}
		return sv_quote(scalar_value_str(v))
	}
	return scalar_value_str(v)
}

// sv_quote renders a string value as a CX single-quoted literal.
fn sv_quote(s string) string {
	return "'" + s.replace('\\', '\\\\').replace("'", "\\'") + "'"
}

// sv_spell_member renders ONE declared `[enum …]` member. Members are
// stored normalized (quotes and an atom's `:` sigil stripped), so the
// spelling comes from the DECLARED kind of the constrained position —
// which is exactly the kind a conforming value has.
fn sv_spell_member(text string, declared_kind string) string {
	return match declared_kind {
		'atom' { ':' + text }
		'int', 'i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64', 'float', 'f16', 'f32',
		'f64', 'bool', 'null', 'date', 'datetime', 'time', 'decimal', 'bigint', 'duration',
		'period' {
			text
		}
		else { sv_quote(text) }
	}
}

// sv_spell_enum renders a declared member list as the clause the author
// wrote — `[enum :ok :err :pending]`, not the retired `:enum [a,b,c]`
// flag spelling.
fn sv_spell_enum(vals []string, declared_kind string) string {
	mut out := []string{cap: vals.len}
	for v in vals {
		out << sv_spell_member(v, declared_kind)
	}
	return '[enum ${out.join(" ")}]'
}

// sv_value_kind names the kind of a body/item scalar node. Attributes
// carry their ascription separately (sv_attr_kind).
fn sv_node_kind(n Node) string {
	if n.is_scalar_node() {
		return scalar_type_name(n.scalar_kind())
	}
	return ''
}

// sv_attr_kind names an attribute value's kind: the ascription when the
// attribute carries one (that is where `atom` lives), else the runtime
// carrier.
fn sv_attr_kind(a Attribute) string {
	if dt := a.data_type() {
		return dt
	}
	return scalar_runtime_type_name(a.value)
}

// ── Constraint helpers (S006 / S007 / S018) ─────────────────────────────────

// scalar_value_as_f64 returns a numeric form when the value is i64,
// f64, or a string parsable as f64. Returns none for non-numeric
// scalars (the range check is then a no-op — type mismatch is S005).
fn scalar_value_as_f64(v ScalarValue) ?f64 {
	return match v.kind() {
		.int_kind    { f64(v.int_value()) }
		.float_kind  { v.float_value() }
		.string_kind { cx_atof64(v.string_value()) or { return none } }
		else         { none }
	}
}

// sv_exact_image reports whether `s` is an exact-family digit image
// (optional sign, digits, at most one fraction point) — the shape
// cx_exact_num_cmp compares mathematically.
fn sv_exact_image(s string) bool {
	mut i := 0
	if s.len > 0 && (s[0] == `-` || s[0] == `+`) {
		i = 1
	}
	if i >= s.len {
		return false
	}
	mut dots := 0
	mut digits := 0
	for j := i; j < s.len; j++ {
		c := s[j]
		if c == `.` {
			dots++
			if dots > 1 {
				return false
			}
		} else if c >= `0` && c <= `9` {
			digits++
		} else {
			return false
		}
	}
	return digits > 0
}

// sv_exact_value_image returns the digit image of an exact-family value —
// i64 (beyond 2^53 an f64 round-trip is lossy) and the string-stored
// decimal/bigint kinds. f64 values return none (the float path stays
// approximate by nature).
fn sv_exact_value_image(v ScalarValue) ?string {
	if v.is_int() {
		return v.int_value().str()
	}
	if v.is_string() {
		s := v.string_value()
		return if sv_exact_image(s) { s } else { none }
	}
	return none
}

// check_range tests whether `v`'s numeric form lies in [min..max]
// (inclusive both ends). Empty bound = unbounded on that side.
// Returns a human-readable message when out of range, else none.
// Non-numeric values short-circuit (covered by S005).
//
// I1 stream 11 / #703 item E: exact-family values (decimal/bigint payloads
// are string-stored; i64 exceeds f64's 2^53 integer window) compare on the
// digit images via cx_exact_num_cmp when the bound is itself an exact
// image — approximate f64 bounds on exact types silently passed
// out-of-range values whose excess collapsed in the round-trip.
fn check_range(v ScalarValue, range_min string, range_max string) ?string {
	if img := sv_exact_value_image(v) {
		mut exact_ok := true
		if range_min != '' && sv_exact_image(range_min) {
			if cx_exact_num_cmp(img, range_min) < 0 {
				return 'value ${scalar_value_str(v)} below :range min ${range_min}'
			}
		} else if range_min != '' {
			exact_ok = false
		}
		if range_max != '' && sv_exact_image(range_max) {
			if cx_exact_num_cmp(img, range_max) > 0 {
				return 'value ${scalar_value_str(v)} above :range max ${range_max}'
			}
		} else if range_max != '' {
			exact_ok = false
		}
		if exact_ok {
			return none
		}
		// a non-exact bound (e.g. 1e6 notation) falls through to the legacy
		// float comparison below rather than silently skipping the check.
	}
	val := scalar_value_as_f64(v) or { return none }
	if range_min != '' {
		if min_v := cx_atof64(range_min) {
			if val < min_v {
				return 'value ${scalar_value_str(v)} below :range min ${range_min}'
			}
		}
	}
	if range_max != '' {
		if max_v := cx_atof64(range_max) {
			if val > max_v {
				return 'value ${scalar_value_str(v)} above :range max ${range_max}'
			}
		}
	}
	return none
}

// check_length tests whether the value's stringified byte length lies
// in [min..max] (inclusive both ends). Empty bound = unbounded.
// Spec/schema.md §12 S018: byte length, not codepoint length.
fn check_length(v ScalarValue, len_min string, len_max string) ?string {
	s := scalar_value_str(v)
	blen := s.len
	if len_min != '' {
		if min_v := strconv.atoi(len_min) {
			if blen < min_v {
				return 'byte length ${blen} below :len min ${min_v}'
			}
		}
	}
	if len_max != '' {
		if max_v := strconv.atoi(len_max) {
			if blen > max_v {
				return 'byte length ${blen} above :len max ${max_v}'
			}
		}
	}
	return none
}

// check_enum returns true when `v`'s string form matches one of the
// listed enum values. Empty list short-circuits to true (no constraint).
fn check_enum(v ScalarValue, vals []string) bool {
	if vals.len == 0 { return true }
	s := scalar_value_str(v)
	for cand in vals {
		if cand == s { return true }
	}
	return false
}

// ── Container productions ────────────────────────────────────

// validate_container_body checks an element whose schema declares a
// container body kind (`arr[T]` / `seq[T]` / `map[K, V]`
// §D15). The element must carry exactly one ArrayNode (for `arr`),
// SequenceNode (for `seq`), or MapNode (for `map`) as its sole body
// item — adjacent comments / directives are ignored.
//
//   - Item-type mismatches emit S005.
//   - Wrong container shape emits S005 ("declared :arr, got :map" etc.).
//   - `:len` on a container body applies to the item count, not byte
//     length; out-of-bounds emits S018.
//   - Map keys are strings; non-string keys
//     emit S005.
//   - Nested productions recurse via parse_container_kind on the
//     item_kind / key_kind text — `arr[arr[float]]` validates each
//     outer item as an ArrayNode of floats.
// validate_algebraic_body (stream 16 W2, L66 — schema.md §4): the
// [or T…] / [tuple T…] / [ref Name] body shapes, validated recursively.
//   - or: the body (single scalar or collection) matches AT LEAST ONE
//     member type — probed member-wise into a scratch diagnostic list;
//     no member matching is ONE S005 naming the union.
//   - tuple: exactly one collection literal of EXACTLY len(members)
//     items; item i validates against member i.
//   - typeref ([ref Name]): the body validates against the NAMED type's
//     body rule, resolved from the model FAIL-CLOSED (an unknown name
//     is S025, never a silent pass).
fn validate_algebraic_body(e Element, body BodyRule, sm SchemaModel, mut diags []Diagnostic) {
	match body.kind {
		'or' {
			mut any_ok := false
			for m in body.members {
				mut scratch := []Diagnostic{}
				probe_member_type(e, m, sm, mut scratch)
				if scratch.len == 0 {
					any_ok = true
					break
				}
			}
			if !any_ok {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: value matches no member of :[or ${body.members.join(" ")}]'
				}
			}
		}
		'tuple' {
			collection := single_collection_node(e) or {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: declared :[tuple ${body.members.join(" ")}] but no collection literal found'
				}
				return
			}
			mut items := []Node{}
			if collection.is_array_node() {
				items = collection.array_node().items.clone()
			} else if collection.is_sequence_node() {
				items = collection.sequence_node().items.clone()
			} else {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: declared :[tuple …], got :${collection_kind_name(collection)}'
				}
				return
			}
			if items.len != body.members.len {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: tuple arity mismatch (declared ${body.members.len}, got ${items.len})'
				}
				return
			}
			for i, m in body.members {
				validate_container_item(e.name, '[${i}]', m, items[i], mut diags)
			}
		}
		'typeref' {
			target := body.item_kind
			if target == '' {
				diags << Diagnostic{
					code:    'S025'
					message: 'body of <${e.name}>: [ref] missing the target type name'
				}
				return
			}
			if target !in sm.types {
				diags << Diagnostic{
					code:    'S025'
					message: 'body of <${e.name}>: [ref ${target}] names an unknown type — refs resolve fail-closed, never silently pass'
				}
				return
			}
			validate_element(e, target, sm, mut diags)
		}
		else {}
	}
}

// probe_member_type validates the element's body against ONE member type
// text into a scratch list (the or-union probe).
fn probe_member_type(e Element, member string, sm SchemaModel, mut scratch []Diagnostic) {
	m := member.trim_space()
	// container member: [list T] etc. spelled glued in member position is
	// retired; the bracket-prefix text arrives verbatim ('[list u16]').
	if m.starts_with('[') && m.ends_with(']') {
		inner := m[1..m.len - 1].trim_space()
		toks := split_ws_quote_bracket(inner)
		if toks.len > 0 {
			mut br := BodyRule{
				declared: true
			}
			match toks[0] {
				'list' {
					br.kind = 'arr'
					if toks.len > 1 {
						br.item_kind = toks[1..].join(' ')
					}
					validate_container_body(e, br, mut scratch)
					return
				}
				'seq' {
					br.kind = 'seq'
					if toks.len > 1 {
						br.item_kind = toks[1..].join(' ')
					}
					validate_container_body(e, br, mut scratch)
					return
				}
				'map' {
					br.kind = 'map'
					if toks.len > 1 {
						br.key_kind = toks[1]
					}
					if toks.len > 2 {
						br.item_kind = toks[2..].join(' ')
					}
					validate_container_body(e, br, mut scratch)
					return
				}
				else {}
			}
		}
		scratch << Diagnostic{
			code:    'S005'
			message: 'unsupported member type ${m}'
		}
		return
	}
	// scalar member: the body's single scalar must match. A single TEXT
	// body counts as a string scalar (the data-mode quoted-string body
	// lands as TextNode — same duality the scalar arm tolerates).
	if scalar := single_scalar_value(e) {
		if !scalar_value_matches_type(scalar, m) {
			scratch << Diagnostic{
				code:    'S005'
				message: 'member mismatch'
			}
		}
		return
	}
	mut text_val := ''
	mut text_count := 0
	for n in e.items {
		if n.is_text_node() {
			text_count++
			text_val = n.text_node().value
		} else if n.is_comment_node() || n.is_pi_node() || n.is_xml_decl_node()
			|| n.is_cx_directive_node() {
			continue
		} else {
			text_count = -99
			break
		}
	}
	if text_count == 1 {
		if !scalar_value_matches_type(sv_of(text_val), m) {
			scratch << Diagnostic{
				code:    'S005'
				message: 'member mismatch'
			}
		}
		return
	}
	scratch << Diagnostic{
		code:    'S005'
		message: 'no scalar body'
	}
}

fn validate_container_body(e Element, body BodyRule, mut diags []Diagnostic) {
	collection := single_collection_node(e) or {
		diags << Diagnostic{
			code:    'S005'
			message: 'body of <${e.name}>: declared :${body.kind}[${container_item_text(body)}] but no collection literal found'
		}
		return
	}
	match body.kind {
		'arr' {
			if collection.is_array_node() {
				arr := collection.array_node()
				validate_collection_items(e.name, body, arr.items, mut diags)
			} else {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: declared :arr[${body.item_kind}], got :${collection_kind_name(collection)}'
				}
			}
		}
		'seq' {
			if collection.is_sequence_node() {
				seq := collection.sequence_node()
				validate_collection_items(e.name, body, seq.items, mut diags)
			} else {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: declared :seq[${body.item_kind}], got :${collection_kind_name(collection)}'
				}
			}
		}
		'map' {
			if collection.is_map_node() {
				mn := collection.map_node()
				validate_map_entries(e.name, body, mn.entries(), mut diags)
			} else {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${e.name}>: declared :map[${body.key_kind}, ${body.item_kind}], got :${collection_kind_name(collection)}'
				}
			}
		}
		else {}
	}
}

// single_collection_node returns the lone collection-literal body
// item of `e`, or none if `e` carries zero, more than one, or a
// non-collection body. Comment / PI / directive nodes are skipped so
// `[ports [; comment ] [80, 443]]` still resolves to the ArrayNode.
fn single_collection_node(e Element) ?Node {
	// Index-based, NOT a `mut found ?Node` accumulator: under the newer V a
	// sum-type-option local mis-codegens both `found != none` (reads `.state` off
	// the payload) and `found = n` (Node→?Node assignment doesn't auto-wrap). We
	// track the index and auto-wrap only at the `return` (which is unaffected).
	mut found_idx := -1
	for idx, n in e.items {
		if n.is_comment_node() || n.is_pi_node() || n.is_xml_decl_node()
			|| n.is_cx_directive_node() || n.is_raw_text_node() { continue }
		if n.is_array_node() || n.is_sequence_node() || n.is_map_node() {
			if found_idx >= 0 { return none }
			found_idx = idx
			continue
		}
		// Any other node (Element, TextNode, ScalarNode, …) means the
		// body isn't a single collection literal.
		return none
	}
	if found_idx >= 0 {
		return e.items[found_idx]
	}
	return none
}

fn collection_kind_name(n Node) string {
	return match n.kind() {
		.array_node    { 'arr' }
		.sequence_node { 'seq' }
		.map_node      { 'map' }
		else           { 'other' }
	}
}

fn container_item_text(body BodyRule) string {
	if body.kind == 'map' { return '${body.key_kind}, ${body.item_kind}' }
	return body.item_kind
}

// validate_collection_items checks each item of an ArrayNode or
// SequenceNode against the declared item type. Recursive container
// types are recognized via parse_container_kind on the item_kind
// text. The `:len` constraint (if any) gates the item count.
fn validate_collection_items(host string, body BodyRule, items []Node, mut diags []Diagnostic) {
	if body.len_min != '' || body.len_max != '' {
		if msg := check_item_count(items.len, body.len_min, body.len_max) {
			diags << Diagnostic{
				code:    'S018'
				message: 'body of <${host}>: ${msg}'
			}
		}
	}
	for i, item in items {
		validate_container_item(host, '[${i}]', body.item_kind, item, mut diags)
	}
}

// validate_map_entries checks each MapEntry against the declared
// `:map[K, V]` types. Keys are atomic scalars; values
// recurse through validate_container_item so nested productions
// (`map[string, arr[u32]]`) are honoured.
fn validate_map_entries(host string, body BodyRule, entries []MapEntry, mut diags []Diagnostic) {
	if body.len_min != '' || body.len_max != '' {
		if msg := check_item_count(entries.len, body.len_min, body.len_max) {
			diags << Diagnostic{
				code:    'S018'
				message: 'body of <${host}>: ${msg}'
			}
		}
	}
	for i, entry in entries {
		key_path := '.key[${i}]'
		key_kind := entry.key_kind()
		// RULED: CKEY-1 — a compound key is no scalar key kind: it matches a
		// declared key kind only when the schema names its own kind (`array`
		// / `sequence`); its image (a string payload) never satisfies `string`
		// nor a [keys …] clause (S005).
		if entry.is_compound() {
			if body.key_kind != key_kind && body.key_kind != 'any' {
				diags << Diagnostic{
					code:    'S005'
					message: 'body of <${host}>${key_path}: type mismatch (declared key :${body.key_kind}, got the compound key :${key_kind} ${entry.key_value.string_value()})'
				}
			}
			validate_container_item(host, '[${i}]', body.item_kind, entry.value, mut diags)
			continue
		}
		if !scalar_value_matches_type(entry.key_value, body.key_kind) {
			diags << Diagnostic{
				code:    'S005'
				message: 'body of <${host}>${key_path}: type mismatch (declared key :${body.key_kind}, got :${key_kind} = ${sv_spell(entry.key_value, key_kind)})'
			}
		}
		if body.keys.declared {
			validate_map_key_clauses(host, key_path, body, entry.key_value, key_kind, mut
				diags)
		}
		validate_container_item(host, '[${i}]', body.item_kind, entry.value, mut diags)
	}
	// `[keys [enum …] [req]]` — totality (schema.md §7.2, RULED: EN-2
	// P10). Every declared member must be PRESENT; the absent ones are
	// named, in declared order, by S021. Without `[req]` the key set is
	// subset-closed and absence is legal.
	if body.keys.declared && body.keys.total && body.keys.enum_vals.len > 0 {
		mut present := map[string]bool{}
		for entry in entries {
			if !entry.is_compound() {
				present[scalar_value_str(entry.key_value)] = true
			}
		}
		mut missing := []string{}
		for m in body.keys.enum_vals {
			if m !in present {
				missing << sv_spell_member(m, body.key_kind)
			}
		}
		if missing.len > 0 {
			diags << Diagnostic{
				code:    'S021'
				message: 'body of <${host}>: [keys … [req]] declares a total key set — member(s) ${missing.join(", ")} absent'
			}
		}
	}
}

// validate_map_key_clauses applies the `[keys CLAUSE…]` wrapper to ONE
// map key (schema.md §7.2 — RULED: EN-2, P10). Each wrapped clause
// fires its OWN code against the key; the wrapper mints none.
fn validate_map_key_clauses(host string, key_path string, body BodyRule, key ScalarValue,
	key_kind string, mut diags []Diagnostic) {
	kr := body.keys
	if kr.pat != '' {
		if !schema_pattern_match(kr.pat, scalar_value_str(key)) {
			diags << Diagnostic{
				code:    'S008'
				message: 'body of <${host}>${key_path}: key ${sv_spell(key, key_kind)} does not match [keys [pattern \'${kr.pat}\']]'
			}
		}
	}
	if kr.range_min != '' || kr.range_max != '' {
		if msg := check_range(key, kr.range_min, kr.range_max) {
			diags << Diagnostic{
				code:    'S006'
				message: 'body of <${host}>${key_path}: key ${msg} (declared by [keys [range …]])'
			}
		}
	}
	if kr.len_min != '' || kr.len_max != '' {
		if msg := check_length(key, kr.len_min, kr.len_max) {
			diags << Diagnostic{
				code:    'S018'
				message: 'body of <${host}>${key_path}: key ${msg} (declared by [keys [len …]])'
			}
		}
	}
	if kr.enum_vals.len > 0 && !check_enum(key, kr.enum_vals) {
		diags << Diagnostic{
			code:    'S007'
			message: 'body of <${host}>${key_path}: key ${sv_spell(key, key_kind)} not in [keys ${sv_spell_enum(kr.enum_vals, body.key_kind)}]'
		}
	}
}

// validate_container_item dispatches on the declared item type.
// Atomic scalar item types match via scalar_value_matches_type;
// nested `arr[T]` / `seq[T]` / `map[K, V]` item types recurse
// through validate_container_body-like logic. `:elem` items must
// be Element nodes (any name); `:any` / `:scalar` bypass per the
// existing catalog.
fn validate_container_item(host string, path string, declared string, item Node, mut diags []Diagnostic) {
	if shape_text_names_record(declared) {
		validate_value_shape('body of <${host}>${path}', parse_shape_text(declared), item, SchemaMode.open, mut
			diags)
		return
	}
	if k, kk, ik := parse_container_kind(declared) {
		nested := BodyRule{ declared: true, kind: k, key_kind: kk, item_kind: ik }
		match k {
			'arr' {
				if item.is_array_node() {
					arr := item.array_node()
					validate_collection_items('${host}${path}', nested, arr.items, mut diags)
				} else {
					diags << Diagnostic{
						code:    'S005'
						message: 'body of <${host}>${path}: declared :arr[${ik}], got :${collection_kind_name(item)}'
					}
				}
			}
			'seq' {
				if item.is_sequence_node() {
					sn := item.sequence_node()
					validate_collection_items('${host}${path}', nested, sn.items, mut diags)
				} else {
					diags << Diagnostic{
						code:    'S005'
						message: 'body of <${host}>${path}: declared :seq[${ik}], got :${collection_kind_name(item)}'
					}
				}
			}
			'map' {
				if item.is_map_node() {
					mn := item.map_node()
					validate_map_entries('${host}${path}', nested, mn.entries(), mut diags)
				} else {
					diags << Diagnostic{
						code:    'S005'
						message: 'body of <${host}>${path}: declared :map[${kk}, ${ik}], got :${collection_kind_name(item)}'
					}
				}
			}
			else {}
		}
		return
	}
	if declared == 'elem' {
		if !item.is_element() {
			diags << Diagnostic{
				code:    'S005'
				message: 'body of <${host}>${path}: declared :elem, got non-element item'
			}
		}
		return
	}
	if declared == 'any' || declared == 'scalar' || declared == '' { return }
	scalar := node_as_scalar(item) or {
		diags << Diagnostic{
			code:    'S005'
			message: 'body of <${host}>${path}: declared :${declared}, got non-scalar item'
		}
		return
	}
	if !scalar_value_matches_type(scalar, declared) {
		node_kind := sv_node_kind(item)
		got := if node_kind != '' { node_kind } else { scalar_runtime_type_name(scalar) }
		diags << Diagnostic{
			code:    'S005'
			message: 'body of <${host}>${path}: type mismatch (declared :${declared}, got :${got} = ${sv_spell(scalar, got)})'
		}
	}
}

// node_as_scalar projects a Node onto a ScalarValue when the node is
// a scalar-bearing leaf. ScalarNode is the typed form; TextNode is a
// string. EntityRef / collection / element nodes return none.
fn node_as_scalar(n Node) ?ScalarValue {
	return match n.kind() {
		.scalar_node { n.scalar_node().value }
		.text_node   { sv_of(n.text_node().value) }
		else         { none }
	}
}

// check_item_count tests an integer count against `:len='M..N'`-style
// bounds. Reuses the textual bounds carried in BodyRule.len_min /
// .len_max; an empty bound means unbounded on that side. Errors
// surface as the same S018 code as byte-length violations — the
// validator distinguishes via message text.
fn check_item_count(count int, len_min string, len_max string) ?string {
	if len_min != '' {
		min_v := strconv.atoi(len_min) or { -1 }
		if min_v >= 0 && count < min_v {
			return 'item count ${count} below :len min ${min_v}'
		}
	}
	if len_max != '' {
		max_v := strconv.atoi(len_max) or { -1 }
		if max_v >= 0 && count > max_v {
			return 'item count ${count} above :len max ${max_v}'
		}
	}
	return none
}

// ── `[of TypeName]` membership — the ONE validator, entered at a TYPE ────────
//
// RULED: EN-1 P4 (`ledger/rulings_2026_08_31_enum_campaign.md`). The
// `[?match … [of T] …]` clause validates its scrutinee against the
// resolved type T before dispatching to arms. That runtime test is what
// makes the STATIC exhaustiveness claim sound: with it, no out-of-set
// value can thread the covered arms.
//
// Ring placement (partition §2): the VERDICT is computed here, in the
// Ring-0 validator. The err VALUE is constructed by the caller in Ring 1
// via mk_err — err values are never built in Ring 0 (the #1126 trap, on
// record).
//
// Entering at a type rather than at a document root is the point: `[of]`
// names a TYPE, and the scrutinee is a value, not a document. Wrapping
// the value in a synthetic root would drag in S017 root-name matching,
// which has nothing to do with the question being asked.

// validate_node_against_type runs the schema's rules for ONE named type
// against ONE value, returning the diagnostics it produces. An unknown
// type name is an error (fail-closed); a clean value yields an empty
// list.
pub fn validate_node_against_type(schema_text string, type_name string, n Node) ![]Diagnostic {
	sm := parse_schema(schema_text)!
	st := sm.types[type_name] or {
		return error('unknown schema type `${type_name}`')
	}
	mut diags := []Diagnostic{}
	// An ELEMENT scrutinee validates as that type's element declaration —
	// the element-variant case (`[or …]` members that are `[ref …]`s).
	if n.is_element() {
		validate_element(n.element(), type_name, sm, mut diags)
		return diags
	}
	// A SCALAR scrutinee validates against the type's BODY rule: the
	// declared-kind test first (S005), then the §7 constraint catalog.
	// This is the atom / string / int enum case — the enum campaign's
	// own worked shape.
	if !st.body.declared || !is_scalar_kind(st.body.kind) {
		return diags
	}
	sv, kind := node_scalar_kinded(n) or { return diags }
	if !scalar_value_matches_type_kinded(sv, kind, st.body.kind) {
		diags << Diagnostic{
			code:    'S005'
			message: 'type mismatch (declared :${st.body.kind}, got :${kind} = ${sv_spell(sv, kind)})'
		}
		// A kind mismatch makes every value-domain clause below
		// meaningless — report the one real fault, not a cascade.
		return diags
	}
	if st.body.enum_vals.len > 0 && !check_enum(sv, st.body.enum_vals) {
		diags << Diagnostic{
			code:    'S007'
			message: 'value ${sv_spell(sv, kind)} not in ${sv_spell_enum(st.body.enum_vals, st.body.kind)}'
		}
	}
	if st.body.pat != '' && !schema_pattern_match(st.body.pat, scalar_value_str(sv)) {
		diags << Diagnostic{
			code:    'S008'
			message: 'value ${sv_spell(sv, kind)} does not match [pattern \'${st.body.pat}\']'
		}
	}
	if st.body.range_min != '' || st.body.range_max != '' {
		if msg := check_range(sv, st.body.range_min, st.body.range_max) {
			diags << Diagnostic{ code: 'S006', message: msg }
		}
	}
	if st.body.len_min != '' || st.body.len_max != '' {
		if msg := check_length(sv, st.body.len_min, st.body.len_max) {
			diags << Diagnostic{ code: 'S018', message: msg }
		}
	}
	return diags
}

// node_scalar_kinded projects a scalar-shaped Node to (value, kind).
// A TextNode is a string value to the schema (the #813 symmetry).
fn node_scalar_kinded(n Node) ?(ScalarValue, string) {
	if n.is_scalar_node() {
		s := n.scalar_node()
		return s.value, scalar_type_name(s.data_type)
	}
	if n.is_text_node() {
		return sv_of(n.text_node().value), 'string'
	}
	return none
}

// schema_type_is_enumerable reports whether a named type's domain is
// FINITELY ENUMERABLE (RULED: EN-1 P2's coverage domain) and, when it
// is, returns its members in DECLARED order together with their kind.
//
// Enumerable: an `[enum V…]` of any scalar kind, `bool`, and `null`.
// (`[or T…]` unions of element variants are covered structurally by the
// arm walk, not by a member list, so they are reported separately.)
pub fn schema_type_enum_members(schema_text string, type_name string) !([]string, string, bool) {
	sm := parse_schema(schema_text)!
	st := sm.types[type_name] or {
		return error('unknown schema type `${type_name}`')
	}
	if st.body.enum_vals.len > 0 {
		return st.body.enum_vals.clone(), st.body.kind, true
	}
	if st.body.declared && st.body.kind == 'bool' {
		return ['true', 'false'], 'bool', true
	}
	if st.body.declared && st.body.kind == 'null' {
		return ['null'], 'null', true
	}
	return []string{}, st.body.kind, false
}

// schema_member_spelling renders one declared member in canonical CX
// spelling — `:ok` for an atom domain, `'ok'` for a string one. Public
// so the lint core and the evaluator name members the SAME way the
// validator's S-code messages do (the D4 rider, generalized).
pub fn schema_member_spelling(member string, declared_kind string) string {
	return sv_spell_member(member, declared_kind)
}

// schema_type_shape_matches is the §5.4 type guard's test — RULED: EN A3.
//
// SHAPE only. The guard fires iff validating `e` against `type_name`
// produces no diagnostic OUTSIDE the value-domain constraint catalog;
// the constraint clauses themselves (`[range]` S006, `[enum]` S007,
// `[pattern]` S008, `[len]` S018 — schema.md §7's refinements) do NOT
// participate.
//
// The partition is the one schema.md already draws between §4 (the
// algebraic body SHAPES) and §7 (the constraint catalog). A type guard
// is a DISCRIMINATOR — "which variant is this" — which is the question
// a pattern position asks; full validity is a different question, asked
// explicitly. Consequences, both deliberate: a `[:Job $j]` arm fires on
// a job carrying a constraint violation (the author's job-handler
// should run for a malformed job, not decline exactly when it is
// broken), and the guard therefore CANNOT fail on constraint grounds,
// which is what lets it structurally cover its variant for `[of]`
// exhaustiveness (P2 — coverage is structural).
pub fn schema_type_shape_matches(schema_text string, type_name string, e Element) !bool {
	sm := parse_schema(schema_text)!
	if type_name !in sm.types {
		return error('unknown schema type `${type_name}`')
	}
	// The element's NAME is the first half of its shape. schema.md §3:
	// "the element name in the schema is the type name being defined",
	// so an element of type `job` is an element named `job`.
	//
	// Without this, the guard degenerated into a pure structural
	// coincidence test: `[note id='7']` matched `[:job]` whenever `note`
	// and `job` happened to declare the same attributes — which is
	// exactly the discrimination failure a type guard exists to prevent,
	// and which the conformance corpus caught.
	if e.name != type_name {
		return false
	}
	mut diags := []Diagnostic{}
	validate_element(e, type_name, sm, mut diags)
	for d in diags {
		if d.severity != .error_severity {
			continue
		}
		if d.code in schema_constraint_codes {
			continue
		}
		return false
	}
	return true
}

// schema_constraint_codes are the value-domain refinement codes of the
// §7 catalog — the ones a SHAPE test excludes (EN A3).
const schema_constraint_codes = ['S006', 'S007', 'S008', 'S018']
