module code

import cx
import math

// stdlib_jsonschema.v — JSON Schema 2020-12 validation (the MCP-tool-schema
// subset), the V backing for `cx-stdlib/jsonschema`. cx-private #6 S1/S7;
// spec/03-approved/stdlib/README.md D3 (frozen `std` substrate — the MCP
// shim that consumes this lives in `x/`).
//
// MCP tool input schemas ARE JSON Schema, so this lets CX consume them without
// reinventing. The schema + the value are ordinary CX values (a JSON object is a
// map value, parsed by `[$json:parse]`); validation is a pure recursive walk
// returning the same [ok] / [invalid [violation …]] outcome shape as
// cx-stdlib/validate (failure is the inspectable [invalid …] value, NOT a
// propagating [err]). Reuses validate's leaf helpers (val_node_kind / val_node_f64
// / val_scalar_text) and the RE2 engine (cx.re2_partial_match — `pattern` is an
// unanchored search per §6.3.3) — same `code` module.
//
// Supported keywords: type, enum, const, required, properties, items,
// minimum, maximum, minLength, maxLength, pattern, minItems, maxItems,
// propertyNames (#1164 — it is what `cx schema export` emits for a
// `[map K V]` key closure, so ignoring it meant CX could not check the key
// closure CX wrote), and (cx-core-code#88 — a contract that said
// `exclusiveMinimum: 0` was silently weakened) exclusiveMinimum,
// exclusiveMaximum, multipleOf, minProperties, maxProperties,
// dependentRequired, prefixItems, contains / minContains / maxContains,
// uniqueItems, not, allOf, anyOf, oneOf, if / then / else, and the boolean
// schemas `true` / `false`. jsonschema.md §2.1 names what stays outside the
// set and why; nothing is stubbed — every supported keyword is enforced.

const js_err_arg_invalid = 'cx-err:CXER1610' // E_JSONSCHEMA_ARG_INVALID

fn js_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn js_attr(name string, val string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(val)
	}
}

// js_map_get returns the value bound to `key` in a map, or none. A `{…}`
// literal and `[$json:parse]` of a JSON object both evaluate to the one map
// carrier (`MapNode`), so schemas/values may be authored either way.
fn js_map_get(n cx.Node, key string) ?cx.Node {
	for entry in n.map_entries() {
		if !entry.is_decl() && entry.key_image_is(key) {
			return entry.value
		}
	}
	return none
}

fn js_map_keys(n cx.Node) []string {
	mut out := []string{}
	for entry in n.map_entries() {
		out << entry.key_str()
	}
	return out
}

// js_items returns the member nodes of a sequence/array value, or none if the
// node is not array-shaped.
fn js_items(n cx.Node) ?[]cx.Node {
	if n.is_element() && (n.element_head().name == '__cx_seq__' || n.element_head().name == '__cx_arr__') {
		n_el := n.element()
		return n_el.items
	}
	if n.is_sequence_node() {
		n_seq := n.sequence_node()
		return n_seq.items
	}
	if n.is_array_node() {
		n_arr := n.array_node()
		return n_arr.items
	}
	return none
}

// js_type_matches — does `value`'s JSON type satisfy the declared schema `type`?
// integer ⊂ number; a number with no fractional part also satisfies integer.
fn js_type_matches(declared string, value cx.Node) bool {
	k := val_node_kind(value)
	return match declared {
		'string' {
			k == 'string'
		}
		'boolean' {
			k == 'bool'
		}
		'null' {
			k == 'null'
		}
		'object' {
			k == 'map'
		}
		'array' {
			k == 'sequence' || k == 'array'
		}
		'number' {
			k == 'int' || k == 'float'
		}
		'integer' {
			if k == 'int' {
				true
			} else if k == 'float' {
				f := val_node_f64(value) or { return false }
				f == f64(i64(f)) // integral-valued float counts as integer
			} else {
				false
			}
		}
		else {
			true
		} // unknown declared type → not constrained here
	}
}

// js_scalar_eq — structural equality for enum/const. Scalars compare by kind +
// text; arrays/maps compare by canonical render (covers nested const).
fn js_scalar_eq(a cx.Node, b cx.Node) bool {
	ka := val_node_kind(a)
	kb := val_node_kind(b)
	if ka in ['map', 'sequence', 'array', 'element']
		|| kb in ['map', 'sequence', 'array', 'element'] {
		return render_canonical(a) == render_canonical(b)
	}
	// numbers compare numerically (1 == 1.0); else by kind + text.
	if ka in ['int', 'float'] && kb in ['int', 'float'] {
		fa := val_node_f64(a) or { return false }
		fb := val_node_f64(b) or { return false }
		return fa == fb
	}
	return ka == kb && val_scalar_text(a) == val_scalar_text(b)
}

fn js_violation(keyword string, path string, message string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'violation'
		attrs: [js_attr('keyword', keyword), js_attr('path', path),
			js_attr('message', message)]
	})
}

// JsCtx — what a sub-schema needs from the walk: the root `$ref` resolves
// against, and the count of `$ref` hops taken, so a cycle
// (`{"$defs":{"a":{"$ref":"#/$defs/a"}}}`) ends in a violation, not a hang.
struct JsCtx {
	root  cx.Node
	depth int
}

const js_ref_depth_max = 64

// the keywords whose meaning this validator does not implement: a schema
// naming one is reported (one violation naming it), never read as accepting
// every value — cx-core-code#88. `additionalProperties` is not here: it is a
// ruled posture (jsonschema.md §2.1), not a gap.
const js_unsupported_keywords = ['unevaluatedProperties', 'unevaluatedItems', '\$dynamicRef',
	'\$recursiveRef']

// js_resolve_ref resolves a document-local reference — `#` or a JSON
// pointer `#/…` (RFC 6901: `~1` is `/`, `~0` is `~`) — against the root.
// Anything else (a remote URI, an `$anchor` name) answers none.
fn js_resolve_ref(root cx.Node, ref string) ?cx.Node {
	if ref == '#' {
		return root
	}
	if !ref.starts_with('#/') {
		return none
	}
	mut cur := root
	for raw in ref[2..].split('/') {
		tok := raw.replace('~1', '/').replace('~0', '~')
		if members := js_items(cur) {
			idx := tok.int()
			if idx.str() != tok || idx < 0 || idx >= members.len {
				return none
			}
			cur = members[idx]
		} else {
			cur = js_map_get(cur, tok) or { return none }
		}
	}
	return cur
}

// js_check is the recursive validator: append a violation per failed keyword.
fn js_check(value cx.Node, schema cx.Node, path string, ctx JsCtx, mut viols []cx.Node) {
	// a boolean schema (2020-12 §4.3.2): `true` accepts every value, `false`
	// none — the shape `not: true`, `items: false` and `prefixItems` tails use.
	if val_node_kind(schema) == 'bool' {
		if val_scalar_text(schema) == 'false' {
			viols << js_violation('false', path, 'the false schema accepts no value')
		}
		return
	}
	for k in js_unsupported_keywords {
		if uv := js_map_get(schema, k) {
			// `unevaluated…: true` constrains nothing, so it is no gap
			if val_node_kind(uv) == 'bool' && val_scalar_text(uv) == 'true' {
				continue
			}
			viols << js_violation(k, path, '${k} is not supported: the schema cannot be checked')
		}
	}
	// `$ref` (§8.2.3.1) applies the referenced schema beside the siblings.
	if r := js_map_get(schema, '\$ref') {
		ref := val_scalar_text(r)
		if ctx.depth >= js_ref_depth_max {
			viols << js_violation('\$ref', path,
				'reference ${ref} nests past ${js_ref_depth_max} hops')
		} else if target := js_resolve_ref(ctx.root, ref) {
			js_check(value, target, path, JsCtx{
				root:  ctx.root
				depth: ctx.depth + 1
			}, mut viols)
		} else {
			viols << js_violation('\$ref', path,
				'reference ${ref} does not resolve within the schema (only # and #/ pointers are supported)')
		}
	}
	// `type`
	if t := js_map_get(schema, 'type') {
		declared := val_scalar_text(t)
		if declared != '' && !js_type_matches(declared, value) {
			got := val_node_kind(value)
			viols << js_violation('type', path, 'expected ${declared}, got ${got}')
			return
		}
	}
	// `const`
	if c := js_map_get(schema, 'const') {
		if !js_scalar_eq(value, c) {
			viols << js_violation('const', path, 'value does not equal const')
		}
	}
	// `enum`
	if e := js_map_get(schema, 'enum') {
		if members := js_items(e) {
			mut ok := false
			for m in members {
				if js_scalar_eq(value, m) {
					ok = true
					break
				}
			}
			if !ok {
				viols << js_violation('enum', path, 'value not in enum')
			}
		}
	}
	// in-place applicators (2020-12 §10.2): each sub-schema reads the same
	// value at the same path. allOf and then/else report the sub-schema's own
	// violations (the keyword that failed is the actionable one); not, anyOf
	// and oneOf report themselves, since no single sub-violation explains them.
	if ns := js_map_get(schema, 'not') {
		if js_valid(value, ns, path, ctx) {
			viols << js_violation('not', path, 'value matches the not schema')
		}
	}
	if all := js_map_get(schema, 'allOf') {
		if subs := js_items(all) {
			for sub in subs {
				js_check(value, sub, path, ctx, mut viols)
			}
		}
	}
	if anys := js_map_get(schema, 'anyOf') {
		if subs := js_items(anys) {
			mut any_ok := false
			for sub in subs {
				if js_valid(value, sub, path, ctx) {
					any_ok = true
					break
				}
			}
			if !any_ok {
				viols << js_violation('anyOf', path, 'value matches no anyOf schema')
			}
		}
	}
	if ones := js_map_get(schema, 'oneOf') {
		if subs := js_items(ones) {
			mut matched := 0
			for sub in subs {
				if js_valid(value, sub, path, ctx) {
					matched++
				}
			}
			if matched != 1 {
				viols << js_violation('oneOf', path,
					'value matches ${matched} oneOf schemas, not exactly one')
			}
		}
	}
	if cond := js_map_get(schema, 'if') {
		branch := if js_valid(value, cond, path, ctx) { 'then' } else { 'else' }
		if bs := js_map_get(schema, branch) {
			js_check(value, bs, path, ctx, mut viols)
		}
	}
	kind := val_node_kind(value)
	// object keywords
	if kind == 'map' {
		nkeys := js_map_keys(value).len
		if minp := js_map_get(schema, 'minProperties') {
			if n := val_node_f64(minp) {
				if f64(nkeys) < n {
					viols << js_violation('minProperties', path,
						'object has fewer properties than minProperties')
				}
			}
		}
		if maxp := js_map_get(schema, 'maxProperties') {
			if n := val_node_f64(maxp) {
				if f64(nkeys) > n {
					viols << js_violation('maxProperties', path,
						'object has more properties than maxProperties')
				}
			}
		}
		// `dependentRequired` (§6.5.4): when the trigger key is present, each
		// listed key is required — reported at the missing key's path, as
		// `required` reports.
		if dr := js_map_get(schema, 'dependentRequired') {
			keys := js_map_keys(value)
			for trigger in js_map_keys(dr) {
				if trigger !in keys {
					continue
				}
				deps := js_map_get(dr, trigger) or { continue }
				names := js_items(deps) or { continue }
				for nm in names {
					dname := val_scalar_text(nm)
					if dname != '' && dname !in keys {
						viols << js_violation('dependentRequired', '${path}/${dname}',
							'property "${dname}" is required when "${trigger}" is present')
					}
				}
			}
		}
		if req := js_map_get(schema, 'required') {
			if names := js_items(req) {
				keys := js_map_keys(value)
				for nm in names {
					rname := val_scalar_text(nm)
					if rname != '' && rname !in keys {
						viols << js_violation('required', '${path}/${rname}',
							'required property "${rname}" is missing')
					}
				}
			}
		}
		if props := js_map_get(schema, 'properties') {
			for pname in js_map_keys(props) {
				subschema := js_map_get(props, pname) or { continue }
				pval := js_map_get(value, pname) or { continue } // absent handled by `required`
				js_check(pval, subschema, '${path}/${pname}', ctx, mut viols)
			}
		}
		// `patternProperties` (§10.3.2.2): each key a pattern matches (an
		// unanchored search, as `pattern`) is checked against its sub-schema.
		if pp := js_map_get(schema, 'patternProperties') {
			for pat in js_map_keys(pp) {
				subschema := js_map_get(pp, pat) or { continue }
				for kname in js_map_keys(value) {
					hit := cx.re2_partial_match(pat, kname) or { false }
					if hit {
						kval := js_map_get(value, kname) or { continue }
						js_check(kval, subschema, '${path}/${kname}', ctx, mut viols)
					}
				}
			}
		}
		// `dependentSchemas` (§10.2.2.4): a present trigger key applies its
		// sub-schema to the whole object.
		if ds := js_map_get(schema, 'dependentSchemas') {
			keys := js_map_keys(value)
			for trigger in js_map_keys(ds) {
				if trigger in keys {
					subschema := js_map_get(ds, trigger) or { continue }
					js_check(value, subschema, path, ctx, mut viols)
				}
			}
		}
		// `propertyNames` (#1164) — every KEY NAME is checked against the
		// sub-schema. Closes the round trip named as an asymmetry by
		// EN-2 P14: `cx schema export --to=json-schema` PROJECTS a `.cxs`
		// `[keys …]` key-domain closure (schema.md §7.2) onto
		// `propertyNames`, so without this the module ignored a keyword
		// CX itself emits — "CX cannot check the schema CX wrote", which
		// surprises an adopter exactly once.
		//
		// Per JSON Schema 2020-12 §10.3.2.4 the sub-schema is applied to
		// each property NAME as a STRING value, so `pattern` / `enum` /
		// `minLength` / `maxLength` all work against it with no special
		// casing here — the name is wrapped as an ordinary string node
		// and re-enters js_check.
		//
		// The path names the offending KEY (`…/<key>`), matching how
		// `required` reports, so violation-paths stays actionable.
		if pn := js_map_get(schema, 'propertyNames') {
			for kname in js_map_keys(value) {
				name_node := cx.mk_string(kname)
				mut name_viols := []cx.Node{}
				js_check(name_node, pn, '${path}/${kname}', ctx, mut name_viols)
				if name_viols.len > 0 {
					viols << js_violation('propertyNames', '${path}/${kname}',
						'property name "${kname}" does not satisfy propertyNames')
				}
			}
		}
	}
	// array keywords
	if kind == 'sequence' || kind == 'array' {
		members := js_items(value) or { []cx.Node{} }
		if mins := js_map_get(schema, 'minItems') {
			if n := val_node_f64(mins) {
				if f64(members.len) < n {
					viols << js_violation('minItems', path, 'array shorter than minItems')
				}
			}
		}
		if maxs := js_map_get(schema, 'maxItems') {
			if n := val_node_f64(maxs) {
				if f64(members.len) > n {
					viols << js_violation('maxItems', path, 'array longer than maxItems')
				}
			}
		}
		// `prefixItems` (§10.3.1.1) checks positions 0..k-1; `items` then
		// applies to the members after the prefix (all of them when there is
		// no prefixItems).
		mut prefix_len := 0
		if pi := js_map_get(schema, 'prefixItems') {
			if subs := js_items(pi) {
				for i, sub in subs {
					if i >= members.len {
						break
					}
					js_check(members[i], sub, '${path}/${i}', ctx, mut viols)
				}
				prefix_len = subs.len
			}
		}
		if items := js_map_get(schema, 'items') {
			for i, m in members {
				if i < prefix_len {
					continue
				}
				js_check(m, items, '${path}/${i}', ctx, mut viols)
			}
		}
		// `contains` (§10.3.1.3) with `minContains` (default 1) and
		// `maxContains` (§6.4.4/§6.4.5), which read only beside `contains`.
		if cs := js_map_get(schema, 'contains') {
			mut hits := 0
			for i, m in members {
				if js_valid(m, cs, '${path}/${i}', ctx) {
					hits++
				}
			}
			mut min_c := f64(1)
			mut min_kw := 'contains'
			if mc := js_map_get(schema, 'minContains') {
				if n := val_node_f64(mc) {
					min_c = n
					min_kw = 'minContains'
				}
			}
			if f64(hits) < min_c {
				viols << js_violation(min_kw, path,
					'array has ${hits} members matching contains, fewer than ${js_num(min_c)}')
			}
			if mc := js_map_get(schema, 'maxContains') {
				if n := val_node_f64(mc) {
					if f64(hits) > n {
						viols << js_violation('maxContains', path,
							'array has ${hits} members matching contains, more than ${js_num(n)}')
					}
				}
			}
		}
		// `uniqueItems` (§6.4.3): equality is JSON equality — 1 and 1.0 are
		// the same item — keyed so a long array is one pass, not n².
		if u := js_map_get(schema, 'uniqueItems') {
			if val_node_kind(u) == 'bool' && val_scalar_text(u) == 'true' {
				mut seen := map[string]int{}
				for i, m in members {
					k := js_unique_key(m)
					if first := seen[k] {
						viols << js_violation('uniqueItems', '${path}/${i}',
							'item ${i} repeats item ${first}')
					} else {
						seen[k] = i
					}
				}
			}
		}
	}
	// string keywords
	if kind == 'string' {
		s := val_scalar_text(value)
		if minl := js_map_get(schema, 'minLength') {
			if n := val_node_f64(minl) {
				if f64(s.runes().len) < n {
					viols << js_violation('minLength', path, 'string shorter than minLength')
				}
			}
		}
		if maxl := js_map_get(schema, 'maxLength') {
			if n := val_node_f64(maxl) {
				if f64(s.runes().len) > n {
					viols << js_violation('maxLength', path, 'string longer than maxLength')
				}
			}
		}
		if pat := js_map_get(schema, 'pattern') {
			p := val_scalar_text(pat)
			if p != '' {
				// JSON Schema 2020-12 §6.3.3: `pattern` is an UNANCHORED search
				// (matches if the regex matches any substring) — re2_partial_match,
				// NOT re2_full_match. An uncompilable pattern is treated as
				// non-matching rather than crashing validation.
				matched := cx.re2_partial_match(p, s) or { false }
				if !matched {
					viols << js_violation('pattern', path, 'string does not match pattern')
				}
			}
		}
	}
	// number keywords
	if kind == 'int' || kind == 'float' {
		if num := val_node_f64(value) {
			if mn := js_map_get(schema, 'minimum') {
				if b := val_node_f64(mn) {
					if num < b {
						viols << js_violation('minimum', path, 'value below minimum')
					}
				}
			}
			if mx := js_map_get(schema, 'maximum') {
				if b := val_node_f64(mx) {
					if num > b {
						viols << js_violation('maximum', path, 'value above maximum')
					}
				}
			}
			if mn := js_map_get(schema, 'exclusiveMinimum') {
				if b := val_node_f64(mn) {
					if num <= b {
						viols << js_violation('exclusiveMinimum', path,
							'value not above exclusiveMinimum')
					}
				}
			}
			if mx := js_map_get(schema, 'exclusiveMaximum') {
				if b := val_node_f64(mx) {
					if num >= b {
						viols << js_violation('exclusiveMaximum', path,
							'value not below exclusiveMaximum')
					}
				}
			}
			if mo := js_map_get(schema, 'multipleOf') {
				if d := val_node_f64(mo) {
					if d > 0 && !js_is_multiple(value, num, mo, d) {
						viols << js_violation('multipleOf', path,
							'value is not a multiple of multipleOf')
					}
				}
			}
		}
	}
}

// js_valid — does `value` satisfy `schema`? The probe the applicators
// (not / anyOf / oneOf / if / contains) need: their sub-violations are
// discarded, only the verdict counts.
fn js_valid(value cx.Node, schema cx.Node, path string, ctx JsCtx) bool {
	mut scratch := []cx.Node{}
	js_check(value, schema, path, ctx, mut scratch)
	return scratch.len == 0
}

// js_is_multiple — `multipleOf` (§6.2.1). Two ints divide exactly; otherwise
// the quotient must be integral within a relative 1e-9, so 0.3 is a multiple
// of 0.1 the way a reader means it rather than the way binary floats round.
fn js_is_multiple(value cx.Node, num f64, divisor cx.Node, d f64) bool {
	if value.is_scalar_node() && divisor.is_scalar_node() {
		a := value.scalar_value()
		b := divisor.scalar_value()
		if a.kind() == .int_kind && b.kind() == .int_kind {
			bi := b.int_value()
			return bi != 0 && a.int_value() % bi == 0
		}
	}
	q := num / d
	return math.abs(q - math.round(q)) <= 1e-9 * math.max(1.0, math.abs(q))
}

// js_num renders a keyword's bound for a message: `2`, not `2.0`.
fn js_num(f f64) string {
	if f == f64(i64(f)) {
		return i64(f).str()
	}
	return f.str()
}

// js_unique_key — one string per JSON-equal class: numbers by value (1 and 1.0
// collide), structures by canonical render, other scalars by kind + text.
fn js_unique_key(n cx.Node) string {
	k := val_node_kind(n)
	if k in ['int', 'float'] {
		if f := val_node_f64(n) {
			return 'n:${f}'
		}
	}
	if k in ['map', 'sequence', 'array', 'element'] {
		return 's:' + render_canonical(n)
	}
	return '${k}:' + val_scalar_text(n)
}

// jsonschema_validate(value, schema) → [ok] | [invalid [violation …] …].
fn jsonschema_validate(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(js_err_arg_invalid,
			'E_JSONSCHEMA_ARG_INVALID: validate expects (value, schema)')
	}
	mut viols := []cx.Node{}
	js_check(args[0], args[1], '', JsCtx{ root: args[1] }, mut viols)
	if viols.len == 0 {
		return cx.mk_element(cx.Element{ name: 'ok' })
	}
	return cx.mk_element(cx.Element{ name: 'invalid', items: viols })
}

fn jsonschema_is_valid(args []cx.Node) cx.Node {
	r := jsonschema_validate(args)
	ok := r.is_element() && (r.element()).name == 'ok'
	return cx.mk_bool(ok)
}

fn jsonschema_violations(args []cx.Node) cx.Node {
	if args.len < 1 || !args[0].is_element() {
		return cx.mk_element(cx.Element{ name: '__cx_seq__' })
	}
	r := args[0].element()
	if r.name == 'invalid' {
		return cx.mk_element(cx.Element{ name: '__cx_seq__', items: r.items })
	}
	return cx.mk_element(cx.Element{ name: '__cx_seq__' })
}

fn jsonschema_violation_paths(args []cx.Node) cx.Node {
	mut out := []cx.Node{}
	if args.len > 0 && args[0].is_element() {
		r := args[0].element()
		if r.name == 'invalid' {
			for v in r.items {
				if v.is_element() {
					v_el := v.element()
					out << js_str(v_el.attr('path'))
				}
			}
		}
	}
	return cx.mk_element(cx.Element{ name: '__cx_seq__', items: out })
}

// jsonschema_stdlib_builtin — the env-free dispatch entry (pure).
fn jsonschema_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	return match name {
		'jsonschema-validate' { jsonschema_validate(args) }
		'jsonschema-is-valid' { jsonschema_is_valid(args) }
		'jsonschema-violations' { jsonschema_violations(args) }
		'jsonschema-violation-paths' { jsonschema_violation_paths(args) }
		else { none }
	}
}
