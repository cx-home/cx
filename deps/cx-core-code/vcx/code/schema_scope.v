module code

import os
import cx

// schema_scope.v — the PROGRAM reading's schema scope.
//
// RULED: EN-1 pins P1 / P15 and adjudication A2
// (`ledger/rulings_2026_08_31_enum_campaign.md`). This file trues audit
// deltas D1 and D2 together, because they are one missing mechanism seen
// from two sides:
//
//   - D2 — a program had NO live schema-scope channel at all.
//     `[?cx schema=…]` at the top of a program module did not load a
//     schema; it flowed through the program reading as a VALUE and
//     echoed into the result image. schema.md §13 defined the directive
//     for target documents (the data reading) only.
//   - D1 — the §5.4 `[:TypeName …]` type guard was consequently DEAD in
//     the engine: the spec says "if no schema is in scope, type guards
//     MUST raise cx-err:CXER0100 at program load time", but with no
//     notion of scope to consult, the guard parsed, ran, matched
//     nothing, and fell silently through to `[else]`.
//
// The channel here is what `[of TypeName]` (EN-1) and the §5.4 guard
// BOTH resolve against — defined once, per P1's "the SAME schema-scope
// resolution, defined once".
//
// Scope is RESOLUTION-ONLY (P15). It feeds type resolution and nothing
// else: it never auto-validates `$doc` or any data root, and the
// `--schema` CLI flag remains a validate-surface flag with no effect on
// program scope. Validation stays an explicit act.
//
// The runtime registry (`register-schema`) is deliberately EXCLUDED
// from load-time scope (P1): load-time meaning may not depend on
// runtime mutation order.

// install_module_schema_scope builds the module's in-scope schema set
// from its top-level forms and installs it on the program state. Called
// at MODULE LOAD — after parse, before evaluation.
//
// P15: a module may carry MULTIPLE `[?cx schema=…]` / `[?cx
// schema-inline …]` directives; the in-scope set is their union. (The
// data-document single-directive rule S009 is unchanged — it governs
// the data reading.)
pub fn install_module_schema_scope(items []cx.ProgramNode, mut env MatchEnv) ! {
	mut entries := []SchemaScopeEntry{}
	for it in items {
		if it !is cx.ProgramLiteral {
			continue
		}
		lit := it as cx.ProgramLiteral
		if lit.kind != .node_lit {
			continue
		}
		nd := lit.node() or { continue }
		if !nd.is_cx_directive_node() {
			continue
		}
		d := nd.cx_directive_node()
		if d.attrs.len == 0 {
			continue
		}
		verb := d.attrs[0].name
		match verb {
			'schema' {
				path := cx.scalar_value_str_public(d.attrs[0].value).trim_space()
				if path == '' {
					return schema_scope_err('`[?cx schema=]` names no path')
				}
				text := read_module_schema_file(path)!
				entries << new_schema_scope_entry(path, text)!
			}
			'schema-inline' {
				// The children ARE the schema document — header element
				// included — so an inline schema hashes and parses exactly
				// as the file form does (schema.md §13.1: "schema travels
				// with the data"). This is the twin P1 requires so that
				// EN-5's R2 refusal of a nominal program-layer `[?enum]`
				// stays honest: a single-file program declares its closed
				// set with no external artifact and no file-management
				// friction.
				text := inline_schema_text(d)
				if text.trim_space() == '' {
					return schema_scope_err('`[?cx schema-inline …]` carries no schema body')
				}
				entries << new_schema_scope_entry('[?cx schema-inline]', text)!
			}
			else {}
		}
	}
	// Tier 2 — the module's `cx.lock` [schemas] pins (§13.3), resolved
	// name → hash → content, fail-closed at every hop.
	entries << lockfile_schema_scope_entries(mut env)
	env.state.schema_scope = entries
}

// new_schema_scope_entry parses a schema text far enough to know which
// types it declares, so `[of]` resolution is a lookup rather than a
// re-parse per site. A schema that does not load refuses HERE, at
// module load, naming its origin — never lazily at the first `[of]`.
fn new_schema_scope_entry(origin string, text string) !SchemaScopeEntry {
	sm := cx.parse_schema(text) or {
		return schema_scope_err('schema `${origin}` failed to load: ${err.msg()}')
	}
	mut names := sm.types.keys()
	names.sort()
	return SchemaScopeEntry{
		origin: origin
		text:   text
		types:  names
	}
}

// read_module_schema_file resolves a `[?cx schema=PATH]` path against
// the MODULE's directory (the resource named by argv[0]), falling back
// to the process working directory when the program was not launched
// from a file (`-e`, stdin, an embedded host). Same path rules as
// `[?cx include=…]`: no URL fetching, no `file:` scheme.
fn read_module_schema_file(path string) !string {
	if path.contains('://') {
		return schema_scope_err('`[?cx schema=${path}]` — schema paths are filesystem paths; URL fetching is not a reader capability (schema.md §13)')
	}
	full := if os.is_abs_path(path) {
		path
	} else {
		os.join_path(module_base_dir(), path)
	}
	// the schema file is READ: the read grant and its roots are charged, as a
	// path-form [?lib] charges them (cx-core-code#54)
	if d := cap_read_denial_message(full, '[?cx schema=${path}]') {
		return EvalError{
			code:    cap_denied_code
			message: d
		}
	}
	return os.read_file(full) or {
		return schema_scope_err('`[?cx schema=${path}]` references a schema that does not resolve (looked in ${module_base_dir()})')
	}
}

// module_base_dir is the directory relative paths resolve against: the
// directory of the resource being run.
fn module_base_dir() string {
	argv := program_argv()
	if argv.len > 0 {
		res := argv[0]
		if res != '' && res != '-e' && res != 'stdin' && os.exists(res) {
			d := os.dir(res)
			if d != '' {
				return d
			}
		}
	}
	return os.getwd()
}

// inline_schema_text reconstructs the schema document carried inline by
// a `[?cx schema-inline …]` directive from its child nodes.
fn inline_schema_text(d cx.CXDirectiveNode) string {
	doc := cx.Document{
		prolog:   []cx.Node{}
		doctype:  ?cx.DoctypeDecl(none)
		elements: d.items.clone()
	}
	return cx.emit_cx(doc)
}

// lockfile_schema_scope_entries resolves the module's `cx.lock`
// `[schemas]` pins to content and returns them as scope entries.
//
// Silent-skip is deliberate and is P17's load-time counterpart: a pin
// whose CONTENT is not available (no `CX_SCHEMA_STORE`, an unpinned
// hash, content that fails hash self-verification) contributes no
// types, so a `[of]` naming one of them reaches the ordinary
// "unresolvable" refusal below — which names the type and says where it
// looked — rather than dying here with a store-shaped message about a
// schema the program may never reference.
fn lockfile_schema_scope_entries(mut env MatchEnv) []SchemaScopeEntry {
	mut out := []SchemaScopeEntry{}
	lf := env.state.module_lockfile() or { return out }
	for p in lf.schemas {
		text := schema_registry_resolve_content(mut env, p.hash) or { continue }
		e := new_schema_scope_entry('cx.lock [schemas] pin `${p.name}`', text) or { continue }
		out << e
	}
	return out
}

// ── Resolution ───────────────────────────────────────────────────────────────

// SchemaTypeResolution carries a successful `[of TypeName]` / `[:TypeName]`
// resolution: the schema that declares the type, plus the type name.
pub struct SchemaTypeResolution {
pub mut:
	type_name string
	origin    string
	text      string
}

// resolve_schema_type resolves a type NAME against the module's schema
// scope, fail-closed (P1).
//
// Resolution ORDER is the two tiers P1 names: the module's `[?cx
// schema…]` directives first, then its `cx.lock` `[schemas]` pins. The
// tiers exist precisely to disambiguate between them, so a name found
// in tier 1 wins over the same name in tier 2. Ambiguity WITHIN a tier
// — two in-scope schemas declaring one name, with nothing to prefer
// between them — is the fail-closed case and names the candidates.
//
// Every failure is `cx-err:CXER0100` at program load, per §5.4's
// "type guards MUST raise cx-err:CXER0100 at program load time" — the
// sentence this machinery finally makes true.
pub fn resolve_schema_type(env &MatchEnv, type_name string, site string) !SchemaTypeResolution {
	scope := env.state.schema_scope
	if scope.len == 0 {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: '${site} names schema type `${type_name}` but NO schema is in scope — declare one with `[?cx schema=PATH.cxs]`, carry it inline with `[?cx schema-inline …]`, or pin it in cx.lock (schema.md §13; code.md §5.4)'
		}
	}
	mut directive_hits := []SchemaScopeEntry{}
	mut pin_hits := []SchemaScopeEntry{}
	for e in scope {
		if type_name !in e.types {
			continue
		}
		if e.origin.starts_with('cx.lock ') {
			pin_hits << e
		} else {
			directive_hits << e
		}
	}
	// Tier 1 — the module's own directives.
	if directive_hits.len == 1 {
		return schema_type_resolution(directive_hits[0], type_name)
	}
	if directive_hits.len > 1 {
		return ambiguous_schema_type_err(type_name, site, directive_hits)
	}
	// Tier 2 — cx.lock pins.
	if pin_hits.len == 1 {
		return schema_type_resolution(pin_hits[0], type_name)
	}
	if pin_hits.len > 1 {
		return ambiguous_schema_type_err(type_name, site, pin_hits)
	}
	mut origins := []string{cap: scope.len}
	for e in scope {
		origins << e.origin
	}
	return EvalError{
		code:    'cx-err:CXER0100'
		message: '${site} names schema type `${type_name}`, which no schema in scope declares — in scope: ${origins.join(', ')} (schema.md §13; code.md §5.4)'
	}
}

fn schema_type_resolution(e SchemaScopeEntry, type_name string) SchemaTypeResolution {
	return SchemaTypeResolution{
		type_name: type_name
		origin:    e.origin
		text:      e.text
	}
}

fn ambiguous_schema_type_err(type_name string, site string, hits []SchemaScopeEntry) EvalError {
	mut origins := []string{cap: hits.len}
	for h in hits {
		origins << h.origin
	}
	return EvalError{
		code:    'cx-err:CXER0100'
		message: '${site} names schema type `${type_name}`, which ${hits.len} in-scope schemas declare — ${origins.join(', ')}; a type name must resolve to exactly one schema (schema.md §13)'
	}
}

fn schema_scope_err(msg string) EvalError {
	return EvalError{
		code:    'cx-err:CXER0100'
		message: msg
	}
}

// ── `[of TypeName]` runtime membership (P4) ──────────────────────────────────

// of_membership_violation runs the P4 membership test for a `[?match …
// [of T] …]` scrutinee and returns the refusal when the value is not a
// member of the resolved type. `none` means the value is in the set and
// dispatch proceeds to the arms.
//
// Ring placement: the VERDICT comes from the Ring-0 validator
// (`cx.validate_node_against_type`); the err VALUE is built HERE, in
// Ring 1 — err values are never constructed in Ring 0 (the #1126 trap).
fn of_membership_violation(value cx.Node, type_name string, mut env MatchEnv) ?EvalError {
	res := resolve_schema_type(env, type_name, '[?match] [of ${type_name}]') or {
		if err is EvalError {
			return err
		}
		return schema_scope_err(err.msg())
	}
	// in the link kit the validator is reached through its hook
	// (g_validate_node_against_type, codec_hook_validator; cx-private#2008)
	diags := schema_validate_node_against_type(res.text, res.type_name, value) or {
		return schema_scope_err('[?match] [of ${type_name}]: ${err.msg()}')
	}
	for d in diags {
		if d.severity != .error_severity {
			continue
		}
		// The message carries the S-code and the value in CANONICAL
		// spelling (the D4 rider): `:gone` and `'gone'` are distinct
		// values in distinct kinds, and a diagnostic that renders them
		// identically cannot be acted on.
		return dir_refusal('cx-err:CXER0100', '[?match] [of ${type_name}]: ${d.code}: ${d.message}')
	}
	return none
}

// match_value_spelling renders a scrutinee for the P6 fall-through
// message in canonical CX spelling.
fn match_value_spelling(v cx.Node) string {
	if v.is_scalar_node() {
		k := cx.scalar_type_name_public(v.scalar_kind())
		if k == 'atom' {
			return ':' + cx.scalar_value_str_public(v.scalar_value())
		}
		if k == 'string' {
			return "'" + cx.scalar_value_str_public(v.scalar_value()) + "'"
		}
		return cx.scalar_value_str_public(v.scalar_value())
	}
	if v.is_text_node() {
		v_txt := v.text_node()
		return "'" + v_txt.value + "'"
	}
	if v.is_element() {
		v_el := v.element()
		return '[${v_el.name} …]'
	}
	return 'the scrutinee'
}

// ── Load-time type-guard resolution (D1) ─────────────────────────────────────

// check_type_guards_resolve walks the whole program AST and resolves
// every `[:TypeName …]` pattern head against the module's schema scope,
// at MODULE LOAD.
//
// This is what finally makes code.md §5.4's normative sentence true —
// "if no schema is in scope, type guards MUST raise cx-err:CXER0100 at
// program load time". Doing it lazily, when a guard is first evaluated,
// would be a weaker and less useful contract: a guard sitting in a
// branch this run never takes would stay silently broken until the day
// it was reached.
pub fn check_type_guards_resolve(items []cx.ProgramNode, env &MatchEnv) ! {
	for it in items {
		check_type_guards_node(it, env)!
	}
}

fn check_type_guards_node(n cx.ProgramNode, env &MatchEnv) ! {
	match n {
		cx.ProgramPattern {
			if n.head.kind == .type_guard {
				resolve_schema_type(env, n.head.value, '[:${n.head.value}]')!
			}
			for c in n.body {
				check_type_guards_node(c, env)!
			}
			for a in n.attrs {
				if v := a.value {
					check_type_guards_node(v, env)!
				}
			}
		}
		cx.Program {
			check_type_guards_node(n.body, env)!
		}
		cx.ProgramDirective {
			for s in n.slots() {
				check_type_guards_node(s.value, env)!
			}
		}
		cx.ProgramCall {
			for a in n.args() {
				check_type_guards_node(a, env)!
			}
		}
		cx.ProgramForComp {
			// the clause nodes ride THE ONE walk (L100) — an [order-by]
			// clause's keys included (RULED: ORDK-1)
			for item in cx.for_comp_children(n) {
				if item.role == .clause_source || item.role == .clause_expr {
					check_type_guards_node(item.node, env)!
				}
			}
		}
		cx.ProgramLiteral {
			for c in n.items() {
				check_type_guards_node(c, env)!
			}
		}
		else {}
	}
}

// ── `--strict` — exhaustiveness as a LOAD-TIME refusal (P3) ──────────────────

// enforce_strict_exhaustiveness runs the Ring-0 exhaustiveness checker
// (CX-L009) over the module and converts its findings into a load-time
// refusal when `--strict` is on.
//
// RULED: EN-1 P3 — "Default severity: lint finding … under `--strict`
// the same finding is a load-time refusal." SAME check, same message,
// same Ring-0 code path: strict changes only what a finding COSTS, never
// what counts as one. Running a second, subtly different checker for the
// strict lane is precisely the two-producers pattern this campaign spent
// its refusals avoiding.
//
// P17's info-level "unresolvable" degrade stays advisory even under
// strict: an unreachable schema is a fact about the environment, not a
// defect in the program, and refusing to RUN because a linter could not
// reach a file would make `--strict` unusable offline. The run-time
// counterpart of that same condition is already a hard refusal — P1
// resolves `[of]` at load, so an unresolvable type never reaches
// dispatch.
pub fn enforce_strict_exhaustiveness(src string, mut env MatchEnv) ! {
	if !is_strict_mode() {
		return
	}
	mut schemas := []cx.LintSchema{}
	for e in env.state.schema_scope {
		schemas << cx.LintSchema{ origin: e.origin, text: e.text }
	}
	if schemas.len == 0 {
		return
	}
	findings := strict_exhaustiveness_lint(src, schemas) or { return }
	for f in findings {
		if f.severity == .info {
			continue
		}
		return EvalError{
			code:    'cx-err:CXER0100'
			message: '--strict: ${f.message} (${f.check}, code.md §8.2)'
		}
	}
}

// ensure_module_loaded runs the module-load pass exactly once per
// program state: install the schema scope (P1/P15), resolve every
// `[:TypeName …]` guard (D1), and apply `--strict` exhaustiveness (P3).
//
// Called from `code.eval` so that EVERY evaluation entry — the CLI, the
// C ABI, the bindings, the in-process fixture runner — gets identical
// module semantics. See the note at that call site.
pub fn ensure_module_loaded(body cx.ProgramNode, mut env MatchEnv) ! {
	if env.state.schema_scope_installed {
		return
	}
	env.state.schema_scope_installed = true
	mut forms := [body]
	if body is cx.ProgramLiteral {
		if body.kind == .block {
			forms = body.items().clone()
		}
	}
	install_module_schema_scope(forms, mut env)!
	check_type_guards_resolve(forms, env)!
	// cx-core-code#262: a [select …]/[rename …] over a record whose fields the program text fixes
	// is refused before any form runs (projection_check.v). The program entries (eval_code_parsed,
	// the streaming entry) check too, since a state already loaded skips this; the in-process
	// fixture runner, the C ABI and the bindings come through `code.eval` with a fresh state, so
	// this is their check (box-p-p2pj262b: three program-262 refusals read 'ran' under the runner).
	projection_check(body) or {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: err.msg()
		}
	}
}
