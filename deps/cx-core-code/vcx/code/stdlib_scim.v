module code

import cx

// stdlib_scim.v — native primitives backing the cx-stdlib/scim module
// (spec/03-approved/stdlib/scim.md; RULED: C-0…C-8 plus C-2a/C-3a/C-8a —
// ledger/rulings_2026_08_29_scim_1092.md, #1092).
//
// SCIM 2.0 provisioning SEMANTICS, not a mounted service (RULED: C-1,
// confirmed by the owner before implementation). Routing /Users and
// /Groups is a short [?http-service] and it is where a deployment wants
// control; what every SaaS would otherwise reimplement subtly wrong is
// RFC 7644 §3.5.2 PATCH over multi-valued attributes with value-filter
// paths, the §3.4.2.2 filter grammar, case-insensitive attribute
// matching, and the canonical resource shapes. That is what is here.
//
// EVERY PRIMITIVE IS PURE. No I/O, no clock, no capability. That is the
// property that makes the subtle part testable at all.
//
// THE REFUSAL RULE (#1100), drawn THREE ways here because SCIM has three
// distinct blamed parties:
//   - the IdP sent something BROKEN            → 5600/5601/5602/5603/5604/5605
//   - the IdP sent valid SCIM we DECLINE       → 5606
//   - the CX CALLER passed a non-SCIM value    → 5607
//
// Resources are ordinary CX maps and multi-valued attributes are CX
// ARRAYS, because that is exactly what cx-stdlib/json `parse` yields —
// so a feature translates nothing between the wire and these verbs.

// CXER codes per spec/03-approved/stdlib/scim.md §7 (band 5600–5699 = scim).
const scim_err_syntax     = 'cx-err:CXER5600'
const scim_err_filter     = 'cx-err:CXER5601'
const scim_err_path       = 'cx-err:CXER5602'
const scim_err_no_target  = 'cx-err:CXER5603'
const scim_err_value      = 'cx-err:CXER5604'
const scim_err_mutability = 'cx-err:CXER5605'
const scim_err_unsupported = 'cx-err:CXER5606'
const scim_err_arg        = 'cx-err:CXER5607'
const scim_err_precondition = 'cx-err:CXER5608'

const scim_urn_patchop      = 'urn:ietf:params:scim:api:messages:2.0:PatchOp'
const scim_urn_listresponse = 'urn:ietf:params:scim:api:messages:2.0:ListResponse'
const scim_urn_error        = 'urn:ietf:params:scim:api:messages:2.0:Error'
const scim_urn_spc          = 'urn:ietf:params:scim:schemas:core:2.0:ServiceProviderConfig'
const scim_urn_resourcetype = 'urn:ietf:params:scim:schemas:core:2.0:ResourceType'
const scim_urn_schema       = 'urn:ietf:params:scim:schemas:core:2.0:Schema'
const scim_urn_user         = 'urn:ietf:params:scim:schemas:core:2.0:User'
const scim_urn_group        = 'urn:ietf:params:scim:schemas:core:2.0:Group'
const scim_urn_enterprise   = 'urn:ietf:params:scim:schemas:extension:enterprise:2.0:User'

// ── dispatch ────────────────────────────────────────────────────────────────

fn scim_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'scim-parse-filter' {
			if args.len != 1 { return none }
			s := scim_str(args[0]) or {
				return mk_err(scim_err_arg, 'scim/parse-filter: filter must be a string')
			}
			return scim_parse_filter_node(s)
		}
		'scim-parse-path' {
			if args.len != 1 { return none }
			s := scim_str(args[0]) or {
				return mk_err(scim_err_arg, 'scim/parse-path: path must be a string')
			}
			return scim_parse_path_node(s)
		}
		'scim-match-filter' {
			if args.len != 3 { return none }
			return scim_do_match(args[0], args[1], args[2])
		}
		'scim-apply-patch' {
			if args.len != 3 { return none }
			return scim_do_apply_patch(args[0], args[1], args[2])
		}
		'scim-validate' {
			if args.len != 2 { return none }
			return scim_do_validate(args[0], args[1])
		}
		'scim-schemas' {
			if args.len != 1 { return none }
			return scim_do_schemas(args[0])
		}
		'scim-resource-types' {
			if args.len != 1 { return none }
			return scim_do_resource_types(args[0])
		}
		'scim-service-provider-config' {
			if args.len != 1 { return none }
			return scim_do_spc(args[0])
		}
		'scim-list-response' {
			if args.len != 2 { return none }
			return scim_do_list_response(args[0], args[1])
		}
		'scim-project' {
			if args.len != 2 { return none }
			return scim_do_project(args[0], args[1])
		}
		'scim-error' {
			if args.len != 2 { return none }
			return scim_do_error(args[0], args[1])
		}
		'scim-version' {
			if args.len != 1 { return none }
			return scim_do_version(args[0])
		}
		'scim-stamp' {
			if args.len != 2 { return none }
			return scim_do_stamp(args[0], args[1])
		}
		'scim-precondition' {
			if args.len != 2 { return none }
			return scim_do_precondition(args[0], args[1])
		}
		'scim-delete' {
			if args.len != 1 { return none }
			return scim_do_delete(args[0])
		}
		else {
			return none
		}
	}
}

// ── node helpers ────────────────────────────────────────────────────────────
//
// Deliberately local rather than the shared arg_* readers: these run on
// probe paths (is this node a map? a string?) where the shared readers'
// operand-fault note would describe a question, not a failure.

fn scim_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	return none
}

fn scim_is_map(n cx.Node) bool {
	return n.is_map_node()
}

fn scim_is_arr(n cx.Node) bool {
	if n.is_array_node() {
		return scim_is_arr(arr_marker_view(n)) // cx-examples#249: the compact array value
	}
	if n.is_element() {
		n_el := n.element()
		return n_el.name == '__cx_arr__' || n_el.name == '__cx_seq__'
	}
	return false
}

// scim_items reads an ARRAY envelope's items (`__cx_arr__` / `__cx_seq__`).
// Maps are NOT elements — walk `n.map_entries()` for those.
fn scim_items(n cx.Node) []cx.Node {
	if n.is_element() {
		n_el := n.element()
		return n_el.items
	}
	return []cx.Node{}
}

// scim_map_get is an EXACT-key read.
fn scim_map_get(m cx.Node, key string) ?cx.Node {
	return m.map_get(key)
}

// scim_map_key_ci returns the ACTUAL key whose fold equals `key`'s fold.
// SCIM attribute names are case-insensitive (spec §4.1), and the actual
// key matters: an update must rewrite the key already present rather
// than leave two differently-cased answers to one question.
fn scim_map_key_ci(m cx.Node, key string) ?string {
	lk := key.to_lower()
	for en in m.map_entries() {
		if en.key_str().to_lower() == lk {
			return en.key_str()
		}
	}
	return none
}

fn scim_map_get_ci(m cx.Node, key string) ?cx.Node {
	k := scim_map_key_ci(m, key) or { return none }
	return scim_map_get(m, k)
}

// scim_opt_fold folds an OPTS key the way the wire spells it: case AND
// hyphen/camel. `startIndex` and `start-index` are ONE key.
//
// This is deliberately NOT what scim_map_key_ci does to a RESOURCE.
// Attribute names fold case only (RFC 7643 §2.1): `userName` and
// `username` are one attribute, `user-name` is a different one, and
// conflating them would answer a question the IdP did not ask. An opts
// key is not an attribute name — it is the query parameter the RFC
// spells `startIndex` and this module spells `start-index`, and reading
// only one of the two is the measured #1406 bug: the wire-spelled keys
// were silently ignored and a client stopped after page one believing it
// had the whole directory.
fn scim_opt_fold(key string) string {
	mut out := ''
	for c in key.to_lower() {
		if c == `-` || c == `_` {
			continue
		}
		out += c.ascii_str()
	}
	return out
}

// scim_opt_key returns the ACTUAL opts key whose wire-fold equals `key`'s.
fn scim_opt_key(opts cx.Node, key string) ?string {
	lk := scim_opt_fold(key)
	for en in opts.map_entries() {
		if scim_opt_fold(en.key_str()) == lk {
			return en.key_str()
		}
	}
	return none
}

fn scim_opt_get(opts cx.Node, key string) ?cx.Node {
	k := scim_opt_key(opts, key) or { return none }
	return scim_map_get(opts, k)
}

fn scim_map_keys(m cx.Node) []string {
	mut out := []string{}
	for en in m.map_entries() {
		out << en.key_str()
	}
	return out
}

fn scim_entry(key string, val cx.Node) cx.MapEntry {
	return cx.mk_entry(key, val)
}

// scim_map_set returns a NEW map with `key` set — replacing in place when
// the key already exists (position preserved), appending otherwise. Pure:
// the caller's map is never touched, which is what scim-029 pins.
fn scim_map_set(m cx.Node, key string, val cx.Node) cx.Node {
	return m.map_set(key, val)
}

fn scim_map_del(m cx.Node, key string) cx.Node {
	mut out := []cx.MapEntry{}
	for en in m.map_entries() {
		if en.key_image_is(key) {
			continue
		}
		out << en
	}
	return json_map(out)
}

fn scim_empty_map() cx.Node {
	return json_map([]cx.MapEntry{})
}

fn scim_str_arr(items []string) cx.Node {
	mut out := []cx.Node{}
	for s in items {
		out << jnode_str(s)
	}
	return json_arr(out)
}

// scim_is_null answers the RFC's "non-null" half of `pr`.
fn scim_is_null(n cx.Node) bool {
	if n.is_scalar_node() {
		return n.scalar_value().is_null()
	}
	return false
}

// ── the schema model (RULED: C-6 — schemas are DATA) ─────────────────────────
//
// ONE definition, two consumers: everything schema-driven in this module
// (arity, mutability, caseExact, canonicalValues, required, type) reads
// these structs, and `schemas()` RENDERS them into RFC 7643 §7 schema
// resources. Defining the built-ins twice — once as behaviour, once as a
// served document — is how the two drift.

struct ScimAttr {
	name       string
	typ        string = 'string'
	multi      bool
	required   bool
	case_exact bool
	mutability string = 'readWrite'
	returned   string = 'default'
	uniqueness string = 'none'
	canonical  []string
	subs       []ScimAttr
}

struct ScimSchema {
	id        string
	name      string
	extension bool
	attrs     []ScimAttr
}

// scim_mv_subs is RFC 7643 §2.4's standard sub-attribute set for a
// multi-valued attribute. `display` is carried as readWrite rather than
// the §2.4 prose's read-only: every IdP in the target set sends it on
// write, and it is a display string with no security consequence — the
// C-3 rule (the reading the major IdPs actually send wins) applied to a
// place where the strict reading buys nothing.
fn scim_mv_subs(canon []string) []ScimAttr {
	return [
		ScimAttr{ name: 'value' },
		ScimAttr{ name: 'display' },
		ScimAttr{ name: 'type', canonical: canon },
		ScimAttr{ name: 'primary', typ: 'boolean' },
		ScimAttr{ name: r'$ref', typ: 'reference' },
	]
}

// scim_common_attrs — RFC 7643 §3.1. These are NOT in any schema's
// `attributes` list (the RFC defines them once, for every resource), so
// they are resolved alongside whichever schema is active.
fn scim_common_attrs() []ScimAttr {
	return [
		ScimAttr{ name: 'schemas', multi: true, required: true, case_exact: true, returned: 'always' },
		ScimAttr{ name: 'id', case_exact: true, mutability: 'readOnly', returned: 'always', uniqueness: 'global' },
		ScimAttr{ name: 'externalId', case_exact: true },
		ScimAttr{
			name:       'meta'
			typ:        'complex'
			mutability: 'readOnly'
			subs:       [
				ScimAttr{ name: 'resourceType', case_exact: true, mutability: 'readOnly' },
				ScimAttr{ name: 'created', typ: 'dateTime', mutability: 'readOnly' },
				ScimAttr{ name: 'lastModified', typ: 'dateTime', mutability: 'readOnly' },
				ScimAttr{ name: 'location', typ: 'reference', case_exact: true, mutability: 'readOnly' },
				ScimAttr{ name: 'version', case_exact: true, mutability: 'readOnly' },
			]
		},
	]
}

fn scim_user_schema() ScimSchema {
	return ScimSchema{
		id:   scim_urn_user
		name: 'User'
		attrs: [
			ScimAttr{ name: 'userName', required: true, uniqueness: 'server' },
			ScimAttr{
				name: 'name'
				typ:  'complex'
				subs: [
					ScimAttr{ name: 'formatted' },
					ScimAttr{ name: 'familyName' },
					ScimAttr{ name: 'givenName' },
					ScimAttr{ name: 'middleName' },
					ScimAttr{ name: 'honorificPrefix' },
					ScimAttr{ name: 'honorificSuffix' },
				]
			},
			ScimAttr{ name: 'displayName' },
			ScimAttr{ name: 'nickName' },
			ScimAttr{ name: 'profileUrl', typ: 'reference' },
			ScimAttr{ name: 'title' },
			ScimAttr{ name: 'userType' },
			ScimAttr{ name: 'preferredLanguage' },
			ScimAttr{ name: 'locale' },
			ScimAttr{ name: 'timezone' },
			ScimAttr{ name: 'active', typ: 'boolean' },
			// writeOnly + returned:never. §9's hazard lives here: v1 does
			// not project attributes out (RULED: C-2a), so a feature that
			// echoes a patched resource back leaks this.
			ScimAttr{ name: 'password', mutability: 'writeOnly', returned: 'never' },
			ScimAttr{ name: 'emails', typ: 'complex', multi: true, subs: scim_mv_subs(['work', 'home', 'other']) },
			ScimAttr{
				name:  'phoneNumbers'
				typ:   'complex'
				multi: true
				subs:  scim_mv_subs(['work', 'home', 'mobile', 'fax', 'pager', 'other'])
			},
			ScimAttr{
				name:  'ims'
				typ:   'complex'
				multi: true
				subs:  scim_mv_subs(['aim', 'gtalk', 'icq', 'xmpp', 'msn', 'skype', 'qq', 'yahoo'])
			},
			ScimAttr{ name: 'photos', typ: 'complex', multi: true, subs: scim_mv_subs(['photo', 'thumbnail']) },
			ScimAttr{
				name:  'addresses'
				typ:   'complex'
				multi: true
				subs:  [
					ScimAttr{ name: 'formatted' },
					ScimAttr{ name: 'streetAddress' },
					ScimAttr{ name: 'locality' },
					ScimAttr{ name: 'region' },
					ScimAttr{ name: 'postalCode' },
					ScimAttr{ name: 'country' },
					ScimAttr{ name: 'type', canonical: ['work', 'home', 'other'] },
					ScimAttr{ name: 'primary', typ: 'boolean' },
				]
			},
			ScimAttr{
				name:       'groups'
				typ:        'complex'
				multi:      true
				mutability: 'readOnly'
				subs:       [
					ScimAttr{ name: 'value', mutability: 'readOnly' },
					ScimAttr{ name: 'display', mutability: 'readOnly' },
					ScimAttr{ name: 'type', mutability: 'readOnly', canonical: ['direct', 'indirect'] },
					ScimAttr{ name: r'$ref', typ: 'reference', mutability: 'readOnly' },
				]
			},
			ScimAttr{ name: 'entitlements', typ: 'complex', multi: true, subs: scim_mv_subs([]) },
			ScimAttr{ name: 'roles', typ: 'complex', multi: true, subs: scim_mv_subs([]) },
			ScimAttr{ name: 'x509Certificates', typ: 'complex', multi: true, subs: scim_mv_subs([]) },
		]
	}
}

fn scim_group_schema() ScimSchema {
	return ScimSchema{
		id:   scim_urn_group
		name: 'Group'
		attrs: [
			ScimAttr{ name: 'displayName', required: true },
			// RFC 7643 §4.2: the member sub-attributes are IMMUTABLE. The
			// attribute itself is readWrite, so adding and removing members
			// is ordinary — it is REPOINTING an existing member that is
			// refused, which is what scim-025 pins.
			ScimAttr{
				name:  'members'
				typ:   'complex'
				multi: true
				subs:  [
					ScimAttr{ name: 'value', mutability: 'immutable' },
					ScimAttr{ name: 'display' },
					ScimAttr{ name: 'type', mutability: 'immutable', canonical: ['User', 'Group'] },
					ScimAttr{ name: r'$ref', typ: 'reference', mutability: 'immutable' },
				]
			},
		]
	}
}

fn scim_enterprise_schema() ScimSchema {
	return ScimSchema{
		id:        scim_urn_enterprise
		name:      'EnterpriseUser'
		extension: true
		attrs: [
			ScimAttr{ name: 'employeeNumber' },
			ScimAttr{ name: 'costCenter' },
			ScimAttr{ name: 'organization' },
			ScimAttr{ name: 'division' },
			ScimAttr{ name: 'department' },
			ScimAttr{
				name: 'manager'
				typ:  'complex'
				subs: [
					ScimAttr{ name: 'value' },
					ScimAttr{ name: r'$ref', typ: 'reference' },
					ScimAttr{ name: 'displayName', mutability: 'readOnly' },
				]
			},
		]
	}
}

fn scim_builtin_schemas() []ScimSchema {
	return [scim_user_schema(), scim_group_schema(), scim_enterprise_schema()]
}

// ── schema VALUES in, schema structs out ────────────────────────────────────
//
// A deployment supplying `opts.schemas` gets exactly the same treatment
// as the built-ins — that is the whole of C-6, and the reason it is one
// code path rather than two.

fn scim_attr_from_node(n cx.Node) ?ScimAttr {
	if !scim_is_map(n) {
		return none
	}
	name := scim_str(scim_map_get_ci(n, 'name') or { return none }) or { return none }
	mut typ := 'string'
	if tn := scim_map_get_ci(n, 'type') {
		typ = scim_str(tn) or { 'string' }
	}
	mut canon := []string{}
	if cn := scim_map_get_ci(n, 'canonicalValues') {
		for it in scim_items(cn) {
			canon << scim_str(it) or { continue }
		}
	}
	mut subs := []ScimAttr{}
	if sn := scim_map_get_ci(n, 'subAttributes') {
		for it in scim_items(sn) {
			subs << scim_attr_from_node(it) or { continue }
		}
	}
	mut mutability := 'readWrite'
	if mn := scim_map_get_ci(n, 'mutability') {
		mutability = scim_str(mn) or { 'readWrite' }
	}
	mut returned := 'default'
	if rn := scim_map_get_ci(n, 'returned') {
		returned = scim_str(rn) or { 'default' }
	}
	mut uniq := 'none'
	if un := scim_map_get_ci(n, 'uniqueness') {
		uniq = scim_str(un) or { 'none' }
	}
	return ScimAttr{
		name:       name
		typ:        typ
		multi:      scim_node_bool(scim_map_get_ci(n, 'multiValued') or { json_bool(false) })
		required:   scim_node_bool(scim_map_get_ci(n, 'required') or { json_bool(false) })
		case_exact: scim_node_bool(scim_map_get_ci(n, 'caseExact') or { json_bool(false) })
		mutability: mutability
		returned:   returned
		uniqueness: uniq
		canonical:  canon
		subs:       subs
	}
}

fn scim_node_bool(n cx.Node) bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return false
}

fn scim_schema_from_node(n cx.Node) ?ScimSchema {
	if !scim_is_map(n) {
		return none
	}
	id := scim_str(scim_map_get_ci(n, 'id') or { return none }) or { return none }
	mut nm := ''
	if x := scim_map_get_ci(n, 'name') {
		nm = scim_str(x) or { '' }
	}
	mut attrs := []ScimAttr{}
	if an := scim_map_get_ci(n, 'attributes') {
		for it in scim_items(an) {
			attrs << scim_attr_from_node(it) or { continue }
		}
	}
	return ScimSchema{
		id:    id
		name:  nm
		attrs: attrs
	}
}

// scim_schemas_from_opts reads `opts.schemas` when present and falls back
// to the built-in core set (spec §2.3 — ONE rule, no exceptions).
fn scim_schemas_from_opts(opts cx.Node) ?[]ScimSchema {
	sn := scim_opt_get(opts, 'schemas') or { return scim_builtin_schemas() }
	if !scim_is_arr(sn) {
		return none
	}
	mut out := []ScimSchema{}
	for it in scim_items(sn) {
		out << scim_schema_from_node(it) or { return none }
	}
	if out.len == 0 {
		return scim_builtin_schemas()
	}
	return out
}

// ── the filter grammar — RFC 7644 §3.4.2.2, WHOLE (RULED: C-4) ───────────────
//
// A recursive-descent parser for all of it is small, and a subset invites
// "why does `or` not work" forever. `and` binds tighter than `or`;
// keywords fold case; the AST always spells the operator lower-case so a
// walker never has to.
//
// THE NODE NAMES DELIBERATELY AVOID THE OPERATOR VOCABULARY. `[and …]`,
// `[or …]`, `[not …]`, `[eq …]` are CX OPERATOR heads: a hand-written
// `[or A B]` evaluates to a boolean instead of building a node, and a
// `[?match]` arm over one would never see the shape it asked for. Hence
// `[logical op=…]` / `[negate]` / `[compare op=…]` / `[present]`, which
// also collapses nine comparison node kinds into one an adapter can
// switch on. (spec §2.2)

enum ScimTokKind {
	word
	str_lit
	num_lit
	lparen
	rparen
	lbracket
	rbracket
	dot
	eof
}

struct ScimTok {
	kind ScimTokKind
	text string
}

fn scim_is_alpha(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
}

fn scim_is_digit(c u8) bool {
	return c >= `0` && c <= `9`
}

// scim_is_name_char covers RFC 7643 ATTRNAME plus the `.` sub-attribute
// separator and the `:` a URN prefix carries, so one token spans a whole
// attrPath. `$` is admitted as a LEADING character too: `$ref` is a real
// core attribute name the ATTRNAME production does not otherwise reach.
fn scim_is_name_char(c u8) bool {
	return scim_is_alpha(c) || scim_is_digit(c) || c == `$` || c == `-` || c == `_`
		|| c == `.` || c == `:`
}

fn scim_lex(s string) ?[]ScimTok {
	mut toks := []ScimTok{}
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` {
			i++
			continue
		}
		if c == `(` {
			toks << ScimTok{ kind: .lparen, text: '(' }
			i++
			continue
		}
		if c == `)` {
			toks << ScimTok{ kind: .rparen, text: ')' }
			i++
			continue
		}
		if c == `[` {
			toks << ScimTok{ kind: .lbracket, text: '[' }
			i++
			continue
		}
		if c == `]` {
			toks << ScimTok{ kind: .rbracket, text: ']' }
			i++
			continue
		}
		if c == `.` {
			// A `.` that does not start a word is the sub-attribute
			// separator following a value path — `members[…].display`.
			toks << ScimTok{ kind: .dot, text: '.' }
			i++
			continue
		}
		if c == `"` {
			mut sb := []u8{}
			i++
			mut closed := false
			for i < s.len {
				ch := s[i]
				if ch == `"` {
					closed = true
					i++
					break
				}
				if ch == `\\` {
					if i + 1 >= s.len {
						return none
					}
					esc := s[i + 1]
					match esc {
						`"` { sb << `"` }
						`\\` { sb << `\\` }
						`/` { sb << `/` }
						`b` { sb << 0x08 }
						`f` { sb << 0x0C }
						`n` { sb << `\n` }
						`r` { sb << `\r` }
						`t` { sb << `\t` }
						`u` {
							if i + 5 >= s.len {
								return none
							}
							hex := s[i + 2..i + 6]
							cp := scim_hex4(hex) or { return none }
							sb << rune(cp).str().bytes()
							i += 4
						}
						else { return none }
					}
					i += 2
					continue
				}
				sb << ch
				i++
			}
			if !closed {
				return none
			}
			toks << ScimTok{ kind: .str_lit, text: sb.bytestr() }
			continue
		}
		if scim_is_digit(c) || (c == `-` && i + 1 < s.len && scim_is_digit(s[i + 1])) {
			start := i
			if c == `-` {
				i++
			}
			for i < s.len && scim_is_digit(s[i]) {
				i++
			}
			if i < s.len && s[i] == `.` && i + 1 < s.len && scim_is_digit(s[i + 1]) {
				i++
				for i < s.len && scim_is_digit(s[i]) {
					i++
				}
			}
			if i < s.len && (s[i] == `e` || s[i] == `E`) {
				i++
				if i < s.len && (s[i] == `+` || s[i] == `-`) {
					i++
				}
				for i < s.len && scim_is_digit(s[i]) {
					i++
				}
			}
			toks << ScimTok{ kind: .num_lit, text: s[start..i] }
			continue
		}
		if scim_is_alpha(c) || c == `$` || c == `_` {
			start := i
			for i < s.len && scim_is_name_char(s[i]) {
				i++
			}
			toks << ScimTok{ kind: .word, text: s[start..i] }
			continue
		}
		return none
	}
	toks << ScimTok{ kind: .eof, text: '' }
	return toks
}

fn scim_hex4(h string) ?int {
	mut v := 0
	for c in h.bytes() {
		d := if scim_is_digit(c) {
			int(c - `0`)
		} else if c >= `a` && c <= `f` {
			int(c - `a`) + 10
		} else if c >= `A` && c <= `F` {
			int(c - `A`) + 10
		} else {
			return none
		}
		v = v * 16 + d
	}
	return v
}

// ── AST builders ────────────────────────────────────────────────────────────

fn scim_attr_node(name string, value string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

fn scim_n_path(urn string, name string, sub string) cx.Node {
	mut attrs := []cx.Attribute{}
	if urn != '' {
		attrs << scim_attr_node('urn', urn)
	}
	attrs << scim_attr_node('name', name)
	if sub != '' {
		attrs << scim_attr_node('sub', sub)
	}
	return cx.mk_element(cx.Element{
		name:  'path'
		attrs: attrs
	})
}

fn scim_n_compare(op string, p cx.Node, v cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'compare'
		attrs: [scim_attr_node('op', op)]
		items: [p, cx.mk_element(cx.Element{ name: 'value', items: [v] })]
	})
}

fn scim_n_present(p cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'present'
		items: [p]
	})
}

fn scim_n_logical(op string, a cx.Node, b cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'logical'
		attrs: [scim_attr_node('op', op)]
		items: [a, b]
	})
}

fn scim_n_negate(a cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'negate'
		items: [a]
	})
}

fn scim_n_value_path(p cx.Node, f cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'value-path'
		items: [p, f]
	})
}

// ── the parser ──────────────────────────────────────────────────────────────

struct ScimParser {
mut:
	toks []ScimTok
	i    int
	bad  bool
}

fn (p ScimParser) peek() ScimTok {
	if p.i < p.toks.len {
		return p.toks[p.i]
	}
	return ScimTok{ kind: .eof, text: '' }
}

fn (mut p ScimParser) next() ScimTok {
	t := p.peek()
	if p.i < p.toks.len {
		p.i++
	}
	return t
}

fn (mut p ScimParser) accept(k ScimTokKind) bool {
	if p.peek().kind == k {
		p.i++
		return true
	}
	return false
}

fn (p ScimParser) peek_kw(kw string) bool {
	t := p.peek()
	return t.kind == .word && t.text.to_lower() == kw
}

const scim_compare_ops = ['eq', 'ne', 'co', 'sw', 'ew', 'gt', 'lt', 'ge', 'le']

// scim_split_attr_path splits `[urn ":"] ATTRNAME ["." SUBATTR]`. The URN
// is taken at the LAST colon: a URN carries colons AND dots of its own
// (`…:enterprise:2.0:User`), so splitting on the first would take the
// schema apart instead of the path.
fn scim_split_attr_path(tok string) (string, string, string) {
	mut urn := ''
	mut rest := tok
	if idx := tok.last_index(':') {
		urn = tok[..idx]
		rest = tok[idx + 1..]
	}
	mut name := rest
	mut sub := ''
	if idx := rest.index('.') {
		name = rest[..idx]
		sub = rest[idx + 1..]
	}
	return urn, name, sub
}

fn (mut p ScimParser) parse_or() ?cx.Node {
	mut left := p.parse_and()?
	for p.peek_kw('or') {
		p.i++
		right := p.parse_and()?
		left = scim_n_logical('or', left, right)
	}
	return left
}

fn (mut p ScimParser) parse_and() ?cx.Node {
	mut left := p.parse_unary()?
	for p.peek_kw('and') {
		p.i++
		right := p.parse_unary()?
		left = scim_n_logical('and', left, right)
	}
	return left
}

fn (mut p ScimParser) parse_unary() ?cx.Node {
	// `not` always takes parentheses in the grammar. A bare `not` is
	// therefore an ATTRIBUTE named `not`, not a malformed negation —
	// deciding by the next token rather than by the word keeps both
	// readings available.
	if p.peek_kw('not') && p.i + 1 < p.toks.len && p.toks[p.i + 1].kind == .lparen {
		p.i++
		if !p.accept(.lparen) {
			return none
		}
		inner := p.parse_or()?
		if !p.accept(.rparen) {
			return none
		}
		return scim_n_negate(inner)
	}
	if p.accept(.lparen) {
		inner := p.parse_or()?
		if !p.accept(.rparen) {
			return none
		}
		return inner
	}
	return p.parse_attr_exp()
}

fn (mut p ScimParser) parse_attr_exp() ?cx.Node {
	t := p.next()
	if t.kind != .word {
		return none
	}
	urn, name, sub := scim_split_attr_path(t.text)
	if name == '' {
		return none
	}
	path := scim_n_path(urn, name, sub)
	if p.accept(.lbracket) {
		inner := p.parse_or()?
		if !p.accept(.rbracket) {
			return none
		}
		return scim_n_value_path(path, inner)
	}
	op_tok := p.next()
	if op_tok.kind != .word {
		return none
	}
	op := op_tok.text.to_lower()
	if op == 'pr' {
		return scim_n_present(path)
	}
	if op !in scim_compare_ops {
		return none
	}
	v := p.parse_value()?
	return scim_n_compare(op, path, v)
}

fn (mut p ScimParser) parse_value() ?cx.Node {
	t := p.next()
	match t.kind {
		.str_lit {
			return jnode_str(t.text)
		}
		.num_lit {
			if t.text.contains('.') || t.text.contains('e') || t.text.contains('E') {
				return json_float(t.text.f64())
			}
			return json_int(t.text.i64())
		}
		.word {
			match t.text.to_lower() {
				'true' { return json_bool(true) }
				'false' { return json_bool(false) }
				'null' { return json_null() }
				else { return none }
			}
		}
		else {
			return none
		}
	}
}

// scim_parse_filter_node is the `parse-filter` verb. The [scim-filter]
// root carries the ORIGINAL source: it is what makes a downstream refusal
// quotable, and it is what lets match-filter refuse a non-filter element
// exactly rather than heuristically.
fn scim_parse_filter_node(src string) cx.Node {
	toks := scim_lex(src) or {
		return mk_err(scim_err_filter, 'scim/parse-filter: cannot tokenize filter "${src}"')
	}
	mut p := ScimParser{
		toks: toks
	}
	expr := p.parse_or() or {
		return mk_err(scim_err_filter, 'scim/parse-filter: malformed filter "${src}" (RFC 7644 §3.4.2.2)')
	}
	if p.peek().kind != .eof {
		return mk_err(scim_err_filter,
			'scim/parse-filter: trailing input after a complete filter in "${src}"')
	}
	return cx.mk_element(cx.Element{
		name:  'scim-filter'
		attrs: [scim_attr_node('source', src)]
		items: [expr]
	})
}

// scim_parse_path_node is the `parse-path` verb — RFC 7644 §3.5.2's
// `PATH = attrPath / valuePath [subAttr]`. It projects the SAME parse
// apply-patch uses (scim_parse_path_parts), so the verb a caller can
// inspect and the path the patcher actually walks cannot drift apart.
fn scim_parse_path_node(src string) cx.Node {
	parts := scim_parse_path_parts(src) or {
		return mk_err(scim_err_path,
			'scim/parse-path: malformed path "${src}" (RFC 7644 §3.5.2)')
	}
	mut items := [scim_n_path(parts.urn, parts.name, parts.sub)]
	if parts.has_filter {
		items << cx.mk_element(cx.Element{
			name:  'filter'
			items: [parts.filter]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'scim-path'
		attrs: [scim_attr_node('source', src)]
		items: items
	})
}

// ── attribute resolution ────────────────────────────────────────────────────

struct ScimResolved {
	urn       string
	attr      ScimAttr
	sub       ScimAttr
	has_sub   bool
	container bool // the value lives in the URN-keyed extension container
}

fn scim_find_attr(attrs []ScimAttr, name string) ?ScimAttr {
	ln := name.to_lower()
	for a in attrs {
		if a.name.to_lower() == ln {
			return a
		}
	}
	return none
}

fn scim_find_schema(schemas []ScimSchema, urn string) ?ScimSchema {
	lu := urn.to_lower()
	for s in schemas {
		if s.id.to_lower() == lu {
			return s
		}
	}
	return none
}

// scim_is_container decides whether a schema's attributes live under a
// URN-keyed sub-object. RFC 7643 §3 settles it from the RESOURCE, not
// from the schema: `schemas[0]` is the base and every later entry is an
// extension. A resource that declares nothing falls back to the built-in
// flag, which is the only thing left to go on.
fn scim_is_container(sch ScimSchema, res_schemas []string) bool {
	lid := sch.id.to_lower()
	for i, s in res_schemas {
		if s.to_lower() == lid {
			return i > 0
		}
	}
	return sch.extension
}

fn scim_resolve(schemas []ScimSchema, res_schemas []string, urn string, name string, sub string) ?ScimResolved {
	mut found_attr := ScimAttr{}
	mut found_urn := ''
	mut container := false
	if urn != '' {
		sch := scim_find_schema(schemas, urn) or { return none }
		found_attr = scim_find_attr(sch.attrs, name) or {
			scim_find_attr(scim_common_attrs(), name) or { return none }
		}
		found_urn = sch.id
		container = scim_is_container(sch, res_schemas)
	} else {
		if a := scim_find_attr(scim_common_attrs(), name) {
			found_attr = a
		} else {
			mut hit := false
			for sch in schemas {
				if a := scim_find_attr(sch.attrs, name) {
					found_attr = a
					found_urn = sch.id
					container = scim_is_container(sch, res_schemas)
					hit = true
					break
				}
			}
			if !hit {
				return none
			}
		}
	}
	if sub == '' {
		return ScimResolved{
			urn:       found_urn
			attr:      found_attr
			container: container
		}
	}
	sa := scim_find_attr(found_attr.subs, sub) or { return none }
	return ScimResolved{
		urn:       found_urn
		attr:      found_attr
		sub:       sa
		has_sub:   true
		container: container
	}
}

// scim_resource_schemas reads the resource's own `schemas` array.
fn scim_resource_schemas(res cx.Node) []string {
	mut out := []string{}
	sn := scim_map_get_ci(res, 'schemas') or { return out }
	for it in scim_items(sn) {
		out << scim_str(it) or { continue }
	}
	return out
}

// scim_container_of returns the map an attribute's value lives in — the
// resource itself, or its URN-keyed extension sub-object.
fn scim_container_of(res cx.Node, r ScimResolved) ?cx.Node {
	if !r.container {
		return res
	}
	k := scim_map_key_ci(res, r.urn) or { return none }
	c := scim_map_get(res, k) or { return none }
	if !scim_is_map(c) {
		return none
	}
	return c
}

// ── dateTime ordering ───────────────────────────────────────────────────────
//
// A SCIM dateTime is xsd:dateTime, so it carries an OFFSET. Comparing the
// strings agrees with the clock only while every sender writes `Z`; one
// `-02:00` and the byte order is simply wrong. scim-046's third probe is
// the case that costs.

fn scim_days_from_civil(y_ int, m int, d int) i64 {
	mut y := y_
	if m <= 2 {
		y--
	}
	era := if y >= 0 { y / 400 } else { (y - 399) / 400 }
	yoe := y - era * 400
	mp := if m > 2 { m - 3 } else { m + 9 }
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return i64(era) * 146097 + i64(doe) - 719468
}

fn scim_dt_epoch(s string) ?i64 {
	if s.len < 19 || s[4] != `-` || s[7] != `-` || (s[10] != `T` && s[10] != `t`) {
		return none
	}
	y := s[..4].int()
	mo := s[5..7].int()
	d := s[8..10].int()
	h := s[11..13].int()
	mi := s[14..16].int()
	sec := s[17..19].int()
	if mo < 1 || mo > 12 || d < 1 || d > 31 || h > 23 || mi > 59 || sec > 60 {
		return none
	}
	mut base := scim_days_from_civil(y, mo, d) * 86400 + i64(h) * 3600 + i64(mi) * 60 + i64(sec)
	mut rest := s[19..]
	if rest.len > 0 && rest[0] == `.` {
		mut k := 1
		for k < rest.len && scim_is_digit(rest[k]) {
			k++
		}
		rest = rest[k..]
	}
	if rest.len == 0 {
		return none // xsd:dateTime in SCIM is offset-bearing
	}
	if rest[0] == `Z` || rest[0] == `z` {
		return base
	}
	if rest.len >= 6 && (rest[0] == `+` || rest[0] == `-`) && rest[3] == `:` {
		oh := rest[1..3].int()
		om := rest[4..6].int()
		off := i64(oh) * 3600 + i64(om) * 60
		if rest[0] == `+` {
			base -= off
		} else {
			base += off
		}
		return base
	}
	return none
}

// ── comparison ──────────────────────────────────────────────────────────────

fn scim_num_of(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return f64(v.int_value())
		}
		if v.is_float() {
			return v.float_value()
		}
	}
	return none
}

fn scim_bool_of(n cx.Node) ?bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return none
}

fn scim_cmp_str(op string, a string, b string) bool {
	return match op {
		'eq' { a == b }
		'ne' { a != b }
		'co' { a.contains(b) }
		'sw' { a.starts_with(b) }
		'ew' { a.ends_with(b) }
		'gt' { a > b }
		'lt' { a < b }
		'ge' { a >= b }
		'le' { a <= b }
		else { false }
	}
}

fn scim_cmp_num(op string, a f64, b f64) bool {
	return match op {
		'eq' { a == b }
		'ne' { a != b }
		'gt' { a > b }
		'lt' { a < b }
		'ge' { a >= b }
		'le' { a <= b }
		else { false }
	}
}

// scim_cmp applies ONE comparison. Type disagreement answers `false` for
// every operator except `ne`, which answers `true`: two values of
// different kinds are, definitionally, not equal.
fn scim_cmp(op string, actual cx.Node, want cx.Node, typ string, case_exact bool) bool {
	if scim_is_null(actual) || scim_is_null(want) {
		both_null := scim_is_null(actual) && scim_is_null(want)
		return match op {
			'eq' { both_null }
			'ne' { !both_null }
			else { false }
		}
	}
	if av := scim_bool_of(actual) {
		if wv := scim_bool_of(want) {
			return match op {
				'eq' { av == wv }
				'ne' { av != wv }
				else { false }
			}
		}
		return op == 'ne'
	}
	if as_ := scim_str(actual) {
		ws := scim_str(want) or { return op == 'ne' }
		if typ == 'dateTime' {
			if ae := scim_dt_epoch(as_) {
				if we := scim_dt_epoch(ws) {
					return scim_cmp_num(op, f64(ae), f64(we))
				}
			}
		}
		if case_exact {
			return scim_cmp_str(op, as_, ws)
		}
		return scim_cmp_str(op, as_.to_lower(), ws.to_lower())
	}
	if an := scim_num_of(actual) {
		wn := scim_num_of(want) or { return op == 'ne' }
		return scim_cmp_num(op, an, wn)
	}
	return op == 'ne'
}

// ── matching (spec §5.3) ────────────────────────────────────────────────────

struct ScimCtx {
	schemas     []ScimSchema
	res_schemas []string
}

struct ScimVals {
	vals       []cx.Node
	typ        string
	case_exact bool
}

fn scim_el_attr(el cx.Element, name string) string {
	for a in el.attrs {
		if a.name == name {
			v := a.value
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	return ''
}

fn scim_members_of(v cx.Node) []cx.Node {
	// A multi-valued attribute is an ARRAY. A sender that puts a bare
	// object where the array belongs is read as a single member rather
	// than refused: it is unambiguous, and refusing costs a real
	// integration nothing but a support ticket.
	if scim_is_arr(v) {
		return scim_items(v)
	}
	return [v]
}

fn scim_read_top(res cx.Node, ctx ScimCtx, urn string, name string, sub string) ?ScimVals {
	r := scim_resolve(ctx.schemas, ctx.res_schemas, urn, name, sub) or { return none }
	cont := scim_container_of(res, r) or { return none }
	key := scim_map_key_ci(cont, r.attr.name) or { return none }
	v := scim_map_get(cont, key) or { return none }
	eff_typ := if r.has_sub { r.sub.typ } else { r.attr.typ }
	eff_ce := if r.has_sub { r.sub.case_exact } else { r.attr.case_exact }
	mut out := []cx.Node{}
	if r.attr.multi {
		for m in scim_members_of(v) {
			if r.has_sub {
				out << scim_map_get_ci(m, r.sub.name) or { continue }
			} else {
				out << m
			}
		}
	} else {
		if r.has_sub {
			out << scim_map_get_ci(v, r.sub.name) or { return ScimVals{
				typ:        eff_typ
				case_exact: eff_ce
			} }
		} else {
			out << v
		}
	}
	return ScimVals{
		vals:       out
		typ:        eff_typ
		case_exact: eff_ce
	}
}

// scim_read_in_member reads a name against a value path's SUB-attribute
// set — `type` inside `emails[type eq "work"]` is `emails`'s sub-attribute,
// not a top-level one.
fn scim_read_in_member(member cx.Node, subs []ScimAttr, name string) ?ScimVals {
	a := scim_find_attr(subs, name) or { return none }
	v := scim_map_get_ci(member, a.name) or { return none }
	return ScimVals{
		vals:       [v]
		typ:        a.typ
		case_exact: a.case_exact
	}
}

fn scim_vals_for(res cx.Node, expr_path cx.Element, ctx ScimCtx, subs []ScimAttr) ?ScimVals {
	urn := scim_el_attr(expr_path, 'urn')
	name := scim_el_attr(expr_path, 'name')
	sub := scim_el_attr(expr_path, 'sub')
	if subs.len > 0 && urn == '' && sub == '' {
		return scim_read_in_member(res, subs, name)
	}
	return scim_read_top(res, ctx, urn, name, sub)
}

fn scim_match_expr(res cx.Node, expr cx.Node, ctx ScimCtx, subs []ScimAttr) bool {
	if !expr.is_element() {
		return false
	}
	el := expr.element()
	match el.name {
		'logical' {
			if el.items.len != 2 {
				return false
			}
			op := scim_el_attr(el, 'op')
			left := scim_match_expr(res, el.items[0], ctx, subs)
			if op == 'or' {
				if left {
					return true
				}
				return scim_match_expr(res, el.items[1], ctx, subs)
			}
			if !left {
				return false
			}
			return scim_match_expr(res, el.items[1], ctx, subs)
		}
		'negate' {
			if el.items.len != 1 {
				return false
			}
			return !scim_match_expr(res, el.items[0], ctx, subs)
		}
		'present' {
			if el.items.len != 1 || !el.items[0].is_element() {
				return false
			}
			vs := scim_vals_for(res, el.items[0].element(), ctx, subs) or { return false }
			for v in vs.vals {
				if !scim_is_null(v) {
					return true
				}
			}
			return false
		}
		'compare' {
			if el.items.len != 2 || !el.items[0].is_element() {
				return false
			}
			op := scim_el_attr(el, 'op')
			vs := scim_vals_for(res, el.items[0].element(), ctx, subs) or { return false }
			want := if el.items[1].is_element() && (el.items[1].element()).items.len > 0 {
				(el.items[1].element()).items[0]
			} else {
				cx.mk_text_node(cx.TextNode{})
			}
			for v in vs.vals {
				if scim_cmp(op, v, want, vs.typ, vs.case_exact) {
					return true
				}
			}
			return false
		}
		'value-path' {
			if el.items.len != 2 || !el.items[0].is_element() {
				return false
			}
			pe := el.items[0].element()
			r := scim_resolve(ctx.schemas, ctx.res_schemas, scim_el_attr(pe, 'urn'),
				scim_el_attr(pe, 'name'), '') or { return false }
			cont := scim_container_of(res, r) or { return false }
			key := scim_map_key_ci(cont, r.attr.name) or { return false }
			v := scim_map_get(cont, key) or { return false }
			for m in scim_members_of(v) {
				if scim_match_expr(m, el.items[1], ctx, r.attr.subs) {
					return true
				}
			}
			return false
		}
		else {
			return false
		}
	}
}

fn scim_do_match(res_n cx.Node, filter_n cx.Node, opts_n cx.Node) cx.Node {
	if !scim_is_map(res_n) {
		return mk_err(scim_err_arg, 'scim/match-filter: the resource must be a map')
	}
	if !filter_n.is_element() || (filter_n.element()).name != 'scim-filter' {
		return mk_err(scim_err_arg,
			'scim/match-filter: expected a [scim-filter] from scim:parse-filter')
	}
	fe := filter_n.element()
	if fe.items.len != 1 {
		return mk_err(scim_err_arg, 'scim/match-filter: [scim-filter] must carry exactly one expression')
	}
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/match-filter: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:match-filter]', opts_n, scim_match_opt_keys) {
		return oerr
	}
	schemas := scim_schemas_from_opts(opts_n) or {
		return mk_err(scim_err_arg, 'scim/match-filter: opts.schemas must be a sequence of schema maps')
	}
	ctx := ScimCtx{
		schemas:     schemas
		res_schemas: scim_resource_schemas(res_n)
	}
	return json_bool(scim_match_expr(res_n, fe.items[0], ctx, []ScimAttr{}))
}

// ── apply-patch — RFC 7644 §3.5.2 (RULED: C-3, the crown jewel) ──────────────

struct ScimPathParts {
	urn        string
	name       string
	sub        string
	filter     cx.Node
	has_filter bool
}

fn scim_parse_path_parts(src string) ?ScimPathParts {
	toks := scim_lex(src) or { return none }
	mut p := ScimParser{
		toks: toks
	}
	t := p.next()
	if t.kind != .word {
		return none
	}
	urn, name, mut sub := scim_split_attr_path(t.text)
	if name == '' {
		return none
	}
	mut filter := cx.mk_text_node(cx.TextNode{})
	mut has_filter := false
	if p.accept(.lbracket) {
		inner := p.parse_or()?
		if !p.accept(.rbracket) {
			return none
		}
		filter = inner
		has_filter = true
		if p.accept(.dot) {
			st := p.next()
			if st.kind != .word {
				return none
			}
			sub = st.text
		}
	}
	if p.peek().kind != .eof {
		return none
	}
	return ScimPathParts{
		urn:        urn
		name:       name
		sub:        sub
		filter:     filter
		has_filter: has_filter
	}
}

// scim_check_value validates a value about to be WRITTEN against its
// attribute's schema. Deferring this to a separate `validate` call is how
// a bad value reaches a store, so apply-patch owns it (spec §4.1).
// Returns '' when the value is acceptable, else the reason.
fn scim_check_value(a ScimAttr, v cx.Node, allow_multi bool) string {
	if scim_is_null(v) {
		return ''
	}
	if a.multi && allow_multi {
		if !scim_is_arr(v) {
			return 'attribute "${a.name}" is multi-valued and needs an array'
		}
		for m in scim_items(v) {
			r := scim_check_value(a, m, false)
			if r != '' {
				return r
			}
		}
		return ''
	}
	if a.typ == 'complex' {
		if !scim_is_map(v) {
			return 'attribute "${a.name}" is complex and needs an object'
		}
		for k in scim_map_keys(v) {
			sa := scim_find_attr(a.subs, k) or {
				return 'attribute "${a.name}" has no sub-attribute "${k}"'
			}
			sv := scim_map_get(v, k) or { continue }
			r := scim_check_value(sa, sv, true)
			if r != '' {
				return r
			}
		}
		return ''
	}
	match a.typ {
		'boolean' {
			if scim_bool_of(v) == none {
				return 'attribute "${a.name}" is boolean'
			}
		}
		'integer' {
			if v.is_scalar_node() {
				if !v.scalar_value().is_int() {
					return 'attribute "${a.name}" is an integer'
				}
			} else {
				return 'attribute "${a.name}" is an integer'
			}
		}
		'decimal' {
			if scim_num_of(v) == none {
				return 'attribute "${a.name}" is a decimal'
			}
		}
		'dateTime' {
			s := scim_str(v) or { return 'attribute "${a.name}" is a dateTime string' }
			scim_dt_epoch(s) or { return 'attribute "${a.name}": "${s}" is not an xsd:dateTime' }
		}
		else {
			if scim_str(v) == none {
				return 'attribute "${a.name}" is a string'
			}
		}
	}
	if a.canonical.len > 0 {
		if s := scim_str(v) {
			ls := s.to_lower()
			mut hit := false
			for c in a.canonical {
				if c.to_lower() == ls {
					hit = true
					break
				}
			}
			if !hit {
				return 'attribute "${a.name}": "${s}" is not one of ${a.canonical}'
			}
		}
	}
	return ''
}

// scim_enforce_primary keeps RFC 7643 §2.4's "no more than one primary"
// true. Write time is the only place it CAN be enforced. The last member
// claiming primary wins, and a sibling that claimed it is set FALSE
// rather than having the key removed — so the answer round-trips instead
// of going absent.
fn scim_enforce_primary(arr cx.Node) cx.Node {
	items := scim_items(arr)
	mut keep := -1
	for i := items.len - 1; i >= 0; i-- {
		if pv := scim_map_get_ci(items[i], 'primary') {
			if scim_bool_of(pv) or { false } {
				keep = i
				break
			}
		}
	}
	if keep < 0 {
		return arr
	}
	mut out := []cx.Node{}
	for i, m in items {
		if i == keep {
			out << m
			continue
		}
		k := scim_map_key_ci(m, 'primary') or {
			out << m
			continue
		}
		if scim_bool_of(scim_map_get(m, k) or { json_bool(false) }) or { false } {
			out << scim_map_set(m, k, json_bool(false))
		} else {
			out << m
		}
	}
	return json_arr(out)
}

// scim_container_for_write returns (container, key) — the map an attribute
// writes into, plus the resource key to put it back under ('' when the
// container IS the resource). The extension container is CREATED on
// demand, which is what makes scim-018's first write land.
fn scim_container_for_write(res cx.Node, r ScimResolved) (cx.Node, string) {
	if !r.container {
		return res, ''
	}
	key := scim_map_key_ci(res, r.urn) or { r.urn }
	c := scim_map_get(res, key) or { return scim_empty_map(), key }
	if !scim_is_map(c) {
		return scim_empty_map(), key
	}
	return c, key
}

fn scim_put_container(res cx.Node, key string, cont cx.Node) cx.Node {
	if key == '' {
		return cont
	}
	return scim_map_set(res, key, cont)
}

// scim_mutability_refusal enforces mutability on the TARGET of the
// operation — the attribute or sub-attribute the path names — not on
// every key inside a written complex value. Every IdP writes a member
// object whole, `display` and all; refusing that would fail real traffic
// while catching nothing. Repointing an existing immutable value is the
// thing worth refusing, and it is exactly what the path names.
fn scim_mutability_refusal(target ScimAttr, has_current bool) string {
	if target.mutability == 'readOnly' {
		return 'attribute "${target.name}" is readOnly'
	}
	if target.mutability == 'immutable' && has_current {
		return 'attribute "${target.name}" is immutable and already has a value'
	}
	return ''
}

fn scim_has_key_ci(m cx.Node, key string) bool {
	scim_map_key_ci(m, key) or { return false }
	return true
}

fn scim_merge_into(dst cx.Node, src cx.Node) cx.Node {
	mut out := dst
	for k in scim_map_keys(src) {
		v := scim_map_get(src, k) or { continue }
		actual := scim_map_key_ci(out, k) or { k }
		out = scim_map_set(out, actual, v)
	}
	return out
}

// scim_apply_at applies ONE operation at ONE parsed path.
fn scim_apply_at(res cx.Node, opname string, parts ScimPathParts, value cx.Node, has_value bool, ctx ScimCtx) cx.Node {
	r := scim_resolve(ctx.schemas, ctx.res_schemas, parts.urn, parts.name, parts.sub) or {
		return mk_err(scim_err_path,
			'scim/apply-patch: no attribute "${parts.name}" (sub "${parts.sub}") in the active schemas — supply its schema in opts.schemas if this is an extension')
	}
	target := if r.has_sub { r.sub } else { r.attr }
	cont, ckey := scim_container_for_write(res, r)
	akey := scim_map_key_ci(cont, r.attr.name) or { r.attr.name }
	mut cur := cx.mk_text_node(cx.TextNode{})
	mut has_cur := false
	if c := scim_map_get(cont, akey) {
		cur = c
		has_cur = true
	}

	// ── a value filter selects the members to operate on ────────────────
	if parts.has_filter {
		if !has_cur {
			if opname == 'remove' {
				return res
			}
			return mk_err(scim_err_no_target,
				'scim/apply-patch: "${parts.name}" has no value, so its value filter selects nothing')
		}
		members := scim_members_of(cur)
		mut matched := []int{}
		for i, m in members {
			if scim_match_expr(m, parts.filter, ctx, r.attr.subs) {
				matched << i
			}
		}
		if matched.len == 0 {
			// `remove` matching nothing is a NO-OP, the same posture an
			// absent attribute gets: an IdP replaying a deprovision must
			// not fail the second time.
			if opname == 'remove' {
				return res
			}
			return mk_err(scim_err_no_target,
				'scim/apply-patch: the value filter on "${parts.name}" selects no member')
		}
		if opname == 'remove' && parts.sub == '' {
			mut out := []cx.Node{}
			for i, m in members {
				if i !in matched {
					out << m
				}
			}
			return scim_put_container(res, ckey, scim_map_set(cont, akey, json_arr(out)))
		}
		if parts.sub == '' {
			if !has_value || !scim_is_map(value) {
				return mk_err(scim_err_syntax,
					'scim/apply-patch: ${opname} on a value-filtered "${parts.name}" needs an object value')
			}
			reason := scim_check_value(r.attr, value, false)
			if reason != '' {
				return mk_err(scim_err_value, 'scim/apply-patch: ${reason}')
			}
			mut out := []cx.Node{}
			for i, m in members {
				if i !in matched {
					out << m
					continue
				}
				out << if opname == 'replace' { value } else { scim_merge_into(m, value) }
			}
			return scim_put_container(res, ckey, scim_map_set(cont, akey,
				scim_enforce_primary(json_arr(out))))
		}
		for i in matched {
			mr := scim_mutability_refusal(r.sub, scim_has_key_ci(members[i], r.sub.name))
			if mr != '' {
				return mk_err(scim_err_mutability, 'scim/apply-patch: ${mr}')
			}
		}
		if opname != 'remove' {
			reason := scim_check_value(r.sub, value, true)
			if reason != '' {
				return mk_err(scim_err_value, 'scim/apply-patch: ${reason}')
			}
		}
		mut out := []cx.Node{}
		for i, m in members {
			if i !in matched {
				out << m
				continue
			}
			sk := scim_map_key_ci(m, r.sub.name) or { r.sub.name }
			out << if opname == 'remove' {
				scim_map_del(m, sk)
			} else {
				scim_map_set(m, sk, value)
			}
		}
		return scim_put_container(res, ckey, scim_map_set(cont, akey,
			scim_enforce_primary(json_arr(out))))
	}

	// ── a sub-attribute, with no filter ─────────────────────────────────
	if parts.sub != '' {
		if r.attr.multi {
			if !has_cur || scim_members_of(cur).len == 0 {
				if opname == 'remove' {
					return res
				}
				return mk_err(scim_err_no_target,
					'scim/apply-patch: "${parts.name}" has no members to carry "${parts.sub}"')
			}
			members := scim_members_of(cur)
			for m in members {
				mr := scim_mutability_refusal(r.sub, scim_has_key_ci(m, r.sub.name))
				if mr != '' {
					return mk_err(scim_err_mutability, 'scim/apply-patch: ${mr}')
				}
			}
			if opname != 'remove' {
				reason := scim_check_value(r.sub, value, true)
				if reason != '' {
					return mk_err(scim_err_value, 'scim/apply-patch: ${reason}')
				}
			}
			mut out := []cx.Node{}
			for m in members {
				sk := scim_map_key_ci(m, r.sub.name) or { r.sub.name }
				out << if opname == 'remove' {
					scim_map_del(m, sk)
				} else {
					scim_map_set(m, sk, value)
				}
			}
			return scim_put_container(res, ckey, scim_map_set(cont, akey, json_arr(out)))
		}
		parent := if has_cur && scim_is_map(cur) { cur } else { scim_empty_map() }
		mr := scim_mutability_refusal(r.sub, scim_has_key_ci(parent, r.sub.name))
		if mr != '' {
			return mk_err(scim_err_mutability, 'scim/apply-patch: ${mr}')
		}
		if opname == 'remove' {
			if !has_cur {
				return res
			}
			sk := scim_map_key_ci(parent, r.sub.name) or { return res }
			return scim_put_container(res, ckey, scim_map_set(cont, akey, scim_map_del(parent, sk)))
		}
		reason := scim_check_value(r.sub, value, true)
		if reason != '' {
			return mk_err(scim_err_value, 'scim/apply-patch: ${reason}')
		}
		sk := scim_map_key_ci(parent, r.sub.name) or { r.sub.name }
		return scim_put_container(res, ckey, scim_map_set(cont, akey, scim_map_set(parent, sk, value)))
	}

	// ── the attribute itself ────────────────────────────────────────────
	mr := scim_mutability_refusal(target, has_cur)
	if mr != '' {
		return mk_err(scim_err_mutability, 'scim/apply-patch: ${mr}')
	}
	if opname == 'remove' {
		if !has_cur {
			return res // removing what is not there is a no-op, not an error
		}
		return scim_put_container(res, ckey, scim_map_del(cont, akey))
	}
	if !has_value {
		return mk_err(scim_err_syntax, 'scim/apply-patch: ${opname} needs a `value`')
	}
	if r.attr.multi {
		incoming := scim_members_of(value)
		for m in incoming {
			reason := scim_check_value(r.attr, m, false)
			if reason != '' {
				return mk_err(scim_err_value, 'scim/apply-patch: ${reason}')
			}
		}
		mut out := []cx.Node{}
		// THE ARITY RULE (spec §4.1): `add` APPENDS to a multi-valued
		// attribute and `replace` replaces the whole array. Same verb,
		// different meaning by target arity — and the arity is a SCHEMA
		// fact, which is why it is not guessed from the current value.
		if opname == 'add' && has_cur {
			out << scim_members_of(cur)
		}
		out << incoming
		return scim_put_container(res, ckey, scim_map_set(cont, akey,
			scim_enforce_primary(json_arr(out))))
	}
	reason := scim_check_value(r.attr, value, true)
	if reason != '' {
		return mk_err(scim_err_value, 'scim/apply-patch: ${reason}')
	}
	return scim_put_container(res, ckey, scim_map_set(cont, akey, value))
}

fn scim_apply_one(res cx.Node, op cx.Node, ctx ScimCtx) cx.Node {
	if !scim_is_map(op) {
		return mk_err(scim_err_syntax, 'scim/apply-patch: each operation must be an object')
	}
	op_node := scim_map_get_ci(op, 'op') or {
		return mk_err(scim_err_syntax, 'scim/apply-patch: an operation carries no `op`')
	}
	raw := scim_str(op_node) or {
		return mk_err(scim_err_syntax, 'scim/apply-patch: `op` must be a string')
	}
	// INTEROP (RULED: C-3): RFC 7644 lower-cases the op verbs and a major
	// IdP sends "Replace". Folding costs nothing and federates.
	opname := raw.to_lower()
	if opname !in ['add', 'replace', 'remove'] {
		return mk_err(scim_err_syntax,
			'scim/apply-patch: `op` must be add, replace or remove — got "${raw}"')
	}
	mut value := cx.mk_text_node(cx.TextNode{})
	mut has_value := false
	if vn := scim_map_get_ci(op, 'value') {
		value = vn
		has_value = true
	}
	mut path_s := ''
	mut has_path := false
	if pn := scim_map_get_ci(op, 'path') {
		path_s = scim_str(pn) or {
			return mk_err(scim_err_syntax, 'scim/apply-patch: `path` must be a string')
		}
		has_path = true
	}
	if !has_path {
		// RFC 7644 §3.5.2.2: `remove` REQUIRES a path. A pathless remove
		// is the sender's fault, so it is INVALID_SYNTAX (#1100 rule).
		if opname == 'remove' {
			return mk_err(scim_err_syntax,
				'scim/apply-patch: `remove` requires a `path` (RFC 7644 §3.5.2.2)')
		}
		if !has_value || !scim_is_map(value) {
			return mk_err(scim_err_syntax,
				'scim/apply-patch: a pathless ${opname} needs an object `value` of attributes to merge')
		}
		mut acc := res
		for k in scim_map_keys(value) {
			v := scim_map_get(value, k) or { continue }
			// A key that names a known schema is an extension CONTAINER,
			// not an attribute — which is how an IdP sends enterprise
			// fields in a pathless merge.
			if sch := scim_find_schema(ctx.schemas, k) {
				if scim_is_map(v) {
					for k2 in scim_map_keys(v) {
						v2 := scim_map_get(v, k2) or { continue }
						sub_parts := scim_parse_path_parts(k2) or {
							return mk_err(scim_err_path,
								'scim/apply-patch: "${k2}" is not an attribute path')
						}
						acc = scim_apply_at(acc, opname, ScimPathParts{
							urn:  sch.id
							name: sub_parts.name
							sub:  sub_parts.sub
						}, v2, true, ctx)
						if is_err_node(acc) {
							return acc
						}
					}
					continue
				}
			}
			parts := scim_parse_path_parts(k) or {
				return mk_err(scim_err_path, 'scim/apply-patch: "${k}" is not an attribute path')
			}
			acc = scim_apply_at(acc, opname, parts, v, true, ctx)
			if is_err_node(acc) {
				return acc
			}
		}
		return acc
	}
	if opname != 'remove' && !has_value {
		return mk_err(scim_err_syntax, 'scim/apply-patch: ${opname} needs a `value`')
	}
	parts := scim_parse_path_parts(path_s) or {
		return mk_err(scim_err_path,
			'scim/apply-patch: malformed `path` "${path_s}" (RFC 7644 §3.5.2)')
	}
	return scim_apply_at(res, opname, parts, value, has_value, ctx)
}

fn scim_patch_precondition(res_n cx.Node, opts_n cx.Node) ?cx.Node {
	if_match := scim_opt_str(opts_n, 'if-match', '').trim_space()
	if if_match == '' || if_match == '*' {
		return none
	}
	current := scim_resource_version(res_n) or {
		return mk_err(scim_err_arg, 'scim/apply-patch: the resource carries a value with no JSON mapping, so it has no canonical form to hash')
	}
	tags, terr := scim_etags(if_match, 'scim/apply-patch')
	if is_err_node(terr) {
		return terr
	}
	if !scim_etag_matches(tags, current) {
		return mk_err(scim_err_precondition,
			'scim/apply-patch: `If-Match` names ${if_match} and the resource is ${current} — the resource changed since it was read (RFC 7232 §3.1)')
	}
	return none
}

fn scim_do_apply_patch(res_n cx.Node, patch_n cx.Node, opts_n cx.Node) cx.Node {
	if !scim_is_map(res_n) {
		return mk_err(scim_err_arg, 'scim/apply-patch: the resource must be a map')
	}
	if !scim_is_map(patch_n) {
		return mk_err(scim_err_arg, 'scim/apply-patch: the patch must be a map')
	}
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/apply-patch: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:apply-patch]', opts_n, scim_patch_opt_keys) {
		return oerr
	}
	schemas := scim_schemas_from_opts(opts_n) or {
		return mk_err(scim_err_arg, 'scim/apply-patch: opts.schemas must be a sequence of schema maps')
	}
	// The precondition rides the PATCH (RULED: 1406-b) so the check
	// cannot be forgotten between reading the resource and writing it,
	// and it is taken BEFORE the first operation, which puts a
	// half-applied PatchOp out of reach.
	if pc := scim_patch_precondition(res_n, opts_n) {
		return pc
	}
	// The body must BE a PatchOp. Checking that is only possible because
	// the verb takes the WHOLE request rather than a bare operation list
	// (RULED: C-3a) — which is also what lets `operations` be read
	// case-insensitively below, the spelling real senders use.
	mut is_patchop := false
	for s in scim_resource_schemas(patch_n) {
		if s.to_lower() == scim_urn_patchop.to_lower() {
			is_patchop = true
			break
		}
	}
	if !is_patchop {
		return mk_err(scim_err_syntax,
			'scim/apply-patch: the body is not a PatchOp — its `schemas` must name ${scim_urn_patchop}')
	}
	ops_n := scim_map_get_ci(patch_n, 'Operations') or {
		return mk_err(scim_err_syntax, 'scim/apply-patch: the PatchOp carries no `Operations`')
	}
	if !scim_is_arr(ops_n) {
		return mk_err(scim_err_syntax, 'scim/apply-patch: `Operations` must be an array')
	}
	ops := scim_items(ops_n)
	if ops.len == 0 {
		return mk_err(scim_err_syntax, 'scim/apply-patch: `Operations` carries no operation')
	}
	ctx := ScimCtx{
		schemas:     schemas
		res_schemas: scim_resource_schemas(res_n)
	}
	mut acc := res_n
	// Operations apply LEFT TO RIGHT, each seeing the previous result.
	for op in ops {
		acc = scim_apply_one(acc, op, ctx)
		if is_err_node(acc) {
			return acc
		}
	}
	return acc
}

// ── validate — returns the VALIDATED RESOURCE (RULED: C-8a) ──────────────────
//
// A boolean beside a document is how the unchecked document gets used;
// returning the checked value is how it cannot. Same thesis as #1091's
// S-3 for SAML, and the two must not drift.

fn scim_declared_schemas(all []ScimSchema, declared []string) ?[]ScimSchema {
	mut out := []ScimSchema{}
	for d in declared {
		s := scim_find_schema(all, d) or { return none }
		out << s
	}
	return out
}

fn scim_validate_map(m cx.Node, attrs []ScimAttr, allow_common bool, where string) cx.Node {
	for k in scim_map_keys(m) {
		if allow_common && k.to_lower() == 'schemas' {
			continue
		}
		mut a := ScimAttr{}
		mut found := false
		if allow_common {
			if ca := scim_find_attr(scim_common_attrs(), k) {
				a = ca
				found = true
			}
		}
		if !found {
			a = scim_find_attr(attrs, k) or {
				// A validator that ignores what it does not understand is
				// not a validator. The deployment answer to a vendor's
				// extra attribute is to SUPPLY ITS SCHEMA (spec §6).
				return mk_err(scim_err_syntax,
					'scim/validate: ${where} has no attribute "${k}" — supply its schema in opts.schemas if it is an extension')
			}
			found = true
		}
		v := scim_map_get(m, k) or { continue }
		reason := scim_check_value(a, v, true)
		if reason != '' {
			return mk_err(scim_err_value, 'scim/validate: ${reason}')
		}
	}
	for a in attrs {
		if !a.required {
			continue
		}
		if !scim_has_key_ci(m, a.name) {
			return mk_err(scim_err_value,
				'scim/validate: ${where} requires attribute "${a.name}"')
		}
	}
	return cx.mk_text_node(cx.TextNode{}) // sentinel: no refusal
}

fn scim_do_validate(res_n cx.Node, opts_n cx.Node) cx.Node {
	if !scim_is_map(res_n) {
		return mk_err(scim_err_arg, 'scim/validate: the resource must be a map')
	}
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/validate: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:validate]', opts_n, scim_validate_opt_keys) {
		return oerr
	}
	all := scim_schemas_from_opts(opts_n) or {
		return mk_err(scim_err_arg, 'scim/validate: opts.schemas must be a sequence of schema maps')
	}
	declared := scim_resource_schemas(res_n)
	if declared.len == 0 {
		// RFC 7643 §3: every SCIM resource carries `schemas`. Without it
		// there is nothing to validate AGAINST, and guessing is the only
		// alternative.
		return mk_err(scim_err_syntax,
			'scim/validate: the resource carries no `schemas` (RFC 7643 §3)')
	}
	known := scim_declared_schemas(all, declared) or {
		return mk_err(scim_err_syntax,
			'scim/validate: the resource declares a schema this module has no definition for — supply it in opts.schemas')
	}
	base := known[0]
	// Attributes of the BASE schema sit at the top level; every later
	// entry is an extension and sits under its own URN key (RFC 7643 §3).
	mut top := []cx.Node{}
	mut ext_keys := map[string]bool{}
	for i, s in known {
		if i == 0 {
			continue
		}
		ext_keys[s.id.to_lower()] = true
	}
	// split the resource into base-level keys and extension containers
	mut base_map := scim_empty_map()
	for k in scim_map_keys(res_n) {
		v := scim_map_get(res_n, k) or { continue }
		if k.to_lower() in ext_keys {
			sch := scim_find_schema(known, k) or { continue }
			if !scim_is_map(v) {
				return mk_err(scim_err_value,
					'scim/validate: the "${k}" extension must be an object')
			}
			r := scim_validate_map(v, sch.attrs, false, 'schema "${sch.id}"')
			if is_err_node(r) {
				return r
			}
			continue
		}
		base_map = scim_map_set(base_map, k, v)
	}
	_ = top
	br := scim_validate_map(base_map, base.attrs, true, 'schema "${base.id}"')
	if is_err_node(br) {
		return br
	}
	return res_n
}

// ── discovery (spec §6) ─────────────────────────────────────────────────────

fn scim_opt_str(opts cx.Node, key string, def string) string {
	n := scim_opt_get(opts, key) or { return def }
	return scim_str(n) or { def }
}

fn scim_opt_int(opts cx.Node, key string, def i64) i64 {
	n := scim_opt_get(opts, key) or { return def }
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return v.int_value()
		}
	}
	return def
}

fn scim_opt_bool(opts cx.Node, key string, def bool) bool {
	n := scim_opt_get(opts, key) or { return def }
	return scim_bool_of(n) or { def }
}

fn scim_meta(resource_type string, location string) cx.Node {
	mut e := []cx.MapEntry{}
	e << scim_entry('resourceType', jnode_str(resource_type))
	if location != '' {
		e << scim_entry('location', jnode_str(location))
	}
	return json_map(e)
}

// ── `meta.version` — the strong ETag (RULED: 1406-b) ────────────────────────
//
// RFC 7644 §3.14 makes the resource version the concurrency control, and
// RFC 7232 makes it an entity-tag. Two facts decide the shape:
//
//   - it is the CONTENT's hash, not an opaque counter, so two service
//     provider processes with no shared sequence agree on it, and a
//     resource that round-trips through the store unchanged keeps its
//     version. The hash is taken over the CANONICAL form — keys sorted —
//     so the same content in a different key order is one version;
//   - it is STRONG and QUOTED. `If-Match` requires the strong comparison
//     function (RFC 7232 §3.1), so a weak validator cannot answer it at
//     all, and this module neither emits nor accepts one.
//
// `meta.version` is excluded from its own input, which is what makes a
// stamped resource self-consistent: recomputing over the stamped value
// gives the value stamped in.
fn scim_map_del_ci(m cx.Node, key string) cx.Node {
	k := scim_map_key_ci(m, key) or { return m }
	return scim_map_del(m, k)
}

fn scim_without_version(res cx.Node) cx.Node {
	mk := scim_map_key_ci(res, 'meta') or { return res }
	mv := scim_map_get(res, mk) or { return res }
	if !scim_is_map(mv) {
		return res
	}
	return scim_map_set(res, mk, scim_map_del_ci(mv, 'version'))
}

fn scim_version_of(res cx.Node) ?string {
	emitted := json_emit_with(scim_without_version(res), 0, true, false, 'error')
	if is_err_node(emitted) {
		return none
	}
	canonical := scim_str(emitted) or { return none }
	return '"${enc_hex(digest_sha256(canonical.bytes()))}"'
}

// scim_resource_version answers with the version the RECORD carries when
// it has one and the computed version otherwise. A store that stamped its
// record is taken at its word — that stamp is what it put on the wire as
// `ETag` — and one that did not is answered from the content, so a
// precondition is answerable either way.
fn scim_resource_version(res cx.Node) ?string {
	if mv := scim_map_get_ci(res, 'meta') {
		if scim_is_map(mv) {
			if vn := scim_map_get_ci(mv, 'version') {
				if v := scim_str(vn) {
					if v != '' {
						return v
					}
				}
			}
		}
	}
	return scim_version_of(res)
}

fn scim_do_version(res_n cx.Node) cx.Node {
	if !scim_is_map(res_n) {
		return mk_err(scim_err_arg, 'scim/version: the resource must be a map')
	}
	v := scim_version_of(res_n) or {
		return mk_err(scim_err_arg, 'scim/version: the resource carries a value with no JSON mapping, so it has no canonical form to hash')
	}
	return jnode_str(v)
}

fn scim_endpoint_of(resource_type string) string {
	return match resource_type {
		'User' { 'Users' }
		'Group' { 'Groups' }
		else { '${resource_type}s' }
	}
}

// scim_do_stamp completes `meta` from the STORE RECORD. `created` and
// `lastModified` are the record's, because this module has no clock and
// inventing one here would make the timestamps of a resource depend on
// when it was rendered rather than when it changed (RULED: 1406-b).
fn scim_do_stamp(res_n cx.Node, opts_n cx.Node) cx.Node {
	if !scim_is_map(res_n) {
		return mk_err(scim_err_arg, 'scim/stamp: the resource must be a map')
	}
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/stamp: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:stamp]', opts_n, scim_stamp_opt_keys) {
		return oerr
	}
	rtype := scim_opt_str(opts_n, 'resource-type', 'User')
	base_url := scim_opt_str(opts_n, 'base-url', '')
	created := scim_opt_str(opts_n, 'created', '')
	modified := scim_opt_str(opts_n, 'last-modified', '')
	mut loc := scim_opt_str(opts_n, 'location', '')
	if loc == '' && base_url != '' {
		if idn := scim_map_get_ci(res_n, 'id') {
			if id := scim_str(idn) {
				if id != '' {
					loc = '${base_url}/${scim_endpoint_of(rtype)}/${id}'
				}
			}
		}
	}
	mut e := []cx.MapEntry{}
	e << scim_entry('resourceType', jnode_str(rtype))
	if loc != '' {
		e << scim_entry('location', jnode_str(loc))
	}
	if created != '' {
		e << scim_entry('created', jnode_str(created))
	}
	if modified != '' {
		e << scim_entry('lastModified', jnode_str(modified))
	}
	meta_key := scim_map_key_ci(res_n, 'meta') or { 'meta' }
	// version LAST, over the resource carrying the rest of `meta`: a
	// record whose `lastModified` moved is a different version, which is
	// the whole point of the header.
	staged := scim_map_set(res_n, meta_key, json_map(e))
	ver := scim_version_of(staged) or {
		return mk_err(scim_err_arg, 'scim/stamp: the resource carries a value with no JSON mapping, so it has no canonical form to hash')
	}
	e << scim_entry('version', jnode_str(ver))
	return scim_map_set(res_n, meta_key, json_map(e))
}

// scim_etags reads an `If-Match` / `If-None-Match` header value into the
// entity-tags it names. `*` is answered by the caller. A WEAK validator is
// REFUSED (5606: valid HTTP this module declines) rather than compared
// leniently — weak comparison would let two representations that differ
// in exactly the way the ETag exists to notice compare equal. Anything
// that is not an entity-tag at all is the sender's malformed header
// (5600).
fn scim_etags(header string, verb string) ([]string, cx.Node) {
	mut out := []string{}
	for part in header.split(',') {
		t := part.trim_space()
		if t == '' {
			continue
		}
		if t.starts_with('W/') || t.starts_with('w/') {
			return out, mk_err(scim_err_unsupported,
				'${verb}: "${t}" is a weak validator — `If-Match` takes the strong comparison function (RFC 7232 §2.3), and this module neither emits nor accepts a weak ETag')
		}
		if t.len < 2 || !t.starts_with('"') || !t.ends_with('"') {
			return out, mk_err(scim_err_syntax,
				'${verb}: "${t}" is not an entity-tag — RFC 7232 §2.3 quotes it')
		}
		out << t
	}
	return out, cx.mk_text_node(cx.TextNode{})
}

fn scim_etag_matches(tags []string, current string) bool {
	for t in tags {
		if t == current {
			return true
		}
	}
	return false
}

// scim_do_precondition answers the RFC 7232 preconditions at the VERB
// level. The STATUS is the mount's: a refusal here is 412 and `unchanged`
// is 304, and putting the mapping at the route rather than in the module
// is the same C-1 line every other verb sits on.
fn scim_do_precondition(res_n cx.Node, opts_n cx.Node) cx.Node {
	if !scim_is_map(res_n) {
		return mk_err(scim_err_arg, 'scim/precondition: the resource must be a map')
	}
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/precondition: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:precondition]', opts_n, scim_precondition_opt_keys) {
		return oerr
	}
	current := scim_resource_version(res_n) or {
		return mk_err(scim_err_arg, 'scim/precondition: the resource carries a value with no JSON mapping, so it has no canonical form to hash')
	}
	if_match := scim_opt_str(opts_n, 'if-match', '').trim_space()
	if_none := scim_opt_str(opts_n, 'if-none-match', '').trim_space()
	if if_match != '' && if_match != '*' {
		tags, terr := scim_etags(if_match, 'scim/precondition')
		if is_err_node(terr) {
			return terr
		}
		if !scim_etag_matches(tags, current) {
			// The lost-update case: the writer read one version and the
			// stored resource is another. Last-write-wins here is silent
			// data loss between two racing IdP writes.
			return mk_err(scim_err_precondition,
				'scim/precondition: `If-Match` names ${if_match} and the resource is ${current} — the resource changed since it was read (RFC 7232 §3.1)')
		}
	}
	mut unchanged := false
	if if_none != '' {
		if if_none == '*' {
			unchanged = true
		} else {
			none_tags, none_err := scim_etags(if_none, 'scim/precondition')
			if is_err_node(none_err) {
				return none_err
			}
			unchanged = scim_etag_matches(none_tags, current)
		}
	}
	return json_map([
		scim_entry('unchanged', json_bool(unchanged)),
		scim_entry('version', jnode_str(current)),
	])
}

// scim_do_delete ANSWERS DELETE (RULED: 1406-a, 1406-b). Hard delete is
// not offered in v0.18: `active: false` is the deprovisioning semantic,
// which is what RFC 7644 prefers and what identity providers actually
// send. Mapping DELETE onto `active: false` was REFUSED — a later 200 GET
// of a resource the IdP believes it deleted is a lie — so the answer is a
// refusal that says what to do instead, and `scim:error` projects it to
// the 501 body.
fn scim_do_delete(opts_n cx.Node) cx.Node {
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/delete: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:delete]', opts_n, []string{}) {
		return oerr
	}
	return mk_err(scim_err_unsupported,
		'scim/delete: DELETE is not offered - deprovision by setting active: false (RFC 7644; RULED: 1406-a)')
}

fn scim_attr_to_node(a ScimAttr) cx.Node {
	mut e := []cx.MapEntry{}
	e << scim_entry('name', jnode_str(a.name))
	e << scim_entry('type', jnode_str(a.typ))
	e << scim_entry('multiValued', json_bool(a.multi))
	e << scim_entry('required', json_bool(a.required))
	e << scim_entry('caseExact', json_bool(a.case_exact))
	e << scim_entry('mutability', jnode_str(a.mutability))
	e << scim_entry('returned', jnode_str(a.returned))
	e << scim_entry('uniqueness', jnode_str(a.uniqueness))
	if a.canonical.len > 0 {
		e << scim_entry('canonicalValues', scim_str_arr(a.canonical))
	}
	if a.subs.len > 0 {
		mut subs := []cx.Node{}
		for s in a.subs {
			subs << scim_attr_to_node(s)
		}
		e << scim_entry('subAttributes', json_arr(subs))
	}
	return json_map(e)
}

fn scim_schema_to_node(s ScimSchema, base_url string) cx.Node {
	mut attrs := []cx.Node{}
	for a in s.attrs {
		attrs << scim_attr_to_node(a)
	}
	loc := if base_url == '' { '' } else { '${base_url}/Schemas/${s.id}' }
	return json_map([
		scim_entry('id', jnode_str(s.id)),
		scim_entry('name', jnode_str(s.name)),
		scim_entry('attributes', json_arr(attrs)),
		scim_entry('meta', scim_meta('Schema', loc)),
	])
}

fn scim_do_schemas(opts_n cx.Node) cx.Node {
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/schemas: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:schemas]', opts_n, scim_schemas_opt_keys) {
		return oerr
	}
	schemas := scim_schemas_from_opts(opts_n) or {
		return mk_err(scim_err_arg, 'scim/schemas: opts.schemas must be a sequence of schema maps')
	}
	base_url := scim_opt_str(opts_n, 'base-url', '')
	mut out := []cx.Node{}
	for s in schemas {
		out << scim_schema_to_node(s, base_url)
	}
	return json_seq(out)
}

fn scim_resource_type_node(id string, endpoint string, schema string, exts []string, base_url string) cx.Node {
	mut e := []cx.MapEntry{}
	e << scim_entry('schemas', scim_str_arr([scim_urn_resourcetype]))
	e << scim_entry('id', jnode_str(id))
	e << scim_entry('name', jnode_str(id))
	e << scim_entry('endpoint', jnode_str(endpoint))
	e << scim_entry('schema', jnode_str(schema))
	if exts.len > 0 {
		mut xs := []cx.Node{}
		for x in exts {
			xs << json_map([
				scim_entry('schema', jnode_str(x)),
				scim_entry('required', json_bool(false)),
			])
		}
		e << scim_entry('schemaExtensions', json_arr(xs))
	}
	loc := if base_url == '' { '' } else { '${base_url}/ResourceTypes/${id}' }
	e << scim_entry('meta', scim_meta('ResourceType', loc))
	return json_map(e)
}

fn scim_do_resource_types(opts_n cx.Node) cx.Node {
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/resource-types: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:resource-types]', opts_n, scim_discovery_opt_keys) {
		return oerr
	}
	base_url := scim_opt_str(opts_n, 'base-url', '')
	return json_seq([
		scim_resource_type_node('User', '/Users', scim_urn_user, [scim_urn_enterprise], base_url),
		scim_resource_type_node('Group', '/Groups', scim_urn_group, [], base_url),
	])
}

fn scim_supported(flag bool) cx.Node {
	return json_map([scim_entry('supported', json_bool(flag))])
}

// scim_do_spc TELLS THE TRUTH ABOUT THIS MODULE. bulk and sort are out
// (RULED: C-2) and the document says so, so a client never discovers it
// by failing — declining in the document the RFC provides FOR declining
// beats declining at the route.
fn scim_do_spc(opts_n cx.Node) cx.Node {
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/service-provider-config: opts must be a map')
	}
	if scim_opt_key(opts_n, 'etag') or { '' } != '' {
		// `etag` WAS an opt — a claim a deployment could switch on with
		// nothing behind it (#1406). It is unconditional now, and the
		// dead opt is REFUSED rather than ignored so a deployment that
		// was setting it learns the answer changed here rather than from
		// an IdP (RULED: 1406-b).
		return mk_err(scim_err_arg,
			'scim/service-provider-config: `etag` is no longer an option — `meta.version` is a strong ETag and support is unconditional (RULED: 1406-b)')
	}
	if oerr := scim_opts_check('[\$scim:service-provider-config]', opts_n, scim_spc_opt_keys) {
		return oerr
	}
	base_url := scim_opt_str(opts_n, 'base-url', '')
	doc_uri := scim_opt_str(opts_n, 'documentation-uri', '')
	max_results := scim_opt_int(opts_n, 'max-results', 200)
	mut e := []cx.MapEntry{}
	e << scim_entry('schemas', scim_str_arr([scim_urn_spc]))
	if doc_uri != '' {
		e << scim_entry('documentationUri', jnode_str(doc_uri))
	}
	e << scim_entry('patch', scim_supported(true))
	e << scim_entry('bulk', json_map([
		scim_entry('supported', json_bool(false)),
		scim_entry('maxOperations', json_int(0)),
		scim_entry('maxPayloadSize', json_int(0)),
	]))
	e << scim_entry('filter', json_map([
		scim_entry('supported', json_bool(true)),
		scim_entry('maxResults', json_int(max_results)),
	]))
	e << scim_entry('changePassword', scim_supported(scim_opt_bool(opts_n, 'change-password', false)))
	e << scim_entry('sort', scim_supported(false))
	// TRUE, and no longer an opt: `meta.version`, `If-Match` and
	// `If-None-Match` are real (RULED: 1406-b). The document advertises no
	// DELETE of any spelling — the RFC gives it no capability key, and
	// v0.18 does not offer it (RULED: 1406-a).
	e << scim_entry('etag', scim_supported(true))
	if schemes := scim_opt_get(opts_n, 'authentication-schemes') {
		e << scim_entry('authenticationSchemes', schemes)
	} else {
		// The default is truthful rather than empty: C-5 sends bearer-token
		// verification to crypto §3.10, which is exactly this scheme.
		e << scim_entry('authenticationSchemes', json_arr([
			json_map([
				scim_entry('type', jnode_str('oauthbearertoken')),
				scim_entry('name', jnode_str('OAuth Bearer Token')),
				scim_entry('description', jnode_str('Authentication scheme using the OAuth Bearer Token Standard')),
				scim_entry('specUri', jnode_str('http://www.rfc-editor.org/info/rfc6750')),
				scim_entry('primary', json_bool(true)),
			]),
		]))
	}
	loc := if base_url == '' { '' } else { '${base_url}/ServiceProviderConfig' }
	e << scim_entry('meta', scim_meta('ServiceProviderConfig', loc))
	return json_map(e)
}

// scim_list_opts_check REFUSES an option this verb does not know, rather
// than ignoring it (RULED: 1406-b). Ignoring is how #1406 happened: an
// unrecognised `count` was accepted in silence and the pager paged
// nothing. The #1100 split puts it on the CX CALLER (5607) — the key was
// chosen in the feature, not sent by the IdP.
const scim_list_opt_keys = ['start-index', 'count', 'total-results', 'max-results',
	'attributes', 'excluded-attributes', 'schemas']

fn scim_list_opts_check(opts cx.Node) ?cx.Node {
	return scim_opts_check('[\$scim:list-response]', opts, scim_list_opt_keys)
}

// The closed option key sets of every other scim verb that takes `opts`
// (README §4.1, cx-private#1812, case scim-107; RULED: GAPS-1): each is the
// keys the verb's code reads plus the keys scim.md documents for it (§2.3
// `schemas`; §3.2 stamp/precondition/if-match; §6 the discovery triple's
// `base-url`, `documentation-uri`, `max-results`, `authentication-schemes`).
// `delete` reads no key at all. `etag` stays refused by its own message in
// service-provider-config (RULED: 1406-b) before this check runs.
const scim_match_opt_keys = ['schemas']
const scim_patch_opt_keys = ['schemas', 'if-match']
const scim_validate_opt_keys = ['schemas']
const scim_discovery_opt_keys = ['base-url', 'documentation-uri', 'max-results',
	'authentication-schemes']
const scim_schemas_opt_keys = ['schemas', 'base-url', 'documentation-uri', 'max-results',
	'authentication-schemes']
const scim_spc_opt_keys = ['base-url', 'documentation-uri', 'max-results', 'authentication-schemes',
	'change-password']
const scim_project_opt_keys = ['schemas', 'attributes', 'excluded-attributes']
const scim_stamp_opt_keys = ['resource-type', 'base-url', 'created', 'last-modified', 'location']
const scim_precondition_opt_keys = ['if-match', 'if-none-match']

// scim_opts_check refuses (CXER5607 — the key was chosen by the CX caller,
// not sent by the IdP) the first opts key whose wire-fold (case AND
// hyphen/camel, §2 RULED: 1406-b — `startIndex` is `start-index`) is not the
// fold of a key the verb takes, naming the verb, the key and the keys taken.
// Every entry counts, a declaration-only one included.
fn scim_opts_check(verb string, opts cx.Node, keys []string) ?cx.Node {
	mut known := []string{}
	for k in keys {
		known << scim_opt_fold(k)
	}
	for k in opts_keys(opts) {
		if scim_opt_fold(k) !in known {
			return mk_err(scim_err_arg, '${opts_unknown_msg(verb, k, keys)} (keys fold case and hyphen/camel: `startIndex` is `start-index`)')
		}
	}
	return none
}

fn scim_do_list_response(res_n cx.Node, opts_n cx.Node) cx.Node {
	if !scim_is_arr(res_n) {
		return mk_err(scim_err_arg, 'scim/list-response: resources must be a sequence')
	}
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/list-response: opts must be a map')
	}
	if oerr := scim_list_opts_check(opts_n) {
		return oerr
	}
	all := scim_items(res_n)
	// RFC 7644 §3.4.2.4 pagination, read in the spellings the wire
	// actually uses (RULED: 1406-b). `count` is what makes the envelope
	// SLICE: with it, the sequence handed in is the WHOLE result set and
	// `startIndex` is a 1-based offset into it; without it the sequence
	// IS the page the store already cut, and `totalResults` is the store's
	// own total. Both modes are real — a store that paginates in SQL uses
	// the second, one that holds the set in hand uses the first — and
	// guessing between them is what the explicit `count` removes.
	max_results := scim_opt_int(opts_n, 'max-results', 200)
	mut start := scim_opt_int(opts_n, 'start-index', 1)
	if start < 1 {
		start = 1 // RFC 7644 §3.4.2.4: a value less than 1 is 1.
	}
	mut raw := all.clone()
	total_default := i64(all.len)
	if scim_opt_key(opts_n, 'count') or { '' } != '' {
		mut count := scim_opt_int(opts_n, 'count', 0)
		if count < 0 {
			count = 0 // §3.4.2.4: a negative value is 0.
		}
		if count > max_results {
			// The document advertises `filter.maxResults`; exceeding it
			// would make that advertisement untrue.
			count = max_results
		}
		mut lo := int(start - 1)
		if lo > all.len {
			lo = all.len
		}
		mut hi := lo + int(count)
		if hi > all.len {
			hi = all.len
		}
		raw = all[lo..hi]
	}
	// RFC 7644 §3.9 applies to a ListResponse exactly as it does to a
	// single resource, and the `never` rule applies whether or not the
	// client narrowed anything: a PAGE of users must not carry
	// `password` either (RULED: 1103-a). Projecting here rather than
	// leaving it to the caller is deliberate — this is the surface a
	// deployment is most likely to forget, and forgetting it is the
	// exact leak spec §9 named.
	plan, perr := scim_proj_plan(opts_n, 'scim/list-response')
	if is_err_node(perr) {
		return perr
	}
	mut items := []cx.Node{}
	for it in raw {
		if !scim_is_map(it) {
			items << it
			continue
		}
		p := scim_project_resource(it, plan, 'scim/list-response')
		if is_err_node(p) {
			return p
		}
		items << p
	}
	// The STORE paginated; the envelope must report ITS total, not the
	// page length, or a client stops after the first page.
	total := scim_opt_int(opts_n, 'total-results', total_default)
	return json_map([
		scim_entry('schemas', scim_str_arr([scim_urn_listresponse])),
		scim_entry('totalResults', json_int(total)),
		scim_entry('itemsPerPage', json_int(i64(items.len))),
		scim_entry('startIndex', json_int(start)),
		scim_entry('Resources', json_arr(items)),
	])
}

// ── attribute projection — RFC 7644 §3.9 (RULED: 1103-a) ────────────────────
//
// §3.9 lets a client narrow what a response carries, and RFC 7643 §7's
// `returned` characteristic decides what the narrowing may touch:
// `always` survives any exclusion, `never` survives any request,
// `default` is in the base set, `request` is out of it until asked for.
//
// The security half is `never`. Core `password` is `returned: never`, so
// a feature that echoes a patched resource straight back to the IdP leaks
// the credential — spec §9 said so out loud for as long as C-2a held this
// out of v1, and closing it is what 1103-a rules in.
//
// Schema-driven like the rest of the module (RULED: C-6): a deployment's
// own extension supplies its schema in `opts` and is projected correctly
// with no patch here.

// ScimSel is one entry of an `attributes` / `excluded-attributes` list —
// `[urn ":"] ATTRNAME ["." SUBATTR]` in RFC 7644 §3.10 notation.
struct ScimSel {
	urn  string
	name string
	sub  string
}

// ScimProjPlan is the request half of a projection, parsed ONCE. The
// schema half is per-resource, because the schemas in play are the ones
// the resource declares (spec §2.3).
struct ScimProjPlan {
	schemas   []ScimSchema
	sels      []ScimSel
	requested bool
}

fn scim_sel_image(s ScimSel) string {
	mut out := s.name
	if s.sub != '' {
		out = '${out}.${s.sub}'
	}
	if s.urn != '' {
		out = '${s.urn}:${out}'
	}
	return out
}

// scim_sel_tokens reads an attribute-list option: a sequence of strings,
// or the ONE comma-separated string a query parameter actually arrives
// as. Both, because the module's rule is that nothing is translated
// between the wire and these verbs. `none` is the CX caller's fault
// (5607) — a value that is not a string list at all.
fn scim_sel_tokens(opts cx.Node, key string) ?[]string {
	n := scim_opt_get(opts, key) or { return []string{} }
	if scim_is_null(n) {
		return []string{}
	}
	if scim_is_arr(n) {
		mut out := []string{}
		for it in scim_items(n) {
			out << scim_str(it) or { return none }
		}
		return out
	}
	s := scim_str(n) or { return none }
	if s.trim_space() == '' {
		return []string{}
	}
	mut out := []string{}
	for part in s.split(',') {
		out << part
	}
	return out
}

// scim_parse_sels turns tokens into selectors. A token that is not an
// attribute name in §3.10 notation is the IdP's fault (5600): the list
// arrives on the query string. Returns the module's no-refusal sentinel
// alongside the selectors, the way scim_validate_map does.
fn scim_parse_sels(toks []string, verb string) ([]ScimSel, cx.Node) {
	mut out := []ScimSel{}
	for t in toks {
		tt := t.trim_space()
		if tt == '' {
			return out, mk_err(scim_err_syntax,
				'${verb}: the attribute list has an empty entry (RFC 7644 §3.9)')
		}
		if tt.contains('[') || tt.contains(']') {
			// §3.9 takes attribute NAMES. A value filter is §3.5.2 PATCH
			// path syntax and selects MEMBERS, not attributes; admitting
			// one here would answer a narrower question than the client
			// asked and call it the same answer.
			return out, mk_err(scim_err_syntax,
				'${verb}: "${tt}" is a value-filter path — an attribute list takes attribute names (RFC 7644 §3.9)')
		}
		urn, name, sub := scim_split_attr_path(tt)
		if name == '' || sub.contains('.') {
			// SCIM nests exactly one level (RFC 7643 §2.3): there are no
			// sub-sub-attributes, so `a.b.c` cannot address anything.
			return out, mk_err(scim_err_syntax,
				'${verb}: "${tt}" is not an attribute name in RFC 7644 §3.10 notation')
		}
		out << ScimSel{
			urn:  urn
			name: name
			sub:  sub
		}
	}
	return out, cx.mk_text_node(cx.TextNode{})
}

// scim_proj_plan parses the two §3.9 options. Neither present is not a
// special case: `requested` false over an empty selector list IS the
// default set, so the `never` and `request` rules still fire and nothing
// else narrows.
fn scim_proj_plan(opts_n cx.Node, verb string) (ScimProjPlan, cx.Node) {
	plan := ScimProjPlan{}
	all := scim_schemas_from_opts(opts_n) or {
		return plan, mk_err(scim_err_arg, '${verb}: opts.schemas must be a sequence of schema maps')
	}
	inc_toks := scim_sel_tokens(opts_n, 'attributes') or {
		return plan, mk_err(scim_err_arg,
			'${verb}: opts.attributes must be a string or a sequence of strings')
	}
	exc_toks := scim_sel_tokens(opts_n, 'excluded-attributes') or {
		return plan, mk_err(scim_err_arg,
			'${verb}: opts.excluded-attributes must be a string or a sequence of strings')
	}
	if inc_toks.len > 0 && exc_toks.len > 0 {
		// RFC 7644 §3.9 makes the two MUTUALLY EXCLUSIVE. Honouring one
		// and dropping the other would answer a question nobody asked.
		return plan, mk_err(scim_err_syntax,
			'${verb}: `attributes` and `excluded-attributes` are mutually exclusive (RFC 7644 §3.9)')
	}
	requested := inc_toks.len > 0
	toks := if requested { inc_toks } else { exc_toks }
	sels, serr := scim_parse_sels(toks, verb)
	if is_err_node(serr) {
		return plan, serr
	}
	return ScimProjPlan{
		schemas:   all
		sels:      sels
		requested: requested
	}, cx.mk_text_node(cx.TextNode{})
}

// scim_sels_for returns the selectors naming one attribute.
fn scim_sels_for(sels []ScimSel, urn string, name string) []ScimSel {
	ln := name.to_lower()
	lu := urn.to_lower()
	mut out := []ScimSel{}
	for s in sels {
		if s.name.to_lower() != ln {
			continue
		}
		// A URN-qualified selector must name the schema the attribute
		// resolved in — EXCEPT for a common attribute (RFC 7643 §3.1),
		// which is defined once for every resource and so is legitimately
		// written under any schema's URN.
		if s.urn != '' && lu != '' && s.urn.to_lower() != lu {
			continue
		}
		out << s
	}
	return out
}

fn scim_sub_names(sels []ScimSel) []string {
	mut out := []string{}
	for s in sels {
		if s.sub != '' {
			out << s.sub
		}
	}
	return out
}

fn scim_name_in(names []string, k string) bool {
	lk := k.to_lower()
	for n in names {
		if n.to_lower() == lk {
			return true
		}
	}
	return false
}

// scim_project_subs narrows ONE complex value to the sub-attributes that
// survive — the same four `returned` rules, one level down. `named` is
// the requested set when `requested`, and the excluded set otherwise.
fn scim_project_subs(v cx.Node, subs []ScimAttr, named []string, requested bool) cx.Node {
	mut out := scim_empty_map()
	for k in scim_map_keys(v) {
		val := scim_map_get(v, k) or { continue }
		hit := scim_name_in(named, k)
		sa := scim_find_attr(subs, k) or {
			// a sub-attribute no schema describes: nothing marks it
			// `never`, so the default set keeps it and an explicit
			// request that did not name it drops it. Refusing is
			// `validate`'s job (§6), not a second validator hiding
			// inside the projector.
			if requested && !hit {
				continue
			}
			out = scim_map_set(out, k, val)
			continue
		}
		if sa.returned == 'never' {
			continue
		}
		if sa.returned == 'always' {
			out = scim_map_set(out, k, val)
			continue
		}
		if requested {
			if !hit {
				continue
			}
		} else {
			if sa.returned == 'request' {
				continue
			}
			if hit {
				continue
			}
		}
		out = scim_map_set(out, k, val)
	}
	return out
}

// scim_project_members applies sub-attribute projection to every member
// of a multi-valued attribute. A member that keeps nothing is dropped —
// an array of empty objects is not a narrower answer, it is a wrong one.
fn scim_project_members(v cx.Node, subs []ScimAttr, named []string, requested bool) cx.Node {
	mut out := []cx.Node{}
	for m in scim_items(v) {
		if !scim_is_map(m) {
			out << m
			continue
		}
		p := scim_project_subs(m, subs, named, requested)
		if scim_map_keys(m).len > 0 && scim_map_keys(p).len == 0 {
			continue
		}
		out << p
	}
	return json_arr(out)
}

// scim_project_attr applies §3.9 to ONE attribute. The `returned`
// characteristic is read FIRST, because it outranks the request in both
// directions; only then does the request narrow anything.
fn scim_project_attr(a ScimAttr, v cx.Node, urn string, sels []ScimSel, requested bool) (cx.Node, bool) {
	// The security half: `never` leaves no response, whatever the request
	// says. This is spec §9's hazard, closed.
	if a.returned == 'never' {
		return v, false
	}
	// `always` needs no request and survives any exclusion.
	if a.returned == 'always' {
		return v, true
	}
	mine := scim_sels_for(sels, urn, a.name)
	mut bare := false
	for s in mine {
		if s.sub == '' {
			bare = true
		}
	}
	if requested {
		if mine.len == 0 {
			return v, false
		}
	} else {
		// `request` is honoured at whatever level it is declared: an
		// attribute marked `request` is returned only when a selector
		// names it, so it is out of the default set.
		if a.returned == 'request' {
			return v, false
		}
		if bare {
			return v, false
		}
	}
	if a.subs.len == 0 {
		return v, true
	}
	// A complex attribute requested by BARE name keeps its whole default
	// sub-set; requested with sub-names it keeps only those. In the
	// default set the sub-names are the EXCLUDED ones.
	sub_requested := requested && !bare
	named := scim_sub_names(mine)
	if a.multi {
		if !scim_is_arr(v) {
			return v, true
		}
		p := scim_project_members(v, a.subs, named, sub_requested)
		if scim_items(v).len > 0 && scim_items(p).len == 0 {
			return v, false
		}
		return p, true
	}
	if !scim_is_map(v) {
		return v, true
	}
	p := scim_project_subs(v, a.subs, named, sub_requested)
	if scim_map_keys(v).len > 0 && scim_map_keys(p).len == 0 {
		return v, false
	}
	return p, true
}

// scim_project_ext narrows an extension's URN-keyed container against
// that extension's own attribute set.
fn scim_project_ext(m cx.Node, sch ScimSchema, sels []ScimSel, requested bool) cx.Node {
	mut out := scim_empty_map()
	for k in scim_map_keys(m) {
		v := scim_map_get(m, k) or { continue }
		a := scim_find_attr(sch.attrs, k) or {
			if requested && scim_sels_for(sels, sch.id, k).len == 0 {
				continue
			}
			out = scim_map_set(out, k, v)
			continue
		}
		kept, keep := scim_project_attr(a, v, sch.id, sels, requested)
		if !keep {
			continue
		}
		out = scim_map_set(out, k, kept)
	}
	return out
}

// scim_project_top is the top-level walk. RFC 7643 §3 puts the base
// schema's attributes at the top level and every extension's under its
// own URN key, so a top-level key is one of three things: an extension
// container, an attribute of a schema in play, or a key no schema
// describes.
fn scim_project_top(res cx.Node, all []ScimSchema, declared []string, sels []ScimSel, requested bool) cx.Node {
	mut out := scim_empty_map()
	for k in scim_map_keys(res) {
		v := scim_map_get(res, k) or { continue }
		if sch := scim_find_schema(all, k) {
			if !scim_is_map(v) {
				out = scim_map_set(out, k, v)
				continue
			}
			inner := scim_project_ext(v, sch, sels, requested)
			if scim_map_keys(v).len > 0 && scim_map_keys(inner).len == 0 {
				continue
			}
			out = scim_map_set(out, k, inner)
			continue
		}
		r := scim_resolve(all, declared, '', k, '') or {
			if requested && scim_sels_for(sels, '', k).len == 0 {
				continue
			}
			out = scim_map_set(out, k, v)
			continue
		}
		kept, keep := scim_project_attr(r.attr, v, r.urn, sels, requested)
		if !keep {
			continue
		}
		out = scim_map_set(out, k, kept)
	}
	return out
}

// scim_project_resource applies a parsed plan to one resource. Selector
// resolution is per-RESOURCE because the schemas in play are the ones the
// resource declares: a name every requested resource carries and this one
// does not is still the sender addressing nothing here.
fn scim_project_resource(res cx.Node, p ScimProjPlan, verb string) cx.Node {
	declared := scim_resource_schemas(res)
	for s in p.sels {
		scim_resolve(p.schemas, declared, s.urn, s.name, s.sub) or {
			// 5602 is the code for a path that addresses nothing
			// addressable (§7). Silently returning only the `always`
			// attributes for a misspelled name would look like data loss
			// to the client and like success to the deployment.
			return mk_err(scim_err_path,
				'${verb}: "${scim_sel_image(s)}" addresses no attribute in the schemas in play')
		}
	}
	return scim_project_top(res, p.schemas, declared, p.sels, p.requested)
}

fn scim_do_project(res_n cx.Node, opts_n cx.Node) cx.Node {
	if !scim_is_map(res_n) {
		return mk_err(scim_err_arg, 'scim/project: the resource must be a map')
	}
	if !scim_is_map(opts_n) {
		return mk_err(scim_err_arg, 'scim/project: opts must be a map')
	}
	if oerr := scim_opts_check('[\$scim:project]', opts_n, scim_project_opt_keys) {
		return oerr
	}
	plan, perr := scim_proj_plan(opts_n, 'scim/project')
	if is_err_node(perr) {
		return perr
	}
	return scim_project_resource(res_n, plan, 'scim/project')
}

// ── the wire error object (RULED: C-8) ──────────────────────────────────────

// scim_scimtype_of maps a band code to RFC 7644 §3.12's scimType and HTTP
// status. 501 has NO scimType in the RFC, so none is invented: the absent
// key is the honest answer (#584), where an empty string would claim a
// scimType that does not exist.
fn scim_scimtype_of(err_code string) (string, string) {
	return match err_code {
		scim_err_syntax { 'invalidSyntax', '400' }
		scim_err_filter { 'invalidFilter', '400' }
		scim_err_path { 'invalidPath', '400' }
		scim_err_no_target { 'noTarget', '400' }
		scim_err_value { 'invalidValue', '400' }
		scim_err_mutability { 'mutability', '400' }
		scim_err_unsupported { '', '501' }
		scim_err_arg { '', '500' }
		// RFC 7644 §3.12 assigns 412 no scimType, so none is invented
		// (#584) — the absent key is the honest answer.
		scim_err_precondition { '', '412' }
		else { '', '' }
	}
}

// scim_do_error takes the CODE and DETAIL, not the `[err]` value itself.
//
// That is not a preference — an err in call-argument position PROPAGATES
// (measured), so `[$scim:error $e]` would return the err rather than
// project it, and the verb could never run. Attribute reads off a
// captured err do NOT propagate (the documented escape), so the caller
// writes `[$scim:error $e@code $e@message]` and the two strings arrive
// intact. Same information, a shape the language can actually carry.
fn scim_do_error(code_n cx.Node, detail_n cx.Node) cx.Node {
	err_code := scim_str(code_n) or {
		return mk_err(scim_err_arg, 'scim/error: the code must be a string (pass $e@code)')
	}
	detail := scim_str(detail_n) or {
		return mk_err(scim_err_arg, 'scim/error: the detail must be a string (pass $e@message)')
	}
	scim_type, status := scim_scimtype_of(err_code)
	if status == '' {
		// A code outside CXER5600-5699 is REFUSED rather than laundered
		// into a generic 500: what a feature's own failure means on the
		// wire is the feature's decision, and a module that guessed would
		// leak an internal message to an IdP.
		return mk_err(scim_err_arg,
			'scim/error: "${err_code}" is outside the cx-stdlib/scim band (CXER5600-5699) — build the SCIM error object for your own failures deliberately')
	}
	mut e := []cx.MapEntry{}
	e << scim_entry('schemas', scim_str_arr([scim_urn_error]))
	if scim_type != '' {
		e << scim_entry('scimType', jnode_str(scim_type))
	}
	e << scim_entry('detail', jnode_str(detail))
	// `status` is a STRING per RFC 7644 §3.12. A numeric status is the
	// single most common shape error in SCIM implementations.
	e << scim_entry('status', jnode_str(status))
	return json_map(e)
}
