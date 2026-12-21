module xap

import cx
import code { el_attr_str }

// xap_ck3_projection.v — ONE road to a verb from both faces (RULED: CK-3,
// ledger/rulings_2026_09_06_connector_is_a_feature_728.md; built by the
// XAP-1 wave under the owner's Letter 19 = (a), RULED: XAP-1a).
//
// A feature package loaded as a MODULE projects ONE command def per grammar
// verb. The projection is defined HERE, once, and both faces load it:
//
//   - the program face — `[?lib 'pkg:<name>@<version>']`, the module loader's
//     `pkg:` arm (xap_pkg_module_source), which is how `cx flow serve`'s
//     `[env …]` loads a feature package; and
//   - the deployment host — xap_host's step 4 loads every pinned feature's
//     §1.2 contract module through this same function, so `<feature>:<verb>`
//     is registered beside `<feature>:apply` and the runner the host embeds
//     resolves a flow step's act through ρ over the composed grammar to the
//     SAME def (X1).
//
// For each `[verb name=v …]` whose `[intent [do :v [p1] [p2]…]]` names its
// parameters (N-COMPOSE-7) the projection defines
//
//   [?def v scope=public impure [effects <apply's>] [requires <apply's>]? [idempotent]? [compensates c]?
//        ($p1=<err> $p2=<err> …)
//     [$apply '<feature>/v' [do '<feature>/v' [p1 $p1] [p2 $p2]…] $store]]
//
// — the parameter list is the `[intent]` list VERBATIM (RULED: HOST-1): no
// parameter name is reserved, and a verb's `[intent]` may name a parameter
// `store` like any other field. `[effects]` is the `apply` def's own
// declaration (so the projection neither widens nor hides what the code
// does); `[requires …]` is `apply`'s own declaration too, carried the same
// way (RULED: SEED-1 — the authority `apply` requires is the verb's, and the
// flow PEP decides it on both faces); `[idempotent]` / `[compensates …]` are
// the verb's own declarations
// (`feature.cxs` `[verb idempotent= compensates=]`); and the body is the very
// `<feature>:apply` call the host makes after its PEP admits the verb
// (`xap_host_intent`). Each verb's `effect=` rides beside the defs in one
// private constant, never as a def clause (RULED: PIVOT-2; `xap_ck3_effects`
// below).
//
// THE STORE SLOT. `$store` is the environment's store binding (RULED: CK-3,
// HOST-1): the deployment context `[host tenant= [store …] [journal …]]` on
// the host, and the `[store url=]` row on `cx flow serve`. It is bound in
// the def's environment BY THE LOADER — not a parameter, reached the way a
// connector reaches `$host` — so a body reference to `$store` resolves
// against its module's defining scope rather than against a declared
// argument: `coord_flow_perform` (coordination.v) is the one caller of a
// projected def and it is the one that binds the slot, from the run's
// `opts.store`, into that def's `defining_scope.bindings` before invoking it
// — exactly as it hands `opts.authz` to the PEP — a live handle is not a
// journaled value, so the CALLER hands it in and the record never carries
// it. A projected def is recognised by the private `cx--projected` constant
// its module carries, never by a parameter's spelling — and never by the
// presence of a `store` parameter, since an intent may legitimately declare
// one of its own.
//
// What is NOT projected, and why each is not a refusal: a package with no
// `[feature …]` spec layer or no `[verbs]` is not a feature (a library
// package, gtin); a contract module with no `apply` def has nothing for a
// projected verb to call, so it projects nothing and its verbs stay
// unresolvable on the program face — the flow's X4 refusal names them.
//
// What IS a refusal: a verb the module already defines (two defs of one
// name) — a defect of the PACKAGE, named here with the verb. An intent
// parameter spelled `store` is no longer one (RULED: HOST-1): the slot lives
// in the environment, not the parameter list, so there is nothing left for
// such a field to shadow.

const xap_ck3_marker = 'cx--projected'

// THE VERBS' EFFECTS (RULED: PIVOT-2, Letter 57 = (b)). A verb's `effect=`
// (`feature.cxs` `[verb effect=]`, required: observe | act | arrange) is the
// feature's ONE declaration of what the verb does to the world (CK-2), and
// flow's §4.7 reads it off the resolver row: an `effect=observe` act owes no
// compensator before the pivot. No def clause carries it — a clause would be
// a new code-ring word a hand-written def could claim falsely (Letter 57 (a),
// rejected) — so the projection records every verb's declared `effect=` in
// the module it generates, as ONE private constant beside the marker:
//
//   [?const cx--effects [effects [verb name='v' effect='observe'] …]]
//
// and both faces copy it from there onto the verb's resolver row: `cx flow
// validate`/`run`/`serve` when the module came through a `pkg:` import
// (the front door's `flow_cli_module_acts`), the host in
// `xap_flow_resolver_rows` (xap_ck3_verb_effect below). A module the
// projection did not generate carries neither constant, so a hand-written
// def's row carries no `effect=` — a write, the safe default.
const xap_ck3_effects = 'cx--effects'

// xap_ck3_intent_params answers a verb's parameter list — the field element
// names of its `[intent [do :v [p1] [p2]…]]`, in order.
fn xap_ck3_intent_params(verb cx.Element) []string {
	mut out := []string{}
	for it in verb.items {
		if !it.is_element() || it.element().name != 'intent' {
			continue
		}
		for d in it.element().items {
			if !d.is_element() || d.element().name != 'do' {
				continue
			}
			for f in d.element().items {
				if f.is_element() {
					out << f.element().name
				}
			}
		}
	}
	return out
}

// xap_ck3_effects renders the `apply` def's declared `[effects …]` clause
// verbatim in item form, or '' when the module carries no `apply` def.
fn xap_ck3_apply_effects(src string) ?string {
	spans := code.module_loader_scan_spans(src) or { return none }
	for sp in spans {
		if sp.kind != .def {
			continue
		}
		d := cx.parse_def(sp.text) or { continue }
		if d.name != 'apply' {
			continue
		}
		mut items := []string{}
		for e in d.effects {
			mut item := '[${e.cap}'
			for s in e.scopes {
				item += " '${s.replace("'", "\\'")}'"
			}
			items << item + ']'
		}
		return '[effects${if items.len > 0 { ' ' + items.join(' ') } else { '' }}]'
	}
	return none
}

// xap_ck3_apply_requires renders the `apply` def's declared `[requires …]`
// clause verbatim, or '' when `apply` declares none (RULED: SEED-1). It rides
// every projected verb the way `apply`'s `[effects]` does — the projected def's
// body IS the `apply` call, so the authority `apply` requires is the verb's —
// and the flow PEP (coordination.v, `coord_flow_admit`) then decides it against
// the run's recorded basis on the deployment host exactly as under `cx flow
// serve`. Before SEED-1 the clause was dropped here and a `[requires]` feature
// verb ran undecided on both faces.
fn xap_ck3_apply_requires(src string) string {
	spans := code.module_loader_scan_spans(src) or { return '' }
	for sp in spans {
		if sp.kind != .def {
			continue
		}
		d := cx.parse_def(sp.text) or { continue }
		if d.name != 'apply' {
			continue
		}
		if d.requires.len == 0 {
			return ''
		}
		return '[requires ${d.requires.join(' ')}]'
	}
	return ''
}

// xap_ck3_defined_names answers every def and const name the module source
// declares — a projected def may shadow none of them.
fn xap_ck3_defined_names(src string) map[string]bool {
	mut out := map[string]bool{}
	spans := code.module_loader_scan_spans(src) or { return out }
	for sp in spans {
		if sp.kind == .def {
			if d := cx.parse_def(sp.text) {
				out[d.name] = true
			}
		} else if sp.kind == .const_ {
			if c := cx.parse_const(sp.text) {
				out[c.name] = true
			}
		}
	}
	return out
}

// xap_ck3_param renders one parameter of a projected def. Every parameter is
// NAMED (`$p=<default>`) because an act is invoked BY LABEL — the field names
// of its `[do …]` are the labels (`flow-perform`, RULED: 1265-PB-1), and a
// label binds only a named parameter. The default is an `[err …]` naming the
// missing field: a required intent field stays required, and its absence is
// a loud value in the step's record, never a silent hole.
//
// The parameter list is the verb's `[intent]` list VERBATIM (RULED: HOST-1):
// no parameter name is reserved, and a verb may name a parameter `store`
// like any other intent field — the projection no longer appends a trailing
// store slot of its own, so there is nothing left for such a name to shadow.
fn xap_ck3_param(q string, p string) string {
	return "\$${p}=[err code='cx-err:CXER4965' message='E_COORD_ARG_INVALID: the projected verb `${q}` was invoked without the intent field `${p}`']"
}

// xap_ck3_project answers the module source a feature package loads as — its
// §1.2 contract module followed by the projected command defs and the marker
// constant — or the source unchanged when there is nothing to project.
fn xap_ck3_project(spec cx.Element, fname string, src string) !string {
	verbs_el := xap_gc_child(spec, 'verbs') or { return src }
	verbs := xap_gc_children(verbs_el, 'verb')
	if verbs.len == 0 {
		return src
	}
	effects := xap_ck3_apply_effects(src) or { return src }
	requires := xap_ck3_apply_requires(src)
	taken := xap_ck3_defined_names(src)
	if xap_ck3_marker in taken {
		return error('the contract module of `${fname}` declares `${xap_ck3_marker}`, the name the command-def projection reserves for its own marker (RULED: CK-3)')
	}
	if xap_ck3_effects in taken {
		return error('the contract module of `${fname}` declares `${xap_ck3_effects}`, the name the command-def projection reserves for its verbs\' effects (RULED: PIVOT-2)')
	}
	mut b := []string{}
	b << src.trim_right('\n')
	b << ''
	b << '[; ── the command-def projection (RULED: CK-3; distribution spec §1.2): one def per grammar verb, generated by the loader, never authored ── ]'
	b << "[?const ${xap_ck3_marker} '${fname}']"
	mut rows := []string{}
	for v in verbs {
		vn := el_attr_str(v, 'name')
		eff := el_attr_str(v, 'effect')
		if vn == '' || eff == '' {
			continue
		}
		rows << "[verb name='${vn}' effect='${eff}']"
	}
	if rows.len > 0 {
		b << '[?const ${xap_ck3_effects} [effects ${rows.join(' ')}]]'
	}
	for v in verbs {
		name := el_attr_str(v, 'name')
		if name == '' {
			continue
		}
		if name in taken {
			return error('the feature `${fname}` declares the verb `${name}` and its contract module already defines `${name}` — the command-def projection defines ONE def per grammar verb, so the two would be two defs of one name (RULED: CK-3)')
		}
		params := xap_ck3_intent_params(v)
		mut clauses := effects
		if requires != '' {
			clauses += ' ' + requires
		}
		if el_attr_str(v, 'idempotent') == 'true' {
			clauses += ' [idempotent]'
		}
		comp := el_attr_str(v, 'compensates')
		if comp != '' {
			// `compensates=` names a SIBLING verb (PW-1); the def pairing
			// names that verb's projected def in this same module.
			bare := if comp.contains('/') { comp.all_after_last('/') } else { comp }
			clauses += ' [compensates ${bare}]'
		}
		q := '${fname}/${name}'
		mut plist := []string{}
		mut fields := []string{}
		for p in params {
			plist << xap_ck3_param(q, p)
			fields << '[${p} \$${p}]'
		}
		// `$store` is NOT a parameter of this def (RULED: HOST-1): it is
		// bound in the def's environment by the loader — the deployment
		// context on the host, the `[store url=]` row under `cx flow serve`
		// — reached the way a connector reaches `$host`, never listed in
		// `cx tools export`'s parameter list and never shadowable by an
		// intent field.
		b << "[?def ${name} scope=public impure ${clauses} (${plist.join(' ')})"
		b << "  [\$apply '${q}' [do '${q}'${if fields.len > 0 { ' ' + fields.join(' ') } else { '' }}] \$store]]"
	}
	return b.join('\n') + '\n'
}

// xap_ck3_is_projection — is this command value one the projection defined?
// Its defining scope carries the marker constant; nothing else does.
fn xap_ck3_is_projection(cl code.Closure) bool {
	if cl.defining_scope == unsafe { nil } {
		return false
	}
	return xap_ck3_marker in cl.defining_scope.bindings
}

// xap_ck3_verb_effect answers the `effect=` the feature declares for `verb`,
// read from the projected module's `cx--effects` constant in the command
// value's defining scope (RULED: PIVOT-2), or '' when the value is not a
// projection or the verb declared none — an absent `effect=` on the row, which
// flow reads as an act.
fn xap_ck3_verb_effect(cl code.Closure, verb string) string {
	if !xap_ck3_is_projection(cl) {
		return ''
	}
	n := cl.defining_scope.bindings[xap_ck3_effects] or { return '' }
	if !n.is_element() {
		return ''
	}
	for it in n.element().items {
		if !it.is_element() {
			continue
		}
		row := *it.element()
		if row.name == 'verb' && el_attr_str(row, 'name') == verb {
			return el_attr_str(row, 'effect')
		}
	}
	return ''
}
