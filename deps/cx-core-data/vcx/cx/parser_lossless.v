module cx


// ── Lossless structure import: the `$tag` envelope inverse ───────────────────
// (conversions.md §2.2.1 / §2.3.1 / §4.1 / §5.1, #475)
//
// apply_lossless_structure walks an imported value tree (the Map / Array /
// scalar model the JSON and YAML readers produce) and reconstructs every
// reserved protocol shape, UNCONDITIONALLY — `$`-envelopes and `cx:` carriers
// are CX's reserved conversion namespace on every read, exactly like the XML
// importer's reserved `cx:` markers and the `cx:type` sidecar
// (apply_cx_type_sidecar, which runs BEFORE this walk on the JSON path):
//
//   • a Map with `$tag` whose keys are all reserved      → Element (envelope)
//   • a single-entry Map `{"$doc": [ … ]}`               → DocumentNode
//   • single-entry Maps `{"cx:seq"|"cx:raw"|"cx:entity"}` → Sequence / RawText
//     / EntityRef
//   • a single-entry Map `{"cx:T": payload}` (typed carrier, §0.2)
//                                                        → typed ScalarNode
//   • a Map's `cx:key-type` sidecar (§0.2)               → re-typed entry keys
//   • `cx:k:`-prefixed Map keys (the reserved-key escape) → unescaped
//
// Shapes that don't validate exactly stay plain maps — reconstruction never
// guesses.

// apply_lossless_structure is the entry point; used by the JSON codec parse
// (vcx/code/stdlib_codec.v) and the YAML reader (parse_yaml).
//
// #1226 — the walk is IDENTITY-PRESERVING: a subtree carrying no reserved key
// anywhere below it (no `$…`, no `cx:…` — every shape this pass reconstructs
// is keyed in that namespace) and no element needing its body items or attr
// kinds normalized is returned as the very node that came in, allocating
// nothing (the RP-3 `flatten_node` rule). It used to rebuild every Map,
// Array and Element on the way out regardless — the second full copy of the
// parsed tree behind the 62× peak-RSS miss. Reconstructed subtrees are built
// exactly as before; only the untouched ones are now shared.
pub fn apply_lossless_structure(n Node) Node {
	out, _ := ll_walk(n)
	return out
}

// ll_walk returns (node, changed). `changed` is false iff the returned node IS
// the input: nothing reserved at this level, no child rewritten.
fn ll_walk(n Node) (Node, bool) {
	match n.kind() {
		.map_node {
			// a shaped map with no reserved key is read in place
			// (cx-private#1925): its keys are plain and shared, so the pass
			// can only rewrite its values — no entry view, and a new map only
			// when a value changed
			sh := n.map_shape_or_nil()
			if !isnil(sh) && !ll_keys_have_reserved(sh.keys) {
				vals, changed := ll_walk_items(n.map_shaped_vals(), false)
				if !changed {
					return n, false
				}
				return mk_shaped_map(sh, vals), true
			}
			mn := n.map_node()
			// bottom-up: reconstruct entry values first
			mut changed := false
			mut entries := []MapEntry{cap: mn.len()}
			for entry in mn.entries() {
				v2, ch := ll_walk(entry.value)
				if ch {
					changed = true
				}
				entries << MapEntry{
					key_type:  entry.key_type
					key_value: entry.key_value
					// a declared entry keeps its placeholder
					value:     if entry.is_decl() { entry.value } else { v2 }
				}
			}
			if !changed && !ll_map_has_reserved_key(mn) {
				return n, false
			}
			m := MapNode{
				...mn
				es: entries
			}
			if env := ll_envelope_to_element(m) {
				return env, true
			}
			if car := ll_carrier_to_node(m) {
				return car, true
			}
			return ll_plain_map(m), true
		}
		.array_node {
			a := n.array_node()
			items, changed := ll_walk_items(a.items, false)
			if !changed {
				return n, false
			}
			return mk_array_node(ArrayNode{
				...a
				items: items
			}), true
		}
		.sequence_node {
			s := n.sequence_node()
			items, changed := ll_walk_items(s.items, false)
			if !changed {
				return n, false
			}
			return mk_sequence_node(SequenceNode{
				...s
				items: items
			}), true
		}
		.element {
			// elements can pre-exist here (json.md §2 `named` subset built at
			// parse time) — their children may still hold carrier maps, and
			// their auto-typed attrs still need their kind names
			el := n.element()
			items, items_changed := ll_walk_items(el.items, true)
			attrs_changed := ll_attrs_need_kinds(el.attrs)
			if !items_changed && !attrs_changed {
				return n, false
			}
			mut e := Element{
				...el
				items: items
			}
			if attrs_changed {
				e.attrs = ll_normalize_attr_kinds(e.attrs)
			}
			return mk_element(e), true
		}
		else {}
	}
	return n, false
}

// ll_walk_items walks a node list (applying ll_body_item per item when
// `body` — the element arm's string-scalar → text rule); the returned list is
// the INPUT list (no copy) when nothing changed.
fn ll_walk_items(items []Node, body bool) ([]Node, bool) {
	mut changed := false
	mut out := []Node{}
	for i, it in items {
		v2, ch := ll_walk(it)
		mut v3 := v2
		mut item_changed := ch
		if body {
			v3 = ll_body_item(v2)
			if !item_changed && ll_body_item_rewrites(v2) {
				item_changed = true
			}
		}
		if item_changed && !changed {
			changed = true
			out = []Node{cap: items.len}
			out << items[..i]
		}
		if changed {
			out << v3
		}
	}
	if !changed {
		return items, false
	}
	return out, true
}

// ll_body_item_rewrites — does ll_body_item produce a different node for `n`?
// (a plain string scalar becomes a text node; everything else passes through)
fn ll_body_item_rewrites(n Node) bool {
	if n.is_scalar_node() {
		s := n.scalar_node()
		return s.data_type == .string_type && s.value.is_string()
	}
	return false
}

// ll_attrs_need_kinds — would ll_normalize_attr_kinds change these attrs?
// (an attribute with no ascribed type whose value is int / float / bool / null)
fn ll_attrs_need_kinds(attrs []Attribute) bool {
	for a in attrs {
		if _ := a.data_type() {
			continue
		}
		if a.value.kind() != .string_kind {
			return true
		}
	}
	return false
}

// ll_map_has_reserved_key — does this map carry a key in the reserved
// conversion namespace (`$…` or `cx:…`)? Every shape this pass reconstructs
// — the `$tag` envelope, `$doc`, the `cx:` carriers, `cx:key-type`,
// `cx:decl`, the `cx:k:` escape — is keyed there, so a map without one is
// returned by ll_plain_map exactly as it came in.
fn ll_map_has_reserved_key(mn MapNode) bool {
	return ll_keys_have_reserved(mn.entries())
}

fn ll_keys_have_reserved(entries []MapEntry) bool {
	for entry in entries {
		if k := ll_entry_key(entry) {
			if k.starts_with('\$') || k.starts_with('cx:') {
				return true
			}
		}
	}
	return false
}

// ll_entry_key returns a Map entry's key when it is a plain string key.
fn ll_entry_key(entry MapEntry) ?string {
	if entry.key_type != .string_type {
		return none
	}
	kv := entry.key_value
	if kv.is_string() {
		return kv.string_value()
	}
	return none
}

// ll_unescape_key strips one `cx:k:` reserved-key escape prefix (§2.2.1).
fn ll_unescape_key(k string) string {
	if k.starts_with('cx:k:') {
		return k['cx:k:'.len..]
	}
	return k
}

// ── envelope → Element ────────────────────────────────────────────────────────

// ll_envelope_to_element reconstructs an Element from a `$tag` envelope Map.
// none unless the shape validates exactly: string `$tag` present, every key
// reserved, and every present member well-formed.
fn ll_envelope_to_element(m MapNode) ?Node {
	mut tag := ''
	mut have_tag := false
	mut by_key := map[string]Node{}
	for entry in m.entries() {
		k := ll_entry_key(entry) or { return none }
		if k !in lossless_envelope_keys {
			return none
		}
		by_key[k] = entry.value
		if k == '\$tag' {
			tag = ll_string_of(entry.value) or { return none }
			have_tag = true
		}
	}
	if !have_tag || tag.len == 0 {
		return none
	}
	mut el := Element{
		name: tag
	}
	if v := by_key['\$anchor'] {
		el.set_anchor(ll_string_of(v) or { return none })
	}
	if v := by_key['\$merge'] {
		el.set_merge(ll_string_of(v) or { return none })
	}
	if v := by_key['\$id'] {
		el.set_id(ll_string_of(v) or { return none })
	}
	if v := by_key['\$type'] {
		el.set_data_type(ll_string_of(v) or { return none })
	}
	if v := by_key['\$ref'] {
		el.set_body_ref(ll_string_of(v) or { return none })
	}
	if v := by_key['\$attrs'] {
		atypes := ll_attr_types(by_key['\$attr-types'] or { mk_text('') })
		el.attrs = ll_attrs_of(v, atypes) or { return none }
	} else if _ := by_key['\$attr-types'] {
		return none // $attr-types without $attrs is not a valid envelope
	}
	if v := by_key['\$cols'] {
		mut td := &TableData{}
		td.cols = ll_cols_of(v) or { return none }
		if rv := by_key['\$rows'] {
			td.rows = ll_rows_of(rv) or { return none }
		}
		el.table = td
	} else if _ := by_key['\$rows'] {
		return none // $rows without $cols is not a valid envelope
	}
	if v := by_key['\$children'] {
		if !v.is_array_node() {
			return none
		}
		arr := v.array_node()
		if _ := el.data_type() {
			// a `$type`-annotated element pins its scalar children ([zip::string
			// 90210], [tags::string[] a b]): string children stay string
			// SCALARS, which the CX emitter keeps bare under the annotation —
			// a TextNode would re-quote and break the canonical fixpoint
			el.items = arr.items.clone()
		} else {
			el.items = arr.items.map(ll_body_item(it))
		}
	}
	return mk_element(el)
}

// ll_string_of reads a plain string scalar value.
fn ll_string_of(n Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_string() {
			return v.string_value()
		}
	}
	if n.is_text_node() {
		return n.text_node().value
	}
	return none
}

// ll_attr_types reads the `$attr-types` object (attr name → type name).
// Empty map when absent / not the expected shape.
fn ll_attr_types(n Node) map[string]string {
	mut out := map[string]string{}
	if n.is_map_node() {
		for entry in n.map_node().entries() {
			k := ll_entry_key(entry) or { continue }
			if tn := ll_string_of(entry.value) {
				out[k] = tn
			}
		}
	}
	return out
}

// ll_attrs_of reconstructs the attribute list from the `$attrs` Map, applying
// `$attr-types` (the JSON image of XML's cx:attr-types, D3): `ref` restores a
// reference attr; bytes decodes base64 back to the `0x…` hex text; sized
// numerics keep their native number value and record the width name; the
// text-payload kinds keep their verbatim payload. Import does NOT auto-type —
// a JSON string is a string attribute (JSON strings are typed natively,
// §2.2.1).
fn ll_attrs_of(n Node, atypes map[string]string) ?[]Attribute {
	if !n.is_map_node() {
		return none
	}
	m := n.map_node()
	mut attrs := []Attribute{cap: m.len()}
	for entry in m.entries() {
		// escaped attr names were already unescaped by ll_plain_map when the
		// `$attrs` map itself was walked (bottom-up) — key is final here
		key := ll_entry_key(entry) or { return none }
		name := key
		val := entry.value
		if !val.is_scalar_node() {
			return none
		}
		sv := val.scalar_node().value
		mut attr := Attribute{
			name:  name
			value: sv
		}
		if tn := atypes[key] {
			match tn {
				'ref' {
					attr.is_ref = true
				}
				'bytes' {
					payload := ll_string_of(val) or { return none }
					hex := base64_to_bytes_hex(payload) or { payload }
					attr.value = sv_of(hex)
					attr.set_data_type('bytes')
				}
				else {
					attr.set_data_type(tn)
				}
			}
		}
		attrs << attr
	}
	return ll_normalize_attr_kinds(attrs)
}

// ll_normalize_attr_kinds restores the kind name on attrs whose value is a
// non-string base scalar (the CX parser records `int` / `float` / `bool` /
// `null` on auto-typed attrs; without it the CX emitter treats the value as
// string-ish text and quotes `tls='true'`).
fn ll_normalize_attr_kinds(attrs []Attribute) []Attribute {
	mut out := attrs.clone()
	for i, a in out {
		if _ := a.data_type() {
			continue
		}
		v := a.value
		dt := match v.kind() {
			.int_kind { 'int' }
			.float_kind { 'float' }
			.bool_kind { 'bool' }
			.null_kind { 'null' }
			.string_kind { '' }
		}

		if dt != '' {
			out[i].set_data_type(dt)
		}
	}
	return out
}

// ll_cols_of reads `$cols` — canonical header tokens (`name` / `name::type`).
fn ll_cols_of(n Node) ?[]TableColumn {
	if !n.is_array_node() {
		return none
	}
	arr := n.array_node()
	mut cols := []TableColumn{cap: arr.items.len}
	for item in arr.items {
		tok := ll_string_of(item) or { return none }
		if i := tok.index('::') {
			cols << TableColumn{
				name:      tok[..i]
				type_name: tok[i + 2..]
			}
		} else {
			cols << TableColumn{
				name: tok
			}
		}
	}
	if cols.len == 0 {
		return none
	}
	return cols
}

// ll_rows_of reads `$rows` — arrays of JSON-native cell values.
fn ll_rows_of(n Node) ?[][]TableCellValue {
	if !n.is_array_node() {
		return none
	}
	arr := n.array_node()
	mut rows := [][]TableCellValue{cap: arr.items.len}
	for row_n in arr.items {
		if !row_n.is_array_node() {
			return none
		}
		row_arr := row_n.array_node()
		mut row := []TableCellValue{cap: row_arr.items.len}
		for cell_n in row_arr.items {
			row << ll_cell_of(cell_n) or { return none }
		}
		rows << row
	}
	return rows
}

fn ll_cell_of(n Node) ?TableCellValue {
	match n.kind() {
		.scalar_node {
			v := n.scalar_node().value
			return match v.kind() {
				.bool_kind { TableCellValue(v.bool_value()) }
				.int_kind { TableCellValue(v.int_value()) }
				.float_kind { TableCellValue(v.float_value()) }
				.string_kind { TableCellValue(v.string_value()) }
				.null_kind { TableCellValue(NullValue{}) }
			}
		}
		.text_node {
			return TableCellValue(n.text_node().value)
		}
		.array_node {
			return TableCellValue(*n.array_node())
		}
		.map_node {
			return TableCellValue(*n.map_node())
		}
		.sequence_node {
			return TableCellValue(*n.sequence_node())
		}
		else {
			return none
		}
	}
}

// ll_body_item maps a reconstructed `$children` item to its body-node form:
// a plain string scalar reads back as body TEXT (the emit image of a
// TextNode; strict-canonical-equivalent to a string scalar, §2.2.1) — every
// other node kind is already its body form.
fn ll_body_item(n Node) Node {
	if n.is_scalar_node() {
		s := n.scalar_node()
		if s.data_type == .string_type {
			v := s.value
			if v.is_string() {
				return mk_text(v.string_value())
			}
		}
	}
	return n
}

// ── reserved single-key carriers ──────────────────────────────────────────────

// ll_carrier_to_node reconstructs `{"cx:seq": […]}` / `{"cx:raw": "…"}` /
// `{"cx:entity": "…"}` / `{"cx:T": payload}` (typed per-item carrier, §0.2).
// none when the map is not a recognized single-key carrier.
fn ll_carrier_to_node(m MapNode) ?Node {
	if m.len() != 1 {
		return none
	}
	entry := m.entries()[0]
	key := ll_entry_key(entry) or { return none }
	if !key.starts_with('cx:') || key.starts_with('cx:k:') {
		return none
	}
	val := entry.value
	match key {
		'cx:seq' {
			if val.is_array_node() {
				return mk_sequence_node(SequenceNode{
					items: val.array_node().items
				})
			}
			return none
		}
		'cx:raw' {
			payload := ll_string_of(val) or { return none }
			return mk_raw_text_node(RawTextNode{
				value: payload
			})
		}
		'cx:entity' {
			payload := ll_string_of(val) or { return none }
			return mk_entity_ref_node(EntityRefNode{
				name: payload
			})
		}
		else {
			tname := key['cx:'.len..]
			return ll_typed_payload(tname, val)
		}
	}
}

// ll_typed_payload materializes a `{"cx:T": payload}` carrier as the typed
// scalar. Payload conventions mirror the emit side (§0.2): sized numerics
// ride the native number (the value model carries no width —
// scalar_type_from_name's documented collapse), bytes ride base64, atoms the
// bare name, everything else the verbatim text.
fn ll_typed_payload(tname string, val Node) ?Node {
	if type_name_is_sized_numeric(tname) {
		if val.is_scalar_node() {
			v := val.scalar_node().value
			if v.is_int() || v.is_float() {
				return val
			}
			// tolerate a stringified number (the YAML tag payload shape)
			if v.is_string() {
				vs := v.string_value()
				if iv := vs.parse_int(10, 64) {
					return mk_int(iv)
				}
				if fv := cx_atof64(vs) {
					return mk_float(fv)
				}
			}
		}
		return none
	}
	st := scalar_type_from_name(tname) or { return none }
	payload := ll_string_of(val) or { return none }
	match st {
		.atom_type {
			// RULED: 1575-a: a name [L40] cannot spell is not an atom — the
			// payload stays untyped rather than minting an unreadable one.
			return mk_atom(payload.trim_string_left(':')) or { return none }
		}
		.bytes_type {
			hex := base64_to_bytes_hex(payload) or { payload }
			return mk_scalar(.bytes_type, sv_of(hex))
		}
		.date_type, .datetime_type, .time_type, .decimal_type, .bigint_type, .duration_type,
		.period_type {
			return mk_scalar(st, sv_of(payload))
		}
		else {
			return none // int / float / bool / null / string never carrier-emit
		}
	}
}

// ── plain maps: `cx:key-type` sidecar + key unescape ─────────────────────────

// ll_plain_map finishes a non-envelope, non-carrier Map: consume the
// `cx:key-type` sidecar (§0.2 — re-typing the named entry keys) and strip
// `cx:k:` escapes. `$doc` (the multi-root document wrapper) is handled here
// as a single-entry reserved shape.
fn ll_plain_map(m MapNode) Node {
	// {"$doc": [ … ]} → transparent document carrier (D7)
	if m.len() == 1 {
		if k := ll_entry_key(m.entries()[0]) {
			if k == '\$doc' {
				val := m.entries()[0].value
				if val.is_array_node() {
					return mk_document_node(DocumentNode{
						elements: val.array_node().items.map(ll_body_item(it))
					})
				}
			}
		}
	}
	mut ktypes := map[string]string{}
	mut decls := map[string]string{}
	mut entries := []MapEntry{cap: m.len()}
	for entry in m.entries() {
		if k := ll_entry_key(entry) {
			if k == 'cx:key-type' {
				if tm := ll_key_type_map(entry.value) {
					for kk, tn in tm {
						ktypes[kk] = tn
					}
					continue // consume the sidecar entry
				}
			}
			// RULED: MSS-4 (#917): the `cx:decl` sidecar restores
			// declaration-only entries — their object slot carries JSON
			// null purely for order; the sidecar is what separates
			// declared-ABSENT from a genuine null value.
			if k == 'cx:decl' {
				if dm := ll_key_type_map(entry.value) {
					for kk, dk in dm {
						decls[kk] = dk
					}
					continue // consume the sidecar entry
				}
			}
		}
		entries << entry
	}
	for i, entry in entries {
		k := ll_entry_key(entry) or { continue }
		if dk := decls[k] {
			mut de := MapEntry{
				key_type:  entry.key_type
				key_value: entry.key_value
				value:     mk_decl_value(dk)
			}
			if tn := ktypes[k] {
				if re := ll_retype_key(k, tn) {
					de.key_type = re.kt
					de.key_value = re.kv
				}
			} else {
				unescaped := ll_unescape_key(k)
				if unescaped != k {
					de.key_value = sv_of(unescaped)
				}
			}
			entries[i] = de
			continue
		}
		if tn := ktypes[k] {
			if re := ll_retype_key(k, tn) {
				kt, kv := re.kt, re.kv
				entries[i] = MapEntry{
					key_type:  kt
					key_value: kv
					value:     entry.value
				}
				continue
			}
		}
		unescaped := ll_unescape_key(k)
		if unescaped != k {
			entries[i] = MapEntry{
				key_type:  entry.key_type
				key_value: sv_of(unescaped)
				value:     entry.value
			}
		}
	}
	return mk_map_node(MapNode{
		...m
		es: entries
	})
}

fn ll_key_type_map(n Node) ?map[string]string {
	if !n.is_map_node() {
		return none
	}
	m := n.map_node()
	mut out := map[string]string{}
	for entry in m.entries() {
		k := ll_entry_key(entry) or { return none }
		tn := ll_string_of(entry.value) or { return none }
		out[k] = tn
	}
	if out.len == 0 {
		return none
	}
	return out
}

struct LlKeyRetype {
	kt ScalarType
	kv ScalarValue
}

// ll_retype_key re-types one map key per its `cx:key-type` entry. none when
// the payload doesn't parse under the named type (the key stays a string).
fn ll_retype_key(text string, type_name string) ?LlKeyRetype {
	match type_name {
		'int' {
			iv := text.parse_int(10, 64) or { return none }
			return LlKeyRetype{
				kt: .int_type
				kv: sv_of(iv)
			}
		}
		'float' {
			fv := cx_atof64(text) or { return none }
			return LlKeyRetype{
				kt: .float_type
				kv: sv_of(fv)
			}
		}
		'bool' {
			if text != 'true' && text != 'false' {
				return none
			}
			return LlKeyRetype{
				kt: .bool_type
				kv: sv_of(text == 'true')
			}
		}
		'date', 'datetime', 'time', 'bytes' {
			st := scalar_type_from_name(type_name) or { return none }
			return LlKeyRetype{
				kt: st
				kv: sv_of(text)
			}
		}
		// Ascribed numeric keys (L47, a7de7583) — decimal/bigint keys are
		// verbatim string carriers; the sidecar names the kind, the image
		// is already canonical (found via the #917 MSS example matrix: the
		// emit side always recorded these, this import arm was missing, so
		// a decimal/bigint key silently degraded to a STRING key across
		// the lossless JSON/YAML lane).
		'decimal' {
			norm := normalize_decimal_token(text) or { return none }
			return LlKeyRetype{
				kt: .decimal_type
				kv: sv_of(norm)
			}
		}
		'bigint' {
			norm := normalize_bigint_token(text) or { return none }
			return LlKeyRetype{
				kt: .bigint_type
				kv: sv_of(norm)
			}
		}
		else {
			return none
		}
	}
}

// ── document assembly ─────────────────────────────────────────────────────────

// lossless_root_to_elements unpacks a reconstructed root into document
// elements: a `$doc` DocumentNode spreads; anything else is the single root.
pub fn lossless_root_to_elements(n Node) []Node {
	if n.is_document_node() {
		return n.document_node().elements
	}
	return [n]
}
