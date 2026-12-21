module xap

import cx
import code { el_attr_str, map_get_node, mk_attr }

// xap_schema_as_data.v — the schema-as-data FEATURE KIND
// (spec/03-approved/xap/xap_schema_as_data.md; #1497, RULED: SD-1).
//
// A feature declaring `kind=schema-as-data` names ONE subject noun
// `tenant-fields=true`. Compose EXPANDS the declaration (§2.3) into ordinary
// members of the composed grammar — the schema noun `<subject>-field`, its four
// named types, the four verbs that write it (declare / widen / view / retire)
// and its three rules — so nothing is special-cased at run time except the one
// widening §3.2 names: a subject write may carry a field the noun does not
// declare when the tenant schema holds a record of that name, validated
// against that record's type. The schema plane is data on an ordinary stream;
// no part of it is a compose input, so the grammar hash never moves (§3.8).

const xap_sad_kind = 'schema-as-data'

// §3.3 — the closed grammar scalar set minus `ref` and `geo-point`.
const xap_sad_types = ['text', 'prose', 'int', 'decimal', 'bool', 'instant', 'interval']

// §5 — the field-count ceiling (retired fields counted); a deployment may
// tighten it with the run option `bounds: {max-tenant-fields: N}`.
const xap_sad_max_fields = 512

// xap_sad_subjects names the nouns of one [feature …] element carrying
// `tenant-fields=true`, in document order.
fn xap_sad_subjects(e cx.Element) []cx.Element {
	mut out := []cx.Element{}
	ns := xap_gc_child(e, 'nouns') or { return out }
	for ne in xap_gc_children(ns, 'noun') {
		if el_attr_str(ne, 'tenant-fields') == 'true' {
			out << ne
		}
	}
	return out
}

// xap_sad_parse_items parses generated source into its top-level elements.
fn xap_sad_parse_items(src string) []cx.Node {
	doc := cx.parse(src) or { return []cx.Node{} }
	return doc.elements
}

// xap_sad_with_children answers `e` with `extra` appended to its child named
// `name` (created, at the end, when absent).
fn xap_sad_with_children(e cx.Element, name string, extra []cx.Node) cx.Element {
	mut out := cx.Element{
		...e
		items: []cx.Node{}
	}
	mut done := false
	for it in e.items {
		if !done && it.is_element() && it.element().name == name {
			mut ch := *it.element()
			mut items := ch.items.clone()
			items << extra
			out.items << cx.mk_element(cx.Element{
				...ch
				items: items
			})
			done = true
			continue
		}
		out.items << it
	}
	if !done {
		out.items << cx.mk_element(cx.Element{
			name:  name
			items: extra
		})
	}
	return out
}

// xap_sad_expand is §2.3: the declaration a `kind=schema-as-data` feature makes,
// expanded into the members compose synthesizes. A feature of any other kind,
// or one whose declaration is malformed (zero or two subjects, a derived
// subject — the gate reports those, §4), is answered unchanged.
fn xap_sad_expand(n cx.Node) cx.Node {
	if !n.is_element() || n.element().name != 'feature' {
		return n
	}
	e := *n.element()
	if el_attr_str(e, 'kind') != xap_sad_kind {
		return n
	}
	subs := xap_sad_subjects(e)
	if subs.len != 1 || el_attr_str(subs[0], 'derived') == 'true' {
		return n
	}
	s := el_attr_str(subs[0], 'name')
	if s == '' {
		return n
	}
	sf := '${s}-field'
	// the reserved set (§3.2): the feature's own local verb names — the four
	// synthesized among them — and the subject's compose-time field names
	mut reserved := []string{}
	if vs := xap_gc_child(e, 'verbs') {
		for ve in xap_gc_children(vs, 'verb') {
			vn := el_attr_str(ve, 'name')
			if vn != '' && vn !in reserved {
				reserved << vn
			}
		}
	}
	for verb in ['declare', 'widen', 'view', 'retire'] {
		vn := '${verb}-${sf}'
		if vn !in reserved {
			reserved << vn
		}
	}
	for fe in xap_gc_children(subs[0], 'field') {
		fname := el_attr_str(fe, 'name')
		if fname != '' && fname !in reserved {
			reserved << fname
		}
	}
	reserved.sort()
	reserved_lit := reserved.map("'${it}'").join(', ')
	noun_src := '[noun name=${sf} identity=name known-by=label
  [field name=name type=${sf}-name] [field name=type type=${sf}-type] [field name=label type=${sf}-label]
  [field name=ordinal type=int] [field name=sortable type=bool] [field name=facetable type=bool]
  [field name=groupable type=bool] [field name=hidden type=bool] [field name=group-dir type=${sf}-dir]
  [field name=retired type=bool]]'
	types_src := "[type '${sf}-name::text' [len 1 64] [pattern '^[a-z][a-z0-9-]*\$']]
[type '${sf}-label::text' [len 1 128]]
[type '${sf}-type::atom' [enum :text :prose :int :decimal :bool :instant :interval]]
[type '${sf}-dir::atom' [enum :asc :desc]]"
	verbs_src := "[verb name=declare-${sf} effect=arrange scope=shared consequence=reversible
  [intent [do :declare-${sf} [name] [type] [label] [ordinal]]] [writes ${sf}]]
[verb name=widen-${sf} effect=arrange scope=shared consequence=reversible
  [intent [do :widen-${sf} [name] [type]]] [writes ${sf}]
  [transition field=type from='int' to=decimal]
  [transition field=type from='int decimal bool instant interval prose' to=text]
  [transition field=type from='text' to=prose]]
[verb name=view-${sf} effect=arrange scope=shared consequence=reversible
  [intent [do :view-${sf} [name] [sortable] [facetable] [groupable] [hidden] [group-dir]]] [writes ${sf}]]
[verb name=retire-${sf} effect=arrange scope=shared consequence=reversible
  [intent [do :retire-${sf} [name]]] [writes ${sf}]]"
	// The three rules (§2.3), each a [check] over §4.9b's environment. The
	// reserved set is written in literally; the count rule's ceiling is the
	// rule's own `bound=`/`ceiling=` (§5), which a deployment may tighten.
	// The view rule reads $row only when the intent sets a view role, so a
	// declaration (a new identity, no $row) is never asked about one.
	reserved_check := "[= [\$count [?for [in \$r (${reserved_lit})] [where [= \$r [\$string \$intent/name]]] [yield \$r]]] 0]"
	count_check := '[<= [\$count [\$distinct (*[?for [in \$r \$slice] [yield [\$string \$r/name]]], [\$string \$intent/name])]] \$bound]'
	mut merged := map[string]string{}
	for role in ['facetable', 'groupable', 'hidden', 'group-dir'] {
		merged[role] = "[?if [\$exists \$intent/${role}] [then [\$string \$intent/${role}]] [else [\$string \$row/${role}]]]"
	}
	view_check := "[?if [not [or [\$exists \$intent/sortable] [\$exists \$intent/facetable] [\$exists \$intent/groupable] [\$exists \$intent/hidden] [\$exists \$intent/group-dir]]] [then true] [else [?let [= \$g [= ${merged['groupable']} 'true']] [= \$fc [= ${merged['facetable']} 'true']] [= \$h [= ${merged['hidden']} 'true']] [= \$d ${merged['group-dir']}] [and [or \$g [= \$d '']] [not [and \$h [or \$fc \$g]]]]]]]"
	rules_src := "[rule name=${sf}-name-reserved kind=validity nouns=${sf} scope=row
  [statement 'A tenant field is never named for one of this feature\\'s verbs or for a field the feature declares.']
  [check \"${reserved_check.replace('"', '\\"')}\"]]
[rule name=${sf}-count-bound kind=validity nouns=${sf} scope=fold bound=max-tenant-fields ceiling=${xap_sad_max_fields}
  [statement 'A subject noun carries at most the field-count ceiling of tenant fields, retired ones counted.']
  [check \"${count_check.replace('"', '\\"')}\"]]
[rule name=${sf}-view-coherent kind=validity nouns=${sf} scope=row
  [statement 'A group direction is set only on a groupable field, and a hidden field is neither facetable nor groupable.']
  [check \"${view_check.replace('"', '\\"')}\"]]"
	mut out := e
	if _ := xap_gc_child(out, 'nouns') {
	} else {
		return n
	}
	out = xap_sad_with_children(out, 'nouns', xap_sad_parse_items(noun_src))
	out = xap_sad_with_children(out, 'types', xap_sad_parse_items(types_src))
	out = xap_sad_with_children(out, 'verbs', xap_sad_parse_items(verbs_src))
	out = xap_sad_with_children(out, 'rules', xap_sad_parse_items(rules_src))
	return cx.mk_element(out)
}

// xap_sad_conflicts is §4's compose gate for the kind: a declaration it
// refuses is a W1-class feature-validity conflict, reported with every other
// conflict (never first-failure) and raised by compose as CXER4870.
fn xap_sad_conflicts(feats []XapGFeature) []XapGConflict {
	mut confs := []XapGConflict{}
	for f in feats {
		if f.kind != xap_sad_kind {
			continue
		}
		e := if f.doc.is_element() { *f.doc.element() } else { continue }
		subs := xap_sad_subjects(e)
		if subs.len != 1 {
			confs << XapGConflict{
				code:   ':w1'
				at:     f.name
				detail: 'feature "${f.name}" declares kind=schema-as-data with ${subs.len} subject nouns (tenant-fields=true) — the kind names exactly one: zero is a kind declared and not used, two is two features (xap_schema_as_data.md §2.2)'
			}
			continue
		}
		if el_attr_str(subs[0], 'derived') == 'true' {
			confs << XapGConflict{
				code:   ':w1'
				at:     '${f.name}/${el_attr_str(subs[0], 'name')}'
				detail: 'the subject noun of a kind=schema-as-data feature is derived=true — a tenant field on a derived noun is a field with no producer (xap_schema_as_data.md §2.2, W7)'
			}
		}
		if f.uses.len > 0 {
			confs << XapGConflict{
				code:   ':w1'
				at:     f.name
				detail: 'feature "${f.name}" declares kind=schema-as-data and [uses] — a composite\'s nouns are derived from the features it joins, so the kind does not compose with one (xap_schema_as_data.md §2.2)'
			}
		}
	}
	return confs
}

// ── run time: the subject write (§3.2 "The data write") ─────────────────────

// xap_sad_is_subject reports whether a qualified noun of the attached grammar
// is a schema-as-data subject.
fn xap_sad_is_subject(g cx.Element, qnoun string) bool {
	ne := xap_gc_doc_noun(g, qnoun) or { return false }
	return el_attr_str(ne, 'tenant-fields') == 'true'
}

// xap_sad_tenant_fields folds the subject's tenant schema — the schema noun's
// current slice — into name → type (the latest `type` per name; retired fields
// stay declared: retirement is presentation, never erasure, §3.6).
fn xap_sad_tenant_fields(rt &XapRuntime, qnoun string) map[string]string {
	mut out := map[string]string{}
	sq := '${qnoun}-field'
	if _ := xap_gc_doc_noun(rt.grammar, sq) {
	} else {
		return out
	}
	declare := '${qnoun.all_before_last('/')}/declare-${qnoun.all_after_last('/')}-field'
	bind := xap_noun_bind(rt, declare, sq)
	for rec in xap_slice_view(rt, bind) {
		if !rec.is_map_node() {
			continue
		}
		nm := map_get_node(rec, 'name') or { continue }
		name := xap_arg_name(nm)
		if name == '' {
			continue
		}
		// A record with no `type` declares nothing (cx-platform-xap#17): only
		// `declare` writes a new record, and it carries its type (§2.3, §3.3:
		// a tenant field is a scalar of one of §2.3's types) — a typeless
		// record admitted any value, an element included, and let a later
		// typed declaration retype committed values unseen.
		if tv := map_get_node(rec, 'type') {
			t := xap_state_key(xap_arg_name(tv))
			if t != '' {
				out[name] = t
			}
		}
	}
	return out
}

// xap_sad_record_refusal keeps §2.3's table whole (cx-platform-xap#17): only
// `declare-<subject>-field` writes a NEW schema record, and it carries its
// `type` — a declaration without one is CXER4867 on `type`; `widen`, `view`
// and `retire` write "the record's" type, roles or retired flag, so each
// names a field the tenant schema already holds, typed — a name no record
// holds is CXER4869, as the subject write's own lookup answers (§3.2).
fn xap_sad_record_refusal(rt &XapRuntime, vname string, intent cx.Node) ?cx.Node {
	feature := vname.all_before('/')
	local := vname.all_after('/')
	if !local.ends_with('-field') {
		return none
	}
	mut verb := ''
	for v in ['declare', 'widen', 'view', 'retire'] {
		if local.starts_with('${v}-') {
			verb = v
			break
		}
	}
	if verb == '' {
		return none
	}
	subj := '${feature}/${local['${verb}-'.len..local.len - '-field'.len]}'
	if !xap_sad_is_subject(rt.grammar, subj) {
		return none
	}
	nm := xap_intent_field(intent, 'name') or { return none }
	name := xap_arg_name(nm)
	if verb == 'declare' {
		tv := xap_intent_field(intent, 'type') or {
			return xap_gc_err(xap_err_field_type, 'E_XAP_FIELD_TYPE: declaring "${name}" on "${subj}" carries no type — a declaration writes a new schema record, and a tenant field is a scalar of one of the declared types (xap_schema_as_data.md §2.3, §3.3)',
				[mk_attr('verb', vname), mk_attr('field', 'type')], [])
		}
		if xap_state_key(xap_arg_name(tv)) == '' {
			return xap_gc_err(xap_err_field_type, 'E_XAP_FIELD_TYPE: declaring "${name}" on "${subj}" carries an empty type — a tenant field is a scalar of one of the declared types (xap_schema_as_data.md §2.3, §3.3)',
				[mk_attr('verb', vname), mk_attr('field', 'type')], [])
		}
		return none
	}
	held := xap_sad_tenant_fields(rt, subj)
	if name !in held {
		return xap_gc_err(xap_err_param_undeclared, 'E_XAP_PARAM_UNDECLARED: "${name}" is not a tenant field of "${subj}" — ${verb} writes the record a declaration made, and no declaration made one (xap_schema_as_data.md §2.3)',
			[mk_attr('verb', vname), mk_attr('field', name)], [])
	}
	return none
}

// xap_sad_bound answers the count rule's bound for this runtime: the rule's
// declared ceiling, lowered — never raised — by the run option
// `bounds: {<bound>: N}` (connector.md §4.6's rule, §5).
fn xap_sad_bound(rt &XapRuntime, re cx.Element) i64 {
	ceiling := el_attr_str(re, 'ceiling').i64()
	key := el_attr_str(re, 'bound')
	if key == '' {
		return ceiling
	}
	if tight := rt.sad_bounds[key] {
		if tight >= 0 && tight < ceiling {
			return tight
		}
	}
	return ceiling
}

// xap_sad_subject_written answers the qualified schema-as-data subject a verb
// writes, or '' when it writes none.
fn xap_sad_subject_written(g cx.Element, vname string) string {
	for qn in xap_gc_verb_writes(g, vname) {
		if xap_sad_is_subject(g, qn) {
			return qn
		}
	}
	return ''
}

// xap_transitions_for_act selects, among a verb's declared [transition] rows,
// the ones that apply to this act (§4.11). A field with ONE row behaves as it
// always has — the runtime writes `to`. A field with SEVERAL rows declares a
// choice of target, and the act's carried value picks the row whose `to` it
// is: a widening relation (#1497, xap_schema_as_data.md §3.3) is several
// declared transitions on one field. A carried value no row targets is the
// CXER4868 refusal naming the declared targets.
fn xap_transitions_for_act(vname string, trs []cx.Element, intent cx.Node) ([]cx.Element, ?cx.Node) {
	mut by_field := map[string][]cx.Element{}
	mut order := []string{}
	for te in trs {
		f := el_attr_str(te, 'field')
		if f !in by_field {
			order << f
		}
		mut cur := by_field[f] or { []cx.Element{} }
		cur << te
		by_field[f] = cur
	}
	mut out := []cx.Element{}
	for f in order {
		rows := by_field[f] or { continue }
		if rows.len == 1 {
			out << rows[0]
			continue
		}
		carried := xap_intent_field(intent, f) or {
			out << rows
			continue
		}
		want := xap_state_key(xap_arg_name(carried))
		mut hit := false
		mut tos := []string{}
		for te in rows {
			to := el_attr_str(te, 'to')
			tos << to
			if xap_state_key(to) == want {
				out << te
				hit = true
			}
		}
		if !hit {
			return out, xap_gc_err(xap_err_transition, 'E_XAP_TRANSITION: verb "${vname}" declares "${f}" may move to ${tos.join(' | ')}, and the intent asks for "${xap_arg_name(carried)}" — a target no transition declares is refused (§4.11)',
				[mk_attr('verb', vname), mk_attr('field', f),
				mk_attr('actual', xap_arg_name(carried)), mk_attr('allowed', tos.join(' '))],
				[])
		}
	}
	return out, none
}

// xap_sad_stamp is the runtime's write onto a committed schema edit (§3.6):
// `retire` sets the record's `retired`, and a (re-)declaration clears it — a
// re-declared retired name is the same record (`name` is the identity), not a
// second one. Both are the runtime's writes, as §4.11's `to` is: neither verb's
// parameter list names `retired`, so a caller can never send it.
fn xap_sad_stamp(g cx.Element, vname string, intent cx.Node) cx.Node {
	if !intent.is_element() {
		return intent
	}
	feature := vname.all_before('/')
	local := vname.all_after('/')
	mut val := false
	mut stem := ''
	if local.starts_with('retire-') && local.ends_with('-field') {
		val = true
		stem = local['retire-'.len..local.len - '-field'.len]
	} else if local.starts_with('declare-') && local.ends_with('-field') {
		stem = local['declare-'.len..local.len - '-field'.len]
	} else {
		return intent
	}
	if stem == '' || !xap_sad_is_subject(g, '${feature}/${stem}') {
		return intent
	}
	e := intent.element()
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() && it.element().name == 'retired' {
			continue
		}
		items << it
	}
	items << cx.mk_element(cx.Element{
		name:  'retired'
		items: [cx.mk_bool(val)]
	})
	return cx.mk_element(cx.Element{
		...e
		items: items
	})
}

// xap_sad_redeclare_refusal keeps §3.3 whole: a declaration of a name the
// tenant schema already holds (a retired field re-declared, or a repeat) is
// the same record, so it may not change the field's type — a retype is a
// declared transition and only `widen` declares any. Class 3 (CXER4868),
// beside the transitions it protects.
fn xap_sad_redeclare_refusal(rt &XapRuntime, vname string, intent cx.Node) ?cx.Node {
	feature := vname.all_before('/')
	local := vname.all_after('/')
	if !local.starts_with('declare-') || !local.ends_with('-field') {
		return none
	}
	subj := '${feature}/${local['declare-'.len..local.len - '-field'.len]}'
	if !xap_sad_is_subject(rt.grammar, subj) {
		return none
	}
	nm := xap_intent_field(intent, 'name') or { return none }
	tv := xap_intent_field(intent, 'type') or { return none }
	held := xap_sad_tenant_fields(rt, subj)
	cur := held[xap_arg_name(nm)] or { return none }
	want := xap_state_key(xap_arg_name(tv))
	if cur == '' || cur == want {
		return none
	}
	return xap_gc_err(xap_err_transition, 'E_XAP_TRANSITION: "${xap_arg_name(nm)}" is a tenant field of "${subj}" typed ${cur}; a declaration may not retype it to ${want} — a retype is a declared transition, and only widen declares any (xap_schema_as_data.md §3.3)',
		[mk_attr('verb', vname), mk_attr('field', 'type'), mk_attr('actual', cur),
		mk_attr('allowed', cur)], [])
}
