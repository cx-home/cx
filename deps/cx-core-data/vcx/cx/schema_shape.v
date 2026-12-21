module cx

// schema_shape.v — the VALUE shapes of a schema (cx-private#697, RULED:
// STREAM-1; schema.md §2 value-rooted documents, §4 `[record …]`, §6.1
// `[rows …]`).
//
// A body / item type text — `int`, `[list T]`, `[seq T]`, `[map K V]`,
// `[or T…]`, `[record [field NAME::T CLAUSE…]…]` — is read into a ShapeNode
// once and a value is checked against it recursively. This is the reader the
// three value positions share: the whole value of a value-rooted document,
// each row of a table-bearing element, and a record anywhere a container item
// or a body names one. The element-body paths (validate_container_body,
// validate_algebraic_body) keep their own readers; a record reached from them
// hands its text here.
//
// Codes are the element vocabulary's, by analogy: a value outside its shape
// is S005, a `[req]` field absent is S002, a field the record does not declare
// is S012 under strict/closed mode (admitted in open, schema.md §9), an
// `[enum]` miss is S007.

@[heap]
struct ShapeNode {
mut:
	kind      string // scalar kind name | 'list' | 'seq' | 'map' | 'or' | 'record' | 'any'
	item      &ShapeNode = unsafe { nil } // list / seq item, map value
	key_kind  string     // map key kind
	members   []&ShapeNode // or
	fields    []ShapeField  // record, declaration order
}

struct ShapeField {
	name      string
	shape     &ShapeNode = unsafe { nil }
	required  bool
	enum_vals []string
}

// parse_shape_text reads one type text into a ShapeNode. An unreadable
// composite reads as `any` — the loader's S009 checks own malformity; this
// reader never invents a refusal the schema did not write.
fn parse_shape_text(text string) &ShapeNode {
	t := text.trim_space()
	if !(t.starts_with('[') && t.ends_with(']') && t.len >= 2) {
		if t == '' {
			return &ShapeNode{
				kind: 'any'
			}
		}
		return &ShapeNode{
			kind: t
		}
	}
	toks := split_ws_quote_bracket(t[1..t.len - 1].trim_space())
	if toks.len == 0 {
		return &ShapeNode{
			kind: 'any'
		}
	}
	match toks[0] {
		'list', 'seq' {
			return &ShapeNode{
				kind: toks[0]
				item: parse_shape_text(toks[1..].join(' '))
			}
		}
		'map' {
			if toks.len < 3 {
				return &ShapeNode{
					kind: 'any'
				}
			}
			return &ShapeNode{
				kind:     'map'
				key_kind: toks[1]
				item:     parse_shape_text(toks[2..].join(' '))
			}
		}
		'or' {
			mut ms := []&ShapeNode{}
			for m in toks[1..] {
				ms << parse_shape_text(m)
			}
			return &ShapeNode{
				kind:    'or'
				members: ms
			}
		}
		'record' {
			mut fs := []ShapeField{}
			for f in toks[1..] {
				if sf := parse_shape_field(f) {
					fs << sf
				}
			}
			return &ShapeNode{
				kind:   'record'
				fields: fs
			}
		}
		else {
			return &ShapeNode{
				kind: 'any'
			}
		}
	}
}

// parse_shape_field reads `[field NAME::T CLAUSE…]`.
fn parse_shape_field(text string) ?ShapeField {
	t := text.trim_space()
	if !(t.starts_with('[') && t.ends_with(']')) {
		return none
	}
	toks := split_ws_quote_bracket(t[1..t.len - 1].trim_space())
	if toks.len < 2 || toks[0] != 'field' {
		return none
	}
	head := toks[1]
	mut name := head
	mut typ := ''
	if i := head.index('::') {
		name = head[..i]
		typ = head[i + 2..]
	}
	name = shape_unquote(name)
	mut required := true
	mut enum_vals := []string{}
	for c in toks[2..] {
		ct := c.trim_space()
		if ct == '[opt]' {
			required = false
		} else if ct == '[req]' {
			required = true
		} else if ct.starts_with('[enum') && ct.ends_with(']') {
			for m in split_ws_quote_bracket(ct[5..ct.len - 1].trim_space()) {
				enum_vals << shape_unquote(m)
			}
		}
	}
	return ShapeField{
		name:      name
		shape:     parse_shape_text(typ)
		required:  required
		enum_vals: enum_vals
	}
}

fn shape_unquote(s string) string {
	if s.len >= 2 && ((s[0] == `'` && s[s.len - 1] == `'`) || (s[0] == `"` && s[s.len - 1] == `"`)) {
		return s[1..s.len - 1]
	}
	return s
}

// shape_text_is_value_shape reports whether a declared body text is one this
// module reads (a record, or a container / union that may hold one).
fn shape_text_names_record(text string) bool {
	return text.contains('[record')
}

// validate_value_shape checks `n` against `sh`; `path` names the position
// in diagnostics (`body of <document>.addr.zip`).
fn validate_value_shape(path string, sh &ShapeNode, n Node, mode SchemaMode, mut diags []Diagnostic) {
	match sh.kind {
		'any', '' {
			return
		}
		'list', 'seq' {
			ok := if sh.kind == 'list' { n.is_array_node() } else { n.is_sequence_node() }
			if !ok {
				diags << Diagnostic{
					code:    'S005'
					message: '${path}: declared [${sh.kind} …], got :${shape_node_kind(n)}'
				}
				return
			}
			items := if sh.kind == 'list' { n.array_node().items } else { n.sequence_node().items }
			for i, it in items {
				validate_value_shape('${path}[${i}]', sh.item, it, mode, mut diags)
			}
		}
		'map' {
			if !n.is_map_node() {
				diags << Diagnostic{
					code:    'S005'
					message: '${path}: declared [map ${sh.key_kind} …], got :${shape_node_kind(n)}'
				}
				return
			}
			for i, e in n.map_node().entries() {
				if !e.is_compound() && sh.key_kind != 'any'
					&& !scalar_value_matches_type(e.key_value, sh.key_kind) {
					diags << Diagnostic{
						code:    'S005'
						message: '${path}.key[${i}]: type mismatch (declared key :${sh.key_kind}, got :${e.key_kind()})'
					}
				}
				validate_value_shape('${path}[${i}]', sh.item, e.value, mode, mut diags)
			}
		}
		'or' {
			for m in sh.members {
				mut scratch := []Diagnostic{}
				validate_value_shape(path, m, n, mode, mut scratch)
				if scratch.len == 0 {
					return
				}
			}
			diags << Diagnostic{
				code:    'S005'
				message: '${path}: value :${shape_node_kind(n)} matches no member of the declared [or …]'
			}
		}
		'record' {
			validate_record_shape(path, sh, n, mode, mut diags)
		}
		else {
			if sh.kind == 'elem' {
				if !n.is_element() {
					diags << Diagnostic{
						code:    'S005'
						message: '${path}: declared :elem, got :${shape_node_kind(n)}'
					}
				}
				return
			}
			if sh.kind == 'scalar' {
				if node_as_scalar(n) == none {
					diags << Diagnostic{
						code:    'S005'
						message: '${path}: declared :scalar, got :${shape_node_kind(n)}'
					}
				}
				return
			}
			sv := node_as_scalar(n) or {
				diags << Diagnostic{
					code:    'S005'
					message: '${path}: declared :${sh.kind}, got :${shape_node_kind(n)}'
				}
				return
			}
			kind := shape_node_kind(n)
			if !scalar_value_matches_type_kinded(sv, kind, sh.kind) {
				diags << Diagnostic{
					code:    'S005'
					message: '${path}: type mismatch (declared :${sh.kind}, got :${kind} = ${sv_spell(sv, kind)})'
				}
			}
		}
	}
}

fn validate_record_shape(path string, sh &ShapeNode, n Node, mode SchemaMode, mut diags []Diagnostic) {
	if !n.is_map_node() {
		diags << Diagnostic{
			code:    'S005'
			message: '${path}: declared [record …], got :${shape_node_kind(n)}'
		}
		return
	}
	entries := n.map_node().entries()
	mut by_name := map[string]int{}
	for i, e in entries {
		if !e.is_compound() {
			by_name[scalar_value_str(e.key_value)] = i
		}
	}
	mut declared := map[string]bool{}
	for f in sh.fields {
		declared[f.name] = true
		idx := by_name[f.name] or {
			if f.required {
				diags << Diagnostic{
					code:    'S002'
					message: '${path}: missing required field `${f.name}`'
				}
			}
			continue
		}
		v := entries[idx].value
		validate_value_shape('${path}.${f.name}', f.shape, v, mode, mut diags)
		if f.enum_vals.len > 0 {
			if sv := node_as_scalar(v) {
				if !check_enum(sv, f.enum_vals) {
					diags << Diagnostic{
						code:    'S007'
						message: '${path}.${f.name}: value ${sv_spell(sv, shape_node_kind(v))} not in [enum ${f.enum_vals.join(' ')}]'
					}
				}
			}
		}
	}
	if sev := severity_for_unknown(mode) {
		for e in entries {
			k := if e.is_compound() { e.key_value.string_value() } else { scalar_value_str(e.key_value) }
			if k !in declared {
				diags << Diagnostic{
					code:     'S012'
					message:  '${path}: field `${k}` is not declared by the record'
					severity: sev
				}
			}
		}
	}
}

fn shape_node_kind(n Node) string {
	return match n.kind() {
		.scalar_node { scalar_type_name(n.scalar_node().data_type) }
		.text_node { 'string' }
		.array_node { 'list' }
		.sequence_node { 'seq' }
		.map_node { 'map' }
		.element { 'element' }
		else { 'other' }
	}
}

// table_row_node is row `r` of a table-bearing element as the Map from
// column name to cell (schema.md §6.1): a null cell is an ABSENT key; a cell
// of a typed column carries the column's kind.
fn table_row_node(td &TableData, r int) Node {
	mut entries := []MapEntry{}
	row := td.rows[r]
	for ci, col in td.cols {
		if ci >= row.len {
			break
		}
		c := row[ci]
		if c is NullValue {
			continue
		}
		mut node := table_cell_wire_node(c)
		if col.type_name != '' && c is string {
			if st := scalar_type_from_name(col.type_name) {
				if st != .string_type {
					node = mk_scalar(st, sv_string(c))
				}
			}
		}
		entries << mk_entry(col.name, node)
	}
	return mk_map(entries)
}

// validate_table_rows applies a type's `[rows T]` to a table-bearing element.
fn validate_table_rows(e Element, rows_text string, mode SchemaMode, mut diags []Diagnostic) {
	if isnil(e.table) {
		diags << Diagnostic{
			code:    'S005'
			message: 'body of <${e.name}>: declared [rows …] but the element carries no [table[…]] rows'
		}
		return
	}
	sh := parse_shape_text(rows_text)
	td := e.table
	for r in 0 .. td.rows.len {
		validate_value_shape('body of <${e.name}>[${r}]', sh, table_row_node(td, r), mode, mut
			diags)
	}
}
